//! Queries over a tree: dotted paths with wildcards, recursive descent, and filters.
//!
//! ```zig
//! for (try cfg.query.run(arena, tree, ".servers[?(@.port > 1024)].host", &diag)) |m| {
//!     std.debug.print("{s} = {f}\n", .{ m.path, m.value });
//! }
//! ```
//!
//! A dotted path (`servers.0.host`, `a."b.c"`) is a query. The language, step by step from
//! the root; a query with no steps (`""` or `.`) matches the root:
//!
//! | step | matches |
//! |---|---|
//! | `.name` (`name` first) | the value at `name`; a number indexes an array (`servers.0.host`) |
//! | `."a.b"` | a key holding dots, spaces, or brackets; `\"` and `\\` escape |
//! | `[n]` | an array's element `n`, from 0; a negative `n` counts from the end |
//! | `.*`, `[*]` | every value of a table or element of an array, in order |
//! | `..name` | `name` in the node or at any depth below it |
//! | `..*` | everything below the node: each node's values, a level at a time per node |
//! | `[?(@.key op literal)]` | a table's values or an array's elements where the comparison holds |
//! | `[?(@.key)]` | those that have `key` |
//!
//! In a filter, `@` is the element, followed by `.name` and `[n]` steps; `op` is `==`, `!=`,
//! `<`, `<=`, `>`, or `>=`; a literal is a number, a double-quoted string, `true`, `false`,
//! or `null`. Numbers compare by value (`1 == 1.0`), strings by bytes; a comparison of a
//! number with a string is false, except `!=`, which is true. Spaces are allowed around
//! the parts of a filter. A step that finds nothing (a missing key, an index past the end, a
//! name on a string) drops that match; only malformed queries are errors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const Diagnostic = @import("Diagnostic.zig");
const path = @import("path.zig");

/// One value a query matched, and its dotted path from the root (`servers.0.host`).
pub const Match = struct { path: []const u8, value: Value };

/// What `run` and `parse` can fail with: `SyntaxError` names the column in `diag`.
pub const Error = error{SyntaxError} || Allocator.Error;

/// A comparison in a filter.
pub const Op = enum { exists, eq, ne, lt, le, gt, ge };

/// One step of a parsed query.
pub const Step = union(enum) {
    key: []const u8,
    index: i64,
    all,
    /// `..`: the node and everything below it, before the step that follows.
    descend,
    filter: Filter,

    pub const Filter = struct {
        /// The steps after `@`: keys and indexes only.
        operand: []const Step,
        op: Op,
        literal: Value,
    };
};

/// The values in `tree` that `query` matches, in document order. Paths and the slice live
/// in `arena`; values point into `tree`.
pub fn run(
    arena: Allocator,
    tree: Value,
    query: []const u8,
    diag: ?*Diagnostic,
) Error![]const Match {
    const steps = try parse(arena, query, diag);
    return eval(arena, tree, steps);
}

/// The matches of parsed `steps`.
pub fn eval(arena: Allocator, tree: Value, steps: []const Step) Allocator.Error![]const Match {
    var current: std.ArrayList(Match) = .empty;
    try current.append(arena, .{ .path = "", .value = tree });
    for (steps) |step| {
        var next: std.ArrayList(Match) = .empty;
        for (current.items) |m| try apply(arena, step, m, &next);
        current = next;
    }
    return current.items;
}

fn apply(arena: Allocator, step: Step, m: Match, out: *std.ArrayList(Match)) Allocator.Error!void {
    switch (step) {
        .key => |name| switch (m.value) {
            .table => |t| if (t.get(name)) |v| try out.append(arena, .{
                .path = try path.join(arena, m.path, name),
                .value = v,
            }),
            .array => |a| {
                const index = std.fmt.parseUnsigned(usize, name, 10) catch return;
                if (index < a.items.len) try out.append(arena, try element(arena, m, index));
            },
            else => {},
        },
        .index => |n| if (m.value == .array) {
            const len: i64 = @intCast(m.value.array.items.len);
            const i = if (n < 0) len + n else n;
            if (i >= 0 and i < len) try out.append(arena, try element(arena, m, @intCast(i)));
        },
        .all => try children(arena, m, out, null),
        .descend => try descend(arena, m, out),
        .filter => |f| try children(arena, m, out, f),
    }
}

