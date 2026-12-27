//! The code of README.md, which `check.zig` compares with it.

const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");

const Settings = struct {
    host: []const u8 = "localhost",
    port: u16 = 8080,
    timeout: cfg.Duration = .{ .ns = 30 * std.time.ns_per_s },
};

const ServeFlags = struct {
    config: ?[]const u8 = null,
    settings: Settings = .{}, // every setting is a flag too: --host, --port, --timeout
};

// What the values mean, for the file, the environment, and the flags alike.
const Specs = field.Set(.{
    field.Spec(Settings){ .fields = .{
        .port = .{ .help = "Port to listen on", .checks = &.{.min(1)} },
    } },
    field.Spec(ServeFlags){ .fields = .{ .config = .{ .help = "Config file" } } },
});

const settings = cfg.settings(Settings, Specs, .{});

// How they are spelled on the command line.
const serve_flags = cli.flags(ServeFlags, Specs, .{ .fields = .{
    .config = .{ .short = 'c' },
    .settings = .{ .name = "", .fields = .{ .port = .{ .short = 'p' } } },
} });

// Defaults, then the file, then APP_* variables, then the flags.
fn load(ctx: *cli.Context) !Settings {
    const flags = try ctx.flags(ServeFlags);
    var config: cfg.Config = try .initFor(settings, ctx.arena);
    if (flags.config) |file| try config.loadFile(ctx.io, .cwd(), file, null, null);
    config.useEnv(ctx.environ);
    try config.useEnvPrefix("APP"); // APP_PORT=9000
    try config.bindFlags(try ctx.changedFlags(), .{}); // --port 9001
    var diag: cfg.Diagnostic = .{};
    return config.decode(settings, .{}, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => ctx.configError("{f}", .{diag}),
    };
}

fn serve(ctx: *cli.Context, flags: ServeFlags) !void {
    const s = flags.settings;
    try ctx.out.print("listening on {s}:{d}\n", .{ s.host, s.port });
}

const root = cli.command(.{
    .name = "app",
    .summary = "An example",
    .subcommands = .{
        cli.command(.{
            .name = "serve",
            .summary = "Serve",
            .flags = serve_flags,
            .settings = .{ .field = .settings, .load = load },
            .run = serve,
        }),
    },
});

/// In a `build.zig`. Not compiled for real, as `std.Build` only is within one; the projects of
/// `termancy cli init`, which the end-to-end tests build, have the same.
pub fn addTo(b: anytype, exe: anytype, target: anytype, optimize: anytype) void {
    const termancy = b.dependency("termancy", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("cli", termancy.module("cli"));
    exe.root_module.addImport("cfg", termancy.module("cfg"));
    exe.root_module.addImport("field", termancy.module("field"));
    exe.root_module.addImport("tui", termancy.module("tui"));
    exe.root_module.addImport("sys", termancy.module("sys"));
}

test {
    std.testing.refAllDecls(@This());
}

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root, .version = "0.1.0" };
    return app.run(init);
}
