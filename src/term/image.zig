//! Images: pixels in memory, PNG written and read, animated GIFs written and read, and JPEG
//! and WebP read (`decode` reads any of them), with no dependency (deflate is the standard
//! library's).
//! What `termancy record` and `freeze` write their pictures with, and what the terminal
//! image protocols (`graphics`) read.
//!
//! ```zig
//! var img: term.image.Image = try .init(gpa, 320, 200);
//! defer img.deinit(gpa);
//! img.fill(.{ .r = 30, .g = 30, .b = 46 });
//! try term.image.writePng(gpa, w, &img);
//! ```
//!
//! GIFs are written as an animation of frames, each with its own palette (median cut,
//! when a frame has more than 256 colors), and only the rectangle that changed since the
//! frame before, the rest transparent: a terminal recording that changes a few cells a
//! frame stays small.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const flate = std.compress.flate;
const webp = @import("webp.zig");
const qm = @import("qm.zig");

/// A pixel. Alpha is 255 for opaque.
pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    /// Whether the two are the same color and alpha.
    pub fn eql(a: Rgba, b: Rgba) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }

    fn key(c: Rgba) u32 {
        return @as(u32, c.r) << 24 | @as(u32, c.g) << 16 | @as(u32, c.b) << 8 | c.a;
    }
};

/// An RGBA image, row by row from the top left.
pub const Image = struct {
    width: usize,
    height: usize,
    pixels: []Rgba,

    /// A transparent image of the size. Free with `deinit`.
    pub fn init(gpa: Allocator, width: usize, height: usize) Allocator.Error!Image {
        const pixels = try gpa.alloc(Rgba, width * height);
        @memset(pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    /// Frees the pixels.
    pub fn deinit(img: *Image, gpa: Allocator) void {
        gpa.free(img.pixels);
        img.* = undefined;
    }

    /// A copy, with pixels of its own.
    pub fn clone(img: *const Image, gpa: Allocator) Allocator.Error!Image {
        return .{
            .width = img.width,
            .height = img.height,
            .pixels = try gpa.dupe(Rgba, img.pixels),
        };
    }

    /// The pixel at column `x`, row `y`.
    pub fn at(img: *const Image, x: usize, y: usize) *Rgba {
        return &img.pixels[y * img.width + x];
    }

    /// Sets every pixel to `color`.
    pub fn fill(img: *Image, color: Rgba) void {
        @memset(img.pixels, color);
    }

    /// Fills a rectangle, cut to the image.
    pub fn fillRect(img: *Image, x: isize, y: isize, w: usize, h: usize, color: Rgba) void {
        const x0: usize = @intCast(std.math.clamp(x, 0, @as(isize, @intCast(img.width))));
        const y0: usize = @intCast(std.math.clamp(y, 0, @as(isize, @intCast(img.height))));
        const x1: usize = @intCast(std.math.clamp(
            x + @as(isize, @intCast(w)),
            0,
            @as(isize, @intCast(img.width)),
        ));
        const y1: usize = @intCast(std.math.clamp(
            y + @as(isize, @intCast(h)),
            0,
            @as(isize, @intCast(img.height)),
        ));
        for (y0..y1) |row| @memset(img.pixels[row * img.width + x0 .. row * img.width + x1], color);
    }

    /// Paints `color` through a coverage mask (0 to 255 a pixel), its top left at `x`, `y`.
    pub fn blendMask(
        img: *Image,
        x: isize,
        y: isize,
        mask_width: usize,
        mask_height: usize,
        mask: []const u8,
        color: Rgba,
    ) void {
        for (0..mask_height) |my| {
            const py = y + @as(isize, @intCast(my));
            if (py < 0 or py >= @as(isize, @intCast(img.height))) continue;
            for (0..mask_width) |mx| {
                const coverage = mask[my * mask_width + mx];
                if (coverage == 0) continue;
                const px = x + @as(isize, @intCast(mx));
                if (px < 0 or px >= @as(isize, @intCast(img.width))) continue;
                const target = img.at(@intCast(px), @intCast(py));
                const alpha = @as(u32, coverage) * color.a / 255;
                target.* = blend(target.*, color, alpha);
            }
        }
    }

    /// Composites `top` over this image at `x`, `y`, by its alpha.
    pub fn draw(img: *Image, top: *const Image, x: isize, y: isize) void {
        for (0..top.height) |ty| {
            const py = y + @as(isize, @intCast(ty));
            if (py < 0 or py >= @as(isize, @intCast(img.height))) continue;
            for (0..top.width) |tx| {
                const px = x + @as(isize, @intCast(tx));
                if (px < 0 or px >= @as(isize, @intCast(img.width))) continue;
                const c = top.at(tx, ty).*;
                const target = img.at(@intCast(px), @intCast(py));
                target.* = blend(target.*, c, c.a);
            }
        }
    }
};

/// An image as palette indices.
pub const Indexed = struct {
    width: usize,
    height: usize,
    palette: []Rgba,
    pixels: []u8,

    /// Frees the palette and pixels.
    pub fn deinit(ix: *Indexed, gpa: Allocator) void {
        gpa.free(ix.palette);
        gpa.free(ix.pixels);
        ix.* = undefined;
    }
};

/// `img` in at most `max_colors` (2 to 256) colors, alpha dropped: its own colors when few
/// enough, else a median-cut palette and each pixel's nearest.
pub fn quantize(gpa: Allocator, img: *const Image, max_colors: usize) Allocator.Error!Indexed {
    std.debug.assert(max_colors >= 2 and max_colors <= 256);
    var quantizer: Quantizer = .{ .gpa = gpa };
    defer quantizer.deinit();
    for (img.pixels) |p| try quantizer.add(opaque_(p));
    try quantizer.build(max_colors);
    const pixels = try gpa.alloc(u8, img.pixels.len);
    errdefer gpa.free(pixels);
    for (img.pixels, pixels) |p, *slot| slot.* = @intCast(try quantizer.index(opaque_(p)));
    return .{
        .width = img.width,
        .height = img.height,
        .palette = try gpa.dupe(Rgba, quantizer.palette.items),
        .pixels = pixels,
    };
}

/// `img` scaled to `width` by `height`: each new pixel the average of the area it covers
/// (alpha weighted), so shrinking keeps detail as a blur rather than dropping it.
pub fn resize(
    gpa: Allocator,
    img: *const Image,
    width: usize,
    height: usize,
) Allocator.Error!Image {
    std.debug.assert(width > 0 and height > 0);
    var out: Image = try .init(gpa, width, height);
    if (img.width == 0 or img.height == 0) return out;
    for (0..height) |y| {
        const sy0 = y * img.height / height;
        const sy1 = @max(sy0 + 1, (y + 1) * img.height / height);
        for (0..width) |x| {
            const sx0 = x * img.width / width;
            const sx1 = @max(sx0 + 1, (x + 1) * img.width / width);
            var sum: [4]u64 = .{ 0, 0, 0, 0 };
            var n: u64 = 0;
            for (sy0..sy1) |sy| for (sx0..sx1) |sx| {
                const c = img.at(sx, sy).*;
                sum[0] += @as(u64, c.r) * c.a;
                sum[1] += @as(u64, c.g) * c.a;
                sum[2] += @as(u64, c.b) * c.a;
                sum[3] += c.a;
                n += 1;
            };
            out.at(x, y).* = if (sum[3] == 0) .{ .r = 0, .g = 0, .b = 0, .a = 0 } else .{
                .r = @intCast(sum[0] / sum[3]),
                .g = @intCast(sum[1] / sum[3]),
                .b = @intCast(sum[2] / sum[3]),
                .a = @intCast(sum[3] / n),
            };
        }
    }
    return out;
}

/// `top` at `alpha` (0 to 255) over `bottom`, in sRGB as terminals blend glyphs.
pub fn blend(bottom: Rgba, top: Rgba, alpha: u32) Rgba {
    if (alpha >= 255) return .{ .r = top.r, .g = top.g, .b = top.b, .a = 255 };
    if (alpha == 0) return bottom;
    const inv = 255 - alpha;
    const out_a = alpha + @as(u32, bottom.a) * inv / 255;
    return .{
        .r = @intCast((@as(u32, top.r) * alpha + @as(u32, bottom.r) * inv) / 255),
        .g = @intCast((@as(u32, top.g) * alpha + @as(u32, bottom.g) * inv) / 255),
        .b = @intCast((@as(u32, top.b) * alpha + @as(u32, bottom.b) * inv) / 255),
        .a = @intCast(@min(out_a, 255)),
    };
}

// PNG.

const png_signature = "\x89PNG\r\n\x1a\n";

/// Writes `img` as a PNG: 8-bit RGBA (RGB when every pixel is opaque).
pub fn writePng(
    gpa: Allocator,
    w: *Writer,
    img: *const Image,
) (Writer.Error || Allocator.Error)!void {
    const opaque_image = for (img.pixels) |p| {
        if (p.a != 255) break false;
    } else true;
    const channels: usize = if (opaque_image) 3 else 4;
    try w.writeAll(png_signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(img.width), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(img.height), .big);
    ihdr[8] = 8;
    ihdr[9] = if (opaque_image) 2 else 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try writeChunk(w, "IHDR", &ihdr);
    // Scanlines with the "up" filter (good for screenshots), deflated.
    const stride = img.width * channels;
    const raw = try gpa.alloc(u8, (stride + 1) * img.height);
    defer gpa.free(raw);
    for (0..img.height) |y| {
        const line = raw[y * (stride + 1) ..][0 .. stride + 1];
        line[0] = 2;
        for (0..img.width) |x| {
            const p = img.at(x, y).*;
            const above: Rgba = if (y > 0)
                img.at(x, y - 1).*
            else
                .{ .r = 0, .g = 0, .b = 0, .a = 0 };
            line[1 + x * channels] = p.r -% above.r;
            line[2 + x * channels] = p.g -% above.g;
            line[3 + x * channels] = p.b -% above.b;
            if (channels == 4) line[4 + x * channels] = p.a -% above.a;
        }
    }
    const compressed = try deflate(gpa, raw, .zlib);
    defer gpa.free(compressed);
    try writeChunk(w, "IDAT", compressed);
    try writeChunk(w, "IEND", "");
}

fn deflate(
    gpa: Allocator,
    data: []const u8,
    container: flate.Container,
) (Writer.Error || Allocator.Error)![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const compressor = try gpa.create(flate.Compress);
    defer gpa.destroy(compressor);
    try out.ensureUnusedCapacity(64);
    compressor.* = try .init(&out.writer, window, container, .default);
    try compressor.writer.writeAll(data);
    try compressor.finish();
    return out.toOwnedSlice();
}

fn writeChunk(w: *Writer, kind: *const [4]u8, data: []const u8) Writer.Error!void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(data.len), .big);
    try w.writeAll(&length);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try w.writeAll(&sum);
}

/// What decoding can fail with.
pub const DecodeError = error{ InvalidImage, UnsupportedImage } || Allocator.Error;

/// The most pixels a decoder produces (all of a GIF's frames together): 8192 by 8192.
/// Larger images are `error.UnsupportedImage`, so a small file cannot claim gigabytes.
pub const max_pixels = 1 << 26;

/// Reads a PNG: 1, 2, 4, 8, and 16-bit grayscale, RGB, palette, and alpha; interlaced too.
pub fn readPng(gpa: Allocator, data: []const u8) DecodeError!Image {
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], png_signature)) return error.InvalidImage;
    var at: usize = 8;
    var width: usize = 0;
    var height: usize = 0;
    var depth: u8 = 0;
    var color_type: u8 = 0;
    var interlace: u8 = 0;
    var palette: [256]Rgba = @splat(.{ .r = 0, .g = 0, .b = 0 });
    var transparent: ?[3]u16 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    while (at + 12 <= data.len) {
        const len = std.mem.readInt(u32, data[at..][0..4], .big);
        const kind = data[at + 4 ..][0..4];
        if (len > data.len - at - 12) return error.InvalidImage;
        const body = data[at + 8 ..][0..len];
        at += 12 + len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len < 13) return error.InvalidImage;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            depth = body[8];
            color_type = body[9];
            interlace = body[12];
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            for (0..@min(len / 3, 256)) |i| palette[i] = .{
                .r = body[3 * i],
                .g = body[3 * i + 1],
                .b = body[3 * i + 2],
            };
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            if (color_type == 3) {
                for (body[0..@min(len, 256)], 0..) |alpha, i| palette[i].a = alpha;
            } else if (color_type == 0 and len >= 2) {
                const v = std.mem.readInt(u16, body[0..2], .big);
                transparent = .{ v, v, v };
            } else if (color_type == 2 and len >= 6) {
                transparent = .{
                    std.mem.readInt(u16, body[0..2], .big),
                    std.mem.readInt(u16, body[2..4], .big),
                    std.mem.readInt(u16, body[4..6], .big),
                };
            }
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    if (width == 0 or height == 0 or width > 1 << 15 or height > 1 << 15) return error.InvalidImage;
    if (width * height > max_pixels) return error.UnsupportedImage;
    const channels: usize = switch (color_type) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.InvalidImage,
    };
    switch (depth) {
        1, 2, 4, 8, 16 => {},
        else => return error.InvalidImage,
    }
    const bits_per_pixel = channels * depth;
    // Inflate.
    var input: std.Io.Reader = .fixed(idat.items);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var decompress: flate.Decompress = .init(&input, .zlib, window);
    // No more than the image's rows (and twice that for interlacing's passes) inflate.
    const row_bytes = 1 + (width * bits_per_pixel + 7) / 8;
    const raw = decompress.reader.allocRemaining(
        gpa,
        .limited(2 * height * row_bytes + 64),
    ) catch return error.InvalidImage;
    defer gpa.free(raw);
    var img: Image = try .init(gpa, width, height);
    errdefer img.deinit(gpa);
    const passes: []const [4]u8 = if (interlace == 1)
        &.{
            .{ 0, 0, 8, 8 },
            .{ 4, 0, 8, 8 },
            .{ 0, 4, 4, 8 },
            .{ 2, 0, 4, 4 },
            .{ 0, 2, 2, 4 },
            .{ 1, 0, 2, 2 },
            .{ 0, 1, 1, 2 },
        }
    else
        &.{.{ 0, 0, 1, 1 }};
    var offset: usize = 0;
    for (passes) |pass| {
        if (pass[0] >= width or pass[1] >= height) continue;
        const pw = (width - pass[0] + pass[2] - 1) / pass[2];
        const ph = (height - pass[1] + pass[3] - 1) / pass[3];
        const stride = (pw * bits_per_pixel + 7) / 8;
        const bpp = @max(1, bits_per_pixel / 8);
        const previous = try gpa.alloc(u8, stride);
        defer gpa.free(previous);
        @memset(previous, 0);
        for (0..ph) |py| {
            if (offset + 1 + stride > raw.len) return error.InvalidImage;
            const filter = raw[offset];
            const line = raw[offset + 1 ..][0..stride];
            offset += 1 + stride;
            try unfilter(filter, line, previous, bpp);
            @memcpy(previous, line);
            for (0..pw) |px| {
                const x = pass[0] + px * pass[2];
                const y = pass[1] + py * pass[3];
                img.at(x, y).* = pixelAt(line, px, depth, color_type, &palette, transparent);
            }
        }
    }
    return img;
}

