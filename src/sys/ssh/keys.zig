//! SSH keys: public keys as the protocol sends them (blobs) and as files write them
//! (`ssh-ed25519 AAAA... comment`), their SHA-256 fingerprints, signatures checked for
//! Ed25519, ECDSA (P-256 and P-384), RSA (SHA-256 and SHA-512), and ML-DSA-44 with Ed25519,
//! which quantum computers do not forge, and those that security keys make (`sk-`: PROTOCOL.u2f)
//! with Ed25519 and P-256; `authorized_keys` files;
//! Ed25519 key pairs, generated, signed with, and kept in OpenSSH's private key format
//! (optionally under a passphrase: bcrypt-pbkdf and AES-256-CTR, as `ssh-keygen` does); and
//! private keys of every kind above read from that format, under each cipher of `ssh-keygen -Z`
//! but 3DES and AES-192, to log in with (`PrivateKey`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const wire = @import("wire.zig");
const Ed25519 = std.crypto.sign.Ed25519;
const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const EcdsaP384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;
const rsa = std.crypto.Certificate.rsa;
const Rsa = @import("../security/Rsa.zig");
const secure = @import("../security/secure.zig");
pub const MldsaEd25519 = @import("MldsaEd25519.zig");
pub const SecurityKey = @import("SecurityKey.zig");
const base64 = std.base64.standard;

pub const Error = error{ InvalidKey, UnsupportedKey, BadSignature } || wire.Error;

/// The most bcrypt rounds taken from an encrypted key (`ssh-keygen -a`, 16 or 24 by default): a
/// file that claims billions would hold up its reader for years.
pub const max_rounds = 1024;

/// What a security key says in a signature of whoever used it, and what is asked of them. Other
/// keys say nothing: they pass where a touch is asked for, and not where more is.
pub const UserCheck = struct {
    /// Somebody touched it.
    touch: bool = true,
    /// It recognized them, by a PIN or a fingerprint.
    verified: bool = false,
};

/// A public key, as its wire form (the blob); borrowed, not owned.
pub const PublicKey = struct {
    blob: []const u8,
    kind: Kind,

    /// Room for the longest blob signatures are checked for: `ssh-mldsa44-ed25519`'s.
    pub const max_blob = 1400;

    pub const Kind = enum {
        ed25519,
        ecdsa_p256,
        ecdsa_p384,
        rsa,
        mldsa44_ed25519,
        /// Those of security keys, whose blobs also name an application (`ssh:`).
        sk_ed25519,
        sk_ecdsa_p256,
    };

    /// The key in `blob`, checked enough to know its kind; other kinds are unsupported. Only the
    /// one encoding every key has is taken, so that `eql` and lists of blobs (of revoked keys)
    /// cannot be got around with another.
    pub fn parse(blob: []const u8) Error!PublicKey {
        var r: wire.Reader = .init(blob);
        const name = try r.string();
        const kind: Kind = if (std.mem.eql(u8, name, "ssh-ed25519")) kind: {
            if ((try r.string()).len != 32) return error.InvalidKey;
            break :kind .ed25519;
        } else if (std.mem.eql(u8, name, "ecdsa-sha2-nistp256")) kind: {
            if (!std.mem.eql(u8, try r.string(), "nistp256")) return error.InvalidKey;
            try checkPoint(EcdsaP256, try r.string());
            break :kind .ecdsa_p256;
        } else if (std.mem.eql(u8, name, "ecdsa-sha2-nistp384")) kind: {
            if (!std.mem.eql(u8, try r.string(), "nistp384")) return error.InvalidKey;
            try checkPoint(EcdsaP384, try r.string());
            break :kind .ecdsa_p384;
        } else if (std.mem.eql(u8, name, "ssh-rsa")) kind: {
            for (0..2) |_| {
                const start = r.index;
                const magnitude = try r.mpint();
                const pad = magnitude.len > 0 and magnitude[0] & 0x80 != 0;
                if (r.index - start != 4 + magnitude.len + @intFromBool(pad))
                    return error.InvalidKey;
            }
            break :kind .rsa;
        } else if (std.mem.eql(u8, name, MldsaEd25519.name)) kind: {
            if ((try r.string()).len != MldsaEd25519.public_length) return error.InvalidKey;
            break :kind .mldsa44_ed25519;
        } else if (std.mem.eql(u8, name, SecurityKey.ed25519_name)) kind: {
            if ((try r.string()).len != 32) return error.InvalidKey;
            _ = try r.string();
            break :kind .sk_ed25519;
        } else if (std.mem.eql(u8, name, SecurityKey.ecdsa_name)) kind: {
            if (!std.mem.eql(u8, try r.string(), "nistp256")) return error.InvalidKey;
            try checkPoint(EcdsaP256, try r.string());
            _ = try r.string();
            break :kind .sk_ecdsa_p256;
        } else return error.UnsupportedKey;
        if (!r.done()) return error.InvalidKey;
        return .{ .blob = blob, .kind = kind };
    }

    fn checkPoint(comptime Ecdsa: type, sec1: []const u8) Error!void {
        // Not the compressed form.
        if (sec1.len != Ecdsa.PublicKey.uncompressed_sec1_encoded_length) return error.InvalidKey;
        _ = Ecdsa.PublicKey.fromSec1(sec1) catch return error.InvalidKey;
    }

    /// The key's type name, as files write it.
    pub fn algorithm(key: PublicKey) []const u8 {
        return switch (key.kind) {
            .ed25519 => "ssh-ed25519",
            .ecdsa_p256 => "ecdsa-sha2-nistp256",
            .ecdsa_p384 => "ecdsa-sha2-nistp384",
            .rsa => "ssh-rsa",
            .mldsa44_ed25519 => MldsaEd25519.name,
            .sk_ed25519 => SecurityKey.ed25519_name,
            .sk_ecdsa_p256 => SecurityKey.ecdsa_name,
        };
    }

    /// Whether a security key holds the private half.
    pub fn isSecurityKey(key: PublicKey) bool {
        return key.kind == .sk_ed25519 or key.kind == .sk_ecdsa_p256;
    }

    pub fn eql(a: PublicKey, b: PublicKey) bool {
        return std.mem.eql(u8, a.blob, b.blob);
    }

    /// Whether this key accepts signatures made with `algorithm` (RSA keys sign as
    /// `rsa-sha2-256` or `rsa-sha2-512`; SHA-1 `ssh-rsa` signatures are refused).
    pub fn signsAs(key: PublicKey, sig_algorithm: []const u8) bool {
        return switch (key.kind) {
            .rsa => std.mem.eql(u8, sig_algorithm, "rsa-sha2-256") or
                std.mem.eql(u8, sig_algorithm, "rsa-sha2-512"),
            else => std.mem.eql(u8, sig_algorithm, key.algorithm()),
        };
    }

    /// `verify`, and that the signature was made with `sig_algorithm`, the one agreed on: an RSA
    /// key has several.
    pub fn verifyAs(
        key: PublicKey,
        sig_algorithm: []const u8,
        signature: []const u8,
        data: []const u8,
    ) Error!void {
        return key.verifyWith(sig_algorithm, signature, data, .{});
    }

    /// `verifyAs`, a security key's signature being good only if it says what `user` asks.
    pub fn verifyWith(
        key: PublicKey,
        sig_algorithm: []const u8,
        signature: []const u8,
        data: []const u8,
        user: UserCheck,
    ) Error!void {
        var sig: wire.Reader = .init(signature);
        if (!std.mem.eql(u8, try sig.string(), sig_algorithm)) return error.BadSignature;
        const says = try key.check(signature, data);
        if (user.touch and !says.touch or user.verified and !says.verified)
            return error.BadSignature;
    }

    /// Checks `signature` (its wire form: the algorithm, then the signature) over `data`; one of
    /// a security key that nobody touched is refused.
    pub fn verify(key: PublicKey, signature: []const u8, data: []const u8) Error!void {
        if (!(try key.check(signature, data)).touch) return error.BadSignature;
    }

    /// Checks `signature` over `data`; what it says of the user is for the caller to look at.
    fn check(key: PublicKey, signature: []const u8, data: []const u8) Error!UserCheck {
        var sig: wire.Reader = .init(signature);
        const sig_algorithm = try sig.string();
        if (!key.signsAs(sig_algorithm)) return error.BadSignature;
        const sig_bytes = try sig.string();
        var says: UserCheck = .{};
        var message = data;
        var signed: [SecurityKey.signed_length]u8 = undefined;
        if (key.isSecurityKey()) {
            const answer = (try sig.take(SecurityKey.answer_length))[0..SecurityKey.answer_length];
            says = SecurityKey.userCheck(answer[0]);
            signed = SecurityKey.signedData(key.application().?, answer, data);
            message = &signed;
        }
        if (!sig.done()) return error.BadSignature;
        try key.verifyBytes(sig_algorithm, sig_bytes, message);
        return says;
    }

    /// The application a security key made its key for: the last field of the blob.
    pub fn application(key: PublicKey) ?[]const u8 {
        if (!key.isSecurityKey()) return null;
        var k: wire.Reader = .init(key.blob);
        var last: []const u8 = "";
        while (!k.done()) last = k.string() catch return null;
        return last;
    }

    fn verifyBytes(
        key: PublicKey,
        sig_algorithm: []const u8,
        sig_bytes: []const u8,
        data: []const u8,
    ) Error!void {
        var k: wire.Reader = .init(key.blob);
        _ = try k.string();
        switch (key.kind) {
            .ed25519, .sk_ed25519 => {
                const public = Ed25519.PublicKey.fromBytes((try k.string())[0..32].*) catch
                    return error.InvalidKey;
                if (sig_bytes.len != 64) return error.BadSignature;
                const s: Ed25519.Signature = .fromBytes(sig_bytes[0..64].*);
                s.verify(data, public) catch return error.BadSignature;
            },
            .ecdsa_p256, .sk_ecdsa_p256 => try verifyEcdsa(EcdsaP256, &k, sig_bytes, data),
            .ecdsa_p384 => try verifyEcdsa(EcdsaP384, &k, sig_bytes, data),
            .rsa => {
                const e = try k.mpint();
                const n = try k.mpint();
                if (std.mem.eql(u8, sig_algorithm, "rsa-sha2-512"))
                    try Rsa.verifyPkcs1(std.crypto.hash.sha2.Sha512, n, e, sig_bytes, data)
                else
                    try Rsa.verifyPkcs1(Sha256, n, e, sig_bytes, data);
            },
            .mldsa44_ed25519 => {
                const length = MldsaEd25519.signature_length;
                if (sig_bytes.len != length) return error.BadSignature;
                const public = (try k.string())[0..MldsaEd25519.public_length];
                try MldsaEd25519.verify(public, sig_bytes[0..length], data);
            },
        }
    }

    /// `k` is at the curve's name.
    fn verifyEcdsa(
        comptime Ecdsa: type,
        k: *wire.Reader,
        signature: []const u8,
        data: []const u8,
    ) Error!void {
        _ = try k.string();
        const public = Ecdsa.PublicKey.fromSec1(try k.string()) catch return error.InvalidKey;
        const half = Ecdsa.Curve.scalar.encoded_length;
        var parts: wire.Reader = .init(signature);
        var raw: [2 * half]u8 = @splat(0);
        const r_part = try parts.mpint();
        const s_part = try parts.mpint();
        if (!parts.done() or r_part.len > half or s_part.len > half) return error.BadSignature;
        @memcpy(raw[half - r_part.len .. half], r_part);
        @memcpy(raw[2 * half - s_part.len ..], s_part);
        const s: Ecdsa.Signature = .fromBytes(raw);
        s.verify(data, public) catch return error.BadSignature;
    }

    /// `SHA256:` and the key's SHA-256 hash in unpadded base64, as `ssh-keygen -l` shows.
    pub fn fingerprint(key: PublicKey, buffer: *[50]u8) []const u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(key.blob, &digest, .{});
        @memcpy(buffer[0..7], "SHA256:");
        const encoded = std.base64.standard_no_pad.Encoder.encode(buffer[7..], &digest);
        return buffer[0 .. 7 + encoded.len];
    }

    /// Writes the key as a line of `authorized_keys`: its type, the blob in base64, and
    /// the comment when there is one (no newline).
    pub fn writeLine(key: PublicKey, w: *Writer, comment: []const u8) Writer.Error!void {
        try w.print("{s} ", .{key.algorithm()});
        try base64.Encoder.encodeWriter(w, key.blob);
        if (comment.len > 0) try w.print(" {s}", .{comment});
    }
};

