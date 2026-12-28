//! A client of a web API, for a command-line program that is its front end: a base URL, JSON
//! in and out as Zig types, credentials, retries, and errors to show. It makes its requests
//! with your `std.http.Client`, which may go through a `sys.Proxy`.
//!
//! ```zig
//! var api: sys.http.Client = .{
//!     .client = &http_client,
//!     .base_url = "https://api.example.com/v1",
//!     .user_agent = "brew/1.2.0",
//!     .auth = &.{.{ .bearer = .from(&login) }}, // a `sys.login.Login`
//! };
//! const order = api.json(Order, arena, .{
//!     .method = .POST,
//!     .path = try sys.http.path(arena, "/shops/{shop}/orders", .{ .shop = shop }),
//!     .query = try sys.http.query(arena, .{ .dry_run = true }),
//!     .body = try .json(arena, .{ .drink = "latte" }),
//! }) catch |err| return if (api.failure) |f| ctx.fail("{f}", .{f}) else err;
//! ```
//!
//! - **Calls**: `json` decodes the answer, `send` returns it, and both fail with
//!   error.HttpStatus unless it is 2xx; `fetch` returns it whatever its status. `pages`
//!   follows `Link: rel="next"`. `open` gives the body as it arrives, `events` as server-sent
//!   events.
//! - **Memory**: all a call allocates, its result included, is in the arena it is given.
//! - **Errors** are those of `Error`, or whatever a `TokenSource` failed with. `failure` then
//!   says what happened, in the server's words where it had some, and without a secret.
//! - **Retries** (`retry`) are for connections that fail, timeouts, and 408, 429, 500, 502,
//!   503, and 504 (and a 403 that is a rate limit's), and only of requests that are safe to
//!   repeat: GET, HEAD, PUT, DELETE, OPTIONS, QUERY, one with an idempotency key, or one said to be
//!   `repeatable`. A `Retry-After`, or the reset of a used up rate limit, is waited for; one
//!   longer than `retry.max_server_delay` ends the attempts at once.
//! - **Large bodies** (`Body.file`, `Body.stream`, parts of `Body.multipart`) are read as they
//!   are sent, while an answer is listened for: a server that says no is believed at once. One
//!   from a stream that was read from cannot be sent again, so it is not retried, nor
//!   redirected with (307, 308); a file can. Before a megabyte or more, or an unknown length,
//!   the server is asked whether it wants it (`Expect: 100-continue`), for a second at most.
//! - **Credentials** (`auth`, and `headers`) go to `base_url`'s scheme, host, and port only,
//!   and never over plain http, except to this machine. A redirect elsewhere is followed
//!   without them, and not at all from https to http, or where it would take a body along.
//!
//! One task at a time: give each its own copy, all on the same `std.http.Client`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const Method = http.Method;
const Header = http.Header;
const flate = std.compress.flate;
const HostName = Io.net.HostName;
const secure = @import("../security/secure.zig");
const oauth = @import("../security/oauth.zig");
const retries = @import("../system/retry.zig");
const download = @import("../distribution/download.zig");
const url = @import("url.zig");
const redact = @import("redact.zig");
const sse = @import("sse.zig");
const Body = @import("Body.zig");
const Response = @import("Response.zig");
const Revalidation = @import("Revalidation.zig");
const Trace = @import("Trace.zig");
const Upload = @import("Upload.zig");
const Failure = Response.Failure;

const Client = @This();

client: *http.Client,
/// `https://api.example.com/v1`: paths are put after it, as text.
base_url: []const u8,
/// Sent with every request to `base_url`'s server, unless the request has the same header.
headers: []const Header = &.{},
user_agent: []const u8 = "termancy",
/// All of these go with each request.
auth: []const Auth = &.{},
/// The longest one attempt may take, redirects and body included; for `open` and `events`,
/// up to the start of the body. With a body in pieces it starts again whenever more of that is
/// sent, and stands still while a stream is read. Without concurrency in the `Io` there is no
/// limit.
timeout: ?Io.Duration = .fromSeconds(30),
/// How often, and how long to wait in between; `attempts = 1` for never again.
retry: retries.Options = .{},
max_redirects: u16 = 5,
/// The largest body taken whole, decompressed.
max_size: usize = 16 << 20,
/// Asks again only whether what it has is still right.
cache: ?Revalidation = null,
/// Shows what is sent and received, for a flag such as `--debug-http`.
trace: ?Trace = null,
/// Why the last call failed; null after one that did not. In that call's arena.
failure: ?Failure = null,
/// When a connection was last used.
last_used: ?Io.Timestamp = null,

/// A credential.
pub const Auth = union(enum) {
    /// `Authorization: Bearer <token>`, for a token that does not change.
    token: []const u8,
    /// The same, with tokens that are renewed.
    bearer: TokenSource,
    basic: struct { user: []const u8, password: []const u8 },
    /// A key in a header, such as `X-Api-Key`, or a `Cookie`.
    header: Header,
    /// A key in the query.
    query: url.Param,
};

/// Where access tokens come from.
pub const TokenSource = struct {
    context: *anyopaque,
    /// The token to use, in `arena`, or, with `rejected`, one instead of that, which the
    /// server refused with 401. Asked for once each per call. Its errors are the call's.
    get: *const fn (
        context: *anyopaque,
        arena: Allocator,
        rejected: ?[]const u8,
    ) anyerror![]const u8,

    /// `login` is a pointer to a `sys.login.Login`, or to anything with its `accessToken` and
    /// `accessTokenAfter`.
    pub fn from(login: anytype) TokenSource {
        const get = struct {
            fn get(context: *anyopaque, arena: Allocator, rejected: ?[]const u8) ![]const u8 {
                const l: @TypeOf(login) = @ptrCast(@alignCast(context));
                return if (rejected) |token|
                    l.accessTokenAfter(arena, token)
                else
                    l.accessToken(arena);
            }
        }.get;
        return .{ .context = login, .get = get };
    }
};

