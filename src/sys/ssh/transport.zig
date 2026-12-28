//! SSH's transport layer (RFC 4253), for either side: the version exchange, binary
//! packets, key exchange, and encryption. Key exchange is `mlkem768x25519-sha256` (post-
//! quantum hybrid, OpenSSH's default since 10.0) or `curve25519-sha256`; a server's host key
//! is Ed25519, and a client checks Ed25519, ECDSA, and RSA host keys; ciphers are
//! `chacha20-poly1305@openssh.com` and `aes256-gcm@openssh.com`; a client also takes, from
//! servers that have neither, `aes128-gcm@openssh.com` and `aes256-ctr` with
//! `hmac-sha2-256-etm@openssh.com`. Strict key exchange
//! (`kex-strict-*-v00@openssh.com`, against the Terrapin attack) is on whenever both sides
//! offer it. Either side may re-key at any time, and this one does after a gigabyte or an
//! hour under one key (`Rekey`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const wire = @import("wire.zig");
const keys = @import("keys.zig");
const certificate = @import("certificate.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const X25519 = std.crypto.dh.X25519;
const MlKem768 = std.crypto.kem.ml_kem.MLKem768;
const ChaCha20 = std.crypto.stream.chacha.ChaCha20With64BitNonce;
const Poly1305 = std.crypto.onetimeauth.Poly1305;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const Aes256 = std.crypto.core.aes.Aes256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// Message numbers.
pub const msg = struct {
    pub const disconnect = 1;
    pub const ignore = 2;
    pub const unimplemented = 3;
    pub const debug = 4;
    pub const service_request = 5;
    pub const service_accept = 6;
    pub const ext_info = 7;
    pub const kexinit = 20;
    pub const newkeys = 21;
    pub const kex_init = 30;
    pub const kex_reply = 31;
    pub const userauth_request = 50;
    pub const userauth_failure = 51;
    pub const userauth_success = 52;
    pub const userauth_banner = 53;
    pub const userauth_pk_ok = 60;
    /// The same number, in answer to a `keyboard-interactive` request.
    pub const userauth_info_request = 60;
    pub const userauth_info_response = 61;
    pub const global_request = 80;
    pub const request_success = 81;
    pub const request_failure = 82;
    pub const channel_open = 90;
    pub const channel_open_confirmation = 91;
    pub const channel_open_failure = 92;
    pub const channel_window_adjust = 93;
    pub const channel_data = 94;
    pub const channel_extended_data = 95;
    pub const channel_eof = 96;
    pub const channel_close = 97;
    pub const channel_request = 98;
    pub const channel_success = 99;
    pub const channel_failure = 100;
};

/// Disconnect reasons.
pub const Reason = enum(u32) {
    protocol_error = 2,
    key_exchange_failed = 3,
    mac_error = 5,
    service_not_available = 7,
    by_application = 11,
    too_many_connections = 12,
    auth_cancelled_by_user = 13,
    no_more_auth_methods_available = 14,
    _,
};

/// The key exchanges, in order of preference. What the first one protects stays secret even
/// from who records it now and has a quantum computer later; the others are for servers and
/// clients without it.
pub const kex_algorithms = post_quantum_kex ++ [_][]const u8{
    "curve25519-sha256", "curve25519-sha256@libssh.org",
};
/// Only those that a quantum computer does not break: ML-KEM-768 with X25519.
pub const post_quantum_kex = [_][]const u8{"mlkem768x25519-sha256"};

/// Whether `kex` is one of `post_quantum_kex`.
pub fn isPostQuantum(kex: []const u8) bool {
    for (post_quantum_kex) |name| if (std.mem.eql(u8, name, kex)) return true;
    return false;
}
pub const ciphers = [_][]const u8{ "chacha20-poly1305@openssh.com", "aes256-gcm@openssh.com" };
/// What a client offers, in its order of preference.
pub const client_ciphers = ciphers ++ [_][]const u8{ "aes128-gcm@openssh.com", "aes256-ctr" };
/// The only one, for `aes256-ctr`: the others bring their own integrity.
const mac_algorithm = "hmac-sha2-256-etm@openssh.com";
/// The host key algorithms a client accepts, in its order of preference.
pub const host_key_algorithms = [_][]const u8{
    "ssh-ed25519",
    "ecdsa-sha2-nistp256",
    "ecdsa-sha2-nistp384",
    keys.SecurityKey.ed25519_name,
    keys.SecurityKey.ecdsa_name,
    "rsa-sha2-512",
    "rsa-sha2-256",
    // Last, as OpenSSH has it, so that both know a host by the same key. Unlike what a key
    // exchange protects, a signature is of no use to who breaks it later.
    keys.MldsaEd25519.name,
};
const strict_server = "kex-strict-s-v00@openssh.com";
const strict_client = "kex-strict-c-v00@openssh.com";

/// The longest packet accepted (RFC 4253 asks for at least 35000 bytes).
pub const max_packet = 256 * 1024;
/// How much of a packet is read, and its buffer grown, at a time.
const packet_piece = 16 * 1024;
/// The most that is held while keys change, as `Outbox.max`: the other side asks and asks, and
/// does not go on with the exchange.
const max_held = 8 << 20;

/// When this side starts a new key exchange (RFC 4253 section 9 suggests after a gigabyte
/// or an hour, whichever comes first).
pub const Rekey = struct {
    /// Bytes sent, or received, under one key.
    bytes: u64 = 1 << 30,
    /// Seconds under one key; null for no limit. shortcut: checked only as packets come
    /// and go, so an idle connection re-keys with its next packet; add a timer if that
    /// matters. (Seconds, not an `Io.Duration`: its alignment would raise that of whatever
    /// holds a transport, which `@fieldParentPtr` users rely on.)
    seconds: ?u32 = 60 * 60,
};

/// Packets under one key before a re-key, well short of the 2^32 at which the nonce (the
/// sequence number, or the GCM counter's low half) would repeat.
const rekey_packets = 1 << 31;

pub const Error = error{
    ProtocolError,
    KeyExchangeFailed,
    MacError,
    PacketTooLarge,
    Disconnected,
} || Io.Reader.Error || Io.Writer.Error || Allocator.Error || Io.Cancelable;

const Cipher = union(enum) {
    none,
    chacha: struct { main: [32]u8, header: [32]u8 },
    gcm: struct { key: [32]u8, iv: [12]u8 },
    gcm128: struct { key: [16]u8, iv: [12]u8 },
    ctr: Ctr,

    /// AES-256-CTR, and HMAC-SHA-256 of what it gave.
    const Ctr = struct {
        key: [32]u8,
        counter: [16]u8,
        mac_key: [32]u8,

        /// Encrypts, or decrypts, whole blocks.
        fn xor(c: *Ctr, body: []u8) void {
            const aes = Aes256.initEnc(c.key);
            std.crypto.core.modes.ctr(@TypeOf(aes), aes, body, body, c.counter, .big);
            const counter = std.mem.readInt(u128, &c.counter, .big);
            std.mem.writeInt(u128, &c.counter, counter +% body.len / 16, .big);
        }

        /// Of the length (in the clear) and the encrypted body.
        fn mac(c: *const Ctr, seq: u32, packet: []const u8) [32]u8 {
            var hmac: HmacSha256 = .init(&c.mac_key);
            hmac.update(&std.mem.toBytes(std.mem.nativeToBig(u32, seq)));
            hmac.update(packet);
            var out: [32]u8 = undefined;
            hmac.final(&out);
            return out;
        }
    };

    fn block(c: Cipher) usize {
        return switch (c) {
            .none, .chacha => 8,
            .gcm, .gcm128, .ctr => 16,
        };
    }

    fn tagLen(c: Cipher) usize {
        return switch (c) {
            .none => 0,
            .chacha, .gcm, .gcm128 => 16,
            .ctr => 32,
        };
    }
};

pub const Role = enum { server, client };

pub const Transport = struct {
    gpa: Allocator,
    io: Io,
    in: *Io.Reader,
    out: *Io.Writer,
    /// When `in` is a socket's reader, its own error: `take` reads it to tell a hang-up
    /// from a failure. Set by whoever made the reader.
    socket_err: ?*const ?Io.net.Stream.Reader.Error = null,
    /// The same of `out`, a socket's writer: `send` tells a cancelation, which is seen only
    /// once, from a failure.
    socket_write_err: ?*const ?Io.net.Stream.Writer.Error = null,
    role: Role = .server,
    /// A server's own key (unused by a client).
    host_key: keys.KeyPair,
    /// `Server.Config.post_quantum_host_key`.
    post_quantum_host_key: ?*const keys.MldsaEd25519 = null,
    /// A host certificate for it, shown to clients that ask for one.
    host_certificate: ?[]const u8 = null,
    /// The version line this side sends.
    version: []const u8,
    peer_version_buffer: [255]u8 = undefined,
    peer_version_len: usize = 0,
    /// A client's view of the server's host key (its blob), set by the first exchange
    /// and held to by every later one; check it before trusting the connection.
    peer_host_key: std.ArrayList(u8) = .empty,
    /// The host certificate it came in, when the algorithm agreed on is a certificate's;
    /// `peer_host_key` is then the key it certifies. Not checked here either.
    peer_certificate: std.ArrayList(u8) = .empty,
    /// The key exchanges to agree to, best first; of `kex_algorithms`.
    kex_preference: []const []const u8 = &kex_algorithms,
    /// The one last agreed on, of `kex_algorithms`; empty before.
    kex: []const u8 = "",
    /// The host key algorithms a client offers, best first.
    host_key_preference: []const []const u8 = &host_key_algorithms,
    send_seq: u32 = 0,
    recv_seq: u32 = 0,
    /// When to re-key.
    rekey: Rekey = .{},
    /// Key exchanges finished, the first included.
    exchanges: u32 = 0,
    /// What went each way under the current keys, and since when.
    sent_bytes: u64 = 0,
    received_bytes: u64 = 0,
    send_packets: u32 = 0,
    recv_packets: u32 = 0,
    /// Seconds on the `.awake` clock (not an `Io.Timestamp`, as for `Rekey.seconds`).
    keyed_at: i64 = 0,
    send_cipher: Cipher = .none,
    recv_cipher: Cipher = .none,
    session_id: ?[32]u8 = null,
    strict: bool = false,
    /// The client said it reads `SSH_MSG_EXT_INFO` (`ext-info-c`); servers only.
    ext_info: bool = false,
    /// The signature algorithms the server says it takes from keys that log in
    /// (`server-sig-algs`, RFC 8308), comma-separated; null when it did not say. Clients only.
    server_sig_algs: ?[]u8 = null,
    /// Why the other side hung up (a `Reason`), if it said.
    peer_reason: ?u32 = null,
    /// The packet last read.
    packet: std.ArrayList(u8) = .empty,
    /// Sends take turns; while keys change, only the exchange sends.
    send_lock: Io.Mutex = .init,
    /// From our KEXINIT until the new keys are in use both ways.
    exchanging: bool = false,
    /// Our KEXINIT of the exchange under way, which the exchange hash covers.
    our_kexinit: std.ArrayList(u8) = .empty,
    /// Packets written while keys change, each after its length (4 bytes), sent once they
    /// have: only the exchange may send in between (RFC 4253 section 7.1). Held rather than
    /// waited on, since the task that reads the other side's half also writes.
    held: std.ArrayList(u8) = .empty,
    /// The length of `held`, for those who do not have the send lock.
    held_len: std.atomic.Value(usize) = .init(0),

    pub fn init(
        gpa: Allocator,
        io: Io,
        in: *Io.Reader,
        out: *Io.Writer,
        host_key: keys.KeyPair,
        server_version: []const u8,
    ) Transport {
        return .{
            .gpa = gpa,
            .io = io,
            .in = in,
            .out = out,
            .host_key = host_key,
            .version = server_version,
        };
    }

    /// A client's transport: it checks the server's host key instead of having one.
    pub fn initClient(
        gpa: Allocator,
        io: Io,
        in: *Io.Reader,
        out: *Io.Writer,
        client_version: []const u8,
    ) Transport {
        return .{
            .gpa = gpa,
            .io = io,
            .in = in,
            .out = out,
            .role = .client,
            .host_key = undefined,
            .version = client_version,
        };
    }

    pub fn deinit(t: *Transport) void {
        // The last packets read hold plaintext: passwords, among others.
        std.crypto.secureZero(u8, t.packet.allocatedSlice());
        t.packet.deinit(t.gpa);
        std.crypto.secureZero(u8, t.held.allocatedSlice());
        t.held.deinit(t.gpa);
        t.our_kexinit.deinit(t.gpa);
        t.peer_host_key.deinit(t.gpa);
        t.peer_certificate.deinit(t.gpa);
        if (t.server_sig_algs) |list| t.gpa.free(list);
        std.crypto.secureZero(u8, std.mem.asBytes(&t.send_cipher));
        std.crypto.secureZero(u8, std.mem.asBytes(&t.recv_cipher));
    }

    /// The other side's version line.
    pub fn peerVersion(t: *const Transport) []const u8 {
        return t.peer_version_buffer[0..t.peer_version_len];
    }

    /// The version exchange and the first key exchange.
    pub fn handshake(t: *Transport) Error!void {
        try t.out.print("{s}\r\n", .{t.version});
        try t.out.flush();
        // Lines before the version line are allowed (RFC 4253 section 4.2).
        var lines: usize = 0;
        while (true) : (lines += 1) {
            if (lines > 32) return error.ProtocolError;
            const line = t.in.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.StreamTooLong => return error.ProtocolError,
                error.EndOfStream => return error.Disconnected,
                else => |e| return e,
            };
            const trimmed = std.mem.trimEnd(u8, line, "\r\n");
            if (!std.mem.startsWith(u8, trimmed, "SSH-")) continue;
            if (!std.mem.startsWith(u8, trimmed, "SSH-2.0-") and
                !std.mem.startsWith(u8, trimmed, "SSH-1.99-"))
                return error.ProtocolError;
            if (trimmed.len > t.peer_version_buffer.len) return error.ProtocolError;
            @memcpy(t.peer_version_buffer[0..trimmed.len], trimmed);
            t.peer_version_len = trimmed.len;
            break;
        }
        try t.exchangeKeys(null);
    }

    /// Reads the next packet's payload (valid until the next read), skipping the ones
    /// that carry nothing (ignore, debug, unimplemented).
    pub fn read(t: *Transport) Error![]const u8 {
        while (true) if (try t.readOrRekey()) |payload| return payload;
    }

    /// `read`, but null once new keys are in use: a caller that waited only for those, to have
    /// what was held go out, may get no packet before it.
    pub fn readOrRekey(t: *Transport) Error!?[]const u8 {
        while (true) {
            const payload = try t.readPacket();
            if (payload.len == 0) return error.ProtocolError;
            switch (payload[0]) {
                msg.ignore, msg.debug, msg.unimplemented => continue,
                msg.ext_info => {
                    if (t.role == .client) if (serverSigAlgs(payload) catch
                        return error.ProtocolError) |list|
                    {
                        const copy = try t.gpa.dupe(u8, list);
                        if (t.server_sig_algs) |old| t.gpa.free(old);
                        t.server_sig_algs = copy;
                    };
                    continue;
                },
                msg.disconnect => return t.disconnected(payload),
                msg.kexinit => {
                    // The other side re-keys; its KEXINIT goes to the exchange.
                    const copy = try t.gpa.dupe(u8, payload);
                    defer t.gpa.free(copy);
                    try t.exchangeKeys(copy);
                    return null;
                },
                else => {
                    // Only the receiving side's counters, which this task alone keeps: the
                    // lock (held by writers across blocking writes) only once a re-key is due.
                    if (t.session_id != null and t.due(t.received_bytes, t.recv_packets)) {
                        try t.send_lock.lock(t.io);
                        defer t.send_lock.unlock(t.io);
                        if (!t.exchanging) try t.sendKexinit();
                    }
                    return payload;
                },
            }
        }
    }

    fn disconnected(t: *Transport, payload: []const u8) Error {
        if (payload.len >= 5) t.peer_reason = std.mem.readInt(u32, payload[1..5], .big);
        return error.Disconnected;
    }

    fn readPacket(t: *Transport) Error![]const u8 {
        // The sequence number is the nonce: past 2^32 packets under one key it would repeat.
        if (t.recv_cipher != .none and t.recv_packets == std.math.maxInt(u32))
            return error.ProtocolError;
        defer t.recv_seq +%= 1;
        defer t.recv_packets +%= 1;
        var nonce: [8]u8 = undefined;
        std.mem.writeInt(u64, &nonce, t.recv_seq, .big);
        const first = try t.take(4);
        var length_bytes: [4]u8 = first[0..4].*;
        switch (t.recv_cipher) {
            .chacha => |c| ChaCha20.xor(&length_bytes, &length_bytes, 0, c.header, nonce),
            else => {},
        }
        const length = std.mem.readInt(u32, &length_bytes, .big);
        if (length > max_packet or length < 5) return error.PacketTooLarge;
        const tag_len = t.recv_cipher.tagLen();
        t.packet.clearRetainingCapacity();
        try t.packet.appendSlice(t.gpa, first[0..4]);
        // Read through, not taken: a packet may be longer than the reader's buffer. In
        // pieces, so the buffer grows as the bytes arrive: reserving the length a header
        // claims let a peer that sent 4 bytes, before any login, make the server set aside
        // 256 KiB per connection (found under TARDIS).
        var remaining: usize = length + tag_len;
        while (remaining > 0) {
            const piece = @min(remaining, packet_piece);
            const dest = try t.packet.addManyAsSlice(t.gpa, piece);
            t.in.readSliceAll(dest) catch |err| return t.readError(err);
            remaining -= piece;
        }
        const whole = t.packet.items;
        t.received_bytes += whole.len;
        const body = whole[4 .. 4 + length];
        switch (t.recv_cipher) {
            .none => if ((4 + length) % 8 != 0) return error.ProtocolError,
            .chacha => |c| {
                var poly_key: [64]u8 = @splat(0);
                ChaCha20.xor(&poly_key, &poly_key, 0, c.main, nonce);
                var tag: [16]u8 = undefined;
                Poly1305.create(&tag, whole[0 .. 4 + length], poly_key[0..32]);
                if (!std.crypto.timing_safe.eql([16]u8, tag, whole[4 + length ..][0..16].*))
                    return error.MacError;
                ChaCha20.xor(body, body, 1, c.main, nonce);
                if (length % 8 != 0) return error.ProtocolError;
            },
            inline .gcm, .gcm128 => |*c| {
                const Gcm = if (c.key.len == 32) Aes256Gcm else Aes128Gcm;
                const tag = whole[4 + length ..][0..16].*;
                Gcm.decrypt(body, body, tag, whole[0..4], c.iv, c.key) catch
                    return error.MacError;
                incrementIv(&c.iv);
                if (length % 16 != 0) return error.ProtocolError;
            },
            .ctr => |*c| {
                const tag = whole[4 + length ..][0..32].*;
                if (!std.crypto.timing_safe.eql([32]u8, c.mac(t.recv_seq, whole[0 .. 4 + length]), tag))
                    return error.MacError;
                if (length % 16 != 0) return error.ProtocolError;
                c.xor(body);
            },
        }
        const padding = body[0];
        if (padding < 4 or @as(usize, padding) + 1 > length) return error.ProtocolError;
        return body[1 .. length - padding];
    }

    fn take(t: *Transport, n: usize) Error![]const u8 {
        return t.in.take(n) catch |err| t.readError(err);
    }

    fn readError(t: *const Transport, err: Io.Reader.Error) Error {
        return switch (err) {
            error.EndOfStream => error.Disconnected,
            error.ReadFailed => if (t.hungUp()) error.Disconnected else error.ReadFailed,
        };
    }

    /// Whether the socket failed because the connection was hung up. shortcut: on Windows,
    /// Zig 0.17's `Io.net` reports a read after the socket's own `shutdown` as
    /// `error.Unexpected` (NTSTATUS `PIPE_DISCONNECTED`) rather than the end of the stream
    /// (a read after the peer closes ends cleanly); that is the only `Unexpected` taken as a
    /// hang-up. Remove when std maps the status (docs/zig-issues.md, issue 2).
    fn hungUp(t: *const Transport) bool {
        if (@import("builtin").os.tag != .windows) return false;
        const err = (t.socket_err orelse return false).* orelse return false;
        return err == error.Unexpected;
    }

    /// Sends a packet, or holds it while keys are being exchanged.
    pub fn write(t: *Transport, payload: []const u8) Error!void {
        try t.send_lock.lock(t.io);
        defer t.send_lock.unlock(t.io);
        try t.sendOrHold(payload);
    }

    fn sendOrHold(t: *Transport, payload: []const u8) Error!void {
        try t.startIfDue();
        if (!t.exchanging) return t.sendLocked(payload);
        if (payload.len > max_packet) return error.PacketTooLarge;
        if (t.held.items.len + payload.len > max_held) return error.ProtocolError;
        try t.held.ensureUnusedCapacity(t.gpa, 4 + payload.len);
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, @intCast(payload.len), .big);
        t.held.appendSliceAssumeCapacity(&length);
        t.held.appendSliceAssumeCapacity(payload);
        t.held_len.store(t.held.items.len, .release);
    }

    /// Starts a re-key once the sending side's keys have done enough (`rekey`); the send
    /// lock is held.
    fn startIfDue(t: *Transport) Error!void {
        if (t.exchanging or t.session_id == null) return;
        if (t.due(t.sent_bytes, t.send_packets)) try t.sendKexinit();
    }

    /// Whether one direction's keys, having carried `bytes` in `packets`, or the time under
    /// them, call for a re-key.
    fn due(t: *const Transport, bytes: u64, packets: u32) bool {
        if (bytes >= t.rekey.bytes or packets >= rekey_packets) return true;
        const limit = t.rekey.seconds orelse return false;
        return Io.Timestamp.now(t.io, .awake).toSeconds() - t.keyed_at >= limit;
    }

    fn sendDuringKex(t: *Transport, payload: []const u8) Error!void {
        try t.send_lock.lock(t.io);
        defer t.send_lock.unlock(t.io);
        try t.sendLocked(payload);
    }

    fn sendLocked(t: *Transport, payload: []const u8) Error!void {
        // Re-keys come long before; this only stops a nonce from repeating.
        if (t.send_cipher != .none and t.send_packets == std.math.maxInt(u32))
            return error.ProtocolError;
        defer t.send_seq +%= 1;
        defer t.send_packets +%= 1;
        const block = t.send_cipher.block();
        const tag_len = t.send_cipher.tagLen();
        // The length field counts toward the block size only without encryption.
        const counted = 1 + payload.len + @as(usize, if (t.send_cipher == .none) 4 else 0);
        var padding = block - counted % block;
        if (padding < 4) padding += block;
        const length = 1 + payload.len + padding;
        if (length > max_packet) return error.PacketTooLarge;
        var packet = try t.gpa.alloc(u8, 4 + length + tag_len);
        defer t.gpa.free(packet);
        std.mem.writeInt(u32, packet[0..4], @intCast(length), .big);
        packet[4] = @intCast(padding);
        @memcpy(packet[5..][0..payload.len], payload);
        t.sent_bytes += packet.len;
        t.io.random(packet[5 + payload.len ..][0..padding]);
        var nonce: [8]u8 = undefined;
        std.mem.writeInt(u64, &nonce, t.send_seq, .big);
        const body = packet[4 .. 4 + length];
        switch (t.send_cipher) {
            .none => {},
            .chacha => |c| {
                ChaCha20.xor(packet[0..4], packet[0..4], 0, c.header, nonce);
                ChaCha20.xor(body, body, 1, c.main, nonce);
                var poly_key: [64]u8 = @splat(0);
                ChaCha20.xor(&poly_key, &poly_key, 0, c.main, nonce);
                Poly1305.create(
                    packet[4 + length ..][0..16],
                    packet[0 .. 4 + length],
                    poly_key[0..32],
                );
            },
            inline .gcm, .gcm128 => |*c| {
                const Gcm = if (c.key.len == 32) Aes256Gcm else Aes128Gcm;
                var tag: [16]u8 = undefined;
                Gcm.encrypt(body, &tag, body, packet[0..4], c.iv, c.key);
                @memcpy(packet[4 + length ..][0..16], &tag);
                incrementIv(&c.iv);
            },
            .ctr => |*c| {
                c.xor(body);
                packet[4 + length ..][0..32].* = c.mac(t.send_seq, packet[0 .. 4 + length]);
            },
        }
        try t.out.writeAll(packet);
    }

    /// Sends what is buffered.
    pub fn flush(t: *Transport) Error!void {
        try t.send_lock.lock(t.io);
        defer t.send_lock.unlock(t.io);
        try t.out.flush();
    }

    /// Writes and flushes a packet.
    pub fn send(t: *Transport, payload: []const u8) Error!void {
        try t.send_lock.lock(t.io);
        defer t.send_lock.unlock(t.io);
        t.sendOrHold(payload) catch |err| return t.writeError(err);
        t.out.flush() catch |err| return t.writeError(err);
    }

    fn writeError(t: *const Transport, err: Error) Error {
        if (err != error.WriteFailed) return err;
        const cause = (t.socket_write_err orelse return err).* orelse return err;
        return if (cause == error.Canceled) error.Canceled else err;
    }

    /// Says why and hangs up (best effort).
    pub fn disconnect(t: *Transport, reason: Reason, description: []const u8) void {
        var b: wire.Builder = .init(t.gpa);
        defer b.deinit();
        b.byte(msg.disconnect) catch return;
        b.int(@backingInt(reason)) catch return;
        b.string(description) catch return;
        b.string("") catch return;
        // Allowed mid-exchange, so not held.
        t.sendDuringKex(b.bytes()) catch return;
        t.flush() catch {};
    }

    /// Sends our KEXINIT, which starts an exchange; the send lock is held.
    fn sendKexinit(t: *Transport) Error!void {
        const first = t.session_id == null;
        const server = t.role == .server;
        var ours: wire.Builder = .init(t.gpa);
        defer ours.deinit();
        try ours.byte(msg.kexinit);
        var cookie: [16]u8 = undefined;
        t.io.random(&cookie);
        try ours.raw(&cookie);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(t.gpa);
        try names.appendSlice(t.gpa, t.kex_preference);
        if (first) try names.appendSlice(t.gpa, if (server)
            &.{ strict_server, "ext-info-s" }
        else
            &.{ strict_client, "ext-info-c" });
        try ours.names(names.items);
        try ours.names(t.hostAlgorithms());
        for (0..2) |_| try ours.names(t.cipherNames());
        for (0..2) |_| try ours.names(&.{mac_algorithm});
        try ours.names(&.{"none"});
        try ours.names(&.{"none"});
        try ours.names(&.{});
        try ours.names(&.{});
        try ours.boolean(false);
        try ours.int(0);
        t.our_kexinit.clearRetainingCapacity();
        try t.our_kexinit.appendSlice(t.gpa, ours.bytes());
        try t.sendLocked(ours.bytes());
        try t.out.flush();
        t.exchanging = true;
    }

    fn cipherNames(t: *const Transport) []const []const u8 {
        return if (t.role == .client) &client_ciphers else &ciphers;
    }

    fn hostAlgorithms(t: *const Transport) []const []const u8 {
        if (t.role == .client) return t.host_key_preference;
        const names = [_][]const u8{
            "ssh-ed25519" ++ certificate.suffix, "ssh-ed25519", keys.MldsaEd25519.name,
        };
        const start: usize = if (t.host_certificate != null) 0 else 1;
        const end: usize = if (t.post_quantum_host_key != null) 3 else 2;
        return names[start..end];
    }

    /// A key exchange: the first, or a re-key once the other side's KEXINIT came
    /// (`peer_kexinit`), whichever side started it.
    fn exchangeKeys(t: *Transport, peer_kexinit: ?[]const u8) Error!void {
        const first = t.session_id == null;
        const server = t.role == .server;
        {
            try t.send_lock.lock(t.io);
            defer t.send_lock.unlock(t.io);
            if (!t.exchanging) try t.sendKexinit();
        }
        // A failed exchange ends the connection; what was held goes nowhere.
        errdefer {
            t.send_lock.lockUncancelable(t.io);
            t.exchanging = false;
            t.send_lock.unlock(t.io);
        }
        const ours = t.our_kexinit.items;
        const host_algorithms = t.hostAlgorithms();

        // Theirs.
        const theirs = if (peer_kexinit) |k|
            try t.gpa.dupe(u8, k)
        else
            try t.gpa.dupe(u8, try t.expect(msg.kexinit, first));
        defer t.gpa.free(theirs);
        var r: wire.Reader = .init(theirs[1..]);
        _ = r.take(16) catch return error.ProtocolError;
        const lists = blk: {
            var lists: [10][]const u8 = undefined;
            for (&lists) |*l| l.* = r.string() catch return error.ProtocolError;
            break :blk lists;
        };
        const guessed = r.boolean() catch return error.ProtocolError;
        if (first and wire.listHas(lists[0], if (server) strict_client else strict_server))
            t.strict = true;
        // Strict: their KEXINIT must have been their first packet (sequence number 0).
        if (first and t.strict and t.recv_seq != 1) return error.ProtocolError;
        if (first and server and wire.listHas(lists[0], "ext-info-c")) t.ext_info = true;
        const kex = t.pick(lists[0], t.kex_preference) orelse return error.KeyExchangeFailed;
        const host_algorithm = t.pick(lists[1], host_algorithms) orelse
            return error.KeyExchangeFailed;
        const c2s = t.pick(lists[2], t.cipherNames()) orelse return error.KeyExchangeFailed;
        const s2c = t.pick(lists[3], t.cipherNames()) orelse return error.KeyExchangeFailed;
        for ([_][]const u8{ c2s, s2c }, lists[4..6]) |cipher, macs|
            if (std.mem.eql(u8, cipher, "aes256-ctr") and !wire.listHas(macs, mac_algorithm))
                return error.KeyExchangeFailed;
        if (t.pick(lists[6], &.{"none"}) == null or t.pick(lists[7], &.{"none"}) == null)
            return error.KeyExchangeFailed;
        if (guessed and !guessedRight(lists[0..2].*, .{ t.kex_preference[0], host_algorithms[0] }))
            _ = try t.readPacket();

        // The exchange.
        const kex_init: Kex = .{ .ours = ours, .theirs = theirs, .first = first };
        var shared: wire.Builder = .init(t.gpa);
        defer {
            std.crypto.secureZero(u8, shared.list.allocatedSlice());
            shared.deinit();
        }
        const hybrid = isPostQuantum(kex);
        t.kex = kex;
        const h = if (server)
            try t.serverExchange(kex_init, hybrid, host_algorithm, &shared)
        else
            try t.clientExchange(kex_init, hybrid, host_algorithm, &shared);
        if (first) t.session_id = h;
        try t.sendDuringKex(&.{msg.newkeys});
        try t.flush();
        const send_letters = if (server) "BDF" else "ACE";
        const recv_letters = if (server) "ACE" else "BDF";
        const s = shared.bytes();
        const id = &t.session_id.?;
        t.send_cipher =
            deriveCipher(s, &h, id, if (server) s2c else c2s, send_letters);
        if (t.strict) t.send_seq = 0;
        t.send_packets = 0;
        t.sent_bytes = 0;
        _ = try t.expect(msg.newkeys, first);
        t.recv_cipher =
            deriveCipher(s, &h, id, if (server) c2s else s2c, recv_letters);
        if (t.strict) t.recv_seq = 0;
        t.recv_packets = 0;
        t.received_bytes = 0;
        if (first and t.ext_info) {
            var info: wire.Builder = .init(t.gpa);
            defer info.deinit();
            try info.byte(msg.ext_info);
            try info.int(1);
            try info.string("server-sig-algs");
            try info.names(&.{
                "ssh-ed25519",
                "ssh-ed25519-cert-v01@openssh.com",
                "ecdsa-sha2-nistp256",
                "ecdsa-sha2-nistp384",
                "rsa-sha2-512",
                "rsa-sha2-256",
                keys.MldsaEd25519.name,
                keys.MldsaEd25519.name ++ "-cert",
                keys.SecurityKey.ed25519_name,
                keys.SecurityKey.ecdsa_name,
            });
            try t.sendDuringKex(info.bytes());
        }
        // The new keys are in use both ways: out with what was held. shortcut: the drain
        // writes under the new keys without checking `rekey`, so a key may carry what
        // `Outbox.room` lets pile up past its limit; check it here if that ever counts.
        try t.send_lock.lock(t.io);
        defer t.send_lock.unlock(t.io);
        // First: whoever waits in `Outbox.room` is woken by what follows.
        t.held_len.store(0, .release);
        var rest = t.held.items;
        while (rest.len > 0) {
            const length = std.mem.readInt(u32, rest[0..4], .big);
            try t.sendLocked(rest[4..][0..length]);
            rest = rest[4 + length ..];
        }
        std.crypto.secureZero(u8, t.held.items);
        t.held.clearRetainingCapacity();
        try t.out.flush();
        t.exchanging = false;
        t.exchanges += 1;
        t.keyed_at = Io.Timestamp.now(t.io, .awake).toSeconds();
    }

    const Kex = struct { ours: []const u8, theirs: []const u8, first: bool };

    /// The first of the client's names the server also has (RFC 4253 section 7.1), from
    /// `list` (theirs) and `names` (ours).
    fn pick(t: *const Transport, list: []const u8, names: []const []const u8) ?[]const u8 {
        if (t.role == .server) return wire.negotiate(list, names);
        for (names) |name| if (wire.listHas(list, name)) return name;
        return null;
    }

    /// The exchange hash H over everything both sides said.
    fn exchangeHash(
        t: *Transport,
        k: Kex,
        host_blob: []const u8,
        q_c: []const u8,
        q_s: []const u8,
        shared: []const u8,
    ) Error![32]u8 {
        const server = t.role == .server;
        var exchange: wire.Builder = .init(t.gpa);
        defer exchange.deinit();
        try exchange.string(if (server) t.peerVersion() else t.version);
        try exchange.string(if (server) t.version else t.peerVersion());
        try exchange.string(if (server) k.theirs else k.ours);
        try exchange.string(if (server) k.ours else k.theirs);
        try exchange.string(host_blob);
        try exchange.string(q_c);
        try exchange.string(q_s);
        // Not into the buffer: it is a secret.
        var hash: Sha256 = .init(.{});
        hash.update(exchange.bytes());
        hash.update(shared);
        return hash.finalResult();
    }

    /// The server's half: answers the client's key with ours, signed by the host key.
    fn serverExchange(
        t: *Transport,
        k: Kex,
        hybrid: bool,
        host_algorithm: []const u8,
        shared: *wire.Builder,
    ) Error![32]u8 {
        const init_packet = try t.expect(msg.kex_init, k.first);
        var ir: wire.Reader = .init(init_packet[1..]);
        const q_c = try t.gpa.dupe(u8, ir.string() catch return error.ProtocolError);
        defer t.gpa.free(q_c);
        var q_s: std.ArrayList(u8) = .empty;
        defer q_s.deinit(t.gpa);
        var ephemeral: X25519.KeyPair = .generate(t.io);
        defer std.crypto.secureZero(u8, &ephemeral.secret_key);
        // A list that grew would leave a copy of it behind.
        try shared.list.ensureTotalCapacity(t.gpa, max_shared);
        if (hybrid) {
            if (q_c.len != MlKem768.PublicKey.encoded_length + 32) return error.KeyExchangeFailed;
            const pk = MlKem768.PublicKey.fromBytes(q_c[0..MlKem768.PublicKey.encoded_length]) catch
                return error.KeyExchangeFailed;
            var encapsulated = pk.encaps(t.io);
            defer std.crypto.secureZero(u8, &encapsulated.shared_secret);
            var x = X25519.scalarmult(
                ephemeral.secret_key,
                q_c[MlKem768.PublicKey.encoded_length..][0..32].*,
            ) catch return error.KeyExchangeFailed;
            defer std.crypto.secureZero(u8, &x);
            try hybridSecret(shared, &encapsulated.shared_secret, &x);
            try q_s.appendSlice(t.gpa, &encapsulated.ciphertext);
            try q_s.appendSlice(t.gpa, &ephemeral.public_key);
        } else {
            if (q_c.len != 32) return error.KeyExchangeFailed;
            var x = X25519.scalarmult(ephemeral.secret_key, q_c[0..32].*) catch
                return error.KeyExchangeFailed;
            defer std.crypto.secureZero(u8, &x);
            try shared.mpint(&x);
            try q_s.appendSlice(t.gpa, &ephemeral.public_key);
        }
        var key: keys.PrivateKey = if (std.mem.eql(u8, host_algorithm, keys.MldsaEd25519.name))
            .{ .mldsa44_ed25519 = t.post_quantum_host_key.?.* }
        else
            .{ .ed25519 = t.host_key };
        defer key.wipe();
        const plain_blob = try key.publicBlob(t.gpa);
        defer t.gpa.free(plain_blob);
        const plain = certificate.withoutSuffix(host_algorithm);
        const host_blob = if (plain != null) t.host_certificate.? else plain_blob;
        const h = try t.exchangeHash(k, host_blob, q_c, q_s.items, shared.bytes());
        var reply: wire.Builder = .init(t.gpa);
        defer reply.deinit();
        try reply.byte(msg.kex_reply);
        try reply.string(host_blob);
        try reply.string(q_s.items);
        const signature = key.sign(t.gpa, plain orelse host_algorithm, &h) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.KeyExchangeFailed;
        defer t.gpa.free(signature);
        try reply.string(signature);
        try t.sendDuringKex(reply.bytes());
        return h;
    }

    /// The client's half: sends our key, and checks the server's signature over the
    /// exchange with the host key it sent (whether that key is the right one is the
    /// caller's to decide, from `peer_host_key`; a re-key must keep it).
    fn clientExchange(
        t: *Transport,
        k: Kex,
        hybrid: bool,
        host_algorithm: []const u8,
        shared: *wire.Builder,
    ) Error![32]u8 {
        var ephemeral: X25519.KeyPair = .generate(t.io);
        defer std.crypto.secureZero(u8, &ephemeral.secret_key);
        try shared.list.ensureTotalCapacity(t.gpa, max_shared);
        var kem: MlKem768.KeyPair = undefined;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kem));
        var q_c: std.ArrayList(u8) = .empty;
        defer q_c.deinit(t.gpa);
        if (hybrid) {
            kem = .generate(t.io);
            try q_c.appendSlice(t.gpa, &kem.public_key.toBytes());
        }
        try q_c.appendSlice(t.gpa, &ephemeral.public_key);
        {
            var b: wire.Builder = .init(t.gpa);
            defer b.deinit();
            try b.byte(msg.kex_init);
            try b.string(q_c.items);
            try t.sendDuringKex(b.bytes());
            try t.flush();
        }
        const reply = try t.gpa.dupe(u8, try t.expect(msg.kex_reply, k.first));
        defer t.gpa.free(reply);
        var r: wire.Reader = .init(reply[1..]);
        const host_blob = r.string() catch return error.ProtocolError;
        const q_s = r.string() catch return error.ProtocolError;
        const signature = r.string() catch return error.ProtocolError;
        // A certificate only where one was agreed on, so none comes unasked.
        const without = certificate.withoutSuffix(host_algorithm);
        const certified = without != null;
        const cert = if (certified)
            certificate.parse(host_blob) catch return error.KeyExchangeFailed
        else
            undefined;
        const host = if (certified)
            cert.key()
        else
            keys.PublicKey.parse(host_blob) catch return error.KeyExchangeFailed;
        const plain = without orelse host_algorithm;
        if (!host.signsAs(plain)) return error.KeyExchangeFailed;
        const ct_len = MlKem768.ciphertext_length;
        if (q_s.len != @as(usize, if (hybrid) ct_len + 32 else 32)) return error.KeyExchangeFailed;
        var x = X25519.scalarmult(ephemeral.secret_key, q_s[q_s.len - 32 ..][0..32].*) catch
            return error.KeyExchangeFailed;
        defer std.crypto.secureZero(u8, &x);
        if (hybrid) {
            var secret = kem.secret_key.decaps(q_s[0..ct_len]) catch
                return error.KeyExchangeFailed;
            defer std.crypto.secureZero(u8, &secret);
            try hybridSecret(shared, &secret, &x);
        } else try shared.mpint(&x);
        const h = try t.exchangeHash(k, host_blob, q_c.items, q_s, shared.bytes());
        checkHost(host, plain, signature, &h) catch return error.KeyExchangeFailed;
        if (k.first) {
            try t.peer_host_key.appendSlice(t.gpa, host.blob);
            if (certified) try t.peer_certificate.appendSlice(t.gpa, host_blob);
        } else if (!std.mem.eql(u8, t.peer_host_key.items, host.blob))
            return error.KeyExchangeFailed;
        return h;
    }

    /// Checks the server's signature over the exchange. That of a security key need not have been
    /// touched: `sshd` never asks for it, and `ssh` does not look.
    fn checkHost(
        host: keys.PublicKey,
        algorithm: []const u8,
        signature: []const u8,
        hash: *const [32]u8,
    ) keys.Error!void {
        return host.verifyWith(algorithm, signature, hash, .{ .touch = false });
    }

    /// The next packet, which must be `number`; in a strict first exchange nothing else
    /// may come between, otherwise ignore and debug messages may.
    fn expect(t: *Transport, number: u8, first: bool) Error![]const u8 {
        while (true) {
            const payload = try t.readPacket();
            if (payload.len == 0) return error.ProtocolError;
            if (payload[0] == number) return payload;
            if (payload[0] == msg.disconnect) return t.disconnected(payload);
            if (!(first and t.strict) and
                (payload[0] == msg.ignore or payload[0] == msg.debug)) continue;
            return error.ProtocolError;
        }
    }
};

