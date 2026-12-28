//! The client against the server, in one process over loopback TCP: commands, exit
//! status, terminals, flow control on a large transfer, host key checks, forwarding, and
//! logins through an ssh-agent.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const keys = @import("keys.zig");
const certificate = @import("certificate.zig");
const connection = @import("connection.zig");
const known_hosts = @import("known_hosts.zig");
const Server = @import("Server.zig");
const Client = @import("Client.zig");
const SftpClient = @import("SftpClient.zig");
const Agent = @import("Agent.zig");
const ctap = @import("../security/ctap.zig");
const files = @import("../system/files.zig");
const wire = @import("wire.zig");
const transport = @import("transport.zig");

const big = 5 * 1024 * 1024;

fn handler(_: ?*anyopaque, s: *Server.Session) anyerror!void {
    const command = s.command orelse {
        // A shell: say what terminal, then report one resize and end.
        const pty = s.pty.?;
        var line: [64]u8 = undefined;
        try s.write(try std.fmt.bufPrint(&line, "{s} {d}x{d}\r\n", .{
            pty.term,
            pty.size.width,
            pty.size.height,
        }));
        while (true) switch (try s.next(.none)) {
            .resize => |size| {
                try s.write(try std.fmt.bufPrint(&line, "now {d}x{d}\r\n", .{
                    size.width,
                    size.height,
                }));
                return;
            },
            .closed => return,
            else => {},
        };
    };
    if (std.mem.eql(u8, command, "sink")) {
        // Counts the input, then sends as much back.
        var n: usize = 0;
        while (true) switch (try s.next(.none)) {
            .data => |d| n += d.len,
            .eof, .closed => break,
            else => {},
        };
        var chunk: [65536]u8 = @splat('x');
        var left = n;
        while (left > 0) {
            const k = @min(left, chunk.len);
            try s.write(chunk[0..k]);
            left -= k;
        }
        return;
    }
    if (std.mem.eql(u8, command, "echo")) {
        // Sends the input back as it comes.
        while (true) switch (try s.next(.none)) {
            .data => |d| try s.write(d),
            .eof, .closed => return,
            else => {},
        };
    }
    try s.write(command);
    try s.writeStderr(s.getEnv("GREETING") orelse "none");
    s.exit(3);
}

fn allowAll(_: ?*anyopaque, _: []const u8, _: keys.PublicKey) bool {
    return true;
}

fn allowForward(_: ?*anyopaque, _: []const u8, _: []const u8, _: u16) bool {
    return true;
}

fn trust(_: ?*anyopaque, _: keys.PublicKey) bool {
    return true;
}

fn distrust(_: ?*anyopaque, _: keys.PublicKey) bool {
    return false;
}

const Fixture = struct {
    config: Server.Config,
    listener: Io.net.Server,
    future: Io.Future(anyerror!void) = undefined,

    fn start(f: *Fixture) !void {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        f.listener = try address.listen(testing.io, .{});
        f.future = try testing.io.concurrent(serve, .{f});
    }

    fn serve(f: *Fixture) anyerror!void {
        return Server.serve(testing.allocator, testing.io, &f.listener, &f.config);
    }

    fn stop(f: *Fixture) void {
        _ = f.future.cancel(testing.io) catch {};
        f.listener.deinit(testing.io);
    }

    fn port(f: *const Fixture) u16 {
        return f.listener.socket.address.getPort();
    }

    fn connect(f: *const Fixture, config: Client.Config) !*Client {
        const address = try Io.net.IpAddress.parse("127.0.0.1", f.port());
        const stream = try address.connect(testing.io, .{ .mode = .stream });
        return Client.connect(testing.allocator, testing.io, stream, config);
    }
};

fn hostKey() keys.KeyPair {
    return .fromSeed(@splat(9));
}

test "a command: output, standard error, variables, exit status" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .public_key = allowAll },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const client = try f.connect(.{
        .user = "alice",
        .identity = .{ .ed25519 = .fromSeed(@splat(8)) },
        .verify_host_key = trust,
    });
    defer client.close();
    const result = try client.run(testing.allocator, "hello there");
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("hello there", result.stdout);
    try testing.expectEqualStrings("none", result.stderr);
    try testing.expectEqual(3, result.status);

    const s = try client.session();
    defer s.close();
    try s.env("GREETING", "hi");
    try s.exec("again");
    var err: [16]u8 = undefined;
    var err_len: usize = 0;
    while (true) switch (try s.read(.none)) {
        .stderr => |d| {
            @memcpy(err[err_len..][0..d.len], d);
            err_len += d.len;
        },
        .closed => break,
        else => {},
    };
    try testing.expectEqualStrings("hi", err[0..err_len]);
    try testing.expectEqual(3, s.exitStatus());
}

test "a terminal and a shell, resized" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const client = try f.connect(.{ .user = "bob", .verify_host_key = trust });
    defer client.close();
    const s = try client.session();
    defer s.close();
    try s.pty("xterm-256color", .{ .width = 80, .height = 24 });
    try s.shell();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var resized = false;
    while (true) switch (try s.read(.none)) {
        .data => |d| {
            try out.appendSlice(testing.allocator, d);
            if (!resized and std.mem.indexOfScalar(u8, out.items, '\n') != null) {
                resized = true;
                try s.resize(.{ .width = 100, .height = 40 });
            }
        },
        .closed => break,
        else => {},
    };
    try testing.expectEqualStrings("xterm-256color 80x24\r\nnow 100x40\r\n", out.items);
    try testing.expectEqual(0, s.exitStatus());
}

test "megabytes each way, past both windows" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const client = try f.connect(.{ .user = "carol", .verify_host_key = trust });
    defer client.close();
    const s = try client.session();
    defer s.close();
    try s.exec("sink");
    const chunk: [40000]u8 = @splat('y');
    var sent: usize = 0;
    while (sent < big) : (sent += chunk.len) try s.write(&chunk);
    s.closeInput();
    var got: usize = 0;
    while (true) switch (try s.read(.none)) {
        .data => |d| got += d.len,
        .closed => break,
        else => {},
    };
    try testing.expectEqual(sent, got);
}

test "re-keys started by the client, the server, both at once, and by time" {
    const Rekey = @import("transport.zig").Rekey;
    const small: Rekey = .{ .bytes = 16 * 1024 };
    // Each case: the client's limits, then the server's.
    const cases = [_][2]Rekey{
        .{ small, .{} },
        .{ .{}, small },
        .{ small, small },
        .{ .{ .seconds = 0 }, .{} },
    };
    for (cases) |limits| {
        var f: Fixture = .{
            .config = .{
                .host_key = hostKey(),
                .handler = handler,
                .anyone = true,
                .rekey = limits[1],
            },
            .listener = undefined,
        };
        try f.start();
        defer f.stop();
        const client = try f.connect(.{
            .user = "carol",
            .verify_host_key = trust,
            .rekey = limits[0],
        });
        defer client.close();
        const session_id = client.transport.session_id.?;
        const s = try client.session();
        defer s.close();
        try s.exec("echo");
        // A megabyte, which fits the client's window: the echo needs no reading meanwhile.
        const total = 1024 * 1024;
        var chunk: [8192]u8 = undefined;
        var sent: usize = 0;
        while (sent < total) : (sent += chunk.len) {
            for (&chunk, sent..) |*c, i| c.* = @truncate(i *% 7 +% i / 251);
            try s.write(&chunk);
        }
        s.closeInput();
        var got: usize = 0;
        while (true) switch (try s.read(.none)) {
            .data => |d| for (d) |c| {
                try testing.expectEqual(@as(u8, @truncate(got *% 7 +% got / 251)), c);
                got += 1;
            },
            .closed => break,
            else => {},
        };
        try testing.expectEqual(total, got);
        try testing.expect(client.transport.exchanges > 1);
        try testing.expectEqualSlices(u8, &session_id, &client.transport.session_id.?);
    }
}

test "host keys: refused by the check, and known_hosts" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    try testing.expectError(
        error.HostKeyRejected,
        f.connect(.{ .user = "dave", .verify_host_key = distrust }),
    );

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &path_buffer);
    const path = try std.fmt.allocPrint(
        testing.allocator,
        "{s}/ssh/known_hosts",
        .{path_buffer[0..dir_len]},
    );
    defer testing.allocator.free(path);
    var verifier: known_hosts.Verifier = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .path = path,
        .host = "127.0.0.1",
        .port = f.port(),
    };
    const config: Client.Config = .{
        .user = "dave",
        .verify_host_key = known_hosts.Verifier.check,
        .context = &verifier,
    };
    // Strict: not on file, refused.
    try testing.expectError(error.HostKeyRejected, f.connect(config));
    try testing.expectEqual(.unknown, verifier.found);
    // Accept new: recorded.
    verifier.policy = .accept_new;
    (try f.connect(config)).close();
    try testing.expect(verifier.added);
    // Added on a line of its own to a file whose last one lacks its end.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ssh/known_hosts", .data = "# mine" });
    (try f.connect(config)).close();
    var kept: [16]u8 = undefined;
    const file = try tmp.dir.readFile(testing.io, "ssh/known_hosts", &kept);
    try testing.expectStringStartsWith(file, "# mine\n[127.");
    // Strict again: known.
    verifier.policy = .strict;
    (try f.connect(config)).close();
    try testing.expectEqual(.known, verifier.found);
    // On file in the second of two, the first missing; revoked in either.
    verifier.path = "nothing-here/known_hosts";
    verifier.more_paths = &.{path};
    (try f.connect(config)).close();
    const revoked = try std.fmt.allocPrint(testing.allocator, "{s}/revoked", .{
        path_buffer[0..dir_len],
    });
    defer testing.allocator.free(revoked);
    {
        var line: Io.Writer.Allocating = .init(testing.allocator);
        defer line.deinit();
        try line.writer.writeAll("@revoked * ");
        const blob = hostKey().publicBlob();
        try (try keys.PublicKey.parse(&blob)).writeLine(&line.writer, ""); // no line break
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "revoked", .data = line.written() });
    }
    verifier.path = path;
    verifier.more_paths = &.{revoked};
    try testing.expectError(error.HostKeyRejected, f.connect(config));
    try testing.expectEqual(.revoked, verifier.found);
    verifier.path = revoked;
    verifier.more_paths = &.{path};
    try testing.expectError(error.HostKeyRejected, f.connect(config));
    verifier.path = path;
    verifier.more_paths = &.{};
    // Another key on file for this address and port: changed, refused even accepting new.
    var line: Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    const other_blob = (keys.KeyPair.fromSeed(@splat(10))).publicBlob();
    try known_hosts.writeLine(
        &line.writer,
        "127.0.0.1",
        f.port(),
        try keys.PublicKey.parse(&other_blob),
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ssh/known_hosts", .data = line.written() });
    verifier.policy = .accept_new;
    try testing.expectError(error.HostKeyRejected, f.connect(config));
    try testing.expectEqual(.changed, verifier.found);
}

fn echo(listener: *Io.net.Server) void {
    const stream = listener.accept(testing.io) catch return;
    defer stream.close(testing.io);
    var in_buffer: [256]u8 = undefined;
    var out_buffer: [256]u8 = undefined;
    var r = stream.reader(testing.io, &in_buffer);
    var w = stream.writer(testing.io, &out_buffer);
    _ = r.interface.streamRemaining(&w.interface) catch return;
    w.interface.flush() catch return;
}

fn forward(client: *Client, listener: *Io.net.Server, port: u16) void {
    client.forwardLocal(listener, "127.0.0.1", port) catch {};
}

/// Keeps the last forwarded connection that failed.
const Failures = struct {
    port: std.atomic.Value(u16) = .init(0),
    err: anyerror = error.None,

    fn to(f: *Failures) Client.ForwardFailure {
        return .{ .context = f, .report = report };
    }

    fn report(context: ?*anyopaque, _: []const u8, port: u16, err: anyerror) void {
        const f: *Failures = @ptrCast(@alignCast(context));
        f.err = err;
        f.port.store(port, .release);
    }
};

test "local forwarding (ssh -L): off by default, through when allowed" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var target = try loopback.listen(testing.io, .{});
    defer target.deinit(testing.io);
    var echoing = try testing.io.concurrent(echo, .{&target});
    defer echoing.cancel(testing.io);
    var local = try loopback.listen(testing.io, .{});
    defer local.deinit(testing.io);
    const target_port = target.socket.address.getPort();
    const local_address = try Io.net.IpAddress.parse("127.0.0.1", local.socket.address.getPort());

    {
        // Refused: the server's policy is unset. The local connection is closed.
        var failures: Failures = .{};
        const client = try f.connect(.{
            .user = "erin",
            .verify_host_key = trust,
            .forward_failure = failures.to(),
        });
        defer client.close();
        var forwarding = try testing.io.concurrent(forward, .{ client, &local, target_port });
        defer forwarding.cancel(testing.io);
        const stream = try local_address.connect(testing.io, .{ .mode = .stream });
        defer stream.close(testing.io);
        var buffer: [16]u8 = undefined;
        var r = stream.reader(testing.io, &buffer);
        try testing.expectError(error.EndOfStream, r.interface.takeByte());
        try testing.expectEqual(target_port, failures.port.load(.acquire));
        try testing.expectEqual(error.ChannelRefused, failures.err);
    }

    f.stop();
    f.config.direct_tcpip = allowForward;
    try f.start();
    const client = try f.connect(.{ .user = "erin", .verify_host_key = trust });
    defer client.close();
    var forwarding = try testing.io.concurrent(forward, .{ client, &local, target_port });
    defer forwarding.cancel(testing.io);
    const stream = try local_address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var out_buffer: [16]u8 = undefined;
    var w = stream.writer(testing.io, &out_buffer);
    try w.interface.writeAll("ping through the tunnel");
    try w.interface.flush();
    try stream.shutdown(testing.io, .send);
    var in_buffer: [64]u8 = undefined;
    var r = stream.reader(testing.io, &in_buffer);
    const back = try r.interface.allocRemaining(testing.allocator, .limited(64));
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("ping through the tunnel", back);
}

