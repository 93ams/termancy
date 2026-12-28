//! HTTP proxies for `std.http.Client`, from the variables curl reads: `HTTPS_PROXY`,
//! `HTTP_PROXY`, `ALL_PROXY`, and `NO_PROXY`, lower case first. The client stays an ordinary
//! one; what changes is the `Io` it is given:
//!
//! ```zig
//! var proxy: sys.Proxy = undefined; // must stay where it is while in use
//! proxy.init(gpa, io, init.environ_map) catch return fail(proxy.failure().?);
//! defer proxy.deinit();
//! var client: std.http.Client = .{ .allocator = gpa, .io = proxy.io() };
//! ```
//!
//! Do not call `client.initDefaultProxies`, nor set its `http_proxy` or `https_proxy`: in Zig
//! 0.17.0 those send https requests to the proxy unencrypted (docs/zig-issues.md, issue 8).
//!
//! `io` answers the client's name lookup of a proxied host with a made-up address, and a
//! connection to that address with one to the proxy. The client then does its own TLS over
//! it, checking the certificate against the name it asked for, redirects included. So:
//!
//! - **https** goes through a `CONNECT` tunnel. The proxy sees the host and port, and nothing
//!   of the request. The target's name is resolved by the proxy.
//! - **http** is forwarded in the proxy's absolute form (`GET http://host/path`), as curl
//!   does, since many proxies refuse tunnels to port 80. Only HTTP/2 without TLS
//!   (`sys.http2`) goes through a tunnel to the proxy for http.
//! - Credentials in the proxy's URL go to the proxy alone, as `Proxy-Authorization`.
//! - `NO_PROXY` and loopback hosts (`localhost`, `*.localhost`, `127.0.0.0/8`) are connected
//!   to directly. It is asked for every host, those a redirect leads to too.
//! - It **fails closed**: a proxy that cannot be reached, or refuses or breaks a tunnel, is an
//!   error, and `failure` says which. Nothing is retried directly or in the clear.
//!
//! Only names looked up through this `Io` are proxied (`HostName.connect`, which is what the
//! client uses), not addresses connected to with `IpAddress.connect`. An `Io` does not see a
//! request's scheme: port 443 is taken for https, and on other ports the first byte written
//! tells TLS from HTTP. The proxy is thus reached at the first write there, so the client
//! reports its failures as `WriteFailed` or `TlsInitializationFailed`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;

const Proxy = @This();

gpa: Allocator,
/// The `Io` underneath, which does all the work.
inner: Io,
/// The proxy for `http://` and for `https://` targets; null to connect directly.
http: ?Server,
https: ?Server,
/// `NO_PROXY`.
exempt: []const u8,
arena: std.heap.ArenaAllocator.State,
/// Which addresses may be connected to, for URLs that someone else chose: `isPublic`, set after
/// `init`. The address connected to is what is looked at, so a name that leads elsewhere does
/// not get around it; a proxy's own may be private. What a proxy connects to it alone knows:
/// there, addresses are looked at and names are not.
allows: ?*const fn (address: net.IpAddress) bool = null,
/// Guards the fields below, and `arena`.
mutex: Io.Mutex,
/// The hosts given made-up addresses, by the number in the address.
targets: std.ArrayList(Target),
sockets: std.AutoHashMapUnmanaged(net.Socket.Handle, *Socket),
/// `sockets.count()`, read without the mutex: with none, reads and writes go straight on.
socket_count: std.atomic.Value(usize),
message: [256]u8,
message_len: usize,

const Server = struct {
    /// A host name or an IP address (IPv6 without its brackets).
    host: []const u8,
    port: u16,
    /// The `Proxy-Authorization` line, or nothing.
    authorization: []const u8,
};

const Target = struct {
    host: []const u8,
    port: u16,

    /// `host:port`.
    pub fn format(t: Target, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}:{d}", .{ t.host, t.port });
    }
};

/// A connection to a port other than 443. The client holds a socket that is connected to
/// nothing; `real` is made at the first write, which shows what the connection is for.
const Socket = struct {
    target: Target,
    real: ?net.Socket = null,
    state: State = .unused,
    /// Whether anything was read since the last request.
    answered: bool = false,

    const State = enum {
        unused,
        /// Bytes pass unchanged: a tunnel, or a direct connection.
        raw,
        /// Forwarded http, before the space that follows the method.
        method,
        /// In the rest of the request line.
        line,
        /// In the headers and the body.
        rest,
        failed,
    };
};

pub const InitError = error{
    /// The proxy is not an `http://` one, such as `socks5://` or `https://`.
    UnsupportedProxyScheme,
    /// The proxy's URL cannot be read.
    InvalidProxy,
} || Allocator.Error;

