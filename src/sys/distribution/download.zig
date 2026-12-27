//! Downloading a URL to a file: written to `<path>.part` and renamed into place only once
//! whole (and its SHA-256 checked, when given), resumed with `Range` after a dropped
//! connection or an earlier run, retried with backoff on network errors and 5xx answers
//! (after the `Retry-After` such an answer gives, up to a minute).
//!
//! ```zig
//! var client: std.http.Client = .{ .allocator = gpa, .io = io };
//! defer client.deinit();
//! _ = try sys.download(&client, url, dir, "termancy.tar.gz", .{
//!     .sha256 = digest,
//!     .timeout = .fromSeconds(600),
//!     .progress = .{ .context = &bar, .report = Bar.report },
//! });
//! ```
//!
//! A partial file is resumed only when its server named it with a strong `ETag` or a
//! `Last-Modified`, kept beside it in `<path>.part.meta`: the request carries `If-Range`,
//! so a file that changed since comes whole, from the start. `open` and `receive` are the
//! request itself, which `update.HttpTransport` and `remote.HttpFetcher` share.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const http = std.http;
const retry = @import("../system/retry.zig");

/// How a request is made.
pub const Request = struct {
    max_redirects: u16 = 5,
    user_agent: []const u8 = "termancy",
    /// Refuse `http://`, before the request and after each redirect. Only tests against a
    /// local server turn it off.
    https_only: bool = true,
};

/// Why a request could not be made or answered.
pub const RequestError = error{
    /// Not a URL, or not `https://` when `https_only` (a redirect to `http://` too).
    InvalidUrl,
    /// Connection, TLS, or protocol.
    FetchFailed,
    OutOfMemory,
    Canceled,
};

/// Sends a GET of `url` without a body. The caller deinitializes the request.
pub fn open(
    client: *http.Client,
    url: []const u8,
    how: Request,
    extra_headers: []const http.Header,
) RequestError!http.Client.Request {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (how.https_only and !isHttps(uri)) return error.InvalidUrl;
    if (!isHttps(uri)) try loadCertificates(client);
    var request = client.request(.GET, uri, .{
        .redirect_behavior = .init(how.max_redirects),
        .headers = .{
            .user_agent = .{ .override = how.user_agent },
            // Ranges and checksums are of the bytes as published.
            .accept_encoding = .omit,
        },
        .extra_headers = extra_headers,
    }) catch |err| return failure(err);
    errdefer request.deinit();
    request.sendBodiless() catch |err| return failure(err);
    return request;
}

/// Loads the root certificates, which `request` does for an https URL only: in Zig 0.17.0 a
/// client that has none panics when it is redirected from http to https (docs/zig-issues.md,
/// issue 9). Without certificates on the system that redirect fails, and nothing else.
fn loadCertificates(client: *http.Client) (Allocator.Error || Io.Cancelable)!void {
    if (http.Client.disable_tls) return;
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    const now = Io.Clock.real.now(io);
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {},
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

/// The response's head, after following redirects (none to `http://` when `https_only`).
pub fn receive(
    request: *http.Client.Request,
    redirect_buffer: []u8,
    how: Request,
) RequestError!http.Client.Response {
    const response = request.receiveHead(redirect_buffer) catch |err| return switch (err) {
        error.ReadFailed => readFailure(request),
        else => failure(err),
    };
    // `iterateHeaders` would run past its end (docs/zig-issues.md, issue 12).
    if (!std.mem.endsWith(u8, response.head.bytes, "\r\n\r\n")) return error.FetchFailed;
    // It has no body, which std would wait for (docs/zig-issues.md, issue 11).
    if (response.head.status == .not_modified) request.reader.state = .ready;
    // std follows a redirect to plain http too: such a body is never read.
    if (how.https_only and !isHttps(request.uri)) return error.InvalidUrl;
    return response;
}

/// Why reading a body failed: the read error under the connection, canceled included.
/// A body that failed to decode (a chunk cut short) leaves none there: `FetchFailed`.
pub fn readFailure(request: *const http.Client.Request) RequestError {
    const connection = request.connection orelse return error.FetchFailed;
    // Not `getReadError`, which asserts that there is one.
    return failure(connection.stream_reader.err orelse return error.FetchFailed);
}

fn isHttps(uri: std.Uri) bool {
    return std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

fn failure(err: anyerror) RequestError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName => {
            return error.InvalidUrl;
        },
        else => error.FetchFailed,
    };
}

