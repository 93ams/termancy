//! The server's side of TLS 1.3 (RFC 8446), which every browser since 2018 and curl speak: an
//! encrypted `reader` and `writer` over another pair, as std's client is.
//!
//! It takes X25519MLKEM768, which keeps what is said now from a quantum computer later, and X25519
//! from clients without it, with the three common suites, and has the client ask again
//! (HelloRetryRequest) when it guessed another group than the better one of the two. Left out, for
//! being weaker or for want of a need: TLS 1.2, resumption and early data (so there are no tickets
//! to keep secret), client certificates, and ALPN. A certificate is not chosen by name: there is
//! one.
//!
//! One task may read while another writes, as a WebSocket's do: reading never writes. That is
//! why what goes wrong is told to the client (an alert) during the handshake only, and why the
//! answer to a client that asks for new keys waits for the next thing written.

const std = @import("std");
const Identity = @import("Identity.zig");
const record = @import("record.zig");
const tls = std.crypto.tls;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const X25519 = std.crypto.dh.X25519;
const MlKem768 = std.crypto.kem.ml_kem.MLKem768;
const Suite = record.Suite;
const Keys = record.Keys;
const hkdfExpandLabel = tls.hkdfExpandLabel;

const Server = @This();

/// Encrypted, from the client.
input: *Reader,
/// Encrypted, to the client.
output: *Writer,
/// From the client.
reader: Reader,
/// To the client. Its `flush` flushes `output` too.
writer: Writer,
/// Set when `reader` fails for another reason than `input`.
read_err: ?Error = null,
/// What the client said was wrong, after `error.TlsAlert`.
alert: ?tls.Alert.Description = null,

read_keys: Keys,
write_keys: ?Keys = null,
/// What the bytes in `writer` are.
kind: tls.ContentType = .handshake,
/// Decrypted, in `input`'s buffer, and not read yet.
pending: []u8 = "",
/// The client said that nothing more comes.
is_closed: bool = false,
/// The client wants other keys here: they change with the next record.
owes_update: std.atomic.Value(bool) = .init(false),

/// What `input`'s buffer must have.
pub const min_input = tls.max_ciphertext_record_len;
/// What `output`'s buffer must have; with less than `min_input`, records are shorter.
pub const min_output = 256;
/// The longest first message a client may send: browsers' are below 2 KB.
const max_hello = 16 * 1024;
/// Records under one set of keys. AES-GCM is good for some 2^24.5 (RFC 8446, section 5.5).
const max_records = 1 << 24;

pub const Options = struct {
    /// Not copied: it must outlive the handshake.
    identity: *const Identity,
    /// For random numbers.
    io: Io,
    read_buffer: []u8,
    write_buffer: []u8,
};

pub const Error = error{
    /// The first bytes are not TLS: plain HTTP, say.
    NotTls,
    /// The client speaks TLS 1.2 or older only.
    TlsVersionTooOld,
    /// The client takes none of the suites, or neither group, or no signature of the certificate's
    /// key.
    TlsNothingInCommon,
    TlsAlert,
    TlsBadRecordMac,
    TlsConnectionTruncated,
    TlsDecodeError,
    TlsDecryptError,
    TlsIllegalParameter,
    TlsMissingExtension,
    TlsRecordOverflow,
    TlsUnexpectedMessage,
};

pub const InitError = Error || error{ ReadFailed, WriteFailed, InvalidKey };

/// Shakes hands. What `input` and `output` are must be given up on by the caller, if it takes
/// too long.
pub fn init(input: *Reader, output: *Writer, options: Options) InitError!Server {
    var s: Server = .over(input, output, options.read_buffer, options.write_buffer);
    s.shake(options) catch |err| {
        const what: tls.Alert.Description = switch (err) {
            error.NotTls, error.TlsAlert, error.TlsConnectionTruncated => return err,
            error.ReadFailed, error.WriteFailed => return err,
            error.TlsVersionTooOld => .protocol_version,
            error.TlsNothingInCommon => .handshake_failure,
            error.TlsBadRecordMac => .bad_record_mac,
            error.TlsDecodeError => .decode_error,
            error.TlsDecryptError => .decrypt_error,
            error.TlsIllegalParameter => .illegal_parameter,
            error.TlsMissingExtension => .missing_extension,
            error.TlsRecordOverflow => .record_overflow,
            error.TlsUnexpectedMessage => .unexpected_message,
            error.InvalidKey => .internal_error,
        };
        s.writer.end = 0;
        s.tell(.fatal, what) catch {};
        return err;
    };
    return s;
}

