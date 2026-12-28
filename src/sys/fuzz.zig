//! Coverage-guided fuzz tests of `sys`'s parsers of untrusted input: SSH's wire types,
//! its transport (packets and the key exchange, from either side), public keys and
//! `authorized_keys` lines, private key files, and SSH signatures; the CBOR that
//! WebAuthn authenticators send, their authenticator data and COSE keys, and their CTAPHID
//! reports and CTAP2 responses; the WebAuthn JSON relying parties and browsers send; OpenSSH
//! certificates; an SFTP server's answers; `ssh_config` files; update patches; `.gitignore`
//! files; what a browser brings back from a login; proxies' URLs, exceptions, and answers;
//! cache entries; OTLP's variables, and the lines of a log sent with it; the text of
//! schedules, and what service managers say of a job; what goes into a package and a bill of
//! materials; server-sent events; what `sys.http` reads in an answer: links, rate limits,
//! and errors; requests to an MCP server, and what one says to a client; HTTP/2's frames and
//! headers, a gRPC server's answers, protobuf messages, and what a client says to a TLS server
//! before it has keys, and the PEM files of a certificate and its key.
//!
//! `zig build fuzz --fuzz` (or `--fuzz=100K` for a bounded run) explores them from the seeds
//! below; a plain `zig build fuzz` (and `zig build unit`) replays the seeds and the
//! regressions, so a crash the fuzzer finds becomes a regression test by adding its input.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const wire = @import("ssh/wire.zig");
const transport = @import("ssh/transport.zig");
const keys = @import("ssh/keys.zig");
const login = @import("security/login.zig");
const cbor = @import("security/cbor.zig");
const webauthn = @import("security/webauthn.zig");
const ctap = @import("security/ctap.zig");
const certificate = @import("ssh/certificate.zig");
const known_hosts = @import("ssh/known_hosts.zig");
const config = @import("ssh/config.zig");
const socks = @import("ssh/socks.zig");
const forwarding = @import("ssh/forwarding.zig");
const Client = @import("ssh/Client.zig");
const Server = @import("ssh/Server.zig");
const SftpClient = @import("ssh/SftpClient.zig");
const sftp = @import("ssh/sftp.zig");
const delta = @import("distribution/delta.zig");
const packages = @import("distribution/packages.zig");
const sbom = @import("distribution/sbom.zig");
const gitignore = @import("walk").gitignore;
const Proxy = @import("distribution/Proxy.zig");
const Cache = @import("system/Cache.zig");
const service = @import("system/service.zig");
const otlp = @import("observability/otlp.zig");
const sse = @import("http/sse.zig");
const Answer = @import("http/Response.zig");
const McpServer = @import("mcp/Server.zig");
const McpClient = @import("mcp/Client.zig");
const mcp_login = @import("mcp/login.zig");
const McpResponse = @import("http/Response.zig");
const http2 = @import("http2/root.zig");
const grpc = @import("grpc/root.zig");
const TlsServer = @import("tls/Server.zig");
const TlsIdentity = @import("tls/Identity.zig");
const protobuf = @import("protobuf/root.zig");
const protobuf_tests = @import("protobuf/tests.zig");

/// The longest input a target reads.
const max_input = 1 << 13;

/// `docs` as fuzzer inputs: each a 4-byte little-endian length, then the bytes, which is
/// how `std.testing.Smith.slice` reads them.
fn inputs(arena: Allocator, docs: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, docs.len);
    for (docs, out) |doc, *entry| {
        const bytes = try arena.alloc(u8, 4 + doc.len);
        std.mem.writeInt(u32, bytes[0..4], @intCast(doc.len), .little);
        @memcpy(bytes[4..], doc);
        entry.* = bytes;
    }
    return out;
}

/// The bytes a target reads, in `testing.allocator`: exactly as long as the input, so that
/// reading past its end is caught.
fn take(smith: *testing.Smith) Allocator.Error![]u8 {
    const buffer = try testing.allocator.alloc(u8, max_input);
    errdefer testing.allocator.free(buffer);
    const len = smith.slice(buffer);
    return testing.allocator.realloc(buffer, len);
}

fn fuzzWith(
    comptime testOne: fn (void, *testing.Smith) anyerror!void,
    docs: []const []const u8,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, testOne, .{ .corpus = try inputs(arena_state.allocator(), docs) });
}

fn hostKey() keys.KeyPair {
    return .fromSeed(@splat(3));
}

// Wire types and public keys.

/// A reader never reads past its end; a public key that parses writes as an
/// `authorized_keys` line that reads back as itself, and checking a signature with it is
/// an error at worst.
fn fuzzKeyBlob(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var r: wire.Reader = .init(bytes);
    for (bytes) |selector| {
        switch (selector % 5) {
            0 => _ = r.string() catch break,
            1 => _ = r.mpint() catch break,
            2 => _ = r.int() catch break,
            3 => _ = r.boolean() catch break,
            else => _ = r.take(selector / 5) catch break,
        }
        try testing.expect(r.index <= bytes.len);
    }
    _ = wire.negotiate(bytes, &transport.kex_algorithms);

    // The first string is the key, the second the signature, the rest the data.
    var parts: wire.Reader = .init(bytes);
    const blob = parts.string() catch return;
    const signature = parts.string() catch "";
    const key = keys.PublicKey.parse(blob) catch return;
    key.verify(signature, parts.rest()) catch {};
    var fingerprint: [50]u8 = undefined;
    _ = key.fingerprint(&fingerprint);
    var line: std.Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    try key.writeLine(&line.writer, "comment");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const back = (try keys.parseLine(arena_state.allocator(), line.written())).?;
    try testing.expectEqualSlices(u8, blob, back.key.blob);
    try testing.expectEqualStrings("comment", back.comment);
}

test "fuzz: ssh key blobs and signatures" {
    const gpa = testing.allocator;
    var b: wire.Builder = .init(gpa);
    defer b.deinit();
    const blob = hostKey().publicBlob();
    try b.string(&blob);
    try b.string(&hostKey().sign("data"));
    try b.raw("data");
    const ed25519 = try gpa.dupe(u8, b.bytes());
    defer gpa.free(ed25519);
    b.list.clearRetainingCapacity();
    try b.string("\x00\x00\x00\x07ssh-rsa\x00\x00\x00\x03\x01\x00\x01\x00\x00\x00\x02\x00\xc1");
    try b.string("\x00\x00\x00\x0crsa-sha2-256\x00\x00\x00\x01\x05");
    const rsa = try gpa.dupe(u8, b.bytes());
    defer gpa.free(rsa);
    // A security key's: the application in the key; flags and a count after the signature.
    b.list.clearRetainingCapacity();
    try b.string("\x00\x00\x00\x1a" ++ keys.SecurityKey.ed25519_name ++ "\x00\x00\x00\x20" ++
        blob[blob.len - 32 ..] ++ "\x00\x00\x00\x04ssh:");
    try b.string("\x00\x00\x00\x1a" ++ keys.SecurityKey.ed25519_name ++ "\x00\x00\x00\x40" ++
        @as([64]u8, @splat(7)) ++ "\x01\x00\x00\x00\x09");
    try fuzzWith(fuzzKeyBlob, &[_][]const u8{
        ed25519,
        rsa,
        b.bytes(),
    } ++ key_blob_regressions);
}

/// Inputs that once broke the wire reader or the key parser.
const key_blob_regressions = [_][]const u8{};

/// Every key `parseAuthorizedKeys` finds writes back as a line that reads as the same key.
fn fuzzAuthorizedKeys(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (try keys.parseAuthorizedKeys(arena, text)) |entry| {
        var line: std.Io.Writer.Allocating = .init(arena);
        try entry.key.writeLine(&line.writer, "");
        const back = (try keys.parseLine(arena, line.written())).?;
        try testing.expect(back.key.eql(entry.key));
        _ = entry.userCheck();
        try testing.expectEqual(entry.key.isSecurityKey(), entry.key.application() != null);
    }
}

test "fuzz: authorized_keys" {
    const gpa = testing.allocator;
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    const blob = hostKey().publicBlob();
    const key: keys.PublicKey = try .parse(&blob);
    try key.writeLine(&line.writer, "ada@host");
    const text = try std.mem.concat(gpa, u8, &.{
        "# comment\n\n",
        line.written(),
        "\nfrom=\"10.0.0.1\",command=\"echo a b\",no-pty ",
        line.written(),
        "\nrestrict ssh-rsa AAAA x\necdsa-sha2-nistp256 AAAAE2VjZHNh\n",
        "sk-ssh-ed25519@openssh.com AAAA\n",
    });
    defer gpa.free(text);
    const strong = keys.test_keys[3].public;
    const held = "verify-required,no-touch-required " ++ keys.SecurityKey.test_keys[1].public;
    try fuzzWith(fuzzAuthorizedKeys, &[_][]const u8{
        text,
        strong,
        held,
    } ++ authorized_regressions);
}

/// Inputs that once broke the `authorized_keys` reader.
const authorized_regressions = [_][]const u8{
    // A tab between fields stopped the scan where it was, forever.
    "from=x\tssh-ed25519 AAAA",
};

// Private keys and signatures.

/// What the encrypted seeds are under. A file that asks for more than one round of bcrypt is
/// refused, so that fuzzing stays fast.
const seed_passphrase = "pw";
const seed_rounds = 1;

fn fuzzPrivateKey(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var comment: []const u8 = undefined;
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", seed_passphrase }) |passphrase| {
        const read = keys.PrivateKey.readWithin(
            testing.allocator,
            text,
            passphrase,
            &comment,
            arena,
            seed_rounds,
        );
        const key = read catch |err| switch (err) {
            error.InvalidKey, error.UnsupportedKey, error.WrongPassphrase => continue,
            error.PassphraseNeeded => {
                try testing.expectEqual(0, passphrase.len);
                continue;
            },
            error.OutOfMemory => return err,
        };
        _ = try keys.PublicKey.parse(try key.publicBlob(arena));
    }
}

