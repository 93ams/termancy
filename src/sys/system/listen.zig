//! Listening on a TCP port that no other program has.
//!
//! `std.Io.net.IpAddress.listen` alone cannot tell (Zig 0.17.0). On Windows it shares any
//! port with whoever has it, and says nothing: a server started twice seems to work, and
//! its connections go to either. Elsewhere it refuses a port for a minute after a server on
//! it ended with connections open, unless `reuse_address` is set, which shares the port too.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;

/// Listens on `address`, or fails with `error.AddressInUse` when another program does; a
/// port whose server ended a moment ago is free. Port 0 is one the system chooses. Another
/// program can still take the port between the check and this one taking it.
pub fn listen(io: Io, address: IpAddress) IpAddress.ListenError!Io.net.Server {
    if (address.getPort() == 0) return address.listen(io, .{});
    if (builtin.os.tag == .windows) {
        if (windows.isTaken(address)) return error.AddressInUse;
        return address.listen(io, .{});
    }
    if (address.listen(io, .{})) |free| {
        var probe = free;
        probe.deinit(io);
    } else |err| {
        if (err != error.AddressInUse) return err;
        // Taken, or only waiting for the last connections of a server that is gone.
        const port = address.getPort();
        const loopbacks = [_]IpAddress{ .{ .ip4 = .loopback(port) }, .{ .ip6 = .loopback(port) } };
        // `::` can hold the IPv4 port too.
        const asked: []const IpAddress = if (std.meta.eql(address, .{ .ip4 = .unspecified(port) }))
            loopbacks[0..1]
        else if (std.meta.eql(address, .{ .ip6 = .unspecified(port) }))
            &loopbacks
        else
            &.{address};
        for (asked) |one| if (one.connect(io, .{ .mode = .stream })) |stream| {
            stream.close(io);
            return err;
        } else |refused| switch (refused) {
            error.ConnectionRefused => {},
            // IPv6 may be turned off, though `::` can be listened on.
            error.AddressUnavailable, error.NetworkUnreachable => if (asked.len == 1) return err,
            error.Canceled => return error.Canceled,
            else => return err,
        };
    }
    return address.listen(io, .{ .reuse_address = true });
}

/// Listens on `port` on every address, IPv4 and IPv6, with one listener or two as the system has
/// it, in `out`. Only on IPv4 where there is no IPv6. Fails as `listen` does, whichever is taken.
pub fn listenEverywhere(
    io: Io,
    port: u16,
    out: *[2]Io.net.Server,
) IpAddress.ListenError![]Io.net.Server {
    // macOS gives `::` a port that a server has on every IPv4 address: that server would go on
    // getting the IPv4 connections, and this one none of them.
    // shortcut: a port the system chooses (0) is not checked; it could be such a one, rarely.
    if (comptime builtin.os.tag.isDarwin()) if (port != 0) {
        const four: IpAddress = .{ .ip4 = .loopback(port) };
        if (four.connect(io, .{ .mode = .stream })) |stream| {
            stream.close(io);
            return error.AddressInUse;
        } else |err| if (err == error.Canceled) return error.Canceled;
    };
    var n: usize = 0;
    errdefer if (n > 0) out[0].deinit(io);
    if (listen(io, .{ .ip6 = .unspecified(port) })) |six| {
        out[0] = six;
        n = 1;
        if (hearsIp4(six.socket.handle)) return out[0..1];
    } else |err| switch (err) {
        error.AddressFamilyUnsupported,
        error.ProtocolUnsupportedByAddressFamily,
        error.ProtocolUnsupportedBySystem,
        error.AddressUnavailable,
        => {},
        else => return err,
    }
    const same = if (n > 0) out[0].socket.address.getPort() else port;
    out[n] = try listen(io, .{ .ip4 = .unspecified(same) });
    return out[0 .. n + 1];
}

/// Whether a socket on `::` takes IPv4 connections too, as Linux and macOS have it unless told
/// otherwise, and Windows and most BSDs do not. std has no way to say which is wanted.
fn hearsIp4(handle: Io.net.Socket.Handle) bool {
    if (builtin.os.tag == .windows) return false;
    const posix = std.posix;
    var only: c_int = 1;
    var len: posix.socklen_t = @sizeOf(c_int);
    const rc = posix.system.getsockopt(
        handle,
        posix.IPPROTO.IPV6,
        posix.IPV6.V6ONLY,
        @ptrCast(&only),
        &len,
    );
    return posix.errno(rc) == .SUCCESS and only == 0;
}

/// Who a client counts as where each may have so much: an IPv4 address, or the first half of an
/// IPv6 one, since the rest is for its owner to choose.
pub const Origin = union(enum) {
    ip4: [4]u8,
    ip6: [8]u8,

    pub fn of(address: IpAddress) Origin {
        return switch (unmapped(address)) {
            .ip4 => |a| .{ .ip4 = a.bytes },
            .ip6 => |a| .{ .ip6 = a.bytes[0..8].* },
        };
    }
};

/// An IPv4-mapped IPv6 address (`::ffff:a.b.c.d`) as the IPv4 address.
pub fn unmapped(address: IpAddress) IpAddress {
    switch (address) {
        .ip4 => return address,
        .ip6 => |a| {
            const prefix = @as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff };
            if (!std.mem.eql(u8, a.bytes[0..12], &prefix)) return address;
            return .{ .ip4 = .{ .bytes = a.bytes[12..16].*, .port = a.port } };
        },
    }
}

