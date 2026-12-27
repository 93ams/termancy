//! Writes a `model.Model` as Zig, formatted as `zig fmt` would leave it.
//!
//! The description of an API is somebody else's text, and what is written here is compiled and
//! run. So nothing of it reaches a file but through two functions: `string`, a literal in
//! which only printable ASCII stands for itself, and `identifier`, a bare name or a quoted
//! one that is escaped as strings are. Nothing of it is written into a comment.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Model = @import("model.zig").Model;
const Type = @import("model.zig").Type;
const Field = @import("model.zig").Field;

/// `operations.zig`: the API and each of its operations, as data.
pub fn operations(w: *Writer, m: *const Model) Writer.Error!void {
    try w.writeAll(
        \\//! The operations of the API, as commands, for `src/main.zig`.
        \\//!
        \\//! Written by `termancy cli generate`, which refuses to replace it once it is edited:
        \\//! change the API's description, or add commands of your own beside these.
        \\
        \\const cli = @import("cli");
        \\const runtime = @import("runtime.zig");
        \\
        \\
    );
    if (m.login) |login| {
        try w.writeAll("const login = @import(\"login.zig\").For(");
        try literal(w, login, 0, .lines);
        try w.print(", @import(\"../{s}\"));\n", .{m.client});
    }
    try w.writeAll(if (m.schema == null)
        "const api = runtime.Commands("
    else
        "const api = @import(\"grpc.zig\").Commands(");
    try literal(w, m.api, 0, .lines);
    try w.writeAll(", @import(");
    try w.print("\"../{s}\"", .{m.client});
    try w.writeAll(
        \\).configure,
    );
    try w.writeAll(if (m.login == null) " null" else " &login.source");
    try w.writeAll(
        \\);
        \\
        \\/// For the root command's `.persistent_flags`.
        \\pub const flags = api.flags;
        \\
        \\/// For the root command's `.subcommands`.
        \\pub const commands = [_]cli.Command{
    );
    const has_users = if (m.login) |*login| login.hasUsers() else false;
    // As zig fmt has them.
    for (m.groups.values()) |group| {
        if (group.operations.items.len > 0) break try w.writeByte('\n');
    }
    if (has_users) try w.writeAll("    login.login,\n    login.logout,\n");
    for (m.groups.values()) |group| {
        if (group.operations.items.len == 0) continue;
        try w.writeAll("    api.group(");
        try string(w, group.name);
        try w.writeAll(", ");
        try string(w, group.summary);
        try w.writeAll(", &.{\n");
        for (group.operations.items) |op| {
            try w.writeAll("        ");
            try constant(w, group.name, op.name);
            try w.writeAll(",\n");
        }
        try w.writeAll("    }),\n");
    }
    try w.writeAll(
        \\};
        \\
        \\/// The same with the flags in each, for a root command that has persistent flags already.
        \\pub const commands_with_flags = api.withFlags(commands);
        \\
    );
    if (m.within.len > 0) {
        try w.writeAll("\n/// All of them in one group.\npub const command = cli.command(.{\n");
        try w.writeAll("    .name = ");
        try string(w, m.within);
        try w.writeAll(",\n    .summary = ");
        try string(w, if (m.title.len > 0) m.title else "The commands of the API");
        try w.writeAll(
            \\,
            \\    .persistent_flags = flags,
            \\    .subcommands = commands,
            \\});
            \\
        );
    }
    for (m.groups.values()) |group| for (group.operations.items) |op| {
        try w.writeAll("\nconst ");
        try constant(w, group.name, op.name);
        try w.writeAll(": cli.Command = api.command(");
        try literal(w, op, 0, .lines);
        try w.writeAll(");\n");
    };
    try w.writeAll(
        \\
        \\test "every command has its help" {
        \\    try runtime.check(&commands);
        \\}
        \\
    );
}

/// `schema.zig`, for native gRPC: what is on the wire of each message, as data.
pub fn schema(w: *Writer, m: *const Model) Writer.Error!void {
    try w.writeAll(
        \\//! The API's messages as gRPC sends them, for `grpc.zig`.
        \\//!
        \\//! Written by `termancy cli generate`, which refuses to replace it once it is edited.
        \\
        \\const Schema = @import("sys").protobuf.Schema;
        \\
        \\pub const schema: Schema =
    );
    try w.writeByte(' ');
    try literal(w, m.schema.?, 0, .lines);
    try w.writeAll(";\n");
}

