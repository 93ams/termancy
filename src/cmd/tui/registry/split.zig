//! Panes side by side or stacked, each in a titled border, one of them focused: an editor
//! beside a file tree, a log under a table. The model draws each pane's content (any
//! component's view) and hands the texts to `view`, which lays them out.
//!
//! ```zig
//! var split: Split = .{ .panes = &.{
//!     .{ .title = "Targets", .size = .{ .length = 30 } },
//!     .{ .title = "Log" },
//! } };
//! _ = split.update(msg); // tab / shift+tab move the focus; a resize sets the size
//! const inner = split.inner(1); // the room inside pane 1, to size its content
//! try split.view(w, &.{ targets_text, log_text });
//! ```
//!
//! Sizes come from `tui.layout.split` along the direction (`.fill = 1` each by default),
//! and the whole terminal less `reserved` rows (left for a tab row or a help line) across.
//! Content longer or wider than its pane is cut, so a pane never pushes the others out of
//! place; scroll it with a `viewport`. Keys: tab and shift+tab move the focus, wrapping;
//! a click in a pane focuses it (each pane is a part of the zone `zone`); the split never
//! quits. Nest splits by drawing one into another's pane at `inner`'s size.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

const Split = @This();

panes: []const Pane,
direction: Direction = .horizontal,
/// The index of the focused pane.
focused: usize = 0,
/// The whole area; set from a resize (less `reserved` rows), or by the caller.
size: tui.layout.Size = .{ .width = 80, .height = 24 },
/// Rows of the terminal the rest of the view takes.
reserved: usize = 0,
/// The zone the panes are marked in, for mouse clicks (`tui.zone`).
zone: u32 = tui.zone.id("split"),
styles: Styles = .{},

pub const Direction = enum {
    /// Side by side.
    horizontal,
    /// One above the other.
    vertical,
};

pub const Pane = struct {
    title: []const u8 = "",
    size: tui.layout.Constraint = .{ .fill = 1 },
};

pub const Styles = struct {
    focused: tui.Style = .{ .fg = .{ .indexed = 212 } },
    blurred: tui.Style = .{ .fg = .{ .indexed = 240 } },
    title: tui.Style = .{ .bold = true },

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .focused = theme.accent,
            .blurred = theme.muted,
            .title = tui.Theme.bolded(theme.text),
        };
    }
};

/// The most panes one split lays out.
pub const max_panes = 16;

/// Moves the focus on tab and shift+tab or a click, and fits the terminal on a resize.
/// Never quits.
/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(split: *Split, theme: tui.Theme) void {
    split.styles = .fromTheme(theme);
}

pub fn update(split: *Split, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| _ = split.handleKey(key),
        .mouse => |mouse| _ = split.handleMouse(mouse),
        .resize => |size| split.size = .{ .width = size.width, .height = @as(usize, size.height) -| split.reserved },
        else => {},
    }
    return .none;
}

/// Moves the focus on tab (next) and shift+tab (previous), wrapping; whether `key` was one.
pub fn handleKey(split: *Split, key: tui.input.Key) bool {
    const n = split.panes.len;
    if (n == 0) return false;
    if (key.matches("tab")) {
        split.focused = (split.focused + 1) % n;
    } else if (key.matches("shift+tab")) {
        split.focused = (split.focused + n - 1) % n;
    } else return false;
    return true;
}

/// Focuses the pane a left click is in; whether it was in one.
pub fn handleMouse(split: *Split, mouse: tui.input.Mouse) bool {
    if (mouse.button != .left or mouse.action != .press) return false;
    const hit = mouse.inZone(split.zone) orelse return false;
    if (hit.index >= split.panes.len) return false;
    split.focused = hit.index;
    return true;
}

