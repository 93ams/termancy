//! One HTTP/2 connection from the client's side (RFC 9113) as a state machine without any I/O:
//! `receive` takes the server's frames, `out` collects the bytes to send. `Connection` runs it
//! over a socket.
//!
//! The server is not trusted. What it can make this keep is bounded: each stream's data by its
//! window, headers by `Options.max_headers`, answers to its PING and SETTINGS by `max_queued`;
//! and frames that achieve nothing are counted (`max_idle`). There is no push and no priority.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const hpack = @import("hpack.zig");

const Session = @This();

gpa: Allocator,
options: Options,
/// Frames to send. Whoever sends them takes them out.
out: std.ArrayList(u8) = .empty,
streams: std.AutoArrayHashMapUnmanaged(u31, *Stream) = .empty,
next_id: u32 = 1,
decoder: hpack.Decoder = .{},
/// The start of a block of headers, until its last CONTINUATION.
block: std.ArrayList(u8) = .empty,
block_of: ?Head = null,
/// The server's.
settings: ?Settings = null,
/// What may still be sent, and received, on all streams together.
send_window: i64 = default_window,
receive_window: i64 = connection_window,
going_away: ?struct { last: u31, code: Code } = null,
/// Why the connection is over.
failure: ?Failure = null,
/// What the server said with a GOAWAY.
debug_buffer: [128]u8 = undefined,
debug_len: usize = 0,
/// Frames since `idle_since` that achieved nothing.
idle: u32 = 0,
idle_since: Io.Timestamp = .zero,
/// PINGs sent that were not answered.
pings: u32 = 0,

pub const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
pub const head_len = 9;
/// The largest frame received: the setting is left at what it is without one.
pub const max_frame = 1 << 14;

const default_window = (1 << 16) - 1;
const connection_window = 1 << 24;
const max_window = (1 << 31) - 1;
/// Data is not added to more than this.
const max_queued_data = 1 << 16;
/// With more to say than this, the server does not listen.
const max_queued = 1 << 18;
const max_idle = 1000;

pub const Options = struct {
    /// What a stream may receive before it is read, and so what it can take of memory.
    window: u31 = 1 << 20,
    /// The largest list of headers, counted as RFC 9113 does (6.5.2).
    max_headers: u32 = 1 << 16,
};

pub const Settings = struct {
    max_streams: u32 = std.math.maxInt(u32),
    window: u31 = default_window,
};

/// RFC 9113, 7.
pub const Code = enum(u32) {
    no_error,
    protocol_error,
    internal_error,
    flow_control_error,
    settings_timeout,
    stream_closed,
    frame_size_error,
    refused_stream,
    cancel,
    compression_error,
    connect_error,
    enhance_your_calm,
    inadequate_security,
    http_1_1_required,
    _,
};

pub const Failure = struct { code: Code, message: []const u8 };

const Type = enum(u8) {
    data,
    headers,
    priority,
    rst_stream,
    settings,
    push_promise,
    ping,
    goaway,
    window_update,
    continuation,
    _,
};

const flag_end_stream = 0x1;
const flag_ack = 0x1;
const flag_end_headers = 0x4;
const flag_padded = 0x8;
const flag_priority = 0x20;

pub const Head = struct {
    len: u24,
    type: Type,
    flags: u8 = 0,
    id: u31 = 0,

    pub fn parse(bytes: *const [head_len]u8) Head {
        return .{
            .len = std.mem.readInt(u24, bytes[0..3], .big),
            .type = @fromBackingInt(bytes[3]),
            .flags = bytes[4],
            .id = @truncate(std.mem.readInt(u32, bytes[5..9], .big)),
        };
    }

    pub fn write(h: Head) [head_len]u8 {
        var bytes: [head_len]u8 = undefined;
        std.mem.writeInt(u24, bytes[0..3], h.len, .big);
        bytes[3] = @backingInt(h.type);
        bytes[4] = h.flags;
        std.mem.writeInt(u32, bytes[5..9], h.id, .big);
        return bytes;
    }
};