/// The `server-sig-algs` in an `SSH_MSG_EXT_INFO`; null when it holds none.
pub fn serverSigAlgs(payload: []const u8) wire.Error!?[]const u8 {
    var r: wire.Reader = .init(payload[1..]);
    var found: ?[]const u8 = null;
    for (0..try r.int()) |_| {
        const name = try r.string();
        const value = try r.string();
        if (std.mem.eql(u8, name, "server-sig-algs")) found = value;
    }
    return found;
}

/// Room for a shared secret of 32 bytes, as a string or a number.
const max_shared = 4 + 1 + 32;

/// The shared secret of `mlkem768x25519-sha256`, from its two halves.
fn hybridSecret(shared: *wire.Builder, kem: *const [32]u8, x: *const [32]u8) Allocator.Error!void {
    var hash: Sha256 = .init(.{});
    hash.update(kem);
    hash.update(x);
    var secret = hash.finalResult();
    defer std.crypto.secureZero(u8, &secret);
    try shared.string(&secret);
}

fn incrementIv(iv: *[12]u8) void {
    const counter = std.mem.readInt(u64, iv[4..12], .big);
    std.mem.writeInt(u64, iv[4..12], counter +% 1, .big);
}

/// The cipher state for one direction, from the shared secret (as encoded for hashing),
/// the exchange hash, and the session: RFC 4253 section 7.2's derivation. `letters` are those of
/// its IV, its key, and its MAC's key.
fn deriveCipher(
    shared: []const u8,
    h: *const [32]u8,
    session_id: *const [32]u8,
    name: []const u8,
    letters: *const [3]u8,
) Cipher {
    if (std.mem.eql(u8, name, "chacha20-poly1305@openssh.com")) {
        var key: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &key);
        derive(shared, h, session_id, letters[1], &key);
        return .{ .chacha = .{ .main = key[0..32].*, .header = key[32..64].* } };
    }
    // Shorter keys and IVs are the start of longer ones.
    var key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    var iv: [16]u8 = undefined;
    derive(shared, h, session_id, letters[1], &key);
    derive(shared, h, session_id, letters[0], &iv);
    if (std.mem.eql(u8, name, "aes256-gcm@openssh.com"))
        return .{ .gcm = .{ .key = key, .iv = iv[0..12].* } };
    if (std.mem.eql(u8, name, "aes128-gcm@openssh.com"))
        return .{ .gcm128 = .{ .key = key[0..16].*, .iv = iv[0..12].* } };
    var mac_key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &mac_key);
    derive(shared, h, session_id, letters[2], &mac_key);
    return .{ .ctr = .{ .key = key, .counter = iv, .mac_key = mac_key } };
}