/// A server that forwards, a client of it, and a listener of `forwardDynamic`'s.
const Proxy = struct {
    f: Fixture,
    failures: Failures,
    client: *Client,
    listener: Io.net.Server,
    proxying: Io.Future(void),

    fn start(p: *Proxy, max_channels: u32) !void {
        p.f = .{ .listener = undefined, .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .direct_tcpip = anywhere,
            .rekey = .{ .bytes = 4 << 20 },
        } };
        try p.f.start();
        p.failures = .{};
        p.client = try p.f.connect(.{
            .user = "ann",
            .verify_host_key = trust,
            .forward_failure = p.failures.to(),
            .max_channels = max_channels,
        });
        p.listener = try any_port.listen(testing.io, .{});
        p.proxying = try testing.io.concurrent(run, .{p});
    }

    const any_port: Io.net.IpAddress = .{ .ip4 = .loopback(0) };

    fn run(p: *Proxy) void {
        p.client.forwardDynamic(&p.listener) catch {};
    }

    fn anywhere(_: ?*anyopaque, _: []const u8, _: []const u8, _: u16) bool {
        return true;
    }

    fn stop(p: *Proxy) void {
        p.proxying.cancel(testing.io);
        p.listener.deinit(testing.io);
        p.client.close();
        p.f.stop();
    }

    /// Asks the proxy for `request` and expects `answer`.
    fn ask(p: *Proxy, request: []const u8, answer: []const u8) !Io.net.Stream {
        const stream = try p.listener.socket.address.connect(testing.io, .{ .mode = .stream });
        errdefer stream.close(testing.io);
        var w = stream.writer(testing.io, &.{});
        try w.interface.writeAll(request);
        var got: [16]u8 = undefined;
        var r = stream.reader(testing.io, &.{});
        try r.interface.readSliceAll(got[0..answer.len]);
        if (!std.mem.eql(u8, answer, got[0..answer.len])) return error.OtherAnswer;
        return stream;
    }

    /// The same for `127.0.0.1`:`port`.
    fn through(p: *Proxy, port: u16) !Io.net.Stream {
        var request = "\x05\x01\x00\x05\x01\x00\x01\x7f\x00\x00\x01??".*;
        std.mem.writeInt(u16, request[11..13], port, .big);
        return p.ask(&request, "\x05\x00" ++ connected);
    }

    const connected = "\x05\x00\x00\x01" ++ no_address;
    const no_address = "\x00\x00\x00\x00\x00\x00";
};

/// Echoes every connection, each on a task of its own.
fn echoAll(listener: *Io.net.Server) void {
    var group: Io.Group = .init;
    defer group.cancel(testing.io);
    while (true) {
        const stream = listener.accept(testing.io) catch return;
        group.concurrent(testing.io, echoOne, .{stream}) catch return;
    }
}

fn echoOne(stream: Io.net.Stream) void {
    defer stream.close(testing.io);
    var in: [16 * 1024]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    var w = stream.writer(testing.io, &.{});
    while (r.interface.peekGreedy(1)) |got| {
        w.interface.writeAll(got) catch return;
        r.interface.toss(got.len);
    } else |_| {}
}

test "a SOCKS proxy (ssh -D): by address and by name, versions 5 and 4a, data sent early" {
    var p: Proxy = undefined;
    try p.start(connection.default_max_channels);
    defer p.stop();
    var target = try Proxy.any_port.listen(testing.io, .{});
    defer target.deinit(testing.io);
    var echoing = try testing.io.concurrent(echoAll, .{&target});
    defer echoing.cancel(testing.io);
    var port: [2]u8 = undefined;
    std.mem.writeInt(u16, &port, target.socket.address.getPort(), .big);
    const none = Proxy.no_address;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "\x05\x01\x00\x05\x01\x00\x01\x7f\x00\x00\x01", "", "\x05\x00\x05\x00\x00\x01" ++ none },
        .{ "\x05\x01\x00\x05\x01\x00\x03\x09localhost", "", "\x05\x00\x05\x00\x00\x01" ++ none },
        .{ "\x04\x01", "\x00\x00\x00\x01me\x00localhost\x00", "\x00\x5a" ++ none },
        .{ "\x04\x01", "\x7f\x00\x00\x01\x00", "\x00\x5a" ++ none },
    }) |case| {
        const before, const after, const answer = case;
        var buffer: [64]u8 = undefined;
        const request = try std.fmt.bufPrint(&buffer, "{s}{s}{s}early ", .{ before, &port, after });
        const stream = try p.ask(request, answer);
        defer stream.close(testing.io);
        var w = stream.writer(testing.io, &.{});
        try w.interface.writeAll("and late");
        // Half closed: what was sent still comes back, then the end.
        try stream.shutdown(testing.io, .send);
        var in: [64]u8 = undefined;
        var r = stream.reader(testing.io, &in);
        const back = try r.interface.allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(back);
        try testing.expectEqualStrings("early and late", back);
    }

    // A port nothing listens on: said to the program and to who started the proxy.
    const gone = try Proxy.any_port.bind(testing.io, .{ .mode = .stream });
    defer gone.close(testing.io);
    const gone_port = gone.address.getPort();
    std.mem.writeInt(u16, &port, gone_port, .big);
    const failed = try p.ask("\x05\x01\x00\x05\x01\x00\x03\x09localhost" ++ port, "\x05\x00" ++
        "\x05\x01\x00\x01" ++ none);
    failed.close(testing.io);
    try testing.expectEqual(gone_port, p.failures.port.load(.acquire));
    try testing.expectEqual(error.ChannelRefused, p.failures.err);
    (try p.ask("\x05\x01\x02", "\x05\xff")).close(testing.io);
}

test "no more connections than `max_channels`, and room again once one ends" {
    var p: Proxy = undefined;
    try p.start(2);
    defer p.stop();
    var target = try Proxy.any_port.listen(testing.io, .{});
    defer target.deinit(testing.io);
    var echoing = try testing.io.concurrent(echoAll, .{&target});
    defer echoing.cancel(testing.io);
    const port = target.socket.address.getPort();
    const one = try p.through(port);
    const two = try p.through(port);
    defer two.close(testing.io);
    try testing.expectError(error.OtherAnswer, p.through(port));
    try testing.expectEqual(error.TooManyChannels, p.failures.err);
    one.close(testing.io);
    for (0..1000) |_| {
        const again = p.through(port) catch {
            try testing.io.sleep(.fromMilliseconds(5), .awake);
            continue;
        };
        break again.close(testing.io);
    } else return error.NoRoom;
}

/// Sends `size` bytes made from `seed`, and expects them back.
fn exchange(stream: Io.net.Stream, seed: u8, size: usize) anyerror!void {
    const io = testing.io;
    const send = struct {
        fn send(to: Io.net.Stream, from: u8, n: usize) anyerror!void {
            var buffer: [8 * 1024]u8 = undefined;
            var w = to.writer(io, &buffer);
            for (0..n) |i| try w.interface.writeByte(from +% @as(u8, @truncate(i *% 7)));
            try w.interface.flush();
            try to.shutdown(io, .send);
        }
    }.send;
    var sending = try io.concurrent(send, .{ stream, seed, size });
    defer _ = sending.cancel(io) catch {};
    var buffer: [8 * 1024]u8 = undefined;
    var r = stream.reader(io, &buffer);
    for (0..size) |i| {
        const wanted = seed +% @as(u8, @truncate(i *% 7));
        if (try r.interface.takeByte() != wanted) return error.Garbled;
    }
    try testing.expectError(error.EndOfStream, r.interface.takeByte());
    try sending.await(io);
}

test "many connections at once, and one that nobody reads does not hold up the others" {
    const io = testing.io;
    var p: Proxy = undefined;
    try p.start(connection.default_max_channels);
    defer p.stop();
    var target = try Proxy.any_port.listen(io, .{});
    defer target.deinit(io);
    var echoing = try io.concurrent(echoAll, .{&target});
    defer echoing.cancel(io);
    const port = target.socket.address.getPort();
    // More than the windows of both ways and what the sockets hold.
    const stuck = try p.through(port);
    defer stuck.close(io);
    const flood = struct {
        fn flood(to: Io.net.Stream) void {
            var w = to.writer(io, &.{});
            const block: [64 * 1024]u8 = @splat('x');
            while (true) w.interface.writeAll(&block) catch return;
        }
    }.flood;
    var flooding = try io.concurrent(flood, .{stuck});
    defer flooding.cancel(io);
    for (0..2) |_| {
        var tasks: [40]Io.Future(anyerror!void) = undefined;
        var streams: [tasks.len]Io.net.Stream = undefined;
        for (&tasks, &streams, 0..) |*task, *stream, i| {
            stream.* = try p.through(port);
            task.* = try io.concurrent(exchange, .{ stream.*, @as(u8, @intCast(i)), 300_000 });
        }
        var result: anyerror!void = {};
        for (&tasks, streams) |*task, stream| {
            task.await(io) catch |err| {
                result = err;
            };
            stream.close(io);
        }
        try result;
    }
    // Nobody took it, and the window is all it may hold.
    const held = p.client.mux.get(0).?;
    try testing.expect(held.inbox.items.len <= connection.window_size);
}

/// Speaks SFTP with the server in `sftp`, or with OpenSSH's over a subprocess's pipes.
fn checkSftp(s: *SftpClient, base: []const u8, tmp: Io.Dir) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const at = struct {
        base: []const u8,
        arena: std.mem.Allocator,
        fn at(self: @This(), name: []const u8) ![]const u8 {
            return std.mem.concat(self.arena, u8, &.{ self.base, "/", name });
        }
    }{ .base = base, .arena = arena };

    const data = try arena.alloc(u8, 3 * 1024 * 1024 + 17);
    var random: std.Random.DefaultPrng = .init(7);
    random.random().bytes(data);
    try tmp.writeFile(testing.io, .{ .sub_path = "local", .data = data });
    const Seen = struct {
        done: u64 = 0,
        total: ?u64 = 0,
        fn report(context: ?*anyopaque, done: u64, total: ?u64) void {
            const seen: *@This() = @ptrCast(@alignCast(context));
            seen.* = .{ .done = done, .total = total };
        }
    };
    var seen: Seen = .{};
    const progress: SftpClient.Progress = .{ .context = &seen, .report = Seen.report };

    try testing.expect(s.can_replace);
    try s.mkdir(try at.at("d"));
    try testing.expectError(error.RemoteFailure, s.mkdir(try at.at("d")));
    try testing.expectError(error.FileNotFound, s.stat(try at.at("none")));
    try testing.expectEqual(.directory, (try s.stat(try at.at("d"))).kind);
    try s.put(tmp, "local", try at.at("d/f"), .{ .progress = progress, .mode = 0o600 });
    try testing.expectEqual(Seen{ .done = data.len, .total = data.len }, seen);
    const st = try s.lstat(try at.at("d/f"));
    try testing.expectEqual(data.len, st.size.?);
    if (builtin.os.tag != .windows) {
        // What the file system makes of the mode; drvfs, for one, keeps none.
        const private: files.WriteOptions = .{ .permissions = files.private_file };
        try files.writeAtomic(testing.io, tmp, "probe", "", private);
        const probe = try tmp.statFile(testing.io, "probe", .{});
        try testing.expectEqual(probe.permissions.toMode() & 0o777, st.mode.?);
    }

    seen = .{};
    try s.get(try at.at("d/f"), tmp, "back", .{ .progress = progress });
    try testing.expectEqual(Seen{ .done = data.len, .total = data.len }, seen);
    const back = try tmp.readFileAlloc(testing.io, "back", arena, .unlimited);
    try testing.expectEqualSlices(u8, data, back);

    // Put again: replaced, and nothing left beside it.
    try tmp.writeFile(testing.io, .{ .sub_path = "local", .data = "less" });
    try s.put(tmp, "local", try at.at("d/f"), .{});
    try testing.expectError(error.FileNotFound, s.put(tmp, "local", try at.at("no/f"), .{}));
    try testing.expectError(error.FileNotFound, s.get(try at.at("no"), tmp, "back", .{}));
    try s.mkdir(try at.at("d/sub"));
    try testing.expectError(error.IsDir, s.get(try at.at("d/sub"), tmp, "back", .{}));
    const over_directory = s.put(tmp, "local", try at.at("d/sub"), .{});
    try testing.expectError(error.RemoteFailure, over_directory);
    try s.put(tmp, "local", try at.at("d/sub/g"), .{});
    const entries = try s.list(arena, try at.at("d"));
    try testing.expectEqual(2, entries.len);
    for (entries) |entry| {
        const dir = std.mem.eql(u8, entry.name, "sub");
        try testing.expect(dir or std.mem.eql(u8, entry.name, "f"));
        const kind: SftpClient.Stat.Kind = if (dir) .directory else .file;
        try testing.expectEqual(kind, entry.stat.kind);
    }

    try tmp.createDir(testing.io, "tree", .default_dir);
    const tree = try tmp.openDir(testing.io, "tree", .{});
    defer tree.close(testing.io);
    try testing.expectEqual(2, (try s.getTree(try at.at("d"), tree, .{})).files);
    try testing.expectEqualStrings(
        "less",
        try tree.readFileAlloc(testing.io, "sub/g", arena, .unlimited),
    );

    var f = try s.open(try at.at("d/f"), .{ .write = true });
    try testing.expectEqual(4, (try f.stat()).size.?);
    try f.write("mo");
    f.offset = 0;
    var buffer: [10]u8 = undefined;
    try testing.expectEqualStrings("moss", buffer[0..try f.read(&buffer)]);
    try f.finish();

    try testing.expectError(error.RemoteFailure, s.rmdir(try at.at("d")));
    try s.rename(try at.at("d/f"), try at.at("d/sub/g"));
    try s.remove(try at.at("d/sub/g"));
    try s.rmdir(try at.at("d/sub"));
    try s.rmdir(try at.at("d"));
}

