//! Asks an API that answers in pieces, as chat models do, and shows the answer's Markdown as
//! it arrives. It shows:
//!
//! - `sys.http.Client.events`: server-sent events over a POST, read one at a time, with the
//!   server's own words when it refuses;
//! - `term.markdown.Stream`: Markdown rendered from pieces cut anywhere;
//! - at a terminal, only the lines that changed are drawn again; into a pipe goes the finished
//!   answer.
//!
//! The API is made up, and so is its answer: `Demo`, on the loopback. `--debug-http` shows
//! what is sent and received.
//!
//!     zig build examples
//!     zig-out/bin/ask 'why is the sky blue?'

const std = @import("std");
const Io = std.Io;
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");
const term = @import("term");

const Args = struct { question: []const u8 };
const Flags = struct { debug_http: bool = false };

const root = cli.command(.{
    .name = "ask",
    .summary = "Ask a question, and read the answer as it is written",
    .args = cli.args(Args, field.Set(.{field.Spec(Args){ .fields = .{
        .question = .{ .help = "What to ask" },
    } }}), .{}),
    .flags = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
        .debug_http = .{ .help = "Show the requests and the answers, without their secrets" },
    } }}), .{}),
    .run = run,
});

fn run(ctx: *cli.Context, flags: Flags, args: Args) !void {
    var demo: Demo = undefined;
    try demo.start(ctx.io);
    defer demo.stop();
    var client: std.http.Client = .{ .allocator = ctx.gpa, .io = ctx.io };
    defer client.deinit();
    var api: sys.http.Client = .{
        .client = &client,
        .base_url = try demo.url(ctx.arena),
        .auth = &.{.{ .token = "example" }},
        .trace = if (flags.debug_http) .to(ctx.err) else null,
    };
    ask(ctx, &api, args.question) catch |err|
        return if (api.failure) |f| ctx.fail("{f}", .{f}) else err;
}

fn ask(ctx: *cli.Context, api: *sys.http.Client, question: []const u8) !void {
    var events = try api.events(ctx.arena, .{
        .method = .POST,
        .path = "/answers",
        .body = try .json(ctx.arena, .{ .question = question, .stream = true }),
    }, .{});
    defer events.deinit();
    const size = if (ctx.color == .none)
        null
    else
        term.Terminal.sizeOf(ctx.io, .stdout()) catch null;
    var answer: term.markdown.Stream = .init(ctx.gpa, .{
        .width = if (size) |s| @min(s.width, 100) else 80,
        .style = if (ctx.color == .none) .notty else .dark,
    });
    defer answer.deinit();
    var page: Page = .{
        .gpa = ctx.gpa,
        .out = ctx.out,
        .is_plain = ctx.color == .none,
        .rows = if (size) |s| s.height else 0,
    };
    defer page.shown.deinit(ctx.gpa);
    while (try events.next()) |event| {
        if (std.mem.eql(u8, event.name, "done")) break;
        const Piece = struct { text: []const u8 };
        const piece = try std.json.parseFromSlice(Piece, ctx.gpa, event.data, .{});
        defer piece.deinit();
        try answer.append(piece.value.text);
        if (size != null) try page.show(try answer.render());
    }
    answer.finish();
    try page.show(try answer.render());
}

/// Text that grows at the end of a terminal's scrollback.
const Page = struct {
    gpa: std.mem.Allocator,
    out: *Io.Writer,
    is_plain: bool,
    rows: usize,
    shown: std.ArrayList(u8) = .empty,

    /// Draws the lines of `text`, which ends in a line feed, from the first that is not as it
    /// was.
    // shortcut: a line that changes above the top of the screen stays as it was there (a
    // table taller than the terminal); a program that must have it right takes `tui`.
    fn show(p: *Page, text: []const u8) !void {
        const same = std.mem.findDiff(u8, p.shown.items, text) orelse return;
        const from = if (std.mem.findScalarLast(u8, text[0..same], '\n')) |end| end + 1 else 0;
        const up = std.mem.countScalar(u8, p.shown.items[from..], '\n');
        if (up > 0) {
            try term.ansi.cursorUp(p.out, @min(up, p.rows -| 1));
            try term.ansi.eraseScreen(p.out, .to_end);
        }
        const rest = text[from..];
        if (p.is_plain) try term.ansi.strip(p.out, rest) else try p.out.writeAll(rest);
        try p.out.flush();
        p.shown.clearRetainingCapacity();
        try p.shown.appendSlice(p.gpa, text);
    }
};

/// The API: one answer to every question, a few letters at a time.
const Demo = struct {
    io: Io,
    listener: Io.net.Server,
    serving: Io.Future(void),

    const text = @embedFile("answer.md");

    fn start(d: *Demo, io: Io) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        d.* = .{ .io = io, .listener = try address.listen(io, .{}), .serving = undefined };
        errdefer d.listener.deinit(io);
        d.serving = try io.concurrent(serve, .{d});
    }

    fn stop(d: *Demo) void {
        d.serving.cancel(d.io);
        d.listener.deinit(d.io);
    }

    fn url(d: *const Demo, arena: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "http://{f}/v1", .{d.listener.socket.address});
    }

    fn serve(d: *Demo) void {
        const stream = d.listener.accept(d.io) catch return;
        defer stream.close(d.io);
        d.answer(stream) catch {};
    }

    fn answer(d: *Demo, stream: Io.net.Stream) !void {
        var in: [4096]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(d.io, &in);
        var writer = stream.writer(d.io, &out);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        var buffer: [256]u8 = undefined;
        var body = try request.respondStreaming(&buffer, .{ .respond_options = .{
            .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
        } });
        var pieces = std.mem.window(u8, text, 7, 7);
        while (pieces.next()) |piece| {
            try body.writer.print("data: {f}\n\n", .{std.json.fmt(.{ .text = piece }, .{})});
            try body.flush();
            try d.io.sleep(.fromMilliseconds(5), .awake);
        }
        try body.writer.writeAll("event: done\ndata: {}\n\n");
        try body.end();
    }
};

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root };
    return app.run(init);
}

test "the whole answer goes into a pipe" {
    const app: cli.App = .{ .root = &root };
    const result = try cli.testing.run(app, &.{ "why?", "--debug-http" }, .{});
    defer result.deinit();
    try std.testing.expect(std.mem.startsWith(u8, result.out, "\n  ## Why the sky is blue\n"));
    try std.testing.expect(std.mem.endsWith(u8, result.out, "`red` is left.\n"));
    try std.testing.expect(std.mem.indexOf(u8, result.err, "> authorization: [REDACTED]") != null);
}

test "only what changed is drawn again" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var page: Page = .{ .gpa = gpa, .out = &out.writer, .is_plain = true, .rows = 24 };
    defer page.shown.deinit(gpa);
    try page.show("a\nb\n");
    try page.show("a\nbc\nd\n");
    try page.show("a\nbc\nd\n");
    try std.testing.expectEqualStrings("a\nb\n\x1b[1A\x1b[Jbc\nd\n", out.written());
}
