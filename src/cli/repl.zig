//! Running a command tree as an interactive shell: read a line, run it as a command line
//! (`App.executeLine`), repeat until `exit`, `quit`, or the end of input.
//!
//! ```zig
//! const status = cli.repl.run(app, env, .{ .prompt = "app> " });
//! ```
//!
//! At a terminal the default reader is a line editor (`LineEditor`): readline's editing
//! keys, up and down through the history, and tab completing from the same command tree
//! the shell scripts complete from; ctrl+r searches the history, and the newest entry
//! starting with the line is suggested after it (where standard error takes color), for
//! right or end to take. A line with an open quote or a trailing backslash goes on to the
//! next (`continues`), at a terminal or not. Elsewhere it takes plain lines from `env.in`, so a
//! script can be piped in. `history_path` keeps the history between runs. Another editor
//! (such as the `tui` component `termancy tui add shell` copies into a project) can be
//! given as `read_line`: it gets the `Repl`, whose `history` it can offer and whose
//! `complete` answers the tab key.
//!
//! At a terminal the shell marks each prompt, command, and its output for the terminal
//! (OSC 133, as bash and zsh do with shell integration): where the prompt starts (`A`) and
//! ends (`B`), where the command's output starts (`C`), and where it ended, with its status
//! (`D;1`). Terminals that know them (kitty, WezTerm, Ghostty, iTerm2, Windows Terminal,
//! VS Code) jump between prompts, select a command's output, and flag the failed ones;
//! others ignore them. `shell_integration` turns this on or off.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const term = @import("term");
const replace = @import("replace");
const App = @import("App.zig");
const shell = @import("field").shell;
const LineEditor = @import("LineEditor.zig");

/// How the shell prompts and what it runs.
pub const Options = struct {
    /// Written before each line, to `env.err`, when the run is interactive.
    prompt: []const u8 = "> ",
    /// Reads the next line, without its line break; null at the end of input. The default
    /// edits one at a terminal (when the run is interactive), or reads one from `env.in`.
    read_line: ?*const fn (repl: *Repl) anyerror!?[]const u8 = null,
    /// A file holding the history, one line each: read at the start, written at the end
    /// (keeping `history_limit` lines). A line that went on to others is a tab and then all of
    /// it, with `\n` for each break and `\\` for a backslash; no other line starts with a tab,
    /// and in those a backslash is only that. Null keeps the history for this run only.
    history_path: ?[]const u8 = null,
    /// Lines that end the shell.
    exit_words: []const []const u8 = &.{ "exit", "quit" },
    /// The most lines kept in `history`.
    history_limit: usize = 1000,
    /// Subcommand names below the root that every line runs under, for a shell on a
    /// group: with `&.{"db"}`, the line `migrate` runs `db migrate` (see
    /// `App.executeLineIn`).
    path: []const []const u8 = &.{},
    /// Whether the line read so far goes on, read on to the next line (joined with a line
    /// break) instead of being run. The default (`opensQuote`) goes on after an open quote
    /// or a trailing backslash; null runs every line as read.
    continues: ?*const fn (line: []const u8) bool = opensQuote,
    /// Written before each line a line goes on to, where `prompt` is.
    continuation_prompt: []const u8 = "... ",
    /// Whether the editor suggests the rest of the line from the history
    /// (`LineEditor.historyHint`). Suggestions show only where standard error takes color,
    /// since without it they would look typed.
    hints: bool = true,
    /// The editor's keys: readline's, or vi's (see `LineEditor`). Null: vi's when the
    /// environment variable `<APP>_EDITING_MODE` (the app's name in SCREAMING_SNAKE) is
    /// `vi`, else readline's.
    /// Experimental: see docs/stability.md.
    editing_mode: ?EditingMode = null,
    /// Mark prompts and command output for the terminal (OSC 133, see the top of the
    /// file). Null marks them where the default reader edits lines at a terminal that takes
    /// escapes (`TERM` is not `dumb`); not for lines read from `env.in` or by `read_line`.
    shell_integration: ?bool = null,
};

/// The keys the line editor takes.
/// Experimental: see docs/stability.md.
pub const EditingMode = enum { emacs, vi };

