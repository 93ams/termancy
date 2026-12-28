//! MCP's Streamable HTTP transport: one endpoint that takes a JSON-RPC message per POST and
//! answers with JSON, or with server-sent events when there is progress to tell or the
//! answer takes a while. It carries messages and knows no tools: `cli.mcp.serveOver` serves
//! an app's commands over it.
//!
//! ```zig
//! var server: sys.mcp.Server = try .listen(ctx.io, .{ .address = flags.listen });
//! defer server.deinit(ctx.io);
//! try ctx.err.print("{f}\n", .{server}); // the URL and, unless you gave one, the token
//! try ctx.err.flush();
//! try cli.mcp.serveOver(ctx, .{}, &server);
//! ```
//!
//! What it serves starts processes, so nothing of a message is looked at before the request
//! has passed, in this order:
//!
//! 1. A free connection of `max_connections`, and the head within `request_timeout`.
//! 2. `Host` is an address, `localhost`, or one of `hosts`, and `Origin`, which browsers send,
//!    is the same host: neither another site's page nor a name rebound to this address gets in.
//! 3. No more than `rate` from its address.
//! 4. The bearer token, compared in constant time, or `Auth.custom`. Only the header counts:
//!    a token in the URL would end up in logs.
//! 5. The path, POST, JSON in, both forms of answer accepted, and at most `max_body` bytes.
//! 6. The headers that repeat what the message says say the same (`Mcp-Method` and the rest),
//!    since a proxy may have decided by them.
//!
//! `Options.audit` is told of each request, refused or not.
//!
//! A client that hangs up cancels its call. For revisions before 2026-07-28, whose streams
//! could be resumed, that is stricter than their text; `notifications/cancelled` works too.
//! Off the loopback (`Options.loopback_only`), set `Options.tls`, or put a proxy that adds TLS in front, and its name in
//! `hosts`. There is no CORS: pages of other origins are refused, not invited.

const std = @import("std");
const download = @import("../distribution/download.zig");
const alone = @import("../system/listen.zig");
const web = @import("../web/Server.zig");
const Https = @import("../tls/Https.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const http = std.http;
const assert = std.debug.assert;

const Server = @This();

listener: Io.net.Server,
options: Options,
/// The one made for `Auth.new_token`.
made: ?[32]u8,

pub const Options = struct {
    /// The loopback with a free port. On any other address, whoever reaches it and has the
    /// token, which crosses the network as it is without `tls`, can call the tools.
    address: Io.net.IpAddress = .{ .ip4 = .loopback(0) },
    /// `listen` refuses any other `address`, such as one that a flag or a variable gave.
    loopback_only: bool = true,
    path: []const u8 = "/mcp",
    auth: Auth = .new_token,
    /// Serve HTTPS: `sys.tls.https(&identity)`. The certificate's names may be in `Host`.
    tls: ?Https = null,
    /// Names a request may have in `Host`, without the port, beside `localhost` and
    /// addresses: the public name when a proxy passes it on.
    hosts: []const []const u8 = &.{},
    max_body: usize = 4 << 20,
    /// Open at once, each with at most one message; past that, 503. Keep it above the calls
    /// that may run (`cli.mcp.Options.max_calls`).
    max_connections: u32 = 64,
    /// For a request to arrive, head and body.
    request_timeout: Io.Duration = .fromSeconds(30),
    /// For the client to take a piece of the answer.
    write_timeout: Io.Duration = .fromSeconds(30),
    /// A stream with nothing to say says so this often, for proxies that drop idle ones.
    keep_alive: Io.Duration = .fromSeconds(15),
    /// The most requests from one address (of IPv6, one /64); past that, 429 and when to come
    /// back. Behind a proxy all come from the proxy's. Null for no limit.
    rate: ?Rate = .{},
    /// Told of each request once it is over, and of connections that sent none in time.
    audit: ?Audit = null,
};

/// `requests` at once, and as many again over each `per`, evenly.
pub const Rate = struct {
    /// At least 1.
    requests: u32 = 600,
    per: Io.Duration = .fromSeconds(60),
};

pub const Audit = struct {
    context: ?*anyopaque = null,
    /// Called from several tasks at once; the connection counts as open until it returns.
    /// `entry` is valid until then.
    record: *const fn (context: ?*anyopaque, io: Io, entry: *const Entry) void,

    /// What was asked for is the client's text: escape it (`std.json`, `std.zig.fmtString`)
    /// before a log or a terminal. The arguments of a call are left out, for the secrets that
    /// may be in them.
    pub const Entry = struct {
        /// The proxy's, behind one.
        remote: Io.net.IpAddress,
        /// What `Auth.custom` called them (`Verdict.allow_as`).
        caller: ?[]const u8,
        /// The JSON-RPC method; null for a request refused before its message was read.
        method: ?[]const u8,
        /// The tool, prompt, or resource.
        name: ?[]const u8,
        /// The answer's; null when the client was gone or too slow for one. A tool that ran and
        /// failed is `.ok`, as the protocol has it.
        status: ?http.Status,
        /// The JSON-RPC error answered with.
        code: ?i32,
        /// Stopped before it was done: canceled, hung up on, or the server ended.
        canceled: bool,
        /// From the connection to the end of the answer.
        duration: Io.Duration,
    };
};

/// Who may call.
pub const Auth = union(enum) {
    /// Whoever has the token made at the start; `format` shows it.
    new_token,
    /// Whoever has this one. Visible ASCII; never shown.
    token: []const u8,
    /// Whoever your own check lets in: tokens of an authorization server, say, whose
    /// signature, expiry, and audience it must then check.
    custom: Custom,
};

pub const Custom = struct {
    context: ?*anyopaque = null,
    /// Called from several tasks at once. `request` is valid until it returns, and its body
    /// has not been read.
    check: *const fn (context: ?*anyopaque, io: Io, request: *const http.Server.Request) Verdict,
};

pub const Verdict = union(enum) {
    allow,
    /// `allow`, and who it is, for `Audit.Entry.caller`; copied.
    allow_as: []const u8,
    /// 401, with this as `WWW-Authenticate`: `Bearer resource_metadata="https://..."`.
    unauthorized: []const u8,
    /// 403: known, and not allowed.
    forbidden,
};

/// Listens, so that the port is known before `serve`.
pub fn listen(
    io: Io,
    options: Options,
) (error{ InvalidToken, NotLoopback } || Io.net.IpAddress.ListenError)!Server {
    if (options.rate) |rate| assert(rate.requests > 0);
    if (options.loopback_only and !web.isLoopback(options.address)) return error.NotLoopback;
    if (options.auth == .token) {
        if (options.auth.token.len == 0) return error.InvalidToken;
        for (options.auth.token) |c| if (c <= ' ' or c > '~') return error.InvalidToken;
    }
    return .{
        .listener = try alone.listen(io, options.address),
        .options = options,
        .made = if (options.auth == .new_token) web.newToken(io) else null,
    };
}

pub fn deinit(server: *Server, io: Io) void {
    server.listener.deinit(io);
}

/// The URL and, on a line of its own, the header with the token if it was made here. For the
/// person who starts the server, not for a log.
pub fn format(server: Server, w: *Io.Writer) Io.Writer.Error!void {
    try web.writeOrigin(w, server.listener.socket.address, server.options.tls);
    try w.writeAll(server.options.path);
    if (server.made) |token| try w.print("\nAuthorization: Bearer {s}", .{&token});
}

/// Serves until canceled, which cancels the calls that run. `host` has
///
/// ```zig
/// fn handle(host, arena: Allocator, message: std.json.Value, version: ?[]const u8,
///     notices: *Io.Writer) !Answer
/// ```
///
/// where `Answer` has `message: ?[]const u8`, one JSON-RPC message on one line, and
/// `code: ?i32`, that of an error. It is called from several tasks at once, writes each
/// notification to `notices` as a line and flushes it, and returns `error.Canceled` when
/// canceled.
pub fn serve(server: *Server, gpa: Allocator, io: Io, host: anytype) !void {
    const Host = @TypeOf(host);
    const handler: Handler = .{ .context = @ptrCast(host), .handle = struct {
        fn handle(
            context: *anyopaque,
            arena: Allocator,
            message: Value,
            version: ?[]const u8,
            notices: *Io.Writer,
        ) anyerror!Answer {
            const h: Host = @ptrCast(@alignCast(context));
            const answer = try h.handle(arena, message, version, notices);
            return .{ .message = answer.message, .code = answer.code };
        }
    }.handle };
    var shared: Shared = .{
        .gpa = gpa,
        .io = io,
        .options = &server.options,
        .token = switch (server.options.auth) {
            .new_token => &server.made.?,
            .token => |token| token,
            .custom => "",
        },
        .handler = handler,
    };
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        const stream = server.listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            // Calls that end free some.
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                try io.sleep(.fromMilliseconds(100), .awake);
                continue;
            },
            else => |e| return e,
        };
        if (web.takeSlot(&shared.connections, server.options.max_connections)) {
            if (group.concurrent(io, serveConnection, .{ &shared, stream })) continue else |_| {}
            _ = shared.connections.fetchSub(1, .release);
        }
        // Without a handshake, there is nothing to say it with.
        if (server.options.tls != null) {
            stream.close(io);
            continue;
        }
        // This fits a new socket's buffer, so it does not wait for the client.
        var writer = stream.writer(io, &.{});
        writer.interface.writeAll("HTTP/1.1 503 Service Unavailable\r\n" ++
            "connection: close\r\ncontent-length: 0\r\nretry-after: 1\r\n\r\n") catch {};
        const canceled = if (writer.err) |err| err == error.Canceled else false;
        stream.close(io);
        if (canceled) return error.Canceled;
    }
}

