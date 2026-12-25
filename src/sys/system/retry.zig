//! Trying again after a failure, with growing waits between the attempts: a loop of the
//! caller's own around a `Backoff`, which says how long to wait and when to give up.
//!
//! ```zig
//! var backoff: sys.retry.Backoff = .init(io, .{ .attempts = 5 });
//! const body = while (true) {
//!     break fetch(io) catch |err| {
//!         if (try backoff.again(io, err, null)) continue;
//!         return err;
//!     };
//! };
//! ```
//!
//! Each wait is drawn between nothing and a ceiling that grows by `Options.factor` up to
//! `Options.max_delay` ("full jitter"), so that clients which failed together do not come
//! back together. A server that says when to come back (`Retry-After`, see `retryAfter`)
//! is given at least that long. `error.Canceled` is never retried.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const daysFromCivil = @import("timezone.zig").daysFromCivil;

/// How often to try, and how long to wait in between.
pub const Options = struct {
    /// Attempts in all, the first included. At least 1.
    attempts: u32 = 4,
    /// The longest wait before the second attempt.
    delay: Io.Duration = .fromMilliseconds(500),
    /// What each wait's ceiling is multiplied by for the next. At least 1.
    factor: f64 = 2,
    /// The ceiling stops growing here.
    max_delay: Io.Duration = .fromSeconds(30),
    /// Whether a wait is drawn between nothing and its ceiling, rather than the ceiling.
    jitter: bool = true,
    /// What `jitter` draws from; null seeds a generator from `Io.random`.
    random: ?std.Random = null,
    /// How long all of it may take, from `Backoff.init`: a wait that would end later is
    /// not begun, and the last error stands. An attempt under way is not interrupted.
    deadline: ?Io.Duration = null,
    /// The longest a server's own delay is honored for: a longer one waits this long.
    max_server_delay: Io.Duration = .fromSeconds(60),
    /// Which errors are worth another attempt. `error.Canceled` never is, and never asked.
    retryable: *const fn (err: anyerror) bool = always,

    fn always(_: anyerror) bool {
        return true;
    }
};

/// One operation's attempts so far.
pub const Backoff = struct {
    options: Options,
    started: Io.Timestamp,
    /// Attempts that failed, as `next` was told.
    failures: u32 = 0,
    prng: std.Random.DefaultPrng,

    /// Starts counting, and the clock of `Options.deadline` (`awake`, a monotonic one).
    pub fn init(io: Io, options: Options) Backoff {
        assert(options.attempts > 0);
        assert(options.factor >= 1);
        var seed: u64 = 0;
        if (options.jitter and options.random == null) io.random(std.mem.asBytes(&seed));
        return .{
            .options = options,
            .started = .now(io, .awake),
            .prng = .init(seed),
        };
    }

    /// Call after an attempt failed with `err`: waits and returns true to try again, or
    /// returns false at once when `err` should stand. `server_delay` is how long the
    /// server asked for, if it did.
    pub fn again(
        b: *Backoff,
        io: Io,
        err: anyerror,
        server_delay: ?Io.Duration,
    ) Io.Cancelable!bool {
        const wait = b.next(.now(io, .awake), err, server_delay) orelse return false;
        try io.sleep(wait, .awake);
        return true;
    }

    /// `again` without the clock and the sleep: how long to wait after the attempt that
    /// failed at `now` with `err`, or null to give up.
    pub fn next(
        b: *Backoff,
        now: Io.Timestamp,
        err: anyerror,
        server_delay: ?Io.Duration,
    ) ?Io.Duration {
        const o = &b.options;
        if (err == error.Canceled or !o.retryable(err)) return null;
        b.failures += 1;
        if (b.failures >= o.attempts) return null;
        const longest: f64 = @floatFromInt(o.max_delay.nanoseconds);
        const first: f64 = @floatFromInt(o.delay.nanoseconds);
        const grown = first * std.math.pow(f64, o.factor, @floatFromInt(b.failures - 1));
        // `min` of an infinite or NaN (0 * inf) product is the limit.
        const ceiling = @min(longest, grown);
        const share = if (o.jitter) (o.random orelse b.prng.random()).float(f64) else 1;
        var wait = std.math.lossyCast(i96, ceiling * share);
        if (server_delay) |asked| {
            wait = @max(wait, @min(asked.nanoseconds, o.max_server_delay.nanoseconds));
        }
        if (o.deadline) |limit| {
            if (b.started.durationTo(now).nanoseconds +| wait > limit.nanoseconds) return null;
        }
        return .{ .nanoseconds = wait };
    }
};

