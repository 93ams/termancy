//! Apple property lists in XML (`.plist`): the subset property lists use.
//!
//! | element | value |
//! |---|---|
//! | `<dict>` | a table: `<key>` elements, each followed by its value |
//! | `<array>` | an array |
//! | `<string>` | a string |
//! | `<integer>` | an integer |
//! | `<real>` | a float |
//! | `<true/>`, `<false/>` | a boolean |
//! | `<date>` | a date-time (`2024-01-01T00:00:00Z`), as TOML reads one |
//! | `<data>` | its base64 text as a string, without the white space |
//!
//! The `<?xml ...?>` declaration, a `<!DOCTYPE ...>`, comments, and a `<plist>` element
//! around the value are read and passed over. Text may hold `&lt;`, `&gt;`, `&amp;`,
//! `&quot;`, `&apos;`, character references (`&#38;`, `&#x26;`), and CDATA sections; any
//! other entity, an attribute where none is expected, and other elements are syntax errors.
//! Binary property lists (`bplist00`) are not read.
//!
//! Written as Apple writes them, with a tab per level. Null has no spelling, and `inf` and
//! `nan` none that is portable: both are `error.Unrepresentable`. A date-time is written as
//! a `<date>` when it is one in UTC (ending in `Z`), else as a `<string>`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = @import("value.zig").Value;
const Array = @import("value.zig").Array;
const Diagnostic = @import("Diagnostic.zig");
const isDateTime = @import("toml.zig").isDateTime;
const bomLength = @import("format.zig").bomLength;

/// What `parse` can fail with.
pub const Error = error{SyntaxError} || Allocator.Error;

const expected_value =
    "expected dict, array, string, integer, real, true, false, date, or data";

/// The deepest nesting of dicts and arrays read.
pub const max_depth = 128;

/// Reads an XML property list.
pub fn parse(arena: Allocator, source: []const u8, diag: ?*Diagnostic) Error!Value {
    var p: Parser = .{ .arena = arena, .source = source, .i = bomLength(source), .diag = diag };
    return p.document();
}

/// The root value, an entry of a dict, or an item of an array.
pub const Span = @import("span.zig").Span;

/// Parses `source` and returns where each value is, what it holds before it, and the root
/// last. Fails as `parse` does.
pub fn spans(arena: Allocator, source: []const u8) Error![]const Span {
    var list: std.ArrayList(Span) = .empty;
    var p: Parser = .{ .arena = arena, .source = source, .i = bomLength(source), .diag = null };
    p.spans = &list;
    _ = try p.document();
    return list.items;
}

