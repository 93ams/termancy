//! What `termancy tui dev` shows on the terminal: the program's own output, byte for byte,
//! and, when there is something to say, a pane on the bottom rows. The program then runs on
//! a terminal that many rows shorter, as in a smaller window.
//!
//! A copy of the program's screen (`term.vt`) is kept to know the modes it turned on, for
//! turning them off when it is replaced, and to draw its rows again when the pane goes and
//! after each output while it is there. It is never what the terminal shows otherwise: keys, mouse, colors,
//! and pictures work as they do without a relay between.

const std = @import("std");
const term = @import("term");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const Pen = term.Pen;
const Size = term.Size;

const Relay = @This();

gpa: Allocator,
/// The terminal. The caller flushes it.
w: *Writer,
/// The terminal's size.
size: Size,
/// The program's terminal: the rows above the pane.
screen: term.vt.Screen,
/// What the pane says, as given to `say`; empty for no pane.
text: std.ArrayList(u8) = .empty,
/// Whether a program is running, which then keeps at least half the rows.
running: bool = false,
/// The pane's rows as they are drawn, each ending with a newline.
pane: std.ArrayList(u8) = .empty,
/// What to write before a new program's first output. Until then the last one's stays.
pending: std.ArrayList(u8) = .empty,
/// The size changed while the alternate screen showed: the main one is to be drawn again.
main_stale: bool = false,

/// Takes the terminal over: what is on it scrolls away, into its scrollback.
pub fn init(gpa: Allocator, w: *Writer, size: Size) !Relay {
    const fit = usable(size);
    for (0..fit.height) |_| try w.writeAll("\r\n");
    try w.writeAll("\x1b[H\x1b[2J");
    return .{ .gpa = gpa, .w = w, .size = fit, .screen = try .init(gpa, fit) };
}

pub fn deinit(r: *Relay) void {
    r.screen.deinit();
    r.text.deinit(r.gpa);
    r.pane.deinit(r.gpa);
    r.pending.deinit(r.gpa);
}

fn usable(size: Size) Size {
    return .{ .width = @max(size.width, 1), .height = @max(size.height, 1) };
}

/// Shows what the program wrote.
pub fn output(r: *Relay, bytes: []const u8) !void {
    try r.begin();
    r.screen.write(bytes);
    // The terminal itself answers the program's queries.
    r.screen.responses.clearRetainingCapacity();
    try r.w.writeAll(bytes);
    // Not into the middle of a sequence. The rest of it comes with the next bytes.
    if (!r.settled()) return;
    // Above a pane, the terminal has more rows than the program knows of: one that goes to the
    // last row by a high number, or writes on below its scroll region, wrote in the pane.
    // shortcut: a cursor the program had the terminal save there comes back in the pane when
    // the pane is gone, until the program moves it; saving it anew when that is met.
    if (r.pane.items.len > 0 or (r.main_stale and !r.screen.on_alt)) try r.draw();
}

/// Whether the program's output so far ends between sequences and characters.
fn settled(r: *const Relay) bool {
    return r.screen.parser.state == .ground and r.screen.parser.utf8_need == 0;
}

/// Says `text` on the pane, or nothing when it is empty. `Relay.screen.size` is then the
/// size for the program's terminal.
pub fn say(r: *Relay, text: []const u8, running: bool) !void {
    if (running == r.running and std.mem.eql(u8, text, r.text.items)) return;
    r.text.clearRetainingCapacity();
    try r.text.appendSlice(r.gpa, text);
    r.running = running;
    try r.layout();
}

/// The terminal's size changed.
pub fn resize(r: *Relay, size: Size) !void {
    r.size = usable(size);
    try r.layout();
}