/// One line of an `authorized_keys` file.
pub const Authorized = struct {
    key: PublicKey,
    comment: []const u8,
    /// The options before the key (`from="..."`, `command="..."`, `restrict`), unparsed.
    options: []const u8,

    /// What the options ask of whoever uses the key, if it is a security key's
    /// (`no-touch-required`, `verify-required`), for `Server.Config.user_check`; null if there
    /// are other options, which this does not know: such a key must not simply be let in.
    pub fn userCheck(a: *const Authorized) ?UserCheck {
        var asked: UserCheck = .{};
        if (a.options.len == 0) return asked;
        var it = std.mem.splitScalar(u8, a.options, ',');
        while (it.next()) |option| {
            if (std.ascii.eqlIgnoreCase(option, "no-touch-required"))
                asked.touch = false
            else if (std.ascii.eqlIgnoreCase(option, "verify-required"))
                asked.verified = true
            else
                return null;
        }
        return asked;
    }
};

/// The keys in an `authorized_keys` file (or a single public key file); blank lines,
/// comments, and keys of unsupported types are skipped. Blobs are allocated in `arena`.
pub fn parseAuthorizedKeys(arena: Allocator, text: []const u8) Allocator.Error![]Authorized {
    var list: std.ArrayList(Authorized) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (try parseLine(arena, line)) |entry| try list.append(arena, entry);
    }
    return list.items;
}

/// A public key line: `[options] type base64 [comment]`; null when it holds no supported
/// key.
pub fn parseLine(arena: Allocator, line: []const u8) Allocator.Error!?Authorized {
    // The key type is the first field that names one; options (which may hold quoted
    // spaces) come before it.
    var i: usize = 0;
    var options_end: usize = 0;
    while (i < line.len) {
        // Tabs separate fields too; a field that stopped at one must not stop the scan.
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        const start = i;
        var quoted = false;
        while (i < line.len and (quoted or (line[i] != ' ' and line[i] != '\t'))) : (i += 1) {
            if (line[i] == '"') quoted = !quoted;
        }
        const field = line[start..i];
        if (isKeyType(field)) {
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            const data_start = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            const data = line[data_start..i];
            const size = base64.Decoder.calcSizeForSlice(data) catch return null;
            const blob = try arena.alloc(u8, size);
            base64.Decoder.decode(blob, data) catch return null;
            const key = PublicKey.parse(blob) catch return null;
            if (!std.mem.eql(u8, key.algorithm(), field)) return null;
            return .{
                .key = key,
                .comment = std.mem.trim(u8, line[i..], " \t"),
                .options = std.mem.trim(u8, line[0..options_end], " "),
            };
        }
        options_end = i;
    }
    return null;
}

fn isKeyType(field: []const u8) bool {
    return std.mem.startsWith(u8, field, "ssh-") or std.mem.startsWith(u8, field, "ecdsa-sha2-") or
        std.mem.startsWith(u8, field, "sk-");
}

