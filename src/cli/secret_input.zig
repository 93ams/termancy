//! A secret flag's value from standard input or a file, for a flag with `.from_file = true`
//! in `cli.flags`' options, so it is not in the process list or the shell's history:
//!
//! ```sh
//! pass show api | app login --token -
//! app login --token-file ~/.config/app/token
//! ```
//!
//! `--token-file` is added beside `--token`. The value read replaces the one on the command
//! line before anything else looks at it, so it is checked, required, decoded, and redacted
//! as if it had been typed. One line break at its end is dropped; an empty value, one longer
//! than `max_len`, and one holding a NUL are refused.
//!
//! Only the command line is read this way: `-` from the flag's variable or a configuration
//! file is the value `-`. Standard input is read to its end, so nothing else may want it: a
//! second flag given `-`, an argument `-`, or a command with `.reads_stdin = true` is a usage
//! error, and nothing prompts afterwards. A terminal is refused too, since typing there would
//! show the value; leave the flag out to be asked for it (`.prompt`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Command = @import("Command.zig");
const Context = @import("Context.zig");
const Flag = @import("Flag.zig");
const Messages = @import("Messages.zig");
const parse = @import("parse.zig");

/// The longest value read, in bytes.
pub const max_len = 64 * 1024;

/// What a run's standard input is, to a flag that would read a secret from it.
pub const Stdin = enum {
    /// A pipe or a file.
    free,
    /// A terminal, which would show what is typed.
    terminal,
    /// Where the command lines come from (`cli.repl`).
    commands,
};

/// Where the values come from.
pub const Source = struct {
    io: Io,
    in: ?*Io.Reader,
    stdin: Stdin,
    /// Set once `in` was read to its end.
    used: bool = false,
};

/// One parsed command line whose secrets are to be read.
pub const Job = struct {
    arena: Allocator,
    source: *Source,
    messages: *const Messages,
    path: []const *const Command,
    occurrences: []parse.Occurrence,
    positionals: []const []const u8,
    usage: *parse.Usage,

    fn fail(job: Job, template: []const u8, args: []const []const u8) parse.Error {
        job.usage.message = try Messages.text(job.arena, template, args);
        return error.UsageError;
    }
};

/// What `Flag.from_file` points at, so that only an app with such a flag links this file.
pub const Resolve = *const fn (job: Job) parse.Error!void;

/// Replaces each `--token -` and `--token-file path` of `job.occurrences` by the value read.
pub fn resolve(job: Job) parse.Error!void {
    for (job.occurrences) |occurrence| {
        const name = occurrence.flag.file_of orelse continue;
        for (job.occurrences) |other| if (other.flag == mainOf(job.path, occurrence.flag)) {
            return job.fail(job.messages.exclusive_flags, &.{ name, occurrence.flag.name });
        };
    }
    for (job.occurrences, 0..) |*occurrence, i| {
        const flag = occurrence.flag;
        if (flag.from_file == null) continue;
        const from_stdin = std.mem.eql(u8, occurrence.value, "-");
        const main = if (flag.file_of != null) mainOf(job.path, flag) else main: {
            if (!from_stdin) continue;
            break :main flag;
        };
        if (from_stdin) if (try otherReader(job, i)) |other| {
            return job.fail(job.messages.stdin_twice, &.{ flag.name, other });
        };
        const value = try read(job, main, if (from_stdin) null else occurrence.value);
        occurrence.* = .{ .flag = main, .value = value, .source = .argv };
    }
}

/// The flag whose value the `--<name>-file` flag `file` gives.
fn mainOf(path: []const *const Command, file: *const Flag) *const Flag {
    var it = parse.visible(path);
    while (it.next()) |flag| {
        if (std.mem.eql(u8, flag.name, file.file_of.?) and
            std.mem.eql(u8, flag.owner, file.owner)) return flag;
    }
    unreachable; // `cli.flags` puts the two side by side.
}

/// What else reads standard input, as the user would know it, or null.
fn otherReader(job: Job, index: usize) Allocator.Error!?[]const u8 {
    const leaf = job.path[job.path.len - 1];
    if (job.source.stdin == .commands or leaf.reads_stdin) {
        return try parse.pathString(job.arena, job.path);
    }
    for (job.occurrences, 0..) |other, i| {
        // Those before `index` were read already, and are no longer `-`.
        if (i == index or other.flag.kind != .value) continue;
        if (!std.mem.eql(u8, other.value, "-")) continue;
        return try std.fmt.allocPrint(job.arena, "--{s} -", .{other.flag.name});
    }
    for (job.positionals) |word| if (std.mem.eql(u8, word, "-")) return "\"-\"";
    return null;
}

