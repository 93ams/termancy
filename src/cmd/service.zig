//! `termancy service`: termancy as a per-user background service (`sys.service`): a
//! systemd user unit on Linux, a launchd agent on macOS, a logon task on Windows.

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");
const service = sys.service;

const Os = enum { linux, macos, windows };

const InstallFlags = struct {
    name: []const u8 = "termancy",
    description: ?[]const u8 = null,
    env: []const []const u8 = &.{},
    log: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    restart: service.Restart = .on_failure,
    restart_delay: u32 = 5,
    os: ?Os = null,
};
const install_spec = field.Set(.{field.Spec(InstallFlags){ .fields = .{
    .name = .{ .help = "The service's name: the unit, label, or task" },
    .description = .{ .help = "One line describing it (default: termancy and its arguments)" },
    .env = .{ .help = "A variable for the program, NAME=value (repeatable)" },
    .log = .{ .help = "Append its output here (default: service.log in the state directory)" },
    .workdir = .{ .help = "Run it in this directory" },
    .restart = .{ .help = "When to start it again after it exits" },
    .restart_delay = .{ .help = "Seconds to wait before starting it again" },
    .os = .{ .help = "show: write the definition for this OS instead of this one" },
} }});
const install_flags = cli.flags(InstallFlags, install_spec, .{ .fields = .{
    .env = .{ .short = 'e', .value_name = "NAME=value" },
} });

const NameFlags = struct { name: []const u8 = "termancy" };
const name_flags = cli.flags(NameFlags, field.Set(.{field.Spec(NameFlags){ .fields = .{
    .name = .{ .help = "The service's name" },
} }}), .{});

pub const command = cli.command(.{
    .name = "service",
    .summary = "Run termancy in the background, as a per-user service",
    .description =
    \\Install termancy, with the arguments after --, as a service of your own: a systemd
    \\user unit on Linux (~/.config/systemd/user), a launchd agent on macOS
    \\(~/Library/LaunchAgents), a Scheduled Task at logon on Windows. No administrator
    \\rights are needed. It starts now and at each login, its output goes to a log in
    \\termancy's state directory, and it is restarted as --restart says.
    \\
    \\show prints the definition install would write, for this OS or --os, and changes
    \\nothing.
    ,
    .subcommands = .{
        cli.command(.{
            .name = "install",
            .summary = "Install and start the service",
            .args = .{ .min = 0, .max = null, .usage = "-- args...", .passthrough = true },
            .flags = install_flags,
            .examples =
            \\termancy service install -- serve -l 127.0.0.1:2222 -- htop
            \\termancy service install --name web --env TERM=xterm -- serve --web -- htop
            ,
            .run = runInstall,
        }),
        cli.command(.{
            .name = "show",
            .summary = "Print the definition install would write",
            .args = .{ .min = 0, .max = null, .usage = "-- args...", .passthrough = true },
            .flags = install_flags,
            .examples =
            \\termancy service show --os macos -- serve
            ,
            .run = runShow,
        }),
        cli.command(.{
            .name = "uninstall",
            .summary = "Stop the service and remove it",
            .flags = name_flags,
            .run = runUninstall,
        }),
        cli.command(.{
            .name = "start",
            .summary = "Start the installed service",
            .flags = name_flags,
            .run = runStart,
        }),
        cli.command(.{
            .name = "stop",
            .summary = "Stop the service until it is started again (or the next login)",
            .flags = name_flags,
            .run = runStop,
        }),
        cli.command(.{
            .name = "status",
            .summary = "Print whether the service is installed and running",
            .flags = name_flags,
            .exit_statuses = &.{
                .{ .code = 0, .meaning = "Running" },
                .{ .code = 3, .meaning = "Installed but not running, or not installed" },
            },
            .run = runStatus,
        }),
    },
});

/// The service `flags` and the words after `--` describe, for `os`.
fn describe(
    ctx: *cli.Context,
    flags: InstallFlags,
    os: sys.dirs.Os,
    environ: *const std.process.Environ.Map,
) !service.Service {
    const arena = ctx.arena;
    if (!service.isName(flags.name)) return ctx.usageError("{s}", .{invalid(error.InvalidName)});
    // Another OS's: where termancy would be installed there.
    const program = if (os != sys.dirs.native) try sys.dirs.join(arena, os, &.{
        try sys.dirs.binDir(arena, environ, os),
        if (os == .windows) "termancy.exe" else "termancy",
    }) else sys.exe.pathAlloc(ctx.io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return ctx.fail("cannot find the running executable: {t}", .{e}),
    };
    const args = if (ctx.passthrough.len > 0) ctx.passthrough else ctx.args;
    var env: std.ArrayList(service.EnvVar) = .empty;
    for (flags.env) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse
            return ctx.usageError("--env {s}: give NAME=value", .{pair});
        try env.append(arena, .{ .name = pair[0..eq], .value = pair[eq + 1 ..] });
    }
    const description = flags.description orelse
        try std.fmt.allocPrint(arena, "termancy {s}", .{try std.mem.join(arena, " ", args)});
    const log = flags.log orelse service.logPath(arena, environ, os, flags.name) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return ctx.fail("no state directory for the log: {t}", .{e}),
        };
    const s: service.Service = .{
        .name = flags.name,
        .description = std.mem.trimEnd(u8, description, " "),
        .program = program,
        .args = args,
        .environment = env.items,
        .log_path = log,
        .working_directory = flags.workdir,
        .restart = flags.restart,
        .restart_delay = flags.restart_delay,
    };
    service.validate(s, os) catch |err| return ctx.usageError("{s}", .{invalid(err)});
    return s;
}

