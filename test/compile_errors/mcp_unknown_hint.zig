//! Must not compile: a hint for MCP that does not exist.

const cli = @import("cli");

fn run(_: *cli.Context) !void {}

const bad = cli.command(.{ .name = "app", .mcp = .{ .readonly = true }, .run = run });

comptime {
    _ = bad;
}
