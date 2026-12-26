//! What may be shown of a request and its answer: secrets replaced, by the name they are
//! under and by their value wherever it stands, and a server's text without what a terminal
//! would obey.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = @import("../observability/log.zig");

pub const redacted = log.redacted;

const secret_words = log.default_redact ++ [_][]const u8{
    "passwd", "passphrase", "cookie",      "session",   "credential", "x-auth",      "api-key",
    "apikey", "api_key",    "private_key", "signature", "assertion",  "client-cert",
};

/// Whether a header, a parameter, or a field of a body named so holds a secret.
pub fn isSecretName(name: []const u8) bool {
    for (secret_words) |word| if (std.ascii.findIgnoreCase(name, word) != null) return true;
    return false;
}

/// Writes `text` with each of `secrets` replaced, and with a space for each character that
/// breaks the line, moves the cursor, colors, or turns the direction of the text.
pub fn write(
    w: *Io.Writer,
    text: []const u8,
    secrets: []const []const u8,
) Io.Writer.Error!void {
    var scrubber: log.Scrubber = .{ .secrets = secrets, .text = text };
    while (scrubber.next()) |piece| {
        try clean(w, piece.clear, .one_line);
        if (piece.hit) try w.writeAll(redacted);
    }
}

/// Writes `text` with a space for each character that a terminal would obey, or that would
/// turn the direction of the text; line feeds and tabs stay with `lines`.
pub fn clean(
    w: *Io.Writer,
    text: []const u8,
    what: enum { one_line, lines },
) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const left = text[i..];
        const len = std.unicode.utf8ByteSequenceLength(left[0]) catch left.len + 1;
        const c = (if (len > left.len)
            error.Utf8Truncated
        else
            std.unicode.utf8Decode(left[0..len])) catch {
            try w.writeByte('?');
            i += 1;
            continue;
        };
        const shown = switch (c) {
            '\t', '\n' => what == .lines,
            0...0x08, 0x0b...0x1f, 0x7f...0x9f => false,
            0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => false,
            else => true,
        };
        try w.writeAll(if (shown) left[0..len] else " ");
        i += len;
    }
}

/// `text` on one line as `write` has it, at most `max` bytes of it.
pub fn line(
    arena: Allocator,
    text: []const u8,
    secrets: []const []const u8,
    max: usize,
) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    write(&out.writer, text, secrets) catch return error.OutOfMemory;
    const whole = std.mem.trim(u8, out.written(), " ");
    if (whole.len <= max) return whole;
    var end = max;
    while (end > 0 and whole[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.concat(arena, u8, &.{ whole[0..end], "..." });
}

test "secrets go, whatever is around them, and so do escapes" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expectEqualStrings("bad key [REDACTED]!  [31mred ä ? a", try line(
        arena,
        " bad key sk-1!\n\x1b[31mred ä \xff\u{202e}a",
        &.{"sk-1"},
        100,
    ));
    try std.testing.expectEqualStrings("aaa...", try line(arena, "aaaä", &.{}, 4));
    for ([_][]const u8{ "Authorization", "x-goog-api-key", "Set-Cookie", "access_token" }) |name|
        try std.testing.expect(isSecretName(name));
    for ([_][]const u8{ "accept", "author", "idempotency-key" }) |name|
        try std.testing.expect(!isSecretName(name));
}