/// The delay a `Retry-After` header asks for at `now` (the `real` clock): seconds, or an
/// HTTP date, one already past being no delay. Null when it is neither.
// shortcut: of HTTP's dates, only the form servers must send (RFC 9110, 5.6.7) is read,
// not the two obsolete ones; add them if a server that sends one matters.
pub fn retryAfter(value: []const u8, now: Io.Timestamp) ?Io.Duration {
    const text = std.mem.trim(u8, value, " \t");
    if (text.len == 0) return null;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) break;
    } else {
        // More seconds than fit are as good as forever.
        const seconds = std.fmt.parseInt(u63, text, 10) catch std.math.maxInt(u63);
        return .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s };
    }
    const until = @as(i96, httpDate(text) orelse return null) * std.time.ns_per_s;
    return .{ .nanoseconds = @max(0, until - now.nanoseconds) };
}

/// Unix seconds of `Sun, 06 Nov 1994 08:49:37 GMT`.
fn httpDate(text: []const u8) ?i64 {
    const shape = "Sun, 06 Nov 1994 08:49:37 GMT";
    if (text.len != shape.len) return null;
    for (shape, text) |want, got| switch (want) {
        '0'...'9' => if (!std.ascii.isDigit(got)) return null,
        ' ', ',', ':' => if (got != want) return null,
        else => {},
    };
    if (!std.mem.endsWith(u8, text, " GMT")) return null;
    const month = for (months, 1..) |name, i| {
        if (std.mem.eql(u8, name, text[8..11])) break @as(u8, @intCast(i));
    } else return null;
    const day = digits(text[5..7]);
    const year = digits(text[12..16]);
    const hour = digits(text[17..19]);
    const minute = digits(text[20..22]);
    const second = digits(text[23..25]);
    if (day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    const days = daysFromCivil(year, month, @intCast(day));
    return days * std.time.s_per_day + hour * 3600 + minute * 60 + second;
}

const months = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

fn digits(text: []const u8) i64 {
    var n: i64 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

const testing = std.testing;

fn at(milliseconds: i64) Io.Timestamp {
    return .{ .nanoseconds = @as(i96, milliseconds) * std.time.ns_per_ms };
}

/// A backoff that began at 0.
fn started(options: Options) Backoff {
    return .{ .options = options, .started = at(0), .prng = .init(0) };
}

fn expectWait(milliseconds: i64, actual: ?Io.Duration) !void {
    try testing.expectEqual(milliseconds, (actual orelse return error.GaveUp).toMilliseconds());
}

test "waits double up to the longest, then the attempts run out" {
    var b = started(.{ .attempts = 6, .max_delay = .fromSeconds(3), .jitter = false });
    for ([_]i64{ 500, 1000, 2000, 3000, 3000 }) |want| {
        try expectWait(want, b.next(at(0), error.Busy, null));
    }
    try testing.expectEqual(null, b.next(at(0), error.Busy, null));
}

test "one attempt is never followed by another, and huge growth stays at the longest" {
    var once = started(.{ .attempts = 1 });
    try testing.expectEqual(null, once.next(at(0), error.Busy, null));
    var b = started(.{ .attempts = std.math.maxInt(u32), .factor = 1e300, .jitter = false });
    for ([_]i64{ 500, 30_000, 30_000, 30_000 }) |want| {
        try expectWait(want, b.next(at(0), error.Busy, null));
    }
    b.options.delay = .zero;
    try testing.expect(b.next(at(0), error.Busy, null) != null);
}

test "jitter draws each wait between nothing and its ceiling" {
    var prng: std.Random.DefaultPrng = .init(1);
    var b = started(.{ .attempts = 200, .factor = 1, .random = prng.random() });
    var least: i96 = std.math.maxInt(i96);
    var most: i96 = 0;
    for (1..200) |_| {
        const wait = b.next(at(0), error.Busy, null).?.nanoseconds;
        try testing.expect(wait >= 0 and wait <= 500 * std.time.ns_per_ms);
        least = @min(least, wait);
        most = @max(most, wait);
    }
    try testing.expect(least < 50 * std.time.ns_per_ms);
    try testing.expect(most > 450 * std.time.ns_per_ms);
}

test "a server's delay is honored up to a cap, and never shortens the wait" {
    var b = started(.{ .attempts = 9, .factor = 1, .jitter = false });
    try expectWait(2000, b.next(at(0), error.Busy, .fromSeconds(2)));
    try expectWait(500, b.next(at(0), error.Busy, .zero));
    try expectWait(60_000, b.next(at(0), error.Busy, .fromSeconds(3600)));
}

test "a wait that would pass the deadline is not begun" {
    var b = started(.{ .attempts = 9, .jitter = false, .deadline = .fromSeconds(2) });
    try expectWait(500, b.next(at(100), error.Busy, null));
    try expectWait(1000, b.next(at(1000), error.Busy, null));
    try testing.expectEqual(null, b.next(at(1000), error.Busy, null));
}

test "Canceled is never retried, nor what the predicate refuses" {
    const Pick = struct {
        fn busy(err: anyerror) bool {
            assert(err != error.Canceled);
            return err == error.Busy;
        }
    };
    var b = started(.{ .retryable = Pick.busy });
    try testing.expectEqual(null, b.next(at(0), error.Canceled, .fromSeconds(1)));
    try testing.expectEqual(null, b.next(at(0), error.NotFound, null));
    try testing.expect(b.next(at(0), error.Busy, null) != null);
    try testing.expect(try b.again(testing.io, error.Canceled, null) == false);
}

/// For this library's tests: `testing.io` whose sleeps on this thread only note how long
/// they were asked to be.
pub const FakeSleep = if (!builtin.is_test) void else struct {
    var vtable: Io.VTable = undefined;
    pub threadlocal var asked: [8]Io.Duration = undefined;
    pub threadlocal var count: usize = 0;

    pub fn io() Io {
        vtable = testing.io.vtable.*;
        vtable.sleep = sleep;
        count = 0;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn sleep(_: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        asked[count] = timeout.duration.raw;
        count += 1;
    }
};

test "the loop in the module's comment" {
    const Flaky = struct {
        calls: u32 = 0,
        fn fetch(f: *@This()) error{Busy}!u32 {
            f.calls += 1;
            return if (f.calls < 3) error.Busy else f.calls;
        }
    };
    const io = FakeSleep.io();
    var flaky: Flaky = .{};
    var backoff: Backoff = .init(io, .{ .jitter = false });
    const got = while (true) {
        break flaky.fetch() catch |err| {
            if (try backoff.again(io, err, null)) continue;
            return err;
        };
    };
    try testing.expectEqual(3, got);
    try testing.expectEqual(2, FakeSleep.count);
    try testing.expectEqual(500, FakeSleep.asked[0].toMilliseconds());
    try testing.expectEqual(1000, FakeSleep.asked[1].toMilliseconds());
}

test retryAfter {
    const now: Io.Timestamp = .{ .nanoseconds = 784111777 * std.time.ns_per_s };
    try testing.expectEqual(120, retryAfter(" 120 ", now).?.toSeconds());
    try testing.expectEqual(0, retryAfter("0", now).?.toSeconds());
    try testing.expect(retryAfter("99999999999999999999999999", now).?.toSeconds() > 1 << 60);
    const date = "Sun, 06 Nov 1994 08:49:37 GMT"; // `now`
    try testing.expectEqual(0, retryAfter(date, now).?.nanoseconds);
    try testing.expectEqual(30, retryAfter("Sun, 06 Nov 1994 08:50:07 GMT", now).?.toSeconds());
    try testing.expectEqual(0, retryAfter("Sat, 05 Nov 1994 08:49:37 GMT", now).?.toSeconds());
    for ([_][]const u8{
        "",                              "-1",                            "1.5",
        "soon",                          "Sun, 06 Nov 1994 08:49:37 UTC", "Sun, 06 Foo 1994 08:49:37 GMT",
        "Sun, 06 Nov 1994 25:49:37 GMT", "Sun, 00 Nov 1994 08:49:37 GMT", "Sun  06 Nov 1994 08:49:37 GMT",
    }) |bad| try testing.expectEqual(null, retryAfter(bad, now));
}
