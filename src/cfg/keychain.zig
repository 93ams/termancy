//! The operating system's keychain: secrets kept by service and account.
//!
//! - macOS: the login keychain, through the `security` command (generic passwords).
//! - Windows: Credential Manager (`CredReadW`, `CredWriteW`, `CredDeleteW` in advapi32),
//!   generic credentials whose target name is `<service>/<account>`; the blob holds the
//!   secret's UTF-8 bytes.
//! - Linux and the BSDs: the Secret Service (GNOME Keyring, KWallet), through the
//!   `secret-tool` command from libsecret, with the attributes `service` and `account`.
//!
//! The commands are run rather than the frameworks linked, so an application needs no
//! system library to build, only the command at run time; without it, every call fails
//! with `error.KeychainUnavailable`. A configuration reads a secret as
//! `${secret:keychain:<service>/<account>}` (the account is after the last `/`).
//!
//! ```zig
//! const keychain: cfg.keychain.Keychain = .{};
//! try keychain.set(arena, io, "app", "alice", token);
//! const back = try keychain.get(arena, io, "app", "alice"); // null when there is none
//! ```

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// What the keychain can fail with: `KeychainUnavailable` when there is none on this
/// system (or its command is not installed), `KeychainFailed` when it refused, and
/// `InvalidSecret` when it could not give back what it was given: on macOS a secret longer
/// than about 4000 characters, or of others than printable ASCII.
pub const Error = error{ KeychainUnavailable, KeychainFailed, InvalidSecret } ||
    Allocator.Error || Io.Cancelable;

/// What one command printed, and how it exited: null when it did not exit normally.
pub const Output = struct { status: ?u8, stdout: []const u8 };

/// Runs a command with `input` on its standard input, for the keychains reached through
/// one. `Keychain.system` runs it; tests give one that records `argv` instead.
pub const Runner = struct {
    context: ?*anyopaque = null,
    /// `error.FileNotFound` when the program is not installed.
    run: *const fn (
        context: ?*anyopaque,
        arena: Allocator,
        io: Io,
        argv: []const []const u8,
        input: []const u8,
    ) anyerror!Output,

    /// Runs the command for real.
    pub const system: Runner = .{ .run = runSystem };
};

/// The largest secret read back, in bytes.
pub const max_secret_len = 1 << 20;

/// A keychain: the one for `os`, reached through `runner`.
pub const Keychain = struct {
    os: std.Target.Os.Tag = builtin.os.tag,
    runner: Runner = .system,

    /// The secret kept for `service` and `account`, in `arena`; null when there is none.
    pub fn get(
        k: Keychain,
        arena: Allocator,
        io: Io,
        service: []const u8,
        account: []const u8,
    ) Error!?[]const u8 {
        switch (k.os) {
            .macos => {
                const argv = &.{
                    "security", "find-generic-password", "-s", service, "-a", account, "-w",
                };
                const out = try k.call(arena, io, argv, "");
                // 44 is errSecItemNotFound.
                if (out.status == 44) return null;
                if (out.status != 0) return error.KeychainFailed;
                return std.mem.trimEnd(u8, out.stdout, "\n");
            },
            .windows => return windowsGet(arena, service, account),
            else => if (k.isSecretService()) {
                const argv = &.{
                    "secret-tool", "lookup", "service", service, "account", account,
                };
                const out = try k.call(arena, io, argv, "");
                // `lookup` exits with 1, printing nothing, when there is no such secret.
                if (out.status == 1 and out.stdout.len == 0) return null;
                if (out.status != 0) return error.KeychainFailed;
                return out.stdout;
            } else return error.KeychainUnavailable,
        }
    }

    /// Keeps `secret` for `service` and `account`, replacing what was kept.
    pub fn set(
        k: Keychain,
        arena: Allocator,
        io: Io,
        service: []const u8,
        account: []const u8,
        secret: []const u8,
    ) Error!void {
        switch (k.os) {
            .macos => {
                // Given to `security -i` on its standard input rather than in `argv`, which
                // any user may read with `ps`.
                const line = try securityLine(arena, service, account, secret);
                defer std.crypto.secureZero(u8, line);
                const out = try k.call(arena, io, &.{ "security", "-i" }, line);
                if (out.status != 0) return error.KeychainFailed;
            },
            .windows => return windowsSet(arena, service, account, secret),
            else => if (k.isSecretService()) {
                const label = try std.mem.concat(arena, u8, &.{ service, "/", account });
                const argv = &.{
                    "secret-tool", "store", "--label", label,
                    "service",     service, "account", account,
                };
                const out = try k.call(arena, io, argv, secret);
                if (out.status != 0) return error.KeychainFailed;
            } else return error.KeychainUnavailable,
        }
    }

    /// Removes what is kept for `service` and `account`; false when there was nothing.
    pub fn delete(
        k: Keychain,
        arena: Allocator,
        io: Io,
        service: []const u8,
        account: []const u8,
    ) Error!bool {
        switch (k.os) {
            .macos => {
                const argv = &.{
                    "security", "delete-generic-password", "-s", service, "-a", account,
                };
                const out = try k.call(arena, io, argv, "");
                if (out.status == 44) return false;
                if (out.status != 0) return error.KeychainFailed;
                return true;
            },
            .windows => return windowsDelete(arena, service, account),
            else => if (k.isSecretService()) {
                // `clear` succeeds whether or not anything matched.
                if (try k.get(arena, io, service, account) == null) return false;
                const argv = &.{
                    "secret-tool", "clear", "service", service, "account", account,
                };
                const out = try k.call(arena, io, argv, "");
                if (out.status != 0) return error.KeychainFailed;
                return true;
            } else return error.KeychainUnavailable,
        }
    }

    fn isSecretService(k: Keychain) bool {
        return switch (k.os) {
            .linux, .freebsd, .openbsd, .netbsd, .dragonfly, .illumos => true,
            else => false,
        };
    }

    fn call(
        k: Keychain,
        arena: Allocator,
        io: Io,
        argv: []const []const u8,
        input: []const u8,
    ) Error!Output {
        return k.runner.run(k.runner.context, arena, io, argv, input) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.FileNotFound => error.KeychainUnavailable,
            else => error.KeychainFailed,
        };
    }
};

