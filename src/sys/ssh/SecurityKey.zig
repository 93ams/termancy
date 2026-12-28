//! A key that a security key holds (OpenSSH's PROTOCOL.u2f): `sk-ssh-ed25519@openssh.com` or
//! `sk-ecdsa-sha2-nistp256@openssh.com`, as `ssh-keygen -t ed25519-sk` makes them. What the file
//! has of the private half is only the handle by which the security key finds it, so that `sign`
//! needs the security key itself, over `ctap`:
//!
//! ```zig
//! var hid: ctap.Hidraw = try .open(io, paths[0]);
//! defer hid.close();
//! var channel = try key.find(gpa, io, &.{hid.device()});
//! const signature = try key.sign(gpa, &channel, data, .{ .pin = pin });
//! ```
//!
//! What is signed is not the data but its hash, with that of the application the key was made
//! for, how often the security key signed, and whether somebody touched it (`keys.UserCheck`).

const SecurityKey = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const keys = @import("keys.zig");
const wire = @import("wire.zig");
const ctap = @import("../security/ctap.zig");
const windows_hello = @import("../security/windows_hello.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const ed25519_name = "sk-ssh-ed25519@openssh.com";
pub const ecdsa_name = "sk-ecdsa-sha2-nistp256@openssh.com";

/// The public key's wire form.
blob: []const u8,
/// What the key was made to need (`touch` and `verify`, among others).
flags: u8,
/// The credential's ID.
handle: []const u8,

const touch = 0x01;
const verify = 0x04;

/// What the security key adds to a signature: its flags, and its count of signatures.
pub const answer_length = 1 + 4;
pub const signed_length = Sha256.digest_length + answer_length + Sha256.digest_length;

/// What a security key signs for `data`; `answer` as it says.
pub fn signedData(
    application: []const u8,
    answer: *const [answer_length]u8,
    data: []const u8,
) [signed_length]u8 {
    var out: [signed_length]u8 = undefined;
    Sha256.hash(application, out[0..32], .{});
    out[32..][0..answer_length].* = answer.*;
    Sha256.hash(data, out[32 + answer_length ..], .{});
    return out;
}

/// What the flags of a signature say.
pub fn userCheck(flags: u8) keys.UserCheck {
    return .{ .touch = flags & touch != 0, .verified = flags & verify != 0 };
}

pub const SignError = ctap.CommandError || keys.Error;

pub const FindError = SignError || error{
    /// None of several security keys says it holds the key, which `verify-required` keeps from
    /// whoever has not given the PIN: with only the right one plugged in, there is no question.
    Undecided,
};

/// A channel to the one of `devices` that holds the key: each is asked in turn, without a touch
/// or a PIN, as `ssh` does. A single one is not asked, since it could hold a key that it hides.
/// One that does not answer is passed over; error.NoCredentials if none holds it.
pub fn find(
    key: *const SecurityKey,
    gpa: Allocator,
    io: std.Io,
    devices: []const ctap.Device,
) FindError!ctap.Channel {
    _, const app = try key.forSsh();
    if (devices.len == 1) return .open(io, devices[0]);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    for (devices) |device| {
        var channel = ctap.Channel.open(io, device) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => continue,
        };
        // The signature is of no use: of nothing, and untouched.
        _ = ctap.getAssertion(arena_state.allocator(), &channel, .{
            .rp_id = app,
            .client_data_hash = @splat(0),
            .allow_list = &.{key.handle},
            .user_presence = false,
        }, null) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => continue,
        };
        return channel;
    }
    // shortcut: a hidden key among several is not found; ask for a touch on all, as `ssh` does.
    return if (key.flags & verify != 0) error.Undecided else error.NoCredentials;
}

/// The public key and its application, which a file must not name as it likes: what the security
/// key keeps for a website is not for SSH. `ssh-keygen` sees to the `ssh:`.
fn forSsh(key: *const SecurityKey) keys.Error!struct { keys.PublicKey, []const u8 } {
    const public: keys.PublicKey = try .parse(key.blob);
    const app = public.application() orelse return error.UnsupportedKey;
    if (!std.mem.startsWith(u8, app, "ssh:")) return error.UnsupportedKey;
    return .{ public, app };
}