/// Before the handshake, without keys: for `init`, and for tests.
pub fn over(input: *Reader, output: *Writer, read_buffer: []u8, write_buffer: []u8) Server {
    std.debug.assert(input.buffer.len >= min_input and output.buffer.len >= min_output);
    return .{
        .input = input,
        .output = output,
        .reader = .{
            .buffer = read_buffer,
            .vtable = &.{ .stream = stream },
            .seek = 0,
            .end = 0,
        },
        .writer = .{
            .buffer = write_buffer,
            .vtable = &.{ .drain = drain, .flush = flush },
        },
        .read_keys = undefined,
    };
}

/// Says that nothing more comes, which tells the client that nothing is missing.
pub fn end(s: *Server) Writer.Error!void {
    try s.writer.flush();
    return s.tell(.warning, .close_notify);
}

fn tell(s: *Server, level: tls.Alert.Level, what: tls.Alert.Description) Writer.Error!void {
    const bytes = [2]u8{ @backingInt(level), @backingInt(what) };
    if (s.write_keys == null) try s.plain(.alert, &bytes) else {
        s.kind = .alert;
        try s.writer.writeAll(&bytes);
        try s.writer.flush();
    }
    return s.output.flush();
}

// The handshake.

/// What a ClientHello offers. The slices are the message's.
const Offer = struct {
    session: []const u8,
    suites: []const u8,
    signatures: []const u8 = "",
    is_1_3: bool = false,
    groups: std.EnumSet(Group) = .empty,
    shares: std.EnumArray(Group, ?[]const u8) = .initFill(null),

    /// The best that both take, whether its share came along or not.
    fn group(offer: *const Offer) ?Group {
        for (std.enums.values(Group)) |one| if (offer.groups.contains(one)) return one;
        return null;
    }

    /// `message` is a whole one, its header included.
    fn parse(message: []const u8) Error!Offer {
        var m: Cursor = .{ .rest = message[4..] };
        _ = try m.take(2 + 32); // the version of old, and the client's random
        var offer: Offer = .{ .session = try m.list(u8), .suites = try m.list(u16) };
        if (offer.session.len > 32 or offer.suites.len % 2 != 0) return error.TlsDecodeError;
        const compressions = try m.list(u8);
        // TLS 1.2 had none.
        if (m.rest.len == 0) return error.TlsVersionTooOld;
        var extensions: Cursor = .{ .rest = try m.list(u16) };
        if (m.rest.len > 0) return error.TlsDecodeError;
        const Known = enum(u16) {
            supported_groups = 10,
            signature_algorithms = 13,
            supported_versions = 43,
            key_share = 51,
        };
        var seen: std.EnumSet(Known) = .empty;
        while (extensions.rest.len > 0) {
            const known = std.enums.fromInt(Known, try extensions.int(u16));
            var x: Cursor = .{ .rest = try extensions.list(u16) };
            const kind = known orelse continue;
            if (seen.contains(kind)) return error.TlsIllegalParameter;
            seen.insert(kind);
            var values: Cursor = .{ .rest = switch (kind) {
                .supported_versions => try x.list(u8),
                else => try x.list(u16),
            } };
            if (x.rest.len > 0) return error.TlsDecodeError;
            switch (kind) {
                .signature_algorithms => offer.signatures = values.rest,
                .supported_versions => while (values.rest.len > 0) {
                    if (try values.int(u16) == 0x0304) offer.is_1_3 = true;
                },
                .supported_groups => while (values.rest.len > 0) {
                    const one = std.enums.fromInt(Group, try values.int(u16)) orelse continue;
                    offer.groups.insert(one);
                },
                .key_share => while (values.rest.len > 0) {
                    const number = try values.int(u16);
                    const share = try values.list(u16);
                    const one = std.enums.fromInt(Group, number) orelse continue;
                    if (share.len != one.shareLength() or offer.shares.get(one) != null)
                        return error.TlsIllegalParameter;
                    offer.shares.set(one, share);
                },
            }
        }
        if (!offer.is_1_3) return error.TlsVersionTooOld;
        if (!std.mem.eql(u8, compressions, "\x00")) return error.TlsIllegalParameter;
        for ([_]Known{ .supported_groups, .signature_algorithms, .key_share }) |needed|
            if (!seen.contains(needed)) return error.TlsMissingExtension;
        return offer;
    }

    /// The fastest here of those offered.
    fn suite(offer: *const Offer) ?Suite {
        const order: [3]Suite = if (std.crypto.core.aes.has_hardware_support)
            .{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 }
        else
            .{ .chacha20_poly1305_sha256, .aes_128_gcm_sha256, .aes_256_gcm_sha384 };
        for (order) |one| if (offer.has(one)) return one;
        return null;
    }

    fn has(offer: *const Offer, one: Suite) bool {
        for (0..offer.suites.len / 2) |i|
            if (std.mem.readInt(u16, offer.suites[i * 2 ..][0..2], .big) == @backingInt(one))
                return true;
        return false;
    }
};

