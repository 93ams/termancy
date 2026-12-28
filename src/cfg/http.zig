//! Configuration from a URL, as a `Config.Source`, over `std.http.Client`:
//!
//! ```zig
//! var client: std.http.Client = .{ .allocator = gpa, .io = io };
//! defer client.deinit();
//! var remote: cfg.http.Remote = .init(gpa, &client, "https://config.example/app.toml", .{});
//! defer remote.deinit();
//! try config.loadFrom(io, remote.source(), &diag);
//! ```
//!
//! The format is the one given, else the one the response's `Content-Type` names
//! (`application/json`, `application/toml`, `text/yaml`, `application/vnd.app+json`), else
//! the one the URL's path ends in. Each request after the first is conditional on the
//! response's `ETag` (`If-None-Match`) or `Last-Modified` (`If-Modified-Since`), so
//! `Config.changed` costs a `304 Not Modified` while nothing changed; a server that sends
//! neither is fetched whole and compared by its bytes. A response larger than
//! `Options.max_size`, a status other than 2xx or 304, and a request that takes longer than
//! `Options.timeout` fail the load, described in its diagnostic.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Config = @import("Config.zig");
const Diagnostic = @import("Diagnostic.zig");
const Format = @import("format.zig").Format;
const Value = @import("value.zig").Value;

pub const Options = struct {
    /// The document's format; null takes it from `Content-Type`, then the URL.
    format: ?Format = null,
    /// The longest a request may take, from connecting to the last byte; null waits as long
    /// as it takes. Without concurrency in the `Io`, there is no limit either.
    timeout: ?Io.Duration = .fromSeconds(10),
    /// The largest document accepted.
    max_size: usize = Config.max_file_size,
    max_redirects: u16 = 3,
    /// Sent with each request but not to another host a redirect leads to:
    /// `Authorization`, an API key.
    headers: []const std.http.Header = &.{},
    user_agent: []const u8 = "termancy-cfg",
};

/// Why a request failed, besides the client's own errors.
pub const Error = error{
    /// The server answered with a status other than 2xx or 304.
    HttpStatus,
    /// The document is larger than `Options.max_size`.
    TooLarge,
    /// No format given, and neither `Content-Type` nor the URL names one.
    UnknownFormat,
    /// It took longer than `Options.timeout`.
    Timeout,
    InvalidUrl,
    /// The connection or the response failed; `Remote.problem` names the client's error.
    RequestFailed,
};

