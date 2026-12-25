//! Keyboard hints, as vimium's: a key puts a short label on every clickable part of the
//! screen (each zone's part, `tui.zone`), and typing a label clicks that part, with the
//! same messages a mouse click sends, so the components under it need nothing of their
//! own. Esc, a key that is in no label, a click, or a resize puts the labels away.
//!
//! ```zig
//! // the whole program, wrapped: ctrl+space shows the labels
//! var app: Hints.Wrap(App) = .{ .model = .{}, .hints = .{ .gpa = gpa } };
//! defer app.deinit();
//! _ = try tui.run(gpa, io, &app, .{ .environ = environ });
//! ```
//!
//! Or by hand, as `menu` is used: `handle` each message first; on `.wanted`, `show` the
//! view's text; deliver a `.click` to the model as a press and a release; draw with
//! `over`. Labels are the letters of `alphabet` (the home row), all as long as the most
//! parts need, given by position: top to bottom, then left to right. `keys` has `show`
//! (ctrl+space), `cancel` (esc), and `back` (backspace, the last letter typed).
//!
//! The click lands in the frame's own rows, where zones are, so it reaches the part in an
//! inline program too; set `inline_frame` there, so that a frame taller than the terminal
//! labels its last rows, the ones on screen, instead of its first.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Hints = @This();

gpa: Allocator,
/// The letters labels are made of.
alphabet: []const u8 = "asdfghjkl",
keys: tui.Keymap(Action) = default_keys,
/// An inline program: the terminal shows a tall frame's last rows (see the file header).
inline_frame: bool = false,
styles: Styles = .{},
/// The labels show.
open: bool = false,
/// The terminal's size, from `.resize`.
size: tui.Size = .{ .width = 80, .height = 24 },
/// The parts labelled, in label order.
targets: std.ArrayList(Target) = .empty,
/// The letters typed so far.
typed: [max_label]u8 = undefined,
typed_len: usize = 0,
/// The frame the labels were made for; its zones go with a click.
frame: ?tui.term.Buffer = null,

/// The longest label: enough letters for any screen.
const max_label = 4;

/// A part labelled: the first cell of zone `id`'s part `index`.
pub const Target = struct { id: u32, index: u32, x: usize, y: usize };

pub const Action = enum { show, cancel, back };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"ctrl+space"}, .action = .show, .help = "hints" },
    .{ .keys = &.{"esc"}, .action = .cancel },
    .{ .keys = &.{"backspace"}, .action = .back },
} };

pub const Styles = struct {
    label: tui.Style = tui.Theme.default.button,
    typed: tui.Style = tui.Theme.default.button_blurred,

    /// Labels as `button`s, the letters typed as `button_blurred`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .label = theme.button, .typed = theme.button_blurred };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(h: *Hints, theme: tui.Theme) void {
    h.styles = .fromTheme(theme);
}

pub fn deinit(h: *Hints) void {
    h.targets.deinit(h.gpa);
    if (h.frame) |*frame| frame.deinit();
    h.* = undefined;
}

/// What a message did to the hints.
pub const Event = union(enum) {
    /// Not the hints': the model's.
    ignored,
    /// The hints took it.
    consumed,
    /// The labels went away without a choice.
    closed,
    /// The show key: `show` the view's text now.
    wanted,
    /// A label was typed: deliver a press of this, then its release, to the model.
    click: tui.input.Mouse,
};

