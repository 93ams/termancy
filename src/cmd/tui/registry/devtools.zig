//! Devtools over a running program: a key (f12) shows a panel with what the last frame
//! cost (bytes written, time taken), the terminal's size and what it can show, the last
//! messages the model received, and the focused part, and underlines every clickable part
//! of the screen (each zone's part, `tui.zone`), which still takes clicks.
//!
//! ```zig
//! // the whole program, wrapped: f12 shows the panel
//! var app: DevTools.Wrap(App) = .{ .model = .{}, .tools = .{ .gpa = gpa } };
//! defer app.deinit();
//! _ = try tui.run(gpa, io, &app, .{ .environ = environ });
//! ```
//!
//! The frame's cost comes from `Model.frameDrawn` (`tui.FrameStats`), which `tui.Program`
//! measures only for a model that declares it, so a program without devtools pays
//! nothing. A message is kept as its kind and a short description, cut to fit; a paste
//! by its length alone, since the clipboard may hold a password. The focused part shows
//! for a model with a `focus` field that is a `tui.focus.Ring`. The panel is for the
//! program's developer, so its words are English, not `tui.Messages`.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const DevTools = @This();

gpa: Allocator,
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},
/// The panel shows.
open: bool = false,
/// The terminal's size, from `.resize`.
size: tui.Size = .{ .width = 80, .height = 24 },
/// The last frame's cost, from `frameDrawn`.
stats: ?tui.FrameStats = null,
/// The last messages, oldest at `log_next` once the ring is full.
log: [log_len]Entry = undefined,
log_count: usize = 0,
log_next: usize = 0,

/// How many messages are kept.
const log_len = 8;
/// The panel's width, at most.
const panel_width = 46;

/// A message, described.
const Entry = struct {
    text: [panel_width]u8 = undefined,
    len: usize = 0,
};

pub const Action = enum { toggle };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"f12"}, .action = .toggle, .help = "devtools" },
} };

pub const Styles = struct {
    panel: tui.Style = panelOf(tui.Theme.default),
    title: tui.Style = tui.Theme.default.title,
    label: tui.Style = tui.Theme.default.muted,
    /// How clickable parts are marked: their underline.
    zone: tui.Style = zoneOf(tui.Theme.default),

    /// The panel boxed in `border`, its title `title`, its labels `muted`; parts
    /// underlined, dashed, in `accent`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .panel = panelOf(theme),
            .title = theme.title,
            .label = theme.muted,
            .zone = zoneOf(theme),
        };
    }

    fn panelOf(theme: tui.Theme) tui.Style {
        return .{ .border = .rounded, .border_fg = theme.border.fg, .padding = .symmetric(0, 1) };
    }

    fn zoneOf(theme: tui.Theme) tui.Style {
        const color = theme.accent.fg;
        return .{ .underline = true, .underline_style = .dashed, .underline_color = color };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(d: *DevTools, theme: tui.Theme) void {
    d.styles = .fromTheme(theme);
}

/// Follows the size, and toggles the panel on its key, which it takes.
pub fn handle(d: *DevTools, msg: tui.Msg) enum { ignored, consumed } {
    switch (msg) {
        .resize => |size| d.size = size,
        .key => |key| if (d.keys.match(key) == .toggle) {
            d.open = !d.open;
            return .consumed;
        },
        else => {},
    }
    return .ignored;
}

/// Keeps the last frame's cost (`Model.frameDrawn`).
pub fn frameDrawn(d: *DevTools, stats: tui.FrameStats) void {
    d.stats = stats;
}

/// Keeps `msg`, a `tui.Message` of any application type, described.
pub fn record(d: *DevTools, msg: anytype) void {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    describe(&w, msg) catch {}; // what fits
    const entry = &d.log[d.log_next];
    var out: Writer = .fixed(&entry.text);
    // Cut by columns, never inside a character; control bytes would move the cursor.
    for (w.buffered()) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = '?';
    };
    tui.width.cut(&out, w.buffered(), 0, panel_width - 4) catch {};
    entry.len = out.buffered().len;
    d.log_next = (d.log_next + 1) % log_len;
    d.log_count = @min(d.log_count + 1, log_len);
}