/// Reads the variables. Proxies speak plain HTTP (`http://`, or no scheme); any other kind is
/// an error, even one that `NO_PROXY` would make unused. A URL without a port means 1080, as
/// with curl. `HTTP_PROXY` in capitals is ignored under CGI (when `REQUEST_METHOD` is set),
/// where a request's `Proxy:` header would set it; on Windows, whose variables have no case,
/// so is `http_proxy`.
///
/// `gpa` must be thread-safe when the client is used from several tasks. `p` must not move
/// until `deinit`. After an error there is nothing to `deinit`, but `failure` can be asked.
pub fn init(
    p: *Proxy,
    gpa: Allocator,
    inner: Io,
    environ: *const std.process.Environ.Map,
) InitError!void {
    p.* = .{
        .gpa = gpa,
        .inner = inner,
        .http = null,
        .https = null,
        .exempt = "",
        .arena = .init,
        .mutex = .init,
        .targets = .empty,
        .sockets = .empty,
        .socket_count = .init(0),
        .message = undefined,
        .message_len = 0,
    };
    errdefer p.freeArena();
    const all_names: []const []const u8 = &.{ "all_proxy", "ALL_PROXY" };
    const http_names = if (!environ.contains("REQUEST_METHOD"))
        &[_][]const u8{ "http_proxy", "HTTP_PROXY" } ++ all_names
    else if (builtin.os.tag == .windows) // where the two are one variable
        all_names
    else
        &[_][]const u8{"http_proxy"} ++ all_names;
    p.http = try p.fromEnv(environ, http_names);
    p.https = try p.fromEnv(environ, &.{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" });
    var arena = p.arena.promote(gpa);
    defer p.arena = arena.state;
    if (variable(environ, &.{ "no_proxy", "NO_PROXY" })) |found|
        p.exempt = try arena.allocator().dupe(u8, found.value);
}

/// Every connection made through `io` must be closed by now.
pub fn deinit(p: *Proxy) void {
    std.debug.assert(p.sockets.count() == 0);
    p.sockets.deinit(p.gpa);
    p.targets.deinit(p.gpa);
    p.freeArena();
    p.* = undefined;
}

/// The `Io` for the client: the one given to `init`, unchanged when no proxy is set.
pub fn io(p: *Proxy) Io {
    if (p.http == null and p.https == null and p.allows == null) return p.inner;
    return .{ .userdata = p, .vtable = &vtable };
}

/// What went wrong with the proxy last, for a message to people ("the proxy proxy.corp:3128
/// refused a tunnel to example.com:443 (403)"), or null if nothing did since a connection was
/// last made. Never holds the proxy's credentials. Ask once the request has failed; valid
/// until the next one.
pub fn failure(p: *Proxy) ?[]const u8 {
    p.mutex.lockUncancelable(p.inner);
    defer p.mutex.unlock(p.inner);
    return if (p.message_len == 0) null else p.message[0..p.message_len];
}

fn note(p: *Proxy, comptime fmt: []const u8, args: anytype) void {
    p.mutex.lockUncancelable(p.inner);
    defer p.mutex.unlock(p.inner);
    var w: Io.Writer = .fixed(&p.message);
    w.print(fmt, args) catch {}; // cut short when too long
    p.message_len = w.end;
}

fn freeArena(p: *Proxy) void {
    p.arena.promote(p.gpa).deinit();
}

const Variable = struct { name: []const u8, value: []const u8 };

/// The first of `names` that is set to something.
fn variable(environ: *const std.process.Environ.Map, names: []const []const u8) ?Variable {
    for (names) |name| {
        const value = std.mem.trim(u8, environ.get(name) orelse continue, " \t\r\n");
        if (value.len > 0) return .{ .name = name, .value = value };
    }
    return null;
}

fn fromEnv(
    p: *Proxy,
    environ: *const std.process.Environ.Map,
    names: []const []const u8,
) InitError!?Server {
    const found = variable(environ, names) orelse return null;
    var arena = p.arena.promote(p.gpa);
    defer p.arena = arena.state;
    return parseServer(arena.allocator(), found.value) catch |err| {
        switch (err) {
            error.OutOfMemory => {},
            error.UnsupportedProxyScheme => {
                const scheme = found.value[0..std.mem.indexOf(u8, found.value, "://").?];
                p.note("{s}: {s}:// proxies are not supported, only http://", .{
                    found.name, scheme,
                });
            },
            error.InvalidProxy => p.note("{s} is not a proxy URL such as " ++
                "http://proxy.example.com:3128", .{found.name}),
        }
        return err;
    };
}

/// Reads a proxy's URL; what it returns is in `arena` or in `text`'s own copy there.
pub fn parseServer(arena: Allocator, text: []const u8) InitError!Server {
    const rest = if (std.mem.indexOf(u8, text, "://")) |end| rest: {
        if (!std.ascii.eqlIgnoreCase(text[0..end], "http")) return error.UnsupportedProxyScheme;
        break :rest text[end + 1 ..];
    } else try std.mem.concat(arena, u8, &.{ "//", text });
    const uri = std.Uri.parseAfterScheme("http", rest) catch return error.InvalidProxy;
    const component = uri.host orelse return error.InvalidProxy;
    var host = try component.toRawMaybeAlloc(arena);
    if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']')
        host = host[1 .. host.len - 1];
    if (net.IpAddress.parse(host, 0)) |_| {} else |_| {
        net.HostName.validate(host) catch return error.InvalidProxy;
    }
    var authorization: []const u8 = "";
    if (uri.user != null or uri.password != null) {
        const user = try (uri.user orelse std.Uri.Component.empty).toRawMaybeAlloc(arena);
        const password = try (uri.password orelse std.Uri.Component.empty).toRawMaybeAlloc(arena);
        const both = try std.fmt.allocPrint(arena, "{s}:{s}", .{ user, password });
        authorization = try std.fmt.allocPrint(
            arena,
            "Proxy-Authorization: Basic {b64}\r\n",
            .{both},
        );
    }
    return .{
        .host = try arena.dupe(u8, host),
        .port = uri.port orelse 1080,
        .authorization = authorization,
    };
}

/// Whether `host` is connected to directly: a loopback name or address, or one that `list`
/// (`NO_PROXY`) names. Its entries, between commas or blanks, are `*` for every host, a
/// domain for itself and the names below it (a leading `.` or `*.` changes nothing), an IP
/// address, or a range of them (`10.0.0.0/8`); each may end in a `:port` (an address range
/// may not) to mean that port only. Names are not resolved to compare them with addresses.
pub fn isExempt(list: []const u8, host: []const u8, port: u16) bool {
    const name = std.mem.trimEnd(u8, host, ".");
    const ip: ?net.IpAddress = net.IpAddress.parse(name, 0) catch null;
    if (ip) |address| {
        if (inRange(address, .{ .ip4 = .loopback(0) }, 8)) return true;
        if (inRange(address, .{ .ip6 = .loopback(0) }, 128)) return true;
    } else if (isWithin(name, "localhost")) return true;
    var entries = std.mem.tokenizeAny(u8, list, ", \t");
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry, "*") or matches(entry, name, ip, port)) return true;
    }
    return false;
}

fn matches(entry: []const u8, name: []const u8, ip: ?net.IpAddress, port: u16) bool {
    if (std.mem.indexOfScalar(u8, entry, '/')) |slash| {
        const range = net.IpAddress.parse(entry[0..slash], 0) catch return false;
        const bits = std.fmt.parseInt(u8, entry[slash + 1 ..], 10) catch return false;
        return inRange(ip orelse return false, range, bits);
    }
    var pattern = entry;
    if (net.IpAddress.parse(entry, 0)) |_| {} else |_| {
        if (std.mem.lastIndexOfScalar(u8, entry, ':')) |colon| {
            if (colon + 1 < entry.len and entry[colon + 1] != ']' and
                !std.mem.endsWith(u8, entry, "]"))
            {
                const only = std.fmt.parseInt(u16, entry[colon + 1 ..], 10) catch return false;
                if (only != port) return false;
                pattern = entry[0..colon];
            }
        }
        pattern = std.mem.trim(u8, pattern, "[]");
    }
    pattern = std.mem.trimEnd(u8, pattern, ".");
    if (net.IpAddress.parse(pattern, 0)) |address| {
        return inRange(ip orelse return false, address, if (address == .ip4) 32 else 128);
    } else |_| {}
    if (std.mem.startsWith(u8, pattern, "*.")) pattern = pattern[1..];
    pattern = std.mem.trimStart(u8, pattern, ".");
    return pattern.len > 0 and ip == null and isWithin(name, pattern);
}

/// How `failure` ends for what `allows` keeps from.
pub const not_allowed = " is not one to connect to: it is in a private network";

/// Whether `address` is one of the Internet's, by the registries of RFC 6890, and not of this
/// machine, of a network of its own, or of nothing.
pub fn isPublic(address: net.IpAddress) bool {
    const ip4 = switch (address) {
        .ip4 => |ip4| ip4.bytes,
        .ip6 => |ip6| ip4: {
            const b = ip6.bytes;
            // An IPv4 address in it is the one that counts: `::ffff:a.b.c.d`, and NAT64's.
            if (isIn(address, .{ "::ffff:0.0.0.0", 96 }) or isIn(address, .{ "64:ff9b::", 96 }))
                break :ip4 b[12..16].*;
            for ([_]Range{
                .{ "2001::", 23 }, // Teredo among them
                .{ "2001:db8::", 32 },
                .{ "2002::", 16 }, // 6to4
                .{ "3fff::", 20 },
            }) |range| if (isIn(address, range)) return false;
            return isIn(address, .{ "2000::", 3 });
        },
    };
    const v4: net.IpAddress = .{ .ip4 = .{ .bytes = ip4, .port = 0 } };
    for ([_]Range{
        .{ "0.0.0.0", 8 },     .{ "10.0.0.0", 8 },      .{ "100.64.0.0", 10 },
        .{ "127.0.0.0", 8 },   .{ "169.254.0.0", 16 },  .{ "172.16.0.0", 12 },
        .{ "192.0.0.0", 24 },  .{ "192.0.2.0", 24 },    .{ "192.168.0.0", 16 },
        .{ "198.18.0.0", 15 }, .{ "198.51.100.0", 24 }, .{ "203.0.113.0", 24 },
        .{ "224.0.0.0", 3 },
    }) |range| if (isIn(v4, range)) return false;
    return true;
}

const Range = struct { []const u8, u8 };

fn isIn(address: net.IpAddress, range: Range) bool {
    return inRange(address, net.IpAddress.parse(range[0], 0) catch unreachable, range[1]);
}

/// Whether `name` is `domain`, or below it.
fn isWithin(name: []const u8, domain: []const u8) bool {
    if (!std.ascii.endsWithIgnoreCase(name, domain)) return false;
    return name.len == domain.len or name[name.len - domain.len - 1] == '.';
}

