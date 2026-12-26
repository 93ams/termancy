//! CSV and TSV: a table as an array of tables keyed by the header line's column names,
//! or, without a header, an array of arrays of fields.
//!
//! Quoting is RFC 4180's: a field in double quotes may hold the separator and line breaks,
//! with `""` standing for a quote. Fields are text; `ParseOptions.infer` types them as
//! `cfg.infer` does (`42`, `true`, `1.5`), and an empty field is then null. Written back,
//! the header is every key of the rows, in the order they first appear; a row without a
//! key leaves its field empty, and a table or array in a field is `error.Unrepresentable`.
//!
//! A CSV document is an array, so it is read and written by `Format` (`termancy cfg
//! convert`), not loaded as a layer of a `Config`, whose files hold tables.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = @import("value.zig").Value;
const Array = @import("value.zig").Array;
const Diagnostic = @import("Diagnostic.zig");
const scalar = @import("scalar.zig");
const bomLength = @import("format.zig").bomLength;

/// What `parse` can fail with.
pub const Error = error{SyntaxError} || Allocator.Error;

/// How a document is read.
pub const ParseOptions = struct {
    /// One UTF-8 character: `,` for CSV, `\t` for TSV.
    separator: []const u8 = ",",
    /// Whether the first record names the columns. Without one, each row is an array.
    header: bool = true,
    /// Type each field as `cfg.infer` does, rather than keeping it as text.
    infer: bool = false,
    /// A quote may appear in an unquoted field, and a lone quote in a quoted one.
    lazy_quotes: bool = false,
    /// The fields each record must have: 0 as many as the first, below 0 any number. Under
    /// a header and below 0, a short row leaves its last columns out; a long one is an
    /// error.
    fields_per_record: isize = 0,
};

/// Reads CSV.
pub fn parse(arena: Allocator, source: []const u8, diag: ?*Diagnostic) Error!Value {
    return parseWith(arena, source, .{}, diag);
}

/// Reads CSV or other separated values as `options` say.
pub fn parseWith(
    arena: Allocator,
    source: []const u8,
    options: ParseOptions,
    diag: ?*Diagnostic,
) Error!Value {
    var reader: Reader = .{
        .separator = options.separator,
        .lazy_quotes = options.lazy_quotes,
        .fields_per_record = options.fields_per_record,
    };
    const records = reader.parse(arena, source) catch |err| {
        const message = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnterminatedQuote => "a quoted field never ends",
            error.BareQuote => "a quote in an unquoted field",
            error.Quote => "a quote in a quoted field must be doubled",
            error.FieldCount => "a row has a different number of fields than the first",
        };
        if (diag) |d| d.* = .{ .line = @intCast(reader.line), .column = 1, .message = message };
        return error.SyntaxError;
    };
    var rows: Array = .empty;
    if (!options.header) {
        for (records) |record| {
            var row: Array = .empty;
            for (record) |f| try row.append(arena, fieldValue(f, options.infer));
            try rows.append(arena, .{ .array = row });
        }
        return .{ .array = rows };
    }
    if (records.len == 0) return .{ .array = rows };
    const names = records[0];
    for (names, 0..) |name, i| for (names[0..i]) |earlier| {
        if (std.mem.eql(u8, name, earlier)) {
            if (diag) |d| d.* = .{ .line = 1, .column = 1, .message = "a column name repeats" };
            return error.SyntaxError;
        }
    };
    for (records[1..]) |record| {
        if (record.len > names.len) {
            const message = "a row has more fields than the header";
            if (diag) |d| d.* = .{ .message = message };
            return error.SyntaxError;
        }
        var row: Value = .empty_table;
        for (record, 0..) |f, i| try row.table.put(arena, names[i], fieldValue(f, options.infer));
        try rows.append(arena, row);
    }
    return .{ .array = rows };
}

/// Where the records of a document are, the header first; `spans` gathers them.
pub const Record = struct {
    fields: []const []const u8,
    /// Each field's text, its quotes included.
    places: []const [2]usize,
    /// From the first field to past the line break.
    start: usize,
    end: usize,
};

/// Reads `source` as `Reader` does and returns where its records are.
pub fn spans(
    arena: Allocator,
    source: []const u8,
    separator: []const u8,
) Reader.ReadError![]const Record {
    var list: std.ArrayList(Record) = .empty;
    var reader: Reader = .{ .separator = separator, .records = &list };
    _ = try reader.parse(arena, source);
    return list.items;
}

