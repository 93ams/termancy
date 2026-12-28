//! Files fetched from a URL and kept in a cache directory: a configuration file served
//! over HTTP, read again only when it changed (`If-None-Match` with the cached `ETag`),
//! and read from the cache when the server cannot be reached, so a program keeps working
//! offline with what it last saw.
//!
//! ```zig
//! var client: std.http.Client = .{ .allocator = gpa, .io = io };
//! defer client.deinit();
//! var http: remote.HttpFetcher = .{ .client = &client };
//! const file = try remote.get(gpa, io, http.fetcher(), cache_dir, url, 1 << 20);
//! defer gpa.free(file.bytes);
//! if (file.stale) log.warn("using the cached copy of {s}", .{url});
//! try config.loadText(url, file.bytes, format, &diag); // `cfg`, in the program
//! ```
//!
//! The cache holds two files per URL, named by a hash of it: `<hash>.body` and
//! `<hash>.etag`, which also says which body it is of. Nothing is fetched
//! or cached except when `get` is called.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const download = @import("download.zig");
const files = @import("../system/files.zig");

pub const Error = error{ FetchFailed, NotFound, TooLarge } || Allocator.Error;

/// What a fetch got.
pub const Response = union(enum) {
    /// The server says the cached copy (the `etag` given) is current.
    not_modified,
    /// The body, and its `ETag` when the server sent one; both owned by the caller.
    body: struct { bytes: []u8, etag: ?[]u8 = null },
};

/// Gets a URL, conditionally on `etag`. `HttpFetcher` is the real one; tests pass fakes.
pub const Fetcher = struct {
    context: *anyopaque,
    fetchFn: *const fn (
        context: *anyopaque,
        gpa: Allocator,
        url: []const u8,
        etag: ?[]const u8,
        limit: usize,
    ) Error!Response,

    pub fn fetch(
        f: Fetcher,
        gpa: Allocator,
        url: []const u8,
        etag: ?[]const u8,
        limit: usize,
    ) Error!Response {
        return f.fetchFn(f.context, gpa, url, etag, limit);
    }
};

/// A file got by `get`.
pub const File = struct {
    /// Owned by the caller.
    bytes: []u8,
    /// Read from the cache: the server said it had not changed, or could not be reached.
    from_cache: bool,
    /// Read from the cache because the server could not be reached, so it may be out of
    /// date.
    stale: bool = false,
};

/// The body at `url`, at most `limit` bytes: fetched when it changed (or was never
/// cached), from `cache` otherwise or when fetching fails. Fails when fetching fails and
/// nothing is cached. A failure to write the cache is not an error: the body is still
/// returned.
pub fn get(
    gpa: Allocator,
    io: Io,
    fetcher: Fetcher,
    cache: Io.Dir,
    url: []const u8,
    limit: usize,
) Error!File {
    var names: Names = .of(url);
    const noted = cache.readFileAlloc(io, names.etag(), gpa, .limited(1024)) catch null;
    defer if (noted) |e| gpa.free(e);
    const cached = cache.readFileAlloc(io, names.body(), gpa, .limited(limit)) catch null;
    errdefer if (cached) |c| gpa.free(c);
    // Only for the very body the ETag came with: the answer that nothing changed would
    // otherwise keep one that was cut short, or another program's, for good.
    const condition: ?[]const u8 = if (cached) |body| blk: {
        const etag = std.mem.cutPrefix(u8, noted orelse break :blk null, &digestOf(body));
        break :blk std.mem.cutPrefix(u8, etag orelse break :blk null, " ");
    } else null;
    const response = fetcher.fetch(gpa, url, condition, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.FetchFailed, error.TooLarge => {
            const bytes = cached orelse return err;
            return .{ .bytes = bytes, .from_cache = true, .stale = true };
        },
    };
    switch (response) {
        .not_modified => {
            const bytes = cached orelse return error.FetchFailed;
            return .{ .bytes = bytes, .from_cache = true };
        },
        .body => |fresh| {
            defer if (fresh.etag) |e| gpa.free(e);
            if (cached) |c| gpa.free(c);
            keep(io, cache, &names, fresh.bytes, fresh.etag) catch |err| {
                if (err == error.Canceled) io.recancel();
            };
            return .{ .bytes = fresh.bytes, .from_cache = false };
        },
    }
}

