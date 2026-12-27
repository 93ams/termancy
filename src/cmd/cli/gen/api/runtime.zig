//! Runs the commands of `operations.zig`: makes a request of the flags, sends it with
//! `sys.http.Client`, and shows the answer as `-o` asks.
//!
//! - **Body:** each flag sets its field; `--body` gives all of it, as JSON, `@file`, or `-`
//!   for standard input, and flags then change it.
//! - **Credentials** come from the environment (see the program's help), or from `configure`
//!   in `src/client.zig`, never from the command line, where other users could read them.
//! - **Protocols:** HTTP with JSON, forms, or files; server-sent events; Connect's unary and
//!   server streaming calls, as JSON over HTTP/1.1. A server that speaks only native gRPC
//!   cannot be called.
//!
//! Written by `termancy cli generate`, which refuses to replace it once it is edited.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");
const operation = @import("operation.zig");
const Api = operation.Api;
const Operation = operation.Operation;
const Param = operation.Param;

/// Changes the client before a request: `src/client.zig`.
pub const Configure = fn (ctx: *cli.Context, client: *sys.http.Client) anyerror!void;

/// The most a `--body` or a file may be.
const max_file = 64 << 20;

const Globals = struct {
    server: ?[]const u8 = null,
    debug_http: bool = false,
};

const BodyFlags = struct {
    body: ?[]const u8 = null,
    all: bool = false,
};
const body_flags = cli.flags(BodyFlags, field.Set(.{field.Spec(BodyFlags){ .fields = .{
    .body = .{ .help = "The whole body: its text, @file, or - for standard input" },
    .all = .{ .help = "Fetch every page" },
} }}), .{ .fields = .{ .body = .{ .value_name = "body" } } }).list;

/// `-o`, which `cli.command` makes.
const output_flag = cli.command(.{ .name = "o", .output = true, .run = struct {
    fn run(_: *cli.Context) !void {}
}.run }).flags[0];

/// The commands of `api`.
pub fn Commands(comptime api: Api, comptime configure: Configure) type {
    return struct {
        /// For the root's `.persistent_flags`.
        pub const flags = cli.flags(Globals, field.Set(.{field.Spec(Globals){ .fields = .{
            .server = .{ .help = "The API's base URL" },
            .debug_http = .{ .help = "Show the requests and the answers, without their secrets" },
        } }}), .{ .fields = .{
            .server = .{ .value_name = "url", .env = api.env ++ "_SERVER" },
        } });

        pub fn group(
            comptime name: []const u8,
            comptime summary: []const u8,
            comptime commands: []const cli.Command,
        ) cli.Command {
            return .{ .name = name, .summary = summary, .subcommands = commands };
        }

        /// `commands` with `flags` in each group, for a root that has persistent flags already.
        pub fn withFlags(comptime commands: anytype) [commands.len]cli.Command {
            var out: [commands.len]cli.Command = commands;
            for (&out) |*each| each.persistent_flags = flags.list;
            return out;
        }

        pub fn command(comptime op: Operation) cli.Command {
            comptime {
                @setEvalBranchQuota(20_000 + 1_000 * op.params.len);
                var list: [op.params.len + 3]cli.Flag = undefined;
                var positionals: [op.params.len]cli.Command.Positional = undefined;
                var flag_count = 0;
                var path_count = 0;
                var usage: []const u8 = "";
                for (op.params) |p| {
                    if (p.in == .path) {
                        positionals[path_count] = positionalOf(p);
                        usage = usage ++ (if (path_count > 0) " <" else "<") ++ p.flag ++ ">";
                        path_count += 1;
                    } else {
                        list[flag_count] = flagOf(p);
                        flag_count += 1;
                    }
                }
                if (op.body) |body| {
                    list[flag_count] = body_flags[0];
                    list[flag_count].required = body.required and !body.fields;
                    flag_count += 1;
                }
                if (op.page != null) {
                    list[flag_count] = body_flags[1];
                    flag_count += 1;
                }
                list[flag_count] = output_flag;
                const flags_made = list[0 .. flag_count + 1].*;
                const args_made = positionals[0..path_count].*;
                const looks = op.effect == .none or op.method == .GET or op.method == .HEAD;
                return .{
                    .name = op.name,
                    .summary = op.summary,
                    .description = op.description ++ credentialsHelp(api, op),
                    .deprecated = op.deprecated,
                    .output = true,
                    .flags = &flags_made,
                    .args = .{
                        .min = path_count,
                        .max = path_count,
                        .usage = usage,
                        .positionals = &args_made,
                    },
                    // A stream may never end, which a tool's call must.
                    .mcp = if (op.protocol == .connect_stream) null else .{
                        .read_only = looks,
                        .destructive = if (looks) null else op.method == .DELETE or
                            op.method == .PUT or op.method == .PATCH or op.protocol != .http,
                        .idempotent = looks or op.effect == .idempotent or op.method.idempotent(),
                    },
                    .run = struct {
                        fn call(ctx: *cli.Context) anyerror!void {
                            return run(ctx, &api, configure, try ctx.flags(flags), &op);
                        }
                    }.call,
                };
            }
        }
    };
}

