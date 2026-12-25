//! A picture in a box of cells: scaled to fill the box, to fit inside it (`contain`, the
//! rest blank), or to cover it (`cover`, the overflow cut off), and drawn with the
//! terminal's graphics protocol (`tui.term.graphics`), or as its alt text where there is
//! none. In a view, the renderer draws it once and again only when it moves or changes;
//! kitty's images are taken away by id, the others by drawing their cells again.
//!
//! ```zig
//! var picture: Image = .{ .gpa = gpa, .alt = "The logo", .columns = 20, .rows = 8 };
//! picture.protocol = tui.term.graphics.detect(environ); // null shows the alt text
//! try picture.set(&decoded); // a copy; drawn for the box (again: `layout`)
//! defer picture.deinit();
//! // in a view:
//! try picture.view(w); // `rows` lines, `columns` wide, no newline after the last
//! ```
//!
//! Keys (`keys`): f changes the fit; q or esc quits. A click on the picture changes the fit
//! too; it is marked as `zone_id` for a program's own clicks.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const graphics = tui.term.graphics;
const Picture = tui.term.image.Image;

const Image = @This();

gpa: Allocator,
/// Words for the picture, shown in its place where it cannot be drawn.
alt: []const u8 = "",
/// The box, in cells; no wider than the terminal once a resize told its width.
columns: usize = 20,
rows: usize = 8,
terminal_width: ?usize = null,
fit: Fit = .contain,
/// How the terminal draws pictures (`graphics.detect`); null draws the alt text only.
protocol: ?graphics.Protocol = null,
/// A cell's size in pixels, for the picture's shape (`graphics.Options.cell_pixels`).
cell_pixels: [2]usize = .{ 10, 20 },
/// The colors the mosaic may use.
color: tui.capability.Color = .truecolor,
/// The picture, as given to `set`.
source: ?Picture = null,
/// The box drawn: `rows` lines.
drawn: std.ArrayList(u8) = .empty,
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},
messages: *const tui.Messages = &.english,

pub const zone_id = tui.zone.id("image");

pub const Fit = enum {
    /// Stretched to the box.
    fill,
    /// As large as fits in the box, its shape kept, centered.
    contain,
    /// As small as covers the box, its shape kept, the overflow cut off evenly.
    cover,
};

pub const Action = enum { fit, quit };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"f"}, .action = .fit, .help = "fit" },
    .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
} };

pub const Styles = struct {
    alt: tui.Style = tui.Theme.default.muted,

    /// The alt text in `muted`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .alt = theme.muted };
    }
};

pub fn deinit(img: *Image) void {
    if (img.source) |*source| source.deinit(img.gpa);
    img.drawn.deinit(img.gpa);
    img.* = undefined;
}

pub fn useTheme(img: *Image, theme: tui.Theme) void {
    img.styles = .fromTheme(theme);
    img.layout();
}

pub fn useMessages(img: *Image, messages: *const tui.Messages) void {
    img.messages = messages;
    img.layout();
}

/// Shows a copy of `picture` (null: none, only the alt text).
pub fn set(img: *Image, picture: ?*const Picture) Allocator.Error!void {
    const copy = if (picture) |p| try p.clone(img.gpa) else null;
    if (img.source) |*source| source.deinit(img.gpa);
    img.source = copy;
    img.layout();
}

/// The box's columns, within the terminal's.
fn across(img: *const Image) usize {
    return tui.layout.narrower(img.columns, img.terminal_width).?;
}

/// Draws the box again, after a change to its fields.
pub fn layout(img: *Image) void {
    img.drawn.clearRetainingCapacity();
    var out: Writer.Allocating = .fromArrayList(img.gpa, &img.drawn);
    defer img.drawn = out.toArrayList();
    if (img.source != null and img.protocol != null) {
        if (img.writePicture(&out.writer)) return else |_| out.clearRetainingCapacity();
    }
    img.writeAlt(&out.writer) catch {};
}

/// The picture's size in cells, in a box `columns` by `rows`, by `fit`.
pub fn fitted(img: *const Image, source: *const Picture) [2]usize {
    if (img.fit != .contain) return .{ img.across(), img.rows };
    const cw: f64 = @floatFromInt(img.cell_pixels[0]);
    const ch: f64 = @floatFromInt(img.cell_pixels[1]);
    const box_w = @as(f64, @floatFromInt(img.across())) * cw;
    const box_h = @as(f64, @floatFromInt(img.rows)) * ch;
    const pw: f64 = @floatFromInt(@max(1, source.width));
    const ph: f64 = @floatFromInt(@max(1, source.height));
    const scale = @min(box_w / pw, box_h / ph);
    const columns: usize = @intFromFloat(@round(pw * scale / cw));
    const rows: usize = @intFromFloat(@round(ph * scale / ch));
    return .{
        std.math.clamp(columns, 1, @max(img.across(), 1)),
        std.math.clamp(rows, 1, img.rows),
    };
}

