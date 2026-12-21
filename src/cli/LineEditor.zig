//! The line editor `cli.repl` reads with at a terminal, with readline's keys: left and
//! right (ctrl+b, ctrl+f), home and end (ctrl+a, ctrl+e), backspace and delete, ctrl+w
//! (the word before the cursor), ctrl+u and ctrl+k (the line before and after it). Up and
//! down (ctrl+p, ctrl+n) walk the history, keeping the line being typed. Tab completes the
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
//! redrawn from its first row.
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
/// The row of the cursor after the last draw, counted from the prompt's: where the next
/// draw goes up from.
cursor_row: usize = 0,
/// The last row the last draw wrote.
end_row: usize = 0,
/// A reverse search (ctrl+r), while one runs.
search: ?Search = null,
/// What a reverse search looks for.
query: std.ArrayList(u8) = .empty,
/// The line and cursor before the search began, put back when it is canceled.
saved: std.ArrayList(u8) = .empty,

/// What a key did.
pub const Outcome = enum { editing, submitted, ended, canceled, complete };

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
    if (e.decoder) |*d| d.deinit();
}

/// Applies `k`. `.complete` asks the caller for the completions of `beforeCursor` (see
/// `complete`).
pub fn key(e: *LineEditor, k: Key) Allocator.Error!Outcome {
    if (e.search != null) if (try e.searchKey(k)) |outcome| return outcome;
    if (k.code == .enter and k.mods.alt) {
        try e.insert('\n');
        return .editing;
    }
    if (k.mods.alt or k.mods.super) return .editing;
    if (e.currentHint()) |rest| if (takesHint(k)) {
        try e.line.appendSlice(e.gpa, rest);
        e.cursor = e.line.items.len;
        return .editing;
    };
    switch (k.code) {
        .enter => {
            const f = e.continues orelse return .submitted;
            if (!f(e.line.items)) return .submitted;
            e.cursor = e.line.items.len;
            try e.insert('\n');
        },
        .tab => return .complete,
        .backspace => e.deleteBack(),
        .delete => e.deleteForward(),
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
            'k' => e.line.shrinkRetainingCapacity(e.cursor),
            'u' => e.cut(0, e.cursor),
            'w' => e.cut(e.wordStart(), e.cursor),
            'r' => try e.startSearch(),
            'c' => return .canceled,
            // A line typed while the terminal was not raw ends in LF, which reads as ctrl+j.
            'j' => return .submitted,
            'd' => if (e.line.items.len == 0) return .ended else e.deleteForward(),
            else => {},
        } else try e.insert(c),
        else => {},
    }
    return .editing;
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

fn deleteBack(e: *LineEditor) void {
    e.cut(e.previous(e.cursor), e.cursor);
}

