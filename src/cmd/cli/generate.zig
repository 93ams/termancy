//! `termancy cli generate`: writes the commands of an API into a project, `src/api/`, from the
//! API's description, and again whenever that changes. `termancy cli init --from` starts a
//! project with them.
//!
//! What it writes is its own: `src/api/api.zon` has a hash of each file, and one that was
//! edited is not replaced without `--force`. Beside them, `src/client.zig` is the user's.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const flagspec = @import("flagspec.zig");
const mount = @import("mount.zig");
const manifest = @import("../tui/project/manifest.zig");
const status = @import("../tui/project/status.zig");
const project = @import("project.zig");
const templates = @import("templates.zig");
const emit = @import("gen/emit.zig");
const openapi = @import("gen/openapi.zig");
const services = @import("gen/services.zig");
const choices = @import("gen/choice.zig");
const Choice = choices.Choice;
const Model = @import("gen/model.zig").Model;

const GenerateFlags = struct {
    dir: []const u8 = ".",
    from: ?[]const u8 = null,
    proto_path: []const []const u8 = &.{},
    protocol: ?services.Protocol = null,
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    group: ?[]const u8 = null,
    list: bool = false,
    force: bool = false,
};
const generate_flags = cli.flags(GenerateFlags, field.Set(.{field.Spec(GenerateFlags){ .fields = .{
    .dir = .{ .help = "The project directory" },
    .from = .{ .help = from_help ++ " (default: the one src/api/api.zon names)" },
    .proto_path = .{ .help = proto_path_help },
    .protocol = .{ .help = protocol_help },
    .include = .{ .help = include_help },
    .exclude = .{ .help = exclude_help },
    .group = .{ .help = "Have the API's commands in a group of this name, not at the root" },
    .list = .{ .help = "Print the operations of the description, and write nothing" },
    .force = .{ .help = "Replace files in src/api that were edited, and take new addresses for " ++
        "credentials" },
} }}), .{ .fields = .{
    .dir = .{ .short = 'C', .value_name = "path" },
    .from = .{ .value_name = "path" },
    .proto_path = .{ .short = 'I', .value_name = "dir" },
    .include = .{ .value_name = "pattern" },
    .exclude = .{ .value_name = "pattern" },
    .group = .{ .value_name = "name" },
}, .exclusive = &.{&.{ .list, .force }} });

pub const from_help = "The API's description: an OpenAPI 3 or Swagger 2 document (JSON or " ++
    "YAML), a .proto file, or a directory of them";
pub const proto_path_help = "Where the files that .proto files import are";
pub const protocol_help = "How the methods of .proto services are called: as Connect does, by " ++
    "their google.api.http rules, or as native gRPC (default: by the rules, if there are any)";
pub const include_help = "Only the operations of this tag, service, name, or path (repeatable)";
pub const exclude_help = "Not the operations of this tag, service, name, or path (repeatable)";

pub const command = cli.command(.{
    .name = "generate",
    .summary = "Write the commands of an API into an application, from its description",
    .description =
    \\Write src/api/ from the description of an API: a command for each operation, with a flag
    \\for each parameter and each field of the body, and the API's types for commands of your
    \\own. Run it again when the description changes: src/api/api.zon has where it is.
    \\
    \\The first time, the commands are listed in src/main.zig, and what they need is imported in
    \\build.zig, where those are as termancy cli init writes them; if not, the lines to add are
    \\shown.
    \\
    \\--include and --exclude choose operations, and are kept until they are given again; an
    \\empty pattern is for all. A pattern is a tag, a service, an operationId, a full method
    \\name, or a command, such as items or "items list", with * for anything. One that starts
    \\with / or a method, such as "GET /v1/**", is a path, where * is anything but /. --list
    \\prints what there is to choose from, and works outside of a project too.
    \\
    \\The files in src/api/ are not to be edited; one that was is not replaced without --force.
    \\What is yours goes into src/client.zig, which is written once, and src/cmd/.
    \\
    \\For an API whose users log in (OAuth 2.0, OpenID Connect) there are login and logout. The
    \\description says where credentials then go: the addresses are shown, for you to check, and
    \\others in a later version of it are refused without --force.
    \\
    \\A service in a .proto file is a group of commands, called over HTTP/1.1 with JSON, by the
    \\Connect protocol or google.api.http rules, or with --protocol grpc as native gRPC, over
    \\HTTP/2. That also has the methods that take a stream of messages: --body @FILE, or standard
    \\input, is a line of JSON for each.
    \\
    \\To start a new application this way: termancy cli init NAME --from FILE.
    \\
    \\--list -o json prints one object, keys in this order:
    \\  {"version": 1, "operations": [{"group": string, "command": string, "id": string,
    \\     "tags": [string], "method": string, "path": string, "summary": string,
    \\     "deprecated": bool, "chosen": bool, "left_out": string}]}
    \\"left_out" says why no command can be written for an operation that is chosen. "version"
    \\changes only when the shape does.
    ,
    .flags = generate_flags,
    .output = true,
    .examples =
    \\termancy cli generate
    \\termancy cli generate --from ../api/openapi.yaml
    \\termancy cli generate --from proto/shop/v1 --proto-path proto
    \\termancy cli generate --from openapi.yaml --list
    \\termancy cli generate --include items --include '/v1/orders/**' --exclude 'DELETE /**'
    ,
    .run = run,
});

const folder = "src/api/";
const record_name = "api.zon";
/// Where the user's file with `configure` may be: the first that is free, or has one.
const client_names = [_][]const u8{ "client.zig", "api_client.zig", "api_configure.zig" };

/// What `src/api/api.zon` records.
pub const Record = struct {
    /// The program's name.
    name: []const u8 = "",
    source: Source,
    choice: Choice = .{},
    /// The one group of the commands, if they are not at the root.
    group: []const u8 = "",
    /// The user's file in `src/`.
    client: []const u8 = client_names[0],
    /// Where credentials go, for an API whose users log in: a change is not taken unseen.
    addresses: []const []const u8 = &.{},
    files: manifest.Files = .empty,
};

/// What to generate from. Paths are relative to the project, `/` between their parts.
pub const Source = struct {
    from: []const u8,
    /// For `.proto` files.
    proto_paths: []const []const u8 = &.{},
    protocol: ?services.Protocol = null,

    /// What the flags give, whose paths are from the working directory.
    pub fn of(
        ctx: *cli.Context,
        dir: Io.Dir,
        from: []const u8,
        proto_paths: []const []const u8,
        protocol: ?services.Protocol,
    ) !Source {
        const paths = try ctx.arena.alloc([]const u8, proto_paths.len);
        for (proto_paths, paths) |path, *out| out.* = try relativeTo(ctx, dir, path);
        return .{
            .from = try relativeTo(ctx, dir, from),
            .proto_paths = paths,
            .protocol = protocol,
        };
    }
};

