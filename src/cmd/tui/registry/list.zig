//! A scrollable list of items with a cursor: the building block of `select`, `multiselect`,
//! and `filter`.
//!
//! ```zig
//! var list: List = .{ .items = &.{ "apple", "banana", "cherry" }, .height = 5 };
//! _ = list.update(msg); // up/down, j/k, pgup/pgdown (left/right, h/l), home/end, g/G
//! const choice = list.current(); // "apple"
//! ```
//!
//! The list only moves: it never quits and has no notion of choosing. Embed it in a model
//! that decides what enter and esc mean, or use `select`. Models that type text (such as
//! `filter`) call `moveBy`, `page`, and `moveTo` instead of `update`, so letters stay theirs.
//!
//! At most `height` items are shown; the window scrolls to keep the cursor visible. Rows
//! wider than the terminal are cut with an ellipsis, so one item is always one row.
//!
//! The mouse (with `Options.mouse` in a full-screen program): the wheel moves the cursor,
//! and a click puts it on the item clicked: each row is part of the zone `zone`
//! (`tui.zone`), so the list need not know where on screen it is drawn. The row under the
//! pointer shows in `styles.hover` (`tui.Hover`; every movement with `Cmd.mouse(.motion)`).
//!
//! `scrollbar` draws one in the last column when there are more items than fit.
//!
//! Reordering, with `reorderable`: alt+up and alt+down move the highlighted item, and a row
//! dragged onto another drops there (the target row shows `drop_prefix` meanwhile; Escape
//! cancels). Dragged to the first or last row shown, or past it, the list scrolls a row for
//! each movement of the pointer, and goes on while it is held there, if the model returns
//! `update`'s command; the wheel scrolls it too. The items are the caller's, so `reorder`
//! returns the move for the model to apply (`Reorder.apply`):
//!
//! ```zig
//! const cmd = list.update(msg);
//! if (list.reorder(msg)) |move| move.apply([]const u8, &items);
//! return cmd;
//! ```

const std = @import("std");
const tui = @import("tui");

const List = @This();

items: []const []const u8,
/// The index of the highlighted item.
cursor: usize = 0,
/// The index of the first item shown.
offset: usize = 0,
/// The most items shown at once.
height: usize = 10,
/// Up on the first item goes to the last, and down on the last to the first.
wrap: bool = false,
/// The terminal's width, from the last resize; rows are cut to fit.
width: ?usize = null,
/// Written before the highlighted item.
cursor_prefix: []const u8 = "> ",
/// Written before every other item; as wide as `cursor_prefix`.
item_prefix: []const u8 = "  ",
/// The zone the rows are marked in, for mouse clicks; give two lists in one view two.
zone: u32 = tui.zone.id("list"),
/// Items move with alt+up and alt+down, and by dragging (`reorder`).
reorderable: bool = false,
/// Written before the row a dragged item would drop on; as wide as `cursor_prefix`.
drop_prefix: []const u8 = "» ",
/// The drag under way, and the row it would drop on.
drag: tui.Drag = .{},
drop: ?usize = null,
/// The way a dragged row held where it is scrolls the list: up (-1), down (1), or not (0).
edge: isize = 0,
/// The row under the pointer.
hover: tui.Hover = .{},
/// Keep the last column of `width` for a scrollbar, drawn when there is something to scroll to.
/// Text selected with the mouse (`tui.Selection`) has it too, unless alt selects a rectangle.
scrollbar: bool = false,
styles: Styles = .{},

