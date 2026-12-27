//! `Client` against a server on the loopback that does what each test tells it.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const Client = @import("Client.zig");
const Body = @import("Body.zig");
const url = @import("url.zig");
const Cache = @import("../system/Cache.zig");

/// Answers each request with `handler`, given the number of those before it, and keeps what
/// they were. Several connections at once, each kept alive.
const Server = struct {
    listener: Io.net.Server,
    handler: *const fn (r: *Got, n: usize) anyerror!void,
    /// Called before a request's body is read, given the number of its calls before; whether to
    /// go on.
    first: ?*const fn (r: *Got, n: usize) anyerror!bool = null,
    asked: std.atomic.Value(usize) = .init(0),
    /// Where another server is, for redirects.
    other: []const u8 = "",
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    seen: std.ArrayList(Seen) = .empty,
    connections: usize = 0,
    serving: ?Io.Future(void) = null,
    base_buffer: [64]u8 = undefined,

    const Seen = struct { head: []const u8, body: []const u8 };

    const Got = struct {
        server: *Server,
        request: *http.Server.Request,
        seen: Seen,

        fn header(g: *const Got, name: []const u8) ?[]const u8 {
            return headerIn(g.seen.head, name);
        }

        fn answer(
            g: *Got,
            status: http.Status,
            body: []const u8,
            headers: []const http.Header,
        ) !void {
            return g.request.respond(body, .{ .status = status, .extra_headers = headers });
        }

        /// Writes `bytes` as they are and ends the connection.
        fn raw(g: *Got, bytes: []const u8) !void {
            try g.request.server.out.writeAll(bytes);
            try g.request.server.out.flush();
            return error.Done;
        }
    };

    fn start(s: *Server, handler: *const fn (r: *Got, n: usize) anyerror!void) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        s.* = .{ .listener = try address.listen(testing.io, .{}), .handler = handler };
        s.serving = try testing.io.concurrent(serve, .{s});
    }

    fn stop(s: *Server) void {
        s.serving.?.cancel(testing.io);
        s.listener.deinit(testing.io);
        s.arena.deinit();
    }

    fn base(s: *Server) []const u8 {
        return std.fmt.bufPrint(&s.base_buffer, "http://127.0.0.1:{d}", .{
            s.listener.socket.address.getPort(),
        }) catch unreachable;
    }

    fn serve(s: *Server) void {
        const io = testing.io;
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (true) {
            const stream = s.listener.accept(io) catch return;
            group.concurrent(io, converse, .{ s, stream }) catch stream.close(io);
        }
    }

    fn converse(s: *Server, stream: Io.net.Stream) void {
        const io = testing.io;
        defer stream.close(io);
        var in: [8192]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var server: http.Server = .init(&reader.interface, &writer.interface);
        {
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            s.connections += 1;
        }
        while (true) {
            var request = server.receiveHead() catch return;
            s.converseOnce(&request) catch return;
        }
    }

    fn converseOnce(s: *Server, request: *http.Server.Request) !void {
        const io = testing.io;
        var body: [64 * 1024]u8 = undefined;
        var w: Io.Writer = .fixed(&body);
        const head = head: {
            try s.mutex.lock(io);
            defer s.mutex.unlock(io);
            break :head try s.arena.allocator().dupe(u8, request.head_buffer);
        };
        if (s.first) |first| {
            var got: Got = .{ .server = s, .request = request, .seen = .{ .head = head, .body = "" } };
            if (!try first(&got, s.asked.fetchAdd(1, .monotonic))) return;
        }
        const n, const seen = seen: {
            try s.mutex.lock(io);
            defer s.mutex.unlock(io);
            const length = request.head.content_length orelse 0;
            const encoding = request.head.transfer_encoding;
            if (length > 0 or encoding == .chunked) {
                const from = request.server.reader.bodyReader(&.{}, encoding, length);
                _ = try from.streamRemaining(&w);
            }
            const seen: Seen = .{
                .head = head,
                .body = try s.arena.allocator().dupe(u8, w.buffered()),
            };
            try s.seen.append(s.arena.allocator(), seen);
            break :seen .{ s.seen.items.len - 1, seen };
        };
        var got: Got = .{ .server = s, .request = request, .seen = seen };
        try s.handler(&got, n);
    }

    fn headerIn(head: []const u8, name: []const u8) ?[]const u8 {
        var it: http.HeaderIterator = .init(head);
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    fn expectLine(s: *Server, n: usize, line: []const u8) !void {
        const head = s.seen.items[n].head;
        try testing.expectEqualStrings(line, head[0..std.mem.indexOf(u8, head, " HTTP/").?]);
    }
};

/// A client of a `Server`'s.
const Fixture = struct {
    server: Server,
    std_client: http.Client,
    state: std.heap.ArenaAllocator,
    api: Client,

    fn init(f: *Fixture, handler: *const fn (r: *Server.Got, n: usize) anyerror!void) !Allocator {
        try f.server.start(handler);
        f.std_client = .{ .allocator = testing.allocator, .io = testing.io };
        f.state = .init(testing.allocator);
        f.api = .{
            .client = &f.std_client,
            .base_url = f.server.base(),
            .retry = .{ .delay = .fromMilliseconds(1) },
        };
        return f.state.allocator();
    }

    fn deinit(f: *Fixture) void {
        f.state.deinit();
        f.std_client.deinit();
        f.server.stop();
    }

    fn expectFailure(f: *Fixture, comptime wanted: []const u8) !void {
        try testing.expectFmt(wanted, "{f}", .{f.api.failure orelse return error.NoFailure});
    }
};

