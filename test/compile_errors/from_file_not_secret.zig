//! Must not compile: a flag read from a file whose spec does not say it is a secret.

const cli = @import("cli");
const field = @import("field");

const Flags = struct { token: []const u8 };
const flags = cli.flags(Flags, field.none, .{ .fields = .{ .token = .{ .from_file = true } } });

const bad = cli.command(.{ .name = "app", .flags = flags });

comptime {
    _ = bad;
}
