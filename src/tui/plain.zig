//! Plain prompts, for screen readers and terminals that cannot redraw (huh's accessible
//! mode): a question is a line of text, choices are numbered, and the answer is a typed
//! line. Nothing is redrawn, erased, or colored, so every line can be read aloud as it
//! comes: escape sequences and control characters in a label or an item are left out.
//! `termancy ui` asks this way with `ACCESSIBLE` set, and so do the `prompts` component and
//! `tui.run`, for a model with `askPlainly`.
//!
//! ```zig
//! if (tui.plain.wanted(environ)) {
//!     var lines: tui.plain.Lines = .{ .arena = arena, .in = in, .out = out };
//!     const yes = try lines.confirm("Deploy?", false) orelse return; // `Deploy? (y/N): `
//! }
//! ```
//!
//! An answer that does not fit is asked again after a line saying why. Every question is
//! unanswered (null) at the end of input.

const std = @import("std");
const term = @import("term");
const Messages = @import("Messages.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Whether `ACCESSIBLE` asks for plain prompts: a true value (`1`, `yes`, `on`, `true`),
/// or any other text but a false one.
pub fn wanted(environ: *const std.process.Environ.Map) bool {
    const value = environ.get("ACCESSIBLE") orelse return false;
    return parseBool(value) orelse (value.len > 0);
}

/// `true`, `yes`, `on`, `1` and their opposites, in any case; null for anything else.
pub fn parseBool(text: []const u8) ?bool {
    const truthy = [_][]const u8{ "true", "yes", "on", "1" };
    const falsy = [_][]const u8{ "false", "no", "off", "0" };
    for (truthy) |t| if (std.ascii.eqlIgnoreCase(text, t)) return true;
    for (falsy) |f| if (std.ascii.eqlIgnoreCase(text, f)) return false;
    return null;
}

/// Questions out, answers in, one line each.
pub const Lines = struct {
    /// For answers and labels; nothing is freed, so an arena.
    arena: Allocator,
    in: *Io.Reader,
    out: *Io.Writer,
    /// The terminal the answers are typed on, to hide a secret as it is typed; null
    /// echoes it (piped input).
    terminal: ?Terminal = null,
    /// Whether the last `text` ran to the end of input.
    ended: bool = false,
    /// The words of the questions and of asking again.
    messages: *const Messages = &.english,

    pub const Terminal = struct { io: Io, input: Io.File };

    /// Writes `what` and a line break, without escape sequences and control characters
    /// (`term.plain`): for whatever a model says between its questions.
    pub fn say(lines: *Lines, what: []const u8) !void {
        try lines.out.print("{s}\n", .{try lines.clean(what, true)});
    }

    /// `what` as a terminal shows it without acting on it; on one line unless `breaks`.
    fn clean(lines: *Lines, what: []const u8, breaks: bool) ![]const u8 {
        var stripped: Io.Writer.Allocating = .init(lines.arena);
        try term.ansi.strip(&stripped.writer, what);
        return term.plain.alloc(lines.arena, stripped.written(), .{ .lines = breaks });
    }

    /// Writes `problem` (when asking again) and `label: `, and reads one line, trimmed,
    /// hidden as it is typed when `secret`. Null at the end of input.
    pub fn ask(
        lines: *Lines,
        label: []const u8,
        problem: ?[]const u8,
        secret: bool,
    ) !?[]const u8 {
        const out = lines.out;
        if (problem) |why| try lines.say(why);
        try out.print("{s}: ", .{try lines.clean(label, true)});
        try out.flush();
        const hidden: ?Terminal = if (secret) lines.terminal else null;
        const saved = if (hidden) |t| term.Terminal.echoOff(t.io, t.input) else null;
        defer if (saved) |mode| {
            term.Terminal.echoRestore(hidden.?.io, hidden.?.input, mode);
            // The newline typed was not echoed either.
            out.writeByte('\n') catch {};
            out.flush() catch {};
        };
        const raw = try lines.in.takeDelimiter('\n') orelse return null;
        return try lines.arena.dupe(u8, std.mem.trim(u8, raw, " \t\r"));
    }

    /// How many items `choose` takes, and which an empty answer takes.
    pub const Choice = struct {
        /// The most items chosen; above 1, numbers are typed separated by spaces or commas.
        limit: usize = 1,
        /// With 0 (and no `preset`), an empty answer chooses nothing.
        min: usize = 1,
        preset: []const usize = &.{},
    };

    /// The items numbered from 1, after `header`; then the indexes of the items chosen,
    /// in the order typed. Null at the end of input.
    pub fn choose(
        lines: *Lines,
        header: []const u8,
        items: []const []const u8,
        choice: Choice,
    ) !?[]usize {
        const arena = lines.arena;
        const w = lines.out;
        if (header.len > 0) try lines.say(header);
        for (items, 1..) |item, n| {
            try w.print("{d}) {s}\n", .{ n, try lines.clean(item, false) });
        }
        const m = lines.messages;
        var label: Io.Writer.Allocating = .init(arena);
        const several = choice.limit != 1;
        try label.writer.print("{s} (1-{d}", .{ if (several) m.numbers else m.number, items.len });
        if (several) {
            try label.writer.writeAll(", ");
            try Messages.print(&label.writer, m.up_to, .{choice.limit});
        }
        if (choice.preset.len > 0) {
            var preset: Io.Writer.Allocating = .init(arena);
            for (choice.preset, 0..) |i, n| {
                try preset.writer.print("{s}{d}", .{ if (n == 0) "" else " ", i + 1 });
            }
            try label.writer.writeAll(", ");
            try Messages.print(&label.writer, m.enter_for, .{preset.written()});
        } else if (choice.min == 0) {
            try label.writer.print(", {s}", .{m.enter_for_none});
        }
        try label.writer.writeByte(')');
        var problem: ?[]const u8 = null;
        while (true) {
            const answer = try lines.ask(label.written(), problem, false) orelse return null;
            if (answer.len == 0) {
                if (choice.preset.len > 0) return try arena.dupe(usize, choice.preset);
                if (choice.min == 0) return &.{};
            }
            problem = lines.messages.choose_again;
            var chosen: std.ArrayList(usize) = .empty;
            var words = std.mem.tokenizeAny(u8, answer, " ,");
            const valid = while (words.next()) |word| {
                const n = std.fmt.parseInt(usize, word, 10) catch break false;
                if (n < 1 or n > items.len) break false;
                // A number typed twice chooses its item once.
                if (std.mem.indexOfScalar(usize, chosen.items, n - 1) == null) {
                    try chosen.append(arena, n - 1);
                }
            } else chosen.items.len > 0 and chosen.items.len <= choice.limit;
            if (valid) return chosen.items;
        }
    }

    /// Yes or no, as `question (y/N): `; an empty answer is `default`. Null at the end of
    /// input.
    pub fn confirm(lines: *Lines, question: []const u8, default: bool) !?bool {
        const m = lines.messages;
        const label = try std.fmt.allocPrint(lines.arena, "{s} ({s})", .{
            question,
            if (default) m.default_yes else m.default_no,
        });
        var problem: ?[]const u8 = null;
        while (true) {
            const answer = try lines.ask(label, problem, false) orelse return null;
            if (answer.len == 0) return default;
            if (Messages.isOneOf(m.yes_words, answer)) return true;
            if (Messages.isOneOf(m.no_words, answer)) return false;
            if (parseBool(answer)) |yes| return yes;
            problem = m.answer_yes_no;
        }
    }

    /// A line of text, hidden when `secret`; an empty answer is `value`. Null at the end
    /// of input.
    pub fn input(lines: *Lines, label: []const u8, value: []const u8, secret: bool) !?[]const u8 {
        const answer = try lines.ask(label, null, secret) orelse return null;
        return if (answer.len == 0) value else answer;
    }

    /// Lines of text, until an empty line twice in a row or the end of input (Ctrl-D at
    /// the start of a line): easy to type and to hear, with no key but enter and Ctrl-D.
    /// With nothing typed, `value`.
    pub fn text(
        lines: *Lines,
        header: []const u8,
        placeholder: []const u8,
        value: []const u8,
    ) ![]const u8 {
        const w = lines.out;
        if (header.len > 0) try lines.say(header);
        if (placeholder.len > 0) {
            try w.print("({s})\n", .{try lines.clean(placeholder, true)});
        }
        try lines.say(lines.messages.text_how);
        if (value.len > 0) {
            try lines.say(lines.messages.text_kept);
            try lines.say(value);
        }
        try w.flush();
        var typed: std.ArrayList(u8) = .empty;
        var empty_before = false;
        lines.ended = true;
        while (try lines.in.takeDelimiter('\n')) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 and empty_before) {
                lines.ended = false;
                break;
            }
            empty_before = line.len == 0;
            try typed.appendSlice(lines.arena, line);
            try typed.append(lines.arena, '\n');
        }
        const trimmed = std.mem.trimEnd(u8, typed.items, "\n");
        return if (trimmed.len == 0) value else trimmed;
    }
};