const Answer = struct { message: ?[]const u8, code: ?i32 };

const Handler = struct {
    context: *anyopaque,
    handle: *const fn (*anyopaque, Allocator, Value, ?[]const u8, *Io.Writer) anyerror!Answer,
};

/// What the connections of one `serve` share.
const Shared = struct {
    gpa: Allocator,
    io: Io,
    options: *const Options,
    token: []const u8,
    handler: Handler,
    connections: std.atomic.Value(u32) = .init(0),
    limiter: Limiter = .{},
    /// Over `running`.
    mutex: Io.Mutex = .init,
    /// Requests that `notifications/cancelled` may name: those of clients with a session.
    running: std.DoublyLinkedList = .{},

    fn cancel(shared: *Shared, session: []const u8, id: Value) void {
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        var node = shared.running.first;
        while (node) |n| : (node = n.next) {
            const exchange: *Exchange = @fieldParentPtr("node", n);
            if (!std.mem.eql(u8, exchange.session.?, session)) continue;
            if (!sameId(exchange.id.?, id)) continue;
            exchange.signal(.canceled);
        }
    }
};

/// Who has asked for how much lately.
const Limiter = struct {
    mutex: Io.Mutex = .init,
    /// The one with the least to answer for makes room for another.
    clients: [256]Client = @splat(.{}),

    const Client = struct {
        origin: ?alone.Origin = null,
        /// When all of `Rate.requests` are there again, in nanoseconds of the awake clock.
        full_at: i96 = std.math.minInt(i96),
    };

    /// Counts a request, or says how long until there is room for it.
    fn take(l: *Limiter, io: Io, rate: Rate, address: Io.net.IpAddress) ?Io.Duration {
        const origin: alone.Origin = .of(address);
        l.mutex.lockUncancelable(io);
        defer l.mutex.unlock(io);
        const now = Io.Clock.awake.now(io).nanoseconds;
        var client = &l.clients[0];
        for (&l.clients) |*c| {
            if (c.origin != null and std.meta.eql(c.origin.?, origin)) {
                client = c;
                break;
            }
            if (c.full_at < client.full_at) client = c;
        } else client.* = .{ .origin = origin };
        const full_at = @max(client.full_at, now) +
            @divTrunc(rate.per.nanoseconds, rate.requests);
        const over = full_at - now - rate.per.nanoseconds;
        if (over > 0) return .fromNanoseconds(over);
        client.full_at = full_at;
        return null;
    }
};

const revision_field = "io.modelcontextprotocol/protocolVersion";
const capabilities_field = "io.modelcontextprotocol/clientCapabilities";

/// More progress than this waiting for a slow client is dropped.
const max_waiting = 1 << 20;
const max_head = 16 << 10;

