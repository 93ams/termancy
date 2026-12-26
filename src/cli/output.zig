//! `ctx.render(value)`: one value written as the user asked with `-o`/`--output` (a
//! command with `.output = true`), so a command prints for people and for programs
//! without two code paths.
//!
//! - `json`: the value as JSON, indented, then a newline (`std.json`'s rules: structs are
//!   objects, slices arrays, optionals null, enums their names).
//! - `jsonl`: a list as one compact JSON value per line, for `jq` and streaming readers;
//!   anything else as a single compact line.
//! - `yaml`: the same tree as JSON, in YAML's block style: structs are mappings, slices
//!   sequences, null `null`; strings are quoted when they would read as something else
//!   (`"true"`, `"8080"`, `""`, `"a: b"`). A type with a `format` method is its text.
//! - `text`: a type's own `format` method if it has one; a list of structs as a table with
//!   a header row; a struct as `field: value` lines; a list of other things one per line;
//!   anything else as `{any}` prints it, strings as they are. Columns line up by display
//!   width (`term.width`), so wide and combining characters do not shift them.
//!
//! A struct chooses its text columns, which JSON and YAML ignore, keeping every field:
//!
//! ```zig
//! pub const Repo = struct {
//!     name: []const u8,
//!     dirty: u32,
//!     path: []const u8,
//!     // Only these, in this order, under these headers; `path` is left out.
//!     pub const text_columns = .{ .name = "REPOSITORY", .dirty = "CHANGES" };
//! };
//! ```
//!
//! A `std.json.Value`, for JSON whose shape is not known, is written as what it holds: objects
//! as structs are, a list of them as a table with a column for each key.
//!
//! Rows that come one after another, as from a paged API, need not be collected first: see
//! `RowWriter`.
//!
//! A command that names its row type, `.columns = Repo`, also lets the user choose: see
//! `Columns`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const display = @import("term").width;
const isString = @import("field").isString;
const Context = @import("Context.zig");
const parse = @import("parse.zig");

/// What `-o`/`--output` chooses.
pub const Format = @import("spec.zig").Output;

/// What `write` can fail with.
pub const Error = Writer.Error || Allocator.Error;

/// Writes `value` in `format`. `arena` holds the cells of a table while it is laid out.
pub fn write(arena: Allocator, w: *Writer, format: Format, value: anytype) Error!void {
    switch (format) {
        .json => {
            std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, w) catch |err|
                return switch (err) {
                    error.WriteFailed => error.WriteFailed,
                };
            try w.writeByte('\n');
        },
        .jsonl => if (comptime isList(@TypeOf(value))) {
            for (value) |item| try jsonLine(w, item);
        } else try jsonLine(w, value),
        .yaml => try yaml(w, value, 0, .top),
        .text => try text(arena, w, value),
    }
}

fn jsonLine(w: *Writer, value: anytype) Writer.Error!void {
    std.json.Stringify.value(value, .{}, w) catch |err| return switch (err) {
        error.WriteFailed => error.WriteFailed,
    };
    try w.writeByte('\n');
}

/// A slice, or a pointer to an array, of anything but bytes.
fn isList(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child != u8,
            .one => @typeInfo(p.child) == .array and @typeInfo(p.child).array.child != u8,
            else => false,
        },
        else => false,
    };
}

/// Where a YAML node starts: alone at the top, after `key:`, or after `- `.
const Position = enum { top, key, item };

/// Writes `value` as a YAML node whose entries, when it is a collection, are indented by
/// `indent`. A scalar ends its line; so does every entry of a collection.
fn yaml(w: *Writer, value: anytype, indent: usize, at: Position) Writer.Error!void {
    const T = @TypeOf(value);
    if (T == std.json.Value) return yamlJson(w, value, indent, at);
    if (comptime hasFormat(T)) {
        var buffer: [256]u8 = undefined;
        var fixed: Writer = .fixed(&buffer);
        // Text too long for the buffer is written as a plain-quoted scalar from the start.
        if (value.format(&fixed)) |_| {
            return yamlScalar(w, at, fixed.buffered());
        } else |_| {
            try yamlLead(w, at);
            try w.writeByte('"');
            var escaping: EscapingWriter = .{ .out = w };
            try value.format(&escaping.writer);
            return w.writeAll("\"\n");
        }
    }
    if (comptime isString(T)) return yamlScalar(w, at, value);
    switch (@typeInfo(T)) {
        .optional => return if (value) |inner| yaml(w, inner, indent, at) else {
            return yamlPlain(w, at, "null");
        },
        .null, .void => return yamlPlain(w, at, "null"),
        .bool => return yamlPlain(w, at, if (value) "true" else "false"),
        .int, .comptime_int => {
            try yamlLead(w, at);
            return w.print("{d}\n", .{value});
        },
        .comptime_float => return yaml(w, @as(f64, value), indent, at),
        .float => {
            if (std.math.isNan(value)) return yamlPlain(w, at, ".nan");
            if (std.math.isInf(value)) return yamlPlain(w, at, if (value > 0) ".inf" else "-.inf");
            try yamlLead(w, at);
            return w.print("{d}\n", .{value});
        },
        .@"enum" => return yamlScalar(w, at, @tagName(value)),
        .enum_literal => return yamlScalar(w, at, @tagName(value)),
        .pointer => |p| switch (p.size) {
            .slice => return yamlSequence(w, value, indent, at),
            .one => return yaml(w, value.*, indent, at),
            else => @compileError("cli.output: cannot write " ++ @typeName(T) ++ " as YAML"),
        },
        .array => return yamlSequence(w, &value, indent, at),
        .@"struct" => |s| {
            if (s.field_names.len == 0) return yamlPlain(w, at, "{}");
            try yamlOpen(w, at);
            inline for (s.field_names, 0..) |name, i| {
                // After `- `, the first entry shares the dash's line.
                if (i > 0 or at != .item) try w.splatByteAll(' ', indent);
                try yamlKey(w, name);
                try yaml(w, @field(value, name), indent + 2, .key);
            }
        },
        .@"union" => |u| {
            if (u.tag_type == null) {
                @compileError("cli.output: cannot write untagged " ++ @typeName(T) ++ " as YAML");
            }
            switch (value) {
                inline else => |payload, tag| {
                    if (@TypeOf(payload) == void) return yamlScalar(w, at, @tagName(tag));
                    try yamlOpen(w, at);
                    if (at != .item) try w.splatByteAll(' ', indent);
                    try yamlKey(w, @tagName(tag));
                    try yaml(w, payload, indent + 2, .key);
                },
            }
        },
        else => @compileError("cli.output: cannot write " ++ @typeName(T) ++ " as YAML"),
    }
}

/// A `std.json.Value` as what it holds, not as the union it is.
fn yamlJson(w: *Writer, value: std.json.Value, indent: usize, at: Position) Writer.Error!void {
    const object = switch (value) {
        .number_string => |number| return yamlPlain(w, at, number),
        .array => |items| return yamlSequence(w, items.items, indent, at),
        .object => |object| object,
        .null => return yamlPlain(w, at, "null"),
        inline else => |scalar| return yaml(w, scalar, indent, at),
    };
    if (object.count() == 0) return yamlPlain(w, at, "{}");
    try yamlOpen(w, at);
    var it = object.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first or at != .item) try w.splatByteAll(' ', indent);
        first = false;
        try yamlKey(w, entry.key_ptr.*);
        try yaml(w, entry.value_ptr.*, indent + 2, .key);
    }
}

fn yamlSequence(w: *Writer, items: anytype, indent: usize, at: Position) Writer.Error!void {
    if (comptime isString(@TypeOf(items))) return yamlScalar(w, at, items);
    if (items.len == 0) return yamlPlain(w, at, "[]");
    try yamlOpen(w, at);
    for (items, 0..) |item, i| {
        if (i > 0 or at != .item) try w.splatByteAll(' ', indent);
        try w.writeByte('-');
        try yaml(w, item, indent + 2, .item);
    }
}

/// Starts a collection: on its own lines after `key:`, on the dash's line after `-`.
fn yamlOpen(w: *Writer, at: Position) Writer.Error!void {
    switch (at) {
        .top => {},
        .key => try w.writeByte('\n'),
        .item => try w.writeByte(' '),
    }
}

