//! The text that stands for `Timestamp`, `Duration`, and `FieldMask` in JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;
const timezone = @import("../system/timezone.zig");

/// Seconds, and nanoseconds of the same sign.
pub const Time = struct { seconds: i64 = 0, nanos: i32 = 0 };

/// 0001-01-01T00:00:00Z and 9999-12-31T23:59:59Z.
const first_second = -62_135_596_800;
const last_second = 253_402_300_799;
const longest_duration = 315_576_000_000;
const seconds_per_day = std.time.s_per_day;

/// `1972-01-01T10:00:20.021Z`, or null for what no timestamp may be.
pub fn timestampText(arena: Allocator, t: Time) Allocator.Error!?[]const u8 {
    if (t.seconds < first_second or t.seconds > last_second) return null;
    if (t.nanos < 0 or t.nanos >= std.time.ns_per_s) return null;
    const second: u32 = @intCast(@mod(t.seconds, seconds_per_day));
    // From the days since 0000-03-01: https://howardhinnant.github.io/date_algorithms.html
    const days = @divFloor(t.seconds, seconds_per_day) + 719_468;
    const era: u32 = @intCast(@divFloor(days, 146_097));
    const day_of_era: u32 = @intCast(@mod(days, 146_097));
    const year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 -
        day_of_era / 146_096) / 365;
    const day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    const shifted = (5 * day_of_year + 2) / 153;
    const month = if (shifted < 10) shifted + 3 else shifted - 9;
    const year = year_of_era + era * 400 + @intFromBool(month <= 2);
    const day = day_of_year - (153 * shifted + 2) / 5 + 1;
    return try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{s}Z", .{
        year,
        month,
        day,
        second / 3600,
        second / 60 % 60,
        second % 60,
        try fraction(arena, @intCast(t.nanos)),
    });
}

pub fn parseTimestamp(text: []const u8) ?Time {
    if (text.len < "1972-01-01T10:00:20Z".len) return null;
    for ("0000-00-00T00:00:00", text[0..19]) |form, c| {
        if (if (form == '0') !std.ascii.isDigit(c) else c != form) return null;
    }
    const year = digits(text[0..4]);
    const month: u8 = @intCast(digits(text[5..7]));
    const day: u8 = @intCast(digits(text[8..10]));
    const hour = digits(text[11..13]);
    const minute = digits(text[14..16]);
    const second = digits(text[17..19]);
    if (year == 0 or month == 0 or month > 12 or day == 0) return null;
    if (day > timezone.daysInMonth(year, month)) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;
    var rest = text[19..];
    var nanos: u32 = 0;
    if (rest[0] == '.') {
        const end = std.mem.findNone(u8, rest[1..], "0123456789") orelse return null;
        nanos = parseFraction(rest[1..][0..end]) orelse return null;
        rest = rest[1 + end ..];
    }
    var offset: i64 = 0;
    if (!std.mem.eql(u8, rest, "Z")) {
        if (rest.len != "+00:00".len or rest[3] != ':') return null;
        for ([_]usize{ 1, 2, 4, 5 }) |i| if (!std.ascii.isDigit(rest[i])) return null;
        const h = digits(rest[1..3]);
        const m = digits(rest[4..6]);
        if (h > 23 or m > 59) return null;
        offset = 60 * @as(i64, 60 * h + m);
        switch (rest[0]) {
            '+' => {},
            '-' => offset = -offset,
            else => return null,
        }
    }
    const seconds = timezone.daysFromCivil(year, month, day) * seconds_per_day +
        (hour * 60 + minute) * 60 + second - offset;
    if (seconds < first_second or seconds > last_second) return null;
    return .{ .seconds = seconds, .nanos = @intCast(nanos) };
}

/// `1.000340012s`, or null for what no duration may be.
pub fn durationText(arena: Allocator, t: Time) Allocator.Error!?[]const u8 {
    if (@abs(t.seconds) > longest_duration or @abs(t.nanos) >= std.time.ns_per_s) return null;
    if ((t.seconds < 0 and t.nanos > 0) or (t.seconds > 0 and t.nanos < 0)) return null;
    return try std.fmt.allocPrint(arena, "{s}{d}{s}s", .{
        if (t.seconds < 0 or t.nanos < 0) "-" else "",
        @abs(t.seconds),
        try fraction(arena, @abs(t.nanos)),
    });
}

pub fn parseDuration(text: []const u8) ?Time {
    if (!std.mem.endsWith(u8, text, "s")) return null;
    const is_negative = text[0] == '-';
    const number = text[@intFromBool(is_negative) .. text.len - 1];
    const end = std.mem.findScalar(u8, number, '.') orelse number.len;
    if (end == 0 or end > 12) return null;
    for (number[0..end]) |c| if (!std.ascii.isDigit(c)) return null;
    const seconds = std.fmt.parseInt(i64, number[0..end], 10) catch unreachable;
    if (seconds > longest_duration) return null;
    const nanos = if (end < number.len) parseFraction(number[end + 1 ..]) orelse return null else 0;
    const signed: i32 = @intCast(nanos);
    return if (is_negative)
        .{ .seconds = -seconds, .nanos = -signed }
    else
        .{ .seconds = seconds, .nanos = signed };
}

/// Nothing, or a point and 3, 6, or 9 digits.
fn fraction(arena: Allocator, nanos: u32) Allocator.Error![]const u8 {
    if (nanos == 0) return "";
    if (nanos % 1_000_000 == 0) return std.fmt.allocPrint(arena, ".{d:0>3}", .{nanos / 1_000_000});
    if (nanos % 1000 == 0) return std.fmt.allocPrint(arena, ".{d:0>6}", .{nanos / 1000});
    return std.fmt.allocPrint(arena, ".{d:0>9}", .{nanos});
}

