//! A panic handler for a `cli` app: it puts the terminal back, writes a crash report to a
//! file in the app's state directory, prints where the report is (and where to file an
//! issue), and exits with status 70 (`EX_SOFTWARE`).
//!
//! ```zig
//! pub const panic = cli.crash.handler(.{ .issues_url = "https://example.com/app/issues" });
//! ```
//!
//! The report holds the app's name and version, the operating system, the command line
//! with every value of a `.secret` flag replaced by `<redacted>`, the panic message, and
//! the stack trace. It goes to `<state>/crash-<unix seconds>.txt`, the state directory
//! being `$XDG_STATE_HOME/<app>` and its counterparts (see `dirs.zig`); where none can be
//! found or written, the report goes to standard error instead.
//!
//! The runner fills in what the handler reports once the command line is parsed, before
//! the handlers run, and only in a program whose root declares `panic`; a panic before
//! then (or outside a command) is reported without the command line. Compare
//! `sys.crash`, which writes a JSON report that leaves the command line out altogether.

const std = @import("std");
const builtin = @import("builtin");
const term = @import("term");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Context = @import("Context.zig");
const Flag = @import("Flag.zig");
const dirs = @import("dirs.zig");
const Messages = @import("Messages.zig");

/// What the handler adds to its report.
pub const Options = struct {
    /// Where to report a crash; printed after the report's path when set.
    issues_url: ?[]const u8 = null,
};

/// The exit status after a crash: `EX_SOFTWARE` from `sysexits.h`.
pub const exit_status: u8 = 70;

/// Whether the runner records `State`: the root declares a panic handler, and there is a
/// file system to write a report to.
pub const wanted = @hasDecl(@import("root"), "panic") and
    builtin.os.tag != .freestanding and builtin.os.tag != .other;

/// What the running command tells the handler. Internal.
pub const State = struct {
    name: []const u8,
    version: ?[]const u8,
    /// The command line, a word per element, secrets redacted.
    args: []const []const u8,
    /// Where reports go; null when the state directory cannot be found.
    dir: ?[]const u8,
    /// What the handler says, in the user's language.
    messages: *const Messages,
};

/// The running command's state, or null outside a command. Read only by the handler.
pub var state: ?State = null;

/// Records `ctx`'s command line (`args`) for the handler, and returns what it replaced, for
/// `forget`. Internal: the runner calls it.
pub fn remember(ctx: *Context, args: []const []const u8) Allocator.Error!?State {
    const previous = state;
    const secrets = try ctx.secretValues();
    const redacted = try ctx.arena.alloc([]const u8, args.len);
    for (redacted, args) |*out, arg| out.* = try redact(ctx.arena, arg, secrets);
    state = .{
        .name = ctx.app_name,
        .version = ctx.version,
        .args = redacted,
        .dir = dirs.of(ctx.arena, ctx.environ, builtin.os.tag, .state, ctx.app_name) catch null,
        .messages = ctx.messages,
    };
    return previous;
}

/// Puts back the state `remember` replaced. Internal.
pub fn forget(previous: ?State) void {
    state = previous;
}

/// `arg` with every secret in it replaced by `<redacted>`.
fn redact(
    arena: Allocator,
    arg: []const u8,
    secrets: []const []const u8,
) Allocator.Error![]const u8 {
    var text = arg;
    for (secrets) |secret| {
        if (std.mem.indexOf(u8, text, secret) == null) continue;
        text = try std.mem.replaceOwned(u8, arena, text, secret, Flag.redacted);
    }
    return text;
}

/// The panic namespace to declare as `pub const panic` in the root source file.
pub fn handler(comptime options: Options) type {
    return std.debug.FullPanic(struct {
        fn call(message: []const u8, first_trace_addr: ?usize) noreturn {
            @branchHint(.cold);
            report(options, message, first_trace_addr orelse @returnAddress());
        }
    }.call);
}

var entered: std.atomic.Value(bool) = .init(false);

