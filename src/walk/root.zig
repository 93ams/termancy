//! `walk` - walking a directory tree the way git sees it: without `.git`, and without what
//! `.gitignore` files ignore.
//!
//! ```zig
//! var walker: sys.walk.Walker = try .init(gpa, io, .cwd(), "src", .{});
//! defer walker.deinit();
//! while (try walker.next()) |entry| {
//!     if (entry.problem) |err| std.log.warn("{s}: {s}", .{ entry.path, @errorName(err) });
//!     if (entry.kind == .file) try index(entry.dir, entry.basename);
//! }
//! ```
//!
//! What applies is what git applies: each directory's `.gitignore`, a deeper one before
//! one above it, up to the root of the repository, also when the walk starts below that;
//! then the repository's `info/exclude`; then the user's own file, if
//! `Options.global_excludes` names it. Nothing in an ignored directory can be included
//! again. A repository inside the tree (a submodule) follows its own rules only. Outside
//! of a repository, the `.gitignore` files of the tree walked count, not those above it.
//!
//! What git tracks although it is ignored is left out all the same: the index is not read.
//! The start itself is walked even if it is ignored.
//!
//! Entries come in the order the directory lists them, a directory before what is in it.
//! No threads: `next` does the reading. One directory is held open per level.
//!
//! Imported by `cli` (`.watch`) and `sys` (`sys.walk`, `sys.gitignore`); it imports only `std`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const Rules = gitignore.Rules;
const Os = std.Target.Os.Tag;

/// The patterns of a `.gitignore` alone: whether they ignore a path.
pub const gitignore = @import("gitignore.zig");

/// What a walk leaves out.
pub const Options = struct {
    /// Patterns of your own, as lines of a `.gitignore` in the start would be, before those of any
    /// file: `&.{ "node_modules/", "/dist/", "*.tmp" }`. What is in a directory left out is not
    /// read. With a `!` in front, what a file ignores is returned all the same.
    exclude: []const []const u8 = &.{},
    /// Apply `.gitignore` files and the repository's `info/exclude`.
    gitignore: bool = true,
    /// More ignore files to read in every directory, in the same format, each before the
    /// ones ahead of it and before the same directory's `.gitignore`: `&.{".ignore"}`.
    ignore_files: []const []const u8 = &.{},
    /// A file of rules for every repository, with the least precedence: git's
    /// `core.excludesFile`, which `globalExcludes` has the default of. Relative to the
    /// current directory. A missing one is no rules.
    global_excludes: ?[]const u8 = null,
    /// Ignore the case of ASCII letters in patterns, as git does by default on Windows and
    /// macOS (`core.ignorecase`).
    ignore_case: bool = ignoresCase(builtin.os.tag),
    /// Names that start with a dot (`.git` is always left out).
    hidden: bool = true,
    /// What to return. Directories left out are still walked, and returned if they cannot
    /// be read.
    kinds: std.EnumSet(Io.File.Kind) = .full,
    /// How far down: 1 is what is in the start itself. Null is no limit.
    max_depth: ?usize = null,
    /// Walk the directories symbolic links lead to, and give each link the kind of what it
    /// leads to. One that leads to a directory the walk is in is not walked, and has
    /// `error.SymLinkLoop` as its `problem`.
    follow_symlinks: bool = false,
};

/// Whether git ignores case by default in a repository made on `os`.
pub fn ignoresCase(os: Os) bool {
    return os == .windows or os.isDarwin();
}

/// Something in the tree. Its slices and `dir` are valid until the next call of `next`,
/// `skip`, or `deinit`.
pub const Entry = struct {
    /// Relative to the start, with `/` between names on every OS.
    path: []const u8,
    /// The end of `path`.
    basename: []const u8,
    /// The open directory it is in: with `basename`, how to open it.
    dir: Io.Dir,
    kind: Io.File.Kind,
    /// 1 for what is in the start itself.
    depth: usize,
    /// Why some or all of what is in this directory is missing, or an ignore file in it
    /// was not applied. The walk goes on.
    problem: ?anyerror = null,
};

/// The largest ignore file read; a larger one is a `problem`.
const max_ignore_file = 16 << 20;

const ReadError = Io.Dir.ReadFileAllocError || Io.Dir.StatFileError;

/// Errors from `Walker.init`.
pub const InitError = Io.Dir.OpenError || ReadError;

/// Errors from `Walker.next`; a directory that cannot be read is an `Entry.problem`,
/// except for the start.
pub const NextError = Allocator.Error || Io.Dir.Iterator.Error;

