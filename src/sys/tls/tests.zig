//! Tests of the TLS server against std's client (our copy), of what it refuses, and of the
//! client's own certificate against OpenSSL.

const std = @import("std");
const Client = @import("Client.zig");
const Https = @import("Https.zig");
const Identity = @import("Identity.zig");
const IdentityFiles = @import("IdentityFiles.zig");
const Server = @import("Server.zig");
const record = @import("record.zig");
const tls = std.crypto.tls;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const io = testing.io;

const ca = @embedFile("testdata/ca.pem");
/// Certificates of `localhost` and `*.example.com`, by an intermediate that comes along.
pub const files = .{
    .{ @embedFile("testdata/p256.pem"), @embedFile("testdata/p256.key") },
    .{ @embedFile("testdata/p384.pem"), @embedFile("testdata/p384.key") },
    .{ @embedFile("testdata/rsa.pem"), @embedFile("testdata/rsa.key") },
};

/// A client on a connection of its own, which trusts `ca` only.
pub const Peer = struct {
    stream: Io.net.Stream,
    socket_reader: Io.net.Stream.Reader,
    socket_writer: Io.net.Stream.Writer,
    client: Client,
    in: [Client.min_buffer_len]u8,
    out: [Client.min_buffer_len]u8,
    clear: [2 * Client.min_buffer_len]u8,
    small: [1024]u8,

    pub fn shake(p: *Peer, host: []const u8, identity: ?*const Identity) !void {
        var roots: std.crypto.Certificate.Bundle = .empty;
        defer roots.deinit(testing.allocator);
        const now = Io.Clock.real.now(io);
        const der = try derOf(ca);
        defer testing.allocator.free(der);
        try roots.bytes.appendSlice(testing.allocator, der);
        try roots.parseCert(testing.allocator, 0, now.toSeconds());
        var lock: Io.RwLock = .init;
        var entropy: [Client.Options.entropy_len]u8 = undefined;
        io.random(&entropy);
        p.socket_reader = p.stream.reader(io, &p.in);
        p.socket_writer = p.stream.writer(io, &p.out);
        p.client = try .init(&p.socket_reader.interface, &p.socket_writer.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = testing.allocator, .io = io, .lock = &lock, .bundle = &roots } },
            .read_buffer = &p.clear,
            .write_buffer = &p.small,
            .entropy = &entropy,
            .realtime_now = now,
            .identity = if (identity) |i| .{ .identity = i, .io = io } else null,
        });
    }

    pub fn send(p: *Peer, bytes: []const u8) !void {
        try p.client.writer.writeAll(bytes);
        try p.client.writer.flush();
        try p.socket_writer.interface.flush();
    }
};

fn derOf(pem: []const u8) ![]u8 {
    const body = std.mem.cut(u8, std.mem.cut(u8, pem, "-----BEGIN CERTIFICATE-----").?[1], "-----END").?[0];
    const decoder = std.base64.standard.decoderWithIgnore("\n");
    const buffer = try testing.allocator.alloc(u8, body.len);
    defer testing.allocator.free(buffer);
    return testing.allocator.dupe(u8, buffer[0..try decoder.decode(buffer, body)]);
}

/// Sends back all that comes, and then says goodbye.
fn echo(stream: Io.net.Stream, identity: *const Identity) !void {
    defer stream.close(io);
    var in: [Server.min_input]u8 = undefined;
    var out: [Server.min_output]u8 = undefined;
    var read_buffer: [512]u8 = undefined;
    var write_buffer: [512]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    var server: Server = try .init(&reader.interface, &writer.interface, .{
        .identity = identity,
        .io = io,
        .read_buffer = &read_buffer,
        .write_buffer = &write_buffer,
    });
    while (true) {
        const bytes = server.reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return server.read_err orelse err,
        };
        try server.writer.writeAll(bytes);
        server.reader.toss(bytes.len);
        try server.writer.flush();
    }
    try server.end();
}

