//! The tests of `App.zig` that only need what it exports.

const std = @import("std");
const sets = @import("sets.zig");
const field_ = @import("field");
const builtin = @import("builtin");
const Command = @import("Command.zig");
const Flag = @import("Flag.zig");
const Context = @import("Context.zig");
const help = @import("help.zig");
const Messages = @import("Messages.zig");
const interrupt = @import("interrupt.zig");
const i18n = @import("i18n.zig");
const Level = @import("term").capability.Color;
const spec = @import("spec.zig");
const cli_testing = @import("testing.zig");
const App = @import("App.zig");
const Io = std.Io;
const exit_success = App.exit_success;
const exit_failure = App.exit_failure;
const exit_usage = App.exit_usage;
const exit_broken_pipe = App.exit_broken_pipe;
const Environment = App.Environment;
const run = App.run;
const testing = std.testing;

const Recorder = struct {
    events: std.ArrayList([]const u8) = .empty,
    fn record(ctx: *Context, event: []const u8) !void {
        const self = ctx.data(*Recorder);
        try self.events.append(testing.allocator, event);
    }
};

fn rootPre(ctx: *Context) !void {
    try Recorder.record(ctx, "root-pre");
}

fn rootPost(ctx: *Context) !void {
    try Recorder.record(ctx, "root-post");
}

fn leafPre(ctx: *Context) !void {
    try Recorder.record(ctx, "leaf-pre");
}

fn leafPost(ctx: *Context) !void {
    try Recorder.record(ctx, "leaf-post");
}

const GreetFlags = struct {
    name: []const u8 = "world",
    shout: bool = false,
};

const greet_flags = sets.flags(GreetFlags, field_.none, .{ .fields = .{
    .name = .{ .short = 'n' },
} });

fn greet(ctx: *Context, flags: GreetFlags) !void {
    try Recorder.record(ctx, "run");
    try ctx.out.print("hello, {s}{s}\n", .{ flags.name, if (flags.shout) "!" else "" });
}

fn failing(ctx: *Context) !void {
    return ctx.fail("cannot do {s}", .{"that"});
}

fn warns(ctx: *Context) !void {
    ctx.warn("careful", .{});
    try ctx.out.writeAll("done\n");
}

fn misused(ctx: *Context) !void {
    return ctx.usageError("bad {s}", .{"input"});
}

fn exits(ctx: *Context) !void {
    try ctx.out.writeAll("partial\n");
    return ctx.exit(130);
}

fn closedPipe(_: *Context) !void {
    return error.WriteFailed;
}

fn raw(_: *Context) !void {
    return error.DiskFull;
}

const test_root = spec.command(.{
    .name = "app",
    .summary = "Test app",
    .persistent_pre_run = rootPre,
    .persistent_post_run = rootPost,
    .subcommands = .{
        spec.command(.{
            .name = "greet",
            .summary = "Say hello",
            .flags = greet_flags,
            .pre_run = leafPre,
            .post_run = leafPost,
            .run = greet,
        }),
        spec.command(.{ .name = "fail", .run = failing }),
        spec.command(.{ .name = "raw", .run = raw }),
        spec.command(.{ .name = "misused", .run = misused }),
        spec.command(.{ .name = "warns", .run = warns }),
        spec.command(.{ .name = "pipe", .run = closedPipe }),
        spec.command(.{ .name = "exits", .run = exits }),
        spec.command(.{ .name = "old", .deprecated = "use warns", .run = warns }),
        spec.command(.{
            .name = "group",
            .subcommands = .{spec.command(.{ .name = "inner", .run = failing })},
        }),
    },
});

test "hooks run in order around the handler" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder };
    const r = try cli_testing.run(app, &.{ "greet", "-n", "zig", "--shout" }, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.status);
    try testing.expectEqualStrings("hello, zig!\n", r.out);
    const expected = [_][]const u8{ "root-pre", "leaf-pre", "run", "leaf-post", "root-post" };
    try testing.expectEqual(expected.len, recorder.events.items.len);
    for (expected, recorder.events.items) |e, got| try testing.expectEqualStrings(e, got);
}

test "exit statuses and messages" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder };

    const failed = try cli_testing.run(app, &.{"fail"}, .{});
    defer failed.deinit();
    try testing.expectEqual(1, failed.status);
    try testing.expectEqualStrings("app: cannot do that\n", failed.err);

    const raw_error = try cli_testing.run(app, &.{"raw"}, .{});
    defer raw_error.deinit();
    try testing.expectEqual(1, raw_error.status);
    try testing.expectEqualStrings("app: DiskFull\n", raw_error.err);

    const usage = try cli_testing.run(app, &.{ "greet", "--nmae", "x" }, .{});
    defer usage.deinit();
    try testing.expectEqual(2, usage.status);
    try testing.expectEqualStrings(
        "app: unknown flag: --nmae\nDid you mean --name?\nRun 'app greet --help' for usage.\n",
        usage.err,
    );
}

fn mapDiskFull(err: anyerror) ?u8 {
    return if (err == error.DiskFull) 74 else null;
}

test "error_status maps errors" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder, .error_status = mapDiskFull };
    const r = try cli_testing.run(app, &.{"raw"}, .{});
    defer r.deinit();
    try testing.expectEqual(74, r.status);
}

test "help, version, groups, and the help command" {
    const app: App = .{ .root = &test_root, .version = "1.0.0" };

    const version = try cli_testing.run(app, &.{"--version"}, .{});
    defer version.deinit();
    try testing.expectEqualStrings("app 1.0.0\n", version.out);

    const bare = try cli_testing.run(app, &.{}, .{});
    defer bare.deinit();
    try testing.expectEqual(0, bare.status);
    try testing.expect(std.mem.startsWith(u8, bare.out, "Test app\n\nUsage:\n  app <command>\n"));

    const group = try cli_testing.run(app, &.{"group"}, .{});
    defer group.deinit();
    try testing.expect(std.mem.indexOf(u8, group.out, "  app group <command>\n") != null);

    const help_command = try cli_testing.run(app, &.{ "help", "greet" }, .{});
    defer help_command.deinit();
    const flag_help = try cli_testing.run(app, &.{ "greet", "--help" }, .{});
    defer flag_help.deinit();
    try testing.expectEqualStrings(flag_help.out, help_command.out);
    try testing.expect(std.mem.startsWith(u8, help_command.out, "Say hello\n"));
}

test "completion built-ins" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    // `completion` is mounted as a real command, so the root's hooks run for it too.
    const app: App = .{ .root = &test_root, .data = &recorder };

    const candidates = try cli_testing.run(app, &.{ "__complete", "gr" }, .{});
    defer candidates.deinit();
    try testing.expectEqualStrings("greet\tSay hello\ngroup\t\n", candidates.out);

    const bash = try cli_testing.run(app, &.{ "completion", "bash" }, .{});
    defer bash.deinit();
    try testing.expectEqual(0, bash.status);
    try testing.expect(
        std.mem.indexOf(u8, bash.out, "complete -o default -F _app_complete app") != null,
    );

    const bad = try cli_testing.run(app, &.{ "completion", "tcsh" }, .{});
    defer bad.deinit();
    try testing.expectEqual(2, bad.status);
}

fn ownCompletion(ctx: *Context) !void {
    try ctx.out.writeAll("mine\n");
}

test "a root's own completion command is kept" {
    const root = comptime spec.command(.{
        .name = "app",
        .subcommands = .{spec.command(.{ .name = "completion", .run = ownCompletion })},
    });
    const app: App = .{ .root = &root };
    const r = try cli_testing.run(app, &.{"completion"}, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.status);
    try testing.expectEqualStrings("mine\n", r.out);
}

test "autocorrect asks, or runs, the command a typo is close to, only when interactive" {
    const Deploy = struct {
        fn run(ctx: *Context) !void {
            try ctx.out.print("deployed {d}\n", .{ctx.args.len});
        }
    };
    const tree = comptime spec.command(.{ .name = "app", .subcommands = .{
        spec.command(.{ .name = "deploy", .args = .{ .max = 1 }, .run = Deploy.run }),
    } });
    const asks: App = .{ .root = &tree, .autocorrect = .prompt };
    const yes = try cli_testing.run(asks, &.{ "deplyo", "x" }, .{ .stdin = "\n" });
    defer yes.deinit();
    try yes.expect(0, "deployed 1\n", "Did you mean \"deploy\"? [Y/n] ");
    const no = try cli_testing.run(asks, &.{"deplyo"}, .{ .stdin = "n\n" });
    defer no.deinit();
    try no.expect(2, "", "Did you mean \"deploy\"? [Y/n] app: unknown command \"deplyo\" " ++
        "for \"app\"\nDid you mean \"deploy\"?\nRun 'app --help' for usage.\n");
    // Without a terminal: the usage error, and nothing asked.
    const piped = try cli_testing.run(asks, &.{"deplyo"}, .{});
    defer piped.deinit();
    try testing.expectEqual(2, piped.status);
    try testing.expect(std.mem.indexOf(u8, piped.err, "[Y/n]") == null);

    const runs: App = .{ .root = &tree, .autocorrect = .run };
    const ran = try cli_testing.run(runs, &.{"deplyo"}, .{ .stdin = "" });
    defer ran.deinit();
    try ran.expect(0, "deployed 0\n", "app: warning: unknown command \"deplyo\"; " ++
        "running \"deploy\"\n");
    // Nothing close: the usage error.
    const far = try cli_testing.run(runs, &.{"zzzzzz"}, .{ .stdin = "" });
    defer far.deinit();
    try testing.expectEqual(2, far.status);
}

