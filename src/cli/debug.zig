//! `cli.debug.command`: a report on the app and where it runs, in Markdown, for a user to
//! paste into an issue: the version, the operating system, the terminal and what `cli`
//! detected it can do, the app's environment variables, and sections of the app's own
//! (its configuration, with where each value came from, through `cfg`).
//!
//! ```zig
//! const root = cli.command(.{ .name = "app", .subcommands = .{ ..., cli.debug.command } });
//! ```
//!
//! `commandWith(.{ .sections = &.{.{ .title = "Configuration", .write = writeConfig }} })`
//! adds sections: `writeConfig` might call `cfg.Config.writeExplained`. The command is data,
//! so a copy can be renamed or hidden (`__debug`). The report is in English whatever the
//! locale, for the maintainers who read it.
//!
//! What it shows of the environment: the variables the tree's flags read, and those
//! starting with the app's name in SCREAMING_SNAKE (`APP_`), sorted. A value is shown only
//! for a variable a flag that is not `.secret` reads; of the others only the name, since
//! the report is meant to be posted where anyone may read it.

const std = @import("std");
const builtin = @import("builtin");
const term = @import("term");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Command = @import("Command.zig");
const Flag = @import("Flag.zig");
const Context = @import("Context.zig");
const spec = @import("spec.zig");
const terminal = @import("terminal.zig");

/// A part of the report the app writes.
pub const Section = struct {
    /// Its heading.
    title: []const u8,
    /// Writes its body, Markdown, to `w`.
    write: *const fn (ctx: *Context, w: *Io.Writer) anyerror!void,
};

/// What `commandWith` adds to the report.
pub const Options = struct {
    /// Written after the built-in parts, in order.
    sections: []const Section = &.{},
};

/// `debug-info`, writing the built-in parts of the report.
pub const command = commandWith(.{});

/// `debug-info`, writing the built-in parts of the report and then `options.sections`.
pub fn commandWith(comptime options: Options) Command {
    return spec.command(.{
        .name = "debug-info",
        .summary = "Print details to paste into a bug report",
        .description =
        \\Print the version, the operating system, the terminal and what it can do, and the
        \\app's environment variables, as Markdown to paste into an issue. Secrets are left
        \\out: only the names of variables a secret flag reads, or no flag reads, are shown.
        ,
        .run = struct {
            fn run(ctx: *Context) !void {
                try write(ctx, ctx.out, options);
            }
        }.run,
    });
}

/// Writes the report to `w`.
pub fn write(ctx: *Context, w: *Io.Writer, options: Options) !void {
    try w.print("### {s} {s}\n\n", .{ ctx.app_name, ctx.version orelse "(no version)" });
    try w.print("- os: {t} {t}", .{ builtin.os.tag, builtin.cpu.arch });
    if (comptime builtin.os.tag == .linux) {
        const uts = std.posix.uname();
        try w.print(" ({s})", .{std.mem.sliceTo(&uts.release, 0)});
    }
    try w.print("\n- build: {t}, zig {s}\n", .{ builtin.mode, builtin.zig_version_string });
    try w.print("- terminal: {s}", .{ctx.environ.get("TERM") orelse "(TERM unset)"});
    for ([_][]const u8{ "TERM_PROGRAM", "COLORTERM", "WT_SESSION", "TMUX" }) |name| {
        if (ctx.environ.get(name)) |value| {
            const shown = if (std.mem.eql(u8, name, "TERM_PROGRAM") or
                std.mem.eql(u8, name, "COLORTERM")) value else "set";
            try w.print(", {s}={s}", .{ name, shown });
        }
    }
    try w.writeByte('\n');
    const streams = [_]struct { []const u8, Io.File }{
        .{ "stdin", .stdin() },
        .{ "stdout", .stdout() },
        .{ "stderr", .stderr() },
    };
    for (streams) |stream| {
        const tty = stream[1].isTty(ctx.io) catch false;
        try w.print("- {s}: ", .{stream[0]});
        if (!tty) {
            try w.writeAll("not a terminal\n");
            continue;
        }
        try w.writeAll("terminal");
        if (terminal.width(ctx.io, stream[1])) |columns| {
            try w.print(" {d}x{d}", .{ columns, terminal.height(ctx.io, stream[1]) orelse 0 });
        }
        if (stream[1].handle == Io.File.stdin().handle) {
            try w.writeByte('\n');
            continue;
        }
        const cap = term.capability.detect(ctx.environ, .{ .is_tty = true });
        try w.print(", color {t}", .{cap.color});
        inline for (.{ "escapes", "reflows", "progress", "notifications" }) |name| {
            if (@field(cap, name)) try w.print(", {s}", .{name});
        }
        try w.writeByte('\n');
    }
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG", "NO_COLOR", "CI" }) |name| {
        if (ctx.environ.get(name)) |value| try w.print("- {s}: {s}\n", .{ name, value });
    }
    try writeEnvironment(ctx, w);
    for (options.sections) |section| {
        try w.print("\n#### {s}\n\n", .{section.title});
        section.write(ctx, w) catch |err| try w.print("({s})\n", .{@errorName(err)});
    }
}

