//! The proxy's side of SOCKS as far as `ssh -D` goes: CONNECT, by version 5 (RFC 1928) without
//! authentication, and by versions 4 and 4a. Names are left as they came, for the server to
//! resolve.

const std = @import("std");
const Io = std.Io;

/// Where a program asks to be connected to.
pub const Request = struct {
    version: Version,
    /// A name or an address (IPv6 without brackets), of visible ASCII; in the buffer given to
    /// `read`.
    host: []const u8,
    port: u16,

    pub const Version = enum { v4, v5 };
};

pub const Error = Io.Reader.Error || Io.Writer.Error || error{
    /// Not SOCKS, or nothing that is done here. The program was told, if it is known how.
    Refused,
};

/// The longest `Request.host`: a version 5 name of 255 bytes.
pub const max_host = 255;
/// The longest user of version 4 that is read past.
const max_user = 255;

/// Reads a request from `in` (whose buffer holds 16 bytes at least), answering on `out` what
/// comes before one. What `in` still holds afterwards is the first data for the host. `answer`
/// is to follow.
pub fn read(in: *Io.Reader, out: *Io.Writer, buffer: *[max_host]u8) Error!Request {
    switch (try in.takeByte()) {
        4 => return readFour(in, out, buffer),
        5 => {},
        else => return error.Refused,
    }
    var none = false;
    for (0..try in.takeByte()) |_| {
        if (try in.takeByte() == 0) none = true;
    }
    try out.writeAll(&.{ 5, if (none) 0 else 0xff });
    try out.flush();
    if (!none) return error.Refused;

    const version, const command, _, const kind = (try in.takeArray(4)).*;
    if (version != 5) return error.Refused;
    const host = switch (kind) {
        1 => address(.v4, try in.takeArray(4), buffer),
        3 => name: {
            const host = buffer[0..try in.takeByte()];
            try in.readSliceAll(host);
            break :name host;
        },
        4 => address(.v5, try in.takeArray(16), buffer),
        else => return refuse(out, .v5, 8),
    };
    const port = try in.takeInt(u16, .big);
    if (command != 1) return refuse(out, .v5, 7);
    if (!isHost(host)) return refuse(out, .v5, 1);
    return .{ .version = .v5, .host = host, .port = port };
}

fn readFour(in: *Io.Reader, out: *Io.Writer, buffer: *[max_host]u8) Error!Request {
    const command = try in.takeByte();
    const port = try in.takeInt(u16, .big);
    const ip = (try in.takeArray(4)).*;
    for (0..max_user + 1) |_| {
        if (try in.takeByte() == 0) break;
    } else return refuse(out, .v4, 91);
    // 4a: an address that cannot be one, 0.0.0.x, says that a name follows.
    const named = std.mem.eql(u8, ip[0..3], &.{ 0, 0, 0 }) and ip[3] != 0;
    const host = if (!named) address(.v4, &ip, buffer) else name: {
        for (0..max_host + 1) |n| {
            const byte = try in.takeByte();
            if (byte == 0) break :name buffer[0..n];
            if (n < max_host) buffer[n] = byte;
        }
        return refuse(out, .v4, 91);
    };
    if (command != 1 or !isHost(host)) return refuse(out, .v4, 91);
    return .{ .version = .v4, .host = host, .port = port };
}

/// Says whether the host was connected to; if so, its data follows.
pub fn answer(out: *Io.Writer, version: Request.Version, connected: bool) Io.Writer.Error!void {
    return reply(out, version, switch (version) {
        .v4 => if (connected) 90 else 91,
        // The server says little about why, so this does not either: a general failure.
        .v5 => if (connected) 0 else 1,
    });
}

fn refuse(out: *Io.Writer, version: Request.Version, code: u8) Error {
    try reply(out, version, code);
    return error.Refused;
}

fn reply(out: *Io.Writer, version: Request.Version, code: u8) Io.Writer.Error!void {
    // The address it was reached from is the server's to know: zeros, as OpenSSH answers.
    try out.writeAll(switch (version) {
        .v4 => &.{ 0, code, 0, 0, 0, 0, 0, 0 },
        .v5 => &.{ 5, code, 0, 1, 0, 0, 0, 0, 0, 0 },
    });
    try out.flush();
}

