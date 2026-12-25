//! `cli.mcp.command`: the app's commands as tools for a language model, over the Model
//! Context Protocol on standard input and output.
//!
//! ```zig
//! const list = cli.command(.{
//!     .name = "list",
//!     .output = true,
//!     .mcp = .{ .read_only = true },
//!     ...
//! });
//! const root = cli.command(.{ .name = "app", .subcommands = .{ list, cli.mcp.command } });
//! ```
//!
//! An MCP client then starts `app mcp`. Only commands with `.mcp` are tools. One that asks
//! for confirmation also needs `.mcp = .{ .skip_confirmation = true }`: nobody is there to
//! answer, so the call runs it with `--yes`. A tool is named by the command's path joined
//! with `_` (`app_config_get`), and its arguments are the command's flags and positionals,
//! mapped as `json.zig` describes. Not arguments: secrets and the files they are read from
//! (give those to the server through the environment), hidden flags, and the library's own
//! `--yes`, `--output`, `--color`, `-v`, and `--log-level`. Persistent flags given to the
//! server itself (`app --profile dev mcp`) apply to every call, and are not arguments either.
//!
//! ## How a call runs
//!
//! Each call is a child process: this executable, with the command's path, one `--name=value`
//! word per flag, `--`, and the positionals. A value is therefore never read as another flag,
//! whatever it starts with, and it is parsed, checked, and reported as if typed. A process
//! rather than a function call because a handler may panic, write to file descriptor 1,
//! change the working directory, or never look at a cancelation; none of that may reach the
//! server or its protocol stream. The cost is a process per call, about a millisecond.
//!
//! Its standard input is empty and nothing prompts. Standard output is the result's text and,
//! for a command with `.output` (which runs with `--output=json`), its structured content;
//! standard error is a second text. A non-zero exit status, usage errors included, is a
//! result with `isError`. The result is what was written by half a second after the command
//! ended, if something it left in the background still holds its output. A canceled call is
//! stopped with the processes it started: SIGTERM, then SIGKILL after two seconds; on Windows
//! at once. When standard input ends, calls already received have a second to finish and be
//! answered (`printf ... | app mcp`); then they are stopped, and the server exits. SIGTERM,
//! SIGHUP, and SIGINT end the server at once, its calls stopped the same way with a second
//! between the two signals, and it exits with 128 and the signal's number. A second signal of
//! the same kind, or SIGKILL, ends it without that. On Windows, where nothing asks, the calls
//! are in job objects that end with the server however it ends.
//!
//! ## Protocol
//!
//! Revision 2026-07-28, which has no handshake, and, for clients that open with `initialize`,
//! 2025-11-25 and 2025-06-18. Tools only: no resources, prompts, or change notifications.

const std = @import("std");
const builtin = @import("builtin");
const ansi = @import("term").ansi;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Stringify = std.json.Stringify;
const Value = std.json.Value;
const Command = @import("Command.zig");
const Context = @import("Context.zig");
const Flag = @import("Flag.zig");
const interrupt = @import("interrupt.zig");
const Messages = @import("Messages.zig");
const json_zig = @import("json.zig");
const parse = @import("parse.zig");
const proctree = @import("proctree");
const spec = @import("spec.zig");

/// What `commandWith` changes.
pub const Options = struct {
    /// Told to the model once: what the tools are for and how they fit together.
    instructions: ?[]const u8 = null,
    /// A command that writes more than this many bytes, to either stream, is stopped and the
    /// call fails.
    max_output: usize = 1 << 20,
    /// Calls running at once; one more is refused with a result saying so.
    max_calls: usize = 8,
    /// A command that runs longer is stopped and the call fails; null waits as long as it
    /// takes, or until the client cancels.
    timeout: ?Io.Duration = null,
};

/// The longest message read; a longer one is skipped and answered with an error.
const max_message = 4 << 20;
/// How long the calls still running when standard input ends have to finish. The protocol
/// asks for a prompt exit then; clients (the official SDKs) send SIGTERM after two seconds.
const end_grace: Io.Duration = .fromSeconds(1);
/// How long a command has to end when the server was sent a signal: less than the two seconds
/// after which clients (the official SDKs) follow it with SIGKILL.
const signal_grace: Io.Duration = .fromSeconds(1);
/// How long the pipes of a command that has ended are read, when something it started still
/// holds them.
const pipe_grace: Io.Duration = .fromMilliseconds(500);

/// The revision without a handshake: every request names it in `_meta`.
const modern_version = "2026-07-28";
/// The revisions opened by `initialize`, newest first.
const legacy_versions = [_][]const u8{ "2025-11-25", "2025-06-18" };
const versions = [_][]const u8{modern_version} ++ legacy_versions;

const meta_version = "io.modelcontextprotocol/protocolVersion";
const meta_capabilities = "io.modelcontextprotocol/clientCapabilities";
const meta_server = "io.modelcontextprotocol/serverInfo";

/// JSON-RPC's error codes, and the protocol's own.
const Code = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    unsupported_version = -32022,
};

/// `mcp`: serves the commands with `.mcp` until standard input ends.
pub const command = commandWith(.{});

/// `mcp`, with `options`.
pub fn commandWith(comptime options: Options) Command {
    return spec.command(.{
        .name = "mcp",
        .summary = "Serve commands to a language model as MCP tools",
        .description =
        \\Speak the Model Context Protocol on standard input and output, offering some of the
        \\commands as tools. Not for typing at: configure an MCP client to start this command.
        ,
        .reads_stdin = true,
        .run = struct {
            fn run(ctx: *Context) !void {
                try serve(ctx, options);
            }
        }.run,
    });
}

/// Serves until standard input ends.
fn serve(ctx: *Context, options: Options) !void {
    const in = ctx.in orelse return ctx.fail("mcp needs standard input", .{});
    for (ctx.occurrences) |occurrence| {
        // The commands would get it on their command lines, where every process can read it.
        // Typed or read from `--<name>-file`, it is the same by now.
        const flag = occurrence.flag;
        if (flag.secret and occurrence.source == .argv) return ctx.fail(
            "mcp does not pass --{s} on, since it is a secret: set {s} instead",
            .{ flag.name, flag.env orelse "it in the environment or the configuration" },
        );
    }
    var problem: []const u8 = "";
    const tools = toolsOf(ctx.arena, ctx.path[0], ctx.occurrences, &problem) catch |err|
        switch (err) {
            error.BadTool => return ctx.fail("{s}", .{problem}),
            error.OutOfMemory => |e| return e,
        };
    var environ = try ctx.environ.clone(ctx.gpa);
    defer environ.deinit();
    try environ.put("NO_COLOR", "1");
    for ([_][]const u8{ "FORCE_COLOR", "CLICOLOR_FORCE" }) |name| _ = environ.swapRemove(name);
    var server: Server = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .out = ctx.out,
        .name = ctx.app_name,
        .version = ctx.version orelse "0.0.0",
        .options = options,
        .tools = tools,
        .environ = &environ,
        .executable = try std.process.executablePathAlloc(ctx.io, ctx.arena),
        .runner = runProcess,
    };
    const Session = struct { server: *Server, in: *Io.Reader };
    const session: Session = .{ .server = &server, .in = in };
    const signals: interrupt.Termination = .install();
    defer signals.uninstall();
    if (comptime !interrupt.Termination.catches) return server.run(in);
    // The signal ends the reading, as the end of standard input does, but at once.
    interrupt.runUntil(ctx.io, &session, struct {
        fn run(s: *const Session) anyerror!void {
            return s.server.run(s.in);
        }
    }.run, interrupt.Termination.received) catch |err| {
        if (err == error.Canceled and interrupt.Termination.received()) {
            return ctx.exit(interrupt.Termination.status());
        }
        return err;
    };
}

/// A command offered to the client.
const Tool = struct {
    name: []const u8,
    /// Root first.
    path: []const *const Command,
    /// What the server was started with for this command: `--profile=dev`.
    fixed: []const []const u8,
    /// The flags that are arguments.
    flags: []const *const Flag,

    fn leaf(tool: Tool) *const Command {
        return tool.path[tool.path.len - 1];
    }

    fn findFlag(tool: Tool, name: []const u8) ?*const Flag {
        for (tool.flags) |flag| if (std.mem.eql(u8, flag.name, name)) return flag;
        return null;
    }
};

