//! `termancy cfg secret set|get|delete`: secrets in the operating system's keychain, as
//! `${secret:keychain:<service>/<account>}` reads them.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");
const cfg = @import("cfg");

pub const command = cli.command(.{
    .name = "secret",
    .summary = "Keep, print, or remove a secret in the system keychain",
    .description =
    \\The keychain is the macOS login keychain, the Windows Credential Manager, or the
    \\Secret Service (GNOME Keyring, KWallet) through secret-tool. A config file reads a
    \\secret kept here as ${secret:keychain:<service>/<account>}.
    ,
    .group = "Edit Commands",
    .subcommands = .{ set, get, delete },
});

const args: cli.Command.Args = .{ .min = 2, .max = 2, .usage = "<service> <account>" };

const SetFlags = struct {
    value: []const u8,
};
const set_flags = cli.flags(SetFlags, field.Set(.{field.Spec(SetFlags){ .fields = .{
    .value = .{
        .help = "The secret; better given through the environment or the prompt than here",
        .secret = true,
    },
} }}), .{ .fields = .{
    .value = .{ .env = "TERMANCY_SECRET", .prompt = "Secret", .hidden = true },
} });

const set = cli.command(.{
    .name = "set",
    .summary = "Keep a secret, replacing the one kept",
    .description =
    \\The secret comes from $TERMANCY_SECRET, or is asked for at a terminal without
    \\echoing it.
    ,
    .flags = set_flags,
    .args = args,
    .examples =
    \\termancy cfg secret set app alice
    \\TERMANCY_SECRET="$token" termancy cfg secret set api.example.com deploy
    ,
    .run = runSet,
});

fn runSet(ctx: *cli.Context, flags: SetFlags) !void {
    const k: cfg.keychain.Keychain = .{};
    k.set(ctx.io, ctx.arena, ctx.args[0], ctx.args[1], flags.value) catch |err| {
        return failed(ctx, err);
    };
}

const get = cli.command(.{
    .name = "get",
    .summary = "Print a secret",
    .args = args,
    .run = runGet,
});

fn runGet(ctx: *cli.Context) !void {
    const k: cfg.keychain.Keychain = .{};
    const secret = k.get(ctx.io, ctx.arena, ctx.args[0], ctx.args[1]) catch |err| {
        return failed(ctx, err);
    } orelse return ctx.fail("no secret for {s}/{s}", .{ ctx.args[0], ctx.args[1] });
    try ctx.out.print("{s}\n", .{secret});
}

const delete = cli.command(.{
    .name = "delete",
    .summary = "Remove a secret",
    .args = args,
    .run = runDelete,
});

fn runDelete(ctx: *cli.Context) !void {
    const k: cfg.keychain.Keychain = .{};
    const removed = k.delete(ctx.io, ctx.arena, ctx.args[0], ctx.args[1]) catch |err| {
        return failed(ctx, err);
    };
    if (!removed) return ctx.fail("no secret for {s}/{s}", .{ ctx.args[0], ctx.args[1] });
}

fn failed(ctx: *cli.Context, err: cfg.keychain.Error) !void {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.KeychainUnavailable => ctx.fail(
            "no keychain here: needs macOS, Windows, or secret-tool (libsecret)",
            .{},
        ),
        error.KeychainFailed => ctx.fail("the keychain refused", .{}),
        error.InvalidSecret => ctx.fail(
            "the keychain cannot keep that service, account, or secret (macOS: one line of " ++
                "at most 4000 printable ASCII characters)",
            .{},
        ),
    };
}

test "secret get without a keychain, or without the secret, fails" {
    const app: cli.App = .{ .root = &@import("../../main.zig").root, .completion_command = false };
    const argv = &.{ "cfg", "secret", "get", "termancy-test", "never" };
    const run = try cli.testing.run(app, argv, .{});
    defer run.deinit();
    try std.testing.expectEqual(1, run.status);
    try std.testing.expect(std.mem.indexOf(u8, run.err, "no keychain here") != null or
        std.mem.indexOf(u8, run.err, "no secret for termancy-test/never") != null);
}
