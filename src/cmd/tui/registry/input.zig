//! A single-line text input: a prompt, the text with a cursor, an optional placeholder,
//! password masking, a length limit, and a validation hook.
//!
//! ```zig
//! var input: Input = .{ .gpa = gpa, .placeholder = "your name" };
//! defer input.deinit();
//! // ... run it as a program, or forward messages to it from a larger model ...
//! if (input.status == .submitted) use(input.value());
//! ```
//!
//! Keys: printable characters insert; left/right (ctrl+b/ctrl+f) move by character,
//! alt+left/alt+right (alt+b/alt+f) by word; home/end (ctrl+a/ctrl+e) jump; backspace and
//! delete (ctrl+d) erase; ctrl+w erases the word before the cursor, ctrl+u everything before
//! it, ctrl+k everything after it. Enter submits when `validate` accepts the text (its
//! message is shown otherwise); esc cancels. A paste inserts its text with line breaks and
//! tabs turned into spaces; ctrl+v, when the terminal lets it through instead of pasting,
//! reads the clipboard (`tui.Cmd.paste`).
//!
//! Ctrl+z undoes the last edit and ctrl+y (or ctrl+shift+z) redoes it, cursor included.
//! Typing joins one undo step per word, and so does a run of backspaces or deletes; a
//! paste, a ctrl+w/ctrl+u/ctrl+k, `setValue` (an accepted suggestion too), and any edit
//! after the cursor moved are steps of their own. A new edit forgets what was undone.
//! `undo_limit` steps are kept, as copies of the text; 0 turns undo off. A `tui.Program`
//! with `suspend_on_ctrl_z` on stops the process on ctrl+z instead; ctrl+y still redoes.
//!
//! With `suggestions`, the rest of the first one that starts with what was typed shows
//! after the cursor, dimmed: tab (or right at the end) takes it, ctrl+n and ctrl+p go
//! through the others that match. `hidden` shows nothing as you type (for a secret whose
//! length should not show either); `password` shows `mask` for each character.
//! `cursorColumn` is where a real terminal cursor goes (`tui.Cursor`).
//!
//! The input takes at most `width` columns, prompt included, and never more than the
//! terminal has (`terminal_width`, from `.resize`): longer text scrolls sideways to keep the
//! cursor in view (`offset` is where the view starts).
//!
//! The cursor moves by grapheme cluster (see `tui.width`), so it never splits a character.
//! The text grows with `gpa`; a keystroke that needs memory that is not there is dropped.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Status = enum { active, submitted, canceled };

/// Checks the text on submit: null to accept it, or a message saying what is wrong.
pub const Validator = *const fn (text: []const u8) ?[]const u8;

const Input = @This();

gpa: Allocator,
text: std.ArrayList(u8) = .empty,
/// Byte offset of the cursor in `text`, always at a cluster boundary.
cursor: usize = 0,
prompt: []const u8 = "> ",
/// Shown, dimmed, while the text is empty.
placeholder: []const u8 = "",
/// Show `mask` for each character instead of the text.
password: bool = false,
mask: []const u8 = "•",
/// The most characters (grapheme clusters) the text may hold.
char_limit: ?usize = null,
/// The most columns the input takes, prompt and cursor included; longer text scrolls.
/// Null: as wide as the text, up to the terminal. Call `scroll` after changing it.
width: ?usize = null,
/// The columns there are, which bound `width`: the terminal's, from the last resize, or
/// what a parent gives the input (`resize`).
terminal_width: ?usize = null,
/// Byte offset in `text` of the first character shown, when the text is cut.
offset: usize = 0,
validate: ?Validator = null,
/// Whether the cursor is drawn; a model holding several inputs focuses one.
focused: bool = true,
status: Status = .active,
/// What `validate` said about the last submitted text, until the next edit.
message: ?[]const u8 = null,
/// Completions offered as you type: the first that starts with the text (ignoring
/// ASCII case) shows after it.
suggestions: []const []const u8 = &.{},
/// Which of the matching suggestions is offered.
suggestion: usize = 0,
/// Show nothing of the text, not even its length.
hidden: bool = false,
/// The most edits ctrl+z can take back; 0 turns undo off.
undo_limit: usize = 100,
/// The text and cursor before each edit that can be undone, the oldest first.
undo_steps: std.ArrayList(Snapshot) = .empty,
/// The states undone, the latest undone last.
redo_steps: std.ArrayList(Snapshot) = .empty,
/// The last edit and where it left the cursor: another like it there joins its step.
last_edit: Edit = .none,
edit_end: usize = 0,
styles: Styles = .{},
messages: *const tui.Messages = &.english,

