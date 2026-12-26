//! Where a `log.Logger` writes for its records to go to an OpenTelemetry collector.
//!
//! ```zig
//! const config = try otlp.Config.fromEnviron(arena, environ, .logs, "my-app");
//! var exporter: otlp.Exporter = .init(gpa, config);
//! defer exporter.deinit();
//!
//! var sink: otlp.LogSink = .init(&exporter, io, span.context);
//! defer sink.deinit();
//! const logger: log.Logger = .{ .writer = &sink.interface, .format = .json };
//! logger.warn("slow", .{ .ms = 512 });
//!
//! exporter.flush(&client, .fromSeconds(5)) catch {};
//! ```
//!
//! The logger must write `.json`: a record is one of its lines, read back, so it holds what the
//! line does and no more, `redact` and `secrets` applied. The message is the record's body and
//! the level its severity; the fields, the scope, the prefix, and the caller are attributes. Its
//! time is when the line was written, to the nanosecond, so the logger needs no `clock`. A line
//! that is not a JSON object is a body as it is.
//!
//! A sink belongs to one logger, and is as little to be shared between threads; any number of
//! sinks can write to one exporter from different tasks, each with a `context` of its own.

const std = @import("std");
const Io = std.Io;
const Json = std.json.Value;
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const otlp = @import("../otlp.zig");

const LogSink = @This();

/// Give this to the logger; the sink must not be moved from then on.
interface: Io.Writer,
exporter: *otlp.Exporter,
io: Io,
/// The span the records belong to, if any. To be changed as the program goes from one to
/// another; its strings are not used.
context: ?trace.Context,
/// Gets the lines as well, such as a `RotatingFile`'s: what fails there does not keep them
/// from the collector.
next: ?*Io.Writer = null,
/// The line that has not ended yet.
line: std.ArrayList(u8) = .empty,
/// The line cannot be kept; the rest of it goes too.
skipping: bool = false,

/// The longest line that is sent; longer ones are dropped.
pub const max_line = 1 << 18;

/// How deep the lists and objects of a field go; what is deeper is left out.
const max_depth = 32;

/// A sink for `exporter` (whose config is for `.logs`), which it borrows.
pub fn init(exporter: *otlp.Exporter, io: Io, context: ?trace.Context) LogSink {
    if (exporter.config) |config| std.debug.assert(config.signal == otlp.Signal.logs);
    return .{
        .interface = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &.{} },
        .exporter = exporter,
        .io = io,
        .context = context,
    };
}

pub fn deinit(sink: *LogSink) void {
    sink.line.deinit(sink.exporter.records.allocator);
    sink.* = undefined;
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const sink: *LogSink = @alignCast(@fieldParentPtr("interface", w));
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| n += sink.take(bytes);
    for (0..splat) |_| n += sink.take(data[data.len - 1]);
    return n;
}

fn flush(w: *Io.Writer) Io.Writer.Error!void {
    const sink: *LogSink = @alignCast(@fieldParentPtr("interface", w));
    if (sink.next) |next| try next.flush();
}

fn take(sink: *LogSink, bytes: []const u8) usize {
    if (sink.next) |next| next.writeAll(bytes) catch {};
    if (sink.exporter.config == null) return bytes.len;
    var rest = bytes;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |end| {
        sink.keep(rest[0..end]);
        if (!sink.skipping) sink.send();
        sink.skipping = false;
        sink.line.clearRetainingCapacity();
        rest = rest[end + 1 ..];
    }
    sink.keep(rest);
    return bytes.len;
}

fn keep(sink: *LogSink, part: []const u8) void {
    if (sink.skipping) return;
    const gpa = sink.exporter.records.allocator;
    if (sink.line.items.len + part.len <= max_line)
        if (sink.line.appendSlice(gpa, part)) |_| return else |_| {};
    sink.skipping = true;
    _ = sink.exporter.dropped.fetchAdd(1, .monotonic);
}

