//! `termancy mcp`: the tools of an MCP server, for scripts: what there is, and one call; and
//! logging in to a server that wants it.

const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const sys = @import("sys");
const proxies = @import("proxy.zig");
const spin = @import("ui/spin.zig");
const Client = sys.mcp.Client;

const Flags = struct {
    url: ?[]const u8 = null,
    token: ?[]const u8 = null,
    timeout: cfg.Duration = .{ .ns = 60 * std.time.ns_per_s },
};
const server_flags = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .url = .{ .help = "Connect to the server at this URL, over Streamable HTTP" },
    .token = .{ .help = "The bearer token for --url", .secret = true },
    .timeout = .{ .help = "How long an answer may take; 0 for as long as it does" },
} }}), .{ .fields = .{
    .token = .{ .env = "TERMANCY_MCP_TOKEN", .from_file = true },
} });

const LoginFlags = struct {
    url: []const u8,
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    issuer: ?[]const u8 = null,
    device: bool = false,
    private_network: bool = false,
};
const login_flags = cli.flags(LoginFlags, field.Set(.{field.Spec(LoginFlags){ .fields = .{
    .url = .{ .help = "The server's URL" },
    .client_id = .{ .help = "The ID the login service knows this program by" },
    .client_secret = .{ .help = "The secret that goes with it", .secret = true },
    .issuer = .{ .help = "The login service that gave out the --client-id" },
    .device = .{ .help = "Show a code to enter on another device, and open no browser" },
    .private_network = .{ .help = "The login service may be in a private network" },
} }}), .{ .fields = .{
    .client_secret = .{ .env = "TERMANCY_MCP_CLIENT_SECRET", .from_file = true },
} });

const LogoutFlags = struct { url: []const u8, private_network: bool = false };
const logout_flags = cli.flags(LogoutFlags, field.Set(.{field.Spec(LogoutFlags){ .fields = .{
    .url = .{ .help = "The server's URL" },
    .private_network = .{ .help = "The login service may be in a private network" },
} }}), .{});

