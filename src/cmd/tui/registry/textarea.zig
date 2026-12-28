//! A multi-line text editor: each line behind a prompt, a cursor that moves across lines
//! keeping its column, an optional placeholder and length limit, and scrolling when the
//! text is taller than `height`.
//!
//! ```zig
//! var area: Textarea = .{ .gpa = gpa, .placeholder = "Tell us more", .height = 5 };
//! defer area.deinit();
//! // ... run it; ctrl+d submits ...
//! if (area.status == .submitted) use(area.value());
//! ```
//!
//! Keys: printable characters insert, enter (or ctrl+j) starts a new line; left/right move by
//! character, alt+left/alt+right by word, up/down by line (keeping the column), home/end
//! (ctrl+a/ctrl+e) to the ends of the line; backspace and delete erase; ctrl+w erases the
//! word before the cursor, ctrl+u the line before it, ctrl+k the line after it. Ctrl+d
//! submits; esc cancels. A paste inserts its text, with the line breaks the text has: `\r\n`
//! where `setValue` gave it that, or else `\n`; ctrl+v, when the terminal lets it through
//! instead of pasting, reads the clipboard (`tui.Cmd.paste`).
//!
//! Ctrl+z undoes the last edit and ctrl+y (or ctrl+shift+z) redoes it, cursor included.
//! Typing joins one undo step per word (a line break ends a word), and so does a run of
//! backspaces or deletes; a paste, a ctrl+w/ctrl+u/ctrl+k, `setValue`, and any edit after
//! the cursor moved are steps of their own. A new edit forgets what was undone.
//! `undo_limit` steps are kept, each what it took out of the text; 0 turns undo off. A
//! `tui.Program` with `suspend_on_ctrl_z` on stops the process on ctrl+z instead.
//!
//! With `width`, a line longer than a row continues on the next (between words, or
//! characters for a longer word), and up and down move by rows. `max_lines` bounds the
//! lines; `end_of_buffer` fills the rows below the text up to `height`, as an editor marks
//! them. `cursorPosition` is where a real terminal cursor goes (`tui.Cursor`).
//!
//! With `searchable`, ctrl+f opens a search bar under the text (`search`; ctrl+f no longer
//! moves right) and ctrl+r one that replaces too: typing finds from the cursor, which goes
//! to the match; enter (or ctrl+n) goes to the next one and ctrl+p to the one before; esc
//! closes the bar, leaving the cursor where it is. Replacing, tab moves to the
//! replacement, enter replaces the current match and goes to the next, and alt+a every
//! match after a y; each replacing is one undo step. `viewWith` draws the text in the
//! styles a `Styler` gives it, as `editor` highlights code.
//!
//! The text grows with `gpa`; a keystroke that needs memory that is not there is dropped.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Input = @import("input.zig");
const Search = @import("search.zig");

pub const Status = enum { active, submitted, canceled };

const Textarea = @This();

gpa: Allocator,
/// Change it with `insert` and `setValue`: undo forgets its steps when it finds the text
/// longer or shorter than it left it.
text: std.ArrayList(u8) = .empty,
/// Byte offset of the cursor in `text`, always at a cluster boundary.
cursor: usize = 0,
/// Written before every line.
prompt: []const u8 = "┃ ",
/// Shown, dimmed, while the text is empty.
placeholder: []const u8 = "",
/// The most characters (grapheme clusters, line breaks included) the text may hold.
char_limit: ?usize = null,
/// The most lines (rows, when they wrap) shown; null shows as many as the terminal does.
height: ?usize = null,
/// The most columns a row takes, prompt and line number included: longer lines wrap.
/// Null: up to the terminal's. Call `scroll` after changing it.
width: ?usize = null,
/// The columns there are, which bound `width`: the terminal's, from the last resize, or
/// what a parent gives the textarea in a `.resize`.
terminal_width: ?usize = null,
/// The rows there are, the same way, the search bar's included.
terminal_height: ?usize = null,
/// The most lines the text may have: what is typed or pasted stops at a line break past
/// them.
max_lines: ?usize = null,
/// With `height`, the rows below the text are filled to it, each the prompt and this.
end_of_buffer: ?[]const u8 = null,
/// The first row shown.
offset: usize = 0,
/// The column up and down aim for: where the cursor was before it met a shorter line.
goal: ?usize = null,
/// Whether the cursor is drawn.
focused: bool = true,
/// Number the lines, after the prompt.
line_numbers: bool = false,
status: Status = .active,
/// The most edits ctrl+z can take back; 0 turns undo off.
undo_limit: usize = 100,
/// The edits that can be undone, and those undone.
history: tui.History(Step) = .{},
/// The length of the text the steps lead to.
recorded_len: usize = 0,
/// The last edit and where it left the cursor: another like it there joins its step.
last_edit: Edit = .none,
edit_end: usize = 0,
styles: Styles = .{},
/// Ctrl+f finds, ctrl+r replaces.
searchable: bool = false,
/// The search bar, made on the first ctrl+f.
search: ?Search = null,
/// The theme and words the search bar takes when it is made.
theme: ?tui.Theme = null,
messages: *const tui.Messages = &.english,

/// An edit: the `len` bytes at `at` are there in place of `text`. Undoing it swaps the two,
/// and the cursor with the one before the edit, which makes it the step to redo it.
pub const Step = struct {
    at: usize,
    len: usize,
    text: []u8,
    cursor: usize,

    pub fn deinit(s: *Step, gpa: Allocator) void {
        gpa.free(s.text);
    }
};

/// What an edit was, for joining edits into one undo step.
pub const Edit = enum { none, typing, erasing, other };

pub const Styles = struct {
    prompt: tui.Style = .{ .fg = .{ .indexed = 238 } },
    text: tui.Style = .{},
    placeholder: tui.Style = .{ .fg = .{ .indexed = 240 } },
    cursor: tui.Style = .{ .reverse = true },
    line_number: tui.Style = .{ .fg = .{ .indexed = 240 } },
    /// The line the cursor is on, instead of `text`; null: as the others.
    cursor_line: ?tui.Style = null,
    /// The number of the line the cursor is on; null: as the others.
    cursor_line_number: ?tui.Style = null,
    end_of_buffer: tui.Style = .{ .fg = .{ .indexed = 240 } },

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .prompt = theme.border,
            .text = theme.text,
            .placeholder = theme.muted,
            .cursor = theme.cursor,
            .line_number = theme.muted,
            .end_of_buffer = theme.muted,
        };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(area: *Textarea, theme: tui.Theme) void {
    area.styles = .fromTheme(theme);
    area.theme = theme;
    if (area.search) |*search| search.useTheme(theme);
}

/// Takes the search bar's words from `messages`.
pub fn useMessages(area: *Textarea, messages: *const tui.Messages) void {
    area.messages = messages;
    if (area.search) |*search| search.useMessages(messages);
}

/// Frees the text and the undo history.
pub fn deinit(area: *Textarea) void {
    area.text.deinit(area.gpa);
    area.history.deinit(area.gpa);
    if (area.search) |*search| search.deinit();
    area.* = undefined;
}

/// The text typed so far.
pub fn value(area: *const Textarea) []const u8 {
    return area.text.items;
}