/// A variable the report mentions, and whether its value may be shown.
const Variable = struct { name: []const u8, shown: bool };

fn writeEnvironment(ctx: *Context, w: *Io.Writer) !void {
    var found: std.ArrayList(Variable) = .empty;
    try collect(ctx.arena, &found, ctx.path[0]);
    var prefix: std.ArrayList(u8) = .empty;
    for (ctx.app_name) |c| {
        try prefix.append(ctx.arena, if (c == '-') '_' else std.ascii.toUpper(c));
    }
    try prefix.append(ctx.arena, '_');
    for (ctx.environ.keys()) |name| {
        if (!std.mem.startsWith(u8, name, prefix.items)) continue;
        try add(ctx.arena, &found, .{ .name = name, .shown = false });
    }
    std.mem.sort(Variable, found.items, {}, struct {
        fn less(_: void, a: Variable, b: Variable) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    var any = false;
    for (found.items) |variable| {
        const value = ctx.environ.get(variable.name) orelse continue;
        if (!any) try w.writeAll("\n#### Environment\n\n");
        any = true;
        if (variable.shown) {
            try w.print("- `{s}={s}`\n", .{ variable.name, value });
        } else try w.print("- `{s}` (set, value not shown)\n", .{variable.name});
    }
}

/// The variables the flags of `cmd` and its subcommands read.
fn collect(arena: Allocator, found: *std.ArrayList(Variable), cmd: *const Command) !void {
    for ([_][]const Flag{ cmd.flags, cmd.persistent_flags }) |flags| for (flags) |flag| {
        const name = flag.env orelse continue;
        try add(arena, found, .{ .name = name, .shown = !flag.secret });
    };
    for (cmd.subcommands) |*sub| try collect(arena, found, sub);
}

/// Adds `variable` once; a secret flag reading it hides it, whatever else reads it.
fn add(arena: Allocator, found: *std.ArrayList(Variable), variable: Variable) !void {
    for (found.items) |*seen| if (std.mem.eql(u8, seen.name, variable.name)) {
        seen.shown = seen.shown and variable.shown;
        return;
    };
    try found.append(arena, variable);
}

const testing = std.testing;
const App = @import("App.zig");
const cli_testing = @import("testing.zig");

const Flags = struct { port: u16 = 80, token: []const u8 = "" };
const field = @import("field");
const Specs = field.Set(.{field.Spec(Flags){ .fields = .{ .token = .{ .secret = true } } }});

fn writeConfig(_: *Context, w: *Io.Writer) !void {
    try w.writeAll("port = 9  # file (app.toml)\n");
}

const debug_root = spec.command(.{
    .name = "my-app",
    .subcommands = .{
        spec.command(.{
            .name = "serve",
            .flags = @import("sets.zig").flags(Flags, Specs, .{ .fields = .{
                .port = .{ .env = "PORT" },
                .token = .{ .env = "MY_APP_TOKEN" },
            } }),
            .run = struct {
                fn run(_: *Context, _: Flags) !void {}
            }.run,
        }),
        commandWith(.{ .sections = &.{.{ .title = "Configuration", .write = writeConfig }} }),
    },
});

test "the report: version, system, terminal, variables without secrets, the app's sections" {
    const app: App = .{ .root = &debug_root, .version = "1.2.3" };
    const result = try cli_testing.run(app, &.{"debug-info"}, .{ .env = &.{
        .{ "TERM", "xterm-256color" },
        .{ "PORT", "8080" },
        .{ "MY_APP_TOKEN", "hunter2" },
        .{ "MY_APP_OTHER", "also-private" },
        .{ "LANG", "pt_BR.UTF-8" },
        .{ "HOME", "/home/ada" },
    } });
    defer result.deinit();
    try testing.expectEqual(0, result.status);
    const out = result.out;
    try testing.expect(std.mem.startsWith(u8, out, "### my-app 1.2.3\n\n- os: "));
    try testing.expect(std.mem.indexOf(u8, out, "- terminal: xterm-256color\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "- LANG: pt_BR.UTF-8\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\n#### Environment\n\n" ++
        "- `MY_APP_OTHER` (set, value not shown)\n" ++
        "- `MY_APP_TOKEN` (set, value not shown)\n" ++
        "- `PORT=8080`\n") != null);
    try testing.expect(std.mem.endsWith(
        u8,
        out,
        "\n#### Configuration\n\nport = 9  # file (app.toml)\n",
    ));
    try testing.expect(std.mem.indexOf(u8, out, "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, out, "also-private") == null);
    try testing.expect(std.mem.indexOf(u8, out, "/home/ada") == null);
}
