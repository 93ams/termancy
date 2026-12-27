//! `Client` against a server that says what each test tells it. What real servers make of it was
//! tried with grpc-go's (docs/development.md).

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Header = std.http.Header;
const http = @import("../http/root.zig");
const http2 = @import("../http2/root.zig");
const Channel = @import("Channel.zig");
const Client = @import("Client.zig");
const compression = @import("compression.zig");

const Session = http2.Session;

/// Answers one request after another, on any number of connections.
const Server = struct {
    listener: Io.net.Server,
    answers: []const []const Frame,
    /// Requests' headers, one a line, and the messages.
    seen: Io.Writer.Allocating = .init(testing.allocator),
    connections: usize = 0,
    canceled: usize = 0,
    serving: Io.Future(void) = undefined,

    /// What is sent to the request answered.
    const Frame = union(enum) {
        headers: []const Header,
        /// The last.
        trailers: []const Header,
        data: []const u8,
        reset: Session.Code,
        /// Nothing after this stream, or, with `false`, after the one before it.
        goaway: bool,
        /// Closes the connection.
        hang_up,
        pause: Io.Duration,
        /// Until the client cancels.
        wait,
    };

    fn start(s: *Server, answers: []const []const Frame) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        s.* = .{ .listener = try address.listen(testing.io, .{}), .answers = answers };
        errdefer s.listener.deinit(testing.io);
        s.serving = try testing.io.concurrent(serve, .{s});
    }

    fn stop(s: *Server) void {
        s.serving.cancel(testing.io);
        s.listener.deinit(testing.io);
        s.seen.deinit();
    }

    fn serve(s: *Server) void {
        var group: Io.Group = .init;
        defer group.cancel(testing.io);
        while (true) {
            const stream = s.listener.accept(testing.io) catch return;
            defer stream.close(testing.io);
            s.connections += 1;
            s.converse(stream) catch |err| if (err != error.EndOfStream) return;
        }
    }

    fn converse(s: *Server, stream: Io.net.Stream) !void {
        var in: [http2.Transport.min_buffer]u8 = undefined;
        var out: [4096]u8 = undefined;
        var reader = stream.reader(testing.io, &in);
        var writer = stream.writer(testing.io, &out);
        const r = &reader.interface;
        const w = &writer.interface;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var decoder: http2.hpack.Decoder = .{};
        _ = try r.takeArray(Session.preface.len);
        try frame(w, .settings, 0, 0, "");
        while (true) {
            try w.flush();
            const head: Session.Head = .parse(try r.takeArray(Session.head_len));
            const payload = try r.take(head.len);
            switch (head.type) {
                .headers => for ((try decoder.decode(arena, payload, 1 << 16)).list) |h|
                    try s.seen.writer.print("{s}: {s}\n", .{ h.name, h.value }),
                .data => {
                    try s.seen.writer.writeAll(payload);
                    if (head.flags & 1 == 0) continue;
                    try s.seen.writer.writeByte('\n');
                    if (s.answers.len == 0) return error.EndOfStream;
                    const answer = s.answers[0];
                    s.answers = s.answers[1..];
                    for (answer) |f| try send(w, head.id, f);
                },
                .rst_stream => s.canceled += 1,
                else => {},
            }
        }
    }

    fn send(w: *Io.Writer, id: u31, f: Frame) !void {
        switch (f) {
            .headers, .trailers => |list| {
                var block: [2000]u8 = undefined;
                var b: Io.Writer = .fixed(&block);
                for (list) |h| try http2.hpack.encode(&b, h, false);
                try frame(w, .headers, if (f == .trailers) 5 else 4, id, b.buffered());
            },
            .data => |bytes| try frame(w, .data, 0, id, bytes),
            .reset => |code| {
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, @backingInt(code), .big);
                try frame(w, .rst_stream, 0, id, &bytes);
            },
            .goaway => |after| {
                var bytes: [8]u8 = @splat(0);
                std.mem.writeInt(u32, bytes[0..4], if (after) id else id -| 2, .big);
                try frame(w, .goaway, 0, 0, &bytes);
            },
            .hang_up => {
                try w.flush();
                return error.EndOfStream;
            },
            .pause => |duration| try testing.io.sleep(duration, .awake),
            .wait => {},
        }
    }

    fn frame(w: *Io.Writer, kind: anytype, flags: u8, id: u31, bytes: []const u8) !void {
        const head: Session.Head = .{
            .len = @intCast(bytes.len),
            .type = kind,
            .flags = flags,
            .id = id,
        };
        try w.writeAll(&head.write());
        try w.writeAll(bytes);
    }

    fn expectSeen(s: *Server, wanted: []const u8) !void {
        if (std.mem.find(u8, s.seen.written(), wanted) != null) return;
        std.debug.print("not sent: {s}\nbut: {s}\n", .{ wanted, s.seen.written() });
        return error.TestUnexpectedResult;
    }
};