test "std's client with each kind of key, much data, and new keys" {
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    inline for (files) |pair| {
        var identity: Identity = try .parse(testing.allocator, pair[0], pair[1]);
        defer identity.deinit();
        const peer = try testing.allocator.create(Peer);
        defer testing.allocator.destroy(peer);
        peer.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
        defer peer.stream.close(io);
        var serving = try io.concurrent(echo, .{ try listener.accept(io), &identity });
        defer serving.cancel(io) catch {};
        // By a name that the wildcard covers: with the intermediate, the root vouches for it.
        try peer.shake("www.example.com", null);
        var sent: [50_000]u8 = undefined;
        for (&sent, 0..) |*b, i| b.* = @truncate(i *% 31 +% i / 256);
        const got = try testing.allocator.alloc(u8, sent.len);
        defer testing.allocator.free(got);
        for (0..3) |round| {
            // Asks for the server's keys to change, and changes its own.
            if (round > 0) try updateKeys(peer);
            var back = try io.concurrent(Io.Reader.readSliceAll, .{ &peer.client.reader, got });
            defer back.cancel(io) catch {};
            try peer.send(&sent);
            try back.await(io);
            try testing.expectEqualSlices(u8, &sent, got);
        }
        try peer.client.end();
        try peer.socket_writer.interface.flush();
        // Not cut off: the server says goodbye too.
        try testing.expectError(error.EndOfStream, peer.client.reader.takeByte());
        try serving.await(io);
    }
}

/// A KeyUpdate that wants one back.
fn updateKeys(p: *Peer) !void {
    const c = &p.client;
    const buffer = try c.output.writableSliceGreedy(64);
    switch (c.application_cipher) {
        inline else => |*cipher| {
            const keys = &cipher.tls_1_3;
            const Cipher = @TypeOf(cipher.*);
            if (Cipher.AEAD.nonce_length != 12) return error.SkipZigTest;
            const len = Cipher.Hash.digest_length;
            buffer[5..10].* = .{ @backingInt(tls.HandshakeType.key_update), 0, 0, 1, 1 };
            c.output.advance(record.sealWith(Cipher.AEAD, keys.client_key, keys.client_iv, c.write_seq, buffer, 5, .handshake));
            keys.client_secret = tls.hkdfExpandLabel(Cipher.Hkdf, keys.client_secret, "traffic upd", "", len);
            keys.client_key = tls.hkdfExpandLabel(Cipher.Hkdf, keys.client_secret, "key", "", Cipher.AEAD.key_length);
            keys.client_iv = tls.hkdfExpandLabel(Cipher.Hkdf, keys.client_secret, "iv", "", 12);
        },
    }
    c.write_seq = 0;
}

test "a client that trusts neither the name nor the authority" {
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var identity: Identity = try .parse(testing.allocator, files[0][0], files[0][1]);
    defer identity.deinit();
    const peer = try testing.allocator.create(Peer);
    defer testing.allocator.destroy(peer);
    peer.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    var serving = try io.concurrent(echo, .{ try listener.accept(io), &identity });
    defer serving.cancel(io) catch {};
    try testing.expectError(error.CertificateHostMismatch, peer.shake("example.org", null));
    peer.stream.close(io);
    try testing.expect(std.meta.isError(serving.await(io)));
}