/// The editing mode `options` asks for, or the environment.
fn editingMode(app: App, env: App.Environment, options: Options) EditingMode {
    if (options.editing_mode) |mode| return mode;
    var name: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&name);
    for (app.displayName()) |c| w.writeByte(if (c == '-') '_' else std.ascii.toUpper(c)) catch
        return .emacs;
    w.writeAll("_EDITING_MODE") catch return .emacs;
    const value = env.environ.get(w.buffered()) orelse return .emacs;
    return if (std.mem.eql(u8, value, "vi")) .vi else .emacs;
}

// shortcut: no OSC 7 (the current directory): commands run in the process's directory,
// which the shell the REPL was started from already reported; add it with a hostname once
// a command can change directory.
const mark_prompt = "\x1b]133;A\x1b\\";
const mark_input = "\x1b]133;B\x1b\\";
const mark_output = "\x1b]133;C\x1b\\";

/// Whether the shell marks prompts and output for the terminal.
fn marks(options: Options, env: App.Environment, editing: bool) bool {
    if (options.shell_integration) |on| return on;
    const dumb = std.mem.eql(u8, env.environ.get("TERM") orelse "", "dumb");
    return editing and !dumb;
}

/// Whether `line` ends inside quotes or after a backslash: words a shell would read on for.
pub fn opensQuote(line: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    _ = shell.tokenize(arena.allocator(), line) catch |err| return switch (err) {
        error.UnterminatedQuote, error.TrailingBackslash => true,
        else => false,
    };
    return false;
}

/// The running shell, as `read_line` sees it.
pub const Repl = struct {
    app: App,
    env: App.Environment,
    options: Options,
    /// Earlier lines, oldest first, without repeats of the line before.
    history: std.ArrayList([]const u8) = .empty,
    /// How many were remembered since the history was loaded, the last ones of it. Internal.
    fresh: usize = 0,
    /// The status of the last line run.
    status: u8 = 0,
    /// The default reader's editor and terminal, at a terminal.
    editor: ?LineEditor = null,
    terminal: ?term.Terminal = null,
    terminal_buffer: [1024]u8 = undefined,
    /// The lines the default reader joined, when one went on to the next.
    joined: std.ArrayList(u8) = .empty,
    /// `options.prompt`, followed by the end-of-prompt mark when the shell marks. Internal.
    prompt: []const u8 = "",
    marked_prompt: std.ArrayList(u8) = .empty,

    /// The completions of the last word of `line` (empty after a space), as the shell
    /// scripts would get them: each a value without description. In `arena`.
    pub fn complete(repl: *Repl, arena: Allocator, line: []const u8) ![]const []const u8 {
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(arena, shell.tokenize(arena, line) catch return &.{});
        // A line ending in a space is completing a new, empty word.
        if (line.len == 0 or line[line.len - 1] == ' ') try words.append(arena, "");
        var out: Io.Writer.Allocating = .init(arena);
        var args: std.ArrayList([]const u8) = .empty;
        try args.append(arena, "__complete");
        try args.appendSlice(arena, repl.options.path);
        try args.appendSlice(arena, words.items);
        _ = repl.app.execute(.{
            .io = repl.env.io,
            .gpa = repl.env.gpa,
            .environ = repl.env.environ,
            .out = &out.writer,
            .err = &out.writer,
        }, args.items);
        var candidates: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        while (lines.next()) |candidate_line| {
            if (candidate_line.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, candidate_line, '\t');
            try candidates.append(arena, candidate_line[0 .. tab orelse candidate_line.len]);
        }
        return candidates.items;
    }

    fn remember(repl: *Repl, line: []const u8) Allocator.Error!void {
        const items = repl.history.items;
        if (items.len > 0 and std.mem.eql(u8, items[items.len - 1], line)) return;
        if (items.len >= repl.options.history_limit and items.len > 0) {
            repl.env.gpa.free(repl.history.orderedRemove(0));
        }
        try repl.history.append(repl.env.gpa, try repl.env.gpa.dupe(u8, line));
        repl.fresh += 1;
    }

    /// Reads the history from `file`, if there is one.
    fn load(repl: *Repl, file: []const u8) void {
        const gpa = repl.env.gpa;
        const text = Io.Dir.cwd().readFileAlloc(repl.env.io, file, gpa, .limited(16 << 20)) catch
            return;
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            const entry = unescape(gpa, trimmed) catch return;
            defer gpa.free(entry);
            if (entry.len > 0) repl.remember(entry) catch return;
        }
        repl.fresh = 0;
    }

    /// Adds the lines run here to `file`, creating it and its directory: after those other
    /// shells saved meanwhile. A history that cannot be written is not worth failing the
    /// shell for, so errors are dropped, and one that cannot be read is left as it is.
    fn save(repl: *Repl, file: []const u8) void {
        const run_here = repl.history.items[repl.history.items.len -| repl.fresh..];
        if (run_here.len == 0) return;
        const io = repl.env.io;
        const cwd = Io.Dir.cwd();
        var arena: std.heap.ArenaAllocator = .init(repl.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const held = replace.hold(io, cwd, file) catch return;
        defer if (held) |h| h.close(io);
        const old = cwd.readFileAlloc(io, file, a, .limited(16 << 20)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return,
        };
        var kept: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeAny(u8, old, "\r\n");
        while (lines.next()) |line| kept.append(a, line) catch return;
        for (run_here) |entry| {
            const line = escape(a, entry) catch return;
            if (kept.getLastOrNull()) |last| if (std.mem.eql(u8, last, line)) continue;
            kept.append(a, line) catch return;
        }
        const from = kept.items.len -| repl.options.history_limit;
        kept.append(a, "") catch return;
        const text = std.mem.join(a, "\n", kept.items[from..]) catch return;
        // Lines may hold secrets.
        const private: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode"))
            .fromMode(0o600)
        else
            .default_file;
        replace.file(io, cwd, file, text, private) catch return;
    }

    /// Writes a shell-integration mark where the prompt goes: the editor's terminal, or
    /// standard error. A mark that cannot be written is left out.
    fn mark(repl: *Repl, comptime fmt: []const u8, args: anytype) void {
        const w = if (repl.terminal) |*t| t.writer() else repl.env.err;
        w.print(fmt, args) catch {};
        w.flush() catch {};
    }

    fn deinit(repl: *Repl) void {
        for (repl.history.items) |line| repl.env.gpa.free(line);
        repl.history.deinit(repl.env.gpa);
        repl.joined.deinit(repl.env.gpa);
        repl.marked_prompt.deinit(repl.env.gpa);
        if (repl.editor) |*editor| editor.deinit();
        if (repl.terminal) |*terminal| terminal.close();
    }
};