/// The key exchanges, the best first.
const Group = enum(u16) {
    /// draft-ietf-tls-ecdhe-mlkem: ML-KEM's half before X25519's, in the shares and the secret.
    x25519_ml_kem768 = @backingInt(tls.NamedGroup.x25519_ml_kem768),
    x25519 = @backingInt(tls.NamedGroup.x25519),

    /// The client's.
    fn shareLength(group: Group) usize {
        return switch (group) {
            .x25519_ml_kem768 => MlKem768.PublicKey.encoded_length + X25519.public_length,
            .x25519 => X25519.public_length,
        };
    }

    const Agreed = struct {
        share_buffer: [max_share]u8,
        share_len: usize,
        secret_buffer: [MlKem768.shared_length + X25519.shared_length]u8,
        secret_len: usize,

        const max_share = MlKem768.ciphertext_length + X25519.public_length;

        fn share(a: *const Agreed) []const u8 {
            return a.share_buffer[0..a.share_len];
        }

        fn secret(a: *const Agreed) []const u8 {
            return a.secret_buffer[0..a.secret_len];
        }
    };

    /// The answer to the client's share, `theirs`, and the secret both then have. Wipe it.
    fn agree(group: Group, io: Io, theirs: []const u8) error{TlsIllegalParameter}!Agreed {
        var a: Agreed = undefined;
        errdefer std.crypto.secureZero(u8, &a.secret_buffer);
        var share: Writer = .fixed(&a.share_buffer);
        var secret: Writer = .fixed(&a.secret_buffer);
        const point = theirs[theirs.len - X25519.public_length ..][0..X25519.public_length];
        if (group == .x25519_ml_kem768) {
            const key = MlKem768.PublicKey.fromBytes(
                theirs[0..MlKem768.PublicKey.encoded_length],
            ) catch return error.TlsIllegalParameter;
            var sealed = key.encaps(io);
            defer std.crypto.secureZero(u8, &sealed.shared_secret);
            share.writeAll(&sealed.ciphertext) catch unreachable;
            secret.writeAll(&sealed.shared_secret) catch unreachable;
        }
        // Random, and new for each connection: whoever could guess the pair, could read all of it.
        var pair: X25519.KeyPair = .generate(io);
        defer std.crypto.secureZero(u8, &pair.secret_key);
        var x = X25519.scalarmult(pair.secret_key, point.*) catch return error.TlsIllegalParameter;
        defer std.crypto.secureZero(u8, &x);
        share.writeAll(&pair.public_key) catch unreachable;
        secret.writeAll(&x) catch unreachable;
        a.share_len = share.end;
        a.secret_len = secret.end;
        return a;
    }
};

