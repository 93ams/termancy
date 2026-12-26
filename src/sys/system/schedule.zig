//! When a scheduled program runs (`service.Service.schedule`): every so many minutes or
//! hours, or at a time of day on some days of the week, by the local clock.
//!
//! systemd, launchd, and Task Scheduler can each say much that the others cannot. A
//! `Schedule` is what all three say exactly, so a program runs at the same times on each;
//! anything else is an error, never the nearest thing:
//!
//! - "every" counts on the clock's face, not from when the last run ended: `every 15m` is
//!   :00, :15, :30, and :45 of each hour, so it must divide an hour (or a day), and
//!   `every 45m` is refused;
//! - no day of the month, seconds, or random delay.

const std = @import("std");
const Io = std.Io;

/// A day of the week.
pub const Weekday = enum { monday, tuesday, wednesday, thursday, friday, saturday, sunday };

/// Days of the week.
pub const Days = std.EnumSet(Weekday);

/// When to run. As text, which `parse` reads and `format` writes, and so what a flag or a
/// setting of this type takes: `every 15m`, `every 6h`, `03:00`, `mon 09:30`,
/// `mon-fri,sun 18:00`.
pub const Schedule = union(enum) {
    /// Every so many minutes from the top of each hour: 1 to 30, and a divisor of 60.
    every_minutes: u8,
    /// On the hour, every so many hours from midnight: 1 to 12, and a divisor of 24.
    every_hours: u8,
    /// At a time of day.
    at: At,

    pub const At = struct {
        /// 0 to 23.
        hour: u8,
        /// 0 to 59.
        minute: u8 = 0,
        days: Days = .full,
    };

    pub const Error = error{
        /// Not a schedule as this type writes one.
        InvalidSchedule,
        /// Not one all of systemd, launchd, and Task Scheduler can express: an interval
        /// that does not divide the hour or the day, a time that does not exist, or no day.
        UnsupportedSchedule,
    };

    /// Checks a schedule built by hand; what `parse` returns is good.
    pub fn validate(schedule: Schedule) error{UnsupportedSchedule}!void {
        const ok = switch (schedule) {
            .every_minutes => |n| n > 0 and n < 60 and 60 % n == 0,
            .every_hours => |n| n > 0 and n < 24 and 24 % n == 0,
            .at => |at| at.hour < 24 and at.minute < 60 and at.days.count() > 0,
        };
        if (!ok) return error.UnsupportedSchedule;
    }

    /// Reads the text form, ignoring case; days are at least three letters of a name.
    pub fn parse(text: []const u8) Error!Schedule {
        var words = std.mem.tokenizeAny(u8, text, " \t");
        const first = words.next() orelse return error.InvalidSchedule;
        const second = words.next();
        if (words.next() != null) return error.InvalidSchedule;
        const schedule: Schedule = if (std.ascii.eqlIgnoreCase(first, "every")) every: {
            const interval = second orelse return error.InvalidSchedule;
            const n = std.fmt.parseUnsigned(u32, interval[0 .. interval.len - 1], 10) catch
                return error.InvalidSchedule;
            const small = std.math.cast(u8, n) orelse return error.UnsupportedSchedule;
            break :every switch (std.ascii.toLower(interval[interval.len - 1])) {
                'm' => .{ .every_minutes = small },
                'h' => .{ .every_hours = small },
                else => return error.InvalidSchedule,
            };
        } else at: {
            const time = second orelse first;
            const colon = std.mem.indexOfScalar(u8, time, ':') orelse return error.InvalidSchedule;
            if (time.len != colon + 3) return error.InvalidSchedule;
            break :at .{ .at = .{
                .hour = std.fmt.parseUnsigned(u8, time[0..colon], 10) catch
                    return error.InvalidSchedule,
                .minute = std.fmt.parseUnsigned(u8, time[colon + 1 ..], 10) catch
                    return error.InvalidSchedule,
                .days = if (second == null) .full else try parseDays(first),
            } };
        };
        try schedule.validate();
        return schedule;
    }

    /// `parse` at compile time, where a schedule that cannot be is a compile error.
    pub fn of(comptime text: []const u8) Schedule {
        return comptime parse(text) catch |err| @compileError(switch (err) {
            error.InvalidSchedule => "not a schedule: " ++ text ++
                " (every 15m, every 6h, 03:00, mon,fri 09:30)",
            error.UnsupportedSchedule => "not a schedule systemd, launchd, and Task " ++
                "Scheduler can all express: " ++ text,
        });
    }

    /// Writes the text form.
    pub fn format(schedule: Schedule, w: *Io.Writer) Io.Writer.Error!void {
        switch (schedule) {
            .every_minutes => |n| try w.print("every {d}m", .{n}),
            .every_hours => |n| try w.print("every {d}h", .{n}),
            .at => |at| {
                if (at.days.count() < 7) {
                    try writeDays(w, at.days, ",");
                    try w.writeByte(' ');
                }
                try w.print("{d:0>2}:{d:0>2}", .{ at.hour, at.minute });
            },
        }
    }

    /// systemd's `OnCalendar=` for it.
    pub fn writeOnCalendar(schedule: Schedule, w: *Io.Writer) Io.Writer.Error!void {
        switch (schedule) {
            .every_minutes => |n| try w.print("*-*-* *:00/{d}:00", .{n}),
            .every_hours => |n| try w.print("*-*-* 00/{d}:00:00", .{n}),
            .at => |at| {
                if (at.days.count() < 7) {
                    try writeDays(w, at.days, ",");
                    try w.writeByte(' ');
                }
                try w.print("*-*-* {d:0>2}:{d:0>2}:00", .{ at.hour, at.minute });
            },
        }
    }

    /// launchd's `StartCalendarInterval` array for it, indented to stand in the top `dict`.
    pub fn writeCalendarIntervals(schedule: Schedule, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll("  <key>StartCalendarInterval</key>\n  <array>\n");
        switch (schedule) {
            .every_minutes => |n| {
                var minute: u8 = 0;
                while (minute < 60) : (minute += n) try writeInterval(w, null, null, minute);
            },
            .every_hours => |n| {
                var hour: u8 = 0;
                while (hour < 24) : (hour += n) try writeInterval(w, null, hour, 0);
            },
            .at => |at| if (at.days.count() == 7) {
                try writeInterval(w, null, at.hour, at.minute);
            } else {
                var days = at.days.iterator();
                while (days.next()) |day| try writeInterval(w, day, at.hour, at.minute);
            },
        }
        try w.writeAll("  </array>\n");
    }

    /// Task Scheduler's triggers for it, each starting at its first time after `now`
    /// (seconds since the epoch, by the local clock): none is in the past, which
    /// `StartWhenAvailable` could take for a missed run.
    pub fn writeTriggers(schedule: Schedule, now: i64, w: *Io.Writer) Io.Writer.Error!void {
        const minute_s = 60;
        const day_s = std.time.s_per_day;
        switch (schedule) {
            .every_minutes => |n| {
                const step = @as(i64, n) * minute_s;
                try w.writeAll("    <TimeTrigger>\n      <StartBoundary>");
                try writeLocal(w, (@divFloor(now, step) + 1) * step);
                try w.print("</StartBoundary>\n      <Repetition>\n" ++
                    "        <Interval>PT{d}M</Interval>\n      </Repetition>\n" ++
                    "    </TimeTrigger>\n", .{n});
            },
            // A trigger for each hour: one that repeats counts hours gone by, which the
            // clock's change in spring and autumn moves.
            .every_hours => |n| {
                var hour: i64 = 0;
                while (hour < 24) : (hour += n) {
                    try writeCalendarTrigger(w, nextAt(now, hour * 60 * minute_s, day_s), .full);
                }
            },
            .at => |at| {
                const time = (@as(i64, at.hour) * 60 + at.minute) * minute_s;
                try writeCalendarTrigger(w, nextAt(now, time, day_s), at.days);
            },
        }
    }
};

