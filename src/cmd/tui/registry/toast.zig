//! Transient notifications: the model pushes a message with a level, it shows in a stack
//! (one line each, newest last), and it goes away after `timeout`.
//!
//! ```zig
//! var toasts: Toast = .{ .gpa = gpa };
//! defer toasts.deinit();
//! // in update, when something happens:
//! return try toasts.push(.success, "Saved");
//! // and forward every message, so the toasts expire:
//! _ = toasts.update(msg);
//! // in view: the stack alone, or over the screen in a corner
//! try toasts.over(w, screen, size);
//! ```
//!
//! Each toast expires on a `Cmd.tick` of its own (ids from `tick_id` up), so toasts pushed
//! with different timeouts each last their own. At most `max` are kept: a new one past
//! that drops the oldest. Toasts never quit and take no keys.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Duration = std.Io.Duration;

const Toast = @This();

gpa: Allocator,
/// How long a toast pushed now shows.
timeout: Duration = .fromSeconds(3),
/// The most toasts shown at once.
max: usize = 5,
/// Where `over` puts the stack.
corner: Corner = .bottom_right,
/// The first of the tick ids the toasts expire on; the next `id_range` are theirs too.
tick_id: u32 = 0x544f_0000, // "TO"
notes: std.ArrayList(Note) = .empty,
/// Pushed so far, to number the ticks.
pushed: u32 = 0,
/// The terminal's width, from the last resize: longer text wraps.
terminal_width: ?usize = null,
styles: Styles = .{},

pub const Level = enum { info, success, warning, @"error" };

pub const Corner = enum { top_left, top_right, bottom_left, bottom_right };

/// How many tick ids the toasts take, from `tick_id`.
pub const id_range = 0x1_0000;

pub const Note = struct {
    level: Level,
    /// Owned.
    text: []u8,
    /// The tick it expires on.
    id: u32,
};

pub const Styles = struct {
    /// Each level's mark and color, so a level shows under `NO_COLOR` by its mark.
    info: Look = .{ .mark = "• ", .style = .{ .fg = .{ .indexed = 39 } } },
    success: Look = .{ .mark = "✓ ", .style = .{ .fg = .{ .indexed = 42 } } },
    warning: Look = .{ .mark = "! ", .style = .{ .fg = .{ .indexed = 214 } } },
    @"error": Look = .{ .mark = "✗ ", .style = .{ .fg = .{ .indexed = 196 }, .bold = true } },
    /// Around the stack (`over` and `view`); none by default.
    box: tui.Style = .{},

    pub const Look = struct { mark: []const u8, style: tui.Style };

    fn of(styles: Styles, level: Level) Look {
        return switch (level) {
            inline else => |tag| @field(styles, @tagName(tag)),
        };
    }

    /// Each level in its role, the marks as they are; errors bold as well.
    pub fn fromTheme(theme: tui.Theme) Styles {
        const marks: Styles = .{};
        return .{
            .info = .{ .mark = marks.info.mark, .style = theme.info },
            .success = .{ .mark = marks.success.mark, .style = theme.success },
            .warning = .{ .mark = marks.warning.mark, .style = theme.warning },
            .@"error" = .{ .mark = marks.@"error".mark, .style = tui.Theme.bolded(theme.@"error") },
        };
    }
};

pub fn deinit(t: *Toast) void {
    for (t.notes.items) |note| t.gpa.free(note.text);
    t.notes.deinit(t.gpa);
    t.* = undefined;
}

/// Shows `text` (copied) at `level` for `timeout`; return the command to the program.
pub fn push(t: *Toast, level: Level, text: []const u8) Allocator.Error!tui.Cmd {
    const copy = try t.gpa.dupe(u8, text);
    errdefer t.gpa.free(copy);
    const id = t.tick_id +% (t.pushed % id_range);
    t.pushed +%= 1;
    try t.notes.append(t.gpa, .{ .level = level, .text = copy, .id = id });
    while (t.notes.items.len > @max(t.max, 1)) t.gpa.free(t.notes.orderedRemove(0).text);
    return .tick(t.timeout, id);
}

/// Removes the toast whose time is up. Never quits.
/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(t: *Toast, theme: tui.Theme) void {
    t.styles = .fromTheme(theme);
}

