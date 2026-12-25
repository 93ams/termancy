//! WebP pictures: the chunks of the file, lossless pictures (VP8L), and the alpha of lossy
//! ones, whose colors `vp8.zig` decodes. `image.decode` reads them; an animation is its first
//! frame, on its canvas.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const vp8 = @import("vp8.zig");
const Image = image.Image;
const Rgba = image.Rgba;
const DecodeError = image.DecodeError;

/// Whether `data` begins as a WebP file does.
pub fn is(data: []const u8) bool {
    return data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and
        std.mem.eql(u8, data[8..12], "WEBP");
}

/// Reads a WebP: lossy and lossless, with alpha or not, and an animation's first frame.
pub fn read(gpa: Allocator, data: []const u8) DecodeError!Image {
    if (!is(data)) return error.InvalidImage;
    const len = std.mem.readInt(u32, data[4..8], .little);
    // A file that goes on after its end is read; one cut short is too, as far as its picture
    // is there.
    const chunks: Chunks = .{ .data = data[12..@max(12, @min(data.len, @as(usize, len) + 8))] };
    var canvas: ?[2]usize = null;
    var rest = chunks;
    while (rest.next()) |chunk| {
        if (chunk.is("VP8X")) {
            if (chunk.body.len < 10) return error.InvalidImage;
            canvas = .{ readSize(chunk.body[4..7]), readSize(chunk.body[7..10]) };
        }
        if (!chunk.is("ANMF")) continue;
        const width, const height = canvas orelse return error.InvalidImage;
        if (width * height > image.max_pixels) return error.UnsupportedImage;
        // Where the frame is and its size, how long it is shown, and how it is drawn.
        if (chunk.body.len < 16) return error.InvalidImage;
        const x = 2 * (readSize(chunk.body[0..3]) - 1);
        const y = 2 * (readSize(chunk.body[3..6]) - 1);
        var frame = try readFrame(gpa, .{ .data = chunk.body[16..] });
        if (frame.width + x > width or frame.height + y > height) {
            frame.deinit(gpa);
            return error.InvalidImage;
        }
        if (frame.width == width and frame.height == height) return frame;
        defer frame.deinit(gpa);
        const whole: Image = try .init(gpa, width, height);
        for (0..frame.height) |row| @memcpy(
            whole.pixels[(y + row) * width + x ..][0..frame.width],
            frame.pixels[row * frame.width ..][0..frame.width],
        );
        return whole;
    }
    return readFrame(gpa, chunks);
}

/// A side of a canvas or a frame: 24 bits, one less than it is.
fn readSize(bytes: *const [3]u8) usize {
    return @as(usize, std.mem.readInt(u24, bytes, .little)) + 1;
}

/// The chunks of a file, or of a frame in it.
const Chunks = struct {
    data: []const u8,

    const Chunk = struct {
        name: *const [4]u8,
        body: []const u8,

        fn is(chunk: *const Chunk, name: *const [4]u8) bool {
            return std.mem.eql(u8, chunk.name, name);
        }
    };

    /// The next chunk; the last may be cut short.
    fn next(chunks: *Chunks) ?Chunk {
        const data = chunks.data;
        if (data.len < 8) return null;
        const len: usize = std.mem.readInt(u32, data[4..8], .little);
        const body = data[8..][0..@min(len, data.len - 8)];
        // Chunks are of an even length, whatever they say.
        chunks.data = data[@min(data.len, 8 + len + len % 2)..];
        return .{ .name = data[0..4], .body = body };
    }
};

/// Reads the one picture in `chunks`.
fn readFrame(gpa: Allocator, chunks: Chunks) DecodeError!Image {
    var rest = chunks;
    var alpha: ?[]const u8 = null;
    while (rest.next()) |chunk| {
        if (chunk.is("ALPH")) alpha = chunk.body;
        if (chunk.is("VP8L")) return readLossless(gpa, chunk.body);
        if (!chunk.is("VP8 ")) continue;
        const width, const height = try vp8.size(chunk.body);
        if (width * height > image.max_pixels) return error.UnsupportedImage;
        var img: Image = try .init(gpa, width, height);
        errdefer img.deinit(gpa);
        try vp8.decode(gpa, chunk.body, img.pixels);
        if (alpha) |a| try readAlpha(gpa, a, &img);
        return img;
    }
    return error.InvalidImage;
}

