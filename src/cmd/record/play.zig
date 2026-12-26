//! `termancy record play`: an asciinema recording played in this terminal. It goes through
//! the emulator, and what is drawn is the screen: no sequence of the recording reaches the
//! terminal, so none can write the clipboard or ask it questions.

const std = @import("std");
const cli = @import("cli");
const term = @import("term");
const tui = @import("tui");
const cast_zig = @import("cast.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Player = @This();

gpa: Allocator,
cast: cast_zig.Cast,
speed: f64,
screen: term.vt.Screen,
/// The first event not played yet.
next: usize = 0,
at_ns: u64 = 0,
paused: bool = false,
/// Playing ended for want of memory.
out_of_memory: bool = false,
size: tui.Size = .{ .width = 80, .height = 24 },

const frame_ns = std.time.ns_per_s / 50;
const jump_ns = 5 * std.time.ns_per_s;
const timer = 1;

/// `speed` is a finite number above 0.
pub fn init(gpa: Allocator, cast: cast_zig.Cast, speed: f64) Allocator.Error!Player {
    var player: Player = .{
        .gpa = gpa,
        .cast = cast,
        .speed = speed,
        .screen = try newScreen(gpa, cast),
    };
    errdefer player.screen.deinit();
    try player.seek(0);
    return player;
}

pub fn deinit(p: *Player) void {
    p.screen.deinit();
}

fn newScreen(gpa: Allocator, cast: cast_zig.Cast) Allocator.Error!term.vt.Screen {
    return .initOptions(gpa, .{ .width = cast.columns, .height = cast.rows }, .{});
}

pub fn start(_: *Player) tui.Cmd {
    return .every(.fromNanoseconds(frame_ns), timer);
}

pub fn update(p: *Player, msg: tui.Msg) tui.Cmd {
    return p.handle(msg) catch {
        p.out_of_memory = true;
        return .quit;
    };
}

fn handle(p: *Player, msg: tui.Msg) Allocator.Error!tui.Cmd {
    switch (msg) {
        .resize => |size| p.size = size,
        .tick => |id| if (id == timer and p.running()) {
            const step: f64 = frame_ns * p.speed;
            try p.seek(p.at_ns +| std.math.lossyCast(u64, step));
            if (p.running()) return p.start();
        },
        .key => |key| {
            const was_running = p.running();
            if (key.matches("q") or key.matches("esc")) return .quit;
            if (key.matches("space")) {
                // At the end, from the start again.
                if (p.at_ns == p.cast.end_ns) {
                    try p.seek(0);
                    p.paused = false;
                } else p.paused = !p.paused;
            } else if (key.matches("right") or key.matches("l")) {
                try p.seek(p.at_ns +| jump_ns);
            } else if (key.matches("left") or key.matches("h")) {
                try p.seek(p.at_ns -| jump_ns);
            } else if (key.matches("home") or key.matches("0")) {
                try p.seek(0);
            } else return .none;
            if (p.running() == was_running) return .none;
            return if (was_running) .cancelTimer(timer) else p.start();
        },
        else => {},
    }
    return .none;
}

fn running(p: *const Player) bool {
    return !p.paused and p.at_ns < p.cast.end_ns;
}

/// Shows the recording as it was `to` nanoseconds in.
fn seek(p: *Player, to: u64) Allocator.Error!void {
    if (to < p.at_ns) {
        const fresh = try newScreen(p.gpa, p.cast);
        p.screen.deinit();
        p.screen = fresh;
        p.next = 0;
    }
    p.at_ns = @min(to, p.cast.end_ns);
    while (p.next < p.cast.events.len and p.cast.events[p.next].at_ns <= p.at_ns) : (p.next += 1) {
        switch (p.cast.events[p.next].what) {
            .output => |bytes| p.screen.write(bytes),
            .resize => |size| try p.screen.resize(.{ .width = size[0], .height = size[1] }),
        }
        // What the terminal would have answered: nobody is there to read it.
        p.gpa.free(try p.screen.takeResponses());
    }
}

pub fn view(p: *const Player, w: *Writer) Writer.Error!void {
    const screen = @constCast(&p.screen);
    const room = @max(p.size.height, 2) - 1;
    const columns = @min(p.size.width, screen.size.width);
    // Of a screen taller than the terminal, the rows down to the cursor.
    const first = @min(screen.row + 1 -| room, screen.size.height -| room);
    for (first..first + room) |r| {
        if (r < screen.size.height) {
            var pen: term.Pen = .{};
            for (screen.rowCells(r)[0..columns], 0..) |cell, c| {
                if (cell.tail) continue;
                var look = cell.pen;
                if (screen.cursor_visible and r == screen.row and c == screen.column)
                    look.reverse = !look.reverse;
                try look.writeFrom(pen, w, .truecolor);
                pen = look;
                // The right half of a wide character may be past the edge.
                const cut = c + 1 == columns and tui.width.of(cell.bytes()) > 1;
                try w.writeAll(if (cell.len == 0 or cut) " " else cell.bytes());
            }
            try (term.Pen{}).writeFrom(pen, w, .truecolor);
        }
        try w.writeByte('\n');
    }
    var buffer: [128]u8 = undefined;
    const now = p.at_ns / std.time.ns_per_s;
    const end = p.cast.end_ns / std.time.ns_per_s;
    const status = std.fmt.bufPrint(&buffer, "{s} {d}:{d:0>2}/{d}:{d:0>2}  {s}", .{
        if (p.running()) "▶" else if (p.paused) "⏸" else "■",
        now / 60,
        now % 60,
        end / 60,
        end % 60,
        "space pause · ←/→ 5s · home restart · q quit",
    }) catch unreachable;
    try (tui.Style{ .dim = true }).paintCut(w, status, p.size.width);
}

const testing = std.testing;

const sample: cast_zig.Cast = .{
    .columns = 10,
    .rows = 3,
    .events = &.{
        .{ .at_ns = 0, .what = .{ .output = "one" } },
        // A clipboard write and a question, which must stay in the recording.
        .{ .at_ns = 1 * std.time.ns_per_s, .what = .{ .output = "\x1b]52;c;aGk=\x07\x1b[c\r\ntwo" } },
        .{ .at_ns = 8 * std.time.ns_per_s, .what = .{ .output = "\r\nlast" } },
    },
    .end_ns = 9 * std.time.ns_per_s,
};

fn driver(speed: f64, size: tui.Size) !tui.testing.Driver(Player) {
    return .init(testing.allocator, try .init(testing.allocator, sample, speed), .{
        .program = .{ .size = size },
    });
}

test "plays in time, pauses, jumps both ways, and stops at the end" {
    var d = try driver(1, .{ .width = 60, .height = 8 });
    defer d.deinit();
    try d.expectFrameContains("one");
    try testing.expectEqual(1, d.model().next);
    try d.advance(.fromMilliseconds(1100));
    try d.expectFrameContains("two");
    try testing.expect(std.mem.indexOf(u8, d.frameBytes(), "aGk=") == null);
    try testing.expect(std.mem.indexOf(u8, d.frameBytes(), "\x1b[c") == null);
    try d.press("space");
    try d.advance(.fromSeconds(60));
    try testing.expectEqual(2, d.model().next);
    try d.press("right");
    try d.press("right");
    try d.expectFrameContains("last");
    try d.expectFrameContains("0:09/0:09");
    try d.press("left");
    try testing.expectEqual(2, d.model().next);
    try d.press("space");
    try d.advance(.fromSeconds(60));
    try testing.expectEqual(sample.end_ns, d.model().at_ns);
    // At the end, space plays it again.
    try d.press("space");
    try testing.expectEqual(1, d.model().next);
    try testing.expect(d.model().running());
}

test "speed, and a terminal smaller than the recording" {
    var d = try driver(4, .{ .width = 2, .height = 3 });
    defer d.deinit();
    try d.advance(.fromMilliseconds(2300));
    try testing.expectEqual(3, d.model().next);
    const text = try d.frameText(testing.allocator);
    defer testing.allocator.free(text);
    // The rows down to the cursor.
    try testing.expect(std.mem.startsWith(u8, text, "tw\nla\n"));
}
