//! The pictures of lossy WebP files: a VP8 key frame (RFC 6386), decoded to its three planes
//! and then to RGB as libwebp does it, chroma smoothed between samples, so the pixels are
//! the same. `webp` finds the frame in its file.
//!
//! Frames come from anywhere: sizes are checked before anything is allocated, and a frame
//! that ends too early is an error.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const Rgba = image.Rgba;
const DecodeError = image.DecodeError;

/// The size a frame's header gives; nothing else of the frame is checked.
pub fn size(data: []const u8) DecodeError![2]usize {
    if (data.len < 10 or !std.mem.eql(u8, data[3..6], "\x9d\x01\x2a")) return error.InvalidImage;
    // Only key frames, meant to be shown, make a picture; the top two bits of a side ask for
    // scaling, which no decoder does.
    if (data[0] & 1 != 0 or data[0] & 0x10 == 0) return error.InvalidImage;
    const width = std.mem.readInt(u16, data[6..8], .little) & 0x3fff;
    const height = std.mem.readInt(u16, data[8..10], .little) & 0x3fff;
    if (width == 0 or height == 0) return error.InvalidImage;
    return .{ width, height };
}

/// Decodes the frame into `pixels`, as many as `size` says, opaque.
pub fn decode(gpa: Allocator, data: []const u8, pixels: []Rgba) DecodeError!void {
    const width, const height = try size(data);
    std.debug.assert(pixels.len == width * height);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first_len: usize = std.mem.readInt(u24, data[0..3], .little) >> 5;
    const rest = data[10..];
    if (first_len > rest.len) return error.InvalidImage;
    var frame: Frame = .{
        .columns = (width + 15) / 16,
        .rows = (height + 15) / 16,
        .last_row = height - 1,
        .modes = .init(rest[0..first_len]),
        .y = undefined,
        .u = undefined,
        .v = undefined,
        .macroblocks = undefined,
    };
    // The modes of a macroblock take more than a bit, at the best of chances.
    if (frame.columns * frame.rows > first_len * 8) return error.InvalidImage;

    // The coefficients: the lengths of the partitions but the last, and the partitions, of
    // which each row of macroblocks reads the next.
    var partitions: [8]Bools = undefined;
    const count = try frame.readHeader();
    var lengths = rest[first_len..];
    if (lengths.len < 3 * (count - 1)) return error.InvalidImage;
    var coefficients = lengths[3 * (count - 1) ..];
    for (partitions[0 .. count - 1]) |*partition| {
        const len = std.mem.readInt(u24, lengths[0..3], .little);
        lengths = lengths[3..];
        if (len > coefficients.len) return error.InvalidImage;
        partition.* = .init(coefficients[0..len]);
        coefficients = coefficients[len..];
    }
    partitions[count - 1] = .init(coefficients);

    frame.y = try .init(arena, frame.columns * 16, frame.rows * 16);
    frame.u = try .init(arena, frame.columns * 8, frame.rows * 8);
    frame.v = try .init(arena, frame.columns * 8, frame.rows * 8);
    frame.macroblocks = try arena.alloc(Macroblock, frame.columns * frame.rows);
    try frame.reconstruct(arena, partitions[0..count]);
    if (frame.level > 0) frame.filter();
    for (0..height) |y| frame.toRgb(y, pixels[y * width ..][0..width]);
}

/// Reads bits coded arithmetically, each with the chance of its being 0, in 256ths.
const Bools = struct {
    data: []const u8,
    at: usize = 0,
    value: u64 = 0,
    /// The range less one, 127 to 254.
    range: u32 = 254,
    /// Bits of `value` read ahead of the eight being compared.
    ahead: i32 = -8,
    /// Bits were asked for after the last.
    ended: bool = false,

    fn init(data: []const u8) Bools {
        return .{ .data = data };
    }

    fn load(d: *Bools) void {
        while (d.ahead <= 40) : (d.ahead += 8) {
            if (d.at == d.data.len) break;
            d.value = d.value << 8 | d.data[d.at];
            d.at += 1;
        }
        if (d.ahead < 0) {
            d.ended = true;
            d.value <<= 8;
            d.ahead += 8;
        }
    }

    fn bit(d: *Bools, chance: u8) u1 {
        if (d.ahead < 0) d.load();
        const shift: u6 = @intCast(d.ahead);
        const split = d.range * chance >> 8;
        const one = d.value >> shift > split;
        var range = split + 1;
        if (one) {
            range = d.range - split;
            d.value -= @as(u64, split + 1) << shift;
        }
        const up: u5 = @intCast(@clz(range) - 24);
        d.range = (range << up) - 1;
        d.ahead -= up;
        return @intFromBool(one);
    }

    fn flag(d: *Bools) bool {
        return d.bit(128) == 1;
    }

    fn int(d: *Bools, bits: u4) i32 {
        var value: i32 = 0;
        for (0..bits) |_| value = value << 1 | d.bit(128);
        return value;
    }

    /// A number and then its sign.
    fn signed(d: *Bools, bits: u4) i32 {
        const value = d.int(bits);
        return if (d.flag()) -value else value;
    }

    /// `signed`, when a flag before it says that it is there; or 0.
    fn optional(d: *Bools, bits: u4) i32 {
        return if (d.flag()) d.signed(bits) else 0;
    }
};

/// Samples with a row above and a column to the left of the picture, which prediction reads
/// and the format gives values.
const Plane = struct {
    samples: []u8,
    stride: usize,

    fn init(arena: Allocator, width: usize, height: usize) Allocator.Error!Plane {
        const stride = width + 1;
        const plane: Plane = .{
            .samples = try arena.alloc(u8, stride * (height + 1)),
            .stride = stride,
        };
        @memset(plane.samples[0..stride], 127);
        for (1..height + 1) |y| plane.samples[y * stride] = 129;
        return plane;
    }

    /// Where the sample of the picture is in `samples`.
    fn at(plane: *const Plane, x: usize, y: usize) usize {
        return (y + 1) * plane.stride + x + 1;
    }
};

/// How a block is predicted from those around it. The order is the format's, in which `chances`
/// has its rows; whole macroblocks use the first four.
const Mode = enum(u4) {
    dc,
    true_motion,
    vertical,
    horizontal,
    right_down,
    vertical_right,
    left_down,
    vertical_left,
    horizontal_down,
    horizontal_up,
};

/// What the loop filter needs to know of a macroblock.
const Macroblock = struct {
    segment: u2,
    /// Predicted in blocks of 4 by 4 samples.
    split: bool,
    /// Has coefficients, or is split: edges inside it are filtered too.
    inner: bool,
};

/// What a macroblock leaves for the ones below and to the right of it.
const Context = struct {
    modes: [4]Mode = @splat(.dc),
    /// Whether the blocks at the edge had coefficients: of Y, U, V, and Y's averages.
    y: [4]u1 = @splat(0),
    u: [2]u1 = @splat(0),
    v: [2]u1 = @splat(0),
    average: u1 = 0,
};