/// A walk under way.
pub const Walker = struct {
    gpa: Allocator,
    io: Io,
    options: Options,
    /// The directories from the start to the one being read.
    frames: std.ArrayList(Frame) = .empty,
    /// The rules in force, later ones first.
    levels: std.ArrayList(Level) = .empty,
    /// The rules for every repository.
    global: Rules = .empty,
    /// Those of `Options.exclude`.
    excluded: Rules = .empty,
    repository: Repository = .{},
    /// The path of the last entry, from the root of the repository the start is in.
    path: std.ArrayList(u8) = .empty,
    /// The length of the start's own path in `path`, its `/` included.
    start: usize = 0,
    /// Whether the last entry is the directory on top of `frames`.
    entered: bool = false,

    const Frame = struct {
        dir: Io.Dir,
        iterator: Io.Dir.Iterator,
        /// The length of the directory's path in `path`, its `/` included.
        base: usize,
        /// What to go back to when it has been read.
        levels: usize,
        repository: Repository,
    };

    /// One ignore file: its rules, for paths after the first `base` bytes.
    const Level = struct { rules: Rules, base: usize };

    /// Where the repository being walked starts, in `levels` and in `path`.
    const Repository = struct { level: usize = 0, base: usize = 0 };

    /// Starts a walk of `sub_path` (`"."` for `dir` itself) in `dir`. Fails if it, or an
    /// ignore file in or above it, cannot be read. `options`' slices must stay valid.
    pub fn init(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        sub_path: []const u8,
        options: Options,
    ) InitError!Walker {
        var w: Walker = .{ .gpa = gpa, .io = io, .options = options };
        errdefer w.deinit();
        const top = try dir.openDir(io, sub_path, .{ .iterate = true });
        {
            errdefer top.close(io);
            if (options.global_excludes) |file| {
                w.global = try w.read(.cwd(), file, true) orelse .empty;
            }
            if (options.exclude.len > 0) {
                const lines = try std.mem.join(gpa, "\n", options.exclude);
                defer gpa.free(lines);
                w.excluded = try .parse(gpa, lines);
            }
            if (options.gitignore) try w.readAbove(top);
            try w.frames.ensureUnusedCapacity(gpa, 1);
        }
        w.start = w.path.items.len;
        if (try w.enter(top)) |problem| return @as(InitError, @errorCast(problem));
        return w;
    }

    /// Ends the walk, wherever it is.
    pub fn deinit(w: *Walker) void {
        while (w.frames.items.len > 0) w.leave();
        w.dropLevels(0);
        w.levels.deinit(w.gpa);
        w.frames.deinit(w.gpa);
        w.path.deinit(w.gpa);
        w.global.deinit(w.gpa);
        w.excluded.deinit(w.gpa);
        w.* = undefined;
    }

    /// The next entry, or null at the end.
    pub fn next(w: *Walker) NextError!?Entry {
        const io = w.io;
        while (w.frames.items.len > 0) {
            w.entered = false;
            const frame = &w.frames.items[w.frames.items.len - 1];
            w.path.shrinkRetainingCapacity(frame.base);
            const depth = w.frames.items.len;
            const found = frame.iterator.next(io) catch |err| {
                w.leave();
                if (err == error.Canceled or w.frames.items.len == 0) return err;
                w.path.shrinkRetainingCapacity(w.path.items.len - 1);
                return w.entry(depth - 1, .directory, err);
            } orelse {
                w.leave();
                continue;
            };
            if (isDotGit(found.name, w.options.ignore_case)) continue;
            if (!w.options.hidden and found.name[0] == '.') continue;
            try w.path.appendSlice(w.gpa, found.name);
            var kind = found.kind;
            if (kind == .unknown or (kind == .sym_link and w.options.follow_symlinks)) {
                const how: Io.Dir.StatFileOptions = .{
                    .follow_symlinks = w.options.follow_symlinks,
                };
                if (frame.dir.statFile(io, w.basename(), how)) |stat| {
                    kind = stat.kind;
                } else |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    // Gone meanwhile, or a link that leads nowhere: as the directory says.
                    else => {},
                }
            }
            if (w.isIgnored(if (kind == .directory) .directory else .file)) continue;
            var problem: ?anyerror = null;
            if (kind == .directory and depth < w.options.max_depth orelse std.math.maxInt(usize)) {
                problem = w.descend(found.kind == .sym_link) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    else => |e| e,
                };
            }
            if (problem == null and !w.options.kinds.contains(kind)) continue;
            return w.entry(depth, kind, problem);
        }
        return null;
    }

    /// Leaves out what is in the directory `next` just returned. Does nothing after an
    /// entry that is not walked anyway.
    pub fn skip(w: *Walker) void {
        if (w.entered) w.leave();
        w.entered = false;
    }

    /// The entry `path` holds, `depth` levels down.
    fn entry(w: *Walker, depth: usize, kind: Io.File.Kind, problem: ?anyerror) Entry {
        const end = w.path.items.len - @intFromBool(w.entered);
        const path = w.path.items[0..end];
        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
        return .{
            .path = path[w.start..],
            .basename = path[if (slash) |i| i + 1 else 0..],
            .dir = w.frames.items[depth - 1].dir,
            .kind = kind,
            .depth = depth,
            .problem = problem,
        };
    }

    /// The last name in `path`, in the directory on top of `frames`.
    fn basename(w: *const Walker) []const u8 {
        return w.path.items[w.frames.items[w.frames.items.len - 1].base..];
    }

    fn isIgnored(w: *const Walker, kind: gitignore.Kind) bool {
        const case: gitignore.Case = .{ .ignore_case = w.options.ignore_case };
        const path = w.path.items;
        if (w.excluded.verdict(path[w.start..], kind, case)) |v| return v == .ignored;
        var i = w.levels.items.len;
        while (i > w.repository.level) {
            i -= 1;
            const level = &w.levels.items[i];
            if (level.rules.verdict(path[level.base..], kind, case)) |v| return v == .ignored;
        }
        return w.global.verdict(path[w.repository.base..], kind, case) == .ignored;
    }

    /// Opens the directory `path` names, for `next` to read; the problem with its ignore
    /// files, if any.
    fn descend(w: *Walker, is_link: bool) !?anyerror {
        const parent = w.frames.items[w.frames.items.len - 1].dir;
        const dir = try parent.openDir(w.io, w.basename(), .{
            .iterate = true,
            .follow_symlinks = is_link,
        });
        {
            errdefer dir.close(w.io);
            // Only a link can lead back up. A directory whose real path is not to be had is
            // not walked, as it might be one.
            if (is_link and try w.isOpen(dir)) return error.SymLinkLoop;
            try w.frames.ensureUnusedCapacity(w.gpa, 1);
            try w.path.append(w.gpa, '/');
        }
        const problem = try w.enter(dir);
        w.entered = true;
        return problem;
    }

    /// Whether `dir` is one of the directories from the start to here.
    fn isOpen(w: *const Walker, dir: Io.Dir) !bool {
        // Not by inode: std does not say which device it is on.
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const real = buffer[0..try dir.realPath(w.io, &buffer)];
        var other_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        for (w.frames.items) |*frame| {
            const other = other_buffer[0..try frame.dir.realPath(w.io, &other_buffer)];
            if (std.mem.eql(u8, real, other)) return true;
        }
        return false;
    }

    /// Puts `dir`, whose path is in `path`, on top of `frames`, where there must be room,
    /// and reads its ignore files. Takes over `dir`, on errors too.
    fn enter(w: *Walker, dir: Io.Dir) (Allocator.Error || Io.Cancelable)!?anyerror {
        const base = w.path.items.len;
        w.frames.appendAssumeCapacity(.{
            .dir = dir,
            .iterator = dir.iterate(),
            .base = base,
            .levels = w.levels.items.len,
            .repository = w.repository,
        });
        var problem: ?anyerror = null;
        if (w.options.gitignore and w.frames.items.len > 1 and isRepository(w.io, dir)) {
            w.repository = .{ .level = w.levels.items.len, .base = base };
            w.readExclude(dir) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => |e| problem = e,
            };
        }
        w.readIgnoreFiles(dir, base) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| problem = e,
        };
        return problem;
    }

    /// Closes the directory on top of `frames`, and drops its rules.
    fn leave(w: *Walker) void {
        const frame = w.frames.pop().?;
        frame.dir.close(w.io);
        w.dropLevels(frame.levels);
        w.repository = frame.repository;
    }

    fn dropLevels(w: *Walker, len: usize) void {
        while (w.levels.items.len > len) {
            var level = w.levels.pop().?;
            level.rules.deinit(w.gpa);
        }
    }

    /// Finds the repository `top` is in, sets `path` to where in it that is, and reads the
    /// rules above `top`.
    fn readAbove(w: *Walker, top: Io.Dir) InitError!void {
        if (isRepository(w.io, top)) return w.readExclude(top);
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        // Where the OS cannot say, there is nothing above.
        const len = top.realPath(w.io, &buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
        const real = buffer[0..len];
        var root = real;
        while (true) {
            root = root[0..(std.fs.path.dirname(root) orelse return).len];
            var dir = Io.Dir.openDirAbsolute(w.io, root, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            defer dir.close(w.io);
            if (!isRepository(w.io, dir)) continue;
            try w.readExclude(dir);
            try w.readIgnoreFiles(dir, 0);
            var names = std.mem.tokenizeAny(u8, real[root.len..], std.fs.path.sep_str);
            while (names.next()) |name| {
                try w.path.appendSlice(w.gpa, name);
                try w.path.append(w.gpa, '/');
                if (names.peek() == null) return; // `top`, which `enter` reads
                const below = try dir.openDir(w.io, name, .{});
                dir.close(w.io);
                dir = below;
                try w.readIgnoreFiles(dir, w.path.items.len);
            }
        }
    }

    /// Adds the rules of `dir`'s ignore files, whose paths start after `base` bytes.
    fn readIgnoreFiles(w: *Walker, dir: Io.Dir, base: usize) ReadError!void {
        if (w.options.gitignore) try w.addLevel(dir, ".gitignore", base);
        for (w.options.ignore_files) |name| try w.addLevel(dir, name, base);
    }

    fn addLevel(
        w: *Walker,
        dir: Io.Dir,
        name: []const u8,
        base: usize,
    ) ReadError!void {
        var rules = try w.read(dir, name, false) orelse return;
        errdefer rules.deinit(w.gpa);
        try w.levels.append(w.gpa, .{ .rules = rules, .base = base });
    }

    /// The rules in a file; null when there is no such regular file. As git, does not
    /// `follow` a link that is part of the tree.
    fn read(
        w: *Walker,
        dir: Io.Dir,
        sub_path: []const u8,
        follow: bool,
    ) ReadError!?Rules {
        const stat = dir.statFile(w.io, sub_path, .{ .follow_symlinks = follow }) catch |err|
            return switch (err) {
                error.FileNotFound, error.NotDir => null,
                else => |e| e,
            };
        // A pipe would be waited for.
        if (stat.kind != .file) return null;
        const text = dir.readFileAlloc(w.io, sub_path, w.gpa, .limited(max_ignore_file)) catch |err|
            return if (err == error.FileNotFound) null else err;
        errdefer w.gpa.free(text);
        return try .own(w.gpa, text);
    }

    /// Adds the rules in the `info/exclude` of the repository whose root is `root`.
    fn readExclude(w: *Walker, root: Io.Dir) ReadError!void {
        const base = w.path.items.len;
        const stat = root.statFile(w.io, ".git", .{}) catch |err| return switch (err) {
            error.FileNotFound => {},
            else => |e| e,
        };
        if (stat.kind == .directory) return w.addLevel(root, ".git/info/exclude", base);
        // A worktree or a submodule: `gitdir: <path>`, where a worktree's directory names
        // the one it shares with the others.
        const limit: Io.Limit = .limited(Io.Dir.max_path_bytes);
        const link = try root.readFileAlloc(w.io, ".git", w.gpa, limit);
        defer w.gpa.free(link);
        const prefix = "gitdir: ";
        if (!std.mem.startsWith(u8, link, prefix)) return;
        const git_path = std.mem.trimEnd(u8, link[prefix.len..], "\r\n");
        const git_dir = root.openDir(w.io, git_path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return, // git has no repository here either
        };
        defer git_dir.close(w.io);
        const shared = git_dir.readFileAlloc(w.io, "commondir", w.gpa, limit) catch |err| {
            if (err == error.FileNotFound) return w.addLevel(git_dir, "info/exclude", base);
            return err;
        };
        defer w.gpa.free(shared);
        const common_path = std.mem.trimEnd(u8, shared, "\r\n");
        const common = git_dir.openDir(w.io, common_path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
        defer common.close(w.io);
        return w.addLevel(common, "info/exclude", base);
    }
};

fn isDotGit(name: []const u8, ignore_case: bool) bool {
    if (ignore_case) return std.ascii.eqlIgnoreCase(name, ".git");
    return std.mem.eql(u8, name, ".git");
}

/// Whether `dir` is the root of a repository: it holds a `.git`, a directory or, in a
/// worktree or submodule, a file.
fn isRepository(io: Io, dir: Io.Dir) bool {
    _ = dir.statFile(io, ".git", .{}) catch return false;
    return true;
}

/// Where git looks for the user's own ignore file unless `core.excludesFile` says
/// otherwise (`git config --type=path core.excludesFile` asks it):
/// `$XDG_CONFIG_HOME/git/ignore`, or `~/.config/git/ignore`; null when neither variable is
/// set. The file may not exist. The caller owns the path.
pub fn globalExcludes(
    gpa: Allocator,
    environ: *const Environ.Map,
    os: Os,
) Allocator.Error!?[]u8 {
    if (environ.get("XDG_CONFIG_HOME")) |config| if (config.len > 0) {
        return try join(gpa, os, &.{ config, "git", "ignore" });
    };
    // git on Windows sets HOME for itself, from the profile when it is missing.
    const home = environ.get("HOME") orelse
        (if (os == .windows) environ.get("USERPROFILE") else null) orelse return null;
    return try join(gpa, os, &.{ home, ".config", "git", "ignore" });
}

/// A path on `os`, whose first name may end in a separator.
fn join(gpa: Allocator, os: Os, names: []const []const u8) Allocator.Error![]u8 {
    const separators = if (os == .windows) "\\/" else "/";
    const first = std.mem.trimEnd(u8, names[0], separators);
    const rest = try std.mem.join(gpa, separators[0..1], names[1..]);
    defer gpa.free(rest);
    return std.mem.concat(gpa, u8, &.{ first, separators[0..1], rest });
}

const testing = std.testing;

test {
    std.testing.refAllDecls(gitignore);
}

/// The paths a walk gives, sorted, one per line, a directory's with a `/` after it and a
/// problem's name after that; `skipped` is skipped.
fn walked(dir: Io.Dir, sub_path: []const u8, options: Options, skipped: []const u8) ![]u8 {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    var w: Walker = try .init(gpa, testing.io, dir, sub_path, options);
    defer w.deinit();
    while (try w.next()) |entry| {
        try testing.expect(std.mem.endsWith(u8, entry.path, entry.basename));
        const names = std.mem.countScalar(u8, entry.path, '/') + 1;
        try testing.expectEqual(names, entry.depth);
        if (entry.problem == null) {
            _ = try entry.dir.statFile(testing.io, entry.basename, .{ .follow_symlinks = false });
        }
        const slash = if (entry.kind == .directory) "/" else "";
        const problem = if (entry.problem) |err| @errorName(err) else "";
        const parts = [_][]const u8{ entry.path, slash, problem };
        try paths.append(arena, try std.mem.concat(arena, u8, &parts));
        if (std.mem.eql(u8, entry.path, skipped)) w.skip();
    }
    try testing.expectEqual(null, try w.next());
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return std.mem.join(gpa, "\n", paths.items);
}

fn expectWalk(expected: []const u8, dir: Io.Dir, sub_path: []const u8, options: Options) !void {
    const got = try walked(dir, sub_path, options, "");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// Writes `files` (path, content) into `dir`, making their directories.
fn fill(dir: Io.Dir, files: []const [2][]const u8) !void {
    for (files) |file| {
        if (std.fs.path.dirnamePosix(file[0])) |parent| try dir.createDirPath(testing.io, parent);
        try dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
}

/// `.git/HEAD` in every test's tree makes it a repository, so that the `.gitignore` of the
/// directory the tests run in does not count.
const repository = [2][]const u8{ ".git/HEAD", "" };

test "nested .gitignore files, info/exclude, hidden files, depth, kinds, and skip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        repository,
        .{ ".git/info/exclude", "*.tmp\n*.bak\n" },
        .{ ".gitignore", "*.log\n/out/\n!a.bak\n" },
        .{ ".hidden", "" },
        .{ "a.log", "" },
        .{ "a.tmp", "" },
        .{ "a.bak", "" },
        .{ "b.bak", "" },
        .{ "out/.gitignore", "!*\n" },
        .{ "out/x", "" },
        .{ "src/.gitignore", "!keep.log\n/out\n" },
        .{ "src/keep.log", "" },
        .{ "src/other.log", "" },
        .{ "src/out/x", "" },
        .{ "src/lib/out/x", "" },
        .{ "src/lib/keep.log", "" },
    });
    const all =
        \\.gitignore
        \\.hidden
        \\a.bak
        \\src/
        \\src/.gitignore
        \\src/keep.log
        \\src/lib/
        \\src/lib/keep.log
        \\src/lib/out/
        \\src/lib/out/x
    ;
    try expectWalk(all, tmp.dir, ".", .{});
    try expectWalk("a.bak\nsrc/\nsrc/keep.log\nsrc/lib/", tmp.dir, ".", .{
        .hidden = false,
        .max_depth = 2,
    });
    try expectWalk("src/\nsrc/lib/\nsrc/lib/out/", tmp.dir, ".", .{
        .kinds = .initOne(.directory),
    });
    // From inside, the rules above count, and paths are relative to the start.
    try expectWalk("keep.log\nout/\nout/x", tmp.dir, "src/lib", .{});
    // An ignored directory is walked when asked for, by the rules that remain.
    try expectWalk(".gitignore\nx", tmp.dir, "out", .{});

    const got = try walked(tmp.dir, "src", .{}, "lib");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(".gitignore\nkeep.log\nlib/", got);
    // Neither `.gitignore` nor `info/exclude`, but never `.git`.
    const plain = try walked(tmp.dir, ".", .{ .gitignore = false }, "");
    defer testing.allocator.free(plain);
    try testing.expectEqual(19, std.mem.countScalar(u8, plain, '\n') + 1);
    try testing.expect(std.mem.indexOf(u8, plain, ".git/") == null);
}

test "more ignore files, and the user's own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        repository,
        .{ ".gitignore", "a\n" },
        .{ ".ignore", "!a\nb\n" },
        .{ "global", "c\nd\nglobal\n.*ignore\n" },
        .{ ".git/info/exclude", "!d\n" },
        .{ "a", "" },
        .{ "b", "" },
        .{ "c", "" },
        .{ "d", "" },
    });
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const global = buffer[0..try tmp.dir.realPathFile(testing.io, "global", &buffer)];
    try expectWalk("a\nd", tmp.dir, ".", .{
        .ignore_files = &.{".ignore"},
        .global_excludes = global,
    });
    try expectWalk(".gitignore\n.ignore\nb\nc\nd\nglobal", tmp.dir, ".", .{
        .global_excludes = "/termancy-no-such/file",
    });
}

