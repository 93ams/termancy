//! A client of a gRPC service, for a command-line program that is its front end: messages in
//! and out as bytes (`sys.protobuf` makes them), credentials, deadlines, retries, and errors to
//! show. What gRPC says goes over HTTP/2 (PROTOCOL-HTTP2.md in github.com/grpc/grpc).
//!
//! ```zig
//! var channel: sys.grpc.Channel = .{
//!     .gpa = gpa,
//!     .io = io,
//!     .url = "https://api.example.com",
//!     .tls = &sys.grpc.tls,
//! };
//! defer channel.deinit();
//! var api: sys.grpc.Client = .{ .channel = &channel, .user_agent = "brew/1.2.0" };
//! const order = api.unary(arena, .{ .path = "/orders.v1.Orders/Get" }, message) catch |err|
//!     return if (api.failure) |f| ctx.fail("{f}", .{f}) else err;
//! ```
//!
//! - **Calls**: `unary` sends one message and returns the one answered; `open` gives a `Call`
//!   for any number either way, both ways at once if you like.
//! - **Errors** are those of `Error`, or whatever a `TokenSource` failed with. `failure` then
//!   has the code, and what happened in the server's words where it had some.
//! - **Retries** (`retry`): a call that never reached the server, or that the server says it
//!   did not touch, is made again; one that failed with UNAVAILABLE only if it is
//!   `repeatable`. A stream's messages are never sent twice.
//! - **Credentials** (`auth`, and metadata named like a secret) never go over plain http,
//!   except to this machine, unless `insecure_credentials`.
//!
//! One task at a time: give each its own copy, all on the same `Channel`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const http2 = @import("../http2/root.zig");
const http = @import("../http/root.zig");
const redact = @import("../http/redact.zig");
const secure = @import("../security/secure.zig");
const retries = @import("../system/retry.zig");
const Channel = @import("Channel.zig");
const wire = @import("metadata.zig");
const status = @import("status.zig");
const Code = status.Code;
const Failure = status.Failure;
const Compression = @import("compression.zig").Compression;

const Client = @This();

channel: *Channel,
/// Sent with every call.
metadata: []const Header = &.{},
user_agent: []const u8 = "termancy",
/// All of these go with each call. gRPC has no query for one.
auth: []const http.Client.Auth = &.{},
/// Whether credentials may go over plain http to another machine, where all on the way can read
/// them.
insecure_credentials: bool = false,
/// The longest a unary call may take, its retries included; the server is told. Those of
/// `open` have a limit only when their request has one.
timeout: ?Io.Duration = .fromSeconds(30),
retry: retries.Options = .{},
/// The largest message taken, decompressed.
max_message: usize = 4 << 20,
/// `&sys.grpc.gzip` lets the server compress what it sends, and `Request.compress` what this
/// does.
compression: ?*const Compression = null,
/// Shows what is sent and received, for a flag such as `--debug-http`.
trace: ?http.Trace = null,
/// Why the last call failed; null after one that did not. In that call's arena.
failure: ?Failure = null,

pub const Request = struct {
    /// `/package.Service/Method`.
    path: []const u8,
    /// Sent after the client's. The bytes of one whose name ends in `-bin` can be any.
    metadata: []const Header = &.{},
    /// In place of the client's.
    auth: ?[]const http.Client.Auth = null,
    /// In place of the client's; for `open`, from its start to the end of the call.
    timeout: ?Io.Duration = null,
    /// Whether doing this twice does no harm (`idempotency_level` in the method's options).
    repeatable: bool = false,
    /// Sends the messages compressed.
    compress: bool = false,
};

/// What a call fails with, besides a `TokenSource`'s own errors.
pub const Error = error{
    /// The call cannot be made: its URL is none, or metadata cannot be sent.
    InvalidRequest,
    /// Credentials would go over plain http to another machine.
    InsecureUrl,
    /// No connection, or it broke off, or TLS or HTTP/2 went wrong.
    RequestFailed,
    /// The call took longer than its `timeout`.
    Timeout,
    /// The call ended with another status than OK: `Failure.code`.
    Status,
    /// A message is larger than `max_message`.
    TooLarge,
    /// What the server sent is not what gRPC has it send.
    InvalidResponse,
} || Allocator.Error || Io.Cancelable;