fn unfilter(filter: u8, line: []u8, previous: []const u8, bpp: usize) DecodeError!void {
    for (line, 0..) |*byte, i| {
        const left: u8 = if (i >= bpp) line[i - bpp] else 0;
        const up = previous[i];
        const up_left: u8 = if (i >= bpp) previous[i - bpp] else 0;
        byte.* = switch (filter) {
            0 => byte.*,
            1 => byte.* +% left,
            2 => byte.* +% up,
            3 => byte.* +% @as(u8, @intCast((@as(u16, left) + up) / 2)),
            4 => byte.* +% paeth(left, up, up_left),
            else => return error.InvalidImage,
        };
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn sample(line: []const u8, index: usize, depth: u8) u16 {
    return switch (depth) {
        8 => line[index],
        16 => std.mem.readInt(u16, line[2 * index ..][0..2], .big),
        else => blk: {
            const bit = index * depth;
            const byte = line[bit / 8];
            const shift: u3 = @intCast(8 - depth - bit % 8);
            const mask: u8 = (@as(u8, 1) << @intCast(depth)) - 1;
            break :blk (byte >> shift) & mask;
        },
    };
}

fn to8(value: u16, depth: u8) u8 {
    return switch (depth) {
        16 => @intCast(value >> 8),
        8 => @intCast(value),
        else => @intCast(value * 255 / ((@as(u16, 1) << @intCast(depth)) - 1)),
    };
}

fn pixelAt(
    line: []const u8,
    x: usize,
    depth: u8,
    color_type: u8,
    palette: *const [256]Rgba,
    transparent: ?[3]u16,
) Rgba {
    switch (color_type) {
        3 => return palette[sample(line, x, depth) & 0xff],
        0 => {
            const v = sample(line, x, depth);
            const g = to8(v, depth);
            const a: u8 = if (transparent) |t| (if (t[0] == v) 0 else 255) else 255;
            return .{ .r = g, .g = g, .b = g, .a = a };
        },
        4 => {
            const g = to8(sample(line, 2 * x, depth), depth);
            return .{ .r = g, .g = g, .b = g, .a = to8(sample(line, 2 * x + 1, depth), depth) };
        },
        2 => {
            const r = sample(line, 3 * x, depth);
            const g = sample(line, 3 * x + 1, depth);
            const b = sample(line, 3 * x + 2, depth);
            const hidden = if (transparent) |t| t[0] == r and t[1] == g and t[2] == b else false;
            return .{
                .r = to8(r, depth),
                .g = to8(g, depth),
                .b = to8(b, depth),
                .a = if (hidden) 0 else 255,
            };
        },
        else => return .{
            .r = to8(sample(line, 4 * x, depth), depth),
            .g = to8(sample(line, 4 * x + 1, depth), depth),
            .b = to8(sample(line, 4 * x + 2, depth), depth),
            .a = to8(sample(line, 4 * x + 3, depth), depth),
        },
    }
}

// GIF.

/// Writes frames as an animated GIF that loops (unless `loop` is false). Frames are added
/// one at a time; each is compared with the one before it.
pub const GifEncoder = struct {
    gpa: Allocator,
    w: *Writer,
    width: usize,
    height: usize,
    previous: ?Image = null,
    /// Time added to the last frame while the next ones are the same.
    pending_delay: u32 = 0,
    pending: ?Image = null,

    pub fn init(
        gpa: Allocator,
        w: *Writer,
        width: usize,
        height: usize,
        loop: bool,
    ) Writer.Error!GifEncoder {
        try w.writeAll("GIF89a");
        try writeU16(w, @intCast(width));
        try writeU16(w, @intCast(height));
        // No global palette; background 0; aspect 0.
        try w.writeAll(&.{ 0x00, 0, 0 });
        if (loop) try w.writeAll("\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00");
        return .{ .gpa = gpa, .w = w, .width = width, .height = height };
    }

    /// Adds a frame shown for `delay_cs` hundredths of a second. A frame the same as the
    /// one before it only adds its time to that one.
    pub fn add(
        e: *GifEncoder,
        frame: *const Image,
        delay_cs: u32,
    ) (Writer.Error || Allocator.Error)!void {
        std.debug.assert(frame.width == e.width and frame.height == e.height);
        if (e.pending) |*p| {
            if (std.mem.eql(
                u8,
                std.mem.sliceAsBytes(p.pixels),
                std.mem.sliceAsBytes(frame.pixels),
            )) {
                e.pending_delay += delay_cs;
                return;
            }
            try e.emit();
        }
        e.pending = try frame.clone(e.gpa);
        e.pending_delay = delay_cs;
    }

    /// Writes the last frame and the trailer, and frees what is held.
    pub fn finish(e: *GifEncoder) (Writer.Error || Allocator.Error)!void {
        if (e.pending != null) try e.emit();
        if (e.previous) |*p| p.deinit(e.gpa);
        e.previous = null;
        try e.w.writeByte(0x3b);
    }

    fn emit(e: *GifEncoder) (Writer.Error || Allocator.Error)!void {
        var frame = e.pending.?;
        e.pending = null;
        defer {
            if (e.previous) |*p| p.deinit(e.gpa);
            e.previous = frame;
        }
        // The rectangle that changed.
        var x0: usize = 0;
        var y0: usize = 0;
        var x1: usize = e.width;
        var y1: usize = e.height;
        if (e.previous) |*prev| {
            x0 = e.width;
            y0 = e.height;
            x1 = 0;
            y1 = 0;
            for (0..e.height) |y| for (0..e.width) |x| {
                if (!prev.at(x, y).eql(frame.at(x, y).*)) {
                    x0 = @min(x0, x);
                    y0 = @min(y0, y);
                    x1 = @max(x1, x + 1);
                    y1 = @max(y1, y + 1);
                }
            };
            if (x1 == 0) {
                // Nothing changed after all (frames are merged before): a pixel suffices.
                x0 = 0;
                y0 = 0;
                x1 = 1;
                y1 = 1;
            }
        }
        const fw = x1 - x0;
        const fh = y1 - y0;
        // Colors: unchanged pixels become transparent (index 0 when there is a previous).
        const use_transparency = e.previous != null;
        var quantizer: Quantizer = .{ .gpa = e.gpa };
        defer quantizer.deinit();
        for (y0..y1) |y| for (x0..x1) |x| {
            const p = frame.at(x, y).*;
            if (use_transparency and e.previous.?.at(x, y).eql(p)) continue;
            try quantizer.add(opaque_(p));
        };
        const max_colors: usize = if (use_transparency) 255 else 256;
        try quantizer.build(max_colors);
        const offset: usize = @intFromBool(use_transparency);
        const palette_size = quantizer.palette.items.len + offset;
        var bits: u4 = 1;
        while ((@as(usize, 1) << bits) < palette_size) bits += 1;
        // Graphic control: delay, transparency, disposal "leave in place".
        const w = e.w;
        try w.writeAll(&.{ 0x21, 0xf9, 0x04, (1 << 2) | @as(u8, @intFromBool(use_transparency)) });
        try writeU16(w, @intCast(@min(e.pending_delay, 65535)));
        try w.writeAll(&.{ 0, 0 });
        // Image descriptor with a local palette.
        try w.writeByte(0x2c);
        try writeU16(w, @intCast(x0));
        try writeU16(w, @intCast(y0));
        try writeU16(w, @intCast(fw));
        try writeU16(w, @intCast(fh));
        try w.writeByte(0x80 | @as(u8, bits - 1));
        if (use_transparency) try w.writeAll(&.{ 0, 0, 0 });
        for (quantizer.palette.items) |c| try w.writeAll(&.{ c.r, c.g, c.b });
        for (palette_size..(@as(usize, 1) << bits)) |_| try w.writeAll(&.{ 0, 0, 0 });
        // Indices, LZW-coded.
        const indices = try e.gpa.alloc(u8, fw * fh);
        defer e.gpa.free(indices);
        for (y0..y1) |y| for (x0..x1) |x| {
            const p = frame.at(x, y).*;
            const slot = &indices[(y - y0) * fw + (x - x0)];
            if (use_transparency and e.previous.?.at(x, y).eql(p)) {
                slot.* = 0;
            } else {
                slot.* = @intCast(try quantizer.index(opaque_(p)) + offset);
            }
        };
        const min_code: u4 = @max(2, bits);
        try w.writeByte(min_code);
        try lzw(e.gpa, w, indices, min_code);
        try w.writeByte(0);
    }
};

fn opaque_(c: Rgba) Rgba {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 };
}

fn writeU16(w: *Writer, value: u16) Writer.Error!void {
    try w.writeInt(u16, value, .little);
}

/// Colors to a palette: the colors themselves when few enough, else median cut.
const Quantizer = struct {
    gpa: Allocator,
    counts: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    palette: std.ArrayList(Rgba) = .empty,
    lookup: std.AutoHashMapUnmanaged(u32, u8) = .empty,

    fn deinit(q: *Quantizer) void {
        q.counts.deinit(q.gpa);
        q.palette.deinit(q.gpa);
        q.lookup.deinit(q.gpa);
    }

    fn add(q: *Quantizer, c: Rgba) Allocator.Error!void {
        const got = try q.counts.getOrPut(q.gpa, c.key());
        if (!got.found_existing) got.value_ptr.* = 0;
        got.value_ptr.* += 1;
    }

    const Entry = struct { color: Rgba, count: u32 };

    fn build(q: *Quantizer, max: usize) Allocator.Error!void {
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(q.gpa);
        var it = q.counts.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            try entries.append(q.gpa, .{
                .color = .{
                    .r = @truncate(k >> 24),
                    .g = @truncate(k >> 16),
                    .b = @truncate(k >> 8),
                },
                .count = kv.value_ptr.*,
            });
        }
        if (entries.items.len == 0) {
            try q.palette.append(q.gpa, .{ .r = 0, .g = 0, .b = 0 });
            return;
        }
        if (entries.items.len <= max) {
            for (entries.items, 0..) |entry, i| {
                try q.palette.append(q.gpa, entry.color);
                try q.lookup.put(q.gpa, entry.color.key(), @intCast(i));
            }
            return;
        }
        // Median cut: split the box with the widest channel range at its weighted median,
        // until there are `max` boxes; each box's color is its weighted mean.
        var boxes: std.ArrayList([]Entry) = .empty;
        defer boxes.deinit(q.gpa);
        try boxes.append(q.gpa, entries.items);
        while (boxes.items.len < max) {
            var best: ?usize = null;
            var best_range: u32 = 0;
            for (boxes.items, 0..) |box, i| {
                if (box.len < 2) continue;
                const r = rangeOf(box);
                const score = @as(u32, r.range) * @as(u32, @intCast(@min(box.len, 1 << 16)));
                if (best == null or score > best_range) {
                    best = i;
                    best_range = score;
                }
            }
            const i = best orelse break;
            const box = boxes.items[i];
            const channel = rangeOf(box).channel;
            std.mem.sort(Entry, box, channel, struct {
                fn less(ch: u2, a: Entry, b: Entry) bool {
                    return channelOf(a.color, ch) < channelOf(b.color, ch);
                }
            }.less);
            var total: u64 = 0;
            for (box) |e| total += e.count;
            var running: u64 = 0;
            var split: usize = 1;
            for (box, 0..) |e, k| {
                running += e.count;
                if (running * 2 >= total) {
                    split = @max(1, @min(k + 1, box.len - 1));
                    break;
                }
            }
            boxes.items[i] = box[0..split];
            try boxes.append(q.gpa, box[split..]);
        }
        for (boxes.items) |box| {
            var r: u64 = 0;
            var g: u64 = 0;
            var b: u64 = 0;
            var n: u64 = 0;
            for (box) |e| {
                r += @as(u64, e.color.r) * e.count;
                g += @as(u64, e.color.g) * e.count;
                b += @as(u64, e.color.b) * e.count;
                n += e.count;
            }
            try q.palette.append(q.gpa, .{
                .r = @intCast(r / n),
                .g = @intCast(g / n),
                .b = @intCast(b / n),
            });
        }
    }

    fn rangeOf(box: []const Entry) struct { channel: u2, range: u8 } {
        var lo: [3]u8 = .{ 255, 255, 255 };
        var hi: [3]u8 = .{ 0, 0, 0 };
        for (box) |e| for (0..3) |ch| {
            const v = channelOf(e.color, @intCast(ch));
            lo[ch] = @min(lo[ch], v);
            hi[ch] = @max(hi[ch], v);
        };
        var channel: u2 = 0;
        for (1..3) |ch| if (hi[ch] - lo[ch] > hi[channel] - lo[channel]) {
            channel = @intCast(ch);
        };
        return .{ .channel = channel, .range = hi[channel] - lo[channel] };
    }

    fn channelOf(c: Rgba, ch: u2) u8 {
        return switch (ch) {
            0 => c.r,
            1 => c.g,
            else => c.b,
        };
    }

    /// The palette index nearest `c`.
    fn index(q: *Quantizer, c: Rgba) Allocator.Error!usize {
        const got = try q.lookup.getOrPut(q.gpa, c.key());
        if (got.found_existing) return got.value_ptr.*;
        var best: usize = 0;
        var best_distance: u32 = std.math.maxInt(u32);
        for (q.palette.items, 0..) |p, i| {
            const dr = @as(i32, p.r) - c.r;
            const dg = @as(i32, p.g) - c.g;
            const db = @as(i32, p.b) - c.b;
            const d: u32 = @intCast(2 * dr * dr + 4 * dg * dg + 3 * db * db);
            if (d < best_distance) {
                best = i;
                best_distance = d;
            }
        }
        got.value_ptr.* = @intCast(best);
        return best;
    }
};

