//! A server on the loopback for the tests of generated programs: it gives one answer after
//! another, whatever it is asked, and keeps what that was.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const http = std.http;
const cli = @import("cli");

const Server = @This();

listener: Io.net.Server,
answers: []const Answer,
arena: std.heap.ArenaAllocator = .init(testing.allocator),
seen: std.ArrayList(Seen) = .empty,
serving: Io.Future(void) = undefined,

pub const Answer = struct {
    status: http.Status = .ok,
    type: []const u8 = "application/json",
    body: []const u8 = "",
    header: ?http.Header = null,
};

const Seen = struct { head: []const u8, body: []const u8 };

pub fn start(s: *Server, answers: []const Answer) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    s.* = .{ .listener = try address.listen(testing.io, .{}), .answers = answers };
    errdefer s.listener.deinit(testing.io);
    s.serving = try testing.io.concurrent(serve, .{s});
}

pub fn stop(s: *Server) void {
    s.serving.cancel(testing.io);
    s.listener.deinit(testing.io);
    s.arena.deinit();
}

/// Runs `root` with `--server` this one and the variables `env`.
pub fn run(
    s: *Server,
    root: *const cli.Command,
    args: []const []const u8,
    env: []const [2][]const u8,
) !cli.testing.Run {
    const arena = s.arena.allocator();
    const url = try std.fmt.allocPrint(arena, "--server=http://127.0.0.1:{d}/", .{
        s.listener.socket.address.getPort(),
    });
    const all = try std.mem.concat(arena, []const u8, &.{ args, &.{url} });
    return cli.testing.run(.{ .root = root }, all, .{ .env = env });
}

/// Checks the first line of the request `n`, its body, and some of its headers.
pub fn expect(
    s: *const Server,
    n: usize,
    line: []const u8,
    body: []const u8,
    headers: []const http.Header,
) !void {
    try testing.expect(s.seen.items.len > n);
    const seen = s.seen.items[n];
    try testing.expectEqualStrings(line, seen.head[0..std.mem.find(u8, seen.head, " HTTP/").?]);
    try testing.expectEqualStrings(body, seen.body);
    for (headers) |h| try testing.expectEqualStrings(h.value, header(seen.head, h.name) orelse
        return error.HeaderMissing);
}

pub fn header(head: []const u8, name: []const u8) ?[]const u8 {
    var it: http.HeaderIterator = .init(head);
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

fn serve(s: *Server) void {
    while (true) {
        const stream = s.listener.accept(testing.io) catch return;
        defer stream.close(testing.io);
        var in: [8192]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(testing.io, &in);
        var writer = stream.writer(testing.io, &out);
        // A client that goes away is the test's to notice. A task sees its cancel once, though,
        // here as a failed read or write: `accept` would then block for good.
        s.converse(&reader.interface, &writer.interface) catch {
            if (reader.err) |err| if (err == error.Canceled) return;
            if (writer.err) |err| if (err == error.Canceled) return;
        };
    }
}

fn converse(s: *Server, in: *Io.Reader, out: *Io.Writer) !void {
    var server: http.Server = .init(in, out);
    var request = try server.receiveHead();
    const arena = s.arena.allocator();
    const head = try arena.dupe(u8, request.head_buffer);
    const body = if (request.head.content_length) |len|
        try request.server.reader.bodyReader(&.{}, .none, len).readAlloc(arena, @intCast(len))
    else
        "";
    try s.seen.append(arena, .{ .head = head, .body = body });
    const n = s.seen.items.len - 1;
    const answer: Answer = if (n < s.answers.len) s.answers[n] else .{ .status = .not_found };
    var headers: [2]http.Header = .{ .{ .name = "content-type", .value = answer.type }, undefined };
    if (answer.header) |h| headers[1] = h;
    try request.respond(answer.body, .{
        .status = answer.status,
        .keep_alive = false,
        .extra_headers = headers[0..if (answer.header == null) 1 else 2],
    });
}
