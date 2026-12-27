//! The program that `termancy cli init --from test/api/proto` writes for Connect, against a
//! server on the loopback.

const std = @import("std");
const testing = std.testing;
const depot = @import("depot");
const Server = @import("Server.zig");

test "a unary call, in protobuf's JSON" {
    var server: Server = undefined;
    try server.start(&.{
        .{ .body = "{\"name\":\"n\",\"stock\":\"9007199254740993\"}" },
        .{ .body = "{}" },
    });
    defer server.stop();
    const item = try server.run(&depot.root, &.{ "depot", "get-item", "--name=n" }, &.{
        .{ "DEPOT_TOKEN", "secret" },
    });
    defer item.deinit();
    try item.expect(0, "name:  n\nstock: 9007199254740993\n", "");
    try server.expect(0, "POST /depot.v1.DepotService/GetItem", "{\"name\":\"n\"}", &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "connect-protocol-version", .value = "1" },
        .{ .name = "authorization", .value = "Bearer secret" },
    });
    const updated = try server.run(&depot.root, &.{
        "depot",                           "update-item",
        "--item-stock=9007199254740993",   "--item-sold=1",
        "--item-picture=\xff",             "--item-state=FRESH",
        "--item-shelf-life=1.5s",          "--item-weight=3",
        "--item-extra={\"a\":1.0}",        "--item-labels=k=v",
        "--item-parts-by-slot={\"1\":{}}", "--item-price-currency-code=EUR",
        "--item-price-units=2",            "--item-ratio=0.5",
        "--item-help=false",               "--item-past=-1",
        "--item-past=2",                   "--update-mask=stock,shelfLife",
    }, &.{});
    defer updated.deinit();
    try updated.expect(0, "", "");
    try server.expect(1, "POST /depot.v1.DepotService/UpdateItem",
        \\{"item":{"stock":"9007199254740993","sold":"1","picture":"/w==","state":"FRESH",
    ++
        \\"shelfLife":"1.5s","weight":"3","extra":{"a":1.0},"labels":{"k":"v"},
    ++
        \\"partsBySlot":{"1":{}},"price":{"currencyCode":"EUR","units":"2"},"ratio":0.5,
    ++
        \\"help":false,"past":["-1","2"]},"updateMask":"stock,shelfLife"}
    , &.{});
}

test "pages are asked for in the body" {
    var server: Server = undefined;
    try server.start(&.{
        .{ .body = "{\"items\":[{\"name\":\"a\"}],\"nextPageToken\":\"t\"}" },
        // Protobuf leaves an empty list out.
        .{ .body = "{}" },
    });
    defer server.stop();
    const all = try server.run(&depot.root, &.{ "depot", "list-items", "--all", "-ojsonl" }, &.{});
    defer all.deinit();
    try all.expect(0, "{\"name\":\"a\"}\n", "");
    try server.expect(0, "POST /depot.v1.DepotService/ListItems", "{}", &.{});
    try server.expect(1, "POST /depot.v1.DepotService/ListItems", "{\"pageToken\":\"t\"}", &.{});
}

fn message(comptime flags: u8, comptime text: []const u8) []const u8 {
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, text.len, .big);
    const all = [_]u8{flags} ++ size ++ text[0..text.len].*;
    return &all;
}

