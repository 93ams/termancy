//! `termancy cli test`: runs the `console` blocks of documents with any executable, and
//! compares what it prints with what they show (`cli.transcript`).

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const sys = @import("sys");
const load = @import("../cfg/load.zig");
const transcript = cli.transcript;
const Dir = std.Io.Dir;

const Flags = struct {
    program: []const []const u8,
    shell: bool = false,
    update: bool = false,
    timeout: cfg.Duration = .{ .ns = 10 * std.time.ns_per_s },
};
const flags_flags = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .program = .{ .help = "A program the documents may run: a path, or a name on PATH, with " ++
        "NAME= before it if they call it otherwise; repeatable" },
    .shell = .{ .help = "Run the blocks marked `console shell` too, each command with sh -c" },
    .update = .{ .help = "Write what the commands print into the documents" },
    .timeout = .{ .help = "Stop a command after this long, which is a failure" },
} }}), .{ .fields = .{
    .program = .{ .short = 'p', .value_name = "[name=]path" },
    .timeout = .{ .value_name = "duration" },
} });

pub const command = cli.command(.{
    .name = "test",
    .summary = "Run the commands a document shows, and compare what they print",
    .description =
    \\Run every `$ command` in the ```console blocks of the documents, and compare its output
    \\(standard output, then standard error) and exit status with the lines below it, so that
    \\documentation cannot go stale. `? 2` first gives the exit status, `? failed` any but 0;
    \\`...` alone on a line stands for any lines, and `[..]` for any text within one.
    \\`> ` continues a command. ```console ignore skips a block, and ```toml file=app.toml
    \\writes the block to that file for the commands after it.
    \\
    \\Only the programs given with --program run, without a shell, in an empty temporary
    \\directory each document has of its own, which is also their HOME, and without the
    \\environment of this process but for PATH. Nothing keeps a program from reaching the
    \\rest of the system: test documents whose commands you would run yourself.
    ,
    .args = .{ .min = 1, .max = null, .usage = "<file>..." },
    .flags = flags_flags,
    .exit_statuses = &.{
        .{ .code = 0, .meaning = "Every command does what is shown, or --update wrote it" },
        .{ .code = 1, .meaning = "Some command does not, or could not be run" },
    },
    .examples =
    \\termancy cli test README.md --program zig-out/bin/app
    \\termancy cli test README.md docs/*.md -p app=./build/app-debug --update
    ,
    .run = run,
});

fn run(ctx: *cli.Context, flags: Flags) !void {
    const programs = try ctx.arena.alloc(Program, flags.program.len);
    for (flags.program, programs) |text, *program| program.* = try find(ctx, text);
    var failed: usize = 0;
    for (ctx.args) |path| failed += try document(ctx, path, programs, flags);
    if (failed > 0) return ctx.exit(1);
}

const Program = struct { name: []const u8, path: []const u8 };

/// The program `[name=]path` stands for, its path absolute: the commands run elsewhere.
fn find(ctx: *cli.Context, text: []const u8) !Program {
    const eq = std.mem.indexOfScalar(u8, text, '=');
    const named = if (eq) |i| std.mem.indexOfAny(u8, text[0..i], "/\\") == null else false;
    const given = if (named) text[eq.? + 1 ..] else text;
    if (given.len == 0) return ctx.usageError("--program {s}: no path", .{text});
    const os = sys.dirs.native;
    const found = try sys.process.which(ctx.arena, ctx.io, ctx.environ, os, given) orelse
        return ctx.fail("{s}: no such program", .{given});
    const parent = std.fs.path.dirname(found) orelse ".";
    const path = Dir.cwd().realPathFileAlloc(ctx.io, parent, ctx.arena) catch |err|
        return ctx.fail("{s}: {t}", .{ found, err });
    const file = std.fs.path.basename(found);
    const base = std.fs.path.basename(given);
    const name = if (named)
        text[0..eq.?]
    else if (os == .windows and std.ascii.endsWithIgnoreCase(base, ".exe"))
        base[0 .. base.len - 4]
    else
        base;
    return .{ .name = name, .path = try std.fs.path.join(ctx.arena, &.{ path, file }) };
}

/// Tests one document, and returns how many of its commands failed.
fn document(ctx: *cli.Context, path: []const u8, programs: []const Program, flags: Flags) !usize {
    const io = ctx.io;
    const arena = ctx.arena;
    const text = try load.readSource(ctx, path);
    var line: usize = 0;
    const steps = transcript.parse(arena, text, &line) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.BadFile => return ctx.fail("{s}:{d}: file= leads out of the directory", .{
            path, line,
        }),
    };

    const temp = try sys.dirs.tempDir(arena, ctx.environ, sys.dirs.native);
    var random: [12]u8 = undefined;
    io.random(&random);
    const root = try std.fs.path.join(arena, &.{
        temp, try std.fmt.allocPrint(arena, "termancy-test-{x}", .{&random}),
    });
    const private: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
        .fromMode(0o700)
    else
        .default_dir;
    Dir.cwd().createDir(io, root, private) catch |err|
        return ctx.fail("{s}: {t}", .{ root, err });
    defer {
        // Removed also when interrupted.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        Dir.cwd().deleteTree(io, root) catch |err|
            ctx.warn("{s}: left behind: {t}", .{ root, err });
    }
    const work = try std.fs.path.join(arena, &.{ root, "work" });
    try Dir.cwd().createDir(io, work, .default_dir);

    var search = ctx.environ.get("PATH") orelse "";
    if (flags.shell and builtin.os.tag != .windows) {
        // The programs by the names the document has for them.
        const bin = try std.fs.path.join(arena, &.{ root, "bin" });
        try Dir.cwd().createDir(io, bin, .default_dir);
        for (programs) |program| try Dir.cwd().symLink(
            io,
            program.path,
            try std.fs.path.join(arena, &.{ bin, program.name }),
            .{},
        );
        search = try std.fmt.allocPrint(arena, "{s}{c}{s}", .{
            bin, std.fs.path.delimiter, search,
        });
    }
    var environ: std.process.Environ.Map = .init(arena);
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "SystemRoot", "SystemDrive", "ComSpec", "PATHEXT" }) |name| {
            if (ctx.environ.get(name)) |value| try environ.put(name, value);
        }
        for ([_][]const u8{ "USERPROFILE", "TEMP", "TMP", "APPDATA", "LOCALAPPDATA" }) |name| {
            try environ.put(name, work);
        }
    }
    for ([_][2][]const u8{
        .{ "PATH", search },      .{ "HOME", work },    .{ "TMPDIR", work },
        .{ "LC_ALL", "C.UTF-8" }, .{ "TZ", "UTC" },     .{ "COLUMNS", "80" },
        .{ "TERM", "dumb" },      .{ "NO_COLOR", "1" },
    }) |pair| try environ.put(pair[0], pair[1]);

    const runner: Runner = .{
        .ctx = ctx,
        .programs = programs,
        .flags = flags,
        .work = work,
        .environ = &environ,
    };
    const report = try transcript.check(arena, ctx.out, path, text, steps, runner, .{
        .update = flags.update,
        .color = ctx.color != .none,
    });
    if (report.updated) |updated| try load.writeFileAtomic(ctx, path, updated);
    try ctx.out.print("{s}: {d} passed, {d} failed, {d} skipped", .{
        path, report.passed, report.failed, report.skipped,
    });
    if (flags.update) try ctx.out.print(", {d} rewritten", .{report.rewritten});
    try ctx.out.writeByte('\n');
    return report.failed;
}

const Runner = struct {
    ctx: *cli.Context,
    programs: []const Program,
    flags: Flags,
    work: []const u8,
    environ: *const std.process.Environ.Map,

    pub fn run(r: Runner, shown: transcript.Command) !transcript.Outcome {
        const arena = r.ctx.arena;
        if (shown.shell) {
            if (!r.flags.shell) return .{ .refused = "the block is for a shell: see --shell" };
            return r.capture(&.{ "sh", "-c", shown.text }, r.environ);
        }
        const words = switch (try transcript.Words.split(arena, shown.text)) {
            .refused => |why| return .{ .refused = why },
            .words => |words| words,
        };
        const program = for (r.programs) |program| {
            if (std.mem.eql(u8, program.name, words.argv[0])) break program;
        } else return .{ .refused = try std.fmt.allocPrint(
            arena,
            "{s} is not one of the programs given with --program",
            .{words.argv[0]},
        ) };
        const argv = try arena.dupe([]const u8, words.argv);
        argv[0] = program.path;
        var environ = try r.environ.clone(arena);
        for (words.env) |pair| try environ.put(pair[0], pair[1]);
        return r.capture(argv, &environ);
    }

    fn capture(
        r: Runner,
        argv: []const []const u8,
        environ: *const std.process.Environ.Map,
    ) !transcript.Outcome {
        const arena = r.ctx.arena;
        const ns = r.flags.timeout.ns;
        const output = sys.process.capture(arena, r.ctx.io, argv, .{
            .cwd = r.work,
            .environ = environ,
            .timeout = if (ns == 0) null else .{ .nanoseconds = ns },
            .reach = .tree,
        }) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            error.Timeout => return .{ .refused = "stopped: it was still running after --timeout" },
            else => return .{ .refused = try std.fmt.allocPrint(arena, "{t}", .{err}) },
        };
        return .{ .ran = .{
            .status = sys.process.exitStatus(output.term),
            .out = output.stdout,
            .err = output.stderr,
        } };
    }

    pub fn write(r: Runner, file: transcript.File) !void {
        var dir = try Dir.cwd().openDir(r.ctx.io, r.work, .{});
        defer dir.close(r.ctx.io);
        try file.writeTo(r.ctx.io, dir);
    }
};

const testing = std.testing;

/// A test's directory with a program `app` in it, which is a shell script.
const Fixture = struct {
    tmp: testing.TmpDir,

    fn init() !Fixture {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        const tmp = testing.tmpDir(.{});
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "app",
            .data =
            \\#!/bin/sh
            \\case $1 in
            \\    write) echo "$2" > note ;;
            \\    read) cat note ;;
            \\    env) echo "$PWD" | grep -c "^$HOME\$"; echo "$X,$SECRET,$COLUMNS" ;;
            \\    fail) echo out; echo err >&2; exit 3 ;;
            \\    hang) sleep 60 ;;
            \\esac
            \\
            ,
            .flags = .{ .permissions = .fromMode(0o755) },
        });
        return .{ .tmp = tmp };
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
    }

    /// Runs `cli test a.md` with `args` on the document `text`.
    fn check(f: *Fixture, text: []const u8, args: []const []const u8) !cli.testing.Run {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.md", .data = text });
        const app: cli.App = .{
            .root = &@import("../../main.zig").root,
            .completion_command = false,
        };
        const all = try std.mem.concat(testing.allocator, []const u8, &.{
            &.{ "cli", "test", "a.md" }, args,
        });
        defer testing.allocator.free(all);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const here = buffer[0..try f.tmp.dir.realPath(testing.io, &buffer)];
        const r = try cli.testing.run(app, all, .{ .cwd = f.tmp.dir, .env = &.{
            .{ "PATH", "/usr/bin:/bin" }, .{ "TMPDIR", here }, .{ "SECRET", "x" },
        } });
        errdefer r.deinit();
        // Nothing is left of the directory the commands ran in.
        var dir = try f.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var entries = dir.iterate();
        while (try entries.next(testing.io)) |entry| {
            try testing.expect(!std.mem.startsWith(u8, entry.name, "termancy-test-"));
        }
        return r;
    }
};

const app_args = [_][]const u8{ "--program", "app=./app" };

test "commands share a directory and see nothing of the environment" {
    var f: Fixture = try .init();
    defer f.deinit();
    const r = try f.check(
        \\```text file=note
        \\from the document
        \\```
        \\```console
        \\$ app read
        \\from the document
        \\$ app write 'a  b'
        \\$ app read
        \\a  b
        \\$ X=1 app env
        \\1
        \\1,,80
        \\$ app fail
        \\? 3
        \\out
        \\err
        \\```
        \\```console ignore
        \\$ rm -rf /
        \\```
    , &app_args);
    defer r.deinit();
    try r.expect(0, "a.md: 5 passed, 0 failed, 1 skipped\n", "");
}

test "only the programs given, and a shell only when allowed" {
    var f: Fixture = try .init();
    defer f.deinit();
    const text =
        \\```console
        \\$ touch x
        \\$ app hang
        \\```
        \\```console shell
        \\$ app fail 2>&1 | tail -n 1
        \\err
        \\```
    ;
    const args = app_args ++ [_][]const u8{ "--timeout", "200ms" };
    const r = try f.check(text, &args);
    defer r.deinit();
    try r.expect(1,
        \\a.md:2: `touch x`: not run: touch is not one of the programs given with --program
        \\a.md:3: `app hang`: not run: stopped: it was still running after --timeout
        \\a.md:6: `app fail 2>&1 | tail -n 1`: not run: the block is for a shell: see --shell
        \\a.md: 0 passed, 3 failed, 0 skipped
        \\
    , "");
    const marked = text[std.mem.indexOf(u8, text, "```console shell").?..];
    const allowed = try f.check(marked, &(app_args ++ .{"--shell"}));
    defer allowed.deinit();
    try allowed.expect(0, "a.md: 1 passed, 0 failed, 0 skipped\n", "");

    const none = try f.check(text, &.{ "--program", "nowhere" });
    defer none.deinit();
    try none.expect(1, "", "termancy: nowhere: no such program\n");
}

test "--update rewrites the document" {
    var f: Fixture = try .init();
    defer f.deinit();
    const r = try f.check("```console\n$ app fail\nsoon\n```\n", &(app_args ++ .{"--update"}));
    defer r.deinit();
    try r.expect(0, "a.md: 0 passed, 0 failed, 0 skipped, 1 rewritten\n", "");
    const now = try f.tmp.dir.readFileAlloc(testing.io, "a.md", testing.allocator, .unlimited);
    defer testing.allocator.free(now);
    try testing.expectEqualStrings("```console\n$ app fail\n? 3\nout\nerr\n```\n", now);
}