/// Replaces the text (cut to `char_limit`) and puts the cursor at its end, as one
/// step ctrl+z takes back. Its tabs and its line breaks, `\n` or `\r\n`, stay as they are; a
/// `\r` alone becomes `\n`, and other control characters and escapes are dropped. So before
/// writing `value` back to where the text came from, compare the two here, and warn or refuse
/// when they differ.
pub fn setValue(area: *Textarea, text: []const u8) Allocator.Error!void {
    var clean = try area.cleaned(text, "", null);
    defer clean.deinit(area.gpa);
    try area.splice(0, area.text.items.len, clean.items, .other);
    area.offset = 0;
    area.goal = null;
    area.scroll();
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): lines typed
/// until an empty line twice or the end of input; with nothing typed, the text stays.
/// Sets `status` to submitted and returns true.
pub fn askPlainly(area: *Textarea, lines: *tui.plain.Lines) !bool {
    try area.setValue(try lines.text("", area.placeholder, area.value()));
    area.status = .submitted;
    return true;
}

/// Inserts `text` at the cursor, as much as `char_limit` allows. `\r\n` and `\r` become
/// line breaks as the text has them (`\r\n` where its first is one); other control characters
/// but the tab, and escapes, are dropped.
pub fn insert(area: *Textarea, text: []const u8) Allocator.Error!void {
    return area.insertAs(text, .other);
}

/// `insert`, recorded for undo as `kind`.
fn insertAs(area: *Textarea, text: []const u8, kind: Edit) Allocator.Error!void {
    const held = area.value();
    const first_break = std.mem.indexOfScalar(u8, held, '\n') orelse 0;
    const crlf = std.mem.endsWith(u8, held[0..first_break], "\r");
    var clean = try area.cleaned(text, held, if (crlf) "\r\n" else "\n");
    defer clean.deinit(area.gpa);
    if (clean.items.len > 0) try area.splice(area.cursor, area.cursor, clean.items, kind);
    area.goal = null;
    area.scroll();
}

/// `text` as it can be typed, as much as the limits allow beside `held`, its line breaks
/// `line_break`, or as they are.
fn cleaned(
    area: *const Textarea,
    text: []const u8,
    held: []const u8,
    line_break: ?[]const u8,
) Allocator.Error!std.ArrayList(u8) {
    var clean: std.ArrayList(u8) = .empty;
    errdefer clean.deinit(area.gpa);
    var room = if (area.char_limit) |limit| limit -| clusterCount(held) else null;
    const lines = std.mem.count(u8, held, "\n") + 1;
    var breaks = if (area.max_lines) |limit| limit -| lines else null;
    var it: tui.width.Iterator = .init(text);
    while (it.next()) |cluster| {
        if (room) |left| {
            if (left == 0) break;
        }
        // The `\r` of a `\r\n`: written with the `\n` that follows.
        if (cluster.bytes[0] == '\r' and std.mem.startsWith(u8, text[it.index..], "\n")) {
            continue;
        }
        var bytes = sanitize(cluster) orelse continue;
        if (bytes[0] == '\n') {
            if (breaks) |*left| {
                if (left.* == 0) break;
                left.* -= 1;
            }
            const crlf = std.mem.endsWith(u8, text[0..it.index], "\r\n");
            bytes = line_break orelse if (crlf) "\r\n" else "\n";
        }
        try clean.appendSlice(area.gpa, bytes);
        if (room) |*left| left.* -= 1;
    }
    return clean;
}

/// Puts `with` in place of the bytes `from` to `to`, the cursor after it, recorded for undo.
fn splice(
    area: *Textarea,
    from: usize,
    to: usize,
    with: []const u8,
    kind: Edit,
) Allocator.Error!void {
    try area.text.ensureUnusedCapacity(area.gpa, with.len -| (to - from));
    area.remember(from, to, with.len, kind);
    area.text.replaceRangeAssumeCapacity(from, to - from, with);
    area.cursor = from + with.len;
    area.edit_end = area.cursor;
    if (area.searching()) area.search.?.find(area);
}

/// Records, before it is made, the edit that puts `len` bytes in place of those `from` to
/// `to`: in the last step if it continues that one (the same kind of typing or erasing,
/// where that one left the cursor), or else as a new step, which forgets what was undone.
/// Without memory for it, or with undo off, every step is forgotten: they lead to a text
/// that is no longer there.
fn remember(area: *Textarea, from: usize, to: usize, len: usize, kind: Edit) void {
    area.checkSteps();
    const joins = kind != .other and kind == area.last_edit and
        area.cursor == area.edit_end and area.history.canUndo();
    const removed = area.text.items[from..to];
    area.recorded_len = area.text.items.len - removed.len + len;
    area.last_edit = kind;
    if (joins) area.join(from, removed, len) catch area.forgetSteps() else {
        area.history.limit = area.undo_limit;
        const text = area.gpa.dupe(u8, removed) catch return area.forgetSteps();
        const step: Step = .{ .at = from, .len = len, .text = text, .cursor = area.cursor };
        if (!area.history.push(area.gpa, step, null)) area.forgetSteps();
    }
}

/// Adds to the last step what was typed after it, or erased before or after it.
fn join(area: *Textarea, from: usize, removed: []const u8, len: usize) Allocator.Error!void {
    const done = area.history.done.items(.value);
    const last = &done[done.len - 1];
    last.len += len;
    if (removed.len == 0) return;
    const parts = if (from < last.at) .{ removed, last.text } else .{ last.text, removed };
    const text = try std.mem.concat(area.gpa, u8, &parts);
    area.gpa.free(last.text);
    last.text = text;
    last.at = from;
}

fn forgetSteps(area: *Textarea) void {
    area.history.clear(area.gpa);
    area.last_edit = .none;
}

/// Forgets the steps when the text was changed without them.
fn checkSteps(area: *Textarea) void {
    if (area.text.items.len != area.recorded_len) area.forgetSteps();
}

/// Takes back the last edit step; returns whether there was one.
pub fn undo(area: *Textarea) bool {
    return area.swapStep(.undo);
}

/// Makes again the last step undone; returns whether there was one.
pub fn redo(area: *Textarea) bool {
    return area.swapStep(.redo);
}

fn swapStep(area: *Textarea, way: enum { undo, redo }) bool {
    area.checkSteps();
    const history = &area.history;
    const steps = if (way == .undo) history.undoSteps(area.gpa) else history.redoSteps(area.gpa);
    // The textarea pushes one step an edit.
    if (steps.len != 1) return false;
    area.apply(&steps[0]) catch {
        _ = if (way == .undo) history.redoSteps(area.gpa) else history.undoSteps(area.gpa);
        return false;
    };
    area.recorded_len = area.text.items.len;
    if (area.searching()) area.search.?.find(area);
    area.last_edit = .none;
    area.goal = null;
    area.scroll();
    return true;
}

/// Swaps the text `step` holds with what is there, and the cursors.
fn apply(area: *Textarea, step: *Step) Allocator.Error!void {
    const taken = try area.gpa.dupe(u8, area.text.items[step.at..][0..step.len]);
    errdefer area.gpa.free(taken);
    try area.text.replaceRange(area.gpa, step.at, step.len, step.text);
    area.gpa.free(step.text);
    step.len = step.text.len;
    step.text = taken;
    std.mem.swap(usize, &area.cursor, &step.cursor);
}

