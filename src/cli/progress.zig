//! `ctx.progress`: how far a command has come, for the client of `cli.mcp` that called it.
//!
//! A call is a child process whose two output streams are the call's result, so a report
//! travels on standard error as a line of its own that the server takes out again:
//!
//!     0x1e <key> ' ' <done> ' ' <total, or '-'> ' ' <message> '\n'
//!
//! The key is 128 random bits, new for each call, which the server puts in the environment of
//! a call whose client asked for progress, and of no other. Without the key a line is just
//! what the command wrote. With it (a program the command started inherits it) a line is
//! still only two numbers and a text, from which the server writes its own message, so
//! nothing a command writes can become protocol. Internal.

const std = @import("std");
const Io = std.Io;
const term = @import("term");
const Context = @import("Context.zig");

/// The variable the key is in.
pub const variable = "CLI_MCP_PROGRESS";

pub const Key = [32]u8;

/// One report. `message` is as the command gave it, control characters aside.
pub const Report = struct { done: u64, total: ?u64, message: []const u8 };

/// Reports come no closer together, the last one aside.
const interval: Io.Duration = .fromMilliseconds(100);

/// The longest line. Written at once, so that no other process's output gets into it.
const max_line = 512;

pub fn newKey(io: Io) Io.RandomSecureError!Key {
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

pub fn write(ctx: *Context, report: Report) void {
    const key = ctx.environ.get(variable) orelse return;
    if (key.len != @typeInfo(Key).array.len) return;
    const now: Io.Timestamp = .now(ctx.io, .awake);
    const last = report.total != null and report.done >= report.total.?;
    if (ctx.progress_at) |before| {
        if (!last and before.durationTo(now).nanoseconds < interval.nanoseconds) return;
    }
    ctx.progress_at = now;
    var buffer: [max_line]u8 = undefined;
    var line: Io.Writer = .fixed(&buffer);
    line.print("\x1e{s} {d} ", .{ key, report.done }) catch unreachable;
    if (report.total) |total| {
        line.print("{d} ", .{total}) catch unreachable;
    } else line.writeAll("- ") catch unreachable;
    var it: term.plain.Iterator = .{ .rest = report.message };
    while (it.next()) |piece| {
        if (line.end + piece.bytes.len >= max_line) break; // room for the line break
        const c = piece.point orelse 0;
        line.writeAll(if (term.plain.isUnsafe(c)) " " else piece.bytes) catch unreachable;
    }
    line.writeByte('\n') catch unreachable;
    ctx.err.flush() catch {};
    ctx.err.writeAll(line.buffered()) catch {};
    ctx.err.flush() catch {};
}

/// Finds the reports in a stream as it comes.
pub const Finder = struct {
    key: Key,
    /// Nothing before this is part of a report still to be found.
    from: usize = 0,
    line: [max_line]u8 = undefined,

    /// Takes the next whole report out of `text`, or null when there is none yet. The
    /// message is good until the next call.
    pub fn next(finder: *Finder, text: *std.ArrayList(u8)) ?Report {
        var start: [1 + @typeInfo(Key).array.len + 1]u8 = undefined;
        start[0] = 0x1e;
        start[1 .. start.len - 1].* = finder.key;
        start[start.len - 1] = ' ';
        while (std.mem.findPos(u8, text.items, finder.from, &start)) |at| {
            finder.from = at;
            const rest = at + start.len;
            const end = std.mem.findScalarPos(u8, text.items, rest, '\n') orelse return null;
            const len = @min(end - rest, finder.line.len);
            @memcpy(finder.line[0..len], text.items[rest..][0..len]);
            text.replaceRangeAssumeCapacity(at, end + 1 - at, "");
            return parse(finder.line[0..len]) orelse continue;
        }
        // The start of one may be at the end.
        finder.from = @max(finder.from, text.items.len -| (start.len - 1));
        return null;
    }
};

fn parse(line: []const u8) ?Report {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const done = std.fmt.parseInt(u64, parts.first(), 10) catch return null;
    const total = parts.next() orelse return null;
    return .{
        .done = done,
        .total = if (std.mem.eql(u8, total, "-"))
            null
        else
            std.fmt.parseInt(u64, total, 10) catch return null,
        .message = parts.rest(),
    };
}

const testing = std.testing;

const test_key: Key = "0123456789abcdef0123456789abcdef".*;

test "reports are taken out of the text wherever it is cut" {
    const stream = "one\ntw\x1e" ++ test_key ++ " 1 4 a b\no\n\x1e" ++ test_key ++
        " 2 - \n\x1e" ++ test_key ++ " x 4 broken\n\x1e" ++ test_key[0..31] ++
        "0 9 9 not ours\nend\x1e" ++ test_key ++ " 3 4 cut";
    const left = "one\ntwo\n\x1e" ++ test_key[0..31] ++ "0 9 9 not ours\nend\x1e" ++
        test_key ++ " 3 4 cut";
    for (1..stream.len + 1) |step| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        var finder: Finder = .{ .key = test_key };
        var seen: usize = 0;
        var at: usize = 0;
        while (at < stream.len) : (at += step) {
            try text.appendSlice(testing.allocator, stream[at..@min(at + step, stream.len)]);
            while (finder.next(&text)) |report| : (seen += 1) {
                try testing.expectEqual(seen + 1, report.done);
                try testing.expectEqual(if (seen == 0) @as(?u64, 4) else null, report.total);
                try testing.expectEqualStrings(if (seen == 0) "a b" else "", report.message);
            }
        }
        try testing.expectEqual(2, seen);
        try testing.expectEqualStrings(left, text.items);
    }
}

/// Internal, for `fuzz.zig`: `stream` in pieces cut by its own bytes. What is left is what
/// was not a report.
pub fn fuzzStream(stream: []const u8) !void {
    var keyed: std.ArrayList(u8) = .empty;
    defer keyed.deinit(testing.allocator);
    // The fuzzer cannot guess the key, so `K` stands for the start of a report.
    for (stream) |c| {
        if (c == 'K') {
            try keyed.appendSlice(testing.allocator, "\x1e" ++ test_key ++ " ");
        } else try keyed.append(testing.allocator, c);
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var finder: Finder = .{ .key = test_key };
    var at: usize = 0;
    while (at < keyed.items.len) {
        const n = @min(1 + keyed.items[at] % 48, keyed.items.len - at);
        try text.appendSlice(testing.allocator, keyed.items[at..][0..n]);
        at += n;
        while (finder.next(&text)) |report| try testing.expect(report.message.len <= max_line);
    }
    var again: Finder = .{ .key = test_key };
    try testing.expectEqual(null, again.next(&text));
}