/// Calls `function`, which returns an error union, with `args`, racing a sleep of
/// `duration`: its result, or `error.Timeout` when the sleep ends first (the call is then
/// canceled, and a value it returned anyway handed to `discard` with `context`). Needs an
/// `Io` with concurrency.
pub fn withTimeout(
    io: Io,
    duration: Io.Duration,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
    context: anytype,
    comptime discard: fn (@TypeOf(context), Payload(function)) void,
) (TimeoutError || ErrorOf(function))!Payload(function) {
    return within(io, Io.sleep, .{ io, duration, .awake }, function, args, context, discard);
}

/// `withTimeout` with an end of its own: when `expire`, given `expire_args`, returns.
pub fn within(
    io: Io,
    comptime expire: anytype,
    expire_args: std.meta.ArgsTuple(@TypeOf(expire)),
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
    context: anytype,
    comptime discard: fn (@TypeOf(context), Payload(function)) void,
) (TimeoutError || ErrorOf(function))!Payload(function) {
    const Race = union(enum) { done: Return(function), expired: Io.Cancelable!void };
    var slots: [2]Race = undefined;
    var select: Io.Select(Race) = .init(io, &slots);
    defer while (select.cancel()) |left| switch (left) {
        .done => |result| if (result) |value| discard(context, value) else |_| {},
        .expired => {},
    };
    try select.concurrent(.done, function, args);
    // Not `async`: when many tasks run, that sleeps right here, and only then looks for a result.
    try select.concurrent(.expired, expire, expire_args);
    return switch (try select.await()) {
        .done => |result| result,
        .expired => error.Timeout,
    };
}

pub const TimeoutError = error{ Timeout, ConcurrencyUnavailable, Canceled };

fn Return(function: anytype) type {
    return @typeInfo(@TypeOf(function)).@"fn".return_type.?;
}

fn Payload(function: anytype) type {
    return @typeInfo(Return(function)).error_union.payload;
}

fn ErrorOf(function: anytype) type {
    return @typeInfo(Return(function)).error_union.error_set;
}

/// Told how far a download is: `done` bytes of `total` (null until known, or when the
/// server does not say). `done` starts again from 0 when a download restarts.
pub const Progress = struct {
    context: ?*anyopaque = null,
    report: *const fn (context: ?*anyopaque, done: u64, total: ?u64) void,
};

pub const Options = struct {
    /// The file's SHA-256; a download that does not match it is deleted.
    sha256: ?[Sha256.digest_length]u8 = null,
    progress: ?Progress = null,
    /// Continue a `.part` file an earlier attempt or run left, when its validator allows.
    @"resume": bool = true,
    /// Attempts after the first, for network errors, timeouts, and 5xx answers.
    retries: u8 = 3,
    /// The wait before the first retry, doubled before each one after it. A 5xx answer's
    /// `Retry-After` lengthens it, up to a minute.
    backoff: Io.Duration = .fromMilliseconds(500),
    /// Each attempt, connection to last byte. Needs an `Io` with concurrency; without it,
    /// attempts fail with `FetchFailed`.
    timeout: ?Io.Duration = null,
    /// The largest file accepted, in bytes.
    max_size: u64 = 1 << 30,
    request: Request = .{},
};