fn sanitize(cluster: tui.width.Cluster) ?[]const u8 {
    if (cluster.escape) return null;
    return switch (cluster.bytes[0]) {
        '\n', '\r' => "\n",
        0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => null,
        else => cluster.bytes,
    };
}

pub fn update(area: *Textarea, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| {
            if (area.searching()) {
                if (area.search.?.wantsPaste(key)) return .paste;
                _ = area.handleKey(key);
                return .none;
            }
            if (key.matches("ctrl+d")) {
                area.status = .submitted;
                return .quit;
            }
            if (key.matches("esc")) {
                area.status = .canceled;
                return .quit;
            }
            // The terminal let the paste key through: read the clipboard.
            if (key.matches("ctrl+v")) return .paste;
            _ = area.handleKey(key);
        },
        .paste => |text| if (area.searching()) {
            area.searchEvent(area.search.?.paste(text, area, .{ .at = area.cursor }));
        } else area.insert(text) catch {},
        .resize => |size| {
            area.terminal_width = size.width;
            area.terminal_height = size.height;
            area.scroll();
        },
        else => {},
    }
    return .none;
}

/// Applies an editing or movement key; returns whether the key was one. Ctrl+d and esc
/// are not: the caller decides what they mean.
pub fn handleKey(area: *Textarea, key: tui.input.Key) bool {
    if (area.searchKey(key)) return true;
    if (key.matches("up")) {
        area.moveLine(.up);
    } else if (key.matches("down")) {
        area.moveLine(.down);
    } else if (area.edit(key)) {
        area.goal = null;
    } else return false;
    area.scroll();
    return true;
}

/// Every key but up and down: they forget the goal column.
fn edit(area: *Textarea, key: tui.input.Key) bool {
    const text = area.value();
    const line = lineOf(text, area.cursor);
    if (key.printable()) |c| {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(c, &buffer) catch return true;
        // A word typed after a space or a line break is a new undo step.
        if (c != ' ' and area.cursor > 0 and isSpace(text[area.cursor - 1])) {
            area.last_edit = .none;
        }
        area.insertAs(buffer[0..len], .typing) catch {};
    } else if (key.matches("enter") or key.matches("ctrl+j")) {
        area.insertAs("\n", .typing) catch {};
    } else if (key.matches("ctrl+z")) {
        _ = area.undo();
    } else if (key.matches("ctrl+y") or key.matches("ctrl+Z")) {
        // The decoder reports ctrl+shift+z as ctrl+Z.
        _ = area.redo();
    } else if (key.matches("left") or key.matches("ctrl+b")) {
        area.cursor = previousBoundary(text, area.cursor);
    } else if (key.matches("right") or key.matches("ctrl+f")) {
        area.cursor = nextBoundary(text, area.cursor);
    } else if (key.matches("alt+left") or key.matches("alt+b")) {
        area.cursor = wordStart(text, area.cursor);
    } else if (key.matches("alt+right") or key.matches("alt+f")) {
        area.cursor = wordEnd(text, area.cursor);
    } else if (key.matches("home") or key.matches("ctrl+a")) {
        area.cursor = line.start;
    } else if (key.matches("end") or key.matches("ctrl+e")) {
        area.cursor = line.end;
    } else if (key.matches("backspace")) {
        area.erase(previousBoundary(text, area.cursor), area.cursor, .erasing);
    } else if (key.matches("delete")) {
        area.erase(area.cursor, nextBoundary(text, area.cursor), .erasing);
    } else if (key.matches("ctrl+w") or key.matches("alt+backspace")) {
        area.erase(wordStart(text, area.cursor), area.cursor, .other);
    } else if (key.matches("ctrl+u")) {
        area.erase(line.start, area.cursor, .other);
    } else if (key.matches("ctrl+k")) {
        area.erase(area.cursor, line.end, .other);
    } else return false;
    return true;
}

fn erase(area: *Textarea, from: usize, to: usize, kind: Edit) void {
    if (from < to) area.splice(from, to, "", kind) catch unreachable; // no byte more
}

const Direction = enum { up, down };

/// Moves to the row above or below, as near the goal column as that row allows. On the
/// first (last) row, up (down) goes to the start (end) of the text.
fn moveLine(area: *Textarea, direction: Direction) void {
    const text = area.value();
    var it = area.viewRows();
    var above: ?Row = null;
    const here = while (it.next()) |row| {
        if (row.has(area.cursor)) break row;
        above = row;
    } else return;
    const column = area.goal orelse tui.width.of(text[here.start..area.cursor]);
    area.goal = column;
    const target = switch (direction) {
        .up => above orelse {
            area.cursor = 0;
            return;
        },
        .down => it.next() orelse {
            area.cursor = text.len;
            return;
        },
    };
    var at = target.start + offsetAtColumn(text[target.start..target.end], column);
    // The end of a row that wraps is the start of the next: stay on this one.
    if (!target.last and at == target.end and at > target.start) {
        at = previousBoundary(text, at);
    }
    area.cursor = at;
}

/// Scrolls so the cursor's row is shown.
pub fn scroll(area: *Textarea) void {
    area.fitSearch();
    const height = area.rowLimit() orelse return;
    const row = area.cursorRow();
    if (row < area.offset) area.offset = row;
    if (row >= area.offset + height) area.offset = row + 1 - @max(height, 1);
}

/// The most rows shown; null before a resize, without a `height`.
fn rowLimit(area: *const Textarea) ?usize {
    const rows = area.terminal_height orelse return area.height;
    const bar: usize = if (!area.searching()) 0 else if (area.search.?.replacing) 2 else 1;
    return tui.layout.narrower(area.height, @max(rows -| bar, 1));
}

/// Gives the search bar the textarea's columns.
fn fitSearch(area: *Textarea) void {
    const search = &(area.search orelse return);
    const limit = area.columnLimit() orelse return;
    if (search.columns != limit) search.resize(limit);
}

/// One row of the view: a line, or with `width` the part of one that fits.
pub const Row = struct {
    start: usize,
    end: usize,
    /// It starts a line, so it shows the line's number.
    first: bool,
    /// It ends a line, so the cursor at its end is on it.
    last: bool,

    /// Whether the cursor at `index` is on this row.
    pub fn has(row: Row, index: usize) bool {
        return row.start <= index and (index < row.end or (index == row.end and row.last));
    }
};

/// The rows of the text, in order.
pub const Rows = struct {
    text: []const u8,
    columns: usize,
    index: usize = 0,
    done: bool = false,

    pub fn next(it: *Rows) ?Row {
        if (it.done) return null;
        const text = it.text;
        const start = it.index;
        const break_at = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const line_end = lineOf(text, start).end;
        const end = rowEnd(text[0..line_end], start, it.columns);
        const row: Row = .{
            .start = start,
            .end = end,
            .first = start == 0 or text[start - 1] == '\n',
            .last = end == line_end,
        };
        it.done = row.last and break_at == text.len;
        it.index = if (row.last) break_at + 1 else end;
        return row;
    }
};