const Cursor = struct {
    rest: []const u8,

    fn take(c: *Cursor, len: usize) error{TlsDecodeError}![]const u8 {
        if (c.rest.len < len) return error.TlsDecodeError;
        defer c.rest = c.rest[len..];
        return c.rest[0..len];
    }

    fn int(c: *Cursor, comptime T: type) error{TlsDecodeError}!T {
        const len = @sizeOf(T);
        return std.mem.readInt(T, (try c.take(len))[0..len], .big);
    }

    /// What follows its length, a `Len`.
    fn list(c: *Cursor, comptime Len: type) error{TlsDecodeError}![]const u8 {
        return c.take(try c.int(Len));
    }
};

fn shake(s: *Server, options: Options) InitError!void {
    var buffer: [max_hello]u8 = undefined;
    const hello = try s.readHello(&buffer, true);
    const offer: Offer = try .parse(hello);
    switch (offer.suite() orelse return error.TlsNothingInCommon) {
        inline else => |suite| return s.shakeWith(suite, offer, hello, &buffer, options),
    }
}

/// The next ClientHello, which may come in several records.
fn readHello(s: *Server, buffer: *[max_hello]u8, is_first: bool) InitError![]const u8 {
    var len: usize = 0;
    while (true) {
        const whole = s.takeRecord() catch |err| {
            const head = s.input.buffered();
            const is_tls = head.len == 0 or head[0] == @backingInt(tls.ContentType.handshake) or
                head[0] == @backingInt(tls.ContentType.alert);
            return if (is_first and len == 0 and !is_tls) error.NotTls else err;
        };
        const bytes = whole[5..];
        switch (@as(tls.ContentType, @fromBackingInt(whole[0]))) {
            .handshake => {},
            .alert => return s.alerted(bytes),
            .change_cipher_spec => {
                if (is_first or len > 0) return error.TlsUnexpectedMessage;
                try checkChange(bytes);
                continue;
            },
            else => return if (is_first and len == 0) error.NotTls else error.TlsUnexpectedMessage,
        }
        if (bytes.len == 0) return error.TlsUnexpectedMessage;
        if (bytes.len > buffer.len - len) return error.TlsRecordOverflow;
        @memcpy(buffer[len..][0..bytes.len], bytes);
        len += bytes.len;
        if (buffer[0] != @backingInt(tls.HandshakeType.client_hello)) return error.TlsUnexpectedMessage;
        if (len < 4) continue;
        const whole_len = 4 + @as(usize, std.mem.readInt(u24, buffer[1..4], .big));
        if (len == whole_len) return buffer[0..len];
        // Nothing follows it before our answer.
        if (len > whole_len) return error.TlsUnexpectedMessage;
        if (whole_len > buffer.len) return error.TlsRecordOverflow;
    }
}