/// What coefficients are multiplied by: the first, and the rest.
const Quantizers = struct {
    y: [2]i32,
    average: [2]i32,
    uv: [2]i32,
};

/// Coefficients of one block.
const Block = [16]i16;

const Frame = struct {
    columns: usize,
    rows: usize,
    /// The number of the picture's last row; the planes go on to the macroblock's end.
    last_row: usize,
    /// The first partition: the header, and each macroblock's modes.
    modes: Bools,
    y: Plane,
    u: Plane,
    v: Plane,
    macroblocks: []Macroblock,

    segmented: bool = false,
    segment_map: bool = false,
    segment_chances: [3]u8 = @splat(255),
    quantizers: [4]Quantizers = undefined,

    simple: bool = false,
    level: i32 = 0,
    sharpness: i32 = 0,
    /// The filter's level for each segment, and for split macroblocks in it.
    levels: [4][2]i32 = undefined,

    chances: [4][8][3][11]u8 = default_chances,
    /// The chance that a macroblock has coefficients, when some are marked as having none.
    skip_chance: ?u8 = null,

    /// Reads the header: into how many partitions the coefficients are divided.
    fn readHeader(f: *Frame) DecodeError!usize {
        const d = &f.modes;
        // The color space, and whether samples need no clamping: decoders clamp them anyway.
        _ = d.int(2);
        f.segmented = d.flag();
        var absolute = true;
        var segment_quantizers: [4]i32 = @splat(0);
        var segment_levels: [4]i32 = @splat(0);
        if (f.segmented) {
            f.segment_map = d.flag();
            if (d.flag()) {
                absolute = d.flag();
                for (&segment_quantizers) |*q| q.* = d.optional(7);
                for (&segment_levels) |*l| l.* = d.optional(6);
            }
            if (f.segment_map) for (&f.segment_chances) |*chance| {
                chance.* = if (d.flag()) @intCast(d.int(8)) else 255;
            };
        }
        f.simple = d.flag();
        f.level = d.int(6);
        f.sharpness = d.int(3);
        // By what is predicted from (key frames: the first), and by mode (the first: split).
        var deltas: [2][4]i32 = @splat(@splat(0));
        if (d.flag() and d.flag()) for (&deltas) |*row| {
            for (row) |*delta| delta.* = d.optional(6);
        };
        const count = @as(usize, 1) << @intCast(d.int(2));
        const base = d.int(7);
        const y_dc = d.optional(4);
        const average_dc = d.optional(4);
        const average_ac = d.optional(4);
        const uv_dc = d.optional(4);
        const uv_ac = d.optional(4);
        for (0..4) |i| {
            const q = if (!f.segmented) base else if (absolute)
                segment_quantizers[i]
            else
                base + segment_quantizers[i];
            f.quantizers[i] = .{
                .y = .{ step(&dc_steps, q + y_dc), step(&ac_steps, q) },
                .average = .{
                    step(&dc_steps, q + average_dc) * 2,
                    @max(8, @divTrunc(step(&ac_steps, q + average_ac) * 155, 100)),
                },
                .uv = .{ @min(132, step(&dc_steps, q + uv_dc)), step(&ac_steps, q + uv_ac) },
            };
            const level = if (!f.segmented) f.level else if (absolute)
                segment_levels[i]
            else
                f.level + segment_levels[i];
            for (&f.levels[i], 0..) |*l, split| {
                const delta = deltas[0][0] + if (split == 1) deltas[1][0] else 0;
                l.* = std.math.clamp(level + delta, 0, 63);
            }
        }
        // Whether later frames keep the chances, of which there are none.
        _ = d.flag();
        for (&f.chances, &update_chances) |*types, *updates| {
            for (types, updates) |*bands, *band_updates| {
                for (bands, band_updates) |*contexts, *context_updates| {
                    for (contexts, context_updates) |*chance, update| {
                        if (d.bit(update) == 1) chance.* = @intCast(d.int(8));
                    }
                }
            }
        }
        if (d.flag()) f.skip_chance = @intCast(d.int(8));
        if (d.ended) return error.InvalidImage;
        return count;
    }

    /// Decodes every macroblock, in rows, into the planes.
    fn reconstruct(f: *Frame, arena: Allocator, partitions: []Bools) DecodeError!void {
        const above = try arena.alloc(Context, f.columns);
        @memset(above, .{});
        for (0..f.rows) |row| {
            const coefficients = &partitions[row % partitions.len];
            var left: Context = .{};
            for (above, 0..) |*top, column| {
                try f.readMacroblock(coefficients, top, &left, column, row);
            }
            if (coefficients.ended or f.modes.ended) return error.InvalidImage;
        }
    }

    fn readMacroblock(
        f: *Frame,
        coefficients: *Bools,
        top: *Context,
        left: *Context,
        column: usize,
        row: usize,
    ) DecodeError!void {
        const d = &f.modes;
        var segment: u2 = 0;
        if (f.segment_map) {
            const high = d.bit(f.segment_chances[0]);
            segment = @as(u2, high) << 1 | d.bit(f.segment_chances[1 + @as(usize, high)]);
        }
        const skip = if (f.skip_chance) |chance| d.bit(chance) == 1 else false;
        const split = d.bit(145) == 0;
        var modes: [16]Mode = undefined;
        if (split) {
            for (&modes, 0..) |*mode, i| {
                const chances = &mode_chances[@backingInt(top.modes[i % 4])];
                mode.* = splitMode(d, &chances[@backingInt(left.modes[i / 4])]);
                top.modes[i % 4] = mode.*;
                left.modes[i / 4] = mode.*;
            }
        } else {
            modes[0] = if (d.bit(156) == 1)
                (if (d.bit(128) == 1) .true_motion else .horizontal)
            else if (d.bit(163) == 1) .vertical else .dc;
            top.modes = @splat(modes[0]);
            left.modes = top.modes;
        }
        const uv_mode: Mode = if (d.bit(142) == 0)
            .dc
        else if (d.bit(114) == 0)
            .vertical
        else if (d.bit(183) == 1) .true_motion else .horizontal;

        var blocks: [24]Block = @splat(@splat(0));
        var any = false;
        if (skip) {
            const average = .{ top.average, left.average };
            top.* = .{ .modes = top.modes };
            left.* = .{ .modes = left.modes };
            // A split macroblock has none, and leaves its neighbors' as it was.
            if (split) top.average, left.average = average;
        } else {
            any = f.residuals(coefficients, &f.quantizers[segment], split, top, left, &blocks);
        }
        f.macroblocks[row * f.columns + column] = .{
            .segment = segment,
            .split = split,
            .inner = split or any,
        };

        const y = f.y.at(column * 16, row * 16);
        if (split) {
            const right = f.aboveRight(column, row);
            for (modes, blocks[0..16], 0..) |mode, *block, i| {
                const x = i % 4;
                const at = y + x * 4 + (i / 4) * 4 * f.y.stride;
                // The samples above and to the right of the macroblock serve all of its rows.
                const above = f.y.samples[at + 4 - f.y.stride ..];
                const corner: [4]u8 = if (x == 3) right else above[0..4].*;
                predictSplit(&f.y, at, mode, corner);
                inverse(&f.y, at, block);
            }
        } else {
            predict(&f.y, y, 16, modes[0], column > 0, row > 0);
            for (blocks[0..16], 0..) |*block, i| {
                inverse(&f.y, y + i % 4 * 4 + (i / 4) * 4 * f.y.stride, block);
            }
        }
        for ([_]*const Plane{ &f.u, &f.v }, 0..) |plane, p| {
            const at = plane.at(column * 8, row * 8);
            predict(plane, at, 8, uv_mode, column > 0, row > 0);
            for (blocks[16 + 4 * p ..][0..4], 0..) |*block, i| {
                inverse(plane, at + i % 2 * 4 + (i / 2) * 4 * plane.stride, block);
            }
        }
    }

    /// The four samples above and to the right of a macroblock.
    fn aboveRight(f: *const Frame, column: usize, row: usize) [4]u8 {
        if (row == 0) return @splat(127);
        const at = f.y.at(column * 16 + 15, row * 16 - 1);
        if (column + 1 == f.columns) return @splat(f.y.samples[at]);
        return f.y.samples[at + 1 ..][0..4].*;
    }

    /// Reads a macroblock's coefficients, multiplied out, into its 16 blocks of Y and 4 each
    /// of U and V. Whether there were any.
    fn residuals(
        f: *const Frame,
        d: *Bools,
        quantizers: *const Quantizers,
        split: bool,
        top: *Context,
        left: *Context,
        blocks: *[24]Block,
    ) bool {
        var any = false;
        var kind: usize = 3;
        if (!split) {
            // The blocks' first coefficients are in a block of their own, coded once more.
            kind = 0;
            var averages: Block = @splat(0);
            const near = @as(usize, top.average) + left.average;
            const n = f.readBlock(d, 1, near, &quantizers.average, 0, &averages);
            top.average = @intFromBool(n > 0);
            left.average = top.average;
            if (n > 0) hadamard(&averages, blocks[0..16]);
            for (blocks[0..16]) |*b| any = any or b[0] != 0;
        }
        const first = @intFromBool(!split);
        for (blocks[0..16], 0..) |*b, i| {
            const above = &top.y[i % 4];
            const beside = &left.y[i / 4];
            const n = f.readBlock(d, kind, @as(usize, above.*) + beside.*, &quantizers.y, first, b);
            above.* = @intFromBool(n > first);
            beside.* = above.*;
            any = any or n > first;
        }
        for ([_]*[2]u1{ &top.u, &top.v }, [_]*[2]u1{ &left.u, &left.v }, 0..) |above, beside, p| {
            for (blocks[16 + 4 * p ..][0..4], 0..) |*b, i| {
                const near = @as(usize, above[i % 2]) + beside[i / 2];
                const n = f.readBlock(d, 2, near, &quantizers.uv, 0, b);
                above[i % 2] = @intFromBool(n > 0);
                beside[i / 2] = above[i % 2];
                any = any or n > 0;
            }
        }
        return any;
    }

    /// Reads one block's coefficients from number `first`; where the last one read ends.
    fn readBlock(
        f: *const Frame,
        d: *Bools,
        kind: usize,
        near: usize,
        quantizers: *const [2]i32,
        first: usize,
        out: *Block,
    ) usize {
        const bands = &f.chances[kind];
        var n = first;
        var p = &bands[band_of[n]][near];
        while (n < 16) {
            if (d.bit(p[0]) == 0) return n;
            while (d.bit(p[1]) == 0) {
                n += 1;
                if (n == 16) return 16;
                p = &bands[band_of[n]][0];
            }
            const large = d.bit(p[2]) == 1;
            const value: i32 = if (large) largeValue(d, p) else 1;
            const signed = if (d.flag()) -value else value;
            // Nonsense may not fit; what is left of it is as good as any other.
            out[zigzag[n]] = @truncate(signed * quantizers[@intFromBool(n > 0)]);
            n += 1;
            if (n < 16) p = &bands[band_of[n]][if (large) 2 else 1];
        }
        return 16;
    }

    /// Smooths the edges between blocks, macroblock after macroblock.
    fn filter(f: *Frame) void {
        for (f.macroblocks, 0..) |mb, i| {
            const level = f.levels[mb.segment][@intFromBool(mb.split)];
            if (level == 0) continue;
            const column = i % f.columns;
            const row = i / f.columns;
            var inside = level;
            if (f.sharpness > 0) {
                inside >>= if (f.sharpness > 4) 2 else 1;
                inside = @min(inside, 9 - f.sharpness);
            }
            inside = @max(inside, 1);
            const edge: Edge = .{
                .limit = 2 * (2 * level + inside) + 1,
                .inside = inside,
                .steep = if (level >= 40) 2 else if (level >= 15) 1 else 0,
            };
            // The macroblock's own edges are filtered at more of a difference.
            var outer = edge;
            outer.limit += 8;
            const planes = [_]struct { *const Plane, usize }{
                .{ &f.y, 16 }, .{ &f.u, 8 }, .{ &f.v, 8 },
            };
            for (planes[0..if (f.simple) 1 else 3]) |entry| {
                const plane, const side = entry;
                const at = plane.at(column * side, row * side);
                const s = plane.samples;
                const stride = plane.stride;
                const kinds: [2]Edge.Kind = if (f.simple)
                    .{ .simple, .simple }
                else
                    .{ .macroblock, .inner };
                if (column > 0) outer.filter(kinds[0], s, at, 1, stride, side);
                if (mb.inner) {
                    var x: usize = 4;
                    while (x < side) : (x += 4) edge.filter(kinds[1], s, at + x, 1, stride, side);
                }
                if (row > 0) outer.filter(kinds[0], s, at, stride, 1, side);
                if (mb.inner) {
                    var y: usize = 4;
                    while (y < side) : (y += 4) {
                        edge.filter(kinds[1], s, at + y * stride, stride, 1, side);
                    }
                }
            }
        }
    }

    /// Row `y` of the picture. Each pixel's chroma is taken from the four samples around it,
    /// nine parts of the nearest, three of the two next, and one of the last, rounded as
    /// libwebp's "fancy" upsampling rounds.
    fn toRgb(f: *const Frame, y: usize, out: []Rgba) void {
        const last_x = (out.len - 1) / 2;
        const near_y = y / 2;
        // The picture ends in the middle of a macroblock, and so may its samples.
        const next_y = if (y % 2 == 0) near_y -| 1 else @min(near_y + 1, f.last_row / 2);
        const luma = f.y.samples[f.y.at(0, y)..];
        for (out, 0..) |*pixel, x| {
            const near_x = x / 2;
            const next_x = if (x % 2 == 0) near_x -| 1 else @min(near_x + 1, last_x);
            var uv: [2]i32 = undefined;
            for (&uv, [_]*const Plane{ &f.u, &f.v }) |*value, plane| {
                const near = plane.samples[plane.at(0, near_y)..];
                const next = plane.samples[plane.at(0, next_y)..];
                const nearest: i32 = near[near_x];
                const beside = 3 * (@as(i32, near[next_x]) + next[near_x]);
                value.* = ((nearest + beside + next[next_x] + 8 >> 3) + nearest) >> 1;
            }
            const l = @as(i32, luma[x]) * 19077 >> 8;
            const u, const v = uv;
            pixel.* = .{
                .r = channel(l + (v * 26149 >> 8) - 14234),
                .g = channel(l - (u * 6419 >> 8) - (v * 13320 >> 8) + 8708),
                .b = channel(l + (u * 33050 >> 8) - 17685),
            };
        }
    }
};

