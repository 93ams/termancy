//! Tests written as documentation: the `console` blocks of a Markdown file (or any text with
//! fenced blocks) are run, and their output compared with what the document shows, so that it
//! cannot go stale. The conventions are those of trycmd, and mostly of cram:
//!
//! ````text
//! ```console
//! $ app greet --name Ann
//! hello, Ann
//! $ app greet \
//! >     --nope
//! ? 2
//! app: unknown flag --nope[..]
//! ...
//! ```
//! ````
//!
//! | in a `console` block | |
//! |---|---|
//! | `$ command` | runs it, without a shell; `NAME=value` before it is set for it |
//! | `> more` | right after: the command goes on |
//! | `? 2` | then: the exit status, 0 unless given; `? failed` is any but 0 |
//! | other lines | all it prints: standard output, then standard error |
//! | `[..]` | any text within a line |
//! | `...` | alone on a line: any lines |
//!
//! White space at the ends of lines, blank lines at the end, and a missing last line break are
//! not compared. A block marked `console ignore` is skipped, and one marked `console shell` is
//! for a shell (`$HOME`, `|`, `>`), each line a shell of its own; whoever runs the document
//! has to allow it. Blocks in other languages are not looked at, but for `toml file=app.toml`:
//! that file is written, in the document's order, into the directory all its commands share.
//! Fences indented by more than three spaces, or in a quotation, are not seen.
//!
//! `cli.testing.checkTranscript` runs a document's commands in a test, in process;
//! `termancy cli test` runs them with any executable. This file is what they share: `parse`,
//! and `check` with the caller's own way to run a command.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const diff = @import("term").diff;
const shell = @import("field").shell;

/// What `check` does, in the document's order.
pub const Step = union(enum) {
    file: File,
    command: Command,
};

/// A block to write to a file.
pub const File = struct {
    line: usize,
    /// Relative, and with no way out of the directory (`parse` refuses others).
    path: []const u8,
    data: []const u8,

    /// Writes the file under `dir`, with the directories it is in.
    pub fn writeTo(file: File, io: std.Io, dir: std.Io.Dir) !void {
        if (std.fs.path.dirnamePosix(file.path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = file.path, .data = file.data });
    }
};

/// A `$ ` line, and what it should do.
pub const Command = struct {
    /// Of the `$ `, from 1.
    line: usize,
    /// As written, continuation lines after a line break.
    text: []const u8,
    /// The block asks for a shell.
    shell: bool,
    /// The block is marked `ignore`.
    skip: bool,
    /// Null is any but 0.
    status: ?u8,
    /// The lines expected, without white space at their ends or blank lines at the end.
    output: []const []const u8,
    /// Where the status and the output are in the document, trailing blank lines left out.
    place: struct { start: usize, end: usize, indent: []const u8, fence: []const u8 },
};

/// Why a document cannot be read.
pub const ParseError = error{BadFile} || Allocator.Error;

/// Reads the steps in `text`. error.BadFile: a `file=` that is absolute or leads out of the
/// directory; `bad_line`, if given, is where.
pub fn parse(arena: Allocator, text: []const u8, bad_line: ?*usize) ParseError![]const Step {
    var steps: std.ArrayList(Step) = .empty;
    var lines: Lines = .{ .text = text };
    while (lines.next()) |opening| {
        const fence = Fence.open(opening.text) orelse continue;
        const line = lines.number;
        var words = std.mem.tokenizeAny(u8, fence.info, " \t,{}");
        const language = words.next() orelse "";
        var file: ?[]const u8 = null;
        var in_shell = false;
        var skip = false;
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "ignore")) skip = true;
            if (std.mem.eql(u8, word, "shell")) in_shell = true;
            if (std.mem.startsWith(u8, word, "file=")) file = std.mem.trim(u8, word[5..], "\"'");
        }
        const start = lines.at;
        var end = text.len;
        while (lines.next()) |inside| if (fence.closes(inside.text)) {
            end = inside.start;
            break;
        };
        // A last line without its fence is the block's all the same.
        var block: Lines = .{ .text = text[0..end], .at = start, .number = line };
        if (std.mem.eql(u8, language, "console")) {
            try commands(arena, &steps, &block, fence, in_shell, skip);
        } else if (file) |path| if (!skip) {
            if (!staysInside(path)) {
                if (bad_line) |to| to.* = line;
                return error.BadFile;
            }
            var data: std.ArrayList(u8) = .empty;
            while (block.next()) |inside| {
                try data.appendSlice(arena, fence.content(inside.text));
                try data.append(arena, '\n');
            }
            try steps.append(arena, .{ .file = .{
                .line = line,
                .path = path,
                .data = data.items,
            } });
        };
    }
    return steps.items;
}