/// Has the security key behind `channel` sign `data`, once it is touched if the key was made so;
/// the signature's wire form, in `gpa`, checked. A key made with `verify-required` needs
/// `how.pin`, unless the security key knows its user by itself. Only a key made for SSH signs,
/// whose application begins with `ssh:`.
pub fn sign(
    key: *const SecurityKey,
    gpa: Allocator,
    channel: *ctap.Channel,
    data: []const u8,
    how: ctap.AssertOptions,
) SignError![]u8 {
    const public, const app = try key.forSsh();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request: ctap.GetAssertion = .{
        .rp_id = app,
        .client_data_hash = undefined,
        .allow_list = &.{key.handle},
        .user_presence = key.flags & touch != 0,
    };
    Sha256.hash(data, &request.client_data_hash, .{});
    request.user_verification, request.pin_token = try ctap.verification(
        arena,
        channel,
        if (key.flags & verify != 0) .required else .discouraged,
        how.pin,
    );
    const got = try ctap.getAssertion(arena, channel, request, how.keepalive);
    return wireForm(gpa, public, got.authenticator_data, got.signature, data);
}

pub const HelloError = windows_hello.Error || keys.Error || error{InvalidResponse};

/// `sign` on Windows, which keeps security keys from programs and asks for the touch and the PIN
/// in a dialog of its own: through `webauthn.dll`, as Win32-OpenSSH does. Always with a touch.
pub fn signHello(
    key: *const SecurityKey,
    gpa: Allocator,
    data: []const u8,
    how: windows_hello.AssertOptions,
) HelloError![]u8 {
    return key.signThrough(windows_hello.load() orelse return error.Unavailable, gpa, data, how);
}

fn signThrough(
    key: *const SecurityKey,
    api: windows_hello.Api,
    gpa: Allocator,
    data: []const u8,
    how: windows_hello.AssertOptions,
) HelloError![]u8 {
    const public, const app = try key.forSsh();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const got = try api.assert(arena_state.allocator(), app, data, .{
        .challenge = "",
        .allow_credentials = &.{.{ .id = key.handle }},
        .user_verification = if (key.flags & verify != 0) .required else .discouraged,
    }, how);
    return wireForm(gpa, public, got.authenticator_data, got.signature, data);
}

/// The signature of `data` as SSH has it, in `gpa`, checked.
fn wireForm(
    gpa: Allocator,
    public: keys.PublicKey,
    authenticator_data: []const u8,
    signature: []const u8,
    data: []const u8,
) (Allocator.Error || keys.Error || error{InvalidResponse})![]u8 {
    // The application's hash, and the answer. With more there, the signature would not check.
    if (authenticator_data.len != 32 + answer_length) return error.InvalidResponse;
    var b: wire.Builder = .init(gpa);
    errdefer b.deinit();
    try b.string(public.algorithm());
    if (public.kind == .sk_ecdsa_p256) {
        const s = (EcdsaP256.Signature.fromDer(signature) catch
            return error.InvalidResponse).toBytes();
        var parts: wire.Builder = .init(gpa);
        defer parts.deinit();
        try parts.mpint(s[0..32]);
        try parts.mpint(s[32..]);
        try b.string(parts.bytes());
    } else try b.string(signature);
    try b.raw(authenticator_data[32..]);
    try public.verifyWith(public.algorithm(), b.bytes(), data, .{ .touch = false });
    return b.list.toOwnedSlice(gpa);
}

const testing = std.testing;
const Ed25519 = std.crypto.sign.Ed25519;

/// Keys `ssh-keygen` made for these tests with a middleware that has no security key: it gave the
/// private keys as handles. Under "pw"; each `.pub` beside, and a certificate that `ecdsa256`
/// signed for "gil", the second's with `verify-required`.
pub const test_keys = [_]struct {
    private: []const u8,
    public: []const u8,
    certificate: []const u8,
}{
    .{
        .private = @embedFile("testdata/ed25519sk"),
        .public = @embedFile("testdata/ed25519sk.pub"),
        .certificate = @embedFile("testdata/ed25519sk-cert.pub"),
    },
    .{
        .private = @embedFile("testdata/ecdsask"),
        .public = @embedFile("testdata/ecdsask.pub"),
        .certificate = @embedFile("testdata/ecdsask-cert.pub"),
    },
};

