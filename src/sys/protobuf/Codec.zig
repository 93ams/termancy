//! Messages between protobuf's binary form and its JSON, as a `Schema` describes them:
//! https://protobuf.dev/programming-guides/encoding/ and
//! https://protobuf.dev/programming-guides/json/
//!
//! What a server sends that the schema does not have (fields, extensions, a closed enum's
//! numbers) is left out. What it lacks is not made up: a field that is not there, or that has
//! no presence and is zero, is not in the JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Schema = @import("Schema.zig");
const known = @import("known.zig");
const Field = Schema.Field;
const Scalar = Schema.Scalar;
const Type = Schema.Type;

const Codec = @This();

schema: *const Schema,
/// Holds the results.
arena: Allocator,
/// What `encode` found wrong, and where: `items[2].count: not a number that an int32 holds`.
problem: []const u8 = "",
/// To the value that is being encoded.
path: std.ArrayList(u8) = .empty,

/// Messages in messages, at most, as in Google's own.
const max_depth = 100;

pub const DecodeError = Allocator.Error || error{
    InvalidProtobuf,
    /// A value that JSON has no form for, such as a time after the year 9999.
    NotInJson,
};
pub const EncodeError = Allocator.Error || error{
    /// The value is not of the type: `problem`.
    InvalidValue,
};

// -- From binary ---------------------------------------------------------------------------

/// The JSON of the message `bytes`, of the type `of`: a message, a wrapper, or a known one.
pub fn decode(c: *Codec, of: Type, bytes: []const u8) DecodeError!Value {
    return c.decodeMessage(of, bytes, 0);
}

const Wire = enum(u3) { varint, i64, len, start, end, i32, _ };

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn varint(r: *Reader) error{InvalidProtobuf}!u64 {
        var value: u64 = 0;
        for (0..10) |i| {
            if (r.at == r.bytes.len) return error.InvalidProtobuf;
            const byte = r.bytes[r.at];
            r.at += 1;
            // What is above 64 bits is dropped, as in Google's own, unless there is more.
            if (i == 9 and byte > 1) return error.InvalidProtobuf;
            value |= @as(u64, byte & 0x7f) << @intCast(7 * i);
            if (byte < 0x80) return value;
        }
        return error.InvalidProtobuf;
    }

    fn take(r: *Reader, len: u64) error{InvalidProtobuf}![]const u8 {
        if (len > r.bytes.len - r.at) return error.InvalidProtobuf;
        defer r.at += @intCast(len);
        return r.bytes[r.at..][0..@intCast(len)];
    }

    fn tag(r: *Reader) error{InvalidProtobuf}!struct { u29, Wire } {
        const start = r.at;
        const both = std.math.cast(u32, try r.varint()) orelse return error.InvalidProtobuf;
        if (both >> 3 == 0 or r.at - start > 5) return error.InvalidProtobuf;
        return .{ @intCast(both >> 3), @fromBackingInt(@as(u3, @truncate(both))) };
    }

    /// What is after a tag of a type that has a length.
    fn skip(r: *Reader, number: u29, wire: Wire, depth: usize) error{InvalidProtobuf}!void {
        switch (wire) {
            .varint => _ = try r.varint(),
            .i64 => _ = try r.take(8),
            .i32 => _ = try r.take(4),
            .len => _ = try r.take(try r.varint()),
            .start => _ = try r.group(number, depth),
            else => return error.InvalidProtobuf,
        }
    }

    /// What is between a group's tags, of which the first was read.
    fn group(r: *Reader, number: u29, depth: usize) error{InvalidProtobuf}![]const u8 {
        if (depth >= max_depth) return error.InvalidProtobuf;
        const start = r.at;
        while (true) {
            const before = r.at;
            const inner, const wire = try r.tag();
            if (wire == .end) {
                if (inner != number) return error.InvalidProtobuf;
                return r.bytes[start..before];
            }
            try r.skip(inner, wire, depth + 1);
        }
    }
};

/// A field's records so far.
const Slot = struct {
    /// Into the message's fields.
    field: usize,
    state: union(enum) {
        value: Value,
        list: std.json.Array,
        map: ObjectMap,
        /// A message that came in one piece, or more: together they are one, as the wire has it.
        whole: []const u8,
        pieces: std.ArrayList(u8),
    },
};

fn decodeMessage(c: *Codec, of: Type, bytes: []const u8, depth: usize) DecodeError!Value {
    if (depth >= max_depth) return error.InvalidProtobuf;
    return switch (of) {
        .message, .group => |index| .{
            .object = try c.decodeFields(c.schema.messages[index].fields, bytes, depth),
        },
        .wrapper => |scalar| {
            const only = [_]Field{.{
                .number = 1,
                .name = "value",
                .type = .{ .scalar = scalar },
                .kind = .explicit,
            }};
            const object = try c.decodeFields(&only, bytes, depth);
            return object.get("value") orelse try c.zero(.{ .scalar = scalar });
        },
        .known => |which| c.decodeKnown(which, bytes, depth),
        .scalar, .@"enum" => unreachable, // no messages
    };
}

