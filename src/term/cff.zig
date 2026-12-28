//! The outlines of OpenType fonts with a `CFF ` table (`.otf`): Compact Font Format 1,
//! its indexes, dictionaries, and FDSelect of CID-keyed fonts, and Type 2 charstrings with
//! local and global subroutines. `TrueType` reads such a font's other tables and calls
//! `Cff.appendGlyph` for a glyph.
//!
//! Hints are passed over. A font comes from anywhere, so a glyph is held to the depth of
//! subroutines the format allows and to a budget of operators, as a subroutine may call the
//! next many times, and its points to a sane distance.

const std = @import("std");
const Allocator = std.mem.Allocator;
const TrueType = @import("TrueType.zig");
const Point = TrueType.Point;
const Outline = TrueType.Outline;
const Error = TrueType.Error;

const Cff = @This();

/// The table.
data: []const u8,
charstrings: Index,
global: Index,
/// A font's one set of local subroutines; a CID-keyed font has one for each entry of
/// `fonts`, which `select` chooses by glyph.
local: Index,
fonts: Index = .{},
select: ?usize = null,
/// Where the glyphs' names are; 0 is the ISOAdobe set, which numbers them as names are.
charset: usize = 0,

/// The standard encoding: runs of character codes, a first and how many, whose names are the
/// standard strings from 1 on.
const standard_encoding = [_][2]u8{
    .{ 32, 95 }, .{ 161, 15 }, .{ 177, 4 }, .{ 182, 8 }, .{ 191, 1 }, .{ 193, 8 }, .{ 202, 2 },
    .{ 205, 4 }, .{ 225, 1 },  .{ 227, 1 }, .{ 232, 4 }, .{ 241, 1 }, .{ 245, 1 }, .{ 248, 4 },
};

/// Operators a glyph may take, its subroutines' included: over ten times what the largest
/// ideographs do.
const max_operators = 10_000;
/// The operands a charstring may hold.
const max_operands = 48;
/// How deep subroutines call each other.
const max_depth = 10;
/// Points further than this from the origin, in font units, are no font's.
const max_coordinate = 1 << 16;

/// Reads the `CFF ` table `data`, which is kept.
pub fn init(data: []const u8) Error!Cff {
    if (data.len < 4 or data[0] != 1) return error.UnsupportedOutlines;
    const names: Index = try .read(data, data[2]);
    const tops: Index = try .read(data, names.end);
    const strings: Index = try .read(data, tops.end);
    const top = tops.get(0) orelse return error.InvalidFont;
    // Operator 12 6: the charstrings' type.
    const kind = try operand(top, 0x0c06, 0) orelse 2;
    if (kind != 2) return error.UnsupportedOutlines;
    var cff: Cff = .{
        .data = data,
        .global = try .read(data, strings.end),
        .charstrings = try .read(data, try offset(top, 17) orelse return error.InvalidFont),
        .local = .{},
    };
    // 12 36 and 12 37: FDArray and FDSelect.
    if (try offset(top, 0x0c24)) |at| {
        cff.fonts = try .read(data, at);
        cff.select = try offset(top, 0x0c25) orelse return error.InvalidFont;
    } else {
        cff.local = try cff.subroutines(top);
        cff.charset = try offset(top, 15) orelse 0;
    }
    return cff;
}

/// The local subroutines of the Private dictionary that `dict` names.
fn subroutines(cff: *const Cff, dict: []const u8) Error!Index {
    const size = try operand(dict, 18, 0) orelse return .{};
    const at = try operand(dict, 18, 1) orelse return .{};
    if (size < 0 or at < 0) return error.InvalidFont;
    const start: usize = @intFromFloat(at);
    const len: usize = @intFromFloat(size);
    if (start > cff.data.len or len > cff.data.len - start) return error.InvalidFont;
    const relative = try offset(cff.data[start..][0..len], 19) orelse return .{};
    return .read(cff.data, start + relative);
}

