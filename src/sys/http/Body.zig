//! A request's body: its media type, and its bytes in memory, or pieces that are read as they
//! are sent, such as a file of any size. `json`, `form`, `multipart`, `file`, and `stream` make
//! the usual ones; any other is a literal.
//!
//! ```zig
//! const image = try std.Io.Dir.cwd().openFile(io, "disk.img", .{});
//! defer image.close(io);
//! _ = try api.send(arena, .{
//!     .method = .PUT,
//!     .path = "/images/1",
//!     .body = try .file(arena, io, image, "application/octet-stream"),
//! });
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const url = @import("url.zig");

const Body = @This();

/// Empty for none.
content_type: []const u8,
bytes: []const u8 = "",
/// Sent after `bytes`, one after the other, through a buffer. With one whose size is not known,
/// the body goes in chunks (`Transfer-Encoding: chunked`).
pieces: []const Piece = &.{},

/// A part of a body.
pub const Piece = union(enum) {
    bytes: []const u8,
    /// Read where it says, whatever the file's own position, so that it can be sent again. A
    /// file that ends sooner fails the request; what is added to it meanwhile is left out.
    file: struct { file: Io.File, offset: u64 = 0, size: u64 },
    /// Read once: a request that got as far as reading it is not sent again.
    stream: struct { reader: *Io.Reader, size: ?u64 = null },

    /// All of `f`, as long as it is now; what has no length, such as a pipe, as a stream.
    pub fn from(arena: Allocator, io: Io, f: Io.File) (Allocator.Error || Io.File.StatError)!Piece {
        const stat = try f.stat(io);
        if (stat.kind == .file) return .{ .file = .{ .file = f, .size = stat.size } };
        const reader = try arena.create(Io.File.Reader);
        reader.* = f.readerStreaming(io, try arena.alloc(u8, 64 << 10));
        return .{ .stream = .{ .reader = &reader.interface } };
    }

    pub fn size(piece: Piece) ?u64 {
        return switch (piece) {
            .bytes => |bytes| bytes.len,
            .file => |f| f.size,
            .stream => |s| s.size,
        };
    }
};

/// How long it is; null when that is not known before its end.
pub fn size(body: Body) ?u64 {
    var sum: u64 = body.bytes.len;
    for (body.pieces) |piece| sum = std.math.add(u64, sum, piece.size() orelse return null) catch
        return null;
    return sum;
}

/// Whether it can be sent again once some of it was.
pub fn canRepeat(body: Body) bool {
    for (body.pieces) |piece| if (piece == .stream) return false;
    return true;
}

/// The contents of `f`, which stays open until the request is done (see `Piece.from`).
pub fn file(
    arena: Allocator,
    io: Io,
    f: Io.File,
    content_type: []const u8,
) (Allocator.Error || Io.File.StatError)!Body {
    const pieces = try arena.dupe(Piece, &.{try .from(arena, io, f)});
    return .{ .content_type = content_type, .pieces = pieces };
}

/// What `reader` gives: `length` bytes, or up to its end. Its buffer must not be empty.
pub fn stream(
    arena: Allocator,
    reader: *Io.Reader,
    length: ?u64,
    content_type: []const u8,
) Allocator.Error!Body {
    const piece: Piece = .{ .stream = .{ .reader = reader, .size = length } };
    return .{ .content_type = content_type, .pieces = try arena.dupe(Piece, &.{piece}) };
}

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
    bytes: []const u8 = "",
    /// Sent in place of `bytes` as it is read, such as a file (`Piece.from`).
    piece: ?Piece = null,
    /// Makes it a file.
    filename: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};

/// `multipart/form-data` (RFC 7578), as browsers write it. `io` draws the boundary. It is in
/// memory but for the parts with a `piece`.
pub fn multipart(arena: Allocator, io: Io, parts: []const Part) Allocator.Error!Body {
    var random: [16]u8 = undefined;
    io.random(&random);
    const boundary = std.fmt.bytesToHex(random, .lower);
    var out: Io.Writer.Allocating = .init(arena);
    var pieces: std.ArrayList(Piece) = .empty;
    for (parts) |part| {
        writePart(&out.writer, &boundary, part) catch return error.OutOfMemory;
        if (part.piece) |piece| {
            try pieces.append(arena, .{ .bytes = try out.toOwnedSlice() });
            try pieces.append(arena, piece);
        }
        out.writer.writeAll("\r\n") catch return error.OutOfMemory;
    }
    out.writer.print("--{s}--\r\n", .{&boundary}) catch return error.OutOfMemory;
    if (pieces.items.len > 0) try pieces.append(arena, .{ .bytes = try out.toOwnedSlice() });
    return .{
        .pieces = pieces.items,
        .content_type = try std.mem.concat(arena, u8, &.{
            "multipart/form-data; boundary=", &boundary,
        }),
        .bytes = out.written(),
    };
}

/// Up to the line break that ends it, and without its `piece`.
fn writePart(w: *Io.Writer, boundary: []const u8, part: Part) Io.Writer.Error!void {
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
    if (part.piece == null) try w.writeAll(part.bytes);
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

    const parts = [_]Part{
        .{ .name = "a", .bytes = "1" },
        .{ .name = "f\"\r\nx: y", .bytes = "\x00", .filename = "ä.bin" },
        .{ .name = "j", .bytes = "{}", .content_type = "application/json\r\nx: y" },
    };
    const whole = try multipart(arena, testing.io, &parts);
    const boundary = whole.content_type["multipart/form-data; boundary=".len..];
    const expected = try std.mem.replaceOwned(u8, arena, "--B\r\n" ++
        "Content-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"f%22%0D%0Ax: y\"; filename=\"ä.bin\"\r\n" ++
        "Content-Type: application/octet-stream\r\n\r\n\x00\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"j\"\r\n" ++
        "Content-Type: application/jsonx: y\r\n\r\n{}\r\n--B--\r\n", "--B", try std.mem.concat(
        arena,
        u8,
        &.{ "--", boundary },
    ));
    try testing.expectEqualStrings(expected, whole.bytes);

    // The same with a part that is read as it is sent.
    var streamed = parts;
    streamed[1].piece = .{ .bytes = "\x00" };
    const pieces = try multipart(arena, testing.io, &streamed);
    try testing.expectEqual(0, pieces.bytes.len);
    try testing.expectEqual(expected.len, pieces.size().?);
    var joined: std.ArrayList(u8) = .empty;
    for (pieces.pieces) |piece| try joined.appendSlice(arena, piece.bytes);
    const own = pieces.content_type["multipart/form-data; boundary=".len..];
    _ = std.mem.replace(u8, joined.items, own, boundary, joined.items);
    try testing.expectEqualStrings(expected, joined.items);
}
