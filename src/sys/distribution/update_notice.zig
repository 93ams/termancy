//! A "new version available" line for a program's users, printed on standard error after
//! a command, opt-in. The lookup (`update.latest`) runs at most once per `interval`, while
//! the command runs; a command that ends first waits for it at most `Options.wait`, half a
//! second. The line shows what an earlier lookup found, kept in `update-check` in the
//! program's state directory, and what this one finds is saved for the next run.
//!
//! ```zig
//! var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
//! defer client.deinit();
//! var http: sys.update.HttpTransport = .{ .client = &client, .timeout = .fromSeconds(10) };
//! var notice: sys.update_notice.Notice = undefined;
//! const interactive = std.Io.File.stderr().isTty(init.io) catch false;
//! notice.start(init.io, init.gpa, init.environ_map, interactive, http.transport(), .{
//!     .app = "brew",
//!     .current = comptime sys.Version.parse(version) catch unreachable,
//!     .source = .{ .owner = "acme", .repo = "brew" },
//!     .command = "brew update",
//! });
//! const status = app.run(init);
//! notice.finish(stderr); // the line, when an earlier lookup found a newer release
//! return status;
//! ```
//!
//! Nothing is looked up or printed unless standard error is a terminal, outside CI (`CI`
//! and the services `env.ci` knows), and neither `NO_UPDATE_NOTIFIER` nor
//! `<APP>_NO_UPDATE_NOTICE` (the name upper-cased, `-` as `_`) is set to a true value.
// shortcut: a lookup slower than the command and `wait` is canceled, and the attempt still
// counts for the interval, so over a slow connection a user of quick commands sees a new
// release late; look up in a detached process if that matters.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const Version = @import("version.zig");
const update = @import("update.zig");
const package_owner = @import("package_owner.zig");
const dirs = @import("../system/dirs.zig");
const env = @import("../system/env.zig");
const exe = @import("../system/exe.zig");
const files = @import("../system/files.zig");

/// The cache's file name in the state directory.
pub const cache_name = "update-check";

pub const Options = struct {
    /// The program's name, as `dirs` takes it: its state directory, and its variable.
    app: []const u8,
    /// The running version.
    current: Version,
    source: update.Source,
    allow_prerelease: bool = false,
    /// The least time between two lookups.
    interval: Io.Duration = .fromSeconds(24 * 60 * 60),
    /// How long `finish` waits for a lookup the command did not outlast: without it, one who
    /// runs only quick commands would never hear of a release. At most once per `interval`.
    wait: Io.Duration = .fromMilliseconds(500),
    /// What the line tells the user to run, such as `brew update`; nothing when null. For a
    /// program a package manager installed it is that one's command instead (`package_owner`,
    /// asked only when there is a line to write).
    command: ?[]const u8 = null,
    /// Now, in Unix seconds; the real clock when null.
    now: ?i64 = null,
    /// Where the cache is kept; the program's state directory (`dirs`) when null.
    state_dir: ?Io.Dir = null,
    /// The executable; the running one when null.
    exe_path: ?[]const u8 = null,
};

/// Whether a notice may run: at a terminal, outside CI, not silenced by a variable.
pub fn enabled(environ: *const Environ.Map, app: []const u8, interactive: bool) bool {
    if (!interactive or env.isCi(environ)) return false;
    if (silenced(environ, "NO_UPDATE_NOTIFIER")) return false;
    var buffer: [128]u8 = undefined;
    const suffix = "_NO_UPDATE_NOTICE";
    if (app.len + suffix.len > buffer.len) return true;
    for (app, buffer[0..app.len]) |c, *u| u.* = if (c == '-') '_' else std.ascii.toUpper(c);
    @memcpy(buffer[app.len..][0..suffix.len], suffix);
    return !silenced(environ, buffer[0 .. app.len + suffix.len]);
}

fn silenced(environ: *const Environ.Map, name: []const u8) bool {
    return env.isTruthy(environ.get(name) orelse return false);
}

