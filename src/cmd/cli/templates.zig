//! The files `termancy cli init` and `termancy cli add` write. Each template writes text that is
//! already formatted as `zig fmt` would leave it, so no formatter needs to run.
//!
//! A file with subcommands carries two marker lines that `add` inserts before:
//! `// termancy:subcommands` inside `.subcommands = .{ ... }`, and `// termancy:tests` inside a
//! `test { ... }` block, which references each child file so its tests run.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const flagspec = @import("flagspec.zig");
const Spec = flagspec.Spec;

pub const subcommands_marker = "// termancy:subcommands";
pub const tests_marker = "// termancy:tests";

/// Calls a template with an allocating writer and returns what it wrote.
pub fn render(
    arena: std.mem.Allocator,
    comptime template: anytype,
    args: anytype,
) std.mem.Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    // An allocating writer fails only when it cannot allocate.
    @call(.auto, template, .{&out.writer} ++ args) catch return error.OutOfMemory;
    return out.written();
}

pub const gitignore =
    \\.zig-cache/
    \\zig-out/
    \\zig-pkg/
    \\
;

/// What the project is made around.
pub const Kind = enum {
    /// Commands written by hand, and a configuration file.
    plain,
    /// A program on the screen.
    tui,
    /// The operations of an API.
    api,
    /// The same, for an API whose users log in.
    api_with_login,
};

/// `build.zig`: the executable `name` from `src/main.zig`, with `cli` and what else its kind
/// needs imported from the `termancy` dependency; `run` and `test` steps, and for a plain one
/// `schema`.
pub fn buildZig(w: *Writer, name: []const u8, kind: Kind) Writer.Error!void {
    try w.writeAll(
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const termancy = b.dependency("termancy", .{ .target = target, .optimize = optimize });
        \\
        \\    const root_module = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .imports = &.{
        \\
    );
    const modules: []const []const u8 = switch (kind) {
        .plain => &.{ "cli", "cfg", "field" },
        .tui => &.{ "cli", "field", "tui" },
        .api => &.{ "cli", "field", "sys" },
        .api_with_login => &.{ "cli", "cfg", "field", "sys" },
    };
    for (modules) |module| try w.print(
        "            .{{ .name = \"{s}\", .module = termancy.module(\"{s}\") }},\n",
        .{ module, module },
    );
    try w.print(
        \\        }},
        \\    }});
        \\    const exe = b.addExecutable(.{{ .name = "{s}", .root_module = root_module }});
        \\    b.installArtifact(exe);
        \\
        \\    const run = b.addRunArtifact(exe);
        \\    run.step.dependOn(b.getInstallStep());
        \\    run.addPassthruArgs();
        \\    b.step("run", "Run {s}").dependOn(&run.step);
        \\
        \\    const tests = b.addTest(.{{ .root_module = root_module }});
        \\    const test_step = b.step("test", "Run the tests");
        \\    test_step.dependOn(&b.addRunArtifact(tests).step);
        \\
    , .{ name, name });
    if (kind == .tui) try w.writeAll(
        \\
        \\    // The built program, in a terminal of its own.
        \\    const built = b.addOptions();
        \\    built.addOptionPath("exe", exe.getEmittedBin());
        \\    const terminal_tests = b.addTest(.{ .root_module = b.createModule(.{
        \\        .root_source_file = b.path("test/terminal.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .imports = &.{.{ .name = "tui", .module = termancy.module("tui") }},
        \\    }) });
        \\    terminal_tests.root_module.addOptions("built", built);
        \\    const run_terminal_tests = b.addRunArtifact(terminal_tests);
        \\    run_terminal_tests.setCwd(b.path("."));
        \\    test_step.dependOn(&run_terminal_tests.step);
        \\
    );
    if (kind == .plain) try w.writeAll(
        \\
        \\    // The settings' JSON Schema, built for this machine whatever the target.
        \\    const host_termancy = b.dependency("termancy", .{ .target = b.graph.host });
        \\    const schema = b.addExecutable(.{
        \\        .name = "schema",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/settings.zig"),
        \\            .target = b.graph.host,
        \\            .imports = &.{
        \\                .{ .name = "cfg", .module = host_termancy.module("cfg") },
        \\                .{ .name = "cli", .module = host_termancy.module("cli") },
        \\                .{ .name = "field", .module = host_termancy.module("field") },
        \\            },
        \\        }),
        \\    });
        \\    const schema_json = b.addRunArtifact(schema).captureStdOut(.{});
        \\    b.step("schema", "Write the settings' JSON Schema to zig-out/schema.json")
        \\        .dependOn(&b.addInstallFile(schema_json, "schema.json").step);
        \\
    );
    try w.writeAll("}\n");
}

/// Where `build.zig.zon` gets `termancy` from.
pub const Dependency = union(enum) {
    /// No entry yet; `zig fetch --save=termancy <url>` adds one.
    none,
    /// A checkout, relative to the project.
    path: []const u8,
};