/// What goes between `key:` or `-` and a scalar.
fn yamlLead(w: *Writer, at: Position) Writer.Error!void {
    if (at != .top) try w.writeByte(' ');
}

fn yamlPlain(w: *Writer, at: Position, plain: []const u8) Writer.Error!void {
    try yamlLead(w, at);
    try w.writeAll(plain);
    try w.writeByte('\n');
}

fn yamlKey(w: *Writer, key: []const u8) Writer.Error!void {
    try yamlString(w, key);
    try w.writeByte(':');
}

fn yamlScalar(w: *Writer, at: Position, string: []const u8) Writer.Error!void {
    try yamlLead(w, at);
    try yamlString(w, string);
    try w.writeByte('\n');
}

/// `string` plain when YAML would read it back as the same string, else double-quoted.
fn yamlString(w: *Writer, string: []const u8) Writer.Error!void {
    if (!needsQuotes(string)) return w.writeAll(string);
    try w.writeByte('"');
    try writeEscaped(w, string);
    try w.writeByte('"');
}

/// Whether `string` written plain would be read back as something else: nothing, a
/// boolean, null, a number, or the start of other syntax.
pub fn needsQuotes(string: []const u8) bool {
    if (string.len == 0) return true;
    if (string[0] == ' ' or string[string.len - 1] == ' ') return true;
    // Indicators that start other syntax: flow collections, anchors, tags, block scalars,
    // quotes, directives, comments, and `-`, `?`, `:` (sequence entries, keys).
    if (std.mem.indexOfScalar(u8, "-?:,[]{}#&*!|>'\"%@`", string[0]) != null) return true;
    if (std.mem.indexOf(u8, string, ": ") != null or std.mem.indexOf(u8, string, " #") != null) {
        return true;
    }
    if (string[string.len - 1] == ':') return true;
    for (string) |c| if (c < 0x20 or c == 0x7f) return true;
    // YAML 1.1 readers still take these as booleans and null.
    const reserved = [_][]const u8{
        "true", "false", "yes", "no", "on", "off", "y", "n", "null", "~",
    };
    for (reserved) |word| if (std.ascii.eqlIgnoreCase(string, word)) return true;
    return looksNumeric(string);
}

/// Whether a YAML reader might take `string` as a number: decimal, `0x`, `0o`, `0b`,
/// with `_` separators or an exponent, `.inf`, `.nan`.
fn looksNumeric(string: []const u8) bool {
    if (std.fmt.parseFloat(f64, string)) |_| return true else |_| {}
    if (std.fmt.parseInt(i128, string, 0)) |_| return true else |_| {}
    const bare = if (string[0] == '+' or string[0] == '-') string[1..] else string;
    for ([_][]const u8{ ".inf", ".nan" }) |word| {
        if (std.ascii.eqlIgnoreCase(bare, word)) return true;
    }
    return false;
}

fn writeEscaped(w: *Writer, string: []const u8) Writer.Error!void {
    for (string) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{c}),
        else => try w.writeByte(c),
    };
}

/// Escapes what a `format` method writes, for text longer than `yaml`'s buffer.
const EscapingWriter = struct {
    out: *Writer,
    writer: Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(io_w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *EscapingWriter = @fieldParentPtr("writer", io_w);
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try writeEscaped(self.out, bytes);
            written += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try writeEscaped(self.out, last);
        return written + last.len * splat;
    }
};

fn text(arena: Allocator, w: *Writer, value: anytype) Error!void {
    const T = @TypeOf(value);
    if (T == std.json.Value) return switch (value) {
        .array => |items| list(arena, w, std.json.Value, items.items),
        .object => |object| jsonLines(arena, w, object),
        else => w.print("{s}\n", .{try cell(arena, value)}),
    };
    if (comptime hasFormat(T)) return w.print("{f}\n", .{value});
    if (comptime isString(T)) return w.print("{s}\n", .{value});
    switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .slice) return list(arena, w, p.child, value) else {
            return text(arena, w, value.*);
        },
        .array => |a| return list(arena, w, a.child, &value),
        .@"struct" => {
            const columns = comptime columnsOf(T);
            var titles: [columns.len][]const u8 = undefined;
            var cells: [columns.len][]const u8 = undefined;
            inline for (columns, &titles, &cells) |column, *title, *shown| {
                title.* = column.title orelse column.field;
                shown.* = try cell(arena, @field(value, column.field));
            }
            try lines(w, &titles, &cells);
        },
        else => try w.print("{s}\n", .{try cell(arena, value)}),
    }
}

/// An object as `key: value` lines, what is in it in one line of JSON.
fn jsonLines(arena: Allocator, w: *Writer, object: std.json.ObjectMap) Error!void {
    const cells = try arena.alloc([]const u8, object.count());
    for (object.values(), cells) |value, *out| out.* = try cell(arena, value);
    try lines(w, object.keys(), cells);
}

/// Objects as a table with a column for each key that any of them has, in the order they
/// first come; anything else among them as an empty row.
fn jsonTable(arena: Allocator, w: *Writer, items: []const std.json.Value) Error!void {
    var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (items) |item| if (item == .object) {
        for (item.object.keys()) |key| try keys.put(arena, key, {});
    };
    const titles = try arena.alloc([]const u8, keys.count());
    for (keys.keys(), titles) |key, *title| {
        const out = try std.ascii.allocUpperString(arena, key);
        std.mem.replaceScalar(u8, out, '_', ' ');
        title.* = out;
    }
    const rows = try arena.alloc([]const []const u8, items.len);
    for (items, rows) |item, *row| {
        const cells = try arena.alloc([]const u8, titles.len);
        for (keys.keys(), cells) |key, *out| out.* = if (item == .object)
            try cell(arena, item.object.get(key) orelse .null)
        else
            "";
        row.* = cells;
    }
    try table(arena, w, titles, rows);
}

fn list(arena: Allocator, w: *Writer, comptime Item: type, items: []const Item) Error!void {
    if (Item == std.json.Value) for (items) |item| {
        if (item == .object) return jsonTable(arena, w, items);
    };
    if (@typeInfo(Item) != .@"struct" or comptime hasFormat(Item)) {
        for (items) |item| try w.print("{s}\n", .{try cell(arena, item)});
        return;
    }
    const columns = comptime columnsOf(Item);
    var titles: [columns.len][]const u8 = undefined;
    inline for (columns, &titles) |column, *title| title.* = headerOf(column);
    const rows = try arena.alloc([columns.len][]const u8, items.len);
    const cells = try arena.alloc([]const []const u8, items.len);
    for (items, rows, cells) |item, *row, *out| {
        inline for (columns, row) |column, *shown| {
            shown.* = try cell(arena, @field(item, column.field));
        }
        out.* = row;
    }
    try table(arena, w, &titles, cells);
}

/// Rows of cells under `titles`, each column as wide as its widest cell.
fn table(
    arena: Allocator,
    w: *Writer,
    titles: []const []const u8,
    rows: []const []const []const u8,
) Error!void {
    const widths = try widthsOf(arena, titles, rows);
    try tableRow(w, titles, widths);
    for (rows) |row| try tableRow(w, row, widths);
}

fn widthsOf(
    arena: Allocator,
    titles: []const []const u8,
    rows: []const []const []const u8,
) Allocator.Error![]usize {
    const widths = try arena.alloc(usize, titles.len);
    for (titles, widths, 0..) |title, *width, i| {
        width.* = display.of(title);
        for (rows) |row| width.* = @max(width.*, display.of(row[i]));
    }
    return widths;
}

fn tableRow(w: *Writer, row: []const []const u8, widths: []const usize) Writer.Error!void {
    for (row, widths, 0..) |value, width, i| {
        try w.writeAll(value);
        try pad(w, display.of(value), width, i + 1 == row.len);
    }
}

/// `title: value` lines, the values lined up.
fn lines(w: *Writer, titles: []const []const u8, row: []const []const u8) Writer.Error!void {
    var width: usize = 0;
    for (titles) |title| width = @max(width, display.of(title));
    for (titles, row) |title, value| {
        try w.print("{s}:", .{title});
        try w.splatByteAll(' ', width - display.of(title) + 1);
        try w.print("{s}\n", .{value});
    }
}