/// The commands under `root` that opted in, depth first, in declaration order. Two arguments
/// or tools of one name, or a name clients would refuse, is `error.BadTool` with a
/// `problem`: dropping either silently would call the wrong thing.
fn toolsOf(
    arena: Allocator,
    root: *const Command,
    given: []const parse.Occurrence,
    problem: *[]const u8,
) error{ OutOfMemory, BadTool }![]const Tool {
    var list: std.ArrayList(Tool) = .empty;
    var path: [parse.max_depth]*const Command = undefined;
    path[0] = root;
    try collect(arena, &list, &path, 1, given, problem);
    for (list.items, 0..) |tool, i| {
        const clean = for (tool.name) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_-.", c) == null)
                break false;
        } else true;
        if (!clean or tool.name.len > 128) return bad(
            arena,
            problem,
            "mcp: \"{s}\" cannot name a tool: up to 128 letters, digits, '_', '-', and '.'",
            .{tool.name},
        );
        for (list.items[0..i]) |other| if (std.mem.eql(u8, other.name, tool.name)) return bad(
            arena,
            problem,
            "mcp: two commands would be the tool \"{s}\"",
            .{tool.name},
        );
        for (tool.leaf().args.positionals) |positional| {
            if (tool.findFlag(positional.name) != null) return bad(
                arena,
                problem,
                "mcp: \"{s}\" has a flag and a positional both named \"{s}\"",
                .{ tool.name, positional.name },
            );
        }
        if (takesPlainArgs(tool.leaf()) and tool.findFlag("args") != null) return bad(
            arena,
            problem,
            "mcp: \"{s}\" has a flag named \"args\", the name of its positionals",
            .{tool.name},
        );
    }
    return list.items;
}