fn report(options: Options, message: []const u8, trace_from: usize) noreturn {
    // A panic while reporting one, or in another thread meanwhile: no second report.
    if (entered.swap(true, .acq_rel)) std.process.abort();
    term.Terminal.restoreOnPanic();
    term.live.restoreOnPanic();
    const io = std.Options.debug_io;
    _ = io.swapCancelProtection(.blocked);
    var err_buffer: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&err_buffer);
    const err = &stderr.file_writer.interface;
    const name = if (state) |s| s.name else "the program";
    const m = if (state) |s| s.messages else &Messages.english;

    var path_buffer: [1024]u8 = undefined;
    if (writeFile(io, &path_buffer, message, trace_from)) |path| {
        say(err, m.crashed, &.{ name, message });
        say(err, m.crash_report, &.{path});
    } else {
        say(err, m.crash_no_report, &.{name});
        writeReport(.{ .writer = err, .mode = .no_color }, message, trace_from) catch {};
    }
    if (options.issues_url) |url| say(err, m.crash_issues, &.{url});
    err.flush() catch {};
    std.process.exit(exit_status);
}

/// Writes `template` with `args` and a line break, as far as it can.
fn say(w: *Io.Writer, template: []const u8, args: []const []const u8) void {
    Messages.render(w, template, args) catch return;
    w.writeByte('\n') catch {};
}

/// Writes the report to `<dir>/crash-<seconds>.txt`, or `crash-<seconds>-2.txt` and so on
/// after another in the same second; its path in `buffer`, null when it could not be written.
fn writeFile(io: Io, buffer: []u8, message: []const u8, trace_from: usize) ?[]const u8 {
    const s = state orelse return null;
    const dir = s.dir orelse return null;
    const seconds = Io.Clock.real.now(io).toSeconds();
    const sep = if (builtin.os.tag == .windows) "\\" else "/";
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return null;
    var n: usize = 1;
    var path: []const u8 = undefined;
    const file = while (true) : (n += 1) {
        path = (if (n == 1)
            std.fmt.bufPrint(buffer, "{s}{s}crash-{d}.txt", .{ dir, sep, seconds })
        else
            std.fmt.bufPrint(buffer, "{s}{s}crash-{d}-{d}.txt", .{ dir, sep, seconds, n })) catch
            return null;
        break cwd.createFile(io, path, .{ .exclusive = true }) catch |err| {
            if (err == error.PathAlreadyExists and n < 100) continue;
            return null;
        };
    };
    defer file.close(io);
    var file_buffer: [1024]u8 = undefined;
    var writer = file.writer(io, &file_buffer);
    writeReport(.{ .writer = &writer.interface, .mode = .no_color }, message, trace_from) catch
        return null;
    writer.interface.flush() catch return null;
    return path;
}

fn writeReport(t: Io.Terminal, message: []const u8, trace_from: usize) Io.Writer.Error!void {
    const w = t.writer;
    if (state) |s| {
        try w.print("{s} {s}\n", .{ s.name, s.version orelse "(no version)" });
        try w.writeAll("args:");
        for (s.args) |arg| try w.print(" {s}", .{arg});
        try w.writeByte('\n');
    }
    try w.print("os: {t} {t}\nzig: {s}\npanic: {s}\n\n", .{
        builtin.os.tag, builtin.cpu.arch, builtin.zig_version_string, message,
    });
    if (@errorReturnTrace()) |trace| if (trace.index > 0) {
        try w.writeAll("error return trace:\n");
        try std.debug.writeErrorReturnTrace(trace, t);
        try w.writeAll("\nstack trace:\n");
    };
    try std.debug.writeCurrentStackTrace(.{
        .first_address = trace_from,
        .allow_unsafe_unwind = true,
    }, t);
}

const testing = std.testing;

test redact {
    const arena = testing.allocator;
    const got = try redact(arena, "--token=hunter2", &.{"hunter2"});
    defer arena.free(got);
    try testing.expectEqualStrings("--token=<redacted>", got);
    try testing.expectEqualStrings("plain", try redact(arena, "plain", &.{"hunter2"}));
}

test "each crash has a report of its own, also in the same second" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const previous = state;
    defer state = previous;
    state = .{ .name = "app", .version = null, .args = &.{}, .dir = dir, .messages = &.english };
    var buffer: [1024]u8 = undefined;
    for (0..3) |_| {
        try testing.expect(writeFile(testing.io, &buffer, "x", @returnAddress()) != null);
    }
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    try testing.expectEqual(3, count);
}

test "handler is a complete panic namespace" {
    const P = handler(.{});
    const call: fn ([]const u8, ?usize) noreturn = P.call;
    _ = call;
    _ = &P.unwrapError;
}
