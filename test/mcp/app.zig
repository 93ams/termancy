//! A `cli` app served over MCP, for `test/mcp/check.zig`: `mcp-app mcp`, and `mcp-app serve` over
//! HTTP.

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");

const Global = struct { token: ?[]const u8 = null };
const global_flags = cli.flags(
    Global,
    field.Set(.{field.Spec(Global){ .fields = .{ .token = .{ .secret = true } } }}),
    .{ .fields = .{ .token = .{ .env = "MCP_APP_TOKEN", .from_file = true } } },
);

const EchoFlags = struct {
    name: []const u8 = "",
    tag: []const []const u8 = &.{},
    count: u8 = 1,
    force: bool = false,
};
const EchoSpecs = field.Set(.{field.Spec(EchoFlags){ .fields = .{
    .count = .{ .checks = &.{.max(9)} },
} }});
const EchoArgs = struct { words: []const []const u8 = &.{} };

/// Says what it was given, and whether anything can be read from standard input.
fn echo(ctx: *cli.Context, flags: EchoFlags, args: EchoArgs) !void {
    const token = (try ctx.flags(Global)).token orelse "";
    var buffer: [16]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(ctx.io, &buffer);
    try ctx.render(.{
        .name = flags.name,
        .tag = flags.tag,
        .count = flags.count,
        .force = flags.force,
        .words = args.words,
        .token_len = token.len,
        .stdin_empty = if (in.interface.takeByte()) |_| false else |err| err == error.EndOfStream,
    });
}

const Row = struct { name: []const u8, size: u32 };

fn list(ctx: *cli.Context) !void {
    const rows = [_]Row{ .{ .name = "a", .size = 1 }, .{ .name = "b", .size = 20 } };
    try ctx.render(@as([]const Row, &rows));
}

/// Writes around `ctx.out`, what would look like a message.
fn raw(ctx: *cli.Context) !void {
    try std.Io.File.stdout().writeStreamingAll(
        ctx.io,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n",
    );
}

fn boom(_: *cli.Context) !void {
    @panic("boom");
}

fn flood(ctx: *cli.Context) !void {
    while (true) try ctx.out.writeAll("0123456789abcdef");
}

const BeatFlags = struct {
    /// Ignore SIGTERM.
    stubborn: bool = false,
    /// Stop after so many; 0 for never.
    limit: u32 = 0,
};
const BeatArgs = struct { file: []const u8 };

/// Appends to a file until it is stopped, so that a file that no longer grows says it was.
fn beat(ctx: *cli.Context, flags: BeatFlags, args: BeatArgs) !void {
    if (comptime builtin.os.tag != .windows) if (flags.stubborn) {
        std.posix.sigaction(.TERM, &.{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, null);
    };
    const file = try std.Io.Dir.cwd().createFile(ctx.io, args.file, .{});
    defer file.close(ctx.io);
    var n: u32 = 0;
    while (flags.limit == 0 or n < flags.limit) : (n += 1) {
        try file.writeStreamingAll(ctx.io, ".");
        try ctx.io.sleep(.fromMilliseconds(20), .awake);
    }
}

const DetachFlags = struct {
    /// Stay until the other ends.
    wait: bool = false,
};

/// Leaves `beat` running with this command's standard output.
fn detach(ctx: *cli.Context, flags: DetachFlags, args: BeatArgs) !void {
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{
            try std.process.executablePathAlloc(ctx.io, ctx.arena),
            "beat",
            if (flags.wait) "--limit=1500" else "--limit=500",
            args.file,
        },
    });
    if (flags.wait) _ = try child.wait(ctx.io);
    try ctx.out.writeAll("detached\n");
}

fn slow(ctx: *cli.Context) !void {
    try ctx.io.sleep(.fromMilliseconds(100), .awake);
    try ctx.out.writeAll("slow\n");
}