test "after a record that was changed on the way, nothing more is read" {
    var in_buffer: [Server.min_input]u8 = undefined;
    var keys: record.Keys = .init(.aes_128_gcm_sha256, @splat(7));
    var bytes: [200]u8 = undefined;
    @memcpy(bytes[5..][0..3], "bad");
    const first = keys.seal(&bytes, 3, .application_data);
    bytes[6] ^= 1;
    keys.seq = 0;
    @memcpy(bytes[first + 5 ..][0..4], "good");
    const second = keys.seal(bytes[first..], 4, .application_data);
    var fixed: Io.Reader = .fixed(bytes[0 .. first + second]);
    var limited = fixed.limited(.unlimited, &in_buffer);
    var out: [Server.min_output]u8 = undefined;
    var writer: Io.Writer = .fixed(&out);
    var read_buffer: [16]u8 = undefined;
    var server = Server.over(&limited.interface, &writer, &read_buffer, &.{});
    server.read_keys = .init(.aes_128_gcm_sha256, @splat(7));
    for (0..2) |_| {
        try testing.expectError(error.ReadFailed, server.reader.takeByte());
        try testing.expectEqual(error.TlsBadRecordMac, server.read_err.?);
    }
}

test "records of every suite, and what was changed on the way" {
    inline for (comptime std.enums.values(record.Suite)) |suite| {
        var sender: record.Keys = .init(suite, @splat(7));
        var receiver = sender;
        for (0..3) |i| {
            var buffer: [100]u8 = undefined;
            // Zeros behind the kind pad it.
            const text = "text\x00";
            @memcpy(buffer[5..][0..text.len], text);
            const len = sender.seal(&buffer, text.len, .application_data);
            try testing.expectEqual(text.len + record.overhead, len);
            const got = try receiver.open(buffer[0..len]);
            try testing.expectEqualStrings(text, got.bytes);
            try testing.expectEqual(.application_data, got.kind);
            sender.update();
            if (i == 2) {
                const other = sender.seal(&buffer, 5, .application_data);
                try testing.expectError(error.TlsBadRecordMac, receiver.open(buffer[0..other]));
            }
            receiver.update();
        }
    }
}

const Extension = struct { u16, []const u8 };
const versions: Extension = .{ 43, &.{ 2, 3, 4 } };
const groups: Extension = .{ 10, &.{ 0, 4, 0, 23, 0, 29 } };
const signatures: Extension = .{ 13, &.{ 0, 4, 4, 3, 8, 4 } };
const share: Extension = .{ 51, &([_]u8{ 0, 36, 0, 29, 0, 32, 9 } ++ @as([31]u8, @splat(0))) };
const hybrid: Extension = .{ 10, &.{ 0, 4, 0, 29, 0x11, 0xec } };

/// `len` bytes for X25519MLKEM768.
fn hybridShare(comptime len: u16, comptime byte: u8) Extension {
    const all = comptime all: {
        const entry = [_]u8{ 0x11, 0xec } ++ tls.int(u16, len) ++ @as([len]u8, @splat(byte));
        break :all tls.int(u16, entry.len) ++ entry;
    };
    return .{ 51, &all };
}
const no_share: Extension = .{ 51, &.{ 0, 0 } };

/// A ClientHello in a record of its own.
fn helloOf(arena: Allocator, extensions: []const Extension) ![]u8 {
    var x: Io.Writer.Allocating = .init(arena);
    for (extensions) |e| {
        try x.writer.writeInt(u16, e[0], .big);
        try x.writer.writeInt(u16, @intCast(e[1].len), .big);
        try x.writer.writeAll(e[1]);
    }
    var body: Io.Writer.Allocating = .init(arena);
    const w = &body.writer;
    try w.writeAll(&.{ 3, 3 });
    try w.splatByteAll(1, 32);
    try w.writeAll(&.{ 2, 0xab, 0xcd }); // the session
    try w.writeAll(&.{ 0, 2, 0x13, 3, 1, 0 });
    try w.writeInt(u16, @intCast(x.written().len), .big);
    try w.writeAll(x.written());
    const len: u16 = @intCast(body.written().len);
    return std.mem.concat(arena, u8, &.{
        &.{ 22, 3, 1 }, &tls.int(u16, len + 4), &.{1}, &tls.int(u24, len), body.written(),
    });
}

