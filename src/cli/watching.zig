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

/// How long files must be quiet, and after how long that no longer matters.
const quiet: Io.Duration = .fromMilliseconds(100);
const quiet_limit: Io.Duration = .fromSeconds(1);

/// The kernel does not report what changes behind a symbolic link; looking does.
const look_again: Io.Duration = .fromSeconds(5);

/// Files up to this size are compared by content, larger ones by size and time.
const max_compared = 1 << 20;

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
        .files = .{
            .gpa = ctx.gpa,
            .global_excludes = try walking.globalExcludes(ctx.arena, ctx.environ, builtin.os.tag),
        },
    };
    defer loop.files.deinit();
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
    files: Files,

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
        var watched: std.ArrayList(watch.Path) = .empty;
        const before = try loop.files.look(io, arena, roots, &watched);
        var watcher: watch.Watcher = try .init(io, ctx.gpa, watched.items, .{});
        defer watcher.deinit(io);

        var tree: proctree.Tree = try .spawn(io, .{
            .argv = loop.argv,
            .environ_map = loop.environ,
            .stdin = .ignore,
        }, .tree);
        tree.endWithParent();
        defer tree.stop(io);
        var waiting = try io.concurrent(finish, .{ &ctx, &tree });
        defer waiting.cancel(io);

        while (true) {
            // First for what changed before the watcher was there.
            const begun: Io.Timestamp = .now(io, .awake);
            while (try watcher.wait(io, quiet)) {
                const elapsed = begun.untilNow(io, .awake);
                if (elapsed.nanoseconds > quiet_limit.nanoseconds) break;
            }
            if (try loop.files.look(io, arena, roots, null) != before) return;
            _ = try watcher.wait(io, look_again);
        }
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

/// What the watched files hold, as one number, read again only where size or time changed, or
/// the time is too new to tell.
const Files = struct {
    gpa: Allocator,
    /// The user's own ignore file, where git has it by default.
    global_excludes: ?[]const u8 = null,
    known: std.StringHashMapUnmanaged(Known) = .empty,

    const Known = struct {
        size: u64,
        mtime: i96,
        inode: Io.File.INode,
        hash: u64,
        /// Whether a later write must give another `mtime`: file systems count time in steps,
        /// of up to 2 s (FAT), and a write in the same step as the one read shows only in what
        /// the file holds.
        settled: bool,
    };

    const time_step = 2 * std.time.ns_per_s;

    fn deinit(files: *Files) void {
        var it = files.known.keyIterator();
        while (it.next()) |path| files.gpa.free(path.*);
        files.known.deinit(files.gpa);
    }

    /// Adds what a watcher needs for `roots` to `watched`.
    fn look(
        files: *Files,
        io: Io,
        arena: Allocator,
        roots: []const []const u8,
        watched: ?*std.ArrayList(watch.Path),
    ) !u64 {
        // The order in which a directory lists its files does not matter.
        var sum: u64 = 0;
        for (roots) |root| {
            var walker = files.walk(io, root) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                sum +%= try files.one(io, root);
                if (watched) |list| try list.append(arena, .{ .dir = .cwd(), .sub_path = root });
                continue;
            };
            defer walker.deinit();
            sum +%= try files.under(io, arena, root, &walker, watched);
        }
        return sum;
    }

    fn walk(files: *const Files, io: Io, root: []const u8) walking.InitError!walking.Walker {
        return walking.Walker.init(files.gpa, io, .cwd(), root, .{
            .global_excludes = files.global_excludes,
            .hidden = false,
        }) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => err,
            // Where it is the rules that cannot be read, everything counts.
            else => .init(files.gpa, io, .cwd(), root, .{ .gitignore = false, .hidden = false }),
        };
    }

    fn under(
        files: *Files,
        io: Io,
        arena: Allocator,
        root: []const u8,
        walker: *walking.Walker,
        watched: ?*std.ArrayList(watch.Path),
    ) !u64 {
        var sum: u64 = 0;
        if (watched) |list| try list.append(arena, try contentsOf(arena, root));
        while (true) {
            const entry = walker.next() catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => continue, // Removed meanwhile, or not ours to read.
            } orelse return sum;
            const path = try std.fs.path.join(files.gpa, &.{ root, entry.path });
            defer files.gpa.free(path);
            if (entry.kind == .directory) {
                sum +%= std.hash.Wyhash.hash(1, path);
                if (watched) |list| try list.append(arena, try contentsOf(arena, path));
                continue;
            }
            sum +%= try files.one(io, path);
            if (watched) |list| try list.append(arena, .{
                .dir = .cwd(),
                .sub_path = try arena.dupe(u8, path),
            });
        }
    }

    /// The names in a directory.
    fn contentsOf(arena: Allocator, path: []const u8) Allocator.Error!watch.Path {
        return .{ .dir = .cwd(), .sub_path = try std.fs.path.join(arena, &.{ path, "." }) };
    }

    fn one(files: *Files, io: Io, path: []const u8) !u64 {
        const missing = std.hash.Wyhash.hash(0, path);
        const cwd = Io.Dir.cwd();
        const stat = cwd.statFile(io, path, .{}) catch |err|
            return if (err == error.Canceled) err else missing;
        // Reading a pipe or a device could wait for ever.
        if (stat.kind != .file) return missing +% 1;
        const slot = try files.known.getOrPut(files.gpa, path);
        if (!slot.found_existing) slot.key_ptr.* = files.gpa.dupe(u8, path) catch |err| {
            files.known.removeByPtr(slot.key_ptr);
            return err;
        };
        const now = stat.mtime.nanoseconds;
        const settled = Io.Timestamp.now(io, .real).nanoseconds - now > time_step;
        const known = slot.value_ptr;
        if (slot.found_existing and known.settled and known.size == stat.size and known.mtime == now and
            known.inode == stat.inode) return known.hash;
        var hash: std.hash.Wyhash = .init(2);
        hash.update(path);
        hash.update("\x00");
        const whole = stat.size <= max_compared;
        if (whole) {
            const limit: Io.Limit = .limited(max_compared + 1);
            if (cwd.readFileAlloc(io, path, files.gpa, limit)) |bytes| {
                defer files.gpa.free(bytes);
                hash.update(bytes);
            } else |err| {
                // Not known: read again the next time.
                files.gpa.free(slot.key_ptr.*);
                files.known.removeByPtr(slot.key_ptr);
                return if (err == error.Canceled) err else missing;
            }
        } else hash.update(std.mem.asBytes(&[_]i96{ now, stat.size }));
        known.* = .{
            .size = stat.size,
            .mtime = now,
            .inode = stat.inode,
            .hash = hash.final(),
            .settled = settled,
        };
        return known.hash;
    }
};