/// Applies `msg`: the show key asks for the labels, and while they show, keys and pastes
/// are the hints'. Resizes, ticks, and the rest stay the model's.
pub fn handle(h: *Hints, msg: tui.Msg) Event {
    switch (msg) {
        .resize => |size| {
            h.size = size;
            h.open = false;
        },
        .key => |key| {
            if (!h.open) return if (h.keys.match(key) == .show) .wanted else .ignored;
            if (h.keys.match(key)) |action| switch (action) {
                .show, .cancel => return h.close(),
                .back => {
                    h.typed_len -|= 1;
                    return .consumed;
                },
            };
            const c = key.printable() orelse return h.close();
            if (c > 0x7f or std.mem.indexOfScalar(u8, h.alphabet, @intCast(c)) == null) {
                return h.close();
            }
            h.typed[h.typed_len] = @intCast(c);
            h.typed_len += 1;
            var label: [max_label]u8 = undefined;
            const length = h.labelLength();
            for (h.targets.items, 0..) |target, i| {
                const text = h.labelOf(i, &label);
                if (!std.mem.startsWith(u8, text, h.typed[0..h.typed_len])) continue;
                if (h.typed_len < length) return .consumed;
                h.open = false;
                return .{ .click = .{
                    .x = @intCast(target.x),
                    .y = @intCast(target.y),
                    .button = .left,
                    .action = .press,
                    .zones = &h.frame.?.zones,
                } };
            }
            return h.close();
        },
        .paste => if (h.open) return .consumed,
        .mouse => h.open = false,
        else => {},
    }
    return .ignored;
}

fn close(h: *Hints) Event {
    h.open = false;
    return .closed;
}

/// Labels the parts of the zones in `screen`, the view's text as drawn, and shows them;
/// nothing shows when it has none.
pub fn show(h: *Hints, screen: []const u8) Allocator.Error!void {
    if (h.frame == null) h.frame = .init(h.gpa);
    const frame = &h.frame.?;
    try frame.layout(screen, .{ .width = h.size.width });
    const first = if (h.inline_frame) frame.rows -| h.size.height else 0;
    const last = first + h.size.height;
    h.targets.clearRetainingCapacity();
    for (frame.zones.spans.items) |span| {
        if (span.end <= span.start or span.row < first or span.row >= last) continue;
        const seen = for (h.targets.items) |*target| {
            if (target.id == span.id and target.index == span.index) break target;
        } else null;
        // A part's first cell is its first span's: the topmost, then the leftmost.
        if (seen) |target| {
            if (span.row < target.y or (span.row == target.y and span.start < target.x)) {
                target.x = span.start;
                target.y = span.row;
            }
            continue;
        }
        if (h.targets.items.len == maxTargets(h.alphabet.len)) break;
        try h.targets.append(h.gpa, .{
            .id = span.id,
            .index = span.index,
            .x = span.start,
            .y = span.row,
        });
    }
    std.mem.sort(Target, h.targets.items, {}, before);
    h.typed_len = 0;
    h.open = h.targets.items.len > 0;
}

fn before(_: void, a: Target, b: Target) bool {
    return a.y < b.y or (a.y == b.y and a.x < b.x);
}

fn maxTargets(letters: usize) usize {
    return std.math.powi(usize, letters, max_label) catch std.math.maxInt(usize);
}

/// How many letters every label has: the fewest that tell the parts apart.
fn labelLength(h: *const Hints) usize {
    var length: usize = 1;
    var reach = h.alphabet.len;
    while (reach < h.targets.items.len and length < max_label) : (length += 1) {
        reach *= h.alphabet.len;
    }
    return length;
}

/// The label of target `i`, in `buffer`: its index in base `alphabet.len`.
fn labelOf(h: *const Hints, i: usize, buffer: *[max_label]u8) []const u8 {
    const length = h.labelLength();
    var rest = i;
    var at = length;
    while (at > 0) {
        at -= 1;
        buffer[at] = h.alphabet[rest % h.alphabet.len];
        rest /= h.alphabet.len;
    }
    return buffer[0..length];
}