/// `build.zig.zon`. `package` must be a valid bare Zig identifier; `fingerprint` must belong
/// to it (see `fingerprint`).
pub fn buildZon(
    w: *Writer,
    package: []const u8,
    fingerprint_value: u64,
    dependency: Dependency,
) Writer.Error!void {
    assert(std.zig.isValidId(package));
    try w.print(
        \\.{{
        \\    .name = .{s},
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x{x},
        \\    .minimum_zig_version = "0.17.0",
        \\
    , .{ package, fingerprint_value });
    switch (dependency) {
        .none => try w.writeAll("    .dependencies = .{},\n"),
        .path => |path| try w.print(
            \\    .dependencies = .{{
            \\        .termancy = .{{ .path = "{f}" }},
            \\    }},
            \\
        , .{std.zig.fmtString(path)}),
    }
    try w.writeAll(
        \\    .paths = .{
        \\        "build.zig",
        \\        "build.zig.zon",
        \\        "src",
        \\    },
        \\}
        \\
    );
}

/// A package fingerprint as `zig init` makes one: a random id in the low half (never 0 or
/// all ones) and the CRC-32 of the package name in the high half.
pub fn fingerprint(random: std.Random, package: []const u8) u64 {
    const id = random.intRangeLessThan(u32, 1, 0xffffffff);
    return @as(u64, std.hash.Crc32.hash(package)) << 32 | id;
}

/// `src/main.zig`: `main` and the root command, listing `hello` (`src/cmd/hello.zig`) at the
/// markers as `termancy cli add` would.
pub fn mainZig(w: *Writer, name: []const u8) Writer.Error!void {
    try w.print(
        \\//! `{s}`: the entry point and the command tree.
        \\//!
        \\//! Each command lives in `src/cmd/`. `termancy cli add <path...>` writes one and lists it
        \\//! at the `termancy:subcommands` marker below.
        \\
        \\const std = @import("std");
        \\const cli = @import("cli");
        \\
        \\pub const version = "0.1.0";
        \\
        \\pub const root = cli.command(.{{
        \\    .name = "{s}",
        \\    .summary = "A command-line application built with termancy",
        \\    .subcommands = .{{
        \\        @import("cmd/hello.zig").command,
        \\        {s}
        \\    }},
        \\}});
        \\
        \\pub fn main(init: std.process.Init) u8 {{
        \\    const app: cli.App = .{{ .root = &root, .version = version }};
        \\    return app.run(init);
        \\}}
        \\
        \\test {{
        \\    _ = @import("settings.zig");
        \\    _ = @import("cmd/hello.zig");
        \\    {s}
        \\}}
        \\
    , .{ name, name, subcommands_marker, tests_marker });
}

/// `src/main.zig` of an API's program: the commands of `src/api`, and at the markers those
/// written by hand.
pub fn apiMainZig(w: *Writer, name: []const u8) Writer.Error!void {
    try w.print(
        \\//! `{s}`: the entry point and the command tree.
        \\//!
        \\//! The API's commands are in `src/api/`, written by `termancy cli generate` whenever the
        \\//! API's description changes. Those of your own go into `src/cmd/`: `termancy cli add
        \\//! <path...>` writes one and lists it at the `termancy:subcommands` marker below.
        \\
        \\const std = @import("std");
        \\const cli = @import("cli");
        \\const operations = @import("api/operations.zig");
        \\
        \\/// The API's, for commands of your own.
        \\pub const types = @import("api/types.zig");
        \\
        \\pub const version = "0.1.0";
        \\
        \\pub const root = cli.command(.{{
        \\    .name = "{s}",
        \\    .summary = "A command-line client of an API",
        \\    .persistent_flags = operations.flags,
        \\    .subcommands = operations.commands ++ [_]cli.Command{{
        \\        cli.mcp.command,
        \\        {s}
        \\    }},
        \\}});
        \\
        \\pub fn main(init: std.process.Init) u8 {{
        \\    const app: cli.App = .{{ .root = &root, .version = version }};
        \\    return app.run(init);
        \\}}
        \\
        \\test {{
        \\    _ = operations;
        \\    _ = types;
        \\    {s}
        \\}}
        \\
    , .{ name, name, subcommands_marker, tests_marker });
}

/// `src/client.zig`: what a project may change of its client. It is the user's.
/// `grpc`: of native gRPC's client.
pub fn clientZig(w: *Writer, has_login: bool, grpc: bool) Writer.Error!void {
    try w.print(
        \\//! The client that the commands in `src/api/` use. This file is yours.
        \\
        \\const cli = @import("cli");
        \\const sys = @import("sys");
        \\
        \\/// Called before each request, with `client.auth` as the environment has it. For
        \\/// credentials of another kind, as after a login in the browser (`sys.login`), set it here:
        \\/// `.auth = &.{{.{{ .bearer = session.source() }}}}`.
        \\pub fn configure(ctx: *cli.Context, client: *sys.{s}.Client) !void {{
        \\    _ = ctx;
        \\    client.timeout = .fromSeconds(60);
        \\}}
        \\
    , .{if (grpc) "grpc" else "http"});
    if (has_login) try w.writeAll(
        \\
        \\/// This program's ID at the service, for `login`: register it there as a public client whose
        \\/// redirect URI is `http://127.0.0.1/callback`. A `configureLogin` here can set more (see
        \\/// `src/api/login.zig`).
        \\pub const client_id = "";
        \\
    );
}

pub fn apiReadme(w: *Writer, name: []const u8) Writer.Error!void {
    try w.print(
        \\# {s}
        \\
        \\A command-line client of an API, built on the `cli` and `sys` modules of termancy.
        \\
        \\```sh
        \\zig build run -- --help
        \\zig build test
        \\termancy cli generate
        \\```
        \\
        \\`termancy cli generate` writes `src/api/` again from the API's description, which
        \\`src/api/api.zon` names. It refuses to replace a file there that was edited: what is
        \\yours goes into `src/client.zig` (credentials, headers, timeouts) and `src/cmd/`.
        \\
        \\Where the API is and who asks come from the environment; `--help` of a command and
        \\`src/api/operations.zig` name the variables.
        \\
    , .{name});
}

/// The files of a new project that hold more than a line or two of its own: Zig files with
/// `app-name` where the name goes, and `APP_NAME` where the prefix of its environment variables
/// does.
pub const starter = struct {
    pub const settings = @embedFile("starter/settings.zig");
    pub const hello = @embedFile("starter/hello.zig");
    pub const tui_app = @embedFile("starter/tui_app.zig");
    pub const tui_main = @embedFile("starter/tui_main.zig");
    pub const tui_terminal = @embedFile("starter/tui_terminal.zig");
};

/// A file of `starter`, for the application `name`.
pub fn starterFile(w: *Writer, comptime source: []const u8, name: []const u8) Writer.Error!void {
    var rest: []const u8 = source;
    while (std.ascii.findIgnoreCase(rest, "app")) |at| {
        const token = rest[at..@min(at + "app-name".len, rest.len)];
        if (std.mem.eql(u8, token, "app-name")) {
            try w.writeAll(rest[0..at]);
            try w.writeAll(name);
        } else if (std.mem.eql(u8, token, "APP_NAME")) {
            try w.writeAll(rest[0..at]);
            for (name) |c| try w.writeByte(if (c == '-') '_' else std.ascii.toUpper(c));
        } else {
            try w.writeAll(rest[0 .. at + 3]);
            rest = rest[at + 3 ..];
            continue;
        }
        rest = rest[at + token.len ..];
    }
    try w.writeAll(rest);
}

pub fn readme(w: *Writer, name: []const u8) Writer.Error!void {
    try w.print(
        \\# {s}
        \\
        \\A command-line application built on the `cli` and `cfg` modules of termancy.
        \\
        \\```sh
        \\zig build run -- --help
        \\zig build test
        \\termancy cli add greet --flag name:string=world --summary "Greet someone"
        \\```
        \\
        \\The command tree starts in `src/main.zig`; each command is a file under `src/cmd/`.
        \\What can be set is `Settings` in `src/settings.zig`: in a configuration file, in the
        \\environment, and with flags. For a starter file with every setting:
        \\
        \\```sh
        \\zig build schema
        \\termancy cfg init {s}.toml --schema zig-out/schema.json
        \\```
        \\
    , .{ name, name });
}

pub fn tuiReadme(w: *Writer, name: []const u8) Writer.Error!void {
    try w.print(
        \\# {s}
        \\
        \\A terminal application built on the `cli` and `tui` modules of termancy.
        \\
        \\```sh
        \\zig build run
        \\zig build test
        \\termancy tui dev         # run it, rebuilt as you edit it
        \\termancy tui add table   # copy another component into src/ui
        \\```
        \\
        \\What it shows and does is `src/App.zig`; `src/main.zig` starts it. The components in
        \\`src/ui/` are yours to change. The tests in `src/` run on a screen in memory; the one in
        \\`test/terminal.zig` starts the built program in a terminal of its own.
        \\
    , .{name});
}

/// A group: `src/cmd/<path>/main.zig`, a command with only subcommands.
pub fn group(w: *Writer, path: []const []const u8) Writer.Error!void {
    assert(path.len > 0);
    try w.writeAll("//! `");
    try writeWords(w, path);
    try w.print(
        \\`: the {s} commands.
        \\
        \\const cli = @import("cli");
        \\
        \\pub const command = cli.command(.{{
        \\    .name = "{s}",
        \\    .summary = "The {s} commands",
        \\    .subcommands = .{{
        \\        {s}
        \\    }},
        \\}});
        \\
        \\test {{
        \\    {s}
        \\}}
        \\
    , .{
        path[path.len - 1],
        path[path.len - 1],
        path[path.len - 1],
        subcommands_marker,
        tests_marker,
    });
}

/// What a leaf command is made from.
pub const Leaf = struct {
    /// The command path below the root: `config get`.
    path: []const []const u8,
    summary: []const u8 = "",
    flags: []const Spec = &.{},
    args_min: usize = 0,
    /// `null` for no limit.
    args_max: ?usize = 0,
};

/// A leaf: a `Flags` struct, the command, a handler that prints what it was given, and a
/// test that runs it.
pub fn leaf(w: *Writer, l: Leaf) Writer.Error!void {
    assert(l.path.len > 0);
    assert(l.args_max == null or l.args_max.? >= l.args_min);
    try w.writeAll("//! `");
    try writeWords(w, l.path);
    if (l.summary.len > 0) try w.print("`: {s}\n", .{l.summary}) else try w.writeAll("`.\n");
    try w.writeAll("\nconst std = @import(\"std\");\nconst cli = @import(\"cli\");\n");
    if (l.flags.len > 0) try w.writeAll("const field = @import(\"field\");\n");
    try w.writeAll("\n");
    if (l.flags.len > 0) try flagsStruct(w, "Flags", l.flags);
    try commandSpec(w, l);
    try handler(w, l);
    try testBlock(w, l);
}

fn flagsStruct(w: *Writer, name: []const u8, flags: []const Spec) Writer.Error!void {
    try w.print("const {s} = struct {{\n", .{name});
    for (flags) |s| {
        try w.print("    {s}: ", .{s.field});
        try fieldType(w, s);
        if (s.default) |default| {
            try w.print(" = {s}", .{default});
        } else if (s.list) {
            try w.writeAll(" = &.{}");
        } else if (s.count) {
            try w.writeAll(" = 0");
        } else if (s.base == .bool) {
            try w.writeAll(" = false");
        } else if (!s.required) {
            try w.writeAll(" = null");
        }
        try w.writeAll(",\n");
    }
    try w.writeAll("};\n\n");
    if (hasHelp(flags)) {
        try w.writeAll("/// What the flags mean.\n");
        try w.print("const Specs = field.Set(.{{field.Spec({s}){{ .fields = .{{\n", .{name});
        for (flags) |s| if (s.help.len > 0) {
            try w.print(
                "    .{s} = .{{ .help = \"{f}\" }},\n",
                .{ s.field, std.zig.fmtString(s.help) },
            );
        };
        try w.writeAll("} }});\n\n");
    }
    var any = false;
    for (flags) |s| any = any or s.short != null or s.count;
    try w.print("/// How they are spelled.\nconst flag_flags = cli.flags({s}, {s}, ", .{
        name,
        if (hasHelp(flags)) "Specs" else "field.none",
    });
    if (!any) return w.writeAll(".{});\n\n");
    try w.writeAll(".{ .fields = .{\n");
    for (flags) |s| {
        if (s.short == null and !s.count) continue;
        try w.print("    .{s} = .{{", .{s.field});
        var first = true;
        if (s.short) |short| try entry(w, &first, "short", "'{c}'", short);
        if (s.count) try entry(w, &first, "count", "{s}", "true");
        try w.writeAll(" },\n");
    }
    try w.writeAll("} });\n\n");
}

fn hasHelp(flags: []const Spec) bool {
    for (flags) |s| if (s.help.len > 0) return true;
    return false;
}

fn entry(
    w: *Writer,
    first: *bool,
    comptime name: []const u8,
    comptime fmt: []const u8,
    value: anytype,
) Writer.Error!void {
    try w.writeAll(if (first.*) " ." ++ name ++ " = " else ", ." ++ name ++ " = ");
    try w.print(fmt, .{value});
    first.* = false;
}

fn fieldType(w: *Writer, s: Spec) Writer.Error!void {
    if (s.isOptional()) try w.writeByte('?');
    if (s.list) try w.writeAll("[]const ");
    switch (s.base) {
        .bool => try w.writeAll("bool"),
        .int => |int| try w.print("{c}{d}", .{ @as(u8, if (int.signed) 'i' else 'u'), int.bits }),
        .float => |bits| try w.print("f{d}", .{bits}),
        .string => try w.writeAll("[]const u8"),
        .@"enum" => |choices| {
            try w.writeAll("enum { ");
            for (choices, 0..) |choice, i| {
                if (i > 0) try w.writeAll(", ");
                try writeField(w, choice);
            }
            try w.writeAll(" }");
        },
    }
}

/// `very-slow` as a Zig identifier: `very_slow`.
fn writeField(w: *Writer, word: []const u8) Writer.Error!void {
    for (word) |c| try w.writeByte(if (c == '-') '_' else c);
}

fn commandSpec(w: *Writer, l: Leaf) Writer.Error!void {
    try w.print("pub const command = cli.command(.{{\n    .name = \"{s}\",\n", .{
        l.path[l.path.len - 1],
    });
    if (l.summary.len > 0) {
        try w.print("    .summary = \"{f}\",\n", .{std.zig.fmtString(l.summary)});
    }
    if (l.flags.len > 0) try w.writeAll("    .flags = flag_flags,\n");
    if (l.args_max == null or l.args_max.? > 0) {
        try w.print("    .args = .{{ .min = {d}, .max = ", .{l.args_min});
        if (l.args_max) |max| try w.print("{d}", .{max}) else try w.writeAll("null");
        try w.writeAll(", .usage = \"");
        try argsUsage(w, l.args_min, l.args_max);
        try w.writeAll("\" },\n");
    }
    try w.writeAll("    .run = run,\n});\n\n");
}

/// `<arg> [arg]`, `<arg> [arg...]`.
fn argsUsage(w: *Writer, min: usize, max: ?usize) Writer.Error!void {
    for (0..min) |i| try w.writeAll(if (i == 0) "<arg>" else " <arg>");
    if (max) |m| {
        for (min..m) |i| try w.writeAll(if (i == 0) "[arg]" else " [arg]");
    } else {
        try w.writeAll(if (min == 0) "[arg...]" else " [arg...]");
    }
}

fn handler(w: *Writer, l: Leaf) Writer.Error!void {
    if (l.flags.len > 0) {
        try w.writeAll("fn run(ctx: *cli.Context, flags: Flags) !void {\n");
    } else {
        try w.writeAll("fn run(ctx: *cli.Context) !void {\n");
    }
    try printFields(w, l, "flags");
    if (l.args_max == null or l.args_max.? > 0) {
        try w.writeAll("    for (ctx.args) |arg| try ctx.out.print(\"arg={s}\\n\", .{arg});\n");
    }
    try w.writeAll("}\n\n");
}

/// The handler's body before the arguments: the path, then `name=value` per flag of
/// `owner` (`flags`, or a flow's `state`).
fn printFields(w: *Writer, l: Leaf, owner: []const u8) Writer.Error!void {
    try w.writeAll("    try ctx.out.writeAll(\"");
    try writeWords(w, l.path);
    try w.writeAll("\\n\");\n");
    for (l.flags) |s| {
        if (s.list) {
            try w.print("    try ctx.out.print(\"{s}={{d}} values\\n\", .{{{s}.{s}.len}});\n", .{
                s.name, owner, s.field,
            });
            continue;
        }
        try w.print("    try ctx.out.print(\"{s}={{{s}{s}}}\\n\", .{{{s}.{s}}});\n", .{
            s.name,
            if (s.isOptional()) "?" else "",
            specifier(s),
            owner,
            s.field,
        });
    }
}

/// The most flags `flowLeaf` takes.
pub const max_flow_flags = 32;

/// Whether a flow can ask for the flag: lists and counters are given on the command line.
fn askable(s: Spec) bool {
    return !s.list and !s.count;
}

/// A command that is a flow (`termancy cli add --flow`): its flags are the flow's state, each
/// one it can ask for is a question (skipped when given as a flag), and a last step does
/// the work. The test answers the questions with a script.
pub fn flowLeaf(w: *Writer, l: Leaf) Writer.Error!void {
    assert(l.path.len > 0);
    var any_question = false;
    for (l.flags) |s| any_question = any_question or askable(s);
    // A flow with nothing to ask asks for a name, to show how.
    const sample = [_]Spec{.{
        .name = "name",
        .field = "name",
        .base = .string,
        .default = "\"\"",
    }};
    var flow = l;
    if (!any_question) flow.flags = &sample;
    // A required flag becomes a required question: the flag itself may then be left out,
    // and the question asks for it.
    var copies: [max_flow_flags]Spec = undefined;
    assert(flow.flags.len <= copies.len);
    for (copies[0..flow.flags.len], flow.flags) |*copy, s| {
        copy.* = s;
        copy.required = false;
    }
    const original = flow.flags;
    flow.flags = copies[0..original.len];
    try w.writeAll("//! `");
    try writeWords(w, l.path);
    if (l.summary.len > 0) try w.print("`: {s}\n", .{l.summary}) else try w.writeAll("`.\n");
    try w.writeAll(
        \\//!
        \\//! A flow (see `cli.flow`): each step asks a question or does something, and decides
        \\//! what comes next. Every question can be answered by its flag instead, so scripts
        \\//! run it too. `--dry-run` asks, and reports the actions without doing them.
        \\
        \\const std = @import("std");
        \\const cli = @import("cli");
        \\const field = @import("field");
        \\
        \\/// What the steps share. Every field is also a flag.
        \\
    );
    try flagsStruct(w, "State", flow.flags);
    try w.writeAll("const Step = enum { ");
    for (flow.flags) |s| if (askable(s)) try w.print("{s}, ", .{s.field});
    try w.writeAll("work };\n\n");
    try w.writeAll("const flow: cli.Flow(State, Step) = .{ .start = .");
    for (flow.flags) |s| if (askable(s)) {
        try w.print("{s}", .{s.field});
        break;
    };
    try w.writeAll(", .steps = .{\n");
    var questions: usize = 0;
    for (flow.flags, original) |s, given| {
        if (!askable(s)) continue;
        questions += 1;
        try w.print(
            "    .{s} = .{{\n        .ask = .{{ .field = \"{s}\", .label = \"",
            .{ s.field, s.field },
        );
        if (s.help.len > 0) try w.print("{f}", .{std.zig.fmtString(s.help)}) else {
            try w.writeByte(std.ascii.toUpper(s.name[0]));
            try w.print("{s}?", .{s.name[1..]});
        }
        try w.writeAll("\"");
        if (given.required) try w.writeAll(", .required = true");
        try w.writeAll(" },\n        .next = .");
        var next: []const u8 = "work";
        var seen: usize = 0;
        for (flow.flags) |t| {
            if (!askable(t)) continue;
            seen += 1;
            if (seen == questions + 1) {
                next = t.field;
                break;
            }
        }
        try w.print("{s},\n    }},\n", .{next});
    }
    try w.writeAll(
        \\    // A step can also skip itself (`.when`), undo what it did when a later step fails
        \\    // (`.undo`), or choose the next step from the state (`.decide`).
        \\    .work = .{ .title = "Work", .run = work },
        \\} };
        \\
        \\
    );
    try w.print(
        "pub const command = cli.command(.{{\n    .name = \"{s}\",\n",
        .{l.path[l.path.len - 1]},
    );
    if (l.summary.len > 0) {
        try w.print("    .summary = \"{f}\",\n", .{std.zig.fmtString(l.summary)});
    }
    try w.writeAll(
        \\    .flags = flag_flags,
        \\    .dry_run = true,
        \\    .run = run,
        \\});
        \\
        \\fn run(ctx: *cli.Context, flags: State) !void {
        \\    var state = flags;
        \\    _ = try flow.run(ctx, &state);
        \\}
        \\
        \\fn work(ctx: *cli.Context, state: *State) !void {
        \\
    );
    try printFields(w, flow, "state");
    try w.writeAll("}\n\ntest \"");
    try writeWords(w, l.path);
    try w.writeAll("\" {\n    var script: cli.flow.Script = .{ .answers = &.{");
    var first = true;
    for (flow.flags) |s| {
        if (!askable(s)) continue;
        try w.writeAll(if (first) " \"" else ", \"");
        first = false;
        switch (s.base) {
            .bool => try w.writeAll("y"),
            .int => try w.writeAll("1"),
            .float => try w.writeAll("1.5"),
            .string => try w.writeAll("x"),
            .@"enum" => |choices| try w.writeAll(choices[0]),
        }
        try w.writeByte('"');
    }
    try w.writeAll(
        \\ } };
        \\    const app: cli.App = .{
        \\        .root = &command,
        \\        .completion_command = false,
        \\        .asker = script.asker(),
        \\    };
        \\    // Standard input makes the run interactive, as at a terminal, so it is asked.
        \\    const result = try cli.testing.run(app, &.{}, .{ .stdin = "" });
        \\    defer result.deinit();
        \\    try std.testing.expectEqual(0, result.status);
        \\    try std.testing.expectEqualStrings(
        \\
    );
    try w.writeAll("        \\\\");
    try writeWords(w, l.path);
    try w.writeByte('\n');
    for (flow.flags) |s| {
        try w.print("        \\\\{s}=", .{s.name});
        if (askable(s)) switch (s.base) {
            .bool => try w.writeAll("true"),
            .int => try w.writeAll("1"),
            .float => try w.writeAll("1.5"),
            .string => try w.writeAll("x"),
            .@"enum" => |choices| try writeField(w, choices[0]),
        } else try expectedValue(w, s);
        try w.writeByte('\n');
    }
    try w.writeAll(
        \\        \\
        \\    , result.out);
        \\}
        \\
    );
}

