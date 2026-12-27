//! Commands for whole files: `merge`, `init`, `schema infer|check`, and `edit`.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");
const cfg = @import("cfg");
const sys = @import("sys");
const load = @import("load.zig");
const files = @import("files.zig");

const group = "File Commands";

const MergeFlags = struct {
    base: ?[]const u8 = null,
    write: bool = false,
};
const merge_flags = cli.flags(MergeFlags, field.Set(.{field.Spec(MergeFlags){ .fields = .{
    .base = .{ .help = "Merge three ways: <ours> <theirs> are this file's two descendants" },
    .write = .{ .help = "With --base, write the result to <ours> instead of printing it" },
} }}), .{ .fields = .{
    .base = .{ .value_name = "file", .complete = .from(load.completeConfigFiles) },
} });

pub const merge = cli.command(.{
    .name = "merge",
    .summary = "Merge files into one",
    .description =
    \\Merge the files in order, later files winning, tables merging key by key, and print
    \\the result in the --output format (YAML for text). The files may be in different
    \\formats; profiles, the environment, and --set do not apply.
    \\
    \\With --base, merge three ways, as when new defaults ship: <ours> (your file) and
    \\<theirs> (the new defaults) both started from the base (the old defaults). A key only
    \\<theirs> changed takes its value, or goes; a key only <ours> changed keeps it; a key
    \\both changed differently is a conflict and keeps <ours>' value. Lists are compared
    \\whole. The result is <ours> edited in place, keeping its comments where its format
    \\allows (else written whole, with a warning), printed or, with --write, saved. With
    \\conflicts, each is listed, nothing is saved, and the exit status is 1.
    ,
    .group = group,
    .flags = merge_flags,
    .args = .{ .min = 1, .max = null, .usage = "<file>...", .complete = load.completeConfigFiles },
    .examples =
    \\termancy cfg merge base.toml prod.yaml -o toml > merged.toml
    \\termancy cfg merge --base defaults-1.0.toml app.toml defaults-2.0.toml --write
    ,
    .run = runMerge,
});

fn runMerge(ctx: *cli.Context, flags: MergeFlags) !void {
    const global = try ctx.flags(load.Global);
    if (flags.base) |base| return mergeThree(ctx, global, flags, base);
    if (flags.write) return ctx.usageError("--write needs --base", .{});
    var merged: cfg.Value = .empty_table;
    for (ctx.args) |file| try merged.merge(ctx.arena, try load.parseFile(ctx, file, null));
    try load.writeValue(ctx, merged, if (global.output == .text) .yaml else global.output);
}

fn mergeThree(ctx: *cli.Context, global: load.Global, flags: MergeFlags, base: []const u8) !void {
    if (ctx.args.len != 2) return ctx.usageError("--base takes two files: <ours> <theirs>", .{});
    const ours = ctx.args[0];
    const format = cfg.Format.fromPath(ours) orelse
        return ctx.fail("{s}: " ++ load.unknown_format, .{ours});
    const source = try load.readSource(ctx, ours);
    _ = try load.parseText(ctx, ours, source, format);
    const base_tree = try load.parseFile(ctx, base, null);
    const theirs = try load.parseFile(ctx, ctx.args[1], null);
    const merged = cfg.merge.threeText(ctx.arena, format, source, base_tree, theirs) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SyntaxError => unreachable, // Parsed above.
            error.Unrepresentable => ctx.fail(
                "{s}: the merged configuration cannot be written as {s}",
                .{ ours, load.formatName(format) },
            ),
        };
    };
    if (!merged.in_place) ctx.warn("{s}: comments are not preserved", .{ours});
    for (merged.conflicts) |c| {
        try ctx.err.print("{s}: conflict: {s}: ours {f}, theirs {f}, base {f}\n", .{
            ctx.app_name,             c.key, Shown{ .value = c.ours }, Shown{ .value = c.theirs },
            Shown{ .value = c.base },
        });
    }
    if (merged.conflicts.len == 0 and flags.write) {
        if (!std.mem.eql(u8, merged.text, source)) try load.writeFileAtomic(ctx, ours, merged.text);
    } else if (!flags.write) {
        if (global.output == .text) {
            try ctx.out.writeAll(merged.text);
        } else {
            const tree = try load.parseText(ctx, ours, merged.text, format);
            try load.writeValue(ctx, tree, global.output);
        }
    }
    if (merged.conflicts.len > 0) return ctx.exit(1);
}

