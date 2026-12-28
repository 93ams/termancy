//! A code editor: a `textarea` with syntax highlighting (`term.highlight`: a built-in
//! language or a TextMate grammar), line numbers, a column of signs for diagnostics the
//! program gives it (the cursor's line's message under the text), the bracket matching the
//! one at the cursor, auto-indent, soft tabs, and find and replace (ctrl+f, ctrl+r).
//!
//! ```zig
//! var editor: Editor = .init(gpa);
//! defer editor.deinit();
//! editor.setSyntax(.{ .language = tui.term.highlight.language("zig").? });
//! try editor.setValue(source);
//! editor.diagnostics = &.{.{ .line = 3, .severity = .@"error", .message = "expected ';'" }};
//! ```
//!
//! Keys are the textarea's (ctrl+d submits, esc cancels), and (`keys`): enter starts a new
//! line indented as the one before, a level more after an opening bracket; tab inserts
//! spaces to the next multiple of `indent`'s width, or with an `indent` of a tab, a tab. The
//! editor's own text is the textarea's (`area`), so it edits, undoes, and searches as the
//! textarea does; it only draws over it (`Textarea.viewWith`) and adds keys.
//!
//! Highlighting is redone after each change, from what changed on: the text as last
//! highlighted is kept to find the first and last bytes that differ. A built-in language
//! is lexed again from the start of a line at or before the change, until a token starts a
//! line after it where the old tokens had one too; from there the old tokens stand,
//! moved. A grammar's state is kept every `state_lines` lines: it runs from the last one
//! before the change to one after it that it reaches the same, and no further than the end
//! of the last line on screen otherwise (all of the text without `area.height`).
//!
//! With `fit`, the editor takes the terminal's size, less a line for messages and the
//! search bar's lines while it is open. `area.width` does not count the signs, two columns
//! more.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const highlight = tui.term.highlight;
const Textarea = @import("textarea.zig");

const Editor = @This();

/// The text and its editing: the editor draws it.
area: Textarea,
/// What the text is highlighted as; change it with `setSyntax`. Null: plain text.
syntax: ?highlight.Syntax = null,
/// The colors of the code.
code_theme: highlight.Theme = .charm,
/// One level of indent, spaces or a tab: what tab inserts (spaces to its width) and enter adds
/// after an opening bracket.
indent: []const u8 = "    ",
/// Marks the program puts on lines; borrowed.
diagnostics: []const Diagnostic = &.{},
/// Draw the column of signs.
signs: bool = true,
/// Take the terminal's size on a resize.
fit: bool = false,
/// The terminal's size, from the last resize.
screen: ?tui.Size = null,
/// The tokens of the text, in order, as last highlighted.
spans: std.ArrayList(Span) = .empty,
/// The text `spans` were made from.
highlighted: std.ArrayList(u8) = .empty,
/// With a grammar: the bytes from the start `spans` cover.
covered: usize = 0,
/// With a grammar: what runs it, and its states at lines in `covered`, in order.
tokenizer: ?highlight.Grammar.Tokenizer = null,
states: std.ArrayList(State) = .empty,
/// The bracket at (or before) the cursor and the one that matches it.
brackets: ?[2]usize = null,
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},

/// A mark on a line, from the program: a compiler's error, a linter's warning.
pub const Diagnostic = struct {
    /// From 0.
    line: usize,
    severity: Severity,
    message: []const u8,
};

pub const Severity = enum { info, warning, @"error" };

/// A token: bytes `start` to `end` of the text, of `kind`.
pub const Span = struct { start: usize, end: usize, kind: highlight.Kind };

/// The regions a grammar has open at `at`, where a line starts.
pub const State = struct { at: usize, stack: []highlight.Grammar.Tokenizer.Frame };

pub const Action = enum { indent, newline };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"tab"}, .action = .indent, .help = "indent" },
    .{ .keys = &.{ "enter", "ctrl+j" }, .action = .newline },
} };

pub const Styles = struct {
    /// The two brackets that match.
    bracket: tui.Style = tui.Theme.default.selected,
    info: tui.Style = tui.Theme.default.info,
    warning: tui.Style = tui.Theme.default.warning,
    @"error": tui.Style = tui.Theme.default.@"error",

    /// The brackets `selected`; signs and messages in `info`, `warning`, and `error`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .bracket = theme.selected,
            .info = theme.info,
            .warning = theme.warning,
            .@"error" = theme.@"error",
        };
    }

    fn of(styles: Styles, severity: Severity) tui.Style {
        return switch (severity) {
            inline else => |s| @field(styles, @tagName(s)),
        };
    }
};

/// The columns the signs take.
const sign_width = 2;
/// The most lines from one of the grammar's states kept to the next.
const state_lines = 64;