pub const Snapshot = struct { text: std.ArrayList(u8), cursor: usize };

/// What an edit was, for joining edits into one undo step.
pub const Edit = enum { none, typing, erasing, other };

pub const Styles = struct {
    prompt: tui.Style = .{ .fg = .{ .indexed = 212 } },
    text: tui.Style = .{},
    placeholder: tui.Style = .{ .fg = .{ .indexed = 240 } },
    cursor: tui.Style = .{ .reverse = true },
    message: tui.Style = .{ .fg = .{ .indexed = 203 } },
    suggestion: tui.Style = .{ .fg = .{ .indexed = 240 } },

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .prompt = theme.accent,
            .text = theme.text,
            .placeholder = theme.muted,
            .cursor = theme.cursor,
            .message = theme.@"error",
            .suggestion = theme.muted,
        };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(input: *Input, theme: tui.Theme) void {
    input.styles = .fromTheme(theme);
}

/// The suggestion on offer, whole, or null when none matches what was typed.
pub fn offered(input: *const Input) ?[]const u8 {
    var index: usize = 0;
    var first: ?[]const u8 = null;
    for (input.suggestions) |candidate| {
        if (!matchesPrefix(candidate, input.value())) continue;
        if (first == null) first = candidate;
        if (index == input.suggestion) return candidate;
        index += 1;
    }
    return first;
}

fn matchCount(input: *const Input) usize {
    var n: usize = 0;
    for (input.suggestions) |candidate| {
        n += @intFromBool(matchesPrefix(candidate, input.value()));
    }
    return n;
}

fn matchesPrefix(candidate: []const u8, typed: []const u8) bool {
    return typed.len > 0 and candidate.len > typed.len and
        std.ascii.startsWithIgnoreCase(candidate, typed);
}

/// Takes the suggestion on offer as the text; returns whether there was one.
pub fn acceptSuggestion(input: *Input) bool {
    const choice = input.offered() orelse return false;
    input.setValue(choice) catch return false;
    input.suggestion = 0;
    return true;
}

/// The column of the cursor in the view: after the prompt and the text before it.
pub fn cursorColumn(input: *const Input) usize {
    const before = input.value()[input.offset..input.cursor];
    return input.promptColumns() + input.shownWidth(before);
}

/// The columns `text` takes as shown: masked, hidden, or as it is.
fn shownWidth(input: *const Input, text: []const u8) usize {
    if (input.hidden) return 0;
    if (input.password) return clusterCount(text) * tui.width.of(input.mask);
    return tui.width.of(text);
}

/// The most columns a row takes; null before a resize, without a `width`.
fn columnLimit(input: *const Input) ?usize {
    return tui.layout.narrower(input.width, input.terminal_width);
}

/// The columns of the prompt, cut when it would leave the text too few.
fn promptColumns(input: *const Input) usize {
    const want = tui.width.of(input.prompt);
    return tui.layout.beside(want, input.columnLimit() orelse return want);
}

/// The columns there are for the text after the prompt, the cursor's included.
fn textColumns(input: *const Input) ?usize {
    const limit = input.columnLimit() orelse return null;
    return @max(limit -| input.promptColumns(), 1);
}

/// Bounds the input by `columns`, the space a parent has for it.
pub fn resize(input: *Input, columns: usize) void {
    input.terminal_width = columns;
    input.scroll();
}

/// Moves `offset` so the cursor shows within the columns there are, keeping as much text in view as
/// fits.
pub fn scroll(input: *Input) void {
    const columns = input.textColumns() orelse {
        input.offset = 0;
        return;
    };
    const text = input.value();
    const at_end = input.cursor == text.len;
    // The cursor takes the character under it, or a column after the text.
    const under = if (at_end)
        1
    else
        input.shownWidth(text[input.cursor..nextBoundary(text, input.cursor)]);
    input.offset = @min(input.offset, input.cursor);
    var shown = input.shownWidth(text[input.offset..input.cursor]);
    while (input.offset < input.cursor and shown + under > columns) {
        const next = nextBoundary(text, input.offset);
        shown -= input.shownWidth(text[input.offset..next]);
        input.offset = next;
    }
    // Room to spare: bring back text from the left.
    var tail = input.shownWidth(text[input.offset..]) + @intFromBool(at_end);
    while (input.offset > 0) {
        const before = previousBoundary(text, input.offset);
        const columns_before = input.shownWidth(text[before..input.offset]);
        if (tail + columns_before > columns) break;
        tail += columns_before;
        input.offset = before;
    }
}

