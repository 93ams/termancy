//! The code of docs/field.md that is a file of its own, which `check.zig` compares with it.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");

const Listener = struct { host: []const u8 = "0.0.0.0", port: u16 = 8080 };

fn notReserved(port: u16, w: *std.Io.Writer) !void {
    if (port == 6000) return field.fail(w, "is reserved for X11", .{});
}

const listener: field.Spec(Listener) = .{ .fields = .{
    .host = .{ .help = "Address to bind" },
    .port = .{ .help = "Port to listen on", .checks = &.{ .min(1), .from(notReserved) } },
} };

const Tls = struct { cert: []const u8 = "" };
const tls: field.Spec(Tls) = .{};
const App = struct { listener: Listener = .{}, tls: Tls = .{} };
const app: field.Spec(App) = .{};
const net = struct {
    pub const specs = .{ listener, tls }; // net.zig
};
const Specs = field.Set(.{app} ++ net.specs); // main.zig
/// They go together.
pub const flags = cli.flags(App, Specs, .{});

test {
    std.testing.refAllDecls(@This());
}