/// A request and its answer.
pub const Stream = struct {
    id: u31,
    /// Of `head` and `trailers`.
    arena: std.heap.ArenaAllocator,
    /// The answer's, without `:status`; null until they are there.
    head: ?[]const Header = null,
    status: u16 = 0,
    /// Those after the data, or null; there are none after `ended`.
    trailers: ?[]const Header = null,
    /// Received and not read: from `seek` on.
    data: std.ArrayList(u8) = .empty,
    seek: usize = 0,
    /// The server has sent all.
    ended: bool = false,
    /// So has this side.
    finished: bool = false,
    /// Over before its end, and why.
    reset: ?Reset = null,
    send_window: i64,
    receive_window: i64,
    /// Read since the server was last told that it may send more.
    read_bytes: u32 = 0,

    pub const Reset = struct {
        code: Code,
        /// What was wrong with the server's frames; empty when the server ended it.
        message: []const u8 = "",
        /// The server did nothing with it, and says so: it can be sent again.
        unprocessed: bool = false,
    };

    pub fn unread(s: *const Stream) []const u8 {
        return s.data.items[s.seek..];
    }

    fn isOver(s: *const Stream) bool {
        return s.reset != null or (s.ended and s.finished);
    }
};

pub const Error = Allocator.Error || error{
    /// `failure` says why. What is in `out` then is still worth sending.
    Broken,
};

pub fn init(gpa: Allocator, options: Options) Allocator.Error!Session {
    var s: Session = .{ .gpa = gpa, .options = options };
    errdefer s.out.deinit(gpa);
    try s.out.appendSlice(gpa, preface);
    var settings: [3 * 6]u8 = undefined;
    for ([_][2]u32{
        .{ 2, 0 }, // no push
        .{ 4, options.window },
        .{ 6, options.max_headers },
    }, 0..) |setting, i| {
        std.mem.writeInt(u16, settings[6 * i ..][0..2], @intCast(setting[0]), .big);
        std.mem.writeInt(u32, settings[6 * i ..][2..6], setting[1], .big);
    }
    try s.frame(.{ .len = settings.len, .type = .settings }, &settings);
    try s.credit(0, connection_window - default_window);
    return s;
}

/// The streams must have been closed.
pub fn deinit(s: *Session) void {
    std.debug.assert(s.streams.count() == 0);
    s.streams.deinit(s.gpa);
    s.block.deinit(s.gpa);
    s.out.deinit(s.gpa);
    s.* = undefined;
}

// -- What is sent --------------------------------------------------------------------------

fn frame(s: *Session, head: Head, payload: []const u8) Allocator.Error!void {
    try s.out.ensureUnusedCapacity(s.gpa, head_len + payload.len);
    s.out.appendSliceAssumeCapacity(&head.write());
    s.out.appendSliceAssumeCapacity(payload);
}

fn numberFrame(s: *Session, kind: Type, id: u31, number: u32) Allocator.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, number, .big);
    try s.frame(.{ .len = 4, .type = kind, .id = id }, &bytes);
}

fn credit(s: *Session, id: u31, bytes: u31) Allocator.Error!void {
    try s.numberFrame(.window_update, id, bytes);
}

/// A header to send, and whether to keep it out of every table on the way.
pub const Field = struct { name: []const u8, value: []const u8, secret: bool = false };

pub const OpenError = Allocator.Error || error{
    /// As many streams are open as the server takes; wait for one to end.
    Full,
    /// This connection takes no more: make another.
    GoingAway,
};

/// Starts a stream with its headers, the pseudo-headers first, names in lower case. `close` it.
pub fn open(s: *Session, fields: []const Field) OpenError!*Stream {
    if (s.failure != null or s.going_away != null or s.next_id > std.math.maxInt(u31))
        return error.GoingAway;
    const settings = s.settings orelse Settings{};
    var active: u32 = 0;
    for (s.streams.values()) |other| active += @intFromBool(!other.isOver());
    if (active >= settings.max_streams) return error.Full;

    var block: Io.Writer.Allocating = .init(s.gpa);
    defer block.deinit();
    if (s.next_id == 1) block.writer.writeAll(hpack.no_table) catch return error.OutOfMemory;
    for (fields) |f| hpack.encode(
        &block.writer,
        .{ .name = f.name, .value = f.value },
        f.secret,
    ) catch return error.OutOfMemory;

    const stream = try s.gpa.create(Stream);
    errdefer s.gpa.destroy(stream);
    const id: u31 = @intCast(s.next_id);
    stream.* = .{
        .id = id,
        .arena = .init(s.gpa),
        .send_window = settings.window,
        .receive_window = s.options.window,
    };
    var rest = block.written();
    const frames = rest.len / max_frame + 1;
    // Half a block would break the connection.
    try s.out.ensureUnusedCapacity(s.gpa, rest.len + frames * head_len);
    try s.streams.put(s.gpa, id, stream);
    s.next_id += 2;
    var kind: Type = .headers;
    while (true) {
        const len = @min(rest.len, max_frame);
        const last = len == rest.len;
        s.frame(.{
            .len = @intCast(len),
            .type = kind,
            .flags = if (last) flag_end_headers else 0,
            .id = id,
        }, rest[0..len]) catch unreachable; // there is room
        if (last) return stream;
        rest = rest[len..];
        kind = .continuation;
    }
}

