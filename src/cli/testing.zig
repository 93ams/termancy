//! Running an application inside a test: in-memory output, a chosen environment, and the
//! exit status, with nothing read from or written to the real process.
//!
//! ```zig
//! test "serve uses PORT" {
//!     const app: cli.App = .{ .root = &root };
//!     const result = try cli.testing.run(app, &.{"serve"}, .{ .env = &.{.{ "PORT", "9" }} });
//!     defer result.deinit();
//!     try result.expect(0, "listening on 9\n", "");
//! }
//! ```
//!
//! Memory comes from `std.testing.allocator`, so a leak in a handler fails the test. Only
//! call this from tests.
//!
//! Output goes through `ctx.out` and `ctx.err`. Under `zig build`, a test's file descriptor 1
//! is the build runner's protocol pipe, and bytes written there directly corrupt it until the
//! build hangs; `run` points it at a file meanwhile and fails with `error.WroteToStdout` when
//! anything lands there.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const sets = @import("sets.zig");
const field = @import("field");
const golden = @import("term").golden;
const App = @import("App.zig");
const shell = @import("field").shell;
const transcript = @import("transcript.zig");

/// The built program in a real terminal: for its questions, keys, and Ctrl-C, which `run`, in
/// memory, does not reach.
/// Experimental: see docs/stability.md.
pub const Terminal = @import("term").TestTerminal;

/// How `run` runs the application.
pub const Options = struct {
    /// The whole environment the application sees, as name/value pairs.
    env: []const [2][]const u8 = &.{},
    /// Standard input. When set, the run is interactive, as at a terminal: required flags
    /// with a `.prompt` are asked for, the question going to standard error.
    stdin: ?[]const u8 = null,
    /// The working directory for the run, such as a `std.testing.tmpDir`'s: the process's
    /// own is changed to it and back, so relative paths in handlers resolve inside it.
    cwd: ?std.Io.Dir = null,
};

/// What a run printed and returned. Free it with `deinit`.
pub const Run = struct {
    status: u8,
    /// Everything written to standard output.
    out: []u8,
    /// Everything written to standard error.
    err: []u8,

    /// Frees what the run printed.
    pub fn deinit(r: Run) void {
        std.testing.allocator.free(r.out);
        std.testing.allocator.free(r.err);
    }

    /// Fails unless the run printed exactly `out` and `err` and exited with `status`.
    /// Standard error is compared first: when a run fails unexpectedly, the message there
    /// says why. With `TERMANCY_UPDATE_GOLDEN=1`, what differs is printed as a literal to
    /// paste (`term.golden.expectInline`).
    pub fn expect(r: Run, status: u8, out: []const u8, err: []const u8) !void {
        try golden.expectInline(err, r.err);
        try golden.expectInline(out, r.out);
        try std.testing.expectEqual(status, r.status);
    }
};

/// Executes `app` with `args` (without the program name), as `App.execute` would with
/// real streams.
pub fn run(app: App, args: []const []const u8, options: Options) !Run {
    const gpa = std.testing.allocator;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    for (options.env) |pair| try environ.put(pair[0], pair[1]);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var in: std.Io.Reader = .fixed(options.stdin orelse "");
    const io = std.testing.io;
    var stray: Stray = .{};
    stray.start(io);
    defer stray.deinit(io);
    const saved = if (options.cwd) |dir| saved: {
        const here = try std.Io.Dir.cwd().openDir(io, ".", .{});
        errdefer here.close(io);
        try std.process.setCurrentDir(io, dir);
        break :saved here;
    } else null;
    defer if (saved) |here| {
        std.process.setCurrentDir(io, here) catch @panic("cli.testing: cannot change back");
        here.close(io);
    };
    const status = app.execute(.{
        .io = io,
        .gpa = gpa,
        .environ = &environ,
        .out = &out.writer,
        .err = &err.writer,
        .in = if (options.stdin != null) &in else null,
        .interactive = options.stdin != null,
    }, args);
    stray.stop();
    try stray.check(io);
    const out_text = try out.toOwnedSlice();
    errdefer gpa.free(out_text);
    return .{ .status = status, .out = out_text, .err = try err.toOwnedSlice() };
}

