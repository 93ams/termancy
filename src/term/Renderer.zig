//! Draws frames on a terminal cell by cell: after the first, only the cells that changed
//! go out, with the shortest cursor moves and attribute changes between them, as
//! ultraviolet's renderer does under Bubble Tea. Under `tui.Program`; usable alone by
//! anything that draws whole frames.
//!
//! ```zig
//! var renderer: term.Renderer = .init(gpa, .{ .mode = .inline_frame, .level = .truecolor });
//! defer renderer.deinit();
//! try frame.layout(view_text, .{ .width = terminal_width });
//! try renderer.draw(w, &frame, .{});
//! ```
//!
//! Inline frames sit below the cursor: the frame's last row is where the cursor rests
//! between frames, and a taller frame scrolls the screen to make room. Full-screen frames
//! start at the top left. The renderer only knows what it drew: output by others (or a
//! resize) between frames needs `erase` or a whole redraw.
//!
//! Images a frame places (`graphics.place`, kept in `Buffer.graphics`) are drawn after its
//! cells, each with the cursor saved and restored around it, and only when it is new,
//! moved, or changed; one that goes is taken away, kitty's by its id, the others' by
//! writing the cells it covered again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ansi = @import("ansi.zig");
const capability = @import("capability.zig");
const Buffer = @import("Buffer.zig");
const graphics = @import("graphics.zig");

const Renderer = @This();

gpa: Allocator,
options: Options,
/// What is on screen, as last drawn.
shown: Buffer,
/// Whether `shown` is on screen.
showing: bool = false,
/// The frame row the cursor is on.
cursor_row: usize = 0,
/// The column the cursor is on, while known.
cursor_column: ?usize = null,
/// With `cursor_column` null: the cursor is just after the end of the row it is on, which
/// was just written; otherwise where it is is not known.
cursor_after_row: bool = false,

/// Where frames go.
pub const Mode = enum {
    /// Below the cursor, in the scrolling screen (the frame's rows count from where it
    /// starts).
    inline_frame,
    /// From the top left of the screen, which the frame may fill.
    full_screen,
};

/// How a renderer draws.
pub const Options = struct {
    mode: Mode = .inline_frame,
    /// Colors are lowered to this.
    level: capability.Color = .truecolor,
    /// Whether the terminal rewraps lines when it narrows (`Capability.reflows`), which
    /// `erase` counts rows by.
    reflows: bool = true,
};

/// A renderer that has drawn nothing yet. Free with `deinit`.
pub fn init(gpa: Allocator, options: Options) Renderer {
    return .{ .gpa = gpa, .options = options, .shown = .init(gpa) };
}

/// Frees the last frame.
pub fn deinit(r: *Renderer) void {
    r.shown.deinit();
    r.* = undefined;
}

/// How `draw` draws.
pub const DrawOptions = struct {
    /// Redraw every cell, whatever was there.
    whole: bool = false,
};

/// Puts `next` on screen: the cells that differ from what is shown, or all of it after
/// `forget`, a resize, or with `whole`. `next` must be as wide as the terminal; its rows
/// are those that fit. Ends with the cursor on the frame's last row and the default pen.
pub fn draw(
    r: *Renderer,
    w: *Writer,
    next: *const Buffer,
    options: DrawOptions,
) (Writer.Error || Allocator.Error)!void {
    const whole = options.whole or !r.showing or r.shown.width != next.width;
    if (whole) {
        try r.erase(w, next.width);
        var out: Buffer.Output = .{ .w = w, .level = r.options.level };
        for (0..next.rows) |row| {
            if (row > 0) {
                // The default pen first: a line feed that scrolls fills the new row with
                // the background in effect.
                try out.finish();
                try w.writeAll("\r\n");
            }
            for (next.row(row)[0..next.rowEnd(row)]) |*c| try out.cell(next, c);
        }
        try out.finish();
        r.cursor_row = next.rows -| 1;
        r.cursor_column = null;
        r.cursor_after_row = true;
        try r.placeImages(w, next, true);
    } else {
        try r.drawChanges(w, next);
        try r.placeImages(w, next, false);
    }
    try r.keep(next);
}