/// `entry` as the history file has it (see `Options.history_path`).
fn escape(gpa: Allocator, entry: []const u8) Allocator.Error![]u8 {
    if (std.mem.indexOfAny(u8, entry, "\r\n") == null) return gpa.dupe(u8, entry);
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);
    // `run` trims what it reads, so no line typed, or saved before this, starts with a tab.
    try line.append(gpa, '\t');
    for (entry) |c| switch (c) {
        '\n' => try line.appendSlice(gpa, "\\n"),
        '\r' => try line.appendSlice(gpa, "\\r"),
        '\\' => try line.appendSlice(gpa, "\\\\"),
        else => try line.append(gpa, c),
    };
    return line.toOwnedSlice(gpa);
}

/// The entry `line` of the history file stands for.
fn unescape(gpa: Allocator, line: []const u8) Allocator.Error![]u8 {
    if (!std.mem.startsWith(u8, line, "\t")) return gpa.dupe(u8, line);
    var entry: std.ArrayList(u8) = .empty;
    errdefer entry.deinit(gpa);
    var i: usize = 1;
    while (i < line.len) : (i += 1) {
        const next = if (line[i] == '\\' and i + 1 < line.len) line[i + 1] else 0;
        const c: u8 = switch (next) {
            'n' => '\n',
            'r' => '\r',
            '\\' => '\\',
            else => {
                try entry.append(gpa, line[i]);
                continue;
            },
        };
        try entry.append(gpa, c);
        i += 1;
    }
    return entry.toOwnedSlice(gpa);
}