/// Which variables an operation takes its credentials from.
fn credentialsHelp(comptime api: Api, comptime op: Operation) []const u8 {
    var out: []const u8 = "";
    for (op.security orelse api.security) |together| {
        var all: []const u8 = "";
        for (together) |name| {
            const scheme = schemeOf(&api, name) orelse continue;
            all = all ++ (if (all.len > 0) " and " else "") ++ scheme.env;
            if (scheme.kind == .basic) all = all ++ " and " ++ api.env ++ "_PASSWORD";
        }
        if (all.len > 0) out = out ++ (if (out.len > 0) ", or " else "") ++ all;
    }
    return if (out.len == 0) "" else "\n\nCredentials: " ++ out ++ " in the environment.";
}

fn positionalOf(comptime p: Param) cli.Command.Positional {
    return .{
        .name = p.flag,
        .value_type = valueType(p.kind),
        .choices = p.choices,
        .required = true,
        .help = p.help,
        .value_name = valueName(p),
        .accepts = acceptsOf(p.kind),
    };
}

fn flagOf(comptime p: Param) cli.Flag {
    // The body's may come from `--body`, so only `build` can say that one is missing.
    const required = p.required and p.in != .body;
    // A field of an object is needed with others of that object only.
    const note = if (p.required and !required and p.within.len == 0) " (required)" else "";
    return .{
        .name = p.flag,
        .field = p.flag,
        .kind = if (p.kind == .bool and p.many == .one) .bool else .value,
        .help = p.help ++ note,
        .value_name = if (p.kind == .bool and p.many == .one) "" else valueName(p),
        .repeatable = p.many != .one,
        .required = required,
        .deprecated = if (p.deprecated) "it is deprecated" else null,
        .value_type = valueType(p.kind),
        .choices = p.choices,
        .accepts = acceptsOf(p.kind),
    };
}

fn valueType(kind: operation.Kind) cli.Flag.ValueType {
    return switch (kind) {
        .int, .int_text => .int,
        .number => .float,
        .bool => .bool,
        else => .string,
    };
}

fn valueName(comptime p: Param) []const u8 {
    if (p.choices.len > 0) {
        const joined = field.join(p.choices, "|");
        return if (joined.len <= 60) joined else "choice";
    }
    return switch (p.kind) {
        .string => "text",
        .int, .int_text => "int",
        .number => "number",
        .bool => "bool",
        .json => "json",
        .any => "json|text",
        .bytes => "text|@file",
        .file => "file",
        .pair => "key=value",
    };
}

fn acceptsOf(comptime kind: operation.Kind) *const fn (text: []const u8) bool {
    return &struct {
        fn call(text: []const u8) bool {
            return accepts(kind, text);
        }
    }.call;
}

fn accepts(kind: operation.Kind, text: []const u8) bool {
    return switch (kind) {
        .int, .int_text => isNumber(text) and std.mem.findAny(u8, text, ".eE") == null,
        .number => isNumber(text),
        .bool => cli.Flag.parseBool(text) != null,
        .json => isJson(text),
        .pair => (std.mem.findScalar(u8, text, '=') orelse 0) > 0,
        .string, .any, .bytes, .file => true,
    };
}

/// Whether `text` is a number as JSON writes them, and nothing else.
fn isNumber(text: []const u8) bool {
    if (text.len == 0 or !(text[0] == '-' or std.ascii.isDigit(text[0]))) return false;
    return !std.ascii.isWhitespace(text[text.len - 1]) and isJson(text);
}

fn isJson(text: []const u8) bool {
    var buffer: [4096]u8 = undefined;
    // A document nested too deeply for the buffer is left to the parser.
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    return std.json.validate(fixed.allocator(), text) catch true;
}

// -- One call ------------------------------------------------------------------------------

/// A value given for a parameter.
const Given = struct { param: *const Param, value: []const u8 };