test "patterns of one's own: before every file's, in any repository, from the start on" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        repository,
        .{ ".gitignore", "*.log\n!*.tmp\n" },
        .{ "a/node_modules/x", "" },
        .{ "a/dist/f", "" },
        .{ "a/keep.log", "" },
        .{ "a/other.log", "" },
        .{ "a/b.tmp", "" },
        .{ "dist/x", "" },
        .{ "inner/.git/HEAD", "ref: refs/heads/main\n" },
        .{ "inner/node_modules/x", "" },
        .{ "inner/f", "" },
    });
    const exclude = &.{ "node_modules/", "/dist/", "*.tmp", "!keep.log" };
    const options: Options = .{ .exclude = exclude, .hidden = false, .kinds = .initOne(.file) };
    try expectWalk("a/dist/f\na/keep.log\ninner/f", tmp.dir, ".", options);
    // Relative to the start, not to the repository.
    try expectWalk("keep.log", tmp.dir, "a", options);
}

test "a repository inside another follows its own rules" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        repository,
        .{ ".gitignore", "*.o\n" },
        // A submodule: `.git` is a file.
        .{ "sub/.git", "gitdir: ../.git/modules/sub\n" },
        .{ ".git/modules/sub/info/exclude", "/only.c\n" },
        .{ "sub/a.o", "" },
        .{ "sub/only.c", "" },
        .{ "sub/x/only.c", "" },
        .{ "after/a.o", "" },
        .{ "after/b.c", "" },
    });
    const sub = "a.o\nx/\nx/only.c";
    try expectWalk(sub, tmp.dir, "sub", .{});
    try expectWalk("only.c", tmp.dir, "sub/x", .{});
    try expectWalk(
        ".gitignore\nafter/\nafter/b.c\nsub/\nsub/a.o\nsub/x/\nsub/x/only.c",
        tmp.dir,
        ".",
        .{},
    );
}