/// Whether `g` is in `buffer` in the same place.
fn kept(buffer: *const Buffer, g: Buffer.Graphic) bool {
    for (buffer.graphics.items) |other| if (other.eql(g)) return true;
    return false;
}

/// Whether `buffer` has kitty image `id` among its first `count` images.
fn hasImage(buffer: *const Buffer, id: u32, count: usize) bool {
    for (buffer.graphics.items[0..count]) |g| if (g.id == id) return true;
    return false;
}

/// The kitty placement id of an image at `g`'s cell, so the same image twice in a frame
/// is two placements, each taken away alone.
fn placementOf(g: Buffer.Graphic) u32 {
    return @truncate((g.row << 12 | g.column) + 1);
}

/// Takes away the kitty placements shown that `next` does not keep (all of them when null),
/// with the image too when `next` does not show it at all, and returns whether other images
/// went, whose cells must be written again.
fn takeAwayImages(r: *Renderer, w: *Writer, next: ?*const Buffer) Writer.Error!bool {
    var others = false;
    if (!r.showing) return false;
    for (r.shown.graphics.items) |g| {
        if (next) |n| if (kept(n, g)) continue;
        if (g.isKitty(&r.shown)) {
            const still = if (next) |n| hasImage(n, g.id, n.graphics.items.len) else false;
            try graphics.writeKittyDelete(w, g.id, if (still) placementOf(g) else null);
        } else {
            others = true;
        }
    }
    return others;
}

/// Whether a cell on `g`'s rows changes in `next`, or an image that went covered one: text
/// written there draws over a sixel or iTerm2 image, which must be drawn again.
fn rowsChange(r: *const Renderer, next: *const Buffer, g: Buffer.Graphic) bool {
    const old = &r.shown;
    for (g.row..g.row + g.rows) |row| {
        if (row >= old.rows or old.rowEnd(row) != next.rowEnd(row)) return true;
        for (0..next.width) |c| {
            if (!Buffer.sameCell(old, old.at(row, c), next, next.at(row, c))) return true;
            if (r.underGoneImage(next, row, c)) return true;
        }
    }
    return false;
}

/// Draws the images in `next` that are not on screen already (all of them with `all`).
fn placeImages(r: *Renderer, w: *Writer, next: *const Buffer, all: bool) Writer.Error!void {
    var placed = false;
    const on_screen = !all and r.showing;
    for (next.graphics.items, 0..) |g, i| {
        // Cut by the frame's last row: kitty would draw past it, sixel scroll the screen.
        if (g.row + g.rows > next.rows) continue;
        const kitty = g.isKitty(next);
        if (on_screen and kept(&r.shown, g) and (kitty or !r.rowsChange(next, g))) continue;
        try r.moveTo(w, g.row, g.column, false);
        try w.writeAll("\x1b7");
        if (kitty) {
            // Sent once while on screen, and placed as often as the frame has it.
            const sent = (on_screen and hasImage(&r.shown, g.id, r.shown.graphics.items.len)) or
                hasImage(next, g.id, i);
            if (!sent) try w.writeAll(next.graphicBytes(g));
            try graphics.writeKittyPlace(w, g.id, placementOf(g), g.columns, g.rows);
        } else {
            try w.writeAll(next.graphicBytes(g));
        }
        try w.writeAll("\x1b8");
        placed = true;
    }
    if (placed) {
        try r.moveTo(w, next.rows -| 1, 0, false);
        r.cursor_after_row = false;
    }
}

/// Whether the cell at `row`, `column` was under an image of the last frame that `next`
/// does not keep.
fn underGoneImage(r: *const Renderer, next: *const Buffer, row: usize, column: usize) bool {
    for (r.shown.graphics.items) |g| {
        if (g.covers(row, column) and !kept(next, g)) return true;
    }
    return false;
}