const testing = std.testing;

test "choose numbers the items and asks again after a wrong number" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var in: Io.Reader = .fixed("4\nbanana\n2\n");
    var lines: Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    const chosen = (try lines.choose("Fruit?", &.{ "apple", "banana", "cherry" }, .{})).?;
    try testing.expectEqualSlices(usize, &.{1}, chosen);
    try testing.expectEqualStrings(
        "Fruit?\n1) apple\n2) banana\n3) cherry\n" ++
            "Number (1-3): Type the numbers of items in the list.\n" ++
            "Number (1-3): Type the numbers of items in the list.\n" ++
            "Number (1-3): ",
        out.written(),
    );
}

test "choose several, a preset, or none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var in: Io.Reader = .fixed("3, 1 3\n\n\n");
    var lines: Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    const items: []const []const u8 = &.{ "a", "b", "c" };
    try testing.expectEqualSlices(usize, &.{ 2, 0 }, (try lines.choose("", items, .{
        .limit = 3,
    })).?);
    try testing.expectEqualSlices(usize, &.{1}, (try lines.choose("", items, .{
        .preset = &.{1},
    })).?);
    try testing.expectEqualSlices(usize, &.{}, (try lines.choose("", items, .{
        .limit = 3,
        .min = 0,
    })).?);
    try testing.expectEqual(null, try lines.choose("", items, .{}));
    const shown = out.written();
    try testing.expect(std.mem.indexOf(u8, shown, "(1-3, up to 3, enter for none): ") != null);
    try testing.expect(std.mem.indexOf(u8, shown, "Number (1-3, enter for 2): ") != null);
}

