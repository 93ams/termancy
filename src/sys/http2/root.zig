//! `sys/http2` - the client's side of HTTP/2 (RFC 9113), as much of it as gRPC needs: streams
//! over one connection, flow control both ways, and trailers. No push, and no priorities.
//!
//! | name | |
//! |---|---|
//! | `Connection` | streams for any number of tasks, over a socket or TLS |
//! | `Session` | the protocol alone, without I/O |
//! | `hpack` | the compression of headers (RFC 7541) |
//! | `Transport` | what a connection runs over |

const std = @import("std");

pub const Connection = @import("Connection.zig");
pub const Session = @import("Session.zig");
pub const Transport = @import("Transport.zig");
pub const hpack = @import("hpack.zig");

test {
    std.testing.refAllDecls(Connection);
    std.testing.refAllDecls(Session);
    std.testing.refAllDecls(Transport);
    std.testing.refAllDecls(hpack);
    _ = @import("tests.zig");
}