fn allowListen(_: ?*anyopaque, _: []const u8, address: []const u8, port: u16) bool {
    return std.mem.eql(u8, address, "localhost") and port == 0;
}

/// Says `text` over a new connection to `port`, and expects `back` before its end.
fn expectEcho(port: u16, text: []const u8, back: []const u8) !void {
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var out_buffer: [16]u8 = undefined;
    var w = stream.writer(testing.io, &out_buffer);
    w.interface.writeAll(text) catch {};
    w.interface.flush() catch {};
    stream.shutdown(testing.io, .send) catch {};
    var in_buffer: [64]u8 = undefined;
    var r = stream.reader(testing.io, &in_buffer);
    const got = try r.interface.allocRemaining(testing.allocator, .limited(64));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(back, got);
}

/// Sends nothing itself, and takes what comes more slowly than it is sent.
fn takeSlowly(listener: *Io.net.Server, got: *usize) void {
    const stream = listener.accept(testing.io) catch return;
    defer stream.close(testing.io);
    stream.shutdown(testing.io, .send) catch return;
    var buffer: [64 * 1024]u8 = undefined;
    var r = stream.reader(testing.io, &buffer);
    while (true) {
        r.interface.fill(buffer.len) catch {};
        if (r.interface.bufferedLen() == 0) return;
        got.* += r.interface.bufferedLen();
        r.interface.tossBuffered();
        testing.io.sleep(.fromMilliseconds(6), .awake) catch return;
    }
}

test "forwarded data on its way when both sides are done still arrives" {
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .direct_tcpip = allowForward,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var target = try loopback.listen(testing.io, .{});
    defer target.deinit(testing.io);
    var got: usize = 0;
    var taking = try testing.io.concurrent(takeSlowly, .{ &target, &got });
    defer taking.cancel(testing.io);
    var local = try loopback.listen(testing.io, .{});
    defer local.deinit(testing.io);
    const client = try f.connect(.{ .user = "erin", .verify_host_key = trust });
    defer client.close();
    const port = target.socket.address.getPort();
    var forwarding = try testing.io.concurrent(forward, .{ client, &local, port });
    defer forwarding.cancel(testing.io);
    const stream = try local.socket.address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    // More than the system keeps for the target: when the client is done, up to a window of
    // it is still to be written there.
    const data = try testing.allocator.alloc(u8, 5 * connection.window_size);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    var w = stream.writer(testing.io, &.{});
    try w.interface.writeAll(data);
    try stream.shutdown(testing.io, .send);
    taking.await(testing.io);
    try testing.expectEqual(data.len, got);
}

test "remote forwarding (ssh -R): refused, on a port the server chooses, and canceled" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var target = try loopback.listen(testing.io, .{});
    defer target.deinit(testing.io);
    const target_port = target.socket.address.getPort();
    {
        const client = try f.connect(.{ .user = "lou", .verify_host_key = trust });
        defer client.close();
        const refused = client.forwardRemote("localhost", 0, "127.0.0.1", target_port);
        try testing.expectError(error.Refused, refused);
        try testing.expectEqual(null, client.forwards);
    }
    f.stop();
    f.config.tcpip_forward = allowListen;
    f.config.max_channels = 8;
    try f.start();
    var failures: Failures = .{};
    const client = try f.connect(.{
        .user = "lou",
        .verify_host_key = trust,
        .forward_failure = failures.to(),
    });
    defer client.close();
    try testing.expectError(error.Refused, client.forwardRemote("", 0, "127.0.0.1", target_port));

    const forwarded = try client.forwardRemote("localhost", 0, "127.0.0.1", target_port);
    try testing.expect(forwarded.port != 0);
    var echoing = try testing.io.concurrent(echo, .{&target});
    try expectEcho(forwarded.port, "ping the other way", "ping the other way");
    echoing.await(testing.io);

    // Nothing listens where this one goes: its connections end, and the rest goes on.
    // The port is held all the same, or another program could get it meanwhile.
    const gone = try loopback.bind(testing.io, .{ .mode = .stream });
    defer gone.close(testing.io);
    const gone_port = gone.address.getPort();
    const nowhere = try client.forwardRemote("localhost", 0, "127.0.0.1", gone_port);
    try testing.expect(nowhere.port != forwarded.port);
    try expectClosed(nowhere.port);
    try testing.expectEqual(gone_port, failures.port.load(.acquire));
    try testing.expectEqual(error.ConnectionRefused, failures.err);
    nowhere.cancel();

    // More connections than there are channels: the server cannot open them all.
    var held: [10]Io.net.Stream = undefined;
    const address = try Io.net.IpAddress.parse("127.0.0.1", forwarded.port);
    for (&held) |*stream| stream.* = try address.connect(testing.io, .{ .mode = .stream });
    for (held) |stream| stream.close(testing.io);

    const port = forwarded.port;
    forwarded.cancel();
    try testing.expectEqual(null, client.forwards);
    const again = address.connect(testing.io, .{ .mode = .stream });
    if (again) |stream| {
        stream.close(testing.io);
        std.debug.print("still listening on {d}\n", .{port});
        return error.StillListening;
    } else |_| {}
    // Left for the client to free.
    _ = try client.forwardRemote("localhost", 0, "127.0.0.1", target_port);
}

fn pour(s: Client.Session, total: usize) void {
    const chunk: [32768]u8 = @splat('y');
    var sent: usize = 0;
    while (sent < total) : (sent += chunk.len) s.write(&chunk) catch return;
    s.closeInput();
}

/// Has `socket` buffer little, as a slow connection does.
fn shrink(socket: Io.net.Socket) !void {
    const size: c_int = 64 * 1024;
    const posix = std.posix;
    for ([_]u32{ posix.SO.SNDBUF, posix.SO.RCVBUF }) |option|
        try posix.setsockopt(socket.handle, posix.SOL.SOCKET, option, std.mem.asBytes(&size));
}

test "re-keys while megabytes go both ways at once, over a slow connection" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const total = 4 << 20;
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .rekey = .{ .bytes = 1 << 20 },
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    try shrink(f.listener.socket);
    const client = try f.connect(.{
        .user = "carol",
        .verify_host_key = trust,
        .rekey = .{ .bytes = 1 << 20 },
    });
    defer client.close();
    try shrink(client.link.stream.stream.socket);
    const s = try client.session();
    defer s.close();
    try s.exec("echo");
    var pouring = try testing.io.concurrent(pour, .{ s, total });
    defer pouring.cancel(testing.io);
    var got: usize = 0;
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    while (true) switch (try s.read(limit)) {
        .data => |d| got += d.len,
        .closed => break,
        .timeout => return error.Stalled,
        else => {},
    };
    try testing.expectEqual(total, got);
    try testing.expect(client.transport.exchanges > 2);
}

test "waiting for the end, and hanging up on a server that stopped answering" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    const client = try f.connect(.{ .user = "lou", .verify_host_key = trust });
    defer client.close();
    var waiting = try testing.io.concurrent(Client.wait, .{client});
    try testing.expectError(error.Canceled, waiting.cancel(testing.io));
    waiting = try testing.io.concurrent(Client.wait, .{client});
    f.stop();
    try waiting.await(testing.io);

    // One that lets us in and then does nothing: an open channel is never confirmed.
    const mute = struct {
        fn mute(t: *transport.Transport) anyerror!void {
            _ = try Scripted.expectRequest(t, "none");
            try Scripted.say(t, .{transport.msg.userauth_success});
            try testing.io.sleep(.fromSeconds(60), .awake);
        }
    }.mute;
    var s: Scripted = .{ .listener = undefined, .script = mute };
    try s.start();
    defer s.listener.deinit(testing.io);
    defer s.future.cancel(testing.io) catch {};
    const other = try s.connect(.{ .user = "lou", .verify_host_key = trust });
    defer other.close();
    const loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var local = try loopback.listen(testing.io, .{});
    defer local.deinit(testing.io);
    var forwarding = try testing.io.concurrent(forward, .{ other, &local, 1 });
    const held = try local.socket.address.connect(testing.io, .{ .mode = .stream });
    defer held.close(testing.io);
    // Until its channel is asked for.
    while (other.mux.get(0) == null) try testing.io.sleep(.fromMilliseconds(1), .awake);
    other.hangUp();
    forwarding.cancel(testing.io);
}

test "a send cut off by a cancelation says so" {
    const loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try loopback.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    // Nobody reads from it.
    const stream = try listener.socket.address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var out_buffer: [4096]u8 = undefined;
    var out = stream.writer(testing.io, &out_buffer);
    var in: Io.Reader = .fixed("");
    var t: transport.Transport =
        .initClient(testing.allocator, testing.io, &in, &out.interface, "SSH-2.0-x");
    defer t.deinit();
    t.socket_write_err = &out.err;
    const flood = struct {
        fn flood(to: *transport.Transport) !void {
            const payload: [30_000]u8 = @splat(transport.msg.ignore);
            while (true) try to.send(&payload);
        }
    }.flood;
    var flooding = try testing.io.concurrent(flood, .{&t});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, flooding.cancel(testing.io));
}

/// A connection to `port` is made, and ended by the other side.
fn expectClosed(port: u16) !void {
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var buffer: [16]u8 = undefined;
    var r = stream.reader(testing.io, &buffer);
    try testing.expect(std.meta.isError(r.interface.takeByte()));
}

test "remote forwarding: a server that opens what was not asked for, or answers out of turn" {
    const msg = transport.msg;
    const script = struct {
        var ready: Io.Event = .unset;
        /// The refusal of `id`, which the client's request may come before; whether it did.
        fn refused(t: *transport.Transport, id: u32) !bool {
            var reply = try t.read();
            const asked = reply[0] == msg.global_request;
            if (asked) reply = try t.read();
            try testing.expectEqual(msg.channel_open_failure, reply[0]);
            var r: wire.Reader = .init(reply[1..]);
            try testing.expectEqual(id, try r.int());
            return asked;
        }

        fn script(t: *transport.Transport) anyerror!void {
            _ = try Scripted.expectRequest(t, "none");
            try Scripted.say(t, .{msg.userauth_success});
            // Answers to nothing.
            try t.send(&.{msg.request_success});
            try t.send(&.{msg.request_failure});
            const open = .{ msg.channel_open, "forwarded-tcpip" };
            try Scripted.say(t, open ++ .{ 5, 1000, 1000, "h", 7, "o", 1 });
            _ = try refused(t, 5);
            ready.set(testing.io);
            // Asked for: on h, port 7.
            _ = try t.read();
            try t.send(&.{msg.request_success});
            try Scripted.say(t, open ++ .{ 6, 1000, 1000, "h", 8, "o", 1 });
            var asked = try refused(t, 6);
            try Scripted.say(t, open ++ .{ 7, 1000, 1000, "other", 7, "o", 1 });
            if (try refused(t, 7)) asked = true;
            // Asked for port 0, and told no port.
            if (!asked) _ = try t.read();
            try t.send(&.{msg.request_success});
            while (true) _ = t.read() catch return;
        }
    };
    script.ready = .unset;
    var s: Scripted = .{ .listener = undefined, .script = script.script };
    try s.start();
    defer s.listener.deinit(testing.io);
    const client = try s.connect(.{ .user = "moe", .verify_host_key = trust });
    script.ready.waitUncancelable(testing.io);
    const f = client.forwardRemote("h", 7, "127.0.0.1", 1);
    const none = client.forwardRemote("h", 0, "127.0.0.1", 1);
    client.close();
    try s.future.await(testing.io);
    _ = try f;
    try testing.expectError(error.Disconnected, none);
}

test "sftp: files and directories, through a session" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "root", .default_dir);
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPathFile(testing.io, "root", &buffer)];
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .sftp = .{ .root = root },
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const client = try f.connect(.{ .user = "a", .verify_host_key = trust });
    defer client.close();
    {
        var s = try client.sftp();
        defer s.close();
        try checkSftp(&s, "", tmp.dir);
    }
    // The connection is still good for more, and a server without it says so.
    var again = try client.sftp();
    again.close();
    var bare: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try bare.start();
    defer bare.stop();
    const other = try bare.connect(.{ .user = "a", .verify_host_key = trust });
    defer other.close();
    try testing.expectError(error.Refused, other.sftp());
}

test "a client that starts no task, on an `Io` that has none" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "root", .default_dir);
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPathFile(testing.io, "root", &buffer)];
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .sftp = .{ .root = root },
            // Keys change all the time, on both sides.
            .rekey = .{ .bytes = 100_000 },
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    var threaded: Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const address = try Io.net.IpAddress.parse("127.0.0.1", f.port());
    const config: Client.Config = .{
        .user = "a",
        .verify_host_key = trust,
        .one_task = true,
        .rekey = .{ .bytes = 100_000 },
    };
    const client: *Client =
        try .connect(testing.allocator, io, try address.connect(io, .{ .mode = .stream }), config);
    {
        errdefer client.close();
        const result = try client.run(testing.allocator, "hello");
        defer result.deinit(testing.allocator);
        try testing.expectEqualStrings("hello", result.stdout);
        try testing.expectEqualStrings("none", result.stderr);
        try testing.expectEqual(3, result.status);
        // Past both windows, with a connection within it.
        const far = client.connectThrough("127.0.0.1", f.port(), config);
        try testing.expectError(error.ChannelRefused, far);
        const s = try client.session();
        defer s.close();
        try s.exec("sink");
        const chunk: [65536]u8 = @splat('y');
        for (0..big / chunk.len) |_| try s.write(&chunk);
        s.closeInput();
        var got: usize = 0;
        while (true) switch (try s.read(.none)) {
            .data => |d| got += d.len,
            .closed => break,
            else => {},
        };
        try testing.expectEqual(big, got);
        try testing.expect(client.transport.exchanges > 10);
        var sftp = try client.sftp();
        defer sftp.close();
        try checkSftp(&sftp, "", tmp.dir);
    }
    // Hung up, a session is closed without a word from the server.
    const s = try client.session();
    client.hangUp();
    try testing.expectEqual(.closed, try s.read(.none));
    s.close();
    try testing.expectError(error.ChannelRefused, client.session());
    try client.wait();
    client.close();
}