/// Sends `message`, and returns the message answered, in `arena`.
pub fn unary(
    c: *Client,
    arena: Allocator,
    request: Request,
    message: []const u8,
) anyerror![]const u8 {
    const io = c.channel.io;
    var attempt = try c.prepare(arena, request, request.timeout orelse c.timeout);
    var backoff: retries.Backoff = .init(io, c.retry);
    var renewed = false;
    while (true) {
        var unprocessed = false;
        if (c.exchange(&attempt, message, &unprocessed)) |answer| {
            c.failure = null;
            return answer;
        } else |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            const code = if (c.failure) |f| f.code else return err;
            if (code == .unauthenticated and err == error.Status and !renewed) {
                if (attempt.token) |old| {
                    renewed = true;
                    try c.authenticate(&attempt, old);
                    if (!secure.eql(old, attempt.token.?)) continue;
                }
            }
            if (!unprocessed and !(request.repeatable and code == .unavailable)) return err;
            const wait = backoff.next(.now(io, .awake), err, null) orelse return err;
            if (attempt.deadline.toDurationFromNow(io)) |left|
                if (left.raw.nanoseconds <= wait.nanoseconds) return err;
            c.report(arena, .{ .retry = wait }, attempt.secrets.items);
            try io.sleep(wait, .awake);
        }
    }
}

fn exchange(
    c: *Client,
    attempt: *Attempt,
    message: []const u8,
    unprocessed: *bool,
) anyerror![]const u8 {
    const call = try c.start(attempt, unprocessed);
    defer call.close();
    errdefer unprocessed.* = call.isUnprocessed();
    try call.sendLast(message, true);
    const answer = try call.receive(attempt.arena);
    const second = if (answer != null) try call.receive(attempt.arena) else null;
    if (answer == null or second != null)
        return call.fail(error.InvalidResponse, .unimplemented, if (answer == null)
            "the server answered without a message"
        else
            "the server answered with more than one message");
    return answer.?;
}

/// Starts a call for any number of messages each way. `close` it. It is in `arena`, which must
/// stay as long as it does.
pub fn open(c: *Client, arena: Allocator, request: Request) anyerror!*Call {
    const io = c.channel.io;
    var attempt = try c.prepare(arena, request, request.timeout);
    var backoff: retries.Backoff = .init(io, c.retry);
    while (true) {
        var unprocessed = false;
        return c.start(&attempt, &unprocessed) catch |err| {
            if (!unprocessed) return err;
            const wait = backoff.next(.now(io, .awake), err, null) orelse return err;
            if (attempt.deadline.toDurationFromNow(io)) |left|
                if (left.raw.nanoseconds <= wait.nanoseconds) return err;
            c.report(arena, .{ .retry = wait }, attempt.secrets.items);
            try io.sleep(wait, .awake);
            continue;
        };
    }
}

