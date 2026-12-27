//! Parses `.proto` files: proto3, proto2, and editions. What it keeps is what a client has to
//! know: messages, enums, services, their comments, and options; the rest (extensions, reserved
//! numbers) it only reads over.
//! https://protobuf.dev/reference/protobuf/edition-2023-spec/

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{SyntaxError};

/// Where a file stops being one, and why.
pub const Diagnostic = struct {
    line: u32 = 0,
    column: u32 = 0,
    message: []const u8 = "",

    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}: {s}", .{ d.line, d.column, d.message });
    }
};

pub const File = struct {
    /// Empty without one.
    package: []const u8 = "",
    syntax: enum { proto2, proto3, editions } = .proto2,
    imports: []const []const u8 = &.{},
    messages: []const Message = &.{},
    enums: []const Enum = &.{},
    services: []const Service = &.{},
    options: []const Option = &.{},
};

pub const Message = struct {
    name: []const u8,
    /// With its package and the messages it is in.
    full_name: []const u8,
    doc: []const u8 = "",
    fields: []const Field = &.{},
    messages: []const Message = &.{},
    enums: []const Enum = &.{},
    options: []const Option = &.{},
};

pub const Field = struct {
    name: []const u8,
    json_name: []const u8,
    number: i64,
    label: enum { none, optional, required, repeated } = .none,
    type: TypeName,
    /// For a map, its keys' type; `type` is the values'.
    map_key: ?TypeName = null,
    oneof: ?[]const u8 = null,
    /// Proto2's `group`, which is between tags on the wire.
    is_group: bool = false,
    options: []const Option = &.{},
    doc: []const u8 = "",
};

pub const TypeName = union(enum) {
    scalar: Scalar,
    /// As it is written: `Book`, `v1.Book`, `.shop.v1.Book`.
    named: []const u8,
};

pub const Scalar = enum {
    double,
    float,
    int32,
    int64,
    uint32,
    uint64,
    sint32,
    sint64,
    fixed32,
    fixed64,
    sfixed32,
    sfixed64,
    bool,
    string,
    bytes,
};

pub const Enum = struct {
    name: []const u8,
    full_name: []const u8,
    values: []const Named = &.{},
    options: []const Option = &.{},

    pub const Named = struct { name: []const u8, number: i32 };
};

pub const Service = struct {
    name: []const u8,
    full_name: []const u8,
    doc: []const u8 = "",
    methods: []const Method = &.{},
    options: []const Option = &.{},
};

pub const Method = struct {
    name: []const u8,
    doc: []const u8 = "",
    input: []const u8,
    output: []const u8,
    is_client_streaming: bool = false,
    is_server_streaming: bool = false,
    options: []const Option = &.{},
};

/// `(google.api.http).get = "/v1/books"` as its name without spaces and its value.
pub const Option = struct {
    name: []const u8,
    value: OptionValue,
};

pub const OptionValue = union(enum) {
    /// A name or a number, as it is written.
    word: []const u8,
    string: []const u8,
    list: []const OptionValue,
    message: []const Option,
};

/// The last of `options` called `name`.
pub fn option(options: []const Option, name: []const u8) ?OptionValue {
    var i = options.len;
    while (i > 0) {
        i -= 1;
        const own = std.mem.trimStart(u8, options[i].name, ".");
        if (std.mem.eql(u8, own, name)) return options[i].value;
    }
    return null;
}

pub fn isTrue(options: []const Option, name: []const u8) bool {
    const value = option(options, name) orelse return false;
    return value == .word and std.mem.eql(u8, value.word, "true");
}

/// All memory is in `arena`; texts without an escape in them are parts of `source`.
pub fn parse(arena: Allocator, source: []const u8, diagnostic: *Diagnostic) Error!File {
    var p: Parser = .{ .arena = arena, .source = source, .diagnostic = diagnostic };
    try p.advance();
    return p.file();
}

/// Messages within messages, and values within options.
const max_depth = 64;