pub const Styles = struct {
    /// The highlighted row: its prefix, and its text unless `cursor_text` is set.
    cursor: tui.Style = .{ .fg = .{ .indexed = 212 } },
    /// The highlighted item's text, when it differs from its prefix.
    cursor_text: ?tui.Style = null,
    item: tui.Style = .{},
    /// The item under the pointer, unless it is highlighted.
    hover: tui.Style = .{ .underline = true },
    scrollbar: tui.Style = .{ .fg = .{ .indexed = 238 } },

    /// The roles of `theme`: the cursor in `accent`, items in `text`, the hovered one
    /// underlined, the scrollbar in `border`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        var hover = theme.text;
        hover.underline = true;
        return .{
            .cursor = theme.accent,
            .item = theme.text,
            .hover = hover,
            .scrollbar = theme.border,
        };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(list: *List, theme: tui.Theme) void {
    list.styles = .fromTheme(theme);
}

/// The first and one-past-the-last index of the items on screen.
pub const Window = struct { start: usize, end: usize };

/// Between the rows that scroll by while a dragged one is held at an edge.
const drag_scroll: std.Io.Duration = .fromMilliseconds(100);

/// Moves on navigation keys and records the terminal width. Never quits: its command is the
/// timer that scrolls while a dragged row is held at an edge.
pub fn update(list: *List, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| _ = list.handleKey(key),
        .mouse => |mouse| {
            _ = list.handleMouse(mouse);
            // `reorder` has yet to see where this movement leads.
            if (list.drag.held != null and mouse.action == .motion) {
                return .after(list.zone, drag_scroll);
            }
        },
        .tick => |id| if (id == list.zone and list.drag.dragging() and list.edge != 0) {
            const before = list.offset;
            list.scrollDrag(list.edge);
            if (list.offset != before) return .after(list.zone, drag_scroll);
        },
        .resize => |size| list.width = size.width,
        else => {},
    }
    return .none;
}

/// Applies a navigation key; returns whether the key was one.
pub fn handleKey(list: *List, key: tui.input.Key) bool {
    if (key.matches("up") or key.matches("k") or key.matches("ctrl+p")) {
        list.step(-1);
    } else if (key.matches("down") or key.matches("j") or key.matches("ctrl+n")) {
        list.step(1);
    } else if (key.matches("pgup") or key.matches("ctrl+b") or key.matches("left") or
        key.matches("h"))
    {
        list.page(-1);
    } else if (key.matches("pgdown") or key.matches("ctrl+f") or key.matches("right") or
        key.matches("l"))
    {
        list.page(1);
    } else if (key.matches("home") or key.matches("g")) {
        list.moveTo(0);
    } else if (key.matches("end") or key.matches("G")) {
        list.moveTo(list.items.len -| 1);
    } else return false;
    return true;
}

/// Applies a mouse event: the wheel moves the cursor; a left click on a row puts the
/// cursor on its item and returns that item's index.
pub fn handleMouse(list: *List, mouse: tui.input.Mouse) ?usize {
    _ = list.hover.feed(mouse, list.zone);
    switch (mouse.button) {
        .wheel_up => if (list.drag.dragging()) list.scrollDrag(-1) else list.moveBy(-1),
        .wheel_down => if (list.drag.dragging()) list.scrollDrag(1) else list.moveBy(1),
        .left => if (mouse.action == .press) {
            const hit = mouse.inZone(list.zone) orelse return null;
            if (hit.index < list.items.len) {
                list.moveTo(hit.index);
                return hit.index;
            }
        },
        else => {},
    }
    return null;
}

/// A move of one item: the item at `from` goes to `to`, the ones between shift over.
pub const Reorder = struct {
    from: usize,
    to: usize,

    /// Moves the item in `items`, as the list shows it after `reorder`.
    pub fn apply(r: Reorder, comptime T: type, items: []T) void {
        if (r.from < r.to) std.mem.rotate(T, items[r.from .. r.to + 1], 1);
        if (r.to < r.from) std.mem.rotate(T, items[r.to .. r.from + 1], r.from - r.to);
    }
};

