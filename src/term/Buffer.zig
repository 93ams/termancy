//! A grid of cells: styled text laid out the way a terminal shows it, to draw into, put
//! blocks over one another, compare, and write out again. Under `Canvas` (layers) and
//! `Renderer` (writing only the cells that changed), as ultraviolet's buffers are under
//! Bubble Tea and Lip Gloss.
//!
//! ```zig
//! var buffer: term.Buffer = .init(gpa);
//! defer buffer.deinit();
//! try buffer.layout("\x1b[1mhello\x1b[0m world", .{ .width = 20 });
//! try buffer.writeRow(w, 0, .truecolor);
//! ```
//!
//! Text is read as a terminal reads it: grapheme clusters and wide characters (`width`),
//! SGR colors and attributes (`Pen`), OSC 8 hyperlinks, `\n` to start a row, and tabs to
//! the next multiple of 8. Zone marks (`zone`) take no cells and are recorded in `zones`;
//! images placed with `graphics.place` are recorded in `graphics`, with their escape
//! sequences, where their first cell is; where a line was broken to fit, by a view that
//! marks it (`wrap_mark`) or by `layout` itself, is recorded in `wraps`. Other escape
//! sequences take no cells and are dropped.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ansi = @import("ansi.zig");
const capability = @import("capability.zig");
const display = @import("width.zig");
const Parser = @import("Parser.zig");
const Pen = @import("Pen.zig");
const vt = @import("vt.zig");
const wrap_mark = @import("wrap_mark.zig");
const zone = @import("zone.zig");
const placed_images = @import("graphics.zig");

const Buffer = @This();

/// One cell: a cluster and its pen.
pub const Cell = vt.Cell;

gpa: Allocator,
width: usize = 0,
/// Rows in use.
rows: usize = 0,
cells: std.ArrayList(Cell) = .empty,
/// The URLs of hyperlinks, as cells number them (`Cell.link` minus one).
links: std.ArrayList([]u8) = .empty,
/// Where the text's zone marks put their parts, by row and column.
zones: zone.Map = .{},
/// The images placed in the text (`graphics.place`), in order.
graphics: std.ArrayList(Graphic) = .empty,
/// Their escape sequences, one after another.
graphic_bytes: std.ArrayList(u8) = .empty,
/// Where lines were broken to fit, in order.
wraps: std.ArrayList(Wrap) = .empty,

/// An end or a start of broken text, `column` being the one after or of the text there.
pub const Wrap = struct { row: usize, column: usize, mark: wrap_mark.Mark };

/// An image placed at `row`, `column`, covering `columns` by `rows` cells.
pub const Graphic = struct {
    id: u32,
    row: usize,
    column: usize,
    columns: usize,
    rows: usize,
    /// Its escape sequences, in `graphic_bytes`.
    start: usize,
    len: usize = 0,
    /// Of the escape sequences, to tell a changed image from the same one.
    hash: u64 = 0,

    /// Whether two are the same image in the same place.
    pub fn eql(a: Graphic, b: Graphic) bool {
        return a.id == b.id and a.row == b.row and a.column == b.column and
            a.columns == b.columns and a.rows == b.rows and a.hash == b.hash and a.len == b.len;
    }

    /// Whether it is drawn with the kitty graphics protocol, which deletes it by its id.
    pub fn isKitty(g: Graphic, b: *const Buffer) bool {
        return std.mem.startsWith(u8, b.graphicBytes(g), "\x1b_G");
    }

    /// Whether it covers the cell at row `r`, column `c`.
    pub fn covers(g: Graphic, r: usize, c: usize) bool {
        return r >= g.row and r < g.row + g.rows and c >= g.column and c < g.column + g.columns;
    }
};

/// The escape sequences that draw `g`.
pub fn graphicBytes(b: *const Buffer, g: Graphic) []const u8 {
    return b.graphic_bytes.items[g.start..][0..g.len];
}

/// An empty buffer.
pub fn init(gpa: Allocator) Buffer {
    return .{ .gpa = gpa };
}

/// Frees the cells.
pub fn deinit(b: *Buffer) void {
    b.clearLinks();
    b.links.deinit(b.gpa);
    b.cells.deinit(b.gpa);
    b.zones.deinit(b.gpa);
    b.graphics.deinit(b.gpa);
    b.graphic_bytes.deinit(b.gpa);
    b.wraps.deinit(b.gpa);
    b.* = undefined;
}