/// Frees the text and the undo history.
pub fn deinit(input: *Input) void {
    input.text.deinit(input.gpa);
    for (input.undo_steps.items) |*step| step.text.deinit(input.gpa);
    for (input.redo_steps.items) |*step| step.text.deinit(input.gpa);
    input.undo_steps.deinit(input.gpa);
    input.redo_steps.deinit(input.gpa);
    input.* = undefined;
}

/// The text typed so far.
pub fn value(input: *const Input) []const u8 {
    return input.text.items;
}

/// Replaces the text (cut to `char_limit`) and puts the cursor at its end, as one
/// step ctrl+z takes back.
pub fn setValue(input: *Input, text: []const u8) Allocator.Error!void {
    input.remember(.other);
    input.text.clearRetainingCapacity();
    input.cursor = 0;
    input.offset = 0;
    try input.insertAs(text, .none);
}

/// Inserts `text` at the cursor, as much of it as `char_limit` allows. Line breaks and
/// tabs become spaces; other control characters and escapes are dropped.
pub fn insert(input: *Input, text: []const u8) Allocator.Error!void {
    return input.insertAs(text, .other);
}

/// `insert`, recorded for undo as `kind` (`.none`: not recorded).
fn insertAs(input: *Input, text: []const u8, kind: Edit) Allocator.Error!void {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(input.gpa);
    var room = if (input.char_limit) |limit| limit -| clusterCount(input.value()) else null;
    var it: tui.width.Iterator = .init(text);
    while (it.next()) |cluster| {
        if (room) |left| {
            if (left == 0) break;
        }
        const bytes = sanitize(cluster) orelse continue;
        try clean.appendSlice(input.gpa, bytes);
        if (room) |*left| left.* -= 1;
    }
    input.message = null;
    if (clean.items.len == 0) return;
    input.remember(kind);
    try input.text.insertSlice(input.gpa, input.cursor, clean.items);
    input.cursor += clean.items.len;
    input.edit_end = input.cursor;
    input.scroll();
}

/// Records the text before an edit of `kind`, unless it continues the last edit (the
/// same kind of typing or erasing, where that one left the cursor). A new step
/// forgets what was undone. Without memory for it, the edit goes unrecorded.
fn remember(input: *Input, kind: Edit) void {
    if (kind == .none or input.undo_limit == 0) return;
    const joins = kind != .other and kind == input.last_edit and
        input.cursor == input.edit_end;
    input.last_edit = kind;
    if (joins) return;
    for (input.redo_steps.items) |*step| step.text.deinit(input.gpa);
    input.redo_steps.clearRetainingCapacity();
    input.undo_steps.ensureUnusedCapacity(input.gpa, 1) catch return;
    const copy = input.gpa.dupe(u8, input.value()) catch return;
    if (input.undo_steps.items.len >= input.undo_limit) {
        var oldest = input.undo_steps.orderedRemove(0);
        oldest.text.deinit(input.gpa);
    }
    const step: Snapshot = .{ .text = .fromOwnedSlice(copy), .cursor = input.cursor };
    input.undo_steps.appendAssumeCapacity(step);
}

/// Takes back the last edit step; returns whether there was one.
pub fn undo(input: *Input) bool {
    return input.swapStep(&input.undo_steps, &input.redo_steps);
}

/// Makes again the last step undone; returns whether there was one.
pub fn redo(input: *Input) bool {
    return input.swapStep(&input.redo_steps, &input.undo_steps);
}

/// Restores the last state in `from`, keeping the current one in `to`.
fn swapStep(input: *Input, from: *std.ArrayList(Snapshot), to: *std.ArrayList(Snapshot)) bool {
    if (from.items.len == 0) return false;
    to.ensureUnusedCapacity(input.gpa, 1) catch return false;
    const step = from.pop().?;
    to.appendAssumeCapacity(.{ .text = input.text, .cursor = input.cursor });
    input.text = step.text;
    input.cursor = step.cursor;
    input.last_edit = .none;
    input.message = null;
    input.offset = 0;
    input.scroll();
    return true;
}