/// One text column: a field, and its header when `text_columns` names one.
const Column = struct { field: []const u8, title: ?[]const u8 = null };

/// A column's header over a table: its own title, else its field's name in capitals.
fn headerOf(comptime column: Column) []const u8 {
    return column.title orelse comptime upper(column.field);
}

/// The columns `T` shows as text: those of `T.text_columns`, in its order, else every
/// field.
fn columnsOf(comptime T: type) []const Column {
    var out: []const Column = &.{};
    if (!@hasDecl(T, "text_columns")) {
        for (@typeInfo(T).@"struct".field_names) |name| out = out ++ .{Column{ .field = name }};
        return out;
    }
    for (@typeInfo(@TypeOf(T.text_columns)).@"struct".field_names) |name| {
        if (!@hasField(T, name)) {
            @compileError(@typeName(T) ++ ".text_columns names no field '" ++ name ++ "'");
        }
        const title: []const u8 = @field(T.text_columns, name);
        out = out ++ .{Column{ .field = name, .title = title }};
    }
    return out;
}

fn pad(w: *Writer, used: usize, width: usize, last: bool) Writer.Error!void {
    if (last) return w.writeByte('\n');
    try w.splatByteAll(' ', (width -| used) + 2);
}

/// A field's default header: `last_commit` is `LAST COMMIT`.
fn upper(comptime name: []const u8) []const u8 {
    var out: [name.len]u8 = undefined;
    for (&out, name) |*o, c| o.* = if (c == '_') ' ' else std.ascii.toUpper(c);
    const final = out;
    return &final;
}

/// One value as text, for a table cell or a `field: value` line.
fn cell(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    const T = @TypeOf(value);
    if (T == std.json.Value) return switch (value) {
        .null => "",
        .string, .number_string => |s| s,
        else => std.json.Stringify.valueAlloc(arena, value, .{}),
    };
    if (comptime hasFormat(T)) return std.fmt.allocPrint(arena, "{f}", .{value});
    if (comptime isString(T)) return value;
    return switch (@typeInfo(T)) {
        .optional => if (value) |inner| cell(arena, inner) else "",
        .@"enum" => @tagName(value),
        .bool,
        .int,
        .comptime_int,
        .float,
        .comptime_float,
        => std.fmt.allocPrint(arena, "{}", .{value}),
        .pointer => |p| if (p.size == .slice) slice: {
            var out: std.ArrayList(u8) = .empty;
            for (value, 0..) |item, i| {
                if (i > 0) try out.appendSlice(arena, ", ");
                try out.appendSlice(arena, try cell(arena, item));
            }
            break :slice out.items;
        } else cell(arena, value.*),
        else => std.fmt.allocPrint(arena, "{any}", .{value}),
    };
}

fn hasFormat(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union" => @hasDecl(T, "format"),
        else => false,
    };
}

// -- Choosing fields -------------------------------------------------------------------

/// The formats of a command with `.columns`: `Format`'s, and `csv`, which stays out of
/// `Format` so that switches over `ctx.output` keep covering it.
pub const ColumnFormat = enum { text, json, yaml, jsonl, csv };

/// What a command's `.columns = Row` adds (with `.output = true`), for a list of `Row` or
/// one of them given to `ctx.render`:
///
/// - `--fields name,size`: only these fields, in this order (a repeated one once), in every
///   format; a field `text_columns` leaves out can be named.
/// - `--sort size`, `--sort -size` for descending: by value, so numbers as numbers, enums
///   in the order they are declared, strings by their bytes, and a type with
///   `order(a, b) std.math.Order` by that. Rows without a value (null, NaN) come last
///   either way, and equal ones keep their order. Fields with no order (lists, structs)
///   are not offered. One struct has nothing to sort.
/// - `-o csv`: RFC 4180, a header of field names, then a record per row, lines ending in
///   CRLF; every field unless `--fields` chose. A null is an empty cell and a nested value
///   its JSON. A cell starting with `=`, `+`, `-`, or `@` is written as it is, though a
///   spreadsheet may run it as a formula: the output is for programs, and the usual `'` in
///   front would change the data (every negative number). Import untrusted text as text.
///
/// The names are known at compile time, so one that is not a field is a usage error before
/// the command runs, and completion offers them. `ctx.render` with anything that is not a
/// `Row` is a usage error when one of the three was given. `ctx.output` is `.text` for
/// `csv`: a handler that writes its own text for people must do so only while
/// `ctx.selection` is null.
pub const Columns = struct {
    /// The row type's `@typeName`.
    row: []const u8,
    fields: []const []const u8,
    /// Internal: built by `cli.command`, so that only commands with `.columns` link them.
    select: *const fn (
        arena: Allocator,
        columns: *const Columns,
        occurrences: []const parse.Occurrence,
    ) Allocator.Error!?Selection,
    write: *const fn (ctx: *Context, chosen: *const Selection, value: Rows) RenderError!void,

    fn indexOf(columns: *const Columns, name: []const u8) ?usize {
        for (columns.fields, 0..) |field, i| if (std.mem.eql(u8, field, name)) return i;
        return null;
    }

    pub fn of(comptime Row: type) *const Columns {
        const info = @typeInfo(Row);
        if (info != .@"struct" or info.@"struct".field_names.len == 0) {
            @compileError("cli: .columns takes the struct type of a row, found " ++
                @typeName(Row));
        }
        if (@hasDecl(Row, "jsonStringify")) {
            // It may hide or rename fields, which choosing them would show as they are.
            @compileError("cli: .columns: " ++ @typeName(Row) ++
                " writes its own JSON (jsonStringify), so its fields cannot be chosen");
        }
        return &struct {
            const columns: Columns = .{
                .row = @typeName(Row),
                .fields = info.@"struct".field_names,
                .select = select,
                .write = Chosen(Row).write,
            };
        }.columns;
    }
};

/// What the user chose for a command with `.columns`; `Context.selection`.
pub const Selection = struct {
    columns: *const Columns,
    /// Indexes into the row's fields; empty for each format's usual ones.
    fields: []const usize = &.{},
    sort: ?usize = null,
    descending: bool = false,
    csv: bool = false,
};

/// The value given to `ctx.render`, its type erased.
pub const Rows = struct {
    /// The `@typeName` of the struct it is, or is a list of; empty for anything else.
    row: []const u8 = "",
    items: *const anyopaque = undefined,
    len: usize = 0,
    list: bool = true,

    /// `value` must outlive the result, which points at it.
    pub fn from(value: anytype) Rows {
        const V = @typeInfo(@TypeOf(value)).pointer.child;
        return switch (@typeInfo(V)) {
            .@"struct" => .{ .row = @typeName(V), .items = value, .len = 1, .list = false },
            .array => |a| ofList(a.child, value),
            .pointer => |p| switch (p.size) {
                .slice => ofList(p.child, value.*),
                .one => from(value.*),
                else => .{},
            },
            else => .{},
        };
    }

    fn ofList(comptime Item: type, items: []const Item) Rows {
        if (@typeInfo(Item) != .@"struct") return .{};
        return .{ .row = @typeName(Item), .items = items.ptr, .len = items.len };
    }
};

/// What `Context.render` can fail with.
pub const RenderError = Error || Context.UsageFailure;

fn select(
    arena: Allocator,
    columns: *const Columns,
    occurrences: []const parse.Occurrence,
) Allocator.Error!?Selection {
    var chosen: Selection = .{ .columns = columns };
    var fields: std.ArrayList(usize) = .empty;
    var given = false;
    for (occurrences) |occurrence| {
        const flag = occurrence.flag;
        if (!std.mem.eql(u8, flag.owner, @typeName(ColumnFlags))) continue;
        if (std.mem.eql(u8, flag.field, "fields")) {
            var names = std.mem.splitScalar(u8, occurrence.value, flag.split.?);
            while (names.next()) |name| {
                const index = columns.indexOf(name) orelse continue;
                if (std.mem.indexOfScalar(usize, fields.items, index) == null) {
                    try fields.append(arena, index);
                }
            }
            given = true;
        } else if (std.mem.eql(u8, flag.field, "sort")) {
            chosen.descending = occurrence.value[0] == '-';
            chosen.sort = columns.indexOf(occurrence.value[@intFromBool(chosen.descending)..]);
            given = true;
        } else {
            chosen.csv = std.mem.eql(u8, occurrence.value, "csv");
        }
    }
    chosen.fields = fields.items;
    return if (given or chosen.csv) chosen else null;
}

