//! Where the runner keeps an app's own files: its state (usage counts) and its runtime files
//! (locks), by each operating system's convention, as `sys.system.dirs` finds them:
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
const Os = std.Target.Os.Tag;

/// What a directory is for.
pub const Kind = enum { state, runtime };

pub const Error = error{HomeNotFound} || Allocator.Error;

/// The directory of `kind` for `app` on `os`. In `arena`.
pub fn of(
    arena: Allocator,
    environ: *const Environ.Map,
    os: Os,
    kind: Kind,
    app: []const u8,
) Error![]const u8 {
    const sep = if (os == .windows) "\\" else "/";
    if (kind == .runtime) runtime: {
        const base = switch (os) {
            .windows => nonEmpty(environ, "TEMP") orelse nonEmpty(environ, "TMP"),
            .macos => nonEmpty(environ, "TMPDIR"),
            else => absolute(nonEmpty(environ, "XDG_RUNTIME_DIR")),
        } orelse break :runtime;
        return std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, base, sep), sep, app });
    }
    return switch (os) {
        .windows => {
            const local = nonEmpty(environ, "LOCALAPPDATA") orelse return join(arena, sep, &.{
                nonEmpty(environ, "USERPROFILE") orelse return error.HomeNotFound,
                "AppData\\Local",
                app,
                "state",
            });
            return join(arena, sep, &.{ local, app, "state" });
        },
        .macos => if (absolute(nonEmpty(environ, "XDG_STATE_HOME"))) |dir|
            join(arena, sep, &.{ dir, app })
        else
            join(arena, sep, &.{ try home(environ), "Library/Application Support", app, "state" }),
        else => if (absolute(nonEmpty(environ, "XDG_STATE_HOME"))) |dir|
            join(arena, sep, &.{ dir, app })
        else
            join(arena, sep, &.{ try home(environ), ".local/state", app }),
    };
}

fn join(arena: Allocator, sep: []const u8, parts: []const []const u8) Allocator.Error![]const u8 {
    var trimmed: [4][]const u8 = undefined;
    for (parts, 0..) |part, i| trimmed[i] = std.mem.trimEnd(u8, part, "/\\");
    return std.mem.join(arena, sep, trimmed[0..parts.len]);
}

fn home(environ: *const Environ.Map) error{HomeNotFound}![]const u8 {
    return nonEmpty(environ, "HOME") orelse error.HomeNotFound;
}

fn nonEmpty(environ: *const Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ.get(name) orelse return null;
    return if (value.len > 0) value else null;
}

/// XDG variables holding relative paths are ignored, as the specification requires.
fn absolute(value: ?[]const u8) ?[]const u8 {
    const path = value orelse return null;
    return if (path[0] == '/') path else null;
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