const Tag = struct { name: []const u8, empty: bool, start: usize };

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    i: usize,
    diag: ?*Diagnostic,
    spans: ?*std.ArrayList(Span) = null,

    fn document(p: *Parser) Error!Value {
        try p.prolog();
        var wrapped = false;
        if (try p.open()) |tag| {
            if (std.mem.eql(u8, tag.name, "plist") and !tag.empty) {
                wrapped = true;
            } else p.i = tag.start;
        }
        p.misc();
        const v = try p.placed(0, &.{}, .entry, p.i);
        p.misc();
        if (wrapped) try p.close("plist");
        p.misc();
        if (p.i < p.source.len) return p.fail(p.i, "expected the end of the property list");
        return v;
    }

    /// `value`, noting where it is: the value of the entry or item at `path`, which starts
    /// at `start`.
    fn placed(
        p: *Parser,
        depth: usize,
        path: []const []const u8,
        kind: @FieldType(Span, "kind"),
        start: usize,
    ) Error!Value {
        const list = p.spans orelse return p.value(depth, path, null);
        p.misc();
        const at = p.i;
        var inside: ?[2]usize = null;
        const v = try p.value(depth, path, &inside);
        try list.append(p.arena, .{
            .path = path,
            .offset = at,
            .kind = kind,
            .start = start,
            .end = p.i,
            .value_start = at,
            .value_end = p.i,
            .container = switch (v) {
                .table => .table,
                .array => .array,
                else => .none,
            },
            .inside = inside,
        });
        return v;
    }

    /// `path` and `key`, when spans are gathered.
    fn below(
        p: *Parser,
        path: []const []const u8,
        key: []const u8,
    ) Allocator.Error![]const []const u8 {
        if (p.spans == null) return &.{};
        return std.mem.concat(p.arena, []const u8, &.{ path, &.{key} });
    }

    fn fail(p: *Parser, at: usize, message: []const u8) error{SyntaxError} {
        Diagnostic.report(p.diag, p.source, at, message);
        return error.SyntaxError;
    }

    fn rest(p: *Parser) []const u8 {
        return p.source[p.i..];
    }

    fn spaces(p: *Parser) void {
        while (p.i < p.source.len and std.ascii.isWhitespace(p.source[p.i])) p.i += 1;
    }

    /// White space and comments.
    fn misc(p: *Parser) void {
        while (true) {
            p.spaces();
            if (!std.mem.startsWith(u8, p.rest(), "<!--")) return;
            const end = std.mem.indexOfPos(u8, p.source, p.i + 4, "-->") orelse return;
            p.i = end + 3;
        }
    }

    /// The XML declaration, the document type, and comments before the root.
    fn prolog(p: *Parser) Error!void {
        p.misc();
        if (std.mem.startsWith(u8, p.rest(), "<?xml")) {
            const end = std.mem.indexOfPos(u8, p.source, p.i, "?>") orelse
                return p.fail(p.i, "the XML declaration never ends");
            p.i = end + 2;
        }
        p.misc();
        if (std.mem.startsWith(u8, p.rest(), "<!DOCTYPE")) {
            const end = std.mem.indexOfScalarPos(u8, p.source, p.i, '>') orelse
                return p.fail(p.i, "the document type never ends");
            p.i = end + 1;
        }
    }

    /// An opening tag (`<name ...>` or `<name/>`); null at anything else. Attributes are
    /// passed over: only `<plist version="1.0">` has them.
    fn open(p: *Parser) Error!?Tag {
        p.misc();
        const start = p.i;
        if (!std.mem.startsWith(u8, p.rest(), "<") or std.mem.startsWith(u8, p.rest(), "</")) {
            return null;
        }
        const end = std.mem.indexOfScalarPos(u8, p.source, p.i, '>') orelse
            return p.fail(p.i, "a tag never ends");
        const inside = p.source[p.i + 1 .. end];
        const empty = inside.len > 0 and inside[inside.len - 1] == '/';
        const body = if (empty) inside[0 .. inside.len - 1] else inside;
        const name_end = std.mem.indexOfAny(u8, body, " \t\r\n") orelse body.len;
        const name = body[0..name_end];
        if (name.len == 0) return p.fail(p.i, "expected an element name");
        if (name_end < body.len and !std.mem.eql(u8, name, "plist")) {
            return p.fail(p.i + 2 + name_end, "attributes are not part of a property list");
        }
        p.i = end + 1;
        return .{ .name = name, .empty = empty, .start = start };
    }

    fn close(p: *Parser, name: []const u8) Error!void {
        p.misc();
        const start = p.i;
        if (!std.mem.startsWith(u8, p.rest(), "</")) return p.fail(start, "expected a closing tag");
        p.i += 2;
        const other = "a closing tag names another element";
        if (!std.mem.startsWith(u8, p.rest(), name)) return p.fail(start, other);
        p.i += name.len;
        p.spaces();
        if (!std.mem.startsWith(u8, p.rest(), ">")) return p.fail(start, other);
        p.i += 1;
    }

    /// `path` is its key path, for `spans`; `inside` is set to where a container's text is.
    fn value(
        p: *Parser,
        depth: usize,
        path: []const []const u8,
        inside: ?*?[2]usize,
    ) Error!Value {
        const tag = try p.open() orelse return p.fail(p.i, "expected a value element");
        const name = tag.name;
        if (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false")) {
            if (!tag.empty) try p.close(name);
            return .{ .bool = name[0] == 't' };
        }
        if (std.mem.eql(u8, name, "dict") or std.mem.eql(u8, name, "array")) {
            if (depth + 1 > max_depth) return p.fail(tag.start, "nesting is too deep");
            const opened = p.i;
            if (name[0] == 'a') {
                var items: Array = .empty;
                if (tag.empty) return .{ .array = items };
                while (true) {
                    p.misc();
                    if (std.mem.startsWith(u8, p.rest(), "</")) break;
                    const position = if (p.spans == null) "" else try std.fmt.allocPrint(
                        p.arena,
                        "{d}",
                        .{items.items.len},
                    );
                    const item = try p.placed(depth + 1, try p.below(path, position), .item, p.i);
                    try items.append(p.arena, item);
                }
                if (inside) |range| range.* = .{ opened, p.i };
                try p.close(name);
                return .{ .array = items };
            }
            var table: Value = .empty_table;
            if (tag.empty) return table;
            while (true) {
                p.misc();
                if (std.mem.startsWith(u8, p.rest(), "</")) break;
                const key_tag = try p.open() orelse return p.fail(p.i, "expected <key>");
                if (!std.mem.eql(u8, key_tag.name, "key")) {
                    return p.fail(key_tag.start, "expected <key>");
                }
                const key = if (key_tag.empty) "" else try p.text("key");
                const entry = try table.table.getOrPut(p.arena, key);
                if (entry.found_existing) return p.fail(key_tag.start, "a key repeats in a dict");
                const below_path = try p.below(path, key);
                entry.value_ptr.* = try p.placed(depth + 1, below_path, .entry, key_tag.start);
            }
            if (inside) |range| range.* = .{ opened, p.i };
            try p.close(name);
            return table;
        }
        const Kind = enum { string, integer, real, date, data };
        if (std.meta.stringToEnum(Kind, name)) |kind| {
            const at = p.i;
            const content = if (tag.empty) "" else try p.text(name);
            const trimmed = std.mem.trim(u8, content, " \t\r\n");
            switch (kind) {
                .string => return .{ .string = content },
                .integer => {
                    const n = parseInteger(trimmed) orelse return p.fail(at, "expected an integer");
                    return .{ .int = n };
                },
                .real => {
                    const f = std.fmt.parseFloat(f64, trimmed) catch
                        return p.fail(at, "expected a number");
                    return .{ .float = f };
                },
                .date => {
                    if (!isDateTime(trimmed)) {
                        return p.fail(at, "expected a date such as 2024-01-01T00:00:00Z");
                    }
                    return .{ .datetime = trimmed };
                },
                .data => {
                    var out: std.ArrayList(u8) = .empty;
                    for (content) |c| if (!std.ascii.isWhitespace(c)) try out.append(p.arena, c);
                    return .{ .string = out.items };
                },
            }
        }
        return p.fail(tag.start, expected_value);
    }

    /// The text up to `</name>`, with entities and CDATA decoded, and the closing tag.
    fn text(p: *Parser, name: []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (p.i < p.source.len) {
            const c = p.source[p.i];
            if (std.mem.startsWith(u8, p.rest(), "<![CDATA[")) {
                const end = std.mem.indexOfPos(u8, p.source, p.i, "]]>") orelse
                    return p.fail(p.i, "a CDATA section never ends");
                try out.appendSlice(p.arena, p.source[p.i + 9 .. end]);
                p.i = end + 3;
            } else if (std.mem.startsWith(u8, p.rest(), "<!--")) {
                const end = std.mem.indexOfPos(u8, p.source, p.i + 4, "-->") orelse
                    return p.fail(p.i, "a comment never ends");
                p.i = end + 3;
            } else if (c == '<') {
                break;
            } else if (c == '&') {
                try p.entity(&out);
            } else {
                try out.append(p.arena, c);
                p.i += 1;
            }
        }
        try p.close(name);
        return out.items;
    }

    fn entity(p: *Parser, out: *std.ArrayList(u8)) Error!void {
        const start = p.i;
        const end = std.mem.indexOfScalarPos(u8, p.source, p.i, ';') orelse
            return p.fail(start, "an entity never ends");
        const name = p.source[p.i + 1 .. end];
        p.i = end + 1;
        const named = [_]struct { []const u8, u8 }{
            .{ "lt", '<' }, .{ "gt", '>' }, .{ "amp", '&' }, .{ "quot", '"' }, .{ "apos", '\'' },
        };
        for (named) |n| if (std.mem.eql(u8, name, n[0])) return out.append(p.arena, n[1]);
        if (name.len > 1 and name[0] == '#') {
            const code = if (name[1] == 'x')
                std.fmt.parseUnsigned(u21, name[2..], 16)
            else
                std.fmt.parseUnsigned(u21, name[1..], 10);
            const cp = code catch return p.fail(start, "a character reference is not a number");
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch
                return p.fail(start, "a character reference names no character");
            return out.appendSlice(p.arena, buf[0..len]);
        }
        return p.fail(start, "unknown entity: only &lt; &gt; &amp; &quot; &apos; and &#...;");
    }
};