/// A value in a conflict, as one line: `(unset)` for none.
const Shown = struct {
    value: ?cfg.Value,
    pub fn format(s: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = s.value orelse return w.writeAll("(unset)");
        cfg.json.writeInline(w, v) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.Unrepresentable => try w.print("{f}", .{v}), // inf and nan.
        };
    }
};

const InitFlags = struct {
    force: bool = false,
    schema: ?[]const u8 = null,
    schema_ref: ?[]const u8 = null,
};
const init_flags = cli.flags(InitFlags, field.Set(.{field.Spec(InitFlags){ .fields = .{
    .force = .{ .help = "Replace a file that exists" },
    .schema = .{ .help = "Fill the file from this JSON Schema's defaults, and name it there" },
    .schema_ref = .{ .help = "Name the schema so instead: a URL, or a path from the file " ++
        "(empty: do not name it)" },
} }}), .{ .fields = .{
    .schema = .{ .value_name = "file", .complete = .from(load.completeConfigFiles) },
    .schema_ref = .{ .value_name = "ref" },
} });

pub const init = cli.command(.{
    .name = "init",
    .summary = "Write a starter config file",
    .description =
    \\Write [file] (default: termancy.toml), in the format its extension names: a short example,
    \\or with --schema, every property the schema declares, set to its default (or to an
    \\empty value of its type). Refuses to replace a file unless --force.
    \\
    \\A file from a schema names it, so that editors complete and check the file: in
    \\TOML (#:schema) and YAML (# yaml-language-server:) as a comment, in JSON as the key
    \\"$schema", which termancy and cfg do not read as a setting. The name is the path of
    \\--schema from the file, or --schema-ref.
    ,
    .group = group,
    .flags = init_flags,
    .args = .{ .max = 1, .usage = "[file]" },
    .examples =
    \\termancy cfg init
    \\termancy cfg init app.yaml --schema schema.json
    \\termancy cfg init app.toml --schema s.json --schema-ref https://example.com/app.json
    ,
    .run = runInit,
});

/// What `termancy cfg init` writes as TOML without a schema; other formats get the same keys.
const starter_toml =
    \\# Configuration for termancy: `termancy cfg show` prints it, `termancy cfg explain` says where each
    \\# value comes from. Environment variables override it with --env-prefix.
    \\name = "app"
    \\
    \\[server]
    \\host = "localhost"
    \\port = 8080
    \\
;

fn runInit(ctx: *cli.Context, flags: InitFlags) !void {
    const file = if (ctx.args.len > 0) ctx.args[0] else "termancy.toml";
    const format = cfg.Format.fromPath(file) orelse
        return ctx.fail("{s}: " ++ load.unknown_format, .{file});
    const exists = if (std.Io.Dir.cwd().access(ctx.io, file, .{})) true else |_| false;
    if (exists and !flags.force) {
        return ctx.fail("{s}: exists; pass --force to replace it", .{file});
    }
    const text = if (flags.schema) |schema_file| blk: {
        const schema = try load.parseFile(ctx, schema_file, null);
        const reference = flags.schema_ref orelse try pathFrom(ctx, file, schema_file);
        var out: std.Io.Writer.Allocating = .init(ctx.arena);
        cfg.schema.writeStarter(ctx.arena, &out.writer, format, schema, .{
            .reference = if (reference.len > 0) reference else null,
        }) catch |err| return switch (err) {
            error.Unrepresentable => ctx.fail("{s}: the format cannot hold it", .{file}),
            else => error.OutOfMemory,
        };
        break :blk out.written();
    } else if (flags.schema_ref != null)
        return ctx.usageError("--schema-ref needs --schema", .{})
    else if (format == .toml)
        starter_toml
    else
        try load.encode(ctx, try cfg.toml.parse(ctx.arena, starter_toml, null), format);
    try load.writeFileAtomic(ctx, file, text);
}

/// How a file at `from` names the file `to`: a relative path with `/`, on every system.
fn pathFrom(ctx: *cli.Context, from: []const u8, to: []const u8) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.arena);
    const dir = std.fs.path.dirname(from) orelse ".";
    const relative = try std.fs.path.relativeAlloc(ctx.arena, cwd, ctx.environ, dir, to);
    if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, relative, std.fs.path.sep, '/');
    const outside = std.mem.startsWith(u8, relative, "../");
    if (std.fs.path.isAbsolute(relative) or outside) return relative;
    return std.mem.concat(ctx.arena, u8, &.{ "./", relative });
}