const begin: Server.Frame = .{ .headers = &.{
    .{ .name = ":status", .value = "200" },
    .{ .name = "content-type", .value = "application/grpc" },
} };
const ok: Server.Frame = .{ .trailers = &.{.{ .name = "grpc-status", .value = "0" }} };
const hi: Server.Frame = .{ .data = "\x00\x00\x00\x00\x02hi" };
const success = &[_]Server.Frame{ begin, hi, ok };

/// The end of a call that has no messages.
fn only(comptime code: []const u8, comptime message: []const u8) []const Server.Frame {
    return &.{.{ .trailers = &.{
        .{ .name = ":status", .value = "200" },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "grpc-status", .value = code },
        .{ .name = "grpc-message", .value = message },
    } }};
}

const Fixture = struct {
    server: Server = undefined,
    channel: Channel = undefined,
    client: Client = undefined,
    state: std.heap.ArenaAllocator = .init(testing.allocator),
    url: [64]u8 = undefined,

    fn start(f: *Fixture, answers: []const []const Server.Frame) !void {
        f.* = .{};
        try f.server.start(answers);
        f.channel = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .url = try std.fmt.bufPrint(&f.url, "http://127.0.0.1:{d}", .{
                f.server.listener.socket.address.getPort(),
            }),
        };
        f.client = .{ .channel = &f.channel, .retry = .{ .delay = .fromMilliseconds(1) } };
    }

    fn stop(f: *Fixture) void {
        f.channel.deinit();
        f.server.stop();
        f.state.deinit();
    }

    fn get(f: *Fixture) anyerror![]const u8 {
        return f.client.unary(f.state.allocator(), .{ .path = "/a.B/Get" }, "in");
    }

    fn expectFailure(f: *Fixture, err: anyerror, comptime text: []const u8) !void {
        try testing.expectError(err, f.get());
        const failure = f.client.failure orelse return error.TestUnexpectedResult;
        const shown = try std.fmt.allocPrint(f.state.allocator(), "{f}", .{failure});
        try testing.expectStringEndsWith(shown, "/a.B/Get: " ++ text);
    }
};

test "a call: what is sent, and the answer" {
    var f: Fixture = undefined;
    try f.start(&.{ success, success });
    defer f.stop();
    f.client.metadata = &.{
        .{ .name = "X-Tenant", .value = "7" }, .{ .name = "k-bin", .value = "\xab\xab\xab\r" },
    };
    f.client.auth = &.{.{ .token = "t0" }};
    f.client.timeout = null;
    f.client.compression = &compression.gzip;
    try testing.expectEqualStrings("hi", try f.get());
    try testing.expectEqualStrings("hi", try f.get());
    try testing.expectEqual(1, f.server.connections);
    const sent = try std.mem.concat(f.state.allocator(), u8, &.{
        ":method: POST\n:scheme: http\n:path: /a.B/Get\n:authority: ",
        f.channel.url["http://".len..],
        "\nte: trailers\ncontent-type: application/grpc\nuser-agent: termancy\n" ++
            "grpc-accept-encoding: gzip\nauthorization: Bearer t0\nx-tenant: 7\n" ++
            "k-bin: q6urDQ\n\x00\x00\x00\x00\x02in\n",
    });
    try testing.expectEqualStrings(sent, f.server.seen.written()[0..sent.len]);
}