const testing = std.testing;

test "contents count, times and hidden files do not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const roots = [_][]const u8{ root, try std.fs.path.join(arena, &.{ root, "gone" }) };
    try tmp.dir.createDirPath(io, "src/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a", .data = "one" });

    var files: Files = .{ .gpa = testing.allocator };
    defer files.deinit();
    var watched: std.ArrayList(watch.Path) = .empty;
    const first = try files.look(io, arena, &roots, &watched);
    // The root, `src`, `src/a`, and `gone`.
    try testing.expectEqual(4, watched.items.len);
    try testing.expectEqual(first, try files.look(io, arena, &roots, null));

    // Written again as it was, with another time.
    try tmp.dir.deleteFile(io, "src/a");
    try testing.expect(first != try files.look(io, arena, &roots, null));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.git/index", .data = "x" });
    try testing.expectEqual(first, try files.look(io, arena, &roots, null));

    const Change = struct { path: []const u8, data: []const u8 };
    var last = first;
    for ([_]Change{
        .{ .path = "src/a", .data = "two" },
        .{ .path = "src/b", .data = "" },
        .{ .path = "gone", .data = "here" },
        .{ .path = "gone", .data = &@as([max_compared + 1]u8, @splat(1)) },
    }) |change| {
        try tmp.dir.writeFile(io, .{ .sub_path = change.path, .data = change.data });
        const now = try files.look(io, arena, &roots, null);
        try testing.expect(now != last);
        last = now;
    }
}

test "what git ignores is not watched, unless it is named" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "zig-out/bin");
    for ([_][2][]const u8{
        .{ ".gitignore", "zig-out/\n*.log\n" },
        .{ "global", "*~\n" },
        .{ "src/a", "" },
        .{ "src/a~", "" },
        .{ "src/b.log", "" },
        .{ "zig-out/bin/app", "" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

    var files: Files = .{
        .gpa = testing.allocator,
        .global_excludes = try std.fs.path.join(arena, &.{ root, "global" }),
    };
    defer files.deinit();
    const Case = struct { named: []const u8, watched: usize, change: []const u8, seen: bool };
    for ([_]Case{
        // The root, `global`, `src`, and `src/a`.
        .{ .named = ".", .watched = 4, .change = "zig-out/bin/app", .seen = false },
        .{ .named = ".", .watched = 4, .change = "src/b.log", .seen = false },
        .{ .named = ".", .watched = 4, .change = "src/a~", .seen = false },
        .{ .named = ".", .watched = 4, .change = "src/a", .seen = true },
        .{ .named = "src/b.log", .watched = 1, .change = "src/b.log", .seen = true },
        // `zig-out`, `bin`, and `app`.
        .{ .named = "zig-out", .watched = 3, .change = "zig-out/bin/app", .seen = true },
    }) |case| {
        errdefer std.debug.print("{s}, {s}\n", .{ case.named, case.change });
        const roots = [_][]const u8{try std.fs.path.join(arena, &.{ root, case.named })};
        try tmp.dir.writeFile(io, .{ .sub_path = case.change, .data = "one" });
        var watched: std.ArrayList(watch.Path) = .empty;
        const before = try files.look(io, arena, &roots, &watched);
        try testing.expectEqual(case.watched, watched.items.len);
        try tmp.dir.writeFile(io, .{ .sub_path = case.change, .data = "two" });
        try testing.expectEqual(case.seen, before != try files.look(io, arena, &roots, null));
    }
    // A `.gitignore` that cannot be read (here for its size) leaves nothing out.
    const large = try tmp.dir.createFile(io, ".gitignore", .{});
    defer large.close(io);
    try large.setLength(io, 32 << 20);
    var watched: std.ArrayList(watch.Path) = .empty;
    _ = try files.look(io, arena, &.{root}, &watched);
    try testing.expectEqual(9, watched.items.len);
}

test "a write in the same step of the file system's clock is seen" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const roots = [_][]const u8{try tmp.dir.realPathFileAlloc(io, ".", arena)};
    var files: Files = .{ .gpa = testing.allocator };
    defer files.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "one" });
    const written = (try tmp.dir.statFile(io, "a", .{})).mtime;
    const first = try files.look(io, arena, &roots, null);
    const file = try tmp.dir.openFile(io, "a", .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, "two", 0);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = written } });
    try testing.expect(first != try files.look(io, arena, &roots, null));
}
