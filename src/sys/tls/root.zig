//! TLS. A server's side of version 1.3, and what it shows for itself, so that `sys.web` and
//! `sys.mcp` serve HTTPS without a proxy in front:
//!
//! ```zig
//! var identity: sys.tls.Identity = try .load(gpa, io, .cwd(), "cert.pem", "key.pem");
//! defer identity.deinit();
//! const config: sys.web.Server.Config = .{ .tls = sys.tls.https(&identity), ... };
//! ```
//!
//! And `Client`, for gRPC: std's, but it agrees on HTTP/2 (ALPN, RFC 7301), lasts through
//! changes of keys, follows messages cut into any records, and shows a certificate to a server that asks for one. Only what names
//! `https` or `sys.grpc.tls` has the protocol in its program.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const Client = @import("Client.zig");
pub const Identity = @import("Identity.zig");
pub const IdentityFiles = @import("IdentityFiles.zig");
pub const Server = @import("Server.zig");
pub const Https = @import("Https.zig");

/// For the `tls` of `sys.web.Server.Config` and `sys.mcp.Server.Options`. `identity` must
/// outlive the server. For one that is renewed while it is served, see `IdentityFiles`.
pub fn https(identity: *const Identity) Https {
    return .{ .source = .fixed(identity), .vtable = &Https.default };
}

