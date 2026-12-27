//! Editing a document in place: a change touches only the bytes it must, so comments,
//! blank lines, key order, and quoting elsewhere in the file survive.
//!
//! ```zig
//! const port: cfg.Value = .{ .int = 9090 };
//! const change: cfg.edit.Edit = .{ .set = .{ .key = "server.port", .value = port } };
//! if (try cfg.edit.apply(arena, .toml, source, change)) |edited| {
//!     // Write `edited`.
//! } else {
//!     // Not possible in place: write the whole tree with `Format.write`, losing comments.
//! }
//! ```
//!
//! Every edit is checked before it is returned: the edited source must parse, and to the
//! tree the change describes, as the format reads it back. When either check fails, or the
//! edit is one the format's editor does not make (YAML is edited in block style only, INI
//! cannot hold tables in arrays, HCL's templates and heredocs stay as they are), `apply`
//! returns null rather than a wrong document.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const Format = @import("format.zig").Format;
const bomLength = @import("format.zig").bomLength;
const path = @import("path.zig");
const toml = @import("toml.zig");
const dotenv = @import("dotenv.zig");
const yaml = @import("yaml.zig");
const zon = @import("zon.zig");
const ini = @import("ini.zig");
const json = @import("json.zig");
const kdl = @import("kdl.zig");
const hcl = @import("hcl.zig");
const csv = @import("csv.zig");
const plist = @import("plist.zig");
const Span = @import("span.zig").Span;

/// One edit of a document.
pub const Edit = union(enum) {
    /// Set the value at `key`, adding it when missing.
    set: struct { key: []const u8, value: Value },
    /// Remove the value or table at the key.
    unset: []const u8,
};

/// Deprecated: use `Edit` (`cfg.Change` is what `cfg.diff` reports).
pub const Change = Edit;

test "Change is Edit" {
    try std.testing.expect(Change == Edit);
}

/// `source` with `given` applied in place, or null when that is not possible: the format
/// has no in-place editor, `source` does not parse, the key cannot be set or is not there
/// to unset, or the edited text would not read back as intended. All memory comes from
/// `arena`.
pub fn apply(
    arena: Allocator,
    format: Format,
    source: []const u8,
    given: Edit,
) Allocator.Error!?[]const u8 {
    // As its variables are read: else `PORT` would be another key than the file's.
    const change: Edit = if (format != .dotenv) given else switch (given) {
        .set => |set| .{ .set = .{
            .key = try dotenv.nestedPath(arena, set.key),
            .value = set.value,
        } },
        .unset => |key| .{ .unset = try dotenv.nestedPath(arena, key) },
    };
    const before = format.parse(arena, source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    var expected = try before.clone(arena);
    switch (change) {
        .set => |set| {
            const read = try asRead(arena, format, set.value);
            expected.put(arena, set.key, read) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPath, error.NotATable, error.IndexOutOfRange => return null,
            };
        },
        .unset => |key| if (!expected.remove(key)) return null,
    }
    // Without the byte order mark, whose line would not start with what is on it.
    const bom = source[0..bomLength(source)];
    const text = edit(arena, format, source[bom.len..], change) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return null,
    };
    const edited = if (bom.len == 0) text else try std.mem.concat(arena, u8, &.{ bom, text });
    const intended = switch (format) {
        // `asRead` did it for the value that is new. The rest of the document may be what
        // its writer refuses, and HCL has none.
        .kdl, .hcl, .csv, .tsv, .plist => expected,
        else => try asStored(arena, format, before, expected) orelse return null,
    };
    const actual = format.parse(arena, edited, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    return if (same(actual, intended)) edited else null;
}

/// `source` with every change of `changes` applied in order, each as `apply` would; null
/// when any of them cannot be made in place.
pub fn applyAll(
    arena: Allocator,
    format: Format,
    source: []const u8,
    changes: []const Edit,
) Allocator.Error!?[]const u8 {
    var text = source;
    for (changes) |change| text = try apply(arena, format, text, change) orelse return null;
    return text;
}

/// `source` with the value or table at `from` under the key `to` instead, null where `apply`
/// would give null, or when there is nothing at `from` or something at `to` already. Within
/// one table the key alone is rewritten, so the entry stays where it is; one that moves to
/// another table takes the comment lines directly above it, and one after it, along. A table
/// emptied by the move goes, if the format leaves it a place to be.
pub fn rename(
    arena: Allocator,
    format: Format,
    source: []const u8,
    from: []const u8,
    to: []const u8,
) Allocator.Error!?[]const u8 {
    const before = format.parse(arena, source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    const old = path.split(arena, from) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return null,
    };
    const new = path.split(arena, to) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return null,
    };
    if (old.len == 0 or new.len == 0) return null;
    var expected = try before.clone(arena);
    const value = expected.lookup(from) orelse return null;
    if (!expected.remove(from) or expected.lookup(to) != null) return null;
    expected.put(arena, to, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath, error.NotATable, error.IndexOutOfRange => return null,
    };
    const goal: Goal = .{ .format = format, .before = before, .expected = expected };

    const bom = source[0..bomLength(source)];
    const body = source[bom.len..];
    if (rekey(arena, format, body, old, new)) |text| {
        if (try goal.reached(arena, text)) return try std.mem.concat(arena, u8, &.{ bom, text });
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    const moved = try moveEntry(arena, format, source, from, to, value, old, new) orelse
        return null;
    return if (try goal.reached(arena, moved)) moved else null;
}

/// What a renamed document must read back as.
const Goal = struct {
    format: Format,
    before: Value,
    expected: Value,

    fn reached(goal: Goal, arena: Allocator, text: []const u8) Allocator.Error!bool {
        var actual = goal.format.parse(arena, text, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return false,
        };
        // Whether the table the key left stays, empty, is up to the format.
        var expected = try goal.expected.clone(arena);
        pruneEmptied(goal.before, &expected);
        pruneEmptied(goal.before, &actual);
        return same(actual, expected);
    }
};

/// Removes from `new` the tables that are empty now and were not in `old`.
pub fn pruneEmptied(old: Value, new: *Value) void {
    if (old != .table or new.* != .table) return;
    var i = new.table.count();
    while (i > 0) {
        i -= 1;
        const was = old.table.get(new.table.keys()[i]) orelse continue;
        if (was != .table or was.table.count() == 0) continue;
        const now = &new.table.values()[i];
        pruneEmptied(was, now);
        if (now.* == .table and now.table.count() == 0) new.table.orderedRemoveAt(i);
    }
}

/// `value` as `format` reads it back after `apply` puts it in a document that read as
/// `before`; null when the format cannot hold it.
pub fn asStored(
    arena: Allocator,
    format: Format,
    before: Value,
    value: Value,
) Allocator.Error!?Value {
    return switch (format) {
        .dotenv => dotenvAsStored(arena, before, value),
        .kdl, .hcl, .csv, .tsv, .plist => try asRead(arena, format, value),
        else => readBack(arena, format, value),
    };
}

/// A variable is written with `_` for what a shell takes in no name, but one that is there
/// under a name such as `LOG-LEVEL` keeps it.
fn dotenvAsStored(arena: Allocator, before: Value, value: Value) Allocator.Error!?Value {
    var keys: std.ArrayList([]const u8) = .empty;
    try before.leafPaths(arena, "", &keys);
    var written = try value.clone(arena);
    var kept: Value = .empty_table;
    for (keys.items) |key| {
        if (std.mem.indexOfScalar(u8, key, '-') == null) continue;
        const leaf = written.lookup(key) orelse continue;
        if (leaf == .table or leaf == .null) continue;
        var alone: Value = .empty_table;
        try alone.table.put(arena, "x", leaf);
        const read = try readBack(arena, .dotenv, alone) orelse return null;
        kept.put(arena, key, read.table.get("x").?) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
        _ = written.remove(key);
    }
    var stored = try readBack(arena, .dotenv, written) orelse return null;
    keys.clearRetainingCapacity();
    try kept.leafPaths(arena, "", &keys);
    for (keys.items) |key| {
        stored.put(arena, key, kept.lookup(key).?) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }
    return stored;
}

