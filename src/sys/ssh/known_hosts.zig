//! OpenSSH's `known_hosts`: which host keys belong to which hosts. Lines are
//! `[@revoked|@cert-authority] patterns keytype base64 [comment]`; patterns are host names,
//! `[host]:port` for ports other than 22, wildcards (`*`, `?`), negations (`!pattern`), or
//! one hashed name (`|1|salt|hmac`, as `HashKnownHosts` writes). The key of a
//! `@cert-authority` line signs the certificates of its hosts (`checkCertificate`), and is
//! never a host's own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const keys = @import("keys.zig");
const certificate = @import("certificate.zig");
const known_hosts = @This();
const base64 = std.base64.standard;
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;

/// The file for all of the machine's users, which `ssh` reads after the user's own:
/// `/etc/ssh/ssh_known_hosts`, on Windows `%ProgramData%\ssh\ssh_known_hosts` (null without the
/// variable). In `gpa`, for the caller to free.
pub fn globalPath(
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    os: std.Target.Os.Tag,
) Allocator.Error!?[]u8 {
    if (os != .windows) return try gpa.dupe(u8, "/etc/ssh/ssh_known_hosts");
    const data = environ.get("ProgramData") orelse return null;
    if (!std.fs.path.isAbsoluteWindows(data)) return null;
    return try std.mem.concat(gpa, u8, &.{ data, "\\ssh\\ssh_known_hosts" });
}

pub const Match = enum {
    /// A line gives this key for the host.
    known,
    /// No line names the host.
    unknown,
    /// Lines name the host, with other keys: the key changed, or someone is in between.
    changed,
    /// The key is marked `@revoked`.
    revoked,
};

/// What `text` (a `known_hosts` file) says of `key` for `host` on `port`.
pub fn check(text: []const u8, host: []const u8, port: u16, key: keys.PublicKey) Match {
    var name_buffer: [300]u8 = undefined;
    const name = hostName(&name_buffer, host, port) orelse return .unknown;
    var result: Match = .unknown;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const entry = parse(line) orelse continue;
        if (entry.marker == .cert_authority or !hostsMatch(entry.patterns, name)) continue;
        const same = std.mem.eql(u8, entry.kind, key.algorithm()) and
            blobIs(entry.data, key.blob);
        if (entry.marker == .revoked) {
            if (same) return .revoked;
        } else if (same) {
            result = .known;
        } else if (result == .unknown) result = .changed;
    }
    return result;
}

pub const CertificateError = certificate.CheckError || error{Revoked};

/// Whether `cert` is good for `host` on `port` at `now` (seconds since the epoch): a
/// `@cert-authority` line names the host and the key that signed it, `Certificate.checkHost`
/// passes it, and neither that key nor the host's is `@revoked`. As ssh does, a line for the
/// name alone counts on any port.
pub fn checkCertificate(
    text: []const u8,
    host: []const u8,
    port: u16,
    cert: *const certificate.Certificate,
    now: i64,
) CertificateError!void {
    const key = cert.key();
    var trusted = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const entry = parse(line) orelse continue;
        if (entry.marker == .none or !hostOrPortMatch(entry.patterns, host, port)) continue;
        const signer = blobIs(entry.data, cert.signature_key);
        switch (entry.marker) {
            .none => unreachable,
            .cert_authority => if (signer) {
                trusted = true;
            },
            .revoked => if (signer or blobIs(entry.data, key.blob)) return error.Revoked,
        }
    }
    if (!trusted) return error.UntrustedAuthority;
    return cert.checkHost(host, now);
}

/// Whether `patterns` take `host` on `port`, or `host` alone.
fn hostOrPortMatch(patterns: []const u8, host: []const u8, port: u16) bool {
    for ([_]u16{ port, 22 }) |p| {
        var buffer: [300]u8 = undefined;
        if (hostsMatch(patterns, hostName(&buffer, host, p) orelse return false)) return true;
    }
    return false;
}

