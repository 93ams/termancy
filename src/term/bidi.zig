//! Right-to-left text for terminals that draw cells left to right: the Unicode
//! Bidirectional Algorithm (UAX #9) puts Hebrew, Arabic, and mixed text in the order it is
//! seen, and `shape` gives Arabic letters the joined forms most terminals do not draw.
//!
//! ```zig
//! const visual = try term.bidi.reorder(gpa, "abc \u{5d0}\u{5d1}\u{5d2}", .{});
//! defer gpa.free(visual); // "abc גבא"
//! ```
//!
//! The algorithm runs in full: the paragraph level from the first strong character (P2,
//! P3); explicit embeddings, overrides, and isolates (X1-X10); weak and neutral types,
//! bracket pairs included (W1-W7, N0-N2); implicit levels (I1, I2); and per line, trailing
//! white space reset (L1), runs reversed (L2), clusters kept whole (L3), and glyphs mirrored
//! (L4). It is checked against Unicode's `BidiCharacterTest.txt`. Tables come from the
//! Unicode Character Database (`bidi_tables.zig`, `tools/bidi.zig`).
//!
//! Terminals that reorder themselves (mlterm, Konsole, GNOME Terminal with BiDi on) would
//! reverse the text again, and those that shape Arabic would shape it twice, so both are
//! for the caller to turn on: `Table.bidi`, or a call here before drawing.
//!
//! Escape sequences are kept and move with the text before them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ansi = @import("ansi.zig");
const display = @import("width.zig");
const tables = @import("bidi_tables.zig");
const Pen = @import("Pen.zig");

/// The Unicode version the tables follow.
pub const unicode_version = tables.version;

/// The Bidi_Class property.
pub const Class = enum(u5) {
    L,
    R,
    AL,
    EN,
    ES,
    ET,
    AN,
    CS,
    NSM,
    BN,
    B,
    S,
    WS,
    ON,
    LRE,
    LRO,
    RLE,
    RLO,
    PDF,
    LRI,
    RLI,
    FSI,
    PDI,
};

/// The direction of a paragraph.
pub const Direction = enum {
    ltr,
    rtl,
    /// From its first strong character, left to right when it has none.
    auto,
};

/// How `reorder`, `lines`, and `writeLines` treat text.
pub const Options = struct {
    /// The paragraphs' direction.
    base: Direction = .auto,
    /// Give Arabic letters their joined forms (`shape`) first.
    shape: bool = false,
    /// Draw brackets and other mirrored characters in right-to-left runs mirrored.
    mirror: bool = true,
};

/// The deepest embedding level (BD2).
pub const max_depth = 125;

/// The class of `cp`.
pub fn classOf(cp: u21) Class {
    return @fromBackingInt(@intCast(runValue(&tables.classes, cp, 5)));
}

/// The Bidi_Mirroring_Glyph of `cp`, if it has one.
pub fn mirrorOf(cp: u21) ?u21 {
    const i = std.sort.binarySearch([2]u21, &tables.mirrors, cp, struct {
        fn order(key: u21, item: [2]u21) std.math.Order {
            return std.math.order(key, item[0]);
        }
    }.order) orelse return null;
    return tables.mirrors[i][1];
}

fn runValue(runs: []const u32, cp: u21, comptime shift: u5) u32 {
    const key = (@as(u32, cp) << shift) | ((1 << shift) - 1);
    var low: usize = 0;
    var high: usize = runs.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (runs[mid] <= key) low = mid + 1 else high = mid;
    }
    return runs[low - 1] & ((1 << shift) - 1);
}

const Bracket = struct { pair: u21, open: bool };

fn bracketOf(cp: u21) ?Bracket {
    const Entry = struct { u21, u21, bool };
    const i = std.sort.binarySearch(Entry, &tables.brackets, cp, struct {
        fn order(key: u21, item: Entry) std.math.Order {
            return std.math.order(key, item[0]);
        }
    }.order) orelse return null;
    return .{ .pair = tables.brackets[i][1], .open = tables.brackets[i][2] };
}

/// Angle brackets are canonically equivalent to the CJK ones (BD16).
fn canonicalBracket(cp: u21) u21 {
    return switch (cp) {
        0x2329 => 0x3008,
        0x232a => 0x3009,
        else => cp,
    };
}

/// Whether `text` has anything that could be drawn right to left: a right-to-left letter,
/// an Arabic number, or an explicit direction control. Text without one is drawn as it is,
/// and checking costs a scan for bytes at or above 0xd6 (U+0590).
pub fn needed(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0xd6) {
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) return false;
        const cp = std.unicode.utf8Decode(text[i..][0..len]) catch {
            i += 1;
            continue;
        };
        switch (classOf(cp)) {
            .R, .AL, .AN, .RLE, .RLO, .RLI, .FSI, .LRE, .LRO, .LRI => return true,
            else => {},
        }
        i += len;
    }
    return false;
}