test "a status that is not OK, without the credential in it" {
    var f: Fixture = undefined;
    try f.start(&.{&.{ begin, .{ .trailers = &.{
        .{ .name = "grpc-status", .value = "5" },
        .{ .name = "grpc-message", .value = "no order%0A%1b[1m for s3cret %E2%82%AC" },
        .{ .name = "grpc-status-details-bin", .value = "CAU" },
        .{ .name = "x-why", .value = "gone" },
    } } }});
    defer f.stop();
    f.client.auth = &.{.{ .token = "s3cret" }};
    try f.expectFailure(error.Status, "NOT_FOUND: no order  [1m for [REDACTED] \u{20ac}");
    const failure = f.client.failure.?;
    try testing.expect(failure.is_answer);
    try testing.expectEqualStrings("\x08\x05", failure.details);
    try testing.expectEqualStrings("gone", failure.trailers[3].value);
}

test "again only where that does no harm" {
    // Not touched, whatever the reason: always.
    var f: Fixture = undefined;
    try f.start(&.{ &.{.{ .reset = .refused_stream }}, &.{.{ .goaway = false }}, success });
    try testing.expectEqualStrings("hi", try f.get());
    try testing.expectEqual(2, f.server.connections);
    f.stop();
    // Perhaps done: only when it may be done twice.
    for ([_][]const Server.Frame{ only("14", "busy"), &.{.hang_up} }) |answer| {
        try f.start(&.{ answer, success });
        defer f.stop();
        try testing.expectError(if (answer.len == 1 and answer[0] == .hang_up)
            error.RequestFailed
        else
            error.Status, f.get());
        try testing.expectEqual(.unavailable, f.client.failure.?.code);
    }
    try f.start(&.{ only("14", "busy"), &.{.hang_up}, success });
    try testing.expectEqualStrings("hi", try f.client.unary(
        f.state.allocator(),
        .{ .path = "/a.B/Get", .repeatable = true },
        "in",
    ));
    try testing.expectEqual(null, f.client.failure);
    f.stop();
    // Another status is the answer.
    try f.start(&.{ only("13", ""), success });
    defer f.stop();
    try testing.expectError(error.Status, f.client.unary(
        f.state.allocator(),
        .{ .path = "/a.B/Get", .repeatable = true },
        "in",
    ));
}

test "the calls under way go on when the server ends the connection for new ones" {
    var f: Fixture = undefined;
    try f.start(&.{ &.{ begin, .{ .goaway = true }, hi, ok }, success });
    defer f.stop();
    try testing.expectEqualStrings("hi", try f.get());
    try testing.expectEqualStrings("hi", try f.get());
    try testing.expectEqual(2, f.server.connections);
}

test "a token that is refused is renewed once" {
    const Login = struct {
        renewed: usize = 0,
        pub fn accessToken(_: *@This(), _: std.mem.Allocator) ![]const u8 {
            return "old";
        }
        pub fn accessTokenAfter(
            l: *@This(),
            _: std.mem.Allocator,
            rejected: []const u8,
        ) ![]const u8 {
            try testing.expectEqualStrings("old", rejected);
            l.renewed += 1;
            return "new";
        }
    };
    var login: Login = .{};
    var f: Fixture = undefined;
    try f.start(&.{ only("16", "expired"), success, only("16", "a"), only("16", "b"), success });
    defer f.stop();
    f.client.auth = &.{.{ .bearer = .from(&login) }};
    try testing.expectEqualStrings("hi", try f.get());
    try f.server.expectSeen("authorization: Bearer new\n");
    try f.expectFailure(error.Status, "UNAUTHENTICATED: b");
    try testing.expectEqual(2, login.renewed);
}