fn shakeWith(
    s: *Server,
    comptime suite: Suite,
    first: Offer,
    first_hello: []const u8,
    buffer: *[max_hello]u8,
    options: Options,
) InitError!void {
    const Hash = suite.Hash();
    const Hkdf = suite.Hkdf();
    const h_len = Hash.digest_length;
    var transcript: Hash = .init(.{});
    var offer = first;
    var small: [max_server_hello]u8 = undefined;
    const group = offer.group() orelse return error.TlsNothingInCommon;
    const is_retry = offer.shares.get(group) == null;
    if (is_retry) {
        // In the transcript, a hash stands for the first hello.
        var digest: [h_len]u8 = undefined;
        Hash.hash(first_hello, &digest, .{});
        transcript.update(&.{ @backingInt(tls.HandshakeType.message_hash), 0, 0, h_len });
        transcript.update(&digest);
        const retry = serverHello(
            &small,
            suite,
            offer.session,
            &tls.hello_retry_request_sequence,
            group,
            null,
        );
        transcript.update(retry);
        try s.plain(.handshake, retry);
        try s.change();
        try s.output.flush();
        const second = try s.readHello(buffer, false);
        offer = try .parse(second);
        if (!offer.has(suite) or offer.shares.get(group) == null) return error.TlsIllegalParameter;
        transcript.update(second);
    } else transcript.update(first_hello);
    const identity = options.identity;
    const scheme = identity.schemeIn(offer.signatures) orelse return error.TlsNothingInCommon;

    var agreed = try group.agree(options.io, offer.shares.get(group).?);
    defer std.crypto.secureZero(u8, &agreed.secret_buffer);
    var random: [32]u8 = undefined;
    options.io.random(&random);
    const hello = serverHello(&small, suite, offer.session, &random, group, agreed.share());
    transcript.update(hello);
    try s.plain(.handshake, hello);
    // It means nothing in TLS 1.3, and makes boxes on the way that know only 1.2 let it pass.
    if (!is_retry) try s.change();

    const zeros: [h_len]u8 = @splat(0);
    const empty = tls.emptyHash(Hash);
    const early = Hkdf.extract("", &zeros);
    const salt = hkdfExpandLabel(Hkdf, early, "derived", &empty, h_len);
    const secret = Hkdf.extract(&salt, agreed.secret());
    const greeted = transcript.peek();
    const theirs = hkdfExpandLabel(Hkdf, secret, "c hs traffic", &greeted, h_len);
    const ours = hkdfExpandLabel(Hkdf, secret, "s hs traffic", &greeted, h_len);
    const master = Hkdf.extract(&hkdfExpandLabel(Hkdf, secret, "derived", &empty, h_len), &zeros);
    s.read_keys = .init(suite, theirs);
    s.write_keys = .init(suite, ours);

    try s.say(&transcript, &.{ @backingInt(tls.HandshakeType.encrypted_extensions), 0, 0, 2, 0, 0 });
    try sayCertificate(&s.writer, &transcript, identity.chain);
    try sayVerify(&s.writer, &transcript, options.io, identity, scheme, .server);
    const Hmac = std.crypto.auth.hmac.Hmac(Hash);
    const digest = transcript.peek();
    try s.say(&transcript, &.{ @backingInt(tls.HandshakeType.finished), 0, 0, h_len });
    try s.say(&transcript, &tls.hmac(Hmac, &digest, finishedKey(Hkdf, Hmac, ours)));
    try s.writer.flush();
    const finished = transcript.peek();
    s.write_keys = .init(suite, hkdfExpandLabel(Hkdf, master, "s ap traffic", &finished, h_len));

    // Only the client's Finished is missing.
    const expected = tls.hmac(Hmac, &finished, finishedKey(Hkdf, Hmac, theirs));
    var answer: [4 + h_len]u8 = undefined;
    var len: usize = 0;
    while (len < answer.len) {
        const whole = try s.takeRecord();
        if (whole[0] == @backingInt(tls.ContentType.change_cipher_spec)) {
            try checkChange(whole[5..]);
            continue;
        }
        // From before it had keys.
        if (whole[0] == @backingInt(tls.ContentType.alert)) return s.alerted(whole[5..]);
        const got = try s.read_keys.open(whole);
        if (got.kind == .alert) return s.alerted(got.bytes);
        if (got.kind != .handshake or got.bytes.len == 0 or got.bytes.len > answer.len - len)
            return error.TlsUnexpectedMessage;
        @memcpy(answer[len..][0..got.bytes.len], got.bytes);
        len += got.bytes.len;
    }
    if (!std.mem.eql(u8, answer[0..4], &.{ @backingInt(tls.HandshakeType.finished), 0, 0, h_len }))
        return error.TlsUnexpectedMessage;
    if (!std.crypto.timing_safe.eql([h_len]u8, answer[4..].*, expected))
        return error.TlsDecryptError;
    s.read_keys = .init(suite, hkdfExpandLabel(Hkdf, master, "c ap traffic", &finished, h_len));
    s.kind = .application_data;
}

fn finishedKey(comptime Hkdf: type, comptime Hmac: type, secret: [Hkdf.prk_length]u8) [Hmac.key_length]u8 {
    return hkdfExpandLabel(Hkdf, secret, "finished", "", Hmac.key_length);
}

/// With a client's session number of 32 bytes.
const max_server_hello = 128 + Group.Agreed.max_share;

