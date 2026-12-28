//! `watch.Tree` - waiting until what the files under some directories hold has changed: every
//! directory below them, the ones made later too, without what git ignores.
//!
//! ```zig
//! var tree: watch.Tree = try .init(io, gpa, &.{ "src", "app.conf" }, .{});
//! defer tree.deinit(io);
//! while (true) {
//!     try build();
//!     while (!try tree.wait(io, .fromSeconds(60))) {} // or `.zero`, between other work
//! }
//! ```
//!
//! - **A path** that is a directory stands for every file under it but what `Options.ignore`
//!   leaves out; one that does not exist counts from when it is made. A path that is named is
//!   watched even if git ignores it. All are relative to the current directory.
//! - **A change** counts once files have been quiet for `Options.quiet`, so that a build's or
//!   an editor's many writes are one change.
//! - **Contents** are compared, not only times: a file written again as it was is no change.
//!   A file over 1 MiB is compared by its size and time.
//!
//! No thread and no task: it looks only while `wait` runs. After something happened, that is
//! a `stat` of every file, and a read of those that changed.

const Tree = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const walk = @import("walk");
const root_zig = @import("root.zig");
const Path = root_zig.Path;
const Watcher = root_zig.Watcher;

pub const Options = struct {
    /// What is left out of the directories. By default what `.gitignore` files and the
    /// repository's `info/exclude` ignore, and names that start with a dot. Patterns of your own
    /// go in `exclude`: `.{ .exclude = &.{"node_modules/"}, .hidden = false }`.
    /// `sys.walk.globalExcludes` finds the user's own ignore file, for `global_excludes`.
    ignore: walk.Options = .{ .hidden = false },
    /// How long files must be quiet before a change counts.
    quiet: Io.Duration = .fromMilliseconds(100),
    /// After how long without a pause it counts all the same.
    quiet_limit: Io.Duration = .fromSeconds(1),
    /// How often to look although nothing was reported: the kernel does not say what changes
    /// behind a symbolic link.
    look_again: Io.Duration = .fromSeconds(5),
};

pub const Error = Io.Cancelable || Allocator.Error;

gpa: Allocator,
options: Options,
/// Copied.
roots: []const []const u8,
files: Files,
/// What `files` held when a change was last told of.
sum: u64,
watcher: Watcher,
/// Something was reported, and not looked at yet: when first, and when last.
stirred: ?struct { first: Io.Timestamp, last: Io.Timestamp },
looked: Io.Timestamp,

/// Starts watching `roots` (copied): files, directories, or what is not there yet. The strings
/// in `options` are not copied.
pub fn init(io: Io, gpa: Allocator, roots: []const []const u8, options: Options) Error!Tree {
    var files: Files = .{ .gpa = gpa, .ignore = options.ignore };
    errdefer files.deinit();
    const copy = try dupeAll(gpa, roots);
    errdefer freeAll(gpa, copy);
    const sum, const watcher = try arm(io, gpa, &files, copy);
    const now: Io.Timestamp = .now(io, .awake);
    return .{
        .gpa = gpa,
        .options = options,
        .roots = copy,
        .files = files,
        .sum = sum,
        .watcher = watcher,
        // For what changed after the look and before the watcher was there.
        .stirred = .{ .first = now, .last = now },
        .looked = now,
    };
}

pub fn deinit(tree: *Tree, io: Io) void {
    tree.watcher.deinit(io);
    tree.files.deinit();
    freeAll(tree.gpa, tree.roots);
    tree.* = undefined;
}

/// Watches `roots` (copied) from now on, as `init` does, without reading again the files that
/// are as they were. On an error, it goes on with those it had.
pub fn setRoots(tree: *Tree, io: Io, roots: []const []const u8) Error!void {
    const copy = try dupeAll(tree.gpa, roots);
    errdefer freeAll(tree.gpa, copy);
    try tree.rearm(io, copy);
    freeAll(tree.gpa, tree.roots);
    tree.roots = copy;
}

