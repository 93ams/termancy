//! A per-user background service for a program: written, registered, started, stopped,
//! queried, and removed with the operating system's own service manager, without
//! administrator rights.
//!
//! - Linux: a systemd user unit, `~/.config/systemd/user/<name>.service`, managed with
//!   `systemctl --user`. It starts at login (`WantedBy=default.target`).
//! - macOS: a launchd LaunchAgent, `~/Library/LaunchAgents/<name>.plist`, managed with
//!   `launchctl` in the `gui/<uid>` domain. It starts at login (`RunAtLoad`).
//! - Windows: a Scheduled Task with a logon trigger for the current user, run with the
//!   user's own (limited) token, managed with `schtasks`. A Windows Service would need
//!   administrator rights to install, run in session 0 as another account, and the
//!   program to answer the service control manager; a logon task needs none of that. Task
//!   Scheduler has no environment or output redirection, so the task runs a `.cmd`
//!   script, kept in the state directory, which sets the variables, appends the output to
//!   the log, and restarts the program as the restart policy says.
//!
//! `write` and `commands` are pure: every OS's files and commands are produced, and
//! tested, on any host. `Manager` writes the files and runs the commands.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const dirs = @import("dirs.zig");
const daemon = @import("daemon.zig");
const files = @import("files.zig");
const process = @import("process.zig");

/// The operating system whose service manager to use.
pub const Os = dirs.Os;

/// When the service manager starts the program again after it exits.
pub const Restart = enum {
    never,
    /// After a non-zero exit status or a signal.
    on_failure,
    always,
};

/// One environment variable of the service.
pub const EnvVar = daemon.SystemdUnit.EnvVar;

/// What to run in the background, and how.
pub const Service = struct {
    /// The unit name, launchd label, and task name: letters, digits, and `._-`, such as
    /// `termancy` or `com.example.app`.
    name: []const u8,
    /// One line, shown by `systemctl status` and Task Scheduler.
    description: []const u8,
    /// The program, as an absolute path.
    program: []const u8,
    args: []const []const u8 = &.{},
    environment: []const EnvVar = &.{},
    /// Standard output and error are appended here (an absolute path); null discards
    /// them on macOS and Windows and leaves them to the journal on Linux. See `logPath`.
    log_path: ?[]const u8 = null,
    working_directory: ?[]const u8 = null,
    restart: Restart = .on_failure,
    /// Seconds between an exit and the restart.
    restart_delay: u32 = 5,
};

/// Why `validate` refused a service.
pub const ValidateError = error{
    /// The name is empty, longer than 128 bytes, or holds a character outside `._-`,
    /// letters, and digits.
    InvalidName,
    /// The program or the log is not an absolute path.
    NotAbsolute,
    /// A value holds a character the target's files cannot carry: a control character
    /// (newline included) anywhere, or on Windows a `"` in the program or an argument or
    /// a variable.
    UnsupportedCharacter,
    /// A variable name is empty or holds `=`.
    InvalidVariable,
    /// The OS has no service manager here (only Linux, macOS, and Windows do).
    UnsupportedOs,
};

/// Checks that `service` can be written for `os` without changing its meaning.
pub fn validate(service: Service, os: Os) ValidateError!void {
    _ = try managerOf(os);
    if (!isName(service.name)) return error.InvalidName;
    if (!dirs.isAbsolute(os, service.program)) return error.NotAbsolute;
    if (service.log_path) |log| if (!dirs.isAbsolute(os, log)) return error.NotAbsolute;
    const windows = os == .windows;
    try checkText(service.description, false);
    try checkText(service.program, windows);
    for (service.args) |arg| try checkText(arg, windows);
    if (service.log_path) |log| try checkText(log, windows);
    if (service.working_directory) |dir| try checkText(dir, windows);
    for (service.environment) |variable| {
        if (variable.name.len == 0 or std.mem.indexOfScalar(u8, variable.name, '=') != null)
            return error.InvalidVariable;
        try checkText(variable.name, windows);
        try checkText(variable.value, windows);
    }
}

/// Whether `name` is a valid `Service.name`: 1 to 128 letters, digits, and `._-`.
pub fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-", c) == null)
            return false;
    }
    return true;
}

fn checkText(text: []const u8, no_quote: bool) ValidateError!void {
    for (text) |c| {
        if (c < 0x20 or c == 0x7f or (no_quote and c == '"')) return error.UnsupportedCharacter;
    }
}

