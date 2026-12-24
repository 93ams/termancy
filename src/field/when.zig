//! `When`: a point in time as people type it, `now`, `tomorrow 9am`, `in 2h`, `2 days ago`,
//! `next fri`, `2026-12-24T10:00`, resolved later against a given now and time zone.
//!
//! `When.parse` checks the text and keeps what it means; `resolve` turns that into seconds
//! since the Unix epoch. So a `When` follows the `parse` convention, and works as a flag
//! type (`--since yesterday`) and a configuration value alike, while the clock and the zone
//! stay the program's to give:
//!
//! ```zig
//! const since: field.When = try .parse("monday 14:30");
//! const seconds = since.resolve(now_seconds, &zone); // `zone.at(seconds)` gives the offset
//! ```
//!
//! What it reads (English words, any case; `fri` and `friday` alike):
//!
//! | text | meaning |
//! |---|---|
//! | `now` | now |
//! | `today`, `tomorrow`, `yesterday`, with an optional time | that day, at midnight or then |
//! | `9am`, `9:30pm`, `14:30`, `14:30:15`, `noon`, `midnight` | today at that time |
//! | `monday` (`mon`) ... with an optional time | the next such day, today included |
//! | `next fri`, `last fri`, with an optional time | the next after today, the last before |
//! | `next week`, `last month`, `next year`, `last day` | now, shifted by one |
//! | `in 2h`, `in 1h30m`, `in 3 days`, `+90m` | now plus a duration |
//! | `2 days ago`, `1h30m ago`, `-15m` | now minus a duration |
//! | `2026-12-24`, `2026-12-24 9am`, `2026-12-24T10:00`, `2026-12-24 10:00:30` | local wall time |
//! | `2026-12-24T10:00Z`, `2026-12-24T10:00:00+01:00` | an instant (RFC 3339) |
//! | `@1767225600` | seconds since the Unix epoch |
//!
//! A duration is `parseDuration`'s: `1h30m`, `90 minutes`, `2 days`, or ISO 8601
//! (`PT1H30M`, `P1DT2H`, `P2W`). A day is 24 hours, a week 7 days: `2 days ago` is 48 hours
//! ago even across a change to or from daylight saving time, while `tomorrow 9am` is 9:00
//! on the wall clock either way. Months and years are calendar ones (`next month` keeps the
//! day, clamped to the month's last). A wall time that a daylight-saving change skips or
//! repeats resolves by the offset in force an instant before.

const std = @import("std");

/// What `parse` fails with: text that is not one of the forms above.
pub const ParseError = error{ InvalidCharacter, Overflow };

/// A time of day.
pub const Clock = struct {
    hour: u8,
    minute: u8 = 0,
    second: u8 = 0,

    fn seconds(c: Clock) i64 {
        return @as(i64, c.hour) * 3600 + @as(i64, c.minute) * 60 + c.second;
    }
};

/// A calendar date.
pub const Date = struct { year: i32, month: u8, day: u8 };