/// A call under way. One task may send while another receives.
pub const Call = struct {
    client: *Client,
    shared: *Channel.Shared,
    stream: *http2.Session.Stream,
    request: Request,
    deadline: Io.Timeout,
    started: Io.Timestamp,
    /// Whether the next message is sent compressed; at first `Request.compress`, without which it
    /// stays false.
    compress: bool,
    /// Not to be shown.
    secrets: []const []const u8,
    /// For `failure` and what is sent; the server's metadata is in the stream's.
    arena: Allocator,
    /// The answer's `grpc-encoding` was looked at.
    has_head: bool = false,
    is_compressed: bool = false,
    is_over: bool = false,

    /// Sends one message, as fast as the server takes them. Returns false when the call is over
    /// already: `receive` says how. Another task may do this than the one that receives.
    pub fn send(call: *Call, message: []const u8) Error!bool {
        return call.sendFrame(message, false);
    }

    fn sendLast(call: *Call, message: []const u8, last: bool) Error!void {
        _ = try call.sendFrame(message, last);
    }

    fn sendFrame(call: *Call, message: []const u8, last: bool) Error!bool {
        var scratch: std.heap.ArenaAllocator = .init(call.client.channel.gpa);
        defer scratch.deinit();
        // Without the request's, the server was not told of any.
        const compress = call.compress and call.request.compress;
        const compression = if (compress) call.client.compression else null;
        const bytes = if (compression) |by|
            try by.compress(scratch.allocator(), message)
        else
            message;
        var head: [5]u8 = undefined;
        head[0] = @intFromBool(compression != null);
        std.mem.writeInt(u32, head[1..], std.math.cast(u32, bytes.len) orelse
            return call.fail(error.TooLarge, .resource_exhausted, "a message is too large"), .big);
        // The two in one go when they are small.
        const connection = call.shared.connection;
        if (bytes.len <= 1024) {
            const whole = try std.mem.concat(scratch.allocator(), u8, &.{ &head, bytes });
            return connection.send(call.stream, whole, last, call.deadline) catch |err|
                unsent(err);
        }
        return (connection.send(call.stream, &head, false, call.deadline) catch |err|
            return unsent(err)) and
            (connection.send(call.stream, bytes, last, call.deadline) catch |err|
                return unsent(err));
    }

    /// `failure` is for the task that receives to set.
    fn unsent(err: http2.Connection.Error) Error!bool {
        return switch (err) {
            error.OutOfMemory, error.Canceled => |e| e,
            error.Timeout, error.Broken, error.Reset => false,
        };
    }

    /// No more messages come from here. The server's may go on.
    pub fn finish(call: *Call) Error!void {
        _ = call.shared.connection.send(call.stream, "", true, call.deadline) catch |err|
            try unsent(err);
    }

    /// What the server sent before its first message; waits for it. As it came: see
    /// `sys.grpc.metadata.decode` for the bytes of a `-bin` one. Valid until `close`.
    pub fn header(call: *Call) Error![]const Header {
        call.shared.connection.waitHead(call.stream, call.deadline) catch |err|
            return call.ended(err);
        return call.stream.head.?;
    }

    /// What it sent with the status; empty until `receive` has returned null or an error.
    pub fn trailers(call: *const Call) []const Header {
        if (!call.stream.ended) return &.{};
        return call.stream.trailers orelse call.stream.head orelse &.{};
    }

    /// Waits for the next message, in `arena`; null when the call ended well, and an error when
    /// it did not.
    pub fn receive(call: *Call, arena: Allocator) Error!?[]const u8 {
        const c = call.client;
        if (call.is_over) return null;
        if (!call.has_head) try call.readHead();
        var head: [5]u8 = undefined;
        const len = try call.readAll(&head);
        if (len == 0) return call.end();
        if (len < head.len)
            return call.fail(error.InvalidResponse, .internal, "a message is cut off");
        if (head[0] > 1 or (head[0] == 1 and !call.is_compressed))
            return call.fail(error.InvalidResponse, .internal, "a message is compressed, " ++
                "and it is not said how");
        const size = std.mem.readInt(u32, head[1..], .big);
        if (size > c.max_message) return call.tooLarge(size);
        const bytes = try arena.alloc(u8, size);
        if (try call.readAll(bytes) < size)
            return call.fail(error.InvalidResponse, .internal, "a message is cut off");
        if (head[0] == 0) return bytes;
        return c.compression.?.decompress(arena, bytes, c.max_message) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => call.tooLarge(null),
            error.Invalid => call.fail(
                error.InvalidResponse,
                .internal,
                "a message cannot be decompressed",
            ),
        };
    }

    fn tooLarge(call: *Call, size: ?u32) Error {
        var buffer: [100]u8 = undefined;
        const max = call.client.max_message;
        return call.fail(error.TooLarge, .resource_exhausted, if (size) |s|
            std.fmt.bufPrint(&buffer, "a message of {d} bytes, and {d} are taken", .{
                s, max,
            }) catch unreachable
        else
            std.fmt.bufPrint(&buffer, "a message of more than {d} bytes", .{max}) catch
                unreachable);
    }

    /// Ends the call; one that is not over is canceled at the server.
    pub fn close(call: *Call) void {
        call.shared.connection.close(call.stream);
        call.client.channel.release(call.shared);
    }

    fn isUnprocessed(call: *const Call) bool {
        const reset = call.stream.reset orelse return false;
        return reset.unprocessed;
    }

    /// Fills `buffer`, unless the stream ends first; returns how much of it there is.
    fn readAll(call: *Call, buffer: []u8) Error!usize {
        var len: usize = 0;
        while (len < buffer.len) {
            const more = call.shared.connection.read(
                call.stream,
                buffer[len..],
                call.deadline,
            ) catch |err| return call.ended(err);
            if (more == 0) break;
            len += more;
        }
        return len;
    }

    fn readHead(call: *Call) Error!void {
        const c = call.client;
        const head = try call.header();
        const number: u10 = @intCast(call.stream.status);
        const http_status: std.http.Status = @fromBackingInt(number);
        c.report(call.arena, .{ .response = .{
            .head = .{
                .status = http_status,
                .url = call.request.path,
                .headers = head,
            },
            .body = null,
            .elapsed = call.started.durationTo(.now(c.channel.io, .awake)),
        } }, call.secrets);
        call.has_head = true;
        // A status there is one whatever else the answer is.
        if (wire.find(head, "grpc-status") != null and call.stream.ended) return;
        var buffer: [200]u8 = undefined;
        if (http_status != .ok) return call.fail(
            error.InvalidResponse,
            .fromHttp(call.stream.status),
            std.fmt.bufPrint(&buffer, "the server answered HTTP {d} {s}, and not gRPC", .{
                call.stream.status, http_status.phrase() orelse "",
            }) catch unreachable,
        );
        const kind = wire.find(head, "content-type") orelse "";
        if (!std.ascii.startsWithIgnoreCase(kind, "application/grpc"))
            return call.fail(error.InvalidResponse, .unknown, "the answer is not gRPC");
        const encoding = wire.find(head, "grpc-encoding") orelse return;
        if (std.mem.eql(u8, encoding, "identity")) return;
        if (c.compression == null or !std.mem.eql(u8, encoding, c.compression.?.name))
            return call.fail(error.InvalidResponse, .internal, "the answer is compressed " ++
                "in a way that was not asked for");
        call.is_compressed = true;
    }

    /// All was read: how the call ended.
    fn end(call: *Call) Error!?[]const u8 {
        const c = call.client;
        const last = call.trailers();
        const text = wire.find(last, "grpc-status") orelse
            return call.fail(error.InvalidResponse, .unknown, "the answer ended without a status");
        const number = std.fmt.parseInt(u32, text, 10) catch
            return call.fail(error.InvalidResponse, .unknown, "the answer's status is not one");
        const code: Code = @fromBackingInt(number);
        c.report(call.arena, .{ .response = .{
            .head = .{ .status = .ok, .url = call.request.path, .headers = last },
            .body = null,
            .elapsed = call.started.durationTo(.now(c.channel.io, .awake)),
        } }, call.secrets);
        if (code == .ok) {
            call.is_over = true;
            return null;
        }
        const arena = call.arena;
        const message = wire.find(last, "grpc-message") orelse "";
        const details = wire.find(last, "grpc-status-details-bin") orelse "";
        c.failure = .{
            .url = c.channel.url,
            .path = call.request.path,
            .code = code,
            .message = try redact.line(
                arena,
                try status.percentDecode(arena, message),
                call.secrets,
                500,
            ),
            .is_answer = true,
            .details = try wire.decode(arena, details) orelse "",
            .trailers = try dupe(arena, last),
        };
        return error.Status;
    }

    fn late(call: *Call) Error {
        return call.fail(error.Timeout, .deadline_exceeded, "the call took longer than it may");
    }

    /// `message` may be on the stack.
    fn fail(call: *Call, err: Error, code: Code, message: []const u8) Error {
        const c = call.client;
        c.failure = .{
            .url = c.channel.url,
            .path = call.request.path,
            .code = code,
            .message = try redact.line(call.arena, message, call.secrets, 500),
        };
        c.report(call.arena, .{ .failure = err }, call.secrets);
        return err;
    }

    /// What `Connection` failed with.
    fn ended(call: *Call, err: http2.Connection.Error) Error {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.Timeout => return call.late(),
            error.Broken => {
                var buffer: [256]u8 = undefined;
                const why = call.shared.connection.failure(&buffer);
                return call.fail(error.RequestFailed, .unavailable, why orelse
                    "the connection was lost");
            },
            error.Reset => {
                const reset = call.stream.reset.?;
                // The server has the deadline too.
                if (reset.code == .cancel and isPast(call.deadline, call.client.channel.io))
                    return call.late();
                if (reset.message.len > 0)
                    return call.fail(error.RequestFailed, .internal, reset.message);
                var buffer: [100]u8 = undefined;
                const name = std.enums.tagName(http2.Session.Code, reset.code) orelse "unknown";
                return call.fail(
                    error.RequestFailed,
                    .fromReset(reset.code),
                    std.fmt.bufPrint(&buffer, "the server broke off the call ({s})", .{
                        name,
                    }) catch unreachable,
                );
            },
        }
    }
};

