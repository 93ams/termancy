//! The login of a generated program, against an issuer on the loopback; neither a browser nor
//! the keychain has a part in it (`login_hooks.zig`).

const std = @import("std");
const testing = std.testing;
const club = @import("club");
const hooks = @import("login_hooks");
const Server = @import("Server.zig");

const Setup = struct {
    server: Server,
    state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    dir: []const u8,
    discovery: []const u8,

    /// `answers` whose body is empty get the issuer's addresses.
    fn start(s: *Setup, answers: []Server.Answer) !void {
        s.state = .init(testing.allocator);
        errdefer s.state.deinit();
        const arena = s.state.allocator();
        s.tmp = testing.tmpDir(.{});
        errdefer s.tmp.cleanup();
        s.dir = try s.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        try s.server.start(answers);
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{
            s.server.listener.socket.address.getPort(),
        });
        for (answers) |*answer| if (answer.body.len == 0) {
            answer.body = try std.fmt.allocPrint(arena,
                \\{{"issuer":"{0s}","authorization_endpoint":"{0s}/authorize",
                \\ "token_endpoint":"{0s}/token","revocation_endpoint":"{0s}/revoke",
                \\ "device_authorization_endpoint":"{0s}/device",
                \\ "scopes_supported":["openid","offline_access"],"jwks_uri":"{0s}/jwks"}}
            , .{url});
        };
        hooks.arena = arena;
        hooks.issuer = url;
        hooks.secrets = .empty;
    }

    fn stop(s: *Setup) void {
        s.server.stop();
        s.tmp.cleanup();
        s.state.deinit();
    }

    fn run(
        s: *Setup,
        args: []const []const u8,
        env: []const [2][]const u8,
    ) !@import("cli").testing.Run {
        const own = [_][2][]const u8{
            .{ "XDG_STATE_HOME", s.dir }, .{ "HOME", s.dir }, .{ "LOCALAPPDATA", s.dir },
            .{ "DISPLAY", ":0" },
        };
        const all = try std.mem.concat(s.state.allocator(), [2][]const u8, &.{ &own, env });
        return s.server.run(&club.root, args, all);
    }

    fn expectRun(s: *Setup, args: []const []const u8, status: u8, out: []const u8) ![]const u8 {
        const result = try s.run(args, &.{});
        defer result.deinit();
        errdefer std.debug.print("{s}", .{result.err});
        try testing.expectEqualStrings(out, result.out);
        try testing.expectEqual(status, result.status);
        return s.state.allocator().dupe(u8, result.err);
    }

    fn expectEnd(text: []const u8, end: []const u8) !void {
        if (!std.mem.endsWith(u8, text, end)) return testing.expectEqualStrings(end, text);
    }
};

const refused: Server.Answer = .{ .status = .unauthorized, .body = "{\"message\":\"who?\"}" };
const me: Server.Answer = .{ .body = "{\"name\":\"ann\"}" };

