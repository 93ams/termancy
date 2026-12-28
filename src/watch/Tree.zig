//! `watch.Tree` - waiting until what the files under some directories hold has changed: every
//! directory below them, the ones made later too, without what git ignores.
//!
//! ```zig
//! var tree: watch.Tree = try .init(gpa, io, &.{ "src", "app.conf" }, .{});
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
//! a `stat` of every file, and a read of those that changed; a `wait` that ends before all
//! were looked at leaves the rest to the next.

const Tree = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const walk = @import("walk");
const builtin = @import("builtin");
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
/// What `watcher` was made for: `Look.shape`, and whether the kernel reported it.
shape: u64,
native: bool,
with_files: bool,
/// The look at the files that is under way.
looking: ?Look = null,
/// Something was reported, and not looked at yet: when first, and when last.
stirred: ?struct { first: Io.Timestamp, last: Io.Timestamp },
looked: Io.Timestamp,

/// How long a `wait` that has no time left still looks at files.
const slice: Io.Duration = .fromMilliseconds(5);

/// Starts watching `roots` (copied): files, directories, or what is not there yet. The strings
/// in `options` are not copied.
pub fn init(gpa: Allocator, io: Io, roots: []const []const u8, options: Options) Error!Tree {
    const now: Io.Timestamp = .now(io, .awake);
    var tree: Tree = .{
        .gpa = gpa,
        .options = options,
        .roots = &.{},
        .files = .{ .gpa = gpa, .ignore = options.ignore },
        .sum = 0,
        .watcher = try .init(gpa, io, &.{}, .{}),
        .shape = 0,
        .native = false,
        // kqueue says of a directory only which names are in it.
        .with_files = builtin.os.tag != .linux and builtin.os.tag != .windows,
        .stirred = null,
        .looked = now,
    };
    errdefer tree.deinit(io);
    try tree.setRoots(io, roots);
    return tree;
}

pub fn deinit(tree: *Tree, io: Io) void {
    tree.endLook();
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
    var look: Look = .init(tree.gpa, tree.with_files);
    defer look.deinit();
    while (!try look.advance(io, &tree.files, copy, null)) {}
    try tree.arm(io, &look);
    tree.sum = look.sum;
    // The one under way was at the roots before.
    tree.endLook();
    freeAll(tree.gpa, tree.roots);
    tree.roots = copy;
}

/// Returns true once what is watched has changed since the last time it returned true, or
/// since `init`; false when `timeout` passed first. A change not quiet yet is kept for the next
/// call, so `.zero` asks without waiting: with files to look at, a call takes a few milliseconds
/// (more while it starts to watch directories that are new), and the next goes on from there.
/// Canceled through `io`.
pub fn wait(tree: *Tree, io: Io, timeout: Io.Duration) Error!bool {
    const deadline = Io.Timestamp.now(io, .awake).addDuration(timeout);
    while (true) {
        const now: Io.Timestamp = .now(io, .awake);
        if (tree.looking == null and now.nanoseconds >= tree.nextLook().nanoseconds) {
            tree.stirred = null;
            tree.looked = now;
            tree.looking = .init(tree.gpa, tree.with_files);
        }
        if (tree.looking) |*look| {
            const least = now.addDuration(slice);
            const until = if (least.nanoseconds > deadline.nanoseconds) least else deadline;
            if (!try tree.goOn(io, look, until)) return false;
            const sum = look.sum;
            tree.endLook();
            if (sum != tree.sum) {
                tree.sum = sum;
                return true;
            }
        }
        const until = @min(deadline.nanoseconds, tree.nextLook().nanoseconds);
        const left = until - Io.Timestamp.now(io, .awake).nanoseconds;
        if (try tree.watcher.wait(io, .fromNanoseconds(@max(0, left)))) {
            const at: Io.Timestamp = .now(io, .awake);
            if (tree.stirred) |*s| s.last = at else tree.stirred = .{ .first = at, .last = at };
        }
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds) return false;
    }
}

/// Goes on with `look`, the one under way, until `until`; true when it is done, and what it
/// found is watched. On an error it is begun again by the next `wait`.
fn goOn(tree: *Tree, io: Io, look: *Look, until: Io.Timestamp) Error!bool {
    errdefer {
        tree.endLook();
        const now: Io.Timestamp = .now(io, .awake);
        tree.stirred = .{ .first = now, .last = now };
    }
    if (!try look.advance(io, &tree.files, tree.roots, until)) return false;
    // There may be directories that nobody watches yet, or the kernel gave one up.
    if (look.shape != tree.shape or tree.native != tree.watcher.isNative())
        try tree.arm(io, look);
    return true;
}