fn clearLinks(b: *Buffer) void {
    for (b.links.items) |url| b.gpa.free(url);
    b.links.clearRetainingCapacity();
}

/// Empties the buffer and makes it `width` columns by `rows` rows of blank cells.
pub fn reset(b: *Buffer, width: usize, rows: usize) Allocator.Error!void {
    b.clearLinks();
    b.width = width;
    b.rows = 0;
    b.cells.clearRetainingCapacity();
    b.zones.spans.clearRetainingCapacity();
    b.graphics.clearRetainingCapacity();
    b.graphic_bytes.clearRetainingCapacity();
    b.wraps.clearRetainingCapacity();
    try b.addRows(rows);
}

fn addRows(b: *Buffer, n: usize) Allocator.Error!void {
    try b.cells.appendNTimes(b.gpa, .{}, n * b.width);
    b.rows += n;
}

/// Keeps only the `count` rows from `first` (as many as there are).
pub fn window(b: *Buffer, first: usize, count: usize) void {
    const start = @min(first, b.rows);
    const kept = @min(count, b.rows - start);
    if (start > 0) {
        const cells = b.cells.items;
        const len = kept * b.width;
        std.mem.copyForwards(Cell, cells[0..len], cells[start * b.width ..][0..len]);
    }
    b.rows = kept;
    b.cells.shrinkRetainingCapacity(kept * b.width);
    var spans = b.zones.spans.items.len;
    var i: usize = 0;
    while (i < spans) {
        const span = &b.zones.spans.items[i];
        if (span.row < start or span.row - start >= kept) {
            _ = b.zones.spans.orderedRemove(i);
            spans -= 1;
        } else {
            span.row -= start;
            i += 1;
        }
    }
    var marks: usize = 0;
    for (b.wraps.items) |wrap| {
        if (wrap.row < start or wrap.row - start >= kept) continue;
        b.wraps.items[marks] = wrap;
        b.wraps.items[marks].row -= start;
        marks += 1;
    }
    b.wraps.shrinkRetainingCapacity(marks);
    // shortcut: an image partly outside the rows kept is dropped, not cut; crop it (kitty's
    // source rectangle) if scrolled images must show in part.
    var g: usize = 0;
    while (g < b.graphics.items.len) {
        const graphic = &b.graphics.items[g];
        if (graphic.row < start or graphic.row + graphic.rows > start + kept) {
            _ = b.graphics.orderedRemove(g);
        } else {
            graphic.row -= start;
            g += 1;
        }
    }
}

/// The cells of `row`.
pub fn row(b: *const Buffer, r: usize) []Cell {
    return b.cells.items[r * b.width ..][0..b.width];
}

/// The cell at `r`, `c`.
pub fn at(b: *const Buffer, r: usize, c: usize) *Cell {
    return &b.cells.items[r * b.width + c];
}

/// How `layout` places text.
pub const LayoutOptions = struct {
    /// Columns per row; text wider than this wraps onto the next row, as a terminal wraps
    /// it (a wide character that does not fit wraps whole).
    width: usize,
    /// Cut rows at `width` instead of wrapping.
    clip: bool = false,
};

/// Lays `text` out from the top left of an empty buffer, as many rows as it takes (one
/// for empty text).
pub fn layout(b: *Buffer, text: []const u8, options: LayoutOptions) Allocator.Error!void {
    assert(options.width > 0);
    try b.reset(options.width, 1);
    var writer: TextWriter = .{
        .buffer = b,
        .grow = true,
        .wrap = !options.clip,
        .left = 0,
        .right = options.width,
    };
    try writer.write(text);
}

/// Draws the block `text` (lines separated by `\n`) with its top left at `x`, `y`, over
/// what is there; what falls outside the buffer is cut. Lines are not wrapped. For
/// layers, overlays, and positioned blocks.
pub fn draw(b: *Buffer, x: usize, y: usize, text: []const u8) Allocator.Error!void {
    if (x >= b.width or y >= b.rows) return;
    var writer: TextWriter = .{
        .buffer = b,
        .grow = false,
        .wrap = false,
        .left = x,
        .right = b.width,
        .r = y,
        .c = x,
    };
    try writer.write(text);
}