/// An 8-bit channel, of six more bits of fraction.
fn channel(value: i32) u8 {
    return clamp(value >> 6);
}

fn clamp(value: i32) u8 {
    return @intCast(std.math.clamp(value, 0, 255));
}

fn step(table: *const [128]u16, q: i32) i32 {
    return table[@intCast(std.math.clamp(q, 0, 127))];
}

/// Reads the mode of a block of a split macroblock.
fn splitMode(d: *Bools, p: *const [9]u8) Mode {
    if (d.bit(p[0]) == 0) return .dc;
    if (d.bit(p[1]) == 0) return .true_motion;
    if (d.bit(p[2]) == 0) return .vertical;
    if (d.bit(p[3]) == 0) {
        if (d.bit(p[4]) == 0) return .horizontal;
        return if (d.bit(p[5]) == 0) .right_down else .vertical_right;
    }
    if (d.bit(p[6]) == 0) return .left_down;
    if (d.bit(p[7]) == 0) return .vertical_left;
    return if (d.bit(p[8]) == 0) .horizontal_down else .horizontal_up;
}

/// A coefficient of 2 or more: small ones by a tree, the others as a class and bits more.
fn largeValue(d: *Bools, p: *const [11]u8) i32 {
    if (d.bit(p[3]) == 0) {
        if (d.bit(p[4]) == 0) return 2;
        return 3 + @as(i32, d.bit(p[5]));
    }
    if (d.bit(p[6]) == 0) {
        if (d.bit(p[7]) == 0) return 5 + @as(i32, d.bit(159));
        const high = 2 * @as(i32, d.bit(165));
        return 7 + high + d.bit(145);
    }
    const high: usize = d.bit(p[8]);
    const class = 2 * high + d.bit(p[9 + high]);
    const chances: []const u8 = switch (class) {
        0 => &.{ 173, 148, 140 },
        1 => &.{ 176, 155, 140, 135 },
        2 => &.{ 180, 157, 141, 134, 130 },
        else => &.{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 },
    };
    var value: i32 = 0;
    for (chances) |chance| value = value << 1 | d.bit(chance);
    return value + 3 + (@as(i32, 8) << @intCast(class));
}

