//! TLS 1.3's records (RFC 8446, section 5) and the keys they are under.

const std = @import("std");
const tls = std.crypto.tls;
const aead = std.crypto.aead;
const sha2 = std.crypto.hash.sha2;

/// What a sealed record has besides its content.
pub const overhead = tls.record_header_len + 1 + 16;
/// The most a record holds.
pub const max_content = tls.max_ciphertext_inner_record_len;

pub const Suite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    aes_256_gcm_sha384 = 0x1302,
    chacha20_poly1305_sha256 = 0x1303,

    pub fn Aead(comptime suite: Suite) type {
        return switch (suite) {
            .aes_128_gcm_sha256 => aead.aes_gcm.Aes128Gcm,
            .aes_256_gcm_sha384 => aead.aes_gcm.Aes256Gcm,
            .chacha20_poly1305_sha256 => aead.chacha_poly.ChaCha20Poly1305,
        };
    }

    pub fn Hash(comptime suite: Suite) type {
        return if (suite == .aes_256_gcm_sha384) sha2.Sha384 else sha2.Sha256;
    }

    pub fn Hkdf(comptime suite: Suite) type {
        return std.crypto.kdf.hkdf.Hkdf(std.crypto.auth.hmac.Hmac(suite.Hash()));
    }
};

/// Seals the `len` bytes at `buffer[5..]` as one record; its length.
pub fn sealWith(
    comptime Aead: type,
    key: [Aead.key_length]u8,
    iv: [12]u8,
    seq: u64,
    buffer: []u8,
    len: usize,
    kind: tls.ContentType,
) usize {
    const end = len + overhead;
    buffer[0..3].* = .{ @backingInt(tls.ContentType.application_data), 3, 3 };
    std.mem.writeInt(u16, buffer[3..5], @intCast(end - tls.record_header_len), .big);
    buffer[5 + len] = @backingInt(kind);
    const inner = buffer[5..][0 .. len + 1];
    Aead.encrypt(inner, buffer[6 + len ..][0..16], inner, buffer[0..5], nonce(iv, seq), key);
    return end;
}

fn nonce(iv: [12]u8, seq: u64) [12]u8 {
    var out = iv;
    for (out[4..], std.mem.toBytes(std.mem.nativeToBig(u64, seq))) |*o, b| o.* ^= b;
    return out;
}

/// One direction's.
pub const Keys = struct {
    suite: Suite,
    secret: [48]u8 = @splat(0),
    key: [32]u8 = @splat(0),
    iv: [12]u8 = undefined,
    seq: u64 = 0,

    /// `secret` is as long as the suite's hash.
    pub fn init(comptime suite: Suite, secret: [suite.Hash().digest_length]u8) Keys {
        var keys: Keys = .{ .suite = suite };
        keys.secret[0..secret.len].* = secret;
        keys.derive(suite);
        return keys;
    }

    fn derive(keys: *Keys, comptime suite: Suite) void {
        const Hkdf = suite.Hkdf();
        const secret = keys.secret[0..Hkdf.prk_length].*;
        const len = suite.Aead().key_length;
        keys.key[0..len].* = tls.hkdfExpandLabel(Hkdf, secret, "key", "", len);
        keys.iv = tls.hkdfExpandLabel(Hkdf, secret, "iv", "", 12);
        keys.seq = 0;
    }

    /// Those that follow a KeyUpdate.
    pub fn update(keys: *Keys) void {
        switch (keys.suite) {
            inline else => |suite| {
                const Hkdf = suite.Hkdf();
                const len = Hkdf.prk_length;
                const old = keys.secret[0..len].*;
                keys.secret[0..len].* = tls.hkdfExpandLabel(Hkdf, old, "traffic upd", "", len);
                keys.derive(suite);
            },
        }
    }

    /// See `sealWith`.
    pub fn seal(keys: *Keys, buffer: []u8, len: usize, kind: tls.ContentType) usize {
        defer keys.seq += 1;
        switch (keys.suite) {
            inline else => |suite| {
                const Aead = suite.Aead();
                const key = keys.key[0..Aead.key_length].*;
                return sealWith(Aead, key, keys.iv, keys.seq, buffer, len, kind);
            },
        }
    }

    pub const Content = struct { kind: tls.ContentType, bytes: []u8 };

    /// Decrypts a whole record, header included, in its place.
    pub fn open(
        keys: *Keys,
        whole: []u8,
    ) error{ TlsBadRecordMac, TlsDecodeError, TlsUnexpectedMessage, TlsRecordOverflow }!Content {
        const header = whole[0..5];
        const body = whole[5..];
        if (header[0] != @backingInt(tls.ContentType.application_data))
            return error.TlsUnexpectedMessage;
        if (body.len < 17) return error.TlsDecodeError;
        const inner = body[0 .. body.len - 16];
        const tag = body[inner.len..][0..16].*;
        switch (keys.suite) {
            inline else => |suite| {
                const Aead = suite.Aead();
                const key = keys.key[0..Aead.key_length].*;
                Aead.decrypt(inner, inner, tag, header, nonce(keys.iv, keys.seq), key) catch
                    return error.TlsBadRecordMac;
            },
        }
        keys.seq += 1;
        // Zeros may pad it.
        const last = std.mem.findLastNone(u8, inner, "\x00") orelse return error.TlsUnexpectedMessage;
        if (last > max_content) return error.TlsRecordOverflow;
        return .{ .kind = @fromBackingInt(inner[last]), .bytes = inner[0..last] };
    }
};