/// GIF's LZW: variable-width codes from `min_code + 1` bits, a clear code when the table
/// is full, packed least significant bit first into sub-blocks of up to 255 bytes.
fn lzw(
    gpa: Allocator,
    w: *Writer,
    data: []const u8,
    min_code: u4,
) (Writer.Error || Allocator.Error)!void {
    const clear: u16 = @as(u16, 1) << min_code;
    const end = clear + 1;
    var table: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    defer table.deinit(gpa);
    var bits: BitPacker = .{ .w = w };
    var width: u5 = @as(u5, min_code) + 1;
    var next: u16 = end + 1;
    try bits.put(clear, width);
    if (data.len == 0) {
        try bits.put(end, width);
        return bits.finish();
    }
    var prefix: u16 = data[0];
    for (data[1..]) |byte| {
        const key = @as(u32, prefix) << 8 | byte;
        if (table.get(key)) |code| {
            prefix = code;
            continue;
        }
        try bits.put(prefix, width);
        if (next < 4096) {
            try table.put(gpa, key, next);
            if (next == (@as(u16, 1) << @intCast(width)) and width < 12) width += 1;
            next += 1;
        } else {
            try bits.put(clear, width);
            table.clearRetainingCapacity();
            width = @as(u5, min_code) + 1;
            next = end + 1;
        }
        prefix = byte;
    }
    try bits.put(prefix, width);
    try bits.put(end, width);
    try bits.finish();
}

const BitPacker = struct {
    w: *Writer,
    buffer: u32 = 0,
    count: u5 = 0,
    block: [255]u8 = undefined,
    block_len: u8 = 0,

    fn put(b: *BitPacker, code: u16, width: u5) Writer.Error!void {
        b.buffer |= @as(u32, code) << b.count;
        b.count += width;
        while (b.count >= 8) {
            try b.byte(@truncate(b.buffer));
            b.buffer >>= 8;
            b.count -= 8;
        }
    }

    fn byte(b: *BitPacker, value: u8) Writer.Error!void {
        b.block[b.block_len] = value;
        b.block_len += 1;
        if (b.block_len == 255) try b.flushBlock();
    }

    fn flushBlock(b: *BitPacker) Writer.Error!void {
        if (b.block_len == 0) return;
        try b.w.writeByte(b.block_len);
        try b.w.writeAll(b.block[0..b.block_len]);
        b.block_len = 0;
    }

    fn finish(b: *BitPacker) Writer.Error!void {
        if (b.count > 0) try b.byte(@truncate(b.buffer));
        b.count = 0;
        try b.flushBlock();
    }
};

/// Reads a GIF's frames, composited, for tests and for showing GIFs in the terminal.
pub fn readGif(gpa: Allocator, data: []const u8) DecodeError![]Image {
    return gifFrames(gpa, data, std.math.maxInt(usize));
}

/// A GIF's first `limit` frames.
fn gifFrames(gpa: Allocator, data: []const u8, limit: usize) DecodeError![]Image {
    if (data.len < 13 or !std.mem.eql(u8, data[0..3], "GIF")) return error.InvalidImage;
    const width = std.mem.readInt(u16, data[6..8], .little);
    const height = std.mem.readInt(u16, data[8..10], .little);
    const packed_global = data[10];
    var at: usize = 13;
    var global: [256]Rgba = @splat(.{ .r = 0, .g = 0, .b = 0 });
    if (packed_global & 0x80 != 0) {
        const n = @as(usize, 2) << @intCast(packed_global & 7);
        if (at + 3 * n > data.len) return error.InvalidImage;
        for (0..n) |i| global[i] = .{
            .r = data[at + 3 * i],
            .g = data[at + 3 * i + 1],
            .b = data[at + 3 * i + 2],
        };
        at += 3 * n;
    }
    var frames: std.ArrayList(Image) = .empty;
    errdefer {
        for (frames.items) |*f| f.deinit(gpa);
        frames.deinit(gpa);
    }
    if (@as(usize, width) * height > max_pixels) return error.UnsupportedImage;
    var canvas: Image = try .init(gpa, width, height);
    defer canvas.deinit(gpa);
    // Each frame's copy of the canvas, or its own pixels if more (off the screen).
    var budget: usize = 0;
    // From a graphic control extension, for the frame after it only.
    var transparent: ?u8 = null;
    var disposal: u8 = 0;
    // Cut short or followed by junk, the frames before are kept, as browsers keep them.
    const malformed = blocks: while (at < data.len) {
        switch (data[at]) {
            0x3b => break :blocks false,
            0x21 => {
                if (at + 2 > data.len) break :blocks true;
                const label = data[at + 1];
                at += 2;
                if (label == 0xf9 and at + 5 <= data.len and data[at] == 4) {
                    transparent = if (data[at + 1] & 1 != 0) data[at + 4] else null;
                    disposal = data[at + 1] >> 2 & 7;
                }
                while (at < data.len and data[at] != 0) at += 1 + @as(usize, data[at]);
                at += 1;
            },
            0x2c => {
                if (at + 10 > data.len) break :blocks true;
                const fx = std.mem.readInt(u16, data[at + 1 ..][0..2], .little);
                const fy = std.mem.readInt(u16, data[at + 3 ..][0..2], .little);
                const fw = std.mem.readInt(u16, data[at + 5 ..][0..2], .little);
                const fh = std.mem.readInt(u16, data[at + 7 ..][0..2], .little);
                const flags = data[at + 9];
                at += 10;
                if (@as(usize, fw) * fh > max_pixels) return error.UnsupportedImage;
                // Frames past `max_pixels` in all are dropped.
                budget += @max(canvas.pixels.len, @as(usize, fw) * fh);
                if (budget > max_pixels) break :blocks false;
                var palette = global;
                if (flags & 0x80 != 0) {
                    const n = @as(usize, 2) << @intCast(flags & 7);
                    if (at + 3 * n > data.len) break :blocks true;
                    for (0..n) |i| palette[i] = .{
                        .r = data[at + 3 * i],
                        .g = data[at + 3 * i + 1],
                        .b = data[at + 3 * i + 2],
                    };
                    at += 3 * n;
                }
                if (at >= data.len) break :blocks true;
                // At most 8 (codes are bytes); larger overflowed the code table. Below the
                // spec's 2, 0 and 1 are read as giflib and Chrome's Wuffs read them.
                if (data[at] > 8) break :blocks true;
                const min_code: u4 = @intCast(data[at]);
                at += 1;
                var stream: std.ArrayList(u8) = .empty;
                defer stream.deinit(gpa);
                while (at < data.len and data[at] != 0) {
                    const n: usize = data[at];
                    if (at + 1 + n > data.len) break :blocks true;
                    try stream.appendSlice(gpa, data[at + 1 ..][0..n]);
                    at += 1 + n;
                }
                at += 1;
                const indices = unlzw(gpa, stream.items, min_code, @as(usize, fw) * fh) catch |err|
                    switch (err) {
                        error.InvalidImage => break :blocks true,
                        else => |e| return e,
                    };
                defer gpa.free(indices);
                var before: ?Image = if (disposal == 3) try canvas.clone(gpa) else null;
                defer if (before) |*b| b.deinit(gpa);
                // Interlaced, the rows come every 8th from 0, every 8th from 4, every 4th
                // from 2, then every 2nd from 1.
                const passes: []const [2]u8 = if (flags & 0x40 != 0)
                    &.{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } }
                else
                    &.{.{ 0, 1 }};
                var row: usize = 0;
                for (passes) |pass| {
                    var y: usize = pass[0];
                    while (y < fh) : (y += pass[1]) {
                        for (0..fw) |x| {
                            const i = indices[row * fw + x];
                            if (transparent != null and i == transparent.?) continue;
                            if (fx + x < width and fy + y < height) {
                                canvas.at(fx + x, fy + y).* = palette[i];
                            }
                        }
                        row += 1;
                    }
                }
                try frames.append(gpa, try canvas.clone(gpa));
                // Disposed of: cleared to transparent (as browsers do), or put back.
                if (disposal == 2)
                    canvas.fillRect(fx, fy, fw, fh, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
                if (before) |b| @memcpy(canvas.pixels, b.pixels);
                transparent = null;
                disposal = 0;
                if (frames.items.len == limit) break :blocks false;
            },
            else => break :blocks true,
        }
    } else false;
    if (malformed and frames.items.len == 0) return error.InvalidImage;
    return frames.toOwnedSlice(gpa);
}

fn unlzw(gpa: Allocator, stream: []const u8, min_code: u4, count: usize) DecodeError![]u8 {
    const out = try gpa.alloc(u8, count);
    errdefer gpa.free(out);
    @memset(out, 0);
    const clear: u16 = @as(u16, 1) << min_code;
    const end = clear + 1;
    var prefixes: [4096]u16 = undefined;
    var suffixes: [4096]u8 = undefined;
    var lengths: [4096]u16 = undefined;
    for (0..clear) |i| {
        suffixes[i] = @intCast(i);
        lengths[i] = 1;
        prefixes[i] = 0;
    }
    var width: u5 = @as(u5, min_code) + 1;
    var next: u16 = end + 1;
    var previous: ?u16 = null;
    var bit: usize = 0;
    var written: usize = 0;
    while (bit + width <= stream.len * 8 and written < count) {
        var code: u16 = 0;
        for (0..width) |k| {
            const b = bit + k;
            if (stream[b / 8] >> @intCast(b % 8) & 1 != 0) code |= @as(u16, 1) << @intCast(k);
        }
        bit += width;
        if (code == clear) {
            width = @as(u5, min_code) + 1;
            next = end + 1;
            previous = null;
            continue;
        }
        if (code == end) break;
        var entry = code;
        var first_of: u8 = 0;
        if (code >= next) {
            // Only the code about to be defined may be used before it is.
            if (code > next) return error.InvalidImage;
            const prev = previous orelse return error.InvalidImage;
            var c = prev;
            while (lengths[c] > 1) c = prefixes[c];
            first_of = suffixes[c];
            entry = prev;
        }
        // Write the string for `entry` (and the extra byte for a code not yet known).
        const len = lengths[entry];
        if (written + len > count) break;
        var c = entry;
        var k: usize = len;
        while (k > 0) {
            k -= 1;
            out[written + k] = suffixes[c];
            c = prefixes[c];
        }
        written += len;
        if (code >= next and written < count) {
            out[written] = first_of;
            written += 1;
        }
        if (previous) |prev| if (next < 4096) {
            prefixes[next] = prev;
            suffixes[next] = out[written - (if (code >= next) len + 1 else len)];
            lengths[next] = lengths[prev] + 1;
            next += 1;
        };
        // Wider once the next code needs it: after a clear's first code too, which only the
        // minimum code sizes 0 and 1 need.
        if (next >= @as(u16, 1) << @intCast(width) and width < 12) width += 1;
        previous = code;
    }
    return out;
}