fn parseInteger(text: []const u8) ?i64 {
    if (std.mem.startsWith(u8, text, "0x") or std.mem.startsWith(u8, text, "0X")) {
        return std.fmt.parseInt(i64, text[2..], 16) catch null;
    }
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// What `write` can fail with.
pub const WriteError = Writer.Error || error{Unrepresentable};

/// How a property list is written. None yet.
pub const WriteOptions = struct {};

/// Writes `value` as an XML property list.
pub fn write(writer: *Writer, value: Value, options: WriteOptions) WriteError!void {
    _ = options;
    try writer.writeAll(head);
    try writeValue(writer, value, 0);
    try writer.writeAll("</plist>\n");
}

const head = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" " ++
    "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
    "<plist version=\"1.0\">\n";

/// The white space `writeIndented` writes.
pub const Layout = struct {
    /// What each line starts with, before the levels.
    prefix: []const u8 = "",
    unit: []const u8 = "\t",
    line_break: []const u8 = "\n",

    fn indent(layout: Layout, writer: *Writer, depth: usize) Writer.Error!void {
        try writer.writeAll(layout.prefix);
        for (0..depth) |_| try writer.writeAll(layout.unit);
    }
};

fn writeValue(writer: *Writer, value: Value, depth: usize) WriteError!void {
    try writeIndented(writer, value, .{}, depth);
}

/// Writes `value` alone, as lines `depth` levels deep.
pub fn writeIndented(
    writer: *Writer,
    value: Value,
    layout: Layout,
    depth: usize,
) WriteError!void {
    try layout.indent(writer, depth);
    const nl = layout.line_break;
    switch (value) {
        .null => return error.Unrepresentable,
        .bool => |b| try writer.writeAll(if (b) "<true/>" else "<false/>"),
        .int => |n| try writer.print("<integer>{d}</integer>", .{n}),
        .float => |f| {
            if (!std.math.isFinite(f)) return error.Unrepresentable;
            try writer.print("<real>{f}</real>", .{value});
        },
        .string => |s| try writeElement(writer, "string", s),
        .datetime => |s| try writeElement(writer, if (isDate(s)) "date" else "string", s),
        .array => |a| {
            if (a.items.len == 0) {
                try writer.writeAll("<array/>");
            } else {
                try writer.print("<array>{s}", .{nl});
                for (a.items) |item| try writeIndented(writer, item, layout, depth + 1);
                try layout.indent(writer, depth);
                try writer.writeAll("</array>");
            }
        },
        .table => |t| {
            if (t.count() == 0) {
                try writer.writeAll("<dict/>");
            } else {
                try writer.print("<dict>{s}", .{nl});
                var it = t.iterator();
                while (it.next()) |entry| {
                    try layout.indent(writer, depth + 1);
                    try writeElement(writer, "key", entry.key_ptr.*);
                    try writer.writeAll(nl);
                    try writeIndented(writer, entry.value_ptr.*, layout, depth + 1);
                }
                try layout.indent(writer, depth);
                try writer.writeAll("</dict>");
            }
        },
    }
    try writer.writeAll(nl);
}

/// Whether a date-time is one a `<date>` holds: in UTC.
pub fn isDate(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, 'T') != null and std.mem.endsWith(u8, text, "Z");
}

