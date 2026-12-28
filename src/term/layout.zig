//! Arranging rendered blocks of text: joining them side by side or stacked, and placing
//! one in a larger box. A block is a string whose lines are separated by `\n`; widths are
//! display widths, so styled (escaped) and wide text lines up. Output is rectangular: every
//! line is padded with spaces to the full width.

const std = @import("std");
const Writer = std.Io.Writer;
const width = @import("width.zig");

/// Where a smaller block sits along an axis.
pub const Position = enum {
    /// Left, or top.
    start,
    center,
    /// Right, or bottom.
    end,

    /// The space before a block of `extent` in `room`; the rest goes after.
    pub fn offset(position: Position, extent: usize, room: usize) usize {
        const free = room -| extent;
        return switch (position) {
            .start => 0,
            .center => free / 2,
            .end => free,
        };
    }
};

/// The width and height of a block.
pub const Size = struct {
    width: usize,
    height: usize,
};

/// The size of `block`. Every block has at least one line, so "" is 0 wide and 1 high.
pub fn size(block: []const u8) Size {
    return .{ .width = width.of(block), .height = std.mem.count(u8, block, "\n") + 1 };
}

/// The narrower of two widths, null being no limit: a width asked for, bounded by the
/// terminal's once it is known.
/// Experimental: see docs/stability.md.
pub fn narrower(a: ?usize, b: ?usize) ?usize {
    return @min(a orelse return b, b orelse return a);
}

/// Columns for a label or prompt `want` wide in a row of `total` whose rest needs room: all
/// it wants, but leaving the rest four columns, or half of a row too narrow for that.
/// Experimental: see docs/stability.md.
pub fn beside(want: usize, total: usize) usize {
    return @min(want, @max(total -| 4, total / 2));
}

/// Lays items out in rows like words: beside one another while they fit in `columns`.
///
/// ```zig
/// var flow: tui.layout.Flow = .{ .columns = terminal_width };
/// for (items) |item| {
///     try flow.next(w, tui.width.of(item), "  ");
///     try style.paintCut(w, item, terminal_width);
/// }
/// ```
/// Experimental: see docs/stability.md.
pub const Flow = struct {
    /// Null: all on one row.
    columns: ?usize,
    /// Columns used of the current row; null before the first item.
    used: ?usize = null,

    /// Call before writing an item `item` columns wide: writes `separator`, or a newline
    /// where the item does not fit after it.
    pub fn next(flow: *Flow, w: *Writer, item: usize, separator: []const u8) Writer.Error!void {
        const used = flow.used orelse {
            flow.used = item;
            return;
        };
        const end = used + width.of(separator) + item;
        if (flow.columns != null and end > flow.columns.?) {
            flow.used = item;
            return w.writeByte('\n');
        }
        flow.used = end;
        try w.writeAll(separator);
    }
};

test Flow {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var flow: Flow = .{ .columns = 7 };
    for ([_][]const u8{ "one", "two", "three", "four" }) |word| {
        try flow.next(&w, word.len, " ");
        try w.writeAll(word);
    }
    try testing.expectEqualStrings("one two\nthree\nfour", w.buffered());
}

test "narrower and beside" {
    try testing.expectEqual(null, narrower(null, null));
    try testing.expectEqual(3, narrower(null, 3));
    try testing.expectEqual(3, narrower(3, null));
    try testing.expectEqual(3, narrower(5, 3));
    try testing.expectEqual(2, beside(2, 80));
    try testing.expectEqual(6, beside(20, 10));
    try testing.expectEqual(2, beside(20, 5));
    try testing.expectEqual(0, beside(20, 1));
}

/// How much of a row or column one part of a `split` takes.
pub const Constraint = union(enum) {
    /// Exactly this many cells, as far as there are.
    length: usize,
    /// This percentage of the whole.
    percent: u8,
    /// A share of what the fixed parts leave, by weight: `.fill = 1` twice halves it.
    fill: u16,
    /// At least this many cells, and a share of what is left like `.fill = 1`.
    min: usize,
    /// At most this many cells, and a share of what is left like `.fill = 1`.
    max: usize,
};

