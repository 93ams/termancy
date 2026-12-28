//! Generates `src/term/bidi_tables.zig` from the Unicode Character Database: each
//! codepoint's bidirectional class, mirrored glyphs and paired brackets, and the Arabic
//! joining types and presentation forms that `term.bidi.shape` uses. Run after downloading a
//! new UCD release:
//!
//!     zig run tools/bidi.zig -- <ucd> 17.0.0 > src/term/bidi_tables.zig
//!     zig fmt src/term/bidi_tables.zig
//!
//! where `<ucd>` holds `extracted/DerivedBidiClass.txt`, `BidiMirroring.txt`,
//! `BidiBrackets.txt`, `ArabicShaping.txt`, and `UnicodeData.txt` (laid out as on
//! unicode.org). The tests read `src/term/testdata/BidiCharacterTest.txt`, every 40th case of
//! the UCD's own file, header kept:
//!
//!     awk '/^#/ || (++n % 40 == 1)' <ucd>/BidiCharacterTest.txt \
//!         > src/term/testdata/BidiCharacterTest.txt
//!
//! Tables are runs (a start codepoint and a value, sorted) searched by halving, which keeps
//! them a few kilobytes; only programs that use `term.bidi` carry them.

const std = @import("std");
const Io = std.Io;

const count = 0x110000;

/// The bidirectional classes, in the order `term.bidi.Class` numbers them.
const class_names = [_][]const u8{
    "L",  "R",  "AL",  "EN",  "ES",  "ET",  "AN",  "CS",  "NSM", "BN",  "B",   "S",
    "WS", "ON", "LRE", "LRO", "RLE", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI",
};

/// The long names `@missing` lines use.
const long_names = [_][2][]const u8{
    .{ "Left_To_Right", "L" },     .{ "Right_To_Left", "R" },
    .{ "Arabic_Letter", "AL" },    .{ "European_Terminator", "ET" },
    .{ "Boundary_Neutral", "BN" }, .{ "European_Number", "EN" },
    .{ "Arabic_Number", "AN" },    .{ "Other_Neutral", "ON" },
    .{ "Nonspacing_Mark", "NSM" }, .{ "White_Space", "WS" },
};