test "credentials do not go over plain http to another machine" {
    var channel: Channel = .{
        .gpa = testing.allocator,
        .io = .failing,
        .url = "http://api.test:50051",
    };
    defer channel.deinit();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var client: Client = .{ .channel = &channel, .timeout = null, .retry = .{ .attempts = 1 } };
    for ([_]Client.Request{
        .{ .path = "/a.B/C", .auth = &.{.{ .token = "t" }} },
        .{ .path = "/a.B/C", .auth = &.{.{ .header = .{ .name = "x", .value = "t" } }} },
        .{ .path = "/a.B/C", .metadata = &.{.{ .name = "X-Api-Key", .value = "t" }} },
    }) |request| try testing.expectError(error.InsecureUrl, client.unary(arena, request, ""));
    // Allowed, it is another error that ends it: there is no network here.
    client.insecure_credentials = true;
    client.auth = &.{.{ .token = "t" }};
    try testing.expectError(error.RequestFailed, client.unary(arena, .{ .path = "/a.B/C" }, ""));
    client.auth = &.{};
    for ([_]Client.Request{
        .{ .path = "a.B/C" },
        .{ .path = "/a.B/C D" },
        .{ .path = "/a.B/C", .compress = true },
        .{ .path = "/a.B/C", .metadata = &.{.{ .name = "a", .value = "b\r\nc: d" }} },
        .{ .path = "/a.B/C", .auth = &.{.{ .token = "a\nb" }} },
        .{ .path = "/a.B/C", .auth = &.{.{ .query = .{ .name = "k", .value = "t" } }} },
    }) |request| try testing.expectError(error.InvalidRequest, client.unary(arena, request, ""));
    channel.url = "https://api.test";
    try testing.expectError(error.RequestFailed, client.unary(arena, .{ .path = "/a.B/C" }, ""));
    try testing.expectEqualStrings("this program was made without TLS", client.failure.?.message);
    channel.url = "https://me:pw@api.test";
    try testing.expectError(error.InvalidRequest, client.unary(arena, .{ .path = "/a.B/C" }, ""));
    try testing.expectEqualStrings("api.test", client.failure.?.url);
}

test "answers that are not what gRPC says" {
    const plain = [_]Header{.{ .name = ":status", .value = "200" }};
    const gzipped: Server.Frame = .{ .headers = &.{
        .{ .name = ":status", .value = "200" },
        .{ .name = "content-type", .value = "application/grpc+proto" },
        .{ .name = "grpc-encoding", .value = "gzip" },
    } };
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const zeros: [5000]u8 = @splat(0);
    const small = try compression.gzip.compress(state.allocator(), &zeros);
    const bomb = try std.mem.concat(state.allocator(), u8, &.{
        "\x01\x00\x00\x00", &.{@intCast(small.len)}, small,
    });
    inline for (.{
        .{
            &[_]Server.Frame{.{ .trailers = &.{.{ .name = ":status", .value = "502" }} }},
            error.InvalidResponse,
            "UNAVAILABLE: the server answered HTTP 502 Bad Gateway, and " ++
                "not gRPC",
        },
        .{
            &[_]Server.Frame{.{ .headers = &plain }},
            error.InvalidResponse,
            "UNKNOWN: the answer is not gRPC",
        },
        .{
            &[_]Server.Frame{ begin, ok },
            error.InvalidResponse,
            "UNIMPLEMENTED: the server answered without a message",
        },
        .{
            &[_]Server.Frame{ begin, hi, hi, ok },
            error.InvalidResponse,
            "UNIMPLEMENTED: the server answered with more than one message",
        },
        .{
            &[_]Server.Frame{ begin, hi, .{ .trailers = &.{} } },
            error.InvalidResponse,
            "UNKNOWN: the answer ended without a status",
        },
        .{
            &[_]Server.Frame{ begin, .{ .data = "\x00\x00\x00\x00\x09cut" }, ok },
            error.InvalidResponse,
            "INTERNAL: a message is cut off",
        },
        .{
            &[_]Server.Frame{ begin, .{ .data = "\x01\x00\x00\x00\x00" }, ok },
            error.InvalidResponse,
            "INTERNAL: a message is compressed, and it is not said how",
        },
        .{
            &[_]Server.Frame{ begin, .{ .data = "\x00\x00\x00\x03\xe9" } },
            error.TooLarge,
            "RESOURCE_EXHAUSTED: a message of 1001 bytes, and 1000 are taken",
        },
        .{
            &[_]Server.Frame{ gzipped, .{ .data = bomb } },
            error.TooLarge,
            "RESOURCE_EXHAUSTED: a message of more than 1000 bytes",
        },
        .{
            &[_]Server.Frame{ gzipped, .{ .data = "\x01\x00\x00\x00\x02hi" } },
            error.InvalidResponse,
            "INTERNAL: a message cannot be decompressed",
        },
        .{
            &[_]Server.Frame{.{ .reset = .enhance_your_calm }},
            error.RequestFailed,
            "RESOURCE_EXHAUSTED: the server broke off the call (enhance_your_calm)",
        },
    }) |case| {
        var f: Fixture = undefined;
        try f.start(&.{case[0]});
        defer f.stop();
        f.client.max_message = 1000;
        f.client.compression = &compression.gzip;
        try f.expectFailure(case[1], case[2]);
    }
}

