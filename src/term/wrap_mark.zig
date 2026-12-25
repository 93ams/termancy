//! Marks where a view broke a line to fit, so that text selected on the screen is copied as
//! the line it was (`tui.Program.Options.selection`): one at the end of the row broken, with
//! the spaces dropped there, and one where the text goes on in the row below. They take no
//! room, and `Buffer.layout` records where they landed (`Buffer.wraps`), with the breaks it
//! makes itself where a line is wider than the frame.
//!
//! ```zig
//! var rows: term.width.Wrapper = .init(line, width);
//! while (rows.next()) |row| try row.writeMarked(w); // the text, marked
//! ```
//!
//! The marks are OSC 7702 sequences. `Buffer` drops them, as do `ansi.strip` and
//! `ansi.downsample`: write them to a frame, not to a terminal.

const std = @import("std");
const Writer = std.Io.Writer;
const ansi = @import("ansi.zig");

const code = "7702";

/// What a mark says about the column it is at.
pub const Mark = union(enum) {
    /// The row's text ends here and goes on in the next row, after this many spaces that
    /// the break took the place of.
    end: usize,
    /// The text of the row above goes on here.
    start,

    /// The mark in an OSC's data (what follows `ESC ]`); null for other OSCs.
    pub fn parse(data: []const u8) ?Mark {
        if (!std.mem.startsWith(u8, data, code)) return null;
        const rest = data[code.len..];
        if (rest.len == 0) return .start;
        if (rest[0] != ';') return null;
        // Text drawn may hold a mark of its own: 16 bits keep what it can add small.
        return .{ .end = std.fmt.parseInt(u16, rest[1..], 10) catch return null };
    }
};

/// Ends a row whose line goes on in the next one, `spaces` dropped between them.
pub fn end(w: *Writer, spaces: usize) Writer.Error!void {
    try w.print(ansi.osc ++ code ++ ";{d}" ++ ansi.st, .{spaces});
}

/// Starts the text of a row that goes on from the one above.
pub fn start(w: *Writer) Writer.Error!void {
    try w.writeAll(ansi.osc ++ code ++ ansi.st);
}

test "Mark.parse: marks, and what only looks like one" {
    const testing = std.testing;
    try testing.expectEqual(Mark.start, Mark.parse("7702").?);
    try testing.expectEqual(Mark{ .end = 2 }, Mark.parse("7702;2").?);
    for ([_][]const u8{ "7702;", "7702;x", "77021", "770", "7702;18446744073709551615" }) |data| {
        try testing.expectEqual(null, Mark.parse(data));
    }
}

/// Whether the escape sequence `sequence` is a mark.
pub fn isMark(sequence: []const u8) bool {
    const prefix = ansi.osc ++ code;
    if (!std.mem.startsWith(u8, sequence, prefix) or sequence.len == prefix.len) return false;
    const next = sequence[prefix.len];
    return next == ';' or next == 0x07 or next == 0x1b;
}