/// One URL, the last document it served, and how to ask whether it has changed.
pub const Remote = struct {
    gpa: Allocator,
    client: *std.http.Client,
    /// Borrowed: keep it alive as long as the source.
    url: []const u8,
    options: Options,
    /// The last document served, owned.
    body: ?[]u8 = null,
    format: ?Format = null,
    etag: ?[]u8 = null,
    last_modified: ?[]u8 = null,
    /// `changed` fetched a new `body` that no `load` has parsed yet.
    fresh: bool = false,
    /// The last request failed.
    down: bool = false,
    /// What the last request that failed failed with, and its message, which `load`
    /// reports. A failed check (`changed`) says changed, so a watch reloads and reports it.
    failure: ?anyerror = null,
    problem_buffer: [160]u8 = undefined,
    problem: []const u8 = "",

    pub fn init(
        gpa: Allocator,
        client: *std.http.Client,
        url: []const u8,
        options: Options,
    ) Remote {
        return .{ .gpa = gpa, .client = client, .url = url, .options = options };
    }

    pub fn deinit(h: *Remote) void {
        for ([_]?[]u8{ h.body, h.etag, h.last_modified }) |owned| if (owned) |o| h.gpa.free(o);
        h.* = undefined;
    }

    /// The source for `Config.loadFrom`, named by the URL. `h` must stay where it is.
    pub fn source(h: *Remote) Config.Source {
        return .{ .context = h, .name = h.url, .load = load, .changed = changed };
    }

    fn load(context: ?*anyopaque, arena: Allocator, io: Io, diag: ?*Diagnostic) anyerror!Value {
        const h: *Remote = @ptrCast(@alignCast(context.?));
        if (h.failure) |err| return h.reportFailure(err, arena, diag);
        if (!h.fresh) _ = h.refresh(io) catch |err| {
            // `Config.loadFrom` reports every error as its own; the next wait sees the cancel.
            if (err == error.Canceled) io.recancel();
            return h.reportFailure(err, arena, diag);
        };
        h.fresh = false;
        const named = h.options.format orelse h.format orelse Format.fromPath(urlPath(h.url));
        const format = named orelse {
            h.setProblem("no format given, and neither Content-Type nor the URL names one", .{});
            return h.reportFailure(error.UnknownFormat, arena, diag);
        };
        // The tree may point into its text, and `body` is replaced when the document is.
        return format.parse(arena, try arena.dupe(u8, h.body.?), diag);
    }

    /// One conditional request: whether the document differs from the last one served.
    fn changed(context: ?*anyopaque, io: Io) bool {
        const h: *Remote = @ptrCast(@alignCast(context.?));
        // Back after a failure counts as changed, so that a watch reports it.
        const was_down = h.down;
        h.fresh = (h.refresh(io) catch |err| {
            h.fresh = false;
            // Canceled: no change to report, and the caller's next wait sees the cancel.
            if (err == error.Canceled) io.recancel();
            return err != error.Canceled;
        }) or was_down;
        return h.fresh;
    }

    fn reportFailure(h: *Remote, err: anyerror, arena: Allocator, diag: ?*Diagnostic) anyerror {
        h.failure = null;
        if (err == error.OutOfMemory) return err;
        if (diag) |d| d.message = arena.dupe(u8, h.problem) catch return error.OutOfMemory;
        return err;
    }

    fn setProblem(h: *Remote, comptime format: []const u8, args: anytype) void {
        h.problem = std.fmt.bufPrint(&h.problem_buffer, format, args) catch
            h.problem_buffer[0..h.problem_buffer.len];
    }

    /// Asks for the document, conditionally once there is one; whether a new one came. A
    /// failure is also kept in `failure` for `load` to report.
    fn refresh(h: *Remote, io: Io) (Error || Allocator.Error || Io.Cancelable)!bool {
        h.failure = null;
        h.problem = "";
        const response = h.fetchWithin(io) catch |err| {
            if (err == error.Canceled) return err;
            h.down = true;
            h.failure = err;
            if (h.problem.len == 0) h.setProblem("{s}", .{@errorName(err)});
            return err;
        };
        h.down = false;
        switch (response) {
            .not_modified => if (h.body != null) return false else {
                h.setProblem("HTTP 304 to a request for a document not yet served", .{});
                h.failure = error.HttpStatus;
                h.down = true;
                return error.HttpStatus;
            },
            .document => |document| {
                var d = document;
                defer d.deinit(h.gpa);
                std.mem.swap(?[]u8, &h.etag, &d.etag);
                std.mem.swap(?[]u8, &h.last_modified, &d.last_modified);
                h.format = d.format;
                if (h.body) |old| {
                    if (std.mem.eql(u8, old, d.bytes)) return false;
                    h.gpa.free(old);
                }
                h.body = d.bytes;
                d.bytes = &.{};
                return true;
            },
        }
    }

    const Response = union(enum) {
        not_modified,
        document: Document,
    };

    const Document = struct {
        bytes: []u8,
        etag: ?[]u8 = null,
        last_modified: ?[]u8 = null,
        format: ?Format = null,

        fn deinit(d: *Document, gpa: Allocator) void {
            for ([_]?[]u8{ d.bytes, d.etag, d.last_modified }) |owned| if (owned) |o| gpa.free(o);
        }
    };

    const Result = (Error || Allocator.Error || Io.Cancelable)!Response;
    const Race = union(enum) { fetched: Result, timed_out: Io.Cancelable!void };

    /// `fetch`, given up after `options.timeout` when the `Io` can run it concurrently.
    fn fetchWithin(h: *Remote, io: Io) Result {
        const timeout = h.options.timeout orelse return h.fetch();
        var buffer: [2]Race = undefined;
        var select: Io.Select(Race) = .init(io, &buffer);
        select.concurrent(.fetched, fetch, .{h}) catch return h.fetch();
        select.concurrent(.timed_out, Io.sleep, .{ io, timeout, .awake }) catch {};
        const first = select.await() catch |err| first: {
            // Canceled itself: the tasks are canceled below, and the cancel returned.
            break :first Race{ .fetched = err };
        };
        // The other task, canceled; a document it fetched meanwhile is dropped.
        while (select.cancel()) |other| switch (other) {
            .fetched => |result| if (result) |response| switch (response) {
                .document => |document| {
                    var d = document;
                    d.deinit(h.gpa);
                },
                .not_modified => {},
            } else |_| {},
            .timed_out => {},
        };
        return switch (first) {
            .fetched => |result| result,
            .timed_out => {
                h.setProblem("no response within {f}", .{timeout});
                return error.Timeout;
            },
        };
    }

    fn fetch(h: *Remote) Result {
        var uri = std.Uri.parse(h.url) catch {
            h.setProblem("not a URL: {s}", .{h.url});
            return error.InvalidUrl;
        };
        var conditions: [1]std.http.Header = undefined;
        const condition: []const std.http.Header = if (h.etag) |etag| c: {
            conditions[0] = .{ .name = "if-none-match", .value = etag };
            break :c &conditions;
        } else if (h.last_modified) |date| c: {
            conditions[0] = .{ .name = "if-modified-since", .value = date };
            break :c &conditions;
        } else &.{};
        // Redirects are followed here: in Zig 0.17.0 the client never sends
        // `privileged_headers`, and panics when http leads to https (docs/zig-issues.md,
        // issues 9 and 10).
        var headers_left = h.options.headers;
        var redirects_left = h.options.max_redirects;
        var location_buffer: [8 * 1024]u8 = undefined;
        var location_rest: []u8 = &location_buffer;
        var request: ?std.http.Client.Request = null;
        defer if (request) |*r| r.deinit();
        var response = while (true) {
            request = h.send(uri, headers_left, condition) catch |err| return h.failed(err);
            const response = request.?.receiveHead(&.{}) catch |err| return h.failed(err);
            // `iterateHeaders` would run past its end (docs/zig-issues.md, issue 12).
            if (!std.mem.endsWith(u8, response.head.bytes, "\r\n\r\n"))
                return h.failed(error.HttpHeadersInvalid);
            switch (response.head.status) {
                .moved_permanently,
                .found,
                .see_other,
                .temporary_redirect,
                .permanent_redirect,
                => {},
                else => break response,
            }
            if (redirects_left == 0) return h.failed(error.TooManyHttpRedirects);
            redirects_left -= 1;
            const location = response.head.location orelse
                return h.failed(error.HttpRedirectLocationMissing);
            if (location.len > location_rest.len)
                return h.failed(error.HttpRedirectLocationOversize);
            @memcpy(location_rest[0..location.len], location);
            const next = uri.resolveInPlace(location.len, &location_rest) catch
                return h.failed(error.HttpRedirectLocationInvalid);
            if (!sameServer(uri, next)) headers_left = &.{};
            uri = next;
            request.?.deinit();
            request = null;
        };
        const status = response.head.status;
        if (status == .not_modified) {
            // It has no body, which std would wait for (docs/zig-issues.md, issue 11).
            request.?.reader.state = .ready;
            return .not_modified;
        }
        if (status.class() != .success) {
            h.setProblem("HTTP {d} {s}", .{ @backingInt(status), status.phrase() orelse "" });
            return error.HttpStatus;
        }
        if (response.head.content_length) |length| if (length > h.options.max_size) {
            return h.tooLarge();
        };
        var document: Document = .{ .bytes = &.{} };
        errdefer document.deinit(h.gpa);
        if (response.head.content_type) |content_type| document.format = fromMime(content_type);
        var headers = response.head.iterateHeaders();
        while (headers.next()) |header| {
            const slot = if (std.ascii.eqlIgnoreCase(header.name, "etag"))
                &document.etag
            else if (std.ascii.eqlIgnoreCase(header.name, "last-modified"))
                &document.last_modified
            else
                continue;
            if (slot.* == null) slot.* = try h.gpa.dupe(u8, header.value);
        }
        var transfer_buffer: [64]u8 = undefined;
        const body = response.reader(&transfer_buffer);
        document.bytes = body.allocRemaining(h.gpa, .limited(h.options.max_size)) catch |err|
            return switch (err) {
                error.StreamTooLong => h.tooLarge(),
                error.OutOfMemory => error.OutOfMemory,
                error.ReadFailed => h.failed(response.bodyErr() orelse error.ReadFailed),
            };
        return .{ .document = document };
    }

    /// Sends one GET, without following redirects.
    fn send(
        h: *Remote,
        uri: std.Uri,
        headers: []const std.http.Header,
        condition: []const std.http.Header,
    ) !std.http.Client.Request {
        const extra = try std.mem.concat(h.gpa, std.http.Header, &.{
            headers, if (h.body != null) condition else &.{},
        });
        defer h.gpa.free(extra);
        var request = try h.client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = h.options.user_agent },
                .accept_encoding = .omit,
            },
            .extra_headers = extra,
        });
        errdefer request.deinit();
        try request.sendBodiless();
        request.extra_headers = &.{}; // sent
        return request;
    }

    fn failed(h: *Remote, err: anyerror) (Error || Allocator.Error || Io.Cancelable) {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) return error.Canceled;
        h.setProblem("{s}", .{@errorName(err)});
        return error.RequestFailed;
    }

    fn tooLarge(h: *Remote) Error {
        h.setProblem("larger than {d} bytes", .{h.options.max_size});
        return error.TooLarge;
    }
};