/// Runs the shell until an exit word or the end of input, and returns the status of the
/// last line run (0 when none ran).
pub fn run(app: App, env: App.Environment, options: Options) u8 {
    var repl: Repl = .{ .app = app, .env = env, .options = options, .prompt = options.prompt };
    defer repl.deinit();
    if (options.read_line == null and env.interactive and env.terminal != null) open: {
        repl.terminal = term.Terminal.open(env.io, &repl.terminal_buffer) catch break :open;
        repl.editor = .{
            .gpa = env.gpa,
            .continues = options.continues,
            .continuation = options.continuation_prompt,
            .hint = if (options.hints and env.err_color != .none) LineEditor.historyHint else null,
            .vi = if (editingMode(app, env, options) == .vi) .{} else null,
            .reflows = term.capability.detect(env.environ, .{ .is_tty = true }).reflows,
        };
    }
    const marking = marks(options, env, repl.editor != null);
    if (marking) prompt: {
        repl.marked_prompt.print(env.gpa, "{s}" ++ mark_input, .{options.prompt}) catch
            break :prompt;
        repl.prompt = repl.marked_prompt.items;
    }
    if (options.history_path) |file| repl.load(file);
    defer if (options.history_path) |file| repl.save(file);
    // A secret read from standard input would swallow the lines to come.
    var line_env = env;
    line_env.stdin = .commands;
    while (true) {
        if (marking) repl.mark(mark_prompt, .{});
        const read = options.read_line orelse readLine;
        const line_or_null = read(&repl) catch |err| {
            app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error") catch {};
            env.err.print("{s}\n", .{@errorName(err)}) catch {};
            return App.exit_failure;
        };
        const line = std.mem.trim(u8, line_or_null orelse break, " \t\r");
        if (line.len == 0) continue;
        if (isExit(options, line)) break;
        repl.remember(line) catch {};
        if (marking) repl.mark(mark_output, .{});
        repl.status = app.executeLineIn(line_env, options.path, line);
        env.out.flush() catch {};
        env.err.flush() catch {};
        if (marking) repl.mark("\x1b]133;D;{d}\x1b\\", .{repl.status});
    }
    return repl.status;
}

/// Tab's completions for the editor, from the command tree.
const Completer = struct {
    repl: *Repl,

    pub fn complete(c: *const Completer, arena: Allocator, line: []const u8) ![]const []const u8 {
        return c.repl.complete(arena, line);
    }
};

fn isExit(options: Options, line: []const u8) bool {
    for (options.exit_words) |word| if (std.mem.eql(u8, word, line)) return true;
    return false;
}

/// The default reader: the line editor at a terminal; otherwise the prompt (when
/// interactive), then one line from `env.in`.
fn readLine(repl: *Repl) anyerror!?[]const u8 {
    if (repl.editor) |*editor| {
        editor.history = repl.history.items;
        return editor.readLine(&repl.terminal.?, repl.prompt, &Completer{ .repl = repl });
    }
    const in = repl.env.in orelse return null;
    repl.joined.clearRetainingCapacity();
    var first = true;
    while (true) : (first = false) {
        if (repl.env.interactive) {
            const options = repl.options;
            try repl.env.err.writeAll(if (first) repl.prompt else options.continuation_prompt);
            try repl.env.err.flush();
        }
        const line = try in.takeDelimiter('\n') orelse
            return if (first) null else repl.joined.items;
        const gpa = repl.env.gpa;
        if (!first) try repl.joined.append(gpa, '\n');
        try repl.joined.appendSlice(gpa, std.mem.trimEnd(u8, line, "\r"));
        const continues = repl.options.continues orelse break;
        if (!continues(repl.joined.items)) break;
    }
    return repl.joined.items;
}

const testing = std.testing;
const spec = @import("spec.zig");
const Context = @import("Context.zig");

const Count = struct {
    n: u8 = 1,
};

fn hello(ctx: *Context, flags: Count) !void {
    const name = if (ctx.args.len > 0) ctx.args[0] else "you";
    for (0..flags.n) |_| try ctx.out.print("hello {s}\n", .{name});
}

fn fail(ctx: *Context) !void {
    return ctx.fail("no", .{});
}

const root = spec.command(.{
    .name = "app",
    .subcommands = .{
        spec.command(.{ .name = "hello", .flags = Count, .args = .{ .max = 1 }, .run = hello }),
        spec.command(.{ .name = "fail", .run = fail }),
    },
});

fn runScript(script: []const u8, out: *Io.Writer.Allocating, err: *Io.Writer.Allocating) u8 {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var in: Io.Reader = .fixed(script);
    const app: App = .{ .root = &root };
    return run(app, .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = &environ,
        .out = &out.writer,
        .err = &err.writer,
        .in = &in,
    }, .{});
}