test "fuzz: openssh private keys" {
    const gpa = testing.allocator;
    var plain: std.Io.Writer.Allocating = .init(gpa);
    defer plain.deinit();
    try hostKey().writePrivate(gpa, testing.io, &plain.writer, "ada@host", "", 0);
    const strong: keys.PrivateKey = .{ .mldsa44_ed25519 = try .fromSeed(@splat(4)) };
    var composite: std.Io.Writer.Allocating = .init(gpa);
    defer composite.deinit();
    try strong.writePrivate(gpa, testing.io, &composite.writer, "ada@host", "", 0);
    var sealed: std.Io.Writer.Allocating = .init(gpa);
    defer sealed.deinit();
    try hostKey().writePrivate(gpa, testing.io, &sealed.writer, "", seed_passphrase, seed_rounds);
    const encrypted = [_][]const u8{
        sealed.written(),
        keys.SecurityKey.test_keys[0].private,
        keys.SecurityKey.test_keys[1].private,
    } ++ sealed_seeds;
    // Else the passphrase is for nothing.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    for (encrypted) |text| {
        const arena = arena_state.allocator();
        _ = try keys.PrivateKey.readWithin(gpa, text, seed_passphrase, null, arena, seed_rounds);
        const without = keys.PrivateKey.readWithin(gpa, text, "", null, arena, seed_rounds);
        try testing.expectError(error.PassphraseNeeded, without);
    }
    const slow = keys.test_keys[0].private;
    const refused =
        keys.PrivateKey.readWithin(gpa, slow, "pw", null, arena_state.allocator(), seed_rounds);
    try testing.expectError(error.UnsupportedKey, refused);
    try fuzzWith(fuzzPrivateKey, &[_][]const u8{
        plain.written(),
        keys.test_keys[1].private,
        keys.test_keys[2].private,
        composite.written(),
    } ++ encrypted ++ private_regressions);
}

/// One key under each other cipher `ssh-keygen -Z` has, by its name.
const sealed_seeds = seeds: {
    @setEvalBranchQuota(100_000);
    const end = "-----END OPENSSH PRIVATE KEY-----\n";
    var rest: []const u8 = @embedFile("ssh/testdata/ed25519ciphers");
    var out: [5][]const u8 = undefined;
    for (&out) |*seed| seed.*, rest = std.mem.cut(u8, rest, end).?;
    for (&out) |*seed| seed.* = seed.* ++ end;
    if (rest.len > 0) @compileError("more seeds");
    break :seeds out;
};

/// Inputs that once broke the private key reader.
const private_regressions = [_][]const u8{};

/// The input is the namespace's length (one byte), the namespace, the message's length
/// (one byte), the message, then the armored signature.
fn fuzzSignature(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var r: wire.Reader = .init(bytes);
    const namespace = r.take(r.byte() catch 0) catch "";
    const message = r.take(r.byte() catch 0) catch "";
    const verified = keys.verifySignedMessage(testing.allocator, r.rest(), namespace, message);
    const signer = verified catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    if (signer.key()) |key| _ = try keys.PublicKey.parse(key.blob);
}

test "fuzz: ssh signatures" {
    const gpa = testing.allocator;
    var armored: std.Io.Writer.Allocating = .init(gpa);
    defer armored.deinit();
    try keys.signMessage(gpa, &armored.writer, hostKey(), "file", "hello");
    const seed = try std.mem.concat(gpa, u8, &.{ "\x04file\x05hello", armored.written() });
    defer gpa.free(seed);
    const held = "\x04file\x05hello" ++ @embedFile("ssh/testdata/ecdsask.sig");
    try fuzzWith(fuzzSignature, &[_][]const u8{ seed, held } ++ signature_regressions);
}

/// Inputs that once broke the signature reader.
const signature_regressions = [_][]const u8{};

// The transport.

/// The first byte picks the side; the rest is what the peer sends. Without the peer's
/// keys nothing gets past the first `NEWKEYS`, so this covers the version exchange, the
/// plaintext packets, and the key exchange messages.
fn fuzzTransport(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    var in: std.Io.Reader = .fixed(bytes[1..]);
    var sink: [256]u8 = undefined;
    var out: std.Io.Writer.Discarding = .init(&sink);
    var t: transport.Transport = if (bytes[0] & 1 == 0)
        .init(testing.allocator, testing.io, &in, &out.writer, hostKey(), "SSH-2.0-termancy")
    else
        .initClient(testing.allocator, testing.io, &in, &out.writer, "SSH-2.0-termancy");
    defer t.deinit();
    t.handshake() catch |err| return expectTransportError(err);
    while (true) _ = t.read() catch |err| return expectTransportError(err);
}

fn expectTransportError(err: transport.Error) !void {
    switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

/// What `EXT_INFO` says of the server's algorithms lies inside the message.
fn fuzzExtInfo(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    const list = (transport.serverSigAlgs(bytes) catch return) orelse return;
    try testing.expect(list.len < bytes.len);
    _ = wire.listHas(list, "rsa-sha2-512");
}

test "fuzz: SOCKS requests" {
    try fuzzWith(fuzzSocks, &.{
        "\x05\x01\x00\x05\x01\x00\x03\x05a.lan\x01\xbbGET / HTTP/1.1\r\n",
        "\x05\x02\x02\x00\x05\x01\x00\x04\x20\x01\x0d\xb8\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
            "\x00\x00\x01\x00\x16",
        "\x05\x01\x00\x05\x01\x00\x01\x7f\x00\x00\x01\x00\x50",
        "\x04\x01\x00\x50\x00\x00\x00\x07me\x00a.lan\x00",
        "\x04\x01\x00\x50\x0a\x00\x00\x01\x00",
    });
}

fn fuzzSocks(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    // As from a socket: a buffer that is smaller than the request.
    var source: std.Io.Reader = .fixed(bytes);
    var in_buffer: [16]u8 = undefined;
    var limited = source.limited(.unlimited, &in_buffer);
    var out_buffer: [12]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buffer);
    var host: [socks.max_host]u8 = undefined;
    const asked = socks.read(&limited.interface, &out, &host) catch |err| switch (err) {
        error.Refused, error.EndOfStream => return,
        // No more is ever said than fits, and nothing else fails.
        error.WriteFailed, error.ReadFailed => return err,
    };
    try testing.expect(asked.host.len > 0);
    for (asked.host) |b| try testing.expect(b > ' ' and b < 0x7f);
}

test "fuzz: what -L, -R, and -D take" {
    try fuzzWith(fuzzForwarding, &.{
        "8080:localhost:80", "[::1]:0:[fe80::1]:22", "*:1:h:2", ":1:h:2", "127.0.0.1:1080",
        "1:2:3:4:5",         "[::1",                 "[]:[]",   "65536",
    });
}

fn fuzzForwarding(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    if (forwarding.Listen.parse(text)) |listen| {
        _ = listen.address();
        try testing.expectEqual(null, std.mem.indexOfScalar(u8, listen.remoteAddress(), '/'));
    } else |_| {}
    const f = forwarding.Forward.parse(text) catch return;
    _ = f.listen.address();
    // Written out, it is what it was.
    const again = try std.fmt.allocPrint(testing.allocator, "{d}:{f}", .{ f.listen.port, f });
    defer testing.allocator.free(again);
    const back: forwarding.Forward = try .parse(again);
    try testing.expectEqualStrings(f.host, back.host);
    try testing.expectEqual(f.host_port, back.host_port);
}

test "fuzz: ssh ext-info" {
    const gpa = testing.allocator;
    var b: wire.Builder = .init(gpa);
    defer b.deinit();
    try b.byte(transport.msg.ext_info);
    try b.int(2);
    try b.string("publickey-hostbound@openssh.com");
    try b.string("0");
    try b.string("server-sig-algs");
    try b.names(&.{ "ssh-ed25519", "rsa-sha2-512" });
    try fuzzWith(fuzzExtInfo, &.{b.bytes()});
}

/// A `known_hosts` file of any bytes, by which no key becomes known that is not in it.
fn fuzzKnownHosts(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    const blob = hostKey().publicBlob();
    const key = keys.PublicKey.parse(&blob) catch unreachable;
    if (known_hosts.check(text, "a.lan", 2222, key) == .known) {
        var encoded: [68]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&encoded, &blob);
        try testing.expect(std.mem.indexOf(u8, text, &encoded) != null);
    }
    const all = &transport.host_key_algorithms;
    var out: [2 * all.len][]const u8 = undefined;
    const offered = known_hosts.algorithms(text, "a.lan", 2222, all, &out).len;
    try testing.expect(offered == all.len or offered == out.len);
}

test "fuzz: known_hosts" {
    const line = "[a.lan]:2222 ssh-ed25519 " ++
        "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n";
    try fuzzWith(fuzzKnownHosts, &.{
        line ++ "@revoked *,!b " ++ line,
        "@cert-authority " ++ line,
        "|1|lo5QFFugFU1HuklJ758Gj+QhPiQ=|ajbkt5dgCaUf5qpL5B/8HOuVlgE= ssh-rsa AAAA\n",
    });
}

/// What a server asks lies inside its message, however many prompts it claims.
fn fuzzChallenge(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    var buffer: [Client.Challenge.max_prompts]Client.Challenge.Prompt = undefined;
    const challenge = Client.Challenge.parse(bytes, &buffer) catch return;
    var total = challenge.name.len + challenge.instruction.len;
    for (challenge.prompts) |p| total += p.text.len;
    try testing.expect(total < bytes.len);
}

test "fuzz: keyboard-interactive questions" {
    var b: wire.Builder = .init(testing.allocator);
    defer b.deinit();
    try b.byte(transport.msg.userauth_info_request);
    for ([_][]const u8{ "name", "instruction", "" }) |text| try b.string(text);
    try b.int(2);
    try b.string("Password: ");
    try b.boolean(false);
    try b.string("Token: ");
    try b.boolean(true);
    try fuzzWith(fuzzChallenge, &.{b.bytes()});
}

/// As many answers as were asked for, inside their message, and nothing else in it.
fn fuzzAnswers(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    var buffer: [3][]const u8 = undefined;
    const out = buffer[0 .. bytes[0] % 4];
    Server.Conversation.parseAnswers(bytes, out) catch return;
    var total: usize = 1 + 4;
    for (out) |answer| total += 4 + answer.len;
    try testing.expectEqual(bytes.len, total);
}

test "fuzz: keyboard-interactive answers" {
    try fuzzWith(fuzzAnswers, &.{
        // The first byte asks for two.
        "\x3e\x00\x00\x00\x02\x00\x00\x00\x06123456\x00\x00\x00\x00",
        "\x3c\x00\x00\x00\x00",
    });
}

/// A plaintext packet carrying `payload`.
fn packet(b: *wire.Builder, payload: []const u8) !void {
    var padding = 8 - (5 + payload.len) % 8;
    if (padding < 4) padding += 8;
    try b.int(@intCast(1 + payload.len + padding));
    try b.byte(@intCast(padding));
    try b.raw(payload);
    for (0..padding) |_| try b.byte(0);
}