/// One paragraph with its levels resolved: lines of it are then put in visual order.
pub const Paragraph = struct {
    text: []const u8,
    /// Where each unit (a codepoint, an escape sequence, or a byte that is not UTF-8)
    /// starts, and the end of the text last.
    offsets: []u32,
    codepoints: []u21,
    classes: []Class,
    /// Resolved levels before the line rules (L1); meaningless for removed units.
    levels: []u8,
    /// The paragraph's embedding level: 0 left to right, 1 right to left.
    level: u8,

    /// Resolves the levels of `text`, taken as one paragraph: a paragraph separator in it
    /// ends nothing but a line's levels (L1).
    pub fn init(gpa: Allocator, text: []const u8, base: Direction) Allocator.Error!Paragraph {
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len) : (n += 1) i += unitLen(text, i);
        const offsets = try gpa.alloc(u32, n + 1);
        errdefer gpa.free(offsets);
        const codepoints = try gpa.alloc(u21, n);
        errdefer gpa.free(codepoints);
        const classes = try gpa.alloc(Class, n);
        errdefer gpa.free(classes);
        const levels = try gpa.alloc(u8, n);
        errdefer gpa.free(levels);
        i = 0;
        for (0..n) |k| {
            const len = unitLen(text, i);
            offsets[k] = @intCast(i);
            const cp: u21 = if (text[i] == 0x1b)
                0x1b
            else if (len == 1 and text[i] >= 0x80)
                0xfffd
            else
                std.unicode.utf8Decode(text[i..][0..len]) catch 0xfffd;
            codepoints[k] = cp;
            classes[k] = classOf(cp);
            i += len;
        }
        offsets[n] = @intCast(text.len);
        var p: Paragraph = .{
            .text = text,
            .offsets = offsets,
            .codepoints = codepoints,
            .classes = classes,
            .levels = levels,
            .level = switch (base) {
                .ltr => 0,
                .rtl => 1,
                .auto => firstStrong(classes, 0, false) orelse 0,
            },
        };
        try p.resolve(gpa);
        return p;
    }

    /// Frees what `init` allocated.
    pub fn deinit(p: *Paragraph, gpa: Allocator) void {
        gpa.free(p.offsets);
        gpa.free(p.codepoints);
        gpa.free(p.classes);
        gpa.free(p.levels);
        p.* = undefined;
    }

    /// The unit `byte` starts or falls in.
    pub fn unitAt(p: *const Paragraph, byte: usize) usize {
        var low: usize = 0;
        var high: usize = p.codepoints.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (p.offsets[mid] <= byte) low = mid + 1 else high = mid;
        }
        return low -| 1;
    }

    /// The levels of units `start..end` as one line (L1), into `out`; removed units (X9)
    /// get `removed_level`.
    pub fn lineLevels(p: *const Paragraph, start: usize, end: usize, out: []u8) void {
        var trailing = true;
        var k = end;
        while (k > start) {
            k -= 1;
            const c = p.classes[k];
            const level = &out[k - start];
            level.* = if (isRemoved(c)) removed_level else p.levels[k];
            switch (c) {
                .S, .B => {
                    level.* = p.level;
                    trailing = true;
                },
                .WS, .FSI, .LRI, .RLI, .PDI => {
                    if (trailing) level.* = p.level;
                },
                else => if (!isRemoved(c)) {
                    trailing = false;
                },
            }
        }
    }

    /// The units `start..end` of a line in the order they are seen, left to right, without
    /// the ones the algorithm removes (X9): indices into `codepoints` and `offsets`.
    pub fn visualOrder(
        p: *const Paragraph,
        gpa: Allocator,
        start: usize,
        end: usize,
    ) Allocator.Error![]u32 {
        const levels = try gpa.alloc(u8, end - start);
        defer gpa.free(levels);
        p.lineLevels(start, end, levels);
        var order: std.ArrayList(u32) = .empty;
        errdefer order.deinit(gpa);
        var kept: std.ArrayList(u8) = .empty;
        defer kept.deinit(gpa);
        for (levels, start..) |level, k| if (level != removed_level) {
            try order.append(gpa, @intCast(k));
            try kept.append(gpa, level);
        };
        reverseRuns(u32, order.items, kept.items);
        return order.toOwnedSlice(gpa);
    }

    /// Writes the bytes `start..end` of the text, a line of the paragraph, in visual order:
    /// grapheme clusters kept whole, direction controls dropped, mirrored glyphs mirrored in
    /// right-to-left runs.
    pub fn writeLine(
        p: *const Paragraph,
        gpa: Allocator,
        w: *Writer,
        start_byte: usize,
        end_byte: usize,
        mirror: bool,
    ) (Writer.Error || Allocator.Error)!void {
        if (start_byte >= end_byte) return;
        const first = p.unitAt(start_byte);
        const last = p.unitAt(end_byte - 1) + 1;
        const levels = try gpa.alloc(u8, last - first);
        defer gpa.free(levels);
        p.lineLevels(first, last, levels);

        // Colors are kept by cluster in logical order and written as changes in visual
        // order; other escapes move with the text before them.
        const styled = std.mem.indexOfScalar(u8, p.text[start_byte..end_byte], 0x1b) != null;
        var carry: display.Carry = .{};
        if (styled) carry.feed(p.text[0..start_byte]);
        var clusters: std.ArrayList([2]u32) = .empty;
        defer clusters.deinit(gpa);
        var cluster_levels: std.ArrayList(u8) = .empty;
        defer cluster_levels.deinit(gpa);
        var pens: std.ArrayList(Pen) = .empty;
        defer pens.deinit(gpa);
        var it: display.Iterator = .{ .bytes = p.text[0..end_byte], .index = start_byte };
        var previous: u8 = p.level;
        while (true) {
            const at = it.index;
            const cluster = it.next() orelse break;
            if (cluster.escape and isSgr(cluster.bytes)) {
                carry.feed(cluster.bytes);
                continue;
            }
            // The cluster's level is its first kept unit's; an escape follows what it is after.
            var level: u8 = removed_level;
            var k = p.unitAt(at);
            while (k < last and p.offsets[k] < it.index) : (k += 1) {
                if (levels[k - first] != removed_level) {
                    level = levels[k - first];
                    break;
                }
            }
            if (level == removed_level) {
                if (!cluster.escape) continue;
                level = previous;
            }
            previous = level;
            try clusters.append(gpa, .{ @intCast(at), @intCast(it.index) });
            try cluster_levels.append(gpa, level);
            try pens.append(gpa, carry.pen);
        }
        const order = try gpa.alloc(u32, clusters.items.len);
        defer gpa.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        reverseRuns(u32, order, cluster_levels.items);
        var pen: Pen = .{};
        for (order) |ci| {
            const range = clusters.items[ci];
            const odd = cluster_levels.items[ci] % 2 == 1;
            if (styled) {
                try pens.items[ci].writeFrom(pen, w, .truecolor);
                pen = pens.items[ci];
            }
            var k = p.unitAt(range[0]);
            while (k < p.codepoints.len and p.offsets[k] < range[1]) : (k += 1) {
                const bytes = p.text[p.offsets[k]..p.offsets[k + 1]];
                if (isControl(p.classes[k])) continue;
                const cp = p.codepoints[k];
                if (odd and mirror and bytes[0] != 0x1b) if (mirrorOf(cp)) |m| {
                    var buffer: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(m, &buffer) catch unreachable;
                    try w.writeAll(buffer[0..len]);
                    continue;
                };
                try w.writeAll(bytes);
            }
        }
        if (!pen.eql(.{})) try w.writeAll(ansi.reset);
    }

    fn resolve(p: *Paragraph, gpa: Allocator) Allocator.Error!void {
        const n = p.codepoints.len;
        if (n == 0) return;
        const types = try gpa.dupe(Class, p.classes);
        defer gpa.free(types);
        const matching = try gpa.alloc(u32, n);
        defer gpa.free(matching);
        matchIsolates(p.classes, matching);
        p.explicitLevels(types, matching);
        // Sequences see each other's levels as X1-X8 left them, before I1 and I2 change them.
        const explicit = try gpa.dupe(u8, p.levels);
        defer gpa.free(explicit);

        // Level runs over the units X9 keeps, then isolating run sequences (X10).
        var kept: std.ArrayList(u32) = .empty;
        defer kept.deinit(gpa);
        for (p.classes, 0..) |c, k| if (!isRemoved(c)) try kept.append(gpa, @intCast(k));
        if (kept.items.len == 0) return;
        // For each kept unit, where it is in `kept` and which level run it starts, if any.
        const position = try gpa.alloc(u32, n);
        defer gpa.free(position);
        const run_of = try gpa.alloc(u32, n);
        defer gpa.free(run_of);
        @memset(run_of, none);
        var runs: std.ArrayList([2]u32) = .empty; // positions in `kept`
        defer runs.deinit(gpa);
        for (kept.items, 0..) |k, pos| {
            position[k] = @intCast(pos);
            if (pos == 0 or p.levels[kept.items[pos - 1]] != p.levels[k]) {
                run_of[k] = @intCast(runs.items.len);
                try runs.append(gpa, .{ @intCast(pos), @intCast(pos + 1) });
            } else runs.items[runs.items.len - 1][1] = @intCast(pos + 1);
        }
        var sequence: std.ArrayList(u32) = .empty;
        defer sequence.deinit(gpa);
        for (runs.items) |run| {
            const head = kept.items[run[0]];
            // A run that starts with a matched PDI continues its initiator's sequence.
            if (p.classes[head] == .PDI and matching[head] != none) continue;
            sequence.clearRetainingCapacity();
            var current = run;
            while (true) {
                try sequence.appendSlice(gpa, kept.items[current[0]..current[1]]);
                const tail = kept.items[current[1] - 1];
                if (!isIsolateInitiator(p.classes[tail]) or matching[tail] == none) break;
                const next_run = run_of[matching[tail]];
                if (next_run == none) break;
                current = runs.items[next_run];
            }
            const seq = sequence.items;
            const level = explicit[seq[0]];
            const first_pos = position[seq[0]];
            const before = if (first_pos == 0) p.level else explicit[kept.items[first_pos - 1]];
            const last = seq[seq.len - 1];
            const last_pos = position[last];
            const after = if (isIsolateInitiator(p.classes[last]) or
                last_pos + 1 == kept.items.len)
                p.level
            else
                explicit[kept.items[last_pos + 1]];
            const sos: Class = if (@max(level, before) % 2 == 1) .R else .L;
            const eos: Class = if (@max(level, after) % 2 == 1) .R else .L;
            try p.resolveSequence(gpa, types, seq, sos, eos);
        }
        // Removed units take the level before them, which only matters to callers that
        // keep them.
        var previous = p.level;
        for (p.classes, p.levels) |c, *level| {
            if (isRemoved(c)) level.* = previous else previous = level.*;
        }
    }

    /// X1-X8: levels from embeddings, overrides, and isolates.
    fn explicitLevels(p: *Paragraph, types: []Class, matching: []const u32) void {
        const Entry = struct { level: u8, override: ?Class, isolate: bool };
        var stack: [max_depth + 2]Entry = undefined;
        stack[0] = .{ .level = p.level, .override = null, .isolate = false };
        var depth: usize = 1;
        var overflow_isolates: usize = 0;
        var overflow_embeddings: usize = 0;
        var valid_isolates: usize = 0;
        for (p.classes, 0..) |c, k| {
            const top = stack[depth - 1];
            switch (c) {
                .RLE, .LRE, .RLO, .LRO => {
                    p.levels[k] = top.level;
                    const rtl = c == .RLE or c == .RLO;
                    const level = nextLevel(top.level, rtl);
                    if (level <= max_depth and overflow_isolates == 0 and
                        overflow_embeddings == 0)
                    {
                        stack[depth] = .{
                            .level = level,
                            .override = switch (c) {
                                .RLO => .R,
                                .LRO => .L,
                                else => null,
                            },
                            .isolate = false,
                        };
                        depth += 1;
                    } else if (overflow_isolates == 0) overflow_embeddings += 1;
                },
                .RLI, .LRI, .FSI => {
                    p.levels[k] = top.level;
                    if (top.override) |o| types[k] = o;
                    const rtl = c == .RLI or (c == .FSI and
                        firstStrong(p.classes[0..if (matching[k] != none)
                            matching[k]
                        else
                            p.classes.len], k + 1, true) == 1);
                    const level = nextLevel(top.level, rtl);
                    if (level <= max_depth and overflow_isolates == 0 and
                        overflow_embeddings == 0)
                    {
                        valid_isolates += 1;
                        stack[depth] = .{ .level = level, .override = null, .isolate = true };
                        depth += 1;
                    } else overflow_isolates += 1;
                },
                .PDI => {
                    if (overflow_isolates > 0) {
                        overflow_isolates -= 1;
                    } else if (valid_isolates > 0) {
                        overflow_embeddings = 0;
                        while (!stack[depth - 1].isolate) depth -= 1;
                        depth -= 1;
                        valid_isolates -= 1;
                    }
                    const now = stack[depth - 1];
                    p.levels[k] = now.level;
                    if (now.override) |o| types[k] = o;
                },
                .PDF => {
                    if (overflow_isolates > 0) {} else if (overflow_embeddings > 0) {
                        overflow_embeddings -= 1;
                    } else if (!top.isolate and depth >= 2) depth -= 1;
                    p.levels[k] = stack[depth - 1].level;
                },
                .B => p.levels[k] = p.level,
                .BN => p.levels[k] = top.level,
                else => {
                    p.levels[k] = top.level;
                    if (top.override) |o| types[k] = o;
                },
            }
        }
    }

    /// W1-W7, N0-N2, and I1-I2 over one isolating run sequence.
    fn resolveSequence(
        p: *Paragraph,
        gpa: Allocator,
        types: []Class,
        seq: []const u32,
        sos: Class,
        eos: Class,
    ) Allocator.Error!void {
        const level = p.levels[seq[0]];
        const embedding: Class = if (level % 2 == 1) .R else .L;
        // W1: a mark takes the type before it.
        for (seq, 0..) |k, i| if (types[k] == .NSM) {
            types[k] = if (i == 0) sos else switch (types[seq[i - 1]]) {
                .LRI, .RLI, .FSI, .PDI => .ON,
                else => |t| t,
            };
        };
        // W2, W3: European numbers after Arabic letters are Arabic; AL is R.
        var strong = sos;
        for (seq) |k| switch (types[k]) {
            .L, .R, .AL => strong = types[k],
            .EN => if (strong == .AL) {
                types[k] = .AN;
            },
            else => {},
        };
        for (seq) |k| if (types[k] == .AL) {
            types[k] = .R;
        };
        // W4: one separator between two numbers of a kind.
        if (seq.len >= 3) for (1..seq.len - 1) |i| {
            const t = types[seq[i]];
            const before = types[seq[i - 1]];
            const after = types[seq[i + 1]];
            if (t == .ES and before == .EN and after == .EN) types[seq[i]] = .EN;
            if (t == .CS and before == after and (before == .EN or before == .AN))
                types[seq[i]] = before;
        };
        // W5: terminators next to European numbers.
        var i: usize = 0;
        while (i < seq.len) {
            if (types[seq[i]] != .ET) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < seq.len and types[seq[j]] == .ET) j += 1;
            const next_to_number = (i > 0 and types[seq[i - 1]] == .EN) or
                (j < seq.len and types[seq[j]] == .EN);
            if (next_to_number) for (seq[i..j]) |k| {
                types[k] = .EN;
            };
            i = j;
        }
        // W6, W7.
        for (seq) |k| switch (types[k]) {
            .ES, .ET, .CS => types[k] = .ON,
            else => {},
        };
        strong = sos;
        for (seq) |k| switch (types[k]) {
            .L, .R => strong = types[k],
            .EN => if (strong == .L) {
                types[k] = .L;
            },
            else => {},
        };

        try p.bracketPairs(gpa, types, seq, sos, embedding);

        // N1, N2: neutrals between two strong types of one direction take it; others take
        // the embedding direction.
        i = 0;
        while (i < seq.len) {
            if (!isNeutral(types[seq[i]])) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < seq.len and isNeutral(types[seq[j]])) j += 1;
            const before = if (i == 0) sos else strongOf(types[seq[i - 1]]) orelse embedding;
            const after = if (j == seq.len) eos else strongOf(types[seq[j]]) orelse embedding;
            const t = if (before == after) before else embedding;
            for (seq[i..j]) |k| types[k] = t;
            i = j;
        }

        // I1, I2.
        for (seq) |k| {
            const t = types[k];
            if (level % 2 == 0) {
                if (t == .R) p.levels[k] += 1 else if (t == .AN or t == .EN) p.levels[k] += 2;
            } else if (t == .L or t == .EN or t == .AN) p.levels[k] += 1;
        }
    }

    /// N0: paired brackets take the direction of what they enclose.
    fn bracketPairs(
        p: *Paragraph,
        gpa: Allocator,
        types: []Class,
        seq: []const u32,
        sos: Class,
        embedding: Class,
    ) Allocator.Error!void {
        const Open = struct { closing: u21, at: u32 };
        var stack: [63]Open = undefined;
        var depth: usize = 0;
        var pairs: std.ArrayList([2]u32) = .empty;
        defer pairs.deinit(gpa);
        scan: for (seq, 0..) |k, i| {
            if (types[k] != .ON) continue;
            const b = bracketOf(p.codepoints[k]) orelse continue;
            if (b.open) {
                if (depth == stack.len) break :scan;
                stack[depth] = .{ .closing = canonicalBracket(b.pair), .at = @intCast(i) };
                depth += 1;
                continue;
            }
            const cp = canonicalBracket(p.codepoints[k]);
            var j = depth;
            while (j > 0) {
                j -= 1;
                if (stack[j].closing == cp) {
                    try pairs.append(gpa, .{ stack[j].at, @intCast(i) });
                    depth = j;
                    break;
                }
            }
        }
        std.mem.sort([2]u32, pairs.items, {}, struct {
            fn less(_: void, a: [2]u32, b: [2]u32) bool {
                return a[0] < b[0];
            }
        }.less);
        for (pairs.items) |pair| {
            var inside_embedding = false;
            var inside_opposite = false;
            for (seq[pair[0] + 1 .. pair[1]]) |k| {
                const d = strongOf(types[k]) orelse continue;
                if (d == embedding) inside_embedding = true else inside_opposite = true;
            }
            const t: Class = if (inside_embedding) embedding else if (inside_opposite) blk: {
                var before = sos;
                var j = pair[0];
                while (j > 0) {
                    j -= 1;
                    if (strongOf(types[seq[j]])) |d| {
                        before = d;
                        break;
                    }
                }
                break :blk if (before != embedding) before else embedding;
            } else continue;
            for ([2]u32{ pair[0], pair[1] }) |at| {
                types[seq[at]] = t;
                // Marks after a bracket that changed go with it.
                var j = at + 1;
                while (j < seq.len and p.classes[seq[j]] == .NSM) : (j += 1) types[seq[j]] = t;
            }
        }
    }
};