/// The joining types, in the order `term.bidi` numbers them.
const joining_names = [_][]const u8{ "U", "T", "R", "L", "D", "C" };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: zig run tools/bidi.zig -- <ucd directory> <version>\n", .{});
        std.process.exit(2);
    }
    var dir = try Io.Dir.cwd().openDir(io, args[1], .{});
    defer dir.close(io);
    const version = args[2];

    // Bidirectional classes: the `@missing` defaults, then the listed codepoints.
    const classes = try arena.alloc(u8, count);
    @memset(classes, 0);
    const bidi_path = "extracted/DerivedBidiClass.txt";
    const bidi_text = try dir.readFileAlloc(io, bidi_path, arena, .unlimited);
    for ([_]bool{ true, false }) |missing_pass| {
        var lines = std.mem.splitScalar(u8, bidi_text, '\n');
        while (lines.next()) |raw| {
            const missing = std.mem.startsWith(u8, raw, "# @missing: ");
            if (missing != missing_pass) continue;
            const entry = parseLine(if (missing) raw["# @missing: ".len..] else raw) orelse
                continue;
            var name = entry.fields[0];
            for (long_names) |pair| if (std.mem.eql(u8, pair[0], name)) {
                name = pair[1];
            };
            const value = indexOf(&class_names, name) orelse return error.UnknownValue;
            @memset(classes[entry.first .. entry.last + 1], @intCast(value));
        }
    }

    // General categories and decompositions, for joining types and presentation forms.
    const transparent = try arena.alloc(bool, count);
    @memset(transparent, false);
    const Forms = struct { isolated: u21 = 0, final: u21 = 0, initial: u21 = 0, medial: u21 = 0 };
    var forms: std.AutoArrayHashMapUnmanaged(u21, Forms) = .empty;
    const Ligature = struct { first: u21, second: u21, isolated: u21 = 0, final: u21 = 0 };
    var ligatures: std.ArrayList(Ligature) = .empty;
    var lines = try fileLines(arena, io, dir, "UnicodeData.txt");
    var range_start: ?u21 = null;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields: [15][]const u8 = undefined;
        var parts = std.mem.splitScalar(u8, line, ';');
        for (&fields) |*f| f.* = parts.next() orelse "";
        const cp = try std.fmt.parseInt(u21, fields[0], 16);
        const gc = fields[2];
        const none = std.mem.eql(u8, gc, "Mn") or std.mem.eql(u8, gc, "Me") or
            std.mem.eql(u8, gc, "Cf");
        if (std.mem.endsWith(u8, fields[1], "First>")) {
            range_start = cp;
            continue;
        }
        const first = range_start orelse cp;
        range_start = null;
        if (none) @memset(transparent[first .. cp + 1], true);
        // `<initial> 0628` and the like: the form `cp` of the letter 0628.
        const decomposition = fields[5];
        if (decomposition.len == 0 or decomposition[0] != '<') continue;
        const close = std.mem.indexOfScalar(u8, decomposition, '>') orelse continue;
        const tag = decomposition[1..close];
        var targets = std.mem.tokenizeScalar(u8, decomposition[close + 1 ..], ' ');
        var target: [3]u21 = undefined;
        var n: usize = 0;
        while (targets.next()) |t| : (n += 1) {
            if (n == target.len) break;
            target[n] = try std.fmt.parseInt(u21, t, 16);
        }
        const is_form = std.mem.eql(u8, tag, "isolated") or std.mem.eql(u8, tag, "final") or
            std.mem.eql(u8, tag, "initial") or std.mem.eql(u8, tag, "medial");
        if (!is_form) continue;
        // Only the forms of the Arabic presentation blocks.
        if (!(cp >= 0xfb50 and cp <= 0xfdff) and !(cp >= 0xfe70 and cp <= 0xfeff)) continue;
        if (n == 1) {
            const got = try forms.getOrPut(arena, target[0]);
            if (!got.found_existing) got.value_ptr.* = .{};
            const slot = if (std.mem.eql(u8, tag, "isolated"))
                &got.value_ptr.isolated
            else if (std.mem.eql(u8, tag, "final"))
                &got.value_ptr.final
            else if (std.mem.eql(u8, tag, "initial"))
                &got.value_ptr.initial
            else
                &got.value_ptr.medial;
            // The first form listed wins; later ones are compatibility duplicates.
            if (slot.* == 0) slot.* = cp;
        } else if (n == 2 and target[0] == 0x644 and cp >= 0xfef5) {
            // Lam with alef: the one ligature Arabic text needs.
            var lig: ?*Ligature = null;
            for (ligatures.items) |*l| if (l.second == target[1]) {
                lig = l;
            };
            if (lig == null) {
                try ligatures.append(arena, .{ .first = target[0], .second = target[1] });
                lig = &ligatures.items[ligatures.items.len - 1];
            }
            if (std.mem.eql(u8, tag, "isolated")) lig.?.isolated = cp;
            if (std.mem.eql(u8, tag, "final")) lig.?.final = cp;
        }
    }

    // Joining types: transparent for unlisted marks and format characters, else listed.
    const joining = try arena.alloc(u8, count);
    for (joining, transparent) |*j, t| j.* = if (t) 1 else 0;
    lines = try fileLines(arena, io, dir, "ArabicShaping.txt");
    while (lines.next()) |line| {
        const entry = parseLine(line) orelse continue;
        if (entry.fields.len < 2) return error.MissingValue;
        const value = indexOf(&joining_names, entry.fields[1]) orelse return error.UnknownValue;
        @memset(joining[entry.first .. entry.last + 1], @intCast(value));
    }

    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    const w = &stdout.interface;
    try w.print(
        \\//! Generated by `zig run tools/bidi.zig`; do not edit. From the Unicode Character
        \\//! Database {s} (© Unicode, Inc., under the Unicode License v3). See `bidi.zig`.
        \\
        \\/// The Unicode version these tables come from.
        \\pub const version = "{s}";
        \\
        \\/// Runs of one bidirectional class: the first codepoint shifted left 5, or'd with the
        \\/// class, sorted.
        \\pub const classes = [_]u32{{
        \\
    , .{ version, version });
    try writeRuns(w, classes, 5);
    try w.writeAll(
        \\};
        \\
        \\/// Runs of one joining type, as `classes` but shifted 3.
        \\pub const joining = [_]u32{
        \\
    );
    try writeRuns(w, joining, 3);
    try w.writeAll("};\n\n/// Bidi_Mirroring_Glyph: a codepoint and its mirror, sorted.\n");
    try w.writeAll("pub const mirrors = [_][2]u21{\n");
    lines = try fileLines(arena, io, dir, "BidiMirroring.txt");
    while (lines.next()) |line| {
        const entry = parseLine(line) orelse continue;
        const to = try std.fmt.parseInt(u21, entry.fields[0], 16);
        try w.print("    .{{ 0x{x}, 0x{x} }},\n", .{ entry.first, to });
    }
    try w.writeAll(
        \\};
        \\
        \\/// Bidi_Paired_Bracket: a bracket, its pair, and whether it opens; sorted.
        \\pub const brackets = [_]struct { u21, u21, bool }{
        \\
    );
    lines = try fileLines(arena, io, dir, "BidiBrackets.txt");
    while (lines.next()) |line| {
        const entry = parseLine(line) orelse continue;
        const pair = try std.fmt.parseInt(u21, entry.fields[0], 16);
        const open = std.mem.eql(u8, entry.fields[1], "o");
        try w.print("    .{{ 0x{x}, 0x{x}, {} }},\n", .{ entry.first, pair, open });
    }
    try w.writeAll(
        \\};
        \\
        \\/// An Arabic letter's presentation forms (isolated, final, initial, medial; 0 for none),
        \\/// sorted by the letter.
        \\pub const forms = [_]struct { u21, [4]u16 }{
        \\
    );
    const keys = try arena.dupe(u21, forms.keys());
    std.mem.sort(u21, keys, {}, std.sort.asc(u21));
    for (keys) |letter| {
        const f = forms.get(letter).?;
        try w.print("    .{{ 0x{x}, .{{ 0x{x}, 0x{x}, 0x{x}, 0x{x} }} }},\n", .{
            letter, f.isolated, f.final, f.initial, f.medial,
        });
    }
    try w.writeAll(
        \\};
        \\
        \\/// Lam followed by an alef: the alef, and the ligature's isolated and final forms.
        \\pub const lam_alef = [_][3]u16{
        \\
    );
    for (ligatures.items) |l| {
        try w.print("    .{{ 0x{x}, 0x{x}, 0x{x} }},\n", .{ l.second, l.isolated, l.final });
    }
    try w.writeAll("};\n");
    try w.flush();
}

fn writeRuns(w: *Io.Writer, values: []const u8, comptime shift: u5) !void {
    var n: usize = 0;
    for (values, 0..) |v, cp| {
        if (cp > 0 and values[cp - 1] == v) continue;
        const run = (@as(u32, @intCast(cp)) << shift) | v;
        try w.print("{s}0x{x},", .{ if (n % 8 == 0) "    " else " ", run });
        n += 1;
        if (n % 8 == 0) try w.writeByte('\n');
    }
    if (n % 8 != 0) try w.writeByte('\n');
}

fn fileLines(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
) !std.mem.SplitIterator(u8, .scalar) {
    const text = try dir.readFileAlloc(io, path, arena, .unlimited);
    return std.mem.splitScalar(u8, text, '\n');
}

const Entry = struct {
    first: u21,
    last: u21,
    fields: []const []const u8,
};

var field_storage: [4][]const u8 = undefined;

/// `0041..005A ; Name ; Value # comment`, or null for a comment or blank line.
fn parseLine(line: []const u8) ?Entry {
    const data = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse
        line.len], " \t\r");
    if (data.len == 0) return null;
    var parts = std.mem.splitScalar(u8, data, ';');
    const range = std.mem.trim(u8, parts.next().?, " ");
    var n: usize = 0;
    while (parts.next()) |part| : (n += 1) {
        if (n == field_storage.len) break;
        field_storage[n] = std.mem.trim(u8, part, " ");
    }
    const dots = std.mem.indexOf(u8, range, "..");
    const first = std.fmt.parseInt(u21, range[0 .. dots orelse range.len], 16) catch return null;
    const last = if (dots) |d|
        std.fmt.parseInt(u21, range[d + 2 ..], 16) catch return null
    else
        first;
    return .{ .first = first, .last = last, .fields = field_storage[0..n] };
}

fn indexOf(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |candidate, i| if (std.mem.eql(u8, candidate, name)) return i;
    return null;
}