test "sftp: OpenSSH's sftp-server, where there is one" {
    const program = for ([_][]const u8{
        "/usr/lib/openssh/sftp-server",
        "/usr/libexec/sftp-server",
        "/usr/libexec/openssh/sftp-server",
        "/usr/lib/ssh/sftp-server",
    }) |path| {
        if (Io.Dir.cwd().access(testing.io, path, .{})) |_| break path else |_| {}
    } else return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{program},
        .stdin = .pipe,
        .stdout = .pipe,
    });
    defer child.kill(testing.io);
    const Pipes = struct {
        child: *std.process.Child,
        buffer: [4096]u8 = undefined,

        fn read(context: *anyopaque) transport.Error![]const u8 {
            const p: *@This() = @ptrCast(@alignCast(context));
            const n = p.child.stdout.?.readStreaming(testing.io, &.{&p.buffer}) catch |err|
                return if (err == error.EndOfStream) "" else error.ReadFailed;
            return p.buffer[0..n];
        }

        fn write(context: *anyopaque, bytes: []const u8) transport.Error!void {
            const p: *@This() = @ptrCast(@alignCast(context));
            p.child.stdin.?.writeStreamingAll(testing.io, bytes) catch return error.WriteFailed;
        }

        fn close(_: *anyopaque) void {}
    };
    var pipes: Pipes = .{ .child = &child };
    var s: SftpClient = try .init(testing.allocator, testing.io, .{
        .context = &pipes,
        .read = Pipes.read,
        .write = Pipes.write,
        .close = Pipes.close,
    });
    defer s.close();
    try checkSftp(&s, root, tmp.dir);
}

fn allowSecond(_: ?*anyopaque, _: []const u8, key: keys.PublicKey) bool {
    return std.mem.eql(u8, key.blob, &keys.KeyPair.fromSeed(@splat(2)).publicBlob());
}

test "several keys, tried in order" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .public_key = allowSecond },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const held: [2]keys.PrivateKey = .{
        .{ .ed25519 = .fromSeed(@splat(1)) },
        .{ .ed25519 = .fromSeed(@splat(2)) },
    };
    var config: Client.Config = .{
        .user = "a",
        .verify_host_key = trust,
        .identities = held[0..1],
    };
    try testing.expectError(error.AuthenticationFailed, f.connect(config));
    config.identities = &held;
    (try f.connect(config)).close();
}

/// Trusts one key.
const Only = struct {
    key: keys.KeyPair,

    fn check(context: ?*anyopaque, key: keys.PublicKey) bool {
        const only: *const Only = @ptrCast(@alignCast(context.?));
        return std.mem.eql(u8, key.blob, &only.key.publicBlob());
    }
};

test "a server reached through two others (ssh -J), its own host key checked" {
    var ends: [3]Fixture = undefined;
    for (&ends, 0..) |*f, i| f.* = .{
        .config = .{
            .host_key = .fromSeed(@splat(@intCast(20 + i))),
            .handler = handler,
            .anyone = true,
            .direct_tcpip = allowForward,
        },
        .listener = undefined,
    };
    var started: usize = 0;
    defer for (ends[0..started]) |*f| f.stop();
    for (&ends) |*f| {
        try f.start();
        started += 1;
    }
    var trusted: [3]Only = undefined;
    for (&trusted, ends) |*t, f| t.* = .{ .key = f.config.host_key };
    const first = try ends[0].connect(.{
        .user = "a",
        .verify_host_key = Only.check,
        .context = &trusted[0],
    });
    defer first.close();
    const second = try first.connectThrough("127.0.0.1", ends[1].port(), .{
        .user = "b",
        .verify_host_key = Only.check,
        .context = &trusted[1],
    });
    defer second.close();
    // The far server's key, not one of those in between.
    try testing.expectError(error.HostKeyRejected, second.connectThrough(
        "127.0.0.1",
        ends[2].port(),
        .{ .user = "c", .verify_host_key = Only.check, .context = &trusted[1] },
    ));
    const third = try second.connectThrough("127.0.0.1", ends[2].port(), .{
        .user = "c",
        .verify_host_key = Only.check,
        .context = &trusted[2],
    });
    defer third.close();
    const result = try third.run(testing.allocator, "through");
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("through", result.stdout);
    try testing.expectEqual(3, result.status);
    // More than either window, both ways.
    const s = try third.session();
    defer s.close();
    try s.exec("sink");
    const chunk: [40000]u8 = @splat('y');
    var sent: usize = 0;
    while (sent < big) : (sent += chunk.len) try s.write(&chunk);
    s.closeInput();
    var got: usize = 0;
    while (true) switch (try s.read(.none)) {
        .data => |d| got += d.len,
        .closed => break,
        else => {},
    };
    try testing.expectEqual(sent, got);
    // Nothing listens there: the server in between refuses the channel.
    var closed = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(testing.io, .{});
    const nobody = closed.socket.address.getPort();
    closed.deinit(testing.io);
    try testing.expectError(error.ChannelRefused, second.connectThrough(
        "127.0.0.1",
        nobody,
        .{ .user = "c", .verify_host_key = trust },
    ));
}

/// An ssh-agent in the test: it holds an RSA key too small to sign with and the keys `held`,
/// and signs with them, counting.
const FakeAgent = struct {
    held: [2]keys.PrivateKey,
    /// Signs with RSA keys as agents did before OpenSSH 7.2, whatever the flags say.
    old: bool = false,
    /// A certificate it holds for the first key.
    certificate: ?[]const u8 = null,
    /// Signs with the keys that security keys hold.
    touched: ?*Touched = null,
    listener: Io.net.Server,
    signed: usize = 0,

    fn serve(a: *FakeAgent) void {
        const stream = a.listener.accept(testing.io) catch return;
        defer stream.close(testing.io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [1024]u8 = undefined;
        var r = stream.reader(testing.io, &in_buffer);
        var w = stream.writer(testing.io, &out_buffer);
        while (a.answer(&r.interface, &w.interface)) {} else |_| {}
    }

    fn answer(a: *FakeAgent, r: *Io.Reader, w: *Io.Writer) !void {
        const body = try r.take(try r.takeInt(u32, .big));
        var b: wire.Builder = .init(testing.allocator);
        defer b.deinit();
        switch (body[0]) {
            Agent.msg.request_identities => {
                try b.byte(Agent.msg.identities_answer);
                try b.int(@intCast(1 + a.held.len + @intFromBool(a.certificate != null)));
                if (a.certificate) |blob| {
                    try b.string(blob);
                    try b.string("a certificate");
                }
                var rsa: wire.Builder = .init(testing.allocator);
                defer rsa.deinit();
                try rsa.string("ssh-rsa");
                try rsa.mpint(&.{3});
                try rsa.mpint(&.{ 0xc5, 0x01 });
                try b.string(rsa.bytes());
                try b.string("an rsa key");
                for (&a.held) |*key| {
                    const blob = try key.publicBlob(testing.allocator);
                    defer testing.allocator.free(blob);
                    try b.string(blob);
                    try b.string("held");
                }
            },
            Agent.msg.sign_request => {
                var req: wire.Reader = .init(body[1..]);
                const blob = try req.string();
                const data = try req.string();
                const flags = try req.int();
                for (&a.held) |*key| {
                    const own = try key.publicBlob(testing.allocator);
                    defer testing.allocator.free(own);
                    const certified = if (a.certificate) |c| std.mem.eql(u8, blob, c) else false;
                    if (!certified and !std.mem.eql(u8, blob, own)) continue;
                    a.signed += 1;
                    try b.byte(Agent.msg.sign_response);
                    const algorithm = if (key.* != .rsa)
                        (try keys.PublicKey.parse(own)).algorithm()
                    else if (flags == 4) "rsa-sha2-512" else "rsa-sha2-256";
                    const signature = if (key.securityKey()) |held|
                        try Touched.sign(a.touched.?, testing.allocator, held, data)
                    else
                        try key.sign(testing.allocator, algorithm, data);
                    defer testing.allocator.free(signature);
                    const sha1 = "\x00\x00\x00\x07ssh-rsa\x00\x00\x00\x01x";
                    try b.string(if (a.old) sha1 else signature);
                    break;
                } else try b.byte(Agent.msg.failure);
            },
            else => try b.byte(Agent.msg.failure),
        }
        try w.writeInt(u32, @intCast(b.bytes().len), .big);
        try w.writeAll(b.bytes());
        try w.flush();
    }
};

fn agentKey(seed: u8) keys.KeyPair {
    return .fromSeed(@splat(seed));
}

fn allowAgentKey(_: ?*anyopaque, _: []const u8, key: keys.PublicKey) bool {
    return std.mem.eql(u8, key.blob, &agentKey(22).publicBlob());
}

test "the agent: its keys offered, signed only once the server takes one" {
    // shortcut: an abstract socket keeps the test off the file system; Linux only.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var name: [24]u8 = undefined;
    const sock = try std.fmt.bufPrint(&name, "\x00termancy-agent-{x}", .{testing.random_seed});
    const address: Io.net.UnixAddress = try .init(sock);
    var agent: FakeAgent = .{
        .held = .{ .{ .ed25519 = agentKey(21) }, .{ .ed25519 = agentKey(22) } },
        .listener = try address.listen(testing.io, .{}),
    };
    defer agent.listener.deinit(testing.io);
    var serving = try testing.io.concurrent(FakeAgent.serve, .{&agent});
    defer serving.cancel(testing.io);

    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .public_key = allowAgentKey },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const a = try Agent.connect(testing.allocator, testing.io, sock);
    defer a.close();

    var it = try a.identities();
    try testing.expectEqualStrings("an rsa key", (try it.next()).?.comment);
    try testing.expectEqualStrings("held", (try it.next()).?.comment);
    try testing.expectEqualStrings("held", (try it.next()).?.comment);
    try testing.expectEqual(null, try it.next());
    try testing.expectError(error.AgentRefused, a.sign("not a key", "data"));

    const client = try f.connect(.{ .user = "fay", .agent = a, .verify_host_key = trust });
    defer client.close();
    const result = try client.run(testing.allocator, "in");
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("in", result.stdout);
    // Key 21 was queried and refused, never signed with.
    try testing.expectEqual(1, agent.signed);
}

fn testKey(arena: std.mem.Allocator, i: usize) !keys.PrivateKey {
    const file = keys.test_keys[i];
    return .read(testing.allocator, file.private, file.passphrase, null, arena);
}

/// Lets in only the kind of key `context` points to.
fn allowKind(context: ?*anyopaque, _: []const u8, key: keys.PublicKey) bool {
    const kind: *const keys.PublicKey.Kind = @ptrCast(@alignCast(context.?));
    return key.kind == kind.*;
}

test "ECDSA and RSA keys log in, from files and from the agent, never with SHA-1" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var held: [keys.test_keys.len]keys.PrivateKey = undefined;
    for (&held, 0..) |*key, i| key.* = try testKey(arena, i);
    var kind: keys.PublicKey.Kind = undefined;
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .public_key = allowKind,
            .context = &kind,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    // Each one accepted after the ones before it were refused, and none of them signed.
    for (held) |key| {
        kind = key;
        const client = try f.connect(.{
            .user = "gil",
            .default_identities = &held,
            .verify_host_key = trust,
        });
        defer client.close();
        try testing.expect(wire.listHas(client.transport.server_sig_algs.?, "rsa-sha2-512"));
    }

    // shortcut: an abstract socket keeps the test off the file system; Linux only.
    if (builtin.os.tag != .linux) return;
    for ([_]bool{ false, true }) |old| {
        var name: [32]u8 = undefined;
        const unique = .{ testing.random_seed, old };
        const sock = try std.fmt.bufPrint(&name, "\x00termancy-rsa-{x}-{}", unique);
        const address: Io.net.UnixAddress = try .init(sock);
        var agent: FakeAgent = .{
            .held = .{ held[1], held[2] },
            .old = old,
            .listener = try address.listen(testing.io, .{}),
        };
        defer agent.listener.deinit(testing.io);
        var serving = try testing.io.concurrent(FakeAgent.serve, .{&agent});
        defer serving.cancel(testing.io);
        const a = try Agent.connect(testing.allocator, testing.io, sock);
        defer a.close();
        kind = .rsa;
        const connected = f.connect(.{ .user = "gil", .agent = a, .verify_host_key = trust });
        if (old) {
            try testing.expectError(error.AuthenticationFailed, connected);
        } else (try connected).close();
        try testing.expectEqual(1, agent.signed);
    }
}