/// A program takes the place of the last one, on the whole terminal. What the last one drew
/// stays until the new one's first output, so that a restart does not flicker.
pub fn replace(r: *Relay) !void {
    var modes: Writer.Allocating = .fromArrayList(r.gpa, &r.pending);
    defer r.pending = modes.toArrayList();
    try r.writeModesOff(&modes.writer, true);
    try modes.writer.writeAll("\x1b[H\x1b[2J");
    const fresh: term.vt.Screen = try .init(r.gpa, r.size);
    r.screen.deinit();
    r.screen = fresh;
    r.text.clearRetainingCapacity();
    r.pane.clearRetainingCapacity();
    r.running = true;
    r.main_stale = false;
}

/// The program ended by itself: keys come as plain ones again, and what it showed stays.
pub fn ended(r: *Relay) !void {
    try r.begin();
    var modes: Writer.Allocating = .init(r.gpa);
    defer modes.deinit();
    try r.writeModesOff(&modes.writer, false);
    r.screen.write(modes.written());
    try r.w.writeAll(modes.written());
}

/// Gives the terminal back: every mode off, the pane gone, and the cursor below what the
/// program left on the main screen.
pub fn finish(r: *Relay) !void {
    try r.begin();
    var modes: Writer.Allocating = .init(r.gpa);
    defer modes.deinit();
    try r.writeModesOff(&modes.writer, true);
    r.screen.write(modes.written());
    try r.w.writeAll(modes.written());
    if (r.text.items.len > 0) try r.say("", false);
    var last = r.screen.size.height;
    while (last > 0 and r.screen.rowIsBlank(last - 1)) last -= 1;
    if (last > 0) try r.w.print("\x1b[{d};1H\r\n", .{last}) else try r.w.writeAll("\x1b[H");
}

/// Writes what `replace` left for the new program's first output.
fn begin(r: *Relay) !void {
    try r.w.writeAll(r.pending.items);
    r.pending.clearRetainingCapacity();
}

fn writeModesOff(r: *const Relay, w: *Writer, leave_alt: bool) Writer.Error!void {
    const s = &r.screen;
    // CAN ends a sequence the program was stopped in.
    if (!r.settled()) try w.writeByte(0x18);
    if (s.synchronized) try w.writeAll("\x1b[?2026l");
    if (s.keyboard_depth > 0) try w.print("\x1b[<{d}u", .{s.keyboard_depth});
    try (term.Terminal.Modes{
        .alt_screen = leave_alt and s.on_alt,
        .hidden_cursor = true,
        .bracketed_paste = s.bracketed_paste,
        .mouse = s.mouse != .off or s.mouse_sgr,
        .focus_events = s.focus_events,
    }).writeOff(w);
    if (s.application_keypad) try w.writeAll("\x1b>");
    if (s.cursor_shape != .block or !s.cursor_blink) try w.writeAll("\x1b[0 q");
    if (s.origin) try w.writeAll("\x1b[?6l"); // which moves the cursor, too
    // Insert, newline, application cursor, reversed, and wrapping modes; the scroll region,
    // colors, and character set.
    try w.writeAll("\x1b[4l\x1b[20l\x1b[?1l\x1b[?5l\x1b[?7h");
    if (leave_alt) try w.writeAll("\x1b[r");
    try w.writeAll("\x1b[0m\x1b(B\x0f");
}

/// Fits the pane to its text and the program's screen to the rest, and draws both.
fn layout(r: *Relay) !void {
    try r.begin();
    const rows = try r.renderPane();
    const height = r.size.height - rows;
    const s = &r.screen;
    // A terminal that gets shorter keeps the rows at the cursor, not the first ones.
    if (!s.on_alt and s.row >= height and r.settled()) {
        var buffer: [32]u8 = undefined;
        const up = s.row - (height - 1);
        s.write(std.fmt.bufPrint(&buffer, "\x1b[{d}S\x1b[{d}A", .{ up, up }) catch unreachable);
    }
    try s.resize(.{ .width = r.size.width, .height = height });
    r.main_stale = s.on_alt;
    try r.draw();
}

