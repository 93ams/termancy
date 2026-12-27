//! `login`, `logout`, and `whoami` for an app whose users have accounts: `cli.auth.commands`
//! makes the commands and what they say; how to log in, the app gives. `sys.login` is one
//! way (OAuth 2.0, tokens in the keychain).
//!
//! ```zig
//! const auth = cli.auth.commands(struct {
//!     pub fn login(ctx: *cli.Context, device: bool) !?[]const u8 { ... } // who it is
//!     pub fn logout(ctx: *cli.Context) !sys.login.Logout { ... }
//!     pub fn whoami(ctx: *cli.Context) ![]const u8 { ... }
//! });
//! const root = cli.command(.{ .name = "app", .subcommands = .{
//!     ..., auth.login, auth.logout, auth.whoami,
//! } });
//! ```
//!
//! What `login` returns is shown as who logged in; null when that is not known. `logout`
//! returns any enum with the values `not_logged_in`, `done`, and `not_revoked` (the service
//! did not confirm it). Errors that `explain` knows are told in the user's language; other
//! commands of the app can call it too. `Ui` tells the user where to go, on standard error.

const std = @import("std");
const field = @import("field");
const Command = @import("Command.zig");
const Context = @import("Context.zig");
const Messages = @import("Messages.zig");
const sets = @import("sets.zig");
const spec = @import("spec.zig");

/// The three commands, to mount together or apart.
pub const Commands = struct {
    login: Command,
    logout: Command,
    whoami: Command,
};

const LoginFlags = struct { device: bool = false };
const login_flags = sets.flags(LoginFlags, field.Set(.{field.Spec(LoginFlags){ .fields = .{
    .device = .{ .help = "Show a code to enter on another device, and open no browser" },
} }}), .{});

/// `login`, `logout`, and `whoami` over the functions of `Hooks`.
pub fn commands(comptime Hooks: type) Commands {
    const Run = struct {
        fn login(ctx: *Context, flags: LoginFlags) !void {
            const name: ?[]const u8 = Hooks.login(ctx, flags.device) catch |err|
                return explain(ctx, err);
            const m = ctx.messages;
            if (name) |n| {
                try say(ctx, m.auth_logged_in_as, &.{try printable(ctx, n)});
            } else try say(ctx, m.auth_logged_in, &.{});
        }

        fn logout(ctx: *Context) !void {
            const m = ctx.messages;
            switch (Hooks.logout(ctx) catch |err| return explain(ctx, err)) {
                .not_logged_in => try say(ctx, m.auth_not_logged_in, &.{}),
                .done => try say(ctx, m.auth_logged_out, &.{}),
                .not_revoked => {
                    try say(ctx, m.auth_logged_out, &.{});
                    ctx.warn("{s}", .{m.auth_not_revoked});
                },
            }
        }

        fn whoami(ctx: *Context) !void {
            const name: []const u8 = Hooks.whoami(ctx) catch |err| return explain(ctx, err);
            try ctx.out.print("{s}\n", .{try printable(ctx, name)});
        }
    };
    return .{
        .login = spec.command(.{
            .name = "login",
            .summary = "Log in",
            .description =
            \\Log in with the browser. Where there is none, as over SSH, or with --device, it
            \\shows a code to enter on another device, if the service has that.
            ,
            .flags = login_flags,
            .run = Run.login,
        }),
        .logout = spec.command(.{
            .name = "logout",
            .summary = "Log out, and forget the login kept here",
            .run = Run.logout,
        }),
        .whoami = spec.command(.{
            .name = "whoami",
            .summary = "Show who is logged in",
            .run = Run.whoami,
        }),
    };
}

/// Tells the user where to log in, for `sys.login.Login.login`.
pub const Ui = struct {
    ctx: *Context,

    /// The browser is being opened at `url`.
    pub fn showUrl(ui: Ui, url: []const u8) !void {
        try say(ui.ctx, ui.ctx.messages.auth_open_url, &.{url});
    }

    /// `code` is to be typed in at `url`, on any device.
    pub fn showCode(ui: Ui, url: []const u8, code: []const u8) !void {
        try say(ui.ctx, ui.ctx.messages.auth_enter_code, &.{ url, code });
    }
};

/// Says what `err` means, if it is one of a login's, and returns the error to end the
/// command with; any other error is returned as it is.
pub fn explain(ctx: *Context, err: anyerror) anyerror {
    const m = ctx.messages;
    return ctx.fail("{s}", .{switch (err) {
        error.NoKeychain => m.auth_no_keychain,
        error.NotLoggedIn => m.auth_not_logged_in,
        error.LoginExpired => m.auth_expired,
        error.LoginDenied => m.auth_denied,
        error.LoginTimedOut => m.auth_timed_out,
        error.LoginFailed => m.auth_failed,
        error.NoDeviceLogin => m.auth_no_device,
        error.ProviderUnreachable => m.auth_unreachable,
        else => return err,
    }});
}