const Kind = enum { systemd, launchd, schtasks };

fn managerOf(os: Os) error{UnsupportedOs}!Kind {
    return switch (os) {
        .linux => .systemd,
        .macos => .launchd,
        .windows => .schtasks,
        else => error.UnsupportedOs,
    };
}

/// The default log file: `service.log` in the state directory of `name` (as
/// `dirs.path(.state, name)`). Caller owns it.
pub fn logPath(gpa: Allocator, environ: *const Environ.Map, os: Os, name: []const u8) ![]u8 {
    if (!isName(name)) return error.InvalidName;
    const state = try dirs.path(gpa, environ, os, .state, name);
    defer gpa.free(state);
    return dirs.join(gpa, os, &.{ state, "service.log" });
}

/// Where the definition of service `name` goes: the unit file, the plist, or (Windows)
/// the task's XML, kept in the state directory beside its `.cmd` script. Caller owns it.
pub fn definitionPath(
    gpa: Allocator,
    environ: *const Environ.Map,
    os: Os,
    name: []const u8,
) (dirs.Error || error{ UnsupportedOs, InvalidName })![]u8 {
    if (!isName(name)) return error.InvalidName;
    switch (try managerOf(os)) {
        .systemd => {
            const config = try dirs.path(gpa, environ, os, .config, "systemd");
            defer gpa.free(config);
            const file = try std.fmt.allocPrint(gpa, "{s}.service", .{name});
            defer gpa.free(file);
            return dirs.join(gpa, os, &.{ config, "user", file });
        },
        .launchd => {
            const file = try std.fmt.allocPrint(gpa, "{s}.plist", .{name});
            defer gpa.free(file);
            const home = try dirs.homeDir(environ, os);
            return dirs.join(gpa, os, &.{ home, "Library/LaunchAgents", file });
        },
        .schtasks => {
            const state = try dirs.path(gpa, environ, os, .state, name);
            defer gpa.free(state);
            return dirs.join(gpa, os, &.{ state, "service.xml" });
        },
    }
}

/// The `.cmd` script a Windows task runs, beside `definition` (its XML). Caller owns it.
pub fn scriptPath(gpa: Allocator, definition: []const u8) Allocator.Error![]u8 {
    const stem = definition[0 .. definition.len - ".xml".len];
    return std.fmt.allocPrint(gpa, "{s}.cmd", .{stem});
}

/// What the definition file says beyond `Service`, per OS.
pub const Target = struct {
    os: Os,
    /// Windows: the account whose logon starts the task, `DOMAIN\name`.
    user: []const u8 = "",
    /// Windows: the `.cmd` script the task runs (`scriptPath`).
    script: []const u8 = "",
};

/// Writes the definition of `service` for `target.os`: a systemd unit, a launchd plist, or
/// a Task Scheduler XML (UTF-8 here; `Manager` stores it as the UTF-16 schtasks reads).
/// Call `validate` first.
pub fn write(service: Service, target: Target, w: *Io.Writer) (Io.Writer.Error ||
    error{UnsupportedOs})!void {
    switch (try managerOf(target.os)) {
        .systemd => return writeSystemd(service, w),
        .launchd => return writePlist(service, w),
        .schtasks => return writeTask(service, target, w),
    }
}

fn writeSystemd(service: Service, w: *Io.Writer) Io.Writer.Error!void {
    var exec: [64][]const u8 = undefined;
    const n = @min(service.args.len, exec.len - 1);
    exec[0] = service.program;
    @memcpy(exec[1..][0..n], service.args[0..n]);
    // shortcut: at most 63 arguments in a unit, raise the array when a service needs more.
    const unit: daemon.SystemdUnit = .{
        .description = service.description,
        .exec_start = exec[0 .. n + 1],
        .restart = switch (service.restart) {
            .never => .no,
            .on_failure => .on_failure,
            .always => .always,
        },
        .restart_sec = service.restart_delay,
        .log_path = service.log_path,
        .environment = service.environment,
        .working_directory = service.working_directory,
        .wanted_by = "default.target",
    };
    try unit.write(w);
}

