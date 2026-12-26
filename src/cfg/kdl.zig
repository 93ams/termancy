//! KDL 2.0 <-> `Value`.
//!
//! Reading follows the KDL 2.0.0 specification (https://kdl.dev): identifier, quoted, raw,
//! and multi-line strings; decimal, hex, octal, and binary numbers; `#true`, `#false`,
//! `#null`, `#inf`, `#-inf`, `#nan`; `//`, nested `/* */`, and `/-` comments; `\` line
//! continuations. Type annotations (`(u8)1`) are read and dropped. A document is a table,
//! with one key per node name:
//!
//! - a node with neither properties nor children is its arguments: one is that value,
//!   several an array, none `true` (a flag, as `prefer-no-csd` is);
//! - a node with properties or children is a table of both, its properties first. Its
//!   arguments must then be strings, and name nested tables, as HCL's block labels do:
//!   `bind "Ctrl a" { quit }` is `bind."Ctrl a".quit = true`;
//! - a name given more than once in one table is an array of the nodes' values, in order.
//!   A property later on a node replaces an earlier one of the same name, as the
//!   specification says.
//!
//! Writing: a table's keys as nodes, a table as a children block, a scalar as one argument.
//! An array of scalars is one node with an argument each; any other array is one node per
//! element. So an array needs at least two elements, and an array inside an array must be
//! two or more scalars: anything else would read back differently, and is
//! `error.Unrepresentable`, as are a root that is not a table and strings that are not UTF-8.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const Table = @import("value.zig").Table;
const Array = @import("value.zig").Array;
const writeFloat = @import("value.zig").writeFloat;
const Diagnostic = @import("Diagnostic.zig");
const blocks = @import("blocks.zig");
const bomLength = @import("format.zig").bomLength;

/// What parsing can fail with; the diagnostic says where.
pub const Error = error{SyntaxError} || Allocator.Error;

/// Children blocks nested deeper than this are rejected, which bounds the recursion.
pub const max_depth = 128;

/// Parses one KDL document into a `.table`. All memory comes from `arena`.
pub fn parse(arena: Allocator, source: []const u8, diag: ?*Diagnostic) Error!Value {
    var p: Parser = .{ .arena = arena, .source = source, .diag = diag, .i = bomLength(source) };
    try p.checkCodePoints();
    const entries = try p.nodes(0, &.{});
    return p.build(entries, 0);
}

/// A node, a property, or one of a node's several arguments.
pub const Span = @import("span.zig").Span;

/// Parses `source` and returns where each node and property is, but for a property a later
/// one replaces. Fails as `parse` does.
pub fn spans(arena: Allocator, source: []const u8) Error![]const Span {
    var list: std.ArrayList(Span) = .empty;
    var p: Parser = .{ .arena = arena, .source = source, .diag = null, .i = bomLength(source) };
    p.spans = &list;
    try p.checkCodePoints();
    _ = try p.build(try p.nodes(0, &.{}), 0);
    return list.items;
}