/// One run's notice: `start` before the command, `finish` after it.
pub const Notice = struct {
    io: Io,
    gpa: Allocator,
    transport: update.Transport,
    options: Options,
    now: i64,
    dir: ?Io.Dir = null,
    /// The directory was opened here, and is closed in `finish`.
    own_dir: bool = false,
    /// The newer version an earlier lookup found, as written in the cache.
    newer: ?[]const u8 = null,
    lookup: ?Io.Future(void) = null,
    looked: Io.Event = .unset,
    buffer: [128]u8 = undefined,

    /// Reads the cache and, when the last lookup is `interval` old (or there was none),
    /// starts a new one concurrently, if the `Io` can. Never fails: without a state
    /// directory or concurrency there is simply no notice, or no fresh lookup.
    pub fn start(
        n: *Notice,
        io: Io,
        gpa: Allocator,
        environ: *const Environ.Map,
        interactive: bool,
        transport: update.Transport,
        options: Options,
    ) void {
        n.* = .{
            .io = io,
            .gpa = gpa,
            .transport = transport,
            .options = options,
            .now = options.now orelse Io.Clock.real.now(io).toSeconds(),
        };
        if (!enabled(environ, options.app, interactive)) return;
        const dir = options.state_dir orelse open(io, gpa, environ, options.app) orelse return;
        n.dir = dir;
        n.own_dir = options.state_dir == null;
        const cache = parse(dir.readFile(io, cache_name, &n.buffer) catch "");
        if (cache.latest) |text| {
            const version = Version.parse(text) catch null;
            if (version) |v| if (v.newerThan(options.current)) {
                n.newer = text;
            };
        }
        const interval = options.interval.toSeconds();
        const due = if (cache.checked) |t| n.now - t >= interval or n.now < t else true;
        if (!due) return;
        // The attempt counts, finished or not: one lookup per interval at most.
        save(io, dir, n.now, cache.latest);
        n.lookup = io.concurrent(lookUp, .{n}) catch null;
    }

    /// Gives a lookup still running `Options.wait` to finish and save what it found, then
    /// writes the line when an earlier one found a newer release.
    pub fn finish(n: *Notice, writer: *Io.Writer) void {
        if (n.lookup) |*future| {
            const wait: Io.Timeout = .{ .duration = .{ .raw = n.options.wait, .clock = .awake } };
            n.looked.waitTimeout(n.io, wait) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => n.io.recancel(),
            };
            future.cancel(n.io);
        }
        n.lookup = null;
        defer if (n.own_dir) n.dir.?.close(n.io);
        const newer = n.newer orelse return;
        var arena: std.heap.ArenaAllocator = .init(n.gpa);
        defer arena.deinit();
        const app = n.options.app;
        writer.print("{s} {s} is available (this is {f})", .{ app, newer, n.options.current }) catch
            return;
        if (n.packageCommand(arena.allocator()) orelse n.options.command) |command| writer.print("; run `{s}`", .{command}) catch return;
        writer.writeAll("\n") catch return;
        writer.flush() catch {};
    }

    fn packageCommand(n: *Notice, arena: Allocator) ?[]const u8 {
        const path = n.options.exe_path orelse exe.pathAlloc(n.io, arena) catch return null;
        const owner = package_owner.find(arena, n.io, .cwd(), path, .quick) catch |err| {
            if (err == error.Canceled) n.io.recancel();
            return null;
        };
        return (owner orelse return null).command;
    }

    fn lookUp(n: *Notice) void {
        defer n.looked.set(n.io);
        var arena: std.heap.ArenaAllocator = .init(n.gpa);
        defer arena.deinit();
        const release = update.latest(arena.allocator(), n.transport, n.options.source, .{
            .allow_prerelease = n.options.allow_prerelease,
        }) catch return orelse return;
        var buffer: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{f}", .{release.version}) catch return;
        save(n.io, n.dir.?, n.now, text);
    }
};

/// The program's state directory, made if missing.
fn open(io: Io, gpa: Allocator, environ: *const Environ.Map, app: []const u8) ?Io.Dir {
    const path = dirs.nativePath(gpa, environ, .state, app) catch return null;
    defer gpa.free(path);
    return Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch null;
}

const Cache = struct { checked: ?i64 = null, latest: ?[]const u8 = null };

/// `checked <unix seconds>` and `latest <version>` lines; others are ignored.
fn parse(text: []const u8) Cache {
    var cache: Cache = .{};
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "checked ")) {
            cache.checked = std.fmt.parseInt(i64, line["checked ".len..], 10) catch null;
        } else if (std.mem.startsWith(u8, line, "latest ")) {
            cache.latest = line["latest ".len..];
        }
    }
    return cache;
}

