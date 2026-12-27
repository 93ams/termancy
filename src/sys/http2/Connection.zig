//! A `Session` over a `Transport`, for any number of tasks at once. Two tasks of its own keep it
//! going: one receives, which never waits for anything but the server, and one sends what the
//! others queue. So a server that sends and waits for us to read cannot stop both sides, and a
//! caller that is canceled leaves no half of a frame behind.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Session = @import("Session.zig");
const Transport = @import("Transport.zig");
const Stream = Session.Stream;

const Connection = @This();

gpa: Allocator,
io: Io,
transport: Transport,
options: Options,
/// Guards all that follows, and every `Stream`.
mutex: Io.Mutex = .init,
session: Session,
/// Something came, went, or ended.
changed: Io.Condition = .init,
/// There is something to send.
wanted: Io.Condition = .init,
/// What broke the transport, if it was that.
cause: ?anyerror = null,
/// Nothing more is received or sent.
over: bool = false,
received_at: Io.Timestamp,
pinged_at: Io.Timestamp = .zero,
/// The first bytes are out. Before that there may be no connection: a `sys.Proxy` makes it when
/// it sees them.
started: Io.Event = .unset,
sent_all: Io.Event = .unset,
receiving: Io.Future(void),
sending: Io.Future(void),

pub const Options = struct {
    session: Session.Options = .{},
    /// While streams are open, ask the server for a sign of life when it was silent for so
    /// long, and give up when none comes for `keepalive_timeout`. Many servers close the
    /// connection of a client that asks more often than every five minutes.
    keepalive: ?Io.Duration = null,
    keepalive_timeout: Io.Duration = .fromSeconds(20),
};

pub const InitError = Allocator.Error || Io.ConcurrentError;

/// Takes `transport` over, also when it fails. `deinit` it.
pub fn init(
    gpa: Allocator,
    io: Io,
    transport: Transport,
    options: Options,
) InitError!*Connection {
    errdefer transport.vtable.deinit(transport.context);
    const c = try gpa.create(Connection);
    errdefer gpa.destroy(c);
    c.* = .{
        .gpa = gpa,
        .io = io,
        .transport = transport,
        .options = options,
        .session = try .init(gpa, options.session),
        .received_at = .now(io, .awake),
        .receiving = undefined,
        .sending = undefined,
    };
    errdefer c.session.deinit();
    c.sending = try io.concurrent(sendAll, .{c});
    errdefer c.sending.cancel(io);
    c.receiving = try io.concurrent(receiveAll, .{c});
    return c;
}

/// The streams must have been closed. Takes a second at most to say goodbye.
pub fn deinit(c: *Connection) void {
    const io = c.io;
    c.mutex.lockUncancelable(io);
    _ = c.session.fail(.no_error, "") catch {};
    c.wanted.signal(io);
    const may_send = c.cause == null;
    c.mutex.unlock(io);
    if (may_send) c.sent_all.waitTimeout(io, .{ .duration = .{
        .raw = .fromSeconds(1),
        .clock = .awake,
    } }) catch |err| if (err == error.Canceled) io.recancel();
    c.sending.cancel(io);
    c.receiving.cancel(io);
    c.transport.vtable.deinit(c.transport.context);
    c.session.deinit();
    c.gpa.destroy(c);
}

pub const Error = error{
    /// `timeout` was over.
    Timeout,
    /// The connection is over: `failure`.
    Broken,
    /// This stream is: `Stream.reset`.
    Reset,
} || Allocator.Error || Io.Cancelable;

/// Whether a stream may be started here.
pub fn isOpen(c: *Connection) bool {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    if (c.over or c.cause != null) return false;
    return c.session.failure == null and c.session.going_away == null;
}

/// Starts a stream, once the server takes another. `close` it.
pub fn open(
    c: *Connection,
    fields: []const Session.Field,
    timeout: Io.Timeout,
) (Error || error{GoingAway})!*Stream {
    const deadline = timeout.toDeadline(c.io);
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);
    while (true) {
        if (c.over or c.cause != null) return error.GoingAway;
        const stream = c.session.open(fields) catch |err| switch (err) {
            error.Full => {
                try c.changed.waitTimeout(c.io, &c.mutex, deadline);
                continue;
            },
            else => |e| return e,
        };
        c.wanted.signal(c.io);
        return stream;
    }
}