/// Divides `total` cells among `constraints`, into `out` (as long as `constraints`):
/// lengths and percentages first, then the rest shared by weight among fills, mins, and
/// maxes, `gap` cells between parts. When the fixed parts do not fit, the later ones
/// shrink. The sizes always add up to `total` minus the gaps, unless no part can grow.
///
/// ```zig
/// var columns: [3]usize = undefined;
/// layout.split(80, &.{ .{ .length = 20 }, .{ .fill = 1 }, .{ .percent = 25 } }, 1, &columns);
/// // 20, 38, 20
/// ```
pub fn split(total: usize, constraints: []const Constraint, gap: usize, out: []usize) void {
    std.debug.assert(out.len == constraints.len);
    if (constraints.len == 0) return;
    const room = total -| gap * (constraints.len - 1);
    var left = room;
    // Fixed parts, in order, as far as they fit.
    for (constraints, out) |constraint, *size_out| {
        const want: usize = switch (constraint) {
            .length => |n| n,
            .percent => |p| room * @min(p, 100) / 100,
            .min => |n| n,
            .fill, .max => 0,
        };
        size_out.* = @min(want, left);
        left -= size_out.*;
    }
    // What is left, shared by weight; a part at its `max` stops and passes the rest on.
    while (left > 0) {
        var weights: usize = 0;
        for (constraints, out) |constraint, size_out| weights += weightOf(constraint, size_out);
        if (weights == 0) break;
        const share = left;
        var given: usize = 0;
        for (constraints, out) |constraint, *size_out| {
            const weight = weightOf(constraint, size_out.*);
            if (weight == 0) continue;
            var add = share * weight / weights;
            if (constraint == .max) add = @min(add, constraint.max - size_out.*);
            size_out.* += add;
            given += add;
        }
        left -= given;
        if (given == 0) {
            // Rounding left a few cells: one each to the first parts that can grow.
            for (constraints, out) |constraint, *size_out| {
                if (left == 0) break;
                if (weightOf(constraint, size_out.*) == 0) continue;
                size_out.* += 1;
                left -= 1;
            }
            break;
        }
    }
}

fn weightOf(constraint: Constraint, current: usize) usize {
    return switch (constraint) {
        .fill => |w| w,
        .min => 1,
        .max => |n| @intFromBool(current < n),
        .length, .percent => 0,
    };
}

/// Writes `blocks` side by side, each `position` along the vertical axis within the tallest.
pub fn joinHorizontal(
    w: *Writer,
    position: Position,
    blocks: []const []const u8,
) Writer.Error!void {
    var height: usize = 0;
    for (blocks) |block| height = @max(height, size(block).height);
    for (0..height) |row| {
        if (row > 0) try w.writeByte('\n');
        for (blocks) |block| {
            const block_size = size(block);
            const top = position.offset(block_size.height, height);
            const line = if (row >= top) lineAt(block, row - top) else null;
            try writePadded(w, line orelse "", block_size.width, .start);
        }
    }
}

/// Writes `blocks` one above the other, each line `position`ed within the widest.
pub fn joinVertical(w: *Writer, position: Position, blocks: []const []const u8) Writer.Error!void {
    var total: usize = 0;
    for (blocks) |block| total = @max(total, width.of(block));
    for (blocks, 0..) |block, i| {
        if (i > 0) try w.writeByte('\n');
        try writeLines(w, block, total, position);
    }
}

/// Writes `block` inside a box of `box_width` by `box_height`, positioned on each axis. A
/// block larger than the box is not cut; the box grows to fit it.
pub fn place(
    w: *Writer,
    box_width: usize,
    box_height: usize,
    horizontal: Position,
    vertical: Position,
    block: []const u8,
) Writer.Error!void {
    const block_size = size(block);
    const full_width = @max(box_width, block_size.width);
    const full_height = @max(box_height, block_size.height);
    const top = vertical.offset(block_size.height, full_height);
    for (0..full_height) |row| {
        if (row > 0) try w.writeByte('\n');
        const line = if (row >= top) lineAt(block, row - top) else null;
        if (line) |text| {
            try writePadded(w, text, full_width, horizontal);
        } else {
            try w.splatByteAll(' ', full_width);
        }
    }
}

/// Writes each line of `block` padded to `total` columns.
fn writeLines(w: *Writer, block: []const u8, total: usize, position: Position) Writer.Error!void {
    var lines = std.mem.splitScalar(u8, block, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try w.writeByte('\n');
        first = false;
        try writePadded(w, line, total, position);
    }
}

/// Writes `line` with spaces around it to fill `total` columns.
pub fn writePadded(
    w: *Writer,
    line: []const u8,
    total: usize,
    position: Position,
) Writer.Error!void {
    const line_width = width.of(line);
    const before = position.offset(line_width, total);
    try w.splatByteAll(' ', before);
    try w.writeAll(line);
    try w.splatByteAll(' ', total -| (before + line_width));
}

/// Line `index` of `block`, or null past the end.
fn lineAt(block: []const u8, index: usize) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, block, '\n');
    var i: usize = 0;
    while (lines.next()) |line| : (i += 1) {
        if (i == index) return line;
    }
    return null;
}

/// A rectangle of cells, from the top left of an area.
pub const Rect = struct {
    x: usize = 0,
    y: usize = 0,
    width: usize = 0,
    height: usize = 0,
};