/// `pets get`: what the group and the command are called has no space, so no other constant
/// can be called the same, nor can anything else.
fn constant(w: *Writer, group: []const u8, name: []const u8) Writer.Error!void {
    try w.writeAll("@\"");
    try escaped(w, group);
    try w.writeByte(' ');
    try escaped(w, name);
    try w.writeByte('"');
}

const Layout = enum { line, lines };

/// `value` as a Zig literal without its type, leaving out the fields that have their default.
/// `lines` gives each of its own fields, and each struct in a list, a line.
fn literal(w: *Writer, value: anytype, indent: usize, layout: Layout) Writer.Error!void {
    const T = @TypeOf(value);
    if (T == []const u8) return string(w, value);
    switch (@typeInfo(T)) {
        .bool => try w.print("{}", .{value}),
        .int, .comptime_int => try w.print("{d}", .{value}),
        .@"enum" => {
            try w.writeByte('.');
            try identifier(w, @tagName(value));
        },
        .optional => if (value) |v| try literal(w, v, indent, layout) else try w.writeAll("null"),
        .@"union" => switch (value) {
            inline else => |payload, tag| if (@TypeOf(payload) == void) {
                try w.writeAll("." ++ @tagName(tag));
            } else {
                try w.writeAll(".{ .");
                try identifier(w, @tagName(tag));
                try w.writeAll(" = ");
                try literal(w, payload, indent, .line);
                try w.writeAll(" }");
            },
        },
        .pointer => |pointer| {
            if (pointer.size != .slice) @compileError("no literal for " ++ @typeName(T));
            if (value.len == 0) return w.writeAll("&.{}");
            if (layout == .lines and @typeInfo(pointer.child) == .@"struct") {
                try w.writeAll("&.{\n");
                for (value) |item| {
                    try w.splatByteAll(' ', indent + 4);
                    try literal(w, item, indent + 4, .line);
                    try w.writeAll(",\n");
                }
                try w.splatByteAll(' ', indent);
                return w.writeByte('}');
            }
            // `zig fmt` has no spaces around one item, but for a struct's own.
            const pad = value.len > 1;
            try w.writeAll(if (pad) "&.{ " else "&.{");
            for (value, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try literal(w, item, indent, .line);
            }
            try w.writeAll(if (pad) " }" else "}");
        },
        .@"struct" => {
            var first = true;
            inline for (comptime std.meta.fieldNames(T)) |name| {
                const field_value = @field(value, name);
                if (!isDefault(T, name, field_value)) {
                    try w.writeAll(if (first)
                        (if (layout == .lines) ".{\n" else ".{ ")
                    else if (layout == .lines) "" else ", ");
                    first = false;
                    if (layout == .lines) try w.splatByteAll(' ', indent + 4);
                    try w.writeByte('.');
                    try identifier(w, name);
                    try w.writeAll(" = ");
                    try literal(w, field_value, indent + 4, layout);
                    if (layout == .lines) try w.writeAll(",\n");
                }
            }
            if (first) return w.writeAll(".{}");
            if (layout == .lines) {
                try w.splatByteAll(' ', indent);
                return w.writeByte('}');
            }
            try w.writeAll(" }");
        },
        else => @compileError("no literal for " ++ @typeName(T)),
    }
}

fn isDefault(comptime T: type, comptime name: []const u8, value: anytype) bool {
    const V = @TypeOf(value);
    const either = comptime default: {
        const info = @typeInfo(T).@"struct";
        for (info.field_names, info.field_attrs) |other, attrs| {
            if (std.mem.eql(u8, other, name)) break :default attrs.defaultValue(V);
        }
        unreachable;
    };
    const default = either orelse return false;
    return switch (@typeInfo(V)) {
        .pointer => value.len == 0 and default.len == 0 or
            V == []const u8 and std.mem.eql(u8, value, default),
        .@"struct" => false,
        // An empty list is not the same as none.
        .optional => value == null and default == null,
        .@"union" => std.meta.eql(value, default),
        else => value == default,
    };
}