fn kexinit(gpa: Allocator, kex: []const []const u8) ![]u8 {
    var b: wire.Builder = .init(gpa);
    defer b.deinit();
    try b.byte(transport.msg.kexinit);
    try b.raw(&@as([16]u8, @splat(9)));
    try b.names(kex);
    try b.names(&.{"ssh-ed25519"});
    try b.names(&transport.ciphers);
    try b.names(&transport.ciphers);
    try b.names(&.{"hmac-sha2-256"});
    try b.names(&.{"hmac-sha2-256"});
    try b.names(&.{"none"});
    try b.names(&.{"none"});
    try b.names(&.{});
    try b.names(&.{});
    try b.boolean(false);
    try b.int(0);
    return b.list.toOwnedSlice(gpa);
}

test "fuzz: ssh transport" {
    const gpa = testing.allocator;
    const client_init = try kexinit(gpa, &.{
        "curve25519-sha256", "kex-strict-c-v00@openssh.com", "ext-info-c",
    });
    defer gpa.free(client_init);
    const server_init = try kexinit(gpa, &.{
        "mlkem768x25519-sha256", "curve25519-sha256", "kex-strict-s-v00@openssh.com",
    });
    defer gpa.free(server_init);

    // To the server: a banner line, the version, KEXINIT, the client's key, NEWKEYS.
    var to_server: wire.Builder = .init(gpa);
    defer to_server.deinit();
    try to_server.raw("\x00banner\r\nSSH-2.0-OpenSSH_9.9\r\n");
    try packet(&to_server, client_init);
    try packet(&to_server, &[_]u8{transport.msg.kex_init} ++ .{ 0, 0, 0, 32 } ++
        @as([32]u8, @splat(5)));
    try packet(&to_server, &.{transport.msg.newkeys});

    // To the client: the version, KEXINIT, the server's reply (signed wrongly), NEWKEYS.
    var reply: wire.Builder = .init(gpa);
    defer reply.deinit();
    try reply.byte(transport.msg.kex_reply);
    try reply.string(&hostKey().publicBlob());
    try reply.string(&@as([32]u8, @splat(5)));
    try reply.string(&hostKey().sign("not the exchange hash"));
    var to_client: wire.Builder = .init(gpa);
    defer to_client.deinit();
    try to_client.raw("\x01SSH-2.0-OpenSSH_9.9\r\n");
    try packet(&to_client, server_init);
    try packet(&to_client, reply.bytes());
    try packet(&to_client, &.{transport.msg.newkeys});

    try fuzzWith(fuzzTransport, &[_][]const u8{ to_server.bytes(), to_client.bytes() } ++
        transport_regressions);
}

/// Inputs that once broke the transport.
const transport_regressions = [_][]const u8{};

// CBOR.

/// Skipping an item reads no further than the input, a map or array is skipped whole, and a
/// boolean is one byte.
fn fuzzCbor(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var r: cbor.Reader = .{ .bytes = bytes };
    while (!r.atEnd()) {
        r.skip() catch break;
        try testing.expect(r.pos <= bytes.len);
    }
    var typed: cbor.Reader = .{ .bytes = bytes };
    while (!typed.atEnd()) {
        switch (typed.peek() catch break) {
            .unsigned, .negative => _ = typed.int() catch break,
            .bytes => _ = typed.byteString() catch break,
            .text => _ = typed.textString() catch break,
            .array => _ = typed.array() catch break,
            .map => _ = typed.map() catch break,
            .simple => {
                const at = typed.pos;
                _ = typed.boolean() catch break;
                try testing.expectEqual(at + 1, typed.pos);
            },
            .tag => typed.skip() catch break,
        }
    }
}

test "fuzz: cbor" {
    try fuzzWith(fuzzCbor, &[_][]const u8{
        // {1: "public-key", 3: -7, -1: h'0102', "up": true, [1, [2]]: 0}
        "\xa5\x01\x6apublic-key\x03\x26\x20\x42\x01\x02\x62up\xf5\x82\x01\x81\x02\x00",
        "\x1b\xff\xff\xff\xff\xff\xff\xff\xff\x3b\x7f\xff\xff\xff\xff\xff\xff\xff\xc6\x40",
    } ++ cbor_regressions);
}

/// Inputs that once broke the CBOR reader.
const cbor_regressions = [_][]const u8{
    // A half float whose bits are 21 read as `true`.
    "\xf9\x00\x15",
};

// WebAuthn.

/// Authenticator data: what `attestedCredential` reads covers the input unless the ED flag
/// announces extensions, and a COSE key that reads checks a signature, at worst with an
/// error. The input is tried as a COSE key alone too.
fn fuzzAuthenticatorData(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    _ = webauthn.PublicKey.fromCose(bytes) catch {};
    const data = webauthn.AuthenticatorData.parse(bytes) catch return;
    const attested = webauthn.attestedCredential(bytes) catch return;
    if (!data.flags.extension_data) {
        const read = webauthn.AuthenticatorData.min_len + 18 + attested.id.len +
            attested.public_key.len;
        try testing.expectEqual(bytes.len, read);
    }
    const key = webauthn.PublicKey.fromCose(attested.public_key) catch return;
    webauthn.verifySignature(key, .{
        .raw_id = attested.id,
        .client_data_json = "{}",
        .authenticator_data = bytes,
        .signature = attested.id,
    }) catch {};
}

/// Authenticator data for `example.com` with `flags`, a two-byte credential ID, `key`, and
/// `after` it.
fn authenticatorData(gpa: Allocator, flags: u8, key: []const u8, after: []const u8) ![]u8 {
    var rp_id_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("example.com", &rp_id_hash, .{});
    const aaguid: [16]u8 = @splat(0xaa);
    return std.mem.concat(gpa, u8, &.{
        &rp_id_hash, &.{ flags, 0, 0, 0, 3 }, &aaguid, "\x00\x02id", key, after,
    });
}

test "fuzz: webauthn authenticator data" {
    const gpa = testing.allocator;
    // {1: 1, 3: -8, -1: 6, -2: x}
    const ed25519 = "\xa4\x01\x01\x03\x27\x20\x06\x21\x58\x20" ++ @as([32]u8, @splat(0x09));
    // {1: 2, 3: -7, -1: 1, -2: x, -3: y}, P-256's base point.
    const base = std.crypto.ecc.P256.basePoint.affineCoordinates();
    const es256 = try std.mem.concat(gpa, u8, &.{
        "\xa5\x01\x02\x03\x26\x20\x01\x21\x58\x20", &base.x.toBytes(.big),
        "\x22\x58\x20",                             &base.y.toBytes(.big),
    });
    defer gpa.free(es256);
    const plain = try authenticatorData(gpa, 0x45, ed25519, "");
    defer gpa.free(plain);
    const extended = try authenticatorData(gpa, 0xc5, es256, "\xa1\x6bcredProtect\x02");
    defer gpa.free(extended);
    const unannounced = try authenticatorData(gpa, 0x45, ed25519, "\xa0");
    defer gpa.free(unannounced);
    try fuzzWith(fuzzAuthenticatorData, &[_][]const u8{ plain, extended, es256, unannounced } ++
        authenticator_data_regressions);
}

/// Inputs that once broke the authenticator data or COSE key readers. A credential ID
/// length of 0xffee or more overflowed, but needs more than `max_input` bytes: its test is
/// in `webauthn.zig`.
const authenticator_data_regressions = [_][]const u8{
    // {1: 1, 3: -8, -1: 6, -2: x, -2: x'}: the last x was taken.
    "\xa5\x01\x01\x03\x27\x20\x06\x21\x58\x20" ++ @as([32]u8, @splat(0x09)) ++
        "\x21\x58\x20" ++ @as([32]u8, @splat(0x0a)),
};

fn expectJsonError(err: anyerror) !void {
    if (err == error.OutOfMemory) return err;
}

/// The JSON a relying party sends (request and creation options) and a client returns
/// (an assertion, its client data): each parser reads it or refuses it.
fn fuzzWebauthnJson(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = webauthn.RequestOptions.parseJson(arena, text) catch |err| try expectJsonError(err);
    _ = webauthn.CreationOptions.parseJson(arena, text) catch |err| try expectJsonError(err);
    _ = webauthn.Assertion.parseJson(arena, text) catch |err| try expectJsonError(err);
    webauthn.verifyClientData(arena, text, .{
        .challenge = "0123456789abcdef",
        .origin = "https://example.com",
        .rp_id = "example.com",
    }) catch |err| try expectJsonError(err);
}

test "fuzz: webauthn json" {
    const gpa = testing.allocator;
    var client: std.Io.Writer.Allocating = .init(gpa);
    defer client.deinit();
    const data: webauthn.ClientData = .{
        .challenge = "0123456789abcdef",
        .origin = "https://example.com",
        .cross_origin = true,
    };
    try data.writeJson(&client.writer);
    try fuzzWith(fuzzWebauthnJson, &[_][]const u8{
        client.written(),
        \\{"challenge":"AAAA","rpId":"example.com","timeout":60000,"allowCredentials":[
        \\{"type":"public-key","id":"AA","transports":["usb","smart-card"]}],
        \\"userVerification":"required"}
        ,
        \\{"rp":{"id":"example.com","name":"x"},"user":{"id":"AA","name":"n","displayName":"d"},
        \\"challenge":"AA","pubKeyCredParams":[{"type":"public-key","alg":-7}],
        \\"authenticatorSelection":{"residentKey":"required"}}
        ,
        \\{"id":"AQID","rawId":"AQID","type":"public-key","response":{"clientDataJSON":"e30",
        \\"authenticatorData":"AQ","signature":"AQ","userHandle":"AQ"}}
        ,
    });
}

// CTAP.

/// A key that answers with the input, 64 bytes a report, on the channel's ID unless a
/// report starts with 0xff (another channel's), then times out. What it is sent is lost.
const Replay = struct {
    reports: []const u8,
    cid: u32 = 0x0102_0304,

    fn device(replay: *Replay) ctap.Device {
        return .{ .context = replay, .vtable = &.{ .write = write, .read = read } };
    }

    fn write(_: *anyopaque, _: *const ctap.Report) ctap.Device.Error!void {}

    fn read(context: *anyopaque, report: *ctap.Report, _: u32) ctap.Device.Error!void {
        const replay: *Replay = @ptrCast(@alignCast(context));
        if (replay.reports.len == 0) return error.Timeout;
        const n = @min(replay.reports.len, ctap.report_len);
        report.* = @splat(0);
        @memcpy(report[0..n], replay.reports[0..n]);
        replay.reports = replay.reports[n..];
        if (report[0] != 0xff) std.mem.writeInt(u32, report[0..4], replay.cid, .big);
    }

    fn heard(_: *anyopaque, _: ctap.KeepaliveStatus) void {}
};