/// An argument or property: where it starts, and its value without its type annotation.
const Place = struct { start: usize, value: usize, end: usize, typed: bool };

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    diag: ?*Diagnostic,
    i: usize,
    spans: ?*std.ArrayList(Span) = null,
    /// Above zero inside a commented-out node or children block, whose nodes need only be
    /// valid KDL, not map to a tree.
    dashed: usize = 0,

    /// Notes `span`, its path being `span.path` below `prefix`.
    fn place(p: *Parser, prefix: []const []const u8, span: Span) Allocator.Error!void {
        const list = p.spans orelse return;
        var full = span;
        full.path = try std.mem.concat(p.arena, []const u8, &.{ prefix, span.path });
        try list.append(p.arena, full);
    }

    /// Forgets the spans after the first `length`, as `mark` gave before a commented-out part.
    fn forget(p: *Parser, length: usize) void {
        if (p.spans) |list| list.shrinkRetainingCapacity(length);
    }

    fn mark(p: *Parser) usize {
        return if (p.spans) |list| list.items.len else 0;
    }

    fn fail(p: *Parser, at: usize, message: []const u8) Error {
        Diagnostic.report(p.diag, p.source, at, message);
        return error.SyntaxError;
    }

    /// Rejects invalid UTF-8 and the code points KDL forbids anywhere in a document.
    fn checkCodePoints(p: *Parser) Error!void {
        var at = p.i;
        while (at < p.source.len) {
            const len = std.unicode.utf8ByteSequenceLength(p.source[at]) catch
                return p.fail(at, "invalid UTF-8");
            if (at + len > p.source.len) return p.fail(at, "invalid UTF-8");
            const cp = std.unicode.utf8Decode(p.source[at..][0..len]) catch
                return p.fail(at, "invalid UTF-8");
            if (disallowed(cp)) return p.fail(at, "a control character must be escaped");
            at += len;
        }
    }

    /// The table `entries` make, `depth` keys below the root.
    fn build(p: *Parser, entries: []const blocks.Entry, depth: usize) Error!Value {
        if (p.spans) |list| try blocks.index(p.arena, entries, list.items, depth);
        var failed: usize = 0;
        return blocks.build(p.arena, entries, &failed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Conflict, error.Duplicate => p.fail(
                entries[failed].offset,
                "this node is a value where an earlier one of its name is a table, or " ++
                    "the other way round",
            ),
        };
    }

    fn peek(p: *Parser, offset: usize) u8 {
        return if (p.i + offset < p.source.len) p.source[p.i + offset] else 0;
    }

    fn startsWith(p: *Parser, text: []const u8) bool {
        return std.mem.startsWith(u8, p.source[p.i..], text);
    }

    /// Past `/* ... */`, which nests.
    fn blockComment(p: *Parser) Error!void {
        const start = p.i;
        p.i += 2;
        var level: usize = 1;
        while (level > 0) {
            if (p.i >= p.source.len) return p.fail(start, "unterminated comment");
            if (p.startsWith("/*")) {
                level += 1;
                p.i += 2;
            } else if (p.startsWith("*/")) {
                level -= 1;
                p.i += 2;
            } else p.i += 1;
        }
    }

    /// Past `//` and the rest of its line, not the line break.
    fn lineComment(p: *Parser) void {
        while (p.i < p.source.len and newlineLen(p.source, p.i) == 0) p.i += 1;
    }

    /// Past white space, block comments, and line continuations: what may separate a
    /// node's entries. Returns whether it moved.
    fn nodeSpace(p: *Parser) Error!bool {
        const start = p.i;
        while (p.i < p.source.len) {
            const space = spaceLen(p.source, p.i);
            if (space > 0) {
                p.i += space;
            } else if (p.startsWith("/*")) {
                try p.blockComment();
            } else if (p.peek(0) == '\\') {
                const at = p.i;
                p.i += 1;
                while (true) {
                    const s = spaceLen(p.source, p.i);
                    if (s > 0) {
                        p.i += s;
                    } else if (p.startsWith("/*")) {
                        try p.blockComment();
                    } else break;
                }
                if (p.startsWith("//")) p.lineComment();
                const nl = newlineLen(p.source, p.i);
                if (nl == 0 and p.i < p.source.len) {
                    return p.fail(at, "expected a line break after '\\'");
                }
                p.i += nl;
            } else break;
        }
        return p.i > start;
    }

    /// Past node space, line breaks, and line comments: what may separate nodes.
    fn lineSpace(p: *Parser) Error!void {
        while (true) {
            _ = try p.nodeSpace();
            const nl = newlineLen(p.source, p.i);
            if (nl > 0) {
                p.i += nl;
            } else if (p.startsWith("//")) {
                p.lineComment();
            } else return;
        }
    }

    /// The nodes up to the end of the document, or of the children block at `depth`.
    /// `prefix` is the key path of the table they are in, for `spans`.
    fn nodes(p: *Parser, depth: usize, prefix: []const []const u8) Error![]const blocks.Entry {
        var list: std.ArrayList(blocks.Entry) = .empty;
        while (true) {
            try p.lineSpace();
            if (p.i >= p.source.len) {
                if (depth > 0) return p.fail(p.i, "expected '}'");
                return list.items;
            }
            if (p.peek(0) == '}') {
                if (depth == 0) return p.fail(p.i, "unexpected '}'");
                p.i += 1;
                return list.items;
            }
            const dashed = p.startsWith("/-");
            if (dashed) {
                p.i += 2;
                try p.lineSpace();
            }
            const before = p.mark();
            p.dashed += @intFromBool(dashed);
            var entry = try p.node(depth, prefix);
            entry.spans = .{ before, p.mark() };
            p.dashed -= @intFromBool(dashed);
            // The terminator: `;`, a line break or comment, or the parent's `}`.
            _ = try p.nodeSpace();
            if (p.peek(0) == ';') {
                p.i += 1;
            } else if (newlineLen(p.source, p.i) > 0 or p.startsWith("//")) {
                // Skipped with the next node's line space.
            } else if (p.i < p.source.len and !(depth > 0 and p.peek(0) == '}')) {
                return p.fail(p.i, "expected ';' or a line break after a node");
            }
            if (dashed) p.forget(before) else try list.append(p.arena, entry);
        }
    }

    fn node(p: *Parser, depth: usize, prefix: []const []const u8) Error!blocks.Entry {
        const start = p.i;
        try p.typeAnnotation();
        _ = try p.nodeSpace();
        const name = try p.string() orelse return p.fail(p.i, "expected a node name");
        // Where the node ends, and where its arguments and properties do.
        var end = p.i;
        var listed_end = p.i;
        var args: std.ArrayList(Value) = .empty;
        var arg_places: std.ArrayList(Place) = .empty;
        var props: std.ArrayList(blocks.Entry) = .empty;
        var prop_places: std.ArrayList(Place) = .empty;
        var inside: ?[2]usize = null;
        var children: ?[]const blocks.Entry = null;
        var had_block = false;
        while (true) {
            const spaced = try p.nodeSpace();
            const dashed = p.startsWith("/-");
            if (dashed) {
                p.i += 2;
                try p.lineSpace();
            }
            if (p.peek(0) == '{') {
                if (depth + 1 > max_depth) return p.fail(p.i, "nesting is too deep");
                p.i += 1;
                const opened = p.i;
                var labels: std.ArrayList([]const u8) = .empty;
                try labels.append(p.arena, name);
                for (args.items) |arg| if (arg == .string) try labels.append(p.arena, arg.string);
                const before = p.mark();
                const inner = try std.mem.concat(p.arena, []const u8, &.{ prefix, labels.items });
                p.dashed += @intFromBool(dashed);
                const block = try p.nodes(depth + 1, inner);
                p.dashed -= @intFromBool(dashed);
                had_block = true;
                end = p.i;
                if (dashed) p.forget(before) else {
                    if (children != null) return p.fail(start, "a node has one children block");
                    children = block;
                    inside = .{ opened, p.i - 1 };
                }
                continue;
            }
            if (!dashed and (p.i >= p.source.len or newlineLen(p.source, p.i) > 0 or
                p.startsWith("//") or p.peek(0) == ';' or p.peek(0) == '}'))
            {
                break;
            }
            if (had_block) return p.fail(p.i, "nothing but a children block may follow one");
            if (!spaced and !dashed) return p.fail(p.i, "expected a space before an argument");
            const at = p.i;
            const typed = p.peek(0) == '(';
            try p.typeAnnotation();
            if (typed) _ = try p.nodeSpace();
            const value_at = p.i;
            const key_or_value = try p.value();
            const before_eq = p.i;
            _ = try p.nodeSpace();
            if (!typed and key_or_value.string and p.peek(0) == '=') {
                p.i += 1;
                _ = try p.nodeSpace();
                const prop_typed = p.peek(0) == '(';
                try p.typeAnnotation();
                _ = try p.nodeSpace();
                const prop_at = p.i;
                const prop = try p.value();
                end = p.i;
                if (!dashed) {
                    try props.append(p.arena, .{
                        .path = try p.arena.dupe([]const u8, &.{key_or_value.value.string}),
                        .value = prop.value,
                        .offset = at,
                    });
                    try prop_places.append(p.arena, .{
                        .start = at,
                        .value = prop_at,
                        .end = p.i,
                        .typed = prop_typed,
                    });
                    listed_end = p.i;
                }
                continue;
            }
            p.i = before_eq;
            end = p.i;
            if (!dashed) {
                try args.append(p.arena, key_or_value.value);
                try arg_places.append(p.arena, .{
                    .start = at,
                    .value = value_at,
                    .end = p.i,
                    .typed = typed,
                });
                listed_end = p.i;
            }
        }
        if (p.dashed > 0) {
            const path = try p.arena.dupe([]const u8, &.{name});
            return .{ .path = path, .value = .null, .offset = start };
        }
        if (props.items.len == 0 and children == null) {
            const v: Value = switch (args.items.len) {
                0 => .{ .bool = true },
                1 => args.items[0],
                else => .{ .array = args },
            };
            const places = arg_places.items;
            const first = if (places.len > 0) places[0].value else listed_end;
            // Arguments with more than spaces between them are not one piece of text.
            const whole = for (places[@min(1, places.len)..], 0..) |to, i| {
                if (to.typed or !allSpace(p.source[places[i].end..to.start])) break false;
            } else true;
            try p.place(prefix, .{
                .path = &.{name},
                .offset = if (places.len == 1) places[0].start else start,
                .start = start,
                .end = end,
                .value_start = if (whole) first else 0,
                .value_end = if (whole) listed_end else 0,
                .typed = places.len > 0 and places[0].typed,
            });
            if (places.len > 1 and p.spans != null) for (places, 0..) |at, i| {
                try p.place(prefix, .{
                    .path = &.{ name, try std.fmt.allocPrint(p.arena, "{d}", .{i}) },
                    .offset = at.start,
                    .kind = .item,
                    .start = at.start,
                    .end = at.end,
                    .value_start = at.value,
                    .value_end = at.end,
                    .typed = at.typed,
                });
            };
            return .{ .path = try p.arena.dupe([]const u8, &.{name}), .value = v, .offset = start };
        }
        var path_segments: std.ArrayList([]const u8) = .empty;
        try path_segments.append(p.arena, name);
        for (args.items, arg_places.items) |arg, at| {
            if (arg != .string) {
                return p.fail(at.start, "an argument of a node with properties or children " ++
                    "must be a string: it names a nested table");
            }
            try path_segments.append(p.arena, arg.string);
        }
        const full = try std.mem.concat(p.arena, []const u8, &.{ prefix, path_segments.items });
        // A later property replaces an earlier one; then the children follow.
        var entries: std.ArrayList(blocks.Entry) = .empty;
        for (props.items, prop_places.items, 0..) |prop, at, i| {
            const replaced = for (props.items[i + 1 ..]) |later| {
                if (std.mem.eql(u8, later.path[0], prop.path[0])) break true;
            } else false;
            if (replaced) continue;
            var kept = prop;
            kept.spans[0] = p.mark();
            try p.place(full, .{
                .path = prop.path,
                .offset = at.start,
                .kind = .property,
                .start = at.start,
                .end = at.end,
                .value_start = at.value,
                .value_end = at.end,
                .typed = at.typed,
            });
            kept.spans[1] = p.mark();
            try entries.append(p.arena, kept);
        }
        try entries.appendSlice(p.arena, children orelse &.{});
        const body = try p.build(entries.items, full.len);
        try p.place(prefix, .{
            .path = path_segments.items,
            .offset = start,
            .start = start,
            .end = end,
            .value_start = listed_end,
            .value_end = listed_end,
            .container = .table,
            .inside = inside,
        });
        return .{ .path = path_segments.items, .value = body, .offset = start };
    }

    /// Past `(type)`, if there is one; the type is dropped.
    fn typeAnnotation(p: *Parser) Error!void {
        if (p.peek(0) != '(') return;
        p.i += 1;
        _ = try p.nodeSpace();
        _ = try p.string() orelse return p.fail(p.i, "expected a type name");
        _ = try p.nodeSpace();
        if (p.peek(0) != ')') return p.fail(p.i, "expected ')'");
        p.i += 1;
    }

    const Parsed = struct { value: Value, string: bool };

    fn value(p: *Parser) Error!Parsed {
        const at = p.i;
        if (try p.string()) |s| return .{ .value = .{ .string = s }, .string = true };
        const c = p.peek(0);
        if (c == '#') {
            const word = p.source[p.i..identEnd(p.source, p.i + 1)];
            const keywords = [_]struct { []const u8, Value }{
                .{ "#true", .{ .bool = true } },
                .{ "#false", .{ .bool = false } },
                .{ "#null", .null },
                .{ "#inf", .{ .float = std.math.inf(f64) } },
                .{ "#-inf", .{ .float = -std.math.inf(f64) } },
                .{ "#nan", .{ .float = std.math.nan(f64) } },
            };
            for (keywords) |k| if (std.mem.eql(u8, word, k[0])) {
                p.i += word.len;
                return .{ .value = k[1], .string = false };
            };
            return p.fail(at, "unknown keyword: expected #true, #false, #null, #inf, " ++
                "#-inf, or #nan");
        }
        if (startsNumber(p.source, p.i)) {
            const end = identEnd(p.source, p.i);
            const v = number(p.source[p.i..end]) orelse return p.fail(at, "invalid number");
            p.i = end;
            return .{ .value = v, .string = false };
        }
        return p.fail(at, "expected a value");
    }

    /// A string at the cursor, or null when there is none (a number, a keyword, ...).
    fn string(p: *Parser) Error!?[]const u8 {
        const at = p.i;
        const c = p.peek(0);
        if (c == '"') {
            if (p.startsWith("\"\"\"")) return try p.multiline(null);
            p.i += 1;
            return try p.quoted();
        }
        if (c == '#') {
            var hashes: usize = 0;
            while (p.peek(hashes) == '#') hashes += 1;
            if (p.peek(hashes) != '"') return null;
            p.i += hashes;
            if (p.startsWith("\"\"\"")) return try p.multiline(hashes);
            p.i += 1;
            const close = try std.mem.concat(p.arena, u8, &.{ "\"", p.source[at..][0..hashes] });
            const end = std.mem.indexOfPos(u8, p.source, p.i, close) orelse
                return p.fail(at, "unterminated raw string");
            const body = p.source[p.i..end];
            for (body, 0..) |_, k| if (newlineLen(body, k) > 0) {
                return p.fail(p.i + k, "a raw string on one line cannot hold a line break: " ++
                    "use #\"\"\"");
            };
            p.i = end + close.len;
            return body;
        }
        if (c == 0 and p.i >= p.source.len) return null;
        if (startsNumber(p.source, p.i)) return null;
        const end = identEnd(p.source, p.i);
        if (end == p.i) return null;
        const word = p.source[p.i..end];
        if (dottedNumber(word)) return p.fail(at, "a number needs a digit before its '.'");
        if (isKeyword(word)) {
            return p.fail(at, "a bare keyword is not a value: write it with '#', " ++
                "or quote it for a string");
        }
        p.i = end;
        return word;
    }

    /// A quoted string's body, after its opening `"`, escapes resolved.
    fn quoted(p: *Parser) Error![]const u8 {
        const start = p.i - 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.i >= p.source.len) return p.fail(start, "unterminated string");
            const c = p.source[p.i];
            if (c == '"') {
                p.i += 1;
                return out.items;
            }
            if (newlineLen(p.source, p.i) > 0) {
                return p.fail(p.i, "a quoted string cannot hold a line break: use \\n, " ++
                    "or \"\"\" for several lines");
            }
            if (c == '\\') {
                p.i = try p.escape(p.source, p.i, &out, true);
                continue;
            }
            try out.append(p.arena, c);
            p.i += 1;
        }
    }

    /// Resolves the escape at `text[at]`, a `\`, into `out`; returns the index after it.
    /// `whitespace` allows a whitespace escape, which multi-line strings resolve earlier.
    fn escape(
        p: *Parser,
        text: []const u8,
        at: usize,
        out: *std.ArrayList(u8),
        whitespace: bool,
    ) Error!usize {
        // Positions are in the source only for quoted strings; else at the string.
        const where = if (text.ptr == p.source.ptr) at else p.i;
        const next = if (at + 1 < text.len) text[at + 1] else 0;
        const simple: ?u8 = switch (next) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            '"' => '"',
            'b' => 0x08,
            'f' => 0x0c,
            's' => ' ',
            else => null,
        };
        if (simple) |byte| {
            try out.append(p.arena, byte);
            return at + 2;
        }
        if (next == 'u') {
            if (at + 2 >= text.len or text[at + 2] != '{') {
                return p.fail(where, "expected '{' after \\u");
            }
            const close = std.mem.indexOfScalarPos(u8, text, at + 3, '}') orelse
                return p.fail(where, "expected '}' after a \\u{ escape");
            const hex = text[at + 3 .. close];
            if (hex.len < 1 or hex.len > 6) return p.fail(where, "\\u{} takes 1 to 6 hex digits");
            const cp = std.fmt.parseInt(u21, hex, 16) catch
                return p.fail(where, "invalid \\u{} escape");
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch
                return p.fail(where, "\\u{} must be a Unicode scalar value");
            try out.appendSlice(p.arena, buf[0..len]);
            return close + 1;
        }
        if (whitespace) {
            var i = at + 1;
            while (i < text.len) {
                const len = @max(spaceLen(text, i), newlineLen(text, i));
                if (len == 0) break;
                i += len;
            }
            if (i > at + 1) return i;
        }
        return p.fail(where, "invalid escape");
    }

    /// A multi-line string from its `"""` (after the `#`s of a raw one): the lines between
    /// the opening line and the closing one, less the closing line's indentation.
    fn multiline(p: *Parser, hashes: ?usize) Error![]const u8 {
        const start = p.i - (hashes orelse 0);
        p.i += 3;
        const first = newlineLen(p.source, p.i);
        if (first == 0) return p.fail(start, "a \"\"\" string starts on the next line");
        p.i += first;
        // Line breaks normalized, whitespace escapes resolved, other escapes kept.
        var raw: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.i >= p.source.len) return p.fail(start, "unterminated string");
            if (p.startsWith("\"\"\"")) {
                const n = hashes orelse 0;
                const after = p.i + 3;
                if (after + n <= p.source.len and
                    std.mem.count(u8, p.source[after .. after + n], "#") == n)
                {
                    p.i = after + n;
                    break;
                }
            }
            const nl = newlineLen(p.source, p.i);
            if (nl > 0) {
                try raw.append(p.arena, '\n');
                p.i += nl;
                continue;
            }
            const c = p.source[p.i];
            if (c == '\\' and hashes == null) {
                const next = spaceLen(p.source, p.i + 1) + newlineLen(p.source, p.i + 1);
                if (next > 0) {
                    var scratch: std.ArrayList(u8) = .empty;
                    p.i = try p.escape(p.source, p.i, &scratch, true);
                    continue;
                }
                // Kept for after the dedent; an escaped quote does not close the string.
                try raw.appendSlice(p.arena, p.source[p.i..@min(p.i + 2, p.source.len)]);
                p.i += 2;
                continue;
            }
            try raw.append(p.arena, c);
            p.i += 1;
        }
        const text = raw.items;
        const last_break = std.mem.lastIndexOfScalar(u8, text, '\n');
        const prefix = if (last_break) |b| text[b + 1 ..] else text;
        if (!allSpace(prefix)) {
            return p.fail(start, "the closing \"\"\" must be on a line of its own");
        }
        var out: std.ArrayList(u8) = .empty;
        if (last_break) |b| {
            var lines = std.mem.splitScalar(u8, text[0..b], '\n');
            var first_line = true;
            while (lines.next()) |line| {
                if (!first_line) try out.append(p.arena, '\n');
                first_line = false;
                if (allSpace(line)) continue;
                if (!std.mem.startsWith(u8, line, prefix)) {
                    return p.fail(start, "a line is indented less than the closing \"\"\"");
                }
                try out.appendSlice(p.arena, line[prefix.len..]);
            }
        }
        if (hashes != null) return out.items;
        var resolved: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < out.items.len) {
            if (out.items[i] == '\\') {
                i = try p.escape(out.items, i, &resolved, false);
            } else {
                try resolved.append(p.arena, out.items[i]);
                i += 1;
            }
        }
        return resolved.items;
    }
};