pub const Request = struct {
    method: Method = .GET,
    /// What comes after `base_url` (see `url.path`), or a whole URL, such as one an answer
    /// named. On another server than `base_url`'s it gets this request's `headers` and
    /// `auth`, and none of the client's.
    path: []const u8,
    /// `a=1&b=2` (see `url.query`), added to what `path` has.
    query: []const u8 = "",
    headers: []const Header = &.{},
    body: ?Body = null,
    /// In place of the client's.
    auth: ?[]const Auth = null,
    /// In place of the client's.
    timeout: ?Io.Duration = null,
    /// Sent as `Idempotency-Key`: the server does the work once, however often this comes, so
    /// it may be repeated. Make one for each thing to do (`std.fmt.bytesToHex` of
    /// `io.random`'s bytes), not for each call.
    idempotency_key: ?[]const u8 = null,
    /// Told how much of the body was sent, from the task that sends it. For a body in pieces.
    progress: ?download.Progress = null,
    /// Whether sending this again does no harm; null goes by the method and the key.
    repeatable: ?bool = null,

    fn isRepeatable(r: Request) bool {
        return r.repeatable orelse (r.method.idempotent() or r.idempotency_key != null or
            Response.find(r.headers, "idempotency-key") != null);
    }
};

/// What a call fails with, besides a `TokenSource`'s own errors.
pub const Error = error{
    /// The request cannot be sent: its URL is none, or a header has a line break in it.
    InvalidRequest,
    /// Credentials would go over plain http to another machine.
    InsecureUrl,
    /// No connection, or it broke off, TLS, or an answer that is not HTTP.
    RequestFailed,
    /// An attempt took longer than `timeout`.
    Timeout,
    TooManyRedirects,
    /// To plain http from https, or to another server with a body or a credential in the URL.
    UnsafeRedirect,
    /// The body could not be read to the end it was said to have, or would have to be sent again
    /// and cannot be.
    BodyFailed,
    /// The answer's status is not 2xx.
    HttpStatus,
    /// The body is larger than `max_size`.
    TooLarge,
    /// The body is not what was asked for.
    InvalidResponse,
} || Allocator.Error || Io.Cancelable;

/// The answer, whatever its status.
pub fn fetch(c: *Client, arena: Allocator, request: Request) anyerror!Response {
    var call = try c.prepare(arena, request, .whole);
    return c.answer(&call);
}

/// The answer, which is error.HttpStatus unless its status is 2xx.
pub fn send(c: *Client, arena: Allocator, request: Request) anyerror!Response {
    var call = try c.prepare(arena, request, .whole);
    const response = try c.answer(&call);
    try c.check(&call, response);
    return response;
}

/// The answer's body as a `T`: `void` for a body of no interest, an optional where there may
/// be none (204). Fields that `T` does not have are ignored.
pub fn json(c: *Client, comptime T: type, arena: Allocator, request: Request) anyerror!T {
    const response = try c.send(arena, request);
    return response.json(T, arena) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        c.failure = .{
            .method = request.method,
            .url = Response.withoutQuery(response.url),
            .status = response.status,
            .message = try std.fmt.allocPrint(arena, "not the JSON expected ({t})", .{err}),
        };
        return error.InvalidResponse;
    };
}

/// The answers to `request` and to the links with `rel="next"` that follow from it. For a
/// cursor in the body, repeat the call instead:
///
/// ```zig
/// var cursor: ?[]const u8 = null; // left out of the query while null
/// while (true) {
///     const page = try api.json(Page, arena, .{
///         .path = "/orders",
///         .query = try sys.http.query(arena, .{ .cursor = cursor }),
///     });
///     ...
///     cursor = page.next_cursor orelse break;
/// }
/// ```
pub fn pages(c: *Client, arena: Allocator, request: Request) Pages {
    return .{ .client = c, .arena = arena, .request = request };
}

pub const Pages = struct {
    client: *Client,
    /// May be changed, or reset, between pages, once the one before is done with and `request`
    /// is copied out of it.
    arena: Allocator,
    /// The next page's; null after the last.
    request: ?Request,

    /// The next page, or null after the last.
    pub fn next(p: *Pages) anyerror!?Response {
        const request = p.request orelse return null;
        const page = try p.client.send(p.arena, request);
        p.request = null;
        const link = page.link(p.arena, "next") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUrl => return p.stop(request, page, "the link to the next page is no URL"),
        } orelse return page;
        if (std.mem.eql(u8, link, page.url))
            return p.stop(request, page, "the link to the next page is to the same one");
        var following = request;
        following.path = link;
        following.query = "";
        // The first may have led to another server already, without them.
        const from = if (isWhole(request.path)) request.path else p.client.base_url;
        if (!url.sameOrigin(link, from)) {
            following.headers = &.{};
            following.auth = &.{};
        }
        p.request = following;
        return page;
    }

    fn stop(p: *Pages, request: Request, page: Response, message: []const u8) Error {
        p.client.failure = .{
            .method = request.method,
            .url = Response.withoutQuery(page.url),
            .message = message,
        };
        return error.InvalidResponse;
    }
};

/// The answer with its body unread, which is error.HttpStatus unless its status is 2xx.
/// `close` it. The stream is in `arena`. Reading it has no time limit; cancel the task.
pub fn open(c: *Client, arena: Allocator, request: Request) anyerror!*Stream {
    return c.openAs(arena, request, .stream);
}