/// An empty editor with line numbers. Free with `deinit`.
pub fn init(gpa: Allocator) Editor {
    return .{ .area = .{ .gpa = gpa, .prompt = "", .line_numbers = true, .searchable = true } };
}

pub fn deinit(ed: *Editor) void {
    const gpa = ed.area.gpa;
    ed.forget();
    ed.area.deinit();
    ed.spans.deinit(gpa);
    ed.highlighted.deinit(gpa);
    ed.states.deinit(gpa);
    ed.* = undefined;
}

/// Takes its styles, and the textarea's, from `theme`; the code keeps `code_theme`.
pub fn useTheme(ed: *Editor, theme: tui.Theme) void {
    ed.styles = .fromTheme(theme);
    ed.area.useTheme(theme);
}

pub fn useMessages(ed: *Editor, messages: *const tui.Messages) void {
    ed.area.useMessages(messages);
}

/// The text.
pub fn value(ed: *const Editor) []const u8 {
    return ed.area.value();
}

/// Replaces the text, as one step undo takes back, and highlights it. It keeps its
/// tabs and line breaks: see `Textarea.setValue` before writing `value` back to a file.
pub fn setValue(ed: *Editor, text: []const u8) Allocator.Error!void {
    try ed.area.setValue(text);
    ed.refresh();
}

/// Highlights the text as `syntax` (null: plain) from now on.
pub fn setSyntax(ed: *Editor, syntax: ?highlight.Syntax) void {
    ed.syntax = syntax;
    ed.forget();
    ed.refresh();
}

/// Forgets the highlighting: the next starts anew.
fn forget(ed: *Editor) void {
    ed.spans.clearRetainingCapacity();
    ed.highlighted.clearRetainingCapacity();
    ed.covered = 0;
    if (ed.tokenizer) |*tokenizer| tokenizer.deinit();
    ed.tokenizer = null;
    ed.dropStates(0, ed.states.items.len);
}

/// Takes the states `from` to `to` out.
fn dropStates(ed: *Editor, from: usize, to: usize) void {
    for (ed.states.items[from..to]) |state| ed.area.gpa.free(state.stack);
    ed.states.replaceRangeAssumeCapacity(from, to - from, &.{});
}

/// Asks plainly as the textarea does.
pub fn askPlainly(ed: *Editor, lines: *tui.plain.Lines) !bool {
    return ed.area.askPlainly(lines);
}

pub fn update(ed: *Editor, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| if (!ed.area.searching()) {
            if (ed.keys.match(key)) |action| {
                ed.apply(action) catch {};
                ed.refresh();
                return .none;
            }
        },
        .resize => |size| ed.screen = size,
        else => {},
    }
    var passed = msg;
    if (msg == .resize) {
        passed.resize.width -|= sign_width * @as(u16, @intFromBool(ed.signs));
        passed.resize.height -|= 1; // the line for messages
    }
    const cmd = ed.area.update(passed);
    ed.refresh();
    return cmd;
}

/// With `fit`, sizes the textarea to the screen less the signs, the line for messages,
/// and the search bar's lines.
fn fitScreen(ed: *Editor) void {
    const size = ed.screen orelse return;
    if (!ed.fit) return;
    var bar: usize = 0;
    if (ed.area.searching()) bar = if (ed.area.search.?.replacing) 2 else 1;
    ed.area.width = size.width -| ed.signWidth();
    ed.area.height = @max(size.height -| 1 -| bar, 1);
    ed.area.scroll();
}

/// Does `action`, as its key would.
pub fn apply(ed: *Editor, action: Action) Allocator.Error!void {
    const text = ed.area.value();
    const line = Textarea.lineOf(text, ed.area.cursor);
    const before = text[line.start..ed.area.cursor];
    var insert: std.ArrayList(u8) = .empty;
    defer insert.deinit(ed.area.gpa);
    const gpa = ed.area.gpa;
    switch (action) {
        .indent => {
            const unit = @max(tui.width.of(ed.indent), 1);
            if (std.mem.indexOfNone(u8, ed.indent, " ") != null) {
                try insert.appendSlice(gpa, ed.indent);
            } else {
                try insert.appendNTimes(gpa, ' ', unit - tui.width.of(before) % unit);
            }
        },
        .newline => {
            const lead = before[0 .. std.mem.indexOfNone(u8, before, " \t") orelse before.len];
            try insert.append(gpa, '\n');
            try insert.appendSlice(gpa, lead);
            const last = std.mem.trimEnd(u8, before, " \t");
            const bracket = if (last.len > 0) last[last.len - 1] else ' ';
            const opens = std.mem.indexOfScalar(u8, "([{", bracket) != null;
            if (opens and !ed.inText(line.start + last.len - 1, ed.current())) {
                try insert.appendSlice(gpa, ed.indent);
            }
        },
    }
    try ed.area.insert(insert.items);
}