/// A ServerHello, or without a `share`, the HelloRetryRequest that asks for one of `group`.
fn serverHello(
    buffer: *[max_server_hello]u8,
    suite: Suite,
    session: []const u8,
    random: *const [32]u8,
    group: Group,
    share: ?[]const u8,
) []const u8 {
    var w: Writer = .fixed(buffer);
    const shares: u16 = if (share) |s| @intCast(2 + 2 + s.len) else 2;
    const len: u16 = @intCast(2 + 32 + 1 + session.len + 2 + 1 + 2 + 6 + 4 + shares);
    w.writeAll(&.{ @backingInt(tls.HandshakeType.server_hello), 0 }) catch unreachable;
    w.writeInt(u16, len, .big) catch unreachable;
    w.writeAll(&.{ 3, 3 }) catch unreachable;
    w.writeAll(random) catch unreachable;
    w.writeByte(@intCast(session.len)) catch unreachable;
    w.writeAll(session) catch unreachable;
    w.writeInt(u16, @backingInt(suite), .big) catch unreachable;
    w.writeByte(0) catch unreachable;
    w.writeInt(u16, 6 + 4 + shares, .big) catch unreachable;
    w.writeAll(&.{ 0, @backingInt(tls.ExtensionType.supported_versions), 0, 2, 3, 4 }) catch unreachable;
    w.writeInt(u16, @backingInt(tls.ExtensionType.key_share), .big) catch unreachable;
    w.writeInt(u16, shares, .big) catch unreachable;
    w.writeInt(u16, @backingInt(group), .big) catch unreachable;
    if (share) |bytes| {
        w.writeInt(u16, @intCast(bytes.len), .big) catch unreachable;
        w.writeAll(bytes) catch unreachable;
    }
    return w.buffered();
}

/// Writes `bytes` of a message, and has them in the transcript.
fn say(s: *Server, transcript: anytype, bytes: []const u8) Writer.Error!void {
    transcript.update(bytes);
    return s.writer.writeAll(bytes);
}

/// The Certificate message. An empty `chain` is how a client says that it has none.
pub fn sayCertificate(w: *Writer, transcript: anytype, chain: []const []const u8) Writer.Error!void {
    var total: usize = 0;
    for (chain) |one| total += 3 + one.len + 2;
    var head: [8]u8 = undefined;
    head[0] = @backingInt(tls.HandshakeType.certificate);
    std.mem.writeInt(u24, head[1..4], @intCast(1 + 3 + total), .big);
    head[4] = 0; // no context
    std.mem.writeInt(u24, head[5..8], @intCast(total), .big);
    transcript.update(&head);
    try w.writeAll(&head);
    for (chain) |one| {
        const parts = [3][]const u8{ &tls.int(u24, @intCast(one.len)), one, &.{ 0, 0 } };
        for (parts) |part| {
            transcript.update(part);
            try w.writeAll(part);
        }
    }
}

/// The CertificateVerify message: that the certificate's holder says all that was said.
pub fn sayVerify(
    w: *Writer,
    transcript: anytype,
    io: Io,
    identity: *const Identity,
    scheme: tls.SignatureScheme,
    comptime side: enum { server, client },
) (Writer.Error || error{InvalidKey})!void {
    const digest = transcript.peek();
    const purpose = @as([64]u8, @splat(' ')) ++ "TLS 1.3, " ++ @tagName(side) ++ " CertificateVerify\x00";
    var buffer: [Identity.max_signature]u8 = undefined;
    const signature = try identity.sign(io, &.{ purpose, &digest }, &buffer);
    var head: [8]u8 = undefined;
    head[0] = @backingInt(tls.HandshakeType.certificate_verify);
    std.mem.writeInt(u24, head[1..4], @intCast(4 + signature.len), .big);
    std.mem.writeInt(u16, head[4..6], @backingInt(scheme), .big);
    std.mem.writeInt(u16, head[6..8], @intCast(signature.len), .big);
    for ([2][]const u8{ &head, signature }) |part| {
        transcript.update(part);
        try w.writeAll(part);
    }
}

fn change(s: *Server) Writer.Error!void {
    return s.plain(.change_cipher_spec, &.{1});
}

fn checkChange(bytes: []const u8) error{TlsUnexpectedMessage}!void {
    if (!std.mem.eql(u8, bytes, &.{1})) return error.TlsUnexpectedMessage;
}

/// A record that is not encrypted.
fn plain(s: *Server, kind: tls.ContentType, bytes: []const u8) Writer.Error!void {
    try s.output.writeAll(&.{ @backingInt(kind), 3, 3 });
    try s.output.writeInt(u16, @intCast(bytes.len), .big);
    return s.output.writeAll(bytes);
}