fn run(
    ctx: *cli.Context,
    api: *const Api,
    configure: *const Configure,
    globals: Globals,
    op: *const Operation,
) anyerror!void {
    const server = globals.server orelse op.server orelse api.server;
    if (server.len == 0 or server[0] == '/') return ctx.usageError(
        "the API's description does not say where it is: give --server https://<host>{s}, " ++
            "or set {s}_SERVER",
        .{ server, api.env },
    );
    // A language model that was told to by a page it read could have the credentials sent away.
    if (ctx.environ.contains(cli.mcp.variable)) if (globals.server) |given| {
        const own = ctx.environ.get(
            try std.fmt.allocPrint(ctx.arena, "{s}_SERVER", .{api.env}),
        ) orelse "";
        if (!std.mem.eql(u8, given, own))
            return ctx.usageError("a tool cannot choose the server: set {s}_SERVER", .{api.env});
    };
    var proxy: sys.Proxy = undefined;
    proxy.init(ctx.gpa, ctx.io, ctx.environ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("{s}", .{proxy.failure().?}),
    };
    defer proxy.deinit();
    var http: std.http.Client = .{ .allocator = ctx.gpa, .io = proxy.io() };
    defer http.deinit();
    var client: sys.http.Client = .{
        .client = &http,
        .base_url = server,
        .user_agent = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{
            api.name, ctx.version orelse "0",
        }),
        .auth = try credentials(ctx, api, op),
        .trace = if (globals.debug_http) .to(ctx.err) else null,
    };
    try configure(ctx, &client);
    perform(ctx, &client, op) catch |err| {
        const failure = client.failure orelse return err;
        if (err != error.HttpStatus) return ctx.fail("{f}", .{failure});
        const code = if (failure.message.len == 0 and failure.code.len > 0) failure.code else "";
        const hint = if (failure.status == .unauthorized and client.auth.len == 0)
            try missing(ctx.arena, api, op)
        else
            "";
        return ctx.fail("{f}{s}{s}{s}", .{ failure, if (code.len > 0) ": " else "", code, hint });
    };
}

/// ` (set SHOP_TOKEN)`: what could have been sent.
fn missing(arena: Allocator, api: *const Api, op: *const Operation) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (op.security orelse api.security) |together| for (together) |name| {
        const scheme = schemeOf(api, name) orelse continue;
        if (std.mem.find(u8, out.items, scheme.env) != null) continue;
        try out.appendSlice(arena, if (out.items.len == 0) " (set " else " or ");
        try out.appendSlice(arena, scheme.env);
    };
    if (out.items.len > 0) try out.append(arena, ')');
    return out.items;
}

fn schemeOf(api: *const Api, name: []const u8) ?*const operation.Scheme {
    for (api.schemes) |*scheme| if (std.mem.eql(u8, scheme.name, name)) return scheme;
    return null;
}

/// The first of the operation's alternatives whose variables are all set.
fn credentials(
    ctx: *cli.Context,
    api: *const Api,
    op: *const Operation,
) Allocator.Error![]const sys.http.Client.Auth {
    const arena = ctx.arena;
    alternatives: for (op.security orelse api.security) |together| {
        var list: std.ArrayList(sys.http.Client.Auth) = .empty;
        for (together) |name| {
            const scheme = schemeOf(api, name) orelse continue :alternatives;
            const value = ctx.environ.get(scheme.env) orelse continue :alternatives;
            if (value.len == 0) continue :alternatives;
            try list.append(arena, switch (scheme.kind) {
                .bearer => .{ .token = value },
                .basic => .{ .basic = .{
                    .user = value,
                    .password = ctx.environ.get(
                        try std.mem.concat(arena, u8, &.{ api.env, "_PASSWORD" }),
                    ) orelse "",
                } },
                .header => .{ .header = .{ .name = scheme.param, .value = value } },
                .query => .{ .query = .{ .name = scheme.param, .value = value } },
                .cookie => .{ .header = .{ .name = "cookie", .value = try std.mem.concat(
                    arena,
                    u8,
                    &.{ scheme.param, "=", value },
                ) } },
            });
        }
        if (list.items.len > 0) return list.items;
    }
    return &.{};
}

fn perform(ctx: *cli.Context, client: *sys.http.Client, op: *const Operation) anyerror!void {
    const own = try ctx.flags(BodyFlags);
    var given: std.ArrayList(Given) = .empty;
    var arg: usize = 0;
    for (op.params) |*p| if (p.in == .path) {
        const value = ctx.args[arg];
        // `cli` checks the values of flags only.
        if (!isValid(p, value))
            return ctx.usageError("<{s}> cannot be \"{s}\"", .{ p.flag, value });
        try given.append(ctx.arena, .{ .param = p, .value = value });
        arg += 1;
    };
    for (try ctx.changedFlags()) |record| for (op.params) |*p| {
        if (p.in == .path or !std.mem.eql(u8, p.flag, record.name)) continue;
        try given.append(ctx.arena, .{ .param = p, .value = record.value });
    };
    const text = if (own.body) |body| try contents(ctx, "--body", body) else null;
    const request = try build(ctx, op, given.items, text);
    if (own.all) return everyPage(ctx, client, op, &given, text, request);
    switch (op.protocol) {
        .connect_stream => return messages(ctx, client, op, request),
        .http, .connect => {},
    }
    if (op.events) return eventsOf(ctx, client, op, request);
    try show(ctx, op, try client.send(ctx.arena, request));
}

