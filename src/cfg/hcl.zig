//! HCL's native syntax -> `Value`, read-only.
//!
//! The configuration subset of HCL 2 (https://github.com/hashicorp/hcl): attributes
//! (`name = value`), blocks with labels, and `#`, `//`, and `/* */` comments. A block is
//! the table at its type and labels, so `resource "aws_s3_bucket" "logs" { acl = "x" }` is
//! `resource.aws_s3_bucket.logs.acl`; blocks at the same type and labels are an array of
//! their bodies, in order. An attribute set twice in one body is an error, as in HCL.
//!
//! Values are literals: numbers (a leading `-` included), `true`, `false`, `null`, quoted
//! strings with `\n`, `\r`, `\t`, `\"`, `\\`, `\uNNNN`, and `\UNNNNNNNN` escapes, heredocs
//! (`<<EOT`, and `<<-EOT`, which strips the lines' common indentation), lists (`[a, b]`),
//! and objects (`{ a = 1, "b" = 2 }`, `:` also separating). A template's `${...}` and
//! `%{...}` are kept as text (`$${` and `%%{` are the literal `${` and `%{`); anything
//! else that needs evaluating, such as `var.x`, `f(x)`, or `1 + 2`, is a syntax error.
//!
//! HCL has no writer here: `Format.hcl.write` is `error.Unrepresentable`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const Table = @import("value.zig").Table;
const Array = @import("value.zig").Array;
const Diagnostic = @import("Diagnostic.zig");
const blocks = @import("blocks.zig");
const bomLength = @import("format.zig").bomLength;

/// What parsing can fail with; the diagnostic says where.
pub const Error = error{SyntaxError} || Allocator.Error;

/// Blocks, lists, and objects nested deeper than this are rejected, which bounds the
/// recursion.
pub const max_depth = 128;

/// Parses one HCL document into a `.table`. All memory comes from `arena`.
pub fn parse(arena: Allocator, source: []const u8, diag: ?*Diagnostic) Error!Value {
    var p: Parser = .{ .arena = arena, .source = source, .diag = diag, .i = bomLength(source) };
    return p.build(try p.body(0, &.{}));
}

/// An attribute or block, for locating keys: its key path, and where it starts (an
/// attribute: where its value starts). A repeated block's path leaves out its index.
pub const Span = struct { path: []const []const u8, offset: usize };

/// Parses `source` and returns where each attribute and block is. Fails as `parse` does.
pub fn spans(arena: Allocator, source: []const u8) Error![]const Span {
    var list: std.ArrayList(Span) = .empty;
    var p: Parser = .{ .arena = arena, .source = source, .diag = null, .i = bomLength(source) };
    p.spans = &list;
    _ = try p.build(try p.body(0, &.{}));
    return list.items;
}