fn specifier(s: Spec) []const u8 {
    return switch (s.base) {
        .bool => "",
        .int, .float => "d",
        .string => "s",
        .@"enum" => "t",
    };
}

fn testBlock(w: *Writer, l: Leaf) Writer.Error!void {
    try w.writeAll("test \"");
    try writeWords(w, l.path);
    try w.writeAll(
        \\" {
        \\    const app: cli.App = .{ .root = &command, .completion_command = false };
        \\    const result = try cli.testing.run(app, &.{
    );
    try testArgs(w, l);
    try w.writeAll(
        \\, .{});
        \\    defer result.deinit();
        \\    try result.expect(0,
        \\
    );
    try w.writeAll("        \\\\");
    try writeWords(w, l.path);
    try w.writeByte('\n');
    for (l.flags) |s| {
        try w.print("        \\\\{s}=", .{s.name});
        try expectedValue(w, s);
        try w.writeByte('\n');
    }
    for (0..l.args_min) |i| try w.print("        \\\\arg=arg{d}\n", .{i + 1});
    try w.writeAll(
        \\        \\
        \\    , "");
        \\}
        \\
    );
}

/// The arguments the generated test passes: a value for every required flag, then the
/// fewest positionals allowed.
fn testArgs(w: *Writer, l: Leaf) Writer.Error!void {
    var count: usize = 0;
    for (l.flags) |s| {
        if (!s.required) continue;
        try w.print("{s}\"--{s}\", \"", .{ if (count == 0) " " else ", ", s.name });
        try sampleValue(w, s);
        try w.writeByte('"');
        count += 1;
    }
    for (0..l.args_min) |i| {
        try w.print("{s}\"arg{d}\"", .{ if (count == 0) " " else ", ", i + 1 });
        count += 1;
    }
    try w.writeAll(if (count == 0) "}" else " }");
}