fn parseFraction(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 9) return null;
    var nanos: u32 = 0;
    for (0..9) |i| {
        const c = if (i < text.len) text[i] else '0';
        if (!std.ascii.isDigit(c)) return null;
        nanos = nanos * 10 + (c - '0');
    }
    return nanos;
}

fn digits(text: []const u8) u32 {
    var number: u32 = 0;
    for (text) |c| number = number * 10 + (c - '0');
    return number;
}

/// Appends `foo_bar.baz` as `fooBar.baz`; false for one that would not come back the same.
pub fn appendCamel(
    arena: Allocator,
    out: *std.ArrayList(u8),
    path: []const u8,
) Allocator.Error!bool {
    var i: usize = 0;
    while (i < path.len) : (i += 1) switch (path[i]) {
        '_' => {
            i += 1;
            if (i == path.len or !std.ascii.isLower(path[i])) return false;
            try out.append(arena, std.ascii.toUpper(path[i]));
        },
        'a'...'z', '0'...'9', '.' => |c| try out.append(arena, c),
        else => return false,
    };
    return true;
}

/// `fooBar.baz` as `foo_bar.baz`, or null when no field is called so.
pub fn snake(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |c| switch (c) {
        'A'...'Z' => try out.appendSlice(arena, &.{ '_', std.ascii.toLower(c) }),
        'a'...'z', '0'...'9', '.' => try out.append(arena, c),
        else => return null,
    };
    return out.items;
}

const testing = std.testing;

test "timestamps and durations" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_]struct { i64, i32, []const u8 }{
        .{ 0, 0, "1970-01-01T00:00:00Z" },
        .{ first_second, 0, "0001-01-01T00:00:00Z" },
        .{ last_second, 999_999_999, "9999-12-31T23:59:59.999999999Z" },
        .{ -1, 1_000_000, "1969-12-31T23:59:59.001Z" },
        .{ 951_782_400, 1000, "2000-02-29T00:00:00.000001Z" },
    }) |case| {
        const time: Time = .{ .seconds = case[0], .nanos = case[1] };
        try testing.expectEqualStrings(case[2], (try timestampText(arena, time)).?);
        try testing.expectEqual(time, parseTimestamp(case[2]).?);
    }
    try testing.expectEqual(0, parseTimestamp("1970-01-01T05:30:00+05:30").?.seconds);
    try testing.expectEqual(3600, parseTimestamp("1970-01-01T00:00:00-01:00").?.seconds);
    // Each day is the one before it and one.
    var random: std.Random.DefaultPrng = .init(testing.random_seed);
    for (0..1000) |_| {
        const seconds = random.random().intRangeAtMost(i64, first_second, last_second);
        const text = (try timestampText(arena, .{ .seconds = seconds })).?;
        try testing.expectEqual(seconds, parseTimestamp(text).?.seconds);
    }
    for ([_][]const u8{
        "",
        "1970-01-01T00:00:00",
        "1970-01-01t00:00:00z",
        "1970-02-30T00:00:00Z",
        "1970-01-01T24:00:00Z",
        "1970-01-01 00:00:00Z",
        "1970-01-01T00:00:00.Z",
        "1970-01-01T00:00:00.1",
        "0000-01-01T00:00:00Z",
        "0001-01-01T00:00:00+00:01",
        "1970-01-01T00:00:00.1+00:00Z",
        "1970-01-01T00:00:00+0000",
        "1970-01-01T00:00:00.1234567890Z",
    }) |text| try testing.expectEqual(null, parseTimestamp(text));
    for ([_]Time{
        .{ .seconds = last_second + 1 }, .{ .seconds = first_second - 1 }, .{ .nanos = -1 },
        .{ .nanos = 1_000_000_000 },
    }) |time| try testing.expectEqual(null, try timestampText(arena, time));

    for ([_]struct { i64, i32, []const u8 }{
        .{ 0, 0, "0s" },
        .{ 1, 340_012, "1.000340012s" },
        .{ 0, -500_000_000, "-0.500s" },
        .{ -longest_duration, -1000, "-315576000000.000001s" },
    }) |case| {
        const time: Time = .{ .seconds = case[0], .nanos = case[1] };
        try testing.expectEqualStrings(case[2], (try durationText(arena, time)).?);
        try testing.expectEqual(time, parseDuration(case[2]).?);
    }
    for ([_][]const u8{
        "",              "s",             "1", "-s", ".5s", "1.s", "+1s", "1_0s", "1 s", "1.-1s", //
        "1.0000000001s", "315576000001s",
    }) |text| try testing.expectEqual(null, parseDuration(text));
    for ([_]Time{
        .{ .seconds = 1, .nanos = -1 },       .{ .seconds = -1, .nanos = 1 },
        .{ .seconds = std.math.minInt(i64) }, .{ .nanos = std.math.minInt(i32) },
    }) |time| try testing.expectEqual(null, try durationText(arena, time));
}

test "paths of fields" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var out: std.ArrayList(u8) = .empty;
    try testing.expect(try appendCamel(arena, &out, "foo_bar.baz2.q_x"));
    try testing.expectEqualStrings("fooBar.baz2.qX", out.items);
    try testing.expectEqualStrings("foo_bar.baz2.q_x", (try snake(arena, out.items)).?);
    for ([_][]const u8{ "fooBar", "foo_", "foo__bar", "foo_3", "a,b" }) |path|
        try testing.expect(!try appendCamel(arena, &out, path));
    try testing.expectEqual(null, try snake(arena, "foo_bar"));
}