/// Predicts a square of `side` samples from the row above it and the column to its left.
fn predict(plane: *const Plane, at: usize, side: usize, mode: Mode, left: bool, top: bool) void {
    const s = plane.samples;
    const stride = plane.stride;
    const above = s[at - stride ..][0..side];
    switch (mode) {
        .dc => {
            // Of the edges the picture has; the made-up ones do not count.
            var sum: usize = 0;
            var count: usize = 0;
            if (top) {
                for (above) |v| sum += v;
                count += side;
            }
            if (left) {
                for (0..side) |y| sum += s[at + y * stride - 1];
                count += side;
            }
            const mean: u8 = if (count == 0) 128 else @intCast((sum + count / 2) / count);
            for (0..side) |y| @memset(s[at + y * stride ..][0..side], mean);
        },
        .vertical => for (0..side) |y| @memcpy(s[at + y * stride ..][0..side], above),
        .horizontal => for (0..side) |y| {
            const line = at + y * stride;
            @memset(s[line..][0..side], s[line - 1]);
        },
        else => trueMotion(plane, at, side),
    }
}

/// The row above, moved by as much as the column to the left differs from its corner.
fn trueMotion(plane: *const Plane, at: usize, side: usize) void {
    const s = plane.samples;
    const above = at - plane.stride;
    for (0..side) |y| {
        const line = at + y * plane.stride;
        const by = @as(i32, s[line - 1]) - s[above - 1];
        for (0..side) |x| s[line + x] = clamp(s[above + x] + by);
    }
}

/// Predicts a block of 4 by 4 samples; `right` is above it and to its right.
fn predictSplit(plane: *const Plane, at: usize, mode: Mode, right: [4]u8) void {
    const s = plane.samples;
    const stride = plane.stride;
    // The samples around the block, from the lowest on the left up to the corner (5) and on
    // to the right (6 to 13), the two ends once more.
    var e: [15]u8 = undefined;
    for (0..4) |y| e[4 - y] = s[at + y * stride - 1];
    e[0] = e[1];
    @memcpy(e[5..10], s[at - stride - 1 ..][0..5]);
    e[10..14].* = right;
    e[14] = e[13];
    const mean = struct {
        /// The mean of number `i` and the next.
        fn two(edge: *const [15]u8, i: usize) u8 {
            return @intCast((@as(u32, edge[i]) + edge[i + 1] + 1) / 2);
        }
        /// The mean around number `i`, which counts twice.
        fn three(edge: *const [15]u8, i: usize) u8 {
            return @intCast((@as(u32, edge[i - 1]) + 2 * @as(u32, edge[i]) + edge[i + 1] + 2) / 4);
        }
    };
    const two = mean.two;
    const three = mean.three;
    var out: [4][4]u8 = undefined;
    switch (mode) {
        .dc => {
            var sum: u32 = 4;
            for (e[1..5]) |v| sum += v;
            for (e[6..10]) |v| sum += v;
            out = @splat(@splat(@intCast(sum / 8)));
        },
        .true_motion => return trueMotion(plane, at, 4),
        .vertical => for (0..4) |x| {
            for (&out) |*line| line[x] = three(&e, 6 + x);
        },
        .horizontal => for (&out, 0..) |*line, y| {
            line.* = @splat(three(&e, 4 - y));
        },
        .right_down => for (&out, 0..) |*line, y| {
            for (line, 0..) |*v, x| v.* = three(&e, 5 + x - y);
        },
        .left_down => for (&out, 0..) |*line, y| {
            for (line, 0..) |*v, x| v.* = three(&e, 7 + x + y);
        },
        .vertical_right => {
            for (0..4) |x| out[0][x] = two(&e, 5 + x);
            for (0..4) |x| out[1][x] = three(&e, 5 + x);
            out[2] = .{ three(&e, 4), out[0][0], out[0][1], out[0][2] };
            out[3] = .{ three(&e, 3), out[1][0], out[1][1], out[1][2] };
        },
        .vertical_left => {
            for (0..4) |x| out[0][x] = two(&e, 6 + x);
            for (0..4) |x| out[1][x] = three(&e, 7 + x);
            out[2] = .{ out[0][1], out[0][2], out[0][3], three(&e, 11) };
            out[3] = .{ out[1][1], out[1][2], out[1][3], three(&e, 12) };
        },
        .horizontal_down => {
            out[0] = .{ two(&e, 4), three(&e, 5), three(&e, 6), three(&e, 7) };
            for (1..4) |y| out[y] = .{
                two(&e, 4 - y), three(&e, 5 - y), out[y - 1][0], out[y - 1][1],
            };
        },
        .horizontal_up => for (&out, 0..) |*line, y| {
            for (line, 0..) |*v, x| {
                const along = x + 2 * y;
                const i = along / 2;
                v.* = if (i > 2) e[1] else if (along % 2 == 0) two(&e, 3 - i) else three(&e, 3 - i);
            }
        },
    }
    for (out, 0..) |line, y| s[at + y * stride ..][0..4].* = line;
}

