//! A small OTLP/HTTP receiver on the loopback, for as long as `termancy trace` runs a program:
//! the spans go to a `Store`. Metrics and logs are taken and dropped, so that a program that
//! sends them too has nothing to complain about.
//!
//! Each connection is for one request, and at most `max_connections` are open, each with a
//! body of `max_body` bytes at most, so what a program can make it hold is bounded.

const std = @import("std");
const Store = @import("Store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;

const Receiver = @This();

gpa: Allocator,
listener: Io.net.Server,
/// Only for one that has `mutex`, until `serve` is canceled.
store: *Store,
mutex: Io.Mutex = .init,
slots: Io.Semaphore = .{ .permits = max_connections },
/// Connections open.
open: std.atomic.Value(u32) = .init(0),
/// A client spoke HTTP/2, so OTLP over gRPC.
grpc: std.atomic.Value(bool) = .init(false),
/// Requests answered with an error.
failed: std.atomic.Value(u32) = .init(0),

pub const max_connections = 16;
pub const max_body = 16 << 20;

pub fn listen(gpa: Allocator, io: Io, store: *Store) !Receiver {
    const address = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    return .{ .gpa = gpa, .listener = try address.listen(io, .{}), .store = store };
}

pub fn deinit(r: *Receiver, io: Io) void {
    r.listener.deinit(io);
}

/// Answers requests until canceled.
pub fn serve(r: *Receiver, io: Io) !void {
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        try r.slots.wait(io);
        const stream = r.listener.accept(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // One that hung up before, or no descriptors: again when some may be free.
            else => {
                r.slots.post(io);
                try io.sleep(.fromMilliseconds(20), .awake);
                continue;
            },
        };
        _ = r.open.fetchAdd(1, .acq_rel);
        group.concurrent(io, connection, .{ r, io, stream }) catch r.close(io, stream);
    }
}

fn close(r: *Receiver, io: Io, stream: Io.net.Stream) void {
    stream.close(io);
    _ = r.open.fetchSub(1, .acq_rel);
    r.slots.post(io);
}

/// Waits for what a program that has ended may have left behind: a request it did not wait
/// for the answer of. At most a second.
pub fn settle(r: *Receiver, io: Io) Io.Cancelable!void {
    var quiet: u32 = 0;
    for (0..50) |_| {
        try io.sleep(.fromMilliseconds(20), .awake);
        quiet = if (r.open.load(.acquire) == 0) quiet + 1 else 0;
        if (quiet == 2) return;
    }
}

fn connection(r: *Receiver, io: Io, stream: Io.net.Stream) void {
    defer r.close(io, stream);
    var in: [16 << 10]u8 = undefined;
    var out: [512]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    // What HTTP/2 begins with, which std's server does not know: "PRI * HTTP/2.0".
    if (std.mem.eql(u8, reader.interface.peek(4) catch return, "PRI ")) {
        r.grpc.store(true, .release);
        return;
    }
    var server: http.Server = .init(&reader.interface, &writer.interface);
    // Whatever fails here, a cancelation too, ends this connection and with it the task.
    var request = server.receiveHead() catch return;
    r.answer(io, &request) catch return;
}

fn answer(r: *Receiver, io: Io, request: *http.Server.Request) !void {
    const head = request.head;
    const target = head.target[0 .. std.mem.indexOfScalar(u8, head.target, '?') orelse
        head.target.len];
    const signal: enum { traces, metrics, logs } = if (std.mem.eql(u8, target, "/v1/traces"))
        .traces
    else if (std.mem.eql(u8, target, "/v1/metrics"))
        .metrics
    else if (std.mem.eql(u8, target, "/v1/logs"))
        .logs
    else
        return r.refuse(request, .not_found);
    if (head.method != .POST) return r.refuse(request, .method_not_allowed);
    const format = formatOf(head.content_type orelse "") orelse
        return r.refuse(request, .unsupported_media_type);
    const encoding = head.transfer_compression;

    var body_buffer: [4096]u8 = undefined;
    const body = try request.readerExpectContinue(&body_buffer);
    const bytes = readBody(r.gpa, body, encoding) catch |err| return switch (err) {
        error.UnsupportedEncoding => r.refuse(request, .unsupported_media_type),
        error.StreamTooLong => r.refuse(request, .payload_too_large),
        error.ReadFailed => r.refuse(request, .bad_request),
        error.OutOfMemory => r.refuse(request, .service_unavailable),
    };
    defer r.gpa.free(bytes);
    if (signal == .traces) {
        try r.mutex.lock(io);
        defer r.mutex.unlock(io);
        r.store.add(format, bytes) catch |err| switch (err) {
            error.InvalidDocument => return r.refuse(request, .bad_request),
            // Counted in the store; sent again it would not fit either.
            error.OutOfMemory => {},
        };
    }
    try request.respond(switch (format) {
        .json => "{}",
        // An answer with nothing in it.
        .protobuf => "",
    }, .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = switch (format) {
            .json => "application/json",
            .protobuf => "application/x-protobuf",
        } }},
    });
}

