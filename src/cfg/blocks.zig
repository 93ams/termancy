//! Builds a table from named, labelled entries, as KDL nodes and HCL blocks are read:
//! `server "a" { ... }` is the table at `server.a`, and an entry given more than once at
//! one path becomes an array of its values, in order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const Span = @import("span.zig").Span;

/// One node, block, attribute, or property.
pub const Entry = struct {
    /// The name, then the labels.
    path: []const []const u8,
    value: Value,
    /// Where it starts in the source, for errors.
    offset: usize,
    /// Whether giving it more than once makes an array; otherwise a second one is
    /// `error.Duplicate`.
    repeatable: bool = true,
    /// The spans of the entry and all it holds, when they are gathered: from the first to
    /// before the second, indices into their list.
    spans: [2]usize = .{ 0, 0 },
};

/// What `build` can fail with, besides memory: an entry that is a value where another
/// needs a table (or the other way round), or a repeated entry that may not repeat.
pub const Error = error{ Conflict, Duplicate } || Allocator.Error;

/// The table `entries` make. On `error.Conflict` or `error.Duplicate`, `failed` is the
/// index of the entry at fault.
pub fn build(arena: Allocator, entries: []const Entry, failed: *usize) Error!Value {
    var counts: std.StringHashMapUnmanaged(usize) = .empty;
    const keys = try arena.alloc([]const u8, entries.len);
    for (entries, keys) |entry, *key| {
        key.* = try pathKey(arena, entry.path);
        const gop = try counts.getOrPut(arena, key.*);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    var root: Value = .empty_table;
    for (entries, keys, 0..) |entry, key, i| {
        failed.* = i;
        const repeated = counts.get(key).? > 1;
        var at = &root;
        for (entry.path[0 .. entry.path.len - 1]) |segment| {
            const gop = try at.table.getOrPut(arena, segment);
            if (!gop.found_existing) gop.value_ptr.* = .empty_table;
            if (gop.value_ptr.* != .table) return error.Conflict;
            at = gop.value_ptr;
        }
        const gop = try at.table.getOrPut(arena, entry.path[entry.path.len - 1]);
        if (!entry.repeatable) {
            if (gop.found_existing) return error.Duplicate;
            gop.value_ptr.* = entry.value;
        } else if (repeated) {
            if (!gop.found_existing) gop.value_ptr.* = .{ .array = .empty };
            if (gop.value_ptr.* != .array) return error.Conflict;
            try gop.value_ptr.array.append(arena, entry.value);
        } else if (!gop.found_existing) {
            gop.value_ptr.* = entry.value;
        } else if (gop.value_ptr.* == .table and entry.value == .table) {
            // A labelled entry (`a "x" {}`) came first and made the table.
            try gop.value_ptr.merge(arena, entry.value);
        } else return error.Conflict;
    }
    return root;
}

/// Adds to the paths of `spans` the index of each entry `build` makes an element of an array,
/// since its name was given more than once. `depth` is how deep the table of `entries` is.
pub fn index(
    arena: Allocator,
    entries: []const Entry,
    spans: []Span,
    depth: usize,
) Allocator.Error!void {
    const Count = struct { total: usize = 0, seen: usize = 0 };
    var counts: std.StringHashMapUnmanaged(Count) = .empty;
    for (entries) |entry| {
        const gop = try counts.getOrPutValue(arena, try pathKey(arena, entry.path), .{});
        gop.value_ptr.total += 1;
    }
    for (entries) |entry| {
        const count = counts.getPtr(try pathKey(arena, entry.path)).?;
        if (count.total < 2) continue;
        const number = try std.fmt.allocPrint(arena, "{d}", .{count.seen});
        count.seen += 1;
        const at = depth + entry.path.len;
        for (spans[entry.spans[0]..entry.spans[1]]) |*span| span.path = try std.mem.concat(
            arena,
            []const u8,
            &.{ span.path[0..at], &.{number}, span.path[at..] },
        );
    }
}

/// `segments` as one unambiguous key: each one's length, then its bytes.
fn pathKey(arena: Allocator, segments: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (segments) |segment| {
        try out.appendSlice(arena, std.mem.asBytes(&@as(u32, @intCast(segment.len))));
        try out.appendSlice(arena, segment);
    }
    return out.items;
}

const testing = std.testing;

test build {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failed: usize = 0;
    const tree = try build(a, &.{
        .{ .path = &.{"name"}, .value = .{ .string = "x" }, .offset = 0 },
        .{ .path = &.{ "server", "a" }, .value = .empty_table, .offset = 0 },
        .{ .path = &.{"include"}, .value = .{ .int = 1 }, .offset = 0 },
        .{ .path = &.{ "server", "b" }, .value = .empty_table, .offset = 0 },
        .{ .path = &.{"include"}, .value = .{ .int = 2 }, .offset = 0 },
    }, &failed);
    try testing.expectEqualStrings("x", tree.lookup("name").?.string);
    try testing.expectEqual(2, tree.lookup("server").?.table.count());
    try testing.expectEqual(2, tree.lookup("include.1").?.int);

    try testing.expectError(error.Conflict, build(a, &.{
        .{ .path = &.{"a"}, .value = .{ .int = 1 }, .offset = 0 },
        .{ .path = &.{ "a", "b" }, .value = .empty_table, .offset = 0 },
    }, &failed));
    try testing.expectEqual(1, failed);
    try testing.expectError(error.Duplicate, build(a, &.{
        .{ .path = &.{"a"}, .value = .{ .int = 1 }, .offset = 0, .repeatable = false },
        .{ .path = &.{"a"}, .value = .{ .int = 2 }, .offset = 0, .repeatable = false },
    }, &failed));
    try testing.expectEqual(1, failed);
}