// Reading.

/// The next record, header included, still encrypted. Whoever is stopped while it waits, has
/// lost nothing.
fn takeRecord(s: *Server) (Error || error{ReadFailed})![]u8 {
    const header = s.input.peek(5) catch |err| return cut(err);
    if (header[1] != 3) return error.TlsDecodeError;
    const len = std.mem.readInt(u16, header[3..5], .big);
    if (len > tls.max_ciphertext_len) return error.TlsRecordOverflow;
    return s.input.take(5 + @as(usize, len)) catch |err| return cut(err);
}

fn cut(err: Reader.Error) error{ TlsConnectionTruncated, ReadFailed } {
    return switch (err) {
        error.EndOfStream => error.TlsConnectionTruncated,
        error.ReadFailed => |e| e,
    };
}

fn alerted(s: *Server, bytes: []const u8) error{ TlsAlert, TlsDecodeError } {
    if (bytes.len != 2) return error.TlsDecodeError;
    s.alert = @fromBackingInt(bytes[1]);
    return error.TlsAlert;
}

fn stream(r: *Reader, w: *Writer, limit: Io.Limit) Reader.StreamError!usize {
    const s: *Server = @alignCast(@fieldParentPtr("reader", r));
    while (s.pending.len == 0) {
        if (s.is_closed) return error.EndOfStream;
        // What was wrong stays wrong.
        if (s.read_err != null) return error.ReadFailed;
        s.advance() catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            else => |e| {
                s.read_err = e;
                return error.ReadFailed;
            },
        };
    }
    const n = try w.write(limit.slice(s.pending));
    s.pending = s.pending[n..];
    return n;
}

/// Reads one record and does what it says.
fn advance(s: *Server) (Error || error{ReadFailed})!void {
    const got = try s.read_keys.open(try s.takeRecord());
    switch (got.kind) {
        .application_data => s.pending = got.bytes,
        .alert => {
            const err = s.alerted(got.bytes);
            if (err != error.TlsAlert) return err;
            switch (s.alert.?) {
                .close_notify => s.is_closed = true,
                .user_canceled => {},
                else => return err,
            }
        },
        .handshake => {
            // Nothing else may come, and nothing under the old keys after it.
            const update = [_]u8{ @backingInt(tls.HandshakeType.key_update), 0, 0, 1 };
            if (got.bytes.len != 5 or !std.mem.eql(u8, got.bytes[0..4], &update))
                return error.TlsUnexpectedMessage;
            if (got.bytes[4] > 1) return error.TlsIllegalParameter;
            s.read_keys.update();
            if (got.bytes[4] == 1) s.owes_update.store(true, .release);
        },
        else => return error.TlsUnexpectedMessage,
    }
}

// Writing.

/// Makes one record of as much as fits.
fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    const s: *Server = @alignCast(@fieldParentPtr("writer", w));
    const keys = &s.write_keys.?;
    if (s.kind == .application_data and
        (s.owes_update.swap(false, .acq_rel) or keys.seq >= max_records))
    {
        const buffer = try s.output.writableSliceGreedy(5 + record.overhead);
        buffer[5..10].* = .{ @backingInt(tls.HandshakeType.key_update), 0, 0, 1, 0 };
        s.output.advance(keys.seal(buffer, 5, .handshake));
        keys.update();
    }
    const buffer = try s.output.writableSliceGreedy(min_output);
    const room = buffer[5..][0..@min(record.max_content, buffer.len - record.overhead)];
    var content: Writer = .fixed(room);
    // Until it is full.
    fill: {
        content.writeAll(w.buffered()) catch break :fill;
        for (data[0 .. data.len - 1]) |bytes| content.writeAll(bytes) catch break :fill;
        for (0..splat) |_| content.writeAll(data[data.len - 1]) catch break :fill;
    }
    if (content.end > 0) s.output.advance(keys.seal(buffer, content.end, s.kind));
    return w.consume(content.end);
}

fn flush(w: *Writer) Writer.Error!void {
    const s: *Server = @alignCast(@fieldParentPtr("writer", w));
    while (w.end > 0) _ = try drain(w, &.{""}, 1);
    return s.output.flush();
}
