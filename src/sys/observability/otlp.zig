//! Spans sent to an OpenTelemetry collector: OTLP over HTTP, as JSON
//! (https://opentelemetry.io/docs/specs/otlp/), on top of `trace`.
//!
//! ```zig
//! const config = try otlp.Config.fromEnviron(arena, environ, "my-app");
//! var exporter: otlp.Exporter = .init(gpa, config);
//! defer exporter.deinit();
//!
//! var span: otlp.Span = .begin(io, "build", .fromEnviron(environ));
//! span.attributes = &.{.{ .key = "files", .value = .{ .int = 12 } }};
//! if (build(io, span.context)) |_| {} else |err| span.failure = @errorName(err);
//! exporter.end(io, span);
//!
//! exporter.flush(&client, .fromSeconds(5)) catch {}; // before the program exits
//! ```
//!
//! Nothing is sent but by `flush`, no task runs behind the program's back, and without
//! `OTEL_EXPORTER_OTLP_ENDPOINT` in the environment there is no `Config`: every call does
//! nothing then, so a program need not ask. Ending a span cannot fail.
//!
//! What a collector that is down or busy did not take is kept for the next `flush`, up to
//! `Exporter.max_bytes`: past that the oldest spans go, counted in `dropped`.
//!
//! A span carries what the program puts in it, unlike `telemetry`'s events: the user names the
//! collector, so it is the user's own. Keep secrets out of names and attributes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const trace = @import("trace.zig");
const log = @import("log.zig");
const download = @import("../distribution/download.zig");
const retry = @import("../system/retry.zig");

/// Where spans go, and whose they are. Strings are borrowed.
pub const Config = struct {
    /// The whole URL spans are posted to: `http://localhost:4318/v1/traces`.
    url: []const u8,
    /// Sent with each request, such as `authorization`.
    headers: []const std.http.Header = &.{},
    /// The program, as the attribute `service.name`.
    service: []const u8,

    pub const Error = error{
        /// Not an http or https URL.
        InvalidEndpoint,
        /// Not `name=value,name=value` with values percent-encoded.
        InvalidHeaders,
    } || Allocator.Error;

    /// Reads the variables OpenTelemetry names: `OTEL_EXPORTER_OTLP_ENDPOINT` (`/v1/traces`
    /// is added to it), `OTEL_EXPORTER_OTLP_HEADERS`, and `OTEL_SERVICE_NAME`, for which
    /// `service` stands in. `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` (used as it is) and
    /// `OTEL_EXPORTER_OTLP_TRACES_HEADERS` come before the general ones.
    ///
    /// Null when no endpoint is set, or `OTEL_SDK_DISABLED` is `true`. An empty variable is
    /// an unset one. Allocations stay in `arena`; the rest is borrowed from `environ`.
    pub fn fromEnviron(
        arena: Allocator,
        environ: *const std.process.Environ.Map,
        service: []const u8,
    ) Error!?Config {
        if (std.ascii.eqlIgnoreCase(environ.get("OTEL_SDK_DISABLED") orelse "", "true"))
            return null;
        const url = nonEmpty(environ, "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT") orelse url: {
            const base = nonEmpty(environ, "OTEL_EXPORTER_OTLP_ENDPOINT") orelse return null;
            const root = std.mem.trimEnd(u8, base, "/");
            break :url try std.fmt.allocPrint(arena, "{s}/v1/traces", .{root});
        };
        const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and
            !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.InvalidEndpoint;
        const host = uri.host orelse return error.InvalidEndpoint;
        if (host.isEmpty()) return error.InvalidEndpoint;
        const headers = nonEmpty(environ, "OTEL_EXPORTER_OTLP_TRACES_HEADERS") orelse
            nonEmpty(environ, "OTEL_EXPORTER_OTLP_HEADERS") orelse "";
        return .{
            .url = url,
            .headers = try parseHeaders(arena, headers),
            .service = nonEmpty(environ, "OTEL_SERVICE_NAME") orelse service,
        };
    }
};

fn nonEmpty(environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = std.mem.trim(u8, environ.get(name) orelse return null, " \t");
    return if (value.len == 0) null else value;
}