fn sanitize(cluster: tui.width.Cluster) ?[]const u8 {
    if (cluster.escape) return null;
    return switch (cluster.bytes[0]) {
        '\n', '\r', '\t' => " ",
        0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => null,
        else => cluster.bytes,
    };
}

pub fn update(input: *Input, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| {
            if (key.matches("enter")) return input.submit();
            if (key.matches("esc")) {
                input.status = .canceled;
                return .quit;
            }
            // The terminal let the paste key through: read the clipboard.
            if (key.matches("ctrl+v")) return .paste;
            _ = input.handleKey(key);
        },
        .paste => |text| input.insert(text) catch {},
        .resize => |size| input.resize(size.width),
        else => {},
    }
    return .none;
}

/// Checks the text with `validate`: submits and quits when it passes, shows the
/// message otherwise.
pub fn submit(input: *Input) tui.Cmd {
    if (!input.check()) return .none;
    input.status = .submitted;
    return .quit;
}

/// Runs `validate`, recording its message; returns whether the text passes.
pub fn check(input: *Input) bool {
    const validate = input.validate orelse return true;
    input.message = validate(input.value());
    return input.message == null;
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): a typed line,
/// hidden when `password` or `hidden`, labeled by the prompt (or the placeholder, or
/// "Text"); an empty answer keeps the text. An answer `validate` refuses is asked again
/// after its message. Sets `status`; false (canceled) at the end of input.
/// Takes its words from `messages`.
pub fn useMessages(input: *Input, messages: *const tui.Messages) void {
    input.messages = messages;
}

pub fn askPlainly(input: *Input, lines: *tui.plain.Lines) !bool {
    input.status = .canceled;
    const prompt = std.mem.trim(u8, input.prompt, " >");
    const label = if (prompt.len > 0) prompt else if (input.placeholder.len > 0)
        input.placeholder
    else
        input.messages.text_label;
    var problem: ?[]const u8 = null;
    while (true) : (problem = input.message) {
        const secret = input.password or input.hidden;
        const answer = try lines.ask(label, problem, secret) orelse return false;
        if (answer.len > 0) try input.setValue(answer);
        if (input.check()) break;
    }
    input.status = .submitted;
    return true;
}

/// Applies an editing or movement key; returns whether the key was one. Enter and esc
/// are not: the caller decides what they mean.
pub fn handleKey(input: *Input, key: tui.input.Key) bool {
    defer input.scroll();
    if (input.suggestions.len > 0) {
        const at_end = input.cursor == input.text.items.len;
        if (key.matches("tab") or (at_end and key.matches("right"))) {
            if (input.acceptSuggestion()) return true;
        }
        if (key.matches("ctrl+n") or key.matches("ctrl+p")) {
            const count = input.matchCount();
            if (count > 0) {
                input.suggestion = if (key.matches("ctrl+n"))
                    (input.suggestion + 1) % count
                else
                    (input.suggestion + count - 1) % count;
            }
            return true;
        }
    }
    defer if (input.suggestion >= @max(input.matchCount(), 1)) {
        input.suggestion = 0;
    };
    if (key.printable()) |c| {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(c, &buffer) catch return true;
        // A word typed after a space is a new undo step.
        const text = input.value();
        if (c != ' ' and input.cursor > 0 and text[input.cursor - 1] == ' ') {
            input.last_edit = .none;
        }
        input.insertAs(buffer[0..len], .typing) catch {};
    } else if (key.matches("ctrl+z")) {
        _ = input.undo();
    } else if (key.matches("ctrl+y") or key.matches("ctrl+Z")) {
        // The decoder reports ctrl+shift+z as ctrl+Z.
        _ = input.redo();
    } else if (key.matches("left") or key.matches("ctrl+b")) {
        input.cursor = previousBoundary(input.value(), input.cursor);
    } else if (key.matches("right") or key.matches("ctrl+f")) {
        input.cursor = nextBoundary(input.value(), input.cursor);
    } else if (key.matches("alt+left") or key.matches("alt+b")) {
        input.cursor = wordStart(input.value(), input.cursor);
    } else if (key.matches("alt+right") or key.matches("alt+f")) {
        input.cursor = wordEnd(input.value(), input.cursor);
    } else if (key.matches("home") or key.matches("ctrl+a")) {
        input.cursor = 0;
    } else if (key.matches("end") or key.matches("ctrl+e")) {
        input.cursor = input.text.items.len;
    } else if (key.matches("backspace")) {
        input.erase(previousBoundary(input.value(), input.cursor), input.cursor, .erasing);
    } else if (key.matches("delete") or key.matches("ctrl+d")) {
        input.erase(input.cursor, nextBoundary(input.value(), input.cursor), .erasing);
    } else if (key.matches("ctrl+w") or key.matches("alt+backspace")) {
        input.erase(wordStart(input.value(), input.cursor), input.cursor, .other);
    } else if (key.matches("ctrl+u")) {
        input.erase(0, input.cursor, .other);
    } else if (key.matches("ctrl+k")) {
        input.erase(input.cursor, input.text.items.len, .other);
    } else return false;
    return true;
}