/// `Value.eql`, except that NaN equals NaN: an edit elsewhere in a file holding `nan`
/// leaves it as it was.
pub fn same(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .float => |x| x == b.float or (std.math.isNan(x) and std.math.isNan(b.float)),
        .array => |x| x.items.len == b.array.items.len and for (x.items, b.array.items) |l, r| {
            if (!same(l, r)) break false;
        } else true,
        .table => |x| x.count() == b.table.count() and blk: {
            var it = x.iterator();
            while (it.next()) |entry| {
                const other = b.table.get(entry.key_ptr.*) orelse break :blk false;
                if (!same(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
        else => a.eql(b),
    };
}

/// `value` as a format `apply` does not write whole reads it back: CSV has only text, and
/// KDL, HCL, and mostly property lists have no date-times.
fn asRead(arena: Allocator, format: Format, value: Value) Allocator.Error!Value {
    const text_only = format == .csv or format == .tsv;
    switch (format) {
        .kdl, .hcl, .csv, .tsv, .plist => {},
        else => return value,
    }
    switch (value) {
        .datetime => |s| {
            return if (format == .plist and plist.isDate(s)) value else .{ .string = s };
        },
        .string => return value,
        .null => return if (text_only) .{ .string = "" } else value,
        .bool, .int, .float => return if (text_only)
            .{ .string = try std.fmt.allocPrint(arena, "{f}", .{value}) }
        else
            value,
        .array => |a| {
            const items = try arena.alloc(Value, a.items.len);
            for (a.items, items) |item, *out| out.* = try asRead(arena, format, item);
            return .{ .array = .fromOwnedSlice(items) };
        },
        .table => |t| {
            var out: Value = .empty_table;
            var it = t.iterator();
            while (it.next()) |entry| {
                const read = try asRead(arena, format, entry.value_ptr.*);
                try out.table.put(arena, entry.key_ptr.*, read);
            }
            return out;
        },
    }
}

/// `value` as `format` reads it after writing it: dotenv, for one, keeps only strings.
fn readBack(arena: Allocator, format: Format, value: Value) Allocator.Error!?Value {
    var out: std.Io.Writer.Allocating = .init(arena);
    format.write(&out.writer, value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return null,
    };
    return format.parse(arena, out.written(), null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => null,
    };
}

const EditError = error{Unsupported} || Allocator.Error;

fn edit(arena: Allocator, format: Format, source: []const u8, change: Edit) EditError![]const u8 {
    return switch (format) {
        .toml => editToml(arena, source, change),
        .dotenv => editDotenv(arena, source, change),
        .yaml => editYaml(arena, source, change),
        .zon => editZon(arena, source, change),
        .ini => editIni(arena, source, change),
        .json => editJson(arena, source, change, false),
        .jsonc => editJson(arena, source, change, true),
        .kdl => editKdl(arena, source, change),
        .hcl => editHcl(arena, source, change),
        .plist => editPlist(arena, source, change),
        .csv => editCsv(arena, source, change, ","),
        .tsv => editCsv(arena, source, change, "\t"),
    };
}

/// `source` in canonical form, as `Format.write` would write it, but keeping comments:
/// `zig fmt` for ZON; for TOML and dotenv, keys and values written canonically, comments
/// left beside what they annotate, and runs of blank lines collapsed. Null when that is
/// not possible (another format, a comment inside a multi-line value, or a result that
/// would read differently); the caller can rewrite the file, losing its comments.
pub fn reformat(arena: Allocator, format: Format, source: []const u8) Allocator.Error!?[]const u8 {
    const before = format.parse(arena, source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    const formatted = (switch (format) {
        .zon => reformatZon(arena, source),
        .toml => reformatToml(arena, source, before),
        .dotenv => reformatDotenv(arena, source),
        .yaml => reformatYaml(arena, source, before),
        .json, .jsonc, .ini, .kdl, .hcl, .csv, .tsv, .plist => error.Unsupported,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return null,
    };
    const after = format.parse(arena, formatted, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    return if (same(before, after)) formatted else null;
}

/// `source` with its keys sorted, as `Value.sortKeys` sorts a tree, and otherwise in
/// canonical form as `reformat` writes it, keeping comments: TOML only. Tables are sorted
/// by name. Keys are sorted within each run of key/value lines, a blank line or a comment
/// set apart by blank lines ending a run, so a file's grouping survives. A line, or a
/// table, moves with the comment lines directly above it. Null for another format, or
/// where `reformat` would give null.
pub fn sort(arena: Allocator, format: Format, source: []const u8) Allocator.Error!?[]const u8 {
    if (format != .toml) return null;
    var tree = format.parse(arena, source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    // Sorted first, so inline tables are written sorted.
    tree.sortKeys();
    const sorted = sortToml(arena, source, tree) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return null,
    };
    const after = format.parse(arena, sorted, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    return if (same(tree, after)) sorted else null;
}

/// A header or key/value line of canonical TOML, with the comment lines directly above it.
const SortItem = struct {
    start: usize,
    end: usize,
    path: []const []const u8,
    header: bool,

    fn lessThan(_: void, a: SortItem, b: SortItem) bool {
        return pathLessThan(a.path, b.path);
    }
};

/// Orders key paths segment by segment, array indices as numbers, a prefix first.
fn pathLessThan(a: []const []const u8, b: []const []const u8) bool {
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        if (std.mem.eql(u8, x, y)) continue;
        const x_index = std.fmt.parseUnsigned(usize, x, 10) catch null;
        const y_index = std.fmt.parseUnsigned(usize, y, 10) catch null;
        if (x_index != null and y_index != null) return x_index.? < y_index.?;
        return std.mem.lessThan(u8, x, y);
    }
    return a.len < b.len;
}

fn sortToml(arena: Allocator, source: []const u8, tree: Value) EditError![]const u8 {
    const text = try reformatToml(arena, source, tree);
    const all = toml.spans(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const items = try arena.alloc(SortItem, all.len);
    var previous_end: usize = 0;
    for (all, items, 0..) |span, *item, i| {
        var start = span.start;
        // Canonical text: comments start their lines.
        while (start > previous_end) {
            const before = lineStartBefore(text, start);
            if (before < previous_end or text[before] != '#') break;
            // The schema's name stays on top of the file.
            if (i == 0 and std.mem.startsWith(u8, text[before..], "#:schema")) break;
            start = before;
        }
        // Comments that open a run (after a blank line or a header) head the run rather
        // than describe its first key; a table keeps those above its header.
        const follows_entry = i > 0 and start == previous_end and all[i - 1].kind == .entry;
        if (span.kind == .entry and !follows_entry) start = span.start;
        item.* = .{
            .start = start,
            .end = span.end,
            .path = span.path,
            .header = span.kind == .header,
        };
        previous_end = span.end;
    }
    const first_header = for (items, 0..) |item, i| {
        if (item.header) break i;
    } else items.len;
    var out: std.ArrayList(u8) = .empty;
    const root_end = if (first_header < items.len) items[first_header].start else text.len;
    try appendSorted(arena, &out, text, 0, root_end, items[0..first_header]);

    // Each table: its header's index, and the end of its items.
    const Table = struct { header: usize, end: usize };
    var tables: std.ArrayList(Table) = .empty;
    for (items[first_header..], first_header..) |item, i| {
        if (!item.header) continue;
        if (tables.items.len > 0) tables.items[tables.items.len - 1].end = i;
        try tables.append(arena, .{ .header = i, .end = items.len });
    }
    std.mem.sort(Table, tables.items, items, struct {
        fn lessThan(all_items: []const SortItem, a: Table, b: Table) bool {
            return pathLessThan(all_items[a.header].path, all_items[b.header].path);
        }
    }.lessThan);
    for (tables.items) |table| {
        // One blank line between tables, as `reformat` writes them.
        while (std.mem.endsWith(u8, out.items, "\n\n")) out.items.len -= 1;
        if (out.items.len > 0) try out.append(arena, '\n');
        const start = items[table.header].start;
        const end = if (table.end < items.len) items[table.end].start else text.len;
        try appendSorted(arena, &out, text, start, end, items[table.header + 1 .. table.end]);
    }
    while (std.mem.endsWith(u8, out.items, "\n\n")) out.items.len -= 1;
    return out.items;
}

/// Appends `text[start..end]` with each run of `items` (those with nothing between them)
/// sorted by key.
fn appendSorted(
    arena: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    start: usize,
    end: usize,
    items: []const SortItem,
) Allocator.Error!void {
    var at = start;
    var i: usize = 0;
    while (i < items.len) {
        try out.appendSlice(arena, text[at..items[i].start]);
        var j = i + 1;
        while (j < items.len and items[j].start == items[j - 1].end) j += 1;
        const run = try arena.dupe(SortItem, items[i..j]);
        std.mem.sort(SortItem, run, {}, SortItem.lessThan);
        for (run) |item| try out.appendSlice(arena, text[item.start..item.end]);
        at = items[j - 1].end;
        i = j;
    }
    try out.appendSlice(arena, text[at..end]);
}

fn reformatZon(arena: Allocator, source: []const u8) EditError![]const u8 {
    const text = try arena.dupeSentinel(u8, source, 0);
    const tree = try std.zig.Ast.parse(arena, text, .{ .mode = .zon });
    if (tree.errors.len > 0) return error.Unsupported;
    return tree.renderAlloc(arena);
}

fn reformatToml(arena: Allocator, source: []const u8, tree: Value) EditError![]const u8 {
    const all = toml.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var formatter: LineFormatter = .{ .w = w };
    var section: []const []const u8 = &.{};
    var from: usize = 0;
    write: {
        for (all) |span| {
            const is_header = span.kind == .header;
            formatter.gap(source[from..span.start], is_header) catch break :write;
            from = span.end;
            const text = source[span.start..span.end];
            switch (span.kind) {
                .header => {
                    section = span.path;
                    const opening = std.mem.trimStart(u8, text, " \t");
                    const is_array = std.mem.startsWith(u8, opening, "[[");
                    // Before a section, one blank line, unless the file starts with it, or
                    // the comments directly above it are there.
                    if (formatter.written and !formatter.blank and !formatter.attached) {
                        w.writeByte('\n') catch break :write;
                    }
                    w.writeAll(if (is_array) "[[" else "[") catch break :write;
                    var first = true;
                    for (span.path, 0..) |segment, i| {
                        // An array of tables' index is not spelled in its header.
                        if (isIndexAfterArray(source, all, span.path[0 .. i + 1])) continue;
                        if (!first) w.writeByte('.') catch break :write;
                        first = false;
                        toml.writeKey(w, segment) catch return error.Unsupported;
                    }
                    w.writeAll(if (is_array) "]]" else "]") catch break :write;
                    try trailingComment(w, source[span.value_end..span.end]);
                },
                .entry => {
                    const value_text = source[span.value_start..span.value_end];
                    // A comment inside a multi-line value has nowhere to go.
                    const spans_lines = std.mem.indexOfScalar(u8, value_text, '\n') != null;
                    const has_hash = std.mem.indexOfScalar(u8, value_text, '#') != null;
                    if (spans_lines and has_hash) return error.Unsupported;
                    for (span.path[section.len..], 0..) |segment, i| {
                        if (i > 0) w.writeByte('.') catch break :write;
                        toml.writeKey(w, segment) catch return error.Unsupported;
                    }
                    w.writeAll(" = ") catch break :write;
                    const value = lookupSegments(tree, span.path) orelse return error.Unsupported;
                    toml.writeValue(w, value) catch |err| switch (err) {
                        error.WriteFailed => break :write,
                        error.Unrepresentable => return error.Unsupported,
                    };
                    try trailingComment(w, source[span.value_end..span.end]);
                },
            }
            formatter.written = true;
            formatter.blank = false;
        }
        formatter.gap(source[from..], false) catch break :write;
        return out.written();
    }
    return error.OutOfMemory;
}

/// Whether the last segment of `prefix` is the index TOML's parser added after an array of
/// tables, rather than a key: a header `[[a]]` has the path `a.0`.
fn isIndexAfterArray(source: []const u8, all: []const toml.Span, prefix: []const []const u8) bool {
    const last = prefix[prefix.len - 1];
    _ = std.fmt.parseUnsigned(usize, last, 10) catch return false;
    for (all) |span| {
        if (span.kind != .header or span.path.len < prefix.len) continue;
        if (!segmentsEql(span.path[0..prefix.len], prefix)) continue;
        const text = std.mem.trimStart(u8, source[span.start..span.end], " \t");
        if (std.mem.startsWith(u8, text, "[[")) return true;
    }
    return false;
}

fn lookupSegments(tree: Value, segments: []const []const u8) ?Value {
    var current = tree;
    for (segments) |segment| {
        current = switch (current) {
            .table => |t| t.get(segment) orelse return null,
            .array => |a| a.items[std.fmt.parseUnsigned(usize, segment, 10) catch return null],
            else => return null,
        };
    }
    return current;
}

/// Writes the `# comment` in `rest` (what follows a value on its line), then the line break.
fn trailingComment(w: *std.Io.Writer, rest: []const u8) EditError!void {
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| {
        const comment = std.mem.trimEnd(u8, rest[hash..], " \t\r\n");
        w.print(" {s}", .{comment}) catch return error.OutOfMemory;
    }
    w.writeByte('\n') catch return error.OutOfMemory;
}

/// Writes what lies between entries: comment lines without their indentation, and at most
/// one blank line in a row, none at the start.
const LineFormatter = struct {
    w: *std.Io.Writer,
    /// Something was written.
    written: bool = false,
    /// The last line written is blank.
    blank: bool = false,
    /// The last lines written are comments directly above a header, which keeps them.
    attached: bool = false,

    /// Writes `text`; `before_header` when a header follows it, so that the comment lines
    /// directly above the header stay so, set apart from what is before them instead.
    fn gap(f: *LineFormatter, text: []const u8, before_header: bool) std.Io.Writer.Error!void {
        const attached_at = if (before_header) attachedComments(text) else null;
        f.attached = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var pending_blank = false;
        var at: usize = 0;
        while (lines.next()) |raw| : (at += raw.len + 1) {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) {
                // The text after the last line break is not a line of its own.
                if (lines.peek() != null) pending_blank = true;
                continue;
            }
            if (attached_at == at) {
                pending_blank = true;
                f.attached = true;
            }
            if (pending_blank and f.written and !f.blank) {
                try f.w.writeByte('\n');
                f.blank = true;
            }
            pending_blank = false;
            try f.w.print("{s}\n", .{line});
            f.written = true;
            f.blank = false;
        }
        if (pending_blank and f.written and !f.blank) {
            try f.w.writeByte('\n');
            f.blank = true;
        }
    }

    /// Where the comment lines at the end of `text`, with no blank line after them, start.
    fn attachedComments(text: []const u8) ?usize {
        var start: ?usize = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var at: usize = 0;
        while (lines.next()) |raw| : (at += raw.len + 1) {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) {
                if (lines.peek() != null) start = null;
            } else if (start == null) {
                start = at;
            }
        }
        return start;
    }
};

fn reformatDotenv(arena: Allocator, source: []const u8) EditError![]const u8 {
    const all = dotenv.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var formatter: LineFormatter = .{ .w = w };
    var from: usize = 0;
    write: {
        for (all) |span| {
            formatter.gap(source[from..span.start], false) catch break :write;
            from = span.end;
            const line = std.mem.trimStart(u8, source[span.start..span.value_start], " \t");
            const exported = std.mem.startsWith(u8, line, "export ");
            const after_export = line[if (exported) "export ".len else 0..];
            const name_text = std.mem.trimStart(u8, after_export, " \t");
            const eq = std.mem.indexOfScalar(u8, name_text, '=') orelse return error.Unsupported;
            const name = std.mem.trimEnd(u8, name_text[0..eq], " \t");
            // Values keep their text: re-quoting could change what `${VAR}` expands.
            const value_text = std.mem.trimEnd(u8, source[span.value_start..span.value_end], " \t");
            if (std.mem.indexOfScalar(u8, value_text, '\n') != null) return error.Unsupported;
            const prefix = if (exported) "export " else "";
            w.print("{s}{s}={s}", .{ prefix, name, value_text }) catch break :write;
            try trailingComment(w, source[span.value_end..span.end]);
            formatter.written = true;
            formatter.blank = false;
        }
        formatter.gap(source[from..], false) catch break :write;
        return out.written();
    }
    return error.OutOfMemory;
}

/// A line of comments and blank lines that goes before a YAML entry, or at the end.
const YamlNote = union(enum) { blank, comment: []const u8 };

/// What a YAML entry carries besides its key and value.
const YamlComments = struct {
    before: []const YamlNote = &.{},
    trailing: ?[]const u8 = null,
};

/// YAML as `yaml.write` writes it, with each comment put back beside what it was beside:
/// the comment lines before an entry or a sequence item, and a comment after one on its
/// line. Entries are matched by their key path; sequence items holding one scalar, in
/// order. Documents with lines of any other kind (a flow collection over several lines, a
/// block scalar as a sequence item) are declined.
fn reformatYaml(arena: Allocator, source: []const u8, tree: Value) EditError![]const u8 {
    const all = try yamlSpansInOrder(arena, source) orelse return error.Unsupported;
    if (all.len == 0) return error.Unsupported;
    // Each entry's comments, by its path joined with NUL; each scalar item's, in order.
    var comments: std.StringHashMapUnmanaged(YamlComments) = .empty;
    var items: std.ArrayList(YamlComments) = .empty;
    var notes: std.ArrayList(YamlNote) = .empty;
    var marker = false;
    var next_span: usize = 0;
    // The end of a block scalar whose lines are being passed over.
    var content_end: usize = 0;
    var start: usize = 0;
    while (start < source.len) {
        const newline = std.mem.indexOfScalarPos(u8, source, start, '\n');
        const end = newline orelse source.len;
        const raw = std.mem.trimEnd(u8, source[start..end], "\r");
        const line = std.mem.trim(u8, raw, " \t");
        defer start = if (newline) |n| n + 1 else source.len;
        if (start < content_end) continue;
        if (next_span < all.len and all[next_span].start == start) {
            const span = all[next_span];
            next_span += 1;
            const after = if (span.value_end > 0) span.value_end else afterColon(raw) orelse
                return error.Unsupported;
            const absolute = if (span.value_end > 0) after else start + after;
            var rest = std.mem.trim(u8, source[absolute..@max(absolute, start + raw.len)], " \t");
            if (rest.len > 0 and (rest[0] == '|' or rest[0] == '>')) {
                // A block scalar: its lines are the value; a comment may follow its header.
                const header_end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
                rest = std.mem.trim(u8, rest[header_end..], " \t");
                content_end = span.end;
            }
            if (rest.len > 0 and rest[0] != '#') return error.Unsupported;
            try comments.put(arena, try std.mem.join(arena, "\x00", span.path), .{
                .before = try notes.toOwnedSlice(arena),
                .trailing = if (rest.len > 0) rest else null,
            });
            continue;
        }
        if (line.len == 0) {
            try notes.append(arena, .blank);
        } else if (line[0] == '#') {
            try notes.append(arena, .{ .comment = line });
        } else if (std.mem.eql(u8, line, "---") and next_span == 0 and !marker) {
            // The document marker at the top stays there, after the comments before it.
            if (notes.items.len > 0) return error.Unsupported;
            marker = true;
        } else if (isItem(line)) {
            try items.append(arena, .{
                .before = try notes.toOwnedSlice(arena),
                .trailing = itemComment(line) orelse return error.Unsupported,
            });
        } else return error.Unsupported;
    }
    // Two entries on one line, as in `- - a: 1`, are not reformatted.
    if (next_span != all.len) return error.Unsupported;
    var canonical: std.Io.Writer.Allocating = .init(arena);
    yaml.write(&canonical.writer, tree, .{}) catch return error.OutOfMemory;
    const text = canonical.written();
    const written = try yamlSpansInOrder(arena, text) orelse return error.Unsupported;
    if (written.len != all.len) return error.Unsupported;

    // Items are matched up only when they have comments to keep: a flow sequence in the
    // source becomes items in the output, with nothing to match.
    var match_items = false;
    for (items.items) |item| {
        if (item.trailing != null) match_items = true;
        for (item.before) |note| match_items = match_items or note == .comment;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var span_index: usize = 0;
    var item_index: usize = 0;
    write: {
        if (marker) w.writeAll("---\n") catch break :write;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var at: usize = 0;
        while (lines.next()) |line| : (at += line.len + 1) {
            if (line.len == 0 and lines.peek() == null) break;
            const found: ?YamlComments = if (span_index < written.len and
                written[span_index].start == at)
            found: {
                const span = written[span_index];
                span_index += 1;
                const key = try std.mem.join(arena, "\x00", span.path);
                break :found comments.get(key) orelse return error.Unsupported;
            } else if (match_items and isItem(std.mem.trimStart(u8, line, " "))) found: {
                if (item_index == items.items.len) return error.Unsupported;
                item_index += 1;
                break :found items.items[item_index - 1];
            } else null;
            if (found) |extra| {
                const indent = line[0 .. std.mem.indexOfNone(u8, line, " ") orelse 0];
                const first = out.written().len == @as(usize, if (marker) 4 else 0);
                writeYamlNotes(w, extra.before, indent, first) catch break :write;
                w.writeAll(line) catch break :write;
                if (extra.trailing) |comment| w.print(" {s}", .{comment}) catch break :write;
            } else w.writeAll(line) catch break :write;
            w.writeByte('\n') catch break :write;
        }
        // Items written differently (a flow sequence became items) cannot be matched up.
        if (match_items and item_index != items.items.len) return error.Unsupported;
        writeYamlNotes(w, notes.items, "", false) catch break :write;
        // Notes end with the line break of the last one; blank lines at the end are dropped.
        var result = out.written();
        while (std.mem.endsWith(u8, result, "\n\n")) result = result[0 .. result.len - 1];
        return result;
    }
    return error.OutOfMemory;
}

/// Whether `line`, without its indentation, is a sequence item that is not an entry.
fn isItem(line: []const u8) bool {
    return line.len > 0 and line[0] == '-' and (line.len == 1 or line[1] == ' ');
}

/// The comment after a sequence item holding one scalar (perhaps in a sequence in a
/// sequence: `- - a`): null when there is none, and when the item holds something else.
fn itemComment(line: []const u8) ??[]const u8 {
    var item = std.mem.trim(u8, line[1..], " \t");
    while (std.mem.startsWith(u8, item, "- ")) item = std.mem.trim(u8, item[1..], " \t");
    if (item.len == 0) return null;
    var value_end: usize = 0;
    switch (item[0]) {
        '"', '\'' => value_end = quotedEnd(item, 0) orelse return null,
        '[', '{' => {
            // Only an empty collection fits on the item's line as `yaml.write` writes it.
            if (item.len < 2 or item[1] != (if (item[0] == '[') @as(u8, ']') else '}')) {
                return null;
            }
            value_end = 2;
        },
        '|', '>', '&', '*', '!', '#', '%', '@', '`' => return null,
        // Indicators only before a blank: `-4` is a number.
        '-', '?', ':' => {
            if (item.len == 1 or item[1] == ' ') return null;
            value_end = plainEnd(item);
        },
        else => value_end = plainEnd(item),
    }
    const value = std.mem.trimEnd(u8, item[0..value_end], " \t");
    if (std.mem.indexOf(u8, value, ": ") != null or std.mem.endsWith(u8, value, ":")) {
        return null;
    }
    const rest = std.mem.trim(u8, item[value_end..], " \t");
    if (rest.len == 0) return @as(?[]const u8, null);
    if (rest[0] != '#') return null;
    return @as(?[]const u8, rest);
}

/// Where a plain scalar in `text` ends: before a ` #` comment, or at the end.
fn plainEnd(text: []const u8) usize {
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '#' and (text[i - 1] == ' ' or text[i - 1] == '\t')) return i;
    }
    return text.len;
}

/// Just past the quoted scalar that starts at `text[i]`: `\` escapes in double quotes,
/// `''` in single ones. Null when it does not close on this line.
fn quotedEnd(text: []const u8, start: usize) ?usize {
    const quote = text[start];
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (quote == '"' and text[i] == '\\') {
            i += 1;
        } else if (text[i] == quote) {
            if (quote == '\'' and i + 1 < text.len and text[i + 1] == '\'') {
                i += 1;
            } else return i + 1;
        }
    }
    return null;
}

/// `yaml.spans` in the order the entries' lines come (an entry with a block value is listed
/// after the entries in it); null when `source` does not parse.
fn yamlSpansInOrder(arena: Allocator, source: []const u8) Allocator.Error!?[]yaml.Span {
    const all = yaml.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    const sorted = try arena.dupe(yaml.Span, all);
    std.mem.sort(yaml.Span, sorted, {}, struct {
        fn lessThan(_: void, a: yaml.Span, b: yaml.Span) bool {
            return a.start < b.start;
        }
    }.lessThan);
    return sorted;
}

/// Writes comment lines at `indent`, keeping one blank line where there were any, none at
/// the start of the document.
fn writeYamlNotes(
    w: *std.Io.Writer,
    notes: []const YamlNote,
    indent: []const u8,
    at_start: bool,
) std.Io.Writer.Error!void {
    var blank = false;
    var written = !at_start;
    for (notes) |note| switch (note) {
        .blank => blank = true,
        .comment => |comment| {
            if (blank and written) try w.writeByte('\n');
            try w.print("{s}{s}\n", .{ indent, comment });
            blank = false;
            written = true;
        },
    };
    if (blank and written) try w.writeByte('\n');
}

/// Where the value starts on a key's line `raw` whose value is a block below it: just past
/// the `:` that ends the key. Null when there is none.
fn afterColon(raw: []const u8) ?usize {
    var i = std.mem.indexOfNone(u8, raw, " \t") orelse return null;
    if (raw[i] == '-' and i + 1 < raw.len and raw[i + 1] == ' ') {
        i = std.mem.indexOfNonePos(u8, raw, i + 1, " \t") orelse return null;
    }
    if (raw[i] == '"' or raw[i] == '\'') i = quotedEnd(raw, i) orelse return null;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == ':' and (i + 1 == raw.len or raw[i + 1] == ' ' or raw[i + 1] == '\t')) {
            return i + 1;
        }
        // Only at the start or after a space does `#` start a comment: `c#ounts` is a key.
        if (raw[i] == '#' and (i == 0 or raw[i - 1] == ' ' or raw[i - 1] == '\t')) return null;
    }
    return null;
}

// -- TOML ------------------------------------------------------------------------------

/// A section: the root or a `[header]`, and where a new key/value line for it goes.
const Section = struct {
    path: []const []const u8,
    /// After the section's last key/value line, or after its header when it has none.
    insert_at: usize,
};

fn editToml(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = toml.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key_text = switch (change) {
        .set => |set| set.key,
        .unset => |key| key,
    };
    const key = path.split(arena, key_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.Unsupported,
    };
    switch (change) {
        .set => |set| {
            var value: std.Io.Writer.Allocating = .init(arena);
            toml.writeValue(&value.writer, set.value) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                error.Unrepresentable => return error.Unsupported,
            };
            for (all) |span| {
                if (span.kind != .entry or !segmentsEql(span.path, key)) continue;
                const old = source[span.value_start..span.value_end];
                const text = try keepSingleQuotes(arena, old, set.value, .toml) orelse
                    value.written();
                return splice(arena, source, span.value_start, span.value_end, text);
            }
            return insertToml(arena, source, all, key, value.written());
        },
        .unset => return removeToml(arena, source, all, key, &.{"#"}),
    }
}