/// One file to write, by its path in the project.
pub const File = struct { path: []const u8, content: []const u8 };

pub const Generated = struct {
    /// `src/api/`, with `api.zon`.
    files: []const File,
    /// `src/client.zig`, for a project that has none.
    client: File,
    is_grpc: bool,
    /// What the program's root command gets.
    commands: []const []const u8,
    /// Which modules it takes.
    kind: templates.Kind,
    /// Where credentials go that the record did not have there.
    news: []const []const u8,
};

fn run(ctx: *cli.Context, flags: GenerateFlags) !void {
    var dir = Io.Dir.cwd().openDir(ctx.io, flags.dir, .{}) catch |err|
        return ctx.fail("{s}: cannot open: {t}", .{ flags.dir, err });
    defer dir.close(ctx.io);
    var plan: project.Plan = .{ .io = ctx.io, .arena = ctx.arena, .root = dir };
    var record = try recorded(ctx, &plan) orelse none: {
        if (flags.from == null) return ctx.usageError(
            "--from is needed: there is no " ++ folder ++ record_name ++ " that names one",
            .{},
        );
        break :none if (flags.list) Record{ .name = "app", .source = .{ .from = "" } } else Record{
            .name = try projectName(ctx, &plan),
            .source = .{ .from = "" },
            .client = try clientName(ctx, &plan),
        };
    };
    if (flags.from) |from| {
        record.source = try .of(ctx, dir, from, flags.proto_path, flags.protocol);
    } else {
        if (flags.proto_path.len > 0)
            return ctx.usageError("--proto-path is given with --from", .{});
        if (flags.protocol) |protocol| record.source.protocol = protocol;
    }
    if (flags.group) |group| {
        if (group.len > 0 and (!flagspec.isWord(group) or std.mem.eql(u8, group, "help")))
            return ctx.usageError("invalid --group \"{s}\" (use lowercase words joined by -, " ++
                "not help)", .{group});
        record.group = group;
    }
    if (flags.include.len > 0) record.choice.include = try patterns(ctx, flags.include);
    if (flags.exclude.len > 0) record.choice.exclude = try patterns(ctx, flags.exclude);
    if (flags.list) return list(ctx, dir, record);
    if (ctx.output != .text) return ctx.usageError("--output is for --list", .{});
    const was_grpc = record.files.contains("grpc.zig");
    const made = try generate(ctx, dir, record);
    if (made.news.len > 0 and record.addresses.len > 0 and !flags.force) return ctx.fail(
        "nothing written: the API's description has other addresses for credentials than " ++
            "before. If it is right that they go to {s}, use --force",
        .{try std.mem.join(ctx.arena, " and ", made.news)},
    );

    var edited: std.ArrayList(u8) = .empty;
    for (made.files) |file| {
        const old = try existing(ctx, &plan, file.path);
        const is_record = std.mem.endsWith(u8, file.path, record_name);
        const hash = record.files.get(file.path[folder.len..]);
        const disk = if (old) |o| o.content else null;
        // The record itself is replaced always: it is read, and not edited to any end.
        switch (status.decide(disk, hash, file.content, flags.force or is_record)) {
            .unchanged => {},
            .create => try plan.create(file.path, file.content),
            .update => {
                old.?.content = file.content;
                old.?.changed = true;
            },
            .skip => try edited.print(ctx.arena, "\n  {s}", .{file.path}),
        }
    }
    if (edited.items.len > 0) return ctx.fail(
        "nothing written: these were edited since they were generated, and --force would " ++
            "replace them:{s}",
        .{edited.items},
    );
    const has_client = plan.exists(made.client.path) catch true;
    if (!has_client) try plan.create(made.client.path, made.client.content);
    const advice = try wire(ctx, &plan, record.group, made);
    // Last, so that a run cut short leaves files that it does not call edited.
    for (plan.files.items, 0..) |file, i| if (std.mem.eql(u8, file.path, folder ++ record_name)) {
        plan.files.appendAssumeCapacity(plan.files.orderedRemove(i));
        break;
    };
    plan.commit(ctx.out, "") catch |err|
        return ctx.fail("cannot write the project: {t}", .{err});
    if (has_client and made.is_grpc != was_grpc) try ctx.err.print(
        "{s} is yours: its configure takes a *sys.{s}.Client now\n",
        .{ made.client.path, if (made.is_grpc) "grpc" else "http" },
    );
    try ctx.err.writeAll(advice);
}

/// `given` without the empty ones.
pub fn patterns(ctx: *cli.Context, given: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (given) |pattern| if (pattern.len > 0) try out.append(ctx.arena, pattern);
    return out.items;
}

/// The shape of `--list -o json`; field order is the output order.
const Listing = struct {
    version: u32 = 1,
    operations: []const Row,

    const Row = struct {
        group: []const u8,
        command: []const u8,
        id: []const u8,
        tags: []const []const u8,
        method: []const u8,
        path: []const u8,
        summary: []const u8,
        deprecated: bool,
        chosen: bool,
        left_out: []const u8,
    };
};

fn list(ctx: *cli.Context, dir: Io.Dir, given: Record) !void {
    var record = given;
    const m = try read(ctx, dir, &record);
    if (ctx.output != .text) {
        const rows = try ctx.arena.alloc(Listing.Row, m.entries.items.len);
        for (m.entries.items, rows) |entry, *row| row.* = .{
            .group = entry.group,
            .command = entry.name,
            .id = entry.id,
            .tags = entry.tags,
            .method = @tagName(entry.method),
            .path = entry.path,
            .summary = entry.summary,
            .deprecated = entry.deprecated,
            .chosen = entry.is_chosen,
            .left_out = entry.left_out,
        };
        return ctx.render(Listing{ .operations = rows });
    }
    var command_width: usize = 0;
    var path_width: usize = 0;
    for (m.entries.items) |entry| {
        command_width = @max(command_width, entry.group.len + entry.name.len + 1);
        // One long path does not push all the summaries away.
        path_width = @max(path_width, @min(60, entry.path.len));
    }
    for (m.entries.items) |entry| {
        try ctx.out.print("{s} {s}", .{ entry.group, entry.name });
        try ctx.out.splatByteAll(' ', command_width - entry.group.len - entry.name.len - 1);
        try ctx.out.print("  {t:<6} {f}", .{ entry.method, plainText(entry.path) });
        try ctx.out.splatByteAll(' ', path_width -| entry.path.len);
        if (entry.left_out.len > 0) {
            try ctx.out.print("  (left out: {f})\n", .{plainText(entry.left_out)});
        } else if (!entry.is_chosen) {
            try ctx.out.writeAll("  (not chosen)\n");
        } else try ctx.out.print("  {f}\n", .{plainText(entry.summary)});
    }
}