fn drawChanges(
    r: *Renderer,
    w: *Writer,
    next: *const Buffer,
) (Writer.Error || Allocator.Error)!void {
    const old = &r.shown;
    const images_went = try r.takeAwayImages(w, next);
    var out: Buffer.Output = .{ .w = w, .level = r.options.level };
    for (0..next.rows) |row| {
        if (row >= old.rows) {
            // A new row below the old frame: write it whole.
            try out.finish();
            try r.moveTo(w, row, 0, true);
            for (next.row(row)[0..next.rowEnd(row)]) |*c| try out.cell(next, c);
            r.cursor_column = null;
            r.cursor_after_row = true;
            continue;
        }
        const new_end = next.rowEnd(row);
        const old_end = old.rowEnd(row);
        var c: usize = 0;
        // The cells under an image that went are written again, blank or not.
        const end_of_row = if (images_went) next.width else new_end;
        while (c < end_of_row) {
            const same = Buffer.sameCell(old, old.at(row, c), next, next.at(row, c));
            if (same and !(images_went and r.underGoneImage(next, row, c))) {
                c += 1;
                continue;
            }
            // A run of changed cells, taking in short runs of unchanged ones between,
            // which cost less to write than to move over.
            var start = c;
            var end = c + 1;
            var gap: usize = 0;
            var probe = end;
            while (probe < end_of_row) : (probe += 1) {
                const was = old.at(row, probe);
                const unchanged = Buffer.sameCell(old, was, next, next.at(row, probe));
                if (unchanged and !(images_went and r.underGoneImage(next, row, probe))) {
                    gap += 1;
                    if (gap > max_gap) break;
                } else {
                    gap = 0;
                    end = probe + 1;
                }
            }
            if (next.at(row, start).tail and start > 0) start -= 1;
            if (end < next.width and next.at(row, end).tail) end += 1;
            try r.moveTo(w, row, start, false);
            for (next.row(row)[start..end]) |*cell| try out.cell(next, cell);
            r.cursor_column = if (end >= next.width) null else end;
            r.cursor_after_row = false;
            c = end;
        }
        if (old_end > new_end) {
            try out.finish();
            try r.moveTo(w, row, new_end, false);
            try ansi.eraseLine(w, .to_end);
        }
    }
    try out.finish();
    if (next.rows < old.rows) {
        try r.moveTo(w, next.rows, 0, false);
        try ansi.eraseScreen(w, .to_end);
    }
    try r.moveTo(w, next.rows -| 1, 0, false);
}

/// Unchanged cells written over rather than moved past, at most, in a run of changes.
const max_gap = 4;

/// Moves the terminal's cursor to frame `row`, `column` (a row of the frame on screen), to
/// show it there; the next `draw` starts from where it is.
pub fn moveCursor(r: *Renderer, w: *Writer, row: usize, column: usize) Writer.Error!void {
    try r.moveTo(w, row, column, false);
}

/// Moves the cursor to frame `row`, `column`. Inline, rows past the frame's are made by
/// line feeds (`grow`), which scroll the screen at its bottom.
fn moveTo(r: *Renderer, w: *Writer, row: usize, column: usize, grow: bool) Writer.Error!void {
    if (r.options.mode == .full_screen) {
        if (row != r.cursor_row or r.cursor_column == null or r.cursor_column.? != column) {
            try ansi.cursorTo(w, row, column);
        }
        r.cursor_row = row;
        r.cursor_column = column;
        return;
    }
    if (row == r.cursor_row and r.cursor_column != null and column >= r.cursor_column.?) {
        try ansi.cursorForward(w, column - r.cursor_column.?);
        r.cursor_column = column;
        return;
    }
    if (row < r.cursor_row) {
        try w.writeByte('\r');
        try ansi.cursorUp(w, r.cursor_row - row);
    } else if (row > r.cursor_row) {
        if (grow) {
            for (r.cursor_row..row) |_| try w.writeAll("\r\n");
        } else {
            try w.writeByte('\r');
            try ansi.cursorDown(w, row - r.cursor_row);
        }
    } else {
        try w.writeByte('\r');
    }
    try ansi.cursorForward(w, column);
    r.cursor_row = row;
    r.cursor_column = column;
}