/// Highlights the text again where it changed, and finds the brackets at the cursor.
/// `update` and `setValue` call it; call it after changing `area` yourself.
pub fn refresh(ed: *Editor) void {
    ed.rehighlight() catch ed.forget();
    ed.brackets = ed.matchBrackets();
    ed.fitScreen();
}

fn rehighlight(ed: *Editor) Allocator.Error!void {
    const gpa = ed.area.gpa;
    const text = ed.area.value();
    const syntax = ed.syntax orelse {
        ed.spans.clearRetainingCapacity();
        return;
    };
    switch (syntax) {
        .language => |lang| try ed.relex(lang, text),
        .grammar => |grammar| try ed.retokenize(grammar, text),
    }
    ed.highlighted.clearRetainingCapacity();
    try ed.highlighted.appendSlice(gpa, text);
}

/// Where a text differs from the one before: its bytes `start` to `end`, which moved those
/// after them by `delta`.
const Change = struct {
    start: usize,
    end: usize,
    delta: isize,

    /// Null: the texts are the same.
    fn between(old: []const u8, text: []const u8) ?Change {
        const start = std.mem.indexOfDiff(u8, old, text) orelse return null;
        var suffix: usize = 0;
        const most = @min(old.len, text.len) - start;
        while (suffix < most and old[old.len - 1 - suffix] == text[text.len - 1 - suffix]) {
            suffix += 1;
        }
        const delta = @as(isize, @intCast(text.len)) - @as(isize, @intCast(old.len));
        return .{ .start = start, .end = text.len - suffix, .delta = delta };
    }

    /// Where `at`, past the change, was before it.
    fn before(change: Change, at: usize) usize {
        return @intCast(@as(isize, @intCast(at)) - change.delta);
    }

    /// Moves `at`, which was past the change.
    fn move(change: Change, at: *usize) void {
        at.* = @intCast(@as(isize, @intCast(at.*)) + change.delta);
    }
};

/// Puts `fresh` in place of the spans `from` to `to`, and moves those after as `change` did.
fn replaceSpans(
    ed: *Editor,
    from: usize,
    to: usize,
    fresh: []const Span,
    change: Change,
) Allocator.Error!void {
    try ed.spans.replaceRange(ed.area.gpa, from, to - from, fresh);
    for (ed.spans.items[from + fresh.len ..]) |*span| {
        change.move(&span.start);
        change.move(&span.end);
    }
}

/// The first span starting at `at` or after it.
fn spanFrom(ed: *const Editor, at: usize) usize {
    return std.sort.partitionPoint(Span, ed.spans.items, at, struct {
        fn before(i: usize, span: Span) bool {
            return span.start < i;
        }
    }.before);
}

/// Lexes `text` again from a line at or before where it differs from `highlighted`, until
/// the tokens meet the old ones again.
fn relex(ed: *Editor, lang: *const highlight.Language, text: []const u8) Allocator.Error!void {
    const gpa = ed.area.gpa;
    const change = Change.between(ed.highlighted.items, text) orelse return;

    // The last token starting at or before the changed line, back to one that starts a
    // line: the lexer starts there as it did before.
    const spans = ed.spans.items;
    var k = ed.spanFrom(Textarea.lineOf(text, change.start).start + 1) -| 1;
    while (k > 0 and !startsLine(text, spans[k].start)) k -= 1;
    const restart = if (spans.len == 0) 0 else spans[k].start;

    var fresh: std.ArrayList(Span) = .empty;
    defer fresh.deinit(gpa);
    var lexer: highlight.Lexer = .{ .source = text, .language = lang, .index = restart };
    var resume_at: ?usize = null;
    var j = k;
    while (lexer.next()) |token| {
        const start = lexer.index - token.text.len;
        // Past the change, at a line's start where an old token started: the rest is
        // the old tokens, moved.
        if (start > change.end and startsLine(text, start)) {
            const old_start = change.before(start);
            while (j < spans.len and spans[j].start < old_start) j += 1;
            if (j < spans.len and spans[j].start == old_start) {
                resume_at = j;
                break;
            }
        }
        try fresh.append(gpa, .{ .start = start, .end = lexer.index, .kind = token.kind });
    }
    try ed.replaceSpans(k, @max(k, resume_at orelse spans.len), fresh.items, change);
}

fn startsLine(text: []const u8, at: usize) bool {
    return at == 0 or text[at - 1] == '\n';
}

