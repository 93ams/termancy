//! What proves who one is in TLS: a certificate, those between it and its authority, and its
//! private key. `parse` and `load` take the PEM files that `certbot`, `mkcert`, `step`, and
//! `openssl` write: keys of P-256, P-384, and RSA of 2048 to 4096 bits, without a passphrase.

const std = @import("std");
const Rsa = @import("../security/Rsa.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Certificate = std.crypto.Certificate;
const Scheme = std.crypto.tls.SignatureScheme;
const P256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const P384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;
const Sha256 = std.crypto.hash.sha2.Sha256;
const testing = std.testing;

const Identity = @This();

gpa: Allocator,
/// DER, one after another: the holder's own first.
chain: []const []const u8,
der: []const u8,
/// The first of the chain.
leaf: Certificate.Parsed,
key: Key,

const Key = union(enum) { p256: P256.KeyPair, p384: P384.KeyPair, rsa: Rsa };

pub const Error = error{
    /// Not one certificate, or one that is none.
    InvalidCertificate,
    /// No private key.
    NoKey,
    /// A private key that is broken.
    InvalidKey,
    /// The private key has a passphrase.
    EncryptedKey,
    /// Neither P-256, nor P-384, nor RSA of 2048, 3072, or 4096 bits.
    UnsupportedKey,
    /// The private key is another certificate's.
    KeyMismatch,
    OutOfMemory,
};

/// `certificates` holds the chain, `key` the private key; other blocks in them are passed over,
/// so both may be the same text.
pub fn parse(gpa: Allocator, certificates: []const u8, key: []const u8) Error!Identity {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var der: std.ArrayList(u8) = .empty;
    errdefer der.deinit(gpa);
    var ends: std.ArrayList(usize) = .empty;
    var blocks: Pem = .{ .rest = certificates };
    while (blocks.next()) |block| {
        if (!std.mem.eql(u8, block.label, "CERTIFICATE")) continue;
        const one = block.decode(arena) catch |err| return notPem(err, error.InvalidCertificate);
        // std looks no further than the lengths inside.
        var outer: Der = .{ .rest = one };
        _ = outer.next(0x30) catch return error.InvalidCertificate;
        if (outer.rest.len > 0) return error.InvalidCertificate;
        try der.appendSlice(gpa, one);
        try ends.append(arena, der.items.len);
    }
    if (ends.items.len == 0) return error.InvalidCertificate;
    const all = try der.toOwnedSlice(gpa);
    errdefer gpa.free(all);
    const chain = try gpa.alloc([]const u8, ends.items.len);
    errdefer gpa.free(chain);
    var start: usize = 0;
    for (chain, ends.items) |*one, end| {
        one.* = all[start..end];
        start = end;
    }
    const leaf = (Certificate{ .buffer = chain[0], .index = 0 }).parse() catch
        return error.InvalidCertificate;
    return .{
        .gpa = gpa,
        .chain = chain,
        .der = all,
        .leaf = leaf,
        .key = try readKey(gpa, key, leaf),
    };
}

/// `parse` of two files, which may be the same.
pub fn load(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    certificate_path: []const u8,
    key_path: []const u8,
) (Error || Io.Dir.ReadFileAllocError)!Identity {
    const limit: Io.Limit = .limited(1 << 20);
    const certificates = try dir.readFileAlloc(io, certificate_path, gpa, limit);
    defer wipeFree(gpa, certificates);
    const key = try dir.readFileAlloc(io, key_path, gpa, limit);
    defer wipeFree(gpa, key);
    return parse(gpa, certificates, key);
}

pub fn deinit(identity: *Identity) void {
    std.crypto.secureZero(u8, std.mem.asBytes(&identity.key));
    identity.gpa.free(identity.chain);
    identity.gpa.free(identity.der);
    identity.* = undefined;
}

/// Whether the certificate is for `host`, a DNS name.
pub fn isFor(identity: *const Identity, host: []const u8) bool {
    identity.leaf.verifyHostName(host) catch return false;
    return true;
}

/// The first DNS name that the certificate is for, but for those with a `*`; or null.
pub fn name(identity: *const Identity) ?[]const u8 {
    const names = identity.leaf.subjectAltName();
    if (names.len == 0) return null;
    var outer: Der = .{ .rest = names };
    var list: Der = .{ .rest = outer.next(0x30) catch return null };
    while (list.rest.len > 0) {
        const tag = list.rest[0];
        const value = list.next(tag) catch return null;
        if (tag == 0x82 and std.mem.findScalar(u8, value, '*') == null) return value;
    }
    return null;
}

/// How the key signs in TLS 1.3, if that is among `offered`, a `signature_algorithms`'s list.
pub fn schemeIn(identity: *const Identity, offered: []const u8) ?Scheme {
    const own: Scheme = switch (identity.key) {
        .p256 => .ecdsa_secp256r1_sha256,
        .p384 => .ecdsa_secp384r1_sha384,
        .rsa => .rsa_pss_rsae_sha256,
    };
    for (0..offered.len / 2) |i| {
        if (std.mem.readInt(u16, offered[i * 2 ..][0..2], .big) == @backingInt(own)) return own;
    }
    return null;
}

/// The longest that `sign` returns.
pub const max_signature = 512;

/// Signs `parts`, one after another. An RSA signature is checked before it is given out, as a
/// wrong one could give the key away.
pub fn sign(
    identity: *const Identity,
    io: Io,
    parts: []const []const u8,
    out: *[max_signature]u8,
) error{InvalidKey}![]const u8 {
    switch (identity.key) {
        inline .p256, .p384 => |*pair| {
            const Pair = @TypeOf(pair.*);
            const Ecdsa = if (Pair == P256.KeyPair) P256 else P384;
            var noise: [Ecdsa.noise_length]u8 = undefined;
            io.random(&noise);
            var signer = pair.signer(noise) catch return error.InvalidKey;
            for (parts) |part| signer.update(part);
            const signature = signer.finalize() catch return error.InvalidKey;
            return signature.toDer(out[0..Ecdsa.Signature.der_encoded_length_max]);
        },
        .rsa => |*key| {
            var hash: Sha256 = .init(.{});
            for (parts) |part| hash.update(part);
            var salt: [32]u8 = undefined;
            io.random(&salt);
            const signature = try key.signPss(Sha256, hash.finalResult(), salt, out[0..key.len]);
            const rsa = Certificate.rsa;
            const public = rsa.PublicKey.fromBytes(&key.e, key.n[0..key.len]) catch
                return error.InvalidKey;
            switch (key.len) {
                inline 256, 384, 512 => |len| rsa.PSSSignature.concatVerify(
                    len,
                    signature[0..len],
                    parts,
                    public,
                    Sha256,
                ) catch return error.InvalidKey,
                else => return error.InvalidKey,
            }
            return signature;
        },
    }
}

fn readKey(gpa: Allocator, text: []const u8, leaf: Certificate.Parsed) Error!Key {
    var blocks: Pem = .{ .rest = text };
    while (blocks.next()) |block| {
        const kinds = enum { @"PRIVATE KEY", @"EC PRIVATE KEY", @"RSA PRIVATE KEY", @"ENCRYPTED PRIVATE KEY" };
        const kind = std.meta.stringToEnum(kinds, block.label) orelse continue;
        // How OpenSSL encrypted the older two: "Proc-Type: 4,ENCRYPTED".
        if (kind == .@"ENCRYPTED PRIVATE KEY" or std.mem.findScalar(u8, block.body, ':') != null)
            return error.EncryptedKey;
        const der = block.decode(gpa) catch |err| return notPem(err, error.InvalidKey);
        defer wipeFree(gpa, der);
        if (kind != .@"PRIVATE KEY") return keyOf(der, kind == .@"RSA PRIVATE KEY", leaf);
        // PKCS #8: a version, the algorithm, and the key as in the other two kinds.
        var outer: Der = .{ .rest = der };
        var fields: Der = .{ .rest = try outer.next(0x30) };
        _ = try fields.next(0x02);
        var algorithm: Der = .{ .rest = try fields.next(0x30) };
        const oid = try algorithm.next(0x06);
        const inner = try fields.next(0x04);
        if (std.mem.eql(u8, oid, "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01")) return keyOf(inner, true, leaf);
        if (std.mem.eql(u8, oid, "\x2a\x86\x48\xce\x3d\x02\x01")) return keyOf(inner, false, leaf);
        return error.UnsupportedKey;
    }
    return error.NoKey;
}

/// The key in an `RSAPrivateKey` or an `ECPrivateKey`, once it is found to be the certificate's.
fn keyOf(der: []const u8, is_rsa: bool, leaf: Certificate.Parsed) Error!Key {
    var outer: Der = .{ .rest = der };
    var fields: Der = .{ .rest = try outer.next(0x30) };
    _ = try fields.next(0x02);
    const public = leaf.pubKey();
    if (is_rsa) {
        const n = try fields.number();
        const e = try fields.number();
        const d = try fields.number();
        switch (n.len) {
            256, 384, 512 => {}, // what std's clients check
            else => return error.UnsupportedKey,
        }
        const key: Key = .{ .rsa = try .init(n, e, d) };
        if (leaf.pub_key_algo != .rsaEncryption) return error.KeyMismatch;
        var theirs: Der = .{ .rest = public };
        var numbers: Der = .{ .rest = theirs.next(0x30) catch return error.InvalidCertificate };
        const their_n = numbers.number() catch return error.InvalidCertificate;
        const their_e = numbers.number() catch return error.InvalidCertificate;
        if (!std.mem.eql(u8, n, their_n) or !std.mem.eql(u8, e, their_e)) return error.KeyMismatch;
        return key;
    }
    const secret = try fields.next(0x04);
    // The curve is the certificate's: a key of another has another public half.
    switch (leaf.pub_key_algo) {
        .X9_62_id_ecPublicKey => |curve| switch (curve) {
            .X9_62_prime256v1 => return .{ .p256 = try pairOf(P256, secret, public) },
            .secp384r1 => return .{ .p384 = try pairOf(P384, secret, public) },
            else => return error.UnsupportedKey,
        },
        else => return error.KeyMismatch,
    }
}

fn pairOf(comptime Ecdsa: type, secret: []const u8, public: []const u8) Error!Ecdsa.KeyPair {
    const len = Ecdsa.SecretKey.encoded_length;
    if (secret.len != len) return error.KeyMismatch;
    const pair = Ecdsa.KeyPair.fromSecretKey(Ecdsa.SecretKey.fromBytes(secret[0..len].*) catch
        return error.InvalidKey) catch return error.InvalidKey;
    const theirs = Ecdsa.PublicKey.fromSec1(public) catch return error.InvalidCertificate;
    if (!std.mem.eql(u8, &pair.public_key.toUncompressedSec1(), &theirs.toUncompressedSec1()))
        return error.KeyMismatch;
    return pair;
}

fn notPem(err: error{ OutOfMemory, InvalidPem }, otherwise: Error) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else otherwise;
}

