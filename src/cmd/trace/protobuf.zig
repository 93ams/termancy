//! OTLP's trace messages, as most SDKs send them (protobuf), made into the values their JSON
//! form has: ids in hexadecimal, 64-bit numbers as strings, `lowerCamelCase` names. So the
//! rest reads one form. Fields it does not know are left out, as protobuf wants.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = error{InvalidProtobuf} || Allocator.Error;

/// Messages in messages, at most: a list in a list takes two.
const max_depth = 64;

/// An `ExportTraceServiceRequest` (and a `TracesData`, which has the same form).
pub fn decode(arena: Allocator, bytes: []const u8) Error!Value {
    return readMessage(arena, bytes, .traces, 0);
}

const Type = enum {
    traces,
    resource_spans,
    resource,
    scope_spans,
    scope,
    span,
    event,
    link,
    status,
    key_value,
    any_value,
    array,
    key_value_list,
};

const Kind = union(enum) {
    message: Type,
    /// A list of them.
    messages: Type,
    text,
    id,
    bytes,
    boolean,
    int,
    double,
    int64,
    fixed64,
    fixed32,
};

const Field = struct { u32, []const u8, Kind };

fn fieldsOf(message: Type) []const Field {
    return switch (message) {
        .traces => &.{.{ 1, "resourceSpans", .{ .messages = .resource_spans } }},
        .resource_spans => &.{
            .{ 1, "resource", .{ .message = .resource } },
            .{ 2, "scopeSpans", .{ .messages = .scope_spans } },
            .{ 3, "schemaUrl", .text },
        },
        .resource => &.{
            .{ 1, "attributes", .{ .messages = .key_value } },
            .{ 2, "droppedAttributesCount", .int },
        },
        .scope_spans => &.{
            .{ 1, "scope", .{ .message = .scope } },
            .{ 2, "spans", .{ .messages = .span } },
            .{ 3, "schemaUrl", .text },
        },
        .scope => &.{
            .{ 1, "name", .text },
            .{ 2, "version", .text },
            .{ 3, "attributes", .{ .messages = .key_value } },
            .{ 4, "droppedAttributesCount", .int },
        },
        .span => &.{
            .{ 1, "traceId", .id },
            .{ 2, "spanId", .id },
            .{ 3, "traceState", .text },
            .{ 4, "parentSpanId", .id },
            .{ 5, "name", .text },
            .{ 6, "kind", .int },
            .{ 7, "startTimeUnixNano", .fixed64 },
            .{ 8, "endTimeUnixNano", .fixed64 },
            .{ 9, "attributes", .{ .messages = .key_value } },
            .{ 10, "droppedAttributesCount", .int },
            .{ 11, "events", .{ .messages = .event } },
            .{ 12, "droppedEventsCount", .int },
            .{ 13, "links", .{ .messages = .link } },
            .{ 14, "droppedLinksCount", .int },
            .{ 15, "status", .{ .message = .status } },
            .{ 16, "flags", .fixed32 },
        },
        .event => &.{
            .{ 1, "timeUnixNano", .fixed64 },
            .{ 2, "name", .text },
            .{ 3, "attributes", .{ .messages = .key_value } },
            .{ 4, "droppedAttributesCount", .int },
        },
        .link => &.{
            .{ 1, "traceId", .id },
            .{ 2, "spanId", .id },
            .{ 3, "traceState", .text },
            .{ 4, "attributes", .{ .messages = .key_value } },
            .{ 5, "droppedAttributesCount", .int },
            .{ 6, "flags", .fixed32 },
        },
        .status => &.{ .{ 2, "message", .text }, .{ 3, "code", .int } },
        .key_value => &.{ .{ 1, "key", .text }, .{ 2, "value", .{ .message = .any_value } } },
        .any_value => &.{
            .{ 1, "stringValue", .text },
            .{ 2, "boolValue", .boolean },
            .{ 3, "intValue", .int64 },
            .{ 4, "doubleValue", .double },
            .{ 5, "arrayValue", .{ .message = .array } },
            .{ 6, "kvlistValue", .{ .message = .key_value_list } },
            .{ 7, "bytesValue", .bytes },
        },
        .array => &.{.{ 1, "values", .{ .messages = .any_value } }},
        .key_value_list => &.{.{ 1, "values", .{ .messages = .key_value } }},
    };
}

