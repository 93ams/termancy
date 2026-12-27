//! A program running in a pane: a shell, an editor, a build, on a pseudo-terminal
//! (`tui.term.Pty`, ConPTY on Windows), its output interpreted by a virtual terminal
//! (`tui.term.vt.Screen`) and drawn with its colors, attributes, wide characters, and
//! cursor. Keys, pastes, and the mouse go to the program while the pane is focused.
//!
//! ```zig
//! var shell: Terminal = try .init(gpa, io, .{ .argv = &.{"sh"}, .environ = environ });
//! defer shell.deinit();
//! // start: its output arrives as `.app` messages
//! return shell.start();
//! // update: `.app` messages and input go to it
//! _ = shell.update(msg);
//! // when its pane changes size (`split.inner(i)`)
//! shell.resize(.{ .width = 40, .height = 12 });
//! // view
//! try shell.view(w);
//! ```
//!
//! The output is a stream (`Cmd.stream`): a model that embeds a terminal declares
//! `Message` as `Terminal.Message` (or wraps it) and `stream` calling `Terminal.pump`, as
//! `start`'s stream does here. When the program ends, `exit` is set, an `.exit` message
//! arrives, and the pane says how it ended.
//!
//! Keys (`keys`): every key goes to the program, as a terminal sends it, except ctrl+]
//! (`release`), which unfocuses the pane; a click on it focuses it again. Ctrl-C reaches the
//! program only with `Options.interrupt = false`. The wheel scrolls back through lines that
//! left the top (`scroll`), unless the program asked for the mouse, which then gets it.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Pty = tui.term.Pty;
const vt = tui.term.vt;
const Pen = tui.term.Pen;

const Terminal = @This();

gpa: Allocator,
pty: *Pty,
/// What is typed into the program: from a task, as one may have stopped reading.
typist: *Pty.Typist,
screen: vt.Screen,
/// Keys go to the program.
focused: bool = true,
/// Lines scrolled back from the bottom; 0 shows the screen as the program drew it.
scroll: usize = 0,
/// How the program ended, once it has.
exit: ?Pty.Exit = null,
/// The zone the rows are marked in, for the mouse (`tui.zone`).
zone: u32 = tui.zone.id("terminal"),
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},
messages: *const tui.Messages = &.english,

/// What the stream sends: the program's output, then how it ended.
pub const Message = union(enum) {
    /// Bytes the program wrote, allocated with the program's allocator; `update` frees them.
    output: []u8,
    exit: Pty.Exit,
};

pub const Action = enum { release };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"ctrl+]"}, .action = .release, .help = "release" },
} };

pub const Styles = struct {
    /// The line saying how the program ended.
    exited: tui.Style = tui.Theme.default.muted,

    /// The exit line in `muted`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .exited = theme.muted };
    }
};

/// Lines kept after they scroll off the top, by default.
pub const default_scrollback = 1000;

/// Starts `options.argv` on a pseudo-terminal of `options.size`. Free with `deinit`.
pub fn init(gpa: Allocator, io: std.Io, options: Pty.SpawnOptions) !Terminal {
    const pty = try gpa.create(Pty);
    errdefer gpa.destroy(pty);
    var screen: vt.Screen = try .initOptions(gpa, options.size, .{
        .scrollback = default_scrollback,
    });
    errdefer screen.deinit();
    const typist = try gpa.create(Pty.Typist);
    errdefer gpa.destroy(typist);
    pty.* = try .spawn(io, gpa, options);
    typist.* = .{ .gpa = gpa, .pty = pty };
    typist.start() catch {}; // it then writes as it is called
    return .{ .gpa = gpa, .pty = pty, .typist = typist, .screen = screen };
}

/// Ends the program if it still runs (`Pty.deinit`) and frees everything.
pub fn deinit(t: *Terminal) void {
    t.typist.stop();
    t.gpa.destroy(t.typist);
    t.pty.deinit();
    t.gpa.destroy(t.pty);
    t.screen.deinit();
    t.* = undefined;
}

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(t: *Terminal, theme: tui.Theme) void {
    t.styles = .fromTheme(theme);
}

