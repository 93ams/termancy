//! OpenSSH certificates (PROTOCOL.certkeys), first those of users: a key signed by a
//! certificate authority, for some principals (user names), for a time, under some options,
//! as `ssh-keygen -s ca -I id -n alice -V +1h key.pub` makes them. A server that trusts the
//! CA (sshd's `TrustedUserCAKeys`) lets the key in as any of its principals.
//!
//! `parse` reads certificates of every key kind `keys` knows, and
//! `parseLine` the line of a `-cert.pub` file; `Client` logs in with them, and `Server`
//! lets them in. `Certificate.check` does every check sshd does for a user certificate: its
//! type, a trusted CA (any key kind `keys` verifies, but not itself a certificate), the
//! CA's signature over the whole certificate, the user among its principals (an empty list
//! is refused), the validity window, and its critical options: `force-command` (returned,
//! for the server to run instead), `source-address` (checked), and `verify-required` (returned,
//! as is the extension `no-touch-required`: what a security key must say of its user; another
//! key says nothing, so that the first refuses it); any other critical option
//! refuses the certificate. Its `permit-agent-forwarding`, `permit-port-forwarding`, and
//! `permit-pty` extensions are returned as `Permits`, which `Server` holds the login to;
//! other extensions are ignored. A CA that is a security key must have been touched.
//!
//! A host certificate (`ssh-keygen -h -s ca -I id -n db.lan key.pub`) is a server's key
//! signed the same way, for host names. `known_hosts` decides which authorities are trusted
//! for a host (`@cert-authority` lines), and `Certificate.checkHost` checks the rest.

const std = @import("std");
const listening = @import("../system/listen.zig");
const Io = std.Io;
const wire = @import("wire.zig");
const keys = @import("keys.zig");

/// What a certificate's type (and algorithm) adds to its key's.
pub const suffix = "-cert-v01@openssh.com";

/// The host key algorithms a client may offer to be shown a host certificate, best first.
pub const host_key_algorithms = [_][]const u8{
    "ssh-ed25519" ++ suffix,
    "ecdsa-sha2-nistp256" ++ suffix,
    "ecdsa-sha2-nistp384" ++ suffix,
    "sk-ssh-ed25519" ++ suffix,
    "sk-ecdsa-sha2-nistp256" ++ suffix,
    "rsa-sha2-512" ++ suffix,
    "rsa-sha2-256" ++ suffix,
    keys.MldsaEd25519.name ++ short_suffix,
};

/// What it is for `ssh-mldsa44-ed25519`, whose names are not OpenSSH's own.
const short_suffix = "-cert";

/// What ends the names of security keys' keys, where a certificate's has its suffix.
const vendor = "@openssh.com";

/// The type (and algorithm) of certificates for keys that sign with `algorithm`, in two parts.
pub fn typeFor(algorithm: []const u8) [2][]const u8 {
    if (std.mem.startsWith(u8, algorithm, "sk-") and std.mem.endsWith(u8, algorithm, vendor))
        return .{ algorithm[0 .. algorithm.len - vendor.len], suffix };
    const short = std.mem.eql(u8, algorithm, keys.MldsaEd25519.name);
    return .{ algorithm, if (short) short_suffix else suffix };
}

/// What a certificate's type or algorithm is without its suffix; null for a plain key's.
pub fn withoutSuffix(algorithm: []const u8) ?[]const u8 {
    inline for (.{ keys.SecurityKey.ed25519_name, keys.SecurityKey.ecdsa_name }) |name| {
        const certified = name[0 .. name.len - vendor.len] ++ suffix;
        if (std.mem.eql(u8, algorithm, certified)) return name;
    }
    if (std.mem.startsWith(u8, algorithm, "sk-")) return null;
    const plain = if (std.mem.endsWith(u8, algorithm, suffix))
        algorithm[0 .. algorithm.len - suffix.len]
    else if (std.mem.endsWith(u8, algorithm, short_suffix))
        algorithm[0 .. algorithm.len - short_suffix.len]
    else
        return null;
    return if (std.mem.endsWith(u8, algorithm, typeFor(plain)[1])) plain else null;
}

