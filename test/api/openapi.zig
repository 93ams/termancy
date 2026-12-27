//! The program that `termancy cli init --from test/api/shop.yaml` writes, against a server on
//! the loopback.

const std = @import("std");
const testing = std.testing;
const cli = @import("cli");
const shop = @import("shop");
const Server = @import("Server.zig");

test "parameters go where the document says" {
    var server: Server = undefined;
    try server.start(&.{.{ .body =
        \\{"items":[{"id":1,"name":"a\u001b[31mb","price":2.50},{"id":12345678901234567890}]}
    }});
    defer server.stop();
    const result = try server.run(&shop.root, &.{
        "items",           "list",    "--query-output=o",    "--query-help", "a b",
        "--tag=1",         "--tag=2", "--ids=1",             "--ids=2",      "--near=1.5",
        "--near=-2",       "--sort",  "name",                "--sort=-name", "--session=s",
        "--x-trace=t",     "-o=text", "--header-max-size=3", "--max-size=4", "--v=yes",
        "--created-gte=5",
    }, &.{.{ "SHOP_TOKEN", "secret" }});
    defer result.deinit();
    // Without the control character, and with a number as it was written.
    try result.expect(0,
        \\ID                    NAME     TYPE  FN  A"B   
        \\1                     a [31mb                 
        \\12345678901234567890                          
        \\
    , "");
    try server.expect(0, "GET /items?output=o&help=a%20b&tag=1&tag=2&ids=1%2C2&near=1.5%7C-2" ++
        "&sort=-name&max_size=4&v=true&created%5Bgte%5D=5", "", &.{
        .{ .name = "x-trace", .value = "t" },
        .{ .name = "max-size", .value = "3" },
        .{ .name = "cookie", .value = "session=s" },
        .{ .name = "authorization", .value = "Bearer secret" },
    });
}

test "a body is made of flags, over the one given whole" {
    var server: Server = undefined;
    try server.start(&.{ .{ .status = .created, .body = "{\"id\":1}" }, .{}, .{} });
    defer server.stop();
    const made = try server.run(&shop.root, &.{
        "items",                  "create",        "--name=true",        "--price=1e3",
        "--type=\"",              "--in",          "--size=XL",          "--parts={\"name\":\"p\"}",
        "--maker-name=m",         "--thumbnail=x", "--attributes=a=b=c", "--attributes=d=",
        "--maker-address-city=c", "-ojson",
    }, &.{});
    defer made.deinit();
    try made.expect(0, "{\n  \"id\": 1\n}\n", "");
    try server.expect(0, "POST /items",
        \\{"name":"true","price":1e3,"type":"\"","in":true,"size":"XL","parts":[{"name":"p"}],
    ++
        \\"maker":{"name":"m","address":{"city":"c"}},"thumbnail":"eA==",
    ++
        \\"attributes":{"a":"b=c","d":""}}
    , &.{.{ .name = "content-type", .value = "application/json" }});

    const over = try server.run(&shop.root, &.{
        "items",     "create", "--body={\"x\":[1.10],\"name\":\"old\",\"parts\":[1]}", "--name=new",
        "--parts=2",
    }, &.{});
    defer over.deinit();
    try over.expect(0, "", "");
    try server.expect(1, "POST /items", "{\"x\":[1.10],\"name\":\"new\",\"parts\":[2]}", &.{});

    // The missing are named, those of an object that is there among them.
    const missing = try server.run(&shop.root, &.{
        "items", "create", "--maker-address-city=c",
    }, &.{});
    defer missing.deinit();
    try missing.expect(2, "", "shop: missing --name, --maker-name (or give all of it with " ++
        "--body)\nRun 'shop items create --help' for usage.\n");
    try testing.expectEqual(2, server.seen.items.len);
}

test "forms, files, and raw bodies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.png", .data = "\x00png" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "p.png", testing.allocator);
    defer testing.allocator.free(path);
    var server: Server = undefined;
    try server.start(&.{
        .{ .body = "{}" }, .{}, .{}, .{ .type = "image/png", .body = "\x00png" },
    });
    defer server.stop();
    const arena = server.arena.allocator();

    const charge = try server.run(&shop.root, &.{
        "charges",         "create",       "--amount=5",       "--expand=a", "--expand=b",
        "--card-number=4", "--card-cvc=1", "--metadata=k=v&w",
    }, &.{ .{ "SHOP_USER", "u" }, .{ "SHOP_PASSWORD", "p" }, .{ "SHOP_TENANT", "t" } });
    defer charge.deinit();
    try charge.expect(0, "", "");
    try server.expect(
        0,
        "POST /charges?tenant=t",
        "amount=5&expand%5B0%5D=a&expand%5B1%5D=b&card%5Bnumber%5D=4&card%5Bcvc%5D=1" ++
            "&metadata%5Bk%5D=v%26w",
        &.{.{ .name = "authorization", .value = "Basic dTpw" }},
    );

    const upload = try server.run(&shop.root, &.{
        "items", "upload-photos", "7", "--labels=a", "--caption=c",
        try std.mem.concat(
            arena,
            u8,
            &.{ "--file=", path },
        ),
    }, &.{});
    defer upload.deinit();
    try upload.expect(0, "", "");
    const body = server.seen.items[1].body;
    for ([_][]const u8{
        "name=\"file\"; filename=\"p.png\"", "\r\n\r\n\x00png\r\n", "name=\"labels\"",
        "name=\"caption\"\r\n\r\nc\r\n",
    }) |part| try testing.expect(std.mem.find(u8, body, part) != null);

    const put = try server.run(&shop.root, &.{
        "items", "put-photo", "7", try std.mem.concat(arena, u8, &.{ "--body=@", path }),
    }, &.{});
    defer put.deinit();
    try put.expect(0, "", "");
    try server.expect(2, "PUT /items/7/photo", "\x00png", &.{
        .{ .name = "content-type", .value = "image/png" },
    });

    const get = try server.run(&shop.root, &.{ "items", "get-photo", "7" }, &.{});
    defer get.deinit();
    try get.expect(0, "\x00png", "");

    // A model with these commands as tools cannot send a file away.
    const tool = try cli.testing.run(.{ .root = &shop.root }, &.{
        "items", "put-photo", "7", "--body=@/etc/passwd",
    }, .{ .env = &.{ .{ cli.mcp.variable, "1" }, .{ "SHOP_SERVER", "http://127.0.0.1:1" } } });
    defer tool.deinit();
    try tool.expect(1, "", "shop: /etc/passwd: a tool cannot send files\n");
}

