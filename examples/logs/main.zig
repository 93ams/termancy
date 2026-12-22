//! A log file followed as it grows, in the `logview` component: each line colored by its
//! level (logfmt `level=`, JSON `"level"`, `[WARN]`, `ERROR:`), a typed filter (`/`), the
//! lowest level shown (v and V), following the tail until scrolled away from it (f, G),
//! and at most `--keep` lines kept. It shows:
//!
//! - `Cmd.stream` with `tui.sources.follow`: the file read as `tail -f` reads it, each line
//!   arriving as a message, given to the component, which owns it from then on;
//! - a component from the registry (`termancy tui add logview`) embedded in a model of
//!   your own, which forwards its messages, theme, and words to it.
//!
//!     zig build examples
//!     zig-out/bin/logs /var/log/app.log       # any file; lines already there too
//!     zig-out/bin/logs --demo                 # canned lines, a few a second

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("cli");
const field = @import("field");
const tui = @import("tui");
const LogView = @import("components").LogView;

/// The file `stream` follows: it cannot see the model, so it is here.
var followed: []const u8 = "";

const source = enum(u32) { file, demo };

pub const Logs = struct {
    log: LogView,
    demo: bool = false,

    pub const Message = union(enum) {
        /// One line, allocated with the program's allocator.
        line: []u8,
        failed: []const u8,
    };

    /// Frees a line the program never delivered.
    pub fn dropped(gpa: Allocator, msg: Message) void {
        switch (msg) {
            .line => |line| gpa.free(line),
            .failed => {},
        }
    }

    pub fn deinit(m: *Logs) void {
        m.log.deinit();
    }

    pub fn start(m: *Logs) tui.Cmd {
        const from: source = if (m.demo) .demo else .file;
        return .stream(@backingInt(from), 0);
    }

    pub fn useTheme(m: *Logs, theme: tui.Theme) void {
        m.log.useTheme(theme);
    }

    pub fn useMessages(m: *Logs, messages: *const tui.Messages) void {
        m.log.useMessages(messages);
    }

    pub fn update(m: *Logs, msg: tui.Message(Message)) tui.Cmd {
        switch (msg) {
            .app => |app| switch (app) {
                .line => |line| m.log.append(line),
                .failed => |name| {
                    const gpa = m.log.gpa;
                    const text = std.fmt.allocPrint(gpa, "ERROR: cannot follow it: {s}", .{name});
                    if (text) |line| m.log.append(line) else |_| {}
                },
            },
            else => return m.log.update(msg.base().?),
        }
        return .none;
    }

    pub fn view(m: *const Logs, w: *Io.Writer) Io.Writer.Error!void {
        try m.log.view(w);
    }

    pub fn stream(io: Io, gpa: Allocator, id: u32, _: u64, sink: tui.Sink(Message)) void {
        switch (@as(source, @fromBackingInt(@intCast(id)))) {
            .demo => demo(io, gpa, sink),
            .file => tui.sources.follow(Message, io, gpa, .cwd(), followed, .{
                .existing = true,
            }, sink, wrap) catch |err| switch (err) {
                error.Canceled => {},
                else => sink.send(.{ .failed = @errorName(err) }) catch {},
            },
        }
    }

    fn wrap(line: []u8) Message {
        return .{ .line = line };
    }
};

const demo_lines = [_][]const u8{
    "ts=09:00:01 level=info msg=\"server started\" port=8080",
    "ts=09:00:02 level=debug msg=\"cache warmed\" entries=1204",
    "{\"ts\":\"09:00:05\",\"level\":\"warn\",\"msg\":\"slow request\",\"ms\":912}",
    "[INFO] GET /health 200",
    "ERROR: database connection lost",
    "ts=09:00:09 level=info msg=\"reconnected\"",
};

fn demo(io: Io, gpa: Allocator, sink: tui.Sink(Logs.Message)) void {
    for (demo_lines) |text| {
        const line = gpa.dupe(u8, text) catch return;
        sink.send(.{ .line = line }) catch return gpa.free(line);
        io.sleep(.fromMilliseconds(200), .awake) catch return;
    }
}

const Flags = struct {
    demo: bool = false,
    keep: u32 = 10_000,
    snapshot: bool = false,
};
const flag_set = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .demo = .{ .help = "Show canned log lines instead of following a file" },
    .keep = .{ .help = "The most lines kept", .checks = &.{.min(1)} },
    .snapshot = .{ .help = "Print the first frame as text, and quit" },
} }}), .{});
const Args = struct { file: ?[]const u8 = null };

fn run(ctx: *cli.Context, flags: Flags, args: Args) !void {
    if (!flags.demo and args.file == null) return ctx.fail("name a file, or pass --demo", .{});
    followed = args.file orelse "";
    // Lines are allocated with the program's allocator and freed by the component.
    var logs: Logs = .{ .log = .init(ctx.gpa), .demo = flags.demo };
    logs.log.max_lines = flags.keep;
    defer logs.deinit();
    const status = try tui.run(ctx.gpa, ctx.io, &logs, .{
        .environ = ctx.environ,
        .program = .{ .alt_screen = true, .mouse = true },
        .snapshot = flags.snapshot,
        .snapshot_out = ctx.out,
        .snapshot_size = .{ .width = 60, .height = 4 },
    });
    if (status != 0) return ctx.exit(status);
}

pub const root = cli.command(.{
    .name = "logs",
    .summary = "Follow a log file, colored by level, with a filter",
    .flags = flag_set,
    .args = Args,
    .run = run,
});

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root };
    return app.run(init);
}

const testing = std.testing;

test "the demo's lines arrive, colored by level, and the view follows them" {
    var d: tui.testing.Driver(Logs) = try .init(testing.allocator, .{
        .log = .init(testing.allocator),
        .demo = true,
    }, .{ .program = .{ .size = .{ .width = 60, .height = 4 } } });
    defer d.deinit();
    try d.expectFrameContains("[INFO] GET /health 200\nERROR: database connection lost");
    try d.press("/");
    try d.typeText("health");
    try d.expectFrameContains("[INFO] GET /health 200\n\n\n/health");
}