test "a piped script runs line by line and stops at exit" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const script = "hello\n\n  hello 'big world' --n 2  \nfail\nexit\nhello\n";
    const status = runScript(script, &out, &err);
    try testing.expectEqual(1, status);
    try testing.expectEqualStrings("hello you\nhello big world\nhello big world\n", out.written());
    try testing.expectEqualStrings("app: no\n", err.written());
}

test "a line with an open quote goes on to the next" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectEqual(0, runScript("hello 'a\nb'\nhello c\\\n --n 2\n", &out, &err));
    try testing.expectEqualStrings("hello a\nb\nhello c\nhello c\n", out.written());
    try testing.expect(opensQuote("say \"hi"));
    try testing.expect(!opensQuote("say \"hi\""));
}

test "at a terminal, prompts, commands, and their output are marked (OSC 133)" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var in: Io.Reader = .fixed("hello\nfail\n");
    const env: App.Environment = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = &environ,
        .out = &out.writer,
        .err = &err.writer,
        .in = &in,
        .interactive = true,
    };
    const on: Options = .{ .prompt = "$ ", .shell_integration = true };
    try testing.expectEqual(1, run(.{ .root = &root }, env, on));
    const a = "\x1b]133;A\x1b\\";
    const b = "\x1b]133;B\x1b\\";
    const c = "\x1b]133;C\x1b\\";
    try testing.expectEqualStrings(
        a ++ "$ " ++ b ++ c ++ "\x1b]133;D;0\x1b\\" ++
            a ++ "$ " ++ b ++ c ++ "app: no\n\x1b]133;D;1\x1b\\" ++
            a ++ "$ " ++ b,
        err.written(),
    );
    try testing.expectEqualStrings("hello you\n", out.written());

    // Not by default for lines read from `env.in`; never with TERM=dumb.
    err.clearRetainingCapacity();
    in = .fixed("hello\n");
    _ = run(.{ .root = &root }, env, .{ .prompt = "$ " });
    try testing.expectEqualStrings("$ $ ", err.written());
    try testing.expect(marks(.{}, env, true));
    // The line editor measures the prompt: the marks take no columns.
    try testing.expectEqual(0, term.width.of(mark_prompt ++ mark_input ++ mark_output));
    try environ.put("TERM", "dumb");
    try testing.expect(!marks(.{}, env, true));
}

test "the editing mode: the option, else <APP>_EDITING_MODE" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var sink: Io.Writer.Discarding = .init(&.{});
    const env: App.Environment = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = &environ,
        .out = &sink.writer,
        .err = &sink.writer,
    };
    const app: App = .{ .root = &root, .name = "my-app" };
    try testing.expectEqual(.emacs, editingMode(app, env, .{}));
    try environ.put("MY_APP_EDITING_MODE", "vi");
    try testing.expectEqual(.vi, editingMode(app, env, .{}));
    try testing.expectEqual(.emacs, editingMode(app, env, .{ .editing_mode = .emacs }));
    try environ.put("MY_APP_EDITING_MODE", "emacs");
    try testing.expectEqual(.vi, editingMode(app, env, .{ .editing_mode = .vi }));
}

test "the end of input ends the shell with the last status" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectEqual(2, runScript("hello --nope", &out, &err));
    try testing.expect(std.mem.startsWith(u8, err.written(), "app: unknown flag: --nope\n"));
}

test "history_path keeps the history between runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const file = try std.fs.path.join(testing.allocator, &.{ dir, "state", "history" });
    defer testing.allocator.free(file);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const app: App = .{ .root = &root };
    for ([_][]const u8{ "hello a\nhello b\n", "hello b\nhello c\n" }) |script| {
        var in: Io.Reader = .fixed(script);
        _ = run(app, .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = &environ,
            .out = &out.writer,
            .err = &out.writer,
            .in = &in,
        }, .{ .history_path = file, .history_limit = 3 });
    }
    const gpa = testing.allocator;
    const saved = try tmp.dir.readFileAlloc(testing.io, "state/history", gpa, .unlimited);
    defer gpa.free(saved);
    try testing.expectEqualStrings("hello a\nhello b\nhello c\n", saved);
}

