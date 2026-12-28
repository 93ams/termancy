//! What `ssh`'s `-L`, `-R`, and `-D` take, as OpenSSH writes it, IPv6 addresses in brackets.

const std = @import("std");
const Io = std.Io;

/// Where to listen: `[bind:]port`, as `-D` takes it.
pub const Listen = struct {
    /// Null when not given; `*` and nothing before the `:` are every address.
    bind: ?[]const u8,
    port: u16,

    pub fn parse(text: []const u8) error{InvalidForward}!Listen {
        var buffer: [2][]const u8 = undefined;
        const parts = try split(text, &buffer);
        return .fromParts(parts);
    }

    fn fromParts(parts: []const []const u8) error{InvalidForward}!Listen {
        if (parts.len == 0) return error.InvalidForward;
        return .{
            .bind = if (parts.len == 2) parts[0] else null,
            .port = try number(parts[parts.len - 1]),
        };
    }

    /// Whether it is every address, IPv4 and IPv6, for `sys.listenEverywhere`.
    pub fn everywhere(l: Listen) bool {
        const bind = l.bind orelse return false;
        return bind.len == 0 or std.mem.eql(u8, bind, "*");
    }

    /// The address to listen on here, the loopback unless told otherwise; null if it is none.
    /// Of `everywhere`, only the IPv4 half.
    pub fn address(l: Listen) ?Io.net.IpAddress {
        if (l.everywhere()) return .{ .ip4 = .unspecified(l.port) };
        const bind = l.bind orelse "localhost";
        if (std.mem.eql(u8, bind, "localhost")) return .{ .ip4 = .loopback(l.port) };
        return Io.net.IpAddress.parse(bind, l.port) catch null;
    }

    /// The address to ask a server for with `Client.forwardRemote` (RFC 4254 7.1).
    pub fn remoteAddress(l: Listen) []const u8 {
        if (l.everywhere()) return "";
        return l.bind orelse "localhost";
    }
};

/// `[bind:]port:host:hostport`, as `-L` and `-R` take it.
pub const Forward = struct {
    listen: Listen,
    host: []const u8,
    host_port: u16,

    pub fn parse(text: []const u8) error{InvalidForward}!Forward {
        var buffer: [4][]const u8 = undefined;
        const parts = try split(text, &buffer);
        // Fewer would be a SOCKS proxy.
        if (parts.len < 3) return error.InvalidForward;
        const f: Forward = .{
            .listen = try .fromParts(parts[0 .. parts.len - 2]),
            .host = parts[parts.len - 2],
            .host_port = try number(parts[parts.len - 1]),
        };
        if (f.host.len == 0 or f.host_port == 0) return error.InvalidForward;
        return f;
    }

    /// `host:hostport`.
    pub fn format(f: Forward, w: *Io.Writer) Io.Writer.Error!void {
        try writeEndpoint(w, f.host, f.host_port);
    }
};

/// `host:port`, with brackets around an IPv6 address.
pub fn writeEndpoint(w: *Io.Writer, host: []const u8, port: u16) Io.Writer.Error!void {
    if (std.mem.indexOfScalar(u8, host, ':') != null)
        return w.print("[{s}]:{d}", .{ host, port });
    try w.print("{s}:{d}", .{ host, port });
}

/// The parts between colons, without the brackets around one; at most as many as `parts` has.
fn split(text: []const u8, parts: [][]const u8) error{InvalidForward}![]const []const u8 {
    // A path is a Unix socket, which is not forwarded.
    if (std.mem.indexOfScalar(u8, text, '/') != null) return error.InvalidForward;
    var n: usize = 0;
    var rest: ?[]const u8 = text;
    while (rest) |from| {
        if (n == parts.len) return error.InvalidForward;
        var end = std.mem.indexOfScalar(u8, from, ':') orelse from.len;
        parts[n] = from[0..end];
        if (std.mem.startsWith(u8, from, "[")) {
            end = std.mem.indexOfScalar(u8, from, ']') orelse return error.InvalidForward;
            parts[n] = from[1..end];
            end += 1;
            if (end < from.len and from[end] != ':') return error.InvalidForward;
        }
        n += 1;
        rest = if (end < from.len) from[end + 1 ..] else null;
    }
    return parts[0..n];
}

/// A port: digits only, where `parseInt` takes a sign and underscores.
fn number(text: []const u8) error{InvalidForward}!u16 {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidForward;
    return std.fmt.parseInt(u16, text, 10) catch error.InvalidForward;
}

test Forward {
    const t = std.testing;
    const plain: Forward = try .parse("5432:db.internal:5433");
    try t.expect(plain.listen.bind == null and plain.listen.port == 5432);
    try t.expectEqual(5433, plain.host_port);
    try t.expectEqualStrings("db.internal", plain.host);
    try t.expectEqual(5432, plain.listen.address().?.getPort());
    try t.expectEqualStrings("localhost", plain.listen.remoteAddress());
    const six: Forward = try .parse("[::1]:0:[fe80::1]:22");
    try t.expectEqualStrings("::1", six.listen.bind.?);
    try t.expect(six.listen.address().? == .ip6);
    var buffer: [32]u8 = undefined;
    try t.expectEqualStrings("[fe80::1]:22", try std.fmt.bufPrint(&buffer, "{f}", .{six}));
    for ([_][]const u8{ "*:1:h:2", ":1:h:2", "[]:1:h:2" }) |text| {
        const all: Forward = try .parse(text);
        try t.expectEqualStrings("", all.listen.remoteAddress());
        const everywhere: Io.net.IpAddress = .{ .ip4 = .unspecified(1) };
        try t.expectEqualDeep(everywhere, all.listen.address().?);
        try t.expect(all.listen.everywhere() and !six.listen.everywhere());
    }
    try t.expectEqual(null, (try Forward.parse("example.com:1:h:2")).listen.address());
    for ([_][]const u8{
        "",           "x:h:1",      "1:h:x",   "1:h:0",  "1::2",   "70000:h:1", "a:1:h:2:3",
        "[::1:h:1",   "[::1]1:h:1", "::1:h:1", "1:h:2:", "1:2:h:", "1080",      "/tmp/s:h:1",
        "1:/tmp/s:1", "+1:h:1",     "1_0:h:1",
    }) |text| try t.expectError(error.InvalidForward, Forward.parse(text));
}

test Listen {
    const t = std.testing;
    const plain: Listen = try .parse("1080");
    try t.expectEqualDeep(Io.net.IpAddress{ .ip4 = .loopback(1080) }, plain.address().?);
    try t.expect((try Listen.parse("[::1]:0")).address().? == .ip6);
    const all: Listen = try .parse("*:1");
    try t.expectEqualDeep(Io.net.IpAddress{ .ip4 = .unspecified(1) }, all.address().?);
    for ([_][]const u8{ "", ":", "h", "1:h:2", "::1:1", "65536", "/tmp/s", "1:" }) |text|
        try t.expectError(error.InvalidForward, Listen.parse(text));
}