pub const schema_command = cli.command(.{
    .name = "schema",
    .summary = "Infer a JSON Schema, or check files against one",
    .group = group,
    .subcommands = .{ infer, check, env_example },
});

const infer = cli.command(.{
    .name = "infer",
    .summary = "Print a JSON Schema the file conforms to",
    .description =
    \\Print a JSON Schema (draft-07) describing <file>: its keys and their types, every key
    \\required. A starting point to edit: loosen what may vary, add bounds and enums, then
    \\check files with "termancy cfg schema check".
    ,
    .args = .{ .min = 1, .max = 1, .usage = "<file>", .complete = load.completeConfigFiles },
    .examples =
    \\termancy cfg schema infer termancy.toml > schema.json
    ,
    .run = runInfer,
});

fn runInfer(ctx: *cli.Context) !void {
    const tree = try load.parseFile(ctx, ctx.args[0], null);
    try ctx.out.writeAll(try load.encode(ctx, try cfg.schema.infer(ctx.arena, tree), .json));
}

const check = cli.command(.{
    .name = "check",
    .summary = "Check files against a JSON Schema",
    .description =
    \\The same as "termancy cfg validate --schema <schema> <file>...".
    ,
    .args = .{
        .min = 2,
        .max = null,
        .usage = "<schema> <file>...",
        .complete = load.completeConfigFiles,
    },
    .run = runCheck,
});

fn runCheck(ctx: *cli.Context) !void {
    const tree = try load.parseFile(ctx, ctx.args[0], null);
    try files.validateFiles(ctx, tree, ctx.args[1..]);
}

const EnvExampleFlags = struct {
    prefix: ?[]const u8 = null,
};
const env_example_flags = cli.flags(EnvExampleFlags, field.Set(.{field.Spec(EnvExampleFlags){
    .fields = .{
        .prefix = .{ .help = "Prepend this and _ to every name, as --env-prefix reads them" },
    },
}}), .{ .fields = .{
    .prefix = .{ .value_name = "prefix" },
} });

const env_example = cli.command(.{
    .name = "env",
    .summary = "Print a .env.example for a JSON Schema",
    .description =
    \\Print one NAME=value line for each setting <schema> declares, named the way
    \\--env-prefix reads it (server.port with --prefix APP is APP_SERVER_PORT), after its
    \\description as a comment, and set to its default. Secrets (writeOnly) and settings
    \\without a default are left blank. "termancy cfg validate --schema <schema>
    \\--env-prefix APP" warns about variables with the prefix that are none of them.
    ,
    .flags = env_example_flags,
    .args = .{ .min = 1, .max = 1, .usage = "<schema>", .complete = load.completeConfigFiles },
    .examples =
    \\termancy cfg schema env schema.json --prefix APP > .env.example
    ,
    .run = runEnvExample,
});

fn runEnvExample(ctx: *cli.Context, flags: EnvExampleFlags) !void {
    const schema = try load.parseFile(ctx, ctx.args[0], null);
    const options: cfg.schema.EnvExampleOptions = .{ .prefix = flags.prefix orelse "" };
    try cfg.schema.writeEnvExample(ctx.arena, ctx.out, schema, options);
}