/// Writes text into cells: the part of the `Buffer` both `layout` and `draw` share.
const TextWriter = struct {
    buffer: *Buffer,
    /// Add rows as text needs them (`layout`), or drop what falls below (`draw`).
    grow: bool,
    wrap: bool,
    /// The columns text goes in: a new line starts at `left`.
    left: usize,
    right: usize,
    r: usize = 0,
    c: usize = 0,
    pen: Pen = .{},
    link: u16 = 0,
    /// The zone parts open on this row, innermost last (indexes in `zones.spans`).
    open: [max_open]usize = undefined,
    open_len: usize = 0,
    /// The image whose escape sequences are being read, by index in `graphics`.
    graphic: ?usize = null,

    const max_open = 8;

    fn write(tw: *TextWriter, text: []const u8) Allocator.Error!void {
        var it: display.Iterator = .init(text);
        while (it.next()) |cluster| {
            if (cluster.escape) {
                try tw.escape(cluster.bytes);
            } else if (cluster.bytes[0] == '\n') {
                tw.closeParts();
                try tw.newline();
            } else if (cluster.bytes[0] == '\t') {
                for (0..cluster.width) |_| if (tw.c < tw.right) try tw.put(" ", 1);
            } else if (cluster.width > 0) {
                // A byte that is not UTF-8 stands alone; raw, it may be a C1 control (0x9b).
                const invalid = cluster.bytes.len == 1 and cluster.bytes[0] >= 0x80;
                const bytes = if (invalid) "\u{fffd}" else cluster.bytes;
                try tw.put(bytes, @intCast(cluster.width));
            }
        }
        tw.closeParts();
    }

    fn newline(tw: *TextWriter) Allocator.Error!void {
        tw.r += 1;
        tw.c = tw.left;
        if (tw.grow and tw.r >= tw.buffer.rows) try tw.buffer.addRows(1);
    }

    fn put(tw: *TextWriter, bytes: []const u8, cluster_width: u2) Allocator.Error!void {
        if (tw.c + cluster_width > tw.right) {
            if (!tw.wrap) return;
            if (cluster_width > tw.right - tw.left) return;
            try tw.wrapMark(.{ .end = 0 });
            try tw.newline();
            try tw.wrapMark(.start);
            try tw.carryParts();
        }
        const b = tw.buffer;
        if (tw.r >= b.rows) return;
        clearHalves(b, tw.r, tw.c);
        if (cluster_width == 2) clearHalves(b, tw.r, tw.c + 1);
        const cell = b.at(tw.r, tw.c);
        cell.* = .{ .pen = tw.pen, .link = tw.link, .wide = cluster_width == 2 };
        // A cluster too long to keep is cut where a codepoint starts, never inside one.
        var len = @min(bytes.len, Cell.max_cluster);
        while (len < bytes.len and bytes[len] & 0xc0 == 0x80) len -= 1;
        @memcpy(cell.text[0..len], bytes[0..len]);
        cell.len = @intCast(len);
        if (cluster_width == 2) b.at(tw.r, tw.c + 1).* = .{
            .tail = true,
            .pen = tw.pen,
            .link = tw.link,
        };
        tw.c += cluster_width;
    }

    fn wrapMark(tw: *TextWriter, m: wrap_mark.Mark) Allocator.Error!void {
        try tw.buffer.wraps.append(tw.buffer.gpa, .{ .row = tw.r, .column = tw.c, .mark = m });
    }

    /// Ends the open parts where the row's text ends.
    fn closeParts(tw: *TextWriter) void {
        const spans = tw.buffer.zones.spans.items;
        for (tw.open[0..tw.open_len]) |i| spans[i].end = tw.c;
        tw.open_len = 0;
    }

    /// Continues the open parts on the row a wrap starts.
    fn carryParts(tw: *TextWriter) Allocator.Error!void {
        const zones = &tw.buffer.zones;
        for (tw.open[0..tw.open_len]) |*i| {
            const span = zones.spans.items[i.*];
            zones.spans.items[i.*].end = tw.right;
            try zones.spans.append(tw.buffer.gpa, .{
                .id = span.id,
                .index = span.index,
                .row = tw.r,
                .start = tw.c,
                .end = tw.c,
            });
            i.* = zones.spans.items.len - 1;
        }
    }

    fn mark(tw: *TextWriter, m: zone.Mark) Allocator.Error!void {
        const zones = &tw.buffer.zones;
        switch (m) {
            .begin => |part| {
                if (tw.open_len == max_open) return;
                try zones.spans.append(tw.buffer.gpa, .{
                    .id = part.id,
                    .index = part.index,
                    .row = tw.r,
                    .start = tw.c,
                    .end = tw.c,
                });
                tw.open[tw.open_len] = zones.spans.items.len - 1;
                tw.open_len += 1;
            },
            .end => {
                if (tw.open_len == 0) return;
                tw.open_len -= 1;
                zones.spans.items[tw.open[tw.open_len]].end = tw.c;
            },
        }
    }

    fn graphicMark(tw: *TextWriter, m: placed_images.Mark) Allocator.Error!void {
        switch (m) {
            .begin => |placed| {
                const b = tw.buffer;
                try b.graphics.append(b.gpa, .{
                    .id = placed.id,
                    .row = tw.r,
                    .column = tw.c,
                    .columns = placed.columns,
                    .rows = placed.rows,
                    .start = b.graphic_bytes.items.len,
                });
                tw.graphic = b.graphics.items.len - 1;
            },
            .end => tw.graphic = null,
        }
    }

    fn escape(tw: *TextWriter, bytes: []const u8) Allocator.Error!void {
        if (tw.graphic) |i| if (!placed_images.isMark(bytes)) {
            const b = tw.buffer;
            try b.graphic_bytes.appendSlice(b.gpa, bytes);
            const g = &b.graphics.items[i];
            g.len += bytes.len;
            g.hash = std.hash.Wyhash.hash(g.hash, bytes);
            return;
        };
        var parser: Parser = .{};
        var sink: Sink = .{ .tw = tw };
        parser.feed(bytes, &sink);
        if (sink.failed) return error.OutOfMemory;
    }

    const Sink = struct {
        tw: *TextWriter,
        failed: bool = false,

        pub fn csi(s: *Sink, seq: Parser.Csi) void {
            if (seq.final == 'm' and seq.private == 0 and seq.intermediates.len == 0) {
                s.tw.pen.apply(seq.params);
            }
        }

        pub fn osc(s: *Sink, data: []const u8) void {
            if (placed_images.Mark.parse(data)) |m| {
                s.tw.graphicMark(m) catch {
                    s.failed = true;
                };
                return;
            }
            if (zone.Mark.parse(data)) |m| {
                s.tw.mark(m) catch {
                    s.failed = true;
                };
                return;
            }
            if (wrap_mark.Mark.parse(data)) |m| {
                s.tw.wrapMark(m) catch {
                    s.failed = true;
                };
                return;
            }
            if (!std.mem.startsWith(u8, data, "8;")) return;
            const rest = data[2..];
            const semicolon = std.mem.indexOfScalar(u8, rest, ';') orelse return;
            const url = rest[semicolon + 1 ..];
            s.tw.link = if (url.len == 0) 0 else s.tw.buffer.linkId(url) catch {
                s.failed = true;
                return;
            };
        }
    };
};

