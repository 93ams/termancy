//! Must not compile: a command that reads standard input, with `--watch`, whose runs have none.

const cli = @import("cli");

fn run(_: *cli.Context) !void {}

const bad = cli.command(.{ .name = "app", .reads_stdin = true, .watch = .args, .run = run });

comptime {
    _ = bad;
}
