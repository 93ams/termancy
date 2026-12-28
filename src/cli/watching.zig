//! `--watch`: a command run again whenever the files it works on change.
//!
//! ```zig
//! const lint = cli.command(.{ .name = "lint", .args = LintArgs, .watch = .args, .run = lint });
//! const build = cli.command(.{ .name = "build", .watch = sources, .run = build });
//!
//! fn sources(ctx: *cli.Context) ![]const []const u8 {
//!     return if (ctx.args.len > 0) ctx.args else &.{ "src", "build.conf" };
//! }
//! ```
//!
//! - **What is watched** is the command's to say: `.watch = .args`, its positionals, or a
//!   function returning paths, which is asked again before each run. No paths mean the
//!   working directory. A directory stands for every file under it but hidden ones (names
//!   starting with a dot) and what git ignores there; a path that does not exist counts from
//!   when it is made. A path the command names is watched even if git ignores it.
//! - **Each run is a process of its own**, the app with the same arguments, so nothing one
//!   run leaves behind (memory, `chdir`, a crash) reaches the next. It writes where this one
//!   does and has no standard input: it can ask nothing, so a missing answer fails it as in
//!   a script, and `.confirm` needs `--yes`. A program it starts that asks at `/dev/tty`
//!   (`ssh`, `sudo`) is stopped by the system: the run is not the terminal's foreground job.
//! - **A change** counts once files have been quiet for 100 ms, or after a second of changes
//!   without a pause. The run still going is stopped with what it started (`SIGTERM`, then
//!   `SIGKILL` two seconds later).
//! - A run that fails is reported, and the next change starts another. Ctrl-C, `SIGTERM`, and
//!   `SIGHUP` stop the run and end this process with 128 and the signal's number.
//! - **Contents** are compared, not only times. A command that ends by writing among the
//!   files it watches is run once more, and then no more if it wrote the same again. One that
//!   goes on after such a write is stopped by it, and one whose output differs each time (it
//!   has the time in it) runs for ever: name paths that leave the output out.
//!
//! Under `cli.testing` (in a test build) a command with `--watch` runs once, since the
//! program is not the app there. Where there are no processes (WASI) it fails.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Child = std.process.Child;
const proctree = @import("proctree");
const walking = @import("walk");
const watch = @import("watch");
const Context = @import("Context.zig");
const Messages = @import("Messages.zig");
const interrupt = @import("interrupt.zig");

/// Set in the environment of each run, which then runs as without `--watch`.
pub const variable = "CLI_WATCH_RUN";

/// `.watch = .args`.
pub fn argPaths(ctx: *Context) anyerror![]const []const u8 {
    return ctx.args;
}

/// Whether to run the command once, whatever `--watch` says.
pub fn once(ctx: *const Context) bool {
    return builtin.is_test or ctx.environ.get(variable) != null;
}

/// Runs the app with `args` over and over, until a signal ends it (`error.Exit`). Internal:
/// reached through `Command.watch`, so that only an app with `.watch` links it.
pub fn run(ctx: *Context, args: []const []const u8) anyerror!void {
    if (comptime !std.process.can_spawn) {
        return ctx.fail("{s}", .{ctx.messages.watch_unsupported});
    }
    const executable = try std.process.executablePathAlloc(ctx.io, ctx.arena);
    var environ = try ctx.environ.clone(ctx.arena);
    try environ.put(variable, "1");
    var loop: Loop = .{
        .ctx = ctx,
        .argv = try std.mem.concat(ctx.arena, []const u8, &.{ &.{executable}, args }),
        .environ = &environ,
    };
    defer if (loop.files) |*files| files.deinit(ctx.io);
    const signals: interrupt.Termination = .install();
    defer signals.uninstall();
    const received = interrupt.Termination.received;
    interrupt.runUntil(ctx.io, &loop, Loop.run, received) catch |err| {
        if (received()) return ctx.exit(interrupt.Termination.status());
        return err;
    };
    unreachable; // It ends by an error only.
}

const Loop = struct {
    ctx: *Context,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    /// Kept from run to run, so that only what changed is read again.
    files: ?watch.Tree = null,

    fn run(loop: *Loop) anyerror!void {
        var arena: std.heap.ArenaAllocator = .init(loop.ctx.gpa);
        defer arena.deinit();
        while (true) {
            _ = arena.reset(.retain_capacity);
            try loop.runOnce(arena.allocator());
        }
    }

    /// One run, until something changes.
    fn runOnce(loop: *Loop, arena: Allocator) anyerror!void {
        const io = loop.ctx.io;
        const command = loop.ctx.command();
        var ctx = loop.ctx.*;
        ctx.arena = arena;
        const paths = try command.watch.?.paths(&ctx);
        const roots: []const []const u8 = if (paths.len == 0) &.{"."} else paths;
        if (loop.files) |*files| {
            try files.setRoots(io, roots);
        } else loop.files = try .init(io, ctx.gpa, roots, .{ .ignore = .{
            .global_excludes = try walking.globalExcludes(
                loop.ctx.arena,
                ctx.environ,
                builtin.os.tag,
            ),
            .hidden = false,
        } });

        var tree: proctree.Tree = try .spawn(io, .{
            .argv = loop.argv,
            .environ_map = loop.environ,
            .stdin = .ignore,
        }, .tree);
        tree.endWithParent();
        defer tree.stop(io);
        var waiting = try io.concurrent(finish, .{ &ctx, &tree });
        defer waiting.cancel(io);

        while (!try loop.files.?.wait(io, .fromSeconds(60))) {}
    }

    /// Waits for the run's end and says so.
    fn finish(ctx: *Context, tree: *proctree.Tree) void {
        const term = tree.wait(ctx.io) catch return;
        const status: u8 = switch (term) {
            .exited => |code| code,
            .signal, .stopped => |signal| 128 +% @as(u8, @truncate(@backingInt(signal))),
            .unknown => 1,
        };
        if (status == 0 and ctx.quiet) return;
        say(ctx, status) catch {};
    }

    fn say(ctx: *Context, status: u8) !void {
        var digits: [3]u8 = undefined;
        const code = try std.fmt.bufPrint(&digits, "{d}", .{status});
        const m = ctx.messages;
        const template = if (status == 0) m.watch_waiting else m.watch_failed;
        try ctx.err.print("{s}: ", .{ctx.app_name});
        try Messages.render(ctx.err, template, &.{code});
        try ctx.err.writeByte('\n');
        try ctx.err.flush();
    }
};
