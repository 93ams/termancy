//! Runs the commands of `operations.zig` as native gRPC: messages of protobuf's over HTTP/2,
//! with `sys.grpc.Client`. What is typed, and what is shown, is what `runtime.zig` has: JSON,
//! which `schema.zig` tells how to turn into those messages and back.
//!
//! A method that takes a stream of messages reads them from `--body`: `@file`, or standard
//! input, a line of JSON for each. They are sent as they come, and answers shown as they come.
//!
//! Written by `termancy cli generate`, which refuses to replace it once it is edited.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const cli = @import("cli");
const sys = @import("sys");
const operation = @import("operation.zig");
const runtime = @import("runtime.zig");
const schema = &@import("schema.zig").schema;
const Api = operation.Api;
const Operation = operation.Operation;
const Codec = sys.protobuf.Codec;

/// Changes the client before a call: `src/client.zig`.
pub const Configure = fn (ctx: *cli.Context, client: *sys.grpc.Client) anyerror!void;

/// The commands of `api`.
pub fn Commands(
    comptime api: Api,
    comptime configure: Configure,
    comptime login: ?*const runtime.Login,
) type {
    return runtime.CommandsBy(api, login, struct {
        fn call(ctx: *cli.Context, globals: runtime.Globals, op: *const Operation) anyerror!void {
            return run(ctx, &api, configure, login, globals, op);
        }
    }.call);
}

fn run(
    ctx: *cli.Context,
    api: *const Api,
    configure: *const Configure,
    login: ?*const runtime.Login,
    globals: runtime.Globals,
    op: *const Operation,
) anyerror!void {
    const server = try runtime.serverOf(ctx, api, globals, op);
    var connection: runtime.Connection = undefined;
    try connection.open(ctx);
    defer connection.close();
    var channel: sys.grpc.Channel = .{
        .gpa = ctx.gpa,
        .io = connection.proxy.io(),
        .url = server,
        .tls = &sys.grpc.tls,
    };
    defer channel.deinit();
    var client: sys.grpc.Client = .{
        .channel = &channel,
        .user_agent = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{
            api.name, ctx.version orelse "0",
        }),
        .auth = try runtime.authOf(ctx, api, op, login, &connection.http),
        .compression = &sys.grpc.gzip,
        .trace = if (globals.debug_http) .to(ctx.err) else null,
    };
    try configure(ctx, &client);
    perform(ctx, &client, op) catch |err| {
        if (login) |l| {
            const explained = l.explain(ctx, err);
            if (explained != err) return explained;
        }
        const failure = client.failure orelse return err;
        const hint = if (failure.code == .unauthenticated and client.auth.len == 0)
            try runtime.missing(ctx.arena, api, op, login)
        else
            "";
        return ctx.fail("{f}{s}", .{ failure, hint });
    };
}

fn perform(ctx: *cli.Context, client: *sys.grpc.Client, op: *const Operation) anyerror!void {
    const own = try ctx.flags(runtime.BodyFlags);
    const method = op.grpc.?;
    if (method.client_streaming) return converse(ctx, client, op, own.body orelse "-");
    var given = try runtime.givenTo(ctx, op);
    const text = if (own.body) |body| try runtime.contents(ctx, "--body", body) else null;
    if (method.server_streaming) {
        const stream = try client.open(ctx.arena, request(op));
        defer stream.close();
        _ = try stream.send(try messageOf(ctx, op, given.items, text));
        try stream.finish();
        return showAll(ctx, stream, op);
    }
    if (own.all) return everyPage(ctx, client, op, &given, text);
    const value = try exchange(ctx, client, op, given.items, text);
    if (ctx.output != .text) return runtime.render(ctx, value);
    const rows = runtime.rowsOf(op, value) orelse return runtime.render(ctx, value);
    try runtime.render(ctx, try runtime.chosen(ctx.arena, op, rows));
    if (op.page) |page| if (runtime.nextToken(value, page.token.next) != null and !ctx.quiet)
        try ctx.err.writeAll("(there are more: --all fetches every page)\n");
}

fn request(op: *const Operation) sys.grpc.Client.Request {
    return .{ .path = op.path, .repeatable = op.effect != .by_method };
}

/// The message that the flags and `--body` make.
fn messageOf(
    ctx: *cli.Context,
    op: *const Operation,
    given: []const runtime.Given,
    text: ?[]const u8,
) ![]const u8 {
    const body = try runtime.bodyOf(ctx, op, given, text);
    var codec: Codec = .{ .schema = schema, .arena = ctx.arena };
    return encode(&codec, op, if (body) |b| b.bytes else "{}") catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => ctx.usageError("{s}", .{try runtime.tidyText(ctx.arena, codec.problem)}),
    };
}

/// `json` as the message that `op` takes; `codec.problem` says why not.
fn encode(
    codec: *Codec,
    op: *const Operation,
    json: []const u8,
) error{ OutOfMemory, InvalidValue }![]const u8 {
    const value = runtime.parseJson(codec.arena, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            codec.problem = "it is not JSON";
            return error.InvalidValue;
        },
    };
    return codec.encode(codec.typeNamed(op.grpc.?.input).?, value);
}