fn commands(
    arena: Allocator,
    steps: *std.ArrayList(Step),
    block: *Lines,
    fence: Fence,
    in_shell: bool,
    skip: bool,
) Allocator.Error!void {
    var next = block.next();
    while (next) |first| {
        // Before the first command, anything may stand.
        const start = fence.content(first.text);
        if (!std.mem.startsWith(u8, start, "$ ")) {
            next = block.next();
            continue;
        }
        const line = block.number;
        var command: std.ArrayList(u8) = .empty;
        try command.appendSlice(arena, start[2..]);
        next = block.next();
        while (next) |more| : (next = block.next()) {
            const content = fence.content(more.text);
            if (!std.mem.eql(u8, content, ">") and !std.mem.startsWith(u8, content, "> ")) break;
            try command.append(arena, '\n');
            try command.appendSlice(arena, content[@min(2, content.len)..]);
        }
        const from = if (next) |line_after| line_after.start else block.text.len;
        var to = from;
        var status: ?u8 = 0;
        if (next) |line_after| if (parseStatus(fence.content(line_after.text))) |given| {
            status = given.status;
            to = block.at;
            next = block.next();
        };
        var output: std.ArrayList([]const u8) = .empty;
        var kept: usize = 0;
        while (next) |line_after| : (next = block.next()) {
            const content = trimEnd(fence.content(line_after.text));
            if (std.mem.startsWith(u8, content, "$ ")) break;
            try output.append(arena, content);
            if (content.len > 0) {
                kept = output.items.len;
                to = block.at;
            }
        }
        try steps.append(arena, .{ .command = .{
            .line = line,
            .text = std.mem.trim(u8, command.items, " \t\r"),
            .shell = in_shell,
            .skip = skip,
            .status = status,
            .output = output.items[0..kept],
            .place = .{ .start = from, .end = to, .indent = fence.indent, .fence = fence.marks },
        } });
    }
}

/// `? 2`, `? success`, or `? failed`.
fn parseStatus(line: []const u8) ?struct { status: ?u8 } {
    if (!std.mem.startsWith(u8, line, "? ")) return null;
    const word = std.mem.trim(u8, line[2..], " \t\r");
    if (std.mem.eql(u8, word, "failed")) return .{ .status = null };
    if (std.mem.eql(u8, word, "success")) return .{ .status = 0 };
    return .{ .status = std.fmt.parseInt(u8, word, 10) catch return null };
}

/// Whether a relative path cannot name anything above where it starts, on any system.
fn staysInside(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn trimEnd(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, " \t\r");
}

/// The lines of a text, without their line breaks.
const Lines = struct {
    text: []const u8,
    at: usize = 0,
    /// Of the line last returned, from 1.
    number: usize = 0,

    const Line = struct { text: []const u8, start: usize };

    fn next(l: *Lines) ?Line {
        if (l.at >= l.text.len) return null;
        const start = l.at;
        const end = std.mem.indexOfScalarPos(u8, l.text, start, '\n') orelse l.text.len;
        l.at = @min(end + 1, l.text.len);
        l.number += 1;
        return .{ .text = std.mem.trimEnd(u8, l.text[start..end], "\r"), .start = start };
    }
};