fn fieldValue(text: []const u8, infer: bool) Value {
    if (!infer) return .{ .string = text };
    if (text.len == 0) return .null;
    return scalar.infer(text);
}

/// What `write` can fail with.
pub const WriteError = Writer.Error || error{Unrepresentable};

/// How a document is written.
pub const WriteOptions = struct {
    /// One UTF-8 character: `,` for CSV, `\t` for TSV.
    separator: []const u8 = ",",
};

/// Writes an array of tables under a header, or an array of arrays as rows; anything
/// else, or a table or array in a field, is `error.Unrepresentable`.
pub fn write(writer: *Writer, value: Value, options: WriteOptions) WriteError!void {
    if (value != .array) return error.Unrepresentable;
    const rows = value.array.items;
    if (rows.len > 0 and rows[0] == .array) {
        for (rows) |row| {
            if (row != .array) return error.Unrepresentable;
            const items = row.array.items;
            if (items.len == 1 and isEmpty(items[0])) {
                try writer.writeAll(lone_empty);
                continue;
            }
            for (items, 0..) |item, i| {
                if (i > 0) try writer.writeAll(options.separator);
                try writeValue(writer, item, options.separator);
            }
            try writer.writeByte('\n');
        }
        return;
    }
    if (rows.len == 0) return;
    if (rows[0] != .table) return error.Unrepresentable;
    // The first row's columns, any number of them, then those only later rows have.
    const first = rows[0].table;
    // shortcut: at most 256 columns the first row lacks, as they are gathered without an
    // allocator; take one once such tables matter.
    var more: [256][]const u8 = undefined;
    var count: usize = 0;
    for (rows[1..]) |row| {
        if (row != .table) return error.Unrepresentable;
        for (row.table.keys()) |key| {
            if (first.contains(key)) continue;
            for (more[0..count]) |name| {
                if (std.mem.eql(u8, name, key)) break;
            } else {
                if (count == more.len) return error.Unrepresentable;
                more[count] = key;
                count += 1;
            }
        }
    }
    const columns: Columns = .{ .first = first.keys(), .more = more[0..count] };
    const total = columns.first.len + count;
    if (total == 0) return;
    if (total == 1 and columns.name(0).len == 0) {
        try writer.writeAll(lone_empty);
    } else {
        for (0..total) |i| {
            if (i > 0) try writer.writeAll(options.separator);
            try writeField(writer, columns.name(i), options.separator);
        }
        try writer.writeByte('\n');
    }
    for (rows) |row| {
        if (total == 1 and isEmpty(row.table.get(columns.name(0)) orelse .null)) {
            try writer.writeAll(lone_empty);
            continue;
        }
        for (0..total) |i| {
            if (i > 0) try writer.writeAll(options.separator);
            if (row.table.get(columns.name(i))) |v| try writeValue(writer, v, options.separator);
        }
        try writer.writeByte('\n');
    }
}

const Columns = struct {
    first: []const []const u8,
    more: []const []const u8,

    fn name(columns: Columns, i: usize) []const u8 {
        const n = columns.first.len;
        return if (i < n) columns.first[i] else columns.more[i - n];
    }
};

/// A record of one empty field: unquoted it would be a blank line, which readers skip.
const lone_empty = "\"\"\n";

fn isEmpty(v: Value) bool {
    return switch (v) {
        .null => true,
        .string => |s| s.len == 0,
        else => false,
    };
}

/// A scalar as one field: text quoted where it must be, null empty, the rest as `{f}`
/// writes them.
fn writeValue(writer: *Writer, v: Value, separator: []const u8) WriteError!void {
    switch (v) {
        .table, .array => return error.Unrepresentable,
        .string, .datetime => |s| try writeField(writer, s, separator),
        .null => {},
        else => {
            var buffer: [64]u8 = undefined;
            const shown = std.fmt.bufPrint(&buffer, "{f}", .{v}) catch unreachable; // A number.
            try writeField(writer, shown, separator);
        },
    }
}