/// The first `time` of a day after `now`.
fn nextAt(now: i64, time: i64, day_s: i64) i64 {
    const today = @divFloor(now, day_s) * day_s + time;
    return if (today > now) today else today + day_s;
}

/// `mon`, `mon,fri`, `mon-fri,sun`.
fn parseDays(text: []const u8) error{InvalidSchedule}!Days {
    var days: Days = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const dash = std.mem.indexOfScalar(u8, part, '-');
        var day = try parseDay(part[0 .. dash orelse part.len]);
        const last = if (dash) |d| try parseDay(part[d + 1 ..]) else day;
        // `sat-mon` goes past the end of the week.
        while (true) : (day = @fromBackingInt(@intCast((@as(u8, @backingInt(day)) + 1) % 7))) {
            days.insert(day);
            if (day == last) break;
        }
    }
    return days;
}

fn parseDay(text: []const u8) error{InvalidSchedule}!Weekday {
    if (text.len >= 3) for (std.enums.values(Weekday)) |day| {
        if (std.ascii.startsWithIgnoreCase(@tagName(day), text)) return day;
    };
    return error.InvalidSchedule;
}

/// `Mon,Fri`, as systemd spells them (and `parse` reads).
fn writeDays(w: *Io.Writer, days: Days, separator: []const u8) Io.Writer.Error!void {
    var it = days.iterator();
    var first = true;
    while (it.next()) |day| : (first = false) {
        if (!first) try w.writeAll(separator);
        const name = @tagName(day);
        try w.print("{c}{s}", .{ std.ascii.toUpper(name[0]), name[1..3] });
    }
}