/// The end of a row from `start`: up to the last space that fits in `columns`, or for a
/// word longer than that, as many characters as fit (at least one). A space at the edge
/// stays on the row, in the column kept for the cursor, unless it ends the line: the
/// cursor has no column after it then, so it goes to the next row.
fn rowEnd(line: []const u8, start: usize, columns: usize) usize {
    // Only a tab takes more columns than bytes: most lines need no measuring.
    const rest = line[start..];
    if (rest.len <= columns and std.mem.indexOfScalar(u8, rest, '\t') == null) return line.len;
    var it: tui.width.Iterator = .{ .bytes = line, .index = start };
    var used: usize = 0;
    var end = start;
    var after_space = start;
    while (it.next()) |cluster| {
        const space = cluster.bytes[0] == ' ';
        if (used + cluster.width > columns and end > start) {
            if (space) return if (it.index < line.len) it.index else end;
            return if (after_space > start) after_space else end;
        }
        used += cluster.width;
        end = it.index;
        if (space) after_space = end;
    }
    return end;
}

/// The rows of the text as the view shows them.
pub fn viewRows(area: *const Textarea) Rows {
    return .{ .text = area.value(), .columns = area.textColumns() };
}

/// The most columns a row takes; null before a resize, without a `width`.
fn columnLimit(area: *const Textarea) ?usize {
    return tui.layout.narrower(area.width, area.terminal_width);
}

/// The columns of the prompt, cut when it would leave the text too few.
fn promptColumns(area: *const Textarea) usize {
    const want = tui.width.of(area.prompt);
    return tui.layout.beside(want, area.columnLimit() orelse return want);
}

/// The columns a row has for text: those there are less the prompt, the line number, and a
/// column for the cursor at the end of a full row.
fn textColumns(area: *const Textarea) usize {
    const limit = area.columnLimit() orelse return std.math.maxInt(usize);
    return @max(limit -| area.promptColumns() -| area.gutter() -| 1, 1);
}

/// The columns the line numbers take, a space after them included; none where they would
/// take half of what the prompt leaves.
fn gutter(area: *const Textarea) usize {
    if (!area.line_numbers) return 0;
    var digits: usize = 1;
    var n = std.mem.count(u8, area.value(), "\n") + 1;
    while (n >= 10) : (n /= 10) digits += 1;
    const limit = area.columnLimit() orelse return digits + 1;
    return if (2 * (digits + 1) >= limit -| area.promptColumns()) 0 else digits + 1;
}

/// The row the cursor is on, from the first.
fn cursorRow(area: *const Textarea) usize {
    var it = area.viewRows();
    var index: usize = 0;
    while (it.next()) |row| : (index += 1) {
        if (row.has(area.cursor)) return index;
    }
    return index -| 1;
}

/// A place in the view: a row from the first shown, and a column.
pub const Position = struct { row: usize, column: usize };

/// Where the cursor is in the view, the prompt and line number counted.
pub fn cursorPosition(area: *const Textarea) Position {
    const text = area.value();
    var it = area.viewRows();
    var index: usize = 0;
    const start = while (it.next()) |row| : (index += 1) {
        if (row.has(area.cursor)) break row.start;
    } else 0;
    const before = tui.width.of(text[start..area.cursor]);
    return .{
        .row = index -| area.offset,
        .column = area.promptColumns() + area.gutter() + before,
    };
}

pub fn view(area: *const Textarea, w: *Writer) Writer.Error!void {
    return area.viewWith(w, null);
}

/// Styles parts of the text as drawn (`viewWith`): code by its syntax, say.
pub const Styler = struct {
    context: *const anyopaque,
    /// The style of the character at byte `at`, or null for the text's own.
    styleAt: *const fn (context: *const anyopaque, at: usize) ?tui.Style,
    /// Written before each row's prompt: the row's line, from 0, on its first row; null
    /// on the rows a line wraps onto and below the text. Its columns are not in `width`.
    writeGutter: ?*const fn (
        context: *const anyopaque,
        w: *Writer,
        line: ?usize,
    ) Writer.Error!void = null,
};

/// `view`, with the text in the styles `styler` gives it where it gives one; the
/// search's matches and the cursor are drawn over them.
pub fn viewWith(area: *const Textarea, w: *Writer, styler: ?Styler) Writer.Error!void {
    try area.writeText(w, styler);
    if (area.searching()) {
        try w.writeByte('\n');
        try area.search.?.view(w);
    }
}

fn writeText(area: *const Textarea, w: *Writer, styler: ?Styler) Writer.Error!void {
    const text = area.value();
    const last = if (area.rowLimit()) |height| area.offset + height else std.math.maxInt(usize);
    const line = lineOf(text, area.cursor);
    var it = area.viewRows();
    var index: usize = 0;
    var number: usize = 0;
    var shown: usize = 0;
    while (it.next()) |row| : (index += 1) {
        if (row.first) number += 1;
        if (index >= last) break;
        if (index < area.offset) continue;
        if (shown > 0) try w.writeByte('\n');
        shown += 1;
        const on_line = area.focused and row.start >= line.start and row.end <= line.end;
        try writeGutter(w, styler, if (row.first) number - 1 else null);
        try Input.writePrompt(w, area.prompt, area.styles.prompt, area.promptColumns());
        try area.writeNumber(w, if (row.first) number else null, on_line);
        if (text.len == 0) {
            try area.writePlaceholder(w);
        } else {
            if (!row.first) try tui.term.wrap_mark.start(w);
            try area.writeRow(w, row, on_line, styler);
            if (!row.last) try tui.term.wrap_mark.end(w, 0);
        }
    }
    const filler = area.end_of_buffer orelse return;
    if (area.height == null) return;
    const height = area.rowLimit().?;
    while (shown < height) : (shown += 1) {
        try w.writeByte('\n');
        try writeGutter(w, styler, null);
        try Input.writePrompt(w, area.prompt, area.styles.prompt, area.promptColumns());
        try area.writeNumber(w, null, false);
        try area.styles.end_of_buffer.paintCut(w, filler, area.textColumns());
    }
}

fn writeGutter(w: *Writer, styler: ?Styler, line: ?usize) Writer.Error!void {
    const s = styler orelse return;
    if (s.writeGutter) |write| try write(s.context, w, line);
}

/// Line `number` (from 1), right-aligned to the widest, when `line_numbers` is on;
/// blank for a row that continues a line (null).
fn writeNumber(
    area: *const Textarea,
    w: *Writer,
    number: ?usize,
    on_line: bool,
) Writer.Error!void {
    const columns = area.gutter();
    if (columns == 0) return;
    var buffer: [24]u8 = @splat(' ');
    const text = if (number) |n|
        std.fmt.bufPrint(&buffer, "{d: >[1]} ", .{ n, columns - 1 }) catch ""
    else
        buffer[0..@min(columns, buffer.len)];
    const style = (if (on_line) area.styles.cursor_line_number else null) orelse
        area.styles.line_number;
    try style.paint(w, text);
}

fn writePlaceholder(area: *const Textarea, w: *Writer) Writer.Error!void {
    const placeholder = area.placeholder[0..rowEnd(area.placeholder, 0, area.textColumns())];
    if (!area.focused) return area.styles.placeholder.paint(w, placeholder);
    const first = nextBoundary(placeholder, 0);
    try area.styles.cursor.paint(w, if (first == 0) " " else placeholder[0..first]);
    try area.styles.placeholder.paint(w, placeholder[first..]);
}

