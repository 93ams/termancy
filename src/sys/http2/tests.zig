//! `Session` against frames written here, and `Connection` against a server that says what each
//! test tells it.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Session = @import("Session.zig");
const Connection = @import("Connection.zig");
const Transport = @import("Transport.zig");

const ack = 1;
const end_stream = 1;
const end_headers = 4;

/// A frame as the server sends it.
inline fn frame(
    comptime kind: u8,
    comptime flags: u8,
    comptime id: u32,
    comptime text: []const u8,
) []const u8 {
    return comptime std.mem.toBytes(std.mem.nativeToBig(u24, text.len))[0..3].* ++
        [2]u8{ kind, flags } ++ std.mem.toBytes(std.mem.nativeToBig(u32, id)) ++ text;
}

inline fn times(comptime text: []const u8, comptime n: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        var out: []const u8 = "";
        for (0..n) |_| out = out ++ text;
        return out;
    }
}

const settings = frame(4, 0, 0, "");
/// `:status: 200`, then `a: b`.
const ok = "\x88\x00\x01a\x01b";

const Fixture = struct {
    session: Session,
    now: Io.Timestamp = .zero,

    fn init(options: Session.Options) !Fixture {
        var f: Fixture = .{ .session = try .init(testing.allocator, options) };
        f.session.out.clearRetainingCapacity();
        return f;
    }

    fn deinit(f: *Fixture) void {
        while (f.session.streams.count() > 0) f.session.close(f.session.streams.values()[0]);
        f.session.deinit();
    }

    fn open(f: *Fixture) !*Session.Stream {
        return f.session.open(&.{.{ .name = ":method", .value = "POST" }});
    }

    fn feed(f: *Fixture, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const head: Session.Head = .parse(rest[0..9]);
            try f.session.check(head);
            try f.session.receive(head, rest[9..][0..head.len], f.now);
            rest = rest[9 + head.len ..];
        }
    }

    /// What was queued, which must be `expected`.
    fn expectSent(f: *Fixture, expected: []const u8) !void {
        defer f.session.out.clearRetainingCapacity();
        try testing.expectEqualSlices(u8, expected, f.session.out.items);
    }

    fn expectBroken(f: *Fixture, code: Session.Code, bytes: []const u8) !void {
        try testing.expectError(error.Broken, f.feed(bytes));
        try testing.expectEqual(code, f.session.failure.?.code);
        const out = f.session.out.items;
        // The last thing sent is a GOAWAY with the code.
        try testing.expectEqual(7, out[out.len - 17 ..][3]);
        try testing.expectEqual(@backingInt(code), out[out.len - 1]);
    }
};

test "what a client says first" {
    var s: Session = try .init(testing.allocator, .{ .window = 0x10000, .max_headers = 0x4000 });
    defer s.deinit();
    try testing.expectEqualSlices(u8, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" ++ frame(4, 0, 0, //
        "\x00\x02\x00\x00\x00\x00" ++ "\x00\x04\x00\x01\x00\x00" ++ "\x00\x06\x00\x00\x40\x00") ++
        frame(8, 0, 0, "\x00\xff\x00\x01"), s.out.items);
}