test "ctx.lock: one process at a time, naming the holder; released when the command ends" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const Job = struct {
        fn run(ctx: *Context) !void {
            try ctx.lock("job", .{});
            try ctx.out.writeAll("ran\n");
        }
    };
    const tree = comptime spec.command(.{ .name = "app", .subcommands = .{
        spec.command(.{ .name = "job", .run = Job.run }),
    } });
    const app: App = .{ .root = &tree };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const env = [_][2][]const u8{
        .{ "XDG_RUNTIME_DIR", dir }, .{ "TMPDIR", dir }, .{ "TEMP", dir },
    };

    // Free: the command runs, and the lock is let go when it ends.
    const first = try cli_testing.run(app, &.{"job"}, .{ .env = &env });
    defer first.deinit();
    try first.expect(0, "ran\n", "");
    const second = try cli_testing.run(app, &.{"job"}, .{ .env = &env });
    defer second.deinit();
    try second.expect(0, "ran\n", "");

    // Held by another handle (as by another process): refused, naming it.
    const holder = try tmp.dir.createFile(testing.io, "app/job.lock", .{ .read = true });
    defer holder.close(testing.io);
    try testing.expect(try holder.tryLock(testing.io, .exclusive));
    try holder.writePositionalAll(testing.io, "4242\n", 0);
    const refused = try cli_testing.run(app, &.{"job"}, .{ .env = &env });
    defer refused.deinit();
    try testing.expectEqual(1, refused.status);
    try testing.expectEqualStrings("", refused.out);
    if (builtin.os.tag == .windows) {
        try testing.expectEqualStrings("app: \"job\" is in use by another process; " ++
            "try again when it is done\n", refused.err);
    } else {
        try testing.expectEqualStrings("app: \"job\" is in use by process 4242; " ++
            "try again when it is done\n", refused.err);
    }
    holder.unlock(testing.io);
    const after = try cli_testing.run(app, &.{"job"}, .{ .env = &env });
    defer after.deinit();
    try after.expect(0, "ran\n", "");
}

test "usage_stats counts commands and flags, without values, for __usage" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const Flags = struct { force: bool = false, env: []const u8 = "dev" };
    const Deploy = struct {
        fn run(_: *Context, _: Flags) !void {}
    };
    const tree = comptime spec.command(.{ .name = "app", .subcommands = .{
        spec.command(.{ .name = "deploy", .flags = Flags, .run = Deploy.run }),
    } });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    // The state directory on each system.
    const env = [_][2][]const u8{
        .{ "XDG_STATE_HOME", dir }, .{ "HOME", dir }, .{ "LOCALAPPDATA", dir },
    };
    const app: App = .{ .root = &tree, .usage_stats = true };
    const runs = [_][]const []const u8{
        &.{ "deploy", "--force", "--env", "prod-secret" },
        &.{"deploy"},
        &.{ "deploy", "--help" },
    };
    for (runs) |args| {
        const ran = try cli_testing.run(app, args, .{ .env = &env });
        defer ran.deinit();
        try testing.expectEqual(0, ran.status);
    }
    const counts = try cli_testing.run(app, &.{"__usage"}, .{ .env = &env });
    defer counts.deinit();
    try counts.expect(0, "     2  deploy\n     1  deploy --env\n     1  deploy --force\n", "");
    if (builtin.os.tag == .linux) {
        const gpa = testing.allocator;
        const kept = try tmp.dir.readFileAlloc(testing.io, "app/usage", gpa, .unlimited);
        defer gpa.free(kept);
        try testing.expectEqualStrings("deploy --force --env\ndeploy\n", kept);
    }
    // Off: no file, no command.
    const off = try cli_testing.run(.{ .root = &tree }, &.{"__usage"}, .{ .env = &env });
    defer off.deinit();
    try testing.expectEqual(2, off.status);
}

test "markdown_help renders only for a terminal, even where color is forced" {
    const tree = comptime spec.command(.{ .name = "app", .description = "Reads **every** file." });
    const app: App = .{ .root = &tree, .markdown_help = help.markdown };
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var env: Environment = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = &environ,
        .out = &out.writer,
        .err = &out.writer,
        .color = .truecolor,
    };
    try testing.expectEqual(0, app.execute(env, &.{"--help"}));
    try testing.expect(std.mem.startsWith(u8, out.written(), "Reads **every** file.\n"));
    out.clearRetainingCapacity();
    env.rows = 50;
    try testing.expectEqual(0, app.execute(env, &.{"--help"}));
    try testing.expect(std.mem.indexOf(u8, out.written(), "**") == null);
}

test "help_command off, help for unknown commands, no version" {
    const off: App = .{ .root = &test_root, .help_command = false };
    const help_word = try cli_testing.run(off, &.{"help"}, .{});
    defer help_word.deinit();
    try testing.expectEqual(2, help_word.status);
    try testing.expectEqualStrings(
        "app: unknown command \"help\" for \"app\"\nRun 'app --help' for usage.\n",
        help_word.err,
    );
    const listing = try cli_testing.run(off, &.{}, .{});
    defer listing.deinit();
    try testing.expect(std.mem.indexOf(u8, listing.out, "Additional Commands") == null);

    const app: App = .{ .root = &test_root };
    const unknown = try cli_testing.run(app, &.{ "help", "greeet" }, .{});
    defer unknown.deinit();
    try testing.expectEqual(2, unknown.status);
    try testing.expectEqualStrings(
        "app: unknown command \"greeet\" for \"app\"\nDid you mean \"greet\"?\n" ++
            "Run 'app --help' for usage.\n",
        unknown.err,
    );
    const nested = try cli_testing.run(app, &.{ "help", "group", "inner" }, .{});
    defer nested.deinit();
    try testing.expectEqual(0, nested.status);
    try testing.expect(std.mem.startsWith(u8, nested.out, "Usage:\n  app group inner [flags]\n"));

    const version = try cli_testing.run(app, &.{"--version"}, .{});
    defer version.deinit();
    try testing.expectEqual(2, version.status);
    try testing.expectEqualStrings(
        "app: unknown flag: --version\nRun 'app --help' for usage.\n",
        version.err,
    );
}

const LegacyFlags = struct {
    legacy: bool = false,
};

const legacy_flags = sets.flags(LegacyFlags, field_.Set(.{field_.Spec(LegacyFlags){ .fields = .{
    .legacy = .{ .deprecated = "drop it" },
} }}), .{});

test "deprecated flags and commands warn on stderr and still run" {
    const root = comptime spec.command(.{
        .name = "app",
        .subcommands = .{spec.command(.{
            .name = "old",
            .deprecated = "use new",
            .flags = legacy_flags,
            .run = struct {
                fn run(ctx: *Context, flags: LegacyFlags) !void {
                    try ctx.out.print("legacy={}\n", .{flags.legacy});
                }
            }.run,
        })},
    });
    const app: App = .{ .root = &root, .name = "tool" };
    const r = try cli_testing.run(app, &.{ "old", "--legacy" }, .{});
    defer r.deinit();
    try testing.expectEqual(0, r.status);
    try testing.expectEqualStrings("legacy=true\n", r.out);
    try testing.expectEqualStrings(
        "tool: warning: command \"old\" is deprecated: use new\n" ++
            "tool: warning: flag --legacy is deprecated: drop it\n",
        r.err,
    );
}

test "post hooks do not run when the handler fails" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const root = comptime spec.command(.{
        .name = "app",
        .persistent_pre_run = rootPre,
        .persistent_post_run = rootPost,
        .subcommands = .{spec.command(.{
            .name = "x",
            .pre_run = leafPre,
            .post_run = leafPost,
            .run = raw,
        })},
    });
    const app: App = .{ .root = &root, .data = &recorder };
    const r = try cli_testing.run(app, &.{"x"}, .{});
    defer r.deinit();
    try testing.expectEqual(1, r.status);
    const expected = [_][]const u8{ "root-pre", "leaf-pre" };
    try testing.expectEqual(expected.len, recorder.events.items.len);
    for (expected, recorder.events.items) |e, got| try testing.expectEqualStrings(e, got);
}

test "executeLine runs a line of a shell" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder };
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const env: Environment = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = &environ,
        .out = &out.writer,
        .err = &err.writer,
    };
    try testing.expectEqual(0, app.executeLine(env, "greet -n 'big zig' --shout # loud"));
    try testing.expectEqualStrings("hello, big zig!\n", out.written());
    try testing.expectEqual(2, app.executeLine(env, "greet -n \"open"));
    try testing.expectEqualStrings("app: unterminated quote\n", err.written());
}

fn mapNothing(_: anyerror) ?u8 {
    return null;
}

test "error_status returning null falls back to 1 and the error name" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder, .error_status = mapNothing };
    const r = try cli_testing.run(app, &.{"raw"}, .{});
    defer r.deinit();
    try testing.expectEqual(1, r.status);
    try testing.expectEqualStrings("app: DiskFull\n", r.err);
    // `ctx.fail` is never passed to the map, and prints nothing more.
    const failed = try cli_testing.run(app, &.{"fail"}, .{});
    defer failed.deinit();
    try testing.expectEqual(1, failed.status);
    try testing.expectEqualStrings("app: cannot do that\n", failed.err);
}