/// The key types `text` holds for `host` on `port` (as host key algorithms, the
/// preferred first), then the rest of `all`, in `out`: offering the known kinds first keeps
/// a server with several keys from showing one not on file. A host with a `@cert-authority`
/// line gets the certificate algorithms before all, if `out` has room for
/// `certificate.host_key_algorithms` beside `all`.
pub fn algorithms(
    text: []const u8,
    host: []const u8,
    port: u16,
    all: []const []const u8,
    out: [][]const u8,
) [][]const u8 {
    var name_buffer: [300]u8 = undefined;
    var n: usize = 0;
    if (out.len >= all.len + certificate.host_key_algorithms.len) {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const entry = parse(line) orelse continue;
            if (entry.marker != .cert_authority) continue;
            if (!hostOrPortMatch(entry.patterns, host, port)) continue;
            n = certificate.host_key_algorithms.len;
            @memcpy(out[0..n], &certificate.host_key_algorithms);
            break;
        }
    }
    if (hostName(&name_buffer, host, port)) |name| {
        for (all) |algorithm| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const entry = parse(line) orelse continue;
                if (entry.marker != .none or !hostsMatch(entry.patterns, name)) continue;
                if (!std.mem.eql(u8, entry.kind, keyType(algorithm))) continue;
                out[n] = algorithm;
                n += 1;
                break;
            }
        }
    }
    for (all) |algorithm| {
        for (out[0..n]) |taken| {
            if (std.mem.eql(u8, taken, algorithm)) break;
        } else {
            out[n] = algorithm;
            n += 1;
        }
    }
    return out[0..n];
}

/// The key type a host key algorithm signs with.
fn keyType(algorithm: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, algorithm, "rsa-sha2-")) "ssh-rsa" else algorithm;
}

/// Writes the line that records `key` for `host` on `port` (with its newline).
pub fn writeLine(w: *Io.Writer, host: []const u8, port: u16, key: keys.PublicKey) !void {
    var name_buffer: [300]u8 = undefined;
    const name = hostName(&name_buffer, host, port) orelse return error.NameTooLong;
    try w.print("{s} ", .{name});
    try key.writeLine(w, "");
    try w.writeByte('\n');
}

const Entry = struct {
    marker: Marker,
    patterns: []const u8,
    kind: []const u8,
    data: []const u8,

    const Marker = enum { none, revoked, cert_authority };
};

fn parse(raw: []const u8) ?Entry {
    const line = std.mem.trim(u8, raw, " \t\r\n");
    if (line.len == 0 or line[0] == '#') return null;
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    var first = fields.next() orelse return null;
    var marker: Entry.Marker = .none;
    if (first[0] == '@') {
        marker = if (std.mem.eql(u8, first, "@revoked"))
            .revoked
        else if (std.mem.eql(u8, first, "@cert-authority"))
            .cert_authority
        else
            return null;
        first = fields.next() orelse return null;
    }
    return .{
        .marker = marker,
        .patterns = first,
        .kind = fields.next() orelse return null,
        .data = fields.next() orelse return null,
    };
}

/// `host` as `known_hosts` names it: lowercase, and `[host]:port` unless the port is 22.
fn hostName(buffer: *[300]u8, host: []const u8, port: u16) ?[]const u8 {
    const name = (if (port == 22)
        std.fmt.bufPrint(buffer, "{s}", .{host})
    else
        std.fmt.bufPrint(buffer, "[{s}]:{d}", .{ host, port })) catch return null;
    return std.ascii.lowerString(name, name);
}

fn blobIs(data: []const u8, blob: []const u8) bool {
    var buffer: [2048]u8 = undefined;
    const size = base64.Decoder.calcSizeForSlice(data) catch return false;
    if (size != blob.len or size > buffer.len) return false;
    base64.Decoder.decode(buffer[0..size], data) catch return false;
    return std.mem.eql(u8, buffer[0..size], blob);
}

/// Whether the comma-separated `patterns` take `name`: one matches and no negated one
/// does.
fn hostsMatch(patterns: []const u8, name: []const u8) bool {
    if (std.mem.startsWith(u8, patterns, "|1|")) return hashedMatch(patterns[3..], name);
    var matched = false;
    var it = std.mem.splitScalar(u8, patterns, ',');
    while (it.next()) |pattern| {
        if (pattern.len > 0 and pattern[0] == '!') {
            if (glob(pattern[1..], name, true)) return false;
        } else if (glob(pattern, name, true)) matched = true;
    }
    return matched;
}

