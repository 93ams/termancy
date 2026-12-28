//! Event sources for `Cmd.stream`: a child process's output, a file being followed, a
//! socket. Each is a function a `Model.stream` calls with its sink and `wrap`, which makes
//! the model's message from what the source read; it returns when the source ends, or
//! with `error.Canceled` when the program quits.
//!
//! ```zig
//! pub const Message = union(enum) { output: tui.sources.Output, failed: anyerror };
//!
//! pub fn stream(gpa: Allocator, io: Io, _: u32, _: u64, sink: tui.Sink(Message)) void {
//!     const options: std.process.SpawnOptions = .{ .argv = argv, .stdin = .ignore };
//!     tui.sources.process(Message, gpa, io, options, sink, wrap) catch |err|
//!         if (err != error.Canceled) sink.send(.{ .failed = err }) catch {};
//! }
//! fn wrap(output: tui.sources.Output) Message {
//!     return .{ .output = output };
//! }
//! ```
//!
//! Lines are sent without their newline (or a "\r" before it), allocated with `gpa`: the
//! model frees each one it receives, and `Model.dropped` those it never does. A line
//! longer than 4 KiB arrives in pieces of 4 KiB.
//!
//! `frames` and `socketFrames` are for a binary protocol instead: messages of any bytes, each
//! after its length.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sink = @import("Program.zig").Sink;
const watch = @import("watch");
const proctree = @import("proctree");

/// The longest line sent whole; longer ones arrive in pieces this long.
pub const max_line = 4096;

/// What `process` sends: each line the child writes, then how it ended.
pub const Output = union(enum) {
    /// A line of standard output.
    stdout: []u8,
    /// A line of standard error.
    stderr: []u8,
    /// How the child ended, after its last line.
    exit: std.process.Child.Term,
};

/// Runs a child process with `options` (its standard output and error piped, whatever
/// they say), sending each line it writes to either as it comes, both read concurrently,
/// then its exit. Canceling stops the child: `SIGTERM`, and `SIGKILL` two seconds later if
/// it still runs (at once on Windows).
///
/// Pass `.stdin = .ignore` unless the child should read the terminal the program is
/// reading. Then, unless `options` sets a `pgid`, canceling stops what the child started
/// too, for which on POSIX the child gets a process group of its own: it cannot read
/// `/dev/tty` either (it is stopped until canceled), and Ctrl-Z leaves it running. With
/// `.stdin = .inherit` the child shares the program's group and is stopped alone.
pub fn process(
    comptime App: type,
    gpa: Allocator,
    io: Io,
    options: std.process.SpawnOptions,
    sink: Sink(App),
    comptime wrap: fn (Output) App,
) !void {
    var spawn = options;
    spawn.stdout = .pipe;
    spawn.stderr = .pipe;
    const shares = spawn.stdin == .inherit or spawn.pgid != null;
    var tree: proctree.Tree = try .spawn(io, spawn, if (shares) .child else .tree);
    errdefer tree.stop(io);
    const Errors = Pump(App, wrap, .stderr);
    var errors = try io.concurrent(Errors.run, .{ gpa, io, tree.child.stderr.?, sink });
    defer _ = errors.cancel(io) catch {};
    try Pump(App, wrap, .stdout).run(gpa, io, tree.child.stdout.?, sink);
    try errors.await(io);
    try sink.send(wrap(.{ .exit = try tree.wait(io) }));
}

/// Sends the lines of a child's pipe as `tag`.
fn Pump(
    comptime App: type,
    comptime wrap: fn (Output) App,
    comptime tag: std.meta.Tag(Output),
) type {
    return struct {
        const Error = Io.File.Reader.Error || Allocator.Error;
        fn run(gpa: Allocator, io: Io, file: Io.File, sink: Sink(App)) Error!void {
            var buffer: [max_line]u8 = undefined;
            var reader = file.readerStreaming(io, &buffer);
            lines(App, gpa, &reader.interface, sink, wrapLine) catch |err| switch (err) {
                error.ReadFailed => return reader.err.?,
                error.OutOfMemory => |e| return e,
            };
        }
        fn wrapLine(line: []u8) App {
            return wrap(@unionInit(Output, @tagName(tag), line));
        }
    };
}