/// Writes the body, then its digest and the ETag.
fn keep(io: Io, cache: Io.Dir, names: *Names, body: []const u8, etag: ?[]const u8) !void {
    // The owner's alone: a configuration may hold secrets.
    const how: files.WriteOptions = .{ .permissions = files.private_file };
    try files.writeAtomic(io, cache, names.body(), body, how);
    const tag = etag orelse return cache.deleteFile(io, names.etag());
    var buffer: [1024]u8 = undefined;
    const note = try std.fmt.bufPrint(&buffer, "{s} {s}", .{ digestOf(body), tag });
    try files.writeAtomic(io, cache, names.etag(), note, how);
}

fn digestOf(body: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// The cache's file names for a URL: the first 16 bytes of its SHA-256, in hex.
const Names = struct {
    buffer: [32 + ".body".len]u8,

    fn of(url: []const u8) Names {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
        var names: Names = undefined;
        _ = std.fmt.bufPrint(&names.buffer, "{x}", .{digest[0..16]}) catch unreachable;
        return names;
    }

    fn body(n: *Names) []const u8 {
        @memcpy(n.buffer[32..], ".body");
        return &n.buffer;
    }

    fn etag(n: *Names) []const u8 {
        @memcpy(n.buffer[32..][0..5], ".etag");
        return &n.buffer;
    }
};

/// A `Fetcher` over `std.http.Client`. The caller owns the client (and its `Io`).
pub const HttpFetcher = struct {
    client: *std.http.Client,
    max_redirects: u16 = 5,
    user_agent: []const u8 = "termancy",
    /// How long one fetch may take, body included; null for no limit. Not kept by an `Io`
    /// without concurrency.
    timeout: ?Io.Duration = .fromSeconds(60),

    pub fn fetcher(http: *HttpFetcher) Fetcher {
        return .{ .context = http, .fetchFn = fetchErased };
    }

    fn fetchErased(
        context: *anyopaque,
        gpa: Allocator,
        url: []const u8,
        etag: ?[]const u8,
        limit: usize,
    ) Error!Response {
        const http: *HttpFetcher = @ptrCast(@alignCast(context));
        return http.fetch(gpa, url, etag, limit);
    }

    /// One GET, following redirects (from https to https only), with `If-None-Match` when
    /// `etag` is given; `.not_modified` only then.
    pub fn fetch(
        http: *HttpFetcher,
        gpa: Allocator,
        url: []const u8,
        etag: ?[]const u8,
        limit: usize,
    ) Error!Response {
        const args = .{ http, gpa, url, etag, limit };
        const io = http.client.io;
        const result = if (http.timeout) |t|
            download.withTimeout(io, t, fetchOnce, args, gpa, discard)
        else
            fetchOnce(http, gpa, url, etag, limit);
        return result catch |err| switch (err) {
            error.ConcurrencyUnavailable => fetchOnce(http, gpa, url, etag, limit),
            error.Timeout => error.FetchFailed,
            error.Canceled => {
                io.recancel();
                return error.FetchFailed;
            },
            else => |e| e,
        };
    }

    fn discard(gpa: Allocator, response: Response) void {
        if (response == .not_modified) return;
        gpa.free(response.body.bytes);
        if (response.body.etag) |e| gpa.free(e);
    }

    fn fetchOnce(
        http: *HttpFetcher,
        gpa: Allocator,
        url: []const u8,
        etag: ?[]const u8,
        limit: usize,
    ) Error!Response {
        const conditional = [_]std.http.Header{
            .{ .name = "if-none-match", .value = etag orelse "" },
        };
        const how: download.Request = .{
            .max_redirects = http.max_redirects,
            .user_agent = http.user_agent,
            .https_only = std.ascii.startsWithIgnoreCase(url, "https:"),
        };
        const extra: []const std.http.Header = if (etag != null) &conditional else &.{};
        var request = download.open(http.client, url, how, extra) catch |err|
            return failure(err);
        defer request.deinit();
        var redirect_buffer: [8 * 1024]u8 = undefined;
        var response = download.receive(&request, &redirect_buffer, how) catch |err|
            return failure(err);
        switch (response.head.status) {
            .not_modified => return if (etag != null) .not_modified else error.FetchFailed,
            .not_found => return error.NotFound,
            else => |status| if (status.class() != .success) return error.FetchFailed,
        }
        if (response.head.content_length) |length| if (length > limit) return error.TooLarge;
        const sent = download.header(response.head, "etag");
        const new_etag: ?[]u8 = if (sent) |value| try gpa.dupe(u8, value) else null;
        errdefer if (new_etag) |e| gpa.free(e);
        var transfer_buffer: [64]u8 = undefined;
        const body = response.reader(&transfer_buffer);
        const bytes = body.allocRemaining(gpa, .limited(limit)) catch |err| return switch (err) {
            error.StreamTooLong => error.TooLarge,
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.FetchFailed,
        };
        return .{ .body = .{ .bytes = bytes, .etag = new_etag } };
    }

    fn failure(err: anyerror) Error {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.FetchFailed;
    }
};

const testing = std.testing;

/// A server in memory: its current body and ETag, whether it is reachable, and what it
/// was asked.
const Fake = struct {
    body: []const u8 = "a = 1\n",
    etag: ?[]const u8 = "\"v1\"",
    down: bool = false,
    /// A copy of the ETag the last fetch was conditional on.
    asked_with: ?[]const u8 = null,
    asked_buffer: [16]u8 = undefined,
    calls: usize = 0,

    fn fetcher(f: *Fake) Fetcher {
        return .{ .context = f, .fetchFn = fetch };
    }

    fn fetch(
        context: *anyopaque,
        gpa: Allocator,
        _: []const u8,
        etag: ?[]const u8,
        _: usize,
    ) Error!Response {
        const f: *Fake = @ptrCast(@alignCast(context));
        f.calls += 1;
        f.asked_with = null;
        if (etag) |e| {
            @memcpy(f.asked_buffer[0..e.len], e);
            f.asked_with = f.asked_buffer[0..e.len];
        }
        if (f.down) return error.FetchFailed;
        if (etag != null and f.etag != null and std.mem.eql(u8, etag.?, f.etag.?))
            return .not_modified;
        return .{ .body = .{
            .bytes = try gpa.dupe(u8, f.body),
            .etag = if (f.etag) |e| try gpa.dupe(u8, e) else null,
        } };
    }
};

test "fetched once, then revalidated with the ETag, then read from the cache offline" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: Fake = .{};
    const url = "https://example.com/app.toml";

    const first = try get(gpa, io, server.fetcher(), tmp.dir, url, 1024);
    defer gpa.free(first.bytes);
    try testing.expectEqualStrings("a = 1\n", first.bytes);
    try testing.expect(!first.from_cache);
    try testing.expectEqual(null, server.asked_with);

    const second = try get(gpa, io, server.fetcher(), tmp.dir, url, 1024);
    defer gpa.free(second.bytes);
    try testing.expectEqualStrings("\"v1\"", server.asked_with.?);
    try testing.expect(second.from_cache and !second.stale);
    try testing.expectEqualStrings("a = 1\n", second.bytes);

    // A body that is not the one the ETag came with, as a full disk leaves it.
    var names: Names = .of(url);
    try tmp.dir.writeFile(io, .{ .sub_path = names.body(), .data = "a" });
    const whole = try get(gpa, io, server.fetcher(), tmp.dir, url, 1024);
    defer gpa.free(whole.bytes);
    try testing.expectEqual(null, server.asked_with);
    try testing.expectEqualStrings("a = 1\n", whole.bytes);

    server.body = "a = 2\n";
    server.etag = "\"v2\"";
    const changed = try get(gpa, io, server.fetcher(), tmp.dir, url, 1024);
    defer gpa.free(changed.bytes);
    try testing.expectEqualStrings("a = 2\n", changed.bytes);
    try testing.expect(!changed.from_cache);

    server.down = true;
    const offline = try get(gpa, io, server.fetcher(), tmp.dir, url, 1024);
    defer gpa.free(offline.bytes);
    try testing.expectEqualStrings("a = 2\n", offline.bytes);
    try testing.expect(offline.stale);

    // Never cached and unreachable: the error.
    try testing.expectError(
        error.FetchFailed,
        get(gpa, io, server.fetcher(), tmp.dir, "https://x.y/other", 1024),
    );
}

