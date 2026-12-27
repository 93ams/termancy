//! What a `Connection` runs over: a socket, or TLS on one (`sys.grpc.tls`). One task reads and
//! another writes.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const Session = @import("Session.zig");

const Transport = @This();

context: *anyopaque,
/// What was received; it takes a whole frame.
reader: *Io.Reader,
vtable: *const VTable,

pub const VTable = struct {
    /// Waits for more in `reader`, though none may come of it.
    fill: *const fn (context: *anyopaque) Io.Reader.Error!void,
    /// Sends all of `bytes` now.
    write: *const fn (context: *anyopaque, bytes: []const u8) Io.Writer.Error!void,
    /// Tells the server that nothing follows.
    finish: *const fn (context: *anyopaque) void,
    /// Why a call failed.
    cause: *const fn (context: *anyopaque) ?anyerror,
    /// Closes the socket too.
    deinit: *const fn (context: *anyopaque) void,
};

/// Room for a frame and its head.
pub const min_buffer = Session.head_len + Session.max_frame;

/// Plain bytes on `stream`, which it closes at its end.
pub fn plain(gpa: Allocator, io: Io, stream: Io.net.Stream) Allocator.Error!Transport {
    sendAtOnce(stream);
    const p = try gpa.create(Plain);
    p.* = .{
        .gpa = gpa,
        .io = io,
        .buffer = undefined,
        .reader = stream.reader(io, &p.buffer),
        .writer = stream.writer(io, &.{}),
    };
    return .{ .context = p, .reader = &p.reader.interface, .vtable = &.{
        .fill = Plain.fill,
        .write = Plain.write,
        .finish = Plain.finish,
        .cause = Plain.cause,
        .deinit = Plain.deinit,
    } };
}

/// Else a small frame waits until the server has acknowledged the one before it, which it puts
/// off for up to 40 ms.
/// shortcut: not on Windows, where `std` has sockets without Winsock; when it gets an option.
pub fn sendAtOnce(stream: Io.net.Stream) void {
    if (builtin.os.tag == .windows) return;
    const on: c_int = 1;
    // Without it, it is only slower.
    const handle = stream.socket.handle;
    _ = posix.system.setsockopt(handle, posix.IPPROTO.TCP, posix.TCP.NODELAY, @ptrCast(&on), 4);
}

const Plain = struct {
    gpa: Allocator,
    io: Io,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    buffer: [2 * min_buffer]u8,

    fn from(context: *anyopaque) *Plain {
        return @ptrCast(@alignCast(context));
    }

    fn fill(context: *anyopaque) Io.Reader.Error!void {
        return from(context).reader.interface.fillMore();
    }

    fn write(context: *anyopaque, bytes: []const u8) Io.Writer.Error!void {
        return from(context).writer.interface.writeAll(bytes);
    }

    fn finish(_: *anyopaque) void {}

    fn cause(context: *anyopaque) ?anyerror {
        const p = from(context);
        return p.reader.err orelse p.writer.err;
    }

    fn deinit(context: *anyopaque) void {
        const p = from(context);
        p.reader.stream.close(p.io);
        p.gpa.destroy(p);
    }
};