const unsupported = "expressions are not supported: only literals, strings, lists, and " ++
    "objects (inside a string, ${...} is kept as text)";

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    diag: ?*Diagnostic,
    i: usize,
    spans: ?*std.ArrayList(Span) = null,

    fn fail(p: *Parser, at: usize, message: []const u8) Error {
        Diagnostic.report(p.diag, p.source, at, message);
        return error.SyntaxError;
    }

    fn peek(p: *Parser, offset: usize) u8 {
        return if (p.i + offset < p.source.len) p.source[p.i + offset] else 0;
    }

    fn startsWith(p: *Parser, text: []const u8) bool {
        return std.mem.startsWith(u8, p.source[p.i..], text);
    }

    fn build(p: *Parser, entries: []const blocks.Entry) Error!Value {
        var failed: usize = 0;
        return blocks.build(p.arena, entries, &failed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Duplicate => p.fail(entries[failed].offset, "this name is given twice " ++
                "in one body: only blocks may repeat"),
            error.Conflict => p.fail(entries[failed].offset, "this clashes with an earlier " ++
                "block or attribute: one is a table, the other a value"),
        };
    }

    fn place(p: *Parser, path: []const []const u8, at: usize) Allocator.Error!void {
        const list = p.spans orelse return;
        try list.append(p.arena, .{ .path = path, .offset = at });
    }

    /// Past spaces, tabs, and comments; with `newlines`, past line breaks too. A line
    /// comment stops before its line break.
    fn skip(p: *Parser, newlines: bool) Error!void {
        while (p.i < p.source.len) {
            const c = p.source[p.i];
            if (c == ' ' or c == '\t' or c == '\r' or (newlines and c == '\n')) {
                p.i += 1;
            } else if (c == '#' or p.startsWith("//")) {
                while (p.i < p.source.len and p.source[p.i] != '\n') p.i += 1;
            } else if (p.startsWith("/*")) {
                const close = std.mem.indexOfPos(u8, p.source, p.i + 2, "*/") orelse
                    return p.fail(p.i, "unterminated comment");
                p.i = close + 2;
            } else return;
        }
    }

    /// The attributes and blocks up to the end of the document, or of the block at
    /// `depth`. `prefix` is the key path of the block, for `spans`.
    fn body(p: *Parser, depth: usize, prefix: []const []const u8) Error![]const blocks.Entry {
        var list: std.ArrayList(blocks.Entry) = .empty;
        while (true) {
            try p.skip(true);
            if (p.i >= p.source.len) {
                if (depth > 0) return p.fail(p.i, "expected '}'");
                return list.items;
            }
            if (p.peek(0) == '}') {
                if (depth == 0) return p.fail(p.i, "unexpected '}'");
                p.i += 1;
                return list.items;
            }
            const start = p.i;
            const name = p.identifier() orelse
                return p.fail(p.i, "expected an attribute or block name");
            try p.skip(false);
            if (p.peek(0) == '=' and p.peek(1) != '=') {
                p.i += 1;
                try p.skip(false);
                const at = p.i;
                const value = try p.expression(depth);
                const path = try p.arena.dupe([]const u8, &.{name});
                try p.place(try std.mem.concat(p.arena, []const u8, &.{ prefix, path }), at);
                try list.append(p.arena, .{
                    .path = path,
                    .value = value,
                    .offset = start,
                    .repeatable = false,
                });
            } else {
                var path: std.ArrayList([]const u8) = .empty;
                try path.append(p.arena, name);
                while (p.peek(0) != '{') {
                    const label = if (p.peek(0) == '"')
                        try p.quoted()
                    else
                        p.identifier() orelse
                            return p.fail(p.i, "expected '=', a block label, or '{'");
                    try path.append(p.arena, label);
                    try p.skip(false);
                }
                if (depth + 1 > max_depth) return p.fail(p.i, "nesting is too deep");
                p.i += 1;
                const full = try std.mem.concat(p.arena, []const u8, &.{ prefix, path.items });
                try p.place(full, start);
                const inner = try p.body(depth + 1, full);
                try list.append(p.arena, .{
                    .path = path.items,
                    .value = try p.build(inner),
                    .offset = start,
                });
            }
            // An item ends its line, or the block it closes.
            try p.skip(false);
            if (p.peek(0) == '\n') {
                p.i += 1;
            } else if (p.i < p.source.len and p.peek(0) != '}') {
                return p.fail(p.i, unsupported);
            }
        }
    }

    /// An identifier at the cursor: a letter or `_`, then letters, digits, `_`, and `-`.
    /// Bytes past ASCII count as letters.
    fn identifier(p: *Parser) ?[]const u8 {
        const start = p.i;
        if (p.i >= p.source.len) return null;
        const first = p.source[p.i];
        if (!(std.ascii.isAlphabetic(first) or first == '_' or first >= 0x80)) return null;
        while (p.i < p.source.len) : (p.i += 1) {
            const c = p.source[p.i];
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 0x80)) break;
        }
        return p.source[start..p.i];
    }

    fn expression(p: *Parser, depth: usize) Error!Value {
        if (depth > max_depth) return p.fail(p.i, "nesting is too deep");
        const at = p.i;
        const c = p.peek(0);
        if (c == '"') return .{ .string = try p.quoted() };
        if (c == '[') return p.tuple(depth);
        if (c == '{') return p.object(depth);
        if (p.startsWith("<<")) return .{ .string = try p.heredoc() };
        if (std.ascii.isDigit(c) or (c == '-' and std.ascii.isDigit(p.peek(1)))) {
            return p.number();
        }
        if (p.identifier()) |word| {
            const after = p.peek(0);
            // `true.x`, `true(...)`: a traversal or a call, not the keyword.
            if (after != '.' and after != '(' and after != '[') {
                if (std.mem.eql(u8, word, "true")) return .{ .bool = true };
                if (std.mem.eql(u8, word, "false")) return .{ .bool = false };
                if (std.mem.eql(u8, word, "null")) return .null;
            }
        }
        return p.fail(at, unsupported);
    }

    fn number(p: *Parser) Error!Value {
        const start = p.i;
        if (p.peek(0) == '-') p.i += 1;
        var float = false;
        while (std.ascii.isDigit(p.peek(0))) p.i += 1;
        if (p.peek(0) == '.' and std.ascii.isDigit(p.peek(1))) {
            float = true;
            p.i += 1;
            while (std.ascii.isDigit(p.peek(0))) p.i += 1;
        }
        if (p.peek(0) == 'e' or p.peek(0) == 'E') {
            float = true;
            p.i += 1;
            if (p.peek(0) == '+' or p.peek(0) == '-') p.i += 1;
            if (!std.ascii.isDigit(p.peek(0))) return p.fail(start, "invalid number");
            while (std.ascii.isDigit(p.peek(0))) p.i += 1;
        }
        if (std.ascii.isAlphanumeric(p.peek(0)) or p.peek(0) == '_') {
            return p.fail(start, "invalid number");
        }
        const text = p.source[start..p.i];
        if (!float) {
            if (std.fmt.parseInt(i64, text, 10)) |n| return .{ .int = n } else |_| {}
        }
        const f = std.fmt.parseFloat(f64, text) catch return p.fail(start, "invalid number");
        return .{ .float = f };
    }

    fn tuple(p: *Parser, depth: usize) Error!Value {
        p.i += 1;
        var items: Array = .empty;
        while (true) {
            try p.skip(true);
            if (p.peek(0) == ']') {
                p.i += 1;
                return .{ .array = items };
            }
            if (p.i >= p.source.len) return p.fail(p.i, "expected ']'");
            try items.append(p.arena, try p.expression(depth + 1));
            try p.skip(true);
            if (p.peek(0) == ',') {
                p.i += 1;
            } else if (p.peek(0) != ']') {
                return p.fail(p.i, if (p.i >= p.source.len) "expected ']'" else unsupported);
            }
        }
    }

    fn object(p: *Parser, depth: usize) Error!Value {
        p.i += 1;
        var table: Table = .empty;
        while (true) {
            try p.skip(true);
            if (p.peek(0) == '}') {
                p.i += 1;
                return .{ .table = table };
            }
            if (p.i >= p.source.len) return p.fail(p.i, "expected '}'");
            const at = p.i;
            const key = if (p.peek(0) == '"')
                try p.quoted()
            else
                p.identifier() orelse return p.fail(p.i, "expected a key");
            try p.skip(false);
            if (p.peek(0) != '=' and p.peek(0) != ':') return p.fail(p.i, "expected '=' or ':'");
            p.i += 1;
            try p.skip(true);
            const value = try p.expression(depth + 1);
            const gop = try table.getOrPut(p.arena, key);
            if (gop.found_existing) return p.fail(at, "this key is given twice in one object");
            gop.value_ptr.* = value;
            try p.skip(false);
            if (p.peek(0) == ',' or p.peek(0) == '\n') {
                p.i += 1;
            } else if (p.peek(0) != '}') {
                return p.fail(p.i, if (p.i >= p.source.len) "expected '}'" else unsupported);
            }
        }
    }

    /// A quoted string from its `"`, escapes resolved, templates kept as text.
    fn quoted(p: *Parser) Error![]const u8 {
        const start = p.i;
        p.i += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.i >= p.source.len or p.source[p.i] == '\n') {
                return p.fail(start, "unterminated string");
            }
            const c = p.source[p.i];
            if (c == '"') {
                p.i += 1;
                return out.items;
            }
            if (c == '\\') {
                try p.escape(&out);
            } else if (try p.template(&out)) {} else {
                try out.append(p.arena, c);
                p.i += 1;
            }
        }
    }

    /// At `$${` or `%%{`, the literal `${` or `%{`; at `${` or `%{`, the whole template
    /// sequence to its closing `}`, as text. Returns whether it consumed anything.
    fn template(p: *Parser, out: *std.ArrayList(u8)) Error!bool {
        if (p.startsWith("$${") or p.startsWith("%%{")) {
            try out.appendSlice(p.arena, p.source[p.i + 1 .. p.i + 3]);
            p.i += 3;
            return true;
        }
        if (!p.startsWith("${") and !p.startsWith("%{")) return false;
        const start = p.i;
        p.i += 2;
        var level: usize = 1;
        var in_string = false;
        while (level > 0) : (p.i += 1) {
            if (p.i >= p.source.len) return p.fail(start, "unterminated ${ in a string");
            switch (p.source[p.i]) {
                '\\' => p.i += 1,
                '"' => in_string = !in_string,
                '{' => if (!in_string) {
                    level += 1;
                },
                '}' => if (!in_string) {
                    level -= 1;
                },
                else => {},
            }
        }
        try out.appendSlice(p.arena, p.source[start..p.i]);
        return true;
    }

    fn escape(p: *Parser, out: *std.ArrayList(u8)) Error!void {
        const at = p.i;
        const next = p.peek(1);
        const simple: ?u8 = switch (next) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '"' => '"',
            '\\' => '\\',
            else => null,
        };
        if (simple) |byte| {
            try out.append(p.arena, byte);
            p.i += 2;
            return;
        }
        const digits: usize = switch (next) {
            'u' => 4,
            'U' => 8,
            else => return p.fail(at, "invalid escape"),
        };
        if (p.i + 2 + digits > p.source.len) return p.fail(at, "invalid escape");
        const hex = p.source[p.i + 2 ..][0..digits];
        const cp = std.fmt.parseInt(u21, hex, 16) catch return p.fail(at, "invalid escape");
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return p.fail(at, "invalid escape");
        try out.appendSlice(p.arena, buf[0..len]);
        p.i += 2 + digits;
    }

    /// A heredoc from its `<<`: the lines up to the one holding only the marker, each
    /// ending with a line break. `<<-` strips the indentation the lines share.
    fn heredoc(p: *Parser) Error![]const u8 {
        const start = p.i;
        p.i += 2;
        const indented = p.peek(0) == '-';
        if (indented) p.i += 1;
        const marker = p.identifier() orelse return p.fail(start, "expected a heredoc marker");
        if (p.peek(0) == '\r') p.i += 1;
        if (p.peek(0) != '\n') return p.fail(p.i, "expected a line break after the marker");
        p.i += 1;
        var lines: std.ArrayList([]const u8) = .empty;
        while (true) {
            if (p.i >= p.source.len) return p.fail(start, "unterminated heredoc");
            const end = std.mem.indexOfScalarPos(u8, p.source, p.i, '\n') orelse p.source.len;
            const line = std.mem.trimEnd(u8, p.source[p.i..end], "\r");
            if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), marker)) {
                // The closing line's line break ends the attribute.
                p.i += std.mem.indexOf(u8, p.source[p.i..end], marker).? + marker.len;
                break;
            }
            try lines.append(p.arena, line);
            p.i = @min(end + 1, p.source.len);
        }
        var strip: usize = std.math.maxInt(usize);
        if (indented) for (lines.items) |line| {
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            strip = @min(strip, std.mem.indexOfNone(u8, line, " \t").?);
        };
        var out: std.ArrayList(u8) = .empty;
        for (lines.items) |line| {
            const text = if (indented) line[@min(strip, line.len)..] else line;
            var i: usize = 0;
            while (i < text.len) {
                if (std.mem.startsWith(u8, text[i..], "$${") or
                    std.mem.startsWith(u8, text[i..], "%%{"))
                {
                    try out.appendSlice(p.arena, text[i + 1 .. i + 3]);
                    i += 3;
                } else {
                    try out.append(p.arena, text[i]);
                    i += 1;
                }
            }
            try out.append(p.arena, '\n');
        }
        return out.items;
    }
};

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