fn element(arena: Allocator, m: Match, index: usize) Allocator.Error!Match {
    const key = try std.fmt.allocPrint(arena, "{d}", .{index});
    return .{ .path = try path.join(arena, m.path, key), .value = m.value.array.items[index] };
}

/// Every child of `m`, or those `filter` keeps.
fn children(
    arena: Allocator,
    m: Match,
    out: *std.ArrayList(Match),
    filter: ?Step.Filter,
) Allocator.Error!void {
    switch (m.value) {
        .table => |t| {
            var it = t.iterator();
            while (it.next()) |entry| {
                if (filter) |f| if (!holds(f, entry.value_ptr.*)) continue;
                try out.append(arena, .{
                    .path = try path.join(arena, m.path, entry.key_ptr.*),
                    .value = entry.value_ptr.*,
                });
            }
        },
        .array => |a| for (a.items, 0..) |v, i| {
            if (filter) |f| if (!holds(f, v)) continue;
            try out.append(arena, try element(arena, m, i));
        },
        else => {},
    }
}

fn descend(arena: Allocator, m: Match, out: *std.ArrayList(Match)) Allocator.Error!void {
    try out.append(arena, m);
    var kids: std.ArrayList(Match) = .empty;
    try children(arena, m, &kids, null);
    for (kids.items) |kid| try descend(arena, kid, out);
}

fn holds(f: Step.Filter, v: Value) bool {
    var current = v;
    for (f.operand) |step| {
        current = switch (step) {
            .key => |name| switch (current) {
                .table => |t| t.get(name) orelse return false,
                .array => |a| blk: {
                    const i = std.fmt.parseUnsigned(usize, name, 10) catch return false;
                    break :blk if (i < a.items.len) a.items[i] else return false;
                },
                else => return false,
            },
            .index => |n| switch (current) {
                .array => |a| blk: {
                    const len: i64 = @intCast(a.items.len);
                    const i = if (n < 0) len + n else n;
                    break :blk if (i >= 0 and i < len) a.items[@intCast(i)] else return false;
                },
                else => return false,
            },
            else => unreachable, // `parse` allows only keys and indexes after `@`.
        };
    }
    if (f.op == .exists) return true;
    const order = compare(current, f.literal) orelse return f.op == .ne;
    return switch (f.op) {
        .exists => unreachable,
        .eq => order == .eq,
        .ne => order != .eq,
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
    };
}

/// How `a` orders against `b`; null when they cannot be compared. Only `.eq` is meaningful
/// for values other than numbers and strings.
fn compare(a: Value, b: Value) ?std.math.Order {
    const x = number(a);
    const y = number(b);
    if (x != null and y != null) return std.math.order(x.?, y.?);
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    if (std.meta.activeTag(a) == std.meta.activeTag(b)) return if (a.eql(b)) .eq else .lt;
    return null;
}