/// For a `reorderable` list, the move `msg` asks for: alt+up or alt+down on the highlighted
/// item, or a row dragged onto another. The cursor follows the item, so apply the move to
/// the items (`Reorder.apply`) before the next view. Null for anything else.
pub fn reorder(list: *List, msg: tui.Msg) ?Reorder {
    if (!list.reorderable or list.items.len == 0) return null;
    switch (msg) {
        .key => |key| {
            if (list.drag.dragging() and key.matches("esc")) {
                list.drag.cancel();
                list.drop = null;
                list.scroll();
                return null;
            }
            const from = list.cursor;
            const to = if (key.matches("alt+up") and from > 0)
                from - 1
            else if (key.matches("alt+down") and from + 1 < list.items.len)
                from + 1
            else
                return null;
            list.moveTo(to);
            return .{ .from = from, .to = to };
        },
        .mouse => |mouse| {
            const event = list.drag.feed(mouse, list.zone) orelse {
                if (!list.drag.dragging()) list.drop = null;
                return null;
            };
            const from = event.from.index;
            const over = if (event.over) |hit| hit.index else list.items.len;
            const to = if (over < list.items.len) over else list.drop orelse from;
            if (event.phase != .drop) {
                list.drop = to;
                const shown = list.window();
                const up = event.dy < 0 and to == shown.start;
                const down = event.dy > 0 and to + 1 == shown.end;
                list.edge = if (up) -1 else if (down) 1 else 0;
                if (list.edge != 0) list.scrollDrag(list.edge);
                return null;
            }
            list.drop = null;
            if (from >= list.items.len or to >= list.items.len or to == from) {
                list.scroll();
                return null;
            }
            list.moveTo(to);
            return .{ .from = from, .to = to };
        },
        else => return null,
    }
}

/// Moves the cursor by `delta` items, stopping at either end.
pub fn moveBy(list: *List, delta: isize) void {
    const target = @as(isize, @intCast(list.cursor)) + delta;
    list.moveTo(@intCast(@max(0, target)));
}

/// Moves the cursor one item up (`delta` -1) or down (1), round to the other end when
/// `wrap` is on.
pub fn step(list: *List, delta: isize) void {
    const last = list.items.len -| 1;
    if (list.wrap and delta < 0 and list.cursor == 0) return list.moveTo(last);
    if (list.wrap and delta > 0 and list.cursor == last) return list.moveTo(0);
    list.moveBy(delta);
}

/// Moves the cursor a screenful up (`direction` < 0) or down.
pub fn page(list: *List, direction: isize) void {
    list.moveBy(direction * @as(isize, @intCast(@max(list.height, 1))));
}

/// Puts the cursor on `index` (clamped to the items) and scrolls it into view.
pub fn moveTo(list: *List, index: usize) void {
    list.cursor = @min(index, list.items.len -| 1);
    list.scroll();
}

/// Replaces the items, keeping the cursor in range and, unless a row is dragged, on screen.
pub fn setItems(list: *List, items: []const []const u8) void {
    const offset = list.offset;
    list.items = items;
    list.moveTo(list.cursor);
    if (list.drag.dragging()) list.offset = @min(offset, items.len -| @max(list.height, 1));
}

/// Scrolls the window by `delta` rows, the row a dragged item would drop on with it: the
/// pointer stays where it is.
fn scrollDrag(list: *List, delta: isize) void {
    const before = list.offset;
    const last = list.items.len -| @max(list.height, 1);
    list.offset = @min(if (delta < 0) before -| @abs(delta) else before + @abs(delta), last);
    if (list.drop) |*drop| drop.* = (drop.* + list.offset) -| before;
}

/// Adjusts `offset` so the cursor is inside the window.
fn scroll(list: *List) void {
    const height = @max(list.height, 1);
    if (list.cursor < list.offset) list.offset = list.cursor;
    if (list.cursor >= list.offset + height) list.offset = list.cursor + 1 - height;
    list.offset = @min(list.offset, list.items.len -| height);
}

/// The items on screen.
pub fn window(list: *const List) Window {
    const start = @min(list.offset, list.items.len);
    return .{ .start = start, .end = @min(start + list.height, list.items.len) };
}