/// The outer size of each pane, border included.
pub fn sizes(split: *const Split, buffer: *[max_panes]tui.layout.Size) []tui.layout.Size {
    const n = @min(split.panes.len, max_panes);
    var constraints: [max_panes]tui.layout.Constraint = undefined;
    for (split.panes[0..n], constraints[0..n]) |pane, *c| c.* = pane.size;
    var extents: [max_panes]usize = undefined;
    const along = if (split.direction == .horizontal) split.size.width else split.size.height;
    tui.layout.split(along, constraints[0..n], 0, extents[0..n]);
    for (buffer[0..n], extents[0..n]) |*out, extent| out.* = switch (split.direction) {
        .horizontal => .{ .width = extent, .height = split.size.height },
        .vertical => .{ .width = split.size.width, .height = extent },
    };
    return buffer[0..n];
}

/// The room inside pane `index`'s border: the size its content is cut to.
pub fn inner(split: *const Split, index: usize) tui.layout.Size {
    var buffer: [max_panes]tui.layout.Size = undefined;
    const outer = split.sizes(&buffer)[index];
    return .{ .width = outer.width -| 2, .height = outer.height -| 2 };
}

/// Draws the panes, `contents[i]` (lines separated by `\n`, styled or not) inside pane i.
/// Missing contents are empty.
pub fn view(split: *const Split, w: *Writer, contents: []const []const u8) Writer.Error!void {
    var buffer: [max_panes]tui.layout.Size = undefined;
    const boxes = split.sizes(&buffer);
    switch (split.direction) {
        .horizontal => {
            const height = split.size.height;
            for (0..height) |row| {
                if (row > 0) try w.writeByte('\n');
                for (boxes, 0..) |box, i| {
                    try split.writeMarkedRow(w, i, box, contentOf(contents, i), row);
                }
            }
        },
        .vertical => for (boxes, 0..) |box, i| {
            for (0..box.height) |row| {
                if (i > 0 or row > 0) try w.writeByte('\n');
                try split.writeMarkedRow(w, i, box, contentOf(contents, i), row);
            }
        },
    }
}

fn contentOf(contents: []const []const u8, i: usize) []const u8 {
    return if (i < contents.len) contents[i] else "";
}

/// `writeRow`, as part `i` of the zone.
fn writeMarkedRow(
    split: *const Split,
    w: *Writer,
    i: usize,
    box: tui.layout.Size,
    content: []const u8,
    row: usize,
) Writer.Error!void {
    try tui.zone.begin(w, split.zone, @intCast(i));
    try split.writeRow(w, i, box, content, row);
    try tui.zone.end(w);
}

/// Row `row` of pane `i`'s box: its top border with the title, a line of content between
/// side borders, or its bottom border.
fn writeRow(split: *const Split, w: *Writer, i: usize, box: tui.layout.Size, content: []const u8, row: usize) Writer.Error!void {
    if (box.width < 2 or box.height < 2) return w.splatByteAll(' ', box.width);
    const edge = if (i == split.focused) split.styles.focused else split.styles.blurred;
    const room = box.width - 2;
    if (row == 0) {
        try edge.paint(w, "╭");
        var used: usize = 0;
        const title = split.panes[i].title;
        if (title.len > 0 and room >= 3) {
            try edge.paint(w, "─");
            try split.styles.title.writeSgr(w);
            try tui.width.truncate(w, title, room - 2, "…");
            if (split.styles.title.hasSgr()) try w.writeAll(tui.ansi.reset);
            // A cut title fills its room exactly, the "…" included.
            used = 1 + @min(tui.width.of(title), room - 2);
        }
        try writeRepeated(w, edge, "─", room -| used);
        return edge.paint(w, "╮");
    }
    if (row == box.height - 1) {
        try edge.paint(w, "╰");
        try writeRepeated(w, edge, "─", room);
        return edge.paint(w, "╯");
    }
    try edge.paint(w, "│");
    const line = lineAt(content, row - 1) orelse "";
    try tui.width.truncate(w, line, room, "…");
    try w.splatByteAll(' ', room -| @min(room, tui.width.of(line)));
    try edge.paint(w, "│");
}

fn writeRepeated(w: *Writer, style: tui.Style, glyph: []const u8, count: usize) Writer.Error!void {
    try style.writeSgr(w);
    for (0..count) |_| try w.writeAll(glyph);
    if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
}

fn lineAt(block: []const u8, index: usize) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, block, '\n');
    var i: usize = 0;
    while (lines.next()) |line| : (i += 1) if (i == index) return line;
    return null;
}