fn number(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// `query` as steps, in `arena`.
pub fn parse(arena: Allocator, query: []const u8, diag: ?*Diagnostic) Error![]const Step {
    var p: Parser = .{ .arena = arena, .text = query, .diag = diag };
    var steps: std.ArrayList(Step) = .empty;
    if (p.text.len > 0 and p.text[0] != '.' and p.text[0] != '[') {
        try steps.append(arena, .{ .key = try p.name() });
    }
    if (std.mem.eql(u8, p.text, ".")) return &.{};
    while (p.i < p.text.len) try p.step(&steps, false);
    return steps.items;
}

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    i: usize = 0,
    diag: ?*Diagnostic,

    fn fail(p: *Parser, message: []const u8) error{SyntaxError} {
        Diagnostic.report(p.diag, p.text, p.i, message);
        return error.SyntaxError;
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.i < p.text.len) p.text[p.i] else null;
    }

    fn eat(p: *Parser, s: []const u8) bool {
        if (!std.mem.startsWith(u8, p.text[p.i..], s)) return false;
        p.i += s.len;
        return true;
    }

    fn spaces(p: *Parser) void {
        while (p.peek()) |c| if (c == ' ' or c == '\t') {
            p.i += 1;
        } else break;
    }

    /// One step; in a filter's operand, only keys and indexes.
    fn step(p: *Parser, steps: *std.ArrayList(Step), operand: bool) Error!void {
        const a = p.arena;
        if (p.eat("..")) {
            if (operand) return p.fail("no recursive descent after @");
            try steps.append(a, .descend);
            if (p.peek() == '[') return; // `..[0]`, `..[?(...)]`
            if (p.eat("*")) return steps.append(a, .all);
            return steps.append(a, .{ .key = try p.name() });
        }
        if (p.eat(".")) {
            if (p.peek() == '*') {
                if (operand) return p.fail("no wildcard after @");
                p.i += 1;
                return steps.append(a, .all);
            }
            return steps.append(a, .{ .key = try p.name() });
        }
        if (p.eat("[")) {
            p.spaces();
            if (p.peek() == '*') {
                if (operand) return p.fail("no wildcard after @");
                p.i += 1;
                try p.close();
                return steps.append(a, .all);
            }
            if (std.mem.startsWith(u8, p.text[p.i..], "?(")) {
                if (operand) return p.fail("no filter after @");
                p.i += 2;
                try steps.append(a, .{ .filter = try p.filter() });
                return p.close();
            }
            if (p.peek() == '"') {
                const key = try p.name();
                try p.close();
                return steps.append(a, .{ .key = key });
            }
            const start = p.i;
            if (p.peek() == '-') p.i += 1;
            while (p.peek()) |c| if (std.ascii.isDigit(c)) {
                p.i += 1;
            } else break;
            const index = std.fmt.parseInt(i64, p.text[start..p.i], 10) catch {
                p.i = start;
                return p.fail("expected an index, *, a quoted key, or ?( after [");
            };
            try p.close();
            return steps.append(a, .{ .index = index });
        }
        return p.fail("expected ., .., or [");
    }

    fn close(p: *Parser) Error!void {
        p.spaces();
        if (!p.eat("]")) return p.fail("expected ]");
    }

    /// A bare name, up to the next `.`, `[`, `]`, space, or operator; or a quoted one.
    fn name(p: *Parser) Error![]const u8 {
        if (p.peek() == '"') {
            const start = p.i;
            p.i += 1;
            while (p.peek()) |c| : (p.i += 1) {
                if (c == '\\') {
                    p.i += 1;
                    continue;
                }
                if (c == '"') break;
            } else {
                p.i = start;
                return p.fail("unterminated quoted key");
            }
            const text = p.text[start + 1 .. p.i];
            const segment: path.Iterator.Segment = .{ .text = text, .quoted = true };
            p.i += 1;
            return path.unescape(p.arena, segment);
        }
        const start = p.i;
        while (p.peek()) |c| switch (c) {
            '.', '[', ']', ' ', '\t', '"', '=', '!', '<', '>', ')' => break,
            else => p.i += 1,
        };
        if (p.i == start) return p.fail("expected a key");
        return p.text[start..p.i];
    }

    /// After `?(`: `@` steps, an optional comparison, and `)`.
    fn filter(p: *Parser) Error!Step.Filter {
        p.spaces();
        if (!p.eat("@")) return p.fail("expected @");
        var operand: std.ArrayList(Step) = .empty;
        while (p.peek()) |c| {
            if (c != '.' and c != '[') break;
            try p.step(&operand, true);
        }
        p.spaces();
        const ops = [_]struct { []const u8, Op }{
            .{ "==", .eq }, .{ "!=", .ne }, .{ "<=", .le },
            .{ ">=", .ge }, .{ "<", .lt },  .{ ">", .gt },
        };
        var op: Op = .exists;
        for (ops) |o| if (p.eat(o[0])) {
            op = o[1];
            break;
        };
        var value: Value = .null;
        if (op != .exists) {
            p.spaces();
            value = try p.literal();
            p.spaces();
        }
        if (!p.eat(")")) return p.fail("expected ), or ==, !=, <, <=, >, >= and a value");
        return .{ .operand = operand.items, .op = op, .literal = value };
    }

    fn literal(p: *Parser) Error!Value {
        if (p.peek() == '"') return .{ .string = try p.name() };
        const start = p.i;
        while (p.peek()) |c| switch (c) {
            ')', ' ', '\t', ']' => break,
            else => p.i += 1,
        };
        const word = p.text[start..p.i];
        if (std.mem.eql(u8, word, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, word, "false")) return .{ .bool = false };
        if (std.mem.eql(u8, word, "null")) return .null;
        if (std.fmt.parseInt(i64, word, 10)) |n| return .{ .int = n } else |_| {}
        if (word.len > 0 and (std.ascii.isDigit(word[0]) or word[0] == '-')) {
            if (std.fmt.parseFloat(f64, word)) |f| return .{ .float = f } else |_| {}
        }
        p.i = start;
        return p.fail("expected a number, a quoted string, true, false, or null");
    }
};