fn writeInterval(w: *Io.Writer, day: ?Weekday, hour: ?u8, minute: u8) Io.Writer.Error!void {
    try w.writeAll("    <dict>\n");
    // launchd counts from Sunday, 0.
    if (day) |d| try writeInteger(w, "Weekday", (@as(u8, @backingInt(d)) + 1) % 7);
    if (hour) |h| try writeInteger(w, "Hour", h);
    try writeInteger(w, "Minute", minute);
    try w.writeAll("    </dict>\n");
}

fn writeInteger(w: *Io.Writer, key: []const u8, value: u8) Io.Writer.Error!void {
    try w.print("      <key>{s}</key>\n      <integer>{d}</integer>\n", .{ key, value });
}

fn writeCalendarTrigger(w: *Io.Writer, start: i64, days: Days) Io.Writer.Error!void {
    try w.writeAll("    <CalendarTrigger>\n      <StartBoundary>");
    try writeLocal(w, start);
    try w.writeAll("</StartBoundary>\n");
    if (days.count() == 7) {
        try w.writeAll("      <ScheduleByDay>\n        <DaysInterval>1</DaysInterval>\n" ++
            "      </ScheduleByDay>\n");
    } else {
        try w.writeAll("      <ScheduleByWeek>\n        <DaysOfWeek>\n");
        var it = days.iterator();
        while (it.next()) |day| {
            const name = @tagName(day);
            try w.print("          <{c}{s} />\n", .{ std.ascii.toUpper(name[0]), name[1..] });
        }
        try w.writeAll("        </DaysOfWeek>\n        <WeeksInterval>1</WeeksInterval>\n" ++
            "      </ScheduleByWeek>\n");
    }
    try w.writeAll("    </CalendarTrigger>\n");
}

/// `2026-12-26T03:00:00`: without a zone, Task Scheduler takes it for the local clock's.
fn writeLocal(w: *Io.Writer, seconds: i64) Io.Writer.Error!void {
    const at: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) };
    const year = at.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = at.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        year.year,             month.month.numeric(),    month.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
    });
}

const testing = std.testing;

fn expectText(
    want: []const u8,
    comptime write: anytype,
    args: anytype,
) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try @call(.auto, write, args ++ .{&out.writer});
    try testing.expectEqualStrings(want, out.written());
}

