//! The way to one server: a connection that is made when a call needs it, shared by all calls
//! of all tasks, and made anew when it is lost or the server asks for that.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Uri = std.Uri;
const http2 = @import("../http2/root.zig");
const urls = @import("../http/url.zig");
const withTimeout = @import("../distribution/download.zig").withTimeout;

const Channel = @This();

gpa: Allocator,
/// With concurrency. `sys.Proxy.io` for one that goes through a proxy.
io: Io,
/// `https://api.example.com`, or `http://127.0.0.1:50051`; a path goes before each method's.
url: []const u8,
/// `&sys.grpc.tls`, which an `https` URL needs. An app that does not name it has none of it.
tls: ?*const Tls = null,
/// Authorities that a server's certificate must be from (PEM), instead of the system's.
ca_file: ?[]const u8 = null,
/// The client's own certificate and private key (PEM), for a server that asks who it is (TLS
/// 1.3 only). See `sys.tls.Identity`.
cert_file: ?[]const u8 = null,
key_file: ?[]const u8 = null,
connection: http2.Connection.Options = .{},
/// The longest that making a connection may take.
connect_timeout: Io.Duration = .fromSeconds(20),
mutex: Io.Mutex = .init,
changed: Io.Condition = .init,
/// The one that new calls take.
current: ?*Shared = null,
is_connecting: bool = false,
/// How many attempts at a connection failed, and why the last one did.
failures: usize = 0,
failure: anyerror = error.Unexpected,

/// Makes `stream`, which it takes over, one that nobody on the way can read or change.
pub const Tls = struct {
    connect: *const fn (
        gpa: Allocator,
        io: Io,
        stream: Io.net.Stream,
        host: []const u8,
        channel: *const Channel,
    ) anyerror!http2.Transport,
};

/// Alive while a call uses it, or new ones may.
pub const Shared = struct {
    connection: *http2.Connection,
    /// Under the channel's mutex.
    users: usize,
};

/// The calls must have been closed.
pub fn deinit(c: *Channel) void {
    if (c.current) |shared| {
        std.debug.assert(shared.users == 1);
        c.release(shared);
    }
    c.* = undefined;
}

/// What a connection cannot be made for, besides what `Io` and TLS say.
pub const Error = error{
    /// `url` is not one, or not of a server.
    InvalidUrl,
    /// `url` is `https`, and `tls` is not set.
    TlsNotSet,
    /// The server does not speak HTTP/2, or not over TLS.
    Http2NotAgreed,
    /// `ca_file`, or the system's list of authorities, cannot be read.
    AuthoritiesNotRead,
    /// `cert_file` or `key_file` cannot be read, or only one of them is given.
    CertificateNotRead,
    Timeout,
};

/// The connection for a new call. `release` it.
pub fn acquire(c: *Channel, timeout: Io.Timeout) anyerror!*Shared {
    const deadline = timeout.toDeadline(c.io);
    var old: ?*Shared = null;
    defer if (old) |shared| c.release(shared);
    {
        try c.mutex.lock(c.io);
        defer c.mutex.unlock(c.io);
        const failures = c.failures;
        while (true) {
            if (c.current) |shared| {
                if (shared.connection.isOpen()) {
                    shared.users += 1;
                    return shared;
                }
                // Those who still use it keep it.
                old = shared;
                c.current = null;
            }
            // For all who waited for it: one after another, each would wait for all before it.
            if (c.failures != failures) return c.failure;
            if (!c.is_connecting) break;
            try c.changed.waitTimeout(c.io, &c.mutex, deadline);
        }
        c.is_connecting = true;
    }
    const made = c.connect(deadline);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    c.is_connecting = false;
    c.changed.broadcast(c.io);
    const connection = made catch |err| {
        // What says nothing about the server is this call's own.
        if (err != error.Timeout and err != error.Canceled) {
            c.failures +%= 1;
            c.failure = err;
        }
        return err;
    };
    const shared = c.gpa.create(Shared) catch |err| {
        connection.deinit();
        return err;
    };
    shared.* = .{ .connection = connection, .users = 2 };
    c.current = shared;
    return shared;
}

pub fn release(c: *Channel, shared: *Shared) void {
    c.mutex.lockUncancelable(c.io);
    shared.users -= 1;
    const is_last = shared.users == 0;
    c.mutex.unlock(c.io);
    if (!is_last) return;
    shared.connection.deinit();
    c.gpa.destroy(shared);
}

fn connect(c: *Channel, deadline: Io.Timeout) anyerror!*http2.Connection {
    const uri = urls.parse(c.url) catch return error.InvalidUrl;
    if (urls.isHttps(uri) and c.tls == null) return error.TlsNotSet;
    var limit = c.connect_timeout;
    if (deadline.toDurationFromNow(c.io)) |left|
        limit.nanoseconds = @min(limit.nanoseconds, left.raw.nanoseconds);
    if (limit.nanoseconds <= 0) return error.Timeout;
    const transport = try withTimeout(c.io, limit, dial, .{ c, uri }, {}, discard);
    return .init(c.gpa, c.io, transport, c.connection);
}

fn discard(_: void, transport: http2.Transport) void {
    transport.vtable.deinit(transport.context);
}

fn dial(c: *Channel, uri: std.Uri) anyerror!http2.Transport {
    const is_https = urls.isHttps(uri);
    const port = uri.port orelse @as(u16, if (is_https) 443 else 80);
    var buffer: [Io.net.HostName.max_len]u8 = undefined;
    const component = uri.host orelse return error.InvalidUrl;
    const host = component.toRaw(&buffer) catch return error.InvalidUrl;
    const bare = std.mem.trim(u8, host, "[]");
    const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
    // A name, unless it is an IPv6 address: a `sys.Proxy` goes by names.
    const stream = if (bare.len < host.len) v6: {
        const address = Io.net.IpAddress.parse(bare, port) catch return error.InvalidUrl;
        break :v6 try address.connect(c.io, options);
    } else name: {
        const name = Io.net.HostName.init(host) catch return error.InvalidUrl;
        break :name try name.connect(c.io, port, options);
    };
    if (is_https) return c.tls.?.connect(c.gpa, c.io, stream, bare, c);
    return http2.Transport.plain(c.gpa, c.io, stream) catch |err| {
        stream.close(c.io);
        return err;
    };
}
