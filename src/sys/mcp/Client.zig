//! A client of an MCP server: starts one as a child process and talks to it over its standard
//! input and output, or connects to one over Streamable HTTP.
//!
//! ```zig
//! var environ = try sys.mcp.Client.environment(gpa, ctx.environ); // no secrets of yours
//! defer environ.deinit();
//! const argv = &.{ "mcp-server-git", "-r", "." };
//! const client = try sys.mcp.Client.start(gpa, io, argv, &environ, .{});
//! defer client.close();
//! for (try client.tools(arena)) |tool| try out.print("{f}\n", .{Client.shown(tool.name)});
//! const result = client.call(arena, "git_log", .{ .max_count = 5 }, .{}) catch |err|
//!     return if (client.failure) |f| ctx.fail("{f}", .{f}) else err;
//! try out.print("{f}", .{result}); // or `try result.as(Log, arena)`
//!
//! // Over HTTP, with the credentials and the rules for them of `sys.http.Client`:
//! const client = try sys.mcp.Client.connect(gpa, .{
//!     .client = &http_client,
//!     .base_url = "https://mcp.example.com/mcp",
//!     .auth = &.{.{ .bearer = .from(&login) }},
//! }, .{});
//! ```
//!
//! - **Revisions**: 2026-07-28, and with `initialize` those from 2024-11-05 to 2025-11-25.
//! - **The server is not trusted.** No message may be longer than `Options.max_message`, or
//!   nest deeper than JSON of any use does; what is not a message, or answers nothing that was
//!   asked, is skipped. Names, descriptions, results, and errors are the server's words as they
//!   came: print them with `{f}` of `shown`, `Result`, or `Failure`, which keep escape
//!   sequences from the terminal, and do not take them for instructions.
//! - **Schemas** are given as they are. Nothing in one is fetched, and nothing is checked
//!   against one.
//! - **Memory**: what a call returns, and `failure`, is in the arena it is given.
//!
//! - **Several tasks** may call one client at once, over either transport; `gpa` must then be
//!   safe to use from several threads. Canceling a call, or its running out of time, ends that
//!   one alone. Give each its own `CallOptions.failure`: `Client.failure` is for one task.
//! - **A stream that breaks off** is taken up again where it was, if the server numbers its
//!   events (revisions 2025-03-26 to 2025-11-25). A call that may have run is never repeated.

const std = @import("std");
const builtin = @import("builtin");
const proctree = @import("proctree");
const withTimeout = @import("../distribution/download.zig").withTimeout;
const redact = @import("../http/redact.zig");
const sse = @import("../http/sse.zig");
const HttpClient = @import("../http/Client.zig");
const Response = @import("../http/Response.zig");
const Server = @import("Server.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const Stringify = std.json.Stringify;
const Environ = std.process.Environ;
const Header = std.http.Header;

const Client = @This();

gpa: Allocator,
io: Io,
options: Options,
link: Link,
/// The revision agreed on.
version: []const u8 = modern,
/// Who answers, in its own words.
server: Info = .{},
/// Why the last call failed that had no `CallOptions.failure`, where there is more to say than
/// the error's name.
failure: ?Failure = null,

/// Of `server` and `session`. Only what holds `renewing` allocates here.
state: std.heap.ArenaAllocator,
last_id: std.atomic.Value(u64) = .init(0),
/// Held while a session is opened in place of one that was lost.
renewing: Io.Mutex = .init,
/// `listen`, with what holds `renewing`.
listening: ?Io.Future(void) = null,
/// It can be told something now, or never.
is_heard: Io.Event = .unset,
/// Guards what follows, and `link.http.last_used`.
mutex: Io.Mutex = .init,
session: Session = .{},
/// Of `headers`.
listed: std.heap.ArenaAllocator,
/// Which arguments of which tool 2026-07-28 wants in HTTP headers too, as of the last list.
headers: std.StringHashMapUnmanaged([]const Mirrored) = .empty,

const modern = "2026-07-28";
/// The newest first.
const legacy = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
const field = struct {
    const version = "io.modelcontextprotocol/protocolVersion";
    const client = "io.modelcontextprotocol/clientInfo";
    const capabilities = "io.modelcontextprotocol/clientCapabilities";
    const server = "io.modelcontextprotocol/serverInfo";
};

/// What a request goes with.
const Session = struct {
    version: []const u8 = modern,
    /// Over HTTP, before 2026-07-28.
    id: ?[]const u8 = null,

    fn isModern(s: Session) bool {
        return std.mem.eql(u8, s.version, modern);
    }

    /// Whether a stream of its answers can be taken up again. Since 2026-07-28 closing one
    /// cancels the call.
    fn resumes(s: Session) bool {
        return !s.isModern() and !std.mem.eql(u8, s.version, legacy[legacy.len - 1]);
    }
};

pub const Options = struct {
    /// What this program tells the server it is.
    name: []const u8 = "termancy",
    version: []const u8 = "0",
    /// For the server to be started and agree on a revision.
    connect_timeout: Io.Duration = .fromSeconds(60),
    /// For an answer, unless a call says otherwise; null for as long as it takes.
    timeout: ?Io.Duration = .fromSeconds(60),
    /// The longest message taken from the server, and the longest list, all its pages together.
    max_message: usize = 16 << 20,
    /// What becomes of a child's standard error, where servers log.
    stderr: enum { ignore, inherit } = .ignore,
    /// Told why `start` or `connect` failed, as `failure` has it, when the server said.
    why: ?*Io.Writer = null,
    /// Who logs in to the server of `connect`, when it asks for that: `sys.mcp.login`.
    auth: ?Authorizer = null,
    /// Who answers what a server asks in return. Without one it is told of no such thing, and
    /// refused.
    handler: ?Handler = null,
};

/// Where the access tokens for one server come from.
pub const Authorizer = struct {
    context: *anyopaque,
    /// The server's: they go to no other.
    url: []const u8,
    /// The token to send, in `arena`; null for none.
    token: *const fn (context: *anyopaque, arena: Allocator) anyerror!?[]const u8,
    /// The server refused a request, and so did not do it: whether to send it again, with what
    /// `token` returns now. Outside the time a call may take. Several calls may ask at once.
    refused: *const fn (context: *anyopaque, arena: Allocator, refusal: Refusal) anyerror!bool,

    pub const Refusal = struct {
        /// 401 or 403.
        status: std.http.Status,
        /// Of the answer: `WWW-Authenticate` says why.
        headers: []const Header,
        /// What was sent.
        token: ?[]const u8,
        /// How often this request was refused before.
        attempt: u8,
    };
};

/// Answers requests of the server's, which it makes while one of a call is under way.
pub const Handler = struct {
    context: ?*anyopaque = null,
    /// `elicitation/create`: a question to the user.
    elicitation: bool = false,
    /// `sampling/createMessage`: one to a model.
    sampling: bool = false,
    /// `roots/list`: the directories it may work in.
    roots: bool = false,
    /// The result of `method`, one of those, in `arena`; null to refuse. `params` are the
    /// server's words: show the user who asks, and what they agree to. It may be called for
    /// several calls at once, and what it takes counts for a call's `timeout` before 2026-07-28.
    answer: *const fn (
        context: ?*anyopaque,
        arena: Allocator,
        method: []const u8,
        params: Value,
    ) anyerror!?Value,

    fn takes(h: Handler, method: []const u8) bool {
        return (h.elicitation and std.mem.eql(u8, method, "elicitation/create")) or
            (h.sampling and std.mem.eql(u8, method, "sampling/createMessage")) or
            (h.roots and std.mem.eql(u8, method, "roots/list"));
    }
};

/// What this client offers, as the protocol writes it.
const Capabilities = struct {
    const Offered = struct {};
    elicitation: ?Offered,
    sampling: ?Offered,
    roots: ?Offered,

    fn of(options: *const Options) Capabilities {
        const h = options.handler orelse
            return .{ .elicitation = null, .sampling = null, .roots = null };
        return .{
            .elicitation = if (h.elicitation) .{} else null,
            .sampling = if (h.sampling) .{} else null,
            .roots = if (h.roots) .{} else null,
        };
    }
};

pub const Info = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    /// For the model that uses the tools.
    instructions: []const u8 = "",
};

pub const Failure = struct {
    /// JSON-RPC's or HTTP's; 0 for neither.
    code: i32 = 0,
    message: []const u8,
    /// An error's `data`.
    data: ?Value = null,

    pub fn format(f: Failure, w: *Io.Writer) Io.Writer.Error!void {
        try redact.clean(w, f.message, .one_line);
        // HTTP's are in the message.
        if (f.code < 0) try w.print(" ({d})", .{f.code});
    }
};

/// What calls fail with, beside the errors of `sys.http.Client`.
pub const Error = error{
    /// The server answered with an error, which `failure` has.
    Refused,
    /// The server has ended, or the connection has.
    Closed,
    Timeout,
    /// An answer longer than `max_message`.
    TooLarge,
    InvalidResponse,
    /// None that both speak.
    UnsupportedVersion,
    /// The server wants to ask something first, which there is no `Options.handler` for, or
    /// goes on asking.
    InputRequired,
    /// `Options.auth` is for another server.
    WrongServer,
};

/// Pointers, as reading the tag may copy what is beside it, and other tasks write there.
const Link = union(enum) {
    child: *Child,
    /// Copied by each request.
    http: *HttpClient,

    /// The task of one of the calls reads, for all of them.
    const Child = struct {
        tree: proctree.Tree,
        /// It has ended, or nothing more from it, or to it, would be understood.
        broken: std.atomic.Value(bool) = .init(false),
        /// Guards the four below.
        mutex: Io.Mutex = .init,
        /// Told when `reading` ends, and when an `inbox` gets something.
        changed: Io.Condition = .init,
        /// The calls under way, by `Waiting.node`.
        waiting: std.DoublyLinkedList = .{},
        reading: bool = false,
        /// Lines to send.
        queue: std.ArrayList(u8) = .empty,

        /// Held to use the two below.
        writing: Io.Mutex = .init,
        /// What was in `queue`, and how much of it is sent. A call that is canceled leaves the
        /// rest to the next.
        sending: std.ArrayList(u8) = .empty,
        sent: usize = 0,

        // Used by whoever set `reading`.
        reader: Io.File.Reader,
        /// The line being read, so far.
        line: std.ArrayList(u8) = .empty,
        /// The last line given out is `line`.
        taken: bool = false,
        buffer: [16 << 10]u8 = undefined,
    };
};

/// Starts `argv` and agrees with it on a revision. It gets `environ` and nothing else: see
/// `environment`. `close` ends it with whatever it started.
pub fn start(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    environ: *const Environ.Map,
    options: Options,
) anyerror!*Client {
    var tree: proctree.Tree = try .spawn(io, .{
        .argv = argv,
        .environ_map = environ,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = switch (options.stderr) {
            .ignore => .ignore,
            .inherit => .inherit,
        },
        .create_no_window = true,
    }, .tree);
    tree.endWithParent();
    const c = create: {
        errdefer tree.stop(io);
        const c = try gpa.create(Client);
        errdefer gpa.destroy(c);
        const child = try gpa.create(Link.Child);
        child.* = .{ .tree = tree, .reader = undefined };
        child.reader = child.tree.child.stdout.?.readerStreaming(io, &child.buffer);
        c.* = .init(gpa, io, .{ .child = child }, options);
        break :create c;
    };
    errdefer c.close();
    try c.open();
    return c;
}

/// Connects to the server at `api.base_url`, its endpoint's whole URL. `api` says how: with
/// which credentials, which it sends to that server only, and never over plain http except to
/// this machine. Its `timeout`, `retry`, and `max_size` are this client's.
pub fn connect(gpa: Allocator, api: HttpClient, options: Options) anyerror!*Client {
    if (options.auth) |auth| if (!std.mem.eql(u8, auth.url, api.base_url)) return error.WrongServer;
    const c = create: {
        const c = try gpa.create(Client);
        errdefer gpa.destroy(c);
        const own = try gpa.create(HttpClient);
        own.* = api;
        c.* = .init(gpa, api.client.io, .{ .http = own }, options);
        break :create c;
    };
    const own = c.link.http;
    own.timeout = null;
    own.retry = .{ .attempts = 1 };
    own.max_size = options.max_message;
    errdefer c.close();
    try c.open();
    return c;
}

fn init(gpa: Allocator, io: Io, link: Link, options: Options) Client {
    return .{
        .gpa = gpa,
        .io = io,
        .options = options,
        .link = link,
        .state = .init(gpa),
        .listed = .init(gpa),
    };
}