/// Returns true once what is watched has changed since the last time it returned true, or
/// since `init`; false when `timeout` passed first. A change not quiet yet is kept for the next
/// call, so `.zero` asks without waiting: it returns at once, or, when there is something to look
/// at or `look_again` has passed, after one look at the files. Canceled through `io`.
pub fn wait(tree: *Tree, io: Io, timeout: Io.Duration) Error!bool {
    const deadline = Io.Timestamp.now(io, .awake).addDuration(timeout);
    while (true) {
        const due = tree.nextLook();
        const now: Io.Timestamp = .now(io, .awake);
        if (now.nanoseconds >= due.nanoseconds) {
            tree.stirred = null;
            tree.looked = now;
            const sum = try tree.look(io);
            if (sum != tree.sum) {
                // There may be directories that nobody watches yet.
                try tree.rearm(io, tree.roots);
                return true;
            }
        }
        const until = @min(deadline.nanoseconds, tree.nextLook().nanoseconds);
        const left: Io.Duration = .fromNanoseconds(@max(0, until - now.nanoseconds));
        if (try tree.watcher.wait(io, left)) {
            const at: Io.Timestamp = .now(io, .awake);
            if (tree.stirred) |*s| s.last = at else tree.stirred = .{ .first = at, .last = at };
        }
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds and
            tree.nextLook().nanoseconds > deadline.nanoseconds) return false;
    }
}

/// When to look at the files again.
fn nextLook(tree: *const Tree) Io.Timestamp {
    const s = tree.stirred orelse return tree.looked.addDuration(tree.options.look_again);
    const quiet = s.last.addDuration(tree.options.quiet);
    const limit = s.first.addDuration(tree.options.quiet_limit);
    return if (quiet.nanoseconds < limit.nanoseconds) quiet else limit;
}

fn look(tree: *Tree, io: Io) Error!u64 {
    var arena: std.heap.ArenaAllocator = .init(tree.gpa);
    defer arena.deinit();
    return tree.files.look(io, arena.allocator(), tree.roots, null);
}

fn rearm(tree: *Tree, io: Io, roots: []const []const u8) Error!void {
    const sum, const watcher = try arm(io, tree.gpa, &tree.files, roots);
    tree.watcher.deinit(io);
    tree.watcher = watcher;
    tree.sum = sum;
    const now: Io.Timestamp = .now(io, .awake);
    tree.stirred = .{ .first = now, .last = now };
}

fn arm(
    io: Io,
    gpa: Allocator,
    files: *Files,
    roots: []const []const u8,
) Error!struct { u64, Watcher } {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var watched: std.ArrayList(Path) = .empty;
    const sum = try files.look(io, arena.allocator(), roots, &watched);
    return .{ sum, try .init(io, gpa, watched.items, .{}) };
}

fn dupeAll(gpa: Allocator, roots: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try gpa.alloc([]const u8, roots.len);
    var done: usize = 0;
    errdefer {
        for (copy[0..done]) |root| gpa.free(root);
        gpa.free(copy);
    }
    for (roots, copy) |root, *to| {
        to.* = try gpa.dupe(u8, root);
        done += 1;
    }
    return copy;
}

fn freeAll(gpa: Allocator, roots: []const []const u8) void {
    for (roots) |root| gpa.free(root);
    gpa.free(roots);
}

/// Files up to this size are compared by content, larger ones by size and time.
const max_compared = 1 << 20;