/// The highlighted item, or null when the list is empty.
pub fn current(list: *const List) ?[]const u8 {
    if (list.items.len == 0) return null;
    return list.items[list.cursor];
}

/// One row per item on screen; nothing for an empty list.
pub fn view(list: *const List, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const shown = list.window();
    for (shown.start..shown.end) |i| {
        if (i > shown.start) try w.writeByte('\n');
        try list.writeRow(w, i, list.items[i]);
    }
}

/// The style item `index`'s text is drawn in, for models that restart it after a style of
/// their own within the row.
pub fn textStyle(list: *const List, index: usize) tui.Style {
    if (index != list.cursor) {
        return if (list.hover.index() == index) list.styles.hover else list.styles.item;
    }
    return list.styles.cursor_text orelse list.styles.cursor;
}

/// The scrollbar, when there is one and a column for it.
fn bar(list: *const List) ?tui.layout.Scrollbar {
    if (!list.scrollbar or (list.width orelse 0) < 2) return null;
    const shown = list.window();
    return .{ .total = list.items.len, .shown = shown.end - shown.start, .offset = shown.start };
}

/// Writes item `index` as the list shows it, with `text` in place of the item, so
/// models built on the list can decorate items (marks, highlights) and keep its look.
pub fn writeRow(
    list: *const List,
    w: *std.Io.Writer,
    index: usize,
    text: []const u8,
) std.Io.Writer.Error!void {
    const scrollbar = list.bar();
    const width = if (scrollbar != null) list.width.? - 1 else list.width;
    try tui.zone.begin(w, list.zone, @intCast(index));
    const is_cursor = index == list.cursor;
    const is_drop = list.drop == index and !is_cursor;
    const prefix = if (is_drop)
        list.drop_prefix
    else if (is_cursor) list.cursor_prefix else list.item_prefix;
    const before = if (is_cursor or is_drop) list.styles.cursor else list.styles.item;
    try before.paintCut(w, prefix, width);
    const style = list.textStyle(index);
    try style.writeSgr(w);
    const room = if (width) |columns| columns -| tui.width.of(prefix) else null;
    if (room) |columns| {
        try tui.width.truncate(w, text, columns, "…");
    } else {
        try w.writeAll(text);
    }
    if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
    try tui.zone.end(w);
    const drawn = scrollbar orelse return;
    if (!drawn.needed()) return;
    const written = tui.width.of(text);
    // Cut, it may end a column early: before a wide character that did not fit.
    try w.splatByteAll(' ', room.? -| if (written > room.?) cutWidth(text, room.?) else written);
    try list.styles.scrollbar.paint(w, drawn.glyph(index -| drawn.offset));
}

/// The width `tui.width.truncate` leaves of `text`, which is wider than `room`.
fn cutWidth(text: []const u8, room: usize) usize {
    if (room == 0) return 0;
    var used: usize = 0;
    var it: tui.width.Iterator = .init(text);
    while (it.next()) |cluster| {
        if (used + cluster.width > room - 1) break;
        used += cluster.width;
    }
    return used + 1;
}

const testing = std.testing;
/// The rounds of the test with random events.
const rounds = 50;
const fruits = [_][]const u8{ "apple", "banana", "cherry", "damson", "elder", "fig", "grape" };

/// What `view` shows, without its zone marks.
fn viewText(list: *const List, buffer: []u8) ![]const u8 {
    var marked: std.Io.Writer.Allocating = .init(testing.allocator);
    defer marked.deinit();
    try list.view(&marked.writer);
    var w: std.Io.Writer = .fixed(buffer);
    try tui.ansi.downsample(&w, marked.written(), .truecolor);
    return w.buffered();
}

fn startList(driver: *tui.testing.Driver(List), list: List) !void {
    driver.* = try .init(testing.allocator, list, .{});
}