/// Whether the first `bits` bits of `a` are those of `range`.
fn inRange(a: net.IpAddress, range: net.IpAddress, bits: u8) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(range)) return false;
    const x: []const u8, const y: []const u8 = switch (a) {
        .ip4 => .{ &a.ip4.bytes, &range.ip4.bytes },
        .ip6 => .{ &a.ip6.bytes, &range.ip6.bytes },
    };
    if (bits > x.len * 8) return false;
    const whole = bits / 8;
    if (!std.mem.eql(u8, x[0..whole], y[0..whole])) return false;
    const left: u3 = @intCast(bits % 8);
    return left == 0 or (x[whole] ^ y[whole]) >> @intCast(8 - @as(u4, left)) == 0;
}

/// Whether connections to `host:port` need nothing from this `Proxy`.
fn isDirect(p: *const Proxy, host: []const u8, port: u16) bool {
    const unproxied = p.https == null and (port == 443 or p.http == null);
    return unproxied or isExempt(p.exempt, host, port);
}

// Made-up addresses: `100::<n>`, in the prefix RFC 6666 keeps for discarding, with a flow
// label no lookup returns, so a real address is never taken for one of them.

const address_prefix = [_]u8{ 0x01, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
const address_flow = 0x70726f78;

/// The made-up address of a target, the same one each time.
fn addressOf(p: *Proxy, host: []const u8, port: u16) error{ OutOfMemory, Canceled }!net.IpAddress {
    try p.mutex.lock(p.inner);
    defer p.mutex.unlock(p.inner);
    const n = for (p.targets.items, 0..) |t, i| {
        if (t.port == port and std.mem.eql(u8, t.host, host)) break i;
    } else n: {
        var arena = p.arena.promote(p.gpa);
        defer p.arena = arena.state;
        const owned = try arena.allocator().dupe(u8, host);
        try p.targets.append(p.gpa, .{ .host = owned, .port = port });
        break :n p.targets.items.len - 1;
    };
    var bytes: [16]u8 = undefined;
    bytes[0..12].* = address_prefix;
    std.mem.writeInt(u32, bytes[12..], @intCast(n), .big);
    return .{ .ip6 = .{ .port = port, .bytes = bytes, .flow = address_flow } };
}

/// The target a made-up address stands for; null for any other address.
fn targetOf(
    p: *Proxy,
    address: *const net.IpAddress,
) error{ AddressUnavailable, Canceled }!?Target {
    const ip6 = switch (address.*) {
        .ip6 => |ip6| ip6,
        .ip4 => return null,
    };
    if (ip6.flow != address_flow or !std.mem.eql(u8, ip6.bytes[0..12], &address_prefix))
        return null;
    try p.mutex.lock(p.inner);
    defer p.mutex.unlock(p.inner);
    const n = std.mem.readInt(u32, ip6.bytes[12..], .big);
    if (n >= p.targets.items.len) return error.AddressUnavailable;
    return p.targets.items[n];
}

// Connecting.

const ConnectError = net.IpAddress.ConnectError;

/// A connection to `host`, resolved by the inner `Io`.
fn dial(
    p: *Proxy,
    host: []const u8,
    port: u16,
    options: net.IpAddress.ConnectOptions,
) net.HostName.ConnectError!net.Socket {
    const stream = if (net.IpAddress.parse(host, port)) |address|
        try address.connect(p.inner, options)
    else |_|
        try net.HostName.connect(.{ .bytes = host }, p.inner, port, options);
    return stream.socket;
}

/// A connection to the proxy itself.
fn dialServer(
    p: *Proxy,
    server: Server,
    options: net.IpAddress.ConnectOptions,
) ConnectError!net.Socket {
    return p.dial(server.host, server.port, options) catch |err| {
        if (err != error.Canceled)
            p.note("cannot connect to the proxy {s}:{d}: {t}", .{ server.host, server.port, err });
        return switch (err) {
            error.UnknownHostName,
            error.ResolvConfParseFailed,
            error.InvalidDnsARecord,
            error.InvalidDnsAAAARecord,
            error.InvalidDnsCnameRecord,
            error.NameServerFailure,
            error.NoAddressReturned,
            error.DetectingNetworkConfigurationFailed,
            => error.HostUnreachable,
            error.AddressInUse => error.AddressUnavailable,
            else => |e| e,
        };
    };
}

/// A connection to `target` through the proxy, once it has agreed to one.
fn tunnel(
    p: *Proxy,
    server: Server,
    target: Target,
    options: net.IpAddress.ConnectOptions,
) ConnectError!net.Socket {
    const socket = try p.dialServer(server, options);
    errdefer socket.close(p.inner);
    const status = p.requestTunnel(socket, server, target) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        p.note("the proxy {s}:{d} broke off the tunnel to {f} ({t})", .{
            server.host, server.port, target, err,
        });
        return error.ConnectionResetByPeer;
    };
    if (status / 100 == 2) {
        p.forgetFailure();
        return socket;
    }
    if (status == 407) {
        p.note("the proxy {s}:{d} {s} (407)", .{
            server.host, server.port,
            if (server.authorization.len == 0)
                "asks for a user name and password"
            else
                "does not accept the user name and password",
        });
        return error.AccessDenied;
    }
    p.note("the proxy {s}:{d} refused a tunnel to {f} ({d})", .{
        server.host, server.port, target, status,
    });
    return error.ConnectionRefused;
}

fn forgetFailure(p: *Proxy) void {
    p.mutex.lockUncancelable(p.inner);
    defer p.mutex.unlock(p.inner);
    p.message_len = 0;
}

/// Asks for the tunnel, and returns the status of the answer.
fn requestTunnel(p: *Proxy, socket: net.Socket, server: Server, target: Target) !u16 {
    const stream: net.Stream = .{ .socket = socket };
    var out_buffer: [512]u8 = undefined;
    var out = stream.writer(p.inner, &out_buffer);
    out.interface.print("CONNECT {f} HTTP/1.1\r\nHost: {f}\r\n{s}\r\n", .{
        target, target, server.authorization,
    }) catch return out.err.?;
    out.interface.flush() catch return out.err.?;

    var buffer: [8 * 1024]u8 = undefined;
    var len: usize = 0;
    while (true) {
        if (len == buffer.len) return error.ReplyTooLong;
        var into = [_][]u8{buffer[len..]};
        const n = (try stream.readWithControl(p.inner, &into, &.{})).data_len;
        if (n == 0) return error.EndOfStream;
        len += n;
        if (try parseReply(buffer[0..len])) |status| return status;
    }
}

/// The status in the proxy's answer to `CONNECT`, or null while its head is not whole.
/// Both protocols used in a tunnel start with the client, so bytes after the head of a
/// success are not the target's: an error.
pub fn parseReply(bytes: []const u8) error{InvalidReply}!?u16 {
    const start = "HTTP/1.";
    const known = @min(bytes.len, start.len);
    if (!std.mem.eql(u8, bytes[0..known], start[0..known])) return error.InvalidReply;
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return null;
    if (end < 12 or bytes[8] != ' ') return error.InvalidReply;
    for (bytes[9..12]) |c| if (!std.ascii.isDigit(c)) return error.InvalidReply;
    if (end > 12 and bytes[12] != ' ' and bytes[12] != '\r') return error.InvalidReply;
    const status = std.fmt.parseInt(u16, bytes[9..12], 10) catch unreachable;
    if (status < 200) return error.InvalidReply;
    if (status / 100 == 2 and end + 4 != bytes.len) return error.InvalidReply;
    return status;
}

// The sockets of connections to ports other than 443.

