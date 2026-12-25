//! Must not compile: `.columns` on a command that has no `-o`.

const cli = @import("cli");

const Row = struct { name: []const u8 };

fn run(_: *cli.Context) !void {}

const bad = cli.command(.{ .name = "app", .columns = Row, .run = run });

comptime {
    _ = bad;
}
