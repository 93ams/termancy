//! A context menu: actions in a box over the screen, opened by a right click where it
//! happened or by a key, chosen by the keys, a click, or the pointer. Items may be
//! separators, disabled, or show their shortcut.
//!
//! ```zig
//! var menu: Menu = .{ .items = &.{
//!     .{ .label = "Copy", .shortcut = "ctrl+c" },
//!     .{ .label = "Paste", .disabled = !can_paste },
//!     .separator,
//!     .{ .label = "Delete" },
//! } };
//! // in update, before anything else sees the message:
//! switch (menu.handle(msg)) {
//!     .ignored => {}, // not the menu's: handle it as usual
//!     .chosen => |i| return run(i),
//!     .consumed, .closed => return .none,
//! }
//! // in view: the screen, then the menu over it
//! try menu.over(w, screen, size);
//! ```
//!
//! Keys (`keys`): shift+f10 opens it at `x`, `y` (where the caller puts it); up/down (k/j)
//! move past separators and disabled items, home/end jump, enter chooses, esc closes. While
//! it is open, keys, the mouse, and pastes are the menu's: a click outside closes it
//! without reaching what is under it. Ticks and the rest stay the host's (`.ignored`); a
//! resize or a lost focus closes it and is the host's too. Each item's row is part of the zone `zone`, the index being the item's.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

const Menu = @This();

items: []const Item,
/// The menu shows.
open: bool = false,
/// Where its top left goes, in screen cells: the right click, or set by the caller before
/// the key opens it.
x: usize = 0,
y: usize = 0,
/// The highlighted item.
cursor: usize = 0,
zone: u32 = tui.zone.id("menu"),
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},

/// One entry; one without a label is a separator. `shortcut` is shown at the right, for
/// the key that does the same.
pub const Item = struct {
    label: []const u8 = "",
    shortcut: []const u8 = "",
    disabled: bool = false,

    pub const separator: Item = .{};

    fn isSeparator(item: Item) bool {
        return item.label.len == 0;
    }
};

pub const Action = enum { open, up, down, first, last, choose, close };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"shift+f10"}, .action = .open, .help = "menu" },
    .{ .keys = &.{ "up", "k" }, .action = .up, .help = "up" },
    .{ .keys = &.{ "down", "j" }, .action = .down, .help = "down" },
    .{ .keys = &.{"home"}, .action = .first },
    .{ .keys = &.{"end"}, .action = .last },
    .{ .keys = &.{"enter"}, .action = .choose, .help = "choose" },
    .{ .keys = &.{"esc"}, .action = .close, .help = "close" },
} };

pub const Styles = struct {
    border: tui.Style = tui.Theme.default.border,
    item: tui.Style = tui.Theme.default.text,
    cursor: tui.Style = tui.Theme.default.selected,
    disabled: tui.Style = tui.Theme.default.muted,
    shortcut: tui.Style = tui.Theme.default.subtle,

    /// The box in `border`, items in `text`, the highlighted one `selected`, disabled ones
    /// `muted`, shortcuts `subtle`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .border = theme.border,
            .item = theme.text,
            .cursor = theme.selected,
            .disabled = theme.muted,
            .shortcut = theme.subtle,
        };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(m: *Menu, theme: tui.Theme) void {
    m.styles = .fromTheme(theme);
}

/// What a message did to the menu.
pub const Event = union(enum) {
    /// The menu is closed and the message is not for it.
    ignored,
    /// The menu took the message.
    consumed,
    /// The menu closed without a choice.
    closed,
    /// The item at this index was chosen; the menu closed.
    chosen: usize,
};

/// Opens the menu with its top left at `x`, `y`, the first item that can be chosen
/// highlighted.
pub fn openAt(m: *Menu, x: usize, y: usize) void {
    m.open = true;
    m.x = x;
    m.y = y;
    m.cursor = 0;
    if (!m.choosable(0)) m.step(1);
}

fn choosable(m: *const Menu, index: usize) bool {
    if (index >= m.items.len) return false;
    const item = m.items[index];
    return !item.disabled and !item.isSeparator();
}

/// Moves the highlight to the next item that can be chosen in `direction`, if any.
fn step(m: *Menu, direction: isize) void {
    var i: isize = @intCast(m.cursor);
    while (true) {
        i += direction;
        if (i < 0 or i >= m.items.len) return;
        if (m.choosable(@intCast(i))) break;
    }
    m.cursor = @intCast(i);
}

