//! Selecting text on the screen of a full-screen program that has the mouse
//! (`Program.Options.selection`). A program that takes the mouse takes the terminal's own
//! selection with it; most terminals give it back while shift is held (kitty, WezTerm,
//! iTerm2, Windows Terminal, GNOME Terminal, xterm), and this layer is for the rest, or
//! for selecting without a modifier.
//!
//! A left drag selects the cells from the press to the pointer, in reading order, or the
//! rectangle between them with alt held; a double click selects a word and a triple click a
//! line (dragging on extends by the same unit). The selection is drawn in reverse video
//! over the frame and copied, as `Cmd.clipboard` copies, on release (`copy_on_release`) or on
//! `copy_key`. Escape, a click, a resize, or a change to the text in it clears it.
//!
//! A line that was broken to fit the screen is copied as one line (`term.wrap_mark`).
//!
//! The press of a drag, and clicks, still reach the model; the motion and release of a
//! drag, the copy key, and Escape while something is selected do not.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const term = @import("term");
const input = term.input;
const Buffer = term.Buffer;

const Selection = @This();

/// Where the press was, and where the pointer is: column `x`, row `y` of the frame.
anchor: Point = .{},
head: Point = .{},
/// A press waits to become a drag.
pressed: bool = false,
/// Something is selected (and drawn).
shown: bool = false,
/// The button is down and the selection follows the pointer.
dragging: bool = false,
rectangle: bool = false,
unit: Unit = .cell,
/// The selected text as last drawn, to clear the selection when it changes.
text: std.ArrayList(u8) = .empty,
/// The region changed since the last frame: take `text` from it, rather than compare.
fresh: bool = false,
last_press: ?Press = null,

pub const Point = struct { x: usize = 0, y: usize = 0 };
const Unit = enum { cell, word, line };
const Columns = struct { start: usize, end: usize };
const Press = struct { at: Point, time: Io.Timestamp, count: u8 };

/// How the program selects text.
pub const Options = struct {
    /// The modifiers a press needs to start a selection; with none, every left drag
    /// selects (and a component's own drags, such as a reorderable list's, give way). Alt
    /// is left out of the comparison: it makes the selection a rectangle.
    mods: input.Mods = .{},
    /// Copy the selection when the button is released.
    copy_on_release: bool = true,
    /// Copies the selection; Escape clears it.
    copy_key: input.Key = .{ .code = .{ .char = 'y' } },
    /// Presses this close together, on the same cell, count as a double or triple click.
    multi_click: Io.Duration = .fromMilliseconds(400),
};

/// What `handle` did with an event.
pub const Outcome = enum {
    /// Not the selection's: deliver it to the model.
    pass,
    /// Deliver it, and draw again (the selection was cleared).
    pass_changed,
    /// Taken: draw again.
    taken,
    /// Taken: copy the selection and draw again.
    copy,
};

pub fn deinit(s: *Selection, gpa: Allocator) void {
    s.text.deinit(gpa);
    s.* = undefined;
}

/// Ends the selection.
pub fn clear(s: *Selection) void {
    s.shown = false;
    s.dragging = false;
    s.pressed = false;
}

/// Follows a mouse or key event, `now` being the time of it.
pub fn handle(s: *Selection, event: anytype, options: Options, now: Io.Timestamp) Outcome {
    switch (event) {
        .key => |key| {
            if (!s.shown) return .pass;
            if (key.eql(options.copy_key)) return .copy;
            if (key.matches("esc")) {
                s.clear();
                return .taken;
            }
            return .pass;
        },
        .mouse => |mouse| return s.handleMouse(mouse, options, now),
        .resize => {
            const was = s.shown;
            s.clear();
            return if (was) .pass_changed else .pass;
        },
        else => return .pass,
    }
}