/// Removes `text[from..to]` and leaves the cursor at `from`.
fn erase(input: *Input, from: usize, to: usize, kind: Edit) void {
    input.message = null;
    if (from == to) return;
    input.remember(kind);
    input.text.replaceRangeAssumeCapacity(from, to - from, &.{});
    input.cursor = from;
    input.edit_end = from;
}

pub fn view(input: *const Input, w: *Writer) Writer.Error!void {
    try writePrompt(w, input.prompt, input.styles.prompt, input.promptColumns());
    if (input.text.items.len == 0) {
        try input.writePlaceholder(w);
    } else {
        try input.writeText(w);
    }
    if (input.message) |message| {
        try w.writeByte('\n');
        try input.styles.message.paintWrapped(w, message, input.columnLimit());
    }
}

/// Writes `prompt`, cut to exactly `columns` when it is wider, so the cursor is where
/// `cursorColumn` says.
pub fn writePrompt(
    w: *Writer,
    prompt: []const u8,
    style: tui.Style,
    columns: usize,
) Writer.Error!void {
    if (tui.width.of(prompt) <= columns) return style.paint(w, prompt);
    try style.writeSgr(w);
    try tui.width.cut(w, prompt, 0, columns);
    if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
}

fn writePlaceholder(input: *const Input, w: *Writer) Writer.Error!void {
    const columns = input.textColumns() orelse std.math.maxInt(usize);
    const placeholder = fitting(input.placeholder, columns);
    if (!input.focused) return input.styles.placeholder.paint(w, placeholder);
    const first = nextBoundary(placeholder, 0);
    try input.styles.cursor.paint(w, if (first == 0) " " else placeholder[0..first]);
    try input.styles.placeholder.paint(w, placeholder[first..]);
}

/// The longest start of `text` whose whole characters take at most `columns`.
fn fitting(text: []const u8, columns: usize) []const u8 {
    var it: tui.width.Iterator = .init(text);
    var used: usize = 0;
    var end: usize = 0;
    while (it.next()) |cluster| {
        if (used + cluster.width > columns) break;
        used += cluster.width;
        end = it.index;
    }
    return text[0..end];
}

fn writeText(input: *const Input, w: *Writer) Writer.Error!void {
    const text = input.value();
    if (input.hidden) {
        if (input.focused) try input.styles.cursor.paint(w, " ");
        return;
    }
    // Within a width, what fits from `offset`, and the cursor's column after it.
    var left = input.textColumns() orelse std.math.maxInt(usize);
    var it: tui.width.Iterator = .{ .bytes = text, .index = input.offset };
    var start = input.offset;
    while (it.next()) |cluster| : (start = it.index) {
        const shown = if (input.password) input.mask else cluster.bytes;
        const columns = tui.width.of(shown);
        if (columns > left) break;
        left -= columns;
        const style = if (input.focused and start == input.cursor)
            input.styles.cursor
        else
            input.styles.text;
        try style.paint(w, shown);
    }
    // The rest of the suggestion on offer, its first character under the cursor.
    const rest = fitting(if (input.offered()) |choice| choice[text.len..] else "", left);
    if (input.focused and input.cursor == text.len) {
        const first = nextBoundary(rest, 0);
        try input.styles.cursor.paint(w, if (first == 0) " " else rest[0..first]);
        try input.styles.suggestion.paint(w, rest[first..]);
    } else {
        try input.styles.suggestion.paint(w, rest);
    }
}

/// The number of grapheme clusters in `text`.
pub fn clusterCount(text: []const u8) usize {
    var count: usize = 0;
    var it: tui.width.Iterator = .init(text);
    while (it.next()) |_| count += 1;
    return count;
}

