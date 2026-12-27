//! Two texts compared line by line (`tui.term.diff`, Myers' algorithm), side by side or
//! unified, with the words that changed within a changed line highlighted, line numbers,
//! and keys to jump between hunks.
//!
//! ```zig
//! var diff: DiffView = try .init(gpa, old, new);
//! defer diff.deinit();
//! diff.old_name = "a/main.zig";
//! diff.new_name = "b/main.zig";
//! _ = try tui.run(gpa, io, &diff, .{ .environ = environ, .program = .{ .alt_screen = true } });
//! ```
//!
//! Keys (`keys`): up/down (k/j), pgup/pgdown (space), home/end (g/G) scroll; n and N (or ]
//! and [) go to the next and previous hunk; left/right (h/l) scroll sideways; s switches
//! between side by side and unified; q or esc quits; the wheel scrolls. The last row is a
//! status line: the names, the hunk at the top, and how far down the view is. / (or
//! ctrl+f) searches both sides (`search`: smart case, regular expressions); while a search
//! is kept, n and N go between its matches, highlighted, instead of the hunks, and esc
//! forgets it.
//!
//! A changed line paired with the line it replaced (the first removed with the first
//! added of a change, and so on) has the words that differ in `styles.removed_word` and
//! `styles.added_word`; words are runs of letters and digits, runs of spaces, and single
//! other characters. Asked plainly, the diff is written in the unified format, as `diff -u`.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const diff = tui.term.diff;
const Search = @import("search.zig");

const DiffView = @This();

arena: std.heap.ArenaAllocator,
/// The texts compared; borrowed.
old: []const u8,
new: []const u8,
old_lines: []const []const u8,
new_lines: []const []const u8,
/// The rows of each layout, and where their hunks start.
unified_rows: []const Row,
split_rows: []const Row,
unified_hunks: []const usize,
split_hunks: []const usize,
old_name: []const u8 = "old",
new_name: []const u8 = "new",
layout: Layout = .split,
line_numbers: bool = true,
/// The first row shown, and the first column.
offset: usize = 0,
x_offset: usize = 0,
/// Rows of diff shown; null fits the terminal less the status line.
height: ?usize = null,
/// Columns; null takes the terminal's, which bound them too.
width: ?usize = null,
/// The terminal's columns, from the last resize.
terminal_width: ?usize = null,
screen: tui.Size = .{ .width = 80, .height = 24 },
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},
messages: *const tui.Messages = &.english,
/// The search: item `2 * row` is a row's old side, `2 * row + 1` its new one.
search: Search,

pub const Layout = enum { split, unified };

/// One row: the old line, the new line, or both; `changed` unless they are the same line.
pub const Row = struct {
    old: ?Line = null,
    new: ?Line = null,
    changed: bool = false,
};

/// A line, by index, and the byte ranges of the words in it that changed.
pub const Line = struct {
    index: usize,
    words: []const [2]usize = &.{},
};

pub const Action = enum {
    up,
    down,
    page_up,
    page_down,
    top,
    bottom,
    find,
    next_match,
    previous_match,
    next_hunk,
    previous_hunk,
    left,
    right,
    switch_layout,
    quit,
};

pub const default_keys: tui.Keymap(Action) = .{
    .bindings = &.{
        .{ .keys = &.{ "up", "k" }, .action = .up, .help = "up" },
        .{ .keys = &.{ "down", "j" }, .action = .down, .help = "down" },
        .{ .keys = &.{"pgup"}, .action = .page_up },
        .{ .keys = &.{ "pgdown", "space" }, .action = .page_down },
        .{ .keys = &.{ "home", "g" }, .action = .top },
        .{ .keys = &.{ "end", "G" }, .action = .bottom },
        .{ .keys = &.{ "/", "ctrl+f" }, .action = .find, .help = "find" },
        // Before the hunks: without a search, they go to the hunks.
        .{ .keys = &.{"n"}, .action = .next_match },
        .{ .keys = &.{"N"}, .action = .previous_match },
        .{ .keys = &.{ "n", "]" }, .action = .next_hunk, .help = "next hunk" },
        .{ .keys = &.{ "N", "[" }, .action = .previous_hunk, .help = "previous hunk" },
        .{ .keys = &.{ "left", "h" }, .action = .left },
        .{ .keys = &.{ "right", "l" }, .action = .right },
        .{ .keys = &.{"s"}, .action = .switch_layout, .help = "split/unified" },
        .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
    },
};