const none = std.math.maxInt(u32);
const removed_level = 0xff;

/// The length of the unit at `i`: an escape sequence, a UTF-8 sequence, or one byte.
fn unitLen(text: []const u8, i: usize) usize {
    if (text[i] == 0x1b) return @max(1, ansi.sequenceLen(text[i..]));
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return 1;
    if (i + len > text.len) return 1;
    _ = std.unicode.utf8Decode(text[i..][0..len]) catch return 1;
    return len;
}

fn isSgr(bytes: []const u8) bool {
    return bytes.len >= 3 and bytes[1] == '[' and bytes[bytes.len - 1] == 'm';
}

fn nextLevel(level: u8, rtl: bool) u8 {
    return if (rtl) (level + 1) | 1 else (level + 2) & ~@as(u8, 1);
}

fn isRemoved(c: Class) bool {
    return switch (c) {
        .LRE, .RLE, .LRO, .RLO, .PDF, .BN => true,
        else => false,
    };
}

/// Explicit direction controls, which are not drawn.
fn isControl(c: Class) bool {
    return switch (c) {
        .LRE, .RLE, .LRO, .RLO, .PDF, .LRI, .RLI, .FSI, .PDI => true,
        else => false,
    };
}

fn isIsolateInitiator(c: Class) bool {
    return c == .LRI or c == .RLI or c == .FSI;
}

