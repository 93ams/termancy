//! The line editor `cli.repl` reads with at a terminal, with readline's keys: left and
//! right (ctrl+b, ctrl+f), alt+b and alt+f by words, home and end (ctrl+a, ctrl+e),
//! backspace and delete. Up and down (ctrl+p, ctrl+n) walk the history, keeping the line
//! being typed.
//!
//! Ctrl+w kills the word before the cursor, alt+d the word after it, ctrl+u and ctrl+k the
//! line before and after it: killed text goes on a kill ring (kills in a row join into
//! one), ctrl+y yanks the newest back, and alt+y right after a yank swaps it for the one
//! before. Ctrl+_ (also ctrl+/, which most terminals send as the same key) undoes the last
//! edit; typed text is undone a word at a time, as readline does. Tab completes the
//! word before the cursor: one match is filled in, several fill in what they share and are
//! listed. Enter submits; ctrl+d on an empty line ends the input; ctrl+c drops the line.
//!
//! Ctrl+r searches the history backwards as readline does: typing narrows the search,
//! ctrl+r again finds the next older match, enter submits it, esc or ctrl+g puts the line
//! back, and any other key keeps the match and edits it. Alt+enter puts a line break in the
//! line, as enter does when `continues` says the line is not finished; ctrl+j submits (a
//! line typed while the terminal was not raw ends in LF, which reads as ctrl+j). `hint`
//! suggests the rest of the line, drawn dimmed after the cursor; right or end (ctrl+f,
//! ctrl+e) at the end of the line takes it. A line wider than the terminal wraps, and is
//! redrawn from its first row, also after the terminal was resized; of one taller than the
//! terminal, the rows around the cursor show until it is submitted.
//!
//! With `vi` set, vi's keys: the line starts in insert mode, where readline's keys work;
//! esc goes to normal mode, which moves with h l w b e W B E 0 $ and f t F T (a character),
//! edits with x D C p P, d and c before a motion (dw, cw, d$, df,, ...) or doubled (dd,
//! cc), goes back to insert with i a I A, undoes with u, repeats the last change with `.`,
//! and walks the history with k and j. The cursor is a bar in insert mode and a block in
//! normal mode (`DECSCUSR`), and is put back to the terminal's own when the line ends.
//!
//! `key` edits; `draw` shows the line; `readLine` runs both on a terminal in raw mode.

const std = @import("std");
const term = @import("term");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Key = term.input.Key;

const LineEditor = @This();

gpa: Allocator,
/// Earlier lines, oldest first.
history: []const []const u8 = &.{},
line: std.ArrayList(u8) = .empty,
/// A byte offset into `line`, at the start of a character.
cursor: usize = 0,
/// The history entry shown, while walking the history.
browsing: ?usize = null,
/// The line being typed when the walk began, shown again after the newest entry.
draft: std.ArrayList(u8) = .empty,
/// Keys read but not yet applied: typed ahead of the next line, or pasted with it.
decoder: ?term.input.Decoder = null,
/// Whether the line typed so far goes on: enter then breaks the line instead of submitting
/// it. Null submits every line.
continues: ?*const fn (line: []const u8) bool = null,
/// Written before each line after the first, where `continues` or alt+enter broke it.
continuation: []const u8 = "... ",
/// The rest of the line to suggest, while the cursor is at its end: drawn dimmed, taken
/// by right or end. Null suggests nothing; `historyHint` suggests from the history.
hint: ?*const fn (e: *const LineEditor) ?[]const u8 = null,
/// The terminal's width, for wrapping a long line; 0 when unknown (nothing wraps).
/// `readLine` reads it before each draw.
columns: usize = 0,
/// The terminal's height, which a line is cut to; 0 when unknown (nothing is cut). Read
/// with `columns`.
rows: usize = 0,
/// Whether the terminal rewraps lines when its width changes (`Capability.reflows`).
reflows: bool = true,
/// What the last draw left on the screen, which the next goes up over.
drawn: Drawn = .{},
/// A reverse search (ctrl+r), while one runs.
search: ?Search = null,
/// What a reverse search looks for.
query: std.ArrayList(u8) = .empty,
/// The line and cursor before the search began, put back when it is canceled.
saved: std.ArrayList(u8) = .empty,
/// Killed text, oldest first: ctrl+y yanks the newest. Kept from line to line.
kills: std.ArrayList([]u8) = .empty,
/// The line before each edit, oldest first, for ctrl+_.
undos: std.ArrayList(Snapshot) = .empty,
/// What the last key did: kills in a row join, alt+y follows a yank, typing groups.
last: Last = .other,
/// Where the last yank put its text, and the kill it was, for alt+y.
yanked: struct { start: usize = 0, end: usize = 0, index: usize = 0 } = .{},
/// Vi's keys, and where they are; null for readline's alone.
vi: ?Vi = null,

/// What a draw left on the screen.
pub const Drawn = struct {
    /// `columns` then.
    columns: usize = 0,
    /// The row of the cursor, counted from the first one drawn.
    row: usize = 0,
    /// The lines from the first row to the cursor's, as broken by the draw and not by the
    /// terminal, and the columns each takes: in the cursor's, those up to the character
    /// under it. shortcut: lines past the first 256 count as a row each; enough while `rows`
    /// keeps a draw to the terminal's height.
    lines: usize = 0,
    widths: [256]u16 = undefined,

    /// `row`, once the terminal is `columns` wide and has rewrapped the lines.
    fn rowAt(d: *const Drawn, columns: usize) usize {
        if (columns == 0 or columns == d.columns) return d.row;
        var rows: usize = 0;
        for (0..d.lines) |i| {
            const width: usize = if (i < d.widths.len) d.widths[i] else 1;
            rows += @max((width + columns - 1) / columns, 1);
        }
        return rows -| 1;
    }
};

/// Vi's state: the mode, a command waiting for more keys, the last change for `.`.
pub const Vi = struct {
    mode: enum { insert, normal } = .insert,
    /// `d` or `c` waiting for a motion.
    operator: ?u8 = null,
    /// `f`, `t`, `F`, or `T` waiting for its character.
    find: ?u8 = null,
    /// The keys of the last change, which `.` types again.
    change: std.ArrayList(Key) = .empty,
    /// The keys of the change being made, while one is.
    recording: ?std.ArrayList(Key) = null,
    /// `.` is typing `change`.
    replaying: bool = false,

    fn deinit(v: *Vi, gpa: Allocator) void {
        v.change.deinit(gpa);
        if (v.recording) |*r| r.deinit(gpa);
    }
};

/// What a key did.
pub const Outcome = enum { editing, submitted, ended, canceled, complete };

/// The line and cursor before an edit.
pub const Snapshot = struct { text: []u8, cursor: usize };

/// What a key did, as far as the next key cares.
pub const Last = enum { other, typing, kill, yank };

/// The most kills kept; older ones are dropped.
pub const max_kills = 16;
/// The most edits that can be undone.
pub const max_undos = 100;

pub const Search = struct {
    /// The history entry the query was found in; null before it is found.
    found: ?usize = null,
    /// No entry (older than the one found) holds the query.
    failed: bool = false,
    /// The cursor when the search began.
    cursor: usize,
};

pub fn deinit(e: *LineEditor) void {
    e.line.deinit(e.gpa);
    e.draft.deinit(e.gpa);
    e.query.deinit(e.gpa);
    e.saved.deinit(e.gpa);
    for (e.kills.items) |text| e.gpa.free(text);
    e.kills.deinit(e.gpa);
    e.forgetUndos();
    e.undos.deinit(e.gpa);
    if (e.vi) |*v| v.deinit(e.gpa);
    if (e.decoder) |*d| d.deinit();
}

/// Drops the edits to undo, as a new line starts.
fn forgetUndos(e: *LineEditor) void {
    for (e.undos.items) |snapshot| e.gpa.free(snapshot.text);
    e.undos.clearRetainingCapacity();
}

