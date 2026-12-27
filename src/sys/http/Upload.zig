//! A body in pieces on its way, in a task of its own while `Client` waits for the answer: a
//! server may answer before it has read all of it, and then read no more.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const Body = @import("Body.zig");
const Progress = @import("../distribution/download.zig").Progress;

const Upload = @This();

io: Io,
request: *http.Client.Request,
body: Body,
buffer: []u8,
progress: ?Progress,
activity: *Activity,
/// Set when the server says to go on; waited for a moment by a request that `Expect`s it.
go: Io.Event = .unset,
expect: bool,
writer: http.BodyWriter = undefined,
task: ?Io.Future(void) = null,
sent: u64 = 0,
whole: bool = false,
/// Why a piece could not be read: the request ends then, whatever the server says.
source_failed: ?anyerror = null,

/// The largest body sent without asking the server first whether it wants it, as curl has it.
pub const expect_from = 1 << 20;
/// How long the server has to say so (RFC 9110, section 10.1.1, wants no waiting for ever).
const expect_for: Io.Duration = .fromSeconds(1);

/// What a call's time limit goes by, over all its uploads.
pub const Activity = struct {
    /// Changes as the body is sent.
    writes: std.atomic.Value(u32) = .init(0),
    /// A stream is being read, which takes as long as it takes.
    reading: std.atomic.Value(bool) = .init(false),
    /// A stream was read from, so it cannot be sent again.
    consumed: std.atomic.Value(bool) = .init(false),

    /// Returns once `limit` has passed (give or take a quarter) without any.
    pub fn quiet(a: *const Activity, io: Io, limit: Io.Duration) Io.Cancelable!void {
        var seen = a.writes.load(.monotonic);
        var quarters: u32 = 0;
        while (quarters < 4) {
            try io.sleep(.{ .nanoseconds = @divTrunc(limit.nanoseconds, 4) }, .awake);
            const now = a.writes.load(.monotonic);
            quarters = if (now != seen or a.reading.load(.monotonic)) 0 else quarters + 1;
            seen = now;
        }
    }
};

/// Sends the head, and starts on the body. The upload must stay where it is until `stop`.
pub fn start(u: *Upload) Io.Writer.Error!void {
    const request = u.request;
    const framing: http.BodyWriter.State = if (u.body.size()) |size|
        .{ .content_length = size }
    else
        .init_chunked;
    if (request.method.requestHasBody()) {
        request.transfer_encoding = switch (framing) {
            .content_length => |size| .{ .content_length = size },
            else => .chunked,
        };
        u.writer = try request.sendBodyUnflushed(&.{});
    } else {
        // std sends no body with these, so `Client` wrote the header that announces it.
        try request.sendBodilessUnflushed();
        u.writer = .{
            .http_protocol_output = request.connection.?.writer(),
            .state = framing,
            .writer = .{ .buffer = &.{}, .vtable = &.{ .drain = switch (framing) {
                .content_length => http.BodyWriter.contentLengthDrain,
                else => http.BodyWriter.chunkedDrain,
            } } },
        };
    }
    try request.connection.?.flush();
    // Without concurrency all of it is sent before the answer is read.
    u.task = u.io.concurrent(run, .{u}) catch null;
    if (u.task == null) {
        u.expect = false;
        u.run();
    }
}

/// Ends it, wherever it is; `whole` says whether all was sent.
pub fn stop(u: *Upload) void {
    if (u.task) |*task| task.cancel(u.io);
    u.task = null;
}

fn run(u: *Upload) void {
    if (u.send()) |_| {
        u.whole = true;
    } else |_| if (u.source_failed != null) {
        // The server waits for the rest, and `Client` for the server.
        u.request.connection.?.stream_reader.stream.shutdown(u.io, .both) catch {};
    }
}

/// A failed write is not noted: the answer, or its absence, says more.
fn send(u: *Upload) !void {
    if (u.expect) try u.awaitGo();
    if (u.body.bytes.len > 0) try u.write(u.body.bytes);
    for (u.body.pieces) |piece| switch (piece) {
        .bytes => |bytes| try u.write(bytes),
        .file => |f| {
            var done: u64 = 0;
            while (done < f.size) {
                const room = u.buffer[0..@min(u.buffer.len, f.size - done)];
                const n = f.file.readPositional(u.io, &.{room}, f.offset + done) catch |err|
                    return u.sourceFailed(err);
                if (n == 0) return u.sourceFailed(error.FileShrank);
                try u.write(room[0..n]);
                done += n;
            }
        },
        .stream => |s| {
            u.activity.consumed.store(true, .monotonic);
            var left = s.size;
            while (left != 0) {
                u.activity.reading.store(true, .monotonic);
                const got = s.reader.peekGreedy(1);
                u.activity.reading.store(false, .monotonic);
                const bytes = got catch |err| {
                    if (err == error.EndOfStream and left == null) break;
                    return u.sourceFailed(err);
                };
                const n: usize = @intCast(@min(bytes.len, left orelse bytes.len));
                try u.write(bytes[0..n]);
                s.reader.toss(n);
                if (left) |*l| l.* -= n;
            }
        },
    };
    try u.writer.end();
    try u.request.connection.?.flush();
    _ = u.activity.writes.fetchAdd(1, .monotonic);
}

fn awaitGo(u: *Upload) Io.Cancelable!void {
    const end = Io.Timestamp.now(u.io, .awake).addDuration(expect_for);
    while (true) {
        const left = Io.Timestamp.now(u.io, .awake).durationTo(end);
        if (left.nanoseconds <= 0) return;
        // It also says so of a wake-up for nothing.
        return u.go.waitTimeout(u.io, .{ .duration = .{ .raw = left, .clock = .awake } }) catch |err|
            switch (err) {
                error.Timeout => continue,
                error.Canceled => |e| e,
            };
    }
}

fn sourceFailed(u: *Upload, err: anyerror) error{SourceFailed} {
    if (err != error.Canceled) u.source_failed = err;
    return error.SourceFailed;
}

/// Writes in steps of the buffer's size, so that a large piece is seen to move.
fn write(u: *Upload, all: []const u8) Io.Writer.Error!void {
    var rest = all;
    while (rest.len > 0) {
        const bytes = rest[0..@min(rest.len, u.buffer.len)];
        try u.writer.writer.writeAll(bytes);
        try u.request.connection.?.flush();
        rest = rest[bytes.len..];
        u.sent += bytes.len;
        _ = u.activity.writes.fetchAdd(1, .monotonic);
        if (u.progress) |p| p.report(p.context, u.sent, u.body.size());
    }
}
