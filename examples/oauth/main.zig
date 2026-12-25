//! A client of a web service whose users log in with their browser, to show how `cli.auth`
//! (the commands), `sys.login` (OAuth 2.0), and `cfg.keychain` (where the tokens stay) go
//! together:
//!
//! - `oauth login`: opens the browser and waits for it; `--device`, or a session over SSH,
//!   shows a code to enter elsewhere. The tokens go to the keychain and nowhere else;
//! - `oauth whoami`: a request with the access token, which is renewed when it is due, or
//!   when the service refuses it;
//! - `oauth logout`: revokes the tokens and forgets them;
//! - `oauth demo`: all of it against a provider of its own on the loopback (`provider.zig`),
//!   with neither a browser nor the keychain.
//!
//! The service is made up: put your own endpoints in `Service`.
//!
//!     zig build examples
//!     zig-out/bin/oauth demo --dir /tmp

const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const sys = @import("sys");
const Demo = @import("provider.zig");

/// Where the service is and how its users log in; `demo` has its own.
const Service = struct {
    provider: sys.login.Provider = .{
        .client_id = "oauth-example",
        .authorize_url = "https://auth.example.com/authorize",
        .token_url = "https://auth.example.com/token",
        .device_url = "https://auth.example.com/device",
        .revoke_url = "https://auth.example.com/revoke",
        .scopes = &.{ "profile", "offline_access" },
    },
    userinfo_url: []const u8 = "https://api.example.com/me",
    keychain: cfg.keychain.Keychain = .{},
    opener: sys.login.Opener = .system,
    /// The state directory; null for the user's.
    dir: ?[]const u8 = null,
};

/// What each command needs: a client, through the proxy if there is one, and the login.
const Session = struct {
    proxy: sys.Proxy,
    client: std.http.Client,
    dir: std.Io.Dir,
    login: sys.login.Login(cfg.keychain.Keychain),
    service: *Service,

    /// In place, as `login` points into it.
    fn open(s: *Session, ctx: *cli.Context) !void {
        const service = ctx.data(*Service);
        const path = service.dir orelse
            try sys.dirs.nativePath(ctx.arena, ctx.environ, .state, "oauth-example");
        const dir = try std.Io.Dir.cwd().createDirPathOpen(ctx.io, path, .{});
        errdefer dir.close(ctx.io);
        s.proxy.init(ctx.gpa, ctx.io, ctx.environ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return ctx.fail("{s}", .{s.proxy.failure().?}),
        };
        s.dir = dir;
        s.service = service;
        s.client = .{ .allocator = ctx.gpa, .io = s.proxy.io() };
        s.login = .{
            .io = ctx.io,
            .client = &s.client,
            .environ = ctx.environ,
            .provider = service.provider,
            .store = service.keychain,
            .service = "oauth-example",
            .dir = dir,
            .opener = service.opener,
        };
    }

    fn close(s: *Session) void {
        s.client.deinit();
        s.proxy.deinit();
        s.dir.close(s.login.io);
    }

    /// Who the service says it is: a request as any other command would make.
    fn userName(s: *Session, ctx: *cli.Context) ![]const u8 {
        var token = try s.login.accessToken(ctx.arena);
        var body: std.Io.Writer.Allocating = .init(ctx.arena);
        var status = try s.get(ctx, token, &body.writer);
        if (status == .unauthorized) {
            token = try s.login.accessTokenAfter(ctx.arena, token);
            body.clearRetainingCapacity();
            status = try s.get(ctx, token, &body.writer);
        }
        if (status != .ok) return error.RequestFailed;
        const User = struct { name: []const u8 };
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const user = try std.json.parseFromSliceLeaky(User, ctx.arena, body.written(), options);
        return user.name;
    }

    fn get(
        s: *Session,
        ctx: *cli.Context,
        token: []const u8,
        out: *std.Io.Writer,
    ) !std.http.Status {
        const result = try s.client.fetch(.{
            .location = .{ .url = s.service.userinfo_url },
            .headers = .{ .authorization = .{
                .override = try std.mem.concat(ctx.arena, u8, &.{ "Bearer ", token }),
            } },
            // A redirect to another host would take the token there.
            .redirect_behavior = .not_allowed,
            .response_writer = out,
        });
        return result.status;
    }
};