fn openAs(c: *Client, arena: Allocator, request: Request, kind: Kind) anyerror!*Stream {
    var call = try c.prepare(arena, request, kind);
    const s = try c.perform(&call);
    errdefer s.close();
    try c.check(&call, s.head);
    return s;
}

/// An answer whose body is read as it arrives.
pub const Stream = struct {
    head: Response,
    /// The body, decompressed. When it fails with error.ReadFailed, `readError` says why. At
    /// its end, `isWhole` says whether the server sent all it had announced.
    reader: *Io.Reader,
    request: http.Client.Request,
    /// Whether credentials went to the server that answered.
    trusted: bool,
    is_open: bool = true,
    /// The request's body, if it may still be on its way.
    upload: ?*Upload = null,
    /// Not all of it was sent, so the connection is of no more use.
    cut: bool = false,
    buffer: [4096]u8,
    decompress: flate.Decompress,

    /// Ends the connection, unless all of the body was read.
    pub fn close(s: *Stream) void {
        if (!s.is_open) return;
        s.is_open = false;
        s.endUpload();
        if (s.cut) if (s.request.connection) |connection| {
            connection.closing = true;
        };
        // Else `deinit` would wait for the rest of the body, which may never end.
        if (s.request.reader.state != .ready) if (s.request.connection) |connection| {
            connection.closing = true;
        };
        s.request.deinit();
    }

    fn endUpload(s: *Stream) void {
        const upload = s.upload orelse return;
        upload.stop();
        if (!upload.whole) s.cut = true;
    }

    pub fn readError(s: *const Stream) error{ RequestFailed, OutOfMemory, Canceled } {
        return narrow(causeOf(&s.request, error.ReadFailed));
    }

    pub fn isWhole(s: *const Stream) bool {
        return s.request.reader.state == .ready or s.request.reader.state == .body_none;
    }
};

pub const EventOptions = struct {
    /// When the stream ends or breaks off, connect again after the time the server gave (or
    /// three seconds), with the last event's ID in `Last-Event-ID`, until it answers 204 or
    /// with an error. Only for a request that is safe to repeat.
    reconnect: bool = false,
    /// The longest event taken.
    max_event: usize = (sse.Options{}).max_size,
};

/// The answer's server-sent events, as they arrive. `deinit` it. What `request` points to
/// must stay as long as it does.
pub fn events(
    c: *Client,
    arena: Allocator,
    request: Request,
    options: EventOptions,
) anyerror!Events {
    c.failure = null;
    if (options.reconnect and !request.isRepeatable()) return c.refuse(
        request,
        error.InvalidRequest,
        "a stream that connects again needs a request that is safe to repeat",
    );
    const gpa = c.client.allocator;
    var e: Events = .{
        .client = c,
        .arena = arena,
        .request = request,
        .options = options,
        .parser = .init(gpa, .{ .max_size = options.max_event }),
        .connection = .init(gpa),
    };
    errdefer e.deinit();
    try e.connect();
    return e;
}

pub const Events = struct {
    client: *Client,
    /// For `Client.failure`.
    arena: Allocator,
    request: Request,
    options: EventOptions,
    parser: sse.Parser,
    /// What one connection allocated.
    connection: std.heap.ArenaAllocator,
    /// Null once it is over.
    stream: ?*Stream = null,
    /// What arrived and is not parsed.
    rest: []const u8 = "",

    /// Waits for the next event, whose strings are valid until the next call; null when the
    /// stream is over. Cancel the task to stop waiting.
    pub fn next(e: *Events) anyerror!?sse.Event {
        while (true) {
            const event = e.parser.next(&e.rest) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLarge => return e.fail(error.TooLarge, "an event is too large"),
            };
            if (event) |found| return found;
            const s = e.stream orelse return null;
            if (s.reader.peekGreedy(1)) |bytes| {
                // Still there until the next read.
                s.reader.toss(bytes.len);
                e.rest = bytes;
                continue;
            } else |err| {
                const cause = narrow(causeOf(&s.request, err));
                const ended = err == error.EndOfStream and s.isWhole();
                e.disconnect();
                if (cause != error.RequestFailed) return cause;
                if (!e.options.reconnect) {
                    if (ended) return null;
                    return e.fail(error.RequestFailed, "the stream broke off");
                }
            }
            const io = e.client.client.io;
            const most = e.client.retry.max_server_delay.nanoseconds;
            const asked = (e.parser.retry orelse Io.Duration.fromSeconds(3)).nanoseconds;
            const wait: Io.Duration = .{
                .nanoseconds = @max(100 * std.time.ns_per_ms, @min(asked, most)),
            };
            e.client.report(e.arena, .{ .retry = wait }, &.{});
            try io.sleep(wait, .awake);
            e.parser.reconnected();
            try e.connect();
        }
    }

    pub fn deinit(e: *Events) void {
        e.disconnect();
        e.parser.deinit();
        e.connection.deinit();
        e.* = undefined;
    }

    fn disconnect(e: *Events) void {
        if (e.stream) |s| s.close();
        e.stream = null;
        e.rest = "";
    }

    fn connect(e: *Events) anyerror!void {
        const c = e.client;
        _ = e.connection.reset(.retain_capacity);
        const arena = e.connection.allocator();
        // It would go with the connection.
        errdefer if (c.failure) |f| {
            c.failure = f.dupe(e.arena) catch null;
        };
        var request = e.request;
        const id = e.parser.lastId();
        if (id.len > 0) request.headers = try std.mem.concat(arena, Header, &.{
            request.headers, &.{.{ .name = "last-event-id", .value = id }},
        });
        const s = try c.openAs(arena, request, .events);
        // How a server ends it for good.
        if (s.head.status == .no_content) return s.close();
        errdefer s.close();
        const kind = s.head.header("content-type") orelse "";
        if (!std.ascii.startsWithIgnoreCase(kind, "text/event-stream"))
            return e.fail(error.InvalidResponse, "not a stream of events");
        e.stream = s;
    }

    fn fail(e: *Events, err: Error, message: []const u8) anyerror {
        return e.client.refuse(e.request, err, message);
    }
};