/// Applies `msg`: opens the menu on a right click or `open`'s key, and, while it is open,
/// takes every message.
pub fn handle(m: *Menu, msg: tui.Msg) Event {
    if (!m.open) {
        switch (msg) {
            .key => |key| if (m.keys.match(key) == .open) {
                m.openAt(m.x, m.y);
                return .consumed;
            },
            .mouse => |mouse| if (mouse.button == .right and mouse.action == .press) {
                m.openAt(mouse.x, mouse.y);
                return .consumed;
            },
            else => {},
        }
        return .ignored;
    }
    switch (msg) {
        .key => |key| switch (m.keys.match(key) orelse return .consumed) {
            .open => {},
            .up => m.step(-1),
            .down => m.step(1),
            .first => {
                m.cursor = 0;
                if (!m.choosable(0)) m.step(1);
            },
            .last => {
                m.cursor = m.items.len -| 1;
                if (!m.choosable(m.cursor)) m.step(-1);
            },
            .choose => if (m.choosable(m.cursor)) return m.close(.{ .chosen = m.cursor }),
            .close => return m.close(.closed),
        },
        .mouse => |mouse| {
            const hit = mouse.inZone(m.zone);
            if (hit) |found| if (m.choosable(found.index)) {
                m.cursor = found.index;
                if (mouse.button == .left and mouse.action == .release) {
                    return m.close(.{ .chosen = found.index });
                }
            };
            if (hit == null and mouse.action == .press) return m.close(.closed);
        },
        .paste => {},
        // Closed, and still the host's: it needs the size, and a lost focus.
        .resize, .focus => {
            _ = m.close(.closed);
            return .ignored;
        },
        else => return .ignored,
    }
    return .consumed;
}

fn close(m: *Menu, event: Event) Event {
    m.open = false;
    return event;
}

/// The box: a border around one row per item, each as wide as the widest.
pub fn view(m: *const Menu, w: *Writer) Writer.Error!void {
    try m.writeBox(w, null);
}

/// `view` in `columns`: without the shortcuts where they leave the labels too few, and with
/// long labels cut.
fn writeBox(m: *const Menu, w: *Writer, columns: ?usize) Writer.Error!void {
    var label_width: usize = 0;
    var shortcut_width: usize = 0;
    for (m.items) |item| {
        label_width = @max(label_width, tui.width.of(item.label));
        shortcut_width = @max(shortcut_width, tui.width.of(item.shortcut));
    }
    if (columns) |total| {
        const room = total -| 4;
        if (room < 2 + shortcut_width + @min(label_width, 8)) shortcut_width = 0;
        const beside = if (shortcut_width > 0) 2 + shortcut_width else 0;
        label_width = @min(label_width, room -| beside);
    }
    const inner = 1 + label_width + (if (shortcut_width > 0) 2 + shortcut_width else 0) + 1;
    try m.rule(w, "╭", "╮", inner);
    for (m.items, 0..) |item, i| {
        try w.writeByte('\n');
        try m.styles.border.paint(w, "│");
        try tui.zone.begin(w, m.zone, @intCast(i));
        if (item.isSeparator()) try m.repeat(w, "─", inner) else {
            const a = item;
            {
                const style = if (a.disabled)
                    m.styles.disabled
                else if (i == m.cursor) m.styles.cursor else m.styles.item;
                try style.writeSgr(w);
                try w.writeByte(' ');
                var buffer: [512]u8 = undefined;
                var cut: Writer = .fixed(&buffer);
                const long = tui.width.of(a.label) > label_width;
                if (long) tui.width.truncate(&cut, a.label, label_width, "…") catch {};
                // A wide character that did not fit whole leaves a column to pad.
                const label = if (long) cut.buffered() else a.label;
                try w.writeAll(label);
                var pad = label_width - tui.width.of(label) + 1;
                if (shortcut_width > 0) {
                    pad += 2 + shortcut_width - tui.width.of(a.shortcut);
                    try w.splatByteAll(' ', pad - 1);
                    if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
                    try (if (a.disabled) style else m.styles.shortcut).paint(w, a.shortcut);
                    try style.paint(w, " ");
                } else {
                    try w.splatByteAll(' ', pad);
                    if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
                }
            }
        }
        try tui.zone.end(w);
        try m.styles.border.paint(w, "│");
    }
    try w.writeByte('\n');
    try m.rule(w, "╰", "╯", inner);
}

fn rule(m: *const Menu, w: *Writer, left: []const u8, right: []const u8, inner: usize) !void {
    try m.styles.border.paint(w, left);
    try m.repeat(w, "─", inner);
    try m.styles.border.paint(w, right);
}

fn repeat(m: *const Menu, w: *Writer, glyph: []const u8, count: usize) Writer.Error!void {
    try m.styles.border.writeSgr(w);
    for (0..count) |_| try w.writeAll(glyph);
    if (m.styles.border.hasSgr()) try w.writeAll(tui.ansi.reset);
}

/// Writes `screen` with the menu over it while open, moved to stay inside `size` (the
/// screen's).
pub fn over(
    m: *const Menu,
    w: *Writer,
    screen: []const u8,
    size: tui.layout.Size,
) Writer.Error!void {
    if (!m.open) return w.writeAll(screen);
    var buffer: [8192]u8 = undefined;
    var box: Writer = .fixed(&buffer);
    m.writeBox(&box, size.width) catch return w.writeAll(screen);
    const block = tui.layout.size(box.buffered());
    const x = @min(m.x, size.width -| block.width);
    const y = @min(m.y, size.height -| block.height);
    try tui.layout.overlay(w, screen, box.buffered(), x, y);
}