/// Applies `k`. `.complete` asks the caller for the completions of `beforeCursor` (see
/// `complete`).
pub fn key(e: *LineEditor, k: Key) Allocator.Error!Outcome {
    const last = e.last;
    e.last = .other;
    if (e.search != null) if (try e.searchKey(k)) |outcome| return outcome;
    if (e.vi != null) if (try e.viKey(k)) |outcome| return outcome;
    if (k.code == .enter and k.mods.alt) {
        try e.typeChar('\n', last);
        return .editing;
    }
    if (k.mods.alt and !k.mods.ctrl and !k.mods.super) switch (k.code) {
        .char => |c| switch (c) {
            'b' => e.cursor = e.wordStart(),
            'f' => e.cursor = e.wordEnd(),
            'd' => try e.kill(e.cursor, e.wordEnd(), last),
            'y' => if (last == .yank) try e.yankPop(),
            else => {},
        },
        else => {},
    };
    if (k.mods.alt or k.mods.super) return .editing;
    if (e.currentHint()) |rest| if (takesHint(k)) {
        try e.remember();
        try e.line.appendSlice(e.gpa, rest);
        e.cursor = e.line.items.len;
        return .editing;
    };
    switch (k.code) {
        .enter => {
            const f = e.continues orelse return .submitted;
            if (!f(e.line.items)) return .submitted;
            e.cursor = e.line.items.len;
            try e.typeChar('\n', last);
        },
        .tab => return .complete,
        .backspace => try e.edit(e.previous(e.cursor), e.cursor),
        .delete => try e.edit(e.cursor, e.following(e.cursor)),
        .left => e.cursor = e.previous(e.cursor),
        .right => e.cursor = e.following(e.cursor),
        .home => e.cursor = 0,
        .end => e.cursor = e.line.items.len,
        .up => try e.walk(.older),
        .down => try e.walk(.newer),
        .char => |c| if (k.mods.ctrl) switch (c) {
            'a' => e.cursor = 0,
            'e' => e.cursor = e.line.items.len,
            'b' => e.cursor = e.previous(e.cursor),
            'f' => e.cursor = e.following(e.cursor),
            'p' => try e.walk(.older),
            'n' => try e.walk(.newer),
            'k' => try e.kill(e.cursor, e.line.items.len, last),
            'u' => try e.kill(0, e.cursor, last),
            'w' => try e.kill(e.wordStart(), e.cursor, last),
            'y' => try e.yank(),
            '_', '/' => try e.undo(),
            'r' => try e.startSearch(),
            'c' => return .canceled,
            // A line typed while the terminal was not raw ends in LF, which reads as ctrl+j.
            'j' => return .submitted,
            'd' => if (e.line.items.len == 0) return .ended else {
                try e.edit(e.cursor, e.following(e.cursor));
            },
            else => {},
        } else try e.typeChar(c, last),
        else => {},
    }
    return .editing;
}

/// Inserts `c` as typed: undone with the rest of its word.
fn typeChar(e: *LineEditor, c: u21, last: Last) Allocator.Error!void {
    const word_starts = c != ' ' and e.cursor > 0 and e.line.items[e.cursor - 1] == ' ';
    if (last != .typing or word_starts or c == '\n') try e.remember();
    try e.insert(c);
    e.last = .typing;
}

/// Records the line before an edit, for `undo`.
fn remember(e: *LineEditor) Allocator.Error!void {
    if (e.undos.items.len == max_undos) e.gpa.free(e.undos.orderedRemove(0).text);
    try e.undos.ensureUnusedCapacity(e.gpa, 1);
    const text = try e.gpa.dupe(u8, e.line.items);
    e.undos.appendAssumeCapacity(.{ .text = text, .cursor = e.cursor });
}

/// Puts back the line before the last edit.
pub fn undo(e: *LineEditor) Allocator.Error!void {
    const snapshot = e.undos.pop() orelse return;
    defer e.gpa.free(snapshot.text);
    e.line.clearRetainingCapacity();
    try e.line.appendSlice(e.gpa, snapshot.text);
    e.cursor = snapshot.cursor;
}

/// Deletes `start..end`, as one edit to undo.
fn edit(e: *LineEditor, start: usize, end: usize) Allocator.Error!void {
    if (start == end) return;
    try e.remember();
    e.cut(start, end);
}

/// Cuts `start..end` onto the kill ring: joined to the newest kill after another kill, in
/// front of it when `start..end` was before the cursor.
fn kill(e: *LineEditor, start: usize, end: usize, last: Last) Allocator.Error!void {
    e.last = .kill;
    if (start == end) return;
    try e.remember();
    const text = e.line.items[start..end];
    if (last == .kill and e.kills.items.len > 0) {
        const newest = &e.kills.items[e.kills.items.len - 1];
        const parts: [2][]const u8 = if (end <= e.cursor and start < e.cursor)
            .{ text, newest.* }
        else
            .{ newest.*, text };
        const joined = try std.mem.concat(e.gpa, u8, &parts);
        e.gpa.free(newest.*);
        newest.* = joined;
    } else {
        try e.kills.ensureUnusedCapacity(e.gpa, 1);
        const copy = try e.gpa.dupe(u8, text);
        if (e.kills.items.len == max_kills) e.gpa.free(e.kills.orderedRemove(0));
        e.kills.appendAssumeCapacity(copy);
    }
    e.cut(start, end);
}

/// Puts the newest kill in at the cursor.
fn yank(e: *LineEditor) Allocator.Error!void {
    const count = e.kills.items.len;
    if (count == 0) return;
    try e.remember();
    try e.putKill(e.cursor, e.cursor, count - 1);
}

/// Swaps the text the last yank put in for the kill before it.
fn yankPop(e: *LineEditor) Allocator.Error!void {
    const count = e.kills.items.len;
    try e.putKill(e.yanked.start, e.yanked.end, (e.yanked.index + count - 1) % count);
}

fn putKill(e: *LineEditor, start: usize, end: usize, index: usize) Allocator.Error!void {
    const text = e.kills.items[index];
    try e.line.replaceRange(e.gpa, start, end - start, text);
    e.cursor = start + text.len;
    e.yanked = .{ .start = start, .end = e.cursor, .index = index };
    e.last = .yank;
}

/// Applies `k` as vi does; null for a key readline's handling takes: any in insert mode
/// but esc, and keys with ctrl or that are not characters in normal mode.
fn viKey(e: *LineEditor, k: Key) Allocator.Error!?Outcome {
    const v = &e.vi.?;
    if (v.mode == .insert) {
        // Esc and a key typed quickly after it arrive as one alt+key: both, as vi takes them.
        const quick = k.mods.alt and !k.mods.ctrl and !k.mods.super and k.code == .char;
        if (k.code != .escape and !quick) {
            if (v.recording) |*r| try r.append(e.gpa, k);
            return null;
        }
        if (v.recording) |*r| try r.append(e.gpa, .{ .code = .escape });
        v.mode = .normal;
        e.cursor = e.previous(e.cursor);
        try e.endChange();
        if (!quick) return .editing;
        var plain = k;
        plain.mods.alt = false;
        return e.viKey(plain);
    }
    if (k.code == .escape) {
        v.operator = null;
        v.find = null;
        try e.endChange();
        return .editing;
    }
    const c = switch (k.code) {
        .char => |c| if (k.mods.ctrl or k.mods.alt or k.mods.super) {
            return null;
        } else if (c > 0x7f) return .editing else @as(u8, @intCast(c)),
        else => return null,
    };
    const idle = v.operator == null and v.find == null;
    if (idle and !v.replaying and std.mem.indexOfScalar(u8, "xdcDCiaAIpP", c) != null) {
        v.recording = .empty;
    }
    if (v.recording) |*r| try r.append(e.gpa, k);
    try e.normalKey(c);
    const items = e.line.items;
    if (v.mode == .normal and e.cursor == items.len and items.len > 0) {
        e.cursor = e.previous(items.len);
    }
    if (v.mode == .normal and v.operator == null and v.find == null) try e.endChange();
    return .editing;
}

/// Keeps the change just made for `.`, once its keys have all been typed.
fn endChange(e: *LineEditor) Allocator.Error!void {
    const v = &e.vi.?;
    const recording = v.recording orelse return;
    v.recording = null;
    v.change.deinit(e.gpa);
    v.change = recording;
}