test "attributes, blocks, and labels" {
    try expectParse(
        \\# A comment.
        \\name    = "demo" // another
        \\port    = 8080
        \\ratio   = -0.5e1
        \\debug   = false
        \\nothing = null
        \\tags    = ["a", "b",
        \\  "c",]
        \\meta    = { owner = "me", "x-y": 1, nested = { on = true } }
        \\/* A block
        \\   comment. */
        \\resource "aws_s3_bucket" "logs" {
        \\  bucket = "logs"
        \\  versioning {
        \\    enabled = true
        \\  }
        \\}
        \\resource "aws_s3_bucket" "data" { bucket = "data" }
        \\provisioner "file" { source = "a" }
        \\provisioner "file" { source = "b" }
        \\empty {}
    ,
        \\{"name": "demo", "port": 8080, "ratio": -5.0, "debug": false, "nothing": null,
        \\ "tags": ["a", "b", "c"],
        \\ "meta": {"owner": "me", "x-y": 1, "nested": {"on": true}},
        \\ "resource": {"aws_s3_bucket": {
        \\   "logs": {"bucket": "logs", "versioning": {"enabled": true}},
        \\   "data": {"bucket": "data"}}},
        \\ "provisioner": {"file": [{"source": "a"}, {"source": "b"}]},
        \\ "empty": {}}
    );
}

