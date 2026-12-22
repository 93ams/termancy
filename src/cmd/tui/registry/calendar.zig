//! A month on a grid of days, or a year of months: dates marked, ranges shaded, today
//! underlined, and a cursor to move. `datepicker` chooses a date with it; `Date` is the
//! calendar arithmetic both use.
//!
//! ```zig
//! var calendar: Calendar = .init(.{ .year = 2025, .month = 3, .day = 14 });
//! calendar.marked = &.{.{ .year = 2025, .month = 3, .day = 1 }};
//! calendar.ranges = &.{.{ .from = .{ .year = 2025, .month = 3, .day = 10 }, .to = ... }};
//! _ = try tui.run(gpa, io, &calendar, .{ .environ = environ });
//! ```
//!
//! Keys (`keys`, a `tui.Keymap` whose help a `help` bar can show): left/right (h/l) move a
//! day, up/down (k/j) a week, pgup/pgdown a month, [ and ] a year, home/end to the month's
//! first and last day, t to `today`, y between the month and the year; in the year, the
//! arrows move a month (up and down three), enter or y opens the month; q or esc quits. With
//! the mouse, a click on a day moves there, on the arrows a month (a year in the year), on
//! the title switches to the year, and on a month opens it.
//!
//! Month and weekday names come from `tui.Messages` (`month_names`, `weekday_names`);
//! `week_start` says which day the rows start on. `min` and `max` keep the cursor between
//! them and draw the days outside in `styles.disabled`.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

const Calendar = @This();

/// The highlighted day; the month shown is its month.
cursor: Date,
/// Dates drawn in `styles.marked`; borrowed.
marked: []const Date = &.{},
/// Spans drawn in `styles.range`, both ends included; borrowed.
ranges: []const Range = &.{},
/// Drawn in `styles.today`; set it from the clock (`Date.fromUnixSeconds`).
today: ?Date = null,
/// The earliest and latest days the cursor may reach.
min: ?Date = null,
max: ?Date = null,
/// The day each week's row starts on.
week_start: Weekday = .monday,
/// The month grid, or the twelve months of the year.
mode: Mode = .month,
/// Whether the cursor shows (off when another component has the focus).
focused: bool = true,
keys: tui.Keymap(Action) = default_keys,
/// The zones of the days (index the day of the month), the arrows and title (0 back, 1
/// on, 2 the title), and the months of the year (1 to 12).
day_zone: u32 = tui.zone.id("calendar.day"),
nav_zone: u32 = tui.zone.id("calendar.nav"),
month_zone: u32 = tui.zone.id("calendar.month"),
styles: Styles = .{},
messages: *const tui.Messages = &.english,

pub const Mode = enum { month, year };

pub const Weekday = enum(u3) { monday, tuesday, wednesday, thursday, friday, saturday, sunday };

/// From `from` to `to`, both included.
pub const Range = struct {
    from: Date,
    to: Date,

    pub fn contains(range: Range, date: Date) bool {
        return date.order(range.from) != .lt and date.order(range.to) != .gt;
    }
};

pub const Action = enum {
    previous_day,
    next_day,
    previous_week,
    next_week,
    previous_month,
    next_month,
    previous_year,
    next_year,
    first_day,
    last_day,
    today,
    switch_mode,
    open,
    quit,
};

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{ "left", "h" }, .action = .previous_day, .help = "day" },
    .{ .keys = &.{ "right", "l" }, .action = .next_day },
    .{ .keys = &.{ "up", "k" }, .action = .previous_week, .help = "week" },
    .{ .keys = &.{ "down", "j" }, .action = .next_week },
    .{ .keys = &.{"pgup"}, .action = .previous_month, .help = "month", .label = "pgup/pgdown" },
    .{ .keys = &.{"pgdown"}, .action = .next_month },
    .{ .keys = &.{"["}, .action = .previous_year, .help = "year", .label = "[/]" },
    .{ .keys = &.{"]"}, .action = .next_year },
    .{ .keys = &.{"home"}, .action = .first_day },
    .{ .keys = &.{"end"}, .action = .last_day },
    .{ .keys = &.{"t"}, .action = .today, .help = "today" },
    .{ .keys = &.{"y"}, .action = .switch_mode, .help = "month/year" },
    .{ .keys = &.{"enter"}, .action = .open },
    .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
} };