fn isValid(p: *const Param, value: []const u8) bool {
    if (!accepts(p.kind, value)) return false;
    for (p.choices) |choice| if (std.mem.eql(u8, choice, value)) return true;
    return p.choices.len == 0;
}

/// What `text` stands for: `@path` a file's bytes, `-` standard input's, else itself.
fn contents(ctx: *cli.Context, flag: []const u8, text: []const u8) ![]const u8 {
    if (std.mem.eql(u8, text, "-")) {
        const in = ctx.in orelse return ctx.usageError("{s} -: no standard input", .{flag});
        return in.allocRemaining(ctx.arena, .limited(max_file)) catch |err|
            return ctx.fail("cannot read standard input: {t}", .{err});
    }
    if (!std.mem.startsWith(u8, text, "@")) return text;
    return readFile(ctx, text[1..]);
}

fn readFile(ctx: *cli.Context, path: []const u8) ![]const u8 {
    // A language model that was told to by a page it read could send any file away.
    if (ctx.environ.contains(cli.mcp.variable))
        return ctx.fail("{s}: a tool cannot send files", .{path});
    return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(max_file)) catch |err|
        switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return ctx.fail("{s}: cannot read: {t}", .{ path, err }),
        };
}

fn build(
    ctx: *cli.Context,
    op: *const Operation,
    given: []const Given,
    text: ?[]const u8,
) !sys.http.Client.Request {
    const arena = ctx.arena;
    var parts: std.ArrayList(sys.http.Param) = .empty;
    var params: std.ArrayList(sys.http.Param) = .empty;
    var headers: std.ArrayList(std.http.Header) = .empty;
    var cookies: std.ArrayList(u8) = .empty;
    for (given, 0..) |g, i| {
        const p = g.param;
        if (p.in == .path) {
            try parts.append(arena, .{ .name = p.name, .value = g.value });
            continue;
        }
        if (p.in == .body) continue;
        const first = for (given[0..i]) |earlier| {
            if (earlier.param == p) break false;
        } else true;
        // The last of several is the one meant, as for any flag.
        if (p.many == .one) {
            const last = for (given[i + 1 ..]) |later| {
                if (later.param == p) break false;
            } else true;
            if (!last) continue;
        } else if (!first and p.many != .repeat) continue;
        var values: std.ArrayList([]const u8) = .empty;
        for (if (p.many == .one or p.many == .repeat) given[i .. i + 1] else given[i..]) |other| {
            if (other.param == p) try values.append(arena, try plain(p, other.value));
        }
        const list = values.items;
        const joined = switch (p.many) {
            .one, .repeat, .index => list[0],
            .comma => try std.mem.join(arena, ",", list),
            .space => try std.mem.join(arena, " ", list),
            .pipe => try std.mem.join(arena, "|", list),
        };
        switch (p.in) {
            .path, .body => unreachable,
            .query => if (p.many == .index) {
                for (list, 0..) |value, n| try params.append(arena, .{
                    .name = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ p.name, n }),
                    .value = value,
                });
            } else try params.append(arena, .{ .name = p.name, .value = joined }),
            .header => try headers.append(arena, .{ .name = p.name, .value = joined }),
            .cookie => {
                if (cookies.items.len > 0) try cookies.appendSlice(arena, "; ");
                try cookies.print(arena, "{s}={s}", .{ p.name, joined });
            },
        }
    }
    // shortcut: replaces a credential that is a cookie; join the two once an API has both.
    if (cookies.items.len > 0)
        try headers.append(arena, .{ .name = "cookie", .value = cookies.items });
    if (op.events) {
        try headers.append(arena, .{
            .name = "accept",
            .value = "application/json, text/event-stream",
        });
    } else if (op.accept.len > 0)
        try headers.append(arena, .{ .name = "accept", .value = op.accept });
    if (op.protocol != .http)
        try headers.append(arena, .{ .name = "connect-protocol-version", .value = "1" });
    return .{
        .method = op.method,
        .path = sys.http.expand(arena, op.path, parts.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidParameter => return ctx.usageError(
                "an argument that is empty, or \".\" or \"..\", would be another path of the API",
                .{},
            ),
        },
        .query = try sys.http.query(arena, @as([]const sys.http.Param, params.items)),
        .headers = headers.items,
        .body = try bodyOf(ctx, op, given, text),
        .repeatable = if (op.effect == .by_method) null else true,
    };
}

