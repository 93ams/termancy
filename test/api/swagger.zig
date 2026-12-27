//! The program that `termancy cli init --from test/api/kiosk.yaml` writes, from Swagger 2.0,
//! against a server on the loopback.

const std = @import("std");
const testing = std.testing;
const kiosk = @import("kiosk");
const Server = @import("Server.zig");

test "lists and bodies are sent as Swagger says" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.txt", .data = "page" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "p.txt", testing.allocator);
    defer testing.allocator.free(path);
    var server: Server = undefined;
    try server.start(&.{
        .{ .body = "[{\"name\":\"x\",\"price\":null}]" },
        .{ .status = .created, .body = "{\"name\":\"y\"}" },
        .{ .status = .no_content },
        .{ .type = "application/pdf", .body = "%PDF" },
    });
    defer server.stop();
    const env = [_][2][]const u8{.{ "KIOSK_KEY", "k" }};

    const list = try server.run(&kiosk.root, &.{
        "papers", "list",  "--a=1", "--a=2", "--b=1", "--b=2",    "--c=1",
        "--c=2",  "--d=1", "--d=2", "--e=1", "--e=2", "--size=3",
    }, &env);
    defer list.deinit();
    try list.expect(0, "NAME  PRICE\nx     \n", "");
    try server.expect(
        0,
        "GET /papers?a=1%2C2&b=1%202&c=1%092&d=1%7C2&e=1&e=2&size=3",
        "",
        &.{.{ .name = "x-key", .value = "k" }},
    );

    const added = try server.run(&kiosk.root, &.{
        "papers", "add", "--name=y", "--price=1.5", "-ojson",
    }, &env);
    defer added.deinit();
    try added.expect(0, "{\n  \"name\": \"y\"\n}\n", "");
    try server.expect(1, "POST /papers", "{\"name\":\"y\",\"price\":1.5}", &.{});

    const moved = try server.run(&kiosk.root, &.{
        "papers", "move", "7", "--to=a b", "--tags=1", "--tags=2", "--by=1", "--by=2",
    }, &env);
    defer moved.deinit();
    try moved.expect(0, "", "");
    try server.expect(2, "POST /papers/7", "to=a%20b&tags=1%2C2&by=1&by=2", &.{});

    const file = try std.mem.concat(server.arena.allocator(), u8, &.{ "--page=", path });
    const printed = try server.run(&kiosk.root, &.{
        "papers", "print", "7", file, "--tags=1", "--tags=2",
    }, &env);
    defer printed.deinit();
    try printed.expect(0, "%PDF", "");
    for ([_][]const u8{ "filename=\"p.txt\"", "name=\"tags\"\r\n\r\n1|2\r\n" }) |part|
        try testing.expect(std.mem.find(u8, server.seen.items[3].body, part) != null);

    const missing = try server.run(&kiosk.root, &.{ "papers", "move", "7" }, &env);
    defer missing.deinit();
    try testing.expectEqual(2, missing.status);
}
