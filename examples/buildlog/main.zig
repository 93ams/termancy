//! A build's log streaming into the terminal's scrollback, under a live status line, the
//! way a build tool shows progress: no alternate screen, so every line of output (compiler
//! diagnostics included) stays in the scrollback after the program ends. It shows:
//!
//! - `Model.above`: lines printed once above the frame, which then scroll away with the
//!   terminal's own history while the frame (the status line) stays at the bottom;
//! - `Cmd.stream` with `tui.sources.process`: a command's standard output and error read
//!   concurrently with the program, each line arriving as a message through a `tui.Sink`;
//!   Ctrl-C cancels the stream, which kills the command;
//! - `Model.dropped`: lines that arrive after the program quit are freed there;
//! - `Cmd.every`: the elapsed time and the spinner, in step with the clock;
//! - `Model.progress`: busy on the terminal's taskbar or tab, then done or failed, where the
//!   terminal shows progress; `Cmd.notify` with `focus_events`: a desktop notification when
//!   the build ends while the terminal is not focused;
//! - the command's exit status as the program's.
//!
//!     zig build examples
//!     zig-out/bin/buildlog -- zig build test     # any command
//!     zig-out/bin/buildlog --demo                # canned compiler output

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("cli");
const field = @import("field");
const tui = @import("tui");

const red: tui.Style = .{ .fg = .red, .bold = true };
const yellow: tui.Style = .{ .fg = .yellow };
const green: tui.Style = .{ .fg = .green, .bold = true };
const muted: tui.Style = .{ .fg = .bright_black };
const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// The command `stream` runs: it cannot see the model, so it is here.
var command_argv: []const []const u8 = &.{};

const source = enum(u32) { command, demo };

pub const Build = struct {
    gpa: Allocator,
    /// Lines received and not printed yet; `above` prints and frees them.
    pending: std.ArrayList([]u8) = .empty,
    lines: usize = 0,
    warnings: usize = 0,
    errors: usize = 0,
    tenths: u64 = 0,
    exit: ?u8 = null,
    failure: ?[]const u8 = null,
    demo: bool = false,

    pub const Message = union(enum) {
        /// One line of output, allocated with the program's allocator.
        line: []u8,
        exit: u8,
        failed: []const u8,
    };

    /// Frees a message the program never delivered: lines sent after it quit.
    pub fn dropped(gpa: Allocator, msg: Message) void {
        switch (msg) {
            .line => |line| gpa.free(line),
            .exit, .failed => {},
        }
    }

    pub fn deinit(b: *Build) void {
        for (b.pending.items) |line| b.gpa.free(line);
        b.pending.deinit(b.gpa);
    }

    pub fn start(b: *Build) tui.Cmd {
        const from: source = if (b.demo) .demo else .command;
        return .batch(&.{ .stream(@backingInt(from), 0), .every(.fromMilliseconds(100), 0) });
    }

    pub fn update(b: *Build, msg: tui.Message(Message)) tui.Cmd {
        switch (msg) {
            .tick => if (b.exit == null) {
                b.tenths += 1;
                return .every(.fromMilliseconds(100), 0);
            },
            .app => |app| switch (app) {
                .line => |line| {
                    b.lines += 1;
                    if (std.mem.indexOf(u8, line, "error:") != null) b.errors += 1;
                    if (std.mem.indexOf(u8, line, "warning:") != null) b.warnings += 1;
                    b.pending.append(b.gpa, line) catch b.gpa.free(line);
                },
                .exit => |status| {
                    b.exit = status;
                    return .batch(&.{ .notify, .quit });
                },
                .failed => |name| {
                    b.failure = name;
                    b.exit = 127;
                    return .batch(&.{ .notify, .quit });
                },
            },
            else => {},
        }
        return .none;
    }

    pub fn above(b: *Build, w: *Io.Writer) Io.Writer.Error!void {
        defer b.pending.clearRetainingCapacity();
        for (b.pending.items) |line| {
            defer b.gpa.free(line);
            const style: ?tui.Style = if (std.mem.indexOf(u8, line, "error:") != null)
                red
            else if (std.mem.indexOf(u8, line, "warning:") != null)
                yellow
            else
                null;
            if (style) |s| try s.paint(w, line) else try w.writeAll(line);
            try w.writeByte('\n');
        }
    }

    /// Busy on the terminal's taskbar or tab until the command ends, then done or failed.
    pub fn progress(b: *const Build) tui.term.ansi.Progress {
        const status = b.exit orelse return .indeterminate;
        return if (status == 0) .{ .normal = 100 } else .{ .@"error" = 100 };
    }

    /// Shown when the build ends while the terminal is not focused.
    pub fn notification(b: *const Build) tui.Notification {
        const failed = b.exit != 0;
        return .{ .title = "buildlog", .body = if (failed) "build failed" else "build done" };
    }

    pub fn view(b: *const Build, w: *Io.Writer) Io.Writer.Error!void {
        const seconds = b.tenths / 10;
        const tenth = b.tenths % 10;
        if (b.failure) |name| {
            try red.paint(w, "✘ ");
            return w.print("could not run the command: {s}", .{name});
        }
        if (b.exit) |status| {
            if (status == 0) try green.paint(w, "✔ done") else try paintf(w, red, "✘ failed ({d})", .{status});
        } else {
            try w.print("{s} building", .{spinner[b.tenths % spinner.len]});
        }
        try paintf(w, muted, "  {d}.{d}s  {d} lines", .{ seconds, tenth, b.lines });
        if (b.warnings > 0) try paintf(w, yellow, "  {d} warnings", .{b.warnings});
        if (b.errors > 0) try paintf(w, red, "  {d} errors", .{b.errors});
    }

    pub fn stream(gpa: Allocator, io: Io, id: u32, _: u64, sink: tui.Sink(Message)) void {
        switch (@as(source, @fromBackingInt(@intCast(id)))) {
            .demo => demo(gpa, io, sink),
            .command => runCommand(gpa, io, sink) catch |err| switch (err) {
                error.Canceled => {},
                else => sink.send(.{ .failed = @errorName(err) }) catch {},
            },
        }
    }
};

