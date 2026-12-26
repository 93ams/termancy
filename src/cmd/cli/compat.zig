//! `termancy cli compat`: whether a new version of a command line breaks the scripts written
//! for the old one, from their exports (`cli.compat`).

const std = @import("std");
const cli = @import("cli");
const sys = @import("sys");

pub const command = cli.command(.{
    .name = "compat",
    .summary = "Say what a new version of a command line breaks",
    .description =
    \\Compare two versions of a command line, as an app's `docs --format json` writes them,
    \\and list what changed: `breaking` for what a script could rely on that is gone,
    \\narrower, or newly required, `warning` for what may do something else (another default,
    \\a deprecation, something now hidden), and `added`.
    \\
    \\The new version is a second file, or a command after -- that prints it, which is run
    \\without a shell. Keep the first file from the last release, and run this in CI.
    ,
    .args = .{
        .min = 1,
        .max = 2,
        .usage = "<old.json> (<new.json> | -- command...)",
        .passthrough = true,
    },
    .output = true,
    .exit_statuses = &.{
        .{ .code = 0, .meaning = "Nothing breaking changed" },
        .{ .code = 1, .meaning = "Something breaking changed" },
        .{ .code = 2, .meaning = "The two could not be compared, or a usage error" },
    },
    .examples =
    \\app docs --format json > cli.json
    \\termancy cli compat cli.json -- ./zig-out/bin/app docs --format json
    \\termancy cli compat v1.json v2.json -o json
    ,
    .run = run,
});

fn run(ctx: *cli.Context) !void {
    if ((ctx.args.len == 2) == (ctx.passthrough.len > 0)) {
        return ctx.usageError("give the new version as a file, or as a command after --", .{});
    }
    const old = try read(ctx, ctx.args[0], try readFile(ctx, ctx.args[0]));
    const new = if (ctx.args.len == 2)
        try read(ctx, ctx.args[1], try readFile(ctx, ctx.args[1]))
    else
        try read(ctx, ctx.passthrough[0], try capture(ctx, ctx.passthrough));
    const changes = try cli.compat.compare(ctx.arena, old, new);
    var counts: std.EnumArray(cli.compat.Level, usize) = .initFill(0);
    for (changes) |change| counts.getPtr(change.level).* += 1;
    if (ctx.output == .text) {
        for (changes) |change| try ctx.out.print("{f}\n", .{change});
        try ctx.out.print("{d} breaking, {d} warnings, {d} added\n", .{
            counts.get(.breaking), counts.get(.warning), counts.get(.added),
        });
    } else try ctx.render(.{
        .breaking = counts.get(.breaking),
        .warnings = counts.get(.warning),
        .added = counts.get(.added),
        .changes = changes,
    });
    if (counts.get(.breaking) > 0) return ctx.exit(1);
}

/// `ctx.fail` with status 2, as diff(1): 1 is an answer.
fn trouble(ctx: *cli.Context, comptime fmt: []const u8, args: anytype) cli.Context.Exit {
    ctx.fail(fmt, args) catch {};
    return ctx.exit(2);
}

fn readFile(ctx: *cli.Context, path: []const u8) ![]const u8 {
    const limit: std.Io.Limit = .limited(64 << 20);
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, limit) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return trouble(ctx, "{s}: {t}", .{ path, err }),
    };
}

fn capture(ctx: *cli.Context, argv: []const []const u8) ![]const u8 {
    const output = sys.process.capture(ctx.arena, ctx.io, argv, .{
        .environ = ctx.environ,
    }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return trouble(ctx, "{s}: cannot run it: {t}", .{ argv[0], err }),
    };
    if (output.success()) return output.stdout;
    try ctx.err.writeAll(output.stderr);
    return trouble(ctx, "{s}: exited with status {d}", .{
        argv[0],
        sys.process.exitStatus(output.term),
    });
}

fn read(ctx: *cli.Context, name: []const u8, text: []const u8) !cli.compat.Command {
    return cli.compat.parse(ctx.arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return trouble(
            ctx,
            "{s}: not a command line as `docs --format json` writes it: {t}",
            .{ name, err },
        ),
    };
}

const testing = std.testing;

fn termancy(args: []const []const u8, dir: ?std.Io.Dir) !cli.testing.Run {
    const app: cli.App = .{ .root = &@import("../../main.zig").root, .completion_command = false };
    return cli.testing.run(app, args, .{ .cwd = dir });
}

test "termancy's own command line: the same as itself, and less without a command" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const docs = try termancy(&.{ "cli", "docs", "--format", "json" }, null);
    defer docs.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old.json", .data = docs.out });
    const less = try std.mem.replaceOwned(
        u8,
        testing.allocator,
        docs.out,
        "\"name\": \"keygen\"",
        "\"name\": \"key-gen\"",
    );
    defer testing.allocator.free(less);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new.json", .data = less });

    const alike = try termancy(&.{ "cli", "compat", "old.json", "old.json" }, tmp.dir);
    defer alike.deinit();
    try alike.expect(0, "0 breaking, 0 warnings, 0 added\n", "");

    const broken = try termancy(&.{ "cli", "compat", "old.json", "new.json" }, tmp.dir);
    defer broken.deinit();
    try broken.expect(1,
        \\breaking: termancy ssh keygen: removed
        \\breaking: termancy release keygen: removed
        \\added: termancy ssh key-gen: new
        \\added: termancy release key-gen: new
        \\2 breaking, 0 warnings, 2 added
        \\
    , "");

    const args = [_][]const u8{ "cli", "compat", "new.json", "old.json", "-o", "jsonl" };
    const as_json = try termancy(&args, tmp.dir);
    defer as_json.deinit();
    try testing.expectEqual(1, as_json.status);
    try testing.expect(std.mem.startsWith(u8, as_json.out, "{\"breaking\":2,\"warnings\":0," ++
        "\"added\":2,\"changes\":[{\"level\":\"breaking\",\"command\":\"termancy ssh key-gen\"," ++
        "\"subject\":\"\",\"message\":\"removed\"},"));
}

test "the new version from a command" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const docs = try termancy(&.{ "cli", "docs", "--format", "json" }, null);
    defer docs.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old.json", .data = docs.out });
    const same = try termancy(&.{ "cli", "compat", "old.json", "--", "cat", "old.json" }, tmp.dir);
    defer same.deinit();
    try same.expect(0, "0 breaking, 0 warnings, 0 added\n", "");
    const script = "echo no >&2; exit 3";
    const args = [_][]const u8{ "cli", "compat", "old.json", "--", "sh", "-c", script };
    const failed = try termancy(&args, tmp.dir);
    defer failed.deinit();
    try failed.expect(2, "", "no\ntermancy: sh: exited with status 3\n");
}

test "what cannot be compared is status 2" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x.json", .data = "{}" });
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{"none.json"}, "termancy: give the new version as a file, or as a command " ++
            "after --\n" ++
            "Run 'termancy cli compat --help' for usage.\n" },
        .{ &.{ "none.json", "x.json" }, "termancy: none.json: FileNotFound\n" },
        .{ &.{ "x.json", "x.json" }, "termancy: x.json: not a command line as " ++
            "`docs --format json` writes it: MissingField\n" },
    };
    for (cases) |case| {
        const args = try std.mem.concat(testing.allocator, []const u8, &.{
            &.{ "cli", "compat" }, case[0],
        });
        defer testing.allocator.free(args);
        const r = try termancy(args, tmp.dir);
        defer r.deinit();
        try r.expect(2, "", case[1]);
    }
}