test "user certificates log in: for the keys of files and of the agent, and the agent's own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const authority = (try keys.parseLine(arena, keys.test_keys[0].public)).?.key;
    // No plain key gets in here.
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .trusted_user_cas = &.{authority},
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    var certificates: [certificate.test_certificates.len][]const u8 = undefined;
    for (&certificates, certificate.test_certificates) |*blob, line|
        blob.* = (try certificate.parseLine(arena, line)).?;
    for (certificates, 0..) |_, i| {
        const key = try testKey(arena, i);
        const alone: Client.Config =
            .{ .user = "gil", .identity = key, .verify_host_key = trust };
        try testing.expectError(error.AuthenticationFailed, f.connect(alone));
        var certified = alone;
        certified.certificates = &certificates;
        (try f.connect(certified)).close();
        certified.user = "eve"; // not a principal
        try testing.expectError(error.AuthenticationFailed, f.connect(certified));
    }

    // shortcut: an abstract socket keeps the test off the file system; Linux only.
    if (builtin.os.tag != .linux) return;
    for ([_]bool{ false, true }) |held| {
        var name: [32]u8 = undefined;
        const unique = .{ testing.random_seed, held };
        const sock = try std.fmt.bufPrint(&name, "\x00termancy-cert-{x}-{}", unique);
        const address: Io.net.UnixAddress = try .init(sock);
        var agent: FakeAgent = .{
            .held = .{ try testKey(arena, 2), .{ .ed25519 = agentKey(22) } },
            .certificate = if (held) certificates[2] else null,
            .listener = try address.listen(testing.io, .{}),
        };
        defer agent.listener.deinit(testing.io);
        var serving = try testing.io.concurrent(FakeAgent.serve, .{&agent});
        defer serving.cancel(testing.io);
        const a = try Agent.connect(testing.allocator, testing.io, sock);
        defer a.close();
        (try f.connect(.{
            .user = "gil",
            .agent = a,
            .certificates = if (held) &.{} else &certificates,
            .verify_host_key = trust,
        })).close();
        try testing.expectEqual(1, agent.signed);
    }
}

/// The security key that holds one of `SecurityKey.test_keys`, for a client or an agent.
const Touched = struct {
    /// The flags its signatures have; null for what they should.
    claims: ?u8 = null,
    /// Signs this instead of what it is given.
    instead: ?[]const u8 = null,
    /// Gives this for a signature.
    replayed: ?[]const u8 = null,
    count: usize = 0,
    last: [512]u8 = undefined,
    last_len: usize = 0,

    fn sign(
        context: ?*anyopaque,
        gpa: std.mem.Allocator,
        key: *const keys.SecurityKey,
        data: []const u8,
    ) anyerror![]u8 {
        const t: *Touched = @ptrCast(@alignCast(context.?));
        t.count += 1;
        if (t.replayed) |signature| return gpa.dupe(u8, signature);
        var fake = try key.fakeFor();
        fake.claims = t.claims;
        var channel: ctap.Channel = try .open(testing.io, fake.device());
        const signature = try key.sign(gpa, &channel, t.instead orelse data, .{});
        @memcpy(t.last[0..signature.len], signature);
        t.last_len = signature.len;
        return signature;
    }
};

/// Lets in the key and the user it holds, and asks of its security key what it says.
const Admits = struct {
    key: keys.PublicKey,
    user: keys.UserCheck = .{},

    fn allow(context: ?*anyopaque, user: []const u8, key: keys.PublicKey) bool {
        const a: *const Admits = @ptrCast(@alignCast(context.?));
        return a.key.eql(key) and std.mem.eql(u8, user, "gil");
    }

    fn check(context: ?*anyopaque, _: []const u8, _: keys.PublicKey) keys.UserCheck {
        const a: *const Admits = @ptrCast(@alignCast(context.?));
        return a.user;
    }
};

test "security keys log in: touched, or as authorized_keys and certificates have it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (keys.SecurityKey.test_keys, 0..) |file, i| {
        const key: keys.PrivateKey =
            try .read(testing.allocator, file.private, "pw", null, arena);
        const public: keys.PublicKey = try .parse(try key.publicBlob(arena));
        var admits: Admits = .{ .key = public };
        const authority = (try keys.parseLine(arena, keys.test_keys[0].public)).?.key;
        var f: Fixture = .{
            .config = .{
                .host_key = hostKey(),
                .handler = handler,
                .public_key = Admits.allow,
                .user_check = Admits.check,
                .trusted_user_cas = &.{authority},
                .context = &admits,
            },
            .listener = undefined,
        };
        try f.start();
        defer f.stop();
        var touched: Touched = .{};
        var config: Client.Config = .{
            .user = "gil",
            .identity = key,
            .verify_host_key = trust,
            .security_key = .{ .context = &touched, .sign = Touched.sign },
        };
        for ([_]struct { keys.UserCheck, ?u8, bool }{
            .{ .{}, null, true },
            .{ .{}, 0, false },
            .{ .{}, 4, false },
            .{ .{ .touch = false }, 0, true },
            .{ .{ .verified = true }, 1, false },
            .{ .{ .verified = true }, 4, false },
            .{ .{ .verified = true }, 5, true },
        }) |case| {
            admits.user, touched.claims, const gets_in = case;
            try expectLogin(&f, config, gets_in);
        }
        admits.user = .{};
        touched.claims = null;
        // One of the last session's, and one of something else.
        const last = try arena.dupe(u8, touched.last[0..touched.last_len]);
        touched.replayed = last;
        try expectLogin(&f, config, false);
        touched.replayed = null;
        touched.instead = "something else";
        try expectLogin(&f, config, false);
        touched.instead = null;
        // The key passes for its own user only; without a security key it is not offered.
        config.user = "ann";
        try expectLogin(&f, config, false);
        config.user = "gil";
        config.security_key = null;
        try expectLogin(&f, config, false);
        config.security_key = .{ .context = &touched, .sign = Touched.sign };

        // With its certificate, whatever is asked of the plain key; the second's asks for more
        // than a touch.
        f.config.public_key = null;
        const cert = (try certificate.parseLine(arena, file.certificate)).?;
        config.certificates = &.{cert};
        for ([_]u8{ 0, 1, 5 }, [_]bool{ false, i == 0, true }) |claims, gets_in| {
            touched.claims = claims;
            try expectLogin(&f, config, gets_in);
        }
    }
}

fn expectLogin(f: *const Fixture, config: Client.Config, gets_in: bool) !void {
    if (f.connect(config)) |client| {
        client.close();
        try testing.expect(gets_in);
    } else |err| {
        try testing.expectEqual(error.AuthenticationFailed, err);
        try testing.expect(!gets_in);
    }
}

test "security keys log in from the agent, which has them touched" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var held: [2]keys.PrivateKey = undefined;
    for (&held, keys.SecurityKey.test_keys) |*key, file|
        key.* = try .read(testing.allocator, file.private, "pw", null, arena);
    var name: [24]u8 = undefined;
    const sock = try std.fmt.bufPrint(&name, "\x00termancy-touch-{x}", .{testing.random_seed});
    const address: Io.net.UnixAddress = try .init(sock);
    var touched: Touched = .{};
    var agent: FakeAgent = .{
        .held = held,
        .touched = &touched,
        .listener = try address.listen(testing.io, .{}),
    };
    defer agent.listener.deinit(testing.io);
    var serving = try testing.io.concurrent(FakeAgent.serve, .{&agent});
    defer serving.cancel(testing.io);
    const a = try Agent.connect(testing.allocator, testing.io, sock);
    defer a.close();
    for (&held) |*key| {
        var admits: Admits = .{ .key = try .parse(try key.publicBlob(arena)) };
        var f: Fixture = .{
            .config = .{
                .host_key = hostKey(),
                .handler = handler,
                .public_key = Admits.allow,
                .context = &admits,
            },
            .listener = undefined,
        };
        try f.start();
        defer f.stop();
        const config: Client.Config = .{ .user = "gil", .agent = a, .verify_host_key = trust };
        touched.claims = null;
        try expectLogin(&f, config, true);
        touched.claims = 0;
        try expectLogin(&f, config, false);
    }
    // Twice each: a key the server would not take is not asked for a touch.
    try testing.expectEqual(4, touched.count);
}

test "Windows: cmd.exe runs a ProxyCommand as it is written, and is stopped with what it started" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const command = try std.fmt.allocPrint(
        arena,
        "echo \"a & b\" %OS% !OS! ^& 'c' >\"{s}\\ran here\" & ping -n 60 127.0.0.1",
        .{dir},
    );
    var environ = try testing.environ.createMap(arena);
    const began = Io.Timestamp.now(testing.io, .awake);
    const client = Client.connectProxyCommand(testing.allocator, testing.io, command, &environ, .{
        .user = "kim",
        .verify_host_key = trust,
        .login_timeout = .fromSeconds(2),
    });
    try testing.expect(std.meta.isError(client));
    try testing.expect(began.untilNow(testing.io, .awake).toSeconds() < 30);
    const ran = try tmp.dir.readFileAlloc(testing.io, "ran here", arena, .unlimited);
    const line = std.mem.trimEnd(u8, ran, " \r\n");
    try testing.expectEqualStrings("\"a & b\" %OS% !OS! & 'c'", line);
}

test "a program carries the connection (ProxyCommand), and is stopped with it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    const config: Client.Config = .{ .user = "kim", .verify_host_key = trust };
    // An end at once; and our own words back, then no end until it is stopped.
    for ([_][]const u8{ "exec true", "cd \"$0\"; echo $$ >pid; exec cat" }) |command| {
        const argv = [_][]const u8{ "/bin/sh", "-c", command, dir };
        const client = Client.connectCommand(testing.allocator, testing.io, &argv, config);
        try testing.expect(std.meta.isError(client));
    }
    var buffer: [16]u8 = undefined;
    const text = try tmp.dir.readFile(testing.io, "pid", &buffer);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
    const no_signal: std.posix.SIG = @fromBackingInt(@intCast(0));
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, no_signal));
    const missing = [_][]const u8{"/nothing/here"};
    try testing.expectError(
        error.FileNotFound,
        Client.connectCommand(testing.allocator, testing.io, &missing, config),
    );
}