/// Whether a redirect from `a` to `b` stays on one server, which may then have the headers.
fn sameServer(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme) or a.port != b.port) return false;
    var a_buffer: [Io.net.HostName.max_len]u8 = undefined;
    var b_buffer: [Io.net.HostName.max_len]u8 = undefined;
    const from = (a.host orelse return false).toRaw(&a_buffer) catch return false;
    const to = (b.host orelse return false).toRaw(&b_buffer) catch return false;
    return std.ascii.eqlIgnoreCase(from, to);
}

/// The format a media type names: its subtype without `x-`, or what follows `+`
/// (`application/vnd.app+json`); parameters are ignored. Null for `text/plain` and others.
pub fn fromMime(media_type: []const u8) ?Format {
    const end = std.mem.indexOfScalar(u8, media_type, ';') orelse media_type.len;
    const essence = std.mem.trim(u8, media_type[0..end], " \t");
    const slash = std.mem.indexOfScalar(u8, essence, '/') orelse return null;
    var subtype = essence[slash + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, subtype, '+')) |plus| subtype = subtype[plus + 1 ..];
    if (std.ascii.startsWithIgnoreCase(subtype, "x-")) subtype = subtype[2..];
    return Format.fromName(subtype);
}

/// The URL's path, without query or fragment, for its extension.
fn urlPath(url: []const u8) []const u8 {
    return url[0 .. std.mem.indexOfAny(u8, url, "?#") orelse url.len];
}