fn save(io: Io, dir: Io.Dir, now: i64, latest: ?[]const u8) void {
    var buffer: [128]u8 = undefined;
    const text = if (latest) |v|
        std.fmt.bufPrint(&buffer, "checked {d}\nlatest {s}\n", .{ now, v })
    else
        std.fmt.bufPrint(&buffer, "checked {d}\n", .{now});
    files.writeAtomic(io, dir, cache_name, text catch return, .{}) catch {};
}

const testing = std.testing;

const day = 24 * 60 * 60;

/// A release lookup that answers with `tag`, or blocks until canceled.
const FakeDiscovery = struct {
    tag: []const u8 = "v1.3.0",
    block: bool = false,
    /// How long an answer takes.
    delay: Io.Duration = .zero,
    requests: std.atomic.Value(u32) = .init(0),

    fn transport(f: *FakeDiscovery) update.Transport {
        return .{ .context = f, .getFn = get };
    }

    fn get(
        context: *anyopaque,
        gpa: Allocator,
        _: []const u8,
        _: usize,
    ) update.Transport.Error![]u8 {
        const f: *FakeDiscovery = @ptrCast(@alignCast(context));
        _ = f.requests.fetchAdd(1, .monotonic);
        if (f.block) {
            testing.io.sleep(.fromSeconds(60), .awake) catch return error.Timeout;
        }
        testing.io.sleep(f.delay, .awake) catch return error.Timeout;
        return std.fmt.allocPrint(gpa, "{{\"tag_name\":\"{s}\",\"assets\":[]}}", .{f.tag});
    }
};

const Test = struct {
    tmp: testing.TmpDir,
    environ: Environ.Map,
    discovery: FakeDiscovery = .{},
    out: Io.Writer.Allocating,

    fn init() Test {
        return .{
            .tmp = testing.tmpDir(.{}),
            .environ = .init(testing.allocator),
            .out = .init(testing.allocator),
        };
    }

    fn deinit(t: *Test) void {
        t.out.deinit();
        t.environ.deinit();
        t.tmp.cleanup();
    }

    /// One run at `now`, its lookup awaited (as a long command would) unless `quick`.
    fn run(t: *Test, now: i64, interactive: bool, quick: bool) ![]const u8 {
        t.out.clearRetainingCapacity();
        var notice: Notice = undefined;
        const discovery = t.discovery.transport();
        notice.start(testing.io, testing.allocator, &t.environ, interactive, discovery, .{
            .app = "brew-app",
            .current = try Version.parse("1.2.0"),
            .source = .{ .owner = "acme", .repo = "brew" },
            .command = "brew update",
            .now = now,
            .state_dir = t.tmp.dir,
        });
        if (!quick) if (notice.lookup) |*future| {
            future.await(testing.io);
            notice.lookup = null;
        };
        notice.finish(&t.out.writer);
        return t.out.written();
    }

    fn requests(t: *Test) u32 {
        return t.discovery.requests.load(.monotonic);
    }
};

test "a lookup's result is shown on the next run, and looked up again a day later" {
    var t: Test = .init();
    defer t.deinit();
    try testing.expectEqualStrings("", try t.run(1000, true, false));
    try testing.expectEqual(1, t.requests());
    const line = "brew-app 1.3.0 is available (this is 1.2.0); run `brew update`\n";
    try testing.expectEqualStrings(line, try t.run(1000 + 60, true, false));
    try testing.expectEqual(1, t.requests()); // cached: no lookup within the day
    t.discovery.tag = "v1.4.0";
    try testing.expectEqualStrings(line, try t.run(1000 + day, true, false));
    try testing.expectEqual(2, t.requests());
    const newer = "brew-app 1.4.0 is available (this is 1.2.0); run `brew update`\n";
    try testing.expectEqualStrings(newer, try t.run(1000 + day + 1, true, false));
}

test "nothing newer, nothing shown" {
    var t: Test = .init();
    defer t.deinit();
    t.discovery.tag = "v1.2.0";
    _ = try t.run(1000, true, false);
    try testing.expectEqualStrings("", try t.run(1001, true, false));
}

