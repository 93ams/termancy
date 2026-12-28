//! `watch` - waiting until one of a set of files changes, or a timeout passes, with the
//! kernel's notifications where it has them: inotify on Linux, kqueue on macOS and the BSDs,
//! change notifications on Windows. Elsewhere (WASI), on a network file system, or when
//! the kernel refuses, it stats the files every `Options.poll` instead.
//!
//! ```zig
//! const paths = [_]watch.Path{.{ .dir = .cwd(), .sub_path = "app.toml" }};
//! var watcher: watch.Watcher = try .init(io, gpa, &paths, .{});
//! defer watcher.deinit(io);
//! while (true) {
//!     reload();
//!     _ = try watcher.wait(io, .fromSeconds(30)); // true: something changed
//! }
//! ```
//!
//! A watcher watches each file's directory, not the file, so a file an editor replaces by
//! renaming a new one over it, or that is deleted and made again, is still seen. Changes
//! between `init` and a `wait`, or between two waits, are kept for the next wait. `wait`
//! may return true for a change to another file in the same directory (kqueue and Windows
//! do not say which), so read what changed rather than trust it. Keep the timeout as a
//! backstop: a file reached through a symbolic link changes without its directory
//! knowing.
//!
//! Imported by `cfg` (`Watch`), `cli` (`.watch`), `tui` (`sources.follow`), and `sys`
//! (`sys.watch`). `Tree`, for all that is under a directory, is in `Tree.zig`; it alone imports
//! `walk`, besides `std`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const native_os = builtin.os.tag;

/// Everything under some directories, without what git ignores.
pub const Tree = @import("Tree.zig");

/// A file to watch: `sub_path` relative to `dir`. It need not exist yet. `"src/."` is what
/// happens in the directory `src`: files made, removed, and renamed there; their contents
/// too, where the kernel reports a whole directory (Linux and Windows).
pub const Path = struct { dir: Io.Dir, sub_path: []const u8 };

pub const Options = struct {
    /// How often the paths are stat'ed when the kernel cannot report changes.
    poll: Io.Duration = .fromSeconds(1),
    /// Whether to ask the kernel; false always polls.
    native: bool = true,
};

/// What a watcher looks at for one path, and what it saw there last when polling.
const Entry = struct {
    dir: Io.Dir,
    sub_path: []const u8,
    stamp: ?Stamp = null,
};

/// For a failure not passed on: a cancel comes only once, so one among them is asked for
/// again, and the next call that can be canceled is.
fn keepCancel(io: Io, err: anyerror) void {
    if (err == error.Canceled) io.recancel();
}

const Stamp = struct {
    size: u64,
    mtime: i96,
    inode: Io.File.INode,

    fn of(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!?Stamp {
        const stat = dir.statFile(io, sub_path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return null,
        };
        return .{ .size = stat.size, .mtime = stat.mtime.nanoseconds, .inode = stat.inode };
    }

    fn eql(a: ?Stamp, b: ?Stamp) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.size == y.size and x.mtime == y.mtime and x.inode == y.inode;
    }
};

/// The kernel's side: one per operating system that has one.
const Native = switch (native_os) {
    .linux => Inotify,
    .windows => Windows,
    else => if (native_os.isBSD()) Kqueue else Unsupported,
};

/// How often kqueue's and Windows' queues are looked at.
// shortcut: they are checked every 100 ms between cancelable sleeps, since `std.Io` cannot
// cancel a blocking `kevent` or `WaitForSingleObject`; block on them once it can.
const check_interval: Io.Duration = .fromMilliseconds(100);