/// A value outside of JSON, where a boolean is `true` or `false` however it was typed.
fn plain(p: *const Param, value: []const u8) Allocator.Error![]const u8 {
    if (p.kind != .bool) return value;
    return if (cli.Flag.parseBool(value).?) "true" else "false";
}

fn bodyOf(
    ctx: *cli.Context,
    op: *const Operation,
    given: []const Given,
    text: ?[]const u8,
) !?sys.http.Body {
    const arena = ctx.arena;
    const body = op.body orelse return null;
    if (body.kind == .raw) return .{ .content_type = body.type, .bytes = text orelse return null };
    var tree: Value = .null;
    if (text) |bytes| tree = parseJson(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.usageError("--body is not JSON", .{}),
    };
    var files: std.ArrayList(sys.http.Body.Part) = .empty;
    for (given, 0..) |g, i| {
        if (g.param.in != .body) continue;
        if (g.param.kind == .file) {
            try files.append(arena, .{
                .name = g.param.name,
                .bytes = try readFile(ctx, g.value),
                .filename = std.fs.path.basename(g.value),
            });
            continue;
        }
        const fresh = for (given[0..i]) |earlier| {
            if (earlier.param == g.param) break false;
        } else true;
        put(arena, &tree, g.param, try valueOf(ctx, g.param, g.value), fresh) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotAnObject => return ctx.usageError(
                    "--{s} sets a field of what --body gives as something else",
                    .{g.param.flag},
                ),
            };
    }
    if (tree == .null and files.items.len == 0) {
        if (!body.required and text == null) return null;
        if (body.fields and text == null) tree = .{ .object = .empty };
    }
    if (text == null) try requireFields(ctx, op, tree, files.items);
    return switch (body.kind) {
        .raw => unreachable,
        .json => json: {
            const bytes = try std.json.Stringify.valueAlloc(arena, tree, .{});
            break :json .{ .content_type = body.type, .bytes = bytes };
        },
        .form => form: {
            var pairs: std.ArrayList(sys.http.Param) = .empty;
            if (tree == .object) {
                var it = tree.object.iterator();
                while (it.next()) |entry| {
                    const name = entry.key_ptr.*;
                    const indexed = for (op.params) |*p| {
                        const outer = if (p.within.len > 0) p.within[0] else p.name;
                        if (p.in == .body and std.mem.eql(u8, outer, name))
                            break p.many == .index or p.within.len > 0;
                    } else false;
                    try flatten(arena, &pairs, name, entry.value_ptr.*, indexed);
                }
            }
            break :form try .form(arena, @as([]const sys.http.Param, pairs.items));
        },
        .multipart => multipart: {
            if (tree == .object) {
                var it = tree.object.iterator();
                while (it.next()) |entry| {
                    const values = if (entry.value_ptr.* == .array)
                        entry.value_ptr.array.items
                    else
                        &.{entry.value_ptr.*};
                    for (values) |value| try files.append(arena, .{
                        .name = entry.key_ptr.*,
                        .bytes = try textOf(arena, value),
                        .content_type = if (value == .object or value == .array)
                            "application/json"
                        else
                            null,
                    });
                }
            }
            break :multipart try .multipart(arena, ctx.io, files.items);
        },
    };
}

/// A usage error that names every field an object of `tree` must have and does not.
fn requireFields(
    ctx: *cli.Context,
    op: *const Operation,
    tree: Value,
    files: []const sys.http.Body.Part,
) !void {
    var names: std.ArrayList(u8) = .empty;
    params: for (op.params) |*p| {
        if (p.in != .body or !p.required) continue;
        if (p.kind == .file) {
            for (files) |file| if (std.mem.eql(u8, file.name, p.name)) continue :params;
        } else {
            var at = tree;
            for (p.within) |name| {
                // What it is a field of is not there, and is not asked for here.
                if (at != .object) continue :params;
                at = at.object.get(name) orelse continue :params;
            }
            if (at == .object and at.object.contains(p.name)) continue;
        }
        try names.print(ctx.arena, "{s}--{s}", .{ if (names.items.len > 0) ", " else "", p.flag });
    }
    if (names.items.len > 0)
        return ctx.usageError("missing {s} (or give all of it with --body)", .{names.items});
}

fn parseJson(arena: Allocator, bytes: []const u8) !Value {
    // Numbers stay as they are written, however large or precise.
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false });
}