test "a request and its answer, in frames of every shape" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const s = try f.open();
    try f.expectSent(frame(1, end_headers, 1, "\x20\x83"));
    try testing.expectEqual(2, try f.session.send(s, "hi", false));
    try testing.expectEqual(0, try f.session.send(s, "", true));
    try f.expectSent(frame(0, 0, 1, "hi") ++ frame(0, end_stream, 1, ""));
    try testing.expect(s.finished);

    try f.feed(settings ++ frame(4, ack, 0, "") ++ frame(6, 0, 0, "12345678"));
    try f.expectSent(frame(4, ack, 0, "") ++ frame(6, ack, 0, "12345678"));
    // An interim answer, then one padded, with a priority, in three parts.
    try f.feed(frame(1, end_headers, 1, "\x08\x03103") ++
        frame(1, 0x28, 1, "\x02" ++ "\x00\x00\x00\x00\x10" ++ ok[0..1] ++ "\x00\x00") ++
        frame(9, 0, 1, ok[1..2]) ++ frame(9, end_headers, 1, ok[2..]));
    try testing.expectEqual(200, s.status);
    try testing.expectEqualStrings("a", s.head.?[0].name);
    try f.feed(frame(0, 8, 1, "\x03abc\x00\x00\x00") ++ frame(0, 0, 1, "def") ++
        frame(0xee, 0xff, 1, "?") ++ frame(2, 0, 1, "\x00\x00\x00\x00\x10"));
    try testing.expectEqualStrings("abcdef", s.unread());
    try f.session.read(s, 4);
    try testing.expectEqualStrings("ef", s.unread());
    try f.feed(frame(1, end_headers | end_stream, 1, "\x00\x01t\x011"));
    try testing.expect(s.ended);
    try testing.expectEqualStrings("t", s.trailers.?[0].name);
    f.session.close(s);
    try f.expectSent("");
    // What still comes for it is ignored, and a stream not over is canceled.
    try f.feed(frame(0, 0, 1, "late") ++ frame(3, 0, 1, "\x00\x00\x00\x00") ++
        frame(8, 0, 1, "\x00\x00\x00\x01"));
    f.session.close(try f.open());
    try f.expectSent(frame(1, end_headers, 3, "\x83") ++ frame(3, 0, 3, "\x00\x00\x00\x08"));
}

test "nothing is sent beyond a window, whichever way it changes" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const s = try f.open();
    const text = times("0123456789abcdef", 5000); // 80000
    var sent = try f.session.send(s, text, true);
    // The queue has the headers already.
    try testing.expectEqual(65536 - 11, sent);
    f.session.out.clearRetainingCapacity();
    sent += try f.session.send(s, text[sent..], true);
    try testing.expectEqual(65535, sent);
    try testing.expectEqual(0, try f.session.send(s, text[sent..], true));
    f.session.out.clearRetainingCapacity();
    // 100 less for each stream; then 150 more for this one, and only then for all.
    try f.feed(frame(4, 0, 0, "\x00\x04\x00\x00\xff\x9b"));
    try testing.expectEqual(-100, s.send_window);
    try f.feed(frame(8, 0, 1, "\x00\x00\x00\x96"));
    try testing.expectEqual(0, try f.session.send(s, text[sent..], true));
    try f.feed(frame(8, 0, 0, "\x00\x00\xff\xff"));
    try testing.expectEqual(50, try f.session.send(s, text[sent..], true));
    try f.expectBroken(.flow_control_error, frame(8, 0, 0, "\x7f\xff\xff\xff"));
}

test "what is read is credited, and no more is kept than the window" {
    var f: Fixture = try .init(.{ .window = 100 });
    defer f.deinit();
    const s = try f.open();
    f.session.out.clearRetainingCapacity();
    try f.feed(settings ++ frame(1, end_headers, 1, ok) ++ frame(0, 0, 1, times("x", 60)));
    f.session.out.clearRetainingCapacity();
    try f.session.read(s, 49);
    try f.expectSent("");
    try f.session.read(s, 1);
    try f.expectSent(frame(8, 0, 1, "\x00\x00\x00\x32"));
    try f.feed(frame(0, 0, 1, times("y", 90)));
    try testing.expectEqualStrings("xxxxxxxxxx" ++ times("y", 90), s.unread());
    // One stream's fault, not the connection's.
    try f.feed(frame(0, 0, 1, "z"));
    try testing.expectEqual(.flow_control_error, s.reset.?.code);
    try f.expectSent(frame(3, 0, 1, "\x00\x00\x00\x03"));
    try f.feed(frame(0, 0, 1, "z"));
    // Many closed streams' data still counts for the connection, which is credited.
    for (0..600) |_| try f.feed(frame(0, 0, 1, times("0123456789abcdef", 1000)));
    try testing.expect(f.session.receive_window >= 1 << 23);
}