/// A value the generated test passes for a required flag, as typed.
fn sampleValue(w: *Writer, s: Spec) Writer.Error!void {
    assert(s.required);
    switch (s.base) {
        .bool => unreachable, // `flagspec` rejects required booleans.
        .int => try w.writeAll("1"),
        .float => try w.writeAll("1.5"),
        .string => try w.writeAll("x"),
        .@"enum" => |choices| try w.writeAll(choices[0]),
    }
}

/// What the handler prints for the flag in the generated test.
fn expectedValue(w: *Writer, s: Spec) Writer.Error!void {
    if (s.list) return w.writeAll("0 values");
    if (s.count) return w.writeAll(s.default orelse "0");
    if (s.required) return switch (s.base) {
        .@"enum" => |choices| writeField(w, choices[0]),
        else => sampleValue(w, s),
    };
    const default = s.default orelse return w.writeAll(if (s.base == .bool) "false" else "null");
    switch (s.base) {
        // The source literal, unquoted and unescaped: `"a\"b"` prints as `a"b`.
        .string => try writeUnescaped(w, default[1 .. default.len - 1]),
        // `.very_slow` prints as `very_slow`.
        .@"enum" => try w.writeAll(default[1..]),
        else => try w.writeAll(default),
    }
}

/// Undoes `std.zig.fmtString` for printable ASCII, the only text `flagspec` accepts as a
/// string default: only `\\` and `\"` are escaped.
fn writeUnescaped(w: *Writer, escaped: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < escaped.len) : (i += 1) {
        if (escaped[i] == '\\') i += 1;
        try w.writeByte(escaped[i]);
    }
}