test "a worktree finds info/exclude in the repository it shares" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        .{ "main/.git/info/exclude", "/no\n" },
        .{ "main/.git/worktrees/w/commondir", "../..\n" },
        .{ "w/.git", "gitdir: ../main/.git/worktrees/w\n" },
        .{ "w/no", "" },
        .{ "w/yes", "" },
        // One git would not open: no rules from there, and no failure.
        .{ "gone/.git", "gitdir: ../nowhere\n" },
        .{ "gone/no", "" },
    });
    try expectWalk("yes", tmp.dir, "w", .{});
    try expectWalk("no", tmp.dir, "gone", .{});
}

test "symbolic links: returned, or followed without going round" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        repository,
        .{ ".gitignore", "links/\n" },
        .{ "top/a/file", "" },
        .{ "other/links/x", "" },
    });
    try tmp.dir.symLink(io, "../../top", "top/a/up", .{});
    try tmp.dir.symLink(io, "../other", "top/side", .{});
    try tmp.dir.symLink(io, "nowhere", "top/broken", .{});
    try tmp.dir.symLink(io, "a/file", "top/file", .{});
    // Only a directory matches `links/`, and unfollowed this is none.
    try tmp.dir.symLink(io, "a", "top/links", .{});
    try expectWalk("a/\na/file\na/up\nbroken\nfile\nlinks\nside", tmp.dir, "top", .{});
    try expectWalk(
        "a/\na/file\na/up/SymLinkLoop\nbroken\nfile\nside/",
        tmp.dir,
        "top",
        .{ .follow_symlinks = true },
    );
    try expectWalk("a/file\na/up/SymLinkLoop\nfile", tmp.dir, "top", .{
        .follow_symlinks = true,
        .kinds = .initOne(.file),
    });
}