pub fn update(t: *Toast, msg: tui.Msg) tui.Cmd {
    if (msg == .resize) t.terminal_width = msg.resize.width;
    if (msg != .tick) return .none;
    for (t.notes.items, 0..) |note, i| {
        if (note.id != msg.tick) continue;
        t.gpa.free(t.notes.orderedRemove(i).text);
        break;
    }
    return .none;
}

/// Writes the stack: a line per toast (more where one wraps), oldest first; nothing when
/// there are none.
pub fn view(t: *const Toast, w: *Writer) Writer.Error!void {
    return t.writeStack(w, t.notes.items, t.terminal_width);
}

/// Writes `notes` in the box, within `columns`.
fn writeStack(
    t: *const Toast,
    w: *Writer,
    notes: []const Note,
    columns: ?usize,
) Writer.Error!void {
    if (notes.len == 0) return;
    if (std.meta.eql(t.styles.box, .{})) return t.writeLines(w, notes, columns);
    var lines: Writer.Allocating = .init(t.gpa);
    defer lines.deinit();
    const around = t.styles.box.size("").width;
    try t.writeLines(&lines.writer, notes, if (columns) |c| c -| around else null);
    try t.styles.box.render(w, lines.written());
}

fn writeLines(
    t: *const Toast,
    w: *Writer,
    notes: []const Note,
    columns: ?usize,
) Writer.Error!void {
    for (notes, 0..) |note, i| {
        if (i > 0) try w.writeByte('\n');
        const look = t.styles.of(note.level);
        try look.style.paint(w, look.mark);
        const indent = tui.width.of(look.mark);
        const limit = @max((columns orelse {
            try w.writeAll(note.text);
            continue;
        }) -| indent, 1);
        var lines = std.mem.splitScalar(u8, note.text, '\n');
        var first = true;
        while (lines.next()) |line| {
            var rows: tui.width.Wrapper = .init(line, limit);
            while (rows.next()) |row| : (first = false) {
                if (!first) {
                    try w.writeByte('\n');
                    try w.splatByteAll(' ', indent);
                }
                try w.writeAll(row.bytes);
            }
        }
    }
}

/// Writes `screen` with the stack over it in `corner`, `size` being the screen's (the
/// terminal's, usually). The screen's escapes, zone marks among them, are kept, so what is
/// beside the stack stays clickable.
pub fn over(
    t: *const Toast,
    w: *Writer,
    screen: []const u8,
    size: tui.layout.Size,
) (Writer.Error || Allocator.Error)!void {
    if (t.notes.items.len == 0) return w.writeAll(screen);
    var stack: Writer.Allocating = .init(t.gpa);
    defer stack.deinit();
    // The oldest are left out where the screen has no rows for all.
    for (0..t.notes.items.len) |first| {
        stack.clearRetainingCapacity();
        try t.writeStack(&stack.writer, t.notes.items[first..], size.width);
        if (tui.layout.size(stack.written()).height <= size.height) break;
    }
    const block = tui.layout.size(stack.written());
    const right = t.corner == .top_right or t.corner == .bottom_right;
    const bottom = t.corner == .bottom_left or t.corner == .bottom_right;
    const x = if (right) size.width -| block.width else 0;
    const y = if (bottom) size.height -| block.height else 0;
    try tui.layout.overlay(w, screen, stack.written(), x, y);
}

const testing = std.testing;

/// Pushes a toast on a key: i an info, e an error; t sets the timeout to the seconds typed.
const Demo = struct {
    toasts: Toast,

    pub fn update(m: *Demo, msg: tui.Msg) tui.Cmd {
        if (msg == .key) {
            if (msg.key.printable()) |c| switch (c) {
                'i' => return m.toasts.push(.info, "copied") catch .none,
                'e' => return m.toasts.push(.@"error", "failed") catch .none,
                '1'...'9' => m.toasts.timeout = .fromSeconds(c - '0'),
                else => {},
            };
        }
        return m.toasts.update(msg);
    }

    pub fn view(m: *const Demo, w: *Writer) Writer.Error!void {
        try w.writeAll("screen\n");
        try m.toasts.view(w);
    }

    pub fn deinit(m: *Demo) void {
        m.toasts.deinit();
    }
};

fn plain() Styles {
    var styles: Styles = .{};
    inline for (.{ "info", "success", "warning", "error" }) |name| @field(styles, name).style = .{};
    return styles;
}