test fromMime {
    const expect = std.testing.expectEqual;
    try expect(.json, fromMime("application/json; charset=utf-8"));
    try expect(.json, fromMime("application/vnd.app.config+json"));
    try expect(.toml, fromMime("application/toml"));
    try expect(.yaml, fromMime("application/x-yaml"));
    try expect(.yaml, fromMime("text/yaml"));
    try expect(null, fromMime("text/plain"));
    try expect(null, fromMime("nonsense"));
    try expect(.toml, Format.fromPath(urlPath("https://h.example/app.toml?v=2#top")));
}

/// A server on 127.0.0.1 that answers each request with `body`, with `etag` and
/// `last_modified` when set, and `304` to a request that names either; it counts requests
/// and those answered 304.
const TestServer = struct {
    listener: Io.net.Server,
    body: []const u8 = "port = 1\n",
    etag: ?[]const u8 = "\"1\"",
    last_modified: ?[]const u8 = null,
    content_type: []const u8 = "application/toml",
    status: std.http.Status = .ok,
    /// Waits this long before answering.
    delay: Io.Duration = .zero,
    requests: usize = 0,
    not_modified: usize = 0,

    fn serve(s: *TestServer, io: Io) void {
        while (true) {
            const stream = s.listener.accept(io) catch return;
            defer stream.close(io);
            var in_buffer: [4096]u8 = undefined;
            var out_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &in_buffer);
            var writer = stream.writer(io, &out_buffer);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            while (true) {
                var request = server.receiveHead() catch break;
                _ = @atomicRmw(usize, &s.requests, .Add, 1, .release);
                io.sleep(s.delay, .awake) catch return;
                var unchanged = false;
                var headers = request.iterateHeaders();
                while (headers.next()) |h| {
                    const validator = if (std.ascii.eqlIgnoreCase(h.name, "if-none-match"))
                        s.etag
                    else if (std.ascii.eqlIgnoreCase(h.name, "if-modified-since"))
                        s.last_modified
                    else
                        continue;
                    if (validator) |v| unchanged = unchanged or std.mem.eql(u8, v, h.value);
                }
                var extra_buffer: [3]std.http.Header = undefined;
                var extra: std.ArrayList(std.http.Header) = .initBuffer(&extra_buffer);
                extra.appendAssumeCapacity(.{ .name = "content-type", .value = s.content_type });
                if (s.etag) |v| extra.appendAssumeCapacity(.{ .name = "etag", .value = v });
                if (s.last_modified) |v| {
                    extra.appendAssumeCapacity(.{ .name = "last-modified", .value = v });
                }
                if (unchanged) s.not_modified += 1;
                request.respond(if (unchanged) "" else s.body, .{
                    .status = if (unchanged) .not_modified else s.status,
                    .extra_headers = extra.items,
                }) catch break;
            }
            // A task sees its cancel once: after a canceled read or write, `accept` would block
            // for good, and so would the test's `serving.cancel`.
            if (canceled(reader.err) or canceled(writer.err)) return;
        }
    }
};

