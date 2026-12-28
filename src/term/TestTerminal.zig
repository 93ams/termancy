//! A program running in a terminal, for a test: started as a user starts it, given keys, and
//! checked by what the screen shows and how it ends. As `cli.testing.Terminal` and
//! `tui.testing.Terminal`.
//!
//! ```zig
//! test "deploy asks first" {
//!     const app: *cli.testing.Terminal = try .start(&.{ @import("built").app, "deploy" }, .{});
//!     defer app.deinit();
//!     try app.waitFor("Deploy to production?");
//!     try app.press("y");
//!     try app.waitFor("done");
//!     try app.expectExit(0);
//! }
//! ```
//!
//! - **No sleeps:** every check waits until it holds, `Options.timeout` at most. One that fails
//!   prints the screen.
//! - **Wait before you type:** a program that has not begun to read keys gets them as a line of
//!   text. So wait for what it shows first.
//! - **The program** is the real one, of any language, on a pseudo-terminal (`term.Pty`: Linux,
//!   macOS, the BSDs, and Windows), drawn by `term.vt.Screen`, which also answers its queries.
//!   What needs no terminal is quicker to test in memory: `cli.testing.run` for a command,
//!   `tui.testing.Driver` for a model, with a clock that need not be waited for.
//!
//! Only for tests: memory and `Io` are `std.testing`'s.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const golden = @import("golden.zig");
const input = @import("input.zig");
const Pty = @import("Pty.zig");
const Screen = @import("vt.zig").Screen;
const Size = @import("Terminal.zig").Size;

const Terminal = @This();
const gpa = std.testing.allocator;

/// How `start` runs the program.
pub const Options = struct {
    /// The program's environment, as name/value pairs. Added where missing: `TERM`
    /// (`xterm-256color`), and this process's `PATH`, and `SystemRoot`, which Windows needs.
    /// So it sees neither `HOME` nor `CI`. `TERMANCY_NO_SYSTEM_CLIPBOARD` is set, so that
    /// what a `tui` program copies stays off the clipboard of whoever runs the tests.
    env: []const [2][]const u8 = &.{},
    /// Its working directory, such as a `std.testing.tmpDir`'s; null for this process's.
    cwd: ?Io.Dir = null,
    size: Size = .{ .width = 80, .height = 24 },
    /// How long a check waits. Long, as only a failing test waits so long, and a busy machine
    /// is slow.
    timeout: Io.Duration = .fromSeconds(30),
};

pub const Error = error{
    /// What was waited for did not come within the timeout; the screen was printed.
    TestTimeout,
    /// The program ended with another status than expected; the screen was printed.
    TestUnexpectedExit,
    /// The program takes no more input: it ended, or has stopped reading.
    NotReading,
} || std.mem.Allocator.Error || Io.Cancelable;

options: Options,
pty: Pty,
typist: Pty.Typist,
reader: Io.Future(void),
mutex: Io.Mutex = .init,
/// What the terminal shows. Only with `mutex` held: the program may be drawing.
screen: Screen,
/// All that the program wrote is on the screen.
drained: bool = false,