/// The simulated security key that holds one of `test_keys`.
pub fn fakeFor(key: *const SecurityKey) !ctap.FakeKey {
    const secret = key.handle[0..32].*;
    const kind = (try keys.PublicKey.parse(key.blob)).kind;
    return .{
        .pair = try .generateDeterministic(secret),
        .p256 = if (kind == .sk_ecdsa_p256) try .fromSecretKey(try .fromBytes(secret)) else null,
        .credential_id = key.handle,
    };
}

test "keys ssh-keygen made for security keys: read, signed with, and nothing altered passes" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (test_keys) |file| {
        var comment: []const u8 = "";
        const private: keys.PrivateKey = try .read(gpa, file.private, "pw", &comment, arena);
        const key = private.securityKey().?;
        const public: keys.PublicKey = try .parse(try private.publicBlob(arena));
        var line: std.Io.Writer.Allocating = .init(arena);
        try public.writeLine(&line.writer, comment);
        try testing.expectEqualStrings(std.mem.trimEnd(u8, file.public, "\n"), line.written());
        try testing.expectEqualStrings("ssh:", public.application().?);
        // Not without the security key.
        const alone = private.sign(gpa, public.algorithm(), "data");
        try testing.expectError(error.UnsupportedKey, alone);

        var fake = try fakeFor(key);
        var channel: ctap.Channel = try .open(testing.io, fake.device());
        const good = try key.sign(arena, &channel, "data", .{});
        try public.verify(good, "data");
        try testing.expectError(error.BadSignature, public.verify(good, "date"));
        try public.verifyAs(public.algorithm(), good, "data");
        // Nothing of it can be changed: not the name, the signature, the flags, or the count.
        for (0..good.len) |i| {
            const altered = try arena.dupe(u8, good);
            altered[i] ^= 4;
            try testing.expect(std.meta.isError(public.verify(altered, "data")));
        }
        for ([_][]const u8{
            good[0 .. good.len - 1],
            good[0 .. good.len - answer_length],
            try std.mem.concat(arena, u8, &.{ good, "\x00" }),
        }) |other| try testing.expect(std.meta.isError(public.verify(other, "data")));

        // The same key for another application is another key.
        const elsewhere = try arena.dupe(u8, public.blob);
        elsewhere[elsewhere.len - 1] = 'x';
        const other: keys.PublicKey = try .parse(elsewhere);
        try testing.expectError(error.BadSignature, other.verify(good, "data"));

        // Untouched: good only where that is allowed, and never if it says otherwise.
        fake.claims = 0;
        const untouched = try key.sign(arena, &channel, "data", .{});
        const name = public.algorithm();
        try testing.expectError(error.BadSignature, public.verify(untouched, "data"));
        try testing.expectError(error.BadSignature, public.verifyAs(name, untouched, "data"));
        try public.verifyWith(name, untouched, "data", .{ .touch = false });
        const needs: keys.UserCheck = .{ .touch = false, .verified = true };
        for ([_][]const u8{ good, untouched }) |signature| try testing.expectError(
            error.BadSignature,
            public.verifyWith(name, signature, "data", needs),
        );
        untouched[untouched.len - answer_length] |= touch;
        try testing.expectError(error.BadSignature, public.verify(untouched, "data"));
        // A flag nobody asks for changes nothing.
        fake.claims = 0x05;
        const verified = try key.sign(arena, &channel, "data", .{});
        try public.verifyWith(name, verified, "data", .{ .verified = true });
    }
}

