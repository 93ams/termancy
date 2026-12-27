//! An RSA private key of 2048 to 8192 bits, and its signatures; and others' signatures checked.
//! Only the modulus and the exponents are kept. Signing without the primes (no CRT) is
//! slower, and cannot give them away when a computation goes wrong. The exponentiation is
//! std's constant-time one. A signature made here is not checked: whoever gives it out does that
//! first.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

const Rsa = @This();

/// The modulus's length in bytes.
len: usize,
n: [max_len]u8,
e: [4]u8,
/// As long as the modulus, so that how long it is tells nothing.
d: [max_len]u8,

pub const max_len = 1024;
const Modulus = std.crypto.ff.Modulus(max_len * 8);

/// Of the numbers, big-endian without leading zeros.
pub fn init(n: []const u8, e: []const u8, d: []const u8) error{ InvalidKey, UnsupportedKey }!Rsa {
    _ = try modulus(n, e);
    if (d.len > n.len) return error.InvalidKey;
    var key: Rsa = .{ .len = n.len, .n = @splat(0), .e = @splat(0), .d = @splat(0) };
    @memcpy(key.n[0..n.len], n);
    @memcpy(key.e[4 - e.len ..], e);
    @memcpy(key.d[n.len - d.len .. n.len], d);
    return key;
}

/// The modulus `n`, once it and the exponent `e` are found fit for use.
fn modulus(n: []const u8, e: []const u8) error{ InvalidKey, UnsupportedKey }!Modulus {
    if (n.len == 0 or n[0] == 0) return error.InvalidKey;
    if (n.len > max_len or n.len * 8 - @clz(n[0]) < 2048) return error.UnsupportedKey;
    // A short one that is odd, and more than 1.
    if (e.len == 0 or e.len > 4 or e[e.len - 1] & 1 == 0) return error.InvalidKey;
    if (std.mem.readVarInt(u32, e, .big) < 3) return error.InvalidKey;
    return Modulus.fromBytes(n, .big) catch error.InvalidKey;
}

/// Checks a signature of `signPkcs1`'s kind against the public key `n` and `e`. One without its
/// leading zeros passes, as OpenSSH has it.
pub fn verifyPkcs1(
    comptime Hash: type,
    n: []const u8,
    e: []const u8,
    signature: []const u8,
    data: []const u8,
) error{ InvalidKey, UnsupportedKey, BadSignature }!void {
    const m = try modulus(n, e);
    if (signature.len > n.len) return error.BadSignature;
    var buffer: [max_len]u8 = @splat(0);
    const got = buffer[0..n.len];
    @memcpy(got[n.len - signature.len ..], signature);
    const s = Modulus.Fe.fromBytes(m, got, .big) catch return error.BadSignature;
    const power_e = m.powWithEncodedPublicExponent(s, e, .big) catch return error.InvalidKey;
    power_e.toBytes(got, .big) catch return error.BadSignature;
    var expected: [max_len]u8 = undefined;
    encodePkcs1(Hash, data, expected[0..n.len]);
    // Nothing here is secret.
    if (!std.mem.eql(u8, got, expected[0..n.len])) return error.BadSignature;
}

/// RSASSA-PKCS1-v1_5 (RFC 8017 8.2.1).
pub fn signPkcs1(
    key: *const Rsa,
    comptime Hash: type,
    data: []const u8,
    out: *[max_len]u8,
) error{InvalidKey}![]u8 {
    const em = out[0..key.len];
    encodePkcs1(Hash, data, em);
    return key.power(em);
}

/// EMSA-PKCS1-v1_5 (RFC 8017 9.2).
fn encodePkcs1(comptime Hash: type, data: []const u8, em: []u8) void {
    // DigestInfo up to the hash itself: SEQUENCE { SEQUENCE { OID, NULL }, OCTET STRING }.
    const prefix = [_]u8{ 0x30, 0x11 + Hash.digest_length } ++ "\x30\x0d\x06\x09" ++
        "\x60\x86\x48\x01\x65\x03\x04\x02" ++
        [_]u8{ if (Hash == Sha256) 1 else 3, 0x05, 0x00, 0x04, Hash.digest_length };
    const at = em.len - prefix.len - Hash.digest_length;
    em[0..2].* = .{ 0, 1 };
    @memset(em[2 .. at - 1], 0xff);
    em[at - 1] = 0;
    @memcpy(em[at..][0..prefix.len], prefix);
    Hash.hash(data, em[at + prefix.len ..][0..Hash.digest_length], .{});
}

/// RSASSA-PSS (RFC 8017 8.1.1) with MGF1 and a salt as long as the hash, as TLS 1.3 has it.
/// `salt` is random; `out` is as long as the modulus.
pub fn signPss(
    key: *const Rsa,
    comptime Hash: type,
    digest: [Hash.digest_length]u8,
    salt: [Hash.digest_length]u8,
    out: []u8,
) error{InvalidKey}![]u8 {
    const h_len = Hash.digest_length;
    // Below, the encoded message has one bit less than the modulus.
    if (key.n[0] & 0x80 == 0) return error.InvalidKey;
    const em = out;
    const db = em[0 .. em.len - h_len - 1];
    const h = em[db.len..][0..h_len];
    var hash: Hash = .init(.{});
    hash.update(&@as([8]u8, @splat(0)));
    hash.update(&digest);
    hash.update(&salt);
    hash.final(h);
    em[em.len - 1] = 0xbc;
    @memset(db, 0);
    db[db.len - h_len - 1] = 1;
    @memcpy(db[db.len - h_len ..], &salt);
    var i: usize = 0;
    var block: u32 = 0;
    while (i < db.len) : (block += 1) {
        var mask: [h_len]u8 = undefined;
        var mgf: Hash = .init(.{});
        mgf.update(h);
        mgf.update(&std.mem.toBytes(std.mem.nativeToBig(u32, block)));
        mgf.final(&mask);
        for (mask[0..@min(h_len, db.len - i)]) |m| {
            db[i] ^= m;
            i += 1;
        }
    }
    db[0] &= 0x7f;
    return key.power(em);
}

/// `em` to the power of the secret exponent, in its place.
fn power(key: *const Rsa, em: []u8) error{InvalidKey}![]u8 {
    const n = Modulus.fromBytes(key.n[0..key.len], .big) catch return error.InvalidKey;
    const m = Modulus.Fe.fromBytes(n, em, .big) catch return error.InvalidKey;
    const s = n.powWithEncodedExponent(m, key.d[0..key.len], .big) catch return error.InvalidKey;
    s.toBytes(em, .big) catch return error.InvalidKey;
    return em;
}
