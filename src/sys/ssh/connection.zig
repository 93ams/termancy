//! SSH's connection layer (RFC 4254), for either side: channels, their windows (flow
//! control), and what arrives on them. One task reads the connection and hands each
//! message to `Mux.dispatch`; the tasks using channels wait on what it delivers (or, with
//! `Mux.pump`, the only task there is does both). A channel belongs to whoever made it, who frees it once it is `closed` (by then the
//! table no longer holds it).

const std = @import("std");
const Io = std.Io;
const wire = @import("wire.zig");
const transport = @import("transport.zig");
const Transport = transport.Transport;
const Outbox = @import("Outbox.zig");
const withTimeout = @import("../distribution/download.zig").withTimeout;
const msg = transport.msg;

/// Our window: what the other side may send before we ask for more.
pub const window_size = 2 * 1024 * 1024;
pub const max_packet = 32 * 1024;
/// The most of it that `Channel.next` hands over at once.
const max_event = 256 * 1024;
/// The channels a connection has at once unless told otherwise. One whose data nobody takes
/// holds a window of it, which with the room a list grows by is about 3 MiB.
pub const default_max_channels = 64;

/// A terminal's size, in cells.
pub const Size = struct { width: u16, height: u16 };

/// What arrives on a channel.
pub const Event = union(enum) {
    /// Data (valid until the next `next`).
    data: []const u8,
    /// Extended data: standard error (valid until the next `next`).
    stderr: []const u8,
    /// A server's session: the terminal changed size.
    resize: Size,
    /// A server's session: a signal (`INT`, `TERM`, ...).
    signal: []const u8,
    /// No more data will come.
    eof,
    /// The time given to `next` passed.
    timeout,
    /// The channel (or the connection) is gone.
    closed,
};