test "JSON goes there and back, with the query, the headers, and the credentials" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            if (n == 1) return g.answer(.no_content, "", &.{});
            try g.answer(.created, "{\"id\":7,\"drink\":\"latte\",\"extra\":[1]}", &.{});
        }
    }.answer);
    defer f.deinit();
    f.api.auth = &.{
        .{ .basic = .{ .user = "ada", .password = "pw" } },
        .{ .header = .{ .name = "x-api-key", .value = "k1" } },
        .{ .query = .{ .name = "key", .value = "k&2" } },
    };
    f.api.headers = &.{ .{ .name = "X-A", .value = "client" }, .{ .name = "X-B", .value = "b" } };
    const Order = struct { id: u32, drink: []const u8 };
    const order = try f.api.json(Order, arena, .{
        .method = .POST,
        .path = try url.path(arena, "/shops/{shop}/orders", .{ .shop = "a/b" }),
        .query = try url.query(arena, .{ .dry_run = true }),
        .headers = &.{.{ .name = "x-a", .value = "request" }},
        .body = try .json(arena, .{ .drink = "latte" }),
    });
    try testing.expectEqual(7, order.id);
    try testing.expectEqualStrings("latte", order.drink);
    try f.server.expectLine(0, "POST /shops/a%2Fb/orders?dry_run=true&key=k%262");
    const seen = f.server.seen.items[0];
    try testing.expectEqualStrings("{\"drink\":\"latte\"}", seen.body);
    for ([_][2][]const u8{
        .{ "authorization", "Basic YWRhOnB3" },
        .{ "x-api-key", "k1" },
        .{ "x-a", "request" },
        .{ "x-b", "b" },
        .{ "content-type", "application/json" },
        .{ "accept", "application/json, */*;q=0.5" },
        .{ "user-agent", "termancy" },
    }) |h| try testing.expectEqualStrings(h[1], Server.headerIn(seen.head, h[0]).?);
    // A DELETE with a body, which std does not send, and an answer without one.
    try testing.expectEqual(null, try f.api.json(?Order, arena, .{
        .method = .DELETE,
        .path = "orders",
        .body = try .json(arena, .{ .ids = [_]u16{ 1, 2 } }),
    }));
    try testing.expectEqualStrings("{\"ids\":[1,2]}", f.server.seen.items[1].body);
    try f.server.expectLine(1, "DELETE /orders?key=k%262");
    try testing.expectError(error.InvalidResponse, f.api.json([]Order, arena, .{ .path = "/x" }));
    try testing.expect(std.mem.endsWith(
        u8,
        f.api.failure.?.message,
        "not the JSON expected (UnexpectedToken)",
    ));
    try testing.expectEqual(1, f.server.connections);
}

test "a refusal is an error with the server's words, and none of the secrets" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.unprocessable_entity,
                \\{"title":"Invalid","detail":"token s3cret\u001b[2J is odd","type":"bad"}
            , &.{.{ .name = "content-type", .value = "application/problem+json" }});
        }
    }.answer);
    defer f.deinit();
    var trace: Io.Writer.Allocating = .init(testing.allocator);
    defer trace.deinit();
    f.api.trace = .to(&trace.writer);
    f.api.auth = &.{.{ .token = "s3cret" }};
    const request: Client.Request = .{ .path = "/a?token=x" };
    try testing.expectError(error.HttpStatus, f.api.send(arena, request));
    const said = try std.fmt.allocPrint(arena, "{f}", .{f.api.failure.?});
    try testing.expect(std.mem.endsWith(u8, said, "/a: 422 Unprocessable Entity: token " ++
        "[REDACTED] [2J is odd"));
    try testing.expectEqualStrings("bad", f.api.failure.?.code);
    try testing.expectEqual(.unprocessable_entity, f.api.failure.?.status.?);
    try testing.expectEqual(null, std.mem.indexOf(u8, trace.written(), "s3cret"));
    try testing.expect(std.mem.indexOf(u8, trace.written(), "< 422 Unprocessable") != null);
    try testing.expect(std.mem.indexOf(u8, trace.written(), "?token=[REDACTED]\n") != null);
    // Any status is an answer to `fetch`.
    const response = try f.api.fetch(arena, request);
    try testing.expectEqual(.unprocessable_entity, response.status);
    try testing.expectEqual(null, f.api.failure);
}

test "requests that are safe to repeat are, as the server asks, and no others" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            const target = g.request.head.target;
            if (std.mem.eql(u8, target, "/later"))
                return g.answer(.too_many_requests, "", &.{
                    .{ .name = "retry-after", .value = "3600" },
                });
            if (std.mem.eql(u8, target, "/limited") and n % 2 == 0)
                return g.answer(.forbidden, "", &.{
                    .{ .name = "x-ratelimit-remaining", .value = "0" },
                    .{ .name = "x-ratelimit-reset", .value = "0" },
                });
            if (std.mem.eql(u8, target, "/cut") and n % 3 == 0)
                return g.raw("HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nab");
            if (n % 3 != 2) return g.answer(.service_unavailable, "busy", &.{});
            try g.answer(.ok, "done", &.{});
        }
    }.answer);
    defer f.deinit();
    try testing.expectEqualStrings("done", (try f.api.send(arena, .{ .path = "/" })).body);
    try testing.expectEqual(3, f.server.seen.items.len);
    const post: Client.Request = .{ .method = .POST, .path = "/" };
    try testing.expectError(error.HttpStatus, f.api.send(arena, post));
    try testing.expectEqual(4, f.server.seen.items.len);
    var keyed = post;
    keyed.idempotency_key = "k";
    _ = try f.api.send(arena, keyed);
    try testing.expectEqual(6, f.server.seen.items.len);
    const again = f.server.seen.items[5].head;
    try testing.expectEqualStrings("k", Server.headerIn(again, "idempotency-key").?);
    // A body cut short is no answer, and is asked for again.
    _ = try f.api.send(arena, .{ .path = "/cut" });
    try testing.expectEqual(9, f.server.seen.items.len);
    // Longer than it would wait: not asked again.
    try testing.expectError(error.HttpStatus, f.api.send(arena, .{ .path = "/later" }));
    try testing.expectEqual(10, f.server.seen.items.len);
    try testing.expectEqual(3600, f.api.failure.?.retry_after.?.toSeconds());
    // A 403 that is a rate limit's. The next is number 11, which is odd.
    _ = f.api.send(arena, .{ .path = "/limited" }) catch {};
    try testing.expect(f.server.seen.items.len >= 12);
}