/// A string literal: whatever is in it, only data.
pub fn string(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    try escaped(w, text);
    try w.writeByte('"');
}

/// `text` as it is between quotes, only ASCII: `std.zig.stringEscape` leaves alone what turns
/// the direction of a line around.
fn escaped(w: *Writer, text: []const u8) Writer.Error!void {
    var rest = text;
    while (rest.len > 0) {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
        const c: ?u21 = if (len == 1 or len > rest.len)
            null
        else
            std.unicode.utf8Decode(rest[0..len]) catch null;
        if (c) |code| {
            try w.print("\\u{{{x}}}", .{code});
        } else switch (rest[0]) {
            '"', '\\' => |byte| try w.writeAll(&.{ '\\', byte }),
            '\n' => try w.writeAll("\\n"),
            ' ', '!', '#'...'[', ']'...'~' => |byte| try w.writeByte(byte),
            else => |byte| try w.print("\\x{x:0>2}", .{byte}),
        }
        rest = rest[if (c == null) 1 else len..];
    }
}

/// Whether Zig can have `name` as an identifier, quoted if need be.
fn isIdentifier(name: []const u8) bool {
    return name.len > 0 and std.mem.findScalar(u8, name, 0) == null;
}

/// The name of a field or a tag, which `isIdentifier`.
fn identifier(w: *Writer, name: []const u8) Writer.Error!void {
    // A primitive type's name (`type`) does as a field's.
    if (std.zig.isValidId(name)) return w.writeAll(name);
    try w.writeByte('@');
    try string(w, name);
}

// -- Types ---------------------------------------------------------------------------------

/// `types.zig`: the API's types for `std.json`, for commands written by hand.
pub fn types(w: *Writer, m: *const Model) Writer.Error!void {
    try w.writeAll(
        \\//! The types of the API, for commands of your own: `sys.http.Client.json` reads an answer
        \\//! into one, and `std.json.Stringify` with `.emit_null_optional_fields = false` writes a
        \\//! body. Bytes stay in base64, as JSON has them. Read them with
        \\//! `.ignore_unknown_fields = true`: an API may add some at any time.
        \\//!
        \\//! Written by `termancy cli generate`, which refuses to replace it once it is edited.
        \\
        \\
    );
    var needs_std = false;
    for (m.defs.items) |def| needs_std = needs_std or switch (def.shape) {
        .pending, .choices => true,
        .alias => |t| usesStd(t),
        .record => |fields| for (fields) |f| {
            if (usesStd(f.type)) break true;
        } else false,
    };
    if (needs_std) try w.writeAll("const std = @import(\"std\");\n\n");
    for (m.defs.items) |def| {
        if (def.shape == .choices) break try w.writeAll(open_enum);
    }
    for (m.defs.items) |def| {
        try w.print("pub const {s} = ", .{def.name});
        switch (def.shape) {
            .pending => try w.writeAll("std.json.Value"),
            .alias => |t| try typeName(w, m, t, .alone),
            .record => |fields| try record(w, m, fields),
            .choices => |choices| {
                const numbered = choices.numbers.len > 0;
                try w.writeAll(if (numbered) "OpenEnum(enum(i32) {\n" else "OpenEnum(enum {\n");
                for (choices.names, 0..) |name, i| {
                    if (aliasOf(choices.names, choices.numbers, i) != null) continue;
                    try w.writeAll("    ");
                    try identifier(w, name);
                    if (numbered) try w.print(" = {d}", .{choices.numbers[i]});
                    try w.writeAll(",\n");
                }
                try w.writeAll("}, &.{");
                var has_alias = false;
                for (choices.names, 0..) |name, i| {
                    const first = aliasOf(choices.names, choices.numbers, i) orelse continue;
                    try w.writeAll(if (has_alias) "    .{ " else "\n    .{ ");
                    has_alias = true;
                    try string(w, name);
                    try w.writeAll(", ");
                    try string(w, first);
                    try w.writeAll(" },\n");
                }
                try w.writeAll("})");
            },
        }
        try w.writeAll(";\n\n");
    }
    if (m.defs.items.len == 0) return w.writeAll("test {}\n");
    try w.writeAll("test {\n");
    for (m.defs.items) |def| try w.print("    _ = @sizeOf({s});\n", .{def.name});
    try w.writeAll("}\n");
}