fn writeWords(w: *Writer, words: []const []const u8) Writer.Error!void {
    for (words, 0..) |word, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(word);
    }
}

const testing = std.testing;

test leaf {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var message: []const u8 = "";
    const specs = try flagspec.parseAll(arena, &.{
        "name:string=world,short=n,help=Who to \"greet\"",
        "times:u8=1",
        "loud:bool",
        "mode:enum(plain|fancy),required",
        "tag:list(string)",
        "limit:int",
    }, &message);
    const text = try render(arena, leaf, .{Leaf{
        .path = &.{"greet"},
        .summary = "Say hello",
        .flags = specs,
        .args_max = 1,
    }});
    try testing.expectEqualStrings(
        \\//! `greet`: Say hello
        \\
        \\const std = @import("std");
        \\const cli = @import("cli");
        \\const field = @import("field");
        \\
        \\const Flags = struct {
        \\    name: []const u8 = "world",
        \\    times: u8 = 1,
        \\    loud: bool = false,
        \\    mode: enum { plain, fancy },
        \\    tag: []const []const u8 = &.{},
        \\    limit: ?i64 = null,
        \\};
        \\
        \\/// What the flags mean.
        \\const Specs = field.Set(.{field.Spec(Flags){ .fields = .{
        \\    .name = .{ .help = "Who to \"greet\"" },
        \\} }});
        \\
        \\/// How they are spelled.
        \\const flag_flags = cli.flags(Flags, Specs, .{ .fields = .{
        \\    .name = .{ .short = 'n' },
        \\} });
        \\
        \\pub const command = cli.command(.{
        \\    .name = "greet",
        \\    .summary = "Say hello",
        \\    .flags = flag_flags,
        \\    .args = .{ .min = 0, .max = 1, .usage = "[arg]" },
        \\    .run = run,
        \\});
        \\
        \\fn run(ctx: *cli.Context, flags: Flags) !void {
        \\    try ctx.out.writeAll("greet\n");
        \\    try ctx.out.print("name={s}\n", .{flags.name});
        \\    try ctx.out.print("times={d}\n", .{flags.times});
        \\    try ctx.out.print("loud={}\n", .{flags.loud});
        \\    try ctx.out.print("mode={t}\n", .{flags.mode});
        \\    try ctx.out.print("tag={d} values\n", .{flags.tag.len});
        \\    try ctx.out.print("limit={?d}\n", .{flags.limit});
        \\    for (ctx.args) |arg| try ctx.out.print("arg={s}\n", .{arg});
        \\}
        \\
        \\test "greet" {
        \\    const app: cli.App = .{ .root = &command, .completion_command = false };
        \\    const result = try cli.testing.run(app, &.{ "--mode", "plain" }, .{});
        \\    defer result.deinit();
        \\    try result.expect(0,
        \\        \\greet
        \\        \\name=world
        \\        \\times=1
        \\        \\loud=false
        \\        \\mode=plain
        \\        \\tag=0 values
        \\        \\limit=null
        \\        \\
        \\    , "");
        \\}
        \\
    , text);
}