const Hooks = struct {
    pub fn login(ctx: *cli.Context, device: bool) !?[]const u8 {
        var s: Session = undefined;
        try s.open(ctx);
        defer s.close();
        try s.login.login(if (device) .device else .auto, cli.auth.Ui{ .ctx = ctx });
        return try s.userName(ctx);
    }

    pub fn logout(ctx: *cli.Context) !sys.login.Logout {
        var s: Session = undefined;
        try s.open(ctx);
        defer s.close();
        return s.login.logout();
    }

    pub fn whoami(ctx: *cli.Context) ![]const u8 {
        var s: Session = undefined;
        try s.open(ctx);
        defer s.close();
        return s.userName(ctx);
    }
};

const auth = cli.auth.commands(Hooks);

const DemoFlags = struct { dir: []const u8 };
const root = cli.command(.{
    .name = "oauth",
    .summary = "Log in to a web service, and ask it who you are",
    .subcommands = .{
        auth.login,
        auth.logout,
        auth.whoami,
        cli.command(.{
            .name = "demo",
            .summary = "Log in, ask, and log out, all on this machine",
            .flags = cli.flags(DemoFlags, field.Set(.{field.Spec(DemoFlags){ .fields = .{
                .dir = .{ .help = "An existing directory for the login's lock" },
            } }}), .{}),
            .run = runDemo,
        }),
    },
});

fn runDemo(ctx: *cli.Context, flags: DemoFlags) !void {
    var demo: Demo = undefined;
    try demo.start(ctx.io, ctx.gpa);
    defer demo.stop();
    var service: Service = .{
        .provider = .{
            .client_id = "demo",
            .authorize_url = try demo.url(ctx.arena, "/authorize"),
            .token_url = try demo.url(ctx.arena, "/token"),
            .revoke_url = try demo.url(ctx.arena, "/revoke"),
        },
        .userinfo_url = try demo.url(ctx.arena, "/me"),
        .keychain = .{ .os = .linux, .runner = demo.keychain() },
        .opener = .{ .context = &demo, .open = Demo.visit },
        .dir = flags.dir,
    };
    const own, const environ = .{ ctx.user_data, ctx.environ };
    defer ctx.user_data, ctx.environ = .{ own, environ };
    ctx.user_data = &service;
    // No proxy has a part in it, whatever the environment says.
    const none: std.process.Environ.Map = .init(ctx.arena);
    ctx.environ = &none;
    // The browser is `Demo.visit`: no use telling the user where it went.
    var quiet: std.Io.Writer.Discarding = .init(&.{});
    const err_out = ctx.err;
    ctx.err = &quiet.writer;
    const result = demonstrate(ctx);
    ctx.err = err_out;
    result catch |err| return cli.auth.explain(ctx, err);
}

fn demonstrate(ctx: *cli.Context) !void {
    try ctx.out.print("logged in as {s}\n", .{(try Hooks.login(ctx, false)).?});
    // The provider's tokens last a second, so this renews one.
    try ctx.out.print("still {s}\n", .{try Hooks.whoami(ctx)});
    try ctx.out.print("logout: {t}\n", .{try Hooks.logout(ctx)});
    _ = Hooks.whoami(ctx) catch |err| switch (err) {
        error.NotLoggedIn => return ctx.out.writeAll("nobody is logged in\n"),
        else => return err,
    };
}

pub fn main(init: std.process.Init) u8 {
    var service: Service = .{};
    const app: cli.App = .{ .root = &root, .data = &service };
    return app.run(init);
}

const testing = std.testing;

test "logs in, asks, renews, and logs out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var service: Service = .{};
    const app: cli.App = .{ .root = &root, .data = &service };
    const result = try cli.testing.run(app, &.{ "demo", "--dir", dir }, .{});
    defer result.deinit();
    try testing.expectEqualStrings(
        "logged in as ada\nstill ada\nlogout: done\nnobody is logged in\n",
        result.out,
    );
    try testing.expectEqual(0, result.status);
}