/// A point in time, not yet resolved against a clock.
pub const When = struct {
    /// The text it was read from, for `format`.
    text: []const u8,
    anchor: Anchor = .now,
    /// For `today`, a weekday, or a local date: the time of day; midnight when null.
    time: ?Clock = null,
    /// Calendar months added after the anchor (a year is 12).
    months: i32 = 0,
    /// Seconds added last.
    seconds: i64 = 0,

    pub const Anchor = union(enum) {
        now,
        /// Seconds since the epoch: an RFC 3339 time with an offset, or `@<seconds>`.
        instant: i64,
        /// Local wall time on this date.
        date: Date,
        /// Today, plus this many days.
        today: i32,
        /// A weekday, 0 Sunday to 6 Saturday.
        weekday: struct { day: u3, which: enum { coming, next, last } },
    };

    /// Reads any of the forms in the table above.
    pub fn parse(text: []const u8) ParseError!When {
        var words: [6][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, text, " \t");
        while (it.next()) |word| {
            if (n == words.len) return error.InvalidCharacter;
            words[n] = word;
            n += 1;
        }
        if (n == 0) return error.InvalidCharacter;
        var w: When = .{ .text = text };
        try w.read(words[0..n]);
        return w;
    }

    fn read(w: *When, words: []const []const u8) ParseError!void {
        const first = words[0];
        if (words.len == 1) {
            if (eql(first, "now")) return;
            if (first[0] == '@') {
                w.anchor = .{ .instant = std.fmt.parseInt(i64, first[1..], 10) catch
                    return error.InvalidCharacter };
                return;
            }
            if (first[0] == '+' or first[0] == '-') {
                const span = try spanSeconds(first[1..]);
                w.seconds = if (first[0] == '-') -span else span;
                return;
            }
            if (try readIso(w, first)) return;
        }
        if (eql(first, "in")) {
            if (words.len < 2) return error.InvalidCharacter;
            w.seconds = try spanSeconds(try joined(words[1..]));
            return;
        }
        if (words.len >= 2 and eql(words[words.len - 1], "ago")) {
            w.seconds = -(try spanSeconds(try joined(words[0 .. words.len - 1])));
            return;
        }
        if (words.len == 2 and (eql(first, "next") or eql(first, "last"))) {
            const sign: i32 = if (eql(first, "next")) 1 else -1;
            if (eql(words[1], "day")) return w.shift(sign * 86400, 0);
            if (eql(words[1], "week")) return w.shift(sign * 7 * 86400, 0);
            if (eql(words[1], "month")) return w.shift(0, sign);
            if (eql(words[1], "year")) return w.shift(0, sign * 12);
        }
        var rest = words;
        if (eql(first, "today")) {
            w.anchor = .{ .today = 0 };
            rest = words[1..];
        } else if (eql(first, "tomorrow")) {
            w.anchor = .{ .today = 1 };
            rest = words[1..];
        } else if (eql(first, "yesterday")) {
            w.anchor = .{ .today = -1 };
            rest = words[1..];
        } else if ((eql(first, "next") or eql(first, "last")) and words.len >= 2) {
            const day = weekday(words[1]) orelse return error.InvalidCharacter;
            w.anchor = .{ .weekday = .{
                .day = day,
                .which = if (eql(first, "next")) .next else .last,
            } };
            rest = words[2..];
        } else if (weekday(first)) |day| {
            w.anchor = .{ .weekday = .{ .day = day, .which = .coming } };
            rest = words[1..];
        } else if (first.len == 10 and first[4] == '-') {
            w.anchor = .{ .date = try readDate(first) };
            rest = words[1..];
        } else {
            w.anchor = .{ .today = 0 };
        }
        if (rest.len == 0) return;
        const at = try joined(rest);
        w.time = try readClock(at);
    }

    fn shift(w: *When, seconds: i64, months: i32) void {
        w.seconds = seconds;
        w.months = months;
    }

    /// Seconds since the Unix epoch that this names, `now` being seconds since the epoch
    /// and `zone` the local time zone: seconds east of UTC as an integer (a fixed offset),
    /// or anything with `at(seconds) Offset` whose result has `.seconds` east of UTC (as
    /// `sys.timezone.Zone` does), so the offset is the one in force at the time named.
    pub fn resolve(w: When, now: i64, zone: anytype) i64 {
        var t: i64 = switch (w.anchor) {
            .now => now,
            .instant => |seconds| seconds,
            .date => |d| toUtc(daysFromCivil(d) * 86400 + clockOf(w), zone),
            .today => |days| toUtc((localDay(now, zone) + days) * 86400 + clockOf(w), zone),
            .weekday => |wd| day: {
                const today = localDay(now, zone);
                const current: i64 = @mod(today + 4, 7); // 1970-01-01 was a Thursday.
                const target: i64 = wd.day;
                const delta: i64 = switch (wd.which) {
                    .coming => @mod(target - current, 7),
                    .next => @mod(target - current - 1, 7) + 1,
                    .last => -(@mod(current - target - 1, 7) + 1),
                };
                break :day toUtc((today + delta) * 86400 + clockOf(w), zone);
            },
        };
        if (w.months != 0) {
            const local = t + offsetAt(zone, t);
            const day = @divFloor(local, 86400);
            var d = civilFromDays(day);
            const total = @as(i64, d.year) * 12 + (d.month - 1) + w.months;
            d.year = @intCast(@divFloor(total, 12));
            d.month = @intCast(@mod(total, 12) + 1);
            d.day = @min(d.day, daysIn(d.year, d.month));
            t = toUtc(daysFromCivil(d) * 86400 + @mod(local, 86400), zone);
        }
        return t + w.seconds;
    }

    /// Writes the text it was read from.
    pub fn format(w: When, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(w.text);
    }
};