test "a token is renewed once when it is refused" {
    const Source = struct {
        given: usize = 0,
        next: []const u8 = "new",

        pub fn accessToken(s: *@This(), arena: Allocator) ![]const u8 {
            s.given += 1;
            return arena.dupe(u8, "old");
        }

        pub fn accessTokenAfter(s: *@This(), arena: Allocator, rejected: []const u8) ![]const u8 {
            try testing.expectEqualStrings("old", rejected);
            if (s.next.len == 0) return error.LoginExpired;
            return arena.dupe(u8, s.next);
        }
    };
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            const ok = std.mem.eql(u8, g.header("authorization").?, "Bearer new");
            try g.answer(if (ok) .ok else .unauthorized, g.seen.body, &.{});
        }
    }.answer);
    defer f.deinit();
    var source: Source = .{};
    f.api.auth = &.{.{ .bearer = .from(&source) }};
    // Though it is a POST: the server did nothing with the first.
    const request: Client.Request = .{
        .method = .POST,
        .path = "/",
        .body = .{ .content_type = "text/plain", .bytes = "hi" },
    };
    try testing.expectEqualStrings("hi", (try f.api.send(arena, request)).body);
    try testing.expectEqual(2, f.server.seen.items.len);
    source.next = "other";
    try testing.expectError(error.HttpStatus, f.api.send(arena, request));
    try testing.expectEqual(4, f.server.seen.items.len);
    source.next = "old"; // no use trying it again
    try testing.expectError(error.HttpStatus, f.api.send(arena, request));
    try testing.expectEqual(5, f.server.seen.items.len);
    source.next = "";
    try testing.expectError(error.LoginExpired, f.api.send(arena, request));
}

test "credentials stay with their server, whatever it redirects to" {
    var other: Server = undefined;
    try other.start(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.ok, "other", &.{});
        }
    }.answer);
    defer other.stop();
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            const target = g.request.head.target;
            const Rule = struct { []const u8, http.Status, []const u8, []const u8 };
            for ([_]Rule{
                .{ "/away", .found, g.server.other, "/x" },
                .{ "/away307", .temporary_redirect, g.server.other, "/x" },
                .{ "/leak", .found, g.server.other, "/x?k=k1" },
                .{ "/here", .permanent_redirect, "", "/end?a=1" },
                .{ "/see", .see_other, "", "end" },
                .{ "/loop", .found, "", "/loop" },
                .{ "/bad", .found, "", "ftp://x/" },
            }) |rule| if (std.mem.eql(u8, target, rule[0])) {
                var buffer: [100]u8 = undefined;
                const to = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ rule[2], rule[3] });
                return g.answer(rule[1], "moved", &.{.{ .name = "location", .value = to }});
            };
            try g.answer(.ok, "end", &.{});
        }
    }.answer);
    defer f.deinit();
    f.server.other = other.base();
    f.api.auth = &.{ .{ .token = "s1" }, .{ .header = .{ .name = "x-key", .value = "k1" } } };
    f.api.headers = &.{
        .{ .name = "x-tenant", .value = "t" }, .{ .name = "Cookie", .value = "c=1" },
    };

    const away = try f.api.send(arena, .{ .path = "/away" });
    try testing.expectEqualStrings("other", away.body);
    try testing.expect(std.mem.startsWith(u8, away.url, other.base()));
    for ([_][]const u8{ "authorization", "x-key", "x-tenant", "cookie" }) |name| {
        try testing.expect(Server.headerIn(f.server.seen.items[0].head, name) != null);
        try testing.expectEqual(null, Server.headerIn(other.seen.items[0].head, name));
    }
    // Nor with a whole URL, but for what the request itself has.
    const direct = try std.fmt.allocPrint(arena, "{s}/y", .{other.base()});
    _ = try f.api.send(arena, .{
        .path = direct,
        .headers = &.{.{ .name = "x-amz-date", .value = "1" }},
    });
    try testing.expectEqual(null, Server.headerIn(other.seen.items[1].head, "authorization"));
    try testing.expectEqual(null, Server.headerIn(other.seen.items[1].head, "x-tenant"));
    try testing.expect(Server.headerIn(other.seen.items[1].head, "x-amz-date") != null);

    const body: Body = .{ .content_type = "text/plain", .bytes = "b" };
    for ([_]struct { Client.Request, anyerror }{
        .{ .{ .path = "/away307", .method = .PUT, .body = body }, error.UnsafeRedirect },
        .{ .{ .path = "/leak" }, error.UnsafeRedirect },
        .{ .{ .path = "/loop" }, error.TooManyRedirects },
        .{ .{ .path = "/bad" }, error.InvalidResponse },
    }) |case| try testing.expectError(case[1], f.api.send(arena, case[0]));
    try testing.expectEqual(2, other.seen.items.len);

    // At the same server: again with the body, or as a GET.
    f.server.seen.clearRetainingCapacity();
    _ = try f.api.send(arena, .{ .path = "/here", .method = .POST, .body = body });
    try f.server.expectLine(1, "POST /end?a=1");
    try testing.expectEqualStrings("b", f.server.seen.items[1].body);
    try testing.expect(Server.headerIn(f.server.seen.items[1].head, "authorization") != null);
    _ = try f.api.send(arena, .{ .path = "/see", .method = .POST, .body = body });
    try f.server.expectLine(3, "GET /end");
    try testing.expectEqual(null, Server.headerIn(f.server.seen.items[3].head, "content-type"));
}

