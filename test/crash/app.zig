//! A `cli` app that panics, for `test/crash/check.zig`: `crash-app boom --token <secret>`.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");

pub const panic = cli.crash.handler(.{ .issues_url = "https://example.invalid/issues" });

const Flags = struct { token: []const u8 = "" };
const Specs = field.Set(.{field.Spec(Flags){ .fields = .{ .token = .{ .secret = true } } }});

fn boom(_: *cli.Context, flags: Flags) !void {
    if (flags.token.len > 0) @panic("boom");
}

const root = cli.command(.{
    .name = "crash-app",
    .subcommands = .{cli.command(.{
        .name = "boom",
        .flags = cli.flags(Flags, Specs, .{}),
        .run = boom,
    })},
});

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root, .version = "0.1.0" };
    return app.run(init);
}