fn describe(w: *Writer, msg: anytype) Writer.Error!void {
    switch (msg) {
        .key => |key| {
            try w.writeAll("key ");
            try key.format(w);
        },
        .mouse => |m| try w.print("mouse {t} {t} {d},{d}", .{ m.button, m.action, m.x, m.y }),
        .paste => |text| try w.print("paste of {d} bytes", .{text.len}),
        .app => |app| try w.print("{s} {any}", .{ comptime shortName(@TypeOf(app)), app }),
        inline else => |payload, tag| if (@TypeOf(payload) == void)
            try w.print("{t}", .{tag})
        else
            try w.print("{t} {any}", .{ tag, payload }),
    }
}

fn shortName(comptime T: type) []const u8 {
    const name = @typeName(T);
    return name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| dot + 1 else 0..];
}

/// Writes `screen` with, while the panel shows, its parts underlined and the panel over
/// its top right; `focus` is the model's focus, when it has one.
pub fn over(
    d: *const DevTools,
    w: *Writer,
    screen: []const u8,
    focus: ?tui.focus.Ring,
) Writer.Error!void {
    if (!d.open) return w.writeAll(screen);
    var frame: tui.term.Buffer = .init(d.gpa);
    defer frame.deinit();
    frame.layout(screen, .{ .width = d.size.width }) catch return error.WriteFailed;
    const mark = tui.term.Pen.fromStyle(d.styles.zone);
    for (frame.zones.spans.items) |span| {
        if (span.row >= frame.rows) continue;
        for (frame.row(span.row)[span.start..@min(span.end, frame.width)]) |*cell| {
            cell.pen.underline = mark.underline;
            cell.pen.underline_color = mark.underline_color;
        }
    }
    var marked: Writer.Allocating = .init(d.gpa);
    defer marked.deinit();
    try writeMarked(&frame, &marked.writer);

    var lines: Writer.Allocating = .init(d.gpa);
    defer lines.deinit();
    var panel: Writer.Allocating = .init(d.gpa);
    defer panel.deinit();
    var style = d.styles.panel;
    // `width` leaves out the border, `max_width` does not.
    style.width = @min(panel_width, d.size.width) -| 2;
    style.max_width = d.size.width;
    style.max_height = d.size.height;
    // The oldest messages go first where the panel is taller than the screen.
    for (0..d.log_count + 1) |skipped| {
        lines.clearRetainingCapacity();
        try d.writePanel(&lines.writer, frame.zones.spans.items.len, focus, skipped);
        var whole = style;
        whole.max_height = null;
        if (whole.size(lines.written()).height <= d.size.height) break;
    }
    try style.render(&panel.writer, lines.written());
    const x = d.size.width -| tui.layout.size(panel.written()).width;
    try tui.layout.overlay(w, marked.written(), panel.written(), x, 0);
}

/// The panel's text, without the `skipped` oldest messages.
fn writePanel(
    d: *const DevTools,
    w: *Writer,
    spans: usize,
    focus: ?tui.focus.Ring,
    skipped: usize,
) !void {
    try d.styles.title.paint(w, "devtools");
    if (d.stats) |stats| {
        const us: u64 = @intCast(@max(@divTrunc(stats.duration.nanoseconds, 1000), 0));
        try d.styles.label.paint(w, "\nframe   ");
        try w.print("{d} bytes, {d}.{d:0>3} ms", .{ stats.bytes, us / 1000, us % 1000 });
        try d.styles.label.paint(w, "\nscreen  ");
        try w.print("{d}x{d} {s}", .{
            stats.size.width,
            stats.size.height,
            if (stats.alt_screen) "full screen" else "inline",
        });
        try d.styles.label.paint(w, "\nshows   ");
        try w.print("{t} colors{s}{s}{s}", .{
            stats.capability.color,
            if (stats.capability.escapes) ", escapes" else "",
            if (stats.capability.progress) ", progress" else "",
            if (stats.capability.notifications) ", notifications" else "",
        });
    }
    try d.styles.label.paint(w, "\nzones   ");
    try w.print("{d} spans", .{spans});
    if (focus) |ring| {
        try d.styles.label.paint(w, "\nfocus   ");
        try w.print("part {d} of {d}", .{ ring.index + 1, ring.count });
    }
    try d.styles.label.paint(w, "\nmessages");
    for (skipped..d.log_count) |i| {
        const at = (d.log_next + log_len - d.log_count + i) % log_len;
        try w.print("\n{s}", .{d.log[at].text[0..d.log[at].len]});
    }
}