/// Writes `row`, with the cursor if it is on it; on the cursor's line, in
/// `cursor_line`'s style, to the full width when there is one.
fn writeRow(
    area: *const Textarea,
    w: *Writer,
    row: Row,
    on_line: bool,
    styler: ?Styler,
) Writer.Error!void {
    const text = area.value();
    const line_style = if (on_line) area.styles.cursor_line else null;
    const base = line_style orelse area.styles.text;
    var it: tui.width.Iterator = .{ .bytes = text[0..row.end], .index = row.start };
    var at = row.start;
    var used: usize = 0;
    while (it.next()) |cluster| : (at = it.index) {
        const on_cursor = area.focused and at == area.cursor;
        const style = if (on_cursor) area.styles.cursor else area.styleAt(at, styler, base);
        try style.paint(w, cluster.bytes);
        used += cluster.width;
    }
    if (area.focused and row.last and area.cursor == row.end) {
        try area.styles.cursor.paint(w, " ");
        used += 1;
    }
    if (line_style == null or area.width == null) return;
    const spaces: [64]u8 = @splat(' ');
    var left = (area.textColumns() + 1) -| used;
    while (left > 0) {
        const n = @min(left, spaces.len);
        try base.paint(w, spaces[0..n]);
        left -= n;
    }
}

/// The style of the character at `at`: a match's, else the styler's (on the line's
/// background), else `base`.
fn styleAt(area: *const Textarea, at: usize, styler: ?Styler, base: tui.Style) tui.Style {
    if (area.search) |*search| if (search.styleAt(0, at)) |style| return style;
    const s = styler orelse return base;
    var style = s.styleAt(s.context, at) orelse return base;
    if (style.bg == .default) style.bg = base.bg;
    return style;
}

/// Whether keys go to the search bar.
pub fn searching(area: *const Textarea) bool {
    return if (area.search) |*search| search.open else false;
}

/// The text searched: all of it, as one item.
pub fn searchItems(area: *const Textarea, items: anytype) Allocator.Error!void {
    try items.add(area.value());
}

/// Sends `key` to the open search bar, or opens it on ctrl+f or ctrl+r; returns whether
/// the key went to it.
fn searchKey(area: *Textarea, key: tui.input.Key) bool {
    if (area.searching()) {
        area.searchEvent(area.search.?.handleKey(key, area, .{ .at = area.cursor }));
        return true;
    }
    const replace = key.matches("ctrl+r");
    if (!area.searchable or !(replace or key.matches("ctrl+f"))) return false;
    if (area.search == null) {
        var search: Search = .init(area.gpa);
        search.stay_open = true;
        search.query.prompt = "find: ";
        if (area.theme) |theme| search.useTheme(theme);
        search.useMessages(area.messages);
        area.search = search;
    }
    if (replace) area.search.?.openReplace() else area.search.?.openFind();
    area.scroll();
    return true;
}

/// Moves to the current match, or replaces.
fn searchEvent(area: *Textarea, event: Search.Event) void {
    const search = &area.search.?;
    switch (event) {
        .moved => {
            // Not between the `\r` and `\n` of a line break.
            const start = search.currentMatch().?.start;
            area.cursor = @min(start, lineOf(area.value(), start).end);
        },
        .replace => {
            const at = search.current.?;
            if (!area.replaceRanges(search.matches.items[at .. at + 1])) return;
            if (search.go(.forward, .{ .at = area.cursor }) == .moved) {
                area.cursor = search.currentMatch().?.start;
            }
        },
        .replace_all => {
            _ = area.replaceRanges(search.matches.items);
        },
        .none, .closed => return,
    }
    area.goal = null;
    area.scroll();
}

/// Replaces `ranges` (in order, not overlapping) with the search's replacement, as one undo
/// step, the cursor after the last; returns false, changing nothing, when the text would
/// pass `char_limit` or there is no memory for it.
fn replaceRanges(area: *Textarea, ranges: []const Search.Match) bool {
    if (ranges.len == 0) return false;
    var with: std.ArrayList(u8) = .empty;
    defer with.deinit(area.gpa);
    var it: tui.width.Iterator = .init(area.search.?.replacement.value());
    while (it.next()) |cluster| {
        const bytes = sanitize(cluster) orelse continue;
        if (bytes[0] != '\n') with.appendSlice(area.gpa, bytes) catch return false;
    }
    if (area.char_limit) |limit| {
        var count = clusterCount(area.value()) + ranges.len * clusterCount(with.items);
        for (ranges) |r| count -= clusterCount(area.value()[r.start..r.end]);
        if (count > limit) return false;
    }
    // From the first range to the last, as it is to be.
    const start = ranges[0].start;
    const end = ranges[ranges.len - 1].end;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(area.gpa);
    var at = start;
    for (ranges) |r| {
        out.appendSlice(area.gpa, area.value()[at..r.start]) catch return false;
        out.appendSlice(area.gpa, with.items) catch return false;
        at = r.end;
    }
    area.splice(start, end, out.items, .other) catch return false;
    return true;
}

/// The bounds of the line holding `index`: its first byte and its `\n` or `\r\n` (or the end).
pub const Line = struct { start: usize, end: usize };

/// The line `index` is on.
pub fn lineOf(text: []const u8, index: usize) Line {
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..index], '\n')) |i| i + 1 else 0;
    const end = std.mem.indexOfScalarPos(u8, text, index, '\n') orelse text.len;
    const crlf = end < text.len and end > start and text[end - 1] == '\r';
    return .{ .start = start, .end = if (crlf) end - 1 else end };
}

/// The byte offset in `line` of the last cluster boundary at or before display `column`.
pub fn offsetAtColumn(line: []const u8, column: usize) usize {
    var it: tui.width.Iterator = .init(line);
    var used: usize = 0;
    var offset: usize = 0;
    while (it.next()) |cluster| {
        if (used + cluster.width > column) break;
        used += cluster.width;
        offset = it.index;
    }
    return offset;
}

/// The number of grapheme clusters in `text`, a line break being one.
pub fn clusterCount(text: []const u8) usize {
    var count: usize = 0;
    var it: tui.width.Iterator = .init(text);
    while (it.next()) |_| count += 1;
    return count - std.mem.count(u8, text, "\r\n");
}

/// The cluster boundary before `index`, or 0.
pub fn previousBoundary(text: []const u8, index: usize) usize {
    var it: tui.width.Iterator = .init(text);
    var last: usize = 0;
    while (it.index < index) {
        last = it.index;
        _ = it.next() orelse break;
    }
    return if (last > 0 and std.mem.startsWith(u8, text[last - 1 ..], "\r\n")) last - 1 else last;
}

/// The cluster boundary after `index`, or the end of `text`.
pub fn nextBoundary(text: []const u8, index: usize) usize {
    var it: tui.width.Iterator = .{ .bytes = text, .index = index };
    if (std.mem.startsWith(u8, text[index..], "\r\n")) return index + 2;
    _ = it.next();
    return it.index;
}

fn isSpace(c: u8) bool {
    return std.ascii.isWhitespace(c);
}