test "as many streams as the server takes, and none after a GOAWAY" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    try f.feed(frame(4, 0, 0, "\x00\x03\x00\x00\x00\x02"));
    const a = try f.open();
    const b = try f.open();
    try testing.expectError(error.Full, f.open());
    try f.feed(frame(3, 0, 3, "\x00\x00\x00\x07"));
    try testing.expect(b.reset.?.unprocessed);
    const c = try f.open();
    try f.feed(frame(7, 0, 0, "\x00\x00\x00\x01\x00\x00\x00\x0btoo many"));
    try testing.expect(c.reset.?.unprocessed);
    try testing.expectEqual(null, a.reset);
    try testing.expectEqualStrings("too many", f.session.debug());
    try testing.expectError(error.GoingAway, f.open());
    // The one before it goes on.
    try f.feed(frame(1, end_headers | end_stream, 1, ok));
    try testing.expect(a.ended);
}

test "large headers are split, and too large ones refused" {
    var f: Fixture = try .init(.{ .max_headers = 1000 });
    defer f.deinit();
    const s = try f.session.open(&.{.{ .name = "a", .value = times("0123456789", 2000) }});
    const out = f.session.out.items;
    try testing.expectEqual(1, out[3]);
    try testing.expectEqual(0, out[4]);
    try testing.expectEqual(9, out[9 + 16384 ..][3]);
    try testing.expectEqual(end_headers, out[9 + 16384 ..][4]);
    f.session.out.clearRetainingCapacity();
    // Small when compressed: one stream's fault.
    try f.feed(settings ++ frame(1, end_headers, 1, "\x88\x40\x01a\x7f\x81\x02" ++
        times("x", 384) ++ "\xbe\xbe\xbe"));
    try testing.expectEqualStrings("the headers are too large", s.reset.?.message);
    // The table is still right.
    const next = try f.open();
    try f.feed(frame(1, end_headers, 3, "\x88\xbe"));
    try testing.expectEqual(384, next.head.?[0].value.len);
    try f.expectBroken(.enhance_your_calm, frame(1, 0, 3, times("x", 600)) ++
        frame(9, 0, 3, times("x", 600)));
}

test "answers that are not are refused, one stream at a time" {
    for ([_][]const u8{
        frame(0, 0, 1, "data first"),
        frame(1, end_headers, 1, "\x00\x01a\x01b"), // no status
        frame(1, end_headers, 1, "\x88\x88"),
        frame(1, end_headers, 1, "\x08\x0320x"),
        frame(1, end_headers, 1, "\x88\x00\x01A\x01b"),
        frame(1, end_headers, 1, "\x88\x00\x01a\x03b\r\n"),
        frame(1, end_headers, 1, "\x88\x00\x0aconnection\x01b"),
        frame(1, end_headers | end_stream, 1, "\x08\x03103"),
        frame(1, end_headers, 1, ok) ++ frame(1, end_headers, 1, "\x00\x01a\x01b"),
        frame(1, end_headers, 1, ok) ++ frame(1, end_headers | end_stream, 1, ok),
        frame(8, 0, 1, "\x00\x00\x00\x00"),
    }) |bytes| {
        var f: Fixture = try .init(.{});
        defer f.deinit();
        const s = try f.open();
        try f.feed(settings);
        try f.feed(bytes);
        try testing.expectEqual(.protocol_error, s.reset.?.code);
        try testing.expect(!s.reset.?.unprocessed);
    }
}