/// Reads `OTEL_EXPORTER_OTLP_HEADERS`: `name=value` pairs between commas, the values
/// percent-encoded, spaces around each ignored.
pub fn parseHeaders(
    arena: Allocator,
    text: []const u8,
) (error{InvalidHeaders} || Allocator.Error)![]const std.http.Header {
    var headers: std.ArrayList(std.http.Header) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const pair = std.mem.trim(u8, raw, " \t");
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidHeaders;
        const name = std.mem.trimEnd(u8, pair[0..eq], " \t");
        if (name.len == 0) return error.InvalidHeaders;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and
            std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return error.InvalidHeaders;
        const encoded = std.mem.trimStart(u8, pair[eq + 1 ..], " \t");
        const value = std.Uri.percentDecodeInPlace(try arena.dupe(u8, encoded));
        // A decoded line break would start a header of its own.
        for (value) |c| if (std.ascii.isControl(c)) return error.InvalidHeaders;
        try headers.append(arena, .{ .name = name, .value = value });
    }
    return headers.items;
}

/// What the program did, from one time to another. Strings are borrowed until
/// `Exporter.end`.
pub const Span = struct {
    /// This span, for children (`begin`) and subprocesses (`trace.Context.toEnviron`).
    context: trace.Context,
    /// The span this one is a part of.
    parent: ?trace.SpanId = null,
    name: []const u8,
    start: Io.Timestamp,
    kind: Kind = .internal,
    attributes: []const log.Field = &.{},
    /// Why it failed, for a span that did.
    failure: ?[]const u8 = null,

    pub const Kind = enum(u3) { internal = 1, server, client, producer, consumer };

    /// A span that starts now, a part of `parent`, or for null the first of a new trace.
    pub fn begin(io: Io, name: []const u8, parent: ?trace.Context) Span {
        return .{
            .context = if (parent) |p| p.child(io) else .root(io, true),
            .parent = if (parent) |p| p.parent.parent_id else null,
            .name = name,
            .start = Io.Clock.real.now(io),
        };
    }
};