pub const user_type = 1;
pub const host_type = 2;

/// A parsed certificate; its slices borrow from the blob.
pub const Certificate = struct {
    /// The certified key's blob, as `keys.PublicKey` takes it; see `key`. Large enough for
    /// `ssh-mldsa44-ed25519`, and for RSA keys of 8192 bits, the largest `keys` verifies with.
    key_blob: [keys.PublicKey.max_blob]u8,
    key_blob_len: usize,
    key_kind: keys.PublicKey.Kind,
    serial: u64,
    /// `user_type` or `host_type`.
    type: u32,
    key_id: []const u8,
    /// The principals, packed as SSH strings; see `principals`.
    principals_raw: []const u8,
    /// Seconds since the epoch: valid from `valid_after` up to (not at) `valid_before`.
    valid_after: u64,
    valid_before: u64,
    critical_options: []const u8,
    extensions: []const u8,
    /// The CA's public key blob.
    signature_key: []const u8,
    /// The CA's signature, wire form.
    signature: []const u8,
    /// What the signature covers: the blob up to the signature.
    signed: []const u8,

    /// The principals, one by one.
    pub fn principals(c: *const Certificate) Principals {
        return .{ .r = .init(c.principals_raw) };
    }

    /// The certified key; borrows `c`.
    pub fn key(c: *const Certificate) keys.PublicKey {
        return .{ .blob = c.key_blob[0..c.key_blob_len], .kind = c.key_kind };
    }

    /// Checks the certificate for a login as `user`; see the module's description.
    pub fn check(c: *const Certificate, options: CheckOptions) CheckError!Checked {
        if (c.type != user_type) return error.NotUserCertificate;
        const ca = for (options.trusted_cas) |trusted| {
            if (std.mem.eql(u8, trusted.blob, c.signature_key)) break trusted;
        } else return error.UntrustedAuthority;
        ca.verify(c.signature, c.signed) catch return error.BadSignature;
        var it = c.principals();
        var any = false;
        while (it.next() catch return error.Malformed) |name| {
            any = true;
            if (std.mem.eql(u8, name, options.user)) break;
        } else return if (any) error.PrincipalMismatch else error.NoPrincipals;
        try c.checkTime(options.now);
        var checked: Checked = .{};
        var r: wire.Reader = .init(c.critical_options);
        while (!r.done()) {
            const name = r.string() catch return error.Malformed;
            const raw = r.string() catch return error.Malformed;
            if (std.mem.eql(u8, name, "verify-required")) {
                if (raw.len > 0) return error.Malformed;
                checked.user.verified = true;
                continue;
            }
            var data: wire.Reader = .init(raw);
            const value = data.string() catch return error.Malformed;
            if (std.mem.eql(u8, name, "force-command")) {
                checked.force_command = value;
            } else if (std.mem.eql(u8, name, "source-address")) {
                const from = options.remote orelse return error.SourceAddressMismatch;
                if (!addressListed(value, from)) return error.SourceAddressMismatch;
            } else return error.UnknownCriticalOption;
        }
        var extensions: wire.Reader = .init(c.extensions);
        while (!extensions.done()) {
            const name = extensions.string() catch return error.Malformed;
            _ = extensions.string() catch return error.Malformed;
            const p = &checked.permits;
            if (std.mem.eql(u8, name, "permit-agent-forwarding")) p.agent_forwarding = true;
            if (std.mem.eql(u8, name, "permit-port-forwarding")) p.port_forwarding = true;
            if (std.mem.eql(u8, name, "permit-pty")) p.pty = true;
            if (std.mem.eql(u8, name, "no-touch-required")) checked.user.touch = false;
        }
        return checked;
    }

    /// Checks everything of a host certificate but whether its authority, `signature_key`, is
    /// trusted for the host: its type, the authority's signature, the validity window, and
    /// `host` (without its port) among its principals, whole: a wildcard there is no match, as
    /// under OpenSSH 10.0. No principals (which that ssh takes for any host) refuses it, and
    /// so does any critical option, as there are none for hosts.
    pub fn checkHost(c: *const Certificate, host: []const u8, now: i64) CheckError!void {
        if (c.type != host_type) return error.NotHostCertificate;
        const ca = keys.PublicKey.parse(c.signature_key) catch return error.UntrustedAuthority;
        ca.verify(c.signature, c.signed) catch return error.BadSignature;
        try c.checkTime(now);
        if (c.critical_options.len > 0) return error.UnknownCriticalOption;
        var it = c.principals();
        var any = false;
        while (it.next() catch return error.Malformed) |name| {
            any = true;
            if (std.ascii.eqlIgnoreCase(name, host)) return;
        }
        return if (any) error.PrincipalMismatch else error.NoPrincipals;
    }

    fn checkTime(c: *const Certificate, now: i64) CheckError!void {
        if (now < 0 or @as(u64, @intCast(now)) < c.valid_after) return error.NotYetValid;
        if (@as(u64, @intCast(now)) >= c.valid_before) return error.Expired;
    }
};