/// Adds `key = value` to the deepest section that holds a prefix of `key`. A nested key
/// nothing in the document starts yet gets a section of its own at the end: `[fetch]`
/// then `concurrency = 8`, rather than `fetch.concurrency = 8` among the top-level keys.
fn insertToml(
    arena: Allocator,
    source: []const u8,
    all: []const toml.Span,
    key: []const []const u8,
    value: []const u8,
) EditError![]const u8 {
    const sections = try sectionsOf(arena, source, all);
    var best = sections[0]; // The root, whose path is a prefix of every key.
    for (sections[1..]) |section| {
        if (section.path.len >= key.len or section.path.len <= best.path.len) continue;
        if (segmentsEql(section.path, key[0..section.path.len])) best = section;
    }
    const table = key[0 .. key.len - 1];
    const fresh = best.path.len == 0 and table.len > 0 and for (all) |span| {
        if (span.path.len >= 1 and std.mem.eql(u8, span.path[0], table[0])) break false;
    } else true;
    if (fresh) return appendTomlSection(arena, source, table, key[key.len - 1], value);
    var line: std.Io.Writer.Allocating = .init(arena);
    const w = &line.writer;
    const at = best.insert_at;
    const nl = lineBreak(source);
    write: {
        if (at > 0 and source[at - 1] != '\n') w.writeAll(nl) catch break :write;
        for (key[best.path.len..], 0..) |segment, i| {
            if (i > 0) w.writeByte('.') catch break :write;
            toml.writeKey(w, segment) catch |err| switch (err) {
                error.WriteFailed => break :write,
                error.Unrepresentable => return error.Unsupported,
            };
        }
        w.print(" = {s}{s}", .{ value, nl }) catch break :write;
        // A key added to the root just before the first header (or the comment above it):
        // keep a blank line.
        const before_header = best.path.len == 0 and at < source.len and
            (source[at] == '[' or source[at] == '#');
        if (before_header) w.writeAll(nl) catch break :write;
        return splice(arena, source, at, at, line.written());
    }
    return error.OutOfMemory;
}

/// `source` with `[table]` and `name = value` added at its end, after a blank line.
fn appendTomlSection(
    arena: Allocator,
    source: []const u8,
    table: []const []const u8,
    name: []const u8,
    value: []const u8,
) EditError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const nl = lineBreak(source);
    write: {
        const body = std.mem.trimEnd(u8, source, " \t\r\n");
        w.writeAll(body) catch break :write;
        if (body.len > 0) w.print("{s}{s}", .{ nl, nl }) catch break :write;
        w.writeByte('[') catch break :write;
        for (table, 0..) |segment, i| {
            if (i > 0) w.writeByte('.') catch break :write;
            toml.writeKey(w, segment) catch |err| switch (err) {
                error.WriteFailed => break :write,
                error.Unrepresentable => return error.Unsupported,
            };
        }
        w.print("]{s}", .{nl}) catch break :write;
        toml.writeKey(w, name) catch |err| switch (err) {
            error.WriteFailed => break :write,
            error.Unrepresentable => return error.Unsupported,
        };
        w.print(" = {s}{s}", .{ value, nl }) catch break :write;
        return out.written();
    }
    return error.OutOfMemory;
}

/// The root section first, then each header in order. `all` is TOML's or INI's spans.
fn sectionsOf(arena: Allocator, source: []const u8, all: anytype) Allocator.Error![]Section {
    var sections: std.ArrayList(Section) = .empty;
    // Without key/value lines, the root's new keys go before the first header.
    const first_header = for (all) |span| {
        if (span.kind == .header) break span.start;
    } else source.len;
    try sections.append(arena, .{ .path = &.{}, .insert_at = first_header });
    var root_has_entries = false;
    for (all) |span| switch (span.kind) {
        .header => try sections.append(arena, .{ .path = span.path, .insert_at = span.end }),
        .entry => {
            const current = &sections.items[sections.items.len - 1];
            current.insert_at = span.end;
            if (sections.items.len == 1) root_has_entries = true;
        },
    };
    if (!root_has_entries) {
        // Before the comment lines directly above the first header, which describe it.
        var at = first_header;
        while (at > 0 and first_header < source.len) {
            const previous = lineStartBefore(source, at);
            const text = std.mem.trim(u8, source[previous..at], " \t\r\n");
            if (text.len == 0 or (text[0] != '#' and text[0] != ';')) break;
            at = previous;
        }
        sections.items[0].insert_at = at;
    }
    return sections.items;
}

/// Removes every line under `key`: its key/value lines and its sections, in TOML or INI,
/// with the comments directly above them (see `tidyRemoval`). A section's trailing
/// comments and blank lines stay; they usually introduce what follows.
fn removeToml(
    arena: Allocator,
    source: []const u8,
    all: anytype,
    key: []const []const u8,
    markers: []const []const u8,
) EditError![]const u8 {
    var ranges: std.ArrayList([2]usize) = .empty;
    var section_end: ?*[2]usize = null;
    for (all) |span| {
        const under = span.path.len >= key.len and segmentsEql(span.path[0..key.len], key);
        switch (span.kind) {
            .header => {
                section_end = null;
                if (!under) continue;
                try ranges.append(arena, .{ span.start, span.end });
                section_end = &ranges.items[ranges.items.len - 1];
            },
            .entry => if (section_end) |range| {
                range[1] = span.end;
            } else if (under) {
                try ranges.append(arena, .{ span.start, span.end });
            },
        }
    }
    if (ranges.items.len == 0) return error.Unsupported;
    return cut(arena, source, try tidyRemoval(arena, source, ranges.items, markers, false));
}

// -- JSON ------------------------------------------------------------------------------

fn editJson(
    arena: Allocator,
    source: []const u8,
    change: Edit,
    comments: bool,
) EditError![]const u8 {
    const all = json.spans(arena, source, comments) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key_text = switch (change) {
        .set => |set| set.key,
        .unset => |key| key,
    };
    const key = path.split(arena, key_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.Unsupported,
    };
    switch (change) {
        .set => |set| {
            var value: std.Io.Writer.Allocating = .init(arena);
            json.writeInline(&value.writer, set.value) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                error.Unrepresentable => return error.Unsupported,
            };
            // A repeated key keeps its last value.
            var i = all.len;
            while (i > 0) {
                i -= 1;
                const span = all[i];
                if (span.kind != .field or !segmentsEql(span.path, key)) continue;
                return splice(arena, source, span.value_start, span.value_end, value.written());
            }
            return insertJson(arena, source, all, key, set.value, comments);
        },
        .unset => return removeJson(arena, source, all, key, comments),
    }
}

/// The fields directly inside `object`, in order.
fn fieldsOf(
    arena: Allocator,
    all: []const json.Span,
    object: json.Span,
) Allocator.Error![]const json.Span {
    var fields: std.ArrayList(json.Span) = .empty;
    for (all) |span| {
        if (span.kind == .field and span.path.len == object.path.len + 1 and
            span.start > object.start and span.end <= object.end)
        {
            try fields.append(arena, span);
        }
    }
    return fields.items;
}

/// Adds `"key": value` to the deepest object holding a prefix of `key`, keeping its style:
/// a field per line, or all on one.
fn insertJson(
    arena: Allocator,
    source: []const u8,
    all: []const json.Span,
    key: []const []const u8,
    value: Value,
    comments: bool,
) EditError![]const u8 {
    var best: ?json.Span = null;
    for (all) |span| {
        if (span.kind != .object or span.path.len >= key.len) continue;
        if (!segmentsEql(span.path, key[0..span.path.len])) continue;
        if (best == null or span.path.len > best.?.path.len) best = span;
    }
    const object = best orelse return error.Unsupported;
    // The rest of `key` below the object, as nested tables.
    var nested = value;
    var i = key.len;
    while (i > object.path.len + 1) {
        i -= 1;
        var table: Value = .empty_table;
        try table.table.put(arena, key[i], nested);
        nested = table;
    }
    var field: std.Io.Writer.Allocating = .init(arena);
    write: {
        json.writeString(&field.writer, key[object.path.len]) catch break :write;
        field.writer.writeAll(": ") catch break :write;
        json.writeInline(&field.writer, nested) catch |err| switch (err) {
            error.WriteFailed => break :write,
            error.Unrepresentable => return error.Unsupported,
        };
    }
    const text = field.written();
    const siblings = try fieldsOf(arena, all, object);
    if (siblings.len == 0) {
        // `{}` becomes `{"key": value}`.
        const inside = try std.fmt.allocPrint(arena, "{{{s}}}", .{text});
        return splice(arena, source, object.start, object.end + 1, inside);
    }
    const last = siblings[siblings.len - 1];
    const has_comma = last.end > last.value_end;
    if (!object.multiline) {
        if (has_comma) {
            const insertion = try std.fmt.allocPrint(arena, " {s},", .{text});
            return splice(arena, source, last.end, last.end, insertion);
        }
        const insertion = try std.fmt.allocPrint(arena, ", {s}", .{text});
        return splice(arena, source, last.value_end, last.value_end, insertion);
    }
    // A line of its own after the last field's line, indented like it; the last field gains
    // a comma when it has none.
    const line_start = (std.mem.lastIndexOfScalar(u8, source[0..last.start], '\n') orelse
        return error.Unsupported) + 1;
    const indent_end = std.mem.indexOfNonePos(u8, source, line_start, " \t") orelse line_start;
    const indent = source[line_start..indent_end];
    const line_end = std.mem.indexOfScalarPos(u8, source, last.end, '\n') orelse
        return error.Unsupported;
    const rest = std.mem.trim(u8, source[last.end..line_end], " \t\r");
    const comment = comments and (std.mem.startsWith(u8, rest, "//") or
        (std.mem.startsWith(u8, rest, "/*") and std.mem.endsWith(u8, rest, "*/")));
    if (rest.len > 0 and !comment) return error.Unsupported;
    const line = try std.fmt.allocPrint(arena, "\n{s}{s}{s}", .{
        indent, text, if (has_comma) "," else "",
    });
    const with_line = try splice(arena, source, line_end, line_end, line);
    if (has_comma) return with_line;
    return splice(arena, with_line, last.value_end, last.value_end, ",");
}

/// Removes every field at `key`, with its line when it has one to itself, and a `//`
/// comment after it. The field before a removed last field loses its comma, which JSON
/// would not accept before `}`.
fn removeJson(
    arena: Allocator,
    source: []const u8,
    all: []const json.Span,
    key: []const []const u8,
    comments: bool,
) EditError![]const u8 {
    var ranges: std.ArrayList([2]usize) = .empty;
    for (all) |found| {
        if (found.kind != .field or !segmentsEql(found.path, key)) continue;
        const has_comma = found.end > found.value_end;
        var span = found;
        if (comments) {
            const line_end = std.mem.indexOfScalarPos(u8, source, span.end, '\n') orelse source.len;
            const rest = std.mem.trimStart(u8, source[span.end..line_end], " \t");
            if (std.mem.startsWith(u8, rest, "//")) span.end = line_end;
        }
        if (has_comma) {
            try ranges.append(arena, wholeLines(source, span.start, span.end));
            continue;
        }
        // The last field: find the one before it in the same object.
        var before: ?json.Span = null;
        for (all) |other| {
            if (other.kind != .field or other.start >= span.start) continue;
            if (other.path.len != key.len) continue;
            if (!segmentsEql(other.path[0 .. key.len - 1], key[0 .. key.len - 1])) continue;
            if (std.mem.indexOfScalar(u8, source[other.end..span.start], '}') != null) continue;
            before = other;
        }
        if (before) |previous| {
            const between = source[previous.end..span.start];
            const same_line = std.mem.indexOfScalar(u8, between, '\n') == null;
            if (same_line) {
                try ranges.append(arena, .{ previous.value_end, span.end });
                continue;
            }
            try ranges.append(arena, .{ previous.value_end, previous.end });
        }
        try ranges.append(arena, wholeLines(source, span.start, span.end));
    }
    if (ranges.items.len == 0) return error.Unsupported;
    // Removing duplicate keys can make ranges touch or overlap.
    std.mem.sort([2]usize, ranges.items, {}, struct {
        fn lessThan(_: void, a: [2]usize, b: [2]usize) bool {
            return a[0] < b[0];
        }
    }.lessThan);
    var merged: std.ArrayList([2]usize) = .empty;
    for (ranges.items) |range| {
        if (merged.items.len > 0 and range[0] <= merged.items[merged.items.len - 1][1]) {
            const last = &merged.items[merged.items.len - 1];
            last[1] = @max(last[1], range[1]);
        } else try merged.append(arena, range);
    }
    const markers: []const []const u8 = if (comments) &.{"//"} else &.{};
    return cut(arena, source, try tidyRemoval(arena, source, merged.items, markers, false));
}

// -- INI -------------------------------------------------------------------------------

fn editIni(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = ini.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key_text = switch (change) {
        .set => |set| set.key,
        .unset => |key| key,
    };
    const key = path.split(arena, key_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.Unsupported,
    };
    const set = switch (change) {
        .set => |set| set,
        .unset => return removeToml(arena, source, all, key, &.{ ";", "#" }),
    };
    var value: std.Io.Writer.Allocating = .init(arena);
    ini.writeScalar(&value.writer, set.value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unsupported,
    };
    // A repeated key keeps its last value.
    var i = all.len;
    while (i > 0) {
        i -= 1;
        const span = all[i];
        if (span.kind != .entry or !segmentsEql(span.path, key)) continue;
        return splice(arena, source, span.value_start, span.value_end, value.written());
    }
    // A new key: INI has no dotted keys, so it goes into its own section, made if missing.
    const name = key[key.len - 1];
    if (!ini.isPlainKey(name)) return error.Unsupported;
    const section = key[0 .. key.len - 1];
    const sections = try sectionsOf(arena, source, all);
    var line: std.Io.Writer.Allocating = .init(arena);
    const w = &line.writer;
    var at = source.len;
    const nl = lineBreak(source);
    write: {
        for (sections) |candidate| {
            if (!segmentsEql(candidate.path, section)) continue;
            at = candidate.insert_at;
            if (at > 0 and source[at - 1] != '\n') w.writeAll(nl) catch break :write;
            w.print("{s} = {s}{s}", .{ name, value.written(), nl }) catch break :write;
            // A key added to the root just before the first header (or the comment above
            // it): keep a blank line.
            const before_header = section.len == 0 and at < source.len and
                (source[at] == '[' or source[at] == '#' or source[at] == ';');
            if (before_header) w.writeAll(nl) catch break :write;
            return splice(arena, source, at, at, line.written());
        }
        if (source.len > 0 and source[source.len - 1] != '\n') w.writeAll(nl) catch break :write;
        if (source.len > 0) w.writeAll(nl) catch break :write;
        w.writeByte('[') catch break :write;
        for (section, 0..) |segment, n| {
            if (n > 0) w.writeByte('.') catch break :write;
            path.writeSegment(w, segment) catch break :write;
        }
        w.print("]{s}{s} = {s}{s}", .{ nl, name, value.written(), nl }) catch break :write;
        return splice(arena, source, at, at, line.written());
    }
    return error.OutOfMemory;
}

// -- YAML ------------------------------------------------------------------------------

fn editYaml(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = yaml.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key_text = switch (change) {
        .set => |set| set.key,
        .unset => |key| key,
    };
    const key = path.split(arena, key_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.Unsupported,
    };
    switch (change) {
        .set => |set| {
            var value: std.Io.Writer.Allocating = .init(arena);
            // YAML can write any value.
            yaml.writeValue(&value.writer, set.value) catch return error.OutOfMemory;
            for (all) |span| {
                if (!segmentsEql(span.path, key)) continue;
                // A block value (a nested mapping, a list, `|` text) is not one span.
                if (span.value_end == 0) return error.Unsupported;
                const old = source[span.value_start..span.value_end];
                const text = try keepSingleQuotes(arena, old, set.value, .yaml) orelse
                    value.written();
                return splice(arena, source, span.value_start, span.value_end, text);
            }
            return insertYaml(arena, source, all, key, value.written());
        },
        .unset => {
            for (all) |span| {
                if (!segmentsEql(span.path, key)) continue;
                const range = [_][2]usize{.{ span.start, span.end }};
                return cut(arena, source, try tidyRemoval(arena, source, &range, &.{"#"}, true));
            }
            return error.Unsupported;
        },
    }
}

/// Adds `key: value` under the deepest mapping holding a prefix of `key`, after its last
/// entry, nesting the rest of `key` two spaces at a time.
fn insertYaml(
    arena: Allocator,
    source: []const u8,
    all: []const yaml.Span,
    key: []const []const u8,
    value: []const u8,
) EditError![]const u8 {
    // The mapping at `parent` is the one whose entries' paths are `parent` and one key.
    var parent_len: ?usize = null;
    var indent: usize = 0;
    var at: usize = source.len;
    for (all) |span| {
        const depth = span.path.len - 1;
        if (depth >= key.len or !segmentsEql(span.path[0..depth], key[0..depth])) continue;
        if (parent_len == null or depth > parent_len.?) {
            parent_len = depth;
            indent = span.indent;
            at = span.end;
        } else if (depth == parent_len.?) {
            at = @max(at, span.end);
        }
    }
    const base = parent_len orelse blk: {
        // No entry at all: only an empty document can take a mapping at the root.
        if (std.mem.trim(u8, source, " \t\r\n").len > 0) return error.Unsupported;
        at = source.len;
        break :blk 0;
    };
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    const nl = lineBreak(source);
    write: {
        if (at > 0 and source[at - 1] != '\n') w.writeAll(nl) catch break :write;
        for (key[base..], 0..) |segment, i| {
            w.splatByteAll(' ', indent + 2 * i) catch break :write;
            yaml.writeString(w, segment) catch break :write;
            if (i + 1 < key.len - base) {
                w.print(":{s}", .{nl}) catch break :write;
            } else {
                w.print(": {s}{s}", .{ value, nl }) catch break :write;
            }
        }
        return splice(arena, source, at, at, text.written());
    }
    return error.OutOfMemory;
}

// -- ZON -------------------------------------------------------------------------------

fn editZon(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = zon.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key_text = switch (change) {
        .set => |set| set.key,
        .unset => |key| key,
    };
    const key = path.split(arena, key_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.Unsupported,
    };
    switch (change) {
        .set => |set| {
            for (all) |span| {
                if (span.kind != .field or !segmentsEql(span.path, key)) continue;
                var value: std.Io.Writer.Allocating = .init(arena);
                zon.writeInline(&value.writer, set.value) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                    error.Unrepresentable => return error.Unsupported,
                };
                return splice(arena, source, span.value_start, span.value_end, value.written());
            }
            return insertZon(arena, source, all, key, set.value);
        },
        .unset => {
            for (all) |span| {
                if (span.kind != .field or !segmentsEql(span.path, key)) continue;
                const range = [_][2]usize{wholeLines(source, span.start, span.end)};
                return cut(arena, source, try tidyRemoval(arena, source, &range, &.{"//"}, false));
            }
            return error.Unsupported;
        },
    }
}