fn readMessage(arena: Allocator, bytes: []const u8, message: Type, depth: u32) Error!Value {
    if (depth > max_depth) return error.InvalidProtobuf;
    var object: std.json.ObjectMap = .empty;
    var reader: Reader = .{ .bytes = bytes };
    while (reader.bytes.len > 0) {
        const tag = try reader.varint();
        const number = std.math.cast(u32, tag >> 3) orelse return error.InvalidProtobuf;
        if (number == 0) return error.InvalidProtobuf;
        const data: Data = switch (@as(u3, @truncate(tag))) {
            0 => .{ .number = try reader.varint() },
            1 => .{ .fixed64 = std.mem.readInt(u64, (try reader.take(8))[0..8], .little) },
            2 => .{ .bytes = try reader.take(try reader.varint()) },
            5 => .{ .fixed32 = std.mem.readInt(u32, (try reader.take(4))[0..4], .little) },
            // Groups, which no message of these has, and the types there are not.
            else => return error.InvalidProtobuf,
        };
        const field = for (fieldsOf(message)) |field| {
            if (field[0] == number) break field;
        } else continue;
        const value = try readValue(arena, field[2], data, depth) orelse continue;
        const entry = try object.getOrPut(arena, field[1]);
        if (field[2] != .messages) {
            entry.value_ptr.* = value;
            continue;
        }
        if (!entry.found_existing) entry.value_ptr.* = .{ .array = .init(arena) };
        try entry.value_ptr.array.append(value);
    }
    return .{ .object = object };
}

const Data = union(enum) { number: u64, fixed64: u64, fixed32: u32, bytes: []const u8 };

/// Null for data of another type than the field's, which counts as a field not known.
fn readValue(arena: Allocator, kind: Kind, data: Data, depth: u32) Error!?Value {
    switch (data) {
        .bytes => |bytes| switch (kind) {
            .message, .messages => |message| {
                return try readMessage(arena, bytes, message, depth + 1);
            },
            .text => return .{ .string = try validUtf8(arena, bytes) },
            .id => return .{ .string = try std.fmt.allocPrint(arena, "{x}", .{bytes}) },
            .bytes => {
                const encoder = std.base64.standard.Encoder;
                const text = try arena.alloc(u8, encoder.calcSize(bytes.len));
                return .{ .string = encoder.encode(text, bytes) };
            },
            else => return null,
        },
        .number => |n| switch (kind) {
            .boolean => return .{ .bool = n != 0 },
            .int => return .{ .integer = @as(u32, @truncate(n)) },
            .int64 => {
                const signed: i64 = @bitCast(n);
                return .{ .string = try std.fmt.allocPrint(arena, "{d}", .{signed}) };
            },
            else => return null,
        },
        .fixed64 => |n| switch (kind) {
            .fixed64 => return .{ .string = try std.fmt.allocPrint(arena, "{d}", .{n}) },
            .double => {
                const float: f64 = @bitCast(n);
                if (std.math.isFinite(float)) return .{ .float = float };
                const name = if (std.math.isNan(float)) "NaN" else if (float > 0)
                    "Infinity"
                else
                    "-Infinity";
                return .{ .string = name };
            },
            else => return null,
        },
        .fixed32 => |n| return if (kind == .fixed32) .{ .integer = n } else null,
    }
}

/// A copy of `bytes`, with U+FFFD for what is not UTF-8.
fn validUtf8(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return arena.dupe(u8, bytes);
    return std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(bytes)});
}