pub const Styles = struct {
    title: tui.Style = tui.Theme.default.title,
    weekdays: tui.Style = tui.Theme.default.muted,
    day: tui.Style = tui.Theme.default.text,
    cursor: tui.Style = tui.Theme.default.cursor,
    today: tui.Style = underlined(tui.Theme.default.accent),
    marked: tui.Style = tui.Theme.default.selected,
    range: tui.Style = tui.Theme.default.button_blurred,
    disabled: tui.Style = tui.Theme.default.muted,
    arrows: tui.Style = tui.Theme.default.muted,

    /// The title in `title`, weekdays, arrows, and days out of reach in `muted`, the cursor
    /// in `cursor`, marked days in `selected`, today in `accent` underlined, ranges on
    /// `button_blurred`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .title = theme.title,
            .weekdays = theme.muted,
            .day = theme.text,
            .cursor = theme.cursor,
            .today = underlined(theme.accent),
            .marked = theme.selected,
            .range = theme.button_blurred,
            .disabled = theme.muted,
            .arrows = theme.muted,
        };
    }

    fn underlined(style: tui.Style) tui.Style {
        var with = style;
        with.underline = true;
        return with;
    }
};

/// A calendar on `cursor`'s month.
pub fn init(cursor: Date) Calendar {
    return .{ .cursor = cursor };
}

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(calendar: *Calendar, theme: tui.Theme) void {
    calendar.styles = .fromTheme(theme);
}

/// Takes the month and weekday names from `messages`.
pub fn useMessages(calendar: *Calendar, messages: *const tui.Messages) void {
    calendar.messages = messages;
}

/// As a program of its own: the keys and clicks `handle` takes; q or esc quits.
pub fn update(calendar: *Calendar, msg: tui.Msg) tui.Cmd {
    return switch (calendar.handle(msg)) {
        .quit => .quit,
        else => .none,
    };
}

/// What a message did.
pub const Outcome = enum { ignored, moved, picked, quit };

/// Applies a key or a click: `picked` when enter or a click chose a day of the month,
/// `quit` on q or esc, `moved` when it moved or switched views. Never quits by itself.
pub fn handle(calendar: *Calendar, msg: tui.Msg) Outcome {
    switch (msg) {
        .key => |key| {
            const action = calendar.keys.match(key) orelse return .ignored;
            return calendar.apply(action);
        },
        .mouse => |mouse| return calendar.click(mouse),
        else => return .ignored,
    }
}

/// Does `action`, as its key would.
pub fn apply(calendar: *Calendar, action: Action) Outcome {
    const year = calendar.mode == .year;
    switch (action) {
        .previous_day => calendar.moveMonthsOrDays(year, -1, -1),
        .next_day => calendar.moveMonthsOrDays(year, 1, 1),
        .previous_week => calendar.moveMonthsOrDays(year, -3, -7),
        .next_week => calendar.moveMonthsOrDays(year, 3, 7),
        .previous_month => calendar.moveTo(calendar.cursor.addMonths(if (year) -12 else -1)),
        .next_month => calendar.moveTo(calendar.cursor.addMonths(if (year) 12 else 1)),
        .previous_year => calendar.moveTo(calendar.cursor.addMonths(-12)),
        .next_year => calendar.moveTo(calendar.cursor.addMonths(12)),
        .first_day => calendar.moveTo(calendar.cursor.withDay(1)),
        .last_day => calendar.moveTo(calendar.cursor.withDay(calendar.cursor.daysInMonth())),
        .today => calendar.moveTo(calendar.today orelse return .ignored),
        .switch_mode => calendar.mode = if (year) .month else .year,
        .open => {
            if (!year) return .picked;
            calendar.mode = .month;
        },
        .quit => return .quit,
    }
    return .moved;
}