/// One request and its answer, a connection's only one: a second would hide that the client
/// has hung up.
const Exchange = struct {
    shared: *Shared,
    server: http.Server,
    remote: Io.net.IpAddress,
    request: http.Server.Request = undefined,
    arena: Allocator,

    /// Null until the request is found good, and if it never is.
    message: ?Value = null,
    id: ?Value = null,
    version: ?[]const u8 = null,
    session: ?[]const u8 = null,
    legacy: bool = false,
    /// The message has what 2026-07-28 wants in `_meta`.
    complete: bool = false,
    node: std.DoublyLinkedList.Node = .{},

    /// For `Options.audit`.
    caller: ?[]const u8 = null,
    status: ?http.Status = null,
    code: ?i32 = null,

    stream: http.BodyWriter = undefined,

    /// Over the rest.
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    /// Notifications, a line each; those up to `whole` are.
    queue: std.ArrayList(u8) = .empty,
    whole: usize = 0,
    /// The line being written would be too much: the rest of it is dropped too.
    dropping: bool = false,
    notices: Io.Writer = .{ .buffer = &.{}, .vtable = &.{
        .drain = drain,
        .flush = flush,
    } },
    done: bool = false,
    gone: bool = false,
    canceled: bool = false,
    answer: anyerror!Answer = undefined,

    fn signal(x: *Exchange, comptime what: enum { done, gone, canceled }) void {
        x.mutex.lockUncancelable(x.shared.io);
        defer x.mutex.unlock(x.shared.io);
        @field(x, @tagName(what)) = true;
        x.changed.broadcast(x.shared.io);
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const x: *Exchange = @alignCast(@fieldParentPtr("notices", w));
        x.mutex.lockUncancelable(x.shared.io);
        defer x.mutex.unlock(x.shared.io);
        var n: usize = 0;
        for (data, 0..) |bytes, i| for (0..if (i + 1 == data.len) splat else 1) |_| {
            n += bytes.len;
            if (x.dropping) continue;
            if (bytes.len > max_waiting - x.queue.items.len) {
                x.queue.shrinkRetainingCapacity(x.whole);
                x.dropping = true;
                continue;
            }
            x.queue.appendSlice(x.shared.gpa, bytes) catch return error.WriteFailed;
        };
        return n;
    }

    fn flush(w: *Io.Writer) Io.Writer.Error!void {
        const x: *Exchange = @alignCast(@fieldParentPtr("notices", w));
        x.mutex.lockUncancelable(x.shared.io);
        defer x.mutex.unlock(x.shared.io);
        x.dropping = false;
        x.whole = x.queue.items.len;
        x.changed.broadcast(x.shared.io);
    }

    /// Reads the request and checks it: `message` is there after, or it has been refused.
    fn receive(x: *Exchange) anyerror!void {
        const options = x.shared.options;
        x.request = web.receiveHead(&x.server) catch |err| switch (err) {
            error.HttpHeadersOversize => return x.bare(.request_header_fields_too_large),
            error.HttpHeadersInvalid, error.HttpRequestTruncated => return x.bare(.bad_request),
            else => |e| return e,
        };
        const request = &x.request;
        const head = &request.head;

        const host = x.header("host") catch null;
        if (host == null or !(web.hostIsOurs(request, options.tls) or listed(options.hosts, host.?)))
            return x.refuse(.misdirected_request, "this server does not go by that name");
        const origin = x.header("origin") catch "";
        if (origin != null and !web.sameOrigin(request))
            return x.refuse(.forbidden, "not for pages of other origins");

        if (options.rate) |rate| if (x.shared.limiter.take(x.shared.io, rate, x.remote)) |wait| {
            const seconds = @divTrunc(wait.nanoseconds, std.time.ns_per_s) + 1;
            return x.refuseWith(.too_many_requests, "too many requests", &.{.{
                .name = "retry-after",
                .value = try std.fmt.allocPrint(x.arena, "{d}", .{seconds}),
            }});
        };

        switch (options.auth) {
            .new_token, .token => if (!web.tokenMatches(x.shared.token, x.bearer()))
                return x.unauthorized("Bearer"),
            .custom => |custom| switch (custom.check(custom.context, x.shared.io, request)) {
                .allow => {},
                .allow_as => |caller| x.caller = try x.arena.dupe(u8, caller),
                .unauthorized => |challenge| return x.unauthorized(challenge),
                .forbidden => return x.refuse(.forbidden, "not allowed"),
            },
        }

        const end = std.mem.indexOfScalar(u8, head.target, '?') orelse head.target.len;
        if (!std.mem.eql(u8, head.target[0..end], options.path))
            return x.refuse(.not_found, "not here");
        if (head.method != .POST) return x.refuseWith(.method_not_allowed, "POST only", &.{
            .{ .name = "allow", .value = "POST" },
        });
        const content_type = (x.header("content-type") catch null) orelse "";
        if (!std.ascii.eqlIgnoreCase(essence(content_type), "application/json"))
            return x.refuse(.unsupported_media_type, "Content-Type must be application/json");
        if (!x.accepts("application/json") or !x.accepts("text/event-stream")) return x.refuse(
            .not_acceptable,
            "Accept must have application/json and text/event-stream",
        );
        if (head.transfer_compression != .identity)
            return x.refuse(.unsupported_media_type, "Content-Encoding is not supported");
        // Two lengths are how requests are smuggled past a proxy.
        if (head.transfer_encoding != .none and head.content_length != null)
            return x.refuse(.bad_request, "both Content-Length and Transfer-Encoding");
        if (head.transfer_encoding == .none and head.content_length == null)
            return x.refuse(.length_required, "Content-Length is missing");
        if ((head.content_length orelse 0) > options.max_body)
            return x.refuse(.payload_too_large, "the message is too long");

        // The head's memory goes with the body's arrival.
        const version = try x.kept("mcp-protocol-version");
        const method = try x.kept("mcp-method");
        const name = try x.kept("mcp-name");
        const session = try x.kept("mcp-session-id");
        for ([_]Header{ version, method, name, session }) |h| if (h == .repeated)
            return x.refuse(.bad_request, "a header is there twice");
        const reader = request.readerExpectContinue(&.{}) catch |err| switch (err) {
            error.HttpExpectationFailed => {
                head.expect = null;
                return x.refuse(.expectation_failed, "Expect is not supported");
            },
            error.WriteFailed => |e| return e,
        };
        const body = reader.allocRemaining(x.arena, .limited(options.max_body)) catch |err|
            switch (err) {
                error.StreamTooLong => return x.refuse(
                    .payload_too_large,
                    "the message is too long",
                ),
                else => |e| return e,
            };
        const message = std.json.parseFromSliceLeaky(Value, x.arena, body, .{
            .parse_numbers = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return x.fail(.null, -32700, "Parse error"),
        };
        if (!try x.compare(message, version.text(), method.text(), name.text())) return;
        x.session = session.text();
        x.message = message;
    }

    /// Whether the headers say what the message says; if not, it has been refused.
    fn compare(
        x: *Exchange,
        message: Value,
        version: ?[]const u8,
        method: ?[]const u8,
        name: ?[]const u8,
    ) !bool {
        x.version = version;
        // What is wrong with one that is no object, the handler says.
        if (message != .object) return true;
        const said = string(message.object.get("method")) orelse return true;
        if (message.object.get("id")) |id| switch (id) {
            .string, .number_string => x.id = id,
            else => {},
        };
        const params: std.json.ObjectMap = object(message.object.get("params")) orelse .empty;
        const meta: std.json.ObjectMap = object(params.get("_meta")) orelse .empty;
        const inner = string(meta.get(revision_field));
        x.complete = inner != null and object(meta.get(capabilities_field)) != null;
        // Before 2026-07-28 only the header names the revision, and `initialize` not even that.
        x.legacy = inner == null and (std.mem.eql(u8, said, "initialize") or
            (version != null and std.mem.order(u8, version.?, "2026-07-28") == .lt));
        const id = x.id orelse Value.null;

        if (method) |value| {
            if (!std.mem.eql(u8, value, said)) return x.mismatch(id, "Mcp-Method");
        } else if (inner != null) return x.mismatch(id, "Mcp-Method");
        if (inner) |value| if (version == null or !std.mem.eql(u8, value, version.?))
            return x.mismatch(id, "MCP-Protocol-Version");
        const field: []const u8 = if (std.mem.eql(u8, said, "tools/call") or
            std.mem.eql(u8, said, "prompts/get"))
            "name"
        else if (std.mem.eql(u8, said, "resources/read"))
            "uri"
        else
            return true;
        const wanted = string(params.get(field)) orelse return true;
        const given = name orelse {
            if (inner != null) return x.mismatch(id, "Mcp-Name");
            return true;
        };
        const decoded = decodeHeader(x.arena, given) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidEncoding => return x.mismatch(id, "Mcp-Name"),
        };
        if (!std.mem.eql(u8, decoded, wanted)) return x.mismatch(id, "Mcp-Name");
        return true;
    }

    fn mismatch(x: *Exchange, id: Value, comptime name: []const u8) !bool {
        try x.fail(id, -32020, name ++ " is missing or is not what the message says");
        return false;
    }

    /// Runs the handler and writes what comes of it.
    fn respond(x: *Exchange) !void {
        const io = x.shared.io;
        if (x.id != null and x.session != null) {
            x.shared.mutex.lockUncancelable(io);
            defer x.shared.mutex.unlock(io);
            x.shared.running.append(&x.node);
        }
        defer if (x.id != null and x.session != null) {
            x.shared.mutex.lockUncancelable(io);
            defer x.shared.mutex.unlock(io);
            x.shared.running.remove(&x.node);
        };
        // The client sends nothing more, so the end of reading is that it hung up.
        var watching = try io.concurrent(watch, .{x});
        defer watching.cancel(io);
        var handling = try io.concurrent(handle, .{x});
        // Waits for the processes of a canceled call to stop.
        defer handling.cancel(io);

        var streaming = false;
        var taken: std.ArrayList(u8) = .empty;
        defer taken.deinit(x.shared.gpa);
        while (true) {
            const quiet, const done = wait: {
                try x.mutex.lock(io);
                defer x.mutex.unlock(io);
                const deadline = (Io.Timeout{ .duration = .{
                    .raw = x.shared.options.keep_alive,
                    .clock = .awake,
                } }).toDeadline(io);
                while (!x.done and !x.gone and !x.canceled and x.whole == 0) {
                    x.changed.waitTimeout(io, &x.mutex, deadline) catch |err| switch (err) {
                        error.Timeout => break :wait .{ true, false },
                        error.Canceled => |e| return e,
                    };
                }
                if (x.gone) return;
                taken.clearRetainingCapacity();
                try taken.appendSlice(x.shared.gpa, x.queue.items[0..x.whole]);
                x.queue.replaceRangeAssumeCapacity(0, x.whole, "");
                x.whole = 0;
                // A canceled request is not answered; its stream just ends.
                break :wait .{ false, x.done or x.canceled };
            };
            const final: ?Answer = if (!done)
                null
            else if (x.canceled and !x.done)
                .{ .message = null, .code = null }
            else
                x.answer catch |err| switch (err) {
                    error.Canceled => .{ .message = null, .code = null },
                    else => .{ .code = -32603, .message = try errorText(
                        x.arena,
                        x.id orelse .null,
                        -32603,
                        "Internal error",
                    ) },
                };
            if (final) |answer| if (!streaming and taken.items.len == 0 and
                (answer.message != null or x.id == null)) return x.respondWhole(answer);
            if (!streaming) {
                try x.timed(startStream, .{x});
                streaming = true;
            }
            if (quiet) try x.timed(writeEvent, .{ x, null });
            var lines = std.mem.splitScalar(u8, taken.items, '\n');
            while (lines.next()) |line| if (line.len > 0) try x.timed(writeEvent, .{ x, line });
            const answer = final orelse continue;
            x.code = answer.code;
            if (answer.message) |line|
                try x.timed(writeEvent, .{ x, std.mem.trimEnd(u8, line, "\n") });
            return x.timed(endStream, .{x});
        }
    }

    fn watch(x: *Exchange) void {
        _ = x.server.reader.in.discardRemaining() catch {};
        x.signal(.gone);
    }

    fn handle(x: *Exchange) void {
        const handler = x.shared.handler;
        x.answer = handler.handle(handler.context, x.arena, x.message.?, x.version, &x.notices);
        x.signal(.done);
    }

    /// The answer at once, with the status its error has over HTTP.
    fn respondWhole(x: *Exchange, answer: Answer) !void {
        x.code = answer.code;
        const message = answer.message orelse return x.timed(plain, .{ x, .accepted, "", &.{} });
        const status: http.Status = if (answer.code) |code| switch (code) {
            -32700, -32600, -32020, -32021, -32022 => .bad_request,
            -32601 => if (x.legacy) .ok else .not_found,
            -32602 => if (x.legacy or x.complete) .ok else .bad_request,
            else => .ok,
        } else .ok;
        // A session is only a name the client's own requests have, to say which to cancel.
        const session = web.newToken(x.shared.io);
        const opened = answer.code == null and
            std.mem.eql(u8, string(x.message.?.object.get("method")) orelse "", "initialize");
        const headers = [_]http.Header{
            json_type,
            .{ .name = "mcp-session-id", .value = &session },
        };
        return x.timed(plain, .{
            x, status, message, headers[0..if (opened) 2 else 1],
        });
    }

    /// `function` within `write_timeout`.
    fn timed(x: *Exchange, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !void {
        return download.withTimeout(
            x.shared.io,
            x.shared.options.write_timeout,
            function,
            args,
            {},
            noDiscard,
        );
    }

    fn startStream(x: *Exchange) anyerror!void {
        // Proxies may talk HTTP/1.0 to what is behind them, which has no chunks.
        const old = x.request.head.version == .@"HTTP/1.0";
        x.status = .ok;
        x.stream = try x.request.respondStreaming(&.{}, .{ .respond_options = .{
            .keep_alive = false,
            .transfer_encoding = if (old) .none else .chunked,
            .extra_headers = &(common ++ [_]http.Header{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "x-accel-buffering", .value = "no" },
            }),
        } });
        try x.server.out.flush();
    }

    fn writeEvent(x: *Exchange, line: ?[]const u8) anyerror!void {
        var parts = [_][]const u8{ "event: message\ndata: ", line orelse "", "\n\n" };
        if (line == null) parts = .{ ":", "", "\n\n" };
        try x.stream.writer.writeVecAll(&parts);
        try x.stream.flush();
    }

    fn endStream(x: *Exchange) anyerror!void {
        try x.stream.end();
        try x.server.out.flush();
    }

    fn plain(
        x: *Exchange,
        status: http.Status,
        text: []const u8,
        headers: []const http.Header,
    ) anyerror!void {
        // A client that waits to be told to send the body is told this instead.
        x.request.head.expect = null;
        x.status = status;
        var all: [common.len + 3]http.Header = undefined;
        @memcpy(all[0..common.len], &common);
        @memcpy(all[common.len..][0..headers.len], headers);
        try x.request.respond(text, .{
            .status = status,
            .keep_alive = false,
            .extra_headers = all[0 .. common.len + headers.len],
        });
    }

    fn refuseWith(
        x: *Exchange,
        status: http.Status,
        text: []const u8,
        headers: []const http.Header,
    ) !void {
        var all: [2]http.Header = .{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            undefined,
        };
        @memcpy(all[1..][0..headers.len], headers);
        return x.plain(status, text, all[0 .. 1 + headers.len]);
    }

    fn refuse(x: *Exchange, status: http.Status, text: []const u8) !void {
        return x.refuseWith(status, text, &.{});
    }

    fn unauthorized(x: *Exchange, challenge: []const u8) !void {
        for (challenge) |c| if (std.ascii.isControl(c)) return x.unauthorized("Bearer");
        return x.refuseWith(.unauthorized, "a valid Authorization: Bearer token is needed", &.{
            .{ .name = "www-authenticate", .value = challenge },
        });
    }

    fn fail(x: *Exchange, id: Value, code: i32, text: []const u8) !void {
        x.code = code;
        return x.plain(.bad_request, try errorText(x.arena, id, code, text), &.{json_type});
    }

    /// To a request too broken to answer in full.
    fn bare(x: *Exchange, status: http.Status) !void {
        x.status = status;
        try x.server.out.print(
            "HTTP/1.1 {d} {s}\r\nconnection: close\r\ncontent-length: 0\r\n\r\n",
            .{ @backingInt(status), status.phrase().? },
        );
        try x.server.out.flush();
    }

    /// Tells `Options.audit`, when all is over.
    fn record(x: *Exchange, start: Io.Timestamp) void {
        const audit = x.shared.options.audit orelse return;
        const message: std.json.ObjectMap = object(x.message) orelse .empty;
        const params: std.json.ObjectMap = object(message.get("params")) orelse .empty;
        audit.record(audit.context, x.shared.io, &.{
            .remote = x.remote,
            .caller = x.caller,
            .method = string(message.get("method")),
            .name = string(params.get("name")) orelse string(params.get("uri")),
            .status = x.status,
            .code = x.code,
            .canceled = x.message != null and (!x.done or
                if (x.answer) |_| false else |err| err == error.Canceled),
            .duration = start.durationTo(Io.Clock.awake.now(x.shared.io)),
        });
    }

    /// A header's value; one that is there twice has none that the next server would agree on.
    fn header(x: *const Exchange, name: []const u8) error{Repeated}!?[]const u8 {
        var found: ?[]const u8 = null;
        var it = x.request.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) {
            if (found != null) return error.Repeated;
            found = h.value;
        };
        return found;
    }

    fn kept(x: *const Exchange, name: []const u8) !Header {
        const value = (x.header(name) catch return .repeated) orelse return .absent;
        return .{ .value = try x.arena.dupe(u8, value) };
    }

    fn bearer(x: *const Exchange) ?[]const u8 {
        const value = (x.header("authorization") catch null) orelse return null;
        const scheme = "bearer ";
        if (!std.ascii.startsWithIgnoreCase(value, scheme)) return null;
        return std.mem.trim(u8, value[scheme.len..], " ");
    }

    fn accepts(x: *const Exchange, comptime kind: []const u8) bool {
        const any = comptime kind[0 .. std.mem.indexOfScalar(u8, kind, '/').? + 1] ++ "*";
        var it = x.request.iterateHeaders();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "accept")) continue;
            var ranges = std.mem.splitScalar(u8, h.value, ',');
            while (ranges.next()) |range| for ([_][]const u8{ kind, any, "*/*" }) |one|
                if (std.ascii.eqlIgnoreCase(essence(range), one)) return true;
        }
        return false;
    }
};