pub const Error = RequestError || error{
    /// The server answered 404 Not Found.
    NotFound,
    /// The server answered another status outside 2xx (after the retries, for 5xx).
    HttpStatus,
    /// Larger than `max_size`.
    TooLarge,
    /// An attempt took longer than `timeout` (after the retries).
    Timeout,
    /// The file's SHA-256 differs from `sha256`; nothing is kept.
    ChecksumMismatch,
    /// The `.part` file or the destination could not be written.
    WriteFailed,
};

/// What a download did.
pub const Result = struct {
    size: u64,
    /// Bytes a `.part` file already held, which were not fetched again.
    resumed: u64 = 0,
    /// Requests made, retries included.
    attempts: u32 = 1,
};

/// Downloads `url` to `sub_path` in `dir`, which is replaced only once the whole file is
/// there and matches `options.sha256`. Canceled through the client's `Io`.
pub fn download(
    client: *http.Client,
    url: []const u8,
    dir: Io.Dir,
    sub_path: []const u8,
    options: Options,
) Error!Result {
    const io = client.io;
    var names: Names = try .of(sub_path);
    var result: Result = .{ .size = 0, .attempts = 0 };
    var backoff: retry.Backoff = .init(io, .{
        .attempts = @as(u32, options.retries) + 1,
        .delay = options.backoff,
        .max_delay = .max,
        .jitter = false,
        .retryable = isTransient,
    });
    while (true) {
        result.attempts += 1;
        var server_delay: ?Io.Duration = null;
        const attempt = if (options.timeout) |t|
            withTimeout(io, t, attemptOnce, .{
                client, url, dir, &names, options, &server_delay,
            }, {}, ignore)
        else
            attemptOnce(client, url, dir, &names, options, &server_delay);
        const got = attempt catch |err| {
            if (try backoff.again(io, err, server_delay)) continue;
            return switch (err) {
                error.ConcurrencyUnavailable => error.FetchFailed,
                error.ServerError => error.HttpStatus,
                else => |e| e,
            };
        };
        result.size = got.size;
        result.resumed = got.resumed;
        break;
    }
    try finish(io, dir, &names, sub_path, options);
    return result;
}

fn isTransient(err: anyerror) bool {
    return switch (err) {
        error.FetchFailed, error.Timeout, error.ServerError => true,
        else => false,
    };
}

fn ignore(_: void, _: Got) void {}

/// The `.part` file, verified, renamed into place.
fn finish(io: Io, dir: Io.Dir, names: *Names, sub_path: []const u8, options: Options) Error!void {
    if (options.sha256) |expected| {
        const actual = hashFile(io, dir, names.part()) catch return error.WriteFailed;
        if (!std.mem.eql(u8, &actual, &expected)) {
            discardPart(io, dir, names);
            return error.ChecksumMismatch;
        }
    }
    dir.rename(names.part(), dir, sub_path, io) catch return error.WriteFailed;
    dir.deleteFile(io, names.meta()) catch {};
}

fn discardPart(io: Io, dir: Io.Dir, names: *Names) void {
    dir.deleteFile(io, names.part()) catch {};
    dir.deleteFile(io, names.meta()) catch {};
}

fn hashFile(io: Io, dir: Io.Dir, sub_path: []const u8) ![Sha256.digest_length]u8 {
    const file = try dir.openFile(io, sub_path, .{});
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var hash: Sha256 = .init(.{});
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err.?,
        };
        hash.update(chunk);
        reader.interface.toss(chunk.len);
    }
    return hash.finalResult();
}

/// `<sub_path>.part` and `<sub_path>.part.meta`.
const Names = struct {
    buffer: [Io.Dir.max_path_bytes]u8,
    len: usize,

    fn of(sub_path: []const u8) error{InvalidUrl}!Names {
        var n: Names = .{ .buffer = undefined, .len = sub_path.len };
        // The destination is the caller's, not the server's: a path too long is a usage
        // error, reported like a bad URL rather than with an error of its own.
        if (sub_path.len + ".part.meta".len > n.buffer.len) return error.InvalidUrl;
        @memcpy(n.buffer[0..sub_path.len], sub_path);
        @memcpy(n.buffer[sub_path.len..][0..".part.meta".len], ".part.meta");
        return n;
    }

    fn part(n: *Names) []const u8 {
        return n.buffer[0 .. n.len + ".part".len];
    }

    fn meta(n: *Names) []const u8 {
        return n.buffer[0 .. n.len + ".part.meta".len];
    }
};