/// `salt|hmac`, both base64: HMAC-SHA1 of the name under the salt.
fn hashedMatch(field: []const u8, name: []const u8) bool {
    const bar = std.mem.indexOfScalar(u8, field, '|') orelse return false;
    var salt: [HmacSha1.key_length]u8 = undefined;
    var expected: [HmacSha1.mac_length]u8 = undefined;
    const salt_text = field[0..bar];
    const mac_text = field[bar + 1 ..];
    if ((base64.Decoder.calcSizeForSlice(salt_text) catch return false) != salt.len) return false;
    if ((base64.Decoder.calcSizeForSlice(mac_text) catch return false) != expected.len)
        return false;
    base64.Decoder.decode(&salt, salt_text) catch return false;
    base64.Decoder.decode(&expected, mac_text) catch return false;
    var mac: [HmacSha1.mac_length]u8 = undefined;
    HmacSha1.create(&mac, name, &salt);
    return std.crypto.timing_safe.eql([HmacSha1.mac_length]u8, mac, expected);
}

/// `*` and `?` wildcards; with `fold`, ASCII case is ignored. Internal.
pub fn glob(pattern: []const u8, name: []const u8, fold: bool) bool {
    var p: usize = 0;
    var n: usize = 0;
    // Where the last `*` was, and how much of the name it has taken: enough to go back to,
    // so a pattern of many stars stays quadratic.
    var star: ?usize = null;
    var taken: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            taken = n;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or pattern[p] == name[n] or
            (fold and std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))))
        {
            p += 1;
            n += 1;
        } else if (star) |s| {
            p = s + 1;
            taken += 1;
            n = taken;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

test glob {
    try testing.expect(glob("*.lan", "a.b.LAN", true));
    try testing.expect(!glob("*.lan", "a.b.LAN", false));
    try testing.expect(glob("a*b?c*", "axxbxbyczz", false));
    try testing.expect(!glob("a*b?c", "axxbxbycz", false));
    try testing.expect(glob("", "", false) and glob("**", "", false) and !glob("?", "", false));
    // Many stars, and no match: exponential when each was tried again.
    const as: [200]u8 = @splat('a');
    const stars: [30][2]u8 = @splat("*a".*);
    try testing.expect(!glob(@ptrCast(&stars), as[0..199] ++ "b", false));
}

/// A host key check against a `known_hosts` file, for `Client.Config.verify_host_key`
/// (with the verifier as the context).
pub const Verifier = struct {
    gpa: Allocator,
    io: Io,
    /// The file (relative to the working directory, or absolute); null for none, so that no new
    /// host can be recorded.
    path: ?[]const u8,
    /// Files read besides it, as if they were one with it, such as the machine's (`globalPath`).
    /// They are never written.
    more_paths: []const []const u8 = &.{},
    host: []const u8,
    port: u16 = 22,
    policy: Policy = .strict,
    /// Record a hash of the host's name in its place, as `HashKnownHosts` does, so that who reads
    /// the file does not learn it.
    hash: bool = false,
    /// What the file said, once checked (for messages).
    found: Match = .unknown,
    /// Why the certificate the host showed was not taken, if it was not (for messages).
    certificate_problem: ?CertificateError = null,
    /// Set when a new key was recorded.
    added: bool = false,
    /// The fingerprint of the key checked (for messages).
    fingerprint: []const u8 = "",
    fingerprint_buffer: [50]u8 = undefined,

    pub const Policy = enum {
        /// Only keys on file pass.
        strict,
        /// A host not on file passes and is recorded; a changed key never passes.
        accept_new,
    };

    pub fn check(context: ?*anyopaque, key: keys.PublicKey) bool {
        const v: *Verifier = @ptrCast(@alignCast(context.?));
        v.fingerprint = key.fingerprint(&v.fingerprint_buffer);
        const text = v.read() catch return false;
        defer v.gpa.free(text);
        v.found = known_hosts.check(text, v.host, v.port, key);
        switch (v.found) {
            .known => return true,
            .changed, .revoked => return false,
            .unknown => {
                if (v.policy != .accept_new) return false;
                v.append(key) catch return false;
                v.added = true;
                return true;
            },
        }
    }

    /// For `Client.Config.verify_host_certificate`: `known_hosts.checkCertificate`. A
    /// certificate that is no good leaves the key in it, which passes only if the file has it
    /// for the host (as ssh does too), and is never recorded.
    pub fn checkCertificate(
        context: ?*anyopaque,
        cert: *const certificate.Certificate,
    ) bool {
        const v: *Verifier = @ptrCast(@alignCast(context.?));
        const key = cert.key();
        v.fingerprint = key.fingerprint(&v.fingerprint_buffer);
        const text = v.read() catch return false;
        defer v.gpa.free(text);
        const now = Io.Timestamp.now(v.io, .real).toSeconds();
        if (known_hosts.checkCertificate(text, v.host, v.port, cert, now)) |_| {
            v.found = .known;
            return true;
        } else |err| {
            v.certificate_problem = err;
            v.found = if (err == error.Revoked)
                .revoked
            else
                known_hosts.check(text, v.host, v.port, key);
            return v.found == .known;
        }
    }

    /// The files' text (a missing one's is empty). One that cannot be read is an error, as it
    /// may revoke a key.
    pub fn read(v: *const Verifier) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(v.gpa);
        if (v.path) |path| try v.addFile(&text, path);
        for (v.more_paths) |path| try v.addFile(&text, path);
        return text.toOwnedSlice(v.gpa);
    }

    fn addFile(v: *const Verifier, text: *std.ArrayList(u8), path: []const u8) !void {
        const limit: Io.Limit = .limited(16 << 20);
        const one = Io.Dir.cwd().readFileAlloc(v.io, path, v.gpa, limit) catch |err|
            return if (err == error.FileNotFound) {} else err;
        defer v.gpa.free(one);
        try text.appendSlice(v.gpa, one);
        // The last line may lack its end.
        try text.append(v.gpa, '\n');
    }

    fn append(v: *const Verifier, key: keys.PublicKey) !void {
        const path = v.path orelse return error.NoFile;
        var buffer: [2400]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        w.writeByte('\n') catch unreachable;
        if (v.hash) {
            var name_buffer: [300]u8 = undefined;
            const name = hostName(&name_buffer, v.host, v.port) orelse return error.NameTooLong;
            var salt: [HmacSha1.key_length]u8 = undefined;
            v.io.random(&salt);
            var mac: [HmacSha1.mac_length]u8 = undefined;
            HmacSha1.create(&mac, name, &salt);
            try w.print("|1|{b64}|{b64} ", .{ &salt, &mac });
            try key.writeLine(&w, "");
            try w.writeByte('\n');
        } else try writeLine(&w, v.host, v.port, key);
        const cwd = Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(v.io, dir);
        const file = try cwd.createFile(v.io, path, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive, // or another that adds one at once writes over it
        });
        defer file.close(v.io);
        const end = try file.length(v.io);
        // The last line may lack its end.
        var last: [1]u8 = .{'\n'};
        if (end > 0) _ = try file.readPositionalAll(v.io, &last, end - 1);
        const start: usize = if (last[0] == '\n') 1 else 0;
        try file.writePositionalAll(v.io, w.buffered()[start..], end);
    }
};

