//! Regular expressions, small and dependable: for waiting until a screen shows something
//! (`termancy record`'s `Wait /pattern/`), matching lines in tests, and the patterns of
//! TextMate grammars (`highlight.Grammar`), whose syntax is Oniguruma's. A backtracking
//! matcher over a compiled program, with a step limit (and a depth limit) so a pathological
//! pattern fails instead of hanging: it is then as if nothing matched, which can also happen to
//! a match thousands of characters long that repeats a group (`(ab|c)*`).
//!
//! Syntax: literals and `\` escapes (`\n \t \r \e \f \v \a`, `\xHH`, `\x{H...}`, `\uHHHH`,
//! `\0oo`); `.`; classes `[a-z]`, `[^0-9]`, `[[:alpha:]]`, `\d \w \s \h` (a hex digit, as in
//! Oniguruma) and their capitals; anchors `^ $` (of lines), `\A \z \Z` (of the text), `\G`
//! (where the search was anchored), `\b \B`; groups `( )`, `(?: )`, `(?<name> )`, atomic
//! `(?> )`; look-ahead `(?= ) (?! )` and look-behind `(?<= ) (?<! )` of bounded length;
//! back-references `\1` and `\k<name>`; flags `(?i)`, `(?x)`, `(?m)` (`.` matches a newline)
//! alone or scoped `(?i: )`, and comments `(?# )`; alternation `|`; quantifiers `* + ?
//! {n} {n,} {n,m} {,m}`, each greedy, lazy with a `?` after, or possessive with a `+` after.
//! Matching is by byte; a `.` or a class matches a whole UTF-8 sequence. Constructs outside
//! this (Unicode properties `\p{...}`, nested classes and intersections, conditionals, an
//! escaped letter with no meaning here) fail to compile.
//!
//! ```zig
//! var re = try term.Regex.compile(gpa, "ready in [0-9]+ms");
//! defer re.deinit(gpa);
//! if (re.search(text)) |m| ...;
//! ```
//!
//! Case folding (`(?i)`), `\w`, `\b`, and the POSIX classes know ASCII only.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Regex = @This();

nodes: []Node,
root: u32,
/// Capture groups, not counting the whole match.
groups: u8,
/// A literal every match starts with, to skip ahead to.
prefix: []const u8,
/// Where a match can start.
start: Start,
/// The bytes a match can start with, a bit each; null when it can match nothing.
first: ?[4]u64,
/// Whether the pattern has `\G`, which makes where a search starts matter.
anchored: bool,

/// What compiling a pattern can fail with: a pattern that is not one, or uses what this
/// engine does not have.
pub const Error = error{InvalidPattern} || Allocator.Error;

/// The most capture groups a pattern may have.
pub const max_groups = 255;

/// The most groups a pattern may have one within another.
pub const max_nesting = 250;

const Start = enum { anywhere, text_start, anchor };

const Node = union(enum) {
    /// A byte sequence.
    literal: []const u8,
    /// A byte sequence compared without ASCII case; kept lower case.
    literal_fold: []const u8,
    any,
    /// `.` that matches a newline too.
    any_newline,
    class: Class,
    line_start,
    line_end,
    text_start,
    text_end,
    /// The end, or before a newline that ends the text.
    text_end_newline,
    /// `\G`.
    anchor,
    word_boundary,
    not_word_boundary,
    /// One after another.
    sequence: []const u32,
    /// One of these.
    alternation: []const u32,
    repeat: struct { node: u32, min: u32, max: ?u32, lazy: bool },
    group: struct { node: u32, index: u8 },
    backref: struct { index: u8, fold: bool },
    look: LookNode,
    atomic: u32,
};

const CharRun = struct { count: u32, end: usize };

const LookNode = struct { node: u32, behind: bool, negate: bool, min: u32, max: u32 };

const Class = struct {
    /// Bytes 0-127 matched, a bit each.
    ascii: [2]u64,
    negated: bool,
    /// Non-ASCII ranges (codepoints).
    ranges: []const [2]u21,
};

/// Compiles `pattern`; the pattern itself need not outlive the result.
pub fn compile(gpa: Allocator, pattern: []const u8) Error!Regex {
    var p: Parser = .{ .gpa = gpa, .src = pattern };
    errdefer p.free();
    const root = try p.alternation();
    if (p.at != pattern.len) return error.InvalidPattern;
    if (p.max_backref > p.groups) return error.InvalidPattern;
    p.names.deinit(gpa);
    var re: Regex = .{
        .nodes = try p.nodes.toOwnedSlice(p.gpa),
        .root = root,
        .groups = p.groups,
        .prefix = "",
        .start = .anywhere,
        .first = null,
        .anchored = false,
    };
    for (re.nodes) |n| if (n == .anchor) {
        re.anchored = true;
    };
    var first: [4]u64 = @splat(0);
    if (!firstBytes(re.nodes, root, &first)) re.first = first;
    // What every match must begin with, followed into sequences and groups.
    var head = root;
    while (true) switch (re.nodes[head]) {
        .sequence => |items| {
            if (items.len == 0) break;
            head = items[0];
        },
        .group => |g| head = g.node,
        .literal => |l| {
            re.prefix = l;
            break;
        },
        .text_start => {
            re.start = .text_start;
            break;
        },
        .anchor => {
            re.start = .anchor;
            break;
        },
        else => break,
    };
    return re;
}

/// Adds the bytes a match of node `index` can start with to `set`; returns whether it can
/// match nothing, so that what follows it counts too.
fn firstBytes(nodes: []const Node, index: u32, set: *[4]u64) bool {
    const all: [4]u64 = @splat(std.math.maxInt(u64));
    switch (nodes[index]) {
        .literal => |l| {
            if (l.len == 0) return true;
            set[l[0] / 64] |= @as(u64, 1) << @intCast(l[0] % 64);
            return false;
        },
        .literal_fold => |l| {
            if (l.len == 0) return true;
            for ([2]u8{ std.ascii.toLower(l[0]), std.ascii.toUpper(l[0]) }) |c| {
                set[c / 64] |= @as(u64, 1) << @intCast(c % 64);
            }
            return false;
        },
        .any, .any_newline => {
            set.* = all;
            return false;
        },
        .class => |c| {
            if (c.negated) {
                set.* = all;
            } else {
                set[0] |= c.ascii[0];
                set[1] |= c.ascii[1];
                // Non-ASCII: a sequence's first byte, or a stray continuation byte.
                if (c.ranges.len > 0) {
                    set[2] = std.math.maxInt(u64);
                    set[3] = std.math.maxInt(u64);
                }
            }
            return false;
        },
        .sequence => |items| {
            for (items) |item| if (!firstBytes(nodes, item, set)) return false;
            return true;
        },
        .alternation => |items| {
            var empty = false;
            for (items) |item| empty = firstBytes(nodes, item, set) or empty;
            return empty;
        },
        .repeat => |r| return firstBytes(nodes, r.node, set) or r.min == 0,
        .group => |g| return firstBytes(nodes, g.node, set),
        .atomic => |a| return firstBytes(nodes, a, set),
        .backref => {
            set.* = all;
            return true;
        },
        // Zero-width.
        .line_start,
        .line_end,
        .text_start,
        .text_end,
        .text_end_newline,
        .anchor,
        .word_boundary,
        .not_word_boundary,
        .look,
        => return true,
    }
}