test "leaf: no flags, unlimited arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try render(arena_state.allocator(), leaf, .{Leaf{
        .path = &.{ "files", "copy" },
        .args_min = 2,
        .args_max = null,
    }});
    try testing.expect(std.mem.startsWith(u8, text,
        \\//! `files copy`.
        \\
        \\const std = @import("std");
        \\const cli = @import("cli");
        \\
        \\pub const command = cli.command(.{
        \\    .name = "copy",
        \\    .args = .{ .min = 2, .max = null, .usage = "<arg> <arg> [arg...]" },
        \\    .run = run,
        \\});
        \\
        \\fn run(ctx: *cli.Context) !void {
        \\    try ctx.out.writeAll("files copy\n");
        \\    for (ctx.args) |arg| try ctx.out.print("arg={s}\n", .{arg});
        \\}
        \\
    ));
    const call = "run(app, &.{ \"arg1\", \"arg2\" }, .{});\n";
    try testing.expect(std.mem.indexOf(u8, text, call) != null);
}

test group {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const path: []const []const u8 = &.{"config"};
    const text = try render(arena_state.allocator(), group, .{path});
    try testing.expectEqualStrings(
        \\//! `config`: the config commands.
        \\
        \\const cli = @import("cli");
        \\
        \\pub const command = cli.command(.{
        \\    .name = "config",
        \\    .summary = "The config commands",
        \\    .subcommands = .{
        \\        // termancy:subcommands
        \\    },
        \\});
        \\
        \\test {
        \\    // termancy:tests
        \\}
        \\
    , text);
}