test "toasts stack, newest last, and each expires after its own timeout" {
    var d: tui.testing.Driver(Demo) = try .init(testing.allocator, .{
        .toasts = .{ .gpa = testing.allocator, .styles = plain() },
    }, .{});
    defer d.deinit();
    try d.press("1");
    try d.press("i");
    try d.press("3");
    try d.press("e");
    try d.expectFrame("screen\n• copied\n✗ failed");
    try d.advance(.fromSeconds(1));
    try d.expectFrame("screen\n✗ failed");
    try d.advance(.fromSeconds(2));
    try d.expectFrame("screen");
    try testing.expect(!d.done());
}

test "past max, a new toast drops the oldest, whose tick then finds nothing" {
    var d: tui.testing.Driver(Demo) = try .init(testing.allocator, .{
        .toasts = .{ .gpa = testing.allocator, .max = 2, .styles = plain() },
    }, .{});
    defer d.deinit();
    try d.press("i");
    try d.press("e");
    try d.press("i");
    try d.expectFrame("screen\n✗ failed\n• copied");
    try d.advance(.fromSeconds(3));
    try d.expectFrame("screen");
}

test "over: the stack in a corner of the screen" {
    var toasts: Toast = .{ .gpa = testing.allocator, .styles = plain() };
    defer toasts.deinit();
    _ = try toasts.push(.warning, "low");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try toasts.over(&out.writer, "abcdefgh\nijklmnop\nqrstuvwx", .{ .width = 8, .height = 3 });
    var unstyled: Writer.Allocating = .init(testing.allocator);
    defer unstyled.deinit();
    try tui.ansi.strip(&unstyled.writer, out.written());
    try testing.expectEqualStrings("abcdefgh\nijklmnop\nqrs! low", unstyled.written());
    toasts.corner = .top_left;
    out.clearRetainingCapacity();
    unstyled.clearRetainingCapacity();
    try toasts.over(&out.writer, "abcdefgh\nijklmnop", .{ .width = 8, .height = 2 });
    try tui.ansi.strip(&unstyled.writer, out.written());
    try testing.expectEqualStrings("! lowfgh\nijklmnop", unstyled.written());
}

test "over: the screen beside the stack keeps its zones" {
    const Screen = struct {
        const rows = tui.zone.id("rows");
        toasts: Toast,
        clicked: ?u32 = null,

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            if (msg == .key) return m.toasts.push(.info, "hi") catch .none;
            if (msg == .mouse) m.clicked = if (msg.mouse.inZone(rows)) |hit| hit.index else null;
            return m.toasts.update(msg);
        }

        pub fn view(m: *const @This(), w: *Writer) Writer.Error!void {
            var screen: Writer.Allocating = .init(testing.allocator);
            defer screen.deinit();
            for (0..3) |i| {
                if (i > 0) try screen.writer.writeByte('\n');
                try tui.zone.block(&screen.writer, rows, @intCast(i), "row of text");
            }
            m.toasts.over(w, screen.written(), .{ .width = 11, .height = 3 }) catch
                return error.WriteFailed;
        }

        pub fn deinit(m: *@This()) void {
            m.toasts.deinit();
        }
    };
    var d: tui.testing.Driver(Screen) = try .init(testing.allocator, .{
        .toasts = .{ .gpa = testing.allocator, .styles = plain() },
    }, .{});
    defer d.deinit();
    try d.press("x");
    try d.expectFrame("row of text\nrow of text\nrow of • hi");
    try d.send(.{ .mouse = .{ .x = 2, .y = 2, .button = .left, .action = .press } });
    try testing.expectEqual(2, d.model().clicked.?);
    // Under the toast, the row is covered.
    try d.send(.{ .mouse = .{ .x = 8, .y = 2, .button = .left, .action = .press } });
    try testing.expectEqual(null, d.model().clicked);
    try d.send(.{ .mouse = .{ .x = 8, .y = 1, .button = .left, .action = .press } });
    try testing.expectEqual(1, d.model().clicked.?);
    // The marks are laid out, never written to the terminal.
    try testing.expect(std.mem.indexOf(u8, d.output.written(), "\x1b]7700") == null);
}

test "a long toast wraps to the terminal" {
    var toasts: Toast = .{ .gpa = testing.allocator, .styles = plain(), .terminal_width = 10 };
    defer toasts.deinit();
    _ = try toasts.push(.info, "saved the file");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try toasts.view(&out.writer);
    try testing.expectEqualStrings("• saved\n  the file", out.written());
}