/// Runs `grammar` where `text` differs from `highlighted`, and on to the end of the last
/// line on screen.
fn retokenize(
    ed: *Editor,
    grammar: *const highlight.Grammar,
    text: []const u8,
) Allocator.Error!void {
    if (ed.tokenizer == null) ed.tokenizer = try .init(grammar, ed.area.gpa);
    const want = ed.shownEnd();
    if (Change.between(ed.highlighted.items, text)) |change| {
        if (change.start <= ed.covered) try ed.tokenize(text, change, want);
    }
    const rest: Change = .{ .start = ed.covered, .end = text.len, .delta = 0 };
    if (ed.covered < want) try ed.tokenize(text, rest, want);
}

/// Runs the grammar from the last state before `change` until it is past it and as it was
/// there before, so that what follows stands, moved; or else to `want`.
fn tokenize(ed: *Editor, text: []const u8, change: Change, want: usize) Allocator.Error!void {
    const gpa = ed.area.gpa;
    const t = &ed.tokenizer.?;
    const old = ed.states.items;
    const first = std.sort.partitionPoint(State, old, change.start, struct {
        fn atOrBefore(at: usize, state: State) bool {
            return state.at <= at;
        }
    }.atOrBefore);
    const from = if (first > 0) old[first - 1].at else 0;
    t.stack.clearRetainingCapacity();
    if (first > 0) try t.stack.appendSlice(gpa, old[first - 1].stack);

    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    var states: std.ArrayList(State) = .empty;
    defer states.deinit(gpa);
    errdefer for (states.items) |state| gpa.free(state.stack);
    var sink: Sink = .{ .spans = &spans, .gpa = gpa, .source = text };
    var at = from;
    var next = first;
    var differs = false;
    var lines: usize = 0;
    const met = while (at < text.len) {
        if (at >= want and (at < change.end or differs or next == old.len)) break false;
        const start = at;
        at = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |i| i + 1 else text.len;
        t.line(text[start..at], &sink) catch return error.OutOfMemory;
        lines += 1;
        if (!startsLine(text, at)) break false; // the text's end
        if (at >= change.end) {
            while (next < old.len and old[next].at < change.before(at)) next += 1;
            if (next < old.len and old[next].at == change.before(at)) {
                if (highlight.Grammar.Tokenizer.Frame.same(old[next].stack, t.stack.items)) {
                    break true;
                }
                differs = true;
            }
        }
        if (lines % state_lines == 0) {
            try states.ensureUnusedCapacity(gpa, 1);
            const stack = try gpa.dupe(highlight.Grammar.Tokenizer.Frame, t.stack.items);
            states.appendAssumeCapacity(.{ .at = at, .stack = stack });
        }
    } else false;

    try ed.states.ensureUnusedCapacity(gpa, states.items.len);
    const end = if (met) ed.spanFrom(change.before(at)) else ed.spans.items.len;
    try ed.replaceSpans(ed.spanFrom(from), end, spans.items, change);
    ed.dropStates(first, if (met) next else old.len);
    for (ed.states.items[first..]) |*state| change.move(&state.at);
    ed.states.replaceRangeAssumeCapacity(first, 0, states.items);
    if (met) change.move(&ed.covered) else ed.covered = at;
}

/// Collects a grammar's tokens as spans.
const Sink = struct {
    spans: *std.ArrayList(Span),
    gpa: Allocator,
    source: []const u8,

    pub fn token(sink: *Sink, text: []const u8, scopes: []const []const u8) Writer.Error!void {
        const start = @intFromPtr(text.ptr) - @intFromPtr(sink.source.ptr);
        sink.spans.append(sink.gpa, .{
            .start = start,
            .end = start + text.len,
            .kind = highlight.Grammar.kindOf(scopes),
        }) catch return error.WriteFailed;
    }
};

/// The end of the line holding the last row on screen, its newline included.
fn shownEnd(ed: *const Editor) usize {
    const text = ed.area.value();
    const height = ed.area.height orelse return text.len;
    var rows = ed.area.viewRows();
    var index: usize = 0;
    var end: usize = 0;
    while (rows.next()) |row| : (index += 1) {
        end = row.end;
        if (index + 1 >= ed.area.offset + height) break;
    }
    const line_end = std.mem.indexOfScalarPos(u8, text, end, '\n') orelse return text.len;
    return line_end + 1;
}

/// Whether the spans are of the text as it is now.
fn current(ed: *const Editor) bool {
    if (ed.syntax == null) return false;
    return std.mem.eql(u8, ed.highlighted.items, ed.area.value());
}