/// Runs every example of `app`'s commands that starts with `$ ` and checks it exits with 0
/// and prints the lines written under it, so the examples help shows cannot drift from
/// what the app does:
///
/// ```zig
/// .examples =
///     \\$ app greet --name Ann
///     \\hello, Ann
///     \\# what a plain line shows is not checked
///     \\app serve --port 80
/// ,
/// ```
///
/// An example's words are split as a shell would (without expansions), and its first, the
/// app's name, is dropped. Examples without `$ ` are not run. Each example that fails is
/// reported on standard error, and then `error.ExampleFailed` is returned.
pub fn checkExamples(app: App) !void {
    var failed: usize = 0;
    try checkCommand(app, app.root, &failed);
    if (failed > 0) return error.ExampleFailed;
}

/// Whether `checkExamples` says what failed; off only in this file's test.
var report_examples = true;

/// How `checkTranscript` runs the application.
/// Experimental: see docs/stability.md.
pub const TranscriptOptions = struct {
    /// The whole environment the application sees, but for what a command sets itself
    /// (`$ PORT=9 app serve`).
    env: []const [2][]const u8 = &.{},
};

/// Runs the `console` blocks of the document at `path` (relative to the working directory;
/// see `cli.transcript`) as `app`, in process, each command with `run` and all of them in one
/// temporary directory, and checks that they do what the document shows:
///
/// ```zig
/// test "the README is right" {
///     try cli.testing.checkTranscript(.{ .root = &root }, "README.md", .{});
/// }
/// ```
///
/// What differs is printed with file, line, and a diff, and `error.TranscriptFailed`
/// returned. With `TERMANCY_UPDATE_GOLDEN=1` (not under CI) the document is rewritten
/// instead. Only the application itself can run: another program, and a block marked `shell`,
/// is a failure (`termancy cli test` runs those).
///
/// `zig build test` runs a test again only when its code changed; tell it of the document:
/// `run_tests.addFileInput(b.path("README.md"))` in build.zig.
/// Experimental: see docs/stability.md.
pub fn checkTranscript(app: App, path: []const u8, options: TranscriptOptions) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    var line: usize = 0;
    const steps = transcript.parse(arena, text, &line) catch |err| {
        if (err == error.BadFile) std.debug.print("{s}:{d}: file= leads out of the directory\n", .{
            path, line,
        });
        return err;
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const runner: InProcess = .{ .app = app, .arena = arena, .dir = tmp.dir, .options = options };
    const report = try transcript.check(arena, &out.writer, path, text, steps, runner, .{
        .update = golden.updating(),
    });
    if (report.updated) |updated| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = updated });
        std.debug.print("{s}: rewrote {d} commands\n", .{ path, report.rewritten });
    }
    if (report.failed == 0) return;
    if (report_examples) std.debug.print("{s}", .{out.written()});
    return error.TranscriptFailed;
}

/// `run`, under a name `InProcess.run` does not hide.
const execute = run;

/// Runs a document's commands with `run`.
const InProcess = struct {
    app: App,
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    options: TranscriptOptions,

    pub fn run(r: InProcess, command: transcript.Command) !transcript.Outcome {
        if (command.shell) return .{ .refused = "there is no shell in process" };
        const words = switch (try transcript.Words.split(r.arena, command.text)) {
            .refused => |why| return .{ .refused = why },
            .words => |words| words,
        };
        const name = r.app.displayName();
        if (!std.mem.eql(u8, words.argv[0], name)) return .{
            .refused = try std.fmt.allocPrint(r.arena, "only {s} runs in process", .{name}),
        };
        const env = try std.mem.concat(r.arena, [2][]const u8, &.{ r.options.env, words.env });
        const result = try execute(r.app, words.argv[1..], .{ .env = env, .cwd = r.dir });
        defer result.deinit();
        return .{ .ran = .{
            .status = result.status,
            .out = try r.arena.dupe(u8, result.out),
            .err = try r.arena.dupe(u8, result.err),
        } };
    }

    pub fn write(r: InProcess, file: transcript.File) !void {
        try file.writeTo(std.testing.io, r.dir);
    }
};

