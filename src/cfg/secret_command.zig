//! `${secret:cmd:<command line>}`: a secret printed by a program, such as a password
//! manager's command line (`op read op://vault/item/field`). Off until
//! `Config.useSecretCommands` names the programs allowed, since a configuration file may
//! come from somewhere less trusted than the program reading it.
//!
//! The command line is split into words as a POSIX shell splits them (quotes and
//! backslashes; see `field.shell`), but no shell runs it: nothing is expanded, and `|`,
//! `;`, and `$(...)` are ordinary characters. Its standard output, without one final line
//! break, is the secret. Standard input is closed; standard error is kept for the
//! diagnostic of a command that fails. The output itself is never shown.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const shell = @import("field").shell;

/// What `Config.useSecretCommands` allows, and how commands run.
pub const Options = struct {
    /// The programs a command may start with, compared with its first word exactly:
    /// `"op"` allows `op` found on `PATH`, not `./op` or `/tmp/op`; a path is allowed only
    /// when listed as that path. Allowing a shell (`sh`, `bash`) or a launcher (`env`,
    /// `xargs`) allows every command.
    allow: []const []const u8,
    /// How long a command may run before it is killed and the load fails.
    timeout: Io.Duration = .fromSeconds(30),
    /// The most a command may print, on standard output, before the load fails.
    max_bytes: usize = 1 << 20,
    /// Runs the commands; tests give one that answers without starting a process.
    runner: Runner = .system,
};

/// What one command printed, and how it ended.
pub const Output = struct {
    /// The exit status; null when it did not exit normally (a signal).
    status: ?u8,
    stdout: []const u8,
    stderr: []const u8,
};

/// Runs a command. `error.FileNotFound` when the program is not installed,
/// `error.Timeout` when `options.timeout` passed, `error.StreamTooLong` past
/// `options.max_bytes`.
pub const Runner = struct {
    context: ?*anyopaque = null,
    run: *const fn (
        context: ?*anyopaque,
        io: Io,
        arena: Allocator,
        argv: []const []const u8,
        options: *const Options,
    ) anyerror!Output,

    /// Starts the program for real.
    pub const system: Runner = .{ .run = runSystem };
};

/// The most of a failed command's standard error the diagnostic shows.
const max_shown_stderr = 200;

/// The secret `line` prints, in `arena`, or `error.SecretNotFound` with `why.*` saying
/// what went wrong (naming the command, never its output).
pub fn fetch(
    io: Io,
    arena: Allocator,
    options: *const Options,
    line: []const u8,
    why: *[]const u8,
) (error{SecretNotFound} || Allocator.Error)![]const u8 {
    const argv = shell.tokenize(arena, line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(why, arena, "cannot split the command: {s}", .{@errorName(err)}),
    };
    if (argv.len == 0) return fail(why, arena, "no command", .{});
    const allowed = for (options.allow) |name| {
        if (std.mem.eql(u8, name, argv[0])) break true;
    } else false;
    if (!allowed) {
        return fail(why, arena, "\"{s}\" is not allowed to run (useSecretCommands)", .{argv[0]});
    }
    if (shadowed(io, @import("builtin").os.tag, argv[0])) {
        return fail(why, arena, "\"{s}\" is in the current directory, which Windows would " ++
            "run instead of the one on PATH", .{argv[0]});
    }
    const out = options.runner.run(options.runner.context, io, arena, argv, options) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => fail(why, arena, "\"{s}\" is not installed", .{argv[0]}),
            error.Timeout => fail(why, arena, "\"{s}\" took longer than {d}ms", .{
                line,
                options.timeout.toMilliseconds(),
            }),
            error.StreamTooLong => fail(why, arena, "\"{s}\" printed more than {d} bytes", .{
                line,
                options.max_bytes,
            }),
            else => fail(why, arena, "\"{s}\" could not run: {s}", .{ line, @errorName(err) }),
        };
    if (out.status != 0) {
        const stderr = std.mem.trim(u8, out.stderr, " \t\r\n");
        const first = stderr[0 .. std.mem.indexOfAny(u8, stderr, "\r\n") orelse stderr.len];
        const shown = first[0..@min(first.len, max_shown_stderr)];
        if (out.status) |status| {
            return fail(why, arena, "\"{s}\" exited with status {d}{s}{s}", .{
                line, status, if (shown.len > 0) ": " else "", shown,
            });
        }
        return fail(why, arena, "\"{s}\" was killed{s}{s}", .{
            line, if (shown.len > 0) ": " else "", shown,
        });
    }
    const text = out.stdout;
    if (std.mem.endsWith(u8, text, "\r\n")) return text[0 .. text.len - 2];
    if (std.mem.endsWith(u8, text, "\n")) return text[0 .. text.len - 1];
    return text;
}

/// Whether Windows would run a program in the current directory for the bare name `name`,
/// rather than the one on `PATH`, as it looks there first.
fn shadowed(io: Io, os: std.Target.Os.Tag, name: []const u8) bool {
    if (os != .windows or std.mem.indexOfAny(u8, name, "/\\:") != null) return false;
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ "", ".exe", ".com", ".bat", ".cmd" }) |ext| {
        const file = std.fmt.bufPrint(&buffer, "{s}{s}", .{ name, ext }) catch return true;
        if (Io.Dir.cwd().access(io, file, .{})) |_| return true else |_| {}
    }
    return false;
}

fn fail(
    why: *[]const u8,
    arena: Allocator,
    comptime fmt: []const u8,
    args: anytype,
) (error{SecretNotFound} || Allocator.Error)![]const u8 {
    why.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.SecretNotFound;
}