/// Sends what the windows and the queue have room for, and returns how much of `bytes` that
/// was; with all of it, and `end`, this side is finished.
pub fn send(s: *Session, stream: *Stream, bytes: []const u8, end: bool) Allocator.Error!usize {
    if (s.failure != null or stream.reset != null or stream.finished) return bytes.len;
    const room = @min(s.send_window, stream.send_window, max_queued_data -|
        @as(i64, @intCast(s.out.items.len)));
    const len: usize = @min(bytes.len, @as(usize, @intCast(@max(0, room))));
    if (len == 0 and !(end and bytes.len == 0)) return 0;
    var rest = bytes[0..len];
    const frames = len / max_frame + 1;
    try s.out.ensureUnusedCapacity(s.gpa, len + frames * head_len);
    while (true) {
        const now = rest[0..@min(rest.len, max_frame)];
        rest = rest[now.len..];
        const last = end and rest.len == 0 and len == bytes.len;
        s.frame(.{
            .len = @intCast(now.len),
            .type = .data,
            .flags = if (last) flag_end_stream else 0,
            .id = stream.id,
        }, now) catch unreachable; // there is room
        if (last) stream.finished = true;
        if (rest.len == 0) break;
    }
    s.send_window -= @intCast(len);
    stream.send_window -= @intCast(len);
    s.idle = 0;
    return len;
}

/// Drops the first `len` bytes of `stream.unread`, and lets the server send as many more.
pub fn read(s: *Session, stream: *Stream, len: usize) Allocator.Error!void {
    stream.seek += len;
    if (stream.seek == stream.data.items.len) {
        stream.data.clearRetainingCapacity();
        stream.seek = 0;
    }
    try s.didRead(stream, len);
}

fn didRead(s: *Session, stream: *Stream, len: usize) Allocator.Error!void {
    stream.read_bytes += @intCast(len);
    if (stream.read_bytes < s.options.window / 2 or stream.ended or stream.reset != null) return;
    try s.credit(stream.id, @intCast(stream.read_bytes));
    stream.receive_window += stream.read_bytes;
    stream.read_bytes = 0;
}

/// Forgets the stream; one that is not over is canceled.
pub fn close(s: *Session, stream: *Stream) void {
    // Without memory for it, the server goes on sending to a stream that is ignored.
    if (!stream.isOver() and s.failure == null)
        s.numberFrame(.rst_stream, stream.id, @backingInt(Code.cancel)) catch {};
    _ = s.streams.swapRemove(stream.id);
    stream.data.deinit(s.gpa);
    stream.arena.deinit();
    s.gpa.destroy(stream);
}

/// Asks the server for a sign of life; `pings` falls to zero when it comes.
pub fn ping(s: *Session) Allocator.Error!void {
    try s.frame(.{ .len = 8, .type = .ping }, "termancy");
    s.pings += 1;
}

/// Says that the connection is over, for `code`. Nothing more is received.
pub fn fail(s: *Session, code: Code, message: []const u8) error{Broken} {
    if (s.failure != null) return error.Broken;
    s.failure = .{ .code = code, .message = message };
    var bytes: [8]u8 = @splat(0); // no stream of the server's was seen
    std.mem.writeInt(u32, bytes[4..], @backingInt(code), .big);
    s.frame(.{ .len = 8, .type = .goaway }, &bytes) catch {};
    return error.Broken;
}