// -- One call ------------------------------------------------------------------------------

/// Whether the body is read whole, or left to the caller.
const Kind = enum { whole, stream, events };

const Call = struct {
    arena: Allocator,
    request: Request,
    kind: Kind,
    /// Without the credentials.
    url: []const u8,
    headers: []const Header,
    auth: []const Auth,
    repeatable: bool,
    /// Made of `auth`.
    credentials: []const Header = &.{},
    params: []const url.Param = &.{},
    /// The one a `TokenSource` gave last.
    token: ?[]const u8 = null,
    /// Not to be shown.
    secrets: std.ArrayList([]const u8) = .empty,
    /// Where the last request went, and why it failed.
    at: []const u8,
    cause: anyerror = error.Unexpected,
    note: []const u8 = "",
    activity: Upload.Activity = .{},

    /// Whether the body, if any, is still there to be sent (again).
    fn hasBody(call: *const Call) bool {
        const body = call.request.body orelse return true;
        return body.canRepeat() or !call.activity.consumed.load(.monotonic);
    }

    /// Notes why an attempt failed.
    fn failed(call: *Call, err: anyerror) AttemptError {
        call.cause = err;
        call.note = "";
        return narrow(err);
    }

    fn refused(call: *Call, err: AttemptError, note: []const u8) AttemptError {
        call.note = note;
        return err;
    }
};

const AttemptError = Error;

fn prepare(c: *Client, arena: Allocator, request: Request, kind: Kind) anyerror!Call {
    c.failure = null;
    const is_whole = isWhole(request.path);
    const target = if (is_whole) request.path else target: {
        if (std.mem.findAny(u8, c.base_url, "?#") != null)
            return c.refuse(request, error.InvalidRequest, "a base URL has no query");
        const base = std.mem.trimEnd(u8, c.base_url, "/");
        const glued = request.path.len == 0 or request.path[0] == '/' or request.path[0] == '?';
        break :target try std.mem.concat(arena, u8, &.{
            base, if (glued) "" else "/", request.path,
        });
    };
    const whole = try withQuery(arena, target, request.query);
    const uri = url.parse(whole) catch
        return c.refuse(request, error.InvalidRequest, "not a URL to send a request to");
    const trusted = !is_whole or url.sameOrigin(whole, c.base_url);
    if (request.method == .CONNECT or request.method == .TRACE)
        return c.refuse(request, error.InvalidRequest, "not a method of an API");

    var headers: std.ArrayList(Header) = .empty;
    try headers.appendSlice(arena, request.headers);
    if (request.idempotency_key) |key|
        try headers.append(arena, .{ .name = "idempotency-key", .value = key });
    const own = headers.items.len;
    if (trusted) for (c.headers) |h| {
        if (Response.find(headers.items[0..own], h.name) == null) try headers.append(arena, h);
    };
    for ([_]Header{
        .{ .name = "accept", .value = switch (kind) {
            .whole => "application/json, */*;q=0.5",
            .stream => "*/*",
            .events => "text/event-stream",
        } },
        .{ .name = "user-agent", .value = c.user_agent },
        // A compressed stream would be held back until there is enough to compress.
        .{
            .name = "accept-encoding",
            .value = if (kind == .whole) "gzip, deflate" else "identity",
        },
        .{ .name = "content-type", .value = if (request.body) |b| b.content_type else "" },
    }) |h| {
        if (h.value.len > 0 and Response.find(headers.items, h.name) == null)
            try headers.append(arena, h);
    }

    var call: Call = .{
        .arena = arena,
        .request = request,
        .kind = kind,
        .url = whole,
        .at = whole,
        .headers = headers.items,
        .auth = request.auth orelse if (trusted) c.auth else &.{},
        .repeatable = request.isRepeatable(),
    };
    var secret = call.auth.len > 0;
    for (headers.items) |h| {
        if (!isHeader(h)) return c.refuse(
            request,
            error.InvalidRequest,
            "a header is not one, or has a line break in it",
        );
        if (!redact.isSecretName(h.name)) continue;
        secret = true;
        try call.secrets.append(arena, h.value);
        // `Bearer abc`: the server may repeat `abc`.
        if (std.mem.findScalarLast(u8, h.value, ' ')) |space|
            try call.secrets.append(arena, h.value[space + 1 ..]);
    }
    if (secret and !url.isPrivate(uri))
        return c.refuse(request, error.InsecureUrl, "credentials are not sent over plain http");
    try c.authenticate(&call, null);
    return call;
}

fn isWhole(path: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(path, "http://") or
        std.ascii.startsWithIgnoreCase(path, "https://");
}