/// Waits for changes to a fixed set of paths.
pub const Watcher = struct {
    gpa: Allocator,
    entries: []Entry,
    options: Options,
    /// Null when polling.
    native: ?Native = null,

    /// Starts watching `paths` (copied). Fails only for memory: whatever the kernel
    /// refuses is polled instead.
    pub fn init(
        io: Io,
        gpa: Allocator,
        paths: []const Path,
        options: Options,
    ) Allocator.Error!Watcher {
        const entries = try gpa.alloc(Entry, paths.len);
        var copied: usize = 0;
        errdefer {
            for (entries[0..copied]) |e| gpa.free(e.sub_path);
            gpa.free(entries);
        }
        for (paths, entries) |p, *e| {
            e.* = .{ .dir = p.dir, .sub_path = try gpa.dupe(u8, p.sub_path) };
            copied += 1;
        }
        var w: Watcher = .{ .gpa = gpa, .entries = entries, .options = options };
        if (options.native and Native != Unsupported) {
            w.native = Native.init(io, gpa, entries) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => null,
            };
        }
        if (w.native == null) _ = w.restamp(io) catch |err| keepCancel(io, err);
        return w;
    }

    pub fn deinit(w: *Watcher, io: Io) void {
        if (w.native) |*n| n.deinit(io, w.gpa);
        for (w.entries) |e| w.gpa.free(e.sub_path);
        w.gpa.free(w.entries);
        w.* = undefined;
    }

    /// Whether the kernel reports changes; false when the watcher polls.
    pub fn isNative(w: *const Watcher) bool {
        return w.native != null;
    }

    /// Returns true once a watched path (or, see the file's doc, its directory) changed,
    /// false when `timeout` passed first. Canceled through `io`.
    pub fn wait(w: *Watcher, io: Io, timeout: Io.Duration) Io.Cancelable!bool {
        const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = timeout, .clock = .awake });
        while (true) {
            if (w.native) |*n| {
                const changed = n.wait(io, w.entries, deadline) catch |err| switch (err) {
                    error.Canceled => |e| return e,
                    // The kernel stopped reporting: poll from here on.
                    error.Unwatched => {
                        n.deinit(io, w.gpa);
                        w.native = null;
                        _ = try w.restamp(io);
                        return true;
                    },
                };
                return changed;
            }
            if (try w.restamp(io)) return true;
            const left = deadline.durationFromNow(io).raw;
            if (left.nanoseconds <= 0) return false;
            try io.sleep(shorter(left, w.options.poll), .awake);
        }
    }

    /// Stats every path again; true when any differs from the last look.
    fn restamp(w: *Watcher, io: Io) Io.Cancelable!bool {
        var changed = false;
        for (w.entries) |*e| {
            const now = try Stamp.of(io, e.dir, e.sub_path);
            if (!Stamp.eql(now, e.stamp)) changed = true;
            e.stamp = now;
        }
        return changed;
    }
};

fn shorter(a: Io.Duration, b: Io.Duration) Io.Duration {
    return if (a.nanoseconds < b.nanoseconds) a else b;
}

/// Why the kernel's watch could not be used.
const InitError = error{ OutOfMemory, Unsupported };
const WaitError = error{ Canceled, Unwatched };

const Unsupported = struct {
    fn init(_: Io, _: Allocator, _: []Entry) InitError!Unsupported {
        return error.Unsupported;
    }
    fn deinit(_: *Unsupported, _: Io, _: Allocator) void {}
    fn wait(_: *Unsupported, _: Io, _: []Entry, _: Io.Clock.Timestamp) WaitError!bool {
        return error.Unwatched;
    }
};

/// The directory part of `sub_path`, "." for none.
fn parentOf(sub_path: []const u8) []const u8 {
    return std.fs.path.dirname(sub_path) orelse ".";
}