/// Of protobuf's `allow_alias`: the tag before `names[i]` that has the same number.
fn aliasOf(names: []const []const u8, numbers: []const i32, i: usize) ?[]const u8 {
    if (numbers.len == 0) return null;
    const first = std.mem.findScalar(i32, numbers[0..i], numbers[i]) orelse return null;
    return names[first];
}

const open_enum =
    \\/// A name that the description has, or one that the API has added since. `aliases` are
    \\/// other names, each with the one it stands for.
    \\pub fn OpenEnum(comptime Known: type, comptime aliases: []const [2][]const u8) type {
    \\    return union(enum) {
    \\        known: Known,
    \\        other: []const u8,
    \\
    \\        const Self = @This();
    \\        /// Protobuf's: a number is as good as a name.
    \\        const is_numbered = @typeInfo(Known).@"enum".tag_type == i32;
    \\
    \\        pub fn is(e: Self, known: Known) bool {
    \\            return e == .known and e.known == known;
    \\        }
    \\
    \\        pub fn of(name: []const u8) Self {
    \\            if (std.meta.stringToEnum(Known, name)) |known| return .{ .known = known };
    \\            inline for (aliases) |alias| {
    \\                if (std.mem.eql(u8, name, alias[0])) return .{ .known = @field(Known, alias[1]) };
    \\            }
    \\            if (is_numbered) if (std.fmt.parseInt(i32, name, 10)) |number| {
    \\                if (std.enums.fromInt(Known, number)) |known| return .{ .known = known };
    \\            } else |_| {};
    \\            return .{ .other = name };
    \\        }
    \\
    \\        pub fn jsonParse(
    \\            arena: std.mem.Allocator,
    \\            source: anytype,
    \\            options: std.json.ParseOptions,
    \\        ) !Self {
    \\            return jsonParseFromValue(arena, try .jsonParse(arena, source, options), options);
    \\        }
    \\
    \\        pub fn jsonParseFromValue(
    \\            arena: std.mem.Allocator,
    \\            value: std.json.Value,
    \\            _: std.json.ParseOptions,
    \\        ) !Self {
    \\            return switch (value) {
    \\                .string => |name| .of(name),
    \\                .integer => |number| if (is_numbered)
    \\                    .of(try std.fmt.allocPrint(arena, "{d}", .{number}))
    \\                else
    \\                    error.UnexpectedToken,
    \\                else => error.UnexpectedToken,
    \\            };
    \\        }
    \\
    \\        pub fn jsonStringify(e: Self, w: anytype) !void {
    \\            const name = switch (e) {
    \\                .known => |known| @tagName(known),
    \\                .other => |name| name,
    \\            };
    \\            if (is_numbered and e == .other) if (std.fmt.parseInt(i32, name, 10)) |number| {
    \\                return w.write(number);
    \\            } else |_| {};
    \\            try w.write(name);
    \\        }
    \\    };
    \\}
    \\
    \\
;

/// Whether the tags of an enum can be `names`; if not, a text has to do.
pub fn areTags(choices: []const []const u8) bool {
    for (choices, 0..) |name, i| {
        // `_` makes an enum an open one.
        if (!isIdentifier(name) or std.mem.eql(u8, name, "_")) return false;
        for (choices[0..i]) |other| if (std.mem.eql(u8, name, other)) return false;
    }
    return choices.len > 0;
}

fn usesStd(t: Type) bool {
    return switch (t) {
        .any, .map => true,
        .list => |item| usesStd(item.*),
        else => false,
    };
}

