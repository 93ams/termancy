//! `replace` - changing a file that is its user's, such as a config file or a shell's
//! startup file, without ever leaving half of it: the new contents are written beside it,
//! flushed to the device, and renamed over it. What the user made of the file stays: its
//! permissions, and, when it is a symbolic link (as dotfile managers make them), the link,
//! whose target is what is replaced.
//!
//! ```zig
//! const held = try replace.hold(io, dir, "app.toml");
//! defer if (held) |h| h.close(io);
//! const old = try dir.readFileAlloc(io, "app.toml", gpa, limit);
//! try replace.file(io, dir, "app.toml", try edited(old), .default_file);
//! ```
//!
//! Imported by `cfg`, `cli`, `tui`, and `sys` (`sys.files.replace` and `hold`); it imports
//! only `std`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const Error = Io.Dir.CreateFileAtomicError || Io.File.OpenError ||
    Io.File.Writer.Error || Io.File.SyncError || Io.File.Atomic.ReplaceError;

/// Replaces what `name` in `dir` holds with `bytes`, atomically, keeping its permissions; or
/// creates it, with `permissions` (subject to the umask on POSIX), and its directories.
/// Whatever fails, the old contents are still there. What is no regular file (`/dev/stdout`,
/// a pipe) is written to, not replaced.
pub fn file(
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    bytes: []const u8,
    permissions: Io.File.Permissions,
) Error!void {
    var r: Replacing = undefined;
    try r.start(io, dir, name, permissions, &.{});
    defer r.deinit(io);
    r.writer.interface.writeAll(bytes) catch return r.writer.err.?;
    try r.commit(io);
}

/// `file`, for contents that are made as they are written.
///
/// ```zig
/// var out: replace.Replacing = undefined;
/// try out.start(io, dir, "demo.gif", .default_file, &buffer);
/// defer out.deinit(io); // the old contents stay, unless committed
/// try writeGif(&out.writer.interface);
/// try out.commit(io);
/// ```
pub const Replacing = struct {
    writer: Io.File.Writer,
    /// Null for what is no regular file, which is written to as it is.
    atomic: ?Io.File.Atomic,
    target: [Io.Dir.max_path_bytes]u8,

    /// `name` and `buffer` are used until `deinit`, and `r` must not move until then.
    pub fn start(
        r: *Replacing,
        io: Io,
        dir: Io.Dir,
        name: []const u8,
        permissions: Io.File.Permissions,
        buffer: []u8,
    ) Error!void {
        var target = name;
        var mode = permissions;
        if (dir.statFile(io, name, .{})) |stat| {
            if (stat.kind != .file) {
                r.atomic = null;
                const out = try dir.openFile(io, name, .{ .mode = .write_only });
                r.writer = out.writerStreaming(io, buffer);
                return;
            }
            mode = stat.permissions;
            if (dir.realPathFile(io, name, &r.target)) |n| target = r.target[0..n] else |err| {
                if (err == error.Canceled) return error.Canceled;
            }
        } else |err| if (err == error.Canceled) return error.Canceled;
        r.atomic = try dir.createFileAtomic(io, target, .{
            .permissions = mode,
            .make_path = true,
            .replace = true,
        });
        r.writer = r.atomic.?.file.writerStreaming(io, buffer);
    }

    /// Puts what was written in place of the old contents.
    pub fn commit(r: *Replacing, io: Io) Error!void {
        r.writer.interface.flush() catch return r.writer.err.?;
        const atomic = if (r.atomic) |*a| a else return;
        // Without it a crash soon after may leave the new name with nothing in it.
        try atomic.file.sync(io);
        try atomic.replace(io);
    }

    pub fn deinit(r: *Replacing, io: Io) void {
        if (r.atomic) |*a| a.deinit(io) else r.writer.file.close(io);
        r.* = undefined;
    }
};

/// How often, and how many times, `hold` asks for a file another process holds.
const ask_every: Io.Duration = .fromMilliseconds(10);
const ask_times = 200;

/// Keeps other processes that ask as well from changing `name` between the caller's reading
/// and replacing it, until the file returned is closed. Null, and nothing is held, when there
/// is no such file or no locks (on Windows, where a lock would keep the caller from reading
/// it too), or when another still holds it after two seconds: an edit that may cross another
/// is better than none. An editor asks for nothing, so it is not kept out.
pub fn hold(io: Io, dir: Io.Dir, name: []const u8) Io.Cancelable!?Io.File {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return null;
    for (0..ask_times) |_| {
        const held = dir.openFile(io, name, .{}) catch |err|
            return if (err == error.Canceled) error.Canceled else null;
        if (held.tryLock(io, .exclusive)) |locked| {
            if (locked and try isStill(io, dir, name, held)) return held;
            held.close(io);
            // Replaced while this one waited for the lock: the new file is what to hold.
            if (locked) continue;
        } else |err| {
            held.close(io);
            return if (err == error.Canceled) error.Canceled else null;
        }
        try io.sleep(ask_every, .awake);
    }
    return null;
}