/// Reads any image this module reads, told apart by its first bytes: PNG, JPEG, WebP, or
/// GIF (of an animation, the first frame).
pub fn decode(gpa: Allocator, data: []const u8) DecodeError!Image {
    if (std.mem.startsWith(u8, data, "GIF8")) {
        const frames = try gifFrames(gpa, data, 1);
        defer gpa.free(frames);
        if (frames.len == 0) return error.InvalidImage;
        return frames[0];
    }
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return readJpeg(gpa, data);
    if (webp.is(data)) return webp.read(gpa, data);
    return readPng(gpa, data);
}

/// Reads a WebP: lossy and lossless, with alpha, and the first frame of an animation, on its
/// canvas. The pixels are those libwebp gives.
pub const readWebp = webp.read;

/// Reads a JPEG: baseline, extended, and progressive DCT, 8 bits a sample or 12 (rounded to
/// 8); lossless, 2 to 16 bits a sample (the top 8 kept); hierarchical, of 8 bits or 12, every
/// frame with all its components; coded with Huffman's codes or arithmetically; grayscale,
/// YCbCr, RGB, and Adobe CMYK and YCCK; any sampling factors; restart intervals; turned as its
/// EXIF orientation says. A hierarchical one cut short is as small as the last frame it has.
pub fn readJpeg(gpa: Allocator, data: []const u8) DecodeError!Image {
    if (data.len < 4 or data[0] != 0xff or data[1] != 0xd8) return error.InvalidImage;
    var jpeg: Jpeg = .{ .gpa = gpa, .data = data };
    defer jpeg.deinit();
    try jpeg.read();
    return jpeg.output();
}

/// Where each coefficient of a block, in the order coded (zigzag), goes in the block.
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const Huffman = struct {
    /// For codes of at most 8 bits, by the next 8 bits: the length << 8 | the symbol;
    /// 0 when the code is longer.
    fast: [256]u16 = @splat(0),
    /// By length: the last code, the first, and the index of the first's symbol.
    max_code: [17]i32 = @splat(-1),
    min_code: [17]i32 = @splat(0),
    first: [17]u16 = @splat(0),
    symbols: [256]u8 = undefined,
    defined: bool = false,

    fn init(counts: *const [16]u8, symbols: []const u8) DecodeError!Huffman {
        var h: Huffman = .{ .defined = true };
        @memcpy(h.symbols[0..symbols.len], symbols);
        var code: u32 = 0;
        var k: u16 = 0;
        for (counts, 1..) |count, len| {
            h.first[len] = k;
            h.min_code[len] = @intCast(code);
            code += count;
            k += count;
            if (code > @as(u32, 1) << @intCast(len)) return error.InvalidImage;
            if (count > 0) h.max_code[len] = @intCast(code - 1);
            if (len <= 8) for (0..count) |i| {
                const c = (code - count + i) << @intCast(8 - len);
                const value: u16 = @intCast(len << 8 | symbols[k - count + i]);
                @memset(h.fast[c..][0 .. @as(usize, 1) << @intCast(8 - len)], value);
            };
            code <<= 1;
        }
        return h;
    }
};

/// The entropy-coded bits of a scan: 0xff 0x00 is 0xff, and a marker ends them (the bits
/// after it read as zeros).
const Bits = struct {
    data: []const u8,
    at: usize,
    /// The next bits, from the top.
    buffer: u64 = 0,
    count: u7 = 0,
    marker: bool = false,
    /// The zeros put in after the data: more than `count` once one of them was taken.
    padding: usize = 0,

    fn fill(b: *Bits) void {
        while (b.count <= 56) {
            b.buffer |= @as(u64, b.byte()) << @intCast(56 - b.count);
            b.count += 8;
        }
    }

    /// The next byte of the data, which `qm` takes them by.
    pub fn byte(b: *Bits) u8 {
        if (!b.marker and b.at < b.data.len) {
            const value = b.data[b.at];
            if (value != 0xff) {
                b.at += 1;
                return value;
            }
            if (b.at + 1 < b.data.len and b.data[b.at + 1] == 0) {
                b.at += 2;
                return value;
            }
            b.marker = true;
        }
        b.padding += 8;
        return 0;
    }

    /// Whether bits past the data were taken: the scan (or restart interval) ran out.
    fn exhausted(b: *const Bits) bool {
        return b.padding > b.count;
    }

    fn take(b: *Bits, n: u5) u16 {
        if (n == 0) return 0;
        b.fill();
        const v: u16 = @intCast(b.buffer >> @intCast(64 - @as(u7, n)));
        b.buffer <<= n;
        b.count -= n;
        return v;
    }

    /// `n` bits as a signed value (JPEG's EXTEND).
    fn signed(b: *Bits, n: u5) i32 {
        if (n == 0) return 0;
        const v: i32 = b.take(n);
        return if (v < @as(i32, 1) << (n - 1)) v - (@as(i32, 1) << n) + 1 else v;
    }

    fn symbol(b: *Bits, h: *const Huffman) DecodeError!u8 {
        b.fill();
        const fast = h.fast[@intCast(b.buffer >> 56)];
        if (fast != 0) {
            b.buffer <<= @intCast(fast >> 8);
            b.count -= @intCast(fast >> 8);
            return @truncate(fast);
        }
        for (9..17) |len| {
            const code: i32 = @intCast(b.buffer >> @intCast(64 - len));
            if (code <= h.max_code[len] and code >= h.min_code[len]) {
                b.buffer <<= @intCast(len);
                b.count -= @intCast(len);
                return h.symbols[@intCast(h.first[len] + code - h.min_code[len])];
            }
        }
        return error.InvalidImage;
    }

    /// Skips the restart marker that ends an interval, and starts the bits after it.
    fn restart(b: *Bits) void {
        b.buffer = 0;
        b.count = 0;
        b.marker = false;
        b.padding = 0;
        while (b.at + 1 < b.data.len) : (b.at += 1) {
            if (b.data[b.at] != 0xff or b.data[b.at + 1] == 0 or b.data[b.at + 1] == 0xff)
                continue;
            if (b.data[b.at + 1] >= 0xd0 and b.data[b.at + 1] <= 0xd7) b.at += 2;
            return;
        }
    }
};

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    quant: u8,
    /// Samples across and down that cover the image.
    width: usize = 0,
    height: usize = 0,
    /// Blocks across and down, every MCU's included.
    blocks_w: usize = 0,
    blocks_h: usize = 0,
    /// A block's coefficients after another's; of a lossless image, the samples (`u16`), a
    /// row of `blocks_w * 8` after another.
    coefs: []i16 = &.{},
    /// Of a hierarchical image, the samples from the frames before, as a lossless one's.
    base: []i16 = &.{},
    /// Its quantization table when its first scan came.
    table: [64]u16 = @splat(0),
    dc: i32 = 0,
    /// What its last DC difference was like, for arithmetic coding.
    context: u8 = 0,
    /// How far down a lossless scan's samples were shifted.
    shift: u4 = 0,
    /// Whether a scan had it already, of which a lossless image has but one.
    coded: bool = false,
    dc_table: u8 = 0,
    ac_table: u8 = 0,

    fn block(c: *const Component, bx: usize, by: usize) *[64]i16 {
        return c.coefs[(by * c.blocks_w + bx) * 64 ..][0..64];
    }

    /// Makes the samples of the frame before, `c`, those the next frame of `to` adds to: with
    /// `expand`, those between two are halfway (T.81, J.1.1.2).
    fn expandTo(c: *const Component, to: *Component, expand: [2]u1) DecodeError!void {
        if (to.width > c.width << expand[0] or to.height > c.height << expand[1])
            return error.InvalidImage;
        for (0..to.height) |y| {
            const top = y >> expand[1];
            const upper = c.base[top * c.blocks_w * 8 ..];
            const lower = c.base[@min(top + (y & expand[1]), c.height - 1) * c.blocks_w * 8 ..];
            for (to.base[y * to.blocks_w * 8 ..][0..to.width], 0..) |*out, x| {
                const left = x >> expand[0];
                const right = @min(left + (x & expand[0]), c.width - 1);
                const above = (@as(i32, upper[left]) + upper[right]) >> 1;
                const below = (@as(i32, lower[left]) + lower[right]) >> 1;
                out.* = @intCast((above + below) >> 1);
            }
        }
    }
};