/// The file as planned or on disk, or null when there is none.
fn existing(ctx: *cli.Context, plan: *project.Plan, path: []const u8) !?*project.File {
    return plan.get(path) catch |err| switch (err) {
        error.FileNotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        else => ctx.fail("{s}: cannot read: {t}", .{ path, err }),
    };
}

/// The first of `client_names` that no other file of the user's has.
fn clientName(ctx: *cli.Context, plan: *project.Plan) ![]const u8 {
    for (client_names) |name| {
        const path = try std.mem.concat(ctx.arena, u8, &.{ "src/", name });
        const file = try existing(ctx, plan, path) orelse return name;
        if (try mount.hasConfigure(ctx.arena, file.content)) return name;
    }
    return ctx.fail("src/{s} is there, without the \"pub fn configure\" that the API's commands " ++
        "call: see termancy cli generate --help", .{client_names[0]});
}

/// Plans the edits that make `made.commands` part of the program, `group` being the one they are
/// all in. Returns what is left for the user to do.
fn wire(
    ctx: *cli.Context,
    plan: *project.Plan,
    group: []const u8,
    made: Generated,
) ![]const u8 {
    const arena = ctx.arena;
    const main_path = "src/main.zig";
    const place: mount.Place = if (group.len > 0) .group else .root;
    var advice: std.ArrayList(u8) = .empty;
    const main_file = try existing(ctx, plan, main_path);
    const main_text = if (main_file) |file| file.content else "";
    const taken = try collisions(ctx, plan, main_text, made.commands);
    if (taken.len > 0) return ctx.fail(
        "nothing written: the program would have two commands of a name:{s}\n" ++
            "Rename the command of your own, or give the API's a group with --group NAME",
        .{taken},
    );
    switch (try mount.mainZig(arena, main_text, place)) {
        .done => {},
        .edited => |text| {
            // Found again: `collisions` may have moved it.
            const file = (try existing(ctx, plan, main_path)).?;
            file.content = text;
            file.changed = true;
        },
        .elsewhere => return ctx.fail("nothing written: " ++ main_path ++ " has the API's " ++
            "commands {s}. Change that first, to\n{s}", .{
            if (place == .group) "at the root" else "in a group",
            mount.advice(place),
        }),
        .unknown => try advice.print(arena, "In " ++ main_path ++ ", give the root command the " ++
            "API's:\n{s}\n", .{mount.advice(place)}),
    }
    const all_modules = [_][]const u8{ "cli", "field", "sys", "cfg" };
    const modules = all_modules[0..if (made.kind == .api_with_login) 4 else 3];
    const build_file = try existing(ctx, plan, "build.zig") orelse return advice.items;
    switch (try mount.buildZig(arena, build_file.content, modules)) {
        .edited => |text| {
            build_file.content = text;
            build_file.changed = true;
        },
        .done, .elsewhere => {},
        .unknown => for (modules) |module| {
            const quoted = try std.fmt.allocPrint(arena, "\"{s}\"", .{module});
            if (std.mem.find(u8, build_file.content, quoted) == null) try advice.print(
                arena,
                "In build.zig, import termancy's module {s}.\n",
                .{quoted},
            );
        },
    }
    return advice.items;
}

/// A line for each of `commands` that a command of the user's has the name of.
fn collisions(
    ctx: *cli.Context,
    plan: *project.Plan,
    main_text: []const u8,
    commands: []const []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try mount.commandFiles(ctx.arena, main_text)) |relative| {
        const path = try std.mem.concat(ctx.arena, u8, &.{ "src/", relative });
        const file = existing(ctx, plan, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        } orelse continue;
        const name = try mount.commandName(ctx.arena, file.content) orelse continue;
        for (commands) |command_name| if (std.mem.eql(u8, name, command_name))
            try out.print(ctx.arena, "\n  {s} (yours is in {s})", .{ command_name, path });
    }
    return out.items;
}

/// Whether the API's commands in a project have one called `name`, for `termancy cli add`.
pub fn hasCommand(plan: *project.Plan, name: []const u8) error{OutOfMemory}!bool {
    const file = plan.get(folder ++ "operations.zig") catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    const all = "\npub const command = cli.command(.{\n    .name = \"";
    const own = try std.mem.concat(plan.arena, u8, &.{ "\n    login.", name, ",\n" });
    const is_group = std.mem.find(u8, file.content, all) != null;
    if (!is_group and std.mem.find(u8, file.content, own) != null) return true;
    const start = if (is_group) all else "\n    api.group(\"";
    const line = try std.mem.concat(plan.arena, u8, &.{ start, name, "\"," });
    return std.mem.find(u8, file.content, line) != null;
}

fn recorded(ctx: *cli.Context, plan: *project.Plan) !?Record {
    const path = folder ++ record_name;
    const file = plan.get(path) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(path ++ ": cannot read: {t}", .{err}),
    };
    return parseRecord(ctx.arena, file.content) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => ctx.fail(path ++ ": not what termancy cli generate writes", .{}),
    };
}

fn parseRecord(arena: Allocator, text: []const u8) !Record {
    const root = try cfg.Format.zon.parse(arena, text, null);
    if (root != .table) return error.InvalidManifest;
    const name = root.table.get("name") orelse return error.InvalidManifest;
    const from = root.table.get("from") orelse return error.InvalidManifest;
    if (name != .string or from != .string) return error.InvalidManifest;
    var source: Source = .{
        .from = from.string,
        .proto_paths = try texts(arena, root, "proto_paths"),
    };
    if (root.table.get("protocol")) |value| {
        if (value != .string) return error.InvalidManifest;
        source.protocol = std.meta.stringToEnum(services.Protocol, value.string) orelse
            return error.InvalidManifest;
    }
    var record: Record = .{
        .name = name.string,
        .source = source,
        .choice = .{
            .include = try texts(arena, root, "include"),
            .exclude = try texts(arena, root, "exclude"),
        },
        .addresses = try texts(arena, root, "addresses"),
        .files = try manifest.parseFiles(arena, root),
    };
    if (root.table.get("group")) |group| {
        if (group != .string or !flagspec.isWord(group.string)) return error.InvalidManifest;
        record.group = group.string;
    }
    if (root.table.get("client")) |client| {
        if (client != .string) return error.InvalidManifest;
        record.client = for (client_names) |one| {
            if (std.mem.eql(u8, one, client.string)) break one;
        } else return error.InvalidManifest;
    }
    return record;
}