fn checkCommand(app: App, cmd: *const @import("Command.zig"), failed: *usize) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines = std.mem.splitScalar(u8, cmd.examples, '\n');
    var next = lines.next();
    while (next) |line| {
        next = lines.next();
        if (!std.mem.startsWith(u8, line, "$ ")) continue;
        var expected: std.ArrayList(u8) = .empty;
        while (next) |output| : (next = lines.next()) {
            if (std.mem.startsWith(u8, output, "$ ") or std.mem.startsWith(u8, output, "#")) break;
            try expected.print(arena, "{s}\n", .{output});
        }
        const want = std.mem.trimEnd(u8, expected.items, "\n");
        const words = try shell.tokenize(arena, line[2..]);
        const result = try run(app, if (words.len > 0) words[1..] else words, .{});
        defer result.deinit();
        const got = std.mem.trimEnd(u8, result.out, "\n");
        if (result.status == 0 and std.mem.eql(u8, got, want)) continue;
        failed.* += 1;
        if (!report_examples) continue;
        std.debug.print("example `{s}` exited with {d}, printing:\n{s}\n{s}expected:\n{s}\n", .{
            line[2..], result.status, result.out, result.err, want,
        });
    }
    for (cmd.subcommands) |*sub| try checkCommand(app, sub, failed);
}

/// File descriptor 1, swapped for a file while the application runs, so that output written
/// around `ctx.out` is caught instead of reaching the test runner.
const Stray = struct {
    // shortcut: Windows and WASI run unguarded (no dup2 there), until a consumer hits it there.
    const guarded = builtin.os.tag != .windows and builtin.os.tag != .wasi;

    /// Whether `check` says on standard error what was written; off only in this file's test.
    var report = true;

    tmp: ?std.testing.TmpDir = null,
    file: ?std.Io.File = null,
    saved: ?posix.fd_t = null,

    /// Points file descriptor 1 at a fresh file; on any failure leaves it alone.
    fn start(s: *Stray, io: std.Io) void {
        if (!guarded) return;
        s.tmp = std.testing.tmpDir(.{});
        s.file = s.tmp.?.dir.createFile(io, "stdout", .{ .read = true }) catch return;
        const rc = posix.system.dup(1);
        if (posix.errno(rc) != .SUCCESS) return;
        if (posix.errno(posix.system.dup2(s.file.?.handle, 1)) != .SUCCESS) {
            _ = posix.system.close(@intCast(rc));
            return;
        }
        s.saved = @intCast(rc);
    }

    /// Gives file descriptor 1 back.
    fn stop(s: *Stray) void {
        if (!guarded) return;
        const saved = s.saved orelse return;
        if (posix.errno(posix.system.dup2(saved, 1)) != .SUCCESS) {
            @panic("cli.testing: cannot restore standard output");
        }
        _ = posix.system.close(saved);
        s.saved = null;
    }

    /// Gives file descriptor 1 back if `stop` has not, and removes the file.
    fn deinit(s: *Stray, io: std.Io) void {
        s.stop();
        if (s.file) |file| file.close(io);
        if (s.tmp) |*tmp| tmp.cleanup();
    }

    /// Fails if the application wrote to file descriptor 1.
    fn check(s: *Stray, io: std.Io) error{WroteToStdout}!void {
        const file = s.file orelse return;
        const len = file.length(io) catch return;
        if (len == 0) return;
        if (!report) return error.WroteToStdout;
        var buffer: [256]u8 = undefined;
        const n = file.readPositionalAll(io, &buffer, 0) catch 0;
        std.debug.print("cli.testing.run: the application wrote {d} bytes to file descriptor 1" ++
            " directly; write output through ctx.out instead. It began:\n{s}\n", .{
            len,
            buffer[0..n],
        });
        return error.WroteToStdout;
    }
};

const spec = @import("spec.zig");
const Context = @import("Context.zig");

const ServeFlags = struct {
    port: u16 = 8080,
};
const serve_flags = sets.flags(ServeFlags, field.none, .{ .fields = .{
    .port = .{ .env = "PORT" },
} });

fn serve(ctx: *Context, flags: ServeFlags) !void {
    try ctx.out.print("listening on {d}\n", .{flags.port});
}

const root = spec.command(.{
    .name = "app",
    .subcommands = .{spec.command(.{ .name = "serve", .flags = serve_flags, .run = serve })},
});