/// Starts `argv` in a terminal of its own. A program named with a path is found from the
/// current directory, also when `Options.cwd` is another.
pub fn start(argv: []const []const u8, options: Options) !*Terminal {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("TERM", "xterm-256color");
    try environ.put("TERMANCY_NO_SYSTEM_CLIPBOARD", "1");
    for ([_][]const u8{ "PATH", "SystemRoot" }) |name| {
        if (std.testing.environ.getAlloc(arena, name)) |value| {
            try environ.put(name, value);
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    for (options.env) |pair| try environ.put(pair[0], pair[1]);
    const words = try arena.dupe([]const u8, argv);
    if (std.fs.path.dirname(argv[0]) != null)
        words[0] = try Io.Dir.cwd().realPathFileAlloc(io, argv[0], arena);

    const t = try gpa.create(Terminal);
    errdefer gpa.destroy(t);
    t.* = .{
        .options = options,
        .pty = undefined,
        .typist = undefined,
        .reader = undefined,
        .screen = try .init(gpa, options.size),
    };
    errdefer t.screen.deinit();
    t.pty = try .spawn(gpa, io, .{
        .argv = words,
        .environ = &environ,
        .cwd = if (options.cwd) |dir| try dir.realPathFileAlloc(io, ".", arena) else null,
        .size = options.size,
    });
    errdefer t.pty.deinit();
    t.typist = .{ .gpa = gpa, .pty = &t.pty };
    errdefer t.typist.stop();
    try t.typist.start();
    t.reader = try io.concurrent(read, .{t});
    return t;
}

/// Ends the program if it still runs, as closing the terminal's window does, and frees all.
pub fn deinit(t: *Terminal) void {
    t.pty.kill();
    t.reader.cancel(t.pty.io);
    t.typist.stop();
    t.pty.deinit();
    t.screen.deinit();
    gpa.destroy(t);
}

/// Draws what the program writes, and answers what it asks the terminal.
fn read(t: *Terminal) void {
    const io = t.pty.io;
    var buffer: [8192]u8 = undefined;
    while (true) {
        const n = t.pty.read(&buffer) catch return;
        t.mutex.lockUncancelable(io);
        defer t.mutex.unlock(io);
        if (n == 0) {
            t.drained = true;
            return;
        }
        t.screen.write(buffer[0..n]);
        const answers = t.screen.takeResponses() catch continue;
        defer gpa.free(answers);
        if (answers.len > 0) t.typist.write(answers) catch {};
    }
}

/// Presses the key `name` names (`"enter"`, `"ctrl+c"`, `"a"`; see `input.Key.parse`).
pub fn press(t: *Terminal, comptime name: []const u8) Error!void {
    const key = comptime input.Key.parse(name) catch @compileError("not a key: " ++ name);
    try t.pressKey(key);
    // Programs tell it from the start of another key by nothing following.
    if (comptime key.code == .escape and key.mods.isEmpty())
        try t.pty.io.sleep(.fromMilliseconds(200), .awake);
}

/// `press` for a key built at run time, and without the pause after `escape`.
pub fn pressKey(t: *Terminal, key: input.Key) Error!void {
    var buffer: [8]u8 = undefined;
    const kitty = kitty: {
        try t.mutex.lock(t.pty.io);
        defer t.mutex.unlock(t.pty.io);
        break :kitty t.screen.keyboard_flags[t.screen.keyboard_depth] != 0;
    };
    if (!kitty) if (ordinary(key, &buffer)) |bytes| return t.typeText(bytes);
    try t.send(.{ .key = key });
}

/// What a terminal sends for ctrl or alt with a character, unless the program asked for the kitty
/// keyboard protocol, which is how `input.encode` writes them. Null for other keys.
fn ordinary(key: input.Key, buffer: *[8]u8) ?[]const u8 {
    if (key.code != .char or key.mods.isEmpty()) return null;
    var w: Io.Writer = .fixed(buffer);
    if (key.mods.alt) w.writeByte(0x1b) catch unreachable;
    var c = key.code.char;
    if (key.mods.ctrl) c = switch (c) {
        ' ' => 0,
        '@'...'_', 'a'...'z' => c & 0x1f,
        else => return null,
    };
    w.printUnicodeCodepoint(c) catch unreachable; // 5 bytes at most
    const only: input.Mods = .{ .ctrl = key.mods.ctrl, .alt = key.mods.alt };
    return if (key.mods == only) w.buffered() else null;
}

/// Types `text`; a line break in it is Enter only as `\r`.
pub fn typeText(t: *Terminal, text: []const u8) Error!void {
    t.typist.write(text) catch |err| return switch (err) {
        error.WriteFailed => error.NotReading,
        else => |e| e,
    };
}

/// Pastes `text` as a terminal does: marked as pasted if the program asked for that.
pub fn paste(t: *Terminal, text: []const u8) Error!void {
    const marked = marked: {
        try t.mutex.lock(t.pty.io);
        defer t.mutex.unlock(t.pty.io);
        break :marked t.screen.privateModeState(2004) == true;
    };
    if (marked) return t.send(.{ .paste = text });
    const lines = try gpa.dupe(u8, text);
    defer gpa.free(lines);
    std.mem.replaceScalar(u8, lines, '\n', '\r');
    try t.typeText(lines);
}

/// One mouse event at column `x`, row `y`, from 0.
pub fn mouse(
    t: *Terminal,
    x: u16,
    y: u16,
    button: input.Mouse.Button,
    action: input.Mouse.Action,
) Error!void {
    try t.send(.{ .mouse = .{ .x = x, .y = y, .button = button, .action = action } });
}

fn send(t: *Terminal, event: input.Event) Error!void {
    var bytes: Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    input.encode(&bytes.writer, event) catch return error.OutOfMemory;
    try t.typeText(bytes.written());
}

/// Makes the terminal another size.
pub fn resize(t: *Terminal, size: Size) !void {
    {
        try t.mutex.lock(t.pty.io);
        defer t.mutex.unlock(t.pty.io);
        try t.screen.resize(size);
    }
    try t.pty.resize(size);
}

/// Waits until the screen shows `text`, in one row.
pub fn waitFor(t: *Terminal, text: []const u8) Error!void {
    if (!try t.until(shows, text)) return t.fail("does not show \"{s}\"", .{text});
}

/// Waits until the screen shows `text` no more.
pub fn waitGone(t: *Terminal, text: []const u8) Error!void {
    if (!try t.until(lacks, text)) return t.fail("still shows \"{s}\"", .{text});
}

/// Waits until the screen shows just `expected`: every row down to the last with something in
/// it, without the spaces at their ends and the last line break. When it does not, the two are printed.
pub fn expectScreen(t: *Terminal, expected: []const u8) !void {
    if (try t.until(is, expected)) return;
    const text = try t.screenText(gpa);
    defer gpa.free(text);
    try golden.expectInline(expected, text);
}

/// `expectScreen` with the golden file at `path` (see `term.golden`), which
/// `TERMANCY_UPDATE_GOLDEN=1` rewrites with what the screen shows once it is still.
pub fn expectScreenGolden(t: *Terminal, path: []const u8) !void {
    const io = t.pty.io;
    if (golden.updating()) {
        try t.settle();
    } else if (Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited)) |expected| {
        defer gpa.free(expected);
        if (try t.until(is, expected)) return;
    } else |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {}, // Said below.
    }
    const text = try t.screenText(gpa);
    defer gpa.free(text);
    try golden.expect(io, path, text, .{});
}