test "a directory that cannot be read is reported, and the walk goes on" {
    if (builtin.os.tag == .windows or std.posix.system.geteuid() == 0) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        repository,
        .{ "a/x", "" },
        .{ "b/x", "" },
        .{ "c/.gitignore", "x" },
        .{ "c/x", "" },
    });
    try tmp.dir.setFilePermissions(io, "a", .fromMode(0), .{});
    defer tmp.dir.setFilePermissions(io, "a", .fromMode(0o700), .{}) catch {};
    try tmp.dir.setFilePermissions(io, "c/.gitignore", .fromMode(0), .{});
    try expectWalk(
        "a/AccessDenied\nb/\nb/x\nc/.gitignore\nc/AccessDenied\nc/x",
        tmp.dir,
        ".",
        .{},
    );
    try testing.expectError(error.AccessDenied, walked(tmp.dir, "a", .{}, ""));
    try testing.expectError(error.AccessDenied, walked(tmp.dir, "c", .{}, ""));
    try testing.expectError(error.FileNotFound, walked(tmp.dir, "d", .{}, ""));
}

test "running out of memory anywhere leaks nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fill(tmp.dir, &.{
        repository,
        .{ ".gitignore", "*.o\n" },
        .{ "a/b/.gitignore", "c\n" },
        .{ "a/b/d/e", "" },
    });
    const Run = struct {
        fn run(gpa: Allocator, dir: Io.Dir) !void {
            var w: Walker = try .init(gpa, testing.io, dir, "a", .{ .exclude = &.{"x/"} });
            defer w.deinit();
            while (try w.next()) |_| {}
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{tmp.dir});
}