fn refuse(r: *Receiver, request: *http.Server.Request, status: http.Status) !void {
    _ = r.failed.fetchAdd(1, .acq_rel);
    try request.respond("", .{ .status = status, .keep_alive = false });
}

fn formatOf(content_type: []const u8) ?Store.Format {
    const end = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    const name = std.mem.trim(u8, content_type[0..end], " ");
    if (std.ascii.eqlIgnoreCase(name, "application/json")) return .json;
    if (std.ascii.eqlIgnoreCase(name, "application/x-protobuf")) return .protobuf;
    return null;
}

const BodyError = error{UnsupportedEncoding} || Io.Reader.LimitedAllocError;

fn readBody(gpa: Allocator, body: *Io.Reader, encoding: http.ContentEncoding) BodyError![]u8 {
    switch (encoding) {
        .identity => return body.allocRemaining(gpa, .limited(max_body)),
        .gzip => {
            const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(window);
            var inflate: std.compress.flate.Decompress = .init(body, .gzip, window);
            return inflate.reader.allocRemaining(gpa, .limited(max_body));
        },
        else => return error.UnsupportedEncoding,
    }
}

const testing = std.testing;

/// Sends `request` as it is; the status line's code.
fn send(io: Io, r: *const Receiver, request: []const u8) !u16 {
    var stream = try r.listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(request);
    var buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\r');
    return std.fmt.parseInt(u16, line["HTTP/1.1 ".len..][0..3], 10);
}

fn post(
    io: Io,
    r: *const Receiver,
    target: []const u8,
    headers: []const u8,
    body: []const u8,
) !u16 {
    var buffer: [2048]u8 = undefined;
    return send(io, r, try std.fmt.bufPrint(
        &buffer,
        "POST {s} HTTP/1.1\r\nhost: x\r\ncontent-length: {d}\r\n{s}\r\n{s}",
        .{ target, body.len, headers, body },
    ));
}

test "each form and encoding, other signals, and what is refused" {
    const io = testing.io;
    var store: Store = .init();
    defer store.deinit();
    var r: Receiver = try .listen(testing.allocator, io, &store);
    defer r.deinit(io);
    var serving = try io.concurrent(serve, .{ &r, io });
    defer serving.cancel(io) catch {};

    const json = "content-type: application/json; charset=utf-8\r\n";
    const span =
        \\{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"0af7651916cd43dd8448eb211c80319c",
        \\"spanId":"b7ad6b7169203331","name":"a"}]}]}]}
    ;
    try testing.expectEqual(200, try post(io, &r, "/v1/traces", json, span));
    const protobuf = "content-type: application/x-protobuf\r\n";
    const encoded = "\x0a\x20\x12\x1e\x12\x1c\x0a\x10" ++ "0123456789abcdef" ++
        "\x12\x08" ++ "01234567";
    try testing.expectEqual(200, try post(io, &r, "/v1/traces?x=1", protobuf, encoded));

    var zipped: Io.Writer.Allocating = .init(testing.allocator);
    defer zipped.deinit();
    try zipped.ensureUnusedCapacity(256);
    const window = try testing.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer testing.allocator.free(window);
    var deflate: std.compress.flate.Compress = try .init(
        &zipped.writer,
        window,
        .gzip,
        .default,
    );
    try deflate.writer.writeAll(encoded[0 .. encoded.len - 1] ++ "8");
    try deflate.finish();
    const gzip = protobuf ++ "content-encoding: gzip\r\n";
    try testing.expectEqual(200, try post(io, &r, "/v1/traces", gzip, zipped.written()));

    try testing.expectEqual(200, try post(io, &r, "/v1/metrics", protobuf, "whatever"));
    try testing.expectEqual(200, try post(io, &r, "/v1/logs", json, "{}"));
    try testing.expectEqual(0, r.failed.load(.acquire));

    try testing.expectEqual(400, try post(io, &r, "/v1/traces", json, "{"));
    try testing.expectEqual(400, try post(io, &r, "/v1/traces", gzip, "not that"));
    try testing.expectEqual(404, try post(io, &r, "/", json, "{}"));
    try testing.expectEqual(415, try post(io, &r, "/v1/traces", "content-type: a/b\r\n", "{}"));
    try testing.expectEqual(405, try send(io, &r, "GET /v1/traces HTTP/1.1\r\nhost: x\r\n\r\n"));
    try testing.expectEqual(5, r.failed.load(.acquire));

    try testing.expect(!r.grpc.load(.acquire));
    try testing.expectError(error.EndOfStream, send(io, &r, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"));
    try testing.expect(r.grpc.load(.acquire));

    try r.settle(io);
    serving.cancel(io) catch {};
    try testing.expectEqual(3, store.spans.items.len);
}

test "a body over the limit is refused, whatever it said its size was" {
    const big = try testing.allocator.alloc(u8, max_body + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    var in: Io.Reader = .fixed(big);
    const refused = readBody(testing.allocator, &in, .identity);
    try testing.expectError(error.StreamTooLong, refused);
}