fn writePlist(service: Service, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    ++ " \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
        \\<plist version="1.0">
        \\<dict>
        \\
    );
    try plistString(w, "Label", service.name);
    try w.writeAll("  <key>ProgramArguments</key>\n  <array>\n");
    try w.writeAll("    <string>");
    try writeXml(w, service.program);
    try w.writeAll("</string>\n");
    for (service.args) |arg| {
        try w.writeAll("    <string>");
        try writeXml(w, arg);
        try w.writeAll("</string>\n");
    }
    try w.writeAll("  </array>\n");
    if (service.environment.len > 0) {
        try w.writeAll("  <key>EnvironmentVariables</key>\n  <dict>\n");
        for (service.environment) |variable| {
            try w.writeAll("    <key>");
            try writeXml(w, variable.name);
            try w.writeAll("</key>\n    <string>");
            try writeXml(w, variable.value);
            try w.writeAll("</string>\n");
        }
        try w.writeAll("  </dict>\n");
    }
    if (service.working_directory) |dir| try plistString(w, "WorkingDirectory", dir);
    if (service.log_path) |log| {
        try plistString(w, "StandardOutPath", log);
        try plistString(w, "StandardErrorPath", log);
    }
    try w.writeAll("  <key>RunAtLoad</key>\n  <true/>\n  <key>KeepAlive</key>\n");
    try w.writeAll(switch (service.restart) {
        .never => "  <false/>\n",
        .always => "  <true/>\n",
        .on_failure => "  <dict>\n    <key>SuccessfulExit</key>\n    <false/>\n  </dict>\n",
    });
    try w.print("  <key>ThrottleInterval</key>\n  <integer>{d}</integer>\n", .{
        service.restart_delay,
    });
    try w.writeAll("  <key>ProcessType</key>\n  <string>Background</string>\n</dict>\n</plist>\n");
}

fn plistString(w: *Io.Writer, key: []const u8, value: []const u8) Io.Writer.Error!void {
    try w.print("  <key>{s}</key>\n  <string>", .{key});
    try writeXml(w, value);
    try w.writeAll("</string>\n");
}

fn writeTask(service: Service, target: Target, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-16"?>
        \\<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
        \\  <RegistrationInfo>
        \\    <Description>
    );
    try writeXml(w, service.description);
    try w.writeAll(
        \\</Description>
        \\  </RegistrationInfo>
        \\  <Triggers>
        \\    <LogonTrigger>
        \\      <Enabled>true</Enabled>
        \\      <UserId>
    );
    try writeXml(w, target.user);
    try w.writeAll(
        \\</UserId>
        \\    </LogonTrigger>
        \\  </Triggers>
        \\  <Principals>
        \\    <Principal id="Author">
        \\      <UserId>
    );
    try writeXml(w, target.user);
    try w.writeAll(
        \\</UserId>
        \\      <LogonType>InteractiveToken</LogonType>
        \\      <RunLevel>LeastPrivilege</RunLevel>
        \\    </Principal>
        \\  </Principals>
        \\  <Settings>
        \\    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
        \\    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
        \\    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
        \\    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
        \\    <Enabled>true</Enabled>
        \\  </Settings>
        \\  <Actions Context="Author">
        \\    <Exec>
        \\      <Command>cmd.exe</Command>
        \\      <Arguments>/d /c "
    );
    try writeXml(w, target.script);
    try w.writeAll(
        \\"</Arguments>
        \\    </Exec>
        \\  </Actions>
        \\</Task>
        \\
    );
}

/// Writes the `.cmd` script a Windows task runs: the variables, the program with its
/// output appended to the log, and the restart loop. Every word is quoted, so `&|<>^()`
/// stay literal; `%` is doubled, as batch files expand it even inside quotes. Call
/// `validate` (which refuses `"`) first.
pub fn writeScript(service: Service, w: *Io.Writer) Io.Writer.Error!void {
    // shortcut: the task runs cmd.exe with the user's token, so a console window shows at
    // logon; hide it with a GUI-subsystem launcher if users mind.
    try w.writeAll("@echo off\r\n");
    for (service.environment) |variable| {
        try w.writeAll("set \"");
        try writeBatch(w, variable.name);
        try w.writeByte('=');
        try writeBatch(w, variable.value);
        try w.writeAll("\"\r\n");
    }
    if (service.working_directory) |dir| {
        try w.writeAll("cd /d ");
        try writeBatchWord(w, dir);
        try w.writeAll("\r\n");
    }
    try w.writeAll(":run\r\n");
    try writeBatchWord(w, service.program);
    for (service.args) |arg| {
        try w.writeByte(' ');
        try writeBatchWord(w, arg);
    }
    if (service.log_path) |log| {
        try w.writeAll(" >> ");
        try writeBatchWord(w, log);
        try w.writeAll(" 2>&1");
    } else try w.writeAll(" > NUL 2>&1");
    try w.writeAll("\r\n");
    // `timeout` refuses to run without a console input; `ping` waits anywhere.
    const wait = "ping -n {d} 127.0.0.1 > NUL & goto run\r\n";
    switch (service.restart) {
        .never => {},
        .on_failure => try w.print("if errorlevel 1 (" ++ wait[0 .. wait.len - 2] ++ ")\r\n", .{
            service.restart_delay + 1,
        }),
        .always => try w.print(wait, .{service.restart_delay + 1}),
    }
}