test "ctx.usage exits 2 and points at help" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder };
    const r = try cli_testing.run(app, &.{"misused"}, .{});
    defer r.deinit();
    try testing.expectEqual(2, r.status);
    try testing.expectEqualStrings("app: bad input\nRun 'app misused --help' for usage.\n", r.err);
}

test "-q and --quiet suppress warnings but not output or errors" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder };

    const loud = try cli_testing.run(app, &.{"warns"}, .{});
    defer loud.deinit();
    try testing.expectEqualStrings("app: warning: careful\n", loud.err);

    const quiet = try cli_testing.run(app, &.{ "warns", "-q" }, .{});
    defer quiet.deinit();
    try testing.expectEqualStrings("", quiet.err);
    try testing.expectEqualStrings("done\n", quiet.out);

    const deprecated = try cli_testing.run(app, &.{ "--quiet", "old" }, .{});
    defer deprecated.deinit();
    try testing.expectEqualStrings("", deprecated.err);

    const failed = try cli_testing.run(app, &.{ "-q", "fail" }, .{});
    defer failed.deinit();
    try testing.expectEqualStrings("app: cannot do that\n", failed.err);

    const help_text = try cli_testing.run(app, &.{ "warns", "--help" }, .{});
    defer help_text.deinit();
    try testing.expect(std.mem.indexOf(u8, help_text.out, "-q, --quiet") != null);

    const off: App = .{ .root = &test_root, .data = &recorder, .quiet_flag = false };
    const rejected = try cli_testing.run(off, &.{ "warns", "-q" }, .{});
    defer rejected.deinit();
    try testing.expectEqual(2, rejected.status);
}

test "--color overrides the detected color, only with color_flag" {
    const gpa = testing.allocator;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var recorder: Recorder = .{};
    defer recorder.events.deinit(gpa);
    const app: App = .{ .root = &test_root, .data = &recorder, .color_flag = true };
    const Case = struct { []const []const u8, Level, bool };
    for ([_]Case{
        .{ &.{ "fail", "--color", "always" }, .none, true },
        .{ &.{ "--color=never", "fail" }, .basic, false },
        .{ &.{ "fail", "--color", "auto" }, .basic, true },
        .{ &.{"fail"}, .none, false },
    }) |case| {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const env: Environment = .{
            .io = testing.io,
            .gpa = gpa,
            .environ = &environ,
            .out = &out.writer,
            .err = &err.writer,
            .color = case[1],
            .err_color = case[1],
        };
        try testing.expectEqual(exit_failure, app.execute(env, case[0]));
        const colored = std.mem.indexOfScalar(u8, err.written(), 0x1b) != null;
        try testing.expectEqual(case[2], colored);
    }
    const help_text = try cli_testing.run(app, &.{"--help"}, .{});
    defer help_text.deinit();
    try testing.expect(std.mem.indexOf(u8, help_text.out, "--color <when>") != null);
    const values = try cli_testing.run(app, &.{ "__complete", "greet", "--color", "" }, .{});
    defer values.deinit();
    try testing.expectEqualStrings("auto\nalways\nnever\n", values.out);
    const bad = try cli_testing.run(app, &.{ "greet", "--color", "pink" }, .{});
    defer bad.deinit();
    try testing.expectEqual(exit_usage, bad.status);
    const off: App = .{ .root = &test_root, .data = &recorder };
    const unknown = try cli_testing.run(off, &.{ "greet", "--color", "never" }, .{});
    defer unknown.deinit();
    try testing.expectEqual(exit_usage, unknown.status);
}

test "a failed write ends quietly with the broken-pipe status" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder };
    const r = try cli_testing.run(app, &.{"pipe"}, .{});
    defer r.deinit();
    try testing.expectEqual(exit_broken_pipe, r.status);
    try testing.expectEqualStrings("", r.err);
}

test "ctx.exit ends with that status and keeps the output" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const app: App = .{ .root = &test_root, .data = &recorder };
    const r = try cli_testing.run(app, &.{"exits"}, .{});
    defer r.deinit();
    try testing.expectEqual(130, r.status);
    try testing.expectEqualStrings("partial\n", r.out);
    try testing.expectEqualStrings("", r.err);
}

const RangeFlags = struct {
    low: u32 = 0,
    high: u32 = 10,
    tags: []const []const u8 = &.{},
};

fn ordered(flags: RangeFlags, w: *std.Io.Writer) !void {
    if (flags.low > flags.high) {
        return field_.fail(
            w,
            "--low ({0}) must not exceed --high ({1})",
            .{ flags.low, flags.high },
        );
    }
}

const range_flags = sets.flags(RangeFlags, field_.Set(.{field_.Spec(RangeFlags){
    .fields = .{
        .high = .{ .checks = &.{.max(100)} },
        .tags = .{ .checks = &.{.maxLen(1)}, .each = &.{.minLen(2)} },
    },
    .checks = &.{.from(ordered)},
}}), .{ .fields = .{ .tags = .{ .name = "tag" } } });

fn printRange(ctx: *Context, flags: RangeFlags) !void {
    try ctx.out.print("{d}..{d}\n", .{ flags.low, flags.high });
}

const range_root = spec.command(.{ .name = "app", .flags = range_flags, .run = printRange });

test "checks across a flags struct's fields run before the handler, every failure at once" {
    const app: App = .{ .root = &range_root };
    const ok = try cli_testing.run(app, &.{ "--low", "2" }, .{});
    defer ok.deinit();
    try ok.expect(0, "2..10\n", "");
    const bad = try cli_testing.run(app, &.{ "--low", "20" }, .{});
    defer bad.deinit();
    try bad.expect(2, "", "app: --low (20) must not exceed --high (10)\n" ++
        "Run 'app --help' for usage.\n");
    // A value's own check fails as it is parsed; a list's, once it is whole.
    const high = try cli_testing.run(app, &.{ "--high", "200" }, .{});
    defer high.deinit();
    try high.expect(2, "", "app: invalid value \"200\" for flag --high: must be at most 100\n" ++
        "Run 'app --help' for usage.\n");
    const tags = try cli_testing.run(app, &.{ "--tag", "ab", "--tag", "cd", "--low", "20" }, .{});
    defer tags.deinit();
    try tags.expect(2, "", "app: --tag: must be at most 1 long\n" ++
        "app: --low (20) must not exceed --high (10)\n" ++
        "Run 'app --help' for usage.\n");
}

const EchoFlags = struct {
    loud: bool = false,
};

fn echo(ctx: *Context, flags: EchoFlags) !void {
    try ctx.out.print("{s}", .{if (flags.loud) "loud " else ""});
    for (ctx.args) |arg| try ctx.out.print("[{s}]", .{arg});
    try ctx.out.writeAll(" |");
    for (ctx.passthrough) |arg| try ctx.out.print(" {s}", .{arg});
    try ctx.out.writeByte('\n');
}

const words_root = spec.command(.{
    .name = "app",
    .subcommands = .{
        spec.command(.{
            .name = "echo",
            .flags = EchoFlags,
            .args = .{ .max = null },
            .run = echo,
        }),
        spec.command(.{
            .name = "exec",
            .flags = EchoFlags,
            .args = .{ .max = 1, .passthrough = true },
            .run = echo,
        }),
        spec.command(.{
            .name = "wrap",
            .flags = EchoFlags,
            .args = .{ .max = null, .interspersed = false },
            .run = echo,
        }),
        spec.command(.{ .name = "explain", .run = noop }),
        spec.command(.{ .name = "export", .aliases = &.{"ex"}, .run = noop }),
    },
});

fn noop(_: *Context) !void {}

fn expectRun(
    app: App,
    args: []const []const u8,
    status: u8,
    out: []const u8,
    err: []const u8,
) !void {
    const result = try cli_testing.run(app, args, .{});
    defer result.deinit();
    try result.expect(status, out, err);
}

test "passthrough arguments and commands that are not interspersed" {
    const app: App = .{ .root = &words_root };
    try expectRun(app, &.{ "echo", "a", "--loud", "--", "--b" }, 0, "loud [a][--b] |\n", "");
    const exec_args = [_][]const u8{ "exec", "x", "--", "cmd", "--loud", "--" };
    try expectRun(app, &exec_args, 0, "[x] | cmd --loud --\n", "");
    const wrap_args = [_][]const u8{ "wrap", "--loud", "cmd", "--loud", "-x" };
    try expectRun(app, &wrap_args, 0, "loud [cmd][--loud][-x] |\n", "");
}

test "prefix matching, when asked for" {
    const off: App = .{ .root = &words_root };
    try expectRun(off, &.{"ech"}, 2, "", "app: unknown command \"ech\" for \"app\"\n" ++
        "Did you mean \"echo\"?\nRun 'app --help' for usage.\n");
    const on: App = .{ .root = &words_root, .prefix_matching = true };
    try expectRun(on, &.{ "ech", "a" }, 0, "[a] |\n", "");
    try expectRun(on, &.{"expl"}, 0, "", "");
    try expectRun(on, &.{"ex"}, 0, "", ""); // An alias, exactly.
    try expectRun(on, &.{"exp"}, 2, "", "app: ambiguous command \"exp\" for \"app\": " ++
        "could be explain or export\nRun 'app --help' for usage.\n");
}