test globalExcludes {
    const gpa = testing.allocator;
    var environ: Environ.Map = .init(gpa);
    defer environ.deinit();
    try testing.expectEqual(null, try globalExcludes(gpa, &environ, .linux));
    try environ.put("USERPROFILE", "C:\\me");
    try testing.expectEqual(null, try globalExcludes(gpa, &environ, .linux));
    const windows = (try globalExcludes(gpa, &environ, .windows)).?;
    defer gpa.free(windows);
    try testing.expectEqualStrings("C:\\me\\.config\\git\\ignore", windows);
    try environ.put("HOME", "/home/me");
    const home = (try globalExcludes(gpa, &environ, .linux)).?;
    defer gpa.free(home);
    try testing.expectEqualStrings("/home/me/.config/git/ignore", home);
    try environ.put("XDG_CONFIG_HOME", "/x/");
    const xdg = (try globalExcludes(gpa, &environ, .linux)).?;
    defer gpa.free(xdg);
    try testing.expectEqualStrings("/x/git/ignore", xdg);
}

/// What `git ls-files` lists in `dir`, sorted, one per line. git sees nothing of the user's
/// own: neither their configuration nor their environment.
fn listedByGit(home: []const u8, dir: []const u8, args: []const []const u8) ![]u8 {
    const gpa = testing.allocator;
    var environ: Environ.Map = .init(gpa);
    defer environ.deinit();
    const path = try testing.environ.getAlloc(gpa, "PATH");
    defer gpa.free(path);
    try environ.put("PATH", path);
    try environ.put("HOME", home);
    try environ.put("XDG_CONFIG_HOME", home);
    try environ.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try environ.put("GIT_CONFIG_NOSYSTEM", "1");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, args);
    const result = std.process.run(gpa, testing.io, .{
        .argv = argv.items,
        .cwd = .{ .path = dir },
        .environ_map = &environ,
    }) catch |err| return if (err == error.FileNotFound) error.SkipZigTest else err;
    defer gpa.free(result.stderr);
    defer gpa.free(result.stdout);
    if (!result.term.success()) {
        std.debug.print("git: {s}\n", .{result.stderr});
        return error.GitFailed;
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, result.stdout, 0);
    while (it.next()) |name| try names.append(gpa, name);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return std.mem.join(gpa, "\n", names.items);
}

