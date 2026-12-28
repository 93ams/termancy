//! A Markdown document to read, scrolling: rendered by `tui.term.markdown` (glamour's
//! style sheets, highlighted code, word wrap) at the terminal's width, and again on each
//! resize; scrolled with the viewport's keys. `glow`'s reader, as a component.
//!
//! ```zig
//! var doc: Markdown = .{ .gpa = gpa, .source = readme };
//! defer doc.deinit();
//! _ = try tui.run(gpa, io, &doc, .{ .environ = environ, .program = .{ .alt_screen = true } });
//! ```
//!
//! Keys: those of `viewport` (up/down, j/k, pgup/pgdown, space, ctrl+u/ctrl+d, g/G, the
//! wheel); q or esc quits. The last row is a status line: the scroll position, as glow's.
//!
//! With `images` set, a picture on a paragraph of its own, `![alt](path)` with a relative
//! path, is read from `images.dir` and drawn (`tui.term.graphics.place`) instead of its
//! "Image: alt → path" line, which stays where the file cannot be read or decoded.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Viewport = @import("viewport.zig");

const Markdown = @This();

gpa: Allocator,
/// The Markdown; borrowed.
source: []const u8,
options: tui.term.markdown.Options = .{},
/// A line under the document, left of the scroll position (a file name).
title: []const u8 = "",
/// Show the status line.
status_line: bool = true,
/// Columns rendered to at most, however wide the terminal (readable lines).
max_width: usize = 120,
/// Pictures from local files; null leaves them as text.
images: ?Images = null,
rendered: std.ArrayList(u8) = .empty,
viewport: Viewport = .{ .wrap = false },
styles: Styles = .{},

pub const Styles = struct {
    status: tui.Style = .{ .fg = .{ .indexed = 241 } },
    title: tui.Style = .{ .fg = .{ .indexed = 230 }, .bg = .{ .indexed = 62 } },

    /// The status line in `muted`; the title bar keeps its own colors.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .status = theme.muted };
    }
};

/// Where pictures come from, and how the terminal draws them.
pub const Images = struct {
    io: std.Io,
    /// Paths are relative to it; absolute ones, those with `..`, and URLs are not read.
    dir: std.Io.Dir,
    /// `tui.term.graphics.detect`.
    protocol: tui.term.graphics.Protocol,
    /// The most rows a picture takes; a taller one is drawn smaller.
    max_rows: usize = 16,
    /// The largest file read.
    max_bytes: usize = 16 << 20,
    cell_pixels: [2]usize = .{ 10, 20 },
    color: tui.capability.Color = .truecolor,
};

pub fn deinit(doc: *Markdown) void {
    doc.rendered.deinit(doc.gpa);
    doc.* = undefined;
}

/// Renders the source for `width` columns.
pub fn layout(doc: *Markdown, width: usize) Allocator.Error!void {
    var options = doc.options;
    options.width = @min(width, doc.max_width);
    options.mark_wraps = true;
    doc.rendered.clearRetainingCapacity();
    var out: Writer.Allocating = .fromArrayList(doc.gpa, &doc.rendered);
    doc.renderWithImages(&out.writer, options) catch {
        doc.rendered = out.toArrayList();
        return error.OutOfMemory;
    };
    doc.rendered = out.toArrayList();
    // A document opens at its top; a resize keeps the place, within range.
    const first = doc.viewport.content.len == 0;
    doc.viewport.setContent(doc.rendered.items);
    if (first) doc.viewport.offset = 0;
}

/// Renders the source, the pictures on paragraphs of their own drawn between its parts.
fn renderWithImages(
    doc: *const Markdown,
    w: *Writer,
    options: tui.term.markdown.Options,
) (Writer.Error || Allocator.Error)!void {
    const images = doc.images orelse
        return tui.term.markdown.render(doc.gpa, w, doc.source, options);
    // Before each part, the document's definitions: they take no room, and its links use them.
    var part: std.ArrayList(u8) = .empty;
    defer part.deinit(doc.gpa);
    var all = std.mem.splitAny(u8, doc.source, "\r\n");
    while (all.next()) |line| if (isDefinition(line)) {
        try part.appendSlice(doc.gpa, std.mem.trim(u8, line, " \t"));
        try part.append(doc.gpa, '\n');
    };
    const definitions = part.items.len;
    var part_start: usize = 0;
    var fenced = false;
    var blank_before = true;
    var lines = std.mem.splitScalar(u8, doc.source, '\n');
    while (lines.next()) |line| {
        const start = @intFromPtr(line.ptr) - @intFromPtr(doc.source.ptr);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const was_blank = blank_before;
        blank_before = trimmed.len == 0;
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            fenced = !fenced;
        }
        if (fenced or !was_blank) continue;
        const after = lines.peek();
        if (after != null and std.mem.trim(u8, after.?, " \t\r").len > 0) continue;
        const path = localImage(trimmed) orelse continue;
        var picture = loadImage(doc.gpa, images, path) orelse continue;
        defer picture.deinit(doc.gpa);
        try part.appendSlice(doc.gpa, doc.source[part_start..start]);
        try tui.term.markdown.render(doc.gpa, w, part.items, options);
        part.shrinkRetainingCapacity(definitions);
        try placeImage(doc.gpa, w, &picture, images, options);
        part_start = start + line.len;
    }
    try part.appendSlice(doc.gpa, doc.source[part_start..]);
    try tui.term.markdown.render(doc.gpa, w, part.items, options);
}