/// Collects ended spans until `flush`. Its calls may come from several tasks.
pub const Exporter = struct {
    /// Null: nothing is collected, and nothing sent.
    config: ?Config,
    /// How many bytes of JSON to keep between flushes. While one sends, as much again.
    max_bytes: usize = 1 << 20,
    /// How `flush` tries again within its timeout, which bounds `deadline`. `retryable` is
    /// not asked: OTLP says what is worth another try.
    retry: retry.Options = .{},
    /// How many spans were lost: for lack of room or memory, or refused by the collector.
    dropped: std.atomic.Value(u64) = .init(0),
    /// Ended spans, oldest first, as a JSON array without its brackets, a line each.
    spans: Io.Writer.Allocating,
    /// Not to be sent before, on the `awake` clock: what the collector asked for last.
    not_before: ?Io.Timestamp = null,
    mutex: Io.Mutex = .init,

    pub fn init(gpa: Allocator, config: ?Config) Exporter {
        return .{ .config = config, .spans = .init(gpa) };
    }

    /// Forgets what was not sent.
    pub fn deinit(exporter: *Exporter) void {
        exporter.spans.deinit();
        exporter.* = undefined;
    }

    /// Ends `span` now, and keeps it for the next `flush`; one of a trace that is not sampled
    /// is not kept.
    pub fn end(exporter: *Exporter, io: Io, span: Span) void {
        if (exporter.config == null or !span.context.parent.sampled()) return;
        const now = Io.Clock.real.now(io);
        exporter.mutex.lockUncancelable(io);
        defer exporter.mutex.unlock(io);
        const w = &exporter.spans.writer;
        const before = w.end;
        const written = if (before > 0) w.writeAll(separator) else {};
        const start = w.end;
        if (written) |_| if (writeSpan(w, span, now)) |_| {
            // One too large by itself makes no room by pushing the others out.
            if (w.end - start <= exporter.max_bytes) return exporter.trim();
        } else |_| {} else |_| {}
        w.end = before;
        _ = exporter.dropped.fetchAdd(1, .monotonic);
    }

    /// Between spans; JSON has no line break inside one.
    const separator = ",\n";

    /// Drops the oldest spans until the rest fit.
    // shortcut: moves up to `max_bytes` per span ended while full; make it a ring if a
    // service that traces heavily has to outlast its collector.
    fn trim(exporter: *Exporter) void {
        const w = &exporter.spans.writer;
        if (w.end <= exporter.max_bytes) return;
        const text = w.buffered();
        // The first span to start within the last `max_bytes`; there is none only when the
        // last is larger than that.
        const from = w.end - exporter.max_bytes -| separator.len;
        const at = if (std.mem.indexOfPos(u8, text, from, separator)) |i|
            i + separator.len
        else
            w.end;
        exporter.drop(text[0..at]);
        @memmove(text[0 .. w.end - at], text[at..]);
        w.end -= at;
    }

    /// Counts `spans`, with or without a separator after them, as lost.
    fn drop(exporter: *Exporter, spans: []const u8) void {
        const list = std.mem.trimEnd(u8, spans, separator);
        if (list.len == 0) return;
        const count = std.mem.countScalar(u8, list, '\n') + 1;
        _ = exporter.dropped.fetchAdd(count, .monotonic);
    }

    pub const FlushError = error{
        /// The collector refused the spans, or answered with a redirect: they are dropped.
        UnexpectedStatus,
        /// The collector is busy (429, 502, 503, or 504), or asked not to be sent anything yet.
        Unavailable,
    } || download.TimeoutError || std.http.Client.RequestError ||
        std.http.Client.Request.ReceiveHeadError || std.Uri.ParseError;

    /// Sends the spans that have ended, if any, and returns once the collector took them,
    /// or after `timeout`. Within it, a collector that cannot be reached or is busy is tried
    /// again as `retry` says, and no sooner than its `Retry-After`; so before a program exits
    /// this costs `timeout` at most.
    ///
    /// Spans that were not sent, `error.Canceled` included, are kept for the next `flush`,
    /// but for those the collector refused (`error.UnexpectedStatus`), which it would refuse
    /// again. A program can ignore the other errors, and go on. An answer that is lost on the
    /// way has the same spans sent twice, as OTLP allows. Needs an `Io` with concurrency.
    pub fn flush(
        exporter: *Exporter,
        client: *std.http.Client,
        timeout: Io.Duration,
    ) FlushError!void {
        const io = client.io;
        const config = exporter.config orelse return;
        const started: Io.Timestamp = .now(io, .awake);
        var spans: Io.Writer.Allocating = .init(exporter.spans.allocator);
        defer spans.deinit();
        var hold: Io.Duration = .zero;
        {
            try exporter.mutex.lock(io);
            defer exporter.mutex.unlock(io);
            if (exporter.spans.written().len == 0) return;
            if (exporter.not_before) |t|
                hold.nanoseconds = @max(0, started.durationTo(t).nanoseconds);
            if (hold.nanoseconds > timeout.nanoseconds) return error.Unavailable;
            std.mem.swap(Io.Writer.Allocating, &spans, &exporter.spans);
        }
        exporter.send(client, config, spans.written(), hold, timeout) catch |err| {
            if (err == error.UnexpectedStatus)
                exporter.drop(spans.written())
            else
                exporter.keep(io, &spans);
            return err;
        };
    }

    /// Puts back spans that were not sent, before those that ended since.
    fn keep(exporter: *Exporter, io: Io, unsent: *Io.Writer.Allocating) void {
        exporter.mutex.lockUncancelable(io);
        defer exporter.mutex.unlock(io);
        const since = exporter.spans.written();
        const end_ = unsent.writer.end;
        const joined = if (since.len > 0)
            unsent.writer.print("{s}{s}", .{ separator, since })
        else {};
        if (joined) |_| {
            std.mem.swap(Io.Writer.Allocating, unsent, &exporter.spans);
            exporter.trim();
        } else |_| {
            // No memory for both: the older go.
            exporter.drop(unsent.written()[0..end_]);
        }
    }

    /// Tries until the collector takes `spans`, refuses them, or `timeout` is over.
    fn send(
        exporter: *Exporter,
        client: *std.http.Client,
        config: Config,
        spans: []const u8,
        hold: Io.Duration,
        timeout: Io.Duration,
    ) FlushError!void {
        const io = client.io;
        var body: Io.Writer.Allocating = .init(exporter.spans.allocator);
        defer body.deinit();
        writeRequest(&body.writer, config.service, spans) catch return error.OutOfMemory;
        var options = exporter.retry;
        options.deadline = if (options.deadline) |d|
            .{ .nanoseconds = @min(d.nanoseconds, timeout.nanoseconds) }
        else
            timeout;
        options.retryable = isTransient;
        var backoff: retry.Backoff = .init(io, options);
        try io.sleep(hold, .awake);
        while (true) {
            const spent = backoff.started.durationTo(.now(io, .awake)).nanoseconds;
            const left: Io.Duration = .{ .nanoseconds = @max(0, timeout.nanoseconds - spent) };
            var asked: ?Io.Duration = null;
            const args = .{ client, config, body.written(), &asked };
            download.withTimeout(io, left, post, args, {}, ignore) catch |err| {
                if (asked) |delay| {
                    const most = options.max_server_delay.nanoseconds;
                    const wait: Io.Duration = .{ .nanoseconds = @min(delay.nanoseconds, most) };
                    exporter.mutex.lockUncancelable(io);
                    defer exporter.mutex.unlock(io);
                    exporter.not_before = Io.Timestamp.now(io, .awake).addDuration(wait);
                }
                if (try backoff.again(io, err, asked)) continue;
                return err;
            };
            return;
        }
    }

    /// What OTLP has a client try again: a busy collector, and a connection that failed.
    fn isTransient(err: anyerror) bool {
        return switch (err) {
            error.UnexpectedStatus,
            error.ConcurrencyUnavailable,
            error.OutOfMemory,
            error.CertificateBundleLoadFailure,
            // Not a URL, or not an HTTP server.
            error.InvalidFormat,
            error.InvalidPort,
            error.UnexpectedCharacter,
            error.InvalidHostName,
            error.UnsupportedUriScheme,
            error.UriMissingHost,
            error.HttpHeadersInvalid,
            error.HttpHeadersOversize,
            error.HttpContentEncodingUnsupported,
            => false,
            else => true,
        };
    }

    fn ignore(_: void, _: void) void {}
};