/// The JSON of a message that `op` answered with.
fn decode(ctx: *cli.Context, arena: Allocator, op: *const Operation, bytes: []const u8) ![]u8 {
    var codec: Codec = .{ .schema = schema, .arena = arena };
    const kind = codec.typeNamed(op.grpc.?.output).?;
    const value = codec.decode(kind, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("{s}: the answer is not a {s}", .{ op.path, op.grpc.?.output }),
    };
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn exchange(
    ctx: *cli.Context,
    client: *sys.grpc.Client,
    op: *const Operation,
    given: []const runtime.Given,
    text: ?[]const u8,
) !std.json.Value {
    const message = try messageOf(ctx, op, given, text);
    const answer = try client.unary(ctx.arena, request(op), message);
    return runtime.parseJson(ctx.arena, try decode(ctx, ctx.arena, op, answer));
}

/// Shows the rows of every page as one list, or with `-o jsonl` as they come.
/// shortcut: all of them are in memory until the last; forget each page once it is shown.
fn everyPage(
    ctx: *cli.Context,
    client: *sys.grpc.Client,
    op: *const Operation,
    given: *std.ArrayList(runtime.Given),
    text: ?[]const u8,
) !void {
    const token = op.page.?.token;
    const param = for (op.params) |*p| {
        if (std.mem.eql(u8, p.flag, token.flag)) break p;
    } else unreachable; // `termancy cli generate` names one of them
    var all: std.json.Array = .init(ctx.arena);
    var last: []const u8 = "";
    const own = given.items.len;
    while (true) {
        const value = try exchange(ctx, client, op, given.items, text);
        const rows = runtime.rowsOf(op, value) orelse
            return ctx.fail("a page has no list \"{s}\"", .{op.items});
        if (ctx.output == .jsonl) {
            try ctx.render(rows);
            try ctx.out.flush();
        } else try all.appendSlice(rows);
        const next = runtime.nextToken(value, token.next) orelse break;
        if (std.mem.eql(u8, next, last)) return ctx.fail("the next page is the same one", .{});
        last = next;
        given.shrinkRetainingCapacity(own);
        try given.append(ctx.arena, .{ .param = param, .value = next });
    }
    if (ctx.output == .jsonl) return;
    if (ctx.output == .text)
        return runtime.render(ctx, try runtime.chosen(ctx.arena, op, all.items));
    try runtime.render(ctx, .{ .array = all });
}

/// Shows the messages of a stream as they arrive.
fn showAll(
    ctx: *cli.Context,
    stream: *sys.grpc.Client.Call,
    op: *const Operation,
) anyerror!void {
    var state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer state.deinit();
    while (try stream.receive(state.allocator())) |bytes| {
        try runtime.message(ctx, state.allocator(), try decode(ctx, state.allocator(), op, bytes));
        _ = state.reset(.retain_capacity);
    }
}

/// Sends the messages of `body` as they come, and shows what is answered meanwhile.
fn converse(
    ctx: *cli.Context,
    client: *sys.grpc.Client,
    op: *const Operation,
    body: []const u8,
) !void {
    var whole: Io.Reader = undefined;
    const in = if (!std.mem.eql(u8, body, "-")) text: {
        whole = .fixed(try runtime.contents(ctx, "--body", body));
        break :text &whole;
    } else ctx.in orelse return ctx.usageError("--body -: no standard input", .{});
    const stream = try client.open(ctx.arena, request(op));
    defer stream.close();
    // Its own, as the context's is for the task that receives.
    var state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer state.deinit();
    var sender: Sender = .{ .arena = state.allocator(), .in = in, .stream = stream, .op = op };
    const Done = union(enum) { sent: anyerror!void, received: anyerror!void };
    var slots: [2]Done = undefined;
    var select: Io.Select(Done) = .init(ctx.io, &slots);
    // Standard input may never end, once the server has.
    defer while (select.cancel()) |_| {};
    try select.concurrent(.sent, Sender.run, .{&sender});
    try select.concurrent(.received, showAll, .{ ctx, stream, op });
    while (true) switch (try select.await()) {
        .received => |result| return result,
        .sent => |result| result catch |err| {
            if (sender.problem.len == 0) return err;
            return ctx.fail("message {d}: {s}", .{
                sender.count, try runtime.tidyText(ctx.arena, sender.problem),
            });
        },
    };
}

const Sender = struct {
    arena: Allocator,
    in: *Io.Reader,
    stream: *sys.grpc.Client.Call,
    op: *const Operation,
    /// Of the message being sent, from 1.
    count: usize = 0,
    problem: []const u8 = "",

    fn run(s: *Sender) anyerror!void {
        // Each message's memory, but for what it is refused for.
        var state: std.heap.ArenaAllocator = .init(s.arena);
        defer state.deinit();
        while (true) {
            _ = state.reset(.retain_capacity);
            var line: Io.Writer.Allocating = .init(state.allocator());
            const limit: Io.Limit = .limited(runtime.max_message);
            _ = s.in.streamDelimiterLimit(&line.writer, '\n', limit) catch |err| {
                if (err == error.StreamTooLong) s.problem = "it is too large";
                if (err == error.WriteFailed) return error.OutOfMemory;
                s.count += 1;
                return err;
            };
            const is_last = if (s.in.takeByte()) |_| false else |err| switch (err) {
                error.EndOfStream => true,
                error.ReadFailed => |e| return e,
            };
            if (std.mem.trim(u8, line.written(), " \t\r").len > 0) {
                s.count += 1;
                var codec: Codec = .{ .schema = schema, .arena = state.allocator() };
                const bytes = encode(&codec, s.op, line.written()) catch |err| {
                    if (err == error.InvalidValue) s.problem = try s.arena.dupe(u8, codec.problem);
                    return err;
                };
                // The one that receives says why.
                if (!try s.stream.send(bytes)) return;
            }
            if (is_last) return s.stream.finish();
        }
    }
};