/// Ends the session; no call may be under way. A child's standard input is closed; when it has
/// not ended two seconds later, it is stopped with whatever it started.
pub fn close(c: *Client) void {
    const io = c.io;
    var canceled = false;
    defer if (canceled) io.recancel();
    if (c.listening) |*future| future.cancel(io);
    switch (c.link) {
        .child => |child| {
            if (child.tree.child.stdin) |in| in.close(c.io);
            child.tree.child.stdin = null;
            // Its output ends with it, or it does not matter.
            withTimeout(io, proctree.grace, drain, .{child}, {}, noDiscard) catch |err| {
                canceled = err == error.Canceled;
            };
            child.tree.stop(c.io);
            for ([_]*std.ArrayList(u8){
                &child.line,
                &child.queue,
                &child.sending,
            }) |list| list.deinit(c.gpa);
            c.gpa.destroy(child);
        },
        .http => |api| {
            const limit: Io.Duration = .fromSeconds(2);
            if (c.session.id != null)
                withTimeout(io, limit, endSession, .{c}, {}, noDiscard) catch |err| {
                    canceled = err == error.Canceled;
                };
            c.gpa.destroy(api);
        },
    }
    c.state.deinit();
    c.listed.deinit();
    c.gpa.destroy(c);
}

fn noDiscard(_: void, _: void) void {}

fn drain(child: *Link.Child) anyerror!void {
    _ = try child.reader.interface.discardRemaining();
}

fn endSession(c: *Client) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const api = c.link.http;
    _ = try api.fetch(arena, .{
        .method = .DELETE,
        .path = api.base_url,
        .headers = try sessionHeaders(arena, c.session),
    });
}

/// The variables a server needs to run and to find its files, out of `from`, and none that
/// might be a secret. Put what else it is to have.
pub fn environment(gpa: Allocator, from: *const Environ.Map) Allocator.Error!Environ.Map {
    var map: Environ.Map = .init(gpa);
    errdefer map.deinit();
    const names: []const []const u8 = if (builtin.os.tag == .windows) &.{
        "APPDATA",                "COMSPEC",     "HOMEDRIVE",   "HOMEPATH",
        "LOCALAPPDATA",           "PATH",        "PATHEXT",     "PROGRAMFILES",
        "PROCESSOR_ARCHITECTURE", "SYSTEMDRIVE", "SYSTEMROOT",  "TEMP",
        "TMP",                    "USERNAME",    "USERPROFILE",
    } else &.{ "HOME", "LANG", "LC_ALL", "LOGNAME", "PATH", "SHELL", "TERM", "TMPDIR", "USER" };
    for (names) |name| if (from.get(name)) |value| try map.put(name, value);
    return map;
}

// -- Calls ---------------------------------------------------------------------------------

pub const Tool = struct {
    name: []const u8,
    title: []const u8 = "",
    description: []const u8 = "",
    /// JSON Schemas of the arguments and of the structured result.
    input_schema: Value,
    output_schema: ?Value = null,
    /// What the server says the tool does. Hints, from one that is not trusted: ask the user
    /// all the same.
    read_only: ?bool = null,
    destructive: ?bool = null,
    idempotent: ?bool = null,
    open_world: ?bool = null,
};

/// The tools the server has, all pages of them.
pub fn tools(c: *Client, arena: Allocator) anyerror![]const Tool {
    return c.listTools(arena, &c.failure);
}

fn listTools(c: *Client, arena: Allocator, failure: *?Failure) anyerror![]const Tool {
    var list: std.ArrayList(Tool) = .empty;
    var headers: @TypeOf(c.headers) = .empty;
    var listed: std.heap.ArenaAllocator = .init(c.gpa);
    errdefer listed.deinit();
    const kept = listed.allocator();
    const is_marked = c.link == .http and (try c.current()).isModern();
    var pages: Pages = .{
        .client = c,
        .method = "tools/list",
        .key = "tools",
        .failure = failure,
    };
    while (try pages.next(arena)) |items| for (items) |item| {
        const tool = object(item) orelse continue;
        const name = string(tool.get("name")) orelse continue;
        const schema = tool.get("inputSchema") orelse continue;
        if (schema != .object) continue;
        if (is_marked) {
            const mirrored = mirroredIn(kept, schema) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                // Its calls could not have the headers that the transport wants.
                error.InvalidSchema => continue,
            };
            if (mirrored.len > 0) try headers.put(kept, try kept.dupe(u8, name), mirrored);
        }
        const hints: std.json.ObjectMap = object(tool.get("annotations")) orelse .empty;
        try list.append(arena, .{
            .name = name,
            .title = string(tool.get("title")) orelse string(hints.get("title")) orelse "",
            .description = string(tool.get("description")) orelse "",
            .input_schema = schema,
            .output_schema = tool.get("outputSchema"),
            .read_only = boolean(hints.get("readOnlyHint")),
            .destructive = boolean(hints.get("destructiveHint")),
            .idempotent = boolean(hints.get("idempotentHint")),
            .open_world = boolean(hints.get("openWorldHint")),
        });
    };
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);
    c.listed.deinit();
    c.listed = listed;
    c.headers = headers;
    return list.items;
}

pub const CallOptions = struct {
    /// In place of `Options.timeout`.
    timeout: ?Io.Duration = null,
    /// Told how far the call is, by a server that says.
    progress: ?Progress = null,
    /// Where the reason goes that the call failed, if it does and there is one, in place of
    /// `Client.failure`.
    failure: ?*?Failure = null,
};

pub const Progress = struct {
    context: ?*anyopaque = null,
    /// Called while the call waits, from another task; not once it has returned. `message`,
    /// the server's, is valid until it returns.
    report: *const fn (context: ?*anyopaque, update: Update) void,

    pub const Update = struct { done: f64, total: ?f64 = null, message: []const u8 = "" };
};

/// What a tool returned.
pub const Result = struct {
    /// The tool failed, and `content` says why; the call did not.
    is_error: bool = false,
    /// Blocks of `type` text, image, audio, resource, or resource_link.
    content: []const Value = &.{},
    structured: ?Value = null,

    /// The structured result as a `T`, or else the text parsed as JSON; fields that `T` does
    /// not have are ignored.
    pub fn as(r: Result, comptime T: type, arena: Allocator) anyerror!T {
        const how: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        if (r.structured) |value| return std.json.parseFromValueLeaky(T, arena, value, how);
        for (r.content) |block| if (textOf(block)) |text| {
            try checkDepth(text);
            return std.json.parseFromSliceLeaky(T, arena, text, how);
        };
        return error.InvalidResponse;
    }

    /// The text, for a terminal, and a line for each block that is none.
    pub fn format(r: Result, w: *Io.Writer) Io.Writer.Error!void {
        for (r.content) |block| {
            if (textOf(block)) |text| {
                try redact.clean(w, text, .lines);
                if (!std.mem.endsWith(u8, text, "\n")) try w.writeByte('\n');
                continue;
            }
            const b = object(block) orelse continue;
            const inner = object(b.get("resource")) orelse b;
            try w.writeByte('[');
            var any = false;
            for ([_]?[]const u8{
                string(b.get("type")),
                string(inner.get("mimeType")),
                string(inner.get("uri")),
            }) |part| if (part) |text| {
                if (any) try w.writeByte(' ');
                try redact.clean(w, text, .one_line);
                any = true;
            };
            try w.writeAll("]\n");
        }
    }

    fn textOf(block: Value) ?[]const u8 {
        const b = object(block) orelse return null;
        const kind = string(b.get("type")) orelse return null;
        return if (std.mem.eql(u8, kind, "text")) string(b.get("text")) else null;
    }
};

/// Calls the tool `name` with `arguments`: a struct, whose null fields are left out, or a
/// `std.json.Value` that is an object. Canceled, or past its time, it tells the server to stop.
pub fn call(
    c: *Client,
    arena: Allocator,
    name: []const u8,
    arguments: anytype,
    options: CallOptions,
) anyerror!Result {
    return c.callText(arena, name, try argumentsText(arena, arguments), options);
}

fn argumentsText(arena: Allocator, arguments: anytype) Allocator.Error![]const u8 {
    // To std `.{}` is a tuple, and so an array.
    if (@TypeOf(arguments) == @TypeOf(.{})) return "{}";
    return Stringify.valueAlloc(arena, arguments, .{ .emit_null_optional_fields = false });
}

fn parseArguments(
    arena: Allocator,
    text: []const u8,
) error{ OutOfMemory, InvalidArguments }!Value {
    const how: std.json.ParseOptions = .{ .parse_numbers = false };
    const value = std.json.parseFromSliceLeaky(Value, arena, text, how) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArguments;
    return if (value == .object) value else error.InvalidArguments;
}

/// `call` with the arguments as JSON text.
pub fn callText(
    c: *Client,
    arena: Allocator,
    name: []const u8,
    arguments: []const u8,
    options: CallOptions,
) anyerror!Result {
    const params = .{ .name = name, .arguments = try parseArguments(arena, arguments) };
    const failure = options.failure orelse &c.failure;
    const got = c.request(arena, "tools/call", params, options) catch |err| again: {
        // The server wants headers that it did not have when the tools were listed, or they
        // never were.
        if (err != error.Refused or failure.*.?.code != -32020 or c.link != .http) return err;
        _ = try c.listTools(arena, failure);
        break :again try c.request(arena, "tools/call", params, options);
    };
    return toResult(got);
}

fn toResult(got: std.json.ObjectMap) error{InvalidResponse}!Result {
    const structured = got.get("structuredContent");
    return .{
        .is_error = boolean(got.get("isError")) orelse false,
        .content = if (got.get("content")) |content| switch (content) {
            .array => |array| array.items,
            else => return error.InvalidResponse,
        } else &.{},
        .structured = if (structured) |s| if (s == .null) null else s else null,
    };
}

pub const Resource = struct {
    uri: []const u8,
    name: []const u8 = "",
    title: []const u8 = "",
    description: []const u8 = "",
    mime_type: []const u8 = "",
};

/// What there is to read, all pages of it.
pub fn resources(c: *Client, arena: Allocator) anyerror![]const Resource {
    var list: std.ArrayList(Resource) = .empty;
    var pages: Pages = .{
        .client = c,
        .method = "resources/list",
        .key = "resources",
        .failure = &c.failure,
    };
    while (try pages.next(arena)) |items| for (items) |item| {
        const r = object(item) orelse continue;
        try list.append(arena, .{
            .uri = string(r.get("uri")) orelse continue,
            .name = string(r.get("name")) orelse "",
            .title = string(r.get("title")) orelse "",
            .description = string(r.get("description")) orelse "",
            .mime_type = string(r.get("mimeType")) orelse "",
        });
    };
    return list.items;
}

/// One part of a resource.
pub const Contents = struct { uri: []const u8, mime_type: []const u8 = "", bytes: []const u8 };

/// Has the server read `uri`, which is a name of the server's: nothing is fetched here.
pub fn read(c: *Client, arena: Allocator, uri: []const u8) anyerror![]const Contents {
    const got = try c.request(arena, "resources/read", .{ .uri = uri }, .{});
    const items = got.get("contents") orelse return error.InvalidResponse;
    if (items != .array) return error.InvalidResponse;
    var list: std.ArrayList(Contents) = .empty;
    for (items.array.items) |item| {
        const part = object(item) orelse return error.InvalidResponse;
        try list.append(arena, .{
            .uri = string(part.get("uri")) orelse uri,
            .mime_type = string(part.get("mimeType")) orelse "",
            .bytes = string(part.get("text")) orelse bytes: {
                const blob = string(part.get("blob")) orelse return error.InvalidResponse;
                const decoder = std.base64.standard.Decoder;
                const size = decoder.calcSizeForSlice(blob) catch return error.InvalidResponse;
                const out = try arena.alloc(u8, size);
                decoder.decode(out, blob) catch return error.InvalidResponse;
                break :bytes out;
            },
        });
    }
    return list.items;
}

/// A text the server has for a model, with blanks to fill in.
pub const Prompt = struct {
    name: []const u8,
    title: []const u8 = "",
    description: []const u8 = "",
    arguments: []const Argument = &.{},

    pub const Argument = struct {
        name: []const u8,
        description: []const u8 = "",
        required: bool = false,
    };
};

/// The prompts the server has, all pages of them.
pub fn prompts(c: *Client, arena: Allocator) anyerror![]const Prompt {
    var list: std.ArrayList(Prompt) = .empty;
    var pages: Pages = .{
        .client = c,
        .method = "prompts/list",
        .key = "prompts",
        .failure = &c.failure,
    };
    while (try pages.next(arena)) |items| for (items) |item| {
        const p = object(item) orelse continue;
        const name = string(p.get("name")) orelse continue;
        var arguments: std.ArrayList(Prompt.Argument) = .empty;
        const given = p.get("arguments") orelse Value.null;
        if (given == .array) for (given.array.items) |one| {
            const a = object(one) orelse continue;
            try arguments.append(arena, .{
                .name = string(a.get("name")) orelse continue,
                .description = string(a.get("description")) orelse "",
                .required = boolean(a.get("required")) orelse false,
            });
        };
        try list.append(arena, .{
            .name = name,
            .title = string(p.get("title")) orelse "",
            .description = string(p.get("description")) orelse "",
            .arguments = arguments.items,
        });
    };
    return list.items;
}