/// The local subroutines of `glyph`.
fn localOf(cff: *const Cff, glyph: u16) Error!Index {
    const select = cff.select orelse return cff.local;
    const font: usize = switch (try byte(cff.data, select)) {
        0 => try byte(cff.data, select + 1 + glyph),
        3 => ranges: {
            // The last range that starts at or before the glyph.
            var low: usize = 0;
            var high: usize = try number(cff.data, select + 1, 2);
            while (low < high) {
                const mid = (low + high) / 2;
                const first = try number(cff.data, select + 3 + 3 * mid, 2);
                if (first <= glyph) low = mid + 1 else high = mid;
            }
            if (low == 0) return error.InvalidFont;
            break :ranges try byte(cff.data, select + 3 + 3 * (low - 1) + 2);
        },
        else => return error.InvalidFont,
    };
    return cff.subroutines(cff.fonts.get(font) orelse return error.InvalidFont);
}

/// The glyph with the name the standard encoding gives character `code`, if there is one.
fn standardGlyph(cff: *const Cff, code: f32) Error!?usize {
    var run_name: usize = 1;
    const name = for (standard_encoding) |run| {
        const past = code - @as(f32, @floatFromInt(run[0]));
        if (past >= 0 and past < @as(f32, @floatFromInt(run[1])))
            break run_name + @as(usize, @intFromFloat(past));
        run_name += run[1];
    } else return null;
    // 1 and 2 are the expert sets, without letters or accents.
    if (cff.charset <= 2) return if (cff.charset == 0) name else null;
    // The names of the glyphs after the first: each, or ranges of a first and how many follow.
    const format = try byte(cff.data, cff.charset);
    if (format > 2) return error.InvalidFont;
    var at = cff.charset + 1;
    var glyph: usize = 1;
    while (glyph < cff.charstrings.count) : (at += 2 + @as(usize, format)) {
        const first = try number(cff.data, at, 2);
        const more = if (format == 0) 0 else try number(cff.data, at + 2, format);
        if (name >= first and name - first <= more) return glyph + (name - first);
        glyph += more + 1;
    }
    return null;
}

/// Appends the outline of `glyph` to `out`.
pub fn appendGlyph(
    cff: *const Cff,
    gpa: Allocator,
    out: *Outline,
    glyph: u16,
) (Error || Allocator.Error)!void {
    const code = cff.charstrings.get(glyph) orelse return;
    var machine: Machine = .{
        .gpa = gpa,
        .out = out,
        .global = cff.global,
        .local = try cff.localOf(glyph),
        .cff = if (cff.select == null) cff else null,
    };
    _ = try machine.run(code, 0);
    try machine.close();
}

/// An INDEX: a list of byte strings.
const Index = struct {
    /// From the offsets on.
    data: []const u8 = &.{},
    count: usize = 0,
    offset_size: u8 = 1,
    /// Where it ends, in the table.
    end: usize = 0,

    fn read(table: []const u8, at: usize) Error!Index {
        const count = try number(table, at, 2);
        if (count == 0) return .{ .end = at + 2 };
        const size = try byte(table, at + 2);
        if (size < 1 or size > 4) return error.InvalidFont;
        var index: Index = .{ .data = table[at + 3 ..], .count = count, .offset_size = size };
        const last = try number(index.data, count * size, size);
        // Offsets count from the byte before the strings.
        const len = (count + 1) * size - 1 + last;
        if (last < 1 or len > index.data.len) return error.InvalidFont;
        index.data = index.data[0..len];
        index.end = at + 3 + len;
        return index;
    }

    fn get(index: *const Index, i: usize) ?[]const u8 {
        if (i >= index.count) return null;
        const size = index.offset_size;
        const base = (index.count + 1) * size - 1;
        const start = number(index.data, i * size, size) catch return null;
        const end = number(index.data, (i + 1) * size, size) catch return null;
        if (start < 1 or end < start or end > index.data.len - base) return null;
        return index.data[base + start .. base + end];
    }

    /// A subroutine, by the biased number charstrings call it with.
    fn subroutine(index: *const Index, called: f32) Error![]const u8 {
        const bias: i32 = if (index.count < 1240) 107 else if (index.count < 33900) 1131 else 32768;
        if (!(@abs(called) <= 32768)) return error.InvalidFont;
        const i = @as(i32, @intFromFloat(called)) + bias;
        if (i < 0) return error.InvalidFont;
        return index.get(@intCast(i)) orelse error.InvalidFont;
    }
};