fn derive(
    shared: []const u8,
    h: *const [32]u8,
    session_id: *const [32]u8,
    letter: u8,
    out: []u8,
) void {
    var produced: [128]u8 = undefined;
    defer std.crypto.secureZero(u8, &produced);
    var len: usize = 0;
    var hasher = Sha256.init(.{});
    hasher.update(shared);
    hasher.update(h);
    hasher.update(&.{letter});
    hasher.update(session_id);
    hasher.final(produced[0..32]);
    len = 32;
    while (len < out.len) {
        hasher = Sha256.init(.{});
        hasher.update(shared);
        hasher.update(h);
        hasher.update(produced[0..len]);
        hasher.final(produced[len..][0..32]);
        len += 32;
    }
    @memcpy(out, produced[0..out.len]);
}

const testing = std.testing;
const ctap = @import("../security/ctap.zig");

test "packets round trip under each cipher" {
    var pipe_buffer: [4096]u8 = undefined;
    var out: Io.Writer = .fixed(&pipe_buffer);
    var dummy: Io.Reader = .fixed("");
    const key: keys.KeyPair = .fromSeed(@splat(1));
    var sender: Transport = .init(testing.allocator, testing.io, &dummy, &out, key, "SSH-2.0-test");
    defer sender.deinit();
    const states = [_]Cipher{
        .none,
        .{ .chacha = .{ .main = @splat(2), .header = @splat(3) } },
        .{ .gcm = .{ .key = @splat(4), .iv = @splat(5) } },
        .{ .gcm128 = .{ .key = @splat(4), .iv = @splat(5) } },
        .{ .ctr = .{ .key = @splat(4), .counter = @splat(0xff), .mac_key = @splat(6) } },
    };
    for (states) |state| {
        out.end = 0;
        sender.send_cipher = state;
        // The sequence number wraps (it is not reset without strict key exchange).
        sender.send_seq = std.math.maxInt(u32);
        try sender.send("\x05hello");
        try sender.send("\x05again, longer than one block of sixteen bytes");
        var in: Io.Reader = .fixed(out.buffered());
        var receiver: Transport = .init(
            testing.allocator,
            testing.io,
            &in,
            &out,
            key,
            "SSH-2.0-test",
        );
        defer receiver.deinit();
        receiver.recv_cipher = state;
        receiver.recv_seq = std.math.maxInt(u32);
        try testing.expectEqualStrings("\x05hello", try receiver.read());
        try testing.expectEqualStrings(
            "\x05again, longer than one block of sixteen bytes",
            try receiver.read(),
        );
    }
}