fn track(p: *Proxy, target: Target) (ConnectError || Allocator.Error)!net.Socket {
    // Connected to nothing, and never used: it is there for its handle.
    const placeholder = net.IpAddress.bind(
        &.{ .ip4 = .loopback(0) },
        p.inner,
        .{ .mode = .dgram },
    ) catch |err| return switch (err) {
        error.AddressInUse => error.AddressUnavailable,
        else => |e| e,
    };
    errdefer placeholder.close(p.inner);
    const socket = try p.gpa.create(Socket);
    errdefer p.gpa.destroy(socket);
    socket.* = .{ .target = target };
    try p.mutex.lock(p.inner);
    defer p.mutex.unlock(p.inner);
    try p.sockets.putNoClobber(p.gpa, placeholder.handle, socket);
    p.socket_count.store(p.sockets.count(), .release);
    return placeholder;
}

/// Used by one task at a time, as the client's connections are.
fn tracked(p: *Proxy, handle: net.Socket.Handle) ?*Socket {
    if (p.socket_count.load(.acquire) == 0) return null;
    p.mutex.lockUncancelable(p.inner);
    defer p.mutex.unlock(p.inner);
    return p.sockets.get(handle);
}

const WriteError = Io.Operation.NetWrite.Error || Io.Cancelable;

/// Makes the connection a first write of `first` needs.
fn establish(p: *Proxy, s: *Socket, first: []const u8) (WriteError || ConnectError)!void {
    s.state = .failed;
    const tls = first[0] == 0x16; // a TLS handshake record
    // HTTP/2 cannot be forwarded as HTTP/1.1 is.
    const tunneled = tls or std.mem.startsWith(u8, first, "PRI * HTTP/2.0");
    const options: net.IpAddress.ConnectOptions = .{ .mode = .stream };
    if (if (tls) p.https else p.http) |server| {
        s.real = if (tunneled)
            try p.tunnel(server, s.target, options)
        else
            try p.dialServer(server, options);
        s.state = if (tunneled) .raw else .method;
        p.forgetFailure();
        return;
    }
    if (p.allows != null) {
        // `dial` would look the name up where no address is looked at.
        // shortcut: only https on a port other than 443 past a proxy for http alone comes
        // here; give `dial` an `Io` that checks if someone has that.
        p.note("cannot tell where a connection to {f} would go without a proxy", .{s.target});
        return error.HostUnreachable;
    }
    s.real = p.dial(s.target.host, s.target.port, options) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        p.note("cannot connect to {f}: {t}", .{ s.target, err });
        return error.HostUnreachable;
    };
    s.state = .raw;
}

fn write(p: *Proxy, s: *Socket, op: Io.Operation.NetWrite) WriteError!usize {
    const bytes: []const u8 = if (op.header.len > 0) op.header else for (op.data, 1..) |data, i| {
        if (data.len > 0 and (i < op.data.len or op.splat > 0)) break data;
    } else return 0;
    if (s.state == .unused) p.establish(s, bytes) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.AccessDenied, error.ConnectionRefused => error.ConnectionRefused,
        error.ConnectionResetByPeer => error.ConnectionResetByPeer,
        error.NetworkDown => error.NetworkDown,
        error.NetworkUnreachable => error.NetworkUnreachable,
        error.SystemResources => error.SystemResources,
        else => error.HostUnreachable,
    };
    // A kept connection carries one request after another; the next starts once the last was
    // answered. (An answer can also come before a body, to `Expect: 100-continue`.)
    if (s.state == .rest and s.answered and isRequestStart(bytes)) s.state = .method;
    s.answered = false;
    const stream: net.Stream = .{ .socket = s.real orelse return error.SocketUnconnected };
    var buffer: [512]u8 = undefined;
    var out = stream.writer(p.inner, &buffer);
    const w = &out.interface;
    switch (s.state) {
        .unused, .failed => return error.SocketUnconnected,
        .raw, .rest => {
            var forwarded = op;
            forwarded.socket_handle = stream.socket.handle;
            return (try p.inner.operate(.{ .net_write = forwarded })).net_write;
        },
        // `GET /path HTTP/1.1` becomes `GET http://host/path HTTP/1.1`, and is followed by the
        // credentials.
        .method => {
            const end = std.mem.indexOfScalar(u8, bytes, ' ') orelse {
                w.writeAll(bytes) catch return out.err.?;
                w.flush() catch return out.err.?;
                return bytes.len;
            };
            w.writeAll(bytes[0 .. end + 1]) catch return out.err.?;
            w.print("http://{s}", .{s.target.host}) catch return out.err.?;
            if (s.target.port != 80) w.print(":{d}", .{s.target.port}) catch return out.err.?;
            w.flush() catch return out.err.?;
            s.state = .line;
            return end + 1;
        },
        .line => {
            const end = if (std.mem.indexOfScalar(u8, bytes, '\n')) |i| i + 1 else bytes.len;
            w.writeAll(bytes[0..end]) catch return out.err.?;
            if (bytes[end - 1] == '\n') {
                w.writeAll(p.http.?.authorization) catch return out.err.?;
                s.state = .rest;
            }
            w.flush() catch return out.err.?;
            return end;
        },
    }
}

/// Whether `bytes` start as a request line does: a method, a space, and a path (which may
/// be left for the next write).
fn isRequestStart(bytes: []const u8) bool {
    const end = std.mem.indexOfNone(u8, bytes, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") orelse return false;
    if (end == 0 or bytes[end] != ' ') return false;
    return end + 1 == bytes.len or bytes[end + 1] == '/';
}

// The `Io`: every function of the inner one, passed on, but for these.

const overrides = struct {
    fn self(userdata: ?*anyopaque) *Proxy {
        return @ptrCast(@alignCast(userdata.?));
    }

    pub fn netLookup(
        userdata: ?*anyopaque,
        host: net.HostName,
        resolved: *Io.Queue(net.HostName.LookupResult),
        options: net.HostName.LookupOptions,
    ) net.HostName.LookupError!void {
        const p = self(userdata);
        if (p.allows) |allows| if (net.IpAddress.parse(host.bytes, 0)) |address| {
            if (!allows(address)) {
                resolved.close(p.inner);
                p.note("{s}" ++ not_allowed, .{host.bytes});
                return error.UnknownHostName;
            }
        } else |_| {};
        if (p.isDirect(host.bytes, options.port))
            return p.inner.vtable.netLookup(p.inner.userdata, host, resolved, options);
        defer resolved.close(p.inner);
        const address = p.addressOf(host.bytes, options.port) catch |err| return switch (err) {
            error.OutOfMemory => error.SystemResources,
            error.Canceled => error.Canceled,
        };
        var results: [2]net.HostName.LookupResult = .{ .{ .address = address }, undefined };
        var count: usize = 1;
        if (options.canonical_name_buffer) |buffer| {
            @memcpy(buffer[0..host.bytes.len], host.bytes);
            results[1] = .{ .canonical_name = .{ .bytes = buffer[0..host.bytes.len] } };
            count = 2;
        }
        resolved.putAll(p.inner, results[0..count]) catch |err| switch (err) {
            error.Closed => unreachable, // stays open until this function returns
            error.Canceled => return error.Canceled,
        };
    }

    pub fn netConnectIp(
        userdata: ?*anyopaque,
        address: *const net.IpAddress,
        options: net.IpAddress.ConnectOptions,
    ) ConnectError!net.Socket {
        const p = self(userdata);
        const target = try p.targetOf(address) orelse {
            if (p.allows) |allows| if (!allows(address.*)) {
                p.note("the address" ++ not_allowed, .{});
                return error.HostUnreachable;
            };
            return p.inner.vtable.netConnectIp(p.inner.userdata, address, options);
        };
        if (target.port == 443) return p.tunnel(p.https.?, target, options);
        return p.track(target) catch |err| switch (err) {
            error.OutOfMemory => error.SystemResources,
            else => |e| e,
        };
    }

    // Batches (`operateTimeout`) are not looked into: the client starts none on its sockets.
    pub fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const p = self(userdata);
        var forwarded = op;
        switch (forwarded) {
            .net_write => |*o| if (p.tracked(o.socket_handle)) |s| {
                return .{ .net_write = p.write(s, o.*) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => |e| e,
                } };
            },
            .net_read => |*o| if (p.tracked(o.socket_handle)) |s| {
                const real = s.real orelse return .{ .net_read = error.SocketUnconnected };
                s.answered = true;
                o.socket_handle = real.handle;
            },
            else => {},
        }
        return p.inner.vtable.operate(p.inner.userdata, forwarded);
    }

    pub fn netWriteFile(
        userdata: ?*anyopaque,
        handle: net.Socket.Handle,
        header: []const u8,
        file: *Io.File.Reader,
        limit: Io.Limit,
    ) net.Stream.Writer.WriteFileError!usize {
        const p = self(userdata);
        // The caller falls back to reading the file and writing what it read.
        if (p.tracked(handle) != null) return error.Unimplemented;
        return p.inner.vtable.netWriteFile(p.inner.userdata, handle, header, file, limit);
    }

    pub fn netShutdown(
        userdata: ?*anyopaque,
        handle: net.Socket.Handle,
        how: net.ShutdownHow,
    ) net.ShutdownError!void {
        const p = self(userdata);
        const real = if (p.tracked(handle)) |s|
            (s.real orelse return error.SocketUnconnected).handle
        else
            handle;
        return p.inner.vtable.netShutdown(p.inner.userdata, real, how);
    }

    pub fn netClose(userdata: ?*anyopaque, sockets: []const net.Socket) void {
        const p = self(userdata);
        for (sockets) |socket| {
            const s = p.tracked(socket.handle) orelse continue;
            {
                p.mutex.lockUncancelable(p.inner);
                defer p.mutex.unlock(p.inner);
                _ = p.sockets.remove(socket.handle);
                p.socket_count.store(p.sockets.count(), .release);
            }
            if (s.real) |real| real.close(p.inner);
            p.gpa.destroy(s);
        }
        p.inner.vtable.netClose(p.inner.userdata, sockets);
    }
};