/// Names and pieces of patterns that git and this file could disagree about.
const awkward = [_][]const u8{
    "a",  "b",  "ab",       "abc", "foo",  "Foo",  "a b",   "a ",
    "#a", "!a", "a*",       "[a]", "a\\b", "-",    "]",     "a.b.c",
    "\\", ".a", "\xc3\xa9", "a?",  "a\tb", "\x7f", "foo.o", "a\r",
};
// zig fmt: off
const pieces = [_][]const u8{
    "a", "b", "foo", "Foo", "*", "**", "/", "/", "**/", "/**", "/**/", "?",
    "[ab]", "[!a]", "[^b-z]", "[]a]", "[a-]", "[a", "[[:alpha:]]",
    "[[:upper:]]", "[[:space:]]", "[[:punct:]]", "[[:no:]]", "\\", "\\*",
    "\\ ", " ", "#", "!", ".", "*.o", "\t", "\\!", "\\#", "[\\]]", "[A-F]",
    "***", "\xc3\xa9", "\\/", "\r", "[[:cntrl:]]", "ab", "c", "\x00",
};
// zig fmt: on

test "walks a tree of awkward names and random patterns as git does" {
    // Windows allows few of the names.
    if (builtin.os.tag == .windows or !std.process.can_spawn) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const top_path = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    try tmp.dir.createDir(io, "repo", .default_dir);
    const repo_path = try std.fs.path.join(gpa, &.{ top_path, "repo" });
    defer gpa.free(repo_path);
    var repo = try tmp.dir.openDir(io, "repo", .{});
    defer repo.close(io);
    gpa.free(try listedByGit(top_path, repo_path, &.{ "init", "-q", "." }));

    // Every name as a directory that holds every name, and some more a level down.
    for (awkward, 0..) |name, i| {
        repo.createDir(io, name, .default_dir) catch |err| switch (err) {
            // Where case does not matter to the file system, `Foo` is `foo`.
            error.PathAlreadyExists => continue,
            else => |e| return e,
        };
        var dir = try repo.openDir(io, name, .{});
        defer dir.close(io);
        for (awkward, 0..) |inner, k| {
            if (k == (i + 1) % awkward.len) {
                dir.createDir(io, inner, .default_dir) catch continue;
                var deep = try dir.openDir(io, inner, .{});
                defer deep.close(io);
                for (awkward) |deepest| {
                    try deep.writeFile(io, .{ .sub_path = deepest, .data = "" });
                }
            } else if (k == (i + 2) % awkward.len) {
                dir.symLink(io, "..", inner, .{ .is_directory = true }) catch continue;
            } else dir.writeFile(io, .{ .sub_path = inner, .data = "" }) catch continue;
        }
    }

    var prng: std.Random.DefaultPrng = .init(20);
    const random = prng.random();
    const Place = struct { dir: Io.Dir, name: []const u8 };
    var foo = try repo.openDir(io, "foo", .{});
    defer foo.close(io);
    const places = [_]Place{
        .{ .dir = repo, .name = ".gitignore" },
        .{ .dir = foo, .name = ".gitignore" },
        .{ .dir = repo, .name = ".git/info/exclude" },
        .{ .dir = tmp.dir, .name = "global" },
    };
    const global = try std.fs.path.join(gpa, &.{ top_path, "global" });
    defer gpa.free(global);
    const global_flag = try std.mem.concat(gpa, u8, &.{ "core.excludesFile=", global });
    defer gpa.free(global_flag);
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    for (0..150) |round| {
        text.clearRetainingCapacity();
        for (places, 0..) |place, i| {
            const start = text.written().len;
            // Few patterns at a time, so that a mistake about one is not hidden by others.
            const lines = if (i == 0)
                random.intRangeAtMost(usize, 1, 3)
            else
                random.uintLessThan(usize, 2);
            if (random.uintLessThan(u8, 8) == 0) try text.writer.writeAll("\xef\xbb\xbf");
            for (0..lines) |line| {
                if (line > 0) try text.writer.writeAll(if (random.boolean()) "\n" else "\r\n");
                if (random.uintLessThan(u8, 3) == 0) try text.writer.writeByte('!');
                for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                    try text.writer.writeAll(pieces[random.uintLessThan(usize, pieces.len)]);
                }
            }
            if (random.boolean()) try text.writer.writeByte('\n');
            try place.dir.writeFile(io, .{
                .sub_path = place.name,
                .data = text.written()[start..],
            });
            try text.writer.writeAll("\n---\n");
        }
        const ignore_case = round % 4 == 3;
        const case_flag = if (ignore_case) "core.ignorecase=true" else "core.ignorecase=false";
        // Sometimes from below the root, whose rules still count. Nothing is tracked.
        const inside = round % 5 == 4;
        const cwd = if (inside)
            try std.fs.path.join(gpa, &.{ repo_path, "a" })
        else
            try gpa.dupe(u8, repo_path);
        defer gpa.free(cwd);
        const theirs = try listedByGit(top_path, cwd, &.{
            "-c",       case_flag,  "-c",                 global_flag, "ls-files",
            "--others", "--cached", "--exclude-standard", "-z",
        });
        defer gpa.free(theirs);
        // git lists nothing in an ignored directory; `Walker` walks what it is asked to.
        if (inside and theirs.len == 0) continue;
        const ours = try walked(repo, if (inside) "a" else ".", .{
            .global_excludes = global,
            .ignore_case = ignore_case,
            .kinds = .initMany(&.{ .file, .sym_link }),
        }, "");
        defer gpa.free(ours);
        errdefer std.debug.print("round {d}, {s}: {f}\n", .{
            round, case_flag, std.ascii.hexEscape(text.written(), .lower),
        });
        try testing.expectEqualStrings(theirs, ours);
    }
}