test "messages both ways, and a call that is left" {
    var f: Fixture = undefined;
    try f.start(&.{ &.{ begin, hi, .{ .data = "\x00\x00\x00\x00\x00\x00" }, .{
        .data = "\x00\x00\x00\x01!",
    }, ok }, &.{ begin, hi, .wait } });
    defer f.stop();
    const arena = f.state.allocator();
    const call = try f.client.open(arena, .{ .path = "/a.B/Talk" });
    try testing.expect(try call.send("one"));
    try testing.expect(try call.send("two"));
    try call.finish();
    try testing.expectEqualStrings("hi", (try call.receive(arena)).?);
    try testing.expectEqualStrings("", (try call.receive(arena)).?);
    try testing.expectEqualStrings("!", (try call.receive(arena)).?);
    try testing.expectEqual(null, try call.receive(arena));
    try testing.expectEqual(null, try call.receive(arena));
    try testing.expectEqualStrings("grpc-status", call.trailers()[0].name);
    call.close();
    try f.server.expectSeen("\n\x00\x00\x00\x00\x03one\x00\x00\x00\x00\x03two\n");

    const left = try f.client.open(arena, .{
        .path = "/a.B/Talk",
        .timeout = .fromMilliseconds(200),
    });
    try left.finish();
    try testing.expectEqualStrings("hi", (try left.receive(arena)).?);
    try testing.expectError(error.Timeout, left.receive(arena));
    try testing.expectEqual(.deadline_exceeded, f.client.failure.?.code);
    left.close();
}

test "a server that keeps the deadline itself is as late" {
    var f: Fixture = undefined;
    try f.start(&.{&.{ .{ .pause = .fromMilliseconds(20) }, .{ .reset = .cancel } }});
    defer f.stop();
    f.client.timeout = .fromMilliseconds(10);
    try f.expectFailure(error.Timeout, "DEADLINE_EXCEEDED: the call took longer than it may");
}

test "a server that is not there is tried again, and then given up" {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(testing.io, .{});
    const port = listener.socket.address.getPort();
    listener.deinit(testing.io);
    var buffer: [64]u8 = undefined;
    var channel: Channel = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{port}),
    };
    defer channel.deinit();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var trace: Io.Writer.Allocating = .init(state.allocator());
    var client: Client = .{
        .channel = &channel,
        .retry = .{ .delay = .fromMilliseconds(1), .attempts = 3 },
        .trace = .to(&trace.writer),
    };
    const result = client.unary(state.allocator(), .{ .path = "/a.B/C" }, "");
    try testing.expectError(error.RequestFailed, result);
    try testing.expectEqualStrings("the connection was refused", client.failure.?.message);
    try testing.expectEqual(3, std.mem.count(u8, trace.written(), "* ConnectionRefused"));
    try testing.expectEqual(2, std.mem.count(u8, trace.written(), "* again in"));
}