fn normalKey(e: *LineEditor, c: u8) Allocator.Error!void {
    const v = &e.vi.?;
    const items = e.line.items;
    if (v.find) |command| {
        v.find = null;
        const target = e.findChar(command, c) orelse return e.cancelOperator();
        return e.motion(target, command == 'f' or command == 't');
    }
    switch (c) {
        'h' => try e.motion(e.previous(e.cursor), false),
        'l' => try e.motion(e.following(e.cursor), false),
        '0' => try e.motion(0, false),
        '$' => try e.motion(items.len, false),
        // `cw` changes to the end of the word the cursor is in; `ce` at its end, of the next.
        'w', 'W' => if (v.operator == 'c' and e.cursor < items.len and
            Class.of(items[e.cursor], true) != .blank)
            try e.motion(e.runLast(e.cursor, c == 'W'), true)
        else
            try e.motion(e.nextWordStart(c == 'W'), false),
        'b', 'B' => try e.motion(e.viWordStart(c == 'B'), false),
        'e', 'E' => try e.motion(e.wordLast(c == 'E'), true),
        'f', 't', 'F', 'T' => v.find = c,
        'd', 'c' => if (v.operator == c) {
            v.operator = null;
            try e.kill(0, items.len, .other);
            if (c == 'c') v.mode = .insert;
        } else {
            v.operator = c;
        },
        'x' => try e.edit(e.cursor, e.following(e.cursor)),
        'D', 'C' => {
            try e.kill(e.cursor, items.len, .other);
            if (c == 'C') v.mode = .insert;
        },
        'i' => v.mode = .insert,
        'a' => {
            e.cursor = e.following(e.cursor);
            v.mode = .insert;
        },
        'I' => {
            e.cursor = 0;
            v.mode = .insert;
        },
        'A' => {
            e.cursor = items.len;
            v.mode = .insert;
        },
        'p', 'P' => if (e.kills.items.len > 0) {
            if (c == 'p') e.cursor = e.following(e.cursor);
            try e.yank();
            e.cursor = e.previous(e.cursor);
        },
        'u' => try e.undo(),
        '.' => if (v.replaying or v.operator != null) e.cancelOperator() else {
            v.replaying = true;
            defer v.replaying = false;
            for (v.change.items) |key_| _ = try e.key(key_);
        },
        'k' => try e.walk(.older),
        'j' => try e.walk(.newer),
        else => e.cancelOperator(),
    }
}

/// Drops a command waiting for more keys: it is not a change for `.`.
fn cancelOperator(e: *LineEditor) void {
    const v = &e.vi.?;
    v.operator = null;
    if (v.recording) |*r| r.deinit(e.gpa);
    v.recording = null;
}

/// Moves the cursor to `target`, or, after `d` or `c`, cuts from the cursor to it (to
/// the character after it when `inclusive`).
fn motion(e: *LineEditor, target: usize, inclusive: bool) Allocator.Error!void {
    const v = &e.vi.?;
    const operator = v.operator orelse {
        e.cursor = target;
        return;
    };
    v.operator = null;
    const start = @min(e.cursor, target);
    const end = if (inclusive) e.following(@max(e.cursor, target)) else @max(e.cursor, target);
    try e.kill(start, end, .other);
    if (operator == 'c') v.mode = .insert;
}

/// Where `f`, `t`, `F`, or `T` and `c` go: the next `c` after the cursor (`f`), the
/// character before it (`t`), the previous `c` (`F`), or the character after that (`T`).
fn findChar(e: *const LineEditor, command: u8, c: u8) ?usize {
    const items = e.line.items;
    switch (command) {
        'f', 't' => {
            const at = std.mem.indexOfScalarPos(u8, items, e.following(e.cursor), c) orelse
                return null;
            return if (command == 't') e.previous(at) else at;
        },
        else => {
            const at = std.mem.lastIndexOfScalar(u8, items[0..e.cursor], c) orelse return null;
            return if (command == 'T') e.following(at) else at;
        },
    }
}

/// What a character is to vi's words: they are runs of `word` or of `other`; with `big`, its
/// WORDs, of anything but blanks. A character outside ASCII is a letter.
const Class = enum {
    blank,
    word,
    other,

    fn of(c: u8, big: bool) Class {
        if (std.ascii.isWhitespace(c)) return .blank;
        const word = big or c == '_' or c > 0x7f or std.ascii.isAlphanumeric(c);
        return if (word) .word else .other;
    }
};

/// The start of the next word after the cursor.
fn nextWordStart(e: *const LineEditor, big: bool) usize {
    const items = e.line.items;
    var i = e.cursor;
    if (i == items.len) return i;
    const class: Class = .of(items[i], big);
    while (i < items.len and Class.of(items[i], big) == class) i += 1;
    while (i < items.len and Class.of(items[i], big) == .blank) i += 1;
    return i;
}

/// The start of the word before the cursor, or of the one it is in.
fn viWordStart(e: *const LineEditor, big: bool) usize {
    const items = e.line.items;
    var i = e.cursor;
    while (i > 0 and Class.of(items[i - 1], big) == .blank) i -= 1;
    if (i == 0) return 0;
    const class: Class = .of(items[i - 1], big);
    while (i > 0 and Class.of(items[i - 1], big) == class) i -= 1;
    return i;
}

/// The last character of the word the cursor is in, or of the next one when it is at the
/// end of a word already.
fn wordLast(e: *const LineEditor, big: bool) usize {
    const items = e.line.items;
    var i = e.following(e.cursor);
    while (i < items.len and Class.of(items[i], big) == .blank) i += 1;
    return if (i < items.len) e.runLast(i, big) else e.previous(i);
}

/// The last character of the run of its class that the one at `at` is in.
fn runLast(e: *const LineEditor, at: usize, big: bool) usize {
    const items = e.line.items;
    const class: Class = .of(items[at], big);
    var i = at;
    while (i < items.len and Class.of(items[i], big) == class) i += 1;
    return e.previous(i);
}

fn takesHint(k: Key) bool {
    return switch (k.code) {
        .right, .end => true,
        .char => |c| k.mods.ctrl and (c == 'f' or c == 'e'),
        else => false,
    };
}

/// What `hint` suggests, where it suggests anything: with the cursor at the end of the
/// line, outside a search. Only its first line, since the rest would not be shown.
fn currentHint(e: *const LineEditor) ?[]const u8 {
    const f = e.hint orelse return null;
    if (e.search != null or e.cursor != e.line.items.len) return null;
    const rest = f(e) orelse return null;
    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
    return if (line.len > 0) line else null;
}

/// A `hint` from the history: the rest of the newest entry that starts with the line.
pub fn historyHint(e: *const LineEditor) ?[]const u8 {
    const line = e.line.items;
    if (line.len == 0) return null;
    var i = e.history.len;
    while (i > 0) {
        i -= 1;
        const entry = e.history[i];
        if (entry.len > line.len and std.mem.startsWith(u8, entry, line)) {
            return entry[line.len..];
        }
    }
    return null;
}

fn startSearch(e: *LineEditor) Allocator.Error!void {
    e.saved.clearRetainingCapacity();
    try e.saved.appendSlice(e.gpa, e.line.items);
    e.query.clearRetainingCapacity();
    e.search = .{ .cursor = e.cursor };
}

/// Applies `k` to the search running; null when `k` ends the search keeping its match,
/// and is to be applied to the line as usual.
fn searchKey(e: *LineEditor, k: Key) Allocator.Error!?Outcome {
    const s = &e.search.?;
    switch (k.code) {
        .escape => e.stopSearch(),
        .backspace => {
            const query = e.query.items;
            var i = query.len;
            while (i > 0) {
                i -= 1;
                if (query[i] & 0xc0 != 0x80) break;
            }
            e.query.shrinkRetainingCapacity(i);
            s.found = null;
            s.failed = false;
            try e.find(e.history.len);
        },
        .char => |c| {
            if (k.mods.ctrl and c == 'r') {
                try e.find(s.found orelse e.history.len);
            } else if (k.mods.ctrl and c == 'g') {
                e.stopSearch();
            } else if (k.mods.ctrl or k.mods.alt or k.mods.super) {
                e.search = null;
                return null;
            } else {
                var bytes: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &bytes) catch return .editing;
                try e.query.appendSlice(e.gpa, bytes[0..n]);
                try e.find(if (s.found) |i| i + 1 else e.history.len);
            }
        },
        else => {
            e.search = null;
            return null;
        },
    }
    return .editing;
}