pub const Styles = struct {
    removed: tui.Style = tui.Theme.default.@"error",
    added: tui.Style = tui.Theme.default.success,
    /// The words that changed: reversed as well, so they show under `NO_COLOR`.
    removed_word: tui.Style = reversed(tui.Theme.default.@"error"),
    added_word: tui.Style = reversed(tui.Theme.default.success),
    same: tui.Style = tui.Theme.default.text,
    line_number: tui.Style = tui.Theme.default.muted,
    separator: tui.Style = tui.Theme.default.border,
    status: tui.Style = tui.Theme.default.muted,

    /// Removed lines in `error`, added in `success`, their changed words reversed; line
    /// numbers and the status line `muted`, the line between the sides `border`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .removed = theme.@"error",
            .added = theme.success,
            .removed_word = reversed(theme.@"error"),
            .added_word = reversed(theme.success),
            .same = theme.text,
            .line_number = theme.muted,
            .separator = theme.border,
            .status = theme.muted,
        };
    }

    fn reversed(style: tui.Style) tui.Style {
        var with = style;
        with.reverse = true;
        return with;
    }
};

/// Compares `old` with `new` (both borrowed). Free with `deinit`.
pub fn init(gpa: Allocator, old: []const u8, new: []const u8) Allocator.Error!DiffView {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const old_lines = try diff.splitLines(a, old);
    const new_lines = try diff.splitLines(a, new);
    const ops = try diff.editScript(a, old_lines, new_lines);
    var unified: std.ArrayList(Row) = .empty;
    var split: std.ArrayList(Row) = .empty;
    var i: usize = 0;
    while (i < ops.len) {
        if (ops[i].kind == .equal) {
            const row: Row = .{ .old = .{ .index = ops[i].a }, .new = .{ .index = ops[i].b } };
            try unified.append(a, row);
            try split.append(a, row);
            i += 1;
            continue;
        }
        // A change: its deletions, then its insertions.
        var removed: std.ArrayList(Line) = .empty;
        var added: std.ArrayList(Line) = .empty;
        while (i < ops.len and ops[i].kind == .delete) : (i += 1) {
            try removed.append(a, .{ .index = ops[i].a });
        }
        while (i < ops.len and ops[i].kind == .insert) : (i += 1) {
            try added.append(a, .{ .index = ops[i].b });
        }
        const pairs = @min(removed.items.len, added.items.len);
        for (removed.items[0..pairs], added.items[0..pairs]) |*o, *n| {
            try wordDiff(a, old_lines[o.index], new_lines[n.index], o, n);
        }
        for (removed.items) |line| try unified.append(a, .{ .old = line, .changed = true });
        for (added.items) |line| try unified.append(a, .{ .new = line, .changed = true });
        for (0..@max(removed.items.len, added.items.len)) |k| try split.append(a, .{
            .old = if (k < removed.items.len) removed.items[k] else null,
            .new = if (k < added.items.len) added.items[k] else null,
            .changed = true,
        });
    }
    // Every allocation before the arena is copied into the result.
    const unified_hunks = try hunkStarts(a, unified.items);
    const split_hunks = try hunkStarts(a, split.items);
    return .{
        .arena = arena,
        .old = old,
        .new = new,
        .old_lines = old_lines,
        .new_lines = new_lines,
        .unified_rows = unified.items,
        .split_rows = split.items,
        .unified_hunks = unified_hunks,
        .split_hunks = split_hunks,
        .search = .init(gpa),
    };
}

pub fn deinit(dv: *DiffView) void {
    dv.search.deinit();
    dv.arena.deinit();
    dv.* = undefined;
}

fn hunkStarts(a: Allocator, all: []const Row) Allocator.Error![]const usize {
    var starts: std.ArrayList(usize) = .empty;
    for (all, 0..) |row, i| {
        if (row.changed and (i == 0 or !all[i - 1].changed)) try starts.append(a, i);
    }
    return starts.items;
}

/// The words of `text`: runs of letters, digits, `_`, and non-ASCII bytes; runs of spaces
/// and tabs; single other bytes.
fn words(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        const kind = classOf(text[i]);
        i += 1;
        if (kind != .other) {
            while (i < text.len and classOf(text[i]) == kind) : (i += 1) {}
        }
        try out.append(a, text[start..i]);
    }
    return out.items;
}

