//! Choose a date on a month grid (`calendar`), with the keyboard or the mouse.
//!
//! ```zig
//! var picker: DatePicker = .init(today);
//! picker.calendar.min = today;
//! if (try tui.run(gpa, io, &picker, .{ .environ = environ }) != 0) return;
//! if (picker.status == .submitted) use(picker.value());
//! ```
//!
//! Keys: the calendar's (arrows and h/j/k/l move, pgup/pgdown a month, [ and ] a year,
//! home/end, t today, y the year); enter chooses the highlighted day (in the year, opens
//! the month); esc or q cancels. A click on a day chooses it. Asked plainly, the date is
//! typed as `YYYY-MM-DD`, an empty answer taking the highlighted one.

const std = @import("std");
const tui = @import("tui");
const Calendar = @import("calendar.zig");
const Writer = std.Io.Writer;

pub const Date = Calendar.Date;
pub const Status = enum { active, submitted, canceled };

const DatePicker = @This();

calendar: Calendar,
/// A line above the calendar; none when empty.
header: []const u8 = "",
/// The terminal's width, from the last resize: a longer header wraps.
terminal_width: ?usize = null,
status: Status = .active,
styles: Styles = .{},

pub const Styles = struct {
    header: tui.Style = tui.Theme.default.title,

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .header = theme.title };
    }
};

/// A picker with `date` highlighted.
pub fn init(date: Date) DatePicker {
    return .{ .calendar = .init(date) };
}

/// Takes its styles, and the calendar's, from `theme`.
pub fn useTheme(picker: *DatePicker, theme: tui.Theme) void {
    picker.styles = .fromTheme(theme);
    picker.calendar.useTheme(theme);
}

/// Takes the calendar's names and the plain prompts' words from `messages`.
pub fn useMessages(picker: *DatePicker, messages: *const tui.Messages) void {
    picker.calendar.useMessages(messages);
}

/// The chosen (or, while active, highlighted) date.
pub fn value(picker: *const DatePicker) Date {
    return picker.calendar.cursor;
}

pub fn update(picker: *DatePicker, msg: tui.Msg) tui.Cmd {
    if (msg == .resize) picker.terminal_width = msg.resize.width;
    switch (picker.calendar.handle(msg)) {
        .picked => {
            picker.status = .submitted;
            return .quit;
        },
        .quit => {
            picker.status = .canceled;
            return .quit;
        },
        .moved, .ignored => return .none,
    }
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): a date typed as
/// `YYYY-MM-DD`, asked again until it is one between `min` and `max`; an empty answer takes
/// the highlighted date. Sets the date and `status`; false (canceled) at the end of input.
pub fn askPlainly(picker: *DatePicker, lines: *tui.plain.Lines) !bool {
    const m = picker.calendar.messages;
    const c = &picker.calendar;
    picker.status = .canceled;
    if (picker.header.len > 0) try lines.out.print("{s}\n", .{picker.header});
    const preset = try std.fmt.allocPrint(lines.arena, "{f}", .{c.cursor});
    const enter = try tui.Messages.text(lines.arena, m.enter_for, .{preset});
    const label = try std.fmt.allocPrint(lines.arena, "{s} (YYYY-MM-DD, {s})", .{
        m.date_label,
        enter,
    });
    var problem: ?[]const u8 = null;
    while (true) {
        const answer = try lines.ask(label, problem, false) orelse return false;
        if (answer.len == 0) break;
        problem = m.date_again;
        const date = Date.parse(answer) orelse continue;
        if (!c.allows(date)) {
            const arena = lines.arena;
            const from = if (c.min) |min| try std.fmt.allocPrint(arena, "{f}", .{min}) else "…";
            const to = if (c.max) |max| try std.fmt.allocPrint(arena, "{f}", .{max}) else "…";
            problem = try tui.Messages.text(lines.arena, m.date_between, .{ from, to });
            continue;
        }
        c.cursor = date;
        break;
    }
    picker.status = .submitted;
    return true;
}

pub fn view(picker: *const DatePicker, w: *Writer) Writer.Error!void {
    if (picker.header.len > 0) {
        try picker.styles.header.paintWrapped(w, picker.header, picker.terminal_width);
        try w.writeByte('\n');
    }
    try picker.calendar.view(w);
}

const testing = std.testing;
const Driver = tui.testing.Driver(DatePicker);

fn ymd(year: i32, month: u8, d: u8) Date {
    return .{ .year = year, .month = month, .day = d };
}

test "enter chooses the highlighted day; esc cancels" {
    var d: Driver = try .init(testing.allocator, .init(ymd(2025, 3, 14)), .{});
    defer d.deinit();
    try d.press("right");
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqualDeep(ymd(2025, 3, 15), d.model().value());

    var e: Driver = try .init(testing.allocator, .init(ymd(2025, 3, 14)), .{});
    defer e.deinit();
    try e.press("esc");
    try testing.expectEqual(Status.canceled, e.model().status);
}

test "a click on a day chooses it, unless it is out of reach" {
    var picker: DatePicker = .init(ymd(2025, 3, 14));
    picker.header = "When?";
    picker.calendar.max = ymd(2025, 3, 20);
    var d: Driver = try .init(testing.allocator, picker, .{});
    defer d.deinit();
    try d.expectFrameContains("When?\n‹    March 2025    ›");
    try d.click(d.model().calendar.day_zone, 25);
    try testing.expect(!d.done());
    try d.click(d.model().calendar.day_zone, 2);
    try testing.expect(d.done());
    try testing.expectEqualDeep(ymd(2025, 3, 2), d.model().value());
}

test "in the year, enter opens the month instead of choosing" {
    var d: Driver = try .init(testing.allocator, .init(ymd(2025, 3, 14)), .{});
    defer d.deinit();
    try d.press("y");
    try d.press("right");
    try d.press("enter");
    try testing.expect(!d.done());
    try d.press("enter");
    try testing.expectEqualDeep(ymd(2025, 4, 14), d.model().value());
}

test "asked plainly: a typed date, checked, or the highlighted one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("soon\n2025-04-01\n2025-03-18\n\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var picker: DatePicker = .init(ymd(2025, 3, 14));
    picker.calendar.min = ymd(2025, 3, 1);
    picker.calendar.max = ymd(2025, 3, 31);
    try testing.expect(try picker.askPlainly(&lines));
    try testing.expectEqualDeep(ymd(2025, 3, 18), picker.value());
    try testing.expect(try picker.askPlainly(&lines));
    try testing.expectEqualDeep(ymd(2025, 3, 18), picker.value());
    try testing.expect(!try picker.askPlainly(&lines));
    try testing.expectEqual(Status.canceled, picker.status);
    const label = "Date (YYYY-MM-DD, enter for 2025-03-14): ";
    try testing.expectEqualStrings(label ++ "Type a date as YYYY-MM-DD.\n" ++
        label ++ "Choose a date from 2025-03-01 to 2025-03-31.\n" ++ label ++
        "Date (YYYY-MM-DD, enter for 2025-03-18): " ++
        "Date (YYYY-MM-DD, enter for 2025-03-18): ", out.written());
}

test "the words come from messages" {
    var d: Driver = try .init(testing.allocator, .init(ymd(2025, 12, 1)), .{
        .program = .{ .messages = &tui.messages.german },
    });
    defer d.deinit();
    try d.expectFrameContains("Dezember 2025");
}