/// Reads an ALPH chunk into the alpha of `img`.
fn readAlpha(gpa: Allocator, data: []const u8, img: *Image) DecodeError!void {
    if (data.len < 1) return error.InvalidImage;
    const count = img.pixels.len;
    switch (@as(u2, @truncate(data[0]))) {
        0 => {
            if (data.len - 1 < count) return error.InvalidImage;
            for (img.pixels, data[1..][0..count]) |*pixel, a| pixel.a = a;
        },
        // A lossless picture without its header, the alpha in its green.
        1 => {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var decoder: Lossless = .{ .arena = arena.allocator(), .bits = .{ .data = data[1..] } };
            const pixels = try decoder.picture(img.width, img.height);
            for (img.pixels, pixels) |*pixel, p| pixel.a = @truncate(p >> 8);
        },
        else => return error.InvalidImage,
    }
    const filter: u2 = @truncate(data[0] >> 2);
    if (filter == 0) return;
    // Each is the difference from its neighbor to the left (1), above (2), or from what both
    // and the one between them come to (3).
    for (img.pixels, 0..) |*pixel, i| {
        const x = i % img.width;
        const left = if (x > 0) img.pixels[i - 1].a else 0;
        const above = if (i >= img.width) img.pixels[i - img.width].a else left;
        pixel.a +%= if (i < img.width)
            left
        else if (x == 0)
            above
        else switch (filter) {
            1 => left,
            2 => above,
            else => clamp(@as(i32, left) + above - img.pixels[i - img.width - 1].a),
        };
    }
}

/// Reads a VP8L chunk.
fn readLossless(gpa: Allocator, data: []const u8) DecodeError!Image {
    if (data.len < 5 or data[0] != 0x2f) return error.InvalidImage;
    const header = std.mem.readInt(u32, data[1..5], .little);
    // Whether there is alpha is a hint; the pixels have it either way.
    if (header >> 29 != 0) return error.UnsupportedImage;
    const width = (header & 0x3fff) + 1;
    const height = (header >> 14 & 0x3fff) + 1;
    if (width * height > image.max_pixels) return error.UnsupportedImage;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var decoder: Lossless = .{ .arena = arena.allocator(), .bits = .{ .data = data[5..] } };
    const pixels = try decoder.picture(width, height);
    const img: Image = try .init(gpa, width, height);
    for (img.pixels, pixels) |*pixel, p| pixel.* = .{
        .r = @truncate(p >> 16),
        .g = @truncate(p >> 8),
        .b = @truncate(p),
        .a = @truncate(p >> 24),
    };
    return img;
}

/// Bits from the lowest of each byte on.
const Bits = struct {
    data: []const u8,
    at: usize = 0,
    value: u64 = 0,
    count: u8 = 0,

    /// Makes at least 32 bits ready, zeros after the last.
    fn fill(b: *Bits) void {
        while (b.count <= 56) : (b.count += 8) {
            const byte: u64 = if (b.at < b.data.len) b.data[b.at] else 0;
            b.value |= byte << @intCast(b.count);
            b.at += 1;
        }
    }

    fn drop(b: *Bits, n: u5) void {
        b.value >>= n;
        b.count -= n;
    }

    fn take(b: *Bits, n: u5) u32 {
        if (b.count < 32) b.fill();
        const value: u32 = @truncate(b.value & (@as(u64, 1) << n) - 1);
        b.drop(n);
        return value;
    }

    /// More bits were taken than there are.
    fn ended(b: *const Bits) bool {
        return b.at * 8 - b.count > b.data.len * 8;
    }
};

