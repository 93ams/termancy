//! A log file that starts anew when it is large or a day (an hour, a week) is over, keeping
//! the last few: an `Io.Writer` for a `log.Logger`, or anything else that writes lines.
//!
//! ```zig
//! var buffer: [4096]u8 = undefined; // longer than the longest line
//! var file = try sys.RotatingFile.open(io, state_dir, "app.log", &buffer, .{
//!     .max_bytes = 10 << 20,
//!     .every = .fromSeconds(24 * 60 * 60),
//! });
//! defer file.close();
//! const logger: sys.log.Logger = .{ .writer = &file.interface, .clock = .{ .io = io } };
//! ```
//!
//! `app.log` is the current file, `app.log.1` the one before it, and so on up to
//! `Options.keep`. Nothing is done but when bytes are written out: a flush (which `Logger`
//! does for each record) takes a lock (`app.log.lock`, a file of its own), opens the file,
//! rotates it if it is time, appends, and closes it again. So:
//!
//! - no line is lost or cut in two by a rotation: one is made only where a line starts, and
//!   what is written goes to whichever file is current;
//! - no file is open while it is renamed, which Windows would refuse;
//! - several processes, or several writers of one, can share the file, and `logrotate`, or
//!   someone deleting it, does no harm. Sharing needs file locks: where the file system has
//!   none (some network ones), only a single writer is safe, for two may write over each
//!   other's lines.
//!
//! When the old files cannot be renamed (on Windows, while another program reads one), the
//! current one keeps growing, and the next try is a minute later.
//!
//! A service started by `sys.service` writes its log this way when it opens
//! `service.logPath` itself, with `Service.log_path` left null: a file that systemd, launchd,
//! or a `.cmd` script writes to for it stays open there, and cannot be rotated.

const std = @import("std");
const Io = std.Io;
const files = @import("../system/files.zig");

const RotatingFile = @This();

interface: Io.Writer,
io: Io,
dir: Io.Dir,
sub_path: []const u8,
options: Options,
lock: Io.File,
/// The last byte written did not end a line.
mid_line: bool = false,
/// After a failed rotation: not before this.
retry_at: ?Io.Timestamp = null,
/// Why the last write failed, after `error.WriteFailed`.
err: ?Error = null,

pub const Options = struct {
    /// Starts a new file rather than let this one grow larger. A single write that is
    /// larger gets a file of its own.
    max_bytes: u64 = 10 << 20,
    /// Starts a new file at the first write of each such span of time, counted from 1970 in
    /// UTC: a day's worth starts at midnight UTC. Longer than 0; null for size alone.
    every: ?Io.Duration = null,
    /// How many old files to keep beside the current one.
    keep: u16 = 5,
    /// Permissions of the files (subject to the umask on POSIX).
    permissions: Io.File.Permissions = files.private_file,
};

pub const OpenError = Io.File.OpenError || error{NameTooLong};
pub const Error = Io.File.OpenError || Io.File.LengthError || Io.File.StatError ||
    Io.File.WritePositionalError || Io.File.LockError;

/// How long after a failed rotation to try again.
const retry_delay: Io.Duration = .fromSeconds(60);

/// Prepares to append to `sub_path` in `dir`, which must exist; both are borrowed. `buffer`
/// should hold the longest line, for lines of several writers not to be mixed up. The result
/// must not be moved once `interface` is in use.
pub fn open(
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    buffer: []u8,
    options: Options,
) OpenError!RotatingFile {
    if (options.every) |span| std.debug.assert(span.nanoseconds > 0);
    var name: [Io.Dir.max_path_bytes]u8 = undefined;
    const lock_path = std.fmt.bufPrint(&name, "{s}.lock", .{sub_path}) catch
        return error.NameTooLong;
    // Room for the numbers, too.
    if (sub_path.len + ".65535".len > name.len) return error.NameTooLong;
    return .{
        .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        .io = io,
        .dir = dir,
        .sub_path = sub_path,
        .options = options,
        .lock = try dir.createFile(io, lock_path, .{
            .truncate = false,
            .permissions = options.permissions,
        }),
    };
}

/// Writes out what is buffered (failures are dropped: `interface.flush` reports them), and
/// lets go of the lock file.
pub fn close(f: *RotatingFile) void {
    f.interface.flush() catch {};
    f.lock.close(f.io);
    f.* = undefined;
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const f: *RotatingFile = @alignCast(@fieldParentPtr("interface", w));
    const n = f.append(w.buffered(), data, splat, Io.Clock.real.now(f.io)) catch |err| {
        f.err = err;
        return error.WriteFailed;
    };
    return w.consume(n);
}