pub fn useMessages(t: *Terminal, messages: *const tui.Messages) void {
    t.messages = messages;
}

/// Reads the program's output as `stream` does.
pub fn start(t: *Terminal) tui.Cmd {
    return .stream(0, @intFromPtr(t.pty));
}

/// For `Cmd.stream`: `arg` is the `*Pty` that `start` passes.
pub fn stream(_: std.Io, gpa: Allocator, _: u32, arg: u64, sink: tui.Sink(Message)) void {
    pump(Message, gpa, @ptrFromInt(arg), sink, same);
}

fn same(msg: Message) Message {
    return msg;
}

/// Sends what the program on `pty` writes, as it comes, then how it ended; returns then
/// or when the stream is canceled. For a model's own `stream`, with `wrap` making its
/// message.
pub fn pump(
    comptime App: type,
    gpa: Allocator,
    pty: *Pty,
    sink: tui.Sink(App),
    comptime wrap: fn (Message) App,
) void {
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = pty.read(&buffer) catch return;
        if (n == 0) break;
        const bytes = gpa.dupe(u8, buffer[0..n]) catch return;
        sink.send(wrap(.{ .output = bytes })) catch return gpa.free(bytes);
    }
    // Asked, not waited for: one that closed its terminal and runs on must not keep the
    // stream from being canceled.
    const exit = while (true) {
        if (pty.poll()) |exit| break exit;
        pty.io.sleep(.fromMilliseconds(20), .awake) catch return;
    };
    sink.send(wrap(.{ .exit = exit })) catch {};
}

/// Frees the output of a message never delivered.
pub fn dropped(gpa: Allocator, msg: Message) void {
    if (msg == .output) gpa.free(msg.output);
}

/// Gives the program `area` cells, a pane's room (`split.inner`): a `SIGWINCH`, or a
/// resize event on Windows.
pub fn resize(t: *Terminal, area: tui.layout.Size) void {
    const most = std.math.maxInt(u16);
    const size: tui.Size = .{
        .width = @intCast(@min(area.width, most)),
        .height = @intCast(@min(area.height, most)),
    };
    if (size.width == 0 or size.height == 0 or std.meta.eql(size, t.screen.size)) return;
    t.screen.resize(size) catch return;
    t.pty.resize(size) catch {};
    t.scroll = @min(t.scroll, t.screen.scrollback.items.len);
}

/// Takes the program's output and its end, and sends it keys, pastes, and the mouse while
/// focused. Never quits; a model of its own decides what the end means.
pub fn update(t: *Terminal, msg: tui.Message(Message)) tui.Cmd {
    switch (msg) {
        .app => |app| switch (app) {
            .output => |bytes| {
                defer t.gpa.free(bytes);
                const before = t.screen.scrollback.items.len;
                t.screen.write(bytes);
                // Scrolled back, the view stays on the same lines as more arrive.
                if (t.scroll > 0) t.scroll += t.screen.scrollback.items.len - before;
                t.scroll = @min(t.scroll, t.screen.scrollback.items.len);
                t.answer();
            },
            .exit => |exit| t.ended(exit),
        },
        .key => |key| if (t.focused) {
            if (t.keys.match(key)) |action| switch (action) {
                .release => t.focused = false,
            } else t.send(key);
        },
        .paste => |text| if (t.focused and t.exit == null) {
            // In one write: whole or not at all, never without its end.
            const wrapped = t.screen.bracketed_paste;
            const whole = std.mem.concat(t.gpa, u8, &.{
                if (wrapped) "\x1b[200~" else "",
                text,
                if (wrapped) "\x1b[201~" else "",
            }) catch return .none;
            defer t.gpa.free(whole);
            t.typist.write(whole) catch {};
        },
        .mouse => |mouse| t.handleMouse(mouse),
        else => {},
    }
    return .none;
}