fn endLook(tree: *Tree) void {
    if (tree.looking) |*look| look.deinit();
    tree.looking = null;
}

/// When to look at the files again.
fn nextLook(tree: *const Tree) Io.Timestamp {
    const s = tree.stirred orelse return tree.looked.addDuration(tree.options.look_again);
    const quiet = s.last.addDuration(tree.options.quiet);
    const limit = s.first.addDuration(tree.options.quiet_limit);
    return if (quiet.nanoseconds < limit.nanoseconds) quiet else limit;
}

/// Watches what `look` found.
fn arm(tree: *Tree, io: Io, look: *const Look) Error!void {
    const watcher: Watcher = try .init(tree.gpa, io, look.watched.items, .{});
    tree.watcher.deinit(io);
    tree.watcher = watcher;
    tree.shape = look.shape;
    tree.native = watcher.isNative();
    // Without the kernel, each file must be looked at: the next look lists them.
    if (!tree.native) tree.with_files = true;
    // For what changed after the look and before the watcher was there.
    const now: Io.Timestamp = .now(io, .awake);
    tree.stirred = .{ .first = now, .last = now };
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

/// One look at everything, which can be done in parts.
const Look = struct {
    gpa: Allocator,
    /// Holds what `watched` does.
    arena: std.heap.ArenaAllocator,
    /// The roots begun, and the walk of the last one.
    begun: usize = 0,
    entries: ?walk.Walker = null,
    /// What the files hold. The order in which a directory lists them does not matter.
    sum: u64 = 0,
    /// What a watcher needs: the directories, and `with_files` the files too.
    watched: std.ArrayList(Path) = .empty,
    with_files: bool,
    /// Which paths `watched` has, and which directories they were.
    shape: u64 = 0,

    fn init(gpa: Allocator, with_files: bool) Look {
        return .{ .gpa = gpa, .arena = .init(gpa), .with_files = with_files };
    }

    fn deinit(l: *Look) void {
        if (l.entries) |*entries| entries.deinit();
        l.arena.deinit();
        l.* = undefined;
    }

    /// Looks at one thing after another until `until`, if any, but at least at one; true when
    /// it has seen all. `roots` must be the same each time.
    fn advance(
        l: *Look,
        io: Io,
        files: *Files,
        roots: []const []const u8,
        until: ?Io.Timestamp,
    ) Error!bool {
        while (try l.step(io, files, roots)) {
            const end = until orelse continue;
            if (Io.Timestamp.now(io, .awake).nanoseconds >= end.nanoseconds) return false;
        }
        return true;
    }

    /// Looks at one thing; false when there is none left.
    fn step(l: *Look, io: Io, files: *Files, roots: []const []const u8) Error!bool {
        if (l.entries) |*entries| {
            const entry = entries.next() catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => return true, // Removed meanwhile, or not ours to read.
            } orelse {
                entries.deinit();
                l.entries = null;
                return true;
            };
            const path = try std.fs.path.join(l.gpa, &.{ roots[l.begun - 1], entry.path });
            defer l.gpa.free(path);
            if (entry.kind == .directory) {
                l.sum +%= std.hash.Wyhash.hash(1, path);
                try l.watchDir(io, path);
            } else {
                l.sum +%= try files.one(io, path);
                if (l.with_files) try l.watch(path, 0);
            }
            return true;
        }
        if (l.begun == roots.len) return false;
        const root = roots[l.begun];
        l.begun += 1;
        l.entries = files.walker(io, root) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => {
                l.sum +%= try files.one(io, root);
                try l.watch(root, 0);
                return true;
            },
        };
        try l.watchDir(io, root);
        return true;
    }

    /// Watches what is in a directory. One that took the place of another is another.
    fn watchDir(l: *Look, io: Io, path: []const u8) Error!void {
        const inode: u64 = if (Io.Dir.cwd().statFile(io, path, .{})) |stat|
            @truncate(@as(u128, @intCast(stat.inode)))
        else |err| switch (err) {
            error.Canceled => |e| return e,
            else => 0,
        };
        const contents = try std.fs.path.join(l.gpa, &.{ path, "." });
        defer l.gpa.free(contents);
        try l.watch(contents, inode);
    }

    fn watch(l: *Look, path: []const u8, inode: u64) Allocator.Error!void {
        const arena = l.arena.allocator();
        try l.watched.append(arena, .{ .dir = .cwd(), .sub_path = try arena.dupe(u8, path) });
        l.shape +%= std.hash.Wyhash.hash(inode, path);
    }
};