pub const Principals = struct {
    r: wire.Reader,

    pub fn next(p: *Principals) wire.Error!?[]const u8 {
        if (p.r.done()) return null;
        return try p.r.string();
    }
};

/// What `Certificate.check` checks against.
pub const CheckOptions = struct {
    /// The CA keys trusted to sign user certificates.
    trusted_cas: []const keys.PublicKey,
    /// The name they log in as.
    user: []const u8,
    /// Seconds since the epoch.
    now: i64,
    /// Where they connect from, for `source-address`; null refuses a certificate with one.
    remote: ?Io.net.IpAddress = null,
};

/// What a certificate that passes `check` asks of the server.
pub const Checked = struct {
    /// Run this instead of what they ask.
    force_command: ?[]const u8 = null,
    /// The extensions it grants; anything it does not name is refused.
    permits: Permits = .{},
    /// What the login's signature must say of whoever uses the key, if a security key holds it.
    user: keys.UserCheck = .{},
};

/// What a login may do beyond running its command: what a certificate's `permit-*`
/// extensions grant (`ssh-keygen -s` grants all by default; `-O clear` none). A login
/// by a plain key may do all of it.
pub const Permits = struct {
    agent_forwarding: bool = false,
    port_forwarding: bool = false,
    pty: bool = false,

    pub const all: Permits = .{ .agent_forwarding = true, .port_forwarding = true, .pty = true };
};

pub const CheckError = error{
    NotUserCertificate,
    NotHostCertificate,
    UntrustedAuthority,
    BadSignature,
    NoPrincipals,
    PrincipalMismatch,
    NotYetValid,
    Expired,
    UnknownCriticalOption,
    SourceAddressMismatch,
    Malformed,
};

/// Reads a certificate's blob; an error.UnsupportedKey for a plain key's.
pub fn parse(blob: []const u8) keys.Error!Certificate {
    var r: wire.Reader = .init(blob);
    const kind = try r.string();
    const plain = withoutSuffix(kind) orelse return error.UnsupportedKey;
    _ = try r.string(); // nonce
    // The key: its fields as in its own blob, one string for Ed25519 (with ML-DSA
    // or not) and two for the rest; security keys add the application.
    const start = r.index;
    _ = try r.string();
    if (!std.mem.endsWith(u8, plain, "-ed25519")) _ = try r.string();
    if (std.mem.eql(u8, plain, keys.SecurityKey.ecdsa_name)) _ = try r.string();
    const fields = blob[start..r.index];
    var c: Certificate = undefined;
    c.key_blob_len = 4 + plain.len + fields.len;
    if (c.key_blob_len > c.key_blob.len) return error.UnsupportedKey;
    std.mem.writeInt(u32, c.key_blob[0..4], @intCast(plain.len), .big);
    @memcpy(c.key_blob[4..][0..plain.len], plain);
    @memcpy(c.key_blob[4 + plain.len ..][0..fields.len], fields);
    c.key_kind = (try keys.PublicKey.parse(c.key_blob[0..c.key_blob_len])).kind;
    c.serial = try int64(&r);
    c.type = try r.int();
    c.key_id = try r.string();
    c.principals_raw = try r.string();
    c.valid_after = try int64(&r);
    c.valid_before = try int64(&r);
    c.critical_options = try r.string();
    c.extensions = try r.string();
    _ = try r.string(); // reserved
    c.signature_key = try r.string();
    c.signed = blob[0..r.index];
    c.signature = try r.string();
    if (!r.done()) return error.InvalidKey;
    return c;
}