/// Sends `bytes`, and with `end` that they are the last, as fast as the server takes them.
/// Returns false when it has answered already and wants no more.
pub fn send(
    c: *Connection,
    stream: *Stream,
    bytes: []const u8,
    end: bool,
    timeout: Io.Timeout,
) Error!bool {
    const deadline = timeout.toDeadline(c.io);
    var rest = bytes;
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);
    while (true) {
        if (stream.ended) return false;
        try c.expectGoing(stream);
        if (c.cause != null) return error.Broken;
        const sent = try c.session.send(stream, rest, end);
        rest = rest[sent..];
        if (sent > 0 or rest.len == 0) c.wanted.signal(c.io);
        if (rest.len == 0) return true;
        try c.changed.waitTimeout(c.io, &c.mutex, deadline);
    }
}

/// Waits until the headers of the answer are there: `Stream.head`.
pub fn waitHead(c: *Connection, stream: *Stream, timeout: Io.Timeout) Error!void {
    const deadline = timeout.toDeadline(c.io);
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);
    while (stream.head == null) {
        try c.expectGoing(stream);
        try c.changed.waitTimeout(c.io, &c.mutex, deadline);
    }
}

/// Waits for data, and takes as much as there is and `buffer` holds; 0 at the end, when
/// `Stream.trailers` are there.
pub fn read(c: *Connection, stream: *Stream, buffer: []u8, timeout: Io.Timeout) Error!usize {
    const deadline = timeout.toDeadline(c.io);
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);
    while (true) {
        const unread = stream.unread();
        if (unread.len > 0) {
            const len = @min(unread.len, buffer.len);
            @memcpy(buffer[0..len], unread[0..len]);
            try c.session.read(stream, len);
            if (c.session.out.items.len > 0) c.wanted.signal(c.io);
            return len;
        }
        if (stream.ended) return 0;
        try c.expectGoing(stream);
        try c.changed.waitTimeout(c.io, &c.mutex, deadline);
    }
}

/// Forgets the stream, and cancels it unless it is over.
pub fn close(c: *Connection, stream: *Stream) void {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    c.session.close(stream);
    c.wanted.signal(c.io);
    // Another may be waiting to start.
    c.changed.broadcast(c.io);
}

/// Why the connection is over, in words, or null if it is not known; `buffer` is for some.
pub fn failure(c: *Connection, buffer: []u8) ?[]const u8 {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    if (c.session.failure) |f| if (f.message.len > 0) return f.message;
    if (c.session.going_away) |gone| {
        const said = c.session.debug();
        const code = std.enums.tagName(Session.Code, gone.code) orelse "an unknown error";
        return std.fmt.bufPrint(buffer, "the server ended the connection: {s}{s}{s}", .{
            code, if (said.len > 0) ": " else "", said,
        }) catch "the server ended the connection";
    }
    const cause = c.cause orelse return null;
    return switch (cause) {
        error.EndOfStream => "the server closed the connection",
        error.ConnectionResetByPeer, error.SocketUnconnected => "the server broke off the connection",
        error.ClientCertificateRequired => "the server wants a client certificate",
        error.ClientCertificateRefused => "the server refused the client's certificate",
        else => std.fmt.bufPrint(buffer, "the connection failed ({t})", .{cause}) catch null,
    };
}

fn expectGoing(c: *const Connection, stream: *const Stream) error{ Broken, Reset }!void {
    if (stream.reset != null) return error.Reset;
    if (c.over or c.session.failure != null) return error.Broken;
}

// -- The two tasks -------------------------------------------------------------------------