fn canceled(err: anytype) bool {
    return if (err) |e| e == error.Canceled else false;
}

fn testUrl(buffer: []u8, server: *TestServer, path: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "http://{f}{s}", .{ server.listener.socket.address, path });
}

test "a document from a URL, re-checked with its ETag, through a watch" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var server: TestServer = .{
        .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}),
    };
    defer server.listener.deinit(io);
    var serving = try io.concurrent(TestServer.serve, .{ &server, io });
    defer serving.cancel(io);

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var url_buffer: [64]u8 = undefined;
    // No extension: the format comes from Content-Type.
    var remote: Remote = .init(gpa, &client, try testUrl(&url_buffer, &server, "/config"), .{});
    defer remote.deinit();
    var config: Config = .init(gpa);
    defer config.deinit();
    try config.loadFrom(io, remote.source(), null);
    try std.testing.expectEqual(1, try config.getInt(i64, "port"));

    const Settings = struct { port: u16 = 0 };
    var watch: @import("watch.zig").Watch(Settings) = .init(gpa, &config, .{});
    defer watch.deinit();
    try std.testing.expectEqual(1, (try watch.poll(io)).?.value.value.port);
    // Unchanged: one conditional request, answered 304.
    try std.testing.expectEqual(null, try watch.poll(io));
    try std.testing.expectEqual(1, server.not_modified);

    server.body = "port = 2\n";
    server.etag = "\"2\"";
    const update = (try watch.poll(io)).?.value;
    try std.testing.expectEqual(2, update.value.port);
    // The check fetched the new document, and the reload used it without asking again.
    try std.testing.expectEqual(3, server.requests);

    // The server fails: reported once, with its status, and the last value stays.
    server.status = .service_unavailable;
    server.etag = null;
    const failed = (try watch.poll(io)).?.failed;
    try std.testing.expectEqual(error.SourceFailed, failed.err);
    const message = "HttpStatus: HTTP 503 Service Unavailable";
    try std.testing.expectEqualStrings(message, failed.diag.message);
    try std.testing.expectEqual(2, failed.last.?.port);
    try std.testing.expectEqual(null, try watch.poll(io));
    try std.testing.expectEqual(2, try config.getInt(i64, "port"));

    // Back, with only a date to check against: a check, a full document, no change; then
    // `If-Modified-Since` and a 304.
    server.status = .ok;
    server.last_modified = "Tue, 01 Dec 2026 00:00:00 GMT";
    const back = (try watch.poll(io)).?.value;
    try std.testing.expectEqual(2, back.value.port);
    try std.testing.expectEqual(0, back.changes.len);
    try std.testing.expectEqual(null, try watch.poll(io));
    try std.testing.expectEqual(2, server.not_modified);

    // Neither: each check is a whole document, compared by its bytes.
    server.last_modified = null;
    try std.testing.expectEqual(null, try watch.poll(io));
    const requests = server.requests;
    try std.testing.expectEqual(null, try watch.poll(io));
    try std.testing.expectEqual(requests + 1, server.requests);
    try std.testing.expectEqual(2, server.not_modified);
    server.body = "port = 5\n";
    try std.testing.expectEqual(5, (try watch.poll(io)).?.value.value.port);
}

