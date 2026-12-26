//! Names made from an API's: commands and flags in kebab-case, types in PascalCase. What comes
//! out has only ASCII letters, digits, and `-`, whatever went in, and `Names` keeps any two
//! apart. A name depends on the thing it is for, not on how many came before, so that a new
//! operation does not rename the old ones.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Longer names are cut, with a hash of the whole at the end: a tool's name for a language
/// model, made of a group's, a command's, and the program's, has at most 128 characters.
pub const max_len = 56;

/// `petId`, `pet_id`, and `Pet ID` as `pet-id`. Empty when there is nothing to keep, and it
/// starts with a letter or a digit.
pub fn kebab(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c)) {
            if (out.items.len > 0 and out.getLast() != '-') try out.append(arena, '-');
            continue;
        }
        if (std.ascii.isUpper(c) and out.items.len > 0 and out.getLast() != '-') {
            const before = text[i - 1];
            const next_lower = i + 1 < text.len and std.ascii.isLower(text[i + 1]);
            if (std.ascii.isLower(before) or std.ascii.isDigit(before) or
                (std.ascii.isUpper(before) and next_lower)) try out.append(arena, '-');
        }
        try out.append(arena, std.ascii.toLower(c));
    }
    return std.mem.trimEnd(u8, out.items, "-");
}

/// `pet_id` as `PetId`. Empty when there is nothing to keep; never starts with a digit.
pub fn pascal(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var up = true;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            up = true;
            continue;
        }
        if (out.items.len == 0 and std.ascii.isDigit(c)) try out.append(arena, 'T');
        try out.append(arena, if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
    return out.items;
}

/// `shop-admin` as `SHOP_ADMIN`.
pub fn screaming(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try std.ascii.allocUpperString(arena, try kebab(arena, text));
    std.mem.replaceScalar(u8, out, '-', '_');
    return out;
}

/// The names of one scope that are taken, whatever their case.
pub const Names = struct {
    taken: std.StringHashMapUnmanaged(void) = .empty,

    pub fn reserve(n: *Names, arena: Allocator, names: []const []const u8) Allocator.Error!void {
        for (names) |name| try n.taken.put(arena, name, {});
    }

    /// The first of `candidates` that is neither empty nor taken; else the last with a hash
    /// of `identity`, which is what the name is for and nothing else has.
    pub fn pick(
        n: *Names,
        arena: Allocator,
        candidates: []const []const u8,
        separator: []const u8,
        identity: []const u8,
    ) Allocator.Error![]const u8 {
        for (candidates) |candidate| {
            if (candidate.len == 0 or candidate.len > max_len) continue;
            if (try n.take(arena, candidate)) return candidate;
        }
        const base = candidates[candidates.len - 1];
        var seed: u32 = 0;
        while (true) : (seed += 1) {
            const name = try std.fmt.allocPrint(arena, "{s}{s}{x:0>8}", .{
                if (base.len == 0)
                    (if (separator.len == 0) "T" else "x")
                else
                    std.mem.trimEnd(u8, base[0..@min(base.len, max_len - 9)], "-"),
                separator,
                std.hash.XxHash32.hash(seed, identity),
            });
            if (try n.take(arena, name)) return name;
        }
    }

    fn take(n: *Names, arena: Allocator, name: []const u8) Allocator.Error!bool {
        const entry = try n.taken.getOrPut(arena, try std.ascii.allocLowerString(arena, name));
        return !entry.found_existing;
    }
};

const testing = std.testing;

test kebab {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][2][]const u8{
        .{ "petId", "pet-id" },
        .{ "pet_id", "pet-id" },
        .{ "HTTPServer", "http-server" },
        .{ "sha256Sum", "sha256-sum" },
        .{ "repos/list-for-org", "repos-list-for-org" },
        .{ "  --X  ", "x" },
        .{ "gr\u{f6}\u{df}e", "gr-e" },
        .{ "\"; evil(); \"", "evil" },
        .{ "\u{4f60}", "" },
        .{ "", "" },
    }) |case| try testing.expectEqualStrings(case[1], try kebab(arena, case[0]));
    try testing.expectEqualStrings("SimpleUser", try pascal(arena, "simple-user"));
    try testing.expectEqualStrings("T2faURL", try pascal(arena, "2fa URL"));
    try testing.expectEqualStrings("SHOP_ADMIN", try screaming(arena, "shop-admin"));
}

test Names {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var names: Names = .{};
    try names.reserve(arena, &.{"help"});
    const first = try names.pick(arena, &.{ "help", "query-help" }, "-", "a");
    try testing.expectEqualStrings("query-help", first);
    const second = try names.pick(arena, &.{ "help", "query-help" }, "-", "b");
    try testing.expect(std.mem.startsWith(u8, second, "query-help-"));
    // By case only is the same name: files and variables may not tell them apart.
    try testing.expectEqualStrings("Pet", try names.pick(arena, &.{"Pet"}, "", "c"));
    try testing.expect(!std.mem.eql(u8, "PET", try names.pick(arena, &.{"PET"}, "", "d")));
    const long = try names.pick(arena, &.{&@as([300]u8, @splat('x'))}, "-", "e");
    try testing.expectEqual(max_len, long.len);
    try testing.expect((try names.pick(arena, &.{""}, "-", "f")).len > 0);
}