/// The cluster boundary before `index`, or 0.
pub fn previousBoundary(text: []const u8, index: usize) usize {
    var it: tui.width.Iterator = .init(text);
    var last: usize = 0;
    while (it.index < index) {
        last = it.index;
        _ = it.next() orelse break;
    }
    return last;
}

/// The cluster boundary after `index`, or the end of `text`.
pub fn nextBoundary(text: []const u8, index: usize) usize {
    var it: tui.width.Iterator = .{ .bytes = text, .index = index };
    _ = it.next();
    return it.index;
}

/// The start of the word before `index`: back over spaces, then over the word.
pub fn wordStart(text: []const u8, index: usize) usize {
    var i = index;
    while (i > 0 and text[i - 1] == ' ') i -= 1;
    while (i > 0 and text[i - 1] != ' ') i -= 1;
    return i;
}

/// The end of the word after `index`: forward over spaces, then over the word.
pub fn wordEnd(text: []const u8, index: usize) usize {
    var i = index;
    while (i < text.len and text[i] == ' ') i += 1;
    while (i < text.len and text[i] != ' ') i += 1;
    return i;
}

const testing = std.testing;
const Driver = tui.testing.Driver(Input);

test "asked plainly: a typed line, asked again until it is valid" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("a b\nada\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    const noSpaces = struct {
        fn check(text: []const u8) ?[]const u8 {
            return if (std.mem.indexOfScalar(u8, text, ' ') != null) "no spaces" else null;
        }
    }.check;
    var input: Input = .{ .gpa = testing.allocator, .placeholder = "Name", .validate = noSpaces };
    defer input.deinit();
    try testing.expect(try input.askPlainly(&lines));
    try testing.expectEqual(Status.submitted, input.status);
    try testing.expectEqualStrings("ada", input.value());
    try testing.expectEqualStrings("Name: no spaces\nName: ", out.written());
    try testing.expect(!try input.askPlainly(&lines));
    try testing.expectEqual(Status.canceled, input.status);
}

test "suggestions show, cycle, and are taken with tab" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .prompt = "",
        .suggestions = &.{ "apple", "apricot", "banana" },
        .styles = .{ .cursor = .{}, .suggestion = .{} },
    }, .{});
    defer d.deinit();
    try d.typeText("ap");
    try d.expectFrame("apple");
    try d.press("ctrl+n");
    try d.expectFrame("apricot");
    try d.press("tab");
    try testing.expectEqualStrings("apricot", d.model().value());
    try testing.expectEqual(7, d.model().cursorColumn());
}

test "width scrolls the text sideways to keep the cursor in view" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .width = 7,
        .placeholder = "Type something",
        .styles = .{ .cursor = .{}, .prompt = .{}, .placeholder = .{} },
    }, .{});
    defer d.deinit();
    try d.expectFrame("> Type ");
    try d.typeText("abcdefg");
    // Five columns after the prompt: four letters and the cursor.
    try d.expectFrame("> defg ");
    try testing.expectEqual(6, d.model().cursorColumn());
    try d.press("home");
    try d.expectFrame("> abcde");
    try testing.expectEqual(2, d.model().cursorColumn());
    try d.press("end");
    try d.press("backspace");
    // Room again: the text moves back into view.
    try d.expectFrame("> cdef ");
    // Off the end, the cursor needs no column of its own.
    d.model().password = true;
    try d.press("left");
    try d.expectFrame("> •••••");
    try testing.expectEqual(6, d.model().cursorColumn());
}

test "hidden input shows nothing" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .hidden = true,
        .styles = .{ .cursor = .{}, .prompt = .{} },
    }, .{});
    defer d.deinit();
    try d.typeText("secret");
    try d.expectFrame(">  ");
    try testing.expectEqual(2, d.model().cursorColumn());
}

fn startInput(d: *Driver, input: Input) !void {
    d.* = try .init(testing.allocator, input, .{});
}

fn finish(d: *Driver) void {
    d.deinit();
}

test "typing, moving, and erasing" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.expectFrame(">  ");
    try d.typeText("helo");
    try d.expectFrame("> helo ");
    try d.press("left");
    try d.typeText("l");
    try testing.expectEqualStrings("hello", d.model().value());
    try testing.expectEqual(4, d.model().cursor);
    try d.press("home");
    try d.press("delete");
    try d.press("end");
    try d.press("backspace");
    try testing.expectEqualStrings("ell", d.model().value());
    try d.press("ctrl+a");
    try d.press("right");
    try d.press("ctrl+k");
    try testing.expectEqualStrings("e", d.model().value());
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
}