/// Overwriting a cell takes the other half of a wide character there with it.
fn clearHalves(b: *Buffer, r: usize, c: usize) void {
    const cell = b.at(r, c);
    if (cell.tail and c > 0) b.at(r, c - 1).* = .{ .pen = .{ .bg = b.at(r, c - 1).pen.bg } };
    if (cell.wide and c + 1 < b.width) b.at(r, c + 1).* = .{ .pen = .{ .bg = cell.pen.bg } };
}

/// The number for `url`, added when new.
fn linkId(b: *Buffer, url: []const u8) Allocator.Error!u16 {
    for (b.links.items, 1..) |known, i| {
        if (std.mem.eql(u8, known, url)) return @intCast(i);
    }
    if (b.links.items.len == std.math.maxInt(u16)) return 0;
    const copy = try b.gpa.dupe(u8, url);
    errdefer b.gpa.free(copy);
    try b.links.append(b.gpa, copy);
    return @intCast(b.links.items.len);
}

/// The URL of `cell`'s hyperlink, or null.
pub fn linkOf(b: *const Buffer, cell: *const Cell) ?[]const u8 {
    if (cell.link == 0) return null;
    return b.links.items[cell.link - 1];
}

/// Whether two cells, each read in its own buffer, look the same.
pub fn sameCell(
    a_buffer: *const Buffer,
    a: *const Cell,
    b_buffer: *const Buffer,
    b: *const Cell,
) bool {
    if (a.len != b.len or a.tail != b.tail or a.wide != b.wide) return false;
    if (!a.pen.eql(b.pen)) return false;
    if (!std.mem.eql(u8, a.bytes(), b.bytes())) return false;
    const a_link = a_buffer.linkOf(a) orelse "";
    const b_link = b_buffer.linkOf(b) orelse "";
    return std.mem.eql(u8, a_link, b_link);
}