fn handleMouse(s: *Selection, mouse: input.Mouse, options: Options, now: Io.Timestamp) Outcome {
    const at: Point = .{ .x = mouse.x, .y = mouse.y };
    var mods = mouse.mods;
    mods.alt = false;
    var wanted = options.mods;
    wanted.alt = false;
    switch (mouse.action) {
        .press => {
            const was = s.shown;
            s.clear();
            if (mouse.button != .left or mods != wanted) {
                s.last_press = null;
                return if (was) .pass_changed else .pass;
            }
            const count: u8 = if (s.last_press) |last|
                if (std.meta.eql(last.at, at) and
                    now.nanoseconds - last.time.nanoseconds <= options.multi_click.nanoseconds)
                    last.count % 3 + 1
                else
                    1
            else
                1;
            s.last_press = .{ .at = at, .time = now, .count = count };
            s.anchor = at;
            s.head = at;
            s.rectangle = mouse.mods.alt;
            s.unit = switch (count) {
                1 => .cell,
                2 => .word,
                else => .line,
            };
            s.pressed = true;
            if (count == 1) return if (was) .pass_changed else .pass;
            s.shown = true;
            s.dragging = true;
            s.fresh = true;
            return .pass_changed;
        },
        .motion => {
            if (!s.pressed or mouse.button != .left) return .pass;
            if (!s.dragging and std.meta.eql(at, s.anchor)) return .taken;
            s.head = at;
            s.shown = true;
            s.dragging = true;
            s.fresh = true;
            return .taken;
        },
        .release => {
            if (!s.pressed) return .pass;
            s.pressed = false;
            if (!s.dragging) return .pass;
            s.dragging = false;
            return if (options.copy_on_release) .copy else .taken;
        },
    }
}

/// The selected cells of row `r`, from column `start` to `end` inclusive, in `b`; null
/// when the row has none.
fn span(s: *const Selection, b: *const Buffer, r: usize) ?Columns {
    if (b.width == 0) return null;
    const last = b.width - 1;
    var first = s.anchor;
    var second = s.head;
    if (s.rectangle) {
        const top = @min(first.y, second.y);
        const bottom = @max(first.y, second.y);
        if (r < top or r > bottom) return null;
        return widen(b, r, @min(first.x, second.x, last), @min(@max(first.x, second.x), last));
    }
    if (second.y < first.y or (second.y == first.y and second.x < first.x)) {
        std.mem.swap(Point, &first, &second);
    }
    if (r < first.y or r > second.y) return null;
    var start = if (r == first.y) @min(first.x, last) else 0;
    var end = if (r == second.y) @min(second.x, last) else last;
    switch (s.unit) {
        .cell => {},
        .word => {
            if (r == first.y) start = wordStart(b, r, start);
            if (r == second.y) end = wordEnd(b, r, end);
        },
        .line => {
            start = 0;
            end = last;
        },
    }
    return widen(b, r, start, end);
}

/// `start` to `end`, taking whole wide characters.
fn widen(b: *const Buffer, r: usize, start: usize, end: usize) Columns {
    var first = start;
    var last = end;
    if (first > 0 and b.at(r, first).tail) first -= 1;
    if (last + 1 < b.width and b.at(r, last).wide) last += 1;
    return .{ .start = first, .end = last };
}

fn inWord(b: *const Buffer, r: usize, c: usize) bool {
    const cell = b.at(r, c);
    return cell.tail or !cell.isBlank();
}

fn wordStart(b: *const Buffer, r: usize, c: usize) usize {
    if (!inWord(b, r, c)) return c;
    var start = c;
    while (start > 0 and inWord(b, r, start - 1)) start -= 1;
    return start;
}

fn wordEnd(b: *const Buffer, r: usize, c: usize) usize {
    if (!inWord(b, r, c)) return c;
    var end = c;
    while (end + 1 < b.width and inWord(b, r, end + 1)) end += 1;
    return end;
}

