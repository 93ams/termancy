//! Files a program keeps for itself: atomic writes, advisory lock files, and a small
//! private state store.
//!
//! - `writeAtomic` writes to an unnamed or temporary file and renames it over the target,
//!   so readers see the old contents or the new, never a torn mix; with `sync` (the
//!   default) it also syncs the directory, so a write that returned survives a crash.
//! - `replace` does so to a file that is the user's, such as a config file: a symbolic link
//!   to it stays one, and its permissions stay. `hold` keeps other processes that ask too
//!   from changing it between a program's reading and replacing it.
//! - `syncDir` makes the entries of a directory (creations, renames, deletions) durable.
//! - `Lock` is a lock file created exclusively with the owner's PID inside. A lock whose
//!   PID is no longer running is stale and is broken on the next `acquire`, as is one
//!   left empty or unparsable for longer than `Lock.stale_grace`. Advisory: it binds only
//!   processes that use it.
//! - `Store` keeps named blobs in one directory, written atomically, readable only by the
//!   user on POSIX (directory `0700`, files `0600`). On Windows the files inherit the
//!   ACL of the directory, which under `%LOCALAPPDATA%` is already private to the user.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const process = @import("process.zig");
const dirs = @import("dirs.zig");

const Permissions = Io.File.Permissions;

/// See `src/replace`, which `cfg`, `cli`, and `tui` use too.
pub const replace = @import("replace").file;
pub const Replacing = @import("replace").Replacing;
pub const hold = @import("replace").hold;
const has_modes = @hasDecl(Permissions, "fromMode");

/// `0600` on POSIX: read and write for the owner only. The default elsewhere.
pub const private_file: Permissions = if (has_modes) .fromMode(0o600) else .default_file;

/// `0700` on POSIX: the owner only. The default elsewhere.
pub const private_dir: Permissions = if (has_modes) .fromMode(0o700) else .default_dir;

/// The most bytes `readPrivate` takes.
pub const max_private = 64 << 10;

/// The bytes of `path`, a private key or another secret; wipe them once used. As OpenSSH does, a file of this user's that others may read is refused: they may have the key already.
/// (Someone else's, such as a secret mounted for a service, is not for this user to protect.)
pub fn readPrivate(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
) (error{ReadableByOthers} || Io.Dir.ReadFileAllocError)![]u8 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    if (comptime has_modes) {
        const mode = (file.stat(io) catch return error.Unexpected).permissions.toMode();
        if (mode & 0o077 != 0 and isOurs(file)) return error.ReadableByOthers;
    }
    // Whole at once: a list that grew would leave copies behind.
    const room = try gpa.alloc(u8, max_private + 1);
    defer gpa.free(room);
    var reader = file.readerStreaming(io, &.{});
    const len = reader.interface.readSliceShort(room) catch return reader.err.?;
    defer std.crypto.secureZero(u8, room[0..len]);
    if (len > max_private) return error.StreamTooLong;
    return gpa.dupe(u8, room[0..len]);
}

/// Whether the file is this user's; true if that cannot be told.
fn isOurs(file: Io.File) bool {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .UID = true };
        const rc = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, mask, &st);
        return linux.errno(rc) != .SUCCESS or st.uid == linux.geteuid();
    }
    if (comptime builtin.os.tag.isDarwin()) {
        var st: std.c.Stat = undefined;
        return std.c.fstat(file.handle, &st) != 0 or st.uid == std.c.geteuid();
    }
    return true;
}

test readPrivate {
    if (!has_modes) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "k", .data = "key" });
    try tmp.dir.setFilePermissions(testing.io, "k", .fromMode(0o640), .{});
    // Some file systems keep no modes (drvfs), and take every file for readable by all.
    const mode = (try tmp.dir.statFile(testing.io, "k", .{})).permissions.toMode() & 0o777;
    if (mode != 0o640) return error.SkipZigTest;
    const refused = readPrivate(testing.allocator, testing.io, tmp.dir, "k");
    try testing.expectError(error.ReadableByOthers, refused);
    try tmp.dir.setFilePermissions(testing.io, "k", .fromMode(0o400), .{});
    const text = try readPrivate(testing.allocator, testing.io, tmp.dir, "k");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("key", text);
}

