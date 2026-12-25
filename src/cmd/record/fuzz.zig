//! Coverage-guided fuzz tests of the tape and `.cast` parsers (`termancy record`'s input).
//! Their own test root, as the two need nothing but `std`: `zig build fuzz --fuzz` explores
//! them from the seeds below, and `zig build unit` and a plain `zig build fuzz` replay them and
//! `regressions`.

const std = @import("std");
const testing = std.testing;
const tape = @import("tape.zig");
const cast_zig = @import("cast.zig");

/// A parsed tape keeps its lines in order, numbered within the source; a failure names a
/// line of it and says why. Every key's bytes fit their buffer.
fn fuzzTape(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const source = buffer[0..smith.slice(&buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const line_count = std.mem.countScalar(u8, source, '\n') + 1;
    var diag: tape.Diagnostic = .{};
    const lines = tape.parse(arena_state.allocator(), source, &diag) catch |err| switch (err) {
        error.ParseFailed => {
            try testing.expect(diag.line >= 1 and diag.line <= line_count);
            try testing.expect(diag.message.len > 0);
            return;
        },
        error.OutOfMemory => return err,
    };
    var previous: u32 = 0;
    for (lines) |line| {
        try testing.expect(line.number > previous and line.number <= line_count);
        previous = line.number;
        switch (line.command) {
            .key => |k| {
                var key_buffer: [8]u8 = undefined;
                try testing.expect(k.key.bytes(&key_buffer).len > 0);
            },
            else => {},
        }
    }
}

test "fuzz: tape" {
    try testing.fuzz({}, fuzzTape, .{ .corpus = comptime inputs(&(.{
        \\# a demo
        \\Output demo.gif
        \\Require git
        \\Set FontSize 22
        \\Set Theme "Catppuccin Mocha"
        \\Set TypingSpeed 75ms
        \\Set Width 1200
        \\Set Padding 20
        \\Type@20ms "echo \"hi\"" " there"
        \\Enter
        \\Backspace 3
        \\Ctrl+C
        \\Alt+x
        \\Up@100ms 2
        \\Sleep 1.5s
        \\Wait+Screen@3s /ready \d+/
        \\Wait+Line
        \\Env GREETING "hello"
        \\Copy "text"
        \\Paste
        \\Hide
        \\Show
        \\Screenshot shot.png
        \\Source other.tape
        ,
        "Sleep 1m\r\nSleep 500ms\nSleep 2\nType `back` 'single'\n\tTab@1s 4\n",
    } ++ regressions)) });
}

/// A recording that is read has a size and times within bounds, in order; a failure names
/// a line of it and says why.
fn fuzzCast(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const source = buffer[0..smith.slice(&buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: cast_zig.Diagnostic = .{};
    const cast = cast_zig.parse(arena_state.allocator(), source, &diag) catch |err| switch (err) {
        error.ParseFailed => {
            try testing.expect(diag.line >= 1);
            try testing.expect(diag.line <= std.mem.countScalar(u8, source, '\n') + 1);
            try testing.expect(diag.message.len > 0);
            return;
        },
        error.OutOfMemory => return err,
    };
    const max = cast_zig.max_side;
    try testing.expect(cast.columns >= 1 and cast.columns <= max);
    try testing.expect(cast.rows >= 1 and cast.rows <= max);
    var previous: u64 = 0;
    for (cast.events) |event| {
        try testing.expect(event.at_ns >= previous);
        previous = event.at_ns;
        if (event.what == .resize) for (event.what.resize) |side| {
            try testing.expect(side >= 1 and side <= max);
        };
    }
    try testing.expect(previous <= cast.end_ns and cast.end_ns <= cast_zig.max_length_ns);
}

test "fuzz: cast" {
    try testing.fuzz({}, fuzzCast, .{ .corpus = comptime inputs(&.{
        \\{"version": 2, "width": 80, "height": 24, "title": "t", "idle_time_limit": 2}
        \\[0.5, "o", "a\u001b[1mb"]
        \\[0.75, "i", "x"]
        \\[10, "r", "100x30"]
        \\
        ,
        \\{"version": 3, "term": {"cols": 80, "rows": 24}, "timestamp": 1}
        \\# a comment
        \\[0.5, "o", "a\r\n"]
        \\[1, "x", "0"]
        ,
        "{\"version\":2,\"width\":1,\"height\":1}\n[1e300,\"o\",\"\"]\n[-0.0,\"o\",\"\"]",
    }) });
}

/// Inputs that once broke the parser.
const regressions = [_][]const u8{
    // Times too long for a duration, or not numbers, were converted anyway.
    "Enter@1e30s",          "Sleep nan",          "Sleep -inf", "Set TypingSpeed 1e300m",
    // An empty quoted time was taken for one that is there.
    "Set TypingSpeed \"\"", "Set WaitTimeout ''",
};

/// `docs` as fuzzer inputs: each a 4-byte little-endian length, then the bytes, which is
/// how `std.testing.Smith.slice` reads them.
fn inputs(docs: []const []const u8) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (docs) |doc| {
        const len: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, doc.len));
        const input = len ++ doc[0..doc.len].*;
        out = out ++ .{&input};
    }
    return out;
}