/// Operand `which` of the operator `wanted` in a DICT; two-byte operators as `0x0cXX`.
fn operand(dict: []const u8, wanted: u16, which: usize) Error!?f64 {
    var operands: [max_operands]f64 = undefined;
    var count: usize = 0;
    var at: usize = 0;
    while (at < dict.len) {
        const b = dict[at];
        at += 1;
        if (b <= 21) {
            var op: u16 = b;
            if (b == 12) {
                op = 0x0c00 | @as(u16, try byte(dict, at));
                at += 1;
            }
            if (op == wanted) return if (which < count) operands[which] else error.InvalidFont;
            count = 0;
            continue;
        }
        if (count == max_operands) return error.InvalidFont;
        operands[count] = switch (b) {
            28 => n: {
                at += 2;
                break :n @floatFromInt(@as(i16, @bitCast(@as(u16, @intCast(
                    try number(dict, at - 2, 2),
                )))));
            },
            29 => n: {
                at += 4;
                break :n @floatFromInt(@as(i32, @bitCast(@as(u32, @intCast(
                    try number(dict, at - 4, 4),
                )))));
            },
            // A real, in nibbles to one of 15: of no operator read here.
            30 => n: {
                while (true) {
                    const pair = try byte(dict, at);
                    at += 1;
                    if (pair & 0xf == 0xf or pair >> 4 == 0xf) break :n 0;
                }
            },
            32...254 => n: {
                const value, const extra = try small(dict, at - 1);
                at += extra;
                break :n @floatFromInt(value);
            },
            else => return error.InvalidFont,
        };
        count += 1;
    }
    return null;
}

/// `operand`, as an offset.
fn offset(dict: []const u8, wanted: u16) Error!?usize {
    const value = try operand(dict, wanted, 0) orelse return null;
    return if (value >= 0) @intFromFloat(value) else error.InvalidFont;
}

/// The integer at `at` in the one and two-byte forms DICTs and charstrings share, and how
/// many bytes follow the first.
fn small(data: []const u8, at: usize) Error!struct { i32, usize } {
    const b: i32 = data[at];
    if (b <= 246) return .{ b - 139, 0 };
    const next = try byte(data, at + 1);
    return .{ if (b <= 250) (b - 247) * 256 + next + 108 else -(b - 251) * 256 - next - 108, 1 };
}

fn byte(data: []const u8, at: usize) Error!u8 {
    return if (at < data.len) data[at] else error.InvalidFont;
}

/// The big-endian number of `size` bytes at `at`.
fn number(data: []const u8, at: usize, size: usize) Error!usize {
    if (at > data.len or size > data.len - at) return error.InvalidFont;
    return std.mem.readVarInt(u32, data[at..][0..size], .big);
}