test "what cannot be sent safely is refused before anything is" {
    var std_client: http.Client = .{ .allocator = testing.failing_allocator, .io = testing.io };
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var api: Client = .{ .client = &std_client, .base_url = "http://api.test" };
    for ([_]struct { []const Client.Auth, []const u8, []const http.Header, anyerror }{
        .{ &.{.{ .token = "t" }}, "/", &.{}, error.InsecureUrl },
        .{ &.{.{ .query = .{ .name = "k", .value = "v" } }}, "/", &.{}, error.InsecureUrl },
        .{ &.{}, "/", &.{.{ .name = "Cookie", .value = "a=1" }}, error.InsecureUrl },
        .{ &.{}, "/", &.{.{ .name = "x", .value = "a\r\nb: c" }}, error.InvalidRequest },
        .{ &.{}, "/", &.{.{ .name = "a b", .value = "" }}, error.InvalidRequest },
        .{ &.{}, "/", &.{.{ .name = "Content-Length", .value = "1" }}, error.InvalidRequest },
        .{ &.{}, "/a b", &.{}, error.InvalidRequest },
        .{ &.{}, "https://u:p@api.test/", &.{}, error.InvalidRequest },
    }) |case| {
        api.auth = case[0];
        try testing.expectError(case[3], api.send(state.allocator(), .{
            .path = case[1],
            .headers = case[2],
        }));
        const said = try std.fmt.allocPrint(state.allocator(), "{f}", .{api.failure.?});
        try testing.expectEqual(null, std.mem.indexOf(u8, said, "u:p"));
    }
    api.base_url = "https://api.test";
    api.auth = &.{.{ .token = "t\n" }};
    try testing.expectError(error.InvalidRequest, api.send(state.allocator(), .{ .path = "/" }));
    try testing.expectEqual(null, std.mem.indexOf(u8, api.failure.?.message, "t\n"));
}

test "pages follow the links, and stop at one that goes nowhere" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            const links = [_][]const u8{
                "</orders?page=2>; rel=\"next\"",
                "<?page=3>; rel=prev, <?page=3>; rel=next",
                "<?page=3>; rel=next",
            };
            try g.answer(.ok, "[1]", &.{.{ .name = "link", .value = links[n] }});
        }
    }.answer);
    defer f.deinit();
    f.api.auth = &.{.{ .token = "t" }};
    var pages = f.api.pages(arena, .{ .path = "/orders", .query = "limit=1" });
    var sum: usize = 0;
    for (0..2) |_| sum += (try (try pages.next()).?.json([1]u8, arena))[0];
    try testing.expectEqual(2, sum);
    try testing.expectError(error.InvalidResponse, pages.next());
    try testing.expectEqual(null, try pages.next());
    try f.server.expectLine(0, "GET /orders?limit=1");
    try f.server.expectLine(2, "GET /orders?page=3");
    try testing.expect(Server.headerIn(f.server.seen.items[2].head, "authorization") != null);
}

test "an answer that is still right comes from the cache, to the same user only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cache: Cache = try .open(testing.io, tmp.dir, "c", .{});
    defer cache.close(testing.io);
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            // As Go, Python, and GitHub have it: a 304 without a `Content-Length`.
            if (g.header("if-none-match") != null) {
                try g.request.server.out.writeAll("HTTP/1.1 304 Not Modified\r\nx-left: 9\r\n\r\n");
                return g.request.server.out.flush();
            }
            try g.answer(.ok, g.header("authorization").?, &.{
                .{ .name = "etag", .value = "\"1\"" }, .{ .name = "x-left", .value = "10" },
            });
        }
    }.answer);
    defer f.deinit();
    f.api.cache = .in(cache);
    f.api.timeout = .fromSeconds(20);
    f.api.auth = &.{.{ .token = "ada" }};
    for ([_]bool{ false, true, true }) |cached| {
        const response = try f.api.send(arena, .{ .path = "/me" });
        try testing.expectEqual(cached, response.from_cache);
        try testing.expectEqualStrings("Bearer ada", response.body);
        try testing.expectEqualStrings(if (cached) "9" else "10", response.header("x-left").?);
    }
    f.api.auth = &.{.{ .token = "bob" }};
    const response = try f.api.send(arena, .{ .path = "/me" });
    try testing.expectEqualStrings("Bearer bob", response.body);
    try testing.expectEqual(1, f.server.connections);
}

test "a server that takes too long, or sends too much" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            if (n < 2) return testing.io.sleep(.fromSeconds(60), .awake);
            try g.answer(.ok, "12345", &.{});
        }
    }.answer);
    defer f.deinit();
    f.api.retry.attempts = 2;
    f.api.max_size = 5;
    const request: Client.Request = .{ .path = "/", .timeout = .fromMilliseconds(100) };
    try testing.expectError(error.Timeout, f.api.send(arena, request));
    try testing.expectEqual(2, f.server.seen.items.len);
    try testing.expectEqualStrings("no answer within 100ms", f.api.failure.?.message);
    try testing.expectEqualStrings("12345", (try f.api.send(arena, .{ .path = "/" })).body);
    f.api.max_size = 4;
    try testing.expectError(error.TooLarge, f.api.send(arena, .{ .path = "/" }));
}