/// Whether `line` is a `[label]: url`, as `tui.term.markdown` reads them.
fn isDefinition(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, "[")) return false;
    const close = std.mem.indexOf(u8, trimmed, "]:") orelse return false;
    if (close == 1 or std.mem.indexOfScalar(u8, trimmed[0..close], ']') != null) return false;
    const url = std.mem.trim(u8, trimmed[close + 2 ..], " \t");
    return url.len > 0 and std.ascii.isPrint(url[0]);
}

/// The path of `![alt](path)` when that is the whole line and the path a relative one.
fn localImage(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "![") or !std.mem.endsWith(u8, line, ")")) return null;
    const middle = std.mem.indexOf(u8, line, "](") orelse return null;
    var path = line[middle + 2 .. line.len - 1];
    // A title after the path: `![alt](path "title")`.
    if (std.mem.indexOfScalar(u8, path, ' ')) |space| path = path[0..space];
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return null;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return null; // a URL, or C:
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
    return path;
}

fn loadImage(gpa: Allocator, images: Images, path: []const u8) ?tui.term.image.Image {
    const limit: std.Io.Limit = .limited(images.max_bytes);
    const data = images.dir.readFileAlloc(images.io, path, gpa, limit) catch return null;
    defer gpa.free(data);
    return tui.term.image.decode(gpa, data) catch null;
}

fn placeImage(
    gpa: Allocator,
    w: *Writer,
    picture: *const tui.term.image.Image,
    images: Images,
    options: tui.term.markdown.Options,
) (Writer.Error || Allocator.Error)!void {
    const margin = options.style.margin;
    const room = @max(1, options.width -| 2 * margin);
    var place: tui.term.graphics.Options = .{
        .protocol = images.protocol,
        .cell_pixels = images.cell_pixels,
        .color = images.color,
    };
    var columns, var rows = tui.term.graphics.cells(picture, place);
    if (columns > room) {
        rows = @max(1, rows * room / columns);
        columns = room;
    }
    if (rows > images.max_rows) {
        columns = @max(1, columns * images.max_rows / rows);
        rows = images.max_rows;
    }
    place.columns = columns;
    var block: Writer.Allocating = .init(gpa);
    defer block.deinit();
    switch (images.protocol) {
        // Each row a picture of its own: one placed whole goes when its first row, where its
        // escape sequences are, scrolls out.
        .kitty, .iterm => {
            place.rows = 1;
            var scaled: ?tui.term.image.Image = null;
            defer if (scaled) |*s| s.deinit(gpa);
            if (picture.height % rows != 0) {
                const each = @max(picture.height / rows + 1, images.cell_pixels[1]);
                scaled = try tui.term.image.resize(gpa, picture, picture.width, each * rows);
            }
            const whole = scaled orelse picture.*;
            var strip = whole;
            strip.height /= rows;
            const size = strip.width * strip.height;
            for (0..rows) |row| {
                if (row > 0) try block.writer.writeByte('\n');
                strip.pixels = whole.pixels[row * size ..][0..size];
                try tui.term.graphics.place(gpa, &block.writer, &strip, place);
            }
        },
        // shortcut: a sixel picture goes with its first row, as its size is in pixels: its
        // rows would leave gaps where cells are not `cell_pixels`; ask the terminal the size
        // of its cells to draw these by the row too. (A mosaic is text, cut as text is.)
        .sixel, .mosaic => {
            place.rows = rows;
            try tui.term.graphics.place(gpa, &block.writer, picture, place);
        },
    }
    var block_rows = std.mem.splitScalar(u8, block.written(), '\n');
    while (block_rows.next()) |row| {
        try w.splatByteAll(' ', margin);
        try w.writeAll(row);
        try w.writeByte('\n');
    }
    try w.writeByte('\n');
}

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(doc: *Markdown, theme: tui.Theme) void {
    doc.styles = .fromTheme(theme);
}