fn send(sink: *LogSink) void {
    if (sink.line.items.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(sink.exporter.records.allocator);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(Json, arena_state.allocator(), sink.line.items, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => {
            _ = sink.exporter.dropped.fetchAdd(1, .monotonic);
            return;
        },
        else => Json{ .string = sink.line.items },
    };
    const now = Io.Clock.real.now(sink.io);
    sink.exporter.append(sink.io, writeRecord, .{ parsed, sink.context, now });
}

/// A `LogRecord` in OTLP's JSON, of a line of the logger.
pub fn writeRecord(
    w: *Io.Writer,
    line: Json,
    context: ?trace.Context,
    now: Io.Timestamp,
) Io.Writer.Error!void {
    try w.print("{{\"timeUnixNano\":\"{d}\",\"observedTimeUnixNano\":\"{d}\"", .{
        now.nanoseconds, now.nanoseconds,
    });
    if (context) |c| try w.print(",\"traceId\":\"{x}\",\"spanId\":\"{x}\",\"flags\":{d}", .{
        &c.parent.trace_id, &c.parent.parent_id, c.parent.flags,
    });
    const fields = if (line == .object) line.object else null;
    const level: ?log.Level = level: {
        const name = (fields orelse break :level null).get("level") orelse break :level null;
        if (name != .string) break :level null;
        break :level log.parseLevel(name.string) catch null;
    };
    if (level) |l| {
        // The first of each range, of the levels the specification has.
        const number: u8 = switch (l) {
            .trace => 1,
            .debug => 5,
            .info => 9,
            .warn => 13,
            .err => 17,
            .fatal => 21,
            .none => unreachable, // not a name
        };
        try w.print(",\"severityNumber\":{d},\"severityText\":\"{s}\"", .{ number, l.name() });
    }
    const body = if (fields) |object| object.get("msg") else line;
    if (body) |value| {
        try w.writeAll(",\"body\":");
        try writeAny(w, value, 0);
    }
    try w.writeAll(",\"attributes\":[");
    if (fields) |object| {
        var first = true;
        for (object.keys(), object.values()) |key, value| {
            // The logger's time is the record's, but for its precision.
            if (std.mem.eql(u8, key, "msg") or std.mem.eql(u8, key, "time") or
                (level != null and std.mem.eql(u8, key, "level"))) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try writeKeyValue(w, key, value, 0);
        }
    }
    try w.writeAll("]}");
}

fn writeKeyValue(w: *Io.Writer, key: []const u8, value: Json, depth: usize) Io.Writer.Error!void {
    try w.writeAll("{\"key\":");
    try otlp.writeString(w, key);
    try w.writeAll(",\"value\":");
    try writeAny(w, value, depth);
    try w.writeByte('}');
}

/// An `AnyValue`, whose null is one without a value.
fn writeAny(w: *Io.Writer, value: Json, depth: usize) Io.Writer.Error!void {
    try w.writeByte('{');
    switch (value) {
        .null => {},
        .bool => |b| try w.print("\"boolValue\":{}", .{b}),
        .integer => |n| try w.print("\"intValue\":\"{d}\"", .{n}),
        .float => |x| {
            try w.writeAll("\"doubleValue\":");
            try otlp.writeDouble(w, x);
        },
        .string, .number_string => |text| {
            try w.writeAll("\"stringValue\":");
            try otlp.writeString(w, text);
        },
        .array => |array| if (depth < max_depth) {
            try w.writeAll("\"arrayValue\":{\"values\":[");
            for (array.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeAny(w, item, depth + 1);
            }
            try w.writeAll("]}");
        },
        .object => |object| if (depth < max_depth) {
            try w.writeAll("\"kvlistValue\":{\"values\":[");
            for (object.keys(), object.values(), 0..) |key, item, i| {
                if (i > 0) try w.writeByte(',');
                try writeKeyValue(w, key, item, depth + 1);
            }
            try w.writeAll("]}");
        },
    }
    try w.writeByte('}');
}

const testing = std.testing;

/// A collector that is never asked.
const nowhere: otlp.Config = .{ .signal = .logs, .url = "", .service = "app" };

/// The records kept, without their times.
fn expectRecords(exporter: *otlp.Exporter, expected: []const u8) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var lines = std.mem.splitSequence(u8, exporter.records.written(), otlp.Exporter.separator);
    while (lines.next()) |line| {
        const time = "\"timeUnixNano\":\"";
        try testing.expectStringStartsWith(line[1..], time);
        const digits = std.mem.sliceTo(line[1 + time.len ..], '"');
        try testing.expect(try std.fmt.parseInt(u64, digits, 10) > 1_700_000_000_000_000_000);
        const observed = ",\"observedTimeUnixNano\":\"";
        const rest = line[1 + time.len + digits.len + 1 ..];
        try testing.expectStringStartsWith(rest, observed);
        try testing.expectStringStartsWith(rest[observed.len..], digits);
        try out.writer.print("{s}\n", .{rest[observed.len + digits.len + 1 ..]});
    }
    try testing.expectEqualStrings(expected, out.written());
    exporter.records.clearRetainingCapacity();
}