/// A prefix code: codes of up to `table_bits` in a table, longer ones by the count of each
/// length. Takes room as its symbols do, as a file may have a great many.
const Code = struct {
    /// For the next bits: the symbol, and the length of its code (0: a longer code).
    table: []const Entry,
    /// The symbols, in the order of their codes.
    symbols: []const u16,
    counts: [16]u16,

    const Entry = packed struct(u16) { symbol: u12, len: u4 };
    const table_bits = 8;

    /// The code in which each symbol has the length `lengths` gives it, 0 for none.
    fn init(arena: Allocator, lengths: []const u4) DecodeError!Code {
        var code: Code = .{ .table = &.{}, .symbols = undefined, .counts = @splat(0) };
        for (lengths) |len| code.counts[len] += 1;
        const used = lengths.len - code.counts[0];
        code.counts[0] = 0;
        if (used == 0) return error.InvalidImage;
        const symbols = try arena.alloc(u16, used);
        code.symbols = symbols;
        var next: [16]u16 = undefined;
        var left: i32 = 1;
        var at: u16 = 0;
        var longest: u4 = 0;
        for (&next, code.counts, 0..) |*n, count, len| {
            n.* = at;
            at += count;
            if (len > 0) left = left * 2 - count;
            if (left < 0) return error.InvalidImage;
            if (count > 0) longest = @intCast(len);
        }
        for (lengths, 0..) |len, symbol| if (len > 0) {
            symbols[next[len]] = @intCast(symbol);
            next[len] += 1;
        };
        // One symbol alone takes no bits; else every run of bits is a code's.
        if (used == 1) return code;
        if (left != 0) return error.InvalidImage;

        const bits: u4 = @min(longest, table_bits);
        const table = try arena.alloc(Entry, @as(usize, 1) << bits);
        @memset(table, .{ .symbol = 0, .len = 0 });
        var value: u16 = 0;
        var i: usize = 0;
        for (code.counts[1 .. bits + 1], 1..) |count, len| {
            value <<= 1;
            for (0..count) |_| {
                // Codes are read from their first bit, the table by the lowest first.
                const start = @bitReverse(value) >> @intCast(16 - len);
                var k: usize = start;
                while (k < table.len) : (k += @as(usize, 1) << @intCast(len)) {
                    table[k] = .{ .symbol = @intCast(symbols[i]), .len = @intCast(len) };
                }
                value += 1;
                i += 1;
            }
        }
        code.table = table;
        return code;
    }

    fn read(code: *const Code, b: *Bits) u32 {
        if (code.table.len == 0) return code.symbols[0];
        if (b.count < 32) b.fill();
        const entry = code.table[@as(usize, @truncate(b.value)) & code.table.len - 1];
        if (entry.len > 0) {
            b.drop(entry.len);
            return entry.symbol;
        }
        var value: usize = 0;
        var first: usize = 0;
        var index: usize = 0;
        for (code.counts[1..]) |count| {
            value |= @intCast(b.value & 1);
            b.drop(1);
            if (value < first + count) return code.symbols[index + value - first];
            index += count;
            first = (first + count) * 2;
            value *= 2;
        }
        // A complete code has no other bits.
        unreachable;
    }
};

/// The codes a part of the picture is read with: green, lengths, and the cache's colors;
/// red, blue, and alpha; and distances.
const Group = [5]Code;