fn keep(r: *Renderer, next: *const Buffer) Allocator.Error!void {
    try r.shown.reset(next.width, next.rows);
    @memcpy(r.shown.cells.items, next.cells.items);
    try r.shown.graphics.appendSlice(r.gpa, next.graphics.items);
    try r.shown.graphic_bytes.appendSlice(r.gpa, next.graphic_bytes.items);
    for (next.links.items) |url| {
        const copy = try r.gpa.dupe(u8, url);
        r.shown.links.append(r.gpa, copy) catch |err| {
            r.gpa.free(copy);
            return err;
        };
    }
    r.showing = true;
}

/// Removes the frame from the screen: inline, moves to its first row (counting the rows
/// its lines reflowed into at `width`, after a resize) and erases from there down;
/// full-screen, clears the screen. The cursor ends where the next frame starts.
pub fn erase(r: *Renderer, w: *Writer, width: usize) Writer.Error!void {
    // Erasing text leaves kitty's images; the others go with the text under them.
    _ = try r.takeAwayImages(w, null);
    if (r.options.mode == .full_screen) {
        try ansi.cursorTo(w, 0, 0);
        try ansi.eraseScreen(w, .to_end);
        r.showing = false;
        r.cursor_row = 0;
        r.cursor_column = 0;
        return;
    }
    if (!r.showing) return;
    // Rows above the cursor's: the frame's rows before it, each as many terminal rows as
    // its cells take at `width` (more when the terminal narrowed and reflowed them).
    // A terminal that cuts lines instead keeps one row each.
    const rewrap = r.options.reflows and width > 0;
    var above: usize = 0;
    for (0..r.cursor_row) |row| {
        const end = r.shown.rowEnd(row);
        above += if (end == 0 or !rewrap) 1 else (end + width - 1) / width;
    }
    const own = r.shown.rowEnd(r.cursor_row);
    if (rewrap and own > width) above += (own - 1) / width;
    try w.writeByte('\r');
    try ansi.cursorUp(w, above);
    try ansi.eraseScreen(w, .to_end);
    r.showing = false;
    r.cursor_row = 0;
    r.cursor_column = 0;
}

/// Forgets what is on screen: the next `draw` draws everything, from where the cursor is.
pub fn forget(r: *Renderer) void {
    r.showing = false;
    r.cursor_row = 0;
    r.cursor_column = 0;
}

/// The column the cursor is on, when it is known for sure: not after a row that fills the
/// width, where terminals differ in where they leave it.
pub fn cursorColumn(r: *const Renderer) ?usize {
    if (!r.showing) return null;
    if (r.cursor_column) |column| return column;
    if (!r.cursor_after_row) return null;
    const end = r.shown.rowEnd(r.cursor_row);
    return if (end < r.shown.width) end else null;
}

/// Rows of the frame on screen.
pub fn rows(r: *const Renderer) usize {
    return if (r.showing) r.shown.rows else 0;
}

const testing = std.testing;
const vt = @import("vt.zig");

/// Draws `frames` one after another, through a renderer and onto a virtual screen, and
/// checks after each that the screen shows exactly what drawing it whole would.
fn expectFrames(mode: Mode, frames: []const []const u8) !void {
    const size: vt.Size = .{ .width = 12, .height = 6 };
    var screen: vt.Screen = try .init(testing.allocator, size);
    defer screen.deinit();
    var renderer: Renderer = .init(testing.allocator, .{ .mode = mode });
    defer renderer.deinit();
    var buffer: Buffer = .init(testing.allocator);
    defer buffer.deinit();
    for (frames) |frame| {
        try buffer.layout(frame, .{ .width = size.width });
        // As a program does: only the rows that fit.
        buffer.window(0, size.height);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try renderer.draw(&out.writer, &buffer, .{});
        screen.write(out.written());
        var whole: vt.Screen = try .init(testing.allocator, size);
        defer whole.deinit();
        var once: std.Io.Writer.Allocating = .init(testing.allocator);
        defer once.deinit();
        var fresh: Renderer = .init(testing.allocator, .{ .mode = mode });
        defer fresh.deinit();
        try fresh.draw(&once.writer, &buffer, .{});
        whole.write(once.written());
        for (0..size.height) |row| for (0..size.width) |column| {
            const a = screen.cell(row, column);
            const b = whole.cell(row, column);
            if (!std.mem.eql(u8, a.bytes(), b.bytes()) or !a.pen.eql(b.pen)) {
                std.debug.print("frame {s}: row {d} column {d} differs\n", .{ frame, row, column });
                return error.TestUnexpectedResult;
            }
        };
        try testing.expectEqual(whole.row, screen.row);
    }
}