/// Shows the newest history entry before `below` holding the query, the cursor at the
/// match; marks the search failed when there is none.
fn find(e: *LineEditor, below: usize) Allocator.Error!void {
    const s = &e.search.?;
    if (e.query.items.len == 0) return;
    var i = below;
    while (i > 0) {
        i -= 1;
        const entry = e.history[i];
        const at = std.mem.indexOf(u8, entry, e.query.items) orelse continue;
        s.found = i;
        s.failed = false;
        e.line.clearRetainingCapacity();
        try e.line.appendSlice(e.gpa, entry);
        e.cursor = at;
        return;
    }
    s.failed = true;
}

/// Ends the search, putting back the line it began on.
fn stopSearch(e: *LineEditor) void {
    const s = e.search.?;
    e.search = null;
    e.line.clearRetainingCapacity();
    // The saved line fit in `line` before.
    e.line.appendSliceAssumeCapacity(e.saved.items);
    e.cursor = s.cursor;
}

/// The line up to the cursor: what tab completes.
pub fn beforeCursor(e: *const LineEditor) []const u8 {
    return e.line.items[0..e.cursor];
}

/// Fills in `matches`, the completions of the word before the cursor, each the whole
/// word: one is put in with a space after it; several put in what they share. Returns
/// whether the caller should list them (several, sharing nothing more than typed).
pub fn complete(e: *LineEditor, matches: []const []const u8) Allocator.Error!bool {
    if (matches.len == 0) return false;
    try e.remember();
    const start = e.wordStart();
    const typed = e.cursor - start;
    if (matches.len == 1) {
        try e.replaceWord(start, matches[0]);
        try e.insert(' ');
        return false;
    }
    var shared = matches[0];
    for (matches[1..]) |m| {
        shared = shared[0 .. std.mem.indexOfDiff(u8, shared, m) orelse shared.len];
    }
    if (shared.len > typed) {
        try e.replaceWord(start, shared);
        return false;
    }
    return true;
}

fn replaceWord(e: *LineEditor, start: usize, word: []const u8) Allocator.Error!void {
    try e.line.replaceRange(e.gpa, start, e.cursor - start, word);
    e.cursor = start + word.len;
}

fn insert(e: *LineEditor, c: u21) Allocator.Error!void {
    var bytes: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &bytes) catch return;
    try e.line.insertSlice(e.gpa, e.cursor, bytes[0..n]);
    e.cursor += n;
}

fn cut(e: *LineEditor, start: usize, end: usize) void {
    e.line.replaceRangeAssumeCapacity(start, end - start, "");
    e.cursor = start;
}

/// The start of the word before the cursor, after the spaces that end it.
fn wordStart(e: *const LineEditor) usize {
    var i = e.cursor;
    while (i > 0 and e.line.items[i - 1] == ' ') i -= 1;
    while (i > 0 and e.line.items[i - 1] != ' ') i -= 1;
    return i;
}

/// The end of the word after the cursor, past the spaces before it.
fn wordEnd(e: *const LineEditor) usize {
    const items = e.line.items;
    var i = e.cursor;
    while (i < items.len and items[i] == ' ') i += 1;
    while (i < items.len and items[i] != ' ') i += 1;
    return i;
}

fn previous(e: *const LineEditor, at: usize) usize {
    var i = at;
    while (i > 0) {
        i -= 1;
        if (e.line.items[i] & 0xc0 != 0x80) break;
    }
    return i;
}

fn following(e: *const LineEditor, at: usize) usize {
    if (at >= e.line.items.len) return at;
    const len = std.unicode.utf8ByteSequenceLength(e.line.items[at]) catch 1;
    return @min(at + len, e.line.items.len);
}

fn walk(e: *LineEditor, direction: enum { older, newer }) Allocator.Error!void {
    const count = e.history.len;
    if (count == 0) return;
    const next: ?usize = switch (direction) {
        .older => if (e.browsing) |i| (if (i > 0) i - 1 else return) else count - 1,
        .newer => if (e.browsing) |i| (if (i + 1 < count) i + 1 else null) else return,
    };
    // shortcut: a line from the history starts with nothing to undo, where readline keeps
    // each entry's edits; keep a list per entry if that matters.
    e.forgetUndos();
    if (e.browsing == null) {
        e.draft.clearRetainingCapacity();
        try e.draft.appendSlice(e.gpa, e.line.items);
    }
    e.browsing = next;
    e.line.clearRetainingCapacity();
    try e.line.appendSlice(e.gpa, if (next) |i| e.history[i] else e.draft.items);
    e.cursor = e.line.items.len;
}

/// A place on the screen, counted from the start of the prompt's row.
const Spot = struct { row: usize = 0, column: usize = 0 };

/// Follows the terminal's cursor through what a draw writes, and writes the rows from
/// `first` to `last`.
const Rows = struct {
    columns: usize,
    /// Null to measure only.
    out: ?*Io.Writer = null,
    first: usize = 0,
    last: usize = std.math.maxInt(usize),
    at: Spot = .{},
    /// For `Drawn`: the columns shown of the line `at` is in, those of the lines above it,
    /// and how many these are.
    width: usize = 0,
    widths: *[256]u16,
    lines: usize = 0,

    fn shows(r: *const Rows) bool {
        return r.at.row >= r.first and r.at.row <= r.last;
    }

    /// Moves past `text` as the terminal does printing it: a cluster that does not fit in
    /// the row wraps whole. A full row leaves `at.column` at `columns`, where the terminal
    /// waits to wrap.
    fn write(r: *Rows, text: []const u8) Io.Writer.Error!void {
        var it: term.width.Iterator = .init(text);
        while (it.next()) |cluster| {
            if (r.columns > 0 and r.at.column + cluster.width > r.columns) {
                r.at = .{ .row = r.at.row + 1 };
            }
            r.at.column += cluster.width;
            // An escape sequence counts for what comes after it too.
            if (r.shows()) r.width += cluster.width else if (!cluster.escape) continue;
            if (r.out) |w| try w.writeAll(cluster.bytes);
        }
    }

    fn breakLine(r: *Rows) Io.Writer.Error!void {
        if (r.shows() and r.at.row < r.last) {
            if (r.lines < r.widths.len) r.widths[r.lines] = std.math.lossyCast(u16, r.width);
            r.lines += 1;
            r.width = 0;
            if (r.out) |w| try w.writeAll("\r\n");
        }
        r.at = .{ .row = r.at.row + 1 };
    }
};

/// Writes the label, the line, and the hint to `r`, and returns where it is at the cursor,
/// `width` with the character under it.
fn flow(
    e: *const LineEditor,
    r: *Rows,
    label: []const []const u8,
    hint: []const u8,
) Io.Writer.Error!Rows {
    for (label) |part| try r.write(part);
    var cursor: Rows = undefined;
    var start: usize = 0;
    var lines = std.mem.splitScalar(u8, e.line.items, '\n');
    while (lines.next()) |text| {
        if (start > 0) {
            try r.breakLine();
            try r.write(e.continuation);
        }
        const end = start + text.len;
        if (e.cursor >= start and e.cursor <= end) {
            cursor = r.*;
            cursor.out = null;
            try cursor.write(text[0 .. e.cursor - start]);
            // The cursor is where the next character goes: past a full row, on the next.
            const last = end == e.line.items.len;
            var rest: term.width.Iterator = .init(text[e.cursor - start ..]);
            var after: term.width.Iterator = .init(if (last) hint else "");
            const under = rest.next() orelse after.next();
            const next: usize = if (under) |c| @max(c.width, 1) else 1;
            if (e.columns > 0 and cursor.at.column + next > e.columns) {
                if (under == null and !last) {
                    // The end of a full row before a line break: no next row to go to.
                    cursor.at.column = e.columns - 1;
                } else cursor.at = .{ .row = cursor.at.row + 1 };
            }
            if (under != null) cursor.width += next;
        }
        try r.write(text);
        start = end + 1;
    }
    if (hint.len > 0) {
        try r.write("\x1b[2m");
        try r.write(hint);
        try r.write("\x1b[22m");
    }
    // The terminal's cursor would otherwise wait past the last column.
    if (e.columns > 0 and r.at.column >= e.columns) try r.breakLine();
    return if (e.cursor == e.line.items.len and hint.len == 0) r.* else cursor;
}