/// What a GOAWAY of the server's said besides its code, not to be trusted.
pub fn debug(s: *const Session) []const u8 {
    return s.debug_buffer[0..s.debug_len];
}

// -- What is received ----------------------------------------------------------------------

/// Whether a frame may be read at all, before its payload is.
pub fn check(s: *Session, head: Head) Error!void {
    if (s.settings == null and head.type != .settings)
        return s.fail(.protocol_error, "the server does not speak HTTP/2");
    if (head.len > max_frame) return s.fail(.frame_size_error, "a frame is too large");
}

/// One frame, `check`ed, whose payload is `head.len` bytes. After an error there is no other.
pub fn receive(s: *Session, head: Head, payload: []const u8, now: Io.Timestamp) Error!void {
    if (s.failure != null) return error.Broken;
    try s.check(head);
    if (s.block_of) |of| if (head.type != .continuation or head.id != of.id)
        return s.fail(.protocol_error, "a frame within a block of headers");
    if (s.idle_since.durationTo(now).nanoseconds >= std.time.ns_per_s) {
        s.idle = 0;
        s.idle_since = now;
    }
    switch (head.type) {
        .data => try s.receiveData(head, payload),
        .headers => {
            const content = try s.unpadded(head, payload);
            const skip: usize = if (head.flags & flag_priority != 0) 5 else 0;
            if (content.len < skip) return s.fail(.frame_size_error, "a HEADERS frame is short");
            try s.expectOwn(head.id);
            s.block.clearRetainingCapacity();
            s.block_of = head;
            try s.addToBlock(head, content[skip..]);
        },
        .continuation => {
            if (s.block_of == null) return s.fail(.protocol_error, "a CONTINUATION of nothing");
            try s.didNothing();
            try s.addToBlock(head, payload);
        },
        .rst_stream => {
            if (payload.len != 4) return s.fail(.frame_size_error, "a RST_STREAM is not one");
            try s.expectOwn(head.id);
            const stream = s.streams.get(head.id) orelse return s.didNothing();
            // After all of the answer: it wants no more of the request.
            if (stream.ended or stream.reset != null) {
                stream.finished = true;
                return s.didNothing();
            }
            const code: Code = @fromBackingInt(std.mem.readInt(u32, payload[0..4], .big));
            stream.reset = .{ .code = code, .unprocessed = code == .refused_stream };
        },
        .settings => try s.receiveSettings(head, payload),
        .push_promise => return s.fail(.protocol_error, "a push, which was not allowed"),
        .ping => {
            if (payload.len != 8) return s.fail(.frame_size_error, "a PING is not one");
            if (head.id != 0) return s.fail(.protocol_error, "a PING on a stream");
            if (head.flags & flag_ack != 0) {
                s.pings = 0;
            } else {
                try s.frame(.{ .len = 8, .type = .ping, .flags = flag_ack }, payload);
            }
            try s.didNothing();
        },
        .goaway => {
            if (payload.len < 8) return s.fail(.frame_size_error, "a GOAWAY is short");
            if (head.id != 0) return s.fail(.protocol_error, "a GOAWAY on a stream");
            const last: u31 = @truncate(std.mem.readInt(u32, payload[0..4], .big));
            const code: Code = @fromBackingInt(std.mem.readInt(u32, payload[4..8], .big));
            s.going_away = .{ .last = last, .code = code };
            s.debug_len = @min(payload.len - 8, s.debug_buffer.len);
            @memcpy(s.debug_buffer[0..s.debug_len], payload[8..][0..s.debug_len]);
            for (s.streams.values()) |stream| {
                if (stream.id > last and stream.reset == null and !stream.ended)
                    stream.reset = .{ .code = .refused_stream, .unprocessed = true };
            }
            try s.didNothing();
        },
        .window_update => {
            if (payload.len != 4) return s.fail(.frame_size_error, "a WINDOW_UPDATE is not one");
            const more: u31 = @truncate(std.mem.readInt(u32, payload[0..4], .big));
            try s.didNothing();
            if (head.id == 0) {
                s.send_window += more;
                if (more == 0) return s.fail(.protocol_error, "a WINDOW_UPDATE of nothing");
                if (s.send_window > max_window)
                    return s.fail(.flow_control_error, "a window is too large");
                return;
            }
            try s.expectOwn(head.id);
            const stream = s.streams.get(head.id) orelse return;
            stream.send_window += more;
            if (more == 0) return s.refuse(stream, .protocol_error, "a WINDOW_UPDATE of nothing");
            if (stream.send_window > max_window)
                return s.refuse(stream, .flow_control_error, "a window is too large");
        },
        .priority => {
            if (head.id == 0) return s.fail(.protocol_error, "a PRIORITY of no stream");
            try s.didNothing();
        },
        _ => try s.didNothing(),
    }
}