const Jpeg = struct {
    gpa: Allocator,
    data: []const u8,
    quant: [4][64]u16 = undefined,
    quant_set: [4]bool = @splat(false),
    dc: [4]Huffman = @splat(.{}),
    ac: [4]Huffman = @splat(.{}),
    components: [4]Component = @splat(.{ .id = 0, .h = 1, .v = 1, .quant = 0 }),
    count: usize = 0,
    width: usize = 0,
    height: usize = 0,
    h_max: u8 = 1,
    v_max: u8 = 1,
    mcus_x: usize = 0,
    mcus_y: usize = 0,
    progressive: bool = false,
    lossless: bool = false,
    arithmetic: bool = false,
    /// Whether the image is made of frames, each after the first the `differential` from the
    /// one before, which may be `expand`ed to twice its size: across, down.
    hierarchical: bool = false,
    differential: bool = false,
    expand: [2]u1 = .{ 0, 0 },
    /// Of all frames.
    pixels: usize = 0,
    qm: qm.Decoder = .{},
    conditioning: qm.Decoder.Conditioning = .{},
    /// Blocks decoded arithmetically from the zeros after a scan's data.
    padded: usize = 0,
    /// Bits a sample.
    precision: u8 = 8,
    restart_interval: usize = 0,
    eobrun: u32 = 0,
    scans: usize = 0,
    adobe: ?u8 = null,
    orientation: u8 = 1,

    fn deinit(j: *Jpeg) void {
        for (j.components[0..j.count]) |c| {
            j.gpa.free(c.coefs);
            j.gpa.free(c.base);
        }
    }

    const Segment = struct { marker: u8, body: []const u8 };

    /// The next marker segment from `at` on, which it moves past it; null at the end.
    fn segment(j: *const Jpeg, at: *usize) DecodeError!?Segment {
        const data = j.data;
        while (true) {
            while (at.* < data.len and data[at.*] != 0xff) at.* += 1;
            while (at.* < data.len and data[at.*] == 0xff) at.* += 1;
            if (at.* >= data.len) return null;
            const marker = data[at.*];
            at.* += 1;
            switch (marker) {
                0xd9 => return null,
                0x01, 0xd0...0xd8 => continue,
                else => {},
            }
            if (at.* + 2 > data.len) return error.InvalidImage;
            const len = std.mem.readInt(u16, data[at.*..][0..2], .big);
            if (len < 2 or at.* + len > data.len) return error.InvalidImage;
            defer at.* += len;
            return .{ .marker = marker, .body = data[at.* + 2 .. at.* + len] };
        }
    }

    fn read(j: *Jpeg) DecodeError!void {
        var at: usize = 2;
        while (try j.segment(&at)) |next| {
            const body = next.body;
            switch (next.marker) {
                0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => {
                    try j.frame(body, next.marker, at);
                },
                0xc4 => try j.huffman(body),
                0xcc => try j.condition(body),
                0xdb => try j.quantization(body),
                0xdd => {
                    if (body.len < 2) return error.InvalidImage;
                    j.restart_interval = std.mem.readInt(u16, body[0..2], .big);
                },
                0xda => at = try j.scan(body, at),
                0xde => if (j.count == 0) {
                    j.hierarchical = true;
                },
                0xdf => {
                    if (body.len < 1) return error.InvalidImage;
                    j.expand = .{ @truncate(body[0] >> 4), @truncate(body[0]) };
                },
                0xe1 => j.exif(body),
                0xee => if (body.len >= 12 and std.mem.startsWith(u8, body, "Adobe")) {
                    j.adobe = body[11];
                },
                else => {},
            }
        }
        if (j.scans == 0) return error.InvalidImage;
    }

    /// The height a DNL segment gives, right after the first scan (T.81, B.2.5) of the frame
    /// whose header ends at `start`.
    fn lines(j: *const Jpeg, start: usize) DecodeError!u16 {
        var at = start;
        while (try j.segment(&at)) |header| {
            if (header.marker != 0xda) continue;
            at = j.scanEnd(at);
            const next = try j.segment(&at) orelse break;
            if (next.marker != 0xdc or next.body.len < 2) break;
            return std.mem.readInt(u16, next.body[0..2], .big);
        }
        return error.InvalidImage;
    }

    /// `at` is where the segments after the header begin.
    fn frame(j: *Jpeg, body: []const u8, marker: u8, at: usize) DecodeError!void {
        const differential = marker & 4 != 0;
        if (body.len < 6 or differential != (j.count != 0) or differential and !j.hierarchical)
            return error.InvalidImage;
        if (differential) {
            // So there are no more frames than scans, which are counted.
            for (j.components[0..j.count]) |c| if (!c.coded) return error.InvalidImage;
            j.reconstruct();
        }
        j.differential = differential;
        j.precision = body[0];
        j.progressive = marker & 3 == 2;
        j.arithmetic = marker & 8 != 0;
        j.lossless = marker & 3 == 3;
        if (if (j.lossless and !j.hierarchical)
            j.precision < 2 or j.precision > 16
        else
            j.precision != 8 and j.precision != 12) return error.UnsupportedImage;
        j.height = std.mem.readInt(u16, body[1..3], .big);
        j.width = std.mem.readInt(u16, body[3..5], .big);
        if (j.height == 0) j.height = try j.lines(at);
        if (j.width == 0 or j.height == 0 or j.width > 1 << 15 or j.height > 1 << 15)
            return error.InvalidImage;
        const count = body[5];
        if (count == 2 or count > 4) return error.UnsupportedImage;
        if (count == 0 or body.len < 6 + 3 * @as(usize, count)) return error.InvalidImage;
        if (differential and count != j.count) return error.UnsupportedImage;
        j.h_max = 1;
        j.v_max = 1;
        var components: [4]Component = undefined;
        for (components[0..count], 0..) |*c, i| {
            const spec = body[6 + 3 * i ..][0..3];
            c.* = .{ .id = spec[0], .h = spec[1] >> 4, .v = spec[1] & 15, .quant = spec[2] };
            if (c.h == 0 or c.h > 4 or c.v == 0 or c.v > 4 or c.quant > 3)
                return error.InvalidImage;
            j.h_max = @max(j.h_max, c.h);
            j.v_max = @max(j.v_max, c.v);
        }
        j.mcus_x = (j.width + 8 * @as(usize, j.h_max) - 1) / (8 * @as(usize, j.h_max));
        j.mcus_y = (j.height + 8 * @as(usize, j.v_max) - 1) / (8 * @as(usize, j.v_max));
        // Each block, or lossless sample, takes at least a bit: a file too short for its size
        // is not one.
        var least: usize = 0;
        for (components[0..count]) |*c| {
            c.width = (j.width * c.h + j.h_max - 1) / j.h_max;
            c.height = (j.height * c.v + j.v_max - 1) / j.v_max;
            least += if (j.lossless)
                c.width * c.height
            else
                blocks(c.width) * blocks(c.height);
        }
        // But arithmetically, a picture of one color takes none.
        if (!j.arithmetic and j.data.len * 8 < least) return error.InvalidImage;
        j.pixels += j.width * j.height;
        if (j.pixels > max_pixels) return error.UnsupportedImage;
        j.padded = 0;
        for (components[0..count], j.components[0..count]) |from, *c| {
            const before = c.*;
            defer j.gpa.free(before.base);
            c.* = from;
            if (!differential) j.count += 1;
            c.blocks_w = j.mcus_x * c.h;
            c.blocks_h = j.mcus_y * c.v;
            c.coefs = try j.gpa.alloc(i16, c.blocks_w * c.blocks_h * 64);
            @memset(c.coefs, 0);
            if (!j.hierarchical) continue;
            c.base = try j.gpa.alloc(i16, c.coefs.len);
            @memset(c.base, 0);
            if (!differential) continue;
            if (before.id != c.id) return error.UnsupportedImage;
            try before.expandTo(c, j.expand);
        }
        j.expand = .{ 0, 0 };
    }

    /// Of a hierarchical image, adds the frame just decoded to the ones before.
    fn reconstruct(j: *Jpeg) void {
        const middle = @as(u16, 1) << @intCast(j.precision - 1);
        const level: f32 = if (j.differential) 0 else @floatFromInt(middle);
        for (j.components[0..j.count]) |*c| {
            if (j.lossless) {
                for (c.base, c.coefs) |*sum, v| sum.* +%= v << c.shift;
            } else for (0..c.blocks_h) |by| for (0..c.blocks_w) |bx| {
                for (idct(c.block(bx, by), &c.table, 1, level), 0..) |line, y| {
                    const out = c.base[((by * 8 + y) * c.blocks_w + bx) * 8 ..][0..8];
                    for (out, @as([8]f32, line)) |*sum, v|
                        sum.* +%= @intFromFloat(std.math.clamp(@round(v), -32768, 32767));
                }
            };
            j.gpa.free(c.coefs);
            c.coefs = &.{};
        }
    }

    /// The blocks that `n` samples in a row or column take.
    fn blocks(n: usize) usize {
        return (n + 7) / 8;
    }

    fn huffman(j: *Jpeg, body: []const u8) DecodeError!void {
        var rest = body;
        while (rest.len > 0) {
            if (rest.len < 17) return error.InvalidImage;
            const class = rest[0] >> 4;
            const index = rest[0] & 15;
            if (class > 1 or index > 3) return error.InvalidImage;
            const counts = rest[1..17];
            var total: usize = 0;
            for (counts) |n| total += n;
            if (total > 256 or rest.len < 17 + total) return error.InvalidImage;
            const table: Huffman = try .init(counts, rest[17..][0..total]);
            if (class == 0) j.dc[index] = table else j.ac[index] = table;
            rest = rest[17 + total ..];
        }
    }

    /// A DAC segment: what arithmetic coding's contexts go by.
    fn condition(j: *Jpeg, body: []const u8) DecodeError!void {
        var rest = body;
        while (rest.len > 0) : (rest = rest[2..]) {
            if (rest.len < 2) return error.InvalidImage;
            const index = rest[0] & 15;
            if (index > 3) return error.InvalidImage;
            const value = rest[1];
            switch (rest[0] >> 4) {
                0 => {
                    if (value & 15 > value >> 4) return error.InvalidImage;
                    j.conditioning.lower[index] = @intCast(value & 15);
                    j.conditioning.upper[index] = @intCast(value >> 4);
                },
                1 => j.conditioning.kx[index] = value,
                else => return error.InvalidImage,
            }
        }
    }

    fn quantization(j: *Jpeg, body: []const u8) DecodeError!void {
        var rest = body;
        while (rest.len > 0) {
            const wide = rest[0] >> 4 != 0;
            const index = rest[0] & 15;
            const size: usize = if (wide) 128 else 64;
            // Precision 0 is 8 bits, 1 is 16; the rest are not JPEG's.
            if (rest[0] >> 4 > 1 or index > 3 or rest.len < 1 + size) return error.InvalidImage;
            for (0..64) |k| j.quant[index][zigzag[k]] = if (wide)
                std.mem.readInt(u16, rest[1 + 2 * k ..][0..2], .big)
            else
                rest[1 + k];
            j.quant_set[index] = true;
            rest = rest[1 + size ..];
        }
    }

    /// The orientation tag of an APP1 Exif segment's first directory.
    fn exif(j: *Jpeg, body: []const u8) void {
        if (body.len < 14 or !std.mem.startsWith(u8, body, "Exif\x00\x00")) return;
        const tiff = body[6..];
        const endian: std.builtin.Endian = switch (tiff[0]) {
            'I' => .little,
            'M' => .big,
            else => return,
        };
        const ifd = std.mem.readInt(u32, tiff[4..8], endian);
        if (ifd > tiff.len or tiff.len - ifd < 2) return;
        const entries = std.mem.readInt(u16, tiff[ifd..][0..2], endian);
        for (0..entries) |i| {
            const at = ifd + 2 + 12 * i;
            if (at + 12 > tiff.len) return;
            if (std.mem.readInt(u16, tiff[at..][0..2], endian) != 0x0112) continue;
            const value = std.mem.readInt(u16, tiff[at + 8 ..][0..2], endian);
            if (value >= 1 and value <= 8) j.orientation = @intCast(value);
            return;
        }
    }

    /// Decodes a scan's coefficients; returns where its entropy-coded data ends.
    fn scan(j: *Jpeg, body: []const u8, start: usize) DecodeError!usize {
        if (j.count == 0 or body.len < 1) return error.InvalidImage;
        const n = body[0];
        if (n == 0 or n > 4 or body.len < 4 + 2 * @as(usize, n)) return error.InvalidImage;
        var in_scan: [4]*Component = undefined;
        for (in_scan[0..n], 0..) |*slot, i| {
            const id = body[1 + 2 * i];
            const tables = body[2 + 2 * i];
            const c = for (j.components[0..j.count]) |*c| {
                if (c.id == id) break c;
            } else return error.InvalidImage;
            c.dc_table = tables >> 4;
            c.ac_table = tables & 15;
            if (c.dc_table > 3 or c.ac_table > 3) return error.InvalidImage;
            slot.* = c;
        }
        const tail = body[1 + 2 * @as(usize, n) ..];
        const ss = tail[0];
        const se = tail[1];
        const ah: u5 = @intCast(tail[2] >> 4);
        const al: u5 = @intCast(tail[2] & 15);
        if (j.lossless) {
            // `ss` is the predictor, `al` the shift; neither has to do with coefficients.
            if (ss == 0 and !j.differential or ss > 7 or al >= j.precision)
                return error.InvalidImage;
        } else if (j.progressive) {
            if (ss > se or se > 63 or (ss == 0 and se != 0) or (ss > 0 and n != 1) or
                ah > 13 or al > 13) return error.InvalidImage;
        } else if (ss != 0 or se != 63 or ah != 0 or al != 0) return error.InvalidImage;
        for (in_scan[0..n]) |c| {
            if (!j.arithmetic) {
                if ((j.lossless or ss == 0 and ah == 0) and !j.dc[c.dc_table].defined)
                    return error.InvalidImage;
                if (!j.lossless and se > 0 and !j.ac[c.ac_table].defined)
                    return error.InvalidImage;
            }
            if (j.lossless and c.coded) return error.InvalidImage;
            if (!j.lossless and !c.coded) {
                if (!j.quant_set[c.quant]) return error.InvalidImage;
                c.table = j.quant[c.quant];
            }
            c.coded = true;
            c.shift = @intCast(al);
            c.dc = 0;
            c.context = 0;
        }
        // Each scan walks every block again: many small ones took time quadratic in the
        // file's size. Encoders write about ten.
        if (j.scans == 100) return error.UnsupportedImage;
        j.scans += 1;
        j.eobrun = 0;
        var bits: Bits = .{ .data = j.data, .at = start };
        if (j.arithmetic) j.qm = .init(&bits);
        const scan_: Scan = .{ .ss = ss, .se = se, .ah = ah, .al = al };
        var mcus: usize = 0;
        if (j.lossless) {
            try j.samples(&bits, in_scan[0..n], ss);
        } else if (n == 1) {
            // One component: an MCU is a block, and only blocks that show are coded.
            const c = in_scan[0];
            for (0..blocks(c.height)) |by| for (0..blocks(c.width)) |bx| {
                j.restartIf(&bits, &mcus, in_scan[0..1]);
                try j.decodeBlock(&bits, c, c.block(bx, by), scan_);
            };
        } else {
            for (0..j.mcus_y) |my| for (0..j.mcus_x) |mx| {
                j.restartIf(&bits, &mcus, in_scan[0..n]);
                for (in_scan[0..n]) |c| for (0..c.v) |v| for (0..c.h) |h| {
                    const b = c.block(mx * c.h + h, my * c.v + v);
                    try j.decodeBlock(&bits, c, b, scan_);
                };
            };
        }
        return j.scanEnd(bits.at);
    }

    /// Past a scan's data, from `start` on, to the next marker that is not a restart.
    fn scanEnd(j: *const Jpeg, start: usize) usize {
        var at = start;
        while (at + 1 < j.data.len) : (at += 1) {
            if (j.data[at] != 0xff) continue;
            const next = j.data[at + 1];
            if (next != 0 and next != 0xff and (next < 0xd0 or next > 0xd7)) break;
        }
        return at;
    }

    fn restartIf(j: *Jpeg, bits: *Bits, mcus: *usize, in_scan: []const *Component) void {
        if (j.restart_interval != 0 and mcus.* > 0 and mcus.* % j.restart_interval == 0) {
            bits.restart();
            for (in_scan) |c| {
                c.dc = 0;
                c.context = 0;
            }
            if (j.arithmetic) j.qm = .init(bits);
            j.eobrun = 0;
        }
        mcus.* += 1;
    }

    /// Decodes a lossless scan: each sample is the difference from what `predictor` makes of
    /// its neighbors to the left (`a`), above (`b`), and between them (`c`).
    fn samples(
        j: *Jpeg,
        bits: *Bits,
        in_scan: []const *Component,
        predictor: u8,
    ) DecodeError!void {
        // One component's MCU is a sample, and only those that show are coded; that of several
        // is a rectangle of each.
        const one = in_scan.len == 1;
        const across = if (one)
            in_scan[0].width
        else
            (j.width + j.h_max - 1) / j.h_max;
        const down = if (one) in_scan[0].height else (j.height + j.v_max - 1) / j.v_max;
        // An interval is whole rows (T.81, H.1.1), the first of which has none above it.
        const interval = j.restart_interval / across;
        if (j.restart_interval % across != 0) return error.InvalidImage;
        // What the differences of the last five rows were like, for arithmetic coding: as many
        // as an MCU's, and the one above.
        const stride = j.mcus_x * 8 * j.h_max;
        const contexts = try j.gpa.alloc(u8, if (j.arithmetic) in_scan.len * 5 * stride else 0);
        defer j.gpa.free(contexts);
        for (0..down) |my| {
            const start = my == 0 or interval != 0 and my % interval == 0;
            if (start and my > 0) {
                bits.restart();
                if (j.arithmetic) j.qm = .init(bits);
            }
            for (0..across) |mx| for (in_scan, 0..) |comp, i| {
                const h = if (one) 1 else comp.h;
                const v = if (one) 1 else comp.v;
                const all: []u16 = @ptrCast(comp.coefs);
                const width = comp.blocks_w * 8;
                for (0..v) |dy| for (0..h) |dx| {
                    const x = mx * h + dx;
                    const y = my * v + dy;
                    const first = start and dy == 0;
                    const difference = if (j.arithmetic) arithmetic: {
                        const row = contexts[(i * 5 + y % 5) * stride ..];
                        const last = contexts[(i * 5 + (y + 4) % 5) * stride ..];
                        const above = if (first) 0 else last[x];
                        const left = if (x == 0) 0 else row[x - 1];
                        const magnitudes: u8 = if (above >= 12) 129 else 100;
                        row[x] = 5 * left + above;
                        break :arithmetic try j.qm
                            .difference(bits, comp.dc_table, &j.conditioning, &row[x], magnitudes);
                    } else huffman: {
                        // As in `decodeBlock`: what is missing stays blank.
                        if (bits.exhausted()) return;
                        const size = try bits.symbol(&j.dc[comp.dc_table]);
                        if (size > 16) return error.InvalidImage;
                        break :huffman if (size == 16) 1 << 15 else bits.signed(@intCast(size));
                    };
                    const at = y * width + x;
                    const a: i32 = if (x > 0) all[at - 1] else 0;
                    const b: i32 = if (!first) all[at - width] else 0;
                    const c: i32 = if (x > 0 and !first) all[at - width - 1] else 0;
                    const predicted = if (j.differential) 0 else if (first and x == 0)
                        (@as(i32, 1) << @intCast(j.precision - 1)) >> comp.shift
                    else if (first) a else if (x == 0) b else switch (predictor) {
                        1 => a,
                        2 => b,
                        3 => c,
                        4 => a + b - c,
                        5 => a + ((b - c) >> 1),
                        6 => b + ((a - c) >> 1),
                        else => (a + b) >> 1,
                    };
                    all[at] = @truncate(@as(u32, @bitCast(predicted + difference)));
                };
            };
        }
    }

    const Scan = struct { ss: u8, se: u8, ah: u5, al: u5 };

    fn decodeBlock(
        j: *Jpeg,
        bits: *Bits,
        c: *Component,
        b: *[64]i16,
        s: Scan,
    ) DecodeError!void {
        if (j.differential) c.dc = 0;
        if (j.arithmetic) return j.arithmeticBlock(bits, c, b, s);
        // Past the data the blocks stay as they are, as libjpeg leaves them: decoding the
        // zeros there cost what real data does, for data that is not there.
        if (bits.exhausted()) return;
        if (s.ss == 0) {
            if (s.ah == 0) {
                const size = try bits.symbol(&j.dc[c.dc_table]);
                if (size > 16) return error.InvalidImage;
                c.dc +%= bits.signed(@intCast(size));
                b[0] = @truncate(c.dc *% (@as(i32, 1) << s.al));
            } else if (bits.take(1) != 0) {
                b[0] |= @as(i16, 1) << @intCast(s.al);
            }
            if (s.se == 0) return;
        }
        const ac = &j.ac[c.ac_table];
        if (s.ah == 0 or !j.progressive) {
            if (j.eobrun > 0) {
                j.eobrun -= 1;
                return;
            }
            var k: usize = @max(1, s.ss);
            while (k <= s.se) {
                const rs = try bits.symbol(ac);
                const r = rs >> 4;
                const size: u5 = @intCast(rs & 15);
                if (size == 0) {
                    if (r < 15) {
                        if (j.progressive) j.eobrun = (@as(u32, 1) << @intCast(r)) - 1 +
                            bits.take(@intCast(r));
                        return;
                    }
                    k += 16;
                    continue;
                }
                k += r;
                if (k > s.se) return error.InvalidImage;
                b[zigzag[k]] = @truncate(bits.signed(size) *% (@as(i32, 1) << s.al));
                k += 1;
            }
            return;
        }
        // A refining AC scan: one more bit of each coefficient already nonzero, and new
        // coefficients of ±1 (at this bit) among the zeros.
        const p1 = @as(i16, 1) << @intCast(s.al);
        const m1 = @as(i16, -1) *% p1;
        var k: usize = s.ss;
        if (j.eobrun == 0) {
            while (k <= s.se) : (k += 1) {
                const rs = try bits.symbol(ac);
                var r: i32 = rs >> 4;
                var value: i16 = 0;
                if (rs & 15 != 0) {
                    value = if (bits.take(1) != 0) p1 else m1;
                } else if (r < 15) {
                    j.eobrun = (@as(u32, 1) << @intCast(r)) + bits.take(@intCast(r));
                    break;
                }
                while (k <= s.se) : (k += 1) {
                    const coef = &b[zigzag[k]];
                    if (coef.* != 0) {
                        refine(bits, coef, p1, m1);
                    } else {
                        if (r == 0) break;
                        r -= 1;
                    }
                }
                if (value != 0 and k <= s.se) b[zigzag[k]] = value;
            }
        }
        if (j.eobrun > 0) {
            while (k <= s.se) : (k += 1) {
                const coef = &b[zigzag[k]];
                if (coef.* != 0) refine(bits, coef, p1, m1);
            }
            j.eobrun -= 1;
        }
    }

    fn arithmeticBlock(
        j: *Jpeg,
        bits: *Bits,
        c: *Component,
        b: *[64]i16,
        s: Scan,
    ) DecodeError!void {
        if (bits.padding > 0) {
            // Blocks may well follow the data, whose last zeros are left out: in one scan,
            // or in the few that refine each. Not in the hundred of a file made to be slow.
            var all: usize = 0;
            for (j.components[0..j.count]) |x| all += x.blocks_w * x.blocks_h;
            if (j.padded >= 8 * all) return;
            j.padded += 1;
        }
        const d = &j.qm;
        const shift: u4 = @intCast(s.al);
        if (s.ss == 0) {
            if (s.ah == 0) {
                c.dc +%= try d.difference(bits, c.dc_table, &j.conditioning, &c.context, 20);
                b[0] = @truncate(c.dc << shift);
            } else if (d.refineDc(bits)) b[0] |= @as(i16, 1) << shift;
            if (s.se == 0) return;
        }
        const from = @max(1, s.ss);
        if (s.ah == 0) {
            const conditioning = &j.conditioning;
            try d.coefficients(bits, c.ac_table, conditioning, b, &zigzag, from, s.se, shift);
        } else try d.refine(bits, c.ac_table, b, &zigzag, from, s.se, shift);
    }

    fn refine(bits: *Bits, coef: *i16, p1: i16, m1: i16) void {
        if (bits.take(1) != 0 and coef.* & p1 == 0) {
            coef.* +%= if (coef.* >= 0) p1 else m1;
        }
    }

    /// The image: each component's blocks transformed back to samples, chroma upsampled
    /// (bilinear, centered, as libjpeg's "fancy" upsampling), converted to RGB, and turned.
    fn output(j: *Jpeg) DecodeError!Image {
        if (j.hierarchical) j.reconstruct();
        var planes: [4][]u8 = undefined;
        var made: usize = 0;
        defer for (planes[0..made]) |p| j.gpa.free(p);
        const scale: f32 = if (j.precision == 12) 1.0 / 16.0 else 1;
        for (j.components[0..j.count], 0..) |*c, i| {
            const stride = c.blocks_w * 8;
            planes[i] = try j.gpa.alloc(u8, stride * c.blocks_h * 8);
            made += 1;
            if (j.hierarchical) {
                for (planes[i], c.base) |*out, v|
                    out.* = clamp8(@as(f32, @floatFromInt(v)) * scale);
                continue;
            }
            if (j.lossless) {
                const all: []const u16 = @ptrCast(c.coefs);
                for (planes[i], all) |*out, v| out.* = top8(v << c.shift, j.precision);
                continue;
            }
            for (0..c.blocks_h) |by| for (0..c.blocks_w) |bx| {
                const out = planes[i][(by * stride + bx) * 8 ..];
                for (idct(c.block(bx, by), &c.table, scale, 128), 0..) |line, y| {
                    for (out[y * stride ..][0..8], @as([8]f32, line)) |*o, v| o.* = clamp8(v);
                }
            };
        }
        const turned = j.orientation >= 5;
        var img: Image = try .init(
            j.gpa,
            if (turned) j.height else j.width,
            if (turned) j.width else j.height,
        );
        errdefer img.deinit(j.gpa);
        const cs = j.components;
        const rgb = j.count == 3 and if (j.adobe) |transform|
            transform == 0
        else
            j.lossless and !j.hierarchical or
                cs[0].id == 'R' and cs[1].id == 'G' and cs[2].id == 'B';
        var s: [4]u8 = undefined;
        for (0..j.height) |y| for (0..j.width) |x| {
            for (j.components[0..j.count], 0..) |*c, i| s[i] = j.sampleAt(c, planes[i], x, y);
            const p: Rgba = switch (j.count) {
                1 => .{ .r = s[0], .g = s[0], .b = s[0] },
                3 => if (rgb) .{ .r = s[0], .g = s[1], .b = s[2] } else ycc(s[0], s[1], s[2]),
                else => cmyk: {
                    // Adobe writes CMYK inverted; YCCK is that CMY as YCbCr.
                    var cmy: Rgba = .{ .r = s[0], .g = s[1], .b = s[2] };
                    if (j.adobe != null and j.adobe.? == 2) {
                        const t = ycc(s[0], s[1], s[2]);
                        cmy = .{ .r = 255 - t.r, .g = 255 - t.g, .b = 255 - t.b };
                    }
                    break :cmyk .{
                        .r = mul255(cmy.r, s[3]),
                        .g = mul255(cmy.g, s[3]),
                        .b = mul255(cmy.b, s[3]),
                    };
                },
            };
            const w = j.width;
            const h = j.height;
            const dx, const dy = switch (j.orientation) {
                2 => .{ w - 1 - x, y },
                3 => .{ w - 1 - x, h - 1 - y },
                4 => .{ x, h - 1 - y },
                5 => .{ y, x },
                6 => .{ h - 1 - y, x },
                7 => .{ h - 1 - y, w - 1 - x },
                8 => .{ y, w - 1 - x },
                else => .{ x, y },
            };
            img.at(dx, dy).* = p;
        };
        return img;
    }

    fn sampleAt(j: *const Jpeg, c: *const Component, plane: []const u8, x: usize, y: usize) u8 {
        const stride = c.blocks_w * 8;
        if (c.h == j.h_max and c.v == j.v_max) return plane[y * stride + x];
        // libjpeg interpolates only halved chroma; other factors it repeats.
        if (j.h_max > 2 * c.h or j.v_max > 2 * c.v or j.h_max % c.h != 0 or j.v_max % c.v != 0)
            return plane[y * c.v / j.v_max * stride + x * c.h / j.h_max];
        const fx = (@as(f32, @floatFromInt(x)) + 0.5) * @as(f32, @floatFromInt(c.h)) /
            @as(f32, @floatFromInt(j.h_max)) - 0.5;
        const fy = (@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(c.v)) /
            @as(f32, @floatFromInt(j.v_max)) - 0.5;
        const x0: usize = @intFromFloat(@max(0, @floor(fx)));
        const y0: usize = @intFromFloat(@max(0, @floor(fy)));
        const x1 = @min(x0 + 1, c.width - 1);
        const y1 = @min(y0 + 1, c.height - 1);
        const tx = std.math.clamp(fx - @as(f32, @floatFromInt(x0)), 0, 1);
        const ty = std.math.clamp(fy - @as(f32, @floatFromInt(y0)), 0, 1);
        const a: f32 = @floatFromInt(plane[y0 * stride + x0]);
        const b: f32 = @floatFromInt(plane[y0 * stride + x1]);
        const cc: f32 = @floatFromInt(plane[y1 * stride + x0]);
        const d: f32 = @floatFromInt(plane[y1 * stride + x1]);
        const top = a + (b - a) * tx;
        const bottom = cc + (d - cc) * tx;
        return clamp8(top + (bottom - top) * ty);
    }
};