fn moveMonthsOrDays(calendar: *Calendar, year: bool, months: i32, days: i32) void {
    calendar.moveTo(if (year) calendar.cursor.addMonths(months) else calendar.cursor.addDays(days));
}

/// Moves the cursor to `date`, kept between `min` and `max`.
pub fn moveTo(calendar: *Calendar, date: Date) void {
    var to = date;
    if (calendar.min) |min| if (to.order(min) == .lt) {
        to = min;
    };
    if (calendar.max) |max| if (to.order(max) == .gt) {
        to = max;
    };
    calendar.cursor = to;
}

/// Whether `date` is between `min` and `max`.
pub fn allows(calendar: *const Calendar, date: Date) bool {
    if (calendar.min) |min| if (date.order(min) == .lt) return false;
    if (calendar.max) |max| if (date.order(max) == .gt) return false;
    return true;
}

fn click(calendar: *Calendar, mouse: tui.input.Mouse) Outcome {
    switch (mouse.button) {
        .wheel_up => return calendar.apply(.previous_month),
        .wheel_down => return calendar.apply(.next_month),
        .left => if (mouse.action != .press) return .ignored,
        else => return .ignored,
    }
    if (mouse.inZone(calendar.nav_zone)) |hit| return switch (hit.index) {
        0 => calendar.apply(.previous_month),
        1 => calendar.apply(.next_month),
        else => calendar.apply(.switch_mode),
    };
    if (mouse.inZone(calendar.month_zone)) |hit| {
        calendar.moveTo(calendar.cursor.withMonth(@intCast(hit.index)));
        calendar.mode = .month;
        return .moved;
    }
    if (mouse.inZone(calendar.day_zone)) |hit| {
        const day = calendar.cursor.withDay(@intCast(hit.index));
        if (!calendar.allows(day)) return .ignored;
        calendar.cursor = day;
        return .picked;
    }
    return .ignored;
}

/// Month `month` (1 to 12) by name, from `messages`.
pub fn monthName(calendar: *const Calendar, month: u8) []const u8 {
    return nth(calendar.messages.month_names, month - 1);
}

/// `weekday`'s short name, from `messages`.
pub fn weekdayName(calendar: *const Calendar, weekday: Weekday) []const u8 {
    return nth(calendar.messages.weekday_names, @backingInt(weekday));
}

/// The `n`th of the `|`-separated `names`.
fn nth(names: []const u8, n: usize) []const u8 {
    var it = std.mem.splitScalar(u8, names, '|');
    for (0..n) |_| _ = it.next();
    return it.next() orelse "?";
}

/// Columns the calendar is wide: seven days of two, a space between.
pub const width = 20;

pub fn view(calendar: *const Calendar, w: *Writer) Writer.Error!void {
    switch (calendar.mode) {
        .month => try calendar.viewMonth(w),
        .year => try calendar.viewYear(w),
    }
}

/// The arrows around `title`, centered.
fn writeTitle(calendar: *const Calendar, w: *Writer, title: []const u8) Writer.Error!void {
    try tui.zone.begin(w, calendar.nav_zone, 0);
    try calendar.styles.arrows.paint(w, "‹");
    try tui.zone.end(w);
    const inner = width - 2;
    const title_width = tui.width.of(title);
    const before = (inner -| title_width) / 2;
    try w.splatByteAll(' ', before);
    try tui.zone.begin(w, calendar.nav_zone, 2);
    try calendar.styles.title.paint(w, title);
    try tui.zone.end(w);
    try w.splatByteAll(' ', inner -| (before + title_width));
    try tui.zone.begin(w, calendar.nav_zone, 1);
    try calendar.styles.arrows.paint(w, "›");
    try tui.zone.end(w);
}