const testing = std.testing;

test "known, unknown, changed, revoked; ports, wildcards, negation" {
    const a_blob = (keys.KeyPair.fromSeed(@splat(1))).publicBlob();
    const b_blob = (keys.KeyPair.fromSeed(@splat(2))).publicBlob();
    const c_blob = (keys.KeyPair.fromSeed(@splat(3))).publicBlob();
    const ka = try keys.PublicKey.parse(&a_blob);
    const kb = try keys.PublicKey.parse(&b_blob);
    const kc = try keys.PublicKey.parse(&c_blob);
    var buffer: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.writeAll("# comment\n\n");
    try writeLine(&w, "example.com", 22, ka);
    try writeLine(&w, "Example.com", 2222, kb);
    try w.writeAll("*.lan,!bad.lan ");
    try ka.writeLine(&w, "a comment");
    try w.writeAll("\n@revoked * ");
    try kb.writeLine(&w, "");
    try w.writeAll("\n@cert-authority *.ca ");
    try ka.writeLine(&w, "");
    try w.writeByte('\n');
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "[example.com]:2222 ssh-ed25519 ") != null);
    try testing.expectEqual(.known, check(text, "EXAMPLE.com", 22, ka));
    try testing.expectEqual(.changed, check(text, "example.com", 22, kc));
    try testing.expectEqual(.revoked, check(text, "example.com", 2222, kb));
    try testing.expectEqual(.changed, check(text, "example.com", 2222, kc));
    try testing.expectEqual(.unknown, check(text, "example.org", 22, ka));
    try testing.expectEqual(.known, check(text, "printer.lan", 22, ka));
    try testing.expectEqual(.unknown, check(text, "bad.lan", 22, ka));
    try testing.expectEqual(.unknown, check(text, "x.ca", 22, ka));
}