/// Makes the credentials of `call.auth`, with a new token in place of `rejected`.
fn authenticate(c: *Client, call: *Call, rejected: ?[]const u8) anyerror!void {
    const arena = call.arena;
    var headers: std.ArrayList(Header) = .empty;
    var params: std.ArrayList(url.Param) = .empty;
    for (call.auth) |auth| {
        const header: Header = switch (auth) {
            .token, .bearer => header: {
                const token = switch (auth) {
                    .bearer => |source| token: {
                        call.token = try source.get(source.context, arena, rejected);
                        break :token call.token.?;
                    },
                    else => auth.token,
                };
                try call.secrets.append(arena, token);
                break :header .{
                    .name = "authorization",
                    .value = try std.mem.concat(arena, u8, &.{ "Bearer ", token }),
                };
            },
            .basic => |basic| header: {
                const both = try std.mem.concat(arena, u8, &.{ basic.user, ":", basic.password });
                const value = try std.fmt.allocPrint(arena, "Basic {b64}", .{both});
                try call.secrets.appendSlice(arena, &.{ basic.password, value["Basic ".len..] });
                break :header .{ .name = "authorization", .value = value };
            },
            .header => |header| header: {
                try call.secrets.append(arena, header.value);
                break :header header;
            },
            .query => |param| {
                try params.append(arena, param);
                var encoded: Io.Writer.Allocating = .init(arena);
                oauth.writePercentEncoded(&encoded.writer, param.value) catch
                    return error.OutOfMemory;
                try call.secrets.appendSlice(arena, &.{ param.value, encoded.written() });
                continue;
            },
        };
        if (!isHeader(header)) return c.refuse(
            call.request,
            error.InvalidRequest,
            "a credential has a line break or another control character in it",
        );
        // The caller's own goes first.
        if (Response.find(call.headers, header.name) == null) try headers.append(arena, header);
    }
    call.credentials = headers.items;
    call.params = params.items;
}

fn refuse(c: *Client, request: Request, err: Error, message: []const u8) Error {
    const shown = Response.withoutQuery(request.path);
    c.failure = .{
        .method = request.method,
        // Not what may be a password: `https://user:password@host/`.
        .url = if (std.mem.findScalarLast(u8, shown, '@')) |at| shown[at + 1 ..] else shown,
        .message = message,
    };
    return err;
}

/// `perform` for an answer taken whole, through the cache.
fn answer(c: *Client, call: *Call) anyerror!Response {
    const io = c.client.io;
    const cache = c.cache orelse return (try c.perform(call)).head;
    if (call.request.method != .GET) return (try c.perform(call)).head;
    for ([_][]const u8{ "if-none-match", "if-modified-since", "range" }) |name| {
        if (Response.find(call.headers, name) != null) return (try c.perform(call)).head;
    }
    const plain = call.headers;
    const key = try cacheKey(call, plain);
    const kept = try cache.load(cache, call.arena, io, &key);
    if (kept) |old| {
        const condition: Header = if (old.header("etag")) |etag|
            .{ .name = "if-none-match", .value = etag }
        else
            .{ .name = "if-modified-since", .value = old.header("last-modified") orelse "" };
        if (isHeader(condition))
            call.headers = try std.mem.concat(call.arena, Header, &.{ plain, &.{condition} });
    }
    var response = (try c.perform(call)).head;
    const new_key = try cacheKey(call, plain); // the token may have been renewed
    if (response.status == .not_modified) if (kept) |old| {
        if (!std.mem.eql(u8, &key, &new_key)) try cache.store(cache, call.arena, io, &new_key, old);
        // What the server says now goes first (RFC 9111, section 3.2).
        const now = response.headers;
        response = old;
        response.headers = try std.mem.concat(call.arena, Header, &.{ now, old.headers });
        return response;
    };
    if (response.status == .ok) try cache.store(cache, call.arena, io, &new_key, response);
    return response;
}

fn cacheKey(call: *const Call, headers: []const Header) Allocator.Error!Revalidation.Key {
    const target = try withParams(call.arena, call.url, call.params);
    return Revalidation.keyOf(target, &.{ headers, call.credentials });
}

/// error.HttpStatus, and the failure, unless the status is 2xx.
fn check(c: *Client, call: *const Call, response: Response) Error!void {
    if (response.isSuccess()) return;
    c.failure = try .of(
        call.arena,
        call.request.method,
        response,
        call.secrets.items,
        .now(c.client.io, .real),
    );
    return error.HttpStatus;
}

/// The last attempt's answer.
fn perform(c: *Client, call: *Call) anyerror!*Stream {
    const io = c.client.io;
    var backoff: retries.Backoff = .init(io, c.retry);
    var renewed = false;
    while (true) {
        if (c.attemptWithin(call)) |s| {
            errdefer s.close();
            const again = s.head.status == .unauthorized and s.trusted and !renewed and
                call.hasBody();
            if (again) if (call.token) |old| {
                renewed = true;
                try c.authenticate(call, old);
                if (!secure.eql(old, call.token.?)) {
                    s.close();
                    continue;
                }
            };
            const delay = s.head.retryDelay(.now(io, .real));
            const repeatable = call.repeatable and call.hasBody();
            if (!repeatable or !isBusy(s.head.status, delay)) return s;
            // Trying before then would only be refused again.
            if (delay) |d| if (d.nanoseconds > c.retry.max_server_delay.nanoseconds) return s;
            const wait = backoff.next(.now(io, .awake), error.HttpStatus, delay) orelse return s;
            s.close();
            try c.pause(call, wait);
        } else |err| {
            if (call.repeatable and call.hasBody() and isTransient(err, call.cause)) {
                if (backoff.next(.now(io, .awake), err, null)) |wait| {
                    try c.pause(call, wait);
                    continue;
                }
            }
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            c.failure = .{
                .method = call.request.method,
                .url = Response.withoutQuery(call.at),
                .message = call.note,
            };
            if (call.note.len == 0) c.failure.?.message = try explain(call.arena, call.cause);
            return err;
        }
    }
}

fn report(c: *Client, arena: Allocator, event: Trace.Event, secrets: []const []const u8) void {
    const trace = c.trace orelse return;
    // A writer does not say that it was canceled, and a task is told only once.
    const protection = c.client.io.swapCancelProtection(.blocked);
    defer _ = c.client.io.swapCancelProtection(protection);
    trace.report(trace, arena, event, secrets);
}