fn isPast(deadline: Io.Timeout, io: Io) bool {
    const left = deadline.toDurationFromNow(io) orelse return false;
    return left.raw.nanoseconds <= 0;
}

fn dupe(arena: Allocator, headers: []const Header) Allocator.Error![]const Header {
    const out = try arena.dupe(Header, headers);
    for (out) |*h| h.* = .{
        .name = try arena.dupe(u8, h.name),
        .value = try arena.dupe(u8, h.value),
    };
    return out;
}

// -- What is sent --------------------------------------------------------------------------

/// What all attempts at a call share.
const Attempt = struct {
    arena: Allocator,
    request: Request,
    deadline: Io.Timeout,
    uri: std.Uri,
    metadata: []const Header,
    credentials: []const Header = &.{},
    /// The one a `TokenSource` gave last.
    token: ?[]const u8 = null,
    secrets: std.ArrayList([]const u8) = .empty,
};

fn prepare(
    c: *Client,
    arena: Allocator,
    request: Request,
    timeout: ?Io.Duration,
) anyerror!Attempt {
    c.failure = null;
    const uri = http.url.parse(c.channel.url) catch
        return c.refuse(request, error.InvalidRequest, "not a URL to connect to");
    if (std.mem.findAny(u8, c.channel.url, "?#") != null)
        return c.refuse(request, error.InvalidRequest, "a server's URL has no query");
    if (uri.user != null or uri.password != null)
        return c.refuse(request, error.InvalidRequest, "a credential goes in auth, not a URL");
    if (request.path.len == 0 or request.path[0] != '/')
        return c.refuse(request, error.InvalidRequest, "a method's path starts with a slash");
    for (request.path) |byte| if (!std.ascii.isGraphical(byte))
        return c.refuse(request, error.InvalidRequest, "a method's path has no such characters");
    if (request.compress and c.compression == null)
        return c.refuse(request, error.InvalidRequest, "there is nothing to compress with");
    var attempt: Attempt = .{
        .arena = arena,
        .request = request,
        .deadline = if (timeout) |limit|
            (Io.Timeout{ .duration = .{ .raw = limit, .clock = .awake } }).toDeadline(c.channel.io)
        else
            .none,
        .uri = uri,
        .metadata = &.{},
    };
    var list: std.ArrayList(Header) = .empty;
    const auth = request.auth orelse c.auth;
    var secret = auth.len > 0;
    for ([_][]const Header{ c.metadata, request.metadata }) |some| for (some) |header| {
        const encoded = try wire.encode(arena, header) orelse
            return c.refuse(request, error.InvalidRequest, "metadata that cannot be sent");
        try list.append(arena, encoded);
        if (!redact.isSecretName(header.name)) continue;
        secret = true;
        try attempt.secrets.appendSlice(arena, &.{ header.value, encoded.value });
        // `Bearer abc`: the server may repeat `abc`.
        if (std.mem.findScalarLast(u8, header.value, ' ')) |space|
            try attempt.secrets.append(arena, header.value[space + 1 ..]);
    };
    attempt.metadata = list.items;
    if (secret and !c.insecure_credentials and !http.url.isPrivate(uri))
        return c.refuse(request, error.InsecureUrl, "credentials are not sent over plain http");
    try c.authenticate(&attempt, null);
    return attempt;
}