pub fn update(doc: *Markdown, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .resize => |size| {
            doc.viewport.height = @max(1, size.height -| @intFromBool(doc.status_line));
            doc.viewport.width = size.width;
            doc.layout(size.width) catch {};
        },
        .key => |key| {
            if (key.matches("q") or key.matches("esc")) return .quit;
            _ = doc.viewport.update(msg);
        },
        else => _ = doc.viewport.update(msg),
    }
    return .none;
}

pub fn view(doc: *const Markdown, w: *Writer) Writer.Error!void {
    try doc.viewport.view(w);
    if (!doc.status_line) return;
    try w.writeByte('\n');
    if (doc.title.len > 0) {
        try doc.styles.title.paint(w, " ");
        try doc.styles.title.paint(w, doc.title);
        try doc.styles.title.paint(w, " ");
        try w.writeByte(' ');
    }
    var buffer: [16]u8 = undefined;
    const percent = std.fmt.bufPrint(&buffer, "{d}%", .{doc.viewport.percent()}) catch "";
    try doc.styles.status.paint(w, percent);
}

const testing = std.testing;

/// Forty words, a paragraph several rows long.
const words = blk: {
    var text: []const u8 = "";
    for (0..40) |_| text = text ++ "word ";
    break :blk text;
};

test "renders at the terminal's width and scrolls" {
    var d: tui.testing.Driver(Markdown) = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .source = "# Title\n\n" ++ words ++ "\n\n- a\n- b\n- c\n- d",
        .options = .{ .style = .ascii },
        .styles = .{ .status = .{}, .title = .{} },
        .title = "README.md",
    }, .{ .program = .{ .size = .{ .width = 30, .height = 6 } } });
    defer d.deinit();
    try d.expectFrameContains("  # Title");
    try d.expectFrameContains(" README.md  0%");
    try d.press("G");
    try d.expectFrameContains("  * d");
    try d.expectFrameContains("100%");
    try d.press("q");
    try testing.expect(d.done());
}

test "a picture on a paragraph of its own, from a local file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var picture: tui.term.image.Image = try .init(testing.allocator, 20, 20);
    defer picture.deinit(testing.allocator);
    picture.fill(.{ .r = 255, .g = 0, .b = 0 });
    var png: Writer.Allocating = .init(testing.allocator);
    defer png.deinit();
    try tui.term.image.writePng(testing.allocator, &png.writer, &picture);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "red.png", .data = png.written() });

    var d: tui.testing.Driver(Markdown) = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .source = "Before.\n\n![a red square](red.png)\n\n![gone](missing.png)\n\n" ++
            "![up](../red.png)\n\nAfter.",
        .options = .{ .style = .ascii },
        .styles = .{ .status = .{}, .title = .{} },
        .images = .{ .io = testing.io, .dir = tmp.dir, .protocol = .kitty, .max_rows = 1 },
    }, .{ .program = .{ .size = .{ .width = 30, .height = 12 } } });
    defer d.deinit();
    const rendered = d.model().rendered.items;
    // The picture, a row high (max_rows), two cells wide, after the margin.
    try testing.expect(std.mem.indexOf(u8, rendered, "  \x1b]7701;") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "c=2,r=1,") != null);
    try testing.expectEqual(1, std.mem.count(u8, rendered, "\x1b_G"));
    // A file that is not there, and one outside the directory, stay text.
    try d.expectFrameContains("Image: gone → missing.png");
    try d.expectFrameContains("Image: up → ../red.png");
    try d.expectFrameContains("Before.");
    try d.expectFrameContains("After.");
    // Through the viewport and the renderer, to the terminal, where its cell is.
    try d.advance(.fromMilliseconds(100));
    try testing.expect(std.mem.indexOf(u8, d.outputBytes(), "\x1b7\x1b_Ga=t") != null);
}