/// Writes `frame`'s rows as styled text with their zone marks again, so the parts still
/// take clicks.
fn writeMarked(frame: *const tui.term.Buffer, w: *Writer) Writer.Error!void {
    const spans = frame.zones.spans.items;
    for (0..frame.rows) |r| {
        if (r > 0) try w.writeByte('\n');
        var end = frame.rowEnd(r);
        for (spans) |span| if (span.row == r) {
            end = @max(end, @min(span.end, frame.width));
        };
        var out: tui.term.Buffer.Output = .{ .w = w, .level = .truecolor };
        for (frame.row(r)[0..end], 0..) |*cell, column| {
            // Parts end before others begin, the innermost first.
            for (spans) |span| if (span.row == r and span.end == column) try tui.zone.end(w);
            for (spans) |span| if (span.row == r and span.start == column) {
                try tui.zone.begin(w, span.id, span.index);
            };
            try out.cell(frame, cell);
        }
        for (spans) |span| if (span.row == r and span.end >= end) try tui.zone.end(w);
        try out.finish();
    }
}

/// `Model` with devtools: its messages are recorded and pass through `DevTools.handle`
/// first, and its view gets the panel. The rest of the model's declarations pass on to it
/// (`tui.Forward`), but `askPlainly`: a wrapped program is always drawn.
pub fn Wrap(comptime Model: type) type {
    return struct {
        model: Model,
        tools: DevTools,

        const Self = @This();
        const F = tui.Forward(Self, Model, "model");
        pub const Message = F.Message;
        pub const start = F.start;
        pub const cursor = F.cursor;
        pub const title = F.title;
        pub const progress = F.progress;
        pub const notification = F.notification;
        pub const filter = F.filter;
        pub const above = F.above;
        pub const clipboard = F.clipboard;
        pub const useMessages = F.useMessages;
        pub const handoff = F.handoff;
        pub const work = F.work;
        pub const stream = F.stream;
        pub const dropped = F.dropped;
        pub const unstarted = F.unstarted;
        const Msg = tui.Message(Message);

        pub fn deinit(s: *Self) void {
            if (@hasDecl(Model, "deinit")) switch (@TypeOf(Model.deinit)) {
                fn (*Model) void => s.model.deinit(),
                else => s.model.deinit(s.tools.gpa),
            };
        }

        pub fn update(s: *Self, msg: Msg) tui.Cmd {
            s.tools.record(msg);
            if (msg.base()) |base| if (s.tools.handle(base) == .consumed) return .none;
            return s.model.update(msg);
        }

        pub fn view(s: *const Self, w: *Writer) !void {
            if (!s.tools.open) return s.model.view(w);
            var screen: Writer.Allocating = .init(s.tools.gpa);
            defer screen.deinit();
            try s.model.view(&screen.writer);
            const focus: ?tui.focus.Ring = if (@hasField(Model, "focus") and
                @TypeOf(s.model.focus) == tui.focus.Ring) s.model.focus else null;
            try s.tools.over(w, screen.written(), focus);
        }

        pub fn frameDrawn(s: *Self, stats: tui.FrameStats) void {
            if (@hasDecl(Model, "frameDrawn")) s.model.frameDrawn(stats);
            s.tools.frameDrawn(stats);
        }

        pub fn useTheme(s: *Self, theme: tui.Theme) void {
            if (@hasDecl(Model, "useTheme")) s.model.useTheme(theme);
            s.tools.useTheme(theme);
        }
    };
}

const testing = std.testing;

/// Two buttons, a focus ring, and its own messages; a click counts.
const Demo = struct {
    clicks: u32 = 0,
    focus: tui.focus.Ring = .{ .count = 2 },
    last: u8 = 0,

    pub const Message = u8;
    const buttons = tui.zone.id("buttons");

    pub fn update(d: *Demo, msg: tui.Message(u8)) tui.Cmd {
        switch (msg) {
            .mouse => |mouse| if (mouse.action == .press and mouse.inZone(buttons) != null) {
                d.clicks += 1;
            },
            .app => |n| d.last = n,
            else => {},
        }
        return .none;
    }

    pub fn view(_: *const Demo, w: *Writer) Writer.Error!void {
        try tui.zone.begin(w, buttons, 0);
        try w.writeAll("[ok]");
        try tui.zone.end(w);
        try w.writeByte(' ');
        try tui.zone.begin(w, buttons, 1);
        try w.writeAll("[cancel]");
        try tui.zone.end(w);
    }
};

fn plainTools() DevTools {
    return .{ .gpa = testing.allocator, .styles = .{
        .panel = .{ .border = .normal, .padding = .symmetric(0, 1) },
        .title = .{},
        .label = .{},
        .zone = .{},
    } };
}