fn pause(c: *Client, call: *Call, wait: Io.Duration) Io.Cancelable!void {
    c.report(call.arena, .{ .retry = wait }, call.secrets.items);
    return c.client.io.sleep(wait, .awake);
}

fn isBusy(status: http.Status, delay: ?Io.Duration) bool {
    return switch (status) {
        .request_timeout,
        .too_many_requests,
        .internal_server_error,
        .bad_gateway,
        .service_unavailable,
        .gateway_timeout,
        => true,
        .forbidden => delay != null, // GitHub's rate limits
        else => false,
    };
}

fn isTransient(err: AttemptError, cause: anyerror) bool {
    return switch (err) {
        error.Timeout => true,
        error.RequestFailed => switch (cause) {
            error.UnknownHostName,
            error.InvalidHostName,
            error.TlsInitializationFailed,
            error.CertificateBundleLoadFailure,
            error.HttpContentEncodingUnsupported,
            error.HttpHeadersOversize,
            => false,
            else => true,
        },
        else => false,
    };
}

fn explain(arena: Allocator, cause: anyerror) Allocator.Error![]const u8 {
    return switch (cause) {
        error.UnknownHostName => "there is no such host",
        error.ConnectionRefused => "the connection was refused",
        error.HttpConnectionClosing, error.EndOfStream => "the server closed the connection",
        error.TlsInitializationFailed => "no secure connection could be made",
        else => std.fmt.allocPrint(arena, "the request failed ({t})", .{cause}),
    };
}

fn attemptWithin(c: *Client, call: *Call) AttemptError!*Stream {
    const limit = call.request.timeout orelse c.timeout orelse return c.attempt(call);
    const io = c.client.io;
    const quiet = .{ &call.activity, io, limit };
    const result = download.within(io, Upload.Activity.quiet, quiet, attempt, .{ c, call }, {}, discard);
    return result catch |err| switch (err) {
        error.ConcurrencyUnavailable => c.attempt(call),
        error.Timeout => {
            c.report(call.arena, .{ .failure = err }, call.secrets.items);
            return call.refused(
                error.Timeout,
                try std.fmt.allocPrint(call.arena, "no answer within {f}", .{limit}),
            );
        },
        else => |e| e,
    };
}

fn discard(_: void, s: *Stream) void {
    s.close();
}

/// One request, as redirects lead it on.
const Hop = struct {
    url: []const u8,
    method: Method,
    body: ?Body,
    /// Still at the server that may have the credentials.
    trusted: bool = true,
    /// Whether to ask before a large body.
    expect: bool = true,
};

fn attempt(c: *Client, call: *Call) AttemptError!*Stream {
    var hop: Hop = .{
        .url = call.url,
        .method = call.request.method,
        .body = call.request.body,
    };
    var redirects: u16 = 0;
    while (true) : (redirects += 1) {
        call.at = hop.url;
        const started: Io.Timestamp = .now(c.client.io, .awake);
        const s = c.exchange(call, hop) catch |err| {
            if (err == error.RequestFailed)
                c.report(call.arena, .{ .failure = call.cause }, call.secrets.items);
            return err;
        };
        errdefer s.close();
        if (s.head.status == .expectation_failed and hop.expect and call.hasBody()) {
            if (s.upload) |upload| if (upload.expect) {
                // "I never heard of that": the body as it is, then.
                hop.expect = false;
                s.close();
                continue;
            };
        }
        const location = switch (s.head.status) {
            .moved_permanently,
            .found,
            .see_other,
            .temporary_redirect,
            .permanent_redirect,
            => s.head.header("location"),
            else => null,
        };
        // An error's body says why, and is short.
        const whole = location == null and (call.kind == .whole or !s.head.isSuccess());
        if (whole) try c.readWhole(call, s);
        const now: Io.Timestamp = .now(c.client.io, .awake);
        c.report(call.arena, .{ .response = .{
            .head = s.head,
            .body = if (whole) s.head.body else null,
            .elapsed = started.durationTo(now),
        } }, call.secrets.items);
        c.last_used = now;
        if (location == null) return s;
        if (redirects == c.max_redirects)
            return call.refused(error.TooManyRedirects, "redirected too often");
        hop = try follow(call, hop, s.head.status, location.?);
        s.close();
    }
}

fn follow(call: *Call, from: Hop, status: http.Status, location: []const u8) AttemptError!Hop {
    var hop = from;
    hop.url = url.resolve(call.arena, from.url, location) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => return call.refused(
            error.InvalidResponse,
            "redirected to what is not a URL",
        ),
    };
    const same = url.sameOrigin(from.url, hop.url);
    hop.trusted = from.trusted and same;
    if (switch (status) {
        .see_other => hop.method != .HEAD,
        .moved_permanently, .found => hop.method == .POST,
        else => false,
    }) {
        hop.method = .GET;
        hop.body = null;
    }
    const was = url.parse(from.url) catch unreachable; // it was sent
    const is = url.parse(hop.url) catch unreachable; // `resolve`
    const bad: ?[]const u8 = if (url.isHttps(was) and !url.isHttps(is))
        "redirected from https to plain http"
    else if (!same and hop.body != null)
        "redirected to another server, which would get the request's body"
    else if (!hop.trusted) bad: {
        for (call.secrets.items) |secret| if (secret.len > 0 and
            std.mem.find(u8, hop.url, secret) != null)
            break :bad "redirected to another server with a credential in the URL";
        break :bad null;
    } else null;
    if (bad) |why| return call.refused(error.UnsafeRedirect, why);
    if (hop.body != null and !call.hasBody())
        return call.refused(error.BodyFailed, "redirected, and the body cannot be sent again");
    return hop;
}