fn decodeFields(
    c: *Codec,
    fields: []const Field,
    bytes: []const u8,
    depth: usize,
) DecodeError!ObjectMap {
    const arena = c.arena;
    var slots: std.ArrayList(Slot) = .empty;
    var r: Reader = .{ .bytes = bytes };
    while (r.at < bytes.len) {
        const number, const wire = try r.tag();
        const index = findNumber(fields, number) orelse {
            try r.skip(number, wire, depth);
            continue;
        };
        const field = &fields[index];
        const repeats = switch (field.kind) {
            .repeated, .@"packed" => true,
            else => false,
        };
        const own = wireOf(field.*);
        const is_packed = repeats and wire == .len and own != .len and own != .start;
        if (wire != own and !is_packed) {
            // Another type than this program knows: like a field that it does not.
            try r.skip(number, wire, depth);
            continue;
        }
        if (is_packed) {
            var inner: Reader = .{ .bytes = try r.take(try r.varint()) };
            const list = &(try c.slotOf(&slots, fields, index)).state.list;
            while (inner.at < inner.bytes.len) {
                const value = try c.decodePlain(field.type, &inner) orelse continue;
                try list.append(value);
            }
            continue;
        }
        if (field.kind == .map) {
            const entry = [_]Field{
                .{
                    .number = 1,
                    .name = "key",
                    .type = .{ .scalar = field.key },
                    .kind = .explicit,
                },
                .{ .number = 2, .name = "value", .type = field.type, .kind = .explicit },
            };
            const piece = try r.take(try r.varint());
            const pair = try c.decodeFields(&entry, piece, depth + 1);
            const key = pair.get("key") orelse try c.zero(.{ .scalar = field.key });
            const value = pair.get("value") orelse value: {
                if (field.type == .@"enum" and c.schema.enums[field.type.@"enum"].is_closed) {
                    // A number that it does not have is one of the entry's unknown fields.
                    if (try hasField(piece, 2)) continue;
                }
                break :value try c.zero(field.type);
            };
            const map = &(try c.slotOf(&slots, fields, index)).state.map;
            try map.put(arena, switch (key) {
                .string => |string| string,
                .integer => |number_| try std.fmt.allocPrint(arena, "{d}", .{number_}),
                .bool => |is| if (is) "true" else "false",
                else => unreachable, // no key has such a type
            }, value);
            continue;
        }
        if (isMessage(field.type)) {
            const piece = if (wire == .start)
                try r.group(number, depth)
            else
                try r.take(try r.varint());
            const slot = try c.slotOf(&slots, fields, index);
            switch (slot.state) {
                .list => |*list| try list.append(try c.decodeMessage(field.type, piece, depth + 1)),
                .value => slot.state = .{ .whole = piece },
                .whole => |first| {
                    slot.state = .{ .pieces = .empty };
                    try slot.state.pieces.appendSlice(arena, first);
                    try slot.state.pieces.appendSlice(arena, piece);
                },
                .pieces => |*pieces| try pieces.appendSlice(arena, piece),
                .map => unreachable,
            }
            continue;
        }
        const value = try c.decodePlain(field.type, &r) orelse continue;
        const slot = try c.slotOf(&slots, fields, index);
        if (repeats) try slot.state.list.append(value) else slot.state = .{ .value = value };
    }
    std.mem.sortUnstable(Slot, slots.items, {}, struct {
        fn isBefore(_: void, a: Slot, b: Slot) bool {
            return a.field < b.field;
        }
    }.isBefore);
    var object: ObjectMap = .empty;
    try object.ensureTotalCapacity(arena, slots.items.len);
    for (slots.items) |slot| {
        const field = &fields[slot.field];
        const value: Value = switch (slot.state) {
            .value => |value| if (field.kind == .implicit and isZero(c, field.type, value))
                continue
            else
                value,
            .list => |list| if (list.items.len == 0) continue else .{ .array = list },
            .map => |map| .{ .object = map },
            .whole => |piece| try c.decodeMessage(field.type, piece, depth + 1),
            .pieces => |pieces| try c.decodeMessage(field.type, pieces.items, depth + 1),
        };
        object.putAssumeCapacity(field.name, value);
    }
    return object;
}

/// The field's, a new one if need be; then those of the same oneof are gone.
fn slotOf(
    c: *Codec,
    slots: *std.ArrayList(Slot),
    fields: []const Field,
    index: usize,
) Allocator.Error!*Slot {
    const field = &fields[index];
    // The last is the likely one.
    var i = slots.items.len;
    while (i > 0) {
        i -= 1;
        if (slots.items[i].field == index) return &slots.items[i];
    }
    if (field.oneof != 0) for (slots.items, 0..) |slot, at| {
        if (fields[slot.field].oneof != field.oneof) continue;
        _ = slots.swapRemove(at);
        break;
    };
    try slots.append(c.arena, .{ .field = index, .state = switch (field.kind) {
        .repeated, .@"packed" => .{ .list = .init(c.arena) },
        .map => .{ .map = .empty },
        else => .{ .value = .null },
    } });
    return &slots.items[slots.items.len - 1];
}