test "drawing changes shows what drawing everything shows" {
    for ([_]Mode{ .inline_frame, .full_screen }) |mode| {
        try expectFrames(mode, &.{ "a\nb\nc", "a\nB\nc", "a\nbb", "a\nbb\nc\nd\ne", "x" });
        try expectFrames(mode, &.{ "\x1b[1mbold\x1b[0m plain", "\x1b[1mbald\x1b[0m plain", "" });
        try expectFrames(mode, &.{ "中文 here", "中x here", "abcdefghijklmnopq", "abc" });
        try expectFrames(mode, &.{ "\x1b[44m    \x1b[0m", "\x1b[44m  \x1b[0m", "  " });
    }
}

test "only the cells that changed go out" {
    var renderer: Renderer = .init(testing.allocator, .{});
    defer renderer.deinit();
    var buffer: Buffer = .init(testing.allocator);
    defer buffer.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try buffer.layout("count: 1\nok", .{ .width = 20 });
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expectEqualStrings("count: 1\r\nok", out.written());
    out.clearRetainingCapacity();
    try buffer.layout("count: 2\nok", .{ .width = 20 });
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expectEqualStrings("\r\x1b[1A\x1b[7C2\r\x1b[1B", out.written());
    out.clearRetainingCapacity();
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expectEqualStrings("", out.written());
}

test "erase counts the rows lines rewrapped into, unless the terminal cuts them" {
    for ([_]bool{ true, false }) |reflows| {
        var renderer: Renderer = .init(testing.allocator, .{ .reflows = reflows });
        defer renderer.deinit();
        var buffer: Buffer = .init(testing.allocator);
        defer buffer.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try buffer.layout("aaaaaaaaaaaaaaaaaaaa\nbbbbbbbbbbbbbbbbbbbb", .{ .width = 30 });
        try renderer.draw(&out.writer, &buffer, .{});
        out.clearRetainingCapacity();
        // Narrowed to 10: two rows a line where it rewraps, one where it cuts.
        try renderer.erase(&out.writer, 10);
        try testing.expectEqualStrings(if (reflows) "\r\x1b[3A\x1b[J" else "\r\x1b[1A\x1b[J", out.written());
    }
}

test "random frames always draw what a whole redraw draws" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    const pieces = [_][]const u8{
        "a",        "b",       " ",
        "中",
        "\n",       "\x1b[1m", "\x1b[0m",
        "\x1b[31m", "xyz",     "\x1b[42m",
    };
    for ([_]Mode{ .inline_frame, .full_screen }) |mode| {
        var frames: [12][]const u8 = undefined;
        var storage: [12][64]u8 = undefined;
        for (&frames, &storage) |*frame, *bytes| {
            var w: std.Io.Writer = .fixed(bytes);
            var lines: usize = 0;
            for (0..random.uintLessThan(usize, 16)) |_| {
                const piece = pieces[random.uintLessThan(usize, pieces.len)];
                if (piece[0] == '\n') {
                    if (lines == 4) continue;
                    lines += 1;
                }
                w.writeAll(piece) catch break;
            }
            frame.* = w.buffered();
        }
        try expectFrames(mode, &frames);
    }
}

/// A frame with a placed image of `protocol`, 2 by 1 cells, at `row` (none when null), and
/// `text` on its first row.
fn imageFrame(
    buffer: *Buffer,
    protocol: graphics.Protocol,
    row: ?usize,
    text: []const u8,
) !void {
    const at: []const usize = if (row) |r| &.{r} else &.{};
    try imagesFrame(buffer, protocol, at, text);
}

