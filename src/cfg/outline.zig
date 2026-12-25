//! What is where in a document's text, for editors: each key with its exact place and its
//! value's, and what could be typed at an offset. Unlike `locate` and the formats' `spans`
//! it reads text that does not parse, as a file being typed does not: each line, bracket,
//! or block that makes sense by itself counts, and the rest is passed over.
//!
//! Where a document does parse, the keys are those `spans` finds (`fuzz.zig` compares them).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Format = @import("format.zig").Format;
const bomLength = @import("format.zig").bomLength;
const nestedPath = @import("dotenv.zig").nestedPath;
const path = @import("path.zig");

/// Part of the text, by byte offsets.
pub const Range = struct {
    start: usize,
    end: usize,

    fn holds(range: Range, offset: usize) bool {
        return range.start <= offset and offset <= range.end;
    }
};

/// A key path, by its segments; a list's elements by their index, as text.
pub const Path = []const []const u8;

/// A key, or an element of a list written in brackets or with dashes.
pub const Entry = struct {
    path: Path,
    /// The key, quotes included; a table's header; an element: its value.
    key: Range,
    /// The value, when it is written after its key and not in lines of its own.
    value: ?Range = null,
};

/// What could be typed at an offset.
pub const Cursor = struct {
    /// A key of this table.
    table: ?Path = null,
    /// The value of this key.
    value: ?Path = null,
    /// The name of a table, in a TOML or INI header with this many brackets.
    header: u2 = 0,
    /// What is there already, quotes included, or nothing.
    word: Range,
    /// A separator follows the word, so it is a whole key.
    separated: bool = false,
};

/// What `read` found.
pub const Outline = struct {
    entries: []const Entry,
    /// Null in a comment, and where nothing can be.
    cursor: ?Cursor,
};

/// Containers nested deeper than this are passed over.
const max_depth = 128;

/// Reads `source`, and what can be typed at `offset`, when it is given. Formats without
/// places (CSV, property lists) have no entries.
pub fn read(
    arena: Allocator,
    format: Format,
    source: []const u8,
    offset: ?usize,
) Allocator.Error!Outline {
    var reader: Reader = .{ .arena = arena, .format = format, .source = source, .offset = offset };
    const start = bomLength(source);
    switch (format) {
        .json, .jsonc, .zon => _ = try reader.flow(start, &.{}),
        .toml, .ini, .dotenv => try reader.lines(start),
        .yaml => try reader.yaml(start),
        .hcl, .kdl => _ = try reader.block(start, &.{}, 0),
        .csv, .tsv, .plist => {},
    }
    return .{ .entries = reader.entries.items, .cursor = reader.cursor };
}

