//! Where the runner keeps an app's own files: its state (usage counts) and its runtime files
//! (locks), by each operating system's convention (`src/dirs`, which `sys.dirs` is too):
//!
//! - state: `$XDG_STATE_HOME/<app>` (`~/.local/state/<app>`); on macOS
//!   `~/Library/Application Support/<app>/state`; on Windows `%LOCALAPPDATA%\<app>\state`.
//! - runtime: `$XDG_RUNTIME_DIR/<app>`; on macOS `$TMPDIR/<app>`; on Windows
//!   `%TEMP%\<app>`; the state directory where there is none.
//!
//! Pure: only the environment map is read, and nothing is created. Internal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const dirs = @import("dirs");

/// What a directory is for.
pub const Kind = enum { state, runtime };

pub const Error = error{HomeNotFound} || Allocator.Error;

/// The directory of `kind` for `app` on `os`. In `arena`.
pub fn of(
    arena: Allocator,
    environ: *const Environ.Map,
    os: dirs.Os,
    kind: Kind,
    app: []const u8,
) Error![]const u8 {
    if (kind == .runtime) {
        if (dirs.path(arena, environ, os, .runtime, app)) |dir| return dir else |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.HomeNotFound, error.RuntimeDirNotSet => {},
        }
    }
    return dirs.path(arena, environ, os, .state, app) catch |err| switch (err) {
        error.RuntimeDirNotSet => unreachable, // only asked for `.runtime`
        else => |e| return e,
    };
}

const testing = std.testing;

test of {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expectError(error.HomeNotFound, of(a, &environ, .linux, .state, "app"));
    try environ.put("HOME", "/home/ann/");
    const state = "/home/ann/.local/state/app";
    try testing.expectEqualStrings(state, try of(a, &environ, .linux, .state, "app"));
    try testing.expectEqualStrings(state, try of(a, &environ, .linux, .runtime, "app"));
    try environ.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try environ.put("XDG_STATE_HOME", "relative");
    const run = "/run/user/1000/app";
    try testing.expectEqualStrings(run, try of(a, &environ, .linux, .runtime, "app"));
    try testing.expectEqualStrings(state, try of(a, &environ, .linux, .state, "app"));
    try testing.expectEqualStrings(
        "/home/ann/Library/Application Support/app/state",
        try of(a, &environ, .macos, .state, "app"),
    );
    try environ.put("LOCALAPPDATA", "C:\\Users\\ann\\AppData\\Local\\");
    try environ.put("TEMP", "C:\\Temp");
    try testing.expectEqualStrings(
        "C:\\Users\\ann\\AppData\\Local\\app\\state",
        try of(a, &environ, .windows, .state, "app"),
    );
    try testing.expectEqualStrings("C:\\Temp\\app", try of(a, &environ, .windows, .runtime, "app"));
}