pub const Channel = struct {
    mux: *Mux,
    local_id: u32 = 0,
    remote_id: u32 = 0,
    /// What we may still send.
    remote_window: u64 = 0,
    remote_max_packet: u32 = 0,
    /// What they may still send before we adjust.
    local_window: u32 = window_size,
    /// Opened by this side and not answered yet.
    opening: bool = false,
    /// Opened by the other side and not confirmed yet: what they send for it is dropped, as
    /// they cannot know its number, so its owner may still take it back (`Mux.drop`).
    accepting: bool = false,
    inbox: std.ArrayList(u8) = .empty,
    errbox: std.ArrayList(u8) = .empty,
    taken: std.ArrayList(u8) = .empty,
    /// Signaled when any of what follows changes, or data or window arrives. A channel's own:
    /// a busy one wakes nobody else.
    changed: Io.Condition = .init,
    /// The next one of the list that `Mux.closeAll` gives.
    next_closed: ?*Channel = null,
    resize: ?Size = null,
    signal: ?[]const u8 = null,
    /// The exit status the server sent for the command.
    exit_status: ?u32 = null,
    /// The answer to the request last sent wanting one; null while it is awaited.
    reply: ?bool = null,
    eof: bool = false,
    eof_seen: bool = false,
    /// They closed it, refused it, or the connection ended.
    closed: bool = false,
    /// They refused to open it.
    refused: bool = false,
    sent_eof: bool = false,
    sent_close: bool = false,
    /// Held from the check that the channel is still open to the message's sending: one
    /// sent after our CLOSE would reach the next channel given the same number.
    sending: Io.Mutex = .init,
    /// Close once both sides sent EOF (forwarded connections).
    close_after_eof: bool = false,

    pub fn deinit(c: *Channel) void {
        const gpa = c.mux.gpa;
        c.inbox.deinit(gpa);
        c.errbox.deinit(gpa);
        c.taken.deinit(gpa);
    }

    /// Whether `next` will say `.closed`, once it has given what came before.
    pub fn isClosed(c: *Channel) bool {
        c.mux.lock.lockUncancelable(c.mux.io);
        defer c.mux.lock.unlock(c.mux.io);
        return c.closed;
    }

    /// Waits for data, an event, or the end, at most until `timeout`.
    pub fn next(c: *Channel, timeout: Io.Timeout) Io.Cancelable!Event {
        var adjust: u32 = 0;
        const event = try c.take(timeout, &adjust);
        // Sent once the lock is let go: sending may wait while keys change.
        if (adjust > 0) {
            var b: [9]u8 = undefined;
            b[0] = msg.channel_window_adjust;
            std.mem.writeInt(u32, b[1..5], c.remote_id, .big);
            std.mem.writeInt(u32, b[5..9], adjust, .big);
            c.send(&b) catch |err| if (err == error.Canceled) c.mux.io.recancel();
        }
        return event;
    }

    fn take(c: *Channel, timeout: Io.Timeout, adjust: *u32) Io.Cancelable!Event {
        const m = c.mux;
        try m.lock.lock(m.io);
        defer m.lock.unlock(m.io);
        const deadline = timeout.toDeadline(m.io);
        while (true) {
            if (c.resize) |size| {
                c.resize = null;
                return .{ .resize = size };
            }
            if (c.signal) |name| {
                c.signal = null;
                return .{ .signal = name };
            }
            inline for (.{ "inbox", "errbox" }) |box| {
                const list = &@field(c, box);
                if (list.items.len > 0) {
                    const n = @min(list.items.len, max_event);
                    c.taken.clearRetainingCapacity();
                    c.taken.appendSlice(m.gpa, list.items[0..n]) catch return .closed;
                    c.local_window -= @intCast(n);
                    list.replaceRangeAssumeCapacity(0, n, "");
                    // A channel that was behind once does not hold on to the memory of it.
                    if (list.items.len == 0 and list.capacity > max_event)
                        list.clearAndFree(m.gpa);
                    if (c.local_window < window_size / 2) {
                        adjust.* = window_size - c.local_window;
                        c.local_window = window_size;
                    }
                    return if (comptime std.mem.eql(u8, box, "inbox"))
                        .{ .data = c.taken.items }
                    else
                        .{ .stderr = c.taken.items };
                }
            }
            if (c.closed) return .closed;
            if (c.eof) {
                c.eof = false;
                return .eof;
            }
            if (m.pumped()) continue;
            c.changed.waitTimeout(m.io, &m.lock, deadline) catch |err| switch (err) {
                error.Timeout => return .timeout,
                error.Canceled => return error.Canceled,
            };
        }
    }

    /// Sends data (`msg.channel_data`) or standard error (`msg.channel_extended_data`),
    /// waiting for the window as needed.
    pub fn write(c: *Channel, kind: u8, bytes: []const u8) transport.Error!void {
        const m = c.mux;
        var rest = bytes;
        while (rest.len > 0) {
            {
                try m.lock.lock(m.io);
                defer m.lock.unlock(m.io);
                while (c.remote_window == 0 and !c.closed)
                    if (!m.pumped()) try c.changed.wait(m.io, &m.lock);
            }
            if (m.outbox) |outbox| try outbox.room();
            if (m.pump != null) {
                // Nobody else reads the other side's half while keys change, and lets go what
                // is held until then.
                try m.lock.lock(m.io);
                defer m.lock.unlock(m.io);
                while (m.transport.held_len.load(.acquire) > 0 and !c.closed) _ = m.pumped();
            }
            try c.sending.lock(m.io);
            defer c.sending.unlock(m.io);
            var n: usize = undefined;
            {
                try m.lock.lock(m.io);
                defer m.lock.unlock(m.io);
                if (c.closed or c.sent_close or c.sent_eof) return error.Disconnected;
                // Another writer took the window meanwhile.
                if (c.remote_window == 0) continue;
                n = @min(rest.len, c.remote_window, c.remote_max_packet, max_packet);
                c.remote_window -= n;
            }
            var b: wire.Builder = .init(m.gpa);
            defer b.deinit();
            try b.byte(kind);
            try b.int(c.remote_id);
            if (kind == msg.channel_extended_data) try b.int(1);
            try b.string(rest[0..n]);
            try m.transport.send(b.bytes());
            rest = rest[n..];
        }
    }

    /// Sends a message about the channel; error.Disconnected once this side closed it.
    pub fn send(c: *Channel, payload: []const u8) transport.Error!void {
        const m = c.mux;
        try c.sending.lock(m.io);
        defer c.sending.unlock(m.io);
        {
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            if (c.sent_close) return error.Disconnected;
        }
        try m.transport.send(payload);
    }

    /// Says no more data will come from this side (once).
    pub fn sendEof(c: *Channel) void {
        const m = c.mux;
        const both = sent: {
            c.sending.lockUncancelable(m.io);
            defer c.sending.unlock(m.io);
            m.lock.lockUncancelable(m.io);
            const skip = c.sent_eof or c.sent_close or c.closed;
            c.sent_eof = true;
            const both = c.eof_seen and c.close_after_eof;
            m.lock.unlock(m.io);
            if (skip) return;
            c.sendId(msg.channel_eof);
            break :sent both;
        };
        if (both) c.close();
    }

    /// Closes this side (once); the channel is `closed` when they close theirs.
    pub fn close(c: *Channel) void {
        const m = c.mux;
        c.sending.lockUncancelable(m.io);
        defer c.sending.unlock(m.io);
        m.lock.lockUncancelable(m.io);
        const skip = c.sent_close or c.refused;
        c.sent_close = true;
        m.lock.unlock(m.io);
        if (!skip) c.sendId(msg.channel_close);
    }

    /// Waits until they closed it too (or the connection ended); then it may be freed.
    pub fn waitClosed(c: *Channel) void {
        const m = c.mux;
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        while (!c.closed) if (!m.pumped()) c.changed.waitUncancelable(m.io, &m.lock);
    }

    /// Waits for the answer to an open this side sent; error.ChannelRefused if refused.
    /// Not cancelable: a channel half open could be neither used nor freed.
    pub fn waitOpen(c: *Channel) error{ChannelRefused}!void {
        const m = c.mux;
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        while (c.opening and !c.closed)
            if (!m.pumped()) c.changed.waitUncancelable(m.io, &m.lock);
        if (c.closed) return error.ChannelRefused;
    }

    /// Sends the request `name` with `args` (its data after the name and want-reply);
    /// with `want_reply`, waits for the answer: false when refused.
    pub fn request(
        c: *Channel,
        name: []const u8,
        want_reply: bool,
        args: []const u8,
    ) transport.Error!bool {
        const m = c.mux;
        if (want_reply) {
            try m.lock.lock(m.io);
            defer m.lock.unlock(m.io);
            c.reply = null;
        }
        var b: wire.Builder = .init(m.gpa);
        defer b.deinit();
        try b.byte(msg.channel_request);
        try b.int(c.remote_id);
        try b.string(name);
        try b.boolean(want_reply);
        try b.raw(args);
        try c.send(b.bytes());
        if (!want_reply) return true;
        try m.lock.lock(m.io);
        defer m.lock.unlock(m.io);
        while (c.reply == null and !c.closed)
            if (!m.pumped()) try c.changed.wait(m.io, &m.lock);
        return c.reply orelse error.Disconnected;
    }

    fn sendId(c: *Channel, number: u8) void {
        var b: [5]u8 = undefined;
        b[0] = number;
        std.mem.writeInt(u32, b[1..5], c.remote_id, .big);
        // The reader sends too, and would read on for ever without its cancelation.
        c.mux.transport.send(&b) catch |err| if (err == error.Canceled) c.mux.io.recancel();
    }
};

