//! The program that `termancy cli init --from test/api/proto` writes for the services'
//! `google.api.http` rules, against a server on the loopback.

const std = @import("std");
const testing = std.testing;
const depot = @import("depot_rest");
const Server = @import("Server.zig");

test "a stream of messages, and the way it ends" {
    var server: Server = undefined;
    try server.start(&.{
        // As grpc-gateway has it, and as Google's own servers do.
        .{ .body = "{\"result\":{\"name\":\"a\"}}\n" ++
            "{\"error\":{\"code\":8,\"message\":\"en\\u001bough\"}}\n" },
        .{ .body = "[{\"name\":\"a\"}\n,\r\n{\"name\":\"}\"}\n]" },
    });
    defer server.stop();
    const failed = try server.run(&depot.root, &.{
        "depot", "tail-items", "rooms/1", "-ojson",
    }, &.{});
    defer failed.deinit();
    try testing.expectEqualStrings("{\"name\":\"a\"}\n", failed.out);
    try testing.expectEqual(1, failed.status);
    try testing.expect(std.mem.find(u8, failed.err, ":tail: en ough") != null);
    try server.expect(0, "GET /v1/rooms/1/items:tail", "", &.{});
    const listed = try server.run(&depot.root, &.{
        "depot", "tail-items-post", "--parent=x", "-ojson",
    }, &.{});
    defer listed.deinit();
    try listed.expect(0, "{\"name\":\"a\"}\n{\"name\":\"}\"}\n", "");
    try server.expect(1, "POST /v1/items:tail", "{\"parent\":\"x\"}", &.{});
}

test "requests are made by the rules" {
    var server: Server = undefined;
    try server.start(&@as([4]Server.Answer, @splat(.{ .body = "{}" })));
    defer server.stop();
    const cases = [_]struct { []const []const u8, []const u8, []const u8 }{
        .{
            &.{ "get-item", "shelves/a b/items/2" },
            "GET /v1/shelves/a%20b/items/2",
            "",
        },
        .{
            &.{
                "list-items",
                "shelves/1",
                "--page-size=5",
                "--filter-made-after=2026-01-02T03:04:05Z",
                "--states=NEW",
                "--states=error",
            },
            "GET /v1/shelves/1/items?page_size=5" ++
                "&filter.made_after=2026-01-02T03%3A04%3A05Z&states=NEW&states=error",
            "",
        },
        .{
            &.{ "update-item", "shelves/1/items/2", "--stock=5", "--update-mask=stock" },
            "PATCH /v1/shelves/1/items/2?update_mask=stock",
            "{\"stock\":\"5\"}",
        },
        .{
            &.{ "move-item", "shelves/1/items/2", "--to-shelf=shelves/3" },
            "POST /v1/shelves/1/items/2:move",
            "{\"toShelf\":\"shelves/3\"}",
        },
    };
    for (cases, 0..) |case, i| {
        const args = try std.mem.concat(server.arena.allocator(), []const u8, &.{
            &.{"depot"}, case[0],
        });
        const result = try server.run(&depot.root, args, &.{});
        defer result.deinit();
        try testing.expectEqualStrings("", result.err);
        try server.expect(i, case[1], case[2], &.{});
    }
    // Another path than the rule's.
    const outside = try server.run(&depot.root, &.{ "depot", "get-item", "shelves/../x" }, &.{});
    defer outside.deinit();
    try testing.expectEqual(2, outside.status);
}