pub const edit = cli.command(.{
    .name = "edit",
    .summary = "Open the config file in your editor, and check it before saving",
    .description =
    \\Open a copy of [file] (default: the first --config, or the discovered termancy.* file) in
    \\$VISUAL or $EDITOR. When the editor exits, the copy must parse: if it does, it replaces
    \\the file at once; if not, the error is shown and you choose to edit again or give up,
    \\leaving the file as it was, as visudo does. Needs a terminal.
    ,
    .group = "Edit Commands",
    .args = .{ .max = 1, .usage = "[file]", .complete = load.completeConfigFiles },
    .run = runEdit,
});

fn runEdit(ctx: *cli.Context) !void {
    const stdin = std.Io.File.stdin();
    if (!(stdin.isTty(ctx.io) catch false)) {
        return ctx.usageError("edit needs a terminal; use \"termancy cfg set\" in scripts", .{});
    }
    const global = try ctx.flags(load.Global);
    const file = if (ctx.args.len > 0) ctx.args[0] else try load.targetFile(ctx, global);
    const format = cfg.Format.fromPath(file) orelse
        return ctx.fail("{s}: " ++ load.unknown_format, .{file});
    const original = try load.readSource(ctx, file);
    const dir = std.fs.path.dirname(file) orelse ".";
    const copy = try std.fs.path.join(ctx.arena, &.{ dir, try std.fmt.allocPrint(
        ctx.arena,
        ".{s}.termancy-edit{s}",
        .{ std.fs.path.stem(file), std.fs.path.extension(file) },
    ) });
    // The copy is as private as the file it stands for.
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(ctx.io, file, .{}) catch |err|
        return ctx.fail("{s}: {s}", .{ file, @errorName(err) });
    const like: sys.files.WriteOptions = .{ .permissions = stat.permissions };
    sys.files.writeAtomic(ctx.io, cwd, copy, original, like) catch |err|
        return ctx.fail("{s}: cannot write: {s}", .{ copy, @errorName(err) });
    var keep = false;
    defer if (!keep) cwd.deleteFile(ctx.io, copy) catch {};

    var buffer: [256]u8 = undefined;
    var answers = stdin.readerStreaming(ctx.io, &buffer);
    while (true) {
        const term = sys.process.edit(ctx.gpa, ctx.io, ctx.environ, copy) catch |err| {
            return ctx.fail("cannot start the editor: {s}", .{@errorName(err)});
        };
        const status = sys.process.exitStatus(term);
        if (status != 0) {
            const message = "the editor exited with status {d}; {s} is unchanged";
            return ctx.fail(message, .{ status, file });
        }
        const edited = try load.readSource(ctx, copy);
        var diag: cfg.Diagnostic = .{};
        if (format.parse(ctx.arena, edited, &diag)) |_| {
            if (std.mem.eql(u8, edited, original)) return;
            // Until it is in the file, the copy is all there is of it.
            keep = true;
            putBack(ctx.io, ctx.arena, cwd, file, original, edited) catch |err| switch (err) {
                error.FileChanged => return ctx.fail("{s} was changed while you edited it, and " ++
                    "is left as it is now; your edit is in {s}", .{ file, copy }),
                else => return ctx.fail("{s}: cannot write: {s}; your edit is in {s}", .{
                    file, @errorName(err), copy,
                }),
            };
            keep = false;
            return;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {},
        }
        try ctx.err.print("{s}: {s}:{f}\nWhat now? (e)dit again, or (x) leave {s} unchanged: ", .{
            ctx.app_name, file, diag, file,
        });
        try ctx.err.flush();
        const answer = answers.interface.takeDelimiter('\n') catch null orelse "";
        if (!std.mem.startsWith(u8, std.mem.trim(u8, answer, " \t\r"), "e")) {
            return ctx.fail("{s} is unchanged", .{file});
        }
    }
}