/// A connection's channels, and the lock and signal its tasks share.
pub const Mux = struct {
    gpa: std.mem.Allocator,
    io: Io,
    transport: *Transport,
    /// What the transport writes to, if it is not to wait for the other side.
    outbox: ?*Outbox = null,
    /// Each at the place its number says.
    channels: std.ArrayList(?*Channel) = .empty,
    /// The most there may be at once.
    max_channels: u32 = default_max_channels,
    lock: Io.Mutex = .init,
    /// Signaled when something that is no channel's own changes.
    changed: Io.Condition = .init,
    /// Where no task reads the connection: reads one message and handles it, or marks every
    /// channel closed. Whoever waits calls it instead.
    pump: ?*const fn (m: *Mux) void = null,

    /// Whether a message was read in place of waiting; the lock, which is held, is let go
    /// meanwhile.
    pub fn pumped(m: *Mux) bool {
        const pump_one = m.pump orelse return false;
        m.lock.unlock(m.io);
        defer m.lock.lockUncancelable(m.io);
        pump_one(m);
        return true;
    }

    /// From here on `outbox` (made with `gpa`, `io`, and `to` only) takes what is sent, and a
    /// task of its own writes it to where the transport did. End it with `Outbox.stop`.
    pub fn startOutbox(m: *Mux, outbox: *Outbox) Io.ConcurrentError!void {
        // Beside the messages that nobody waits to send, each channel may be at its last
        // packet when the room runs out.
        outbox.max +|= @as(usize, m.max_channels) *| (2 * max_packet);
        outbox.held = &m.transport.held_len;
        try outbox.start();
        m.transport.out = &outbox.interface;
        // A write to it is never cut off.
        m.transport.socket_write_err = null;
        m.outbox = outbox;
    }

    /// Once no channel is left.
    pub fn deinit(m: *Mux) void {
        m.channels.deinit(m.gpa);
    }

    /// Gives `c` a number; error.TooManyChannels when there are `max_channels`.
    pub fn add(m: *Mux, c: *Channel) error{ TooManyChannels, Canceled, OutOfMemory }!void {
        try m.lock.lock(m.io);
        defer m.lock.unlock(m.io);
        for (m.channels.items, 0..) |*slot, i| if (slot.* == null) {
            slot.* = c;
            c.local_id = @intCast(i);
            return;
        };
        if (m.channels.items.len >= m.max_channels) return error.TooManyChannels;
        try m.channels.append(m.gpa, c);
        c.local_id = @intCast(m.channels.items.len - 1);
    }

    pub fn get(m: *Mux, id: u32) ?*Channel {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        if (id >= m.channels.items.len) return null;
        const c = m.channels.items[id] orelse return null;
        return if (c.accepting) null else c;
    }

    /// Takes back a channel that is `accepting`; it may be freed then.
    pub fn drop(m: *Mux, c: *Channel) void {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        const slot = &m.channels.items[c.local_id];
        if (slot.* == c) slot.* = null;
    }

    /// Takes the channel they opened, which must be `add`ed and `accepting`.
    pub fn confirm(m: *Mux, c: *Channel) !void {
        {
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            c.accepting = false;
        }
        var b: wire.Builder = .init(m.gpa);
        defer b.deinit();
        try b.byte(msg.channel_open_confirmation);
        try b.int(c.remote_id);
        try b.int(c.local_id);
        try b.int(window_size);
        try b.int(max_packet);
        try c.send(b.bytes());
    }

    /// Asks the other side to open `c` (made with `.opening = true`) as a channel of
    /// `kind`, with `extra` following the window and packet size; `waitOpen` waits for
    /// the answer.
    pub fn open(m: *Mux, c: *Channel, kind: []const u8, extra: []const u8) !void {
        try m.add(c);
        m.sendOpen(c, kind, extra) catch |err| {
            m.drop(c);
            return err;
        };
    }

    /// `open`'s message, for a channel already `add`ed.
    pub fn sendOpen(m: *Mux, c: *Channel, kind: []const u8, extra: []const u8) !void {
        var b: wire.Builder = .init(m.gpa);
        defer b.deinit();
        try b.byte(msg.channel_open);
        try b.string(kind);
        try b.int(c.local_id);
        try b.int(window_size);
        try b.int(max_packet);
        try b.raw(extra);
        try m.transport.send(b.bytes());
    }

    pub const Dispatched = union(enum) {
        done,
        /// Not about a channel's data or state: the caller's to handle.
        unhandled,
        /// They closed (or refused) this channel; it is out of the table, for its owner
        /// to free once nothing else uses it.
        closed: *Channel,
    };

    /// Handles a message about a channel's data, window, end, or answers.
    pub fn dispatch(m: *Mux, payload: []const u8) !Dispatched {
        var r: wire.Reader = .init(payload[1..]);
        switch (payload[0]) {
            msg.channel_window_adjust,
            msg.channel_data,
            msg.channel_extended_data,
            msg.channel_eof,
            msg.channel_close,
            msg.channel_open_confirmation,
            msg.channel_open_failure,
            msg.channel_success,
            msg.channel_failure,
            => {},
            msg.channel_request => {
                const c = m.get(try r.int()) orelse return .done;
                const name = try r.string();
                _ = try r.boolean();
                if (!std.mem.eql(u8, name, "exit-status")) return .unhandled;
                const status = try r.int();
                try m.lock.lock(m.io);
                defer m.lock.unlock(m.io);
                c.exit_status = status;
                return .done;
            },
            else => return .unhandled,
        }
        const c = m.get(try r.int()) orelse return .done;
        if (payload[0] == msg.channel_close) {
            // Answered before it counts as closed: once it does, its owner may free it.
            c.close();
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            c.closed = true;
            m.channels.items[c.local_id] = null;
            c.changed.broadcast(m.io);
            return .{ .closed = c };
        }
        var close_now = false;
        var result: Dispatched = .done;
        {
            try m.lock.lock(m.io);
            defer m.lock.unlock(m.io);
            defer c.changed.broadcast(m.io);
            switch (payload[0]) {
                msg.channel_window_adjust => c.remote_window +|= try r.int(),
                msg.channel_data, msg.channel_extended_data => {
                    const extended = payload[0] == msg.channel_extended_data;
                    if (extended) _ = try r.int();
                    const data = try r.string();
                    const pending = c.inbox.items.len + c.errbox.items.len;
                    if (data.len > c.local_window - pending) return error.ProtocolError;
                    try (if (extended) &c.errbox else &c.inbox).appendSlice(m.gpa, data);
                },
                msg.channel_eof => {
                    c.eof = true;
                    c.eof_seen = true;
                    close_now = c.sent_eof and c.close_after_eof;
                },
                msg.channel_open_failure => {
                    if (!c.opening) return error.ProtocolError;
                    c.closed = true;
                    c.refused = true;
                    c.opening = false;
                    m.channels.items[c.local_id] = null;
                    result = .{ .closed = c };
                },
                msg.channel_open_confirmation => {
                    if (!c.opening) return error.ProtocolError;
                    c.remote_id = try r.int();
                    c.remote_window = try r.int();
                    c.remote_max_packet = @max(try r.int(), 256);
                    c.opening = false;
                },
                msg.channel_success, msg.channel_failure => {
                    c.reply = payload[0] == msg.channel_success;
                },
                else => unreachable,
            }
        }
        if (close_now) c.close();
        return result;
    }

    /// Marks every channel closed (the connection ended) and empties the table; returns those
    /// it held, linked by `next_closed`, for a caller that owns them: another owner may free
    /// one at once.
    pub fn closeAll(m: *Mux) ?*Channel {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        var first: ?*Channel = null;
        for (m.channels.items) |*slot| if (slot.*) |c| {
            c.closed = true;
            c.opening = false;
            // Nothing more goes out on it.
            c.sent_eof = true;
            c.sent_close = true;
            c.next_closed = first;
            first = c;
            slot.* = null;
            c.changed.broadcast(m.io);
        };
        m.changed.broadcast(m.io);
        return first;
    }
};