/// The service and account in the name of a `${secret:keychain:<service>/<account>}`
/// reference: split at its last `/`, so a service may hold slashes (a URL) and an account
/// may not. Null without a `/`, or when either side is empty.
pub fn splitName(name: []const u8) ?[2][]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, name, '/') orelse return null;
    if (slash == 0 or slash + 1 == name.len) return null;
    return .{ name[0..slash], name[slash + 1 ..] };
}

/// The longest line `security -i` reads (`MAX_LINE_LEN`, less its end): it takes the rest of
/// a longer one for a command, and names it on standard error.
const max_security_line = 4095;

/// The line that has `security -i` keep `secret`, quoted as its `split_line` reads it: a
/// backslash gives the character after it. Refused is what would come back as something
/// else: `find-generic-password -w` prints a secret with a byte that is not printable ASCII
/// as hex, which a secret may also be.
fn securityLine(
    arena: Allocator,
    service: []const u8,
    account: []const u8,
    secret: []const u8,
) error{ InvalidSecret, OutOfMemory }![]u8 {
    for (secret) |c| if (!std.ascii.isPrint(c)) return error.InvalidSecret;
    // At once as long as it can get, so that no copy of the secret is left behind.
    var line: std.ArrayList(u8) = try .initCapacity(arena, max_security_line);
    errdefer std.crypto.secureZero(u8, line.items);
    const flags = [_][]const u8{ "add-generic-password -U -s ", " -a ", " -w " };
    for (flags, [_][]const u8{ service, account, secret }) |flag, text| {
        line.appendSliceBounded(flag) catch return error.InvalidSecret;
        line.appendBounded('"') catch return error.InvalidSecret;
        for (text) |c| {
            if (c == '\n' or c == 0) return error.InvalidSecret;
            if (c == '"' or c == '\\') line.appendBounded('\\') catch return error.InvalidSecret;
            line.appendBounded(c) catch return error.InvalidSecret;
        }
        line.appendBounded('"') catch return error.InvalidSecret;
    }
    line.appendBounded('\n') catch return error.InvalidSecret;
    return line.items;
}

const can_spawn = switch (builtin.os.tag) {
    .wasi, .freestanding, .windows => false,
    else => true,
};

fn runSystem(
    _: ?*anyopaque,
    arena: Allocator,
    io: Io,
    argv: []const []const u8,
    input: []const u8,
) anyerror!Output {
    if (!can_spawn) return error.FileNotFound;
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    child.stdin.?.writeStreamingAll(io, input) catch {};
    child.stdin.?.close(io);
    child.stdin = null;
    var buffer: [256]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const stdout = try reader.interface.allocRemaining(arena, .limited(max_secret_len));
    const term = try child.wait(io);
    return .{ .status = if (term == .exited) term.exited else null, .stdout = stdout };
}

