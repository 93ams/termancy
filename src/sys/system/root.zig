//! `sys/system` - the operating system as a command-line program meets it: directories,
//! the executable, the environment, child processes, signals, files, daemons, the process
//! title, and shared libraries.
//!
//! Imports only `std`, `builtin`, and `proctree`. Nothing here starts a thread or a timer, or touches the
//! file system, unless the function called says it does.

const std = @import("std");

/// Config, cache, data, state, runtime, bin, and temp directories per OS; the config
/// search path.
pub const dirs = @import("dirs.zig");
/// Run children captured (with a timeout) or streamed, and stopped alone or with what
/// they started; `which`; the editor, also for a
/// string; opening URLs; PID liveness.
pub const process = @import("process.zig");
/// The path of the running executable.
pub const exe = @import("exe.zig");
/// Listens on a port that no other program has, on every OS.
pub const listen = @import("listen.zig").listen;
/// CI detection, `DO_NOT_TRACK`, elevated privileges, host name, user name, shell.
pub const env = @import("env.zig");
/// Ctrl-C and termination requests (and opt-in hangup and quit) as a polled flag; exit
/// status 130.
pub const signal = @import("signal.zig");
/// Atomic writes, PID lock files with stale-lock recovery, a private state store.
pub const files = @import("files.zig");
/// Values kept between runs under keys, with an age, a size limit, and one caller asked to
/// refresh a stale one.
pub const Cache = @import("Cache.zig");
/// PID files, `daemonize` on POSIX, `detach` on every OS, systemd units.
pub const daemon = @import("daemon.zig");
/// Per-user background services: systemd user units, launchd agents, logon tasks.
pub const service = @import("service.zig");
/// Scrubbing secret flag values from the arguments `ps` shows.
pub const proctitle = @import("proctitle.zig");
/// Loading shared libraries and hot-reloading them on request.
pub const dynlib = @import("dynlib.zig");
/// The local time zone: offset and abbreviation at an instant, from `TZ`, zoneinfo, or
/// Windows.
pub const timezone = @import("timezone.zig");
/// Waiting for an `Io.Event` until it is set or a deadline really passes, through
/// spurious wakeups.
pub const event = @import("event.zig");
/// Trying again after a failure: exponential backoff with jitter, a deadline, and a
/// server's `Retry-After`.
pub const retry = @import("retry.zig");
/// The files under a directory, without `.git` and what `.gitignore` files ignore.
pub const walk = @import("walk.zig");
/// The patterns of a `.gitignore` alone: whether they ignore a path.
pub const gitignore = @import("gitignore.zig");

test {
    // `refAllDecls` is shallow, so every file is named here; a file missing from this list
    // would have its tests silently skipped.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(dirs);
    std.testing.refAllDecls(process);
    std.testing.refAllDecls(Cache);
    std.testing.refAllDecls(event);
    std.testing.refAllDecls(retry);
    std.testing.refAllDecls(walk);
    std.testing.refAllDecls(gitignore);
    std.testing.refAllDecls(exe);
    std.testing.refAllDecls(@import("listen.zig"));
    std.testing.refAllDecls(env);
    std.testing.refAllDecls(signal);
    std.testing.refAllDecls(files);
    std.testing.refAllDecls(daemon);
    std.testing.refAllDecls(service);
    std.testing.refAllDecls(@import("schedule.zig"));
    std.testing.refAllDecls(proctitle);
    std.testing.refAllDecls(dynlib);
    std.testing.refAllDecls(timezone);
}
