//! Must not compile: a command that reads standard input, which a call over MCP leaves empty.

const cli = @import("cli");

fn run(_: *cli.Context) !void {}

const bad = cli.command(.{ .name = "app", .reads_stdin = true, .mcp = .{}, .run = run });

comptime {
    _ = bad;
}
