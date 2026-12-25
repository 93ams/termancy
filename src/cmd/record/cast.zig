//! Reading asciinema's recordings (`.cast`): asciicast v2 and v3, a header and then one
//! event a line. What a file claims is bounded: its size in cells, and a day of playing.
//! Needs only `std`, so that the fuzz tests can reach it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// A recording: what a terminal was sent, and when.
pub const Cast = struct {
    columns: u16,
    rows: u16,
    title: []const u8 = "",
    /// In time order.
    events: []const Event,
    /// When the recording ends: at its last event, whatever that is.
    end_ns: u64,
};

pub const Event = struct {
    at_ns: u64,
    what: union(enum) {
        output: []const u8,
        /// Columns and rows.
        resize: [2]u16,
    },
};

/// The most columns, and the most rows, as in a tape.
pub const max_side = 1000;
/// The longest recording read, its pauses cut to the header's `idle_time_limit`.
pub const max_length_ns = std.time.ns_per_day;

pub const Error = error{ParseFailed} || Allocator.Error;

/// Where a recording is wrong, and how.
pub const Diagnostic = struct { line: u32 = 0, message: []const u8 = "" };

/// Reads `source`; what is returned points into it and `arena`. Input, markers, and events
/// of kinds this does not know pass, their time counted. A last line cut short, as a
/// recorder that was killed leaves it, is left out.
pub fn parse(arena: Allocator, source: []const u8, diag: *Diagnostic) Error!Cast {
    var lines = std.mem.splitScalar(u8, source, '\n');
    diag.line = 1;
    const head = try json(arena, lines.first()) orelse return fail(diag, "not a .cast file");
    if (head != .object) return fail(diag, "not a .cast file");
    const header = head.object;
    const version = integer(header.get("version")) orelse 0;
    if (version != 2 and version != 3) return fail(diag, "not asciicast v2 or v3");
    // v3 describes the terminal in a table of its own.
    const terminal = if (version == 2) header else switch (header.get("term") orelse .null) {
        .object => |o| o,
        else => return fail(diag, "no terminal size"),
    };
    const names: [2][]const u8 = if (version == 2) .{ "width", "height" } else .{ "cols", "rows" };
    var cast: Cast = .{
        .columns = side(integer(terminal.get(names[0]))) orelse
            return fail(diag, "a terminal size from 1 to 1000"),
        .rows = side(integer(terminal.get(names[1]))) orelse
            return fail(diag, "a terminal size from 1 to 1000"),
        .events = &.{},
        .end_ns = 0,
    };
    if (header.get("title")) |title| if (title == .string) {
        cast.title = title.string;
    };
    const idle: u64 = if (header.get("idle_time_limit")) |limit| idle: {
        const ns = nanoseconds(limit) orelse 0;
        break :idle if (ns > 0) ns else max_length_ns;
    } else max_length_ns;

    var events: std.ArrayList(Event) = .empty;
    // The time as the file counts it (v2 from the start, v3 from the event before), and as
    // it plays with long pauses cut.
    var written: u64 = 0;
    while (lines.next()) |raw| {
        diag.line += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const event = try json(arena, line) orelse {
            if (lines.rest().len == 0 and !std.mem.endsWith(u8, source, "\n")) break;
            return fail(diag, "not an event: [time, code, data]");
        };
        if (event != .array or event.array.items.len < 3 or event.array.items[1] != .string) {
            return fail(diag, "not an event: [time, code, data]");
        }
        const time = nanoseconds(event.array.items[0]) orelse
            return fail(diag, "a time from 0 to a day, in seconds");
        const pause = if (version == 3) time else time -| written;
        written = @max(written, time);
        cast.end_ns += @min(pause, idle);
        if (cast.end_ns > max_length_ns) return fail(diag, "longer than a day");
        const code = event.array.items[1].string;
        const data = event.array.items[2];
        if (data != .string) continue;
        if (std.mem.eql(u8, code, "o")) {
            try events.append(arena, .{ .at_ns = cast.end_ns, .what = .{ .output = data.string } });
        } else if (std.mem.eql(u8, code, "r")) {
            const cut = std.mem.cutScalar(u8, data.string, 'x') orelse
                return fail(diag, "a size: 80x24");
            const columns, const rows = cut;
            const size = [2]u16{
                side(std.fmt.parseInt(i64, columns, 10) catch null) orelse
                    return fail(diag, "a terminal size from 1 to 1000"),
                side(std.fmt.parseInt(i64, rows, 10) catch null) orelse
                    return fail(diag, "a terminal size from 1 to 1000"),
            };
            try events.append(arena, .{ .at_ns = cast.end_ns, .what = .{ .resize = size } });
        }
    }
    cast.events = events.items;
    return cast;
}