/// Replaces what `file` holds, still `original`, with `edited`.
fn putBack(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    file: []const u8,
    original: []const u8,
    edited: []const u8,
) !void {
    const held = try sys.files.hold(io, dir, file);
    defer if (held) |h| h.close(io);
    const now = try dir.readFileAlloc(io, file, arena, .limited(cfg.Config.max_file_size));
    if (!std.mem.eql(u8, now, original)) return error.FileChanged;
    try sys.files.replace(io, dir, file, edited, .default_file);
}

const testing = std.testing;

fn readTmp(tmp: testing.TmpDir, name: []const u8) ![]u8 {
    return tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
}

fn termancy(args: []const []const u8) !cli.testing.Run {
    const app: cli.App = .{ .root = &@import("../../main.zig").root, .completion_command = false };
    return cli.testing.run(app, args, .{});
}

test "an edit does not undo what was written to the file meanwhile" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.toml", .data = "a = 1\nc = 3\n" });
    const put = putBack(testing.io, arena.allocator(), tmp.dir, "a.toml", "a = 1\n", "a = 2\n");
    try testing.expectError(error.FileChanged, put);
}

test "set keeps the file's permissions, and a link to it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const link = try std.fs.path.join(testing.allocator, &.{ dir, "app.toml" });
    defer testing.allocator.free(link);
    try tmp.dir.writeFile(io, .{ .sub_path = "real.toml", .data = "port = 1\n" });
    try tmp.dir.setFilePermissions(io, "real.toml", .fromMode(0o600), .{});
    try tmp.dir.symLink(io, "real.toml", "app.toml", .{});
    const set = try termancy(&.{ "cfg", "set", "-c", link, "port", "2" });
    defer set.deinit();
    try set.expect(0, "", "");
    const text = try readTmp(tmp, "real.toml");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("port = 2\n", text);
    const stat = try tmp.dir.statFile(io, "real.toml", .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
}

test "init writes a starter file, from a schema too, and will not replace one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const toml = try std.fs.path.join(testing.allocator, &.{ dir, "app.toml" });
    defer testing.allocator.free(toml);

    const first = try termancy(&.{ "cfg", "init", toml });
    defer first.deinit();
    try first.expect(0, "", "");
    const written = try readTmp(tmp, "app.toml");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(starter_toml, written);

    const again = try termancy(&.{ "cfg", "init", toml });
    defer again.deinit();
    try testing.expectEqual(1, again.status);
    const refused = "app.toml: exists; pass --force to replace it\n";
    try testing.expect(std.mem.endsWith(u8, again.err, refused));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "schema.json", .data =
        \\{"properties": {"name": {"type": "string", "default": "x"},
        \\ "port": {"type": "integer"}, "mode": {"enum": ["fast", "safe"]},
        \\ "tls": {"type": "object", "properties": {"on": {"type": "boolean"}}}}}
    });
    const schema_path = try std.fs.path.join(testing.allocator, &.{ dir, "schema.json" });
    defer testing.allocator.free(schema_path);
    const yaml = try std.fs.path.join(testing.allocator, &.{ dir, "app.yaml" });
    defer testing.allocator.free(yaml);
    const from_schema = try termancy(&.{ "cfg", "init", yaml, "--schema", schema_path });
    defer from_schema.deinit();
    try from_schema.expect(0, "", "");
    const generated = try readTmp(tmp, "app.yaml");
    defer testing.allocator.free(generated);
    try testing.expectEqualStrings(
        "# yaml-language-server: $schema=./schema.json\n" ++
            "name: x\nport: 0\nmode: fast\ntls:\n  on: false\n",
        generated,
    );

    // In a directory of its own, and by another name; the files check as if without it.
    try tmp.dir.createDir(testing.io, "conf", .default_dir);
    const url = "https://example.com/s.json";
    const cases = [_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "conf/a.toml", null, "#:schema ../schema.json\n\nname = \"x\"\n" },
        .{ "conf/b.toml", url, "#:schema https://example.com/s.json\n\nname = \"x\"\n" },
        .{ "conf/c.json", null, "{\n  \"$schema\": \"../schema.json\",\n  \"name\": \"x\"," },
        .{ "conf/d.json", "", "{\n  \"name\": \"x\"," },
        .{ "conf/e.ini", null, "name = " },
    };
    for (cases) |case| {
        const path = try std.fs.path.join(testing.allocator, &.{ dir, case[0] });
        defer testing.allocator.free(path);
        const args = [_][]const u8{
            "cfg", "init", path, "--schema", schema_path, "--schema-ref", case[1] orelse "",
        };
        const made = try termancy(if (case[1] == null) args[0..5] else &args);
        defer made.deinit();
        try made.expect(0, "", "");
        const text = try readTmp(tmp, case[0]);
        defer testing.allocator.free(text);
        try testing.expectStringStartsWith(text, case[2]);
        const checked = try termancy(&.{ "cfg", "validate", path, "--schema", schema_path });
        defer checked.deinit();
        try testing.expectEqual(0, checked.status);
        try testing.expectEqualStrings("", checked.err);
        const formatted = try termancy(&.{ "cfg", "fmt", "--sort", path });
        defer formatted.deinit();
        try testing.expectEqual(0, formatted.status);
        const after = try readTmp(tmp, case[0]);
        defer testing.allocator.free(after);
        const values = std.mem.indexOf(u8, case[2], "name").?;
        try testing.expectStringStartsWith(after, case[2][0..values -| 1]);
    }
}