const about_server =
    \\
    \\The server is the command after --, started with this environment (less
    \\termancy's own secrets), spoken to over its
    \\standard input and output, and stopped after; what it logs goes to standard error. Or it
    \\is one at a --url, with the login of 'termancy mcp login' or a --token, which goes there
    \\over https alone, or to this machine. What a server says is printed without the escape
    \\sequences in it.
;

pub const command = cli.command(.{
    .name = "mcp",
    .summary = "List and call the tools of an MCP server",
    .subcommands = .{
        cli.command(.{
            .name = "tools",
            .summary = "List a server's tools",
            .description = "Print the name and description of each tool. -o json adds the " ++
                "schemas of the arguments\nand of the result, and the hints of what it does.\n" ++
                about_server,
            .args = .{ .max = 0, .usage = "[-- server [arg...]]", .passthrough = true },
            .flags = server_flags,
            .output = true,
            .examples =
            \\termancy mcp tools -- npx -y @modelcontextprotocol/server-everything
            \\TERMANCY_MCP_TOKEN=... termancy mcp tools --url https://mcp.example.com/mcp -o json
            ,
            .run = runTools,
        }),
        cli.command(.{
            .name = "call",
            .summary = "Call a tool, and print what it returns",
            .description = "Call <tool> with [arguments], a JSON object, or - to read one " ++
                "from standard input. Text\nis printed as it is, and -o json prints the whole " ++
                "result. The status is 1 when the tool\nfails, and what it says then goes to " ++
                "standard error.\n" ++ about_server,
            .args = .{
                .min = 1,
                .max = 2,
                .usage = "<tool> [arguments] [-- server [arg...]]",
                .passthrough = true,
            },
            .flags = server_flags,
            .output = true,
            .examples =
            \\termancy mcp call git_log '{"max_count": 3}' -- uvx mcp-server-git -r .
            \\termancy mcp call search - --url http://127.0.0.1:8080/mcp < query.json
            ,
            .run = runCall,
        }),
        cli.command(.{
            .name = "login",
            .summary = "Log in to a server",
            .description =
            \\Log in with the browser to the server at --url, for 'tools' and 'call' with the same
            \\--url. The server says where: that is shown, with what it asks for, and nothing opens
            \\until you agree. Where there is no browser, as over SSH, or with --device, it shows a
            \\code to enter on another device, if the login service has that.
            \\
            \\The login is kept in the system's keychain, and sent to that server alone. A login
            \\service that does not take programs it does not know needs a --client-id, registered
            \\there with the redirect URI http://127.0.0.1/callback; its secret goes to --issuer
            \\alone.
            ,
            .flags = login_flags,
            .confirm = true,
            .examples =
            \\termancy mcp login --url https://mcp.example.com/mcp
            ,
            .run = runLogin,
        }),
        cli.command(.{
            .name = "logout",
            .summary = "Log out of a server, and forget the login kept here",
            .flags = logout_flags,
            .run = runLogout,
        }),
    },
});

/// Asks before anything opens, then says where to go as `cli.auth.Ui` does.
const Ui = struct {
    ctx: *cli.Context,

    pub fn confirm(ui: Ui, r: sys.mcp.login.Request) !bool {
        const err = ui.ctx.err;
        try err.print("{s} wants you to log in at {s}", .{ r.server, r.issuer });
        if (!r.staysThere()) try err.print(", on the page {s}", .{r.authorize_url});
        for (r.scopes, 0..) |scope, i|
            try err.print("{s}{s}", .{ if (i == 0) "\nIt asks for: " else " ", scope });
        try err.writeByte('\n');
        try ui.ctx.confirm("Is that right?", .{});
        return true;
    }

    pub fn showUrl(ui: Ui, url: []const u8) !void {
        return (cli.auth.Ui{ .ctx = ui.ctx }).showUrl(url);
    }

    pub fn showCode(ui: Ui, url: []const u8, code: []const u8) !void {
        return (cli.auth.Ui{ .ctx = ui.ctx }).showCode(url, code);
    }
};

const Login = sys.mcp.login.Login(cfg.keychain.Keychain, Ui);

fn loginTo(ctx: *cli.Context, url: []const u8, dir: std.Io.Dir) Login {
    return .{
        .gpa = ctx.gpa,
        .io = ctx.io,
        .environ = ctx.environ,
        .url = url,
        .store = .{},
        .service = "termancy",
        .dir = dir,
        .client = .{ .name = "termancy" },
        .ui = null,
    };
}

/// Where a lock is while a login is renewed; it is there once somebody has logged in.
fn loginDir(ctx: *cli.Context) ![]const u8 {
    const state = try sys.dirs.nativePath(ctx.arena, ctx.environ, .state, "termancy");
    return std.fs.path.join(ctx.arena, &.{ state, "mcp" });
}

fn runLogin(ctx: *cli.Context, flags: LoginFlags) !void {
    if (flags.client_secret != null and flags.issuer == null)
        return ctx.usageError("a --client-secret needs the --issuer it is for", .{});
    const dir = try std.Io.Dir.cwd().createDirPathOpen(ctx.io, try loginDir(ctx), .{});
    defer dir.close(ctx.io);
    var login = loginTo(ctx, flags.url, dir);
    defer login.deinit();
    login.ui = .{ .ctx = ctx };
    login.client.id = flags.client_id;
    login.client.secret = flags.client_secret;
    login.client.issuer = flags.issuer;
    login.allow_private = flags.private_network;
    if (flags.device) login.method = .device;
    login.login() catch |err| return explain(ctx, &login, err);
    try ctx.err.print("logged in to {s}\n", .{flags.url});
}

fn runLogout(ctx: *cli.Context, flags: LogoutFlags) !void {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(ctx.io, try loginDir(ctx), .{});
    defer dir.close(ctx.io);
    var login = loginTo(ctx, flags.url, dir);
    defer login.deinit();
    login.allow_private = flags.private_network;
    const done = login.logout() catch |err| return explain(ctx, &login, err);
    try ctx.err.writeAll(switch (done) {
        .not_logged_in => "not logged in\n",
        .done, .not_revoked => "logged out\n",
    });
    if (done == .not_revoked) ctx.warn("{s}", .{ctx.messages.auth_not_revoked});
}

fn explain(ctx: *cli.Context, login: *const Login, err: anyerror) anyerror {
    return switch (err) {
        error.InsecureUrl => ctx.fail("the server's URL must be an https one", .{}),
        error.NoAuthorization => ctx.fail("the server does not say where to log in", .{}),
        error.WrongResource => ctx.fail("what the server says of its login is for another " ++
            "server", .{}),
        error.UnsafeUrl => ctx.fail("the server's login leads to an address that is not https, " ++
            "or in a private network (--private-network allows that)", .{}),
        error.WrongIssuer => ctx.fail("the login service is not the one it should be", .{}),
        error.NoPkce => ctx.fail("the login service does not protect logins with PKCE", .{}),
        error.NotRegistered => ctx.fail("the login service takes only programs it knows: " ++
            "register one there, and give its --client-id", .{}),
        error.KeychainUnavailable => cli.auth.explain(ctx, error.NoKeychain),
        error.LoginFailed => if (login.failure) |code|
            ctx.fail("{s} ({t})", .{ ctx.messages.auth_failed, code })
        else
            cli.auth.explain(ctx, err),
        else => cli.auth.explain(ctx, err),
    };
}

fn runTools(ctx: *cli.Context, flags: Flags) !void {
    return with(ctx, flags, {}, listTools);
}

/// As MCP writes it, which is what a script knows.
const WireTool = struct {
    name: []const u8,
    title: ?[]const u8,
    description: ?[]const u8,
    inputSchema: std.json.Value,
    outputSchema: ?std.json.Value,
    annotations: struct {
        readOnlyHint: ?bool,
        destructiveHint: ?bool,
        idempotentHint: ?bool,
        openWorldHint: ?bool,
    },
};

fn listTools(ctx: *cli.Context, client: *Client, _: void) !void {
    const tools = client.tools(ctx.arena) catch |err| return failed(ctx, client, err);
    if (ctx.output != .text) {
        const list = try ctx.arena.alloc(WireTool, tools.len);
        for (tools, list) |tool, *one| one.* = .{
            .name = tool.name,
            .title = if (tool.title.len > 0) tool.title else null,
            .description = if (tool.description.len > 0) tool.description else null,
            .inputSchema = tool.input_schema,
            .outputSchema = tool.output_schema,
            .annotations = .{
                .readOnlyHint = tool.read_only,
                .destructiveHint = tool.destructive,
                .idempotentHint = tool.idempotent,
                .openWorldHint = tool.open_world,
            },
        };
        return writeJson(ctx, list);
    }
    for (tools) |tool| {
        try ctx.out.print("{f}\n", .{Client.shown(tool.name)});
        var lines = std.mem.tokenizeScalar(u8, tool.description, '\n');
        while (lines.next()) |line| try ctx.out.print("    {f}\n", .{Client.shown(line)});
    }
}

const Call = struct { tool: []const u8, arguments: []const u8 };

fn runCall(ctx: *cli.Context, flags: Flags) !void {
    var arguments: []const u8 = if (ctx.args.len > 1) ctx.args[1] else "{}";
    if (std.mem.eql(u8, arguments, "-")) {
        var buffer: [4096]u8 = undefined;
        var in = std.Io.File.stdin().readerStreaming(ctx.io, &buffer);
        arguments = in.interface.allocRemaining(ctx.arena, .limited(16 << 20)) catch |err|
            switch (err) {
                error.ReadFailed => return in.err.?,
                else => |e| return e,
            };
    }
    return with(ctx, flags, Call{ .tool = ctx.args[0], .arguments = arguments }, callTool);
}

fn callTool(ctx: *cli.Context, client: *Client, call: Call) !void {
    const result = client.callText(ctx.arena, call.tool, call.arguments, .{}) catch |err|
        return if (err == error.InvalidArguments)
            ctx.usageError("the arguments must be a JSON object", .{})
        else
            failed(ctx, client, err);
    if (ctx.output != .text) {
        try writeJson(ctx, .{
            .content = result.content,
            .structuredContent = result.structured,
            .isError = result.is_error,
        });
    } else try (if (result.is_error) ctx.err else ctx.out).print("{f}", .{result});
    if (result.is_error) return ctx.exit(1);
}

/// Escapes all but ASCII, so that nothing in it acts on a terminal. YAML has JSON in it.
fn writeJson(ctx: *cli.Context, value: anytype) !void {
    try std.json.Stringify.value(value, .{
        .whitespace = if (ctx.output == .jsonl) .minified else .indent_2,
        .escape_unicode = true,
        .emit_null_optional_fields = false,
    }, ctx.out);
    try ctx.out.writeByte('\n');
}

/// Has `run` use the server that `flags` or the command line name.
fn with(
    ctx: *cli.Context,
    flags: Flags,
    what: anytype,
    comptime run: fn (*cli.Context, *Client, @TypeOf(what)) anyerror!void,
) !void {
    if ((flags.url == null) == (ctx.passthrough.len == 0))
        return ctx.usageError("give a --url, or a server to start after --, and not both", .{});
    // Only if somebody has logged in is the keychain asked.
    const dir: ?std.Io.Dir = if (flags.url == null or flags.token != null) null else dir: {
        const path = loginDir(ctx) catch break :dir null;
        break :dir std.Io.Dir.cwd().openDir(ctx.io, path, .{}) catch null;
    };
    defer if (dir) |d| d.close(ctx.io);
    var login = loginTo(ctx, flags.url orelse "", dir orelse .cwd());
    defer login.deinit();
    login.looked = dir == null;
    const limit: std.Io.Duration = .fromNanoseconds(flags.timeout.ns);
    var why: std.Io.Writer.Allocating = .init(ctx.arena);
    var options: Client.Options = .{
        .version = "1",
        .timeout = if (limit.nanoseconds > 0) limit else null,
        .stderr = .inherit,
        .why = &why.writer,
    };
    if (flags.url == null) {
        const argv = ctx.passthrough;
        // Somebody else's program.
        const environ = try @import("serve.zig").withoutSecrets(ctx);
        const client = Client.start(ctx.gpa, ctx.io, argv, &environ, options) catch |err|
            return switch (err) {
                error.FileNotFound => spin.spawnFailed(ctx, argv[0], error.FileNotFound),
                error.OutOfMemory, error.Canceled => err,
                else => refused(ctx, argv[0], why.written(), err),
            };
        defer client.close();
        return run(ctx, client, what);
    }
    var proxy: sys.Proxy = undefined;
    try proxies.init(ctx, &proxy);
    defer proxy.deinit();
    errdefer proxies.explain(ctx, &proxy);
    var http: std.http.Client = .{ .allocator = ctx.gpa, .io = proxy.io() };
    defer http.deinit();
    // One without TLS elsewhere gets no login; it may want none.
    if (flags.token == null and login.takes()) options.auth = login.authorizer();
    const client = Client.connect(ctx.gpa, .{
        .client = &http,
        .base_url = flags.url.?,
        .auth = if (flags.token) |token| &.{.{ .token = token }} else &.{},
    }, options) catch |err| return switch (err) {
        error.InsecureUrl => ctx.fail("a token is not sent over plain http", .{}),
        error.OutOfMemory, error.Canceled => err,
        else => if (login.wanted)
            needsLogin(ctx)
        else
            refused(ctx, flags.url.?, why.written(), err),
    };
    defer client.close();
    return run(ctx, client, what) catch |err| if (login.wanted) needsLogin(ctx) else err;
}

fn needsLogin(ctx: *cli.Context) anyerror {
    return ctx.fail("the server wants a login: run 'termancy mcp login' with the same --url", .{});
}

fn refused(ctx: *cli.Context, server: []const u8, why: []const u8, err: anyerror) anyerror {
    if (why.len > 0) return ctx.fail("{s}: {s}", .{ server, why });
    return ctx.fail("{s}: {t}", .{ server, err });
}

fn failed(ctx: *cli.Context, client: *const Client, err: anyerror) anyerror {
    if (err == error.OutOfMemory or err == error.Canceled) return err;
    if (client.failure) |failure| return ctx.fail("{f}", .{failure});
    return ctx.fail("the server's answer: {t}", .{err});
}