test "hashed names, as ssh-keygen -H writes them" {
    // `|1|` + base64(salt) + `|` + base64(HMAC-SHA1(salt, "[localhost]:2222")).
    const salt: [20]u8 = @splat(7);
    var mac: [20]u8 = undefined;
    HmacSha1.create(&mac, "[localhost]:2222", &salt);
    var salt_text: [28]u8 = undefined;
    var mac_text: [28]u8 = undefined;
    const kp: keys.KeyPair = .fromSeed(@splat(3));
    const blob = kp.publicBlob();
    const key = try keys.PublicKey.parse(&blob);
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("|1|{s}|{s} ", .{
        base64.Encoder.encode(&salt_text, &salt),
        base64.Encoder.encode(&mac_text, &mac),
    });
    try key.writeLine(&w, "");
    try testing.expectEqual(.known, check(w.buffered(), "localhost", 2222, key));
    try testing.expectEqual(.unknown, check(w.buffered(), "localhost", 22, key));
    // A line OpenSSH 10's ssh-keygen -H wrote for [localhost]:2222.
    const theirs =
        "|1|lo5QFFugFU1HuklJ758Gj+QhPiQ=|ajbkt5dgCaUf5qpL5B/8HOuVlgE= ssh-ed25519 " ++
        "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n";
    const entry = parse(theirs).?;
    var their_blob: [51]u8 = undefined;
    try base64.Decoder.decode(&their_blob, entry.data);
    const their_key = try keys.PublicKey.parse(&their_blob);
    try testing.expectEqual(.known, check(theirs, "localhost", 2222, their_key));
    try testing.expectEqual(.changed, check(theirs, "localhost", 2222, key));
    try testing.expectEqual(.unknown, check(theirs, "localhost", 2223, key));
}

test "a new host recorded by a hash of its name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "known" });
    defer testing.allocator.free(path);
    const long = keys.test_keys[3].public; // the longest kind
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const key = (try keys.parseLine(arena_state.allocator(), long)).?.key;
    for ([_]bool{ true, false }, [_][]const u8{ "one.lan", "two.lan" }) |hash, host| {
        var v: Verifier = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .path = path,
            .host = host,
            .policy = .accept_new,
            .hash = hash,
        };
        try testing.expect(Verifier.check(&v, key));
        try testing.expect(v.added);
        v.policy = .strict;
        try testing.expect(Verifier.check(&v, key));
        const text = try v.read();
        defer testing.allocator.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "one.lan") == null);
        try testing.expectEqual(!hash, std.mem.indexOf(u8, text, "two.lan") != null);
    }
}