/// Frees the compiled pattern.
pub fn deinit(re: *Regex, gpa: Allocator) void {
    freeNodes(gpa, re.nodes);
    gpa.free(re.nodes);
    re.* = undefined;
}

fn freeNodes(gpa: Allocator, nodes: []const Node) void {
    for (nodes) |node| switch (node) {
        .literal, .literal_fold => |l| gpa.free(l),
        .sequence, .alternation => |list| gpa.free(list),
        .class => |c| gpa.free(c.ranges),
        else => {},
    };
}

const Flags = struct {
    fold: bool = false,
    extended: bool = false,
    dot_newline: bool = false,
};

const Parser = struct {
    gpa: Allocator,
    src: []const u8,
    at: usize = 0,
    nodes: std.ArrayList(Node) = .empty,
    flags: Flags = .{},
    groups: u8 = 0,
    max_backref: u8 = 0,
    names: std.ArrayList(struct { []const u8, u8 }) = .empty,
    depth: u16 = 0,

    fn free(p: *Parser) void {
        freeNodes(p.gpa, p.nodes.items);
        p.nodes.deinit(p.gpa);
        p.names.deinit(p.gpa);
    }

    fn add(p: *Parser, node: Node) Error!u32 {
        try p.nodes.append(p.gpa, node);
        return @intCast(p.nodes.items.len - 1);
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.at < p.src.len) p.src[p.at] else null;
    }

    fn startsWith(p: *const Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.at..], prefix);
    }

    /// In extended mode, white space and `#` comments between atoms are nothing.
    fn skipExtended(p: *Parser) void {
        if (!p.flags.extended) return;
        while (p.peek()) |c| {
            if (std.ascii.isWhitespace(c)) {
                p.at += 1;
            } else if (c == '#') {
                while (p.peek()) |d| : (p.at += 1) if (d == '\n') break;
            } else break;
        }
    }

    fn alternation(p: *Parser) Error!u32 {
        if (p.depth == max_nesting) return error.InvalidPattern;
        p.depth += 1;
        defer p.depth -= 1;
        var branches: std.ArrayList(u32) = .empty;
        defer branches.deinit(p.gpa);
        try branches.append(p.gpa, try p.sequence());
        while (p.peek() == '|') {
            p.at += 1;
            try branches.append(p.gpa, try p.sequence());
        }
        if (branches.items.len == 1) return branches.items[0];
        return p.add(.{ .alternation = try p.gpa.dupe(u32, branches.items) });
    }

    fn sequence(p: *Parser) Error!u32 {
        var items: std.ArrayList(u32) = .empty;
        defer items.deinit(p.gpa);
        while (true) {
            p.skipExtended();
            const c = p.peek() orelse break;
            if (c == '|' or c == ')') break;
            const unit = try p.atom() orelse continue;
            p.skipExtended();
            const item = try p.quantified(unit);
            // Literals one after another are one literal.
            if (items.items.len > 0 and item == unit) {
                const last = items.items[items.items.len - 1];
                if (try p.join(last, unit)) |joined| {
                    items.items[items.items.len - 1] = joined;
                    continue;
                }
            }
            try items.append(p.gpa, item);
        }
        if (items.items.len == 1) return items.items[0];
        return p.add(.{ .sequence = try p.gpa.dupe(u32, items.items) });
    }

    fn join(p: *Parser, a: u32, b: u32) Error!?u32 {
        const x = p.nodes.items[a];
        const y = p.nodes.items[b];
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return null;
        const bytes = switch (x) {
            .literal, .literal_fold => |l| l,
            else => return null,
        };
        const more = switch (y) {
            .literal, .literal_fold => |l| l,
            else => unreachable,
        };
        const joined = try std.mem.concat(p.gpa, u8, &.{ bytes, more });
        errdefer p.gpa.free(joined);
        const node: Node = if (x == .literal)
            .{ .literal = joined }
        else
            .{ .literal_fold = joined };
        return try p.add(node);
    }

    fn quantified(p: *Parser, unit: u32) Error!u32 {
        const c = p.peek() orelse return unit;
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (c) {
            '*' => p.at += 1,
            '+' => {
                p.at += 1;
                min = 1;
            },
            '?' => {
                p.at += 1;
                max = 1;
            },
            '{' => {
                // Not a valid count: the brace is a literal (as in Oniguruma).
                const close = std.mem.indexOfScalarPos(u8, p.src, p.at, '}') orelse return unit;
                const body = p.src[p.at + 1 .. close];
                const comma = std.mem.indexOfScalar(u8, body, ',');
                const low = body[0 .. comma orelse body.len];
                if (low.len == 0 and comma == null) return unit;
                min = if (low.len == 0) 0 else std.fmt.parseInt(u32, low, 10) catch return unit;
                max = if (comma) |k|
                    (if (k + 1 == body.len) null else std.fmt.parseInt(
                        u32,
                        body[k + 1 ..],
                        10,
                    ) catch return unit)
                else
                    min;
                if (max != null and max.? < min) return error.InvalidPattern;
                p.at = close + 1;
            },
            else => return unit,
        }
        const lazy = p.peek() == '?';
        const possessive = !lazy and p.peek() == '+';
        if (lazy or possessive) p.at += 1;
        const repeat = try p.add(.{ .repeat = .{
            .node = unit,
            .min = min,
            .max = max,
            .lazy = lazy,
        } });
        return if (possessive) p.add(.{ .atomic = repeat }) else repeat;
    }

    /// The next atom, or null for one that matches nothing (a flag group, a comment).
    fn atom(p: *Parser) Error!?u32 {
        const c = p.src[p.at];
        p.at += 1;
        switch (c) {
            '.' => return try p.add(if (p.flags.dot_newline) .any_newline else .any),
            '^' => return try p.add(.line_start),
            '$' => return try p.add(.line_end),
            '(' => return p.group(),
            ')' => return error.InvalidPattern,
            '[' => return try p.class(),
            '\\' => return try p.escape(),
            '*', '+', '?' => return error.InvalidPattern,
            else => {
                // A whole UTF-8 sequence is one literal, so a quantifier applies to all of it.
                const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
                const end = @min(p.at - 1 + len, p.src.len);
                const bytes = p.src[p.at - 1 .. end];
                p.at = end;
                return try p.literal(bytes);
            },
        }
    }

    fn literal(p: *Parser, bytes: []const u8) Error!u32 {
        const fold = p.flags.fold and bytes.len == 1 and std.ascii.isAlphabetic(bytes[0]);
        const copy = try p.gpa.dupe(u8, bytes);
        errdefer p.gpa.free(copy);
        if (fold) {
            copy[0] = std.ascii.toLower(copy[0]);
            return p.add(.{ .literal_fold = copy });
        }
        return p.add(.{ .literal = copy });
    }

    fn group(p: *Parser) Error!?u32 {
        const saved = p.flags;
        var capture: ?u8 = null;
        var look: ?struct { behind: bool, negate: bool } = null;
        var atomic = false;
        if (p.peek() == '?') {
            p.at += 1;
            const c = p.peek() orelse return error.InvalidPattern;
            if (c == ':') {
                p.at += 1;
            } else if (c == '=' or c == '!') {
                p.at += 1;
                look = .{ .behind = false, .negate = c == '!' };
            } else if (p.startsWith("<=") or p.startsWith("<!")) {
                look = .{ .behind = true, .negate = p.src[p.at + 1] == '!' };
                p.at += 2;
            } else if (c == '>') {
                p.at += 1;
                atomic = true;
            } else if (c == '<' or c == '\'' or p.startsWith("P<")) {
                if (c == 'P') p.at += 1;
                const close: u8 = if (p.src[p.at] == '\'') '\'' else '>';
                p.at += 1;
                const end = std.mem.indexOfScalarPos(u8, p.src, p.at, close) orelse
                    return error.InvalidPattern;
                const name = p.src[p.at..end];
                if (name.len == 0) return error.InvalidPattern;
                p.at = end + 1;
                capture = try p.newGroup();
                try p.names.append(p.gpa, .{ name, capture.? });
            } else if (c == '#') {
                const end = std.mem.indexOfScalarPos(u8, p.src, p.at, ')') orelse
                    return error.InvalidPattern;
                p.at = end + 1;
                return null;
            } else {
                // Flags: `(?imx-imx)` to the end of the enclosing group, `(?imx-imx: )`
                // for this one.
                var on = true;
                var flags = p.flags;
                while (p.peek()) |f| : (p.at += 1) switch (f) {
                    'i' => flags.fold = on,
                    'x' => flags.extended = on,
                    'm', 's' => flags.dot_newline = on,
                    '-' => on = false,
                    ':', ')' => break,
                    else => return error.InvalidPattern,
                };
                const end = p.peek() orelse return error.InvalidPattern;
                p.at += 1;
                p.flags = flags;
                if (end == ')') return null;
            }
        } else capture = try p.newGroup();
        const inner = try p.alternation();
        p.flags = saved;
        if (p.peek() != ')') return error.InvalidPattern;
        p.at += 1;
        if (look) |l| {
            const range: struct { u32, ?u32 } = if (l.behind)
                p.lengths(inner) orelse return error.InvalidPattern
            else
                .{ 0, 0 };
            if (l.behind and (range[1] == null or range[1].? > 255))
                return error.InvalidPattern;
            return try p.add(.{ .look = .{
                .node = inner,
                .behind = l.behind,
                .negate = l.negate,
                .min = range[0],
                .max = range[1] orelse 0,
            } });
        }
        if (atomic) return try p.add(.{ .atomic = inner });
        if (capture) |index| return try p.add(.{ .group = .{ .node = inner, .index = index } });
        return inner;
    }

    fn newGroup(p: *Parser) Error!u8 {
        if (p.groups == max_groups) return error.InvalidPattern;
        p.groups += 1;
        return p.groups;
    }

    /// The fewest and most codepoints `index` matches; null for the most when unbounded,
    /// null altogether when it cannot be known (a back-reference).
    fn lengths(p: *const Parser, index: u32) ?struct { u32, ?u32 } {
        return switch (p.nodes.items[index]) {
            .literal, .literal_fold => |l| blk: {
                const n: u32 = @intCast(std.unicode.utf8CountCodepoints(l) catch l.len);
                break :blk .{ n, n };
            },
            .any, .any_newline, .class => .{ 1, 1 },
            .sequence => |items| blk: {
                var low: u32 = 0;
                var high: ?u32 = 0;
                for (items) |item| {
                    const r = p.lengths(item) orelse return null;
                    low +|= r[0];
                    high = if (high != null and r[1] != null) high.? +| r[1].? else null;
                }
                break :blk .{ low, high };
            },
            .alternation => |items| blk: {
                var low: u32 = std.math.maxInt(u32);
                var high: ?u32 = 0;
                for (items) |item| {
                    const r = p.lengths(item) orelse return null;
                    low = @min(low, r[0]);
                    high = if (high != null and r[1] != null) @max(high.?, r[1].?) else null;
                }
                break :blk .{ low, high };
            },
            .repeat => |r| blk: {
                const inner = p.lengths(r.node) orelse return null;
                const high: ?u32 = if (r.max != null and inner[1] != null)
                    r.max.? *| inner[1].?
                else
                    null;
                break :blk .{ r.min *| inner[0], high };
            },
            .group => |g| p.lengths(g.node),
            .atomic => |a| p.lengths(a),
            .backref => null,
            else => .{ 0, 0 },
        };
    }

    fn escape(p: *Parser) Error!u32 {
        const c = p.peek() orelse return error.InvalidPattern;
        p.at += 1;
        if (classEscape(c)) |cls| return p.add(.{ .class = .{
            .ascii = cls.ascii,
            .negated = cls.negated,
            .ranges = try p.gpa.alloc([2]u21, 0),
        } });
        switch (c) {
            'b' => return p.add(.word_boundary),
            'B' => return p.add(.not_word_boundary),
            'A' => return p.add(.text_start),
            'z' => return p.add(.text_end),
            'Z' => return p.add(.text_end_newline),
            'G' => return p.add(.anchor),
            '1'...'9' => {
                var index: u16 = c - '0';
                // More digits while they still name a group that could exist.
                while (p.peek()) |d| {
                    if (!std.ascii.isDigit(d) or index * 10 + (d - '0') > max_groups) break;
                    index = index * 10 + (d - '0');
                    p.at += 1;
                }
                const group_index: u8 = @intCast(index);
                p.max_backref = @max(p.max_backref, group_index);
                return p.add(.{ .backref = .{ .index = group_index, .fold = p.flags.fold } });
            },
            'k' => {
                const open = p.peek() orelse return error.InvalidPattern;
                if (open != '<' and open != '\'') return error.InvalidPattern;
                const close: u8 = if (open == '<') '>' else '\'';
                const end = std.mem.indexOfScalarPos(u8, p.src, p.at + 1, close) orelse
                    return error.InvalidPattern;
                const name = p.src[p.at + 1 .. end];
                p.at = end + 1;
                for (p.names.items) |entry| if (std.mem.eql(u8, entry[0], name)) {
                    return p.add(.{ .backref = .{ .index = entry[1], .fold = p.flags.fold } });
                };
                return error.InvalidPattern;
            },
            else => {},
        }
        const cp = try p.escapedCodepoint(c);
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buffer) catch return error.InvalidPattern;
        return p.literal(buffer[0..len]);
    }

    /// The codepoint of an escape that stands for one character (`c` follows the `\`).
    fn escapedCodepoint(p: *Parser, c: u8) Error!u21 {
        return switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'e' => 0x1b,
            'f' => 0x0c,
            'v' => 0x0b,
            'a' => 0x07,
            '0' => blk: {
                var value: u21 = 0;
                var n: usize = 0;
                while (n < 2) : (n += 1) {
                    const d = p.peek() orelse break;
                    if (d < '0' or d > '7') break;
                    value = value * 8 + (d - '0');
                    p.at += 1;
                }
                break :blk value;
            },
            'x' => blk: {
                if (p.peek() == '{') {
                    const end = std.mem.indexOfScalarPos(u8, p.src, p.at, '}') orelse
                        return error.InvalidPattern;
                    const value = std.fmt.parseInt(u21, p.src[p.at + 1 .. end], 16) catch
                        return error.InvalidPattern;
                    p.at = end + 1;
                    break :blk value;
                }
                break :blk try p.hexDigits(2);
            },
            'u' => try p.hexDigits(4),
            // An escaped letter with another meaning is not supported; anything else is
            // itself.
            else => if (std.ascii.isAlphanumeric(c)) error.InvalidPattern else blk: {
                const len = std.unicode.utf8ByteSequenceLength(c) catch break :blk c;
                const start = p.at - 1;
                if (start + len > p.src.len) return error.InvalidPattern;
                const cp = std.unicode.utf8Decode(p.src[start..][0..len]) catch
                    return error.InvalidPattern;
                p.at = start + len;
                break :blk cp;
            },
        };
    }

    fn hexDigits(p: *Parser, n: usize) Error!u21 {
        if (p.at + n > p.src.len) return error.InvalidPattern;
        const value = std.fmt.parseInt(u21, p.src[p.at..][0..n], 16) catch
            return error.InvalidPattern;
        p.at += n;
        return value;
    }

    fn class(p: *Parser) Error!u32 {
        var ascii: [2]u64 = .{ 0, 0 };
        var ranges: std.ArrayList([2]u21) = .empty;
        defer ranges.deinit(p.gpa);
        const negated = p.peek() == '^';
        if (negated) p.at += 1;
        var first = true;
        while (true) {
            const c = p.peek() orelse return error.InvalidPattern;
            if (c == ']' and !first) {
                p.at += 1;
                break;
            }
            first = false;
            if (c == '[') {
                // `[:alpha:]` and the like; other nested sets are not supported.
                if (!p.startsWith("[:")) return error.InvalidPattern;
                const end = std.mem.indexOfPos(u8, p.src, p.at, ":]") orelse
                    return error.InvalidPattern;
                const bits = posixClass(p.src[p.at + 2 .. end]) orelse
                    return error.InvalidPattern;
                ascii[0] |= bits[0];
                ascii[1] |= bits[1];
                p.at = end + 2;
                continue;
            }
            if (p.startsWith("&&")) return error.InvalidPattern;
            const low = try p.classChar(&ascii, &ranges) orelse continue;
            var high = low;
            if (p.peek() == '-' and p.at + 1 < p.src.len and p.src[p.at + 1] != ']') {
                p.at += 1;
                high = try p.classChar(&ascii, &ranges) orelse return error.InvalidPattern;
                if (high < low) return error.InvalidPattern;
            }
            var cp = low;
            while (cp <= high and cp < 128) : (cp += 1) {
                const byte: u8 = @intCast(cp);
                setBit(&ascii, byte);
                if (p.flags.fold and std.ascii.isAlphabetic(byte)) {
                    setBit(&ascii, std.ascii.toLower(byte));
                    setBit(&ascii, std.ascii.toUpper(byte));
                }
            }
            if (high >= 128) try ranges.append(p.gpa, .{ @max(low, 128), high });
        }
        return p.add(.{ .class = .{
            .ascii = ascii,
            .negated = negated,
            .ranges = try p.gpa.dupe([2]u21, ranges.items),
        } });
    }

    /// One character of a class, or null for an escape that added a set (`\d`).
    fn classChar(
        p: *Parser,
        ascii: *[2]u64,
        ranges: *std.ArrayList([2]u21),
    ) Error!?u21 {
        const c = p.peek() orelse return error.InvalidPattern;
        if (c == '\\') {
            p.at += 1;
            const e = p.peek() orelse return error.InvalidPattern;
            p.at += 1;
            if (classEscape(e)) |cls| {
                if (cls.negated) {
                    // A negated escape inside a class: everything it does not match.
                    ascii[0] |= ~cls.ascii[0];
                    ascii[1] |= ~cls.ascii[1];
                    try ranges.append(p.gpa, .{ 128, 0x10ffff });
                } else {
                    ascii[0] |= cls.ascii[0];
                    ascii[1] |= cls.ascii[1];
                }
                return null;
            }
            if (e == 'b') return 0x08;
            return try p.escapedCodepoint(e);
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
        if (p.at + len > p.src.len) return error.InvalidPattern;
        const cp = std.unicode.utf8Decode(p.src[p.at..][0..len]) catch c;
        p.at += len;
        return cp;
    }
};

