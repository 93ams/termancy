//! The Model Context Protocol over a network: the transport for tools an app serves
//! (`cli.mcp` has the tools).

const std = @import("std");

pub const Server = @import("Server.zig");

test {
    std.testing.refAllDecls(Server);
}