/// Decodes a lossless picture. A pixel is alpha, red, green, and blue, from the highest bits.
const Lossless = struct {
    /// For everything it decodes, freed at once.
    arena: Allocator,
    bits: Bits,

    const Transform = union(enum) {
        /// The number of the prediction for each tile.
        predict: Tiles,
        /// How the colors of each tile depend on each other.
        colors: Tiles,
        green,
        /// The colors, and the logarithm of how many pixels are in one.
        palette: struct { [256]u32, u2 },
    };

    /// A value for each square of the picture, `1 << bits` on a side.
    const Tiles = struct {
        bits: u4,
        width: usize,
        values: []const u32,

        fn at(tiles: *const Tiles, x: usize, y: usize) u32 {
            return tiles.values[(y >> tiles.bits) * tiles.width + (x >> tiles.bits)];
        }
    };

    /// The whole picture, its transforms undone.
    fn picture(d: *Lossless, width: usize, height: usize) DecodeError![]u32 {
        var transforms: [4]Transform = undefined;
        var count: usize = 0;
        // The width of what is coded: a palette may put pixels together.
        var coded = width;
        while (d.bits.take(1) == 1) {
            const kind = d.bits.take(2);
            for (transforms[0..count]) |t| {
                if (@backingInt(t) == kind) return error.InvalidImage;
            }
            transforms[count] = switch (kind) {
                0 => .{ .predict = try d.readTiles(coded, height) },
                1 => .{ .colors = try d.readTiles(coded, height) },
                2 => .green,
                else => palette: {
                    const len = d.bits.take(8) + 1;
                    // Each as the difference from the one before.
                    var colors: [256]u32 = @splat(0);
                    var color: u32 = 0;
                    for (try d.readPixels(len, 1, false), colors[0..len]) |difference, *c| {
                        color = add(color, difference);
                        c.* = color;
                    }
                    const together: u2 = switch (len) {
                        1, 2 => 3,
                        3, 4 => 2,
                        5...16 => 1,
                        else => 0,
                    };
                    coded = shrink(coded, together);
                    break :palette .{ .palette = .{ colors, together } };
                },
            };
            count += 1;
        }
        var out = try d.readPixels(coded, height, true);
        while (count > 0) {
            count -= 1;
            switch (transforms[count]) {
                .predict => |*t| undoPredict(out, coded, t),
                .colors => |*t| undoColors(out, coded, t),
                .green => for (out) |*p| {
                    const green = p.* >> 8 & 0xff;
                    p.* = add(p.*, green << 16 | green);
                },
                .palette => |t| {
                    const colors, const together = t;
                    // The transforms before the palette, undone after it, are of the full width.
                    coded = width;
                    out = try undoPalette(d.arena, out, coded, height, &colors, together);
                },
            }
        }
        return out;
    }

    fn readTiles(d: *Lossless, width: usize, height: usize) DecodeError!Tiles {
        const bits: u4 = @intCast(d.bits.take(3) + 2);
        const across = shrink(width, bits);
        return .{
            .bits = bits,
            .width = across,
            .values = try d.readPixels(across, shrink(height, bits), false),
        };
    }

    /// Reads `width` by `height` pixels; `main` ones may have more than one group of codes.
    fn readPixels(d: *Lossless, width: usize, height: usize, main: bool) DecodeError![]u32 {
        const b = &d.bits;
        const cache_bits: u5 = if (b.take(1) == 1) @intCast(b.take(4)) else 0;
        if (cache_bits > 11) return error.InvalidImage;
        const cached = if (cache_bits > 0) @as(usize, 1) << cache_bits else 0;
        const cache = try d.arena.alloc(u32, cached);
        @memset(cache, 0);

        var which: ?Tiles = null;
        var count: usize = 1;
        if (main and b.take(1) == 1) {
            which = try d.readTiles(width, height);
            for (which.?.values) |v| count = @max(count, (v >> 8 & 0xffff) + 1);
        }
        var groups: std.ArrayList(Group) = .empty;
        for (0..count) |_| {
            // Not all at once: a file may name a last group it does not have.
            const group = try groups.addOne(d.arena);
            for (group, [5]usize{ 256 + 24 + cached, 256, 256, 256, 40 }) |*code, symbols| {
                code.* = try d.readCode(symbols);
            }
            if (b.ended()) return error.InvalidImage;
        }

        const out = try d.arena.alloc(u32, width * height);
        var i: usize = 0;
        // The pixels before this one are in the cache.
        var put: usize = 0;
        while (i < out.len) {
            const group = &groups.items[
                if (which) |*tiled| tiled.at(i % width, i / width) >> 8 & 0xffff else 0
            ];
            const symbol = group[0].read(b);
            if (symbol < 256) {
                const red = group[1].read(b);
                const blue = group[2].read(b);
                out[i] = group[3].read(b) << 24 | red << 16 | symbol << 8 | blue;
                i += 1;
            } else if (symbol < 256 + 24) {
                const len = d.extended(symbol - 256);
                const far = distance(d.extended(group[4].read(b)), width);
                if (far > i or len > out.len - i) return error.InvalidImage;
                // Over itself, when it is nearer than it is long.
                for (out[i..][0..len], out[i - far ..][0..len]) |*to, from| to.* = from;
                i += len;
            } else {
                while (put < i) : (put += 1) cache[hash(out[put], cache_bits)] = out[put];
                out[i] = cache[symbol - 256 - 24];
                i += 1;
            }
            if (cached > 0) {
                while (put < i) : (put += 1) cache[hash(out[put], cache_bits)] = out[put];
            }
            if (b.ended()) return error.InvalidImage;
        }
        return out;
    }

    /// A length, or a distance: the small ones by themselves, the others a range and bits.
    fn extended(d: *Lossless, symbol: u32) usize {
        if (symbol < 4) return symbol + 1;
        const more: u5 = @intCast((symbol - 2) >> 1);
        return ((2 + (symbol & 1)) << more) + d.bits.take(more) + 1;
    }

    /// Reads a prefix code of `count` symbols.
    fn readCode(d: *Lossless, count: usize) DecodeError!Code {
        const b = &d.bits;
        var lengths: [256 + 24 + (1 << 11)]u4 = @splat(0);
        if (b.take(1) == 1) {
            const two = b.take(1) == 1;
            lengths[b.take(if (b.take(1) == 1) 8 else 1)] = 1;
            if (two) lengths[b.take(8)] = 1;
            return .init(d.arena, lengths[0..count]);
        }
        const order = [19]u8{
            17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
        };
        var of_lengths: [19]u4 = @splat(0);
        for (order[0 .. b.take(4) + 4]) |symbol| of_lengths[symbol] = @intCast(b.take(3));
        // Not kept: `lengths` is all it is for.
        const length_code: Code = try .init(d.arena, &of_lengths);
        // How many are read; the symbols after them have no code.
        var left: usize = count;
        if (b.take(1) == 1) {
            const bits: u5 = @intCast(2 + 2 * b.take(3));
            left = 2 + b.take(bits);
            if (left > count) return error.InvalidImage;
        }
        var i: usize = 0;
        var previous: u4 = 8;
        while (i < count and left > 0) : (left -= 1) {
            const len = length_code.read(b);
            if (len < 16) {
                lengths[i] = @intCast(len);
                if (len > 0) previous = @intCast(len);
                i += 1;
                continue;
            }
            const run = switch (len) {
                16 => 3 + b.take(2),
                17 => 3 + b.take(3),
                else => 11 + b.take(7),
            };
            if (run > count - i) return error.InvalidImage;
            @memset(lengths[i..][0..run], if (len == 16) previous else 0);
            i += run;
        }
        return .init(d.arena, lengths[0..count]);
    }
};