/// Adds `.key = value` to the deepest struct literal holding a prefix of `key`, keeping
/// its style: a field per line, or all on one.
fn insertZon(
    arena: Allocator,
    source: []const u8,
    all: []const zon.Span,
    key: []const []const u8,
    value: Value,
) EditError![]const u8 {
    var best: ?zon.Span = null;
    for (all) |span| {
        if (span.kind != .container or span.path.len >= key.len) continue;
        if (!segmentsEql(span.path, key[0..span.path.len])) continue;
        if (best == null or span.path.len > best.?.path.len) best = span;
    }
    const container = best orelse return error.Unsupported;
    // The rest of `key` below the container, as nested tables.
    var nested = value;
    var i = key.len;
    while (i > container.path.len + 1) {
        i -= 1;
        var table: Value = .empty_table;
        try table.table.put(arena, key[i], nested);
        nested = table;
    }
    var field: std.Io.Writer.Allocating = .init(arena);
    zon.writeFieldName(&field.writer, key[container.path.len]) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unsupported,
    };
    field.writer.writeAll(" = ") catch return error.OutOfMemory;
    zon.writeInline(&field.writer, nested) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unsupported,
    };
    const text = field.written();
    if (container.fields == 0) {
        // `.{}` becomes `.{ .key = value }`.
        const inside = try std.fmt.allocPrint(arena, "{{ {s} }}", .{text});
        return splice(arena, source, container.start, container.end + 1, inside);
    }
    // After the container's last field, with a comma between.
    var last: ?zon.Span = null;
    for (all) |span| {
        if (span.kind == .field and span.path.len == container.path.len + 1 and
            segmentsEql(span.path[0..container.path.len], container.path) and
            span.start > container.start and span.end <= container.end)
        {
            last = span;
        }
    }
    const after = last orelse return error.Unsupported;
    const has_comma = after.end > after.value_end;
    if (container.multiline) {
        // A line of its own, indented like the line of the last field.
        const line_start = (std.mem.lastIndexOfScalar(u8, source[0..after.start], '\n') orelse
            return error.Unsupported) + 1;
        const indent = source[line_start..after.start];
        if (std.mem.trim(u8, indent, " \t").len > 0) return error.Unsupported;
        const insertion = try std.fmt.allocPrint(arena, "{s}\n{s}{s},", .{
            if (has_comma) "" else ",", indent, text,
        });
        return splice(arena, source, after.end, after.end, insertion);
    }
    const separator = if (has_comma) "" else ",";
    const insertion = try std.fmt.allocPrint(arena, "{s} {s}", .{ separator, text });
    return splice(arena, source, after.end, after.end, insertion);
}

/// `[start, end)`, widened to whole lines when nothing else shares them, so that removing
/// a field on its own line removes the line.
fn wholeLines(source: []const u8, start: usize, end: usize) [2]usize {
    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..start], '\n')) |n| n + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, source, end, '\n') orelse source.len;
    const before_blank = std.mem.trim(u8, source[line_start..start], " \t").len == 0;
    const after_blank = std.mem.trim(u8, source[end..line_end], " \t\r").len == 0;
    if (before_blank and after_blank) return .{ line_start, @min(line_end + 1, source.len) };
    // Inline: also take the space after a removed `.a = 1,`.
    var stop = end;
    while (stop < line_end and source[stop] == ' ') stop += 1;
    return .{ start, stop };
}

// -- dotenv ----------------------------------------------------------------------------

fn editDotenv(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = dotenv.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key_text = switch (change) {
        .set => |set| set.key,
        .unset => |key| key,
    };
    const key = path.split(arena, key_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.Unsupported,
    };
    // dotenv paths are segments joined with `.`; a segment holding one has no spelling.
    for (key) |segment| {
        if (std.mem.indexOfScalar(u8, segment, '.') != null) return error.Unsupported;
    }
    const joined = try std.mem.join(arena, ".", key);
    switch (change) {
        .set => |set| {
            var value: std.Io.Writer.Allocating = .init(arena);
            dotenv.writeValue(&value.writer, set.value) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                error.Unrepresentable => return error.Unsupported,
            };
            // The last definition of a name is the one that counts.
            var i = all.len;
            while (i > 0) {
                i -= 1;
                const span = all[i];
                if (!std.mem.eql(u8, span.path, joined)) continue;
                return splice(arena, source, span.value_start, span.value_end, value.written());
            }
            var line: std.Io.Writer.Allocating = .init(arena);
            const w = &line.writer;
            write: {
                const nl = lineBreak(source);
                if (source.len > 0 and source[source.len - 1] != '\n') {
                    w.writeAll(nl) catch break :write;
                }
                for (key, 0..) |segment, n| {
                    if (n > 0) w.writeAll("__") catch break :write;
                    dotenv.writeName(w, segment) catch break :write;
                }
                w.print("={s}{s}", .{ value.written(), nl }) catch break :write;
                return splice(arena, source, source.len, source.len, line.written());
            }
            return error.OutOfMemory;
        },
        .unset => {
            var ranges: std.ArrayList([2]usize) = .empty;
            for (all) |span| {
                const under = std.mem.startsWith(u8, span.path, joined) and
                    (span.path.len == joined.len or span.path[joined.len] == '.');
                if (under) try ranges.append(arena, .{ span.start, span.end });
            }
            if (ranges.items.len == 0) return error.Unsupported;
            return cut(arena, source, try tidyRemoval(arena, source, ranges.items, &.{"#"}, false));
        },
    }
}

// -- KDL -------------------------------------------------------------------------------

fn editKdl(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = kdl.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key = try splitKey(arena, change);
    const value = switch (change) {
        .unset => return removeSpans(arena, source, all, key, &.{"//"}, ";"),
        .set => |set| set.value,
    };
    if (spanAt(all, key)) |span| {
        // Arguments with a comment among them have no one text to replace.
        if (span.container != .none or span.value_end == 0) return error.Unsupported;
        if (span.typed) {
            // `(u8)1` may become `(u8)2`, but not `(u8)"x"`.
            const tree = kdl.parse(arena, source, null) catch return error.Unsupported;
            const old = lookupSegments(tree, key) orelse return error.Unsupported;
            if (std.meta.activeTag(old) != std.meta.activeTag(value)) return error.Unsupported;
        }
        const text = try kdlArguments(arena, value);
        const bare = span.value_start == span.value_end;
        const replacement = if (bare) try std.mem.concat(arena, u8, &.{ " ", text }) else text;
        return splice(arena, source, span.value_start, span.value_end, replacement);
    }
    if (spanAt(all, key[0 .. key.len - 1])) |list| if (list.container == .none) {
        // One more argument of a node with several.
        if (list.value_end == 0) return error.Unsupported;
        const text = try kdlArguments(arena, value);
        const argument = try std.mem.concat(arena, u8, &.{ " ", text });
        return splice(arena, source, list.value_end, list.value_end, argument);
    };
    const table = deepestTable(all, key);
    const depth = if (table) |t| t.path.len else 0;
    const inside: [2]usize = if (table) |t| t.inside orelse {
        // A node of properties gets another.
        if (key.len != depth + 1 or value == .array or value == .table) return error.Unsupported;
        const property = try std.fmt.allocPrint(arena, " {s}={s}", .{
            try kdlName(arena, key[depth]), try kdlArguments(arena, value),
        });
        return splice(arena, source, t.value_end, t.value_end, property);
    } else .{ 0, source.len };

    var written: std.Io.Writer.Allocating = .init(arena);
    kdl.write(&written.writer, try nest(arena, key[depth..], value), .{}) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unsupported,
    };
    const text = written.written();
    if (table != null and !ownLine(source, inside[1])) {
        // `{ a 1 }` stays on its line.
        const node = std.mem.trimEnd(u8, text, "\n");
        if (std.mem.indexOfScalar(u8, node, '\n') != null) return error.Unsupported;
        const before = std.mem.trimEnd(u8, source[inside[0]..inside[1]], " \t\r\n");
        const at = inside[0] + before.len;
        const ended = std.mem.endsWith(u8, before, ";");
        const start = if (ended or before.len == 0) " " else "; ";
        const end = if (ended) ";" else if (at == inside[1]) " " else "";
        return splice(arena, source, at, at, try std.mem.concat(arena, u8, &.{ start, node, end }));
    }
    return insertLines(arena, source, all, table, inside[1], text, "    ");
}

/// `value` as the arguments of a node: one, or an array's several.
fn kdlArguments(arena: Allocator, value: Value) EditError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const items: []const Value = if (value == .array) value.array.items else &.{value};
    for (items, 0..) |item, i| {
        if (i > 0) out.writer.writeByte(' ') catch return error.OutOfMemory;
        kdl.writeScalar(&out.writer, item) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.Unrepresentable => return error.Unsupported,
        };
    }
    return out.written();
}

fn kdlName(arena: Allocator, name: []const u8) EditError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    kdl.writeString(&out.writer, name, true) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unsupported,
    };
    return out.written();
}

// -- HCL -------------------------------------------------------------------------------

/// Sets and removes attributes whose values are literals, and sets what is in their lists
/// and objects. Blocks are neither made nor removed: a tree does not say what is one.
fn editHcl(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = hcl.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key = try splitKey(arena, change);
    const found = spanAt(all, key);
    if (found) |span| if (span.container != .none or !span.literal) return error.Unsupported;
    const value = switch (change) {
        .unset => {
            const span = found orelse return error.Unsupported;
            if (span.kind != .entry) return error.Unsupported;
            return removeSpans(arena, source, all, key, &.{ "#", "//" }, "");
        },
        .set => |set| set.value,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    hcl.writeLiteral(&out.writer, value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unsupported,
    };
    const text = out.written();
    if (found) |span| {
        if (span.commented) return error.Unsupported;
        return splice(arena, source, span.value_start, span.value_end, text);
    }

    const table = deepestTable(all, key);
    const depth = if (table) |t| t.path.len else 0;
    const name = key[key.len - 1];
    // A new table might have to be a block.
    if (key.len != depth + 1 or value == .table or !hcl.isName(name)) return error.Unsupported;
    if (value == .array) for (value.array.items) |item| {
        if (item == .table) return error.Unsupported;
    };
    const attribute = try std.fmt.allocPrint(arena, "{s} = {s}", .{ name, text });
    const inside: [2]usize = if (table) |t| t.inside.? else .{ 0, source.len };
    // After the last attribute, above the blocks.
    var last: ?Span = null;
    for (all) |span| {
        if (span.kind != .entry or span.container != .none or span.path.len != key.len) continue;
        if (span.start >= inside[0] and span.end <= inside[1]) last = span;
    }
    if (last) |span| {
        const line_end = std.mem.indexOfScalarPos(u8, source, span.end, '\n') orelse source.len;
        const rest = std.mem.trim(u8, source[span.end..line_end], " \t\r");
        const comment = std.mem.startsWith(u8, rest, "#") or std.mem.startsWith(u8, rest, "//");
        if (!ownLine(source, span.start) or (rest.len > 0 and !comment)) return error.Unsupported;
        const line_start = lineStartAt(source, span.start);
        const at = std.mem.trimEnd(u8, source[0..line_end], "\r").len;
        const line = try std.mem.concat(arena, u8, &.{
            lineBreak(source), source[line_start..span.start], attribute,
        });
        return splice(arena, source, at, at, line);
    }
    if (table != null and !ownLine(source, inside[1])) {
        // `{}`, or a block that breaks HCL's rules for one on a line.
        if (std.mem.trim(u8, source[inside[0]..inside[1]], " \t").len > 0) return error.Unsupported;
        const body = try std.fmt.allocPrint(arena, " {s} ", .{attribute});
        return splice(arena, source, inside[0], inside[1], body);
    }
    const line = try std.mem.concat(arena, u8, &.{ attribute, "\n" });
    return insertLines(arena, source, all, table, inside[1], line, "  ");
}

// -- Property lists --------------------------------------------------------------------

fn editPlist(arena: Allocator, source: []const u8, change: Edit) EditError![]const u8 {
    const all = plist.spans(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Unsupported,
    };
    const key = try splitKey(arena, change);
    const value = switch (change) {
        .unset => return removeSpans(arena, source, all, key, &.{"<!--"}, ""),
        .set => |set| set.value,
    };
    var layout: plist.Layout = .{ .unit = indentUnit(source), .line_break = lineBreak(source) };
    if (spanAt(all, key)) |span| {
        const old = source[span.value_start..span.value_end];
        if (std.mem.indexOf(u8, old, "<!--") != null) return error.Unsupported;
        if (value == .string and std.mem.startsWith(u8, old, "<data") and isBase64(value.string)) {
            const data = try std.fmt.allocPrint(arena, "<data>{s}</data>", .{value.string});
            return splice(arena, source, span.value_start, span.value_end, data);
        }
        layout.prefix = indentOf(source[lineStartAt(source, span.value_start)..]);
        const text = std.mem.trim(u8, try plistElement(arena, value, layout), " \t\r\n");
        return splice(arena, source, span.value_start, span.value_end, text);
    }

    // The root is the last span, and holds every key.
    var best = all[all.len - 1];
    for (all) |span| {
        if (span.container == .none or span.path.len >= key.len) continue;
        if (span.path.len <= best.path.len) continue;
        if (segmentsEql(span.path, key[0..span.path.len])) best = span;
    }
    if (best.container == .none) return error.Unsupported;
    const depth = best.path.len;
    const nested = try nest(arena, key[depth + 1 ..], value);
    const name = if (best.container == .table) key[depth] else null;
    const outer = indentOf(source[lineStartAt(source, best.value_start)..]);
    const inside = best.inside orelse {
        // `<dict/>` opens.
        layout.prefix = try std.mem.concat(arena, u8, &.{ outer, layout.unit });
        const tag = if (best.container == .table) "dict" else "array";
        const entry = try plistEntry(arena, name, nested, layout, null);
        const opened = try std.mem.concat(arena, u8, &.{
            "<", tag, ">", layout.line_break, entry, outer, "</", tag, ">",
        });
        return splice(arena, source, best.value_start, best.value_end, opened);
    };
    if (!ownLine(source, inside[1])) {
        const entry = try plistEntry(arena, name, nested, .{ .unit = "", .line_break = "" }, null);
        return splice(arena, source, inside[1], inside[1], entry);
    }
    const at = lineStartAt(source, inside[1]);
    // `<key>a</key> <true/>` on a line stays the style.
    var beside: ?[]const u8 = null;
    layout.prefix = try std.mem.concat(arena, u8, &.{ indentOf(source[at..]), layout.unit });
    if (lastWithin(all, best)) |last| {
        const start = lineStartAt(source, last.start);
        if (ownLine(source, last.start)) layout.prefix = source[start..last.start];
        const before = std.mem.trimEnd(u8, source[last.start..last.value_start], " \t");
        if (std.mem.endsWith(u8, before, "</key>")) {
            beside = source[last.start + before.len .. last.value_start];
        }
    }
    const entry = try plistEntry(arena, name, nested, layout, beside);
    return splice(arena, source, at, at, entry);
}

/// `<key>` when there is a name, and the value, as lines; `beside` is what is between them
/// when they share one.
fn plistEntry(
    arena: Allocator,
    name: ?[]const u8,
    value: Value,
    layout: plist.Layout,
    beside: ?[]const u8,
) EditError![]const u8 {
    const element = try plistElement(arena, value, layout);
    const named = name orelse return element;
    var out: std.Io.Writer.Allocating = .init(arena);
    plist.writeElement(&out.writer, "key", named) catch return error.OutOfMemory;
    const between = beside orelse layout.line_break;
    const rest = if (beside == null) element else element[layout.prefix.len..];
    return std.mem.concat(arena, u8, &.{ layout.prefix, out.written(), between, rest });
}

fn plistElement(arena: Allocator, value: Value, layout: plist.Layout) EditError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    plist.writeIndented(&out.writer, value, layout, 0) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unrepresentable => return error.Unsupported,
    };
    return out.written();
}

fn isBase64(text: []const u8) bool {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(text) catch return false;
    if (size == 0) return false;
    for (text, 0..) |c, i| {
        const padding = c == '=' and i + 2 >= text.len;
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '/' or padding)) return false;
    }
    return true;
}

// -- CSV -------------------------------------------------------------------------------