/// A flex container (CSS flexbox, in whole cells): `flex` places its items in a row or a
/// column, grown and shrunk to fill it.
pub const Flex = struct {
    direction: Direction = .row,
    /// Cells between items, and between lines when they wrap.
    gap: usize = 0,
    padding: Padding = .{},
    /// Where the items sit along the direction when they leave room.
    justify: Justify = .start,
    /// Where each item sits across the direction, unless it says (`FlexItem.alignment`).
    alignment: Alignment = .stretch,
    /// Start a new line (a row below, or a column beside) when the next item does not fit.
    wrap: bool = false,

    pub const Direction = enum { row, column };
    pub const Padding = struct {
        top: usize = 0,
        right: usize = 0,
        bottom: usize = 0,
        left: usize = 0,
    };
    pub const Justify = enum { start, center, end, space_between, space_around, space_evenly };
    pub const Alignment = enum { start, center, end, stretch };
};

/// One item of a `Flex`: its size along the direction, and across it.
pub const FlexItem = struct {
    /// The size before growing or shrinking.
    basis: usize = 0,
    /// The share of room left over it takes, by weight; 0 takes none.
    grow: u16 = 0,
    /// The share of a shortfall it gives up, by weight times its basis; 0 gives none.
    shrink: u16 = 1,
    /// Bounds on the size along the direction; `min` wins when they conflict.
    min: usize = 0,
    max: ?usize = null,
    /// The size across; null fills the line (or, wrapping, its share of the room).
    cross: ?usize = null,
    alignment: ?Flex.Alignment = null,

    fn clamp(item: FlexItem, extent: usize) usize {
        return @max(@min(extent, item.max orelse extent), item.min);
    }
};

/// Places `items` in an area of `area`, into `out` (as long as `items`), as `Flex` says.
/// Sizes are whole cells, shared by weight; what rounding leaves goes one cell each to the
/// earliest items that can take it, so the same input always gives the same layout. Items
/// that cannot shrink enough are cut at the area's edge. Rects are from the area's top
/// left.
///
/// ```zig
/// var rects: [3]layout.Rect = undefined;
/// layout.flex(.{ .gap = 1 }, .{ .width = 80, .height = 24 }, &.{
///     .{ .basis = 20 }, .{ .grow = 1 }, .{ .basis = 10, .max = 10 },
/// }, &rects);
/// // widths 20, 48, 10
/// ```
pub fn flex(f: Flex, area: Size, items: []const FlexItem, out: []Rect) void {
    std.debug.assert(out.len == items.len);
    const row = f.direction == .row;
    const left = @min(f.padding.left, area.width);
    const top = @min(f.padding.top, area.height);
    const inner_width = area.width -| (f.padding.left + f.padding.right);
    const inner_height = area.height -| (f.padding.top + f.padding.bottom);
    const main_room = if (row) inner_width else inner_height;
    const cross_room = if (row) inner_height else inner_width;

    // Lines: all the items, or as many as fit on each when wrapping.
    var line_count: usize = 0;
    var auto_lines: usize = 0;
    var fixed_cross: usize = 0;
    var start: usize = 0;
    while (start < items.len) {
        const end = lineEnd(f, items, start, main_room);
        const line_cross = explicitCross(items[start..end]);
        if (line_cross) |c| fixed_cross += c else auto_lines += 1;
        line_count += 1;
        start = end;
    }
    const gaps_across = f.gap * (line_count -| 1);
    const shared_cross = cross_room -| (fixed_cross + gaps_across);

    var cross_at: usize = 0;
    var auto_index: usize = 0;
    start = 0;
    while (start < items.len) {
        const end = lineEnd(f, items, start, main_room);
        const line = items[start..end];
        const sizes = out[start..end];
        const line_cross = if (!f.wrap)
            cross_room
        else if (explicitCross(line)) |c|
            c
        else line_cross: {
            auto_index += 1;
            break :line_cross part(shared_cross, auto_lines, auto_index - 1);
        };
        fitLine(f.gap, line, sizes, main_room);
        // Along: the items' sizes, then the room they leave, as `justify` says.
        var used = f.gap * (line.len - 1);
        for (sizes) |r| used += r.width;
        const free = main_room -| used;
        var main_at: usize = switch (f.justify) {
            .start, .space_between => 0,
            .center => free / 2,
            .end => free,
            .space_around => part(free, 2 * line.len, 0),
            .space_evenly => part(free, line.len + 1, 0),
        };
        for (line, sizes, 0..) |item, *r, j| {
            const extent = @min(r.width, main_room -| main_at);
            const wanted = @min(item.cross orelse line_cross, line_cross);
            const alignment = item.alignment orelse f.alignment;
            const across = if (alignment == .stretch and item.cross == null) line_cross else wanted;
            const offset: usize = switch (alignment) {
                .start, .stretch => 0,
                .center => (line_cross - across) / 2,
                .end => line_cross - across,
            };
            const along_at = @min(main_at, main_room);
            const across_at = @min(cross_at + offset, cross_room);
            const across_size = @min(across, cross_room - across_at);
            const x = if (row) along_at else across_at;
            const y = if (row) across_at else along_at;
            r.* = .{
                .x = left + x,
                .y = top + y,
                .width = if (row) extent else across_size,
                .height = if (row) across_size else extent,
            };
            main_at += extent + f.gap;
            main_at += switch (f.justify) {
                .start, .center, .end => 0,
                .space_between => part(free, line.len - 1, j),
                .space_around => part(free, 2 * line.len, 2 * j + 1) +
                    part(free, 2 * line.len, 2 * j + 2),
                .space_evenly => part(free, line.len + 1, j + 1),
            };
        }
        cross_at += line_cross + f.gap;
        start = end;
    }
}