test "a server that breaks the protocol is left" {
    for ([_]struct { Session.Code, []const u8 }{
        .{ .protocol_error, "HTTP/1.1 400 Bad Request\r\n\r\n" },
        .{ .protocol_error, frame(6, 0, 0, "12345678") },
        .{ .protocol_error, frame(4, ack, 0, "") },
        .{ .frame_size_error, settings ++ "\x00\x40\x01\x00\x00\x00\x00\x00\x01" },
        .{ .protocol_error, settings ++ frame(0, 0, 0, "x") },
        .{ .protocol_error, settings ++ frame(0, 0, 2, "x") },
        .{ .protocol_error, settings ++ frame(1, end_headers, 3, ok) },
        .{ .protocol_error, settings ++ frame(3, 0, 5, "\x00\x00\x00\x00") },
        .{ .protocol_error, settings ++ frame(5, end_headers, 1, "\x00\x00\x00\x02") },
        .{ .protocol_error, settings ++ frame(9, end_headers, 1, ok) },
        .{ .protocol_error, settings ++ frame(1, 0, 1, ok) ++ frame(0, 0, 1, "x") },
        .{ .protocol_error, settings ++ frame(1, 0, 1, ok) ++ frame(9, 0, 3, "x") },
        .{ .protocol_error, settings ++ frame(0, 8, 1, "\x01") },
        .{ .protocol_error, settings ++ frame(0, 8, 1, "") },
        .{ .frame_size_error, settings ++ frame(1, 0x24, 1, "\x00") },
        .{ .frame_size_error, settings ++ frame(3, 0, 1, "\x00") },
        .{ .frame_size_error, settings ++ frame(6, 0, 0, "1") },
        .{ .protocol_error, settings ++ frame(6, 0, 1, "12345678") },
        .{ .frame_size_error, settings ++ frame(7, 0, 0, "1") },
        .{ .frame_size_error, settings ++ frame(8, 0, 0, "1") },
        .{ .protocol_error, settings ++ frame(8, 0, 0, "\x00\x00\x00\x00") },
        .{ .frame_size_error, frame(4, 0, 0, "1") },
        .{ .protocol_error, frame(4, 0, 1, "") },
        .{ .frame_size_error, settings ++ frame(4, ack, 0, "123456") },
        .{ .protocol_error, frame(4, 0, 0, "\x00\x02\x00\x00\x00\x01") },
        .{ .flow_control_error, frame(4, 0, 0, "\x00\x04\x80\x00\x00\x00") },
        .{ .protocol_error, frame(4, 0, 0, "\x00\x05\x00\x00\x00\x01") },
        .{ .compression_error, settings ++ frame(1, end_headers, 1, "\xff") },
        .{ .stream_closed, settings ++ frame(1, end_headers | end_stream, 1, ok) ++
            frame(0, 0, 1, "x") },
        // Floods, each of frames that are right one by one.
        .{ .enhance_your_calm, settings ++ times(frame(6, 0, 0, "12345678"), 1001) },
        .{ .enhance_your_calm, times(settings, 1001) },
        .{ .enhance_your_calm, settings ++ frame(1, end_headers, 1, ok) ++
            times(frame(0, 0, 1, ""), 1001) },
        .{ .enhance_your_calm, settings ++ frame(1, 0, 1, ok) ++
            times(frame(9, 0, 1, ""), 1001) },
        .{ .enhance_your_calm, settings ++ times(frame(3, 0, 1, "\x00\x00\x00\x08"), 1003) },
        .{ .enhance_your_calm, settings ++ times(frame(1, end_headers, 1, "\x08\x03100"), 1001) },
        .{ .enhance_your_calm, settings ++ times(frame(8, 0, 0, "\x00\x00\x00\x01"), 1001) },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var f: Fixture = try .init(.{});
        defer f.deinit();
        _ = try f.open();
        try f.expectBroken(case[0], case[1]);
        try testing.expectError(error.Broken, f.feed(settings));
        try testing.expectError(error.GoingAway, f.open());
    }
}

test "a server may ask now and then for as long as it likes" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    try f.feed(settings);
    for (0..10) |_| {
        for (0..900) |_| try f.feed(frame(6, 0, 0, "12345678"));
        f.session.out.clearRetainingCapacity();
        f.now = f.now.addDuration(.fromSeconds(1));
    }
}

// -- Connection ----------------------------------------------------------------------------