/// Sets a field (`0.name`) or a row (`0`) with the header's columns, adds a row after the
/// last, and removes a row.
fn editCsv(
    arena: Allocator,
    source: []const u8,
    change: Edit,
    separator: []const u8,
) EditError![]const u8 {
    const records = csv.spans(arena, source, separator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unsupported,
    };
    const key = try splitKey(arena, change);
    if (records.len == 0) return error.Unsupported;
    const header = records[0].fields;
    const row = std.fmt.parseUnsigned(usize, key[0], 10) catch return error.Unsupported;
    if (row >= records.len) return error.Unsupported;
    const record: ?csv.Record = if (row + 1 < records.len) records[row + 1] else null;
    const value = switch (change) {
        .unset => {
            const r = record orelse return error.Unsupported;
            if (key.len != 1) return error.Unsupported;
            return cut(arena, source, &.{.{ r.start, r.end }});
        },
        .set => |set| set.value,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    if (key.len == 2) {
        const r = record orelse return error.Unsupported;
        const column = for (header, 0..) |name, i| {
            if (std.mem.eql(u8, name, key[1])) break i;
        } else return error.Unsupported;
        const place = r.places[column];
        const quoted = place[0] < place[1] and source[place[0]] == '"';
        const text = try csvText(arena, value);
        const written = if (quoted or (header.len == 1 and text.len == 0))
            try std.mem.concat(arena, u8, &.{
                "\"", try std.mem.replaceOwned(u8, arena, text, "\"", "\"\""), "\"",
            })
        else blk: {
            csv.writeField(&out.writer, text, separator) catch return error.OutOfMemory;
            break :blk out.written();
        };
        return splice(arena, source, place[0], place[1], written);
    }
    if (key.len != 1 or value != .table or value.table.count() != header.len) {
        return error.Unsupported;
    }
    const fields = try arena.alloc([]const u8, header.len);
    for (header, fields) |name, *field| {
        field.* = try csvText(arena, value.table.get(name) orelse return error.Unsupported);
    }
    csv.writeRecord(&out.writer, fields, separator) catch return error.OutOfMemory;
    const line = std.mem.trimEnd(u8, out.written(), "\n");
    if (record) |r| {
        return splice(arena, source, r.places[0][0], r.places[r.places.len - 1][1], line);
    }
    const end = records[records.len - 1].end;
    const nl = lineBreak(source);
    const before = if (source[end - 1] == '\n') "" else nl;
    const added = try std.mem.concat(arena, u8, &.{ before, line, nl });
    return splice(arena, source, end, end, added);
}

fn csvText(arena: Allocator, value: Value) EditError![]const u8 {
    return switch (try asRead(arena, .csv, value)) {
        .string => |s| s,
        else => error.Unsupported,
    };
}

// -- Spans -----------------------------------------------------------------------------

/// The segments of the key `change` is about; there is at least one.
fn splitKey(arena: Allocator, change: Edit) EditError![]const []const u8 {
    const text = switch (change) {
        .set => |set| set.key,
        .unset => |key| key,
    };
    const key = path.split(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.Unsupported,
    };
    return if (key.len > 0) key else error.Unsupported;
}

fn spanAt(all: []const Span, key: []const []const u8) ?Span {
    for (all) |span| if (segmentsEql(span.path, key)) return span;
    return null;
}

/// The table deepest down that `key` is below; null for the document.
fn deepestTable(all: []const Span, key: []const []const u8) ?Span {
    var best: ?Span = null;
    for (all) |span| {
        if (span.container != .table or span.path.len >= key.len) continue;
        if (!segmentsEql(span.path, key[0..span.path.len])) continue;
        if (best == null or span.path.len > best.?.path.len) best = span;
    }
    return best;
}

/// The last entry directly in `outer`, or, without one, in the document.
fn lastWithin(all: []const Span, outer: ?Span) ?Span {
    const inside = if (outer) |o| o.inside.? else .{ 0, std.math.maxInt(usize) };
    var last: ?Span = null;
    for (all) |span| {
        if (span.kind == .property or span.start < inside[0] or span.end > inside[1]) continue;
        // What is within an entry starts after it.
        if (last) |l| if (span.start >= l.start and span.end <= l.end) continue;
        if (last == null or span.start > last.?.start or span.end >= last.?.end) last = span;
    }
    return last;
}

/// `value` below the tables `names`.
fn nest(arena: Allocator, names: []const []const u8, value: Value) Allocator.Error!Value {
    var nested = value;
    var i = names.len;
    while (i > 0) {
        i -= 1;
        var table: Value = .empty_table;
        try table.table.put(arena, names[i], nested);
        nested = table;
    }
    return nested;
}

/// Puts the lines of `text` above the one that `closes` `table`, or at the end of the
/// document, indented as what is there.
fn insertLines(
    arena: Allocator,
    source: []const u8,
    all: []const Span,
    table: ?Span,
    closes: usize,
    text: []const u8,
    unit: []const u8,
) Allocator.Error![]const u8 {
    const nl = lineBreak(source);
    const last = lastWithin(all, table);
    const indent = if (last != null and ownLine(source, last.?.start))
        source[lineStartAt(source, last.?.start)..last.?.start]
    else if (table != null)
        try std.mem.concat(arena, u8, &.{ indentOf(source[lineStartAt(source, closes)..]), unit })
    else
        "";
    const at = if (table != null) lineStartAt(source, closes) else source.len;
    var out: std.ArrayList(u8) = .empty;
    if (at > 0 and source[at - 1] != '\n') try out.appendSlice(arena, nl);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        for ([_][]const u8{ indent, line, nl }) |part| try out.appendSlice(arena, part);
    }
    return splice(arena, source, at, at, out.items);
}

/// Removes what is at `key`, which may be in several places, with its lines, a comment
/// after it on them, and those `tidyRemoval` takes. `ends` ends an entry before the end of
/// its line.
fn removeSpans(
    arena: Allocator,
    source: []const u8,
    all: []const Span,
    key: []const []const u8,
    markers: []const []const u8,
    ends: []const u8,
) EditError![]const u8 {
    var ranges: std.ArrayList([2]usize) = .empty;
    for (all) |span| {
        if (span.path.len < key.len or !segmentsEql(span.path[0..key.len], key)) continue;
        if (span.kind == .property or (span.kind == .item and ends.len > 0)) {
            // KDL: with the space before it.
            const start = std.mem.trimEnd(u8, source[0..span.start], " \t").len;
            try ranges.append(arena, .{ start, span.end });
            continue;
        }
        var end = span.end;
        const after = std.mem.indexOfNonePos(u8, source, end, " \t") orelse source.len;
        if (ends.len > 0 and std.mem.startsWith(u8, source[after..], ends)) end = after + ends.len;
        if (ownLine(source, span.start)) {
            const line_end = std.mem.indexOfScalarPos(u8, source, end, '\n') orelse source.len;
            const rest = std.mem.trim(u8, source[end..line_end], " \t\r");
            for (markers) |marker| {
                if (!std.mem.startsWith(u8, rest, marker)) continue;
                const xml = std.mem.eql(u8, marker, "<!--");
                if (!xml or std.mem.indexOf(u8, rest, "-->") == rest.len -| 3) end = line_end;
            }
        }
        try ranges.append(arena, wholeLines(source, span.start, end));
    }
    if (ranges.items.len == 0) return error.Unsupported;
    std.mem.sort([2]usize, ranges.items, {}, struct {
        fn lessThan(_: void, a: [2]usize, b: [2]usize) bool {
            return a[0] < b[0] or (a[0] == b[0] and a[1] > b[1]);
        }
    }.lessThan);
    // What is within a removed table goes with it.
    var outer: std.ArrayList([2]usize) = .empty;
    for (ranges.items) |range| {
        if (outer.items.len == 0 or range[0] >= outer.items[outer.items.len - 1][1]) {
            try outer.append(arena, range);
        }
    }
    return cut(arena, source, try tidyRemoval(arena, source, outer.items, markers, false));
}

// -- Renaming --------------------------------------------------------------------------

/// Rewrites the names on the lines of `from`, leaving the lines where they are:
/// `a.b = 1` as `a.c = 1`, and in TOML, INI, and dotenv, whose lines hold whole paths,
/// `[a]` as `[x.y]` and `b = 1` as `x.b = 1` too.
fn rekey(
    arena: Allocator,
    format: Format,
    source: []const u8,
    from: []const []const u8,
    to: []const []const u8,
) EditError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    var made = false;
    const failed = struct {
        fn f(err: anytype) EditError {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
        }
    }.f;
    switch (format) {
        .csv, .tsv => return error.Unsupported,
        inline .toml, .ini => |tag| {
            const codec = if (tag == .toml) toml else ini;
            const all = codec.spans(arena, source) catch |err| return failed(err);
            var section: []const []const u8 = &.{};
            for (all) |span| {
                const under = span.path.len >= from.len and
                    segmentsEql(span.path[0..from.len], from);
                const base = if (span.kind == .header) 0 else section.len;
                if (span.kind == .header) section = span.path;
                // Below a header that says it.
                if (!under or from.len <= base) continue;
                if (to.len <= base or !segmentsEql(from[0..base], to[0..base])) {
                    return error.Unsupported;
                }
                var name: std.Io.Writer.Allocating = .init(arena);
                var first = true;
                const parts = [_][]const []const u8{ to[base..], span.path[from.len..] };
                var depth = from.len;
                for (parts, 0..) |part, p| for (part) |segment| {
                    if (p == 1) {
                        depth += 1;
                        // An index of an array of tables is not spelled in a header.
                        if (tag == .toml and span.kind == .header and
                            isIndexAfterArray(source, all, span.path[0..depth])) continue;
                    }
                    if (!first) name.writer.writeByte('.') catch return error.OutOfMemory;
                    first = false;
                    if (tag == .toml) {
                        toml.writeKey(&name.writer, segment) catch return error.Unsupported;
                    } else if (span.kind == .header) {
                        path.writeSegment(&name.writer, segment) catch return error.OutOfMemory;
                    } else {
                        // One name to a line.
                        if (part.len != 1 or !ini.isPlainKey(segment)) return error.Unsupported;
                        name.writer.writeAll(segment) catch return error.OutOfMemory;
                    }
                };
                const range: [2]usize = if (span.kind == .header) header: {
                    const open = std.mem.indexOfScalarPos(u8, source, span.start, '[').?;
                    const start = std.mem.indexOfNonePos(u8, source, open, "[ \t") orelse
                        return error.Unsupported;
                    // shortcut: a `]` in a quoted name of a header declines, scan its quotes to
                    // take one.
                    const end = std.mem.indexOfScalarPos(u8, source, start, ']') orelse
                        return error.Unsupported;
                    break :header .{
                        start,
                        start + std.mem.trimEnd(u8, source[start..end], " \t").len,
                    };
                } else .{
                    std.mem.indexOfNonePos(u8, source, span.start, " \t").?,
                    nameEnd(source, span.start, span.value_start),
                };
                try out.appendSlice(arena, source[at..range[0]]);
                try out.appendSlice(arena, name.written());
                at = range[1];
                made = true;
            }
        },
        .dotenv => {
            const joined = try std.mem.join(arena, ".", from);
            const all = dotenv.spans(arena, source) catch |err| return failed(err);
            for (all) |span| {
                if (!std.mem.startsWith(u8, span.path, joined)) continue;
                const rest = span.path[joined.len..];
                if (rest.len > 0 and rest[0] != '.') continue;
                var start = std.mem.indexOfNonePos(u8, source, span.start, " \t").?;
                if (std.mem.startsWith(u8, source[start..], "export ")) {
                    start = std.mem.indexOfNonePos(u8, source, start + "export ".len, " \t").?;
                }
                var name: std.Io.Writer.Allocating = .init(arena);
                for (to, 0..) |segment, i| {
                    if (i > 0) name.writer.writeAll("__") catch return error.OutOfMemory;
                    dotenv.writeName(&name.writer, segment) catch return error.OutOfMemory;
                }
                var segments = std.mem.tokenizeScalar(u8, rest, '.');
                while (segments.next()) |segment| {
                    name.writer.writeAll("__") catch return error.OutOfMemory;
                    dotenv.writeName(&name.writer, segment) catch return error.OutOfMemory;
                }
                try out.appendSlice(arena, source[at..start]);
                try out.appendSlice(arena, name.written());
                at = nameEnd(source, start, span.value_start);
                made = true;
            }
        },
        // One name to an entry, whose table is above it.
        inline else => |tag| {
            const last = from.len - 1;
            if (from.len != to.len or !segmentsEql(from[0..last], to[0..last])) {
                return error.Unsupported;
            }
            const all = switch (tag) {
                .yaml => yaml.spans(arena, source),
                .json => json.spans(arena, source, false),
                .jsonc => json.spans(arena, source, true),
                .zon => zon.spans(arena, source),
                .kdl => kdl.spans(arena, source),
                .hcl => hcl.spans(arena, source),
                .plist => plist.spans(arena, source),
                else => comptime unreachable,
            } catch |err| return failed(err);
            for (all) |span| {
                if (!segmentsEql(span.path, from)) continue;
                if (@hasField(@TypeOf(span), "fields") and span.kind != .field) continue;
                if (@hasField(@TypeOf(span), "container") and span.kind == .item) {
                    return error.Unsupported;
                }
                const start = span.start + if (tag == .yaml) span.indent else 0;
                if (start < at) return error.Unsupported;
                const end = start + (entryNameLen(tag, source[start..]) orelse
                    return error.Unsupported);
                try out.appendSlice(arena, source[at..start]);
                try out.appendSlice(arena, try entryName(arena, tag, to[last]));
                at = end;
                made = true;
            }
        },
    }
    if (!made) return error.Unsupported;
    try out.appendSlice(arena, source[at..]);
    return out.items;
}

/// The end of the name before `=` or `:` and a value at `value_start`.
fn nameEnd(source: []const u8, start: usize, value_start: usize) usize {
    const before = std.mem.trimEnd(u8, source[start..value_start], " \t");
    return start + std.mem.trimEnd(u8, before[0..before.len -| 1], " \t").len;
}

/// How long the name that starts `text`, an entry, is.
fn entryNameLen(format: Format, text: []const u8) ?usize {
    const quoted_at: usize = if (std.mem.startsWith(u8, text, ".@\"")) 2 else 0;
    if (text.len > quoted_at and (text[quoted_at] == '"' or text[quoted_at] == '\'')) {
        return quotedEnd(text[0..], quoted_at);
    }
    return switch (format) {
        .plist => (std.mem.indexOf(u8, text, "</key>") orelse return null) + "</key>".len,
        // The first `:` that ends a plain key: one with a blank, or nothing, after it.
        .yaml => for (text, 0..) |c, i| {
            if (c == '\n') break null;
            if (c == ':' and (i + 1 == text.len or std.ascii.isWhitespace(text[i + 1]))) {
                break std.mem.trimEnd(u8, text[0..i], " \t").len;
            }
        } else null,
        // `(type)name` is not one this rewrites.
        .kdl => if (text[0] == '(') null else std.mem.indexOfAny(u8, text, " \t\r\n={};\\") orelse
            text.len,
        else => std.mem.indexOfAny(u8, text, " \t\r\n=:{") orelse text.len,
    };
}

fn entryName(arena: Allocator, format: Format, name: []const u8) EditError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    (switch (format) {
        .yaml => yaml.writeString(w, name),
        .json, .jsonc => json.writeString(w, name),
        .zon => zon.writeFieldName(w, name),
        .kdl => return kdlName(arena, name),
        .hcl => if (hcl.isName(name)) w.writeAll(name) else error.Unrepresentable,
        .plist => plist.writeElement(w, "key", name),
        else => unreachable,
    }) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else error.Unsupported;
    return out.written();
}

/// Removes the entry at `from` and sets `to` to its value, with its comments. A table goes
/// an entry at a time.
fn moveEntry(
    arena: Allocator,
    format: Format,
    source: []const u8,
    from: []const u8,
    to: []const u8,
    value: Value,
    old: []const []const u8,
    new: []const []const u8,
) Allocator.Error!?[]const u8 {
    if (value == .table and value.table.count() > 0) {
        var text = source;
        var it = value.table.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            text = try moveEntry(
                arena,
                format,
                text,
                try path.join(arena, from, key),
                try path.join(arena, to, key),
                entry.value_ptr.*,
                try std.mem.concat(arena, []const u8, &.{ old, &.{key} }),
                try std.mem.concat(arena, []const u8, &.{ new, &.{key} }),
            ) orelse return null;
        }
        return text;
    }
    const comments = try commentsAt(arena, format, source, old);
    // Alone in its table, it takes the table with it: an empty one may have no place.
    var left = old.len;
    const tree = format.parse(arena, source, null) catch return null;
    while (left > 1) : (left -= 1) {
        const table = lookupSegments(tree, old[0 .. left - 1]) orelse return null;
        if (table != .table or table.table.count() > 1) break;
        // Not one the new key goes in.
        if (new.len >= left and segmentsEql(old[0 .. left - 1], new[0 .. left - 1])) break;
    }
    var gone: std.Io.Writer.Allocating = .init(arena);
    for (old[0..left], 0..) |segment, i| {
        if (i > 0) gone.writer.writeByte('.') catch return error.OutOfMemory;
        path.writeSegment(&gone.writer, segment) catch return error.OutOfMemory;
    }
    const without = try apply(arena, format, source, .{ .unset = gone.written() }) orelse
        return null;
    const set: Edit = .{ .set = .{ .key = to, .value = value } };
    const text = try apply(arena, format, without, set) orelse return null;
    if (comments.above.len == 0 and comments.after.len == 0) return text;
    const place = try entryLines(arena, format, text, new) orelse return text;
    const start = lineStartAt(text, place[0]);
    // Two entries on one line have no line above for either.
    if (std.mem.trim(u8, text[start..place[0]], " \t").len > 0) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, text[0..start]);
    const indent = indentOf(text[start..]);
    for (comments.above) |line| {
        try out.appendSlice(arena, indent);
        try out.appendSlice(arena, line);
        try out.appendSlice(arena, lineBreak(text));
    }
    const above = out.items.len;
    const line_end = std.mem.indexOfAnyPos(u8, text, place[1], "\r\n") orelse text.len;
    try out.appendSlice(arena, text[start..line_end]);
    if (comments.after.len > 0) {
        try out.append(arena, ' ');
        try out.appendSlice(arena, comments.after);
    }
    try out.appendSlice(arena, text[line_end..]);
    const want = format.parse(arena, text, null) catch return null;
    // A comment that would be read as something else stays behind.
    if (try readsAs(arena, format, out.items, want)) return out.items;
    const lines = try std.mem.concat(arena, u8, &.{ out.items[0..above], text[start..] });
    return if (try readsAs(arena, format, lines, want)) lines else text;
}

fn readsAs(arena: Allocator, format: Format, text: []const u8, want: Value) Allocator.Error!bool {
    const tree = format.parse(arena, text, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return false,
    };
    return same(tree, want);
}

/// What a line comment starts with; for a property list, any comment.
fn commentMarkers(format: Format) []const []const u8 {
    return switch (format) {
        .toml, .yaml, .dotenv => &.{"#"},
        .ini => &.{ ";", "#" },
        .jsonc, .zon, .kdl => &.{"//"},
        .hcl => &.{ "#", "//" },
        .plist => &.{"<!--"},
        .json, .csv, .tsv => &.{},
    };
}

const Comments = struct {
    /// The comment lines directly above, without their indentation.
    above: []const []const u8 = &.{},
    /// The comment after the entry on its line.
    after: []const u8 = "",
};

