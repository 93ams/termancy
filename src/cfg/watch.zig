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
//! A tui program runs the same loop in `Model.stream`, with a sink that wraps each update in
//! the model's message (see docs/cfg.md). `poll` is one step of it, for a loop of your own.
//!
//! The watch uses its `Config` and nothing else may meanwhile: in a tui stream, the stream
//! owns it. Decoded values stay valid until the `Config` is deinitialized.
// shortcut: each decode, and each failed reload's message, allocates in the Config's arena,
// which only `deinit` frees, so a watch grows with every change (and every poll while a
// source stays down); upgrade to an arena per value if a long-running program needs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Config = @import("Config.zig");
const Diagnostic = @import("Diagnostic.zig");
const decoding = @import("decode.zig");
const settings = @import("settings.zig");
const Change = @import("diff.zig").Change;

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
            /// copy it in `send`.
            value: struct { value: T, changes: []const Change },
            /// The sources changed but did not load or decode. `last` is the value still in
            /// force, null before the first. `diag` is valid until the next poll.
            failed: struct { err: anyerror, diag: Diagnostic, last: ?T },
        };

        config: *Config,
        options: decoding.Options,
        /// For the changes a poll reports.
        arena: std.heap.ArenaAllocator,
        /// The last value that decoded.
        last: ?T = null,
        decoded: bool = false,
        /// The last failure reported, so the same one is not reported on every poll while a
        /// broken file stays as it is.
        failure: ?u64 = null,

        pub fn init(gpa: Allocator, config: *Config, options: decoding.Options) W {
            return .{ .config = config, .options = options, .arena = .init(gpa) };
        }

        pub fn deinit(w: *W) void {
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
            const value = w.config.decode(X, w.options, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return w.failed(err, diag),
            };
            w.last = value;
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

        /// Polls now and then every `interval`, handing each update to `sink.send(update)`,
        /// until the `Io` cancels it (it then returns) or `send` fails.
        pub fn run(w: *W, io: Io, interval: Io.Duration, sink: anytype) !void {
            while (true) {
                const update = w.poll(io) catch |err| switch (err) {
                    error.Canceled => return,
                    error.OutOfMemory => |e| return e,
                };
                if (update) |u| try sink.send(u);
                io.sleep(interval, .awake) catch return;
            }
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