/// The kind of the token holding byte `at`, if the spans are current and reach it.
fn kindAt(ed: *const Editor, at: usize) ?highlight.Kind {
    const spans = ed.spans.items;
    const after = std.sort.partitionPoint(Span, spans, at, struct {
        fn atOrBefore(i: usize, span: Span) bool {
            return span.start <= i;
        }
    }.atOrBefore);
    if (after == 0 or spans[after - 1].end <= at) return null;
    return spans[after - 1].kind;
}

/// Whether byte `at` is in a string or a comment, where brackets do not count; `syntax`:
/// the spans are current (`current`).
fn inText(ed: *const Editor, at: usize, syntax: bool) bool {
    if (!syntax) return false;
    return switch (ed.kindAt(at) orelse return false) {
        .string, .escape, .comment => true,
        else => false,
    };
}

/// The bracket at the cursor, or else just before it, and the one matching it.
fn matchBrackets(ed: *const Editor) ?[2]usize {
    const text = ed.area.value();
    const cursor = ed.area.cursor;
    const syntax = ed.current();
    for ([_]?usize{ cursor, std.math.sub(usize, cursor, 1) catch null }) |maybe| {
        const at = maybe orelse continue;
        if (at >= text.len or ed.inText(at, syntax)) continue;
        const partner = ed.partnerOf(text, at, syntax) orelse continue;
        return .{ at, partner };
    }
    return null;
}

/// The bracket matching the one at `at`, nesting counted, those in strings and comments
/// skipped.
// shortcut: looks at most 64 KiB away; index the brackets if files with longer blocks are
// edited.
fn partnerOf(ed: *const Editor, text: []const u8, at: usize, syntax: bool) ?usize {
    const opens = "([{";
    const closes = ")]}";
    const c = text[at];
    const forward = std.mem.indexOfScalar(u8, opens, c) != null;
    const kind = std.mem.indexOfScalar(u8, if (forward) opens else closes, c) orelse return null;
    const other = (if (forward) closes else opens)[kind];
    var depth: usize = 1;
    var i = at;
    var steps: usize = 0;
    while (steps < 64 * 1024) : (steps += 1) {
        if (forward) {
            i += 1;
            if (i >= text.len) return null;
        } else {
            if (i == 0) return null;
            i -= 1;
        }
        if (text[i] != c and text[i] != other) continue;
        if (ed.inText(i, syntax)) continue;
        if (text[i] == c) depth += 1 else depth -= 1;
        if (depth == 0) return i;
    }
    return null;
}

fn signWidth(ed: *const Editor) usize {
    return if (ed.signs) sign_width else 0;
}

/// The worst diagnostic on `line`.
// shortcut: a scan of every diagnostic per row drawn; sort them by line if programs give
// thousands.
pub fn diagnosticOn(ed: *const Editor, line: usize) ?Diagnostic {
    var worst: ?Diagnostic = null;
    for (ed.diagnostics) |d| {
        if (d.line != line) continue;
        if (worst == null or @backingInt(d.severity) > @backingInt(worst.?.severity)) worst = d;
    }
    return worst;
}

/// Where the cursor is on screen, the signs counted.
pub fn cursorPosition(ed: *const Editor) Textarea.Position {
    var position = ed.area.cursorPosition();
    position.column += ed.signWidth();
    return position;
}

/// What the textarea's view asks while the editor draws.
const Drawing = struct {
    ed: *const Editor,
    /// The spans are of the text as it is.
    syntax: bool,

    fn styleAt(context: *const anyopaque, at: usize) ?tui.Style {
        const d: *const Drawing = @ptrCast(@alignCast(context));
        const ed = d.ed;
        if (ed.brackets) |pair| if (at == pair[0] or at == pair[1]) return ed.styles.bracket;
        if (!d.syntax) return null;
        const kind = ed.kindAt(at) orelse return null;
        if (kind == .text) return null;
        return ed.code_theme.styleOf(kind);
    }

    fn writeGutter(context: *const anyopaque, w: *Writer, line: ?usize) Writer.Error!void {
        const d: *const Drawing = @ptrCast(@alignCast(context));
        const found = if (line) |l| d.ed.diagnosticOn(l) else null;
        const diagnostic = found orelse return w.writeAll("  ");
        try d.ed.styles.of(diagnostic.severity).paint(w, sign(diagnostic.severity));
        try w.writeByte(' ');
    }
};

fn sign(severity: Severity) []const u8 {
    return switch (severity) {
        .info => "i",
        .warning => "!",
        .@"error" => "✗",
    };
}