/// How many tiles of `1 << bits` cover `len`.
fn shrink(len: usize, bits: u4) usize {
    return (len + (@as(usize, 1) << bits) - 1) >> bits;
}

fn hash(pixel: u32, bits: u5) usize {
    return pixel *% 0x1e35a7bd >> @intCast(32 - @as(u6, bits));
}

/// How far back a coded distance goes: the first 120 are of the pixels around it.
fn distance(coded: usize, width: usize) usize {
    if (coded > near.len) return coded - near.len;
    const place = near[coded - 1];
    // To the right in the rows above, it may come out beyond it in a narrow picture.
    return @max(1, (place >> 4) * width + 8 -| (place & 0xf));
}

/// The sums of two pixels' channels, each without a carry to the next.
fn add(a: u32, b: u32) u32 {
    return (((a & 0xff00ff00) +% (b & 0xff00ff00)) & 0xff00ff00) |
        (((a & 0x00ff00ff) + (b & 0x00ff00ff)) & 0x00ff00ff);
}

/// The means of two pixels' channels, rounded down.
fn mean(a: u32, b: u32) u32 {
    return (((a ^ b) & 0xfefefefe) >> 1) + (a & b);
}

fn undoPredict(out: []u32, width: usize, tiles: *const Lossless.Tiles) void {
    out[0] = add(out[0], 0xff000000);
    for (out[1..width], out[0 .. width - 1]) |*p, left| p.* = add(p.*, left);
    var i = width;
    while (i < out.len) : (i += 1) {
        const x = i % width;
        const top = out[i - width];
        if (x == 0) {
            out[i] = add(out[i], top);
            continue;
        }
        const left = out[i - 1];
        // At the right edge, the first of this very row, as the next in memory.
        const top_right = out[i - width + 1];
        const top_left = out[i - width - 1];
        out[i] = add(out[i], switch (@as(u4, @truncate(tiles.at(x, i / width) >> 8))) {
            1 => left,
            2 => top,
            3 => top_right,
            4 => top_left,
            5 => mean(mean(left, top_right), top),
            6 => mean(left, top_left),
            7 => mean(left, top),
            8 => mean(top_left, top),
            9 => mean(top, top_right),
            10 => mean(mean(left, top_left), mean(top, top_right)),
            11 => nearer(left, top, top_left),
            12 => slope(left, top, top_left, .whole),
            13 => slope(mean(left, top), top_left, top_left, .half),
            else => 0xff000000,
        });
    }
}