/// Cell `index` of `count` shares of `total`: equal, the remainder to the first.
fn part(total: usize, count: usize, index: usize) usize {
    if (count == 0) return 0;
    return total / count + @intFromBool(index < total % count);
}

/// One past the last item of the line that starts at `start`.
fn lineEnd(f: Flex, items: []const FlexItem, start: usize, room: usize) usize {
    if (!f.wrap) return items.len;
    var used = items[start].clamp(items[start].basis);
    var end = start + 1;
    while (end < items.len) : (end += 1) {
        const next = items[end].clamp(items[end].basis);
        if (used + f.gap + next > room) break;
        used += f.gap + next;
    }
    return end;
}

/// The largest `cross` the line's items ask for, if any does.
fn explicitCross(line: []const FlexItem) ?usize {
    var most: ?usize = null;
    for (line) |item| if (item.cross) |c| {
        most = @max(most orelse 0, c);
    };
    return most;
}

/// Sizes the items of one line along the direction, into `sizes[i].width`: their bases,
/// grown into room left over or shrunk to a shortfall, by weight, within their bounds.
fn fitLine(gap: usize, line: []const FlexItem, sizes: []Rect, room: usize) void {
    var used = gap * (line.len - 1);
    for (line, sizes) |item, *r| {
        r.* = .{ .width = item.clamp(item.basis) };
        used += r.width;
    }
    if (used < room) {
        var left = room - used;
        while (left > 0) {
            var weights: usize = 0;
            for (line, sizes) |item, r| weights += growWeight(item, r.width);
            if (weights == 0) break;
            var given: usize = 0;
            for (line, sizes) |item, *r| {
                const weight = growWeight(item, r.width);
                if (weight == 0) continue;
                var add = left * weight / weights;
                if (item.max) |most| add = @min(add, most - r.width);
                r.width += add;
                given += add;
            }
            left -= given;
            if (given > 0) continue;
            for (line, sizes) |item, *r| {
                if (left == 0) break;
                if (growWeight(item, r.width) == 0) continue;
                r.width += 1;
                left -= 1;
            }
        }
    } else if (used > room) {
        var over = used - room;
        while (over > 0) {
            var weights: usize = 0;
            for (line, sizes) |item, r| weights += shrinkWeight(item, r.width);
            if (weights == 0) break;
            var taken: usize = 0;
            for (line, sizes) |item, *r| {
                const weight = shrinkWeight(item, r.width);
                if (weight == 0) continue;
                const take = @min(over * weight / weights, r.width - item.min);
                r.width -= take;
                taken += take;
            }
            over -= taken;
            if (taken > 0) continue;
            for (line, sizes) |item, *r| {
                if (over == 0) break;
                if (shrinkWeight(item, r.width) == 0) continue;
                r.width -= 1;
                over -= 1;
            }
        }
    }
}

fn growWeight(item: FlexItem, extent: usize) usize {
    if (item.max) |most| if (extent >= most) return 0;
    return item.grow;
}

fn shrinkWeight(item: FlexItem, extent: usize) usize {
    if (extent <= item.min) return 0;
    return @as(usize, item.shrink) * @max(item.basis, 1);
}

/// Writes `blocks` into an area of `area`, block `i` at `rects[i]` (as `flex` places
/// them): each line cut to its rect's width, padded, and as many lines as its height;
/// every row as wide as the area. Zone marks (`zone`) and styles in the blocks are kept.
/// Rects that overlap one written before them on a row are skipped there.
pub fn compose(
    w: *Writer,
    area: Size,
    rects: []const Rect,
    blocks: []const []const u8,
) Writer.Error!void {
    std.debug.assert(rects.len == blocks.len);
    for (0..area.height) |y| {
        if (y > 0) try w.writeByte('\n');
        var column: usize = 0;
        while (true) {
            // The next rect on this row, left to right.
            var next: ?usize = null;
            for (rects, 0..) |r, i| {
                if (y < r.y or y >= r.y + r.height or r.width == 0 or r.x < column) continue;
                if (r.x >= area.width) continue;
                if (next == null or r.x < rects[next.?].x) next = i;
            }
            const i = next orelse break;
            const r = rects[i];
            const room = @min(r.width, area.width - r.x);
            try w.splatByteAll(' ', r.x - column);
            const line = lineAt(blocks[i], y - r.y) orelse "";
            // A wide character the edge splits becomes a space, so the cut fills `room`.
            try width.cut(w, line, 0, room);
            try w.splatByteAll(' ', room -| width.of(line));
            column = r.x + room;
        }
        try w.splatByteAll(' ', area.width -| column);
    }
}