/// The network functions of `Io` this file was written against. A new one could be a way
/// around the proxy, so it does not compile until it was looked at.
const net_functions = [_][]const u8{
    "netListenIp",  "netAccept",               "netBindIp",
    "netConnectIp", "netListenUnix",           "netConnectUnix",
    "netWriteFile", "netSocketCreatePair",     "netClose",
    "netShutdown",  "netInterfaceNameResolve", "netInterfaceName",
    "netLookup",
};

const vtable: Io.VTable = v: {
    @setEvalBranchQuota(20_000);
    var v: Io.VTable = undefined;
    for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
        if (std.mem.startsWith(u8, name, "net")) {
            for (net_functions) |known| {
                if (std.mem.eql(u8, known, name)) break;
            } else @compileError("sys.Proxy does not know std.Io's " ++ name);
        }
        @field(v, name) = if (@hasDecl(overrides, name))
            @field(overrides, name)
        else
            forward(name);
    }
    break :v v;
};

/// The function of the inner `Io` called `name`, for a caller that holds this one.
fn forward(comptime name: []const u8) @FieldType(Io.VTable, name) {
    const Function = @typeInfo(@FieldType(Io.VTable, name)).pointer.child;
    const info = @typeInfo(Function).@"fn";
    const R = info.return_type.?;
    const P = info.param_types;
    const f = struct {
        fn call(userdata: ?*anyopaque, args: anytype) R {
            const inner = overrides.self(userdata).inner;
            return @call(.auto, @field(inner.vtable, name), .{inner.userdata} ++ args);
        }
        fn f1(u: ?*anyopaque) R {
            return call(u, .{});
        }
        fn f2(u: ?*anyopaque, a: P[1].?) R {
            return call(u, .{a});
        }
        fn f3(u: ?*anyopaque, a: P[1].?, b: P[2].?) R {
            return call(u, .{ a, b });
        }
        fn f4(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?) R {
            return call(u, .{ a, b, c });
        }
        fn f5(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?) R {
            return call(u, .{ a, b, c, d });
        }
        fn f6(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?, e: P[5].?) R {
            return call(u, .{ a, b, c, d, e });
        }
        fn f7(
            u: ?*anyopaque,
            a: P[1].?,
            b: P[2].?,
            c: P[3].?,
            d: P[4].?,
            e: P[5].?,
            g: P[6].?,
        ) R {
            return call(u, .{ a, b, c, d, e, g });
        }
    };
    return switch (P.len) {
        1 => f.f1,
        2 => f.f2,
        3 => f.f3,
        4 => f.f4,
        5 => f.f5,
        6 => f.f6,
        7 => f.f7,
        else => @compileError("std.Io's " ++ name ++ " takes more arguments than expected"),
    };
}

const testing = std.testing;

test isExempt {
    const list = "example.com, .corp.test,*.wild.test 10.0.0.0/8,192.168.1.7,[fd00::1]:8080," ++
        "fd00:1::/33,only.test:8443,::2,bad/99,300.0.0.0/8";
    const yes = [_]struct { []const u8, u16 }{
        .{ "example.com", 443 },  .{ "EXAMPLE.com.", 443 }, .{ "a.b.example.com", 80 },
        .{ "corp.test", 443 },    .{ "x.corp.test", 443 },  .{ "a.wild.test", 443 },
        .{ "10.200.3.4", 443 },   .{ "192.168.1.7", 443 },  .{ "fd00::1", 8080 },
        .{ "fd00:1:0:1::", 443 }, .{ "only.test", 8443 },   .{ "a.only.test", 8443 },
        .{ "::2", 1 },            .{ "localhost", 443 },    .{ "app.localhost", 80 },
        .{ "127.0.0.1", 80 },     .{ "127.9.9.9", 80 },     .{ "::1", 80 },
        .{ "LOCALHOST.", 80 },
    };
    for (yes) |case| try testing.expect(isExempt(list, case[0], case[1]));
    const no = [_]struct { []const u8, u16 }{
        .{ "notexample.com", 443 }, .{ "example.com.evil.test", 443 }, .{ "11.0.0.1", 443 },
        .{ "192.168.1.77", 443 },   .{ "fd00::1", 443 },               .{ "only.test", 443 },
        .{ "fd00:1:8000::", 443 },  .{ "notlocalhost", 80 },           .{ "300.0.0.0", 80 },
        .{ "10.example.net", 443 },
    };
    for (no) |case| try testing.expect(!isExempt(list, case[0], case[1]));
    try testing.expect(isExempt("*", "anything.test", 1));
    try testing.expect(!isExempt("", "anything.test", 1));
    try testing.expect(!isExempt(". , : :80 / [] ", "anything.test", 80));
}

test parseServer {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try parseServer(arena, "http://proxy.corp:3128/");
    try testing.expectEqualStrings("proxy.corp", plain.host);
    try testing.expectEqual(3128, plain.port);
    try testing.expectEqualStrings("", plain.authorization);
    const bare = try parseServer(arena, "me:p%40ss@10.0.0.1");
    try testing.expectEqualStrings("10.0.0.1", bare.host);
    try testing.expectEqual(1080, bare.port);
    // "me:p@ss"
    const basic = "Proxy-Authorization: Basic bWU6cEBzcw==\r\n";
    try testing.expectEqualStrings(basic, bare.authorization);
    try testing.expectEqualStrings("::1", (try parseServer(arena, "HTTP://[::1]:8080")).host);
    // Longer than the 255 bytes `std.http.Client` has room for.
    const long = try parseServer(arena, "http://" ++ @as([400]u8, @splat('u')) ++ "@p.test:1");
    try testing.expect(long.authorization.len > 400);
    for ([_][]const u8{ "https://p.test", "socks5://p.test:1", "socks5h://p.test" }) |text|
        try testing.expectError(error.UnsupportedProxyScheme, parseServer(arena, text));
    for ([_][]const u8{
        "http://", "http://a b", "http://p.test:99999", "http://p_q!", "http://[::1",
    }) |text| try testing.expectError(error.InvalidProxy, parseServer(arena, text));
}