// -- Windows Credential Manager ---------------------------------------------------------

const win = struct {
    const windows = std.os.windows;
    const CREDENTIALW = extern struct {
        Flags: windows.DWORD = 0,
        Type: windows.DWORD,
        TargetName: [*:0]u16,
        Comment: ?[*:0]u16 = null,
        LastWritten: windows.FILETIME = std.mem.zeroes(windows.FILETIME),
        CredentialBlobSize: windows.DWORD,
        CredentialBlob: ?[*]u8,
        Persist: windows.DWORD,
        AttributeCount: windows.DWORD = 0,
        Attributes: ?*anyopaque = null,
        TargetAlias: ?[*:0]u16 = null,
        UserName: ?[*:0]u16,
    };
    const generic = 1; // CRED_TYPE_GENERIC
    const local_machine = 2; // CRED_PERSIST_LOCAL_MACHINE: kept across logons.
    const not_found = 1168; // ERROR_NOT_FOUND

    extern "advapi32" fn CredReadW(
        target: [*:0]const u16,
        kind: windows.DWORD,
        flags: windows.DWORD,
        credential: *?*CREDENTIALW,
    ) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn CredWriteW(
        credential: *const CREDENTIALW,
        flags: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn CredDeleteW(
        target: [*:0]const u16,
        kind: windows.DWORD,
        flags: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn CredFree(buffer: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn GetLastError() callconv(.winapi) windows.DWORD;
};

fn target(arena: Allocator, service: []const u8, account: []const u8) Error![:0]u16 {
    const name = try std.mem.concat(arena, u8, &.{ service, "/", account });
    return std.unicode.utf8ToUtf16LeAllocZ(arena, name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUtf8 => error.InvalidSecret,
    };
}

fn windowsGet(arena: Allocator, service: []const u8, account: []const u8) Error!?[]const u8 {
    if (builtin.os.tag != .windows) return error.KeychainUnavailable;
    const name = try target(arena, service, account);
    var credential: ?*win.CREDENTIALW = null;
    if (!win.CredReadW(name, win.generic, 0, &credential).toBool()) {
        if (win.GetLastError() == win.not_found) return null;
        return error.KeychainFailed;
    }
    defer win.CredFree(credential.?);
    const c = credential.?;
    const blob = if (c.CredentialBlob) |b| b[0..c.CredentialBlobSize] else &.{};
    return try arena.dupe(u8, blob);
}

fn windowsSet(
    arena: Allocator,
    service: []const u8,
    account: []const u8,
    secret: []const u8,
) Error!void {
    if (builtin.os.tag != .windows) return error.KeychainUnavailable;
    const user = std.unicode.utf8ToUtf16LeAllocZ(arena, account) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return error.InvalidSecret,
    };
    const credential: win.CREDENTIALW = .{
        .Type = win.generic,
        .TargetName = try target(arena, service, account),
        .CredentialBlobSize = std.math.cast(u32, secret.len) orelse return error.InvalidSecret,
        .CredentialBlob = @constCast(secret.ptr),
        .Persist = win.local_machine,
        .UserName = user,
    };
    if (!win.CredWriteW(&credential, 0).toBool()) return error.KeychainFailed;
}

fn windowsDelete(arena: Allocator, service: []const u8, account: []const u8) Error!bool {
    if (builtin.os.tag != .windows) return error.KeychainUnavailable;
    if (!win.CredDeleteW(try target(arena, service, account), win.generic, 0).toBool()) {
        if (win.GetLastError() == win.not_found) return false;
        return error.KeychainFailed;
    }
    return true;
}

const testing = std.testing;

/// A runner that records each command and answers from a script.
const Fake = struct {
    calls: std.ArrayList([]const u8) = .empty,
    inputs: std.ArrayList([]const u8) = .empty,
    answers: []const Output,
    missing: bool = false,

    fn runner(f: *Fake) Runner {
        return .{ .context = f, .run = run };
    }

    fn run(
        context: ?*anyopaque,
        arena: Allocator,
        _: Io,
        argv: []const []const u8,
        input: []const u8,
    ) anyerror!Output {
        const f: *Fake = @ptrCast(@alignCast(context.?));
        if (f.missing) return error.FileNotFound;
        var line: std.Io.Writer.Allocating = .init(arena);
        for (argv, 0..) |arg, i| {
            try line.writer.print("{s}{s}", .{ if (i > 0) " " else "", arg });
        }
        try f.calls.append(arena, line.written());
        try f.inputs.append(arena, try arena.dupe(u8, input));
        const answer = f.answers[0];
        f.answers = f.answers[1..];
        return answer;
    }
};

test "Secret Service: lookup, store from standard input, clear" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .answers = &.{
        .{ .status = 0, .stdout = "s3cret" },
        .{ .status = 1, .stdout = "" },
        .{ .status = 0, .stdout = "" },
        .{ .status = 0, .stdout = "x" },
        .{ .status = 0, .stdout = "" },
        .{ .status = 1, .stdout = "" },
    } };
    const k: Keychain = .{ .os = .linux, .runner = fake.runner() };
    try testing.expectEqualStrings("s3cret", (try k.get(a, testing.io, "app", "alice")).?);
    try testing.expectEqual(null, try k.get(a, testing.io, "app", "bob"));
    try k.set(a, testing.io, "app", "alice", "new");
    try testing.expect(try k.delete(a, testing.io, "app", "alice"));
    try testing.expect(!try k.delete(a, testing.io, "app", "alice"));
    const lookup = "secret-tool lookup service app account alice";
    try testing.expectEqualStrings(lookup, fake.calls.items[0]);
    try testing.expectEqualStrings(
        "secret-tool store --label app/alice service app account alice",
        fake.calls.items[2],
    );
    try testing.expectEqualStrings("new", fake.inputs.items[2]);
    const clear = "secret-tool clear service app account alice";
    try testing.expectEqualStrings(clear, fake.calls.items[4]);
}

