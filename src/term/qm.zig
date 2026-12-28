//! JPEG's arithmetic decoder (the QM-coder of ITU-T T.81, annex D) and what a block's
//! coefficients (F.2.4 and G.2.3), or a lossless image's samples (H.1.2.3), are made of in it.
//! Which those are, and what becomes of them, is `image.readJpeg`'s.

const std = @import("std");

/// A context's estimate: its row in `estimates`, and in the top bit the likelier decision.
const Bin = u8;

/// Table D.3: the odds of the less likely decision, then the rows that follow the likelier
/// decision and the less likely, whose top bit says that the two change places. The last
/// row, not in the table, stays at even odds.
const estimates: [114]Estimate = @bitCast([114]u32{
    0x5a1d0181, 0x2586020e, 0x11140310, 0x080b0412, 0x03d80514, 0x01da0617, 0x00e50719, 0x006f081c,
    0x0036091e, 0x001a0a21, 0x000d0b23, 0x00060c09, 0x00030d0a, 0x00010d0c, 0x5a7f0f8f, 0x3f251024,
    0x2cf21126, 0x207c1227, 0x17b91328, 0x1182142a, 0x0cef152b, 0x09a1162d, 0x072f172e, 0x055c1830,
    0x04061931, 0x03031a33, 0x02401b34, 0x01b11c36, 0x01441d38, 0x00f51e39, 0x00b71f3b, 0x008a203c,
    0x0068213e, 0x004e223f, 0x003b2320, 0x002c0921, 0x5ae125a5, 0x484c2640, 0x3a0d2741, 0x2ef12843,
    0x261f2944, 0x1f332a45, 0x19a82b46, 0x15182c48, 0x11772d49, 0x0e742e4a, 0x0bfb2f4b, 0x09f8304d,
    0x0861314e, 0x0706324f, 0x05cd3330, 0x04de3432, 0x040f3532, 0x03633633, 0x02d43734, 0x025c3835,
    0x01f83936, 0x01a43a37, 0x01603b38, 0x01253c39, 0x00f63d3a, 0x00cb3e3b, 0x00ab3f3d, 0x008f203d,
    0x5b1241c1, 0x4d044250, 0x412c4351, 0x37d84452, 0x2fe84553, 0x293c4654, 0x23794756, 0x1edf4857,
    0x1aa94957, 0x174e4a48, 0x14244b48, 0x119c4c4a, 0x0f6b4d4a, 0x0d514e4b, 0x0bb64f4d, 0x0a40304d,
    0x583251d0, 0x4d1c5258, 0x438e5359, 0x3bdd545a, 0x34ee555b, 0x2eae565c, 0x299a575d, 0x25164756,
    0x557059d8, 0x4ca95a5f, 0x44d95b60, 0x3e225c61, 0x38245d63, 0x32b45e63, 0x2e17565d, 0x56a860df,
    0x4f466165, 0x47e56266, 0x41cf6367, 0x3c3d6468, 0x375e5d63, 0x52316669, 0x4c0f676a, 0x4639686b,
    0x415e6367, 0x56276ae9, 0x50e76b6c, 0x4b85676d, 0x55976d6e, 0x504f6b6f, 0x5a106fee, 0x55226d70,
    0x59eb6ff0, 0x5a1d7171,
});

const Estimate = packed struct(u32) { lps: u8, mps: u8, qe: u16 };

const even: Bin = 113;

pub const Error = error{InvalidImage};