/// Writes `base` with `block` over it, the block's top left at column `x` of line `y`: a
/// menu, a tooltip, a toast. The base's escapes, zone marks among them, are kept, so what
/// is beside the block keeps its colors and stays clickable; lines are added below the
/// base when the block reaches past it.
pub fn overlay(
    w: *Writer,
    base: []const u8,
    block: []const u8,
    x: usize,
    y: usize,
) Writer.Error!void {
    const block_size = size(block);
    var lines = std.mem.splitScalar(u8, base, '\n');
    var block_lines = std.mem.splitScalar(u8, block, '\n');
    const rows = @max(std.mem.count(u8, base, "\n") + 1, y + block_size.height);
    const reset = "\x1b[0m";
    for (0..rows) |row| {
        if (row > 0) try w.writeByte('\n');
        const line = lines.next() orelse "";
        if (row < y or row >= y + block_size.height) {
            try w.writeAll(line);
            continue;
        }
        // The base's columns left of the block, the block's row, then the rest.
        try width.cut(w, line, 0, x);
        try w.splatByteAll(' ', x -| width.of(line));
        try w.writeAll(reset);
        try writePadded(w, block_lines.next() orelse "", block_size.width, .start);
        try w.writeAll(reset);
        try width.cut(w, line, x + block_size.width, std.math.maxInt(usize));
    }
}

/// `overlay` with `block` in the middle of a screen of `room`: a question over what it is
/// about, say. A block larger than the room starts at its top left.
/// Experimental: see docs/stability.md.
pub fn overlayCenter(
    w: *Writer,
    base: []const u8,
    block: []const u8,
    room: Size,
) Writer.Error!void {
    const block_size = size(block);
    const x = Position.center.offset(block_size.width, room.width);
    const y = Position.center.offset(block_size.height, room.height);
    try overlay(w, base, block, x, y);
}

/// A vertical scrollbar beside `shown` rows of `total`, drawn a row at a time:
///
/// ```zig
/// const bar: tui.layout.Scrollbar = .{ .total = lines.len, .shown = height, .offset = top };
/// for (0..height) |row| {
///     ...
///     try style.paint(w, bar.glyph(row));
/// }
/// ```
///
/// Every glyph is one column, and the thumb differs from the track by more than its color.
/// Experimental: see docs/stability.md.
pub const Scrollbar = struct {
    total: usize,
    /// The rows on screen, which is how high the bar is.
    shown: usize,
    /// The first row on screen.
    offset: usize,

    pub const track = "│";
    pub const thumb = "█";

    /// Whether there is anything to scroll to.
    pub fn needed(bar: Scrollbar) bool {
        return bar.shown > 0 and bar.total > bar.shown;
    }

    /// What to draw beside screen row `row`: `track`, `thumb`, or a space when everything
    /// fits. The thumb is at the bottom only when the last row is on screen.
    pub fn glyph(bar: Scrollbar, row: usize) []const u8 {
        if (!bar.needed()) return " ";
        const shown: u128 = bar.shown;
        const length = @max(shown * shown / bar.total, 1);
        const hidden = bar.total - bar.shown;
        const start = (shown - length) * @min(bar.offset, hidden) / hidden;
        return if (row >= start and row < start + length) thumb else track;
    }
};

const testing = std.testing;

fn expectJoin(
    expected: []const u8,
    comptime join: anytype,
    position: Position,
    blocks: []const []const u8,
) !void {
    var buffer: [512]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try join(&w, position, blocks);
    try testing.expectEqualStrings(expected, w.buffered());
}

test size {
    try testing.expectEqual(Size{ .width = 0, .height = 1 }, size(""));
    try testing.expectEqual(Size{ .width = 3, .height = 2 }, size("abc\nd"));
    try testing.expectEqual(Size{ .width = 4, .height = 1 }, size("\x1b[1m中文\x1b[0m"));
    try testing.expectEqual(Size{ .width = 1, .height = 2 }, size("a\n"));
}

test "Position.offset" {
    try testing.expectEqual(0, Position.start.offset(3, 10));
    try testing.expectEqual(3, Position.center.offset(3, 10));
    try testing.expectEqual(7, Position.end.offset(3, 10));
    try testing.expectEqual(0, Position.end.offset(12, 10));
}

test joinHorizontal {
    try expectJoin("ab12\ncd34", joinHorizontal, .start, &.{ "ab\ncd", "12\n34" });
    try expectJoin("ab1\ncd \nef ", joinHorizontal, .start, &.{ "ab\ncd\nef", "1" });
    try expectJoin("ab \ncd1\nef ", joinHorizontal, .center, &.{ "ab\ncd\nef", "1" });
    try expectJoin("ab \ncd \nef1", joinHorizontal, .end, &.{ "ab\ncd\nef", "1" });
    // Ragged blocks are squared off, and escapes take no room.
    try expectJoin("a  |x\nbbb|y", joinHorizontal, .start, &.{ "a\nbbb", "|x\n|y" });
    try expectJoin("\x1b[1mA\x1b[0m  中\nbb 文", joinHorizontal, .start, &.{
        "\x1b[1mA\x1b[0m\nbb",
        " 中\n 文",
    });
    try expectJoin("", joinHorizontal, .start, &.{});
    try expectJoin("ab", joinHorizontal, .start, &.{"ab"});
}