/// `style.paint` with a format.
fn paintf(w: *Io.Writer, style: tui.Style, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
    var buffer: [128]u8 = undefined;
    try style.paint(w, std.fmt.bufPrint(&buffer, format, args) catch format);
}

const demo_lines = [_][]const u8{
    "Compiling src/main.zig",
    "src/parse.zig:41:9: warning: unused capture",
    "Compiling src/render.zig",
    "src/render.zig:118:20: error: expected type 'u32', found 'i64'",
    "    const width: u32 = offset - start;",
    "                       ~~~~~~~^~~~~~~",
};

fn demo(gpa: Allocator, io: Io, sink: tui.Sink(Build.Message)) void {
    for (demo_lines) |line| {
        sink.send(.{ .line = gpa.dupe(u8, line) catch return }) catch return;
        io.sleep(.fromMilliseconds(150), .awake) catch return;
    }
    sink.send(.{ .exit = 1 }) catch {};
}

fn runCommand(gpa: Allocator, io: Io, sink: tui.Sink(Build.Message)) !void {
    const options: std.process.SpawnOptions = .{ .argv = command_argv, .stdin = .ignore };
    try tui.sources.process(Build.Message, gpa, io, options, sink, fromOutput);
}

/// Both pipes' lines as lines, and the exit as its status (128 for a signal).
fn fromOutput(output: tui.sources.Output) Build.Message {
    return switch (output) {
        .stdout, .stderr => |line| .{ .line = line },
        .exit => |term| .{ .exit = switch (term) {
            .exited => |code| code,
            else => 128,
        } },
    };
}

const Flags = struct {
    demo: bool = false,
    snapshot: bool = false,
};
const flag_set = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .demo = .{ .help = "Show canned compiler output instead of running a command" },
    .snapshot = .{ .help = "Print the first frame as text, and quit" },
} }}), .{});
const Args = struct { command: []const []const u8 = &.{} };

fn run(ctx: *cli.Context, flags: Flags, args: Args) !void {
    if (!flags.demo and args.command.len == 0) return ctx.fail("name a command, or pass --demo", .{});
    command_argv = args.command;
    // Lines are allocated with the program's allocator (thread-safe, as streams need) and
    // freed by the model, so both use the same one.
    var build: Build = .{ .gpa = ctx.gpa, .demo = flags.demo };
    defer build.deinit();
    const status = try tui.run(ctx.gpa, ctx.io, &build, .{
        .environ = ctx.environ,
        // To know whether the user looked away when the build ended (`notification`).
        .program = .{ .focus_events = true },
        .snapshot = flags.snapshot,
        .snapshot_out = ctx.out,
    });
    if (status != 0) return ctx.exit(status);
    if (build.exit) |code| if (code != 0) return ctx.exit(code);
}

pub const root = cli.command(.{
    .name = "buildlog",
    .summary = "Run a command, its output scrolling above a live status line",
    .flags = flag_set,
    .args = Args,
    .run = run,
});

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root };
    return app.run(init);
}

const testing = std.testing;

test "lines stay in the scrollback above the status line, which shows the result" {
    var d: tui.testing.Driver(Build) = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .demo = true,
    }, .{ .before = "$ buildlog --demo\r\n", .program = .{ .size = .{ .width = 70, .height = 10 } } });
    defer d.deinit();
    try testing.expectEqual(1, d.model().exit);
    try testing.expectEqual(tui.term.ansi.Progress{ .@"error" = 100 }, d.model().progress());
    try d.expectScreen(
        \\$ buildlog --demo
        \\Compiling src/main.zig
        \\src/parse.zig:41:9: warning: unused capture
        \\Compiling src/render.zig
        \\src/render.zig:118:20: error: expected type 'u32', found 'i64'
        \\    const width: u32 = offset - start;
        \\                       ~~~~~~~^~~~~~~
        \\✘ failed (1)  0.0s  6 lines  1 warnings  1 errors
    );
}