/// A CSV reader as Go's `encoding/csv`: fields end at `separator`,
/// records at a line break (`\n` or `\r\n`). A field in double quotes may hold separators
/// and line breaks, with `""` standing for a quote. Blank lines are skipped, and so is a
/// byte-order mark at the start.
pub const Reader = struct {
    /// One UTF-8 character.
    separator: []const u8 = ",",
    /// A quote may appear in an unquoted field, and a lone quote in a quoted one.
    lazy_quotes: bool = false,
    /// The fields each record must have: 0 as many as the first, below 0 any number.
    fields_per_record: isize = 0,
    /// After an error, the line it is on (counted from 1); for `FieldCount`, the
    /// record's first line, the fields it has, and the fields wanted.
    line: usize = 1,
    found: usize = 0,
    wanted: usize = 0,
    /// Where to gather the records' places (`spans`).
    records: ?*std.ArrayList(Record) = null,

    pub const ReadError = error{ OutOfMemory, BareQuote, Quote, UnterminatedQuote, FieldCount };

    /// The records in `input`.
    pub fn parse(
        csv: *Reader,
        arena: Allocator,
        input: []const u8,
    ) ReadError![]const []const []const u8 {
        const text = input[bomLength(input)..];
        const offset = input.len - text.len;
        var records: std.ArrayList([]const []const u8) = .empty;
        var wanted: ?usize = std.math.cast(usize, csv.fields_per_record);
        if (wanted == 0) wanted = null;
        csv.line = 1;
        var i: usize = 0;
        while (i < text.len) {
            if (lineEnd(text, i)) |n| {
                i += n;
                csv.line += 1;
                continue;
            }
            const first_line = csv.line;
            const start = i;
            var fields: std.ArrayList([]const u8) = .empty;
            var places: std.ArrayList([2]usize) = .empty;
            while (true) {
                const from = i;
                try fields.append(arena, try csv.field(arena, text, &i));
                if (csv.records != null) try places.append(arena, .{ offset + from, offset + i });
                if (std.mem.startsWith(u8, text[i..], csv.separator)) {
                    i += csv.separator.len;
                } else break;
            }
            if (i < text.len) {
                i += lineEnd(text, i).?;
                csv.line += 1;
            }
            if (csv.fields_per_record == 0 and wanted == null) wanted = fields.items.len;
            if (wanted) |n| if (fields.items.len != n) {
                csv.line = first_line;
                csv.found = fields.items.len;
                csv.wanted = n;
                return error.FieldCount;
            };
            try records.append(arena, fields.items);
            if (csv.records) |list| try list.append(arena, .{
                .fields = fields.items,
                .places = places.items,
                .start = offset + start,
                .end = offset + i,
            });
        }
        return records.items;
    }

    /// The field at `i.*`; leaves `i.*` on the separator or line break after it.
    fn field(csv: *Reader, arena: Allocator, text: []const u8, i: *usize) ReadError![]const u8 {
        const start = i.*;
        if (start >= text.len or text[start] != '"') {
            var end = start;
            while (end < text.len and !csv.separatorAt(text, end) and lineEnd(text, end) == null) {
                end += 1;
            }
            i.* = end;
            const value = text[start..end];
            if (!csv.lazy_quotes and std.mem.indexOfScalar(u8, value, '"') != null) {
                return error.BareQuote;
            }
            return value;
        }
        var value: std.ArrayList(u8) = .empty;
        var at = start + 1;
        while (true) {
            const quote = std.mem.indexOfScalarPos(u8, text, at, '"') orelse {
                if (!csv.lazy_quotes) return error.UnterminatedQuote;
                try csv.appendLines(arena, &value, text[at..]);
                i.* = text.len;
                return value.items;
            };
            try csv.appendLines(arena, &value, text[at..quote]);
            at = quote + 1;
            if (at < text.len and text[at] == '"') {
                try value.append(arena, '"');
                at += 1;
            } else if (at == text.len or csv.separatorAt(text, at) or lineEnd(text, at) != null) {
                i.* = at;
                return value.items;
            } else if (csv.lazy_quotes) {
                try value.append(arena, '"');
            } else return error.Quote;
        }
    }

    /// Appends `text` to `value` with each `\r\n` as `\n`, counting its lines.
    fn appendLines(
        csv: *Reader,
        arena: Allocator,
        value: *std.ArrayList(u8),
        text: []const u8,
    ) Allocator.Error!void {
        var rest = text;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |n| {
            try value.appendSlice(arena, std.mem.trimEnd(u8, rest[0..n], "\r"));
            try value.append(arena, '\n');
            csv.line += 1;
            rest = rest[n + 1 ..];
        }
        try value.appendSlice(arena, rest);
    }

    /// Whether the separator starts at `i`.
    fn separatorAt(csv: *const Reader, text: []const u8, i: usize) bool {
        return std.mem.startsWith(u8, text[i..], csv.separator);
    }

    /// The length of the line break at `i`: `\n`, `\r\n`, or a `\r` that ends the text.
    fn lineEnd(text: []const u8, i: usize) ?usize {
        if (text[i] == '\n') return 1;
        if (text[i] != '\r') return null;
        if (i + 1 == text.len) return 1;
        return if (text[i + 1] == '\n') 2 else null;
    }
};