/// Of `left` and `top`, the one nearer to what the three come to together.
fn nearer(left: u32, top: u32, top_left: u32) u32 {
    var sum: i32 = 0;
    for (channels(left), channels(top), channels(top_left)) |l, t, c| {
        sum += @as(i32, @intCast(@abs(l - c))) - @as(i32, @intCast(@abs(t - c)));
    }
    return if (sum <= 0) top else left;
}

/// `a` and what `b` is more than `c`; or `a`, and half of what it is more than `b`.
fn slope(a: u32, b: u32, c: u32, comptime part: enum { whole, half }) u32 {
    var out: [4]u8 = undefined;
    for (&out, channels(a), channels(b), channels(c)) |*to, x, y, z| to.* = clamp(switch (part) {
        .whole => x + y - z,
        .half => x + @divTrunc(x - y, 2),
    });
    return @bitCast(out);
}

/// A pixel's channels, in the order of memory.
fn channels(pixel: u32) [4]i32 {
    const bytes: [4]u8 = @bitCast(pixel);
    return .{ bytes[0], bytes[1], bytes[2], bytes[3] };
}

fn clamp(value: i32) u8 {
    return @intCast(std.math.clamp(value, 0, 255));
}

fn undoColors(out: []u32, width: usize, tiles: *const Lossless.Tiles) void {
    for (out, 0..) |*p, i| {
        const by = tiles.at(i % width, i / width);
        const green = p.* >> 8;
        const red = (p.* >> 16) +% share(by, green);
        const blue = p.* +% share(by >> 8, green) +% share(by >> 16, red);
        p.* = (p.* & 0xff00ff00) | (red & 0xff) << 16 | (blue & 0xff);
    }
}

/// `color` times `by`, both the signed lowest byte, in 32nds.
fn share(by: u32, color: u32) u32 {
    const a: i8 = @bitCast(@as(u8, @truncate(by)));
    const b: i8 = @bitCast(@as(u8, @truncate(color)));
    return @bitCast(@as(i32, a) * b >> 5);
}

fn undoPalette(
    arena: Allocator,
    in: []const u32,
    width: usize,
    height: usize,
    colors: *const [256]u32,
    together: u2,
) Allocator.Error![]u32 {
    const out = try arena.alloc(u32, width * height);
    const coded = shrink(width, together);
    const bits = @as(u4, 8) >> together;
    const mask = (@as(u32, 1) << bits) - 1;
    for (0..height) |y| {
        for (out[y * width ..][0..width], 0..) |*p, x| {
            const pixel = in[y * coded + (x >> together)] >> 8;
            const place = x & (@as(usize, 1) << together) - 1;
            // Numbers beyond the colors there are, are of transparent black.
            p.* = colors[pixel >> @intCast(place * bits) & mask];
        }
    }
    return out;
}

/// The places of the pixels nearest to one, each its rows above, and 8 less the columns to
/// its left.
const near = [120]u8{
    0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1a, 0x26, 0x2a,
    0x38, 0x05, 0x37, 0x39, 0x15, 0x1b, 0x36, 0x3a, 0x25, 0x2b, 0x48, 0x04,
    0x47, 0x49, 0x14, 0x1c, 0x35, 0x3b, 0x46, 0x4a, 0x24, 0x2c, 0x58, 0x45,
    0x4b, 0x34, 0x3c, 0x03, 0x57, 0x59, 0x13, 0x1d, 0x56, 0x5a, 0x23, 0x2d,
    0x44, 0x4c, 0x55, 0x5b, 0x33, 0x3d, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1e,
    0x66, 0x6a, 0x22, 0x2e, 0x54, 0x5c, 0x43, 0x4d, 0x65, 0x6b, 0x32, 0x3e,
    0x78, 0x01, 0x77, 0x79, 0x53, 0x5d, 0x11, 0x1f, 0x64, 0x6c, 0x42, 0x4e,
    0x76, 0x7a, 0x21, 0x2f, 0x75, 0x7b, 0x31, 0x3f, 0x63, 0x6d, 0x52, 0x5e,
    0x00, 0x74, 0x7c, 0x41, 0x4f, 0x10, 0x20, 0x62, 0x6e, 0x30, 0x73, 0x7d,
    0x51, 0x5f, 0x40, 0x72, 0x7e, 0x61, 0x6f, 0x50, 0x71, 0x7f, 0x60, 0x70,
};

