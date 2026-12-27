//! A key pair of `ssh-mldsa44-ed25519` (draft-ietf-sshm-composite-sigs, as OpenSSH since 10.6):
//! ML-DSA-44 and Ed25519, each of which signs, and both of whose signatures must be good. So it
//! is no weaker than Ed25519, should ML-DSA turn out to be, and no quantum computer forges it.

const MldsaEd25519 = @This();

const std = @import("std");
const Mldsa = std.crypto.sign.mldsa.MLDSA44;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha512 = std.crypto.hash.sha2.Sha512;

pub const name = "ssh-mldsa44-ed25519";
const mldsa_public = Mldsa.PublicKey.encoded_length;
const mldsa_signature = Mldsa.Signature.encoded_length;
pub const public_length = mldsa_public + Ed25519.PublicKey.encoded_length;
pub const signature_length = mldsa_signature + Ed25519.Signature.encoded_length;
pub const seed_length = Mldsa.seed_length + Ed25519.KeyPair.seed_length;

/// What the signatures are for, so that neither half passes for one of its kind alone.
const label = "COMPSIG-MLDSA44-Ed25519-SHA512";

/// The private key: ML-DSA's seed, then Ed25519's.
seed: [seed_length]u8,
public: [public_length]u8,

pub fn generate(io: std.Io) MldsaEd25519 {
    var seed: [seed_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    while (true) {
        io.random(&seed);
        return fromSeed(seed) catch continue;
    }
}

pub fn fromSeed(seed: [seed_length]u8) error{InvalidKey}!MldsaEd25519 {
    var m = Mldsa.KeyPair.generateDeterministic(seed[0..32].*) catch return error.InvalidKey;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&m.secret_key));
    var e = Ed25519.KeyPair.generateDeterministic(seed[32..].*) catch return error.InvalidKey;
    defer std.crypto.secureZero(u8, &e.secret_key.bytes);
    return .{ .seed = seed, .public = m.public_key.toBytes() ++ e.public_key.toBytes() };
}

/// The same message, the same signature: FIPS 204's deterministic variant.
pub fn sign(k: *const MldsaEd25519, data: []const u8) error{InvalidKey}![signature_length]u8 {
    const message = messageOf(data);
    var m = Mldsa.KeyPair.generateDeterministic(k.seed[0..32].*) catch return error.InvalidKey;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&m.secret_key));
    var e = Ed25519.KeyPair.generateDeterministic(k.seed[32..].*) catch return error.InvalidKey;
    defer std.crypto.secureZero(u8, &e.secret_key.bytes);
    const first = m.signWithContext(&message, null, label) catch return error.InvalidKey;
    const second = e.sign(&message, null) catch return error.InvalidKey;
    return first.toBytes() ++ second.toBytes();
}

pub fn verify(
    public: *const [public_length]u8,
    signature: *const [signature_length]u8,
    data: []const u8,
) error{ InvalidKey, BadSignature }!void {
    const message = messageOf(data);
    const m = Mldsa.PublicKey.fromBytes(public[0..mldsa_public].*) catch return error.InvalidKey;
    const e = Ed25519.PublicKey.fromBytes(public[mldsa_public..].*) catch return error.InvalidKey;
    const first = Mldsa.Signature.fromBytes(signature[0..mldsa_signature].*) catch
        return error.BadSignature;
    first.verifyWithContext(&message, m, label) catch return error.BadSignature;
    const second: Ed25519.Signature = .fromBytes(signature[mldsa_signature..].*);
    second.verify(&message, e) catch return error.BadSignature;
}

const prefix = "CompositeAlgorithmSignatures2025" ++ label ++ [_]u8{0}; // no context

fn messageOf(data: []const u8) [prefix.len + Sha512.digest_length]u8 {
    var message: [prefix.len + Sha512.digest_length]u8 = undefined;
    message[0..prefix.len].* = prefix.*;
    Sha512.hash(data, message[prefix.len..], .{});
    return message;
}

test "both halves must be good" {
    const testing = std.testing;
    const key = try fromSeed(@splat(3));
    const good = try key.sign("data");
    try verify(&key.public, &good, "data");
    try testing.expectError(error.BadSignature, verify(&key.public, &good, "date"));
    for ([_]usize{ 0, 100, mldsa_signature - 1, mldsa_signature, signature_length - 1 }) |i| {
        var bad = good;
        bad[i] ^= 1;
        try testing.expectError(error.BadSignature, verify(&key.public, &bad, "data"));
    }
    // Another's half beside a good one.
    var seed: [seed_length]u8 = @splat(3);
    seed[0] = 4;
    const other = try (try fromSeed(seed)).sign("data");
    var mixed = good;
    mixed[0..mldsa_signature].* = other[0..mldsa_signature].*;
    try testing.expectError(error.BadSignature, verify(&key.public, &mixed, "data"));
}