/// What the server makes of `bytes`, and what it says to them.
fn answerTo(arena: Allocator, identity: *const Identity, bytes: []const u8) !struct { Server.InitError, []const u8 } {
    const in = try arena.alloc(u8, Server.min_input);
    var fixed: Io.Reader = .fixed(bytes);
    var limited = fixed.limited(.unlimited, in);
    var out: Io.Writer.Allocating = try .initCapacity(arena, 1 << 16);
    var write_buffer: [64]u8 = undefined;
    _ = Server.init(&limited.interface, &out.writer, .{
        .identity = identity,
        .io = io,
        .read_buffer = &.{},
        .write_buffer = &write_buffer,
    }) catch |err| return .{ err, out.written() };
    return error.TestUnexpectedResult;
}

test "what is refused, and that the client is told" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var identity: Identity = try .parse(arena, files[0][0], files[0][1]);
    const good = try helloOf(arena, &.{ versions, groups, signatures, share });
    var trailing = try std.mem.concat(arena, u8, &.{ good, "x" });
    std.mem.writeInt(u16, trailing[3..5], @intCast(good.len - 4), .big);
    var long_session = try arena.dupe(u8, good);
    long_session[43] = 33;
    // A good key of ML-KEM's before an X25519 of zeros.
    const MlKem768 = std.crypto.kem.ml_kem.MLKem768;
    const zero_point = try std.mem.concat(arena, u8, &.{
        &tls.int(u16, 1220),                                 &.{ 0x11, 0xec },        &tls.int(u16, 1216),
        &MlKem768.KeyPair.generate(io).public_key.toBytes(), &@as([32]u8, @splat(0)),
    });
    const cases = [_]struct { []const u8, anyerror, ?u8 }{
        .{ "", error.TlsConnectionTruncated, null },
        .{ "GET / HTTP/1.1\r\n\r\n", error.NotTls, null },
        .{ "\n", error.NotTls, null },
        .{ good[0..30], error.TlsConnectionTruncated, null },
        .{ trailing, error.TlsUnexpectedMessage, 10 },
        .{ long_session, error.TlsDecodeError, 50 },
        .{ &.{ 22, 3, 1, 0xff, 0xff }, error.TlsRecordOverflow, 22 },
        .{ &.{ 22, 3, 1, 0, 4, 1, 1, 0, 0 }, error.TlsRecordOverflow, 22 },
        .{ &.{ 21, 3, 1, 0, 2, 2, 40 }, error.TlsAlert, null },
        .{ try helloOf(arena, &.{}), error.TlsVersionTooOld, 70 },
        .{ try helloOf(arena, &.{ groups, signatures, share }), error.TlsVersionTooOld, 70 },
        .{ try helloOf(arena, &.{ versions, groups, share }), error.TlsMissingExtension, 109 },
        .{ try helloOf(arena, &.{ versions, versions, groups, signatures, share }), error.TlsIllegalParameter, 47 },
        .{ try helloOf(arena, &.{ versions, .{ 10, &.{ 0, 2, 0, 23 } }, signatures, no_share }), error.TlsNothingInCommon, 40 },
        .{ try helloOf(arena, &.{ versions, groups, .{ 13, &.{ 0, 2, 8, 4 } }, share }), error.TlsNothingInCommon, 40 },
        // A key that is none, one that is too short, and two for one group.
        .{ try helloOf(arena, &.{ versions, hybrid, signatures, hybridShare(1216, 0xff) }), error.TlsIllegalParameter, 47 },
        .{ try helloOf(arena, &.{ versions, hybrid, signatures, hybridShare(1215, 1) }), error.TlsIllegalParameter, 47 },
        .{ try helloOf(arena, &.{ versions, groups, signatures, .{ 51, &(.{ 0, 72 } ++ share[1][2..].* ++ share[1][2..].*) } }), error.TlsIllegalParameter, 47 },
        // All zeros: the secret would be known to everyone.
        .{ try helloOf(arena, &.{ versions, groups, signatures, .{ 51, &([_]u8{ 0, 36, 0, 29, 0, 32 } ++ @as([32]u8, @splat(0))) } }), error.TlsIllegalParameter, 47 },
        .{ try helloOf(arena, &.{ versions, hybrid, signatures, .{ 51, zero_point } }), error.TlsIllegalParameter, 47 },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const err, const said = try answerTo(arena, &identity, case[0]);
        try testing.expectEqual(case[1], @as(anyerror, err));
        if (case[2]) |alert|
            try testing.expectEqualSlices(u8, &.{ 21, 3, 3, 0, 2, 2, alert }, said)
        else
            try testing.expectEqualStrings("", said);
    }
    // Whatever is cut off or changed, it does not crash.
    for (0..good.len) |i| {
        const broken = try arena.dupe(u8, good);
        broken[i] +%= 1;
        _ = try answerTo(arena, &identity, broken);
        _ = try answerTo(arena, &identity, good[0..i]);
    }
}