fn allSpace(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const len = spaceLen(text, i);
        if (len == 0) return false;
        i += len;
    }
    return true;
}

/// The length of the white space (not a line break) at `s[i]`, or 0.
fn spaceLen(s: []const u8, i: usize) usize {
    if (i >= s.len) return 0;
    const rest = s[i..];
    if (rest[0] == ' ' or rest[0] == '\t') return 1;
    if (std.mem.startsWith(u8, rest, "\u{a0}")) return 2;
    if (rest[0] < 0xe1 or rest[0] > 0xe3 or rest.len < 3) return 0;
    const cp = std.unicode.utf8Decode(rest[0..3]) catch return 0;
    return switch (cp) {
        0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => 3,
        else => 0,
    };
}

/// The length of the line break at `s[i]`, `\r\n` being one, or 0.
fn newlineLen(s: []const u8, i: usize) usize {
    if (i >= s.len) return 0;
    const rest = s[i..];
    return switch (rest[0]) {
        '\r' => if (rest.len > 1 and rest[1] == '\n') 2 else 1,
        '\n', 0x0b, 0x0c => 1,
        else => if (std.mem.startsWith(u8, rest, "\u{85}"))
            2
        else if (std.mem.startsWith(u8, rest, "\u{2028}") or
            std.mem.startsWith(u8, rest, "\u{2029}"))
            3
        else
            0,
    };
}