fn setBit(bits: *[2]u64, c: u8) void {
    bits[c / 64] |= @as(u64, 1) << @intCast(c % 64);
}

const Escaped = struct { ascii: [2]u64, negated: bool };

fn classEscape(c: u8) ?Escaped {
    const bits = switch (std.ascii.toLower(c)) {
        'd' => posixClass("digit").?,
        'w' => posixClass("word").?,
        's' => posixClass("space").?,
        'h' => posixClass("xdigit").?,
        else => return null,
    };
    return .{ .ascii = bits, .negated = std.ascii.isUpper(c) };
}

/// The ASCII bytes of a POSIX bracket class, by name.
fn posixClass(name: []const u8) ?[2]u64 {
    const Kind = enum {
        alpha,
        digit,
        alnum,
        word,
        space,
        blank,
        upper,
        lower,
        punct,
        xdigit,
        cntrl,
        print,
        graph,
    };
    const kind = std.meta.stringToEnum(Kind, name) orelse return null;
    var bits: [2]u64 = .{ 0, 0 };
    for (0..128) |i| {
        const c: u8 = @intCast(i);
        const hit = switch (kind) {
            .alpha => std.ascii.isAlphabetic(c),
            .digit => std.ascii.isDigit(c),
            .alnum => std.ascii.isAlphanumeric(c),
            .word => std.ascii.isAlphanumeric(c) or c == '_',
            .space => std.ascii.isWhitespace(c) or c == 0x0b,
            .blank => c == ' ' or c == '\t',
            .upper => std.ascii.isUpper(c),
            .lower => std.ascii.isLower(c),
            .punct => std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ',
            .xdigit => std.ascii.isHex(c),
            .cntrl => std.ascii.isControl(c),
            .print => std.ascii.isPrint(c),
            .graph => std.ascii.isPrint(c) and c != ' ',
        };
        if (hit) setBit(&bits, c);
    }
    return bits;
}