/// The flags `.columns` adds; `spec.zig` gives them the row's names.
pub const ColumnFlags = struct {
    output: ColumnFormat = .text,
    fields: []const []const u8 = &.{},
    sort: ?[]const u8 = null,
};

/// The names `--sort` takes for `Row`: each field that has an order, then each with a `-`.
pub fn sortNames(comptime Row: type) []const []const u8 {
    var up: []const []const u8 = &.{};
    var down: []const []const u8 = &.{};
    const info = @typeInfo(Row).@"struct";
    for (info.field_names, info.field_types) |name, F| if (isOrdered(F)) {
        up = up ++ .{name};
        down = down ++ .{"-" ++ name};
    };
    return up ++ down;
}

fn isOrdered(comptime T: type) bool {
    if (isString(T)) return true;
    return switch (@typeInfo(T)) {
        .bool, .int, .float => true,
        .optional => |o| isOrdered(o.child),
        .@"enum", .@"struct", .@"union" => @hasDecl(T, "order") or @typeInfo(T) == .@"enum",
        else => false,
    };
}

/// Whether `value` says nothing to sort by.
fn isMissing(value: anytype) bool {
    return switch (@typeInfo(@TypeOf(value))) {
        .optional => if (value) |inner| isMissing(inner) else true,
        .float => std.math.isNan(value),
        else => false,
    };
}

fn orderOf(comptime T: type, a: T, b: T) std.math.Order {
    if (comptime isString(T)) return std.mem.order(u8, a, b);
    return switch (@typeInfo(T)) {
        .bool => std.math.order(@intFromBool(a), @intFromBool(b)),
        .optional => |o| orderOf(o.child, a.?, b.?),
        .int, .float => std.math.order(a, b),
        else => if (@hasDecl(T, "order"))
            T.order(a, b)
        else
            std.math.order(@backingInt(a), @backingInt(b)),
    };
}

/// Writing rows with their fields chosen at run time.
fn Chosen(comptime Row: type) type {
    const names = @typeInfo(Row).@"struct".field_names;
    const text_columns = columnsOf(Row);
    return struct {
        fn write(ctx: *Context, chosen: *const Selection, value: Rows) RenderError!void {
            if (!std.mem.eql(u8, value.row, @typeName(Row))) {
                return ctx.usageError("{s}", .{ctx.messages.columns_no_rows});
            }
            const arena = ctx.arena;
            // An empty slice's pointer may be to nothing.
            const items: []const Row = if (value.len == 0)
                &.{}
            else
                @as([*]const Row, @ptrCast(@alignCast(value.items)))[0..value.len];
            const rows = try arena.alloc(*const Row, items.len);
            for (rows, items) |*row, *item| row.* = item;
            if (chosen.sort != null) std.mem.sort(*const Row, rows, chosen, before);

            const fields = fieldsFor(ctx, chosen);
            const w = ctx.out;
            if (chosen.csv) return csv(arena, w, rows, fields);
            switch (ctx.output) {
                .text => try writeText(arena, w, rows, fields, value.list),
                .json => {
                    try json(w, rows, fields, value.list, .{ .whitespace = .indent_2 });
                    try w.writeByte('\n');
                },
                .jsonl => for (rows) |row| try jsonlRow(w, row, fields),
                .yaml => {
                    if (value.list and rows.len == 0) return w.writeAll("[]\n");
                    for (rows) |row| try yamlRow(w, row, fields, value.list);
                },
            }
        }

        /// The fields the user chose, else the usual ones of the format.
        fn fieldsFor(ctx: *const Context, chosen: ?*const Selection) []const usize {
            const all = comptime allFields();
            const shown = comptime textFields();
            if (chosen) |c| {
                if (c.fields.len > 0) return c.fields;
                if (c.csv) return &all;
            }
            return if (ctx.output == .text) &shown else &all;
        }

        fn jsonlRow(w: *Writer, row: *const Row, fields: []const usize) Writer.Error!void {
            try json(w, &.{row}, fields, false, .{});
            try w.writeByte('\n');
        }

        fn yamlRow(
            w: *Writer,
            row: *const Row,
            fields: []const usize,
            is_list: bool,
        ) Writer.Error!void {
            for (fields, 0..) |index, i| {
                if (is_list) try w.writeAll(if (i == 0) "- " else "  ");
                try yamlKey(w, names[index]);
                try yamlField(w, row, index, if (is_list) 4 else 2);
            }
        }

        fn textFields() [text_columns.len]usize {
            comptime var out: [text_columns.len]usize = undefined;
            inline for (&out, text_columns) |*index, column| {
                index.* = comptime std.meta.fieldIndex(Row, column.field).?;
            }
            return out;
        }

        fn allFields() [names.len]usize {
            return std.simd.iota(usize, names.len);
        }

        fn before(chosen: *const Selection, a: *const Row, b: *const Row) bool {
            inline for (names, 0..) |name, i| if (chosen.sort.? == i) {
                const T = @FieldType(Row, name);
                if (comptime !isOrdered(T)) unreachable; // The parser refused it.
                const x = @field(a, name);
                const y = @field(b, name);
                if (isMissing(x) or isMissing(y)) return !isMissing(x);
                const wanted: std.math.Order = if (chosen.descending) .gt else .lt;
                return orderOf(T, x, y) == wanted;
            };
            unreachable;
        }

        fn writeText(
            arena: Allocator,
            w: *Writer,
            rows: []const *const Row,
            fields: []const usize,
            is_list: bool,
        ) Error!void {
            const titles = try titlesOf(arena, fields, is_list);
            const cells = try arena.alloc([]const []const u8, rows.len);
            for (cells, rows) |*row_cells, row| row_cells.* = try cellsOf(arena, row, fields);
            if (is_list) return table(arena, w, titles, cells);
            try lines(w, titles, cells[0]);
        }

        fn titlesOf(
            arena: Allocator,
            fields: []const usize,
            is_list: bool,
        ) Allocator.Error![]const []const u8 {
            const titles = try arena.alloc([]const u8, fields.len);
            for (titles, fields) |*title, index| title.* = titleOf(index, is_list);
            return titles;
        }

        fn cellsOf(
            arena: Allocator,
            row: *const Row,
            fields: []const usize,
        ) Allocator.Error![]const []const u8 {
            const cells = try arena.alloc([]const u8, fields.len);
            for (cells, fields) |*shown, index| inline for (names, 0..) |name, i| {
                if (index == i) shown.* = try cell(arena, @field(row, name));
            };
            return cells;
        }

        /// A field's title in `text_columns`, else its name: in capitals over a table.
        fn titleOf(index: usize, header: bool) []const u8 {
            inline for (names, 0..) |name, i| if (index == i) {
                const own: Column = comptime for (text_columns) |c| {
                    if (std.mem.eql(u8, c.field, name)) break c;
                } else .{ .field = name };
                return if (header) headerOf(own) else own.title orelse name;
            };
            unreachable;
        }

        fn json(
            w: *Writer,
            rows: []const *const Row,
            fields: []const usize,
            is_list: bool,
            options: std.json.Stringify.Options,
        ) Writer.Error!void {
            var out: std.json.Stringify = .{ .writer = w, .options = options };
            if (is_list) try out.beginArray();
            for (rows) |row| try jsonRow(&out, row, fields);
            if (is_list) try out.endArray();
        }

        fn jsonRow(
            out: *std.json.Stringify,
            row: *const Row,
            fields: []const usize,
        ) Writer.Error!void {
            try out.beginObject();
            for (fields) |index| inline for (names, 0..) |name, i| if (index == i) {
                try out.objectField(name);
                try out.write(@field(row, name));
            };
            try out.endObject();
        }

        fn yamlField(w: *Writer, row: *const Row, index: usize, indent: usize) Writer.Error!void {
            inline for (names, 0..) |name, i| {
                if (index == i) return yaml(w, @field(row, name), indent, .key);
            }
        }

        fn csv(
            arena: Allocator,
            w: *Writer,
            rows: []const *const Row,
            fields: []const usize,
        ) Error!void {
            try csvHeader(w, fields);
            for (rows) |row| try csvRow(arena, w, row, fields);
        }

        fn csvHeader(w: *Writer, fields: []const usize) Writer.Error!void {
            for (fields, 0..) |index, i| try csvCell(w, names[index], i, fields.len);
        }

        fn csvRow(
            arena: Allocator,
            w: *Writer,
            row: *const Row,
            fields: []const usize,
        ) Error!void {
            for (fields, 0..) |index, i| inline for (names, 0..) |name, n| if (index == n) {
                const shown = try csvText(arena, @field(row, name));
                try csvCell(w, shown, i, fields.len);
            };
        }
    };
}