fn disallowed(cp: u21) bool {
    return switch (cp) {
        0...8, 0x0e...0x1f, 0x7f, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069, 0xfeff => true,
        else => false,
    };
}

/// The end of the identifier-like token at `s[i]`: up to white space, a line break, or one
/// of `\/(){}[]"#;=`.
fn identEnd(s: []const u8, i: usize) usize {
    var end = i;
    while (end < s.len) {
        if (spaceLen(s, end) > 0 or newlineLen(s, end) > 0) break;
        if (std.mem.indexOfScalar(u8, "\\/(){}[]\"#;=", s[end]) != null) break;
        end += 1;
    }
    return end;
}

/// Whether a number starts at `s[i]`: a digit, or a sign and a digit.
fn startsNumber(s: []const u8, i: usize) bool {
    if (i >= s.len) return false;
    if (std.ascii.isDigit(s[i])) return true;
    return (s[i] == '+' or s[i] == '-') and i + 1 < s.len and std.ascii.isDigit(s[i + 1]);
}

/// The number `text` spells, or null when it is not one.
fn number(text: []const u8) ?Value {
    var buf: [128]u8 = undefined;
    if (text.len > buf.len) return null;
    const negative = text[0] == '-';
    const unsigned = if (text[0] == '-' or text[0] == '+') text[1..] else text;
    const radix: u8 = if (unsigned.len > 2 and unsigned[0] == '0') switch (unsigned[1]) {
        'x' => 16,
        'o' => 8,
        'b' => 2,
        else => 10,
    } else 10;
    if (radix != 10) {
        const digits = unsigned[2..];
        if (digits.len == 0 or digits[0] == '_') return null;
        var len: usize = 0;
        if (negative) {
            buf[0] = '-';
            len = 1;
        }
        for (digits) |c| if (c != '_') {
            _ = std.fmt.charToDigit(c, radix) catch return null;
            buf[len] = c;
            len += 1;
        };
        // Too big for an `i64`, as a decimal integer would be: a float.
        const n = std.fmt.parseInt(i128, buf[0..len], radix) catch return null;
        return if (std.math.cast(i64, n)) |i| .{ .int = i } else .{ .float = @floatFromInt(n) };
    }
    // sign? integer ('.' integer)? (('e' | 'E') sign? integer)?, where an integer is a
    // digit and then digits and `_`.
    var len: usize = 0;
    var i: usize = 0;
    var float = false;
    const Part = enum { int, fraction, exponent };
    var part: Part = .int;
    var digit_needed = true;
    if (text[0] == '-' or text[0] == '+') {
        buf[0] = text[0];
        len = 1;
        i = 1;
    }
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (std.ascii.isDigit(c)) {
            digit_needed = false;
        } else if (c == '_') {
            if (digit_needed) return null;
            continue;
        } else if (c == '.' and part == .int and !digit_needed) {
            part = .fraction;
            digit_needed = true;
            float = true;
        } else if ((c == 'e' or c == 'E') and part != .exponent and !digit_needed) {
            part = .exponent;
            digit_needed = true;
            float = true;
            if (i + 1 < text.len and (text[i + 1] == '-' or text[i + 1] == '+')) {
                buf[len] = c;
                len += 1;
                i += 1;
                buf[len] = text[i];
                len += 1;
                continue;
            }
        } else return null;
        buf[len] = c;
        len += 1;
    }
    if (digit_needed) return null;
    const cleaned = buf[0..len];
    if (!float) {
        if (std.fmt.parseInt(i64, cleaned, 10)) |n| return .{ .int = n } else |_| {}
    }
    return .{ .float = std.fmt.parseFloat(f64, cleaned) catch return null };
}