/// Sends one request and reads the head of the answer.
fn exchange(c: *Client, call: *Call, hop: Hop) AttemptError!*Stream {
    const arena = call.arena;
    var headers: std.ArrayList(Header) = .empty;
    for (call.headers) |h| {
        if (hop.body == null and std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
        if (hop.trusted or isHarmless(h.name)) try headers.append(arena, h);
    }
    var target = hop.url;
    if (hop.trusted) {
        try headers.appendSlice(arena, call.credentials);
        target = try withParams(arena, target, call.params);
    }
    c.report(arena, .{ .request = .{
        .method = hop.method,
        .url = target,
        .headers = headers.items,
        .body = hop.body,
    } }, call.secrets.items);
    const body: Body = hop.body orelse .{ .content_type = "" };
    const size = body.size();
    // std sends a body with some methods only; with the others it is written by hand.
    if (size != 0 and !hop.method.requestHasBody()) try headers.append(arena, if (size) |n| .{
        .name = "content-length",
        .value = try std.fmt.allocPrint(arena, "{d}", .{n}),
    } else .{ .name = "transfer-encoding", .value = "chunked" });
    const expect = hop.expect and body.pieces.len > 0 and
        (size == null or size.? > Upload.expect_from) and
        Response.find(headers.items, "expect") == null;
    if (expect) try headers.append(arena, .{ .name = "expect", .value = "100-continue" });

    const uri = url.parse(target) catch unreachable; // `prepare`, `resolve`
    const connection = try c.freshConnection(uri, call.repeatable);
    const s = try arena.create(Stream);
    s.* = .{
        .head = undefined,
        .reader = undefined,
        .trusted = hop.trusted,
        .buffer = undefined,
        .decompress = undefined,
        .request = c.client.request(hop.method, uri, .{
            // std would take credentials to a subdomain's sibling, and panics where http
            // leads to https (docs/zig-issues.md, issue 9).
            .redirect_behavior = .unhandled,
            .handle_continue = false,
            .connection = connection,
            .headers = .{
                .authorization = .omit,
                .user_agent = .omit,
                .accept_encoding = .omit,
                .content_type = .omit,
            },
            .extra_headers = headers.items,
        }) catch |err| return call.failed(err),
    };
    errdefer s.close();
    // A server that hangs up on a body may have said why.
    var unsent: ?anyerror = null;
    if (body.pieces.len > 0) {
        const upload = try arena.create(Upload);
        upload.* = .{
            .io = c.client.io,
            .request = &s.request,
            .body = body,
            .buffer = try arena.alloc(u8, 64 << 10),
            .progress = call.request.progress,
            .activity = &call.activity,
            .expect = expect,
        };
        s.upload = upload;
        upload.start() catch |err| {
            unsent = causeOf(&s.request, err);
        };
    } else write(&s.request, body.bytes) catch |err| {
        unsent = causeOf(&s.request, err);
        s.cut = true;
    };
    if (unsent) |err| if (err == error.Canceled) return error.Canceled;
    var response = while (true) {
        const response = s.request.receiveHead(&.{}) catch |err| {
            const cause = causeOf(&s.request, err);
            if (cause == error.Canceled) return error.Canceled;
            try sourceFailure(call, s);
            return call.failed(unsent orelse cause);
        };
        // `iterateHeaders` would run past its end (docs/zig-issues.md, issue 12).
        if (!std.mem.endsWith(u8, response.head.bytes, "\r\n\r\n"))
            return call.failed(error.HttpHeadersInvalid);
        // 103 Early Hints comes before the answer.
        if (response.head.status.class() != .informational) break response;
        if (response.head.status == .@"continue") if (s.upload) |upload|
            upload.go.set(c.client.io);
    };
    // One that goes well may still be reading, as one that sends back what it gets.
    if (response.head.status.class() != .success) s.endUpload();
    const status = response.head.status;
    s.head = .{
        .status = status,
        .headers = try copyHeaders(arena, response.head),
        .url = hop.url,
    };
    if (hop.method == .HEAD or status == .no_content or status == .not_modified) {
        // Without a body, which std would wait for (docs/zig-issues.md, issue 11).
        s.request.reader.state = .ready;
        s.reader = .ending;
        return s;
    }
    const encoding = response.head.content_encoding;
    const reader = response.reader(&s.buffer);
    s.reader = switch (encoding) {
        .gzip, .deflate => reader: {
            const container: flate.Container = if (encoding == .gzip) .gzip else .zlib;
            const window = try arena.alloc(u8, flate.max_window_len);
            s.decompress = .init(reader, container, window);
            break :reader &s.decompress.reader;
        },
        else => reader, // identity: std refuses the others
    };
    return s;
}

/// error.BodyFailed if that is what ended the request.
fn sourceFailure(call: *Call, s: *Stream) AttemptError!void {
    s.endUpload();
    const err = (s.upload orelse return).source_failed orelse return;
    return call.refused(error.BodyFailed, switch (err) {
        error.FileShrank => "the file got shorter while it was sent",
        error.EndOfStream => "the body ended before the length it was said to have",
        else => try std.fmt.allocPrint(call.arena, "the body could not be read ({t})", .{err}),
    });
}

fn write(request: *http.Client.Request, bytes: []const u8) Io.Writer.Error!void {
    if (request.method.requestHasBody()) {
        request.transfer_encoding = .{ .content_length = bytes.len };
        var body = try request.sendBodyUnflushed(&.{});
        try body.writer.writeAll(bytes);
        try body.end();
    } else {
        try request.sendBodilessUnflushed();
        try request.connection.?.writer().writeAll(bytes);
    }
    try request.connection.?.flush();
}

fn readWhole(c: *Client, call: *Call, s: *Stream) AttemptError!void {
    const limit: Io.Limit = .limited(c.max_size);
    s.head.body = s.reader.allocRemaining(call.arena, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return call.refused(
            error.TooLarge,
            try std.fmt.allocPrint(call.arena, "the answer is over {d} bytes", .{c.max_size}),
        ),
        error.ReadFailed => failed: {
            const cause = causeOf(&s.request, err);
            if (cause == error.Canceled) return call.failed(cause);
            try sourceFailure(call, s);
            // Its status is worth more than nothing.
            if (s.cut and !s.head.isSuccess()) break :failed "";
            return call.failed(cause);
        },
    };
    if (s.cut and !s.head.isSuccess()) return s.close();
    // Behind a compressed body, the end of the chunks is still to be read.
    if (!s.isWhole()) _ = s.request.reader.interface.discard(.limited(1)) catch |err|
        return call.failed(causeOf(&s.request, err));
    if (!s.isWhole()) return call.failed(error.EndOfStream);
    // A server may take a body that was cut short for all of it.
    try sourceFailure(call, s);
    s.close();
}

/// Connections idle for longer than this are not used again, since servers close them.
const reuse_for: Io.Duration = .fromSeconds(2);

/// A connection to `uri`'s server that is open and not in use; null for a new one. That a server
/// has closed one is noticed only when a request fails, and one that must not be repeated would
/// be lost: so whether it has is asked first. It may still close it while the request is on
/// its way, as any server may at any time.
fn freshConnection(
    c: *Client,
    uri: std.Uri,
    repeatable: bool,
) Io.Cancelable!?*http.Client.Connection {
    const io = c.client.io;
    var buffer: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &buffer) catch return null; // `request` says so
    const recent = if (c.last_used) |last|
        last.durationTo(.now(io, .awake)).nanoseconds < reuse_for.nanoseconds
    else
        false;
    while (try c.client.connection_pool.findConnection(io, .{
        .host = host,
        .port = uri.port orelse if (url.isHttps(uri)) 443 else 80,
        .protocol = if (url.isHttps(uri)) .tls else .plain,
    })) |connection| {
        if (recent and isIdle(connection, repeatable)) return connection;
        connection.closing = true;
        c.client.connection_pool.release(connection, io);
    }
    return null;
}