test "a security key's key and a plain one do not pass for each other" {
    const gpa = testing.allocator;
    const pair: Ed25519.KeyPair = try .generateDeterministic(@splat(6));
    const plain_pair: keys.KeyPair = .{ .inner = pair };
    const plain: keys.PublicKey = try .parse(&plain_pair.publicBlob());
    var b: wire.Builder = .init(gpa);
    defer b.deinit();
    try b.string(ed25519_name);
    try b.string(&pair.public_key.toBytes());
    try b.string("ssh:");
    const held: keys.PublicKey = try .parse(b.bytes());
    const signature = plain_pair.sign("data");
    try testing.expect(std.meta.isError(held.verify(&signature, "data")));

    // What the security key signed, taken for a plain signature of the data it stands for.
    const answer = "\x01\x00\x00\x00\x09";
    const signed = signedData("ssh:", answer, "data");
    var s: wire.Builder = .init(gpa);
    defer s.deinit();
    for ([_][]const u8{ ed25519_name, "ssh-ed25519" }, [_]bool{ true, false }) |name, passes| {
        s.list.clearRetainingCapacity();
        try s.string(name);
        try s.string(&(try pair.sign(&signed, null)).toBytes());
        try s.raw(answer);
        try testing.expectEqual(passes, !std.meta.isError(held.verify(s.bytes(), "data")));
        try testing.expect(std.meta.isError(plain.verify(s.bytes(), "data")));
        try testing.expect(std.meta.isError(plain.verify(s.bytes(), &signed)));
    }
    // A plain key says nothing of its user.
    const verified: keys.UserCheck = .{ .verified = true };
    const asked = plain.verifyWith("ssh-ed25519", &signature, "data", verified);
    try testing.expectError(error.BadSignature, asked);
}

test "what a security key is asked: a touch, the PIN, and nothing for a website" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const private: keys.PrivateKey = try .read(gpa, test_keys[0].private, "pw", null, arena);
    var key = private.sk_ed25519;
    const public: keys.PublicKey = try .parse(key.blob);
    var fake = try fakeFor(&key);
    var channel: ctap.Channel = try .open(testing.io, fake.device());

    key.flags = 0;
    const untouched = try key.sign(arena, &channel, "data", .{});
    try testing.expectError(error.BadSignature, public.verify(untouched, "data"));

    key.flags = touch | verify;
    try testing.expectError(error.UnsupportedOption, key.sign(gpa, &channel, "data", .{}));
    fake.pin = "1234";
    try testing.expectError(error.PinRequired, key.sign(gpa, &channel, "data", .{}));
    try testing.expectError(error.PinInvalid, key.sign(gpa, &channel, "data", .{ .pin = "4321" }));
    const signature = try key.sign(arena, &channel, "data", .{ .pin = "1234" });
    try public.verifyWith(ed25519_name, signature, "data", .{ .verified = true });

    // One that is not there, one whose halves do not match, and one made for a website.
    fake.pin = null;
    key.flags = touch;
    fake.credential_id = "another";
    try testing.expectError(error.NoCredentials, key.sign(gpa, &channel, "data", .{}));
    fake.credential_id = key.handle;
    fake.pair = try .generateDeterministic(@splat(1));
    try testing.expectError(error.BadSignature, key.sign(gpa, &channel, "data", .{}));
    var b: wire.Builder = .init(arena);
    try b.string(ed25519_name);
    try b.string(&fake.pair.public_key.toBytes());
    try b.string("example.com");
    key.blob = b.bytes();
    try testing.expectError(error.UnsupportedKey, key.sign(gpa, &channel, "data", .{}));
    const devices = [_]ctap.Device{ fake.device(), fake.device() };
    try testing.expectError(error.UnsupportedKey, key.find(gpa, testing.io, &devices));
}

test "of several security keys, the one that holds the key signs, and only it is touched" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (test_keys) |file| {
        const private: keys.PrivateKey = try .read(gpa, file.private, "pw", null, arena);
        var key = private.securityKey().?.*;
        const public: keys.PublicKey = try .parse(key.blob);
        var dead = try fakeFor(&key);
        dead.untouched = true; // Answers nothing but INIT.
        var other: ctap.FakeKey = .{ .pair = .generate(testing.io), .pin = "1234" };
        var third: ctap.FakeKey = .{ .pair = .generate(testing.io) };
        var holder = try fakeFor(&key);
        const all = [_]ctap.Device{
            dead.device(), other.device(), third.device(), holder.device(),
        };
        for (0..all.len) |i| {
            var devices = all;
            std.mem.swap(ctap.Device, &devices[i], &devices[3]);
            const touches = holder.touches;
            var channel = try key.find(gpa, testing.io, &devices);
            try testing.expectEqual(touches, holder.touches);
            try public.verify(try key.sign(arena, &channel, "data", .{}), "data");
            try testing.expectEqual(touches + 1, holder.touches);
        }
        // Nobody else was touched, or given a PIN.
        try testing.expectEqual(0, other.touches + third.touches);
        try testing.expectEqual(8, other.retries);

        try testing.expectError(error.NoCredentials, key.find(gpa, testing.io, all[0..3]));
        try testing.expectError(error.NoCredentials, key.find(gpa, testing.io, &.{}));
        // One with a PIN says so without it, unless the key was made to hide.
        holder.pin = "1234";
        _ = try key.find(gpa, testing.io, all[1..]);
        // Hidden without the PIN: one alone is taken, of several none.
        key.flags |= verify;
        holder.hides = true;
        try testing.expectError(error.Undecided, key.find(gpa, testing.io, all[2..]));
        var channel = try key.find(gpa, testing.io, all[3..]);
        const signature = try key.sign(arena, &channel, "data", .{ .pin = "1234" });
        try public.verifyWith(public.algorithm(), signature, "data", .{ .verified = true });
    }
}