/// Makes the credentials, with a new token in place of `rejected`.
fn authenticate(c: *Client, attempt: *Attempt, rejected: ?[]const u8) anyerror!void {
    const arena = attempt.arena;
    var headers: std.ArrayList(Header) = .empty;
    for (attempt.request.auth orelse c.auth) |auth| {
        const header: Header = switch (auth) {
            .token, .bearer => header: {
                const token = switch (auth) {
                    .bearer => |source| token: {
                        attempt.token = try source.get(source.context, arena, rejected);
                        break :token attempt.token.?;
                    },
                    else => auth.token,
                };
                try attempt.secrets.append(arena, token);
                break :header .{
                    .name = "authorization",
                    .value = try std.mem.concat(arena, u8, &.{ "Bearer ", token }),
                };
            },
            .basic => |basic| header: {
                const both = try std.mem.concat(arena, u8, &.{ basic.user, ":", basic.password });
                const value = try std.fmt.allocPrint(arena, "Basic {b64}", .{both});
                try attempt.secrets.appendSlice(arena, &.{
                    basic.password, value["Basic ".len..],
                });
                break :header .{ .name = "authorization", .value = value };
            },
            .header => |header| header,
            .query => return c.refuse(
                attempt.request,
                error.InvalidRequest,
                "gRPC has no query for a credential",
            ),
        };
        const encoded = try wire.encode(arena, header) orelse return c.refuse(
            attempt.request,
            error.InvalidRequest,
            "a credential that cannot be sent as metadata",
        );
        try attempt.secrets.appendSlice(arena, &.{ header.value, encoded.value });
        // The caller's own goes first.
        if (wire.find(attempt.metadata, encoded.name) == null)
            try headers.append(arena, encoded);
    }
    attempt.credentials = headers.items;
}