/// The first byte picks the command; the rest is what the key answers. Messages split
/// over reports are put back together within `max_payload`, and every response parser
/// reads its answer or refuses it.
fn fuzzCtap(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    var replay: Replay = .{ .reports = bytes[1..] };
    var channel: ctap.Channel = .{ .device = replay.device(), .cid = replay.cid, .io = testing.io };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const protocol: ctap.PinProtocol = if (bytes[0] & 0x80 == 0) .one else .two;
    switch ((bytes[0] & 0x7f) % 6) {
        0 => _ = ctap.getInfo(arena, &channel) catch |err| return expectJsonError(err),
        1 => _ = ctap.getAssertion(arena, &channel, .{
            .rp_id = "example.com",
            .client_data_hash = @splat(1),
            .allow_list = &.{"id"},
        }, .{ .context = &replay, .function = Replay.heard }) catch |err|
            return expectJsonError(err),
        2 => _ = ctap.getPinRetries(&channel, protocol) catch return,
        3 => _ = ctap.getPinToken(&channel, protocol, "1234") catch return,
        5 => {
            const made = ctap.makeCredential(arena, &channel, .{
                .rp_id = "example.com",
                .rp_name = "Example",
                .user = .{ .id = "u", .name = "ana", .display_name = "Ana" },
                .client_data_hash = @splat(1),
                .algorithms = &.{webauthn.cose_eddsa},
            }, null) catch |err| return expectJsonError(err);
            // The statement is one whole map, whatever it holds.
            var r: cbor.Reader = .{ .bytes = made.statement };
            try testing.expectEqual(.map, try r.peek());
            try r.skip();
            try testing.expect(r.atEnd());
            _ = webauthn.attestedCredential(made.authenticator_data) catch return;
        },
        else => {
            var out: [ctap.Channel.max_payload]u8 = undefined;
            const reply = channel.transact(.ping, "", &out, null) catch return;
            try testing.expect(reply.len <= out.len);
        },
    }
}

/// `payload` as the reports of a CTAPHID message of `command`, as a key sends them, after
/// the byte that picks the command.
fn frame(b: *wire.Builder, command: ctap.Command, payload: []const u8) !void {
    var report: ctap.Report = @splat(0);
    report[4] = 0x80 | @as(u8, @backingInt(command));
    std.mem.writeInt(u16, report[5..7], @intCast(payload.len), .big);
    const first = @min(payload.len, ctap.report_len - 7);
    @memcpy(report[7..][0..first], payload[0..first]);
    try b.raw(&report);
    var rest = payload[first..];
    var seq: u8 = 0;
    while (rest.len > 0) : (seq += 1) {
        report = @splat(0);
        report[4] = seq;
        const n = @min(rest.len, ctap.report_len - 5);
        @memcpy(report[5..][0..n], rest[0..n]);
        try b.raw(&report);
        rest = rest[n..];
    }
}

test "fuzz: ctap reports and responses" {
    const gpa = testing.allocator;
    var seeds: [6]wire.Builder = @splat(.init(gpa));
    defer for (&seeds) |*seed| seed.deinit();

    // getInfo: {1: ["FIDO_2_1"], 3: aaguid, 4: {"clientPin": true}, 6: [2, 1]}
    try seeds[0].byte(0);
    try frame(&seeds[0], .cbor, "\x00\xa4\x01\x81\x68FIDO_2_1\x03\x50" ++
        @as([16]u8, @splat(0xaa)) ++ "\x04\xa1\x69clientPin\xf5\x06\x82\x02\x01");

    // getAssertion, after a keepalive and another channel's report, over three reports:
    // {1: {"id": h'6964', "type": "public-key"}, 2: authData, 3: signature, 4: {"id": h'75'}}
    try seeds[1].byte(1);
    try frame(&seeds[1], .keepalive, "\x02");
    try seeds[1].raw(&@as(ctap.Report, @splat(0xff)));
    const authenticator_data = "\x58\x25" ++ @as([32]u8, @splat(0x01)) ++ "\x01\x00\x00\x00\x09";
    try frame(&seeds[1], .cbor, "\x00\xa4\x01\xa2\x62id\x42id\x64type\x6apublic-key\x02" ++
        authenticator_data ++ "\x03\x58\x40" ++ @as([64]u8, @splat(0x05)) ++ "\x04\xa1\x62id\x41u");

    // getPinRetries: {3: 8}
    try seeds[2].byte(2);
    try frame(&seeds[2], .cbor, "\x00\xa1\x03\x08");

    // getPinToken, protocol two: the key's agreement key (P-256's base point), then a token.
    const base = std.crypto.ecc.P256.basePoint.affineCoordinates();
    var agreement: wire.Builder = .init(gpa);
    defer agreement.deinit();
    try agreement.raw("\x00\xa1\x01\xa5\x01\x02\x03\x38\x18\x20\x01\x21\x58\x20");
    try agreement.raw(&base.x.toBytes(.big));
    try agreement.raw("\x22\x58\x20");
    try agreement.raw(&base.y.toBytes(.big));
    try seeds[3].byte(0x83);
    try frame(&seeds[3], .cbor, agreement.bytes());
    try frame(&seeds[3], .cbor, "\x00\xa1\x02\x58\x30" ++ @as([48]u8, @splat(0x07)));

    // A ping's reply.
    try seeds[4].byte(4);
    try frame(&seeds[4], .ping, "pong");

    // makeCredential: {1: "packed", 2: authData, 3: {"alg": -8, "sig": h'0505...'}}, the
    // credential "id" with a key of kty OKP.
    try seeds[5].byte(5);
    try frame(&seeds[5], .cbor, "\x00\xa3\x01\x66packed\x02\x58\x3c" ++
        @as([32]u8, @splat(0x01)) ++ "\x41\x00\x00\x00\x09" ++ @as([16]u8, @splat(0xaa)) ++
        "\x00\x02id\xa1\x01\x01\x03\xa2\x63alg\x27\x63sig\x48" ++ @as([8]u8, @splat(0x05)));

    var docs: [seeds.len][]const u8 = undefined;
    for (&docs, &seeds) |*doc, *seed| doc.* = seed.bytes();
    try fuzzWith(fuzzCtap, &docs ++ ctap_regressions);
}

/// Inputs that once broke the CTAPHID or CTAP2 readers. A reply over 7609 bytes into a
/// larger buffer overflowed the sequence number, but needs more than `max_input` bytes:
/// its test is in `ctap.zig`.
const ctap_regressions = [_][]const u8{
    // getAssertion with the credential {1: "id", h'bb': 0}: h'bb' was taken for its ID.
    "\x01\x00\x00\x00\x00\x90\x00\x0d\x00\xa1\x01\xa2\x01\x62id\x41\xbb\x00\x00\x00",
};

/// A certificate either does not parse or parses into fields that lie inside the blob.
fn fuzzCertificate(_: void, smith: *testing.Smith) anyerror!void {
    const blob = try take(smith);
    defer testing.allocator.free(blob);
    const cert = certificate.parse(blob) catch return;
    try testing.expect(cert.signed.len <= blob.len);
    try testing.expect(cert.key().blob.len <= blob.len);
    var principals = cert.principals();
    while (principals.next() catch null) |_| {}
}

test "fuzz: OpenSSH certificates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const seed = try certificate.buildForTest(a, hostKey(), .fromSeed(@splat(4)), .{
        .critical = &.{.{ "force-command", "true" }},
    });
    const rsa = (try certificate.parseLine(a, certificate.test_certificates[2])).?;
    const ecdsa = (try certificate.parseLine(a, certificate.test_certificates[1])).?;
    const mldsa = (try certificate.parseLine(a, certificate.test_certificates[3])).?;
    try fuzzWith(fuzzCertificate, &.{ seed, rsa, ecdsa, mldsa });
}

/// The old file every patch below is applied to.
const delta_old = "an executable of an earlier version, with code that the next keeps";

/// A patch either is refused or makes a file of the length and hash its header says.
fn fuzzDelta(_: void, smith: *testing.Smith) anyerror!void {
    const patch = try take(smith);
    defer testing.allocator.free(patch);
    const made = delta.apply(testing.allocator, delta_old, patch, 1 << 16) catch |err|
        switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
    defer testing.allocator.free(made);
    const header = try delta.Header.parse(patch);
    try testing.expectEqual(header.new_len, made.len);
}

test "fuzz: update patches" {
    const gpa = testing.allocator;
    const new = "an executable of a later version, with code that the next keeps, and more";
    const patch = try delta.diff(gpa, delta_old, new);
    defer gpa.free(patch);
    const empty = try delta.diff(gpa, delta_old, "");
    defer gpa.free(empty);
    try fuzzWith(fuzzDelta, &.{ patch, empty });
}

// Ignore files.

/// A path (up to the first line break) and an ignore file: any bytes parse, matching reads
/// nothing outside of either and takes a bounded number of steps, and a path with each
/// byte escaped is a pattern that matches that path only.
fn fuzzGitignore(_: void, smith: *testing.Smith) anyerror!void {
    const gpa = testing.allocator;
    const bytes = try take(smith);
    defer gpa.free(bytes);
    const line_end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    const path = bytes[0..@min(line_end, 256)];
    var rules: gitignore.Rules = try .parse(gpa, bytes[@min(line_end + 1, bytes.len)..]);
    defer rules.deinit(gpa);
    for (rules.patterns) |*pattern| {
        for ([_]gitignore.Options{
            .{},
            .{ .slashes = false },
            .{ .ignore_case = true },
        }) |options| {
            var steps: usize = 0;
            _ = gitignore.wildmatchCounting(pattern.glob, path, options, &steps);
            const most = (pattern.glob.len + 1) * (path.len + 1) * (path.len + 1);
            try testing.expect(steps <= most);
        }
    }
    for ([_]gitignore.Kind{ .file, .directory }) |kind| {
        const itself = rules.verdict(path, kind, .{});
        if (itself == .ignored) try testing.expect(rules.ignores(path, kind, .{}));
    }
    const escaped = try gpa.alloc(u8, path.len * 2);
    defer gpa.free(escaped);
    for (path, 0..) |c, i| escaped[2 * i ..][0..2].* = .{ '\\', c };
    try testing.expect(gitignore.wildmatch(escaped, path, .{}));
    if (path.len > 0) try testing.expect(!gitignore.wildmatch(escaped, path[1..], .{}));
}

