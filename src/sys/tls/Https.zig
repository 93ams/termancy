//! How the HTTP servers of `sys` speak TLS: made by `sys.tls.https`. Behind a table, so that a
//! program whose servers do not speak it does not have the protocol in it.

const std = @import("std");
const Identity = @import("Identity.zig");
const Server = @import("Server.zig");
const withTimeout = @import("../distribution/download.zig").withTimeout;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Https = @This();

source: Source,
vtable: *const VTable,

pub const VTable = struct {
    accept: *const fn (Https, Allocator, Io, Io.net.Stream, []u8, []u8, Io.Duration) anyerror!*Connection,
    /// Tells the client that nothing is missing: before the socket is shut down for sending.
    end: *const fn (*Connection) void,
    close: *const fn (*Connection) void,
    isFor: *const fn (Https, []const u8) bool,
    /// Writes the certificate's first name, if it has one; or returns false.
    writeName: *const fn (Https, *Io.Writer) Io.Writer.Error!bool,
};

/// Where the identity comes from: one that stays (`fixed`), or files (`IdentityFiles`).
pub const Source = struct {
    context: *const anyopaque,
    /// Called at each handshake, before `take`.
    renew: ?*const fn (*const anyopaque) Io.Cancelable!void = null,
    /// The identity as it is now. It stays until it is given back.
    take: *const fn (*const anyopaque) *const Identity,
    give: *const fn (*const anyopaque, *const Identity) void,

    pub fn fixed(identity: *const Identity) Source {
        return .{ .context = identity, .take = itself, .give = keep };
    }

    fn itself(context: *const anyopaque) *const Identity {
        return @ptrCast(@alignCast(context));
    }

    fn keep(_: *const anyopaque, _: *const Identity) void {}
};

pub const default: VTable = .{
    .accept = accept,
    .end = end,
    .close = close,
    .isFor = isFor,
    .writeName = writeName,
};

/// One client's. `stream` stays its owner's.
pub const Connection = struct {
    gpa: Allocator,
    io: Io,
    socket_reader: Io.net.Stream.Reader,
    socket_writer: Io.net.Stream.Writer,
    server: Server,
    is_ended: bool,
    in: [Server.min_input]u8,
    out: [Server.min_input]u8,
};

/// Shakes hands with whoever connected, within `timeout`. The buffers are those of the
/// connection's `server.reader` and `server.writer`.
fn accept(
    https: Https,
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    read_buffer: []u8,
    write_buffer: []u8,
    timeout: Io.Duration,
) anyerror!*Connection {
    const c = try gpa.create(Connection);
    errdefer gpa.destroy(c);
    c.gpa = gpa;
    c.io = io;
    c.is_ended = false;
    c.socket_reader = stream.reader(io, &c.in);
    c.socket_writer = stream.writer(io, &c.out);
    const args = .{ c, https.source, read_buffer, write_buffer };
    try withTimeout(io, timeout, shake, args, {}, nothing);
    return c;
}

fn shake(
    c: *Connection,
    source: Source,
    read_buffer: []u8,
    write_buffer: []u8,
) anyerror!void {
    if (source.renew) |renew| try renew(source.context);
    const identity = source.take(source.context);
    defer source.give(source.context, identity);
    const out = &c.socket_writer.interface;
    c.server = Server.init(&c.socket_reader.interface, out, .{
        .identity = identity,
        .io = c.io,
        .read_buffer = read_buffer,
        .write_buffer = write_buffer,
    }) catch |err| {
        // Most likely someone who typed the address without `https://`.
        if (err == error.NotTls) {
            const text = "this server speaks HTTPS: put https:// before its address\n";
            try out.print("HTTP/1.1 400 Bad Request\r\nconnection: close\r\n" ++
                "content-type: text/plain\r\ncontent-length: {d}\r\n\r\n{s}", .{ text.len, text });
            try out.flush();
        }
        return err;
    };
}

/// No other task may write to the connection by now.
fn end(c: *Connection) void {
    if (c.is_ended) return;
    c.is_ended = true;
    // One that takes nothing any more is not waited for.
    withTimeout(c.io, .fromSeconds(1), Server.end, .{&c.server}, {}, nothing) catch {};
}

/// Ends it, if that has not been done. No other task may use the connection by now.
fn close(c: *Connection) void {
    end(c);
    std.crypto.secureZero(u8, std.mem.asBytes(&c.server));
    c.gpa.destroy(c);
}

fn nothing(_: void, _: void) void {}

fn isFor(https: Https, host: []const u8) bool {
    const identity = https.source.take(https.source.context);
    defer https.source.give(https.source.context, identity);
    return identity.isFor(host);
}

fn writeName(https: Https, w: *Io.Writer) Io.Writer.Error!bool {
    const identity = https.source.take(https.source.context);
    defer https.source.give(https.source.context, identity);
    try w.writeAll(identity.name() orelse return false);
    return true;
}