const Header = union(enum) {
    absent,
    repeated,
    value: []const u8,

    fn text(h: Header) ?[]const u8 {
        return if (h == .value) h.value else null;
    }
};

const common = [_]http.Header{
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
};
const json_type: http.Header = .{ .name = "content-type", .value = "application/json" };

fn noDiscard(_: void, _: void) void {}

fn serveConnection(shared: *Shared, stream: Io.net.Stream) void {
    const io = shared.io;
    const start = Io.Clock.awake.now(io);
    defer stream.close(io);
    // Before the client learns that it is over, so that its next one finds it free.
    defer _ = shared.connections.fetchSub(1, .release);
    var arena_state: std.heap.ArenaAllocator = .init(shared.gpa);
    defer arena_state.deinit();
    var in_buffer: [max_head]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &out_buffer);
    const timeout = shared.options.request_timeout;
    const secure: ?*Https.Connection = if (shared.options.tls) |tls|
        tls.vtable.accept(tls, shared.gpa, io, stream, &in_buffer, &out_buffer, timeout) catch return
    else
        null;
    defer if (secure) |c| shared.options.tls.?.vtable.close(c);
    var x: Exchange = .{
        .shared = shared,
        .server = if (secure) |c|
            .init(&c.server.reader, &c.server.writer)
        else
            .init(&reader.interface, &writer.interface),
        .remote = stream.socket.address,
        .arena = arena_state.allocator(),
    };
    defer x.queue.deinit(shared.gpa);
    defer x.record(start);
    download.withTimeout(io, timeout, Exchange.receive, .{&x}, {}, noDiscard) catch return;
    const message = x.message orelse {
        // Closing with something unread would take the refusal back before it is read.
        if (secure) |c| shared.options.tls.?.vtable.end(c);
        stream.shutdown(io, .send) catch return;
        const last: Io.Duration = .fromSeconds(1);
        download.withTimeout(io, last, discard, .{x.server.reader.in}, {}, noDiscard) catch {};
        return;
    };
    if (x.legacy and x.session != null and x.id == null) if (canceledId(message)) |id| {
        shared.cancel(x.session.?, id);
    };
    x.respond() catch return;
}