fn bad(
    arena: Allocator,
    problem: *[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) error{ OutOfMemory, BadTool } {
    problem.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.BadTool;
}

fn collect(
    arena: Allocator,
    list: *std.ArrayList(Tool),
    path: *[parse.max_depth]*const Command,
    depth: usize,
    given: []const parse.Occurrence,
    problem: *[]const u8,
) error{ OutOfMemory, BadTool }!void {
    const current = path[0..depth];
    const cmd = current[depth - 1];
    if (offered(cmd)) {
        var name: std.ArrayList(u8) = .empty;
        for (current, 0..) |part, i| {
            if (i > 0) try name.append(arena, '_');
            try name.appendSlice(arena, part.name);
        }
        var fixed: std.ArrayList([]const u8) = .empty;
        var flags: std.ArrayList(*const Flag) = .empty;
        var it = parse.visible(current);
        while (it.next()) |flag| {
            if (json_zig.isShadowed(current, flag) or isBuiltin(flag)) continue;
            const before = fixed.items.len;
            for (given) |occurrence| {
                if (occurrence.flag != flag or occurrence.source != .argv) continue;
                try fixed.append(arena, if (flag.kind == .count)
                    try word(arena, flag, null)
                else
                    try word(arena, flag, occurrence.value));
            }
            if (fixed.items.len > before) continue;
            if (!flag.hidden and !flag.secret and flag.file_of == null) {
                try flags.append(arena, flag);
            }
        }
        try list.append(arena, .{
            .name = name.items,
            .path = try arena.dupe(*const Command, current),
            .fixed = fixed.items,
            .flags = flags.items,
        });
    }
    if (depth == path.len) return;
    for (cmd.subcommands) |*sub| {
        path[depth] = sub;
        try collect(arena, list, path, depth + 1, given, problem);
    }
}

/// Whether `cmd` opted in and can run unattended. `cli.command` refuses the combinations
/// below; this holds for a `Command` changed or written by hand.
fn offered(cmd: *const Command) bool {
    const tool = cmd.mcp orelse return false;
    if (cmd.run == null or cmd.reads_stdin or cmd.args.passthrough) return false;
    return tool.skip_confirmation or !asks(cmd);
}

/// Whether the command asks for confirmation: `.confirm`, a question or `true`.
fn asks(cmd: *const Command) bool {
    if (cmd.confirm != null) return true;
    for (cmd.flags) |flag| if (flag.help.ptr == Messages.english.yes_flag.ptr) return true;
    return false;
}

/// The flags the library adds that make no sense in a call. `--dry-run`, `--fields`, and
/// `--sort` do.
fn isBuiltin(flag: *const Flag) bool {
    const english = &Messages.english;
    for ([_][]const u8{
        english.yes_flag,
        english.output_flag,
        english.color_flag,
        english.verbose_flag,
        english.log_level_flag,
    }) |help| if (flag.help.ptr == help.ptr) return true;
    return false;
}

/// Whether the command takes words its spec does not name (`.args = .{ .max = 3 }`): they
/// are one argument, `args`.
fn takesPlainArgs(cmd: *const Command) bool {
    return cmd.args.positionals.len == 0 and cmd.args.max != 0;
}

/// `--name=value` as one word, or `--name`.
fn word(arena: Allocator, flag: *const Flag, value: ?[]const u8) Allocator.Error![]const u8 {
    const text = value orelse return std.fmt.allocPrint(arena, "--{s}", .{flag.name});
    return std.fmt.allocPrint(arena, "--{s}={s}", .{ flag.name, text });
}

// Arguments to words.

const ArgumentError = error{ OutOfMemory, BadArgument };

/// The words after the program's name that run `tool` with `arguments`. Only shapes are
/// checked here (a name the tool has, the JSON type its schema gives); values are the
/// command's to check, as when typed. On `error.BadArgument`, `problem` says what is wrong.
fn wordsOf(
    arena: Allocator,
    tool: Tool,
    arguments: std.json.ObjectMap,
    problem: *[]const u8,
) ArgumentError![]const []const u8 {
    const cmd = tool.leaf();
    var words: std.ArrayList([]const u8) = .empty;
    for (tool.path[1..]) |part| try words.append(arena, part.name);
    try words.appendSlice(arena, tool.fixed);
    if (asks(cmd)) try words.append(arena, "--yes");
    if (cmd.output) try words.append(arena, "--output=json");

    for (arguments.keys(), arguments.values()) |name, value| {
        if (tool.findFlag(name)) |flag| {
            try appendFlag(arena, &words, flag, value, problem);
        } else if (takesPlainArgs(cmd) and std.mem.eql(u8, name, "args")) {
            continue;
        } else for (cmd.args.positionals) |positional| {
            if (std.mem.eql(u8, positional.name, name)) break;
        } else return refuse(arena, problem, "\"{s}\" is not an argument of {s}", .{
            name, tool.name,
        });
    }

    const first = words.items.len;
    try words.append(arena, "--");
    if (takesPlainArgs(cmd)) {
        if (arguments.get("args")) |value| {
            try appendWords(arena, &words, "args", "string", value, problem);
        }
    }
    var skipped: ?[]const u8 = null;
    for (cmd.args.positionals) |positional| {
        const value = arguments.get(positional.name) orelse {
            // Words are positional: a later one would take the missing one's place.
            skipped = skipped orelse positional.name;
            continue;
        };
        if (skipped) |missing| return refuse(
            arena,
            problem,
            "\"{s}\" needs \"{s}\" to be given too",
            .{ positional.name, missing },
        );
        const kind = json_zig.valueType(positional.value_type);
        if (positional.repeatable) {
            try appendWords(arena, &words, positional.name, kind, value, problem);
        } else {
            const text = try scalar(arena, positional.name, kind, value, problem);
            try words.append(arena, text);
        }
    }
    if (words.items.len == first + 1) words.items.len = first;
    return words.items;
}

fn appendFlag(
    arena: Allocator,
    words: *std.ArrayList([]const u8),
    flag: *const Flag,
    value: Value,
    problem: *[]const u8,
) ArgumentError!void {
    const kind = json_zig.schemaType(flag);
    if (flag.kind == .count) {
        const text = try scalar(arena, flag.name, kind, value, problem);
        const n = std.fmt.parseInt(u8, text, 10) catch return refuse(
            arena,
            problem,
            "\"{s}\" must be from 0 to 255",
            .{flag.name},
        );
        for (0..n) |_| try words.append(arena, try word(arena, flag, null));
        return;
    }
    if (!flag.repeatable or flag.kind != .value) {
        const text = try scalar(arena, flag.name, kind, value, problem);
        return words.append(arena, try word(arena, flag, text));
    }
    const start = words.items.len;
    try appendWords(arena, words, flag.name, kind, value, problem);
    for (words.items[start..]) |*item| {
        if (flag.split) |separator| if (std.mem.indexOfScalar(u8, item.*, separator) != null) {
            return refuse(arena, problem, "\"{s}\": an element cannot contain '{c}'", .{
                flag.name, separator,
            });
        };
        item.* = try word(arena, flag, item.*);
    }
}

/// One word per element of the array `value`.
fn appendWords(
    arena: Allocator,
    words: *std.ArrayList([]const u8),
    name: []const u8,
    kind: []const u8,
    value: Value,
    problem: *[]const u8,
) ArgumentError!void {
    if (value != .array) return refuse(arena, problem, "\"{s}\" must be an array", .{name});
    for (value.array.items) |item| {
        try words.append(arena, try scalar(arena, name, kind, item, problem));
    }
}

/// `value`, of the JSON Schema type `kind`, as it is typed on a command line. Numbers are
/// parsed as `number_string`, so they pass exactly as the client wrote them.
fn scalar(
    arena: Allocator,
    name: []const u8,
    kind: []const u8,
    value: Value,
    problem: *[]const u8,
) ArgumentError![]const u8 {
    switch (value) {
        .bool => |b| if (std.mem.eql(u8, kind, "boolean")) return if (b) "true" else "false",
        .string => |text| if (std.mem.eql(u8, kind, "string")) {
            // An argument of a process ends at a NUL, so the rest would be lost.
            if (std.mem.indexOfScalar(u8, text, 0) == null) return text;
            return refuse(arena, problem, "\"{s}\" contains a NUL character", .{name});
        },
        .number_string => |text| {
            if (std.mem.eql(u8, kind, "number")) return text;
            if (std.mem.eql(u8, kind, "integer")) {
                if (std.mem.indexOfAny(u8, text, ".eE") == null) return text;
                // To JSON Schema 3.0 is an integer too.
                const number = std.fmt.parseFloat(f64, text) catch 0.5;
                if (@trunc(number) == number and @abs(number) < 1 << 53) {
                    const whole: i64 = @trunc(number);
                    return std.fmt.allocPrint(arena, "{d}", .{whole});
                }
            }
        },
        else => {},
    }
    return refuse(arena, problem, "\"{s}\" must be {s} {s}", .{
        name, if (kind[0] == 'i') "an" else "a", kind,
    });
}

fn refuse(
    arena: Allocator,
    problem: *[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) ArgumentError {
    problem.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.BadArgument;
}

// Tools as JSON.

fn writeTool(
    arena: Allocator,
    json: *Stringify,
    tool: Tool,
    environ: *const std.process.Environ.Map,
) Io.Writer.Error!void {
    const cmd = tool.leaf();
    const hints = cmd.mcp.?;
    try json.beginObject();
    try field(json, "name", tool.name);
    if (hints.title) |title| try field(json, "title", title);
    try json.objectField("description");
    var description: Io.Writer.Allocating = .init(arena);
    try writeDescription(&description.writer, cmd);
    try json.write(description.written());

    try json.objectField("inputSchema");
    try json.beginObject();
    try field(json, "type", "object");
    if (tool.flags.len > 0 or cmd.args.positionals.len > 0 or takesPlainArgs(cmd)) {
        try json.objectField("properties");
        try json.beginObject();
        for (cmd.args.positionals) |positional| {
            try json.objectField(positional.name);
            const kind = json_zig.valueType(positional.value_type);
            try json.beginObject();
            if (positional.help.len > 0) try field(json, "description", positional.help);
            if (positional.repeatable) try beginItems(json);
            try field(json, "type", kind);
            if (positional.choices.len > 0) try field(json, "enum", positional.choices);
            if (positional.repeatable) try json.endObject();
            try json.endObject();
        }
        if (takesPlainArgs(cmd)) {
            try json.objectField("args");
            try json.beginObject();
            if (cmd.args.usage.len > 0) try field(json, "description", cmd.args.usage);
            try beginItems(json);
            try field(json, "type", "string");
            try json.endObject();
            if (cmd.args.min > 0) try field(json, "minItems", cmd.args.min);
            if (cmd.args.max) |max| try field(json, "maxItems", max);
            try json.endObject();
        }
        for (tool.flags) |flag| {
            try json.objectField(flag.name);
            try writeFlag(arena, json, flag);
        }
        try json.endObject();
    }
    try json.objectField("required");
    try json.beginArray();
    for (cmd.args.positionals) |positional| if (positional.required) {
        try json.write(positional.name);
    };
    if (takesPlainArgs(cmd) and cmd.args.min > 0) try json.write("args");
    for (tool.flags) |flag| {
        const set = if (flag.env) |name| environ.contains(name) else false;
        if (flag.required and !set) try json.write(flag.name);
    }
    try json.endArray();
    try field(json, "additionalProperties", false);
    try json.endObject();

    try json.objectField("annotations");
    try json.beginObject();
    inline for (.{
        .{ "readOnlyHint", hints.read_only },
        .{ "destructiveHint", hints.destructive },
        .{ "idempotentHint", hints.idempotent },
        .{ "openWorldHint", hints.open_world },
    }) |hint| if (hint[1]) |value| try field(json, hint[0], value);
    try json.endObject();
    try json.endObject();
}

fn writeFlag(arena: Allocator, json: *Stringify, flag: *const Flag) Io.Writer.Error!void {
    const list = flag.repeatable and flag.kind == .value;
    const kind = json_zig.schemaType(flag);
    try json.beginObject();
    if (flag.deprecated) |notice| {
        try json.objectField("description");
        try json.print("\"{f}{s}Deprecated: {f}\"", .{
            escaped(flag.help), if (flag.help.len > 0) ". " else "", escaped(notice),
        });
        try field(json, "deprecated", true);
    } else if (flag.help.len > 0) try field(json, "description", flag.help);
    if (list) try beginItems(json);
    try field(json, "type", kind);
    if (flag.choices.len > 0) try field(json, "enum", flag.choices);
    if (flag.kind == .count) {
        try field(json, "minimum", 0);
    } else if (!std.mem.eql(u8, kind, "string")) {
        // A bound of a type written as a string (a duration) is not a number to compare it to.
        if (flag.minimum()) |bound| if (bound.number) |n| try field(json, "minimum", n);
        if (flag.maximum()) |bound| if (bound.number) |n| try field(json, "maximum", n);
    }
    if (list) try json.endObject();
    if (!list and flag.write_default != null) {
        var text: Io.Writer.Allocating = .init(arena);
        try flag.writeDefault(&text.writer);
        try writeDefault(json, kind, text.written());
    }
    try json.endObject();
}

/// A default as its JSON type; one that is not a value of it (a description) is left out.
fn writeDefault(json: *Stringify, kind: []const u8, text: []const u8) Io.Writer.Error!void {
    switch (kind[0]) {
        'i' => try field(json, "default", std.fmt.parseInt(i128, text, 10) catch return),
        'n' => {
            const number = std.fmt.parseFloat(f64, text) catch return;
            if (std.math.isFinite(number)) try field(json, "default", number);
        },
        'b' => try field(json, "default", Flag.parseBool(text) orelse return),
        else => try field(json, "default", text),
    }
}

/// Opens an array's schema and that of its items; the caller closes the items'.
fn beginItems(json: *Stringify) Io.Writer.Error!void {
    try field(json, "type", "array");
    try json.objectField("items");
    try json.beginObject();
}

/// What the command does, and what a schema cannot say: which flags exclude or need others.
fn writeDescription(w: *Io.Writer, cmd: *const Command) Io.Writer.Error!void {
    try w.writeAll(std.mem.trim(u8, cmd.about(), " \n"));
    if (cmd.deprecated) |notice| try w.print("\n\nDeprecated: {s}", .{notice});
    const groups = .{
        .{ "At most one of: ", cmd.constraints.exclusive },
        .{ "All or none of: ", cmd.constraints.together },
        .{ "At least one of: ", cmd.constraints.one_required },
    };
    inline for (groups) |group| for (group[1]) |names| {
        try w.writeAll("\n\n" ++ group[0]);
        for (names, 0..) |name, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(name);
        }
    };
}

fn field(json: *Stringify, name: []const u8, value: anytype) Io.Writer.Error!void {
    try json.objectField(name);
    try json.write(value);
}

fn escaped(text: []const u8) std.fmt.Alt([]const u8, writeEscaped) {
    return .{ .data = text };
}

fn writeEscaped(text: []const u8, w: *Io.Writer) Io.Writer.Error!void {
    try Stringify.encodeJsonStringChars(text, .{}, w);
}

// The server.

/// How a command ended.
const Outcome = struct {
    stdout: []const u8,
    stderr: []const u8,
    term: std.process.Child.Term,
};

/// Runs `words` to their end; memory is the call's. An error other than `Canceled` is told
/// to the model.
const Runner = *const fn (
    server: *Server,
    arena: Allocator,
    words: []const []const u8,
) anyerror!Outcome;

/// One `tools/call` on its way.
const Call = struct {
    /// Holds the message and all the call allocates, this struct too.
    arena: std.heap.ArenaAllocator,
    id: Value,
    modern: bool,
    /// The command has `.output`: standard output is JSON.
    structured: bool,
    words: []const []const u8,
    future: Io.Future(void) = undefined,
    /// Under `Server.mutex`: no answer may be sent anymore.
    canceled: bool = false,
    done: std.atomic.Value(bool) = .init(false),
};

const Server = struct {
    io: Io,
    gpa: Allocator,
    out: *Io.Writer,
    name: []const u8,
    version: []const u8,
    options: Options,
    tools: []const Tool,
    /// What the commands get.
    environ: *const std.process.Environ.Map,
    executable: []const u8,
    runner: Runner,

    /// Serializes answers, and an answer against its cancelation.
    mutex: Io.Mutex = .init,
    /// An answer could not be written: the client is gone.
    broken: bool = false,
    /// A client opened with `initialize`: requests without `_meta` are served.
    legacy: bool = false,
    /// The reading task's own.
    calls: std.ArrayList(*Call) = .empty,
    /// Calls whose commands have not ended, canceled ones included.
    active: std.atomic.Value(usize) = .init(0),
    /// Canceled calls being stopped, which can take two seconds; the reader does not wait.
    stopping: Io.Group = .init,

    fn run(server: *Server, in: *Io.Reader) !void {
        const io = server.io;
        defer {
            server.reap();
            while (server.calls.pop()) |call| server.stop(call);
            server.calls.deinit(server.gpa);
            server.stopping.await(io) catch {};
        }
        var line: Io.Writer.Allocating = .init(server.gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            const limit: Io.Limit = .limited(max_message);
            const fits = if (in.streamDelimiterLimit(&line.writer, '\n', limit)) |_|
                true
            else |err| switch (err) {
                error.StreamTooLong => false,
                error.WriteFailed => return error.OutOfMemory,
                // Interrupted (`App.cancel_on_interrupt`), or as good as the end.
                error.ReadFailed => return,
            };
            if (!fits) {
                _ = in.discardDelimiterLimit('\n', .unlimited) catch return;
                try server.fail(null, .invalid_request, "Message too long", .{});
            }
            const ended = if (in.takeByte()) |_| false else |_| true;
            const message = std.mem.trim(u8, line.written(), " \t\r");
            if (fits and message.len > 0) try server.receive(message);
            if (ended) return server.settle();
            if (server.isBroken()) return error.WriteFailed;
        }
    }

    /// Lets the calls still running finish, for `end_grace` at most.
    fn settle(server: *Server) void {
        const step: Io.Duration = .fromMilliseconds(5);
        var waited: Io.Duration = .zero;
        while (waited.nanoseconds < end_grace.nanoseconds) {
            server.reap();
            if (server.calls.items.len == 0) return;
            server.io.sleep(step, .awake) catch return;
            waited.nanoseconds += step.nanoseconds;
        }
    }

    fn isBroken(server: *Server) bool {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return server.broken;
    }

    /// Frees the calls that were answered.
    fn reap(server: *Server) void {
        var i: usize = 0;
        while (i < server.calls.items.len) {
            const call = server.calls.items[i];
            if (!call.done.load(.acquire)) {
                i += 1;
                continue;
            }
            call.future.await(server.io);
            _ = server.calls.swapRemove(i);
            free(call);
        }
    }

    fn free(call: *Call) void {
        var arena = call.arena;
        arena.deinit();
    }

    /// Stops a call taken out of `calls` and frees it, once nothing more can be sent for it.
    fn stop(server: *Server, call: *Call) void {
        server.mutex.lockUncancelable(server.io);
        call.canceled = true;
        server.mutex.unlock(server.io);
        server.stopping.concurrent(server.io, finishStop, .{ server.io, call }) catch
            finishStop(server.io, call);
    }

    fn finishStop(io: Io, call: *Call) void {
        call.future.cancel(io);
        free(call);
    }

    /// Handles one message.
    fn receive(server: *Server, bytes: []const u8) !void {
        server.reap();
        var arena_state: std.heap.ArenaAllocator = .init(server.gpa);
        var kept = false;
        defer if (!kept) arena_state.deinit();
        const arena = arena_state.allocator();
        const message = std.json.parseFromSliceLeaky(Value, arena, bytes, .{
            .parse_numbers = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return server.fail(null, .parse_error, "Parse error", .{}),
        };
        // An array was a batch until revision 2025-06-18.
        if (message != .object) {
            return server.fail(null, .invalid_request, "A message must be an object", .{});
        }
        const id = message.object.get("id");
        if (id) |value| if (!isId(value)) return server.fail(
            null,
            .invalid_request,
            "A request's id must be a string or an integer",
            .{},
        );
        const method = message.object.get("method") orelse {
            // An answer, to a request this server never sent.
            if (message.object.contains("result") or message.object.contains("error")) return;
            return server.fail(id, .invalid_request, "A request needs a method", .{});
        };
        const version = message.object.get("jsonrpc") orelse .null;
        if (method != .string or version != .string or !std.mem.eql(u8, version.string, "2.0")) {
            return server.fail(id, .invalid_request, "Not a JSON-RPC 2.0 message", .{});
        }
        const params: std.json.ObjectMap = switch (message.object.get("params") orelse
            Value{ .object = .empty }) {
            .object => |object| object,
            else => {
                if (id == null) return;
                return server.fail(id, .invalid_params, "params must be an object", .{});
            },
        };
        if (id) |value| {
            kept = try server.request(&arena_state, value, method.string, params);
        } else if (std.mem.eql(u8, method.string, "notifications/cancelled")) {
            const target = params.get("requestId") orelse return;
            for (server.calls.items, 0..) |call, i| {
                if (!sameId(call.id, target)) continue;
                _ = server.calls.swapRemove(i);
                return server.stop(call);
            }
        }
    }

    /// Answers a request, now or, for a call, when it ends. Returns whether the arena now
    /// belongs to a call.
    fn request(
        server: *Server,
        arena_state: *std.heap.ArenaAllocator,
        id: Value,
        method: []const u8,
        params: std.json.ObjectMap,
    ) !bool {
        const arena = arena_state.allocator();
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        if (is(method, "initialize")) {
            const asked = params.get("protocolVersion") orelse .null;
            if (asked != .string) {
                try server.fail(id, .invalid_params, "protocolVersion must be a string", .{});
                return false;
            }
            const agreed = for (legacy_versions) |known| {
                if (is(known, asked.string)) break known;
            } else legacy_versions[0];
            server.legacy = true;
            try server.answer(arena, id, .{ .initialize = agreed }, false);
            return false;
        }
        const modern = switch (try server.era(id, params)) {
            .modern => true,
            .legacy => false,
            .refused => return false,
        };
        if (is(method, "tools/list")) {
            // Everything fits one page, so no cursor was ever given out.
            if (params.contains("cursor")) {
                try server.fail(id, .invalid_params, "Unknown cursor", .{});
            } else try server.answer(arena, id, .tools, modern);
        } else if (is(method, "tools/call")) {
            return server.start(arena_state, id, params, modern);
        } else if (modern and is(method, "server/discover")) {
            try server.answer(arena, id, .discover, true);
        } else if (!modern and is(method, "ping")) {
            try server.answer(arena, id, .pong, false);
        } else try server.fail(id, .method_not_found, "Method not found: {s}", .{method});
        return false;
    }

    /// Which rules a request is under: those of the revision its `_meta` names, or, without
    /// one, those agreed on by `initialize`.
    fn era(
        server: *Server,
        id: Value,
        params: std.json.ObjectMap,
    ) !enum { modern, legacy, refused } {
        const meta: std.json.ObjectMap = switch (params.get("_meta") orelse .null) {
            .object => |object| object,
            else => .empty,
        };
        const asked = meta.get(meta_version) orelse {
            if (server.legacy) return .legacy;
            try server.fail(id, .invalid_params, "_meta needs " ++ meta_version ++
                " (or start with initialize)", .{});
            return .refused;
        };
        if (asked != .string) {
            try server.fail(id, .invalid_params, meta_version ++ " must be a string", .{});
            return .refused;
        }
        if (!std.mem.eql(u8, asked.string, modern_version)) {
            try server.unsupported(id, asked.string);
            return .refused;
        }
        if ((meta.get(meta_capabilities) orelse .null) != .object) {
            try server.fail(id, .invalid_params, "_meta needs " ++ meta_capabilities ++
                ", an object", .{});
            return .refused;
        }
        return .modern;
    }

    /// `tools/call`: runs the command. Returns whether it did, the call then owning the
    /// arena.
    fn start(
        server: *Server,
        arena_state: *std.heap.ArenaAllocator,
        id: Value,
        params: std.json.ObjectMap,
        modern: bool,
    ) !bool {
        const arena = arena_state.allocator();
        const name = params.get("name") orelse .null;
        if (name != .string) {
            try server.fail(id, .invalid_params, "name must be a string", .{});
            return false;
        }
        const arguments = params.get("arguments") orelse Value{ .object = .empty };
        if (arguments != .object) {
            try server.fail(id, .invalid_params, "arguments must be an object", .{});
            return false;
        }
        const tool = for (server.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name.string)) break tool;
        } else {
            try server.fail(id, .invalid_params, "Unknown tool: {s}", .{name.string});
            return false;
        };
        for (server.calls.items) |running| if (sameId(running.id, id)) {
            try server.fail(id, .invalid_request, "A request with this id is running", .{});
            return false;
        };
        var problem: []const u8 = "";
        const words = wordsOf(arena, tool, arguments.object, &problem) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.BadArgument => {
                try server.answer(arena, id, .{ .refused = problem }, modern);
                return false;
            },
        };
        const busy = "too many calls are running; try again when one has ended";
        if (server.active.load(.acquire) >= server.options.max_calls) {
            try server.answer(arena, id, .{ .refused = busy }, modern);
            return false;
        }
        try server.calls.ensureUnusedCapacity(server.gpa, 1);
        const started = try arena.create(Call);
        started.* = .{
            .arena = undefined,
            .id = id,
            .modern = modern,
            .structured = tool.leaf().output,
            .words = words,
        };
        // Taken last: the arena must not grow behind the copy.
        started.arena = arena_state.*;
        _ = server.active.fetchAdd(1, .acq_rel);
        started.future = server.io.concurrent(perform, .{ server, started }) catch {
            _ = server.active.fetchSub(1, .acq_rel);
            try server.answer(arena, id, .{ .refused = busy }, modern);
            return false;
        };
        server.calls.appendAssumeCapacity(started);
        return true;
    }

    /// Runs a call's command and answers; a task of its own.
    fn perform(server: *Server, started: *Call) void {
        defer started.done.store(true, .release);
        defer _ = server.active.fetchSub(1, .acq_rel);
        const arena = started.arena.allocator();
        const outcome = server.runner(server, arena, started.words) catch |err| {
            const text = switch (err) {
                // Nothing may be sent for a canceled call, and no other wait succeeds now.
                error.Canceled => return,
                error.StreamTooLong => std.fmt.allocPrint(
                    arena,
                    "the command was stopped: it wrote more than {d} bytes; ask for less",
                    .{server.options.max_output},
                ) catch "the command was stopped: it wrote too much",
                error.Timeout => std.fmt.allocPrint(
                    arena,
                    "the command was stopped: it ran longer than {f}",
                    .{server.options.timeout.?},
                ) catch "the command was stopped: it ran too long",
                else => std.fmt.allocPrint(arena, "the command could not run: {t}", .{err}) catch
                    "the command could not run",
            };
            return server.answerCall(arena, started, .{ .refused = text });
        };
        server.answerCall(arena, started, .{ .ran = .{
            .outcome = outcome,
            .structured = started.structured,
        } });
    }

    fn answerCall(server: *Server, arena: Allocator, started: *Call, result: Result) void {
        const line = resultLine(server, arena, started.id, result, started.modern);
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        if (started.canceled) return;
        // Out of memory: better to end the server than to leave the client waiting.
        server.send(line catch {
            server.broken = true;
            return;
        });
    }

    /// Writes one whole message; the caller holds `mutex`.
    fn send(server: *Server, line: []const u8) void {
        assert(std.mem.indexOfScalar(u8, line, '\n') == line.len - 1);
        if (server.broken) return;
        server.out.writeAll(line) catch {
            server.broken = true;
            return;
        };
        server.out.flush() catch {
            server.broken = true;
        };
    }

    fn sendNow(server: *Server, line: []const u8) void {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        server.send(line);
    }

    fn answer(server: *Server, arena: Allocator, id: Value, result: Result, modern: bool) !void {
        server.sendNow(try resultLine(server, arena, id, result, modern));
    }

    /// Answers with a JSON-RPC error; `id` is null when it could not be read.
    fn fail(
        server: *Server,
        id: ?Value,
        code: Code,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        try server.sendError(id, code, fmt, args, null);
    }

    fn unsupported(server: *Server, id: Value, asked: []const u8) !void {
        try server.sendError(id, .unsupported_version, "Unsupported protocol version", .{}, asked);
    }

    fn sendError(
        server: *Server,
        id: ?Value,
        code: Code,
        comptime fmt: []const u8,
        args: anytype,
        asked: ?[]const u8,
    ) !void {
        var line: Io.Writer.Allocating = .init(server.gpa);
        defer line.deinit();
        const message = try std.fmt.allocPrint(server.gpa, fmt, args);
        defer server.gpa.free(message);
        writeError(&line.writer, id, code, message, asked) catch return error.OutOfMemory;
        server.sendNow(line.written());
    }
};