const AttemptError = Error || error{
    /// A 5xx answer, retried.
    ServerError,
};

const Got = struct { size: u64, resumed: u64 };

/// The validator kept beside a `.part` file: an `ETag` or a `Last-Modified`.
const max_validator = 256;

/// One request: continues the `.part` file when it can, else writes it from the start.
/// `server_delay` is set to what a 5xx answer's `Retry-After` asks for.
fn attemptOnce(
    client: *http.Client,
    url: []const u8,
    dir: Io.Dir,
    names: *Names,
    options: Options,
    server_delay: *?Io.Duration,
) AttemptError!Got {
    const io = client.io;
    var validator_buffer: [max_validator]u8 = undefined;
    const validator = if (options.@"resume")
        readValidator(io, dir, names, &validator_buffer)
    else
        null;
    const have: u64 = if (validator != null) partSize(io, dir, names) else 0;
    var range_buffer: [32]u8 = undefined;
    const ranged = [_]http.Header{
        .{ .name = "range", .value = std.fmt.bufPrint(&range_buffer, "bytes={d}-", .{have}) catch
            unreachable },
        .{ .name = "if-range", .value = validator orelse "" },
    };
    const headers: []const http.Header = if (have > 0) &ranged else &.{};
    var request = try open(client, url, options.request, headers);
    defer request.deinit();
    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = try receive(&request, &redirect_buffer, options.request);
    var offset: u64 = 0;
    switch (response.head.status) {
        .partial_content => {
            if (have == 0 or rangeStart(response.head) != have) return error.FetchFailed;
            offset = have;
        },
        // The file changed (If-Range), or the part was already whole: start again.
        .range_not_satisfiable => {
            discardPart(io, dir, names);
            return error.FetchFailed;
        },
        .not_found => return error.NotFound,
        else => |status| switch (status.class()) {
            .success => {},
            .server_error => {
                if (header(response.head, "retry-after")) |value| {
                    server_delay.* = retry.retryAfter(value, .now(io, .real));
                }
                return error.ServerError;
            },
            else => return error.HttpStatus,
        },
    }
    const rest = response.head.content_length;
    const total: ?u64 = if (rest) |r| offset + r else null;
    if (total) |t| if (t > options.max_size) {
        discardPart(io, dir, names);
        return error.TooLarge;
    };
    if (offset == 0) try keepValidator(io, dir, names, response.head);

    const file = (if (offset == 0)
        dir.createFile(io, names.part(), .{})
    else
        dir.openFile(io, names.part(), .{ .mode = .write_only })) catch return error.WriteFailed;
    defer file.close(io);
    var write_buffer: [16 * 1024]u8 = undefined;
    var writer = file.writer(io, &write_buffer);
    writer.seekTo(offset) catch return error.WriteFailed;
    var transfer_buffer: [64]u8 = undefined;
    const body = response.reader(&transfer_buffer);
    var done = offset;
    if (options.progress) |p| p.report(p.context, done, total);
    while (true) {
        const left = options.max_size - done;
        const n = body.stream(&writer.interface, .limited64(left + 1)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                // Keep what arrived for the next attempt.
                writer.interface.flush() catch {};
                return readFailure(&request);
            },
            error.WriteFailed => return error.WriteFailed,
        };
        done += n;
        if (done > options.max_size) {
            writer.interface.flush() catch {};
            discardPart(io, dir, names);
            return error.TooLarge;
        }
        if (options.progress) |p| p.report(p.context, done, total);
    }
    writer.interface.flush() catch return error.WriteFailed;
    if (total) |t| if (done != t) return error.FetchFailed;
    return .{ .size = done, .resumed = offset };
}

