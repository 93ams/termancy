//! Three-way merges of configuration: a user's file (`ours`) brought up to new shipped
//! defaults (`theirs`) from the defaults it started from (`base`).
//!
//! ```zig
//! const merged = try cfg.merge.three(arena, base, ours, theirs);
//! for (merged.conflicts) |c| std.log.warn("{s}: changed on both sides", .{c.key});
//! // Or, keeping the comments of the user's file:
//! const text = try cfg.merge.threeText(arena, .toml, ours_source, base, theirs);
//! ```
//!
//! The merge works leaf by leaf, as `cfg.diff` does: a leaf only `theirs` changed takes its
//! value (or goes, when `theirs` removed it); a leaf only `ours` changed keeps its value; a
//! leaf both changed is a conflict unless both made it the same. Arrays are leaves, compared
//! whole: two different edits of one list conflict even where they touch different
//! elements. A conflicted leaf keeps `ours`' value.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const Format = @import("format.zig").Format;
const diff = @import("diff.zig").diff;
const edit = @import("edit.zig");

/// A leaf changed on both sides, in different ways. A null value is a leaf that side does
/// not have.
pub const Conflict = struct {
    key: []const u8,
    base: ?Value,
    ours: ?Value,
    theirs: ?Value,
};

/// What `three` produced.
pub const Merged = struct {
    /// `ours` with the changes of `theirs` it did not touch.
    value: Value,
    /// The changes made to `ours`, in order: applied to `ours`' text by `threeText`.
    edits: []const edit.Edit,
    /// The leaves changed on both sides, sorted by key.
    conflicts: []const Conflict,
};

/// `ours` with the changes from `base` to `theirs` that `ours` did not make itself. The
/// trees are not changed; the result is in `arena` and may share values with them.
pub fn three(arena: Allocator, base: Value, ours: Value, theirs: Value) Allocator.Error!Merged {
    const mine = try diff(arena, base, ours);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    for (mine) |change| try touched.put(arena, change.key, {});

    var result = try ours.clone(arena);
    var edits: std.ArrayList(edit.Edit) = .empty;
    var conflicts: std.ArrayList(Conflict) = .empty;
    for (try diff(arena, base, theirs)) |change| {
        if (touched.contains(change.key)) {
            const now = ours.lookup(change.key);
            const same = if (now == null or change.new == null)
                now == null and change.new == null
            else
                now.?.eql(change.new.?);
            if (!same) try conflicts.append(arena, .{
                .key = change.key,
                .base = change.old,
                .ours = now,
                .theirs = change.new,
            });
            continue;
        }
        if (change.new) |new| {
            // `theirs` made a leaf of a table `ours` changed something in.
            if (try changedUnder(mine, change.key)) |key| {
                try conflicts.append(arena, .{
                    .key = key,
                    .base = base.lookup(key),
                    .ours = ours.lookup(key),
                    .theirs = new,
                });
                continue;
            }
            result.put(arena, change.key, new) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // `ours` made a leaf of a table this key is in.
                error.InvalidPath, error.NotATable, error.IndexOutOfRange => {
                    try conflicts.append(arena, .{
                        .key = change.key,
                        .base = change.old,
                        .ours = null,
                        .theirs = new,
                    });
                    continue;
                },
            };
            try edits.append(arena, .{ .set = .{ .key = change.key, .value = new } });
        } else {
            if (!result.remove(change.key)) continue;
            // A table emptied by the removal goes too, unless `theirs` kept it empty.
            var key = change.key;
            while (parentOf(key)) |parent| : (key = parent) {
                const left = result.lookup(parent) orelse break;
                const emptied = left == .table and left.table.count() == 0;
                if (!emptied or theirs.lookup(parent) != null) break;
                _ = result.remove(parent);
            }
            try edits.append(arena, .{ .unset = key });
        }
    }
    std.mem.sort(Conflict, conflicts.items, {}, struct {
        fn lessThan(_: void, a: Conflict, b: Conflict) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lessThan);
    return .{ .value = result, .edits = edits.items, .conflicts = conflicts.items };
}

/// The first key of `changes` below `key`, if any.
fn changedUnder(changes: anytype, key: []const u8) Allocator.Error!?[]const u8 {
    for (changes) |change| {
        const k = change.key;
        if (k.len > key.len and k[key.len] == '.' and std.mem.startsWith(u8, k, key)) return k;
    }
    return null;
}

/// The path above `key`'s last segment, or null for a top-level key.
fn parentOf(key: []const u8) ?[]const u8 {
    var it = @import("path.zig").iterate(key);
    var start: usize = 0;
    var next: usize = 0;
    while (it.next() catch return null) |_| {
        start = next;
        next = it.index;
    }
    if (start == 0) return null;
    return key[0 .. start - 1];
}

/// What `threeText` produced.
pub const MergedText = struct {
    /// The merged document in `ours`' format.
    text: []const u8,
    /// Whether `text` is `ours_source` edited in place, keeping its comments and layout;
    /// false when the format or an edit could not be made so and the tree was written
    /// whole.
    in_place: bool,
    conflicts: []const Conflict,
};