/// Writes `<name>text</name>`.
pub fn writeElement(writer: *Writer, name: []const u8, text: []const u8) Writer.Error!void {
    try writer.print("<{s}>", .{name});
    for (text) |c| switch (c) {
        '<' => try writer.writeAll("&lt;"),
        '>' => try writer.writeAll("&gt;"),
        '&' => try writer.writeAll("&amp;"),
        else => try writer.writeByte(c),
    };
    try writer.print("</{s}>", .{name});
}

const testing = std.testing;

const sample =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>CFBundleName</key>
    \\  <string>Termancy &amp; Co &#x2014; <![CDATA[<raw>]]></string>
    \\  <!-- a comment -->
    \\  <key>Version</key>
    \\  <integer>3</integer>
    \\  <key>Scale</key>
    \\  <real>1.5</real>
    \\  <key>Enabled</key>
    \\  <true/>
    \\  <key>Built</key>
    \\  <date>2024-01-02T03:04:05Z</date>
    \\  <key>Icon</key>
    \\  <data>
    \\  aGVs
    \\  bG8=
    \\  </data>
    \\  <key>Tags</key>
    \\  <array>
    \\    <string>a</string>
    \\    <dict/>
    \\  </array>
    \\  <key>Empty</key>
    \\  <string/>
    \\</dict>
    \\</plist>
    \\
