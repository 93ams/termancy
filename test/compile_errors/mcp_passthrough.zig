//! Must not compile: a command wrapping another's flags, which a call over MCP could then set.

const cli = @import("cli");

fn run(_: *cli.Context) !void {}

const bad = cli.command(.{
    .name = "app",
    .args = .{ .max = 0, .passthrough = true },
    .mcp = .{},
    .run = run,
});

comptime {
    _ = bad;
}