test parseReply {
    try testing.expectEqual(null, try parseReply(""));
    try testing.expectEqual(null, try parseReply("HTTP/1.1 200 OK\r\nA: b\r\n"));
    try testing.expectEqual(200, (try parseReply("HTTP/1.1 200 OK\r\nA: b\r\n\r\n")).?);
    try testing.expectEqual(200, (try parseReply("HTTP/1.0 200\r\n\r\n")).?);
    try testing.expectEqual(407, (try parseReply("HTTP/1.1 407 Auth\r\n\r\n<html>")).?);
    for ([_][]const u8{
        "SSH-2.0-x\r\n",                "HTTP/1.1 2000 OK\r\n\r\n", "HTTP/1.1 2x0 OK\r\n\r\n",
        "HTTP/1.1 200 OK\r\n\r\nearly", "HTTP/1.1\r\n\r\n",         "HTTP/1.1 100 Continue\r\n\r\n",
    }) |reply| try testing.expectError(error.InvalidReply, parseReply(reply));
}

/// A proxy, or an origin, on the loopback. It answers the requests of one connection after
/// another from `answers`, and keeps what it was sent.
const TestServer = struct {
    listener: net.Server,
    /// One per request head read. Empty: say nothing, until the client goes.
    answers: []const []const u8,
    seen_buffer: [16 * 1024]u8 = undefined,
    seen: Io.Writer = undefined,
    connections: usize = 0,

    /// In `answers`: after it, what comes next is recorded raw and the connection closed.
    const tunnel_ok = "HTTP/1.1 200 Connection established\r\n\r\n";

    fn start(s: *TestServer, answers: []const []const u8) !Io.Future(Io.Cancelable!void) {
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        s.* = .{ .listener = try any.listen(testing.io, .{}), .answers = answers };
        s.seen = .fixed(&s.seen_buffer);
        return testing.io.concurrent(serve, .{s});
    }

    fn port(s: *const TestServer) u16 {
        return s.listener.socket.address.getPort();
    }

    fn serve(s: *TestServer) Io.Cancelable!void {
        const io_ = testing.io;
        var next: usize = 0;
        while (next < s.answers.len) {
            const stream = s.listener.accept(io_) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            defer stream.close(io_);
            s.connections += 1;
            var buffer: [4096]u8 = undefined;
            var reader = stream.reader(io_, &buffer);
            var out = stream.writer(io_, &.{});
            while (next < s.answers.len) {
                while (reader.interface.takeDelimiterInclusive('\n')) |line| {
                    s.seen.writeAll(line) catch return;
                    if (line.len <= 2) break;
                } else |_| {
                    if (reader.err) |err| if (err == error.Canceled) return error.Canceled;
                    break;
                }
                const answer = s.answers[next];
                next += 1;
                out.interface.writeAll(answer) catch {};
                if (answer.len == 0) {
                    _ = reader.interface.discardRemaining() catch {};
                    if (reader.err) |err| if (err == error.Canceled) return error.Canceled;
                } else if (std.mem.eql(u8, answer, tunnel_ok)) {
                    // The whole of the first TLS record, or whatever else was sent.
                    const head = reader.interface.peek(5) catch "";
                    if (head.len == 5 and head[0] == 0x16) {
                        const len = std.mem.readInt(u16, head[3..5], .big);
                        const record = reader.interface.take(5 + @as(usize, len)) catch "";
                        s.seen.writeAll(record) catch {};
                    } else s.seen.writeAll(reader.interface.buffered()) catch {};
                    break;
                }
            }
        }
    }

    fn expectSeen(s: *TestServer, wanted: []const u8) !void {
        if (std.mem.indexOf(u8, s.seen.buffered(), wanted) != null) return;
        std.debug.print("not sent: {s}\nbut: {s}\n", .{ wanted, s.seen.buffered() });
        return error.TestUnexpectedResult;
    }

    fn expectNotSeen(s: *TestServer, unwanted: []const u8) !void {
        try testing.expectEqual(null, std.mem.indexOf(u8, s.seen.buffered(), unwanted));
    }
};

/// `testing.io`, except that every name is at 127.0.0.1: nothing leaves the machine.
fn loopbackIo() Io {
    const local = struct {
        fn lookup(
            _: ?*anyopaque,
            _: net.HostName,
            resolved: *Io.Queue(net.HostName.LookupResult),
            options: net.HostName.LookupOptions,
        ) net.HostName.LookupError!void {
            defer resolved.close(testing.io);
            resolved.putOne(testing.io, .{
                .address = .{ .ip4 = .loopback(options.port) },
            }) catch |err| switch (err) {
                error.Closed => unreachable,
                error.Canceled => return error.Canceled,
            };
        }
        var table: Io.VTable = undefined;
    };
    local.table = testing.io.vtable.*;
    local.table.netLookup = local.lookup;
    return .{ .userdata = testing.io.userdata, .vtable = &local.table };
}

/// A client whose `HTTPS_PROXY`, `HTTP_PROXY`, and `NO_PROXY` are the values given.
const TestClient = struct {
    proxy: Proxy,
    client: std.http.Client,
    body_buffer: [256]u8 = undefined,
    body: Io.Writer = undefined,

    fn start(c: *TestClient, variables: []const [2][]const u8) !void {
        var environ: std.process.Environ.Map = .init(testing.allocator);
        defer environ.deinit();
        for (variables) |v| try environ.put(v[0], v[1]);
        try c.proxy.init(testing.allocator, loopbackIo(), &environ);
        // `now` keeps it from loading the system's certificates, which no test needs.
        c.client = .{
            .allocator = testing.allocator,
            .io = c.proxy.io(),
            .now = Io.Clock.real.now(testing.io),
        };
    }

    fn stop(c: *TestClient) void {
        c.client.deinit();
        c.proxy.deinit();
    }

    fn get(c: *TestClient, url: []const u8) std.http.Client.FetchError!std.http.Status {
        c.body = .fixed(&c.body_buffer);
        const result = try c.client.fetch(.{
            .location = .{ .url = url },
            .response_writer = &c.body,
            .headers = .{ .authorization = .{ .override = "Bearer TOKEN" } },
        });
        return result.status;
    }
};

fn proxyUrl(buffer: []u8, user: []const u8, server: *const TestServer) ![]const u8 {
    return std.fmt.bufPrint(buffer, "http://{s}127.0.0.1:{d}", .{ user, server.port() });
}

const hi = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi";

test "https goes through a tunnel that carries TLS for the target, with the credentials" {
    var server: TestServer = undefined;
    var serving = try server.start(&.{ TestServer.tunnel_ok, TestServer.tunnel_ok });
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    var c: TestClient = undefined;
    try c.start(&.{.{ "HTTPS_PROXY", try proxyUrl(&buffer, "me:pw@", &server) }});
    defer c.stop();
    // The server hangs up after the client's first record: there is no TLS server here.
    try testing.expectError(error.TlsInitializationFailed, c.get("https://a.test/secret"));
    // Another port, where TLS is known by its first byte.
    try testing.expectError(error.TlsInitializationFailed, c.get("https://b.test:8443/secret"));
    try serving.await(testing.io);
    try server.expectSeen("CONNECT a.test:443 HTTP/1.1\r\nHost: a.test:443\r\n" ++
        "Proxy-Authorization: Basic bWU6cHc=\r\n\r\n\x16\x03");
    try server.expectSeen("CONNECT b.test:8443 HTTP/1.1\r\nHost: b.test:8443\r\n" ++
        "Proxy-Authorization: Basic bWU6cHc=\r\n\r\n\x16\x03");
    // The server name the certificate is checked against (RFC 6066: type, length, name).
    try server.expectSeen("\x00\x00\x06a.test");
    try server.expectSeen("\x00\x00\x06b.test");
    try server.expectNotSeen("secret");
    try server.expectNotSeen("TOKEN");
}