fn findNumber(fields: []const Field, number: u29) ?usize {
    return std.sort.binarySearch(Field, fields, number, struct {
        fn order(wanted: u29, field: Field) std.math.Order {
            return std.math.order(wanted, field.number);
        }
    }.order);
}

fn hasField(bytes: []const u8, wanted: u29) error{InvalidProtobuf}!bool {
    var r: Reader = .{ .bytes = bytes };
    while (r.at < bytes.len) {
        const number, const wire = try r.tag();
        if (number == wanted) return true;
        try r.skip(number, wire, 0);
    }
    return false;
}

/// A value of a type that is no message; null for a number that a closed enum does not have.
fn decodePlain(c: *Codec, of: Type, r: *Reader) DecodeError!?Value {
    const scalar = switch (of) {
        .scalar => |scalar| scalar,
        .@"enum" => |index| {
            const number: i32 = @truncate(@as(i64, @bitCast(try r.varint())));
            const e = &c.schema.enums[index];
            for (e.values) |value| if (value.number == number) return .{ .string = value.name };
            return if (e.is_closed) null else .{ .integer = number };
        },
        .known => {
            _ = try r.varint(); // a `NullValue`
            return .null;
        },
        else => unreachable, // messages
    };
    return switch (scalar) {
        .double => try c.fromFloat(@as(f64, @bitCast(try fixed(u64, r)))),
        .float => try c.fromFloat(@as(f32, @bitCast(try fixed(u32, r)))),
        .int32 => .{ .integer = @as(i32, @truncate(@as(i64, @bitCast(try r.varint())))) },
        .uint32 => .{ .integer = @as(u32, @truncate(try r.varint())) },
        .sint32 => .{ .integer = unzigzag(@as(u32, @truncate(try r.varint()))) },
        .fixed32 => .{ .integer = try fixed(u32, r) },
        .sfixed32 => .{ .integer = @as(i32, @bitCast(try fixed(u32, r))) },
        .int64 => try c.printed("{d}", @as(i64, @bitCast(try r.varint()))),
        .uint64 => try c.printed("{d}", try r.varint()),
        .sint64 => try c.printed("{d}", unzigzag(try r.varint())),
        .fixed64 => try c.printed("{d}", try fixed(u64, r)),
        .sfixed64 => try c.printed("{d}", @as(i64, @bitCast(try fixed(u64, r)))),
        .bool => .{ .bool = try r.varint() != 0 },
        .string => {
            const bytes = try r.take(try r.varint());
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidProtobuf;
            return .{ .string = try c.arena.dupe(u8, bytes) };
        },
        .bytes => try c.printed("{b64}", try r.take(try r.varint())),
    };
}

fn printed(c: *Codec, comptime format: []const u8, value: anytype) Allocator.Error!Value {
    return .{ .string = try std.fmt.allocPrint(c.arena, format, .{value}) };
}

fn fixed(comptime T: type, r: *Reader) error{InvalidProtobuf}!T {
    return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
}

fn unzigzag(value: anytype) @Int(.signed, @bitSizeOf(@TypeOf(value))) {
    return @bitCast((value >> 1) ^ (0 -% (value & 1)));
}

/// A number as it would be read from JSON: an integer when it is one, and an f32 with no more
/// digits than tell it from the next.
fn fromFloat(c: *Codec, number: anytype) DecodeError!Value {
    if (std.math.isNan(number)) return .{ .string = "NaN" };
    if (std.math.isInf(number)) return .{ .string = if (number > 0) "Infinity" else "-Infinity" };
    if (@trunc(number) == number and @abs(number) < 1 << 53 and !std.math.isNegativeZero(number))
        return .{ .integer = @trunc(number) };
    if (@TypeOf(number) == f64) return .{ .float = number };
    const digits = try std.fmt.allocPrint(c.arena, "{e}", .{number});
    return .{ .float = std.fmt.parseFloat(f64, digits) catch unreachable };
}

fn isMessage(of: Type) bool {
    return switch (of) {
        .scalar, .@"enum" => false,
        .message, .group, .wrapper => true,
        .known => |which| which != .null_value,
    };
}

fn wireOf(field: Field) Wire {
    if (field.kind == .map) return .len;
    return switch (field.type) {
        .scalar => |scalar| switch (scalar) {
            .double, .fixed64, .sfixed64 => .i64,
            .float, .fixed32, .sfixed32 => .i32,
            .string, .bytes => .len,
            else => .varint,
        },
        .@"enum" => .varint,
        .message, .wrapper => .len,
        .group => .start,
        .known => |which| if (which == .null_value) .varint else .len,
    };
}

/// What a value is that was not sent.
fn zero(c: *Codec, of: Type) DecodeError!Value {
    return switch (of) {
        .scalar => |scalar| switch (scalar) {
            .bool => .{ .bool = false },
            .string, .bytes => .{ .string = "" },
            .int64, .uint64, .sint64, .fixed64, .sfixed64 => .{ .string = "0" },
            else => .{ .integer = 0 },
        },
        .@"enum" => |index| zero: {
            const values = c.schema.enums[index].values;
            for (values) |value| if (value.number == 0) break :zero .{ .string = value.name };
            break :zero if (values.len > 0) .{ .string = values[0].name } else .{ .integer = 0 };
        },
        .known => |which| if (which == .null_value) .null else c.decodeMessage(of, "", 1),
        else => c.decodeMessage(of, "", 1),
    };
}

