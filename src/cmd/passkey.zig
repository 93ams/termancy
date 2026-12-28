//! `termancy passkey`: a WebAuthn client for scripts. `get` and `create` take the
//! options a relying party sends for `navigator.credentials.get()` and `create()`, in their
//! JSON form, ask the authenticator, and print the response in its JSON form, ready to send
//! back. On Windows, Windows Hello asks (a security key, or the PIN, face, or fingerprint);
//! on Linux and macOS, the first FIDO key plugged in.

const std = @import("std");
const ssh = @import("ssh.zig");
const builtin = @import("builtin");
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");
const webauthn = sys.webauthn;
const windows_hello = sys.windows_hello;
const ctap = sys.ctap;
const Io = std.Io;

const Authenticator = enum { any, platform, @"security-key" };

/// What `--origin` and `--authenticator` mean, for both commands.
const origin_spec: field.Field([]const u8) = .{
    .help = "The relying party's origin, such as https://example.com",
};
const authenticator_spec: field.Field(Authenticator) = .{
    .help = "Windows: which authenticator may answer (platform: Windows Hello itself)",
};

const pin_spec: field.Field([]const u8) = .{
    .help = "Linux, macOS: the security key's PIN, which most keys that have one need to make a " ++
        "credential, or when the relying party requires user verification; better given " ++
        "through $TERMANCY_FIDO_PIN",
    .secret = true,
};

const GetFlags = struct {
    origin: []const u8,
    authenticator: Authenticator = .any,
    pin: []const u8 = "",
};
const get_flags = cli.flags(GetFlags, field.Set(.{field.Spec(GetFlags){ .fields = .{
    .origin = origin_spec,
    .authenticator = authenticator_spec,
    .pin = pin_spec,
} }}), .{ .fields = .{
    .pin = .{ .env = "TERMANCY_FIDO_PIN" },
} });

const CreateFlags = struct {
    origin: []const u8,
    authenticator: Authenticator = .any,
    pin: []const u8 = "",
};
const create_flags = cli.flags(CreateFlags, field.Set(.{field.Spec(CreateFlags){ .fields = .{
    .origin = origin_spec,
    .authenticator = authenticator_spec,
    .pin = pin_spec,
} }}), .{ .fields = .{
    .pin = .{ .env = "TERMANCY_FIDO_PIN" },
} });

pub const command = cli.command(.{
    .name = "passkey",
    .summary = "Sign in with a passkey or security key, or create one, from a script",
    .description =
    \\A WebAuthn client: get and create read the options a relying party sends (the JSON
    \\form of navigator.credentials.get() and create(), from the file or standard input),
    \\ask the authenticator, and print the response's JSON form. On Windows, Windows Hello
    \\asks; on Linux and macOS, the first FIDO security key plugged in, over USB. A key
    \\with a PIN needs it to create a credential, and to sign when the relying party
    \\requires user verification.
    ,
    .subcommands = .{
        cli.command(.{
            .name = "get",
            .summary = "Sign a challenge with a credential (navigator.credentials.get)",
            .args = .{ .max = 1, .usage = "[options.json]" },
            .flags = get_flags,
            .examples =
            \\curl -s https://example.com/login/options | termancy passkey get --origin https://example.com
            ,
            .run = runGet,
        }),
        cli.command(.{
            .name = "create",
            .summary = "Create a credential (navigator.credentials.create)",
            .args = .{ .max = 1, .usage = "[options.json]" },
            .flags = create_flags,
            .examples =
            \\termancy passkey create --origin https://example.com options.json > response.json
            ,
            .run = runCreate,
        }),
    },
});

fn runGet(ctx: *cli.Context, flags: GetFlags) !void {
    const options = webauthn.RequestOptions.parseJson(ctx.arena, try readOptions(ctx)) catch |err|
        return badOptions(ctx, err);
    // Before any authenticator is asked, on every system.
    if (webauthn.rpIdFor(options.rp_id, flags.origin) == null) return ctx.fail(invalid_origin, .{});
    const assertion = switch (builtin.os.tag) {
        .windows => windows_hello.assert(ctx.arena, options, flags.origin, .{
            .attachment = attachmentOf(flags.authenticator),
        }) catch |err| return helloFailed(ctx, err),
        .linux, .macos => get: {
            const devices = try openKeys(ctx);
            defer for (devices) |*key| key.close();
            var channel = try firstChannel(ctx, devices, options.rp_id);
            break :get try withPin(ctx, flags.pin, ctap.assert, .{
                ctx.arena, &channel, options, flags.origin,
            });
        },
        else => return ctx.fail("passkey get is not supported on this system yet", .{}),
    };
    try assertion.writeJson(ctx.out);
    try ctx.out.writeByte('\n');
}

