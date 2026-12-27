//! `sys/grpc` - a client for programs that are front ends to a gRPC service.
//!
//! | name | |
//! |---|---|
//! | `Client` | unary and streaming calls: credentials, deadlines, retries, metadata |
//! | `Channel` | the connection that all calls share |
//! | `Code`, `Failure` | how a call ended, and why |
//! | `gzip` | compressed messages, for a `Client` that names it |
//! | `metadata` | the bytes of `-bin` metadata |

const std = @import("std");

pub const Client = @import("Client.zig");
pub const Channel = @import("Channel.zig");
pub const metadata = @import("metadata.zig");
const status = @import("status.zig");
pub const Code = status.Code;
pub const Failure = status.Failure;
const compression = @import("compression.zig");
pub const Compression = compression.Compression;
pub const gzip = compression.gzip;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Client);
    std.testing.refAllDecls(Channel);
    std.testing.refAllDecls(metadata);
    std.testing.refAllDecls(status);
    std.testing.refAllDecls(compression);
    _ = @import("tests.zig");
}