/// One message of a prompt, for a model. `content` is a block, as in `Result.content`.
pub const Message = struct { role: []const u8, content: Value };

/// The prompt `name`, filled in with `arguments`: a struct of strings, whose null fields are
/// left out.
pub fn prompt(
    c: *Client,
    arena: Allocator,
    name: []const u8,
    arguments: anytype,
    options: CallOptions,
) anyerror![]const Message {
    const text = try argumentsText(arena, arguments);
    const got = try c.request(arena, "prompts/get", .{
        .name = name,
        .arguments = try parseArguments(arena, text),
    }, options);
    const items = got.get("messages") orelse return error.InvalidResponse;
    if (items != .array) return error.InvalidResponse;
    const list = try arena.alloc(Message, items.array.items.len);
    for (list, items.array.items) |*one, item| {
        const message = object(item) orelse return error.InvalidResponse;
        one.* = .{
            .role = string(message.get("role")) orelse return error.InvalidResponse,
            .content = message.get("content") orelse return error.InvalidResponse,
        };
    }
    return list;
}

/// `text`, which came from a server, for `{f}`: without what a terminal would obey.
pub fn shown(text: []const u8) Shown {
    return .{ .text = text };
}

pub const Shown = struct {
    text: []const u8,

    pub fn format(s: Shown, w: *Io.Writer) Io.Writer.Error!void {
        return redact.clean(w, s.text, .lines);
    }
};

/// The pages of a list, of which a server might have no end.
const Pages = struct {
    client: *Client,
    method: []const u8,
    key: []const u8,
    cursor: ?[]const u8 = null,
    done: bool = false,
    pages: usize = 0,
    /// The bytes of them so far.
    size: usize = 0,
    failure: *?Failure,

    const max_pages = 1000;

    fn next(p: *Pages, arena: Allocator) anyerror!?[]const Value {
        if (p.done) return null;
        p.pages += 1;
        if (p.pages > max_pages)
            return fail(p.failure, arena, error.InvalidResponse, "the list does not end");
        const page = try p.client.requestSized(arena, p.method, .{ .cursor = p.cursor }, .{
            .failure = p.failure,
        }, &p.size);
        if (p.size > p.client.options.max_message)
            return fail(p.failure, arena, error.TooLarge, "the list is too long");
        const items = page.get(p.key) orelse return error.InvalidResponse;
        if (items != .array) return error.InvalidResponse;
        const following = string(page.get("nextCursor"));
        // An empty one is one too.
        if (following) |cursor| if (p.cursor) |before| if (std.mem.eql(u8, cursor, before))
            return fail(p.failure, arena, error.InvalidResponse, "the list does not go on");
        p.cursor = following;
        p.done = following == null;
        return items.array.items;
    }
};

// -- The protocol --------------------------------------------------------------------------

fn fail(failure: *?Failure, arena: Allocator, err: anyerror, message: []const u8) anyerror {
    failure.* = .{ .message = try redact.line(arena, message, &.{}, 1000) };
    return err;
}

/// The session that requests go with now.
fn current(c: *Client) Io.Cancelable!Session {
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);
    return c.session;
}

fn use(c: *Client, session: Session) void {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    // Others may be reading it by the time a session is opened again.
    if (c.session.id == null) c.version = session.version;
    c.session = session;
}

fn open(c: *Client) anyerror!void {
    c.negotiate() catch |err| {
        if (c.options.why) |w| if (c.failure) |failure| w.print("{f}", .{failure}) catch {};
        return err;
    };
}

/// Finds out which revision to speak: `server/discover` is known only since 2026-07-28.
fn negotiate(c: *Client) anyerror!void {
    const arena = c.state.allocator();
    var probe_time = c.options.connect_timeout;
    // One of before may well say nothing at all.
    if (c.link == .child) probe_time.nanoseconds =
        @min(probe_time.nanoseconds, 5 * std.time.ns_per_s);
    var late: ?u64 = null;
    var probe: Waiting = .{ .timeout = probe_time, .failure = &c.failure };
    if (c.exchange(arena, "server/discover", .{}, &probe)) |found| {
        if (found.contains("supportedVersions")) return c.discovered(found, &c.failure);
        // Some of before answer everything.
    } else |err| switch (err) {
        error.Refused => if (c.failure.?.code == -32022) {
            const data = object(c.failure.?.data) orelse return error.UnsupportedVersion;
            const supported = data.get("supported") orelse return error.UnsupportedVersion;
            if (lists(supported, modern)) {
                // The very one that was asked for: once more, and no further.
                const again = try c.exchange(arena, "server/discover", .{}, &probe);
                return c.discovered(again, &c.failure);
            }
            if (!anyLegacy(supported)) return error.UnsupportedVersion;
        },
        error.Timeout => {
            if (c.link == .http) return err;
            // It may just be slow to start: what comes yet counts.
            late = probe.id;
        },
        error.InvalidResponse => {},
        error.HttpStatus => switch (probe.status.?) {
            .unauthorized, .forbidden, .proxy_auth_required, .too_many_requests => return err,
            else => |status| if (status.class() != .client_error) return err,
        },
        else => |e| return e,
    }
    return c.initialize(late, &c.failure);
}

fn discovered(c: *Client, result: std.json.ObjectMap, failure: *?Failure) anyerror!void {
    const supported = result.get("supportedVersions") orelse return error.InvalidResponse;
    if (!lists(supported, modern)) {
        if (!anyLegacy(supported)) return error.UnsupportedVersion;
        return c.initialize(null, failure);
    }
    failure.* = null;
    c.use(.{});
    const meta: std.json.ObjectMap = object(result.get("_meta")) orelse .empty;
    c.introduce(meta.get(field.server), result);
}

fn introduce(c: *Client, info: ?Value, result: std.json.ObjectMap) void {
    if (c.session.id != null) return; // as in `use`
    const who: std.json.ObjectMap = object(info) orelse .empty;
    c.server = .{
        .name = string(who.get("name")) orelse "",
        .version = string(who.get("version")) orelse "",
        .instructions = string(result.get("instructions")) orelse "",
    };
}

fn anyLegacy(versions: Value) bool {
    for (legacy) |known| if (lists(versions, known)) return true;
    return false;
}

fn lists(versions: Value, version: []const u8) bool {
    if (versions != .array) return false;
    for (versions.array.items) |v|
        if (v == .string and std.mem.eql(u8, v.string, version)) return true;
    return false;
}

/// Opens a session as before 2026-07-28. `late` is the `server/discover` that might still be
/// answered.
fn initialize(c: *Client, late: ?u64, failure: *?Failure) anyerror!void {
    const arena = c.state.allocator();
    var w: Waiting = .{
        .late = late,
        .session = .{ .version = legacy[0] },
        .timeout = c.options.connect_timeout,
        .failure = failure,
    };
    const found = try c.exchange(arena, "initialize", .{
        .protocolVersion = legacy[0],
        .capabilities = Capabilities.of(&c.options),
        .clientInfo = .{ .name = c.options.name, .version = c.options.version },
    }, &w);
    if (w.id == late) return c.discovered(found, failure);
    const agreed = string(found.get("protocolVersion")) orelse return error.InvalidResponse;
    w.session.version = for (legacy) |known| {
        if (std.mem.eql(u8, known, agreed)) break known;
    } else return error.UnsupportedVersion;
    c.introduce(found.get("serverInfo"), found);
    failure.* = null;
    try c.notify("notifications/initialized", struct {}{}, w.session, w.token);
    c.use(w.session);
    if (c.link != .http or c.options.handler == null) return;
    if (c.listening) |*future| future.cancel(c.io);
    c.is_heard = .unset;
    c.listening = try c.io.concurrent(listen, .{ c, w.session });
    // What a server asks before that is lost. One may not answer until it has something to ask.
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    c.is_heard.waitTimeout(c.io, limit) catch |err| if (err == error.Canceled) return err;
}

/// The result of `method`.
fn request(
    c: *Client,
    arena: Allocator,
    method: []const u8,
    params: anytype,
    options: CallOptions,
) anyerror!std.json.ObjectMap {
    var size: usize = 0;
    return c.requestSized(arena, method, params, options, &size);
}

/// `request`, which adds the bytes of the answer to `size`.
fn requestSized(
    c: *Client,
    arena: Allocator,
    method: []const u8,
    params: anytype,
    options: CallOptions,
    size: *usize,
) anyerror!std.json.ObjectMap {
    var w: Waiting = .{
        .session = try c.current(),
        .timeout = options.timeout orelse c.options.timeout,
        .progress = options.progress,
        .failure = options.failure orelse &c.failure,
    };
    var questions: usize = 0;
    while (true) : (questions += 1) {
        const found = c.exchange(arena, method, params, &w) catch |err| again: {
            // The server has forgotten the session, and so has not done anything.
            if (err != error.HttpStatus or w.status != .not_found or w.session.id == null)
                return err;
            {
                try c.renewing.lock(c.io);
                defer c.renewing.unlock(c.io);
                // Unless another call has opened one meanwhile.
                if (std.meta.eql((try c.current()).id, w.session.id))
                    try c.initialize(null, w.failure);
            }
            w.session = try c.current();
            break :again try c.exchange(arena, method, params, &w);
        };
        size.* += w.size;
        // Absent before 2026-07-28.
        const kind = string(found.get("resultType")) orelse return found;
        if (std.mem.eql(u8, kind, "complete")) return found;
        // As often as a server may ask for one call.
        const more = if (questions < 20 and std.mem.eql(u8, kind, "input_required"))
            try c.moreInput(arena, found)
        else
            null;
        w.input = more orelse {
            const message = "the server wants more input, which this client cannot give";
            return fail(w.failure, arena, error.InputRequired, message);
        };
    }
}

/// What a request is sent again with, once its result asked for it.
const Input = struct { responses: ?Value, state: ?[]const u8 };

/// Null when that is not to be had.
fn moreInput(c: *Client, arena: Allocator, found: std.json.ObjectMap) anyerror!?Input {
    const h = c.options.handler orelse return null;
    const state = string(found.get("requestState"));
    const asked = object(found.get("inputRequests")) orelse
        return if (state == null) null else .{ .responses = null, .state = state };
    var responses: std.json.ObjectMap = .empty;
    var it = asked.iterator();
    while (it.next()) |entry| {
        const one = object(entry.value_ptr.*) orelse return null;
        const method = string(one.get("method")) orelse return null;
        if (!h.takes(method)) return null;
        const params = one.get("params") orelse Value.null;
        const answer = try h.answer(h.context, arena, method, params) orelse return null;
        try responses.put(arena, entry.key_ptr.*, answer);
    }
    return .{ .responses = .{ .object = responses }, .state = state };
}

/// One request, in the task that waits for its answer, and what became of it.
const Waiting = struct {
    session: Session = .{},
    timeout: ?Io.Duration,
    progress: ?Progress = null,
    failure: *?Failure,
    input: ?Input = null,
    /// The answer to another one that would do, if it is a result.
    late: ?u64 = null,
    /// Its own, or `late` once that is what was answered.
    id: u64 = 0,
    /// The answer's.
    size: usize = 0,
    /// Of an answer over HTTP that was not a success.
    status: ?std.http.Status = null,
    headers: []const Header = &.{},
    /// From `Options.auth`.
    token: ?[]const u8 = null,
    /// In `Link.Child.waiting`, whose mutex guards both.
    node: std.DoublyLinkedList.Node = .{},
    /// The lines about it that others read.
    inbox: std.ArrayList(u8) = .empty,
};

/// Sends a request and waits for its answer, within its time; again, if the server refused it
/// for want of a login, and there is one now.
fn exchange(
    c: *Client,
    arena: Allocator,
    method: []const u8,
    params: anytype,
    w: *Waiting,
) anyerror!std.json.ObjectMap {
    const auth = c.options.auth orelse return c.exchangeOnce(arena, method, params, w);
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        w.token = try auth.token(auth.context, arena);
        return c.exchangeOnce(arena, method, params, w) catch |err| {
            if (err != error.HttpStatus or attempt == 3) return err;
            const status = w.status orelse return err;
            if (status != .unauthorized and status != .forbidden) return err;
            const again = try auth.refused(auth.context, arena, .{
                .status = status,
                .headers = w.headers,
                .token = w.token,
                .attempt = attempt,
            });
            if (again) continue;
            return err;
        };
    }
}