const testing = std.testing;
const json = @import("json.zig");

const doc =
    \\{"name": "app",
    \\ "servers": [
    \\   {"host": "a", "port": 80, "tls": false},
    \\   {"host": "b", "port": 8443, "tls": true, "tags": ["edge"]},
    \\   {"host": "c", "port": 9000.5}
    \\ ],
    \\ "db": {"primary": {"host": "p"}, "replica": {"host": "r"}},
    \\ "a.b": {"c d": 1}}
;

fn expectPaths(query: []const u8, expected: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree = try json.parse(arena.allocator(), doc, null);
    const matches = try run(arena.allocator(), tree, query, null);
    var got: std.ArrayList([]const u8) = .empty;
    for (matches) |m| try got.append(arena.allocator(), m.path);
    const joined = try std.mem.join(arena.allocator(), " ", got.items);
    const want = try std.mem.join(arena.allocator(), " ", expected);
    try testing.expectEqualStrings(want, joined);
}

test "paths, indexes, and wildcards" {
    try expectPaths("", &.{""});
    try expectPaths(".", &.{""});
    try expectPaths("name", &.{"name"});
    try expectPaths(".servers[1].host", &.{"servers.1.host"});
    try expectPaths("servers.1.host", &.{"servers.1.host"});
    try expectPaths(".servers[-1].host", &.{"servers.2.host"});
    try expectPaths(".servers[*].host", &.{ "servers.0.host", "servers.1.host", "servers.2.host" });
    try expectPaths(".db.*.host", &.{ "db.primary.host", "db.replica.host" });
    try expectPaths(".\"a.b\".\"c d\"", &.{"\"a.b\".c d"});
    try expectPaths(".servers[\"0\"]", &.{"servers.0"});
    try expectPaths(".servers[7].host", &.{});
    try expectPaths(".name.x", &.{});
}

test "recursive descent" {
    try expectPaths("..host", &.{
        "servers.0.host", "servers.1.host", "servers.2.host", "db.primary.host", "db.replica.host",
    });
    const below = &.{ "db.primary", "db.replica", "db.primary.host", "db.replica.host" };
    try expectPaths(".db..*", below);
    try expectPaths("..tags[0]", &.{"servers.1.tags.0"});
}

test "filters" {
    try expectPaths(".servers[?(@.port > 1024)].host", &.{ "servers.1.host", "servers.2.host" });
    try expectPaths(".servers[?( @.port == 80 )]", &.{"servers.0"});
    try expectPaths(".servers[?(@.port >= 9000.5)]", &.{"servers.2"});
    try expectPaths(".servers[?(@.host != \"a\")].host", &.{ "servers.1.host", "servers.2.host" });
    try expectPaths(".servers[?(@.tls == true)].host", &.{"servers.1.host"});
    try expectPaths(".servers[?(@.tags)].host", &.{"servers.1.host"});
    try expectPaths(".servers[?(@.tags[0] == \"edge\")]", &.{"servers.1"});
    try expectPaths(".servers[?(@.host < 1)]", &.{});
    try expectPaths(".db[?(@.host == \"r\")]", &.{"db.replica"});
    try expectPaths("..[?(@.host == \"p\")]", &.{"db.primary"});
}

test "malformed queries name the column" {
    const cases = [_]struct { []const u8, u32, []const u8 }{
        .{ ".servers[", 10, "expected an index, *, a quoted key, or ?( after [" },
        .{ ".servers[1", 11, "expected ]" },
        .{ ".a..", 5, "expected a key" },
        .{ ".a b", 3, "expected ., .., or [" },
        .{ ".\"open", 2, "unterminated quoted key" },
        .{ ".s[?(port == 1)]", 6, "expected @" },
        .{ ".s[?(@.port == x)]", 16, "expected a number, a quoted string, true, false, or null" },
        .{ ".s[?(@.port ~ 1)]", 13, "expected ), or ==, !=, <, <=, >, >= and a value" },
        .{ ".s[?(@.*)]", 8, "no wildcard after @" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.SyntaxError, parse(arena.allocator(), case[0], &diag));
        testing.expectEqualStrings(case[2], diag.message) catch |err| {
            std.debug.print("query: {s}\n", .{case[0]});
            return err;
        };
        try testing.expectEqual(1, diag.line);
        try testing.expectEqual(case[1], diag.column);
    }
}
