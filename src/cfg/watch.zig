//! Watching a configuration: reload it when a source changes, decode it again, and report
//! the new value, or why it failed while the last good one stays in force.
//!
//! A plain program runs the loop, which returns when its `Io` cancels it:
//!
//! ```zig
//! var watch: cfg.Watch(app) = .init(gpa, &config, .{});
//! defer watch.deinit();
//! try watch.run(io, .fromSeconds(2), sink); // sink.send(update) for each update
//! ```
//!
//! `run` wakes when the kernel reports a change to a loaded file's directory (see the
//! `watch` module), and every `interval` besides.
//!
//! A tui program runs the same loop in `Model.stream`, with a sink that wraps each update in
//! the model's message (see docs/cfg.md). `poll` is one step of it, for a loop of your own.
//!
//! The watch uses its `Config` and nothing else may meanwhile: in a tui stream, the stream
//! owns it.
//!
//! Memory: a watch keeps the value in force and the one it replaced, however often it
//! reloads. A value is valid until the first `poll` after the one that reported the next
//! value, so that `send` may still use the old one; the last, until `deinit`. Everything
//! else an update holds is valid until the next poll. To keep a value longer, or to hand it to
//! another thread, copy it, or decode one of your own in `send` with `Config.decodeInto`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Config = @import("Config.zig");
const Diagnostic = @import("Diagnostic.zig");
const decoding = @import("decode.zig");
const settings = @import("settings.zig");
const Change = @import("diff.zig").Change;
const fswatch = @import("watch");