fn isZero(c: *const Codec, of: Type, value: Value) bool {
    return switch (value) {
        .null => true,
        .bool => |is| !is,
        .integer => |number| number == 0,
        .float => false, // -0 is not
        .string => |string| switch (of) {
            .scalar => |scalar| switch (scalar) {
                .string, .bytes => string.len == 0,
                else => std.mem.eql(u8, string, "0"),
            },
            .@"enum" => |index| for (c.schema.enums[index].values) |named| {
                if (std.mem.eql(u8, named.name, string)) break named.number == 0;
            } else false,
            else => false,
        },
        else => false,
    };
}

fn decodeKnown(
    c: *Codec,
    which: Schema.Known,
    bytes: []const u8,
    depth: usize,
) DecodeError!Value {
    const arena = c.arena;
    switch (which) {
        .empty => {
            _ = try c.decodeFields(&.{}, bytes, depth);
            return .{ .object = .empty };
        },
        .timestamp, .duration => {
            var time: known.Time = .{};
            var r: Reader = .{ .bytes = bytes };
            while (r.at < bytes.len) {
                const number, const wire = try r.tag();
                if (wire != .varint or number > 2) {
                    try r.skip(number, wire, depth);
                    continue;
                }
                const value: i64 = @bitCast(try r.varint());
                if (number == 1) time.seconds = value else time.nanos = @truncate(value);
            }
            const written = if (which == .timestamp)
                try known.timestampText(arena, time)
            else
                try known.durationText(arena, time);
            return .{ .string = written orelse return error.NotInJson };
        },
        .field_mask => {
            var out: std.ArrayList(u8) = .empty;
            const only = [_]Field{.{
                .number = 1,
                .name = "paths",
                .type = .{ .scalar = .string },
                .kind = .repeated,
            }};
            const object = try c.decodeFields(&only, bytes, depth);
            const paths = object.get("paths") orelse return .{ .string = "" };
            for (paths.array.items, 0..) |path, i| {
                if (i > 0) try out.append(arena, ',');
                if (!try known.appendCamel(arena, &out, path.string)) return error.NotInJson;
            }
            return .{ .string = out.items };
        },
        .@"struct" => {
            const only = [_]Field{.{
                .number = 1,
                .name = "fields",
                .type = .{ .known = .value },
                .kind = .map,
            }};
            const object = try c.decodeFields(&only, bytes, depth);
            return object.get("fields") orelse .{ .object = .empty };
        },
        .list_value => {
            const only = [_]Field{.{
                .number = 1,
                .name = "values",
                .type = .{ .known = .value },
                .kind = .repeated,
            }};
            const object = try c.decodeFields(&only, bytes, depth);
            return object.get("values") orelse .{ .array = .init(arena) };
        },
        .value => {
            const object = try c.decodeFields(&value_fields, bytes, depth);
            // Without a kind it is none that JSON has.
            if (object.count() == 0) return .null;
            const value = object.values()[0];
            // Nor are NaN and the infinities.
            if (object.contains("numberValue") and value == .string)
                return error.NotInJson;
            return value;
        },
        .null_value => unreachable, // no message
        .any => {
            const object = try c.decodeFields(&any_fields, bytes, depth);
            var out: ObjectMap = .empty;
            const url = object.get("typeUrl") orelse return .{ .object = out };
            try out.put(arena, "@type", url);
            const content = (object.get("value") orelse Value{ .string = "" }).string;
            const of = c.typeOf(url.string) orelse {
                // Of a type that this program does not know; its bytes are better than nothing.
                try out.put(arena, "value", .{ .string = content });
                return .{ .object = out };
            };
            var inner: std.ArrayList(u8) = .empty;
            _ = try c.putBase64(&inner, content);
            const message = try c.decodeMessage(of, inner.items, depth + 1);
            if (of == .message or (of == .known and of.known == .empty)) {
                for (message.object.keys(), message.object.values()) |name, value|
                    try out.put(arena, name, value);
            } else try out.put(arena, "value", message);
            return .{ .object = out };
        },
    }
}

const value_fields = [_]Field{
    kindOfValue(1, "nullValue", .{ .known = .null_value }),
    kindOfValue(2, "numberValue", .{ .scalar = .double }),
    kindOfValue(3, "stringValue", .{ .scalar = .string }),
    kindOfValue(4, "boolValue", .{ .scalar = .bool }),
    kindOfValue(5, "structValue", .{ .known = .@"struct" }),
    kindOfValue(6, "listValue", .{ .known = .list_value }),
};

fn kindOfValue(number: u29, name: []const u8, of: Type) Field {
    return .{ .number = number, .name = name, .type = of, .kind = .explicit, .oneof = 1 };
}

const any_fields = [_]Field{
    .{ .number = 1, .name = "typeUrl", .type = .{ .scalar = .string } },
    .{ .number = 2, .name = "value", .type = .{ .scalar = .bytes } },
};

