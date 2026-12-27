//! What `Codec` has to know of messages, as data that a generator writes from `.proto` files.

const std = @import("std");

const Schema = @This();

messages: []const Message = &.{},
enums: []const Enum = &.{},

pub const Message = struct {
    /// `shop.v1.Order`.
    name: []const u8,
    /// By their numbers, from the smallest; answers have them in this order.
    fields: []const Field = &.{},
};

pub const Field = struct {
    number: u29,
    /// `pageSize`, or what `json_name` says.
    name: []const u8,
    /// `page_size`, when it is another: JSON may have either.
    proto_name: []const u8 = "",
    type: Type,
    kind: Kind = .implicit,
    /// The keys' type, of a map's; `type` is the values'.
    key: Scalar = .string,
    /// Fields with the same number, other than 0, are of one oneof.
    oneof: u16 = 0,

    pub const Kind = enum {
        /// There or not, whatever its value: `optional`, messages, those of a oneof, and
        /// proto2's.
        explicit,
        /// Not there when it is zero or empty: proto3's without a label.
        implicit,
        repeated,
        /// `repeated`, all in one record.
        @"packed",
        map,
    };
};

pub const Type = union(enum) {
    scalar: Scalar,
    /// An index into `Schema.enums`.
    @"enum": u32,
    /// One into `Schema.messages`.
    message: u32,
    /// The same, between tags: proto2's `group`, and `DELIMITED` in editions.
    group: u32,
    /// `google.protobuf.Int32Value` and so on.
    wrapper: Scalar,
    known: Known,
};

pub const Scalar = enum {
    double,
    float,
    int32,
    int64,
    uint32,
    uint64,
    sint32,
    sint64,
    fixed32,
    fixed64,
    sfixed32,
    sfixed64,
    bool,
    string,
    bytes,
};

/// Messages of `google.protobuf` whose JSON is not an object of their fields, and `Empty` and
/// `NullValue`.
pub const Known = enum {
    any,
    duration,
    empty,
    field_mask,
    list_value,
    null_value,
    @"struct",
    timestamp,
    value,
};

pub const Enum = struct {
    values: []const Value,
    /// Proto2's: a number that is none of `values` counts as an unknown field.
    is_closed: bool = false,

    /// The first of several with one number is the one that is written.
    pub const Value = struct { name: []const u8, number: i32 };
};