test "the cursor moves and stops at either end" {
    var d: tui.testing.Driver(List) = undefined;
    try startList(&d, .{ .items = fruits[0..3] });
    defer d.deinit();
    try d.expectFrame("> apple\n  banana\n  cherry");
    try d.press("down");
    try d.press("j");
    try d.expectFrame("  apple\n  banana\n> cherry");
    try d.press("down");
    try testing.expectEqual(2, d.model().cursor);
    try d.press("up");
    try d.press("k");
    try d.press("k");
    try d.expectFrame("> apple\n  banana\n  cherry");
    try testing.expect(!d.done());
}

test "a window of height items scrolls with the cursor" {
    var d: tui.testing.Driver(List) = undefined;
    try startList(&d, .{ .items = &fruits, .height = 3 });
    defer d.deinit();
    try d.expectFrame("> apple\n  banana\n  cherry");
    for (0..3) |_| try d.press("down");
    try d.expectFrame("  banana\n  cherry\n> damson");
    try d.press("end");
    try d.expectFrame("  elder\n  fig\n> grape");
    try d.press("up");
    try d.press("up");
    try d.press("up");
    try d.expectFrame("> damson\n  elder\n  fig");
    try d.press("home");
    try d.expectFrame("> apple\n  banana\n  cherry");
    try d.press("G");
    try testing.expectEqualStrings("grape", d.model().current().?);
    try d.press("g");
    try testing.expectEqual(0, d.model().offset);
}

test "page up and page down move a screenful" {
    var d: tui.testing.Driver(List) = undefined;
    try startList(&d, .{ .items = &fruits, .height = 3 });
    defer d.deinit();
    try d.press("pgdown");
    try testing.expectEqual(3, d.model().cursor);
    try d.press("pgdown");
    try d.press("pgdown");
    try testing.expectEqual(6, d.model().cursor);
    try d.press("pgup");
    try testing.expectEqual(3, d.model().cursor);
    try d.expectFrame("> damson\n  elder\n  fig");
}

test "wrap: past either end to the other; left and right page" {
    var d: tui.testing.Driver(List) = undefined;
    try startList(&d, .{ .items = &fruits, .height = 3, .wrap = true });
    defer d.deinit();
    try d.press("up");
    try testing.expectEqual(6, d.model().cursor);
    try d.press("down");
    try testing.expectEqual(0, d.model().cursor);
    try d.press("right");
    try d.press("l");
    try testing.expectEqual(6, d.model().cursor);
    try d.press("h");
    try d.press("left");
    try testing.expectEqual(0, d.model().cursor);
}

test "rows are cut to the terminal width" {
    const list: List = .{ .items = &.{ "a long item name", "short" } };
    var d: tui.testing.Driver(List) = try .init(testing.allocator, list, .{
        .program = .{ .size = .{ .width = 8, .height = 5 } },
    });
    defer d.deinit();
    try d.expectFrame("> a lon…\n  short");
}

test "an empty list draws nothing and ignores keys" {
    var d: tui.testing.Driver(List) = undefined;
    try startList(&d, .{ .items = &.{} });
    defer d.deinit();
    try d.expectFrame("");
    try d.press("down");
    try d.press("end");
    try testing.expectEqual(null, d.model().current());
    try testing.expectEqual(0, d.model().cursor);
}

test "setItems keeps the cursor in range" {
    var list: List = .{ .items = &fruits, .height = 2 };
    list.moveTo(6);
    list.setItems(fruits[0..2]);
    try testing.expectEqual(1, list.cursor);
    try testing.expectEqual(0, list.offset);
    try testing.expectEqual(List.Window{ .start = 0, .end = 2 }, list.window());
}

test "the cursor's prefix and text styled apart" {
    var buffer: [64]u8 = undefined;
    const list: List = .{
        .items = &.{"a"},
        .styles = .{ .cursor = .{ .bold = true }, .cursor_text = .{} },
    };
    try testing.expectEqualStrings("\x1b[1m> \x1b[0ma", try viewText(&list, &buffer));
}

