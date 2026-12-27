//! The program that `termancy cli init --from test/api/proto --protocol grpc` writes, against a
//! server on the loopback that knows as much of HTTP/2 as this needs.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const cli = @import("cli");
const sys = @import("sys");
const depot = @import("depot_grpc");
const hpack = sys.http2.hpack;
const Session = sys.http2.Session;
const Header = std.http.Header;

const Answer = struct {
    /// Protobuf, or null for whatever comes.
    messages: ?[]const []const u8 = &.{},
    trailers: []const Header = &.{.{ .name = "grpc-status", .value = "0" }},
};

const Seen = struct { headers: []const Header, messages: std.ArrayList([]const u8) = .empty };

const Server = struct {
    listener: Io.net.Server,
    answers: []const Answer,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    seen: std.ArrayList(Seen) = .empty,
    serving: Io.Future(void) = undefined,

    fn start(s: *Server, answers: []const Answer) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        s.* = .{ .listener = try address.listen(testing.io, .{}), .answers = answers };
        errdefer s.listener.deinit(testing.io);
        s.serving = try testing.io.concurrent(serve, .{s});
    }

    fn stop(s: *Server) void {
        s.serving.cancel(testing.io);
        s.listener.deinit(testing.io);
        s.arena.deinit();
    }

    fn run(s: *Server, args: []const []const u8, options: cli.testing.Options) !cli.testing.Run {
        const arena = s.arena.allocator();
        const url = try std.fmt.allocPrint(arena, "--server=http://127.0.0.1:{d}", .{
            s.listener.socket.address.getPort(),
        });
        const all = try std.mem.concat(arena, []const u8, &.{ &.{"depot"}, args, &.{url} });
        return cli.testing.run(.{ .root = &depot.root }, all, options);
    }

    fn expect(s: *const Server, n: usize, path: []const u8, messages: []const []const u8) !void {
        try testing.expect(s.seen.items.len > n);
        try testing.expectEqualStrings(path, s.header(n, ":path").?);
        try testing.expectEqualDeep(messages, s.seen.items[n].messages.items);
    }

    fn header(s: *const Server, n: usize, name: []const u8) ?[]const u8 {
        for (s.seen.items[n].headers) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
        return null;
    }

    fn serve(s: *Server) void {
        while (true) {
            const stream = s.listener.accept(testing.io) catch return;
            defer stream.close(testing.io);
            // A client that goes away is the test's to notice.
            s.converse(stream) catch |err| if (err == error.Canceled) return;
        }
    }

    fn converse(s: *Server, stream: Io.net.Stream) !void {
        var in: [Session.max_frame]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(testing.io, &in);
        var writer = stream.writer(testing.io, &out);
        s.answer(&reader.interface, &writer.interface) catch |err| return switch (err) {
            error.ReadFailed => reader.err.?,
            error.WriteFailed => writer.err.?,
            else => err,
        };
    }

    fn answer(s: *Server, r: *Io.Reader, w: *Io.Writer) !void {
        const arena = s.arena.allocator();
        var table: hpack.Decoder = .{};
        try r.discardAll(Session.preface.len);
        try frame(w, 4, 0, 0, ""); // SETTINGS
        try w.flush();
        while (true) {
            const len = try r.takeInt(u24, .big);
            const kind = try r.takeByte();
            const flags = try r.takeByte();
            const id = try r.takeInt(u32, .big);
            const bytes = try r.readAlloc(arena, len);
            const n = s.seen.items.len;
            switch (kind) {
                0 => { // DATA: a message in each, as the client sends short ones
                    const seen = &s.seen.items[n - 1];
                    const echoes = s.answers[n - 1].messages == null;
                    if (bytes.len > 0) try seen.messages.append(arena, bytes[5..]);
                    if (bytes.len > 0 and echoes) try frame(w, 0, 0, id, bytes);
                },
                1 => {
                    const fields = try table.decode(arena, bytes, 4096);
                    try s.seen.append(arena, .{ .headers = fields.list });
                    try headers(w, 0, id, &.{
                        .{ .name = ":status", .value = "200" },
                        .{ .name = "content-type", .value = "application/grpc" },
                    });
                },
                4 => if (flags & 1 == 0) try frame(w, 4, 1, 0, ""),
                else => {},
            }
            // Has the client ended the stream?
            if (kind < 2 and flags & 1 != 0) {
                const own = s.answers[s.seen.items.len - 1];
                if (own.messages) |messages| for (messages) |message| {
                    const head = [_]u8{ 0, 0, 0, 0, @intCast(message.len) };
                    try frame(w, 0, 0, id, try std.mem.concat(arena, u8, &.{ &head, message }));
                };
                try headers(w, 1, id, own.trailers);
            }
            try w.flush();
        }
    }

    fn headers(w: *Io.Writer, flags: u8, id: u32, list: []const Header) !void {
        var buffer: [512]u8 = undefined;
        var block: Io.Writer = .fixed(&buffer);
        for (list) |h| try hpack.encode(&block, h, false);
        try frame(w, 1, flags | 4, id, block.buffered());
    }

    fn frame(w: *Io.Writer, kind: u8, flags: u8, id: u32, bytes: []const u8) !void {
        try w.writeInt(u24, @intCast(bytes.len), .big);
        try w.writeAll(&.{ kind, flags });
        try w.writeInt(u32, id, .big);
        try w.writeAll(bytes);
    }
};