/// Where `${secret:cmd:...}` that starts at `start` ends: its `}` outside quotes, so a
/// command line may hold `}` inside `'...'` or `"..."`.
pub fn end(text: []const u8, start: usize) ?usize {
    var quote: u8 = 0;
    var i = start;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote == 0 and c == '}') return i;
        if (quote != '\'' and c == '\\') {
            i += 1;
        } else if (quote == 0 and (c == '\'' or c == '"')) {
            quote = c;
        } else if (c == quote) quote = 0;
    }
    return null;
}

fn runSystem(
    _: ?*anyopaque,
    io: Io,
    arena: Allocator,
    argv: []const []const u8,
    options: *const Options,
) anyerror!Output {
    // On a timeout this ends the program alone, not what it started: for that it would need
    // a process group of its own, in which `op` or `pass` could not ask for a password at
    // the terminal, nor Ctrl-C reach it.
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(options.max_bytes),
        .stderr_limit = .limited(64 * 1024),
        // A deadline, not a duration: `run` applies it to every read.
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = options.timeout, .clock = .awake }) },
    });
    return .{
        .status = if (result.term == .exited) result.term.exited else null,
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

const testing = std.testing;

const Fake = struct {
    argv: []const []const u8 = &.{},
    answer: anyerror!Output,

    fn runner(f: *Fake) Runner {
        return .{ .context = f, .run = run };
    }

    fn run(
        context: ?*anyopaque,
        _: Io,
        _: Allocator,
        argv: []const []const u8,
        _: *const Options,
    ) anyerror!Output {
        const f: *Fake = @ptrCast(@alignCast(context.?));
        f.argv = argv;
        return f.answer;
    }
};

test "a command's output, split without a shell and allowed by its first word" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .answer = .{ .status = 0, .stdout = "s3cret\n", .stderr = "" } };
    const options: Options = .{ .allow = &.{"op"}, .runner = fake.runner() };
    var why: []const u8 = "";
    const line = "op read 'op://Private/My Item/password' $HOME";
    try testing.expectEqualStrings("s3cret", try fetch(testing.io, a, &options, line, &why));
    try testing.expectEqual(4, fake.argv.len);
    try testing.expectEqualStrings("op://Private/My Item/password", fake.argv[2]);
    try testing.expectEqualStrings("$HOME", fake.argv[3]);

    for ([_][]const u8{ "./op read x", "/tmp/op read x", "sh -c 'op read x'" }) |other| {
        try testing.expectError(error.SecretNotFound, fetch(testing.io, a, &options, other, &why));
        try testing.expect(std.mem.indexOf(u8, why, "is not allowed to run") != null);
    }
    try testing.expectError(error.SecretNotFound, fetch(testing.io, a, &options, "'op", &why));
    try testing.expectEqualStrings("cannot split the command: UnterminatedQuote", why);
}

test "a failing command names itself and its error, never its output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .answer = .{
        .status = 1,
        .stdout = "half-a-secret",
        .stderr = "[ERROR] not signed in\nmore detail\n",
    } };
    const options: Options = .{ .allow = &.{"op"}, .runner = fake.runner() };
    var why: []const u8 = "";
    try testing.expectError(error.SecretNotFound, fetch(testing.io, a, &options, "op x", &why));
    try testing.expectEqualStrings(
        "\"op x\" exited with status 1: [ERROR] not signed in",
        why,
    );
    fake.answer = error.Timeout;
    try testing.expectError(error.SecretNotFound, fetch(testing.io, a, &options, "op x", &why));
    try testing.expectEqualStrings("\"op x\" took longer than 30000ms", why);
    fake.answer = error.FileNotFound;
    try testing.expectError(error.SecretNotFound, fetch(testing.io, a, &options, "op x", &why));
    try testing.expectEqualStrings("\"op\" is not installed", why);
}

test "on Windows, a program of the name in the current directory is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "op.exe", .data = "" });
    const saved = try Io.Dir.cwd().openDir(testing.io, ".", .{});
    defer saved.close(testing.io);
    try std.process.setCurrentDir(testing.io, tmp.dir);
    defer std.process.setCurrentDir(testing.io, saved) catch {};
    try testing.expect(shadowed(testing.io, .windows, "op"));
    try testing.expect(!shadowed(testing.io, .windows, "vault"));
    try testing.expect(!shadowed(testing.io, .linux, "op"));
}

test end {
    try testing.expectEqual(7, end("${a:b c}}", 0));
    try testing.expectEqual(14, end("${x:'a}b' \"c}\"} rest", 0));
    try testing.expectEqual(null, end("${x:'}", 0));
}

test "a real command, its final newline dropped" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) {
        return error.SkipZigTest;
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .allow = &.{ "printf", "sh" } };
    var why: []const u8 = "";
    try testing.expectEqualStrings(
        "a b\nc",
        try fetch(testing.io, a, &options, "printf 'a b\\nc\\n'", &why),
    );
    try testing.expectError(
        error.SecretNotFound,
        fetch(testing.io, a, &options, "sh -c 'echo nope >&2; exit 3'", &why),
    );
    const failed = "\"sh -c 'echo nope >&2; exit 3'\" exited with status 3: nope";
    try testing.expectEqualStrings(failed, why);
    const slow: Options = .{ .allow = &.{"sh"}, .timeout = .fromMilliseconds(200) };
    // The shell stays, its child holding standard output open: still killed in time.
    const start = Io.Clock.awake.now(testing.io);
    const sleep = fetch(testing.io, a, &slow, "sh -c 'sleep 5; echo late'", &why);
    try testing.expectError(error.SecretNotFound, sleep);
    const elapsed = start.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expect(elapsed.nanoseconds < 4 * std.time.ns_per_s);
    try testing.expect(std.mem.indexOf(u8, why, "took longer than 200ms") != null);
}