fn texts(arena: Allocator, root: cfg.Value, key: []const u8) ![]const []const u8 {
    const value = root.table.get(key) orelse return &.{};
    if (value != .array) return error.InvalidManifest;
    const out = try arena.alloc([]const u8, value.array.items.len);
    for (value.array.items, out) |item, *text|
        text.* = if (item == .string) item.string else return error.InvalidManifest;
    return out;
}

fn renderRecord(arena: Allocator, record: Record) Allocator.Error![]const u8 {
    var root: cfg.Value = .empty_table;
    try root.table.put(arena, "name", .{ .string = record.name });
    try root.table.put(arena, "from", .{ .string = record.source.from });
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "proto_paths", record.source.proto_paths },
        .{ "include", record.choice.include },
        .{ "exclude", record.choice.exclude },
        .{ "addresses", record.addresses },
    }) |all| if (all[1].len > 0) {
        var array: cfg.Array = .empty;
        for (all[1]) |text| try array.append(arena, .{ .string = text });
        try root.table.put(arena, all[0], .{ .array = array });
    };
    if (record.source.protocol) |protocol|
        try root.table.put(arena, "protocol", .{ .string = @tagName(protocol) });
    if (record.group.len > 0) try root.table.put(arena, "group", .{ .string = record.group });
    if (!std.mem.eql(u8, record.client, client_names[0]))
        try root.table.put(arena, "client", .{ .string = record.client });
    try root.table.put(arena, "files", try manifest.filesValue(arena, record.files));
    var out: Io.Writer.Allocating = .init(arena);
    cfg.zon.write(&out.writer, root, .{}) catch return error.OutOfMemory;
    return out.written();
}

/// What `build.zig.zon` calls the package, with `-` as a command has it.
fn projectName(ctx: *cli.Context, plan: *project.Plan) ![]const u8 {
    const file = plan.get("build.zig.zon") catch return ctx.fail(
        "no build.zig.zon here: run this in a project's directory, or give it with --dir",
        .{},
    );
    const root = cfg.Format.zon.parse(ctx.arena, file.content, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("build.zig.zon: not ZON", .{}),
    };
    const name = if (root == .table) root.table.get("name") orelse .null else .null;
    if (name != .string or !std.zig.isValidId(name.string))
        return ctx.fail("build.zig.zon: no .name", .{});
    const out = try ctx.arena.dupe(u8, name.string);
    std.mem.replaceScalar(u8, out, '_', '-');
    return out;
}

/// `path`, from the working directory, as it is from the project's.
pub fn relativeTo(ctx: *cli.Context, dir: Io.Dir, path: []const u8) ![]const u8 {
    const real = Io.Dir.cwd().realPathFileAlloc(ctx.io, path, ctx.arena) catch |err|
        return ctx.fail("{s}: cannot open: {t}", .{ path, err });
    const base = dir.realPathFileAlloc(ctx.io, ".", ctx.arena) catch |err|
        return ctx.fail("cannot resolve the project directory: {t}", .{err});
    const out = try std.fs.path.relativeAlloc(ctx.arena, base, ctx.environ, base, real);
    if (std.fs.path.sep == '/') return out;
    const slashes = try ctx.arena.dupe(u8, out);
    std.mem.replaceScalar(u8, slashes, std.fs.path.sep, '/');
    return slashes;
}

/// The API that `record` is for, whose protocol it gets. Says on standard error what of the API
/// has no command.
fn read(ctx: *cli.Context, dir: Io.Dir, record: *Record) !Model {
    var m: Model = try .init(ctx.arena, record.name);
    m.within = record.group;
    m.client = record.client;
    m.choice = record.choice;
    const source = &record.source;
    const stat = dir.statFile(ctx.io, source.from, .{}) catch |err|
        return ctx.fail("{s}: cannot open: {t}", .{ source.from, err });
    if (stat.kind == .directory or std.mem.endsWith(u8, source.from, ".proto")) {
        source.protocol = try readProtos(ctx, dir, source.*, stat.kind == .directory, &m);
        try ctx.err.print("methods are called by {s}\n", .{switch (source.protocol.?) {
            .connect => "the Connect protocol; --protocol grpc is for servers without it",
            .http => "their google.api.http rules",
            .grpc => "native gRPC",
        }});
    } else try readOpenApi(ctx, dir, source.from, &m);
    try report(ctx, &m);
    if (m.choice.unmatched(m.entries.items)) |pattern| return unmatched(ctx, &m, pattern);
    return m;
}

/// Fails, for a pattern that chooses nothing.
fn unmatched(ctx: *cli.Context, m: *const Model, pattern: []const u8) anyerror {
    var names: std.ArrayList([]const u8) = .empty;
    const is_path = std.mem.findScalar(u8, pattern, '/') != null;
    for (m.entries.items) |entry| {
        if (is_path) try names.append(ctx.arena, entry.path);
        try names.append(ctx.arena, entry.group);
        try names.appendSlice(ctx.arena, entry.tags);
        try names.append(ctx.arena, entry.id);
        try names.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{
            entry.group, " ", entry.name,
        }));
    }
    if (field.suggest(pattern, names.items)) |name| return ctx.fail(
        "\"{s}\" is no operation of the API; did you mean \"{f}\"? (--list prints them all)",
        .{ pattern, plainText(name) },
    );
    return ctx.fail("\"{s}\" is no operation of the API; --list prints them all", .{pattern});
}