/// The certificate in `line` (`type base64 [comment]`, as `ssh-keygen -s` writes a
/// `-cert.pub` file), as the blob `parse` takes; null when there is none.
pub fn parseLine(arena: std.mem.Allocator, line: []const u8) std.mem.Allocator.Error!?[]u8 {
    var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const kind = fields.next() orelse return null;
    const data = fields.next() orelse return null;
    const base64 = std.base64.standard.Decoder;
    const blob = try arena.alloc(u8, base64.calcSizeForSlice(data) catch return null);
    base64.decode(blob, data) catch return null;
    _ = parse(blob) catch return null;
    var r: wire.Reader = .init(blob);
    if (!std.mem.eql(u8, r.string() catch return null, kind)) return null;
    return blob;
}

fn int64(r: *wire.Reader) wire.Error!u64 {
    return std.mem.readInt(u64, (try r.take(8))[0..8], .big);
}

/// Whether `from` is in `list`: addresses and CIDR blocks, comma-separated, as
/// `source-address` writes them.
pub fn addressListed(list: []const u8, from: Io.net.IpAddress) bool {
    const ip = listening.unmapped(from);
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " ");
        const slash = std.mem.indexOfScalar(u8, entry, '/');
        const text = entry[0 .. slash orelse entry.len];
        const net = Io.net.IpAddress.parse(text, 0) catch continue;
        const want, const have = switch (net) {
            .ip4 => |a| .{ a.bytes[0..], switch (ip) {
                .ip4 => |b| b.bytes[0..],
                .ip6 => continue,
            } },
            .ip6 => |a| .{ a.bytes[0..], switch (ip) {
                .ip6 => |b| b.bytes[0..],
                .ip4 => continue,
            } },
        };
        const all = want.len * 8;
        const bits = if (slash) |s|
            std.fmt.parseInt(usize, entry[s + 1 ..], 10) catch continue
        else
            all;
        if (bits > all) continue;
        if (prefixEql(want, have, bits)) return true;
    }
    return false;
}

fn prefixEql(a: []const u8, b: []const u8, bits: usize) bool {
    const whole = bits / 8;
    if (!std.mem.eql(u8, a[0..whole], b[0..whole])) return false;
    const rest: u3 = @intCast(bits % 8);
    if (rest == 0) return true;
    const mask = @as(u8, 0xff) << @intCast(8 - @as(u4, rest));
    return a[whole] & mask == b[whole] & mask;
}

const testing = std.testing;

/// What `buildForTest` puts in a certificate.
pub const TestFields = struct {
    type: u32 = user_type,
    principals: []const []const u8 = &.{"alice"},
    valid_after: u64 = 0,
    valid_before: u64 = std.math.maxInt(u64),
    critical: []const [2][]const u8 = &.{},
    extensions: []const []const u8 = &.{},
};