fn fail(diag: *Diagnostic, message: []const u8) error{ParseFailed} {
    diag.message = message;
    return error.ParseFailed;
}

/// `text` as JSON, or null when it is not.
fn json(arena: Allocator, text: []const u8) Allocator.Error!?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn integer(value: ?Value) ?i64 {
    return if (value) |v| (if (v == .integer) v.integer else null) else null;
}

fn side(value: ?i64) ?u16 {
    const n = value orelse return null;
    return if (n >= 1 and n <= max_side) @intCast(n) else null;
}

/// Seconds as nanoseconds; null for what is no time, or longer than a recording may be.
fn nanoseconds(value: Value) ?u64 {
    const seconds: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return null,
    };
    const ns = seconds * std.time.ns_per_s;
    return if (ns >= 0 and ns <= max_length_ns) @intFromFloat(ns) else null;
}

const testing = std.testing;

test "v2 and v3 read as the same recording" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const v2 = try parse(arena,
        \\{"version": 2, "width": 80, "height": 24, "title": "t", "idle_time_limit": 2}
        \\[0.5, "o", "a\u001b[1mb"]
        \\[0.75, "i", "x"]
        \\[10, "r", "100x30"]
        \\[11, "m", ""]
        \\
    , &diag);
    const v3 = try parse(arena,
        \\{"version": 3, "term": {"cols": 80, "rows": 24}, "title": "t", "idle_time_limit": 2.0}
        \\# a comment
        \\[0.5, "o", "a\u001b[1mb"]
        \\[0.25, "i", "x"]
        \\[9.25, "r", "100x30"]
        \\[1, "x", "0"]
    , &diag);
    try testing.expectEqualDeep(v2, v3);
    try testing.expectEqual(3.75 * std.time.ns_per_s, @as(f64, @floatFromInt(v2.end_ns)));
    try testing.expectEqualStrings("a\x1b[1mb", v2.events[0].what.output);
    try testing.expectEqual([2]u16{ 100, 30 }, v2.events[1].what.resize);
}

test "what is wrong is said, with its line; a last line cut short is left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const header = "{\"version\": 2, \"width\": 80, \"height\": 24}\n";
    const cases = [_]struct { []const u8, u32 }{
        .{ "", 1 },
        .{ "[]", 1 },
        .{ "{\"version\": 1, \"width\": 80, \"height\": 24}", 1 },
        .{ "{\"version\": 2, \"width\": 80}", 1 },
        .{ "{\"version\": 2, \"width\": 80, \"height\": 100000000}", 1 },
        .{ "{\"version\": 3, \"width\": 80, \"height\": 24}", 1 },
        .{ header ++ "[1, \"o\"]\n", 2 },
        .{ header ++ "\n[1, \"o\", \"x\"\n", 3 },
        .{ header ++ "[-1, \"o\", \"\"]", 2 },
        .{ header ++ "[1e300, \"o\", \"\"]", 2 },
        .{ header ++ "[\"nan\", \"o\", \"\"]", 2 },
        .{ header ++ "[1, \"r\", \"0x24\"]", 2 },
        .{ header ++ "[1, \"r\", \"80\"]", 2 },
    };
    for (cases) |case| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.ParseFailed, parse(arena, case[0], &diag));
        try testing.expectEqual(case[1], diag.line);
        try testing.expect(diag.message.len > 0);
    }
    var diag: Diagnostic = .{};
    const cut = try parse(arena, header ++ "[1, \"o\", \"x\"]\n[2, \"o\", \"y", &diag);
    try testing.expectEqual(1, cut.events.len);
}