/// An Ed25519 key pair: host keys, and the keys `termancy ssh keygen` makes.
pub const KeyPair = struct {
    inner: Ed25519.KeyPair,

    pub fn generate(io: Io) KeyPair {
        return .{ .inner = secure.scrubbed(Ed25519.KeyPair.generate, .{io}) };
    }

    /// The key pair a 32-byte seed makes (the same seed, the same keys).
    pub fn fromSeed(bytes: [32]u8) KeyPair {
        return .{ .inner = Ed25519.KeyPair.generateDeterministic(bytes) catch unreachable };
    }

    pub fn seed(kp: KeyPair) [32]u8 {
        return kp.inner.secret_key.seed();
    }

    /// The public key's blob.
    pub fn publicBlob(kp: KeyPair) [51]u8 {
        var out: [51]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], 11, .big);
        @memcpy(out[4..15], "ssh-ed25519");
        std.mem.writeInt(u32, out[15..19], 32, .big);
        @memcpy(out[19..51], &kp.inner.public_key.toBytes());
        return out;
    }

    /// Signs `data`; the signature's wire form.
    pub fn sign(kp: KeyPair, data: []const u8) [83]u8 {
        const s = secure.scrubbed(Ed25519.KeyPair.sign, .{ kp.inner, data, null }) catch
            unreachable;
        var out: [83]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], 11, .big);
        @memcpy(out[4..15], "ssh-ed25519");
        std.mem.writeInt(u32, out[15..19], 64, .big);
        @memcpy(out[19..83], &s.toBytes());
        return out;
    }

    /// Writes the private key in OpenSSH's format (`-----BEGIN OPENSSH PRIVATE KEY-----`),
    /// encrypted under `passphrase` when it is not empty (bcrypt-pbkdf with `rounds`, and
    /// AES-256-CTR).
    pub fn writePrivate(
        kp: KeyPair,
        gpa: Allocator,
        io: Io,
        w: *Writer,
        comment: []const u8,
        passphrase: []const u8,
        rounds: u32,
    ) (Writer.Error || Allocator.Error)!void {
        const blob = kp.publicBlob();
        const secret = &kp.inner.secret_key.toBytes();
        return writeFile(gpa, io, w, &blob, secret, comment, passphrase, rounds);
    }

    pub const ReadError = PrivateKey.ReadError;

    /// Reads an Ed25519 private key as `PrivateKey.read` does; other kinds are unsupported.
    pub fn readPrivate(
        gpa: Allocator,
        text: []const u8,
        passphrase: []const u8,
        comment: ?*[]const u8,
        arena: Allocator,
    ) ReadError!KeyPair {
        return switch (try PrivateKey.read(gpa, text, passphrase, comment, arena)) {
            .ed25519 => |kp| kp,
            else => error.UnsupportedKey,
        };
    }
};

/// Writes a private key as `KeyPair.writePrivate` says: what follows its type, the public key's
/// `blob` and `secret`, is laid out alike for the kinds that come here.
fn writeFile(
    gpa: Allocator,
    io: Io,
    w: *Writer,
    blob: []const u8,
    secret: []const u8,
    comment: []const u8,
    passphrase: []const u8,
    rounds: u32,
) (Writer.Error || Allocator.Error)!void {
    const encrypted = passphrase.len > 0;
    var salt: [16]u8 = undefined;
    if (encrypted) io.random(&salt);
    var check: [4]u8 = undefined;
    io.random(&check);

    var private: wire.Builder = .init(gpa);
    defer {
        std.crypto.secureZero(u8, private.list.allocatedSlice());
        private.deinit();
    }
    // Whole at once: a list that grew would leave copies of the key behind.
    try private.list.ensureTotalCapacity(gpa, blob.len + secret.len + comment.len + 64);
    try private.raw(&check);
    try private.raw(&check);
    try private.raw(blob);
    try private.string(secret);
    try private.string(comment);
    const block: usize = if (encrypted) 16 else 8;
    var pad: u8 = 1;
    while (private.bytes().len % block != 0) : (pad += 1) try private.byte(pad);
    if (encrypted) {
        var key_iv: [48]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_iv);
        std.crypto.pwhash.bcrypt.opensshKdf(passphrase, &salt, &key_iv, rounds) catch
            unreachable;
        aesCtr(std.crypto.core.aes.Aes256, &key_iv, private.list.items);
    }

    var whole: wire.Builder = .init(gpa);
    defer {
        std.crypto.secureZero(u8, whole.list.allocatedSlice());
        whole.deinit();
    }
    try whole.list.ensureTotalCapacity(gpa, blob.len + private.bytes().len + 128);
    try whole.raw("openssh-key-v1\x00");
    try whole.string(if (encrypted) "aes256-ctr" else "none");
    try whole.string(if (encrypted) "bcrypt" else "none");
    if (encrypted) {
        var kdf: wire.Builder = .init(gpa);
        defer kdf.deinit();
        try kdf.string(&salt);
        try kdf.int(rounds);
        try whole.string(kdf.bytes());
    } else try whole.string("");
    try whole.int(1);
    try whole.string(blob);
    try whole.string(private.bytes());

    const encoded = try gpa.alloc(u8, base64.Encoder.calcSize(whole.bytes().len));
    defer {
        std.crypto.secureZero(u8, encoded);
        gpa.free(encoded);
    }
    _ = base64.Encoder.encode(encoded, whole.bytes());
    try w.writeAll("-----BEGIN OPENSSH PRIVATE KEY-----\n");
    var i: usize = 0;
    while (i < encoded.len) : (i += 70)
        try w.print("{s}\n", .{encoded[i..@min(encoded.len, i + 70)]});
    try w.writeAll("-----END OPENSSH PRIVATE KEY-----\n");
}