/// The value of the response's header `name`, the last when it is repeated.
pub fn header(head: http.Client.Response.Head, name: []const u8) ?[]const u8 {
    var value: ?[]const u8 = null;
    var headers = head.iterateHeaders();
    while (headers.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) value = h.value;
    }
    return value;
}

/// The validator saved for the `.part` file, when both exist.
fn readValidator(io: Io, dir: Io.Dir, names: *Names, buffer: []u8) ?[]const u8 {
    const text = dir.readFile(io, names.meta(), buffer) catch return null;
    const line = std.mem.trimEnd(u8, text, "\r\n");
    if (line.len == 0) return null;
    _ = dir.statFile(io, names.part(), .{}) catch return null;
    return line;
}

fn partSize(io: Io, dir: Io.Dir, names: *Names) u64 {
    const stat = dir.statFile(io, names.part(), .{}) catch return 0;
    return stat.size;
}

/// Saves the response's strong `ETag`, else its `Last-Modified`, for a later `If-Range`;
/// with neither, a partial file cannot be resumed.
fn keepValidator(io: Io, dir: Io.Dir, names: *Names, head: http.Client.Response.Head) Error!void {
    var etag = header(head, "etag");
    const modified = header(head, "last-modified");
    // A weak ETag may not be used in If-Range (RFC 9110, 13.1.5).
    if (etag) |e| if (std.mem.startsWith(u8, e, "W/")) {
        etag = null;
    };
    const validator = etag orelse modified orelse {
        dir.deleteFile(io, names.meta()) catch {};
        return;
    };
    if (validator.len > max_validator or std.mem.indexOfAny(u8, validator, "\r\n") != null) {
        dir.deleteFile(io, names.meta()) catch {};
        return;
    }
    dir.writeFile(io, .{ .sub_path = names.meta(), .data = validator }) catch
        return error.WriteFailed;
}

/// The first byte a 206's `Content-Range: bytes <start>-<end>/<size>` covers.
fn rangeStart(head: http.Client.Response.Head) ?u64 {
    var headers = head.iterateHeaders();
    while (headers.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "content-range")) continue;
        const rest = std.mem.trim(u8, h.value, " ");
        if (!std.mem.startsWith(u8, rest, "bytes ")) return null;
        const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
        return std.fmt.parseInt(u64, rest["bytes ".len..dash], 10) catch null;
    }
    return null;
}

const testing = std.testing;

/// What `TestServer` answers.
const Script = struct {
    body: []const u8 = "0123456789abcdefghij",
    etag: ?[]const u8 = "\"v1\"",
    /// Answered 503 before the first success.
    failures: u32 = 0,
    /// The `Retry-After` of those.
    retry_after: ?[]const u8 = null,
    /// The first full answer stops after this many bytes and closes the connection.
    drop_after: ?usize = null,
    /// `drop_after` with a chunked body rather than a `Content-Length`.
    chunked: bool = false,
    /// Waits this long before answering.
    delay: Io.Duration = .zero,
    /// Instead of an answer.
    raw: ?[]const u8 = null,
};