test "a watch over a URL holds steady memory, whether it changes or is down" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    var server: TestServer = .{
        .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}),
        .etag = null,
    };
    defer server.listener.deinit(io);
    var serving = try io.concurrent(TestServer.serve, .{ &server, io });
    defer serving.cancel(io);
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const gpa = counting.allocator();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = try testUrl(&url_buffer, &server, "/config");
    var remote: Remote = .init(gpa, &client, url, .{ .timeout = null });
    defer remote.deinit();
    var config: Config = .init(gpa);
    defer config.deinit();
    try config.loadFrom(io, remote.source(), null);
    const Settings = struct { port: u16 = 0 };
    var watch: @import("watch.zig").Watch(Settings) = .init(gpa, &config, .{});
    defer watch.deinit();
    var peak: usize = 0;
    var updates: usize = 0;
    for (0..300) |i| {
        server.status = if (i % 5 < 2) .service_unavailable else .ok;
        server.body = if (i % 2 == 0) "port = 1\n" else "port = 2222 # a longer one\n";
        if (try watch.poll(io) != null) updates += 1;
        const live = counting.allocated_bytes - counting.freed_bytes;
        // Arenas keep blocks of varying sizes, so the bound has a little room.
        if (i < 100) peak = @max(peak, live) else try std.testing.expect(live <= peak + 4096);
    }
    try std.testing.expect(updates > 150);
}

test "a watch canceled during a request returns without reporting a failure" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var server: TestServer = .{
        .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}),
    };
    defer server.listener.deinit(io);
    var serving = try io.concurrent(TestServer.serve, .{ &server, io });
    defer serving.cancel(io);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var url_buffer: [64]u8 = undefined;
    var remote: Remote = .init(gpa, &client, try testUrl(&url_buffer, &server, "/config"), .{
        .timeout = .fromSeconds(30),
    });
    defer remote.deinit();
    var config: Config = .init(gpa);
    defer config.deinit();
    try config.loadFrom(io, remote.source(), null);
    const Settings = struct { port: u16 = 0 };
    const W = @import("watch.zig").Watch(Settings);
    var watch: W = .init(gpa, &config, .{});
    defer watch.deinit();
    const Sink = struct {
        updates: *usize,
        failures: *usize,
        pub fn send(sink: @This(), update: W.Update) !void {
            sink.updates.* += 1;
            if (update == .failed) sink.failures.* += 1;
        }
    };
    var updates: usize = 0;
    var failures: usize = 0;
    server.delay = .fromMilliseconds(400);
    const sink: Sink = .{ .updates = &updates, .failures = &failures };
    const Run = struct {
        fn run(w: *W, run_io: Io, s: Sink) anyerror!void {
            return w.run(run_io, .fromMilliseconds(1), s);
        }
    };
    var running = try io.concurrent(Run.run, .{ &watch, io, sink });
    // The first value, then a check the server holds on to.
    while (@atomicLoad(usize, &server.requests, .acquire) < 2) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try io.sleep(.fromMilliseconds(50), .awake);
    try running.cancel(io);
    try std.testing.expectEqual(1, updates);
    try std.testing.expectEqual(0, failures);
}