;

test "parse reads every element" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree = try parse(arena.allocator(), sample, null);
    const name = tree.lookup("CFBundleName").?.string;
    try testing.expectEqualStrings("Termancy & Co \u{2014} <raw>", name);
    try testing.expectEqual(3, tree.lookup("Version").?.int);
    try testing.expectEqual(1.5, tree.lookup("Scale").?.float);
    try testing.expect(tree.lookup("Enabled").?.bool);
    try testing.expectEqualStrings("2024-01-02T03:04:05Z", tree.lookup("Built").?.datetime);
    try testing.expectEqualStrings("aGVsbG8=", tree.lookup("Icon").?.string);
    try testing.expectEqualStrings("a", tree.lookup("Tags.0").?.string);
    try testing.expectEqual(0, tree.lookup("Tags.1").?.table.count());
    try testing.expectEqualStrings("", tree.lookup("Empty").?.string);
    // A bare value, without <plist>.
    const bare = try parse(arena.allocator(), "<array><integer>-7</integer></array>", null);
    try testing.expectEqual(-7, bare.lookup("0").?.int);
}

test "write, and read back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try parse(a, sample, null);
    var out: std.Io.Writer.Allocating = .init(a);
    try write(&out.writer, tree, .{});
    try testing.expect(tree.eql(try parse(a, out.written(), null)));
    out.clearRetainingCapacity();
    var small: Value = .empty_table;
    try small.put(a, "a", .{ .string = "<&>" });
    try small.put(a, "n", .{ .array = .empty });
    try write(&out.writer, small, .{});
    const expected = "<plist version=\"1.0\">\n<dict>\n\t<key>a</key>\n" ++
        "\t<string>&lt;&amp;&gt;</string>\n\t<key>n</key>\n\t<array/>\n</dict>\n</plist>\n";
    try testing.expect(std.mem.endsWith(u8, out.written(), expected));
    try testing.expectError(error.Unrepresentable, write(&out.writer, .null, .{}));
    const inf: Value = .{ .float = std.math.inf(f64) };
    try testing.expectError(error.Unrepresentable, write(&out.writer, inf, .{}));
}

test "parse errors name the place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const repeated = "a key repeats in a dict";
    const cases = [_]struct { []const u8, u32, u32, []const u8 }{
        .{ "<dict>\n<key>a</key>\n<integer>x</integer>\n</dict>", 3, 10, "expected an integer" },
        .{ "<dict>\n<string>a</string>\n</dict>", 2, 1, "expected <key>" },
        .{
            "<dict><key>a</key><string>&nbsp;</string></dict>",
            1,
            27,
            "unknown entity: only &lt; &gt; &amp; &quot; &apos; and &#...;",
        },
        .{ "<array><foo/></array>", 1, 8, expected_value },
        .{ "<dict><key>a</key><true/><key>a</key><true/></dict>", 1, 26, repeated },
        .{ "<string a=\"1\">x</string>", 1, 9, "attributes are not part of a property list" },
        .{ "<array><string>x</array>", 1, 17, "a closing tag names another element" },
        .{ "<true/><true/>", 1, 8, "expected the end of the property list" },
        .{ "<string>a<!-- b</string>", 1, 10, "a comment never ends" },
    };
    for (cases) |case| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.SyntaxError, parse(arena.allocator(), case[0], &diag));
        testing.expectEqualStrings(case[3], diag.message) catch |err| {
            std.debug.print("case: {s}\n", .{case[0]});
            return err;
        };
        try testing.expectEqual(case[1], diag.line);
        try testing.expectEqual(case[2], diag.column);
    }
    var deep: std.ArrayList(u8) = .empty;
    for (0..max_depth + 1) |_| try deep.appendSlice(arena.allocator(), "<array>");
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), deep.items, &diag));
    try testing.expectEqualStrings("nesting is too deep", diag.message);
}