fn receiveAll(c: *Connection) void {
    const io = c.io;
    c.started.wait(io) catch return; // `deinit`
    const cause = while (true) c.receiveOne() catch |err| break err;
    c.mutex.lockUncancelable(io);
    defer c.mutex.unlock(io);
    if (cause == error.ReadFailed or cause == error.EndOfStream) {
        if (c.cause == null)
            c.cause = c.transport.vtable.cause(c.transport.context) orelse cause;
        c.over = true;
    } else if (cause == error.OutOfMemory) {
        c.session.fail(.internal_error, "out of memory") catch {};
    }
    c.changed.broadcast(io);
    c.wanted.signal(io);
}

fn receiveOne(c: *Connection) (Session.Error || Io.Reader.Error)!void {
    const io = c.io;
    const r = c.transport.reader;
    while (r.bufferedLen() < Session.head_len) try c.transport.vtable.fill(c.transport.context);
    const head: Session.Head = .parse(r.buffered()[0..Session.head_len]);
    {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        try c.session.check(head);
    }
    const whole = Session.head_len + @as(usize, head.len);
    while (r.bufferedLen() < whole) try c.transport.vtable.fill(c.transport.context);
    c.mutex.lockUncancelable(io);
    defer c.mutex.unlock(io);
    c.received_at = .now(io, .awake);
    try c.session.receive(head, r.buffered()[Session.head_len..whole], c.received_at);
    r.toss(whole);
    c.changed.broadcast(io);
    if (c.session.out.items.len > 0) c.wanted.signal(io);
}

fn sendAll(c: *Connection) void {
    const io = c.io;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(c.gpa);
    c.mutex.lockUncancelable(io);
    defer {
        c.over = true;
        c.changed.broadcast(io);
        c.mutex.unlock(io);
        c.started.set(io);
        c.sent_all.set(io);
    }
    while (true) {
        while (c.session.out.items.len == 0 and !c.over and c.session.failure == null) {
            const deadline = c.keepAlive() catch |err| {
                c.session.fail(.internal_error, @errorName(err)) catch {};
                break;
            };
            // `keepAlive` may have added something.
            if (c.session.out.items.len > 0) break;
            c.wanted.waitTimeout(io, &c.mutex, deadline) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
        }
        if (c.over) return;
        const is_last = c.session.failure != null;
        std.mem.swap(std.ArrayList(u8), &bytes, &c.session.out);
        c.mutex.unlock(io);
        const result = c.transport.vtable.write(c.transport.context, bytes.items);
        c.started.set(io);
        if (is_last) if (result) |_| c.transport.vtable.finish(c.transport.context) else |_| {};
        c.mutex.lockUncancelable(io);
        bytes.clearRetainingCapacity();
        if (result) |_| {} else |err| {
            if (c.cause == null)
                c.cause = c.transport.vtable.cause(c.transport.context) orelse err;
            c.changed.broadcast(io);
            // A server may answer and close without reading all: what it said is still read.
            const until = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(1));
            const deadline: Io.Timeout = .{ .deadline = until.withClock(.awake) };
            while (!c.over) c.changed.waitTimeout(io, &c.mutex, deadline) catch return;
            return;
        }
        if (is_last) return;
        c.changed.broadcast(io); // there is room again
    }
}

/// Asks for a sign of life when it is time to, and says when to look again.
fn keepAlive(c: *Connection) error{ OutOfMemory, Broken }!Io.Timeout {
    const interval = c.options.keepalive orelse return .none;
    // Woken when a stream starts.
    if (c.session.streams.count() == 0) return .none;
    const now: Io.Timestamp = .now(c.io, .awake);
    if (c.session.pings > 0) {
        const until = c.pinged_at.addDuration(c.options.keepalive_timeout);
        if (now.nanoseconds >= until.nanoseconds)
            return c.session.fail(.no_error, "the server gives no sign of life");
        return .{ .deadline = until.withClock(.awake) };
    }
    const until = c.received_at.addDuration(interval);
    if (now.nanoseconds < until.nanoseconds) return .{ .deadline = until.withClock(.awake) };
    try c.session.ping();
    c.pinged_at = now;
    return .{ .deadline = now.addDuration(c.options.keepalive_timeout).withClock(.awake) };
}