test "two connections with the same hello have nothing in common" {
    // A server whose key follows from what the client said gives all of it away.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var identity: Identity = try .parse(arena, files[0][0], files[0][1]);
    const hello = try helloOf(arena, &.{ versions, groups, signatures, share });
    const err, const a = try answerTo(arena, &identity, hello);
    try testing.expectEqual(error.TlsConnectionTruncated, err);
    const b = (try answerTo(arena, &identity, hello))[1];
    // The server's random, and the end of its hello: its share.
    try testing.expect(!std.mem.eql(u8, a[11..43], b[11..43]));
    const end = 5 + std.mem.readInt(u16, a[3..5], .big);
    try testing.expect(!std.mem.eql(u8, a[end - 32 .. end], b[end - 32 .. end]));
}

test "OpenSSL agrees on the best group that both have" {
    const listed = std.process.run(testing.allocator, io, .{
        .argv = &.{ "openssl", "list", "-kem-algorithms" },
    }) catch return error.SkipZigTest;
    defer testing.allocator.free(listed.stdout);
    defer testing.allocator.free(listed.stderr);
    if (std.mem.find(u8, listed.stdout, "X25519MLKEM768") == null) return error.SkipZigTest;
    var identity: Identity = try .parse(testing.allocator, files[0][0], files[0][1]);
    defer identity.deinit();
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var buffer: [32]u8 = undefined;
    const port = listener.socket.address.getPort();
    const address = try std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{port});
    for ([_][2][]const u8{
        .{ "X25519MLKEM768", "Negotiated TLS1.3 group: X25519MLKEM768\n" },
        .{ "X25519", "Peer Temp Key: X25519," },
        // `*` marks what it sends a share of: asked again, for the better one.
        .{ "*X25519:X25519MLKEM768", "Negotiated TLS1.3 group: X25519MLKEM768\n" },
        .{ "*P-256:X25519", "Peer Temp Key: X25519," },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var client = try io.concurrent(std.process.run, .{ testing.allocator, io, std.process.RunOptions{
            .argv = &.{ "openssl", "s_client", "-connect", address, "-groups", case[0] },
        } });
        defer if (client.cancel(io)) |got| {
            testing.allocator.free(got.stdout);
            testing.allocator.free(got.stderr);
        } else |_| {};
        try echo(try listener.accept(io), &identity);
        const said = (try client.await(io)).stdout;
        errdefer std.debug.print("{s}\n", .{said});
        try testing.expect(std.mem.find(u8, said, case[1]) != null);
    }
}