const gitignore_seeds = [_][]const u8{
    "src/a.log\n*.log\n!keep.log\n/out/\n",
    "a/b/c/d\n**/b/**\na/**/d\n**/*c/*\n***\n",
    "Foo-9]\r\n\xef\xbb\xbf[A-F]?[[:alpha:]o]*[]0-9]\\]\r\n#c\n\\#d\\ \n[!a",
    "aaaaaaaaaaaaaaaaaaaaaaaa/aaaaaaaaaaaaaaaa\n*a*a*a*a*a*a*a*b\n**/*a/**/*a*b\n",
};

test "fuzz: .gitignore patterns" {
    try fuzzWith(fuzzGitignore, &gitignore_seeds);
}

// Proxies.

/// A proxy's URL, up to the first line break; `NO_PROXY`, up to the next; then its answer to
/// `CONNECT`. What a URL gives makes one well-formed header line, an exempt host stays exempt
/// with more exceptions, and an answer read in parts says what it says whole.
fn fuzzProxy(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const url = lines.first();
    const list = lines.next() orelse "";
    const answer = lines.rest();
    if (Proxy.parseServer(arena, url)) |server| {
        try testing.expect(server.host.len > 0);
        try testing.expectEqual(null, std.mem.indexOfAny(u8, server.host, "\r\n /@"));
        const line = server.authorization;
        try testing.expectEqual(@intFromBool(line.len > 0), std.mem.count(u8, line, "\n"));
        const more = try std.mem.concat(arena, u8, &.{ list, ",", server.host });
        try testing.expect(Proxy.isExempt(more, server.host, server.port));
    } else |err| if (err == error.OutOfMemory) return err;
    if (Proxy.isExempt(list, "a.b.example.com", 443)) {
        const more = try std.mem.concat(arena, u8, &.{ "x,", list });
        try testing.expect(Proxy.isExempt(more, "a.b.example.com", 443));
    }
    _ = Proxy.isExempt(list, "10.1.2.3", 80);
    const whole = Proxy.parseReply(answer) catch null;
    if (whole != null) for (0..answer.len) |n| {
        const part = try Proxy.parseReply(answer[0..n]) orelse continue;
        try testing.expectEqual(whole.?, part);
    };
}

test "fuzz: proxies" {
    try fuzzWith(fuzzProxy, &.{
        "http://me:p%40ss@proxy.corp:3128/\n.corp,10.0.0.0/8,[fd00::1]:80,*.x.test:8080\n" ++
            "HTTP/1.1 200 OK\r\nA: b\r\n\r\n",
        "[::1]:8080\n* 1.2.3.4/33\nHTTP/1.0 407 Who\r\n\r\n<html>",
        "socks5://x\nexample.com:443\nHTTP/1.1 100\r\n\r\n",
        "1.2.3.43.\n1.2.3.4\n", // a dot after an address
    });
}

// Cache entries.

/// An entry's file, which another process may have damaged: any bytes read as nothing or as
/// a value within them, and no other key reads it.
fn fuzzCache(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    const found = Cache.decode(bytes, "key") orelse return;
    try testing.expect(found.value.len < bytes.len);
    try testing.expectEqual(null, Cache.decode(bytes, "yek"));
}

test "fuzz: cache entries" {
    var whole: [64]u8 = undefined;
    const written: std.Io.Timestamp = .fromNanoseconds(1_700_000_000_000_000_000);
    const entry = Cache.encode(&whole, "key", "a value", written);
    try testing.expectEqualStrings("a value", Cache.decode(entry, "key").?.value);
    try fuzzWith(fuzzCache, &.{ entry, "trmcach1" });
}

// OTLP.

/// `OTEL_EXPORTER_OTLP_HEADERS`: what is read can be written into a request as it is.
fn fuzzOtlpHeaders(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const headers = otlp.parseHeaders(arena.allocator(), text) catch |err| switch (err) {
        error.InvalidHeaders => return,
        error.OutOfMemory => return err,
    };
    for (headers) |header| {
        try testing.expect(header.name.len > 0);
        try testing.expect(std.mem.indexOfAny(u8, header.name, ": \r\n") == null);
        try testing.expect(std.mem.indexOfAny(u8, header.value, "\r\n") == null);
    }
}

test "fuzz: OTLP headers" {
    try fuzzWith(fuzzOtlpHeaders, &.{ "authorization=Basic%20YTpi, x-tenant = 7", "a=%0d%0ab" });
}

/// `OTEL_RESOURCE_ATTRIBUTES`: each key once, and `service.name` not among them.
fn fuzzOtlpResource(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var app: []const u8 = "app";
    const read = otlp.parseResource(arena.allocator(), text, &app);
    const fields = read catch |err| switch (err) {
        error.InvalidResource => return testing.expectEqualStrings("app", app),
        error.OutOfMemory => return err,
    };
    try testing.expect(app.len > 0);
    for (fields, 0..) |field, i| {
        try testing.expect(!std.mem.eql(u8, field.key, "service.name"));
        for (fields[0..i]) |other| try testing.expect(!std.mem.eql(u8, field.key, other.key));
    }
}

test "fuzz: OTLP resource attributes" {
    try fuzzWith(fuzzOtlpResource, &.{ "a=1,service.name=x%20y, b%3D=2,a=3", "service.name=" });
}

/// Whatever is written to a `LogSink`, in whatever pieces, each record kept is an object of
/// valid JSON.
fn fuzzOtlpLog(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    var exporter: otlp.Exporter = .init(testing.allocator, .{
        .signal = .logs,
        .url = "",
        .service = "app",
    });
    defer exporter.deinit();
    var sink: otlp.LogSink = .init(&exporter, testing.io, null);
    defer sink.deinit();
    const cut = if (text.len > 0) text[0] % text.len else 0;
    try sink.interface.writeAll(text[0..cut]);
    try sink.interface.writeAll(text[cut..]);
    try sink.interface.writeByte('\n');
    const records = exporter.records.written();
    if (records.len == 0) return;
    var it = std.mem.splitSequence(u8, records, otlp.Exporter.separator);
    while (it.next()) |record| {
        try testing.expect(record[0] == '{');
        try testing.expect(try std.json.validate(testing.allocator, record));
    }
}

test "fuzz: OTLP log lines" {
    try fuzzWith(fuzzOtlpLog, &.{
        \\{"time":"x","level":"info","msg":"hi","a":[1,{"b":null}],"c":-1.5e9,"d":true}
        \\{"level":7,"msg":{},"a":99999999999999999999,"a":"\ud800"}
        \\plain
    });
}

// OpenSSH's client configuration.

/// Any text resolves or fails; what resolves has what a connection needs, and the same text
/// under a `Host` line that takes the host says the same.
fn fuzzConfig(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const query: config.Query = .{ .path = "c", .host = "db", .home = "/h", .local_user = "ann" };
    const host = config.resolveText(arena, text, query) catch |err| switch (err) {
        error.InvalidConfig, error.Unsupported, error.UnsafeName => return,
        else => return err,
    };
    try testing.expect(host.port != 0 and host.user.len > 0);
    for (host.jumps) |jump| try testing.expect(jump.host.len > 0 and jump.host[0] != '-');
    const under = try std.mem.concat(arena, u8, &.{ "Host other d?\n", text });
    const same = try config.resolveText(arena, under, query);
    try testing.expectEqualStrings(host.hostname, same.hostname);
    try testing.expectEqualDeep(host.jumps, same.jumps);
    try testing.expectEqualDeep(host.identity_files, same.identity_files);
    try testing.expectEqualDeep(host.proxy_command, same.proxy_command);
    // A name that could run something is never put into a command.
    var hostile = query;
    hostile.host = "d;$(x)";
    hostile.user = "u;$(x)";
    const other = config.resolveText(arena, text, hostile) catch return;
    if (other.proxy_command) |command| if (std.mem.indexOf(u8, text, ";$(x)") == null)
        try testing.expect(std.mem.indexOf(u8, command, ";$(x)") == null);
}

test "fuzz: ssh_config" {
    try fuzzWith(fuzzConfig, &([_][]const u8{
        "Host d* !dx\n HostName %h.x\n User=u # c\n Port 22\nHost *\n ProxyJump a@b:1,[::1]:2\n",
        "Match host \"d*,!e\" !user root\n IdentityFile \"~/k %p\"\n IdentitiesOnly yes\n",
        "Match all\nUserKnownHostsFile /a ~/b\nStrictHostKeyChecking ask\nInclude x\nFoo bar\n",
        "ProxyCommand none\nMatch canonical exec=a\nMatch exec 'b c'\nCanonicalizeHostname no\n",
        "Host d*\nProxyCommand nc -X \"${X}\" %h %p %r%% # %n\nUser u\nHostName %h.x\n",
    } ++ config_regressions));
}

/// Inputs that once broke the configuration parser.
const config_regressions = [_][]const u8{};

// SFTP servers.

/// Answers each request with what the input holds next: a kind and a length, then that many
/// bytes after the request's own id.
const SftpAnswers = struct {
    rest: []const u8,
    ids: std.ArrayList([4]u8) = .empty,
    packet: wire.Builder = .init(testing.allocator),

    fn write(context: *anyopaque, bytes: []const u8) transport.Error!void {
        const a: *SftpAnswers = @ptrCast(@alignCast(context));
        try a.ids.append(testing.allocator, bytes[5..9].*);
    }

    fn read(context: *anyopaque) transport.Error![]const u8 {
        const a: *SftpAnswers = @ptrCast(@alignCast(context));
        if (a.rest.len < 2 or a.ids.items.len == 0) return "";
        const id = a.ids.swapRemove(a.rest[0] % a.ids.items.len);
        const len: usize = @min(a.rest[1], a.rest.len - 2);
        a.packet.list.clearRetainingCapacity();
        try a.packet.int(@intCast(5 + len));
        try a.packet.byte(switch (a.rest[0] >> 5) {
            0 => sftp.fxp.status,
            1 => sftp.fxp.handle,
            2 => sftp.fxp.data,
            3 => sftp.fxp.name,
            4 => sftp.fxp.attrs,
            5 => sftp.fxp.version,
            else => a.rest[0],
        });
        try a.packet.raw(&id);
        try a.packet.raw(a.rest[2..][0..len]);
        a.rest = a.rest[2 + len ..];
        return a.packet.bytes();
    }

    fn close(_: *anyopaque) void {}
};