/// Draws `prompt` and the line over what the last draw wrote, the cursor in place: from
/// its first row, however many rows a line wider than `columns` wraps onto; no more than
/// `rows` of them, the last ones or those from the cursor's down. During a search, the
/// search and its query stand in for `prompt`.
pub fn draw(e: *LineEditor, w: *Io.Writer, prompt: []const u8) Io.Writer.Error!void {
    return e.render(w, prompt, e.currentHint() orelse "");
}

fn render(
    e: *LineEditor,
    w: *Io.Writer,
    prompt: []const u8,
    hint: []const u8,
) Io.Writer.Error!void {
    var label: [3][]const u8 = .{ prompt, "", "" };
    if (e.search) |s| label = .{
        if (s.failed) "(failed reverse-i-search)`" else "(reverse-i-search)`",
        e.query.items,
        "': ",
    };
    const above = if (e.reflows) e.drawn.rowAt(e.columns) else e.drawn.row;
    if (above > 0) try w.print("\x1b[{d}A", .{above});
    // The mode, as the cursor's shape: a bar to insert, a block in normal mode.
    if (e.vi) |v| try w.writeAll(if (v.mode == .insert) "\x1b[6 q" else "\x1b[2 q");
    // Erased from the second column: tmux takes erasing the whole screen for a `clear`, and
    // keeps what was there in its history.
    try w.writeAll("\r \x1b[J\r");
    var all: Rows = .{ .columns = e.columns, .widths = &e.drawn.widths };
    const at = (try e.flow(&all, &label, hint)).at;
    var shown: Rows = .{ .columns = e.columns, .widths = &e.drawn.widths, .out = w };
    if (e.rows > 0) {
        shown.first = @min(all.at.row + 1 -| e.rows, at.row);
        shown.last = shown.first + e.rows - 1;
    }
    const cursor = try e.flow(&shown, &label, hint);
    if (!std.meta.eql(at, all.at)) {
        const up = @min(all.at.row, shown.last) - at.row;
        if (up > 0) try w.print("\x1b[{d}A", .{up});
        try w.writeByte('\r');
        if (at.column > 0) try w.print("\x1b[{d}C", .{at.column});
    }
    if (cursor.lines < e.drawn.widths.len) {
        e.drawn.widths[cursor.lines] = std.math.lossyCast(u16, cursor.width);
    }
    e.drawn.lines = cursor.lines + 1;
    e.drawn.row = at.row - shown.first;
    e.drawn.columns = e.columns;
}

/// Draws the line one last time, all of its rows, without a hint and the cursor at its end,
/// then writes `mark` and goes to the start of the next row.
fn leave(
    e: *LineEditor,
    w: *Io.Writer,
    prompt: []const u8,
    mark: []const u8,
) Io.Writer.Error!void {
    const cursor = e.cursor;
    const rows = e.rows;
    e.cursor = e.line.items.len;
    e.rows = 0;
    try e.render(w, prompt, "");
    e.cursor = cursor;
    e.rows = rows;
    try w.print("{s}\r\n", .{mark});
    if (e.vi != null) try w.writeAll("\x1b[0 q");
    e.drawn = .{};
}

/// Reads the terminal's size into `columns` and `rows`, keeping the last one when it has none.
fn measure(e: *LineEditor, terminal: *const term.Terminal) void {
    const size = terminal.size() catch return;
    e.columns = size.width;
    // A terminal that does not know its height says 1.
    e.rows = if (size.height > 1) size.height else 0;
}

/// Reads one line from `terminal` in raw mode, with `prompt`. Null at ctrl+d on an empty
/// line or the end of input; an empty line after ctrl+c. `completer` answers tab.
pub fn readLine(
    e: *LineEditor,
    terminal: *term.Terminal,
    prompt: []const u8,
    completer: anytype,
) !?[]const u8 {
    try terminal.enterRaw();
    defer terminal.restore();
    const w = terminal.writer();
    if (e.decoder == null) e.decoder = .init(e.gpa);
    const decoder = &e.decoder.?;
    e.line.clearRetainingCapacity();
    e.cursor = 0;
    e.browsing = null;
    e.search = null;
    e.drawn = .{};
    e.last = .other;
    e.forgetUndos();
    if (e.vi) |*v| {
        v.mode = .insert;
        v.operator = null;
        v.find = null;
    }
    e.measure(terminal);
    try e.draw(w, prompt);
    try w.flush();
    var data: [256]u8 = undefined;
    // Keys left from the last line come first; then read for more.
    var first = true;
    while (true) : (first = false) {
        // A lone escape read by itself is the escape key, not the start of a sequence.
        var escape: ?term.input.Event = null;
        if (!first) {
            const n = terminal.input.readStreaming(terminal.io, &.{&data}) catch |err|
                switch (err) {
                    error.EndOfStream => return null,
                    else => |other| return other,
                };
            try decoder.feed(data[0..n]);
            if (n == 1 and data[0] == 0x1b) escape = decoder.flush();
        }
        while (escape orelse decoder.next()) |event| : (escape = null) {
            const k = switch (event) {
                .key => |k| k,
                else => continue,
            };
            switch (try e.key(k)) {
                .editing => {},
                .submitted => {
                    try e.leave(w, prompt, "");
                    try w.flush();
                    return e.line.items;
                },
                .ended => {
                    try e.leave(w, prompt, "");
                    try w.flush();
                    return null;
                },
                .canceled => {
                    try e.leave(w, prompt, "^C");
                    try w.flush();
                    e.line.clearRetainingCapacity();
                    return e.line.items;
                },
                .complete => {
                    var arena: std.heap.ArenaAllocator = .init(e.gpa);
                    defer arena.deinit();
                    const matches = try completer.complete(arena.allocator(), e.beforeCursor());
                    if (try e.complete(matches)) {
                        try e.leave(w, prompt, "");
                        for (matches) |m| try w.print("{s}\r\n", .{m});
                    }
                },
            }
            e.measure(terminal);
            try e.draw(w, prompt);
        }
        try w.flush();
    }
}

const testing = std.testing;

fn typeKeys(e: *LineEditor, keys: []const []const u8) !Outcome {
    var last: Outcome = .editing;
    for (keys) |name| {
        const k = Key.parse(name) catch blk: {
            // A plain character.
            break :blk Key{ .code = .{ .char = try std.unicode.utf8Decode(name) } };
        };
        last = try e.key(k);
    }
    return last;
}

test "editing keys" {
    var e: LineEditor = .{ .gpa = testing.allocator };
    defer e.deinit();
    _ = try typeKeys(&e, &.{ "a", "b", "é", "d", "left", "left", "backspace", "X" });
    try testing.expectEqualStrings("aXéd", e.line.items);
    _ = try typeKeys(&e, &.{ "ctrl+a", "delete", "ctrl+e", "ctrl+b", "ctrl+k" });
    try testing.expectEqualStrings("Xé", e.line.items);
    e.line.clearRetainingCapacity();
    e.cursor = 0;
    for ("run //a:b  ") |c| _ = try e.key(.{ .code = .{ .char = c } });
    _ = try typeKeys(&e, &.{"ctrl+w"});
    try testing.expectEqualStrings("run ", e.line.items);
    _ = try typeKeys(&e, &.{"ctrl+u"});
    try testing.expectEqualStrings("", e.line.items);
    try testing.expectEqual(.ended, try typeKeys(&e, &.{"ctrl+d"}));
    try testing.expectEqual(.canceled, try typeKeys(&e, &.{ "x", "ctrl+c" }));
    try testing.expectEqual(.submitted, try typeKeys(&e, &.{"enter"}));
}