test "a client that guessed another group is asked again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var identity: Identity = try .parse(arena, files[0][0], files[0][1]);
    const first = try helloOf(arena, &.{ versions, groups, signatures, no_share });
    const err, const said = try answerTo(arena, &identity, first);
    try testing.expectEqual(error.TlsConnectionTruncated, err);
    try testing.expectEqualSlices(u8, &tls.hello_retry_request_sequence, said[11..43]);
    // Twice is once too often.
    const again = try std.mem.concat(arena, u8, &.{ first, first });
    try testing.expectEqual(error.TlsIllegalParameter, (try answerTo(arena, &identity, again))[0]);
    const change = [_]u8{ 20, 3, 3, 0, 1, 1 };
    const second = try helloOf(arena, &.{ versions, groups, signatures, share });
    const both = try std.mem.concat(arena, u8, &.{ first, &change, second });
    const later, const all = try answerTo(arena, &identity, both);
    try testing.expectEqual(error.TlsConnectionTruncated, later);
    try testing.expect(all.len > said.len + 500); // up to the certificate
}

test "reading PEM files" {
    const gpa = testing.allocator;
    const cert = files[0][0];
    {
        // Both in one file, in the older form of the key.
        const all = "a comment\n" ++ @embedFile("testdata/p256-old.key") ++ cert;
        var identity: Identity = try .parse(gpa, all, all);
        defer identity.deinit();
        try testing.expectEqual(2, identity.chain.len);
        try testing.expectEqualStrings("localhost", identity.name().?);
        try testing.expect(identity.isFor("a.example.com"));
        try testing.expect(!identity.isFor("example.org"));
    }
    var old: Identity = try .parse(gpa, files[2][0], @embedFile("testdata/rsa-old.key"));
    old.deinit();
    const key = files[0][1];
    const ec = "-----BEGIN EC PRIVATE KEY-----\n";
    for ([_]struct { []const u8, []const u8, anyerror }{
        .{ "", key, error.InvalidCertificate },
        .{ cert[0..200], key, error.InvalidCertificate },
        .{ "-----BEGIN CERTIFICATE-----\nMAA*\n-----END CERTIFICATE-----", key, error.InvalidCertificate },
        .{ "-----BEGIN CERTIFICATE-----\nMAAA\n-----END CERTIFICATE-----", key, error.InvalidCertificate },
        .{ cert, "", error.NoKey },
        .{ cert, cert, error.NoKey },
        .{ cert, files[1][1], error.KeyMismatch },
        .{ cert, files[2][1], error.KeyMismatch },
        .{ files[2][0], key, error.KeyMismatch },
        .{ cert, @embedFile("testdata/locked.key"), error.EncryptedKey },
        .{ cert, ec ++ "Proc-Type: 4,ENCRYPTED\n\nAAAA\n-----END EC PRIVATE KEY-----", error.EncryptedKey },
        .{ cert, ec ++ "MAA=\n-----END EC PRIVATE KEY-----", error.InvalidKey },
        .{ cert, ec ++ "\n-----END EC PRIVATE KEY-----", error.InvalidKey },
    }) |case| try testing.expectError(case[2], Identity.parse(gpa, case[0], case[1]));
}

/// Shakes hands with whoever connects next, and hangs up.
fn greet(listener: *Io.net.Server, https: Https) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in: [512]u8 = undefined;
    var out: [512]u8 = undefined;
    const timeout: Io.Duration = .fromSeconds(30);
    const c = https.vtable.accept(https, testing.allocator, io, stream, &in, &out, timeout) catch
        return;
    https.vtable.close(c);
}

/// What a client that trusts `ca` thinks of the certificate it is shown.
fn visit(listener: *Io.net.Server, https: Https) !void {
    var greeting = try io.concurrent(greet, .{ listener, https });
    defer greeting.cancel(io) catch {};
    const peer = try testing.allocator.create(Peer);
    defer testing.allocator.destroy(peer);
    peer.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    const result = peer.shake("localhost", null);
    peer.stream.close(io);
    try greeting.await(io);
    return result;
}

/// Without the one between it and the authority, so that clients refuse it (each system with an
/// error of its own): how these tests tell it from the others.
pub fn alone(pem: []const u8) []const u8 {
    const end = "-----END CERTIFICATE-----\n";
    return pem[0 .. std.mem.find(u8, pem, end).? + end.len];
}

