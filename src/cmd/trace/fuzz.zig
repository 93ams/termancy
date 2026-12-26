//! Coverage-guided fuzz tests of what `termancy trace` reads: OTLP in JSON and in protobuf,
//! from files and from the programs it runs. Their own test root, as this needs nothing but
//! `std`: `zig build fuzz --fuzz` explores them from the seeds below, and `zig build unit` and
//! a plain `zig build fuzz` replay them.

const std = @import("std");
const testing = std.testing;
const Store = @import("Store.zig");
const Tree = @import("Tree.zig");

/// Any file is read, whatever of it can be: its spans are in the tree once each, a parent
/// before what is under it; the text of it is safe to print; and what is written of it is
/// read again as the same.
fn checkStore(store: *const Store) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree: Tree = try .init(arena, store);
    try testing.expectEqual(store.spans.items.len, tree.rows.len);
    const seen = try arena.alloc(bool, tree.rows.len);
    @memset(seen, false);
    for (tree.rows, 0..) |row, i| {
        try testing.expect(!seen[row.span]);
        seen[row.span] = true;
        try testing.expect(row.self <= store.spans.items[row.span].duration());
        if (row.parent) |parent| {
            try testing.expect(parent < i and tree.rows[parent].depth + 1 == row.depth);
        } else try testing.expectEqual(0, row.depth);
    }
    var text: std.Io.Writer.Allocating = .init(arena);
    try tree.write(store, &text.writer);
    var codepoints = (try std.unicode.Utf8View.init(text.written())).iterator();
    while (codepoints.nextCodepoint()) |c| switch (c) {
        '\n' => {},
        0...9, 11...0x1f, 0x7f...0x9f, 0x202a...0x202e => return error.Unprintable,
        else => {},
    };

    text.clearRetainingCapacity();
    try store.writeDocument(arena, &text.writer, .{ .escape_unicode = true });
    for (text.written()) |byte| try testing.expect(byte >= 0x20 and byte < 0x7f);
    var again: Store = .init();
    defer again.deinit();
    try testing.expectEqual(0, again.addFile(text.written()));
    try testing.expectEqual(store.spans.items.len, again.spans.items.len);
    var second: std.Io.Writer.Allocating = .init(arena);
    try again.writeDocument(arena, &second.writer, .{ .escape_unicode = true });
    try testing.expectEqualStrings(text.written(), second.written());
}

fn fuzzJson(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const source = buffer[0..smith.slice(&buffer)];
    var store: Store = .init();
    defer store.deinit();
    _ = store.addFile(source);
    try checkStore(&store);
}

test "fuzz: OTLP traces in JSON" {
    try fuzzWith(fuzzJson, &.{
        \\{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":
        ++
            \\{"stringValue":"a"}}]},"scopeSpans":[{"scope":{"name":"l"},"spans":[{"traceId":
        ++
            \\"0af7651916cd43dd8448eb211c80319c","spanId":"b7ad6b7169203331","name":"\u001bx",
        ++
            \\"parentSpanId":"b7ad6b7169203331","startTimeUnixNano":"5","endTimeUnixNano":9e9,
        ++
            \\"status":{"code":2,"message":"\ud83d\ude00\ud800"}}]}]}]}
        ,
        "{\"resourceMetrics\":[]}\n{\"resourceSpans\":[{}]}\n[\n1e999",
    });
}

fn fuzzProtobuf(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const source = buffer[0..smith.slice(&buffer)];
    var store: Store = .init();
    defer store.deinit();
    store.add(.protobuf, source) catch |err| try testing.expectEqual(error.InvalidDocument, err);
    try checkStore(&store);
}

test "fuzz: OTLP traces in protobuf" {
    try fuzzWith(fuzzProtobuf, &.{
        "\x0a\x20\x12\x1e\x12\x1c\x0a\x10" ++ "0123456789abcdef" ++ "\x12\x08" ++ "01234567",
        "\x0a\x49\x12\x47\x12\x45\x0a\x10" ++ "0123456789abcdef" ++ "\x12\x08" ++ "01234567" ++
            "\x22\x08" ++ "01234567" ++ "\x2a\x02\xffn" ++
            "\x4a\x0a\x0a\x01k\x12\x05\x2a\x03\x0a\x01" ++
            "\x00" ++ "\x7a\x04\x12\x00\x18\x02" ++ "\x39\x01\x00\x00\x00\x00\x00\x00\x00",
    });
}

/// `testing.fuzz` with each seed as what `smith.slice` reads: its length, then its bytes.
fn fuzzWith(
    comptime one: fn (void, *testing.Smith) anyerror!void,
    comptime seeds: []const []const u8,
) !void {
    const corpus = comptime corpus: {
        var framed: [seeds.len][]const u8 = undefined;
        for (seeds, &framed) |seed, *to| {
            to.* = std.mem.toBytes(std.mem.nativeToLittle(u32, seed.len)) ++ seed;
        }
        const done = framed;
        break :corpus done;
    };
    try testing.fuzz({}, one, .{ .corpus = &corpus });
}