/// The comments removing the entry at `key` takes with it (`tidyRemoval`).
fn commentsAt(
    arena: Allocator,
    format: Format,
    source: []const u8,
    key: []const []const u8,
) Allocator.Error!Comments {
    const markers = commentMarkers(format);
    const place = try entryLines(arena, format, source, key) orelse return .{};
    var start = lineStartAt(source, place[0]);
    if (std.mem.trim(u8, source[start..place[0]], " \t").len > 0) return .{};
    const startsComment = struct {
        fn f(text: []const u8, all: []const []const u8) bool {
            for (all) |marker| if (std.mem.startsWith(u8, text, marker)) return true;
            return false;
        }
    }.f;
    var above: std.ArrayList([]const u8) = .empty;
    while (start > bomLength(source)) {
        const previous = lineStartBefore(source, start);
        const line = std.mem.trim(u8, source[previous..start], " \t\r\n");
        if (!startsComment(line, markers)) break;
        try above.insert(arena, 0, line);
        start = previous;
    }
    const line_end = std.mem.indexOfScalarPos(u8, source, place[1], '\n') orelse source.len;
    const rest = std.mem.trim(u8, source[place[1]..line_end], " \t\r,;");
    return .{ .above = above.items, .after = if (startsComment(rest, markers)) rest else "" };
}

/// Where the entry at `key` starts, past its line's indentation, and where its value ends.
fn entryLines(
    arena: Allocator,
    format: Format,
    source: []const u8,
    key: []const []const u8,
) Allocator.Error!?[2]usize {
    switch (format) {
        .csv, .tsv => return null,
        inline else => |tag| {
            const all = switch (tag) {
                .toml => toml.spans(arena, source),
                .ini => ini.spans(arena, source),
                .dotenv => dotenv.spans(arena, source),
                .yaml => yaml.spans(arena, source),
                .json => json.spans(arena, source, false),
                .jsonc => json.spans(arena, source, true),
                .zon => zon.spans(arena, source),
                .kdl => kdl.spans(arena, source),
                .hcl => hcl.spans(arena, source),
                .plist => plist.spans(arena, source),
                .csv, .tsv => comptime unreachable,
            } catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SyntaxError => return null,
            };
            const joined = if (tag == .dotenv) try std.mem.join(arena, ".", key) else {};
            // The last, which is the one that counts where a key may repeat.
            var i = all.len;
            while (i > 0) {
                i -= 1;
                const span = all[i];
                const found = if (tag == .dotenv)
                    std.mem.eql(u8, span.path, joined)
                else
                    segmentsEql(span.path, key);
                if (!found or span.value_end == 0) continue;
                if (@hasField(@TypeOf(span), "container") and span.kind != .entry) return null;
                const start = std.mem.indexOfNonePos(u8, source, span.start, " \t") orelse
                    span.start;
                return .{ start, span.value_end };
            }
            return null;
        },
    }
}

// -- Text ------------------------------------------------------------------------------

/// The start of the line `at` is on.
fn lineStartAt(source: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |n| n + 1 else 0;
}

/// Whether only blanks are before `at` on its line.
fn ownLine(source: []const u8, at: usize) bool {
    return std.mem.trim(u8, source[lineStartAt(source, at)..at], " \t").len == 0;
}

/// What the first indented line starts with, or a tab.
fn indentUnit(source: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const indent = indentOf(line);
        if (indent.len > 0 and std.mem.trim(u8, line, " \t\r").len > 0) return indent;
    }
    return "\t";
}

fn segmentsEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// The line break `source` uses: CRLF when its first line ends with one, else LF.
fn lineBreak(source: []const u8) []const u8 {
    const newline = std.mem.indexOfScalar(u8, source, '\n') orelse return "\n";
    return if (newline > 0 and source[newline - 1] == '\r') "\r\n" else "\n";
}

/// `value` as a single-quoted string, when `old` (the text it replaces) is one and
/// `value` is a string that can be written that way; else null, for the format's own
/// spelling. TOML's literal strings and YAML's single-quoted ones have no escapes, so a
/// path such as `C:\dir` reads better kept in them.
fn keepSingleQuotes(
    arena: Allocator,
    old: []const u8,
    value: Value,
    format: Format,
) Allocator.Error!?[]const u8 {
    if (value != .string) return null;
    if (old.len < 2 or old[0] != '\'' or std.mem.startsWith(u8, old, "\'\'\'")) return null;
    for (value.string) |c| {
        // YAML doubles a quote inside; TOML's literal strings cannot hold one.
        if (c == '\'' and format == .toml) return null;
        if (c < 0x20 or c == 0x7f) return null;
    }
    if (format == .yaml) {
        const doubled = try std.mem.replaceOwned(u8, arena, value.string, "'", "''");
        return try std.mem.concat(arena, u8, &.{ "'", doubled, "'" });
    }
    return try std.mem.concat(arena, u8, &.{ "'", value.string, "'" });
}

/// `ranges` (in order, not overlapping) widened to what removing them would strand, where
/// a range is whole lines:
///
/// - the comment lines directly above it (a line starting with one of `markers`, with no
///   blank line between), which describe what is removed;
/// - the blank lines between two removed ranges, which become one;
/// - one blank line, when the removal would leave one on each side; at the start of the
///   file, every blank line after it; at the end, every one before and after it.
///
/// With `same_indent`, a comment line counts only at the indentation of the line below it
/// (YAML, where a `#` line indented further may be a block scalar's text).
fn tidyRemoval(
    arena: Allocator,
    source: []const u8,
    ranges: []const [2]usize,
    markers: []const []const u8,
    same_indent: bool,
) Allocator.Error![]const [2]usize {
    const widened = try arena.dupe([2]usize, ranges);
    for (widened) |*range| {
        if (!isWholeLines(source, range.*)) continue;
        const indent = indentOf(source[range[0]..]);
        while (range[0] > 0) {
            const previous = lineStartBefore(source, range[0]);
            const line = source[previous..range[0]];
            const text = std.mem.trim(u8, line, " \t\r\n");
            const comment = for (markers) |marker| {
                if (std.mem.startsWith(u8, text, marker)) break true;
            } else false;
            if (!comment) break;
            if (same_indent and !std.mem.eql(u8, indentOf(line), indent)) break;
            range[0] = previous;
        }
    }
    var merged: std.ArrayList([2]usize) = .empty;
    for (widened) |range| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            const between = source[@min(last[1], range[0])..range[0]];
            const touching = range[0] <= last[1] or (isWholeLines(source, last.*) and
                isWholeLines(source, range) and
                std.mem.trim(u8, between, " \t\r\n").len == 0);
            if (touching) {
                last[1] = @max(last[1], range[1]);
                continue;
            }
        }
        try merged.append(arena, range);
    }
    for (merged.items) |*range| {
        if (!isWholeLines(source, range.*)) continue;
        if (range[0] == 0) {
            // The file does not start with a blank line.
            while (blankLineAt(source, range[1])) |next| range[1] = next;
            continue;
        }
        if (std.mem.trim(u8, source[range[1]..], " \t\r\n").len == 0) {
            // What was last in the file takes the blank lines before and after it.
            range[1] = source.len;
            while (range[0] > 0) {
                const previous = lineStartBefore(source, range[0]);
                if (blankLineAt(source, previous) == null) break;
                range[0] = previous;
            }
            continue;
        }
        const previous = lineStartBefore(source, range[0]);
        if (blankLineAt(source, previous) == null) continue;
        if (blankLineAt(source, range[1])) |next| range[1] = next;
    }
    return merged.items;
}

/// Whether `range` starts at the start of a line and ends after a line break, or at the end.
fn isWholeLines(source: []const u8, range: [2]usize) bool {
    const starts = range[0] == 0 or source[range[0] - 1] == '\n';
    const ends = range[1] == source.len or (range[1] > 0 and source[range[1] - 1] == '\n');
    return range[0] < range[1] and starts and ends;
}

/// The start of the line before the one starting at `start`, which is not 0.
fn lineStartBefore(source: []const u8, start: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, source[0 .. start - 1], '\n')) |n| n + 1 else 0;
}

/// The end of the blank line (one with a line break) that starts at `start`; null when
/// that line is not blank.
fn blankLineAt(source: []const u8, start: usize) ?usize {
    const newline = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse return null;
    if (std.mem.trim(u8, source[start..newline], " \t\r").len > 0) return null;
    return newline + 1;
}

/// The spaces and tabs `line` starts with.
fn indentOf(line: []const u8) []const u8 {
    return line[0 .. std.mem.indexOfNone(u8, line, " \t") orelse line.len];
}

/// `source` with `source[start..end]` replaced by `text`.
fn splice(
    arena: Allocator,
    source: []const u8,
    start: usize,
    end: usize,
    text: []const u8,
) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ source[0..start], text, source[end..] });
}

/// `source` without `ranges`, which are in order and do not overlap.
fn cut(arena: Allocator, source: []const u8, ranges: []const [2]usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    for (ranges) |range| {
        try out.appendSlice(arena, source[from..range[0]]);
        from = range[1];
    }
    try out.appendSlice(arena, source[from..]);
    return out.items;
}

const testing = std.testing;

fn expectEdit(format: Format, source: []const u8, change: Edit, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const edited = try apply(arena.allocator(), format, source, change);
    if (expected) |text| {
        try testing.expectEqualStrings(text, edited orelse return error.TestExpectedEdit);
    } else {
        try testing.expectEqual(null, edited);
    }
}

test "KDL: change, add, and remove, keeping comments" {
    const source =
        \\// A service.
        \\name "demo" // shown
        \\ports 80 443
        \\server tls=#true host="a" // here
        \\/* old */ level (u8)1
        \\
        \\// The listener.
        \\listen "a" {
        \\  addr #"C:\x"#
        \\  /- old 1
        \\}
        \\listen "b" { addr "y"; }
        \\hook { run 1 }
        \\hook { run 2 }
        \\hook { run 3 }
        \\
    ;
    const Case = struct { Edit, []const u8, []const u8 };
    var two: [2]Value = .{ .{ .int = 1 }, .{ .string = "x y" } };
    var table: Value = .empty_table;
    defer table.table.deinit(testing.allocator);
    try table.table.put(testing.allocator, "k", .{ .array = .fromOwnedSlice(&two) });
    for ([_]Case{
        .{ setTo("name", .{ .string = "a \"b\"" }), "\"demo\"", "\"a \\\"b\\\"\"" },
        .{ setTo("name", .{ .array = .fromOwnedSlice(&two) }), "\"demo\"", "1 \"x y\"" },
        .{ setTo("ports", .{ .int = 1 }), "80 443", "1" },
        .{ setTo("ports.1", .{ .int = 444 }), "80 443", "80 444" },
        .{ setTo("ports.2", .{ .int = 444 }), "80 443", "80 443 444" },
        .{ setTo("server.tls", .{ .bool = false }), "tls=#true", "tls=#false" },
        .{ setTo("server.port", .{ .int = 1 }), "host=\"a\"", "host=\"a\" port=1" },
        .{ setTo("level", .{ .int = 2 }), "(u8)1", "(u8)2" },
        .{ setTo("listen.a.addr", .{ .string = "z" }), "#\"C:\\x\"#", "\"z\"" },
        .{ setTo("listen.a.new", .null), "old 1\n", "old 1\n  new #null\n" },
        .{ setTo("listen.b.new", .{ .int = 1 }), "\"y\";", "\"y\"; new 1;" },
        .{ setTo("hook.1.new", .{ .int = 1 }), "run 2", "run 2; new 1" },
        .{ setTo("hook.2.run", .{ .int = 9 }), "run 3", "run 9" },
        .{ setTo("listen.a.t", table), "old 1\n", "old 1\n  t {\n      k 1 \"x y\"\n  }\n" },
        .{ setTo("a.b", .{ .int = 1 }), "run 3 }\n", "run 3 }\na {\n    b 1\n}\n" },
        .{ .{ .unset = "name" }, "// A service.\nname \"demo\" // shown\n", "" },
        .{ .{ .unset = "level" }, "level (u8)1", "" },
        .{ .{ .unset = "server.tls" }, " tls=#true", "" },
        .{ .{ .unset = "hook.0" }, "hook { run 1 }\n", "" },
        .{ .{ .unset = "listen.b.addr" }, "addr \"y\"; ", "" },
        .{
            .{ .unset = "listen" },
            source[std.mem.indexOf(u8, source, "// The").?..std.mem.indexOf(u8, source, "hook").?],
            "",
        },
    }) |case| try expectReplaced(.kdl, source, case[0], case[1], case[2]);
    // A type names the value's; what is a table is not one value; two are not one.
    try expectEdit(.kdl, source, setTo("level", .{ .string = "x" }), null);
    try expectEdit(.kdl, source, setTo("listen", .{ .int = 1 }), null);
    try expectEdit(.kdl, source, .{ .unset = "ports.0" }, null);
    try expectEdit(.kdl, "a 1 /* c */ 2\n", setTo("a", .{ .int = 1 }), null);
    try expectEdit(.kdl, "a", setTo("a", .{ .int = 1 }), "a 1");
    try expectEdit(.kdl, "a {}\n", setTo("a.b", .{ .int = 1 }), "a { b 1 }\n");
    try expectEdit(.kdl, "a 1", setTo("b", .{ .int = 1 }), "a 1\nb 1\n");
}

test "HCL: literal attributes change, and what is evaluated does not" {
    const source =
        \\# A service.
        \\name = "demo" # shown
        \\tags = ["a", { k = 1 }]
        \\made = "x-${var.y}"
        \\some = [
        \\  1, # one
        \\]
        \\
        \\# Where to listen.
        \\server "a" {
        \\  port = 80 // default
        \\  tls {}
        \\}
        \\hook { run = 1 }
        \\hook { run = 2 }
        \\text = <<EOT
        \\name = "demo"
        \\EOT
        \\
    ;
    const Case = struct { Edit, []const u8, []const u8 };
    var two: [2]Value = .{ .{ .int = 1 }, .{ .float = 2 } };
    for ([_]Case{
        .{ setTo("name", .{ .string = "a \"b\"\n" }), "\"demo\" #", "\"a \\\"b\\\"\\n\" #" },
        .{ setTo("tags.1.k", .{ .bool = true }), "k = 1", "k = true" },
        .{ setTo("tags", .null), "[\"a\", { k = 1 }]", "null" },
        .{ setTo("server.a.port", .{ .int = 81 }), "80 //", "81 //" },
        .{ setTo("server.a.on", .{ .bool = true }), "// default\n", "// default\n  on = true\n" },
        .{ setTo("server.a.tls.on", .{ .bool = true }), "{}", "{ on = true }" },
        .{ setTo("hook.1.run", .{ .int = 3 }), "run = 2", "run = 3" },
        .{
            setTo("new", .{ .array = .fromOwnedSlice(&two) }),
            "\"demo\"\nEOT\n",
            "\"demo\"\nEOT\nnew = [1, 2.0]\n",
        },
        .{ .{ .unset = "name" }, "# A service.\nname = \"demo\" # shown\n", "" },
        .{ .{ .unset = "server.a.port" }, "  port = 80 // default\n", "" },
        .{ .{ .unset = "hook.0.run" }, "run = 1 ", "" },
    }) |case| try expectReplaced(.hcl, source, case[0], case[1], case[2]);
    var table: Value = .empty_table;
    defer table.table.deinit(testing.allocator);
    try table.table.put(testing.allocator, "k", .{ .int = 1 });
    for ([_]Edit{
        // A template, a comment within, a heredoc, and what would become a template.
        setTo("made", .{ .int = 1 }),
        .{ .unset = "made" },
        setTo("some", .{ .int = 1 }),
        setTo("text", .{ .string = "x" }),
        .{ .unset = "text" },
        setTo("name", .{ .string = "${x}" }),
        // Blocks, and what could be one.
        setTo("server.a", table),
        .{ .unset = "server" },
        .{ .unset = "server.a.tls" },
        setTo("new", table),
        setTo("new.k", .{ .int = 1 }),
        // A block on one line has one attribute.
        setTo("hook.0.new", .{ .int = 1 }),
        setTo("a b", .{ .int = 1 }),
        .{ .unset = "tags.0" },
        setTo("name", .{ .float = std.math.nan(f64) }),
    }) |change| try expectEdit(.hcl, source, change, null);
    try expectEdit(.hcl, "", setTo("a", .{ .int = 1 }), "a = 1\n");
    try expectEdit(.hcl, "b {\n}", setTo("b.a", .{ .int = 1 }), "b {\n  a = 1\n}");
}

test "property lists: change, add, and remove, keeping comments" {
    const source =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<plist version="1.0">
        \\<!-- The job. -->
        \\<dict>
        \\  <key>Label</key>
        \\  <string>a &amp; b</string> <!-- its name -->
        \\  <!-- How. -->
        \\  <key>Args</key>
        \\  <array>
        \\    <string>x</string>
        \\    <!-- last -->
        \\    <string>y</string>
        \\  </array>
        \\  <key>Env</key> <dict><key>A</key><string>1</string></dict>
        \\  <key>Icon</key>
        \\  <data>
        \\    AAEC
        \\  </data>
        \\  <key>None</key> <dict/>
        \\</dict>
        \\</plist>
        \\
    ;
    const Case = struct { Edit, []const u8, []const u8 };
    var two: [2]Value = .{ .{ .int = 1 }, .{ .bool = true } };
    const list: Value = .{ .array = .fromOwnedSlice(&two) };
    for ([_]Case{
        .{ setTo("Label", .{ .string = "<c>" }), "a &amp; b", "&lt;c&gt;" },
        .{ setTo("Label", .{ .int = 3 }), "<string>a &amp; b</string>", "<integer>3</integer>" },
        .{ setTo("Args.1", .{ .string = "z" }), ">y<", ">z<" },
        .{ setTo("Args.2", .{ .bool = true }), ">y</string>\n", ">y</string>\n    <true/>\n" },
        .{ setTo("Icon", .{ .string = "AAED" }), "\n    AAEC\n  ", "AAED" },
        .{
            setTo("Label", list),
            "<string>a &amp; b</string>",
            "<array>\n    <integer>1</integer>\n    <true/>\n  </array>",
        },
        .{ setTo("Env.B", .{ .bool = true }), "g></dict>", "g><key>B</key><true/></dict>" },
        .{
            setTo("None.a.b", .{ .int = 1 }),
            "<dict/>",
            "<dict>\n    <key>a</key>\n    <dict>\n      <key>b</key>\n      " ++
                "<integer>1</integer>\n    </dict>\n  </dict>",
        },
        .{ setTo("New", .{ .bool = true }), "<dict/>\n", "<dict/>\n  <key>New</key> <true/>\n" },
        .{
            .{ .unset = "Label" },
            "  <key>Label</key>\n  <string>a &amp; b</string> <!-- its name -->\n",
            "",
        },
        .{ .{ .unset = "Args.1" }, "    <!-- last -->\n    <string>y</string>\n", "" },
        .{ .{ .unset = "Env.A" }, "<key>A</key><string>1</string>", "" },
    }) |case| try expectReplaced(.plist, source, case[0], case[1], case[2]);
    // A comment within what would be replaced, and what a property list cannot hold.
    try expectEdit(.plist, source, setTo("Args", .{ .int = 1 }), null);
    try expectEdit(.plist, source, setTo("Label", .null), null);
    try expectEdit(.plist, source, setTo("Args.7", .{ .int = 1 }), null);
    // The rest of a document may hold what the writer writes as something else.
    try expectEdit(
        .plist,
        "<dict><key>a</key><real>inf</real><key>b</key><true/></dict>",
        setTo("b", .{ .bool = false }),
        "<dict><key>a</key><real>inf</real><key>b</key><false/></dict>",
    );
}