/// The column after the last cell of `r` that shows anything (text, or a background),
/// trailing blanks being what erasing leaves.
pub fn rowEnd(b: *const Buffer, r: usize) usize {
    const cells = b.row(r);
    var end = cells.len;
    while (end > 0 and isErased(&cells[end - 1])) end -= 1;
    return end;
}

/// A cell that erasing in the default colors leaves: no text, no colors, no attributes.
pub fn isErased(cell: *const Cell) bool {
    return cell.len == 0 and !cell.tail and cell.pen.eql(.{}) and cell.link == 0;
}

/// Tracks what the terminal has in effect while cells are written, so each cell writes
/// only the change.
pub const Output = struct {
    w: *Writer,
    level: capability.Color,
    pen: Pen = .{},
    link: ?[]const u8 = null,

    /// Writes `cell` (nothing for the right half of a wide character).
    pub fn cell(o: *Output, buffer: *const Buffer, c: *const Cell) Writer.Error!void {
        if (c.tail) return;
        try c.pen.writeFrom(o.pen, o.w, o.level);
        o.pen = c.pen;
        const url = buffer.linkOf(c);
        const same_link = if (url) |u|
            (if (o.link) |l| std.mem.eql(u8, u, l) else false)
        else
            o.link == null;
        if (!same_link) {
            try o.w.print(ansi.osc ++ "8;;{s}" ++ ansi.st, .{url orelse ""});
            o.link = url;
        }
        if (c.len == 0) try o.w.writeByte(' ') else try o.w.writeAll(c.bytes());
    }

    /// Back to the default pen, no hyperlink.
    pub fn finish(o: *Output) Writer.Error!void {
        if (o.link != null) try o.w.writeAll(ansi.osc ++ "8;;" ++ ansi.st);
        o.link = null;
        try (Pen{}).writeFrom(o.pen, o.w, o.level);
        o.pen = .{};
    }
};

/// Writes row `r` as styled text, its trailing erased cells left out, ending in the
/// default pen.
pub fn writeRow(b: *const Buffer, w: *Writer, r: usize, level: capability.Color) Writer.Error!void {
    var out: Output = .{ .w = w, .level = level };
    for (b.row(r)[0..b.rowEnd(r)]) |*c| try out.cell(b, c);
    try out.finish();
}

/// Writes every row as styled text, rows separated by `\n`. With `full`, every row is
/// written to the whole width (blocks for `layout` to place); otherwise trailing erased
/// cells are left out.
pub fn writeText(
    b: *const Buffer,
    w: *Writer,
    level: capability.Color,
    full: bool,
) Writer.Error!void {
    for (0..b.rows) |r| {
        if (r > 0) try w.writeByte('\n');
        var out: Output = .{ .w = w, .level = level };
        const end = if (full) b.width else b.rowEnd(r);
        for (b.row(r)[0..end]) |*c| try out.cell(b, c);
        try out.finish();
    }
}

const testing = std.testing;

fn expectRows(b: *const Buffer, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, b.rows);
    for (expected, 0..) |line, r| {
        var buffer: [256]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        try b.writeRow(&w, r, .none);
        var plain: [256]u8 = undefined;
        var p: Writer = .fixed(&plain);
        try ansi.strip(&p, w.buffered());
        try testing.expectEqualStrings(line, p.buffered());
    }
}

test "layout wraps as a terminal does and expands tabs" {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.layout("hello world", .{ .width = 6 });
    try expectRows(&b, &.{ "hello ", "world" });
    try b.layout("\tx\nab\tc", .{ .width = 12 });
    try expectRows(&b, &.{ "    x", "ab    c" });
    try b.layout("a\x9b2J", .{ .width = 12 }); // not UTF-8, and a control to some terminals
    try expectRows(&b, &.{"a\u{fffd}2J"});
    try b.layout("12345中", .{ .width = 6 });
    try expectRows(&b, &.{ "12345", "中" });
    try b.layout("abcdefgh", .{ .width = 3, .clip = true });
    try expectRows(&b, &.{"abc"});
    try b.layout("", .{ .width = 3 });
    try expectRows(&b, &.{""});
}