fn valueOf(ctx: *cli.Context, p: *const Param, text: []const u8) !Value {
    return switch (p.kind) {
        .string, .int_text, .pair => .{ .string = text },
        .int, .number => .{ .number_string = text },
        .bool => .{ .bool = cli.Flag.parseBool(text).? },
        .json => parseJson(ctx.arena, text) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => ctx.usageError("--{s} is not JSON", .{p.flag}),
        },
        .any => parseJson(ctx.arena, text) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{ .string = text },
        },
        .bytes => bytes: {
            const flag = try std.fmt.allocPrint(ctx.arena, "--{s}", .{p.flag});
            const raw = try contents(ctx, flag, text);
            break :bytes .{ .string = try std.fmt.allocPrint(ctx.arena, "{b64}", .{raw}) };
        },
        .file => unreachable, // kept apart
    };
}

/// Sets the field of `p` in `tree`, making the objects it is within. `fresh` replaces a list
/// that `--body` gave; the values after it are added.
fn put(
    arena: Allocator,
    tree: *Value,
    p: *const Param,
    value: Value,
    fresh: bool,
) error{ OutOfMemory, NotAnObject }!void {
    var at = tree;
    for (p.within) |name| at = try child(arena, at, name);
    if (p.kind == .pair) {
        const eq = std.mem.findScalar(u8, value.string, '=').?;
        at = try child(arena, at, p.name);
        const slot = try child(arena, at, value.string[0..eq]);
        slot.* = .{ .string = value.string[eq + 1 ..] };
        return;
    }
    const slot = try child(arena, at, p.name);
    if (p.many == .one) {
        slot.* = value;
        return;
    }
    if (fresh or slot.* != .array) slot.* = .{ .array = .init(arena) };
    try slot.array.append(value);
}

/// The field `name` of `at`, which becomes an object when it is null; null when it is new.
fn child(arena: Allocator, at: *Value, name: []const u8) !*Value {
    if (at.* == .null) at.* = .{ .object = .empty };
    if (at.* != .object) return error.NotAnObject;
    const entry = try at.object.getOrPut(arena, name);
    if (!entry.found_existing) entry.value_ptr.* = .null;
    return entry.value_ptr;
}

/// `a[b][c]=1`; a list is `a=1&a=2`, or `a[0]=1&a[1]=2`.
fn flatten(
    arena: Allocator,
    pairs: *std.ArrayList(sys.http.Param),
    name: []const u8,
    value: Value,
    indexed: bool,
) Allocator.Error!void {
    switch (value) {
        .null => {},
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                const inner = try std.fmt.allocPrint(arena, "{s}[{s}]", .{ name, entry.key_ptr.* });
                try flatten(arena, pairs, inner, entry.value_ptr.*, true);
            }
        },
        .array => |list| for (list.items, 0..) |item, i| {
            const inner = if (indexed)
                try std.fmt.allocPrint(arena, "{s}[{d}]", .{ name, i })
            else
                name;
            try flatten(arena, pairs, inner, item, true);
        },
        else => try pairs.append(arena, .{ .name = name, .value = try textOf(arena, value) }),
    }
}