test "the cursor row is styled" {
    var buffer: [128]u8 = undefined;
    const list: List = .{ .items = &.{ "a", "b" } };
    try testing.expectEqualStrings(
        "\x1b[38;5;212m> \x1b[0m\x1b[38;5;212ma\x1b[0m\n  b",
        try viewText(&list, &buffer),
    );
}

test "the mouse: a click on a row, wherever the list is drawn, moves the cursor there" {
    // The list below a title and indented in a border, as a larger view would draw it.
    const Boxed = struct {
        list: List,

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            return m.list.update(msg);
        }

        pub fn view(m: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            var body: std.Io.Writer.Allocating = .init(testing.allocator);
            defer body.deinit();
            try m.list.view(&body.writer);
            try w.writeAll("Fruit\n");
            const box: tui.Style = .{ .border = .rounded, .padding = .symmetric(0, 2) };
            try box.render(w, body.written());
        }
    };
    var d: tui.testing.Driver(Boxed) = try .init(testing.allocator, .{
        .list = .{ .items = &fruits, .height = 3 },
    }, .{});
    defer d.deinit();
    try d.press("down");
    try d.press("down");
    try d.press("down");
    try d.click(tui.zone.id("list"), 2);
    try testing.expectEqual(2, d.model().list.cursor);
    // Below the title and the top border, the rows show banana, cherry, and damson.
    try d.send(.{ .mouse = .{ .x = 5, .y = 3, .button = .left, .action = .press } });
    try testing.expectEqual(2, d.model().list.cursor);
    try d.send(.{ .mouse = .{ .x = 5, .y = 2, .button = .left, .action = .press } });
    try testing.expectEqual(1, d.model().list.cursor);
    // The border and the padding are not rows.
    try d.send(.{ .mouse = .{ .x = 0, .y = 2, .button = .left, .action = .press } });
    try d.send(.{ .mouse = .{ .x = 5, .y = 1, .button = .left, .action = .press } });
    try testing.expectEqual(1, d.model().list.cursor);
}

test "reorderable: alt+up and alt+down move the item, a drag drops it on another row" {
    const Ordered = struct {
        items: [4][]const u8 = .{ "a", "b", "c", "d" },
        list: List = .{ .items = &.{}, .reorderable = true },

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            m.list.items = &m.items;
            _ = m.list.update(msg);
            if (m.list.reorder(msg)) |move| move.apply([]const u8, &m.items);
            return .none;
        }

        pub fn view(m: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            var list = m.list;
            list.items = &m.items;
            try list.view(w);
        }
    };
    var d: tui.testing.Driver(Ordered) = try .init(testing.allocator, .{}, .{});
    defer d.deinit();
    try d.press("alt+down");
    try d.press("alt+down");
    try d.expectFrame("  b\n  c\n> a\n  d");
    try d.press("alt+up");
    try d.expectFrame("  b\n> a\n  c\n  d");
    try d.press("alt+up");
    try d.press("alt+up");
    try d.expectFrame("> a\n  b\n  c\n  d");
    // Mid-drag the target row shows the drop prefix, and the release drops there.
    const rows = tui.zone.id("list");
    const from = try d.zoneAt(rows, 0);
    try d.mouse(from.x, from.y, .left, .press);
    try d.mouse(from.x, from.y + 2, .left, .motion);
    try d.expectFrame("> a\n  b\n» c\n  d");
    try d.mouse(from.x, from.y + 2, .left, .release);
    try d.expectFrame("  b\n  c\n> a\n  d");
    // From the last row to the first.
    try d.drag(try d.zoneAt(rows, 3), try d.zoneAt(rows, 0));
    try d.expectFrame("> d\n  b\n  c\n  a");
    // Escape cancels a drag; a click is no move.
    try d.mouse(from.x, from.y + 1, .left, .press);
    try d.mouse(from.x, from.y + 3, .left, .motion);
    try d.press("esc");
    try d.mouse(from.x, from.y + 3, .left, .release);
    try d.expectFrame("  d\n> b\n  c\n  a");
}