/// A private key of any kind `PublicKey` checks, to log in with (`Client.Config.identity`). Of a
/// security key's there is only what the security key needs to find it.
pub const PrivateKey = union(PublicKey.Kind) {
    ed25519: KeyPair,
    ecdsa_p256: EcdsaP256.KeyPair,
    ecdsa_p384: EcdsaP384.KeyPair,
    rsa: Rsa,
    mldsa44_ed25519: MldsaEd25519,
    sk_ed25519: SecurityKey,
    sk_ecdsa_p256: SecurityKey,

    /// Overwrites the key.
    pub fn wipe(key: *PrivateKey) void {
        std.crypto.secureZero(u8, std.mem.asBytes(key));
    }

    /// What a security key needs to sign, if one holds the key.
    pub fn securityKey(key: *const PrivateKey) ?*const SecurityKey {
        return switch (key.*) {
            .sk_ed25519, .sk_ecdsa_p256 => |*k| k,
            else => null,
        };
    }

    /// The public key's blob, in `gpa`.
    pub fn publicBlob(key: *const PrivateKey, gpa: Allocator) Allocator.Error![]u8 {
        var b: wire.Builder = .init(gpa);
        errdefer b.deinit();
        switch (key.*) {
            .ed25519 => |kp| try b.raw(&kp.publicBlob()),
            inline .ecdsa_p256, .ecdsa_p384 => |*kp, kind| {
                const curve = if (kind == .ecdsa_p256) "nistp256" else "nistp384";
                try b.string("ecdsa-sha2-" ++ curve);
                try b.string(curve);
                try b.string(&kp.public_key.toUncompressedSec1());
            },
            .rsa => |*k| {
                try b.string("ssh-rsa");
                try b.mpint(&k.e);
                try b.mpint(k.n[0..k.len]);
            },
            .mldsa44_ed25519 => |*k| {
                try b.string(MldsaEd25519.name);
                try b.string(&k.public);
            },
            .sk_ed25519, .sk_ecdsa_p256 => |*k| try b.raw(k.blob),
        }
        return b.list.toOwnedSlice(gpa);
    }

    /// Signs `data`; the signature's wire form, in `gpa`. `algorithm` is one the key signs
    /// with (`PublicKey.signsAs`): `rsa-sha2-256` or `rsa-sha2-512` for RSA, the key's type
    /// for the others. The signature is checked with the public key before it is returned,
    /// so that a key file whose halves do not match, or a faulty computation, is
    /// error.BadSignature rather than something the other side sees. A security key signs with
    /// `SecurityKey.sign` instead: here its keys are error.UnsupportedKey.
    pub fn sign(
        key: *const PrivateKey,
        gpa: Allocator,
        algorithm: []const u8,
        data: []const u8,
    ) (Error || Allocator.Error)![]u8 {
        return secure.scrubbed(signNow, .{ key, gpa, algorithm, data });
    }

    fn signNow(
        key: *const PrivateKey,
        gpa: Allocator,
        algorithm: []const u8,
        data: []const u8,
    ) (Error || Allocator.Error)![]u8 {
        const blob = try key.publicBlob(gpa);
        defer gpa.free(blob);
        const public: PublicKey = try .parse(blob);
        if (!public.signsAs(algorithm)) return error.UnsupportedKey;
        var b: wire.Builder = .init(gpa);
        errdefer b.deinit();
        try b.string(algorithm);
        switch (key.*) {
            .ed25519 => |kp| {
                b.list.clearRetainingCapacity();
                try b.raw(&kp.sign(data));
            },
            inline .ecdsa_p256, .ecdsa_p384 => |*kp| {
                const s = (kp.sign(data, null) catch return error.InvalidKey).toBytes();
                var parts: wire.Builder = .init(gpa);
                defer parts.deinit();
                try parts.mpint(s[0 .. s.len / 2]);
                try parts.mpint(s[s.len / 2 ..]);
                try b.string(parts.bytes());
            },
            .rsa => |*k| {
                var out: [Rsa.max_len]u8 = undefined;
                try b.string(if (std.mem.eql(u8, algorithm, "rsa-sha2-512"))
                    try k.signPkcs1(Sha512, data, &out)
                else
                    try k.signPkcs1(Sha256, data, &out));
            },
            .mldsa44_ed25519 => |*k| try b.string(&try k.sign(data)),
            .sk_ed25519, .sk_ecdsa_p256 => return error.UnsupportedKey,
        }
        try public.verify(b.bytes(), data);
        return b.list.toOwnedSlice(gpa);
    }

    /// `KeyPair.writePrivate`, for the kinds made here: Ed25519, and ML-DSA-44 with it; others are
    /// unsupported.
    pub fn writePrivate(
        key: *const PrivateKey,
        gpa: Allocator,
        io: Io,
        w: *Writer,
        comment: []const u8,
        passphrase: []const u8,
        rounds: u32,
    ) (Writer.Error || Allocator.Error || error{UnsupportedKey})!void {
        switch (key.*) {
            .ed25519 => |kp| return kp.writePrivate(gpa, io, w, comment, passphrase, rounds),
            .mldsa44_ed25519 => |*k| {
                const blob = try key.publicBlob(gpa);
                defer gpa.free(blob);
                return writeFile(gpa, io, w, blob, &k.seed, comment, passphrase, rounds);
            },
            else => return error.UnsupportedKey,
        }
    }

    pub const ReadError = error{ InvalidKey, UnsupportedKey, WrongPassphrase, PassphraseNeeded } ||
        Allocator.Error;

    /// Reads a private key in OpenSSH's format, decrypting it with `passphrase` when it is
    /// encrypted. The comment, when wanted, is copied into `arena`, and so are the parts of a
    /// `SecurityKey`.
    pub fn read(
        gpa: Allocator,
        text: []const u8,
        passphrase: []const u8,
        comment: ?*[]const u8,
        arena: Allocator,
    ) ReadError!PrivateKey {
        return readWithin(gpa, text, passphrase, comment, arena, max_rounds);
    }

    /// `read`, for whom `max_rounds` of bcrypt take too long: a file that asks for more than
    /// `rounds` is error.UnsupportedKey.
    pub fn readWithin(
        gpa: Allocator,
        text: []const u8,
        passphrase: []const u8,
        comment: ?*[]const u8,
        arena: Allocator,
        rounds: u32,
    ) ReadError!PrivateKey {
        return secure.scrubbed(readNow, .{ gpa, text, passphrase, comment, arena, rounds });
    }

    fn readNow(
        gpa: Allocator,
        text: []const u8,
        passphrase: []const u8,
        comment: ?*[]const u8,
        arena: Allocator,
        rounds: u32,
    ) ReadError!PrivateKey {
        const begin = "-----BEGIN OPENSSH PRIVATE KEY-----";
        const end = "-----END OPENSSH PRIVATE KEY-----";
        const start = (std.mem.indexOf(u8, text, begin) orelse return error.InvalidKey) + begin.len;
        const stop = std.mem.indexOfPos(u8, text, start, end) orelse return error.InvalidKey;
        // Taken whole at once: a list that grew would leave copies of the key behind.
        var compact: std.ArrayList(u8) = try .initCapacity(gpa, stop - start);
        defer {
            std.crypto.secureZero(u8, compact.items);
            compact.deinit(gpa);
        }
        for (text[start..stop]) |c| if (!std.ascii.isWhitespace(c)) compact.appendAssumeCapacity(c);
        const decoded_len = base64.Decoder.calcSizeForSlice(compact.items) catch
            return error.InvalidKey;
        const decoded = try gpa.alloc(u8, decoded_len);
        defer {
            std.crypto.secureZero(u8, decoded);
            gpa.free(decoded);
        }
        base64.Decoder.decode(decoded, compact.items) catch return error.InvalidKey;
        const magic = "openssh-key-v1\x00";
        if (!std.mem.startsWith(u8, decoded, magic)) return error.InvalidKey;
        var r: wire.Reader = .init(decoded[magic.len..]);
        return readSections(gpa, &r, passphrase, comment, arena, rounds) catch |err| switch (err) {
            error.Malformed => error.InvalidKey,
            else => |e| e,
        };
    }

    fn readSections(
        gpa: Allocator,
        r: *wire.Reader,
        passphrase: []const u8,
        comment: ?*[]const u8,
        arena: Allocator,
        most_rounds: u32,
    ) (ReadError || wire.Error)!PrivateKey {
        const cipher = try r.string();
        const kdf = try r.string();
        const kdf_options = try r.string();
        if (try r.int() != 1) return error.UnsupportedKey;
        const public_blob = try r.string();
        const sealed = try r.string();
        // The private section is decrypted in place: `decoded` is the caller's copy.
        const private: []u8 = @constCast(sealed);
        if (std.meta.stringToEnum(Sealing, cipher)) |sealing| {
            if (!std.mem.eql(u8, kdf, "bcrypt")) return error.UnsupportedKey;
            if (passphrase.len == 0) return error.PassphraseNeeded;
            var options: wire.Reader = .init(kdf_options);
            const salt = try options.string();
            const rounds = try options.int();
            if (rounds > most_rounds) return error.UnsupportedKey;
            const tag = try r.take(sealing.tagLength());
            // What is seen to be damaged is not taken for a wrong passphrase.
            if (!r.done() or private.len == 0 or private.len % sealing.blockLength() != 0)
                return error.InvalidKey;
            var buffer: [Sealing.max_key_iv]u8 = undefined;
            defer std.crypto.secureZero(u8, &buffer);
            // No longer than needed: each byte depends on how many there are.
            const key_iv = buffer[0..sealing.keyIvLength()];
            std.crypto.pwhash.bcrypt.opensshKdf(passphrase, salt, key_iv, rounds) catch
                return error.InvalidKey;
            sealing.open(key_iv, private, tag) catch return error.WrongPassphrase;
        } else if (!std.mem.eql(u8, cipher, "none")) return error.UnsupportedKey;
        if (!r.done()) return error.InvalidKey;
        var p: wire.Reader = .init(private);
        if (try p.int() != try p.int()) return error.WrongPassphrase;
        const start = p.index;
        const name = try p.string();
        const key: PrivateKey = if (std.mem.eql(u8, name, "ssh-ed25519")) key: {
            _ = try p.string();
            const secret = try p.string();
            if (secret.len != 64) return error.InvalidKey;
            const sk = Ed25519.SecretKey.fromBytes(secret[0..64].*) catch return error.InvalidKey;
            const kp = Ed25519.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
            break :key .{ .ed25519 = .{ .inner = kp } };
        } else if (std.mem.eql(u8, name, "ecdsa-sha2-nistp256"))
            .{ .ecdsa_p256 = try readEcdsa(EcdsaP256, "nistp256", &p) }
        else if (std.mem.eql(u8, name, "ecdsa-sha2-nistp384"))
            .{ .ecdsa_p384 = try readEcdsa(EcdsaP384, "nistp384", &p) }
        else if (std.mem.eql(u8, name, "ssh-rsa"))
            .{ .rsa = try readRsa(&p) }
        else if (std.mem.eql(u8, name, MldsaEd25519.name)) key: {
            const public = try p.string();
            const seed = try p.string();
            if (seed.len != MldsaEd25519.seed_length) return error.InvalidKey;
            const k: MldsaEd25519 = try .fromSeed(seed[0..MldsaEd25519.seed_length].*);
            if (!std.mem.eql(u8, &k.public, public)) return error.InvalidKey;
            break :key .{ .mldsa44_ed25519 = k };
        } else if (std.mem.eql(u8, name, SecurityKey.ed25519_name))
            .{ .sk_ed25519 = try readSecurityKey(2, start, &p, arena) }
        else if (std.mem.eql(u8, name, SecurityKey.ecdsa_name))
            .{ .sk_ecdsa_p256 = try readSecurityKey(3, start, &p, arena) }
        else
            return error.UnsupportedKey;
        const its_comment = try p.string();
        for (p.rest(), 1..) |pad, i| if (pad != @as(u8, @truncate(i))) return error.InvalidKey;
        // The one in the clear is what is shown before the passphrase is known.
        const blob = try key.publicBlob(gpa);
        defer gpa.free(blob);
        if (!std.mem.eql(u8, blob, public_blob)) return error.InvalidKey;
        if (comment) |c| c.* = try arena.dupe(u8, its_comment);
        return key;
    }

    /// The rest of a security key's: `fields` that end the public key, which began at `start`,
    /// and what only the file has.
    fn readSecurityKey(
        fields: usize,
        start: usize,
        p: *wire.Reader,
        arena: Allocator,
    ) (ReadError || wire.Error)!SecurityKey {
        for (0..fields) |_| _ = try p.string();
        const blob = p.bytes[start..p.index];
        _ = PublicKey.parse(blob) catch return error.InvalidKey;
        const flags = try p.byte();
        const handle = try p.string();
        _ = try p.string(); // reserved
        return .{
            .blob = try arena.dupe(u8, blob),
            .flags = flags,
            .handle = try arena.dupe(u8, handle),
        };
    }

    fn readEcdsa(
        comptime Ecdsa: type,
        curve: []const u8,
        p: *wire.Reader,
    ) (ReadError || wire.Error)!Ecdsa.KeyPair {
        if (!std.mem.eql(u8, try p.string(), curve)) return error.InvalidKey;
        const public = try p.string();
        const secret = try p.mpint();
        const len = Ecdsa.SecretKey.encoded_length;
        if (secret.len > len) return error.InvalidKey;
        var padded: [len]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &padded);
        @memcpy(padded[len - secret.len ..], secret);
        Ecdsa.Curve.scalar.rejectNonCanonical(padded, .big) catch return error.InvalidKey;
        const sk = Ecdsa.SecretKey.fromBytes(padded) catch return error.InvalidKey;
        const kp = Ecdsa.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
        if (!std.mem.eql(u8, &kp.public_key.toUncompressedSec1(), public)) return error.InvalidKey;
        return kp;
    }
};