/// Says how far it is, between other text on standard error, and whether anyone listens.
fn work(ctx: *cli.Context) !void {
    try ctx.err.writeAll("begin");
    for (1..4) |done| {
        ctx.progress(done, 3, "step");
        try ctx.io.sleep(.fromMilliseconds(110), .awake);
    }
    try ctx.err.writeAll(" end\n");
    try ctx.out.writeAll(if (ctx.environ.contains("CLI_MCP_PROGRESS")) "heard\n" else "alone\n");
}

fn bytes(ctx: *cli.Context) !void {
    try ctx.out.writeAll("\xff\x00\x01");
}

fn wipe(ctx: *cli.Context) !void {
    try ctx.out.writeAll("wiped\n");
}

fn env(ctx: *cli.Context) !void {
    try ctx.out.writeAll(if (ctx.environ.contains("MCP_APP_SERVE")) "leaked\n" else "clean\n");
}

const ServeFlags = struct { serve_token: []const u8 };

fn serve(ctx: *cli.Context, flags: ServeFlags) !void {
    var server: sys.mcp.Server = try .listen(ctx.io, .{ .auth = .{ .token = flags.serve_token } });
    defer server.deinit(ctx.io);
    try ctx.err.print("{f}\n", .{server});
    try ctx.err.flush();
    try cli.mcp.serveOver(ctx, .{}, &server);
}

const root = cli.command(.{
    .name = "mcp-app",
    .persistent_flags = global_flags,
    .subcommands = .{
        cli.command(.{
            .name = "echo",
            .summary = "Say what was given",
            .flags = cli.flags(EchoFlags, EchoSpecs, .{}),
            .args = EchoArgs,
            .output = true,
            .mcp = .{ .read_only = true },
            .run = echo,
        }),
        cli.command(.{
            .name = "list",
            .output = true,
            .columns = Row,
            .mcp = .{ .read_only = true, .title = "List" },
            .run = list,
        }),
        cli.command(.{ .name = "raw", .mcp = .{}, .run = raw }),
        cli.command(.{ .name = "boom", .mcp = .{}, .run = boom }),
        cli.command(.{ .name = "flood", .mcp = .{}, .run = flood }),
        cli.command(.{
            .name = "beat",
            .flags = cli.flags(BeatFlags, field.none, .{}),
            .args = BeatArgs,
            .mcp = .{},
            .run = beat,
        }),
        cli.command(.{
            .name = "detach",
            .flags = cli.flags(DetachFlags, field.none, .{}),
            .args = BeatArgs,
            .mcp = .{},
            .run = detach,
        }),
        cli.command(.{ .name = "slow", .mcp = .{}, .run = slow }),
        cli.command(.{
            .name = "wipe",
            .confirm = "Wipe everything?",
            .mcp = .{ .skip_confirmation = true },
            .run = wipe,
        }),
        cli.command(.{ .name = "work", .mcp = .{}, .run = work }),
        cli.command(.{ .name = "bytes", .run = bytes }),
        cli.command(.{ .name = "private", .run = wipe }),
        cli.command(.{ .name = "env", .mcp = .{}, .run = env }),
        cli.command(.{
            .name = "serve",
            .flags = cli.flags(ServeFlags, field.Set(.{field.Spec(ServeFlags){
                .fields = .{ .serve_token = .{ .secret = true } },
            }}), .{ .fields = .{ .serve_token = .{ .env = "MCP_APP_SERVE", .from_file = true } } }),
            .run = serve,
        }),
        cli.mcp.command,
        brief,
    },
});

/// `mcp`, which stops a call after half a second and has something to read.
const brief = named: {
    var command = cli.mcp.commandWith(.{
        .timeout = .fromMilliseconds(500),
        .resources = &.{
            .{ .uri = "app://rows", .name = "rows", .args = &.{ "list", "-o", "json" } },
            .{ .uri = "app://bytes", .name = "bytes", .args = &.{"bytes"} },
        },
    });
    command.name = "mcp-brief";
    break :named command;
};

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root, .version = "0.1.0" };
    return app.run(init);
}