fn viewMonth(calendar: *const Calendar, w: *Writer) Writer.Error!void {
    const first = calendar.cursor.withDay(1);
    var title: [64]u8 = undefined;
    const name = calendar.monthName(first.month);
    try calendar.writeTitle(w, std.fmt.bufPrint(&title, "{s} {d}", .{ name, first.year }) catch
        name);
    try w.writeByte('\n');
    for (0..7) |i| {
        if (i > 0) try w.writeByte(' ');
        const day: Weekday = @fromBackingInt(@intCast((@backingInt(calendar.week_start) + i) % 7));
        var cell: [32]u8 = undefined;
        var cw: Writer = .fixed(&cell);
        try tui.layout.writePadded(&cw, calendar.weekdayName(day), 2, .end);
        try calendar.styles.weekdays.paint(w, cw.buffered());
    }
    // Six rows always, so the height does not change from month to month.
    const lead = (@as(usize, first.weekday()) + 7 - @backingInt(calendar.week_start)) % 7;
    const days = first.daysInMonth();
    for (0..6) |row| {
        try w.writeByte('\n');
        for (0..7) |column| {
            if (column > 0) try w.writeByte(' ');
            const n = row * 7 + column;
            if (n < lead or n - lead >= days) {
                try w.writeAll("  ");
                continue;
            }
            const day: u8 = @intCast(n - lead + 1);
            const date = first.withDay(day);
            var text: [2]u8 = undefined;
            _ = std.fmt.bufPrint(&text, "{d: >2}", .{day}) catch unreachable;
            try tui.zone.begin(w, calendar.day_zone, day);
            try calendar.styleOf(date).paint(w, &text);
            try tui.zone.end(w);
        }
    }
}

/// The style of `date`'s day: the cursor over today over marked over ranges.
fn styleOf(calendar: *const Calendar, date: Date) tui.Style {
    const s = calendar.styles;
    if (calendar.focused and date.order(calendar.cursor) == .eq) return s.cursor;
    if (!calendar.allows(date)) return s.disabled;
    if (calendar.today) |today| if (date.order(today) == .eq) return s.today;
    for (calendar.marked) |marked| if (date.order(marked) == .eq) return s.marked;
    for (calendar.ranges) |range| if (range.contains(date)) return s.range;
    return s.day;
}

fn viewYear(calendar: *const Calendar, w: *Writer) Writer.Error!void {
    var title: [16]u8 = undefined;
    try calendar.writeTitle(w, std.fmt.bufPrint(&title, "{d}", .{calendar.cursor.year}) catch "");
    for (0..4) |row| {
        try w.writeByte('\n');
        for (0..3) |column| {
            if (column > 0) try w.writeAll("    ");
            const month: u8 = @intCast(row * 3 + column + 1);
            const short = firstClusters(calendar.monthName(month), 3);
            var cell: [32]u8 = undefined;
            var cw: Writer = .fixed(&cell);
            try tui.layout.writePadded(&cw, short, 4, .start);
            const style = if (calendar.focused and month == calendar.cursor.month)
                calendar.styles.cursor
            else if (calendar.hasMarks(calendar.cursor.year, month))
                calendar.styles.marked
            else
                calendar.styles.day;
            try tui.zone.begin(w, calendar.month_zone, month);
            try style.paint(w, cw.buffered());
            try tui.zone.end(w);
        }
    }
}

/// Whether a marked date or a range falls in `month` of `year`.
fn hasMarks(calendar: *const Calendar, year: i32, month: u8) bool {
    const first: Date = .{ .year = year, .month = month, .day = 1 };
    const span: Range = .{ .from = first, .to = first.withDay(first.daysInMonth()) };
    for (calendar.marked) |date| if (span.contains(date)) return true;
    for (calendar.ranges) |range| {
        if (range.from.order(span.to) != .gt and range.to.order(span.from) != .lt) return true;
    }
    return false;
}