test "a refused or broken tunnel is an error, and nothing is sent another way" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "HTTP/1.1 403 Forbidden\r\n\r\n", "", "refused a tunnel to a.test:443 (403)" },
        .{ "HTTP/1.1 502 Bad Gateway\r\n\r\n", "", "refused a tunnel to a.test:443 (502)" },
        .{ "HTTP/1.1 407 No\r\n\r\n", "", "asks for a user name and password (407)" },
        .{ "HTTP/1.1 407 No\r\n\r\n", "me:hunter2@", "accept the user name and password (407)" },
        .{ "HTTP/1.1 200 OK\r\n\r\n\x15\x03", "", "the tunnel to a.test:443 (InvalidReply)" },
        .{ "nonsense\r\n\r\n", "", "broke off the tunnel to a.test:443 (InvalidReply)" },
    };
    for (cases) |case| for ([_][]const u8{ "https://a.test/s", "https://a.test:8443/s" }) |url| {
        var server: TestServer = undefined;
        var serving = try server.start(&.{ case[0], hi, hi });
        defer server.listener.deinit(testing.io);
        defer serving.cancel(testing.io) catch {};
        var buffer: [64]u8 = undefined;
        var c: TestClient = undefined;
        try c.start(&.{.{ "ALL_PROXY", try proxyUrl(&buffer, case[1], &server) }});
        defer c.stop();
        if (c.get(url)) |_| return error.TestUnexpectedResult else |_| {}
        const message = c.proxy.failure().?;
        try testing.expectEqual(null, std.mem.indexOf(u8, message, "hunter2"));
        if (std.mem.endsWith(u8, url, ".test/s"))
            try testing.expect(std.mem.endsWith(u8, message, case[2]));
        try testing.expectEqual(1, server.connections);
        try server.expectNotSeen("GET");
        try server.expectNotSeen("TOKEN");
    };
}

test "a proxy that is not there is an error" {
    const any: net.IpAddress = .{ .ip4 = .loopback(0) };
    // Held, or another program could get the port meanwhile.
    const gone = try any.bind(testing.io, .{ .mode = .stream });
    defer gone.close(testing.io);
    const port = gone.address.getPort();
    var buffer: [64]u8 = undefined;
    var c: TestClient = undefined;
    try c.start(&.{.{ "ALL_PROXY", try std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{port}) }});
    defer c.stop();
    try testing.expectError(error.ConnectionRefused, c.get("https://a.test/"));
    const start = "cannot connect to the proxy 127.0.0.1:";
    try testing.expect(std.mem.startsWith(u8, c.proxy.failure().?, start));
    try testing.expectError(error.WriteFailed, c.get("http://a.test/"));
}

