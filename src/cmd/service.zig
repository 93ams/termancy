//! `termancy service`: termancy as a per-user background service (`sys.service`): a
//! systemd user unit on Linux, a launchd agent on macOS, a logon task on Windows; and
//! `termancy service schedule`: any program run at times, by the same three.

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

const ScheduleFlags = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    env: []const []const u8 = &.{},
    log: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    os: ?Os = null,
};
const schedule_flags = cli.flags(ScheduleFlags, field.Set(.{field.Spec(ScheduleFlags){ .fields = .{
    .name = .{ .help = "What to call it: the unit, label, or task" },
    .description = .{ .help = "One line describing it (default: the command)" },
    .env = .{ .help = "A variable for the program, NAME=value (repeatable)" },
    .log = .{ .help = "Append its output here (default: service.log in its state directory)" },
    .workdir = .{ .help = "Run it in this directory" },
    .os = .{ .help = "--dry-run: write the definition for this OS instead of this one" },
} }}), .{ .fields = .{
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
    \\
    \\schedule runs any command at times instead. status, start (run it now), stop, and
    \\uninstall take its --name.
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
            .name = "schedule",
            .summary = "Run a command at times",
            .description =
            \\Run the command after -- at the times given, by the local clock:
            \\
            \\  every 15m, every 6h   on the clock: :00, :15, ...; 00:00, 06:00, ...
            \\  03:00                 every day
            \\  mon 09:30             on days: mon,thu or mon-fri
            \\
            \\It runs as you, while you are logged in, with a systemd timer, launchd, or Task
            \\Scheduler, and never twice at once. It does not get your shell's variables: give
            \\it what it needs with --env. A name in use is replaced. --dry-run prints the
            \\definition and changes nothing.
            ,
            .args = .{ .min = 1, .max = 2, .usage = "<when> -- command...", .passthrough = true },
            .flags = schedule_flags,
            .dry_run = true,
            .examples =
            \\termancy service schedule 03:00 --name backup -- restic backup ~/work
            \\termancy service schedule every 15m --name mail -- mbsync -a
            \\termancy service schedule mon-fri 09:00 --name report --dry-run -- ./report.sh
            ,
            .run = runSchedule,
        }),
        cli.command(.{
            .name = "uninstall",
            .summary = "Stop the service and remove it",
            .flags = name_flags,
            .run = runUninstall,
        }),
        cli.command(.{
            .name = "start",
            .summary = "Start the installed service, or run a scheduled command now",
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
            .summary = "Print whether the service is installed and running, or when it runs",
            .flags = name_flags,
            .exit_statuses = &.{
                .{ .code = 0, .meaning = "Running, or scheduled" },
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
    // Another OS's: where termancy would be installed there.
    const program = if (os != sys.dirs.native) try sys.dirs.join(arena, os, &.{
        try sys.dirs.binDir(arena, environ, os),
        if (os == .windows) "termancy.exe" else "termancy",
    }) else sys.exe.pathAlloc(ctx.io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return ctx.fail("cannot find the running executable: {t}", .{e}),
    };
    const args = if (ctx.passthrough.len > 0) ctx.passthrough else ctx.args;
    var s = try common(ctx, flags, os, environ);
    s.program = program;
    s.args = args;
    s.restart = flags.restart;
    s.restart_delay = flags.restart_delay;
    if (flags.description == null) {
        const line = try std.fmt.allocPrint(arena, "termancy {s}", .{
            try std.mem.join(arena, " ", args),
        });
        s.description = std.mem.trimEnd(u8, line, " ");
    }
    service.validate(s, os) catch |err| return ctx.usageError("{s}", .{invalid(err)});
    return s;
}

/// What the flags of `install` and `schedule` have in common; the program is left out.
fn common(
    ctx: *cli.Context,
    flags: anytype,
    os: sys.dirs.Os,
    environ: *const std.process.Environ.Map,
) !service.Service {
    const arena = ctx.arena;
    if (!service.isName(flags.name)) return ctx.usageError("{s}", .{invalid(error.InvalidName)});
    var env: std.ArrayList(service.EnvVar) = .empty;
    for (flags.env) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse
            return ctx.usageError("--env {s}: give NAME=value", .{pair});
        try env.append(arena, .{ .name = pair[0..eq], .value = pair[eq + 1 ..] });
    }
    const log = flags.log orelse service.logPath(arena, environ, os, flags.name) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return ctx.fail("no state directory for the log: {t}", .{e}),
        };
    return .{
        .name = flags.name,
        .description = flags.description orelse "",
        .program = "",
        .environment = env.items,
        .log_path = log,
        .working_directory = flags.workdir,
    };
}

fn invalid(err: service.ValidateError) []const u8 {
    return switch (err) {
        error.InvalidName => "--name: use letters, digits, and ._- only",
        error.NotAbsolute => "the program and --log must be absolute paths",
        error.UnsupportedCharacter => "a value holds a control character (or, on Windows, a \")",
        error.InvalidVariable => "--env: a variable name cannot be empty or hold =",
        error.UnsupportedSchedule => not_expressible,
        error.UnsupportedOs => "services are supported on Linux, macOS, and Windows",
    };
}

const not_expressible = "not a schedule every system can keep: every <n>m needs an n that " ++
    "divides 60, and every <n>h one that divides 24";

fn targetOs(os: ?Os) sys.dirs.Os {
    return switch (os orelse return sys.dirs.native) {
        .linux => .linux,
        .macos => .macos,
        .windows => .windows,
    };
}

/// The environment, with another OS's directories named from a stand-in home.
fn environOf(ctx: *cli.Context, os: sys.dirs.Os) !*const std.process.Environ.Map {
    if (os == sys.dirs.native) return ctx.environ;
    const other = try ctx.arena.create(std.process.Environ.Map);
    other.* = try ctx.environ.clone(ctx.arena);
    if (os == .windows) {
        try other.put("USERPROFILE", "C:\\Users\\you");
        try other.put("LOCALAPPDATA", "C:\\Users\\you\\AppData\\Local");
    } else if (sys.dirs.native == .windows) try other.put("HOME", "/home/you");
    return other;
}

fn runShow(ctx: *cli.Context, flags: InstallFlags) !void {
    const os = targetOs(flags.os);
    const environ = try environOf(ctx, os);
    return print(ctx, try describe(ctx, flags, os, environ), os, environ);
}

/// Prints the files installing `s` would write.
fn print(
    ctx: *cli.Context,
    s: service.Service,
    os: sys.dirs.Os,
    environ: *const std.process.Environ.Map,
) !void {
    var target: service.Target = .{ .os = os };
    if (os == .windows) {
        target.now = service.localNow(ctx.arena, ctx.io, ctx.environ);
        target.user = "%USERDOMAIN%\\%USERNAME%";
        const definition = service.definitionPath(ctx.arena, environ, os, s.name) catch
            "service.xml";
        target.script = try service.scriptPath(ctx.arena, definition);
        target.launcher = try service.launcherPath(ctx.arena, definition);
    }
    try service.write(s, target, ctx.out);
    if (os == .linux and s.schedule != null) {
        const definition = service.definitionPath(ctx.arena, environ, os, s.name) catch
            "schedule.service";
        try ctx.out.print("\n{s}:\n", .{try service.timerPath(ctx.arena, definition)});
        try service.writeTimer(s, ctx.out);
    }
    if (os == .windows) {
        try ctx.out.print("\n{s}:\n", .{target.script});
        try service.writeScript(s, ctx.out);
        try ctx.out.print("\n{s}:\n", .{target.launcher});
        try service.writeLauncher(s, ctx.out);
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

fn runSchedule(ctx: *cli.Context, flags: ScheduleFlags) !void {
    if (flags.os != null and !ctx.dry_run) return ctx.usageError("--os is for --dry-run", .{});
    if (ctx.passthrough.len == 0) return ctx.usageError("give the command after --", .{});
    const when = try std.mem.join(ctx.arena, " ", ctx.args);
    const schedule = service.Schedule.parse(when) catch |err| switch (err) {
        error.InvalidSchedule => return ctx.usageError(
            "\"{s}\" is not a schedule: every 15m, every 6h, 03:00, or mon-fri 09:30",
            .{when},
        ),
        error.UnsupportedSchedule => return ctx.usageError("{s}", .{not_expressible}),
    };
    const os = targetOs(flags.os);
    const environ = try environOf(ctx, os);
    var s = try common(ctx, flags, os, environ);
    s.schedule = schedule;
    s.args = ctx.passthrough[1..];
    const name = ctx.passthrough[0];
    // For another OS as it is given: the program is on that computer.
    s.program = if (os != sys.dirs.native or name.len == 0) name else program: {
        const found = try sys.process.which(ctx.arena, ctx.io, ctx.environ, os, name) orelse
            return ctx.fail("{s}: no such program", .{name});
        if (sys.dirs.isAbsolute(os, found)) break :program found;
        break :program try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, found, ctx.arena);
    };
    if (flags.description == null) {
        s.description = try std.mem.join(ctx.arena, " ", ctx.passthrough);
    }
    service.validate(s, os) catch |err| return ctx.usageError("{s}", .{invalid(err)});
    if (ctx.dry_run) return print(ctx, s, os, environ);
    var m = manager(ctx);
    defer m.deinit();
    m.install(s) catch |err| return failed(ctx, &m, "install", err);
    try ctx.out.print("{s} runs {f}; its output goes to {s}\n", .{
        s.name, schedule, s.log_path.?,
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
    const runs = m.runs(flags.name) catch |err| return failed(ctx, &m, "query", err);
    try ctx.out.print("{s}: {s}\n", .{ flags.name, switch (runs.status) {
        .not_installed => "not installed",
        .running => "running",
        .stopped => if (runs.scheduled) "scheduled" else "stopped",
        .failed => if (runs.scheduled) "scheduled; its last run failed" else "failed",
    } });
    if (runs.scheduled) {
        const zone = sys.timezone.local(ctx.arena, ctx.io, ctx.environ.get("TZ"));
        if (runs.next) |at| try writeTime(ctx.out, "next run", at, &zone);
        if (runs.last) |at| try writeTime(ctx.out, "last run", at, &zone);
        if (runs.exit) |code| try ctx.out.print("  last exit status: {d}\n", .{code});
        return;
    }
    if (runs.status != .running) return ctx.exit(3);
}

/// `  next run: 2026-12-27 03:00:00 CET`.
fn writeTime(w: *std.Io.Writer, what: []const u8, at: i64, zone: *const sys.timezone.Zone) !void {
    const offset = zone.at(at);
    const local: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(at + offset.seconds, 0)) };
    const year = local.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = local.getDaySeconds();
    try w.print("  {s}: {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {s}\n", .{
        what,                       year.year,             month.month.numeric(),
        month.day_index + 1,        day.getHoursIntoDay(), day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(), offset.name.slice(),
    });
}

fn failed(ctx: *cli.Context, m: *const service.Manager, what: []const u8, err: anyerror) anyerror {
    if (err == error.OutOfMemory) return err;
    if (err == error.CommandFailed)
        return ctx.fail("cannot {s} the service: {s}", .{ what, m.diagnostic });
    return ctx.fail("cannot {s} the service: {t}", .{ what, err });
}