const windows = struct {
    const Socket = usize;
    const invalid = std.math.maxInt(Socket);

    extern "ws2_32" fn WSAStartup(version: u16, data: *align(8) [512]u8) callconv(.winapi) c_int;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) Socket;
    extern "ws2_32" fn closesocket(s: Socket) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(
        s: Socket,
        level: c_int,
        name: c_int,
        value: *const c_int,
        len: c_int,
    ) callconv(.winapi) c_int;
    extern "ws2_32" fn bind(s: Socket, address: *const anyopaque, len: c_int) callconv(.winapi) c_int;

    /// Whether a socket is bound to `address`, asked by binding one that shares with nobody.
    /// False when that cannot be asked: `listen` then says what is wrong.
    fn isTaken(address: IpAddress) bool {
        var data: [512]u8 align(8) = undefined; // WSADATA, of about 400 bytes
        if (WSAStartup(0x202, &data) != 0) return false;
        defer _ = WSACleanup();
        // sockaddr_in and sockaddr_in6.
        var bytes: [28]u8 align(4) = @splat(0);
        std.mem.writeInt(u16, bytes[2..4], address.getPort(), .big);
        const family: u16, const len: c_int = switch (address) {
            .ip4 => |ip4| of: {
                bytes[4..8].* = ip4.bytes;
                break :of .{ 2, 16 };
            },
            .ip6 => |ip6| of: {
                bytes[8..24].* = ip6.bytes;
                std.mem.writeInt(u32, bytes[24..28], ip6.interface.index, .little);
                break :of .{ 23, 28 };
            },
        };
        std.mem.writeInt(u16, bytes[0..2], family, .little);
        const s = socket(family, 1, 6); // SOCK_STREAM, IPPROTO_TCP
        if (s == invalid) return false;
        defer _ = closesocket(s);
        const exclusive = ~@as(c_int, 4); // SO_EXCLUSIVEADDRUSE
        if (setsockopt(s, 0xffff, exclusive, &1, @sizeOf(c_int)) != 0) return false;
        return bind(s, &bytes, len) != 0 and WSAGetLastError() == 10048; // WSAEADDRINUSE
    }
};

const testing = std.testing;

test "a port in use is refused, and one whose server ended is not" {
    const io = testing.io;
    for ([_]IpAddress{ .{ .ip4 = .loopback(0) }, .{ .ip6 = .loopback(0) } }) |any| {
        var first = listen(io, any) catch |err| {
            if (any == .ip6) continue; // Not every machine has it.
            return err;
        };
        const address = first.socket.address;
        try testing.expectError(error.AddressInUse, listen(io, address));
        // The side that closes first is the one whose port waits.
        const client = try address.connect(io, .{ .mode = .stream });
        const served = try first.accept(io);
        served.close(io);
        client.close(io);
        first.deinit(io);
        var second = try listen(io, address);
        defer second.deinit(io);
        try testing.expectEqual(address.getPort(), second.socket.address.getPort());
        try testing.expectError(error.AddressInUse, listen(io, address));
    }
}

test "every address: IPv4 and IPv6, on one port that nobody else has" {
    // Windows asks whoever is there about a program that listens beyond the loopback.
    if (builtin.os.tag == .windows) {
        const ci = testing.environ.getAlloc(testing.allocator, "CI") catch return error.SkipZigTest;
        testing.allocator.free(ci);
    }
    const io = testing.io;
    const probe: IpAddress = .{ .ip6 = .loopback(0) };
    const has_ip6 = if (probe.listen(io, .{})) |free| has: {
        var one = free;
        one.deinit(io);
        break :has true;
    } else |_| false;
    var chosen: [2]Io.net.Server = undefined;
    const any = try listenEverywhere(io, 0, &chosen);
    const port = any[0].socket.address.getPort();
    try testing.expectEqual(port, any[any.len - 1].socket.address.getPort());
    for (any) |*l| l.deinit(io);
    // The second time on the port of the first, whose connections still wait to end.
    for (0..2) |_| {
        var buffer: [2]Io.net.Server = undefined;
        const listeners = try listenEverywhere(io, port, &buffer);
        defer for (listeners) |*l| l.deinit(io);
        for ([_]IpAddress{ .{ .ip4 = .loopback(port) }, .{ .ip6 = .loopback(port) } }) |address| {
            if (address == .ip6 and !has_ip6) continue;
            const client = try address.connect(io, .{ .mode = .stream });
            defer client.close(io);
            const last = &listeners[listeners.len - 1];
            const served = try (if (address == .ip4) last else &listeners[0]).accept(io);
            served.close(io);
        }
        var more: [2]Io.net.Server = undefined;
        try testing.expectError(error.AddressInUse, listenEverywhere(io, port, &more));
    }
    // Taken for IPv4 alone is taken.
    var four = try listen(io, .{ .ip4 = .unspecified(0) });
    defer four.deinit(io);
    var more: [2]Io.net.Server = undefined;
    const taken = listenEverywhere(io, four.socket.address.getPort(), &more);
    try testing.expectError(error.AddressInUse, taken);
}