/// A line that opens a fenced block, as CommonMark reads it.
const Fence = struct {
    indent: []const u8,
    marks: []const u8,
    info: []const u8,

    fn open(line: []const u8) ?Fence {
        const unindented = std.mem.trimStart(u8, line, " ");
        const indent = line[0 .. line.len - unindented.len];
        if (indent.len > 3 or unindented.len < 3) return null;
        const mark = unindented[0];
        if (mark != '`' and mark != '~') return null;
        const info = std.mem.trimStart(u8, unindented, &.{mark});
        const marks = unindented[0 .. unindented.len - info.len];
        if (marks.len < 3) return null;
        // Code within a line, such as ```x```.
        if (mark == '`' and std.mem.indexOfScalar(u8, info, '`') != null) return null;
        return .{ .indent = indent, .marks = marks, .info = info };
    }

    fn closes(f: Fence, line: []const u8) bool {
        const unindented = std.mem.trimStart(u8, line, " ");
        if (line.len - unindented.len > 3) return false;
        const rest = std.mem.trimStart(u8, unindented, f.marks[0..1]);
        return unindented.len - rest.len >= f.marks.len and trimEnd(rest).len == 0;
    }

    /// A line of the block without the indentation its fence has.
    fn content(f: Fence, line: []const u8) []const u8 {
        var i: usize = 0;
        while (i < f.indent.len and i < line.len and line[i] == ' ') i += 1;
        return line[i..];
    }
};

/// A command split into words, for running it without a shell.
pub const Words = struct {
    /// The variables set before it.
    env: []const [2][]const u8,
    argv: []const []const u8,

    /// The words of `text`, or why it cannot do without a shell.
    pub fn split(arena: Allocator, text: []const u8) Allocator.Error!union(enum) {
        words: Words,
        refused: []const u8,
    } {
        if (needsShell(text)) |what| return .{ .refused = try std.fmt.allocPrint(
            arena,
            "{s} needs a shell (quote it, or mark the block `console shell`)",
            .{what},
        ) };
        const words = shell.tokenize(arena, text) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnterminatedQuote => .{ .refused = "a quote is not closed" },
            error.TrailingBackslash => .{ .refused = "it ends in a backslash" },
        };
        var env: std.ArrayList([2][]const u8) = .empty;
        for (words) |word| {
            const eq = std.mem.indexOfScalar(u8, word, '=') orelse break;
            if (!isName(word[0..eq])) break;
            try env.append(arena, .{ word[0..eq], word[eq + 1 ..] });
        }
        const argv = words[env.items.len..];
        if (argv.len == 0) return .{ .refused = "it names no program" };
        return .{ .words = .{ .env = env.items, .argv = argv } };
    }

    fn isName(text: []const u8) bool {
        if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
        for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        return true;
    }
};

/// The first thing in `text` that a shell would do something about beyond splitting it into
/// words, which would otherwise reach the program as it stands.
fn needsShell(text: []const u8) ?[]const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote == '\'') {
            if (c == '\'') quote = 0;
            continue;
        }
        const expands = c == '`' or (c == '$' and i + 1 < text.len and
            (std.ascii.isAlphanumeric(text[i + 1]) or
                std.mem.indexOfScalar(u8, "_({?!@#*$", text[i + 1]) != null));
        const word_start = i == 0 or std.ascii.isWhitespace(text[i - 1]);
        if (c == '\\') {
            i += 1;
        } else if (expands) {
            return text[i..][0..1];
        } else if (quote == '"') {
            if (c == '"') quote = 0;
        } else switch (c) {
            '\'', '"' => quote = c,
            '|', '&', ';', '<', '>', '(', ')', '*' => return text[i..][0..1],
            '~' => if (word_start) return text[i..][0..1],
            // A comment: the rest is not looked at by the tokenizer either.
            '#' => if (word_start) {
                i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse return null;
            },
            else => {},
        }
    }
    return null;
}

/// What a command did.
pub const Result = struct { status: u8, out: []const u8, err: []const u8 };

/// What a runner says of a command: what it did, or why it was not run.
pub const Outcome = union(enum) { ran: Result, refused: []const u8 };

/// How `check` goes about it.
pub const Options = struct {
    /// Put what the commands print into the document: `Report.updated`.
    update: bool = false,
    /// Color the differences.
    color: bool = false,
};

/// What came of a document.
pub const Report = struct {
    passed: usize = 0,
    /// Those that differ, and (also when updating) those that could not be run.
    failed: usize = 0,
    skipped: usize = 0,
    /// With `Options.update`: how many were put right, and the document then.
    rewritten: usize = 0,
    updated: ?[]const u8 = null,
};