test "a compressed body, and an answer after early hints" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            const out = g.request.server.out;
            // "hello" by Python's gzip.compress.
            const body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xcb\x48\xcd\xc9\xc9\x07\x00" ++
                "\x86\xa6\x10\x36\x05\x00\x00\x00";
            try out.writeAll("HTTP/1.1 103 Early Hints\r\nlink: </a>\r\n\r\n");
            try out.print("HTTP/1.1 200 OK\r\ncontent-encoding: gzip\r\n" ++
                "transfer-encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ body.len, body });
            try out.flush();
        }
    }.answer);
    defer f.deinit();
    for (0..2) |_|
        try testing.expectEqualStrings("hello", (try f.api.send(arena, .{ .path = "/" })).body);
    try testing.expectEqual(1, f.server.connections);
}

/// Sends `events`, a chunk each, then waits.
fn sendEvents(g: *Server.Got, events: []const []const u8, then: enum { end, wait, drop }) !void {
    const out = g.request.server.out;
    try out.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream; charset=utf-8\r\n" ++
        "transfer-encoding: chunked\r\n\r\n");
    for (events) |event| {
        try out.print("{x}\r\n{s}\r\n", .{ event.len, event });
        try out.flush();
    }
    switch (then) {
        .wait => try testing.io.sleep(.fromSeconds(60), .awake),
        .end => {
            try out.writeAll("0\r\n\r\n");
            try out.flush();
        },
        .drop => return error.Done,
    }
}

test "events come as they are sent, and the wait for the next can be canceled" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try sendEvents(g, &.{ "data: 1\n\nda", "ta: 2\r", "\n\r\n" }, .wait);
        }
    }.answer);
    defer f.deinit();
    f.api.timeout = .fromSeconds(10); // for the head alone
    var events = try f.api.events(arena, .{
        .method = .POST,
        .path = "/chat",
        .body = try .json(arena, .{ .prompt = "hi" }),
    }, .{});
    defer events.deinit();
    try testing.expectEqualStrings("1", (try events.next()).?.data);
    try testing.expectEqualStrings("2", (try events.next()).?.data);
    try testing.expectEqualStrings(
        "text/event-stream",
        Server.headerIn(f.server.seen.items[0].head, "accept").?,
    );
    var waiting = try testing.io.concurrent(Client.Events.next, .{&events});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, waiting.cancel(testing.io));
}

test "a stream that ends is over, one that breaks off is an error or goes on" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            const id = g.header("last-event-id") orelse "";
            if (std.mem.eql(u8, g.request.head.target, "/ends"))
                return sendEvents(g, &.{"data: 1\n\n"}, .end);
            if (std.mem.eql(u8, g.request.head.target, "/json")) return g.answer(.ok, "{}", &.{});
            if (n == 3 or id.len > 0 and id[0] == '2') return g.answer(.no_content, "", &.{});
            if (id.len > 0) return sendEvents(g, &.{"id: 2\ndata: b\n\n"}, .end);
            try sendEvents(g, &.{"retry: 1\nid: 1\ndata: a\n\nid: 9\ndata: cut"}, .drop);
        }
    }.answer);
    defer f.deinit();
    {
        var events = try f.api.events(arena, .{ .path = "/ends" }, .{});
        defer events.deinit();
        _ = (try events.next()).?;
        try testing.expectEqual(null, try events.next());
        try testing.expectEqual(null, try events.next());
    }
    {
        var events = try f.api.events(arena, .{ .path = "/" }, .{});
        defer events.deinit();
        _ = (try events.next()).?;
        try testing.expectError(error.RequestFailed, events.next());
        try testing.expectEqualStrings("the stream broke off", f.api.failure.?.message);
    }
    {
        f.server.seen.clearRetainingCapacity();
        var events = try f.api.events(arena, .{ .path = "/" }, .{ .reconnect = true });
        defer events.deinit();
        try testing.expectEqualStrings("a", (try events.next()).?.data);
        const second = (try events.next()).?;
        try testing.expectEqualStrings("b", second.data);
        try testing.expectEqualStrings("2", second.id);
        try testing.expectEqual(null, try events.next());
        try testing.expectEqual(3, f.server.seen.items.len);
        const again = f.server.seen.items[1].head;
        try testing.expectEqualStrings("1", Server.headerIn(again, "last-event-id").?);
    }
    try testing.expectError(error.InvalidResponse, f.api.events(arena, .{ .path = "/json" }, .{}));
    try testing.expectError(error.InvalidRequest, f.api.events(
        arena,
        .{ .path = "/", .method = .POST },
        .{ .reconnect = true },
    ));
}

test "a POST does not go to a connection that the server may have closed" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.ok, "", &.{});
            return error.Done; // closes it, without having said so
        }
    }.answer);
    defer f.deinit();
    _ = try f.api.send(arena, .{ .path = "/" });
    f.api.last_used = f.api.last_used.?.subDuration(.fromSeconds(3));
    _ = try f.api.send(arena, .{ .path = "/", .method = .POST });
    try testing.expectEqual(2, f.server.connections);
    // Nor right after, once it has: a POST that is lost would not be sent again.
    if (builtin.os.tag != .windows) try testing.io.sleep(.fromMilliseconds(50), .awake);
    _ = try f.api.send(arena, .{ .path = "/", .method = .POST });
    try testing.expectEqual(3, f.server.connections);
}

/// A file of `text` in `tmp`.
fn fileOf(tmp: *testing.TmpDir, text: []const u8) !Io.File {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = text });
    return tmp.dir.openFile(testing.io, "f", .{});
}

