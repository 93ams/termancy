//! An OAuth provider for `oauth demo` and the tests: just enough of one, on the loopback,
//! with one user who always agrees, the browser that visits it, and a keychain in memory.

const std = @import("std");
const cfg = @import("cfg");
const sys = @import("sys");
const Io = std.Io;

const Demo = @This();

io: Io,
gpa: std.mem.Allocator,
listener: Io.net.Server,
serving: Io.Future(void),
challenge: [sys.oauth.challenge_len]u8 = undefined,
/// How many tokens it has given; only the last ones are good.
given: u32 = 0,
secret_buffer: [1024]u8 = undefined,
secret: ?[]const u8 = null,

pub fn start(d: *Demo, gpa: std.mem.Allocator, io: Io) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    d.* = .{
        .io = io,
        .gpa = gpa,
        .listener = try address.listen(io, .{}),
        .serving = undefined,
    };
    errdefer d.listener.deinit(io);
    d.serving = try io.concurrent(serve, .{d});
}

pub fn stop(d: *Demo) void {
    d.serving.cancel(d.io);
    d.listener.deinit(d.io);
}

pub fn url(d: *const Demo, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const port = d.listener.socket.address.getPort();
    return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ port, path });
}

fn serve(d: *Demo) void {
    while (true) {
        const stream = d.listener.accept(d.io) catch return;
        defer stream.close(d.io);
        d.answer(stream) catch {};
    }
}

/// One request per connection, one connection at a time: all that a demonstration needs.
fn answer(d: *Demo, stream: Io.net.Stream) !void {
    var in: [4096]u8 = undefined;
    var out: [1024]u8 = undefined;
    var reader = stream.reader(d.io, &in);
    var writer = stream.writer(d.io, &out);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    var arena_state: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Read before the body, which takes the head's place in the buffer.
    const path = try arena.dupe(u8, request.head.target);
    var authorization: []const u8 = "";
    var headers = request.iterateHeaders();
    while (headers.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
        authorization = try arena.dupe(u8, header.value);
    };
    var body_buffer: [1024]u8 = undefined;
    const form = if (request.head.method == .POST)
        try request.readerExpectNone(&body_buffer).allocRemaining(arena, .limited(4096))
    else
        "";

    var status: std.http.Status = .ok;
    var text: []const u8 = "";
    if (std.mem.eql(u8, path, "/me")) {
        const good = try std.fmt.allocPrint(arena, "Bearer secret-{d}", .{d.given});
        if (std.mem.eql(u8, authorization, good)) {
            text = "{\"name\":\"ada\"}";
        } else status = .unauthorized;
    } else if (std.mem.eql(u8, path, "/token")) {
        const refresh = try std.fmt.allocPrint(arena, "refresh_token=secret-r{d}&", .{d.given});
        // PKCE: whoever has the code must also have what the challenge was made of.
        const verified = if (value(form, "code_verifier")) |verifier|
            std.mem.eql(u8, &sys.oauth.challengeS256(verifier), &d.challenge)
        else
            std.mem.indexOf(u8, form, refresh) != null;
        if (verified) {
            d.given += 1;
            text = try std.fmt.allocPrint(
                arena,
                "{{\"access_token\":\"secret-{d}\",\"token_type\":\"Bearer\"," ++
                    "\"expires_in\":1,\"refresh_token\":\"secret-r{d}\"}}",
                .{ d.given, d.given },
            );
        } else {
            status = .bad_request;
            text = "{\"error\":\"invalid_grant\"}";
        }
    }
    try request.respond(text, .{ .status = status, .keep_alive = false });
}

/// The browser: the user agrees at once, and is sent back with a code.
pub fn visit(context: ?*anyopaque, io: Io, address: []const u8) anyerror!void {
    const d: *Demo = @ptrCast(@alignCast(context));
    const query = address[std.mem.indexOfScalar(u8, address, '?').? + 1 ..];
    d.challenge = value(query, "code_challenge").?[0..sys.oauth.challenge_len].*;
    var buffer: [128]u8 = undefined;
    const redirect = std.Uri.percentDecodeBackwards(&buffer, value(query, "redirect_uri").?);
    const back = try std.fmt.allocPrint(d.gpa, "{s}?code=c&state={s}", .{
        redirect, value(query, "state").?,
    });
    defer d.gpa.free(back);
    var client: std.http.Client = .{ .allocator = d.gpa, .io = io };
    defer client.deinit();
    _ = try client.fetch(.{ .location = .{ .url = back } });
}

/// The value of `name` in a query, as it is written there.
fn value(query: []const u8, name: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

/// In place of `secret-tool`: one secret, in memory.
pub fn keychain(d: *Demo) cfg.keychain.Runner {
    return .{ .context = d, .run = runKeychain };
}

fn runKeychain(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    _: Io,
    argv: []const []const u8,
    input: []const u8,
) anyerror!cfg.keychain.Output {
    const d: *Demo = @ptrCast(@alignCast(context));
    if (std.mem.eql(u8, argv[1], "store")) {
        if (input.len > d.secret_buffer.len) return error.SecretTooLong;
        @memcpy(d.secret_buffer[0..input.len], input);
        d.secret = d.secret_buffer[0..input.len];
    } else if (std.mem.eql(u8, argv[1], "clear")) {
        d.secret = null;
    } else {
        const kept = d.secret orelse return .{ .status = 1, .stdout = "" };
        return .{ .status = 0, .stdout = try arena.dupe(u8, kept) };
    }
    return .{ .status = 0, .stdout = "" };
}