fn typeText(e: *LineEditor, text: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |c| _ = try e.key(.{ .code = .{ .char = c } });
}

test "kills in a row join; ctrl+y yanks the newest, alt+y the one before" {
    var e: LineEditor = .{ .gpa = testing.allocator };
    defer e.deinit();
    try typeText(&e, "say kill ring");
    _ = try typeKeys(&e, &.{ "ctrl+w", "ctrl+w" });
    try testing.expectEqualStrings("say ", e.line.items);
    _ = try typeKeys(&e, &.{"ctrl+y"});
    try testing.expectEqualStrings("say kill ring", e.line.items);
    // Not right after a kill: a kill of its own.
    _ = try typeKeys(&e, &.{ "ctrl+a", "alt+d" });
    try testing.expectEqualStrings(" kill ring", e.line.items);
    _ = try typeKeys(&e, &.{ "ctrl+e", "ctrl+y" });
    try testing.expectEqualStrings(" kill ringsay", e.line.items);
    _ = try typeKeys(&e, &.{"alt+y"});
    try testing.expectEqualStrings(" kill ringkill ring", e.line.items);
    _ = try typeKeys(&e, &.{"alt+y"});
    try testing.expectEqualStrings(" kill ringsay", e.line.items);
    // Alt+y after anything but a yank does nothing.
    _ = try typeKeys(&e, &.{ "left", "alt+y" });
    try testing.expectEqualStrings(" kill ringsay", e.line.items);
    _ = try typeKeys(&e, &.{ "ctrl+a", "ctrl+k", "ctrl+y" });
    try testing.expectEqualStrings(" kill ringsay", e.line.items);
    _ = try typeKeys(&e, &.{ "alt+b", "alt+b", "alt+d" });
    try testing.expectEqualStrings("  ringsay", e.line.items);
    try testing.expectEqual(1, e.cursor);
}

test "undo takes typing back a word at a time, and every other edit" {
    var e: LineEditor = .{ .gpa = testing.allocator };
    defer e.deinit();
    try typeText(&e, "ab cd");
    _ = try typeKeys(&e, &.{"ctrl+_"});
    try testing.expectEqualStrings("ab ", e.line.items);
    _ = try typeKeys(&e, &.{"ctrl+/"});
    try testing.expectEqualStrings("", e.line.items);
    try typeText(&e, "xy z");
    _ = try typeKeys(&e, &.{ "ctrl+w", "backspace", "ctrl+y" });
    try testing.expectEqualStrings("xyz", e.line.items);
    _ = try typeKeys(&e, &.{"ctrl+_"});
    try testing.expectEqualStrings("xy", e.line.items);
    _ = try typeKeys(&e, &.{"ctrl+_"});
    try testing.expectEqualStrings("xy ", e.line.items);
    _ = try typeKeys(&e, &.{"ctrl+_"});
    try testing.expectEqualStrings("xy z", e.line.items);
    _ = try typeKeys(&e, &.{ "ctrl+_", "ctrl+_" });
    try testing.expectEqualStrings("", e.line.items);
    try testing.expectEqual(0, e.cursor);
}

fn viKeys(e: *LineEditor, keys: []const u8) !void {
    for (keys) |c| {
        _ = try e.key(if (c == 0x1b) .{ .code = .escape } else .{ .code = .{ .char = c } });
    }
}

test "vi: normal mode moves and edits, insert mode types, . repeats the last change" {
    var e: LineEditor = .{ .gpa = testing.allocator, .vi = .{}, .history = &.{"older"} };
    defer e.deinit();
    try viKeys(&e, "say one two three\x1b");
    try testing.expectEqual(16, e.cursor);
    // Esc and a key at once read as alt+key.
    _ = try e.key(.{ .code = .{ .char = 'i' } });
    _ = try e.key(.{ .code = .{ .char = 'l' }, .mods = .{ .alt = true } });
    try testing.expectEqual(16, e.cursor);
    try testing.expectEqual(.normal, e.vi.?.mode);
    try viKeys(&e, "0wdw");
    try testing.expectEqualStrings("say two three", e.line.items);
    try testing.expectEqual(4, e.cursor);
    try viKeys(&e, "cwONE\x1b");
    try testing.expectEqualStrings("say ONE three", e.line.items);
    try viKeys(&e, "$x");
    try testing.expectEqualStrings("say ONE thre", e.line.items);
    try viKeys(&e, ".");
    try testing.expectEqualStrings("say ONE thr", e.line.items);
    // `.` while d waits for a motion cancels it, and is not kept as a change.
    try viKeys(&e, "d.w.");
    try testing.expectEqualStrings("say ONE th", e.line.items);
    _ = try e.key(.{ .code = .{ .char = 0xe9 } });
    try testing.expectEqualStrings("say ONE th", e.line.items);
    try viKeys(&e, "uuu");
    try testing.expectEqualStrings("say ONE three", e.line.items);
    try viKeys(&e, "0fOdtE");
    try testing.expectEqualStrings("say E three", e.line.items);
    try viKeys(&e, "$Fhd$");
    try testing.expectEqualStrings("say E t", e.line.items);
    try viKeys(&e, "0deP");
    try testing.expectEqualStrings("say E t", e.line.items);
    try viKeys(&e, "bD");
    try testing.expectEqualStrings("", e.line.items);
    try viKeys(&e, "iabc\x1b.");
    try testing.expectEqualStrings("ababcc", e.line.items);
    try viKeys(&e, "A!\x1bI#\x1b");
    try testing.expectEqualStrings("#ababcc!", e.line.items);
    try viKeys(&e, "lllC?\x1b");
    try testing.expectEqualStrings("#ab?", e.line.items);
    try viKeys(&e, "0ccnew\x1b");
    try testing.expectEqualStrings("new", e.line.items);
    try viKeys(&e, "dd");
    try testing.expectEqualStrings("", e.line.items);
    try viKeys(&e, "k");
    try testing.expectEqualStrings("older", e.line.items);
    try viKeys(&e, "0Td");
    try testing.expectEqual(0, e.cursor);
    try viKeys(&e, "$Tld0");
    try testing.expectEqualStrings("der", e.line.items);
    try testing.expectEqual(.submitted, try e.key(.{ .code = .enter }));
}

test "vi: w, b, and e stop at punctuation, W, B, and E only at blanks" {
    const line = "foo.bar_1 (x)  été-9!";
    const moves = [_]struct { u8, usize, []const usize }{
        .{ 'w', 0, &.{ 3, 4, 10, 11, 12, 15, 20, 21, 22 } },
        .{ 'W', 0, &.{ 10, 15, 22 } },
        .{ 'e', 0, &.{ 2, 3, 8, 10, 11, 12, 18, 20, 21, 22 } },
        .{ 'E', 0, &.{ 8, 12, 22 } },
        .{ 'b', 22, &.{ 21, 20, 15, 12, 11, 10, 4, 3, 0 } },
        .{ 'B', 22, &.{ 15, 10, 0 } },
    };
    for (moves) |m| {
        var e: LineEditor = .{ .gpa = testing.allocator, .vi = .{} };
        defer e.deinit();
        try e.line.appendSlice(testing.allocator, line);
        try viKeys(&e, "\x1b");
        e.cursor = m[1];
        for (m[2]) |at| {
            try viKeys(&e, &.{m[0]});
            try testing.expectEqual(at, e.cursor);
        }
    }
    const edits = [_][2][]const u8{
        .{ "cwX", "X.bar_1 (x)  été-9!" },
        .{ "cWX", "X (x)  été-9!" },
        .{ "dw", ".bar_1 (x)  été-9!" },
        .{ "dW", "(x)  été-9!" },
        .{ "de", ".bar_1 (x)  été-9!" },
        .{ "dE", " (x)  été-9!" },
        .{ "wcw-", "foo-bar_1 (x)  été-9!" }, // a word of one character, not the next one too
        .{ "$db", "foo.bar_1 (x)  été-!" },
        .{ "$dB", "foo.bar_1 (x)  !" },
        .{ "WcwX\x1bw.", "foo.bar_1 XxX  été-9!" }, // `.` repeats it
    };
    for (edits) |edit_| {
        var e: LineEditor = .{ .gpa = testing.allocator, .vi = .{} };
        defer e.deinit();
        try e.line.appendSlice(testing.allocator, line);
        try viKeys(&e, "\x1b0");
        try viKeys(&e, edit_[0]);
        try testing.expectEqualStrings(edit_[1], e.line.items);
    }
}