/// A match: where it starts and ends in the text.
pub const Match = struct { start: usize, end: usize };

/// How a search runs.
pub const SearchOptions = struct {
    /// Where `\G` matches; null: nowhere.
    anchor: ?usize = null,
};

/// The leftmost match in `text`, or null.
pub fn search(re: *const Regex, text: []const u8) ?Match {
    return re.searchFrom(text, 0);
}

/// The leftmost match in `text` starting at `from` or later, or null. Anchors and `\b`
/// still see the text before `from`, so a later match in the same text is found as it
/// would be in one pass.
pub fn searchFrom(re: *const Regex, text: []const u8, from: usize) ?Match {
    return re.searchCaptures(text, from, .{}, &.{});
}

/// `searchFrom`, with the groups of the match written to `groups` (as many as fit; the
/// whole match is group 0): null for a group that took no part in it.
pub fn searchCaptures(
    re: *const Regex,
    text: []const u8,
    from: usize,
    options: SearchOptions,
    groups: []?Match,
) ?Match {
    var m: Matcher = .{
        .re = re,
        .text = text,
        .whole = false,
        .anchor = options.anchor,
        .stack = @frameAddress(),
    };
    var start: usize = from;
    while (start <= text.len) : (start += 1) {
        switch (re.start) {
            .anywhere => {},
            .text_start => if (start != 0) return null,
            .anchor => {
                const at = options.anchor orelse return null;
                if (at < start or at > text.len) return null;
                start = at;
            },
        }
        if (re.prefix.len > 0) {
            start = std.mem.indexOfPos(u8, text, start, re.prefix) orelse return null;
        } else if (re.first) |set| {
            while (start < text.len and
                set[text[start] / 64] & (@as(u64, 1) << @intCast(text[start] % 64)) == 0)
            {
                start += 1;
            }
            if (start == text.len) return null;
        }
        @memset(m.caps[0 .. @as(usize, re.groups) + 1], .{ none, none });
        const k: Continuation = .{ .what = .{ .node = re.root }, .next = null };
        if (m.run(&k, start)) |end| {
            for (groups, 0..) |*g, i| {
                g.* = if (i == 0)
                    .{ .start = start, .end = end }
                else if (i <= re.groups and m.caps[i][0] != none)
                    .{ .start = m.caps[i][0], .end = m.caps[i][1] }
                else
                    null;
            }
            return .{ .start = start, .end = end };
        }
        if (m.exhausted or re.start != .anywhere) return null;
        // Begin only at the start of a UTF-8 sequence.
        while (start + 1 < text.len and text[start + 1] & 0xc0 == 0x80) start += 1;
    }
    return null;
}