/// The fields after an RSA key's type in the private section, up to the comment.
fn readRsa(p: *wire.Reader) (PrivateKey.ReadError || wire.Error)!Rsa {
    const n = try p.mpint();
    const e = try p.mpint();
    const d = try p.mpint();
    for (0..3) |_| _ = try p.mpint(); // the inverse of q, p, q
    return .init(n, e, d);
}

/// Who signed `message`, after checking that `armored` (a `-----BEGIN SSH SIGNATURE-----`
/// block, as `ssh-keygen -Y sign` writes it) signs it in `namespace`. Whether that key is
/// trusted is the caller's to decide (compare `Signer.key` with the keys allowed).
pub fn verifySignedMessage(
    gpa: Allocator,
    armored: []const u8,
    namespace: []const u8,
    message: []const u8,
) (Error || Allocator.Error)!Signer {
    const begin = "-----BEGIN SSH SIGNATURE-----";
    const end = "-----END SSH SIGNATURE-----";
    const start = (std.mem.indexOf(u8, armored, begin) orelse return error.InvalidKey) + begin.len;
    const stop = std.mem.indexOfPos(u8, armored, start, end) orelse return error.InvalidKey;
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(gpa);
    for (armored[start..stop]) |c| if (!std.ascii.isWhitespace(c)) try compact.append(gpa, c);
    const blob_size = base64.Decoder.calcSizeForSlice(compact.items) catch
        return error.InvalidKey;
    const blob = try gpa.alloc(u8, blob_size);
    defer gpa.free(blob);
    base64.Decoder.decode(blob, compact.items) catch return error.InvalidKey;
    if (!std.mem.startsWith(u8, blob, "SSHSIG")) return error.InvalidKey;
    var r: wire.Reader = .init(blob[6..]);
    if (try r.int() != 1) return error.UnsupportedKey;
    const key: PublicKey = try .parse(try r.string());
    if (!std.mem.eql(u8, try r.string(), namespace)) return error.BadSignature;
    const reserved = try r.string();
    const hash_name = try r.string();
    const signature = try r.string();
    var digest_buffer: [64]u8 = undefined;
    const digest = if (std.mem.eql(u8, hash_name, "sha512")) d: {
        std.crypto.hash.sha2.Sha512.hash(message, digest_buffer[0..64], .{});
        break :d digest_buffer[0..64];
    } else if (std.mem.eql(u8, hash_name, "sha256")) d: {
        std.crypto.hash.sha2.Sha256.hash(message, digest_buffer[0..32], .{});
        break :d digest_buffer[0..32];
    } else return error.UnsupportedKey;
    var signed: wire.Builder = .init(gpa);
    defer signed.deinit();
    try signed.raw("SSHSIG");
    try signed.string(namespace);
    try signed.string(reserved);
    try signed.string(hash_name);
    try signed.string(digest);
    try key.verify(signature, signed.bytes());
    var out: Signer = .{ .kind = key.kind, .blob_len = key.blob.len };
    if (key.blob.len <= out.blob.len) @memcpy(out.blob[0..key.blob.len], key.blob);
    return out;
}

/// Signs `message` in `namespace` with `key`, writing the armored signature as
/// `ssh-keygen -Y sign` does (SHA-512 of the message).
pub fn signMessage(
    gpa: Allocator,
    w: *Writer,
    key: KeyPair,
    namespace: []const u8,
    message: []const u8,
) (Writer.Error || Allocator.Error)!void {
    var digest: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash(message, &digest, .{});
    var signed: wire.Builder = .init(gpa);
    defer signed.deinit();
    try signed.raw("SSHSIG");
    try signed.string(namespace);
    try signed.string("");
    try signed.string("sha512");
    try signed.string(&digest);
    const signature = key.sign(signed.bytes());
    var blob: wire.Builder = .init(gpa);
    defer blob.deinit();
    try blob.raw("SSHSIG");
    try blob.int(1);
    try blob.string(&key.publicBlob());
    try blob.string(namespace);
    try blob.string("");
    try blob.string("sha512");
    try blob.string(&signature);
    const encoded = try gpa.alloc(u8, base64.Encoder.calcSize(blob.bytes().len));
    defer gpa.free(encoded);
    _ = base64.Encoder.encode(encoded, blob.bytes());
    try w.writeAll("-----BEGIN SSH SIGNATURE-----\n");
    var i: usize = 0;
    while (i < encoded.len) : (i += 70)
        try w.print("{s}\n", .{encoded[i..@min(encoded.len, i + 70)]});
    try w.writeAll("-----END SSH SIGNATURE-----\n");
}

/// Who signed: the key's kind and its blob (kept when it fits).
pub const Signer = struct {
    kind: PublicKey.Kind,
    blob: [PublicKey.max_blob]u8 = undefined,
    blob_len: usize,

    /// The signing key, when its blob fit (all but RSA beyond 8192 bits do).
    pub fn key(s: *const Signer) ?PublicKey {
        if (s.blob_len > s.blob.len) return null;
        return .{ .blob = s.blob[0..s.blob_len], .kind = s.kind };
    }
};