/// Options for `writeAtomic`.
pub const WriteOptions = struct {
    /// Permissions of the new file (subject to the umask on POSIX).
    permissions: Permissions = .default_file,
    /// Creates missing parent directories.
    make_path: bool = false,
    /// Flushes the data to the device before the rename, so a crash cannot leave an empty
    /// file under the target name, and the directory after it, so a crash cannot undo a
    /// write that returned (the rename alone may still be in memory).
    sync: bool = true,
};

/// Errors from `writeAtomic`.
pub const AtomicWriteError = Io.Dir.CreateFileAtomicError || Io.File.Writer.Error ||
    Io.File.SyncError || Io.File.Atomic.ReplaceError || SyncDirError;

/// Errors from `create`.
pub const CreateError = Io.Dir.CreateDirPathError || Io.File.OpenError || Io.File.Writer.Error ||
    Io.File.SyncError || SyncDirError;

/// Makes `sub_path` in `dir` with `bytes`; one that exists is kept: `PathAlreadyExists`. On
/// failure what was made is deleted. A file under that name may be seen before all is in it:
/// a rename that replaces nothing is not to be had on every file system (WSL's `/mnt/c`).
pub fn create(
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    bytes: []const u8,
    options: WriteOptions,
) CreateError!void {
    if (options.make_path) if (std.fs.path.dirname(sub_path)) |parent|
        try dir.createDirPath(io, parent);
    const file = try dir.createFile(io, sub_path, .{
        .exclusive = true,
        .permissions = options.permissions,
    });
    {
        errdefer dir.deleteFile(io, sub_path) catch {};
        defer file.close(io); // before the deletion, which Windows needs
        try file.writeStreamingAll(io, bytes);
        if (options.sync) try file.sync(io);
    }
    if (options.sync) try syncDir(io, dir, sub_path);
}