// -- Rows as they come ---------------------------------------------------------------------

/// How many rows of text are held back to work out the columns' widths.
pub const text_sample = 100;

/// Rows written as they come, what `Context.rows` returns: the bytes `Context.render` writes
/// for the whole list, without holding it.
///
/// - `jsonl`, `csv`, `yaml`, and `json` (whose array is closed by `end`) write the rows of
///   each `write` at once.
/// - `text` holds back the first `text_sample` rows, copied, to work out the widths of the
///   columns. A cell after them that is wider than its column moves the rest of its line.
///   Rows that are no table (strings, numbers, a type with `format`) are not held back.
/// - `--sort` holds back every row, copied, since the last may come first.
pub fn RowWriter(comptime Row: type) type {
    const is_struct = @typeInfo(Row) == .@"struct" and
        @typeInfo(Row).@"struct".field_names.len > 0;
    // As `Columns.of`: such a type may hide fields.
    const choosable = is_struct and !@hasDecl(Row, "jsonStringify");
    const own_text = hasFormat(Row);
    return struct {
        ctx: *Context,
        json: std.json.Stringify,
        /// What one `write` needs until it returns.
        scratch: std.heap.ArenaAllocator,
        count: usize = 0,
        ended: bool = false,
        /// The rows until `end`, with `--sort`.
        unsorted: std.ArrayList(Row) = .empty,
        /// The cells of the first rows, as text, until `widths` is known.
        sample: std.ArrayList([]const []const u8) = .empty,
        widths: ?[]const usize = null,

        const Self = @This();
        const by_field = Chosen(Row);

        /// Internal: `Context.rows` calls it.
        pub fn open(ctx: *Context) RenderError!*Self {
            if (ctx.selection) |chosen| {
                if (!std.mem.eql(u8, chosen.columns.row, @typeName(Row))) {
                    return ctx.usageError("{s}", .{ctx.messages.columns_no_rows});
                }
            }
            if (ctx.open_rows) |before| try before.finish(before.writer, false);
            const w = try ctx.arena.create(Self);
            w.* = .{
                .ctx = ctx,
                .json = .{ .writer = ctx.out, .options = .{ .whitespace = .indent_2 } },
                .scratch = .init(ctx.gpa),
            };
            ctx.open_rows = .{ .writer = w, .finish = finish };
            return w;
        }

        /// Writes `rows`, which may be reused after. Give a page of an API's answer at once:
        /// each call flushes. Not after `end`.
        pub fn write(w: *Self, rows: []const Row) RenderError!void {
            std.debug.assert(!w.ended); // By `end`, or by a later `ctx.rows`.
            if (w.sorts()) {
                for (rows) |row| try w.unsorted.append(w.ctx.arena, try copy(w.ctx.arena, row));
                w.count += rows.len;
                return;
            }
            _ = w.scratch.reset(.retain_capacity);
            for (rows) |*row| {
                try w.put(row);
                w.count += 1;
            }
            try w.ctx.out.flush();
        }

        /// Ends the list. The runner does so for a handler that returns without it, on an
        /// error too: what is written is then a whole document of the rows that came, and
        /// the exit status says that there should have been more. When none came, nothing is
        /// written.
        pub fn end(w: *Self) RenderError!void {
            if (w.ended) return;
            w.ended = true;
            w.ctx.open_rows = null;
            defer w.scratch.deinit();
            try w.close();
            try w.ctx.out.flush();
        }

        fn finish(writer: *anyopaque, failed: bool) RenderError!void {
            const w: *Self = @ptrCast(@alignCast(writer));
            if (!failed or w.count > 0) return w.end();
            w.ended = true;
            w.scratch.deinit();
        }

        fn sorts(w: *const Self) bool {
            const chosen = w.ctx.selection orelse return false;
            return chosen.sort != null;
        }

        fn close(w: *Self) RenderError!void {
            const ctx = w.ctx;
            if (w.sorts()) {
                const chosen = &ctx.selection.?;
                return chosen.columns.write(ctx, chosen, .from(&w.unsorted.items));
            }
            if (choosable) if (ctx.selection) |*chosen| if (chosen.csv) {
                if (w.count == 0) try by_field.csvHeader(ctx.out, by_field.fieldsFor(ctx, chosen));
                return;
            };
            switch (ctx.output) {
                .json => {
                    if (w.count == 0) try w.json.beginArray();
                    try w.json.endArray();
                    try ctx.out.writeByte('\n');
                },
                .jsonl => {},
                .yaml => if (w.count == 0) try ctx.out.writeAll("[]\n"),
                .text => if (is_struct and w.widths == null) {
                    if (!own_text or ctx.selection != null) try w.releaseSample();
                },
            }
        }

        fn put(w: *Self, row: *const Row) Error!void {
            const ctx = w.ctx;
            const out = ctx.out;
            const arena = w.scratch.allocator();
            if (w.count == 0 and ctx.output == .json) try w.json.beginArray();
            if (choosable) if (!own_text or ctx.selection != null) {
                const chosen = if (ctx.selection) |*c| c else null;
                const fields = by_field.fieldsFor(ctx, chosen);
                if (chosen != null and chosen.?.csv) {
                    if (w.count == 0) try by_field.csvHeader(out, fields);
                    return by_field.csvRow(arena, out, row, fields);
                }
                return switch (ctx.output) {
                    .json => by_field.jsonRow(&w.json, row, fields),
                    .jsonl => by_field.jsonlRow(out, row, fields),
                    .yaml => by_field.yamlRow(out, row, fields, true),
                    .text => w.putCells(try by_field.cellsOf(arena, row, fields)),
                };
            };
            if (choosable and !own_text) unreachable;
            switch (ctx.output) {
                .json => try w.json.write(row.*),
                .jsonl => try jsonLine(out, row.*),
                .yaml => {
                    try out.writeByte('-');
                    try yaml(out, row.*, 2, .item);
                },
                .text => if (is_struct and !own_text) {
                    try w.putCells(try by_field.cellsOf(arena, row, by_field.fieldsFor(ctx, null)));
                } else try out.print("{s}\n", .{try cell(arena, row.*)}),
            }
        }

        /// Writes a row of a table, or holds it back while there are too few to line up.
        fn putCells(w: *Self, cells: []const []const u8) Error!void {
            if (w.widths) |widths| return tableRow(w.ctx.out, cells, widths);
            try w.sample.append(w.ctx.arena, try copy(w.ctx.arena, cells));
            if (w.sample.items.len == text_sample) try w.releaseSample();
        }

        fn releaseSample(w: *Self) Error!void {
            const ctx = w.ctx;
            const chosen = if (ctx.selection) |*c| c else null;
            const titles = try by_field.titlesOf(ctx.arena, by_field.fieldsFor(ctx, chosen), true);
            const widths = try widthsOf(ctx.arena, titles, w.sample.items);
            w.widths = widths;
            try tableRow(ctx.out, titles, widths);
            for (w.sample.items) |cells| try tableRow(ctx.out, cells, widths);
        }
    };
}

/// A `RowWriter` that was not ended; `Context.open_rows`.
pub const OpenRows = struct {
    writer: *anyopaque,
    /// Ends it. One without rows is left without output when the command `failed`.
    finish: *const fn (writer: *anyopaque, failed: bool) RenderError!void,
};