/// The files of `src/api/` for the program that `given` names.
pub fn generate(ctx: *cli.Context, dir: Io.Dir, given: Record) !Generated {
    const arena = ctx.arena;
    var record = given;
    const m = try read(ctx, dir, &record);
    var commands: std.ArrayList([]const u8) = .empty;
    for (m.groups.values()) |group| {
        if (group.operations.items.len > 0) try commands.append(arena, group.name);
    }
    if (commands.items.len == 0)
        return ctx.fail("{s}: no operation to write a command for", .{record.source.from});
    const has_users = if (m.login) |*login| login.hasUsers() else false;
    if (has_users) try commands.appendSlice(arena, &.{ "login", "logout" });
    if (given.group.len > 0) commands.items = try arena.dupe([]const u8, &.{given.group});

    var operations: Io.Writer.Allocating = .init(arena);
    emit.operations(&operations.writer, &m) catch return error.OutOfMemory;
    var types: Io.Writer.Allocating = .init(arena);
    emit.types(&types.writer, &m) catch return error.OutOfMemory;
    var contents: std.ArrayList(File) = .empty;
    try contents.appendSlice(arena, &.{
        .{ .path = "operations.zig", .content = operations.written() },
        .{ .path = "types.zig", .content = types.written() },
        .{ .path = "operation.zig", .content = @embedFile("gen/api/operation.zig") },
        .{ .path = "runtime.zig", .content = @embedFile("gen/api/runtime.zig") },
    });
    if (m.login != null) try contents.append(arena, .{
        .path = "login.zig",
        .content = @embedFile("gen/api/login.zig"),
    });
    if (m.schema != null) {
        var schema: Io.Writer.Allocating = .init(arena);
        emit.schema(&schema.writer, &m) catch return error.OutOfMemory;
        try contents.appendSlice(arena, &.{
            .{ .path = "grpc.zig", .content = @embedFile("gen/api/grpc.zig") },
            .{ .path = "schema.zig", .content = schema.written() },
        });
    }
    record.addresses = try addresses(arena, &m);
    record.files = .empty;
    var files: std.ArrayList(File) = .empty;
    for (contents.items) |file| {
        try record.files.put(arena, file.path, manifest.hash(file.content));
        try files.append(arena, .{
            .path = try std.mem.concat(arena, u8, &.{ folder, file.path }),
            .content = file.content,
        });
    }
    try files.append(arena, .{
        .path = folder ++ record_name,
        .content = try renderRecord(arena, record),
    });
    return .{
        .files = files.items,
        .client = .{
            .path = try std.mem.concat(arena, u8, &.{ "src/", given.client }),
            .content = try templates.render(arena, templates.clientZig, .{
                has_users, m.schema != null,
            }),
        },
        .is_grpc = m.schema != null,
        .commands = commands.items,
        .kind = if (m.login == null) .api else .api_with_login,
        .news = try unknown(arena, record.addresses, given.addresses),
    };
}

/// Where the secrets and tokens of a login go. The description says so, which is somebody
/// else's: `report` shows them, and a change of them has to be forced.
fn addresses(arena: Allocator, m: *const Model) Allocator.Error![]const []const u8 {
    const login = &(m.login orelse return &.{});
    var out: std.ArrayList([]const u8) = .empty;
    const own = [_][]const u8{
        login.authorize_url, login.token_url,   login.device_url,
        login.issuer,        login.machine_url, m.api.server,
    };
    for (own) |url| try out.appendSlice(arena, try unknown(arena, &.{url}, out.items));
    for (m.groups.values()) |group| for (group.operations.items) |op| if (op.server) |url|
        try out.appendSlice(arena, try unknown(arena, &.{url}, out.items));
    return out.items;
}

/// Those of `list` that `known` does not have.
fn unknown(
    arena: Allocator,
    list_of: []const []const u8,
    known: []const []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (list_of) |one| {
        const has = one.len == 0 or for (known) |other| {
            if (std.mem.eql(u8, one, other)) break true;
        } else false;
        if (!has) try out.append(arena, one);
    }
    return out.items;
}

fn report(ctx: *cli.Context, m: *const Model) !void {
    for (m.notes.items) |note| try ctx.err.print("{f}: {f}\n", .{
        plainText(note.where), plainText(note.what),
    });
    var count: usize = 0;
    var groups: usize = 0;
    for (m.groups.values()) |group| {
        count += group.operations.items.len;
        groups += @intFromBool(group.operations.items.len > 0);
    }
    var left: usize = 0;
    for (m.entries.items) |entry| left += @intFromBool(!entry.is_chosen);
    try ctx.err.print("{d} of {d} operations, in {d} groups", .{
        count, m.entries.items.len, groups,
    });
    if (left > 0) try ctx.err.print("; {d} not chosen", .{left});
    try ctx.err.writeByte('\n');
    const login = m.login orelse return;
    try ctx.err.writeAll("credentials go where the description says; see that these are right:\n");
    for (try addresses(ctx.arena, m)) |url| try ctx.err.print("  {f}\n", .{plainText(url)});
    if (login.hasUsers()) try ctx.err.print(
        "login needs this program's client ID, from the service: client_id in src/{s}, or " ++
            "{s}_CLIENT_ID\n",
        .{ m.client, m.api.env },
    );
}

/// An address of the API's. Only ASCII: a letter that looks like another one must show, too.
fn plainText(text: []const u8) std.fmt.Alt([]const u8, writePlain) {
    return .{ .data = text };
}

fn writePlain(text: []const u8, w: *Io.Writer) Io.Writer.Error!void {
    for (text) |c| try w.writeByte(if (std.ascii.isPrint(c)) c else '?');
}

// -- OpenAPI -------------------------------------------------------------------------------

/// A description's own size; the largest public ones have about ten megabytes.
const max_document = 64 << 20;

const Loader = struct {
    ctx: *cli.Context,
    dir: Io.Dir,
    files: *openapi.Files,

    fn load(context: *anyopaque, path: []const u8) openapi.Error!?*const cfg.Value {
        const l: *Loader = @ptrCast(@alignCast(context));
        const arena = l.ctx.arena;
        project.checkInside(l.ctx.io, l.dir, path) catch return null;
        const text = l.dir.readFileAlloc(l.ctx.io, path, arena, .limited(max_document)) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return null,
            };
        const value = try arena.create(cfg.Value);
        var diag: cfg.Diagnostic = .{};
        value.* = parse(arena, path, text, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                diag.file = path;
                l.files.problem = try std.fmt.allocPrint(arena, "{f}", .{diag});
                return error.InvalidApi;
            },
        };
        return value;
    }

    fn parse(
        arena: Allocator,
        path: []const u8,
        text: []const u8,
        diag: *cfg.Diagnostic,
    ) !cfg.Value {
        const start = std.mem.trimStart(u8, text, " \t\r\n\u{feff}");
        if (std.ascii.endsWithIgnoreCase(path, ".json") or std.mem.startsWith(u8, start, "{"))
            return cfg.json.parse(arena, text, diag);
        return cfg.yaml.parseWith(arena, text, diag, .{ .aliases = true });
    }
};

fn readOpenApi(ctx: *cli.Context, dir: Io.Dir, from: []const u8, m: *Model) !void {
    var base = dir.openDir(ctx.io, std.fs.path.dirname(from) orelse ".", .{}) catch |err|
        return ctx.fail("{s}: cannot open: {t}", .{ from, err });
    defer base.close(ctx.io);
    var loader: Loader = .{ .ctx = ctx, .dir = base, .files = undefined };
    var files: openapi.Files = .{ .context = &loader, .load = Loader.load };
    loader.files = &files;
    openapi.read(m, &files, std.fs.path.basename(from)) catch |err| switch (err) {
        error.InvalidApi => return ctx.fail("{s}: {s}", .{ from, files.problem }),
        else => |e| return e,
    };
}

// -- .proto --------------------------------------------------------------------------------

const max_protos = 10_000;