/// Posts `body` once. `asked` is set to what a busy collector's `Retry-After` asks for.
fn post(
    client: *std.http.Client,
    config: Config,
    body: []const u8,
    asked: *?Io.Duration,
) Exporter.FlushError!void {
    var request = try client.request(.POST, try .parse(config.url), .{
        // Batches are far apart; and the status is all that is read of the answer.
        .keep_alive = false,
        // The headers may hold credentials, which are for this server alone.
        .redirect_behavior = .unhandled,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = config.headers,
    });
    defer request.deinit();
    request.transfer_encoding = .{ .content_length = body.len };
    var out = try request.sendBodyUnflushed(&.{});
    try out.writer.writeAll(body);
    try out.end();
    try request.connection.?.flush();
    const response = try request.receiveHead(&.{});
    switch (response.head.status) {
        .too_many_requests, .bad_gateway, .service_unavailable, .gateway_timeout => {
            if (download.header(response.head, "retry-after")) |value|
                asked.* = retry.retryAfter(value, .now(client.io, .real));
            return error.Unavailable;
        },
        else => |status| if (status.class() != .success) return error.UnexpectedStatus,
    }
}

/// An `ExportTraceServiceRequest`; `spans` is JSON already.
fn writeRequest(w: *Io.Writer, service: []const u8, spans: []const u8) Io.Writer.Error!void {
    try w.writeAll("{\"resourceSpans\":[{\"resource\":{\"attributes\":[");
    try writeAttribute(w, .{ .key = "service.name", .value = .{ .string = service } });
    try w.writeAll("]},\"scopeSpans\":[{\"scope\":{\"name\":\"termancy\"},\"spans\":[");
    try w.writeAll(spans);
    try w.writeAll("]}]}]}");
}

/// A `Span` in OTLP's JSON: ids in hex, and 64-bit numbers as strings.
fn writeSpan(w: *Io.Writer, span: Span, now: Io.Timestamp) Io.Writer.Error!void {
    const own = span.context.parent;
    try w.print("{{\"traceId\":\"{x}\",\"spanId\":\"{x}\"", .{ &own.trace_id, &own.parent_id });
    if (span.context.state.len > 0) {
        try w.writeAll(",\"traceState\":");
        try writeString(w, span.context.state);
    }
    if (span.parent) |id| try w.print(",\"parentSpanId\":\"{x}\"", .{&id});
    try w.writeAll(",\"name\":");
    try writeString(w, span.name);
    // The clock may have been set back since the start.
    const end = @max(span.start.nanoseconds, now.nanoseconds);
    try w.print(",\"kind\":{d},\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\"", .{
        @backingInt(span.kind), span.start.nanoseconds, end,
    });
    if (span.attributes.len > 0) {
        try w.writeAll(",\"attributes\":[");
        for (span.attributes, 0..) |attribute, i| {
            if (i > 0) try w.writeByte(',');
            try writeAttribute(w, attribute);
        }
        try w.writeByte(']');
    }
    if (span.failure) |message| {
        try w.writeAll(",\"status\":{\"code\":2,\"message\":");
        try writeString(w, message);
        try w.writeByte('}');
    }
    try w.writeByte('}');
}