test "no lookup and no line off a terminal, in CI, or when silenced" {
    var t: Test = .init();
    defer t.deinit();
    const cached = "checked 1\nlatest 9.0.0\n";
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = cache_name, .data = cached });
    try testing.expectEqualStrings("", try t.run(1000 + day, false, false));
    try t.environ.put("CI", "true");
    try testing.expectEqualStrings("", try t.run(1000 + day, true, false));
    _ = t.environ.swapRemove("CI");
    try t.environ.put("BREW_APP_NO_UPDATE_NOTICE", "1");
    try testing.expectEqualStrings("", try t.run(1000 + day, true, false));
    _ = t.environ.swapRemove("BREW_APP_NO_UPDATE_NOTICE");
    try t.environ.put("NO_UPDATE_NOTIFIER", "1");
    try testing.expectEqualStrings("", try t.run(1000 + day, true, false));
    try testing.expectEqual(0, t.requests());
}

test "a program Homebrew installed is updated with brew" {
    var t: Test = .init();
    defer t.deinit();
    try t.tmp.dir.createDirPath(testing.io, "Cellar/brew-app/1.2.0/bin");
    const file = "Cellar/brew-app/1.2.0/bin/brew-app";
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = "" });
    const cached = "checked 1000\nlatest 9.0.0\n";
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = cache_name, .data = cached });
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try t.tmp.dir.realPathFile(testing.io, file, &buffer)];
    var notice: Notice = undefined;
    const discovery = t.discovery.transport();
    notice.start(testing.io, testing.allocator, &t.environ, true, discovery, .{
        .app = "brew-app",
        .current = try Version.parse("1.2.0"),
        .source = .{ .owner = "acme", .repo = "brew" },
        .command = "brew-app update",
        .now = 1001,
        .state_dir = t.tmp.dir,
        .exe_path = path,
    });
    notice.finish(&t.out.writer);
    try testing.expectEqualStrings(
        "brew-app 9.0.0 is available (this is 1.2.0); run `brew upgrade brew-app`\n",
        t.out.written(),
    );
}

test "one who runs only quick commands hears of a release too" {
    var t: Test = .init();
    defer t.deinit();
    t.discovery.delay = .fromMilliseconds(50);
    try testing.expectEqualStrings("", try t.run(1000, true, true));
    try testing.expect((try t.run(1001, true, true)).len > 0);
}

test "a lookup that takes long after the command has ended is canceled" {
    var t: Test = .init();
    defer t.deinit();
    t.discovery.block = true;
    const start = Io.Clock.awake.now(testing.io);
    try testing.expectEqualStrings("", try t.run(1000, true, true));
    try testing.expect(start.durationTo(Io.Clock.awake.now(testing.io)).toSeconds() < 5);
    // The attempt counts for the interval.
    _ = try t.run(1001, true, true);
    try testing.expectEqual(1, t.requests());
}

test "a real lookup stalled in its handshake is canceled promptly" {
    const io = testing.io;
    var t: Test = .init();
    defer t.deinit();
    // Accepts, and never answers: the TLS handshake waits.
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const Accept = struct {
        fn run(l: *Io.net.Server) void {
            const stream = l.accept(testing.io) catch return;
            defer stream.close(testing.io);
            testing.io.sleep(.fromSeconds(60), .awake) catch {};
        }
    };
    var accepting = try io.concurrent(Accept.run, .{&listener});
    defer accepting.cancel(io);
    var base: [64]u8 = undefined;
    const api = try std.fmt.bufPrint(&base, "https://{f}", .{listener.socket.address});
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var http: update.HttpTransport = .{ .client = &client };
    var notice: Notice = undefined;
    notice.start(io, testing.allocator, &t.environ, true, http.transport(), .{
        .app = "brew",
        .current = try Version.parse("1.2.0"),
        .source = .{ .owner = "acme", .repo = "brew", .api_base = api },
        .now = 1000,
        .state_dir = t.tmp.dir,
    });
    try testing.expect(notice.lookup != null);
    try io.sleep(.fromMilliseconds(200), .awake); // into the handshake
    const start = Io.Clock.awake.now(io);
    notice.finish(&t.out.writer);
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
    try testing.expectEqualStrings("", t.out.written());
}

test parse {
    const cache = parse("checked 42\nlatest 1.0.0\nother\n");
    try testing.expectEqual(42, cache.checked.?);
    try testing.expectEqualStrings("1.0.0", cache.latest.?);
    try testing.expectEqual(null, parse("garbage").checked);
}
