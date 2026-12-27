//! `sys/protobuf` - messages between protobuf's binary form and its JSON.
//!
//! | name | |
//! |---|---|
//! | `Codec` | `encode` and `decode`, between bytes and `std.json.Value` |
//! | `Schema` | what the messages are, as data |

const std = @import("std");

pub const Codec = @import("Codec.zig");
pub const Schema = @import("Schema.zig");

test {
    std.testing.refAllDecls(Codec);
    std.testing.refAllDecls(Schema);
    _ = @import("known.zig");
}
