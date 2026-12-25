//! Ctrl-C for `App.cancel_on_interrupt`: a handler that records the interrupt in one
//! atomic, which the runner polls while the command runs as a task, cancelling the task
//! when it is set. Recording is all a signal handler may safely do; the cancel request goes
//! through `std.Io`, from the runner's own task.
//!
//! A second Ctrl-C, before the command has stopped, gets the default action and ends the
//! process at once (`SA_RESETHAND`; the Windows handler declines the second event), so a
//! command stuck outside any cancellation point can still be stopped.

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const native_os = builtin.os.tag;
const is_windows = native_os == .windows;

/// Whether the target has interrupts to catch.
pub const supported = is_windows or (native_os != .wasi and native_os != .freestanding);

var pending: std.atomic.Value(bool) = .init(false);
var previous: if (supported and !is_windows) std.posix.Sigaction else void = undefined;

/// Starts recording Ctrl-C, and clears an earlier one. Does nothing where there are no
/// interrupts (`supported`).
pub fn install() void {
    pending.store(false, .release);
    if (comptime !supported) return;
    if (is_windows) {
        _ = SetConsoleCtrlHandler(&handleConsole, .TRUE);
    } else {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = handlePosix },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESETHAND,
        };
        std.posix.sigaction(.INT, &action, &previous);
    }
}

/// Restores what `install` replaced.
pub fn uninstall() void {
    if (comptime !supported) return;
    if (is_windows) {
        _ = SetConsoleCtrlHandler(&handleConsole, .FALSE);
    } else {
        std.posix.sigaction(.INT, &previous, null);
    }
}

/// Whether Ctrl-C arrived since `install`.
pub fn interrupted() bool {
    return pending.load(.acquire);
}

/// Records an interrupt as Ctrl-C would. For tests, and for a program that wants to stop
/// its own running command.
pub fn request() void {
    pending.store(true, .release);
}

/// Runs `function(context)` as a task and cancels it once `stopped` returns true, which is
/// `error.Canceled` unless the task failed otherwise. Without concurrency it is only called.
pub fn runUntil(
    io: Io,
    context: anytype,
    comptime function: fn (@TypeOf(context)) anyerror!void,
    stopped: *const fn () bool,
) anyerror!void {
    const Task = struct {
        io: Io,
        context: @TypeOf(context),
        done: std.atomic.Value(u32) = .init(0),

        fn run(task: *@This()) anyerror!void {
            defer {
                task.done.store(1, .release);
                task.io.futexWake(u32, &task.done.raw, 1);
            }
            return function(task.context);
        }
    };
    var task: Task = .{ .io = io, .context = context };
    var future = io.concurrent(Task.run, .{&task}) catch return function(context);
    const poll: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(50),
        .clock = .awake,
    } };
    while (task.done.load(.acquire) == 0) {
        if (stopped()) {
            // A task that caught `error.Canceled` and returned was still stopped.
            future.cancel(io) catch |err| if (err != error.Canceled) return err;
            return error.Canceled;
        }
        // Canceled by a task above this one: so is what it runs.
        io.futexWaitTimeout(u32, &task.done.raw, 0, poll) catch {
            future.cancel(io) catch |err| return err;
            return error.Canceled;
        };
    }
    return future.await(io);
}

/// The signals that ask a program to end, for a command that must put something right first
/// (`cli.mcp`, `--watch`: the processes they started): SIGTERM, SIGHUP, and Ctrl-C. Each is
/// recorded once; a second of the same kind has its former effect and ends the process.
/// Separate from `install`, which it may be used inside of. Nothing is caught on Windows,
/// which has no such signals. Internal.
pub const Termination = struct {
    previous: if (catches) [signals.len]std.posix.Sigaction else void,

    pub const catches = supported and !is_windows;
    const signals = if (catches) [_]std.posix.SIG{ .TERM, .HUP, .INT } else {};
    var first: std.atomic.Value(u8) = .init(0);

    pub fn install() Termination {
        first.store(0, .release);
        if (comptime !catches) return .{ .previous = {} };
        var t: Termination = undefined;
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = record },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESETHAND,
        };
        for (signals, &t.previous) |signal, *previous_action| {
            std.posix.sigaction(signal, &action, previous_action);
            // Ignored from the start, as `nohup` does: it stays so.
            if (previous_action.handler.handler == std.posix.SIG.IGN) {
                std.posix.sigaction(signal, previous_action, null);
            }
        }
        return t;
    }

    pub fn uninstall(t: *const Termination) void {
        if (comptime !catches) return;
        for (signals, &t.previous) |signal, *action| std.posix.sigaction(signal, action, null);
    }

    pub fn received() bool {
        return first.load(.acquire) != 0;
    }

    /// The exit status for the signal received, as shells report it: 128 and its number.
    pub fn status() u8 {
        return 128 + first.load(.acquire);
    }

    fn record(signal: std.posix.SIG) callconv(.c) void {
        _ = first.cmpxchgStrong(0, @intCast(@backingInt(signal)), .release, .monotonic);
    }
};

fn handlePosix(_: std.posix.SIG) callconv(.c) void {
    request();
}

fn handleConsole(event: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL {
    // CTRL_C_EVENT and CTRL_BREAK_EVENT; a second one ends the process.
    if ((event != 0 and event != 1) or interrupted()) return .FALSE;
    request();
    return .TRUE;
}

extern "kernel32" fn SetConsoleCtrlHandler(
    handler: ?*const fn (std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL,
    add: std.os.windows.BOOL,
) callconv(.winapi) std.os.windows.BOOL;