test "CSV: fields and rows change where they are" {
    const source = "name,\"note\"\nAda,\"says \"\"hi\"\"\"\n\nBob,x\n";
    const Case = struct { Edit, []const u8, []const u8 };
    var row: Value = .empty_table;
    defer row.table.deinit(testing.allocator);
    try row.table.put(testing.allocator, "note", .{ .string = "a,b" });
    try row.table.put(testing.allocator, "name", .{ .int = 7 });
    for ([_]Case{
        .{ setTo("0.note", .{ .string = "\"" }), "\"says \"\"hi\"\"\"", "\"\"\"\"" },
        .{ setTo("1.note", .{ .string = "a\nb" }), "Bob,x", "Bob,\"a\nb\"" },
        .{ setTo("1.name", .{ .int = 3 }), "Bob", "3" },
        .{ setTo("1.name", .null), "Bob", "" },
        .{ setTo("0", row), "Ada,\"says \"\"hi\"\"\"", "7,\"a,b\"" },
        .{ setTo("2", row), "Bob,x\n", "Bob,x\n7,\"a,b\"\n" },
        .{ .{ .unset = "1" }, "Bob,x\n", "" },
    }) |case| try expectReplaced(.csv, source, case[0], case[1], case[2]);
    try expectEdit(.csv, source, .{ .unset = "0.note" }, null);
    try expectEdit(.csv, source, setTo("0.new", .{ .int = 1 }), null);
    try expectEdit(.csv, source, setTo("3", row), null);
    try expectEdit(.csv, "a\nx", setTo("0.a", .null), "a\n\"\"");
    const tabbed = setTo("0.b", .{ .string = "x\ty" });
    try expectEdit(.tsv, "a\tb\n1\t2\n", tabbed, "a\tb\n1\t\"x\ty\"\n");
}

/// Expects `change` to replace `old`, which `source` has once, with `new`, and no more; and
/// the same with every line ended by CRLF, and after a byte order mark.
fn expectReplaced(
    format: Format,
    source: []const u8,
    change: Edit,
    old: []const u8,
    new: []const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(1, std.mem.count(u8, source, old));
    const expected = try std.mem.replaceOwned(u8, a, source, old, new);
    errdefer std.debug.print("{t}: \"{s}\" to \"{s}\"\n", .{ format, old, new });
    try expectEdit(format, source, change, expected);
    const bom = "\xEF\xBB\xBF";
    try expectEdit(
        format,
        try std.mem.concat(a, u8, &.{ bom, source }),
        change,
        try std.mem.concat(a, u8, &.{ bom, expected }),
    );
    // A line break within a CSV field is written as it was given.
    if (change == .set and change.set.value == .string and
        std.mem.indexOfScalar(u8, change.set.value.string, '\n') != null) return;
    try expectEdit(
        format,
        try std.mem.replaceOwned(u8, a, source, "\n", "\r\n"),
        change,
        try std.mem.replaceOwned(u8, a, expected, "\n", "\r\n"),
    );
}

test "edits keep a byte order mark" {
    const bom = "\xEF\xBB\xBF";
    try expectEdit(.toml, bom ++ "# c\na = 1\n", setTo("b", .{ .int = 2 }), bom ++ "# c\na = 1\nb = 2\n");
    try expectEdit(.toml, bom ++ "a = 1\n", setTo("a", .{ .int = 2 }), bom ++ "a = 2\n");
    try expectEdit(.json, bom ++ "{\"a\": 1}", setTo("a", .{ .int = 2 }), bom ++ "{\"a\": 2}");
    try expectEdit(.dotenv, bom ++ "A=1\n", setTo("a", .{ .string = "2" }), bom ++ "A=2\n");
    try expectEdit(.ini, bom ++ "a=1\n", setTo("a", .{ .int = 2 }), bom ++ "a=2\n");
    try expectEdit(.yaml, bom ++ "a: 1\n", setTo("b", .{ .int = 2 }), bom ++ "a: 1\nb: 2\n");
    try expectEdit(.toml, bom ++ "[s]\nx = 1\n", setTo("a", .{ .int = 2 }), bom ++ "a = 2\n\n[s]\nx = 1\n");
    try expectEdit(.dotenv, bom, setTo("a", .{ .string = "1" }), bom ++ "A=1\n");
    try expectEdit(.zon, bom ++ ".{ .a = 1 }", setTo("a", .{ .int = 2 }), bom ++ ".{ .a = 2 }");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]Format{ .toml, .dotenv }) |format| {
        const source = if (format == .toml) bom ++ "a   =   1\n" else bom ++ "A=1\n";
        const formatted = (try reformat(arena.allocator(), format, source)).?;
        try testing.expect(std.mem.startsWith(u8, formatted, bom));
    }
}

fn setTo(key: []const u8, value: Value) Edit {
    return .{ .set = .{ .key = key, .value = value } };
}

const toml_source =
    \\# Service configuration.
    \\name = "demo" # shown in logs
    \\
    \\[server]
    \\# Where to listen.
    \\host = 'localhost'
    \\port = 8080 # default
    \\
    \\# Upstreams, in order.
    \\[[upstream]]
    \\url = "http://a"
    \\
    \\[[upstream]]
    \\url = "http://b"
    \\
;

test "TOML: changing a value keeps everything else" {
    try expectEdit(.toml, toml_source, setTo("server.port", .{ .int = 9090 }),
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\port = 9090 # default
        \\
        \\# Upstreams, in order.
        \\[[upstream]]
        \\url = "http://a"
        \\
        \\[[upstream]]
        \\url = "http://b"
        \\
    );
}

test "TOML: a value in an array of tables" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const edited = (try apply(arena.allocator(), .toml, toml_source, setTo(
        "upstream.1.url",
        .{ .string = "http://c" },
    ))).?;
    try testing.expect(std.mem.indexOf(u8, edited, "url = \"http://a\"") != null);
    try testing.expect(std.mem.indexOf(u8, edited, "url = \"http://c\"") != null);
    try testing.expect(std.mem.indexOf(u8, edited, "# Upstreams, in order.") != null);
}

test "TOML: a new key goes into the deepest matching section" {
    try expectEdit(.toml, toml_source, setTo("server.tls.cert", .{ .string = "c.pem" }),
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\port = 8080 # default
        \\tls.cert = "c.pem"
        \\
        \\# Upstreams, in order.
        \\[[upstream]]
        \\url = "http://a"
        \\
        \\[[upstream]]
        \\url = "http://b"
        \\
    );
    try expectEdit(.toml, "# Only a comment.\n", setTo("debug", .{ .bool = true }),
        \\# Only a comment.
        \\debug = true
        \\
    );
    try expectEdit(.toml, "[a]\nx = 1\n", setTo("top", .{ .int = 1 }),
        \\top = 1
        \\
        \\[a]
        \\x = 1
        \\
    );
    try expectEdit(.toml, "a = 1", setTo("b", .{ .int = 2 }), "a = 1\nb = 2\n");
    try expectEdit(.toml, "", setTo("a.\"b.c\"", .{ .int = 2 }), "[a]\n\"b.c\" = 2\n");
}

test "TOML: a nested key nothing starts yet gets its own section, at the end" {
    try expectEdit(.toml, "# Mine.\nroots = [\"/src\"]\n\n", setTo("fetch.concurrency", .{
        .int = 8,
    }), "# Mine.\nroots = [\"/src\"]\n\n[fetch]\nconcurrency = 8\n");
    // Where the table is started already, by a dotted key, the key joins it there.
    const dotted = "fetch.timeout = 1\n";
    const joined = "fetch.timeout = 1\nfetch.concurrency = 8\n";
    try expectEdit(.toml, dotted, setTo("fetch.concurrency", .{ .int = 8 }), joined);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const changes = [_]Edit{
        setTo("roots", .{ .string = "/src" }),
        setTo("fetch.concurrency", .{ .int = 8 }),
        setTo("depth", .{ .int = 2 }),
    };
    const written = (try applyAll(arena.allocator(), .toml, "", &changes)).?;
    try testing.expectEqualStrings(
        \\roots = "/src"
        \\depth = 2
        \\
        \\[fetch]
        \\concurrency = 8
        \\
    , written);
    const bad = [_]Edit{ changes[0], .{ .unset = "missing" } };
    try testing.expectEqual(null, try applyAll(arena.allocator(), .toml, "", &bad));
}

test "TOML: removing a key, a table, and an array of tables" {
    try expectEdit(.toml, toml_source, .{ .unset = "server.port" },
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\
        \\# Upstreams, in order.
        \\[[upstream]]
        \\url = "http://a"
        \\
        \\[[upstream]]
        \\url = "http://b"
        \\
    );
    try expectEdit(.toml, toml_source, .{ .unset = "upstream" },
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\port = 8080 # default
        \\
    );
    try expectEdit(.toml, "a.b = 1\na.c = 2\nd = 3\n", .{ .unset = "a" }, "d = 3\n");
    // A first key and the blank line after it go together, so set then unset is a round trip.
    try expectEdit(.toml, "x = 1\n\n[t]\ny = 2\n", .{ .unset = "x" }, "[t]\ny = 2\n");
}

test "removing takes the comment directly above, and a blank line left over" {
    // The comment block right above a key or a table goes with it; one set apart by a
    // blank line stays.
    try expectEdit(.toml, "a = 1\n\n# About b.\n# More.\nb = 2\nc = 3\n", .{ .unset = "b" },
        \\a = 1
        \\
        \\c = 3
        \\
    );
    try expectEdit(.toml, "a = 1\n\n# Not about b.\n\nb = 2\n", .{ .unset = "b" },
        \\a = 1
        \\
        \\# Not about b.
        \\
    );
    try expectEdit(.toml, "a = 1\n\n# T.\n[t]\nx = 1\n\n[u]\ny = 2\n", .{ .unset = "t" },
        \\a = 1
        \\
        \\[u]
        \\y = 2
        \\
    );
    // A trailing comment is part of its line, not of the next key.
    try expectEdit(.toml, "a = 1 # one\nb = 2\n", .{ .unset = "b" }, "a = 1 # one\n");
    try expectEdit(.toml, "a = 1\r\n\r\n# B.\r\nb = 2\r\n", .{ .unset = "b" }, "a = 1\r\n");
    // The other formats do the same.
    try expectEdit(.yaml, "a: 1\n\n# About b.\nb:\n  c: 2\n\nd: 3\n", .{ .unset = "b" },
        \\a: 1
        \\
        \\d: 3
        \\
    );
    // In YAML, a `#` line indented under a block scalar is its text, not a comment.
    try expectEdit(.yaml, "t: |\n  # text\nb: 1\n", .{ .unset = "b" }, "t: |\n  # text\n");
    try expectEdit(.ini, "; About a.\na = 1\nb = 2\n", .{ .unset = "a" }, "b = 2\n");
    try expectEdit(.zon, ".{\n    // About a.\n    .a = 1,\n    .b = 2,\n}\n", .{ .unset = "a" },
        \\.{
        \\    .b = 2,
        \\}
        \\
    );
    try expectEdit(.jsonc, "{\n  // About a.\n  \"a\": 1,\n  \"b\": 2\n}\n", .{ .unset = "a" },
        \\{
        \\  "b": 2
        \\}
        \\
    );
}

test "TOML: edge cases" {
    // Line breaks stay CRLF, in place and in a line added.
    try expectEdit(.toml, "a = 1\r\nb = 2\r\n", setTo("a", .{ .int = 3 }), "a = 3\r\nb = 2\r\n");
    try expectEdit(.toml, "a = 1\r\n", setTo("b", .{ .int = 2 }), "a = 1\r\nb = 2\r\n");
    try expectEdit(
        .toml,
        "a = 1\r\n\r\n[t]\r\nx = 1\r\n",
        setTo("t.y", .{ .int = 2 }),
        "a = 1\r\n\r\n[t]\r\nx = 1\r\ny = 2\r\n",
    );
    // A literal string stays one when the new text can be.
    try expectEdit(.toml, "host = 'a'\n", setTo("host", .{ .string = "b\\c" }), "host = 'b\\c'\n");
    try expectEdit(
        .toml,
        "host = 'a'\n",
        setTo("host", .{ .string = "it's" }),
        "host = \"it's\"\n",
    );
    try expectEdit(.toml, "host = 'a'\n", setTo("host", .{ .int = 1 }), "host = 1\n");
    // Only the nested key changes, not the root one of the same name.
    try expectEdit(
        .toml,
        "port = 1\n\n[server]\nport = 2\n",
        setTo("server.port", .{ .int = 3 }),
        "port = 1\n\n[server]\nport = 3\n",
    );
    try expectEdit(
        .toml,
        "url = \"a#b\" # c\n",
        setTo("url", .{ .string = "x#y" }),
        "url = \"x#y\" # c\n",
    );
    // A commented-out key is not the key.
    try expectEdit(.toml, "# port = 1\n", setTo("port", .{ .int = 2 }), "# port = 1\nport = 2\n");
    // A root key added before a table does not double the blank line.
    try expectEdit(
        .toml,
        "a = 1\n\n[t]\nx = 1\n",
        setTo("b", .{ .int = 2 }),
        "a = 1\nb = 2\n\n[t]\nx = 1\n",
    );
    try expectEdit(
        .toml,
        "# Top.\n\n[t]\nx = 1\n",
        setTo("b", .{ .int = 2 }),
        "# Top.\n\nb = 2\n\n[t]\nx = 1\n",
    );
    // A comment right above the first table stays with it.
    try expectEdit(
        .toml,
        "# T.\n[t]\nx = 1\n",
        setTo("b", .{ .int = 2 }),
        "b = 2\n\n# T.\n[t]\nx = 1\n",
    );
}

test "YAML: single quotes stay, CRLF stays" {
    try expectEdit(.yaml, "a: 'x'\n", setTo("a", .{ .string = "y z" }), "a: 'y z'\n");
    try expectEdit(.yaml, "a: 1\r\n", setTo("b", .{ .int = 2 }), "a: 1\r\nb: 2\r\n");
}

test "TOML: what cannot be done in place returns null" {
    // A key inside an inline table or array.
    try expectEdit(.toml, "p = { x = 1 }\n", setTo("p.x", .{ .int = 2 }), null);
    try expectEdit(.toml, "t = [1, 2]\n", setTo("t.0", .{ .int = 5 }), null);
    // TOML has no null.
    try expectEdit(.toml, "a = 1\n", setTo("a", .null), null);
    // Not there to remove; not valid TOML to begin with.
    try expectEdit(.toml, "a = 1\n", .{ .unset = "b" }, null);
    try expectEdit(.toml, "a = \n", setTo("a", .{ .int = 1 }), null);
}

test "dotenv: set and unset in place" {
    const source =
        \\# Database.
        \\export DB__HOST=localhost # local only
        \\DB__PORT="5432"
        \\
        \\DEBUG=true
        \\
    ;
    try expectEdit(.dotenv, source, setTo("db.port", .{ .int = 6543 }),
        \\# Database.
        \\export DB__HOST=localhost # local only
        \\DB__PORT=6543
        \\
        \\DEBUG=true
        \\
    );
    try expectEdit(.dotenv, source, setTo("db.user", .{ .string = "ann lee" }),
        \\# Database.
        \\export DB__HOST=localhost # local only
        \\DB__PORT="5432"
        \\
        \\DEBUG=true
        \\DB__USER="ann lee"
        \\
    );
    // The comment above goes with them, and the blank line after, at the start.
    try expectEdit(.dotenv, source, .{ .unset = "db" }, "DEBUG=true\n");
    try expectEdit(.dotenv, "A=1\nA=2\n", setTo("a", .{ .int = 3 }), "A=1\nA=3\n");
    try expectEdit(.dotenv, "A=1", setTo("b", .{ .int = 2 }), "A=1\nB=2\n");
    // A variable by its own name.
    try expectEdit(.dotenv, "A=1\n", setTo("A", .{ .int = 2 }), "A=2\n");
    try expectEdit(.dotenv, "A=1\nB=2\n", .{ .unset = "A" }, "B=2\n");
    try expectEdit(.dotenv, "A__B=1\n", setTo("A__B", .{ .int = 2 }), "A__B=2\n");
}

test "dotenv: what cannot be done in place returns null" {
    // A later value expands the one being changed.
    // A name no shell takes stays as it is; a new one is written as a shell takes it.
    try expectEdit(.dotenv, "X-Y=1\n", setTo("a-b", .{ .int = 2 }), "X-Y=1\nA_B=2\n");
    try expectEdit(.dotenv, "X-Y=1\nX_Y=2\n", setTo("x-y", .{ .int = 3 }), "X-Y=3\nX_Y=2\n");
    try expectEdit(.dotenv, "A=1\nB=${A}\n", setTo("a", .{ .int = 2 }), null);
    try expectEdit(.dotenv, "A=1\n", setTo("x.\"y.z\"", .{ .int = 2 }), null);
}