/// Builds a certificate for `subject`, signed by `ca`; for tests.
pub fn buildForTest(
    gpa: std.mem.Allocator,
    subject: keys.KeyPair,
    ca: keys.KeyPair,
    fields: TestFields,
) ![]u8 {
    var b: wire.Builder = .init(gpa);
    errdefer b.deinit();
    try b.string("ssh-ed25519" ++ suffix);
    try b.string("nonce-nonce-nonce-nonce-nonce-32");
    const blob = subject.publicBlob();
    try b.string(blob[19..51]);
    try b.raw(&std.mem.toBytes(std.mem.nativeToBig(u64, 7)));
    try b.int(fields.type);
    try b.string("test-id");
    var p: wire.Builder = .init(gpa);
    defer p.deinit();
    for (fields.principals) |name| try p.string(name);
    try b.string(p.bytes());
    try b.raw(&std.mem.toBytes(std.mem.nativeToBig(u64, fields.valid_after)));
    try b.raw(&std.mem.toBytes(std.mem.nativeToBig(u64, fields.valid_before)));
    var o: wire.Builder = .init(gpa);
    defer o.deinit();
    for (fields.critical) |pair| {
        try o.string(pair[0]);
        var v: wire.Builder = .init(gpa);
        defer v.deinit();
        try v.string(pair[1]);
        try o.string(v.bytes());
    }
    try b.string(o.bytes());
    var e: wire.Builder = .init(gpa);
    defer e.deinit();
    for (fields.extensions) |name| {
        try e.string(name);
        try e.string("");
    }
    try b.string(e.bytes());
    try b.string(""); // reserved
    try b.string(&ca.publicBlob());
    try b.string(&ca.sign(b.bytes()));
    return b.list.toOwnedSlice(gpa);
}

fn testKey(seed: u8) keys.KeyPair {
    return .fromSeed(@splat(seed));
}

/// User certificates `ssh-keygen -s testdata/ecdsa256 -I id -n gil` made for the keys in
/// `keys.test_keys`, in its order. For tests.
pub const test_certificates = [_][]const u8{
    @embedFile("testdata/ecdsa256-cert.pub"),
    @embedFile("testdata/ecdsa384-cert.pub"),
    @embedFile("testdata/rsa2048-cert.pub"),
    @embedFile("testdata/mldsa44-cert.pub"),
};

test "certificates ssh-keygen made for ECDSA, RSA, and ML-DSA keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const authority = (try keys.parseLine(arena, keys.test_keys[0].public)).?.key;
    for (keys.test_keys[0..4], test_certificates) |pair, line| {
        const blob = (try parseLine(arena, line)).?;
        const c = try parse(blob);
        const public = (try keys.parseLine(arena, pair.public)).?.key;
        try testing.expect(c.key().eql(public));
        try testing.expectEqual(public.kind, c.key_kind);
        _ = try c.check(.{ .trusted_cas = &.{authority}, .user = "gil", .now = 1 });
        // Cut short, it is no certificate.
        try testing.expectError(error.Malformed, parse(blob[0 .. blob.len - 1]));
        try testing.expectError(error.UnsupportedKey, parse(public.blob));
        try testing.expectEqual(null, try parseLine(arena, pair.public));
    }
}

test "certificates ssh-keygen made for security keys' keys, and what they ask" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const authority = (try keys.parseLine(arena, keys.test_keys[0].public)).?.key;
    const options: CheckOptions = .{ .trusted_cas = &.{authority}, .user = "gil", .now = 1 };
    for (keys.SecurityKey.test_keys, [_]bool{ false, true }) |file, verified| {
        const blob = (try parseLine(arena, file.certificate)).?;
        const c = try parse(blob);
        try testing.expect(c.key().eql((try keys.parseLine(arena, file.public)).?.key));
        const checked = try c.check(options);
        try testing.expectEqual(keys.UserCheck{ .verified = verified }, checked.user);
        try testing.expectError(error.Malformed, parse(blob[0 .. blob.len - 1]));
        try testing.expectEqual(null, try parseLine(arena, file.public));
    }
    const untouched = try buildForTest(arena, testKey(2), testKey(1), .{
        .extensions = &.{"no-touch-required"},
    });
    const ca_blob = testKey(1).publicBlob();
    const checked = try (try parse(untouched)).check(.{
        .trusted_cas = &.{try keys.PublicKey.parse(&ca_blob)},
        .user = "alice",
        .now = 1,
    });
    try testing.expectEqual(keys.UserCheck{ .touch = false }, checked.user);
}