/// One scan's (or restart interval's) decoder. `source.byte()` gives the bytes: zeros after
/// the data, as an encoder leaves out the zeros it ends in.
pub const Decoder = struct {
    a: u32 = 0,
    c: u32 = 0,
    /// Bits left in the byte last read.
    left: u4 = 0,
    /// Of which only lossless images use more than the first 49.
    dc: [4][158]Bin = @splat(@splat(0)),
    ac: [4][256]Bin = @splat(@splat(0)),

    /// Conditioning a file may set (DAC), and its defaults.
    pub const Conditioning = struct {
        lower: [4]u4 = @splat(0),
        upper: [4]u4 = @splat(1),
        kx: [4]u8 = @splat(5),
    };

    pub fn init(source: anytype) Decoder {
        const high: u32 = source.byte();
        const low: u32 = source.byte();
        return .{ .a = 0x10000, .c = high << 24 | low << 16 };
    }

    /// The next decision, in the context `bin` (figures D.13 to D.19).
    fn bit(d: *Decoder, source: anytype, bin: *Bin) bool {
        const likely = bin.* & 0x80;
        const e = estimates[bin.* & 0x7f];
        d.a -= e.qe;
        const upper = d.c >> 16 >= d.a;
        if (!upper and d.a >= 0x8000) return likely != 0;
        // The smaller part of the interval is the less likely one's, whichever that is.
        const unlikely = upper != (d.a < e.qe);
        if (upper) {
            d.c -= d.a << 16;
            d.a = e.qe;
        }
        bin.* = likely ^ if (unlikely) e.lps else e.mps;
        while (d.a < 0x8000) {
            if (d.left == 0) {
                d.c |= @as(u32, source.byte()) << 8;
                d.left = 8;
            }
            d.a <<= 1;
            d.c <<= 1;
            d.left -= 1;
        }
        return (likely != 0) != unlikely;
    }

    fn coin(d: *Decoder, source: anytype) bool {
        var bin = even;
        return d.bit(source, &bin);
    }

    /// The rest of a magnitude less one, known to be at least `from`: its highest bit, by
    /// decisions in `bins` from `at` on, and those below it, in the bin 14 further.
    fn magnitude(
        d: *Decoder,
        source: anytype,
        bins: []Bin,
        at: usize,
        from: u16,
    ) Error!struct { value: u16, highest: u16 } {
        var i = at;
        var highest = from;
        while (d.bit(source, &bins[i])) : (i += 1) {
            highest <<= 1;
            if (highest == 0x8000) return error.InvalidImage;
        }
        var value = highest;
        var below = highest >> 1;
        while (below != 0) : (below >>= 1) {
            if (d.bit(source, &bins[i + 14])) value |= below;
        }
        return .{ .value = value, .highest = highest };
    }

    /// A DC coefficient's difference from the block before, or a lossless sample's from its
    /// prediction (H.1.2.3): the bins begin at `context`, which becomes what this difference
    /// was like, and those of its magnitude at `magnitudes`.
    pub fn difference(
        d: *Decoder,
        source: anytype,
        table: u8,
        conditioning: *const Conditioning,
        context: *u8,
        magnitudes: u8,
    ) Error!i32 {
        const bins = &d.dc[table];
        const at = context.*;
        context.* = 0;
        if (!d.bit(source, &bins[at])) return 0;
        const negative = d.bit(source, &bins[at + 1]);
        var value: i32 = 0;
        var highest: u16 = 0;
        if (d.bit(source, &bins[at + 2 + @as(usize, @intFromBool(negative))])) {
            const m = try d.magnitude(source, bins, magnitudes, 1);
            value = m.value;
            highest = m.highest;
        }
        if (highest > (@as(u16, 1) << conditioning.upper[table]) >> 1)
            context.* = 12
        else if (highest >= (@as(u16, 1) << conditioning.lower[table]) >> 1)
            context.* = 4;
        if (context.* != 0 and negative) context.* += 4;
        return if (negative) -value - 1 else value + 1;
    }

    /// The next bit of a DC coefficient, in a scan that refines it.
    pub fn refineDc(d: *Decoder, source: anytype) bool {
        return d.coin(source);
    }

    /// The coefficients `from` to `to` of `block`, which `order` puts in place, times
    /// 2^`shift`.
    pub fn coefficients(
        d: *Decoder,
        source: anytype,
        table: u8,
        conditioning: *const Conditioning,
        block: *[64]i16,
        order: *const [64]u8,
        from: u8,
        to: u8,
        shift: u4,
    ) Error!void {
        const bins = &d.ac[table];
        var k: usize = from;
        while (k <= to) : (k += 1) {
            if (d.bit(source, &bins[3 * (k - 1)])) return; // the rest are 0
            while (!d.bit(source, &bins[3 * (k - 1) + 1])) {
                k += 1;
                if (k > to) return error.InvalidImage;
            }
            const negative = d.coin(source);
            var value: i32 = 0;
            const more = &bins[3 * (k - 1) + 2];
            if (d.bit(source, more)) {
                value = 1;
                if (d.bit(source, more)) {
                    const at: usize = if (k <= conditioning.kx[table]) 189 else 217;
                    value = (try d.magnitude(source, bins, at, 2)).value;
                }
            }
            value = if (negative) -value - 1 else value + 1;
            block[order[k]] = @truncate(value << shift);
        }
    }

    /// One more bit, 2^`shift`, of the coefficients `from` to `to`, and those of ±1 at it
    /// among the zeros.
    pub fn refine(
        d: *Decoder,
        source: anytype,
        table: u8,
        block: *[64]i16,
        order: *const [64]u8,
        from: u8,
        to: u8,
        shift: u4,
    ) Error!void {
        const bins = &d.ac[table];
        const one = @as(i16, 1) << shift;
        // The end of the block may only come after the last coefficient known.
        var last: usize = to;
        while (last > 0 and block[order[last]] == 0) last -= 1;
        var k: usize = from;
        while (k <= to) : (k += 1) {
            if (k > last and d.bit(source, &bins[3 * (k - 1)])) return;
            while (true) {
                const coefficient = &block[order[k]];
                if (coefficient.* != 0) {
                    if (d.bit(source, &bins[3 * (k - 1) + 2]))
                        coefficient.* +%= if (coefficient.* < 0) -%one else one;
                    break;
                }
                if (d.bit(source, &bins[3 * (k - 1) + 1])) {
                    coefficient.* = if (d.coin(source)) -%one else one;
                    break;
                }
                k += 1;
                if (k > to) return error.InvalidImage;
            }
        }
    }
};