fn discard(reader: *Io.Reader) anyerror!void {
    _ = try reader.discardRemaining();
}

/// The request a `notifications/cancelled` names.
fn canceledId(message: Value) ?Value {
    if (message != .object) return null;
    const method = string(message.object.get("method")) orelse return null;
    if (!std.mem.eql(u8, method, "notifications/cancelled")) return null;
    const params = object(message.object.get("params")) orelse return null;
    return params.get("requestId");
}

fn sameId(a: Value, b: Value) bool {
    return switch (a) {
        .string => |s| b == .string and std.mem.eql(u8, s, b.string),
        .number_string => |s| b == .number_string and std.mem.eql(u8, s, b.number_string),
        else => false,
    };
}

fn string(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn object(value: ?Value) ?std.json.ObjectMap {
    const v = value orelse return null;
    return if (v == .object) v.object else null;
}

/// `application/json` of `application/json; charset=utf-8`.
fn essence(value: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    return std.mem.trim(u8, value[0..end], " \t");
}

fn listed(hosts: []const []const u8, host: []const u8) bool {
    const asked = web.withoutPort(host) orelse return false;
    for (hosts) |name|
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, name, "[]"), asked)) return true;
    return false;
}

fn errorText(arena: Allocator, id: Value, code: i32, message: []const u8) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = code, .message = message },
    }, .{});
}

/// The text a header holds: `=?base64?...?=` for what a header cannot, else itself.
pub fn decodeHeader(
    arena: Allocator,
    value: []const u8,
) error{ OutOfMemory, InvalidEncoding }![]const u8 {
    const open = "=?base64?";
    const close = "?=";
    if (value.len < open.len + close.len or !std.mem.startsWith(u8, value, open) or
        !std.mem.endsWith(u8, value, close)) return value;
    const text = value[open.len .. value.len - close.len];
    const decoder = std.base64.standard.Decoder;
    const out = try arena.alloc(u8, decoder.calcSizeForSlice(text) catch
        return error.InvalidEncoding);
    decoder.decode(out, text) catch return error.InvalidEncoding;
    return out;
}

/// Reads one request from `bytes`, writes the refusal, if it is one, to `out`, and returns
/// whether it would have been handled. For the fuzz tests.
pub fn receiveFrom(
    arena: Allocator,
    io: Io,
    options: *const Options,
    bytes: []const u8,
    out: *Io.Writer,
) !bool {
    var shared: Shared = .{
        .gpa = arena,
        .io = io,
        .options = options,
        .token = options.auth.token,
        .handler = undefined,
    };
    // `http.Server` takes the buffer's size for the most a head may have.
    const buffer = try arena.alloc(u8, max_head);
    var limited: Io.Reader = .fixed(bytes);
    var in = limited.limited(.unlimited, buffer);
    var x: Exchange = .{
        .shared = &shared,
        .server = .init(&in.interface, out),
        .remote = .{ .ip4 = .loopback(0) },
        .arena = arena,
    };
    try x.receive();
    return x.message != null;
}

const testing = std.testing;