fn wipeFree(gpa: Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    gpa.free(bytes);
}

/// The blocks of a PEM text (RFC 7468).
const Pem = struct {
    rest: []const u8,

    const Block = struct {
        label: []const u8,
        body: []const u8,

        fn decode(block: Block, gpa: Allocator) error{ OutOfMemory, InvalidPem }![]u8 {
            const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
            const buffer = try gpa.alloc(u8, decoder.calcSizeUpperBound(block.body.len));
            errdefer wipeFree(gpa, buffer);
            const len = decoder.decode(buffer, block.body) catch return error.InvalidPem;
            const out = try gpa.dupe(u8, buffer[0..len]);
            wipeFree(gpa, buffer);
            return out;
        }
    };

    fn next(pem: *Pem) ?Block {
        _, const after = std.mem.cut(u8, pem.rest, "-----BEGIN ") orelse return null;
        const label, const text = std.mem.cut(u8, after, "-----") orelse return null;
        const body, pem.rest = std.mem.cut(u8, text, "-----END ") orelse return null;
        return .{ .label = label, .body = body };
    }
};

/// DER's elements, one after another.
const Der = struct {
    rest: []const u8,

    /// The content of the next one, which must have `tag`.
    fn next(der: *Der, tag: u8) error{InvalidKey}![]const u8 {
        if (der.rest.len < 2 or der.rest[0] != tag) return error.InvalidKey;
        var len: usize = der.rest[1];
        var at: usize = 2;
        if (len > 0x7f) {
            const digits = len & 0x7f;
            if (digits == 0 or digits > 3 or der.rest.len < 2 + digits) return error.InvalidKey;
            len = std.mem.readVarInt(u24, der.rest[2..][0..digits], .big);
            at += digits;
        }
        if (der.rest.len - at < len) return error.InvalidKey;
        defer der.rest = der.rest[at + len ..];
        return der.rest[at..][0..len];
    }

    /// A positive INTEGER, without leading zeros.
    fn number(der: *Der) error{InvalidKey}![]const u8 {
        return std.mem.trimStart(u8, try der.next(0x02), "\x00");
    }
};