test "a picture partly scrolled out is cut, at the top and at the bottom" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Three rows: red, green, blue, of 7 pixels each and one more.
    const colors = [_]tui.term.image.Rgba{
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
    };
    var picture: tui.term.image.Image = try .init(testing.allocator, 20, 22);
    defer picture.deinit(testing.allocator);
    for (picture.pixels, 0..) |*pixel, i| pixel.* = colors[@min(i / 20 / 7, 2)];
    var png: Writer.Allocating = .init(testing.allocator);
    defer png.deinit();
    try tui.term.image.writePng(testing.allocator, &png.writer, &picture);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.png", .data = png.written() });

    for ([_]tui.term.graphics.Protocol{ .kitty, .iterm }) |protocol| {
        var doc: Markdown = .{
            .gpa = testing.allocator,
            .source = "a\n\n![](p.png)\n\nb\n\nc\n\nd\n\ne",
            .options = .{ .style = .ascii },
            .images = .{
                .io = testing.io,
                .dir = tmp.dir,
                .protocol = protocol,
                .cell_pixels = .{ 10, 7 },
            },
            .status_line = false,
        };
        defer doc.deinit();
        _ = doc.update(.{ .resize = .{ .width = 20, .height = 4 } });
        const start = std.mem.count(u8, doc.rendered.items[0..std.mem.indexOf(
            u8,
            doc.rendered.items,
            "\x1b]7701;",
        ).?], "\n");
        // From the picture just under the last row to just above the first: its rows shown.
        const shown = [_]usize{ 3, 2, 1, 0 };
        for (shown, 0..) |rows, by| {
            doc.viewport.offset = start + by;
            var frame: Writer.Allocating = .init(testing.allocator);
            defer frame.deinit();
            try doc.view(&frame.writer);
            var buffer: tui.term.Buffer = .init(testing.allocator);
            defer buffer.deinit();
            try buffer.layout(frame.written(), .{ .width = 20 });
            try testing.expectEqual(rows, buffer.graphics.items.len);
            for (buffer.graphics.items, 0..) |g, i| {
                try testing.expectEqual([4]usize{ i, 2, 2, 1 }, .{
                    g.row, g.column, g.columns, g.rows,
                });
                // Its own third of the picture.
                const bytes = std.mem.trimEnd(u8, buffer.graphicBytes(g), "\x1b\\\x07");
                const data = bytes[std.mem.lastIndexOfAny(u8, bytes, ";:").? + 1 ..];
                const decoder = std.base64.standard.Decoder;
                const file = try testing.allocator.alloc(u8, try decoder.calcSizeForSlice(data));
                defer testing.allocator.free(file);
                try decoder.decode(file, data);
                var strip = try tui.term.image.decode(testing.allocator, file);
                defer strip.deinit(testing.allocator);
                try testing.expectEqual(8, strip.height);
                for (strip.pixels) |pixel| try testing.expectEqual(colors[by + i], pixel);
            }
        }
        // Two rows above the last one shown.
        doc.viewport.offset = start - 2;
        var frame: Writer.Allocating = .init(testing.allocator);
        defer frame.deinit();
        try doc.view(&frame.writer);
        try testing.expectEqual(2, std.mem.count(u8, frame.written(), "\x1b]7701;"));
    }
}

test "a reference link is one whatever part between pictures defines it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var picture: tui.term.image.Image = try .init(testing.allocator, 20, 20);
    defer picture.deinit(testing.allocator);
    var png: Writer.Allocating = .init(testing.allocator);
    defer png.deinit();
    try tui.term.image.writePng(testing.allocator, &png.writer, &picture);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.png", .data = png.written() });
    const top = "[one]: https://one.example\r\n[same]: https://first.example\r\n[x]: \x07\r\n" ++
        "[]: https://none.example\r\n\r\nSee [a][two] and [same].\r\n\r\n";
    const bottom = "See [b][one] and [same].\n\n```\n[two]: https://two.example\n```\n\n" ++
        "[same]: https://second.example\n";
    var doc: Markdown = .{
        .gpa = testing.allocator,
        .source = top ++ "![](p.png)\n\n" ++ bottom,
        .options = .{ .style = .ascii },
        .images = .{ .io = testing.io, .dir = tmp.dir, .protocol = .kitty },
    };
    defer doc.deinit();
    try doc.layout(80);
    // But for the picture, what the document is rendered to whole.
    var expected: Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    const whole = top ++ "PICTURE\n\n" ++ bottom;
    try tui.term.markdown.render(testing.allocator, &expected.writer, whole, .{
        .style = .ascii,
        .mark_wraps = true,
    });
    var parts = std.mem.splitSequence(u8, expected.written(), "  PICTURE");
    const before = std.mem.trimEnd(u8, parts.first(), "\n");
    const after = std.mem.trimStart(u8, parts.rest(), "\n");
    try testing.expect(std.mem.indexOf(u8, before, "https://two.example") != null);
    try testing.expect(std.mem.indexOf(u8, after, "https://first.example") != null);
    try testing.expect(std.mem.startsWith(u8, doc.rendered.items, before));
    try testing.expect(std.mem.endsWith(u8, doc.rendered.items, after));
}

test localImage {
    try testing.expectEqualStrings("a/b.png", localImage("![x](a/b.png)").?);
    try testing.expectEqualStrings("b.png", localImage("![x](b.png \"title\")").?);
    try testing.expectEqual(null, localImage("![x](/etc/passwd)"));
    try testing.expectEqual(null, localImage("![x](https://example.com/a.png)"));
    try testing.expectEqual(null, localImage("![x](a/../../b.png)"));
    try testing.expectEqual(null, localImage("text ![x](b.png)"));
}