/// Of the message that an `Any` has: the name after the last slash.
fn typeOf(c: *const Codec, url: []const u8) ?Type {
    const slash = std.mem.findScalarLast(u8, url, '/') orelse return null;
    return c.typeNamed(url[slash + 1 ..]);
}

/// The type of a message by its whole name, or null when the schema does not have it.
pub fn typeNamed(c: *const Codec, name: []const u8) ?Type {
    for (c.schema.messages, 0..) |message, index| {
        if (std.mem.eql(u8, message.name, name)) return .{ .message = @intCast(index) };
    }
    return knownType(name);
}

/// The type of a message (or `NullValue`) of `google.protobuf` that JSON has another form for.
pub fn knownType(name: []const u8) ?Type {
    const prefix = "google.protobuf.";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const table = std.StaticStringMap(Type).initComptime(.{
        .{ "Any", Type{ .known = .any } },
        .{ "Duration", Type{ .known = .duration } },
        .{ "Empty", Type{ .known = .empty } },
        .{ "FieldMask", Type{ .known = .field_mask } },
        .{ "ListValue", Type{ .known = .list_value } },
        .{ "NullValue", Type{ .known = .null_value } },
        .{ "Struct", Type{ .known = .@"struct" } },
        .{ "Timestamp", Type{ .known = .timestamp } },
        .{ "Value", Type{ .known = .value } },
        .{ "BoolValue", Type{ .wrapper = .bool } },
        .{ "BytesValue", Type{ .wrapper = .bytes } },
        .{ "DoubleValue", Type{ .wrapper = .double } },
        .{ "FloatValue", Type{ .wrapper = .float } },
        .{ "Int32Value", Type{ .wrapper = .int32 } },
        .{ "Int64Value", Type{ .wrapper = .int64 } },
        .{ "StringValue", Type{ .wrapper = .string } },
        .{ "UInt32Value", Type{ .wrapper = .uint32 } },
        .{ "UInt64Value", Type{ .wrapper = .uint64 } },
    });
    return table.get(name[prefix.len..]);
}

// -- To binary -----------------------------------------------------------------------------

/// The message `value`, of the type `of`, in binary form.
pub fn encode(c: *Codec, of: Type, value: Value) EncodeError![]const u8 {
    c.problem = "";
    c.path = .empty;
    var out: std.ArrayList(u8) = .empty;
    try c.encodeMessage(&out, of, value, 0);
    return out.items;
}

fn fail(c: *Codec, comptime format: []const u8, args: anytype) EncodeError {
    c.problem = try std.fmt.allocPrint(c.arena, "{s}{s}" ++ format, .{
        c.path.items, if (c.path.items.len > 0) ": " else "",
    } ++ args);
    return error.InvalidValue;
}

/// Adds to the path; `defer leave` with what this returns.
fn enter(c: *Codec, comptime format: []const u8, args: anytype) Allocator.Error!usize {
    const len = c.path.items.len;
    if (len > 0 and format[0] != '[') try c.path.append(c.arena, '.');
    try c.path.print(c.arena, format, args);
    return len;
}

fn leave(c: *Codec, len: usize) void {
    // What was wrong is in `problem`.
    c.path.shrinkRetainingCapacity(len);
}

fn putVarint(c: *Codec, out: *std.ArrayList(u8), value: u64) Allocator.Error!void {
    var bytes: [10]u8 = undefined;
    try out.appendSlice(c.arena, varintBytes(&bytes, value));
}

fn varintBytes(bytes: *[10]u8, value: u64) []const u8 {
    var rest = value;
    var len: usize = 0;
    while (rest >= 0x80) : (rest >>= 7) {
        bytes[len] = @as(u8, @truncate(rest)) | 0x80;
        len += 1;
    }
    bytes[len] = @intCast(rest);
    return bytes[0 .. len + 1];
}

fn putTag(c: *Codec, out: *std.ArrayList(u8), number: u29, wire: Wire) Allocator.Error!void {
    try c.putVarint(out, @as(u32, number) << 3 | @backingInt(wire));
}

/// Puts the length of what was written since `start` before it.
fn putLength(c: *Codec, out: *std.ArrayList(u8), start: usize) Allocator.Error!void {
    var bytes: [10]u8 = undefined;
    try out.insertSlice(c.arena, start, varintBytes(&bytes, out.items.len - start));
}

fn encodeMessage(
    c: *Codec,
    out: *std.ArrayList(u8),
    of: Type,
    value: Value,
    depth: usize,
) EncodeError!void {
    if (depth >= max_depth) return c.fail("too deep", .{});
    switch (of) {
        .message, .group => |index| {
            if (value != .object) return c.fail("not an object", .{});
            try c.encodeFields(out, c.schema.messages[index].fields, &value.object, "", depth);
        },
        .wrapper => |scalar| try c.encodeField(out, &.{
            .number = 1,
            .name = "value",
            .type = .{ .scalar = scalar },
        }, value, depth),
        .known => |which| try c.encodeKnown(out, which, value, depth),
        .scalar, .@"enum" => unreachable, // no messages
    }
}