/// Sends each line of a TCP or Unix-domain stream until the other end closes it (the last
/// line may lack its newline). The stream stays the caller's to close.
pub fn socket(
    comptime App: type,
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    sink: Sink(App),
    comptime wrap: fn ([]u8) App,
) (Io.net.Stream.Reader.Error || Allocator.Error)!void {
    var buffer: [max_line]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    lines(App, gpa, &reader.interface, sink, wrap) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.OutOfMemory => |e| return e,
    };
}

/// How a stream of `frames` says how long each one is.
pub const Framing = struct {
    /// The unsigned integer before each frame: how many bytes follow it.
    Length: type = u32,
    endian: std.builtin.Endian = .big,
    /// The longest frame taken, in bytes; nothing is allocated for a longer one.
    max: usize = 1 << 20,
};

pub const FramesError = error{
    /// The stream ended within a frame or its length.
    TruncatedFrame,
    /// A frame is longer than `Framing.max`.
    FrameTooLong,
} || Allocator.Error;

/// Sends each length-prefixed frame of a TCP or Unix-domain stream, without its length,
/// until the other end closes it. The stream stays the caller's to close.
///
/// ```zig
/// try tui.sources.socketFrames(Message, gpa, io, stream, .{ .Length = u16 }, sink, wrap);
/// ```
pub fn socketFrames(
    comptime App: type,
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    comptime framing: Framing,
    sink: Sink(App),
    comptime wrap: fn ([]u8) App,
) (Io.net.Stream.Reader.Error || FramesError)!void {
    var buffer: [max_line]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    frames(App, gpa, &reader.interface, framing, sink, wrap) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
}

/// Sends each length-prefixed frame `reader` gives until its end, one of no bytes too. Its
/// buffer must hold a `framing.Length`. `error.ReadFailed` is as for `lines`.
pub fn frames(
    comptime App: type,
    gpa: Allocator,
    reader: *Io.Reader,
    comptime framing: Framing,
    sink: Sink(App),
    comptime wrap: fn ([]u8) App,
) (error{ReadFailed} || FramesError)!void {
    while (true) {
        _ = reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return, // between frames
            error.ReadFailed => |e| return e,
        };
        const length = reader.takeInt(framing.Length, framing.endian) catch |err|
            return truncated(err);
        if (length > framing.max) return error.FrameTooLong;
        const frame = try gpa.alloc(u8, @intCast(length));
        errdefer gpa.free(frame);
        reader.readSliceAll(frame) catch |err| return truncated(err);
        try sink.send(wrap(frame));
    }
}

fn truncated(err: Io.Reader.Error) error{ ReadFailed, TruncatedFrame } {
    return switch (err) {
        error.EndOfStream => error.TruncatedFrame,
        error.ReadFailed => |e| e,
    };
}

/// Sends each line `reader` gives until its end. `error.ReadFailed` leaves the cause in
/// the reader's implementation (`err`, for the `Io` readers).
pub fn lines(
    comptime App: type,
    gpa: Allocator,
    reader: *Io.Reader,
    sink: Sink(App),
    comptime wrap: fn ([]u8) App,
) error{ ReadFailed, OutOfMemory }!void {
    while (true) {
        const line = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            // The buffer is full of one line: send what it holds.
            error.StreamTooLong => full: {
                const piece = reader.buffered();
                reader.toss(piece.len);
                break :full piece;
            },
        } orelse return;
        try sendLine(App, gpa, std.mem.trimEnd(u8, line, "\r"), sink, wrap);
    }
}

/// How `follow` reads.
pub const Follow = struct {
    /// Send the lines already in the file first, rather than only those added.
    existing: bool = false,
    /// Where the kernel cannot report changes to the file's directory (see `watch`), how
    /// long to wait at the end of the file before looking for more: the most a new line
    /// waits, and how often an idle follower stats the file. Where it can, a new line is
    /// read as soon as it is written, and the file is stat'ed every `backstop` besides.
    poll: Io.Duration = .fromMilliseconds(200),
};

/// How often a follower whose directory the kernel watches stats the file anyway. A path
/// that is a symbolic link is polled every `Follow.poll` instead.
pub const backstop: Io.Duration = .fromSeconds(5);