/// Answers with what it was told; `wait` never ends, and `tell` has progress first.
const Fake = struct {
    io: Io,
    canceled: std.atomic.Value(u32) = .init(0),
    waiting: std.atomic.Value(u32) = .init(0),

    const Reply = struct { message: ?[]const u8, code: ?i32 = null };

    fn handle(
        fake: *Fake,
        arena: Allocator,
        message: Value,
        version: ?[]const u8,
        notices: *Io.Writer,
    ) !Reply {
        const id = message.object.get("id") orelse return .{ .message = null };
        const method = message.object.get("method").?.string;
        if (std.mem.eql(u8, method, "wait")) {
            errdefer _ = fake.canceled.fetchAdd(1, .release);
            _ = fake.waiting.fetchAdd(1, .release);
            try fake.io.sleep(.fromSeconds(60), .awake);
        }
        if (std.mem.eql(u8, method, "tell")) {
            try notices.writeAll("{\"n\":1}\n");
            try notices.flush();
        }
        if (std.mem.eql(u8, method, "slow")) try fake.io.sleep(.fromMilliseconds(80), .awake);
        const code: ?i32 = if (std.mem.eql(u8, method, "nope")) -32601 else null;
        return .{ .code = code, .message = try std.fmt.allocPrint(
            arena,
            "{{\"id\":{f},\"version\":\"{s}\"}}\n",
            .{ std.json.fmt(id, .{}), version orelse "" },
        ) };
    }

    fn until(fake: *Fake, value: *std.atomic.Value(u32), n: u32) !void {
        for (0..5000) |_| {
            if (value.load(.acquire) >= n) return;
            try fake.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimedOut;
    }
};

const Fixture = struct {
    server: Server,
    fake: Fake,
    serving: Io.Future(anyerror!void),

    fn start(f: *Fixture, options: Options) !void {
        const io = testing.io;
        f.fake = .{ .io = io };
        f.server = try .listen(io, options);
        errdefer f.server.deinit(io);
        f.serving = try io.concurrent(run, .{f});
    }

    fn run(f: *Fixture) anyerror!void {
        return f.server.serve(testing.allocator, testing.io, &f.fake);
    }

    fn stop(f: *Fixture) void {
        f.serving.cancel(testing.io) catch {};
        f.server.deinit(testing.io);
    }

    fn connect(f: *Fixture) !Io.net.Stream {
        return f.server.listener.socket.address.connect(testing.io, .{ .mode = .stream });
    }

    /// Sends `bytes` with the server's address for each `@`, and returns all that comes back.
    fn say(f: *Fixture, arena: Allocator, bytes: []const u8) ![]const u8 {
        const stream = try f.connect();
        defer stream.close(testing.io);
        try f.send(arena, stream, bytes);
        var buffer: [1024]u8 = undefined;
        var reader = stream.reader(testing.io, &buffer);
        return reader.interface.allocRemaining(arena, .limited(1 << 20));
    }

    fn send(f: *Fixture, arena: Allocator, stream: Io.net.Stream, bytes: []const u8) !void {
        const host = try std.fmt.allocPrint(arena, "{f}", .{f.server.listener.socket.address});
        var writer = stream.writer(testing.io, &.{});
        try writer.interface.writeAll(try std.mem.replaceOwned(u8, arena, bytes, "@", host));
    }
};

fn many(comptime c: u8, comptime n: usize) []const u8 {
    return &@as([n]u8, @splat(c));
}

const test_head = "POST /mcp HTTP/1.1\r\nHost: @\r\nAuthorization: Bearer s3cret\r\n" ++
    "Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\n";

fn testRequest(comptime headers: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("{s}{s}Content-Length: {d}\r\n\r\n{s}", .{
        test_head, headers, body.len, body,
    });
}

fn testMessage(comptime method: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"" ++ method ++ "\"}";
}

const test_meta = "\"_meta\":{\"" ++ revision_field ++ "\":\"2026-07-28\",\"" ++
    capabilities_field ++ "\":{}}";
const test_call = "{\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"\u{e4}\"," ++
    test_meta ++ "}}";
const test_modern = "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\n";

test "each check refuses what it is there for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: Fixture = undefined;
    try f.start(.{ .auth = .{ .token = "s3cret" }, .max_body = 400, .hosts = &.{"tools.test"} });
    defer f.stop();

    const good = comptime testRequest("", testMessage("ping"));
    const swap = struct {
        fn swap(a: Allocator, old: []const u8, new: []const u8) ![]const u8 {
            try testing.expect(std.mem.indexOf(u8, good, old) != null);
            return std.mem.replaceOwned(u8, a, good, old, new);
        }
    }.swap;
    for ([_]struct { u16, []const u8 }{
        .{ 200, good },
        .{ 200, try swap(arena, "Host: @", "Host: localhost:1") },
        .{ 200, try swap(arena, "Host: @", "Host: Tools.test:8443") },
        .{ 200, try swap(arena, "Host: @", "Host: @\r\nOrigin: http://@") },
        .{ 421, try swap(arena, "Host: @", "Host: evil.test") },
        .{ 421, try swap(arena, "Host: @", "Host: 127.0.0.1.evil.test") },
        .{ 421, try swap(arena, "Host: @", "Host: @\r\nHost: @") },
        .{ 421, try swap(arena, "Host: @\r\n", "") },
        .{ 403, try swap(arena, "Host: @", "Host: @\r\nOrigin: http://evil.test") },
        .{ 403, try swap(arena, "Host: @", "Host: @\r\nOrigin: null") },
        .{ 403, try swap(arena, "Host: @", "Host: @\r\nOrigin: http://localhost") },
        .{ 401, try swap(arena, "Bearer s3cret", "Bearer s3cre") },
        .{ 401, try swap(arena, "Bearer s3cret", "Basic s3cret") },
        .{ 401, try swap(arena, "Authorization: Bearer s3cret\r\n", "") },
        .{ 401, "POST /mcp?token=s3cret HTTP/1.1\r\nHost: @\r\nContent-Length: 0\r\n\r\n" },
        .{ 404, try swap(arena, "/mcp ", "/ ") },
        .{ 405, try swap(arena, "POST", "GET") },
        .{ 405, try swap(arena, "POST", "DELETE") },
        .{ 405, try swap(arena, "POST", "OPTIONS") },
        .{ 415, try swap(arena, "Type: application/json", "Type: text/plain") },
        .{ 200, try swap(arena, "Type: application/json", "Type: application/json;charset=utf-8") },
        .{ 406, try swap(arena, ", text/event-stream", "") },
        .{ 200, try swap(arena, "application/json, text/event-stream", "*/*") },
        .{ 415, try swap(arena, "Host: @", "Host: @\r\nContent-Encoding: gzip") },
        .{ 400, try swap(arena, "Host: @", "Host: @\r\nTransfer-Encoding: chunked") },
        .{ 411, comptime test_head ++ "\r\n" },
        .{ 413, comptime testRequest("", "\"" ++ many('a', 400) ++ "\"") },
        .{ 413, comptime test_head ++ "Transfer-Encoding: chunked\r\n\r\n" ++
            "191\r\n" ++ many('1', 401) ++ "\r\n0\r\n\r\n" },
        .{ 200, comptime test_head ++ "Transfer-Encoding: chunked\r\n\r\n" ++ "18\r\n" ++
            "{\"id\":7,\"method\":\"ping\"}\r\n0\r\n\r\n" },
        .{ 400, comptime testRequest("", "{\"id\":") },
        .{ 400, comptime testRequest("", many('[', 300)) },
        .{ 417, comptime testRequest("Expect: wonders\r\n", testMessage("ping")) },
        .{ 400, "nonsense\r\n\r\n" },
        .{ 431, comptime "POST /mcp HTTP/1.1\r\nA: " ++ many('a', max_head) ++ "\r\n\r\n" },
        // Errors have the statuses of the revision that is spoken.
        .{ 404, comptime testRequest("", testMessage("nope")) },
        .{ 200, comptime testRequest(
            "Mcp-Protocol-Version: 2025-11-25\r\n",
            testMessage("nope"),
        ) },
        .{ 202, comptime testRequest("", "{\"method\":\"notifications/x\"}") },
        // What the headers repeat.
        .{ 200, comptime testRequest(
            test_modern ++ "Mcp-Name: =?base64?w6Q=?=\r\n",
            test_call,
        ) },
        .{ 400, comptime testRequest(test_modern ++ "Mcp-Name: =?base64?w6Q?=\r\n", test_call) },
        .{ 400, comptime testRequest(test_modern ++ "Mcp-Name: a\r\n", test_call) },
        .{ 400, comptime testRequest(test_modern, test_call) },
        .{ 400, comptime testRequest(
            "Mcp-Method: tools/call\r\nMcp-Name: \xc3\xa4\r\n",
            test_call,
        ) },
        .{ 400, comptime testRequest(test_modern ++ "Mcp-Method: x\r\n", test_call) },
        .{ 400, comptime testRequest("Mcp-Method: pong\r\n", testMessage("ping")) },
    }, 0..) |case, i| {
        const answer = try f.say(arena, case[1]);
        errdefer std.debug.print("case {d}: {s}\n{s}\n", .{ i, case[1], answer });
        var status: [12]u8 = undefined;
        try testing.expect(std.mem.startsWith(
            u8,
            answer,
            try std.fmt.bufPrint(&status, "HTTP/1.1 {d}", .{case[0]}),
        ));
        try testing.expect(std.mem.indexOf(u8, answer, "s3cret") == null);
    }
    const mismatch = try f.say(arena, comptime testRequest(test_modern, test_call));
    const said = "\"id\":7,\"error\":{\"code\":-32020";
    try testing.expect(std.mem.indexOf(u8, mismatch, said) != null);
    const challenge = try f.say(arena, "POST /mcp HTTP/1.1\r\nHost: @\r\n\r\n");
    try testing.expect(std.mem.indexOf(u8, challenge, "www-authenticate: Bearer\r\n") != null);
}