/// What writing can fail with: the writer, or a value KDL cannot hold (see the top).
pub const WriteError = std.Io.Writer.Error || error{Unrepresentable};

/// How `write` writes a document. None yet: the same shape as the other formats'.
pub const WriteOptions = struct {};

/// Writes `value`, a table, as KDL nodes.
pub fn write(writer: *std.Io.Writer, value: Value, options: WriteOptions) WriteError!void {
    _ = options;
    if (value != .table) return error.Unrepresentable;
    try writeNodes(writer, value.table, 0);
}

fn writeNodes(writer: *std.Io.Writer, table: Table, level: usize) WriteError!void {
    var it = table.iterator();
    while (it.next()) |entry| try writeNode(writer, entry.key_ptr.*, entry.value_ptr.*, level);
}

fn writeNode(writer: *std.Io.Writer, name: []const u8, value: Value, level: usize) WriteError!void {
    if (value == .array) {
        const items = value.array.items;
        if (items.len < 2) return error.Unrepresentable;
        if (!scalars(items)) {
            for (items) |item| {
                if (item == .array and (item.array.items.len < 2 or !scalars(item.array.items))) {
                    return error.Unrepresentable;
                }
                try writeNode(writer, name, item, level);
            }
            return;
        }
    }
    try writer.splatByteAll(' ', level * 4);
    try writeString(writer, name, true);
    switch (value) {
        .table => |t| {
            if (t.count() == 0) return writer.writeAll(" {}\n");
            try writer.writeAll(" {\n");
            try writeNodes(writer, t, level + 1);
            try writer.splatByteAll(' ', level * 4);
            try writer.writeAll("}\n");
        },
        .array => |a| {
            for (a.items) |item| {
                try writer.writeByte(' ');
                try writeScalar(writer, item);
            }
            try writer.writeByte('\n');
        },
        else => {
            try writer.writeByte(' ');
            try writeScalar(writer, value);
            try writer.writeByte('\n');
        },
    }
}