/// Whether nothing has come on a connection nothing was asked on: not its end, nor an answer to
/// nobody.
fn isIdle(connection: *http.Client.Connection, repeatable: bool) bool {
    // Windows' sockets are not Winsock's here, and cannot be asked.
    if (builtin.os.tag == .windows) return repeatable;
    var fds = [_]std.posix.pollfd{.{
        .fd = connection.stream_reader.stream.socket.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    return (std.posix.poll(&fds, 0) catch return repeatable) == 0;
}

/// The error under one of a reader's or writer's.
fn causeOf(request: *const http.Client.Request, err: anyerror) anyerror {
    const connection = request.connection orelse return err;
    if (err == error.ReadFailed) {
        if (connection.stream_reader.err) |cause| return cause;
        if (request.reader.body_err) |cause| return cause;
    } else if (err == error.WriteFailed) {
        if (connection.stream_writer.err) |cause| return cause;
    }
    return err;
}

fn narrow(err: anyerror) error{ RequestFailed, OutOfMemory, Canceled } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.RequestFailed,
    };
}

fn copyHeaders(arena: Allocator, head: http.Client.Response.Head) Allocator.Error![]const Header {
    var list: std.ArrayList(Header) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |h| try list.append(arena, .{
        .name = try arena.dupe(u8, h.name),
        .value = try arena.dupe(u8, h.value),
    });
    return list.items;
}

/// Whether a header may go to a server that was not asked for by the caller.
fn isHarmless(name: []const u8) bool {
    for ([_][]const u8{
        "accept", "accept-encoding", "accept-language", "content-type", "user-agent",
    }) |known| if (std.ascii.eqlIgnoreCase(name, known)) return true;
    return false;
}

/// Whether a header can be sent as it is, and is not one that says where the request ends.
fn isHeader(h: Header) bool {
    if (h.name.len == 0) return false;
    for (h.name) |c| if (!std.ascii.isAlphanumeric(c) and
        std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    for (h.value) |c| if (std.ascii.isControl(c) and c != '\t') return false;
    for ([_][]const u8{ "host", "connection", "content-length", "transfer-encoding" }) |framing|
        if (std.ascii.eqlIgnoreCase(h.name, framing)) return false;
    return true;
}

fn withQuery(arena: Allocator, target: []const u8, query: []const u8) Allocator.Error![]const u8 {
    if (query.len == 0) return target;
    const separator = if (std.mem.findScalar(u8, target, '?') == null) "?" else "&";
    return std.mem.concat(arena, u8, &.{ target, separator, query });
}

/// `target` with those of `params` that it does not have, as one redirected to may.
fn withParams(
    arena: Allocator,
    target: []const u8,
    params: []const url.Param,
) Allocator.Error![]const u8 {
    var whole = target;
    for (params) |param| {
        const pair = try url.query(arena, @as([]const url.Param, &.{param}));
        const name = pair[0 .. std.mem.findScalar(u8, pair, '=').? + 1];
        const query = target[Response.withoutQuery(target).len..];
        var at: usize = 0;
        const has = while (std.mem.findPos(u8, query, at, name)) |found| : (at = found + 1) {
            if (found > 0 and (query[found - 1] == '&' or query[found - 1] == '?')) break true;
        } else false;
        if (!has) whole = try withQuery(arena, whole, pair);
    }
    return whole;
}