const Token = struct {
    kind: enum { word, number, string, symbol, end },
    /// As written; a string's is what it stands for.
    text: []const u8 = "",
    start: usize = 0,
    /// The comment right above it.
    leading: []const u8 = "",
};

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    diagnostic: *Diagnostic,
    pos: usize = 0,
    token: Token = .{ .kind = .end },
    /// The comment after the token before this one, on its line.
    trailing: []const u8 = "",
    depth: usize = 0,

    fn fail(p: *Parser, at: usize, message: []const u8) Error {
        const before = p.source[0..@min(at, p.source.len)];
        const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |nl| nl + 1 else 0;
        p.diagnostic.* = .{
            .line = @intCast(std.mem.countScalar(u8, before, '\n') + 1),
            .column = @intCast(before.len - line_start + 1),
            .message = message,
        };
        return error.SyntaxError;
    }

    fn unexpected(p: *Parser, message: []const u8) Error {
        return p.fail(p.token.start, message);
    }

    // -- Tokens ------------------------------------------------------------------------------

    /// Reads the next token into `token`.
    fn advance(p: *Parser) Error!void {
        try p.skipSpace();
        const start = p.pos;
        const leading = p.token.leading;
        p.token = .{ .kind = .end, .start = start, .leading = leading };
        if (start >= p.source.len) return;
        const c = p.source[start];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (p.pos < p.source.len and isWordByte(p.source[p.pos])) p.pos += 1;
            p.token.kind = .word;
        } else if (std.ascii.isDigit(c) or c == '.' and p.pos + 1 < p.source.len and
            std.ascii.isDigit(p.source[p.pos + 1]))
        {
            while (p.pos < p.source.len) : (p.pos += 1) {
                const d = p.source[p.pos];
                const is_exponent = (d == '-' or d == '+') and
                    (p.source[p.pos - 1] == 'e' or p.source[p.pos - 1] == 'E') and
                    !std.ascii.startsWithIgnoreCase(p.source[start..], "0x");
                if (!isWordByte(d) and d != '.' and !is_exponent) break;
            }
            p.token.kind = .number;
        } else if (c == '"' or c == '\'') {
            p.token.kind = .string;
            p.token.text = try p.string();
            return;
        } else {
            p.pos += 1;
            p.token.kind = .symbol;
        }
        p.token.text = p.source[start..p.pos];
    }

    fn isWordByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    /// Skips white space and comments, and keeps the comments that belong to a token.
    fn skipSpace(p: *Parser) Error!void {
        const s = p.source;
        var comment: std.ArrayList(u8) = .empty;
        p.trailing = "";
        // Line feeds since the last thing that is not space: one ends a line, two a comment.
        var feeds: usize = 0;
        var is_first = p.pos == 0;
        while (p.pos < s.len) {
            const c = s[p.pos];
            if (c == '\n') {
                feeds += 1;
                if (feeds == 2) comment.clearRetainingCapacity();
                p.pos += 1;
                continue;
            }
            if (std.ascii.isWhitespace(c)) {
                p.pos += 1;
                continue;
            }
            if (std.mem.startsWith(u8, s[p.pos..], "\u{feff}") and p.pos == 0) {
                p.pos += 3;
                continue;
            }
            const is_line = std.mem.startsWith(u8, s[p.pos..], "//");
            if (!is_line and !std.mem.startsWith(u8, s[p.pos..], "/*")) break;
            const start = p.pos + 2;
            const end = if (is_line)
                std.mem.findScalarPos(u8, s, start, '\n') orelse s.len
            else
                std.mem.findPos(u8, s, start, "*/") orelse
                    return p.fail(p.pos, "a comment that does not end");
            p.pos = if (is_line) end else end + 2;
            const is_trailing = feeds == 0 and !is_first;
            is_first = false;
            const before = comment.items.len;
            var lines = std.mem.splitScalar(u8, s[start..end], '\n');
            while (lines.next()) |raw| {
                var line = std.mem.trim(u8, raw, " \t\r");
                if (!is_line and std.mem.startsWith(u8, line, "*"))
                    line = std.mem.trimStart(u8, line[1..], " ");
                try comment.appendSlice(p.arena, line);
                try comment.append(p.arena, '\n');
            }
            if (is_trailing) {
                p.trailing = try p.arena.dupe(u8, comment.items[before..]);
                comment.clearRetainingCapacity();
            }
            feeds = 0;
        }
        p.token.leading = comment.items;
    }

    /// The string at `pos`, without its quotes and escapes.
    fn string(p: *Parser) Error![]const u8 {
        const s = p.source;
        const start = p.pos;
        const quote = s[start];
        var out: std.ArrayList(u8) = .empty;
        p.pos += 1;
        while (true) {
            if (p.pos >= s.len or s[p.pos] == '\n')
                return p.fail(start, "a string that does not end");
            const c = s[p.pos];
            p.pos += 1;
            if (c == quote) return out.items;
            if (c != '\\') {
                try out.append(p.arena, c);
                continue;
            }
            if (p.pos >= s.len) continue;
            const e = s[p.pos];
            p.pos += 1;
            switch (e) {
                'n' => try out.append(p.arena, '\n'),
                't' => try out.append(p.arena, '\t'),
                'r' => try out.append(p.arena, '\r'),
                'a' => try out.append(p.arena, 7),
                'b' => try out.append(p.arena, 8),
                'f' => try out.append(p.arena, 12),
                'v' => try out.append(p.arena, 11),
                'x', 'X' => try out.append(p.arena, @truncate(try p.digits(2, 16))),
                'u' => try p.codepoint(&out, try p.digits(4, 16)),
                'U' => try p.codepoint(&out, try p.digits(8, 16)),
                '0'...'7' => {
                    p.pos -= 1;
                    try out.append(p.arena, @truncate(try p.digits(3, 8)));
                },
                '\\', '\'', '"', '?' => try out.append(p.arena, e),
                else => return p.fail(p.pos - 2, "not an escape sequence"),
            }
        }
    }

    fn digits(p: *Parser, max: usize, base: u8) Error!u32 {
        const start = p.pos;
        var value: u32 = 0;
        while (p.pos < p.source.len and p.pos - start < max) : (p.pos += 1) {
            const digit = std.fmt.charToDigit(p.source[p.pos], base) catch break;
            value = value *% base +% digit;
        }
        if (p.pos == start) return p.fail(start, "a digit is missing");
        return value;
    }

    fn codepoint(p: *Parser, out: *std.ArrayList(u8), value: u32) Error!void {
        var buffer: [4]u8 = undefined;
        const c = std.math.cast(u21, value) orelse return p.fail(p.pos, "not a character");
        const len = std.unicode.utf8Encode(c, &buffer) catch
            return p.fail(p.pos, "not a character");
        try out.appendSlice(p.arena, buffer[0..len]);
    }

    fn is(p: *const Parser, text: []const u8) bool {
        return p.token.kind != .string and std.mem.eql(u8, p.token.text, text);
    }

    fn take(p: *Parser, text: []const u8) Error!bool {
        if (!p.is(text)) return false;
        try p.advance();
        return true;
    }

    fn need(p: *Parser, comptime text: []const u8) Error!void {
        if (!try p.take(text)) return p.unexpected("expected '" ++ text ++ "'");
    }

    fn word(p: *Parser) Error![]const u8 {
        if (p.token.kind != .word) return p.unexpected("expected a name");
        const text = p.token.text;
        try p.advance();
        return text;
    }

    /// `a.b.c`, or with a leading dot.
    fn path(p: *Parser) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (try p.take(".")) try out.append(p.arena, '.');
        while (true) {
            try out.appendSlice(p.arena, try p.word());
            if (!try p.take(".")) return out.items;
            try out.append(p.arena, '.');
        }
    }

    /// Adjacent strings are one.
    fn quoted(p: *Parser) Error![]const u8 {
        if (p.token.kind != .string) return p.unexpected("expected a string");
        var out: []const u8 = p.token.text;
        try p.advance();
        while (p.token.kind == .string) {
            out = try std.mem.concat(p.arena, u8, &.{ out, p.token.text });
            try p.advance();
        }
        return out;
    }

    fn integer(p: *Parser) Error!i64 {
        const is_negative = try p.take("-");
        if (p.token.kind != .number) return p.unexpected("expected a number");
        const t = p.token.text;
        const is_octal = t.len > 1 and t[0] == '0' and std.ascii.isDigit(t[1]);
        const value = std.fmt.parseInt(i64, t, if (is_octal) 8 else 0) catch
            return p.unexpected("not a number that fits");
        try p.advance();
        return if (is_negative) -value else value;
    }

    /// Reads over everything up to the `;` or the block that ends the statement.
    fn skipStatement(p: *Parser) Error!void {
        var open: usize = 0;
        while (p.token.kind != .end) {
            const closes = p.is("}") or p.is("]") or p.is(")");
            if (closes and open == 0) return p.unexpected("expected ';'");
            if (p.is("{") or p.is("[") or p.is("(")) open += 1;
            if (closes) open -= 1;
            const ends = open == 0 and (p.is(";") or p.is("}"));
            try p.advance();
            if (ends) return;
        }
        return p.unexpected("the file ends in a statement");
    }

    fn descend(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > max_depth) return p.unexpected("nested too deeply");
    }

    /// The comment of a statement that began with `leading` and has just ended with `;`.
    fn docOf(p: *const Parser, leading: []const u8) []const u8 {
        return if (leading.len > 0) leading else p.trailing;
    }

    // -- Statements --------------------------------------------------------------------------

    fn file(p: *Parser) Error!File {
        var f: File = .{};
        var imports: std.ArrayList([]const u8) = .empty;
        var body: Body = .{};
        while (p.token.kind != .end) {
            const leading = p.token.leading;
            if (try p.take(";")) continue;
            if (p.is("syntax") or p.is("edition")) {
                const is_edition = p.is("edition");
                try p.advance();
                try p.need("=");
                const at = p.token.start;
                const name = try p.quoted();
                f.syntax = if (is_edition)
                    .editions
                else if (std.mem.eql(u8, name, "proto3"))
                    .proto3
                else if (std.mem.eql(u8, name, "proto2"))
                    .proto2
                else
                    return p.fail(at, "a syntax that is not known");
                try p.need(";");
            } else if (try p.take("package")) {
                f.package = try p.path();
                try p.need(";");
            } else if (try p.take("import")) {
                // `option` ones are for options alone (edition 2024).
                const for_options = p.is("option");
                if (p.token.kind == .word) try p.advance();
                const name = try p.quoted();
                if (!for_options) try imports.append(p.arena, name);
                try p.need(";");
            } else if (p.is("service")) {
                try body.services.append(p.arena, try p.service(f.package, leading));
            } else if (!try p.declaration(&body, f.package, leading)) {
                return p.unexpected("expected a message, an enum, or a service");
            }
        }
        f.imports = imports.items;
        f.messages = body.messages.items;
        f.enums = body.enums.items;
        f.services = body.services.items;
        f.options = body.options.items;
        return f;
    }

    const Body = struct {
        messages: std.ArrayList(Message) = .empty,
        enums: std.ArrayList(Enum) = .empty,
        services: std.ArrayList(Service) = .empty,
        options: std.ArrayList(Option) = .empty,
        fields: std.ArrayList(Field) = .empty,
    };

    /// What a file and a message both may have; false when it is something else.
    fn declaration(
        p: *Parser,
        body: *Body,
        scope: []const u8,
        leading: []const u8,
    ) Error!bool {
        // Who may use it (edition 2024).
        if (p.is("export") or p.is("local")) {
            const next = std.mem.trimStart(u8, p.source[p.pos..], " \t\r\n");
            if (std.mem.startsWith(u8, next, "message ") or std.mem.startsWith(u8, next, "enum "))
                try p.advance();
        }
        if (try p.take("message")) {
            try body.messages.append(p.arena, try p.messageBody(try p.word(), scope, leading));
        } else if (try p.take("enum")) {
            try body.enums.append(p.arena, try p.enumeration(scope));
        } else if (try p.take("option")) {
            try body.options.append(p.arena, try p.assignment());
            try p.need(";");
        } else if (p.is("extend")) {
            // Extensions are not in JSON that others are to read.
            try p.skipStatement();
        } else return false;
        return true;
    }

    fn within(p: *Parser, scope: []const u8, name: []const u8) Allocator.Error![]const u8 {
        if (scope.len == 0) return name;
        return std.mem.concat(p.arena, u8, &.{ scope, ".", name });
    }

    /// From the `{` on.
    fn messageBody(
        p: *Parser,
        name: []const u8,
        scope: []const u8,
        leading: []const u8,
    ) Error!Message {
        try p.descend();
        defer p.depth -= 1;
        const full = try p.within(scope, name);
        var body: Body = .{};
        try p.need("{");
        while (!try p.take("}")) {
            const doc = p.token.leading;
            if (try p.take(";")) continue;
            if (p.is("reserved") or p.is("extensions")) {
                try p.skipStatement();
            } else if (p.is("oneof")) {
                try p.oneof(&body, full);
            } else if (!try p.declaration(&body, full, doc)) {
                try p.field(&body, full, null, doc);
            }
        }
        return .{
            .name = name,
            .full_name = full,
            .doc = leading,
            .fields = body.fields.items,
            .messages = body.messages.items,
            .enums = body.enums.items,
            .options = body.options.items,
        };
    }

    fn oneof(p: *Parser, body: *Body, scope: []const u8) Error!void {
        try p.need("oneof");
        const name = try p.word();
        try p.need("{");
        while (!try p.take("}")) {
            const doc = p.token.leading;
            if (try p.take(";")) continue;
            if (p.is("option")) {
                try p.skipStatement();
            } else try p.field(body, scope, name, doc);
        }
    }

    fn field(
        p: *Parser,
        body: *Body,
        scope: []const u8,
        oneof_name: ?[]const u8,
        leading: []const u8,
    ) Error!void {
        var f: Field = .{
            .name = "",
            .json_name = "",
            .number = 0,
            .type = undefined,
            .oneof = oneof_name,
        };
        if (oneof_name == null) {
            if (p.is("optional")) f.label = .optional;
            if (p.is("required")) f.label = .required;
            if (p.is("repeated")) f.label = .repeated;
            if (f.label != .none) try p.advance();
        }
        if (p.is("map") and p.pos < p.source.len and
            std.mem.startsWith(u8, std.mem.trimStart(u8, p.source[p.pos..], " \t\r\n"), "<"))
        {
            try p.advance();
            try p.need("<");
            f.map_key = try p.typeName();
            try p.need(",");
            f.type = try p.typeName();
            try p.need(">");
            f.label = .repeated;
        } else if (try p.take("group")) {
            // A message and a field in one (proto2).
            const name = try p.word();
            try p.need("=");
            f.number = try p.integer();
            if (p.is("[")) f.options = try p.fieldOptions();
            f.name = try std.ascii.allocLowerString(p.arena, name);
            f.json_name = f.name;
            f.type = .{ .named = name };
            f.is_group = true;
            f.doc = leading;
            try body.fields.append(p.arena, f);
            try body.messages.append(p.arena, try p.messageBody(name, scope, leading));
            return;
        } else f.type = try p.typeName();
        f.name = try p.word();
        f.json_name = try jsonName(p.arena, f.name);
        try p.need("=");
        f.number = try p.integer();
        if (p.is("[")) f.options = try p.fieldOptions();
        if (option(f.options, "json_name")) |name| if (name == .string) {
            f.json_name = name.string;
        };
        try p.need(";");
        f.doc = p.docOf(leading);
        try body.fields.append(p.arena, f);
    }

    fn typeName(p: *Parser) Error!TypeName {
        const name = try p.path();
        return if (std.meta.stringToEnum(Scalar, name)) |scalar|
            .{ .scalar = scalar }
        else
            .{ .named = name };
    }

    fn enumeration(p: *Parser, scope: []const u8) Error!Enum {
        const name = try p.word();
        var values: std.ArrayList(Enum.Named) = .empty;
        var options: std.ArrayList(Option) = .empty;
        try p.need("{");
        while (!try p.take("}")) {
            if (try p.take(";")) continue;
            // Values may have the names of what else may be here.
            if (p.is("option") or p.is("reserved")) {
                const next = std.mem.trimStart(u8, p.source[p.pos..], " \t\r\n");
                if (!std.mem.startsWith(u8, next, "=")) {
                    if (try p.take("option")) {
                        try options.append(p.arena, try p.assignment());
                        try p.need(";");
                    } else try p.skipStatement();
                    continue;
                }
            }
            const value = try p.word();
            try p.need("=");
            const at = p.token.start;
            const number = std.math.cast(i32, try p.integer()) orelse
                return p.fail(at, "not a number that fits");
            if (p.is("[")) _ = try p.fieldOptions();
            try p.need(";");
            try values.append(p.arena, .{ .name = value, .number = number });
        }
        return .{
            .name = name,
            .full_name = try p.within(scope, name),
            .values = values.items,
            .options = options.items,
        };
    }

    fn service(p: *Parser, scope: []const u8, leading: []const u8) Error!Service {
        try p.need("service");
        const name = try p.word();
        var methods: std.ArrayList(Method) = .empty;
        var options: std.ArrayList(Option) = .empty;
        try p.need("{");
        while (!try p.take("}")) {
            const doc = p.token.leading;
            if (try p.take(";")) continue;
            if (try p.take("option")) {
                try options.append(p.arena, try p.assignment());
                try p.need(";");
                continue;
            }
            try methods.append(p.arena, try p.method(doc));
        }
        return .{
            .name = name,
            .full_name = try p.within(scope, name),
            .doc = leading,
            .methods = methods.items,
            .options = options.items,
        };
    }

    fn method(p: *Parser, leading: []const u8) Error!Method {
        try p.need("rpc");
        var m: Method = .{ .name = try p.word(), .doc = leading, .input = "", .output = "" };
        m.input = try p.side(&m.is_client_streaming);
        try p.need("returns");
        m.output = try p.side(&m.is_server_streaming);
        if (try p.take("{")) {
            var options: std.ArrayList(Option) = .empty;
            while (!try p.take("}")) {
                if (try p.take(";")) continue;
                try p.need("option");
                try options.append(p.arena, try p.assignment());
                try p.need(";");
            }
            m.options = options.items;
        } else {
            try p.need(";");
            m.doc = p.docOf(leading);
        }
        return m;
    }

    /// `(stream Book)`.
    fn side(p: *Parser, is_streaming: *bool) Error![]const u8 {
        try p.need("(");
        var name: []const u8 = undefined;
        if (p.is("stream")) {
            // A message may be called that.
            try p.advance();
            if (p.is(")")) {
                name = "stream";
            } else if (p.is(".") and !std.ascii.isWhitespace(p.source[p.token.start - 1])) {
                name = try std.mem.concat(p.arena, u8, &.{ "stream", try p.path() });
            } else {
                is_streaming.* = true;
                name = try p.path();
            }
        } else name = try p.path();
        try p.need(")");
        return name;
    }

    // -- Options -----------------------------------------------------------------------------

    fn fieldOptions(p: *Parser) Error![]const Option {
        try p.need("[");
        var list: std.ArrayList(Option) = .empty;
        while (true) {
            try list.append(p.arena, try p.assignment());
            if (!try p.take(",")) break;
        }
        try p.need("]");
        return list.items;
    }

    /// `(a.b).c = value`.
    fn assignment(p: *Parser) Error!Option {
        var name: std.ArrayList(u8) = .empty;
        while (true) {
            if (try p.take("(")) {
                const extension = std.mem.trimStart(u8, try p.path(), ".");
                try name.print(p.arena, "({s})", .{extension});
                try p.need(")");
            } else try name.appendSlice(p.arena, try p.word());
            if (!try p.take(".")) break;
            try name.append(p.arena, '.');
        }
        try p.need("=");
        return .{ .name = name.items, .value = try p.optionValue() };
    }

    fn optionValue(p: *Parser) Error!OptionValue {
        try p.descend();
        defer p.depth -= 1;
        if (p.token.kind == .string) return .{ .string = try p.quoted() };
        if (p.is("{") or p.is("<")) return .{ .message = try p.aggregate() };
        if (try p.take("[")) {
            var list: std.ArrayList(OptionValue) = .empty;
            while (!try p.take("]")) {
                try list.append(p.arena, try p.optionValue());
                if (!try p.take(",") and !p.is("]")) return p.unexpected("expected ',' or ']'");
            }
            return .{ .list = list.items };
        }
        const is_negative = try p.take("-");
        if (!is_negative) _ = try p.take("+");
        if (p.token.kind != .word and p.token.kind != .number)
            return p.unexpected("expected a value");
        const token = p.token;
        // `Enum.VALUE` is not a value, but some write it.
        const value = if (token.kind == .word) try p.path() else value: {
            try p.advance();
            break :value token.text;
        };
        if (!is_negative) return .{ .word = value };
        return .{ .word = try std.mem.concat(p.arena, u8, &.{ "-", value }) };
    }

    /// A message in protobuf's text format.
    fn aggregate(p: *Parser) Error![]const Option {
        const end: []const u8 = if (p.is("<")) ">" else "}";
        try p.advance();
        var list: std.ArrayList(Option) = .empty;
        while (!try p.take(end)) {
            var name: std.ArrayList(u8) = .empty;
            if (try p.take("[")) {
                while (!p.is("]")) {
                    if (p.token.kind == .end) return p.unexpected("expected ']'");
                    try name.appendSlice(p.arena, p.token.text);
                    try p.advance();
                }
                try p.advance();
            } else try name.appendSlice(p.arena, try p.word());
            // The colon may be left out before a message.
            if (!try p.take(":") and !p.is("{") and !p.is("<"))
                return p.unexpected("expected ':'");
            try list.append(p.arena, .{ .name = name.items, .value = try p.optionValue() });
            if (!try p.take(",")) _ = try p.take(";");
        }
        return list.items;
    }
};

