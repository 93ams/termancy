//! Server-sent events (`text/event-stream`), as the WHATWG HTML standard has them in
//! section 9.2: `Parser` takes the bytes in whatever pieces they come and gives the events.
//! `Client.events` reads them from a server; this file does no I/O.
//!
//! ```zig
//! var parser: sys.http.sse.Parser = .init(gpa, .{});
//! defer parser.deinit();
//! var rest = piece; // for each piece that arrives
//! while (try parser.next(&rest)) |event| show(event.data);
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// One event. Its strings are UTF-8, and valid until the next call to the parser.
pub const Event = struct {
    /// What the stream called it, or `message`.
    name: []const u8,
    /// The `data` lines, with line feeds between them.
    data: []const u8,
    /// The stream's last event ID as of this event, which may be from an earlier one; empty
    /// without any.
    id: []const u8,
};

pub const Options = struct {
    /// The longest line, and the most text of one event, taken before `error.TooLarge`.
    max_size: usize = 8 << 20,
};

pub const Error = Allocator.Error || error{
    /// An event larger than `Options.max_size`. The parser is of no use after it.
    TooLarge,
};

/// The events of one stream, or, with `reconnected` in between, of one stream that broke off
/// and went on. An event that the stream ends in the middle of is not one, as the standard
/// has it.
pub const Parser = struct {
    gpa: Allocator,
    options: Options,
    /// The line so far.
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    /// The ID that takes effect with the next blank line.
    pending_id: std.ArrayList(u8) = .empty,
    id: std.ArrayList(u8) = .empty,
    /// How long the server asks to wait before connecting again.
    retry: ?Io.Duration = null,
    /// The last byte was a carriage return: a line feed next belongs to it.
    after_cr: bool = false,
    /// No line has ended yet: a byte order mark may precede the first.
    at_start: bool = true,
    /// `data` and `name` were returned, and are the next event's from here on.
    returned: bool = false,

    pub fn init(gpa: Allocator, options: Options) Parser {
        return .{ .gpa = gpa, .options = options };
    }

    pub fn deinit(p: *Parser) void {
        for ([_]*std.ArrayList(u8){ &p.line, &p.data, &p.name, &p.pending_id, &p.id }) |list|
            list.deinit(p.gpa);
        p.* = undefined;
    }

    /// The next event `input` completes, which is then cut to what follows it; null once
    /// all of `input` is taken.
    pub fn next(p: *Parser, input: *[]const u8) Error!?Event {
        if (p.returned) p.forget();
        while (input.len > 0) {
            if (p.after_cr) {
                p.after_cr = false;
                if (input.*[0] == '\n') {
                    input.* = input.*[1..];
                    continue;
                }
            }
            const end = std.mem.findAny(u8, input.*, "\r\n") orelse {
                try p.add(&p.line, input.*);
                input.* = input.*[input.len..];
                return null;
            };
            try p.add(&p.line, input.*[0..end]);
            p.after_cr = input.*[end] == '\r';
            input.* = input.*[end + 1 ..];
            if (try p.endLine()) |event| return event;
        }
        return null;
    }

    /// Starts on a new connection's bytes: what the last one left unfinished is dropped,
    /// and `lastId` and `retry` stay.
    pub fn reconnected(p: *Parser) void {
        p.forget();
        p.line.clearRetainingCapacity();
        // An event that never ended does not count, its ID neither.
        p.pending_id.clearRetainingCapacity();
        p.pending_id.appendSliceAssumeCapacity(p.id.items);
        p.after_cr = false;
        p.at_start = true;
    }

    /// What to send as `Last-Event-ID` when connecting again; nothing when it is empty.
    pub fn lastId(p: *const Parser) []const u8 {
        return p.id.items;
    }

    fn forget(p: *Parser) void {
        p.data.clearRetainingCapacity();
        p.name.clearRetainingCapacity();
        p.returned = false;
    }

    fn add(p: *Parser, list: *std.ArrayList(u8), bytes: []const u8) Error!void {
        if (list.items.len + bytes.len > p.options.max_size) return error.TooLarge;
        try list.appendSlice(p.gpa, bytes);
    }

    fn set(p: *Parser, list: *std.ArrayList(u8), bytes: []const u8) Error!void {
        list.clearRetainingCapacity();
        try p.add(list, bytes);
    }

    fn endLine(p: *Parser) Error!?Event {
        defer p.line.clearRetainingCapacity();
        if (!std.unicode.utf8ValidateSlice(p.line.items)) {
            const valid = try std.fmt.allocPrint(p.gpa, "{f}", .{
                std.unicode.fmtUtf8(p.line.items),
            });
            p.line.deinit(p.gpa);
            p.line = .fromOwnedSlice(valid);
        }
        var line: []const u8 = p.line.items;
        if (p.at_start and std.mem.startsWith(u8, line, "\xef\xbb\xbf")) line = line[3..];
        p.at_start = false;
        if (line.len == 0) return p.dispatch();
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        if (colon == 0) return null; // a comment
        const field = line[0..colon];
        var value = line[@min(colon + 1, line.len)..];
        if (std.mem.startsWith(u8, value, " ")) value = value[1..];
        if (std.mem.eql(u8, field, "data")) {
            try p.add(&p.data, value);
            try p.add(&p.data, "\n");
        } else if (std.mem.eql(u8, field, "event")) {
            try p.set(&p.name, value);
        } else if (std.mem.eql(u8, field, "id")) {
            if (std.mem.findScalar(u8, value, 0) == null) try p.set(&p.pending_id, value);
        } else if (std.mem.eql(u8, field, "retry") and value.len > 0) {
            for (value) |c| {
                if (!std.ascii.isDigit(c)) break;
            } else {
                const ms = std.fmt.parseInt(i64, value, 10) catch std.math.maxInt(i64);
                p.retry = .fromMilliseconds(ms);
            }
        }
        return null;
    }

    fn dispatch(p: *Parser) Error!?Event {
        try p.set(&p.id, p.pending_id.items);
        p.returned = true;
        if (p.data.items.len == 0) {
            p.forget();
            return null;
        }
        _ = p.data.pop(); // the last line feed
        return .{
            .name = if (p.name.items.len > 0) p.name.items else "message",
            .data = p.data.items,
            .id = p.id.items,
        };
    }
};