/// One quoted word, as `CommandLineToArgvW` splits it: backslashes before the closing
/// quote doubled.
fn writeBatchWord(w: *Io.Writer, word: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    try writeBatch(w, word);
    var trailing: usize = 0;
    while (trailing < word.len and word[word.len - 1 - trailing] == '\\') trailing += 1;
    try w.splatByteAll('\\', trailing);
    try w.writeByte('"');
}

fn writeBatch(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| if (c == '%') try w.writeAll("%%") else try w.writeByte(c);
}

/// Writes `text` with `&<>"'` as entities.
fn writeXml(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&apos;"),
        else => try w.writeByte(c),
    };
}

/// What `Manager` does.
pub const Op = enum { install, uninstall, start, stop, status };

/// What `commands` needs to name the service.
pub const Names = struct {
    /// `Service.name`.
    name: []const u8,
    /// `definitionPath`.
    definition: []const u8,
    /// macOS: the user's ID, for the `gui/<uid>` domain.
    uid: u32 = 0,
};

/// The commands that carry out `op`, in order. For `install` they run after the files
/// are written; for `uninstall`, before they are removed. A command whose failure is
/// expected (stopping what is not running) has `may_fail`. Allocated in `arena`.
pub fn commands(arena: Allocator, os: Os, op: Op, names: Names) ![]const Command {
    var list: std.ArrayList(Command) = .empty;
    const n = names.name;
    switch (try managerOf(os)) {
        .systemd => {
            const unit = try std.fmt.allocPrint(arena, "{s}.service", .{n});
            const ctl = "systemctl";
            switch (op) {
                .install => {
                    try list.append(arena, .of(&.{ ctl, "--user", "daemon-reload" }));
                    for ([_][]const u8{ "enable", "restart" }) |verb| {
                        const argv = try dupe(arena, &.{ ctl, "--user", verb, unit });
                        try list.append(arena, .of(argv));
                    }
                },
                .uninstall => {
                    try list.append(arena, .mayFail(try dupe(arena, &.{
                        ctl, "--user", "disable", "--now", unit,
                    })));
                },
                .start, .stop => try list.append(arena, .of(try dupe(arena, &.{
                    ctl, "--user", @tagName(op), unit,
                }))),
                .status => try list.append(arena, .mayFail(try dupe(arena, &.{
                    ctl, "--user", "is-active", unit,
                }))),
            }
        },
        .launchd => {
            const domain = try std.fmt.allocPrint(arena, "gui/{d}", .{names.uid});
            const label = try std.fmt.allocPrint(arena, "gui/{d}/{s}", .{ names.uid, n });
            const ctl = "launchctl";
            const bootout: Command = .mayFail(try dupe(arena, &.{ ctl, "bootout", label }));
            const bootstrap = try dupe(arena, &.{ ctl, "bootstrap", domain, names.definition });
            switch (op) {
                .install => {
                    try list.append(arena, bootout);
                    try list.append(arena, .of(bootstrap));
                },
                .uninstall, .stop => try list.append(arena, bootout),
                // Stopped means booted out (KeepAlive would restart a killed program).
                .start => {
                    try list.append(arena, .mayFail(bootstrap));
                    try list.append(arena, .of(try dupe(arena, &.{ ctl, "kickstart", label })));
                },
                .status => try list.append(arena, .mayFail(try dupe(arena, &.{
                    ctl, "print", label,
                }))),
            }
        },
        .schtasks => {
            const st = "schtasks";
            switch (op) {
                .install => {
                    try list.append(arena, .of(try dupe(arena, &.{
                        st, "/Create", "/TN", n, "/XML", names.definition, "/F",
                    })));
                    try list.append(arena, .of(try dupe(arena, &.{ st, "/Run", "/TN", n })));
                },
                .uninstall => {
                    try list.append(arena, .mayFail(try dupe(arena, &.{ st, "/End", "/TN", n })));
                    try list.append(arena, .mayFail(try dupe(arena, &.{
                        st, "/Delete", "/TN", n, "/F",
                    })));
                },
                .start => try list.append(arena, .of(try dupe(arena, &.{ st, "/Run", "/TN", n }))),
                .stop => try list.append(arena, .of(try dupe(arena, &.{ st, "/End", "/TN", n }))),
                .status => try list.append(arena, .mayFail(try dupe(arena, &.{
                    st, "/Query", "/TN", n, "/FO", "CSV", "/NH",
                }))),
            }
        },
    }
    return list.items;
}