test "packets as others make them" {
    // Made with Python's `cryptography` and with OpenSSL. The keys are 0, 1, 2...
    const key64 = comptime key: {
        var key: [64]u8 = undefined;
        for (&key, 0..) |*b, i| b.* = i;
        break :key key;
    };
    const iv = "defghijklmno".*;
    const long = "\x5e\x00\x00\x00\x0ahello sftp\x00\x01\x02\x03\x04\x05";
    const cases = [_]struct { cipher: Cipher, packet: []const u8, payload: []const u8 }{
        .{
            .cipher = .{ .chacha = .{ .main = key64[0..32].*, .header = key64[32..].* } },
            .packet = "a39afc8a221815434e89423b0001d4d0a4e9a75c34b332357ae63b84486311d48c5e0d5b" ++
                "753a044686af8c3c783f0d5215356d82",
            .payload = long,
        },
        .{
            .cipher = .{ .gcm = .{ .key = key64[0..32].*, .iv = iv } },
            .packet = "000000104245de6679e33efb520e30e8da656afd" ++
                "c65c9fae0f97e91d3820ea991f4e9642",
            .payload = long[0..5],
        },
        .{
            .cipher = .{ .gcm128 = .{ .key = key64[0..16].*, .iv = iv } },
            .packet = "00000010103c4ea5db08d09ff752381086ca2bec" ++
                "9685cf360beec5fee5e6283b87814233",
            .payload = long[0..5],
        },
        .{
            // The counter wraps at once.
            .cipher = .{ .ctr = .{
                .key = key64[0..32].*,
                .counter = @splat(0xff),
                .mac_key = @splat(6),
            } },
            .packet = "00000020e3c7e41d4cad18bf3feb7e5b2ee9239ef29102b52e4c99d7a1fa9061d123798f" ++
                "3c6ef9c8b6a94ed455e60a739cca85f9a3f23480e65285c9fba514cdbea9c3d9",
            .payload = long,
        },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const packet = try std.fmt.hexToBytes(&buffer, case.packet);
        for ([_]bool{ true, false }) |good| {
            if (!good) packet[9] ^= 1;
            var in: Io.Reader = .fixed(packet);
            var out: Io.Writer = .fixed("");
            var t: Transport = .initClient(testing.allocator, testing.io, &in, &out, "SSH-2.0-test");
            defer t.deinit();
            t.recv_cipher = case.cipher;
            t.recv_seq = 7;
            if (good)
                try testing.expectEqualStrings(case.payload, try t.read())
            else
                try testing.expectError(error.MacError, t.read());
        }
    }
}