const Inotify = struct {
    file: Io.File,
    /// The watch descriptor of each entry's directory.
    wds: []i32,

    const linux = std.os.linux;
    const mask = linux.IN.MODIFY | linux.IN.ATTRIB | linux.IN.CLOSE_WRITE | linux.IN.MOVED_FROM |
        linux.IN.MOVED_TO | linux.IN.CREATE | linux.IN.DELETE | linux.IN.DELETE_SELF |
        linux.IN.MOVE_SELF | linux.IN.ONLYDIR;

    fn init(io: Io, gpa: Allocator, entries: []Entry) InitError!Inotify {
        const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        if (linux.errno(rc) != .SUCCESS) return error.Unsupported;
        const fd: i32 = @intCast(rc);
        errdefer _ = linux.close(fd);
        const wds = try gpa.alloc(i32, entries.len);
        errdefer gpa.free(wds);
        for (entries, wds) |e, *wd| {
            const dir = e.dir.realPathFileAlloc(io, parentOf(e.sub_path), gpa) catch |err| {
                keepCancel(io, err);
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
            };
            defer gpa.free(dir);
            if (isNetwork(dir)) return error.Unsupported;
            const added = linux.inotify_add_watch(fd, dir, mask);
            if (linux.errno(added) != .SUCCESS) return error.Unsupported;
            wd.* = @intCast(added);
        }
        return .{ .file = .{ .handle = fd, .flags = .{ .nonblocking = true } }, .wds = wds };
    }

    fn deinit(n: *Inotify, _: Io, gpa: Allocator) void {
        _ = linux.close(n.file.handle);
        gpa.free(n.wds);
    }

    fn wait(n: *Inotify, io: Io, entries: []Entry, deadline: Io.Clock.Timestamp) WaitError!bool {
        var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const len = n.read(io, &buffer, deadline) catch |err| switch (err) {
                error.Canceled => |e| return e,
                // `poll` counts whole milliseconds, and may end a fraction early.
                error.Timeout => if (deadline.durationFromNow(io).raw.nanoseconds > 0)
                    continue
                else
                    return false,
                error.Failed => return error.Unwatched,
            };
            if (try n.matches(buffer[0..len], entries)) return true;
        }
    }

    /// Reads events, blocking until some arrive or `deadline` passes.
    fn read(
        n: *Inotify,
        io: Io,
        buffer: []u8,
        deadline: Io.Clock.Timestamp,
    ) error{ Canceled, Timeout, Failed }!usize {
        var data = [_][]u8{buffer};
        const operation: Io.Operation = .{
            .file_read_streaming = .{ .file = n.file, .data = &data },
        };
        while (true) {
            const result = io.operateTimeout(operation, .{ .deadline = deadline }) catch |err|
                switch (err) {
                    error.Canceled => |e| return e,
                    error.Timeout => return error.Timeout,
                    // shortcut: an `Io` without concurrency reads the queue every 100 ms
                    // between sleeps; fine for the `Io`s this repository uses.
                    error.ConcurrencyUnavailable => return n.readEvery(io, buffer, deadline),
                };
            const len = result.file_read_streaming catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return error.Failed,
            };
            if (len > 0) return len;
        }
    }

    fn readEvery(
        n: *Inotify,
        io: Io,
        buffer: []u8,
        deadline: Io.Clock.Timestamp,
    ) error{ Canceled, Timeout, Failed }!usize {
        while (true) {
            const rc = linux.read(n.file.handle, buffer.ptr, buffer.len);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc > 0) return rc,
                .AGAIN, .INTR => {},
                else => return error.Failed,
            }
            if (try sleepUntil(io, deadline)) return error.Timeout;
        }
    }

    /// Whether `events` touch a watched name, or a watched directory itself.
    fn matches(n: *Inotify, events: []const u8, entries: []Entry) error{Unwatched}!bool {
        var found = false;
        var at: usize = 0;
        while (at + @sizeOf(linux.inotify_event) <= events.len) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(events[at..].ptr));
            at += @sizeOf(linux.inotify_event) + event.len;
            if (event.mask & linux.IN.Q_OVERFLOW != 0) found = true;
            const gone = linux.IN.IGNORED | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;
            for (entries, n.wds) |e, wd| {
                if (wd != event.wd) continue;
                // shortcut: a watched directory that is removed or moved is polled from then
                // on; watch its parent if programs need that to stay native.
                if (event.mask & gone != 0) return error.Unwatched;
                const name = event.getName() orelse continue;
                const wanted = std.fs.path.basename(e.sub_path);
                if (std.mem.eql(u8, name, wanted) or std.mem.eql(u8, wanted, ".")) found = true;
            }
        }
        return found;
    }

    /// Whether `dir` is on a file system whose other clients' changes inotify never sees.
    fn isNetwork(dir: [*:0]const u8) bool {
        if (!@hasField(linux.SYS, "statfs")) return false;
        // `struct statfs` starts with `f_type`, a word, on every architecture Linux has.
        var buffer: [64]usize = undefined;
        const rc = linux.syscall2(.statfs, @intFromPtr(dir), @intFromPtr(&buffer));
        if (linux.errno(rc) != .SUCCESS) return false;
        const magic: u32 = @truncate(buffer[0]);
        return switch (magic) {
            0x6969, // NFS
            0x517B, // SMB
            0xFF534D42, // CIFS
            0xFE534D42, // SMB2
            0x01021997, // 9P, as WSL mounts Windows drives
            0x65735546, // FUSE: sshfs, rclone
            0x00C36400, // Ceph
            0x5346414F, // AFS
            => true,
            else => false,
        };
    }
};