/// Runs a Type 2 charstring, drawing into `out`.
const Machine = struct {
    gpa: Allocator,
    out: *Outline,
    global: Index,
    local: Index,
    /// The font, where a glyph may be made of two others; they may not be in turn.
    cff: ?*const Cff = null,
    stack: [max_operands]f32 = undefined,
    count: usize = 0,
    /// `put` and `get`'s array.
    kept: [32]f32 = @splat(0),
    hints: usize = 0,
    operators: usize = 0,
    at: Point = .{ .x = 0, .y = 0 },
    /// Where the open contour began.
    start: ?Point = null,

    /// Runs `code`; false when the glyph ended in it.
    fn run(m: *Machine, code: []const u8, depth: u8) (Error || Allocator.Error)!bool {
        if (depth > max_depth) return error.InvalidFont;
        var i: usize = 0;
        while (i < code.len) {
            const b = code[i];
            i += 1;
            if (b == 28) {
                const raw: u16 = @intCast(try number(code, i, 2));
                try m.push(@floatFromInt(@as(i16, @bitCast(raw))));
                i += 2;
                continue;
            }
            if (b == 255) {
                const raw: u32 = @intCast(try number(code, i, 4));
                try m.push(@as(f32, @floatFromInt(@as(i32, @bitCast(raw)))) / 65536);
                i += 4;
                continue;
            }
            if (b >= 32) {
                const value, const extra = try small(code, i - 1);
                try m.push(@floatFromInt(value));
                i += extra;
                continue;
            }
            m.operators += 1;
            if (m.operators > max_operators) return error.InvalidFont;
            switch (b) {
                // hstem, vstem, hstemhm, vstemhm; and hintmask and cntrmask, before which
                // the last vstem may be left out.
                1, 3, 18, 23, 19, 20 => {
                    const args = m.take(m.count & ~@as(usize, 1));
                    m.hints += args.len / 2;
                    if (b == 19 or b == 20) i += (m.hints + 7) / 8;
                    if (i > code.len) return error.InvalidFont;
                },
                21 => try m.move(try m.takeExactly(2)),
                22 => try m.move(.{ (try m.takeExactly(1))[0], 0 }),
                4 => try m.move(.{ 0, (try m.takeExactly(1))[0] }),
                5 => try m.lines(m.all()),
                // hlineto, vlineto: one after the other.
                6, 7 => for (m.all(), 0..) |d, k| {
                    const across = (b == 6) == (k % 2 == 0);
                    try m.line(if (across) d else 0, if (across) 0 else d);
                },
                8 => try m.curves(m.all()),
                // rcurveline, rlinecurve.
                24 => {
                    const args = m.all();
                    if (args.len < 2) return error.InvalidFont;
                    try m.curves(args[0 .. args.len - 2]);
                    try m.line(args[args.len - 2], args[args.len - 1]);
                },
                25 => {
                    const args = m.all();
                    if (args.len < 6) return error.InvalidFont;
                    try m.lines(args[0 .. args.len - 6]);
                    try m.curves(args[args.len - 6 ..]);
                },
                // vvcurveto, hhcurveto: start and end along one axis.
                26, 27 => {
                    var args = m.all();
                    var aside: f32 = 0;
                    if (args.len % 4 == 1) {
                        aside = args[0];
                        args = args[1..];
                    }
                    while (args.len >= 4) : (args = args[4..]) {
                        if (b == 26)
                            try m.curve(.{ aside, args[0], args[1], args[2], 0, args[3] })
                        else
                            try m.curve(.{ args[0], aside, args[1], args[2], args[3], 0 });
                        aside = 0;
                    }
                },
                // vhcurveto, hvcurveto: start along one axis, end along the other, in turn.
                30, 31 => {
                    var args = m.all();
                    var across = b == 31;
                    while (args.len >= 4) : (args = args[4..]) {
                        const last = if (args.len == 5) args[4] else 0;
                        if (across)
                            try m.curve(.{ args[0], 0, args[1], args[2], last, args[3] })
                        else
                            try m.curve(.{ 0, args[0], args[1], args[2], args[3], last });
                        across = !across;
                    }
                },
                10, 29 => {
                    const index = if (b == 10) &m.local else &m.global;
                    const called = try index.subroutine(try m.pop());
                    if (!try m.run(called, depth + 1)) return false;
                },
                11 => return true,
                14 => {
                    try m.accented();
                    return false;
                },
                12 => {
                    const second = try byte(code, i);
                    i += 1;
                    try m.escaped(second);
                },
                else => return error.InvalidFont,
            }
        }
        return true;
    }

    /// endchar's four operands (Type 1's seac, long deprecated): an accent, how far it is from
    /// where it is drawn alone, on a letter, both by the standard encoding.
    fn accented(m: *Machine) (Error || Allocator.Error)!void {
        const cff = m.cff orelse return;
        if (m.count < 4) return;
        const dx, const dy, const letter, const accent = try m.takeExactly(4);
        try m.close();
        m.cff = null;
        const parts = [_]struct { f32, Point }{
            .{ accent, .{ .x = dx, .y = dy } },
            .{ letter, .{ .x = 0, .y = 0 } },
        };
        for (parts) |part| {
            const glyph = try cff.standardGlyph(part[0]) orelse continue;
            const code = cff.charstrings.get(glyph) orelse continue;
            m.at = part[1];
            m.count = 0;
            m.hints = 0;
            _ = try m.run(code, 0);
            try m.close();
        }
    }

    fn push(m: *Machine, value: f32) Error!void {
        if (m.count == max_operands) return error.InvalidFont;
        m.stack[m.count] = value;
        m.count += 1;
    }

    fn pop(m: *Machine) Error!f32 {
        if (m.count == 0) return error.InvalidFont;
        m.count -= 1;
        return m.stack[m.count];
    }

    /// Every operand, taken off the stack; they stay as they are until the next is pushed.
    fn all(m: *Machine) []const f32 {
        defer m.count = 0;
        return m.stack[0..m.count];
    }

    /// The last `n` operands, the stack left empty. The glyph's first may have its width
    /// before them; more than that is passed over too, as other readers do.
    fn take(m: *Machine, n: usize) []const f32 {
        const args = m.all();
        return args[args.len - n ..];
    }

    fn takeExactly(m: *Machine, comptime n: usize) Error![n]f32 {
        if (m.count < n) return error.InvalidFont;
        return m.take(n)[0..n].*;
    }

    fn step(m: *Machine, dx: f32, dy: f32) Error!Point {
        m.at = .{ .x = m.at.x + dx, .y = m.at.y + dy };
        // Not a number is no coordinate either.
        if (!(@abs(m.at.x) <= max_coordinate and @abs(m.at.y) <= max_coordinate)) {
            return error.InvalidFont;
        }
        return m.at;
    }

    fn move(m: *Machine, by: [2]f32) (Error || Allocator.Error)!void {
        try m.close();
        m.start = try m.step(by[0], by[1]);
    }

    fn close(m: *Machine) Allocator.Error!void {
        const start = m.start orelse return;
        m.start = null;
        if (m.at.x == start.x and m.at.y == start.y) return;
        try m.out.segments.append(m.gpa, .{ .line = .{ m.at, start } });
    }

    fn line(m: *Machine, dx: f32, dy: f32) (Error || Allocator.Error)!void {
        const from = m.at;
        if (m.start == null) m.start = from;
        try m.out.segments.append(m.gpa, .{ .line = .{ from, try m.step(dx, dy) } });
    }

    fn lines(m: *Machine, args: []const f32) (Error || Allocator.Error)!void {
        var rest = args;
        while (rest.len >= 2) : (rest = rest[2..]) try m.line(rest[0], rest[1]);
    }

    fn curve(m: *Machine, d: [6]f32) (Error || Allocator.Error)!void {
        const from = m.at;
        if (m.start == null) m.start = from;
        const one = try m.step(d[0], d[1]);
        const two = try m.step(d[2], d[3]);
        const to = try m.step(d[4], d[5]);
        try m.out.segments.append(m.gpa, .{ .cubic = .{ from, one, two, to } });
    }

    fn curves(m: *Machine, args: []const f32) (Error || Allocator.Error)!void {
        var rest = args;
        while (rest.len >= 6) : (rest = rest[6..]) try m.curve(rest[0..6].*);
    }

    /// The two-byte operators: flexes, and arithmetic.
    fn escaped(m: *Machine, op: u8) (Error || Allocator.Error)!void {
        switch (op) {
            // hflex, flex, hflex1, flex1: two curves, for a stem's shallow curve.
            34 => {
                const a = try m.takeExactly(7);
                try m.curve(.{ a[0], 0, a[1], a[2], a[3], 0 });
                try m.curve(.{ a[4], 0, a[5], -a[2], a[6], 0 });
            },
            35 => {
                const a = try m.takeExactly(13);
                try m.curve(a[0..6].*);
                try m.curve(a[6..12].*);
            },
            36 => {
                const a = try m.takeExactly(9);
                try m.curve(.{ a[0], a[1], a[2], a[3], a[4], 0 });
                try m.curve(.{ a[5], 0, a[6], a[7], a[8], -(a[1] + a[3] + a[7]) });
            },
            37 => {
                const a = try m.takeExactly(11);
                const dx = a[0] + a[2] + a[4] + a[6] + a[8];
                const dy = a[1] + a[3] + a[5] + a[7] + a[9];
                try m.curve(a[0..6].*);
                // Back to the first point on the shorter axis.
                if (@abs(dx) > @abs(dy))
                    try m.curve(.{ a[6], a[7], a[8], a[9], a[10], -dy })
                else
                    try m.curve(.{ a[6], a[7], a[8], a[9], -dx, a[10] });
            },
            5, 9, 14, 26 => {
                const a = try m.pop();
                try m.push(switch (op) {
                    5 => @floatFromInt(@intFromBool(a == 0)),
                    9 => @abs(a),
                    14 => -a,
                    else => @sqrt(a),
                });
            },
            3, 4, 10, 11, 12, 15, 24 => {
                const b = try m.pop();
                const a = try m.pop();
                try m.push(switch (op) {
                    3 => @floatFromInt(@intFromBool(a != 0 and b != 0)),
                    4 => @floatFromInt(@intFromBool(a != 0 or b != 0)),
                    10 => a + b,
                    11 => a - b,
                    12 => a / b,
                    15 => @floatFromInt(@intFromBool(a == b)),
                    else => a * b,
                });
            },
            // drop, put, get, ifelse, dup, exch, index, roll.
            18 => _ = try m.pop(),
            20 => {
                const i = try m.position(m.kept.len);
                m.kept[i] = try m.pop();
            },
            21 => try m.push(m.kept[try m.position(m.kept.len)]),
            22 => {
                const b = try m.pop();
                const a = try m.pop();
                const no = try m.pop();
                const yes = try m.pop();
                try m.push(if (a <= b) yes else no);
            },
            27 => {
                const a = try m.pop();
                try m.push(a);
                try m.push(a);
            },
            28 => {
                const b = try m.pop();
                const a = try m.pop();
                try m.push(b);
                try m.push(a);
            },
            29 => {
                const i = try m.position(max_operands);
                if (i >= m.count) return error.InvalidFont;
                try m.push(m.stack[m.count - 1 - i]);
            },
            30 => {
                const by = try m.pop();
                const n = try m.position(max_operands + 1);
                if (n > m.count or !(@abs(by) <= 32768)) return error.InvalidFont;
                if (n == 0) return;
                const turns = @mod(@as(i32, @intFromFloat(by)), @as(i32, @intCast(n)));
                const top = m.stack[m.count - n .. m.count];
                std.mem.rotate(f32, top, n - @as(usize, @intCast(turns)));
            },
            // `random` among them: no outline should be.
            else => return error.InvalidFont,
        }
    }

    /// An operand that counts something below `limit`; a negative one is 0, as `index`
    /// has it.
    fn position(m: *Machine, limit: usize) Error!usize {
        const value = try m.pop();
        if (!(value < @as(f32, @floatFromInt(limit)))) return error.InvalidFont;
        return @intFromFloat(@max(value, 0));
    }
};

