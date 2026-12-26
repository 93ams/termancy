//! Answers kept in a `sys.Cache` and asked for again conditionally (RFC 9110, section 13):
//! the server says 304 when one is still right, which costs it and the network little, and
//! many APIs do not count it against a rate limit. Nothing is served without asking.
//!
//! ```zig
//! var cache = try sys.Cache.open(io, .cwd(), path, .{});
//! api.cache = .in(cache);
//! ```
//!
//! Only a GET's 200 with an `ETag` or a `Last-Modified` is kept, and not one that says
//! `no-store`. Its key is a hash of the URL and of every header sent, the credentials too, so
//! one user never has another's answers (and a renewed token starts anew).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Cache = @import("../system/Cache.zig");
const Response = @import("Response.zig");

const Revalidation = @This();

cache: Cache,
/// Behind pointers, so that an app without a cache has none of this in it.
load: *const fn (r: Revalidation, io: Io, arena: Allocator, key: *const Key) Error!?Response,
store: *const fn (r: Revalidation, io: Io, arena: Allocator, key: *const Key, Response) Error!void,

pub const Error = Allocator.Error || Io.Cancelable;

pub const Key = [2 * Sha256.digest_length]u8;

/// Keeps answers in `cache`, which stays open as long as the client is used.
pub fn in(cache: Cache) Revalidation {
    return .{ .cache = cache, .load = loadKept, .store = storeKept };
}

/// What an answer to a GET of `url` with these headers is kept under.
pub fn keyOf(url: []const u8, lists: []const []const http.Header) Key {
    var hash: Sha256 = .init(.{});
    hash.update(url);
    for (lists) |headers| for (headers) |h| {
        // No URL, name, or value has these in it.
        for ([_][]const u8{ "\n", h.name, "\r", h.value }) |piece| hash.update(piece);
    };
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn loadKept(r: Revalidation, io: Io, arena: Allocator, key: *const Key) Error!?Response {
    const entry = try r.cache.get(io, arena, key, .{ .fresh_for = .max }) orelse return null;
    return decode(arena, entry.value);
}

fn storeKept(
    r: Revalidation,
    io: Io,
    arena: Allocator,
    key: *const Key,
    answer: Response,
) Error!void {
    if (answer.header("etag") == null and answer.header("last-modified") == null) return;
    for (answer.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "cache-control") and
        std.ascii.findIgnoreCase(h.value, "no-store") != null) return;
    // A cache that cannot be written only makes the next request a whole one.
    r.cache.put(io, arena, key, try encode(arena, answer)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {},
    };
}

/// The URL, the headers, an empty line, and the body.
fn encode(arena: Allocator, r: Response) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}\n", .{r.url});
    for (r.headers) |h| {
        // Cookies are for their own request, and the others are of the connection.
        for ([_][]const u8{
            "set-cookie", "connection", "content-length", "content-encoding", "transfer-encoding",
        }) |name| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) break;
        } else if (std.mem.findScalar(u8, h.value, '\n') == null and
            std.mem.findScalar(u8, h.name, '\n') == null)
            try out.print(arena, "{s}:{s}\n", .{ h.name, h.value });
    }
    try out.print(arena, "\n{s}", .{r.body});
    return out.items;
}

fn decode(arena: Allocator, bytes: []const u8) Allocator.Error!?Response {
    var rest = bytes;
    const url = cut(&rest) orelse return null;
    var headers: std.ArrayList(http.Header) = .empty;
    while (cut(&rest)) |line| {
        if (line.len == 0) return .{
            .status = .ok,
            .headers = headers.items,
            .body = rest,
            .url = url,
            .from_cache = true,
        };
        const colon = std.mem.findScalar(u8, line, ':') orelse return null;
        try headers.append(arena, .{ .name = line[0..colon], .value = line[colon + 1 ..] });
    }
    return null;
}

fn cut(rest: *[]const u8) ?[]const u8 {
    const end = std.mem.findScalar(u8, rest.*, '\n') orelse return null;
    defer rest.* = rest.*[end + 1 ..];
    return rest.*[0..end];
}

test "an answer reads back as it was, without its cookies" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const bytes = try encode(arena, .{
        .status = .ok,
        .headers = &.{
            .{ .name = "ETag", .value = "\"a:b\"" },
            .{ .name = "Set-Cookie", .value = "id=1" },
        },
        .body = "a\n\nb",
        .url = "https://api.test/",
    });
    const back = (try decode(arena, bytes)).?;
    try std.testing.expectEqualStrings("\"a:b\"", back.header("etag").?);
    try std.testing.expectEqual(1, back.headers.len);
    try std.testing.expectEqualStrings("a\n\nb", back.body);
    try std.testing.expectEqualStrings("https://api.test/", back.url);
    for (0..bytes.len - 4) |len|
        try std.testing.expectEqual(null, try decode(arena, bytes[0..len]));
}