test globalPath {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    for ([_]struct { ?[]const u8, std.Target.Os.Tag, ?[]const u8 }{
        .{ null, .linux, "/etc/ssh/ssh_known_hosts" },
        .{ null, .macos, "/etc/ssh/ssh_known_hosts" },
        .{ null, .windows, null },
        .{ "data", .windows, null },
        .{ "C:\\ProgramData", .windows, "C:\\ProgramData\\ssh\\ssh_known_hosts" },
    }) |case| {
        if (case[0]) |data| try environ.put("ProgramData", data);
        const path = try globalPath(testing.allocator, &environ, case[1]);
        defer if (path) |p| testing.allocator.free(p);
        if (case[2]) |want|
            try testing.expectEqualStrings(want, path.?)
        else
            try testing.expectEqual(null, path);
    }
}

test "the machine's file: read after the user's, never written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const own = try std.fs.path.join(arena, &.{ dir, "own" });
    const global = try std.fs.path.join(arena, &.{ dir, "global" });
    const blobs = [_][51]u8{
        keys.KeyPair.fromSeed(@splat(1)).publicBlob(),
        keys.KeyPair.fromSeed(@splat(2)).publicBlob(),
    };
    const good: keys.PublicKey = try .parse(&blobs[0]);
    const other: keys.PublicKey = try .parse(&blobs[1]);
    var line: Io.Writer.Allocating = .init(arena);
    try writeLine(&line.writer, "h.lan", 22, good);
    const good_line = line.written();
    const revoked = try std.mem.concat(arena, u8, &.{ "@revoked ", good_line });
    for ([_]struct { ?[]const u8, ?[]const u8, []const u8, Match }{
        // The user's, the machine's, the host asked for, and what they say of `good`.
        .{ "", good_line, "h.lan", .known },
        .{ null, good_line, "h.lan", .known },
        .{ good_line, null, "h.lan", .known },
        .{ good_line, revoked, "h.lan", .revoked },
        .{ revoked, good_line, "h.lan", .revoked },
        .{ null, good_line, "new.lan", .unknown },
    }) |case| {
        const mine, const machines, const host, const want = case;
        const cwd = tmp.dir;
        cwd.deleteFile(testing.io, "own") catch {};
        cwd.deleteFile(testing.io, "global") catch {};
        if (mine) |text| try cwd.writeFile(testing.io, .{ .sub_path = "own", .data = text });
        if (machines) |text| try cwd.writeFile(testing.io, .{ .sub_path = "global", .data = text });
        var v: Verifier = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .path = if (mine == null) null else own,
            .more_paths = &.{global},
            .host = host,
            .policy = .accept_new,
        };
        try testing.expectEqual(want == .known, Verifier.check(&v, good));
        try testing.expectEqual(want, v.found);
        try testing.expect(!v.added);
        // Another key for a host the machine's file has is a changed one, not a new one.
        if (want == .known) {
            try testing.expect(!Verifier.check(&v, other));
            try testing.expectEqual(.changed, v.found);
        }
        const kept = tmp.dir.readFileAlloc(testing.io, "global", arena, .unlimited) catch null;
        if (machines) |text| try testing.expectEqualStrings(text, kept.?);
        try testing.expectEqual(machines == null, kept == null);
    }
    // A new host goes into the user's.
    var v: Verifier = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .path = own,
        .more_paths = &.{global},
        .host = "new.lan",
        .policy = .accept_new,
    };
    try testing.expect(Verifier.check(&v, other));
    try testing.expect(v.added);
    const kept = try tmp.dir.readFileAlloc(testing.io, "global", arena, .unlimited);
    try testing.expectEqualStrings(good_line, kept);
}

test algorithms {
    const kp: keys.KeyPair = .fromSeed(@splat(4));
    const blob = kp.publicBlob();
    const key = try keys.PublicKey.parse(&blob);
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.writeAll("host ssh-rsa AAAA\n");
    try writeLine(&w, "other", 22, key);
    var out: [8][]const u8 = undefined;
    const all = [_][]const u8{ "ssh-ed25519", "rsa-sha2-512", "rsa-sha2-256" };
    const got = algorithms(w.buffered(), "host", 22, &all, &out);
    try testing.expectEqualStrings("rsa-sha2-512", got[0]);
    try testing.expectEqualStrings("rsa-sha2-256", got[1]);
    try testing.expectEqualStrings("ssh-ed25519", got[2]);
}