fn refuse(c: *Client, request: Request, err: Error, message: []const u8) Error {
    const shown = http.Response.withoutQuery(c.channel.url);
    c.failure = .{
        // Not what may be a password: `https://user:password@host/`.
        .url = if (std.mem.findScalarLast(u8, shown, '@')) |at| shown[at + 1 ..] else shown,
        .path = if (std.mem.startsWith(u8, request.path, "/")) request.path else "",
        .code = .invalid_argument,
        .message = message,
    };
    return err;
}

/// One attempt's connection and headers. `unprocessed` when nothing reached the server.
fn start(c: *Client, attempt: *Attempt, unprocessed: *bool) anyerror!*Call {
    const arena = attempt.arena;
    const io = c.channel.io;
    const request = attempt.request;
    const started: Io.Timestamp = .now(io, .awake);
    const shared = c.channel.acquire(attempt.deadline) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        unprocessed.* = isTransient(err);
        return c.noConnection(attempt, err);
    };
    errdefer c.channel.release(shared);

    var fields: std.ArrayList(http2.Session.Field) = .empty;
    const is_https = http.url.isHttps(attempt.uri);
    const authority = try std.fmt.allocPrint(arena, "{f}", .{attempt.uri.fmt(.{
        .authority = true,
    })});
    const base = std.mem.trimEnd(u8, try std.fmt.allocPrint(arena, "{f}", .{
        attempt.uri.fmt(.{ .path = true }),
    }), "/");
    try fields.appendSlice(arena, &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = if (is_https) "https" else "http" },
        .{ .name = ":path", .value = try std.mem.concat(arena, u8, &.{ base, request.path }) },
        .{ .name = ":authority", .value = std.mem.trimStart(u8, authority, "/") },
    });
    if (attempt.deadline.toDurationFromNow(io)) |left| try fields.append(arena, .{
        .name = "grpc-timeout",
        .value = timeoutText(try arena.create([9]u8), left.raw),
    });
    try fields.appendSlice(arena, &.{
        .{ .name = "te", .value = "trailers" },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "user-agent", .value = c.user_agent },
    });
    if (c.compression) |by| {
        try fields.append(arena, .{ .name = "grpc-accept-encoding", .value = by.name });
        if (request.compress)
            try fields.append(arena, .{ .name = "grpc-encoding", .value = by.name });
    }
    for ([_][]const Header{ attempt.credentials, attempt.metadata }, 0..) |some, i| {
        for (some) |h| try fields.append(arena, .{
            .name = h.name,
            .value = h.value,
            .secret = i == 0 or redact.isSecretName(h.name),
        });
    }
    if (c.trace != null) {
        const shown = try arena.alloc(Header, fields.items.len);
        for (fields.items, shown) |f, *h| h.* = .{ .name = f.name, .value = f.value };
        c.report(arena, .{ .request = .{
            .method = .POST,
            .url = try std.mem.concat(arena, u8, &.{ c.channel.url, request.path }),
            .headers = shown,
            .body = null,
        } }, attempt.secrets.items);
    }
    const call = try arena.create(Call);
    const stream = shared.connection.open(fields.items, attempt.deadline) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        unprocessed.* = err == error.GoingAway;
        return c.noConnection(attempt, err);
    };
    call.* = .{
        .client = c,
        .shared = shared,
        .stream = stream,
        .request = request,
        .deadline = attempt.deadline,
        .started = started,
        .compress = request.compress,
        .secrets = attempt.secrets.items,
        .arena = arena,
    };
    return call;
}