const Class = enum { word, space, other };

fn classOf(c: u8) Class {
    if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) return .word;
    if (c == ' ' or c == '\t') return .space;
    return .other;
}

/// Marks the words that differ between `old_text` and `new_text` in `old` and `new`; none
/// when the lines share no word but spaces, as then the whole line changed.
fn wordDiff(
    a: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    old: *Line,
    new: *Line,
) Allocator.Error!void {
    const old_words = try words(a, trimNewline(old_text));
    const new_words = try words(a, trimNewline(new_text));
    const ops = try diff.editScript(a, old_words, new_words);
    var shared = false;
    for (ops) |op| {
        if (op.kind == .equal and classOf(old_words[op.a][0]) != .space) shared = true;
    }
    if (!shared) return;
    var old_ranges: std.ArrayList([2]usize) = .empty;
    var new_ranges: std.ArrayList([2]usize) = .empty;
    var old_at: usize = 0;
    var new_at: usize = 0;
    for (ops) |op| switch (op.kind) {
        .equal => {
            old_at += old_words[op.a].len;
            new_at += new_words[op.b].len;
        },
        .delete => {
            try addRange(a, &old_ranges, old_at, old_words[op.a].len);
            old_at += old_words[op.a].len;
        },
        .insert => {
            try addRange(a, &new_ranges, new_at, new_words[op.b].len);
            new_at += new_words[op.b].len;
        },
    };
    old.words = old_ranges.items;
    new.words = new_ranges.items;
}

/// Adds `len` bytes at `at`, joined to the last range when they touch.
fn addRange(a: Allocator, ranges: *std.ArrayList([2]usize), at: usize, len: usize) !void {
    if (ranges.items.len > 0 and ranges.items[ranges.items.len - 1][1] == at) {
        ranges.items[ranges.items.len - 1][1] = at + len;
        return;
    }
    try ranges.append(a, .{ at, at + len });
}

fn trimNewline(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r\n");
}

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(dv: *DiffView, theme: tui.Theme) void {
    dv.styles = .fromTheme(theme);
    dv.search.useTheme(theme);
}

/// Takes its words from `messages`.
pub fn useMessages(dv: *DiffView, messages: *const tui.Messages) void {
    dv.messages = messages;
    dv.search.useMessages(messages);
}

/// The rows of the layout shown.
pub fn rows(dv: *const DiffView) []const Row {
    return if (dv.layout == .split) dv.split_rows else dv.unified_rows;
}

/// Where the layout's hunks start.
pub fn hunks(dv: *const DiffView) []const usize {
    return if (dv.layout == .split) dv.split_hunks else dv.unified_hunks;
}

/// Rows of diff shown.
pub fn shown(dv: *const DiffView) usize {
    return @max(1, dv.height orelse dv.screen.height -| 1);
}

fn columns(dv: *const DiffView) usize {
    const limit = tui.layout.narrower(dv.width, dv.terminal_width) orelse dv.screen.width;
    return @max(5, limit); // a column for each side of a split, around its line
}

pub fn update(dv: *DiffView, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| {
            if (dv.search.wantsPaste(key)) return .paste;
            if (dv.search.open) {
                dv.reveal(dv.search.handleKey(key, dv, dv.searchFrom()));
                return .none;
            }
            const action = dv.keys.match(key) orelse return .none;
            if (action == .quit and key.matches("esc") and dv.search.active()) {
                dv.search.clear();
                return .none;
            }
            if (action == .quit) return .quit;
            dv.apply(action);
        },
        .mouse => |mouse| switch (mouse.button) {
            .wheel_up => dv.scrollBy(-3),
            .wheel_down => dv.scrollBy(3),
            else => {},
        },
        .resize => |size| {
            dv.screen = size;
            dv.terminal_width = size.width;
            dv.search.resize(dv.columns());
            dv.scrollBy(0);
        },
        .paste => |text| if (dv.search.open) {
            dv.reveal(dv.search.paste(text, dv, dv.searchFrom()));
        },
        else => {},
    }
    return .none;
}