/// Follows the file at `path` in `dir`, as `tail -f` does: sends each line added to it,
/// never returning until canceled. A last line without its newline waits for it. When
/// the file shrinks (truncated), it is read again from the start; when another file takes
/// its path (rotated: moved away, and a new one made), the rest of the old one is read,
/// then the new one from its start. A missing file at the start is
/// `error.FileNotFound`; after a rotation, the follower waits for the new one.
pub fn follow(
    comptime App: type,
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    options: Follow,
    sink: Sink(App),
    comptime wrap: fn ([]u8) App,
) !void {
    var file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const watched = [_]watch.Path{.{ .dir = dir, .sub_path = path }};
    // A symbolic link's target changes without the link's directory knowing: poll it.
    const self = try dir.statFile(io, path, .{ .follow_symlinks = false });
    const native = self.kind != .sym_link;
    const how: watch.Options = .{ .poll = options.poll, .native = native };
    var watcher: watch.Watcher = try .init(gpa, io, &watched, how);
    defer watcher.deinit(io);
    var inode = (try file.stat(io)).inode;
    var offset: u64 = if (options.existing) 0 else try file.length(io);
    var buffer: [max_line]u8 = undefined;
    // The start of a line whose newline has not been written yet.
    var held: usize = 0;
    var rotated = false;
    var before: Before = try .at(io, file, offset);
    while (true) {
        const n = try before.read(io, file, buffer[held..], offset) orelse {
            // Truncated and written past `offset` since: from the start.
            offset = 0;
            held = 0;
            before = .{};
            continue;
        };
        if (n > 0) {
            before.add(buffer[held..][0..n]);
            offset += n;
            held = try sendLines(App, gpa, buffer[0 .. held + n], sink, wrap);
            continue;
        }
        if (rotated) {
            // The old file is read to its end: on to the new one.
            if (held > 0) try sendLine(App, gpa, buffer[0..held], sink, wrap);
            const next = dir.openFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    try idle(io, &watcher);
                    continue;
                },
                else => |e| return e,
            };
            file.close(io);
            file = next;
            inode = (try file.stat(io)).inode;
            offset = 0;
            held = 0;
            before = .{};
            rotated = false;
            continue;
        }
        try idle(io, &watcher);
        const now = dir.statFile(io, path, .{}) catch |err| switch (err) {
            // Moved away, and the new one not made yet.
            error.FileNotFound => {
                rotated = true;
                continue;
            },
            else => |e| return e,
        };
        if (now.inode != inode) {
            rotated = true;
        } else if (now.size < offset) {
            offset = 0;
            held = 0;
            before = .{};
        }
    }
}

/// The bytes before the place a follower reads from. Read again with what follows them, they
/// tell a file that was truncated and has grown past that place from one only added to.
// shortcut: one whose new contents have the same bytes there looks added to.
const Before = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,

    fn at(io: Io, file: Io.File, offset: u64) !Before {
        var b: Before = .{};
        const from = offset -| b.bytes.len;
        b.len = try file.readPositionalAll(io, b.bytes[0..@intCast(offset - from)], from);
        return b;
    }

    /// What `file` has at `offset`, in `into`; null when what is before it has changed.
    fn read(b: *const Before, io: Io, file: Io.File, into: []u8, offset: u64) !?usize {
        if (b.len == 0) return try file.readPositional(io, &.{into}, offset);
        // Two reads: on Windows std fills only the first of several buffers. What is before is
        // read last, so that a file truncated ahead of either read is noticed.
        const n = try file.readPositional(io, &.{into}, offset);
        var again: [64]u8 = undefined;
        const m = try file.readPositionalAll(io, again[0..b.len], offset - b.len);
        if (m < b.len) return 0; // shorter: the caller looks at the size
        return if (std.mem.eql(u8, again[0..b.len], b.bytes[0..b.len])) n else null;
    }

    fn add(b: *Before, new: []const u8) void {
        const last = new[new.len -| b.bytes.len..];
        const keep = @min(b.len, b.bytes.len - last.len);
        std.mem.copyForwards(u8, b.bytes[0..keep], b.bytes[b.len - keep .. b.len]);
        @memcpy(b.bytes[keep..][0..last.len], last);
        b.len = keep + last.len;
    }
};

/// Waits for the followed file's directory to change, or for the time to look anyway.
fn idle(io: Io, watcher: *watch.Watcher) Io.Cancelable!void {
    const timeout = if (watcher.isNative()) backstop else watcher.options.poll;
    _ = try watcher.wait(io, timeout);
}