test joinVertical {
    try expectJoin("abc\nd  ", joinVertical, .start, &.{ "abc", "d" });
    try expectJoin("abc\n d \nxyz", joinVertical, .center, &.{ "abc", "d", "xyz" });
    try expectJoin("abcd\n  ef", joinVertical, .end, &.{ "abcd", "ef" });
    try expectJoin("中文\n    ", joinVertical, .start, &.{ "中文", "" });
    try expectJoin("", joinVertical, .start, &.{});
}

fn expectPlace(
    expected: []const u8,
    box: [2]usize,
    horizontal: Position,
    vertical: Position,
    block: []const u8,
) !void {
    var buffer: [512]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try place(&w, box[0], box[1], horizontal, vertical, block);
    try testing.expectEqualStrings(expected, w.buffered());
}

test place {
    try expectPlace("     \n  x  \n     ", .{ 5, 3 }, .center, .center, "x");
    try expectPlace("x    \n     ", .{ 5, 2 }, .start, .start, "x");
    try expectPlace("     \n    x", .{ 5, 2 }, .end, .end, "x");
    try expectPlace(" ab \n cd ", .{ 4, 2 }, .center, .center, "ab\ncd");
    // Too big for the box: the box grows.
    try expectPlace("abcdef\nxy    ", .{ 3, 1 }, .start, .start, "abcdef\nxy");
}

test split {
    var three: [3]usize = undefined;
    split(80, &.{ .{ .length = 20 }, .{ .fill = 1 }, .{ .percent = 25 } }, 1, &three);
    try std.testing.expectEqualSlices(usize, &.{ 20, 39, 19 }, &three);
    var weighted: [2]usize = undefined;
    split(9, &.{ .{ .fill = 1 }, .{ .fill = 2 } }, 0, &weighted);
    try std.testing.expectEqualSlices(usize, &.{ 3, 6 }, &weighted);
    // Too little room: later fixed parts shrink.
    split(10, &.{ .{ .length = 8 }, .{ .length = 8 } }, 0, &weighted);
    try std.testing.expectEqualSlices(usize, &.{ 8, 2 }, &weighted);
    // A max stops growing and passes the rest on.
    split(30, &.{ .{ .max = 5 }, .{ .fill = 1 } }, 0, &weighted);
    try std.testing.expectEqualSlices(usize, &.{ 5, 25 }, &weighted);
    split(30, &.{ .{ .min = 20 }, .{ .fill = 1 } }, 0, &weighted);
    try std.testing.expectEqualSlices(usize, &.{ 25, 5 }, &weighted);
    // Rounding: the sizes still add up.
    split(10, &.{ .{ .fill = 1 }, .{ .fill = 1 }, .{ .fill = 1 } }, 0, &three);
    try std.testing.expectEqual(10, three[0] + three[1] + three[2]);
}

test "split adds up for any constraints that can grow" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    for (0..2000) |_| {
        var constraints: [5]Constraint = undefined;
        var out: [5]usize = undefined;
        const n = random.intRangeAtMost(usize, 1, 5);
        var grows = false;
        for (constraints[0..n]) |*c| c.* = switch (random.uintLessThan(u8, 5)) {
            0 => .{ .length = random.uintLessThan(usize, 50) },
            1 => .{ .percent = random.uintAtMost(u8, 100) },
            2 => blk: {
                grows = true;
                break :blk .{ .fill = random.intRangeAtMost(u16, 1, 4) };
            },
            3 => blk: {
                grows = true;
                break :blk .{ .min = random.uintLessThan(usize, 40) };
            },
            else => .{ .max = random.uintLessThan(usize, 40) },
        };
        const total = random.uintLessThan(usize, 200);
        const gap = random.uintLessThan(usize, 3);
        split(total, constraints[0..n], gap, out[0..n]);
        var sum: usize = 0;
        for (out[0..n]) |size_n| sum += size_n;
        const room = total -| gap * (n - 1);
        try std.testing.expect(sum <= room);
        if (grows) try std.testing.expectEqual(room, sum);
    }
}

fn expectFlex(f: Flex, area: Size, items: []const FlexItem, expected: []const Rect) !void {
    var out: [16]Rect = undefined;
    flex(f, area, items, out[0..items.len]);
    try testing.expectEqualSlices(Rect, expected, out[0..items.len]);
}

fn widthsOf(f: Flex, room: usize, items: []const FlexItem) [8]usize {
    var out: [8]Rect = undefined;
    flex(f, .{ .width = room, .height = 1 }, items, out[0..items.len]);
    var widths: [8]usize = @splat(0);
    for (out[0..items.len], 0..) |r, i| widths[i] = r.width;
    return widths;
}