/// Runs the steps of the document `text`, called `name` in what is written to `w`: each
/// command that does not do what the document shows, with file, line, and a diff. `runner` has
///
/// - `fn run(runner, Command) !Outcome`, and
/// - `fn write(runner, File) !void`.
///
/// `parse` the document for `steps`. One without a command is a failure: a fence that lost its
/// `console` would otherwise pass for ever. All memory comes from `arena`.
pub fn check(
    arena: Allocator,
    w: *Writer,
    name: []const u8,
    text: []const u8,
    steps: []const Step,
    runner: anytype,
    options: Options,
) !Report {
    var report: Report = .{};
    var updated: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    for (steps) |step| {
        const command = switch (step) {
            .file => |file| {
                try runner.write(file);
                continue;
            },
            .command => |command| command,
        };
        if (command.skip) {
            report.skipped += 1;
            continue;
        }
        const result = switch (@as(Outcome, try runner.run(command))) {
            .ran => |result| result,
            .refused => |why| {
                report.failed += 1;
                try w.print("{s}:{d}: `{s}`: not run: {s}\n", .{
                    name, command.line, command.text, why,
                });
                continue;
            },
        };
        const actual = try printed(arena, result);
        const same_status = if (command.status) |status|
            status == result.status
        else
            result.status != 0;
        const same_output = matches(command.output, actual);
        if (same_status and same_output) {
            report.passed += 1;
            continue;
        }
        const shown = try align_(arena, command.output, actual);
        if (options.update) {
            report.rewritten += 1;
            try updated.appendSlice(arena, text[copied..command.place.start]);
            try rewrite(arena, &updated, text, command, result.status, same_status, shown);
            copied = command.place.end;
            continue;
        }
        report.failed += 1;
        try w.print("{s}:{d}: `{s}`:", .{ name, command.line, command.text });
        if (!same_status) {
            try w.print(" exit status {d}, expected ", .{result.status});
            if (command.status) |status|
                try w.print("{d}", .{status})
            else
                try w.writeAll("a failure");
        }
        if (!same_output and !same_status) try w.writeAll(", and");
        if (!same_output) try w.writeAll(" other output");
        try w.writeByte('\n');
        if (same_output) {
            // The message there says why.
            for (actual) |line| try w.print(" {s}\n", .{line});
            continue;
        }
        _ = try diff.unified(
            arena,
            w,
            "expected",
            try joined(arena, shown.expected),
            "actual",
            try joined(arena, shown.actual),
            .{ .color = options.color },
        );
    }
    if (report.passed + report.failed + report.skipped + report.rewritten == 0) {
        report.failed = 1;
        try w.print("{s}: no `$ ` command in a `console` block\n", .{name});
    }
    if (report.rewritten > 0) {
        try updated.appendSlice(arena, text[copied..]);
        report.updated = updated.items;
    }
    return report;
}

/// What a command printed, as a document shows it: standard output, then standard error.
fn printed(arena: Allocator, result: Result) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ result.out, result.err }) |text| {
        var lines: Lines = .{ .text = text };
        while (lines.next()) |line| try out.append(arena, trimEnd(line.text));
    }
    var len = out.items.len;
    while (len > 0 and out.items[len - 1].len == 0) len -= 1;
    return out.items[0..len];
}