fn writeError(
    w: *Io.Writer,
    id: ?Value,
    code: Code,
    message: []const u8,
    asked: ?[]const u8,
) Io.Writer.Error!void {
    var json: Stringify = .{ .writer = w };
    try json.beginObject();
    try field(&json, "jsonrpc", "2.0");
    if (id) |value| try field(&json, "id", value);
    try json.objectField("error");
    try json.beginObject();
    try field(&json, "code", @backingInt(code));
    try field(&json, "message", message);
    if (asked) |requested| {
        try field(&json, "data", .{ .supported = versions, .requested = requested });
    }
    try json.endObject();
    try json.endObject();
    try w.writeByte('\n');
}

/// What a request is answered with.
const Result = union(enum) {
    /// The revision agreed on.
    initialize: []const u8,
    discover,
    pong,
    tools,
    /// The call did not run, or did not end: why, for the model to read.
    refused: []const u8,
    ran: struct { outcome: Outcome, structured: bool },
};

/// The whole line answering `id`.
fn resultLine(
    server: *const Server,
    arena: Allocator,
    id: Value,
    result: Result,
    modern: bool,
) Allocator.Error![]const u8 {
    var line: Io.Writer.Allocating = .init(arena);
    writeResult(server, arena, &line.writer, id, result, modern) catch return error.OutOfMemory;
    return line.written();
}