test "a logger's records: severity, span, fields, and nothing the line hides" {
    const io = testing.io;
    var exporter: otlp.Exporter = .init(testing.allocator, nowhere);
    defer exporter.deinit();
    const context = trace.Context.fromHeaders(
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
        null,
    ).?;
    var sink: LogSink = .init(&exporter, io, context);
    defer sink.deinit();
    const logger: log.Logger = .{
        .writer = &sink.interface,
        .format = .json,
        .level = .trace,
        .clock = .{ .io = io },
        .secrets = &.{"hunter2"},
        .scope = "net",
    };
    logger.warn("say \"hunter2\"", .{ .token = "abc", .ms = 1.5, .n = 3, .ok = true, .who = "é" });
    const span = "\"traceId\":\"4bf92f3577b34da6a3ce929d0e0e4736\",\"spanId\":" ++
        "\"00f067aa0ba902b7\",\"flags\":1";
    try expectRecords(&exporter, "," ++ span ++
        \\,"severityNumber":13,"severityText":"warn","body":{"stringValue":"say \"[REDACTED]\""},
    ++
        \\"attributes":[{"key":"scope","value":{"stringValue":"net"}},
    ++
        \\{"key":"token","value":{"stringValue":"[REDACTED]"}},
    ++
        \\{"key":"ms","value":{"doubleValue":1.5e0}},{"key":"n","value":{"intValue":"3"}},
    ++
        \\{"key":"ok","value":{"boolValue":true}},{"key":"who","value":{"stringValue":"é"}}]}
    ++ "\n");

    // Out of the span; each level.
    sink.context = null;
    var expected: Io.Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    for ([_]log.Level{ .trace, .debug, .info, .warn, .err, .fatal, .none }, 0..) |level, i| {
        try logger.scoped("").log(level, "m", .{});
        if (level != .none) try expected.writer.print(
            ",\"severityNumber\":{d},\"severityText\":\"{s}\"",
            .{ 1 + 4 * i, level.name() },
        );
        try expected.writer.writeAll(",\"body\":{\"stringValue\":\"m\"},\"attributes\":[]}\n");
    }
    try expectRecords(&exporter, expected.written());
}

test "lines come in any pieces, go on to the next writer, and too long a one is dropped" {
    const io = testing.io;
    var exporter: otlp.Exporter = .init(testing.allocator, nowhere);
    defer exporter.deinit();
    var next: Io.Writer.Allocating = .init(testing.allocator);
    defer next.deinit();
    var sink: LogSink = .init(&exporter, io, null);
    defer sink.deinit();
    sink.next = &next.writer;
    const w = &sink.interface;
    const text = "{\"msg\":\"a\",\"list\":[1,{\"k\":null}]}\nnot json\n\n[1]\n";
    for (text) |c| try w.writeByte(c);
    try w.writeAll("{\"msg\":\"b\"}\n{\"msg\"");
    try w.writeAll(":\"c\"}\n");
    try expectRecords(&exporter,
        \\,"body":{"stringValue":"a"},"attributes":[{"key":"list","value":{"arrayValue":{"values":
    ++
        \\[{"intValue":"1"},{"kvlistValue":{"values":[{"key":"k","value":{}}]}}]}}}]}
        \\,"body":{"stringValue":"not json"},"attributes":[]}
        \\,"body":{"arrayValue":{"values":[{"intValue":"1"}]}},"attributes":[]}
        \\,"body":{"stringValue":"b"},"attributes":[]}
        \\,"body":{"stringValue":"c"},"attributes":[]}
        \\
    );
    try testing.expectStringStartsWith(next.written(), text);

    try w.splatByteAll('x', max_line + 1);
    try w.writeAll("yz\n{\"msg\":\"after\"}\n");
    try expectRecords(&exporter, ",\"body\":{\"stringValue\":\"after\"},\"attributes\":[]}\n");
    try testing.expectEqual(1, exporter.dropped.load(.monotonic));

    exporter.config = null;
    try w.writeAll("{\"msg\":\"off\"}\n");
    try testing.expectEqual(0, exporter.records.written().len);
}