test "log in, ask, renew, and log out" {
    var answers = [_]Server.Answer{
        refused,
        .{},
        .{ .body =
        \\{"access_token":"a1","token_type":"Bearer","expires_in":1,"refresh_token":"r1"}
        },
        .{ .body = "{\"access_token\":\"a2\",\"token_type\":\"Bearer\",\"expires_in\":3600}" },
        refused,
        .{ .body = "{\"access_token\":\"a3\",\"token_type\":\"Bearer\",\"expires_in\":3600}" },
        me,
        me,
        .{ .body = "{}" },
        refused,
    };
    var s: Setup = undefined;
    try s.start(&answers);
    defer s.stop();

    const ask = [_][]const u8{ "people", "show-me", "-ojsonl" };
    const hint = "401 Unauthorized: who? (set CLUB_TOKEN, or log in)\"}\n";
    try Setup.expectEnd(try s.expectRun(&ask, 1, ""), hint);
    try testing.expectEqual(null, Server.header(s.server.seen.items[0].head, "authorization"));

    try Setup.expectEnd(try s.expectRun(&.{"login"}, 0, ""), "Logged in.\n");
    try s.server.expect(1, "GET /.well-known/openid-configuration", "", &.{});
    try testing.expectEqualStrings("club-cli", hooks.param("client_id").?);
    try testing.expectEqualStrings(
        "openid%20offline_access%20read%20write%3Aposts",
        hooks.param("scope").?,
    );
    try testing.expect(std.mem.find(u8, s.server.seen.items[2].body, "code_verifier=") != null);
    try testing.expectEqual(1, hooks.secrets.count());
    // Only the addresses are in a file.
    var walker = try s.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer walker.close(testing.io);
    var files = try walker.walk(testing.allocator);
    defer files.deinit();
    while (try files.next(testing.io)) |entry| if (entry.kind == .file) {
        const text = try entry.dir.readFileAlloc(
            testing.io,
            entry.basename,
            s.state.allocator(),
            .unlimited,
        );
        try testing.expect(std.mem.find(u8, text, "r1") == null);
    };

    // The first token is due, the second is refused.
    _ = try s.expectRun(&ask, 0, "{\"name\":\"ann\"}\n");
    const renewal = "grant_type=refresh_token&refresh_token=r1&client_id=club-cli";
    try s.server.expect(3, "POST /token", renewal, &.{});
    const bearers = [_]struct { usize, []const u8 }{ .{ 4, "Bearer a2" }, .{ 6, "Bearer a3" } };
    for (bearers) |b|
        try s.server.expect(b[0], "GET /me", "", &.{.{ .name = "authorization", .value = b[1] }});
    try s.server.expect(5, "POST /token", renewal, &.{});

    // A variable is before the login.
    const given = try s.run(&ask, &.{.{ "CLUB_TOKEN", "mine" }});
    defer given.deinit();
    try given.expect(0, "{\"name\":\"ann\"}\n", "");
    try s.server.expect(7, "GET /me", "", &.{
        .{ .name = "authorization", .value = "Bearer mine" },
    });

    // Another client has not logged in.
    const other = try s.run(&.{"logout"}, &.{.{ "CLUB_CLIENT_ID", "other" }});
    defer other.deinit();
    try testing.expectEqual(1, hooks.secrets.count());

    _ = try s.expectRun(&.{"logout"}, 0, "");
    try s.server.expect(
        8,
        "POST /revoke",
        "token=r1&token_type_hint=refresh_token&client_id=club-cli",
        &.{},
    );
    try testing.expectEqual(0, hooks.secrets.count());
    try Setup.expectEnd(try s.expectRun(&ask, 1, ""), hint);
    try testing.expectEqual(answers.len, s.server.seen.items.len);
}

const device =
    \\{"device_code":"d","user_code":"AB-CD","verification_uri":"https://club.example/go",
    \\ "expires_in":60,"interval":1}
;
const token: Server.Answer = .{
    .body = "{\"access_token\":\"a\",\"token_type\":\"Bearer\",\"expires_in\":3600}",
};

test "a code for another device" {
    var answers = [_]Server.Answer{
        .{},
        .{ .body = device },
        .{ .status = .bad_request, .body = "{\"error\":\"authorization_pending\"}" },
        token,
        me,
    };
    var s: Setup = undefined;
    try s.start(&answers);
    defer s.stop();
    hooks.visited = "";
    try testing.expectEqualStrings(
        "To log in, visit https://club.example/go and enter the code AB-CD\nLogged in.\n",
        try s.expectRun(&.{ "login", "--device" }, 0, ""),
    );
    try s.server.expect(
        1,
        "POST /device",
        "client_id=club-cli&scope=openid%20offline_access%20read%20write%3Aposts",
        &.{},
    );
    const poll = "device_code=d";
    for (2..4) |n| {
        const seen = s.server.seen.items[n];
        try testing.expect(std.mem.startsWith(u8, seen.head, "POST /token "));
        try testing.expect(std.mem.find(u8, seen.body, poll) != null);
    }
    _ = try s.expectRun(&.{ "people", "show-me", "-ojsonl" }, 0, "{\"name\":\"ann\"}\n");
    try testing.expectEqualStrings("", hooks.visited);
}

test "a service that has nothing but codes, and says all of its addresses" {
    var answers = [_]Server.Answer{ .{ .body = device }, token, me };
    var s: Setup = undefined;
    try s.start(&answers);
    defer s.stop();
    hooks.visited = "";
    hooks.is_device_only = true;
    defer hooks.is_device_only = false;
    // With a browser there, too.
    _ = try s.expectRun(&.{"login"}, 0, "");
    try testing.expectEqualStrings("", hooks.visited);
    try testing.expect(std.mem.startsWith(u8, s.server.seen.items[0].head, "POST /device "));
    _ = try s.expectRun(&.{ "people", "show-me", "-ojsonl" }, 0, "{\"name\":\"ann\"}\n");
    try s.server.expect(2, "GET /me", "", &.{.{ .name = "authorization", .value = "Bearer a" }});
}

