//! Makes a `sys.protobuf.Schema` of the messages that methods take and give, and of all that
//! those are made of: what native gRPC needs beyond a `Model`, whose messages are JSON.
//! https://protobuf.dev/programming-guides/encoding/ and /editions/features/

const std = @import("std");
const sys = @import("sys");
const emit = @import("emit.zig");
const proto = @import("proto.zig");
const services = @import("services.zig");
const Schema = sys.protobuf.Schema;
const Reader = services.Reader;
const Error = services.Error;
const eql = services.eql;

pub const Builder = struct {
    r: *Reader,
    messages: std.StringArrayHashMapUnmanaged(Schema.Message) = .empty,
    enums: std.StringArrayHashMapUnmanaged(Schema.Enum) = .empty,

    /// The full name of the message `name`, which the schema then has, or null when it is in
    /// none of the files.
    pub fn add(b: *Builder, scope: []const u8, name: []const u8) Error!?[]const u8 {
        const full = try b.r.fullName(scope, name);
        return if (try b.typeOf(full) == null) null else full;
    }

    pub fn schema(b: *const Builder) Schema {
        return .{ .messages = b.messages.values(), .enums = b.enums.values() };
    }

    /// Of a field that is no group.
    fn typeOf(b: *Builder, full: []const u8) Error!?Schema.Type {
        if (sys.protobuf.Codec.knownType(full)) |known| return known;
        const found = b.r.symbols.get(full) orelse return null;
        return switch (found.symbol) {
            .message => |message| .{ .message = try b.messageIndex(found.file, message) },
            .@"enum" => |e| .{ .@"enum" = try b.enumeration(found.file, e) },
        };
    }

    fn enumeration(b: *Builder, file: *const proto.File, e: *const proto.Enum) Error!u32 {
        const entry = try b.enums.getOrPut(b.r.arena, e.full_name);
        if (!entry.found_existing) {
            const values = try b.r.arena.alloc(Schema.Enum.Value, e.values.len);
            for (e.values, values) |from, *to| to.* = .{ .name = from.name, .number = from.number };
            const kind = b.feature(file, e.full_name, e.options, "enum_type");
            entry.value_ptr.* = .{ .values = values, .is_closed = switch (file.syntax) {
                .proto2 => true,
                .proto3 => false,
                .editions => eql(kind, "CLOSED"),
            } };
        }
        return @intCast(entry.index);
    }

    fn messageIndex(b: *Builder, file: *const proto.File, m: *const proto.Message) Error!u32 {
        const arena = b.r.arena;
        const entry = try b.messages.getOrPut(arena, m.full_name);
        const index = entry.index;
        if (entry.found_existing) return @intCast(index);
        // It may be part of itself.
        entry.value_ptr.* = .{ .name = m.full_name };
        var fields: std.ArrayList(Schema.Field) = .empty;
        var oneofs: std.ArrayList([]const u8) = .empty;
        next: for (m.fields) |*f| {
            for (fields.items) |other| if (eql(other.name, f.json_name) or
                other.number == f.number) continue :next;
            if (f.number < 1 or f.number > std.math.maxInt(u29)) {
                try b.r.m.note(m.full_name, "{s} has a number that no field can", .{f.name});
                continue;
            }
            var out = try b.field(file, m, f) orelse {
                try b.r.m.note(m.full_name, "{s} is left out: {s}", .{
                    f.name,
                    if (f.map_key == null) "no file has its type" else "no map can have such types",
                });
                continue;
            };
            if (f.oneof) |name| {
                out.oneof = for (oneofs.items, 1..) |other, i| {
                    if (eql(other, name)) break @intCast(i);
                } else new: {
                    try oneofs.append(arena, name);
                    break :new @intCast(oneofs.items.len);
                };
            }
            try fields.append(arena, out);
        }
        std.mem.sort(Schema.Field, fields.items, {}, isBefore);
        b.messages.values()[index].fields = fields.items;
        return @intCast(index);
    }

    fn isBefore(_: void, a: Schema.Field, b: Schema.Field) bool {
        return a.number < b.number;
    }

    fn field(
        b: *Builder,
        file: *const proto.File,
        m: *const proto.Message,
        f: *const proto.Field,
    ) Error!?Schema.Field {
        var out: Schema.Field = .{
            .number = @intCast(f.number),
            .name = f.json_name,
            .proto_name = if (eql(f.name, f.json_name)) "" else f.name,
            .type = switch (f.type) {
                .scalar => |scalar| .{ .scalar = switch (scalar) {
                    inline else => |tag| @field(Schema.Scalar, @tagName(tag)),
                } },
                .named => |name| try b.typeOf(try b.r.fullName(m.full_name, name)) orelse
                    return null,
            },
        };
        const is_editions = file.syntax == .editions;
        if (f.map_key) |key| {
            out.kind = .map;
            // The parser takes any type there; protobuf only these.
            out.key = if (key == .scalar) switch (key.scalar) {
                .double, .float, .bytes => return null,
                inline else => |tag| @field(Schema.Scalar, @tagName(tag)),
            } else return null;
            return out;
        }
        if (out.type == .message) {
            const index = out.type.message;
            const encoding = b.feature(file, m.full_name, f.options, "message_encoding");
            if (f.is_group or is_editions and eql(encoding, "DELIMITED"))
                out.type = .{ .group = index };
        }
        if (f.label == .repeated) {
            const can_pack = switch (out.type) {
                .scalar => |scalar| scalar != .string and scalar != .bytes,
                .@"enum" => true,
                .known => |known| known == .null_value,
                else => false,
            };
            const said = proto.option(f.options, "packed");
            const is_packed = if (is_editions)
                !eql(
                    b.feature(file, m.full_name, f.options, "repeated_field_encoding"),
                    "EXPANDED",
                )
            else if (said) |value|
                value == .word and eql(value.word, "true")
            else
                file.syntax == .proto3;
            out.kind = if (can_pack and is_packed) .@"packed" else .repeated;
            return out;
        }
        const has_zero = switch (out.type) {
            .scalar, .@"enum" => true,
            .known => |known| known == .null_value,
            else => false,
        };
        const is_implicit = f.label == .none and f.oneof == null and has_zero and
            switch (file.syntax) {
                .proto2 => false,
                .proto3 => true,
                .editions => eql(
                    b.feature(file, m.full_name, f.options, "field_presence"),
                    "IMPLICIT",
                ),
            };
        out.kind = if (is_implicit) .implicit else .explicit;
        return out;
    }

    /// What `features.<name>` is for something with `own` options in `scope`: the innermost of
    /// itself, the messages it is in, and the file that says; empty when none does.
    fn feature(
        b: *const Builder,
        file: *const proto.File,
        scope: []const u8,
        own: []const proto.Option,
        name: []const u8,
    ) []const u8 {
        if (valueOf(own, name)) |value| return value;
        var outer = scope;
        while (true) {
            if (b.r.symbols.get(outer)) |found| if (found.symbol == .message)
                if (valueOf(found.symbol.message.options, name)) |value| return value;
            outer = outer[0 .. std.mem.findScalarLast(u8, outer, '.') orelse break];
        }
        return valueOf(file.options, name) orelse "";
    }

    /// `features.name = X`, or `features = { name: X }`.
    fn valueOf(options: []const proto.Option, name: []const u8) ?[]const u8 {
        var i = options.len;
        while (i > 0) {
            i -= 1;
            const o = options[i];
            if (std.mem.startsWith(u8, o.name, "features.") and eql(o.name[9..], name))
                return if (o.value == .word) o.value.word else null;
            if (eql(o.name, "features") and o.value == .message)
                if (proto.option(o.value.message, name)) |value|
                    return if (value == .word) value.word else null;
        }
        return null;
    }
};