/// Undoes the transform of the 16 blocks' first coefficients.
fn hadamard(in: *const Block, blocks: *[16]Block) void {
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a = @as(i32, in[i]) + in[12 + i];
        const b = @as(i32, in[4 + i]) + in[8 + i];
        const c = @as(i32, in[4 + i]) - in[8 + i];
        const d = @as(i32, in[i]) - in[12 + i];
        t[i] = a + b;
        t[4 + i] = d + c;
        t[8 + i] = a - b;
        t[12 + i] = d - c;
    }
    for (0..4) |i| {
        const row = t[4 * i ..][0..4];
        const a = row[0] + 3 + row[3];
        const b = row[1] + row[2];
        const c = row[1] - row[2];
        const d = row[0] + 3 - row[3];
        for ([4]i32{ a + b, d + c, a - b, d - c }, 0..) |v, k| {
            blocks[4 * i + k][0] = @truncate(v >> 3);
        }
    }
}

/// Undoes a block's cosine transform, and adds it to the prediction.
fn inverse(plane: *const Plane, at: usize, in: *const Block) void {
    if (std.mem.allEqual(i16, in, 0)) return;
    const turn = struct {
        fn turn(a: i32, b: i32, c: i32, d: i32) [4]i32 {
            const even = a + c;
            const odd = a - c;
            // Wrapping: coefficients no encoder writes are too large for this.
            const e = (b *% 35468 >> 16) - (d *% 20091 >> 16) - d;
            const f = (b *% 20091 >> 16) + b + (d *% 35468 >> 16);
            return .{ even + f, odd + e, odd - e, even - f };
        }
    }.turn;
    var t: [4][4]i32 = undefined;
    for (&t, 0..) |*column, i| column.* = turn(in[i], in[4 + i], in[8 + i], in[12 + i]);
    for (0..4) |y| {
        const line = plane.samples[at + y * plane.stride ..][0..4];
        const row = turn(t[0][y] + 4, t[1][y], t[2][y], t[3][y]);
        for (line, row) |*v, add| v.* = clamp(v.* + (add >> 3));
    }
}

test inverse {
    // The largest coefficients there are: any samples will do, but no overflow.
    for ([_]i16{ std.math.minInt(i16), std.math.maxInt(i16) }) |v| {
        var samples: [16]u8 = @splat(128);
        inverse(&.{ .samples = &samples, .stride = 4 }, 0, &@as(Block, @splat(v)));
    }
}

/// How an edge between blocks is filtered.
const Edge = struct {
    /// The most the samples at the edge may differ to be filtered, twice and one more.
    limit: i32,
    /// The most the ones next to each other on either side may.
    inside: i32,
    /// Above this difference next to the edge, only the two samples at it change.
    steep: i32,

    const Kind = enum { simple, macroblock, inner };

    /// Filters `count` places `along` each other, each `across` the edge before `start`.
    fn filter(
        edge: *const Edge,
        kind: Kind,
        s: []u8,
        start: usize,
        across: usize,
        along: usize,
        count: usize,
    ) void {
        for (0..count) |i| {
            const at = start + i * along;
            const p1: i32 = s[at - 2 * across];
            const p0: i32 = s[at - across];
            const q0: i32 = s[at];
            const q1: i32 = s[at + across];
            if (4 * dif(p0, q0) + dif(p1, q1) > edge.limit) continue;
            var steep = true;
            if (kind != .simple) {
                const p3: i32 = s[at - 4 * across];
                const p2: i32 = s[at - 3 * across];
                const q2: i32 = s[at + 2 * across];
                const q3: i32 = s[at + 3 * across];
                if (dif(p3, p2) > edge.inside or dif(p2, p1) > edge.inside or
                    dif(p1, p0) > edge.inside or dif(q3, q2) > edge.inside or
                    dif(q2, q1) > edge.inside or dif(q1, q0) > edge.inside) continue;
                steep = dif(p1, p0) > edge.steep or dif(q1, q0) > edge.steep;
                if (!steep and kind == .macroblock) {
                    const a = signed8(3 * (q0 - p0) + signed8(p1 - q1));
                    for ([3]i32{ 27, 18, 9 }, [3][2]i32{
                        .{ p0, q0 }, .{ p1, q1 }, .{ p2, q2 },
                    }, 0..) |weight, pair, k| {
                        const by = weight * a + 63 >> 7;
                        s[at - (k + 1) * across] = clamp(pair[0] + by);
                        s[at + k * across] = clamp(pair[1] - by);
                    }
                    continue;
                }
            }
            const a = 3 * (q0 - p0) + if (steep) signed8(p1 - q1) else 0;
            const up = std.math.clamp(a + 4 >> 3, -16, 15);
            const down = std.math.clamp(a + 3 >> 3, -16, 15);
            s[at - across] = clamp(p0 + down);
            s[at] = clamp(q0 - up);
            if (steep) continue;
            const half = up + 1 >> 1;
            s[at - 2 * across] = clamp(p1 + half);
            s[at + across] = clamp(q1 - half);
        }
    }

    fn dif(a: i32, b: i32) i32 {
        return @intCast(@abs(a - b));
    }

    fn signed8(v: i32) i32 {
        return std.math.clamp(v, -128, 127);
    }
};