/// One connection answered by a script: what a server that asks questions says.
const Scripted = struct {
    listener: Io.net.Server,
    script: *const fn (t: *transport.Transport) anyerror!void,
    host_certificate: ?[]const u8 = null,
    future: Io.Future(anyerror!void) = undefined,

    fn start(s: *Scripted) !void {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        s.listener = try address.listen(testing.io, .{});
        s.future = try testing.io.concurrent(run, .{s});
    }

    fn run(s: *Scripted) anyerror!void {
        const stream = try s.listener.accept(testing.io);
        defer stream.close(testing.io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [4096]u8 = undefined;
        var r = stream.reader(testing.io, &in_buffer);
        var w = stream.writer(testing.io, &out_buffer);
        const gpa = testing.allocator;
        var t: transport.Transport =
            .init(gpa, testing.io, &r.interface, &w.interface, hostKey(), "SSH-2.0-script");
        defer t.deinit();
        t.host_certificate = s.host_certificate;
        try t.handshake();
        _ = try t.read();
        try say(&t, .{ transport.msg.service_accept, "ssh-userauth" });
        try s.script(&t);
    }

    fn connect(s: *Scripted, config: Client.Config) !*Client {
        const stream = try s.listener.socket.address.connect(testing.io, .{ .mode = .stream });
        return Client.connect(testing.allocator, testing.io, stream, config);
    }

    /// Sends a message of these values: a number (its first), booleans, integers, strings.
    fn say(t: *transport.Transport, values: anytype) !void {
        var b: wire.Builder = .init(testing.allocator);
        defer b.deinit();
        inline for (values, 0..) |v, i| switch (@TypeOf(v)) {
            bool => try b.boolean(v),
            comptime_int => if (i == 0) try b.byte(v) else try b.int(v),
            else => try b.string(v),
        };
        try t.send(b.bytes());
    }

    /// Reads the next login request, which must be for `method`; what follows its name.
    fn expectRequest(t: *transport.Transport, method: []const u8) !wire.Reader {
        var r: wire.Reader = .init((try t.read())[1..]);
        _ = try r.string();
        _ = try r.string();
        try testing.expectEqualStrings(method, try r.string());
        return r;
    }

    fn expectAnswers(t: *transport.Transport, want: []const []const u8) !void {
        const reply = try t.read();
        try testing.expectEqual(transport.msg.userauth_info_response, reply[0]);
        var r: wire.Reader = .init(reply[1..]);
        try testing.expectEqual(want.len, try r.int());
        for (want) |text| try testing.expectEqualStrings(text, try r.string());
        try testing.expect(r.done());
    }
};

/// Answers "code" with `code` and the rest with the prompt's own text, hidden ones shouted.
const Answering = struct {
    code: []const u8 = "123",
    seen: usize = 0,
    said: usize = 0,

    fn answer(
        context: ?*anyopaque,
        challenge: Client.Challenge,
        answers: *Client.Answers,
    ) anyerror!void {
        const a: *Answering = @ptrCast(@alignCast(context.?));
        a.seen += 1;
        a.said += challenge.instruction.len;
        for (challenge.prompts) |p| {
            if (std.mem.eql(u8, p.text, "code")) {
                try testing.expect(!p.echo);
                try answers.add(a.code);
            } else try answers.add(p.text);
        }
    }

    fn giveUp(_: ?*anyopaque, _: Client.Challenge, _: *Client.Answers) anyerror!void {
        return error.NobodyThere;
    }
};

test "a key, then the server's questions: several rounds, a wrong code tried again" {
    const msg = transport.msg;
    var s: Scripted = .{
        .listener = undefined,
        .script = struct {
            fn script(t: *transport.Transport) anyerror!void {
                _ = try Scripted.expectRequest(t, "none");
                try Scripted.say(t, .{ msg.userauth_failure, "publickey", false });
                // The first key is refused, the second a step on the way; the third never offered.
                _ = try Scripted.expectRequest(t, "publickey");
                try Scripted.say(t, .{ msg.userauth_failure, "publickey", false });
                _ = try Scripted.expectRequest(t, "publickey");
                const second = agentKey(2).publicBlob();
                try Scripted.say(t, .{ msg.userauth_pk_ok, "ssh-ed25519", &second });
                _ = try Scripted.expectRequest(t, "publickey");
                const both = "keyboard-interactive,password";
                try Scripted.say(t, .{ msg.userauth_failure, both, true });
                for ([_]bool{ false, true }) |right| {
                    _ = try Scripted.expectRequest(t, "keyboard-interactive");
                    const prompts = .{ 2, "who", true, "code", false };
                    try Scripted.say(t, .{ msg.userauth_info_request, "", "hello", "" } ++ prompts);
                    try Scripted.expectAnswers(t, &.{ "who", "123" });
                    if (!right) {
                        const again = "keyboard-interactive";
                        try Scripted.say(t, .{ msg.userauth_failure, again, false });
                        continue;
                    }
                    // Something said, nothing asked: still answered.
                    try Scripted.say(t, .{ msg.userauth_info_request, "", "welcome", "", 0 });
                    try Scripted.expectAnswers(t, &.{});
                    try Scripted.say(t, .{msg.userauth_success});
                }
                _ = t.read() catch {};
            }
        }.script,
    };
    try s.start();
    defer s.listener.deinit(testing.io);
    var answering: Answering = .{};
    const client = s.connect(.{
        .user = "hal",
        .verify_host_key = trust,
        .identities = &.{
            .{ .ed25519 = agentKey(1) },
            .{ .ed25519 = agentKey(2) },
            .{ .ed25519 = agentKey(3) },
        },
        .interactive = .{ .context = &answering, .answer = Answering.answer },
    });
    if (client) |c| c.close() else |_| {}
    try s.future.await(testing.io);
    _ = try client;
    try testing.expectEqual(3, answering.seen);
    try testing.expectEqual("hello".len * 2 + "welcome".len, answering.said);
}

/// An app that asks for a code, then says something, for a user whose code it is.
const Asks = struct {
    /// What `check` saw: rounds answered, and whether a key came first.
    rounds: std.atomic.Value(u32) = .init(0),
    keyed: std.atomic.Value(bool) = .init(false),
    /// Makes nothing of a failed `ask`.
    careless: bool = false,

    fn check(context: ?*anyopaque, c: *Server.Conversation) anyerror!bool {
        const a: *Asks = @ptrCast(@alignCast(context.?));
        a.keyed.store(c.public_key != null, .monotonic);
        const answers = c.ask("Code", "hello", &.{
            .{ .text = "who", .echo = true },
            .{ .text = "code" },
        }) catch |err| {
            if (a.careless) return true;
            return err;
        };
        _ = a.rounds.fetchAdd(1, .monotonic);
        // Before the next question, which takes them away.
        const right = std.mem.eql(u8, answers[0], "who") and
            std.mem.eql(u8, answers[1], "123") and std.mem.eql(u8, c.user, "ann");
        if (!right) return false;
        try testing.expectEqual(0, (try c.ask("", "welcome", &.{})).len);
        _ = a.rounds.fetchAdd(1, .monotonic);
        return true;
    }
};

test "the server's own questions: alone, and as the second step" {
    var told: Told = .{};
    defer told.text.deinit(testing.allocator);
    var asks: Asks = .{};
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .interactive = .{ .context = &asks, .check = Asks.check },
            .audit = .{ .context = &told, .record = Told.record },
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    var answering: Answering = .{};
    var config: Client.Config = .{
        .user = "ann",
        .verify_host_key = trust,
        .interactive = .{ .context = &answering, .answer = Answering.answer },
    };
    try expectLogin(&f, config, true);
    try testing.expectEqual(2, asks.rounds.load(.monotonic));
    try testing.expect(!asks.keyed.load(.monotonic));
    try told.waitFor("accepted ann keyboard-interactive;");
    // Another's name is asked the same, and refused.
    config.user = "bob";
    try expectLogin(&f, config, false);
    config.user = "ann";
    answering.code = "124";
    try expectLogin(&f, config, false);
    // Nothing asked for is ever told.
    try testing.expect(std.mem.indexOf(u8, told.text.items, "12") == null);

    f.config.interactive.?.second = true;
    f.config.public_key = allowAll;
    f.config.password = onlyAnn;
    answering.code = "123";
    // The code alone is no way in, nor is what comes first.
    try expectLogin(&f, config, false);
    config.identity = .{ .ed25519 = agentKey(1) };
    config.interactive = null;
    try expectLogin(&f, config, false);
    config.password = "right";
    try expectLogin(&f, config, false);
    config.password = "";
    config.interactive = .{ .context = &answering, .answer = Answering.answer };
    answering.code = "124";
    try expectLogin(&f, config, false);
    answering.code = "123";
    try expectLogin(&f, config, true);
    try testing.expect(asks.keyed.load(.monotonic));
    try told.waitFor("stepped ann publickey;accepted ann keyboard-interactive;");
    config.identity = null;
    config.password = "right";
    try expectLogin(&f, config, true);
    try testing.expect(!asks.keyed.load(.monotonic));
    try told.waitFor("stepped ann password;accepted ann keyboard-interactive;");
}

/// A client that says what a test has it say.
const Raw = struct {
    stream: Io.net.Stream,
    in_buffer: [4096]u8 = undefined,
    out_buffer: [4096]u8 = undefined,
    r: Io.net.Stream.Reader = undefined,
    w: Io.net.Stream.Writer = undefined,
    t: transport.Transport = undefined,

    fn start(c: *Raw, f: *const Fixture) !void {
        const address = try Io.net.IpAddress.parse("127.0.0.1", f.port());
        c.* = .{ .stream = try address.connect(testing.io, .{ .mode = .stream }) };
        c.r = c.stream.reader(testing.io, &c.in_buffer);
        c.w = c.stream.writer(testing.io, &c.out_buffer);
        const r = &c.r.interface;
        const w = &c.w.interface;
        c.t = .initClient(testing.allocator, testing.io, r, w, "SSH-2.0-raw");
        try c.t.handshake();
        try c.say(.{ transport.msg.service_request, "ssh-userauth" });
        try testing.expectEqual(transport.msg.service_accept, (try c.t.read())[0]);
    }

    fn stop(c: *Raw) void {
        c.t.deinit();
        c.stream.close(testing.io);
    }

    fn say(c: *Raw, values: anytype) !void {
        return Scripted.say(&c.t, values);
    }

    fn ask(c: *Raw, user: []const u8, method: []const u8, rest: anytype) !void {
        try c.say(.{ transport.msg.userauth_request, user, "ssh-connection", method } ++ rest);
    }

    /// The server refuses, and says that `methods` are left.
    fn expectFailure(c: *Raw, methods: []const u8, step: bool) !void {
        const reply = try c.t.read();
        try testing.expectEqual(transport.msg.userauth_failure, reply[0]);
        var r: wire.Reader = .init(reply[1..]);
        try testing.expectEqualStrings(methods, try r.string());
        try testing.expectEqual(step, try r.boolean());
    }

    fn expect(c: *Raw, number: u8) !void {
        try testing.expectEqual(number, (try c.t.read())[0]);
    }

    fn expectEnd(c: *Raw) !void {
        try testing.expect(std.meta.isError(c.t.read()));
    }
};

test "answers that do not fit the questions, and clients that change their minds" {
    const msg = transport.msg;
    const by = "keyboard-interactive";
    var asks: Asks = .{};
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .password = onlyAnn,
            .interactive = .{ .context = &asks, .check = Asks.check },
            .max_auth_tries = 3,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    // Whatever the app makes of the failed questions, nobody gets in.
    for ([_]bool{ false, true }) |careless| {
        asks.careless = careless;
        {
            var c: Raw = undefined;
            try c.start(&f);
            defer c.stop();
            // Too few, too many, and none, each of them a try: hung up on after the third.
            const offered = by ++ ",password";
            try c.ask("ann", by, .{ "", "" });
            try c.expect(msg.userauth_info_request);
            try c.say(.{ msg.userauth_info_response, 1, "123" });
            try c.expectFailure(offered, false);
            try c.ask("ann", by, .{ "", "" });
            try c.expect(msg.userauth_info_request);
            try c.say(.{ msg.userauth_info_response, 3, "who", "123", "123" });
            try c.expectFailure(offered, false);
            try c.ask("ann", by, .{ "", "" });
            try c.expect(msg.userauth_info_request);
            try c.say(.{ msg.userauth_info_response, 0 });
            try c.expectEnd();
        }
        // Not answers at all: more than was said, less, something else, an answer unasked for.
        inline for (.{
            .{ msg.userauth_info_response, 2, "who", "123", "x" },
            .{ msg.userauth_info_response, 2, "who" },
            .{ msg.userauth_info_response, 4_000_000_000 },
            .{ msg.channel_open, "session", 1, 1, 1 },
        }, 0..) |lie, i| {
            var c: Raw = undefined;
            try c.start(&f);
            defer c.stop();
            try c.ask("ann", by, .{ "", "" });
            try c.expect(msg.userauth_info_request);
            try c.say(lie);
            if (i == 2) try c.expectFailure(by ++ ",password", false) else try c.expectEnd();
        }
        {
            var c: Raw = undefined;
            try c.start(&f);
            defer c.stop();
            try c.say(.{ msg.userauth_info_response, 2, "who", "123" });
            try c.expectEnd();
        }
        // Another request in place of answers: only that one is answered, and both are tries.
        {
            var c: Raw = undefined;
            try c.start(&f);
            defer c.stop();
            try c.ask("ann", by, .{ "", "" });
            try c.expect(msg.userauth_info_request);
            try c.ask("ann", by, .{ "", "" });
            try c.expect(msg.userauth_info_request);
            try c.ask("ann", "password", .{ false, "wrong" });
            try c.expectEnd();
        }
        {
            var c: Raw = undefined;
            try c.start(&f);
            defer c.stop();
            try c.ask("ann", by, .{ "", "" });
            try c.expect(msg.userauth_info_request);
            try c.ask("ann", "password", .{ false, "right" });
            try c.expect(msg.userauth_success);
        }
    }
    try testing.expectEqual(0, asks.rounds.load(.monotonic));

    f.config.interactive.?.second = true;
    asks.careless = false;
    // The questions do not come first.
    {
        var c: Raw = undefined;
        try c.start(&f);
        defer c.stop();
        try c.ask("ann", by, .{ "", "" });
        try c.expectFailure("password", false);
        try c.ask("ann", "password", .{ false, "right" });
        try c.expectFailure(by, true);
        // The first step again is no second one.
        try c.ask("ann", "password", .{ false, "right" });
        try c.expectFailure(by, false);
        try c.ask("ann", by, .{ "", "" });
        try c.expect(msg.userauth_info_request);
        try c.say(.{ msg.userauth_info_response, 2, "who", "123" });
        try c.expect(msg.userauth_info_request);
        try c.say(.{ msg.userauth_info_response, 0 });
        try c.expect(msg.userauth_success);
    }
    // Bob's password, then Ann's code.
    inline for (.{ by, "none" }) |method| {
        var c: Raw = undefined;
        try c.start(&f);
        defer c.stop();
        f.config.password = struct {
            fn any(_: ?*anyopaque, _: []const u8, _: []const u8) bool {
                return true;
            }
        }.any;
        try c.ask("bob", "password", .{ false, "his" });
        try c.expectFailure(by, true);
        try c.ask("ann", method, .{ "", "" });
        try c.expectEnd();
    }
    // `anyone`, with a code.
    {
        var c: Raw = undefined;
        f.config.anyone = true;
        try c.start(&f);
        defer c.stop();
        try c.ask("ann", "none", .{});
        try c.expectFailure(by, true);
        try c.ask("ann", "none", .{});
        try c.expectFailure(by, false);
    }
}

test "questions nobody answers end with login_timeout, whatever the app makes of it" {
    var asks: Asks = .{ .careless = true };
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .interactive = .{ .context = &asks, .check = Asks.check },
            .login_timeout = .fromMilliseconds(300),
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    var c: Raw = undefined;
    try c.start(&f);
    defer c.stop();
    try c.ask("ann", "keyboard-interactive", .{ "", "" });
    try c.expect(transport.msg.userauth_info_request);
    try c.expectEnd();
}

test "host certificates: from an authority on file for the host, across a re-key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    const path = try std.fs.path.join(arena, &.{ dir, "known_hosts" });

    const ca = agentKey(3);
    const ca_line = try keyLine(arena, ca);
    const host_line = try keyLine(arena, hostKey());
    const good: certificate.TestFields =
        .{ .type = certificate.host_type, .principals = &.{ "gate.lan", "A.db.lan", "*" } };
    var user_type = good;
    user_type.type = certificate.user_type;
    var expired = good;
    expired.valid_before = 5;
    var critical = good;
    critical.critical = &.{.{ "force-command", "x" }};
    var nobody = good;
    nobody.principals = &.{};
    const trusted = "@cert-authority *.db.lan,db.lan ";

    const Want = union(enum) { in, out: known_hosts.CertificateError };
    for ([_]struct { []const u8, []const []const u8, certificate.TestFields, Want }{
        .{ "a.db.lan", &.{ trusted, ca_line }, good, .in },
        // The authority is trusted for the host, but did not name it.
        .{ "db.lan", &.{ trusted, ca_line }, good, .{ .out = error.PrincipalMismatch } },
        // And the other way round.
        .{ "gate.lan", &.{ trusted, ca_line }, good, .{ .out = error.UntrustedAuthority } },
        .{ "a.db.lan", &.{ trusted, host_line }, good, .{ .out = error.UntrustedAuthority } },
        .{ "a.db.lan", &.{ "* ", ca_line }, good, .{ .out = error.UntrustedAuthority } },
        .{ "a.db.lan", &.{ trusted, ca_line }, user_type, .{ .out = error.NotHostCertificate } },
        .{ "a.db.lan", &.{ trusted, ca_line }, expired, .{ .out = error.Expired } },
        .{ "a.db.lan", &.{ trusted, ca_line }, critical, .{ .out = error.UnknownCriticalOption } },
        .{ "a.db.lan", &.{ trusted, ca_line }, nobody, .{ .out = error.NoPrincipals } },
        .{
            "a.db.lan",
            &.{ trusted, ca_line, "@revoked * ", ca_line },
            good,
            .{ .out = error.Revoked },
        },
        .{
            "a.db.lan",
            &.{ trusted, ca_line, "@revoked * ", host_line, "a.db.lan ", host_line },
            good,
            .{ .out = error.Revoked },
        },
        // No good as a certificate; the key itself is on file.
        .{ "a.db.lan", &.{ trusted, ca_line, "a.db.lan ", host_line }, expired, .in },
    }) |case| {
        const host, const lines, const fields, const want = case;
        const text = try std.mem.concat(arena, u8, lines);
        errdefer std.debug.print("{s} with:\n{s}", .{ host, text });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "known_hosts", .data = text });
        const shown = try certificate.buildForTest(arena, hostKey(), ca, fields);
        const parsed = try certificate.parse(shown);
        const checked = known_hosts.checkCertificate(text, host, 22, &parsed, 10);
        if (want == .out) try testing.expectError(want.out, checked);

        var verifier: known_hosts.Verifier = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .path = path,
            .host = host,
            .policy = .accept_new,
        };
        var config: Client.Config = .{
            .user = "ivy",
            .verify_host_key = known_hosts.Verifier.check,
            .verify_host_certificate = known_hosts.Verifier.checkCertificate,
            .context = &verifier,
            // Asked for whatever the file says, as a client with other hosts' might.
            .host_key_algorithms = &certificate.host_key_algorithms,
        };
        try testing.expectEqual(want == .in, try meetCertified(config, shown));
        const kept = try tmp.dir.readFileAlloc(testing.io, "known_hosts", arena, .unlimited);
        try testing.expectEqualStrings(text, kept);
        // Nobody to check it: refused.
        config.verify_host_certificate = null;
        try testing.expect(!try meetCertified(config, shown));
    }

    // Only a host with an authority on file is asked for a certificate.
    var out: [2 * transport.host_key_algorithms.len][]const u8 = undefined;
    const text = try std.mem.concat(arena, u8, &.{ trusted, ca_line });
    const all = &transport.host_key_algorithms;
    const first = known_hosts.algorithms(text, "a.db.lan", 2222, all, &out)[0];
    try testing.expectEqualStrings(certificate.host_key_algorithms[0], first);
    try testing.expectEqual(all.len, known_hosts.algorithms(text, "x.lan", 22, all, &out).len);
    // As ssh does, a line for the name counts on another port.
    const parsed = try certificate.parse(try certificate.buildForTest(arena, hostKey(), ca, good));
    try known_hosts.checkCertificate(text, "a.db.lan", 2222, &parsed, 10);
}