/// Draws the program's rows from the copy, and the pane.
fn draw(r: *Relay) !void {
    const s = &r.screen;
    if (!s.on_alt) r.main_stale = false;
    if (!r.settled()) {
        // The terminal gives up a sequence cut by the drawing below, and so does the copy.
        s.write("\x18");
        try r.w.writeByte(0x18);
    }
    // At once, where the terminal can; and a row at a time, as clearing it all flickers.
    if (!s.synchronized) try r.w.writeAll("\x1b[?2026h");
    try r.w.writeAll("\x1b[?6l\x1b[r\x1b(B\x0f");
    var rendered: Writer.Allocating = .init(r.gpa);
    defer rendered.deinit();
    try s.writeAnsi(&rendered.writer, .truecolor);
    var lines = std.mem.splitScalar(u8, rendered.written(), '\n');
    for (1..s.size.height + 1) |row| {
        try r.w.print("\x1b[{d};1H\x1b[0m\x1b[2K{s}", .{ row, lines.next() orelse "" });
    }
    try r.drawPane();
    if (!s.synchronized) try r.w.writeAll("\x1b[?2026l");
}

/// Lays `text` out as the pane's rows; returns how many.
fn renderPane(r: *Relay) !u16 {
    r.pane.clearRetainingCapacity();
    const text = std.mem.trimEnd(u8, r.text.items, "\r\n");
    const most = if (r.running) r.size.height / 2 else r.size.height - 1;
    if (text.len == 0 or most == 0) return 0;
    // Through a screen of its own: it wraps, and nothing in the text acts on the terminal.
    var screen: term.vt.Screen = try .init(r.gpa, .{
        .width = r.size.width,
        // Room for the last line that fits to wrap.
        .height = most +| 100,
    });
    defer screen.deinit();
    var lines = std.mem.splitScalar(u8, text, '\n');
    var left = std.mem.countScalar(u8, text, '\n') + 1;
    var rows: u16 = 0;
    while (lines.next()) |line| {
        const start = screen.row;
        screen.write(line);
        const end: u16 = @intCast(screen.row + 1);
        // The last row is for how much is left, unless this is all.
        if (end > most or (end == most and left > 1)) {
            screen.write("\x1b[0m");
            var buffer: [64]u8 = undefined;
            const at = @min(start, most - 1);
            screen.write(std.fmt.bufPrint(
                &buffer,
                "\x1b[{d};1H\x1b[J\x1b[2m... {d} more line{s}\x1b[0m",
                .{ at + 1, left, if (left == 1) "" else "s" },
            ) catch unreachable);
            rows = @intCast(at + 1);
            break;
        }
        rows = end;
        left -= 1;
        screen.write("\r\n");
    }
    var rendered: Writer.Allocating = .fromArrayList(r.gpa, &r.pane);
    defer r.pane = rendered.toArrayList();
    try screen.resize(.{ .width = r.size.width, .height = rows });
    try screen.writeAnsi(&rendered.writer, .truecolor);
    return rows;
}

/// Draws the pane, keeps the program's scrolling above it, and puts the cursor back.
fn drawPane(r: *Relay) !void {
    const s = &r.screen;
    const w = r.w;
    try w.writeAll("\x1b[?6l\x1b(B\x0f");
    if (r.pane.items.len > 0 or s.top > 0 or s.bottom + 1 < s.size.height) {
        try w.print("\x1b[{d};{d}r", .{ s.top + 1, s.bottom + 1 });
    }
    if (r.pane.items.len > 0) {
        var lines = std.mem.splitScalar(u8, r.pane.items, '\n');
        for (s.size.height..r.size.height) |row| {
            try w.print("\x1b[{d};1H\x1b[0m\x1b[2K{s}", .{ row + 1, lines.next() orelse "" });
        }
    }
    // The cursor, as the program left it. Not with DECSC, whose one slot is the program's.
    if (s.origin) try w.writeAll("\x1b[?6h");
    const first = if (s.origin) s.top else 0;
    var pen: Pen = .{};
    try w.writeAll("\x1b[0m");
    if (s.pending_wrap) {
        // Past the last column, which only printing in it gets to.
        const last = s.size.width - 1;
        const column = if (s.cell(s.row, last).tail) last - 1 else last;
        const cell = s.cell(s.row, column);
        pen = cell.pen;
        try w.print("\x1b[{d};{d}H", .{ s.row + 1 - first, column + 1 });
        try pen.writeFrom(.{}, w, .truecolor);
        try w.writeAll(if (cell.len == 0) " " else cell.bytes());
    } else try w.print("\x1b[{d};{d}H", .{ s.row + 1 - first, s.column + 1 });
    try s.pen.writeFrom(pen, w, .truecolor);
    if (s.charsets[0] == .dec_special) try w.writeAll("\x1b(0");
    if (s.shift == 1) try w.writeByte(0x0e);
}