fn clockOf(w: When) i64 {
    return if (w.time) |c| c.seconds() else 0;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Words joined without spaces: `1h 30m` and `2 days` read as one duration, `9:30 pm` as
/// one time.
fn joined(words: []const []const u8) ParseError![]const u8 {
    // The words are slices of one text: from the first's start to the last's end.
    const start = words[0].ptr;
    const last = words[words.len - 1];
    const len = @intFromPtr(last.ptr) + last.len - @intFromPtr(start);
    return start[0..len];
}

const weekdays = [_][]const u8{
    "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
};

fn weekday(word: []const u8) ?u3 {
    for (weekdays, 0..) |name, i| {
        if (eql(word, name) or (word.len >= 3 and word.len < name.len and
            std.ascii.startsWithIgnoreCase(name, word))) return @intCast(i);
    }
    return null;
}

/// `9am`, `9:30pm`, `9:30 pm`, `14:30`, `14:30:15`, `noon`, `midnight`.
fn readClock(text: []const u8) ParseError!Clock {
    if (eql(text, "noon")) return .{ .hour = 12 };
    if (eql(text, "midnight")) return .{ .hour = 0 };
    var body = std.mem.trimEnd(u8, text, " ");
    var meridiem: ?bool = null; // true for pm
    if (body.len > 2) {
        const tail = body[body.len - 2 ..];
        if (eql(tail, "am") or eql(tail, "pm")) {
            meridiem = eql(tail, "pm");
            body = std.mem.trimEnd(u8, body[0 .. body.len - 2], " ");
        }
    }
    var parts = std.mem.splitScalar(u8, body, ':');
    var fields: [3]u8 = .{ 0, 0, 0 };
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count == 3 or part.len == 0 or part.len > 2) return error.InvalidCharacter;
        if (count > 0 and part.len != 2) return error.InvalidCharacter;
        fields[count] = std.fmt.parseUnsigned(u8, part, 10) catch return error.InvalidCharacter;
    }
    if (count == 1 and meridiem == null) return error.InvalidCharacter; // `9` alone
    var hour = fields[0];
    if (meridiem) |pm| {
        if (hour < 1 or hour > 12) return error.Overflow;
        hour = (hour % 12) + @as(u8, if (pm) 12 else 0);
    }
    if (hour > 23 or fields[1] > 59 or fields[2] > 59) return error.Overflow;
    return .{ .hour = hour, .minute = fields[1], .second = fields[2] };
}

fn readDate(text: []const u8) ParseError!Date {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return error.InvalidCharacter;
    const year = std.fmt.parseUnsigned(u16, text[0..4], 10) catch return error.InvalidCharacter;
    const month = std.fmt.parseUnsigned(u8, text[5..7], 10) catch return error.InvalidCharacter;
    const day = std.fmt.parseUnsigned(u8, text[8..10], 10) catch return error.InvalidCharacter;
    if (month < 1 or month > 12 or day < 1 or day > daysIn(year, month)) return error.Overflow;
    return .{ .year = year, .month = month, .day = day };
}