test "a user certificate: accepted for its principals, in its window, from its CA" {
    const gpa = testing.allocator;
    const authority = testKey(1);
    const ca_blob = authority.publicBlob();
    const trusted = [_]keys.PublicKey{try keys.PublicKey.parse(&ca_blob)};
    const user_key = testKey(2);
    const blob = try buildForTest(gpa, user_key, authority, .{
        .principals = &.{ "root", "alice" },
        .valid_after = 100,
        .valid_before = 200,
        .critical = &.{.{ "force-command", "uptime" }},
        .extensions = &.{ "permit-pty", "permit-X11-forwarding" },
    });
    defer gpa.free(blob);
    const c = try parse(blob);
    try testing.expectEqualSlices(u8, &user_key.publicBlob(), c.key().blob);
    try testing.expectEqualStrings("test-id", c.key_id);
    try testing.expectEqual(7, c.serial);
    const checked = try c.check(.{ .trusted_cas = &trusted, .user = "alice", .now = 150 });
    try testing.expectEqualStrings("uptime", checked.force_command.?);
    // Only what it names: a terminal, no forwarding.
    try testing.expectEqual(Permits{ .pty = true }, checked.permits);
    try testing.expectError(error.PrincipalMismatch, c.check(.{
        .trusted_cas = &trusted,
        .user = "bob",
        .now = 150,
    }));
    try testing.expectError(error.NotYetValid, c.check(.{
        .trusted_cas = &trusted,
        .user = "alice",
        .now = 99,
    }));
    try testing.expectError(error.Expired, c.check(.{
        .trusted_cas = &trusted,
        .user = "alice",
        .now = 200,
    }));
    const other_blob = testKey(3).publicBlob();
    const other = [_]keys.PublicKey{try keys.PublicKey.parse(&other_blob)};
    try testing.expectError(error.UntrustedAuthority, c.check(.{
        .trusted_cas = &other,
        .user = "alice",
        .now = 150,
    }));
}

test "certificates refused: tampered, host, no principals, unknown option, wrong source" {
    const gpa = testing.allocator;
    const authority = testKey(1);
    const ca_blob = authority.publicBlob();
    const trusted = [_]keys.PublicKey{try keys.PublicKey.parse(&ca_blob)};
    const opts: CheckOptions = .{ .trusted_cas = &trusted, .user = "alice", .now = 1 };

    const good = try buildForTest(gpa, testKey(2), authority, .{});
    defer gpa.free(good);
    const tampered = try gpa.dupe(u8, good);
    defer gpa.free(tampered);
    // A byte of the principal "alice", inside what the CA signed.
    const at = std.mem.indexOf(u8, tampered, "alice").?;
    tampered[at] = 'b';
    try testing.expectError(error.BadSignature, (try parse(tampered)).check(.{
        .trusted_cas = &trusted,
        .user = "blice",
        .now = 1,
    }));

    const host = try buildForTest(gpa, testKey(2), authority, .{ .type = host_type });
    defer gpa.free(host);
    try testing.expectError(error.NotUserCertificate, (try parse(host)).check(opts));

    const nobody = try buildForTest(gpa, testKey(2), authority, .{ .principals = &.{} });
    defer gpa.free(nobody);
    try testing.expectError(error.NoPrincipals, (try parse(nobody)).check(opts));

    const unknown = try buildForTest(gpa, testKey(2), authority, .{
        .critical = &.{.{ "no-such-option", "" }},
    });
    defer gpa.free(unknown);
    try testing.expectError(error.UnknownCriticalOption, (try parse(unknown)).check(opts));

    const sourced = try buildForTest(gpa, testKey(2), authority, .{
        .critical = &.{.{ "source-address", "10.0.0.0/8,::1" }},
    });
    defer gpa.free(sourced);
    const c = try parse(sourced);
    try testing.expectError(error.SourceAddressMismatch, c.check(opts));
    var from = opts;
    from.remote = try Io.net.IpAddress.parse("10.1.2.3", 22);
    _ = try c.check(from);
    from.remote = try Io.net.IpAddress.parse("11.1.2.3", 22);
    try testing.expectError(error.SourceAddressMismatch, c.check(from));
    from.remote = try Io.net.IpAddress.parse("::1", 22);
    _ = try c.check(from);

    try testing.expectError(error.UnsupportedKey, parse(&testKey(2).publicBlob()));
    try testing.expectError(error.Malformed, parse(good[0 .. good.len - 1]));
}