const testing = std.testing;

/// Checks every glyph of testdata/cff/`font`.otf against the outlines FreeType reads
/// (testdata/cff/`outlines`.txt, by make.py there), which are in whole units.
fn expectOutlines(comptime name: []const u8, comptime outlines: []const u8) !void {
    const font = try TrueType.init(@embedFile("testdata/cff/" ++ name ++ ".otf"), 0);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (0..font.glyph_count) |glyph| {
        try out.writer.print("G{d}\n", .{glyph});
        var o = try font.outline(testing.allocator, @intCast(glyph));
        defer o.deinit(testing.allocator);
        for (o.segments.items) |segment| {
            const points: []const Point = switch (segment) {
                inline else => |*p| p,
            };
            for (points, 0..) |p, i| {
                if (i > 0) try out.writer.writeByte(' ');
                try out.writer.print("{d} {d}", .{ @floor(p.x), @floor(p.y) });
            }
            try out.writer.writeByte('\n');
        }
    }
    const expected = @embedFile("testdata/cff/" ++ outlines ++ ".txt");
    try testing.expectEqualStrings(expected, out.written());
}

test "outlines are FreeType's: every operator, subroutines, and CID-keyed fonts" {
    try expectOutlines("name", "name");
    try expectOutlines("cid", "cid");
    try expectOutlines("cid0", "cid");
    try expectOutlines("seac", "seac");
}