/// Writes `fields` as one record, quoting the fields that need it (as Go's `csv.Writer`
/// does), or a lone empty one (which Go leaves a blank line), and a line break.
pub fn writeRecord(
    w: *Writer,
    fields: []const []const u8,
    separator: []const u8,
) Writer.Error!void {
    if (fields.len == 1 and fields[0].len == 0) return w.writeAll(lone_empty);
    for (fields, 0..) |f, i| {
        if (i > 0) try w.writeAll(separator);
        try writeField(w, f, separator);
    }
    try w.writeByte('\n');
}

/// Writes one field, in quotes when it holds a quote, a line break, or the separator, or
/// starts with a space or tab.
pub fn writeField(w: *Writer, f: []const u8, separator: []const u8) Writer.Error!void {
    const spaced = f.len > 0 and (f[0] == ' ' or f[0] == '\t');
    const special = std.mem.indexOfAny(u8, f, "\"\n\r") != null or
        std.mem.indexOf(u8, f, separator) != null;
    if (!spaced and !special) return w.writeAll(f);
    try w.writeByte('"');
    for (f) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

const testing = std.testing;
const edit = @import("edit.zig");

fn readAll(
    arena: *std.heap.ArenaAllocator,
    text: []const u8,
    csv: Reader,
) ![]const []const []const u8 {
    var reader = csv;
    return reader.parse(arena.allocator(), text);
}

test "a table of many columns is read, written, and edited" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    for (0..1000) |i| try text.writer.print("{s}c{d}", .{ if (i > 0) "," else "", i });
    for (0..1000) |i| try text.writer.print("{s}{d}", .{ if (i > 0) "," else "\n", i });
    try text.writer.writeByte('\n');
    var tree = try parse(a, text.written(), null);
    var out: std.Io.Writer.Allocating = .init(a);
    try write(&out.writer, tree, .{});
    try testing.expectEqualStrings(text.written(), out.written());
    const change: edit.Edit = .{ .set = .{ .key = "0.c999", .value = .{ .string = "x" } } };
    const edited = (try edit.apply(a, .csv, text.written(), change)).?;
    try testing.expect(std.mem.endsWith(u8, edited, ",998,x\n"));
    // A column only a later row has goes after them.
    try tree.array.append(a, .empty_table);
    try tree.put(a, "1.new", .{ .int = 1 });
    out.clearRetainingCapacity();
    try write(&out.writer, tree, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), ",c999,new\n") != null);
    try testing.expect(std.mem.endsWith(u8, out.written(), ",,1\n"));
}

test "Reader: quotes, line breaks, blank lines, and a byte-order mark" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const records = try readAll(
        &arena,
        "\xef\xbb\xbfname,note\r\nAda,\"says \"\"hi\"\", twice\"\n\nBob,\"two\r\nlines\"\nC,\r",
        .{},
    );
    try testing.expectEqual(4, records.len);
    try testing.expectEqualStrings("name", records[0][0]);
    try testing.expectEqualStrings("says \"hi\", twice", records[1][1]);
    try testing.expectEqualStrings("two\nlines", records[2][1]);
    try testing.expectEqualStrings("", records[3][1]);
    const tsv = try readAll(&arena, "a\tb c\n", .{ .separator = "\t" });
    try testing.expectEqualStrings("b c", tsv[0][1]);
    const piped = try readAll(&arena, "a│\"b│c\"│d\n", .{ .separator = "│" });
    try testing.expectEqualStrings("b│c", piped[0][1]);
    try testing.expectEqualStrings("d", piped[0][2]);
}

test "Reader: stray quotes are errors, with the line, unless lazy" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var csv: Reader = .{};
    try testing.expectError(error.BareQuote, csv.parse(arena.allocator(), "a\nb\"c\n"));
    try testing.expectEqual(2, csv.line);
    try testing.expectError(error.Quote, csv.parse(arena.allocator(), "\"a\n\"b\"c\n"));
    try testing.expectEqual(2, csv.line);
    try testing.expectError(error.UnterminatedQuote, csv.parse(arena.allocator(), "\"x"));
    const lazy = try readAll(&arena, "b\"c,\"say \"hi\" now\",\"open", .{ .lazy_quotes = true });
    try testing.expectEqualStrings("b\"c", lazy[0][0]);
    try testing.expectEqualStrings("say \"hi\" now", lazy[0][1]);
    try testing.expectEqualStrings("open", lazy[0][2]);
}

