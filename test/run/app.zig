//! A `cli` app whose commands run for a while, for `test/run/check.zig`: rows written as they
//! come.

const std = @import("std");
const cli = @import("cli");

const Row = struct { id: u32, name: []const u8 };

/// Rows for half a minute, unless nobody reads them any more.
fn stream(ctx: *cli.Context) !void {
    const rows = try ctx.rows(Row);
    for (0..3000) |i| {
        try rows.write(&.{.{ .id = @intCast(i), .name = "row" }});
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
}

const root = cli.command(.{
    .name = "run-app",
    .subcommands = .{
        cli.command(.{ .name = "stream", .output = true, .columns = Row, .run = stream }),
    },
});

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root };
    return app.run(init);
}