fn exchangeOnce(
    c: *Client,
    arena: Allocator,
    method: []const u8,
    params: anytype,
    w: *Waiting,
) anyerror!std.json.ObjectMap {
    w.failure.* = null;
    w.status = null;
    w.id = c.last_id.fetchAdd(1, .monotonic) + 1;
    const line = try encode(c, arena, method, params, w.session, w);
    const headers: []const Header = if (c.link == .http)
        try c.httpHeaders(arena, method, params, w.session)
    else
        &.{};
    const args = .{ c, arena, line, headers, w };
    const answer = answer: {
        const limit = w.timeout orelse break :answer @call(.auto, transfer, args);
        break :answer withTimeout(c.io, limit, transfer, args, {}, struct {
            fn discard(_: void, _: Value) void {}
        }.discard);
    } catch |err| {
        const handshake = std.mem.eql(u8, method, "initialize") or
            std.mem.eql(u8, method, "server/discover");
        const abandoned = err == error.Canceled or err == error.Timeout or
            (err == error.Closed and c.link == .http);
        if (!handshake and abandoned) c.giveUp(w);
        if (w.failure.* == null) if (err == error.Timeout)
            return fail(w.failure, arena, err, "the server did not answer in time")
        else if (err == error.Closed)
            return fail(w.failure, arena, err, "the server has ended the connection");
        return err;
    };
    const message = answer.object;
    if (message.get("result")) |result| {
        w.id = idOf(message.get("id")).?;
        return object(result) orelse error.InvalidResponse;
    }
    const problem: std.json.ObjectMap = object(message.get("error")) orelse .empty;
    w.failure.* = .{
        .code = integer(problem.get("code")) orelse 0,
        .message = try redact.line(
            arena,
            string(problem.get("message")) orelse "an error",
            &.{},
            1000,
        ),
        .data = problem.get("data"),
    };
    return error.Refused;
}

fn transfer(
    c: *Client,
    arena: Allocator,
    line: []const u8,
    headers: []const Header,
    w: *Waiting,
) anyerror!Value {
    var apart: std.heap.ArenaAllocator = .init(c.gpa);
    defer apart.deinit();
    return switch (c.link) {
        .child => |child| c.overPipes(arena, &apart, child, line, w),
        .http => c.overHttp(arena, &apart, line, headers, w),
    };
}

/// Tells the server that a request is of no interest any more. Over HTTP, since 2026-07-28,
/// the connection that was closed says it.
fn giveUp(c: *Client, w: *const Waiting) void {
    if (c.link == .http and w.session.isModern()) return;
    c.notify("notifications/cancelled", .{ .requestId = w.id }, w.session, w.token) catch |err|
        if (err == error.Canceled) c.io.recancel();
}

/// Sends a notification, for which the server gets a few seconds.
fn notify(
    c: *Client,
    method: []const u8,
    params: anytype,
    session: Session,
    token: ?[]const u8,
) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = try encode(c, arena, method, params, session, null);
    const headers: []const Header = if (c.link == .http)
        try c.httpHeaders(arena, method, params, session)
    else
        &.{};
    const limit: Io.Duration = .fromSeconds(5);
    return withTimeout(c.io, limit, sendOnly, .{ c, arena, line, headers, token }, {}, noDiscard);
}

fn sendOnly(
    c: *Client,
    arena: Allocator,
    line: []const u8,
    headers: []const Header,
    token: ?[]const u8,
) anyerror!void {
    switch (c.link) {
        .child => |child| return c.write(child, line),
        .http => {
            // Its answer says nothing.
            const how: How = .{ .method = .POST, .headers = headers, .token = token };
            const stream = c.openHttp(arena, how, line) catch |err|
                return if (err == error.HttpStatus) {} else err;
            stream.close();
        },
    }
}

/// One message, as a line.
fn encode(
    c: *const Client,
    arena: Allocator,
    method: []const u8,
    params: anytype,
    session: Session,
    /// Null for a notification.
    waiting: ?*const Waiting,
) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    c.writeMessage(&out.writer, method, params, session, waiting) catch return error.OutOfMemory;
    return out.written();
}

fn writeMessage(
    c: *const Client,
    w: *Io.Writer,
    method: []const u8,
    params: anytype,
    session: Session,
    waiting: ?*const Waiting,
) Io.Writer.Error!void {
    var json: Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false } };
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    if (waiting) |request_| {
        try json.objectField("id");
        try json.write(request_.id);
    }
    try json.objectField("method");
    try json.write(method);
    try json.objectField("params");
    try json.beginObject();
    inline for (@typeInfo(@TypeOf(params)).@"struct".field_names) |name| {
        const value = @field(params, name);
        const absent = @typeInfo(@TypeOf(value)) == .optional and value == null;
        if (!absent) {
            try json.objectField(name);
            try json.write(value);
        }
    }
    if (waiting) |request_| if (request_.input) |input| {
        if (input.responses) |responses| {
            try json.objectField("inputResponses");
            try json.write(responses);
        }
        if (input.state) |state| {
            try json.objectField("requestState");
            try json.write(state);
        }
    };
    const token = if (waiting) |request_| request_.progress != null else false;
    if (token or session.isModern()) {
        try json.objectField("_meta");
        try json.beginObject();
        if (token) {
            try json.objectField("progressToken");
            try json.write(waiting.?.id);
        }
        if (session.isModern()) {
            try json.objectField(field.version);
            try json.write(modern);
            try json.objectField(field.client);
            try json.write(.{ .name = c.options.name, .version = c.options.version });
            try json.objectField(field.capabilities);
            try json.write(Capabilities.of(&c.options));
        }
        try json.endObject();
    }
    try json.endObject();
    try json.endObject();
    try w.writeByte('\n');
}

/// What a message from the server is to a request.
const Taken = union(enum) {
    /// Its answer, in the arena.
    answer: Value,
    /// A request of the server's, in `apart`.
    request: struct { id: Value, method: []const u8, params: Value },
    /// About another request.
    other: struct { id: u64, is_answer: bool },
    nothing,
};

/// Looks at one message; progress is reported on the way.
fn take(
    arena: Allocator,
    apart: *std.heap.ArenaAllocator,
    text: []const u8,
    w: *Waiting,
) Allocator.Error!Taken {
    checkDepth(text) catch return .nothing;
    // Parsed apart, so that a server that never stops talking does not fill `arena`.
    _ = apart.reset(.{ .retain_with_limit = 64 << 10 });
    const how: std.json.ParseOptions = .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
        .allocate = .alloc_always,
    };
    const parsed = std.json.parseFromSliceLeaky(Value, apart.allocator(), text, how) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else .nothing;
    const message = object(parsed) orelse return .nothing;
    const id = message.get("id");
    if (string(message.get("method"))) |method| {
        if (id) |theirs| if (theirs == .string or theirs == .number_string) return .{
            .request = .{
                .id = theirs,
                .method = method,
                .params = message.get("params") orelse .null,
            },
        };
        if (!std.mem.eql(u8, method, "notifications/progress")) return .nothing;
        const params = object(message.get("params")) orelse return .nothing;
        const about = idOf(params.get("progressToken")) orelse return .nothing;
        if (about != w.id) return .{ .other = .{ .id = about, .is_answer = false } };
        report(params, w);
        return .nothing;
    }
    const is_error = message.contains("error");
    if (!is_error and !message.contains("result")) return .nothing;
    const about = idOf(id) orelse return .nothing;
    if (about != w.id and (is_error or about != w.late))
        return .{ .other = .{ .id = about, .is_answer = true } };
    w.size = text.len;
    return .{
        .answer = std.json.parseFromSliceLeaky(Value, arena, text, how) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => unreachable, // it was parsed before
        },
    };
}

/// What to send back for a request of the server's, in `arena`.
fn replyTo(
    c: *Client,
    arena: Allocator,
    asked: @FieldType(Taken, "request"),
) anyerror![]const u8 {
    const is_ping = std.mem.eql(u8, asked.method, "ping");
    const result: ?Value = if (is_ping) .{ .object = .empty } else answer: {
        const h = c.options.handler orelse break :answer null;
        if (!h.takes(asked.method)) break :answer null;
        break :answer h.answer(h.context, arena, asked.method, asked.params) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            // The server hears that there is no answer, and the call goes on.
            break :answer null;
        };
    };
    const text = if (result) |value| try Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = asked.id,
        .result = value,
    }, .{}) else try Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = asked.id,
        .@"error" = .{ .code = -32601, .message = "Method not found" },
    }, .{});
    return std.mem.concat(arena, u8, &.{ text, "\n" });
}

fn report(params: std.json.ObjectMap, w: *const Waiting) void {
    const progress = w.progress orelse return;
    progress.report(progress.context, .{
        .done = number(params.get("progress")) orelse return,
        .total = number(params.get("total")),
        .message = string(params.get("message")) orelse "",
    });
}

/// JSON nested deeper than this is not worth the stack that writing it again takes.
const max_depth = 128;

fn checkDepth(text: []const u8) error{InvalidResponse}!void {
    var depth: usize = 0;
    var i: usize = 0;
    var quoted = false;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => quoted = !quoted,
        '\\' => if (quoted) {
            i += 1;
        },
        '[', '{' => if (!quoted) {
            depth += 1;
            if (depth > max_depth) return error.InvalidResponse;
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
}

// -- Pipes ---------------------------------------------------------------------------------

/// Sends `line`, and what others left to send. Canceled, it leaves the rest to the next.
fn write(c: *Client, child: *Link.Child, line: []const u8) anyerror!void {
    const io = c.io;
    {
        child.mutex.lockUncancelable(io);
        defer child.mutex.unlock(io);
        // A server that reads nothing, however often it is asked.
        if (child.queue.items.len > c.options.max_message) return error.Closed;
        try child.queue.appendSlice(c.gpa, line);
    }
    try child.writing.lock(io);
    defer child.writing.unlock(io);
    const in = child.tree.child.stdin orelse return error.Closed;
    while (true) {
        if (child.sent == child.sending.items.len) {
            child.mutex.lockUncancelable(io);
            defer child.mutex.unlock(io);
            child.sent = 0;
            child.sending.clearRetainingCapacity();
            if (child.queue.items.len == 0) return;
            std.mem.swap(std.ArrayList(u8), &child.queue, &child.sending);
        }
        if (child.broken.load(.acquire)) return error.Closed;
        const rest = child.sending.items[child.sent..];
        child.sent += in.writeStreaming(io, "", &.{rest}, 1) catch |err| {
            // Windows does not say how much of a write that it cancels was done.
            if (err == error.Canceled and builtin.os.tag != .windows) return err;
            child.broken.store(true, .release);
            return if (err == error.Canceled) err else error.Closed;
        };
    }
}

fn overPipes(
    c: *Client,
    arena: Allocator,
    apart: *std.heap.ArenaAllocator,
    child: *Link.Child,
    line: []const u8,
    w: *Waiting,
) anyerror!Value {
    const io = c.io;
    // Before it is sent: another call may read the answer.
    child.mutex.lockUncancelable(io);
    child.waiting.append(&w.node);
    child.mutex.unlock(io);
    defer {
        child.mutex.lockUncancelable(io);
        defer child.mutex.unlock(io);
        child.waiting.remove(&w.node);
        w.inbox.clearAndFree(c.gpa);
    }
    // While reading: a server that is still busy answering would not read a long request.
    var writing: ?Io.Future(anyerror!void) = try io.concurrent(write, .{ c, child, line });
    defer if (writing) |*future| {
        future.cancel(io) catch {};
    };
    while (true) {
        const taken = try c.receive(arena, apart, child, w);
        if (taken != .answer and taken != .request) continue;
        if (writing) |*future| {
            const result = future.await(io);
            writing = null;
            try result;
        }
        switch (taken) {
            .answer => |answer| return answer,
            .request => |asked| try c.write(child, try c.replyTo(apart.allocator(), asked)),
            else => unreachable,
        }
    }
}

/// Waits for something to come for `w`, or for its turn to read a line, whomever it is for.
fn receive(
    c: *Client,
    arena: Allocator,
    apart: *std.heap.ArenaAllocator,
    child: *Link.Child,
    w: *Waiting,
) anyerror!Taken {
    const io = c.io;
    var inbox: std.ArrayList(u8) = .empty;
    defer inbox.deinit(c.gpa);
    {
        try child.mutex.lock(io);
        defer child.mutex.unlock(io);
        while (w.inbox.items.len == 0 and child.reading)
            try child.changed.wait(io, &child.mutex);
        std.mem.swap(std.ArrayList(u8), &inbox, &w.inbox);
        child.reading = child.reading or inbox.items.len == 0;
    }
    if (inbox.items.len > 0) {
        var lines = std.mem.splitScalar(u8, inbox.items, '\n');
        while (lines.next()) |text| {
            const taken = try take(arena, apart, text, w);
            if (taken == .answer) return taken;
        }
        return .nothing;
    }
    defer {
        child.mutex.lockUncancelable(io);
        child.reading = false;
        child.mutex.unlock(io);
        child.changed.broadcast(io);
    }
    const text = try nextLine(c.gpa, child, c.options.max_message);
    const taken = try take(arena, apart, text, w);
    if (taken != .other) return taken;
    child.mutex.lockUncancelable(io);
    defer child.mutex.unlock(io);
    var node = child.waiting.first;
    while (node) |n| : (node = n.next) {
        const other: *Waiting = @alignCast(@fieldParentPtr("node", n));
        if (other.id != taken.other.id) continue;
        // Progress that is not looked at goes first, and then what no server should send.
        const max = c.options.max_message * @as(usize, if (taken.other.is_answer) 2 else 1);
        if (other.inbox.items.len + text.len > max) break;
        try other.inbox.ensureUnusedCapacity(c.gpa, text.len + 1);
        other.inbox.appendSliceAssumeCapacity(text);
        other.inbox.appendAssumeCapacity('\n');
        break;
    }
    return .nothing;
}

/// The next line, valid until the one after. Canceled, it goes on where it was.
fn nextLine(gpa: Allocator, child: *Link.Child, max: usize) anyerror![]const u8 {
    if (child.broken.load(.acquire)) return error.Closed;
    if (child.taken) child.line.clearRetainingCapacity();
    child.taken = false;
    const reader = &child.reader.interface;
    while (true) {
        const buffered = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                child.broken.store(true, .release);
                return error.Closed;
            },
            error.ReadFailed => {
                const cause: anyerror = child.reader.err orelse error.Closed;
                return if (cause == error.Canceled) error.Canceled else error.Closed;
            },
        };
        const end = std.mem.indexOfScalar(u8, buffered, '\n');
        const piece = buffered[0 .. end orelse buffered.len];
        if (child.line.items.len + piece.len > max) {
            child.broken.store(true, .release);
            return error.TooLarge;
        }
        try child.line.appendSlice(gpa, piece);
        reader.toss(piece.len + @intFromBool(end != null));
        if (end == null) continue;
        child.taken = true;
        return child.line.items;
    }
}