test "flex: grow by weight, remainders to the earliest, max passes the rest on" {
    try testing.expectEqualSlices(usize, &.{ 20, 48, 10 }, widthsOf(.{ .gap = 1 }, 80, &.{
        .{ .basis = 20 }, .{ .grow = 1 }, .{ .basis = 10, .max = 10, .grow = 1 },
    })[0..3]);
    // 10 cells by weights 1, 1, 1: 4, 3, 3.
    try testing.expectEqualSlices(usize, &.{ 4, 3, 3 }, widthsOf(.{}, 10, &.{
        .{ .grow = 1 }, .{ .grow = 1 }, .{ .grow = 1 },
    })[0..3]);
    // Weights 1 and 2.
    try testing.expectEqualSlices(usize, &.{ 4, 6 }, widthsOf(.{}, 10, &.{
        .{ .grow = 1 }, .{ .grow = 2 },
    })[0..2]);
    // A max stops the first; the second takes the rest.
    try testing.expectEqualSlices(usize, &.{ 2, 8 }, widthsOf(.{}, 10, &.{
        .{ .grow = 1, .max = 2 }, .{ .grow = 1 },
    })[0..2]);
    // Nothing grows: the room is left over.
    try testing.expectEqualSlices(usize, &.{ 3, 2 }, widthsOf(.{}, 10, &.{
        .{ .basis = 3 }, .{ .basis = 2 },
    })[0..2]);
}

test "flex: shrink by weight times basis, to mins; a min beats a max; past that, cut" {
    // 30 + 10 in 20: shrunk by 15 and 5.
    try testing.expectEqualSlices(usize, &.{ 15, 5 }, widthsOf(.{}, 20, &.{
        .{ .basis = 30 }, .{ .basis = 10 },
    })[0..2]);
    // The first holds at its min; the other gives the rest.
    try testing.expectEqualSlices(usize, &.{ 25, 0 }, widthsOf(.{}, 25, &.{
        .{ .basis = 30, .min = 25 }, .{ .basis = 10 },
    })[0..2]);
    // Shrink 0 holds.
    try testing.expectEqualSlices(usize, &.{ 6, 4 }, widthsOf(.{}, 10, &.{
        .{ .basis = 6, .shrink = 0 }, .{ .basis = 10 },
    })[0..2]);
    // min 8 over max 5: 8.
    try testing.expectEqualSlices(usize, &.{ 8, 2 }, widthsOf(.{}, 10, &.{
        .{ .min = 8, .max = 5 }, .{ .grow = 1 },
    })[0..2]);
    // Mins wider than the room: cut at the edge.
    try expectFlex(.{}, .{ .width = 10, .height = 2 }, &.{
        .{ .min = 6 }, .{ .min = 6 },
    }, &.{ .{ .width = 6, .height = 2 }, .{ .x = 6, .width = 4, .height = 2 } });
}

test "flex: justify, padding, gap, and alignment across" {
    const items: []const FlexItem = &.{ .{ .basis = 2, .cross = 1 }, .{ .basis = 2, .cross = 3 } };
    const area: Size = .{ .width = 10, .height = 3 };
    try expectFlex(.{ .justify = .end, .alignment = .end }, area, items, &.{
        .{ .x = 6, .y = 2, .width = 2, .height = 1 }, .{ .x = 8, .width = 2, .height = 3 },
    });
    try expectFlex(.{ .justify = .center, .alignment = .center }, area, items, &.{
        .{ .x = 3, .y = 1, .width = 2, .height = 1 }, .{ .x = 5, .width = 2, .height = 3 },
    });
    try expectFlex(.{ .justify = .space_between }, area, items, &.{
        .{ .width = 2, .height = 1 }, .{ .x = 8, .width = 2, .height = 3 },
    });
    // 6 free cells in 3 slots, around in 4 half-slots (2, 1+1... ), and between.
    try expectFlex(.{ .justify = .space_evenly }, area, items, &.{
        .{ .x = 2, .width = 2, .height = 1 }, .{ .x = 6, .width = 2, .height = 3 },
    });
    try expectFlex(.{ .justify = .space_around }, area, items, &.{
        .{ .x = 2, .width = 2, .height = 1 }, .{ .x = 7, .width = 2, .height = 3 },
    });
    // Stretched without a cross size, inside padding, a column with a gap.
    try expectFlex(.{
        .direction = .column,
        .gap = 1,
        .padding = .{ .top = 1, .left = 2, .right = 1, .bottom = 1 },
    }, .{ .width = 10, .height = 8 }, &.{
        .{ .grow = 1 },
        .{ .basis = 2, .alignment = .end, .cross = 3 },
    }, &.{
        .{ .x = 2, .y = 1, .width = 7, .height = 3 }, .{ .x = 6, .y = 5, .width = 3, .height = 2 },
    });
}