/// A server on 127.0.0.1 that follows a `Script`, honoring `Range` with `If-Range`.
const TestServer = struct {
    listener: Io.net.Server,
    script: Script,
    requests: u32 = 0,
    /// The `Range` header of the last request, if any.
    last_range: [32]u8 = undefined,
    last_range_len: usize = 0,

    fn start(script: Script) !TestServer {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .listener = try address.listen(testing.io, .{}), .script = script };
    }

    fn url(s: *TestServer, buffer: []u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "http://{f}/file", .{s.listener.socket.address});
    }

    fn serve(s: *TestServer, io: Io) void {
        while (true) {
            const stream = s.listener.accept(io) catch return;
            defer stream.close(io);
            var in_buffer: [4096]u8 = undefined;
            var out_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &in_buffer);
            var writer = stream.writer(io, &out_buffer);
            var server: http.Server = .init(&reader.interface, &writer.interface);
            s.answer(io, &server) catch |err| {
                // A task sees its cancel once, often as a failed read: after it, `accept`
                // would block for good, and so would the test's cancel.
                if (err == error.Canceled) return;
                if (canceled(reader.err) or canceled(writer.err)) return;
            };
        }
    }

    fn canceled(err: anytype) bool {
        return if (err) |e| e == error.Canceled else false;
    }

    fn answer(s: *TestServer, io: Io, server: *http.Server) !void {
        var request = try server.receiveHead();
        s.requests += 1;
        try io.sleep(s.script.delay, .awake);
        if (s.script.raw) |bytes| {
            try server.out.writeAll(bytes);
            return server.out.flush();
        }
        if (s.requests <= s.script.failures) {
            const after: [1]http.Header = .{.{
                .name = "retry-after",
                .value = s.script.retry_after orelse "",
            }};
            const busy: http.Server.Request.RespondOptions = .{
                .status = .service_unavailable,
                .extra_headers = if (s.script.retry_after != null) &after else &.{},
                .keep_alive = false,
            };
            return request.respond("busy", busy);
        }
        var range: ?u64 = null;
        var if_range: ?[]const u8 = null;
        s.last_range_len = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "range")) {
                @memcpy(s.last_range[0..h.value.len], h.value);
                s.last_range_len = h.value.len;
                const from = h.value["bytes=".len .. h.value.len - 1];
                range = try std.fmt.parseInt(u64, from, 10);
            }
            if (std.ascii.eqlIgnoreCase(h.name, "if-range")) if_range = h.value;
        }
        const body = s.script.body;
        var etag_header: [1]http.Header = .{.{ .name = "etag", .value = s.script.etag orelse "" }};
        const etag: []const http.Header = if (s.script.etag != null) &etag_header else &.{};
        const matches = if (if_range) |v| s.script.etag != null and
            std.mem.eql(u8, v, s.script.etag.?) else true;
        if (range) |from| if (matches) {
            var content_range: [64]u8 = undefined;
            const value = try std.fmt.bufPrint(&content_range, "bytes {d}-{d}/{d}", .{
                from, body.len - 1, body.len,
            });
            const extra = [_]http.Header{
                etag_header[0],
                .{ .name = "content-range", .value = value },
            };
            return request.respond(body[from..], .{
                .status = .partial_content,
                .extra_headers = &extra,
                .keep_alive = false,
            });
        };
        if (s.script.drop_after) |n| {
            s.script.drop_after = null;
            var body_buffer: [64]u8 = undefined;
            var w = try request.respondStreaming(&body_buffer, .{
                .content_length = if (s.script.chunked) null else body.len,
                .respond_options = .{ .extra_headers = etag, .keep_alive = false },
            });
            try w.writer.writeAll(body[0..n]);
            try w.writer.flush();
            try server.out.flush();
            return; // closed mid-body
        }
        try request.respond(body, .{ .extra_headers = etag, .keep_alive = false });
    }
};

/// A client, a server following `script`, and a directory to download into.
const Fixture = struct {
    server: TestServer,
    client: http.Client,
    tmp: testing.TmpDir,
    url_buffer: [64]u8 = undefined,

    fn deinit(f: *Fixture) void {
        f.client.deinit();
        f.server.listener.deinit(testing.io);
        f.tmp.cleanup();
    }

    fn get(f: *Fixture, options: Options) Error!Result {
        var o = options;
        o.request.https_only = false;
        o.backoff = .fromMilliseconds(1);
        const url = f.server.url(&f.url_buffer) catch unreachable;
        return download(&f.client, url, f.tmp.dir, "out", o);
    }

    fn expectOut(f: *Fixture, expected: []const u8) !void {
        var buffer: [64]u8 = undefined;
        const got = try f.tmp.dir.readFile(testing.io, "out", &buffer);
        try testing.expectEqualStrings(expected, got);
    }

    fn expectNoPart(f: *Fixture) !void {
        for ([_][]const u8{ "out.part", "out.part.meta" }) |name| {
            try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, name, .{}));
        }
    }
};

