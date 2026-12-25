//! A `cli` app whose commands run for a while, for `test/run/check.zig`: rows written as they
//! come, a flow that is killed and resumed, and `--watch`.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");

const Row = struct { id: u32, name: []const u8 };

/// Rows for half a minute, unless nobody reads them any more.
fn stream(ctx: *cli.Context) !void {
    const rows = try ctx.rows(Row);
    for (0..3000) |i| {
        try rows.write(&.{.{ .id = @intCast(i), .name = "row" }});
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
}

const Install = struct { how: enum { wait, fail, work } = .wait, copied: u32 = 0 };

const install_flow: cli.Flow(Install, enum { copy, register, start }) = .{
    .start = .copy,
    .steps = .{
        .copy = .{ .title = "Copy", .run = copy, .undo = uncopy, .next = .register },
        .register = .{ .title = "Register", .run = register, .next = .start },
        .start = .{ .title = "Start", .run = startUp },
    },
};

fn copy(ctx: *cli.Context, state: *Install) !void {
    state.copied += 1;
    try say(ctx, "copied {d}\n", .{state.copied});
}

fn uncopy(ctx: *cli.Context, state: *Install) !void {
    try say(ctx, "removed {d}\n", .{state.copied});
}

fn register(ctx: *cli.Context, _: *Install) !void {
    try say(ctx, "registered\n", .{});
}

fn startUp(ctx: *cli.Context, state: *Install) !void {
    try say(ctx, "starting {t}\n", .{state.how});
    switch (state.how) {
        .wait => try ctx.io.sleep(.fromSeconds(60), .awake),
        .fail => return error.Refused,
        .work => {},
    }
}

fn say(ctx: *cli.Context, comptime fmt: []const u8, args: anytype) !void {
    try ctx.out.print(fmt, args);
    try ctx.out.flush();
}

fn install(ctx: *cli.Context, flags: Install) !void {
    var state = flags;
    _ = try install_flow.runResumable(ctx, &state, .{});
}

const Build = struct {
    /// Goes on for a minute.
    slow: bool = false,
    /// Writes among the files it reads.
    write: bool = false,
    fail: bool = false,
};

const BuildArgs = struct { dir: []const u8 };

fn build(ctx: *cli.Context, flags: Build, args: BuildArgs) !void {
    const dir = try std.Io.Dir.cwd().openDir(ctx.io, args.dir, .{});
    const text = try dir.readFileAlloc(ctx.io, "a", ctx.arena, .unlimited);
    try say(ctx, "built {s}\n", .{text});
    if (flags.write) try dir.writeFile(ctx.io, .{ .sub_path = "out", .data = text });
    if (flags.fail) return ctx.exit(3);
    if (flags.slow) try ctx.io.sleep(.fromSeconds(60), .awake);
}

const root = cli.command(.{
    .name = "run-app",
    .subcommands = .{
        cli.command(.{ .name = "stream", .output = true, .columns = Row, .run = stream }),
        cli.command(.{
            .name = "install",
            .resumable = true,
            .flags = cli.flags(Install, field.none, .{
                .fields = .{ .copied = .{ .internal = true } },
            }),
            .run = install,
        }),
        cli.command(.{
            .name = "build",
            .args = BuildArgs,
            .flags = Build,
            .watch = .args,
            .run = build,
        }),
    },
});

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root, .cancel_on_interrupt = true };
    return app.run(init);
}