test "vi: the cursor is a bar to insert and a block in normal mode" {
    var s: Shown = try .init(.{ .gpa = testing.allocator, .vi = .{} });
    defer s.deinit();
    try s.keys(&.{ "a", "b" });
    try testing.expectEqual(.bar, s.screen.cursor_shape);
    try s.keys(&.{"esc"});
    try testing.expectEqual(.block, s.screen.cursor_shape);
    try s.expect("> ab", 0, 3);
    try s.keys(&.{ "i", "x" });
    try testing.expectEqual(.bar, s.screen.cursor_shape);
    try s.expect("> axb", 0, 4);
    s.out.clearRetainingCapacity();
    try s.e.leave(&s.out.writer, "> ", "");
    try testing.expect(std.mem.endsWith(u8, s.out.written(), "\x1b[0 q"));
}

test "history keeps the line being typed" {
    var e: LineEditor = .{ .gpa = testing.allocator, .history = &.{ "one", "two" } };
    defer e.deinit();
    _ = try typeKeys(&e, &.{ "d", "up" });
    try testing.expectEqualStrings("two", e.line.items);
    _ = try typeKeys(&e, &.{ "up", "up" });
    try testing.expectEqualStrings("one", e.line.items);
    _ = try typeKeys(&e, &.{"down"});
    try testing.expectEqualStrings("two", e.line.items);
    _ = try typeKeys(&e, &.{"ctrl+n"});
    try testing.expectEqualStrings("d", e.line.items);
}

test "completion fills in one match, or what several share" {
    var e: LineEditor = .{ .gpa = testing.allocator };
    defer e.deinit();
    try e.line.appendSlice(testing.allocator, "build --ve");
    e.cursor = e.line.items.len;
    try testing.expect(!try e.complete(&.{"--verbose"}));
    try testing.expectEqualStrings("build --verbose ", e.line.items);
    try e.line.appendSlice(testing.allocator, "te");
    e.cursor = e.line.items.len;
    try testing.expect(!try e.complete(&.{ "test", "test_all" }));
    try testing.expectEqualStrings("build --verbose test", e.line.items);
    try testing.expect(try e.complete(&.{ "test", "test_all" }));
    try testing.expect(!try e.complete(&.{}));
}

test "draw puts the cursor back over what follows it" {
    var e: LineEditor = .{ .gpa = testing.allocator };
    defer e.deinit();
    try e.line.appendSlice(testing.allocator, "ab界");
    e.cursor = 1;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try e.draw(&out.writer, "> ");
    try testing.expectEqualStrings("\r \x1b[J\r> ab界\r\x1b[3C", out.written());
}

/// A 10-column screen, with `e` drawn on it after each key.
const Shown = struct {
    e: LineEditor,
    screen: term.vt.Screen,
    out: Io.Writer.Allocating,

    fn init(e: LineEditor) !Shown {
        var s: Shown = .{
            .e = e,
            .screen = try .init(testing.allocator, .{ .width = 10, .height = 6 }),
            .out = .init(testing.allocator),
        };
        s.e.columns = 10;
        return s;
    }

    /// The terminal takes another size and rewraps its lines, the cursor staying with its
    /// character, or past the last one of its line (as tmux does).
    fn resize(s: *Shown, width: u16, height: u16) !void {
        const old = &s.screen;
        const history: term.vt.Options = .{ .scrollback = 1000 };
        var new: term.vt.Screen =
            try .initOptions(testing.allocator, .{ .width = width, .height = height }, history);
        errdefer new.deinit();
        var last: usize = old.row;
        for (last..old.size.height) |row| {
            if (!old.rowIsBlank(row)) last = row;
        }
        var row: usize = 0;
        var column: usize = 0;
        for (0..last + 1) |at| {
            const cells = old.rowCells(at);
            var end = cells.len;
            while (end > 0 and cells[end - 1].len == 0 and !cells[end - 1].tail) end -= 1;
            for (cells[0..end], 0..) |*cell, i| {
                if (cell.tail) continue;
                new.write(if (cell.len == 0) " " else cell.bytes());
                if (at == old.row and i <= old.column) {
                    row = new.row + new.scrollback.items.len;
                    column = new.column - @intFromBool(cell.wide);
                }
            }
            if (at == old.row and old.column >= end) {
                row = new.row + new.scrollback.items.len;
                column = if (new.pending_wrap) width - 1 else new.column;
            }
            if (at < last and !old.main.wrapped[at]) new.write("\r\n");
        }
        s.out.clearRetainingCapacity();
        try s.out.writer.print("\x1b[{d};{d}H", .{
            row -| new.scrollback.items.len + 1,
            column + 1,
        });
        new.write(s.out.written());
        s.screen.deinit();
        s.screen = new;
        s.e.columns = width;
        s.e.rows = height;
    }

    fn deinit(s: *Shown) void {
        s.e.deinit();
        s.screen.deinit();
        s.out.deinit();
    }

    fn keys(s: *Shown, names: []const []const u8) !void {
        for (names) |name| {
            _ = try typeKeys(&s.e, &.{name});
            s.out.clearRetainingCapacity();
            try s.e.draw(&s.out.writer, "> ");
            s.screen.write(s.out.written());
        }
    }

    fn expect(s: *Shown, text: []const u8, row: usize, column: usize) !void {
        const shown = try s.screen.text(testing.allocator);
        defer testing.allocator.free(shown);
        try testing.expectEqualStrings(text, shown);
        try testing.expectEqual(row, s.screen.row);
        try testing.expectEqual(column, s.screen.column);
    }
};