/// `value` with everything it points to, in `arena`.
fn copy(arena: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => {
                const out = if (comptime p.sentinel()) |end|
                    try arena.allocSentinel(p.child, value.len, end)
                else
                    try arena.alloc(p.child, value.len);
                for (out, value) |*to, from| to.* = try copy(arena, from);
                return out;
            },
            .one => switch (@typeInfo(p.child)) {
                .@"opaque", .@"fn" => return value,
                else => {
                    const out = try arena.create(p.child);
                    out.* = try copy(arena, value.*);
                    return out;
                },
            },
            else => return value,
        },
        .optional => return if (value) |inner| try copy(arena, inner) else null,
        .array => {
            var out = value;
            for (&out) |*item| item.* = try copy(arena, item.*);
            return out;
        },
        .@"struct" => |s| {
            var out = value;
            inline for (s.field_names, s.field_attrs) |name, attributes| {
                if (attributes.@"comptime") continue;
                @field(out, name) = try copy(arena, @field(value, name));
            }
            return out;
        },
        .@"union" => |u| if (u.tag_type == null) return value else switch (value) {
            inline else => |payload, tag| return @unionInit(
                T,
                @tagName(tag),
                try copy(arena, payload),
            ),
        },
        else => return value,
    }
}

/// `value` as one CSV cell, before quoting.
fn csvText(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    const T = @TypeOf(value);
    if (comptime hasFormat(T) or isString(T)) return cell(arena, value);
    return switch (@typeInfo(T)) {
        .optional => if (value) |inner| csvText(arena, inner) else "",
        .@"enum" => @tagName(value),
        // JSON has no NaN or infinity.
        .float => std.fmt.allocPrint(arena, "{d}", .{value}),
        else => std.json.Stringify.valueAlloc(arena, value, .{}),
    };
}

/// Cell `i` of a record of `count`, quoted when RFC 4180 needs it, and the comma or line end
/// after it. A lone empty one is quoted too: a blank line is a record that readers skip.
fn csvCell(w: *Writer, value: []const u8, i: usize, count: usize) Writer.Error!void {
    const blank = count == 1 and value.len == 0;
    if (!blank and std.mem.indexOfAny(u8, value, ",\"\r\n") == null) {
        try w.writeAll(value);
    } else {
        try w.writeByte('"');
        for (value) |c| {
            if (c == '"') try w.writeByte('"');
            try w.writeByte(c);
        }
        try w.writeByte('"');
    }
    try w.writeAll(if (i + 1 == count) "\r\n" else ",");
}

const testing = std.testing;

const Server = struct { name: []const u8, port: u16, tags: []const []const u8 = &.{}, up: bool };

fn expectOutput(expected: []const u8, format: Format, value: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(arena.allocator(), &out.writer, format, value);
    try testing.expectEqualStrings(expected, out.written());
}

test "jsonl: a list as one compact object per line, anything else as one line" {
    const servers = [_]Server{
        .{ .name = "web", .port = 80, .tags = &.{"a"}, .up = true },
        .{ .name = "db", .port = 5432, .up = false },
    };
    try expectOutput(
        \\{"name":"web","port":80,"tags":["a"],"up":true}
        \\{"name":"db","port":5432,"tags":[],"up":false}
        \\
    , .jsonl, @as([]const Server, &servers));
    try expectOutput(
        "{\"name\":\"db\",\"port\":5432,\"tags\":[],\"up\":false}\n",
        .jsonl,
        servers[1],
    );
    try expectOutput("\"hello\"\n", .jsonl, "hello");
    try expectOutput("", .jsonl, @as([]const u32, &.{}));
    try expectOutput("1\n2\n", .jsonl, &[_]u32{ 1, 2 });
}

test "a list of structs is a table, or a JSON array" {
    const servers = [_]Server{
        .{ .name = "web", .port = 80, .tags = &.{ "a", "b" }, .up = true },
        .{ .name = "database", .port = 5432, .up = false },
    };
    try expectOutput(
        \\NAME      PORT  TAGS  UP
        \\web       80    a, b  true
        \\database  5432        false
        \\
    , .text, @as([]const Server, &servers));
    try expectOutput(
        \\[
        \\  {
        \\    "name": "web",
        \\    "port": 80,
        \\    "tags": [
        \\      "a",
        \\      "b"
        \\    ],
        \\    "up": true
        \\  },
        \\  {
        \\    "name": "database",
        \\    "port": 5432,
        \\    "tags": [],
        \\    "up": false
        \\  }
        \\]
        \\
    , .json, @as([]const Server, &servers));
}

test "a struct is field: value lines, scalars and strings as they are" {
    const one: Server = .{ .name = "web", .port = 80, .up = true };
    try expectOutput("name: web\nport: 80\ntags: \nup:   true\n", .text, one);
    try expectOutput("hello\n", .text, "hello");
    try expectOutput("42\n", .text, @as(u32, 42));
    try expectOutput("\"hello\"\n", .json, "hello");
    try expectOutput("a\nb\n", .text, @as([]const []const u8, &.{ "a", "b" }));
    const Mode = enum { fast, safe };
    try expectOutput("safe\n", .text, Mode.safe);
}

test "yaml: structs are mappings, slices sequences, a list of structs compact" {
    const servers = [_]Server{
        .{ .name = "web", .port = 80, .tags = &.{ "a", "b" }, .up = true },
        .{ .name = "database", .port = 5432, .up = false },
    };
    try expectOutput(
        \\- name: web
        \\  port: 80
        \\  tags:
        \\    - a
        \\    - b
        \\  up: true
        \\- name: database
        \\  port: 5432
        \\  tags: []
        \\  up: false
        \\
    , .yaml, @as([]const Server, &servers));
    try expectOutput("hello\n", .yaml, "hello");
    try expectOutput("42\n", .yaml, @as(u32, 42));
    try expectOutput("[]\n", .yaml, @as([]const u32, &.{}));
}

test "yaml: nesting, optionals, enums, unions, and empty collections" {
    const Inner = struct { level: ?u8 = null, mode: enum { fast, safe } = .safe };
    const Outer = struct {
        inner: Inner = .{},
        grid: []const []const u16 = &.{ &.{ 1, 2 }, &.{} },
        empty: struct {} = .{},
        choice: union(enum) { none, count: u32 } = .{ .count = 3 },
        bare: union(enum) { none, count: u32 } = .none,
        ratio: f64 = 0.5,
        far: f32 = std.math.inf(f32),
    };
    try expectOutput(
        \\inner:
        \\  level: null
        \\  mode: safe
        \\grid:
        \\  - - 1
        \\    - 2
        \\  - []
        \\empty: {}
        \\choice:
        \\  count: 3
        \\bare: none
        \\ratio: 0.5
        \\far: .inf
        \\
    , .yaml, Outer{});
    const level: ?Inner = .{ .level = 7 };
    try expectOutput("level: 7\nmode: safe\n", .yaml, level);
    try expectOutput("null\n", .yaml, @as(?Inner, null));
}

test "yaml: strings are quoted when they would read back as something else" {
    const plain = [_][]const u8{ "web", "hello world", "a:b", "a#b", "C:\\dir", "x-1", "ünï" };
    for (plain) |string| try testing.expect(!needsQuotes(string));
    const quoted = [_][]const u8{
        "",     " lead", "trail ", "a: b",        "a #b",  "end:", "true", "False", "yes",
        "NO",   "on",    "off",    "y",           "null",  "~",    "8080", "-1.5",  "1e3",
        "0x1F", "0o17",  ".inf",   "-.Inf",       ".NaN",  "[a]",  "{a}",  "*ref",  "&anchor",
        "!tag", "|",     ">",      "'q'",         "\"q\"", "%d",   "@x",   "`x`",   "#c",
        "?",    ",",     "-x",     "line\nbreak",
    };
    for (quoted) |string| try testing.expect(needsQuotes(string));
    const Pair = struct { key: []const u8, value: []const u8 };
    try expectOutput(
        \\key: "true"
        \\value: "say \"hi\"\n\ttab \\ \x01"
        \\
    , .yaml, Pair{ .key = "true", .value = "say \"hi\"\n\ttab \\ \x01" });
    try expectOutput("- \"\"\n- \"8080\"\n- plain\n", .yaml, @as([]const []const u8, &.{
        "",
        "8080",
        "plain",
    }));
}