test "bodies from a file, a stream, and a form of both, counted as they go" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.ok, "", &.{});
        }
    }.answer);
    defer f.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fileOf(&tmp, "from a file");
    defer file.close(testing.io);

    const Count = struct {
        done: u64 = 0,
        total: ?u64 = null,
        fn report(context: ?*anyopaque, done: u64, total: ?u64) void {
            const count: *@This() = @ptrCast(@alignCast(context.?));
            count.* = .{ .done = done, .total = total };
        }
    };
    var count: Count = .{};
    const progress: @FieldType(Client.Request, "progress") =
        .{ .context = &count, .report = Count.report };
    const from_file: Body = try .file(arena, testing.io, file, "text/plain");
    for ([_]http.Method{ .PUT, .DELETE }) |method| { // std sends none with a DELETE
        _ = try f.api.send(arena, .{
            .path = "/",
            .method = method,
            .body = from_file,
            .progress = progress,
        });
        const seen = f.server.seen.getLast();
        try testing.expectEqualStrings("from a file", seen.body);
        try testing.expectEqualStrings("11", Server.headerIn(seen.head, "content-length").?);
        try testing.expectEqualDeep(Count{ .done = 11, .total = 11 }, count);
    }

    for ([_]?u64{ 6, null }) |size| for ([_]http.Method{ .POST, .DELETE }) |method| {
        var reader: Io.Reader = .fixed("stream");
        _ = try f.api.send(arena, .{
            .path = "/",
            .method = method,
            .body = try .stream(arena, &reader, size, "text/plain"),
            .progress = progress,
        });
        const seen = f.server.seen.getLast();
        try testing.expectEqualStrings("stream", seen.body);
        const chunked = Server.headerIn(seen.head, "transfer-encoding") != null;
        try testing.expectEqual(size == null, chunked);
        try testing.expectEqualDeep(Count{ .done = 6, .total = size }, count);
    };
    // Every byte of it went, so the connection is as good as new. (On Windows a request that
    // cannot be sent twice gets a connection of its own: `freshConnection`.)
    if (builtin.os.tag != .windows) try testing.expectEqual(1, f.server.connections);

    _ = try f.api.send(arena, .{ .path = "/", .method = .POST, .body = try .multipart(
        arena,
        testing.io,
        &.{
            .{ .name = "a", .bytes = "1" },
            .{ .name = "f", .filename = "f.txt", .piece = try .from(arena, testing.io, file) },
        },
    ) });
    const seen = f.server.seen.getLast();
    try testing.expect(std.mem.indexOf(u8, seen.body, "\r\n\r\nfrom a file\r\n--") != null);
    const length = Server.headerIn(seen.head, "content-length").?;
    try testing.expectFmt(length, "{d}", .{seen.body.len});
}

test "a file is sent again after a 503 or a 307, a stream that was read is not" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            if (n % 2 == 1) return g.answer(.ok, "", &.{});
            if (std.mem.indexOf(u8, g.seen.head, "/busy") != null)
                return g.answer(.service_unavailable, "", &.{});
            try g.answer(.temporary_redirect, "", &.{.{ .name = "location", .value = "/there" }});
        }
    }.answer);
    defer f.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fileOf(&tmp, "again");
    defer file.close(testing.io);
    const body: Body = try .file(arena, testing.io, file, "text/plain");
    for ([_][]const u8{ "/busy", "/moved" }) |path| {
        _ = try f.api.send(arena, .{ .path = path, .method = .PUT, .body = body });
        try testing.expectEqualStrings("again", f.server.seen.getLast().body);
    }
    try testing.expectEqual(4, f.server.seen.items.len);

    var busy: Io.Reader = .fixed("once");
    const result = f.api.send(arena, .{
        .path = "/busy",
        .method = .PUT,
        .body = try .stream(arena, &busy, null, "text/plain"),
    });
    try testing.expectError(error.HttpStatus, result);
    try testing.expectEqual(5, f.server.seen.items.len);
    _ = try f.api.send(arena, .{ .path = "/busy" }); // To an even number again.
    var moved: Io.Reader = .fixed("once");
    try testing.expectError(error.BodyFailed, f.api.send(arena, .{
        .path = "/moved",
        .method = .PUT,
        .body = try .stream(arena, &moved, null, "text/plain"),
    }));
    try testing.expectEqualStrings(
        "redirected, and the body cannot be sent again",
        f.api.failure.?.message,
    );
}

/// Endless, and never to be read by a server that has said no.
fn endless(_: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    return w.splatByte('x', limit.minInt(4096)) catch error.WriteFailed;
}
const endless_vtable: Io.Reader.VTable = .{ .stream = endless };

test "a server that answers before it has the body is heard at once" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(_: *Server.Got, _: usize) !void {}
    }.answer);
    defer f.deinit();
    for ([_]bool{ true, false }) |hangs_up| {
        f.server.first = if (hangs_up) struct {
            fn first(g: *Server.Got, _: usize) !bool {
                try g.raw("HTTP/1.1 413 Content Too Large\r\ncontent-length: 7\r\n\r\ntoo big");
                return false;
            }
        }.first else struct {
            // Reads no more, and holds on to the connection.
            fn first(g: *Server.Got, _: usize) !bool {
                const out = g.request.server.out;
                try out.writeAll("HTTP/1.1 413 Content Too Large\r\ncontent-length: 7\r\n\r\ntoo big");
                try out.flush();
                try testing.io.sleep(.fromSeconds(20), .awake);
                return false;
            }
        }.first;
        for ([_]bool{ true, false }) |asks| {
            var buffer: [4096]u8 = undefined;
            var reader: Io.Reader = .{
                .vtable = &endless_vtable,
                .buffer = &buffer,
                .seek = 0,
                .end = 0,
            };
            const started: Io.Timestamp = .now(testing.io, .awake);
            // With an `Expect` of its own the request does not wait for a word.
            const headers = [_]http.Header{.{ .name = "expect", .value = "100-continue" }};
            const response = try f.api.fetch(arena, .{
                .path = "/",
                .method = .POST,
                .headers = if (asks) &.{} else &headers,
                .body = try .stream(arena, &reader, null, "text/plain"),
            });
            try testing.expectEqual(.payload_too_large, response.status);
            if (!hangs_up) try testing.expectEqualStrings("too big", response.body);
            const took = started.durationTo(.now(testing.io, .awake));
            try testing.expect(took.toMilliseconds() < 5000);
            if (asks) try testing.expectEqual(0, reader.end); // Not read from at all.
        }
    }
}