/// The first `n` clusters of `text`.
fn firstClusters(text: []const u8, n: usize) []const u8 {
    var it: tui.width.Iterator = .init(text);
    var end: usize = 0;
    for (0..n) |_| {
        const cluster = it.next() orelse break;
        end += cluster.bytes.len;
    }
    return text[0..end];
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): writes the month
/// shown, then its marked dates and ranges, one a line, as ISO dates. Always true.
pub fn askPlainly(calendar: *Calendar, lines: *tui.plain.Lines) !bool {
    const out = lines.out;
    const first = calendar.cursor.withDay(1);
    const last = first.withDay(first.daysInMonth());
    const month: Range = .{ .from = first, .to = last };
    try out.print("{s} {d}\n", .{ calendar.monthName(first.month), first.year });
    for (calendar.marked) |date| if (month.contains(date)) try out.print("{f}\n", .{date});
    for (calendar.ranges) |range| {
        if (range.from.order(last) == .gt or range.to.order(first) == .lt) continue;
        try out.print("{f} – {f}\n", .{ range.from, range.to });
    }
    try out.flush();
    return true;
}

/// A day of the proleptic Gregorian calendar.
pub const Date = struct {
    year: i32,
    /// 1 to 12.
    month: u8,
    /// 1 to the month's length.
    day: u8,

    pub fn isLeapYear(year: i32) bool {
        return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    }

    pub fn daysInMonth(date: Date) u8 {
        const lengths = [12]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        if (date.month == 2 and isLeapYear(date.year)) return 29;
        return lengths[date.month - 1];
    }

    /// Days since 1970-01-01 (Howard Hinnant's `days_from_civil`).
    pub fn toDays(date: Date) i64 {
        const m: i64 = date.month;
        const y: i64 = @as(i64, date.year) - @intFromBool(m <= 2);
        const era = @divFloor(y, 400);
        const yoe = y - era * 400;
        const mp = @mod(m + 9, 12);
        const doy = @divFloor(153 * mp + 2, 5) + date.day - 1;
        const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
        return era * 146097 + doe - 719468;
    }

    /// The date `days` after 1970-01-01.
    pub fn fromDays(days: i64) Date {
        const z = days + 719468;
        const era = @divFloor(z, 146097);
        const doe = z - era * 146097;
        const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) -
            @divFloor(doe, 146096), 365);
        const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
        const mp = @divFloor(5 * doy + 2, 153);
        const day = doy - @divFloor(153 * mp + 2, 5) + 1;
        const month = if (mp < 10) mp + 3 else mp - 9;
        const year = yoe + era * 400 + @intFromBool(month <= 2);
        return .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
    }

    /// The day of `seconds` since the Unix epoch, in UTC.
    pub fn fromUnixSeconds(seconds: i64) Date {
        return fromDays(@divFloor(seconds, std.time.s_per_day));
    }

    /// 0 for Monday to 6 for Sunday.
    pub fn weekday(date: Date) u3 {
        // 1970-01-01 was a Thursday.
        return @intCast(@mod(date.toDays() + 3, 7));
    }

    pub fn addDays(date: Date, days: i64) Date {
        return fromDays(date.toDays() + days);
    }

    /// `months` later (or earlier), on the same day or the month's last.
    pub fn addMonths(date: Date, months: i32) Date {
        const index = @as(i64, date.year) * 12 + date.month - 1 + months;
        const moved: Date = .{
            .year = @intCast(@divFloor(index, 12)),
            .month = @intCast(@mod(index, 12) + 1),
            .day = 1,
        };
        return moved.withDay(date.day);
    }

    /// Day `day` of the same month, or its last day.
    pub fn withDay(date: Date, day: u8) Date {
        var with = date;
        with.day = 1;
        with.day = @max(1, @min(day, with.daysInMonth()));
        return with;
    }

    /// The same day of `month` of the same year, or that month's last day.
    pub fn withMonth(date: Date, month: u8) Date {
        const with: Date = .{ .year = date.year, .month = month, .day = 1 };
        return with.withDay(date.day);
    }

    pub fn order(a: Date, b: Date) std.math.Order {
        return std.math.order(a.toDays(), b.toDays());
    }

    /// An ISO 8601 date, `2025-03-14`; null for anything else, a 30 February included.
    pub fn parse(text: []const u8) ?Date {
        const trimmed = std.mem.trim(u8, text, " ");
        var parts = std.mem.splitScalar(u8, trimmed, '-');
        const y = parts.next() orelse return null;
        const m = parts.next() orelse return null;
        const d = parts.next() orelse return null;
        if (parts.next() != null or y.len != 4 or m.len != 2 or d.len != 2) return null;
        const date: Date = .{
            .year = std.fmt.parseInt(i32, y, 10) catch return null,
            .month = std.fmt.parseInt(u8, m, 10) catch return null,
            .day = std.fmt.parseInt(u8, d, 10) catch return null,
        };
        if (date.year < 0 or date.month < 1 or date.month > 12 or date.day < 1) return null;
        if (date.day > date.daysInMonth()) return null;
        return date;
    }

    /// `2025-03-14`, for `{f}`.
    pub fn format(date: Date, w: *Writer) Writer.Error!void {
        const year: u32 = @intCast(date.year);
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ year, date.month, date.day });
    }
};