fn isNeutral(c: Class) bool {
    return switch (c) {
        .B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI => true,
        else => false,
    };
}

/// The direction a resolved type counts as for N0-N2: numbers are right to left.
fn strongOf(c: Class) ?Class {
    return switch (c) {
        .L => .L,
        .R, .AL, .EN, .AN => .R,
        else => null,
    };
}

/// P2, P3: 0 or 1 for the first strong character from `start`, skipping isolates; null
/// when there is none. `in_isolate` stops at the PDI that closes the one being measured.
fn firstStrong(classes: []const Class, start: usize, in_isolate: bool) ?u8 {
    var depth: usize = 0;
    for (classes[start..]) |c| switch (c) {
        .L => if (depth == 0) return 0,
        .R, .AL => if (depth == 0) return 1,
        .LRI, .RLI, .FSI => depth += 1,
        .PDI => if (depth > 0) {
            depth -= 1;
        } else if (in_isolate) return null,
        .B => return null,
        else => {},
    };
    return null;
}

/// BD9: each isolate initiator's matching PDI and each PDI's initiator, or `none`.
fn matchIsolates(classes: []const Class, matching: []u32) void {
    @memset(matching, none);
    var open: [max_depth * 4]u32 = undefined;
    var depth: usize = 0;
    var overflow: usize = 0;
    for (classes, 0..) |c, k| switch (c) {
        .LRI, .RLI, .FSI => if (depth < open.len) {
            open[depth] = @intCast(k);
            depth += 1;
        } else {
            overflow += 1;
        },
        .PDI => if (overflow > 0) {
            overflow -= 1;
        } else if (depth > 0) {
            depth -= 1;
            matching[open[depth]] = @intCast(k);
            matching[k] = open[depth];
        },
        .B => depth = 0,
        else => {},
    };
}