/// An address as text: IPv4 with `.v4`, IPv6 with `.v5`.
fn address(comptime family: Request.Version, bytes: anytype, buffer: *[max_host]u8) []const u8 {
    if (family == .v4) return std.fmt.bufPrint(buffer, "{d}.{d}.{d}.{d}", .{
        bytes[0], bytes[1], bytes[2], bytes[3],
    }) catch unreachable;
    const ip: Io.net.Ip6Address.Unresolved = .{ .bytes = bytes.*, .interface_name = null };
    return std.fmt.bufPrint(buffer, "{f}", .{ip}) catch unreachable;
}

/// Whether it may go to the server and into messages: no control bytes above all.
fn isHost(host: []const u8) bool {
    for (host) |byte| if (byte <= ' ' or byte >= 0x7f) return false;
    return host.len > 0;
}

const testing = std.testing;

/// Reads `bytes`; the request as `v5 host:port`, or the error, then what was answered in hex.
fn expectRead(bytes: []const u8, comptime wanted: []const u8) !void {
    var in: Io.Reader = .fixed(bytes);
    var out_buffer: [16]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buffer);
    var buffer: [max_host]u8 = undefined;
    var got: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&got);
    if (read(&in, &out, &buffer)) |r| {
        try w.print("{t} {s}:{d}", .{ r.version, r.host, r.port });
    } else |err| try w.print("{t}", .{err});
    try w.print(" {x}{s}", .{ out.buffered(), in.buffered() });
    try testing.expectEqualStrings(wanted, w.buffered());
}

test read {
    // Version 5, by address and by name, with data on its heels.
    try expectRead("\x05\x01\x00\x05\x01\x00\x01\x7f\x00\x00\x01\x00\x50", "v5 127.0.0.1:80 0500");
    try expectRead(
        "\x05\x02\x02\x00\x05\x01\x00\x03\x05a.lan\x01\xbbrest",
        "v5 a.lan:443 0500rest",
    );
    try expectRead(
        "\x05\x01\x00\x05\x01\x00\x04" ++ @as([15]u8, @splat(0)) ++ "\x01\x00\x16",
        "v5 ::1:22 0500",
    );
    // No way in without a password, a command that is not CONNECT, an unknown kind of
    // address, a name with a control byte or none at all.
    try expectRead("\x05\x02\x01\x02", "Refused 05ff");
    try expectRead("\x05\x00", "Refused 05ff");
    try expectRead(
        "\x05\x01\x00\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00",
        "Refused 05000507000100000000" ++ "0000",
    );
    try expectRead("\x05\x01\x00\x05\x01\x00\x02", "Refused 05000508000100000000" ++ "0000");
    try expectRead(
        "\x05\x01\x00\x05\x01\x00\x03\x02a\x1b\x00\x50",
        "Refused 05000501000100000000" ++ "0000",
    );
    try expectRead(
        "\x05\x01\x00\x05\x01\x00\x03\x00\x00\x50",
        "Refused 05000501000100000000" ++ "0000",
    );
    // Version 4, and 4a.
    try expectRead("\x04\x01\x00\x50\x0a\x00\x00\x01me\x00rest", "v4 10.0.0.1:80 rest");
    try expectRead("\x04\x01\x00\x50\x00\x00\x00\x07\x00a.lan\x00", "v4 a.lan:80 ");
    try expectRead("\x04\x02\x00\x50\x0a\x00\x00\x01\x00", "Refused 005b000000000000");
    const long: [300]u8 = @splat('x');
    try expectRead("\x04\x01\x00\x50\x0a\x00\x00\x01" ++ long, "Refused 005b000000000000" ++
        long[0 .. 300 - 256]);
    try expectRead(
        "\x04\x01\x00\x50\x00\x00\x00\x07\x00" ++ long,
        "Refused 005b000000000000" ++ long[0 .. 300 - 256],
    );
    // Something else, or cut short.
    try expectRead("GET / HTTP/1.1\r\n\r\n", "Refused ET / HTTP/1.1\r\n\r\n");
    try expectRead("\x05\x01\x00\x05\x01", "EndOfStream 0500\x05\x01");
}

test answer {
    var buffer: [40]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    try answer(&out, .v5, true);
    try answer(&out, .v5, false);
    try answer(&out, .v4, true);
    try testing.expectEqualStrings("\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00" ++
        "\x05\x01\x00\x01\x00\x00\x00\x00\x00\x00" ++
        "\x00\x5a\x00\x00\x00\x00\x00\x00", out.buffered());
}