fn dupe(arena: Allocator, argv: []const []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, argv);
}

/// One command `commands` gives.
pub const Command = struct {
    argv: []const []const u8,
    may_fail: bool = false,

    fn of(argv: []const []const u8) Command {
        return .{ .argv = argv };
    }

    fn mayFail(argv: []const []const u8) Command {
        return .{ .argv = argv, .may_fail = true };
    }
};

/// What `Manager.status` found.
pub const Status = enum {
    /// No definition file.
    not_installed,
    /// Installed and running.
    running,
    /// Installed, not running.
    stopped,
    /// Installed; the manager gave up on it (systemd's `failed`).
    failed,
};

/// What `status`'s command printed, for `os`: whether the service runs.
pub fn parseStatus(os: Os, output: process.Output) Status {
    const out = std.mem.trim(u8, output.stdout, " \t\r\n");
    return switch (managerOf(os) catch return .stopped) {
        .systemd => if (std.mem.eql(u8, out, "active") or std.mem.eql(u8, out, "reloading") or
            std.mem.eql(u8, out, "activating"))
            .running
        else if (std.mem.eql(u8, out, "failed")) .failed else .stopped,
        // `launchctl print` fails for a service that is not loaded (stopped).
        .launchd => if (output.success() and std.mem.indexOf(u8, out, "state = running") != null)
            .running
        else
            .stopped,
        // "name","next run time","Running"
        .schtasks => if (output.success() and std.mem.indexOf(u8, out, "\"Running\"") != null)
            .running
        else
            .stopped,
    };
}

/// Writes, registers, and controls services of the running user on the running OS.
pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    environ: *const Environ.Map,
    /// The standard error of the last command that failed; owned by the manager.
    diagnostic: []u8 = &.{},

    pub const Error = ValidateError || dirs.Error || files.AtomicWriteError ||
        process.CaptureError || Io.Writer.Error || Io.Dir.DeleteFileError ||
        Io.Dir.CreateDirPathError || error{
        /// A service manager command failed; see `diagnostic`.
        CommandFailed,
        /// Windows: `USERNAME` is not set.
        UserUnknown,
        InvalidUtf8,
    };

    const os = dirs.native;

    pub fn deinit(m: *Manager) void {
        m.gpa.free(m.diagnostic);
        m.* = undefined;
    }

    /// Writes the definition of `service` (replacing an older one), registers it to start
    /// at login, and (re)starts it now.
    pub fn install(m: *Manager, service: Service) Error!void {
        try validate(service, os);
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const definition = try definitionPath(arena, m.environ, os, service.name);
        if (service.log_path) |log| if (std.fs.path.dirname(log)) |dir|
            try Io.Dir.cwd().createDirPath(m.io, dir);
        var target: Target = .{ .os = os };
        var text: Io.Writer.Allocating = .init(arena);
        if (os == .windows) {
            target.user = try windowsUser(arena, m.environ);
            target.script = try scriptPath(arena, definition);
            try writeScript(service, &text.writer);
            try files.writeAtomic(m.io, .cwd(), target.script, text.written(), .{
                .make_path = true,
            });
            text.clearRetainingCapacity();
        }
        try write(service, target, &text.writer);
        const bytes = if (os == .windows) try utf16File(arena, text.written()) else text.written();
        try files.writeAtomic(m.io, .cwd(), definition, bytes, .{ .make_path = true });
        try m.runAll(arena, .install, service.name, definition);
    }

    /// Stops the service, unregisters it, and deletes its definition. A service that is
    /// not installed is no error.
    pub fn uninstall(m: *Manager, name: []const u8) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const definition = try definitionPath(arena, m.environ, os, name);
        try m.runAll(arena, .uninstall, name, definition);
        try deleteIfThere(m.io, definition);
        if (os == .windows) try deleteIfThere(m.io, try scriptPath(arena, definition));
        if (os == .linux) _ = try m.run(arena, .of(&.{ "systemctl", "--user", "daemon-reload" }));
    }

    pub fn start(m: *Manager, name: []const u8) Error!void {
        return m.control(.start, name);
    }

    pub fn stop(m: *Manager, name: []const u8) Error!void {
        return m.control(.stop, name);
    }

    /// Whether `name` is installed, and running.
    pub fn status(m: *Manager, name: []const u8) Error!Status {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const definition = try definitionPath(arena, m.environ, os, name);
        Io.Dir.cwd().access(m.io, definition, .{}) catch return .not_installed;
        const list = try commands(arena, os, .status, .{
            .name = name,
            .definition = definition,
            .uid = uid(),
        });
        return parseStatus(os, try m.run(arena, list[0]));
    }

    fn control(m: *Manager, op: Op, name: []const u8) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const definition = try definitionPath(arena, m.environ, os, name);
        try m.runAll(arena, op, name, definition);
    }

    fn runAll(
        m: *Manager,
        arena: Allocator,
        op: Op,
        name: []const u8,
        definition: []const u8,
    ) Error!void {
        const list = try commands(arena, os, op, .{
            .name = name,
            .definition = definition,
            .uid = uid(),
        });
        for (list) |command| _ = try m.run(arena, command);
    }

    fn run(m: *Manager, arena: Allocator, command: Command) Error!process.Output {
        const output = try process.capture(arena, m.io, command.argv, .{
            .timeout = .fromSeconds(30),
        });
        if (output.success() or command.may_fail) return output;
        m.gpa.free(m.diagnostic);
        m.diagnostic = try m.gpa.dupe(u8, std.mem.trim(u8, output.stderr, " \t\r\n"));
        return error.CommandFailed;
    }
};