fn scalars(items: []const Value) bool {
    for (items) |item| if (item == .table or item == .array) return false;
    return true;
}

/// Writes a leaf as a KDL value.
pub fn writeScalar(writer: *std.Io.Writer, value: Value) WriteError!void {
    switch (value) {
        .null => try writer.writeAll("#null"),
        .bool => |b| try writer.writeAll(if (b) "#true" else "#false"),
        .int => |i| try writer.print("{d}", .{i}),
        .float => |f| {
            if (std.math.isNan(f)) return writer.writeAll("#nan");
            if (std.math.isInf(f)) return writer.writeAll(if (f > 0) "#inf" else "#-inf");
            try writeFloat(writer, f);
        },
        .string, .datetime => |s| try writeString(writer, s, false),
        .array, .table => return error.Unrepresentable,
    }
}

/// Writes `s` quoted, or bare when `bare` allows and it is an identifier.
pub fn writeString(writer: *std.Io.Writer, s: []const u8, bare: bool) WriteError!void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.Unrepresentable;
    if (bare and isIdentifier(s)) return writer.writeAll(s);
    try writer.writeByte('"');
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch unreachable;
        switch (cp) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => if (disallowed(cp) or newlineLen(slice, 0) > 0)
                try writer.print("\\u{{{x}}}", .{cp})
            else
                try writer.writeAll(slice),
        }
    }
    try writer.writeByte('"');
}