test "word movement and erasing" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.typeText("one two  three");
    try d.press("alt+left");
    try testing.expectEqual(9, d.model().cursor);
    try d.press("alt+b");
    try testing.expectEqual(4, d.model().cursor);
    try d.press("alt+right");
    try testing.expectEqual(7, d.model().cursor);
    try d.press("ctrl+w");
    try testing.expectEqualStrings("one   three", d.model().value());
    try d.press("end");
    try d.press("ctrl+u");
    try testing.expectEqualStrings("", d.model().value());
}

test "the cursor moves by whole characters" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.typeText("a中é");
    try d.press("left");
    try testing.expectEqual(4, d.model().cursor);
    try d.press("left");
    try testing.expectEqual(1, d.model().cursor);
    try d.press("delete");
    try testing.expectEqualStrings("aé", d.model().value());
    try d.expectFrame("> aé");
}

test "the cursor is drawn in reverse video" {
    var buffer: [128]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var input: Input = .{ .gpa = testing.allocator, .styles = .{ .prompt = .{} } };
    defer input.deinit();
    try input.setValue("ab");
    input.cursor = 1;
    try input.view(&w);
    try testing.expectEqualStrings("> a\x1b[7mb\x1b[0m", w.buffered());
}

test "placeholder and password" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator, .placeholder = "secret", .password = true });
    defer finish(&d);
    try d.expectFrame("> secret");
    try d.typeText("hunter2");
    try d.expectFrame("> ••••••• ");
    try testing.expectEqualStrings("hunter2", d.model().value());
}

test "char_limit stops typing and cuts pastes" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator, .char_limit = 3 });
    defer finish(&d);
    try d.typeText("abcd");
    try testing.expectEqualStrings("abc", d.model().value());
    try d.press("home");
    try d.press("delete");
    try d.paste("xyz");
    try testing.expectEqualStrings("xbc", d.model().value());
}

test "a paste keeps to one line" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.paste("one\ntwo\tthree\x07");
    try testing.expectEqualStrings("one two three", d.model().value());
}

test "ctrl+v reads the clipboard where the terminal did not paste" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.press("ctrl+v");
    try d.feed("\x1b]52;c;aGkK\x07\x1b[?62;22c"); // the terminal's answer: "hi\n"
    try testing.expectEqualStrings("hi ", d.model().value());
}

fn notEmpty(text: []const u8) ?[]const u8 {
    return if (text.len == 0) "required" else null;
}

test "validation blocks submit and shows its message until the next edit" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator, .validate = notEmpty });
    defer finish(&d);
    try d.press("enter");
    try testing.expect(!d.done());
    try d.expectFrame(">  \nrequired");
    try d.typeText("x");
    try d.expectFrame("> x ");
    try d.press("enter");
    try testing.expect(d.done());
}