const testing = std.testing;
const Driver = tui.testing.Driver(Calendar);

fn ymd(year: i32, month: u8, d: u8) Date {
    return .{ .year = year, .month = month, .day = d };
}

test Date {
    try testing.expectEqual(0, ymd(1970, 1, 1).toDays());
    try testing.expectEqualDeep(ymd(2000, 2, 29), Date.fromDays(ymd(2000, 2, 29).toDays()));
    try testing.expectEqualDeep(ymd(2024, 3, 1), ymd(2024, 2, 28).addDays(2));
    try testing.expectEqualDeep(ymd(2025, 2, 28), ymd(2025, 1, 31).addMonths(1));
    try testing.expectEqualDeep(ymd(2024, 12, 31), ymd(2025, 1, 31).addMonths(-1));
    try testing.expectEqual(4, ymd(2025, 3, 14).weekday()); // a Friday
    try testing.expectEqualDeep(ymd(2025, 3, 14), Date.parse("2025-03-14").?);
    try testing.expectEqual(null, Date.parse("2025-02-30"));
    try testing.expectEqual(null, Date.parse("2025-3-14"));
    try testing.expectEqualDeep(ymd(2025, 3, 14), Date.fromUnixSeconds(1741910400));
    var buffer: [16]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{ymd(999, 1, 2)});
    try testing.expectEqualStrings("0999-01-02", text);
}

test "a month on a grid, the keys move the cursor" {
    var d: Driver = try .init(testing.allocator, .init(ymd(2025, 3, 14)), .{});
    defer d.deinit();
    try d.expectFrame(
        \\‹    March 2025    ›
        \\Mo Tu We Th Fr Sa Su
        \\                1  2
        \\ 3  4  5  6  7  8  9
        \\10 11 12 13 14 15 16
        \\17 18 19 20 21 22 23
        \\24 25 26 27 28 29 30
        \\31                  
    );
    try d.press("l");
    try d.press("j");
    try testing.expectEqualDeep(ymd(2025, 3, 22), d.model().cursor);
    try d.press("pgdown");
    try testing.expectEqualDeep(ymd(2025, 4, 22), d.model().cursor);
    try d.press("]");
    try d.press("end");
    try testing.expectEqualDeep(ymd(2026, 4, 30), d.model().cursor);
    try d.press("q");
    try testing.expect(d.done());
}

test "the week starts on Sunday; another language names the days" {
    var calendar: Calendar = .init(ymd(2025, 3, 14));
    calendar.week_start = .sunday;
    var d: Driver = try .init(testing.allocator, calendar, .{
        .program = .{ .messages = &tui.messages.german },
    });
    defer d.deinit();
    try d.expectFrameContains("‹    März 2025     ›\nSo Mo Di Mi Do Fr Sa\n" ++
        "                   1\n 2");
}