const testing = std.testing;

/// A relay on a terminal that is a `vt.Screen` too.
const Harness = struct {
    out: Writer.Allocating,
    relay: Relay,
    real: term.vt.Screen,

    fn init(h: *Harness, size: Size) !void {
        h.out = .init(testing.allocator);
        h.real = try .init(testing.allocator, size);
        h.relay = try .init(testing.allocator, &h.out.writer, size);
        h.show();
    }

    fn deinit(h: *Harness) void {
        h.relay.deinit();
        h.real.deinit();
        h.out.deinit();
    }

    fn show(h: *Harness) void {
        h.real.write(h.out.written());
        h.out.clearRetainingCapacity();
    }

    fn output(h: *Harness, bytes: []const u8) !void {
        try h.relay.output(bytes);
        h.show();
    }

    fn say(h: *Harness, text: []const u8, running: bool) !void {
        try h.relay.say(text, running);
        h.show();
    }

    /// The program's rows are what its own terminal would show, cursor and pen included.
    fn expectFaithful(h: *Harness) !void {
        const s = &h.relay.screen;
        for (0..s.size.height) |row| for (s.rowCells(row), h.real.rowCells(row)) |*a, *b| {
            if (a.isBlank() and b.isBlank() and std.meta.eql(a.pen.bg, b.pen.bg)) continue;
            try testing.expectEqualStrings(a.bytes(), b.bytes());
            try testing.expectEqual(a.pen, b.pen);
        };
        try testing.expectEqual(s.row, h.real.row);
        try testing.expectEqual(s.column, h.real.column);
        try testing.expectEqual(s.pending_wrap, h.real.pending_wrap);
        try testing.expect(s.pen.eql(h.real.pen));
        try testing.expectEqual(s.on_alt, h.real.on_alt);
    }

    fn expectText(h: *Harness, expected: []const u8) !void {
        const text = try h.real.text(testing.allocator);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(expected, text);
    }
};

test "output goes through as it is, and a pane takes the bottom rows" {
    var h: Harness = undefined;
    try h.init(.{ .width = 12, .height = 6 });
    defer h.deinit();
    try h.relay.replace();
    try h.relay.output("\x1b[31mone\r\ntwo");
    // The new program's first output comes after what turns the last one's modes off.
    try testing.expect(std.mem.endsWith(u8, h.out.written(), "\x1b[2J\x1b[31mone\r\ntwo"));
    h.show();
    h.out.clearRetainingCapacity();
    try h.relay.output("\x1b_Gimage\x1b\\");
    try testing.expectEqualStrings("\x1b_Gimage\x1b\\", h.out.written());
    h.show();
    try h.say("failed: a long one\x1b]0;title\x07\nb\nc", true);
    try testing.expectEqualStrings("", h.real.title.items);
    try h.expectText("one\ntwo\n\nfailed: a lo\nng one\n... 2 more l");
    try testing.expectEqual(3, h.relay.screen.size.height);
    try h.expectFaithful();
    // Scrolling stays above it.
    try h.output("\r\nthree\r\nfour");
    try h.expectText("two\nthree\nfour\nfailed: a lo\nng one\n... 2 more l");
    try h.expectFaithful();
    try h.say("", true);
    try h.expectText("two\nthree\nfour");
    try h.expectFaithful();
    try h.output("\r\nfive\r\nsix");
    try h.expectText("two\nthree\nfour\nfive\nsix");
}