/// Whatever a server answers, a call ends, names listed are names, and what is read fits.
fn fuzzSftpClient(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var answers: SftpAnswers = .{ .rest = bytes };
    defer answers.ids.deinit(testing.allocator);
    defer answers.packet.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var s = SftpClient.init(testing.allocator, testing.io, .{
        .context = &answers,
        .read = SftpAnswers.read,
        .write = SftpAnswers.write,
        .close = SftpAnswers.close,
    }) catch |err| return if (err == error.OutOfMemory) err;
    defer s.close();
    while (!s.broken) {
        for (s.list(arena_state.allocator(), "d") catch &.{}) |entry| {
            try testing.expect(entry.name.len > 0);
            try testing.expectEqual(null, std.mem.indexOfAny(u8, entry.name, "/\x00"));
        }
        _ = s.stat("f") catch {};
        var file = s.open("f", .{ .write = true }) catch continue;
        defer file.close();
        const buffer = try testing.allocator.alloc(u8, 100_000);
        defer testing.allocator.free(buffer);
        const n = file.read(buffer) catch 0;
        try testing.expect(n <= buffer.len);
        file.write(buffer) catch {};
        s.rename("a", "b") catch {};
    }
}

test "fuzz: SFTP answers" {
    const start = "\xa0\x00"; // the version
    try fuzzWith(fuzzSftpClient, &.{
        start ++ "\x20\x05\x00\x00\x00\x01h" ++ "\x60\x11\x00\x00\x00\x01\x00\x00\x00\x01a" ++
            "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x04\x00\x00\x00\x01",
        start ++ "\x00\x04\x00\x00\x00\x02" ++ "\x80\x0c\x00\x00\x00\x01" ++
            "\x00\x00\x00\x00\x00\x00\x00\x00" ++
            "\x20\x05\x00\x00\x00\x01h" ++ "\x40\x06\x00\x00\x00\x02hi",
    });
}

/// Where a server and a provider say to log in: what is taken of it is shown to the user, and
/// leads to no private address.
fn fuzzMcpLogin(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const url = "https://a.example/v1/mcp";
    const end = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
    const headers = [_]std.http.Header{.{ .name = "www-authenticate", .value = bytes[0..end] }};
    for ([_][]const u8{ "resource_metadata", "scope", "error" }) |name|
        _ = McpResponse.findChallenge(&headers, "Bearer", name);
    const text = bytes[@min(end + 1, bytes.len)..];
    const resource = mcp_login.parseResource(arena, text, url, "https://b.example") catch |err|
        if (err == error.OutOfMemory) return err else null;
    if (resource) |r| {
        try testing.expect(std.mem.startsWith(u8, r.resource.?, "https://"));
        for (r.scopes) |scope| for (scope) |c| try testing.expect(std.ascii.isGraphical(c));
    }
    const issuer = "https://b.example";
    const provider = mcp_login.parseProvider(arena, text, issuer, false) catch |err|
        if (err == error.OutOfMemory) return err else null;
    const p = provider orelse return;
    try testing.expect(std.mem.startsWith(u8, p.issuer, issuer));
    for ([_]?[]const u8{
        p.authorize_url, p.token_url, p.device_url, p.revoke_url, p.register_url,
    }) |endpoint| if (endpoint) |u| {
        try testing.expect(std.ascii.startsWithIgnoreCase(u, "https://"));
        for (u) |c| try testing.expect(std.ascii.isGraphical(c));
        for ([_][]const u8{ "//127.0.0.1/", "//localhost/", "//[::1]" }) |near|
            try testing.expect(std.ascii.findIgnoreCase(u, near) != 6);
    };
    if (mcp_login.parseRegistration(arena, text, p)) |me|
        try testing.expect(me.id.len > 0)
    else |err| if (err == error.OutOfMemory) return err;
}

test "fuzz: where an MCP server and its provider say to log in" {
    try fuzzWith(fuzzMcpLogin, &.{
        "Basic realm=\"a, Bearer b=c\", Bearer error=\"insufficient_scope\", scope=\"a b\"\n" ++
            "{\"resource\":\"https://a.example/v1\",\"scopes_supported\":[\"a\",\"\\u001b\"]," ++
            "\"authorization_servers\":[\"https://c.example\",\"https://b.example\"]}",
        "\n{\"issuer\":\"https://b.example/\",\"client_id\":\"a\",\"client_secret\":\"b\"," ++
            "\"token_endpoint\":\"https://10.1/\",\"authorization_endpoint\":\"https://b/a\"," ++
            "\"code_challenge_methods_supported\":[\"S256\"]," ++
            "\"token_endpoint_auth_method\":\"client_secret_post\"}",
        "\n{\"issuer\":\"https://b.example\",\"registration_endpoint\":\"https://[::1]/\"}",
    });
}

// Logins.

/// Whatever the browser brings back: only with the state asked for is it an answer, and a
/// code of it can be shown and sent on.
fn fuzzReturn(_: void, smith: *testing.Smith) anyerror!void {
    const query = try take(smith);
    defer testing.allocator.free(query);
    const target = try std.mem.concat(testing.allocator, u8, &.{ "/callback?", query });
    defer testing.allocator.free(target);
    const buffer = try testing.allocator.alloc(u8, target.len);
    defer testing.allocator.free(buffer);
    for ([_]?[]const u8{ null, "https://a" }) |issuer| {
        const back = login.parseReturn(buffer, target, "s", issuer, false) orelse continue;
        try testing.expect(std.mem.indexOf(u8, query, "state=") != null);
        if (issuer != null and back == .code)
            try testing.expect(std.mem.indexOf(u8, query, "iss=") != null);
        if (back == .code) for (back.code) |c| try testing.expect(std.ascii.isPrint(c));
    }
}

test "fuzz: a login's return" {
    try fuzzWith(fuzzReturn, &.{
        "code=a%20b+c&state=s&iss=https%3A%2F%2Fa",
        "state=s&error=access_denied&error_description=x",
        "code=1&code=2&state=%73",
    });
}

// -- Schedules -------------------------------------------------------------------------

const schedule_seeds = [_][]const u8{
    "every 15m", "Every 12h", "03:00", "mon,wed 09:30", "sat-tue,thu 23:59", "every 300m",
};

fn fuzzSchedule(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    const schedule = service.Schedule.parse(text) catch return;
    var buffer: [64]u8 = undefined;
    const written = try std.fmt.bufPrint(&buffer, "{f}", .{schedule});
    try testing.expectEqual(schedule, try service.Schedule.parse(written));
    var out: std.Io.Writer.Discarding = .init(&.{});
    try schedule.writeOnCalendar(&out.writer);
    try schedule.writeCalendarIntervals(&out.writer);
    try schedule.writeTriggers(1798757400, &out.writer);
}

const runs_seeds = [_][]const u8{
    "NextElapseUSecRealtime=Sun 2026-12-27 03:00:00 UTC\nLastTriggerUSec=\nActiveState=active\n" ++
        "\nExecMainStartTimestamp=Sat 2026-12-26 03:00:01 UTC\nExecMainStatus=1\n",
    "\tstate = running\n\tlast exit code = 78: EX_CONFIG\n",
    "state=3\r\nnext=\r\nlast=2026-12-20 17:35:08\r\nexit=0\r\n",
};

fn fuzzRuns(_: void, smith: *testing.Smith) anyerror!void {
    const text = try take(smith);
    defer testing.allocator.free(text);
    for ([_]service.Os{ .linux, .macos, .windows }) |os| {
        _ = service.parseRuns(os, .{
            .term = .{ .exited = 0 },
            .stdout = @constCast(text),
            .stderr = &.{},
        });
    }
}

test "fuzz: schedules' runs" {
    try fuzzWith(fuzzRuns, &runs_seeds);
}

test "fuzz: schedules" {
    try fuzzWith(fuzzSchedule, &schedule_seeds);
}

// Packages.

/// A line each for a dependency, a unit's name, and a package's hash, then an executable: a
/// package either refuses them or keeps its control file's ten fields, and a bill of
/// materials stays JSON.
fn fuzzPackage(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try take(smith);
    defer testing.allocator.free(input);
    var lines = std.mem.splitScalar(u8, input, '\n');
    const dependency = lines.first();
    const unit = lines.next() orelse "";
    const hash = lines.next() orelse "";
    const executable = lines.rest();

    const build: packages.Build = .{
        .arch = packages.archOf(executable) orelse .x86_64,
        .depends = &.{dependency},
        .files = &.{
            .{ .kind = .executable, .data = executable },
            .{ .kind = .unit, .name = unit, .data = "" },
        },
    };
    const package: @import("distribution/manifests.zig").Package = .{
        .name = "app",
        .version = "1.0.0",
        .description = "d",
        .homepage = "h",
        .license = "l",
        .maintainer = "m",
    };
    if (packages.deb(arena, package, build)) |deb| {
        // The control archive follows two member headers and "2.0\n".
        var compressed: std.Io.Reader = .fixed(deb[8 + 60 + 4 + 60 ..]);
        const window = try arena.alloc(u8, std.compress.flate.max_window_len);
        var gzip: std.compress.flate.Decompress = .init(&compressed, .gzip, window);
        const tar = try gzip.reader.allocRemaining(arena, .unlimited);
        const control = std.mem.sliceTo(tar[1024..], 0); // After the entry for "./".
        try testing.expectEqual(10, std.mem.countScalar(u8, control, '\n'));
    } else |err| if (err == error.OutOfMemory) return err;
    if (packages.rpm(arena, package, build)) |rpm| {
        try testing.expect(std.mem.startsWith(u8, rpm, "\xed\xab\xee\xdb"));
    } else |err| if (err == error.OutOfMemory) return err;

    var out: std.Io.Writer.Allocating = .init(arena);
    const dependencies = [_]sbom.Dependency{.{ .name = unit, .url = dependency, .hash = hash }};
    if (sbom.write(&out.writer, .{ .name = "a", .version = "1", .dependencies = &dependencies })) {
        try testing.expect(try std.json.validate(arena, out.written()));
    } else |err| try testing.expectEqual(error.InvalidText, err);
}

test "fuzz: what goes into a package and a bill of materials" {
    try fuzzWith(fuzzPackage, &.{
        "libc6 >= 2.36\napp.service\nzap-1.2.3-" ++
            "AAAAAG_-bcdefghijklmnopqrstuvwxyz0123456789-\n\x7fELF\x02\x01" ++
            "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00",
        "git\napp@.timer\n1220ab\n",
        "a, b\n../x.service\nN-V-__8AAA\n",
    });
}

// Web APIs.