/// `type base64\n`
fn keyLine(arena: std.mem.Allocator, key: keys.KeyPair) ![]const u8 {
    var line: Io.Writer.Allocating = .init(arena);
    try (try keys.PublicKey.parse(&key.publicBlob())).writeLine(&line.writer, "");
    try line.writer.writeByte('\n');
    return line.written();
}

/// Whether a client with `config` stays with a server that shows `shown` and lets anyone in,
/// once the keys have been changed.
fn meetCertified(config: Client.Config, shown: []const u8) !bool {
    var s: Scripted = .{
        .listener = undefined,
        .script = struct {
            fn script(t: *transport.Transport) anyerror!void {
                _ = try Scripted.expectRequest(t, "none");
                t.rekey = .{ .bytes = 1 };
                try t.send(&.{transport.msg.ignore});
                t.rekey = .{};
                try Scripted.say(t, .{transport.msg.userauth_success});
                _ = t.read() catch {};
                try testing.expect(t.exchanges > 1);
            }
        }.script,
        .host_certificate = shown,
    };
    try s.start();
    defer s.listener.deinit(testing.io);
    const connected = s.connect(config);
    if (connected) |client| {
        const same = std.mem.eql(u8, client.hostKey().blob, &hostKey().publicBlob());
        client.close();
        try s.future.await(testing.io);
        try testing.expect(same);
        return true;
    } else |err| {
        s.future.await(testing.io) catch {};
        try testing.expectEqual(error.HostKeyRejected, err);
        return false;
    }
}

test "questions: nobody to answer, a server that asks without end, and too many prompts" {
    const msg = transport.msg;
    const Script = struct {
        fn first(t: *transport.Transport) !void {
            _ = try Scripted.expectRequest(t, "none");
            const methods = "keyboard-interactive,password";
            try Scripted.say(t, .{ msg.userauth_failure, methods, false });
            _ = try Scripted.expectRequest(t, "keyboard-interactive");
        }

        /// The password is tried when nobody answers.
        fn nobody(t: *transport.Transport) anyerror!void {
            try first(t);
            try Scripted.say(t, .{ msg.userauth_info_request, "", "", "", 1, "code", false });
            var r = try Scripted.expectRequest(t, "password");
            try testing.expect(!try r.boolean());
            try testing.expectEqualStrings("secret", try r.string());
            try Scripted.say(t, .{msg.userauth_success});
            _ = t.read() catch {};
        }

        fn endless(t: *transport.Transport) anyerror!void {
            try first(t);
            while (true) {
                Scripted.say(t, .{ msg.userauth_info_request, "", "", "", 0 }) catch return;
                _ = t.read() catch return;
            }
        }

        fn many(t: *transport.Transport) anyerror!void {
            try first(t);
            try Scripted.say(t, .{ msg.userauth_info_request, "", "", "", 1 << 31, "x", true });
            _ = t.read() catch {};
        }
    };
    var answering: Answering = .{};
    const cases = .{
        .{ Script.nobody, Answering.giveUp, {} },
        .{ Script.endless, Answering.answer, error.ProtocolError },
        .{ Script.many, Answering.answer, error.Malformed },
    };
    inline for (cases) |case| {
        var s: Scripted = .{ .listener = undefined, .script = case[0] };
        try s.start();
        defer s.listener.deinit(testing.io);
        const client = s.connect(.{
            .user = "hal",
            .verify_host_key = trust,
            .password = "secret",
            .interactive = .{ .context = &answering, .answer = case[1] },
        });
        if (client) |c| c.close() else |_| {}
        try s.future.await(testing.io);
        if (@TypeOf(case[2]) == void) _ = try client else {
            try testing.expectError(case[2], client);
        }
    }
}

test "questions: who gave up once is not asked again, though a key was a step on the way" {
    const msg = transport.msg;
    var s: Scripted = .{
        .listener = undefined,
        .script = struct {
            fn script(t: *transport.Transport) anyerror!void {
                _ = try Scripted.expectRequest(t, "none");
                try Scripted.say(t, .{ msg.userauth_failure, "publickey", false });
                _ = try Scripted.expectRequest(t, "publickey");
                const blob = agentKey(1).publicBlob();
                try Scripted.say(t, .{ msg.userauth_pk_ok, "ssh-ed25519", &blob });
                _ = try Scripted.expectRequest(t, "publickey");
                try Scripted.say(t, .{ msg.userauth_failure, "keyboard-interactive", true });
                _ = try Scripted.expectRequest(t, "keyboard-interactive");
                try Scripted.say(t, .{ msg.userauth_info_request, "", "", "", 1, "code", false });
                // Nothing more but the client's leaving.
                if (t.read()) |m| try testing.expectEqual(msg.disconnect, m[0]) else |_| {}
            }
        }.script,
    };
    try s.start();
    defer s.listener.deinit(testing.io);
    const client = s.connect(.{
        .user = "hal",
        .verify_host_key = trust,
        .identity = .{ .ed25519 = agentKey(1) },
        .interactive = .{ .answer = Answering.giveUp },
    });
    if (client) |c| c.close() else |_| {}
    try s.future.await(testing.io);
    try testing.expectError(error.AuthenticationFailed, client);
}

test "the agent over a Windows named pipe, as OpenSSH's agent listens" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const windows = std.os.windows;
    const pipe = struct {
        extern "kernel32" fn CreateNamedPipeW(
            name: [*:0]const u16,
            open_mode: windows.DWORD,
            pipe_mode: windows.DWORD,
            instances: windows.DWORD,
            out_size: windows.DWORD,
            in_size: windows.DWORD,
            timeout: windows.DWORD,
            security: ?*anyopaque,
        ) callconv(.winapi) windows.HANDLE;
        extern "kernel32" fn ConnectNamedPipe(
            handle: windows.HANDLE,
            overlapped: ?*anyopaque,
        ) callconv(.winapi) windows.BOOL;

        /// Waits for the client, then answers it until it hangs up.
        fn serve(agent: *FakeAgent, handle: windows.HANDLE) void {
            _ = ConnectNamedPipe(handle, null);
            const file: Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
            var in_buffer: [1024]u8 = undefined;
            var out_buffer: [1024]u8 = undefined;
            var r = file.readerStreaming(testing.io, &in_buffer);
            var w = file.writerStreaming(testing.io, &out_buffer);
            while (agent.answer(&r.interface, &w.interface)) {} else |_| {}
        }
    };
    var name_buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "\\\\.\\pipe\\termancy-agent-{x}", .{testing.random_seed});
    const name_w = try std.unicode.wtf8ToWtf16LeAllocZ(testing.allocator, name);
    defer testing.allocator.free(name_w);
    // PIPE_ACCESS_DUPLEX; PIPE_TYPE_BYTE | PIPE_WAIT; one instance.
    const handle = pipe.CreateNamedPipeW(name_w, 0x3, 0, 1, 4096, 4096, 0, null);
    try testing.expect(handle != windows.INVALID_HANDLE_VALUE);
    defer windows.CloseHandle(handle);
    var agent: FakeAgent = .{
        .held = .{ .{ .ed25519 = agentKey(21) }, .{ .ed25519 = agentKey(22) } },
        .listener = undefined,
    };
    const serving = try std.Thread.spawn(.{}, pipe.serve, .{ &agent, handle });
    defer serving.join();

    const a = try Agent.connect(testing.allocator, testing.io, name);
    defer a.close();
    var it = try a.identities();
    try testing.expectEqualStrings("an rsa key", (try it.next()).?.comment);
    const blob = (try it.next()).?.blob;
    const kp = agentKey(21);
    try testing.expectEqualSlices(u8, &kp.publicBlob(), blob);
    var r: wire.Reader = .init(try a.sign(&kp.publicBlob(), "data"));
    try testing.expectEqualStrings("ssh-ed25519", try r.string());
    try testing.expectEqual(1, agent.signed);
    const missing = "\\\\.\\pipe\\termancy-no-agent";
    try testing.expectError(error.FileNotFound, Agent.connect(testing.allocator, testing.io, missing));
}

/// Everything the server sends on a raw connection until it hangs up.
fn untilHangUp(stream: Io.net.Stream) ![]u8 {
    var buffer: [256]u8 = undefined;
    var r = stream.reader(testing.io, &buffer);
    return r.interface.allocRemaining(testing.allocator, .limited(4096));
}

test "a connection that does not log in in time is cut off" {
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .login_timeout = .fromMilliseconds(200),
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const address = try Io.net.IpAddress.parse("127.0.0.1", f.port());
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    // Says nothing: the server's version line, then the end.
    const got = try untilHangUp(stream);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.startsWith(u8, got, "SSH-2.0-termancy\r\n"));
}

