//! For tests: a collector on the loopback that answers each request with the next of
//! `answers`, and never answers one when there is none left.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const otlp = @import("../otlp.zig");

const Collector = @This();

listener: Io.net.Server,
answers: []const Answer,
requests: u32 = 0,
body: [4096]u8 = undefined,
body_len: usize = 0,
authorized: bool = false,
target_buffer: [64]u8 = undefined,
target_len: usize = 0,

const Answer = struct {
    status: std.http.Status = .ok,
    retry_after: []const u8 = "",
    /// Sent as it is, instead of an answer.
    raw: []const u8 = "",
};

pub fn listen(io: Io, answers: []const Answer) !Collector {
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    return .{ .listener = try address.listen(io, .{}), .answers = answers };
}

pub fn config(c: *const Collector, buffer: []u8, signal: *const otlp.Signal) !otlp.Config {
    const url = "http://{f}{s}";
    return .{
        .signal = signal,
        .url = try std.fmt.bufPrint(buffer, url, .{ c.listener.socket.address, signal.path }),
        .headers = &.{.{ .name = "authorization", .value = "Basic YTpi" }},
        .service = "app",
    };
}

/// What the last request asked for.
pub fn target(c: *const Collector) []const u8 {
    return c.target_buffer[0..c.target_len];
}

/// The names of the spans of the last request, in order.
pub fn expectNames(c: *const Collector, names: []const []const u8) !void {
    var rest: []const u8 = c.body[0..c.body_len];
    for (names) |name| {
        const at = std.mem.indexOf(u8, rest, "\"name\":\"a") orelse return error.Missing;
        rest = rest[at + "\"name\":\"".len ..];
        try testing.expectStringStartsWith(rest, name);
    }
    try testing.expectEqual(null, std.mem.indexOf(u8, rest, "\"name\":\"a"));
}

pub fn serve(c: *Collector, io: Io) void {
    while (true) {
        const stream = c.listener.accept(io) catch return;
        defer stream.close(io);
        var in: [4096]u8 = undefined;
        var out: [512]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            c.answer(io, &server) catch |err| {
                // A task sees its cancel once: `accept` would then block for good.
                if (err == error.Canceled) return;
                if (reader.err) |e| if (e == error.Canceled) return;
                if (writer.err) |e| if (e == error.Canceled) return;
                break;
            };
        }
    }
}

fn answer(c: *Collector, io: Io, server: *std.http.Server) !void {
    var request = try server.receiveHead();
    c.requests += 1;
    var it = request.iterateHeaders();
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
        c.authorized = std.mem.eql(u8, h.value, "Basic YTpi");
    };
    c.target_len = @min(request.head.target.len, c.target_buffer.len);
    @memcpy(c.target_buffer[0..c.target_len], request.head.target[0..c.target_len]);
    try testing.expectEqualStrings("application/json", request.head.content_type.?);
    var w: Io.Writer = .fixed(&c.body);
    const reader = request.server.reader.bodyReader(
        &.{},
        request.head.transfer_encoding,
        request.head.content_length,
    );
    _ = try reader.streamRemaining(&w);
    c.body_len = w.end;
    if (c.requests > c.answers.len) return io.sleep(.fromSeconds(60), .awake);
    const now = c.answers[c.requests - 1];
    if (now.raw.len > 0) {
        try server.out.writeAll(now.raw);
        return server.out.flush();
    }
    const headers = [_]std.http.Header{
        .{ .name = "location", .value = "/v1/traces" },
        .{ .name = "retry-after", .value = now.retry_after },
    };
    try request.respond("{}", .{
        .status = now.status,
        .extra_headers = headers[0..if (now.retry_after.len > 0) 2 else 1],
    });
}