/// Each row's sides, the old first; a unified row of an unchanged line has only one.
pub fn searchItems(dv: *const DiffView, items: anytype) Allocator.Error!void {
    for (dv.rows()) |row| {
        try items.add(if (row.old) |l| trimNewline(dv.old_lines[l.index]) else "");
        const both = dv.layout == .split or row.changed;
        const new = if (both) row.new else null;
        try items.add(if (new) |l| trimNewline(dv.new_lines[l.index]) else "");
    }
}

fn searchFrom(dv: *const DiffView) Search.Position {
    return .{ .item = 2 * dv.offset };
}

/// Scrolls the current match's row to the top when it is off screen.
fn reveal(dv: *DiffView, event: Search.Event) void {
    if (event != .moved) return;
    const row = dv.search.currentMatch().?.item / 2;
    if (row < dv.offset or row >= dv.offset + dv.shown()) dv.scrollTo(row);
}

/// Does `action`, as its key would (`quit` does nothing here).
pub fn apply(dv: *DiffView, action: Action) void {
    const page: isize = @intCast(dv.shown());
    switch (action) {
        .up => dv.scrollBy(-1),
        .down => dv.scrollBy(1),
        .page_up => dv.scrollBy(-page),
        .page_down => dv.scrollBy(page),
        .top => dv.offset = 0,
        .bottom => dv.offset = dv.maxOffset(),
        .find => dv.search.openFind(),
        .next_match, .previous_match => if (dv.search.active()) {
            const direction: Search.Direction = if (action == .next_match) .forward else .backward;
            dv.reveal(dv.search.go(direction, dv.searchFrom()));
        } else dv.apply(if (action == .next_match) .next_hunk else .previous_hunk),
        .next_hunk => for (dv.hunks()) |start| {
            if (start > dv.offset) break dv.scrollTo(start);
        },
        .previous_hunk => {
            var i = dv.hunks().len;
            while (i > 0) {
                i -= 1;
                if (dv.hunks()[i] < dv.offset) break dv.scrollTo(dv.hunks()[i]);
            }
        },
        .left => dv.x_offset -|= 4,
        .right => dv.x_offset += 4,
        .switch_layout => {
            // Keep the same old line at the top.
            const top = dv.rowLine(dv.offset);
            dv.layout = if (dv.layout == .split) .unified else .split;
            for (dv.rows(), 0..) |row, i| {
                if (row.old != null and top != null and row.old.?.index >= top.?) {
                    dv.offset = i;
                    break;
                }
            }
            dv.scrollBy(0);
            dv.search.find(dv);
        },
        .quit => {},
    }
}

fn rowLine(dv: *const DiffView, i: usize) ?usize {
    for (dv.rows()[@min(i, dv.rows().len)..]) |row| {
        if (row.old) |line| return line.index;
    }
    return null;
}

/// Scrolls so row `row` is at the top, as far as it goes.
pub fn scrollTo(dv: *DiffView, row: usize) void {
    dv.offset = @min(row, dv.maxOffset());
}

pub fn scrollBy(dv: *DiffView, delta: isize) void {
    const target = @as(isize, @intCast(dv.offset)) + delta;
    dv.scrollTo(@intCast(@max(0, target)));
}

fn maxOffset(dv: *const DiffView) usize {
    return dv.rows().len -| dv.shown();
}

/// The last hunk starting at or above the top row, or the first when it is on screen,
/// counting from 1; 0 when none is.
pub fn currentHunk(dv: *const DiffView) usize {
    var n: usize = 0;
    for (dv.hunks()) |start| {
        if (start <= dv.offset) n += 1;
    }
    const all = dv.hunks();
    if (n == 0 and all.len > 0 and all[0] < dv.offset + dv.shown()) return 1;
    return n;
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): writes the diff
/// in the unified format, or that there is none. Always true.
pub fn askPlainly(dv: *DiffView, lines: *tui.plain.Lines) !bool {
    const a = lines.arena;
    var out: std.Io.Writer.Allocating = .init(a);
    const changed = try diff.unified(a, &out.writer, dv.old_name, dv.old, dv.new_name, dv.new, .{});
    try lines.say(if (changed)
        std.mem.trimEnd(u8, out.written(), "\n")
    else
        dv.messages.no_differences);
    try lines.out.flush();
    return true;
}