const testing = std.testing;

/// One whole look, and how much there is to watch.
fn lookAt(files: *Files, roots: []const []const u8) !struct { u64, usize } {
    var look: Look = .init(testing.allocator, true);
    defer look.deinit();
    while (!try look.advance(testing.io, files, roots, null)) {}
    return .{ look.sum, look.watched.items.len };
}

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
    const first, const watched = try lookAt(&files, &roots);
    // The root, `src`, `src/a`, and `gone`.
    try testing.expectEqual(4, watched);
    try testing.expectEqual(first, (try lookAt(&files, &roots))[0]);

    // Written again as it was, with another time.
    try tmp.dir.deleteFile(io, "src/a");
    try testing.expect(first != (try lookAt(&files, &roots))[0]);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.git/index", .data = "x" });
    try testing.expectEqual(first, (try lookAt(&files, &roots))[0]);

    const Change = struct { path: []const u8, data: []const u8 };
    var last = first;
    for ([_]Change{
        .{ .path = "src/a", .data = "two" },
        .{ .path = "src/b", .data = "" },
        .{ .path = "gone", .data = "here" },
        .{ .path = "gone", .data = &@as([max_compared + 1]u8, @splat(1)) },
    }) |change| {
        try tmp.dir.writeFile(io, .{ .sub_path = change.path, .data = change.data });
        const now = (try lookAt(&files, &roots))[0];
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
        const before, const watched = try lookAt(&files, &roots);
        try testing.expectEqual(case.watched, watched);
        try tmp.dir.writeFile(io, .{ .sub_path = case.change, .data = "two" });
        try testing.expectEqual(case.seen, before != (try lookAt(&files, &roots))[0]);
    }
    // A `.gitignore` that cannot be read (here for its size) leaves nothing out.
    const large = try tmp.dir.createFile(io, ".gitignore", .{});
    defer large.close(io);
    try large.setLength(io, 32 << 20);
    try testing.expectEqual(9, (try lookAt(&files, &.{root}))[1]);
}

test "a look done in parts finds what one in a single go does" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, "a/b");
    for ([_][]const u8{ "1", "a/2", "a/b/3" }) |path|
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    var files: Files = .{ .gpa = testing.allocator };
    defer files.deinit();
    const roots = [_][]const u8{ root, "termancy-no-such" };
    const sum, const watched = try lookAt(&files, &roots);

    var look: Look = .init(testing.allocator, true);
    defer look.deinit();
    var parts: usize = 1;
    // No time at all: one thing each.
    while (!try look.advance(io, &files, &roots, .zero)) parts += 1;
    try testing.expect(parts > 6);
    try testing.expectEqual(sum, look.sum);
    try testing.expectEqual(watched, look.watched.items.len);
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
    const first = (try lookAt(&files, &roots))[0];
    const file = try tmp.dir.openFile(io, "a", .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, "two", 0);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = written } });
    try testing.expect(first != (try lookAt(&files, &roots))[0]);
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

    var tree: Tree = try .init(testing.allocator, io, &.{root}, .{
        .ignore = .{ .exclude = &.{"node_modules/"}, .hidden = false },
    });
    defer tree.deinit(io);
    {
        // `.zero` does not wait, not even for the files to be quiet.
        var slow: Tree = try .init(testing.allocator, io, &.{root}, .{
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

    // One directory in place of another, under the same name.
    try tmp.dir.deleteTree(io, "new");
    try tmp.dir.createDirPath(io, "new/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "new/deeper/b", .data = "3" });
    try testing.expect(try tree.wait(io, .fromSeconds(20)));
    while (try tree.wait(io, .fromMilliseconds(500))) {}
    try tmp.dir.writeFile(io, .{ .sub_path = "new/deeper/b", .data = "4" });
    try testing.expect(try tree.wait(io, .fromSeconds(20)));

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