const Kqueue = struct {
    kq: i32,
    /// Each entry's directory, then each entry's file (when it exists), as opened.
    dirs: []Io.Dir,
    files: []?Io.File,

    const c = std.c;
    const fflags = c.NOTE.WRITE | c.NOTE.EXTEND | c.NOTE.ATTRIB | c.NOTE.DELETE | c.NOTE.RENAME;

    fn init(io: Io, gpa: Allocator, entries: []Entry) InitError!Kqueue {
        const kq = c.kqueue();
        if (kq < 0) return error.Unsupported;
        errdefer _ = c.close(kq);
        const dirs = try gpa.alloc(Io.Dir, entries.len);
        errdefer gpa.free(dirs);
        const files = try gpa.alloc(?Io.File, entries.len);
        errdefer gpa.free(files);
        @memset(files, null);
        var opened: usize = 0;
        errdefer for (dirs[0..opened]) |d| d.close(io);
        for (entries, dirs) |e, *d| {
            d.* = e.dir.openDir(io, parentOf(e.sub_path), .{}) catch |err| {
                keepCancel(io, err);
                return error.Unsupported;
            };
            opened += 1;
            if (!register(kq, d.handle)) return error.Unsupported;
        }
        var n: Kqueue = .{ .kq = kq, .dirs = dirs, .files = files };
        n.reopen(io, entries);
        return n;
    }

    fn deinit(n: *Kqueue, io: Io, gpa: Allocator) void {
        for (n.files) |f| if (f) |file| file.close(io);
        for (n.dirs) |d| d.close(io);
        _ = c.close(n.kq);
        gpa.free(n.files);
        gpa.free(n.dirs);
    }

    fn register(kq: i32, fd: c.fd_t) bool {
        const change: c.Kevent = .{
            .ident = @intCast(fd),
            .filter = c.EVFILT.VNODE,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = fflags,
            .data = 0,
            .udata = 0,
        };
        var none: [0]c.Kevent = undefined;
        return c.kevent(kq, (&change)[0..1], 1, &none, 0, null) >= 0;
    }

    /// Opens each file again: after a change, its path may name another file. Closing a
    /// descriptor removes its events from the queue.
    fn reopen(n: *Kqueue, io: Io, entries: []Entry) void {
        for (entries, n.files) |e, *f| {
            if (f.*) |file| file.close(io);
            f.* = e.dir.openFile(io, e.sub_path, .{}) catch |err| none: {
                keepCancel(io, err);
                break :none null;
            };
            if (f.*) |file| if (!register(n.kq, file.handle)) {
                file.close(io);
                f.* = null;
            };
        }
    }

    fn wait(n: *Kqueue, io: Io, entries: []Entry, deadline: Io.Clock.Timestamp) WaitError!bool {
        while (true) {
            var events: [16]c.Kevent = undefined;
            const zero: c.timespec = .{ .sec = 0, .nsec = 0 };
            const got = c.kevent(n.kq, &.{}, 0, &events, events.len, &zero);
            if (got < 0 and c._errno().* != @backingInt(c.E.INTR)) return error.Unwatched;
            if (got > 0) {
                n.reopen(io, entries);
                return true;
            }
            if (try sleepUntil(io, deadline)) return false;
        }
    }
};

/// Sleeps `check_interval`, or until `deadline`; true when the deadline has passed.
fn sleepUntil(io: Io, deadline: Io.Clock.Timestamp) Io.Cancelable!bool {
    const left = deadline.durationFromNow(io).raw;
    if (left.nanoseconds <= 0) return true;
    try io.sleep(shorter(left, check_interval), .awake);
    return false;
}