/// Sends the complete lines in `bytes` and moves what follows the last newline to the
/// front, returning its length; a buffer that is one whole line is sent as it is.
fn sendLines(
    comptime App: type,
    gpa: Allocator,
    bytes: []u8,
    sink: Sink(App),
    comptime wrap: fn ([]u8) App,
) Allocator.Error!usize {
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, start, '\n')) |end| : (start = end + 1) {
        try sendLine(App, gpa, std.mem.trimEnd(u8, bytes[start..end], "\r"), sink, wrap);
    }
    const rest = bytes[start..];
    if (rest.len == max_line) {
        try sendLine(App, gpa, rest, sink, wrap);
        return 0;
    }
    std.mem.copyForwards(u8, bytes[0..rest.len], rest);
    return rest.len;
}

fn sendLine(
    comptime App: type,
    gpa: Allocator,
    text: []const u8,
    sink: Sink(App),
    comptime wrap: fn ([]u8) App,
) Allocator.Error!void {
    const line = try gpa.dupe(u8, text);
    errdefer gpa.free(line);
    try sink.send(wrap(line));
}

const testing = std.testing;
const builtin = @import("builtin");

/// What a source sent, gathered from any thread.
fn Collector(comptime App: type) type {
    return struct {
        items: std.ArrayList(App) = .empty,
        lock: std.atomic.Mutex = .unlocked,

        const Self = @This();

        fn sink(c: *Self) Sink(App) {
            return .{ .context = c, .sendFn = send };
        }

        fn send(context: *anyopaque, msg: App) Allocator.Error!void {
            const c: *Self = @ptrCast(@alignCast(context));
            while (!c.lock.tryLock()) std.atomic.spinLoopHint();
            defer c.lock.unlock();
            try c.items.append(testing.allocator, msg);
        }

        fn count(c: *Self) usize {
            while (!c.lock.tryLock()) std.atomic.spinLoopHint();
            defer c.lock.unlock();
            return c.items.items.len;
        }

        /// Waits up to five seconds for `n` items.
        fn wait(c: *Self, n: usize) !void {
            for (0..5000) |_| {
                if (c.count() >= n) return;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            return error.Timeout;
        }

        fn deinit(c: *Self) void {
            for (c.items.items) |item| switch (@TypeOf(item)) {
                []u8 => testing.allocator.free(item),
                Output => switch (item) {
                    .stdout, .stderr => |line| testing.allocator.free(line),
                    .exit => {},
                },
                else => unreachable,
            };
            c.items.deinit(testing.allocator);
        }
    };
}

fn same(comptime T: type) fn (T) T {
    return struct {
        fn f(x: T) T {
            return x;
        }
    }.f;
}

fn expectLine(expected: []const u8, actual: []u8) !void {
    try testing.expectEqualStrings(expected, actual);
}

test "a process's lines from both pipes, then its exit status" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var c: Collector(Output) = .{};
    defer c.deinit();
    try process(Output, testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "echo one; echo two >&2; printf 'three\\r\\n'; exit 3" },
        .stdin = .ignore,
    }, c.sink(), same(Output));
    const items = c.items.items;
    try testing.expectEqual(4, items.len);
    var out: [2][]const u8 = undefined;
    var n: usize = 0;
    for (items[0..3]) |item| switch (item) {
        .stdout => |line| {
            out[n] = line;
            n += 1;
        },
        .stderr => |line| try testing.expectEqualStrings("two", line),
        .exit => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(2, n);
    try testing.expectEqualStrings("one", out[0]);
    try testing.expectEqualStrings("three", out[1]);
    try testing.expectEqual(std.process.Child.Term{ .exited = 3 }, items[3].exit);
}

test "canceling a process stream kills the child" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var c: Collector(Output) = .{};
    defer c.deinit();
    const Run = struct {
        fn run(sink: Sink(Output)) !void {
            return process(Output, testing.allocator, testing.io, .{
                .argv = &.{ "/bin/sh", "-c", "echo $$; exec sleep 60" },
                .stdin = .ignore,
            }, sink, same(Output));
        }
    };
    var future = try testing.io.concurrent(Run.run, .{c.sink()});
    try c.wait(1);
    const pid = try std.fmt.parseInt(std.posix.pid_t, c.items.items[0].stdout, 10);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    // Killed and reaped: there is no such process any more.
    const probe: std.posix.SIG = @fromBackingInt(@intCast(0));
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, probe));
}