/// The value in `file`, or in standard input when null.
fn read(job: Job, flag: *const Flag, file: ?[]const u8) parse.Error![]const u8 {
    const m = job.messages;
    const from = file orelse m.stdin_name;
    // Room for one byte too many, and the line break.
    const limit: Io.Limit = .limited(max_len + 3);
    const reason: []const u8 = reason: {
        const all = if (file) |path|
            Io.Dir.cwd().readFileAlloc(job.source.io, path, job.arena, limit)
        else stdin: {
            if (job.source.stdin == .terminal) break :reason m.stdin_terminal;
            const in = job.source.in orelse break :reason m.secret_empty;
            job.source.used = true;
            break :stdin in.allocRemaining(job.arena, limit);
        };
        const text = all catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => break :reason try tooLong(job),
            else => |e| break :reason @errorName(e),
        };
        const value = if (std.mem.endsWith(u8, text, "\r\n"))
            text[0 .. text.len - 2]
        else if (std.mem.endsWith(u8, text, "\n"))
            text[0 .. text.len - 1]
        else
            text;
        if (value.len > max_len) break :reason try tooLong(job);
        if (value.len == 0) break :reason m.secret_empty;
        if (std.mem.indexOfScalar(u8, value, 0) != null) break :reason m.secret_nul;
        return value;
    };
    return job.fail(m.secret_unread, &.{ flag.name, from, reason });
}

fn tooLong(job: Job) Allocator.Error![]const u8 {
    const most = std.fmt.comptimePrint("{d}", .{max_len});
    return Messages.text(job.arena, job.messages.secret_too_long, &.{most});
}

const testing = std.testing;
const App = @import("App.zig");
const field = @import("field");
const sets = @import("sets.zig");
const spec = @import("spec.zig");
const cli_testing = @import("testing.zig");

const Login = struct { token: []const u8, pin: ?u16 = null, file: []const u8 = "" };

const login_flags = sets.flags(Login, field.Set(.{field.Spec(Login){ .fields = .{
    .token = .{ .secret = true, .help = "API token", .checks = &.{.minLen(4)} },
    .pin = .{ .secret = true },
} }}), .{ .fields = .{
    .token = .{ .short = 't', .env = "APP_TOKEN", .from_file = true, .prompt = "Token" },
    .pin = .{ .from_file = true },
} });

/// Prints the values, which a real command would not, and the secrets known for redaction.
fn login(ctx: *Context, flags: Login) !void {
    try ctx.out.print("[{s}] {?d} [{s}] in={}", .{
        flags.token, flags.pin, flags.file, ctx.in != null or ctx.interactive,
    });
    for (try ctx.secretValues()) |secret| try ctx.out.print(" <{s}>", .{secret});
    try ctx.out.writeByte('\n');
}

const app: App = .{ .root = &spec.command(.{ .name = "app", .subcommands = .{
    spec.command(.{ .name = "login", .flags = login_flags, .args = .{ .max = 1 }, .run = login }),
    spec.command(.{ .name = "load", .flags = login_flags, .reads_stdin = true, .run = login }),
} }) };

const Case = struct {
    args: []const []const u8,
    stdin: ?[]const u8 = null,
    env: []const [2][]const u8 = &.{},
    out: []const u8 = "",
    /// The first line of standard error.
    err: ?[]const u8 = null,
};

fn expectCase(case: Case, dir: ?Io.Dir) !void {
    var run = try cli_testing.run(app, case.args, .{
        .stdin = case.stdin,
        .env = case.env,
        .cwd = dir,
    });
    defer run.deinit();
    const first = std.mem.sliceTo(run.err, '\n');
    try testing.expectEqualStrings(case.err orelse "", first);
    try testing.expectEqualStrings(case.out, run.out);
    try testing.expectEqual(@as(u8, if (case.err != null) 2 else 0), run.status);
}

test "a secret from standard input is checked, required, and redacted as if typed" {
    const cases = [_]Case{
        .{
            .args = &.{ "login", "--token", "-" },
            .stdin = "hunter2\n",
            .env = &.{.{ "APP_TOKEN", "from-env" }},
            .out = "[hunter2] null [] in=false <hunter2>\n",
        },
        .{
            .args = &.{ "login", "-t-", "--file", "x" },
            .stdin = "a b\n\r\n",
            .out = "[a b\n] null [x] in=false <a b\n>\n",
        },
        // Typed, and from a variable, `-` where nothing reads: as before.
        .{ .args = &.{ "login", "-t", "abcd" }, .out = "[abcd] null [] in=false <abcd>\n" },
        .{
            .args = &.{ "login", "-t", "abcd", "--file", "-", "-" },
            .stdin = "left\n",
            .out = "[abcd] null [-] in=true <abcd>\n",
        },
        .{
            .args = &.{"login"},
            .env = &.{.{ "APP_TOKEN", "-" }},
            .err = "app: invalid value \"<redacted>\" for flag --token (from $APP_TOKEN): " ++
                "must be at least 4 characters",
        },
        .{
            .args = &.{ "login", "--token=-" },
            .stdin = "abc\n",
            .err = "app: invalid value \"<redacted>\" for flag --token: " ++
                "must be at least 4 characters",
        },
        .{
            .args = &.{ "login", "--token", "abcd", "--pin", "-" },
            .stdin = "secret",
            .err = "app: invalid value \"<redacted>\" for flag --pin: expected int",
        },
        // Read by --pin, so the prompt for --token has nothing to read.
        .{
            .args = &.{ "login", "--pin", "-" },
            .stdin = "1234\nabcd\n",
            .err = "app: invalid value \"<redacted>\" for flag --pin: expected int",
        },
        .{
            .args = &.{ "login", "--pin", "-" },
            .stdin = "1234\n",
            .err = "app: required flag --token is not set (nor $APP_TOKEN)",
        },
    };
    for (cases) |case| try expectCase(case, null);
}