fn say(ctx: *Context, template: []const u8, args: []const []const u8) !void {
    try Messages.render(ctx.err, template, args);
    try ctx.err.writeByte('\n');
}

/// `text`, which a service sent, with a space for each control character (they could write
/// over the screen) and for each that turns the direction of the text around.
fn printable(ctx: *Context, text: []const u8) ![]const u8 {
    const copy = try ctx.arena.dupe(u8, text);
    var i: usize = 0;
    while (i < copy.len) {
        const len = std.unicode.utf8ByteSequenceLength(copy[i]) catch 0;
        const whole = len > 0 and i + len <= copy.len;
        const point = if (whole) std.unicode.utf8Decode(copy[i..][0..len]) catch null else null;
        // Of what is not UTF-8, only the first byte is known to be wrong.
        const bytes = copy[i..][0..if (point == null) 1 else len];
        i += bytes.len;
        switch (point orelse 0) {
            0...0x1f, 0x7f...0x9f, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => {
                @memset(bytes, ' ');
            },
            else => {},
        }
    }
    return copy;
}

const testing = std.testing;
const cli_testing = @import("testing.zig");

test printable {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx: Context = undefined;
    ctx.arena = arena.allocator();
    const shown = try printable(&ctx, "a\x1b[2J\xc2\x9b\xe2\x80\xaeb\xc3\xa9\xff\xe2\x1b[");
    try testing.expectEqualStrings("a [2J     b\xc3\xa9   [", shown);
}

const TestHooks = struct {
    pub fn login(ctx: *Context, device: bool) !?[]const u8 {
        const ui: Ui = .{ .ctx = ctx };
        if (device) {
            try ui.showCode("https://x.test/d", "AB-CD");
        } else try ui.showUrl("https://x.test/a");
        if (ctx.environ.get("DENY") != null) return error.LoginDenied;
        return if (device) null else "ann\x1b[2J";
    }

    pub fn logout(ctx: *Context) !enum { not_logged_in, done, not_revoked } {
        return if (ctx.environ.get("OFFLINE") != null) .not_revoked else .done;
    }

    pub fn whoami(ctx: *Context) ![]const u8 {
        return if (ctx.environ.get("NOBODY") != null) error.NotLoggedIn else "ann";
    }
};
const test_commands = commands(TestHooks);
const test_root = spec.command(.{ .name = "app", .subcommands = .{
    test_commands.login, test_commands.logout, test_commands.whoami,
} });

test "login, logout, and whoami say what happened" {
    const Case = struct {
        args: []const []const u8,
        env: []const [2][]const u8 = &.{},
        out: []const u8 = "",
        err: []const u8 = "",
        status: u8 = 0,
    };
    for ([_]Case{
        .{
            .args = &.{"login"},
            .err = "Opening the browser to log in. If it does not open, visit:\n" ++
                "https://x.test/a\nLogged in as ann [2J.\n",
        },
        .{
            .args = &.{ "login", "--device" },
            .err = "To log in, visit https://x.test/d and enter the code AB-CD\nLogged in.\n",
        },
        .{
            .args = &.{ "login", "--device" },
            .env = &.{.{ "DENY", "1" }},
            .err = "To log in, visit https://x.test/d and enter the code AB-CD\n" ++
                "app: the login was refused\n",
            .status = 1,
        },
        .{ .args = &.{"logout"}, .err = "Logged out.\n" },
        .{
            .args = &.{"logout"},
            .env = &.{.{ "OFFLINE", "1" }},
            .err = "Logged out.\napp: warning: the login is forgotten here, but the service " ++
                "did not confirm that it ended\n",
        },
        .{ .args = &.{"whoami"}, .out = "ann\n" },
        .{
            .args = &.{"whoami"},
            .env = &.{.{ "NOBODY", "1" }},
            .err = "app: not logged in\n",
            .status = 1,
        },
    }) |case| {
        const app: @import("App.zig") = .{ .root = &test_root };
        const result = try cli_testing.run(app, case.args, .{ .env = case.env });
        defer result.deinit();
        try testing.expectEqualStrings(case.err, result.err);
        try testing.expectEqualStrings(case.out, result.out);
        try testing.expectEqual(case.status, result.status);
    }
}
