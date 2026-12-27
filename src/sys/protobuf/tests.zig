//! `Codec` against bytes and JSON written by hand after the specifications. The whole of it was
//! run against Google's conformance suite too (docs/development.md).

const std = @import("std");
const testing = std.testing;
const Codec = @import("Codec.zig");
const Schema = @import("Schema.zig");
const Value = std.json.Value;

/// A field or more of each kind.
pub const schema: Schema = .{
    .messages = &.{
        .{ .name = "t.All", .fields = &.{
            .{ .number = 1, .name = "count", .type = .{ .scalar = .int32 } },
            .{ .number = 2, .name = "title", .type = .{ .scalar = .string } },
            .{ .number = 3, .name = "inner", .type = .{ .message = 1 }, .kind = .explicit },
            .{
                .number = 4,
                .name = "bigOnes",
                .proto_name = "big_ones",
                .type = .{ .scalar = .int64 },
                .kind = .@"packed",
            },
            .{ .number = 5, .name = "tags", .type = .{ .scalar = .string }, .kind = .repeated },
            .{
                .number = 6,
                .name = "byKey",
                .proto_name = "by_key",
                .type = .{ .message = 1 },
                .kind = .map,
                .key = .int32,
            },
            .{
                .number = 7,
                .name = "asText",
                .type = .{ .scalar = .string },
                .kind = .explicit,
                .oneof = 1,
            },
            .{
                .number = 8,
                .name = "asInner",
                .type = .{ .message = 1 },
                .kind = .explicit,
                .oneof = 1,
            },
            .{ .number = 9, .name = "color", .type = .{ .@"enum" = 0 } },
            .{ .number = 10, .name = "level", .type = .{ .@"enum" = 1 }, .kind = .explicit },
            .{ .number = 11, .name = "small", .type = .{ .scalar = .float } },
            .{ .number = 12, .name = "large", .type = .{ .scalar = .double } },
            .{ .number = 13, .name = "raw", .type = .{ .scalar = .bytes } },
            .{ .number = 14, .name = "signed", .type = .{ .scalar = .sint32 } },
            .{ .number = 15, .name = "fixed", .type = .{ .scalar = .fixed64 } },
            .{ .number = 16, .name = "group", .type = .{ .group = 1 }, .kind = .explicit },
            .{ .number = 17, .name = "yes", .type = .{ .scalar = .bool }, .kind = .explicit },
            .{ .number = 20, .name = "at", .type = .{ .known = .timestamp }, .kind = .explicit },
            .{ .number = 21, .name = "took", .type = .{ .known = .duration }, .kind = .explicit },
            .{ .number = 22, .name = "mask", .type = .{ .known = .field_mask }, .kind = .explicit },
            .{ .number = 23, .name = "any", .type = .{ .known = .any }, .kind = .explicit },
            .{ .number = 24, .name = "json", .type = .{ .known = .value }, .kind = .explicit },
            .{ .number = 25, .name = "maybe", .type = .{ .wrapper = .int64 }, .kind = .explicit },
            .{ .number = 26, .name = "nothing", .type = .{ .known = .empty }, .kind = .explicit },
            .{
                .number = 27,
                .name = "flags",
                .type = .{ .@"enum" = 1 },
                .kind = .map,
                .key = .bool,
            },
        } },
        .{ .name = "t.Inner", .fields = &.{
            .{ .number = 1, .name = "a", .type = .{ .scalar = .int32 } },
            .{ .number = 2, .name = "b", .type = .{ .scalar = .string } },
            .{ .number = 3, .name = "more", .type = .{ .message = 1 }, .kind = .explicit },
        } },
    },
    .enums = &.{
        .{ .values = &.{
            .{ .name = "RED", .number = 0 },
            .{ .name = "GREEN", .number = 1 },
            .{ .name = "LIME", .number = 1 },
        } },
        .{ .is_closed = true, .values = &.{
            .{ .name = "LOW", .number = 1 },
            .{ .name = "HIGH", .number = -1 },
        } },
    },
};
const all: Schema.Type = .{ .message = 0 };

const Fixture = struct {
    state: std.heap.ArenaAllocator = .init(testing.allocator),
    codec: Codec = undefined,

    fn start(f: *Fixture) *Codec {
        f.* = .{};
        f.codec = .{ .schema = &schema, .arena = f.state.allocator() };
        return &f.codec;
    }

    fn stop(f: *Fixture) void {
        f.state.deinit();
    }

    fn json(f: *Fixture, text: []const u8) !Value {
        return std.json.parseFromSliceLeaky(Value, f.state.allocator(), text, .{});
    }

    fn expectDecoded(f: *Fixture, bytes: []const u8, expected: []const u8) !void {
        const value = try f.codec.decode(all, bytes);
        const text = try std.json.Stringify.valueAlloc(f.state.allocator(), value, .{});
        try testing.expectEqualStrings(expected, text);
    }
};