/// Writes `screen` with the labels that still match what was typed over it, while they
/// show.
pub fn over(h: *const Hints, w: *Writer, screen: []const u8) Writer.Error!void {
    if (!h.open) return w.writeAll(screen);
    // shortcut: labels go by the view's lines, which are its rows unless a line is wider
    // than the terminal; lay the screen out in cells first if views ever wrap under zones.
    var current: Writer.Allocating = .init(h.gpa);
    defer current.deinit();
    var next: Writer.Allocating = .init(h.gpa);
    defer next.deinit();
    current.writer.writeAll(screen) catch return error.WriteFailed;
    var label: [max_label]u8 = undefined;
    for (h.targets.items, 0..) |target, i| {
        const text = h.labelOf(i, &label);
        const typed = h.typed[0..h.typed_len];
        if (!std.mem.startsWith(u8, text, typed)) continue;
        var block: [64]u8 = undefined;
        var b: Writer = .fixed(&block);
        try h.styles.typed.paint(&b, typed);
        try h.styles.label.paint(&b, text[typed.len..]);
        next.clearRetainingCapacity();
        // Moved left where the terminal ends.
        const x = @min(target.x, h.size.width -| text.len);
        try tui.layout.overlay(&next.writer, current.written(), b.buffered(), x, target.y);
        std.mem.swap(Writer.Allocating, &current, &next);
    }
    try w.writeAll(current.written());
}

/// `Model` with hints: its messages pass through `Hints.handle` first, and a typed label
/// clicks it. The rest of the model's declarations pass on to it (`tui.Forward`), but
/// `askPlainly`: a wrapped program is always drawn.
pub fn Wrap(comptime Model: type) type {
    return struct {
        model: Model,
        hints: Hints,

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
                else => s.model.deinit(s.hints.gpa),
            };
            s.hints.deinit();
        }

        pub fn update(s: *Self, msg: Msg) tui.Cmd {
            const base = msg.base() orelse return s.model.update(msg);
            switch (s.hints.handle(base)) {
                .ignored => return s.model.update(msg),
                .consumed, .closed => return .none,
                .wanted => {
                    var screen: Writer.Allocating = .init(s.hints.gpa);
                    defer screen.deinit();
                    s.model.view(&screen.writer) catch return .none;
                    s.hints.show(screen.written()) catch {};
                    return .none;
                },
                .click => |press| {
                    var release = press;
                    release.action = .release;
                    const first = s.model.update(.{ .mouse = press });
                    return join(first, s.model.update(.{ .mouse = release }));
                },
            }
        }

        pub fn view(s: *const Self, w: *Writer) !void {
            if (!s.hints.open) return s.model.view(w);
            var screen: Writer.Allocating = .init(s.hints.gpa);
            defer screen.deinit();
            try s.model.view(&screen.writer);
            try s.hints.over(w, screen.written());
        }

        pub fn useTheme(s: *Self, theme: tui.Theme) void {
            if (@hasDecl(Model, "useTheme")) s.model.useTheme(theme);
            s.hints.useTheme(theme);
        }
    };
}

/// Both commands, or the first alone when both do not fit in one.
fn join(a: tui.Cmd, b: tui.Cmd) tui.Cmd {
    if (a.len + b.len > tui.Cmd.capacity) return a;
    return .batch(&.{ a, b });
}

const testing = std.testing;

/// Three buttons and a list of rows, each part of a zone; a click picks it.
const Demo = struct {
    picked: ?struct { u32, u32 } = null,
    releases: u32 = 0,

    const buttons = tui.zone.id("buttons");
    const rows = tui.zone.id("rows");

    pub fn update(d: *Demo, msg: tui.Msg) tui.Cmd {
        const mouse = switch (msg) {
            .mouse => |mouse| mouse,
            else => return .none,
        };
        if (mouse.action == .release) d.releases += 1;
        if (mouse.action != .press) return .none;
        if (mouse.inZone(buttons)) |hit| d.picked = .{ buttons, hit.index };
        if (mouse.inZone(rows)) |hit| d.picked = .{ rows, hit.index };
        return .none;
    }

    pub fn view(_: *const Demo, w: *Writer) Writer.Error!void {
        for ([_][]const u8{ "[save]", "[open]", "[quit]" }, 0..) |label, i| {
            if (i > 0) try w.writeByte(' ');
            try tui.zone.begin(w, buttons, @intCast(i));
            try w.writeAll(label);
            try tui.zone.end(w);
        }
        for ([_][]const u8{ "apple", "banana" }, 0..) |row, i| {
            try w.writeAll("\n  ");
            try tui.zone.block(w, rows, @intCast(i), row);
        }
    }
};