test "no packet is sent or read under a key once its nonce would repeat" {
    var pipe_buffer: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&pipe_buffer);
    var dummy: Io.Reader = .fixed("");
    const key: keys.KeyPair = .fromSeed(@splat(1));
    var t: Transport = .init(testing.allocator, testing.io, &dummy, &out, key, "SSH-2.0-test");
    defer t.deinit();
    t.send_cipher = .{ .chacha = .{ .main = @splat(2), .header = @splat(3) } };
    t.recv_cipher = t.send_cipher;
    t.send_packets = std.math.maxInt(u32);
    t.recv_packets = std.math.maxInt(u32);
    try testing.expectError(error.ProtocolError, t.send("\x05hello"));
    try testing.expectError(error.ProtocolError, t.read());
    try testing.expectEqual(0, out.end);
}

test "a flipped bit fails the integrity check" {
    var pipe_buffer: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&pipe_buffer);
    var dummy: Io.Reader = .fixed("");
    const key: keys.KeyPair = .fromSeed(@splat(1));
    var sender: Transport = .init(testing.allocator, testing.io, &dummy, &out, key, "SSH-2.0-test");
    defer sender.deinit();
    sender.send_cipher = .{ .chacha = .{ .main = @splat(2), .header = @splat(3) } };
    try sender.send("\x05hello");
    pipe_buffer[10] ^= 1;
    var in: Io.Reader = .fixed(out.buffered());
    var receiver: Transport = .init(testing.allocator, testing.io, &in, &out, key, "SSH-2.0-test");
    defer receiver.deinit();
    receiver.recv_cipher = sender.send_cipher;
    try testing.expectError(error.MacError, receiver.read());
}