test "a line wider than the terminal is redrawn from its first row" {
    var s: Shown = try .init(.{ .gpa = testing.allocator });
    defer s.deinit();
    try s.keys(&.{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l" });
    try s.expect("> abcdefgh\nijkl", 1, 4);
    try s.keys(&.{ "ctrl+a", "X" });
    try s.expect("> Xabcdefg\nhijkl", 0, 3);
    try s.keys(&.{"ctrl+k"});
    try s.expect("> X", 0, 3);
}

test "a line that fills its row puts the cursor on the next" {
    var s: Shown = try .init(.{ .gpa = testing.allocator });
    defer s.deinit();
    try s.keys(&.{ "a", "b", "c", "d", "e", "f", "g", "h" });
    try s.expect("> abcdefgh", 1, 0);
    try s.keys(&.{"left"});
    try s.expect("> abcdefgh", 0, 9);
    try s.keys(&.{ "end", "backspace" });
    try s.expect("> abcdefg", 0, 9);
}

test "a wide character that does not fit wraps whole" {
    var s: Shown = try .init(.{ .gpa = testing.allocator });
    defer s.deinit();
    try s.keys(&.{ "a", "b", "c", "d", "e", "f", "g", "界" });
    try s.expect("> abcdefg\n界", 1, 2);
    try s.keys(&.{"left"});
    try s.expect("> abcdefg\n界", 1, 0);
}

fn endsInBackslash(line: []const u8) bool {
    return std.mem.endsWith(u8, line, "\\");
}

test "alt+enter, and enter on a line that continues, break the line" {
    var s: Shown = try .init(.{ .gpa = testing.allocator, .continues = endsInBackslash });
    defer s.deinit();
    try s.keys(&.{ "a", "alt+enter", "b", "\\", "enter", "c" });
    try s.expect("> a\n... b\\\n... c", 2, 5);
    try testing.expectEqualStrings("a\nb\\\nc", s.e.line.items);
    try s.keys(&.{ "ctrl+a", "x" });
    try s.expect("> xa\n... b\\\n... c", 0, 3);
    try testing.expectEqual(.submitted, try typeKeys(&s.e, &.{"enter"}));
    try testing.expectEqual(.submitted, try typeKeys(&s.e, &.{"ctrl+j"}));
}

test "ctrl+r searches the history backwards" {
    const history: []const []const u8 = &.{ "cfg get name", "ls", "cfg keys" };
    var s: Shown = try .init(.{ .gpa = testing.allocator, .history = history });
    s.screen.deinit();
    s.screen = try .init(testing.allocator, .{ .width = 50, .height = 6 });
    s.e.columns = 50;
    defer s.deinit();
    try s.keys(&.{ "x", "ctrl+r", "c", "f" });
    try s.expect("(reverse-i-search)`cf': cfg keys", 0, 24);
    try s.keys(&.{"ctrl+r"});
    try s.expect("(reverse-i-search)`cf': cfg get name", 0, 24);
    try s.keys(&.{"ctrl+r"});
    try s.expect("(failed reverse-i-search)`cf': cfg get name", 0, 31);
    try s.keys(&.{"esc"});
    try s.expect("> x", 0, 3);
    // Another key keeps the match and is applied to it.
    try s.keys(&.{ "ctrl+r", "k", "e", "y", "right" });
    try s.expect("> cfg keys", 0, 7);
    try s.keys(&.{ "ctrl+r", "l", "backspace", "g", "ctrl+g" });
    try testing.expectEqualStrings("cfg keys", s.e.line.items);
    _ = try typeKeys(&s.e, &.{ "ctrl+r", "n", "a" });
    try testing.expectEqual(.submitted, try typeKeys(&s.e, &.{"enter"}));
    try testing.expectEqualStrings("cfg get name", s.e.line.items);
    try testing.expectEqual(null, s.e.search);
}

test "a hint from the history is drawn after the cursor; right takes it" {
    const history: []const []const u8 = &.{ "cfg get name", "cfg keys", "ls" };
    var s: Shown = try .init(.{
        .gpa = testing.allocator,
        .history = history,
        .hint = historyHint,
    });
    defer s.deinit();
    try s.keys(&.{ "c", "f" });
    try s.expect("> cfg keys", 0, 4);
    try s.keys(&.{ "g", " ", "g" });
    try s.expect("> cfg get\nname", 0, 7);
    try s.keys(&.{"left"});
    try s.expect("> cfg g", 0, 6);
    try s.keys(&.{ "right", "end" });
    try s.expect("> cfg get\nname", 1, 4);
    try testing.expectEqualStrings("cfg get name", s.e.line.items);
    // Enter submits the line as typed, not the hint.
    s.e.line.shrinkRetainingCapacity(3);
    s.e.cursor = 3;
    try testing.expectEqual(.submitted, try typeKeys(&s.e, &.{"enter"}));
    try testing.expectEqualStrings("cfg", s.e.line.items);
}

test "leaving a wrapped line goes below its last row" {
    var s: Shown = try .init(.{ .gpa = testing.allocator });
    defer s.deinit();
    try s.keys(&.{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "ctrl+a" });
    s.out.clearRetainingCapacity();
    try s.e.leave(&s.out.writer, "> ", "^C");
    s.screen.write(s.out.written());
    try s.expect("> abcdefgh\ni^C", 2, 0);
    try testing.expectEqual(0, s.e.drawn.row);
}

test "after the terminal is resized, the line is redrawn from its first row" {
    var s: Shown = try .init(.{ .gpa = testing.allocator });
    defer s.deinit();
    s.screen.write("above\r\n");
    try s.keys(&.{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "alt+enter", "k", "l" });
    try s.expect("above\n> abcdefgh\nij\n... kl", 3, 6);
    try s.resize(5, 10);
    try s.expect("above\n> abc\ndefgh\nij\n... k\nl", 5, 1);
    try s.keys(&.{"m"});
    try s.expect("above\n> abc\ndefgh\nij\n... k\nlm", 5, 2);
    try s.keys(&.{ "home", "right", "right", "right", "right", "right" });
    try s.expect("above\n> abc\ndefgh\nij\n... k\nlm", 2, 2);
    try s.resize(30, 6);
    try s.keys(&.{"X"});
    try s.expect("above\n> abcdeXfghij\n... klm", 1, 8);
}

test "a terminal that cuts its lines keeps their rows" {
    var s: Shown = try .init(.{ .gpa = testing.allocator, .reflows = false });
    defer s.deinit();
    s.screen.write("above\r\n");
    try s.keys(&.{ "a", "b", "c", "d", "e", "f", "g", "h", "i" });
    try s.screen.resize(.{ .width = 5, .height = 6 });
    s.e.columns = 5;
    try s.keys(&.{"j"});
    try s.expect("above\n> abc\ndefgh\nij", 3, 2);
}

test "of a line taller than the screen, the rows around the cursor show" {
    var s: Shown = try .init(.{ .gpa = testing.allocator });
    defer s.deinit();
    try s.resize(5, 3);
    for ("abcdefghijklmnopqrstu") |c| try s.keys(&.{&.{c}});
    try s.expect("ijklm\nnopqr\nstu", 2, 3);
    try s.keys(&.{ "home", "right" });
    try s.expect("> abc\ndefgh\nijklm", 0, 3);
    try s.keys(&.{ "right", "right", "right" });
    try s.expect("defgh\nijklm\nnopqr", 0, 1);
    // Nothing went by on the way.
    try testing.expectEqual(0, s.screen.scrollback.items.len);
    try s.resize(9, 3);
    try s.keys(&.{"X"});
    try s.expect("> abcdXef\nghijklmno\npqrstu", 0, 7);
    try s.resize(5, 3);
    try s.keys(&.{"Y"});
    s.out.clearRetainingCapacity();
    try s.e.leave(&s.out.writer, "> ", "");
    s.screen.write(s.out.written());
    s.out.clearRetainingCapacity();
    try s.screen.writeHistory(&s.out.writer);
    try testing.expect(std.mem.endsWith(u8, s.out.written(), "> abcdXYefghijklmnopqrstu"));
}

test "any line, edited and resized, looks as when drawn for the first time" {
    const seed = testing.random_seed;
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const names = [_][]const u8{
        "a",       "b",  "c", "d",    "e",   "f",     "g",      "h",         "i",      "alt+enter",
        "left",    "up", " ", "home", "end", "right", "ctrl+w", "backspace", "\u{e9}",
        // Not resized: how a terminal rewraps a wide character is its own affair.
        "界",
        "\u{301}",
    };
    for (0..property_rounds) |round| {
        errdefer std.debug.print("seed {d}, round {d}\n", .{ seed, round });
        const tall = random.boolean();
        var s: Shown = try .init(.{
            .gpa = testing.allocator,
            .history = &.{"abc def\nghi abc def abc def"},
            .hint = if (random.boolean()) historyHint else null,
        });
        defer s.deinit();
        try s.resize(12, if (tall) 4 else 100);
        if (!tall) s.screen.write("above\r\n");
        for (0..60) |_| {
            if (!tall and random.uintLessThan(u8, 4) == 0) {
                try s.resize(random.intRangeAtMost(u16, 6, 40), 100);
            }
            const count = if (tall) names.len else names.len - 2;
            try s.keys(&.{names[random.uintLessThan(usize, count)]});
            try testing.expectEqual(0, s.screen.scrollback.items.len);
            // The same line on a clean screen.
            const size = s.screen.size;
            var clean: term.vt.Screen = try .init(testing.allocator, size);
            defer clean.deinit();
            if (!tall) clean.write("above\r\n");
            const drawn = s.e.drawn;
            defer s.e.drawn = drawn;
            s.e.drawn = .{};
            s.out.clearRetainingCapacity();
            try s.e.draw(&s.out.writer, "> ");
            clean.write(s.out.written());
            const want = try clean.text(testing.allocator);
            defer testing.allocator.free(want);
            try s.expect(want, clean.row, clean.column);
        }
    }
}

const property_rounds = 30;