fn joined(arena: Allocator, lines: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |line| {
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

const any_text = "[..]";

fn isAnyLines(line: []const u8) bool {
    return std.mem.eql(u8, line, "...");
}

/// Whether `expected`, with its `...` and `[..]`, stands for `actual`.
fn matches(expected: []const []const u8, actual: []const []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    // Where to go on from when a line does not match: past the last `...`, one line later.
    var retry: ?struct { i: usize, j: usize } = null;
    while (true) {
        if (i < expected.len and isAnyLines(expected[i])) {
            i += 1;
            retry = .{ .i = i, .j = j };
        } else if (i < expected.len and j < actual.len and lineMatches(expected[i], actual[j])) {
            i += 1;
            j += 1;
        } else if (i == expected.len and j == actual.len) {
            return true;
        } else {
            const last = &(retry orelse return false);
            if (last.j == actual.len) return false;
            last.j += 1;
            i = last.i;
            j = last.j;
        }
    }
}

/// Whether `pattern`, with its `[..]`, stands for `line`.
fn lineMatches(pattern: []const u8, line: []const u8) bool {
    if (std.mem.eql(u8, pattern, line)) return true;
    var parts = std.mem.splitSequence(u8, pattern, any_text);
    const first = parts.next().?;
    if (first.len == pattern.len or !std.mem.startsWith(u8, line, first)) return false;
    var rest = line[first.len..];
    while (parts.next()) |part| {
        if (parts.peek() == null) return std.mem.endsWith(u8, rest, part);
        const found = std.mem.indexOf(u8, rest, part) orelse return false;
        rest = rest[found + part.len ..];
    }
    unreachable; // The last part returned.
}

/// Two texts to compare line by line: `expected` with every pattern that stands for something
/// replaced by it. `origin` holds, for each of its lines, the document's.
const Aligned = struct {
    expected: []const []const u8,
    origin: []const []const u8,
    actual: []const []const u8,
};

/// The lines beyond which a difference is shown cut off, and not rewritten line by line.
// shortcut: Myers' trace takes memory by the square of the differences; a linear-space one if
// documents show longer output.
const max_lines = 1000;

fn align_(
    arena: Allocator,
    expected: []const []const u8,
    actual: []const []const u8,
) Allocator.Error!Aligned {
    var lines: std.ArrayList([]const u8) = .empty;
    var origin: std.ArrayList([]const u8) = .empty;
    var j: usize = 0;
    for (expected, 0..) |line, i| {
        if (isAnyLines(line)) {
            const until = if (i + 1 == expected.len)
                actual.len
            else
                findLine(actual, j, expected[i + 1]) orelse j;
            for (actual[j..until]) |stands_for| {
                try lines.append(arena, stands_for);
                try origin.append(arena, line);
            }
            j = until;
        } else if (findLine(actual, j, line)) |found| {
            try lines.append(arena, actual[found]);
            try origin.append(arena, line);
            j = found + 1;
        } else {
            try lines.append(arena, line);
            try origin.append(arena, line);
        }
    }
    return .{ .expected = lines.items, .origin = origin.items, .actual = actual };
}

fn findLine(lines: []const []const u8, from: usize, pattern: []const u8) ?usize {
    for (lines[from..], from..) |line, i| if (lineMatches(pattern, line)) return i;
    return null;
}

/// Writes a command's status and output as they turned out, the document's lines kept where
/// they still stand for what was printed.
fn rewrite(
    arena: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    command: Command,
    status: u8,
    same_status: bool,
    shown: Aligned,
) Allocator.Error!void {
    const place = command.place;
    var lines: std.ArrayList([]const u8) = .empty;
    const given = if (same_status) command.status else status;
    if (given != 0) try lines.append(arena, if (given) |code|
        try std.fmt.allocPrint(arena, "? {d}", .{code})
    else
        "? failed");
    const status_lines = lines.items.len;
    if (@max(shown.expected.len, shown.actual.len) > max_lines) {
        for (shown.actual) |line| try lines.append(arena, line);
    } else {
        const ops = try diff.editScript(arena, shown.expected, shown.actual);
        var last: ?[*]const u8 = null;
        for (ops) |op| switch (op.kind) {
            .equal => {
                const line = shown.origin[op.a];
                // One `...` stood for several lines.
                if (isAnyLines(line) and last == line.ptr) continue;
                last = line.ptr;
                try lines.append(arena, line);
            },
            .insert => {
                last = null;
                try lines.append(arena, shown.actual[op.b]);
            },
            .delete => {},
        };
    }
    const crlf = std.mem.indexOf(u8, text[0..place.start], "\r\n") != null;
    const line_break = if (crlf) "\r\n" else "\n";
    // The command was the last line of a document without a line break at its end.
    if (place.start > 0 and text[place.start - 1] != '\n') try out.appendSlice(arena, line_break);
    const fence: Fence = .{ .indent = "", .marks = place.fence, .info = "" };
    for (lines.items, 0..) |line, i| {
        if (line.len > 0) try out.appendSlice(arena, place.indent);
        // What would be read as something else stands behind a pattern: above all, output
        // must not become a command.
        const first = i == status_lines and status_lines == 0;
        const odd = i >= status_lines and (std.mem.startsWith(u8, line, "$ ") or
            fence.closes(line) or
            (first and line.len > 0 and (line[0] == '>' or line[0] == '?')));
        if (odd) {
            try out.appendSlice(arena, any_text);
            try out.appendSlice(arena, line[1..]);
        } else try out.appendSlice(arena, line);
        try out.appendSlice(arena, line_break);
    }
}

const testing = std.testing;

/// Answers each command with what a list says, or what the command says it prints.
const Fake = struct {
    arena: Allocator,
    answers: []const Outcome,
    at: usize = 0,
    files: std.ArrayList(File) = .empty,

    pub fn run(f: *Fake, _: Command) !Outcome {
        defer f.at += 1;
        return f.answers[f.at];
    }

    pub fn write(f: *Fake, file: File) !void {
        try f.files.append(f.arena, file);
    }
};

fn ran(out: []const u8) Outcome {
    return .{ .ran = .{ .status = 0, .out = out, .err = "" } };
}

fn expectCheck(
    text: []const u8,
    answers: []const Outcome,
    options: Options,
    expected: []const u8,
) !Report {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Writer.Allocating = .init(arena);
    var fake: Fake = .{ .arena = arena, .answers = answers };
    const steps = try parse(arena, text, null);
    var report = try check(arena, &out.writer, "a.md", text, steps, &fake, options);
    try testing.expectEqualStrings(expected, if (options.update)
        report.updated orelse text
    else
        out.written());
    if (report.updated) |updated| {
        // What was written is right, and is read as it was meant.
        fake.at = 0;
        const again = try parse(arena, updated, null);
        const second = try check(arena, &out.writer, "a.md", updated, again, &fake, .{});
        try testing.expectEqual(answers.len, second.passed);
    }
    report.updated = null;
    return report;
}

test parse {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try parse(arena,
        \\# Title
        \\```sh
        \\$ not this
        \\```
        \\````text
        \\```console
        \\$ nor this
        \\```
        \\````
        \\  ```toml file=conf/app.toml
        \\  port = 1
        \\    indented = true
        \\  ```
        \\~~~console
        \\a comment
        \\$ app a \
        \\>  b
        \\? 3
        \\
        \\out  
        \\
        \\$ app c
        \\~~~
        \\```console,ignore
        \\$ skipped
        \\```
        \\``` console shell
        \\$ x | y
        \\? failed
    , null);
    try testing.expectEqual(5, steps.len);
    try testing.expectEqualStrings("conf/app.toml", steps[0].file.path);
    try testing.expectEqualStrings("port = 1\n  indented = true\n", steps[0].file.data);
    const first = steps[1].command;
    try testing.expectEqual(16, first.line);
    try testing.expectEqualStrings("app a \\\n b", first.text);
    try testing.expectEqual(3, first.status);
    try testing.expectEqual(2, first.output.len);
    try testing.expectEqualStrings("out", first.output[1]);
    try testing.expectEqualStrings("app c", steps[2].command.text);
    try testing.expectEqual(0, steps[2].command.output.len);
    try testing.expect(steps[3].command.skip);
    try testing.expect(steps[4].command.shell);
    try testing.expectEqual(null, steps[4].command.status);

    for ([_][]const u8{ "../x", "/x", "a/../../x", "a\\..\\x", "C:x", "" }) |path| {
        const text = try std.fmt.allocPrint(arena, "\n```toml file={s}\n```\n", .{path});
        var line: usize = 0;
        try testing.expectError(error.BadFile, parse(arena, text, &line));
        try testing.expectEqual(2, line);
    }
}

test "Words.split: variables first, and nothing a shell would have to do" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "A=1 B='x y' app --c=d 'a|b' \"<k>\" \\* # it's | c";
    const split = (try Words.split(arena, text)).words;
    try testing.expectEqual(2, split.env.len);
    try testing.expectEqualStrings("x y", split.env[1][1]);
    try testing.expectEqual(5, split.argv.len);
    try testing.expectEqualStrings("a|b", split.argv[2]);
    for ([_][]const u8{
        "a | b", "a > b",   "a 2>&1", "a; b",       "a $HOME",
        "`a`",   "a ~/x",   "a *.z",  "a \"$(b)\"", "'open",
        "",      "A=1 B=2",
    }) |bad| try testing.expect(try Words.split(arena, bad) == .refused);
}

test "matches: text within a line, and lines" {
    const yes = [_][2][]const []const u8{
        .{ &.{}, &.{} },
        .{ &.{ "a", "..." }, &.{"a"} },
        .{ &.{ "a", "...", "b" }, &.{ "a", "x", "b", "y", "b" } },
        .{ &.{ "...", "b", "..." }, &.{ "a", "b", "c" } },
        .{ &.{"v[..] at [..]:[..]"}, &.{"v1.2 at x:80"} },
        .{ &.{"[..]"}, &.{""} },
        .{ &.{"a[..]b[..]"}, &.{"axb"} },
    };
    for (yes) |case| try testing.expect(matches(case[0], case[1]));
    const no = [_][2][]const []const u8{
        .{ &.{"a"}, &.{} },
        .{ &.{ "a", "...", "b" }, &.{ "a", "x" } },
        .{ &.{"a[..]a"}, &.{"a"} },
        .{ &.{"a[..]"}, &.{"ba"} },
        .{ &.{"[..]b[..]c"}, &.{"cb"} },
    };
    for (no) |case| try testing.expect(!matches(case[0], case[1]));
}

const greeting =
    \\```console
    \\$ app greet
    \\hello, Ann
    \\at [..]
    \\...
    \\end
    \\
    \\$ app fail
    \\? 1
    \\```
    \\after
    \\
;

test "check: what differs, with the line and a diff" {
    const good = [_]Outcome{
        ran("hello, Ann\nat 9:00\nx\ny\nend"),
        .{ .ran = .{ .status = 1, .out = "", .err = "" } },
    };
    const passed = try expectCheck(greeting, &good, .{}, "");
    try testing.expectEqual(2, passed.passed);

    const bad = [_]Outcome{
        .{ .ran = .{ .status = 0, .out = "hello, Bob\nat 9:00\nend\n", .err = "warning\n" } },
        .{ .ran = .{ .status = 2, .out = "", .err = "" } },
    };
    const failed = try expectCheck(greeting, &bad, .{},
        \\a.md:2: `app greet`: other output
        \\--- expected
        \\+++ actual
        \\@@ -1,3 +1,4 @@
        \\-hello, Ann
        \\+hello, Bob
        \\ at 9:00
        \\ end
        \\+warning
        \\a.md:8: `app fail`: exit status 2, expected 1
        \\
    );
    try testing.expectEqual(2, failed.failed);

    const refused = [_]Outcome{ good[0], .{ .refused = "no such program" } };
    _ = try expectCheck(greeting, &refused, .{}, "a.md:8: `app fail`: not run: no such program\n");
}

test "check: a document without commands fails" {
    const why = "a.md: no `$ ` command in a `console` block\n";
    const report = try expectCheck("```sh\n$ app\n```\n", &.{}, .{}, why);
    try testing.expectEqual(1, report.failed);
}

test "check: rewriting keeps the patterns that still hold, and the rest of the document" {
    const answers = [_]Outcome{
        ran("hello, Bob\nat 9:00\nx\ny\nend\n"),
        .{ .ran = .{ .status = 2, .out = "", .err = "no\n" } },
    };
    const report = try expectCheck(greeting, &answers, .{ .update = true },
        \\```console
        \\$ app greet
        \\hello, Bob
        \\at [..]
        \\...
        \\end
        \\
        \\$ app fail
        \\? 2
        \\no
        \\```
        \\after
        \\
    );
    try testing.expectEqual(2, report.rewritten);
}

test "check: output is not rewritten into a command, a status, or the block's end" {
    const text = "1. x\r\n\r\n   ```console\r\n   $ a\r\n   $ b\r\n   $ c";
    const answers = [_]Outcome{
        ran("> 1\n$ rm -rf /\n```\n\n  y\n"),
        ran("? 1\n"),
        ran("last\n"),
    };
    _ = try expectCheck(text, &answers, .{ .update = true }, "1. x\r\n\r\n   ```console\r\n" ++
        "   $ a\r\n   [..] 1\r\n   [..] rm -rf /\r\n   [..]``\r\n\r\n     y\r\n" ++
        "   $ b\r\n   [..] 1\r\n" ++
        "   $ c\r\n   last\r\n");
}