test "a document too large, too slow, or of no known format fails clearly" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var server: TestServer = .{
        .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}),
        .content_type = "text/plain",
    };
    defer server.listener.deinit(io);
    var serving = try io.concurrent(TestServer.serve, .{ &server, io });
    defer serving.cancel(io);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var config: Config = .init(gpa);
    defer config.deinit();
    var url_buffer: [64]u8 = undefined;
    var diag: Diagnostic = .{};

    var unknown: Remote = .init(gpa, &client, try testUrl(&url_buffer, &server, "/config"), .{});
    defer unknown.deinit();
    try std.testing.expectError(error.SourceFailed, config.loadFrom(io, unknown.source(), &diag));
    try std.testing.expect(std.mem.startsWith(u8, diag.message, "UnknownFormat: no format"));

    // text/plain, so the URL's extension names the format.
    const named_url = try testUrl(&url_buffer, &server, "/app.toml?v=1");
    var named: Remote = .init(gpa, &client, named_url, .{});
    defer named.deinit();
    try config.loadFrom(io, named.source(), null);
    try std.testing.expectEqual(1, try config.getInt(i64, "port"));

    var small: Remote = .init(gpa, &client, named.url, .{ .max_size = 4 });
    defer small.deinit();
    try std.testing.expectError(error.SourceFailed, config.loadFrom(io, small.source(), &diag));
    try std.testing.expectEqualStrings("TooLarge: larger than 4 bytes", diag.message);

    server.delay = .fromMilliseconds(500);
    var slow: Remote = .init(gpa, &client, named.url, .{ .timeout = .fromMilliseconds(50) });
    defer slow.deinit();
    try std.testing.expectError(error.SourceFailed, config.loadFrom(io, slow.source(), &diag));
    try std.testing.expectEqualStrings("Timeout: no response within 50ms", diag.message);
}

test "a redirect from http to https is followed: a failure here, not a panic" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const Server = struct {
        /// Redirects to itself over https, then hangs up on the TLS handshake.
        fn run(i: Io, l: *Io.net.Server) !void {
            for (0..2) |n| {
                const stream = try l.accept(i);
                defer stream.close(i);
                var buffer: [1024]u8 = undefined;
                var reader = stream.reader(i, &buffer);
                if (n == 1) return reader.interface.fill(1);
                while (reader.interface.takeDelimiterInclusive('\n')) |line| {
                    if (line.len <= 2) break;
                } else |err| return err;
                var writer = stream.writer(i, &.{});
                try writer.interface.print("HTTP/1.1 301 Moved Permanently\r\nLocation: " ++
                    "https://{f}/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{
                    l.socket.address,
                });
            }
        }
    };
    var serving = try io.concurrent(Server.run, .{ io, &listener });
    defer serving.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var url: [64]u8 = undefined;
    const plain = try std.fmt.bufPrint(&url, "http://{f}/a.toml", .{listener.socket.address});
    var remote: Remote = .init(std.testing.allocator, &client, plain, .{});
    defer remote.deinit();
    try std.testing.expectError(error.RequestFailed, remote.fetch());
}