/// Counts a frame that brought nothing further.
fn didNothing(s: *Session) error{Broken}!void {
    s.idle += 1;
    if (s.idle > max_idle) return s.fail(.enhance_your_calm, "too many frames for nothing");
    if (s.out.items.len > max_queued)
        return s.fail(.enhance_your_calm, "the server asks, and does not read the answers");
}

/// Ends one stream, and tells the server.
fn refuse(s: *Session, stream: *Stream, code: Code, message: []const u8) Allocator.Error!void {
    if (stream.reset != null) return;
    stream.reset = .{ .code = code, .message = message };
    try s.numberFrame(.rst_stream, stream.id, @backingInt(code));
}

/// A connection error unless `id` is of a stream that was opened here, if closed since.
fn expectOwn(s: *Session, id: u31) error{Broken}!void {
    if (id % 2 == 0 or id >= s.next_id)
        return s.fail(.protocol_error, "a frame on a stream that there is not");
}

fn unpadded(s: *Session, head: Head, payload: []const u8) error{Broken}![]const u8 {
    if (head.flags & flag_padded == 0) return payload;
    if (payload.len == 0 or payload[0] >= payload.len)
        return s.fail(.protocol_error, "a frame has more padding than bytes");
    return payload[1 .. payload.len - payload[0]];
}

fn receiveData(s: *Session, head: Head, payload: []const u8) Error!void {
    const content = try s.unpadded(head, payload);
    try s.expectOwn(head.id);
    if (payload.len > s.receive_window)
        return s.fail(.flow_control_error, "more data than the connection's window");
    // What is kept is bounded by the streams' windows; this one is only never to run out.
    s.receive_window -= @intCast(payload.len);
    if (s.receive_window < connection_window / 2) {
        try s.credit(0, @intCast(connection_window - s.receive_window));
        s.receive_window = connection_window;
    }
    const end = head.flags & flag_end_stream != 0;
    const stream = s.streams.get(head.id) orelse return s.didNothing();
    if (stream.reset != null) return s.didNothing();
    if (stream.ended) return s.fail(.stream_closed, "data after the end of an answer");
    if (stream.head == null)
        return s.refuse(stream, .protocol_error, "data before an answer's headers");
    if (payload.len > stream.receive_window)
        return s.refuse(stream, .flow_control_error, "more data than a stream's window");
    if (content.len == 0 and !end) try s.didNothing() else s.idle = 0;
    stream.receive_window -= @intCast(payload.len);
    if (stream.seek > stream.data.items.len / 2) {
        const left = stream.unread().len;
        @memmove(stream.data.items[0..left], stream.data.items[stream.seek..]);
        stream.data.shrinkRetainingCapacity(left);
        stream.seek = 0;
    }
    try stream.data.appendSlice(s.gpa, content);
    stream.ended = end;
    try s.didRead(stream, payload.len - content.len);
}