/// What an `Audit` was told, one word each.
const Told = struct {
    lock: Io.Mutex = .init,
    text: std.ArrayList(u8) = .empty,

    fn record(context: ?*anyopaque, io: Io, entry: *const Server.Audit.Entry) void {
        const t: *Told = @ptrCast(@alignCast(context.?));
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        var buffer: [128]u8 = undefined;
        const line = switch (entry.what) {
            .turned_away => "turned_away;",
            .refused, .stepped, .accepted => |method| std.fmt.bufPrint(&buffer, "{t} {s} {t};", .{
                entry.what, entry.user, method,
            }) catch unreachable,
            .left => |err| std.fmt.bufPrint(&buffer, "left {s} {t};", .{ entry.user, err }) catch
                unreachable,
            .started, .ended => |run| std.fmt.bufPrint(&buffer, "{t} {s} {s};", .{
                entry.what, entry.user, run.command orelse "a shell",
            }) catch unreachable,
        };
        t.text.appendSlice(testing.allocator, line) catch unreachable;
    }

    /// Until the last it was told is `wanted`.
    fn waitFor(t: *Told, wanted: []const u8) !void {
        for (0..500) |_| {
            t.lock.lockUncancelable(testing.io);
            const is_there = std.mem.endsWith(u8, t.text.items, wanted);
            t.lock.unlock(testing.io);
            if (is_there) return;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        try testing.expectEqualStrings(wanted, t.text.items);
    }
};

fn onlyAnn(_: ?*anyopaque, user: []const u8, password: []const u8) bool {
    return std.mem.eql(u8, user, "ann") and std.mem.eql(u8, password, "right");
}

test "the audit hears of logins, commands, and those turned away" {
    var told: Told = .{};
    defer told.text.deinit(testing.allocator);
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .password = onlyAnn,
            .max_connections_each = 1,
            .audit = .{ .context = &told, .record = Told.record },
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const wrong = f.connect(.{ .user = "bob", .password = "right", .verify_host_key = trust });
    try testing.expect(std.meta.isError(wrong));
    try told.waitFor("refused bob password;left bob Disconnected;");
    // The place is free a moment after the entry.
    const client = for (0..200) |_| {
        break f.connect(.{ .user = "ann", .password = "right", .verify_host_key = trust }) catch {
            try testing.io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
    } else return error.TestUnexpectedResult;
    {
        defer client.close();
        const s = try client.session();
        defer s.close();
        try s.exec("hi");
        while (true) switch (try s.read(.none)) {
            .closed => break,
            else => {},
        };
        // A second from the same address, though there are places left.
        const second = f.connect(.{ .user = "ann", .verify_host_key = trust });
        try testing.expect(std.meta.isError(second));
    }
    try told.waitFor("accepted ann password;started ann hi;ended ann hi;turned_away;");
}

test "connections past max_connections are turned away" {
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .max_connections = 1,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const address = try Io.net.IpAddress.parse("127.0.0.1", f.port());
    const first = try address.connect(testing.io, .{ .mode = .stream });
    defer first.close(testing.io);
    var buffer: [256]u8 = undefined;
    var r = first.reader(testing.io, &buffer);
    _ = try r.interface.takeDelimiterInclusive('\n');
    const second = try address.connect(testing.io, .{ .mode = .stream });
    defer second.close(testing.io);
    const got = try untilHangUp(second);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("", got);
}

test "session requests are bounded: variables, terminals, signals" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const client = try f.connect(.{ .user = "gus", .verify_host_key = trust });
    defer client.close();
    const s = try client.session();
    defer s.close();
    var b: wire.Builder = .init(testing.allocator);
    defer b.deinit();
    try b.string("NAME");
    try b.string("value");
    for (0..64) |_| try testing.expect(try s.channel.request("env", true, b.bytes()));
    try testing.expect(!try s.channel.request("env", true, b.bytes()));
    try s.pty("xterm", .{ .width = 80, .height = 24 });
    try testing.expectError(error.Refused, s.pty("xterm", .{ .width = 80, .height = 24 }));
    b.list.clearRetainingCapacity();
    try b.string("NOT-A-SIGNAL");
    try testing.expect(!try s.channel.request("signal", true, b.bytes()));
}

/// Lists the forwarded agent's keys and has it sign with the one that logs in.
fn agentHandler(_: ?*anyopaque, s: *Server.Session) anyerror!void {
    const path = s.agent_path orelse return s.write("no agent");
    const a = try Agent.connect(testing.allocator, testing.io, path);
    defer a.close();
    var it = try a.identities();
    var n: usize = 0;
    while (try it.next()) |_| n += 1;
    const signature = try a.sign(&agentKey(22).publicBlob(), "data");
    const key = try keys.PublicKey.parse(&agentKey(22).publicBlob());
    try key.verify(signature, "data");
    var line: [32]u8 = undefined;
    try s.write(try std.fmt.bufPrint(&line, "{d} keys, signed", .{n}));
}

test "agent forwarding (ssh -A): refused unless both sides allow it, then carried" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var name: [32]u8 = undefined;
    const sock = try std.fmt.bufPrint(&name, "\x00termancy-fwd-{x}", .{testing.random_seed});
    const address: Io.net.UnixAddress = try .init(sock);
    var agent: FakeAgent = .{
        .held = .{ .{ .ed25519 = agentKey(21) }, .{ .ed25519 = agentKey(22) } },
        .listener = try address.listen(testing.io, .{}),
    };
    defer agent.listener.deinit(testing.io);
    var serving = try testing.io.concurrent(FakeAgent.serve, .{&agent});
    defer serving.cancel(testing.io);

    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = agentHandler, .public_key = allowAll },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const login: Client.Config = .{
        .user = "fay",
        .identity = .{ .ed25519 = agentKey(22) },
        .verify_host_key = trust,
        .agent_socket = sock,
    };
    {
        // The server does not allow it.
        const client = try f.connect(login);
        defer client.close();
        const s = try client.session();
        defer s.close();
        try testing.expectError(error.Refused, s.forwardAgent());
    }
    f.config.agent_forwarding = true;
    {
        // The client did not offer one.
        var plain = login;
        plain.agent_socket = null;
        const client = try f.connect(plain);
        defer client.close();
        const s = try client.session();
        defer s.close();
        try testing.expectError(error.Refused, s.forwardAgent());
    }
    const client = try f.connect(login);
    defer client.close();
    const s = try client.session();
    try s.forwardAgent();
    try s.exec("x");
    s.closeInput();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    while (true) switch (try s.read(.none)) {
        .data => |d| try out.appendSlice(testing.allocator, d),
        .closed => break,
        else => {},
    };
    s.close();
    try testing.expectEqualStrings("3 keys, signed", out.items);
    try testing.expectEqual(1, agent.signed);
}

test "a handler that goes on after its session was closed holds up nothing else" {
    const io = testing.io;
    const Slow = struct {
        var go: Io.Event = .unset;
        var ended: std.atomic.Value(u32) = .init(0);
        fn handler(_: ?*anyopaque, s: *Server.Session) anyerror!void {
            const command = s.command orelse "";
            if (std.mem.eql(u8, command, "slow")) try go.wait(io);
            _ = ended.fetchAdd(1, .monotonic);
        }
    };
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = Slow.handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    defer Slow.go.set(io);
    const client = try f.connect(.{ .user = "ann", .verify_host_key = trust });
    defer client.close();
    for (0..8) |_| {
        const s = try client.session();
        try s.exec("slow");
        s.close();
    }
    // They still count: a client cannot start handlers without end.
    try testing.expectError(error.ChannelRefused, client.session());
    Slow.go.set(io);
    while (Slow.ended.load(.monotonic) < 8) try io.sleep(.fromMilliseconds(1), .awake);
    try testing.expectEqual(0, (try client.run(testing.allocator, "quick")).status);
}

test "what no environment takes is refused, and so are changes to a started session" {
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .agent_forwarding = true,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const client = try f.connect(.{ .user = "gus", .verify_host_key = trust });
    defer client.close();
    const s = try client.session();
    defer s.close();
    var b: wire.Builder = .init(testing.allocator);
    defer b.deinit();
    for ([_][2][]const u8{
        .{ "LC_\x00", "x" }, .{ "", "x" }, .{ "A=B", "x" }, .{ "LC_ALL", "C\x00" },
    }) |pair| {
        b.list.clearRetainingCapacity();
        for (pair) |text| try b.string(text);
        try testing.expect(!try s.channel.request("env", true, b.bytes()));
    }
    try s.exec("echo");
    b.list.clearRetainingCapacity();
    for ([_][]const u8{ "LC_ALL", "C" }) |text| try b.string(text);
    try testing.expect(!try s.channel.request("env", true, b.bytes()));
    try testing.expectError(error.Refused, s.pty("xterm", .{ .width = 80, .height = 24 }));
    try testing.expect(!try s.channel.request("auth-agent-req@openssh.com", true, ""));
    // The session goes on.
    try s.write("still");
    try testing.expectEqualStrings("still", (try s.read(.none)).data);

    // A NUL in the command, the terminal's type, or the name ends the connection.
    const other = try f.connect(.{ .user = "gus", .verify_host_key = trust });
    defer other.close();
    const t = try other.session();
    defer t.close();
    try testing.expect(std.meta.isError(t.exec("a\x00b")));
    try testing.expect(std.meta.isError(f.connect(.{ .user = "g\x00", .verify_host_key = trust })));
}

test "one address cannot take every place before the login" {
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .anyone = true,
            .max_logging_in_each = 2,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    // Those that are in do not count.
    var in: [3]*Client = undefined;
    for (&in) |*client| {
        client.* = try f.connect(.{ .user = "gus", .verify_host_key = trust });
        // The client hears that it is in before its place is free; a session comes after.
        (try client.*.session()).close();
    }
    defer for (in) |client| client.close();
    const address = try Io.net.IpAddress.parse("127.0.0.1", f.port());
    var waiting: [2]Io.net.Stream = undefined;
    for (&waiting) |*stream| {
        stream.* = try address.connect(testing.io, .{ .mode = .stream });
        var buffer: [256]u8 = undefined;
        var r = stream.reader(testing.io, &buffer);
        _ = try r.interface.takeDelimiterInclusive('\n');
    }
    {
        const third = try address.connect(testing.io, .{ .mode = .stream });
        defer third.close(testing.io);
        const got = try untilHangUp(third);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("", got);
    }
    // A place that is left is free again.
    for (waiting) |stream| stream.close(testing.io);
    const again = for (0..200) |_| {
        break f.connect(.{ .user = "gus", .verify_host_key = trust }) catch {
            try testing.io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
    } else return error.TestUnexpectedResult;
    again.close();
}

test "a server that says nothing, or only greets, is given up on" {
    const limits: Client.Config = .{
        .user = "gus",
        .verify_host_key = trust,
        .login_timeout = .fromMilliseconds(200),
    };
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var silent = try address.listen(testing.io, .{});
    defer silent.deinit(testing.io);
    const stream = try silent.socket.address.connect(testing.io, .{ .mode = .stream });
    try testing.expectError(
        error.Timeout,
        Client.connect(testing.allocator, testing.io, stream, limits),
    );

    const Script = struct {
        fn greet(t: *transport.Transport) anyerror!void {
            _ = try Scripted.expectRequest(t, "none");
            while (true) try Scripted.say(t, .{ transport.msg.userauth_banner, "hello", "" });
        }
    };
    for ([_]bool{ false, true }) |one_task| {
        var s: Scripted = .{ .listener = undefined, .script = Script.greet };
        try s.start();
        defer s.listener.deinit(testing.io);
        defer _ = s.future.cancel(testing.io) catch {};
        var config = limits;
        config.one_task = one_task;
        try testing.expectError(error.Timeout, s.connect(config));
    }
}

test "key exchanges: post-quantum first, only those if asked, and which it was" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .anyone = true },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const classical: []const []const u8 = &.{"curve25519-sha256"};
    const strong: []const []const u8 = &transport.post_quantum_kex;
    var config: Client.Config = .{ .user = "gus", .verify_host_key = trust };
    for ([_][]const []const u8{ &transport.kex_algorithms, strong, classical }) |offer| {
        config.kex_algorithms = offer;
        const client = try f.connect(config);
        defer client.close();
        try testing.expectEqual(offer.ptr != classical.ptr, client.postQuantum());
    }
    var g: Fixture = .{ .config = f.config, .listener = undefined };
    g.config.kex_algorithms = strong;
    try g.start();
    defer g.stop();
    try testing.expect(std.meta.isError(g.connect(config)));
    config.kex_algorithms = strong;
    (try g.connect(config)).close();
}

test "a login that asks for the ways in again and again is cut off" {
    var f: Fixture = .{
        .config = .{ .host_key = hostKey(), .handler = handler, .public_key = allowAll },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const address = try Io.net.IpAddress.parse("127.0.0.1", f.port());
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in_buffer);
    var w = stream.writer(testing.io, &out_buffer);
    var t: transport.Transport =
        .initClient(testing.allocator, testing.io, &r.interface, &w.interface, "SSH-2.0-test");
    defer t.deinit();
    try t.handshake();
    try Scripted.say(&t, .{ transport.msg.service_request, "ssh-userauth" });
    _ = try t.read();
    for (0..7) |i| {
        const none = .{ transport.msg.userauth_request, "gus", "ssh-connection", "none" };
        try Scripted.say(&t, none);
        if (i < 6)
            try testing.expectEqual(transport.msg.userauth_failure, (try t.read())[0])
        else
            try testing.expectError(error.Disconnected, t.read());
    }
}

test "a post-quantum host key: offered beside the other, and checked across a re-key" {
    const strong: keys.MldsaEd25519 = try .fromSeed(@splat(6));
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .post_quantum_host_key = &strong,
            .handler = handler,
            .anyone = true,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    var config: Client.Config = .{
        .user = "gus",
        .verify_host_key = trust,
        .rekey = .{ .bytes = 4096 },
    };
    {
        const client = try f.connect(config);
        defer client.close();
        try testing.expectEqual(.ed25519, client.hostKey().kind);
    }
    config.host_key_algorithms = &.{keys.MldsaEd25519.name};
    const client = try f.connect(config);
    defer client.close();
    try testing.expectEqual(.mldsa44_ed25519, client.hostKey().kind);
    for (0..4) |_| {
        const said: [4000]u8 = @splat('a');
        const result = try client.run(testing.allocator, &said);
        defer result.deinit(testing.allocator);
        try testing.expectEqualStrings(&said, result.stdout);
    }
    try testing.expect(client.transport.exchanges > 1);
}

test "certificates: the server has the last word" {
    const authority = agentKey(1);
    const ca_blob = authority.publicBlob();
    const Revoking = struct {
        fn serial(context: ?*anyopaque, _: []const u8, cert: *const certificate.Certificate) bool {
            const revoked: *const bool = @ptrCast(@alignCast(context.?));
            return !(revoked.* and cert.serial == 7);
        }
    };
    var revoked = false;
    var f: Fixture = .{
        .config = .{
            .host_key = hostKey(),
            .handler = handler,
            .trusted_user_cas = &.{try keys.PublicKey.parse(&ca_blob)},
            .certificate = Revoking.serial,
            .context = &revoked,
        },
        .listener = undefined,
    };
    try f.start();
    defer f.stop();
    const blob = try certificate.buildForTest(testing.allocator, agentKey(2), authority, .{});
    defer testing.allocator.free(blob);
    const config: Client.Config = .{
        .user = "alice",
        .identity = .{ .ed25519 = agentKey(2) },
        .certificates = &.{blob},
        .verify_host_key = trust,
    };
    (try f.connect(config)).close();
    revoked = true;
    try testing.expectError(error.AuthenticationFailed, f.connect(config));
}