/// A server for one connection, which `script` answers.
const Peer = struct {
    listener: Io.net.Server,
    serving: Io.Future(anyerror!void),
    connection: *Connection,

    const Script = fn (r: *Io.Reader, w: *Io.Writer) anyerror!void;

    fn init(comptime script: Script, options: Connection.Options) !Peer {
        const io = testing.io;
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
        var serving = try io.concurrent(serve(script), .{try listener.accept(io)});
        errdefer _ = serving.cancel(io) catch {};
        const transport: Transport = try .plain(testing.allocator, io, stream);
        return .{
            .listener = listener,
            .serving = serving,
            .connection = try .init(testing.allocator, io, transport, options),
        };
    }

    fn serve(comptime script: Script) fn (stream: Io.net.Stream) anyerror!void {
        return struct {
            fn call(stream: Io.net.Stream) anyerror!void {
                defer stream.close(testing.io);
                var in: [Transport.min_buffer]u8 = undefined;
                var out: [1024]u8 = undefined;
                var r = stream.reader(testing.io, &in);
                var w = stream.writer(testing.io, &out);
                _ = try r.interface.takeArray(Session.preface.len);
                try w.interface.writeAll(settings);
                try script(&r.interface, &w.interface);
                try w.interface.flush();
                // What is left unread would reset the connection, and lose what was sent.
                try stream.shutdown(testing.io, .send);
                _ = r.interface.discardRemaining() catch {};
            }
        }.call;
    }

    fn deinit(p: *Peer) void {
        p.connection.deinit();
        p.serving.await(testing.io) catch |err| std.debug.panic("the server: {t}", .{err});
        p.listener.deinit(testing.io);
    }

    /// The payload of the next frame of `kind`, passing over others.
    fn next(r: *Io.Reader, kind: u8) !struct { Session.Head, []const u8 } {
        while (true) {
            const head: Session.Head = .parse(try r.takeArray(9));
            const payload = try r.take(head.len);
            if (@backingInt(head.type) == kind) return .{ head, payload };
        }
    }
};

const second: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
const post = &[_]Session.Field{.{ .name = ":method", .value = "POST" }};

test "more than the windows hold, both ways at once, on several streams" {
    var p: Peer = try .init(struct {
        /// Sends all it gets back.
        fn script(r: *Io.Reader, w: *Io.Writer) !void {
            var over: usize = 0;
            while (over < 3) {
                const head: Session.Head = .parse(try r.takeArray(9));
                const payload = try r.take(head.len);
                var reply = head;
                switch (head.type) {
                    .headers => {
                        reply.len = 1;
                        try writeFrame(w, reply, "\x88");
                    },
                    .data => {
                        try writeFrame(w, head, payload);
                        over += head.flags & end_stream;
                    },
                    // As fast as what is sent back is read.
                    .window_update => try writeFrame(w, head, payload),
                    else => {},
                }
                if (r.bufferedLen() == 0) try w.flush();
            }
        }

        fn writeFrame(w: *Io.Writer, head: Session.Head, payload: []const u8) !void {
            try w.writeAll(&head.write());
            try w.writeAll(payload);
        }
    }.script, .{ .session = .{ .window = 65535 } });
    defer p.deinit();
    const c = p.connection;
    const io = testing.io;
    const Echo = struct {
        fn give(connection: *Connection, s: *Session.Stream, seed: u8) !void {
            var bytes: [1000]u8 = @splat(seed);
            for (0..500) |i| {
                bytes[0] = @truncate(i);
                try testing.expect(try connection.send(s, &bytes, false, second));
            }
            _ = try connection.send(s, "", true, second);
        }

        fn run(connection: *Connection, seed: u8) !void {
            const s = try connection.open(post, second);
            defer connection.close(s);
            var giving = try testing.io.concurrent(give, .{ connection, s, seed });
            defer giving.cancel(testing.io) catch {};
            try connection.waitHead(s, second);
            var buffer: [777]u8 = undefined;
            var total: usize = 0;
            while (true) {
                const len = try connection.read(s, &buffer, second);
                if (len == 0) break;
                for (buffer[0..len], total..) |b, at| {
                    const expected = if (at % 1000 == 0) @as(u8, @truncate(at / 1000)) else seed;
                    try testing.expectEqual(expected, b);
                }
                total += len;
            }
            try testing.expectEqual(500_000, total);
            try giving.await(testing.io);
        }
    };
    var tasks: [3]Io.Future(anyerror!void) = undefined;
    for (&tasks, 1..) |*task, i|
        task.* = try io.concurrent(struct {
            fn run(connection: *Connection, seed: u8) anyerror!void {
                return Echo.run(connection, seed);
            }
        }.run, .{ c, @as(u8, @intCast(i)) });
    var result: anyerror!void = {};
    for (&tasks) |*task| task.await(io) catch |err| {
        result = err;
    };
    try result;
}