/// `2026-12-24`, `2026-12-24T10:00[:00][Z|+01:00]`: true when `text` is one, filling `w`.
fn readIso(w: *When, text: []const u8) ParseError!bool {
    if (text.len < 10 or text[4] != '-') return false;
    const date = try readDate(text[0..10]);
    if (text.len == 10) {
        w.anchor = .{ .date = date };
        return true;
    }
    if (text[10] != 'T' and text[10] != 't') return error.InvalidCharacter;
    var rest = text[11..];
    var offset: ?i64 = null;
    if (rest.len > 0 and (rest[rest.len - 1] == 'Z' or rest[rest.len - 1] == 'z')) {
        offset = 0;
        rest = rest[0 .. rest.len - 1];
    } else if (rest.len > 6 and (rest[rest.len - 6] == '+' or rest[rest.len - 6] == '-')) {
        const sign = rest[rest.len - 6];
        const zone = rest[rest.len - 5 ..];
        if (zone[2] != ':') return error.InvalidCharacter;
        const h = std.fmt.parseUnsigned(u8, zone[0..2], 10) catch return error.InvalidCharacter;
        const m = std.fmt.parseUnsigned(u8, zone[3..5], 10) catch return error.InvalidCharacter;
        if (h > 23 or m > 59) return error.Overflow;
        const minutes = @as(i64, h) * 60 + m;
        offset = (if (sign == '-') -minutes else minutes) * 60;
        rest = rest[0 .. rest.len - 6];
    }
    if (std.mem.indexOfScalar(u8, rest, '.')) |dot| rest = rest[0..dot]; // fractions dropped
    if (std.mem.indexOfAny(u8, rest, "apAP") != null) return error.InvalidCharacter;
    const clock = try readClock(rest);
    if (offset) |o| {
        w.anchor = .{ .instant = daysFromCivil(date) * 86400 + clock.seconds() - o };
    } else {
        w.anchor = .{ .date = date };
        w.time = clock;
    }
    return true;
}

fn spanSeconds(text: []const u8) ParseError!i64 {
    const ns = try parseDuration(text);
    return @intCast(ns / std.time.ns_per_s);
}

const units = [_]struct { []const []const u8, u64 }{
    .{ &.{ "ns", "nanosecond", "nanoseconds" }, 1 },
    .{ &.{ "us", "microsecond", "microseconds" }, std.time.ns_per_us },
    .{ &.{ "ms", "millisecond", "milliseconds" }, std.time.ns_per_ms },
    .{ &.{ "s", "sec", "secs", "second", "seconds" }, std.time.ns_per_s },
    .{ &.{ "m", "min", "mins", "minute", "minutes" }, std.time.ns_per_min },
    .{ &.{ "h", "hr", "hrs", "hour", "hours" }, std.time.ns_per_hour },
    .{ &.{ "d", "day", "days" }, std.time.ns_per_day },
    .{ &.{ "w", "week", "weeks" }, std.time.ns_per_week },
};

/// Nanoseconds in a span of time: `<number><unit>` terms (`1h30m`, `1.5s`, `90 minutes`,
/// `2 days`, units `ns` `us` `ms` `s` `m` `h` `d` `w` or their English words), or
/// ISO 8601 (`PT1H30M`, `P1DT12H`, `P2W`; a day is 24 hours, and years and months, which
/// have no fixed length, are refused).
pub fn parseDuration(text: []const u8) ParseError!u64 {
    if (text.len > 1 and (text[0] == 'P' or text[0] == 'p')) return isoDuration(text[1..]);
    if (text.len == 0) return error.InvalidCharacter;
    var total: u64 = 0;
    var rest = std.mem.trim(u8, text, " ");
    if (rest.len == 0) return error.InvalidCharacter;
    while (rest.len > 0) {
        const number_len = numberLength(rest);
        if (number_len == 0) return error.InvalidCharacter;
        const after = std.mem.trimStart(u8, rest[number_len..], " ");
        var unit_len: usize = 0;
        while (unit_len < after.len and std.ascii.isAlphabetic(after[unit_len])) unit_len += 1;
        const scale = unitScale(after[0..unit_len]) orelse return error.InvalidCharacter;
        total = std.math.add(u64, total, try scaled(rest[0..number_len], scale)) catch
            return error.Overflow;
        rest = std.mem.trimStart(u8, after[unit_len..], " ,");
        if (std.mem.startsWith(u8, rest, "and ")) rest = rest[4..];
    }
    return total;
}