fn uid() u32 {
    return if (comptime builtin.os.tag.isDarwin()) std.c.getuid() else 0;
}

fn deleteIfThere(io: Io, path: []const u8) Io.Dir.DeleteFileError!void {
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

/// `DOMAIN\name` from `USERDOMAIN` and `USERNAME`.
fn windowsUser(arena: Allocator, environ: *const Environ.Map) ![]const u8 {
    const name = environ.get("USERNAME") orelse return error.UserUnknown;
    const domain = environ.get("USERDOMAIN") orelse return name;
    return std.fmt.allocPrint(arena, "{s}\\{s}", .{ domain, name });
}

/// `text` as UTF-16LE with a byte-order mark, as `schtasks /XML` reads it.
fn utf16File(arena: Allocator, text: []const u8) ![]const u8 {
    const wide = std.unicode.utf8ToUtf16LeAlloc(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidUtf8,
    };
    const out = try arena.alloc(u8, 2 + wide.len * 2);
    out[0] = 0xff;
    out[1] = 0xfe;
    @memcpy(out[2..], std.mem.sliceAsBytes(wide));
    return out;
}

const testing = std.testing;

const example: Service = .{
    .name = "termancy",
    .description = "termancy <serve> & \"more\"",
    .program = "/usr/local/bin/termancy",
    .args = &.{ "serve", "--", "a b", "50%" },
    .environment = &.{.{ .name = "PORT", .value = "2222" }},
    .log_path = "/home/ann/.local/state/termancy/service.log",
    .restart = .on_failure,
};

fn expectWritten(service: Service, target: Target, want: []const u8) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(service, target, &out.writer);
    try testing.expectEqualStrings(want, out.written());
}

test "systemd user unit" {
    try expectWritten(example, .{ .os = .linux },
        \\[Unit]
        \\Description=termancy <serve> & "more"
        \\
        \\[Service]
        \\ExecStart=/usr/local/bin/termancy serve -- "a b" "50%%"
        \\Restart=on-failure
        \\RestartSec=5
        \\StandardOutput=append:/home/ann/.local/state/termancy/service.log
        \\StandardError=append:/home/ann/.local/state/termancy/service.log
        \\Environment="PORT=2222"
        \\
        \\[Install]
        \\WantedBy=default.target
        \\
    );
}