test create {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try create(testing.io, tmp.dir, "a/f", "one", .{ .make_path = true });
    const again = create(testing.io, tmp.dir, "a/f", "two", .{});
    try testing.expectError(error.PathAlreadyExists, again);
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("one", try tmp.dir.readFile(testing.io, "a/f", &buffer));
    var a = try tmp.dir.openDir(testing.io, "a", .{ .iterate = true });
    defer a.close(testing.io);
    var entries = a.iterate();
    var count: usize = 0;
    while (try entries.next(testing.io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

/// Replaces `sub_path` in `dir` with `bytes` atomically: the data goes to a temporary
/// file in the same directory, which is then renamed over the target. On failure the
/// target is untouched and the temporary file is removed.
pub fn writeAtomic(
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    bytes: []const u8,
    options: WriteOptions,
) AtomicWriteError!void {
    var atomic = try dir.createFileAtomic(io, sub_path, .{
        .permissions = options.permissions,
        .make_path = options.make_path,
        .replace = true,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    if (options.sync) try atomic.file.sync(io);
    try atomic.replace(io);
    if (options.sync) try syncDir(io, dir, std.fs.path.dirname(sub_path) orelse ".");
}

/// A directory for a task's files: only this user can enter it, nobody can guess its name, and
/// it goes with all that is in it.
///
/// ```zig
/// const parent = try sys.dirs.tempDir(arena, environ, sys.dirs.native);
/// const temp: sys.files.TempDir = try .make(io, arena, parent, "app-");
/// defer temp.remove(io) catch {};
/// ```
pub const TempDir = struct {
    path: []const u8,

    /// `parent` is made too if it is missing. `path` is in `gpa`, for the caller to free.
    pub fn make(
        io: Io,
        gpa: Allocator,
        parent: []const u8,
        prefix: []const u8,
    ) (Allocator.Error || Io.Dir.CreateDirPathError)!TempDir {
        var random: [8]u8 = undefined;
        io.random(&random);
        const name = std.fmt.bytesToHex(random, .lower);
        const separator = if (std.mem.endsWith(u8, parent, "/")) "" else std.fs.path.sep_str;
        const path = try std.mem.concat(gpa, u8, &.{ parent, separator, prefix, &name });
        errdefer gpa.free(path);
        const cwd = Io.Dir.cwd();
        // Not a path's worth of them: one already there would be somebody else's.
        cwd.createDir(io, path, private_dir) catch |err| {
            if (err != error.FileNotFound) return err;
            try cwd.createDirPath(io, parent);
            try cwd.createDir(io, path, private_dir);
        };
        return .{ .path = path };
    }

    /// Also when the task is canceled.
    pub fn remove(t: TempDir, io: Io) Io.Dir.DeleteTreeError!void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        return Io.Dir.cwd().deleteTree(io, t.path);
    }
};

test TempDir {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    const parent = try std.fs.path.join(gpa, &.{ root, "new" });
    defer gpa.free(parent);
    const temp: TempDir = try .make(testing.io, gpa, parent, "t-");
    defer gpa.free(temp.path);
    var dir = try Io.Dir.cwd().openDir(testing.io, temp.path, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = "f", .data = "x" });
    try temp.remove(testing.io);
    try testing.expectError(error.FileNotFound, tmp.dir.access(
        testing.io,
        temp.path[root.len + 1 ..],
        .{},
    ));
}

/// Errors from `syncDir`.
pub const SyncDirError = Io.File.OpenError || Io.File.SyncError;

/// Flushes the entries of the directory `sub_path` in `dir` (`"."` for `dir` itself):
/// files created, renamed, or deleted in it survive a crash once this returns. `fsync` of
/// a file does not cover the name it was given, so a rename that publishes a file is
/// durable only after this. On Windows a directory cannot be opened for flushing (NTFS
/// journals its changes itself); the errors saying so are ignored there, so the same call
/// works on every OS and under a simulated `Io`.
pub fn syncDir(io: Io, dir: Io.Dir, sub_path: []const u8) SyncDirError!void {
    const handle = dir.openFile(io, sub_path, .{}) catch |err| switch (err) {
        error.IsDir, error.AccessDenied, error.PermissionDenied => {
            if (builtin.os.tag == .windows) return;
            return err;
        },
        else => |e| return e,
    };
    defer handle.close(io);
    handle.sync(io) catch |err| switch (err) {
        error.AccessDenied => if (builtin.os.tag != .windows) return err,
        else => |e| return e,
    };
}

/// An advisory lock held through a lock file containing the owner's PID.
pub const Lock = struct {
    dir: Io.Dir,
    /// Borrowed from the caller; must outlive the lock.
    sub_path: []const u8,
    pid: process.Pid,

    /// Errors from `acquire`.
    pub const AcquireError = error{
        /// Another running process holds the lock (or its file is unreadable).
        Locked,
        /// `sub_path` is too long to derive the name used while breaking a stale lock.
        NameTooLong,
    } || Io.File.OpenError || Io.File.Writer.Error || Io.Dir.RenameError ||
        Io.Dir.DeleteFileError || Io.Dir.ReadFileError || Io.Dir.StatFileError;

    /// How long a lock file may stay empty or without a PID before it counts as abandoned
    /// (a crash between creating it and writing the PID). Measured from its modification
    /// time, so a writer that is merely slow is not robbed.
    pub const stale_grace: Io.Duration = .fromSeconds(5);

    /// Takes the lock at `sub_path` in `dir`, creating the file exclusively with this
    /// process's PID. If the file exists and names a process that is no longer running,
    /// the stale lock is broken once and creation retried. A file without a readable PID
    /// counts as held while it is younger than `stale_grace` (its writer may be between
    /// creating it and writing the PID) and as stale after that.
    pub fn acquire(io: Io, dir: Io.Dir, sub_path: []const u8) AcquireError!Lock {
        const pid = process.currentId();
        for (0..2) |_| {
            if (try createOwned(io, dir, sub_path, pid)) return .{
                .dir = dir,
                .sub_path = sub_path,
                .pid = pid,
            };
            const holder = try owner(io, dir, sub_path);
            if (holder) |h| {
                if (h == pid or process.isAlive(h)) return error.Locked;
            } else if (!try isAbandoned(io, dir, sub_path)) {
                return error.Locked;
            }
            try breakStale(io, dir, sub_path, holder, pid);
        }
        return error.Locked;
    }

    /// Deletes the lock file if it still names this process. Best effort: a lock that was
    /// broken and taken by another process is left alone.
    pub fn release(lock: Lock, io: Io) void {
        const holder = owner(io, lock.dir, lock.sub_path) catch return;
        if (holder != lock.pid) return;
        lock.dir.deleteFile(io, lock.sub_path) catch {};
    }

    /// The PID recorded in the lock file at `sub_path`, or `null` when the file is missing,
    /// empty, or does not hold a PID.
    pub fn owner(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Dir.ReadFileError!?process.Pid {
        var buffer: [32]u8 = undefined;
        const text = dir.readFile(io, sub_path, &buffer) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        };
        return parsePid(text);
    }
};

/// Creates the lock file exclusively. `false` when it already exists.
fn createOwned(io: Io, dir: Io.Dir, sub_path: []const u8, pid: process.Pid) Lock.AcquireError!bool {
    var file = dir.createFile(io, sub_path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return false,
        else => |e| return e,
    };
    defer file.close(io);
    var text: [16]u8 = undefined;
    const line = std.fmt.bufPrint(&text, "{d}\n", .{pid}) catch unreachable; // u32 fits.
    file.writeStreamingAll(io, line) catch |err| {
        dir.deleteFile(io, sub_path) catch {};
        return err;
    };
    return true;
}

/// Whether the PID-less lock file at `sub_path` is older than `Lock.stale_grace`. A file
/// that vanished meanwhile counts as abandoned: the retry then simply creates it.
fn isAbandoned(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Dir.StatFileError!bool {
    const stat = dir.statFile(io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => |e| return e,
    };
    const age = stat.mtime.durationTo(Io.Clock.real.now(io));
    return age.nanoseconds >= Lock.stale_grace.nanoseconds;
}

/// Moves the stale file aside before deleting it, so that a lock freshly taken by another
/// process in the meantime is recognized (its PID differs, or it is a fresh PID-less file)
/// and put back, not deleted. `stale` is null for an abandoned file without a PID.
fn breakStale(
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    stale: ?process.Pid,
    pid: process.Pid,
) Lock.AcquireError!void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const aside = std.fmt.bufPrint(&buffer, "{s}.stale-{d}", .{ sub_path, pid }) catch
        return error.NameTooLong;
    dir.rename(sub_path, dir, aside, io) catch |err| switch (err) {
        error.FileNotFound => return, // Someone else broke it first.
        else => |e| return e,
    };
    const moved = try Lock.owner(io, dir, aside);
    const same = if (stale) |s|
        moved != null and moved.? == s
    else
        moved == null and try isAbandoned(io, dir, aside);
    if (same) return dir.deleteFile(io, aside);
    // A live lock was moved: restore it unless yet another one has appeared.
    if (builtin.os.tag == .windows) {
        dir.renamePreserve(aside, dir, sub_path, io) catch {};
        return error.Locked;
    }
    // Not a rename that preserves: WSL's `/mnt/c` has none, and std takes its answer for a bug.
    dir.hardLink(aside, dir, sub_path, io, .{}) catch |err| if (err != error.PathAlreadyExists) {
        // No links there either. Without a PID its owner has yet to write it, into this file.
        _ = try createOwned(io, dir, sub_path, moved orelse return error.Locked);
    };
    try dir.deleteFile(io, aside);
    return error.Locked;
}

/// The PID of a lock file's line, which `create` ends with a newline. A line without it was
/// cut short (a power loss between the parts of a short write keeps a prefix, `93` of
/// `932`), and its digits would name some other process, perhaps one that never exits:
/// it holds no PID, and is broken once `stale_grace` has passed.
fn parsePid(text: []const u8) ?process.Pid {
    if (text.len == 0 or text[text.len - 1] != '\n') return null;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const pid = std.fmt.parseInt(process.Pid, trimmed, 10) catch return null;
    return if (pid == 0) null else pid;
}

/// Named blobs in one private directory, each written atomically.
pub const Store = struct {
    dir: Io.Dir,

    /// Errors from `open`.
    pub const OpenError = Io.Dir.CreateDirPathOpenError || Io.Dir.SetFilePermissionsError;

    /// Errors from `read`.
    pub const ReadError = error{InvalidName} || Io.Dir.ReadFileAllocError;

    /// Errors from `write`.
    pub const WriteError = error{InvalidName} || AtomicWriteError;

    /// Errors from `delete`.
    pub const DeleteError = error{InvalidName} || Io.Dir.DeleteFileError;

    /// Opens (creating as needed) the store at `sub_path` under `parent`. On POSIX the
    /// directory is set to `0700` even when it already existed.
    pub fn open(io: Io, parent: Io.Dir, sub_path: []const u8) OpenError!Store {
        const dir = try parent.createDirPathOpen(io, sub_path, .{ .permissions = private_dir });
        errdefer dir.close(io);
        // By path: a directory handle opened without iteration may not accept `fchmod`.
        if (has_modes) try parent.setFilePermissions(io, sub_path, private_dir, .{});
        return .{ .dir = dir };
    }

    /// Closes the directory.
    pub fn close(store: Store, io: Io) void {
        store.dir.close(io);
    }

    /// The blob `name`, or `null` if it was never written; `error.StreamTooLong` when it is
    /// longer than `limit` bytes (a blob of exactly `limit` bytes is read). Caller owns the
    /// result.
    pub fn read(
        store: Store,
        io: Io,
        gpa: Allocator,
        name: []const u8,
        limit: Io.Limit,
    ) ReadError!?[]u8 {
        if (!isValidName(name)) return error.InvalidName;
        // `readFileAlloc` fails when the limit is merely reached.
        const read_limit = inclusiveLimit(limit);
        return store.dir.readFileAlloc(io, name, gpa, read_limit) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| e,
        };
    }

    /// Replaces the blob `name` with `bytes`, atomically, readable by the owner only.
    pub fn write(store: Store, io: Io, name: []const u8, bytes: []const u8) WriteError!void {
        if (!isValidName(name)) return error.InvalidName;
        return writeAtomic(io, store.dir, name, bytes, .{ .permissions = private_file });
    }

    /// Removes the blob `name`; a missing blob is not an error.
    pub fn delete(store: Store, io: Io, name: []const u8) DeleteError!void {
        if (!isValidName(name)) return error.InvalidName;
        store.dir.deleteFile(io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }

    /// Whether `name` can name a blob: non-empty, at most 255 bytes, not `.` or `..`,
    /// without `/`, `\`, `:`, or control characters, not a Windows device name (`CON`,
    /// `nul.txt`), and not ending in a dot or a space, so it names a file inside the store
    /// on every OS.
    pub fn isValidName(name: []const u8) bool {
        if (name.len == 0 or name.len > 255) return false;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        for (name) |c| switch (c) {
            '/', '\\', ':', 0...0x1f, 0x7f => return false,
            else => {},
        };
        return !dirs.isWindowsReserved(name);
    }
};

/// `limit` as `readFileAlloc` takes it: that fails when the limit is reached, so a file of
/// exactly `limit` bytes needs one more.
pub fn inclusiveLimit(limit: Io.Limit) Io.Limit {
    const n = limit.toInt() orelse return limit;
    return .limited(n +| 1);
}

/// `base` and `name` joined for showing: with the separator `base` already uses, so a path
/// reads the way it was written (`./termancy.toml`, `C:\x\termancy.toml`). `\` only on Windows
/// and only when `base` has it and no `/`; `/` otherwise. On Windows, the separators
/// inside `name` follow too. An empty `base` gives `name`.
pub fn join(gpa: Allocator, base: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (base.len == 0) return gpa.dupe(u8, name);
    const windows = builtin.os.tag == .windows;
    const sep: u8 = if (windows and std.mem.indexOfScalar(u8, base, '\\') != null and
        std.mem.indexOfScalar(u8, base, '/') == null) '\\' else '/';
    const trimmed = if (base[base.len - 1] == sep) base[0 .. base.len - 1] else base;
    const out = try std.mem.concat(gpa, u8, &.{ trimmed, &.{sep}, name });
    if (windows) for (out[trimmed.len + 1 ..]) |*c| {
        if (c.* == '/' or c.* == '\\') c.* = sep;
    };
    return out;
}

const testing = std.testing;

test "join keeps the separator the base uses" {
    const cases = [_][3][]const u8{
        .{ ".", "termancy.toml", "./termancy.toml" },
        .{ "conf", "shared/base.yaml", "conf/shared/base.yaml" },
        .{ "dir/", "a.md", "dir/a.md" },
        .{ "", "a.md", "a.md" },
        .{ "C:\\x", "termancy.toml", if (builtin.os.tag == .windows) "C:\\x\\termancy.toml" else "C:\\x/termancy.toml" },
        .{ "C:\\x", "docs/b.md", if (builtin.os.tag == .windows) "C:\\x\\docs\\b.md" else "C:\\x/docs/b.md" },
    };
    for (cases) |case| {
        const joined = try join(testing.allocator, case[0], case[1]);
        defer testing.allocator.free(joined);
        try testing.expectEqualStrings(case[2], joined);
    }
}

/// Whether the test directory's file system records POSIX modes (drvfs and FAT do not).
fn honorsModes(dir: Io.Dir) !bool {
    if (!has_modes) return false;
    try dir.writeFile(testing.io, .{ .sub_path = "probe", .data = "" });
    defer dir.deleteFile(testing.io, "probe") catch {};
    try dir.setFilePermissions(testing.io, "probe", .fromMode(0o600), .{});
    const stat = try dir.statFile(testing.io, "probe", .{});
    return stat.permissions.toMode() & 0o777 == 0o600;
}

test "writeAtomic creates and replaces" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAtomic(testing.io, tmp.dir, "a/b.txt", "one", .{ .make_path = true });
    try writeAtomic(testing.io, tmp.dir, "a/b.txt", "two!", .{ .sync = false });
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("two!", try tmp.dir.readFile(testing.io, "a/b.txt", &buffer));
    // Nothing but the target is left behind.
    var sub = try tmp.dir.openDir(testing.io, "a", .{ .iterate = true });
    defer sub.close(testing.io);
    var it = sub.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

test "a failed writeAtomic leaves the target untouched and no temporary file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    // A directory cannot be renamed over: the write succeeds, the rename fails.
    try tmp.dir.createDir(io, "target", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "target/keep", .data = "kept" });
    try testing.expect(std.meta.isError(writeAtomic(io, tmp.dir, "target", "new", .{})));
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("kept", try tmp.dir.readFile(io, "target/keep", &buffer));
    var it = tmp.dir.iterate();
    const only = (try it.next(io)).?;
    try testing.expectEqualStrings("target", only.name);
    try testing.expectEqual(.directory, only.kind);
    try testing.expectEqual(null, try it.next(io));
}

test "writeAtomic into a missing directory fails without make_path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.FileNotFound, writeAtomic(testing.io, tmp.dir, "x/y", "", .{}));
}