// -- HTTP ---------------------------------------------------------------------------------

const How = struct {
    method: std.http.Method,
    headers: []const Header,
    /// Beside what `connect` was given.
    token: ?[]const u8,
    failure: ?*?Response.Failure = null,
};

/// Sends `body`, if any, to the server, by a client of its own, as there may be other calls.
/// Fails with error.HttpStatus and the reason in `failure`, unless the answer is a success.
fn openHttp(
    c: *Client,
    arena: Allocator,
    how: How,
    body: ?[]const u8,
) anyerror!*HttpClient.Stream {
    const shared = c.link.http;
    try c.mutex.lock(c.io);
    var api = shared.*;
    c.mutex.unlock(c.io);
    defer {
        c.mutex.lockUncancelable(c.io);
        shared.last_used = api.last_used;
        c.mutex.unlock(c.io);
        if (how.failure) |failure| failure.* = api.failure;
    }
    if (how.token) |token| api.auth = try std.mem.concat(arena, HttpClient.Auth, &.{
        api.auth, &.{.{ .token = token }},
    });
    return api.open(arena, .{
        .method = how.method,
        .path = api.base_url,
        .headers = how.headers,
        .body = if (body) |line| .{
            .content_type = "application/json",
            .bytes = std.mem.trimEnd(u8, line, "\n"),
        } else null,
        .repeatable = false,
    });
}

fn overHttp(
    c: *Client,
    arena: Allocator,
    apart: *std.heap.ArenaAllocator,
    line: []const u8,
    headers: []const Header,
    w: *Waiting,
) anyerror!Value {
    var refusal: ?Response.Failure = null;
    var stream = c.openHttp(arena, .{
        .method = .POST,
        .headers = headers,
        .token = w.token,
        .failure = &refusal,
    }, line) catch |err| {
        const failure = refusal orelse return err;
        w.status = failure.status;
        w.headers = failure.headers;
        if (failure.body.len > 0) switch (try take(arena, apart, failure.body, w)) {
            .answer => |answer| return answer,
            else => {},
        };
        w.failure.* = .{
            .code = if (failure.status) |status| @backingInt(status) else 0,
            .message = try std.fmt.allocPrint(arena, "{f}", .{failure}),
        };
        return err;
    };
    defer stream.close();
    if (stream.head.header("mcp-session-id")) |session| if (w.session.id == null and
        !w.session.isModern())
    {
        // It is sent back: not with whatever a header must not have.
        for (session) |b| if (b < '!' or b > '~') return error.InvalidResponse;
        w.session.id = session;
    };
    const kind = stream.head.header("content-type") orelse "";
    if (std.ascii.startsWithIgnoreCase(kind, "application/json")) {
        const limit: Io.Limit = .limited(c.options.max_message);
        const text = stream.reader.allocRemaining(arena, limit) catch |err| return switch (err) {
            error.StreamTooLong => error.TooLarge,
            error.ReadFailed => stream.readError(),
            error.OutOfMemory => |e| e,
        };
        const taken = try take(arena, apart, text, w);
        return if (taken == .answer) taken.answer else error.InvalidResponse;
    }
    var parser: sse.Parser = .init(c.gpa, .{ .max_size = c.options.max_message });
    defer parser.deinit();
    // How often in a row it broke off and brought nothing new.
    var in_vain: u8 = 0;
    while (true) {
        if (!isEvents(stream)) return error.InvalidResponse;
        const before = std.hash.Wyhash.hash(0, parser.lastId());
        const why = if (c.readEvents(arena, apart, stream, &parser, w)) |answer|
            return answer
        else |err|
            err;
        if (why != error.Closed and why != error.RequestFailed) return why;
        if (std.hash.Wyhash.hash(0, parser.lastId()) != before) in_vain = 0;
        // The request may have run, and is not sent again.
        if (!w.session.resumes() or parser.lastId().len == 0) return why;
        while (true) {
            stream.close();
            if (in_vain == max_resumes) return error.Closed;
            in_vain += 1;
            const wait = parser.retry orelse Io.Duration.fromSeconds(1);
            try c.io.sleep(.{
                .nanoseconds = @max(wait.nanoseconds, 100 * std.time.ns_per_ms),
            }, .awake);
            parser.reconnected();
            const last: Header = .{ .name = "last-event-id", .value = parser.lastId() };
            const common = try commonHeaders(arena, w.session);
            stream = c.openHttp(arena, .{
                .method = .GET,
                .headers = try std.mem.concat(arena, Header, &.{ common, &.{last} }),
                .token = w.token,
            }, null) catch |err| switch (err) {
                error.RequestFailed => continue,
                error.HttpStatus, error.InvalidRequest => return error.Closed,
                else => return err,
            };
            break;
        }
    }
}

const max_resumes = 5;

/// Before 2026-07-28, a server may ask by a stream of its own, and not that of the call which
/// makes it ask. Answers what comes there, until the server ends it for good.
fn listen(c: *Client, session: Session) void {
    defer c.is_heard.set(c.io);
    var parser: sse.Parser = .init(c.gpa, .{ .max_size = c.options.max_message });
    defer parser.deinit();
    var in_vain: u8 = 0;
    while (in_vain <= max_resumes) : (in_vain += 1) {
        const began: Io.Timestamp = .now(c.io, .awake);
        c.listenOnce(session, &parser) catch |err| switch (err) {
            error.Closed, error.RequestFailed => {},
            // It has none, or not for this client.
            else => return,
        };
        // Whoever is between may well end a stream on which nothing comes.
        if (began.durationTo(.now(c.io, .awake)).toSeconds() >= 10) in_vain = 0;
        const wait = parser.retry orelse Io.Duration.fromSeconds(1);
        c.io.sleep(.{
            .nanoseconds = @max(wait.nanoseconds, 100 * std.time.ns_per_ms),
        }, .awake) catch return;
        parser.reconnected();
    }
}

fn listenOnce(c: *Client, session: Session, parser: *sse.Parser) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var apart: std.heap.ArenaAllocator = .init(c.gpa);
    defer apart.deinit();
    var failure: ?Failure = null;
    var w: Waiting = .{ .session = session, .timeout = null, .failure = &failure };
    if (c.options.auth) |auth| w.token = try auth.token(auth.context, arena);
    const common = try commonHeaders(arena, session);
    const last: Header = .{ .name = "last-event-id", .value = parser.lastId() };
    const stream = try c.openHttp(arena, .{
        .method = .GET,
        .headers = if (last.value.len == 0) common else try std.mem.concat(arena, Header, &.{
            common, &.{last},
        }),
        .token = w.token,
    }, null);
    defer stream.close();
    if (!isEvents(stream)) return error.InvalidResponse;
    c.is_heard.set(c.io);
    // No answer is one to it: there is no request with the ID 0.
    _ = try c.readEvents(arena, &apart, stream, parser, &w);
}

fn isEvents(stream: *const HttpClient.Stream) bool {
    const kind = stream.head.header("content-type") orelse return false;
    return std.ascii.startsWithIgnoreCase(kind, "text/event-stream");
}

/// Reads the stream up to the answer.
fn readEvents(
    c: *Client,
    arena: Allocator,
    apart: *std.heap.ArenaAllocator,
    stream: *HttpClient.Stream,
    parser: *sse.Parser,
    w: *Waiting,
) anyerror!Value {
    while (true) {
        const buffered = stream.reader.peekGreedy(1) catch |err| return switch (err) {
            error.EndOfStream => error.Closed,
            error.ReadFailed => stream.readError(),
        };
        // They stay where they are until the next read.
        stream.reader.toss(buffered.len);
        var rest: []const u8 = buffered;
        while (try parser.next(&rest)) |event| switch (try take(arena, apart, event.data, w)) {
            .answer => |answer| return answer,
            .request => |asked| {
                const own = apart.allocator();
                const reply = try c.replyTo(own, asked);
                const headers = try commonHeaders(own, w.session);
                const how: How = .{ .method = .POST, .headers = headers, .token = w.token };
                const sent = c.openHttp(own, how, reply) catch |err|
                    if (err == error.HttpStatus) continue else return err;
                sent.close();
            },
            .other, .nothing => {},
        };
    }
}

fn sessionHeaders(arena: Allocator, session: Session) Allocator.Error![]const Header {
    const version: Header = .{ .name = "mcp-protocol-version", .value = session.version };
    const id = session.id orelse return arena.dupe(Header, &.{version});
    return arena.dupe(Header, &.{ version, .{ .name = "mcp-session-id", .value = id } });
}

fn commonHeaders(arena: Allocator, session: Session) Allocator.Error![]const Header {
    return std.mem.concat(arena, Header, &.{
        &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
        try sessionHeaders(arena, session),
    });
}

/// The headers that say again what the message says.
fn httpHeaders(
    c: *Client,
    arena: Allocator,
    method: []const u8,
    params: anytype,
    session: Session,
) (Allocator.Error || Io.Cancelable)![]const Header {
    var list: std.ArrayList(Header) = .empty;
    try list.appendSlice(arena, try commonHeaders(arena, session));
    if (!session.isModern()) return list.items;
    try list.append(arena, .{ .name = "mcp-method", .value = method });
    const P = @TypeOf(params);
    const name: ?[]const u8 = if (@hasField(P, "arguments"))
        params.name
    else if (@hasField(P, "uri"))
        params.uri
    else
        null;
    if (name) |text|
        try list.append(arena, .{ .name = "mcp-name", .value = try encodeHeader(arena, text) });
    if (!@hasField(P, "arguments") or !std.mem.eql(u8, method, "tools/call")) return list.items;
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);
    for (c.headers.get(params.name) orelse &.{}) |one| {
        var value: Value = params.arguments;
        for (one.path) |step| {
            const inside: std.json.ObjectMap = object(value) orelse .empty;
            value = inside.get(step) orelse .null;
        }
        const text = switch (value) {
            .string => |s| try encodeHeader(arena, s),
            .number_string => |s| s,
            .bool => |b| if (b) "true" else "false",
            else => continue,
        };
        // The next list frees its name.
        try list.append(arena, .{ .name = try arena.dupe(u8, one.header), .value = text });
    }
    return list.items;
}

/// `text` as a header has it; `Server.decodeHeader` is the other way.
fn encodeHeader(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const plain = for (text) |c| {
        if (c < ' ' or c > '~') break false;
    } else std.mem.trim(u8, text, " ").len == text.len and
        !(std.mem.startsWith(u8, text, "=?base64?") and std.mem.endsWith(u8, text, "?="));
    if (plain) return text;
    const encoder = std.base64.standard.Encoder;
    const out = try arena.alloc(u8, encoder.calcSize(text.len));
    return std.mem.concat(arena, u8, &.{ "=?base64?", encoder.encode(out, text), "?=" });
}