test "response files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "args.txt",
        .data = "--loud 'two words' # a comment\nthree\n",
    });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const at = try std.fmt.allocPrint(testing.allocator, "@{s}/args.txt", .{dir});
    defer testing.allocator.free(at);
    const missing = try std.fmt.allocPrint(testing.allocator, "@{s}/missing.txt", .{dir});
    defer testing.allocator.free(missing);

    const on: App = .{ .root = &words_root, .response_files = true };
    try expectRun(on, &.{ "echo", at, "four" }, 0, "loud [two words][three][four] |\n", "");
    const literal = try std.fmt.allocPrint(testing.allocator, "[{s}] |\n", .{at});
    defer testing.allocator.free(literal);
    try expectRun(on, &.{ "echo", "--", at }, 0, literal, "");
    try expectRun(on, &.{ "echo", "@" }, 0, "[@] |\n", "");
    const failed = try cli_testing.run(on, &.{ "echo", missing }, .{});
    defer failed.deinit();
    try testing.expectEqual(2, failed.status);
    try testing.expect(std.mem.endsWith(u8, failed.err, "missing.txt: FileNotFound\n"));

    const off: App = .{ .root = &words_root };
    try expectRun(off, &.{ "echo", "@x" }, 0, "[@x] |\n", "");
}

const CopyArgs = struct {
    mode: enum { fast, safe },
    count: u8 = 1,
    files: []const []const u8 = &.{},
};

const copy_args = sets.args(
    CopyArgs,
    field_.none,
    .{ .fields = .{ .files = .{ .name = "file" } } },
);

fn copy(ctx: *Context, flags: EchoFlags, args: CopyArgs) !void {
    try ctx.out.print("{t} x{d}{s}", .{ args.mode, args.count, if (flags.loud) " loud" else "" });
    for (args.files) |file| try ctx.out.print(" {s}", .{file});
    try ctx.out.writeByte('\n');
}

fn copyArgsOnly(ctx: *Context, args: CopyArgs) !void {
    try ctx.out.print("{t}\n", .{args.mode});
}

const typed_root = spec.command(.{
    .name = "app",
    .subcommands = .{
        spec.command(.{ .name = "copy", .flags = EchoFlags, .args = copy_args, .run = copy }),
        spec.command(.{ .name = "mode", .args = copy_args, .run = copyArgsOnly }),
    },
});

test "typed positionals" {
    const copy_command = typed_root.subcommands[0];
    try testing.expectEqualStrings("<mode> [count] [file...]", copy_command.args.usage);
    try testing.expectEqual(1, copy_command.args.min);
    try testing.expectEqual(null, copy_command.args.max);

    const app: App = .{ .root = &typed_root };
    try expectRun(app, &.{ "copy", "safe" }, 0, "safe x1\n", "");
    try expectRun(app, &.{ "copy", "fast", "3", "a", "--loud", "b" }, 0, "fast x3 loud a b\n", "");
    try expectRun(app, &.{ "mode", "fast" }, 0, "fast\n", "");
    try expectRun(app, &.{ "copy", "slow" }, 2, "", "app: invalid value \"slow\" for <mode>: " ++
        "expected fast|safe\nRun 'app copy --help' for usage.\n");
    try expectRun(app, &.{"copy"}, 2, "", "app: \"app copy\" requires at least 1 argument, " ++
        "received 0\nRun 'app copy --help' for usage.\n");
    try expectRun(app, &.{ "__complete", "copy", "" }, 0, "fast\nsafe\n", "");
    try expectRun(app, &.{ "__complete", "copy", "fast", "" }, 0, "", "");
}

test "plugins run from PATH, show in root help, and complete" {
    if (!std.process.can_spawn) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const windows = builtin.os.tag == .windows;
    const script = if (windows)
        "@if \"%~1\"==\"a\" if \"%~2\"==\"--flag\" exit /b 7\r\n@exit /b 1\r\n"
    else
        "#!/bin/sh\n[ \"$1\" = a ] && [ \"$2\" = --flag ] && exit 7\nexit 1\n";
    const permissions: Io.File.Permissions = .executable_file;
    const name = if (windows) "app-hello.cmd" else "app-hello";
    const file = try tmp.dir.createFile(testing.io, name, .{ .permissions = permissions });
    try file.writeStreamingAll(testing.io, script);
    file.close(testing.io);
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);

    const app: App = .{ .root = &words_root, .plugin_prefix = "app-" };
    // cmd.exe, which runs a batch file, does not start without `SystemRoot`.
    const root = if (windows) testing.environ.getAlloc(testing.allocator, "SystemRoot") catch
        return error.SkipZigTest else "";
    defer if (windows) testing.allocator.free(root);
    const env: []const [2][]const u8 = if (windows)
        &.{ .{ "PATH", dir }, .{ "SystemRoot", root } }
    else
        &.{.{ "PATH", dir }};
    const ran = try cli_testing.run(app, &.{ "hello", "a", "--flag" }, .{ .env = env });
    defer ran.deinit();
    try ran.expect(7, "", "");

    const help_text = try cli_testing.run(app, &.{"--help"}, .{ .env = env });
    defer help_text.deinit();
    try testing.expect(std.mem.indexOf(u8, help_text.out, "\nPlugins:\n  hello\n\n") != null);

    const completed = try cli_testing.run(app, &.{ "__complete", "h" }, .{ .env = env });
    defer completed.deinit();
    try completed.expect(0, "help\tHelp about any command\nhello\n", "");

    // Not found: the usual unknown-command error.
    const missing = try cli_testing.run(app, &.{"nope"}, .{ .env = env });
    defer missing.deinit();
    try testing.expectEqual(2, missing.status);
}

const german: Messages = .{
    .unknown_command = "unbekannter Befehl \"{0}\" für \"{1}\"",
    .run_help = "Hilfe: '{0} --help'",
    .did_you_mean = "Meinten Sie \"{0}\"?",
    .heading_usage = "Aufruf",
    .heading_flags = "Optionen",
    .help_flag = "Hilfe zu {0}",
};

test "a replaced message table" {
    const app: App = .{ .root = &words_root, .messages = &german };
    try expectRun(app, &.{"ech"}, 2, "", "app: unbekannter Befehl \"ech\" für \"app\"\n" ++
        "Meinten Sie \"echo\"?\nHilfe: 'app --help'\n");
    const text = try cli_testing.run(app, &.{ "echo", "--help" }, .{});
    defer text.deinit();
    try testing.expect(std.mem.startsWith(u8, text.out, "Aufruf:\n  app echo [flags] [args...]\n"));
    try testing.expect(std.mem.indexOf(u8, text.out, "\nOptionen:\n") != null);
    try testing.expect(std.mem.indexOf(u8, text.out, "Hilfe zu echo\n") != null);
}

fn sleepy(ctx: *Context) !void {
    try Recorder.record(ctx, "run");
    interrupt.request(); // As Ctrl-C would, once the command is running.
    try ctx.io.sleep(.fromSeconds(30), .awake);
    try Recorder.record(ctx, "not reached");
}

fn tidy(ctx: *Context) !void {
    try Recorder.record(ctx, "cleanup");
}

fn failing2(ctx: *Context) !void {
    try Recorder.record(ctx, "run");
    return ctx.fail("broke", .{});
}

const cleanup_root = spec.command(.{
    .name = "app",
    .cleanup = tidy,
    .subcommands = .{
        spec.command(.{ .name = "sleep", .run = sleepy }),
        spec.command(.{ .name = "fail", .run = failing2 }),
    },
});

test "cleanup hooks run after a failure, and after Ctrl-C cancels the command" {
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);

    const plain: App = .{ .root = &cleanup_root, .data = &recorder };
    try expectRun(plain, &.{"fail"}, 1, "", "app: broke\n");
    try testing.expectEqual(2, recorder.events.items.len);
    try testing.expectEqualStrings("cleanup", recorder.events.items[1]);

    if (!interrupt.supported) return;
    recorder.events.clearRetainingCapacity();
    const cancelling: App = .{
        .root = &cleanup_root,
        .data = &recorder,
        .cancel_on_interrupt = true,
    };
    const start: Io.Timestamp = .now(testing.io, .awake);
    try expectRun(cancelling, &.{"sleep"}, 130, "", "");
    try testing.expect(start.untilNow(testing.io, .awake).toMilliseconds() < 5000);
    try testing.expectEqual(2, recorder.events.items.len);
    try testing.expectEqualStrings("run", recorder.events.items[0]);
    try testing.expectEqualStrings("cleanup", recorder.events.items[1]);
}

const LoginFlags = struct {
    user: []const u8,
    port: u16,
    mode: enum { fast, safe } = .fast,
};

const login_flags = sets.flags(LoginFlags, field_.Set(.{field_.Spec(LoginFlags){ .fields = .{
    .port = .{ .checks = &.{.min(1)} },
} }}), .{ .fields = .{
    .user = .{ .prompt = "User" },
    .port = .{ .prompt = "Port" },
} });

fn login(ctx: *Context, flags: LoginFlags) !void {
    try ctx.out.print("{s}@{d}\n", .{ flags.user, flags.port });
}

const login_root = spec.command(.{ .name = "app", .flags = login_flags, .run = login });