const zigzag = [16]u4{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
/// The row of chances each coefficient of a block has.
const band_of = [16]u3{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7 };

/// What a block's first coefficient is multiplied by, by quantizer.
const dc_steps = [128]u16{
    4,   5,   6,   7,   8,   9,   10,  10,  11,  12,  13,  14,  15,  16,  17,  17,
    18,  19,  20,  20,  21,  21,  22,  22,  23,  23,  24,  25,  25,  26,  27,  28,
    29,  30,  31,  32,  33,  34,  35,  36,  37,  37,  38,  39,  40,  41,  42,  43,
    44,  45,  46,  46,  47,  48,  49,  50,  51,  52,  53,  54,  55,  56,  57,  58,
    59,  60,  61,  62,  63,  64,  65,  66,  67,  68,  69,  70,  71,  72,  73,  74,
    75,  76,  76,  77,  78,  79,  80,  81,  82,  83,  84,  85,  86,  87,  88,  89,
    91,  93,  95,  96,  98,  100, 101, 102, 104, 106, 108, 110, 112, 114, 116, 118,
    122, 124, 126, 128, 130, 132, 134, 136, 138, 140, 143, 145, 148, 151, 154, 157,
};

/// What its others are.
const ac_steps = [128]u16{
    4,   5,   6,   7,   8,   9,   10,  11,  12,  13,  14,  15,  16,  17,  18,  19,
    20,  21,  22,  23,  24,  25,  26,  27,  28,  29,  30,  31,  32,  33,  34,  35,
    36,  37,  38,  39,  40,  41,  42,  43,  44,  45,  46,  47,  48,  49,  50,  51,
    52,  53,  54,  55,  56,  57,  58,  60,  62,  64,  66,  68,  70,  72,  74,  76,
    78,  80,  82,  84,  86,  88,  90,  92,  94,  96,  98,  100, 102, 104, 106, 108,
    110, 112, 114, 116, 119, 122, 125, 128, 131, 134, 137, 140, 143, 146, 149, 152,
    155, 158, 161, 164, 167, 170, 173, 177, 181, 185, 189, 193, 197, 201, 205, 209,
    213, 217, 221, 225, 229, 234, 239, 245, 249, 254, 259, 264, 269, 274, 279, 284,
};

/// The chances of a split block's mode, by the modes above it and to its left.
const mode_chances = [10][10][9]u8{
    .{
        .{ 231, 120, 48, 89, 115, 113, 120, 152, 112 },
        .{ 152, 179, 64, 126, 170, 118, 46, 70, 95 },
        .{ 175, 69, 143, 80, 85, 82, 72, 155, 103 },
        .{ 56, 58, 10, 171, 218, 189, 17, 13, 152 },
        .{ 114, 26, 17, 163, 44, 195, 21, 10, 173 },
        .{ 121, 24, 80, 195, 26, 62, 44, 64, 85 },
        .{ 144, 71, 10, 38, 171, 213, 144, 34, 26 },
        .{ 170, 46, 55, 19, 136, 160, 33, 206, 71 },
        .{ 63, 20, 8, 114, 114, 208, 12, 9, 226 },
        .{ 81, 40, 11, 96, 182, 84, 29, 16, 36 },
    },
    .{
        .{ 134, 183, 89, 137, 98, 101, 106, 165, 148 },
        .{ 72, 187, 100, 130, 157, 111, 32, 75, 80 },
        .{ 66, 102, 167, 99, 74, 62, 40, 234, 128 },
        .{ 41, 53, 9, 178, 241, 141, 26, 8, 107 },
        .{ 74, 43, 26, 146, 73, 166, 49, 23, 157 },
        .{ 65, 38, 105, 160, 51, 52, 31, 115, 128 },
        .{ 104, 79, 12, 27, 217, 255, 87, 17, 7 },
        .{ 87, 68, 71, 44, 114, 51, 15, 186, 23 },
        .{ 47, 41, 14, 110, 182, 183, 21, 17, 194 },
        .{ 66, 45, 25, 102, 197, 189, 23, 18, 22 },
    },
    .{
        .{ 88, 88, 147, 150, 42, 46, 45, 196, 205 },
        .{ 43, 97, 183, 117, 85, 38, 35, 179, 61 },
        .{ 39, 53, 200, 87, 26, 21, 43, 232, 171 },
        .{ 56, 34, 51, 104, 114, 102, 29, 93, 77 },
        .{ 39, 28, 85, 171, 58, 165, 90, 98, 64 },
        .{ 34, 22, 116, 206, 23, 34, 43, 166, 73 },
        .{ 107, 54, 32, 26, 51, 1, 81, 43, 31 },
        .{ 68, 25, 106, 22, 64, 171, 36, 225, 114 },
        .{ 34, 19, 21, 102, 132, 188, 16, 76, 124 },
        .{ 62, 18, 78, 95, 85, 57, 50, 48, 51 },
    },
    .{
        .{ 193, 101, 35, 159, 215, 111, 89, 46, 111 },
        .{ 60, 148, 31, 172, 219, 228, 21, 18, 111 },
        .{ 112, 113, 77, 85, 179, 255, 38, 120, 114 },
        .{ 40, 42, 1, 196, 245, 209, 10, 25, 109 },
        .{ 88, 43, 29, 140, 166, 213, 37, 43, 154 },
        .{ 61, 63, 30, 155, 67, 45, 68, 1, 209 },
        .{ 100, 80, 8, 43, 154, 1, 51, 26, 71 },
        .{ 142, 78, 78, 16, 255, 128, 34, 197, 171 },
        .{ 41, 40, 5, 102, 211, 183, 4, 1, 221 },
        .{ 51, 50, 17, 168, 209, 192, 23, 25, 82 },
    },
    .{
        .{ 138, 31, 36, 171, 27, 166, 38, 44, 229 },
        .{ 67, 87, 58, 169, 82, 115, 26, 59, 179 },
        .{ 63, 59, 90, 180, 59, 166, 93, 73, 154 },
        .{ 40, 40, 21, 116, 143, 209, 34, 39, 175 },
        .{ 47, 15, 16, 183, 34, 223, 49, 45, 183 },
        .{ 46, 17, 33, 183, 6, 98, 15, 32, 183 },
        .{ 57, 46, 22, 24, 128, 1, 54, 17, 37 },
        .{ 65, 32, 73, 115, 28, 128, 23, 128, 205 },
        .{ 40, 3, 9, 115, 51, 192, 18, 6, 223 },
        .{ 87, 37, 9, 115, 59, 77, 64, 21, 47 },
    },
    .{
        .{ 104, 55, 44, 218, 9, 54, 53, 130, 226 },
        .{ 64, 90, 70, 205, 40, 41, 23, 26, 57 },
        .{ 54, 57, 112, 184, 5, 41, 38, 166, 213 },
        .{ 30, 34, 26, 133, 152, 116, 10, 32, 134 },
        .{ 39, 19, 53, 221, 26, 114, 32, 73, 255 },
        .{ 31, 9, 65, 234, 2, 15, 1, 118, 73 },
        .{ 75, 32, 12, 51, 192, 255, 160, 43, 51 },
        .{ 88, 31, 35, 67, 102, 85, 55, 186, 85 },
        .{ 56, 21, 23, 111, 59, 205, 45, 37, 192 },
        .{ 55, 38, 70, 124, 73, 102, 1, 34, 98 },
    },
    .{
        .{ 125, 98, 42, 88, 104, 85, 117, 175, 82 },
        .{ 95, 84, 53, 89, 128, 100, 113, 101, 45 },
        .{ 75, 79, 123, 47, 51, 128, 81, 171, 1 },
        .{ 57, 17, 5, 71, 102, 57, 53, 41, 49 },
        .{ 38, 33, 13, 121, 57, 73, 26, 1, 85 },
        .{ 41, 10, 67, 138, 77, 110, 90, 47, 114 },
        .{ 115, 21, 2, 10, 102, 255, 166, 23, 6 },
        .{ 101, 29, 16, 10, 85, 128, 101, 196, 26 },
        .{ 57, 18, 10, 102, 102, 213, 34, 20, 43 },
        .{ 117, 20, 15, 36, 163, 128, 68, 1, 26 },
    },
    .{
        .{ 102, 61, 71, 37, 34, 53, 31, 243, 192 },
        .{ 69, 60, 71, 38, 73, 119, 28, 222, 37 },
        .{ 68, 45, 128, 34, 1, 47, 11, 245, 171 },
        .{ 62, 17, 19, 70, 146, 85, 55, 62, 70 },
        .{ 37, 43, 37, 154, 100, 163, 85, 160, 1 },
        .{ 63, 9, 92, 136, 28, 64, 32, 201, 85 },
        .{ 75, 15, 9, 9, 64, 255, 184, 119, 16 },
        .{ 86, 6, 28, 5, 64, 255, 25, 248, 1 },
        .{ 56, 8, 17, 132, 137, 255, 55, 116, 128 },
        .{ 58, 15, 20, 82, 135, 57, 26, 121, 40 },
    },
    .{
        .{ 164, 50, 31, 137, 154, 133, 25, 35, 218 },
        .{ 51, 103, 44, 131, 131, 123, 31, 6, 158 },
        .{ 86, 40, 64, 135, 148, 224, 45, 183, 128 },
        .{ 22, 26, 17, 131, 240, 154, 14, 1, 209 },
        .{ 45, 16, 21, 91, 64, 222, 7, 1, 197 },
        .{ 56, 21, 39, 155, 60, 138, 23, 102, 213 },
        .{ 83, 12, 13, 54, 192, 255, 68, 47, 28 },
        .{ 85, 26, 85, 85, 128, 128, 32, 146, 171 },
        .{ 18, 11, 7, 63, 144, 171, 4, 4, 246 },
        .{ 35, 27, 10, 146, 174, 171, 12, 26, 128 },
    },
    .{
        .{ 190, 80, 35, 99, 180, 80, 126, 54, 45 },
        .{ 85, 126, 47, 87, 176, 51, 41, 20, 32 },
        .{ 101, 75, 128, 139, 118, 146, 116, 128, 85 },
        .{ 56, 41, 15, 176, 236, 85, 37, 9, 62 },
        .{ 71, 30, 17, 119, 118, 255, 17, 18, 138 },
        .{ 101, 38, 60, 138, 55, 70, 43, 26, 142 },
        .{ 146, 36, 19, 30, 171, 255, 97, 27, 20 },
        .{ 138, 45, 61, 62, 219, 1, 81, 188, 64 },
        .{ 32, 41, 20, 117, 151, 142, 20, 21, 163 },
        .{ 112, 19, 12, 61, 195, 128, 48, 4, 24 },
    },
};

/// The chances of coefficients: by kind of block, band, and what the ones near it were.
const default_chances = [4][8][3][11]u8{
    .{
        .{
            .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 253, 136, 254, 255, 228, 219, 128, 128, 128, 128, 128 },
            .{ 189, 129, 242, 255, 227, 213, 255, 219, 128, 128, 128 },
            .{ 106, 126, 227, 252, 214, 209, 255, 255, 128, 128, 128 },
        },
        .{
            .{ 1, 98, 248, 255, 236, 226, 255, 255, 128, 128, 128 },
            .{ 181, 133, 238, 254, 221, 234, 255, 154, 128, 128, 128 },
            .{ 78, 134, 202, 247, 198, 180, 255, 219, 128, 128, 128 },
        },
        .{
            .{ 1, 185, 249, 255, 243, 255, 128, 128, 128, 128, 128 },
            .{ 184, 150, 247, 255, 236, 224, 128, 128, 128, 128, 128 },
            .{ 77, 110, 216, 255, 236, 230, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 1, 101, 251, 255, 241, 255, 128, 128, 128, 128, 128 },
            .{ 170, 139, 241, 252, 236, 209, 255, 255, 128, 128, 128 },
            .{ 37, 116, 196, 243, 228, 255, 255, 255, 128, 128, 128 },
        },
        .{
            .{ 1, 204, 254, 255, 245, 255, 128, 128, 128, 128, 128 },
            .{ 207, 160, 250, 255, 238, 128, 128, 128, 128, 128, 128 },
            .{ 102, 103, 231, 255, 211, 171, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 1, 152, 252, 255, 240, 255, 128, 128, 128, 128, 128 },
            .{ 177, 135, 243, 255, 234, 225, 128, 128, 128, 128, 128 },
            .{ 80, 129, 211, 255, 194, 224, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 1, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 246, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 255, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 },
        },
    },
    .{
        .{
            .{ 198, 35, 237, 223, 193, 187, 162, 160, 145, 155, 62 },
            .{ 131, 45, 198, 221, 172, 176, 220, 157, 252, 221, 1 },
            .{ 68, 47, 146, 208, 149, 167, 221, 162, 255, 223, 128 },
        },
        .{
            .{ 1, 149, 241, 255, 221, 224, 255, 255, 128, 128, 128 },
            .{ 184, 141, 234, 253, 222, 220, 255, 199, 128, 128, 128 },
            .{ 81, 99, 181, 242, 176, 190, 249, 202, 255, 255, 128 },
        },
        .{
            .{ 1, 129, 232, 253, 214, 197, 242, 196, 255, 255, 128 },
            .{ 99, 121, 210, 250, 201, 198, 255, 202, 128, 128, 128 },
            .{ 23, 91, 163, 242, 170, 187, 247, 210, 255, 255, 128 },
        },
        .{
            .{ 1, 200, 246, 255, 234, 255, 128, 128, 128, 128, 128 },
            .{ 109, 178, 241, 255, 231, 245, 255, 255, 128, 128, 128 },
            .{ 44, 130, 201, 253, 205, 192, 255, 255, 128, 128, 128 },
        },
        .{
            .{ 1, 132, 239, 251, 219, 209, 255, 165, 128, 128, 128 },
            .{ 94, 136, 225, 251, 218, 190, 255, 255, 128, 128, 128 },
            .{ 22, 100, 174, 245, 186, 161, 255, 199, 128, 128, 128 },
        },
        .{
            .{ 1, 182, 249, 255, 232, 235, 128, 128, 128, 128, 128 },
            .{ 124, 143, 241, 255, 227, 234, 128, 128, 128, 128, 128 },
            .{ 35, 77, 181, 251, 193, 211, 255, 205, 128, 128, 128 },
        },
        .{
            .{ 1, 157, 247, 255, 236, 231, 255, 255, 128, 128, 128 },
            .{ 121, 141, 235, 255, 225, 227, 255, 255, 128, 128, 128 },
            .{ 45, 99, 188, 251, 195, 217, 255, 224, 128, 128, 128 },
        },
        .{
            .{ 1, 1, 251, 255, 213, 255, 128, 128, 128, 128, 128 },
            .{ 203, 1, 248, 255, 255, 128, 128, 128, 128, 128, 128 },
            .{ 137, 1, 177, 255, 224, 255, 128, 128, 128, 128, 128 },
        },
    },
    .{
        .{
            .{ 253, 9, 248, 251, 207, 208, 255, 192, 128, 128, 128 },
            .{ 175, 13, 224, 243, 193, 185, 249, 198, 255, 255, 128 },
            .{ 73, 17, 171, 221, 161, 179, 236, 167, 255, 234, 128 },
        },
        .{
            .{ 1, 95, 247, 253, 212, 183, 255, 255, 128, 128, 128 },
            .{ 239, 90, 244, 250, 211, 209, 255, 255, 128, 128, 128 },
            .{ 155, 77, 195, 248, 188, 195, 255, 255, 128, 128, 128 },
        },
        .{
            .{ 1, 24, 239, 251, 218, 219, 255, 205, 128, 128, 128 },
            .{ 201, 51, 219, 255, 196, 186, 128, 128, 128, 128, 128 },
            .{ 69, 46, 190, 239, 201, 218, 255, 228, 128, 128, 128 },
        },
        .{
            .{ 1, 191, 251, 255, 255, 128, 128, 128, 128, 128, 128 },
            .{ 223, 165, 249, 255, 213, 255, 128, 128, 128, 128, 128 },
            .{ 141, 124, 248, 255, 255, 128, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 1, 16, 248, 255, 255, 128, 128, 128, 128, 128, 128 },
            .{ 190, 36, 230, 255, 236, 255, 128, 128, 128, 128, 128 },
            .{ 149, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 1, 226, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 247, 192, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 240, 128, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 1, 134, 252, 255, 255, 128, 128, 128, 128, 128, 128 },
            .{ 213, 62, 250, 255, 255, 128, 128, 128, 128, 128, 128 },
            .{ 55, 93, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
        },
        .{
            .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 },
        },
    },
    .{
        .{
            .{ 202, 24, 213, 235, 186, 191, 220, 160, 240, 175, 255 },
            .{ 126, 38, 182, 232, 169, 184, 228, 174, 255, 187, 128 },
            .{ 61, 46, 138, 219, 151, 178, 240, 170, 255, 216, 128 },
        },
        .{
            .{ 1, 112, 230, 250, 199, 191, 247, 159, 255, 255, 128 },
            .{ 166, 109, 228, 252, 211, 215, 255, 174, 128, 128, 128 },
            .{ 39, 77, 162, 232, 172, 180, 245, 178, 255, 255, 128 },
        },
        .{
            .{ 1, 52, 220, 246, 198, 199, 249, 220, 255, 255, 128 },
            .{ 124, 74, 191, 243, 183, 193, 250, 221, 255, 255, 128 },
            .{ 24, 71, 130, 219, 154, 170, 243, 182, 255, 255, 128 },
        },
        .{
            .{ 1, 182, 225, 249, 219, 240, 255, 224, 128, 128, 128 },
            .{ 149, 150, 226, 252, 216, 205, 255, 171, 128, 128, 128 },
            .{ 28, 108, 170, 242, 183, 194, 254, 223, 255, 255, 128 },
        },
        .{
            .{ 1, 81, 230, 252, 204, 203, 255, 192, 128, 128, 128 },
            .{ 123, 102, 209, 247, 188, 196, 255, 233, 128, 128, 128 },
            .{ 20, 95, 153, 243, 164, 173, 255, 203, 128, 128, 128 },
        },
        .{
            .{ 1, 222, 248, 255, 216, 213, 128, 128, 128, 128, 128 },
            .{ 168, 175, 246, 252, 235, 205, 255, 255, 128, 128, 128 },
            .{ 47, 116, 215, 255, 211, 212, 255, 255, 128, 128, 128 },
        },
        .{
            .{ 1, 121, 236, 253, 212, 214, 255, 255, 128, 128, 128 },
            .{ 141, 84, 213, 252, 201, 202, 255, 219, 128, 128, 128 },
            .{ 42, 80, 160, 240, 162, 185, 255, 205, 128, 128, 128 },
        },
        .{
            .{ 1, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 244, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
            .{ 238, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 },
        },
    },
};

/// The chances that the header gives others in place of `default_chances`.
const update_chances = [4][8][3][11]u8{
    .{
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 176, 246, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 223, 241, 252, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 249, 253, 253, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 244, 252, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 234, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 253, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 246, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 239, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 248, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 251, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 251, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 254, 253, 255, 254, 255, 255, 255, 255, 255, 255 },
            .{ 250, 255, 254, 255, 254, 255, 255, 255, 255, 255, 255 },
            .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
    },
    .{
        .{
            .{ 217, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 225, 252, 241, 253, 255, 255, 254, 255, 255, 255, 255 },
            .{ 234, 250, 241, 250, 253, 255, 253, 254, 255, 255, 255 },
        },
        .{
            .{ 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 223, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 238, 253, 254, 254, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 248, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 249, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 253, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 247, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 252, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 253, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 254, 253, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 250, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
    },
    .{
        .{
            .{ 186, 251, 250, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 234, 251, 244, 254, 255, 255, 255, 255, 255, 255, 255 },
            .{ 251, 251, 243, 253, 254, 255, 254, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 236, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 251, 253, 253, 254, 254, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
    },
    .{
        .{
            .{ 248, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 250, 254, 252, 254, 255, 255, 255, 255, 255, 255, 255 },
            .{ 248, 254, 249, 253, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 253, 253, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 246, 253, 253, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 252, 254, 251, 254, 254, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 254, 252, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 248, 254, 253, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 253, 255, 254, 254, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 251, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 245, 251, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 253, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 251, 253, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 252, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 252, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 249, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 253, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 250, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
        .{
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
            .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 },
        },
    },
};