/// Starts a fixture and its server; `serving` must be canceled before `deinit`.
fn fixture(f: *Fixture, script: Script) !Io.Future(void) {
    f.* = .{
        .server = try .start(script),
        .client = .{ .allocator = testing.allocator, .io = testing.io },
        .tmp = testing.tmpDir(.{}),
    };
    return testing.io.concurrent(TestServer.serve, .{ &f.server, testing.io });
}

fn digestOf(bytes: []const u8) [Sha256.digest_length]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

test "a download lands whole, checked, with progress, and leaves no part behind" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{});
    defer f.deinit();
    defer serving.cancel(testing.io);
    const Seen = struct {
        last: u64 = 0,
        total: ?u64 = null,
        fn report(context: ?*anyopaque, done: u64, total: ?u64) void {
            const s: *@This() = @ptrCast(@alignCast(context.?));
            s.last = done;
            s.total = total;
        }
    };
    var seen: Seen = .{};
    const result = try f.get(.{
        .sha256 = digestOf("0123456789abcdefghij"),
        .progress = .{ .context = &seen, .report = Seen.report },
    });
    try testing.expectEqual(20, result.size);
    try testing.expectEqual(20, seen.last);
    try testing.expectEqual(20, seen.total.?);
    try f.expectOut("0123456789abcdefghij");
    try f.expectNoPart();
}

test "a dropped connection is resumed with Range and If-Range" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{ .drop_after = 8 });
    defer f.deinit();
    defer serving.cancel(testing.io);
    const result = try f.get(.{});
    try testing.expectEqual(2, result.attempts);
    try testing.expectEqual(8, result.resumed);
    try testing.expectEqualStrings("bytes=8-", f.server.last_range[0..f.server.last_range_len]);
    try f.expectOut("0123456789abcdefghij");
    try f.expectNoPart();
}

test "a chunked body cut short is resumed too" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{ .drop_after = 8, .chunked = true });
    defer f.deinit();
    defer serving.cancel(testing.io);
    const result = try f.get(.{});
    try testing.expectEqual(2, result.attempts);
    try f.expectOut("0123456789abcdefghij");
}

test "a part whose validator no longer matches is downloaded again from zero" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{});
    defer f.deinit();
    defer serving.cancel(testing.io);
    const io = testing.io;
    try f.tmp.dir.writeFile(io, .{ .sub_path = "out.part", .data = "stale bytes" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "out.part.meta", .data = "\"v0\"" });
    const result = try f.get(.{});
    try testing.expectEqual(0, result.resumed);
    try f.expectOut("0123456789abcdefghij");
}

test "a head that ends in no empty line is no answer" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{ .raw = "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\n\r\n" });
    defer f.deinit();
    defer serving.cancel(testing.io);
    try testing.expectError(error.FetchFailed, f.get(.{ .retries = 0 }));
}

test "a 503 is retried" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{ .failures = 2 });
    defer f.deinit();
    defer serving.cancel(testing.io);
    const result = try f.get(.{});
    try testing.expectEqual(3, result.attempts);
    try f.expectOut("0123456789abcdefghij");
}