const Reader = struct {
    bytes: []const u8,

    fn take(reader: *Reader, n: u64) error{InvalidProtobuf}![]const u8 {
        if (n > reader.bytes.len) return error.InvalidProtobuf;
        defer reader.bytes = reader.bytes[@intCast(n)..];
        return reader.bytes[0..@intCast(n)];
    }

    fn varint(reader: *Reader) error{InvalidProtobuf}!u64 {
        var value: u64 = 0;
        for (0..10) |i| {
            const byte = (try reader.take(1))[0];
            // The tenth byte holds the last bit.
            if (i == 9 and byte > 1) return error.InvalidProtobuf;
            value |= @as(u64, byte & 0x7f) << @intCast(7 * i);
            if (byte < 0x80) return value;
        }
        return error.InvalidProtobuf;
    }
};

const testing = std.testing;

fn expectDecoded(bytes: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try decode(arena.allocator(), bytes);
    const text = try std.json.Stringify.valueAlloc(arena.allocator(), value, .{});
    try testing.expectEqualStrings(expected, text);
}

/// `bytes` as field 1 of a message.
fn wrapped(comptime bytes: []const u8) []const u8 {
    return comptime "\x0a" ++ [_]u8{bytes.len} ++ bytes;
}

inline fn times(comptime byte: u8, comptime n: usize) *const [n]u8 {
    return &@as([n]u8, @splat(byte));
}

test "messages, numbers of each kind, and fields not known" {
    try expectDecoded("", "{}");
    // Two resources, the first with a field 9 there is none of, and 2 as a number.
    try expectDecoded("\x0a\x04\x4a\x00\x10\x07\x0a\x00",
        \\{"resourceSpans":[{},{}]}
    );
    const values = comptime wrapped("\x0a\x01a\x12\x0b\x18" ++ times(0xff, 9) ++ "\x01") ++
        wrapped("\x12\x02\x10\x01") ++
        wrapped("\x12\x09\x21" ++ times(0x00, 6) ++ "\xf8\x3f") ++
        wrapped("\x12\x09\x21" ++ times(0x00, 6) ++ "\xf0\x7f") ++
        wrapped("\x12\x04\x3a\x02\xff\x00") ++
        wrapped("\x12\x08\x2a\x06\x0a\x04\x0a\x02\xffx");
    try expectDecoded(wrapped(wrapped(values)),
        \\{"resourceSpans":[{"resource":{"attributes":[
    ++
        \\{"key":"a","value":{"intValue":"-1"}},{"value":{"boolValue":true}},
    ++
        \\{"value":{"doubleValue":1.5}},{"value":{"doubleValue":"Infinity"}},
    ++
        \\{"value":{"bytesValue":"/wA="}},
    ++
        \\{"value":{"arrayValue":{"values":[{"stringValue":"�x"}]}}}]}}]}
    );
}

test "what is not protobuf is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "\x0a",
        "\x0a\x05abc",
        "\x00",
        "\x07",
        "\x0b",
        "\x09\x00",
        "\x0d\x00",
        times(0x80, 10) ++ "\x01",
        "\x08" ++ times(0xff, 9) ++ "\x02",
        "\x0a" ++ times(0xff, 9) ++ "\x01",
    }) |bytes| {
        try testing.expectError(error.InvalidProtobuf, decode(arena.allocator(), bytes));
    }
    // Lists in lists past the limit.
    var nested: std.ArrayList(u8) = .empty;
    const a = arena.allocator();
    for (0..max_depth) |_| {
        for ([_]u8{ 0x0a, 0x2a }) |tag| {
            var next: std.Io.Writer.Allocating = .init(a);
            try next.writer.writeByte(tag);
            try next.writer.writeUleb128(nested.items.len);
            try next.writer.writeAll(nested.items);
            nested = next.toArrayList();
        }
    }
    const refused = readMessage(a, nested.items, .any_value, 0);
    try testing.expectError(error.InvalidProtobuf, refused);
}
