//! `plain` - text from somebody else, made fit to show: a file's, a server's, or a model's
//! text could otherwise clear the screen, retitle the terminal, write its clipboard, or show
//! its words in another order than they stand in.
//!
//! ```zig
//! try out.print("{f}\n", .{plain.shown(server.name, .{ .lines = false })});
//! ```
//!
//! Imported by `term`, `cfg`, and `sys` (`term.plain`, `sys.plain`); it imports only `std`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    /// Line feeds and tabs stay. Without it each of them is a space, and so is every other
    /// character that breaks a line.
    lines: bool = true,
    /// For every other character that `isUnsafe`.
    unsafe: []const u8 = "",
    /// For each byte that is not UTF-8.
    invalid: []const u8 = "?",
};

/// Whether `c` moves the cursor or starts an escape sequence (C0, DEL, and C1), breaks the line,
/// or turns the direction of the text around it. True of line feeds and tabs too.
pub fn isUnsafe(c: u21) bool {
    return switch (c) {
        0...0x1f, 0x7f...0x9f => true,
        0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
}

/// `text` character by character, whatever bytes are in it.
pub const Iterator = struct {
    rest: []const u8,

    pub const Piece = struct {
        bytes: []const u8,
        /// Null for a byte that is not UTF-8.
        point: ?u21,
    };

    pub fn next(it: *Iterator) ?Piece {
        if (it.rest.len == 0) return null;
        const len = std.unicode.utf8ByteSequenceLength(it.rest[0]) catch 0;
        const point = if (len > 0 and len <= it.rest.len)
            std.unicode.utf8Decode(it.rest[0..len]) catch null
        else
            null;
        // Of what is not UTF-8, only the first byte is known to be wrong.
        const bytes = it.rest[0..if (point == null) 1 else len];
        it.rest = it.rest[bytes.len..];
        return .{ .bytes = bytes, .point = point };
    }
};

pub fn write(w: *Io.Writer, text: []const u8, options: Options) Io.Writer.Error!void {
    var it: Iterator = .{ .rest = text };
    while (it.next()) |piece| {
        const c = piece.point orelse {
            try w.writeAll(options.invalid);
            continue;
        };
        try w.writeAll(if (!isUnsafe(c)) piece.bytes else switch (c) {
            '\n', '\t' => if (options.lines) piece.bytes else " ",
            '\r', 0x2028, 0x2029 => if (options.lines) options.unsafe else " ",
            else => options.unsafe,
        });
    }
}

/// `write`, in memory.
pub fn alloc(arena: Allocator, text: []const u8, options: Options) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = try .initCapacity(arena, text.len);
    write(&out.writer, text, options) catch return error.OutOfMemory;
    return out.written();
}

/// `write`, for `{f}`.
pub fn shown(text: []const u8, options: Options) Shown {
    return .{ .text = text, .options = options };
}

pub const Shown = struct {
    text: []const u8,
    options: Options,

    pub fn format(s: Shown, w: *Io.Writer) Io.Writer.Error!void {
        return write(w, s.text, s.options);
    }
};

const testing = std.testing;

test write {
    const one_line: Options = .{ .lines = false, .unsafe = "_" };
    for ([_]struct { []const u8, Options, []const u8 }{
        .{ "a\tb\r\nc\n", .{}, "a\tb\nc\n" },
        .{ "a\tb\r\nc\u{2028}", one_line, "a b  c " },
        .{ "\x1b[2J\x1b]0;x\x07red\x08\x7f", .{}, "[2J]0;xred" },
        .{ "\x1b[2J\u{9b}\u{202e}", one_line, "_[2J__" },
        // A C1 control character, alone and as UTF-8.
        .{ "\xc2\x9b2J\x9b2J", .{}, "2J?2J" },
        .{ "caf\u{e9} \u{202e}x \xc3", .{}, "caf\u{e9} x ?" },
        // Cut short by what is one again.
        .{ "\xe2\x1b[", .{ .invalid = "\u{fffd}" }, "\u{fffd}[" },
    }) |case| {
        var buffer: [64]u8 = undefined;
        const got = try std.fmt.bufPrint(&buffer, "{f}", .{shown(case[0], case[1])});
        try testing.expectEqualStrings(case[2], got);
    }
}