/// The start of the word before `index`: back over spaces, then over the word.
pub fn wordStart(text: []const u8, index: usize) usize {
    var i = index;
    while (i > 0 and isSpace(text[i - 1])) i -= 1;
    while (i > 0 and !isSpace(text[i - 1])) i -= 1;
    return i;
}

/// The end of the word after `index`: forward over spaces, then over the word.
pub fn wordEnd(text: []const u8, index: usize) usize {
    var i = index;
    while (i < text.len and isSpace(text[i])) i += 1;
    while (i < text.len and !isSpace(text[i])) i += 1;
    return i;
}

const testing = std.testing;
/// The rounds of the tests with random events.
const rounds = 40;
const Driver = tui.testing.Driver(Textarea);

fn startArea(d: *Driver, area: Textarea) !void {
    d.* = try .init(testing.allocator, area, .{});
}

fn finish(d: *Driver) void {
    d.deinit();
}

test "a text is kept as it can be typed" {
    var area: Textarea = .{ .gpa = testing.allocator };
    defer area.deinit();
    try area.setValue("a\tb\r\nc\x07\x1b[31md");
    try testing.expectEqualStrings("a\tb\r\ncd", area.value());
}

test "asked plainly: lines until an empty line twice" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("one\ntwo\n\n\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var area: Textarea = .{ .gpa = testing.allocator };
    defer area.deinit();
    try testing.expect(try area.askPlainly(&lines));
    try testing.expectEqual(Status.submitted, area.status);
    try testing.expectEqualStrings("one\ntwo", area.value());
}

test "typing lines and submitting with ctrl+d" {
    var d: Driver = undefined;
    try startArea(&d, .{ .gpa = testing.allocator, .prompt = "| " });
    defer finish(&d);
    try d.typeText("one");
    try d.press("enter");
    try d.typeText("two");
    try d.expectFrame("| one\n| two ");
    try d.press("ctrl+d");
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqualStrings("one\ntwo", d.model().value());
}

test "up and down keep the column" {
    var d: Driver = undefined;
    try startArea(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.typeText("long line\nab\nanother");
    try d.press("left"); // column 6 of "another"
    try d.press("up");
    try testing.expectEqual(12, d.model().cursor); // the end of "ab"
    try d.press("up");
    try testing.expectEqual(6, d.model().cursor); // column 6 again
    try d.press("up");
    try testing.expectEqual(0, d.model().cursor);
    try d.press("down");
    try d.press("down");
    try d.press("down");
    try testing.expectEqual(d.model().value().len, d.model().cursor);
}

test "home, end, and erasing within a line" {
    var d: Driver = undefined;
    try startArea(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.typeText("first\nsecond line");
    try d.press("home");
    try testing.expectEqual(6, d.model().cursor);
    try d.press("backspace"); // joins the lines
    try testing.expectEqualStrings("firstsecond line", d.model().value());
    try d.press("ctrl+k");
    try testing.expectEqualStrings("first", d.model().value());
    try d.press("ctrl+w");
    try testing.expectEqualStrings("", d.model().value());
}

test "a paste keeps line breaks and normalizes them" {
    var d: Driver = undefined;
    try startArea(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.paste("a\r\nb\rc\td");
    try testing.expectEqualStrings("a\nb\nc\td", d.model().value());
}

test "height scrolls to the cursor's line" {
    var d: Driver = undefined;
    try startArea(&d, .{ .gpa = testing.allocator, .prompt = "", .height = 2 });
    defer finish(&d);
    try d.typeText("1\n2\n3");
    try d.expectFrame("2\n3 ");
    try d.press("up");
    try d.press("up");
    try d.expectFrame("1 \n2");
    try d.press("down");
    try d.press("down");
    try d.expectFrame("2\n3 ");
}

test "placeholder, char_limit, and esc" {
    var d: Driver = undefined;
    try startArea(&d, .{
        .gpa = testing.allocator,
        .prompt = "",
        .placeholder = "Write",
        .char_limit = 4,
    });
    defer finish(&d);
    try d.expectFrame("Write");
    try d.typeText("ab");
    try d.press("enter");
    try d.typeText("cd");
    try testing.expectEqualStrings("ab\nc", d.model().value());
    try d.press("esc");
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "the cursor at the end of a line is a reversed space" {
    var buffer: [128]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var area: Textarea = .{ .gpa = testing.allocator, .styles = .{ .prompt = .{} } };
    defer area.deinit();
    try area.setValue("x\ny");
    area.cursor = 1;
    try area.view(&w);
    try testing.expectEqualStrings("┃ x\x1b[7m \x1b[0m\n┃ y", w.buffered());
}

test lineOf {
    try testing.expectEqual(Line{ .start = 0, .end = 2 }, lineOf("ab\ncd", 1));
    try testing.expectEqual(Line{ .start = 3, .end = 5 }, lineOf("ab\ncd", 3));
    try testing.expectEqual(Line{ .start = 3, .end = 3 }, lineOf("ab\n", 3));
}

test offsetAtColumn {
    try testing.expectEqual(2, offsetAtColumn("abc", 2));
    try testing.expectEqual(3, offsetAtColumn("abc", 9));
    try testing.expectEqual(1, offsetAtColumn("a中b", 2)); // the wide char does not fit
    try testing.expectEqual(4, offsetAtColumn("a中b", 3));
}

test "line numbers line up" {
    var area: Textarea = .{
        .gpa = testing.allocator,
        .prompt = "",
        .line_numbers = true,
        .focused = false,
        .styles = .{ .line_number = .{}, .prompt = .{} },
    };
    defer area.deinit();
    try area.insert("a\nb\nc\nd\ne\nf\ng\nh\ni\nj");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try area.view(&out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), " 1 a\n 2 b"));
    try testing.expect(std.mem.endsWith(u8, out.written(), "10 j"));
}

test "width wraps long lines; up and down move by rows" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .prompt = "> ",
        .width = 6,
        .styles = .{ .cursor = .{}, .prompt = .{} },
    }, .{});
    defer finish(&d);
    // Six columns: the prompt, three characters, and one for the cursor.
    try d.typeText("abcdefg");
    try d.press("enter");
    try d.typeText("hi");
    try d.expectFrame("> abc\n> def\n> g\n> hi ");
    try testing.expectEqual(Position{ .row = 3, .column = 4 }, d.model().cursorPosition());
    try d.press("up");
    try testing.expectEqual(Position{ .row = 2, .column = 3 }, d.model().cursorPosition());
    try d.press("up");
    try d.press("left");
    try testing.expectEqual(4, d.model().cursor);
    try d.press("down");
    try testing.expectEqual(7, d.model().cursor);
}

test "width wraps between words, and cuts a longer word" {
    var area: Textarea = .{
        .gpa = testing.allocator,
        .prompt = "> ",
        .width = 7,
        .focused = false,
        .styles = .{ .prompt = .{} },
    };
    defer area.deinit();
    // Seven columns: the prompt, four characters, and one for the cursor.
    try area.setValue("ab cd ef abcdefg");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try area.view(&out.writer);
    // The rows a line is broken into are marked, for copying it whole.
    var plain: Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    try tui.ansi.strip(&plain.writer, out.written());
    try testing.expectEqualStrings("> ab \n> cd \n> ef \n> abcd\n> efg", plain.written());
}