test "min and max hold the cursor; marks, ranges, and today are styled" {
    var calendar: Calendar = .init(ymd(2025, 3, 14));
    calendar.max = ymd(2025, 3, 20);
    calendar.marked = &.{ymd(2025, 3, 1)};
    calendar.ranges = &.{.{ .from = ymd(2025, 3, 4), .to = ymd(2025, 3, 5) }};
    calendar.today = ymd(2025, 3, 12);
    calendar.styles = .{
        .title = .{},
        .weekdays = .{},
        .day = .{},
        .arrows = .{},
        .cursor = .{ .reverse = true },
        .today = .{ .underline = true },
        .marked = .{ .bold = true },
        .range = .{ .italic = true },
        .disabled = .{ .dim = true },
    };
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try calendar.view(&out.writer);
    var plain: Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    try tui.ansi.downsample(&plain.writer, out.written(), .truecolor);
    const text = plain.written();
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[1m 1\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[3m 4\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[4m12\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[7m14\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[2m21\x1b[0m") != null);

    calendar.min = ymd(2025, 3, 10);
    calendar.moveTo(ymd(2025, 1, 1));
    try testing.expectEqualDeep(ymd(2025, 3, 10), calendar.cursor);
    _ = calendar.apply(.next_month);
    try testing.expectEqualDeep(ymd(2025, 3, 20), calendar.cursor);
}

test "the year: months to move between, enter opens one" {
    var calendar: Calendar = .init(ymd(2025, 3, 31));
    calendar.marked = &.{ymd(2025, 7, 4)};
    var d: Driver = try .init(testing.allocator, calendar, .{});
    defer d.deinit();
    try d.press("y");
    try d.expectFrame(
        \\‹       2025       ›
        \\Jan     Feb     Mar 
        \\Apr     May     Jun 
        \\Jul     Aug     Sep 
        \\Oct     Nov     Dec 
    );
    try d.press("down");
    try d.press("left");
    // June has 30 days, so the 31st became the 30th.
    try testing.expectEqualDeep(ymd(2025, 5, 30), d.model().cursor);
    try d.press("left");
    try testing.expectEqualDeep(ymd(2025, 4, 30), d.model().cursor);
    try d.press("enter");
    try testing.expectEqual(Mode.month, d.model().mode);
    try d.expectFrameContains("April 2025");
}

test "the mouse: days, arrows, the title, and months" {
    var d: Driver = try .init(testing.allocator, .init(ymd(2025, 3, 14)), .{});
    defer d.deinit();
    try d.click(d.model().day_zone, 3);
    try testing.expectEqualDeep(ymd(2025, 3, 3), d.model().cursor);
    try d.click(d.model().nav_zone, 1);
    try testing.expectEqualDeep(ymd(2025, 4, 3), d.model().cursor);
    try d.click(d.model().nav_zone, 2);
    try testing.expectEqual(Mode.year, d.model().mode);
    try d.click(d.model().month_zone, 12);
    try testing.expectEqual(Mode.month, d.model().mode);
    try testing.expectEqualDeep(ymd(2025, 12, 3), d.model().cursor);
    try d.send(.{ .mouse = .{ .x = 0, .y = 0, .button = .wheel_up, .action = .press } });
    try testing.expectEqualDeep(ymd(2025, 11, 3), d.model().cursor);
}

test "asked plainly: the month, its marks and ranges" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var calendar: Calendar = .init(ymd(2025, 3, 14));
    calendar.marked = &.{ ymd(2025, 3, 1), ymd(2025, 4, 1) };
    calendar.ranges = &.{.{ .from = ymd(2025, 2, 27), .to = ymd(2025, 3, 2) }};
    try testing.expect(try calendar.askPlainly(&lines));
    const expected = "March 2025\n2025-03-01\n2025-02-27 – 2025-03-02\n";
    try testing.expectEqualStrings(expected, out.written());
}