test "missing flags are asked for in an interactive run" {
    const app: App = .{ .root = &login_root };
    // Not interactive: the usual usage error.
    try expectRun(app, &.{}, 2, "", "app: required flag --user is not set\n" ++
        "Run 'app --help' for usage.\n");

    const asked = try cli_testing.run(app, &.{"--port=8"}, .{ .stdin = "ann\n" });
    defer asked.deinit();
    try asked.expect(0, "ann@8\n", "User: ");

    // An invalid answer is refused with the reason, and asked again.
    const again = try cli_testing.run(app, &.{}, .{ .stdin = "ann\nx\n0\n9\n" });
    defer again.deinit();
    try again.expect(0, "ann@9\n", "User: Port: invalid value \"x\" for flag --port: " ++
        "expected int\nPort: invalid value \"0\" for flag --port: must be at least 1\nPort: ");

    // No answer: the usage error after all.
    const ended = try cli_testing.run(app, &.{}, .{ .stdin = "ann\n" });
    defer ended.deinit();
    try ended.expect(2, "", "User: Port: app: required flag --port is not set\n" ++
        "Run 'app --help' for usage.\n");
}

const RenameArgs = struct {
    mode: enum { fast, safe },
    count: u8,
    rest: []const []const u8 = &.{},
};

const rename_args = sets.args(
    RenameArgs,
    field_.none,
    .{ .fields = .{ .mode = .{ .prompt = "Mode" }, .count = .{ .prompt = "Count" } } },
);

fn rename(ctx: *Context, args: RenameArgs) !void {
    try ctx.out.print("{t} {d} {d}\n", .{ args.mode, args.count, args.rest.len });
}

const PartlyArgs = struct {
    first: []const u8,
    second: []const u8,
};

const partly_args = sets.args(
    PartlyArgs,
    field_.none,
    .{ .fields = .{ .second = .{ .prompt = "Second" } } },
);

fn partly(ctx: *Context, args: PartlyArgs) !void {
    try ctx.out.print("{s} {s}\n", .{ args.first, args.second });
}

const asking_root = spec.command(.{
    .name = "app",
    .subcommands = .{
        spec.command(.{ .name = "rename", .args = rename_args, .run = rename }),
        spec.command(.{ .name = "partly", .args = partly_args, .run = partly }),
    },
});

test "missing positionals with a .prompt are asked for in an interactive run" {
    const app: App = .{ .root = &asking_root };
    try expectRun(app, &.{"rename"}, 2, "", "app: \"app rename\" requires at least 2 " ++
        "arguments, received 0\nRun 'app rename --help' for usage.\n");

    const both = try cli_testing.run(app, &.{"rename"}, .{ .stdin = "fast\n3\n" });
    defer both.deinit();
    try both.expect(0, "fast 3 0\n", "Mode [fast/safe]: Count: ");

    // Only the missing one, re-asked until valid.
    const one = try cli_testing.run(app, &.{ "rename", "safe" }, .{ .stdin = "x\n7\n" });
    defer one.deinit();
    try one.expect(0, "safe 7 0\n", "Count: invalid value \"x\" for <count>: expected int\n" ++
        "Count: ");

    const ended = try cli_testing.run(app, &.{"rename"}, .{ .stdin = "safe\n" });
    defer ended.deinit();
    try ended.expect(2, "", "Mode [fast/safe]: Count: app: \"app rename\" requires at least " ++
        "2 arguments, received 1\nRun 'app rename --help' for usage.\n");

    // `first` has no prompt, so nothing is asked: the usual error.
    const partial = try cli_testing.run(app, &.{"partly"}, .{ .stdin = "a\nb\n" });
    defer partial.deinit();
    try partial.expect(2, "", "app: \"app partly\" requires at least 2 arguments, " ++
        "received 0\nRun 'app partly --help' for usage.\n");
    const second = try cli_testing.run(app, &.{ "partly", "a" }, .{ .stdin = "b\n" });
    defer second.deinit();
    try second.expect(0, "a b\n", "Second: ");
}

fn reportOk(ctx: *Context) !void {
    try ctx.out.writeAll("ok\n");
}

const shell_root = spec.command(.{
    .name = "app",
    .repl = true,
    .subcommands = .{
        spec.command(.{ .name = "status", .summary = "Show the status", .run = reportOk }),
        spec.command(.{
            .name = "db",
            .repl = true,
            .subcommands = .{spec.command(.{ .name = "ping", .run = reportOk })},
        }),
    },
});

test "a bare command with .repl starts a shell when interactive, else shows help" {
    const app: App = .{ .root = &shell_root };
    const help_text = try cli_testing.run(app, &.{}, .{});
    defer help_text.deinit();
    try testing.expect(std.mem.indexOf(u8, help_text.out, "Show the status") != null);

    const root_shell = try cli_testing.run(app, &.{}, .{ .stdin = "status\ndb ping\nexit\n" });
    defer root_shell.deinit();
    try root_shell.expect(0, "ok\nok\n", "app> app> app> ");

    // Inside a group, lines run under it, and `help` is about its commands.
    const group = try cli_testing.run(app, &.{"db"}, .{ .stdin = "ping\nhelp ping\nnope\n" });
    defer group.deinit();
    try testing.expectEqual(exit_usage, group.status);
    try testing.expect(std.mem.startsWith(u8, group.out, "ok\nUsage:\n  app db ping"));
    try testing.expect(std.mem.indexOf(u8, group.err, "unknown command \"nope\" for \"app db\"") !=
        null);

    // Anything besides the command's name, and the help, as before.
    const flagged = try cli_testing.run(app, &.{ "db", "--help" }, .{ .stdin = "ping\n" });
    defer flagged.deinit();
    try testing.expect(std.mem.startsWith(u8, flagged.out, "Usage:\n  app db <command>"));
    try testing.expectEqualStrings("", flagged.err);
}

test "help taller than the terminal goes through the pager" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const paged = try std.fs.path.join(gpa, &.{ dir, "paged" });
    defer gpa.free(paged);
    // A pager that copies its input to `paged`; on Windows `findstr "^"` does it exactly.
    const command = if (builtin.os.tag == .windows) command: {
        try tmp.dir.writeFile(io, .{
            .sub_path = "pager.cmd",
            .data = "@echo off\r\n\"%SystemRoot%\\System32\\findstr.exe\" \"^\" > \"%~1\"\r\n",
        });
        break :command try std.fmt.allocPrint(gpa, "{s}\\pager.cmd {s}", .{ dir, paged });
    } else try std.fmt.allocPrint(gpa, "sh -c 'cat >\"$0\"' {s}", .{paged});
    defer gpa.free(command);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("PAGER", command);
    if (builtin.os.tag == .windows) {
        // cmd.exe, which runs a batch file, does not start without `SystemRoot`.
        const root = testing.environ.getAlloc(gpa, "SystemRoot") catch return error.SkipZigTest;
        defer gpa.free(root);
        try environ.put("SystemRoot", root);
    }
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const app: App = .{ .root = &test_root, .pager = true };
    const env: Environment = .{
        .io = io,
        .gpa = gpa,
        .environ = &environ,
        .out = &out.writer,
        .err = &err.writer,
        .rows = 3,
    };
    try testing.expectEqual(exit_success, app.execute(env, &.{"--help"}));
    try testing.expectEqualStrings("", out.written());
    const text = try tmp.dir.readFileAlloc(io, "paged", gpa, .unlimited);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Usage:\n  app <command>") != null);
    // Help that fits, or no terminal: written as usual.
    var tall = env;
    tall.rows = 500;
    try testing.expectEqual(exit_success, app.execute(tall, &.{"--help"}));
    try testing.expectEqualStrings(text, out.written());
}

const I18nFlags = struct {
    count: u32 = 1,
};

fn below100(count: u32, w: *std.Io.Writer) !void {
    if (count >= 100) return field_.fail(w, "{0} at once is over {1}", .{ count, 99 });
}

const i18n_flags = sets.flags(I18nFlags, field_.Set(.{field_.Spec(I18nFlags){ .fields = .{
    .count = .{ .help = "How many files", .checks = &.{.from(below100)} },
} }}), .{ .fields = .{
    .count = .{ .short = 'n' },
} });

fn i18nClean(ctx: *Context, flags: I18nFlags) !void {
    const line = try ctx.plural(
        flags.count,
        "Deleted {0} file",
        "Deleted {0} files",
        .{flags.count},
    );
    try ctx.out.print("{s}\n", .{line});
}

const i18n_root = spec.command(.{
    .name = "app",
    .summary = "Tidy things",
    .subcommands = &.{spec.command(.{
        .name = "clean",
        .summary = "Remove old files",
        .flags = i18n_flags,
        .run = i18nClean,
    })},
});

const i18n_german: i18n.Translation = .{
    .locale = "de",
    .messages = &i18n.messages.german,
    .strings = &.{
        .{ "Tidy things", "Räumt auf" },
        .{ "Remove old files", "Alte Dateien entfernen" },
        .{ "How many files", "Wie viele Dateien" },
        .{ "Deleted {0} files", "{0} Datei gelöscht|{0} Dateien gelöscht" },
        .{ "{0} at once is over {1}", "{0} auf einmal sind mehr als {1}" },
    },
};

const PutArgs = struct { files: []const []const u8 = &.{} };