fn invalid(err: service.ValidateError) []const u8 {
    return switch (err) {
        error.InvalidName => "--name: use letters, digits, and ._- only",
        error.NotAbsolute => "the program and --log must be absolute paths",
        error.UnsupportedCharacter => "a value holds a control character (or, on Windows, a \")",
        error.InvalidVariable => "--env: a variable name cannot be empty or hold =",
        error.UnsupportedOs => "services are supported on Linux, macOS, and Windows",
    };
}

fn runShow(ctx: *cli.Context, flags: InstallFlags) !void {
    const os: sys.dirs.Os = if (flags.os) |o| switch (o) {
        .linux => .linux,
        .macos => .macos,
        .windows => .windows,
    } else sys.dirs.native;
    // Another OS's directories, named from a stand-in home.
    var environ = ctx.environ;
    if (os != sys.dirs.native) {
        const other = try ctx.arena.create(std.process.Environ.Map);
        other.* = try ctx.environ.clone(ctx.arena);
        if (os == .windows) {
            try other.put("USERPROFILE", "C:\\Users\\you");
            try other.put("LOCALAPPDATA", "C:\\Users\\you\\AppData\\Local");
        } else if (sys.dirs.native == .windows) try other.put("HOME", "/home/you");
        environ = other;
    }
    const s = try describe(ctx, flags, os, environ);
    var target: service.Target = .{ .os = os };
    if (os == .windows) {
        target.user = "%USERDOMAIN%\\%USERNAME%";
        const definition = service.definitionPath(ctx.arena, environ, os, s.name) catch
            "service.xml";
        target.script = try service.scriptPath(ctx.arena, definition);
    }
    try service.write(s, target, ctx.out);
    if (os == .windows) {
        try ctx.out.print("\n{s}:\n", .{target.script});
        try service.writeScript(s, ctx.out);
    }
}

fn manager(ctx: *cli.Context) service.Manager {
    return .{ .gpa = ctx.gpa, .io = ctx.io, .environ = ctx.environ };
}

fn runInstall(ctx: *cli.Context, flags: InstallFlags) !void {
    if (flags.os != null) return ctx.usageError("--os is for show", .{});
    const s = try describe(ctx, flags, sys.dirs.native, ctx.environ);
    var m = manager(ctx);
    defer m.deinit();
    m.install(s) catch |err| return failed(ctx, &m, "install", err);
    try ctx.out.print("installed and started {s}; its output goes to {s}\n", .{
        s.name, s.log_path.?,
    });
}

fn runUninstall(ctx: *cli.Context, flags: NameFlags) !void {
    var m = manager(ctx);
    defer m.deinit();
    m.uninstall(flags.name) catch |err| return failed(ctx, &m, "uninstall", err);
    try ctx.out.print("removed {s}\n", .{flags.name});
}

fn runStart(ctx: *cli.Context, flags: NameFlags) !void {
    var m = manager(ctx);
    defer m.deinit();
    m.start(flags.name) catch |err| return failed(ctx, &m, "start", err);
}

fn runStop(ctx: *cli.Context, flags: NameFlags) !void {
    var m = manager(ctx);
    defer m.deinit();
    m.stop(flags.name) catch |err| return failed(ctx, &m, "stop", err);
}

fn runStatus(ctx: *cli.Context, flags: NameFlags) !void {
    var m = manager(ctx);
    defer m.deinit();
    const status = m.status(flags.name) catch |err| return failed(ctx, &m, "query", err);
    try ctx.out.print("{s}: {s}\n", .{ flags.name, switch (status) {
        .not_installed => "not installed",
        .running => "running",
        .stopped => "stopped",
        .failed => "failed",
    } });
    if (status != .running) return ctx.exit(3);
}

fn failed(ctx: *cli.Context, m: *const service.Manager, what: []const u8, err: anyerror) anyerror {
    if (err == error.OutOfMemory) return err;
    if (err == error.CommandFailed)
        return ctx.fail("cannot {s} the service: {s}", .{ what, m.diagnostic });
    return ctx.fail("cannot {s} the service: {t}", .{ what, err });
}
