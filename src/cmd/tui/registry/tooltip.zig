//! A note shown beside the part of a zone the pointer rests on, after a delay: what a
//! button does, a cell's whole text. It hides when the pointer moves to another part or
//! leaves, and on a key or a click.
//!
//! ```zig
//! var tip: Tooltip = .{ .zone = rows };
//! // in start: report every movement
//! return .mouse(.motion);
//! // in update, for every message:
//! const cmd = tip.update(msg);
//! // in view: the screen, then the note over it for the part under the pointer
//! const text = if (tip.index()) |i| notes[i] else "";
//! try tip.over(w, screen, text, size);
//! ```
//!
//! Hovering needs the terminal to report a pointer with no button held: `Cmd.mouse(.motion)`
//! (`tui.Hover`). The note goes below the part, or above it when there is no room below,
//! moved left to stay on screen.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

const Tooltip = @This();

/// The zone whose parts have notes.
zone: u32,
/// How long the pointer rests before the note shows.
delay: std.Io.Duration = .fromMilliseconds(500),
/// The first of the tick ids the tooltip uses; give two tooltips in one program two.
tick: u32 = tui.zone.id("tooltip"),
hover: tui.Hover = .{},
/// The note is showing.
shown: bool = false,
/// Bumped each time the pointer reaches another part, so an older tick is ignored.
generation: u32 = 0,
styles: Styles = .{},

pub const Styles = struct {
    note: tui.Style = noteOf(tui.Theme.default),

    /// The note in `text`, reversed.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .note = noteOf(theme) };
    }

    fn noteOf(theme: tui.Theme) tui.Style {
        var note = theme.text;
        note.reverse = true;
        return note;
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(t: *Tooltip, theme: tui.Theme) void {
    t.styles = .fromTheme(theme);
}

/// Follows the pointer, and shows the note once it has rested `delay` on a part.
pub fn update(t: *Tooltip, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .mouse => |mouse| {
            if (mouse.action == .press) t.shown = false;
            if (!t.hover.feed(mouse, t.zone)) return .none;
            t.shown = false;
            t.generation +%= 1;
            if (t.hover.over == null) return .none;
            return .tick(t.delay, t.tick +% t.generation);
        },
        .tick => |id| if (id == t.tick +% t.generation and t.hover.over != null) {
            t.shown = true;
        },
        .key => t.shown = false,
        .focus => |focused| if (!focused) {
            t.shown = false;
            t.hover.clear();
        },
        else => {},
    }
    return .none;
}

/// The part whose note shows, if one does.
pub fn index(t: *const Tooltip) ?usize {
    return if (t.shown) t.hover.index() else null;
}

/// Writes `screen` with the note `text` over it beside the hovered part, while it shows;
/// `size` is the screen's.
pub fn over(
    t: *const Tooltip,
    w: *Writer,
    screen: []const u8,
    text: []const u8,
    size: tui.layout.Size,
) Writer.Error!void {
    if (t.index() == null or text.len == 0) return w.writeAll(screen);
    var buffer: [1024]u8 = undefined;
    var note: Writer = .fixed(&buffer);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        var rows: tui.width.Wrapper = .init(line, @max(size.width -| 2, 1));
        while (rows.next()) |row| {
            if (!first) note.writeByte('\n') catch break;
            first = false;
            t.styles.note.paint(&note, " ") catch break;
            t.styles.note.paint(&note, row.bytes) catch break;
            t.styles.note.paint(&note, " ") catch break;
        }
    }
    const block = tui.layout.size(note.buffered());
    const area = t.hover.area;
    const below = area.y + area.height;
    const y = if (below + block.height <= size.height or area.y < block.height)
        below
    else
        area.y - block.height;
    const x = @min(t.hover.x, size.width -| block.width);
    try tui.layout.overlay(w, screen, note.buffered(), x, y);
}

const testing = std.testing;

/// Three buttons with a note each.
const Demo = struct {
    tip: Tooltip = .{ .zone = tui.zone.id("buttons"), .styles = .{ .note = .{} } },

    const notes = [_][]const u8{ "saves the file", "opens one", "ends it" };

    pub fn update(d: *Demo, msg: tui.Msg) tui.Cmd {
        return d.tip.update(msg);
    }

    pub fn view(d: *const Demo, w: *Writer) Writer.Error!void {
        var buffer: [512]u8 = undefined;
        var screen: Writer = .fixed(&buffer);
        for ([_][]const u8{ "[save]", "[open]", "[quit]" }, 0..) |label, i| {
            if (i > 0) try screen.writeByte(' ');
            try tui.zone.begin(&screen, d.tip.zone, @intCast(i));
            try screen.writeAll(label);
            try tui.zone.end(&screen);
        }
        try screen.writeAll("\n");
        const text = if (d.tip.index()) |i| notes[i] else "";
        try d.tip.over(w, screen.buffered(), text, .{ .width = 30, .height = 4 });
    }
};

test "the note shows after the pointer rests, beside the part, and hides when it moves" {
    var d: tui.testing.Driver(Demo) = try .init(testing.allocator, .{}, .{
        .program = .{ .size = .{ .width = 30, .height = 4 } },
    });
    defer d.deinit();
    const open = try d.zoneAt(tui.zone.id("buttons"), 1);
    try d.mouse(open.x + 2, open.y, .none, .motion);
    try d.advance(.fromMilliseconds(300));
    try d.expectFrame("[save] [open] [quit]");
    try d.mouse(open.x + 3, open.y, .none, .motion); // the same part: the clock runs on
    try d.advance(.fromMilliseconds(200));
    try d.expectFrame("[save] [open] [quit]\n" ++ "           opens one ");
    try d.mouse(0, 3, .none, .motion);
    try d.expectFrame("[save] [open] [quit]");
    // Back, then away before the delay: the old tick does nothing.
    try d.mouse(open.x, open.y, .none, .motion);
    try d.mouse(0, 0, .none, .motion);
    try d.mouse(open.x, open.y, .none, .motion);
    try d.advance(.fromMilliseconds(300));
    try d.expectFrame("[save] [open] [quit]");
    try d.advance(.fromMilliseconds(200));
    try d.expectFrameContains("opens one");
    try d.press("x");
    try d.expectFrame("[save] [open] [quit]");
}

test "the note goes above the part when there is no room below" {
    var t: Tooltip = .{ .zone = 1, .shown = true, .styles = .{ .note = .{} } };
    t.hover = .{ .over = .{ .index = 0, .x = 0, .y = 0 }, .area = .{
        .x = 0,
        .y = 2,
        .width = 4,
        .height = 1,
    }, .x = 28, .y = 2 };
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try t.over(&w, "\n\nbtn", "hi", .{ .width = 30, .height = 3 });
    const spaces = "          " ++ "          " ++ "      ";
    try testing.expectEqualStrings("\n" ++ spaces ++ "\x1b[0m hi \x1b[0m\nbtn", w.buffered());
}

test "a note wider than the screen wraps" {
    var t: Tooltip = .{ .zone = 1, .shown = true, .styles = .{ .note = .{} } };
    t.hover = .{ .over = .{ .index = 0, .x = 0, .y = 0 }, .area = .{
        .x = 0,
        .y = 0,
        .width = 4,
        .height = 1,
    }, .x = 0, .y = 0 };
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try t.over(&w, "btn\n\n", "saves the file", .{ .width = 11, .height = 3 });
    const size = tui.layout.size(w.buffered());
    try testing.expect(size.width <= 11);
    try testing.expectEqual(3, size.height);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "file") != null);
}