const put_args = sets.args(PutArgs, field_.Set(.{field_.Spec(PutArgs){ .fields = .{
    .files = .{ .each = &.{.minLen(2)} },
} }}), .{ .fields = .{ .files = .{ .name = "file" } } });

fn put(_: *Context, _: PutArgs) !void {}

test "which value of a list failed, in the user's language" {
    const root = comptime spec.command(.{ .name = "app", .args = put_args, .run = put });
    const app: App = .{ .root = &root, .translations = &.{i18n_german} };
    try expectRun(app, &.{ "ab", "c" }, 2, "", "app: <file> (value 2): must be at least 2 long\n" ++
        "Run 'app --help' for usage.\n");
    const de = try cli_testing.run(app, &.{ "ab", "c" }, .{ .env = &.{.{ "LANG", "de" }} });
    defer de.deinit();
    try testing.expect(std.mem.startsWith(
        u8,
        de.err,
        "app: <file> (Wert 2): muss mindestens 2 lang sein\n",
    ));
}

test "translations: help, the library's sentences, and the app's own, by locale" {
    const app: App = .{ .root = &i18n_root, .translations = &.{i18n_german} };
    const help_de = try cli_testing.run(app, &.{ "clean", "--help" }, .{
        .env = &.{.{ "LANG", "de_DE.UTF-8" }},
    });
    defer help_de.deinit();
    try testing.expectEqualStrings(
        \\Alte Dateien entfernen
        \\
        \\Aufruf:
        \\  app clean [Optionen]
        \\
        \\Optionen:
        \\  -n, --count <int>   Wie viele Dateien (Standard: 1)
        \\  -h, --help          Hilfe zu clean
        \\  -q, --quiet         Warnungen unterdrücken
        \\
    , help_de.out);
    const two = try cli_testing.run(app, &.{ "clean", "-n", "2" }, .{
        .env = &.{.{ "LC_ALL", "de" }},
    });
    defer two.deinit();
    try two.expect(0, "2 Dateien gelöscht\n", "");
    const one = try cli_testing.run(
        app,
        &.{ "clean", "-n", "1" },
        .{ .env = &.{.{ "LANG", "de" }} },
    );
    defer one.deinit();
    try one.expect(0, "1 Datei gelöscht\n", "");
    const unknown = try cli_testing.run(app, &.{"clan"}, .{ .env = &.{.{ "LANG", "de" }} });
    defer unknown.deinit();
    try testing.expect(std.mem.startsWith(u8, unknown.err, "app: unbekannter Befehl \"clan\""));
    // A check's own words too, by their template, with the arguments filled in.
    const many = try cli_testing.run(app, &.{ "clean", "-n", "100" }, .{
        .env = &.{.{ "LANG", "de" }},
    });
    defer many.deinit();
    try testing.expect(std.mem.indexOf(u8, many.err, "100 auf einmal sind mehr als 99") != null);
    // No translation for the locale, or none set: English.
    const french = try cli_testing.run(
        app,
        &.{ "clean", "-n", "2" },
        .{ .env = &.{.{ "LANG", "fr" }} },
    );
    defer french.deinit();
    try french.expect(0, "Deleted 2 files\n", "");
    var forced = app;
    forced.locale = "de_CH";
    const swiss = try cli_testing.run(forced, &.{ "clean", "-n", "1" }, .{});
    defer swiss.deinit();
    try swiss.expect(0, "1 Datei gelöscht\n", "");
}

const ToolFlags = struct {
    name: []const u8 = "anon",
    key: ?[]const u8 = null,
    cert: ?[]const u8 = null,
    beta: bool = false,
};

const tool_flags = sets.flags(ToolFlags, field_.Set(.{field_.Spec(ToolFlags){ .fields = .{
    .name = .{ .checks = &.{ .minLen(2), .maxLen(5) } },
} }}), .{ .fields = .{
    .key = .{ .requires = &.{.cert} },
    .beta = .{ .feature = "APP_BETA" },
} });

const Row = struct { name: []const u8, size: u32 };

fn toolWipe(ctx: *Context, flags: ToolFlags) !void {
    if (ctx.dry_run) return ctx.out.print("would wipe {s}\n", .{flags.name});
    try ctx.out.print("wiped {s}\n", .{flags.name});
}

fn toolList(ctx: *Context) !void {
    try ctx.render(@as([]const Row, &.{
        .{ .name = "a", .size = 1 },
        .{ .name = "bb", .size = 22 },
    }));
}

fn toolSecret(ctx: *Context) !void {
    try ctx.out.writeAll("secret\n");
}

const tool_root = spec.command(.{
    .name = "tool",
    .subcommands = &.{
        spec.command(.{
            .name = "wipe",
            .summary = "Wipe it",
            .flags = tool_flags,
            .confirm = "Wipe everything?",
            .dry_run = true,
            .run = toolWipe,
        }),
        spec.command(.{ .name = "list", .summary = "List", .output = true, .run = toolList }),
        spec.command(.{
            .name = "secret",
            .summary = "Hidden until on",
            .feature = "APP_SECRET",
            .run = toolSecret,
        }),
    },
});

test "confirm: --yes, an answer at a terminal, and refusal without one" {
    const app: App = .{ .root = &tool_root };
    const refused = try cli_testing.run(app, &.{"wipe"}, .{});
    defer refused.deinit();
    try refused.expect(1, "", "tool: \"tool wipe\" asks for confirmation; run it at a " ++
        "terminal or pass --yes\n");
    const yes = try cli_testing.run(app, &.{ "wipe", "-y" }, .{});
    defer yes.deinit();
    try yes.expect(0, "wiped anon\n", "");
    const answered = try cli_testing.run(app, &.{"wipe"}, .{ .stdin = "YES\n" });
    defer answered.deinit();
    try answered.expect(0, "wiped anon\n", "Wipe everything? [y/N] ");
    const declined = try cli_testing.run(app, &.{"wipe"}, .{ .stdin = "\n" });
    defer declined.deinit();
    try declined.expect(1, "", "Wipe everything? [y/N] tool: not confirmed; nothing was done\n");
    const dry = try cli_testing.run(app, &.{ "wipe", "--dry-run", "--yes" }, .{});
    defer dry.deinit();
    try dry.expect(0, "would wipe anon\n", "");
}

fn toolPrune(ctx: *Context) !void {
    try ctx.confirm("Prune {d} of {s}?", .{ ctx.args.len, "them" });
    try ctx.out.writeAll("pruned\n");
}

const prune_root = spec.command(.{
    .name = "tool",
    .subcommands = &.{spec.command(.{
        .name = "prune",
        .confirm = true,
        .args = .{ .max = null },
        .run = toolPrune,
    })},
});

test "ctx.confirm: a question made at run time, under the rules of .confirm" {
    const app: App = .{ .root = &prune_root };
    const refused = try cli_testing.run(app, &.{ "prune", "a" }, .{});
    defer refused.deinit();
    try refused.expect(1, "", "tool: \"tool prune\" asks for confirmation; run it at a " ++
        "terminal or pass --yes\n");
    const yes = try cli_testing.run(app, &.{ "prune", "--yes", "a" }, .{});
    defer yes.deinit();
    try yes.expect(0, "pruned\n", "");
    const answered = try cli_testing.run(app, &.{ "prune", "a", "b" }, .{ .stdin = "y\n" });
    defer answered.deinit();
    try answered.expect(0, "pruned\n", "Prune 2 of them? [y/N] ");
    const declined = try cli_testing.run(app, &.{ "prune", "a" }, .{ .stdin = "no\n" });
    defer declined.deinit();
    try declined.expect(1, "", "Prune 1 of them? [y/N] tool: not confirmed; nothing was done\n");
}

test "output: a table for people, JSON and YAML for programs" {
    const app: App = .{ .root = &tool_root };
    const table = try cli_testing.run(app, &.{"list"}, .{});
    defer table.deinit();
    try table.expect(0, "NAME  SIZE\na     1\nbb    22\n", "");
    const json = try cli_testing.run(app, &.{ "list", "-o", "json" }, .{});
    defer json.deinit();
    try testing.expect(std.mem.startsWith(u8, json.out, "[\n  {\n    \"name\": \"a\""));
    const yaml = try cli_testing.run(app, &.{ "list", "-o", "yaml" }, .{});
    defer yaml.deinit();
    try yaml.expect(0, "- name: a\n  size: 1\n- name: bb\n  size: 22\n", "");
    const bad = try cli_testing.run(app, &.{ "list", "-o", "xml" }, .{});
    defer bad.deinit();
    try testing.expectEqual(exit_usage, bad.status);
}

test "lengths and requires" {
    const app: App = .{ .root = &tool_root };
    const short = try cli_testing.run(app, &.{ "wipe", "-y", "--name", "a" }, .{});
    defer short.deinit();
    try testing.expect(std.mem.startsWith(u8, short.err, "tool: invalid value \"a\" for flag " ++
        "--name: must be at least 2 characters"));
    const long = try cli_testing.run(app, &.{ "wipe", "-y", "--name", "ééééé" }, .{});
    defer long.deinit();
    try testing.expectEqual(0, long.status);
    const lonely = try cli_testing.run(app, &.{ "wipe", "-y", "--key", "k" }, .{});
    defer lonely.deinit();
    try testing.expect(std.mem.startsWith(u8, lonely.err, "tool: flag --key requires --cert\n"));
    const paired = try cli_testing.run(app, &.{ "wipe", "-y", "--key", "k", "--cert", "c" }, .{});
    defer paired.deinit();
    try testing.expectEqual(0, paired.status);
}