test "a drag to the first or last row shown scrolls, and drops on the row under the pointer" {
    const Long = struct {
        order: [100]u8 = undefined,
        names: [100][]const u8 = undefined,
        list: List = .{ .items = &.{}, .reorderable = true, .height = 5 },
        move: ?Reorder = null,

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            for (&m.names, m.order) |*name, i| name.* = labels[i];
            m.list.setItems(&m.names); // on every message, as a model may
            const cmd = m.list.update(msg);
            m.move = m.list.reorder(msg);
            if (m.move) |move| move.apply([]const u8, &m.names);
            if (m.move) |move| move.apply(u8, &m.order);
            return cmd;
        }

        pub fn view(m: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            var list = m.list;
            list.items = &m.names;
            try list.view(w);
        }

        const labels = blk: {
            @setEvalBranchQuota(20_000);
            var all: [100][]const u8 = undefined;
            for (&all, 0..) |*name, i| name.* = std.fmt.comptimePrint("{d}", .{i});
            break :blk all;
        };
    };
    var long: Long = .{};
    for (&long.order, 0..) |*o, i| o.* = @intCast(i);
    var d: tui.testing.Driver(Long) = try .init(testing.allocator, long, .{});
    defer d.deinit();
    try d.send(.{ .focus = true });
    const list = &d.model().list;
    try d.mouse(2, 1, .left, .press);
    try d.mouse(2, 4, .left, .motion);
    try d.expectFrame("> 1\n  2\n  3\n  4\n» 5");
    try d.mouse(3, 4, .left, .motion);
    try d.mouse(3, 5, .left, .motion); // past the last row
    try d.mouse(3, 5, .wheel_down, .press);
    try d.expectFrame("  4\n  5\n  6\n  7\n» 8");
    try d.mouse(3, 4, .left, .release);
    try testing.expectEqual(Reorder{ .from = 1, .to = 8 }, d.model().move.?);
    try d.expectFrame("  5\n  6\n  7\n  8\n> 1");
    // Escape cancels, and the highlighted row is in view again.
    try d.mouse(2, 2, .left, .press);
    for (0..9) |i| try d.mouse(@intCast(i), 0, .left, .motion);
    try testing.expectEqual(0, list.offset);
    try d.press("esc");
    try testing.expectEqual(2, list.offset);
    try d.mouse(2, 0, .left, .release);

    // Held at an edge, it scrolls on, to the end and no further; moved off it, it stops.
    try d.mouse(2, 2, .left, .press);
    try d.mouse(2, 4, .left, .motion);
    const start = list.offset;
    try d.advance(.fromMilliseconds(350));
    try testing.expectEqual(start + 3, list.offset);
    try testing.expectEqual(start + 3 + 4, list.drop.?);
    try d.mouse(2, 3, .left, .motion);
    try d.advance(.fromSeconds(1));
    try testing.expectEqual(start + 3, list.offset);
    try d.mouse(2, 4, .left, .motion);
    try d.advance(.fromSeconds(20));
    try testing.expectEqual(95, list.offset);
    try testing.expectEqual(null, d.program.nextDeadline());
    try d.mouse(2, 0, .left, .motion);
    try d.advance(.fromSeconds(20));
    try testing.expectEqual(0, list.offset);
    try d.press("esc");
    try d.mouse(2, 0, .left, .release);

    // Wherever a drag goes, it drops on the row it is released over; a click moves nothing.
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..rounds) |_| {
        const from = list.offset + 2;
        try d.mouse(2, 2, .left, .press);
        for (0..random.uintLessThan(usize, 12)) |_| {
            const x = random.uintLessThan(u16, 2);
            try d.mouse(x, random.uintLessThan(u16, 5), .left, .motion);
            try d.advance(.fromMilliseconds(random.uintLessThan(u16, 400)));
        }
        const y = random.uintLessThan(u16, 5);
        if (list.drag.dragging()) try testing.expect(list.drop.? < 100);
        const dragged = list.drag.dragging();
        const to = list.offset + y;
        try d.mouse(0, y, .left, .release);
        const moved = dragged and to != from;
        const expected: ?Reorder = if (moved) .{ .from = from, .to = to } else null;
        try testing.expectEqual(expected, d.model().move);
        const shown = list.window();
        try testing.expect(shown.start <= list.cursor and list.cursor < shown.end);
    }
}