test "escape sequences and control characters are left out, answers kept as given" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var in: Io.Reader = .fixed("1\n\n\n");
    var lines: Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    try lines.say("\x1b[1mTwo\x1b[0m\nlines\x07");
    _ = try lines.choose("\x1b]0;x\x07Pick", &.{"a\r\x1b[2Jb\nc"}, .{});
    const kept = "\x1b[31mred";
    try testing.expectEqualStrings(kept, try lines.text("T", "", kept));
    const text = out.written();
    try testing.expect(std.mem.startsWith(u8, text, "Two\nlines"));
    try testing.expect(std.mem.endsWith(u8, text, "\nred\n"));
    const clean = try term.plain.alloc(arena.allocator(), text, .{});
    try testing.expectEqualStrings(clean, text);
    try testing.expectEqual(null, std.mem.findScalar(u8, text, 0x1b));
}

test "confirm takes y, n, yes, no, or the default, and asks again otherwise" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var in: Io.Reader = .fixed("maybe\nY\nno\n\n");
    var lines: Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    try testing.expectEqual(true, try lines.confirm("Go?", false));
    try testing.expectEqual(false, try lines.confirm("Go?", true));
    try testing.expectEqual(true, try lines.confirm("Go?", true));
    try testing.expectEqual(null, try lines.confirm("Go?", true));
    try testing.expectEqualStrings(
        "Go? (y/N): Answer yes or no.\nGo? (y/N): Go? (Y/n): Go? (Y/n): Go? (Y/n): ",
        out.written(),
    );
}

test "input and text take typed lines, or the value given" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var in: Io.Reader = .fixed("  ada \r\n\none\n\ntwo\n\n\n");
    var lines: Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    try testing.expectEqualStrings("ada", (try lines.input("Name", "x", false)).?);
    try testing.expectEqualStrings("x", (try lines.input("Name", "x", false)).?);
    try testing.expectEqualStrings("one\n\ntwo", try lines.text("Notes", "", ""));
    try testing.expectEqualStrings("kept", try lines.text("", "", "kept"));
}

test "in another language" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var in: Io.Reader = .fixed("vielleicht\nja\n7\n2\n");
    var lines: Lines = .{
        .arena = arena.allocator(),
        .in = &in,
        .out = &out.writer,
        .messages = &@import("translations.zig").german,
    };
    try testing.expectEqual(true, try lines.confirm("Weiter?", false));
    try testing.expectEqualSlices(usize, &.{1}, (try lines.choose("", &.{ "a", "b" }, .{
        .preset = &.{0},
    })).?);
    const expected = "Weiter? (j/N): Mit ja oder nein antworten.\n" ++
        "Weiter? (j/N): 1) a\n2) b\nNummer (1-2, Eingabe für 1): " ++
        "Die Nummern von Einträgen der Liste eingeben.\nNummer (1-2, Eingabe für 1): ";
    try testing.expectEqualStrings(expected, out.written());
}

test wanted {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expect(!wanted(&environ));
    try environ.put("ACCESSIBLE", "0");
    try testing.expect(!wanted(&environ));
    try environ.put("ACCESSIBLE", "screen reader");
    try testing.expect(wanted(&environ));
}