/// A watch over `config` for the settings type `X` (or a plain struct).
pub fn Watch(comptime X: type) type {
    return struct {
        const W = @This();
        /// What `X` decodes to.
        pub const Type = settings.Of(X).Type;
        /// Deprecated: use `Type`.
        pub const T = Type;

        /// What a poll found.
        pub const Update = union(enum) {
            /// The first value, or a new one after a change; `changes` says what changed
            /// (none for the first), sorted by key, valid until the next poll: read or
            /// copy it in `send`. `value` is valid until the poll after the next value's.
            value: struct { value: T, changes: []const Change },
            /// The sources changed but did not load or decode. `last` is the value still in
            /// force, null before the first. `diag` is valid until the next poll.
            failed: struct { err: anyerror, diag: Diagnostic, last: ?T },
        };

        config: *Config,
        /// The lists for `errors` and `warnings` hold what the last poll found: each poll
        /// empties them.
        options: decoding.Options,
        /// For the changes a poll reports.
        arena: std.heap.ArenaAllocator,
        /// `last`, and beside it the value before it or the last failed decode, which the
        /// next poll frees.
        values: [2]std.heap.ArenaAllocator,
        current: u1 = 0,
        /// The last value that decoded.
        last: ?T = null,
        decoded: bool = false,
        /// The last failure reported, so the same one is not reported on every poll while a
        /// broken file stays as it is.
        failure: ?u64 = null,

        pub fn init(gpa: Allocator, config: *Config, options: decoding.Options) W {
            return .{
                .config = config,
                .options = options,
                .arena = .init(gpa),
                .values = .{ .init(gpa), .init(gpa) },
            };
        }

        pub fn deinit(w: *W) void {
            for (&w.values) |*value| value.deinit();
            w.arena.deinit();
            w.* = undefined;
        }

        /// The first value, on the first call; after that, reloads when a source changed
        /// and returns the new value, or why it failed. Null when nothing changed, the
        /// change left the effective configuration as it was, or it failed as the last
        /// failure did.
        pub fn poll(w: *W, io: Io) (Allocator.Error || Io.Cancelable)!?Update {
            _ = w.arena.reset(.retain_capacity);
            const a = w.arena.allocator();
            const spare = &w.values[1 - w.current];
            _ = spare.reset(.retain_capacity);
            if (w.options.errors) |list| list.* = .empty;
            if (w.options.warnings) |list| list.* = .empty;
            var diag: Diagnostic = .{};
            var changes: []const Change = &.{};
            if (w.decoded) {
                if (!w.config.changed(io)) return null;
                changes = w.config.reload(io, a, &diag) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    else => {
                        // A source fails with its own error when canceled.
                        try io.checkCancel();
                        return w.failed(err, diag);
                    },
                };
                if (changes.len == 0 and w.failure == null) return null;
            }
            w.decoded = true;
            const into = spare.allocator();
            const value = w.config.decodeInto(into, X, w.options, &diag) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return w.failed(err, diag),
                };
            w.last = value;
            w.current = 1 - w.current;
            w.failure = null;
            return .{ .value = .{ .value = value, .changes = changes } };
        }

        fn failed(w: *W, err: anyerror, diag: Diagnostic) ?Update {
            var hash: std.hash.Wyhash = .init(0);
            hash.update(@errorName(err));
            hash.update(diag.file);
            hash.update(diag.key);
            hash.update(diag.message);
            hash.update(std.mem.asBytes(&diag.line));
            hash.update(std.mem.asBytes(&diag.column));
            const id = hash.final();
            if (w.failure == id) return null;
            w.failure = id;
            return .{ .failed = .{ .err = err, .diag = diag, .last = w.last } };
        }

        /// Polls now, then whenever a loaded file's directory reports a change (`watch`:
        /// inotify, kqueue, or Windows' notifications) and at least every `interval`, for
        /// sources the kernel cannot watch, handing each update to `sink.send(update)`,
        /// until the `Io` cancels it (it then returns) or `send` fails. After a change it
        /// waits for the files to stay as they are for `settle` (up to ten times).
        pub fn run(w: *W, io: Io, interval: Io.Duration, sink: anytype) !void {
            while (true) {
                // Armed before the poll reads the files, so a change while it does is seen.
                var watcher = try w.watchFiles(io, interval);
                defer watcher.deinit(io);
                const update = w.poll(io) catch |err| switch (err) {
                    error.Canceled => return,
                    error.OutOfMemory => |e| return e,
                };
                if (update) |u| try sink.send(u);
                const woken = watcher.wait(io, interval) catch return;
                // An editor that truncates the file and then writes it changes it twice:
                // let it settle, so the empty file in between is not decoded.
                var waits: u8 = 0;
                while (woken and waits < 10) : (waits += 1) {
                    if (!(watcher.wait(io, settle) catch return)) break;
                }
            }
        }

        /// How long a changed file must stay as it is before it is read again.
        pub const settle: Io.Duration = .fromMilliseconds(20);

        /// A watcher over the files loaded now, includes too.
        fn watchFiles(w: *W, io: Io, interval: Io.Duration) Allocator.Error!fswatch.Watcher {
            const gpa = w.arena.child_allocator;
            var paths: std.ArrayList(fswatch.Path) = .empty;
            defer paths.deinit(gpa);
            for (w.config.files.items) |file| switch (file.from) {
                .file => |dir| try paths.append(gpa, .{ .dir = dir, .sub_path = file.name }),
                .text, .source => {},
            };
            return .init(io, gpa, paths.items, .{ .poll = interval });
        }
    };
}

const testing = std.testing;

const Settings = struct { port: u16 = 80, name: []const u8 = "app" };

test "Watch.T is Type" {
    const W = Watch(struct { port: u16 = 0 });
    try std.testing.expect(W.T == W.Type);
}

test "a watch reports the first value, a change, a failure once, and the fix" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var watch: Watch(Settings) = .init(testing.allocator, &config, .{});
    defer watch.deinit();

    const first = (try watch.poll(io)).?.value;
    try testing.expectEqual(1, first.value.port);
    try testing.expectEqual(0, first.changes.len);
    try testing.expectEqual(null, try watch.poll(io));

    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 2\n" });
    const second = (try watch.poll(io)).?.value;
    try testing.expectEqual(2, second.value.port);
    try testing.expectEqualStrings("port", second.changes[0].key);

    // A syntax error: reported once, the last good value kept.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = = 3\n" });
    const broken = (try watch.poll(io)).?.failed;
    try testing.expectEqual(error.SyntaxError, broken.err);
    try testing.expectEqual(2, broken.last.?.port);
    try testing.expectEqual(1, broken.diag.line);
    try testing.expectEqual(null, try watch.poll(io));

    // A value that does not decode: reported, and the last good value kept.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 70000\n" });
    const wrong = (try watch.poll(io)).?.failed;
    try testing.expectEqualStrings("port", wrong.diag.key);
    try testing.expectEqual(2, wrong.last.?.port);
    try testing.expectEqual(null, try watch.poll(io));

    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 4\n" });
    try testing.expectEqual(4, (try watch.poll(io)).?.value.value.port);
}

