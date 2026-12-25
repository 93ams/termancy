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

fn list(arena: Allocator, w: *Writer, comptime Item: type, items: []const Item) Error!void {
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
    const widths = try arena.alloc(usize, titles.len);
    for (titles, widths, 0..) |title, *width, i| {
        width.* = display.of(title);
        for (rows) |row| width.* = @max(width.*, display.of(row[i]));
    }
    try tableRow(w, titles, widths);
    for (rows) |row| try tableRow(w, row, widths);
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
    try w.splatByteAll(' ', width - used + 2);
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

            const people = !chosen.csv and ctx.output == .text;
            const fields = if (chosen.fields.len > 0)
                chosen.fields
            else if (people)
                &textFields()
            else
                &allFields();
            const w = ctx.out;
            if (chosen.csv) return csv(arena, w, rows, fields);
            switch (ctx.output) {
                .text => try writeText(arena, w, rows, fields, value.list),
                .json => {
                    try json(w, rows, fields, value.list, .{ .whitespace = .indent_2 });
                    try w.writeByte('\n');
                },
                .jsonl => for (rows) |row| {
                    try json(w, &.{row}, fields, false, .{});
                    try w.writeByte('\n');
                },
                .yaml => {
                    if (value.list and rows.len == 0) return w.writeAll("[]\n");
                    const indent: usize = if (value.list) 2 else 0;
                    for (rows) |row| for (fields, 0..) |index, i| {
                        if (value.list) try w.writeAll(if (i == 0) "- " else "  ");
                        try yamlKey(w, names[index]);
                        try yamlField(w, row, index, indent + 2);
                    };
                },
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
            const titles = try arena.alloc([]const u8, fields.len);
            for (titles, fields) |*title, index| title.* = titleOf(index, is_list);
            const cells = try arena.alloc([]const []const u8, rows.len);
            for (cells, rows) |*row_cells, row| {
                const out = try arena.alloc([]const u8, fields.len);
                for (out, fields) |*shown, index| inline for (names, 0..) |name, i| {
                    if (index == i) shown.* = try cell(arena, @field(row, name));
                };
                row_cells.* = out;
            }
            if (is_list) return table(arena, w, titles, cells);
            try lines(w, titles, cells[0]);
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
            for (rows) |row| {
                try out.beginObject();
                for (fields) |index| inline for (names, 0..) |name, i| if (index == i) {
                    try out.objectField(name);
                    try out.write(@field(row, name));
                };
                try out.endObject();
            }
            if (is_list) try out.endArray();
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
            for (fields, 0..) |index, i| try csvCell(w, names[index], i, fields.len);
            for (rows) |row| for (fields, 0..) |index, i| inline for (names, 0..) |name, n| if (index == n) {
                const shown = try csvText(arena, @field(row, name));
                try csvCell(w, shown, i, fields.len);
            };
        }
    };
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