test "max_lines stops the text at a line break past it" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .max_lines = 2,
    }, .{});
    defer finish(&d);
    try d.paste("a\nb\nc");
    try testing.expectEqualStrings("a\nb", d.model().value());
    try d.press("enter");
    try d.typeText("x");
    try testing.expectEqualStrings("a\nbx", d.model().value());
}

test "end_of_buffer fills the rows to height; the cursor's line has its own styles" {
    var area: Textarea = .{
        .gpa = testing.allocator,
        .prompt = "|",
        .height = 3,
        .line_numbers = true,
        .end_of_buffer = "~",
        .styles = .{
            .prompt = .{},
            .cursor = .{},
            .line_number = .{},
            .end_of_buffer = .{},
            .cursor_line = .{ .bold = true },
            .cursor_line_number = .{ .italic = true },
        },
    };
    defer area.deinit();
    try area.setValue("a\nb");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try area.view(&out.writer);
    try testing.expectEqualStrings(
        "|1 a\n|\x1b[3m2 \x1b[0m\x1b[1mb\x1b[0m \n|  ~",
        out.written(),
    );
}

test "undo and redo across lines, a word at a time, cursor included" {
    var d: Driver = try .init(testing.allocator, .{ .gpa = testing.allocator }, .{});
    defer finish(&d);
    try d.typeText("one two");
    try d.press("enter");
    try d.typeText("three");
    try d.press("ctrl+z");
    try testing.expectEqualStrings("one two\n", d.model().value());
    try testing.expectEqual(8, d.model().cursor);
    try d.press("ctrl+z");
    try testing.expectEqualStrings("one ", d.model().value());
    try d.press("ctrl+y");
    try d.press("ctrl+Z"); // ctrl+shift+z
    try testing.expectEqualStrings("one two\nthree", d.model().value());
    try testing.expectEqual(13, d.model().cursor);
    try testing.expect(!d.model().redo());
}

test "a multi-line paste, a ctrl+u, and a run of backspaces are one step each" {
    var d: Driver = try .init(testing.allocator, .{ .gpa = testing.allocator }, .{});
    defer finish(&d);
    try d.paste("first\nsecond line");
    try d.press("ctrl+u");
    try testing.expectEqualStrings("first\n", d.model().value());
    try d.press("backspace");
    try d.press("backspace");
    try testing.expectEqualStrings("firs", d.model().value());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("first\n", d.model().value());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("first\nsecond line", d.model().value());
    try testing.expectEqual(17, d.model().cursor);
    try d.press("ctrl+z");
    try testing.expectEqualStrings("", d.model().value());
    try d.typeText("x");
    try testing.expect(!d.model().redo());
}

test "undo_limit bounds the textarea's history" {
    var area: Textarea = .{ .gpa = testing.allocator, .undo_limit = 1 };
    defer area.deinit();
    try area.setValue("a\nb");
    try area.setValue("c");
    try testing.expect(area.undo());
    try testing.expect(!area.undo());
    try testing.expectEqualStrings("a\nb", area.value());
}

test "a text of \\r\\n is edited as one of \\n is, and drawn the same" {
    const text = "\tone two\r\n\r\nthree\tfour and more\r\n";
    try testing.expectEqual(4, clusterCount("a\r\n\tb"));
    const names = [_][]const u8{
        "x",      "space",  "enter",    "backspace", "delete", "left", "right",
        "up",     "down",   "alt+left", "alt+right", "home",   "end",  "ctrl+w",
        "ctrl+u", "ctrl+k", "ctrl+z",   "ctrl+y",
    };
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..rounds) |_| {
        var areas: [2]Textarea = undefined;
        for (&areas, [_]bool{ false, true }) |*area, crlf| {
            area.* = .{ .gpa = testing.allocator, .width = 12, .height = 4 };
            const plain = try std.mem.replaceOwned(u8, testing.allocator, text, "\r", "");
            defer testing.allocator.free(plain);
            try area.setValue(if (crlf) text else plain);
            area.undo_limit = 5;
        }
        defer for (&areas) |*area| area.deinit();
        try testing.expectEqualStrings(text, areas[1].value());
        for (0..60) |_| {
            const key: tui.input.Key = try .parse(names[random.uintLessThan(usize, names.len)]);
            const paste = random.uintLessThan(u8, 10) == 0;
            var frames: [2]std.Io.Writer.Allocating = undefined;
            for (&frames, &areas) |*frame, *area| {
                if (paste) try area.insert("p\nq\r\nr\r") else _ = area.handleKey(key);
                frame.* = .init(testing.allocator);
                try area.view(&frame.writer);
            }
            defer for (&frames) |*frame| frame.deinit();
            try testing.expectEqualStrings(frames[0].written(), frames[1].written());
            if (std.mem.indexOfScalar(u8, areas[1].value(), '\n') == null) break; // `\n` next
            const size = std.mem.replacementSize(u8, areas[0].value(), "\n", "\r\n");
            const expected = try testing.allocator.alloc(u8, size);
            defer testing.allocator.free(expected);
            _ = std.mem.replace(u8, areas[0].value(), "\n", "\r\n", expected);
            try testing.expectEqualStrings(expected, areas[1].value());
        }
    }
}

test "undo and redo give the texts and cursors that whole copies would" {
    const gpa = testing.allocator;
    const Copy = struct { text: []const u8, cursor: usize };
    const keys = [_][]const u8{
        "a",      "b",      "a",         "space",  "enter",  "backspace", "backspace",
        "delete", "delete", "ctrl+w",    "ctrl+u", "left",   "right",     "ctrl+k",
        "home",   "end",    "alt+right",
        "é",
        "up",     "ctrl+z", "ctrl+z",    "ctrl+z", "ctrl+y", "ctrl+y",
    };
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..rounds) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var done: std.ArrayList(Copy) = .empty;
        var undone: std.ArrayList(Copy) = .empty;
        var last: Edit = .none;
        var last_end: usize = 0;
        var area: Textarea = .{ .gpa = gpa, .undo_limit = random.intRangeAtMost(usize, 0, 9) };
        defer area.deinit();
        for (0..200) |_| {
            const now: Copy = .{
                .text = try arena.allocator().dupe(u8, area.value()),
                .cursor = area.cursor,
            };
            var kind: Edit = .other;
            var way: ?*std.ArrayList(Copy) = null;
            var records = true;
            switch (random.uintLessThan(u8, 24)) {
                0 => try area.setValue(if (random.boolean()) "one\ttwo\r\nthree" else ""),
                1 => try area.insert("x\r\n\x07y\tz"),
                2 => {
                    var search: Search = .init(gpa);
                    defer search.deinit();
                    try search.replacement.setValue(if (random.boolean()) "long" else "");
                    area.search = search;
                    defer area.search = null;
                    var found: std.ArrayList(Search.Match) = .empty;
                    var at: usize = 0;
                    while (std.mem.indexOfScalarPos(u8, now.text, at, 'a')) |i| : (at = i + 1) {
                        const match: Search.Match = .{ .item = 0, .start = i, .end = i + 1 };
                        try found.append(arena.allocator(), match);
                    }
                    records = area.replaceRanges(found.items);
                },
                else => {
                    const name = keys[random.uintLessThan(usize, keys.len)];
                    const key: tui.input.Key = try .parse(name);
                    try testing.expect(area.handleKey(key));
                    if (std.mem.eql(u8, name, "ctrl+z")) way = &done;
                    if (std.mem.eql(u8, name, "ctrl+y")) way = &undone;
                    records = !std.mem.eql(u8, now.text, area.value());
                    if (key.printable() != null or key.matches("enter")) kind = .typing;
                    if (key.matches("backspace") or key.matches("delete")) kind = .erasing;
                    if (key.printable()) |c| if (c != ' ' and now.cursor > 0 and
                        isSpace(now.text[now.cursor - 1]))
                    {
                        last = .none;
                    };
                },
            }
            if (way) |from| {
                const copy = from.pop();
                try testing.expectEqualStrings((copy orelse now).text, area.value());
                try testing.expectEqual((copy orelse now).cursor, area.cursor);
                if (copy == null) continue;
                const to = if (from == &done) &undone else &done;
                try to.append(arena.allocator(), now);
                last = .none;
            } else if (records) {
                const joins = kind != .other and kind == last and now.cursor == last_end;
                last = kind;
                last_end = area.cursor;
                if (joins or area.undo_limit == 0) continue;
                undone.clearRetainingCapacity();
                try done.append(arena.allocator(), now);
                if (done.items.len > area.undo_limit) _ = done.orderedRemove(0);
            }
        }
    }
}