const testing = std.testing;
const plain: Styles = .{ .focused = .{}, .blurred = .{}, .title = .{} };

fn expectView(split: Split, contents: []const []const u8, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try split.view(&out.writer, contents);
    var unmarked: std.Io.Writer.Allocating = .init(testing.allocator);
    defer unmarked.deinit();
    try tui.ansi.downsample(&unmarked.writer, out.written(), .truecolor);
    try testing.expectEqualStrings(expected, unmarked.written());
}

test "side by side: titled borders, content cut to fit, sizes from constraints" {
    try expectView(.{
        .panes = &.{ .{ .title = "Targets", .size = .{ .length = 12 } }, .{ .title = "Log" } },
        .size = .{ .width = 26, .height = 4 },
        .styles = plain,
    }, &.{ "//app:bin\n//lib:core-utils", "ok" },
        \\╭─Targets──╮╭─Log────────╮
        \\│//app:bin ││ok          │
        \\│//lib:cor…││            │
        \\╰──────────╯╰────────────╯
    );
}

test "stacked, and tab moves the focus round" {
    var split: Split = .{
        .panes = &.{ .{ .title = "A" }, .{ .title = "B" } },
        .direction = .vertical,
        .size = .{ .width = 8, .height = 6 },
        .styles = plain,
    };
    try expectView(split, &.{ "one", "two" },
        \\╭─A────╮
        \\│one   │
        \\╰──────╯
        \\╭─B────╮
        \\│two   │
        \\╰──────╯
    );
    try testing.expectEqual(tui.layout.Size{ .width = 6, .height = 1 }, split.inner(1));
    _ = split.update(.{ .key = .{ .code = .tab } });
    try testing.expectEqual(1, split.focused);
    _ = split.update(.{ .key = .{ .code = .tab } });
    try testing.expectEqual(0, split.focused);
}

test "the mouse: a click in a pane focuses it, and reaches zones inside it" {
    const Panes = struct {
        const rows = tui.zone.id("rows");
        split: Split,
        clicked: ?u32 = null,

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            _ = m.split.update(msg);
            if (msg == .mouse) {
                if (msg.mouse.inZone(rows)) |hit| m.clicked = hit.index;
            }
            return .none;
        }

        pub fn view(m: *const @This(), w: *Writer) Writer.Error!void {
            var items: Writer.Allocating = .init(testing.allocator);
            defer items.deinit();
            for ([_][]const u8{ "one", "two", "three" }, 0..) |item, i| {
                if (i > 0) try items.writer.writeByte('\n');
                try tui.zone.block(&items.writer, rows, @intCast(i), item);
            }
            try w.writeAll("tabs here\n");
            try m.split.view(w, &.{ "notes", items.written() });
        }
    };
    var d: tui.testing.Driver(Panes) = try .init(testing.allocator, .{
        .split = .{
            .panes = &.{ .{ .title = "Notes", .size = .{ .length = 10 } }, .{ .title = "Items" } },
            .reserved = 1,
            .styles = plain,
        },
    }, .{ .program = .{ .size = .{ .width = 30, .height = 6 } } });
    defer d.deinit();
    try d.expectFrame(
        \\tabs here
        \\╭─Notes──╮╭─Items────────────╮
        \\│notes   ││one               │
        \\│        ││two               │
        \\│        ││three             │
        \\╰────────╯╰──────────────────╯
    );
    // Row 3 of the screen is the second item, inside the second pane.
    try d.send(.{ .mouse = .{ .x = 12, .y = 3, .button = .left, .action = .press } });
    try testing.expectEqual(1, d.model().split.focused);
    try testing.expectEqual(1, d.model().clicked.?);
    // Past the item's text the pane takes the click, the item does not.
    d.model().clicked = null;
    try d.click(tui.zone.id("split"), 0);
    try testing.expectEqual(0, d.model().split.focused);
    try d.send(.{ .mouse = .{ .x = 20, .y = 3, .button = .left, .action = .press } });
    try testing.expectEqual(1, d.model().split.focused);
    try testing.expectEqual(null, d.model().clicked);
}