test buildZon {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint_value: u64 = 0x1234_5678_9abc_def0;
    const local = try render(arena, buildZon, .{ "my_app", fingerprint_value, Dependency{
        .path = "../termancy",
    } });
    try testing.expectEqualStrings(
        \\.{
        \\    .name = .my_app,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x123456789abcdef0,
        \\    .minimum_zig_version = "0.17.0",
        \\    .dependencies = .{
        \\        .termancy = .{ .path = "../termancy" },
        \\    },
        \\    .paths = .{
        \\        "build.zig",
        \\        "build.zig.zon",
        \\        "src",
        \\    },
        \\}
        \\
    , local);
    const fetched = try render(arena, buildZon, .{ "my_app", fingerprint_value, Dependency.none });
    try testing.expect(std.mem.indexOf(u8, fetched, "    .dependencies = .{},\n") != null);
}

test fingerprint {
    var prng: std.Random.DefaultPrng = .init(1);
    const value = fingerprint(prng.random(), "demo");
    try testing.expectEqual(std.hash.Crc32.hash("demo"), @as(u32, @truncate(value >> 32)));
    const id: u32 = @truncate(value);
    try testing.expect(id != 0 and id != 0xffffffff);
}

test "init templates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try render(arena, mainZig, .{"demo"});
    try testing.expect(std.mem.indexOf(u8, main, "    .name = \"demo\",\n") != null);
    try testing.expect(std.mem.indexOf(u8, main,
        \\        @import("cmd/hello.zig").command,
        \\        // termancy:subcommands
    ) != null);
    const tests =
        \\test {
        \\    _ = @import("settings.zig");
        \\    _ = @import("cmd/hello.zig");
        \\    // termancy:tests
        \\}
    ;
    try testing.expect(std.mem.indexOf(u8, main, tests) != null);
    const build = try render(arena, buildZig, .{ "demo", .plain });
    try testing.expect(std.mem.indexOf(u8, build, ".name = \"demo\", .root_module") != null);
    try testing.expect(std.mem.indexOf(u8, build, "b.dependency(\"termancy\"") != null);
    const readme_text = try render(arena, readme, .{"demo"});
    try testing.expect(std.mem.startsWith(u8, readme_text, "# demo\n"));
}