/// Whether row `r`, of which `here` is selected, goes on from the row above, of which `above`
/// is: the columns where its text starts and where that above ended, and the spaces the
/// break took the place of. Only when all the text on both rows is that line's, past its
/// margins and a lead repeated on each row (a quote's bar): what stands beside it stays on
/// rows of its own.
fn continued(b: *const Buffer, r: usize, above: Columns, here: Columns) ?struct {
    start: usize,
    end: usize,
    spaces: usize,
} {
    const start = for (b.wraps.items) |wrap| {
        if (wrap.row != r or wrap.mark != .start) continue;
        if (wrap.column < here.start or wrap.column > here.end) continue;
        const lead = for (here.start..wrap.column) |c| {
            const cell = b.at(r, c);
            if (cell.isBlank()) continue;
            const text = cell.bytes();
            const repeated = std.mem.eql(u8, text, b.at(r - 1, c).bytes());
            if (!repeated or text.len == 0 or std.ascii.isAlphanumeric(text[0])) break false;
        } else true;
        if (lead) break wrap.column;
    } else return null;
    for (b.wraps.items) |wrap| {
        if (wrap.row != r - 1 or wrap.mark != .end) continue;
        if (wrap.column <= above.start or wrap.column > above.end + 1) continue;
        for (wrap.column..above.end + 1) |c| {
            if (!b.at(r - 1, c).isBlank()) break;
        } else return .{ .start = start, .end = wrap.column, .spaces = wrap.mark.end };
    }
    return null;
}

/// Writes the selected text of `b`: each row's cells, trailing spaces trimmed, rows apart
/// by `\n`, but a line that was broken to fit (`Buffer.wraps`) in one piece, the spaces the
/// break dropped put back.
pub fn write(s: *const Selection, b: *const Buffer, w: *Io.Writer) Io.Writer.Error!void {
    var above: ?Columns = null;
    var spaces: usize = 0;
    for (0..b.rows) |r| {
        const cells = s.span(b, r) orelse continue;
        var start = cells.start;
        if (above) |last| {
            if (continued(b, r, last, cells)) |line| {
                start = line.start;
                spaces = spaces - (last.end + 1 - line.end) + line.spaces;
            } else {
                try w.writeByte('\n');
                spaces = 0;
            }
        }
        above = cells;
        for (start..cells.end + 1) |c| {
            const cell = b.at(r, c);
            if (cell.tail) continue;
            if (cell.isBlank()) {
                spaces += 1;
                continue;
            }
            try w.splatByteAll(' ', spaces);
            spaces = 0;
            try w.writeAll(cell.bytes());
        }
    }
}

/// Draws the selection over the frame in `b`, in reverse video, after the frame was laid
/// out; first clears it when the text in it is not what it was. Whether it is shown.
pub fn paint(s: *Selection, gpa: Allocator, b: *Buffer) Allocator.Error!bool {
    if (!s.shown) return false;
    var now: Io.Writer.Allocating = .init(gpa);
    defer now.deinit();
    s.write(b, &now.writer) catch return error.OutOfMemory;
    if (s.fresh) {
        s.fresh = false;
        s.text.clearRetainingCapacity();
        try s.text.appendSlice(gpa, now.written());
    } else if (!std.mem.eql(u8, s.text.items, now.written())) {
        s.clear();
        return false;
    }
    for (0..b.rows) |r| {
        const cells = s.span(b, r) orelse continue;
        for (cells.start..cells.end + 1) |c| b.at(r, c).pen.reverse = !b.at(r, c).pen.reverse;
    }
    return true;
}

const testing = std.testing;

fn selected(s: *const Selection, b: *const Buffer) ![]u8 {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try s.write(b, &out.writer);
    return out.toOwnedSlice();
}