test "not reorderable: alt+arrows and drags move nothing" {
    var list: List = .{ .items = fruits[0..3] };
    try testing.expectEqual(null, list.reorder(.{ .key = try .parse("alt+down") }));
    var items = [_]u8{ 1, 2, 3, 4, 5 };
    (Reorder{ .from = 4, .to = 1 }).apply(u8, &items);
    try testing.expectEqualSlices(u8, &.{ 1, 5, 2, 3, 4 }, &items);
    (Reorder{ .from = 0, .to = 2 }).apply(u8, &items);
    try testing.expectEqualSlices(u8, &.{ 5, 2, 1, 3, 4 }, &items);
}

test "with the program's text selection on, a drag selects instead of moving the item" {
    const Ordered = struct {
        items: [3][]const u8 = .{ "a", "b", "c" },
        list: List = .{ .items = &.{}, .reorderable = true },

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            m.list.items = &m.items;
            _ = m.list.update(msg);
            if (m.list.reorder(msg)) |move| move.apply([]const u8, &m.items);
            return .none;
        }

        pub fn view(m: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            var list = m.list;
            list.items = &m.items;
            try list.view(w);
        }
    };
    var d: tui.testing.Driver(Ordered) = try .init(testing.allocator, .{}, .{ .program = .{
        .alt_screen = true,
        .mouse = true,
        .selection = .{},
    } });
    defer d.deinit();
    const rows = tui.zone.id("list");
    try d.drag(try d.zoneAt(rows, 0), try d.zoneAt(rows, 2));
    try testing.expect(d.program.selection.shown);
    try d.expectFrame("> a\n  b\n  c");
    // With selection behind ctrl, a plain drag reorders again.
    d.program.options.selection = .{ .mods = .{ .ctrl = true } };
    try d.press("esc");
    try d.drag(try d.zoneAt(rows, 0), try d.zoneAt(rows, 2));
    try testing.expect(!d.program.selection.shown);
    try d.expectFrame("  b\n  c\n> a");
}

test "the row under the pointer is drawn in styles.hover, with motion only" {
    var d: tui.testing.Driver(List) = undefined;
    try startList(&d, .{ .items = fruits[0..3], .styles = .{ .cursor = .{}, .hover = .{ .bold = true } } });
    defer d.deinit();
    const banana = try d.zoneAt(tui.zone.id("list"), 1);
    try d.mouse(banana.x, banana.y, .wheel_down, .press);
    try d.mouse(banana.x, banana.y, .wheel_up, .press);
    try testing.expectEqual(null, d.model().hover.index());
    try d.mouse(banana.x, banana.y, .none, .motion);
    try testing.expectEqual(1, d.model().hover.index());
    try testing.expect(std.mem.indexOf(u8, d.frameBytes(), "\x1b[1mbanana") != null);
}

test "a scrollbar beside the rows, at the same column however they are cut" {
    var d: tui.testing.Driver(List) = try .init(testing.allocator, .{
        .items = &.{ "one", "a long item", "中文中文", "four" },
        .height = 3,
        .scrollbar = true,
    }, .{ .program = .{ .size = .{ .width = 8, .height = 5 } } });
    defer d.deinit();
    try d.expectFrame("> one  █\n  a lo…█\n  中文…│");
    try d.press("G");
    try d.expectFrame("  a lo…│\n  中文…█\n> four █");
    d.model().height = 4; // everything fits
    try d.press("g");
    try d.expectFrame("> one\n  a lo…\n  中文…\n  four");
}