/// Whether `s` looks like a number without its leading digit, as `.5` and `-.5` do.
fn dottedNumber(s: []const u8) bool {
    const k: usize = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) 1 else 0;
    return s.len > k + 1 and s[k] == '.' and std.ascii.isDigit(s[k + 1]);
}

fn isKeyword(s: []const u8) bool {
    for ([_][]const u8{ "true", "false", "null", "inf", "-inf", "nan" }) |keyword| {
        if (std.mem.eql(u8, s, keyword)) return true;
    }
    return false;
}

/// Whether `s` reads back as itself unquoted.
fn isIdentifier(s: []const u8) bool {
    if (s.len == 0 or identEnd(s, 0) != s.len or startsNumber(s, 0)) return false;
    if (dottedNumber(s) or isKeyword(s)) return false;
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    while (it.nextCodepoint()) |cp| if (disallowed(cp)) return false;
    return true;
}

const testing = std.testing;

fn expectParse(source: []const u8, expected_json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    const tree = parse(a, source, &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    const expected = try @import("json.zig").parse(a, expected_json, null);
    if (!tree.eql(expected)) {
        std.debug.print("got {f}\n", .{tree});
        return error.TestExpectedEqual;
    }
}

fn expectError(source: []const u8, line: u32, column: u32) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), source, &diag));
    testing.expectEqual(line, diag.line) catch |err| {
        std.debug.print("{s}: {f}\n", .{ source, diag });
        return err;
    };
    try testing.expectEqual(column, diag.column);
}

test "nodes, arguments, properties, and children" {
    try expectParse(
        \\name "demo"
        \\port 8080
        \\ratio 0.5
        \\debug #false
        \\tags a b "c d"
        \\flag
        \\nothing #null
        \\server host="h" {
        \\    tls on=#true
        \\}
        \\upstream { url x; }
        \\upstream { url y; }
    ,
        \\{"name": "demo", "port": 8080, "ratio": 0.5, "debug": false,
        \\ "tags": ["a", "b", "c d"], "flag": true, "nothing": null,
        \\ "server": {"host": "h", "tls": {"on": true}},
        \\ "upstream": [{"url": "x"}, {"url": "y"}]}
    );
}

test "arguments of a node with children name nested tables" {
    // Shaped like zellij and niri configuration, in KDL 2 spelling.
    try expectParse(
        \\keybinds {
        \\    normal {
        \\        bind "Ctrl g" { SwitchToMode "locked"; }
        \\        bind "Alt n" { NewPane; }
        \\    }
        \\}
        \\output "eDP-1" { scale 2.0; }
        \\output "HDMI-A-1" { off; }
        \\pane size=1 borderless=#true
        \\spawn-at-startup "waybar"
        \\spawn-at-startup "alacritty" "-e" "fish"
    ,
        \\{"keybinds": {"normal": {"bind": {
        \\   "Ctrl g": {"SwitchToMode": "locked"}, "Alt n": {"NewPane": true}}}},
        \\ "output": {"eDP-1": {"scale": 2.0}, "HDMI-A-1": {"off": true}},
        \\ "pane": {"size": 1, "borderless": true},
        \\ "spawn-at-startup": ["waybar", ["alacritty", "-e", "fish"]]}
    );
}