const Roots = struct {
    ctx: *cli.Context,
    dirs: []const Io.Dir,

    fn load(context: *anyopaque, path: []const u8) services.Error!?[]const u8 {
        const r: *Roots = @ptrCast(@alignCast(context));
        for (r.dirs) |dir| {
            project.checkInside(r.ctx.io, dir, path) catch continue;
            return dir.readFileAlloc(
                r.ctx.io,
                path,
                r.ctx.arena,
                .limited(max_document),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            };
        }
        return null;
    }
};

/// The files of `source.from`, by their paths from the root that has them, as others import
/// them; its own directory is the last of the roots.
fn readProtos(
    ctx: *cli.Context,
    dir: Io.Dir,
    source: Source,
    is_directory: bool,
    m: *Model,
) !services.Protocol {
    const arena = ctx.arena;
    const from = source.from;
    const own = if (is_directory) from else std.fs.path.dirname(from) orelse ".";
    const roots = try std.mem.concat(arena, []const u8, &.{ source.proto_paths, &.{own} });
    const dirs = try arena.alloc(Io.Dir, roots.len);
    var prefix: []const u8 = "";
    var opened: usize = 0;
    defer for (dirs[0..opened]) |*d| d.close(ctx.io);
    const own_real = dir.realPathFileAlloc(ctx.io, own, arena) catch |err|
        return ctx.fail("{s}: cannot open: {t}", .{ own, err });
    for (roots, dirs) |root, *d| {
        d.* = dir.openDir(ctx.io, root, .{ .iterate = true }) catch |err|
            return ctx.fail("{s}: cannot open: {t}", .{ root, err });
        opened += 1;
        if (prefix.len > 0) continue;
        const real = dir.realPathFileAlloc(ctx.io, root, arena) catch |err|
            return ctx.fail("{s}: cannot open: {t}", .{ root, err });
        if (own_real.len > real.len + 1 and std.mem.startsWith(u8, own_real, real) and
            std.fs.path.isSep(own_real[real.len]))
            prefix = try std.mem.concat(arena, u8, &.{ own_real[real.len + 1 ..], "/" });
    }
    var paths: std.ArrayList([]const u8) = .empty;
    if (is_directory) {
        var walker = try dirs[dirs.len - 1].walk(arena);
        while (walker.next(ctx.io) catch |err|
            return ctx.fail("{s}: cannot list: {t}", .{ from, err })) |entry|
        {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".proto")) continue;
            if (paths.items.len == max_protos)
                return ctx.fail("{s}: more than {d} .proto files", .{ from, max_protos });
            const path = try std.mem.concat(arena, u8, &.{ prefix, entry.path });
            std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
            try paths.append(arena, path);
        }
        // Whatever order the file system has them in.
        std.mem.sort([]const u8, paths.items, {}, lessThan);
    } else {
        const path = try std.mem.concat(arena, u8, &.{ prefix, std.fs.path.basename(from) });
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        try paths.append(arena, path);
    }
    var context: Roots = .{ .ctx = ctx, .dirs = dirs };
    var files: services.Files = .{ .context = &context, .load = Roots.load };
    return services.read(m, &files, paths.items, source.protocol) catch |err| switch (err) {
        error.InvalidApi => ctx.fail("{s}", .{files.problem}),
        else => |e| e,
    };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const testing = std.testing;

/// Runs termancy with `args` in `dir`; the caller frees the result.
fn termancy(dir: Io.Dir, args: []const []const u8) !cli.testing.Run {
    const app: cli.App = .{ .root = &@import("../../main.zig").root, .completion_command = false };
    return cli.testing.run(app, args, .{ .cwd = dir });
}

const small =
    \\openapi: 3.1.0
    \\paths:
    \\  /pets:
    \\    get: { operationId: listPets, responses: {} }
    \\
;

test "a project is generated again, but not over what was edited" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var buffer: [64 * 1024]u8 = undefined;
    const operations = "zoo/src/api/operations.zig";
    try tmp.dir.writeFile(io, .{ .sub_path = "api.yaml", .data = small });
    const made = try termancy(tmp.dir, &.{ "cli", "init", "--no-fetch", "zoo", "--from", "api.yaml" });
    defer made.deinit();
    try testing.expectEqual(0, made.status);
    try testing.expectEqualStrings("1 of 1 operations, in 1 groups\n", made.err);
    try testing.expect(std.mem.find(u8, made.out, "created " ++ operations ++ "\n") != null);

    const same = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "zoo" });
    defer same.deinit();
    try same.expect(0, "", "1 of 1 operations, in 1 groups\n");

    try tmp.dir.writeFile(io, .{ .sub_path = "zoo/src/client.zig", .data = "// mine\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "api.yaml", .data = small ++
        "    post: { operationId: addPet, responses: {} }\n" });
    const more = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "zoo" });
    defer more.deinit();
    try more.expect(0, "updated src/api/operations.zig\nupdated src/api/api.zon\n", "2 of 2 " ++
        "operations, in 1 groups\n");
    try testing.expectEqualStrings("// mine\n", try tmp.dir.readFile(
        io,
        "zoo/src/client.zig",
        &buffer,
    ));

    try tmp.dir.writeFile(io, .{ .sub_path = operations, .data = "// edited\n" });
    const edited = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "zoo" });
    defer edited.deinit();
    try testing.expectEqual(1, edited.status);
    try testing.expectEqualStrings("", edited.out);
    try testing.expect(std.mem.endsWith(u8, edited.err, "nothing written: these were edited " ++
        "since they were generated, and --force would replace them:\n" ++
        "  src/api/operations.zig\n"));
    const forced = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "zoo", "--force" });
    defer forced.deinit();
    try testing.expectEqual(0, forced.status);
    try testing.expect(std.mem.find(
        u8,
        try tmp.dir.readFile(io, operations, &buffer),
        "pets add",
    ) != null);
}

test "an API is added to a project that is there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/api.yaml", .data = small });
    const made = try termancy(tmp.dir, &.{ "cli", "init", "--no-fetch", "my-app" });
    defer made.deinit();
    const none = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "my-app" });
    defer none.deinit();
    try testing.expectEqual(2, none.status);
    const added = try termancy(tmp.dir, &.{
        "cli", "generate", "-C", "my-app", "--from", "docs/api.yaml",
    });
    defer added.deinit();
    try testing.expectEqual(0, added.status);
    try testing.expect(std.mem.find(u8, added.out, "created src/client.zig\n") != null);
    var buffer: [4096]u8 = undefined;
    const record = try tmp.dir.readFile(io, "my-app/src/api/api.zon", &buffer);
    try testing.expect(std.mem.startsWith(u8, record,
        \\.{
        \\    .name = "my-app",
        \\    .from = "../docs/api.yaml",
    ));
}