test "launchd plist" {
    var service = example;
    service.program = "/opt/termancy";
    service.restart = .always;
    service.working_directory = "/tmp";
    try expectWritten(service, .{ .os = .macos },
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    ++ " \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
        \\<plist version="1.0">
        \\<dict>
        \\  <key>Label</key>
        \\  <string>termancy</string>
        \\  <key>ProgramArguments</key>
        \\  <array>
        \\    <string>/opt/termancy</string>
        \\    <string>serve</string>
        \\    <string>--</string>
        \\    <string>a b</string>
        \\    <string>50%</string>
        \\  </array>
        \\  <key>EnvironmentVariables</key>
        \\  <dict>
        \\    <key>PORT</key>
        \\    <string>2222</string>
        \\  </dict>
        \\  <key>WorkingDirectory</key>
        \\  <string>/tmp</string>
        \\  <key>StandardOutPath</key>
        \\  <string>/home/ann/.local/state/termancy/service.log</string>
        \\  <key>StandardErrorPath</key>
        \\  <string>/home/ann/.local/state/termancy/service.log</string>
        \\  <key>RunAtLoad</key>
        \\  <true/>
        \\  <key>KeepAlive</key>
        \\  <true/>
        \\  <key>ThrottleInterval</key>
        \\  <integer>5</integer>
        \\  <key>ProcessType</key>
        \\  <string>Background</string>
        \\</dict>
        \\</plist>
        \\
    );
}

test "Windows task and its script" {
    const service: Service = .{
        .name = "termancy",
        .description = "a & b",
        .program = "C:\\Program Files\\termancy\\termancy.exe",
        .args = &.{ "serve", "x&y", "100%", "C:\\dir\\" },
        .environment = &.{.{ .name = "MODE", .value = "a|b" }},
        .log_path = "C:\\Users\\ann\\AppData\\Local\\termancy\\state\\service.log",
        .restart = .on_failure,
    };
    try validate(service, .windows);
    try expectWritten(service, .{
        .os = .windows,
        .user = "HOST\\ann",
        .script = "C:\\Users\\ann\\AppData\\Local\\termancy\\state\\service.cmd",
    },
        \\<?xml version="1.0" encoding="UTF-16"?>
        \\<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
        \\  <RegistrationInfo>
        \\    <Description>a &amp; b</Description>
        \\  </RegistrationInfo>
        \\  <Triggers>
        \\    <LogonTrigger>
        \\      <Enabled>true</Enabled>
        \\      <UserId>HOST\ann</UserId>
        \\    </LogonTrigger>
        \\  </Triggers>
        \\  <Principals>
        \\    <Principal id="Author">
        \\      <UserId>HOST\ann</UserId>
        \\      <LogonType>InteractiveToken</LogonType>
        \\      <RunLevel>LeastPrivilege</RunLevel>
        \\    </Principal>
        \\  </Principals>
        \\  <Settings>
        \\    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
        \\    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
        \\    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
        \\    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
        \\    <Enabled>true</Enabled>
        \\  </Settings>
        \\  <Actions Context="Author">
        \\    <Exec>
        \\      <Command>cmd.exe</Command>
        \\      <Arguments>/d /c "C:\Users\ann\AppData\Local\termancy\state\service.cmd"</Arguments>
        \\    </Exec>
        \\  </Actions>
        \\</Task>
        \\
    );
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeScript(service, &out.writer);
    try testing.expectEqualStrings("@echo off\r\n" ++
        "set \"MODE=a|b\"\r\n" ++
        ":run\r\n" ++
        "\"C:\\Program Files\\termancy\\termancy.exe\" \"serve\" \"x&y\" \"100%%\" " ++
        "\"C:\\dir\\\\\" >> \"C:\\Users\\ann\\AppData\\Local\\termancy\\state\\service.log\"" ++
        " 2>&1\r\n" ++
        "if errorlevel 1 (ping -n 6 127.0.0.1 > NUL & goto run)\r\n", out.written());
}

test validate {
    try validate(example, .linux);
    try validate(example, .macos);
    try testing.expectError(error.UnsupportedOs, validate(example, .freebsd));
    var bad = example;
    bad.name = "a/b";
    try testing.expectError(error.InvalidName, validate(bad, .linux));
    bad = example;
    bad.program = "termancy";
    try testing.expectError(error.NotAbsolute, validate(bad, .linux));
    bad = example;
    bad.args = &.{"line\nbreak"};
    try testing.expectError(error.UnsupportedCharacter, validate(bad, .linux));
    bad = example;
    bad.args = &.{"say \"hi\""};
    try validate(bad, .linux);
    bad.program = "C:\\x.exe";
    bad.log_path = null;
    try testing.expectError(error.UnsupportedCharacter, validate(bad, .windows));
    bad = example;
    bad.environment = &.{.{ .name = "A=B", .value = "" }};
    try testing.expectError(error.InvalidVariable, validate(bad, .linux));
}