test run {
    const app: App = .{ .root = &root };
    const result = try run(app, &.{"serve"}, .{ .env = &.{.{ "PORT", "9" }} });
    defer result.deinit();
    try result.expect(0, "listening on 9\n", "");

    const usage = try run(app, &.{ "serve", "--prot", "1" }, .{});
    defer usage.deinit();
    try std.testing.expectEqual(2, usage.status);
    try std.testing.expect(std.mem.indexOf(u8, usage.err, "--port") != null);
}

test checkExamples {
    const Flags = struct { name: []const u8 = "you" };
    const Greet = struct {
        fn run(ctx: *Context, flags: Flags) !void {
            try ctx.out.print("hello, {s}\nbye\n", .{flags.name});
        }
    };
    const good = comptime spec.command(.{ .name = "app", .subcommands = .{spec.command(.{
        .name = "greet",
        .flags = Flags,
        .run = Greet.run,
        .examples = "$ app greet --name 'Ann Lee'\nhello, Ann Lee\nbye\n\n# not run\napp greet",
    })} });
    try checkExamples(.{ .root = &good });
    const drifted = comptime spec.command(.{ .name = "app", .subcommands = .{spec.command(.{
        .name = "greet",
        .flags = Flags,
        .run = Greet.run,
        .examples = "$ app greet\nhello, me\n$ app greet --nope\n",
    })} });
    report_examples = false;
    defer report_examples = true;
    try std.testing.expectError(error.ExampleFailed, checkExamples(.{ .root = &drifted }));
}

test checkTranscript {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/a.md", .{tmp.sub_path});
    const reader = comptime spec.command(.{ .name = "app", .subcommands = .{
        spec.command(.{ .name = "serve", .flags = serve_flags, .run = serve }),
        spec.command(.{ .name = "read", .run = readHere }),
    } });
    const app: App = .{ .root = &reader };
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data =
        \\```text file=here.txt
        \\inside
        \\```
        \\```console
        \\$ app read
        \\inside
        \\$ app serve
        \\listening on 7
        \\$ PORT=9 app serve
        \\listening on [..]
        \\$ app serve --port x
        \\? 2
        \\...
        \\```
    });
    try checkTranscript(app, path, .{ .env = &.{.{ "PORT", "7" }} });
    // Not with the variable that rewrites documents set: this one is wrong on purpose.
    if (golden.updating()) return;
    report_examples = false;
    defer report_examples = true;
    try std.testing.expectError(error.TranscriptFailed, checkTranscript(app, path, .{}));
    for ([_][]const u8{ "```console\n$ ls\n```", "```console shell\n$ app\n```" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = text });
        try std.testing.expectError(error.TranscriptFailed, checkTranscript(app, path, .{}));
    }
}

test "the environment is only what the options give" {
    const app: App = .{ .root = &root };
    const result = try run(app, &.{"serve"}, .{});
    defer result.deinit();
    try result.expect(0, "listening on 8080\n", "");
}

fn readHere(ctx: *Context) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(ctx.io, "here.txt", ctx.arena, .limited(64));
    try ctx.out.writeAll(text);
}

test "cwd runs the application in a directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "here.txt", .data = "inside\n" });
    const reader = comptime spec.command(.{ .name = "app", .run = readHere });
    const result = try run(.{ .root = &reader }, &.{}, .{ .cwd = tmp.dir });
    defer result.deinit();
    try result.expect(0, "inside\n", "");
    const back = std.Io.Dir.cwd().access(std.testing.io, "here.txt", .{});
    try std.testing.expectError(error.FileNotFound, back);
}

fn bypass(_: *Context) !void {
    _ = posix.system.write(1, "bypass\n", 7);
}

test "writing to file descriptor 1 around ctx.out fails the run" {
    // Unguarded, this test would write into the build runner's pipe.
    if (!Stray.guarded) return error.SkipZigTest;
    const writer = comptime spec.command(.{ .name = "app", .run = bypass });
    Stray.report = false;
    defer Stray.report = true;
    try std.testing.expectError(error.WroteToStdout, run(.{ .root = &writer }, &.{}, .{}));
    // File descriptor 1 is back: a second, clean run passes.
    const result = try run(.{ .root = &root }, &.{"serve"}, .{});
    defer result.deinit();
    try result.expect(0, "listening on 8080\n", "");
}