test starterFile {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try render(arena_state.allocator(), starterFile, .{ "App app-name $APP_NAME_X app", "a-b" });
    try testing.expectEqualStrings("App a-b $A_B_X app", text);
}

test "what is written is formatted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        try render(arena, buildZig, .{ "demo", .plain }),
        try render(arena, buildZig, .{ "demo", .api }),
        try render(arena, buildZig, .{ "demo", .api_with_login }),
        try render(arena, mainZig, .{"demo"}),
        try render(arena, apiMainZig, .{"demo"}),
        try render(arena, clientZig, .{ true, false }),
        try render(arena, buildZig, .{ "demo", .tui }),
        try render(arena, starterFile, .{ starter.settings, "a-demo" }),
        try render(arena, starterFile, .{ starter.hello, "a-demo" }),
        try render(arena, starterFile, .{ starter.tui_app, "a-demo" }),
        try render(arena, starterFile, .{ starter.tui_main, "a-demo" }),
        try render(arena, starterFile, .{ starter.tui_terminal, "a-demo" }),
        try render(arena, leaf, .{Leaf{ .path = &.{"hello"}, .summary = "Say hello" }}),
    }) |source| {
        const tree: std.zig.Ast = try .parse(arena, try arena.dupeSentinel(u8, source, 0), .{});
        try testing.expectEqual(0, tree.errors.len);
        try testing.expectEqualStrings(try tree.renderAlloc(arena), source);
    }
}