fn runCreate(ctx: *cli.Context, flags: CreateFlags) !void {
    const options = webauthn.CreationOptions.parseJson(ctx.arena, try readOptions(ctx)) catch |err|
        return badOptions(ctx, err);
    if (webauthn.rpIdFor(options.rp.id, flags.origin) == null) return ctx.fail(invalid_origin, .{});
    const registration = switch (builtin.os.tag) {
        .windows => windows_hello.register(ctx.arena, options, flags.origin, .{
            .attachment = attachmentOf(flags.authenticator),
        }) catch |err| return helloFailed(ctx, err),
        .linux, .macos => create: {
            const devices = try openKeys(ctx);
            defer for (devices) |*key| key.close();
            var channel = try firstChannel(ctx, devices, options.rp.id);
            break :create try withPin(ctx, flags.pin, ctap.register, .{
                ctx.arena, &channel, options, flags.origin,
            });
        },
        else => return ctx.fail("passkey create is not supported on this system yet", .{}),
    };
    try registration.writeJson(ctx.out);
    try ctx.out.writeByte('\n');
}

/// The options JSON: the file named, or standard input.
fn readOptions(ctx: *cli.Context) ![]const u8 {
    return ctx.readInput(if (ctx.args.len == 1) ctx.args[0] else "-", 1 << 20);
}

fn badOptions(ctx: *cli.Context, err: anyerror) error{ CommandFailed, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidJson => ctx.fail("the options are not a JSON object", .{}),
        error.MissingField => ctx.fail("the options lack a required field", .{}),
        else => ctx.fail("the options have a field of the wrong type or value", .{}),
    };
}

fn attachmentOf(authenticator: Authenticator) windows_hello.Attachment {
    return switch (authenticator) {
        .any => .any,
        .platform => .platform,
        .@"security-key" => .cross_platform,
    };
}

const invalid_origin = "--origin names no host, or the options name an RP ID that is not " ++
    "its host or a domain it is under";

const excluded = "this authenticator already has a credential for the account";

pub fn helloFailed(
    ctx: *cli.Context,
    err: windows_hello.Error,
) error{ CommandFailed, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotAllowed => ctx.fail("not allowed: cancelled, timed out, or no authenticator " ++
            "has a credential for it", .{}),
        error.Excluded => ctx.fail(excluded, .{}),
        error.InvalidOrigin => ctx.fail(invalid_origin, .{}),
        error.Unavailable => ctx.fail("Windows Hello is not available here (webauthn.dll)", .{}),
        error.Failed => ctx.fail("Windows Hello refused the request", .{}),
    };
}

pub const SecurityKey = if (builtin.os.tag == .macos) ctap.IoHid else ctap.Hidraw;

/// A channel to the first of `devices`, which is about to ask for a touch.
fn firstChannel(ctx: *cli.Context, devices: []SecurityKey, rp_id: ?[]const u8) !ctap.Channel {
    const channel = ctap.Channel.open(ctx.io, devices[0].device()) catch |err|
        return noChannel(ctx, err);
    try sayTouch(ctx, rp_id);
    return channel;
}

pub fn noChannel(ctx: *cli.Context, err: anyerror) error{ CommandFailed, OutOfMemory, Canceled } {
    return switch (err) {
        error.Canceled, error.OutOfMemory => |e| e,
        else => ctx.fail("the security key does not answer as a FIDO key: {t}", .{err}),
    };
}

/// Says on standard error when to touch the security key.
pub fn sayTouch(ctx: *cli.Context, rp_id: ?[]const u8) !void {
    try webauthn.writePresencePrompt(ctx.err, rp_id);
    try ctx.err.flush();
}