/// The top 8 bits of `value`, a sample of `depth` bits; one of fewer is scaled up.
fn top8(value: u16, depth: u8) u8 {
    if (depth >= 8) return @truncate(value >> @intCast(depth - 8));
    return to8(value & (@as(u16, 1) << @intCast(depth)) - 1, depth);
}

/// By u, over x: cos((2x + 1)uπ/16), scaled by C(u)/2, for the inverse DCT.
const idct_table: [8]@Vector(8, f32) = table: {
    @setEvalBranchQuota(10000);
    var t: [8]@Vector(8, f32) = undefined;
    for (0..8) |u| for (0..8) |x| {
        const scale: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
        const angle = @as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0;
        t[u][x] = @floatCast(scale / 2.0 * @cos(angle));
    };
    break :table t;
};

/// Dequantizes block `b` and transforms it back into 8 rows of 8 samples, times `scale` and
/// around `level`.
fn idct(
    b: *const [64]i16,
    quant: *const [64]u16,
    scale: f32,
    level: f32,
) [8]@Vector(8, f32) {
    // Rows first, each a vector over x; then the columns, a vector over x for each y.
    var rows: [8]@Vector(8, f32) = @splat(@splat(0));
    for (0..8) |v| for (0..8) |u| {
        const k = v * 8 + u;
        if (b[k] == 0) continue;
        const value = @as(f32, @floatFromInt(b[k])) * @as(f32, @floatFromInt(quant[k])) * scale;
        rows[v] += @as(@Vector(8, f32), @splat(value)) * idct_table[u];
    };
    var out: [8]@Vector(8, f32) = @splat(@splat(level));
    inline for (&out, 0..) |*line, y| {
        for (0..8) |v| line.* += rows[v] * @as(@Vector(8, f32), @splat(idct_table[v][y]));
    }
    return out;
}