/// What a private key file is encrypted with, by OpenSSH's names (`ssh-keygen -Z`). Not among them:
/// 3DES and AES-192, which std lacks.
const Sealing = enum {
    @"aes256-ctr",
    @"aes128-ctr",
    @"aes256-cbc", // the default before OpenSSH 7.6
    @"aes128-cbc",
    @"aes256-gcm@openssh.com",
    @"aes128-gcm@openssh.com",
    @"chacha20-poly1305@openssh.com",

    const max_key_iv = 64;

    /// The key, and after it the first block's counter or nonce.
    fn keyIvLength(sealing: Sealing) usize {
        return switch (sealing) {
            .@"aes256-ctr", .@"aes256-cbc" => 32 + 16,
            .@"aes128-ctr", .@"aes128-cbc" => 16 + 16,
            .@"aes256-gcm@openssh.com" => 32 + 12,
            .@"aes128-gcm@openssh.com" => 16 + 12,
            .@"chacha20-poly1305@openssh.com" => 64,
        };
    }

    fn blockLength(sealing: Sealing) usize {
        return if (sealing == .@"chacha20-poly1305@openssh.com") 8 else 16;
    }

    /// Of what follows the private section, to tell that it is as it was written.
    fn tagLength(sealing: Sealing) usize {
        return switch (sealing) {
            .@"aes256-ctr", .@"aes128-ctr", .@"aes256-cbc", .@"aes128-cbc" => 0,
            .@"aes256-gcm@openssh.com",
            .@"aes128-gcm@openssh.com",
            .@"chacha20-poly1305@openssh.com",
            => 16,
        };
    }

    /// Decrypts `data`, whole blocks, in place. The lengths are those above.
    fn open(
        sealing: Sealing,
        key_iv: []const u8,
        data: []u8,
        tag: []const u8,
    ) error{AuthenticationFailed}!void {
        const aes = std.crypto.core.aes;
        const gcm = std.crypto.aead.aes_gcm;
        switch (sealing) {
            .@"aes256-ctr" => aesCtr(aes.Aes256, key_iv[0..48], data),
            .@"aes128-ctr" => aesCtr(aes.Aes128, key_iv[0..32], data),
            .@"aes256-cbc" => aesCbcDecrypt(aes.Aes256, key_iv[0..48], data),
            .@"aes128-cbc" => aesCbcDecrypt(aes.Aes128, key_iv[0..32], data),
            .@"aes256-gcm@openssh.com" => try gcm.Aes256Gcm.decrypt(
                data,
                data,
                tag[0..16].*,
                "",
                key_iv[32..44].*,
                key_iv[0..32].*,
            ),
            .@"aes128-gcm@openssh.com" => try gcm.Aes128Gcm.decrypt(
                data,
                data,
                tag[0..16].*,
                "",
                key_iv[16..28].*,
                key_iv[0..16].*,
            ),
            // As the protocol's packet number 0, without the length, whose key is the other half.
            .@"chacha20-poly1305@openssh.com" => {
                const ChaCha20 = std.crypto.stream.chacha.ChaCha20With64BitNonce;
                const nonce: [8]u8 = @splat(0);
                var poly_key: [32]u8 = @splat(0);
                defer std.crypto.secureZero(u8, &poly_key);
                ChaCha20.xor(&poly_key, &poly_key, 0, key_iv[0..32].*, nonce);
                var expected: [16]u8 = undefined;
                std.crypto.onetimeauth.Poly1305.create(&expected, data, &poly_key);
                if (!std.crypto.timing_safe.eql([16]u8, expected, tag[0..16].*))
                    return error.AuthenticationFailed;
                ChaCha20.xor(data, data, 1, key_iv[0..32].*, nonce);
            },
        }
    }
};

fn aesCbcDecrypt(comptime Aes: type, key_iv: *const [Aes.key_bits / 8 + 16]u8, data: []u8) void {
    const ctx = Aes.initDec(key_iv[0 .. Aes.key_bits / 8].*);
    var previous = key_iv[Aes.key_bits / 8 ..].*;
    var i: usize = 0;
    while (i < data.len) : (i += 16) {
        const block = data[i..][0..16];
        const sealed = block.*;
        ctx.decrypt(block, &sealed);
        for (block, previous) |*b, p| b.* ^= p;
        previous = sealed;
    }
}

fn aesCtr(comptime Aes: type, key_iv: *const [Aes.key_bits / 8 + 16]u8, data: []u8) void {
    const ctx = Aes.initEnc(key_iv[0 .. Aes.key_bits / 8].*);
    std.crypto.core.modes.ctr(@TypeOf(ctx), ctx, data, data, key_iv[Aes.key_bits / 8 ..].*, .big);
}

const testing = std.testing;

test "Ed25519: sign, verify, fingerprint, line, and back" {
    const kp: KeyPair = .fromSeed(@splat(7));
    const blob = kp.publicBlob();
    const key: PublicKey = try .parse(&blob);
    try testing.expectEqual(PublicKey.Kind.ed25519, key.kind);
    const sig = kp.sign("data");
    try key.verify(&sig, "data");
    try testing.expectError(error.BadSignature, key.verify(&sig, "date"));
    var fp: [50]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, key.fingerprint(&fp), "SHA256:"));
    try testing.expectEqual(50, key.fingerprint(&fp).len);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var line: Writer.Allocating = .init(arena.allocator());
    try key.writeLine(&line.writer, "me@host");
    const text = try std.fmt.allocPrint(
        arena.allocator(),
        "# keys\n\nrestrict,command=\"echo a b\" {s}\nssh-dss AAAA x\n",
        .{line.written()},
    );
    const keys = try parseAuthorizedKeys(arena.allocator(), text);
    try testing.expectEqual(1, keys.len);
    try testing.expect(keys[0].key.eql(key));
    try testing.expectEqualStrings("me@host", keys[0].comment);
    try testing.expectEqualStrings("restrict,command=\"echo a b\"", keys[0].options);
}

test "OpenSSH private keys, plain and under a passphrase" {
    const kp: KeyPair = .fromSeed(@splat(3));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "hunter2" }) |passphrase| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try kp.writePrivate(testing.allocator, testing.io, &out.writer, "a comment", passphrase, 4);
        var comment: []const u8 = "";
        const back = try KeyPair.readPrivate(
            testing.allocator,
            out.written(),
            passphrase,
            &comment,
            arena.allocator(),
        );
        try testing.expectEqualSlices(u8, &kp.seed(), &back.seed());
        try testing.expectEqualStrings("a comment", comment);
        if (passphrase.len > 0) {
            try testing.expectError(error.WrongPassphrase, KeyPair.readPrivate(
                testing.allocator,
                out.written(),
                "wrong",
                null,
                arena.allocator(),
            ));
            try testing.expectError(error.PassphraseNeeded, KeyPair.readPrivate(
                testing.allocator,
                out.written(),
                "",
                null,
                arena.allocator(),
            ));
        }
    }
}

test "keys ssh-keygen made, plain and encrypted" {
    // `ssh-keygen -t ed25519 -N "" -C test`, and `-N pw -a 4 -C enc`.
    const plain =
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        \\QyNTUxOQAAACDBF5+KVKFSrQkLoATeopLWMqf+kDFa9LYecB2Imm3SfAAAAIhMrDd9TKw3
        \\fQAAAAtzc2gtZWQyNTUxOQAAACDBF5+KVKFSrQkLoATeopLWMqf+kDFa9LYecB2Imm3SfA
        \\AAAECuELfE+kTsxDBEZfUSz7u5PLSYnRTd0haFbOIlAe7RjMEXn4pUoVKtCQugBN6iktYy
        \\p/6QMVr0th5wHYiabdJ8AAAABHRlc3QB
        \\-----END OPENSSH PRIVATE KEY-----
    ;
    const encrypted =
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABA1FnrGB3
        \\/3np3bqPl1R3SdAAAABAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIHqCMdxXdQq8vtwH
        \\2TuMI+fsJNWOpHILZedNz4vi/qT7AAAAkKZQbfTCIv5DW7Jg5MO1ELueA1hYNksrJcb1GO
        \\QOJCTWpZxh8vd+84MMz6/0jpzHq/AIP5lbbLcFPXIF58N3CHp0LPyt5RZB+gDfHB+i1ld7
        \\h6SRANJqcL81CiKiabiLwWAb6COBX6T7QZbTw3Tyz0jMf3vdwClDUuQAvU+/WVy0ISllE2
        \\OAAuugpnxBVLx0cg==
        \\-----END OPENSSH PRIVATE KEY-----
    ;
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{
            plain,
            "",
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMEXn4pUoVKtCQugBN6iktYyp/6QMVr0th5wHYiabdJ8 test",
        },
        .{
            encrypted,
            "pw",
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHqCMdxXdQq8vtwH2TuMI+fsJNWOpHILZedNz4vi/qT7 enc",
        },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        var comment: []const u8 = "";
        const kp = try KeyPair.readPrivate(
            testing.allocator,
            case[0],
            case[1],
            &comment,
            arena.allocator(),
        );
        var line: Writer.Allocating = .init(arena.allocator());
        const blob = kp.publicBlob();
        try (try PublicKey.parse(&blob)).writeLine(&line.writer, comment);
        try testing.expectEqualStrings(case[2], line.written());
    }
}