test "a body without an ETag is cached and fetched again in full" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: Fake = .{ .etag = null };
    const a = try get(gpa, io, server.fetcher(), tmp.dir, "https://example.com/x", 1024);
    gpa.free(a.bytes);
    const b = try get(gpa, io, server.fetcher(), tmp.dir, "https://example.com/x", 1024);
    gpa.free(b.bytes);
    try testing.expectEqual(null, server.asked_with);
    try testing.expectEqual(2, server.calls);
}

test "HttpFetcher: the interface compiles without being called" {
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var http: HttpFetcher = .{ .client = &client };
    const f = http.fetcher();
    try testing.expect(f.context == @as(*anyopaque, &http));
}

/// Answers one request 304 without a `Content-Length`, as Go, Python, and GitHub do, and
/// keeps the connection open for five seconds.
fn answerNotModified(
    io: std.Io,
    listener: *std.Io.net.Server,
    gave_up: *std.atomic.Value(bool),
) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in: [1024]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &.{});
    while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
    try writer.interface.writeAll("HTTP/1.1 304 Not Modified\r\nETag: \"1\"\r\n\r\n");
    try io.sleep(.fromSeconds(5), .awake);
    gave_up.store(true, .release);
}

test "a 304 without a length does not wait for the server to hang up" {
    const io = testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var gave_up: std.atomic.Value(bool) = .init(false);
    var serving = try io.concurrent(answerNotModified, .{ io, &listener, &gave_up });
    defer serving.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var http: HttpFetcher = .{ .client = &client };
    var buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://{f}/", .{listener.socket.address});
    const response = try http.fetch(testing.allocator, url, "\"1\"", 100);
    try testing.expectEqual(.not_modified, std.meta.activeTag(response));
    try testing.expect(!gave_up.load(.acquire));
}

test "a 304 nobody asked for is a failure, and so is a server that says nothing" {
    const io = testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    var mute_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://{f}/", .{listener.socket.address});
    // Nobody accepts: the system does, and then nothing comes. A listener of its own, as on a
    // busy machine the time may be up before there is a connection to take off it.
    var mute = try address.listen(io, .{});
    defer mute.deinit(io);
    const mute_url = try std.fmt.bufPrint(&mute_buffer, "http://{f}/", .{mute.socket.address});
    var silent: HttpFetcher = .{ .client = &client, .timeout = .fromMilliseconds(50) };
    try testing.expectError(error.FetchFailed, silent.fetch(testing.allocator, mute_url, null, 100));
    var gave_up: std.atomic.Value(bool) = .init(false);
    var serving = try io.concurrent(answerNotModified, .{ io, &listener, &gave_up });
    defer serving.cancel(io) catch {};
    var http: HttpFetcher = .{ .client = &client };
    try testing.expectError(error.FetchFailed, http.fetch(testing.allocator, url, null, 100));
}