test {
    _ = @import("tests.zig");
}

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
    .{
        \\    /// Populated when `error.TlsAlert` is returned from `init`.
        \\    alert: ?*tls.Alert = null,
        \\
        ,
        \\    /// Populated when `error.TlsAlert` is returned from `init`.
        \\    alert: ?*tls.Alert = null,
        \\    /// CHANGED: for a server that asks who the client is.
        \\    identity: ?Mine = null,
        \\
        ,
    },
    .{
        \\    var handshake_state: HandshakeState = .hello;
        \\
        ,
        \\    var handshake_state: HandshakeState = .hello;
        \\    var asked: ?Asked = null; // CHANGED
        \\
        ,
    },
    .{
        \\                        handshake_state = .certificate;
        \\                    },
        \\                    .certificate => cert: {
        \\
        ,
        \\                        handshake_state = .certificate;
        \\                    },
        \\                    // CHANGED
        \\                    .certificate_request => {
        \\                        if (tls_version != .tls_1_3) return error.TlsClientCertificateNotSupported;
        \\                        if (cipher_state != .handshake) return error.TlsUnexpectedMessage;
        \\                        if (handshake_state != .certificate or cert_index > 0 or asked != null) return error.TlsUnexpectedMessage;
        \\                        switch (handshake_cipher) {
        \\                            inline else => |*p| p.transcript_hash.update(wrapped_handshake),
        \\                        }
        \\                        asked = try .parse(&hsd, options.identity);
        \\                    },
        \\                    .certificate => cert: {
        \\
        ,
    },
    .{
        \\                                    const handshake_hash = p.transcript_hash.finalResult();
        \\                                    const verify_data = tls.hmac(P.Hmac, &handshake_hash, pv.client_finished_key);
        \\
        ,
        \\                                    // CHANGED: the client's certificate goes in between, if one was asked for.
        \\                                    const handshake_hash = p.transcript_hash.peek();
        \\                                    const told = if (asked) |a| try a.answer(P, output, &p.transcript_hash, pv, &client_change_cipher_spec_msg) else 0;
        \\                                    const verify_data = tls.hmac(P.Hmac, &p.transcript_hash.peek(), pv.client_finished_key);
        \\
        ,
    },
    .{
        \\                                    const nonce = pv.client_handshake_iv;
        \\                                    P.AEAD.encrypt(ciphertext, auth_tag, &out_cleartext, ad, nonce, pv.client_handshake_key);
        \\
        \\                                    var all_msgs_vec: [2][]const u8 = .{
        \\                                        &client_change_cipher_spec_msg,
        \\                                        &finished_msg,
        \\                                    };
        \\                                    try output.writeVecAll(&all_msgs_vec);
        \\
        ,
        \\                                    // CHANGED: the records before it count.
        \\                                    var nonce = pv.client_handshake_iv;
        \\                                    for (nonce[nonce.len - 8 ..], mem.toBytes(big(@as(u64, told)))) |*n, b| n.* ^= b;
        \\                                    P.AEAD.encrypt(ciphertext, auth_tag, &out_cleartext, ad, nonce, pv.client_handshake_key);
        \\
        \\                                    var all_msgs_vec: [2][]const u8 = .{
        \\                                        if (asked == null) &client_change_cipher_spec_msg else "", // CHANGED
        \\                                        &finished_msg,
        \\                                    };
        \\                                    try output.writeVecAll(&all_msgs_vec);
        \\
        ,
    },
    .{
        \\const Certificate = std.crypto.Certificate;
        \\const Reader = std.Io.Reader;
        \\
        ,
        \\const Certificate = std.crypto.Certificate;
        \\const Identity = @import("Identity.zig"); // CHANGED
        \\const Server = @import("Server.zig"); // CHANGED
        \\const Reader = std.Io.Reader;
        \\
        ,
    },
    .{
        \\    LockViolation,
        \\    NotOpenForWriting,
        \\    /// The alert description will be stored in `alert`.
        \\
        ,
        \\    LockViolation,
        \\    NotOpenForWriting,
        \\    /// CHANGED: only TLS 1.3 servers are shown a certificate.
        \\    TlsClientCertificateNotSupported,
        \\    InvalidKey, // CHANGED
        \\    /// The alert description will be stored in `alert`.
        \\
        ,
    },
    .{
        "",
        \\/// CHANGED: what the client shows for itself.
        \\pub const Mine = struct { identity: *const Identity, io: std.Io };
        \\
        \\/// CHANGED: a server's wish to know who the client is.
        \\const Asked = struct {
        \\    /// Null for one that has nothing to show, or whose key the server does not take: the server
        \\    /// then decides whether it goes on.
        \\    shown: ?struct { mine: Mine, scheme: tls.SignatureScheme },
        \\
        \\    fn parse(hsd: *tls.Decoder, mine: ?Mine) !Asked {
        \\        try hsd.ensure(1 + 2);
        \\        if (hsd.decode(u8) != 0) return error.TlsIllegalParameter; // a context is for later requests
        \\        var all_extd = try hsd.sub(hsd.decode(u16));
        \\        var schemes: []const u8 = "";
        \\        while (!all_extd.eof()) {
        \\            try all_extd.ensure(4);
        \\            const et = all_extd.decode(tls.ExtensionType);
        \\            var extd = try all_extd.sub(all_extd.decode(u16));
        \\            if (et != .signature_algorithms) continue;
        \\            try extd.ensure(2);
        \\            const list = try extd.sub(extd.decode(u16));
        \\            schemes = list.rest();
        \\        }
        \\        const m = mine orelse return .{ .shown = null };
        \\        const scheme = m.identity.schemeIn(schemes) orelse return .{ .shown = null };
        \\        return .{ .shown = .{ .mine = m, .scheme = scheme } };
        \\    }
        \\
        \\    /// Writes the messages that answer it, and how many records they took.
        \\    fn answer(asked: Asked, comptime P: type, output: *Writer, transcript: *P.Hash, pv: anytype, ccs: []const u8) !u64 {
        \\        try output.writeAll(ccs);
        \\        var buf: [2048]u8 = undefined;
        \\        var w: Sealed(P.AEAD) = .{ .output = output, .key = pv.client_handshake_key, .iv = pv.client_handshake_iv, .writer = .{
        \\            .buffer = &buf,
        \\            .vtable = &.{ .drain = Sealed(P.AEAD).drain },
        \\        } };
        \\        const shown = asked.shown orelse {
        \\            try Server.sayCertificate(&w.writer, transcript, &.{});
        \\            try w.writer.flush();
        \\            return w.seq;
        \\        };
        \\        try Server.sayCertificate(&w.writer, transcript, shown.mine.identity.chain);
        \\        try Server.sayVerify(&w.writer, transcript, shown.mine.io, shown.mine.identity, shown.scheme, .client);
        \\        try w.writer.flush();
        \\        return w.seq;
        \\    }
        \\};
        \\
        \\/// CHANGED: writes handshake messages as records.
        \\fn Sealed(comptime Aead: type) type {
        \\    return struct {
        \\        output: *Writer,
        \\        key: [Aead.key_length]u8,
        \\        iv: [Aead.nonce_length]u8,
        \\        seq: u64 = 0,
        \\        writer: Writer,
        \\
        \\        fn drain(w: *Writer, data: []const []const u8, _: usize) Writer.Error!usize {
        \\            const s: *@This() = @alignCast(@fieldParentPtr("writer", w));
        \\            // What does not fit in the buffer goes by itself.
        \\            const bytes = if (w.end > 0) w.buffered() else data[0];
        \\            const len = @min(bytes.len, 2048);
        \\            const buffer = try s.output.writableSliceGreedy(len + tls.record_header_len + 1 + Aead.tag_length);
        \\            const header = buffer[0..tls.record_header_len];
        \\            header.* = .{@backingInt(tls.ContentType.application_data)} ++ int(u16, @backingInt(tls.ProtocolVersion.tls_1_2)) ++
        \\                int(u16, @intCast(len + 1 + Aead.tag_length));
        \\            const inner = buffer[header.len..][0 .. len + 1];
        \\            @memcpy(inner[0..len], bytes[0..len]);
        \\            inner[len] = @backingInt(tls.ContentType.handshake);
        \\            var nonce = s.iv;
        \\            for (nonce[nonce.len - 8 ..], mem.toBytes(big(s.seq))) |*n, b| n.* ^= b;
        \\            Aead.encrypt(inner, buffer[header.len + inner.len ..][0..Aead.tag_length], inner, header, nonce, s.key);
        \\            s.output.advance(header.len + inner.len + Aead.tag_length);
        \\            s.seq += 1;
        \\            return w.consume(len);
        \\        }
        \\    };
        \\}
        \\
        \\
        ,
    },
    .{
        \\                cleartext_fragment_start = ctd.idx;
        \\
        ,
        \\                cleartext_fragment_start = cleartext_fragment_end -| (ctd.buf.len - ctd.idx); // CHANGED: counted from where `ctd` begins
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