/// L2: from the highest level down to the lowest odd one, reverses every run at that level
/// or higher.
fn reverseRuns(comptime T: type, items: []T, levels: []u8) void {
    var highest: u8 = 0;
    var lowest_odd: u8 = max_depth + 2;
    for (levels) |l| {
        highest = @max(highest, l);
        if (l % 2 == 1) lowest_odd = @min(lowest_odd, l);
    }
    var level = highest;
    while (level >= lowest_odd and level > 0) : (level -= 1) {
        var i: usize = 0;
        while (i < levels.len) {
            if (levels[i] < level) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < levels.len and levels[j] >= level) j += 1;
            std.mem.reverse(T, items[i..j]);
            std.mem.reverse(u8, levels[i..j]);
            i = j;
        }
    }
}

/// `text` in visual order, each of its lines a paragraph of its own (`Paragraph.writeLine`).
/// The caller owns the result.
pub fn reorder(gpa: Allocator, text: []const u8, options: Options) Allocator.Error![]u8 {
    return lines(gpa, text, null, options);
}

/// `text` in visual order with each of its lines word-wrapped to `limit` columns first
/// (`width.Wrapper`), so a wrapped right-to-left line starts at its logical start. Lines
/// with nothing right to left are copied as they are. The caller owns the result.
pub fn lines(
    gpa: Allocator,
    text: []const u8,
    limit: ?usize,
    options: Options,
) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    writeLines(gpa, &out.writer, text, limit, options) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `lines` with the default options, the shape of `Table.bidi`.
pub fn wrapped(gpa: Allocator, text: []const u8, limit: ?usize) Allocator.Error![]u8 {
    return lines(gpa, text, limit, .{});
}