test "esc cancels" {
    var d: Driver = undefined;
    try startInput(&d, .{ .gpa = testing.allocator });
    defer finish(&d);
    try d.typeText("abc");
    try d.press("esc");
    try testing.expect(d.done());
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "setValue and an unfocused input" {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var input: Input = .{ .gpa = testing.allocator, .focused = false, .prompt = "" };
    defer input.deinit();
    try input.setValue("ready");
    try testing.expectEqual(5, input.cursor);
    try input.view(&w);
    try testing.expectEqualStrings("ready", w.buffered());
}

test "boundaries and words" {
    try testing.expectEqual(0, previousBoundary("abc", 0));
    try testing.expectEqual(1, previousBoundary("a中", 4));
    try testing.expectEqual(4, nextBoundary("a中", 1));
    try testing.expectEqual(4, nextBoundary("a中", 4));
    try testing.expectEqual(3, clusterCount("a中é"));
    try testing.expectEqual(4, wordStart("ab  cd", 6));
    try testing.expectEqual(0, wordStart("ab  cd", 4));
    try testing.expectEqual(6, wordEnd("ab  cd", 2));
}

test "typing undoes a word at a time, and redo puts it back, cursor included" {
    var d: Driver = try .init(testing.allocator, .{ .gpa = testing.allocator }, .{});
    defer finish(&d);
    try d.typeText("hello big world");
    try d.press("ctrl+z");
    try testing.expectEqualStrings("hello big ", d.model().value());
    try testing.expectEqual(10, d.model().cursor);
    try d.press("ctrl+z");
    try d.press("ctrl+z");
    try testing.expectEqualStrings("", d.model().value());
    try testing.expect(!d.model().undo());
    try d.press("ctrl+y");
    try testing.expectEqualStrings("hello ", d.model().value());
    try testing.expectEqual(6, d.model().cursor);
    try d.press("ctrl+Z"); // ctrl+shift+z
    try testing.expectEqualStrings("hello big ", d.model().value());
}

test "undo returns the cursor to where the edit was, and a move starts a new step" {
    var d: Driver = try .init(testing.allocator, .{ .gpa = testing.allocator }, .{});
    defer finish(&d);
    try d.typeText("abcd");
    try d.press("home");
    try d.typeText("xy");
    try d.press("end");
    try d.press("backspace");
    try d.press("backspace");
    try testing.expectEqualStrings("xyab", d.model().value());
    try d.press("ctrl+z"); // both backspaces
    try testing.expectEqualStrings("xyabcd", d.model().value());
    try testing.expectEqual(6, d.model().cursor);
    try d.press("ctrl+z");
    try testing.expectEqualStrings("abcd", d.model().value());
    try testing.expectEqual(0, d.model().cursor);
}

test "a new edit forgets what was undone" {
    var d: Driver = try .init(testing.allocator, .{ .gpa = testing.allocator }, .{});
    defer finish(&d);
    try d.typeText("one two");
    try d.press("ctrl+z");
    try d.typeText("x");
    try testing.expect(!d.model().redo());
    try testing.expectEqualStrings("one x", d.model().value());
}

test "a paste and a ctrl+w are one step each" {
    var d: Driver = try .init(testing.allocator, .{ .gpa = testing.allocator }, .{});
    defer finish(&d);
    try d.typeText("a");
    try d.paste("bc de");
    try d.typeText("f");
    try d.press("ctrl+w");
    try testing.expectEqualStrings("abc ", d.model().value());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("abc def", d.model().value());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("abc de", d.model().value());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("a", d.model().value());
}

test "undo_limit keeps the latest steps, and 0 turns undo off" {
    var input: Input = .{ .gpa = testing.allocator, .undo_limit = 2 };
    defer input.deinit();
    try input.setValue("a");
    try input.setValue("b");
    try input.setValue("c");
    try testing.expect(input.undo());
    try testing.expect(input.undo());
    try testing.expect(!input.undo());
    try testing.expectEqualStrings("a", input.value());

    var off: Input = .{ .gpa = testing.allocator, .undo_limit = 0 };
    defer off.deinit();
    try off.setValue("a");
    try testing.expect(!off.undo());
    try testing.expectEqualStrings("a", off.value());
}

test "without a width, a long paste scrolls within the terminal, the cursor in view" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .styles = .{ .prompt = .{}, .cursor = .{} },
    }, .{ .program = .{ .size = .{ .width = 12, .height = 4 } } });
    defer d.deinit();
    try d.paste("0123456789 中文字 end");
    try d.expectFrame("> 文字 end ");
    try testing.expectEqual(10, d.model().cursorColumn());
    try d.press("home");
    try d.expectFrame("> 0123456789");
    try testing.expectEqual(2, d.model().cursorColumn());
    // A width past the terminal's is the terminal's.
    d.model().width = 50;
    try d.press("end");
    try d.expectFrame("> 文字 end ");
    try d.resize(.{ .width = 40, .height = 4 });
    try d.expectFrame("> 0123456789 中文字 end ");
}

test "a long prompt leaves room for the text, and a message wraps" {
    var d: Driver = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .prompt = "Your full name: ",
        .styles = .{ .prompt = .{}, .cursor = .{}, .message = .{} },
        .validate = struct {
            fn no(_: []const u8) ?[]const u8 {
                return "not a name we know";
            }
        }.no,
    }, .{ .program = .{ .size = .{ .width = 10, .height = 6 } } });
    defer d.deinit();
    try d.typeText("Grace");
    try d.press("enter");
    try d.expectFrame("Your face \nnot a name\nwe know");
    try testing.expectEqual(9, d.model().cursorColumn());
}