/// The fields of `object`, other than `ignored`.
fn encodeFields(
    c: *Codec,
    out: *std.ArrayList(u8),
    fields: []const Field,
    object: *const ObjectMap,
    ignored: []const u8,
    depth: usize,
) EncodeError!void {
    for (object.keys(), object.values()) |name, value| {
        if (ignored.len > 0 and std.mem.eql(u8, name, ignored)) continue;
        const field = for (fields) |*field| {
            if (std.mem.eql(u8, field.name, name) or
                (field.proto_name.len > 0 and std.mem.eql(u8, field.proto_name, name))) break field;
        } else return c.fail("there is no field \"{s}\"", .{name});
        if (value == .null and !isNull(field.type)) continue;
        // Which of two counts depends on who reads it.
        if (field.proto_name.len > 0 and object.contains(field.name) and
            object.contains(field.proto_name) and !std.mem.eql(u8, field.name, field.proto_name))
            return c.fail("both \"{s}\" and \"{s}\"", .{ field.name, field.proto_name });
        if (field.oneof != 0) for (fields) |*other| {
            if (other == field or other.oneof != field.oneof) continue;
            for ([_][]const u8{ other.name, other.proto_name }) |its_name| {
                const its = object.get(its_name) orelse continue;
                if (its_name.len > 0 and (its != .null or isNull(other.type)))
                    return c.fail("either \"{s}\" or \"{s}\", not both", .{ name, its_name });
            }
        };
        const start = try c.enter("{s}", .{name});
        defer c.leave(start);
        try c.encodeField(out, field, value, depth);
    }
}

/// Whether `null` is a value of the type, and not the lack of one.
fn isNull(of: Type) bool {
    return of == .known and (of.known == .value or of.known == .null_value);
}

fn encodeField(
    c: *Codec,
    out: *std.ArrayList(u8),
    field: *const Field,
    value: Value,
    depth: usize,
) EncodeError!void {
    switch (field.kind) {
        .explicit, .implicit => {
            const start = out.items.len;
            try c.putTag(out, field.number, wireOf(field.*));
            const is_zero = try c.encodeValue(out, field, value, depth);
            if (is_zero and field.kind == .implicit) out.shrinkRetainingCapacity(start);
        },
        .repeated, .@"packed" => {
            if (value != .array) return c.fail("not a list", .{});
            const is_packed = field.kind == .@"packed" and value.array.items.len > 0;
            if (is_packed) try c.putTag(out, field.number, .len);
            const start = out.items.len;
            for (value.array.items, 0..) |item, i| {
                const len = try c.enter("[{d}]", .{i});
                defer c.leave(len);
                if (item == .null and !isNull(field.type)) return c.fail("null in a list", .{});
                if (!is_packed) try c.putTag(out, field.number, wireOf(field.*));
                _ = try c.encodeValue(out, field, item, depth);
            }
            if (is_packed) try c.putLength(out, start);
        },
        .map => {
            if (value != .object) return c.fail("not an object", .{});
            for (value.object.keys(), value.object.values()) |name, item| {
                const len = try c.enter("[{s}]", .{name});
                defer c.leave(len);
                if (item == .null and !isNull(field.type)) return c.fail("null in a map", .{});
                try c.putTag(out, field.number, .len);
                const start = out.items.len;
                const key: Field = .{ .number = 1, .name = "", .type = .{ .scalar = field.key } };
                try c.putTag(out, 1, wireOf(key));
                _ = try c.encodeValue(out, &key, if (field.key != .bool)
                    .{ .string = name }
                else if (std.mem.eql(u8, name, "true"))
                    .{ .bool = true }
                else if (std.mem.eql(u8, name, "false"))
                    .{ .bool = false }
                else
                    return c.fail("neither true nor false", .{}), depth);
                const of: Field = .{ .number = 2, .name = "", .type = field.type };
                try c.putTag(out, 2, wireOf(of));
                _ = try c.encodeValue(out, &of, item, depth);
                try c.putLength(out, start);
            }
        },
    }
}