/// An argument that goes into a header too.
const Mirrored = struct {
    header: []const u8,
    /// From the arguments down.
    path: []const []const u8,
};

/// What `schema` marks with `x-mcp-header`; a tool whose marks break the rules for them is not
/// to be offered.
fn mirroredIn(
    arena: Allocator,
    schema: Value,
) error{ OutOfMemory, InvalidSchema }![]const Mirrored {
    var list: std.ArrayList(Mirrored) = .empty;
    try findMirrored(arena, &list, schema, &.{});
    return list.items;
}

fn findMirrored(
    arena: Allocator,
    list: *std.ArrayList(Mirrored),
    node: Value,
    /// Null once it is not by way of `properties` alone.
    path: ?[]const []const u8,
) error{ OutOfMemory, InvalidSchema }!void {
    const map = switch (node) {
        .object => |map| map,
        .array => |array| {
            for (array.items) |item| try findMirrored(arena, list, item, null);
            return;
        },
        else => return,
    };
    if (map.get("x-mcp-header")) |mark| {
        const name = string(mark) orelse return error.InvalidSchema;
        const way = path orelse return error.InvalidSchema;
        const kind = string(map.get("type")) orelse return error.InvalidSchema;
        for ([_][]const u8{ "string", "integer", "boolean" }) |allowed| {
            if (std.mem.eql(u8, kind, allowed)) break;
        } else return error.InvalidSchema;
        if (name.len == 0 or way.len == 0) return error.InvalidSchema;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and
            std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return error.InvalidSchema;
        const header = try std.mem.concat(arena, u8, &.{ "mcp-param-", name });
        for (list.items) |other| if (std.ascii.eqlIgnoreCase(other.header, header))
            return error.InvalidSchema;
        const steps = try arena.alloc([]const u8, way.len);
        for (steps, way) |*step, from| step.* = try arena.dupe(u8, from);
        try list.append(arena, .{ .header = header, .path = steps });
    }
    var it = map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "properties") and value == .object) {
            var properties = value.object.iterator();
            while (properties.next()) |property| try findMirrored(
                arena,
                list,
                property.value_ptr.*,
                if (path) |way|
                    try std.mem.concat(arena, []const u8, &.{ way, &.{property.key_ptr.*} })
                else
                    null,
            );
            continue;
        }
        // These hold data, not schemas.
        for ([_][]const u8{ "default", "enum", "const", "examples" }) |data| {
            if (std.mem.eql(u8, key, data)) break;
        } else try findMirrored(arena, list, value, null);
    }
}

// -- Values --------------------------------------------------------------------------------

fn string(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn object(value: ?Value) ?std.json.ObjectMap {
    const v = value orelse return null;
    return if (v == .object) v.object else null;
}

fn boolean(value: ?Value) ?bool {
    const v = value orelse return null;
    return if (v == .bool) v.bool else null;
}

fn number(value: ?Value) ?f64 {
    const v = value orelse return null;
    if (v != .number_string) return null;
    const n = std.fmt.parseFloat(f64, v.number_string) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

fn integer(value: ?Value) ?i32 {
    const v = value orelse return null;
    return if (v == .number_string) std.fmt.parseInt(i32, v.number_string, 10) catch null else null;
}

fn idOf(value: ?Value) ?u64 {
    const v = value orelse return null;
    return if (v == .number_string) std.fmt.parseInt(u64, v.number_string, 10) catch null else null;
}

/// What is made of a server's `lines`, written to `w`: for the fuzzer.
pub fn receiveFrom(gpa: Allocator, lines: []const u8, w: *Io.Writer) anyerror!void {
    var apart: std.heap.ArenaAllocator = .init(gpa);
    defer apart.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Told = struct {
        fn tell(context: ?*anyopaque, update: Progress.Update) void {
            const to: *Io.Writer = @ptrCast(@alignCast(context.?));
            to.print("{f}", .{shown(update.message)}) catch {};
        }
    };
    var failure: ?Failure = null;
    var waiting: Waiting = .{
        .id = 1,
        .late = 2,
        .timeout = null,
        .progress = .{ .context = w, .report = Told.tell },
        .failure = &failure,
    };
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        const taken = try take(arena, &apart, line, &waiting);
        if (taken != .answer) continue;
        const result = object(taken.answer.object.get("result")) orelse continue;
        if (toResult(result)) |r| {
            try w.print("{f}", .{r});
            _ = r.as(struct { a: ?i64 = null, b: []const u8 = "" }, arena) catch {};
        } else |_| {}
        const schema = result.get("inputSchema") orelse continue;
        for (mirroredIn(arena, schema) catch continue) |one| try w.writeAll(one.header);
    }
}

const testing = std.testing;

fn startScript(script: []const u8, options: Options) !*Client {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    return start(testing.allocator, testing.io, &.{ "/bin/sh", "-c", script }, &environ, options);
}

const test_server = @embedFile("testdata/server.sh");

test "a server of an earlier revision, and what it says that is no answer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try startScript(test_server, .{});
    defer c.close();
    try testing.expectEqualStrings("2025-06-18", c.version);
    try testing.expectEqualStrings("Be kind.", c.server.instructions);
    const list = try c.tools(arena);
    try testing.expectEqual(2, list.len);
    try testing.expectEqual(true, list[0].read_only);
    try testing.expectEqualStrings("two", list[1].name);

    const Heard = struct {
        done: f64 = 0,
        n: usize = 0,
        fn hear(context: ?*anyopaque, update: Progress.Update) void {
            const h: *@This() = @ptrCast(@alignCast(context.?));
            h.done = update.done / update.total.?;
            h.n += 1;
        }
    };
    var heard: Heard = .{};
    const result = try c.call(arena, "one", .{ .a = @as(?u8, null) }, .{
        .progress = .{ .context = &heard, .report = Heard.hear },
    });
    try testing.expectEqual(Heard{ .done = 0.25, .n = 1 }, heard);
    const Got = struct { n: u64 };
    try testing.expectEqual(Got{ .n = 12345678901234567890 }, try result.as(Got, arena));
    try testing.expectEqualStrings("a [31mb\n[image image/png]\n", try std.fmt.allocPrint(
        arena,
        "{f}",
        .{result},
    ));
    try testing.expectError(error.Refused, c.call(arena, "two", .{}, .{}));
    try testing.expectEqualStrings("no   such (-32602)", try std.fmt.allocPrint(
        arena,
        "{f}",
        .{c.failure.?},
    ));
    try testing.expectError(error.InvalidArguments, c.callText(arena, "two", "[]", .{}));
}

test "a call that takes too long is given up, and the next one works" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try startScript(test_server, .{});
    defer c.close();
    const brief: CallOptions = .{ .timeout = .fromMilliseconds(50) };
    try testing.expectError(error.Timeout, c.call(arena, "stuck", .{}, brief));
    try testing.expect((try c.call(arena, "next", .{}, .{})).is_error);
    for (0..2) |_| try testing.expectError(error.Closed, c.call(arena, "end", .{}, .{}));
}

/// Answers `server/discover`, waits for five calls, tells how far each is but `stuck`, waits
/// until that is canceled, and only then answers, the last first.
const crowd_server =
    \\say() { printf '%s\n' "$1"; }
    \\field() { rest=${1#*"\"$2\":"}; printf %s "${rest%%[,\}]*}"; }
    \\read -r line
    \\say '
++ discoveredAs("1") ++
    \\'
    \\all=
    \\for i in 1 2 3 4 5; do
    \\    read -r line
    \\    id=$(field "$line" id)
    \\    case "$line" in
    \\    *'"name":"stuck"'*) stuck=$id; continue ;;
    \\    esac
    \\    all="$id:$(field "$line" n) $all"
    \\done
    \\for one in $all; do
    \\    id=${one%:*}
    \\    say '{"params":{"progressToken":'$id',"progress":1},"method":"notifications/progress"}'
    \\done
    \\read -r line
    \\[ "$(field "$line" requestId)" = "$stuck" ] || exit 1
    \\for one in $all; do
    \\    say '{"id":'${one%:*}',"result":{"structuredContent":{"n":'${one#*:}'}}}'
    \\done
    \\read -r line
;

const One = struct {
    failure: ?Failure = null,
    heard: usize = 0,

    fn hear(context: ?*anyopaque, _: Progress.Update) void {
        const one: *One = @ptrCast(@alignCast(context.?));
        _ = @atomicRmw(usize, &one.heard, .Add, 1, .release);
    }

    fn run(one: *One, c: *Client, name: []const u8, n: usize) anyerror!usize {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const result = try c.call(arena, name, .{ .n = n }, .{
            .failure = &one.failure,
            .progress = .{ .context = one, .report = hear },
        });
        return (try result.as(struct { n: usize }, arena)).n;
    }
};

test "several calls at once, answered in another order, and one canceled" {
    const c = try startScript(crowd_server, .{});
    defer c.close();
    var ones: [5]One = @splat(.{});
    var futures: [5]Io.Future(anyerror!usize) = undefined;
    for (&futures, &ones, 0..) |*future, *one, n| future.* = try testing.io.concurrent(One.run, .{
        one, c, if (n == 2) "stuck" else "t", n,
    });
    for (&ones, 0..) |*one, n| while (n != 2 and @atomicLoad(usize, &one.heard, .acquire) == 0)
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, futures[2].cancel(testing.io));
    var failed: ?anyerror = null;
    for (&futures, &ones, 0..) |*future, one, n| if (n != 2) {
        const got = future.await(testing.io) catch |err| {
            failed = err;
            continue;
        };
        testing.expectEqual(n, got) catch |err| {
            failed = err;
        };
        testing.expectEqual(1, one.heard) catch |err| {
            failed = err;
        };
    };
    if (failed) |err| return err;
}

test "a call given up while it is being sent does not end the others" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // More than a pipe holds, to a server that is not reading yet.
    const c = try startScript(
        "read -r line; printf '%s\\n' '" ++ comptime discoveredAs("1") ++ "'; sleep 0.3;" ++
            "read -r long; read -r cancel; read -r line; printf '%s\\n' " ++
            "\"{\\\"id\\\":3,\\\"result\\\":{\\\"structuredContent\\\":" ++
            "{\\\"long\\\":${#long}}}}\"",
        .{},
    );
    defer c.close();
    const long = try arena.alloc(u8, 1 << 20);
    @memset(long, 'x');
    const brief: CallOptions = .{ .timeout = .fromMilliseconds(50) };
    try testing.expectError(error.Timeout, c.call(arena, "t", .{ .long = long }, brief));
    const Got = struct { long: usize };
    const got = try (try c.call(arena, "u", .{}, .{})).as(Got, arena);
    try testing.expect(got.long > long.len);
}

test "a server that ends, floods, or never agrees is an error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try testing.expectError(error.Closed, startScript("exit 3", .{}));
    const none: Environ.Map = .init(testing.allocator);
    if (start(testing.allocator, testing.io, &.{"/nonexistent/server"}, &none, .{})) |_|
        return error.TestUnexpectedResult
    else |_| {}
    const forever = "while :; do printf aaaaaaaaaaaaaaaa; done";
    try testing.expectError(error.TooLarge, startScript(forever, .{ .max_message = 10_000 }));
    try testing.expectError(error.Timeout, startScript("sleep 60 & wait", .{
        .connect_timeout = .fromMilliseconds(60),
    }));
    const newer =
        \\read -r line
        \\printf '%s\n' '{"id":1,"error":{"code":-32022,"data":{"supported":["2099-01-01"]}}}'
    ;
    try testing.expectError(error.UnsupportedVersion, startScript(newer, .{}));
}

test "a server slow to start may still answer the first question" {
    const slow = "read -r a; read -r b; printf '%s\\n' '" ++ comptime discoveredAs("1") ++ "'";
    const c = try startScript(slow, .{ .connect_timeout = .fromMilliseconds(500) });
    defer c.close();
    try testing.expectEqualStrings(modern, c.version);
    try testing.expectEqualStrings("s", c.server.name);
}

test "what a server started is stopped with it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPathFile(testing.io, ".", &path_buffer)];
    var script_buffer: [Io.Dir.max_path_bytes + 100]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buffer, "cd '{s}'; " ++
        "(trap '' TERM; while :; do echo >>beat; sleep 0.02; done) & wait", .{path});
    try testing.expectError(error.Timeout, startScript(script, .{
        .connect_timeout = .fromMilliseconds(200),
    }));
    const size = (try tmp.dir.statFile(testing.io, "beat", .{})).size;
    try testing.expect(size > 0);
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    try testing.expectEqual(size, (try tmp.dir.statFile(testing.io, "beat", .{})).size);
}