fn unitScale(unit: []const u8) ?u64 {
    for (units) |u| for (u[0]) |name| {
        if (eql(name, unit)) return u[1];
    };
    return null;
}

fn isoDuration(text: []const u8) ParseError!u64 {
    var total: u64 = 0;
    var in_time = false;
    var rest = text;
    if (rest.len == 0) return error.InvalidCharacter;
    while (rest.len > 0) {
        if (rest[0] == 'T' or rest[0] == 't') {
            if (in_time) return error.InvalidCharacter;
            in_time = true;
            rest = rest[1..];
            if (rest.len == 0) return error.InvalidCharacter;
            continue;
        }
        const number_len = numberLength(rest);
        if (number_len == 0 or number_len == rest.len) return error.InvalidCharacter;
        const designator = std.ascii.toUpper(rest[number_len]);
        const scale: u64 = if (in_time) switch (designator) {
            'H' => std.time.ns_per_hour,
            'M' => std.time.ns_per_min,
            'S' => std.time.ns_per_s,
            else => return error.InvalidCharacter,
        } else switch (designator) {
            'D' => std.time.ns_per_day,
            'W' => std.time.ns_per_week,
            else => return error.InvalidCharacter, // `Y` and `M` have no fixed length.
        };
        total = std.math.add(u64, total, try scaled(rest[0..number_len], scale)) catch
            return error.Overflow;
        rest = rest[number_len + 1 ..];
    }
    return total;
}

fn numberLength(text: []const u8) usize {
    var i: usize = 0;
    var dot = false;
    while (i < text.len) : (i += 1) {
        if (std.ascii.isDigit(text[i])) continue;
        if (text[i] == '.' and !dot) {
            dot = true;
            continue;
        }
        break;
    }
    return i;
}

fn scaled(number: []const u8, scale: u64) ParseError!u64 {
    const dot = std.mem.indexOfScalar(u8, number, '.') orelse number.len;
    if (dot == 0 and number.len == 1) return error.InvalidCharacter;
    const whole = if (dot == 0) 0 else std.fmt.parseUnsigned(u64, number[0..dot], 10) catch
        return error.Overflow;
    var result = std.math.mul(u64, whole, scale) catch return error.Overflow;
    if (dot < number.len) {
        var fraction_scale = scale;
        for (number[dot + 1 ..]) |digit| {
            fraction_scale /= 10;
            result = std.math.add(u64, result, (digit - '0') * fraction_scale) catch
                return error.Overflow;
        }
    }
    return result;
}

fn offsetAt(zone: anytype, t: i64) i64 {
    const Z = @TypeOf(zone);
    if (@typeInfo(Z) == .int or @typeInfo(Z) == .comptime_int) return zone;
    return zone.at(t).seconds;
}

/// The instant whose local wall time is `wall` (seconds since the epoch, on the wall): by
/// the offset a day before, if that gives it, else by the one a day after; a wall time a
/// change skips takes the offset before it.
/// shortcut: assumes a zone changes offset at most once in two days, as every tzdb zone does.
fn toUtc(wall: i64, zone: anytype) i64 {
    const before = offsetAt(zone, wall - 86400);
    const early = wall - before;
    if (offsetAt(zone, early) == before) return early;
    const after = offsetAt(zone, wall + 86400);
    const late = wall - after;
    if (offsetAt(zone, late) == after) return late;
    return early;
}

fn localDay(now: i64, zone: anytype) i64 {
    return @divFloor(now + offsetAt(zone, now), 86400);
}

fn isLeap(year: i32) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