test "headers go to the server they are for, and not to another a redirect leads to" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    const Server = struct {
        listener: Io.net.Server,
        answers: []const []const u8,
        seen_buffer: [2048]u8 = undefined,
        seen: usize = 0,

        fn run(s: *@This(), i: Io) !void {
            for (s.answers) |answer| {
                const stream = try s.listener.accept(i);
                defer stream.close(i);
                var buffer: [1024]u8 = undefined;
                var reader = stream.reader(i, &buffer);
                while (reader.interface.takeDelimiterInclusive('\n')) |line| {
                    @memcpy(s.seen_buffer[s.seen..][0..line.len], line);
                    s.seen += line.len;
                    if (line.len <= 2) break;
                } else |err| return err;
                var writer = stream.writer(i, &.{});
                try writer.interface.writeAll(answer);
            }
        }
    };
    const any = try Io.net.IpAddress.parse("127.0.0.1", 0);
    const document = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\na = 1\n";
    var other: Server = .{ .listener = try any.listen(io, .{}), .answers = &.{document} };
    defer other.listener.deinit(io);
    var elsewhere: [128]u8 = undefined;
    var first: Server = .{ .listener = try any.listen(io, .{}), .answers = &.{
        "HTTP/1.1 302 Found\r\nLocation: /b.toml\r\nConnection: close\r\n\r\n",
        try std.fmt.bufPrint(&elsewhere, "HTTP/1.1 302 Found\r\nLocation: http://{f}/c.toml\r\n" ++
            "Connection: close\r\n\r\n", .{other.listener.socket.address}),
    } };
    defer first.listener.deinit(io);
    var serving_first = try io.concurrent(Server.run, .{ &first, io });
    defer serving_first.cancel(io) catch {};
    var serving_other = try io.concurrent(Server.run, .{ &other, io });
    defer serving_other.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var url: [64]u8 = undefined;
    const from = try std.fmt.bufPrint(&url, "http://{f}/a.toml", .{first.listener.socket.address});
    var remote: Remote = .init(std.testing.allocator, &client, from, .{
        .headers = &.{.{ .name = "authorization", .value = "Bearer t0ken" }},
    });
    defer remote.deinit();
    var response = try remote.fetch();
    defer response.document.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("a = 1\n", response.document.bytes);
    const seen = first.seen_buffer[0..first.seen];
    try std.testing.expectEqual(2, std.mem.count(u8, seen, "authorization: Bearer t0ken\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, seen, "GET /b.toml ") != null);
    try std.testing.expect(std.mem.startsWith(u8, &other.seen_buffer, "GET /c.toml "));
    const redirected = other.seen_buffer[0..other.seen];
    try std.testing.expectEqual(null, std.mem.indexOf(u8, redirected, "t0ken"));
}

/// Answers one request 304 without a `Content-Length`, as Go, Python, and GitHub do, and
/// keeps the connection open for five seconds.
fn answerNotModified(
    io: Io,
    listener: *Io.net.Server,
    gave_up: *std.atomic.Value(bool),
) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in: [1024]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &.{});
    while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
    try writer.interface.writeAll("HTTP/1.1 304 Not Modified\r\nETag: \"1\"\r\n\r\n");
    try io.sleep(.fromSeconds(5), .awake);
    gave_up.store(true, .release);
}

test "a head that ends in no empty line is no answer" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    var serving = try io.concurrent(struct {
        fn answer(server: *Io.net.Server, io_: Io) anyerror!void {
            const stream = try server.accept(io_);
            defer stream.close(io_);
            var buffer: [4096]u8 = undefined;
            var reader = stream.reader(io_, &buffer);
            while (try reader.interface.takeDelimiter('\n')) |line| if (line.len < 2) break;
            var writer = stream.writer(io_, &.{});
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\n\r\n");
        }
    }.answer, .{ &listener, io });
    defer serving.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://{f}/", .{listener.socket.address});
    var remote: Remote = .init(gpa, &client, url, .{});
    defer remote.deinit();
    try std.testing.expectError(error.RequestFailed, remote.fetch());
}

test "a 304 without a length does not wait for the server to hang up" {
    if (comptime builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    var gave_up: std.atomic.Value(bool) = .init(false);
    var serving = try io.concurrent(answerNotModified, .{ io, &listener, &gave_up });
    defer serving.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://{f}/", .{listener.socket.address});
    var remote: Remote = .init(gpa, &client, url, .{});
    defer remote.deinit();
    try std.testing.expectEqual(.not_modified, std.meta.activeTag(try remote.fetch()));
    try std.testing.expect(!gave_up.load(.acquire));
}