test "syncDir: an existing directory syncs on every OS, a missing one is an error" {
    // That a crash keeps the entries is checked under simulated power loss, by TARDIS's
    // suite for termancy; here, that the call works against the real filesystem.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "sub", .default_dir);
    try syncDir(testing.io, tmp.dir, ".");
    try syncDir(testing.io, tmp.dir, "sub");
    try testing.expectError(error.FileNotFound, syncDir(testing.io, tmp.dir, "missing"));
}

test "lock: acquire, contend, release" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try Lock.acquire(testing.io, tmp.dir, "app.lock");
    const holder = (try Lock.owner(testing.io, tmp.dir, "app.lock")).?;
    try testing.expectEqual(process.currentId(), holder);
    try testing.expectError(error.Locked, Lock.acquire(testing.io, tmp.dir, "app.lock"));
    lock.release(testing.io);
    try testing.expectEqual(null, try Lock.owner(testing.io, tmp.dir, "app.lock"));
    const again = try Lock.acquire(testing.io, tmp.dir, "app.lock");
    again.release(testing.io);
}

test "lock: a dead owner's lock is broken" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.lock", .data = "2000000000\n" });
    const lock = try Lock.acquire(testing.io, tmp.dir, "app.lock");
    defer lock.release(testing.io);
    try testing.expectEqual(lock.pid, (try Lock.owner(testing.io, tmp.dir, "app.lock")).?);
    // The stale file moved aside was deleted.
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