fn deleteForward(e: *LineEditor) void {
    const end = e.following(e.cursor);
    const start = e.cursor;
    e.cut(start, end);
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

/// Where `draw` leaves the cursor, and the end of what it writes. `full`: the last row
/// written is full, so `draw` starts the next one (the terminal's cursor would otherwise
/// wait past the last column).
const Layout = struct { cursor: Spot, end: Spot, full: bool };

/// Moves `at` past `text` as the terminal moves its cursor printing it, `columns` wide:
/// a cluster that does not fit in the row wraps whole. A full row leaves `at.column` at
/// `columns`, where the terminal waits to wrap.
fn advance(e: *const LineEditor, at: *Spot, text: []const u8) void {
    var it: term.width.Iterator = .init(text);
    while (it.next()) |cluster| {
        if (e.columns > 0 and at.column + cluster.width > e.columns) at.* = .{ .row = at.row + 1 };
        at.column += cluster.width;
    }
}

fn layout(e: *const LineEditor, label: []const []const u8, hint: []const u8) Layout {
    var at: Spot = .{};
    for (label) |part| e.advance(&at, part);
    var cursor: Spot = .{};
    var start: usize = 0;
    var lines = std.mem.splitScalar(u8, e.line.items, '\n');
    while (lines.next()) |text| {
        if (start > 0) {
            at = .{ .row = at.row + 1 };
            e.advance(&at, e.continuation);
        }
        const end = start + text.len;
        if (e.cursor >= start and e.cursor <= end) {
            cursor = at;
            e.advance(&cursor, text[0 .. e.cursor - start]);
            // The cursor is where the next character goes: past a full row, on the next.
            var rest: term.width.Iterator = .init(text[e.cursor - start ..]);
            const next: usize = if (rest.next()) |c| @max(c.width, 1) else 1;
            if (e.columns > 0 and cursor.column + next > e.columns) {
                if (e.cursor == end and end < e.line.items.len) {
                    // The end of a full row before a line break: no next row to go to.
                    cursor.column = e.columns - 1;
                } else cursor = .{ .row = cursor.row + 1 };
            }
        }
        e.advance(&at, text);
        start = end + 1;
    }
    e.advance(&at, hint);
    const full = e.columns > 0 and at.column >= e.columns;
    if (full) at = .{ .row = at.row + 1 };
    return .{ .cursor = cursor, .end = at, .full = full };
}

/// Draws `prompt` and the line over what the last draw wrote, the cursor in place: from
/// its first row, however many rows a line wider than `columns` wraps onto. During a
/// search, the search and its query stand in for `prompt`.
pub fn draw(e: *LineEditor, w: *Io.Writer, prompt: []const u8) Io.Writer.Error!void {
    return e.render(w, prompt, e.currentHint() orelse "");
}

// shortcut: rows are counted at the width of the last draw; a terminal narrowed between two
// draws rewraps them and the redraw starts too low, and a line taller than the screen
// scrolls its top away. Recount from the drawn widths (as term.live does) if that matters.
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
    if (e.cursor_row > 0) try w.print("\x1b[{d}A", .{e.cursor_row});
    try w.writeAll("\r\x1b[J");
    for (label) |part| try w.writeAll(part);
    var lines = std.mem.splitScalar(u8, e.line.items, '\n');
    try w.writeAll(lines.first());
    while (lines.next()) |text| try w.print("\r\n{s}{s}", .{ e.continuation, text });
    if (hint.len > 0) try w.print("\x1b[2m{s}\x1b[22m", .{hint});
    const at = e.layout(&label, hint);
    if (at.full) try w.writeAll("\r\n");
    if (at.cursor.row != at.end.row or at.cursor.column != at.end.column) {
        if (at.end.row > at.cursor.row) try w.print("\x1b[{d}A", .{at.end.row - at.cursor.row});
        try w.writeByte('\r');
        if (at.cursor.column > 0) try w.print("\x1b[{d}C", .{at.cursor.column});
    }
    e.cursor_row = at.cursor.row;
    e.end_row = at.end.row;
}

/// Draws the line one last time, without a hint and the cursor at its end, then writes
/// `mark` and goes to the start of the next row.
fn leave(
    e: *LineEditor,
    w: *Io.Writer,
    prompt: []const u8,
    mark: []const u8,
) Io.Writer.Error!void {
    const cursor = e.cursor;
    e.cursor = e.line.items.len;
    try e.render(w, prompt, "");
    e.cursor = cursor;
    try w.print("{s}\r\n", .{mark});
    e.cursor_row = 0;
    e.end_row = 0;
}

/// Reads the terminal's width into `columns`, keeping the last one when it has none.
fn measure(e: *LineEditor, terminal: *const term.Terminal) void {
    if (terminal.size()) |size| e.columns = size.width else |_| {}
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
    e.cursor_row = 0;
    e.end_row = 0;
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
    try testing.expectEqualStrings("\r\x1b[J> ab界\r\x1b[3C", out.written());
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
    try testing.expectEqual(0, s.e.cursor_row);
}