test "canceling a process stream stops what the child started, unless it has the terminal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Run = struct {
        fn run(stdin: std.process.SpawnOptions.StdIo, sink: Sink(Output)) !void {
            return process(Output, testing.allocator, testing.io, .{
                .argv = &.{ "/bin/sh", "-c", "sleep 60 & echo $!; wait" },
                .stdin = stdin,
            }, sink, same(Output));
        }
    };
    for ([_]std.process.SpawnOptions.StdIo{ .ignore, .inherit }) |stdin| {
        var c: Collector(Output) = .{};
        defer c.deinit();
        var future = try testing.io.concurrent(Run.run, .{ stdin, c.sink() });
        defer _ = future.cancel(testing.io) catch {};
        try c.wait(1);
        const pid = try std.fmt.parseInt(std.posix.pid_t, c.items.items[0].stdout, 10);
        try testing.expectError(error.Canceled, future.cancel(testing.io));
        if (stdin == .inherit) {
            // As before; the signal finds it, so it was still there to clean up.
            try std.posix.kill(pid, .KILL);
            continue;
        }
        // Only init reaps it: ended is enough.
        for (0..1000) |_| {
            if (!isRunning(pid)) break;
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        } else return error.StillRunning;
    }
}

/// Whether `pid` still runs: a zombie that no one has reaped yet does not (told apart on
/// Linux only).
fn isRunning(pid: std.posix.pid_t) bool {
    const probe: std.posix.SIG = @fromBackingInt(@intCast(0));
    std.posix.kill(pid, probe) catch return false;
    if (builtin.os.tag != .linux) return true;
    var path_buffer: [32]u8 = undefined;
    var buffer: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{pid}) catch unreachable;
    const stat = Io.Dir.cwd().readFile(testing.io, path, &buffer) catch return false;
    return stat[std.mem.lastIndexOfScalar(u8, stat, ')').? + 2] != 'Z';
}

test "canceling a process that closed its output while it runs kills it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var c: Collector(Output) = .{};
    defer c.deinit();
    const Run = struct {
        fn run(sink: Sink(Output)) !void {
            return process(Output, testing.allocator, testing.io, .{
                .argv = &.{ "/bin/sh", "-c", "echo $$; exec 1>&- 2>&-; exec sleep 60" },
                .stdin = .ignore,
            }, sink, same(Output));
        }
    };
    var future = try testing.io.concurrent(Run.run, .{c.sink()});
    defer _ = future.cancel(testing.io) catch {};
    try c.wait(1);
    try testing.io.sleep(.fromMilliseconds(50), .awake); // waiting for its exit
    const pid = try std.fmt.parseInt(std.posix.pid_t, c.items.items[0].stdout, 10);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    const probe: std.posix.SIG = @fromBackingInt(@intCast(0));
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, probe));
}

test "a socket's lines until the other end closes it" {
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const Serve = struct {
        fn run(server: *Io.net.Server) !void {
            const peer = try server.accept(testing.io);
            defer peer.close(testing.io);
            var buffer: [64]u8 = undefined;
            var w = peer.writer(testing.io, &buffer);
            try w.interface.writeAll("one\ntwo\r\nthree");
            try w.interface.flush();
        }
    };
    var served = try testing.io.concurrent(Serve.run, .{&listener});
    defer served.cancel(testing.io) catch {};
    const to = try Io.net.IpAddress.parse("127.0.0.1", listener.socket.address.getPort());
    const stream = try to.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var c: Collector([]u8) = .{};
    defer c.deinit();
    try socket([]u8, testing.allocator, testing.io, stream, c.sink(), same([]u8));
    try served.await(testing.io);
    try testing.expectEqual(3, c.items.items.len);
    try expectLine("one", c.items.items[0]);
    try expectLine("two", c.items.items[1]);
    try expectLine("three", c.items.items[2]);
}