test "a renewed certificate is for those who come later, and only with its key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cert", .data = files[0][0] });
    try tmp.dir.writeFile(io, .{ .sub_path = "key", .data = files[0][1] });
    var both: IdentityFiles = try .load(testing.allocator, io, tmp.dir, "cert", "key");
    defer both.deinit();
    both.every = .zero;
    const Heard = struct {
        buffer: [8]?anyerror = undefined,
        len: usize = 0,

        fn changed(context: ?*anyopaque, failed: ?anyerror) void {
            const heard: *@This() = @ptrCast(@alignCast(context.?));
            heard.buffer[heard.len] = failed;
            heard.len += 1;
        }
    };
    var heard: Heard = .{};
    both.report = .{ .context = &heard, .changed = Heard.changed };
    const https = both.https();
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    try visit(&listener, https);

    // One that has begun, and says nothing yet.
    var greeting = try io.concurrent(greet, .{ &listener, https });
    defer greeting.cancel(io) catch {};
    const early = try testing.allocator.create(Peer);
    defer testing.allocator.destroy(early);
    early.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer early.stream.close(io);
    while (true) : (try io.sleep(.fromMilliseconds(1), .awake)) {
        try both.mutex.lock(io);
        defer both.mutex.unlock(io);
        if (both.held.users == 2) break;
    }
    // The key is written after the certificate.
    try tmp.dir.writeFile(io, .{ .sub_path = "cert", .data = alone(files[1][0]) });
    for (0..2) |_| try visit(&listener, https);
    try testing.expectEqualSlices(?anyerror, &.{error.KeyMismatch}, heard.buffer[0..heard.len]);
    try tmp.dir.writeFile(io, .{ .sub_path = "key", .data = files[1][1] });
    for (0..2) |_|
        try testing.expect(std.meta.isError(visit(&listener, https)));
    try testing.expectEqualSlices(
        ?anyerror,
        &.{ error.KeyMismatch, null },
        heard.buffer[0..heard.len],
    );
    // The early one gets what was there when it came.
    try early.shake("localhost", null);
    try greeting.await(io);
    try testing.expectEqual(1, both.held.users);

    // A file that is gone, and back with others in it.
    try tmp.dir.deleteFile(io, "key");
    for (0..2) |_|
        try testing.expect(std.meta.isError(visit(&listener, https)));
    try tmp.dir.writeFile(io, .{ .sub_path = "cert", .data = files[2][0] });
    try tmp.dir.writeFile(io, .{ .sub_path = "key", .data = files[2][1] });
    try visit(&listener, https);
    try testing.expectEqualSlices(
        ?anyerror,
        &.{ error.KeyMismatch, null, error.FileNotFound, null },
        heard.buffer[0..heard.len],
    );
    // Not looked at each time.
    both.every = .fromSeconds(3600);
    try tmp.dir.deleteFile(io, "key");
    try visit(&listener, https);
    try testing.expectEqual(4, heard.len);
}