test "validate: regular expressions of a schema, and what it does not check" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.json", .data =
        \\{"patternProperties": {"^[a-z]+$": {"pattern": "^v[0-9]+"}},
        \\ "additionalProperties": false, "minProperties": 1}
    });
    const values = "a = \"v1\"\nb = \"1\"\nC = 1\nd = \"v1\\n\"\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.toml", .data = values });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const schema = try std.fs.path.join(testing.allocator, &.{ dir, "s.json" });
    defer testing.allocator.free(schema);
    const file = try std.fs.path.join(testing.allocator, &.{ dir, "a.toml" });
    defer testing.allocator.free(file);
    const run = try termancy(&.{ "cfg", "validate", file, "--schema", schema });
    defer run.deinit();
    try testing.expectEqual(1, run.status);
    for ([_][]const u8{
        "warning: not checked: the schema's minProperties\n",
        "warning: not checked: the schema's pattern ^v[0-9]+\n", // of text with a line break
        "b: must match ^v[0-9]+\n",
        "C: unknown key\n",
    }) |part| try testing.expect(std.mem.indexOf(u8, run.err, part) != null);
    try testing.expect(std.mem.indexOf(u8, run.err, " a: ") == null);
}

test "merge and schema infer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.toml", .data = "a = 1\n[t]\nx = 1\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.json", .data = "{\"t\": {\"y\": true}}" });
    const a_path = try std.fs.path.join(testing.allocator, &.{ dir, "a.toml" });
    defer testing.allocator.free(a_path);
    const b_path = try std.fs.path.join(testing.allocator, &.{ dir, "b.json" });
    defer testing.allocator.free(b_path);

    const merged = try termancy(&.{ "cfg", "merge", a_path, b_path, "-o", "toml" });
    defer merged.deinit();
    try merged.expect(0, "a = 1\n\n[t]\nx = 1\ny = true\n", "");

    const inferred = try termancy(&.{ "cfg", "schema", "infer", b_path });
    defer inferred.deinit();
    try testing.expectEqual(0, inferred.status);
    try testing.expect(std.mem.indexOf(u8, inferred.out, "\"type\": \"boolean\"") != null);
}