test "a watch holds steady memory, and each value as long as it says" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const gpa = counting.allocator();
    var config: Config = .init(gpa);
    defer config.deinit();
    try config.useIncludes("include");
    // A source that is down half the time, saying something else each time.
    const Flaky = struct {
        loads: usize = 0,

        fn load(
            context: ?*anyopaque,
            _: Io,
            arena: Allocator,
            diag: ?*Diagnostic,
        ) anyerror!@import("value.zig").Value {
            const s: *@This() = @ptrCast(@alignCast(context.?));
            s.loads += 1;
            if (s.loads % 16 >= 8) {
                diag.?.message = try std.fmt.allocPrint(arena, "no answer, {d:0>8}", .{s.loads});
                return error.Down;
            }
            return .empty_table;
        }
        fn changed(_: ?*anyopaque, _: Io) bool {
            return true;
        }
    };
    var flaky: Flaky = .{};
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\n" });
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadFrom(io, .{
        .context = &flaky,
        .name = "flaky",
        .load = Flaky.load,
        .changed = Flaky.changed,
    }, null);
    var errors: std.ArrayList(Diagnostic) = .empty;
    var warnings: std.ArrayList(Diagnostic) = .empty;
    var watch: Watch(Settings) = .init(gpa, &config, .{
        .unknown = .warn,
        .errors = &errors,
        .warnings = &warnings,
    });
    defer watch.deinit();
    const texts = [_][]const u8{
        "port = 2\nname = \"first\"\nnmae = 1\n",
        "port = = 3\n",
        "port = 70000\nname = [1]\n",
        "include = \"more.toml\"\nport = 3\nname = \"second\"\n",
        "include = \"more.toml\"\nport = 4\n",
    };
    var peak: usize = 0;
    var seen: [2]usize = @splat(0);
    var last: ?Settings = null;
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(testing.allocator);
    for (0..800) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = texts[i % texts.len] });
        var name: [32]u8 = undefined;
        const more = try std.fmt.bufPrint(&name, "name = \"included {d}\"\n", .{i % 7});
        try tmp.dir.writeFile(io, .{ .sub_path = "more.toml", .data = more });
        if (try watch.poll(io)) |update| switch (update) {
            .value => |v| {
                seen[0] += 1;
                // The value it replaces is still there to compare with.
                if (last) |old| try testing.expectEqualStrings(kept.items, old.name);
                last = v.value;
                kept.clearRetainingCapacity();
                try kept.appendSlice(testing.allocator, v.value.name);
            },
            .failed => |f| {
                seen[1] += 1;
                try testing.expect(f.diag.message.len > 0);
                try testing.expectEqualDeep(last, f.last);
            },
        };
        try testing.expectEqualDeep(last, watch.last);
        const live = counting.allocated_bytes - counting.freed_bytes;
        // Every text with a source that is up and one that is down, twice over.
        // Arenas keep blocks of varying sizes, so the bound has a little room.
        if (i < 160) peak = @max(peak, live) else try testing.expect(live <= peak + 4096);
    }
    try testing.expect(seen[0] > 100 and seen[1] > 100);
}

test "a value to keep is decoded into memory of its own" {
    const io = testing.io;
    var config: Config = .init(testing.allocator);
    try config.loadText("given", "name = \"kept\"\n", .toml, null);
    var watch: Watch(Settings) = .init(testing.allocator, &config, .{});
    _ = (try watch.poll(io)).?.value;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const kept = try config.decodeInto(arena.allocator(), Settings, .{}, null);
    watch.deinit();
    config.deinit();
    try testing.expectEqualStrings("kept", kept.name);
}