fn writeResult(
    server: *const Server,
    arena: Allocator,
    w: *Io.Writer,
    id: Value,
    result: Result,
    modern: bool,
) Io.Writer.Error!void {
    var json: Stringify = .{ .writer = w };
    const info = .{ .name = server.name, .version = server.version };
    try json.beginObject();
    try field(&json, "jsonrpc", "2.0");
    try field(&json, "id", id);
    try json.objectField("result");
    try json.beginObject();
    if (modern) try field(&json, "resultType", "complete");
    switch (result) {
        .pong => {},
        .initialize, .discover => {
            if (result == .initialize) {
                try field(&json, "protocolVersion", result.initialize);
                try field(&json, "serverInfo", info);
            } else try field(&json, "supportedVersions", versions);
            try json.objectField("capabilities");
            try json.beginObject();
            try json.objectField("tools");
            try json.beginObject();
            try json.endObject();
            try json.endObject();
            if (server.options.instructions) |text| try field(&json, "instructions", text);
        },
        .tools => {
            try json.objectField("tools");
            try json.beginArray();
            for (server.tools) |tool| try writeTool(arena, &json, tool, server.environ);
            try json.endArray();
        },
        .refused => |text| {
            try json.objectField("content");
            try json.beginArray();
            try writeText(arena, &json, text);
            try json.endArray();
            try field(&json, "isError", true);
        },
        .ran => |ran| try writeOutcome(arena, &json, ran.outcome, ran.structured, modern),
    }
    if (modern) {
        // The tools are fixed while the server runs, and may depend on its environment.
        if (result == .discover or result == .tools) {
            try field(&json, "ttlMs", 3_600_000);
            try field(&json, "cacheScope", "private");
        }
        try json.objectField("_meta");
        try json.beginObject();
        try field(&json, meta_server, info);
        try json.endObject();
    }
    try json.endObject();
    try json.endObject();
    try w.writeByte('\n');
}