test "pages" {
    var server: Server = undefined;
    try server.start(&.{
        .{ .body = "{\"items\":[{\"id\":1}],\"next_page_token\":\"b\"}" },
        .{ .body = "{\"items\":[{\"id\":1}],\"next_page_token\":\"b\"}" },
        .{ .body = "{\"items\":[{\"id\":2}],\"next_page_token\":\"\"}" },
        .{
            .body = "[{\"name\":\"a\",\"url\":\"u\"}]",
            .header = .{ .name = "link", .value = "</links?p=2>; rel=\"next\"" },
        },
        .{ .body = "[{\"name\":\"b\",\"up\":{}}]" },
    });
    defer server.stop();
    const one = try server.run(&shop.root, &.{ "items", "list", "--max-size=1" }, &.{});
    defer one.deinit();
    try testing.expectEqualStrings("(there are more: --all fetches every page)\n", one.err);
    const all = try server.run(&shop.root, &.{
        "items", "list", "--all", "--max-size=1", "-ojsonl",
    }, &.{});
    defer all.deinit();
    try all.expect(0, "{\"id\":1}\n{\"id\":2}\n", "");
    try server.expect(1, "GET /items?max_size=1", "", &.{});
    try server.expect(2, "GET /items?max_size=1&page_token=b", "", &.{});
    // A credential and a parameter are both in the one header of cookies.
    const links = try server.run(&shop.root, &.{
        "completion-api", "list", "--all", "--theme=dark",
    }, &.{.{ "SHOP_VISIT", "v" }});
    defer links.deinit();
    try links.expect(0, "NAME  URL\na     u\nb     \n", "");
    try server.expect(4, "GET /links?p=2", "", &.{
        .{ .name = "cookie", .value = "visit=v; theme=dark" },
    });
}

