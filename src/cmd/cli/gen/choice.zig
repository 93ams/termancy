//! Which operations of a description become commands: those that `include` names, or all, but
//! for those that `exclude` names.
//!
//! A pattern that starts with `/`, or a method and a space before that, is for the path, where
//! `*` is anything within a segment and `**` anything at all. Any other is for the operation's
//! tags or service, its name in the description, or its command (`items list`), with `*` for
//! anything.

const std = @import("std");

/// An operation of the description, written or not.
pub const Entry = struct {
    /// The command, `group` first.
    group: []const u8,
    name: []const u8,
    /// Its name in the description: an `operationId`, or a method's full name.
    id: []const u8 = "",
    /// Its tags, or its service.
    tags: []const []const u8 = &.{},
    method: std.http.Method = .POST,
    path: []const u8 = "",
    summary: []const u8 = "",
    deprecated: bool = false,
    is_chosen: bool = true,
    /// Why no command can be written for it.
    left_out: []const u8 = "",
};

pub const Choice = struct {
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},

    pub fn takes(c: Choice, entry: *const Entry) bool {
        for (c.exclude) |pattern| if (matches(pattern, entry)) return false;
        for (c.include) |pattern| if (matches(pattern, entry)) return true;
        return c.include.len == 0;
    }

    /// The first pattern that no operation of `entries` has a part in.
    pub fn unmatched(c: Choice, entries: []const Entry) ?[]const u8 {
        for ([_][]const []const u8{ c.include, c.exclude }) |list| next: for (list) |pattern| {
            for (entries) |*entry| if (matches(pattern, entry)) continue :next;
            return pattern;
        };
        return null;
    }
};

pub fn matches(pattern: []const u8, entry: *const Entry) bool {
    if (std.mem.findScalar(u8, pattern, '/')) |slash| {
        const method = std.mem.trimEnd(u8, pattern[0..slash], " ");
        // `issues/list` is a name; `GET /issues` has a space, or nothing, before the path.
        if (method.len < slash or slash == 0) {
            if (method.len > 0 and !std.ascii.eqlIgnoreCase(method, @tagName(entry.method)))
                return false;
            const path = pattern[slash..];
            // `/items/**` has `/items` too.
            if (std.mem.endsWith(u8, path, "/**") and
                glob(path[0 .. path.len - 3], entry.path, .path)) return true;
            return glob(path, entry.path, .path);
        }
    }
    for (entry.tags) |tag| if (glob(pattern, tag, .name)) return true;
    if (glob(pattern, entry.group, .name) or glob(pattern, entry.id, .name)) return true;
    const space = std.mem.findScalar(u8, pattern, ' ') orelse return false;
    return glob(pattern[0..space], entry.group, .name) and
        glob(pattern[space + 1 ..], entry.name, .name);
}

/// Longer texts match nothing.
const max_text = 4096;

fn glob(pattern: []const u8, text: []const u8, kind: enum { name, path }) bool {
    if (text.len >= max_text) return false;
    // Which lengths of `text` the pattern so far can be.
    var ends: [max_text]bool = @splat(false);
    ends[0] = true;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] != '*') {
            var end = text.len;
            while (end > 0) : (end -= 1) ends[end] = ends[end - 1] and text[end - 1] == pattern[i];
            ends[0] = false;
            continue;
        }
        const crosses = kind == .name or (i + 1 < pattern.len and pattern[i + 1] == '*');
        while (i + 1 < pattern.len and pattern[i + 1] == '*') i += 1;
        for (text, 1..) |c, end|
            ends[end] = ends[end] or (ends[end - 1] and (crosses or c != '/'));
    }
    return ends[text.len];
}

const testing = std.testing;

test matches {
    const entry: Entry = .{
        .group = "items",
        .name = "list-all",
        .id = "store/listItems",
        .tags = &.{ "Items of a shop", "beta" },
        .method = .GET,
        .path = "/v1/shops/{shop}/items",
    };
    for ([_][]const u8{
        "items",           "*",                   "beta",         "Items*",
        "store/*",         "*Items",              "items list-*", "* list-all",
        "/v1/**",          "/v1/shops/*/items",   "/**/items",    "get /v1/shops/{shop}/items",
        "GET /**",         "/v1/shops/**/items",  "/v1/s*s/*/*",  "/v1/shops/{shop}/items/**",
        "store/listItems", "/v1/shops/{*}/items",
    }) |pattern| if (!matches(pattern, &entry)) {
        std.debug.print("{s} does not match\n", .{pattern});
        return error.TestUnexpectedResult;
    };
    for ([_][]const u8{
        "", "item", "list-all", "ITEMS", "/v1/*", "/v1/shops/*", "POST /**", "items get", "store/",
    }) |pattern| if (matches(pattern, &entry)) {
        std.debug.print("{s} matches\n", .{pattern});
        return error.TestUnexpectedResult;
    };
}

test Choice {
    const entries = [_]Entry{
        .{ .group = "a", .name = "x", .path = "/a" }, .{ .group = "b", .name = "x", .path = "/b" },
    };
    const some: Choice = .{ .include = &.{ "a", "b*" }, .exclude = &.{"/a"} };
    try testing.expect(!some.takes(&entries[0]) and some.takes(&entries[1]));
    try testing.expectEqual(null, some.unmatched(&entries));
    const all: Choice = .{ .exclude = &.{"c"} };
    try testing.expect(all.takes(&entries[0]));
    try testing.expectEqualStrings("c", all.unmatched(&entries).?);
}