test "a list without an end, and requests without one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try startScript(test_server, .{ .max_message = 1000 });
    defer c.close();
    // The same page over and over, then ever others, too long together.
    try testing.expectError(error.InvalidResponse, c.resources(arena));
    try testing.expectEqualStrings("the list does not go on", c.failure.?.message);
    try testing.expectError(error.TooLarge, c.resources(arena));
    // What is answered on the way is not kept.
    var small: [16 << 10]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&small);
    try testing.expect((try c.call(fixed.allocator(), "pings", .{}, .{})).is_error);
}

test environment {
    var from: Environ.Map = .init(testing.allocator);
    defer from.deinit();
    try from.put("PATH", "/bin");
    try from.put("GITHUB_TOKEN", "s3cret");
    var map = try environment(testing.allocator, &from);
    defer map.deinit();
    try testing.expectEqual(1, map.count());
    try testing.expectEqualStrings("/bin", map.get("PATH").?);
}

test "JSON that nests too deep is not looked at" {
    try checkDepth("{\"a\":\"[[[\\\"[\",\"b\":[]}");
    try checkDepth(&@as([128]u8, @splat('[')));
    try testing.expectError(error.InvalidResponse, checkDepth(&@as([129]u8, @splat('['))));
}

test mirroredIn {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"properties":{
        \\  "a":{"type":"string","x-mcp-header":"A","default":{"x-mcp-header":1}},
        \\  "o":{"properties":{"x-mcp-header":{"type":"integer","x-mcp-header":"B-c"}}}}}
    , .{});
    const found = try mirroredIn(arena, good);
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings("mcp-param-A", found[0].header);
    try testing.expectEqualDeep(&[_][]const u8{ "o", "x-mcp-header" }, found[1].path);
    const it = "{\"type\":\"string\",\"x-mcp-header\":\"A\"}";
    for ([_][]const u8{
        "{\"type\":\"number\",\"x-mcp-header\":\"A\"}",
        "{\"type\":\"string\",\"x-mcp-header\":\"\"}",
        "{\"type\":\"string\",\"x-mcp-header\":\"a b\"}",
        "{\"type\":\"string\",\"x-mcp-header\":\"a\\r\\nb\"}",
        "{\"type\":\"string\",\"x-mcp-header\":7}",
        "{\"x-mcp-header\":\"A\"}",
        "{\"items\":" ++ it ++ "}",
        "{\"anyOf\":[{\"properties\":{\"b\":" ++ it ++ "}}]}",
        it ++ ",\"b\":{\"type\":\"string\",\"x-mcp-header\":\"a\"}",
    }) |property| {
        const text = try std.fmt.allocPrint(arena, "{{\"properties\":{{\"a\":{s}}}}}", .{property});
        const schema = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
        try testing.expectError(error.InvalidSchema, mirroredIn(arena, schema));
    }
}

test encodeHeader {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The specification's own examples.
    for ([_][2][]const u8{
        .{ "us-west1", "us-west1" },
        .{ "Hello, \u{4e16}\u{754c}", "=?base64?SGVsbG8sIOS4lueVjA==?=" },
        .{ " padded ", "=?base64?IHBhZGRlZCA=?=" },
        .{ "line1\nline2", "=?base64?bGluZTEKbGluZTI=?=" },
        .{ "=?base64?literal?=", "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=" },
    }) |pair| {
        try testing.expectEqualStrings(pair[1], try encodeHeader(arena, pair[0]));
        try testing.expectEqualStrings(pair[0], try Server.decodeHeader(arena, pair[1]));
    }
}

/// A server over HTTP that gives a script's answers one after the other, and keeps what came.
const TestServer = struct {
    listener: Io.net.Server,
    answers: []const Scripted,
    /// Heads and bodies.
    seen: std.ArrayList(u8) = .empty,
    n: usize = 0,
    /// Go on after the last answer, for what was held.
    stays: bool = false,

    const Scripted = struct {
        status: u16 = 200,
        headers: []const u8 = "content-type: application/json\r\n",
        body: []const u8 = "",
        /// Instead of closing the connection.
        hold: bool = false,
        /// Hold it, and take the next all the same.
        apart: bool = false,
    };

    fn holdOn(stream: Io.net.Stream) void {
        defer stream.close(testing.io);
        testing.io.sleep(.fromSeconds(60), .awake) catch {};
    }

    fn serve(s: *TestServer) anyerror!void {
        const io = testing.io;
        var held: Io.Group = .init;
        defer held.cancel(io);
        while (s.n < s.answers.len) : (_ = @atomicRmw(usize, &s.n, .Add, 1, .release)) {
            const stream = try s.listener.accept(io);
            var is_ours = true;
            defer if (is_ours) stream.close(io);
            var buffer: [8192]u8 = undefined;
            var reader = stream.reader(io, &buffer);
            var http: std.http.Server = .init(&reader.interface, undefined);
            const head = (try http.receiveHead());
            const length = head.head.content_length orelse 0;
            try s.seen.appendSlice(testing.allocator, head.head_buffer);
            const body = try reader.interface.readAlloc(testing.allocator, length);
            defer testing.allocator.free(body);
            try s.seen.appendSlice(testing.allocator, body);
            const answer = s.answers[s.n];
            var writer = stream.writer(io, &.{});
            try writer.interface.print("HTTP/1.1 {d} x\r\nconnection: close\r\n{s}\r\n{s}", .{
                answer.status, answer.headers, answer.body,
            });
            if (answer.apart) {
                try held.concurrent(io, holdOn, .{stream});
                is_ours = false;
            }
            if (answer.hold) _ = try reader.interface.discardRemaining();
        }
        if (s.stays) try io.sleep(.fromSeconds(60), .awake);
    }
};

const HttpFixture = struct {
    server: TestServer,
    serving: Io.Future(anyerror!void),
    http: std.http.Client,
    url_buffer: [64]u8,
    arena: std.heap.ArenaAllocator,

    fn start(f: *HttpFixture, answers: []const TestServer.Scripted) !HttpClient {
        const io = testing.io;
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        f.server = .{ .listener = try address.listen(io, .{}), .answers = answers };
        errdefer f.server.listener.deinit(io);
        f.serving = try io.concurrent(TestServer.serve, .{&f.server});
        f.http = .{ .allocator = testing.allocator, .io = io };
        f.arena = .init(testing.allocator);
        return .{
            .client = &f.http,
            .base_url = try std.fmt.bufPrint(&f.url_buffer, "http://{f}/mcp?a=b", .{
                f.server.listener.socket.address,
            }),
            .auth = &.{.{ .token = "s3cret" }},
        };
    }

    fn stop(f: *HttpFixture) void {
        f.serving.cancel(testing.io) catch {};
        f.server.listener.deinit(testing.io);
        f.server.seen.deinit(testing.allocator);
        f.http.deinit();
        f.arena.deinit();
    }

    fn expectSeen(f: *HttpFixture, times: usize, text: []const u8) !void {
        errdefer std.debug.print("{s}\nin\n{s}\n", .{ text, f.server.seen.items });
        try testing.expectEqual(times, std.mem.count(u8, f.server.seen.items, text));
    }
};

const test_events = "content-type: text/event-stream\r\n";

fn discoveredAs(comptime id: []const u8) []const u8 {
    return "{\"id\":" ++ id ++ ",\"result\":{\"resultType\":\"complete\"," ++
        "\"supportedVersions\":[\"2026-07-28\"],\"_meta\":{\"" ++ field.server ++
        "\":{\"name\":\"s\",\"version\":\"2\"}}}}";
}

test "over HTTP: what goes into headers, a stream, and headers learned late" {
    var f: HttpFixture = undefined;
    const api = try f.start(&.{
        .{ .status = 400, .body = "{\"id\":1,\"error\":{\"code\":-32022,\"data\":" ++
            "{\"supported\":[\"2026-07-28\"]}}}" },
        .{ .body = comptime discoveredAs("2") },
        .{ .status = 400, .body = "{\"id\":3,\"error\":{\"code\":-32020}}" },
        .{ .body = "{\"id\":4,\"result\":{\"tools\":[" ++
            "{\"name\":\"t\",\"inputSchema\":{\"properties\":{" ++
            "\"a\":{\"type\":\"integer\",\"x-mcp-header\":\"Nr\"}," ++
            "\"b\":{\"type\":\"string\",\"x-mcp-header\":\"B\"}}}}," ++
            "{\"name\":\"bad\",\"inputSchema\":{\"items\":{\"x-mcp-header\":\"A\"}}}]}}" },
        .{ .headers = test_events, .hold = true, .body = ": hi\n\n" ++
            "data: {\"method\":\"notifications/message\"}\n\n" ++
            "event: message\ndata: {\"id\":5,\"result\":{\"content\":[]}}\n\n" },
        .{ .headers = test_events, .body = "data: {\"id\":5,\"result\":{}}\n\n" },
        .{ .status = 401, .headers = "", .body = "no s3cret\x1b" },
        .{ .headers = test_events, .hold = true },
        .{ .body = "{\"id\":9,\"result\":{\"resultType\":\"input_required\"}}" },
    });
    defer f.stop();
    const arena = f.arena.allocator();
    const c = try connect(testing.allocator, api, .{});
    defer c.close();
    try testing.expectEqualStrings("s", c.server.name);
    const args = .{ .a = 7, .b = "\u{e4}" };
    try testing.expect(!(try c.call(arena, "t", args, .{})).is_error);
    try f.expectSeen(1, "mcp-param-Nr: 7\r\n");
    try f.expectSeen(1, "mcp-param-B: =?base64?w6Q=?=\r\n");
    try f.expectSeen(2, "mcp-method: tools/call\r\nmcp-name: t\r\n");
    try f.expectSeen(5, "mcp-protocol-version: 2026-07-28\r\n");
    try f.expectSeen(5, "authorization: Bearer s3cret\r\n");
    // A stream that ends without an answer, a refusal, no answer in time, and a question.
    try testing.expectError(error.Closed, c.call(arena, "t", .{}, .{}));
    try testing.expectError(error.HttpStatus, c.call(arena, "t", .{}, .{}));
    try testing.expectEqual(401, c.failure.?.code);
    try testing.expectEqual(null, std.mem.indexOf(u8, c.failure.?.message, "s3cret"));
    const brief: CallOptions = .{ .timeout = .fromMilliseconds(50) };
    try testing.expectError(error.Timeout, c.call(arena, "t", .{}, brief));
    try testing.expectError(error.InputRequired, c.call(arena, "t", .{}, .{}));
    // Closing the connection said it.
    try f.expectSeen(0, "notifications/cancelled");
}

test "over HTTP before 2026-07-28: a session, opened again when it is lost" {
    const opened: TestServer.Scripted = .{
        .headers = test_events ++ "mcp-session-id: one\r\n",
        .body = "data: {\"id\":2,\"result\":{\"protocolVersion\":\"2025-11-25\"}}\n\n",
    };
    const accepted: TestServer.Scripted = .{ .status = 202, .headers = "" };
    var f: HttpFixture = undefined;
    const api = try f.start(&.{
        .{ .body = "{\"id\":1,\"result\":{}}" },
        opened,
        accepted,
        .{ .status = 404, .headers = "", .body = "{\"error\":{\"code\":-32001}}" },
        .{
            .headers = "content-type: application/json\r\nmcp-session-id: two\r\n",
            .body = "{\"id\":4,\"result\":{\"protocolVersion\":\"2025-06-18\"}}",
        },
        accepted,
        .{ .body = "{\"id\":5,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"[4]\"}]}}" },
        .{ .headers = test_events, .hold = true },
        accepted,
        accepted,
    });
    defer f.stop();
    const arena = f.arena.allocator();
    const c = try connect(testing.allocator, api, .{});
    {
        defer c.close();
        const result = try c.call(arena, "t", .{}, .{});
        try testing.expectEqualDeep(&[_]u8{4}, try result.as([]const u8, arena));
        const brief: CallOptions = .{ .timeout = .fromMilliseconds(50) };
        try testing.expectError(error.Timeout, c.call(arena, "t", .{}, brief));
    }
    try f.expectSeen(1, "\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":6}");
    try f.expectSeen(2, "mcp-session-id: one\r\n");
    try f.expectSeen(5, "mcp-session-id: two\r\n");
    try f.expectSeen(1, "DELETE /mcp?a=b HTTP/1.1\r\n");
}