fn writePicture(img: *const Image, w: *Writer) (Writer.Error || Allocator.Error)!void {
    const source = &img.source.?;
    var cut: ?Picture = if (img.fit == .cover) try img.covering(source) else null;
    defer if (cut) |*c| c.deinit(img.gpa);
    const picture = if (cut) |*c| c else source;
    const columns, const rows = img.fitted(source);
    var block: Writer.Allocating = .init(img.gpa);
    defer block.deinit();
    try graphics.place(img.gpa, &block.writer, picture, .{
        .protocol = img.protocol.?,
        .columns = columns,
        .rows = rows,
        .cell_pixels = img.cell_pixels,
        .color = img.color,
    });
    // Centered in the box: blank rows and columns around the block's rows.
    const top = (img.rows - rows) / 2;
    const left = (img.across() - columns) / 2;
    var lines = std.mem.splitScalar(u8, block.written(), '\n');
    for (0..img.rows) |r| {
        if (r > 0) try w.writeByte('\n');
        if (r < top or r >= top + rows) {
            try w.splatByteAll(' ', img.across());
            continue;
        }
        try w.splatByteAll(' ', left);
        if (r == top) try tui.zone.begin(w, zone_id, 0);
        try w.writeAll(lines.next() orelse "");
        if (r == top) try tui.zone.end(w);
        try w.splatByteAll(' ', img.across() - columns - left);
    }
}

/// The middle of `source` with the box's shape, which then covers it.
fn covering(img: *const Image, source: *const Picture) Allocator.Error!Picture {
    const box_w = img.across() * img.cell_pixels[0];
    const box_h = img.rows * img.cell_pixels[1];
    // Of the picture's width and height, the one that stays whole.
    var width = source.width;
    var height = source.height;
    if (source.width * box_h > source.height * box_w) {
        width = @max(1, source.height * box_w / box_h);
    } else {
        height = @max(1, source.width * box_h / box_w);
    }
    var out: Picture = try .init(img.gpa, width, height);
    const x0 = (source.width - width) / 2;
    const y0 = (source.height - height) / 2;
    for (0..height) |y| for (0..width) |x| {
        out.at(x, y).* = source.at(x0 + x, y0 + y).*;
    };
    return out;
}

fn writeAlt(img: *const Image, w: *Writer) Writer.Error!void {
    var buffer: [256]u8 = undefined;
    var label: Writer = .fixed(&buffer);
    tui.Messages.print(&label, img.messages.image_label, .{img.alt}) catch {};
    for (0..img.rows) |r| {
        if (r > 0) try w.writeByte('\n');
        if (r != 0) {
            try w.splatByteAll(' ', img.across());
            continue;
        }
        var cut: [256]u8 = undefined;
        var text: Writer = .fixed(&cut);
        tui.width.truncate(&text, label.buffered(), img.across(), "…") catch {};
        try tui.zone.begin(w, zone_id, 0);
        try img.styles.alt.paint(w, text.buffered());
        try tui.zone.end(w);
        try w.splatByteAll(' ', img.across() -| tui.width.of(text.buffered()));
    }
}

/// Draws the box, for a program of its own; embedded, `set` or `layout` does it.
pub fn start(img: *Image) tui.Cmd {
    img.layout();
    return .none;
}

pub fn update(img: *Image, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| switch (img.keys.match(key) orelse return .none) {
            .fit => img.nextFit(),
            .quit => return .quit,
        },
        .mouse => |mouse| if (mouse.button == .left and mouse.action == .press and
            mouse.inZone(zone_id) != null) img.nextFit(),
        .resize => |size| {
            const before = img.across();
            img.terminal_width = size.width;
            if (img.across() != before) img.layout();
        },
        else => {},
    }
    return .none;
}

/// Changes the fit to the next one, and draws the box again.
pub fn nextFit(img: *Image) void {
    img.fit = switch (img.fit) {
        .fill => .contain,
        .contain => .cover,
        .cover => .fill,
    };
    img.layout();
}

/// Asks plainly (`tui.plain`): writes the alt text, as the picture's words. Always true.
pub fn askPlainly(img: *Image, lines: *tui.plain.Lines) !bool {
    try tui.Messages.print(lines.out, img.messages.image_label, .{img.alt});
    try lines.out.writeByte('\n');
    try lines.out.flush();
    return true;
}

pub fn view(img: *const Image, w: *Writer) Writer.Error!void {
    try w.writeAll(img.drawn.items);
}

const testing = std.testing;

/// A picture 20 by 20 pixels: red on the left half, blue on the right.
fn halves() !Picture {
    var picture: Picture = try .init(testing.allocator, 20, 20);
    picture.fill(.{ .r = 255, .g = 0, .b = 0 });
    picture.fillRect(10, 0, 10, 20, .{ .r = 0, .g = 0, .b = 255 });
    return picture;
}