test "a stream is shown a line for each message, and says how it ended" {
    const type_name = "application/connect+json";
    const one = comptime message(0, "{\"name\":\"a\"}");
    const two = comptime message(0, "{}");
    var server: Server = undefined;
    try server.start(&.{
        .{ .type = type_name, .body = one ++ two ++ comptime message(2, "{\"metadata\":{}}") },
        .{ .type = type_name, .body = one ++ comptime message(
            2,
            "{\"error\":{\"code\":\"unavailable\",\"message\":\"later\\u001b[2J\"}}",
        ) },
        // Cut short, which is not the end that Connect says.
        .{ .type = type_name, .body = one },
        .{ .type = type_name, .body = comptime message(1, "zipped") },
        .{ .type = type_name, .body = "\x00\xff\xff\xff\xff" },
    });
    defer server.stop();
    const wants = [_][2][]const u8{
        .{ "{\"name\":\"a\"}\n{}\n", "" },
        .{
            "{\"name\":\"a\"}\n",
            "/depot.v1.DepotService/WatchItems: unavailable: later [2J",
        },
        .{ "{\"name\":\"a\"}\n", "the answer broke off" },
        .{ "", "the server compressed a message unasked" },
        .{ "", "a message is too large" },
    };
    for (wants) |want| {
        const result = try server.run(&depot.root, &.{
            "depot", "watch-items", "--parent=p", "-ojson",
        }, &.{});
        defer result.deinit();
        try testing.expectEqualStrings(want[0], result.out);
        try testing.expectEqual(@intFromBool(want[1].len > 0), result.status);
        try testing.expect(std.mem.find(u8, result.err, want[1]) != null);
    }
    try server.expect(
        0,
        "POST /depot.v1.DepotService/WatchItems",
        comptime message(0, "{\"parent\":\"p\"}"),
        &.{.{ .name = "content-type", .value = type_name }},
    );
}

test "an error of Connect's" {
    var server: Server = undefined;
    try server.start(&.{.{
        .status = .not_found,
        .body = "{\"code\":\"not_found\",\"message\":\"no such item\"}",
    }});
    defer server.stop();
    const result = try server.run(&depot.root, &.{ "depot", "get-item", "--name=n" }, &.{});
    defer result.deinit();
    try testing.expectEqual(1, result.status);
    try testing.expect(std.mem.endsWith(u8, result.err, "404 Not Found: no such item\n"));
    // `field_behavior`: the server would refuse it.
    const missing = try server.run(&depot.root, &.{ "depot", "get-item" }, &.{});
    defer missing.deinit();
    try testing.expectEqual(2, missing.status);
}

test "the types read and write what the calls do" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const item = try std.json.parseFromSliceLeaky(depot.types.Item, arena,
        \\{"stock":"-5","state":"NEW","inside":{"ratio":"NaN"},"past":["1"],"new":1,
        \\ "labels":{"a":"b"},"madeAt":"2026-01-02T03:04:05Z","weight":null}
    , .{ .ignore_unknown_fields = true });
    try testing.expectEqual(-5, item.stock);
    try testing.expectEqual(0, item.sold);
    try testing.expect(item.state.is(.NEW));
    try testing.expect(std.math.isNan(item.inside.?.ratio.?));
    try testing.expectEqualStrings("b", item.labels.map.get("a").?);
    try testing.expectEqual(null, item.help);

    // Another name of a value, its number, and values that came later, which are kept.
    const State = @TypeOf(item.state);
    for ([_][2][]const u8{
        .{ "\"FRESH\"", "\"NEW\"" }, .{ "-2", "\"error\"" }, .{ "7", "7" },
        .{ "\"OLD\"", "\"OLD\"" },
    }) |case| {
        const state_read = try std.json.parseFromSliceLeaky(State, arena, case[0], .{});
        const back = try std.json.Stringify.valueAlloc(arena, state_read, .{});
        try testing.expectEqualStrings(case[1], back);
    }
    try testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromSliceLeaky(State, arena, "[]", .{}),
    );
}

test "a language model does not choose where the credentials go" {
    var server: Server = undefined;
    try server.start(&.{.{ .body = "{}" }});
    defer server.stop();
    const refused = try server.run(&depot.root, &.{ "depot", "get-item", "--name=n" }, &.{
        .{ "CLI_MCP", "1" }, .{ "DEPOT_TOKEN", "secret" },
    });
    defer refused.deinit();
    try testing.expectEqual(2, refused.status);
    try testing.expectEqual(0, server.seen.items.len);
}