fn writeAttribute(w: *Io.Writer, attribute: log.Field) Io.Writer.Error!void {
    try w.writeAll("{\"key\":");
    try writeString(w, attribute.key);
    try w.writeAll(",\"value\":{");
    switch (attribute.value) {
        .string => |text| {
            try w.writeAll("\"stringValue\":");
            try writeString(w, text);
        },
        .int => |n| try w.print("\"intValue\":\"{d}\"", .{n}),
        .float => |x| if (std.math.isFinite(x))
            try w.print("\"doubleValue\":{e}", .{x})
        else // as protobuf's JSON spells them
            try w.print("\"doubleValue\":\"{s}\"", .{
                if (std.math.isNan(x)) "NaN" else if (x > 0) "Infinity" else "-Infinity",
            }),
        .boolean => |b| try w.print("\"boolValue\":{}", .{b}),
    }
    try w.writeAll("}}");
}

/// A JSON string; what is not UTF-8 in it becomes U+FFFD, for one bad name would have the
/// collector refuse the whole batch.
fn writeString(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    var rest = text;
    while (rest.len > 0) {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
        const valid = len > 0 and len <= rest.len and std.unicode.utf8ValidateSlice(rest[0..len]);
        const chars = if (valid) rest[0..len] else "\u{FFFD}";
        try std.json.Stringify.encodeJsonStringChars(chars, .{}, w);
        rest = rest[if (valid) len else 1..];
    }
    try w.writeByte('"');
}

const testing = std.testing;

fn testConfig(arena: Allocator, pairs: []const [2][]const u8) Config.Error!?Config {
    var environ: std.process.Environ.Map = .init(arena);
    for (pairs) |pair| try environ.put(pair[0], pair[1]);
    return .fromEnviron(arena, &environ, "app");
}

test "the environment names the collector, its headers, and the service" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const endpoint = "OTEL_EXPORTER_OTLP_ENDPOINT";
    const headers = "OTEL_EXPORTER_OTLP_HEADERS";
    try testing.expectEqual(null, try testConfig(arena, &.{}));
    try testing.expectEqual(null, try testConfig(arena, &.{.{ endpoint, " " }}));
    const here: [2][]const u8 = .{ endpoint, "http://localhost:4318" };
    const off: [2][]const u8 = .{ "OTEL_SDK_DISABLED", "true" };
    try testing.expectEqual(null, try testConfig(arena, &.{ here, off }));
    const plain = (try testConfig(arena, &.{here})).?;
    try testing.expectEqualStrings("http://localhost:4318/v1/traces", plain.url);
    try testing.expectEqualStrings("app", plain.service);
    const full = (try testConfig(arena, &.{
        .{ endpoint, "https://otel.test/base/" },
        .{ headers, "Authorization=Basic%20YTpi, x-tenant = 7 ,," },
        .{ "OTEL_SERVICE_NAME", "named" },
    })).?;
    try testing.expectEqualStrings("https://otel.test/base/v1/traces", full.url);
    try testing.expectEqualStrings("named", full.service);
    try testing.expectEqual(2, full.headers.len);
    try testing.expectEqualStrings("Authorization", full.headers[0].name);
    try testing.expectEqualStrings("Basic YTpi", full.headers[0].value);
    try testing.expectEqualStrings("x-tenant", full.headers[1].name);
    try testing.expectEqualStrings("7", full.headers[1].value);
    const own = (try testConfig(arena, &.{
        here, .{ "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "http://traces.test/in" },
    })).?;
    try testing.expectEqualStrings("http://traces.test/in", own.url);
    for ([_][]const u8{ "localhost:4318", "grpc://x", "http://", "/v1", "http:" }) |bad|
        try testing.expectError(error.InvalidEndpoint, testConfig(arena, &.{.{ endpoint, bad }}));
    for ([_][]const u8{ "a", "=b", "a b=c", "a=x%0d%0aHost: evil", "a:b=c" }) |bad| {
        const pairs = [_][2][]const u8{ here, .{ headers, bad } };
        try testing.expectError(error.InvalidHeaders, testConfig(arena, &pairs));
    }
}