test "flex: wrapping into lines, which share the room across" {
    try expectFlex(.{ .wrap = true, .gap = 1 }, .{ .width = 7, .height = 5 }, &.{
        .{ .basis = 3 }, .{ .basis = 3 }, .{ .basis = 4, .grow = 1 }, .{ .basis = 2, .cross = 1 },
    }, &.{
        .{ .width = 3, .height = 3 },
        .{ .x = 4, .width = 3, .height = 3 },
        .{ .y = 4, .width = 4, .height = 1 },
        .{ .x = 5, .y = 4, .width = 2, .height = 1 },
    });
    // An item wider than the room gets a line of its own, cut.
    try expectFlex(.{ .wrap = true }, .{ .width = 4, .height = 2 }, &.{
        .{ .basis = 6, .shrink = 0 }, .{ .basis = 1 },
    }, &.{ .{ .width = 4, .height = 1 }, .{ .y = 1, .width = 1, .height = 1 } });
}

test "flex: zero sizes and no items" {
    try expectFlex(.{}, .{ .width = 0, .height = 0 }, &.{ .{ .grow = 1 }, .{ .basis = 3 } }, &.{
        .{}, .{},
    });
    try expectFlex(.{ .padding = .{ .left = 5, .top = 5 } }, .{ .width = 3, .height = 3 }, &.{
        .{ .grow = 1 },
    }, &.{.{ .x = 3, .y = 3 }});
    try expectFlex(.{}, .{ .width = 5, .height = 1 }, &.{}, &.{});
}

test compose {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var rects: [3]Rect = undefined;
    flex(.{ .gap = 1 }, .{ .width = 12, .height = 2 }, &.{
        .{ .basis = 3 }, .{ .grow = 1 }, .{ .basis = 2, .cross = 1, .alignment = .end },
    }, &rects);
    try compose(&w, .{ .width = 12, .height = 2 }, &rects, &.{ "abcdef\nx", "中文字\n2", "zz" });
    try testing.expectEqualStrings("abc 中文    \nx   2     zz", w.buffered());
}

test "compose keeps zone marks, so clicks find the blocks" {
    const zone = @import("zone.zig");
    const Buffer = @import("Buffer.zig");
    var marked: Writer.Allocating = .init(testing.allocator);
    defer marked.deinit();
    try zone.block(&marked.writer, 7, 0, "left");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var rects: [2]Rect = undefined;
    flex(.{}, .{ .width = 10, .height = 1 }, &.{ .{ .basis = 4 }, .{ .grow = 1 } }, &rects);
    std.mem.swap(Rect, &rects[0], &rects[1]);
    const blocks: []const []const u8 = &.{ "right", marked.written() };
    try compose(&out.writer, .{ .width = 10, .height = 1 }, &rects, blocks);
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.layout(out.written(), .{ .width = 10 });
    const found = b.zones.find(7, 0).?;
    try testing.expectEqual(zone.Rect{ .x = 0, .y = 0, .width = 4, .height = 1 }, found);
}

test overlay {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try overlay(&w, "abcdef\nghijkl", "XY\nZ", 2, 1);
    const expected = "abcdef\ngh\x1b[0mXY\x1b[0mkl\n  \x1b[0mZ \x1b[0m";
    try testing.expectEqualStrings(expected, w.buffered());
}

test overlayCenter {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    // By the room, not by how wide the base's lines happen to be.
    try overlayCenter(&w, "ab", "XY", .{ .width = 6, .height = 3 });
    try testing.expectEqualStrings("ab\n  \x1b[0mXY\x1b[0m", w.buffered());
    w = .fixed(&buffer);
    try overlayCenter(&w, "ab", "wide", .{ .width = 2, .height = 1 });
    try testing.expectEqualStrings("\x1b[0mwide\x1b[0m", w.buffered());
}

test Scrollbar {
    const Case = struct { usize, usize, usize, []const u8 };
    for ([_]Case{
        .{ 8, 4, 0, "██││" },
        .{ 8, 4, 2, "│██│" },
        .{ 8, 4, 3, "│██│" }, // not at the bottom yet
        .{ 8, 4, 4, "││██" },
        .{ 8, 4, 99, "││██" }, // past the end
        .{ 1_000_000, 3, 0, "█││" },
        .{ 1_000_000, 3, 999_996, "│█│" },
        .{ std.math.maxInt(usize), 3, std.math.maxInt(usize), "││█" },
        .{ 3, 3, 0, "   " },
        .{ 0, 2, 0, "  " },
    }) |case| {
        const total, const shown, const offset, const expected = case;
        const bar: Scrollbar = .{ .total = total, .shown = shown, .offset = offset };
        var buffer: [64]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        for (0..shown) |row| try w.writeAll(bar.glyph(row));
        try testing.expectEqualStrings(expected, w.buffered());
    }
    try testing.expectEqual(1, width.of(Scrollbar.track));
    try testing.expectEqual(1, width.of(Scrollbar.thumb));
}