test "f12 shows the frame's cost, the screen, the focus, and the last messages" {
    var d: tui.testing.Driver(Wrap(Demo)) = try .init(testing.allocator, .{
        .model = .{},
        .tools = plainTools(),
    }, .{ .program = .{ .size = .{ .width = 60, .height = 14 } } });
    defer d.deinit();
    try d.send(.{ .app = 7 });
    try d.press("f12");
    try d.typeText("x");
    try d.expectFrameContains("devtools");
    try d.expectFrameContains("screen  60x14 inline");
    try d.expectFrameContains("shows   truecolor colors, escapes");
    try d.expectFrameContains("zones   2 spans");
    try d.expectFrameContains("focus   part 1 of 2");
    try d.expectFrameContains("u8 7");
    try d.expectFrameContains("key f12");
    try d.expectFrameContains("key x");
    try d.paste("hunter2");
    try d.expectFrameContains("paste of 7 bytes");
    const text = try d.frameText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "hunter2") == null);
    try testing.expect(d.model().tools.stats.?.bytes > 0);
    try testing.expectEqual(7, d.model().model.last);
    // Parts still take clicks under the panel's marks.
    try d.click(Demo.buttons, 1);
    try testing.expectEqual(1, d.model().model.clicks);
    try d.press("f12");
    try d.expectFrame("[ok] [cancel]");
}

test "clickable parts are underlined while the panel shows" {
    var tools = plainTools();
    tools.open = true;
    tools.styles.zone = .{ .underline = true };
    tools.size = .{ .width = 70, .height = 12 };
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    try tui.zone.block(&screen.writer, 3, 0, "ok");
    try screen.writer.writeAll(" plain");
    try tools.over(&out.writer, screen.written(), null);
    try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b]7700;3;0\x1b\\\x1b[4mok"));
}

test "the log keeps the last messages, each cut to the panel" {
    var tools = plainTools();
    for (0..10) |i| tools.record(tui.Msg{ .tick = @intCast(i) });
    tools.record(tui.Msg{ .paste = "x" });
    try testing.expectEqual(log_len, tools.log_count);
    const newest = tools.log[(tools.log_next + log_len - 1) % log_len];
    try testing.expectEqualStrings("paste of 1 bytes", newest.text[0..newest.len]);
    const oldest = tools.log[tools.log_next];
    try testing.expectEqualStrings("tick 3", oldest.text[0..oldest.len]);
}

test "the panel fits a narrow terminal" {
    var tools = plainTools();
    tools.open = true;
    tools.size = .{ .width = 30, .height = 12 };
    tools.record(tui.Msg{ .resize = tools.size });
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tools.over(&out.writer, "screen", null);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    while (lines.next()) |line| try testing.expect(tui.width.of(line) <= 30);
}

test "a wrapped model keeps its background work and its filter" {
    const Busy = struct {
        sum: u64 = 0,
        pub const Message = u64;
        pub fn update(b: *@This(), msg: tui.Message(u64)) tui.Cmd {
            switch (msg) {
                .key => |key| if (key.printable()) |c| return .work(0, c - '0'),
                .app => |n| b.sum += n,
                else => {},
            }
            return .none;
        }
        pub fn work(_: std.Io, _: Allocator, _: u32, arg: u64) u64 {
            return arg * 10;
        }
        pub fn filter(_: *@This(), msg: tui.Message(u64)) ?tui.Message(u64) {
            return if (msg == .key and msg.key.matches("9")) null else msg;
        }
        pub fn view(b: *const @This(), w: *Writer) Writer.Error!void {
            try w.print("{d}", .{b.sum});
        }
    };
    var d: tui.testing.Driver(Wrap(Busy)) = try .init(testing.allocator, .{
        .model = .{},
        .tools = plainTools(),
    }, .{});
    defer d.deinit();
    try d.typeText("129");
    try d.expectFrame("30");
}

test "messages that wrap on a narrow terminal leave room by dropping the oldest" {
    var d: tui.testing.Driver(Wrap(Demo)) = try .init(testing.allocator, .{
        .model = .{},
        .tools = plainTools(),
    }, .{ .program = .{ .size = .{ .width = 24, .height = 12 } } });
    defer d.deinit();
    try d.press("f12");
    for (0..8) |_| try d.press("ctrl+shift+alt+f11");
    try d.press("f10");
    const text = try d.frameText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(tui.layout.size(text).height <= 12);
    try testing.expect(tui.layout.size(text).width <= 24);
    try d.expectFrameContains("key f10");
}