test "a step holds what it took out, not the text; a text changed without it has none" {
    var area: Textarea = .{ .gpa = testing.allocator };
    defer area.deinit();
    try area.setValue(&@as([10_000]u8, @splat('a')));
    for (0..50) |_| {
        try area.insert(" pasted");
        _ = area.handleKey(try .parse("ctrl+w"));
        try area.insert("b c ");
    }
    var held: usize = 0;
    for (area.history.done.items(.value)) |step| held += step.text.len;
    try testing.expect(held < 11_000);
    area.text.shrinkRetainingCapacity(3);
    area.cursor = 0;
    try testing.expect(!area.undo());
    try testing.expectEqualStrings("aaa", area.value());
}

test "searchable: ctrl+f finds from the cursor, ctrl+r replaces, one undo step each" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .searchable = true,
    }, .{});
    defer finish(&d);
    try d.paste("one two\ntwo three two");
    d.model().cursor = 0;
    try d.press("ctrl+f");
    try d.typeText("two");
    try testing.expectEqual(4, d.model().cursor);
    try d.expectFrameContains("find: two  1/3");
    try d.press("enter"); // the next match, the bar still open
    try testing.expectEqual(8, d.model().cursor);
    try d.press("ctrl+p");
    try testing.expectEqual(4, d.model().cursor);
    try d.press("esc"); // closes the bar, not the textarea
    try testing.expect(!d.done());
    try testing.expect(!d.model().searching());
    try d.press("ctrl+r");
    try d.typeText("two");
    try d.press("tab");
    try d.typeText("2");
    try d.press("enter");
    try testing.expectEqualStrings("one 2\ntwo three two", d.model().value());
    try testing.expectEqual(6, d.model().cursor); // on the next match
    try d.press("alt+a");
    try d.expectFrameContains("Replace 2 matches? (y/n)");
    try d.press("y");
    try testing.expectEqualStrings("one 2\n2 three 2", d.model().value());
    try d.press("esc");
    try d.press("ctrl+z");
    try testing.expectEqualStrings("one 2\ntwo three two", d.model().value());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("one two\ntwo three two", d.model().value());
}

test "a text the program changes under the open search bar is searched again" {
    var area: Textarea = .{ .gpa = testing.allocator, .searchable = true };
    defer area.deinit();
    try area.setValue("one two\ntwo");
    area.cursor = 0;
    for ([_][]const u8{ "ctrl+r", "t", "w", "o", "enter" }) |key| {
        _ = area.handleKey(try .parse(key));
    }
    try area.setValue("two");
    _ = area.handleKey(try .parse("enter")); // to the match
    _ = area.handleKey(try .parse("enter")); // replaced with nothing
    try testing.expectEqualStrings("", area.value());
    try testing.expect(area.undo());
    try testing.expectEqual(1, area.search.?.matches.items.len);
}

test "without searchable, ctrl+f still moves right" {
    var area: Textarea = .{ .gpa = testing.allocator };
    defer area.deinit();
    try area.setValue("ab");
    area.cursor = 0;
    try testing.expect(area.handleKey(try .parse("ctrl+f")));
    try testing.expectEqual(1, area.cursor);
    try testing.expect(area.search == null);
}

test "without a width, lines wrap at the terminal's, the prompt and numbers giving way" {
    var d: Driver = undefined;
    try startArea(&d, .{
        .gpa = testing.allocator,
        .prompt = "| ",
        .line_numbers = true,
        .styles = .{ .prompt = .{}, .cursor = .{}, .line_number = .{} },
    });
    defer d.deinit();
    try d.resize(.{ .width = 12, .height = 8 });
    try d.typeText("one two three");
    try d.expectFrame("| 1 one two \n|   three ");
    try testing.expectEqual(Position{ .row = 1, .column = 9 }, d.model().cursorPosition());
    // Too narrow for the numbers.
    d.model().prompt = "a long prompt ";
    try d.resize(.{ .width = 8, .height = 8 });
    try d.expectFrame("a loone \na lotwo \na lothr\na loee ");
    try testing.expectEqual(Position{ .row = 3, .column = 6 }, d.model().cursorPosition());
}

test "a row with no more bytes than columns fits, but for a tab" {
    for ([_][]const u8{
        "a",
        "é",
        "\u{a9}\u{fe0f}",
        "a\u{fe0f}",
        "日",
        "👨\u{200d}👩",
        "🇩🇪",
        "\u{ad}",
        "\xff",
        "\x07",
        "\u{1100}\u{1160}",
    }) |cluster| {
        try testing.expect(tui.width.of(cluster) <= cluster.len);
        try testing.expectEqual(cluster.len, rowEnd(cluster, 0, cluster.len));
    }
    try testing.expectEqual(1, rowEnd("\t\t", 0, 4));
}

test "a space at the edge that ends the line goes to the next row, with the cursor" {
    var d: Driver = undefined;
    try startArea(&d, .{
        .gpa = testing.allocator,
        .prompt = "",
        .styles = .{ .cursor = .{} },
    });
    defer d.deinit();
    try d.resize(.{ .width = 5, .height = 8 });
    try d.typeText("abcd ");
    try d.expectFrame("abcd\n  ");
    try testing.expectEqual(Position{ .row = 1, .column = 1 }, d.model().cursorPosition());
    try d.typeText("e");
    try d.expectFrame("abcd \ne ");
}

test "a text taller than the terminal scrolls to the cursor" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .prompt = "",
    }, .{ .program = .{ .size = .{ .width = 10, .height = 3 } } });
    defer d.deinit();
    for (0..5) |i| {
        if (i > 0) try d.press("enter");
        try d.typeText(&.{'a' + @as(u8, @intCast(i))});
    }
    try d.expectFrame("c\nd\ne ");
    try testing.expectEqual(2, d.model().cursorPosition().row);
}