test "a server that reads nothing until all that it has to say is taken" {
    // More than the system keeps for a connection, so that the server's writes wait for our reads
    // while ours wait for the server's.
    const size = 15 << 20;
    const piece = 1 << 14;
    var p: Peer = try .init(struct {
        fn script(r: *Io.Reader, w: *Io.Writer) !void {
            _ = try Peer.next(r, 1);
            const large = "\x3f\xff\xff\xff";
            try w.writeAll(frame(4, 0, 0, "\x00\x04" ++ large) ++ frame(8, 0, 0, large));
            try w.writeAll(frame(1, end_headers, 1, ok));
            var bytes: [piece]u8 = @splat('d');
            for (0..size / piece) |i| {
                try w.writeAll(&(Session.Head{
                    .len = piece,
                    .type = .data,
                    .id = 1,
                }).write());
                try w.writeAll(&bytes);
                // Each wants an answer.
                if (i % 2 == 0) try w.writeAll(frame(6, 0, 0, "12345678"));
            }
            try w.flush();
            var got: usize = 0;
            var pongs: usize = 0;
            while (got < size) {
                const head: Session.Head = .parse(try r.takeArray(9));
                const payload = try r.take(head.len);
                switch (head.type) {
                    .data => {
                        got += payload.len;
                        // Slowly.
                        if (got % (1 << 20) < payload.len)
                            try testing.io.sleep(.fromMilliseconds(2), .awake);
                    },
                    .ping => pongs += 1,
                    else => {},
                }
            }
            while (pongs < size / piece / 2) : (pongs += 1) _ = try Peer.next(r, 6);
            try w.writeAll(frame(0, end_stream, 1, ""));
        }
    }.script, .{ .session = .{ .window = 1 << 24 } });
    defer p.deinit();
    const c = p.connection;
    const s = try c.open(post, second);
    defer c.close(s);
    var why: [100]u8 = undefined;
    errdefer std.debug.print("{?s}\n", .{c.failure(&why)});
    var giving = try testing.io.concurrent(struct {
        fn give(connection: *Connection, stream: *Session.Stream) anyerror!void {
            var bytes: [piece]u8 = @splat('u');
            for (0..size / piece) |_|
                if (!try connection.send(stream, &bytes, false, second)) return error.NotSent;
        }
    }.give, .{ c, s });
    defer giving.cancel(testing.io) catch {};
    var buffer: [piece]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const len = try c.read(s, &buffer, second);
        if (len == 0) break;
        total += len;
    }
    try testing.expectEqual(size, total);
    try giving.await(testing.io);
}

