//! What `app-name` can be told by its configuration file, the environment, and flags. `load`
//! reads them; `zig build schema` writes the JSON Schema of `Settings` to
//! `zig-out/schema.json`, from which `termancy cfg init app-name.toml --schema
//! zig-out/schema.json` writes a starter file and `termancy cfg schema check` validates one.

const std = @import("std");
const cfg = @import("cfg");
const cli = @import("cli");
const field = @import("field");

pub const Settings = struct {
    greeting: []const u8 = "hello",
    times: u8 = 1,
};

/// What the settings mean and must be, wherever they come from.
pub const spec: field.Spec(Settings) = .{ .fields = .{
    .greeting = .{ .help = "How to greet" },
    .times = .{ .help = "How often", .checks = &.{.min(1)} },
} };
pub const settings = cfg.settings(Settings, field.Set(.{spec}), .{});

/// For `--help`: where else each can be set.
pub const sources = cfg.sourcesOf(settings, .{ .file = "config.toml", .env_prefix = "APP_NAME" });

/// The settings of a command whose flags they are too (see `cmd/hello.zig`): the defaults;
/// then the file `APP_NAME_CONFIG` names, or `app-name/config.toml` in the user's configuration
/// directory; then `APP_NAME_GREETING` and the like; then the flags.
pub fn load(ctx: *cli.Context) !Settings {
    var config: cfg.Config = try .initFor(settings, ctx.arena);
    var diag: cfg.Diagnostic = .{};
    config.useEnv(ctx.environ);
    _ = config.loadAppFile(ctx.io, "app-name", .{ .env = "APP_NAME_CONFIG" }, &diag) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoConfigDir => {},
            error.SyntaxError => return ctx.configError("{f}", .{diag}),
            else => return ctx.configError("cannot read the configuration: {t}", .{err}),
        };
    try config.useEnvPrefix("APP_NAME");
    try config.bindFlags(try ctx.changedFlags(), .{});
    // A misspelled key is an error, with a "did you mean"; without `.reject` it is ignored.
    return config.decode(settings, .{ .unknown = .reject }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.configError("{f}", .{diag}),
    };
}

/// For `zig build schema`: prints the JSON Schema of `Settings`.
pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    try cfg.schema.write(settings, init.arena.allocator(), &out.interface);
    try out.interface.flush();
}