/// Sends the program what the terminal answers to its queries.
fn answer(t: *Terminal) void {
    const responses = t.screen.takeResponses() catch return;
    defer t.gpa.free(responses);
    if (responses.len > 0 and t.exit == null) t.typist.write(responses) catch {};
}

fn ended(t: *Terminal, exit: Pty.Exit) void {
    t.exit = exit;
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    if (t.screen.column != 0) w.writeAll("\r\n") catch {};
    var line: [128]u8 = undefined;
    var text: Writer = .fixed(&line);
    tui.Messages.print(&text, t.messages.terminal_exited, .{exit.status()}) catch {};
    t.styles.exited.paint(&w, text.buffered()) catch {};
    t.screen.write(w.buffered());
    t.screen.cursor_visible = false;
}

/// Types `key` into the program as a terminal would send it.
fn send(t: *Terminal, key: tui.input.Key) void {
    if (t.exit != null) return;
    t.scroll = 0;
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    encodeKey(&w, key, t.screen.application_cursor) catch return;
    t.typist.write(w.buffered()) catch {};
}

/// The legacy encoding programs expect without the kitty keyboard protocol: control
/// bytes for ctrl+letter, an escape before alt's key, `ESC O` arrows in application mode.
fn encodeKey(w: *Writer, key: tui.input.Key, application_cursor: bool) Writer.Error!void {
    var k = key;
    const text_key = switch (k.code) {
        .char, .enter, .backspace, .escape => true,
        .tab => !k.mods.shift,
        else => false,
    };
    if (k.mods.alt and text_key) {
        try w.writeByte(0x1b);
        k.mods.alt = false;
    }
    const plain = k.mods.isEmpty();
    switch (k.code) {
        .char => |c| if (k.mods.ctrl and !k.mods.super) {
            const control: ?u8 = switch (c) {
                'a'...'z' => @intCast(c - 'a' + 1),
                'A'...'Z' => @intCast(c - 'A' + 1),
                '@', ' ', '2' => 0,
                '[', '3' => 0x1b,
                '\\', '4' => 0x1c,
                ']', '5' => 0x1d,
                '^', '6' => 0x1e,
                '_', '7', '/' => 0x1f,
                '?', '8' => 0x7f,
                else => null,
            };
            if (control) |byte| return w.writeByte(byte);
        } else if (!k.mods.super) {
            var bytes: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(c, &bytes) catch return;
            return w.writeAll(bytes[0..len]);
        },
        .enter => if (plain) return w.writeByte('\r'),
        .tab => if (plain) return w.writeByte('\t'),
        .backspace => if (plain) return w.writeByte(0x7f),
        .escape => if (plain) return w.writeByte(0x1b),
        .up, .down, .right, .left, .home, .end => if (plain and application_cursor) {
            const final: u8 = switch (k.code) {
                .up => 'A',
                .down => 'B',
                .right => 'C',
                .left => 'D',
                .home => 'H',
                else => 'F',
            };
            return w.print("\x1bO{c}", .{final});
        },
        else => {},
    }
    try tui.input.encode(w, .{ .key = k });
}

/// A click focuses the pane; while focused, the mouse goes to a program that asked for it,
/// and otherwise the wheel scrolls back.
fn handleMouse(t: *Terminal, mouse: tui.input.Mouse) void {
    const hit = mouse.inZone(t.zone) orelse return;
    const wheel = mouse.button == .wheel_up or mouse.button == .wheel_down;
    if (!t.focused) {
        if (mouse.button == .left and mouse.action == .press) t.focused = true;
        if (!wheel) return;
    }
    const wanted = switch (t.screen.mouse) {
        .off => false,
        .press => mouse.action != .motion,
        .drag => mouse.action != .motion or mouse.button != .none,
        .motion => true,
    };
    if (wanted and t.exit == null) {
        var local = mouse;
        local.x = @intCast(@min(hit.x, std.math.maxInt(u16)));
        local.y = @intCast(@min(hit.y, std.math.maxInt(u16)));
        local.zones = null;
        var buffer: [32]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        // shortcut: always the SGR encoding (mode 1006), which every current program asks
        // for; add X10's bytes for one that does not.
        tui.input.encode(&w, .{ .mouse = local }) catch return;
        t.typist.write(w.buffered()) catch {};
        return;
    }
    if (t.screen.on_alt) return;
    const history = t.screen.scrollback.items.len;
    switch (mouse.button) {
        .wheel_up => t.scroll = @min(t.scroll + 3, history),
        .wheel_down => t.scroll -|= 3,
        else => {},
    }
}