/// `three` applied to the text of `ours`, which is in `format`: each change made in place
/// with `cfg.edit`, so the user's comments survive. Where any change cannot be made in
/// place, the merged tree is written whole instead (`in_place` false).
/// `error.SyntaxError` when `ours_source` does not parse.
pub fn threeText(
    arena: Allocator,
    format: Format,
    ours_source: []const u8,
    base: Value,
    theirs: Value,
) (error{ SyntaxError, Unrepresentable } || Allocator.Error)!MergedText {
    const ours = try format.parse(arena, ours_source, null);
    const merged = try three(arena, base, ours, theirs);
    if (merged.edits.len == 0) {
        return .{ .text = ours_source, .in_place = true, .conflicts = merged.conflicts };
    }
    if (try edit.applyAll(arena, format, ours_source, merged.edits)) |text| {
        return .{ .text = text, .in_place = true, .conflicts = merged.conflicts };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    format.write(&out.writer, merged.value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unrepresentable,
    };
    return .{ .text = out.written(), .in_place = false, .conflicts = merged.conflicts };
}

const testing = std.testing;

test parentOf {
    try testing.expectEqual(null, parentOf("a"));
    try testing.expectEqualStrings("a", parentOf("a.b").?);
    try testing.expectEqualStrings("a.\"x.y\"", parentOf("a.\"x.y\".c").?);
}

test "three keeps the user's edits, takes new defaults, and reports conflicts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Format.toml.parse(a,
        \\port = 80
        \\host = "localhost"
        \\mode = "fast"
        \\tags = ["a"]
        \\[old]
        \\x = 1
        \\
    , null);
    const ours = try Format.toml.parse(a,
        \\port = 8080
        \\host = "localhost"
        \\mode = "safe"
        \\tags = ["a", "mine"]
        \\[old]
        \\x = 1
        \\
    , null);
    const theirs = try Format.toml.parse(a,
        \\port = 80
        \\host = "0.0.0.0"
        \\mode = "safe"
        \\tags = ["a", "new"]
        \\timeout = "5s"
        \\
    , null);
    const merged = try three(a, base, ours, theirs);
    try testing.expectEqual(8080, merged.value.lookup("port").?.int); // ours
    try testing.expectEqualStrings("0.0.0.0", merged.value.lookup("host").?.string); // theirs
    try testing.expectEqualStrings("safe", merged.value.lookup("mode").?.string); // the same
    try testing.expectEqualStrings("5s", merged.value.lookup("timeout").?.string); // added
    try testing.expectEqual(null, merged.value.lookup("old")); // removed, table and all
    try testing.expectEqual(1, merged.conflicts.len);
    try testing.expectEqualStrings("tags", merged.conflicts[0].key);
    try testing.expectEqualStrings("mine", merged.conflicts[0].ours.?.array.items[1].string);
    try testing.expectEqualStrings("mine", merged.value.lookup("tags").?.array.items[1].string);
}

test "three: a new default under a table the user replaced is a conflict" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Format.json.parse(a, "{\"db\": {\"host\": \"h\"}}", null);
    const ours = try Format.json.parse(a, "{\"db\": \"sqlite:x\"}", null);
    const theirs = try Format.json.parse(a, "{\"db\": {\"host\": \"h\", \"port\": 5}}", null);
    const merged = try three(a, base, ours, theirs);
    try testing.expectEqual(1, merged.conflicts.len);
    try testing.expectEqualStrings("db.port", merged.conflicts[0].key);
    try testing.expectEqualStrings("sqlite:x", merged.value.lookup("db").?.string);
}

test "three: a table the new defaults made a value, where the user changed a key in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Format.json.parse(a, "{\"db\": {\"host\": \"h\"}}", null);
    const ours = try Format.json.parse(a, "{\"db\": {\"host\": \"h\", \"user\": \"me\"}}", null);
    const theirs = try Format.json.parse(a, "{\"db\": \"sqlite:x\"}", null);
    const merged = try three(a, base, ours, theirs);
    try testing.expectEqual(1, merged.conflicts.len);
    try testing.expectEqualStrings("db.user", merged.conflicts[0].key);
    try testing.expectEqualStrings("me", merged.value.lookup("db.user").?.string);
}

test "threeText edits the user's file in place, keeping its comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Format.toml.parse(a, "port = 80\nhost = \"localhost\"\n[old]\nx = 1\n", null);
    const theirs = try Format.toml.parse(a, "port = 80\nhost = \"0.0.0.0\"\nlog = true\n", null);
    const ours =
        \\# My settings.
        \\port = 8080 # not 80
        \\host = "localhost"
        \\
        \\[old]
        \\x = 1
        \\
    ;
    const merged = try threeText(a, .toml, ours, base, theirs);
    try testing.expect(merged.in_place);
    try testing.expectEqual(0, merged.conflicts.len);
    try testing.expectEqualStrings(
        \\# My settings.
        \\port = 8080 # not 80
        \\host = "0.0.0.0"
        \\log = true
        \\
    , merged.text);
}

test "threeText writes the tree whole where it cannot edit in place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Format.kdl.parse(a, "a 1\nb 1\n", null);
    const theirs = try Format.kdl.parse(a, "a 1\nb \"x\"\n", null);
    // The type is the old value's.
    const merged = try threeText(a, .kdl, "// mine\na 3\nb (u8)1\n", base, theirs);
    try testing.expect(!merged.in_place);
    try testing.expectEqualStrings("a 3\nb \"x\"\n", merged.text);
}