/// A frame with the same image at each of `at` (rising rows), in the first two columns.
fn imagesFrame(
    buffer: *Buffer,
    protocol: graphics.Protocol,
    at: []const usize,
    text: []const u8,
) !void {
    var img: @import("image.zig").Image = try .init(testing.allocator, 2, 2);
    defer img.deinit(testing.allocator);
    img.fill(.{ .r = 255, .g = 0, .b = 0 });
    var frame: std.Io.Writer.Allocating = .init(testing.allocator);
    defer frame.deinit();
    try frame.writer.writeAll(text);
    var row: usize = 0;
    for (at) |r| {
        for (row..r) |_| try frame.writer.writeByte('\n');
        row = r;
        try graphics.place(testing.allocator, &frame.writer, &img, .{
            .protocol = protocol,
            .columns = 2,
            .rows = 1,
            .id = 7,
        });
    }
    if (at.len == 0) try frame.writer.writeAll("\n\n\n");
    try buffer.layout(frame.written(), .{ .width = 8 });
}

test "images: drawn once, again when moved, and taken away; kitty's by id" {
    var renderer: Renderer = .init(testing.allocator, .{ .mode = .full_screen });
    defer renderer.deinit();
    var buffer: Buffer = .init(testing.allocator);
    defer buffer.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const delete = "\x1b_Ga=d,d=I,i=7,q=2\x1b\\";

    try imageFrame(&buffer, .kitty, 1, "a");
    try testing.expectEqual(1, buffer.graphics.items.len);
    try renderer.draw(&out.writer, &buffer, .{});
    // Sent, then placed at its cell, the cursor kept around it.
    const sent = "\x1b[2;1H\x1b7\x1b_Ga=t,f=100,q=2,i=7,c=2,r=1";
    try testing.expect(std.mem.indexOf(u8, out.written(), sent) != null);
    const placed = "\x1b_Ga=p,i=7,p=4097,c=2,r=1,C=1,q=2\x1b\\\x1b8";
    try testing.expect(std.mem.endsWith(u8, out.written(), placed));

    // The same frame again: nothing.
    out.clearRetainingCapacity();
    try imageFrame(&buffer, .kitty, 1, "a");
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expectEqualStrings("", out.written());

    // Text changes elsewhere: the image stays as it is.
    out.clearRetainingCapacity();
    try imageFrame(&buffer, .kitty, 1, "b");
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_G") == null);

    // Scrolled a row: the placement taken away and made where it is now, the image not
    // sent again.
    out.clearRetainingCapacity();
    try imageFrame(&buffer, .kitty, 2, "b");
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b_Ga=d,d=i,i=7,p=4097,q=2"));
    const moved = "\x1b[3;1H\x1b7\x1b_Ga=p,i=7,p=8193";
    try testing.expect(std.mem.indexOf(u8, out.written(), moved) != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=t") == null);

    // Gone, text in its place: deleted.
    out.clearRetainingCapacity();
    try imageFrame(&buffer, .kitty, null, "b\n\nxy");
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expect(std.mem.startsWith(u8, out.written(), delete));
    try testing.expect(std.mem.indexOf(u8, out.written(), "xy") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=p") == null);

    // Erasing the frame deletes kitty's images too.
    try imageFrame(&buffer, .kitty, 1, "b");
    try renderer.draw(&out.writer, &buffer, .{});
    out.clearRetainingCapacity();
    try renderer.erase(&out.writer, 8);
    try testing.expect(std.mem.startsWith(u8, out.written(), delete));
}

test "images: the same kitty image twice is sent once, and one placement goes alone" {
    var renderer: Renderer = .init(testing.allocator, .{ .mode = .full_screen });
    defer renderer.deinit();
    var buffer: Buffer = .init(testing.allocator);
    defer buffer.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try imagesFrame(&buffer, .kitty, &.{ 1, 2 }, "a");
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "a=t"));
    try testing.expectEqual(2, std.mem.count(u8, out.written(), "a=p"));
    out.clearRetainingCapacity();
    try imagesFrame(&buffer, .kitty, &.{1}, "a");
    try renderer.draw(&out.writer, &buffer, .{});
    // Only the second placement goes; the first stays, untouched.
    try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b_Ga=d,d=i,i=7,p=8193,q=2"));
    try testing.expect(std.mem.indexOf(u8, out.written(), "d=I") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=p") == null);
}

test "images: one cut by the frame's last row is not drawn" {
    var renderer: Renderer = .init(testing.allocator, .{ .mode = .full_screen });
    defer renderer.deinit();
    var buffer: Buffer = .init(testing.allocator);
    defer buffer.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var img: @import("image.zig").Image = try .init(testing.allocator, 2, 2);
    defer img.deinit(testing.allocator);
    var frame: std.Io.Writer.Allocating = .init(testing.allocator);
    defer frame.deinit();
    try frame.writer.writeAll("a\n");
    try graphics.place(testing.allocator, &frame.writer, &img, .{
        .protocol = .kitty,
        .columns = 2,
        .rows = 3,
    });
    try buffer.layout(frame.written(), .{ .width = 8 });
    buffer.window(0, 2);
    try renderer.draw(&out.writer, &buffer, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_G") == null);
    // Nor when the frame itself ends first.
    try buffer.layout("a\n\x1b]7701;9;2;3\x1b\\\x1b_Gx\x1b\\\x1b]7701\x1b\\  ", .{ .width = 8 });
    out.clearRetainingCapacity();
    try renderer.draw(&out.writer, &buffer, .{ .whole = true });
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_G") == null);
}

test "images: a sixel is one row of the frame, whatever its height" {
    var img: @import("image.zig").Image = try .init(testing.allocator, 20, 60);
    defer img.deinit(testing.allocator);
    img.fill(.{ .r = 0, .g = 128, .b = 0 });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try graphics.place(testing.allocator, &out.writer, &img, .{
        .protocol = .sixel,
        .columns = 2,
        .rows = 3,
    });
    const end = std.mem.lastIndexOf(u8, out.written(), "\x1b]7701\x1b\\").?;
    try testing.expect(std.mem.indexOfScalar(u8, out.written()[0..end], '\n') == null);
    try testing.expectEqual(2, std.mem.count(u8, out.written()[end..], "\n"));
}

test "images: a sixel that moves has the cells it covered written again" {
    for ([_]graphics.Protocol{ .sixel, .iterm }) |protocol| {
        var renderer: Renderer = .init(testing.allocator, .{ .mode = .full_screen });
        defer renderer.deinit();
        var buffer: Buffer = .init(testing.allocator);
        defer buffer.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try imageFrame(&buffer, protocol, 1, "a");
        try renderer.draw(&out.writer, &buffer, .{});
        const opening = if (protocol == .sixel) "\x1bP" else "\x1b]1337;File=";
        const at = std.mem.indexOf(u8, out.written(), "\x1b[2;1H\x1b7").?;
        try testing.expect(std.mem.startsWith(u8, out.written()[at + 8 ..], opening));
        out.clearRetainingCapacity();
        try imageFrame(&buffer, protocol, 2, "a");
        try renderer.draw(&out.writer, &buffer, .{});
        // Row 2 cleared of what the image left, then the image on row 3.
        const blanks = std.mem.indexOf(u8, out.written(), "\x1b[2;1H").?;
        const placed = std.mem.indexOf(u8, out.written(), "\x1b[3;1H\x1b7").?;
        try testing.expect(blanks < placed);
        try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_G") == null);
        // Gone, with blanks where it was that look the same as its: written all the same.
        out.clearRetainingCapacity();
        try imageFrame(&buffer, protocol, null, "a\n\n  x");
        try renderer.draw(&out.writer, &buffer, .{});
        try testing.expect(std.mem.indexOf(u8, out.written(), "  x") != null);
    }
}

test "images: windowing drops one that does not fit, and the mosaic is plain cells" {
    var buffer: Buffer = .init(testing.allocator);
    defer buffer.deinit();
    try imageFrame(&buffer, .kitty, 2, "a");
    buffer.window(1, 2);
    try testing.expectEqual(1, buffer.graphics.items[0].row);
    try imageFrame(&buffer, .kitty, 2, "a");
    buffer.window(0, 2);
    try testing.expectEqual(0, buffer.graphics.items.len);
    try imageFrame(&buffer, .mosaic, 1, "a");
    try testing.expectEqual(0, buffer.graphics.items.len);
    try testing.expectEqualStrings("\u{2580}", buffer.at(1, 0).bytes());
}