const testing = std.testing;

/// A screen of text with the menu over it; the item chosen last.
const Demo = struct {
    menu: Menu = .{ .items = &.{
        .{ .label = "Copy", .shortcut = "ctrl+c" },
        .{ .label = "Paste", .disabled = true },
        .separator,
        .{ .label = "Delete" },
    }, .styles = plain },
    chosen: ?usize = null,
    clicks: usize = 0,

    const plain: Styles = .{
        .border = .{},
        .item = .{},
        .cursor = .{},
        .disabled = .{},
        .shortcut = .{},
    };

    pub fn update(d: *Demo, msg: tui.Msg) tui.Cmd {
        switch (d.menu.handle(msg)) {
            .ignored => if (msg == .mouse and msg.mouse.action == .press) {
                d.clicks += 1;
            },
            .chosen => |i| d.chosen = i,
            .consumed, .closed => {},
        }
        return .none;
    }

    pub fn view(d: *const Demo, w: *Writer) Writer.Error!void {
        try d.menu.over(w, "line one\nline two\nline three\nline four\nline five\nline six\n" ++
            "line seven\nline eight", .{ .width = 30, .height = 8 });
    }
};

test "a right click opens it there; keys skip what cannot be chosen; enter chooses" {
    var d: tui.testing.Driver(Demo) = try .init(testing.allocator, .{}, .{
        .program = .{ .size = .{ .width = 30, .height = 8 } },
    });
    defer d.deinit();
    try d.mouse(2, 1, .right, .press);
    try d.expectFrame(
        \\line one
        \\li╭────────────────╮
        \\li│ Copy    ctrl+c │
        \\li│ Paste          │
        \\li│────────────────│
        \\li│ Delete         │
        \\li╰────────────────╯
        \\line eight
    );
    try testing.expectEqual(0, d.model().menu.cursor);
    try d.press("down"); // past Paste and the separator
    try testing.expectEqual(3, d.model().menu.cursor);
    try d.press("down");
    try testing.expectEqual(3, d.model().menu.cursor);
    try d.press("enter");
    try testing.expectEqual(3, d.model().chosen.?);
    try testing.expect(!d.model().menu.open);
    try d.expectFrame("line one\nline two\nline three\nline four\nline five\nline six\n" ++
        "line seven\nline eight");
}

test "a click chooses an item; a click outside closes it and reaches nothing else" {
    var d: tui.testing.Driver(Demo) = try .init(testing.allocator, .{}, .{
        .program = .{ .size = .{ .width = 30, .height = 8 } },
    });
    defer d.deinit();
    try d.press("shift+f10");
    try testing.expect(d.model().menu.open);
    const paste = try d.zoneAt(d.model().menu.zone, 1);
    try d.mouse(paste.x, paste.y, .left, .press);
    try d.mouse(paste.x, paste.y, .left, .release);
    try testing.expect(d.model().menu.open); // disabled
    try d.mouse(29, 7, .left, .press);
    try testing.expect(!d.model().menu.open);
    try testing.expectEqual(0, d.model().clicks);
    try d.press("shift+f10");
    const delete = try d.zoneAt(d.model().menu.zone, 3);
    try d.mouse(delete.x, delete.y, .left, .press);
    try d.mouse(delete.x, delete.y, .left, .release);
    try testing.expectEqual(3, d.model().chosen.?);
    try d.press("shift+f10");
    try d.press("esc");
    try testing.expect(!d.model().menu.open);
}

test "while open, ticks and resizes still reach the host" {
    var m: Menu = .{ .items = &.{.{ .label = "Copy" }} };
    m.openAt(0, 0);
    try testing.expectEqual(Event.ignored, m.handle(.{ .tick = 3 }));
    try testing.expect(m.open);
    try testing.expectEqual(Event.consumed, m.handle(.{ .paste = "x" }));
    try testing.expectEqual(Event.ignored, m.handle(.{ .resize = .{ .width = 9, .height = 9 } }));
    try testing.expect(!m.open);
}

test "on a narrow screen the shortcuts go first, then the labels are cut" {
    var m: Menu = .{
        .items = &.{
            .{ .label = "Copy", .shortcut = "ctrl+c" },
            .{ .label = "Paste special" },
            .{ .label = "中文字中文" },
        },
        .open = true,
    };
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try m.writeBox(&w, 12);
    var text: [512]u8 = undefined;
    var plain: Writer = .fixed(&text);
    try tui.ansi.downsample(&plain, w.buffered(), .none);
    var bare: [512]u8 = undefined;
    var out: Writer = .fixed(&bare);
    try tui.ansi.strip(&out, plain.buffered());
    const expected = "╭──────────╮\n│ Copy     │\n│ Paste s… │\n│ 中文字…  │\n╰──────────╯";
    try testing.expectEqualStrings(expected, out.buffered());
}