pub fn view(ed: *const Editor, w: *Writer) Writer.Error!void {
    const drawing: Drawing = .{ .ed = ed, .syntax = ed.current() };
    try ed.area.viewWith(w, .{
        .context = &drawing,
        .styleAt = Drawing.styleAt,
        .writeGutter = if (ed.signs) Drawing.writeGutter else null,
    });
    const text = ed.area.value();
    const line = std.mem.count(u8, text[0..ed.area.cursor], "\n");
    const diagnostic = ed.diagnosticOn(line) orelse return;
    try w.writeByte('\n');
    const style = ed.styles.of(diagnostic.severity);
    try style.paint(w, sign(diagnostic.severity));
    try w.writeByte(' ');
    const columns: ?usize = if (ed.screen) |size| size.width -| 2 else null;
    try style.paintCut(w, diagnostic.message, columns);
}

const testing = std.testing;
/// The rounds of the test with random edits under a grammar.
const rounds = 30;
const Driver = tui.testing.Driver(Editor);

/// Every token of `text`, lexed from the start.
fn lexAll(gpa: Allocator, text: []const u8, lang: *const highlight.Language) ![]Span {
    var spans: std.ArrayList(Span) = .empty;
    var lexer: highlight.Lexer = .{ .source = text, .language = lang };
    while (lexer.next()) |token| {
        const start = lexer.index - token.text.len;
        try spans.append(gpa, .{ .start = start, .end = lexer.index, .kind = token.kind });
    }
    return spans.toOwnedSlice(gpa);
}

test "highlighting after each edit is what lexing it all gives" {
    const c = highlight.language("c").?;
    var ed: Editor = .init(testing.allocator);
    defer ed.deinit();
    ed.setSyntax(.{ .language = c });
    try ed.setValue("int a = 1;\nchar *s = \"x\";\nint b = 2;\nreturn a;\n");
    const edits = [_]struct { at: usize, erase: usize, insert: []const u8 }{
        .{ .at = 11, .erase = 0, .insert = "/* opened\n" }, // a comment over lines
        .{ .at = 0, .erase = 0, .insert = "x" },
        .{ .at = 30, .erase = 0, .insert = "*/" }, // and closed
        .{ .at = 4, .erase = 3, .insert = "" },
        .{ .at = 12, .erase = 0, .insert = "\"" }, // a string left open
        .{ .at = 0, .erase = 20, .insert = "" },
    };
    for (edits) |e| {
        const text = ed.area.value();
        const at = @min(e.at, text.len);
        const erase = @min(e.erase, text.len - at);
        try ed.area.text.replaceRange(testing.allocator, at, erase, e.insert);
        ed.area.cursor = 0;
        ed.refresh();
        const expected = try lexAll(testing.allocator, ed.value(), c);
        defer testing.allocator.free(expected);
        try testing.expectEqualSlices(Span, expected, ed.spans.items);
    }
}