/// Whether `text` matches anywhere.
pub fn isMatch(re: *const Regex, text: []const u8) bool {
    return re.search(text) != null;
}

/// Whether the whole of `text` matches.
pub fn matchesWhole(re: *const Regex, text: []const u8) bool {
    var m: Matcher = .{
        .re = re,
        .text = text,
        .whole = true,
        .anchor = null,
        .stack = @frameAddress(),
    };
    @memset(m.caps[0 .. @as(usize, re.groups) + 1], .{ none, none });
    const k: Continuation = .{ .what = .{ .node = re.root }, .next = null };
    return m.run(&k, 0) != null;
}

const none = std.math.maxInt(u32);

/// What remains to be matched: a node, the rest of a sequence, another round of a repeat,
/// the end of a group, or the end of a part matched on its own; then the rest.
const Continuation = struct {
    what: union(enum) {
        node: u32,
        rest: struct { sequence: u32, at: u32 },
        repeat: struct { index: u32, count: u32, from: usize },
        close: struct { index: u8, start: usize },
        /// A part matched on its own (a look-ahead, an atomic group): where it ends.
        accept,
        /// A look-behind's part, which must end where the look-behind is.
        end_at: usize,
    },
    next: ?*const Continuation,
};

const Matcher = struct {
    re: *const Regex,
    text: []const u8,
    /// A match must end at the end of the text.
    whole: bool,
    anchor: ?usize,
    steps: usize = 0,
    depth: usize = 0,
    /// The stack where matching began, to stop before it runs out.
    stack: usize,
    exhausted: bool = false,
    /// Where each group starts and ends, `none` for one not matched.
    caps: [max_groups + 1][2]u32 = undefined,

    const step_limit = 1_000_000;
    // shortcut: each character a match takes is a few levels of recursion (but for a
    // repeat of one character, such as `.*`, which loops), so a match that long fails at
    // the depth or stack limit; make the matcher iterative if such lines must match.
    const depth_limit = 10_000;
    /// The most stack matching uses: half of a main thread's 8 MiB, a quarter of a Zig
    /// thread's 16 MiB.
    const stack_limit = 4 << 20;

    fn save(m: *const Matcher, into: *[max_groups + 1][2]u32) void {
        const n = @as(usize, m.re.groups) + 1;
        @memcpy(into[0..n], m.caps[0..n]);
    }

    fn restore(m: *Matcher, from: *const [max_groups + 1][2]u32) void {
        const n = @as(usize, m.re.groups) + 1;
        @memcpy(m.caps[0..n], from[0..n]);
    }

    /// Matches the continuation `k` from `at`; returns where the whole match ends.
    fn run(m: *Matcher, k: ?*const Continuation, at: usize) ?usize {
        m.steps += 1;
        m.depth += 1;
        defer m.depth -= 1;
        if (m.steps > step_limit or m.depth > depth_limit or
            m.stack -| @frameAddress() > stack_limit) m.exhausted = true;
        if (m.exhausted) return null;
        const cont = k orelse return if (!m.whole or at == m.text.len) at else null;
        switch (cont.what) {
            .node => |index| return m.node(index, cont.next, at),
            .rest => |r| {
                const items = m.re.nodes[r.sequence].sequence;
                if (r.at == items.len) return m.run(cont.next, at);
                const after: Continuation = .{
                    .what = .{ .rest = .{ .sequence = r.sequence, .at = r.at + 1 } },
                    .next = cont.next,
                };
                return m.node(items[r.at], &after, at);
            },
            .repeat => |r| return m.repeat(r.index, r.count, r.from, cont.next, at),
            .close => |c| {
                const old = m.caps[c.index];
                m.caps[c.index] = .{ @intCast(c.start), @intCast(at) };
                if (m.run(cont.next, at)) |end| return end;
                m.caps[c.index] = old;
                return null;
            },
            .accept => return at,
            .end_at => |target| return if (at == target) at else null,
        }
    }

    fn node(m: *Matcher, index: u32, next: ?*const Continuation, at: usize) ?usize {
        const text = m.text;
        switch (m.re.nodes[index]) {
            .literal => |lit| {
                if (!std.mem.startsWith(u8, text[at..], lit)) return null;
                return m.run(next, at + lit.len);
            },
            .literal_fold => |lit| {
                if (text.len - at < lit.len) return null;
                if (!std.ascii.eqlIgnoreCase(text[at..][0..lit.len], lit)) return null;
                return m.run(next, at + lit.len);
            },
            .any => {
                if (at >= text.len or text[at] == '\n') return null;
                return m.run(next, at + seqLen(text, at));
            },
            .any_newline => {
                if (at >= text.len) return null;
                return m.run(next, at + seqLen(text, at));
            },
            .class => |cls| {
                if (at >= text.len) return null;
                const len = seqLen(text, at);
                if (!classMatches(cls, text[at..][0..len])) return null;
                return m.run(next, at + len);
            },
            .line_start => return if (at == 0 or text[at - 1] == '\n') m.run(next, at) else null,
            .line_end => return if (at == text.len or text[at] == '\n') m.run(next, at) else null,
            .text_start => return if (at == 0) m.run(next, at) else null,
            .text_end => return if (at == text.len) m.run(next, at) else null,
            .text_end_newline => {
                const ok = at == text.len or (at + 1 == text.len and text[at] == '\n');
                return if (ok) m.run(next, at) else null;
            },
            .anchor => return if (m.anchor == at) m.run(next, at) else null,
            .word_boundary, .not_word_boundary => {
                const before = at > 0 and isWord(text[at - 1]);
                const after = at < text.len and isWord(text[at]);
                const want = m.re.nodes[index] == .word_boundary;
                return if ((before != after) == want) m.run(next, at) else null;
            },
            .sequence => {
                const k: Continuation = .{
                    .what = .{ .rest = .{ .sequence = index, .at = 0 } },
                    .next = next,
                };
                return m.run(&k, at);
            },
            .alternation => |branches| {
                for (branches) |b| {
                    const kb: Continuation = .{ .what = .{ .node = b }, .next = next };
                    if (m.run(&kb, at)) |end| return end;
                    if (m.exhausted) return null;
                }
                return null;
            },
            .repeat => {
                if (m.charRun(index, at)) |chars| return m.repeatChars(index, chars, next, at);
                return m.repeat(index, 0, std.math.maxInt(usize), next, at);
            },
            .group => |g| {
                const close: Continuation = .{
                    .what = .{ .close = .{ .index = g.index, .start = at } },
                    .next = next,
                };
                const inner: Continuation = .{ .what = .{ .node = g.node }, .next = &close };
                return m.run(&inner, at);
            },
            .backref => |b| {
                const span = m.caps[b.index];
                if (span[0] == none) return null;
                const captured = text[span[0]..span[1]];

                if (text.len - at < captured.len) return null;
                const here = text[at..][0..captured.len];
                const same = if (b.fold)
                    std.ascii.eqlIgnoreCase(here, captured)
                else
                    std.mem.eql(u8, here, captured);
                return if (same) m.run(next, at + captured.len) else null;
            },
            .look => |l| return m.look(l, next, at),
            .atomic => |inner| return m.atomic(inner, next, at),
        }
    }

    // Each its own frame, so that the groups it saves take no room in every other frame.
    noinline fn look(m: *Matcher, l: LookNode, next: ?*const Continuation, at: usize) ?usize {
        const text = m.text;
        var saved: [max_groups + 1][2]u32 = undefined;
        m.save(&saved);
        var matched = false;
        if (!l.behind) {
            const accept: Continuation = .{ .what = .accept, .next = null };
            const inner: Continuation = .{ .what = .{ .node = l.node }, .next = &accept };
            matched = m.run(&inner, at) != null;
        } else {
            const end: Continuation = .{ .what = .{ .end_at = at }, .next = null };
            const inner: Continuation = .{ .what = .{ .node = l.node }, .next = &end };
            var n = l.min;
            while (n <= l.max) : (n += 1) {
                const from = stepBack(text, at, n) orelse break;
                if (m.run(&inner, from) != null) {
                    matched = true;
                    break;
                }
            }
        }
        if (m.exhausted) return null;
        if (matched == l.negate) {
            m.restore(&saved);
            return null;
        }
        if (l.negate) m.restore(&saved);
        if (m.run(next, at)) |end| return end;
        m.restore(&saved);
        return null;
    }

    noinline fn atomic(m: *Matcher, inner: u32, next: ?*const Continuation, at: usize) ?usize {
        var saved: [max_groups + 1][2]u32 = undefined;
        m.save(&saved);
        const accept: Continuation = .{ .what = .accept, .next = null };
        const part: Continuation = .{ .what = .{ .node = inner }, .next = &accept };
        const end = m.run(&part, at) orelse {
            m.restore(&saved);
            return null;
        };
        if (m.run(next, end)) |e| return e;
        m.restore(&saved);
        return null;
    }

    /// How many characters from `at` the repeat `index` of one character (`.*`, `[^"]+`)
    /// takes at most, and where they end; found in a loop rather than a recursion each.
    /// Null for a repeat of more than one character, or text there that is not UTF-8.
    fn charRun(m: *Matcher, index: u32, at: usize) ?CharRun {
        const r = m.re.nodes[index].repeat;
        const text = m.text;
        switch (m.re.nodes[r.node]) {
            .any, .any_newline, .class => {},
            .literal, .literal_fold => |l| if (l.len != 1) return null,
            else => return null,
        }
        var count: u32 = 0;
        var pos = at;
        while (pos < text.len and (r.max == null or count < r.max.?)) {
            const len = seqLen(text, pos);
            if (text[pos] >= 0x80) {
                const want = std.unicode.utf8ByteSequenceLength(text[pos]) catch return null;
                if (len != want) return null;
                for (text[pos + 1 ..][0 .. len - 1]) |c| if (c & 0xc0 != 0x80) return null;
            }
            const hit = switch (m.re.nodes[r.node]) {
                .any => text[pos] != '\n',
                .any_newline => true,
                .class => |cls| classMatches(cls, text[pos..][0..len]),
                .literal => |l| text[pos] == l[0],
                .literal_fold => |l| std.ascii.toLower(text[pos]) == l[0],
                else => unreachable,
            };
            if (!hit) break;
            count += 1;
            pos += len;
            m.steps += 1;
        }
        return .{ .count = count, .end = pos };
    }

    /// The repeat `index` of one character, which can take `chars`: what follows, from
    /// each number of them in the order greed decides.
    fn repeatChars(
        m: *Matcher,
        index: u32,
        chars: CharRun,
        next: ?*const Continuation,
        at: usize,
    ) ?usize {
        const r = m.re.nodes[index].repeat;
        if (chars.count < r.min) return null;
        if (r.lazy) {
            var n: u32 = 0;
            var pos = at;
            while (true) : (n += 1) {
                if (n >= r.min) if (m.run(next, pos)) |end| return end;
                if (m.exhausted or n == chars.count) return null;
                pos += seqLen(m.text, pos);
            }
        }
        var n = chars.count;
        var pos = chars.end;
        while (true) : (n -= 1) {
            if (m.run(next, pos)) |end| return end;
            if (m.exhausted or n == r.min) return null;
            pos = stepBack(m.text, pos, 1).?;
        }
    }

    /// `count` rounds of the repeat `index` matched, the last ending at `at` (having
    /// started at `from`): another round, or what follows, in the order greed decides.
    fn repeat(
        m: *Matcher,
        index: u32,
        count: u32,
        from: usize,
        next: ?*const Continuation,
        at: usize,
    ) ?usize {
        const r = m.re.nodes[index].repeat;
        // A round that matched nothing ends the repeat: going round again would loop.
        if (count > 0 and at == from and count > r.min) return null;
        const can_stop = count >= r.min;
        const can_go = r.max == null or count < r.max.?;
        if (r.lazy and can_stop) {
            if (m.run(next, at)) |end| return end;
        }
        if (can_go) {
            const again: Continuation = .{
                .what = .{ .repeat = .{ .index = index, .count = count + 1, .from = at } },
                .next = next,
            };
            const round: Continuation = .{ .what = .{ .node = r.node }, .next = &again };
            if (m.run(&round, at)) |end| return end;
        }
        if (!r.lazy and can_stop) return m.run(next, at);
        return null;
    }
};