test "a line that went on to others is kept too, and an older file reads as it did" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(file);
    const path = try std.fs.path.join(gpa, &.{ file, "history" });
    defer gpa.free(path);
    const old = "hello a\\nb\\\\\nhello 'c:\\new'\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "history", .data = old });
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var sink: Io.Writer.Discarding = .init(&.{});
    const env: App.Environment = .{
        .io = testing.io,
        .gpa = gpa,
        .environ = &environ,
        .out = &sink.writer,
        .err = &sink.writer,
    };
    const app: App = .{ .root = &root };
    for (0..2) |_| {
        var in: Io.Reader = .fixed("hello 'a\nb\\n'\n");
        var with_input = env;
        with_input.in = &in;
        _ = run(app, with_input, .{ .history_path = path });
    }
    const saved = try tmp.dir.readFileAlloc(testing.io, "history", gpa, .unlimited);
    defer gpa.free(saved);
    try testing.expectEqualStrings(old ++ "\thello 'a\\nb\\\\n'\n", saved);
    var repl: Repl = .{ .app = app, .env = env, .options = .{} };
    defer repl.deinit();
    repl.load(path);
    try testing.expectEqual(3, repl.history.items.len);
    try testing.expectEqualStrings("hello a\\nb\\\\", repl.history.items[0]);
    try testing.expectEqualStrings("hello 'c:\\new'", repl.history.items[1]);
    try testing.expectEqualStrings("hello 'a\nb\\n'", repl.history.items[2]);
}

test "any line reads back from the history file as it was" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..1000) |_| {
        var bytes: [12]u8 = undefined;
        const entry = bytes[0..random.uintLessThan(usize, bytes.len)];
        for (entry) |*c| c.* = "\\\\nr\n\r a\t"[random.uintLessThan(usize, 10)];
        // As `run` remembers them.
        const typed = std.mem.trim(u8, entry, " \t\r");
        const line = try escape(gpa, typed);
        defer gpa.free(line);
        try testing.expectEqual(null, std.mem.indexOfAny(u8, line, "\r\n"));
        const back = try unescape(gpa, line);
        defer gpa.free(back);
        try testing.expectEqualStrings(typed, back);
        // What this did not write is some line all the same.
        gpa.free(try unescape(gpa, entry));
    }
}

test "shells that run at once keep each other's history, readable by its user alone" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const file = try std.fs.path.join(gpa, &.{ dir, "history" });
    defer gpa.free(file);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var sink: Io.Writer.Discarding = .init(&.{});
    var shells: [2]Repl = undefined;
    for (&shells) |*repl| repl.* = .{
        .app = .{ .root = &root },
        .env = .{
            .io = testing.io,
            .gpa = gpa,
            .environ = &environ,
            .out = &sink.writer,
            .err = &sink.writer,
        },
        .options = .{},
    };
    defer for (&shells) |*repl| repl.deinit();
    for (&shells) |*repl| repl.load(file);
    try shells[0].remember("one");
    try shells[1].remember("two");
    for (&shells) |*repl| repl.save(file);
    const saved = try tmp.dir.readFileAlloc(testing.io, "history", gpa, .unlimited);
    defer gpa.free(saved);
    try testing.expectEqualStrings("one\ntwo\n", saved);
    if (@hasDecl(Io.File.Permissions, "fromMode")) {
        const stat = try tmp.dir.statFile(testing.io, "history", .{});
        try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
}

test "complete answers from the command tree" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sink: Io.Writer.Discarding = .init(&.{});
    var repl: Repl = .{
        .app = .{ .root = &root },
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = &environ,
            .out = &sink.writer,
            .err = &sink.writer,
        },
        .options = .{},
    };
    defer repl.deinit();
    const a = arena.allocator();
    const first = try repl.complete(a, "he");
    try testing.expectEqual(2, first.len);
    try testing.expectEqualStrings("hello", first[0]);
    try testing.expectEqualStrings("help", first[1]);
    const flags = try repl.complete(a, "hello --");
    try testing.expectEqualStrings("--n", flags[0]);
    try testing.expectEqual(0, (try repl.complete(a, "hello x ")).len);

    try repl.remember("a");
    try repl.remember("a");
    try repl.remember("b");
    try testing.expectEqual(2, repl.history.items.len);
}