test "HTTP/2 without TLS goes through a tunnel to the proxy for http" {
    var server: TestServer = undefined;
    var serving = try server.start(&.{TestServer.tunnel_ok});
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    var c: TestClient = undefined;
    try c.start(&.{.{ "HTTP_PROXY", try proxyUrl(&buffer, "", &server) }});
    defer c.stop();
    const host: net.HostName = try .init("a.test");
    const stream = try host.connect(c.proxy.io(), 50051, .{ .mode = .stream });
    defer stream.close(c.proxy.io());
    var out = stream.writer(c.proxy.io(), &.{});
    try out.interface.writeAll("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
    try serving.await(testing.io);
    try server.expectSeen("CONNECT a.test:50051 HTTP/1.1\r\nHost: a.test:50051\r\n\r\n" ++
        "PRI * HTTP/2.0");
}

test "HTTP/2 goes only where `allows` lets it, through a proxy and without one" {
    var server: TestServer = undefined;
    var serving = try server.start(&.{TestServer.tunnel_ok});
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    const here = try proxyUrl(&buffer, "", &server);
    // Without a proxy for it, the machine itself would look up a name.
    for ([_][]const [2][]const u8{ &.{}, &.{.{ "HTTPS_PROXY", here }}, &.{
        .{ "HTTP_PROXY", here },
    } }, 0..) |variables, i| {
        var c: TestClient = undefined;
        try c.start(variables);
        defer c.stop();
        c.proxy.allows = isPublic;
        const through = c.proxy.io();
        for ([_][]const u8{ "10.0.0.1", "127.0.0.1", "localhost", "a.test" }) |name| {
            const is_tunneled = i == 2 and std.mem.eql(u8, name, "a.test");
            const host: net.HostName = try .init(name);
            const connected = host.connect(through, server.port(), .{ .mode = .stream });
            const sent = if (connected) |stream| sent: {
                defer stream.close(through);
                var out = stream.writer(through, &.{});
                break :sent out.interface.writeAll("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
            } else |err| err;
            if (is_tunneled) try sent else {
                try testing.expect(std.meta.isError(sent));
                try testing.expect(c.proxy.failure() != null);
            }
        }
    }
    try serving.await(testing.io);
    try testing.expectEqual(1, server.connections);
    try server.expectSeen("CONNECT a.test:");
}

test "http is forwarded in the absolute form, over a kept connection" {
    var server: TestServer = undefined;
    var serving = try server.start(&.{ hi, hi, hi });
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    var c: TestClient = undefined;
    try c.start(&.{.{ "HTTP_PROXY", try proxyUrl(&buffer, "me:pw@", &server) }});
    defer c.stop();
    try testing.expectEqual(.ok, try c.get("http://a.test/one?q=1"));
    try testing.expectEqualStrings("hi", c.body.buffered());
    // Longer than the client's write buffer, so the request line is written in parts.
    const long = "/" ++ @as([3000]u8, @splat('x'));
    try testing.expectEqual(.ok, try c.get("http://a.test" ++ long));
    // One connection to the proxy per target.
    try testing.expectEqual(1, server.connections);
    try server.expectSeen("GET http://a.test/one?q=1 HTTP/1.1\r\n" ++
        "Proxy-Authorization: Basic bWU6cHc=\r\nhost: a.test\r\n");
    try server.expectSeen("GET http://a.test" ++ long ++ " HTTP/1.1\r\nProxy-Authorization: ");
}

test "a body is forwarded as it is" {
    var server: TestServer = undefined;
    // The body ends in a blank line, for the server to see all of it.
    var serving = try server.start(&.{ "HTTP/1.1 100 Continue\r\n\r\n", hi });
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    var c: TestClient = undefined;
    try c.start(&.{.{ "http_proxy", try proxyUrl(&buffer, "", &server) }});
    defer c.stop();
    const result = try c.client.fetch(.{
        .location = .{ .url = "http://a.test:8080/up" },
        .payload = "POST and\nmore /\n\r\n",
    });
    try testing.expectEqual(.ok, result.status);
    try server.expectSeen("POST http://a.test:8080/up HTTP/1.1\r\nhost: a.test:8080\r\n");
    try server.expectSeen("\r\n\r\nPOST and\nmore /\n\r\n");
}

test "NO_PROXY, loopback hosts, and schemes without a proxy are connected to directly" {
    var server: TestServer = undefined;
    var serving = try server.start(&.{"HTTP/1.1 500 No\r\n\r\n"});
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    const url = try proxyUrl(&buffer, "", &server);
    const cases = [_]struct { name: []const u8, no_proxy: []const u8, host: []const u8 }{
        .{ .name = "ALL_PROXY", .no_proxy = "direct.test", .host = "x.direct.test" },
        .{ .name = "ALL_PROXY", .no_proxy = "", .host = "127.0.0.1" },
        .{ .name = "ALL_PROXY", .no_proxy = "", .host = "localhost" },
        .{ .name = "HTTPS_PROXY", .no_proxy = "", .host = "a.test" },
    };
    for (cases) |case| {
        var origin: TestServer = undefined;
        var origin_serving = try origin.start(&.{hi});
        defer origin.listener.deinit(testing.io);
        defer origin_serving.cancel(testing.io) catch {};
        var c: TestClient = undefined;
        try c.start(&.{ .{ case.name, url }, .{ "NO_PROXY", case.no_proxy } });
        defer c.stop();
        var target: [64]u8 = undefined;
        const at = try std.fmt.bufPrint(&target, "http://{s}:{d}/", .{ case.host, origin.port() });
        try testing.expectEqual(.ok, try c.get(at));
        try origin.expectSeen("GET / HTTP/1.1\r\n");
    }
    try testing.expectEqual(0, server.connections);
}

test isPublic {
    for ([_][]const u8{
        "8.8.8.8",          "172.32.0.1", "100.128.0.1", "2606:4700::1", "::ffff:8.8.8.8",
        "64:ff9b::808:808",
    }) |text| try testing.expect(isPublic(try .parse(text, 0)));
    for ([_][]const u8{
        "127.0.0.1",        "10.1.2.3",       "172.31.0.1",      "192.168.0.1", "169.254.169.254",
        "100.64.0.1",       "0.0.0.0",        "255.255.255.255", "224.0.0.1",   "::1",
        "::",               "fe80::1",        "fd00::1",         "ff02::1",     "::ffff:10.0.0.1",
        "::ffff:127.0.0.1", "64:ff9b::a00:1", "2002:a00:1::",    "2001::1",     "2001:db8::1",
    }) |text| try testing.expect(!isPublic(try .parse(text, 0)));
}

test "public addresses only: looked at when connecting, whatever the name" {
    var server: TestServer = undefined;
    var serving = try server.start(&.{ hi, TestServer.tunnel_ok });
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    const here = try proxyUrl(&buffer, "", &server);
    var url_buffer: [64]u8 = undefined;
    const elsewhere = try std.fmt.bufPrint(&url_buffer, "http://rebound.test:{d}/", .{
        server.port(),
    });
    {
        var c: TestClient = undefined;
        try c.start(&.{});
        defer c.stop();
        try testing.expectEqual(.ok, try c.get(elsewhere));
    }
    // What a proxy is asked for by name, it alone can look up: no such case is here.
    for ([_][]const [2][]const u8{
        &.{},
        &.{ .{ "ALL_PROXY", here }, .{ "NO_PROXY", "rebound.test" } },
    }) |variables| {
        var c: TestClient = undefined;
        try c.start(variables);
        defer c.stop();
        c.proxy.allows = isPublic;
        c.client.io = c.proxy.io();
        for ([_][]const u8{
            elsewhere,                 here,                 "https://10.0.0.1/",
            "https://rebound.test:1/", "https://[fd00::1]/", "http://169.254.169.254/",
        }) |url| {
            if (c.get(url)) |_| return error.TestUnexpectedResult else |_| {}
            try testing.expect(c.proxy.failure() != null);
        }
    }
    try testing.expectEqual(1, server.connections);
    var c: TestClient = undefined;
    try c.start(&.{.{ "ALL_PROXY", here }});
    defer c.stop();
    c.proxy.allows = isPublic;
    try testing.expectError(error.TlsInitializationFailed, c.get("https://a.test/"));
    try server.expectSeen("CONNECT a.test:443 ");
}

test "each redirect is asked about anew" {
    var origin: TestServer = undefined;
    var origin_serving = try origin.start(&.{
        "HTTP/1.1 302 Found\r\nLocation: https://c.test/end\r\nContent-Length: 0\r\n\r\n",
    });
    defer origin.listener.deinit(testing.io);
    defer origin_serving.cancel(testing.io) catch {};
    var to_origin: [128]u8 = undefined;
    const first = try std.fmt.bufPrint(&to_origin, "HTTP/1.1 302 Found\r\n" ++
        "Location: http://direct.test:{d}/two\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{
        origin.port(),
    });
    var server: TestServer = undefined;
    // To another host through the proxy, one past it, and one through a tunnel.
    var serving = try server.start(&.{
        "HTTP/1.1 302 Found\r\nLocation: http://b.test/one\r\nContent-Length: 0\r\n" ++
            "Connection: close\r\n\r\n",
        first,
        TestServer.tunnel_ok,
    });
    defer server.listener.deinit(testing.io);
    defer serving.cancel(testing.io) catch {};
    var buffer: [64]u8 = undefined;
    var c: TestClient = undefined;
    try c.start(&.{
        .{ "ALL_PROXY", try proxyUrl(&buffer, "me:pw@", &server) },
        .{ "no_proxy", "direct.test" },
    });
    defer c.stop();
    try testing.expectError(error.TlsInitializationFailed, c.get("http://a.test/zero"));
    try serving.await(testing.io);
    try server.expectSeen("GET http://a.test/zero HTTP/1.1\r\n");
    try server.expectSeen("GET http://b.test/one HTTP/1.1\r\n");
    try server.expectSeen("CONNECT c.test:443 HTTP/1.1\r\n");
    try server.expectSeen("\x00\x00\x06c.test");
    try server.expectNotSeen("/end");
    try server.expectNotSeen("/two");
    try origin.expectSeen("GET /two HTTP/1.1\r\n");
    try origin.expectNotSeen("roxy-");
}

test "a proxy that never answers can be canceled" {
    for ([_][]const u8{ "https://a.test/", "https://a.test:8443/", "http://a.test/" }) |url| {
        var server: TestServer = undefined;
        var serving = try server.start(&.{""});
        defer server.listener.deinit(testing.io);
        defer serving.cancel(testing.io) catch {};
        var buffer: [64]u8 = undefined;
        var c: TestClient = undefined;
        try c.start(&.{.{ "ALL_PROXY", try proxyUrl(&buffer, "", &server) }});
        defer c.stop();
        var getting = try testing.io.concurrent(TestClient.get, .{ &c, url });
        try testing.io.sleep(.fromMilliseconds(50), .awake);
        const start = Io.Clock.awake.now(testing.io);
        if (getting.cancel(testing.io)) |_| return error.TestUnexpectedResult else |_| {}
        try testing.expect(start.durationTo(Io.Clock.awake.now(testing.io)).toSeconds() < 5);
    }
}

test "what cannot be used as a proxy is said, without its password" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var p: Proxy = undefined;
    try p.init(testing.allocator, testing.io, &environ);
    try testing.expect(p.io().vtable == testing.io.vtable);
    p.deinit();
    try environ.put("HTTPS_PROXY", "http://ok.test:1");
    try environ.put("ALL_PROXY", "socks5://me:hunter2@p.test:1");
    const gpa = testing.allocator;
    try testing.expectError(error.UnsupportedProxyScheme, p.init(gpa, testing.io, &environ));
    const all_name = if (builtin.os.tag == .windows) "all_proxy" else "ALL_PROXY";
    try testing.expectEqualStrings(
        all_name ++ ": socks5:// proxies are not supported, only http://",
        p.failure().?,
    );
    try environ.put("http_proxy", "http://me:hunter2@");
    try testing.expectError(error.InvalidProxy, p.init(testing.allocator, testing.io, &environ));
    try testing.expectEqualStrings(
        "http_proxy is not a proxy URL such as http://proxy.example.com:3128",
        p.failure().?,
    );
    // Under CGI a client sets HTTP_PROXY with a `Proxy:` header.
    _ = environ.swapRemove("http_proxy");
    _ = environ.swapRemove("ALL_PROXY");
    try environ.put("HTTP_PROXY", "http://evil.test");
    try environ.put("REQUEST_METHOD", "GET");
    try p.init(testing.allocator, testing.io, &environ);
    defer p.deinit();
    try testing.expectEqual(null, p.http);
}