test "through webauthn.dll, which is given the data and not its hash" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (test_keys) |file| {
        const private: keys.PrivateKey = try .read(gpa, file.private, "pw", null, arena);
        var key = private.securityKey().?.*;
        const public: keys.PublicKey = try .parse(key.blob);
        var fake = try fakeFor(&key);
        fake.uv = true;
        var dll: windows_hello.FakeDll = .{ .key = &fake, .arena = arena };
        for ([_]u8{ touch, 0, touch | verify }, [_]u32{ 3, 3, 1 }) |flags, asked| {
            key.flags = flags;
            const signature = try key.signThrough(dll.api(), gpa, "data", .{});
            defer gpa.free(signature);
            const user: keys.UserCheck = .{ .verified = flags & verify != 0 };
            try public.verifyWith(public.algorithm(), signature, "data", user);
            try testing.expectEqual(asked, dll.user_verification);
        }
        try testing.expectEqual(3, fake.touches);

        fake.credential_id = "another";
        const absent = key.signThrough(dll.api(), gpa, "data", .{});
        try testing.expectError(error.NotAllowed, absent);
        fake.credential_id = key.handle;
        fake.pair = try .generateDeterministic(@splat(1));
        fake.p256 = if (fake.p256 == null) null else try .generateDeterministic(@splat(1));
        const other = key.signThrough(dll.api(), gpa, "data", .{});
        try testing.expectError(error.BadSignature, other);
        const website = try arena.dupe(u8, key.blob);
        website[website.len - 1] = 'x';
        key.blob = website;
        const refused = key.signThrough(dll.api(), gpa, "data", .{});
        try testing.expectError(error.UnsupportedKey, refused);
        try testing.expectEqual(0, dll.held);
    }
}

test "files ssh-keygen -Y signed with security keys, one of them untouched" {
    const gpa = testing.allocator;
    const touched = @embedFile("testdata/ecdsask.sig");
    const signer = try keys.verifySignedMessage(gpa, touched, "file", "hello");
    try testing.expectEqual(.sk_ecdsa_p256, signer.kind);
    try testing.expect(signer.key() != null);
    const changed = keys.verifySignedMessage(gpa, touched, "file", "hellO");
    try testing.expectError(error.BadSignature, changed);
    const untouched = @embedFile("testdata/ed25519sk-untouched.sig");
    const refused = keys.verifySignedMessage(gpa, untouched, "file", "hello");
    try testing.expectError(error.BadSignature, refused);
}

test "what authorized_keys asks of a security key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, ?keys.UserCheck }{
        .{ "", .{} },
        .{ "no-touch-required ", .{ .touch = false } },
        .{ "verify-required ", .{ .verified = true } },
        .{ "No-Touch-Required,verify-required ", .{ .touch = false, .verified = true } },
        .{ "no-touch-required,from=\"10.0.0.1\" ", null },
        .{ "command=\"x,verify-required,y\" ", null },
        .{ "restrict ", null },
        .{ "no-touch-required, ", null },
    }) |case| {
        const text = try std.mem.concat(arena, u8, &.{ case[0], test_keys[0].public });
        const entry = (try keys.parseLine(arena, text)).?;
        try testing.expectEqual(case[1], entry.userCheck());
    }
}