fn daysIn(year: i32, month: u8) u8 {
    return switch (month) {
        2 => if (isLeap(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days since 1970-01-01 (Howard Hinnant's algorithm).
fn daysFromCivil(d: Date) i64 {
    const y: i64 = @as(i64, d.year) - @intFromBool(d.month <= 2);
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const m: i64 = d.month;
    const day_of_year = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + d.day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

fn civilFromDays(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const day_of_era = z - era * 146097;
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) +
        @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
    const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100));
    const mp = @divFloor(5 * day_of_year + 2, 153);
    const day: u8 = @intCast(day_of_year - @divFloor(153 * mp + 2, 5) + 1);
    const month: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const year = year_of_era + era * 400 + @intFromBool(month <= 2);
    return .{ .year = @intCast(year), .month = month, .day = day };
}

const testing = std.testing;

/// 2026-12-23T15:20:00Z, a Wednesday.
const t0: i64 = 1798039200;

fn resolveAt(text: []const u8, zone: anytype) !i64 {
    return (try When.parse(text)).resolve(t0, zone);
}

fn utc(comptime text: []const u8) i64 {
    const w = When.parse(text ++ "Z") catch unreachable;
    return w.anchor.instant;
}

test "relative to a fixed now, in UTC" {
    try testing.expectEqual(utc("2026-12-23T15:20:00"), t0);
    const cases = [_]struct { []const u8, i64 }{
        .{ "now", t0 },
        .{ "today", utc("2026-12-23T00:00") },
        .{ "Tomorrow 9am", utc("2026-12-24T09:00") },
        .{ "yesterday", utc("2026-12-22T00:00") },
        .{ "yesterday 9:30 pm", utc("2026-12-22T21:30") },
        .{ "noon", utc("2026-12-23T12:00") },
        .{ "12am", utc("2026-12-23T00:00") },
        .{ "12pm", utc("2026-12-23T12:00") },
        .{ "in 2h", t0 + 2 * 3600 },
        .{ "in 1h30m", t0 + 90 * 60 },
        .{ "in 1h 30m", t0 + 90 * 60 },
        .{ "2 days ago", t0 - 2 * 86400 },
        .{ "90 minutes ago", t0 - 90 * 60 },
        .{ "+15m", t0 + 15 * 60 },
        .{ "-PT1H", t0 - 3600 },
        .{ "in P1DT2H", t0 + 26 * 3600 },
        .{ "next fri", utc("2026-12-25T00:00") },
        .{ "next wed", utc("2026-12-30T00:00") },
        .{ "wednesday", utc("2026-12-23T00:00") },
        .{ "last wed", utc("2026-12-16T00:00") },
        .{ "last fri 18:00", utc("2026-12-18T18:00") },
        .{ "monday 14:30", utc("2026-12-28T14:30") },
        .{ "last week", t0 - 7 * 86400 },
        .{ "next month", utc("2027-01-23T15:20") },
        .{ "last year", utc("2025-12-23T15:20") },
        .{ "2026-12-24", utc("2026-12-24T00:00") },
        .{ "2026-12-24T10:00", utc("2026-12-24T10:00") },
        .{ "2026-12-24 10:00:30", utc("2026-12-24T10:00:30") },
        .{ "2026-12-24 9am", utc("2026-12-24T09:00") },
        .{ "2026-12-24T10:00:00+01:00", utc("2026-12-24T09:00") },
        .{ "2026-12-24T10:00:00.250-02:30", utc("2026-12-24T12:30") },
        .{ "@1767225600", 1767225600 },
    };
    for (cases) |case| {
        const got = resolveAt(case[0], 0) catch |err| {
            std.debug.print("{s}: {t}\n", .{ case[0], err });
            return err;
        };
        if (got != case[1]) std.debug.print("{s}: {d}, want {d}\n", .{ case[0], got, case[1] });
        try testing.expectEqual(case[1], got);
    }
}

test "what is not a time" {
    for ([_][]const u8{
        "",              "soon",               "in",            "ago",
        "9",             "25:00",              "13pm",          "2026-02-30",
        "2026-13-01",    "next",               "next blursday", "in 2 fortnights",
        "tomorrow at",   "P1Y",                "PT",            "@x",
        "a b c d e f g", "2026-12-24T10:00+1",
    }) |text| {
        if (When.parse(text)) |w| {
            std.debug.print("{s}: parsed as {any}\n", .{ text, w.anchor });
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "a fixed offset: the local day and wall time" {
    // 2026-12-23T15:20Z is 2026-12-24T00:20 at +09:00: already tomorrow there.
    try testing.expectEqual(utc("2026-12-24T00:00"), try resolveAt("today 9am", 9 * 3600));
    try testing.expectEqual(utc("2026-12-24T15:00"), try resolveAt("tomorrow", 9 * 3600));
}

/// Central European Time: +1, and +2 from the last Sunday of March 01:00Z to the last
/// Sunday of October 01:00Z (2027: March 28, October 31).
const Cet = struct {
    const Offset = struct { seconds: i32 };
    fn at(_: *const Cet, t: i64) Offset {
        const start = utc("2027-03-28T01:00");
        const stop = utc("2027-10-31T01:00");
        return .{ .seconds = if (t >= start and t < stop) 7200 else 3600 };
    }
};

test "the offset in force at the time named, across daylight saving time" {
    const zone: Cet = .{};
    const w: When = try .parse("2027-03-29 9am"); // the day after the change
    try testing.expectEqual(utc("2027-03-29T07:00"), w.resolve(t0, &zone));
    const before: When = try .parse("2027-03-27 9am");
    try testing.expectEqual(utc("2027-03-27T08:00"), before.resolve(t0, &zone));
    // 02:30 does not exist on 2027-03-28: the offset before the change applies.
    const skipped: When = try .parse("2027-03-28 2:30am");
    try testing.expectEqual(utc("2027-03-28T01:30"), skipped.resolve(t0, &zone));
    // A day is 24 hours: across the change, `1 day ago` is not the same wall time.
    const after = utc("2027-03-28T12:00");
    const back = (try When.parse("1 day ago")).resolve(after, &zone);
    try testing.expectEqual(after - 86400, back);
    const yesterday = (try When.parse("yesterday 12:00")).resolve(after, &zone);
    try testing.expectEqual(utc("2027-03-27T11:00"), yesterday);
}

test "next month keeps the day, clamped to the month's last" {
    const jan31 = utc("2027-01-31T10:00");
    const next: When = try .parse("next month");
    try testing.expectEqual(utc("2027-02-28T10:00"), next.resolve(jan31, 0));
    const last: When = try .parse("last month");
    try testing.expectEqual(utc("2026-12-31T10:00"), last.resolve(jan31, 0));
}

test parseDuration {
    const h = std.time.ns_per_hour;
    try testing.expectEqual(90 * std.time.ns_per_min, try parseDuration("1h30m"));
    try testing.expectEqual(90 * std.time.ns_per_min, try parseDuration("PT1H30M"));
    try testing.expectEqual(36 * h, try parseDuration("P1DT12H"));
    try testing.expectEqual(14 * 24 * h, try parseDuration("P2W"));
    try testing.expectEqual(2 * 24 * h, try parseDuration("2 days"));
    try testing.expectEqual(1500 * std.time.ns_per_ms, try parseDuration("1.5s"));
    const both = try parseDuration("3 hours and 5 minutes");
    try testing.expectEqual(3 * h + 5 * std.time.ns_per_min, both);
    for ([_][]const u8{ "", "P", "P1Y", "P1M", "PT1D", "1x", "h", "1h30" }) |bad| {
        try testing.expect(std.meta.isError(parseDuration(bad)));
    }
}

test "format writes the text it was read from" {
    var buffer: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{try When.parse("next fri 9am")});
    try testing.expectEqualStrings("next fri 9am", w.buffered());
}