test "definition paths" {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/ann");
    try env.put("USERPROFILE", "C:\\Users\\ann");
    const cases = [_]struct { os: Os, want: []const u8 }{
        .{ .os = .linux, .want = "/home/ann/.config/systemd/user/app.service" },
        .{ .os = .macos, .want = "/home/ann/Library/LaunchAgents/app.plist" },
        .{ .os = .windows, .want = "C:\\Users\\ann\\AppData\\Local\\app\\state\\service.xml" },
    };
    for (cases) |case| {
        const got = try definitionPath(testing.allocator, &env, case.os, "app");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
    const script = try scriptPath(testing.allocator, "C:\\s\\service.xml");
    defer testing.allocator.free(script);
    try testing.expectEqualStrings("C:\\s\\service.cmd", script);
    const log = try logPath(testing.allocator, &env, .linux, "app");
    defer testing.allocator.free(log);
    try testing.expectEqualStrings("/home/ann/.local/state/app/service.log", log);
}

fn expectCommands(os: Os, op: Op, want: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const list = try commands(arena_state.allocator(), os, op, .{
        .name = "app",
        .definition = "/d/app.def",
        .uid = 501,
    });
    try testing.expectEqual(want.len, list.len);
    for (list, want) |command, line| {
        const joined = try std.mem.join(arena_state.allocator(), " ", command.argv);
        const shown = if (command.may_fail)
            try std.fmt.allocPrint(arena_state.allocator(), "{s} || true", .{joined})
        else
            joined;
        try testing.expectEqualStrings(line, shown);
    }
}

test commands {
    try expectCommands(.linux, .install, &.{
        "systemctl --user daemon-reload",
        "systemctl --user enable app.service",
        "systemctl --user restart app.service",
    });
    try expectCommands(.linux, .uninstall, &.{
        "systemctl --user disable --now app.service || true",
    });
    try expectCommands(.linux, .status, &.{"systemctl --user is-active app.service || true"});
    try expectCommands(.macos, .install, &.{
        "launchctl bootout gui/501/app || true",
        "launchctl bootstrap gui/501 /d/app.def",
    });
    try expectCommands(.macos, .start, &.{
        "launchctl bootstrap gui/501 /d/app.def || true",
        "launchctl kickstart gui/501/app",
    });
    try expectCommands(.macos, .stop, &.{"launchctl bootout gui/501/app || true"});
    try expectCommands(.windows, .install, &.{
        "schtasks /Create /TN app /XML /d/app.def /F",
        "schtasks /Run /TN app",
    });
    try expectCommands(.windows, .uninstall, &.{
        "schtasks /End /TN app || true",
        "schtasks /Delete /TN app /F || true",
    });
    try expectCommands(.windows, .status, &.{"schtasks /Query /TN app /FO CSV /NH || true"});
}

test parseStatus {
    const ok: process.Term = .{ .exited = 0 };
    const no: process.Term = .{ .exited = 3 };
    const of = struct {
        fn f(term: process.Term, stdout: []const u8) process.Output {
            return .{ .term = term, .stdout = @constCast(stdout), .stderr = &.{} };
        }
    }.f;
    try testing.expectEqual(.running, parseStatus(.linux, of(ok, "active\n")));
    try testing.expectEqual(.stopped, parseStatus(.linux, of(no, "inactive\n")));
    try testing.expectEqual(.failed, parseStatus(.linux, of(no, "failed\n")));
    try testing.expectEqual(.running, parseStatus(.macos, of(ok, "\tstate = running\n")));
    try testing.expectEqual(.stopped, parseStatus(.macos, of(no, "")));
    const running = "\"app\",\"N/A\",\"Running\"\r\n";
    try testing.expectEqual(.running, parseStatus(.windows, of(ok, running)));
    const ready = "\"app\",\"N/A\",\"Ready\"\r\n";
    try testing.expectEqual(.stopped, parseStatus(.windows, of(ok, ready)));
}