fn clamp8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

fn mul255(a: u8, b: u8) u8 {
    return @intCast((@as(u32, a) * b + 127) / 255);
}

fn ycc(y: u8, cb: u8, cr: u8) Rgba {
    const fy: f32 = @floatFromInt(y);
    const fb = @as(f32, @floatFromInt(cb)) - 128;
    const fr = @as(f32, @floatFromInt(cr)) - 128;
    return .{
        .r = clamp8(fy + 1.402 * fr),
        .g = clamp8(fy - 0.344136 * fb - 0.714136 * fr),
        .b = clamp8(fy + 1.772 * fb),
    };
}

const testing = std.testing;

fn testImage(gpa: Allocator, seed: u8) !Image {
    const img: Image = try .init(gpa, 37, 21);
    for (img.pixels, 0..) |*p, i| p.* = .{
        .r = @truncate(i *% 7 +% seed),
        .g = @truncate(i / 37 * 11),
        .b = @truncate(seed *% 3),
        .a = 255,
    };
    return img;
}

test "PNG round trips, opaque and with alpha" {
    const gpa = testing.allocator;
    var img = try testImage(gpa, 1);
    defer img.deinit(gpa);
    for (0..2) |pass| {
        if (pass == 1) img.pixels[5].a = 128;
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        try writePng(gpa, &out.writer, &img);
        var back = try readPng(gpa, out.written());
        defer back.deinit(gpa);
        try testing.expectEqual(img.width, back.width);
        for (img.pixels, back.pixels) |a, b| try testing.expect(a.eql(b));
    }
    try testing.expectError(error.InvalidImage, readPng(gpa, "not a png"));
    // A chunk's length past the end: adding it to where it starts overflowed 32 bits.
    try testing.expectError(
        error.InvalidImage,
        readPng(gpa, "\x89PNG\r\n\x1a\n\xff\xff\xff\xf4IHDR\x00\x00\x00\x00"),
    );
}

test "GIF frames: few colors exactly, many approximately, unchanged frames merged" {
    const gpa = testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var encoder: GifEncoder = try .init(gpa, &out.writer, 37, 21, true);
    var a: Image = try .init(gpa, 37, 21);
    defer a.deinit(gpa);
    a.fill(.{ .r = 30, .g = 30, .b = 46 });
    a.fillRect(3, 3, 10, 5, .{ .r = 255, .g = 135, .b = 0 });
    try encoder.add(&a, 10);
    try encoder.add(&a, 10); // merged into the first
    var b = try a.clone(gpa);
    defer b.deinit(gpa);
    b.fillRect(20, 10, 4, 4, .{ .r = 0, .g = 200, .b = 100 });
    try encoder.add(&b, 10);
    var c = try testImage(gpa, 9); // ~777 colors: quantized
    defer c.deinit(gpa);
    try encoder.add(&c, 10);
    try encoder.finish();
    const frames = try readGif(gpa, out.written());
    defer {
        for (frames) |*f| f.deinit(gpa);
        gpa.free(frames);
    }
    try testing.expectEqual(3, frames.len);
    for (a.pixels, frames[0].pixels) |x, y| try testing.expect(x.eql(y));
    for (b.pixels, frames[1].pixels) |x, y| try testing.expect(x.eql(y));
    var error_sum: u64 = 0;
    for (c.pixels, frames[2].pixels) |x, y| {
        error_sum += @abs(@as(i32, x.r) - y.r) + @abs(@as(i32, x.g) - y.g) +
            @abs(@as(i32, x.b) - y.b);
    }
    try testing.expect(error_sum / c.pixels.len < 12);
}

test "LZW round trips across table resets" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(4);
    const data = try gpa.alloc(u8, 20000);
    defer gpa.free(data);
    // And from a minimum code size of 1, below the spec's 2, as giflib and Wuffs read it.
    for ([_]u4{ 8, 1 }) |min_code| {
        const mask: u8 = @intCast((@as(u16, 1) << min_code) - 1);
        for (data, 0..) |*d, i| {
            d.* = mask & if (i % 3 == 0) prng.random().int(u8) else @as(u8, @truncate(i / 50));
        }
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        try lzw(gpa, &out.writer, data, min_code);
        // Undo the sub-blocks.
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(gpa);
        var at: usize = 0;
        const bytes = out.written();
        while (at < bytes.len and bytes[at] != 0) {
            const n: usize = bytes[at];
            try stream.appendSlice(gpa, bytes[at + 1 ..][0..n]);
            at += 1 + n;
        }
        const back = try unlzw(gpa, stream.items, min_code, data.len);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, data, back);
    }
}

/// Writes a GIF frame of `indices` in the global palette of 16 colors, after a graphic
/// control extension with `control` as its flags (transparent index 0) unless null.
fn testGifFrame(w: *Writer, control: ?u8, rect: [4]u16, flags: u8, indices: []const u8) !void {
    if (control) |c| try w.writeAll(&.{ 0x21, 0xf9, 4, c, 0, 0, 0, 0 });
    try w.writeByte(0x2c);
    for (rect) |v| try writeU16(w, v);
    try w.writeAll(&.{ flags, 4 });
    try lzw(testing.allocator, w, indices, 4);
    try w.writeByte(0);
}

test "GIF: interlaced rows in place, frames disposed of, transparency for one frame" {
    const gpa = testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    // 2 by 9, color i a red of i * 10.
    try w.writeAll("GIF89a\x02\x00\x09\x00\x83\x00\x00");
    for (0..16) |i| try w.writeAll(&.{ @intCast(i * 10), 0, 0 });
    // Column 0 interlaced, row y in color y; cleared after.
    try testGifFrame(w, 2 << 2, .{ 0, 0, 1, 9 }, 0x40, &.{ 0, 8, 4, 2, 6, 1, 3, 5, 7 });
    // (1, 0) in color 11, put back after.
    try testGifFrame(w, 3 << 2, .{ 1, 0, 1, 1 }, 0, &.{11});
    // (1, 1) in color 12, with index 0 transparent.
    try testGifFrame(w, 1, .{ 1, 1, 1, 1 }, 0, &.{12});
    // (1, 2) in color 0, with no control extension: opaque.
    try testGifFrame(w, null, .{ 1, 2, 1, 1 }, 0, &.{0});
    try w.writeByte(0x3b);
    const frames = try readGif(gpa, out.written());
    defer {
        for (frames) |*f| f.deinit(gpa);
        gpa.free(frames);
    }
    try testing.expectEqual(4, frames.len);
    for (0..9) |y| try testing.expectEqual(y * 10, frames[0].at(0, y).r);
    try testing.expectEqual(0, frames[1].at(0, 5).a);
    try testing.expectEqual(110, frames[1].at(1, 0).r);
    try testing.expectEqual(0, frames[2].at(1, 0).a);
    try testing.expectEqual(120, frames[2].at(1, 1).r);
    try testing.expectEqual(255, frames[3].at(1, 2).a);
}

test "GIF: frames larger than the screen count toward max_pixels" {
    const gpa = testing.allocator;
    // A 1 by 1 screen, a 1 by 1 frame, then one of 8192 by 8192 in 12 bytes: decoded too.
    const frames = try readGif(gpa, "GIF89a\x01\x00\x01\x00\x00\x00\x00" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x00" ++
        "\x2c\x00\x00\x00\x00\x00\x20\x00\x20\x00\x02\x00;");
    defer {
        for (frames) |*f| f.deinit(gpa);
        gpa.free(frames);
    }
    try testing.expectEqual(1, frames.len);
}

test "GIF: cut short or followed by junk, the frames before are kept" {
    const gpa = testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("GIF89a\x01\x00\x01\x00\x83\x00\x00");
    for (0..16) |i| try w.writeAll(&.{ @intCast(i * 10), 0, 0 });
    const header = out.written().len;
    try testGifFrame(w, null, .{ 0, 0, 1, 1 }, 0, &.{5});
    // A frame whose sub-block runs past the end, or junk where a block starts.
    const cut = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x04\x05\x00";
    for ([_][]const u8{ cut, "junk" }) |tail| {
        const data = try std.mem.concat(gpa, u8, &.{ out.written(), tail });
        defer gpa.free(data);
        const frames = try readGif(gpa, data);
        defer {
            for (frames) |*f| f.deinit(gpa);
            gpa.free(frames);
        }
        try testing.expectEqual(1, frames.len);
        try testing.expectEqual(50, frames[0].at(0, 0).r);
    }
    // With no frame before, it is no GIF.
    const data = try std.mem.concat(gpa, u8, &.{ out.written()[0..header], cut });
    defer gpa.free(data);
    try testing.expectError(error.InvalidImage, readGif(gpa, data));
}

test "decode reads a GIF's first frame only" {
    const gpa = testing.allocator;
    // A second frame too large to read: decoding them all refused the first with it.
    const gif = "GIF89a\x01\x00\x01\x00\x00\x00\x00" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x00" ++
        "\x2c\x00\x00\x00\x00\xff\xff\xff\xff\x00\x02\x00;";
    var img = try decode(gpa, gif);
    img.deinit(gpa);
    try testing.expectError(error.UnsupportedImage, readGif(gpa, gif));
}

/// Decodes testdata/jpeg/`name`.jpg and compares it with the pixels libjpeg-turbo decodes
/// (make.py there): within 3 of each channel, and 0.25 on average.
fn expectJpeg(comptime name: []const u8, width: usize, height: usize) !void {
    return expectJpegIn("jpeg", name, width, height, 25);
}

fn expectJpegIn(
    comptime dir: []const u8,
    comptime name: []const u8,
    width: usize,
    height: usize,
    /// The most hundredths a channel may differ on average; 0 for not at all.
    average: usize,
) !void {
    const gpa = testing.allocator;
    const reference = @embedFile("testdata/" ++ dir ++ "/" ++ name ++ ".rgb");
    var img = try decode(gpa, @embedFile("testdata/" ++ dir ++ "/" ++ name ++ ".jpg"));
    defer img.deinit(gpa);
    try testing.expectEqual(width, img.width);
    try testing.expectEqual(height, img.height);
    var sum: usize = 0;
    for (img.pixels, 0..) |p, i| for ([3]u8{ p.r, p.g, p.b }, 0..) |v, c| {
        const d = @abs(@as(i32, v) - reference[3 * i + c]);
        try testing.expect(d <= 3);
        sum += d;
    };
    try testing.expect(sum * 100 <= average * 3 * img.pixels.len);
}

test "JPEG matches libjpeg-turbo's pixels" {
    try expectJpeg("rgb_16x16_420", 16, 16);
    try expectJpeg("rgb_33x17_444", 33, 17);
    try expectJpeg("rgb_33x17_422", 33, 17);
    try expectJpeg("rgb_33x17_420", 33, 17);
    try expectJpeg("rgb_33x17_411", 33, 17);
    try expectJpeg("rgb_33x17_440", 33, 17);
    try expectJpeg("gray_33x17", 33, 17);
    try expectJpeg("prog_33x17_420", 33, 17);
    try expectJpeg("rst_33x17_420", 33, 17);
    try expectJpeg("prog_rst_33x17_444", 33, 17);
    try expectJpeg("cmyk_16x16", 16, 16);
    try expectJpeg("exif6_16x8", 8, 16); // turned a quarter clockwise
}

test "JPEG: 12 bits a sample match libjpeg-turbo's pixels, rounded to 8" {
    // djpeg converts colors in 12 bits, and this rounds before.
    try expectJpegIn("jpeg_rare", "deep_33x17_420", 33, 17, 50);
    try expectJpegIn("jpeg_rare", "deep_prog_33x17_444", 33, 17, 50);
    try expectJpegIn("jpeg_rare", "deep_gray_33x17", 33, 17, 25);
}

test "JPEG: arithmetic coding gives the pixels Huffman's does" {
    // libjpeg-turbo's cjpeg makes both from the same coefficients.
    inline for (.{ "", "prog_", "rst_" }) |kind| {
        const name = "arithmetic_" ++ kind ++ "33x17_420";
        try expectJpegIn("jpeg_rare", name, 33, 17, 25);
    }
    try expectJpegIn("jpeg_rare", "arithmetic_deep_prog_33x17_444", 33, 17, 50);
    // One color: hardly any data, and none for most blocks.
    try expectJpegIn("jpeg_rare", "arithmetic_flat_200x120", 200, 120, 0);
}

test "JPEG: arithmetic scans of nothing are not decoded without end" {
    const gpa = testing.allocator;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    // 8 by 8 in progressive grayscale, and as many empty scans as are read.
    try data.appendSlice(gpa, "\xff\xd8\xff\xdb\x00\x43\x00");
    try data.appendNTimes(gpa, 1, 64);
    try data.appendSlice(gpa, "\xff\xca\x00\x0b\x08\x00\x08\x00\x08\x01\x01\x11\x00");
    for (0..100) |_| try data.appendSlice(gpa, "\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x00");
    try data.appendSlice(gpa, "\xff\xd9");
    var jpeg: Jpeg = .{ .gpa = gpa, .data = data.items };
    defer jpeg.deinit();
    try jpeg.read();
    try testing.expectEqual(8, jpeg.padded);
}