test "features: off, a command and a flag do not exist; on, they do" {
    const app: App = .{ .root = &tool_root };
    const off = try cli_testing.run(app, &.{"secret"}, .{});
    defer off.deinit();
    try testing.expectEqual(exit_usage, off.status);
    const help_off = try cli_testing.run(app, &.{"--help"}, .{});
    defer help_off.deinit();
    try testing.expect(std.mem.indexOf(u8, help_off.out, "secret") == null);
    const on = try cli_testing.run(app, &.{"secret"}, .{ .env = &.{.{ "APP_SECRET", "1" }} });
    defer on.deinit();
    try on.expect(0, "secret\n", "");
    const flag_off = try cli_testing.run(app, &.{ "wipe", "-y", "--beta" }, .{});
    defer flag_off.deinit();
    try testing.expectEqual(exit_usage, flag_off.status);
    const flag_on = try cli_testing.run(app, &.{ "wipe", "-y", "--beta" }, .{
        .env = &.{.{ "APP_BETA", "yes" }},
    });
    defer flag_on.deinit();
    try testing.expectEqual(0, flag_on.status);
}

test "user aliases expand, and a command of the same name wins" {
    const app: App = .{ .root = &tool_root, .aliases = &.{
        .{ "w", "wipe --yes --name 'ab'" },
        .{ "list", "wipe" },
        .{ "bad", "wipe 'open" },
        .{ "ww", "w" },
        .{ "loop", "again" },
        .{ "again", "loop -y" },
        .{ "help", "wipe" },
    } };
    const w = try cli_testing.run(app, &.{ "w", "--dry-run" }, .{});
    defer w.deinit();
    try w.expect(0, "would wipe ab\n", "");
    // An alias of an alias expands again.
    const ww = try cli_testing.run(app, &.{ "ww", "--dry-run" }, .{});
    defer ww.deinit();
    try ww.expect(0, "would wipe ab\n", "");
    const list = try cli_testing.run(app, &.{"list"}, .{});
    defer list.deinit();
    try testing.expect(std.mem.startsWith(u8, list.out, "NAME"));
    try testing.expectEqualStrings(
        "tool: warning: alias \"list\" is ignored: a command has that name\n",
        list.err,
    );
    const quiet = try cli_testing.run(app, &.{ "list", "-q" }, .{});
    defer quiet.deinit();
    try testing.expectEqualStrings("", quiet.err);
    const bad = try cli_testing.run(app, &.{"bad"}, .{});
    defer bad.deinit();
    try testing.expectEqual(exit_usage, bad.status);
    const loop = try cli_testing.run(app, &.{"loop"}, .{});
    defer loop.deinit();
    try loop.expect(exit_usage, "", "tool: alias \"loop\" expands to itself\n");

    // Help lists the aliases that run; completion offers them, and completes after one as
    // after what it expands to.
    const help_page = try cli_testing.run(app, &.{"--help"}, .{});
    defer help_page.deinit();
    try testing.expect(std.mem.indexOf(u8, help_page.out, "\nAliases:\n  w ") != null);
    try testing.expect(std.mem.indexOf(u8, help_page.out, "wipe --yes --name 'ab'\n") != null);
    try testing.expect(std.mem.indexOf(u8, help_page.out, "  list  ") != null);
    try testing.expect(std.mem.indexOf(u8, help_page.out, "  help  wipe") == null);
    const first = try cli_testing.run(app, &.{ "__complete", "w" }, .{});
    defer first.deinit();
    try first.expect(0, "wipe\tWipe it\nw\twipe --yes --name 'ab'\nww\tw\n", "");
    const after = try cli_testing.run(app, &.{ "__complete", "w", "--dry" }, .{});
    defer after.deinit();
    try after.expect(0, "--dry-run\tShow what would change, without changing anything\n", "");

    // No heading when a command replaces every alias.
    const shadowed: App = .{ .root = &tool_root, .aliases = &.{.{ "list", "wipe" }} };
    const bare_help = try cli_testing.run(shadowed, &.{"--help"}, .{});
    defer bare_help.deinit();
    try testing.expect(std.mem.indexOf(u8, bare_help.out, "Aliases:") == null);
}

fn fileDefaults(_: ?*anyopaque, path: []const *const Command, flag: *const Flag) ?[]const u8 {
    if (!std.mem.eql(u8, path[path.len - 1].name, "wipe")) return null;
    if (std.mem.eql(u8, flag.name, "name")) return "cfgd";
    if (std.mem.eql(u8, flag.name, "yes")) return "true";
    return null;
}

test "defaults come after the command line and the environment" {
    const app: App = .{
        .root = &tool_root,
        .defaults = .{ .lookup = fileDefaults, .name = "tool.toml" },
    };
    const from_file = try cli_testing.run(app, &.{"wipe"}, .{});
    defer from_file.deinit();
    try from_file.expect(0, "wiped cfgd\n", "");
    const given = try cli_testing.run(app, &.{ "wipe", "--name", "argv" }, .{});
    defer given.deinit();
    try given.expect(0, "wiped argv\n", "");
    const bad: App = .{
        .root = &tool_root,
        .defaults = .{ .lookup = struct {
            fn lookup(_: ?*anyopaque, _: []const *const Command, flag: *const Flag) ?[]const u8 {
                return if (std.mem.eql(u8, flag.name, "name")) "x" else null;
            }
        }.lookup, .name = "tool.toml" },
    };
    const short = try cli_testing.run(bad, &.{ "wipe", "-y" }, .{});
    defer short.deinit();
    try testing.expect(std.mem.startsWith(u8, short.err, "tool: invalid value \"x\" for flag " ++
        "--name (from tool.toml): must be at least 2 characters"));
}

/// A configuration as `parse.Defaults.from` sees one: anything with `flagText`.
const FakeConfig = struct {
    pairs: []const [2][]const u8,

    pub fn flagText(fake: *const FakeConfig, key: []const u8) ?[]const u8 {
        for (fake.pairs) |pair| if (std.mem.eql(u8, pair[0], key)) return pair[1];
        return null;
    }
};

const FailingConfig = struct {
    pub fn flagText(_: *FailingConfig, _: []const u8) error{Broken}!?[]const u8 {
        return error.Broken;
    }
};

const ServeFlags = struct {
    port: u16 = 80,
    host: []const u8 = "localhost",
    tag: []const []const u8 = &.{},
};

const serve_flags = sets.flags(ServeFlags, field_.none, .{ .fields = .{
    .port = .{ .env = "PORT" },
    .tag = .{ .split = ',' },
} });

const VerboseFlags = struct { verbose: bool = false };

fn serveConfigured(ctx: *Context, flags: ServeFlags) !void {
    const verbose = (try ctx.flags(VerboseFlags)).verbose;
    try ctx.out.print("{s}:{d} verbose={} tags={d}\n", .{
        flags.host, flags.port, verbose, flags.tag.len,
    });
}

const configured_root = spec.command(.{
    .name = "tool",
    .persistent_flags = VerboseFlags,
    .subcommands = .{
        spec.command(.{ .name = "serve", .flags = serve_flags, .run = serveConfigured }),
    },
});

test "parse.Defaults.from reads <prefix>.<command path>.<flag>, below argv and env" {
    const config: FakeConfig = .{ .pairs = &.{
        .{ "tool.serve.port", "9000" },
        .{ "tool.verbose", "yes" },
        .{ "tool.serve.host", "example.org" },
        .{ "tool.serve.tag", "a,b,c" },
        .{ "serve.port", "1" },
    } };
    const app: App = .{
        .root = &configured_root,
        .defaults = .from(&config, .{ .prefix = "tool", .name = "tool.toml" }),
    };
    try expectRun(app, &.{"serve"}, 0, "example.org:9000 verbose=true tags=3\n", "");
    const env = try cli_testing.run(app, &.{"serve"}, .{ .env = &.{.{ "PORT", "7" }} });
    defer env.deinit();
    try env.expect(0, "example.org:7 verbose=true tags=3\n", "");
    const given = [_][]const u8{ "serve", "--port", "8", "--host", "h" };
    try expectRun(app, &given, 0, "h:8 verbose=true tags=3\n", "");

    const unprefixed: App = .{ .root = &configured_root, .defaults = .from(&config, .{}) };
    try expectRun(unprefixed, &.{"serve"}, 0, "localhost:1 verbose=false tags=0\n", "");

    const bad: FakeConfig = .{ .pairs = &.{.{ "serve.port", "lots" }} };
    const refused: App = .{ .root = &configured_root, .defaults = .from(&bad, .{}) };
    const r = try cli_testing.run(refused, &.{"serve"}, .{});
    defer r.deinit();
    try testing.expect(std.mem.startsWith(u8, r.err, "tool: invalid value \"lots\" for flag " ++
        "--port (from config)"));

    // A source whose lookup fails supplies nothing.
    var unreadable: FailingConfig = .{};
    const broken: App = .{ .root = &configured_root, .defaults = .from(&unreadable, .{}) };
    try expectRun(broken, &.{"serve"}, 0, "localhost:80 verbose=false tags=0\n", "");
}