/// Writes data to a channel, waiting for the window as needed.
pub const ChannelWriter = struct {
    channel: *Channel,
    interface: Io.Writer,

    pub fn init(channel: *Channel, buffer: []u8) ChannelWriter {
        return .{ .channel = channel, .interface = .{
            .buffer = buffer,
            .vtable = &.{ .drain = drain },
        } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const cw: *ChannelWriter = @alignCast(@fieldParentPtr("interface", w));
        try cw.send(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try cw.send(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try cw.send(last);
        return n + last.len * splat;
    }

    fn send(cw: *ChannelWriter, bytes: []const u8) Io.Writer.Error!void {
        cw.channel.write(msg.channel_data, bytes) catch return error.WriteFailed;
    }
};

/// Reads a channel's data until its end; standard error is dropped.
pub const ChannelReader = struct {
    channel: *Channel,
    /// What `Channel.next` gave and was not read yet.
    rest: []const u8 = "",
    ended: bool = false,
    interface: Io.Reader,

    pub fn init(channel: *Channel, buffer: []u8) ChannelReader {
        return .{ .channel = channel, .interface = .{
            .buffer = buffer,
            .vtable = &.{ .stream = stream },
            .seek = 0,
            .end = 0,
        } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const cr: *ChannelReader = @alignCast(@fieldParentPtr("interface", r));
        while (cr.rest.len == 0) {
            if (cr.ended) return error.EndOfStream;
            switch (cr.channel.next(.none) catch return error.ReadFailed) {
                .data => |d| cr.rest = d,
                .eof, .closed => cr.ended = true,
                else => {},
            }
        }
        const n = try w.write(limit.sliceConst(cr.rest));
        cr.rest = cr.rest[n..];
        return n;
    }
};

/// Connects to `host` (a name or an address) on `port`.
pub fn dial(io: Io, host: []const u8, port: u16) !Io.net.Stream {
    const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
    if (Io.net.IpAddress.parse(host, port)) |ip| return ip.connect(io, options) else |_| {}
    const name = try Io.net.HostName.init(host);
    return name.connect(io, port, options);
}

/// `dial`, given up on with error.Timeout after `limit`, if there is one.
pub fn dialWithin(io: Io, host: []const u8, port: u16, limit: ?Io.Duration) !Io.net.Stream {
    const drop = struct {
        fn drop(on: Io, stream: Io.net.Stream) void {
            stream.close(on);
        }
    }.drop;
    return withTimeout(io, limit orelse return dial(io, host, port), dial, .{
        io, host, port,
    }, io, drop);
}

/// How long `accept` waits before trying again after running out of descriptors.
const accept_backoff: Io.Duration = .fromMilliseconds(100);

/// The next connection. A peer that hung up before, or a passing shortage of descriptors
/// (often because of many connections, which go on), is no error.
pub fn accept(io: Io, listener: *Io.net.Server) Io.net.Server.AcceptError!Io.net.Stream {
    while (true) return listener.accept(io) catch |err| switch (err) {
        error.ConnectionAborted => continue,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
            try io.sleep(accept_backoff, .awake);
            continue;
        },
        else => err,
    };
}

/// Carries a channel's data to and from `stream` until either side ends; closes the
/// stream. The channel is closed (on both sides) when this returns. `early` goes first: what
/// was read from the stream already.
pub fn pump(c: *Channel, stream: Io.net.Stream, early: []const u8) void {
    const io = c.mux.io;
    defer stream.close(io);
    {
        const m = c.mux;
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        c.close_after_eof = true;
    }
    var up = io.concurrent(pumpUp, .{ c, stream, early }) catch {
        c.close();
        return;
    };
    defer up.cancel(io);
    var buffer: [4096]u8 = undefined;
    var w = stream.writer(io, &buffer);
    while (true) switch (c.next(.none) catch break) {
        .data => |d| {
            w.interface.writeAll(d) catch break;
            w.interface.flush() catch break;
        },
        .eof => stream.shutdown(io, .send) catch {},
        .closed => break,
        else => {},
    };
    c.close();
}

/// The stream's data to the channel, then EOF.
fn pumpUp(c: *Channel, stream: Io.net.Stream, early: []const u8) void {
    c.write(msg.channel_data, early) catch return;
    var buffer: [max_packet]u8 = undefined;
    var r = stream.reader(c.mux.io, &buffer);
    while (true) {
        const got = r.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return c.sendEof(),
            else => return c.close(),
        };
        c.write(msg.channel_data, got) catch return;
        r.interface.toss(got.len);
    }
}

test "a channel not confirmed yet is out of the other side's reach, and can be taken back" {
    const testing = std.testing;
    var in: Io.Reader = .fixed("");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var t: Transport = .initClient(testing.allocator, testing.io, &in, &out.writer, "SSH-2.0-x");
    defer t.deinit();
    var m: Mux = .{ .gpa = testing.allocator, .io = testing.io, .transport = &t };
    defer m.deinit();
    var c: Channel = .{ .mux = &m, .accepting = true };
    defer c.deinit();
    try m.add(&c);
    // Channel 0: data, and a close.
    const data = [_]u8{ msg.channel_data, 0, 0, 0, 0, 0, 0, 0, 1, 'x' };
    try testing.expectEqual(.done, try m.dispatch(&data));
    try testing.expectEqual(.done, try m.dispatch(&.{ msg.channel_close, 0, 0, 0, 0 }));
    try testing.expect(c.inbox.items.len == 0 and !c.closed);
    try m.confirm(&c);
    try testing.expectEqual(.done, try m.dispatch(&data));
    try testing.expectEqualStrings("x", c.inbox.items);
    m.drop(&c);
    try testing.expectEqual(null, m.get(0));
}

test "closing a channel keeps a cancelation for the reader" {
    const testing = std.testing;
    var in: Io.Reader = .fixed("");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var t: Transport = .initClient(testing.allocator, testing.io, &in, &out.writer, "SSH-2.0-x");
    defer t.deinit();
    var m: Mux = .{ .gpa = testing.allocator, .io = testing.io, .transport = &t };
    defer m.deinit();
    var c: Channel = .{ .mux = &m };
    defer c.deinit();
    const closing = struct {
        fn closing(channel: *Channel) Io.Cancelable!void {
            channel.close();
            try channel.mux.io.sleep(.fromSeconds(5), .awake);
        }
    }.closing;
    // Another task is sending, for as long as this one waits.
    try t.send_lock.lock(testing.io);
    defer t.send_lock.unlock(testing.io);
    var future = try testing.io.concurrent(closing, .{&c});
    try testing.expectError(error.Canceled, future.cancel(testing.io));
}

test "nothing follows our CLOSE: its number may be another channel's by then" {
    const testing = std.testing;
    var in: Io.Reader = .fixed("");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var t: Transport = .initClient(testing.allocator, testing.io, &in, &out.writer, "SSH-2.0-x");
    defer t.deinit();
    var m: Mux = .{ .gpa = testing.allocator, .io = testing.io, .transport = &t };
    defer m.deinit();
    var c: Channel = .{ .mux = &m, .remote_window = 100, .remote_max_packet = 100 };
    defer c.deinit();
    // Enough input that reading it asks for more window.
    try c.inbox.appendNTimes(testing.allocator, 'x', window_size / 2 + 1);
    c.close();
    const sent = out.written().len;
    try testing.expect(sent > 0);
    try testing.expect(try c.next(.none) == .data);
    c.sendEof();
    try testing.expectError(error.Disconnected, c.write(msg.channel_data, "late"));
    try testing.expectError(error.Disconnected, c.request("exit-status", false, ""));
    c.close();
    try testing.expectEqual(sent, out.written().len);
}