pub fn view(dv: *const DiffView, w: *Writer) Writer.Error!void {
    const all = dv.rows();
    const height = dv.shown();
    if (all.len == 0 or dv.unified_hunks.len == 0) {
        try dv.styles.status.paintCut(w, dv.messages.no_differences, dv.columns());
        for (1..height) |_| try w.writeByte('\n');
    } else {
        const number_width = digits(@max(dv.old_lines.len, dv.new_lines.len));
        for (0..height) |i| {
            if (i > 0) try w.writeByte('\n');
            const r = dv.offset + i;
            if (r >= all.len) continue;
            switch (dv.layout) {
                .unified => try dv.writeUnified(w, r, number_width),
                .split => try dv.writeSplit(w, r, number_width),
            }
        }
    }
    try w.writeByte('\n');
    if (dv.search.open) return dv.search.view(w);
    // The names, as far as they fit, before the numbers.
    var numbers: [64]u8 = undefined;
    const max = dv.maxOffset();
    const percent = if (max == 0) 100 else dv.offset * 100 / max;
    const place = .{ dv.currentHunk(), dv.hunks().len, percent };
    const progress = std.fmt.bufPrint(&numbers, "  {d}/{d}  {d}%", place) catch "";
    var names: [256]u8 = undefined;
    const title = std.fmt.bufPrint(&names, "{s} → {s}", .{ dv.old_name, dv.new_name }) catch "";
    var line: [1024]u8 = undefined;
    var lw: Writer = .fixed(&line);
    const room = dv.columns() -| tui.width.of(progress);
    tui.width.truncate(&lw, title, room, "…") catch {};
    lw.writeAll(progress) catch {};
    var count: [128]u8 = undefined;
    var cw: Writer = .fixed(&count);
    if (dv.search.active()) {
        cw.writeAll("  ") catch {};
        dv.search.writeCount(&cw) catch {};
    }
    const used = tui.width.of(lw.buffered());
    try dv.styles.status.paintCut(w, lw.buffered(), dv.columns());
    if (used < dv.columns()) try tui.width.truncate(w, cw.buffered(), dv.columns() - used, "…");
}

fn digits(n: usize) usize {
    var count: usize = 1;
    var rest = n;
    while (rest >= 10) : (rest /= 10) count += 1;
    return count;
}

fn writeNumber(dv: *const DiffView, w: *Writer, line: ?Line, width: usize) !void {
    if (!dv.line_numbers) return;
    var text: [24]u8 = undefined;
    const number = if (line) |l| std.fmt.bufPrint(&text, "{d}", .{l.index + 1}) catch "" else "";
    try w.splatByteAll(' ', width -| number.len);
    try dv.styles.line_number.paint(w, number);
    try w.writeByte(' ');
}

fn writeUnified(dv: *const DiffView, w: *Writer, r: usize, number_width: usize) !void {
    const row = dv.rows()[r];
    var line: Writer.Allocating = .init(dv.arena.child_allocator);
    defer line.deinit();
    const lw = &line.writer;
    try dv.writeNumber(lw, row.old, number_width);
    try dv.writeNumber(lw, row.new, number_width);
    const s = dv.styles;
    if (!row.changed) {
        try lw.writeAll("  ");
        const text = dv.old_lines[row.old.?.index];
        try dv.writeSide(lw, 2 * r, text, &.{}, s.same, s.same);
    } else if (row.old) |old| {
        try s.removed.paint(lw, "- ");
        const text = dv.old_lines[old.index];
        try dv.writeSide(lw, 2 * r, text, old.words, s.removed, s.removed_word);
    } else if (row.new) |new| {
        try s.added.paint(lw, "+ ");
        const text = dv.new_lines[new.index];
        try dv.writeSide(lw, 2 * r + 1, text, new.words, s.added, s.added_word);
    }
    try dv.writeCut(w, line.written(), dv.columns(), false);
}