const testing = std.testing;

/// Each event of `stream` as `name|data|id;`, given in pieces of `size`.
fn eventsOf(stream: []const u8, size: usize) ![]u8 {
    var parser: Parser = .init(testing.allocator, .{});
    defer parser.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    var left = stream;
    while (left.len > 0) {
        var piece = left[0..@min(size, left.len)];
        left = left[piece.len..];
        while (try parser.next(&piece)) |e|
            try out.writer.print("{s}|{s}|{s};", .{ e.name, e.data, e.id });
        try testing.expectEqual(0, piece.len);
    }
    return out.toOwnedSlice();
}

fn expectEvents(expected: []const u8, stream: []const u8) !void {
    for (1..stream.len + 2) |size| {
        const got = try eventsOf(stream, size);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(expected, got);
    }
}

test "the standard's examples, in pieces of every size" {
    try expectEvents("message|YHOO\n+2\n10|;", "data: YHOO\ndata: +2\ndata: 10\n\n");
    try expectEvents("message|first event|1;message|second event|;message| third event|;",
        \\: test stream
        \\
        \\data: first event
        \\id: 1
        \\
        \\data:second event
        \\id
        \\
        \\data:  third event
        \\
        \\
    );
    try expectEvents("message||;message|\n|;", "data\n\ndata\ndata\n\ndata:");
    try expectEvents("message|test|;message|test|;", "data:test\n\ndata: test\n\n");
}

test "line ends, a byte order mark, names, and what is ignored" {
    try expectEvents("a|1|;b|2|;", "event: a\r\ndata: 1\r\n\r\nevent: b\rdata: 2\r\r");
    try expectEvents("message|1\n2|;", "\xef\xbb\xbfdata: 1\r\ndata: 2\n\r\n");
    // Only the first mark is one; elsewhere it is part of a field's name.
    try expectEvents("", "\xef\xbb\xbf\xef\xbb\xbfdata: 1\n\n");
    // An event without data gives its ID and nothing else, not its name to the next.
    try expectEvents("message|x|7;", "event: ping\nid: 7\n\nDATA: no\nother: 1\ndata: x\n\n");
    try expectEvents("message|x|1;", "id: 1\nid: a\x00b\ndata: x\n\n");
    try expectEvents("message|a:b|;", "data: a:b\n\ndata: cut off\n");
    try expectEvents("message|\u{fffd}!|;", "data: \xff!\n\n");
}

test "retry, and a stream that goes on after it broke off" {
    var parser: Parser = .init(testing.allocator, .{});
    defer parser.deinit();
    var piece: []const u8 = "retry: 1500\nretry: +1\nretry:\nid: 1\ndata: a\n\nid: 2\ndata: b\nda";
    try testing.expectEqualStrings("a", (try parser.next(&piece)).?.data);
    try testing.expectEqual(null, try parser.next(&piece));
    try testing.expectEqual(1500, parser.retry.?.toMilliseconds());
    parser.reconnected();
    try testing.expectEqualStrings("1", parser.lastId());
    piece = "\xef\xbb\xbfdata: c\n\n";
    const event = (try parser.next(&piece)).?;
    try testing.expectEqualStrings("c", event.data);
    try testing.expectEqualStrings("1", event.id);
}

test "an event past the limit is an error, however it comes" {
    for ([_][]const u8{ "data: 123456789", "data: 1234\ndata: 1234\n\n", ": 123456789" }) |stream| {
        var parser: Parser = .init(testing.allocator, .{ .max_size = 8 });
        defer parser.deinit();
        var piece = stream;
        try testing.expectError(error.TooLarge, parser.next(&piece));
    }
}