test "a glyph is found by its name in the standard encoding, in each kind of charset" {
    // acute (194) is name 125, A (65) name 34, germandbls (251) the last, 149.
    const cases = [_]struct { usize, []const u8, [3]?usize }{
        .{ 0, "", .{ 125, 34, 149 } },
        .{ 1, "", .{ null, null, null } },
        .{ 3, "\xff\xff\xff\x00\x00\x7d\x00\x01\x00\x22", .{ 1, 3, null } },
        .{ 3, "\xff\xff\xff\x01\x00\x20\x05\x00\x7c\xc8", .{ 8, 3, 32 } },
        .{ 3, "\xff\xff\xff\x02\x00\x01\x01\x00", .{ 125, 34, 149 } },
    };
    for (cases) |case| {
        const cff: Cff = .{
            .data = case[1],
            .charset = case[0],
            .charstrings = .{ .count = if (case[2][1] == 3 and case[2][2] == null) 4 else 200 },
            .global = .{},
            .local = .{},
        };
        for ([_]f32{ 194, 65, 251 }, case[2]) |code, glyph| {
            try testing.expectEqual(glyph, try cff.standardGlyph(code));
        }
        for ([_]f32{ 0, 31.5, 127, 176, 255, 1e9, -1, std.math.nan(f32) }) |code| {
            try testing.expectEqual(null, try cff.standardGlyph(code));
        }
    }
    var cut: Cff = .{
        .data = "\xff\xff\xff\x01\x00",
        .charset = 3,
        .charstrings = .{ .count = 9 },
        .global = .{},
        .local = .{},
    };
    try testing.expectError(error.InvalidFont, cut.standardGlyph(65));
    cut.data = "\xff\xff\xff\x03\x00\x22\x00\x22\x00\x22";
    try testing.expectError(error.InvalidFont, cut.standardGlyph(65));
}