test "frames: any bytes after their length, and an end within one is an error" {
    const run = struct {
        fn run(bytes: []const u8, comptime framing: Framing, c: *Collector([]u8)) !void {
            var reader: Io.Reader = .fixed(bytes);
            return frames([]u8, testing.allocator, &reader, framing, c.sink(), same([]u8));
        }
    }.run;
    var c: Collector([]u8) = .{};
    defer c.deinit();
    try run("\x00\x00\x00\x03a\nb" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x01\xff", .{}, &c);
    try testing.expectEqual(3, c.items.items.len);
    try expectLine("a\nb", c.items.items[0]);
    try expectLine("", c.items.items[1]);
    try expectLine("\xff", c.items.items[2]);

    const small: Framing = .{ .Length = u16, .endian = .little, .max = 2 };
    var d: Collector([]u8) = .{};
    defer d.deinit();
    try testing.expectError(error.FrameTooLong, run("\x02\x00ok\x03\x00abc", small, &d));
    try testing.expectError(error.TruncatedFrame, run("\x02\x00a", small, &d));
    try testing.expectError(error.TruncatedFrame, run("\x02", small, &d));
    try testing.expectEqual(1, d.items.items.len);
    try expectLine("ok", d.items.items[0]);
    // A length no memory could hold is refused before anything is allocated.
    const wide: Framing = .{ .Length = u64 };
    try testing.expectError(error.FrameTooLong, run("\xff\xff\xff\xff\xff\xff\xff\xff", wide, &d));
}

test "a socket's frames until the other end closes it" {
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    // Longer than the reader's buffer.
    const long: [max_line * 2]u8 = @splat('x');
    const Serve = struct {
        fn run(server: *Io.net.Server, body: []const u8) !void {
            const peer = try server.accept(testing.io);
            defer peer.close(testing.io);
            var buffer: [64]u8 = undefined;
            var w = peer.writer(testing.io, &buffer);
            for ([_][]const u8{ "one", body }) |frame| {
                try w.interface.writeInt(u32, @intCast(frame.len), .big);
                try w.interface.writeAll(frame);
            }
            try w.interface.flush();
        }
    };
    var served = try testing.io.concurrent(Serve.run, .{ &listener, &long });
    defer served.cancel(testing.io) catch {};
    const to = try Io.net.IpAddress.parse("127.0.0.1", listener.socket.address.getPort());
    const stream = try to.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var c: Collector([]u8) = .{};
    defer c.deinit();
    try socketFrames([]u8, testing.allocator, testing.io, stream, .{}, c.sink(), same([]u8));
    try served.await(testing.io);
    try testing.expectEqual(2, c.items.items.len);
    try expectLine("one", c.items.items[0]);
    try expectLine(&long, c.items.items[1]);
}

test "canceling a process whose output is closed, while its errors stay open, kills it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var c: Collector(Output) = .{};
    defer c.deinit();
    const Run = struct {
        fn run(sink: Sink(Output)) !void {
            return process(Output, testing.allocator, testing.io, .{
                .argv = &.{ "/bin/sh", "-c", "exec 1>&-; echo $$ >&2; exec sleep 60" },
                .stdin = .ignore,
            }, sink, same(Output));
        }
    };
    var future = try testing.io.concurrent(Run.run, .{c.sink()});
    try c.wait(1);
    const pid = try std.fmt.parseInt(std.posix.pid_t, c.items.items[0].stderr, 10);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    const probe: std.posix.SIG = @fromBackingInt(@intCast(0));
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, probe));
}

test "canceling a socket stream blocked on a quiet connection" {
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const to = try Io.net.IpAddress.parse("127.0.0.1", listener.socket.address.getPort());
    const stream = try to.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    const peer = try listener.accept(testing.io);
    defer peer.close(testing.io);
    var c: Collector([]u8) = .{};
    defer c.deinit();
    const Run = struct {
        fn run(s: Io.net.Stream, sink: Sink([]u8)) !void {
            return socket([]u8, testing.allocator, testing.io, s, sink, same([]u8));
        }
    };
    var future = try testing.io.concurrent(Run.run, .{ stream, c.sink() });
    var buffer: [16]u8 = undefined;
    var w = peer.writer(testing.io, &buffer);
    try w.interface.writeAll("hello\n");
    try w.interface.flush();
    try c.wait(1);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    try expectLine("hello", c.items.items[0]);
}