test "one form and the other" {
    var f: Fixture = undefined;
    const c = f.start();
    defer f.stop();
    for ([_][2][]const u8{
        // The examples of the page on the encoding.
        .{ "\x08\x96\x01", "{\"count\":150}" },
        .{ "\x12\x07testing", "{\"title\":\"testing\"}" },
        .{ "\x1a\x03\x08\x96\x01", "{\"inner\":{\"a\":150}}" },
        .{
            "\x22\x0c\x01\x02\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", //
            "{\"bigOnes\":[\"1\",\"2\",\"-1\"]}",
        },
        .{ "\x2a\x01a\x2a\x00", "{\"tags\":[\"a\",\"\"]}" },
        .{ "\x32\x06\x08\x07\x12\x02\x08\x01", "{\"byKey\":{\"7\":{\"a\":1}}}" },
        .{ "\x3a\x00", "{\"asText\":\"\"}" },
        .{ "\x42\x00", "{\"asInner\":{}}" },
        .{ "\x48\x01", "{\"color\":\"GREEN\"}" },
        .{ "\x48\x05", "{\"color\":5}" },
        .{ "\x50\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", "{\"level\":\"HIGH\"}" },
        .{ "\x5d\xcd\xcc\xcc\x3d", "{\"small\":0.1}" },
        .{ "\x5d\x00\x00\x80\x7f", "{\"small\":\"Infinity\"}" },
        .{ "\x61\x00\x00\x00\x00\x00\x00\xf8\x3f", "{\"large\":1.5}" },
        .{ "\x61\x00\x00\x00\x00\x00\x00\x08\x40", "{\"large\":3}" },
        .{ "\x6a\x03\xfb\xff\x00", "{\"raw\":\"+/8A\"}" },
        .{ "\x70\x03", "{\"signed\":-2}" },
        .{ "\x79\xff\xff\xff\xff\xff\xff\xff\xff", "{\"fixed\":\"18446744073709551615\"}" },
        .{ "\x83\x01\x08\x01\x84\x01", "{\"group\":{\"a\":1}}" },
        .{ "\x88\x01\x00", "{\"yes\":false}" },
        .{ "\xa2\x01\x02\x08\x01", "{\"at\":\"1970-01-01T00:00:01Z\"}" },
        .{ "\xaa\x01\x02\x08\x02", "{\"took\":\"2s\"}" },
        .{ "\xb2\x01\x09\x0a\x04by_a\x0a\x01b", "{\"mask\":\"byA,b\"}" },
        .{
            "\xba\x01\x11\x0a\x0bx.y/t.Inner\x12\x02\x08\x01",
            "{\"any\":{\"@type\":\"x.y/t.Inner\",\"a\":1}}",
        },
        .{
            "\xba\x01\x20\x0a\x1ax/google.protobuf.Duration\x12\x02\x08\x01",
            "{\"any\":{\"@type\":\"x/google.protobuf.Duration\",\"value\":\"1s\"}}",
        },
        .{
            "\xc2\x01\x13\x2a\x11\x0a\x0f\x0a\x01k\x12\x0a\x32\x08\x0a\x02\x08\x00\x0a\x02\x20\x01",
            "{\"json\":{\"k\":[null,true]}}",
        },
        .{ "\xc2\x01\x02\x08\x00", "{\"json\":null}" },
        .{ "\xca\x01\x02\x08\x05", "{\"maybe\":\"5\"}" },
        .{ "\xca\x01\x00", "{\"maybe\":\"0\"}" },
        .{ "\xd2\x01\x00", "{\"nothing\":{}}" },
        .{ "\xda\x01\x04\x08\x01\x10\x01", "{\"flags\":{\"true\":\"LOW\"}}" },
        .{ "", "{}" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try f.expectDecoded(case[0], case[1]);
        try testing.expectEqualSlices(u8, case[0], try c.encode(all, try f.json(case[1])));
    }
}

test "bytes that others may send" {
    var f: Fixture = undefined;
    const c = f.start();
    defer f.stop();
    for ([_][2][]const u8{
        // The last of a field counts, zero or not, and messages are one.
        .{ "\x08\x01\x08\x00", "{}" },
        .{
            "\x1a\x02\x08\x01\x1a\x03\x12\x01x\x1a\x02\x08\x02", //
            "{\"inner\":{\"a\":2,\"b\":\"x\"}}",
        },
        .{ "\xa2\x01\x02\x08\x01\xa2\x01\x02\x10\x00", "{\"at\":\"1970-01-01T00:00:01Z\"}" },
        // And of a oneof.
        .{ "\x3a\x01x\x42\x00\x3a\x01y", "{\"asText\":\"y\"}" },
        // Not packed, and packed in parts.
        .{ "\x20\x01\x22\x01\x02\x20\x03\x22\x00", "{\"bigOnes\":[\"1\",\"2\",\"3\"]}" },
        // A map's entry without its key or its value, and one key twice.
        .{
            "\x32\x00\x32\x02\x08\x01\x32\x06\x08\x01\x12\x02\x08\x02", //
            "{\"byKey\":{\"0\":{},\"1\":{\"a\":2}}}",
        },
        // Fields that there are not, of every wire type, and one of another type than it is.
        .{ "\xa0\x06\x01\xa1\x0612345678\xa2\x06\x01x\xa3\x06\xa3\x06\xa4\x06" ++
            "\xa4\x06\xa5\x061234\x08\x02", "{\"count\":2}" },
        .{ "\x0a\x01x\x08\x02", "{\"count\":2}" },
        // A closed enum has no other numbers.
        .{ "\x50\x07\xda\x01\x04\x08\x01\x10\x07", "{}" },
        // An int32 of 64 bits.
        .{ "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", "{\"count\":-1}" },
        .{ "\x08\x81\x80\x80\x80\x10", "{\"count\":1}" },
        // An `Any` of a type that is not known here.
        .{ "\xba\x01\x08\x0a\x03x/y\x12\x01a", "{\"any\":{\"@type\":\"x/y\",\"value\":\"YQ==\"}}" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try f.expectDecoded(case[0], case[1]);
    }
    for ([_][]const u8{
        "\x08", "\x08\x80", "\x12\x02a", "\x00\x01", "\x0f", "\x0c", "\x12\x01\xff", "\x5d\x00",
        "\x83\x01\x08\x01", "\x83\x01\x8c\x01", "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x02", //
        "\x22\x02\x01\x80", "\x88\x80\x80\x80\x80\x00\x01", //
        "\x12\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", //
        "\x1a\x01\x08",
    }) |bytes| try testing.expectError(error.InvalidProtobuf, c.decode(all, bytes));
    for ([_][]const u8{
        "\xa2\x01\x06\x10\x80\x94\xeb\xdc\x03",             "\xb2\x01\x05\x0a\x03a_1",
        "\xc2\x01\x09\x11\x00\x00\x00\x00\x00\x00\xf8\x7f",
    }) |bytes| try testing.expectError(error.NotInJson, c.decode(all, bytes));
}

test "messages in messages have a limit" {
    var f: Fixture = undefined;
    const c = f.start();
    defer f.stop();
    // Each is around the one before it.
    var bytes: std.ArrayList(u8) = .empty;
    const arena = f.state.allocator();
    for (0..200) |i| {
        if (i == 98) _ = try c.decode(all, bytes.items);
        const len = bytes.items.len;
        const head: []const u8 = if (len < 128)
            &.{ 0x1a, @intCast(len) }
        else
            &.{ 0x1a, @intCast(len % 128 + 128), @intCast(len / 128) };
        try bytes.insertSlice(arena, 0, head);
    }
    try testing.expectError(error.InvalidProtobuf, c.decode(all, bytes.items));
    // Groups that no field has, and lists in lists.
    const groups: [500]u8 = @splat(0xa3);
    var open: [1000]u8 = undefined;
    for (groups, 0..) |byte, i| open[2 * i ..][0..2].* = .{ byte, 6 };
    try testing.expectError(error.InvalidProtobuf, c.decode(all, &open));
    const lists = "{\"json\":" ++ @as([300]u8, @splat('[')) ++ @as([300]u8, @splat(']')) ++ "}";
    try testing.expectError(error.InvalidValue, c.encode(all, try f.json(lists)));
    try testing.expectStringEndsWith(c.problem, ": too deep");
}

test "JSON that people write" {
    var f: Fixture = undefined;
    const c = f.start();
    defer f.stop();
    for ([_][2][]const u8{
        .{
            "{\"count\":\"1e2\",\"big_ones\":[1,\"2\",3.0],\"fixed\":18446744073709551615}", //
            "\x08\x64" ++
                "\x22\x03\x01\x02\x03\x79\xff\xff\xff\xff\xff\xff\xff\xff",
        },
        .{ "{\"count\":null,\"tags\":null,\"inner\":null,\"tags\":[],\"byKey\":{}}", "" },
        .{ "{\"count\":0,\"title\":\"\",\"color\":\"RED\",\"raw\":\"\",\"large\":0}", "" },
        .{ "{\"large\":-0.0}", "\x61\x00\x00\x00\x00\x00\x00\x00\x80" },
        .{ "{\"color\":\"LIME\"}", "\x48\x01" },
        .{ "{\"color\":\"7\"}", "\x48\x07" },
        .{ "{\"raw\":\"-_8\"}", "\x6a\x02\xfb\xff" },
        .{ "{\"asText\":\"x\",\"asInner\":null}", "\x3a\x01x" },
        .{ "{\"json\":\"NaN\"}", "\xc2\x01\x05\x1a\x03NaN" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const value = std.json.parseFromSliceLeaky(Value, f.state.allocator(), case[0], .{
            .duplicate_field_behavior = .use_last,
        });
        try testing.expectEqualSlices(u8, case[1], try c.encode(all, try value));
    }
    for ([_][2][]const u8{
        .{ "[]", "not an object" },
        .{ "{\"nope\":1}", "there is no field \"nope\"" },
        .{ "{\"nope\":null}", "there is no field \"nope\"" },
        .{ "{\"count\":2147483648}", "count: not a number that an int32 holds" },
        .{ "{\"count\":1.5}", "count: not a number that an int32 holds" },
        .{ "{\"count\":\" 1\"}", "count: not a number that an int32 holds" },
        .{ "{\"count\":\"0x1\"}", "count: not a number that an int32 holds" },
        .{ "{\"count\":\"1_0\"}", "count: not a number that an int32 holds" },
        .{ "{\"fixed\":-1}", "fixed: not a number that a uint64 holds" },
        .{ "{\"small\":1e39}", "small: not a number that a float holds" },
        .{ "{\"bigOnes\":1}", "bigOnes: not a list" },
        .{ "{\"tags\":[\"a\",7]}", "tags[1]: not a string" },
        .{ "{\"tags\":[null]}", "tags[0]: null in a list" },
        .{ "{\"byKey\":{\"1\":{\"b\":2}}}", "byKey[1].b: not a string" },
        .{ "{\"byKey\":{\"x\":{}}}", "byKey[x]: not a number that an int32 holds" },
        .{ "{\"flags\":{\"True\":1}}", "flags[True]: neither true nor false" },
        .{ "{\"by_key\":{},\"byKey\":{}}", "both \"byKey\" and \"by_key\"" },
        .{ "{\"asText\":\"\",\"asInner\":{}}", "either \"asText\" or \"asInner\", not both" },
        .{ "{\"color\":\"BLUE\"}", "color: there is no such value: \"BLUE\"" },
        .{ "{\"yes\":\"true\"}", "yes: neither true nor false" },
        .{ "{\"raw\":\"a\"}", "raw: not bytes in base64" },
        .{ "{\"raw\":\"a===\"}", "raw: not bytes in base64" },
        .{ "{\"at\":\"now\"}", "at: not a time such as 2026-01-31T10:00:00Z" },
        .{ "{\"took\":2}", "took: not a duration such as 1.5s" },
        .{ "{\"mask\":\"a_b\"}", "mask: not the path of a field: \"a_b\"" },
        .{ "{\"any\":{\"a\":1}}", "any: no \"@type\"" },
        .{ "{\"any\":{\"@type\":\"x/y\"}}", "any: a type that is not known here: \"x/y\"" },
        .{ "{\"any\":{\"@type\":\"x/t.Inner\",\"b\":1}}", "any.b: not a string" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectError(error.InvalidValue, c.encode(all, try f.json(case[0])));
        try testing.expectEqualStrings(case[1], c.problem);
    }
}

test "a type by its name" {
    var f: Fixture = undefined;
    const c = f.start();
    defer f.stop();
    try testing.expectEqual(Schema.Type{ .message = 1 }, c.typeNamed("t.Inner").?);
    const boolean = c.typeNamed("google.protobuf.BoolValue").?;
    try testing.expectEqual(Schema.Type{ .wrapper = .bool }, boolean);
    try testing.expectEqual(null, c.typeNamed("google.protobuf.Method"));
}