/// `lines` written to `w`.
pub fn writeLines(
    gpa: Allocator,
    w: *Writer,
    text: []const u8,
    limit: ?usize,
    options: Options,
) (Writer.Error || Allocator.Error)!void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |raw| {
        if (!first) try w.writeByte('\n');
        first = false;
        if (options.base != .rtl and !needed(raw)) {
            if (limit) |l| try display.wrap(w, raw, @max(l, 1)) else try w.writeAll(raw);
            continue;
        }
        const shaped = if (options.shape) try shape(gpa, raw) else raw;
        defer if (options.shape) gpa.free(shaped);
        var p: Paragraph = try .init(gpa, shaped, options.base);
        defer p.deinit(gpa);
        if (limit) |l| {
            var wrapper: display.Wrapper = .init(shaped, @max(l, 1));
            var row_first = true;
            while (wrapper.next()) |row| {
                if (!row_first) try w.writeByte('\n');
                row_first = false;
                const start = row.bytes.ptr - shaped.ptr;
                try p.writeLine(gpa, w, start, start + row.bytes.len, options.mirror);
            }
        } else try p.writeLine(gpa, w, 0, shaped.len, options.mirror);
    }
}

/// The Joining_Type property: how an Arabic-script letter joins its neighbors.
pub const Joining = enum(u3) {
    /// Does not join: U, and anything not listed.
    none,
    /// Transparent: marks between letters, skipped.
    transparent,
    /// Joins the letter before it (in logical order) only.
    right,
    /// Joins the letter after it only.
    left,
    /// Joins both.
    dual,
    /// Causes joining (tatweel, ZWJ).
    causing,
};