/// Keys `ssh-keygen` made for these tests, the encrypted ones under "pw"; each `.pub` beside.
pub const test_keys = [_]struct { private: []const u8, public: []const u8, passphrase: []const u8 }{
    .{
        .private = @embedFile("testdata/ecdsa256"),
        .public = @embedFile("testdata/ecdsa256.pub"),
        .passphrase = "pw",
    },
    .{
        .private = @embedFile("testdata/ecdsa384"),
        .public = @embedFile("testdata/ecdsa384.pub"),
        .passphrase = "",
    },
    .{
        .private = @embedFile("testdata/rsa2048"),
        .public = @embedFile("testdata/rsa2048.pub"),
        .passphrase = "pw",
    },
    .{
        .private = @embedFile("testdata/mldsa44"),
        .public = @embedFile("testdata/mldsa44.pub"),
        .passphrase = "pw",
    },
    .{ // a length that is no multiple of 1024 bits
        .private = @embedFile("testdata/rsa2056"),
        .public = @embedFile("testdata/rsa2056.pub"),
        .passphrase = "",
    },
};

test "an ML-DSA key written and read back, under a passphrase or not" {
    const gpa = testing.allocator;
    const key: PrivateKey = .{ .mldsa44_ed25519 = try .fromSeed(@splat(5)) };
    for ([_][]const u8{ "", "pw" }) |passphrase| {
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        try key.writePrivate(gpa, testing.io, &out.writer, "note", passphrase, 4);
        const back: PrivateKey = try .read(gpa, out.written(), passphrase, null, gpa);
        try testing.expectEqual(key.mldsa44_ed25519, back.mldsa44_ed25519);
    }
}

test "a key file whose parts disagree, or that goes on after its end, is refused" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    const kp: KeyPair = .fromSeed(@splat(7));
    try kp.writePrivate(gpa, testing.io, &out.writer, "c", "", 16);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    var body: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| if (line[0] != '-') try body.appendSlice(a, line);
    const bytes = try a.alloc(u8, try base64.Decoder.calcSizeForSlice(body.items));
    try base64.Decoder.decode(bytes, body.items);
    // The key in the clear, the last byte of the padding, and one more byte.
    const clear = std.mem.indexOf(u8, bytes, &kp.publicBlob()).? + 30;
    for ([_]?usize{ null, clear, bytes.len - 1, bytes.len }) |at| {
        const changed = try a.alloc(u8, bytes.len + 1);
        @memcpy(changed[0..bytes.len], bytes);
        changed[bytes.len] = 0;
        if (at) |i| changed[i] ^= 1;
        const len = if (at == bytes.len) bytes.len + 1 else bytes.len;
        const encoded = try a.alloc(u8, base64.Encoder.calcSize(len));
        const text = try std.fmt.allocPrint(a, "-----BEGIN OPENSSH PRIVATE KEY-----\n{s}\n" ++
            "-----END OPENSSH PRIVATE KEY-----\n", .{base64.Encoder.encode(encoded, changed[0..len])});
        const read = PrivateKey.read(gpa, text, "", null, a);
        if (at == null) _ = try read else try testing.expectError(error.InvalidKey, read);
    }
}

test "one encoding for each key, and nothing after a signature" {
    const gpa = testing.allocator;
    var b: wire.Builder = .init(gpa);
    defer b.deinit();
    for ([_][]const u8{ "\x81", "\x00\x81", "\x00\x00\x81", "\x00\x01", "\x00", "" }) |n| {
        b.list.clearRetainingCapacity();
        try b.string("ssh-rsa");
        try b.string("\x03");
        try b.string(n);
        if (n.len == 0 or std.mem.eql(u8, n, "\x00\x81"))
            _ = try PublicKey.parse(b.bytes())
        else
            try testing.expect(std.meta.isError(PublicKey.parse(b.bytes())));
    }
    const pair: EcdsaP256.KeyPair = .generate(testing.io);
    for ([_]bool{ true, false }) |compressed| {
        b.list.clearRetainingCapacity();
        try b.string("ecdsa-sha2-nistp256");
        try b.string("nistp256");
        try b.string(if (compressed)
            &pair.public_key.toCompressedSec1()
        else
            &pair.public_key.toUncompressedSec1());
        const key = PublicKey.parse(b.bytes());
        if (compressed) try testing.expectError(error.InvalidKey, key) else _ = try key;
    }
    const kp: KeyPair = .fromSeed(@splat(1));
    const blob = kp.publicBlob();
    b.list.clearRetainingCapacity();
    try b.string("ssh-ed25519");
    try b.string(&(try kp.inner.sign("x", null)).toBytes());
    const key = try PublicKey.parse(&blob);
    try key.verify(b.bytes(), "x");
    try b.byte(0);
    try testing.expectError(error.BadSignature, key.verify(b.bytes(), "x"));
}

test "ECDSA, RSA, and ML-DSA keys ssh-keygen made: read, and signed with" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (test_keys) |file| {
        var comment: []const u8 = "";
        var key: PrivateKey =
            try .read(testing.allocator, file.private, file.passphrase, &comment, arena);
        defer key.wipe();
        const public: PublicKey = try .parse(try key.publicBlob(arena));
        var line: Writer.Allocating = .init(arena);
        try public.writeLine(&line.writer, comment);
        try testing.expectEqualStrings(
            std.mem.trimEnd(u8, file.public, "\n"),
            line.written(),
        );
        const algorithms: []const []const u8 = if (key == .rsa)
            &.{ "rsa-sha2-256", "rsa-sha2-512" }
        else
            &.{public.algorithm()};
        for (algorithms) |algorithm| {
            const signature = try key.sign(arena, algorithm, "data");
            try public.verify(signature, "data");
            try testing.expectError(error.BadSignature, public.verify(signature, "date"));
            // Not with the other of its algorithms than was agreed on.
            for (algorithms) |other| try testing.expectEqual(
                std.mem.eql(u8, other, algorithm),
                !std.meta.isError(public.verifyAs(other, signature, "data")),
            );
            var r: wire.Reader = .init(signature);
            try testing.expectEqualStrings(algorithm, try r.string());
        }
        // Never SHA-1, and never another kind's.
        try testing.expectError(error.UnsupportedKey, key.sign(arena, "ssh-ed25519", "data"));
        if (key == .rsa) {
            try testing.expectError(error.UnsupportedKey, key.sign(arena, "ssh-rsa", "data"));
            // A signature gone wrong is caught before it leaves.
            key.rsa.d[key.rsa.len - 1] ^= 2;
            try testing.expectError(error.BadSignature, key.sign(arena, "rsa-sha2-256", "data"));
        }
        try testing.expectError(
            error.UnsupportedKey,
            KeyPair.readPrivate(testing.allocator, file.private, file.passphrase, null, arena),
        );
    }
}