test "the rows at the cursor stay when a pane comes, and all of the text when it can" {
    var h: Harness = undefined;
    try h.init(.{ .width = 20, .height = 6 });
    defer h.deinit();
    try h.output("1\r\n2\r\n3\r\n4\r\n5\r\n6");
    try h.say("a\nb", true);
    try h.expectText("3\n4\n5\n6\na\nb");
    try h.expectFaithful();
    try h.relay.ended();
    try h.say("a\nb\nc\nd\ne", false);
    try h.expectText("6\na\nb\nc\nd\ne");
    try h.relay.resize(.{ .width = 20, .height = 1 });
    try h.real.resize(.{ .width = 20, .height = 1 });
    h.show();
    try h.expectText("6");
}

test "a program that is replaced leaves no mode behind, and its frame until the next one's" {
    var h: Harness = undefined;
    try h.init(.{ .width = 20, .height = 4 });
    defer h.deinit();
    try h.output("shell\r\n\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1003h\x1b[?1006h\x1b[?1004h" ++
        "\x1b[>1u\x1b[?1h\x1b[2;3r\x1b[?2026h\x1b[2;2Hframe\x1b[3");
    try h.relay.replace();
    h.show();
    try testing.expect(h.real.contains("frame"));
    try h.output("next");
    try h.expectText("next");
    try h.expectFaithful();
    const real = &h.real;
    try testing.expect(real.cursor_visible and !real.on_alt and !real.bracketed_paste);
    try testing.expect(!real.focus_events and !real.application_cursor and !real.synchronized);
    try testing.expectEqual(.off, real.mouse);
    try testing.expectEqual(0, real.keyboard_depth);
    try testing.expectEqual(real.size.height - 1, real.bottom);
    try h.output("\x1b[?1049h\x1b[?1000hfull");
    try h.say("note", true);
    try h.relay.finish();
    h.show();
    try h.expectText("next");
    try testing.expectEqual(1, h.real.row);
    try testing.expectEqual(.off, h.real.mouse);
}

test "whatever the program writes, wherever it is cut, its rows show as they would alone" {
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    // The other screen only from the first row: see `output` for a cursor saved in the pane.
    const pieces = [_][]const u8{
        "word ",      "\r\n",       "\n",                "\x1b[H",      "\x1b[2J",
        "\x1b[31;1m", "\x1b[0m",    "\x1b[3;2H",         "\x1b[K",
        "日本",
        "\x1b[2;4r",  "\x1b[r",     "\x1b[H\x1b[?1049h", "\x1b[?1049l", "\x1b[2S",
        "\x1b[L",     "\x1b(0qx",   "\x1b(B",            "0123456789a", "\x1b[48;5;9m",
        "\x1bM",
        "é",
        "\x1b[J",     "\x1b[99;1H", "\x1b[99;5r",
    };
    for (0..200) |_| {
        var h: Harness = undefined;
        try h.init(.{ .width = 11, .height = 8 });
        defer h.deinit();
        try h.say(if (random.boolean()) "pane\ntwo" else "", true);
        for (0..60) |_| {
            // Several at once: what goes wrong between them is not to outlast them.
            var buffer: [64]u8 = undefined;
            var joined: Writer = .fixed(&buffer);
            for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                try joined.writeAll(pieces[random.uintLessThan(usize, pieces.len)]);
            }
            const piece = joined.buffered();
            const cut = random.uintAtMost(usize, piece.len);
            try h.output(piece[0..cut]);
            try h.output(piece[cut..]);
            if (random.uintLessThan(u8, 12) == 0) {
                try h.say(if (random.boolean()) "pane\ntwo\nthree" else "", true);
            }
            h.expectFaithful() catch |err| {
                std.debug.print("after {f}\n", .{std.ascii.hexEscape(piece, .lower)});
                return err;
            };
            if (h.relay.pane.items.len > 0) {
                const row = h.relay.screen.size.height;
                try testing.expectEqualStrings("p", h.real.cell(row, 0).bytes());
            }
        }
    }
}