test "a keyword in its color, brackets matched, a string's bracket left alone" {
    var ed: Editor = .init(testing.allocator);
    ed.code_theme = .ansi;
    ed.styles.bracket = .{ .underline = true };
    ed.signs = false;
    ed.area.line_numbers = false;
    ed.area.styles = .{ .cursor = .{} };
    ed.setSyntax(.{ .language = highlight.language("zig").? });
    try ed.setValue("const s = f(\")\");");
    var d: Driver = try .init(testing.allocator, ed, .{});
    defer d.deinit();
    try d.expectFrame("const s = f(\")\"); ");
    try expectBytes(&d, "\x1b[35mc\x1b[0m\x1b[35mo");
    try d.press("home");
    for (0..11) |_| try d.press("right");
    // On the "(": it and the last ")" underlined, not the one in the string.
    try testing.expectEqual([2]usize{ 11, 15 }, d.model().brackets.?);
    try expectBytes(&d, "\x1b[4m)\x1b[0m");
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

test "enter keeps the indent, and adds one after an opening bracket; tab to the next stop" {
    var ed: Editor = .init(testing.allocator);
    ed.indent = "  ";
    var d: Driver = try .init(testing.allocator, ed, .{});
    defer d.deinit();
    try d.typeText("fn f() {");
    try d.press("enter");
    try d.typeText("a");
    try d.press("enter");
    try d.typeText("b");
    try testing.expectEqualStrings("fn f() {\n  a\n  b", d.model().value());
    try d.press("tab");
    try testing.expectEqualStrings("fn f() {\n  a\n  b ", d.model().value());
    try d.press("tab");
    try testing.expectEqualStrings("fn f() {\n  a\n  b   ", d.model().value());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("fn f() {\n  a\n  b ", d.model().value());
}

test "a file's tabs and line breaks stay, and an indent of a tab is one" {
    const source = "all:\r\n\tcc a.c\r\n\r\nf() {\r\n\tx  \t// y\r\n}\r\n";
    var ed: Editor = .init(testing.allocator);
    ed.indent = "\t";
    ed.signs = false;
    ed.area.line_numbers = false;
    ed.setSyntax(.{ .language = highlight.language("c").? });
    try ed.setValue(source);
    var d: Driver = try .init(testing.allocator, ed, .{});
    defer d.deinit();
    try testing.expectEqualStrings(source, d.model().value());
    try d.expectScreen("all:\n    cc a.c\n\nf() {\n    x      // y\n}");
    for (0..3) |_| try d.press("up");
    try d.press("end");
    try d.press("enter"); // a level more
    try d.typeText("a");
    try d.press("tab");
    try d.press("shift+tab"); // the textarea has no such key
    try d.typeText("b");
    try d.press("enter"); // the same level
    try d.typeText("c");
    const added = "all:\r\n\tcc a.c\r\n\r\nf() {\r\n\ta\tb\r\n\tc\r\n\tx  \t// y\r\n}\r\n";
    try testing.expectEqualStrings(added, d.model().value());
    while (d.model().area.undo()) if (std.mem.eql(u8, source, d.model().value())) break;
    try testing.expectEqualStrings(source, d.model().value());
}

test "signs for diagnostics; the cursor's line's message under the text" {
    var ed: Editor = .init(testing.allocator);
    ed.area.styles = .{ .cursor = .{}, .line_number = .{} };
    ed.styles = .{ .bracket = .{}, .info = .{}, .warning = .{}, .@"error" = .{} };
    ed.diagnostics = &.{
        .{ .line = 0, .severity = .warning, .message = "unused" },
        .{ .line = 1, .severity = .info, .message = "a note" },
        .{ .line = 1, .severity = .@"error", .message = "expected ';'" },
    };
    try ed.setValue("a\nb\nc");
    var d: Driver = try .init(testing.allocator, ed, .{});
    defer d.deinit();
    try d.expectFrame("! 1 a\n✗ 2 b\n  3 c ");
    try d.press("up");
    try d.expectFrame("! 1 a\n✗ 2 b \n  3 c\n✗ expected ';'");
    try testing.expectEqual(Textarea.Position{ .row = 1, .column = 5 }, d.model().cursorPosition());
}

test "ctrl+f searches the code, and esc closes the bar" {
    var ed: Editor = .init(testing.allocator);
    try ed.setValue("let a = b;\nlet c = a;");
    var d: Driver = try .init(testing.allocator, ed, .{});
    defer d.deinit();
    d.model().area.cursor = 0;
    try d.press("ctrl+f");
    try d.typeText("a");
    try d.expectFrameContains("find: a  1/2");
    try testing.expectEqual(4, d.model().area.cursor);
    try d.press("enter"); // to the next match, not a new line
    try testing.expectEqual(19, d.model().area.cursor);
    try testing.expectEqualStrings("let a = b;\nlet c = a;", d.model().value());
    try d.press("esc");
    try testing.expect(!d.done());
}

test "a grammar highlights only as far as the screen shows" {
    const json =
        \\{"scopeName": "source.t", "patterns": [
        \\  {"match": "\\blet\\b", "name": "keyword.other"}
        \\]}
    ;
    var grammar: highlight.Grammar = try .load(testing.allocator, json);
    defer grammar.deinit();
    var ed: Editor = .init(testing.allocator);
    defer ed.deinit();
    ed.area.height = 2;
    try ed.setValue("let a\nlet b\nlet c\nlet d");
    ed.area.offset = 0;
    ed.setSyntax(.{ .grammar = &grammar });
    try testing.expectEqual(12, ed.covered); // two lines, their newlines included
    try testing.expectEqual(highlight.Kind.keyword, ed.kindAt(6).?);
    try testing.expectEqual(null, ed.kindAt(12));
    ed.area.cursor = ed.value().len;
    try ed.area.insert("x"); // at the end: scrolled there, the grammar runs further
    ed.refresh();
    try testing.expectEqual(2, ed.area.offset);
    try testing.expectEqual(ed.value().len, ed.covered);
    try testing.expectEqual(highlight.Kind.keyword, ed.kindAt(18).?);
}

/// Regions in regions, one that ends with what began it, and one that goes on by `while`.
const regions =
    \\{"scopeName": "source.t", "patterns": [{"include": "#all"}], "repository": {"all": {
    \\  "patterns": [
    \\    {"begin": "/\\*", "end": "\\*/", "name": "comment"},
    \\    {"begin": "\"", "end": "\"", "name": "string"},
    \\    {"begin": "<<(\\w+)", "end": "^\\1$", "contentName": "string"},
    \\    {"begin": "\\(", "end": "\\)", "contentName": "variable",
    \\     "patterns": [{"include": "#all"}]},
    \\    {"begin": "^>", "while": "^>", "name": "keyword", "contentName": "entity.name.type",
    \\     "patterns": [{"include": "#all"}]},
    \\    {"match": "\\d+", "name": "constant.numeric"}]}}}
;

test "random edits under a grammar highlight as running it from the start does" {
    const gpa = testing.allocator;
    var grammar: highlight.Grammar = try .load(gpa, regions);
    defer grammar.deinit();
    try testing.expectEqual(0, grammar.skipped);
    const pieces = [_][]const u8{
        "/*", "*/", "\"", "<<ab\n", "<<b\n", "\nab\n", "\nb\n", "(", ")", "\n>",
        ">",  "1",  "x",  "\n",
    };
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..rounds) |_| {
        var ed: Editor = .init(gpa);
        defer ed.deinit();
        ed.setSyntax(.{ .grammar = &grammar });
        if (random.boolean()) ed.area.height = 20;
        var many: std.ArrayList(u8) = .empty;
        defer many.deinit(gpa);
        for (0..random.uintLessThan(usize, 600)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            try many.appendSlice(gpa, if (random.uintLessThan(u8, 9) == 0) piece else "1 x\n");
        }
        try ed.setValue(many.items);
        for (0..60) |_| {
            const len = ed.value().len;
            const at = random.uintAtMost(usize, len);
            const most: usize = if (random.uintLessThan(u8, 9) == 0) len else 3;
            const erase = @min(random.uintAtMost(usize, most), len - at);
            const put = if (random.uintLessThan(u8, 9) == 0)
                many.items[0..random.uintAtMost(usize, many.items.len)]
            else
                pieces[random.uintLessThan(usize, pieces.len)];
            try ed.area.text.replaceRange(gpa, at, erase, put);
            const rows = std.mem.count(u8, ed.value(), "\n") + 1;
            ed.area.offset = random.uintLessThan(usize, rows);
            ed.area.cursor = 0;
            ed.refresh();
            try testing.expect(ed.covered >= ed.shownEnd());
            var expected: std.ArrayList(Span) = .empty;
            defer expected.deinit(gpa);
            const text = ed.value();
            var sink: Sink = .{ .spans = &expected, .gpa = gpa, .source = text };
            try grammar.tokenize(gpa, text[0..ed.covered], &sink);
            try testing.expectEqualSlices(Span, expected.items, ed.spans.items);
            var last: usize = 0;
            for (ed.states.items) |state| {
                try testing.expect(state.at > last and startsLine(text, state.at));
                try testing.expect(std.mem.count(u8, text[last..state.at], "\n") <= state_lines);
                last = state.at;
            }
        }
    }
}