test "a key under AES-256-CBC, as ssh-keygen made them once, and one that takes for ever" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = @embedFile("testdata/ed25519cbc");
    var comment: []const u8 = "";
    const kp: KeyPair = try .readPrivate(testing.allocator, text, "pw", &comment, arena);
    var line: Writer.Allocating = .init(arena);
    try (try PublicKey.parse(&kp.publicBlob())).writeLine(&line.writer, comment);
    try testing.expectEqualStrings(
        std.mem.trimEnd(u8, @embedFile("testdata/ed25519cbc.pub"), "\n"),
        line.written(),
    );
    const wrong = KeyPair.readPrivate(testing.allocator, text, "wrong", null, arena);
    try testing.expectError(error.WrongPassphrase, wrong);

    var b: wire.Builder = .init(arena);
    try b.raw("openssh-key-v1\x00");
    try b.string("aes256-ctr");
    try b.string("bcrypt");
    try b.string("\x00\x00\x00\x04salt\xff\xff\xff\xff");
    try b.int(1);
    for (0..2) |_| try b.string("0123456789abcdef");
    const slow = try std.fmt.allocPrint(
        arena,
        "-----BEGIN OPENSSH PRIVATE KEY-----\n{b64}\n-----END OPENSSH PRIVATE KEY-----\n",
        .{b.bytes()},
    );
    const refused = KeyPair.readPrivate(testing.allocator, slow, "pw", null, arena);
    try testing.expectError(error.UnsupportedKey, refused);
}

test "a key under each other cipher that ssh-keygen -Z has, and one that is damaged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The same key again and again, under the name of its cipher.
    const begin = "-----BEGIN OPENSSH PRIVATE KEY-----\n";
    const end = "-----END OPENSSH PRIVATE KEY-----\n";
    var rest: []const u8 = @embedFile("testdata/ed25519ciphers");
    var count: usize = 0;
    while (std.mem.cut(u8, rest, end)) |cut| : (count += 1) {
        const text, rest = cut;
        const name, const body = std.mem.cut(u8, text, "\n" ++ begin).?;
        errdefer std.debug.print("{s}\n", .{name});
        const decoder = std.base64.standard.decoderWithIgnore("\n");
        const buffer = try arena.alloc(u8, body.len + 1);
        const bytes = buffer[0..try decoder.decode(buffer, body)];
        try testing.expect(std.mem.find(u8, bytes, name) != null);
        const is_sealed = std.meta.stringToEnum(Sealing, name).?.tagLength() > 0;
        buffer[bytes.len] = 0; // what comes after the end
        for ([_]struct { []const u8, []const u8, ?anyerror }{
            .{ "pw", bytes, null },
            .{ "wrong", bytes, error.WrongPassphrase },
            .{ "", bytes, error.PassphraseNeeded },
            .{ "pw", bytes[0 .. bytes.len - 1], error.InvalidKey },
            .{ "pw", buffer[0 .. bytes.len + 1], error.InvalidKey },
        }) |case| {
            var comment: []const u8 = "";
            const file = try std.fmt.allocPrint(arena, begin ++ "{b64}\n" ++ end, .{case[1]});
            const got = KeyPair.readPrivate(testing.allocator, file, case[0], &comment, arena);
            if (case[2]) |err| {
                try testing.expectError(err, got);
                continue;
            }
            var line: Writer.Allocating = .init(arena);
            const public: PublicKey = try .parse(&(try got).publicBlob());
            try public.writeLine(&line.writer, comment);
            const expected = @embedFile("testdata/ed25519ciphers.pub");
            try testing.expectEqualStrings(std.mem.trimEnd(u8, expected, "\n"), line.written());
        }
        // Where it could not be told from a wrong passphrase, it is taken for one, as by OpenSSH.
        if (is_sealed) for ([_]usize{ bytes.len - 1, bytes.len - 40 }) |at| {
            bytes[at] ^= 1;
            defer bytes[at] ^= 1;
            const file = try std.fmt.allocPrint(arena, begin ++ "{b64}\n" ++ end, .{bytes});
            const got = KeyPair.readPrivate(testing.allocator, file, "pw", null, arena);
            try testing.expectError(error.WrongPassphrase, got);
        };
    }
    try testing.expectEqual(5, count);
}

test "sign a message, and check it" {
    const kp: KeyPair = .fromSeed(@splat(9));
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try signMessage(testing.allocator, &out.writer, kp, "file", "hello");
    const signer = try verifySignedMessage(testing.allocator, out.written(), "file", "hello");
    const blob = kp.publicBlob();
    try testing.expectEqualSlices(u8, &blob, signer.key().?.blob);
    try testing.expectError(
        error.BadSignature,
        verifySignedMessage(testing.allocator, out.written(), "file", "bye"),
    );
}

test "signatures ssh-keygen made: ECDSA P-256 and RSA (SHA-512)" {
    // `printf hello > msg; ssh-keygen -Y sign -n file -f <key> msg`.
    const signatures = [_][]const u8{
        \\-----BEGIN SSH SIGNATURE-----
        \\U1NIU0lHAAAAAQAAAGgAAAATZWNkc2Etc2hhMi1uaXN0cDI1NgAAAAhuaXN0cDI1NgAAAE
        \\EEhDJuo4eHGKYoSu9C38rZ1v5PjvOBO9tJ2PEajG818S+shseskmGHKErZqQfeie42BUSS
        \\+T39I1hMk/mPlw0h/wAAAARmaWxlAAAAAAAAAAZzaGE1MTIAAABjAAAAE2VjZHNhLXNoYT
        \\ItbmlzdHAyNTYAAABIAAAAIC3lAJEJ8Ct38oGTRMDKsqsKnJ/eCGZ3hoAKDbJwHOv/AAAA
        \\IE9L2tx9Eo/6ze0dwgtFauqdAHqAuk23bxsNgcgvd8+M
        \\-----END SSH SIGNATURE-----
        ,
        \\-----BEGIN SSH SIGNATURE-----
        \\U1NIU0lHAAAAAQAAARcAAAAHc3NoLXJzYQAAAAMBAAEAAAEBALZ1JVQiEgpVBwsln9Fsu4
        \\r0SSGfy0y9rebv0Wo0FQP4QI3fdGvTAjUgHIttF091NIIG0AInccvZqMGsqv5uQO2LdGJG
        \\hM6M7hb7s1fkFJeZJChJG3dAT0WEG1jgYJiL8Yf7ir5ayQtyIwYDiZTv5qCJNE7G0+8oNv
        \\hk5cUlWRXryLhZdEjRO9TYu9LWJ1cDthzhKcqPejrfPwNQrygtfIvYVKupoU4/Ck8VfJi/
        \\t8fqRnkUJWRXjd3ai1qEWq6mjnE9pUX4yTzXzQy1gRQ7B4JaUqMuiUXs71cEjy8uTV0UMW
        \\2LbNR5VzNRnT7LPlSgFKFiUKwMJM67KazgxKyjWeEAAAAEZmlsZQAAAAAAAAAGc2hhNTEy
        \\AAABFAAAAAxyc2Etc2hhMi01MTIAAAEAdsXSgssqC/3kAKlQrY6VMSEkwQJ4L0BTbZa8p2
        \\F/V8WVBxc+fI6dw+36Dl4Y1SzsbN3cAacT1M2GaMORF0VVxRd29Z/umIYzSrYJD3abEZDC
        \\zObGANkUhMzInahwWj0U+SvAD4oJroxWVeh65xX+98yOgW9ty6pFm63kGLGpy1mBKxw73W
        \\DQY3hBF2dxJ3Bald0Prnv6TmUjCesvUYVQr5Q0pbxMq0jYP7MKAhC5qnxQmH4dGvajbWZD
        \\KI8/0ZQ8Zid1H5uyBKuW+IO0K9UBeYj15kVsow5uq4U3fte7htYyEhKHiATu2pDWANLpy5
        \\Jr/5L5IEk/ZbOVVotA1knehQ==
        \\-----END SSH SIGNATURE-----
        ,
    };
    const kinds = [_]PublicKey.Kind{ .ecdsa_p256, .rsa };
    for (signatures, kinds) |armored, kind| {
        const key = try verifySignedMessage(testing.allocator, armored, "file", "hello");
        try testing.expectEqual(kind, key.kind);
        try testing.expectError(
            error.BadSignature,
            verifySignedMessage(testing.allocator, armored, "file", "hellO"),
        );
        try testing.expectError(
            error.BadSignature,
            verifySignedMessage(testing.allocator, armored, "git", "hello"),
        );
    }
}