test "the request, as the protocol spells it" {
    var body: Io.Writer.Allocating = .init(testing.allocator);
    defer body.deinit();
    const parent = trace.Context.fromHeaders(
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
        "a=1",
    ).?;
    var span: Span = .begin(testing.io, "bu\xffild \"é\"", parent);
    span.context.parent.parent_id = @splat(0xab);
    span.start = .fromNanoseconds(1_700_000_000_000_000_001);
    span.kind = .client;
    span.failure = "NotFound";
    span.attributes = &.{
        .{ .key = "s", .value = .{ .string = "x\n" } },
        .{ .key = "i", .value = .{ .int = std.math.minInt(i64) } },
        .{ .key = "f", .value = .{ .float = 0.5 } },
        .{ .key = "n", .value = .{ .float = std.math.nan(f64) } },
        .{ .key = "b", .value = .{ .boolean = true } },
    };
    try writeSpan(&body.writer, span, .fromNanoseconds(1_700_000_000_000_000_009));
    try testing.expectEqualStrings(
        \\{"traceId":"4bf92f3577b34da6a3ce929d0e0e4736","spanId":"abababababababab",
    ++
        \\"traceState":"a=1","parentSpanId":"00f067aa0ba902b7","name":"bu�ild \"é\"","kind":3,
    ++
        \\"startTimeUnixNano":"1700000000000000001","endTimeUnixNano":"1700000000000000009",
    ++
        \\"attributes":[{"key":"s","value":{"stringValue":"x\n"}},
    ++
        \\{"key":"i","value":{"intValue":"-9223372036854775808"}},
    ++
        \\{"key":"f","value":{"doubleValue":5e-1}},{"key":"n","value":{"doubleValue":"NaN"}},
    ++
        \\{"key":"b","value":{"boolValue":true}}],"status":{"code":2,"message":"NotFound"}}
    , body.written());
}

/// A collector on the loopback that answers each request with the next of `answers`, and
/// never answers one when there is none left.
const Collector = struct {
    listener: Io.net.Server,
    answers: []const Answer,
    requests: u32 = 0,
    body: [4096]u8 = undefined,
    body_len: usize = 0,
    authorized: bool = false,

    const Answer = struct { status: std.http.Status, retry_after: []const u8 = "" };

    fn listen(io: Io, answers: []const Answer) !Collector {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .listener = try address.listen(io, .{}), .answers = answers };
    }

    fn config(c: *const Collector, buffer: []u8) !Config {
        const url = "http://{f}/v1/traces";
        return .{
            .url = try std.fmt.bufPrint(buffer, url, .{c.listener.socket.address}),
            .headers = &.{.{ .name = "authorization", .value = "Basic YTpi" }},
            .service = "app",
        };
    }

    /// The names of the spans of the last request, in order.
    fn expectNames(c: *const Collector, names: []const []const u8) !void {
        var rest: []const u8 = c.body[0..c.body_len];
        for (names) |name| {
            const at = std.mem.indexOf(u8, rest, "\"name\":\"a") orelse return error.Missing;
            rest = rest[at + "\"name\":\"".len ..];
            try testing.expectStringStartsWith(rest, name);
        }
        try testing.expectEqual(null, std.mem.indexOf(u8, rest, "\"name\":\"a"));
    }

    fn serve(c: *Collector, io: Io) void {
        while (true) {
            const stream = c.listener.accept(io) catch return;
            defer stream.close(io);
            var in: [4096]u8 = undefined;
            var out: [512]u8 = undefined;
            var reader = stream.reader(io, &in);
            var writer = stream.writer(io, &out);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            while (true) {
                c.answer(io, &server) catch |err| {
                    // A task sees its cancel once: `accept` would then block for good.
                    if (err == error.Canceled) return;
                    if (reader.err) |e| if (e == error.Canceled) return;
                    break;
                };
            }
        }
    }

    fn answer(c: *Collector, io: Io, server: *std.http.Server) !void {
        var request = try server.receiveHead();
        c.requests += 1;
        var it = request.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            c.authorized = std.mem.eql(u8, h.value, "Basic YTpi");
        };
        try testing.expectEqualStrings("/v1/traces", request.head.target);
        try testing.expectEqualStrings("application/json", request.head.content_type.?);
        var w: Io.Writer = .fixed(&c.body);
        const reader = request.server.reader.bodyReader(
            &.{},
            request.head.transfer_encoding,
            request.head.content_length,
        );
        _ = try reader.streamRemaining(&w);
        c.body_len = w.end;
        if (c.requests > c.answers.len) return io.sleep(.fromSeconds(60), .awake);
        const now = c.answers[c.requests - 1];
        const headers = [_]std.http.Header{
            .{ .name = "location", .value = "/v1/traces" },
            .{ .name = "retry-after", .value = now.retry_after },
        };
        try request.respond("{}", .{
            .status = now.status,
            .extra_headers = headers[0..if (now.retry_after.len > 0) 2 else 1],
        });
    }
};