test "a cancel that comes while a file is checked for changes is not lost" {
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
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.toml", .data = "port = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(testing.io, tmp.dir, "app.toml", null, null);
    var vtable = testing.io.vtable.*;
    vtable.dirStatFile = Canceling.statFile;
    vtable.recancel = Canceling.recancel;
    _ = config.changed(.{ .userdata = testing.io.userdata, .vtable = &vtable });
    try testing.expectEqual(1, Canceling.asked_again);
}

test "run hands updates to the sink and stops when it fails" {
    const io = testing.io;
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("given", "name = \"x\"\n", .toml, null);
    var watch: Watch(Settings) = .init(testing.allocator, &config, .{});
    defer watch.deinit();
    const Sink = struct {
        got: *[]const u8,
        pub fn send(s: @This(), update: Watch(Settings).Update) error{Done}!void {
            s.got.* = update.value.value.name;
            return error.Done;
        }
    };
    var got: []const u8 = "";
    try testing.expectError(error.Done, watch.run(io, .fromMilliseconds(1), Sink{ .got = &got }));
    try testing.expectEqualStrings("x", got);
}

test "run does not report the empty file an in-place save passes through" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var w: Watch(Settings) = .init(testing.allocator, &config, .{});
    defer w.deinit();
    const Sink = struct {
        ports: *std.ArrayList(u16),
        lock: *std.atomic.Mutex,
        pub fn send(s: @This(), update: Watch(Settings).Update) error{ Done, OutOfMemory }!void {
            const port = update.value.value.port;
            while (!s.lock.tryLock()) std.atomic.spinLoopHint();
            defer s.lock.unlock();
            try s.ports.append(testing.allocator, port);
            if (port == 2) return error.Done;
        }
    };
    var ports: std.ArrayList(u16) = .empty;
    defer ports.deinit(testing.allocator);
    var lock: std.atomic.Mutex = .unlocked;
    const Run = struct {
        fn run(x: *Watch(Settings), sink: Sink) !void {
            return x.run(testing.io, .fromSeconds(60), sink);
        }
    };
    var future = try io.concurrent(Run.run, .{ &w, Sink{ .ports = &ports, .lock = &lock } });
    defer future.cancel(io) catch {};
    while (true) {
        while (!lock.tryLock()) std.atomic.spinLoopHint();
        const n = ports.items.len;
        lock.unlock();
        if (n == 1) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    const file = try tmp.dir.createFile(io, "app.toml", .{}); // truncates
    try io.sleep(.fromMilliseconds(10), .awake);
    try file.writePositionalAll(io, "port = 2\n", 0);
    file.close(io);
    try testing.expectError(error.Done, future.await(io));
    try testing.expectEqualSlices(u16, &.{ 1, 2 }, ports.items);
}

test "run reports a change before its interval passes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var w: Watch(Settings) = .init(testing.allocator, &config, .{});
    defer w.deinit();
    const Sink = struct {
        seen: *std.atomic.Value(u16),
        pub fn send(s: @This(), update: Watch(Settings).Update) error{Done}!void {
            const port = update.value.value.port;
            s.seen.store(port, .release);
            if (port == 2) return error.Done;
        }
    };
    var seen: std.atomic.Value(u16) = .init(0);
    const Run = struct {
        fn run(x: *Watch(Settings), sink: Sink) !void {
            return x.run(testing.io, .fromSeconds(60), sink);
        }
    };
    var future = try io.concurrent(Run.run, .{ &w, Sink{ .seen = &seen } });
    defer future.cancel(io) catch {};
    while (seen.load(.acquire) != 1) try io.sleep(.fromMilliseconds(1), .awake);
    // A new file renamed over the old one, as editors save; a second apart in mtime terms
    // does not matter, the inode changes.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml.new", .data = "port = 2\n" });
    try tmp.dir.rename("app.toml.new", tmp.dir, "app.toml", io);
    try testing.expectError(error.Done, future.await(io));
}