test "many pages, of which two at a time are in memory" {
    const pages = 40;
    var server: Server = undefined;
    var answers: [2 * pages]Server.Answer = undefined;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var want: std.ArrayList(u8) = .empty;
    const filler = try arena.alloc(u8, 100_000);
    @memset(filler, 'x');
    for (0..pages) |i| {
        answers[i] = .{ .body = try std.fmt.allocPrint(
            arena,
            "{{\"items\":[{{\"id\":{d}}}],\"next_page_token\":\"{s}\",\"x\":\"{s}\"}}",
            .{ i, if (i + 1 < pages) try std.fmt.allocPrint(arena, "t{d}", .{i}) else "", filler },
        ) };
        answers[pages + i] = .{
            .body = try std.fmt.allocPrint(arena, "[{{\"id\":{d}}}]", .{i}),
            .header = if (i + 1 < pages) .{
                .name = "link",
                .value = try std.fmt.allocPrint(arena, "</links?p={d}>; rel=\"next\"", .{i}),
            } else null,
        };
        try want.print(arena, "{{\"id\":{d}}}\n", .{i});
    }
    try server.start(&answers);
    defer server.stop();
    for ([_][2][]const u8{ .{ "items", "list" }, .{ "completion-api", "list" } }) |command| {
        const result = try server.run(&shop.root, &(command ++ .{ "--all", "-ojsonl" }), &.{});
        defer result.deinit();
        try result.expect(0, want.items, "");
    }
    try server.expect(pages - 1, "GET /items?page_token=t38", "", &.{});
    try server.expect(2 * pages - 1, "GET /links?p=38", "", &.{});
}

test "events are shown one a line" {
    var server: Server = undefined;
    try server.start(&.{.{
        .type = "text/event-stream",
        .body = "data: {\"n\":\ndata: 1}\n\nevent: x\ndata: plain\n\ndata: [DONE]\n\ndata: 3\n\n",
    }});
    defer server.stop();
    const result = try server.run(&shop.root, &.{ "watch", "watch", "-ojson" }, &.{});
    defer result.deinit();
    try result.expect(0, "{\"n\":1}\n\"plain\"\n", "");
}

test "what goes wrong is said" {
    var server: Server = undefined;
    try server.start(&.{
        .{ .status = .unauthorized, .body = "{\"message\":\"who are you?\"}" },
        .{ .status = .no_content },
    });
    defer server.stop();
    const refused = try server.run(&shop.root, &.{ "items", "items", "7" }, &.{});
    defer refused.deinit();
    try testing.expectEqual(1, refused.status);
    try testing.expect(std.mem.endsWith(u8, refused.err, "who are you? (set SHOP_TOKEN or " ++
        "SHOP_USER or SHOP_TENANT)\n"));
    // `security: []`: the token is not for this one.
    const gone = try server.run(&shop.root, &.{ "items", "items-740ce7a7", "a/b" }, &.{
        .{ "SHOP_TOKEN", "secret" },
    });
    defer gone.deinit();
    try testing.expectEqual(0, gone.status);
    try server.expect(1, "DELETE /items/a%2Fb", "", &.{});
    try testing.expectEqual(null, Server.header(server.seen.items[1].head, "authorization"));
    for ([_][]const []const u8{
        &.{ "items", "items", "x" },
        &.{ "items", "items-740ce7a7", ".." },
        &.{ "items", "list", "--max-size=1.5" },
        &.{ "items", "create", "--name=x", "--parts={" },
        &.{ "items", "create", "--name=x", "--attributes=x" },
        &.{ "items", "create", "--body={" },
    }) |args| {
        const result = try server.run(&shop.root, args, &.{});
        defer result.deinit();
        try testing.expectEqual(2, result.status);
    }
    try testing.expectEqual(2, server.seen.items.len);
}

test "the server is the document's, or another" {
    const app: cli.App = .{ .root = &shop.root };
    const help = try cli.testing.run(app, &.{ "items", "items", "--help" }, .{});
    defer help.deinit();
    try testing.expect(std.mem.find(u8, help.out, "Credentials: SHOP_TOKEN, or SHOP_USER and " ++
        "SHOP_PASSWORD and SHOP_TENANT in the environment.") != null);
    // Nothing of the document's is a control character here.
    try testing.expectEqual(null, std.mem.findScalar(u8, help.out, 0x1b));
    const plain = try cli.testing.run(app, &.{ "items", "items", "7" }, .{ .env = &.{
        .{ "SHOP_SERVER", "http://shop.example" }, .{ "SHOP_TOKEN", "secret" },
    } });
    defer plain.deinit();
    try testing.expectEqual(1, plain.status);
    try testing.expect(std.mem.find(u8, plain.err, "not sent over plain http") != null);
}