test "standard input goes to one reader" {
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "login", "-t", "-", "--pin=-" }, "--pin -" },
        .{ &.{ "login", "-t", "-", "-t", "-" }, "--token -" },
        .{ &.{ "login", "-t", "-", "--file", "-" }, "--file -" },
        .{ &.{ "login", "-t", "-", "-" }, "\"-\"" },
        .{ &.{ "load", "-t", "-" }, "app load" },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        try expectCase(.{
            .args = case[0],
            .stdin = "hunter2\n",
            .err = try std.fmt.bufPrint(
                &buffer,
                "app: flag --token cannot read standard input: {s} reads it too",
                .{case[1]},
            ),
        }, null);
    }
}

test "a secret from a file; what is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const exact: [max_len]u8 = comptime @splat('x');
    const files = [_][2][]const u8{
        .{ "token", "hunter2\r\n" }, .{ "empty", "\n" },         .{ "nul", "ab\x00cd" },
        .{ "exact", exact ++ "\n" }, .{ "long", exact ++ "xy" }, .{ "longer", exact ++ exact ++ "" },
    };
    for (files) |f| try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
    const long = "app: cannot read --token from {s}: it is longer than 65536 bytes";
    const cases = [_]Case{
        .{
            .args = &.{ "login", "--token-file", "token" },
            .env = &.{.{ "APP_TOKEN", "from-env" }},
            .out = "[hunter2] null [] in=false <hunter2>\n",
        },
        .{
            .args = &.{ "login", "--token-file=-" },
            .stdin = "hunter2",
            .out = "[hunter2] null [] in=false <hunter2>\n",
        },
        .{
            .args = &.{ "login", "--token-file", "exact" },
            .out = "[" ++ exact ++ "] null [] in=false <" ++ exact ++ ">\n",
        },
        .{
            .args = &.{ "login", "--token-file", "empty" },
            .err = "app: cannot read --token from empty: it is empty",
        },
        .{
            .args = &.{ "login", "--token-file", "nul" },
            .err = "app: cannot read --token from nul: it holds a NUL byte",
        },
        .{
            .args = &.{ "login", "--token-file", "long" },
            .err = std.fmt.comptimePrint(long, .{"long"}),
        },
        .{
            .args = &.{ "login", "--token-file", "longer" },
            .err = std.fmt.comptimePrint(long, .{"longer"}),
        },
        .{
            .args = &.{ "login", "--token-file", "none" },
            .err = "app: cannot read --token from none: FileNotFound",
        },
        .{
            .args = &.{ "login", "--token-file", "token", "--token", "abcd" },
            .err = "app: flags --token and --token-file cannot be used together",
        },
    };
    for (cases) |case| try expectCase(case, tmp.dir);
}

test "a terminal is refused; help reads nothing; completion offers files" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    for ([_]Stdin{ .terminal, .commands }) |stdin| {
        var in: Io.Reader = .fixed("hunter2\n");
        var err: Io.Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const status = app.execute(.{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = &environ,
            .out = &out.writer,
            .err = &err.writer,
            .in = &in,
            .stdin = stdin,
        }, &.{ "login", "--token", "-" });
        try testing.expectEqual(2, status);
        try testing.expectEqualStrings("hunter2\n", in.buffered());
    }
    // The lines of a script fed to a shell are not a secret's.
    var script: Io.Reader = .fixed("login --token -\nlogin --token abcd\n");
    var printed: Io.Writer.Allocating = .init(testing.allocator);
    defer printed.deinit();
    var discard: Io.Writer.Discarding = .init(&.{});
    _ = @import("repl.zig").run(app, .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = &environ,
        .out = &printed.writer,
        .err = &discard.writer,
        .in = &script,
    }, .{});
    try testing.expectEqualStrings("[abcd] null [] in=true <abcd>\n", printed.written());
    var help = try cli_testing.run(app, &.{ "login", "--token", "-", "--help" }, .{ .stdin = "x" });
    defer help.deinit();
    try testing.expectEqual(0, help.status);
    const at = std.mem.indexOf(u8, help.out, "--token-file <path>").?;
    try testing.expect(std.mem.indexOfPos(u8, help.out, at, "Read --token from this file") != null);
    var files = try cli_testing.run(app, &.{ "__complete2", "login", "--token-file", "" }, .{});
    defer files.deinit();
    try files.expect(0, ":files\n", "");
}