test "a packet longer than the reader's buffer" {
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var dummy: Io.Reader = .fixed("");
    const key: keys.KeyPair = .fromSeed(@splat(1));
    var sender: Transport = .init(gpa, testing.io, &dummy, &out.writer, key, "SSH-2.0-test");
    defer sender.deinit();
    sender.send_cipher = .{ .chacha = .{ .main = @splat(2), .header = @splat(3) } };
    const payload = try gpa.alloc(u8, 100 * 1024);
    defer gpa.free(payload);
    @memset(payload, 'x');
    payload[0] = msg.channel_data;
    try sender.send(payload);
    // The server's and client's readers buffer 64 KiB; packets may be 256 KiB.
    var source: Io.Reader = .fixed(out.written());
    var small: [4096]u8 = undefined;
    var limited = source.limited(.unlimited, &small);
    var receiver: Transport =
        .init(gpa, testing.io, &limited.interface, &out.writer, key, "SSH-2.0-test");
    defer receiver.deinit();
    receiver.recv_cipher = sender.send_cipher;
    try testing.expectEqualSlices(u8, payload, try receiver.read());
}

test "strict key exchange: nothing may come before the KEXINIT" {
    const gpa = testing.allocator;
    const key: keys.KeyPair = .fromSeed(@splat(1));
    var kexinit: wire.Builder = .init(gpa);
    defer kexinit.deinit();
    try kexinit.byte(msg.kexinit);
    try kexinit.raw(&@as([16]u8, @splat(0)));
    try kexinit.names(&.{ "curve25519-sha256", strict_client });
    try kexinit.names(&.{"ssh-ed25519"});
    for (0..2) |_| try kexinit.names(&ciphers);
    for (0..2) |_| try kexinit.names(&.{"hmac-sha2-256-etm@openssh.com"});
    for (0..2) |_| try kexinit.names(&.{"none"});
    for (0..2) |_| try kexinit.names(&.{});
    try kexinit.boolean(false);
    try kexinit.int(0);
    for ([_]bool{ false, true }) |ignore_first| {
        var peer: Io.Writer.Allocating = .init(gpa);
        defer peer.deinit();
        try peer.writer.writeAll("SSH-2.0-peer\r\n");
        var dummy: Io.Reader = .fixed("");
        var sender: Transport = .init(gpa, testing.io, &dummy, &peer.writer, key, "SSH-2.0-x");
        defer sender.deinit();
        if (ignore_first) try sender.send(&.{ msg.ignore, 0, 0, 0, 0 });
        try sender.send(kexinit.bytes());
        var in: Io.Reader = .fixed(peer.written());
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var server: Transport = .init(gpa, testing.io, &in, &out.writer, key, "SSH-2.0-test");
        defer server.deinit();
        // Without the IGNORE, the exchange goes on and finds the stream's end.
        try testing.expectError(
            if (ignore_first) error.ProtocolError else error.Disconnected,
            server.handshake(),
        );
    }
}