fn writeOutcome(
    arena: Allocator,
    json: *Stringify,
    outcome: Outcome,
    structured: bool,
    modern: bool,
) Io.Writer.Error!void {
    const failure: ?[]const u8 = switch (outcome.term) {
        .exited => |code| if (code == 0) null else std.fmt.allocPrint(
            arena,
            "(exit status {d})",
            .{code},
        ) catch return error.WriteFailed,
        else => "(ended by a signal)",
    };
    try json.objectField("content");
    try json.beginArray();
    try writeText(arena, json, outcome.stdout);
    if (outcome.stderr.len > 0) try writeText(arena, json, outcome.stderr);
    if (failure) |text| try writeText(arena, json, text);
    try json.endArray();
    if (structured) structured: {
        const value = std.json.parseFromSliceLeaky(Value, arena, outcome.stdout, .{
            .parse_numbers = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
            // A failure before anything was rendered, or a handler that printed besides.
            else => break :structured,
        };
        // Before 2026-07-28 it had to be an object.
        if (modern or value == .object) try field(json, "structuredContent", value);
    }
    try field(json, "isError", failure != null);
}

/// A text block: `text` without escape sequences, and with U+FFFD for what is not UTF-8.
fn writeText(arena: Allocator, json: *Stringify, text: []const u8) Io.Writer.Error!void {
    var plain: Io.Writer.Allocating = .init(arena);
    try ansi.strip(&plain.writer, text);
    var valid: Io.Writer.Allocating = .init(arena);
    try valid.writer.print("{f}", .{std.unicode.fmtUtf8(plain.written())});
    try json.beginObject();
    try field(json, "type", "text");
    try field(json, "text", valid.written());
    try json.endObject();
}

/// Whether `value` can be a request's id: a string or an integer.
fn isId(value: Value) bool {
    return switch (value) {
        .string => true,
        .number_string => |text| std.mem.indexOfAny(u8, text, ".eE") == null,
        else => false,
    };
}

fn sameId(a: Value, b: Value) bool {
    if (a == .string and b == .string) return std.mem.eql(u8, a.string, b.string);
    if (a != .number_string or b != .number_string) return false;
    return std.mem.eql(u8, a.number_string, b.number_string);
}

/// Runs the app again, as `<executable> <words>`.
fn runProcess(server: *Server, arena: Allocator, words: []const []const u8) anyerror!Outcome {
    // `check` compiles the library for WASI, which has no processes.
    if (comptime builtin.os.tag == .wasi) return error.Unsupported;
    const io = server.io;
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{server.executable}, words });
    var tree: proctree.Tree = try .spawn(io, .{
        .argv = argv,
        .environ_map = server.environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    }, .tree);
    tree.endWithParent();
    // Apart from the child, whose `wait` closes what it still has.
    var pipes = [_]Pipe{
        .{ .file = tree.child.stdout.? },
        .{ .file = tree.child.stderr.? },
    };
    defer for (&pipes) |*pipe| {
        pipe.file.close(io);
        pipe.text.deinit(server.gpa);
    };
    tree.child.stdout = null;
    tree.child.stderr = null;
    errdefer tree.stopWithin(
        io,
        if (interrupt.Termination.received()) signal_grace else proctree.grace,
    );

    const Race = union(enum) {
        ended: std.process.Child.WaitError!std.process.Child.Term,
        read: anyerror!void,
        late: Io.Cancelable!void,
        timed_out: Io.Cancelable!void,
    };
    var slots: [5]Race = undefined;
    var race: Io.Select(Race) = .init(io, &slots);
    defer race.cancelDiscard();
    try race.concurrent(.ended, proctree.Tree.wait, .{ &tree, io });
    // A task per pipe: `Io.File.MultiReader` reads both in one, but on Windows (Zig 0.17.0)
    // stopping it waits for a byte from a pipe that may never have one.
    for (&pipes) |*pipe| try race.concurrent(.read, Pipe.read, .{ pipe, server });
    if (server.options.timeout) |timeout| {
        try race.concurrent(.timed_out, Io.sleep, .{ io, timeout, .awake });
    }
    var term: ?std.process.Child.Term = null;
    var open: usize = pipes.len;
    while (term == null or open > 0) switch (try race.await()) {
        .ended => |result| {
            term = try result;
            // What it left in the background may hold the pipes for as long as it likes.
            try race.concurrent(.late, Io.sleep, .{ io, pipe_grace, .awake });
        },
        .read => |result| {
            try result;
            open -= 1;
        },
        .late => |result| {
            try result;
            break;
        },
        // Once the command has ended, `late` bounds the rest.
        .timed_out => |result| {
            try result;
            if (term == null) return error.Timeout;
        },
    };
    race.cancelDiscard();
    return .{
        .stdout = try arena.dupe(u8, pipes[0].text.items),
        .stderr = try arena.dupe(u8, pipes[1].text.items),
        .term = term.?,
    };
}

/// One of a command's output streams, and what came from it.
const Pipe = struct {
    file: Io.File,
    text: std.ArrayList(u8) = .empty,

    /// Reads to the end.
    fn read(pipe: *Pipe, server: *Server) anyerror!void {
        while (true) {
            try pipe.text.ensureUnusedCapacity(server.gpa, 4096);
            const room = pipe.text.unusedCapacitySlice();
            const n = pipe.file.readStreaming(server.io, &.{room}) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            pipe.text.items.len += n;
            if (pipe.text.items.len > server.options.max_output) return error.StreamTooLong;
        }
    }
};

const testing = std.testing;
const sets = @import("sets.zig");
const field_ = @import("field");
const App = @import("App.zig");
const cli_testing = @import("testing.zig");

const test_support = struct {
    fn noop(_: *Context) !void {}

    const Global = struct { profile: []const u8 = "main", token: ?[]const u8 = null };
    const global_flags = sets.flags(
        Global,
        field_.Set(.{field_.Spec(Global){ .fields = .{
            .profile = .{ .help = "Settings to use" },
            .token = .{ .secret = true },
        } }}),
        .{ .fields = .{ .token = .{ .from_file = true } } },
    );
    const SetFlags = struct {
        count: ?u8 = null,
        mode: enum { merge, replace } = .merge,
        tag: []const []const u8 = &.{},
        ratio: f32 = 0.5,
        force: bool = false,
        loud: u8 = 0,
        owner: []const u8,
        inner: bool = false,
    };
    const set_flags = sets.flags(SetFlags, field_.Set(.{field_.Spec(SetFlags){ .fields = .{
        .count = .{ .help = "How many", .checks = &.{ .min(1), .max(9) } },
        .tag = .{ .deprecated = "say \"label\"" },
    } }}), .{ .fields = .{
        .tag = .{ .split = ',' },
        .loud = .{ .count = true },
        .owner = .{ .env = "APP_OWNER" },
        .inner = .{ .hidden = true },
    }, .exclusive = &.{&.{ .force, .ratio }} });
    const SetArgs = struct { key: []const u8, more: []const []const u8 = &.{} };

    const root = spec.command(.{
        .name = "app",
        .persistent_flags = global_flags,
        .subcommands = .{
            spec.command(.{
                .name = "set",
                .summary = "Set a value",
                .flags = set_flags,
                .args = SetArgs,
                .mcp = .{ .title = "Set", .destructive = false },
                .run = noop,
            }),
            spec.command(.{
                .name = "db",
                .subcommands = .{
                    spec.command(.{
                        .name = "list",
                        .summary = "List",
                        .output = true,
                        .mcp = .{ .read_only = true },
                        .run = noop,
                    }),
                    spec.command(.{
                        .name = "drop",
                        .summary = "Drop",
                        .confirm = "Drop it?",
                        .args = .{ .min = 1, .max = 2, .usage = "<table>..." },
                        .mcp = .{ .skip_confirmation = true },
                        .run = noop,
                    }),
                    // Not offered: it says nothing of `.mcp`.
                    spec.command(.{ .name = "wipe", .run = noop }),
                },
            }),
            command,
        },
    });

    fn tools(arena: Allocator, given: []const parse.Occurrence) ![]const Tool {
        var problem: []const u8 = "";
        return toolsOf(arena, &root, given, &problem);
    }

    /// Stands in for the process: writes the words, one to a line, as the command would
    /// write its output.
    fn echo(_: *Server, arena: Allocator, words: []const []const u8) anyerror!Outcome {
        const status: u8 = if (std.mem.eql(u8, words[words.len - 1], "fail")) 2 else 0;
        return .{
            .stdout = if (std.mem.eql(u8, words[1], "list"))
                "{\"rows\": [1, 2.50]}\n"
            else
                try std.mem.join(arena, "\n", words),
            .stderr = if (status == 2) "\x1b[31mapp: no\x1b[0m \xff\n" else "",
            .term = .{ .exited = status },
        };
    }

    /// Serves `messages` one after the other, each after the answer to the one before.
    fn session(arena: Allocator, messages: []const []const u8) ![]const Value {
        var out: Io.Writer.Allocating = .init(arena);
        var environ: std.process.Environ.Map = .init(arena);
        try environ.put("APP_OWNER", "ann");
        var server: Server = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .out = &out.writer,
            .name = "app",
            .version = "1.2.3",
            .options = .{ .instructions = "Set, then list." },
            .tools = try tools(arena, &.{}),
            .environ = &environ,
            .executable = "app",
            .runner = echo,
        };
        defer server.calls.deinit(testing.allocator);
        for (messages) |message| {
            try server.receive(message);
            for (server.calls.items) |started| started.future.await(testing.io);
        }
        server.reap();
        var answers: std.ArrayList(Value) = .empty;
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        while (lines.next()) |line| try answers.append(
            arena,
            try std.json.parseFromSliceLeaky(Value, arena, line, .{}),
        );
        return answers.items;
    }

    fn expectJson(arena: Allocator, want: []const u8, got: Value) !void {
        // Through the parser and back, so that the literal can be laid out for reading.
        const value = try std.json.parseFromSliceLeaky(Value, arena, want, .{});
        try testing.expectEqualStrings(
            try Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_1 }),
            try Stringify.valueAlloc(arena, got, .{ .whitespace = .indent_1 }),
        );
    }

    /// Runs `messages` and compares the answers, a JSON array.
    fn expectSession(messages: []const []const u8, want: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var array: std.json.Array = .init(arena);
        try array.appendSlice(try session(arena, messages));
        try expectJson(arena, want, .{ .array = array });
    }

    const meta =
        \\"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        \\ "io.modelcontextprotocol/clientInfo": {"name": "ExampleClient", "version": "1.0.0"},
        \\ "io.modelcontextprotocol/clientCapabilities": {}}
    ;
    const server_meta =
        \\"_meta": {"io.modelcontextprotocol/serverInfo": {"name": "app", "version": "1.2.3"}}
    ;
};
const expectSession = test_support.expectSession;