const Driver = tui.testing.Driver(Wrap(Demo));

fn plainHints(gpa: Allocator) Hints {
    return .{ .gpa = gpa, .styles = .{ .label = .{}, .typed = .{} } };
}

test "ctrl+space labels each part in reading order; typing one clicks it" {
    const wrapped: Wrap(Demo) = .{ .model = .{}, .hints = plainHints(testing.allocator) };
    var d: Driver = try .init(testing.allocator, wrapped, .{
        .program = .{ .size = .{ .width = 30, .height = 5 } },
    });
    defer d.deinit();
    try d.press("ctrl+space");
    try d.expectFrame("asave] sopen] dquit]\n" ++ "  fpple\n" ++ "  ganana");
    try d.typeText("d");
    try d.expectFrame("[save] [open] [quit]\n  apple\n  banana");
    try testing.expectEqual(.{ Demo.buttons, 2 }, d.model().model.picked.?);
    try testing.expectEqual(1, d.model().model.releases);
    try d.press("ctrl+space");
    try d.typeText("g");
    try testing.expectEqual(.{ Demo.rows, 1 }, d.model().model.picked.?);
}

test "esc, or a letter in no label, puts the labels away without a click" {
    const wrapped: Wrap(Demo) = .{ .model = .{}, .hints = plainHints(testing.allocator) };
    var d: Driver = try .init(testing.allocator, wrapped, .{});
    defer d.deinit();
    try d.press("ctrl+space");
    try d.press("esc");
    try d.expectFrame("[save] [open] [quit]\n  apple\n  banana");
    try d.press("ctrl+space");
    try d.typeText("x");
    try d.expectFrame("[save] [open] [quit]\n  apple\n  banana");
    try testing.expectEqual(null, d.model().model.picked);
}

test "labels grow a letter when the alphabet runs out, and typed letters narrow them" {
    var hints: Hints = plainHints(testing.allocator);
    hints.alphabet = "ab";
    defer hints.deinit();
    try hints.show("\x1b]7700;1;0\x1b\\x\x1b]7700\x1b\\ \x1b]7700;1;1\x1b\\y\x1b]7700\x1b\\ " ++
        "\x1b]7700;1;2\x1b\\z\x1b]7700\x1b\\");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try hints.over(&out.writer, "x y z");
    var text: Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try tui.ansi.strip(&text.writer, out.written());
    try testing.expectEqualStrings("aaabba", text.written());
    try testing.expectEqual(.consumed, hints.handle(.{ .key = try .parse("b") }));
    const click = hints.handle(.{ .key = try .parse("a") });
    try testing.expectEqual(4, click.click.x);
    try testing.expectEqual(2, click.click.inZone(1).?.index);
}

test "inline, a frame taller than the terminal labels the rows on screen" {
    var hints: Hints = plainHints(testing.allocator);
    hints.inline_frame = true;
    hints.size = .{ .width = 10, .height = 2 };
    defer hints.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    for (0..4) |i| {
        if (i > 0) try screen.writer.writeByte('\n');
        try tui.zone.block(&screen.writer, 7, @intCast(i), "row");
    }
    try hints.show(screen.written());
    try testing.expectEqual(2, hints.targets.items.len);
    try testing.expectEqual(2, hints.targets.items[0].index);
}

test "a label at the right edge keeps within the terminal" {
    var hints: Hints = plainHints(testing.allocator);
    hints.alphabet = "ab";
    hints.size = .{ .width = 5, .height = 1 };
    defer hints.deinit();
    try hints.show("\x1b]7700;1;0\x1b\\x\x1b]7700\x1b\\ \x1b]7700;1;1\x1b\\y\x1b]7700\x1b\\ " ++
        "\x1b]7700;1;2\x1b\\z\x1b]7700\x1b\\");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try hints.over(&out.writer, "x y z");
    try testing.expectEqual(5, tui.width.of(out.written()));
}