test "macOS: security, with the new secret on standard input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .answers = &.{
        .{ .status = 0, .stdout = "tok\n" },
        .{ .status = 44, .stdout = "" },
        .{ .status = 0, .stdout = "" },
        .{ .status = 44, .stdout = "" },
    } };
    const k: Keychain = .{ .os = .macos, .runner = fake.runner() };
    try testing.expectEqualStrings("tok", (try k.get(a, testing.io, "app", "alice")).?);
    try testing.expectEqual(null, try k.get(a, testing.io, "app", "bob"));
    try k.set(a, testing.io, "app", "alice", "p w");
    try testing.expectEqualStrings("security -i", fake.calls.items[2]);
    try testing.expectEqualStrings(
        "add-generic-password -U -s \"app\" -a \"alice\" -w \"p w\"\n",
        fake.inputs.items[2],
    );
    try testing.expect(!try k.delete(a, testing.io, "app", "alice"));
}

test "macOS: what security reads otherwise than it is written is escaped, or refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\add-generic-password -U -s "it's" -a "a\\b" -w "{\"k\": 1}"
        \\
    , try securityLine(a, "it's", "a\\b", "{\"k\": 1}"));
    // Printed back as hex; a line of its own; more than it reads of a line.
    for ([_][]const u8{ "pässword", "a\nb", &@as([4096]u8, @splat('x')) }) |secret|
        try testing.expectError(error.InvalidSecret, securityLine(a, "app", "alice", secret));
}

test "a keychain whose command is missing is unavailable" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .answers = &.{}, .missing = true };
    const k: Keychain = .{ .os = .linux, .runner = fake.runner() };
    const a = arena.allocator();
    try testing.expectError(error.KeychainUnavailable, k.get(a, testing.io, "a", "b"));
    const none: Keychain = .{ .os = .wasi, .runner = fake.runner() };
    try testing.expectError(error.KeychainUnavailable, none.get(a, testing.io, "a", "b"));
}

test splitName {
    try testing.expectEqualStrings("app", splitName("app/alice").?[0]);
    try testing.expectEqualStrings("https://x.example", splitName("https://x.example/bob").?[0]);
    try testing.expectEqualStrings("bob", splitName("https://x.example/bob").?[1]);
    try testing.expectEqual(null, splitName("app"));
    try testing.expectEqual(null, splitName("/alice"));
    try testing.expectEqual(null, splitName("app/"));
}

test "the real keychain keeps and forgets a secret, where there is one" {
    // Only where a keychain answers without a person: a Secret Service on a session bus.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k: Keychain = .{};
    const service = "termancy-test";
    k.set(a, testing.io, service, "unit", "kept") catch return error.SkipZigTest;
    defer _ = k.delete(a, testing.io, service, "unit") catch {};
    try testing.expectEqualStrings("kept", (try k.get(a, testing.io, service, "unit")).?);
    try testing.expect(try k.delete(a, testing.io, service, "unit"));
    try testing.expectEqual(null, try k.get(a, testing.io, service, "unit"));
}