test "Reader: fields per record" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var csv: Reader = .{};
    try testing.expectError(error.FieldCount, csv.parse(arena.allocator(), "a,b\n\n1\n"));
    try testing.expectEqual(3, csv.line);
    try testing.expectEqual(1, csv.found);
    try testing.expectEqual(2, csv.wanted);
    csv = .{ .fields_per_record = 1 };
    try testing.expectError(error.FieldCount, csv.parse(arena.allocator(), "a,b\n"));
    const ragged = try readAll(&arena, "a,b\n1\n", .{ .fields_per_record = -1 });
    try testing.expectEqual(1, ragged[1].len);
}

test writeRecord {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try writeRecord(&w, &.{ "plain", "a,b", "say \"x\"" }, ",");
    try writeRecord(&w, &.{ "a,b", " c" }, "\t");
    try testing.expectEqualStrings("plain,\"a,b\",\"say \"\"x\"\"\"\na,b\t\" c\"\n", w.buffered());
}

test "parse: rows keyed by the header, or arrays without one, typed when asked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse(a, "name,port\nweb,80\n\"db, main\",\n", null);
    try testing.expectEqual(2, rows.array.items.len);
    try testing.expectEqualStrings("80", rows.lookup("0.port").?.string);
    try testing.expectEqualStrings("db, main", rows.lookup("1.name").?.string);
    try testing.expectEqualStrings("", rows.lookup("1.port").?.string);
    const typed = try parseWith(a, "a\tb\n1\t\n", .{ .separator = "\t", .infer = true }, null);
    try testing.expectEqual(1, typed.lookup("0.a").?.int);
    try testing.expectEqual(.null, std.meta.activeTag(typed.lookup("0.b").?));
    const bare = try parseWith(a, "1,2\n3,4\n", .{ .header = false }, null);
    try testing.expectEqualStrings("4", bare.lookup("1.1").?.string);
    try testing.expectEqual(0, (try parse(a, "", null)).array.items.len);
}

test "parse: errors at their line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const bad = parse(arena.allocator(), "a,b\n1,2\nx\"y,2\n", &diag);
    try testing.expectError(error.SyntaxError, bad);
    try testing.expectEqual(3, diag.line);
    try testing.expectEqualStrings("a quote in an unquoted field", diag.message);
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), "a,a\n1,2\n", &diag));
    try testing.expectEqualStrings("a column name repeats", diag.message);
}

test "write: a header from every row's keys, and back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = @import("json.zig");
    const rows = "[{\"n\": \"x,y\", \"p\": 1}, {\"q\": true, \"n\": null}]";
    const tree = try json.parse(a, rows, null);
    var out: std.Io.Writer.Allocating = .init(a);
    try write(&out.writer, tree, .{});
    try testing.expectEqualStrings("n,p,q\n\"x,y\",1,\n,,true\n", out.written());
    const back = try parseWith(a, out.written(), .{ .infer = true }, null);
    try testing.expectEqualStrings("x,y", back.lookup("0.n").?.string);
    try testing.expectEqual(true, back.lookup("1.q").?.bool);
    out.clearRetainingCapacity();
    try write(&out.writer, try json.parse(a, "[[1, \"a\\tb\"]]", null), .{ .separator = "\t" });
    try testing.expectEqualStrings("1\t\"a\tb\"\n", out.written());
    try testing.expectError(error.Unrepresentable, write(&out.writer, .empty_table, .{}));
    const nested = try json.parse(a, "[{\"a\": [1]}]", null);
    try testing.expectError(error.Unrepresentable, write(&out.writer, nested, .{}));
}

test "write: a lone empty field is not a blank line, which would lose the row" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A header with no name, an empty field and rows of text; then rows without a header.
    for ([_][]const u8{ "\"\"\nweb\n", "a\n\"\"\nweb\n" }) |text| {
        for ([_]bool{ true, false }) |header| {
            const value = try parseWith(arena.allocator(), text, .{ .header = header }, null);
            var out: Writer.Allocating = .init(arena.allocator());
            try write(&out.writer, value, .{});
            try testing.expectEqualStrings(text, out.written());
        }
    }
}