test "a glyph is found by its character, and drawn" {
    const font = try TrueType.init(@embedFile("testdata/cff/name.otf"), 0);
    const stems = font.glyphIndex('D');
    try testing.expectEqual(4, stems);
    try testing.expectEqual(600, font.advance(stems));
    var mask = try font.rasterize(testing.allocator, font.glyphIndex('F'), 100, .{});
    defer mask.deinit(testing.allocator);
    try testing.expect(mask.width > 15 and mask.width < 60 and mask.height > 40);
    // CFF2, and a table that is not there.
    const otf = @embedFile("testdata/cff/name.otf");
    var other = otf.*;
    const at = std.mem.indexOf(u8, &other, "CFF ").?;
    other[at + 3] = '2';
    try testing.expectError(error.UnsupportedOutlines, TrueType.init(&other, 0));
}

fn runCode(code: []const u8, subroutine: ?[]const u8) !usize {
    var out: Outline = .{};
    defer out.deinit(testing.allocator);
    var machine: Machine = .{ .gpa = testing.allocator, .out = &out, .global = .{}, .local = .{} };
    var buffer: [256]u8 = undefined;
    if (subroutine) |s| {
        // An INDEX of the one subroutine, number -107.
        const end: u8 = @intCast(s.len + 1);
        const index = try std.fmt.bufPrint(&buffer, "\x00\x01\x01\x01{c}{s}", .{ end, s });
        machine.local = try .read(index, 0);
    }
    _ = try machine.run(code, 0);
    return out.segments.items.len;
}

fn repeat(comptime bytes: []const u8, comptime n: usize) []const u8 {
    var all: []const u8 = "";
    for (0..n) |_| all = all ++ bytes;
    return all;
}

test "a charstring cannot run away, whatever it says" {
    const invalid = error.InvalidFont;
    // -107 callsubr: itself without end; then a glyph of 48 calls of 48 calls and so on is
    // held by the operators it takes.
    try testing.expectError(invalid, runCode("\x20\x0a", "\x20\x0a"));
    const many = comptime repeat("\x20\x0a", 60);
    try testing.expectError(invalid, runCode(many, many));
    // Too many operands, too few, a mask cut short, and an unknown operator.
    try testing.expectError(invalid, runCode(comptime repeat("\x8b", 49), null));
    try testing.expectError(invalid, runCode("\x8b\x15", null));
    try testing.expectError(invalid, runCode("\x8b\x8b\x13", null));
    try testing.expectError(invalid, runCode("\x02", null));
    // 0 / 0, and points further out than any glyph's.
    try testing.expectError(invalid, runCode("\x8b\x8b\x8b\x0c\x0c\x15", null));
    try testing.expectError(invalid, runCode(comptime repeat("\x1c\x7f\xff", 6) ++ "\x05", null));
    try testing.expectEqual(2, runCode("\x8c\x8c\x05\x8c\x06", null));
    // A glyph (named `space`, code 32) made of itself twice.
    const itself: Cff = .{
        .data = "",
        .charstrings = try .read("\x00\x02\x01\x01\x02\x07\x0e\x8b\x8b\xab\xab\x0e", 0),
        .global = .{},
        .local = .{},
    };
    var nothing: Outline = .{};
    try itself.appendGlyph(testing.allocator, &nothing, 1);
    try testing.expectEqual(0, nothing.segments.items.len);
    // roll moves the top three of four: 1 2 3 4 becomes 1 3 4 2.
    var out: Outline = .{};
    defer out.deinit(testing.allocator);
    var machine: Machine = .{ .gpa = testing.allocator, .out = &out, .global = .{}, .local = .{} };
    _ = try machine.run("\x8c\x8d\x8e\x8f\x8e\x8a\x0c\x1e", 0);
    try testing.expectEqualSlices(f32, &.{ 1, 3, 4, 2 }, machine.all());
}
