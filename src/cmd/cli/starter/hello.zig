//! `hello`: greets someone, as the settings say.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");
const settings = @import("../settings.zig");

const Flags = struct {
    name: []const u8 = "world",
    settings: settings.Settings = .{}, // each is a flag too: --greeting, --times
};

/// What the flags mean.
const Specs = field.Set(.{ settings.spec, field.Spec(Flags){ .fields = .{
    .name = .{ .help = "Who to greet" },
} } });

pub const command = cli.command(.{
    .name = "hello",
    .summary = "Greet someone",
    // How they are spelled.
    .flags = cli.flags(Flags, Specs, .{ .fields = .{
        .name = .{ .short = 'n' },
        .settings = .{ .name = "" },
    } }),
    .settings = .{ .field = .settings, .load = settings.load, .sources = settings.sources },
    .run = run,
});

fn run(ctx: *cli.Context, flags: Flags) !void {
    for (0..flags.settings.times) |_| {
        try ctx.out.print("{s}, {s}\n", .{ flags.settings.greeting, flags.name });
    }
}

test "a flag wins over the environment, and that over the default" {
    const app: cli.App = .{ .root = &command, .completion_command = false };
    const result = try cli.testing.run(app, &.{ "--times", "2" }, .{
        .env = &.{ .{ "APP_NAME_GREETING", "hi" }, .{ "APP_NAME_TIMES", "3" } },
    });
    defer result.deinit();
    try result.expect(0, "hi, world\nhi, world\n", "");
}