const Windows = struct {
    /// A change notification per entry's directory.
    handles: []std.os.windows.HANDLE,

    const w = std.os.windows;
    const notify_filter: u32 = 0x1 | 0x2 | 0x4 | 0x8 | 0x10; // names, attributes, size, writes
    extern "kernel32" fn FindFirstChangeNotificationW(
        path: [*:0]const u16,
        subtree: w.BOOL,
        filter: u32,
    ) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn FindNextChangeNotification(handle: w.HANDLE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn FindCloseChangeNotification(handle: w.HANDLE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn WaitForSingleObject(handle: w.HANDLE, ms: u32) callconv(.winapi) u32;

    fn init(io: Io, gpa: Allocator, entries: []Entry) InitError!Windows {
        const handles = try gpa.alloc(w.HANDLE, entries.len);
        errdefer gpa.free(handles);
        var opened: usize = 0;
        errdefer for (handles[0..opened]) |h| {
            _ = FindCloseChangeNotification(h);
        };
        for (entries, handles) |e, *h| {
            // shortcut: network shares are watched like local folders; poll them if their
            // notifications prove unreliable.
            const dir = e.dir.realPathFileAlloc(io, parentOf(e.sub_path), gpa) catch |err| {
                keepCancel(io, err);
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
            };
            defer gpa.free(dir);
            const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, dir) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
            defer gpa.free(wide);
            h.* = FindFirstChangeNotificationW(wide, .FALSE, notify_filter);
            if (h.* == w.INVALID_HANDLE_VALUE) return error.Unsupported;
            opened += 1;
        }
        return .{ .handles = handles };
    }

    fn deinit(n: *Windows, _: Io, gpa: Allocator) void {
        for (n.handles) |h| _ = FindCloseChangeNotification(h);
        gpa.free(n.handles);
    }

    fn wait(n: *Windows, io: Io, _: []Entry, deadline: Io.Clock.Timestamp) WaitError!bool {
        while (true) {
            var changed = false;
            for (n.handles) |h| {
                if (WaitForSingleObject(h, 0) != 0) continue;
                if (FindNextChangeNotification(h) == .FALSE) return error.Unwatched;
                changed = true;
            }
            if (changed) return true;
            if (try sleepUntil(io, deadline)) return false;
        }
    }
};

const testing = std.testing;

/// A watcher over "f" in a new directory, and that directory.
const Fixture = struct {
    tmp: testing.TmpDir,
    watcher: Watcher,

    fn init(options: Options) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "one" });
        const paths = [_]Path{.{ .dir = tmp.dir, .sub_path = "f" }};
        return .{
            .tmp = tmp,
            .watcher = try .init(testing.io, testing.allocator, &paths, options),
        };
    }

    fn deinit(f: *Fixture) void {
        f.watcher.deinit(testing.io);
        f.tmp.cleanup();
    }

    /// Waits for a change; fails when none comes within five seconds.
    fn expectChange(f: *Fixture) !void {
        try testing.expect(try f.watcher.wait(testing.io, .fromSeconds(5)));
    }

    /// Fails when a change is reported within `ms` milliseconds.
    fn expectQuiet(f: *Fixture, ms: i64) !void {
        try testing.expect(!try f.watcher.wait(testing.io, .fromMilliseconds(ms)));
    }
};

fn exercise(options: Options) !void {
    const io = testing.io;
    var f: Fixture = try .init(options);
    defer f.deinit();
    if (options.native and native_os == .linux) try testing.expect(f.watcher.isNative());
    try f.expectQuiet(30);

    try f.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "two!" });
    try f.expectChange();
    try f.expectQuiet(30);

    // An editor's save: a new file renamed over the old one.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "f.tmp", .data = "three" });
    try f.tmp.dir.rename("f.tmp", f.tmp.dir, "f", io);
    try f.expectChange();
    while (try f.watcher.wait(io, .fromMilliseconds(30))) {} // the rename's own events

    try f.tmp.dir.deleteFile(io, "f");
    try f.expectChange();
    try f.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "four" });
    try f.expectChange();
}