test "lock: a live lock moved aside by mistake is put back" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "l", .data = "42\n" });
    // Another process broke the stale lock of 41, and took it, in between.
    const broken = breakStale(testing.io, tmp.dir, "l", 41, 7);
    try testing.expectError(error.Locked, broken);
    try testing.expectEqual(42, try Lock.owner(testing.io, tmp.dir, "l"));
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

test "lock: an empty or unparsable file older than the grace period is stale" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const old: Io.Timestamp = Io.Clock.real.now(io).subDuration(.fromSeconds(60));
    for ([_][]const u8{ "", "pid?" }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "app.lock", .data = data });
        {
            // Through the file: `Dir.setTimestamps` is not implemented for Windows in 0.17.
            const file = try tmp.dir.openFile(io, "app.lock", .{ .mode = .read_write });
            defer file.close(io);
            try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = old } });
        }
        const lock = try Lock.acquire(io, tmp.dir, "app.lock");
        try testing.expectEqual(lock.pid, (try Lock.owner(io, tmp.dir, "app.lock")).?);
        lock.release(io);
    }
    var it = tmp.dir.iterate();
    try testing.expectEqual(null, try it.next(io));
}

test "lock: a live owner or a fresh unreadable file holds the lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "empty.lock", .data = "" });
    try testing.expectError(error.Locked, Lock.acquire(testing.io, tmp.dir, "empty.lock"));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "junk.lock", .data = "pid?" });
    try testing.expectError(error.Locked, Lock.acquire(testing.io, tmp.dir, "junk.lock"));
    if (builtin.os.tag != .windows) {
        // PID 1 (init) is always running.
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "init.lock", .data = "1\n" });
        try testing.expectError(error.Locked, Lock.acquire(testing.io, tmp.dir, "init.lock"));
    }
}

