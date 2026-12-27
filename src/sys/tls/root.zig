//! TLS that agrees on HTTP/2 (ALPN, RFC 7301), for gRPC: `Client` is std's but for that. Only
//! what names `sys.grpc.tls` has any of it in its program.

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
};

test "the copy is std's, but for the changes" {
    const gpa = testing.allocator;
    const copy = @embedFile("Client.zig");
    // After its own comment.
    var text = try gpa.dupe(u8, copy[std.mem.indexOf(u8, copy, "\n\n").? + 2 ..]);
    defer gpa.free(text);
    for (changes) |change| {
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