/// The screen's rows, or the lines scrolled back to, each as wide as the screen and
/// marked in `zone`; the cursor in reverse video while focused.
pub fn view(t: *const Terminal, w: *Writer) Writer.Error!void {
    const s = &t.screen;
    const width = s.size.width;
    const history = s.scrollback.items;
    const first = history.len - @min(t.scroll, history.len);
    for (0..s.size.height) |r| {
        if (r > 0) try w.writeByte('\n');
        try tui.zone.begin(w, t.zone, 0);
        const index = first + r;
        const screen_row = index -| history.len;
        const cells: []const vt.Cell = if (index < history.len)
            history[index].cells
        else
            @constCast(s).rowCells(screen_row);
        const cursor_at: ?usize = if (t.focused and s.cursor_visible and t.scroll == 0 and
            index >= history.len and screen_row == s.row) s.column else null;
        var pen: Pen = .{};
        for (0..width) |c| {
            const cell: vt.Cell = if (c < cells.len) cells[c] else .{};
            if (cell.tail) continue;
            var look = cell.pen;
            if (cursor_at == c) look.reverse = !look.reverse;
            try look.writeFrom(pen, w, .truecolor);
            pen = look;
            if (cell.len == 0) try w.writeByte(' ') else try w.writeAll(cell.bytes());
        }
        try (Pen{}).writeFrom(pen, w, .truecolor);
        try tui.zone.end(w);
    }
}

const testing = std.testing;

/// A terminal whose stream starts on `x` rather than at start, as the driver runs a
/// stream to its end before going on.
const Harness = struct {
    terminal: Terminal,

    pub const Message = Terminal.Message;

    pub fn update(h: *Harness, msg: tui.Message(Terminal.Message)) tui.Cmd {
        if (msg == .key and msg.key.matches("f12")) return h.terminal.start();
        return h.terminal.update(msg);
    }

    pub fn stream(
        io: std.Io,
        gpa: Allocator,
        id: u32,
        arg: u64,
        sink: tui.Sink(Terminal.Message),
    ) void {
        Terminal.stream(io, gpa, id, arg, sink);
    }

    pub fn dropped(gpa: Allocator, msg: Terminal.Message) void {
        Terminal.dropped(gpa, msg);
    }

    pub fn view(h: *const Harness, w: *Writer) Writer.Error!void {
        try h.terminal.view(w);
    }

    pub fn deinit(h: *Harness) void {
        h.terminal.deinit();
    }
};

fn spawnHarness(script: []const u8, size: tui.Size) !tui.testing.Driver(Harness) {
    if (!Pty.supported) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("TERM", "xterm-256color");
    const terminal = Terminal.init(testing.allocator, testing.io, .{
        .argv = &.{ "sh", "-c", script },
        .environ = &environ,
        .size = size,
    }) catch |err| switch (err) {
        // No `sh` (Windows) or no pseudo-terminals.
        error.PtyUnavailable, error.SpawnFailed => return error.SkipZigTest,
        else => return err,
    };
    return .init(testing.allocator, .{ .terminal = terminal }, .{
        .program = .{ .size = .{ .width = 40, .height = 10 } },
    });
}