/// `page_size` as `pageSize`: how protobuf's JSON calls a field.
pub fn jsonName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, name.len);
    var is_upper = false;
    for (name) |c| {
        if (c == '_') {
            is_upper = true;
            continue;
        }
        out.appendAssumeCapacity(if (is_upper) std.ascii.toUpper(c) else c);
        is_upper = false;
    }
    return out.items;
}

const testing = std.testing;

fn parseText(arena: Allocator, source: []const u8) !File {
    var d: Diagnostic = .{};
    return parse(arena, source, &d) catch |err| {
        std.debug.print("{f}\n", .{d});
        return err;
    };
}

test parse {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const f = try parseText(state.allocator(),
        \\// The licence.
        \\
        \\syntax = "proto3"; // here
        \\package shop.v1;
        \\import public "a.proto"; import 'b' ".proto";
        \\option go_package = "x;y";
        \\// Sells
        \\// things.
        \\service Shop {
        \\  option (google.api.default_host) = "shop.example";
        \\  /* Finds
        \\   * one. */
        \\  rpc Get(GetRequest) returns (stream .shop.v1.Item) {
        \\    option (google.api.http) = {
        \\      get: "/v1/{name=items/*}"
        \\      additional_bindings { post: "/v1/x" body: "*" },
        \\      list: [1, -2.5e-3, inf]; [a.b/c]: <x: 1>
        \\    };
        \\    option idempotency_level = NO_SIDE_EFFECTS;
        \\  }
        \\  rpc Put(stream stream) returns (stream); // At the end.
        \\}
        \\message GetRequest {
        \\  reserved 4, 9 to max; reserved "x";
        \\  optional int64 page_size_2 = 1 [json_name = "size\x21\u00e9", deprecated=true];
        \\  map<string, Inner.Kind> map = 2; // A map.
        \\  oneof message { string text = 3; Inner inner = 0x5; }
        \\  repeated message.v1 message_ = 6;
        \\
        \\  // Not of what follows.
        \\
        \\  message Inner {
        \\    enum Kind { option allow_alias = true; option = 0; B = -1 [(x) = {}]; }
        \\  }
        \\}
    );
    try testing.expectEqualStrings("shop.v1", f.package);
    try testing.expectEqualStrings("b.proto", f.imports[1]);
    const shop = f.services[0];
    try testing.expectEqualStrings("Sells\nthings.\n", shop.doc);
    const get = shop.methods[0];
    try testing.expectEqualStrings("Finds\none.\n", get.doc);
    try testing.expect(get.is_server_streaming and !get.is_client_streaming);
    const http = option(get.options, "(google.api.http)").?.message;
    try testing.expectEqualStrings("/v1/{name=items/*}", option(http, "get").?.string);
    try testing.expectEqualStrings("*", option(http[1].value.message, "body").?.string);
    try testing.expectEqualStrings("-2.5e-3", option(http, "list").?.list[1].word);
    const other = shop.methods[1];
    try testing.expectEqualStrings("At the end.\n", other.doc);
    try testing.expectEqualStrings("stream", other.input);
    try testing.expectEqualStrings("stream", other.output);
    try testing.expect(other.is_client_streaming and !other.is_server_streaming);
    const request = f.messages[0];
    try testing.expectEqualStrings("size!\u{e9}", request.fields[0].json_name);
    try testing.expect(isTrue(request.fields[0].options, "deprecated"));
    try testing.expectEqualStrings("A map.\n", request.fields[1].doc);
    try testing.expectEqual(Scalar.string, request.fields[1].map_key.?.scalar);
    try testing.expectEqualStrings("message", request.fields[3].oneof.?);
    try testing.expectEqualStrings("message.v1", request.fields[4].type.named);
    const inner = request.messages[0];
    try testing.expectEqualStrings("", inner.doc);
    try testing.expectEqualStrings("shop.v1.GetRequest.Inner.Kind", inner.enums[0].full_name);
    try testing.expectEqual(-1, inner.enums[0].values[1].number);
}

test "what is not a file" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    for ([_][]const u8{
        "message",
        "message A { string }",
        "message A { string a = x; }",
        "/* x",
        "syntax = \"x",
        "message A {",
        "enum E { A = 99999999999; }",
        "service S { rpc A(B) returns C; }",
        "option a = {",
        "option a = \"\\q\";",
        "extend A { ",
        "option a = { [",
        "}",
        "message A ] {}",
        "message A { reserved 1 }",
        "option a = \"\\Uffffffff\";",
    }) |source| {
        var d: Diagnostic = .{};
        try testing.expectError(error.SyntaxError, parse(state.allocator(), source, &d));
        try testing.expect(d.message.len > 0 and d.line == 1);
    }
    var deep: std.ArrayList(u8) = .empty;
    for (0..10_000) |_| try deep.appendSlice(state.allocator(), "message A {");
    var d: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(state.allocator(), deep.items, &d));
}
