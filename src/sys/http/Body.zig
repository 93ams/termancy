//! A request's body: its media type and its bytes, kept whole so that the request can be sent
//! again. `json`, `form`, and `multipart` write the usual ones; any other is a literal.
// shortcut: a body is in memory, so an upload of gigabytes needs a request of its own; give
// `bytes` a reader that can start again if that matters.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const url = @import("url.zig");

const Body = @This();

/// Empty for none.
content_type: []const u8,
bytes: []const u8,

/// `value` as JSON, without its null fields: what is absent and what is null are mostly the
/// same to an API. Where they are not (a `PATCH` that clears a field), give a
/// `std.json.Value`, or bytes of your own.
pub fn json(arena: Allocator, value: anytype) Allocator.Error!Body {
    const bytes = try std.json.Stringify.valueAlloc(arena, value, .{
        .emit_null_optional_fields = false,
    });
    return .{ .content_type = "application/json", .bytes = bytes };
}

/// A struct's fields, or a slice of `Param`, as `url.query` writes them.
pub fn form(arena: Allocator, value: anytype) Allocator.Error!Body {
    return .{
        .content_type = "application/x-www-form-urlencoded",
        .bytes = try url.query(arena, value),
    };
}

/// One field of a multipart form.
pub const Part = struct {
    name: []const u8,
    bytes: []const u8,
    /// Makes it a file.
    filename: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};

/// `multipart/form-data` (RFC 7578), as browsers write it. `io` draws the boundary.
pub fn multipart(arena: Allocator, io: Io, parts: []const Part) Allocator.Error!Body {
    var random: [16]u8 = undefined;
    io.random(&random);
    const boundary = std.fmt.bytesToHex(random, .lower);
    var out: Io.Writer.Allocating = .init(arena);
    writeParts(&out.writer, &boundary, parts) catch return error.OutOfMemory;
    return .{
        .content_type = try std.mem.concat(arena, u8, &.{
            "multipart/form-data; boundary=", &boundary,
        }),
        .bytes = out.written(),
    };
}

fn writeParts(w: *Io.Writer, boundary: []const u8, parts: []const Part) Io.Writer.Error!void {
    for (parts) |part| {
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"", .{boundary});
        try writeQuoted(w, part.name);
        if (part.filename) |filename| {
            try w.writeAll("\"; filename=\"");
            try writeQuoted(w, filename);
        }
        try w.writeByte('"');
        const content_type: ?[]const u8 = part.content_type orelse
            if (part.filename != null) "application/octet-stream" else null;
        if (content_type) |t| {
            try w.writeAll("\r\nContent-Type: ");
            for (t) |c| if (!std.ascii.isControl(c)) try w.writeByte(c);
        }
        try w.writeAll("\r\n\r\n");
        try w.writeAll(part.bytes);
        try w.writeAll("\r\n");
    }
    try w.print("--{s}--\r\n", .{boundary});
}

/// A name between quotes, encoded as the HTML standard has it (section 4.10.21.8).
fn writeQuoted(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    for (name) |c| switch (c) {
        '\n' => try w.writeAll("%0A"),
        '\r' => try w.writeAll("%0D"),
        '"' => try w.writeAll("%22"),
        else => try w.writeByte(c),
    };
}

const testing = std.testing;

test "JSON leaves out what is null, a form encodes, and names cannot leave their quotes" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const note: ?[]const u8 = null;
    const body = try json(arena, .{ .name = "a\"b", .note = note });
    try testing.expectEqualStrings("{\"name\":\"a\\\"b\"}", body.bytes);
    try testing.expectEqualStrings("a=1%20%2B", (try form(arena, .{ .a = "1 +" })).bytes);

    var out: Io.Writer.Allocating = .init(arena);
    try writeParts(&out.writer, "B", &.{
        .{ .name = "a", .bytes = "1" },
        .{ .name = "f\"\r\nx: y", .bytes = "\x00", .filename = "ä.bin" },
        .{ .name = "j", .bytes = "{}", .content_type = "application/json\r\nx: y" },
    });
    try testing.expectEqualStrings("--B\r\n" ++
        "Content-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"f%22%0D%0Ax: y\"; filename=\"ä.bin\"\r\n" ++
        "Content-Type: application/octet-stream\r\n\r\n\x00\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"j\"\r\n" ++
        "Content-Type: application/jsonx: y\r\n\r\n{}\r\n--B--\r\n", out.written());
}