test "JPEG: lossless is exact, with every predictor and depth" {
    inline for (1..8) |predictor| {
        const name = std.fmt.comptimePrint("lossless_9x7_{d}", .{predictor});
        try expectJpegIn("jpeg_rare", name, 9, 7, 0);
    }
    try expectJpegIn("jpeg_rare", "lossless_rst_33x17", 33, 17, 0);
    try expectJpegIn("jpeg_rare", "lossless_4bit_33x17", 33, 17, 0);
    try expectJpegIn("jpeg_rare", "lossless_12bit_33x17", 33, 17, 0);
    try expectJpegIn("jpeg_rare", "lossless_16bit_33x17", 33, 17, 0);
}

test "JPEG: lossless with subsampled colors" {
    try expectJpegIn("jpeg_rare", "lossless_33x18_420", 33, 18, 25);
    try expectJpegIn("jpeg_rare", "lossless_rst_33x18_422", 33, 18, 25);
}

test "JPEG: lossless coded arithmetically" {
    try expectJpegIn("jpeg_rare", "lossless_arithmetic_33x18", 33, 18, 25); // halved colors
    try expectJpegIn("jpeg_rare", "lossless_arithmetic_rst_33x18", 33, 18, 0);
    try expectJpegIn("jpeg_rare", "lossless_arithmetic_16bit_33x18", 33, 18, 0);
}

test "JPEG: a lossless component is in one scan only" {
    const gpa = testing.allocator;
    // 8 by 8 in grayscale and no data, which arithmetic coding may leave out.
    const sof = "\xff\xd8\xff\xcb\x00\x0b\x08\x00\x08\x00\x08\x01\x01\x11\x00";
    const sos = "\xff\xda\x00\x08\x01\x01\x00\x01\x00\x00";
    var img = try readJpeg(gpa, sof ++ sos ++ "\xff\xd9");
    img.deinit(gpa);
    // Each scan would decode every sample from nothing again.
    try testing.expectError(error.InvalidImage, readJpeg(gpa, sof ++ sos ++ sos ++ "\xff\xd9"));
}

test "JPEG: a height left to a DNL marker" {
    try expectJpegIn("jpeg_rare", "dnl_33x17_444", 33, 17, 50);
    try expectJpegIn("jpeg_rare", "dnl_lossless_33x17", 33, 17, 0);
    // Without the marker there is no telling.
    const gpa = testing.allocator;
    var data = @embedFile("testdata/jpeg_rare/dnl_33x17_444.jpg").*;
    const dnl = std.mem.lastIndexOf(u8, &data, "\xff\xdc\x00\x04\x00\x11").?;
    try testing.expectError(error.InvalidImage, readJpeg(gpa, data[0..dnl]));
    @memcpy(data[dnl + 4 ..][0..2], "\x00\x00");
    try testing.expectError(error.InvalidImage, readJpeg(gpa, &data));
}

test "JPEG: hierarchical, of frames that each add to the one before" {
    try expectJpegIn("jpeg_rare", "hierarchical_33x17_420", 33, 17, 50);
    try expectJpegIn("jpeg_rare", "hierarchical_arithmetic_prog_33x17", 33, 17, 100);
    try expectJpegIn("jpeg_rare", "hierarchical_deep_33x17", 33, 17, 50);
    try expectJpegIn("jpeg_rare", "hierarchical_lossless_33x17", 33, 17, 50);
    // A DCT frame, then without loss what it lacks: exact but for how the first is rounded.
    try expectJpegIn("jpeg_rare", "hierarchical_residue_33x17", 33, 17, 50);
}

test "JPEG: a hierarchical frame expands the one before across, down, or both" {
    var from: [64]i16 = @splat(0);
    from[0..3].* = .{ 1, 4, -8 };
    from[8..11].* = .{ 11, 14, 2 };
    const c: Component = .{
        .id = 1,
        .h = 1,
        .v = 1,
        .quant = 0,
        .width = 3,
        .height = 2,
        .blocks_w = 1,
        .blocks_h = 1,
        .base = &from,
    };
    var out: [64]i16 = undefined;
    var to = c;
    to.base = &out;
    to.width = 6;
    try c.expandTo(&to, .{ 1, 0 });
    try testing.expectEqualSlices(i16, &.{ 1, 2, 4, -2, -8, -8 }, out[0..6]);
    try testing.expectError(error.InvalidImage, c.expandTo(&to, .{ 0, 1 }));
    to.width = 3;
    to.height = 4;
    try c.expandTo(&to, .{ 0, 1 });
    for ([_][3]i16{ .{ 1, 4, -8 }, .{ 6, 9, -3 }, .{ 11, 14, 2 }, .{ 11, 14, 2 } }, 0..) |row, y|
        try testing.expectEqualSlices(i16, &row, out[y * 8 ..][0..3]);
    try c.expandTo(&to, .{ 1, 1 });
    try testing.expectEqualSlices(i16, &.{ 6, 7, 9 }, out[8..11]);
}

test "JPEG: hierarchical frames are limited together" {
    const gpa = testing.allocator;
    // 8192 by 4097 in grayscale, coded arithmetically from nothing; then as much to add to it.
    const dqt = "\xff\xdb\x00\x43\x00" ++ @as([64]u8, @splat(1));
    const size = "\x00\x0b\x08\x10\x01\x20\x00\x01\x01\x11\x00";
    const sos = "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00";
    const two = "\xff\xc9" ++ size ++ sos ++ "\xff\xcd" ++ size;
    try testing.expectError(error.UnsupportedImage, readJpeg(
        gpa,
        "\xff\xd8" ++ dqt ++ "\xff\xde" ++ size ++ two,
    ));
    // And one that follows no whole frame, or in an image that is not hierarchical, is none.
    const small = "\x00\x0b\x08\x00\x08\x00\x08\x01\x01\x11\x00";
    inline for (.{
        "\xff\xde" ++ small ++ "\xff\xc5" ++ small,
        "\xff\xde" ++ small ++ "\xff\xc9" ++ small ++ "\xff\xcd" ++ small ++ sos,
        "\xff\xc9" ++ small ++ sos ++ "\xff\xcd" ++ small ++ sos,
    }) |frames| try testing.expectError(
        error.InvalidImage,
        readJpeg(gpa, "\xff\xd8" ++ dqt ++ frames),
    );
}

test "JPEG: a component keeps the quantization table its first scan found" {
    const gpa = testing.allocator;
    const original = @embedFile("testdata/jpeg/gray_33x17.jpg");
    var a = try readJpeg(gpa, original);
    defer a.deinit(gpa);
    const other = "\xff\xdb\x00\x43\x00" ++ @as([64]u8, @splat(1)) ++ "\xff\xd9";
    var b = try readJpeg(gpa, original[0 .. original.len - 2] ++ other);
    defer b.deinit(gpa);
    try testing.expectEqualSlices(Rgba, a.pixels, b.pixels);
}

test "JPEG: extended is baseline's; 10-bit and garbage are refused" {
    const gpa = testing.allocator;
    const original = @embedFile("testdata/jpeg/rgb_33x17_444.jpg");
    var data = original.*;
    const sof = std.mem.indexOf(u8, &data, "\xff\xc0").?;
    data[sof + 1] = 0xc1;
    var a = try readJpeg(gpa, original);
    defer a.deinit(gpa);
    var b = try readJpeg(gpa, &data);
    defer b.deinit(gpa);
    try testing.expectEqualSlices(Rgba, a.pixels, b.pixels);
    data[sof + 1] = 0xc0;
    data[sof + 4] = 10;
    try testing.expectError(error.UnsupportedImage, readJpeg(gpa, &data));
    try testing.expectError(error.InvalidImage, readJpeg(gpa, "\xff\xd8\xff\xd9"));
    // 32768 by 32768 in a few bytes: refused before anything that size is allocated.
    try testing.expectError(error.InvalidImage, readJpeg(
        gpa,
        "\xff\xd8\xff\xc0\x00\x0b\x08\x80\x00\x80\x00\x01\x01\x11\x00\xff\xd9",
    ));
}

test "JPEG: cut short or corrupted, an error or an image, never a crash" {
    const gpa = testing.allocator;
    inline for (.{
        "jpeg/prog_rst_33x17_444",             "jpeg/rst_33x17_420",
        "jpeg_rare/lossless_9x7_4",            "jpeg_rare/lossless_rst_33x17",
        "jpeg_rare/arithmetic_rst_33x17_420",  "jpeg_rare/arithmetic_prog_33x17_420",
        "jpeg_rare/dnl_33x17_444",             "jpeg_rare/lossless_rst_33x18_422",
        "jpeg_rare/lossless_arithmetic_33x18", "jpeg_rare/lossless_arithmetic_rst_33x18",
        "jpeg_rare/hierarchical_33x17_420",    "jpeg_rare/hierarchical_residue_33x17",
    }) |name| {
        const original = @embedFile("testdata/" ++ name ++ ".jpg");
        for (0..original.len) |n| {
            if (readJpeg(gpa, original[0..n])) |img| {
                var copy = img;
                copy.deinit(gpa);
            } else |_| {}
        }
        var data = original.*;
        var prng: std.Random.DefaultPrng = .init(7);
        for (0..data.len) |i| {
            const saved = data[i];
            data[i] = prng.random().int(u8);
            if (readJpeg(gpa, &data)) |img| {
                var copy = img;
                copy.deinit(gpa);
            } else |_| {}
            data[i] = saved;
        }
    }
}

test "JPEG: more than max_pixels is refused before it is allocated" {
    const gpa = testing.allocator;
    // 8192 by 8193 in grayscale, with bytes enough for a bit a block.
    const data = try gpa.alloc(u8, 140_000);
    defer gpa.free(data);
    @memset(data, 0);
    const sof = "\xff\xd8\xff\xc0\x00\x0b\x08\x20\x01\x20\x00\x01\x01\x11\x00";
    @memcpy(data[0..sof.len], sof);
    try testing.expectError(error.UnsupportedImage, readJpeg(gpa, data));
}

test "JPEG: more scans than encoders write are refused" {
    const gpa = testing.allocator;
    // 8 by 8 progressive grayscale, its AC table one code, of length 1; then empty scans.
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try data.appendSlice(gpa, "\xff\xd8\xff\xdb\x00\x43\x00");
    try data.appendNTimes(gpa, 1, 64);
    try data.appendSlice(gpa, "\xff\xc2\x00\x0b\x08\x00\x08\x00\x08\x01\x01\x11\x00");
    try data.appendSlice(gpa, "\xff\xc4\x00\x14\x10\x01");
    try data.appendNTimes(gpa, 0, 15);
    try data.append(gpa, 1);
    for (0..100) |_| try data.appendSlice(gpa, "\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x00");
    var img = try readJpeg(gpa, data.items);
    img.deinit(gpa);
    try data.appendSlice(gpa, "\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x00");
    try testing.expectError(error.UnsupportedImage, readJpeg(gpa, data.items));
}

test "JPEG: blocks past the end of a scan's data are left blank" {
    const gpa = testing.allocator;
    const original = @embedFile("testdata/jpeg/rgb_33x17_444.jpg");
    // Six bytes into the scan: the zeros after them were decoded, into noise.
    const sos = std.mem.indexOf(u8, original, "\xff\xda").?;
    var img = try readJpeg(gpa, original[0 .. sos + 20]);
    defer img.deinit(gpa);
    for (0..img.width) |x| try testing.expect(img.at(x, 16).eql(.{ .r = 128, .g = 128, .b = 128 }));
}

test "JPEG: a quantization table of a precision not 8 or 16 bits is refused" {
    const gpa = testing.allocator;
    // 8 by 8 progressive grayscale with a 16-bit table, its AC table one code; one scan.
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try data.appendSlice(gpa, "\xff\xd8\xff\xdb\x00\x83\x10");
    for (0..64) |_| try data.appendSlice(gpa, "\x00\x01");
    try data.appendSlice(gpa, "\xff\xc2\x00\x0b\x08\x00\x08\x00\x08\x01\x01\x11\x00");
    try data.appendSlice(gpa, "\xff\xc4\x00\x14\x10\x01");
    try data.appendNTimes(gpa, 0, 15);
    try data.appendSlice(gpa, "\x01\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x00\xff\xd9");
    var img = try readJpeg(gpa, data.items);
    img.deinit(gpa);
    // Precision 2, read as 16 bits.
    data.items[6] = 0x20;
    try testing.expectError(error.InvalidImage, readJpeg(gpa, data.items));
}

test "JPEG: a sequential scan with successive approximation is refused" {
    const gpa = testing.allocator;
    var data = @embedFile("testdata/jpeg/rgb_33x17_444.jpg").*;
    const sos = std.mem.indexOf(u8, &data, "\xff\xda").?;
    const end = sos + 2 + std.mem.readInt(u16, data[sos + 2 ..][0..2], .big);
    // Ah, then Al: both 0 outside progressive JPEG.
    for ([_]u8{ 0x10, 0x01 }) |approximation| {
        data[end - 1] = approximation;
        try testing.expectError(error.InvalidImage, readJpeg(gpa, &data));
    }
}