test "a unary call: flags to protobuf, and protobuf to what is shown" {
    var server: Server = undefined;
    // Item: name = 1, stock = 2, history = 17 (sint64, packed), and a field nobody knows.
    try server.start(&.{
        .{ .messages = &.{"\x0a\x01n\x10\x81\x80\x80\x80\x80\x80\x80\x10" ++
            "\x8a\x01\x02\x01\x04\xa0\x06\x01"} },
        .{ .messages = &.{""} },
    });
    defer server.stop();
    const item = try server.run(&.{ "get-item", "--name=n" }, .{ .env = &.{
        .{ "DEPOT_GRPC_TOKEN", "secret" },
    } });
    defer item.deinit();
    try item.expect(0, "name:  n\nstock: 9007199254740993\npast:  [\"-1\",\"2\"]\n", "");
    try server.expect(0, "/depot.v1.DepotService/GetItem", &.{"\x0a\x01n"});
    try testing.expectEqualStrings("Bearer secret", server.header(0, "authorization").?);
    const updated = try server.run(&.{
        "update-item",
        "--item-stock=-1",
        "--item-state=error",
        "--item-shelf-life=1.5s",
        "--item-weight=0",
        "--item-extra={\"a\":true}",
        "--item-labels=k=v",
        "--item-price-units=2",
        "--item-help=false",
        "--item-past=-1",
        "--item-past=2",
        "--update-mask=stock,shelfLife",
    }, .{});
    defer updated.deinit();
    try updated.expect(0, "", "");
    // The fields as they were typed.
    try server.expect(1, "/depot.v1.DepotService/UpdateItem", &.{"\x0a\x41" ++
        "\x10\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01" ++ // stock
        "\x28\xfe\xff\xff\xff\xff\xff\xff\xff\xff\x01" ++ // state
        "\x3a\x08\x08\x01\x10\x80\xca\xb5\xee\x01" ++ // shelf_life
        "\x42\x00" ++ // weight
        "\x4a\x09\x0a\x07\x0a\x01a\x12\x02\x20\x01" ++ // extra
        "\x52\x06\x0a\x01k\x12\x01v" ++ // labels
        "\x62\x02\x10\x02" ++ // price
        "\x80\x01\x00" ++ // help
        "\x8a\x01\x02\x01\x04" ++ // history
        "\x12\x13\x0a\x05stock\x0a\x0ashelf_life"});
}

test "pages, a failure that says why, and a hint about credentials" {
    var server: Server = undefined;
    try server.start(&.{
        .{ .messages = &.{"\x0a\x03\x0a\x01a\x12\x01t"} },
        .{ .messages = &.{""} },
        .{ .trailers = &.{
            .{ .name = "grpc-status", .value = "16" },
            .{ .name = "grpc-message", .value = "who%3F%1b[2J" },
        } },
    });
    defer server.stop();
    const all = try server.run(&.{ "list-items", "--all", "-ojsonl" }, .{});
    defer all.deinit();
    try all.expect(0, "{\"name\":\"a\"}\n", "");
    try server.expect(0, "/depot.v1.DepotService/ListItems", &.{""});
    try server.expect(1, "/depot.v1.DepotService/ListItems", &.{"\x1a\x01t"});
    const refused = try server.run(&.{ "get-item", "--name=n" }, .{});
    defer refused.deinit();
    try testing.expectEqual(1, refused.status);
    try testing.expect(std.mem.find(u8, refused.err, "UNAUTHENTICATED") != null);
    try testing.expect(std.mem.endsWith(u8, refused.err, " (set DEPOT_GRPC_TOKEN)\n"));
    try testing.expect(std.mem.findScalar(u8, refused.err, 0x1b) == null);
}

test "streams of messages, either way" {
    var server: Server = undefined;
    try server.start(&.{
        .{ .messages = &.{ "\x0a\x01a", "" } },
        .{ .messages = &.{"\x0a\x01n"} },
        .{ .messages = null },
        .{ .messages = null },
    });
    defer server.stop();
    const watched = try server.run(&.{ "watch-items", "--page-size=3", "-ojsonl" }, .{});
    defer watched.deinit();
    try watched.expect(0, "{\"name\":\"a\"}\n{}\n", "");
    try server.expect(0, "/depot.v1.DepotService/WatchItems", &.{"\x10\x03"});
    const lines = "{\"name\":\"a\"}\n\n{\"stock\":\"2\"}";
    const put = try server.run(&.{ "put-items", "-ojsonl" }, .{ .stdin = lines });
    defer put.deinit();
    try put.expect(0, "{\"name\":\"n\"}\n", "");
    try server.expect(1, "/depot.v1.DepotService/PutItems", &.{ "\x0a\x01a", "\x10\x02" });
    const both = try server.run(&.{ "swap-items", "--body=-", "-ojsonl" }, .{
        .stdin = lines ++ "\n",
    });
    defer both.deinit();
    try both.expect(0, "{\"name\":\"a\"}\n{\"stock\":\"2\"}\n", "");
    const wrong = try server.run(&.{"swap-items"}, .{ .stdin = "{}\n{\"stock\":\"x\"}\n" });
    defer wrong.deinit();
    try testing.expectEqual(1, wrong.status);
    try testing.expect(std.mem.find(u8, wrong.err, "message 2: ") != null);
}
