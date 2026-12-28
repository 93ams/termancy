//! `app-name`: the entry point and the command tree. Without a subcommand it runs `App`.
//!
//! `termancy cli add <path...>` writes a command into `src/cmd/` and lists it at the
//! `termancy:subcommands` marker below.

const std = @import("std");
const cli = @import("cli");
const tui = @import("tui");
const App = @import("App.zig");

pub const version = "0.1.0";

pub const root = cli.command(.{
    .name = "app-name",
    .summary = "A terminal application built with termancy",
    .run = run,
    .subcommands = .{
        // termancy:subcommands
    },
});

fn run(ctx: *cli.Context) !void {
    var app: App = .{};
    const status = tui.run(ctx.gpa, ctx.io, &app, .{
        .environ = ctx.environ,
        .program = .{ .theme = .charm, .alt_screen = true },
    }) catch |err| switch (err) {
        error.NotATerminal => return ctx.fail("this needs a terminal", .{}),
        else => return err,
    };
    if (status != 0) return ctx.exit(status);
    if (app.chosen) |item| try ctx.out.print("one {s}, coming up\n", .{item});
}

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root, .version = version };
    return app.run(init);
}

test {
    _ = App;
    // termancy:tests
}
