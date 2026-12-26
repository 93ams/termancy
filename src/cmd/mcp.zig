//! `termancy mcp`: the tools of an MCP server, for scripts: what there is, and one call.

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

const about_server =
    \\
    \\The server is the command after --, started with this environment, spoken to over its
    \\standard input and output, and stopped after; what it logs goes to standard error. Or it
    \\is one at a --url; the token goes there over https alone, or to this machine. What a
    \\server says is printed without the escape sequences in it.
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
    },
});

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
    const limit: std.Io.Duration = .fromNanoseconds(flags.timeout.ns);
    var why: std.Io.Writer.Allocating = .init(ctx.arena);
    const options: Client.Options = .{
        .version = "1",
        .timeout = if (limit.nanoseconds > 0) limit else null,
        .stderr = .inherit,
        .why = &why.writer,
    };
    if (flags.url == null) {
        const argv = ctx.passthrough;
        const client = Client.start(ctx.gpa, ctx.io, argv, ctx.environ, options) catch |err|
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
    const client = Client.connect(ctx.gpa, .{
        .client = &http,
        .base_url = flags.url.?,
        .auth = if (flags.token) |token| &.{.{ .token = token }} else &.{},
    }, options) catch |err| return switch (err) {
        error.InsecureUrl => ctx.fail("a token is not sent over plain http", .{}),
        error.OutOfMemory, error.Canceled => err,
        else => refused(ctx, flags.url.?, why.written(), err),
    };
    defer client.close();
    return run(ctx, client, what);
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