test "strings, templates, and heredocs" {
    try expectParse(
        \\a = "tab\t\"q\" \u00e9 \U0001F40D"
        \\b = "hello ${var.name}, %{ if x }y%{ endif } ${f("}")}"
        \\c = "$${not} %%{this}"
        \\d = <<EOT
        \\  kept
        \\    as is
        \\EOT
        \\e = <<-EOT
        \\    stripped
        \\      two
        \\    EOT
        \\f = [<<X
        \\in a list
        \\X
        \\]
    ,
        \\{"a": "tab\t\"q\" \u00e9 \ud83d\udc0d",
        \\ "b": "hello ${var.name}, %{ if x }y%{ endif } ${f(\"}\")}",
        \\ "c": "${not} %{this}", "d": "  kept\n    as is\n", "e": "stripped\n  two\n",
        \\ "f": ["in a list\n"]}
    );
    try expectParse("", "{}");
    try expectParse("\xEF\xBB\xBFa = 1\r\nb = 2\r\n", "{\"a\": 1, \"b\": 2}");
}

test "syntax errors carry a position" {
    try expectError("a = var.x\n", 1, 5);
    try expectError("a = 1 + 2\n", 1, 7);
    try expectError("a = upper(\"x\")\n", 1, 5);
    try expectError("a = [1, b]\n", 1, 9);
    try expectError("a = 1\na = 2\n", 2, 1);
    try expectError("a = 1\na \"x\" {}\n", 2, 1);
    try expectError("b {\n  c = 1\n", 3, 1);
    try expectError("a = \"open\n", 1, 5);
    try expectError("a = \"\\q\"\n", 1, 6);
    try expectError("a = <<EOT\nx\n", 1, 5);
    try expectError("a = 1x\n", 1, 5);
    try expectError("a = { b = 1, b = 2 }\n", 1, 14);
    try expectError("}\n", 1, 1);
    try expectError("a /* open\n", 1, 3);
    try expectError("= 1\n", 1, 1);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(a, "a = ");
    for (0..max_depth + 2) |_| try deep.append(a, '[');
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(a, deep.items, &diag));
    try testing.expectEqualStrings("nesting is too deep", diag.message);
}

test spans {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try spans(arena.allocator(), "a = 1\nb \"x\" {\n  c = [1]\n}\n");
    try testing.expectEqual(3, found.len);
    try testing.expectEqualStrings("a", found[0].path[0]);
    try testing.expectEqual(4, found[0].offset);
    try testing.expectEqual(3, found[2].path.len);
}