test "a stream has progress first, says it is alive, and suits HTTP/1.0" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: Fixture = undefined;
    try f.start(.{ .auth = .{ .token = "s3cret" }, .keep_alive = .fromMilliseconds(20) });
    defer f.stop();
    const told = try f.say(arena, try std.mem.replaceOwned(
        u8,
        arena,
        comptime testRequest("", testMessage("tell")),
        "HTTP/1.1",
        "HTTP/1.0",
    ));
    try testing.expect(std.mem.indexOf(u8, told, "content-type: text/event-stream\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, told, "\r\n\r\nevent: message\ndata: {\"n\":1}\n\n" ++
        "event: message\ndata: {\"id\":7,\"version\":\"\"}\n\n"));
    const slow = try f.say(arena, comptime testRequest("", testMessage("slow")));
    try testing.expect(std.mem.indexOf(u8, slow, "3\r\n:\n\n\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, slow, "}\n\n\r\n0\r\n\r\n"));
}

test "a call ends when its client hangs up, cancels it, or the server stops" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: Fixture = undefined;
    try f.start(.{ .auth = .{ .token = "s3cret" } });
    defer f.stop();
    const wait = comptime testRequest("", testMessage("wait"));

    const hanging = try f.connect();
    try f.send(arena, hanging, wait);
    try f.fake.until(&f.fake.waiting, 1);
    hanging.close(testing.io);
    try f.fake.until(&f.fake.canceled, 1);

    const opened = try f.say(arena, comptime testRequest("", testMessage("initialize")));
    const name = "mcp-session-id: ";
    const at = std.mem.indexOf(u8, opened, name).? + name.len;
    const legacy = "MCP-Protocol-Version: 2025-11-25\r\nMcp-Session-Id: ";
    const session = try std.fmt.allocPrint(arena, "{s}{s}\r\n", .{ legacy, opened[at..][0..32] });
    const placeholder = "X-Session: here\r\n";
    const waiting = try f.connect();
    defer waiting.close(testing.io);
    try f.send(arena, waiting, try std.mem.replaceOwned(
        u8,
        arena,
        comptime testRequest(placeholder, testMessage("wait")),
        placeholder,
        session,
    ));
    try f.fake.until(&f.fake.waiting, 2);
    const cancel = comptime testRequest(placeholder, "{\"method\":\"notifications/cancelled\"," ++
        "\"params\":{\"requestId\":7}}");
    // Another session's does nothing.
    for ([_][]const u8{ legacy ++ "other\r\n", session }) |headers| {
        try testing.expectEqual(1, f.fake.canceled.load(.acquire));
        const answer = try f.say(
            arena,
            try std.mem.replaceOwned(u8, arena, cancel, placeholder, headers),
        );
        try testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 202 "));
    }
    try f.fake.until(&f.fake.canceled, 2);
}

test "no more connections than there may be, and stopping ends their calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: Fixture = undefined;
    try f.start(.{ .auth = .{ .token = "s3cret" }, .max_connections = 1 });
    var running = true;
    defer if (running) f.stop();
    const held = try f.connect();
    defer held.close(testing.io);
    try f.send(arena, held, comptime testRequest("", testMessage("wait")));
    try f.fake.until(&f.fake.waiting, 1);
    // Sends nothing, which the refusal does not wait for.
    try testing.expectStringStartsWith(try f.say(arena, ""), "HTTP/1.1 503 ");
    running = false;
    f.stop();
    try testing.expectEqual(1, f.fake.canceled.load(.acquire));
}

test "one address asks only so often" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: Fixture = undefined;
    try f.start(.{
        .auth = .{ .token = "s3cret" },
        .rate = .{ .requests = 2, .per = .fromSeconds(3600) },
    });
    defer f.stop();
    const good = comptime testRequest("", testMessage("ping"));
    // One without the token counts, and one for another host does not.
    try testing.expectStringStartsWith(try f.say(arena, good), "HTTP/1.1 200 ");
    try testing.expectStringStartsWith(
        try f.say(arena, "POST /mcp HTTP/1.1\r\nHost: evil.test\r\n\r\n"),
        "HTTP/1.1 421 ",
    );
    try testing.expectStringStartsWith(
        try f.say(arena, "POST /mcp HTTP/1.1\r\nHost: @\r\n\r\n"),
        "HTTP/1.1 401 ",
    );
    const refused = try f.say(arena, good);
    try testing.expectStringStartsWith(refused, "HTTP/1.1 429 ");
    const at = std.mem.indexOf(u8, refused, "retry-after: ").? + "retry-after: ".len;
    const end = std.mem.indexOfScalarPos(u8, refused, at, '\r').?;
    const seconds = try std.fmt.parseInt(u32, refused[at..end], 10);
    try testing.expect(seconds > 1700 and seconds <= 1801);
}

test "Limiter: by address, refilled with time, the busiest remembered" {
    const io = testing.io;
    var l: Limiter = .{};
    const rate: Rate = .{ .requests = 1, .per = .fromSeconds(60) };
    const short: Rate = .{ .requests = 1, .per = .fromMilliseconds(5) };
    const a: Io.net.IpAddress = try .parse("2001:db8::1", 1);
    const same: Io.net.IpAddress = try .parse("2001:db8::2", 2);
    const other: Io.net.IpAddress = try .parse("2001:db8:0:1::1", 1);
    try testing.expectEqual(null, l.take(io, rate, a));
    try testing.expect(l.take(io, rate, same) != null);
    try testing.expectEqual(null, l.take(io, rate, other));
    try testing.expect(l.take(io, rate, other) != null);
    const brief: Io.net.IpAddress = .{ .ip4 = .loopback(1) };
    try testing.expectEqual(null, l.take(io, short, brief));
    try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(null, l.take(io, short, brief));
    for (0..1000) |i| _ = l.take(io, short, .{
        .ip4 = .{ .bytes = .{ 10, 0, @intCast(i / 256), @truncate(i) }, .port = 1 },
    });
    try testing.expect(l.take(io, rate, a) != null);
}

test "only the loopback, unless told otherwise" {
    const io = testing.io;
    const all: Io.net.IpAddress = .{ .ip4 = .unspecified(0) };
    try testing.expectError(error.NotLoopback, listen(io, .{ .address = all }));
    const public: Io.net.IpAddress = try .parse("192.0.2.1", 0);
    try testing.expectError(error.NotLoopback, listen(io, .{ .address = public }));
    var server: Server = try .listen(io, .{ .address = all, .loopback_only = false });
    server.deinit(io);
}

test listed {
    const hosts = [_][]const u8{ "tools.test", "2001:db8::1", "[2001:db8::2]" };
    for ([_][]const u8{
        "tools.test",         "Tools.test:1",       "[2001:db8::1]",
        "[2001:DB8::1]:8443", "[2001:db8::2]:8443",
    }) |host| try testing.expect(listed(&hosts, host));
    for ([_][]const u8{
        "",                     "[", "[]", "2001", "[2001:db8::3]", "[2001:db8::1", "[2001:db8::1]evil.test",
        "tools.test.evil.test",
    }) |host| try testing.expect(!listed(&hosts, host));
}

test "notices: never more than may wait, and only whole lines" {
    const gpa = testing.allocator;
    var shared: Shared = .{
        .gpa = gpa,
        .io = testing.io,
        .options = &.{},
        .token = "",
        .handler = undefined,
    };
    var x: Exchange = .{
        .shared = &shared,
        .server = undefined,
        .remote = undefined,
        .arena = undefined,
    };
    defer x.queue.deinit(gpa);
    const w = &x.notices;
    try w.writeAll("one\n");
    try w.flush();
    // One that never ends takes no memory, and spoils none of the others.
    for (0..40) |_| try w.splatByteAll('a', max_waiting / 16);
    try testing.expect(x.queue.capacity <= 2 * max_waiting);
    try w.writeAll("\n");
    try w.flush();
    try w.writeAll("two\n");
    try w.flush();
    try testing.expectEqualStrings("one\ntwo\n", x.queue.items[0..x.whole]);
}