/// The security keys plugged in that can be opened, at least one, for the caller to close.
pub fn openKeys(ctx: *cli.Context) ![]SecurityKey {
    if (builtin.os.tag == .macos) return SecurityKey.openAll(ctx.arena, ctx.io) catch |err|
        switch (err) {
            error.OutOfMemory => |e| e,
            error.NoDevice => ctx.fail("no FIDO security key found", .{}),
            error.AccessDenied => ctx.fail(
                "macOS does not let termancy open the security key",
                .{},
            ),
            error.DeviceBusy => ctx.fail(busy, .{}),
            else => ctx.fail("cannot open the security key: {t}", .{err}),
        };
    const paths = try SecurityKey.list(ctx.arena, ctx.io);
    if (paths.len == 0) return ctx.fail("no FIDO security key found (in /dev/hidraw*)", .{});
    var devices: std.ArrayList(SecurityKey) = try .initCapacity(ctx.arena, paths.len);
    errdefer for (devices.items) |*key| key.close();
    var failure: SecurityKey.OpenError = undefined;
    for (paths) |path| devices.appendAssumeCapacity(SecurityKey.open(ctx.io, path) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        failure = err;
        continue;
    });
    if (devices.items.len > 0) return devices.items;
    const names = try std.mem.join(ctx.arena, ", ", paths);
    return switch (failure) {
        error.AccessDenied, error.PermissionDenied => ctx.fail(
            "{s}: not allowed to open the security key: a udev rule must let you " ++
                "(docs/sys/security.md has one)",
            .{names},
        ),
        else => ctx.fail("{s}: cannot open: {t}", .{ names, failure }),
    };
}

const busy = "another program is using the security key";

/// Has the key do `ask` with `args`, and `pin` unless it is empty. One that wants a PIN nobody
/// gave gets it from the terminal.
pub fn withPin(
    ctx: *cli.Context,
    pin_given: []const u8,
    comptime ask: anytype,
    args: anytype,
) !@typeInfo(@typeInfo(@TypeOf(ask)).@"fn".return_type.?).error_union.payload {
    const given: ctap.AssertOptions = .{ .pin = if (pin_given.len > 0) pin_given else null };
    return @call(.auto, ask, args ++ .{given}) catch |err| {
        if (err != error.PinRequired or given.pin != null or !ssh.canAsk(ctx))
            return keyFailed(ctx, err);
        try ctx.err.writeAll("The security key's PIN: ");
        const pin = try ssh.readHidden(ctx) orelse return keyFailed(ctx, err);
        defer std.crypto.secureZero(u8, pin);
        const asked: ctap.AssertOptions = .{ .pin = pin };
        return @call(.auto, ask, args ++ .{asked}) catch |again|
            return keyFailed(ctx, again);
    };
}

pub fn keyFailed(
    ctx: *cli.Context,
    err: anyerror,
) error{ CommandFailed, OutOfMemory, Canceled } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => if (keyMessage(err)) |message|
            ctx.fail("{s}", .{message})
        else
            ctx.fail("the security key failed: {t}", .{err}),
    };
}

/// What went wrong, and what to do about it; null when the error's name says all there is.
fn keyMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidOrigin => invalid_origin,
        error.CredentialExcluded => excluded,
        error.NoCredentials => "the security key has none of the credentials asked for",
        error.PinRequired => "the security key needs its PIN: set $TERMANCY_FIDO_PIN",
        error.PinInvalid => "wrong PIN; too many wrong ones block the security key",
        error.PinBlocked => "too many wrong PINs: unplug the security key and plug it in " ++
            "again; if it still refuses, it must be reset, which erases its credentials",
        error.PinNotSet => "the security key has no PIN set: leave it out ($TERMANCY_FIDO_PIN)",
        error.UserVerificationFailed => "the security key did not recognize you",
        error.UnsupportedOption => "the security key cannot do what is " ++
            "required: verify the user, without a PIN set, or keep a discoverable credential",
        error.UnsupportedAlgorithm => "the security key has none of the algorithms the " ++
            "relying party accepts",
        error.Undecided => "several security keys are plugged in, and which one holds this key " ++
            "shows only with its PIN (verify-required): leave only that one plugged in",
        error.UnsupportedKey => "the key file is not of a key made for SSH",
        error.KeyStoreFull => "the security key has no room for another discoverable credential",
        error.OperationDenied => "the security key refused",
        error.UserActionTimeout, error.Timeout => "the security key was not touched in time",
        error.ChannelBusy => busy,
        error.DeviceFailed => "the security key was unplugged, or stopped answering",
        else => null,
    };
}

test "the authenticator names map to Windows' attachments" {
    try std.testing.expectEqual(.cross_platform, attachmentOf(.@"security-key"));
    try std.testing.expectEqual(.platform, attachmentOf(.platform));
}

test "a security key's refusals say what to do" {
    try std.testing.expect(std.mem.indexOf(u8, keyMessage(error.PinRequired).?, "PIN") != null);
    try std.testing.expectEqualStrings(excluded, keyMessage(error.CredentialExcluded).?);
    try std.testing.expectEqual(null, keyMessage(error.InvalidResponse));
}
