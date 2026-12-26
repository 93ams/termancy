//! The Model Context Protocol: a client of its servers, and the transport over HTTP for the
//! tools an app serves (`cli.mcp` has those).

const std = @import("std");

pub const Server = @import("Server.zig");
pub const Client = @import("Client.zig");

test {
    std.testing.refAllDecls(Server);
    std.testing.refAllDecls(Client);
}