/// However a stream is cut into pieces, its events are the same, valid UTF-8, and no longer
/// than allowed.
fn fuzzEvents(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    const size = 1 + bytes[0] % 16;
    const stream = bytes[1..];
    const whole = try eventsOf(stream, stream.len + 1);
    defer testing.allocator.free(whole);
    const cut = try eventsOf(stream, size);
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings(whole, cut);
}

fn eventsOf(stream: []const u8, size: usize) ![]const u8 {
    const max_size = 64;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var parser: sse.Parser = .init(testing.allocator, .{ .max_size = max_size });
    defer parser.deinit();
    var pieces = std.mem.window(u8, stream, size, size);
    while (pieces.next()) |piece| {
        var rest = piece;
        while (parser.next(&rest) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.TooLarge => {
                try out.appendSlice(testing.allocator, "too large");
                return out.toOwnedSlice(testing.allocator);
            },
        }) |event| {
            for ([_][]const u8{ event.name, event.data, event.id }) |text| {
                try testing.expect(std.unicode.utf8ValidateSlice(text));
                try testing.expect(text.len <= max_size);
            }
            try testing.expect(event.name.len > 0);
            try out.print(testing.allocator, "{s}\x00{s}\x00{s}\x00", .{
                event.name, event.data, event.id,
            });
        }
        try testing.expectEqual(0, rest.len);
    }
    if (parser.retry) |retry| try out.print(testing.allocator, "{f}", .{retry});
    return out.toOwnedSlice(testing.allocator);
}

test "fuzz: server-sent events" {
    try fuzzWith(fuzzEvents, &.{
        "\x00\xef\xbb\xbfdata: a\r\ndata\r\revent:b\nid: 1\ndata: \n\n",
        "\x00id: \x87\nevent: \xff\ndata: 1\n\n",
        "\x02retry: 10\n: c\nid: a\x00b\ndata:\xff\xc3\n\nid\ndata: 2\n\ndata: cut",
        "\x03data: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123\n\n",
    });
}

/// Whatever an answer says: its links are in the header, the time to wait is not negative,
/// and what is shown of an error is one line without the secret.
fn fuzzAnswer(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (Answer.findLink(bytes, "next")) |target| try testing.expect(target.len + 2 <= bytes.len);
    for ([_][]const u8{
        "link", "retry-after", "ratelimit", "x-ratelimit-reset", "ratelimit-remaining",
    }) |name| {
        const answer: Answer = .{
            .status = .too_many_requests,
            .url = "https://api.test/a/b?c",
            .headers = &.{
                .{ .name = name, .value = bytes },
                .{ .name = "x-ratelimit-remaining", .value = "0" },
            },
            .body = bytes,
        };
        if (answer.link(arena, "next") catch null) |next|
            try testing.expect(std.mem.startsWith(u8, next, "http"));
        const failure: Answer.Failure = try .of(arena, .GET, answer, &.{"s3cret"}, .zero);
        if (failure.retry_after) |wait| try testing.expect(wait.nanoseconds >= 0);
        const shown = try std.fmt.allocPrint(arena, "{f}", .{failure});
        try testing.expect(std.unicode.utf8ValidateSlice(shown));
        for (shown) |c| try testing.expect(!std.ascii.isControl(c));
        try testing.expectEqual(null, std.mem.indexOf(u8, shown, "s3cret"));
    }
}

test "fuzz: what an answer says of links, limits, and errors" {
    try fuzzWith(fuzzAnswer, &.{
        "<https://a.test/?p=2>; rel=\"next last\"; title=\"a, <b>\", </c>; rel=prev",
        "</a>; anchor=\"#x\"; rel=next, <?p=3> ;REL = next",
        "\"default\";r=0;t=30, \"day\";a=9;w=60",
        "99999999999999999999",
        "Wed, 21 Oct 2026 07:28:00 GMT",
        "{\"title\":\"a\",\"detail\":\"s3cret\\n\\u001b[1m\",\"type\":\"t\"}",
        "{\"errors\":[{\"message\":\"a\"},\"b\",{\"c\":[1]}],\"code\":5}",
        "{\"error\":{\"message\":\"a\",\"code\":\"b\",\"status\":\"c\"}}",
        "{\"error\":\"invalid\",\"error_description\":\"\"}",
    });
}

const mcp_head = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer s3cret\r\n" ++
    "Content-Type: application/json\r\nAccept: */*\r\n";

/// A request is refused with an answer that does not show the token, or let through without
/// one, and then it had the token. The first byte says whether the head is all the fuzzer's.
fn fuzzMcpRequest(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start = if (bytes[0] & 1 == 0) "" else mcp_head;
    const request = try std.mem.concat(arena, u8, &.{ start, bytes[1..] });
    var out: std.Io.Writer.Allocating = .init(arena);
    const options: McpServer.Options = .{ .auth = .{ .token = "s3cret" }, .max_body = 512 };
    const passed = McpServer.receiveFrom(arena, testing.io, &options, request, &out.writer) catch
        return;
    const text = out.written();
    const continued = "HTTP/1.1 100 Continue\r\n\r\n";
    if (passed) {
        try testing.expect(std.mem.indexOf(u8, request, "s3cret") != null);
        try testing.expect(text.len == 0 or std.mem.eql(u8, text, continued));
    } else {
        const answer = if (std.mem.startsWith(u8, text, continued)) text[continued.len..] else text;
        try testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 4"));
        try testing.expectEqual(null, std.mem.indexOf(u8, text, "s3cret"));
    }
}

test "fuzz: requests to an MCP server" {
    try fuzzWith(fuzzMcpRequest, &.{
        "\x00" ++ mcp_head ++ "Content-Length: 2\r\n\r\n{}",
        "\x00GET / HTTP/1.0\r\n\r\n",
        "\x01Content-Length: 30\r\n\r\n{\"id\":1,\"method\":\"initialize\"}",
        "\x01Transfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n2\r\n[]\r\n0\r\n\r\n",
        "\x01MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\n" ++
            "Mcp-Name: =?base64?w6Q=?=\r\nContent-Length: 172\r\n\r\n{\"id\":\"a\",\"method\":" ++
            "\"tools/call\",\"params\":{\"name\":\"\u{e4}\",\"_meta\":{" ++
            "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
            "\"io.modelcontextprotocol/clientCapabilities\":{}}}}  ",
        "\x01Origin: null\r\nMcp-Session-Id: x\r\nMcp-Session-Id: x\r\n\r\n",
    });
}

fn fuzzMcpAnswer(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try McpClient.receiveFrom(testing.allocator, bytes, &out.writer);
    // Nothing that a terminal would obey.
    var before: u8 = 0;
    for (out.written()) |b| {
        try testing.expect((b >= ' ' or b == '\n' or b == '\t') and b != 0x7f);
        try testing.expect(before != 0xc2 or b >= 0xa0);
        before = b;
    }
}

test "fuzz: what an MCP server says to a client" {
    try fuzzWith(fuzzMcpAnswer, &.{
        "npm warn\n[]\n{\"id\":1}\n{\"id\":\"1\",\"result\":{}}\n{\"id\":2,\"error\":{}}",
        "{\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":1}\"}," ++
            "{\"type\":\"resource\",\"resource\":{\"uri\":\"a\\u009b\"}},7]}}",
        "{\"id\":2,\"result\":{\"isError\":true,\"structuredContent\":{\"a\":1e99,\"b\":\"\"}}}",
        "{\"id\":1,\"result\":{\"inputSchema\":{\"properties\":{\"a\":{\"properties\":{\"b\":" ++
            "{\"type\":\"integer\",\"x-mcp-header\":\"Ab\"}}}}}}}",
        "{\"method\":\"notifications/progress\",\"params\":{\"progressToken\":1," ++
            "\"progress\":0.5,\"total\":2,\"message\":\"\\u001b[2J\"}}",
        "{\"id\":\"\\u0000\",\"method\":\"ping\"}\n{\"id\":3,\"method\":\"roots/list\"}",
    });
}