test "revision 2026-07-28: discovery, versions, and what a request must carry" {
    const meta = test_support.meta;
    // The first three as the specification's examples have them.
    try expectSession(&.{
        \\{"jsonrpc": "2.0", "id": "discover-1", "method": "server/discover", "params": {
        ++ meta ++ "}}",
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{
        \\ "io.modelcontextprotocol/protocolVersion":"1900-01-01",
        \\ "io.modelcontextprotocol/clientCapabilities":{}}}}
        ,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"invalid_tool_name",
        ++ meta ++ "}}",
        // The version is there, the capabilities are not.
        \\{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{"_meta":{
        \\ "io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
        ,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/list"}
        ,
        // Gone since this revision.
        \\{"jsonrpc":"2.0","id":6,"method":"ping","params":{
        ++ meta ++ "}}",
        \\{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{"cursor":"x",
        ++ meta ++ "}}",
    },
        \\[{"jsonrpc": "2.0", "id": "discover-1", "result": {
        \\  "resultType": "complete",
        \\  "supportedVersions": ["2026-07-28", "2025-11-25", "2025-06-18"],
        \\  "capabilities": {"tools": {}},
        \\  "instructions": "Set, then list.",
        \\  "ttlMs": 3600000,
        \\  "cacheScope": "private",
    ++ test_support.server_meta ++
        \\}},
        \\{"jsonrpc": "2.0", "id": 1, "error": {
        \\  "code": -32022, "message": "Unsupported protocol version", "data": {
        \\    "supported": ["2026-07-28", "2025-11-25", "2025-06-18"],
        \\    "requested": "1900-01-01"}}},
        \\{"jsonrpc": "2.0", "id": 3, "error": {
        \\  "code": -32602, "message": "Unknown tool: invalid_tool_name"}},
        \\{"jsonrpc": "2.0", "id": 4, "error": {"code": -32602, "message":
        \\  "_meta needs io.modelcontextprotocol/clientCapabilities, an object"}},
        \\{"jsonrpc": "2.0", "id": 5, "error": {"code": -32602, "message":
        \\  "_meta needs io.modelcontextprotocol/protocolVersion (or start with initialize)"}},
        \\{"jsonrpc": "2.0", "id": 6, "error": {
        \\  "code": -32601, "message": "Method not found: ping"}},
        \\{"jsonrpc": "2.0", "id": 7, "error": {"code": -32602, "message": "Unknown cursor"}}]
    );
}

test "revisions opened by initialize" {
    try expectSession(&.{
        \\{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18",
        \\ "capabilities":{},"clientInfo":{"name":"ExampleClient","version":"1.0.0"}}}
        ,
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        ,
        \\{"jsonrpc":"2.0","id":"123","method":"ping"}
        ,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call",
        \\ "params":{"name":"app_db_list","arguments":{}}}
        ,
        // One this server does not know gets the newest it does.
        \\{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}
        ,
        \\{"jsonrpc":"2.0","id":4,"method":"initialize"}
        ,
    },
        \\[{"jsonrpc": "2.0", "id": 0, "result": {
        \\  "protocolVersion": "2025-06-18",
        \\  "serverInfo": {"name": "app", "version": "1.2.3"},
        \\  "capabilities": {"tools": {}},
        \\  "instructions": "Set, then list."}},
        \\{"jsonrpc": "2.0", "id": "123", "result": {}},
        \\{"jsonrpc": "2.0", "id": 2, "result": {
        \\  "content": [{"type": "text", "text": "{\"rows\": [1, 2.50]}\n"}],
        \\  "structuredContent": {"rows": [1, 2.50]},
        \\  "isError": false}},
        \\{"jsonrpc": "2.0", "id": 3, "result": {
        \\  "protocolVersion": "2025-11-25",
        \\  "serverInfo": {"name": "app", "version": "1.2.3"},
        \\  "capabilities": {"tools": {}},
        \\  "instructions": "Set, then list."}},
        \\{"jsonrpc": "2.0", "id": 4, "error": {
        \\  "code": -32602, "message": "protocolVersion must be a string"}}]
    );
}

test "tools/list: only commands that opted in, secrets and hidden flags left out" {
    try expectSession(&.{
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{
        ++ test_support.meta ++ "}}",
    },
        \\[{"jsonrpc": "2.0", "id": 1, "result": {"resultType": "complete", "tools": [
        \\ {"name": "app_set", "title": "Set",
        \\  "description": "Set a value\n\nAt most one of: force, ratio",
        \\  "inputSchema": {"type": "object", "properties": {
        \\    "key": {"type": "string"},
        \\    "more": {"type": "array", "items": {"type": "string"}},
        \\    "count": {"description": "How many", "type": "integer", "minimum": 1, "maximum": 9},
        \\    "mode": {"type": "string", "enum": ["merge", "replace"], "default": "merge"},
        \\    "tag": {"description": "Deprecated: say \"label\"", "deprecated": true,
        \\      "type": "array", "items": {"type": "string"}},
        \\    "ratio": {"type": "number", "default": 0.5},
        \\    "force": {"type": "boolean"},
        \\    "loud": {"type": "integer", "minimum": 0},
        \\    "owner": {"type": "string"},
        \\    "profile": {"description": "Settings to use", "type": "string", "default": "main"}},
        \\    "required": ["key"], "additionalProperties": false},
        \\  "annotations": {"destructiveHint": false}},
        \\ {"name": "app_db_list", "description": "List",
        \\  "inputSchema": {"type": "object", "properties": {
        \\    "profile": {"description": "Settings to use", "type": "string", "default": "main"}},
        \\    "required": [], "additionalProperties": false},
        \\  "annotations": {"readOnlyHint": true}},
        \\ {"name": "app_db_drop", "description": "Drop",
        \\  "inputSchema": {"type": "object", "properties": {
        \\    "args": {"description": "<table>...", "type": "array", "items": {"type": "string"},
        \\      "minItems": 1, "maxItems": 2},
        \\    "profile": {"description": "Settings to use", "type": "string", "default": "main"}},
        \\    "required": ["args"], "additionalProperties": false},
        \\  "annotations": {}}],
        \\ "ttlMs": 3600000, "cacheScope": "private",
    ++ test_support.server_meta ++ "}}]");
}

test "tools/call: results, failures, and arguments refused" {
    const meta = test_support.meta;
    const call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{" ++ meta;
    try expectSession(&.{
        call ++ ",\"name\":\"app_db_list\"}}",
        call ++ ",\"name\":\"app_db_drop\",\"arguments\":{\"args\":[\"fail\"]}}}",
        call ++ ",\"name\":\"app_db_list\",\"arguments\":{\"token\":\"x\"}}}",
        call ++ ",\"name\":\"app_db_list\",\"arguments\":[]}}",
        call ++ ",\"arguments\":{}}}",
        call ++ ",\"name\":\"app_db_wipe\"}}",
        call ++ ",\"name\":\"app_mcp\"}}",
    },
        \\[{"jsonrpc": "2.0", "id": 1, "result": {"resultType": "complete",
        \\  "content": [{"type": "text", "text": "{\"rows\": [1, 2.50]}\n"}],
        \\  "structuredContent": {"rows": [1, 2.50]}, "isError": false,
    ++ test_support.server_meta ++
        \\}},
        \\{"jsonrpc": "2.0", "id": 1, "result": {"resultType": "complete",
        \\  "content": [{"type": "text", "text": "db\ndrop\n--yes\n--\nfail"},
        \\    {"type": "text", "text": "app: no \ufffd\n"},
        \\    {"type": "text", "text": "(exit status 2)"}],
        \\  "isError": true,
    ++ test_support.server_meta ++
        \\}},
        \\{"jsonrpc": "2.0", "id": 1, "result": {"resultType": "complete",
        \\  "content": [{"type": "text",
        \\    "text": "\"token\" is not an argument of app_db_list"}], "isError": true,
    ++ test_support.server_meta ++
        \\}},
        \\{"jsonrpc": "2.0", "id": 1, "error": {
        \\  "code": -32602, "message": "arguments must be an object"}},
        \\{"jsonrpc": "2.0", "id": 1, "error": {
        \\  "code": -32602, "message": "name must be a string"}},
        \\{"jsonrpc": "2.0", "id": 1, "error": {
        \\  "code": -32602, "message": "Unknown tool: app_db_wipe"}},
        \\{"jsonrpc": "2.0", "id": 1, "error": {
        \\  "code": -32602, "message": "Unknown tool: app_mcp"}}]
    );
}

test "malformed messages" {
    try expectSession(&.{
        "{",
        "[]",
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":2}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":[]}",
        // No answer to notifications, whatever they are, or to answers.
        "{\"jsonrpc\":\"2.0\",\"method\":\"nonsense\",\"params\":3}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"," ++
            "\"params\":{\"requestId\":9}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{}}",
    },
        \\[{"jsonrpc": "2.0", "error": {"code": -32700, "message": "Parse error"}},
        \\{"jsonrpc": "2.0", "error": {
        \\  "code": -32600, "message": "A message must be an object"}},
        \\{"jsonrpc": "2.0", "error": {
        \\  "code": -32600, "message": "A request's id must be a string or an integer"}},
        \\{"jsonrpc": "2.0", "error": {
        \\  "code": -32600, "message": "A request's id must be a string or an integer"}},
        \\{"jsonrpc": "2.0", "id": 1, "error": {
        \\  "code": -32600, "message": "Not a JSON-RPC 2.0 message"}},
        \\{"jsonrpc": "2.0", "id": 2, "error": {
        \\  "code": -32600, "message": "A request needs a method"}},
        \\{"jsonrpc": "2.0", "id": 3, "error": {
        \\  "code": -32602, "message": "params must be an object"}}]
    );
}

test "arguments become words that parse back as themselves" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool = (try test_support.tools(arena, &.{}))[0];
    const cases = [_]struct { []const u8, []const u8 }{
        .{
            \\{"key": "--force", "more": ["-v", "--", "@file", "", "a b"], "owner": "--profile=x",
            \\ "count": 3.0, "ratio": -1.5e0, "force": false, "loud": 2, "tag": ["-t", "@x"],
            \\ "mode": "replace"}
            ,
            "set|--owner=--profile=x|--count=3|--ratio=-1.5e0|--force=false|--loud|--loud|" ++
                "--tag=-t|--tag=@x|--mode=replace|--|--force|-v|--|@file||a b",
        },
        .{ "{\"loud\": 0}", "set" },
        .{ "{\"more\": []}", "\"more\" needs \"key\" to be given too" },
        .{ "{\"key\": 3}", "\"key\" must be a string" },
        .{ "{\"count\": \"3\"}", "\"count\" must be an integer" },
        .{ "{\"count\": 3.5}", "\"count\" must be an integer" },
        .{ "{\"force\": \"yes\"}", "\"force\" must be a boolean" },
        .{ "{\"tag\": \"a\"}", "\"tag\" must be an array" },
        .{ "{\"tag\": [\"a,b\"]}", "\"tag\": an element cannot contain ','" },
        .{ "{\"loud\": -1}", "\"loud\" must be from 0 to 255" },
        .{ "{\"loud\": 1000000000}", "\"loud\" must be from 0 to 255" },
        .{ "{\"owner\": \"a\\u0000b\"}", "\"owner\" contains a NUL character" },
        .{ "{\"owner\": null}", "\"owner\" must be a string" },
        .{ "{\"token\": \"a\"}", "\"token\" is not an argument of app_set" },
        .{ "{\"token-file\": \"a\"}", "\"token-file\" is not an argument of app_set" },
        .{ "{\"inner\": true}", "\"inner\" is not an argument of app_set" },
        .{ "{\"force=true --x\": true}", "\"force=true --x\" is not an argument of app_set" },
    };
    for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(Value, arena, case[0], .{
            .parse_numbers = false,
        });
        var problem: []const u8 = "";
        const got = if (wordsOf(arena, tool, value.object, &problem)) |words|
            try std.mem.join(arena, "|", words)
        else |err| switch (err) {
            error.BadArgument => problem,
            else => |e| return e,
        };
        try testing.expectEqualStrings(case[1], got);
    }
}

test "persistent flags given to the server are fixed for every call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = &test_support.root;
    const tools = try test_support.tools(arena, &.{
        .{ .flag = &root.persistent_flags[0], .value = "dev", .source = .argv },
    });
    try testing.expect(tools[0].findFlag("profile") == null);
    var problem: []const u8 = "";
    const words = try wordsOf(arena, tools[1], .empty, &problem);
    try testing.expectEqualStrings(
        "db list --profile=dev --output=json",
        try std.mem.join(arena, " ", words),
    );

    const app: App = .{ .root = root };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "hunter2\n" });
    for ([_][]const []const u8{
        &.{ "--token", "hunter2", "mcp" },
        &.{ "--token-file", "token", "mcp" },
    }) |args| {
        const refused = try cli_testing.run(app, args, .{ .stdin = "", .cwd = tmp.dir });
        defer refused.deinit();
        try refused.expect(1, "", "app: mcp does not pass --token on, since it is a secret: " ++
            "set it in the environment or the configuration instead\n");
    }
}

test "names that would call the wrong thing are refused when the server starts" {
    const noop = test_support.noop;
    const Named = struct { x: ?u8 = null };
    const cases = .{
        .{
            &comptime spec.command(.{ .name = "a", .subcommands = .{
                spec.command(.{ .name = "b_c", .mcp = .{}, .run = noop }),
                spec.command(.{ .name = "b", .subcommands = .{
                    spec.command(.{ .name = "c", .mcp = .{}, .run = noop }),
                } }),
            } }),
            "mcp: two commands would be the tool \"a_b_c\"",
        },
        .{
            &comptime spec.command(.{ .name = "a+b", .mcp = .{}, .run = noop }),
            "mcp: \"a+b\" cannot name a tool: up to 128 letters, digits, '_', '-', and '.'",
        },
        .{
            &comptime spec.command(.{
                .name = "a",
                .flags = Named,
                .args = Named,
                .mcp = .{},
                .run = noop,
            }),
            "mcp: \"a\" has a flag and a positional both named \"x\"",
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    inline for (cases) |case| {
        var problem: []const u8 = "";
        try testing.expectError(
            error.BadTool,
            toolsOf(arena_state.allocator(), case[0], &.{}, &problem),
        );
        try testing.expectEqualStrings(case[1], problem);
    }
}

test "a command changed by hand still cannot skip its confirmation" {
    var asking = comptime spec.command(.{
        .name = "a",
        .confirm = true,
        .run = test_support.noop,
    });
    asking.mcp = .{};
    try testing.expect(!offered(&asking));
    asking.mcp = .{ .skip_confirmation = true };
    try testing.expect(offered(&asking));
    asking.reads_stdin = true;
    try testing.expect(!offered(&asking));
}

/// Internal: for `fuzz.zig`. Gives the server a stream of messages: every line it writes is
/// one JSON-RPC message, and a call's words name no flag its arguments did not. No command
/// runs.
pub fn fuzzStream(bytes: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    const environ: std.process.Environ.Map = .init(arena);
    var server: Server = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .out = &out.writer,
        .name = "app",
        .version = "1",
        // Every call is refused once its words are built.
        .options = .{ .max_calls = 0 },
        .tools = try test_support.tools(arena, &.{}),
        .environ = &environ,
        .executable = "",
        .runner = test_support.echo,
    };
    var in: Io.Reader = .fixed(bytes);
    try server.run(&in);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const value = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
        try testing.expectEqualStrings("2.0", value.object.get("jsonrpc").?.string);
        try testing.expect(value.object.contains("result") != value.object.contains("error"));
    }

    const value = std.json.parseFromSliceLeaky(Value, arena, bytes, .{
        .parse_numbers = false,
    }) catch return;
    if (value != .object) return;
    for (server.tools) |tool| {
        var problem: []const u8 = "";
        const words = wordsOf(arena, tool, value.object, &problem) catch |err| switch (err) {
            error.BadArgument => {
                try testing.expect(problem.len > 0);
                continue;
            },
            else => |e| return e,
        };
        for (words[tool.path.len - 1 ..]) |text| {
            if (std.mem.eql(u8, text, "--")) break;
            if (std.mem.eql(u8, text, "--yes")) continue;
            if (std.mem.eql(u8, text, "--output=json")) continue;
            const end = std.mem.indexOfScalar(u8, text, '=') orelse text.len;
            try testing.expect(std.mem.startsWith(u8, text, "--"));
            try testing.expect(value.object.contains(text[2..end]));
        }
    }
}