test "a native watcher sees writes, a rename over the file, deletion, and recreation" {
    if (native_os != .linux) return error.SkipZigTest; // compile-checked elsewhere
    try exercise(.{});
}

test "a polling watcher sees the same" {
    try exercise(.{ .native = false, .poll = .fromMilliseconds(5) });
}

test "another file in the directory does not wake a Linux watcher" {
    if (native_os != .linux) return error.SkipZigTest;
    var f: Fixture = try .init(.{});
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "other", .data = "x" });
    try f.expectQuiet(50);
}

test "a directory's own path sees files made and removed in it" {
    for ([_]Options{ .{}, .{ .native = false, .poll = .fromMilliseconds(5) } }) |options| {
        if (options.native and native_os != .linux) continue; // compile-checked elsewhere
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "d");
        const paths = [_]Path{.{ .dir = tmp.dir, .sub_path = "d/." }};
        var watcher: Watcher = try .init(io, testing.allocator, &paths, options);
        defer watcher.deinit(io);
        try testing.expectEqual(options.native, watcher.isNative());
        try testing.expect(!try watcher.wait(io, .fromMilliseconds(20)));
        try tmp.dir.writeFile(io, .{ .sub_path = "d/new", .data = "x" });
        try testing.expect(try watcher.wait(io, .fromSeconds(5)));
        while (try watcher.wait(io, .fromMilliseconds(20))) {}
        try tmp.dir.deleteFile(io, "d/new");
        try testing.expect(try watcher.wait(io, .fromSeconds(5)));
    }
}

test "a wait that times out returns false after its timeout" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const start = Io.Clock.awake.now(testing.io);
    try f.expectQuiet(40);
    const took = start.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expect(took.toMilliseconds() >= 40);
}

test "canceling a wait" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const Wait = struct {
        fn run(w: *Watcher) Io.Cancelable!bool {
            return w.wait(testing.io, .fromSeconds(60));
        }
    };
    var future = try testing.io.concurrent(Wait.run, .{&f.watcher});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
}

test "a cancel that comes while a path is looked at is not lost" {
    const Canceling = struct {
        var asked_again: usize = 0;

        fn statFile(
            _: ?*anyopaque,
            _: Io.Dir,
            _: []const u8,
            _: Io.Dir.StatFileOptions,
        ) Io.Dir.StatFileError!Io.File.Stat {
            return error.Canceled;
        }

        fn recancel(_: ?*anyopaque) void {
            asked_again += 1;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.dirStatFile = Canceling.statFile;
    vtable.recancel = Canceling.recancel;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = [_]Path{.{ .dir = tmp.dir, .sub_path = "f" }};
    var w: Watcher = try .init(io, testing.allocator, &paths, .{ .native = false });
    defer w.deinit(io);
    // `init` has no way to say so: the next call is canceled instead.
    try testing.expectEqual(1, Canceling.asked_again);
    try testing.expectError(error.Canceled, w.wait(io, .fromMilliseconds(1)));
}

test "a path that does not exist yet is seen when it is made" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = [_]Path{.{ .dir = tmp.dir, .sub_path = "later" }};
    var w: Watcher = try .init(testing.io, testing.allocator, &paths, .{});
    defer w.deinit(testing.io);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later", .data = "x" });
    try testing.expect(try w.wait(testing.io, .fromSeconds(5)));
}

test "a watched directory that goes away falls back to polling" {
    if (native_os != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "d", .default_dir);
    const paths = [_]Path{.{ .dir = tmp.dir, .sub_path = "d/f" }};
    const options: Options = .{ .poll = .fromMilliseconds(5) };
    var w: Watcher = try .init(testing.io, testing.allocator, &paths, options);
    defer w.deinit(testing.io);
    try testing.expect(w.isNative());
    try tmp.dir.deleteDir(testing.io, "d");
    try testing.expect(try w.wait(testing.io, .fromSeconds(5)));
    try testing.expect(!w.isNative());
    try tmp.dir.createDir(testing.io, "d", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d/f", .data = "x" });
    try testing.expect(try w.wait(testing.io, .fromSeconds(5)));
}

test {
    _ = Tree;
}