test "yaml: a type's format method is its text, quoted when it needs to be" {
    const Version = struct {
        major: u8,
        pub fn format(v: @This(), w: *Writer) Writer.Error!void {
            try w.print("{d}", .{v.major});
        }
    };
    const Name = struct {
        pub fn format(_: @This(), w: *Writer) Writer.Error!void {
            try w.writeAll("v-next");
        }
    };
    const Long = struct {
        pub fn format(_: @This(), w: *Writer) Writer.Error!void {
            try w.splatByteAll('a', 300);
            try w.writeAll(": \"b\"");
        }
    };
    try expectOutput("\"2\"\n", .yaml, Version{ .major = 2 });
    try expectOutput("v-next\n", .yaml, Name{});
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(testing.allocator);
    try expected.append(testing.allocator, '"');
    try expected.appendNTimes(testing.allocator, 'a', 300);
    try expected.appendSlice(testing.allocator, ": \\\"b\\\"\"\n");
    try expectOutput(expected.items, .yaml, Long{});
}

test "text_columns chooses, orders, and names the text columns; JSON keeps every field" {
    const Repo = struct {
        name: []const u8,
        path: []const u8,
        dirty: u32,
        pub const text_columns = .{ .dirty = "CHANGES", .name = "Repository" };
    };
    const repos = [_]Repo{
        .{ .name = "日本", .path = "/r/a", .dirty = 2 },
        .{ .name = "web", .path = "/r/b", .dirty = 0 },
    };
    try expectOutput(
        \\CHANGES  Repository
        \\2        日本
        \\0        web
        \\
    , .text, @as([]const Repo, &repos));
    try expectOutput("CHANGES:    0\nRepository: web\n", .text, repos[1]);
    try expectOutput(
        "{\"name\":\"web\",\"path\":\"/r/b\",\"dirty\":0}\n",
        .jsonl,
        repos[1],
    );
}

test "table columns line up by display width" {
    const Row = struct { name: []const u8, n: u8 };
    const rows = [_]Row{ .{ .name = "日本語", .n = 1 }, .{ .name = "e\u{301}", .n = 2 } };
    try expectOutput("NAME    N\n日本語  1\ne\u{301}       2\n", .text, @as([]const Row, &rows));
}

const cli_testing = @import("testing.zig");
const Command = @import("Command.zig");
const spec = @import("spec.zig");

const Disk = struct {
    name: []const u8,
    size: ?i64 = null,
    kind: enum { ssd, hdd } = .ssd,
    load: f32 = 0,
    tags: []const []const u8 = &.{},

    pub const text_columns = .{ .name = "DISK", .size = "BYTES" };
};

const disks = [_]Disk{
    .{ .name = "b", .size = 9, .kind = .hdd, .load = 0.5, .tags = &.{ "x", "z" } },
    .{ .name = "a", .size = null, .load = std.math.nan(f32) },
    .{ .name = "c,\"q\"", .size = 100, .load = 0.25 },
    .{ .name = "=1+1", .size = -20, .kind = .hdd },
};

fn showDisks(ctx: *Context) !void {
    if (ctx.args.len == 0) return ctx.render(@as([]const Disk, &disks));
    if (std.mem.eql(u8, ctx.args[0], "one")) return ctx.render(disks[0]);
    if (std.mem.eql(u8, ctx.args[0], "none")) return ctx.render(@as([]const Disk, &.{}));
    if (std.mem.eql(u8, ctx.args[0], "unnamed")) {
        return ctx.render(@as([]const Disk, &.{ .{ .name = "" }, disks[0] }));
    }
    return ctx.render("done");
}

fn disksCommand(comptime name: []const u8, comptime chosen: bool) Command {
    const base = .{ .name = name, .output = true, .run = showDisks, .args = .{ .max = 1 } };
    return if (chosen) spec.command(.{
        .name = base.name,
        .output = base.output,
        .run = base.run,
        .args = base.args,
        .columns = Disk,
    }) else spec.command(base);
}

const disk_app: @import("App.zig") = .{ .root = &spec.command(.{
    .name = "app",
    .subcommands = .{ disksCommand("disks", true), disksCommand("plain", false) },
}) };

fn expectDisks(args: []const []const u8, expected: []const u8) !void {
    const words = try std.mem.concat(testing.allocator, []const u8, &.{ &.{"disks"}, args });
    defer testing.allocator.free(words);
    var run = try cli_testing.run(disk_app, words, .{});
    defer run.deinit();
    try run.expect(0, expected, "");
}

test "--fields selects and orders, in every format" {
    try expectDisks(&.{ "--fields", "kind,name,kind" },
        \\KIND  DISK
        \\hdd   b
        \\ssd   a
        \\ssd   c,"q"
        \\hdd   =1+1
        \\
    );
    try expectDisks(&.{ "one", "--fields=tags,name" }, "tags: x, z\nDISK: b\n");
    try expectDisks(&.{ "one", "-ojson", "--fields=tags", "--fields=name" },
        \\{
        \\  "tags": [
        \\    "x",
        \\    "z"
        \\  ],
        \\  "name": "b"
        \\}
        \\
    );
    try expectDisks(&.{ "one", "-oyaml", "--fields=tags,name" }, "tags:\n  - x\n  - z\nname: b\n");
    try expectDisks(&.{ "-ojsonl", "--fields=size", "--sort=name" },
        \\{"size":-20}
        \\{"size":null}
        \\{"size":9}
        \\{"size":100}
        \\
    );
    try expectDisks(&.{ "none", "-ojson", "--fields=size" }, "[]\n");
    try expectDisks(&.{ "none", "-oyaml", "--fields=size" }, "[]\n");
}

test "--sort compares by type; rows without a value come last" {
    try expectDisks(&.{ "--sort", "size" }, "DISK   BYTES\n=1+1   -20\nb      9\n" ++
        "c,\"q\"  100\na      \n");
    try expectDisks(&.{ "--sort", "-size" }, "DISK   BYTES\nc,\"q\"  100\nb      9\n" ++
        "=1+1   -20\na      \n");
    try expectDisks(&.{ "--sort=-kind", "--fields=name" }, "DISK\nb\n=1+1\na\nc,\"q\"\n");
    try expectDisks(&.{ "--sort=load", "--fields=name" }, "DISK\n=1+1\nc,\"q\"\nb\na\n");
}

test "-o csv: RFC 4180, every field unless --fields chose" {
    try expectDisks(&.{ "-o", "csv" }, "name,size,kind,load,tags\r\n" ++
        "b,9,hdd,0.5,\"[\"\"x\"\",\"\"z\"\"]\"\r\n" ++
        "a,,ssd,nan,[]\r\n" ++
        "\"c,\"\"q\"\"\",100,ssd,0.25,[]\r\n" ++
        "=1+1,-20,hdd,0,[]\r\n");
    try expectDisks(&.{ "one", "-ocsv", "--fields=size,name" }, "size,name\r\n9,b\r\n");
    try expectDisks(&.{ "none", "-ocsv" }, "name,size,kind,load,tags\r\n");
    // A lone empty field is no blank line, which would lose the row.
    try expectDisks(&.{ "unnamed", "-ocsv", "--fields=name" }, "name\r\n\"\"\r\nb\r\n");
    try expectDisks(&.{ "unnamed", "-ocsv", "--fields=size" }, "size\r\n\"\"\r\n9\r\n");
    try expectDisks(&.{ "unnamed", "-ocsv", "--fields=name,size" }, "name,size\r\n,\r\nb,9\r\n");
}

test "a name that is not a field is a usage error; so is a value that is not the row" {
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{
            &.{ "disks", "--fields", "name,sizes" },
            "app: invalid value \"sizes\" for flag --fields: expected one of name, size, " ++
                "kind, load, tags\nDid you mean \"size\"?\nRun 'app disks --help' for usage.\n",
        },
        .{
            &.{ "disks", "--sort", "tags" },
            "app: invalid value \"tags\" for flag --sort: expected one of name, size, kind, " ++
                "load, -name, -size, -kind, -load\nRun 'app disks --help' for usage.\n",
        },
        .{
            &.{ "disks", "other", "-ocsv" },
            "app: --fields, --sort, and -o csv do not apply to this output\n" ++
                "Run 'app disks --help' for usage.\n",
        },
    };
    for (cases) |case| {
        var run = try cli_testing.run(disk_app, case[0], .{});
        defer run.deinit();
        try run.expect(2, "", case[1]);
    }
    try expectDisks(&.{"other"}, "done\n");
}