/// What the watched files hold, as one number, read again only where size or time changed, or
/// the time is too new to tell.
const Files = struct {
    gpa: Allocator,
    ignore: walk.Options = .{ .hidden = false },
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
        watched: ?*std.ArrayList(Path),
    ) Error!u64 {
        // The order in which a directory lists its files does not matter.
        var sum: u64 = 0;
        for (roots) |root| {
            var under_root = files.walker(io, root) catch |err| {
                switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    else => {},
                }
                sum +%= try files.one(io, root);
                if (watched) |list| try list.append(arena, .{ .dir = .cwd(), .sub_path = root });
                continue;
            };
            defer under_root.deinit();
            sum +%= try files.under(io, arena, root, &under_root, watched);
        }
        return sum;
    }

    fn walker(files: *const Files, io: Io, root: []const u8) walk.InitError!walk.Walker {
        return walk.Walker.init(files.gpa, io, .cwd(), root, files.ignore) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => {
                // Where it is the rules that cannot be read, everything counts.
                var everything = files.ignore;
                everything.gitignore = false;
                everything.ignore_files = &.{};
                everything.global_excludes = null;
                return .init(files.gpa, io, .cwd(), root, everything);
            },
        };
    }

    fn under(
        files: *Files,
        io: Io,
        arena: Allocator,
        root: []const u8,
        entries: *walk.Walker,
        watched: ?*std.ArrayList(Path),
    ) Error!u64 {
        var sum: u64 = 0;
        if (watched) |list| try list.append(arena, try contentsOf(arena, root));
        while (true) {
            const entry = entries.next() catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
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
    fn contentsOf(arena: Allocator, path: []const u8) Allocator.Error!Path {
        return .{ .dir = .cwd(), .sub_path = try std.fs.path.join(arena, &.{ path, "." }) };
    }

    fn one(files: *Files, io: Io, path: []const u8) Error!u64 {
        const missing = std.hash.Wyhash.hash(0, path);
        const cwd = Io.Dir.cwd();
        const stat = cwd.statFile(io, path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return missing,
        };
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
                return switch (err) {
                    error.Canceled, error.OutOfMemory => |e| e,
                    else => missing,
                };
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
    var watched: std.ArrayList(Path) = .empty;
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
        .ignore = .{
            .global_excludes = try std.fs.path.join(arena, &.{ root, "global" }),
            .hidden = false,
        },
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
        var watched: std.ArrayList(Path) = .empty;
        const before = try files.look(io, arena, &roots, &watched);
        try testing.expectEqual(case.watched, watched.items.len);
        try tmp.dir.writeFile(io, .{ .sub_path = case.change, .data = "two" });
        try testing.expectEqual(case.seen, before != try files.look(io, arena, &roots, null));
    }
    // A `.gitignore` that cannot be read (here for its size) leaves nothing out.
    const large = try tmp.dir.createFile(io, ".gitignore", .{});
    defer large.close(io);
    try large.setLength(io, 32 << 20);
    var watched: std.ArrayList(Path) = .empty;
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

test "a tree: changes anywhere below, in directories made later, and nothing else" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "src/deep");
    try tmp.dir.createDirPath(io, "out");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "out/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/a", .data = "one" });

    var tree: Tree = try .init(io, testing.allocator, &.{root}, .{
        .ignore = .{ .exclude = &.{"node_modules/"}, .hidden = false },
    });
    defer tree.deinit(io);
    {
        // `.zero` does not wait, not even for the files to be quiet.
        var slow: Tree = try .init(io, testing.allocator, &.{root}, .{
            .quiet = .fromSeconds(600),
            .quiet_limit = .fromSeconds(600),
        });
        defer slow.deinit(io);
        const begun: Io.Timestamp = .now(io, .awake);
        for (0..50) |_| try testing.expect(!try slow.wait(io, .zero));
        try testing.expect(begun.untilNow(io, .awake).toSeconds() < 60);
    }

    const Step = struct { path: []const u8, data: []const u8, seen: bool };
    for ([_]Step{
        .{ .path = "src/deep/a", .data = "two", .seen = true },
        .{ .path = "src/deep/a", .data = "two", .seen = false }, // as it was
        .{ .path = "out/app", .data = "x", .seen = false }, // ignored
        .{ .path = "node_modules/m/a", .data = "x", .seen = false }, // left out by name
        .{ .path = "new/deeper/b", .data = "1", .seen = true },
        .{ .path = "new/deeper/node_modules/a", .data = "x", .seen = false },
        .{ .path = "new/deeper/b", .data = "2", .seen = true }, // where nobody watched before
    }) |step| {
        errdefer std.debug.print("{s}: {s}\n", .{ step.path, step.data });
        try tmp.dir.createDirPath(io, std.fs.path.dirname(step.path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = step.path, .data = step.data });
        const timeout: Io.Duration = if (step.seen) .fromSeconds(20) else .fromMilliseconds(400);
        try testing.expectEqual(step.seen, try tree.wait(io, timeout));
        try testing.expect(!try tree.wait(io, .fromMilliseconds(300))); // told once
    }

    // Asked again and again without waiting, it comes through too.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/a", .data = "three" });
    const asked: Io.Timestamp = .now(io, .awake);
    while (!try tree.wait(io, .zero)) {
        try testing.expect(asked.untilNow(io, .awake).toSeconds() < 20);
        try io.sleep(.fromMilliseconds(5), .awake);
    }

    // Other roots: the old ones no longer count.
    const other = try std.fs.path.join(testing.allocator, &.{ root, "new" });
    defer testing.allocator.free(other);
    try tree.setRoots(io, &.{other});
    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/a", .data = "four" });
    try testing.expect(!try tree.wait(io, .fromMilliseconds(400)));
    try tmp.dir.writeFile(io, .{ .sub_path = "new/c", .data = "" });
    try testing.expect(try tree.wait(io, .fromSeconds(20)));
}