test "certificates renewed while many shake hands" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cert", .data = files[0][0] });
    try tmp.dir.writeFile(io, .{ .sub_path = "key", .data = files[0][1] });
    var both: IdentityFiles = try .load(testing.allocator, io, tmp.dir, "cert", "key");
    defer both.deinit();
    both.every = .zero;
    const https = both.https();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const both_curves: Extension = .{ 13, &.{ 0, 4, 4, 3, 5, 3 } };
    const hello = try helloOf(arena_state.allocator(), &.{ versions, groups, both_curves, share });
    const Visitor = struct {
        fn run(h: Https, bytes: []const u8) !void {
            var in: [Server.min_input]u8 = undefined;
            var out: [1 << 14]u8 = undefined;
            for (0..20) |_| {
                if (h.source.renew) |renew| try renew(h.source.context);
                const identity = h.source.take(h.source.context);
                defer h.source.give(h.source.context, identity);
                var fixed: Io.Reader = .fixed(bytes);
                var limited = fixed.limited(.unlimited, &in);
                var writer: Io.Writer = .fixed(&out);
                var write_buffer: [64]u8 = undefined;
                // As far as the client's answer: signed with a key that is still there.
                const shaken = Server.init(&limited.interface, &writer, .{
                    .identity = identity,
                    .io = io,
                    .read_buffer = &.{},
                    .write_buffer = &write_buffer,
                });
                try testing.expectError(error.TlsConnectionTruncated, shaken);
            }
        }
    };
    var visitors: [8]Io.Future(@typeInfo(@TypeOf(Visitor.run)).@"fn".return_type.?) = undefined;
    var started: usize = 0;
    defer for (visitors[0..started]) |*one| one.cancel(io) catch {};
    for (&visitors) |*one| {
        one.* = try io.concurrent(Visitor.run, .{ https, hello });
        started += 1;
    }
    for (0..20) |i| {
        const pair = if (i % 2 == 0) files[1] else files[0];
        try tmp.dir.writeFile(io, .{ .sub_path = "cert", .data = pair[0] });
        try tmp.dir.writeFile(io, .{ .sub_path = "key", .data = pair[1] });
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    for (&visitors) |*one| try one.await(io);
    try testing.expectEqual(1, both.held.users);
}

test "the client's certificate, for OpenSSL" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { []const u8, []const u8 }{
        .{ "ca.pem", ca },                                                                  .{ "cert.pem", files[0][0] }, .{ "key.pem", files[0][1] },
        .{ "chain.pem", std.mem.cut(u8, files[0][0], "-----END CERTIFICATE-----\n").?[1] },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const port = port: {
        var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
        defer listener.deinit(io);
        break :port listener.socket.address.getPort();
    };
    var text: [8]u8 = undefined;
    // LibreSSL, as macOS has it, does not take all of what follows.
    const version = std.process.run(testing.allocator, io, .{
        .argv = &.{ "openssl", "version" },
    }) catch return error.SkipZigTest;
    defer testing.allocator.free(version.stdout);
    defer testing.allocator.free(version.stderr);
    if (!std.mem.startsWith(u8, version.stdout, "OpenSSL 3")) return error.SkipZigTest;
    // -Verify: no client gets in without one from `ca`.
    var child = std.process.spawn(io, .{
        .argv = &.{
            "openssl",     "s_server",  "-accept",              try std.fmt.bufPrint(&text, "{d}", .{port}),
            "-cert",       "cert.pem",  "-key",                 "key.pem",
            "-CAfile",     "ca.pem",    "-Verify",              "3",
            "-cert_chain", "chain.pem", "-verify_return_error", "-tls1_3",
            "-www",
        },
        .cwd = .{ .dir = tmp.dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer child.kill(io);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const peer = try testing.allocator.create(Peer);
    defer testing.allocator.destroy(peer);
    inline for (files) |pair| {
        var identity: Identity = try .parse(testing.allocator, pair[0], pair[1]);
        defer identity.deinit();
        peer.stream = for (0..200) |_| {
            break address.connect(io, .{ .mode = .stream }) catch {
                try io.sleep(.fromMilliseconds(50), .awake);
                continue;
            };
        } else return error.SkipZigTest;
        defer peer.stream.close(io);
        try peer.shake("localhost", &identity);
        try peer.send("GET / HTTP/1.0\r\n\r\n");
        try testing.expectEqualStrings("HTTP/1.0 200 ok", try peer.client.reader.take(15));
    }
    // One without is told so, once it listens.
    peer.stream = try address.connect(io, .{ .mode = .stream });
    defer peer.stream.close(io);
    try peer.shake("localhost", null);
    try testing.expectError(error.ReadFailed, peer.client.reader.takeByte());
    try testing.expectEqual(error.TlsAlert, peer.client.read_err.?);
    try testing.expectEqual(.certificate_required, peer.client.alert.?.description);
}