test "a program with a secret of its own" {
    var answers = [_]Server.Answer{
        .{},
        .{ .body = "{\"access_token\":\"m\",\"token_type\":\"Bearer\"}" },
        me,
        .{},
        .{ .status = .unauthorized, .body = "{\"error\":\"invalid_client\"}" },
        .{},
        .{
            .status = .temporary_redirect,
            .body = "x",
            .header = .{ .name = "location", .value = "http://127.0.0.1:1/token" },
        },
    };
    var s: Setup = undefined;
    try s.start(&answers);
    defer s.stop();
    const env = [_][2][]const u8{
        .{ "CLUB_CLIENT_ID", "a b" }, .{ "CLUB_CLIENT_SECRET", "p:w/d" },
    };
    const ask = [_][]const u8{ "people", "show-me", "-ojsonl" };
    const result = try s.run(&ask, &env);
    defer result.deinit();
    try result.expect(0, "{\"name\":\"ann\"}\n", "");
    // a%20b:p%3Aw%2Fd
    const grant = "grant_type=client_credentials&scope=read%20write%3Aposts";
    try s.server.expect(1, "POST /token", grant, &.{
        .{ .name = "authorization", .value = "Basic YSUyMGI6cCUzQXclMkZk" },
    });
    try s.server.expect(2, "GET /me", "", &.{.{ .name = "authorization", .value = "Bearer m" }});
    const wrong = try s.run(&ask, &env);
    defer wrong.deinit();
    try Setup.expectEnd(wrong.err, "/token: no token: invalid_client\"}\n");
    // The secret is not sent on.
    const moved = try s.run(&ask, &env);
    defer moved.deinit();
    try testing.expectEqual(1, moved.status);
    try testing.expect(std.mem.find(u8, moved.err, "p%3Aw") == null);
    // None said for how long it is good.
    try testing.expectEqual(0, hooks.secrets.count());
}

test "a program with a secret of its own keeps its token until it is due or refused" {
    const got = struct {
        fn token(comptime name: []const u8, comptime seconds: []const u8) Server.Answer {
            return .{ .body = "{\"access_token\":\"" ++ name ++ "\",\"token_type\":\"Bearer\"," ++
                "\"expires_in\":" ++ seconds ++ "}" };
        }
    };
    var answers = [_]Server.Answer{
        .{},                       got.token("one", "3600"),                   me,
        me,                        .{ .status = .unauthorized, .body = "{}" }, .{},
        got.token("two", "3600"),  me,                                         .{},
        got.token("three", "30"),  me,                                         .{},
        got.token("four", "3600"), me,
    };
    var s: Setup = undefined;
    try s.start(&answers);
    defer s.stop();
    const ask = [_][]const u8{ "people", "show-me", "-ojsonl" };
    // Where in `answers` each run is asked for "me", with which token, and secret.
    for ([_]struct { usize, []const u8, []const u8 }{
        .{ 2, "one", "a" },
        .{ 3, "one", "a" }, // kept
        .{ 7, "two", "a" }, // `one` is refused
        .{ 10, "three", "b" }, // another secret; soon due, so not kept
        .{ 13, "four", "b" },
    }) |run| {
        const env = [_][2][]const u8{
            .{ "CLUB_CLIENT_ID", "id" }, .{ "CLUB_CLIENT_SECRET", run[2] },
        };
        const result = try s.run(&ask, &env);
        defer result.deinit();
        try result.expect(0, "{\"name\":\"ann\"}\n", "");
        const bearer = try std.fmt.allocPrint(testing.allocator, "Bearer {s}", .{run[1]});
        defer testing.allocator.free(bearer);
        try s.server.expect(run[0], "GET /me", "", &.{
            .{ .name = "authorization", .value = bearer },
        });
    }
    try testing.expectEqual(1, hooks.secrets.count());
    // The secret itself is not in it.
    try testing.expect(std.mem.find(u8, hooks.secrets.values()[0], "\"b\"") == null);
}

test "an issuer that is another" {
    var answers = [_]Server.Answer{
        .{ .body =
        \\{"issuer":"https://evil.example","authorization_endpoint":"https://evil.example/a",
        \\ "token_endpoint":"https://evil.example/t"}
        },
        .{ .status = .not_found, .body = "{}" },
    };
    var s: Setup = undefined;
    try s.start(&answers);
    defer s.stop();
    hooks.visited = "";
    try Setup.expectEnd(
        try s.expectRun(&.{"login"}, 1, ""),
        " says that it is another issuer\n",
    );
    _ = try s.expectRun(&.{"login"}, 1, "");
    try testing.expectEqualStrings("", hooks.visited);
    try testing.expectEqual(0, hooks.secrets.count());
}

test "a group of the API's own that is called login" {
    var answers = [_]Server.Answer{.{ .status = .no_content, .body = " " }};
    var s: Setup = undefined;
    try s.start(&answers);
    defer s.stop();
    _ = try s.expectRun(&.{ "login-api", "list" }, 0, "");
    try s.server.expect(0, "GET /login", "", &.{});
}