test "without a protocol, the alt text in the box" {
    var d: tui.testing.Driver(Image) = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .alt = "a red and blue flag",
        .columns = 12,
        .rows = 2,
    }, .{});
    defer d.deinit();
    var picture = try halves();
    defer picture.deinit(testing.allocator);
    try d.expectFrame("Image: a re…\n            ");
    try d.model().set(&picture);
    try d.send(.{ .focus = true });
    try d.expectFrame("Image: a re…\n            ");
}

test "contain, cover, and fill, in the cells a mosaic takes" {
    var picture = try halves();
    defer picture.deinit(testing.allocator);
    var img: Image = .{ .gpa = testing.allocator, .columns = 8, .rows = 2, .protocol = .mosaic };
    defer img.deinit();
    try img.set(&picture);
    // 20 by 20 pixels in a box of 80 by 40: as tall as the box, 4 cells wide, centered.
    try testing.expectEqual([2]usize{ 4, 2 }, img.fitted(&img.source.?));
    try expectPlain(&img, "  ▀▀▀▀  \n  ▀▀▀▀  ");
    img.nextFit();
    try testing.expectEqual(.cover, img.fit);
    try testing.expectEqual([2]usize{ 8, 2 }, img.fitted(&img.source.?));
    // Covering cuts the middle 20 by 10: still half red, half blue.
    var cut = try img.covering(&img.source.?);
    defer cut.deinit(testing.allocator);
    try testing.expectEqual(20, cut.width);
    try testing.expectEqual(10, cut.height);
    try testing.expect(std.mem.indexOf(u8, img.drawn.items, "38;2;255;0;0") != null);
    try testing.expect(std.mem.indexOf(u8, img.drawn.items, "38;2;0;0;255") != null);
    img.nextFit();
    try expectPlain(&img, "▀▀▀▀▀▀▀▀\n▀▀▀▀▀▀▀▀");
}

fn expectPlain(img: *const Image, expected: []const u8) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tui.ansi.strip(&out.writer, img.drawn.items);
    try testing.expectEqualStrings(expected, out.written());
}

test "kitty: placed by id, centered, and drawn once by the program" {
    var picture = try halves();
    defer picture.deinit(testing.allocator);
    var d: tui.testing.Driver(Image) = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .alt = "flag",
        .columns = 8,
        .rows = 2,
        .protocol = .kitty,
    }, .{});
    defer d.deinit();
    try d.model().set(&picture);
    try d.send(.{ .focus = true });
    try d.advance(.fromMilliseconds(100)); // past the frame rate's wait
    const first = d.outputBytes();
    // Two columns in, on the first row.
    try testing.expect(std.mem.indexOf(u8, first, "\x1b[2C\x1b7\x1b_Ga=t,f=100,q=2,i=") != null);
    try testing.expect(std.mem.indexOf(u8, first, ",c=4,r=2,C=1,q=2") != null);
    // A frame that changes nothing draws nothing again.
    const before = d.outputBytes().len;
    try d.send(.{ .focus = true });
    try d.advance(.fromMilliseconds(100)); // past the frame rate's wait
    try testing.expect(std.mem.indexOf(u8, d.outputBytes()[before..], "\x1b_G") == null);
    // A click changes the fit: the old one deleted, the new one placed.
    const at = d.outputBytes().len;
    try d.click(zone_id, 0);
    try d.advance(.fromMilliseconds(100));
    try testing.expectEqual(.cover, d.model().fit);
    const after = d.outputBytes()[at..];
    const deleted = std.mem.indexOf(u8, after, "\x1b_Ga=d,d=I,i=").?;
    const placed = std.mem.indexOf(u8, after, "\x1b_Ga=t").?;
    try testing.expect(deleted < placed);
    try testing.expect(std.mem.indexOf(u8, after, ",c=8,r=2,C=1,q=2") != null);
}

test "sixel and iTerm: placed at the box's corner" {
    var picture = try halves();
    defer picture.deinit(testing.allocator);
    for ([_]graphics.Protocol{ .sixel, .iterm }) |protocol| {
        var img: Image = .{
            .gpa = testing.allocator,
            .columns = 4,
            .rows = 2,
            .protocol = protocol,
        };
        defer img.deinit();
        img.fit = .fill;
        try img.set(&picture);
        const opening = if (protocol == .sixel) "\x1bP" else "\x1b]1337;File=";
        try testing.expect(std.mem.indexOf(u8, img.drawn.items, opening) != null);
        try expectPlain(&img, "    \n    ");
    }
}

test "asked plainly: the alt text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var img: Image = .{ .gpa = testing.allocator, .alt = "flag" };
    defer img.deinit();
    img.useMessages(&tui.messages.german);
    try testing.expect(try img.askPlainly(&lines));
    try testing.expectEqualStrings("Bild: flag\n", out.written());
}

test "the box is no wider than the terminal" {
    var d: tui.testing.Driver(Image) = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .alt = "A cat",
        .rows = 1,
        .styles = .{ .alt = .{} },
    }, .{ .program = .{ .size = .{ .width = 8, .height = 4 } } });
    defer d.deinit();
    try d.expectFrame("Image: …");
}