test "a line longer than `max_line` arrives in pieces" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var c: Collector(Output) = .{};
    defer c.deinit();
    try process(Output, testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "head -c 5000 /dev/zero | tr '\\0' x" },
        .stdin = .ignore,
    }, c.sink(), same(Output));
    try testing.expectEqual(3, c.items.items.len);
    try testing.expectEqual(max_line, c.items.items[0].stdout.len);
    try testing.expectEqual(5000 - max_line, c.items.items[1].stdout.len);
}

test "following a file: appends, a held partial line, truncation, and rotation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "old\n" });
    var c: Collector([]u8) = .{};
    defer c.deinit();
    const Run = struct {
        fn run(dir: Io.Dir, sink: Sink([]u8)) !void {
            const options: Follow = .{ .existing = true, .poll = .fromMilliseconds(2) };
            const gpa = testing.allocator;
            return follow([]u8, gpa, testing.io, dir, "log", options, sink, same([]u8));
        }
    };
    var future = try io.concurrent(Run.run, .{ tmp.dir, c.sink() });
    defer _ = future.cancel(io) catch {};
    try c.wait(1);
    try append(tmp.dir, "a\nb");
    try c.wait(2);
    try io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectEqual(2, c.count()); // "b" waits for its newline
    try append(tmp.dir, "\n");
    try c.wait(3);
    // Truncated, and shorter than before: read again from the start.
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "c\n" });
    try c.wait(4);
    // Truncated, and at once written past where it was read to.
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "restarted\n" });
    try c.wait(5);
    // As long as it was, with another text.
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "different\n" });
    try c.wait(6);
    // Rotated: the rest of the old file, then the new one.
    try append(tmp.dir, "end\n");
    try tmp.dir.rename("log", tmp.dir, "log.1", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "d\n" });
    try c.wait(8);
    try testing.expectError(error.Canceled, future.cancel(io));
    const want = [_][]const u8{ "old", "a", "b", "c", "restarted", "different", "end", "d" };
    for (want, c.items.items) |expected, actual| try expectLine(expected, actual);
}

test "on Linux a follower reads a new line without waiting out its poll" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "" });
    var c: Collector([]u8) = .{};
    defer c.deinit();
    const Run = struct {
        fn run(dir: Io.Dir, sink: Sink([]u8)) !void {
            const options: Follow = .{ .poll = .fromSeconds(60) };
            const gpa = testing.allocator;
            return follow([]u8, gpa, testing.io, dir, "log", options, sink, same([]u8));
        }
    };
    var future = try io.concurrent(Run.run, .{ tmp.dir, c.sink() });
    defer _ = future.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(20), .awake); // at the end of the file, waiting
    try append(tmp.dir, "now\n");
    try c.wait(1);
    // Rotated: the new file is found as soon as it is made.
    try tmp.dir.rename("log", tmp.dir, "log.1", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "next\n" });
    try c.wait(2);
    try testing.expectError(error.Canceled, future.cancel(io));
    try expectLine("now", c.items.items[0]);
    try expectLine("next", c.items.items[1]);
}

test "a followed symbolic link is polled, so its target's lines arrive" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDir(io, "real", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/app.log", .data = "there\n" });
    try tmp.dir.symLink(io, "real/app.log", "log", .{});
    var c: Collector([]u8) = .{};
    defer c.deinit();
    const Run = struct {
        fn run(dir: Io.Dir, sink: Sink([]u8)) !void {
            // From the start: a line says when the follower is there, however slow the machine.
            const options: Follow = .{ .poll = .fromMilliseconds(2), .existing = true };
            const gpa = testing.allocator;
            return follow([]u8, gpa, testing.io, dir, "log", options, sink, same([]u8));
        }
    };
    var future = try io.concurrent(Run.run, .{ tmp.dir, c.sink() });
    defer _ = future.cancel(io) catch {};
    try c.wait(1);
    const start = Io.Clock.awake.now(io);
    try append(tmp.dir, "via link\n");
    try c.wait(2);
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    try testing.expectError(error.Canceled, future.cancel(io));
    try expectLine("via link", c.items.items[1]);
}

fn append(dir: Io.Dir, bytes: []const u8) !void {
    const file = try dir.openFile(testing.io, "log", .{ .mode = .write_only });
    defer file.close(testing.io);
    try file.writePositionalAll(testing.io, bytes, try file.length(testing.io));
}