fn expectSelected(s: *const Selection, b: *const Buffer, expected: []const u8) !void {
    const text = try selected(s, b);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "text: reading order, rectangles, words, lines, wide characters, trailing spaces" {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.layout("hello world\nsecond   line  \n漢字 wide", .{ .width = 16 });
    var s: Selection = .{
        .shown = true,
        .anchor = .{ .x = 6, .y = 0 },
        .head = .{ .x = 5, .y = 1 },
    };
    try expectSelected(&s, &b, "world\nsecond");
    // Backwards is the same.
    std.mem.swap(Point, &s.anchor, &s.head);
    try expectSelected(&s, &b, "world\nsecond");
    s.rectangle = true;
    try expectSelected(&s, &b, " w\nd");
    s.rectangle = false;
    s.anchor = .{ .x = 2, .y = 1 };
    s.head = .{ .x = 2, .y = 1 };
    s.unit = .word;
    try expectSelected(&s, &b, "second");
    s.unit = .line;
    try expectSelected(&s, &b, "second   line");
    // Half of a wide character takes the whole of it.
    s.unit = .cell;
    s.anchor = .{ .x = 1, .y = 2 };
    s.head = .{ .x = 2, .y = 2 };
    try expectSelected(&s, &b, "漢字");
}

/// `text` laid out and wholly selected, `rectangle` its columns when given.
fn expectCopied(expected: []const u8, text: []const u8, width: usize, rectangle: ?Columns) !void {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.layout(text, .{ .width = width });
    const s: Selection = .{
        .shown = true,
        .anchor = .{ .x = if (rectangle) |r| r.start else 0 },
        .head = .{ .x = if (rectangle) |r| r.end else width - 1, .y = b.rows - 1 },
        .rectangle = rectangle != null,
    };
    try expectSelected(&s, &b, expected);
}

test "a line wrapped to fit is copied as one line" {
    // By the terminal: the spaces at the break are the line's own.
    try expectCopied("abcdefghij\nk", "abcdefghij\nk", 4, null);
    try expectCopied("abc  def", "abc  def", 4, null);
    try expectCopied("abc漢字", "abc漢字", 4, null); // a column left over at the break
    // By a view, between words: the spaces dropped are put back.
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const source = "- one two  three four five\n- six\n\n> quoted text wraps too\n\n" ++
        "last *words of* it";
    try term.markdown.render(gpa, &out.writer, source, .{
        .width = 16,
        .style = .ascii,
        .mark_wraps = true,
    });
    const page = std.mem.trim(u8, out.written(), "\n");
    try expectCopied(
        "  * one two  three four five\n  * six\n\n  | quoted text wraps too\n\n  last words of it",
        page,
        16,
        null,
    );
    // Beside other text, a rectangle of the column alone joins its lines, as the whole rows
    // do not: the other column's text is between them.
    var beside: Io.Writer.Allocating = .init(gpa);
    defer beside.deinit();
    var rows: term.width.Wrapper = .init("a long line", 6);
    while (rows.next()) |row| {
        if (row.continues) try beside.writer.writeByte('\n');
        try beside.writer.writeAll("menu ");
        try row.writeMarked(&beside.writer);
    }
    try expectCopied("a long line", beside.written(), 12, .{ .start = 5, .end = 11 });
    try expectCopied("menu a long\nmenu line", beside.written(), 12, null);
    try expectCopied("a lo\nline", beside.written(), 12, .{ .start = 5, .end = 8 });
    // The top row of a scrolled view goes on from a row that is not there.
    const start = "\x1b]7702\x1b\\";
    try expectCopied("title\nrest", "title\n" ++ start ++ "rest", 12, null);
}

test "paint: reverse video, cleared when the text under it changes" {
    var b: Buffer = .init(testing.allocator);
    defer b.deinit();
    var s: Selection = .{ .shown = true, .fresh = true, .head = .{ .x = 1, .y = 0 } };
    defer s.deinit(testing.allocator);
    try b.layout("abc", .{ .width = 4 });
    try testing.expect(try s.paint(testing.allocator, &b));
    try testing.expect(b.at(0, 1).pen.reverse and !b.at(0, 2).pen.reverse);
    try b.layout("abc", .{ .width = 4 });
    try testing.expect(try s.paint(testing.allocator, &b));
    try b.layout("xbc", .{ .width = 4 });
    try testing.expect(!try s.paint(testing.allocator, &b));
    try testing.expect(!s.shown);
}

test "in a program: drag to select and copy, double and triple clicks, Escape, changes" {
    const Driver = @import("testing.zig").Driver;
    const Page = struct {
        text: []const u8 = "alpha beta\ngamma delta",
        clicks: u32 = 0,

        pub fn update(m: *@This(), msg: @import("Program.zig").Msg) @import("Program.zig").Cmd {
            switch (msg) {
                .mouse => |mouse| if (mouse.action == .press) {
                    m.clicks += 1;
                },
                .key => |key| if (key.matches("x")) {
                    const upper = "alpha BETA\ngamma delta";
                    const lower = "alpha beta\ngamma delta";
                    m.text = if (m.text.ptr == upper.ptr) lower else upper;
                },
                else => {},
            }
            return .none;
        }

        pub fn view(m: *const @This(), w: *Io.Writer) Io.Writer.Error!void {
            try w.writeAll(m.text);
        }
    };
    var d: Driver(Page) = try .init(testing.allocator, .{}, .{ .program = .{
        .alt_screen = true,
        .mouse = true,
        .size = .{ .width = 20, .height = 3 },
        .selection = .{},
    } });
    defer d.deinit();
    const p = d.program;
    // A drag from "beta" to "gamma" selects and, on release, copies.
    var mark = d.outputBytes().len;
    try d.drag(.{ .x = 6, .y = 0 }, .{ .x = 4, .y = 1 });
    try testing.expect(p.selection.shown);
    try testing.expectEqual(1, d.model().clicks);
    try testing.expect(std.mem.indexOf(u8, d.outputBytes()[mark..], "\x1b]52;c;" ++
        "YmV0YQpnYW1tYQ==") != null); // "beta\ngamma"
    try testing.expect(p.cells.at(0, 6).pen.reverse and !p.cells.at(0, 5).pen.reverse);
    try testing.expect(d.screen.cell(0, 6).pen.reverse and !d.screen.cell(0, 5).pen.reverse);
    // y copies again; Escape clears, without reaching the model.
    mark = d.outputBytes().len;
    try d.press("y");
    try testing.expect(std.mem.indexOf(u8, d.outputBytes()[mark..], "\x1b]52;c;") != null);
    try d.press("esc");
    try testing.expect(!p.selection.shown and !d.screen.cell(0, 6).pen.reverse);
    // A double click selects a word, a triple click the line.
    try d.advance(.fromSeconds(1));
    try d.mouse(7, 1, .left, .press);
    try d.mouse(7, 1, .left, .release);
    try testing.expect(!p.selection.shown);
    try d.mouse(7, 1, .left, .press);
    try testing.expect(p.selection.shown);
    mark = d.outputBytes().len;
    try d.mouse(7, 1, .left, .release);
    try testing.expect(std.mem.indexOf(u8, d.outputBytes()[mark..], "ZGVsdGE=") != null);
    try d.mouse(7, 1, .left, .press);
    try d.mouse(7, 1, .left, .release);
    try expectSelected(&p.selection, &p.cells, "gamma delta");
    // The text under the selection changes: it clears; elsewhere, it stays.
    try d.advance(.fromSeconds(1));
    try d.drag(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 0 });
    try testing.expect(p.selection.shown);
    try d.press("x");
    try testing.expect(p.selection.shown);
    try d.drag(.{ .x = 6, .y = 0 }, .{ .x = 7, .y = 0 });
    try d.press("x");
    try testing.expect(!p.selection.shown and !p.cells.at(0, 6).pen.reverse);
    try testing.expectEqual(6, d.model().clicks);
}