fn writeSplit(dv: *const DiffView, w: *Writer, r: usize, number_width: usize) !void {
    const row = dv.rows()[r];
    const half = (dv.columns() - 3) / 2;
    const s = dv.styles;
    const sides = [2]struct { ?Line, []const []const u8, tui.Style, tui.Style }{
        .{ row.old, dv.old_lines, s.removed, s.removed_word },
        .{ row.new, dv.new_lines, s.added, s.added_word },
    };
    for (sides, 0..) |side, i| {
        if (i == 1) try s.separator.paint(w, " │ ");
        const line, const texts, const changed, const word = side;
        var side_line: Writer.Allocating = .init(dv.arena.child_allocator);
        defer side_line.deinit();
        const lw = &side_line.writer;
        try dv.writeNumber(lw, line, number_width);
        if (line) |l| {
            const style = if (row.changed) changed else s.same;
            const words_ = if (row.changed) l.words else &.{};
            try dv.writeSide(lw, 2 * r + i, texts[l.index], words_, style, word);
        }
        try dv.writeCut(w, side_line.written(), half, i == 0);
    }
}

/// Writes `styled` from `x_offset`, `width` columns of it, padded to the width when `pad`.
fn writeCut(dv: *const DiffView, w: *Writer, styled: []const u8, width: usize, pad: bool) !void {
    var cut: Writer.Allocating = .init(dv.arena.child_allocator);
    defer cut.deinit();
    try tui.width.cut(&cut.writer, styled, dv.x_offset, dv.x_offset + width);
    try w.writeAll(cut.written());
    try w.writeAll(tui.ansi.reset);
    if (pad) try w.splatByteAll(' ', width -| tui.width.of(cut.written()));
}

/// `writeText` for side `item` of a row, or with the search's matches in their styles
/// when it has any (the words that changed then in `style`).
fn writeSide(
    dv: *const DiffView,
    w: *Writer,
    item: usize,
    line: []const u8,
    changed: []const [2]usize,
    style: tui.Style,
    word: tui.Style,
) Writer.Error!void {
    if (dv.search.matchesIn(item)[0].len == 0) return writeText(w, line, changed, style, word);
    try dv.search.writeText(w, item, trimNewline(line), style);
}

/// `line` without its newline, in `style`, the byte ranges `changed` in `word`.
fn writeText(
    w: *Writer,
    line: []const u8,
    changed: []const [2]usize,
    style: tui.Style,
    word: tui.Style,
) Writer.Error!void {
    const text = trimNewline(line);
    var at: usize = 0;
    for (changed) |range| {
        const start = @min(range[0], text.len);
        const end = @min(range[1], text.len);
        try style.paint(w, text[at..start]);
        try word.paint(w, text[start..end]);
        at = end;
    }
    try style.paint(w, text[at..]);
}

const testing = std.testing;
const Driver = tui.testing.Driver(DiffView);

const before =
    \\one
    \\two
    \\three
    \\four
    \\five
    \\six
    \\seven
    \\
;
const after =
    \\one
    \\TWO
    \\three
    \\four
    \\five
    \\six changed
    \\seven
    \\eight
    \\
;

test "a line of any length is there to its end" {
    const long: [6000]u8 = @splat('x');
    var model: DiffView = try .init(testing.allocator, long ++ "a", long ++ "b");
    model.layout = .unified;
    model.height = 4;
    model.width = 20;
    model.x_offset = 5995;
    var d: Driver = try .init(testing.allocator, model, .{});
    defer d.deinit();
    try d.expectFrameContains("xxxa");
    try d.expectFrameContains("xxxb");
}

test "side by side, line numbers, and the status line" {
    var model: DiffView = try .init(testing.allocator, before, after);
    model.height = 8;
    model.width = 31;
    var d: Driver = try .init(testing.allocator, model, .{});
    defer d.deinit();
    try d.expectFrame(
        \\1 one          │ 1 one
        \\2 two          │ 2 TWO
        \\3 three        │ 3 three
        \\4 four         │ 4 four
        \\5 five         │ 5 five
        \\6 six          │ 6 six changed
        \\7 seven        │ 7 seven
        \\               │ 8 eight
        \\old → new  1/3  100%
    );
}

test "unified; n and N go from hunk to hunk" {
    var model: DiffView = try .init(testing.allocator, before, after);
    model.layout = .unified;
    model.height = 3;
    var d: Driver = try .init(testing.allocator, model, .{});
    defer d.deinit();
    try d.expectFrame("1 1   one\n2   - two\n  2 + TWO\nold → new  1/3  0%");
    try d.press("n");
    try d.expectFrame("2   - two\n  2 + TWO\n3 3   three\nold → new  1/3  14%");
    try d.press("n");
    try d.expectFrame("6   - six\n  6 + six changed\n7 7   seven\nold → new  2/3  85%");
    try d.press("n");
    try d.expectFrameContains("  8 + eight");
    try d.press("N");
    try d.press("N");
    try testing.expectEqual(1, d.model().offset);
    try d.press("s");
    try testing.expectEqual(Layout.split, d.model().layout);
    try d.press("q");
    try testing.expect(d.done());
}