test "without its flags, .columns changes no output" {
    for ([_][]const u8{ "text", "json", "yaml", "jsonl" }) |format| {
        for ([_][]const u8{ "", "one", "none", "other" }) |what| {
            const args = [_][]const u8{ "plain", "-o", format, what };
            const given = args[0 .. args.len - @intFromBool(what.len == 0)];
            var plain = try cli_testing.run(disk_app, given, .{});
            defer plain.deinit();
            try testing.expectEqual(0, plain.status);
            try expectDisks(given[1..], plain.out);
            if (what.len == 0 or std.mem.eql(u8, what, "none")) {
                // Choosing every field writes what choosing none does.
                if (!std.mem.eql(u8, format, "text")) {
                    var all: std.ArrayList([]const u8) = .empty;
                    defer all.deinit(testing.allocator);
                    try all.appendSlice(testing.allocator, given[1..]);
                    try all.append(testing.allocator, "--fields=name,size,kind,load,tags");
                    try expectDisks(all.items, plain.out);
                }
            }
        }
    }
}

test "completion offers the fields, after a comma too" {
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "__complete2", "disks", "--fields", "" }, "name\nsize\nkind\nload\ntags\n" },
        .{ &.{ "__complete2", "disks", "--fields=name,s" }, "--fields=name,size\n" },
        .{ &.{ "__complete2", "disks", "--sort", "-n" }, "-name\n" },
        .{ &.{ "__complete2", "disks", "-o", "c" }, "csv\n" },
        .{ &.{ "__complete2", "plain", "-o", "c" }, "" },
    };
    for (cases) |case| {
        var run = try cli_testing.run(disk_app, case[0], .{});
        defer run.deinit();
        try run.expect(0, case[1], "");
    }
}

/// `disks` a row at a time from memory that is used again, as `ctx.rows` allows.
fn streamDisks(ctx: *Context) !void {
    const what = if (ctx.args.len > 0) ctx.args[0] else "";
    if (std.mem.eql(u8, what, "other")) {
        const words = try ctx.rows([]const u8);
        try words.write(&.{ "a: b", "c" });
        return;
    }
    const rows = try ctx.rows(Disk);
    if (std.mem.eql(u8, what, "early")) return ctx.fail("no answer", .{});
    if (std.mem.eql(u8, what, "none")) return rows.end();
    for (disks, 0..) |disk, i| {
        if (i == 2 and std.mem.eql(u8, what, "broken")) return ctx.fail("page 3 is missing", .{});
        var name: [16]u8 = undefined;
        @memcpy(name[0..disk.name.len], disk.name);
        var page = [_]Disk{disk};
        page[0].name = name[0..disk.name.len];
        try rows.write(&page);
        page[0] = undefined;
        name = undefined;
    }
    try rows.write(&.{});
    try rows.end();
}

const stream_app: @import("App.zig") = .{ .root = &spec.command(.{
    .name = "app",
    .subcommands = .{
        spec.command(.{
            .name = "disks",
            .output = true,
            .columns = Disk,
            .args = .{ .max = 1 },
            .run = streamDisks,
        }),
        spec.command(.{
            .name = "plain",
            .output = true,
            .args = .{ .max = 1 },
            .run = streamDisks,
        }),
    },
}) };

test "rows written one by one are what render writes of the list" {
    const flags = [_][]const []const u8{
        &.{},                                       &.{"--fields=size,name"},
        &.{ "--sort=-size", "--fields=name,load" }, &.{"--sort=name"},
    };
    for ([_][]const u8{ "text", "json", "yaml", "jsonl", "csv" }) |format| {
        for ([_][]const u8{ "disks", "none" }) |what| for (flags) |extra| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(testing.allocator);
            try args.appendSlice(testing.allocator, &.{ "disks", "-o", format });
            if (what[0] == 'n') try args.append(testing.allocator, what);
            try args.appendSlice(testing.allocator, extra);
            var whole = try cli_testing.run(disk_app, args.items, .{});
            defer whole.deinit();
            var streamed = try cli_testing.run(stream_app, args.items, .{});
            defer streamed.deinit();
            try streamed.expect(0, whole.out, "");
            if (extra.len > 0 or std.mem.eql(u8, format, "csv")) continue;
            args.items[0] = "plain";
            var plain = try cli_testing.run(stream_app, args.items, .{});
            defer plain.deinit();
            try plain.expect(0, whole.out, "");
        };
    }
}

test "a list that ends early is a whole document of what came; one never begun is nothing" {
    const cases = [_][3][]const u8{
        .{ "json", "[\n  {\n    \"name\": \"b\"\n  },\n  {\n    \"name\": \"a\"\n  }\n]\n", "" },
        .{ "yaml", "- name: b\n- name: a\n", "" },
        .{ "jsonl", "{\"name\":\"b\"}\n{\"name\":\"a\"}\n", "" },
        .{ "csv", "name\r\nb\r\na\r\n", "" },
        .{ "text", "DISK\nb\na\n", "" },
    };
    for (cases) |case| {
        const json = std.mem.startsWith(u8, case[0], "json");
        var broken = try cli_testing.run(
            stream_app,
            &.{ "disks", "broken", "--fields=name", "-o", case[0] },
            .{},
        );
        defer broken.deinit();
        try broken.expect(1, case[1], if (json)
            "{\"error\":\"page 3 is missing\"}\n"
        else
            "app: page 3 is missing\n");
        var early = try cli_testing.run(stream_app, &.{ "disks", "early", "-o", case[0] }, .{});
        defer early.deinit();
        try early.expect(1, "", if (json)
            "{\"error\":\"no answer\"}\n"
        else
            "app: no answer\n");
    }
    // Rows of another type are nothing to choose fields of.
    var other = try cli_testing.run(stream_app, &.{ "disks", "other", "-o", "csv" }, .{});
    defer other.deinit();
    try testing.expectEqual(2, other.status);
    // Never ended by the handler, which did not fail.
    var words = try cli_testing.run(stream_app, &.{ "plain", "other", "-o", "yaml" }, .{});
    defer words.deinit();
    try words.expect(0, "- \"a: b\"\n- c\n", "");
}

test "text: columns line up by the first rows, and a wider cell later moves its own line only" {
    const Row = struct { id: []const u8, n: u32 };
    const app: @import("App.zig") = .{
        .root = comptime &spec.command(.{
            .name = "app",
            .run = struct {
                fn run(ctx: *Context) !void {
                    const rows = try ctx.rows(Row);
                    for (0..text_sample + 2) |i| {
                        // Held back until the widths are known.
                        try testing.expectEqual(i >= text_sample, ctx.out.end > 0);
                        const id = if (i == text_sample) "wide" else "a";
                        try rows.write(&.{.{ .id = id, .n = 7 }});
                    }
                    try rows.end();
                }
            }.run,
        }),
    };
    var run = try cli_testing.run(app, &.{}, .{});
    defer run.deinit();
    try testing.expectEqual(0, run.status);
    try testing.expect(std.mem.startsWith(u8, run.out, "ID  N\na   7\n"));
    try testing.expect(std.mem.endsWith(u8, run.out, "a   7\nwide  7\na   7\n"));
}

test "a JSON value is written as what it holds" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var value = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"rows":[{"id":1,"big":12345678901234567890,"tags":["a","true"]},{"id":2,"name":"b"}],
        \\ "none":null,"empty":{},"ok":true}
    , .{});
    var out: Writer.Allocating = .init(arena);
    try write(arena, &out.writer, .yaml, value);
    try testing.expectEqualStrings(
        \\rows:
        \\  - id: 1
        \\    big: 12345678901234567890
        \\    tags:
        \\      - a
        \\      - "true"
        \\  - id: 2
        \\    name: b
        \\none: null
        \\empty: {}
        \\ok: true
        \\
    , out.written());
    out.clearRetainingCapacity();
    try write(arena, &out.writer, .text, value.object.get("rows").?);
    try testing.expectEqualStrings(
        \\ID  BIG                   TAGS          NAME
        \\1   12345678901234567890  ["a","true"]  
        \\2                                       b
        \\
    , out.written());
    out.clearRetainingCapacity();
    _ = value.object.orderedRemove("rows");
    try write(arena, &out.writer, .text, value);
    try testing.expectEqualStrings("none:  \nempty: {}\nok:    true\n", out.written());
}