test Builder {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const S = Schema;
    const m = try services.modelOf(arena,
        \\edition = "2023";
        \\package a;
        \\import "b.proto";
        \\option features.field_presence = IMPLICIT;
        \\service S { rpc X(M) returns (stream b.Old); }
        \\message M {
        \\  option features.repeated_field_encoding = EXPANDED;
        \\  string page_size = 2;
        \\  int32 kept = 1 [features.field_presence = EXPLICIT];
        \\  repeated int32 loose = 3;
        \\  repeated int32 tight = 4 [features = { repeated_field_encoding: PACKED }];
        \\  M self = 5 [features.message_encoding = DELIMITED];
        \\  oneof o { bool x = 6; google.protobuf.Int64Value y = 7; }
        \\  map<int32, E> by = 8;
        \\  gone.Type gone = 9;
        \\  map<bytes, bool> wrong = 11;
        \\  message In { repeated E deep = 1; }
        \\  In in = 10;
        \\  enum E { option features.enum_type = CLOSED; A = 0; }
        \\}
    ,
        \\syntax = "proto2";
        \\package b;
        \\message Old {
        \\  optional group G = 1 { required int32 n = 1; }
        \\  repeated int32 loose = 2;
        \\  repeated fixed32 tight = 3 [packed = true];
        \\}
    , .grpc);
    try std.testing.expectEqualDeep(S{
        .messages = &.{
            .{ .name = "a.M", .fields = &.{
                .{ .number = 1, .name = "kept", .type = .{ .scalar = .int32 }, .kind = .explicit },
                .{
                    .number = 2,
                    .name = "pageSize",
                    .proto_name = "page_size",
                    .type = .{ .scalar = .string },
                },
                .{ .number = 3, .name = "loose", .type = .{ .scalar = .int32 }, .kind = .repeated },
                .{
                    .number = 4,
                    .name = "tight",
                    .type = .{ .scalar = .int32 },
                    .kind = .@"packed",
                },
                .{ .number = 5, .name = "self", .type = .{ .group = 0 }, .kind = .explicit },
                .{
                    .number = 6,
                    .name = "x",
                    .type = .{ .scalar = .bool },
                    .kind = .explicit,
                    .oneof = 1,
                },
                .{
                    .number = 7,
                    .name = "y",
                    .type = .{ .wrapper = .int64 },
                    .kind = .explicit,
                    .oneof = 1,
                },
                .{
                    .number = 8,
                    .name = "by",
                    .type = .{ .@"enum" = 0 },
                    .kind = .map,
                    .key = .int32,
                },
                .{ .number = 10, .name = "in", .type = .{ .message = 1 }, .kind = .explicit },
            } },
            .{ .name = "a.M.In", .fields = &.{
                .{ .number = 1, .name = "deep", .type = .{ .@"enum" = 0 }, .kind = .repeated },
            } },
            .{ .name = "b.Old", .fields = &.{
                .{ .number = 1, .name = "g", .type = .{ .group = 3 }, .kind = .explicit },
                .{ .number = 2, .name = "loose", .type = .{ .scalar = .int32 }, .kind = .repeated },
                .{
                    .number = 3,
                    .name = "tight",
                    .type = .{ .scalar = .fixed32 },
                    .kind = .@"packed",
                },
            } },
            .{ .name = "b.Old.G", .fields = &.{
                .{ .number = 1, .name = "n", .type = .{ .scalar = .int32 }, .kind = .explicit },
            } },
        },
        .enums = &.{.{ .values = &.{.{ .name = "A", .number = 0 }}, .is_closed = true }},
    }, m.schema.?);
    const text = try emit.checked(arena, &m);
    try std.testing.expect(std.mem.find(u8, text[0], ".server_streaming = true") != null);
}