/// The position `n` codepoints before `at`, or null past the start.
fn stepBack(text: []const u8, at: usize, n: u32) ?usize {
    var i = at;
    var left = n;
    while (left > 0) : (left -= 1) {
        if (i == 0) return null;
        i -= 1;
        while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    }
    return i;
}

fn seqLen(text: []const u8, at: usize) usize {
    const len = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
    return @min(len, text.len - at);
}

fn classMatches(cls: Class, bytes: []const u8) bool {
    // A sequence the text cuts short is shorter than its first byte says.
    const whole = bytes.len == (std.unicode.utf8ByteSequenceLength(bytes[0]) catch 1);
    const cp: u21 = if (bytes.len == 1)
        bytes[0]
    else if (!whole)
        0xfffd
    else
        std.unicode.utf8Decode(bytes) catch 0xfffd;
    var hit = false;
    if (cp < 128) {
        hit = cls.ascii[cp / 64] & (@as(u64, 1) << @intCast(cp % 64)) != 0;
    } else {
        for (cls.ranges) |r| if (cp >= r[0] and cp <= r[1]) {
            hit = true;
        };
    }
    return hit != cls.negated;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const testing = std.testing;

fn expectSearch(pattern: []const u8, text: []const u8, expected: ?[]const u8) !void {
    var re = try compile(testing.allocator, pattern);
    defer re.deinit(testing.allocator);
    const got = re.search(text);
    if (expected) |e| {
        const m = got orelse {
            std.debug.print("/{s}/ did not match \"{s}\"\n", .{ pattern, text });
            return error.TestUnexpectedResult;
        };
        try testing.expectEqualStrings(e, text[m.start..m.end]);
    } else if (got) |m| {
        std.debug.print("/{s}/ matched \"{s}\" unexpectedly\n", .{ pattern, text[m.start..m.end] });
        return error.TestUnexpectedResult;
    }
}

test "a pattern nested deeper than anyone writes is refused, not followed off the stack" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "(?:", "(?=", "(?>", "(?i:" }) |open| {
        const pattern = try gpa.alloc(u8, 400_000);
        defer gpa.free(pattern);
        for (pattern, 0..) |*c, i| c.* = open[i % open.len];
        try testing.expectError(error.InvalidPattern, compile(gpa, pattern));
    }
}

