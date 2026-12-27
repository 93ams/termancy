//! What may be shown of a request and its answer: secrets replaced, by the name they are
//! under and by their value wherever it stands, and a server's text without what a terminal
//! would obey.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = @import("../observability/log.zig");
const plain = @import("plain");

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

/// A space for whatever a terminal would obey.
pub const one_line: plain.Options = .{ .lines = false, .unsafe = " " };

/// Writes `text` with each of `secrets` replaced, and with a space for each character that
/// breaks the line, moves the cursor, colors, or turns the direction of the text.
pub fn write(
    w: *Io.Writer,
    text: []const u8,
    secrets: []const []const u8,
) Io.Writer.Error!void {
    var scrubber: log.Scrubber = .{ .secrets = secrets, .text = text };
    while (scrubber.next()) |piece| {
        try plain.write(w, piece.clear, one_line);
        if (piece.hit) try w.writeAll(redacted);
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