test "what is held while keys change is bounded" {
    var sink: Io.Writer.Discarding = .init(&.{});
    var dummy: Io.Reader = .fixed("");
    var t: Transport =
        .init(testing.allocator, testing.io, &dummy, &sink.writer, .fromSeed(@splat(1)), "SSH-2.0-test");
    defer t.deinit();
    t.exchanging = true;
    const piece: [64 * 1024]u8 = @splat('x');
    for (0..max_held / piece.len + 1) |_| {
        t.write(&piece) catch |err| return testing.expectEqual(error.ProtocolError, err);
    }
    return error.TestUnexpectedResult;
}

/// Whether a first exchange packet sent on a guess is the one agreed on: only if both sides like
/// the same method and the same host key best (RFC 4253, section 7). Another is dropped.
fn guessedRight(theirs: [2][]const u8, ours: [2][]const u8) bool {
    for (theirs, ours) |names, best| {
        var it = std.mem.splitScalar(u8, names, ',');
        if (!std.mem.eql(u8, it.first(), best)) return false;
    }
    return true;
}

test guessedRight {
    const ours = [_][]const u8{ "mlkem", "ssh-ed25519" };
    try std.testing.expect(guessedRight(.{ "mlkem,curve", "ssh-ed25519,rsa" }, ours));
    try std.testing.expect(!guessedRight(.{ "curve,mlkem", "ssh-ed25519" }, ours));
    try std.testing.expect(!guessedRight(.{ "mlkem", "rsa,ssh-ed25519" }, ours));
}

test "a server's key can be a security key's, untouched" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hash: [32]u8 = @splat(7);
    const other: [32]u8 = @splat(8);
    for (keys.SecurityKey.test_keys) |file| {
        const private: keys.PrivateKey =
            try .read(testing.allocator, file.private, "pw", null, arena);
        const key = private.securityKey().?;
        const host: keys.PublicKey = try .parse(key.blob);
        const name = host.algorithm();
        for (host_key_algorithms) |offered| {
            if (std.mem.eql(u8, offered, name)) break;
        } else return error.NotOffered;
        for (certificate.host_key_algorithms) |offered| {
            if (std.mem.eql(u8, certificate.withoutSuffix(offered) orelse "", name)) break;
        } else return error.NotOffered;
        var fake = try key.fakeFor();
        var channel: ctap.Channel = try .open(testing.io, fake.device());
        for ([_]u8{ 0, 1 }) |claims| {
            fake.claims = claims;
            const signature = try key.sign(arena, &channel, &hash, .{});
            try Transport.checkHost(host, name, signature, &hash);
            const wrong = Transport.checkHost(host, name, signature, &other);
            try testing.expectError(error.BadSignature, wrong);
        }
    }
}