var middleware_log: [4][]const u8 = undefined;

var middleware_count: usize = 0;

fn outer(ctx: *Context, next: Context.Next) anyerror!void {
    middleware_log[middleware_count] = "outer in";
    middleware_count += 1;
    next.run() catch |err| {
        try ctx.err.print("handled {t}\n", .{err});
        return;
    };
    middleware_log[middleware_count] = "outer out";
    middleware_count += 1;
}

fn inner(_: *Context, next: Context.Next) anyerror!void {
    middleware_log[middleware_count] = "inner";
    middleware_count += 1;
    try next.run();
}

test "middleware wraps the handlers, outermost first, and can handle their errors" {
    middleware_count = 0;
    const app: App = .{ .root = &tool_root, .middleware = &.{ outer, inner } };
    const wrapped = try cli_testing.run(app, &.{"secret"}, .{ .env = &.{.{ "APP_SECRET", "1" }} });
    defer wrapped.deinit();
    try wrapped.expect(0, "secret\n", "");
    try testing.expectEqual(3, middleware_count);
    try testing.expectEqualStrings("outer in", middleware_log[0]);
    try testing.expectEqualStrings("inner", middleware_log[1]);
    try testing.expectEqualStrings("outer out", middleware_log[2]);
    middleware_count = 0;
    var recorder: Recorder = .{};
    defer recorder.events.deinit(testing.allocator);
    const guarded: App = .{ .root = &test_root, .data = &recorder, .middleware = &.{outer} };
    const failed = try cli_testing.run(guarded, &.{"fail"}, .{});
    defer failed.deinit();
    try testing.expectEqual(0, failed.status);
    try testing.expect(std.mem.indexOf(u8, failed.err, "handled ") != null);
}

fn logEveryLevel(ctx: *Context) !void {
    inline for (.{ .trace, .debug, .info, .warn, .@"error" }) |level| {
        ctx.log(level, "at {s}", .{@tagName(level)});
    }
}

const logging_root = spec.command(.{
    .name = "tool",
    .logging = true,
    .subcommands = &.{spec.command(.{ .name = "go", .summary = "Log", .run = logEveryLevel })},
});

test "logging: -v steps down from warn, --log-level sets it, -q leaves errors" {
    const app: App = .{ .root = &logging_root };
    const cases = [_]struct { args: []const []const u8, err: []const u8 }{
        .{ .args = &.{"go"}, .err = "tool: warn: at warn\ntool: error: at error\n" },
        .{ .args = &.{ "go", "-q" }, .err = "tool: error: at error\n" },
        .{ .args = &.{ "-v", "go" }, .err = "tool: info: at info\ntool: warn: at warn\n" ++
            "tool: error: at error\n" },
        .{ .args = &.{ "go", "-vvvv" }, .err = "tool: trace: at trace\ntool: debug: at debug\n" ++
            "tool: info: at info\ntool: warn: at warn\ntool: error: at error\n" },
        .{ .args = &.{ "go", "-vv", "--log-level", "error" }, .err = "tool: error: at error\n" },
    };
    for (cases) |case| {
        const r = try cli_testing.run(app, case.args, .{});
        defer r.deinit();
        try r.expect(0, "", case.err);
    }
    const bad = try cli_testing.run(app, &.{ "go", "--log-level", "loud" }, .{});
    defer bad.deinit();
    try testing.expectEqual(exit_usage, bad.status);
    const help_page = try cli_testing.run(app, &.{ "go", "--help" }, .{});
    defer help_page.deinit();
    try testing.expect(std.mem.indexOf(u8, help_page.out, "-v, --verbose") != null);
    try testing.expect(std.mem.indexOf(u8, help_page.out, "--log-level <level>") != null);
}

const BreakFlags = struct {
    how: enum { fail, usage, err } = .fail,
};

fn breakIt(ctx: *Context, flags: BreakFlags) !void {
    switch (flags.how) {
        .fail => return ctx.fail("could not reach {s}", .{"db"}),
        .usage => return ctx.usageError("bad \"name\"", .{}),
        .err => return error.DiskFull,
    }
}

const break_root = spec.command(.{
    .name = "tool",
    .subcommands = &.{spec.command(.{
        .name = "break",
        .flags = BreakFlags,
        .output = true,
        .run = breakIt,
    })},
});

test "errors under -o json are JSON on standard error" {
    const app: App = .{ .root = &break_root };
    const cases = [_]struct { how: []const u8, status: u8, text: []const u8, json: []const u8 }{
        .{
            .how = "fail",
            .status = 1,
            .text = "tool: could not reach db\n",
            .json = "{\"error\":\"could not reach db\"}\n",
        },
        .{
            .how = "usage",
            .status = 2,
            .text = "tool: bad \"name\"\nRun 'tool break --help' for usage.\n",
            .json = "{\"error\":\"bad \\\"name\\\"\",\"hint\":\"Run 'tool break --help' for " ++
                "usage.\"}\n",
        },
        .{
            .how = "err",
            .status = 1,
            .text = "tool: DiskFull\n",
            .json = "{\"error\":\"DiskFull\"}\n",
        },
    };
    for (cases) |case| {
        const text = try cli_testing.run(app, &.{ "break", "--how", case.how }, .{});
        defer text.deinit();
        try text.expect(case.status, "", case.text);
        const json = try cli_testing.run(app, &.{ "break", "--how", case.how, "-o", "json" }, .{});
        defer json.deinit();
        try json.expect(case.status, "", case.json);
    }
}

test "usage errors the parser finds are JSON when the arguments ask for -o json" {
    const app: App = .{ .root = &break_root };
    // `-o json` comes after the problem, so the parser never reads it.
    const unknown = try cli_testing.run(app, &.{ "break", "--bogus", "-o", "json" }, .{});
    defer unknown.deinit();
    try unknown.expect(2, "", "{\"error\":\"unknown flag: --bogus\"," ++
        "\"hint\":\"Run 'tool break --help' for usage.\"}\n");
    const near = try cli_testing.run(app, &.{ "break", "--hwo", "x", "--output=jsonl" }, .{});
    defer near.deinit();
    try near.expect(2, "", "{\"error\":\"unknown flag: --hwo\"," ++
        "\"hint\":\"Did you mean --how? Run 'tool break --help' for usage.\"}\n");
    // The last -o wins, and nothing after -- is a flag.
    for ([_][]const []const u8{
        &.{ "break", "--bogus", "-ojson", "-o", "text" },
        &.{ "break", "--bogus", "--", "-o", "json" },
    }) |args| {
        const text = try cli_testing.run(app, args, .{});
        defer text.deinit();
        try text.expect(2, "", "tool: unknown flag: --bogus\nRun 'tool break --help' for usage.\n");
    }
}

test "help --search lists the commands that mention the words" {
    const app: App = .{ .root = &tool_root };
    const found = try cli_testing.run(app, &.{ "help", "--search", "WIPE" }, .{});
    defer found.deinit();
    try found.expect(0, "  tool wipe   Wipe it\n", "");
    // Flags count: `--cert` is a flag of wipe.
    const by_flag = try cli_testing.run(app, &.{ "help", "--search", "cert" }, .{});
    defer by_flag.deinit();
    try by_flag.expect(0, "  tool wipe   Wipe it\n", "");
    const none = try cli_testing.run(app, &.{ "help", "--search", "fly", "away" }, .{});
    defer none.deinit();
    try none.expect(1, "", "tool: no command mentions \"fly away\"\n");
    const empty = try cli_testing.run(app, &.{ "help", "--search" }, .{});
    defer empty.deinit();
    try empty.expect(2, "", "tool: flag needs an argument: --search\n");
}

const StorageFlags = struct {
    storage: union(enum) {
        disk: struct { path: []const u8 = "/var" },
        s3: struct { bucket: []const u8 },
        memory,
    } = .memory,
};

fn printStorage(ctx: *Context, flags: StorageFlags) !void {
    switch (flags.storage) {
        .disk => |d| try ctx.out.print("disk {s}\n", .{d.path}),
        .s3 => |s| try ctx.out.print("s3 {s}\n", .{s.bucket}),
        .memory => try ctx.out.writeAll("memory\n"),
    }
}

const storage_root = spec.command(.{ .name = "app", .flags = StorageFlags, .run = printStorage });

test "a choice: named, picked by a variant's flag, and refused when they disagree" {
    const app: App = .{ .root = &storage_root };
    try expectRun(app, &.{}, 0, "memory\n", "");
    try expectRun(app, &.{ "--storage", "disk" }, 0, "disk /var\n", "");
    try expectRun(app, &.{"--storage-s3-bucket=b"}, 0, "s3 b\n", "");
    try expectRun(app, &.{ "--storage-s3-bucket", "b", "--storage", "s3" }, 0, "s3 b\n", "");
    try expectRun(app, &.{ "--storage", "disk", "--storage-s3-bucket", "b" }, 2, "", "app: flag --storage-s3-bucket is for --storage s3, but --storage is disk\n" ++
        "Run 'app --help' for usage.\n");
    // A variant's required flag is required once the variant is picked.
    try expectRun(app, &.{ "--storage", "s3" }, 2, "", "app: required flag --storage-s3-bucket is not set\n" ++
        "Run 'app --help' for usage.\n");
}