test "lock: releasing a lock taken over by another PID leaves it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try Lock.acquire(testing.io, tmp.dir, "app.lock");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.lock", .data = "1\n" });
    lock.release(testing.io);
    try testing.expectEqual(1, (try Lock.owner(testing.io, tmp.dir, "app.lock")).?);
}

test "parsePid" {
    try testing.expectEqual(42, parsePid(" 42\r\n").?);
    try testing.expectEqual(null, parsePid("0"));
    try testing.expectEqual(null, parsePid("-3"));
    try testing.expectEqual(null, parsePid(""));
    // Cut short by a power loss: no PID, not PID 93.
    try testing.expectEqual(null, parsePid("93"));
    try testing.expectEqual(932, parsePid("932\n").?);
}

test "store round trip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const store = try Store.open(testing.io, tmp.dir, "state/app");
    defer store.close(testing.io);
    try testing.expectEqual(null, try store.read(testing.io, gpa, "token", .unlimited));
    try store.write(testing.io, "token", "secret");
    try store.write(testing.io, "token", "secret-2");
    const data = (try store.read(testing.io, testing.allocator, "token", .unlimited)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("secret-2", data);
    try testing.expectError(
        error.StreamTooLong,
        store.read(testing.io, testing.allocator, "token", .limited(3)),
    );
    // The limit is inclusive: exactly `limit` bytes are read, one more is too long.
    const exact = (try store.read(testing.io, gpa, "token", .limited(data.len))).?;
    defer gpa.free(exact);
    try testing.expectEqualStrings("secret-2", exact);
    try testing.expectError(
        error.StreamTooLong,
        store.read(testing.io, gpa, "token", .limited(data.len - 1)),
    );
    try store.delete(testing.io, "token");
    try store.delete(testing.io, "token");
    try testing.expectEqual(null, try store.read(testing.io, gpa, "token", .unlimited));
}

test "store files are private on POSIX" {
    if (!has_modes) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    if (!try honorsModes(tmp.dir)) return error.SkipZigTest;
    const store = try Store.open(testing.io, tmp.dir, "s");
    defer store.close(testing.io);
    try store.write(testing.io, "blob", "x");
    const file = try store.dir.statFile(testing.io, "blob", .{});
    try testing.expectEqual(0o600, file.permissions.toMode() & 0o777);
    const dir = try tmp.dir.statFile(testing.io, "s", .{});
    try testing.expectEqual(0o700, dir.permissions.toMode() & 0o777);
}

test "store rejects names that would escape it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try Store.open(testing.io, tmp.dir, "s");
    defer store.close(testing.io);
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "c:x", "a\nb", "nul", "CON.json", "x." }) |name| {
        try testing.expect(!Store.isValidName(name));
        try testing.expectError(error.InvalidName, store.write(testing.io, name, ""));
        try testing.expectError(error.InvalidName, store.delete(testing.io, name));
    }
    try testing.expect(Store.isValidName("session.json"));
}