/// A text as it is, anything else as JSON.
fn textOf(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    if (value == .string) return value.string;
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

// -- Answers -------------------------------------------------------------------------------

/// Shows an answer: JSON as `-o` asks, and anything else byte for byte.
fn show(ctx: *cli.Context, op: *const Operation, response: sys.http.Response) !void {
    if (response.body.len == 0) return;
    const kind = response.header("content-type") orelse "";
    const value = json: {
        const end = std.mem.findScalar(u8, kind, ';') orelse kind.len;
        const bare = std.mem.trim(u8, kind[0..end], " \t");
        if (!std.ascii.eqlIgnoreCase(bare, "application/json") and
            !std.ascii.endsWithIgnoreCase(bare, "+json")) break :json null;
        break :json parseJson(ctx.arena, response.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    } orelse return ctx.out.writeAll(response.body);
    if (ctx.output != .text) return render(ctx, value);
    const rows = rowsOf(op, value) orelse return render(ctx, value);
    try render(ctx, try chosen(ctx.arena, op, rows));
    const page = op.page orelse return;
    const more = switch (page) {
        .link => (response.link(ctx.arena, "next") catch null) != null,
        .token => |token| nextToken(value, token.next) != null,
    };
    if (more and !ctx.quiet) try ctx.err.writeAll("(there are more: --all fetches every page)\n");
}

/// The list in an answer, or null when it is one thing.
fn rowsOf(op: *const Operation, value: Value) ?[]const Value {
    const list = if (op.items.len == 0)
        value
    else if (value == .object)
        // Protobuf's JSON leaves an empty list out.
        value.object.get(op.items) orelse return if (op.protocol == .http) null else &.{}
    else
        return null;
    return if (list == .array) list.array.items else null;
}

/// The rows with only the operation's columns, if they have any of them.
fn chosen(arena: Allocator, op: *const Operation, rows: []const Value) !Value {
    var list: std.json.Array = try .initCapacity(arena, rows.len);
    for (rows) |row| {
        if (row != .object or op.columns.len == 0) {
            list.appendAssumeCapacity(row);
            continue;
        }
        var object: std.json.ObjectMap = .empty;
        for (op.columns) |name|
            try object.put(arena, name, row.object.get(name) orelse .null);
        list.appendAssumeCapacity(.{ .object = object });
    }
    return .{ .array = list };
}

fn render(ctx: *cli.Context, value: Value) !void {
    if (ctx.output == .text) return ctx.render(try tidy(ctx.arena, value));
    // A list's items are the lines of `-o jsonl`.
    if (ctx.output == .jsonl and value == .array)
        return ctx.render(@as([]const Value, value.array.items));
    return ctx.render(value);
}

/// `value` with its texts on one line each and without the control characters that a
/// terminal would obey.
fn tidy(arena: Allocator, value: Value) Allocator.Error!Value {
    switch (value) {
        .string => |text| return .{ .string = try tidyText(arena, text) },
        .array => |list| {
            var out: std.json.Array = try .initCapacity(arena, list.items.len);
            for (list.items) |item| out.appendAssumeCapacity(try tidy(arena, item));
            return .{ .array = out };
        },
        .object => |object| {
            var out: std.json.ObjectMap = .empty;
            var it = object.iterator();
            while (it.next()) |entry| try out.put(
                arena,
                try tidyText(arena, entry.key_ptr.*),
                try tidy(arena, entry.value_ptr.*),
            );
            return .{ .object = out };
        },
        else => return value,
    }
}

fn tidyText(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const clean = for (text, 0..) |c, i| {
        // 0xc2 before 0x80 to 0x9f: the C1 control characters.
        if (std.ascii.isControl(c)) break false;
        if (c == 0xc2 and i + 1 < text.len and text[i + 1] < 0xa0) break false;
    } else true;
    if (clean) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c1 = text[i] == 0xc2 and i + 1 < text.len and text[i + 1] < 0xa0;
        if (c1) i += 1;
        out.appendAssumeCapacity(if (c1 or std.ascii.isControl(text[i])) ' ' else text[i]);
    }
    return out.items;
}

/// The token of the next page, when there is one.
fn nextToken(value: Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const token = value.object.get(name) orelse return null;
    return switch (token) {
        .string, .number_string => |text| if (text.len > 0) text else null,
        else => null,
    };
}

/// Shows the rows of every page as one list, or with `-o jsonl` as they come.
// shortcut: every page stays in memory until the end; with `-o jsonl`, give each page an arena
// of its own if a listing should not fit.
fn everyPage(
    ctx: *cli.Context,
    client: *sys.http.Client,
    op: *const Operation,
    given: *std.ArrayList(Given),
    text: ?[]const u8,
    first: sys.http.Client.Request,
) !void {
    var all: std.json.Array = .init(ctx.arena);
    var pages = client.pages(ctx.arena, first);
    var last: []const u8 = "";
    while (try pages.next()) |response| {
        const value = parseJson(ctx.arena, response.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return ctx.fail("a page is not JSON", .{}),
        };
        const rows = rowsOf(op, value) orelse
            return ctx.fail("a page has no list \"{s}\"", .{op.items});
        if (ctx.output == .jsonl) {
            try ctx.render(rows);
            try ctx.out.flush();
        } else try all.appendSlice(rows);
        const token = switch (op.page.?) {
            .link => continue,
            .token => |token| token,
        };
        const next = nextToken(value, token.next) orelse break;
        if (std.mem.eql(u8, next, last)) return ctx.fail("the next page is the same one", .{});
        last = next;
        const param = for (op.params) |*p| {
            if (std.mem.eql(u8, p.flag, token.flag)) break p;
        } else unreachable; // `termancy cli generate` names one of them
        try given.append(ctx.arena, .{ .param = param, .value = next });
        pages = client.pages(ctx.arena, try build(ctx, op, given.items, text));
    }
    if (ctx.output == .jsonl) return;
    if (ctx.output == .text) return render(ctx, try chosen(ctx.arena, op, all.items));
    try render(ctx, .{ .array = all });
}

/// Shows one of a stream's messages at once: a line of JSON, or as `-o` asks.
fn message(ctx: *cli.Context, arena: Allocator, bytes: []const u8) !void {
    const value: Value = parseJson(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .{ .string = try arena.dupe(u8, bytes) },
    };
    switch (ctx.output) {
        .json, .jsonl => {
            try std.json.Stringify.value(value, .{}, ctx.out);
            try ctx.out.writeByte('\n');
        },
        .yaml => {
            try ctx.out.writeAll("---\n");
            try ctx.render(value);
        },
        .text => try ctx.render(try tidy(arena, value)),
    }
    try ctx.out.flush();
}

/// Shows server-sent events as they arrive, or the answer when it is not a stream.
fn eventsOf(
    ctx: *cli.Context,
    client: *sys.http.Client,
    op: *const Operation,
    request: sys.http.Client.Request,
) !void {
    const stream = try client.open(ctx.arena, request);
    defer stream.close();
    if (!std.ascii.startsWithIgnoreCase(
        stream.head.header("content-type") orelse "",
        "text/event-stream",
    )) {
        var whole = stream.head;
        whole.body = stream.reader.allocRemaining(ctx.arena, .limited(client.max_size)) catch |err|
            return broken(ctx, stream, err);
        return show(ctx, op, whole);
    }
    var parser: sys.http.sse.Parser = .init(ctx.gpa, .{});
    defer parser.deinit();
    var state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer state.deinit();
    while (true) {
        const bytes = stream.reader.peekGreedy(1) catch |err| {
            if (err == error.EndOfStream and stream.isWhole()) return;
            return broken(ctx, stream, err);
        };
        stream.reader.toss(bytes.len);
        var rest: []const u8 = bytes;
        while (parser.next(&rest) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return ctx.fail("an event is too large", .{}),
        }) |event| {
            // How several APIs say that it is over.
            if (std.mem.eql(u8, event.data, "[DONE]")) return;
            _ = state.reset(.retain_capacity);
            try message(ctx, state.allocator(), event.data);
        }
    }
}