test "literals, classes, anchors" {
    try expectSearch("abc", "xxabcxx", "abc");
    try expectSearch("a.c", "abc", "abc");
    try expectSearch("[0-9]+ms", "ready in 42ms!", "42ms");
    try expectSearch("\\d{2,3}", "a1234", "123");
    try expectSearch("^ready", "not ready", null);
    try expectSearch("^ready", "x\nready", "ready");
    try expectSearch("done$", "done\nmore", "done");
    try expectSearch("[^ ]+", "  word ", "word");
    try expectSearch("\\bcat\\b", "concat cat", "cat");
    try expectSearch("\\$ $", "prompt$ ", "$ ");
    try expectSearch("[ä-ü]+", "xäöüx", "äöü");
}

test "groups, alternation, quantifiers" {
    try expectSearch("(ab)+", "xababab", "ababab");
    try expectSearch("colou?r", "the color", "color");
    try expectSearch("(cat|dog)s", "dogs", "dogs");
    try expectSearch("a(b|c)*d", "abcbcd", "abcbcd");
    try expectSearch("<.+>", "<a><b>", "<a><b>");
    try expectSearch("<.+?>", "<a><b>", "<a>");
    try expectSearch("x{3}", "xxxx", "xxx");
    try expectSearch("(?:ab){2,}", "abababx", "ababab");
    try expectSearch("(a|ab)(c|bcd)", "abcd", "abcd");
}