test "text: read, written, and read back" {
    const cases = [_][2][]const u8{
        .{ "every 15m", "every 15m" },
        .{ "Every 6H", "every 6h" },
        .{ "03:00", "03:00" },
        .{ "3:05", "03:05" },
        .{ "monday 09:30", "Mon 09:30" },
        .{ "mon,fri 9:00", "Mon,Fri 09:00" },
        .{ "sat-mon 23:59", "Mon,Sat,Sun 23:59" },
        .{ "mon-sun 00:00", "00:00" },
    };
    for (cases) |case| {
        const schedule: Schedule = try .parse(case[0]);
        try expectText(case[1], Schedule.format, .{schedule});
        try testing.expectEqual(schedule, try Schedule.parse(case[1]));
    }
    for ([_][]const u8{
        "",         "every",      "every m",   "every 15",  "every 15s",
        "03",       "3:5",        "03:00 mon", "mo 03:00",  "mon 03:00 x",
        "03:00:00", "mon, 03:00", "-1:00",     "every -5m", "daily 03:00",
    }) |text| try testing.expectError(error.InvalidSchedule, Schedule.parse(text));
    for ([_][]const u8{
        "every 7m", "every 45m", "every 60m", "every 0m", "every 5h", "every 24h", "every 300m",
        "24:00",    "03:60",
    }) |text| try testing.expectError(error.UnsupportedSchedule, Schedule.parse(text));
    try testing.expectEqual(Schedule{ .every_hours = 6 }, Schedule.of("every 6h"));
    const never: Schedule = .{ .at = .{ .hour = 3, .days = .empty } };
    try testing.expectError(error.UnsupportedSchedule, never.validate());
}

test "OnCalendar" {
    const write = Schedule.writeOnCalendar;
    try expectText("*-*-* *:00/15:00", write, .{Schedule.of("every 15m")});
    try expectText("*-*-* 00/6:00:00", write, .{Schedule.of("every 6h")});
    try expectText("*-*-* 03:00:00", write, .{Schedule.of("03:00")});
    try expectText("Mon,Fri *-*-* 09:30:00", write, .{Schedule.of("mon,fri 09:30")});
}

test "StartCalendarInterval" {
    try expectText(
        \\  <key>StartCalendarInterval</key>
        \\  <array>
        \\    <dict>
        \\      <key>Weekday</key>
        \\      <integer>1</integer>
        \\      <key>Hour</key>
        \\      <integer>9</integer>
        \\      <key>Minute</key>
        \\      <integer>30</integer>
        \\    </dict>
        \\    <dict>
        \\      <key>Weekday</key>
        \\      <integer>0</integer>
        \\      <key>Hour</key>
        \\      <integer>9</integer>
        \\      <key>Minute</key>
        \\      <integer>30</integer>
        \\    </dict>
        \\  </array>
        \\
    , Schedule.writeCalendarIntervals, .{Schedule.of("mon,sun 09:30")});
    try expectText(
        \\  <key>StartCalendarInterval</key>
        \\  <array>
        \\    <dict>
        \\      <key>Minute</key>
        \\      <integer>0</integer>
        \\    </dict>
        \\    <dict>
        \\      <key>Minute</key>
        \\      <integer>30</integer>
        \\    </dict>
        \\  </array>
        \\
    , Schedule.writeCalendarIntervals, .{Schedule.of("every 30m")});
}

test "triggers start at their first time after now" {
    // 2026-12-31T22:50:00, a Thursday.
    const now = 1798757400;
    try expectText(
        \\    <TimeTrigger>
        \\      <StartBoundary>2026-12-31T23:00:00</StartBoundary>
        \\      <Repetition>
        \\        <Interval>PT15M</Interval>
        \\      </Repetition>
        \\    </TimeTrigger>
        \\
    , Schedule.writeTriggers, .{ Schedule.of("every 15m"), now });
    try expectText(
        \\    <CalendarTrigger>
        \\      <StartBoundary>2027-01-01T03:00:00</StartBoundary>
        \\      <ScheduleByDay>
        \\        <DaysInterval>1</DaysInterval>
        \\      </ScheduleByDay>
        \\    </CalendarTrigger>
        \\
    , Schedule.writeTriggers, .{ Schedule.of("03:00"), now });
    try expectText(
        \\    <CalendarTrigger>
        \\      <StartBoundary>2026-12-31T23:30:00</StartBoundary>
        \\      <ScheduleByWeek>
        \\        <DaysOfWeek>
        \\          <Monday />
        \\        </DaysOfWeek>
        \\        <WeeksInterval>1</WeeksInterval>
        \\      </ScheduleByWeek>
        \\    </CalendarTrigger>
        \\
    , Schedule.writeTriggers, .{ Schedule.of("mon 23:30"), now });
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try Schedule.of("every 1h").writeTriggers(now, &out.writer);
    // Task Scheduler takes 48 triggers at most.
    try testing.expectEqual(24, std.mem.count(u8, out.written(), "<CalendarTrigger>"));
}