test "over HTTP: a call goes on while another is not answered" {
    var f: HttpFixture = undefined;
    const api = try f.start(&.{
        .{ .body = comptime discoveredAs("1") },
        .{ .headers = test_events, .apart = true },
        .{ .body = "{\"id\":3,\"result\":{\"structuredContent\":{\"n\":7}}}" },
    });
    defer f.stop();
    f.server.stays = true;
    const c = try connect(testing.allocator, api, .{});
    defer c.close();
    var slow: One = .{};
    var waiting = try testing.io.concurrent(One.run, .{ &slow, c, "slow", 0 });
    while (@atomicLoad(usize, &f.server.n, .acquire) < 2)
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    var one: One = .{};
    try testing.expectEqual(7, try one.run(c, "t", 0));
    try testing.expectError(error.Canceled, waiting.cancel(testing.io));
}

test "over HTTP: a stream that breaks off is taken up again, and the call not repeated" {
    const opened: TestServer.Scripted = .{
        .headers = "content-type: application/json\r\nmcp-session-id: one\r\n",
        .body = "{\"id\":2,\"result\":{\"protocolVersion\":\"2025-11-25\"}}",
    };
    const accepted: TestServer.Scripted = .{ .status = 202, .headers = "" };
    const same: TestServer.Scripted = .{ .headers = test_events };
    var f: HttpFixture = undefined;
    const api = try f.start(&.{
        .{ .status = 400, .headers = "" },
        opened,
        accepted,
        .{ .headers = test_events, .body = "id: a\nretry: 1\ndata:\n\nid: half\n" },
        .{ .headers = test_events, .body = "id: b\ndata: {\"id\":3,\"resu" },
        .{ .headers = test_events, .body = "id: c\ndata: {\"id\":3,\"result\":{}}\n\n" },
        // Forever nothing, and then one that does not know the event.
        .{ .headers = test_events, .body = "id: d\ndata:\nretry: 1\n\n" },
        same,
        same,
        same,
        same,
        same,
        accepted,
        .{ .headers = test_events, .body = "id: e\ndata:\nretry: 1\n\n" },
        .{ .status = 404, .headers = "" },
        accepted,
        // Without an ID there is nothing to go on from.
        same,
        accepted,
        accepted,
    });
    defer f.stop();
    const arena = f.arena.allocator();
    {
        const c = try connect(testing.allocator, api, .{});
        defer c.close();
        _ = try c.call(arena, "t", .{}, .{});
        try f.expectSeen(2, "last-event-id: a\r\n");
        try f.expectSeen(2, "GET /mcp?a=b HTTP/1.1\r\n");
        for (0..3) |_| try testing.expectError(error.Closed, c.call(arena, "t", .{}, .{}));
    }
    try f.expectSeen(2 + max_resumes + 1, "GET /mcp?a=b HTTP/1.1\r\n");
    try f.expectSeen(max_resumes, "last-event-id: d\r\n");
    try f.expectSeen(4, "\"method\":\"tools/call\"");
    for ([_][]const u8{ "4", "5", "6" }) |id| {
        const canceled = try std.fmt.allocPrint(arena, "{{\"requestId\":{s}}}", .{id});
        try f.expectSeen(1, canceled);
    }
}

/// Gives out one token after another, and says yes to whoever asks for one.
const TestAuth = struct {
    serial: u8 = 0,
    seen: []const u8 = "",

    fn authorizer(a: *TestAuth, url: []const u8) Authorizer {
        return .{ .context = a, .url = url, .token = token, .refused = refused };
    }

    fn token(context: *anyopaque, arena: Allocator) anyerror!?[]const u8 {
        const a: *TestAuth = @ptrCast(@alignCast(context));
        if (a.serial == 0) return null;
        return try std.fmt.allocPrint(arena, "token-{d}", .{a.serial});
    }

    fn refused(context: *anyopaque, arena: Allocator, refusal: Authorizer.Refusal) anyerror!bool {
        const a: *TestAuth = @ptrCast(@alignCast(context));
        a.seen = try std.fmt.allocPrint(arena, "{s}{d} {s} {s} {d};", .{
            a.seen,
            @backingInt(refusal.status),
            refusal.token orelse "none",
            Response.findChallenge(refusal.headers, "bearer", "scope") orelse "-",
            refusal.attempt,
        });
        a.serial += 1;
        return true;
    }
};

test "over HTTP: a login the server asks for, and more of one, but not for ever" {
    const refusal: TestServer.Scripted = .{
        .status = 401,
        .headers = "www-authenticate: Bearer scope=\"a\"\r\n",
    };
    var f: HttpFixture = undefined;
    var api = try f.start(&.{
        refusal,
        .{ .body = comptime discoveredAs("2") },
        .{ .status = 403, .headers = "www-authenticate: Bearer scope=b\r\n" },
        .{ .body = "{\"id\":4,\"result\":{}}" },
        refusal,
        refusal,
        refusal,
        refusal,
    });
    defer f.stop();
    const arena = f.arena.allocator();
    api.auth = &.{};
    var auth: TestAuth = .{};
    const options: Options = .{ .auth = auth.authorizer(api.base_url) };
    const c = try connect(testing.allocator, api, options);
    defer c.close();
    _ = try c.call(arena, "t", .{}, .{});
    try testing.expectEqualStrings("401 none a 0;403 token-1 b 0;", auth.seen);
    try f.expectSeen(2, "authorization: Bearer token-1\r\n");
    try f.expectSeen(1, "authorization: Bearer token-2\r\n");
    try testing.expectError(error.HttpStatus, c.call(arena, "t", .{}, .{}));
    try testing.expectEqual(5, auth.serial);
    try testing.expectError(error.WrongServer, connect(testing.allocator, api, .{
        .auth = auth.authorizer("https://other.example/mcp"),
    }));
}

/// Says "blue" to every question, and that there are no roots.
fn sayBlue(_: ?*anyopaque, arena: Allocator, method: []const u8, params: Value) anyerror!?Value {
    if (std.mem.eql(u8, method, "roots/list")) return error.NoRoots;
    try testing.expectEqualStrings("Which?", string(params.object.get("message")).?);
    return try std.json.parseFromSliceLeaky(Value, arena,
        \\{"action":"accept","content":{"color":"blue"}}
    , .{});
}
const blue: Handler = .{ .elicitation = true, .roots = true, .answer = sayBlue };

test "what a server asks on the way is answered by the app" {
    const ask = "{\"resultType\":\"input_required\",\"requestState\":\"s1\"," ++
        "\"inputRequests\":{\"q\":{\"method\":\"elicitation/create\"," ++
        "\"params\":{\"message\":\"Which?\"}}}}";
    var f: HttpFixture = undefined;
    const api = try f.start(&.{
        .{ .body = comptime discoveredAs("1") },
        .{ .body = "{\"id\":2,\"result\":" ++ ask ++ "}" },
        .{ .body = "{\"id\":3,\"result\":{\"resultType\":\"input_required\"," ++
            "\"requestState\":\"s2\"}}" },
        .{ .body = "{\"id\":4,\"result\":{\"resultType\":\"complete\"}}" },
        .{ .body = "{\"id\":5,\"result\":{\"resultType\":\"input_required\"," ++
            "\"inputRequests\":{\"q\":{\"method\":\"sampling/createMessage\"}}}}" },
    });
    defer f.stop();
    const arena = f.arena.allocator();
    {
        const c = try connect(testing.allocator, api, .{ .handler = blue });
        defer c.close();
        _ = try c.call(arena, "t", .{}, .{});
        try f.expectSeen(1, "\"inputResponses\":{\"q\":{\"action\":\"accept\"," ++
            "\"content\":{\"color\":\"blue\"}}},\"requestState\":\"s1\"");
        try f.expectSeen(1, "\"arguments\":{},\"requestState\":\"s2\"");
        // One that this client did not offer.
        try testing.expectError(error.InputRequired, c.call(arena, "t", .{}, .{}));
        try f.expectSeen(5, "clientCapabilities\":{\"elicitation\":{},\"roots\":{}}");
    }
    // Before 2026-07-28, as requests of the server's; over HTTP by a stream of its own.
    {
        const accepted: TestServer.Scripted = .{ .status = 202, .headers = "" };
        var g: HttpFixture = undefined;
        const other = try g.start(&.{
            .{ .status = 400, .headers = "" },
            .{
                .headers = "content-type: application/json\r\nmcp-session-id: one\r\n",
                .body = "{\"id\":2,\"result\":{\"protocolVersion\":\"2025-11-25\"}}",
            },
            accepted,
            .{ .headers = test_events, .body = "id: x\nretry: 1\ndata: {\"id\":\"q\"," ++
                "\"method\":\"elicitation/create\",\"params\":{\"message\":\"Which?\"}}\n\n" },
            accepted,
            // It broke off, and goes on.
            .{ .headers = test_events, .apart = true },
            .{ .body = "{\"id\":3,\"result\":{}}" },
            accepted,
        });
        defer g.stop();
        g.server.stays = true;
        {
            const c = try connect(testing.allocator, other, .{ .handler = blue });
            defer c.close();
            while (@atomicLoad(usize, &g.server.n, .acquire) < 6)
                try testing.io.sleep(.fromMilliseconds(5), .awake);
            _ = try c.call(arena, "t", .{}, .{});
        }
        try g.expectSeen(1, "{\"jsonrpc\":\"2.0\",\"id\":\"q\",\"result\":{\"action\":\"accept\"");
        try g.expectSeen(2, "GET /mcp?a=b HTTP/1.1\r\n");
        try g.expectSeen(1, "last-event-id: x\r\n");
        try g.expectSeen(1, "DELETE ");
    }
    const c = try startScript(
        \\say() { printf '%s\n' "$1"; }
        \\read -r line; say '{"id":1,"error":{}}'
        \\read -r line; say '{"id":2,"result":{"protocolVersion":"2025-06-18"}}'
        \\case "$line" in *'"capabilities":{"elicitation":{},"roots":{}}'*) ;; *) exit ;; esac
        \\read -r line; read -r line
        \\say '{"id":"a","method":"elicitation/create","params":{"message":"Which?"}}'
        \\read -r one
        \\say '{"id":"b","method":"roots/list"}'
        \\read -r two
        \\say '{"id":3,"result":{"structuredContent":['"$one,$two"']}}'
        \\read -r line
    , .{ .handler = blue });
    defer c.close();
    const result = try c.call(arena, "t", .{}, .{});
    try testing.expectEqualStrings(
        "[{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{\"action\":\"accept\"," ++
            "\"content\":{\"color\":\"blue\"}}},{\"jsonrpc\":\"2.0\",\"id\":\"b\"," ++
            "\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}]",
        try Stringify.valueAlloc(arena, result.structured.?, .{}),
    );
}

test "prompts" {
    var f: HttpFixture = undefined;
    const api = try f.start(&.{
        .{ .body = comptime discoveredAs("1") },
        .{ .body = "{\"id\":2,\"result\":{\"prompts\":[{\"name\":\"p\",\"arguments\":" ++
            "[{\"name\":\"a\",\"required\":true},{}]},7]}}" },
        .{ .body = "{\"id\":3,\"result\":{\"messages\":[{\"role\":\"user\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"hi\"}}]}}" },
        .{ .body = "{\"id\":4,\"result\":{\"messages\":[{}]}}" },
    });
    defer f.stop();
    const arena = f.arena.allocator();
    const c = try connect(testing.allocator, api, .{});
    defer c.close();
    const list = try c.prompts(arena);
    try testing.expectEqual(1, list.len);
    const expected: []const Prompt.Argument = &.{.{ .name = "a", .required = true }};
    try testing.expectEqualDeep(expected, list[0].arguments);
    const messages = try c.prompt(arena, "p", .{ .a = "x" }, .{});
    try testing.expectEqualStrings("user", messages[0].role);
    try testing.expectEqualStrings("hi", Result.textOf(messages[0].content).?);
    try f.expectSeen(1, "mcp-method: prompts/get\r\nmcp-name: p\r\n");
    try testing.expectError(error.InvalidResponse, c.prompt(arena, "p", .{}, .{}));
}

test "over HTTP: why it does not connect" {
    var f: HttpFixture = undefined;
    const api = try f.start(&.{.{ .status = 401, .body = "{\"message\":\"who\\u001b?\"}" }});
    defer f.stop();
    var buffer: [200]u8 = undefined;
    var why: Io.Writer = .fixed(&buffer);
    try testing.expectError(error.HttpStatus, connect(testing.allocator, api, .{ .why = &why }));
    try testing.expectStringEndsWith(why.buffered(), "/mcp: 401 Unauthorized: who ?");
}

test "over HTTP: credentials do not go over plain http" {
    var http: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer http.deinit();
    try testing.expectError(error.InsecureUrl, connect(testing.allocator, .{
        .client = &http,
        .base_url = "http://mcp.example/mcp",
        .auth = &.{.{ .token = "s3cret" }},
    }, .{}));
}