test "Oniguruma's syntax, as grammars use it" {
    try expectSearch("\\h+", "x0fAz", "0fA");
    try expectSearch("[[:alpha:]_][[:alnum:]_]*", "1 foo_2", "foo_2");
    try expectSearch("(?i)select", "SeLeCt *", "SeLeCt");
    try expectSearch("(?i:a)b", "Ab AB", "Ab");
    try expectSearch("(a(?i)b)c", "aBc", "aBc");
    try expectSearch("(a(?i)b)c", "aBC", null);
    try expectSearch("(?x) a \\  b # comment\n c", "a bc", "a bc");
    try expectSearch("foo(?=bar)", "foobaz foobar", "foo");
    try expectSearch("foo(?!bar)", "foobar foobaz", "foo");
    try expectSearch("(?<=\\$)\\w+", "a $b", "b");
    try expectSearch("(?<!\\.)\\b\\d+", "1.5 7", "1");
    try expectSearch("(?<=ab|c)d", "abd", "d");
    try expectSearch("(['\"]).*?\\1", "say 'it\"s' ok", "'it\"s'");
    try expectSearch("(?<q>[ab])\\k<q>", "abba", "bb");
    try expectSearch("(?=(?<q>`+))\\k<q>x", "a``x", "``x");
    try expectSearch("a(?=(b)\\1)", "abb", "a");
    // Where a match can start, folded and beyond ASCII.
    try expectSearch("(?i)[a-c]x", "zBx", "Bx");
    try expectSearch("[\\x{80}-\\x{10ffff}]+", "a\xbfb", "\xbf");
    try expectSearch("(?:\\b|x)y", "zxy", "xy");
    try expectSearch("a*+a", "aaaa", null);
    try expectSearch("(?>a|ab)c", "abc", null);
    try expectSearch("\\Aab", "ab ab", "ab");
    try expectSearch("ab\\z", "ab ab", "ab");
    try expectSearch("ab\\Z", "ab\n", "ab");
    try expectSearch("\\Bb", "ab b", "b");
    try expectSearch("\\x41\\x{263a}\\u00e9", "A☺é", "A☺é");
    try expectSearch("a{,2}", "aaa", "aa");
    try expectSearch("a{x}", "a{x}", "a{x}");
    try expectSearch("(?#note)x", "x", "x");
    try expectSearch("(?m)a.b", "a\nb", "a\nb");
    try expectSearch("[\\w-]+", "a-b c", "a-b");
    try expectSearch("[^\\]]+", "ab]", "ab");
}

test searchCaptures {
    var re = try compile(testing.allocator, "(\\w+)(?:=(\\d+))?(x)?");
    defer re.deinit(testing.allocator);
    var groups: [4]?Match = undefined;
    const m = re.searchCaptures("  key=42", 0, .{}, &groups).?;
    try testing.expectEqual(Match{ .start = 2, .end = 8 }, m);
    try testing.expectEqual(Match{ .start = 2, .end = 5 }, groups[1].?);
    try testing.expectEqual(Match{ .start = 6, .end = 8 }, groups[2].?);
    try testing.expectEqual(null, groups[3]);
    // `\G` matches where the search is anchored, and only there.
    var g = try compile(testing.allocator, "\\G\\d");
    defer g.deinit(testing.allocator);
    try testing.expectEqual(null, g.searchCaptures("a1 2", 0, .{}, &.{}));
    try testing.expectEqual(Match{ .start = 3, .end = 4 }, g.searchCaptures("a1 2", 0, .{
        .anchor = 3,
    }, &.{}).?);
}

test searchFrom {
    var re = try compile(testing.allocator, "\\bab");
    defer re.deinit(testing.allocator);
    // From inside "xab", the boundary before "ab" is still not one.
    try testing.expectEqual(Match{ .start = 5, .end = 7 }, re.searchFrom("xab, ab", 1).?);
    try testing.expectEqual(null, re.searchFrom("xab, ab", 6));
}

test matchesWhole {
    var re = try compile(testing.allocator, "[a-z]+(-[a-z]+)*");
    defer re.deinit(testing.allocator);
    try testing.expect(re.matchesWhole("termancy-record"));
    try testing.expect(!re.matchesWhole("termancy-"));
    try testing.expect(!re.matchesWhole("termancy cli"));
}

test "bad patterns, unsupported ones, and a pathological one ends" {
    for ([_][]const u8{
        "(",           "a)",       "[a",    "*a",     "x{3,1}",  "\\",  "\\p{L}",
        "[a-z&&[^b]]", "(?<=a+)b", "\\2()", "\\k<x>", "(?(1)a)", "\\K", "[[a]]",
    }) |bad| {
        if (compile(testing.allocator, bad)) |ok| {
            var re = ok;
            re.deinit(testing.allocator);
            std.debug.print("/{s}/ compiled\n", .{bad});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.InvalidPattern, err);
    }
    var re = try compile(testing.allocator, "(a*)*b");
    defer re.deinit(testing.allocator);
    try testing.expect(re.search("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") == null);
}

test "long lines and long patterns" {
    const xs: [40_000]u8 = @splat('x');
    const line = xs ++ "!";
    try expectSearch(".*!", line, line);
    // A sequence of more items than once fit on the stack.
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(testing.allocator);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..100) |_| {
        try pattern.appendSlice(testing.allocator, "a\\d");
        try text.appendSlice(testing.allocator, "a1");
    }
    try expectSearch(pattern.items, text.items, text.items);
    // Deep backtracking through groups, lookaround and atomic groups on a long line ends
    // at the depth limit, not past the end of the stack.
    const long: [60_000]u8 = @splat('a');
    for ([_][]const u8{ "(?>(a)|b)*c", "(?:(?=a)(a))*c", "((a)(?<=a))*?c" }) |deep| {
        var re = try compile(testing.allocator, deep);
        defer re.deinit(testing.allocator);
        try testing.expect(re.search(&long) == null);
    }
}
