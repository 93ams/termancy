//! The line editor `cli.repl` reads with at a terminal, with readline's keys: left and
//! right (ctrl+b, ctrl+f), home and end (ctrl+a, ctrl+e), backspace and delete, ctrl+w
//! (the word before the cursor), ctrl+u and ctrl+k (the line before and after it). Up and
//! down (ctrl+p, ctrl+n) walk the history, keeping the line being typed. Tab completes the
//! word before the cursor: one match is filled in, several fill in what they share and are
//! listed. Enter submits; ctrl+d on an empty line ends the input; ctrl+c drops the line.
//!
//! `key` edits; `readLine` runs it on a terminal in raw mode.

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

/// What a key did.
pub const Outcome = enum { editing, submitted, ended, canceled, complete };

pub fn deinit(e: *LineEditor) void {
    e.line.deinit(e.gpa);
    e.draft.deinit(e.gpa);
    if (e.decoder) |*d| d.deinit();
}

/// Applies `k`. `.complete` asks the caller for the completions of `beforeCursor` (see
/// `complete`).
pub fn key(e: *LineEditor, k: Key) Allocator.Error!Outcome {
    if (k.mods.alt or k.mods.super) return .editing;
    switch (k.code) {
        .enter => return .submitted,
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

/// Draws `prompt` and the line over the terminal's current line, the cursor in place.
pub fn draw(e: *const LineEditor, w: *Io.Writer, prompt: []const u8) Io.Writer.Error!void {
    // shortcut: a line wider than the terminal wraps and is redrawn from its last row
    // only; track rows (as term.live does) if long lines matter.
    try w.print("\r{s}{s}\x1b[K", .{ prompt, e.line.items });
    const back = term.width.of(e.line.items[e.cursor..]);
    if (back > 0) try w.print("\x1b[{d}D", .{back});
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
    try e.draw(w, prompt);
    try w.flush();
    var data: [256]u8 = undefined;
    // Keys left from the last line come first; then read for more.
    var first = true;
    while (true) : (first = false) {
        if (!first) {
            const n = terminal.input.readStreaming(terminal.io, &.{&data}) catch |err|
                switch (err) {
                    error.EndOfStream => return null,
                    else => |other| return other,
                };
            try decoder.feed(data[0..n]);
            // A lone escape read by itself is the escape key, which edits nothing.
            if (n == 1 and data[0] == 0x1b) _ = decoder.flush();
        }
        while (decoder.next()) |event| {
            const k = switch (event) {
                .key => |k| k,
                else => continue,
            };
            switch (try e.key(k)) {
                .editing => {},
                .submitted => {
                    try w.writeAll("\r\n");
                    try w.flush();
                    return e.line.items;
                },
                .ended => {
                    try w.writeAll("\r\n");
                    try w.flush();
                    return null;
                },
                .canceled => {
                    try w.writeAll("^C\r\n");
                    try w.flush();
                    e.line.clearRetainingCapacity();
                    return e.line.items;
                },
                .complete => {
                    var arena: std.heap.ArenaAllocator = .init(e.gpa);
                    defer arena.deinit();
                    const matches = try completer.complete(arena.allocator(), e.beforeCursor());
                    if (try e.complete(matches)) {
                        for (matches) |m| try w.print("\r\n{s}", .{m});
                        try w.writeAll("\r\n");
                    }
                },
            }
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
    try testing.expectEqualStrings("\r> ab界\x1b[K\x1b[3D", out.written());
}