test "waits double, and a 503's Retry-After is honored up to a minute" {
    const FakeSleep = retry.FakeSleep;
    const cases = [_]struct { after: ?[]const u8, waits: [3]i64 }{
        .{ .after = null, .waits = .{ 1, 2, 4 } },
        .{ .after = "7", .waits = .{ 7000, 7000, 7000 } },
        .{ .after = "0", .waits = .{ 1, 2, 4 } },
        .{ .after = "86400", .waits = .{ 60_000, 60_000, 60_000 } },
        .{ .after = "Sun, 06 Nov 1994 08:49:37 GMT", .waits = .{ 1, 2, 4 } },
        .{ .after = "soon", .waits = .{ 1, 2, 4 } },
    };
    for (cases) |case| {
        var f: Fixture = undefined;
        var serving = try fixture(&f, .{ .failures = 3, .retry_after = case.after });
        defer f.deinit();
        defer serving.cancel(testing.io);
        f.client.io = FakeSleep.io();
        try testing.expectEqual(4, (try f.get(.{})).attempts);
        try testing.expectEqual(3, FakeSleep.count);
        for (case.waits, FakeSleep.asked[0..3]) |want, asked| {
            try testing.expectEqual(want, asked.toMilliseconds());
        }
    }
}

test "retries run out" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{ .failures = 5 });
    defer f.deinit();
    defer serving.cancel(testing.io);
    try testing.expectError(error.HttpStatus, f.get(.{ .retries = 1 }));
    try testing.expectEqual(2, f.server.requests);
}

test "a checksum mismatch deletes the part and leaves no file" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{});
    defer f.deinit();
    defer serving.cancel(testing.io);
    try testing.expectError(error.ChecksumMismatch, f.get(.{ .sha256 = digestOf("other") }));
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "out", .{}));
    try f.expectNoPart();
}

test "a file larger than max_size is refused" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{});
    defer f.deinit();
    defer serving.cancel(testing.io);
    try testing.expectError(error.TooLarge, f.get(.{ .max_size = 10 }));
    try f.expectNoPart();
}

test "an attempt slower than timeout times out" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{ .delay = .fromSeconds(5) });
    defer f.deinit();
    defer serving.cancel(testing.io);
    try testing.expectError(error.Timeout, f.get(.{
        .timeout = .fromMilliseconds(50),
        .retries = 0,
    }));
}

test "canceling a download" {
    var f: Fixture = undefined;
    var serving = try fixture(&f, .{ .delay = .fromSeconds(30) });
    defer f.deinit();
    defer serving.cancel(testing.io);
    const Run = struct {
        fn run(fx: *Fixture) Error!Result {
            return fx.get(.{});
        }
    };
    var future = try testing.io.concurrent(Run.run, .{&f});
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    const start = Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    try testing.expect(start.durationTo(Io.Clock.awake.now(testing.io)).toSeconds() < 5);
}

test "a redirect from http to https is followed: a failure here, not a panic" {
    const io = testing.io;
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
    var client: http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var url: [64]u8 = undefined;
    const plain = try std.fmt.bufPrint(&url, "http://{f}/", .{listener.socket.address});
    const how: Request = .{ .https_only = false };
    var request = try open(&client, plain, how, &.{});
    defer request.deinit();
    var redirect_buffer: [1024]u8 = undefined;
    try testing.expectError(error.FetchFailed, receive(&request, &redirect_buffer, how));
}

test rangeStart {
    const head = try http.Client.Response.Head.parse(
        "HTTP/1.1 206 Partial Content\r\ncontent-range: bytes 8-19/20\r\n\r\n",
    );
    try testing.expectEqual(8, rangeStart(head).?);
}

test "a time limit is no wait, however busy the program is" {
    // An `Io` that has as many tasks as it runs with `async`.
    var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();
    const quick = struct {
        fn quick() error{Never}!u8 {
            return 7;
        }
        fn drop(_: void, _: u8) void {}
    };
    const started: Io.Timestamp = .now(io, .awake);
    try std.testing.expectEqual(
        7,
        try withTimeout(io, .fromSeconds(5), quick.quick, .{}, {}, quick.drop),
    );
    try std.testing.expect(started.durationTo(.now(io, .awake)).toMilliseconds() < 4000);
}