fn record(w: *Writer, m: *const Model, fields: []const Field) Writer.Error!void {
    if (fields.len == 0) return w.writeAll("struct {}");
    try w.writeAll("struct {\n");
    for (fields) |f| {
        if (!isIdentifier(f.name)) {
            try w.writeAll("    // A field is missing here, whose name Zig cannot have.\n");
            continue;
        }
        const t = m.resolved(f.type);
        if (t == .any and t.any != .open) try w.print("    // {s}\n", .{t.any.note()});
        try w.writeAll("    ");
        try identifier(w, f.name);
        const plain = f.zero or (f.required and !f.nullable);
        try w.writeAll(if (plain) ": " else ": ?");
        try typeName(w, m, f.type, .field);
        if (f.zero and t == .def) {
            const choices = m.defs.items[t.def].shape.choices;
            try w.writeAll(" = .{ ");
            if (std.mem.findScalar(i32, choices.numbers, 0)) |i| {
                try w.writeAll(".known = .");
                try identifier(w, choices.names[i]);
            } else try w.writeAll(".other = \"0\"");
            try w.writeAll(" },\n");
            continue;
        }
        try w.writeAll(if (f.zero) switch (t) {
            .string, .bytes, .file => " = \"\"",
            .bool => " = false",
            .int, .float => " = 0",
            .list => " = &.{}",
            .map => " = .{}",
            .any => " = .null",
            .def => unreachable, // above
        } else if (f.required and !f.nullable) "" else " = null");
        try w.writeAll(",\n");
    }
    try w.writeByte('}');
}

fn typeName(
    w: *Writer,
    m: *const Model,
    t: Type,
    at: enum { alone, field },
) Writer.Error!void {
    switch (t) {
        .any => try w.writeAll("std.json.Value"),
        .string, .bytes, .file => try w.writeAll("[]const u8"),
        .bool => try w.writeAll("bool"),
        .int => |int| try w.print("{s}{d}", .{ if (int.signed) "i" else "u", int.bits }),
        .float => |bits| try w.print("f{d}", .{bits}),
        .list => |item| {
            try w.writeAll("[]const ");
            try typeName(w, m, item.*, .alone);
        },
        .map => |item| {
            try w.writeAll("std.json.ArrayHashMap(");
            try typeName(w, m, item.*, .alone);
            try w.writeByte(')');
        },
        .def => |index| {
            // A record in a record is behind a pointer, so it may be part of itself.
            const end = m.resolved(t);
            if (at == .field and end == .def and m.defs.items[end.def].shape == .record)
                try w.writeAll("*const ");
            try w.writeAll(m.defs.items[index].name);
        },
    }
}

/// The first two files of a model, for a test: all are Zig, formatted, of ASCII,
/// and without the errors that show before types do.
pub fn checked(arena: Allocator, m: *const Model) ![2][]const u8 {
    var out: [2][]const u8 = undefined;
    for (0..if (m.schema == null) 2 else 3) |i| {
        var w: Writer.Allocating = .init(arena);
        try switch (i) {
            0 => operations(&w.writer, m),
            1 => types(&w.writer, m),
            else => schema(&w.writer, m),
        };
        const text = w.written();
        if (i < out.len) out[i] = text;
        for (text) |c| try std.testing.expect(c == '\n' or std.ascii.isPrint(c));
        const source = try arena.dupeSentinel(u8, text, 0);
        var tree: std.zig.Ast = try .parse(arena, source, .{});
        if (tree.errors.len > 0) std.debug.print("not Zig:\n{s}\n", .{source});
        try std.testing.expectEqual(0, tree.errors.len);
        try std.testing.expectEqualStrings(try tree.renderAlloc(arena), text);
        // Two declarations, fields, or tags of one name, among others.
        const zir = try std.zig.AstGen.generate(arena, tree);
        if (zir.hasCompileErrors()) std.debug.print("does not compile:\n{s}\n", .{source});
        try std.testing.expect(!zir.hasCompileErrors());
    }
    return out;
}

test string {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    var w: Writer.Allocating = .init(state.allocator());
    const hostile = "\"); @panic(\"\\\n\r\x00\u{202e}`${x}\xff";
    try string(&w.writer, hostile);
    try std.testing.expectEqualStrings(
        "\"\\\"); @panic(\\\"\\\\\\n\\x0d\\x00\\u{202e}`${x}\\xff\"",
        w.written(),
    );
    const back = try std.zig.string_literal.parseAlloc(state.allocator(), w.written());
    try std.testing.expectEqualStrings(hostile, back);
}