/// The Joining_Type of `cp`.
pub fn joiningOf(cp: u21) Joining {
    return @fromBackingInt(@intCast(runValue(&tables.joining, cp, 3)));
}

fn formsOf(cp: u21) ?[4]u16 {
    const Entry = struct { u21, [4]u16 };
    const i = std.sort.binarySearch(Entry, &tables.forms, cp, struct {
        fn order(key: u21, item: Entry) std.math.Order {
            return std.math.order(key, item[0]);
        }
    }.order) orelse return null;
    return tables.forms[i][1];
}

/// `text`, in logical order, with Arabic letters replaced by their isolated, final,
/// initial, or medial presentation forms (U+FB50-U+FEFF) as their neighbors join them, and
/// lam followed by alef as one ligature. Letters without presentation forms (most of
/// the Arabic Extended blocks, Syriac, N'Ko) are left as they are. The caller owns the
/// result.
pub fn shape(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);
    var bytes: std.ArrayList([2]u32) = .empty;
    defer bytes.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const len = unitLen(text, i);
        const cp: u21 = if (len == 1 and text[i] >= 0x80 or text[i] == 0x1b)
            0xfffd
        else
            std.unicode.utf8Decode(text[i..][0..len]) catch 0xfffd;
        try cps.append(gpa, cp);
        try bytes.append(gpa, .{ @intCast(i), @intCast(i + len) });
        i += len;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var k: usize = 0;
    while (k < cps.items.len) : (k += 1) {
        const cp = cps.items[k];
        const forms = formsOf(cp) orelse {
            const range = bytes.items[k];
            try out.appendSlice(gpa, text[range[0]..range[1]]);
            continue;
        };
        const joining = joiningOf(cp);
        const before = neighbor(cps.items, k, false);
        const after = neighbor(cps.items, k, true);
        const joins_before = (joining == .right or joining == .dual or joining == .causing) and
            before != null and joinsForward(joiningOf(cps.items[before.?]));
        const joins_after = (joining == .left or joining == .dual or joining == .causing) and
            after != null and joinsBackward(joiningOf(cps.items[after.?]));
        // Lam and the alef right after it are one ligature.
        if (cp == 0x644 and k + 1 < cps.items.len) if (lamAlef(cps.items[k + 1])) |lig| {
            try appendCodepoint(gpa, &out, if (joins_before) lig[2] else lig[1]);
            k += 1;
            continue;
        };
        const wanted: usize = if (joins_before and joins_after)
            3
        else if (joins_before)
            1
        else if (joins_after)
            2
        else
            0;
        var form: u21 = forms[wanted];
        if (form == 0) form = forms[0];
        if (form == 0) form = cp;
        try appendCodepoint(gpa, &out, form);
    }
    return out.toOwnedSlice(gpa);
}

fn lamAlef(alef: u21) ?[3]u16 {
    for (tables.lam_alef) |lig| if (lig[0] == alef) return lig;
    return null;
}

/// The nearest codepoint before (or after) `k` that is not transparent.
fn neighbor(cps: []const u21, k: usize, forward: bool) ?usize {
    var j = k;
    while (true) {
        if (forward) {
            j += 1;
            if (j >= cps.len) return null;
        } else {
            if (j == 0) return null;
            j -= 1;
        }
        if (joiningOf(cps[j]) != .transparent) return j;
    }
}

fn joinsForward(j: Joining) bool {
    return j == .left or j == .dual or j == .causing;
}

fn joinsBackward(j: Joining) bool {
    return j == .right or j == .dual or j == .causing;
}

fn appendCodepoint(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
    try out.appendSlice(gpa, buffer[0..len]);
}

const testing = std.testing;