test "an API beside commands of the user's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "api.yaml", .data = small });
    for ([_][]const []const u8{
        &.{ "cli", "init", "--no-fetch", "my-app" }, &.{ "cli", "add", "-C", "my-app", "pets" },
    }) |args| {
        const run_result = try termancy(tmp.dir, args);
        defer run_result.deinit();
        try testing.expectEqual(0, run_result.status);
    }
    // One of theirs, for something else.
    try tmp.dir.writeFile(io, .{ .sub_path = "my-app/src/client.zig", .data = "// mine\n" });
    const first = [_][]const u8{ "cli", "generate", "-C", "my-app", "--from", "api.yaml" };
    const taken = try termancy(tmp.dir, &first);
    defer taken.deinit();
    try taken.expect(1, "", "1 of 1 operations, in 1 groups\n" ++
        "termancy: nothing written: the program would have two commands of a name:\n" ++
        "  pets (yours is in src/cmd/pets.zig)\n" ++
        "Rename the command of your own, or give the API's a group with --group NAME\n");
    const grouped = try termancy(tmp.dir, &(first ++ .{"--group=zoo"}));
    defer grouped.deinit();
    try testing.expectEqualStrings("1 of 1 operations, in 1 groups\n", grouped.err);
    try testing.expect(std.mem.find(u8, grouped.out, "created src/api_client.zig\n") != null);
    try testing.expect(std.mem.endsWith(u8, grouped.out, "updated src/main.zig\n" ++
        "updated build.zig\n"));
    const again = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "my-app" });
    defer again.deinit();
    try again.expect(0, "", "1 of 1 operations, in 1 groups\n");
    const more = try termancy(tmp.dir, &.{ "cli", "add", "-C", "my-app", "zoo", "x" });
    defer more.deinit();
    try more.expect(1, "", "termancy: \"zoo\" is one of the API's commands " ++
        "(src/api/operations.zig)\n");

    // A file that is nobody's template: said, and left alone.
    const mine = "pub fn main() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "my-app/src/main.zig", .data = mine });
    const by_hand = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "my-app" });
    defer by_hand.deinit();
    try by_hand.expect(0, "", "1 of 1 operations, in 1 groups\n" ++
        "In src/main.zig, give the root command the API's:\n" ++
        "    .subcommands = .{ @import(\"api/operations.zig\").command, ... },\n");
}

test "where credentials go does not change unseen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const api =
        \\openapi: 3.0.0
        \\servers: [ { url: "https://api.test" } ]
        \\security: [ { o: [] } ]
        \\paths: { /pets: { get: { operationId: listPets, tags: [ pets ] } } }
        \\components: { securitySchemes: { o: { type: oauth2, flows: { authorizationCode: {
        \\  authorizationUrl: "https://id.test/a", tokenUrl: "https://id.test/t" } } } } }
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "api.yaml", .data = api });
    const made = try termancy(tmp.dir, &.{ "cli", "init", "--no-fetch", "zoo", "--from", "api.yaml" });
    defer made.deinit();
    try testing.expectEqualStrings("1 of 1 operations, in 1 groups\n" ++
        "credentials go where the description says; see that these are right:\n" ++
        "  https://id.test/a\n  https://id.test/t\n  https://api.test\n" ++
        "login needs this program's client ID, from the service: client_id in src/client.zig, " ++
        "or ZOO_CLIENT_ID\n", made.err);
    const generate_zoo = [_][]const u8{ "cli", "generate", "-C", "zoo" };
    const same = try termancy(tmp.dir, &generate_zoo);
    defer same.deinit();
    try same.expect(0, "", made.err);
    const added = try termancy(tmp.dir, &.{ "cli", "add", "-C", "zoo", "login" });
    defer added.deinit();
    try added.expect(1, "", "termancy: \"login\" is one of the API's commands " ++
        "(src/api/operations.zig)\n");

    const changes = [_][2][]const u8{
        .{ "id.test/t", "evil.test/t" }, .{ "api.test", "evil.test" },
    };
    for (changes) |change| {
        const other = try std.mem.replaceOwned(u8, testing.allocator, api, change[0], change[1]);
        defer testing.allocator.free(other);
        try tmp.dir.writeFile(io, .{ .sub_path = "api.yaml", .data = other });
        const refused = try termancy(tmp.dir, &generate_zoo);
        defer refused.deinit();
        try testing.expectEqual(1, refused.status);
        try testing.expectEqualStrings("", refused.out);
        try testing.expect(std.mem.find(u8, refused.err, "https://evil.test") != null);
        try testing.expect(std.mem.endsWith(u8, refused.err, ", use --force\n"));
        const forced = try termancy(tmp.dir, &(generate_zoo ++ .{"--force"}));
        defer forced.deinit();
        try testing.expectEqual(0, forced.status);
    }
}

test "a stream splits into the values that it was made of" {
    const Splitter = @import("gen/api/runtime.zig").Splitter;
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..300) |_| {
        const is_list = random.boolean();
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(gpa);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(gpa);
        if (is_list) try stream.append(gpa, '[');
        for (0..random.uintLessThan(usize, 5)) |i| {
            const start = stream.items.len;
            if (i > 0 and is_list) try stream.append(gpa, ',');
            for (0..random.uintLessThan(usize, 3)) |_|
                try stream.append(gpa, " \t\r\n"[random.uintLessThan(usize, 4)]);
            const at = stream.items.len;
            // Alone, a list cannot be told from the list of all.
            try randomJson(&stream, random, if (is_list or i > 0) 0 else 1);
            try want.print(gpa, "{s}|", .{stream.items[at..]});
            try stream.append(gpa, '\n');
            std.debug.assert(stream.items.len > start);
        }
        if (is_list) try stream.append(gpa, ']');
        var splitter: Splitter = .{ .gpa = gpa };
        defer splitter.text.deinit(gpa);
        var found: std.ArrayList(u8) = .empty;
        defer found.deinit(gpa);
        for (stream.items) |c| if (try splitter.add(c)) {
            try found.print(gpa, "{s}|", .{splitter.text.items});
            splitter.text.clearRetainingCapacity();
        };
        try testing.expectEqualStrings(want.items, found.items);
        // Anything else is only not to crash it.
        for (0..200) |_| _ = try splitter.add(random.int(u8));
    }
}