/// Two blocks of headers on one connection: what is read is within the limits, and what is
/// written of it reads back the same.
fn fuzzHpack(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    if (bytes.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cut = @min(bytes.len - 1, bytes[0]);
    var decoder: http2.hpack.Decoder = .{};
    for ([_][]const u8{ bytes[1..][0..cut], bytes[1..][cut..] }) |block| {
        const fields = decoder.decode(arena, block, 2000) catch |err| switch (err) {
            error.InvalidHpack => return,
            else => |e| return e,
        };
        var size: usize = 0;
        var again: std.Io.Writer.Allocating = .init(arena);
        for (fields.list) |h| {
            size += h.name.len + h.value.len + http2.hpack.overhead;
            try http2.hpack.encode(&again.writer, h, h.value.len % 2 == 0);
        }
        try testing.expect(size <= 2000);
        var fresh: http2.hpack.Decoder = .{};
        const back = try fresh.decode(arena, again.written(), 2000);
        try testing.expectEqualDeep(fields.list, back.list);
    }
}

test "fuzz: HTTP/2's compressed headers" {
    try fuzzWith(fuzzHpack, &.{
        "\x14\x82\x86\x84\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff" ++
            "\x82\x86\x84\xbe\x58\x86\xa8\xeb\x10\x64\x9c\xbf",
        "\x03\x20\x3f\xe1\x1f\x40\x01a\x01b\xbe\x7e\x01c\xbf",
        "\x00\x10\x01a\x00\x0f\x04\x81\xff\x88\xc0",
    });
}

/// Whatever frames come, in answer to three requests of which one is closed amid them: what is
/// kept and queued is within the limits, and the windows are too.
fn fuzzHttp2(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    const options: http2.Session.Options = .{ .window = 1000, .max_headers = 500 };
    var s: http2.Session = try .init(testing.allocator, options);
    defer s.deinit();
    defer while (s.streams.count() > 0) s.close(s.streams.values()[0]);
    for (0..3) |_| _ = try s.open(&.{.{ .name = ":method", .value = "POST" }});
    var rest: []const u8 = bytes;
    var frames: i96 = 0;
    while (rest.len >= http2.Session.head_len) : (frames += 1) {
        const head: http2.Session.Head = .parse(rest[0..http2.Session.head_len]);
        rest = rest[http2.Session.head_len..];
        s.check(head) catch break;
        // One that is cut off is not received.
        if (head.len > rest.len) break;
        s.receive(head, rest[0..head.len], .zero) catch |err| {
            if (err != error.Broken) return err;
            try testing.expect(s.failure != null);
            break;
        };
        rest = rest[head.len..];
        try testing.expect(s.block.items.len <= options.max_headers);
        try testing.expect(s.receive_window >= 1 << 23);
        try testing.expect(s.send_window < 1 << 31);
        for (s.streams.values()) |stream| {
            try testing.expect(stream.unread().len <= options.window);
            try testing.expect(stream.receive_window >= 0);
            try testing.expect(stream.reset != null or stream.send_window < 1 << 31);
            if (stream.ended) try testing.expect(stream.head != null);
            const some = stream.unread().len / 2 + stream.unread().len % 2;
            if (some > 0) try s.read(stream, some);
            _ = try s.send(stream, "0123456789", head.len % 7 == 0);
        }
        if (head.len == 3 and s.streams.count() == 3) s.close(s.streams.values()[1]);
    }
}

const http2_start = "\x00\x00\x00\x04\x00\x00\x00\x00\x00";

test "fuzz: HTTP/2's frames" {
    try fuzzWith(fuzzHttp2, &.{
        http2_start ++ "\x00\x00\x06\x01\x04\x00\x00\x00\x01\x88\x00\x01a\x01b" ++
            "\x00\x00\x05\x00\x09\x00\x00\x00\x01\x01abc\x00",
        http2_start ++ "\x00\x00\x03\x01\x00\x00\x00\x00\x03\x88\x00\x01" ++
            "\x00\x00\x03\x09\x04\x00\x00\x00\x03a\x01b" ++
            "\x00\x00\x04\x08\x00\x00\x00\x00\x03\x00\x00\x01\x00",
        "\x00\x00\x0c\x04\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x01" ++
            "\x00\x04\x00\x00\x00\x05" ++ "\x00\x00\x00\x04\x01\x00\x00\x00\x00" ++
            "\x00\x00\x08\x06\x00\x00\x00\x00\x0012345678",
        http2_start ++ "\x00\x00\x0a\x07\x00\x00\x00\x00\x00\x00\x00\x00\x01" ++
            "\x00\x00\x00\x0bhi" ++ "\x00\x00\x04\x03\x00\x00\x00\x00\x01" ++
            "\x00\x00\x00\x08",
    });
}

/// A connection whose server's part is written already.
const Written = struct {
    reader: *std.Io.Reader,
    /// The request is there to be answered.
    asked: std.Io.Event = .unset,

    fn fill(context: *anyopaque) std.Io.Reader.Error!void {
        const w: *Written = @ptrCast(@alignCast(context));
        w.asked.wait(testing.io) catch return error.ReadFailed;
        return w.reader.fillMore();
    }
    fn write(_: *anyopaque, _: []const u8) std.Io.Writer.Error!void {}
    fn finish(_: *anyopaque) void {}
    fn cause(_: *anyopaque) ?anyerror {
        return null;
    }
    fn deinit(_: *anyopaque) void {}
};

/// Whatever a gRPC server answers, and however it breaks off: an error that says so on one line
/// without the credential, or messages no larger than they may be.
fn fuzzGrpc(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    const gpa = testing.allocator;
    const buffer = try gpa.alloc(u8, http2.Transport.min_buffer);
    defer gpa.free(buffer);
    var in: std.Io.Reader = .fixed(bytes);
    var limited: std.Io.Reader.Limited = .init(&in, .unlimited, buffer);
    var written: Written = .{ .reader = &limited.interface };
    const memory: http2.Transport = .{
        .context = &written,
        .reader = &limited.interface,
        .vtable = &.{
            .fill = Written.fill,
            .write = Written.write,
            .finish = Written.finish,
            .cause = Written.cause,
            .deinit = Written.deinit,
        },
    };
    var channel: grpc.Channel = .{ .gpa = gpa, .io = testing.io, .url = "http://127.0.0.1:9" };
    defer channel.deinit();
    const shared = try gpa.create(grpc.Channel.Shared);
    shared.* = .{ .users = 1, .connection = http2.Connection.init(
        gpa,
        testing.io,
        memory,
        channel.connection,
    ) catch |err| {
        gpa.destroy(shared);
        return err;
    } };
    channel.current = shared;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var api: grpc.Client = .{
        .channel = &channel,
        .auth = &.{.{ .token = "s3cret" }},
        .max_message = 1000,
        .compression = &grpc.gzip,
        .retry = .{ .attempts = 1 },
    };
    const call = try api.open(arena, .{ .path = "/a.B/C" });
    defer call.close();
    written.asked.set(testing.io);
    while (call.receive(arena)) |message| {
        try testing.expect((message orelse break).len <= 1000);
    } else |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        const shown = try std.fmt.allocPrint(arena, "{f}", .{api.failure.?});
        try testing.expect(std.unicode.utf8ValidateSlice(shown));
        for (shown) |c| try testing.expect(!std.ascii.isControl(c));
        try testing.expectEqual(null, std.mem.indexOf(u8, shown, "s3cret"));
    }
}

test "fuzz: a gRPC server's answers" {
    const head = http2_start ++ "\x00\x00\x14\x01\x04\x00\x00\x00\x01\x88" ++
        "\x0f\x10\x10application/grpc";
    try fuzzWith(fuzzGrpc, &.{
        head ++ "\x00\x00\x07\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x02hi",
        http2_start ++ "\x00\x00\x10\x01\x05\x00\x00\x00\x01\x88\x00\x0bgrpc-status\x015",
    });
}

/// A message that is read from bytes is written, and read again, as the same.
fn fuzzProtobuf(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var codec: protobuf.Codec = .{ .schema = &protobuf_tests.schema, .arena = arena };
    const of: protobuf.Schema.Type = .{ .message = 0 };
    const value = codec.decode(of, bytes) catch |err|
        return if (err == error.OutOfMemory) err else {};
    const text = try std.json.Stringify.valueAlloc(arena, value, .{});
    // As it is after a journey as JSON.
    const read = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const again = codec.encode(of, read) catch |err| {
        if (err == error.OutOfMemory) return err;
        // An `Any` of a type that the schema does not have cannot be written.
        if (std.mem.find(u8, codec.problem, "a type that is not known here") != null) return;
        std.debug.print("{s}: {s}\n", .{ text, codec.problem });
        return err;
    };
    const back = try codec.decode(of, again);
    try testing.expectEqualStrings(text, try std.json.Stringify.valueAlloc(arena, back, .{}));
}

/// The path of a field with characters that no field has.
const protobuf_regressions = [_][]const u8{"\xb2\x01\x03\x0a\x01\x02"};

test "fuzz: protobuf messages" {
    try fuzzWith(fuzzProtobuf, &[_][]const u8{
        "\x08\x96\x01\x12\x01a\x1a\x05\x08\x01\x1a\x01\x00\x22\x02\x01\x02\x2a\x00\x48\x01\x50\x01",
        "\x32\x06\x08\x07\x12\x02\x08\x01\x3a\x00\x42\x00\xda\x01\x04\x08\x01\x10\x01",
        "\x5d\xcd\xcc\xcc\x3d\x61\x00\x00\x00\x00\x00\x00\xf8\x3f" ++
            "\x6a\x01a\x70\x03\x79\x01\x01\x01\x01\x01\x01\x01\x01",
        "\x83\x01\x08\x01\x84\x01\xa2\x01\x02\x08\x01\xaa\x01\x02\x10\x02\xb2\x01\x03\x0a\x01a",
        "\xba\x01\x11\x0a\x0bx.y/t.Inner\x12\x02\x08\x01\xca\x01\x02\x08\x05\xd2\x01\x00",
        "\xc2\x01\x13\x2a\x11\x0a\x0f\x0a\x01k\x12\x0a\x32\x08\x0a\x02\x08\x00\x0a\x02\x20\x01",
    } ++ protobuf_regressions);
}

/// What a client says first, and says again when it is asked to. No one here has a key, so
/// nothing gets past that.
fn fuzzTls(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    var identity: TlsIdentity = try .parse(
        testing.allocator,
        @embedFile("tls/testdata/p256.pem"),
        @embedFile("tls/testdata/p256.key"),
    );
    defer identity.deinit();
    var in: [TlsServer.min_input]u8 = undefined;
    var fixed: std.Io.Reader = .fixed(bytes);
    var limited = fixed.limited(.unlimited, &in);
    var out_buffer: [TlsServer.min_output]u8 = undefined;
    var out: std.Io.Writer.Discarding = .init(&out_buffer);
    _ = TlsServer.init(&limited.interface, &out.writer, .{
        .identity = &identity,
        .io = testing.io,
        .read_buffer = &.{},
        .write_buffer = &.{},
    }) catch return;
    return error.LetInWithoutKeys;
}

test "fuzz: what a client says to a TLS server" {
    const random: [32]u8 = @splat(1);
    const start = "\x03\x03" ++ random ++ "\x02ab\x00\x02\x13\x01\x01\x00";
    const common = "\x00\x2b\x00\x03\x02\x03\x04\x00\x0a\x00\x04\x00\x02\x00\x1d" ++
        "\x00\x0d\x00\x04\x00\x02\x04\x03\x00\x33\x00";
    const asks = start ++ "\x00\x1d" ++ common ++ "\x02\x00\x00";
    const shares = start ++ "\x00\x41" ++ common ++ "\x26\x00\x24\x00\x1d\x00\x20" ++ random;
    const first = std.fmt.comptimePrint("\x16\x03\x01\x00{c}\x01\x00\x00{c}", .{ asks.len + 4, asks.len }) ++ asks;
    const second = std.fmt.comptimePrint("\x16\x03\x03\x00{c}\x01\x00\x00{c}", .{ shares.len + 4, shares.len }) ++ shares;
    const change = "\x14\x03\x03\x00\x01\x01";
    try fuzzWith(fuzzTls, &.{
        first,
        second,
        first ++ change ++ second ++ change ++ "\x17\x03\x03\x00\x02ab",
        second ++ "\x15\x03\x03\x00\x02\x02\x28",
    });
}

/// Both of a key's text, for a certificate that is good.
fn fuzzPem(_: void, smith: *testing.Smith) anyerror!void {
    const bytes = try take(smith);
    defer testing.allocator.free(bytes);
    for ([_][]const u8{
        @embedFile("tls/testdata/p256.pem"),
        @embedFile("tls/testdata/rsa.pem"),
    }) |chain| {
        var identity = TlsIdentity.parse(testing.allocator, chain, bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        identity.deinit();
    }
}

test "fuzz: a private key's PEM file" {
    try fuzzWith(fuzzPem, &.{
        @embedFile("tls/testdata/p256.key"),
        @embedFile("tls/testdata/p256-old.key"),
        @embedFile("tls/testdata/rsa.key"),
        @embedFile("tls/testdata/rsa-old.key"),
        @embedFile("tls/testdata/locked.key"),
    });
}