fn isStill(io: Io, dir: Io.Dir, name: []const u8, held: Io.File) Io.Cancelable!bool {
    const now = dir.statFile(io, name, .{}) catch |err|
        return if (err == error.Canceled) error.Canceled else false;
    const mine = held.stat(io) catch |err|
        return if (err == error.Canceled) error.Canceled else false;
    return now.inode == mine.inode;
}

const testing = std.testing;
const has_modes = @hasDecl(Io.File.Permissions, "fromMode");

fn expectText(dir: Io.Dir, name: []const u8, wanted: []const u8) !void {
    const text = try dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(wanted, text);
}

test "a link stays one, and the file keeps its permissions" {
    if (!has_modes) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const private: Io.File.Permissions = .fromMode(0o600);
    try file(io, tmp.dir, "dots/app.toml", "a", private);
    try tmp.dir.symLink(io, "dots/app.toml", "app.toml", .{});
    try file(io, tmp.dir, "app.toml", "b", .default_file);
    const link = try tmp.dir.statFile(io, "app.toml", .{ .follow_symlinks = false });
    try testing.expectEqual(.sym_link, link.kind);
    const stat = try tmp.dir.statFile(io, "dots/app.toml", .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    try expectText(tmp.dir, "dots/app.toml", "b");
}

/// An `Io` whose disk is full, or that notes what is flushed.
const Disk = struct {
    var synced: bool = undefined;
    vtable: Io.VTable,

    fn init(full: bool) Disk {
        var vtable = testing.io.vtable.*;
        vtable.fileSync = sync;
        if (full) vtable.fileSync = fail;
        synced = false;
        return .{ .vtable = vtable };
    }

    fn io(d: *const Disk) Io {
        return .{ .userdata = testing.io.userdata, .vtable = &d.vtable };
    }

    fn sync(_: ?*anyopaque, f: Io.File) Io.File.SyncError!void {
        synced = true;
        return testing.io.vtable.fileSync(testing.io.userdata, f);
    }

    fn fail(_: ?*anyopaque, _: Io.File) Io.File.SyncError!void {
        return error.NoSpaceLeft;
    }
};

test "flushed before it takes the name, and the old contents when that fails" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const good: Disk = .init(false);
    try file(good.io(), tmp.dir, "a", "old", .default_file);
    try testing.expect(Disk.synced);
    const full: Disk = .init(true);
    const failed = file(full.io(), tmp.dir, "a", "new", .default_file);
    try testing.expectError(error.NoSpaceLeft, failed);
    try expectText(tmp.dir, "a", "old");
    // And nothing else is left there.
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

test Replacing {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try file(io, tmp.dir, "f", "old", .default_file);
    for ([_]bool{ false, true }) |is_done| {
        {
            var buffer: [2]u8 = undefined;
            var out: Replacing = undefined;
            try out.start(io, tmp.dir, "f", .default_file, &buffer);
            defer out.deinit(io);
            try out.writer.interface.writeAll("the new");
            if (is_done) try out.commit(io);
        }
        try expectText(tmp.dir, "f", if (is_done) "the new" else "old");
        var it = tmp.dir.iterate();
        _ = try it.next(io);
        try testing.expectEqual(null, try it.next(io));
    }
}

test "what is no regular file is written to" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(testing.io, "/dev/full", "out", .{});
    const written = file(testing.io, tmp.dir, "out", "x", .default_file);
    try testing.expectError(error.NoSpaceLeft, written);
}

test "one that reads, changes, and replaces holds off the next" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(null, try hold(io, tmp.dir, "count"));
    try file(io, tmp.dir, "count", "0", .default_file);
    const Counter = struct {
        fn run(dir: Io.Dir) !void {
            for (0..5) |_| {
                const held = (try hold(testing.io, dir, "count")).?;
                defer held.close(testing.io);
                var buffer: [8]u8 = undefined;
                const text = try dir.readFile(testing.io, "count", &buffer);
                const n = try std.fmt.parseInt(usize, text, 10) + 1;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
                const next = try std.fmt.bufPrint(&buffer, "{d}", .{n});
                try file(testing.io, dir, "count", next, .default_file);
            }
        }
    };
    var tasks: [4]Io.Future(@typeInfo(@TypeOf(Counter.run)).@"fn".return_type.?) = undefined;
    for (&tasks) |*task| task.* = try io.concurrent(Counter.run, .{tmp.dir});
    var failed: ?anyerror = null;
    for (&tasks) |*task| task.await(io) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
    try expectText(tmp.dir, "count", "20");
}