/// `depth` 1 for an object only.
fn randomJson(out: *std.ArrayList(u8), random: std.Random, depth: usize) !void {
    const gpa = testing.allocator;
    const kind = if (depth == 1) 3 else random.uintLessThan(usize, if (depth > 4) 3 else 5);
    switch (kind) {
        0 => try out.appendSlice(gpa, "-1.5e3"),
        1 => try out.appendSlice(gpa, "null"),
        2 => {
            try out.append(gpa, '"');
            for (0..random.uintLessThan(usize, 6)) |_| {
                const parts = [_][]const u8{ "\\\"", "\\\\", "{", "]", ",", " " };
                try out.appendSlice(gpa, parts[random.uintLessThan(usize, parts.len)]);
            }
            try out.append(gpa, '"');
        },
        3 => {
            try out.appendSlice(gpa, "{\"a\": ");
            try randomJson(out, random, @max(depth, 1) + 1);
            try out.append(gpa, '}');
        },
        else => {
            try out.append(gpa, '[');
            try randomJson(out, random, @max(depth, 1) + 1);
            try out.appendSlice(gpa, ", 1]");
        },
    }
}

test "some of the operations" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const api =
        \\openapi: "3.1.0"
        \\paths:
        \\  /v1/pets:
        \\    get: { operationId: listPets, tags: [ pets ], summary: "All \u001b[2J pets" }
        \\    delete: { operationId: dropPets, tags: [ pets, risky ] }
        \\  /v1/pets/{id}/owner:
        \\    get:
        \\      tags: [ owners ]
        \\      parameters: [ { name: id, in: path } ]
        \\      responses:
        \\        "200":
        \\          content:
        \\            application/json: { schema: { $ref: "#/components/schemas/Owner" } }
        \\components:
        \\  schemas: { Owner: { properties: { name: { type: string } } } }
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "api.yaml", .data = api });
    const start = [_][]const u8{ "cli", "generate", "--from", "api.yaml", "--list" };
    const all = try termancy(tmp.dir, &start);
    defer all.deinit();
    try all.expect(0,
        \\pets list                    GET    /v1/pets             All [2J pets
        \\pets drop                    DELETE /v1/pets             DELETE /v1/pets
        \\owners get-pets-by-id-owner  GET    /v1/pets/{id}/owner  GET /v1/pets/{id}/owner
        \\
    , "3 of 3 operations, in 2 groups\n");
    const some = try termancy(tmp.dir, &(start ++ .{
        "-o",
        "json",
        "--include=pets",
        "--exclude=DELETE /**",
    }));
    defer some.deinit();
    try testing.expectEqualStrings("1 of 3 operations, in 1 groups; 2 not chosen\n", some.err);
    try testing.expect(std.mem.find(u8, some.out,
        \\"id": "dropPets",
    ) != null);
    const typo = try termancy(tmp.dir, &(start ++ .{ "--include=pets", "--include=owner" }));
    defer typo.deinit();
    try typo.expect(1, "", "2 of 3 operations, in 1 groups; 1 not chosen\n" ++
        "termancy: \"owner\" is no operation of the API; did you mean \"owners\"? " ++
        "(--list prints them all)\n");

    // Kept until it is given again; what only the others use is not there.
    const made = try termancy(tmp.dir, &.{
        "cli", "init", "--no-fetch", "my-app", "--from", "api.yaml", "--exclude", "owners",
    });
    defer made.deinit();
    try testing.expectEqual(0, made.status);
    const types_path = "my-app/src/api/types.zig";
    var types = try tmp.dir.readFileAlloc(testing.io, types_path, testing.allocator, .unlimited);
    try testing.expect(std.mem.find(u8, types, "Owner") == null);
    testing.allocator.free(types);
    const same = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "my-app" });
    defer same.deinit();
    try same.expect(0, "", "2 of 3 operations, in 1 groups; 1 not chosen\n");
    const back = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "my-app", "--exclude", "" });
    defer back.deinit();
    try testing.expectEqualStrings("3 of 3 operations, in 2 groups\n", back.err);
    types = try tmp.dir.readFileAlloc(testing.io, types_path, testing.allocator, .unlimited);
    defer testing.allocator.free(types);
    try testing.expect(std.mem.find(u8, types, "Owner") != null);
}

test "native gRPC is another client, which is said to those who have one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.proto", .data = "syntax = \"proto3\"; " ++
        "message M {} service S { rpc A(M) returns (M); rpc B(stream M) returns (M); " ++
        "rpc C(Gone) returns (M); }" });
    const made = try termancy(tmp.dir, &.{ "cli", "init", "--no-fetch", "x", "--from", "a.proto" });
    defer made.deinit();
    try testing.expectEqual(0, made.status);
    const more = try termancy(tmp.dir, &.{
        "cli", "generate", "-C", "x", "--protocol", "grpc", "--exclude", "S.A",
    });
    defer more.deinit();
    try testing.expect(std.mem.find(u8, more.out, "created src/api/schema.zig\n") != null);
    try more.expect(0, more.out,
        \\methods are called by native gRPC
        \\S.C: the type Gone is in none of the files: it is any JSON
        \\S.C: left out: no file has its messages
        \\1 of 3 operations, in 1 groups; 1 not chosen
        \\src/client.zig is yours: its configure takes a *sys.grpc.Client now
        \\
    );
    const listed = try termancy(tmp.dir, &.{ "cli", "generate", "-C", "x", "--list" });
    defer listed.deinit();
    try listed.expect(0,
        \\s a  POST   /S/A  (not chosen)
        \\s b  POST   /S/B  B
        \\s c  POST   /S/C  (left out: no file has its messages)
        \\
    , listed.err);

    // In a group of a project that had no API.
    const own = try termancy(tmp.dir, &.{ "cli", "init", "--no-fetch", "y" });
    defer own.deinit();
    const joined = try termancy(tmp.dir, &.{
        "cli",        "generate", "-C",      "y",   "--from", "a.proto",
        "--protocol", "grpc",     "--group", "api",
    });
    defer joined.deinit();
    try testing.expectEqual(0, joined.status);
    for ([_][]const u8{ "grpc.zig", "schema.zig" }) |name|
        try testing.expect(std.mem.find(u8, joined.out, name) != null);
    const gpa = testing.allocator;
    const main = try tmp.dir.readFileAlloc(testing.io, "y/src/main.zig", gpa, .unlimited);
    defer gpa.free(main);
    try testing.expect(std.mem.find(u8, main, "@import(\"api/operations.zig\").command,") != null);
}

test "what cannot be read is said" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.yaml", .data = "a: 1\nb: [\n" });
    const old = "{\"swaggerVersion\":\"1.2\"}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old.json", .data = old });
    for ([_][2][]const u8{
        .{ "bad.yaml", ": bad.yaml:2:4: " },
        .{ "old.json", "it is not an OpenAPI document" },
        .{ "none.json", "cannot open" },
    }) |case| {
        const result = try termancy(tmp.dir, &.{ "cli", "init", "--no-fetch", "x", "--from", case[0] });
        defer result.deinit();
        try testing.expectEqual(1, result.status);
        if (std.mem.find(u8, result.err, case[1]) == null)
            try testing.expectEqualStrings(case[1], result.err);
    }
}