fn receiveSettings(s: *Session, head: Head, payload: []const u8) Error!void {
    if (head.id != 0) return s.fail(.protocol_error, "SETTINGS on a stream");
    if (head.flags & flag_ack != 0) {
        if (payload.len != 0) return s.fail(.frame_size_error, "an answer to SETTINGS has some");
        if (s.settings == null)
            return s.fail(.protocol_error, "the server does not speak HTTP/2");
        return s.didNothing();
    }
    if (payload.len % 6 != 0) return s.fail(.frame_size_error, "SETTINGS are cut off");
    const old = s.settings orelse Settings{};
    var new = old;
    var rest = payload;
    while (rest.len > 0) : (rest = rest[6..]) {
        const value = std.mem.readInt(u32, rest[2..6], .big);
        switch (std.mem.readInt(u16, rest[0..2], .big)) {
            2 => if (value != 0) return s.fail(.protocol_error, "a server's setting allows push"),
            3 => new.max_streams = value,
            4 => new.window = std.math.cast(u31, value) orelse
                return s.fail(.flow_control_error, "a setting's window is too large"),
            // Frames here are no larger than every server takes.
            5 => if (value < max_frame or value >= 1 << 24)
                return s.fail(.protocol_error, "a setting's frame size is not one"),
            else => {}, // the table's size among them: `encode` has none
        }
    }
    s.settings = new;
    const change = @as(i64, new.window) - old.window;
    if (change != 0) for (s.streams.values()) |stream| {
        stream.send_window += change;
        if (stream.send_window > max_window)
            return s.fail(.flow_control_error, "a setting makes a window too large");
    };
    try s.frame(.{ .len = 0, .type = .settings, .flags = flag_ack }, "");
    try s.didNothing();
}

fn addToBlock(s: *Session, head: Head, bytes: []const u8) Error!void {
    if (s.block.items.len + bytes.len > s.options.max_headers)
        return s.fail(.enhance_your_calm, "the headers are too large");
    try s.block.appendSlice(s.gpa, bytes);
    if (head.flags & flag_end_headers == 0) return;
    const of = s.block_of.?;
    s.block_of = null;
    var scratch: std.heap.ArenaAllocator = .init(s.gpa);
    defer scratch.deinit();
    const fields = s.decoder.decode(
        scratch.allocator(),
        s.block.items,
        s.options.max_headers,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHpack => return s.fail(.compression_error, "the headers cannot be read"),
    };
    const stream = s.streams.get(of.id) orelse return s.didNothing();
    if (stream.reset != null) return s.didNothing();
    if (stream.ended) return s.fail(.stream_closed, "headers after the end of an answer");
    if (fields.cut) return s.refuse(stream, .cancel, "the headers are too large");
    const end = of.flags & flag_end_stream != 0;
    const is_trailer = stream.head != null;
    const status = statusOf(fields.list, is_trailer) catch
        return s.refuse(stream, .protocol_error, "the headers are not an answer's");
    if (is_trailer) {
        if (!end) return s.refuse(stream, .protocol_error, "headers amid the data");
        stream.trailers = try copy(stream.arena.allocator(), fields.list);
    } else {
        if (status < 200) {
            if (end) return s.refuse(stream, .protocol_error, "an interim answer is the last");
            return s.didNothing();
        }
        stream.head = try copy(stream.arena.allocator(), fields.list[1..]);
        stream.status = status;
    }
    s.idle = 0;
    stream.ended = end;
}

/// The status in the headers of an answer, which must be the one pseudo-header, and first;
/// 0 for trailers, which have none (8.1.1, 8.2, and 8.3).
fn statusOf(list: []const Header, is_trailer: bool) error{Malformed}!u16 {
    var status: u16 = 0;
    var rest = list;
    if (!is_trailer) {
        if (list.len == 0 or !std.mem.eql(u8, list[0].name, ":status")) return error.Malformed;
        const text = list[0].value;
        if (text.len != 3) return error.Malformed;
        for (text) |c| if (!std.ascii.isDigit(c)) return error.Malformed;
        status = std.fmt.parseInt(u16, text, 10) catch unreachable;
        if (status < 100) return error.Malformed;
        rest = list[1..];
    }
    for (rest) |h| {
        if (h.name.len == 0) return error.Malformed;
        for (h.name) |c| switch (c) {
            0...0x20, 'A'...'Z', 0x7f...0xff, ':' => return error.Malformed,
            else => {},
        };
        if (std.mem.findAny(u8, h.value, "\x00\r\n") != null) return error.Malformed;
        for ([_][]const u8{
            "connection", "proxy-connection", "keep-alive", "transfer-encoding", "upgrade",
        }) |name| if (std.mem.eql(u8, h.name, name)) return error.Malformed;
    }
    return status;
}

fn copy(arena: Allocator, list: []const Header) Allocator.Error![]const Header {
    const out = try arena.alloc(Header, list.len);
    for (list, out) |h, *to| to.* = .{
        .name = try arena.dupe(u8, h.name),
        .value = try arena.dupe(u8, h.value),
    };
    return out;
}