test "the last that a server said is read, though nothing can be sent to it any more" {
    // It refuses what it was asked, and closes without reading the rest.
    const Refusing = struct {
        reader: *Io.Reader,
        failed: Io.Event = .unset,

        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn fill(context: *anyopaque) Io.Reader.Error!void {
            const t = from(context);
            t.failed.wait(testing.io) catch return error.ReadFailed;
            // The writing task is through with its error by then.
            testing.io.sleep(.fromMilliseconds(20), .awake) catch return error.ReadFailed;
            return t.reader.fillMore();
        }
        fn write(context: *anyopaque, bytes: []const u8) Io.Writer.Error!void {
            if (std.mem.find(u8, bytes, "body") == null) return;
            from(context).failed.set(testing.io);
            return error.WriteFailed;
        }
        fn finish(_: *anyopaque) void {}
        fn cause(_: *anyopaque) ?anyerror {
            return error.ConnectionResetByPeer;
        }
        fn deinit(_: *anyopaque) void {}
    };
    const said = settings ++ frame(1, end_headers, 1, ok) ++ frame(0, end_stream, 1, "no");
    var in: Io.Reader = .fixed(said);
    var buffer: [Transport.min_buffer]u8 = undefined;
    var limited: Io.Reader.Limited = .init(&in, .unlimited, &buffer);
    var refusing: Refusing = .{ .reader = &limited.interface };
    const c: *Connection = try .init(testing.allocator, testing.io, .{
        .context = &refusing,
        .reader = &limited.interface,
        .vtable = &.{
            .fill = Refusing.fill,
            .write = Refusing.write,
            .finish = Refusing.finish,
            .cause = Refusing.cause,
            .deinit = Refusing.deinit,
        },
    }, .{});
    defer c.deinit();
    const s = try c.open(post, second);
    defer c.close(s);
    try testing.expect(try c.send(s, "body", false, second));
    try c.waitHead(s, second);
    var got: [10]u8 = undefined;
    try testing.expectEqualStrings("no", got[0..try c.read(s, &got, second)]);
    try testing.expectEqual(0, try c.read(s, &got, second));
    try testing.expect(!c.isOpen());
}

test "a deadline, a cancellation, and a server that goes" {
    var p: Peer = try .init(struct {
        fn script(r: *Io.Reader, w: *Io.Writer) !void {
            _ = try Peer.next(r, 1);
            // The deadline: canceled.
            const reset = try Peer.next(r, 3);
            try testing.expectEqual(1, reset[0].id);
            try testing.expectEqualStrings("\x00\x00\x00\x08", reset[1]);
            _ = try Peer.next(r, 1);
            try w.writeAll(frame(1, end_headers, 3, ok) ++ frame(0, 0, 3, "half"));
        }
    }.script, .{});
    defer p.deinit();
    const c = p.connection;
    const soon: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } };
    const late = try c.open(post, second);
    try testing.expectError(error.Timeout, c.waitHead(late, soon));
    c.close(late);
    const cut = try c.open(post, second);
    defer c.close(cut);
    try c.waitHead(cut, second);
    var buffer: [100]u8 = undefined;
    try testing.expectEqual(4, try c.read(cut, &buffer, second));
    try testing.expectError(error.Broken, c.read(cut, &buffer, second));
    try testing.expectEqualStrings("the server closed the connection", c.failure(&buffer).?);
    try testing.expect(!c.isOpen());
    try testing.expectError(error.GoingAway, c.open(post, second));
}

test "a silent server is asked, and then given up" {
    var p: Peer = try .init(struct {
        fn script(r: *Io.Reader, w: *Io.Writer) !void {
            _ = try Peer.next(r, 1);
            try w.flush();
            const ping = try Peer.next(r, 6);
            try w.writeAll(frame(6, ack, 0, "termancy"));
            try w.flush();
            try testing.expectEqualStrings("termancy", ping[1]);
            _ = try Peer.next(r, 6);
            _ = try Peer.next(r, 7);
        }
    }.script, .{
        .keepalive = .fromMilliseconds(30),
        .keepalive_timeout = .fromMilliseconds(300),
    });
    defer p.deinit();
    const s = try p.connection.open(post, second);
    defer p.connection.close(s);
    try testing.expectError(error.Broken, p.connection.waitHead(s, second));
    try testing.expectEqualStrings(
        "the server gives no sign of life",
        p.connection.failure(&.{}).?,
    );
}