test "random edits in several languages highlight as lexing it all does" {
    const pieces = [_][]const u8{
        "/*", "*/", "\"", "'",  "\n",  "#", "//", "\"\"\"", "`", " ", "x", "(", ")", "\\", "--",
        "+",  "@@", "fn", "\t", "1.5",
    };
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for ([_][]const u8{ "zig", "python", "c", "markdown", "diff", "sh", "sql", "ini" }) |name| {
        const lang = highlight.language(name).?;
        var ed: Editor = .init(testing.allocator);
        defer ed.deinit();
        ed.setSyntax(.{ .language = lang });
        try ed.setValue("a = 1\nb = \"two\" # c\n/* d */ e\n");
        for (0..200) |_| {
            const text = ed.area.value();
            const at = random.uintAtMost(usize, text.len);
            const erase = @min(random.uintAtMost(usize, 3), text.len - at);
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            try ed.area.text.replaceRange(testing.allocator, at, erase, piece);
            ed.area.cursor = 0;
            ed.refresh();
            const expected = try lexAll(testing.allocator, ed.value(), lang);
            defer testing.allocator.free(expected);
            try testing.expectEqualSlices(Span, expected, ed.spans.items);
        }
    }
}

test "fit: the text, the search bar, and the line for messages fill the screen, no more" {
    var ed: Editor = .init(testing.allocator);
    ed.fit = true;
    ed.diagnostics = &.{.{ .line = 9, .severity = .@"error", .message = "here" }};
    try ed.setValue("0\n1\n2\n3\n4\n5\n6\n7\n8\n9");
    var d: Driver = try .init(testing.allocator, ed, .{
        .program = .{ .size = .{ .width = 20, .height = 6 } },
    });
    defer d.deinit();
    try d.expectFrame("   6 5\n   7 6\n   8 7\n   9 8\n✗ 10 9 \n✗ here");
    try d.press("ctrl+r");
    try d.expectFrame("   8 7\n   9 8\n✗ 10 9 \nfind:  \n→ \n✗ here");
    try d.press("esc");
    try testing.expectEqual(5, d.model().area.height.?);
}
