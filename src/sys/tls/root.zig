//! TLS that agrees on HTTP/2 (ALPN, RFC 7301), for gRPC, and lasts through changes of
//! keys: `Client` is std's but for that. Only what names `sys.grpc.tls` has any of it in its
//! program.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const Client = @import("Client.zig");

/// The release that the copy was made from, and what it had been before `changes`.
const origin = .{
    .zig = "0.17.0",
    .sha256 = "c6fbf80138bcf5cf5e46090294e94159815e2e175df56256679ddec87cf64d2c",
};

/// Each part of std's, and what it is in the copy.
const changes = [_][2][]const u8{
    .{
        \\const std = @import("../../std.zig");
        \\
        ,
        \\const std = @import("std");
        \\
        ,
    },
    .{
        \\application_cipher: tls.ApplicationCipher,
        \\
        \\/// If non-null, ssl secrets are logged to a stream.
        ,
        \\application_cipher: tls.ApplicationCipher,
        \\/// CHANGED: whether the server chose HTTP/2 (RFC 7301).
        \\is_http2: bool = false,
        \\
        \\/// If non-null, ssl secrets are logged to a stream.
        ,
    },
    .{
        \\            array(u16, u8, key_share.x25519_kp.public_key),
        \\    ));
        \\
        ,
        \\            array(u16, u8, key_share.x25519_kp.public_key),
        \\    )) ++ tls.extension(.application_layer_protocol_negotiation, h2_only); // CHANGED
        \\
        ,
    },
    .{
        \\    var tls_version: tls.ProtocolVersion = undefined;
        \\    var chain
        ,
        \\    var is_http2 = false; // CHANGED
        \\    var tls_version: tls.ProtocolVersion = undefined;
        \\    var chain
        ,
    },
    .{
        \\                                        try key_share.exchange(named_group, extd.slice(key_size));
        \\                                    },
        \\
        ,
        \\                                        try key_share.exchange(named_group, extd.slice(key_size));
        \\                                    },
        \\                                    // CHANGED: where TLS 1.2 has it.
        \\                                    .application_layer_protocol_negotiation => is_http2 = try isH2(&extd, is_http2),
        \\
        ,
    },
    .{
        \\                        try hsd.ensure(2);
        \\                        const total_ext_size = hsd.decode(u16);
        \\
        ,
        \\                        is_http2 = false; // CHANGED: the place for it in TLS 1.3 is here.
        \\                        try hsd.ensure(2);
        \\                        const total_ext_size = hsd.decode(u16);
        \\
        ,
    },
    .{
        \\                            const extd = try all_extd.sub(ext_size);
        \\                            _ = extd;
        \\                            switch (et) {
        \\                                .server_name => {},
        \\
        ,
        \\                            var extd = try all_extd.sub(ext_size); // CHANGED
        \\                            switch (et) {
        \\                                .server_name => {},
        \\                                // CHANGED
        \\                                .application_layer_protocol_negotiation => is_http2 = try isH2(&extd, is_http2),
        \\
        ,
    },
    .{
        \\                            .application_cipher = app_cipher,
        \\
        ,
        \\                            .application_cipher = app_cipher,
        \\                            .is_http2 = is_http2, // CHANGED
        \\
        ,
    },
    .{
        \\fn drain(w: *Writer,
        ,
        \\/// CHANGED: the list of protocols with only "h2" in it, as the extension has it.
        \\const h2_only = array(u16, u8, array(u8, u8, @as([2]u8, "h2".*)));
        \\
        \\/// CHANGED: a server answers with exactly one protocol, of those that it was offered, once.
        \\fn isH2(extd: *tls.Decoder, has_been: bool) !bool {
        \\    if (has_been) return error.TlsIllegalParameter;
        \\    try extd.ensure(h2_only.len);
        \\    if (!mem.eql(u8, extd.array(h2_only.len), &h2_only)) return error.TlsIllegalParameter;
        \\    if (!extd.eof()) return error.TlsIllegalParameter;
        \\    return true;
        \\}
        \\
        \\fn drain(w: *Writer,
        ,
    },
    .{
        \\is_http2: bool = false,
        \\
        ,
        \\is_http2: bool = false,
        \\/// CHANGED: the server asked for other keys than the client's present ones. It is told, and gets
        \\/// them, with the next record that is sent (RFC 8446, section 4.6.3).
        \\owes_key_update: bool = false,
        \\
        ,
    },
    .{
        \\    // Due to the trailing inner content type byte in the ciphertext, we need
        \\
        ,
        \\    // CHANGED: under the old keys, as the last that is. Whoever sends does it, so that whoever
        \\    // reads writes nothing. In a buffer without room for it, the caller sends what is there.
        \\    if (c.owes_key_update and inner_content_type != .handshake and bytes.len > 0) {
        \\        if (ciphertext_buf.len < key_update_record_max) return .{ .ciphertext_end = 0, .cleartext_len = 0 };
        \\        c.owes_key_update = false;
        \\        const update = [_]u8{ @backingInt(tls.HandshakeType.key_update), 0, 0, 1, @backingInt(tls.KeyUpdateRequest.update_not_requested) };
        \\        const told = prepareCiphertextRecord(c, ciphertext_buf, &update, .handshake).ciphertext_end;
        \\        updateClientKeys(c);
        \\        const rest = prepareCiphertextRecord(c, ciphertext_buf[told..], bytes, inner_content_type);
        \\        return .{ .ciphertext_end = told + rest.ciphertext_end, .cleartext_len = rest.cleartext_len };
        \\    }
        \\    // Due to the trailing inner content type byte in the ciphertext, we need
        \\
        ,
    },
    .{
        \\pub fn eof(c: Client) bool {
        \\
        ,
        \\/// CHANGED: with the longest tag there is.
        \\const key_update_record_max = tls.record_header_len + 5 + 1 + 32;
        \\
        \\/// CHANGED: was in `readIndirect`.
        \\fn updateClientKeys(c: *Client) void {
        \\    switch (c.application_cipher) {
        \\        inline else => |*p| {
        \\            const pv = &p.tls_1_3;
        \\            const P = @TypeOf(p.*);
        \\            const client_secret = hkdfExpandLabel(P.Hkdf, pv.client_secret, "traffic upd", "", P.Hash.digest_length);
        \\            if (c.ssl_key_log) |key_log| logSecrets(key_log.writer, .{
        \\                .counter = key_log.clientCounter(),
        \\                .client_random = &key_log.client_random,
        \\            }, .{
        \\                .CLIENT_TRAFFIC_SECRET = &client_secret,
        \\            });
        \\            pv.client_secret = client_secret;
        \\            pv.client_key = hkdfExpandLabel(P.Hkdf, client_secret, "key", "", P.AEAD.key_length);
        \\            pv.client_iv = hkdfExpandLabel(P.Hkdf, client_secret, "iv", "", P.AEAD.nonce_length);
        \\        },
        \\    }
        \\    c.write_seq = 0;
        \\}
        \\
        \\pub fn eof(c: Client) bool {
        \\
        ,
    },
    .{
        \\            while (true) {
        \\                const handshake_type: tls.HandshakeType = @fromBackingInt(@intCast(cleartext[ct_i]));
        \\
        ,
        \\            while (true) {
        \\                if (cleartext.len - ct_i < 4) return failRead(c, error.TlsBadLength); // CHANGED
        \\                const handshake_type: tls.HandshakeType = @fromBackingInt(@intCast(cleartext[ct_i]));
        \\
        ,
    },
    .{
        \\                        if (handshake.len != 1) return failRead(c, error.TlsDecodeError);
        \\
        ,
        \\                        if (handshake.len != 1) return failRead(c, error.TlsDecodeError);
        \\                        // CHANGED: TLS 1.2 has none, and nothing follows one under the old keys.
        \\                        if (c.tls_version != .tls_1_3 or next_handshake_i != cleartext.len)
        \\                            return failRead(c, error.TlsUnexpectedMessage);
        \\
        ,
    },
    .{
        \\                            .update_requested => {
        \\                                switch (c.application_cipher) {
        \\                                    inline else => |*p| {
        \\                                        const pv = &p.tls_1_3;
        \\                                        const P = @TypeOf(p.*);
        \\                                        const client_secret = hkdfExpandLabel(P.Hkdf, pv.client_secret, "traffic upd", "", P.Hash.digest_length);
        \\                                        if (c.ssl_key_log) |key_log| logSecrets(key_log.writer, .{
        \\                                            .counter = key_log.clientCounter(),
        \\                                            .client_random = &key_log.client_random,
        \\                                        }, .{
        \\                                            .CLIENT_TRAFFIC_SECRET = &client_secret,
        \\                                        });
        \\                                        pv.client_secret = client_secret;
        \\                                        pv.client_key = hkdfExpandLabel(P.Hkdf, client_secret, "key", "", P.AEAD.key_length);
        \\                                        pv.client_iv = hkdfExpandLabel(P.Hkdf, client_secret, "iv", "", P.AEAD.nonce_length);
        \\                                    },
        \\                                }
        \\                                c.write_seq = 0;
        \\                            },
        \\
        ,
        \\                            .update_requested => c.owes_key_update = true, // CHANGED
        \\
        ,
    },
};

test "the copy is std's, but for the changes" {
    const gpa = testing.allocator;
    const copy = @embedFile("Client.zig");
    // After its own comment.
    var text = try gpa.dupe(u8, copy[std.mem.indexOf(u8, copy, "\n\n").? + 2 ..]);
    defer gpa.free(text);
    // Our own tests are at its end.
    const ours = std.mem.indexOf(u8, text, "\n// CHANGED: all that follows.\n").?;
    text = try gpa.realloc(text, ours);
    // The last first, as a change may be within another.
    for (0..changes.len) |i| {
        const change = changes[changes.len - 1 - i];
        try testing.expectEqual(1, std.mem.count(u8, text, change[1]));
        const undone = try std.mem.replaceOwned(u8, gpa, text, change[1], change[0]);
        gpa.free(text);
        text = undone;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    try testing.expectEqualStrings(origin.sha256, &std.fmt.bytesToHex(digest, .lower));
}

test "the copy is of this release's std" {
    // It fails after an upgrade of Zig: docs/upgrading-zig.md, "The copy of std's TLS client".
    try testing.expectEqualStrings(origin.zig, builtin.zig_version_string);
}
