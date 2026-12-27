//! gRPC's connections over TLS 1.2 and 1.3. The server's certificate must be for the host that
//! was asked for and from an authority of the system's, or of `Channel.ca_file`, and it must
//! have agreed to speak HTTP/2: else there is no connection.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Channel = @import("Channel.zig");
const Client = @import("../tls/Client.zig");
const Identity = @import("../tls/Identity.zig");
const Transport = @import("../http2/root.zig").Transport;
const Bundle = std.crypto.Certificate.Bundle;
const record = std.crypto.tls.max_ciphertext_len;

/// For `Channel.tls`.
pub fn connect(
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    host: []const u8,
    channel: *const Channel,
) anyerror!Transport {
    const s = gpa.create(Secure) catch |err| {
        stream.close(io);
        return err;
    };
    errdefer Secure.deinit(s);
    Transport.sendAtOnce(stream);
    s.* = .{
        .gpa = gpa,
        .io = io,
        .socket_reader = stream.reader(io, &s.in),
        .socket_writer = stream.writer(io, &s.out),
        .client = undefined,
        .in = undefined,
        .out = undefined,
        .clear = undefined,
    };
    const now = Io.Clock.real.now(io);
    var authorities: Bundle = .empty;
    defer authorities.deinit(gpa);
    if (channel.ca_file) |path| {
        authorities.addCertsFromFilePath(gpa, io, now, .cwd(), path) catch |err| return switch (err) {
            error.Canceled, error.OutOfMemory => |e| e,
            else => error.AuthoritiesNotRead,
        };
    } else authorities.rescan(gpa, io, now) catch |err| return switch (err) {
        error.Canceled, error.OutOfMemory => |e| e,
        else => error.AuthoritiesNotRead,
    };
    var identity: ?Identity = if (channel.cert_file == null and channel.key_file == null) null else Identity.load(
        gpa,
        io,
        .cwd(),
        channel.cert_file orelse return error.CertificateNotRead,
        channel.key_file orelse return error.CertificateNotRead,
    ) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return if (isOurs(e)) e else error.CertificateNotRead,
    };
    defer if (identity) |*own| own.deinit();
    var lock: Io.RwLock = .init;
    var entropy: [Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    var alert: std.crypto.tls.Alert = undefined;
    s.client = Client.init(&s.socket_reader.interface, &s.socket_writer.interface, .{
        .host = .{ .explicit = host },
        .ca = .{ .bundle = .{ .gpa = gpa, .io = io, .lock = &lock, .bundle = &authorities } },
        .read_buffer = &s.clear,
        .write_buffer = &.{},
        .entropy = &entropy,
        .realtime_now = now,
        .alert = &alert,
        .identity = if (identity) |*own| .{ .identity = own, .io = io } else null,
    }) catch |err| return switch (err) {
        error.ReadFailed => s.socket_reader.err orelse err,
        error.WriteFailed => s.socket_writer.err orelse err,
        error.TlsAlert => switch (alert.description) {
            .no_application_protocol => error.Http2NotAgreed,
            else => aboutCertificate(alert.description) orelse err,
        },
        else => err,
    };
    if (!s.client.is_http2) return error.Http2NotAgreed;
    try s.socket_writer.interface.flush();
    return .{ .context = s, .reader = &s.client.reader, .vtable = &.{
        .fill = Secure.fill,
        .write = Secure.write,
        .finish = Secure.finish,
        .cause = Secure.cause,
        .deinit = Secure.deinit,
    } };
}

/// What a server's alert says of the client's own certificate.
fn aboutCertificate(alert: std.crypto.tls.Alert.Description) ?anyerror {
    return switch (alert) {
        .certificate_required => error.ClientCertificateRequired,
        .bad_certificate,
        .unsupported_certificate,
        .certificate_revoked,
        .certificate_expired,
        .certificate_unknown,
        .unknown_ca,
        .access_denied,
        => error.ClientCertificateRefused,
        else => null,
    };
}

/// Whether `err` says what is wrong inside the files, not that they cannot be read.
fn isOurs(err: anyerror) bool {
    inline for (@typeInfo(Identity.Error).error_set.error_names.?) |name|
        if (std.mem.eql(u8, name, @errorName(err))) return true;
    return false;
}

const Secure = struct {
    gpa: Allocator,
    io: Io,
    socket_reader: Io.net.Stream.Reader,
    socket_writer: Io.net.Stream.Writer,
    client: Client,
    /// Of the keys and counters in `client`: a server may have both ends' keys changed, which
    /// the reading task then does. Never held while the network is waited for.
    mutex: Io.Mutex = .init,
    in: [Client.min_buffer_len]u8,
    out: [Client.min_buffer_len]u8,
    /// A frame that is not whole yet, and one more record.
    clear: [Transport.min_buffer + record]u8,

    fn from(context: *anyopaque) *Secure {
        return @ptrCast(@alignCast(context));
    }

    fn fill(context: *anyopaque) Io.Reader.Error!void {
        const s = from(context);
        const in = &s.socket_reader.interface;
        wait: {
            const head = in.peek(5) catch |err| switch (err) {
                error.EndOfStream => break :wait,
                error.ReadFailed => |e| return e,
            };
            const len = std.mem.readInt(u16, head[3..5], .big);
            if (len > record) break :wait;
            _ = in.peek(@as(usize, 5) + len) catch |err| switch (err) {
                error.EndOfStream => break :wait,
                error.ReadFailed => |e| return e,
            };
        }
        // A whole record is there, or no other will be: `client` says which.
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.client.reader.fillMore();
    }

    fn write(context: *anyopaque, bytes: []const u8) Io.Writer.Error!void {
        const s = from(context);
        var rest = bytes;
        while (rest.len > 0) {
            // As much as `out` takes, which is empty here.
            const part = rest[0..@min(rest.len, Transport.min_buffer - 9)];
            {
                s.mutex.lockUncancelable(s.io);
                defer s.mutex.unlock(s.io);
                try s.client.writer.writeAll(part);
            }
            try s.socket_writer.interface.flush();
            rest = rest[part.len..];
        }
    }

    fn finish(context: *anyopaque) void {
        const s = from(context);
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            s.client.end() catch return;
        }
        // The connection ends either way, and the server has been told by GOAWAY.
        s.socket_writer.interface.flush() catch {};
    }

    fn cause(context: *anyopaque) ?anyerror {
        const s = from(context);
        if (s.client.read_err) |err| {
            // With TLS 1.3, the client is in before the server has looked at its certificate.
            if (err != error.TlsAlert) return err;
            return aboutCertificate(s.client.alert.?.description) orelse err;
        }
        return s.socket_reader.err orelse s.socket_writer.err;
    }

    fn deinit(context: *anyopaque) void {
        const s = from(context);
        s.socket_reader.stream.close(s.io);
        // The session's keys.
        std.crypto.secureZero(u8, std.mem.asBytes(&s.client));
        s.gpa.destroy(s);
    }
};
