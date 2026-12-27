//! Metadata as it goes over the wire: headers, and those whose name ends in `-bin` in base64.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Header = std.http.Header;

const base64 = std.base64.standard_no_pad;

pub fn isBinary(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, "-bin");
}

/// `header` as it is sent, or null when it cannot be: a name of other characters than letters,
/// digits, `_`, `-`, and `.`, one that belongs to gRPC or HTTP/2, or a value with a control
/// character in it. The bytes of a `-bin` one can be any.
pub fn encode(arena: Allocator, header: Header) Allocator.Error!?Header {
    if (header.name.len == 0) return null;
    const name = try std.ascii.allocLowerString(arena, header.name);
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '_', '-', '.' => {},
        else => return null,
    };
    if (std.mem.startsWith(u8, name, "grpc-")) return null;
    for ([_][]const u8{
        "connection",       "content-length", "content-type", "host",    "keep-alive",
        "proxy-connection", "te",             "trailer",      "upgrade", "transfer-encoding",
        "user-agent",
    }) |reserved| if (std.mem.eql(u8, name, reserved)) return null;
    if (isBinary(name)) {
        const value = try arena.alloc(u8, base64.Encoder.calcSize(header.value.len));
        return .{ .name = name, .value = base64.Encoder.encode(value, header.value) };
    }
    for (header.value) |c| if (c < 0x20 or c > 0x7e) return null;
    return .{ .name = name, .value = std.mem.trim(u8, header.value, " ") };
}

/// The bytes of a received `-bin` value, with or without padding, or null when it has none.
/// Several under one name may come as one, with commas between them: split those first.
pub fn decode(arena: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    const text = std.mem.trimEnd(u8, std.mem.trim(u8, value, " \t"), "=");
    const len = base64.Decoder.calcSizeForSlice(text) catch return null;
    const bytes = try arena.alloc(u8, len);
    base64.Decoder.decode(bytes, text) catch return null;
    return bytes;
}

pub fn find(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
    return null;
}

test encode {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const plain = (try encode(arena, .{ .name = "X-Trace.Id", .value = " a b " })).?;
    try std.testing.expectEqualStrings("x-trace.id", plain.name);
    try std.testing.expectEqualStrings("a b", plain.value);
    const binary = (try encode(arena, .{ .name = "k-bin", .value = "\xab\xab\xab\r" })).?;
    try std.testing.expectEqualStrings("q6urDQ", binary.value);
    for ([_][]const u8{ "q6urDQ", "q6urDQ==", " q6urDQ" }) |text|
        try std.testing.expectEqualStrings("\xab\xab\xab\r", (try decode(arena, text)).?);
    try std.testing.expectEqual(null, try decode(arena, "q6u*"));
    for ([_]Header{
        .{ .name = "", .value = "" },
        .{ .name = ":path", .value = "/" },
        .{ .name = "a b", .value = "" },
        .{ .name = "Grpc-Timeout", .value = "1S" },
        .{ .name = "TE", .value = "" },
        .{ .name = "a", .value = "b\r\nc: d" },
        .{ .name = "a", .value = "\u{20ac}" },
    }) |header| try std.testing.expectEqual(null, try encode(arena, header));
}