test "layout keeps styles and links per cell" {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.layout("\x1b[1;31mab\x1b[0mc\x1b]8;;http://x\x1b\\d\x1b]8;;\x1b\\", .{ .width = 10 });
    try testing.expect(b.at(0, 1).pen.bold);
    try testing.expect(!b.at(0, 2).pen.bold);
    try testing.expectEqualStrings("http://x", b.linkOf(b.at(0, 3)).?);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.writeRow(&out.writer, 0, .truecolor);
    try testing.expectEqualStrings(
        "\x1b[1;31mab\x1b[0mc\x1b]8;;http://x\x1b\\d\x1b]8;;\x1b\\",
        out.written(),
    );
}

test "a cluster longer than a cell keeps whole codepoints" {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    // 25 bytes: a family emoji, four people joined by ZWJs.
    try b.layout("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}x", .{ .width = 10 });
    try testing.expect(std.unicode.utf8ValidateSlice(b.at(0, 0).bytes()));
    try testing.expectEqualStrings("x", b.at(0, 2).bytes());
}

test "draw puts a block over what is there, cut at the edges" {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.layout("..........\n..........\n..........", .{ .width = 10 });
    try b.draw(7, 1, "ABCD\nEF\nGH");
    try expectRows(&b, &.{ "..........", ".......ABC", ".......EF." });
    // Over half of a wide character.
    try b.layout("中中中", .{ .width = 6 });
    try b.draw(1, 0, "x");
    try expectRows(&b, &.{" x中中"});
}

test window {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.layout("1\n2\n3\n4", .{ .width = 2 });
    b.window(1, 2);
    try expectRows(&b, &.{ "2", "3" });
    b.window(1, 9);
    try expectRows(&b, &.{"3"});
}

test "zones: marked parts recorded per row, beside other text, wrapped, windowed" {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const w = &text.writer;
    // Two rows of a block beside another one, as `layout.joinHorizontal` lays them out.
    try w.writeAll("ab ");
    try zone.begin(w, 1, 0);
    try w.writeAll("\x1b[1mcd\x1b[0m");
    try zone.end(w);
    try w.writeAll("\nef ");
    try zone.begin(w, 1, 1);
    try w.writeAll("ghij");
    try zone.end(w);
    // Wraps at width 6; and one left open, which the end of the text closes.
    try w.writeAll("\n");
    try zone.begin(w, 2, 0);
    try w.writeAll("12345678");
    try b.layout(text.written(), .{ .width = 6 });
    try expectRows(&b, &.{ "ab cd", "ef ghi", "j", "123456", "78" });
    const zones = &b.zones;
    try testing.expectEqual(zone.Hit{ .index = 0, .x = 1, .y = 0 }, zones.hit(1, 4, 0).?);
    try testing.expectEqual(null, zones.hit(1, 2, 0));
    try testing.expectEqual(zone.Hit{ .index = 1, .x = 0, .y = 1 }, zones.hit(1, 0, 2).?);
    try testing.expectEqual(
        zone.Rect{ .x = 0, .y = 1, .width = 6, .height = 2 },
        zones.find(1, 1).?,
    );
    try testing.expectEqual(zone.Hit{ .index = 0, .x = 1, .y = 1 }, zones.hit(2, 1, 4).?);
    b.window(3, 2);
    try testing.expectEqual(zone.Hit{ .index = 0, .x = 1, .y = 1 }, zones.hit(2, 1, 1).?);
    try testing.expectEqual(null, zones.find(1, 0));
}

test sameCell {
    var a: Buffer = .init(testing.allocator);
    defer a.deinit();
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try a.layout("\x1b]8;;u\x1b\\x\x1b[1my", .{ .width = 4 });
    try b.layout("\x1b]8;;u\x1b\\x\x1b]8;;v\x1b\\y", .{ .width = 4 });
    try testing.expect(sameCell(&a, a.at(0, 0), &b, b.at(0, 0)));
    try testing.expect(!sameCell(&a, a.at(0, 1), &b, b.at(0, 1)));
}