const testing = std.testing;

/// testdata/webp: each file, its size, and the CRC-32 of its pixels as libwebp decodes them
/// (make.py there).
const files = [_]struct { []const u8, usize, usize, u32 }{
    .{ "lossless", 33, 35, 0x1fb2e06c },
    .{ "lossless_alpha", 33, 35, 0xef0936b8 },
    .{ "lossless_noise", 40, 16, 0xa135856b },
    .{ "lossless_2", 33, 35, 0xce4bc85a },
    .{ "lossless_4", 33, 35, 0x2268fef3 },
    .{ "lossless_16", 33, 35, 0xab79b73b },
    .{ "lossy", 33, 35, 0x30d6e573 },
    .{ "lossy_low", 33, 35, 0x8f0c6edf },
    .{ "lossy_simple", 33, 35, 0x38cc7c0b },
    .{ "lossy_alpha", 33, 35, 0x07c01336 },
    .{ "lossy_alpha_raw", 33, 35, 0x07c01336 },
    .{ "animated", 48, 42, 0x0887616f },
};

test "the pixels are libwebp's: lossless, lossy, alpha, and an animation's first frame" {
    inline for (files) |file| {
        const name, const width, const height, const crc = file;
        errdefer std.debug.print("{s}\n", .{name});
        const data = @embedFile("testdata/webp/" ++ name ++ ".webp");
        var img = try image.decode(testing.allocator, data);
        defer img.deinit(testing.allocator);
        try testing.expectEqual(.{ width, height }, .{ img.width, img.height });
        try testing.expectEqual(crc, std.hash.Crc32.hash(@ptrCast(img.pixels)));
    }
}

test "cut short or corrupted, an error or an image, never a crash" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(7);
    inline for (files) |file| {
        const original = @embedFile("testdata/webp/" ++ file[0] ++ ".webp");
        // The pictures end where their data does, but for an animation's second frame.
        for (0..@min(original.len, 400)) |n| {
            if (read(gpa, original[0..n])) |img| {
                var copy = img;
                copy.deinit(gpa);
            } else |err| try testing.expect(err != error.OutOfMemory);
        }
        var data = original.*;
        for (0..@min(data.len, 400)) |i| {
            const saved = data[i];
            data[i] = prng.random().int(u8);
            if (read(gpa, &data)) |img| {
                var copy = img;
                copy.deinit(gpa);
            } else |err| try testing.expect(err != error.OutOfMemory);
            data[i] = saved;
        }
    }
}

test "more than max_pixels is refused before it is allocated" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const gpa = failing.allocator();
    // 16384 on each side, lossless; and 16383, lossy.
    const lossless = "RIFF\x14\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\xff\xff\xff\x0f\x00";
    try testing.expectError(error.UnsupportedImage, read(gpa, lossless));
    const frame = "RIFF\x16\x00\x00\x00WEBPVP8 \x0a\x00\x00\x00\x10\x00\x00\x9d\x01\x2a";
    try testing.expectError(error.UnsupportedImage, read(gpa, frame ++ "\xff\x3f\xff\x3f"));
    // As many as may be, of a frame with too few bytes for them.
    const empty = frame ++ "\x00\x20\x00\x20";
    try testing.expectError(error.OutOfMemory, read(gpa, empty));
    try testing.expectError(error.InvalidImage, read(testing.allocator, empty));
}

test "a prefix code that is not complete, or says too much, is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidImage, Code.init(a, &.{ 1, 2, 0 }));
    try testing.expectError(error.InvalidImage, Code.init(a, &.{ 1, 1, 1 }));
    try testing.expectError(error.InvalidImage, Code.init(a, &.{ 0, 0 }));
    // One of 10 bits, past the table.
    const code: Code = try .init(a, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 10 });
    // Nine bits and a 0, then ten.
    var bits: Bits = .{ .data = "\xff\xfd\x0f" };
    try testing.expectEqual(9, code.read(&bits));
    try testing.expectEqual(10, code.read(&bits));
    try testing.expect(!bits.ended());
}