fn append(
    f: *RotatingFile,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
    now: Io.Timestamp,
) Error!usize {
    const io = f.io;
    const len = header.len + Io.Writer.countSplat(data, splat);
    if (len == 0) return 0;
    // Better a line written without the lock than none: some network file systems have no
    // locks, and a single writer needs none (two may lose lines there).
    const locked = if (f.lock.lock(io, .exclusive)) true else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => false,
    };
    defer if (locked) f.lock.unlock(io);
    {
        const file = try f.openCurrent();
        defer file.close(io);
        const end = try file.length(io);
        if (end == 0 or !try f.isDue(file, end, len, now))
            return f.write(file, end, header, data, splat);
        // In the middle of a line: only the rest of it goes here, and the file is rotated
        // at the next write, which the `Io.Writer` makes at once.
        if (f.mid_line) {
            if (std.mem.indexOfScalar(u8, header, '\n')) |i|
                return f.write(file, end, header[0 .. i + 1], &.{""}, 0);
            if (std.mem.indexOfScalar(u8, data[0], '\n')) |i| if (data.len > 1 or splat > 0)
                return f.write(file, end, header, &.{data[0][0 .. i + 1]}, 1);
            return f.write(file, end, header, data, splat);
        }
    }
    // Nothing is open now, as Windows wants it.
    f.retry_at = if (f.rotate()) null else |err| at: {
        if (err == error.Canceled) return error.Canceled;
        break :at now.addDuration(retry_delay);
    };
    const file = try f.openCurrent();
    defer file.close(io);
    return f.write(file, try file.length(io), header, data, splat);
}

fn write(
    f: *RotatingFile,
    file: Io.File,
    end: u64,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
) Error!usize {
    const io = f.io;
    const n = try io.vtable.fileWritePositional(io.userdata, file, header, data, splat, end);
    if (n > 0) f.mid_line = byteAt(header, data, n - 1) != '\n';
    return n;
}

fn openCurrent(f: *RotatingFile) Io.File.OpenError!Io.File {
    return f.dir.createFile(f.io, f.sub_path, .{
        .read = true, // Windows tells the times of a file (`isDue`) only to a reader
        .truncate = false,
        .permissions = f.options.permissions,
    });
}

fn isDue(f: *RotatingFile, file: Io.File, end: u64, len: usize, now: Io.Timestamp) Error!bool {
    if (f.retry_at) |at| if (now.nanoseconds < at.nanoseconds) return false;
    if (end +| len > f.options.max_bytes) return true;
    const span = (f.options.every orelse return false).nanoseconds;
    const written = (try file.stat(f.io)).mtime.nanoseconds;
    return @divFloor(written, span) != @divFloor(now.nanoseconds, span);
}

/// Moves every file up by one, over the oldest, from the top; from a gap down when there is
/// one, so that a rotation that failed halfway costs no old file when it is tried again.
fn rotate(f: *RotatingFile) (Io.Dir.RenameError || Io.Dir.DeleteFileError || Io.Cancelable)!void {
    var from_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var to_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    if (f.options.keep == 0) return f.dir.deleteFile(f.io, f.sub_path);
    var free: u16 = 1;
    while (free < f.options.keep) : (free += 1) {
        _ = f.dir.statFile(f.io, f.numbered(&from_buffer, free), .{}) catch |err| switch (err) {
            error.FileNotFound => break,
            error.Canceled => return error.Canceled,
            else => {},
        };
    }
    while (free > 0) : (free -= 1) {
        const to = f.numbered(&to_buffer, free);
        try f.dir.rename(f.numbered(&from_buffer, free - 1), f.dir, to, f.io);
    }
}

/// The name of the `n`th file; 0 is the current one.
fn numbered(f: *const RotatingFile, buffer: []u8, n: u16) []const u8 {
    if (n == 0) return f.sub_path;
    return std.fmt.bufPrint(buffer, "{s}.{d}", .{ f.sub_path, n }) catch unreachable; // see `open`
}

/// The byte at `index` of `header` and `data`, whose last slice repeats.
fn byteAt(header: []const u8, data: []const []const u8, index: usize) u8 {
    if (index < header.len) return header[index];
    var i = index - header.len;
    for (data[0 .. data.len - 1]) |bytes| {
        if (i < bytes.len) return bytes[i];
        i -= bytes.len;
    }
    const last = data[data.len - 1];
    return last[i % last.len];
}

const testing = std.testing;
const log = @import("log.zig");

fn expectFile(dir: Io.Dir, name: []const u8, wanted: ?[]const u8) !void {
    var buffer: [4096]u8 = undefined;
    const text = dir.readFile(testing.io, name, &buffer) catch |err| {
        if (err == error.FileNotFound and wanted == null) return;
        return err;
    };
    try testing.expectEqualStrings(wanted orelse return error.TestUnexpectedFile, text);
}

test "a new file when the next line would make it too large, and the last ones kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [64]u8 = undefined;
    const options: Options = .{ .max_bytes = 16, .keep = 2 };
    var file: RotatingFile = try .open(testing.io, tmp.dir, "a.log", &buffer, options);
    defer file.close();
    const logger: log.Logger = .{ .writer = &file.interface, .format = .text };
    for ([_][]const u8{ "1", "2", "3", "4", "5", "a longer message than fits", "7" }) |message|
        try logger.log(.info, message, .{}); // "INFO 1\n"
    try expectFile(tmp.dir, "a.log", "INFO 7\n");
    try expectFile(tmp.dir, "a.log.1", "INFO a longer message than fits\n");
    try expectFile(tmp.dir, "a.log.2", "INFO 5\n");
    try expectFile(tmp.dir, "a.log.3", null);
}

