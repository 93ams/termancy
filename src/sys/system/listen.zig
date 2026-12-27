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
        const all = std.meta.eql(address, .{ .ip4 = .unspecified(address.getPort()) });
        const loopback: IpAddress = .{ .ip4 = .loopback(address.getPort()) };
        const asked = if (all) loopback else address;
        if (asked.connect(io, .{ .mode = .stream })) |stream| {
            stream.close(io);
            return err;
        } else |refused| switch (refused) {
            error.ConnectionRefused => {},
            error.Canceled => return error.Canceled,
            else => return err,
        }
    }
    return address.listen(io, .{ .reuse_address = true });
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