test "ZON: change, add, and remove, keeping comments and style" {
    const source =
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 8080,
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    ;
    try expectEdit(.zon, source, setTo("server.port", .{ .int = 9090 }),
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 9090,
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    );
    try expectEdit(.zon, source, setTo("server.tls.cert", .{ .string = "c.pem" }),
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 8080,
        \\        .tls = .{ .cert = "c.pem" },
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    );
    try expectEdit(.zon, source, .{ .unset = "server.host" },
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .port = 8080,
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    );
    const added = ".{ .a = 1, .b = true }\n";
    try expectEdit(.zon, ".{ .a = 1 }\n", setTo("b", .{ .bool = true }), added);
    try expectEdit(.zon, ".{ .a = 1, .b = 2 }\n", .{ .unset = "a" }, ".{ .b = 2 }\n");
    try expectEdit(.zon, ".{}\n", setTo("a", .{ .int = 1 }), ".{ .a = 1 }\n");
    try expectEdit(.zon, ".{ .@\"a b\" = 1 }", setTo("a b", .{ .int = 2 }), ".{ .@\"a b\" = 2 }");
}

test "JSON: change, add, and remove, keeping layout" {
    const source =
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    ;
    try expectEdit(.json, source, setTo("server.port", .{ .int = 2 }),
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 2},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, source, setTo("debug", .{ .bool = true }),
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1},
        \\  "tags": [{"x": 1}],
        \\  "debug": true
        \\}
        \\
    );
    try expectEdit(.json, source, setTo("server.tls.on", .{ .bool = true }),
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1, "tls": {"on": true}},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, source, .{ .unset = "tags" },
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1}
        \\}
        \\
    );
    try expectEdit(.json, source, .{ .unset = "server.port" },
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a"},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, source, .{ .unset = "name" },
        \\{
        \\  "server": {"host": "a", "port": 1},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, "{}", setTo("a", .{ .int = 1 }), "{\"a\": 1}");
    try expectEdit(.json, "{\"a\": 1}", .{ .unset = "a" }, "{}");
    try expectEdit(
        .json,
        "{\"a\": 1, \"a\": 2}",
        setTo("a", .{ .int = 3 }),
        "{\"a\": 1, \"a\": 3}",
    );
    // Inside an array, or below a scalar, is not done in place.
    try expectEdit(.json, source, setTo("tags.0.x", .{ .int = 2 }), null);
    try expectEdit(.json, "[1]", setTo("a", .{ .int = 1 }), null);
}

test "JSON with comments: comments and trailing commas stay" {
    const source =
        \\// Settings.
        \\{
        \\  "a": 1, // one
        \\  /* two */ "b": 2,
        \\}
        \\
    ;
    try expectEdit(.jsonc, source, setTo("b", .{ .int = 3 }),
        \\// Settings.
        \\{
        \\  "a": 1, // one
        \\  /* two */ "b": 3,
        \\}
        \\
    );
    try expectEdit(.jsonc, source, setTo("c", .{ .string = "x" }),
        \\// Settings.
        \\{
        \\  "a": 1, // one
        \\  /* two */ "b": 2,
        \\  "c": "x",
        \\}
        \\
    );
    try expectEdit(.jsonc, source, .{ .unset = "a" },
        \\// Settings.
        \\{
        \\  /* two */ "b": 2,
        \\}
        \\
    );
    const no_trailing =
        \\{
        \\  "a": 1 // one
        \\}
        \\
    ;
    try expectEdit(.jsonc, "{\n  \"a\": 1,\n  \"b\": 2 // two\n}\n", .{ .unset = "b" },
        \\{
        \\  "a": 1
        \\}
        \\
    );
    try expectEdit(.jsonc, no_trailing, setTo("b", .{ .int = 2 }),
        \\{
        \\  "a": 1, // one
        \\  "b": 2
        \\}
        \\
    );
}

test "INI: change, add, and remove, keeping comments" {
    const source =
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    ;
    try expectEdit(.ini, source, setTo("server.host", .{ .string = "b;c" }),
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = "b;c"   ; the host
        \\port: 1
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, source, setTo("server.workers", .{ .int = 4 }),
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\workers = 4
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, source, setTo("debug", .{ .bool = true }),
        \\; Service.
        \\name = demo
        \\debug = true
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, source, setTo("log.level", .{ .string = "info" }), source ++
        \\
        \\[log]
        \\level = info
        \\
    );
    try expectEdit(.ini, source, .{ .unset = "server.tls" },
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\
    );
    try expectEdit(.ini, source, .{ .unset = "server.port" },
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, "[a]\n", setTo("b", .{ .int = 1 }), "b = 1\n\n[a]\n");
    try expectEdit(.ini, "a = 1\n", setTo("b", .empty_table), null);
}

const yaml_source =
    \\# Service.
    \\name: demo # shown in logs
    \\
    \\server:
    \\  # Where to listen.
    \\  host: localhost
    \\  port: 8080
    \\
    \\# Upstreams.
    \\upstreams:
    \\  - url: http://a
    \\    weight: 1
    \\  - url: http://b
    \\
;

test "YAML: change, add, and remove, keeping comments" {
    try expectEdit(.yaml, yaml_source, setTo("server.port", .{ .int = 9090 }),
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\server:
        \\  # Where to listen.
        \\  host: localhost
        \\  port: 9090
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\
    );
    try expectEdit(.yaml, yaml_source, setTo("server.tls.cert", .{ .string = "c.pem" }),
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\server:
        \\  # Where to listen.
        \\  host: localhost
        \\  port: 8080
        \\  tls:
        \\    cert: c.pem
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\
    );
    try expectEdit(.yaml, yaml_source, setTo("upstreams.1.weight", .{ .int = 2 }),
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\server:
        \\  # Where to listen.
        \\  host: localhost
        \\  port: 8080
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\    weight: 2
        \\
    );
    try expectEdit(.yaml, yaml_source, .{ .unset = "server" },
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\
    );
    try expectEdit(.yaml, "a: 1", setTo("b", .{ .string = "two words" }), "a: 1\nb: two words\n");
    try expectEdit(.yaml, "", setTo("a.b", .{ .bool = true }), "a:\n  b: true\n");
    // A block value cannot be replaced in place: the caller rewrites the file.
    try expectEdit(.yaml, "a:\n  b: 1\n", setTo("a", .{ .int = 2 }), null);
    try expectEdit(.yaml, "t: |\n  text\n", setTo("t", .{ .int = 2 }), null);
}

fn expectReformat(format: Format, source: []const u8, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const formatted = try reformat(arena.allocator(), format, source);
    if (expected) |text| {
        try testing.expectEqualStrings(text, formatted orelse return error.TestExpectedFormat);
    } else {
        try testing.expectEqual(null, formatted);
    }
}

test "TOML date-like strings stay strings, and date-times stay bare" {
    try expectReformat(
        .toml,
        "s   =   \"2024-01-01\"\nd = 2024-01-01\nl = [ '07:32:00', 1979-05-27 ]\nn   =   1\n",
        "s = \"2024-01-01\"\nd = 2024-01-01\nl = [\"07:32:00\", 1979-05-27]\nn = 1\n",
    );
    try expectEdit(.toml, "s = \"2024-01-01\"\n", setTo("s", .{ .string = "2025-02-02" }), "s = \"2025-02-02\"\n");
    try expectEdit(.toml, "d = 2024-01-01\n", setTo("d", .{ .datetime = "2025-02-02" }), "d = 2025-02-02\n");
    // The value's kind decides, not the text it replaces: a string is quoted.
    try expectEdit(.toml, "d = 2024-01-01\n", setTo("d", .{ .string = "2025-02-02" }), "d = \"2025-02-02\"\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sorted = (try sort(arena.allocator(), .toml, "s = \"2024-01-01\"\na = 1\n")).?;
    try testing.expectEqualStrings("a = 1\ns = \"2024-01-01\"\n", sorted);
}

test "a date-time is set in every format" {
    const day: Value = .{ .datetime = "2024-01-01" };
    try expectEdit(.toml, "a = 1\n", setTo("d", day), "a = 1\nd = 2024-01-01\n");
    try expectEdit(.json, "{\"a\": 1}\n", setTo("d", day), "{\"a\": 1, \"d\": \"2024-01-01\"}\n");
    try expectEdit(.yaml, "a: 1\n", setTo("d", day), "a: 1\nd: 2024-01-01\n");
    try expectEdit(.zon, ".{ .a = 1 }\n", setTo("d", day), ".{ .a = 1, .d = \"2024-01-01\" }\n");
    try expectEdit(.dotenv, "A=1\n", setTo("d", day), "A=1\nD=2024-01-01\n");
    try expectEdit(.ini, "a = 1\n", setTo("d", day), "a = 1\nd = 2024-01-01\n");
}

test "reformat TOML keeps comments" {
    try expectReformat(.toml,
        \\
        \\
        \\# Service.
        \\name='demo'   # shown in logs
        \\   port=0x1F
        \\
        \\
        \\
        \\[ server ]
        \\  # Where.
        \\  host   =   "h"
        \\tls . cert = "c"
        \\[[ upstream ]]
        \\url="a"
        \\[[upstream]]
        \\url="b"
        \\
    ,
        \\# Service.
        \\name = "demo" # shown in logs
        \\port = 31
        \\
        \\[server]
        \\# Where.
        \\host = "h"
        \\tls.cert = "c"
        \\
        \\[[upstream]]
        \\url = "a"
        \\
        \\[[upstream]]
        \\url = "b"
        \\
    );
    // A comment inside a multi-line array has nowhere to go.
    try expectReformat(.toml, "a = [\n  1, # one\n  2,\n]\n", null);
}

test "reformat TOML keeps a comment directly above a table there" {
    try expectReformat(.toml, "a = 1\n# The table.\n[t]\nx = 1\n# Apart.\n\n[u]\n",
        \\a = 1
        \\
        \\# The table.
        \\[t]
        \\x = 1
        \\# Apart.
        \\
        \\[u]
        \\
    );
}

fn expectSort(source: []const u8, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sorted = try sort(arena.allocator(), .toml, source);
    if (expected) |text| {
        try testing.expectEqualStrings(text, sorted orelse return error.TestExpectedSort);
    } else {
        try testing.expectEqual(null, sorted);
    }
}

test "sort TOML keeps comments with their keys and tables" {
    try expectSort(
        \\# The file.
        \\
        \\zeta = 1 # last
        \\# About alpha.
        \\alpha = { y = 1, x = 2 }
        \\
        \\# A group of its own.
        \\b = 2
        \\a = 1
        \\
        \\# Upstreams.
        \\[[upstream]]
        \\url = "b"
        \\
        \\[[upstream]]
        \\url = "a"
        \\
        \\[server]
        \\port = 1
        \\# The host.
        \\host = "h"
        \\
    ,
        \\# The file.
        \\
        \\# About alpha.
        \\alpha = { x = 2, y = 1 }
        \\zeta = 1 # last
        \\
        \\# A group of its own.
        \\a = 1
        \\b = 2
        \\
        \\[server]
        \\# The host.
        \\host = "h"
        \\port = 1
        \\
        \\# Upstreams.
        \\[[upstream]]
        \\url = "b"
        \\
        \\[[upstream]]
        \\url = "a"
        \\
    );
    // Arrays of tables keep their order, ten after two.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    for (0..11) |i| try source.print(testing.allocator, "[[a]]\nn = {d}\n\n", .{i});
    source.items.len -= 1;
    try expectSort(source.items, source.items);
    try expectSort("b = 1\na = [\n  1, # one\n]\n", null);
}

test "reformat ZON is zig fmt" {
    try expectReformat(.zon, ".{ // note\n.a=1,\n    .b = .{1,2},}\n",
        \\.{ // note
        \\    .a = 1,
        \\    .b = .{ 1, 2 },
        \\}
        \\
    );
}

test "reformat YAML keeps comments beside their entries" {
    try expectReformat(.yaml,
        \\---
        \\# The service.
        \\name:   demo   # its name
        \\
        \\
        \\server:     # where it listens
        \\    # The host.
        \\    host: 'a'
        \\    port: 1
        \\tags:
        \\    - x
        \\    - "y"
        \\servers:
        \\  - name: one  # first
        \\    # Its port.
        \\    port: 2
        \\# The end.
        \\
    ,
        \\---
        \\# The service.
        \\name: demo # its name
        \\
        \\server: # where it listens
        \\  # The host.
        \\  host: a
        \\  port: 1
        \\tags:
        \\  - x
        \\  - y
        \\servers:
        \\  - name: one # first
        \\    # Its port.
        \\    port: 2
        \\# The end.
        \\
    );
    // A block scalar's lines are its value, even one that starts with `#`.
    try expectReformat(
        .yaml,
        "text: |  # kept\n  # not a comment\n  line\nnext: 1\n",
        "text: \"# not a comment\\nline\\n\" # kept\nnext: 1\n",
    );
    // Sequence items keep the comments before and after them.
    try expectReformat(
        .yaml,
        "list:\n  # first\n  - a   # one\n  - 'b c' # two\n  - - -4\n",
        "list:\n  # first\n  - a # one\n  - b c # two\n  - - -4\n",
    );
    // What cannot keep its comments in place is declined.
    try expectReformat(.yaml, "list: [a, b] # flow\nmore:\n  - x # item\n", null);
    try expectReformat(.yaml, "list:\n  - |\n    text\n", null);
    try expectReformat(.yaml, "flow: [a,\n  b]\n", null);
    try expectReformat(.yaml, "# only a comment\n", null);
    // Found by the fuzzer: a negative number in a sequence is a scalar, not an indicator.
    try expectReformat(.yaml, "counts: [3, -4]\n", "counts:\n  - 3\n  - -4\n");
    try expectReformat(.yaml, "\"a\\\"b\": # c\n  - 1\n", "a\"b: # c\n  - 1\n");
    // And a `#` inside a key starts no comment, so what this writes reformats again.
    try expectReformat(.yaml, "c#ounts:\n  - 3 # c\n", "c#ounts:\n  - 3 # c\n");
}

test "reformat dotenv keeps comments and values" {
    try expectReformat(.dotenv, "\n# db\n  DB__HOST = h # local\n\n\n\nexport  A=${DB__HOST}\n",
        \\# db
        \\DB__HOST=h # local
        \\
        \\export A=${DB__HOST}
        \\
    );
}

fn expectRename(
    format: Format,
    source: []const u8,
    from: []const u8,
    to: []const u8,
    expected: ?[]const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const actual = try rename(arena.allocator(), format, source, from, to);
    if (expected) |text| {
        try testing.expectEqualStrings(text, actual orelse return error.Declined);
    } else if (actual) |text| {
        std.debug.print("expected a refusal, found:\n{s}\n", .{text});
        return error.TestExpectedEqual;
    }
}

test "rename rewrites the key where it is" {
    try expectRename(
        .toml,
        "# top\nport  =  80 # why\n[a]\nb.c = 1\n[a.b.d]\nx = 1\n[[a.b.e]]\ny = 1\n",
        "a.b",
        "a.\"n w\"",
        "# top\nport  =  80 # why\n[a]\n\"n w\".c = 1\n[a.\"n w\".d]\nx = 1\n" ++
            "[[a.\"n w\".e]]\ny = 1\n",
    );
    try expectRename(
        .toml,
        "# all\n[ log ] # l\nlevel = 1\n",
        "log",
        "sys.log",
        "# all\n[ sys.log ] # l\nlevel = 1\n",
    );
    // Before any header, a dotted key does.
    try expectRename(.toml, "port = 80 # c\n", "port", "server.port", "server.port = 80 # c\n");
    try expectRename(.yaml, "# n\nport:   80  # w\nz: 1\n", "port", "p", "# n\np:   80  # w\nz: 1\n");
    try expectRename(.yaml, "a:\n  # n\n  'b': [1]\n", "a.b", "a.c", "a:\n  # n\n  c: [1]\n");
    try expectRename(.json, "{ \"a\": {\"b\" : 1} }", "a.b", "a.c", "{ \"a\": {\"c\" : 1} }");
    try expectRename(
        .jsonc,
        "{\n  // n\n  \"a\": 1, // w\n}\n",
        "a",
        "b",
        "{\n  // n\n  \"b\": 1, // w\n}\n",
    );
    try expectRename(
        .zon,
        ".{\n    // n\n    .a = 1, // w\n}\n",
        "a",
        "b c",
        ".{\n    // n\n    .@\"b c\" = 1, // w\n}\n",
    );
    try expectRename(.ini, "; n\n[a]\nb = 1\n", "a.b", "a.c", "; n\n[a]\nc = 1\n");
    try expectRename(.ini, "; n\n[a]\nb = 1\n", "a", "x", "; n\n[x]\nb = 1\n");
    try expectRename(
        .dotenv,
        "# n\nexport PORT=80 # w\n",
        "port",
        "server.port",
        "# n\nexport SERVER__PORT=80 # w\n",
    );
    try expectRename(.kdl, "// n\nport 80 // w\n", "port", "p", "// n\np 80 // w\n");
    try expectRename(.hcl, "# n\nport = 80 # w\n", "port", "p", "# n\np = 80 # w\n");
    // Windows' line endings and a byte order mark stay.
    const bom = "\xef\xbb\xbf";
    try expectRename(.yaml, bom ++ "a: 1\r\nb: 2\r\n", "a", "c", bom ++ "c: 1\r\nb: 2\r\n");
}

test "rename to another table takes the comments along" {
    try expectRename(
        .toml,
        "# p\n# q\nport = 80 # c\n\n[server]\nhost = 'h'\n",
        "port",
        "server.port",
        "[server]\nhost = 'h'\n# p\n# q\nport = 80 # c\n",
    );
    try expectRename(
        .yaml,
        "# p\nport: 80 # c\nserver:\n  host: h\n",
        "port",
        "server.port",
        "server:\n  host: h\n  # p\n  port: 80 # c\n",
    );
    try expectRename(
        .jsonc,
        "{\n  // p\n  \"port\": 80, // c\n  \"server\": {\n    \"host\": \"h\"\n  }\n}\n",
        "port",
        "server.port",
        "{\n  \"server\": {\n    \"host\": \"h\",\n    // p\n    \"port\": 80 // c\n  }\n}\n",
    );
}

test "rename refuses a key that is not there, and one that is" {
    try expectRename(.toml, "a = 1\n", "b", "c", null);
    try expectRename(.toml, "a = 1\nb = 2\n", "a", "b", null);
    try expectRename(.toml, "a = 1\nb = 2\n", "a", "b.c", null);
    try expectRename(.toml, "a = ", "a", "b", null);
    try expectRename(.csv, "a,b\n1,2\n", "0.a", "0.c", null);
}
