//! Clickable regions of a view, as bubblezone's: a view marks parts of its text with an
//! id and an index (`begin`, `end`), the marks take no room, and laying the text out in
//! cells (`Buffer.layout`) records where each part landed. A mouse event then says which
//! part it hit (`input.Mouse.inZone`), so a component inside joined, padded, or bordered
//! layouts maps clicks without knowing where it is drawn.
//!
//! ```zig
//! const rows = term.zone.id("rows");
//! // in view: each item's row is part `i` of the zone
//! try term.zone.begin(w, rows, i);
//! try w.writeAll(item);
//! try term.zone.end(w);
//! // in update, on a mouse message (`tui.Program` attaches the last frame's zones):
//! if (mouse.inZone(rows)) |hit| choose(hit.index);
//! ```
//!
//! A part is one row: a line break ends the parts open on it, and a line the terminal
//! wraps carries them onto the next row. Mark each line of a block (`block`), not the
//! block as a whole, so the parts survive being placed beside other blocks. Parts with the
//! same id and index make one region; `Hit` gives the event's place in it.
//!
//! The marks are OSC 7700 sequences. `Buffer` drops them, as do `ansi.strip` and
//! `ansi.downsample`, so they never reach a terminal through those.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ansi = @import("ansi.zig");

/// The OSC number of the marks.
const code = "7700";

/// An id for `name`: components default to one of their own (`id("list")`), and a view
/// with two of a kind gives one another.
pub fn id(name: []const u8) u32 {
    return std.hash.Fnv1a_32.hash(name);
}

/// Starts part `index` of zone `zone_id`, at the column the text has reached.
pub fn begin(w: *Writer, zone_id: u32, index: u32) Writer.Error!void {
    try w.print(ansi.osc ++ code ++ ";{d};{d}" ++ ansi.st, .{ zone_id, index });
}

/// Ends the part begun last that is still open.
pub fn end(w: *Writer) Writer.Error!void {
    try w.writeAll(ansi.osc ++ code ++ ansi.st);
}

/// Writes `text` with each of its lines marked as part `index` of `zone_id`.
pub fn block(w: *Writer, zone_id: u32, index: u32, text: []const u8) Writer.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try w.writeByte('\n');
        first = false;
        try begin(w, zone_id, index);
        try w.writeAll(line);
        try end(w);
    }
}

/// Whether the escape sequence `sequence` is a mark.
pub fn isMark(sequence: []const u8) bool {
    const prefix = ansi.osc ++ code;
    if (!std.mem.startsWith(u8, sequence, prefix) or sequence.len == prefix.len) return false;
    const next = sequence[prefix.len];
    return next == ';' or next == 0x07 or next == 0x1b;
}

/// A mark's meaning, from its OSC data (what follows `ESC ]`); null for other OSCs.
pub const Mark = union(enum) {
    begin: struct { id: u32, index: u32 },
    end,

    pub fn parse(data: []const u8) ?Mark {
        if (!std.mem.startsWith(u8, data, code)) return null;
        const rest = data[code.len..];
        if (rest.len == 0) return .end;
        if (rest[0] != ';') return null;
        var fields = std.mem.splitScalar(u8, rest[1..], ';');
        const zone_id = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch
            return null;
        const index = std.fmt.parseInt(u32, fields.next() orelse "0", 10) catch return null;
        return .{ .begin = .{ .id = zone_id, .index = index } };
    }
};

/// One part on one row: columns `start` up to `end`.
pub const Span = struct {
    id: u32,
    index: u32,
    row: usize,
    start: usize,
    end: usize,
};

/// A rectangle of cells.
pub const Rect = struct {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
};

/// Where a mouse event fell in a zone: the part, and the place in it from its top left.
pub const Hit = struct {
    index: u32,
    x: usize,
    y: usize,
};

/// The parts of a laid-out frame, kept by `Buffer`.
pub const Map = struct {
    spans: std.ArrayList(Span) = .empty,

    pub fn deinit(m: *Map, gpa: Allocator) void {
        m.spans.deinit(gpa);
        m.* = undefined;
    }

    /// The part of zone `zone_id` at column `x`, row `y`, if any.
    pub fn hit(m: *const Map, zone_id: u32, x: usize, y: usize) ?Hit {
        for (m.spans.items) |s| {
            if (s.id != zone_id or s.row != y or x < s.start or x >= s.end) continue;
            const area = m.find(zone_id, s.index).?;
            return .{ .index = s.index, .x = x - area.x, .y = y - area.y };
        }
        return null;
    }

    /// The rectangle around part `index` of zone `zone_id`; null when it is not drawn.
    pub fn find(m: *const Map, zone_id: u32, index: u32) ?Rect {
        var left: usize = std.math.maxInt(usize);
        var top: usize = std.math.maxInt(usize);
        var right: usize = 0;
        var bottom: usize = 0;
        for (m.spans.items) |s| {
            if (s.id != zone_id or s.index != index or s.end <= s.start) continue;
            left = @min(left, s.start);
            top = @min(top, s.row);
            right = @max(right, s.end);
            bottom = @max(bottom, s.row + 1);
        }
        if (right == 0) return null;
        return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
    }
};

test "marks: written, recognized, parsed" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try begin(&out.writer, 42, 7);
    try end(&out.writer);
    const text = out.written();
    const first = ansi.sequenceLen(text);
    try std.testing.expect(isMark(text[0..first]));
    try std.testing.expect(isMark(text[first..]));
    try std.testing.expect(!isMark(ansi.osc ++ "77001;x" ++ ansi.st));
    const parsed = Mark.parse(text[2 .. first - 2]).?;
    try std.testing.expectEqual(42, parsed.begin.id);
    try std.testing.expectEqual(7, parsed.begin.index);
    try std.testing.expectEqual(Mark.end, Mark.parse(code).?);
    try std.testing.expectEqual(null, Mark.parse("8;;https://x"));
}