test "the server is asked before a large body: a new token, or no idea, costs nothing" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.ok, "", &.{});
        }
    }.answer);
    defer f.deinit();
    const Tokens = struct {
        fn get(_: *anyopaque, _: Allocator, rejected: ?[]const u8) ![]const u8 {
            return if (rejected == null) "old" else "new";
        }
    };
    f.api.auth = &.{.{ .bearer = .{ .context = &f, .get = Tokens.get } }};
    f.server.first = struct {
        fn first(g: *Server.Got, n: usize) !bool {
            const out = g.request.server.out;
            if (n == 0) {
                try testing.expectEqualStrings("Bearer old", g.header("authorization").?);
                try g.raw("HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n");
            }
            try testing.expectEqualStrings("Bearer new", g.header("authorization").?);
            if (n == 1) {
                try testing.expectEqualStrings("100-continue", g.header("expect").?);
                try g.raw("HTTP/1.1 417 Expectation Failed\r\ncontent-length: 0\r\n\r\n");
            }
            if (g.header("expect") != null) {
                try out.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
                try out.flush();
            }
            return true;
        }
    }.first;
    var reader: Io.Reader = .fixed("only once");
    const body: Body = try .stream(arena, &reader, null, "text/plain");
    _ = try f.api.send(arena, .{ .path = "/", .method = .POST, .body = body });
    try testing.expectEqual(3, f.server.asked.load(.monotonic));
    try testing.expectEqualStrings("only once", f.server.seen.getLast().body);
    try testing.expectEqual(null, Server.headerIn(f.server.seen.getLast().head, "expect"));
    const started: Io.Timestamp = .now(testing.io, .awake);
    var more: Io.Reader = .fixed("told to go on");
    f.api.auth = &.{.{ .token = "new" }};
    _ = try f.api.send(arena, .{
        .path = "/",
        .method = .POST,
        .body = try .stream(arena, &more, null, "text/plain"),
    });
    try testing.expect(started.durationTo(.now(testing.io, .awake)).toMilliseconds() < 900);
    try testing.expectEqualStrings("told to go on", f.server.seen.getLast().body);
}

test "a body that ends too soon ends the request, and one that grew is cut" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.ok, "", &.{});
        }
    }.answer);
    defer f.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fileOf(&tmp, "12345");
    defer file.close(testing.io);
    const body: Body = try .file(arena, testing.io, file, "text/plain");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "1234567" });
    _ = try f.api.send(arena, .{ .path = "/", .method = .PUT, .body = body });
    try testing.expectEqualStrings("12345", f.server.seen.getLast().body);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "123" });
    const shrunk = f.api.send(arena, .{ .path = "/", .method = .PUT, .body = body });
    try testing.expectError(error.BodyFailed, shrunk);
    try testing.expectEqualStrings(
        "the file got shorter while it was sent",
        f.api.failure.?.message,
    );
    var short: Io.Reader = .fixed("123");
    try testing.expectError(error.BodyFailed, f.api.send(arena, .{
        .path = "/",
        .method = .POST,
        .body = try .stream(arena, &short, 5, "text/plain"),
    }));
}

/// Gives `left` bytes, one every 40 ms.
const Trickle = struct {
    left: usize,
    interface: Io.Reader,

    fn stream(r: *Io.Reader, w: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
        const t: *Trickle = @alignCast(@fieldParentPtr("interface", r));
        if (t.left == 0) return error.EndOfStream;
        t.left -= 1;
        testing.io.sleep(.fromMilliseconds(40), .awake) catch return error.ReadFailed;
        try w.writeByte('x');
        return 1;
    }
};

test "the time limit is for a server that takes nothing, not for a long body" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.ok, "", &.{});
        }
    }.answer);
    defer f.deinit();
    f.api.timeout = .fromMilliseconds(200);
    f.server.first = struct {
        fn first(g: *Server.Got, _: usize) !bool {
            try g.request.server.out.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
            try g.request.server.out.flush();
            return true;
        }
    }.first;
    var buffer: [16]u8 = undefined;
    var trickle: Trickle = .{ .left = 15, .interface = .{
        .vtable = &.{ .stream = Trickle.stream },
        .buffer = &buffer,
        .seek = 0,
        .end = 0,
    } };
    _ = try f.api.send(arena, .{
        .path = "/",
        .method = .POST,
        .body = try .stream(arena, &trickle.interface, null, "text/plain"),
    });
    try testing.expectEqualStrings(&@as([15]u8, @splat('x')), f.server.seen.getLast().body);

    f.server.first = struct {
        fn first(_: *Server.Got, _: usize) !bool {
            try testing.io.sleep(.fromSeconds(20), .awake);
            return false;
        }
    }.first;
    var big: [4096]u8 = undefined;
    const made: Io.Reader = .{ .vtable = &endless_vtable, .buffer = &big, .seek = 0, .end = 0 };
    var reader = made;
    f.api.timeout = .fromMilliseconds(1500); // More than it waits to be told to go on.
    const started: Io.Timestamp = .now(testing.io, .awake);
    try testing.expectError(error.Timeout, f.api.send(arena, .{
        .path = "/",
        .method = .POST,
        .body = try .stream(arena, &reader, null, "text/plain"),
    }));
    // Nor does it take long to stop, with a write that waits.
    f.api.timeout = null;
    reader = made;
    const endless_body: Body = try .stream(arena, &reader, null, "text/plain");
    var call = try testing.io.concurrent(Client.send, .{ &f.api, arena, .{
        .path = "/",
        .method = .POST,
        .body = endless_body,
    } });
    try testing.io.sleep(.fromMilliseconds(1300), .awake);
    try testing.expectError(error.Canceled, call.cancel(testing.io));
    try testing.expect(started.durationTo(.now(testing.io, .awake)).toMilliseconds() < 8000);
}

