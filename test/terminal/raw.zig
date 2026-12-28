//! Changes the terminal's settings each way `term` does, and puts them back: `terminal.zig`
//! runs it, linked with libc.

const std = @import("std");
const term = @import("term");

pub fn main(init: std.process.Init) !void {
    const input = std.Io.File.stdin();
    const echo = term.Terminal.echoOff(init.io, input) orelse return error.NoEcho;
    term.Terminal.echoRestore(init.io, input, echo);
    var buffer: [256]u8 = undefined;
    var terminal: term.Terminal = try .open(init.io, &buffer);
    defer terminal.close();
    try terminal.enterRaw();
    terminal.restore();
    try terminal.writer().writeAll("quiet, raw, and back\n");
    try terminal.writer().flush();
}