test "a file from an earlier run is appended to, and rotated when its day is over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const day: Io.Duration = .fromSeconds(24 * 60 * 60);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.log", .data = "before\n" });
    var buffer: [64]u8 = undefined;
    var file: RotatingFile = try .open(io, tmp.dir, "a.log", &buffer, .{ .every = day });
    defer file.close();
    // The file was written just now.
    const now = Io.Clock.real.now(io);
    _ = try file.append("today\n", &.{""}, 0, (try tmp.dir.statFile(io, "a.log", .{})).mtime);
    try expectFile(tmp.dir, "a.log", "before\ntoday\n");
    _ = try file.append("tomorrow\n", &.{""}, 0, now.addDuration(day));
    try expectFile(tmp.dir, "a.log", "tomorrow\n");
    try expectFile(tmp.dir, "a.log.1", "before\ntoday\n");
}

test "a line written in parts stays in one file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4]u8 = undefined; // shorter than the lines
    const options: Options = .{ .max_bytes = 10 };
    var file: RotatingFile = try .open(testing.io, tmp.dir, "a.log", &buffer, options);
    defer file.close();
    const w = &file.interface;
    for (0..3) |n| {
        for ("0123456789") |c| try w.writeByte(c);
        try w.print("{d}\n", .{n});
        try w.splatByteAll('.', 7);
        try w.writeAll("\n");
        try w.flush();
    }
    try expectFile(tmp.dir, "a.log.5", "01234567890\n");
    try expectFile(tmp.dir, "a.log.4", ".......\n");
    try expectFile(tmp.dir, "a.log.1", "01234567892\n");
    try expectFile(tmp.dir, "a.log", ".......\n");
}

test "a rotation that fails keeps the lines, and the old files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    // A directory that is not empty cannot be replaced by a file.
    try tmp.dir.createDirPath(io, "a.log.2/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.log.1", .data = "old\n" });
    var buffer: [64]u8 = undefined;
    const options: Options = .{ .max_bytes = 4, .keep = 2 };
    var file: RotatingFile = try .open(io, tmp.dir, "a.log", &buffer, options);
    defer file.close();
    const now = Io.Clock.real.now(io);
    for ([_][]const u8{ "one\n", "two\n", "three\n" }) |line|
        _ = try file.append(line, &.{""}, 0, now);
    try expectFile(tmp.dir, "a.log", "one\ntwo\nthree\n");
    try expectFile(tmp.dir, "a.log.1", "old\n");
    // In the way no longer: rotated at the next try, a minute later.
    try tmp.dir.deleteTree(io, "a.log.2");
    _ = try file.append("four\n", &.{""}, 0, now);
    try expectFile(tmp.dir, "a.log", "one\ntwo\nthree\nfour\n");
    _ = try file.append("five\n", &.{""}, 0, now.addDuration(retry_delay));
    try expectFile(tmp.dir, "a.log", "five\n");
    try expectFile(tmp.dir, "a.log.1", "one\ntwo\nthree\nfour\n");
    try expectFile(tmp.dir, "a.log.2", "old\n");
}

test "writers that share a file lose no line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const lines = 100;
    const Task = struct {
        fn run(dir: Io.Dir, id: usize) !void {
            var buffer: [64]u8 = undefined;
            const options: Options = .{ .max_bytes = 512, .keep = 100 };
            var file: RotatingFile = try .open(testing.io, dir, "a.log", &buffer, options);
            defer file.close();
            for (0..lines) |n| {
                try file.interface.print("{d} {d}\n", .{ id, n });
                try file.interface.flush();
            }
        }
    };
    var tasks: [4]Io.Future(@typeInfo(@TypeOf(Task.run)).@"fn".return_type.?) = undefined;
    for (&tasks, 0..) |*task, id| task.* = io.async(Task.run, .{ tmp.dir, id });
    var failed: ?anyerror = null;
    for (&tasks) |*task| task.await(io) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
    // From the oldest file on, each writer's lines in order.
    var next: [tasks.len]usize = @splat(0);
    var n: u16 = 101;
    while (n > 0) {
        n -= 1;
        var name_buffer: [16]u8 = undefined;
        const name = if (n == 0) "a.log" else try std.fmt.bufPrint(&name_buffer, "a.log.{d}", .{n});
        var buffer: [4096]u8 = undefined;
        const text = tmp.dir.readFile(io, name, &buffer) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try testing.expect(text.len <= 512);
        var it = std.mem.tokenizeScalar(u8, text, '\n');
        while (it.next()) |line| {
            const space = std.mem.indexOfScalar(u8, line, ' ').?;
            const id = try std.fmt.parseInt(usize, line[0..space], 10);
            try testing.expectEqual(next[id], try std.fmt.parseInt(usize, line[space + 1 ..], 10));
            next[id] += 1;
        }
    }
    for (next) |count| try testing.expectEqual(lines, count);
}