/// Without its tag, but for a group's second. Returns whether it is what a field without
/// presence leaves out.
fn encodeValue(
    c: *Codec,
    out: *std.ArrayList(u8),
    field: *const Field,
    value: Value,
    depth: usize,
) EncodeError!bool {
    const scalar = switch (field.type) {
        .scalar => |scalar| scalar,
        .@"enum" => |index| {
            const number = try c.enumNumber(&c.schema.enums[index], value);
            try c.putVarint(out, @bitCast(@as(i64, number)));
            return number == 0;
        },
        .known => |which| if (which == .null_value) {
            const is = value == .null or
                (value == .string and std.mem.eql(u8, value.string, "NULL_VALUE"));
            if (!is) return c.fail("not null", .{});
            try c.putVarint(out, 0);
            return true;
        } else return c.encodeNested(out, field, value, depth),
        else => return c.encodeNested(out, field, value, depth),
    };
    switch (scalar) {
        inline .int32,
        .uint32,
        .sint32,
        .fixed32,
        .sfixed32,
        .int64,
        .uint64,
        .sint64,
        .fixed64, //
        .sfixed64,
        => |which| {
            const T = switch (which) {
                .int32, .sint32, .sfixed32 => i32,
                .uint32, .fixed32 => u32,
                .int64, .sint64, .sfixed64 => i64,
                else => u64,
            };
            const number = integer(T, value) orelse
                return c.fail("not a number that " ++ switch (T) {
                    i32 => "an int32",
                    i64 => "an int64",
                    u32 => "a uint32",
                    else => "a uint64",
                } ++ " holds", .{});
            switch (which) {
                .fixed32, .sfixed32, .fixed64, .sfixed64 => {
                    var bytes: [@sizeOf(T)]u8 = undefined;
                    std.mem.writeInt(T, &bytes, number, .little);
                    try out.appendSlice(c.arena, &bytes);
                },
                .sint32, .sint64 => {
                    const U = @Int(.unsigned, @bitSizeOf(T));
                    const bits: U = @bitCast((number << 1) ^ (number >> (@bitSizeOf(T) - 1)));
                    try c.putVarint(out, bits);
                },
                else => try c.putVarint(out, if (@typeInfo(T).int.signedness == .signed)
                    @bitCast(@as(i64, number))
                else
                    number),
            }
            return number == 0;
        },
        inline .double, .float => |which| {
            const T = if (which == .double) f64 else f32;
            const number = float(T, value) orelse
                return c.fail("not a number that a {t} holds", .{which});
            const Bits = @Int(.unsigned, @bitSizeOf(T));
            const bits: Bits = @bitCast(number);
            var bytes: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(Bits, &bytes, bits, .little);
            try out.appendSlice(c.arena, &bytes);
            return bits == 0;
        },
        .bool => {
            if (value != .bool) return c.fail("neither true nor false", .{});
            try c.putVarint(out, @intFromBool(value.bool));
            return !value.bool;
        },
        .string => {
            if (value != .string) return c.fail("not a string", .{});
            if (!std.unicode.utf8ValidateSlice(value.string)) return c.fail("not UTF-8", .{});
            try c.putVarint(out, value.string.len);
            try out.appendSlice(c.arena, value.string);
            return value.string.len == 0;
        },
        .bytes => {
            const start = out.items.len;
            if (value != .string or !try c.putBase64(out, value.string))
                return c.fail("not bytes in base64", .{});
            const len = out.items.len - start;
            try c.putLength(out, start);
            return len == 0;
        },
    }
}

fn encodeNested(
    c: *Codec,
    out: *std.ArrayList(u8),
    field: *const Field,
    value: Value,
    depth: usize,
) EncodeError!bool {
    const start = out.items.len;
    try c.encodeMessage(out, field.type, value, depth + 1);
    if (field.type == .group)
        try c.putTag(out, field.number, .end)
    else
        try c.putLength(out, start);
    return false;
}

fn enumNumber(c: *Codec, e: *const Schema.Enum, value: Value) EncodeError!i32 {
    if (value == .string) {
        for (e.values) |named| if (std.mem.eql(u8, named.name, value.string)) return named.number;
        // `termancy`'s flags for them are of this kind, and so are others' numbers in quotes.
        if (integer(i32, value) == null) return c.fail("there is no such value: \"{s}\"", .{
            value.string,
        });
    }
    const number = integer(i32, value) orelse return c.fail("not one of the enum's values", .{});
    return number;
}

/// Appends the bytes of `string`, in either alphabet, with or without padding. Bits that are
/// left over do not matter, which `std.base64` would have be zero.
fn putBase64(c: *Codec, out: *std.ArrayList(u8), string: []const u8) Allocator.Error!bool {
    const bare = std.mem.trimEnd(u8, string, "=");
    if (string.len != bare.len and (string.len % 4 != 0 or string.len - bare.len > 2)) return false;
    if (bare.len % 4 == 1) return false;
    try out.ensureUnusedCapacity(c.arena, bare.len / 4 * 3 + 2);
    var bits: u32 = 0;
    var count: u5 = 0;
    for (bare) |char| {
        const six: u32 = switch (char) {
            'A'...'Z' => char - 'A',
            'a'...'z' => char - 'a' + 26,
            '0'...'9' => char - '0' + 52,
            '+', '-' => 62,
            '/', '_' => 63,
            else => return false,
        };
        bits = bits << 6 | six;
        count += 6;
        if (count < 8) continue;
        count -= 8;
        out.appendAssumeCapacity(@truncate(bits >> count));
    }
    return true;
}

/// The integer that `value` is, also in quotes or with an exponent, if it is one of `T`.
fn integer(comptime T: type, value: Value) ?T {
    const float_: f64 = switch (value) {
        .integer => |number| return std.math.cast(T, number),
        .float => |number| number,
        .string, .number_string => |digits| digits: {
            if (!isNumber(digits)) return null;
            // As exact as it is written; -0 is 0.
            if (std.mem.findAny(u8, digits, ".eE") == null) {
                const wide = std.fmt.parseInt(i65, digits, 10) catch return null;
                return std.math.cast(T, wide);
            }
            break :digits std.fmt.parseFloat(f64, digits) catch return null;
        },
        else => return null,
    };
    if (@trunc(float_) != float_ or @abs(float_) > 0x1p64) return null;
    return std.math.cast(T, @as(i66, @trunc(float_)));
}

