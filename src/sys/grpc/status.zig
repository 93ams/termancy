//! How a call ended: gRPC's codes, where they come from when the server gives none, and why a
//! call failed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const http2 = @import("../http2/root.zig");

/// https://github.com/grpc/grpc/blob/master/doc/statuscodes.md
pub const Code = enum(u32) {
    ok,
    cancelled,
    unknown,
    invalid_argument,
    deadline_exceeded,
    not_found,
    already_exists,
    permission_denied,
    resource_exhausted,
    failed_precondition,
    aborted,
    out_of_range,
    unimplemented,
    internal,
    unavailable,
    data_loss,
    unauthenticated,
    _,

    /// `NOT_FOUND`, or null for a number that is no code.
    pub fn name(code: Code) ?[]const u8 {
        const upper = comptime upper: {
            var names: [17][]const u8 = undefined;
            for (@typeInfo(Code).@"enum".field_names, &names) |tag, *to| {
                var buffer: [tag.len]u8 = undefined;
                const fixed = std.ascii.upperString(&buffer, tag)[0..tag.len].*;
                to.* = &fixed;
            }
            break :upper names;
        };
        const number = @backingInt(code);
        return if (number < upper.len) upper[number] else null;
    }

    /// For an answer without a `grpc-status` (http-grpc-status-mapping.md).
    pub fn fromHttp(status: u16) Code {
        return switch (status) {
            400 => .internal,
            401 => .unauthenticated,
            403 => .permission_denied,
            404 => .unimplemented,
            429, 502, 503, 504 => .unavailable,
            else => .unknown,
        };
    }

    /// For a stream that the server ended with RST_STREAM (PROTOCOL-HTTP2.md, "Errors").
    pub fn fromReset(code: http2.Session.Code) Code {
        return switch (code) {
            .refused_stream => .unavailable,
            .cancel => .cancelled,
            .enhance_your_calm => .resource_exhausted,
            .inadequate_security => .permission_denied,
            else => .internal,
        };
    }
};

test Code {
    try std.testing.expectEqualStrings("OK", Code.ok.name().?);
    try std.testing.expectEqualStrings("UNAUTHENTICATED", Code.unauthenticated.name().?);
    try std.testing.expectEqual(16, @backingInt(Code.unauthenticated));
    try std.testing.expectEqual(null, @as(Code, @fromBackingInt(17)).name());
}

/// Why a call failed, for a message to people (`{f}`) and for a program to act on. It holds no
/// credential: one that the server repeats is replaced.
pub const Failure = struct {
    /// Without the method.
    url: []const u8,
    /// `/orders.v1.Orders/Get`.
    path: []const u8,
    /// The server's, or the one gRPC has for what went wrong on the way.
    code: Code,
    /// What the server said, on one line and without control characters, or what went wrong
    /// here. May be empty.
    message: []const u8 = "",
    /// Whether the server sent the code.
    is_answer: bool = false,
    /// `grpc-status-details-bin`: a `google.rpc.Status` in binary form, for errors with more
    /// in them. Not cleared of secrets, and not in `{f}`. May be empty.
    details: []const u8 = "",
    /// What the server sent with the status, as it came. Not cleared of secrets either.
    trailers: []const Header = &.{},

    /// `https://api.test/orders.v1.Orders/Get: NOT_FOUND: no order 7`.
    pub fn format(f: Failure, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}{s}: ", .{ f.url, f.path });
        if (f.code.name()) |name| try w.writeAll(name) else try w.print("status {d}", .{
            @backingInt(f.code),
        });
        if (f.message.len > 0) try w.print(": {s}", .{f.message});
    }
};

/// `grpc-message`: what is not a percent-encoded byte is left as it is.
pub fn percentDecode(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return std.Uri.percentDecodeInPlace(try arena.dupe(u8, text));
}

test percentDecode {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    for ([_][2][]const u8{
        .{ "a%20%e2%82%AC b", "a \u{20ac} b" }, .{ "100%", "100%" }, .{ "%zz%4", "%zz%4" },
    }) |case| try std.testing.expectEqualStrings(
        case[1],
        try percentDecode(state.allocator(), case[0]),
    );
}