test addressListed {
    const ip = struct {
        fn f(text: []const u8) Io.net.IpAddress {
            return Io.net.IpAddress.parse(text, 0) catch unreachable;
        }
    }.f;
    try testing.expect(addressListed("192.168.1.0/24", ip("192.168.1.77")));
    try testing.expect(!addressListed("192.168.1.0/24", ip("192.168.2.1")));
    try testing.expect(addressListed("192.168.0.0/23", ip("192.168.1.1")));
    try testing.expect(addressListed("1.2.3.4", ip("::ffff:1.2.3.4")));
    try testing.expect(addressListed("0.0.0.0/0", ip("8.8.8.8")));
    try testing.expect(addressListed("fe80::/10", ip("fe80::1")));
    try testing.expect(!addressListed("fe80::/10, junk, 1.2.3.4/40", ip("fec0::1")));
}

test withoutSuffix {
    try testing.expectEqualStrings("ssh-rsa", withoutSuffix("ssh-rsa" ++ suffix).?);
    const name = keys.MldsaEd25519.name;
    try testing.expectEqualStrings(name, withoutSuffix(name ++ short_suffix).?);
    for ([_][]const u8{ name ++ suffix, "ssh-rsa" ++ short_suffix, name, "ssh-rsa" }) |other|
        try testing.expectEqual(null, withoutSuffix(other));
}

test "security keys' certificates have names of their own" {
    inline for (.{ keys.SecurityKey.ed25519_name, keys.SecurityKey.ecdsa_name }) |name| {
        const certified = comptime name[0 .. name.len - vendor.len] ++ suffix;
        const both = try std.mem.concat(testing.allocator, u8, &typeFor(name));
        defer testing.allocator.free(both);
        try testing.expectEqualStrings(certified, both);
        try testing.expectEqualStrings(name, withoutSuffix(certified).?);
        for ([_][]const u8{ name, name ++ suffix, "x" ++ certified, certified ++ short_suffix }) |n|
            try testing.expect(!std.mem.startsWith(u8, withoutSuffix(n) orelse "", "sk-"));
    }
}

test "a certificate for another encoding of a key, which would not be the revoked one" {
    var b: wire.Builder = .init(testing.allocator);
    defer b.deinit();
    for ([_][]const u8{ "\x00\x81", "\x00\x00\x81" }) |modulus| {
        b.list.clearRetainingCapacity();
        for ([_][]const u8{ "ssh-rsa" ++ suffix, "nonce", "\x03", modulus }) |s| try b.string(s);
        try b.raw(&@as([8]u8, @splat(0)));
        try b.int(user_type);
        for ([_][]const u8{ "id", "" }) |s| try b.string(s);
        try b.raw(&@as([16]u8, @splat(0)));
        for ([_][]const u8{ "", "", "", "ca", "signature" }) |s| try b.string(s);
        const parsed = parse(b.bytes());
        if (modulus.len == 2) _ = try parsed else try testing.expectError(error.InvalidKey, parsed);
    }
}