fn float(comptime T: type, value: Value) ?T {
    const wide: f64 = switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .string, .number_string => |digits| {
            if (value == .string) {
                if (std.mem.eql(u8, digits, "NaN")) return std.math.nan(T);
                if (std.mem.eql(u8, digits, "Infinity")) return std.math.inf(T);
                if (std.mem.eql(u8, digits, "-Infinity")) return -std.math.inf(T);
            }
            if (!isNumber(digits)) return null;
            // Rounded once, not twice.
            const exact = std.fmt.parseFloat(T, digits) catch return null;
            return if (std.math.isFinite(exact)) exact else null;
        },
        else => return null,
    };
    const narrow: T = @floatCast(wide);
    return if (std.math.isFinite(narrow)) narrow else null;
}

/// Whether `digits` are a number as JSON writes one.
fn isNumber(digits: []const u8) bool {
    var rest = std.mem.cutPrefix(u8, digits, "-") orelse digits;
    const whole = countDigits(rest);
    if (whole == 0 or (whole > 1 and rest[0] == '0')) return false;
    rest = rest[whole..];
    if (rest.len > 0 and rest[0] == '.') {
        const part = countDigits(rest[1..]);
        if (part == 0) return false;
        rest = rest[1 + part ..];
    }
    if (rest.len > 0 and (rest[0] == 'e' or rest[0] == 'E')) {
        rest = rest[1..];
        if (rest.len > 0 and (rest[0] == '+' or rest[0] == '-')) rest = rest[1..];
        const part = countDigits(rest);
        if (part == 0) return false;
        rest = rest[part..];
    }
    return rest.len == 0;
}

fn countDigits(digits: []const u8) usize {
    return std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
}

fn encodeKnown(
    c: *Codec,
    out: *std.ArrayList(u8),
    which: Schema.Known,
    value: Value,
    depth: usize,
) EncodeError!void {
    switch (which) {
        .empty => {
            if (value != .object) return c.fail("not an object", .{});
            try c.encodeFields(out, &.{}, &value.object, "", depth);
        },
        .timestamp, .duration => {
            const time = (if (value != .string)
                null
            else if (which == .timestamp)
                known.parseTimestamp(value.string)
            else
                known.parseDuration(value.string)) orelse return c.fail("{s}", .{
                if (which == .timestamp)
                    "not a time such as 2026-01-31T10:00:00Z"
                else
                    "not a duration such as 1.5s",
            });
            for ([_]i64{ time.seconds, time.nanos }, 1..) |part, number| if (part != 0) {
                try c.putTag(out, @intCast(number), .varint);
                try c.putVarint(out, @bitCast(part));
            };
        },
        .field_mask => {
            if (value != .string) return c.fail("not a string", .{});
            if (value.string.len == 0) return;
            var paths = std.mem.splitScalar(u8, value.string, ',');
            while (paths.next()) |path| {
                const own = try known.snake(c.arena, path) orelse
                    return c.fail("not the path of a field: \"{s}\"", .{path});
                try c.putTag(out, 1, .len);
                try c.putVarint(out, own.len);
                try out.appendSlice(c.arena, own);
            }
        },
        .@"struct" => try c.encodeField(out, &.{
            .number = 1,
            .name = "",
            .type = .{ .known = .value },
            .kind = .map,
        }, value, depth),
        .list_value => try c.encodeField(out, &.{
            .number = 1,
            .name = "",
            .type = .{ .known = .value },
            .kind = .repeated,
        }, value, depth),
        .value => try c.encodeField(out, &value_fields[
            switch (value) {
                .null => 0,
                .integer, .float, .number_string => 1,
                .string => 2,
                .bool => 3,
                .object => 4,
                .array => 5,
            }
        ], value, depth),
        .null_value => unreachable, // no message
        .any => {
            if (value != .object) return c.fail("not an object", .{});
            if (value.object.count() == 0) return;
            const url = value.object.get("@type") orelse return c.fail("no \"@type\"", .{});
            if (url != .string) return c.fail("\"@type\" is not a string", .{});
            const of = c.typeOf(url.string) orelse
                return c.fail("a type that is not known here: \"{s}\"", .{url.string});
            var content: std.ArrayList(u8) = .empty;
            if (of == .message or (of == .known and of.known == .empty)) {
                const fields = if (of == .message) c.schema.messages[of.message].fields else &.{};
                try c.encodeFields(&content, fields, &value.object, "@type", depth + 1);
            } else {
                const inner = value.object.get("value") orelse return c.fail("no \"value\"", .{});
                if (value.object.count() > 2) return c.fail("more than \"value\"", .{});
                try c.encodeMessage(&content, of, inner, depth + 1);
            }
            for ([_][]const u8{ url.string, content.items }, 1..) |bytes, number| {
                try c.putTag(out, @intCast(number), .len);
                try c.putVarint(out, bytes.len);
                try out.appendSlice(c.arena, bytes);
            }
        },
    }
}

test {
    _ = @import("tests.zig");
}