test "a batch is sent once, only when asked, and dropped when refused" {
    const io = testing.io;
    var collector: Collector = try .listen(io, &.{
        .{ .status = .ok },
        .{ .status = .bad_request, .retry_after = "0" },
        .{ .status = .internal_server_error },
        .{ .status = .temporary_redirect },
    });
    defer collector.listener.deinit(io);
    var url: [64]u8 = undefined;
    var exporter: Exporter = .init(testing.allocator, try collector.config(&url));
    defer exporter.deinit();
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var serving = try io.concurrent(Collector.serve, .{ &collector, io });
    defer serving.cancel(io);

    try exporter.flush(&client, .fromSeconds(10)); // nothing yet
    const outer: Span = .begin(io, "outer", null);
    exporter.end(io, .begin(io, "inner", outer.context));
    exporter.end(io, outer);
    exporter.end(io, .begin(io, "not sampled", .root(io, false)));
    try testing.expectEqual(0, collector.requests);
    try exporter.flush(&client, .fromSeconds(10));
    try exporter.flush(&client, .fromSeconds(10));
    try testing.expectEqual(1, collector.requests);
    try testing.expect(collector.authorized);

    const Request = struct { resourceSpans: []struct {
        resource: struct { attributes: []struct {
            key: []const u8,
            value: struct { stringValue: []const u8 },
        } },
        scopeSpans: []struct { spans: []struct {
            traceId: []const u8,
            spanId: []const u8,
            parentSpanId: []const u8 = "",
            name: []const u8,
        } },
    } };
    const parsed = try std.json.parseFromSlice(
        Request,
        testing.allocator,
        collector.body[0..collector.body_len],
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const resource = parsed.value.resourceSpans[0];
    try testing.expectEqualStrings("service.name", resource.resource.attributes[0].key);
    try testing.expectEqualStrings("app", resource.resource.attributes[0].value.stringValue);
    const spans = resource.scopeSpans[0].spans;
    try testing.expectEqual(2, spans.len);
    try testing.expectEqualStrings("inner", spans[0].name);
    try testing.expectEqualStrings(spans[1].spanId, spans[0].parentSpanId);
    try testing.expectEqualStrings(spans[1].traceId, spans[0].traceId);
    try testing.expectEqualStrings("", spans[1].parentSpanId);

    for (1..4) |refusals| {
        exporter.end(io, outer);
        const refused = exporter.flush(&client, .fromSeconds(10));
        try testing.expectError(error.UnexpectedStatus, refused);
        try exporter.flush(&client, .fromSeconds(10)); // nothing is left of it
        try testing.expectEqual(refusals, exporter.dropped.load(.monotonic));
        try testing.expectEqual(1 + refusals, collector.requests);
    }
}

test "a busy collector is tried again, no sooner than it asks, until it takes the batch" {
    const io = testing.io;
    var collector: Collector = try .listen(io, &.{
        .{ .status = .service_unavailable, .retry_after = "1" },
        .{ .status = .too_many_requests },
        .{ .status = .bad_gateway },
        .{ .status = .ok },
        .{ .status = .gateway_timeout, .retry_after = "1" },
        .{ .status = .ok },
    });
    defer collector.listener.deinit(io);
    var url: [64]u8 = undefined;
    var exporter: Exporter = .init(testing.allocator, try collector.config(&url));
    defer exporter.deinit();
    exporter.retry = .{ .delay = .fromMilliseconds(5) };
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var serving = try io.concurrent(Collector.serve, .{ &collector, io });
    defer serving.cancel(io);

    const started: Io.Timestamp = .now(io, .awake);
    exporter.end(io, .begin(io, "a1", null));
    try exporter.flush(&client, .fromSeconds(30));
    try testing.expectEqual(4, collector.requests);
    try testing.expect(started.durationTo(.now(io, .awake)).toMilliseconds() >= 1000);

    // It asks for longer than there is: the batch waits, and so does the next flush.
    exporter.end(io, .begin(io, "a2", null));
    const short: Io.Duration = .fromMilliseconds(900);
    try testing.expectError(error.Unavailable, exporter.flush(&client, short));
    exporter.end(io, .begin(io, "a3", null));
    try testing.expectError(error.Unavailable, exporter.flush(&client, .fromMilliseconds(1)));
    try testing.expectEqual(5, collector.requests);
    try exporter.flush(&client, .fromSeconds(30));
    try testing.expectEqual(6, collector.requests);
    try collector.expectNames(&.{ "a2", "a3" });
    try testing.expectEqual(0, exporter.dropped.load(.monotonic));
}

test "a collector that stays down costs no more than the timeout, and keeps the newest spans" {
    const io = testing.io;
    var collector: Collector = try .listen(io, &.{});
    var url: [64]u8 = undefined;
    var exporter: Exporter = .init(testing.allocator, try collector.config(&url));
    defer exporter.deinit();
    exporter.retry = .{ .attempts = 1000, .delay = .fromMilliseconds(20) };
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    exporter.end(io, .begin(io, "a1", null));
    const one = exporter.spans.written().len;
    const timeout: Io.Duration = .fromMilliseconds(100);

    {
        // It accepts, and never answers; then the program is asked to stop meanwhile.
        var serving = try io.concurrent(Collector.serve, .{ &collector, io });
        defer serving.cancel(io);
        try testing.expectError(error.Timeout, exporter.flush(&client, timeout));
        const long: Io.Duration = .fromSeconds(60);
        var flushing = try io.concurrent(Exporter.flush, .{ &exporter, &client, long });
        try io.sleep(.fromMilliseconds(50), .awake);
        try testing.expectError(error.Canceled, flushing.cancel(io));
        try testing.expectEqual(one, exporter.spans.written().len);
    }
    collector.listener.deinit(io);

    exporter.max_bytes = 3 * one + 2 * Exporter.separator.len;
    for ([_][]const u8{ "a2", "a3", "a4", "a5" }) |name| {
        const started: Io.Timestamp = .now(io, .awake);
        if (exporter.flush(&client, timeout)) |_| return error.Sent else |_| {}
        try testing.expect(started.durationTo(.now(io, .awake)).toMilliseconds() < 10_000);
        exporter.end(io, .begin(io, name, null));
        try testing.expect(exporter.spans.written().len <= exporter.max_bytes);
    }
    try testing.expectEqual(2, exporter.dropped.load(.monotonic));
    const kept = exporter.spans.written();
    try testing.expectEqual(exporter.max_bytes, kept.len);
    const third = std.mem.indexOf(u8, kept, "\"name\":\"a3\"").?;
    try testing.expect(third < std.mem.indexOf(u8, kept, "\"name\":\"a5\"").?);
}

test "a full batch drops spans, and without a collector none is kept" {
    const io = testing.io;
    var exporter: Exporter = .init(testing.allocator, .{ .url = "", .service = "app" });
    defer exporter.deinit();
    const span: Span = .begin(io, "a span", null);
    exporter.end(io, span);
    const one = exporter.spans.written().len;
    exporter.max_bytes = one * 2;
    exporter.end(io, span);
    try testing.expectEqual(one, exporter.spans.written().len);
    try testing.expectEqual(1, exporter.dropped.load(.monotonic));
    // One that never fits leaves the others.
    exporter.end(io, .begin(io, &@as([1000]u8, @splat('x')), null));
    try testing.expectEqual(one, exporter.spans.written().len);
    try testing.expectEqual(2, exporter.dropped.load(.monotonic));

    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var starved: Exporter = .init(failing.allocator(), exporter.config);
    defer starved.deinit();
    starved.end(io, span);
    try testing.expectEqual(1, starved.dropped.load(.monotonic));

    var off: Exporter = .init(testing.allocator, null);
    defer off.deinit();
    off.end(io, span);
    try testing.expectEqual(0, off.spans.written().len);
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    try off.flush(&client, .fromSeconds(1));
}