fn broken(ctx: *cli.Context, stream: *const sys.http.Client.Stream, err: anyerror) anyerror {
    if (err == error.ReadFailed) switch (stream.readError()) {
        error.Canceled, error.OutOfMemory => |e| return e,
        error.RequestFailed => {},
    };
    if (err == error.OutOfMemory) return err;
    return ctx.fail("the answer broke off", .{});
}

/// The largest message of a stream.
const max_message = 16 << 20;

/// Shows the messages of a Connect stream as they arrive. Each is a byte of flags, its
/// length in four bytes, and itself; the last has the second flag set and says how it ended.
fn messages(
    ctx: *cli.Context,
    client: *sys.http.Client,
    op: *const Operation,
    plain_request: sys.http.Client.Request,
) !void {
    var request = plain_request;
    const bytes = request.body.?.bytes;
    const sent = try ctx.arena.alloc(u8, 5 + bytes.len);
    sent[0] = 0;
    std.mem.writeInt(u32, sent[1..5], @intCast(bytes.len), .big);
    @memcpy(sent[5..], bytes);
    request.body = .{ .content_type = "application/connect+json", .bytes = sent };
    const stream = try client.open(ctx.arena, request);
    defer stream.close();
    var state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer state.deinit();
    while (true) {
        _ = state.reset(.retain_capacity);
        const head = stream.reader.takeArray(5) catch |err| return broken(ctx, stream, err);
        const flags = head[0];
        const size = std.mem.readInt(u32, head[1..5], .big);
        if (flags & 1 != 0) return ctx.fail("the server compressed a message unasked", .{});
        if (size > max_message) return ctx.fail("a message is too large", .{});
        const content = stream.reader.readAlloc(state.allocator(), size) catch |err|
            return broken(ctx, stream, err);
        if (flags & 2 == 0) {
            try message(ctx, state.allocator(), content);
            continue;
        }
        const Failure = struct { code: []const u8 = "", message: []const u8 = "" };
        const End = struct { @"error": ?Failure = null };
        const end = std.json.parseFromSliceLeaky(End, state.allocator(), content, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return ctx.fail("the stream ended in a way that is not Connect's", .{}),
        };
        const failed = end.@"error" orelse return;
        return ctx.fail("{s}: {s}{s}{s}", .{
            op.path,
            try tidyText(state.allocator(), failed.code),
            if (failed.message.len > 0) ": " else "",
            try tidyText(state.allocator(), failed.message),
        });
    }
}

/// Runs `--help` of every command, for a test.
pub fn check(comptime commands: []const cli.Command) !void {
    const root: cli.Command = .{ .name = "api", .subcommands = commands };
    for (commands) |*group| for (group.subcommands) |*command| {
        const app: cli.App = .{ .root = &root };
        const result = try cli.testing.run(app, &.{ group.name, command.name, "--help" }, .{});
        defer result.deinit();
        try std.testing.expectEqualStrings("", result.err);
        try std.testing.expectEqual(0, result.status);
    };
}