test "audit: each request once, whatever became of it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const Log = struct {
        mutex: Io.Mutex = .init,
        lines: Io.Writer.Allocating,
        count: std.atomic.Value(u32) = .init(0),

        fn record(context: ?*anyopaque, on: Io, e: *const Audit.Entry) void {
            const log: *@This() = @ptrCast(@alignCast(context.?));
            log.mutex.lockUncancelable(on);
            defer log.mutex.unlock(on);
            log.lines.writer.print("{s} {s} {s} {d} {d} {}\n", .{
                e.caller orelse "-", e.method orelse "-",
                e.name orelse "-",   if (e.status) |s| @backingInt(s) else 0,
                e.code orelse 0,     e.canceled,
            }) catch unreachable;
            _ = log.count.fetchAdd(1, .release);
        }

        fn check(_: ?*anyopaque, _: Io, request: *const http.Server.Request) Verdict {
            var it = request.iterateHeaders();
            while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization"))
                return .{ .allow_as = "ann" };
            return .forbidden;
        }
    };
    var log: Log = .{ .lines = .init(arena) };
    var f: Fixture = undefined;
    try f.start(.{
        .auth = .{ .custom = .{ .check = Log.check } },
        .audit = .{ .context = &log, .record = Log.record },
    });
    defer f.stop();
    const call = "{\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"app_set\"," ++
        "\"arguments\":{\"key\":\"hunter2\"}}}";
    _ = try f.say(arena, comptime testRequest("", call));
    try f.fake.until(&log.count, 1);
    _ = try f.say(arena, comptime testRequest("", testMessage("nope")));
    try f.fake.until(&log.count, 2);
    _ = try f.say(arena, "POST /mcp HTTP/1.1\r\nHost: @\r\n\r\n");
    try f.fake.until(&log.count, 3);
    _ = try f.say(arena, comptime testRequest("", "{\"id\":"));
    try f.fake.until(&log.count, 4);
    {
        const stream = try f.connect();
        defer stream.close(io);
        try f.send(arena, stream, comptime testRequest("", testMessage("wait")));
        try f.fake.until(&f.fake.waiting, 1);
    }
    try f.fake.until(&log.count, 5);
    try testing.expectEqualStrings(
        \\ann tools/call app_set 200 0 false
        \\ann nope - 404 -32601 false
        \\- - - 403 0 false
        \\ann - - 400 -32700 false
        \\ann wait - 0 0 true
        \\
    , log.lines.written());
}

test "who may call: a token made and shown, or your own check" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", "a b", "a\r\nb" }) |token|
        try testing.expectError(error.InvalidToken, listen(io, .{ .auth = .{ .token = token } }));

    var f: Fixture = undefined;
    {
        try f.start(.{});
        defer f.stop();
        const shown = try std.fmt.allocPrint(arena, "{f}", .{f.server});
        try testing.expectStringStartsWith(shown, "http://127.0.0.1:");
        const line = shown[std.mem.indexOf(u8, shown, "Authorization: Bearer ").?..];
        const good = comptime testRequest("", testMessage("ping"));
        const theirs = "Authorization: Bearer s3cret";
        const mine = try std.mem.replaceOwned(u8, arena, good, theirs, line);
        try testing.expectStringStartsWith(try f.say(arena, mine), "HTTP/1.1 200 ");
        try testing.expectStringStartsWith(try f.say(arena, good), "HTTP/1.1 401 ");
    }
    const Check = struct {
        fn check(_: ?*anyopaque, _: Io, request: *const http.Server.Request) Verdict {
            if (std.mem.indexOf(u8, request.head_buffer, "Bearer s3cret") != null) return .allow;
            if (std.mem.indexOf(u8, request.head_buffer, "Bearer guest") != null) return .forbidden;
            return .{ .unauthorized = "Bearer scope=\"tools\"" };
        }
    };
    try f.start(.{ .auth = .{ .custom = .{ .check = Check.check } } });
    defer f.stop();
    try testing.expect(std.mem.indexOf(
        u8,
        try std.fmt.allocPrint(arena, "{f}", .{f.server}),
        "Bearer",
    ) == null);
    const good = comptime testRequest("", testMessage("ping"));
    try testing.expectStringStartsWith(try f.say(arena, good), "HTTP/1.1 200 ");
    const guest = try std.mem.replaceOwned(u8, arena, good, "s3cret", "guest");
    try testing.expectStringStartsWith(try f.say(arena, guest), "HTTP/1.1 403 ");
    const nobody = try f.say(arena, "GET / HTTP/1.1\r\nHost: @\r\n\r\n");
    try testing.expectStringStartsWith(nobody, "HTTP/1.1 401 ");
    try testing.expect(std.mem.indexOf(u8, nobody, "Bearer scope=\"tools\"") != null);
}

test "a request that does not arrive in time is dropped" {
    var f: Fixture = undefined;
    try f.start(.{ .request_timeout = .fromMilliseconds(30) });
    defer f.stop();
    const stream = try f.connect();
    defer stream.close(testing.io);
    var buffer: [64]u8 = undefined;
    var reader = stream.reader(testing.io, &buffer);
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "over TLS" {
    const with = @import("../tls/tests.zig");
    const tls = @import("../tls/root.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var identity: tls.Identity = try .parse(arena, with.files[0][0], with.files[0][1]);
    var f: Fixture = undefined;
    try f.start(.{ .auth = .{ .token = "s3cret" }, .tls = tls.https(&identity) });
    defer f.stop();
    const port = f.server.listener.socket.address.getPort();
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "https://localhost:{d}/mcp", .{port}),
        try std.fmt.allocPrint(arena, "{f}", .{f.server}),
    );
    const good = comptime testRequest("", testMessage("ping"));
    for ([_]struct { []const u8, []const u8 }{
        .{ "tools.example.com", "HTTP/1.1 200 " },
        .{ "tools.test", "HTTP/1.1 421 " },
    }) |case| {
        const peer = try arena.create(with.Peer);
        peer.stream = try f.connect();
        defer peer.stream.close(testing.io);
        try peer.shake("localhost", null);
        try peer.send(try std.mem.replaceOwned(u8, arena, good, "@", case[0]));
        const got = try peer.client.reader.allocRemaining(arena, .limited(1 << 20));
        try testing.expect(std.mem.startsWith(u8, got, case[1]));
    }
    try testing.expect(std.mem.startsWith(u8, try f.say(arena, good), "HTTP/1.1 400 "));
}

test "a certificate that is renewed is served without a restart" {
    const with = @import("../tls/tests.zig");
    const tls = @import("../tls/root.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cert", .data = with.files[0][0] });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "key", .data = with.files[0][1] });
    var files: tls.IdentityFiles = try .load(testing.allocator, testing.io, tmp.dir, "cert", "key");
    defer files.deinit();
    files.every = .zero;
    var f: Fixture = undefined;
    try f.start(.{ .auth = .{ .token = "s3cret" }, .tls = files.https() });
    defer f.stop();
    const ping = comptime testRequest("", testMessage("ping"));
    // The client takes the first and the last, and not the one between.
    const pairs: [3][2][]const u8 = with.files;
    for (pairs, [_]bool{ true, false, true }) |pair, is_taken| {
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "cert",
            .data = if (is_taken) pair[0] else with.alone(pair[0]),
        });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "key", .data = pair[1] });
        const peer = try arena.create(with.Peer);
        peer.stream = try f.connect();
        defer peer.stream.close(testing.io);
        const shaken = peer.shake("localhost", null);
        if (!is_taken) {
            try testing.expect(std.meta.isError(shaken));
            continue;
        }
        try shaken;
        try peer.send(try std.mem.replaceOwned(u8, arena, ping, "@", "tools.example.com"));
        const got = try peer.client.reader.allocRemaining(arena, .limited(1 << 20));
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 "));
    }
}