const Reader = struct {
    arena: Allocator,
    format: Format,
    source: []const u8,
    /// Where the cursor is; null once `cursor` is known, or known to be none.
    offset: ?usize,
    cursor: ?Cursor = null,
    entries: std.ArrayList(Entry) = .empty,

    /// Settles the cursor, when it is in `range`.
    fn at(r: *Reader, range: Range, what: ?Cursor) void {
        const offset = r.offset orelse return;
        if (!range.holds(offset)) return;
        r.offset = null;
        r.cursor = what;
        // Among the blanks around a word, there is nothing yet.
        if (r.cursor) |*c| if (!c.word.holds(offset)) {
            c.word = .{ .start = offset, .end = offset };
        };
    }

    /// The cursor where there is nothing yet.
    fn gap(r: *const Reader) Range {
        const offset = r.offset orelse 0;
        return .{ .start = offset, .end = offset };
    }

    fn add(r: *Reader, entry: Entry) Allocator.Error!usize {
        try r.entries.append(r.arena, entry);
        return r.entries.items.len - 1;
    }

    fn under(r: *Reader, base: Path, more: Path) Allocator.Error!Path {
        return std.mem.concat(r.arena, []const u8, &.{ base, more });
    }

    fn element(r: *Reader, base: Path, index: usize) Allocator.Error!Path {
        return r.under(base, &.{try std.fmt.allocPrint(r.arena, "{d}", .{index})});
    }

    fn peek(r: *const Reader, i: usize) u8 {
        return if (i < r.source.len) r.source[i] else 0;
    }

    fn startsWith(r: *const Reader, i: usize, text: []const u8) bool {
        return std.mem.startsWith(u8, r.source[@min(i, r.source.len)..], text);
    }

    fn lineEnd(r: *const Reader, i: usize) usize {
        return std.mem.findScalarPos(u8, r.source, i, '\n') orelse r.source.len;
    }

    fn skipBlank(r: *const Reader, from: usize) usize {
        var i = from;
        while (r.peek(i) == ' ' or r.peek(i) == '\t') i += 1;
        return i;
    }

    /// The end of the range without the blanks at its end.
    fn trimEnd(r: *const Reader, start: usize, end: usize) usize {
        return start + std.mem.trimEnd(u8, r.source[start..end], " \t\r").len;
    }

    /// Where the comment that starts at `i` ends, if one does.
    fn comment(r: *const Reader, i: usize) ?usize {
        const hash = switch (r.format) {
            .toml, .yaml, .hcl, .ini, .dotenv => true,
            else => false,
        };
        const slashes = switch (r.format) {
            .jsonc, .zon, .hcl, .kdl => true,
            else => false,
        };
        if (hash and r.peek(i) == '#') return r.lineEnd(i);
        if (r.format == .ini and r.peek(i) == ';') return r.lineEnd(i);
        if (slashes and r.startsWith(i, "//")) return r.lineEnd(i);
        if (slashes and r.format != .zon and r.startsWith(i, "/*")) {
            const end = std.mem.findPos(u8, r.source, i + 2, "*/") orelse return r.source.len;
            return end + 2;
        }
        return null;
    }

    /// Where the quoted text at `i` ends, after its quote. One that is not closed ends
    /// with its line.
    fn quoted(r: *const Reader, i: usize) usize {
        const quote = r.source[i];
        const three: []const u8 = if (quote == '"') "\"\"\"" else "'''";
        if ((r.format == .toml or r.format == .kdl) and r.startsWith(i, three)) {
            var k = i + 3;
            while (k < r.source.len) : (k += 1) {
                if (r.source[k] == '\\' and quote == '"') {
                    k += 1;
                } else if (r.startsWith(k, three)) {
                    k += 3;
                    // Up to two more quotes are the text's.
                    while (r.peek(k) == quote) k += 1;
                    return k;
                }
            }
            return r.source.len;
        }
        const literal = quote == '\'' and r.format != .kdl;
        const spans_lines = r.format == .yaml or r.format == .dotenv or r.format == .kdl;
        var line_end: ?usize = null;
        var k = i + 1;
        while (k < r.source.len) : (k += 1) switch (r.source[k]) {
            '\\' => if (!literal) {
                k += 1;
            },
            '\n' => {
                if (!spans_lines) return k;
                line_end = line_end orelse k;
                // A quote that was not closed: the next line is one by itself.
                if (r.looksLikeKey(k + 1)) return line_end.?;
            },
            else => |c| if (c == quote) {
                // In YAML, two are one of the text's.
                if (literal and r.format == .yaml and r.peek(k + 1) == quote) {
                    k += 1;
                } else return k + 1;
            },
        };
        return line_end orelse r.source.len;
    }

    /// Whether the line at `i` begins with a key and its separator.
    fn looksLikeKey(r: *const Reader, i: usize) bool {
        var k = r.skipBlank(i);
        const start = k;
        while (isWordByte(r.peek(k)) or r.peek(k) == '.') k += 1;
        if (k == start) return false;
        k = r.skipBlank(k);
        return if (r.format == .yaml)
            r.peek(k) == ':' and std.ascii.isWhitespace(r.peek(k + 1))
        else
            r.peek(k) == '=';
    }

    /// The text a key's token stands for.
    fn name(r: *Reader, range: Range) Allocator.Error![]const u8 {
        var text = r.source[range.start..range.end];
        if (r.format == .zon) {
            text = std.mem.cutPrefix(u8, text, ".") orelse text;
            text = std.mem.cutPrefix(u8, text, "@") orelse text;
        }
        if (text.len == 0) return text;
        if (text[0] == '"' or (text[0] == '\'' and r.format == .yaml)) {
            const parsed = switch (r.format) {
                .yaml, .zon => r.format.parse(r.arena, text, null),
                .toml => toml: {
                    const source = try std.mem.concat(r.arena, u8, &.{ "k=", text });
                    break :toml r.format.parse(r.arena, source, null);
                },
                else => Format.parse(.json, r.arena, text, null),
            };
            if (parsed) |value| {
                const string = if (value == .table) value.table.get("k") else value;
                if (string) |written| if (written == .string) return written.string;
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        if (text[0] == '"' or text[0] == '\'') {
            const closed = text.len > 1 and text[text.len - 1] == text[0];
            return text[1 .. text.len - @intFromBool(closed)];
        }
        return text;
    }

    // Brackets: JSON, ZON, and the lists and tables the other formats write in a line.

    const Bracket = struct {
        path: Path,
        /// Whether it holds elements rather than keys; null until a ZON literal's first key.
        list: ?bool,
        /// How many elements there were.
        index: usize = 0,
        /// The entry it is the value of.
        entry: ?usize,
        /// Text that is a key when a separator follows, and an element if not.
        last: ?Range = null,
        /// The key a value is expected for.
        pending: ?usize = null,
        /// There was a value, and no comma since.
        ended: bool = false,
    };

    /// Reads the bracket at `start` and what is in it, the value of the key `base`; returns
    /// where it ends. With a whole document, what is before it and after it too.
    fn flow(r: *Reader, start: usize, base: Path) Allocator.Error!usize {
        var stack: std.ArrayList(Bracket) = .empty;
        const root: ?usize = if (base.len > 0) r.entries.items.len - 1 else null;
        var i = start;
        // Where what was read last ends: from there to the next is a gap.
        var from = start;
        while (i < r.source.len) {
            const c = r.source[i];
            if (c == '\n' and stack.items.len > 0 and r.format == .toml and
                r.nextStatement(i + 1))
            {
                break;
            }
            if (std.ascii.isWhitespace(c)) {
                i += 1;
                continue;
            }
            const depth = stack.items.len;
            const top: ?*Bracket = if (depth > 0) &stack.items[depth - 1] else null;
            if (r.comment(i)) |end| if (r.format != .yaml or i == 0 or
                std.ascii.isWhitespace(r.source[i - 1]))
            {
                r.at(.{ .start = from, .end = i }, try r.inside(top, r.gap()));
                r.at(.{ .start = i, .end = end }, null);
                i = end;
                from = end;
                continue;
            };
            const opens = c == '{' or c == '[' or (c == '.' and r.peek(i + 1) == '{');
            const word_end = if (opens) i else r.token(i);
            if (word_end > i) {
                const word: Range = .{ .start = i, .end = word_end };
                r.at(.{ .start = from, .end = i -| 1 }, try r.inside(top, r.gap()));
                var here = try r.inside(top, word);
                if (here) |*h| h.separated = r.separator(r.skipBlank(word_end));
                r.at(word, here);
                if (top) |t| {
                    if (t.pending) |entry| {
                        r.entries.items[entry].value = word;
                        t.pending = null;
                        t.ended = true;
                    } else {
                        t.last = word;
                    }
                }
                i = word_end;
                from = i;
                continue;
            }
            r.at(.{ .start = from, .end = i }, try r.inside(top, r.gap()));
            if (opens) {
                const len: usize = if (c == '.') 2 else 1;
                var entry: ?usize = root;
                var here = base;
                if (top) |t| {
                    here = t.path;
                    entry = t.pending;
                    if (entry) |e| {
                        here = r.entries.items[e].path;
                    } else if (t.list != false) {} else entry = null;
                    if (t.pending == null and t.list != false) {
                        here = try r.element(t.path, t.index);
                        entry = try r.add(.{ .path = here, .key = .{ .start = i, .end = i } });
                        t.index += 1;
                    }
                    t.pending = null;
                    t.last = null;
                    t.ended = true;
                }
                if (stack.items.len == max_depth) return r.source.len;
                const list: ?bool = if (c == '[') true else if (c == '{') false else null;
                try stack.append(r.arena, .{ .path = here, .list = list, .entry = entry });
                if (entry) |e| r.entries.items[e].value = .{ .start = i, .end = i + len };
                i += len;
            } else if (c == '}' or c == ']') {
                i += 1;
                if (stack.items.len == 0) return i;
                try r.finish(top.?);
                const closed = stack.pop().?;
                if (closed.entry) |e| {
                    const value: Range = .{ .start = r.entries.items[e].value.?.start, .end = i };
                    r.entries.items[e].value = value;
                    if (r.entries.items[e].key.start == value.start) r.entries.items[e].key = value;
                }
                // Right after it, there is nothing to type.
                if (r.offset == i) r.offset = null;
                if (stack.items.len == 0 and (base.len > 0 or r.format == .yaml)) return i;
            } else if (r.separator(i)) {
                i += 1;
                if (top) |t| if (t.last) |key| {
                    t.last = null;
                    if (t.list == null) t.list = false;
                    if (t.list == false) t.pending = try r.add(.{
                        .path = try r.under(t.path, try r.keyPath(key)),
                        .key = key,
                    });
                };
            } else {
                // A comma, or what no document has.
                i += 1;
                if (top) |t| if (c == ',') {
                    try r.finish(t);
                    t.ended = false;
                    t.pending = null;
                };
            }
            from = i;
        }
        // Not closed: up to here it is what it is.
        const depth = stack.items.len;
        const top: ?*Bracket = if (depth > 0) &stack.items[depth - 1] else null;
        r.at(.{ .start = from, .end = i }, try r.inside(top, r.gap()));
        for (stack.items) |*bracket| {
            try r.finish(bracket);
            if (bracket.entry) |e| r.entries.items[e].value.?.end = i;
        }
        return i;
    }

    /// Whether a TOML line at `i` is the next statement, after a bracket left open.
    fn nextStatement(r: *const Reader, i: usize) bool {
        if (r.looksLikeKey(i)) return true;
        const line = std.mem.trim(u8, r.source[i..r.lineEnd(i)], " \t\r");
        const inner = std.mem.trimStart(u8, line, "[");
        return inner.len < line.len and inner.len > 0 and
            (std.ascii.isAlphabetic(inner[0]) or inner[0] == '_') and
            std.mem.endsWith(u8, line, "]") and std.mem.findScalar(u8, line, ',') == null;
    }

    /// Makes an element of a bracket's last text, when it is no key.
    fn finish(r: *Reader, bracket: *Bracket) Allocator.Error!void {
        const last = bracket.last orelse return;
        bracket.last = null;
        if (bracket.list == false) return;
        _ = try r.add(.{
            .path = try r.element(bracket.path, bracket.index),
            .key = last,
            .value = last,
        });
        bracket.index += 1;
    }

    /// What can be typed in a bracket, as it was read so far.
    fn inside(r: *Reader, bracket: ?*const Bracket, word: Range) Allocator.Error!?Cursor {
        const b = bracket orelse return null;
        if (r.offset == null) return null;
        if (b.pending) |entry| return .{ .value = r.entries.items[entry].path, .word = word };
        if (b.ended or b.last != null) return null;
        return .{
            .table = if (b.list == true) null else b.path,
            .value = if (b.list == false) null else try r.element(b.path, b.index),
            .word = word,
        };
    }

    /// Where the word or quoted text at `i` ends; `i` when there is none.
    fn token(r: *const Reader, i: usize) usize {
        const c = r.source[i];
        const single = r.format != .json and r.format != .jsonc;
        if (c == '"' or (c == '\'' and single)) return r.quoted(i);
        if (r.format == .zon and r.startsWith(i, ".@\"")) return r.quoted(i + 2);
        if (r.format == .zon and r.startsWith(i, "\\\\")) return r.lineEnd(i);
        var k = i;
        while (k < r.source.len) : (k += 1) {
            const b = r.source[k];
            if (std.ascii.isWhitespace(b) or r.separator(k)) break;
            if (std.mem.findScalar(u8, ",[]{}\"", b) != null) break;
            if (r.format != .yaml and r.comment(k) != null) break;
        }
        // Words with spaces between them are one text in YAML.
        if (r.format == .yaml and k > i and (r.peek(k) == ' ')) {
            const next = r.skipBlank(k);
            const more = r.peek(next);
            if (more != 0 and std.mem.findScalar(u8, ",[]{}\"'#\r\n", more) == null and
                !r.separator(next)) return r.token(next);
        }
        return k;
    }

    fn separator(r: *const Reader, i: usize) bool {
        const c = r.peek(i);
        return switch (r.format) {
            .json, .jsonc => c == ':',
            // `a:1` is one word, and `"a":1` a key and its value.
            .yaml => c == ':' and (i + 1 >= r.source.len or
                std.ascii.isWhitespace(r.source[i + 1]) or
                std.mem.findScalar(u8, ",[]{}", r.source[i + 1]) != null or
                (i > 0 and (r.source[i - 1] == '"' or r.source[i - 1] == '\''))),
            .hcl => c == '=' or c == ':',
            else => c == '=',
        };
    }

    /// The segments of a key: in TOML, `a.b` is two.
    fn keyPath(r: *Reader, key: Range) Allocator.Error!Path {
        if (r.format == .toml) {
            if (try r.dotted(r.source[key.start..key.end])) |segments| return segments;
        }
        return r.arena.dupe([]const u8, &.{try r.name(key)});
    }

    /// A dotted key's segments, blanks around them dropped; null when it is none.
    fn dotted(r: *Reader, text: []const u8) Allocator.Error!?Path {
        var segments: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (true) {
            while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
            const start = i;
            if (i < text.len and (text[i] == '"' or text[i] == '\'')) {
                const quote = text[i];
                i += 1;
                while (i < text.len and text[i] != quote) : (i += 1) {
                    if (text[i] == '\\' and quote == '"') i += 1;
                }
                i = @min(i + 1, text.len);
            } else while (i < text.len and text[i] != '.') i += 1;
            const from = @intFromPtr(text.ptr) - @intFromPtr(r.source.ptr) + start;
            const end = r.trimEnd(from, from + i - start);
            if (end == from) return null;
            try segments.append(r.arena, try r.name(.{ .start = from, .end = end }));
            while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
            if (i == text.len) return segments.items;
            if (text[i] != '.') return null;
            i += 1;
        }
    }

    // Lines: TOML, INI, and dotenv.

    fn lines(r: *Reader, start: usize) Allocator.Error!void {
        var section: Path = &.{};
        // How many tables each array of tables has, by its path.
        var arrays: std.StringHashMapUnmanaged(usize) = .empty;
        var i = start;
        while (i <= r.source.len) {
            const line = i;
            i = r.skipBlank(i);
            const end = r.trimEnd(line, r.lineEnd(line));
            if (i >= end) {
                r.at(.{ .start = line, .end = r.lineEnd(line) }, .{
                    .table = section,
                    .word = r.gap(),
                });
                i = r.lineEnd(line) + 1;
                continue;
            }
            r.at(.{ .start = line, .end = i -| 1 }, null);
            if (r.comment(i)) |_| {
                r.at(.{ .start = i, .end = r.lineEnd(i) }, null);
            } else if (r.source[i] == '[' and r.format != .dotenv) {
                section = try r.header(i, end, &arrays);
            } else {
                i = try r.statement(i, end, section);
            }
            i = r.lineEnd(i) + 1;
        }
    }

    /// Reads a `[table]` or `[[array of tables]]` header; the path of the table it begins.
    fn header(
        r: *Reader,
        start: usize,
        end: usize,
        arrays: *std.StringHashMapUnmanaged(usize),
    ) Allocator.Error!Path {
        const double = r.format == .toml and r.peek(start + 1) == '[';
        const brackets: u2 = if (double) 2 else 1;
        var i = start + brackets;
        while (i < end and r.source[i] != ']') {
            i = if (r.source[i] == '"' or r.source[i] == '\'') @min(end, r.quoted(i)) else i + 1;
        }
        const inner = @min(i, r.skipBlank(start + brackets));
        const word: Range = .{ .start = inner, .end = @max(r.trimEnd(start, i), inner) };
        r.at(.{ .start = start + brackets, .end = i }, .{ .header = brackets, .word = word });
        r.at(.{ .start = start, .end = r.lineEnd(start) }, null);
        const close = @min(end, if (double and r.peek(i + 1) == ']') i + 2 else i + 1);
        const written = r.source[word.start..word.end];
        const segments = switch (r.format) {
            .toml => try r.dotted(written),
            else => path.split(r.arena, written) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPath => null,
            },
        } orelse return &.{};
        // A header below an array of tables is in its last.
        var full: std.ArrayList([]const u8) = .empty;
        var key: std.ArrayList(u8) = .empty;
        for (segments, 0..) |segment, k| {
            try full.append(r.arena, segment);
            try key.appendSlice(r.arena, segment);
            try key.append(r.arena, 0);
            if (double and k + 1 == segments.len) {
                const count = try arrays.getOrPut(r.arena, try r.arena.dupe(u8, key.items));
                count.value_ptr.* = if (count.found_existing) count.value_ptr.* + 1 else 1;
            }
            const count = arrays.get(key.items) orelse continue;
            const index = try std.fmt.allocPrint(r.arena, "{d}", .{count - 1});
            try full.append(r.arena, index);
            try key.appendSlice(r.arena, index);
            try key.append(r.arena, 0);
        }
        _ = try r.add(.{ .path = full.items, .key = .{ .start = start, .end = close } });
        return full.items;
    }

    /// Reads a `key = value` line; where its value ends, which may be lines below.
    fn statement(r: *Reader, start: usize, end: usize, section: Path) Allocator.Error!usize {
        var key_start = start;
        if (r.format == .dotenv and r.startsWith(start, "export ")) {
            key_start = r.skipBlank(start + "export ".len);
        }
        var i = key_start;
        while (i < end) {
            const c = r.source[i];
            if (c == '=' or (c == ':' and r.format == .ini)) break;
            if (r.format == .toml and (c == '"' or c == '\'')) {
                i = @min(end, r.quoted(i));
            } else i += 1;
        }
        const key: Range = .{ .start = key_start, .end = @max(key_start, r.trimEnd(start, i)) };
        const has_value = i < end;
        const typed = r.source[key.start..key.end];
        const segments: Path = switch (r.format) {
            .toml => try r.dotted(typed) orelse &.{},
            .ini => &.{typed},
            else => path.split(r.arena, try nestedPath(r.arena, typed)) catch &.{},
        };
        if (r.offset) |offset| if (key.holds(offset)) {
            var table = section;
            var word = key;
            const typed_key = r.source[key.start..offset];
            if (r.format == .toml) if (std.mem.findScalarLast(u8, typed_key, '.')) |dot| {
                // The keys before the dot are the table's.
                const before = r.source[key.start..][0..dot];
                if (try r.dotted(before)) |outer| table = try r.under(section, outer);
                word.start = r.skipBlank(key.start + dot + 1);
                word.end = @max(word.start, word.end);
            };
            r.at(key, .{ .table = table, .word = word, .separated = has_value });
        };
        if (!has_value) {
            r.at(.{ .start = start, .end = r.lineEnd(start) }, null);
            return end;
        }
        r.at(.{ .start = start, .end = i }, null);
        if (segments.len == 0) return end;
        const full = try r.under(section, segments);
        const entry = try r.add(.{ .path = full, .key = key });
        const from = r.skipBlank(i + 1);
        if (from >= end or r.comment(from) != null) {
            const blank: Range = .{ .start = i + 1, .end = @min(from, r.lineEnd(i)) };
            r.at(blank, .{ .value = full, .word = r.gap() });
            r.at(.{ .start = i, .end = r.lineEnd(i) }, null);
            return end;
        }
        r.at(.{ .start = i + 1, .end = from - 1 }, .{ .value = full, .word = r.gap() });
        const c = r.source[from];
        if (r.format == .toml and (c == '[' or c == '{')) return r.flow(from, full);
        const value: Range = .{ .start = from, .end = if (c == '"' or
            (c == '\'' and r.format != .ini)) r.quoted(from) else r.bareEnd(from, end) };
        r.entries.items[entry].value = value;
        r.at(value, .{ .value = full, .word = value });
        r.at(.{ .start = value.end, .end = r.lineEnd(value.end) }, null);
        return value.end;
    }

    /// Where a value without quotes ends: at a comment, or with its line.
    fn bareEnd(r: *const Reader, start: usize, end: usize) usize {
        var i = start;
        while (i < end) : (i += 1) {
            if (r.comment(i) == null) continue;
            if (r.format == .toml or (i > start and std.ascii.isWhitespace(r.source[i - 1]))) break;
        }
        return r.trimEnd(start, i);
    }

    // Indentation: YAML.

    const Level = struct {
        /// The column its keys or dashes are at.
        indent: usize,
        list: bool,
        path: Path,
        /// The key or element read last: what is further in belongs to it.
        last: Path,
        index: usize = 0,
    };

    fn yaml(r: *Reader, start: usize) Allocator.Error!void {
        var levels: std.ArrayList(Level) = .empty;
        var i = start;
        while (i <= r.source.len) {
            const line = i;
            const end = r.lineEnd(line);
            i = line;
            while (r.peek(i) == ' ') i += 1;
            if (r.offset) |offset| if (offset >= line and offset <= i) {
                // Before anything on its line: as if a key were typed there.
                const blank = r.skipBlank(i) >= r.trimEnd(line, end);
                const column = offset - line;
                if (blank or offset == i) {
                    r.cursor = try r.newKey(levels.items, column);
                }
                if (blank or offset < i) r.offset = null;
            };
            const text_end = r.trimEnd(line, end);
            if (i >= text_end or r.source[i] == '#' or r.source[i] == '%') {
                r.at(.{ .start = line, .end = end }, null);
                i = end + 1;
                continue;
            }
            if (i == line and (r.startsWith(i, "---") or r.startsWith(i, "..."))) {
                levels.clearRetainingCapacity();
                const next = @min(r.skipBlank(i + 3), text_end);
                r.at(.{ .start = line, .end = next -| 1 }, null);
                i = next;
                if (i >= text_end or r.source[i] == '#') {
                    r.at(.{ .start = line, .end = end }, null);
                    i = end + 1;
                    continue;
                }
            }
            if (levels.items.len == 0 and (r.source[i] == '{' or r.source[i] == '[')) {
                i = r.lineEnd(try r.flow(i, &.{})) + 1;
                continue;
            }
            i = try r.yamlLine(&levels, line, i, text_end);
            i = r.lineEnd(i) + 1;
        }
    }

    /// The table a key at `column` would be in, on a line of its own.
    fn newKey(r: *Reader, levels: []const Level, column: usize) Allocator.Error!Cursor {
        var k = levels.len;
        while (k > 0 and (levels[k - 1].indent > column or
            (levels[k - 1].indent == column and levels[k - 1].list))) k -= 1;
        const here: Path = if (k == 0)
            &.{}
        else if (levels[k - 1].indent == column) levels[k - 1].path else levels[k - 1].last;
        return .{ .table = here, .word = r.gap() };
    }

    /// Reads a line from its first key or dash; returns where it ends, which may be below.
    fn yamlLine(
        r: *Reader,
        levels: *std.ArrayList(Level),
        line: usize,
        start: usize,
        end: usize,
    ) Allocator.Error!usize {
        var i = start;
        // Dashes, one inside the other: `- - a`.
        while (r.source[i] == '-' and (i + 1 >= end or r.source[i + 1] == ' ')) {
            const column = i - line;
            const level = try r.enter(levels, column, true) orelse return end;
            level.last = try r.element(level.path, level.index);
            level.index += 1;
            const here = level.last;
            const next = r.skipBlank(i + 1);
            r.at(.{ .start = i, .end = i }, null);
            if (next >= end) {
                r.at(.{ .start = i + 1, .end = r.lineEnd(i) }, .{
                    .table = here,
                    .value = here,
                    .word = r.gap(),
                });
                return end;
            }
            r.at(.{ .start = i + 1, .end = next - 1 }, .{
                .table = here,
                .value = here,
                .word = r.gap(),
            });
            i = next;
            if (r.source[i] == '#') return end;
            if (r.yamlKeyEnd(i, end) == null and !(r.source[i] == '-' and r.peek(i + 1) == ' ')) {
                // An element that is a scalar, or in brackets.
                const entry = try r.add(.{ .path = here, .key = .{ .start = i, .end = i } });
                const value_end = try r.yamlValue(entry, i, end, column, .{
                    .table = here,
                    .value = here,
                    .word = undefined,
                });
                if (r.entries.items[entry].value) |value| r.entries.items[entry].key = value;
                return value_end;
            }
        }
        const colon = r.yamlKeyEnd(i, end) orelse {
            // A key half typed, or the rest of a text of several lines.
            const cursor = try r.newKey(levels.items, i - line);
            r.at(.{ .start = i, .end = end }, .{
                .table = cursor.table,
                .word = .{ .start = i, .end = end },
            });
            r.at(.{ .start = end, .end = r.lineEnd(end) }, null);
            return end;
        };
        const level = try r.enter(levels, i - line, false) orelse return end;
        const key: Range = .{ .start = i, .end = r.trimEnd(i, colon) };
        const full = try r.under(level.path, &.{try r.name(key)});
        level.last = full;
        r.cursor = if (r.offset == i) null else r.cursor;
        r.at(key, .{ .table = level.path, .word = key, .separated = true });
        r.at(.{ .start = key.end, .end = colon }, null);
        const entry = try r.add(.{ .path = full, .key = key });
        const from = r.skipBlank(colon + 1);
        if (from >= end or r.source[from] == '#') {
            r.at(.{ .start = colon + 1, .end = @min(from, r.lineEnd(colon)) }, .{
                .value = full,
                .word = r.gap(),
            });
            r.at(.{ .start = colon, .end = r.lineEnd(colon) }, null);
            return end;
        }
        r.at(.{ .start = colon + 1, .end = from - 1 }, .{ .value = full, .word = r.gap() });
        return r.yamlValue(entry, from, end, i - line, .{ .value = full, .word = undefined });
    }

    /// The level whose keys, or dashes, are at `column`, those further in left; null when
    /// it is too deep.
    fn enter(
        r: *Reader,
        levels: *std.ArrayList(Level),
        column: usize,
        list: bool,
    ) Allocator.Error!?*Level {
        while (levels.items.len > 0) {
            const top = &levels.items[levels.items.len - 1];
            if (top.indent < column) break;
            if (top.indent == column) {
                if (top.list == list) return top;
                // Dashes may be at the column of the key they belong to.
                if (list) break;
            }
            levels.items.len -= 1;
        }
        const here: Path = if (levels.getLastOrNull()) |top| top.last else &.{};
        if (levels.items.len == max_depth) return null;
        try levels.append(r.arena, .{ .indent = column, .list = list, .path = here, .last = here });
        return &levels.items[levels.items.len - 1];
    }

    /// Reads a value that begins on its key's line; returns where it ends.
    fn yamlValue(
        r: *Reader,
        entry: usize,
        start: usize,
        end: usize,
        indent: usize,
        typed: Cursor,
    ) Allocator.Error!usize {
        var i = start;
        // Tags and anchors come before the value.
        while (r.source[i] == '!' or r.source[i] == '&') {
            while (i < end and !std.ascii.isWhitespace(r.source[i])) i += 1;
            i = r.skipBlank(i);
            if (i >= end) return end;
        }
        const c = r.source[i];
        if (c == '|' or c == '>') {
            // A block of text goes on while its lines are further in, or blank.
            var next = r.lineEnd(i) + 1;
            while (next < r.source.len) {
                const line_end = r.lineEnd(next);
                var k = next;
                while (r.peek(k) == ' ') k += 1;
                if (r.trimEnd(next, line_end) > k and k - next <= indent) break;
                next = line_end + 1;
            }
            const stop = @min(r.source.len, next - 1);
            r.at(.{ .start = start, .end = stop }, null);
            return stop;
        }
        if (c == '[' or c == '{') {
            const base = r.entries.items[entry].path;
            // `flow` gives the last entry its value: this one.
            return r.flow(i, base);
        }
        const value_end = if (c == '"' or c == '\'')
            r.quoted(i)
        else
            r.trimEnd(i, r.plainEnd(i, end));
        const value: Range = .{ .start = i, .end = value_end };
        r.entries.items[entry].value = value;
        var cursor = typed;
        cursor.word = value;
        r.at(value, cursor);
        r.at(.{ .start = value.end, .end = r.lineEnd(value.end) }, null);
        return value.end;
    }

    /// Where a plain scalar ends: at a comment, which a space comes before.
    fn plainEnd(r: *const Reader, start: usize, end: usize) usize {
        for (start + 1..end) |i| {
            if (r.source[i] == '#' and std.ascii.isWhitespace(r.source[i - 1])) return i;
        }
        return end;
    }

    /// Where the colon after the key at `i` is; null when it is no key.
    fn yamlKeyEnd(r: *const Reader, i: usize, end: usize) ?usize {
        const c = r.source[i];
        if (c == '"' or c == '\'') {
            const after = r.skipBlank(r.quoted(i));
            return if (after < end and r.source[after] == ':') after else null;
        }
        if (std.mem.findScalar(u8, "[{#|>&*!%@`", c) != null) return null;
        for (i..end) |k| {
            const spaced = k > i and std.ascii.isWhitespace(r.source[k - 1]);
            if (r.source[k] == '#' and spaced) return null;
            if (r.source[k] == ':' and (k + 1 >= end or std.ascii.isWhitespace(r.source[k + 1]))) {
                return if (k > i) k else null;
            }
        }
        return null;
    }

    // Blocks: HCL and KDL.

    /// Reads the statements from `start` up to the brace that closes them; where it is.
    fn block(r: *Reader, start: usize, base: Path, depth: usize) Allocator.Error!usize {
        var i = start;
        var from = start;
        while (i < r.source.len) {
            const c = r.source[i];
            if (std.ascii.isWhitespace(c) or c == ';') {
                i += 1;
                continue;
            }
            const here: Cursor = .{ .table = base, .word = r.gap() };
            if (r.comment(i)) |end| {
                r.at(.{ .start = from, .end = i }, here);
                r.at(.{ .start = i, .end = end }, null);
                i = end;
            } else if (c == '}') {
                r.at(.{ .start = from, .end = i }, here);
                return i + 1;
            } else {
                r.at(.{ .start = from, .end = i -| 1 }, here);
                i = @max(i + 1, try r.blockStatement(i, base, depth));
            }
            from = i;
        }
        r.at(.{ .start = from, .end = r.source.len }, .{ .table = base, .word = r.gap() });
        return r.source.len;
    }

    fn blockStatement(r: *Reader, start: usize, base: Path, depth: usize) Allocator.Error!usize {
        var i = r.blockWord(start);
        if (i == start) return start + 1;
        const key: Range = .{ .start = start, .end = i };
        const after = r.skipBlank(i);
        const separated = after > i or r.peek(after) == '{';
        r.at(key, .{ .table = base, .word = key, .separated = separated });
        var full = try r.under(base, &.{try r.name(key)});
        const entry = try r.add(.{ .path = full, .key = key });
        var words: usize = 0;
        while (true) {
            const from = i;
            i = r.skipBlank(i);
            const typed: Cursor = .{ .value = full, .word = r.gap() };
            const c = r.peek(i);
            if (r.format == .hcl and words == 0 and c == '=' and r.peek(i + 1) != '=') {
                r.at(.{ .start = from, .end = i }, null);
                const value = r.skipBlank(i + 1);
                r.at(.{ .start = i + 1, .end = @max(i + 1, value -| 1) }, typed);
                return r.hclValue(entry, value);
            }
            if (c == 0 or c == '\n' or c == '\r' or c == ';' or c == '}' or r.comment(i) != null) {
                const none: ?Cursor = if (r.format == .kdl and words == 0) typed else null;
                if (i > from) r.at(.{ .start = from + 1, .end = i }, none);
                return i;
            }
            const first = if (words == 0) typed else null;
            if (i > from) r.at(.{ .start = from + 1, .end = i -| 1 }, first);
            if (c == '{') {
                r.at(.{ .start = i, .end = i }, null);
                if (depth == max_depth) return r.source.len;
                return r.block(i + 1, full, depth + 1);
            }
            const end = r.blockWord(i);
            if (end == i) return i + 1;
            const word: Range = .{ .start = i, .end = end };
            if (r.format == .kdl and r.peek(end) == '=') {
                // A property.
                const property = try r.under(full, &.{try r.name(word)});
                r.at(word, .{ .table = full, .word = word, .separated = true });
                const value_end = r.blockWord(end + 1);
                const value: Range = .{ .start = end + 1, .end = value_end };
                _ = try r.add(.{ .path = property, .key = word, .value = value });
                r.at(value, .{ .value = property, .word = value });
                i = value_end;
                continue;
            }
            if (words == 0) {
                r.at(word, if (r.format == .kdl) .{ .value = full, .word = word } else null);
                if (r.format == .kdl) r.entries.items[entry].value = word;
            } else r.at(word, null);
            words += 1;
            i = end;
            // A name for the block, when there is one: `bind "x" { ... }`.
            if (r.source[word.start] == '"' or r.format == .hcl) {
                full = try r.under(full, &.{try r.name(word)});
            }
        }
    }

    fn hclValue(r: *Reader, entry: usize, start: usize) Allocator.Error!usize {
        const c = r.peek(start);
        const full = r.entries.items[entry].path;
        if (c == '[' or c == '{') return r.flow(start, full);
        if (r.startsWith(start, "<<")) {
            const line = r.lineEnd(start);
            const mark = std.mem.trim(u8, r.source[start + 2 .. line], "- \t\r");
            var next = line + 1;
            while (next < r.source.len) {
                const end = r.lineEnd(next);
                const text = std.mem.trim(u8, r.source[next..end], " \t\r");
                next = end + 1;
                if (std.mem.eql(u8, text, mark)) break;
            }
            const stop = @min(r.source.len, next - 1);
            r.entries.items[entry].value = .{ .start = start, .end = @max(start, stop) };
            r.at(.{ .start = start, .end = stop }, null);
            return @max(start, stop);
        }
        const end = r.blockWord(start);
        const value: Range = .{ .start = start, .end = end };
        if (end > start) r.entries.items[entry].value = value;
        r.at(value, .{ .value = full, .word = value });
        return end;
    }

    /// Where the word or quoted text of a block's line ends.
    fn blockWord(r: *const Reader, start: usize) usize {
        if (start >= r.source.len) return r.source.len;
        if (r.source[start] == '"') return r.quoted(start);
        var i = start;
        if (r.format == .kdl) {
            // `#"raw"#`, with as many signs at its end as at its start.
            while (r.peek(i) == '#') i += 1;
            if (i > start and r.peek(i) == '"') {
                const close = std.mem.concat(r.arena, u8, &.{ "\"", r.source[start..i] }) catch
                    return r.source.len;
                const end = std.mem.findPos(u8, r.source, i + 1, close) orelse return r.lineEnd(i);
                return end + close.len;
            }
        }
        while (i < r.source.len) : (i += 1) {
            const c = r.source[i];
            if (std.ascii.isWhitespace(c) or std.mem.findScalar(u8, ";{}=\"", c) != null) break;
            if (r.comment(i) != null) break;
        }
        return i;
    }
};

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

const testing = std.testing;

/// Checks the cursor at `|` in `text`: the table or value there, and the word.
fn expectCursor(
    format: Format,
    text: []const u8,
    table: ?[]const u8,
    value: ?[]const u8,
    word: []const u8,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const at = std.mem.findScalar(u8, text, '|').?;
    const source = try std.mem.concat(arena, u8, &.{ text[0..at], text[at + 1 ..] });
    const outline = try read(arena, format, source, at);
    errdefer std.debug.print("{t}: {s}\n", .{ format, text });
    const cursor = outline.cursor orelse {
        if (table == null and value == null) return;
        return error.TestUnexpectedResult;
    };
    for ([2]?[]const u8{ table, value }, [2]?Path{ cursor.table, cursor.value }) |want, got| {
        const joined: ?[]const u8 = if (got) |g| try std.mem.join(arena, ".", g) else null;
        if (want) |w| try testing.expectEqualStrings(w, joined orelse "(null)") else {
            try testing.expectEqual(null, joined);
        }
    }
    try testing.expectEqualStrings(word, source[cursor.word.start..cursor.word.end]);
}

test "TOML: what can be typed where" {
    try expectCursor(.toml, "|", "", null, "");
    try expectCursor(.toml, "a = 1\npo|\n", "", null, "po");
    try expectCursor(.toml, "[server]\n|\nport = 1\n", "server", null, "");
    try expectCursor(.toml, "[server]\nport = |\n", null, "server.port", "");
    try expectCursor(.toml, "[server]\nmode = \"de|\nport = 1", null, "server.mode", "\"de");
    try expectCursor(.toml, "server.tls.ce|rt = 1", "server.tls", null, "cert");
    try expectCursor(.toml, "server.|", "server", null, "");
    try expectCursor(.toml, "server. | port", "server", null, "");
    try expectCursor(.toml, "[ | server ]", null, null, "");
    try expectCursor(.toml, "[[servers]]\na = 1\n[[servers]]\nb|", "servers.1", null, "b");
    try expectCursor(.toml, "[ser|ver]", null, null, "server");
    try expectCursor(.toml, "a = { b = |, c = 1 }", null, "a.b", "");
    try expectCursor(.toml, "a = { b = 1, c| }", "a", null, "c");
    try expectCursor(.toml, "a = [\"x\", |]", null, "a.1", "");
    try expectCursor(.toml, "a = [\"x|\n[server]\nport = 1", null, "a.0", "\"x");
    try expectCursor(.toml, "a = 1 # po|", null, null, "");
    try expectCursor(.toml, "a = 1\n[b]\nx = [\n[c]\ny = |", null, "c.y", "");
}

test "YAML: what can be typed where" {
    try expectCursor(.yaml, "|", "", null, "");
    try expectCursor(.yaml, "server:\n  po|\n", "server", null, "po");
    try expectCursor(.yaml, "server:\n  |", "server", null, "");
    try expectCursor(.yaml, "server:\n  port: 1\n  |\nb: 1", "server", null, "");
    try expectCursor(.yaml, "server:\n  port: 1\n|", "", null, "");
    try expectCursor(.yaml, "server:\n  port: |\n", null, "server.port", "");
    try expectCursor(.yaml, "server:\n  mode: de|\n", null, "server.mode", "de");
    try expectCursor(.yaml, "server:\n  po|rt: 1\n", "server", null, "port");
    try expectCursor(.yaml, "tags:\n  - a\n  - |", "tags.1", "tags.1", "");
    try expectCursor(.yaml, "tags:\n- a\n- b|", "tags.1", "tags.1", "b");
    try expectCursor(.yaml, "list:\n  - name: x\n    po|", "list.0", null, "po");
    try expectCursor(.yaml, "list:\n  - na|me: x", "list.0", null, "name");
    try expectCursor(.yaml, "a: {b: |, c: 1}", null, "a.b", "");
    try expectCursor(.yaml, "a: [x, |]", null, "a.1", "");
    try expectCursor(.yaml, "text: |x\n", null, "text", "x");
    try expectCursor(.yaml, "a: 1 # b|", null, null, "");
}

test "JSON and ZON: what can be typed where" {
    try expectCursor(.json, "{|}", "", null, "");
    try expectCursor(.json, "{\"po|", "", null, "\"po");
    try expectCursor(.json, "{\"a\": 1, \"po|\"}", "", null, "\"po\"");
    try expectCursor(.json, "{\"a\": |}", null, "a", "");
    try expectCursor(.json, "{\"a\": {\"b\": tr|", null, "a.b", "tr");
    try expectCursor(.json, "{\"a\": [{\"b\": 1}, {|", "a.1", null, "");
    try expectCursor(.json, "{\"a\": [1, |]}", null, "a.1", "");
    try expectCursor(.json, "{\"a\": 1 |}", null, null, "");
    try expectCursor(.jsonc, "{\n  // a |\n}", null, null, "");
    try expectCursor(.jsonc, "{\n  // a\n  |\n}", "", null, "");
    try expectCursor(.zon, ".{ .server = .{ .po| } }", "server", "server.0", ".po");
    try expectCursor(.zon, ".{ .a = 1, .| }", "", null, ".");
    try expectCursor(.zon, ".{ .server = .{ .port = | } }", null, "server.port", "");
}

test "INI, dotenv, HCL, and KDL: what can be typed where" {
    try expectCursor(.ini, "[server]\nport = |", null, "server.port", "");
    try expectCursor(.ini, "[server]\npo|", "server", null, "po");
    try expectCursor(.dotenv, "SERVER__PORT=|", null, "server.port", "");
    try expectCursor(.dotenv, "SERV|", "", null, "SERV");
    try expectCursor(.hcl, "server \"a\" {\n  po|\n}", "server.a", null, "po");
    try expectCursor(.hcl, "server {\n  port = |\n}", null, "server.port", "");
    try expectCursor(.hcl, "server {\n  tags = [\"x\", |]\n}", null, "server.tags.1", "");
    try expectCursor(.hcl, "server {\n  |\n}", "server", null, "");
    try expectCursor(.kdl, "server {\n  port |\n}", null, "server.port", "");
    try expectCursor(.kdl, "server {\n  po|\n}", "server", null, "po");
    try expectCursor(.kdl, "server tls=#t|", null, "server.tls", "#t");
}

test "ranges of keys, values, and elements" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { Format, []const u8, []const u8, []const u8, ?[]const u8 };
    for ([_]Case{
        .{ .toml, "[a]\nb.c = 'x' # y", "a.b.c", "b.c", "'x'" },
        .{ .toml, "[[a]]\n[[a]]\nb = [1, [2, 3]]", "a.1.b.1.0", "2", "2" },
        .{ .toml, " [ a ] # x", "a", "[ a ]", null },
        .{ .toml, "a = {b = \"\"\"x\n\"\"\"}", "a.b", "b", "\"\"\"x\n\"\"\"" },
        .{ .yaml, "a:\n  \"b c\": x y # z", "a.b c", "\"b c\"", "x y" },
        .{ .yaml, "a:\n- b\n- c: |\n    d: 1\n  e: 2", "a.1.e", "e", "2" },
        .{ .yaml, "a: &x [b c, {d: 1}]", "a.1.d", "d", "1" },
        .{ .yaml, "a: 'it''s: x'\nb: \"m\n  n\"", "b", "b", "\"m\n  n\"" },
        .{ .json, "{\"a\\u0062\": [true, null]}", "ab.1", "null", "null" },
        .{ .zon, ".{ .a = .{ .x, .y }, .@\"b c\" = 1 }", "a.1", ".y", ".y" },
        .{ .zon, ".{ .a = .{ .x, .y }, .@\"b c\" = 1 }", "b c", ".@\"b c\"", "1" },
        .{ .ini, "[a.b]\nc : \"d ; e\" ; f", "a.b.c", "c", "\"d ; e\"" },
        .{ .dotenv, "export A__B=x y # z", "a.b", "A__B", "x y" },
        .{ .hcl, "a \"b\" {\n c = <<E\nx }\nE\n d = 1 }", "a.b.d", "d", "1" },
        .{ .kdl, "a \"b\" { c 1; d x=2; }", "a.b.d.x", "x", "2" },
    }) |case| {
        const format, const source, const want, const key, const value = case;
        errdefer std.debug.print("{t}: {s}\n", .{ format, source });
        const entry = for ((try read(arena, format, source, null)).entries) |entry| {
            if (std.mem.eql(u8, want, try std.mem.join(arena, ".", entry.path))) break entry;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings(key, source[entry.key.start..entry.key.end]);
        if (value) |v| {
            try testing.expectEqualStrings(v, source[entry.value.?.start..entry.value.?.end]);
        } else try testing.expectEqual(null, entry.value);
    }
}