/// Eight digits at most, and a unit; rounded up, since less than there is would be wrong.
fn timeoutText(buffer: *[9]u8, left: Io.Duration) []const u8 {
    var number: u64 = @intCast(std.math.clamp(left.nanoseconds, 1, std.math.maxInt(u63)));
    for ([_]struct { u8, u64 }{
        .{ 'n', 1000 }, .{ 'u', 1000 }, .{ 'm', 1000 }, .{ 'S', 60 }, .{ 'M', 60 }, .{ 'H', 1 },
    }) |unit| {
        if (number <= 99_999_999)
            return std.fmt.bufPrint(buffer, "{d}{c}", .{ number, unit[0] }) catch unreachable;
        number = std.math.divCeil(u64, number, unit[1]) catch unreachable;
    }
    unreachable; // 2^63 ns are 292 years
}

test timeoutText {
    var buffer: [9]u8 = undefined;
    for ([_]struct { i96, []const u8 }{
        .{ -5, "1n" },
        .{ 99_999_999, "99999999n" },
        .{ 100_000_001, "100001u" },
        .{ 30_000_000_000, "30000000u" },
        .{ 3_600_000_000_001, "3600001m" },
        .{ std.math.maxInt(i96), "2562048H" },
    }) |case| try std.testing.expectEqualStrings(
        case[1],
        timeoutText(&buffer, .{ .nanoseconds = case[0] }),
    );
}

/// No connection for this call.
fn noConnection(c: *Client, attempt: *const Attempt, cause: anyerror) Error {
    const arena = attempt.arena;
    const message = switch (cause) {
        error.UnknownHostName => "there is no such host",
        error.ConnectionRefused => "the connection was refused",
        error.Timeout => "no connection in time",
        error.GoingAway => "the server is ending the connection",
        error.TlsNotSet => "this program was made without TLS",
        error.Http2NotAgreed => "the server does not speak HTTP/2 over TLS",
        error.CertificateHostMismatch => "the server's certificate is for another host",
        error.CertificateExpired => "the server's certificate has expired",
        error.TlsCertificateNotVerified => "the server's certificate is from no known authority",
        error.AuthoritiesNotRead => "the authorities for certificates cannot be read",
        error.CertificateNotRead => "the client's own certificate or key is missing or cannot be read",
        error.InvalidCertificate => "the client's own certificate is not one in PEM form",
        error.NoKey, error.InvalidKey => "the client's own key is not one in PEM form",
        error.EncryptedKey => "the client's own key has a passphrase",
        error.UnsupportedKey => "the client's own key is not P-256, P-384, or RSA of 2048 to 4096 bits",
        error.ClientCertificateRequired => "the server wants a client certificate",
        error.ClientCertificateRefused => "the server refused the client's certificate",
        error.KeyMismatch => "the client's own key is not its certificate's",
        error.TlsClientCertificateNotSupported => "the server wants a client certificate over " ++
            "TLS 1.2, and only TLS 1.3 is supported for that",
        error.InvalidUrl => "not a URL to connect to",
        else => try std.fmt.allocPrint(arena, "no connection could be made ({t})", .{cause}),
    };
    const is_late = cause == error.Timeout and isPast(attempt.deadline, c.channel.io);
    c.failure = .{
        .url = c.channel.url,
        .path = attempt.request.path,
        .code = if (is_late) .deadline_exceeded else .unavailable,
        .message = message,
    };
    const err: Error = if (is_late) error.Timeout else error.RequestFailed;
    c.report(arena, .{ .failure = cause }, attempt.secrets.items);
    return err;
}

/// Whether making the connection again may help.
fn isTransient(cause: anyerror) bool {
    return switch (cause) {
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.HostUnreachable,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.Timeout,
        error.NameServerFailure,
        error.GoingAway,
        => true,
        else => false,
    };
}

fn report(
    c: *Client,
    arena: Allocator,
    event: http.Trace.Event,
    secrets: []const []const u8,
) void {
    const trace = c.trace orelse return;
    // A writer does not say that it was canceled, and a task is told only once.
    const io = c.channel.io;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    trace.report(trace, arena, event, secrets);
}