fn expectReorder(expected: []const u8, text: []const u8, options: Options) !void {
    const got = try reorder(testing.allocator, text, options);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test reorder {
    try expectReorder("abc", "abc", .{});
    try expectReorder("abc \u{5d2}\u{5d1}\u{5d0}", "abc \u{5d0}\u{5d1}\u{5d2}", .{});
    // A right-to-left paragraph: the English stays in its order, at the right.
    try expectReorder("\u{5d1}\u{5d0} abc", "abc \u{5d0}\u{5d1}", .{ .base = .rtl });
    try expectReorder("abc \u{5d1}\u{5d0}", "\u{5d0}\u{5d1} abc", .{});
    // Numbers keep their order inside right-to-left text.
    try expectReorder("123 \u{5d0}", "\u{5d0} 123", .{});
    // Brackets are mirrored in a right-to-left run.
    try expectReorder("(\u{5d1}\u{5d0})", "(\u{5d0}\u{5d1})", .{ .base = .rtl });
    // A mark stays after its letter.
    try expectReorder("\u{5d1}\u{5d0}\u{5b8}", "\u{5d0}\u{5b8}\u{5d1}", .{});
    // Colors stay on the text they were on, and each line is a paragraph.
    try expectReorder(
        "\x1b[1m\u{5d1}\x1b[0m\u{5d0}\nx",
        "\u{5d0}\x1b[1m\u{5d1}\x1b[0m\nx",
        .{},
    );
    try expectReorder("\x1b[1m\u{5d1}\x1b[0m\u{5d0}", "\u{5d0}\x1b[1m\u{5d1}", .{});
    // A right-to-left paragraph of left-to-right text: the period goes to the left.
    try expectReorder(".abc", "abc.", .{ .base = .rtl });
}

test lines {
    // Wrapped first, then reordered: the first row holds the first words.
    const got = try lines(
        testing.allocator,
        "\u{5d0}\u{5d1} \u{5d2}\u{5d3} \u{5d4}\u{5d5}",
        5,
        .{},
    );
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\u{5d3}\u{5d2} \u{5d1}\u{5d0}\n\u{5d5}\u{5d4}", got);
}

test needed {
    try testing.expect(!needed("plain ascii, ünïcödé, 日本語"));
    try testing.expect(needed("\u{5d0}"));
    try testing.expect(needed("\u{627}"));
    try testing.expect(needed("x\u{2067}y")); // RLI
}

test shape {
    // بيت: beh initial, yeh medial, teh final.
    const got = try shape(testing.allocator, "\u{628}\u{64a}\u{62a}");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\u{fe91}\u{fef4}\u{fe96}", got);
    // لا: lam alef as one ligature; سلام: seen, lam-alef final, meem isolated.
    const la = try shape(testing.allocator, "\u{644}\u{627} \u{633}\u{644}\u{627}\u{645}");
    defer testing.allocator.free(la);
    try testing.expectEqualStrings("\u{fefb} \u{feb3}\u{fefc}\u{fee1}", la);
    // A mark between letters does not break the join.
    const marked = try shape(testing.allocator, "\u{628}\u{64e}\u{62a}");
    defer testing.allocator.free(marked);
    try testing.expectEqualStrings("\u{fe91}\u{64e}\u{fe96}", marked);
}

/// Runs every case of a `BidiCharacterTest.txt`; returns how many passed and how many ran.
fn conformance(gpa: Allocator, data: []const u8, report: bool) !struct { usize, usize } {
    var passed: usize = 0;
    var cases: usize = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ';');
        const cps = fields.next() orelse continue;
        const direction = fields.next() orelse continue;
        const para_level = fields.next() orelse continue;
        const levels_field = fields.next() orelse continue;
        const order_field = fields.next() orelse continue;
        text.clearRetainingCapacity();
        var tokens = std.mem.tokenizeScalar(u8, cps, ' ');
        while (tokens.next()) |t| try appendCodepoint(gpa, &text, try std.fmt.parseInt(u21, t, 16));
        cases += 1;
        const base: Direction = switch (direction[0]) {
            '0' => .ltr,
            '1' => .rtl,
            else => .auto,
        };
        var p: Paragraph = try .init(gpa, text.items, base);
        defer p.deinit(gpa);
        const n = p.codepoints.len;
        const levels = try gpa.alloc(u8, n);
        defer gpa.free(levels);
        p.lineLevels(0, n, levels);
        const order = try p.visualOrder(gpa, 0, n);
        defer gpa.free(order);
        var ok = p.level == try std.fmt.parseInt(u8, std.mem.trim(u8, para_level, " "), 10);
        var level_tokens = std.mem.tokenizeScalar(u8, levels_field, ' ');
        var k: usize = 0;
        while (level_tokens.next()) |t| : (k += 1) {
            if (k >= n) break;
            const expected: u8 = if (t[0] == 'x')
                removed_level
            else
                try std.fmt.parseInt(u8, t, 10);
            if (expected != levels[k]) ok = false;
        }
        if (k != n) ok = false;
        var order_tokens = std.mem.tokenizeScalar(u8, order_field, ' ');
        k = 0;
        while (order_tokens.next()) |t| : (k += 1) {
            if (k >= order.len or order[k] != try std.fmt.parseInt(u32, t, 10)) ok = false;
        }
        if (k != order.len) ok = false;
        if (ok) passed += 1 else if (report) std.debug.print("bidi case failed: {s}\n", .{line});
    }
    return .{ passed, cases };
}

test "Unicode's bidi character test" {
    const passed, const cases = try conformance(
        testing.allocator,
        @embedFile("testdata/BidiCharacterTest.txt"),
        true,
    );
    try testing.expect(cases > 2000);
    try testing.expectEqual(cases, passed);
}