/// Waits until the program ends, with `status` (128 and the signal, if one ended it).
pub fn expectExit(t: *Terminal, status: u8) Error!void {
    if (!try t.until(ended, "")) return t.fail("is of a program that still runs", .{});
    const got = t.pty.poll().?.status();
    // The rest of what it wrote. A child it left behind may keep the terminal open.
    _ = try t.untilFor(isDrained, "", .fromSeconds(1));
    if (got == status) return;
    t.show("is of a program that ended with status {d}, not {d}", .{ got, status });
    return error.TestUnexpectedExit;
}

/// What the terminal shows, as `expectScreen` compares it. The caller frees it.
pub fn screenText(t: *Terminal, allocator: std.mem.Allocator) Error![]u8 {
    try t.mutex.lock(t.pty.io);
    defer t.mutex.unlock(t.pty.io);
    return t.textLocked(allocator);
}

fn textLocked(t: *Terminal, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    t.screen.writeText(&out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const Check = fn (*Terminal, []const u8) std.mem.Allocator.Error!bool;

fn shows(t: *Terminal, text: []const u8) !bool {
    return t.screen.contains(text);
}

fn lacks(t: *Terminal, text: []const u8) !bool {
    return !t.screen.contains(text);
}

fn is(t: *Terminal, expected: []const u8) !bool {
    const text = try t.textLocked(gpa);
    defer gpa.free(text);
    return std.mem.eql(u8, text, expected);
}

fn ended(t: *Terminal, _: []const u8) !bool {
    return t.pty.poll() != null;
}

fn isDrained(t: *Terminal, _: []const u8) !bool {
    return t.drained;
}

fn until(t: *Terminal, comptime check: Check, text: []const u8) Error!bool {
    return t.untilFor(check, text, t.options.timeout);
}

/// Whether `check`, called with `mutex` held, holds within `timeout`.
fn untilFor(
    t: *Terminal,
    comptime check: Check,
    text: []const u8,
    timeout: Io.Duration,
) Error!bool {
    const io = t.pty.io;
    const deadline = Io.Timestamp.now(io, .awake).addDuration(timeout);
    while (true) {
        const over = Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds;
        {
            try t.mutex.lock(io);
            defer t.mutex.unlock(io);
            // Not a frame that the program says is half drawn.
            const whole = t.screen.privateModeState(2026) != true or t.drained;
            if (whole and try check(t, text)) return true;
            // Nothing more will come.
            if (t.drained and check != ended) return false;
        }
        if (over) return false;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

/// Waits until something is shown and has not changed for half a second.
fn settle(t: *Terminal) Error!void {
    const io = t.pty.io;
    const begun: Io.Timestamp = .now(io, .awake);
    var since = begun;
    var last: u64 = 0;
    while (begun.untilNow(io, .awake).nanoseconds < t.options.timeout.nanoseconds) {
        const text = try t.screenText(gpa);
        defer gpa.free(text);
        const hash = std.hash.Wyhash.hash(0, text);
        if (hash != last) since = .now(io, .awake);
        last = hash;
        const still = since.untilNow(io, .awake).toMilliseconds() >= 500;
        if (still and std.mem.trim(u8, text, " \n").len > 0) return;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

fn fail(t: *Terminal, comptime what: []const u8, args: anytype) Error {
    t.show(what, args);
    return error.TestTimeout;
}

/// Off only in this file's tests of what fails.
var report = true;

fn show(t: *Terminal, comptime what: []const u8, args: anytype) void {
    if (!report) return;
    const text = t.screenText(gpa) catch return;
    defer gpa.free(text);
    std.debug.print("the screen " ++ what ++ ":\n{s}\n", args ++ .{text});
}

const testing = std.testing;

test ordinary {
    var buffer: [8]u8 = undefined;
    for ([_][2][]const u8{
        .{ "ctrl+c", "\x03" }, .{ "ctrl+space", "\x00" }, .{ "alt+x", "\x1bx" }, .{ "ctrl+alt+a", "\x1b\x01" },
    }) |case| try testing.expectEqualStrings(case[1], ordinary(try .parse(case[0]), &buffer).?);
    for ([_][]const u8{ "a", "enter", "ctrl+up", "ctrl+1" }) |name|
        try testing.expectEqual(null, ordinary(try .parse(name), &buffer));
}

/// `sh` running `script`.
fn shell(script: []const u8, options: Options) !*Terminal {
    if (builtin.os.tag == .windows or !Pty.supported) return error.SkipZigTest;
    return start(&.{ "/bin/sh", "-c", script }, options);
}

test "a program is typed to, and its screen and status are checked" {
    const t = try shell(
        \\printf 'name? '; read name; printf 'hello, %s\n' "$name"; exit 3
    , .{});
    defer t.deinit();
    try t.waitFor("name?");
    try t.typeText("Ada");
    try t.press("enter");
    try t.expectScreen("name? Ada\nhello, Ada");
    try t.expectExit(3);
    try t.expectScreen("name? Ada\nhello, Ada"); // still there
}

test "the environment, the directory, and the size are what was asked for" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "here", .data = "" });
    const t = try shell(
        \\trap 'stty size' WINCH
        \\echo "$TERM $PORT ${HOME-none}"; ls; stty size
        \\while :; do sleep 0.05; done
    , .{
        .env = &.{.{ "PORT", "9" }},
        .cwd = tmp.dir,
        .size = .{ .width = 40, .height = 10 },
    });
    defer t.deinit();
    try t.expectScreen("xterm-256color 9 none\nhere\n10 40");
    try t.resize(.{ .width = 50, .height = 12 });
    try t.waitFor("12 50");
    try t.press("ctrl+c");
    try t.expectExit(128 + 2);
}

test "what is asked of the terminal is answered, and a paste marked if wanted" {
    // The cursor's position, and then the bytes of a paste, as they come.
    const t = try shell(
        \\stty raw -echo; printf '\033[6n'; head -c 6 | od -An -c
        \\printf '\033[?2004hready'; head -c 13 | od -An -c
    , .{});
    defer t.deinit();
    try t.waitFor("033   [   1   ;   1   R");
    try t.waitFor("ready");
    try t.paste("x");
    try t.waitFor("033   [   2   0   0   ~   x 033   [   2   0   1");
    try t.expectExit(0);
}

test "a frame that is half drawn is not looked at" {
    const t = try shell(
        \\printf 'old'; read go; printf '\033[?2026h\033[2J'; sleep 0.2
        \\printf '\033[Hold and new\033[?2026l'; read end
    , .{});
    defer t.deinit();
    try t.waitFor("old");
    try t.press("enter");
    try t.waitFor("and new");
    try testing.expectError(error.TestTimeout, gone: {
        report = false;
        defer report = true;
        t.options.timeout = .fromMilliseconds(100);
        break :gone t.waitGone("old");
    });
}

test "what does not come fails: in time, and at once when the program has ended" {
    report = false;
    defer report = true;
    const t = try shell("echo here; read x", .{ .timeout = .fromMilliseconds(300) });
    defer t.deinit();
    try t.waitFor("here");
    try testing.expectError(error.TestTimeout, t.waitFor("there"));
    try testing.expectError(error.TestTimeout, t.expectExit(0));

    const short = try shell("exit 1", .{});
    defer short.deinit();
    const begun: Io.Timestamp = .now(testing.io, .awake);
    try testing.expectError(error.TestTimeout, short.waitFor("anything"));
    try testing.expectError(error.TestUnexpectedExit, short.expectExit(0));
    try testing.expect(begun.untilNow(testing.io, .awake).toSeconds() < 25);
    try testing.expectError(error.SpawnFailed, start(&.{"termancy-no-such-program"}, .{}));
}

test "a program that ignores being hung up on is ended all the same" {
    const t = try shell("trap '' HUP; echo up; while :; do sleep 0.05; done", .{});
    defer t.deinit();
    try t.waitFor("up");
}
