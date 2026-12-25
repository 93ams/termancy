//! Must not compile: a confirmed command offered over MCP without saying that nobody is asked.

const cli = @import("cli");

fn run(_: *cli.Context) !void {}

const bad = cli.command(.{ .name = "app", .confirm = "Sure?", .mcp = .{}, .run = run });

comptime {
    _ = bad;
}