test "a body is read as it arrives, or not to its end" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            if (n == 0) return g.answer(.not_found, "{\"message\":\"no such cup\"}", &.{});
            const out = g.request.server.out;
            try out.writeAll("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" ++
                "3\r\n\x00ab\r\n");
            try out.flush();
            if (n == 1) return testing.io.sleep(.fromSeconds(60), .awake);
            try out.writeAll("0\r\n\r\n");
            try out.flush();
        }
    }.answer);
    defer f.deinit();
    // No password, as with an API key for a user.
    f.api.auth = &.{.{ .basic = .{ .user = "key", .password = "" } }};
    try testing.expectError(error.HttpStatus, f.api.open(arena, .{ .path = "/" }));
    try testing.expectEqualStrings("no such cup", f.api.failure.?.message);
    try testing.expectEqualStrings("{\"message\":\"no such cup\"}", f.api.failure.?.body);
    for ([_]bool{ false, true }) |ends| {
        const stream = try f.api.open(arena, .{ .method = .POST, .path = "/" });
        defer stream.close(); // at once, though the body goes on
        try testing.expectEqual(.ok, stream.head.status);
        try testing.expectEqualStrings("\x00ab", try stream.reader.take(3));
        if (!ends) continue;
        try testing.expectError(error.EndOfStream, stream.reader.takeByte());
        try testing.expect(stream.isWhole());
    }
}

test "a head that ends in no empty line is no answer" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.request.server.out.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\n\r\n");
            try g.request.server.out.flush();
        }
    }.answer);
    defer f.deinit();
    f.api.retry.attempts = 1;
    f.api.timeout = .fromMilliseconds(500);
    // Whether std takes it for an end, or waits for more, depends on the CPU's vectors.
    if (f.api.send(arena, .{ .path = "/" })) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.RequestFailed or err == error.Timeout);
}

test "a call can be canceled, between attempts too" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            if (n == 0) return testing.io.sleep(.fromSeconds(60), .awake);
            try g.answer(.service_unavailable, "", &.{.{ .name = "retry-after", .value = "50" }});
        }
    }.answer);
    defer f.deinit();
    for (0..2) |n| {
        var call = try testing.io.concurrent(Client.send, .{ &f.api, arena, .{ .path = "/" } });
        while (@atomicLoad(usize, &f.server.seen.items.len, .acquire) <= n)
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        try testing.io.sleep(.fromMilliseconds(20), .awake);
        try testing.expectError(error.Canceled, call.cancel(testing.io));
    }
}

test "a page of another server gets none of the request's credentials" {
    var other: Server = undefined;
    try other.start(struct {
        fn answer(g: *Server.Got, n: usize) !void {
            const last: []const http.Header = &.{};
            try g.answer(.ok, "", if (n == 0) &.{
                .{ .name = "link", .value = "<?page=3>; rel=next" },
            } else last);
        }
    }.answer);
    defer other.stop();
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(g: *Server.Got, _: usize) !void {
            try g.answer(.found, "", &.{.{ .name = "location", .value = g.server.other }});
        }
    }.answer);
    defer f.deinit();
    f.server.other = other.base();
    var pages = f.api.pages(arena, .{
        .path = "/",
        .auth = &.{.{ .token = "s3cret" }},
        .headers = &.{.{ .name = "x-key", .value = "k3y" }},
    });
    while (try pages.next()) |_| {}
    try testing.expectEqual(2, other.seen.items.len);
    try testing.expect(Server.headerIn(f.server.seen.items[0].head, "x-key") != null);
    for (other.seen.items) |seen| for ([_][]const u8{ "authorization", "x-key" }) |name|
        try testing.expectEqual(null, Server.headerIn(seen.head, name));
}

/// Takes its time, and keeps to itself that it was canceled, as a file's writer does.
fn slowDrain(_: *Io.Writer, _: []const []const u8, _: usize) Io.Writer.Error!usize {
    testing.io.sleep(.fromMilliseconds(200), .awake) catch return error.WriteFailed;
    return error.WriteFailed;
}

test "a cancel during a trace is not lost" {
    var f: Fixture = undefined;
    const arena = try f.init(struct {
        fn answer(_: *Server.Got, _: usize) !void {
            try testing.io.sleep(.fromSeconds(5), .awake);
        }
    }.answer);
    defer f.deinit();
    var slow: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = slowDrain } };
    f.api.trace = .to(&slow);
    const start: Io.Timestamp = .now(testing.io, .awake);
    var call = try testing.io.concurrent(Client.send, .{ &f.api, arena, .{ .path = "/" } });
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    try testing.expectError(error.Canceled, call.cancel(testing.io));
    const took = start.durationTo(.now(testing.io, .awake));
    try testing.expect(took.toMilliseconds() < 3000);
}