test "the program's output in colors, then how it ended" {
    var driver = try spawnHarness("printf '\\033[31mred\\033[0m 中文\\n'; exit 3", .{
        .width = 30,
        .height = 4,
    });
    defer driver.deinit();
    try driver.press("f12");
    const t = &driver.model().terminal;
    try testing.expectEqual(3, t.exit.?.status());
    const text = try driver.frameText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "red 中文"));
    try testing.expect(std.mem.indexOf(u8, text, "[exited with status 3]") != null);
    // Red, as the program asked.
    try testing.expectEqual(tui.Color.red, t.screen.cell(0, 0).pen.fg);
    try testing.expect(std.mem.indexOf(u8, driver.frameBytes(), "\x1b[31m") != null);
}

test "a resize reaches the program" {
    var driver = try spawnHarness("read _; stty size", .{ .width = 20, .height = 4 });
    defer driver.deinit();
    const t = &driver.model().terminal;
    t.resize(.{ .width = 30, .height = 5 });
    try testing.expectEqual(30, t.screen.size.width);
    try driver.press("enter");
    try driver.press("f12");
    try testing.expectEqual(0, t.exit.?.status());
    try testing.expect(t.screen.contains("5 30"));
}

test "keys go to the program while focused; ctrl+] releases it and a click focuses it" {
    var driver = try spawnHarness("read line; echo got $line", .{ .width = 20, .height = 4 });
    defer driver.deinit();
    const t = &driver.model().terminal;
    try driver.typeText("hi");
    try driver.press("ctrl+]");
    try testing.expect(!t.focused);
    try driver.typeText("XX"); // not sent
    try driver.click(t.zone, 0);
    try testing.expect(t.focused);
    try driver.press("enter");
    try driver.press("f12");
    try testing.expect(t.screen.contains("got hi"));
    try testing.expect(!t.screen.contains("XX"));
}

test "a program that closed its terminal and runs on does not hold the stream" {
    if (!Pty.supported) return error.SkipZigTest;
    const io = testing.io;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    const script = "trap '' HUP; exec </dev/null >/dev/null 2>&1; exec sleep 1000";
    var t = Terminal.init(testing.allocator, io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .environ = &environ,
    }) catch return error.SkipZigTest;
    defer t.deinit();
    const nowhere: tui.Sink(Message) = .{ .context = undefined, .sendFn = struct {
        fn send(_: *anyopaque, msg: Message) Allocator.Error!void {
            dropped(testing.allocator, msg);
        }
    }.send };
    const id = @intFromPtr(t.pty);
    var pumping = try io.concurrent(stream, .{ io, testing.allocator, 0, id, nowhere });
    try io.sleep(.fromMilliseconds(200), .awake);
    const before: std.Io.Timestamp = .now(io, .awake);
    pumping.cancel(io);
    const took = before.durationTo(.now(io, .awake));
    try testing.expect(took.toMilliseconds() < 5000);
}

test "the wheel scrolls back through lines that left the top" {
    var driver = try spawnHarness("for i in 1 2 3 4 5 6; do echo line$i; done", .{
        .width = 20,
        .height = 3,
    });
    defer driver.deinit();
    try driver.press("f12");
    const t = &driver.model().terminal;
    try testing.expect(!t.screen.contains("line1"));
    const at = try driver.zoneAt(t.zone, 0);
    try driver.mouse(at.x, at.y, .wheel_up, .press);
    try testing.expectEqual(3, t.scroll);
    try driver.mouse(at.x, at.y, .wheel_up, .press);
    try testing.expectEqual(t.screen.scrollback.items.len, t.scroll);
    try driver.expectFrameContains("line1");
}

test encodeKey {
    var buffer: [16]u8 = undefined;
    const cases = [_]struct { []const u8, bool, []const u8 }{
        .{ "ctrl+c", false, "\x03" },
        .{ "alt+x", false, "\x1bx" },
        .{ "up", false, "\x1b[A" },
        .{ "up", true, "\x1bOA" },
        .{ "enter", false, "\r" },
        .{ "shift+tab", false, "\x1b[Z" },
        .{ "é", false, "é" },
    };
    for (cases) |case| {
        var w: Writer = .fixed(&buffer);
        try encodeKey(&w, try .parse(case[0]), case[1]);
        try testing.expectEqualStrings(case[2], w.buffered());
    }
}