test "strings, numbers, and comments" {
    try expectParse(
        \\/- kdl-version 2
        \\// A line comment.
        \\a "tab\there \u{1F40D} \s\"q\"" /* inline /* nested */ */
        \\b #"raw \n "quoted""#
        \\c ##"has "# inside"##
        \\d """
        \\    first
        \\      second
        \\
        \\    third\tescaped \
        \\    joined
        \\    """
        \\e #"""
        \\  raw \n
        \\  """#
        \\/- node 1.0 "a" b=2 { x 1; }
        \\hex 0xff_ff
        \\hexbig 0xabcdef1234567890
        \\oct -0o17
        \\bin 0b1010
        \\big 1_000_000
        \\exp 1.5e-3
        \\huge 99999999999999999999
        \\neg-inf #-inf
        \\typed (u8)7 (string)"x"
        \\/-skipped 1 2 3
        \\args 1 /-2 3 /-k=v
        \\cont 1 \ // continued
        \\    2
        \\(annotated)node "x"
        \\dash /- {
        \\    gone
        \\} {
        \\    kept
        \\}
        \\"quoted name" 1; semi 2
        \\--flag 1
        \\.md 2
    ,
        \\{"a": "tab\there \ud83d\udc0d  \"q\"", "b": "raw \\n \"quoted\"",
        \\ "c": "has \"# inside", "d": "first\n  second\n\nthird\tescaped joined",
        \\ "e": "raw \\n", "hex": 65535, "hexbig": 12379813812177893520, "oct": -15,
        \\ "bin": 10, "big": 1000000,
        \\ "exp": 0.0015, "huge": 1e20, "neg-inf": -1e999, "typed": [7, "x"], "args": [1, 3],
        \\ "cont": [1, 2], "node": "x", "dash": {"kept": true}, "quoted name": 1, "semi": 2,
        \\ "--flag": 1, ".md": 2}
    );
}

test "a later property replaces an earlier one, and props merge with children" {
    try expectParse("n a=1 a=2 { b 3; }", "{\"n\": {\"a\": 2, \"b\": 3}}");
    try expectParse("n a=1 { a 2; }", "{\"n\": {\"a\": [1, 2]}}");
    try expectParse("", "{}");
    try expectParse("\xEF\xBB\xBFn 1\r\nm 2", "{\"n\": 1, \"m\": 2}");
}

test "syntax errors carry a position" {
    try expectError("a 1\nb true\n", 2, 3);
    try expectError("a \"open\n", 1, 8);
    try expectError("a {\n  b 1\n", 3, 1);
    try expectError("a 1 }\n", 1, 5);
    try expectError("a 1\n}\n", 2, 1);
    try expectError("a .5\n", 1, 3);
    try expectError("a 1x\n", 1, 3);
    try expectError("a 0x\n", 1, 3);
    try expectError("a #maybe\n", 1, 3);
    try expectError("a \"\\q\"\n", 1, 4);
    try expectError("a\"x\"\n", 1, 2);
    try expectError("a /* open\n", 1, 3);
    try expectError("a \"\"\"x\"\"\"\n", 1, 3);
    try expectError("a \"\"\"\n  x\n    \"\"\"\n", 1, 3);
    try expectError("a 1 { b 2; } c\n", 1, 14);
    try expectError("a 1 \\ x\n", 1, 5);
    try expectError("a /-{ b; } c\n", 1, 12);
    try expectError("a 1 { b 2; }\n", 1, 3);
    try expectError("a 1\na \"x\" { b 2; }\n", 2, 1);
    try expectError("a\x01\n", 1, 2);
    try expectError("a \xff\n", 1, 3);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deep: std.ArrayList(u8) = .empty;
    for (0..max_depth + 1) |_| try deep.appendSlice(a, "n{");
    for (0..max_depth + 1) |_| try deep.append(a, '}');
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(a, deep.items, &diag));
    try testing.expectEqualStrings("nesting is too deep", diag.message);
    _ = try parse(a, deep.items[2..][0 .. deep.items.len - 3], null);
}

test "write reads back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\{"name": "demo", "port": 8080, "ratio": 0.5, "off": false, "none": null,
        \\ "tags": ["a", "b"], "server": {"host": "h", "tls": {"on": true}, "empty": {}},
        \\ "upstreams": [{"url": "x"}, {"url": "y"}], "pairs": [[1, 2], [3, 4]],
        \\ "odd key": "line\nbreak \"q\" \u0001 \u2028", "true": "#x", "1a": 1e21}
    ;
    const tree = try @import("json.zig").parse(a, source, null);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, tree, .{});
    try testing.expectEqualStrings(
        \\name "demo"
        \\port 8080
        \\ratio 0.5
        \\off #false
        \\none #null
        \\tags "a" "b"
        \\server {
        \\    host "h"
        \\    tls {
        \\        on #true
        \\    }
        \\    empty {}
        \\}
        \\upstreams {
        \\    url "x"
        \\}
        \\upstreams {
        \\    url "y"
        \\}
        \\pairs 1 2
        \\pairs 3 4
        \\"odd key" "line\nbreak \"q\" \u{1} \u{2028}"
        \\"true" "#x"
        \\"1a" 1e21
        \\
    , out.written());
    try testing.expect(tree.eql(try parse(a, out.written(), null)));

    for ([_][]const u8{ "[]", "{\"a\": []}", "{\"a\": [1]}", "{\"a\": [[1], [2]]}" }) |bad| {
        out.clearRetainingCapacity();
        const v = try @import("json.zig").parse(a, bad, null);
        try testing.expectError(error.Unrepresentable, write(&out.writer, v, .{}));
    }
}