test "the words that changed are highlighted" {
    const old = "let x = old_value;\n";
    var model: DiffView = try .init(testing.allocator, old, "let x = new_value + 1;\n");
    defer model.deinit();
    const row = model.split_rows[0];
    try testing.expect(row.changed);
    const old_line = model.old_lines[0];
    try testing.expectEqual(1, row.old.?.words.len);
    const removed = row.old.?.words[0];
    try testing.expectEqualStrings("old_value", old_line[removed[0]..removed[1]]);
    const new_line = model.new_lines[0];
    const added = row.new.?.words[0];
    try testing.expectEqualStrings("new_value + 1", new_line[added[0]..added[1]]);
    model.styles = .{
        .removed = .{},
        .added = .{},
        .removed_word = .{ .reverse = true },
        .added_word = .{ .bold = true },
        .same = .{},
        .line_number = .{},
        .separator = .{},
        .status = .{},
    };
    model.layout = .unified;
    model.height = 2;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try model.view(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[7mold_value\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[1mnew_value + 1\x1b[0m") != null);

    // Lines with nothing in common are changed whole, without word highlights.
    var whole: DiffView = try .init(testing.allocator, "abc\n", "xyz\n");
    defer whole.deinit();
    try testing.expectEqual(0, whole.split_rows[0].old.?.words.len);
}

test "the same texts; sideways scrolling" {
    var same: Driver = try .init(testing.allocator, try .init(testing.allocator, "a\n", "a\n"), .{
        .program = .{ .size = .{ .width = 40, .height = 3 } },
    });
    defer same.deinit();
    try same.expectFrameContains("No differences.");

    var model: DiffView = try .init(testing.allocator, "0123456789\n", "0123456789!\n");
    model.layout = .unified;
    model.line_numbers = false;
    model.height = 2;
    model.width = 10;
    var d: Driver = try .init(testing.allocator, model, .{});
    defer d.deinit();
    try d.expectFrameContains("- 01234567\n+ 01234567");
    try d.press("right");
    try d.expectFrameContains("456789\n23456789!");
}

test "asked plainly: the unified diff" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var model: DiffView = try .init(testing.allocator, "a\nb\n", "a\nc\n");
    defer model.deinit();
    try testing.expect(try model.askPlainly(&lines));
    const expected = "--- old\n+++ new\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n";
    try testing.expectEqualStrings(expected, out.written());
}

test "/ searches both sides; n and N go between the matches until esc" {
    var model: DiffView = try .init(testing.allocator, before, after);
    model.layout = .unified;
    model.height = 3;
    model.search.styles.current_match = .{ .reverse = true };
    var d: Driver = try .init(testing.allocator, model, .{});
    defer d.deinit();
    try d.press("/");
    try d.typeText("se");
    // "seven", unchanged, is one row in the unified layout, scrolled into view as typed.
    try d.expectFrameContains("7 7   seven\n/se  1/1");
    try d.press("enter");
    try d.expectFrameContains("85%  1/1");
    try expectBytes(&d, "\x1b[7mse\x1b[0m");
    const offset = d.model().offset;
    try d.press("N"); // round to the same match, not to the hunk before
    try testing.expectEqual(offset, d.model().offset);
    try d.press("s"); // side by side: searched again, both sides of the row
    try testing.expectEqual(2, d.model().search.matches.items.len);
    try d.press("n");
    try testing.expect(d.model().search.current != null);
    try d.press("esc");
    try testing.expect(!d.done());
    try d.press("g");
    try d.press("n"); // the hunks again
    try testing.expectEqual(1, d.model().offset);
}

fn expectBytes(d: *Driver, bytes: []const u8) !void {
    if (std.mem.indexOf(u8, d.frameBytes(), bytes) == null) {
        std.debug.print("not in the frame: {f}\nframe: {f}\n", .{
            std.ascii.hexEscape(bytes, .lower),
            std.ascii.hexEscape(d.frameBytes(), .lower),
        });
        return error.TestExpectedEqual;
    }
}