test "set and fmt keep a private file private" {
    if (!@hasDecl(std.Io.File.Permissions, "fromMode")) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.toml", .data = "token = \"s\"\n" });
    try tmp.dir.setFilePermissions(testing.io, "secret.toml", .fromMode(0o600), .{});
    const before = try tmp.dir.statFile(testing.io, "secret.toml", .{});
    // drvfs and FAT record no modes: nothing to keep there.
    if (before.permissions.toMode() & 0o777 != 0o600) return error.SkipZigTest;
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "secret.toml" });
    defer testing.allocator.free(path);

    const set = try termancy(&.{ "cfg", "set", "-c", path, "other", "1" });
    defer set.deinit();
    try set.expect(0, "", "");
    const after_set = try tmp.dir.statFile(testing.io, "secret.toml", .{});
    try testing.expectEqual(0o600, after_set.permissions.toMode() & 0o777);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.toml", .data = "a   =   1\n" });
    try tmp.dir.setFilePermissions(testing.io, "secret.toml", .fromMode(0o600), .{});
    const formatted = try termancy(&.{ "cfg", "fmt", path });
    defer formatted.deinit();
    try testing.expectEqual(0, formatted.status);
    const after_fmt = try tmp.dir.statFile(testing.io, "secret.toml", .{});
    try testing.expectEqual(0o600, after_fmt.permissions.toMode() & 0o777);
    const rewritten = try readTmp(tmp, "secret.toml");
    defer testing.allocator.free(rewritten);
    try testing.expectEqualStrings("a = 1\n", rewritten); // It was rewritten.
}

test "merge --base merges three ways, keeping comments, and fails on conflicts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const documents = [_][2][]const u8{
        .{ "base.toml", "a = 1\nb = 1\nc = 1\n" },
        .{ "ours.toml", "# mine\na = 2\nb = 1\nc = 5\n" },
        .{ "theirs.toml", "a = 1\nb = 3\nc = 6\n" },
    };
    for (documents) |f| try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
    var paths: [3][]u8 = undefined;
    for (&paths, [_][]const u8{ "base.toml", "ours.toml", "theirs.toml" }) |*p, name| {
        p.* = try std.fs.path.join(testing.allocator, &.{ dir, name });
    }
    defer for (paths) |p| testing.allocator.free(p);

    const conflicted = try termancy(&.{ "cfg", "merge", "--base", paths[0], paths[1], paths[2] });
    defer conflicted.deinit();
    const conflict = "termancy: conflict: c: ours 5, theirs 6, base 1\n";
    try conflicted.expect(1, "# mine\na = 2\nb = 3\nc = 5\n", conflict);

    const theirs = "a = 1\nb = 3\nc = 1\nd = true\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "theirs.toml", .data = theirs });
    const argv = &.{ "cfg", "merge", "--base", paths[0], paths[1], paths[2], "--write" };
    const written = try termancy(argv);
    defer written.deinit();
    try written.expect(0, "", "");
    const after = try readTmp(tmp, "ours.toml");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("# mine\na = 2\nb = 3\nc = 5\nd = true\n", after);
}

test "schema env writes a .env.example, and validate warns about unknown variables" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "schema.json", .data =
        \\{"properties": {"port": {"type": "integer", "default": 80, "description": "Port"},
        \\ "token": {"type": "string", "writeOnly": true, "default": "x"},
        \\ "db": {"type": "object", "properties": {"url": {"type": "string"}}}}}
    });
    // No port in the file: $APP_PORT, text, is not read into it for the check.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.toml", .data = "[db]\nurl = \"u\"\n" });
    const schema = try std.fs.path.join(testing.allocator, &.{ dir, "schema.json" });
    defer testing.allocator.free(schema);
    const app = try std.fs.path.join(testing.allocator, &.{ dir, "app.toml" });
    defer testing.allocator.free(app);

    const example = try termancy(&.{ "cfg", "schema", "env", schema, "--prefix", "APP" });
    defer example.deinit();
    try example.expect(0, "# Port\nAPP_PORT=80\n\nAPP_TOKEN=\n\nAPP_DB_URL=\n", "");

    const root: cli.App = .{ .root = &@import("../../main.zig").root, .completion_command = false };
    const argv = &.{ "cfg", "-c", app, "--env-prefix", "APP", "validate", "--schema", schema };
    const env = &.{ .{ "APP_PROT", "2" }, .{ "APP_PORT", "8080" } };
    const validated = try cli.testing.run(root, argv, .{ .env = env });
    defer validated.deinit();
    try validated.expect(
        0,
        "configuration: ok\n",
        "termancy: warning: $APP_PROT: no setting reads it; did you mean $APP_PORT?\n",
    );
}
