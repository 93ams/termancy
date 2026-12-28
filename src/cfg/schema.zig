//! JSON Schema (draft-07): `build` and `write` make one for a configuration struct, and
//! `validate` checks an untyped tree against one.
//!
//! Field types map to schema types, under the keys a settings type (`cfg.settings`) gives
//! them; defaults, the specs' help text (`description`), secrets (`writeOnly`),
//! deprecations (`deprecated`, from a later draft, and the `deprecationMessage` editors
//! show), and the built-in checks (`.min`, `.max`, `.minLen`, `.maxLen`, `.oneOf`, `.glob`)
//! are carried over; checks of your own are not. A choice is `oneOf` its variants' names
//! and one-key objects. A field with no default and a non-optional type is `required`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const Table = @import("value.zig").Table;
const Array = @import("value.zig").Array;
const decoding = @import("decode.zig");
const json = @import("json.zig");
const Diagnostic = @import("Diagnostic.zig");
const path = @import("path.zig");
const Format = @import("format.zig").Format;
const field = @import("field");
const settings_ = @import("settings.zig");
const namesMatch = @import("locate.zig").namesMatch;

/// The root key with which a JSON file names its schema, for editors: not a setting.
/// `Config` drops it on loading, and decoding, `validate`, and `infer` pass over it, when
/// it holds a string.
/// Experimental: see docs/stability.md.
pub const reference_key = "$schema";

/// The keyword under which `build` gives a value's environment variable: a place's `.env`.
/// Experimental: see docs/stability.md.
pub const env_key = "x-env";

/// The JSON Schema draft the schemas follow.
pub const draft = "http://json-schema.org/draft-07/schema#";

/// Builds the schema for the settings type `X` (or a plain struct) as a tree in `arena`.
pub fn build(comptime X: type, arena: Allocator) decoding.EncodeError!Value {
    const Set = settings_.Of(X);
    var root = try node(Set.Type, Set.Specs, Set.root, arena);
    try root.table.put(arena, "$schema", .{ .string = draft });
    // Put `$schema` first, where readers expect it.
    const last = root.table.count() - 1;
    var reordered: Table = .empty;
    try reordered.put(arena, root.table.keys()[last], root.table.values()[last]);
    for (root.table.keys()[0..last], root.table.values()[0..last]) |k, v| {
        try reordered.put(arena, k, v);
    }
    return .{ .table = reordered };
}

/// Writes the schema for the settings type `X` (or a plain struct) as indented JSON.
pub fn write(
    comptime X: type,
    arena: Allocator,
    writer: *std.Io.Writer,
) (json.WriteError || Allocator.Error)!void {
    const tree = build(X, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unrepresentable => return error.Unrepresentable,
    };
    try json.write(writer, tree, .{});
}

fn node(
    comptime T: type,
    comptime S: type,
    comptime place: anytype,
    arena: Allocator,
) decoding.EncodeError!Value {
    var out: Table = .empty;
    if (T == Value) return .{ .table = out };
    if (comptime settings_.isChoice(T)) return choiceNode(T, S, place, arena);
    if (comptime decoding.hasParse(T)) {
        try out.put(arena, "type", .{ .string = "string" });
        try out.put(
            arena,
            "description",
            .{ .string = "text accepted by " ++ @typeName(T) ++ ".parse" },
        );
        return .{ .table = out };
    }
    switch (@typeInfo(T)) {
        .optional => |o| return node(o.child, S, place, arena),
        .bool => try out.put(arena, "type", .{ .string = "boolean" }),
        .int => {
            try out.put(arena, "type", .{ .string = "integer" });
            // Bounds an `i64` cannot hold are left out rather than failing the schema.
            if (std.math.minInt(T) >= std.math.minInt(i64)) {
                try out.put(arena, "minimum", try decoding.encode(arena, std.math.minInt(T)));
            }
            if (std.math.maxInt(T) <= std.math.maxInt(i64)) {
                try out.put(arena, "maximum", try decoding.encode(arena, std.math.maxInt(T)));
            }
        },
        .float => try out.put(arena, "type", .{ .string = "number" }),
        .@"enum" => |e| {
            try out.put(arena, "type", .{ .string = "string" });
            var names: Array = .empty;
            for (e.field_names) |name| try names.append(arena, .{ .string = name });
            try out.put(arena, "enum", .{ .array = names });
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("no schema for " ++ @typeName(T));
            if (p.child == u8) {
                try out.put(arena, "type", .{ .string = "string" });
            } else {
                try out.put(arena, "type", .{ .string = "array" });
                const item_place = comptime if (settings_.isTable(field.Unwrap(p.child)) and
                    @hasField(@TypeOf(place), "fields"))
                    settings_.Place(p.child){ .fields = place.fields }
                else
                    settings_.Place(p.child){};
                try out.put(arena, "items", try node(p.child, S, item_place, arena));
            }
        },
        .@"struct" => return object(T, S, place, arena),
        else => @compileError("no schema for " ++ @typeName(T)),
    }
    return .{ .table = out };
}

fn object(
    comptime T: type,
    comptime S: type,
    comptime place: anytype,
    arena: Allocator,
) decoding.EncodeError!Value {
    const info = @typeInfo(T).@"struct";
    const spec = comptime S.of(T);
    var properties: Table = .empty;
    var required: Array = .empty;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        const field_place = @field(place.fields, name);
        const field_spec = @field(spec.fields, name);
        const key = comptime settings_.keyOf(field_place, name);
        var property = try node(Field, S, field_place, arena);
        try describe(field_spec, arena, &property);
        if (comptime @hasField(@TypeOf(field_place), "env")) if (field_place.env) |variable| {
            try property.table.put(arena, env_key, .{ .string = variable });
        };
        if (attrs.default_value_ptr) |ptr| {
            const default = @as(*const Field, @ptrCast(@alignCast(ptr))).*;
            const encoded = try decoding.encodeAs(
                settings_.settings(Field, S, .{}),
                arena,
                default,
            );
            if (encoded != .null) try property.table.put(arena, "default", encoded);
        } else if (@typeInfo(Field) != .optional and !settings_.isTable(Field)) {
            try required.append(arena, .{ .string = key });
        }
        try properties.put(arena, key, property);
    }
    var out: Table = .empty;
    try out.put(arena, "type", .{ .string = "object" });
    try out.put(arena, "properties", .{ .table = properties });
    if (required.items.len > 0) try out.put(arena, "required", .{ .array = required });
    return .{ .table = out };
}

/// A choice: the name of a variant, or an object with one key naming it.
fn choiceNode(
    comptime U: type,
    comptime S: type,
    comptime place: anytype,
    arena: Allocator,
) decoding.EncodeError!Value {
    const spec = comptime S.of(U);
    var alternatives: Array = .empty;
    var names: Array = .empty;
    inline for (comptime field.fieldNames(U), comptime field.fieldTypes(U)) |name, P| {
        const variant_place = @field(place.variants, name);
        const key = comptime settings_.keyOf(variant_place, name);
        try names.append(arena, .{ .string = key });
        if (P != void) {
            var payload = try node(P, S, variant_place, arena);
            try describe(@field(spec.fields, name), arena, &payload);
            var properties: Table = .empty;
            try properties.put(arena, key, payload);
            var wrapped: Table = .empty;
            try wrapped.put(arena, "type", .{ .string = "object" });
            try wrapped.put(arena, "properties", .{ .table = properties });
            var only: Array = .empty;
            try only.append(arena, .{ .string = key });
            try wrapped.put(arena, "required", .{ .array = only });
            try wrapped.put(arena, "additionalProperties", .{ .bool = false });
            try alternatives.append(arena, .{ .table = wrapped });
        }
    }
    var by_name: Table = .empty;
    try by_name.put(arena, "type", .{ .string = "string" });
    try by_name.put(arena, "enum", .{ .array = names });
    try alternatives.insert(arena, 0, .{ .table = by_name });
    var out: Table = .empty;
    try out.put(arena, "oneOf", .{ .array = alternatives });
    return .{ .table = out };
}

/// A field's spec in its schema: help, secrecy, deprecation, and built-in checks.
fn describe(comptime spec: anytype, arena: Allocator, property: *Value) decoding.EncodeError!void {
    if (spec.help.len > 0) try property.table.put(arena, "description", .{ .string = spec.help });
    if (spec.secret) try property.table.put(arena, "writeOnly", .{ .bool = true });
    if (spec.deprecated) |reason| {
        try property.table.put(arena, "deprecated", .{ .bool = true });
        try property.table.put(arena, "deprecationMessage", .{ .string = reason });
    }
    inline for (spec.checks) |c| if (c.about) |about| try constrain(about, arena, property);
    // `.each` bounds a list's elements: its `items`.
    if (spec.each.len > 0) if (property.table.getPtr("items")) |items| {
        inline for (spec.each) |c| if (c.about) |about| try constrain(about, arena, items);
    };
}

/// A bound as it is written: `1` rather than `1.0` when it is whole.
fn boundValue(bound: f64) Value {
    const whole = @floor(bound) == bound and @abs(bound) <= 1 << 53;
    return if (whole) .{ .int = @intFromFloat(bound) } else .{ .float = bound };
}

/// Adds a built-in check to a schema.
fn constrain(about: field.About, arena: Allocator, target: *Value) decoding.EncodeError!void {
    switch (about) {
        .min => |b| if (b.number) |n| try target.table.put(arena, "minimum", boundValue(n)),
        .max => |b| if (b.number) |n| try target.table.put(arena, "maximum", boundValue(n)),
        .min_len => |n| try target.table.put(arena, if (target.table.get("type") != null and
            std.mem.eql(
                u8,
                target.table.get("type").?.string,
                "array",
            )) "minItems" else "minLength", .{ .int = @intCast(n) }),
        .max_len => |n| try target.table.put(arena, if (target.table.get("type") != null and
            std.mem.eql(
                u8,
                target.table.get("type").?.string,
                "array",
            )) "maxItems" else "maxLength", .{ .int = @intCast(n) }),
        .one_of => |choices| try target.table.put(
            arena,
            "enum",
            try decoding.encode(arena, choices),
        ),
        .glob => |pattern| try target.table.put(
            arena,
            "pattern",
            .{ .string = try globRegex(arena, pattern) },
        ),
    }
}

/// The regular expression a glob means: anchored, `*` as `.*`, `?` as `.`.
fn globRegex(arena: Allocator, glob: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '^');
    for (glob) |c| switch (c) {
        '*' => try out.appendSlice(arena, ".*"),
        '?' => try out.append(arena, '.'),
        '.', '+', '(', ')', '[', ']', '{', '}', '^', '$', '|', '\\' => {
            try out.append(arena, '\\');
            try out.append(arena, c);
        },
        else => try out.append(arena, c),
    };
    try out.append(arena, '$');
    return out.items;
}

/// The glob a regular expression written by `globRegex` came from, or null for any other
/// expression: `validate` checks only patterns it can read.
fn regexGlob(arena: Allocator, regex: []const u8) Allocator.Error!?[]const u8 {
    if (regex.len < 2 or regex[0] != '^' or regex[regex.len - 1] != '$') return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    const end = regex.len - 1;
    while (i < end) : (i += 1) {
        const c = regex[i];
        if (c == '\\') {
            i += 1;
            if (i >= end) return null;
            if (regex[i] == '*' or regex[i] == '?') return null; // A glob cannot spell them.
            try out.append(arena, regex[i]);
        } else if (c == '.') {
            if (i + 1 < end and regex[i + 1] == '*') {
                try out.append(arena, '*');
                i += 1;
            } else {
                try out.append(arena, '?');
            }
        } else if (std.mem.indexOfScalar(u8, "+()[]{}^$|*?", c) != null) {
            return null;
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

/// Whether an entry of a document's root is its schema reference.
/// Experimental: see docs/stability.md.
pub fn isReference(key: []const u8, value: Value) bool {
    return value == .string and std.mem.eql(u8, key, reference_key);
}

/// The schema `source` names for editors, as written there: after `#:schema` in TOML and
/// `# yaml-language-server: $schema=` in YAML, both among the comments the file starts
/// with, or as its root key `$schema` (JSON's way, read in every format). Text that does
/// not parse still names it, but for a key outside JSON. A path is relative to the file.
/// Experimental: see docs/stability.md.
pub fn reference(
    arena: Allocator,
    format: Format,
    source: []const u8,
) Allocator.Error!?[]const u8 {
    switch (format) {
        .toml, .yaml => {
            const start = @import("format.zig").bomLength(source);
            var lines = std.mem.splitScalar(u8, source[start..], '\n');
            while (lines.next()) |raw| {
                const line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0 or std.mem.eql(u8, line, "---")) continue;
                if (line[0] != '#') break;
                if (commentReference(format, line)) |name| return name;
            }
        },
        .json, .jsonc => return json.rootString(arena, source, reference_key),
        else => {},
    }
    const tree = format.parse(arena, source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return null,
    };
    if (tree != .table) return null;
    const value = tree.table.get(reference_key) orelse return null;
    return if (value == .string) value.string else null;
}

/// The schema a comment line names, as `reference` reads them.
fn commentReference(format: Format, line: []const u8) ?[]const u8 {
    if (format == .toml) {
        const rest = std.mem.cutPrefix(u8, line, "#:schema") orelse return null;
        if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return null;
        const name = std.mem.trim(u8, rest, " \t");
        return if (name.len > 0) name else null;
    }
    const comment = std.mem.trimStart(u8, line[1..], " \t");
    const rest = std.mem.cutPrefix(u8, comment, "yaml-language-server") orelse return null;
    const modeline = std.mem.trimStart(u8, rest, " \t");
    if (!std.mem.startsWith(u8, modeline, ":")) return null;
    var words = std.mem.tokenizeAny(u8, modeline[1..], " \t");
    while (words.next()) |word| {
        const name = std.mem.cutPrefix(u8, word, "$schema=") orelse continue;
        if (name.len > 0) return name;
    }
    return null;
}

/// Writes the comment that names a file's schema for editors: the first line of a TOML or
/// YAML file, and nothing in the other formats (in JSON the reference is a key). Spaces
/// are written `%20`, as neither comment can hold them; a control character is
/// `error.Unrepresentable`.
/// Experimental: see docs/stability.md.
pub fn writeReference(
    writer: *std.Io.Writer,
    format: Format,
    name: []const u8,
) json.WriteError!void {
    for (name) |c| if (std.ascii.isControl(c)) return error.Unrepresentable;
    switch (format) {
        .toml => try writer.writeAll("#:schema "),
        .yaml => try writer.writeAll("# yaml-language-server: $schema="),
        else => return,
    }
    for (name) |c| {
        if (c == ' ') try writer.writeAll("%20") else try writer.writeByte(c);
    }
    // Apart from the first key in TOML, whose own comments go with it when keys are sorted.
    try writer.writeAll(if (format == .toml) "\n\n" else "\n");
}

/// What `writeStarter` adds to the values.
/// Experimental: see docs/stability.md.
pub const StarterOptions = struct {
    /// Names the schema in the file, so that editors complete and check it: a path
    /// relative to the file, or a URL. As a comment in TOML and YAML and as the key
    /// `$schema` in JSON; the other formats have no place for it, and it is left out.
    reference: ?[]const u8 = null,
};

/// Writes a starter file in `format` for the tree `schema` (from `build`, say): every
/// property it declares, set to its default or to an empty value of its type.
/// Experimental: see docs/stability.md.
pub fn writeStarter(
    arena: Allocator,
    writer: *std.Io.Writer,
    format: Format,
    schema: Value,
    options: StarterOptions,
) (json.WriteError || Allocator.Error)!void {
    var tree = try starter(arena, schema);
    if (options.reference) |name| {
        try writeReference(writer, format, name);
        if ((format == .json or format == .jsonc) and tree == .table) {
            var out: Table = .empty;
            try out.put(arena, reference_key, .{ .string = name });
            var it = tree.table.iterator();
            while (it.next()) |entry| try out.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            tree = .{ .table = out };
        }
    }
    try format.write(writer, tree);
}

/// A document holding every property `schema` declares: its `default`, or an empty value
/// of its type.
fn starter(arena: Allocator, schema: Value) Allocator.Error!Value {
    if (schema != .table) return .null;
    if (schema.table.get("default")) |default| return default.clone(arena);
    const kind = if (schema.table.get("type")) |t| switch (t) {
        .string => |s| s,
        .array => |a| if (a.items.len > 0 and a.items[0] == .string) a.items[0].string else "",
        else => "",
    } else if (schema.table.get("properties") != null) "object" else "";
    if (std.mem.eql(u8, kind, "object")) {
        var out: Value = .empty_table;
        const properties = schema.table.get("properties") orelse return out;
        if (properties != .table) return out;
        var it = properties.table.iterator();
        while (it.next()) |entry| {
            const value = try starter(arena, entry.value_ptr.*);
            if (value != .null) try out.table.put(arena, entry.key_ptr.*, value);
        }
        return out;
    }
    if (schema.table.get("enum")) |choices| {
        if (choices == .array and choices.array.items.len > 0) return choices.array.items[0];
    }
    if (std.mem.eql(u8, kind, "string")) return .{ .string = "" };
    if (std.mem.eql(u8, kind, "integer")) return .{ .int = 0 };
    if (std.mem.eql(u8, kind, "number")) return .{ .float = 0 };
    if (std.mem.eql(u8, kind, "boolean")) return .{ .bool = false };
    if (std.mem.eql(u8, kind, "array")) return .{ .array = .empty };
    return .null;
}

/// A JSON Schema that `value` (and documents shaped like it) conforms to: each table's
/// keys as `properties`, all `required`; each array's items as one `items` schema, the
/// types of mixed items joined; integers that also appear as floats as `number`. A
/// starting point for a schema to refine by hand.
pub fn infer(arena: Allocator, value: Value) Allocator.Error!Value {
    var document = value;
    if (value == .table) if (value.table.get(reference_key)) |name| if (name == .string) {
        document = .{ .table = try value.table.clone(arena) };
        _ = document.table.orderedRemove(reference_key);
    };
    var root = try inferNode(arena, document);
    var out: Table = .empty;
    try out.put(arena, "$schema", .{ .string = draft });
    var it = root.table.iterator();
    while (it.next()) |entry| try out.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    root = .{ .table = out };
    return root;
}

fn inferNode(arena: Allocator, value: Value) Allocator.Error!Value {
    var out: Table = .empty;
    switch (value) {
        .table => |t| {
            try out.put(arena, "type", .{ .string = "object" });
            var properties: Table = .empty;
            var required: Array = .empty;
            var it = t.iterator();
            while (it.next()) |entry| {
                const property = try inferNode(arena, entry.value_ptr.*);
                try properties.put(arena, entry.key_ptr.*, property);
                try required.append(arena, .{ .string = entry.key_ptr.* });
            }
            try out.put(arena, "properties", .{ .table = properties });
            if (required.items.len > 0) try out.put(arena, "required", .{ .array = required });
        },
        .array => |a| {
            try out.put(arena, "type", .{ .string = "array" });
            if (a.items.len > 0) {
                var items = try inferNode(arena, a.items[0]);
                for (a.items[1..]) |item| {
                    items = try unite(arena, items, try inferNode(arena, item));
                }
                try out.put(arena, "items", items);
            }
        },
        else => try out.put(arena, "type", .{ .string = typeName(value) }),
    }
    return .{ .table = out };
}

fn typeName(value: Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .int => "integer",
        .float => "number",
        .string, .datetime => "string",
        .array => "array",
        .table => "object",
    };
}

/// One schema that both `a` and `b`, from `inferNode`, accept.
fn unite(arena: Allocator, a: Value, b: Value) Allocator.Error!Value {
    const ta = a.table.get("type").?.string;
    const tb = b.table.get("type").?.string;
    if (std.mem.eql(u8, ta, tb)) {
        if (std.mem.eql(u8, ta, "object")) {
            // Keys in only one of the two become optional.
            var out = try a.clone(arena);
            const pa = a.table.get("properties").?.table;
            const pb = b.table.get("properties").?.table;
            var properties: Table = .empty;
            var required: Array = .empty;
            var it = pa.iterator();
            while (it.next()) |entry| {
                const other = pb.get(entry.key_ptr.*);
                const mine = entry.value_ptr.*;
                const merged = if (other) |o| try unite(arena, mine, o) else mine;
                try properties.put(arena, entry.key_ptr.*, merged);
                if (other != null) try required.append(arena, .{ .string = entry.key_ptr.* });
            }
            var rest = pb.iterator();
            while (rest.next()) |entry| {
                if (pa.contains(entry.key_ptr.*)) continue;
                try properties.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            }
            try out.table.put(arena, "properties", .{ .table = properties });
            _ = out.table.orderedRemove("required");
            if (required.items.len > 0) {
                try out.table.put(arena, "required", .{ .array = required });
            }
            return out;
        }
        if (std.mem.eql(u8, ta, "array")) {
            var out = try a.clone(arena);
            const ia = a.table.get("items");
            const ib = b.table.get("items");
            if (ia != null and ib != null) {
                try out.table.put(arena, "items", try unite(arena, ia.?, ib.?));
            } else if (ib) |items| {
                try out.table.put(arena, "items", items);
            }
            return out;
        }
        return a;
    }
    // An integer is also a number.
    const numbers = (std.mem.eql(u8, ta, "integer") and std.mem.eql(u8, tb, "number")) or
        (std.mem.eql(u8, ta, "number") and std.mem.eql(u8, tb, "integer"));
    var out: Table = .empty;
    if (numbers) {
        try out.put(arena, "type", .{ .string = "number" });
    } else {
        var types: Array = .empty;
        try types.append(arena, .{ .string = ta });
        try types.append(arena, .{ .string = tb });
        try out.put(arena, "type", .{ .array = types });
    }
    return .{ .table = out };
}

/// How `validate` reads values.
pub const ValidateOptions = struct {
    /// Accept text where the schema wants a number or a boolean, when it reads as one:
    /// values from dotenv, INI, and the environment are always text.
    coerce: bool = true,
    /// Whether `text` matches the regular expression `pattern`, for those beyond the globs
    /// `build` writes: null when it cannot be read. None are checked without it, as `cfg`
    /// has no regular expressions (`term.Regex` has).
    /// Experimental: see docs/stability.md.
    matches: ?*const fn (
        arena: Allocator,
        pattern: []const u8,
        text: []const u8,
    ) Allocator.Error!?bool = null,
    /// Gets what the schema asks of the document that was not checked, in `arena`, once
    /// each: `multipleOf`, `pattern ^\\p{Lu}`.
    /// Experimental: see docs/stability.md.
    unchecked: ?*std.ArrayList([]const u8) = null,
};

/// Checks `value` against `schema`, appending a `Diagnostic` (key and message) to
/// `problems`, in `arena`, for each place it does not conform. Returns whether it does.
///
/// Supported: `type` (one or a list), `properties`, `required`, `additionalProperties`
/// (`false` or a schema), `items`, `enum`, `const`, `minimum`, `maximum`,
/// `exclusiveMinimum`, `exclusiveMaximum`, `minLength`, `maxLength`, `minItems`,
/// `maxItems`, `pattern` and `patternProperties` (the anchored globs `build` writes, others
/// with `ValidateOptions.matches`), `allOf`, `anyOf`, `oneOf`, and `$ref` within the schema
/// (`#/definitions/x`). What else a schema asks is not checked, which
/// `ValidateOptions.unchecked` tells.
pub fn validate(
    arena: Allocator,
    schema: Value,
    value: Value,
    options: ValidateOptions,
    problems: *std.ArrayList(Diagnostic),
) Allocator.Error!bool {
    const before = problems.items.len;
    var references: usize = max_references;
    var validator: Validator = .{
        .arena = arena,
        .options = options,
        .problems = problems,
        .root = schema,
        .references = &references,
    };
    try validator.check(schema, value, "");
    return problems.items.len == before;
}

/// `$ref`s followed for a document at most, all in all and one from the other: a schema can
/// refer to itself without end.
const max_references = 1 << 18;
const max_reference_depth = 64;

/// What a `$ref` within the schema `root` refers to, by its JSON pointer: `#/definitions/x`.
/// Null for another document's, and where there is nothing.
fn resolve(arena: Allocator, root: Value, ref: []const u8) Allocator.Error!?Value {
    const pointer = std.mem.cutPrefix(u8, ref, "#") orelse return null;
    if (pointer.len == 0) return root;
    if (pointer[0] != '/') return null;
    var at = root;
    var tokens = std.mem.splitScalar(u8, pointer[1..], '/');
    while (tokens.next()) |token| {
        const slash = try std.mem.replaceOwned(u8, arena, token, "~1", "/");
        const name = try std.mem.replaceOwned(u8, arena, slash, "~0", "~");
        at = switch (at) {
            .table => |t| t.get(name) orelse return null,
            .array => |a| blk: {
                const i = std.fmt.parseInt(usize, name, 10) catch return null;
                break :blk if (i < a.items.len) a.items[i] else return null;
            },
            else => return null,
        };
    }
    return at;
}

const Validator = struct {
    arena: Allocator,
    options: ValidateOptions,
    problems: *std.ArrayList(Diagnostic),
    root: Value,
    references: *usize,
    /// How many `$ref`s led here from the last key.
    reference_depth: usize = 0,

    fn problem(
        v: *Validator,
        key: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        return v.problemAbout(.value, key, fmt, args);
    }

    fn problemAbout(
        v: *Validator,
        about: @FieldType(Diagnostic, "about"),
        key: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try v.problems.append(v.arena, .{
            .about = about,
            .key = if (key.len == 0) "(root)" else key,
            .message = try std.fmt.allocPrint(v.arena, fmt, args),
        });
    }

    /// Notes that `keyword` (with `what`, unless empty) was met and not checked.
    fn skip(v: *Validator, keyword: []const u8, what: []const u8) Allocator.Error!void {
        const list = v.options.unchecked orelse return;
        const gap = if (what.len > 0) " " else "";
        const name = try std.mem.concat(v.arena, u8, &.{ keyword, gap, what });
        for (list.items) |seen| if (std.mem.eql(u8, seen, name)) return;
        try list.append(v.arena, name);
    }

    /// Whether `string` matches the expression `pattern`; null when that cannot be told.
    fn matches(v: *Validator, pattern: []const u8, string: []const u8) Allocator.Error!?bool {
        if (try regexGlob(v.arena, pattern)) |glob| return decoding.glob(glob, string);
        const matchFn = v.options.matches orelse return null;
        return matchFn(v.arena, pattern, string);
    }

    fn check(v: *Validator, schema: Value, value: Value, key: []const u8) Allocator.Error!void {
        if (schema == .bool) {
            if (!schema.bool) try v.problem(key, "no value is allowed here", .{});
            return;
        }
        if (schema != .table) return;
        const s = schema.table;
        if (s.get("$ref")) |ref| if (ref == .string) {
            if (try resolve(v.arena, v.root, ref.string)) |target| {
                if (v.reference_depth == max_reference_depth or v.references.* == 0) {
                    return v.problem(key, "the schema refers to itself without end", .{});
                }
                v.references.* -= 1;
                v.reference_depth += 1;
                defer v.reference_depth -= 1;
                try v.check(target, value, key);
            } else try v.skip("$ref", ref.string);
        };
        for (switch (value) {
            .table => &[_][]const u8{
                "propertyNames",    "minProperties",         "maxProperties",     "dependencies",
                "dependentSchemas", "unevaluatedProperties", "dependentRequired",
            },
            .array => &[_][]const u8{
                "additionalItems", "contains",         "prefixItems",
                "uniqueItems",     "unevaluatedItems",
            },
            .int, .float => &[_][]const u8{"multipleOf"},
            else => &[_][]const u8{},
        }) |keyword| if (s.contains(keyword)) try v.skip(keyword, "");
        for ([_][]const u8{ "not", "if" }) |keyword| {
            if (s.contains(keyword)) try v.skip(keyword, "");
        }
        if (s.get("type")) |types| {
            if (!try v.typeMatches(types, value)) {
                const expected: TypeList = .{ .types = types };
                try v.problem(key, "expected {f}, found {s}", .{ expected, kindOf(value) });
                return;
            }
        }
        if (s.get("enum")) |choices| if (choices == .array) {
            const found = for (choices.array.items) |choice| {
                if (sameValue(choice, value, v.options)) break true;
            } else false;
            const list: List = .{ .items = choices.array.items };
            if (!found) try v.problem(key, "must be one of {f}", .{list});
        };
        if (s.get("const")) |expected| {
            if (!sameValue(expected, value, v.options)) {
                try v.problem(key, "must be {f}", .{expected});
            }
        }
        if (v.number(value)) |n| try v.bounds(s, n, key);
        switch (value) {
            .string, .datetime => |string| try v.text(s, string, key),
            else => {},
        }
        if (value == .array) try v.array(s, value.array.items, key);
        if (value == .table) try v.object(s, value.table, key);
        try v.combinations(s, value, key);
    }

    fn typeMatches(v: *Validator, types: Value, value: Value) Allocator.Error!bool {
        switch (types) {
            .string => |name| return v.isType(name, value),
            .array => |list| {
                for (list.items) |item| {
                    if (item == .string and v.isType(item.string, value)) return true;
                }
                return false;
            },
            else => return true,
        }
    }

    fn isType(v: *const Validator, name: []const u8, value: Value) bool {
        const coerce = v.options.coerce and value == .string;
        // JSON Schema has no date type; a date-time is text.
        if (std.mem.eql(u8, name, "string")) return value == .string or value == .datetime;
        if (std.mem.eql(u8, name, "object")) return value == .table;
        if (std.mem.eql(u8, name, "array")) return value == .array;
        if (std.mem.eql(u8, name, "null")) return value == .null;
        if (std.mem.eql(u8, name, "boolean")) {
            return value == .bool or (coerce and decoding.parseBool(value.string) != null);
        }
        if (std.mem.eql(u8, name, "integer")) {
            if (value == .int) return true;
            if (value == .float) return @floor(value.float) == value.float;
            return coerce and (std.fmt.parseInt(i64, value.string, 0) catch null) != null;
        }
        if (std.mem.eql(u8, name, "number")) {
            if (value == .int or value == .float) return true;
            return coerce and (std.fmt.parseFloat(f64, value.string) catch null) != null;
        }
        return true; // A type this validator does not know constrains nothing.
    }

    /// `value` as a number, when it is one (or, coercing, text that reads as one).
    fn number(v: *const Validator, value: Value) ?f64 {
        return switch (value) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            .string => |s| if (v.options.coerce) std.fmt.parseFloat(f64, s) catch null else null,
            else => null,
        };
    }

    fn bounds(v: *Validator, s: Table, n: f64, key: []const u8) Allocator.Error!void {
        if (s.get("minimum")) |m| if (v.number(m)) |min| if (n < min) {
            try v.problem(key, "must be at least {d}", .{min});
        };
        if (s.get("maximum")) |m| if (v.number(m)) |max| if (n > max) {
            try v.problem(key, "must be at most {d}", .{max});
        };
        if (s.get("exclusiveMinimum")) |m| if (v.number(m)) |min| if (n <= min) {
            try v.problem(key, "must be more than {d}", .{min});
        };
        if (s.get("exclusiveMaximum")) |m| if (v.number(m)) |max| if (n >= max) {
            try v.problem(key, "must be less than {d}", .{max});
        };
    }

    fn text(v: *Validator, s: Table, string: []const u8, key: []const u8) Allocator.Error!void {
        const counted = std.unicode.utf8CountCodepoints(string) catch string.len;
        const length: f64 = @floatFromInt(counted);
        if (s.get("minLength")) |m| if (v.number(m)) |min| if (length < min) {
            try v.problem(key, "must be at least {d} characters", .{min});
        };
        if (s.get("maxLength")) |m| if (v.number(m)) |max| if (length > max) {
            try v.problem(key, "must be at most {d} characters", .{max});
        };
        if (s.get("pattern")) |p| if (p == .string) {
            const matched = try v.matches(p.string, string) orelse
                return v.skip("pattern", p.string);
            if (!matched) try v.problem(key, "must match {s}", .{p.string});
        };
    }

    fn array(v: *Validator, s: Table, items: []const Value, key: []const u8) Allocator.Error!void {
        const depth = v.reference_depth;
        v.reference_depth = 0;
        defer v.reference_depth = depth;
        const count: f64 = @floatFromInt(items.len);
        if (s.get("minItems")) |m| if (v.number(m)) |min| if (count < min) {
            try v.problem(key, "must have at least {d} items", .{min});
        };
        if (s.get("maxItems")) |m| if (v.number(m)) |max| if (count > max) {
            try v.problem(key, "must have at most {d} items", .{max});
        };
        const item_schema = s.get("items") orelse return;
        if (item_schema == .array) return v.skip("items", "as a list");
        for (items, 0..) |item, i| {
            const item_key = if (key.len == 0)
                try std.fmt.allocPrint(v.arena, "{d}", .{i})
            else
                try std.fmt.allocPrint(v.arena, "{s}.{d}", .{ key, i });
            try v.check(item_schema, item, item_key);
        }
    }

    fn object(v: *Validator, s: Table, table: Table, key: []const u8) Allocator.Error!void {
        const depth = v.reference_depth;
        v.reference_depth = 0;
        defer v.reference_depth = depth;
        if (s.get("required")) |required| if (required == .array) {
            for (required.array.items) |name| {
                if (name != .string or table.contains(name.string)) continue;
                const missing = try path.join(v.arena, key, name.string);
                try v.problemAbout(.missing, missing, "required key is missing", .{});
            }
        };
        const declared = s.get("properties") orelse Value.empty_table;
        const properties: ?Table = if (declared == .table) declared.table else null;
        const additional = s.get("additionalProperties");
        const by_pattern = s.get("patternProperties") orelse Value.empty_table;
        const patterns: Table = if (by_pattern == .table) by_pattern.table else .empty;
        var it = table.iterator();
        while (it.next()) |entry| {
            const child_key = try path.join(v.arena, key, entry.key_ptr.*);
            var known = false;
            if (properties) |props| if (props.get(entry.key_ptr.*)) |child_schema| {
                try v.check(child_schema, entry.value_ptr.*, child_key);
                known = true;
            };
            for (patterns.keys(), patterns.values()) |pattern, child_schema| {
                const matched = try v.matches(pattern, entry.key_ptr.*) orelse {
                    try v.skip("patternProperties", pattern);
                    known = true; // or it may be: not refused for it
                    continue;
                };
                if (!matched) continue;
                try v.check(child_schema, entry.value_ptr.*, child_key);
                known = true;
            }
            if (known) continue;
            const extra = additional orelse continue;
            if (key.len == 0 and isReference(entry.key_ptr.*, entry.value_ptr.*)) continue;
            if (extra == .bool and !extra.bool) {
                const near = if (properties) |props|
                    path.suggest(entry.key_ptr.*, props.keys())
                else
                    null;
                if (near) |name| {
                    const hint = "unknown key; did you mean '{s}'?";
                    try v.problemAbout(.key, child_key, hint, .{name});
                } else {
                    try v.problemAbout(.key, child_key, "unknown key", .{});
                }
            } else {
                try v.check(extra, entry.value_ptr.*, child_key);
            }
        }
    }

    /// `allOf`, `anyOf`, `oneOf`: each alternative is checked on its own list of problems.
    fn combinations(v: *Validator, s: Table, value: Value, key: []const u8) Allocator.Error!void {
        if (s.get("allOf")) |all| if (all == .array) {
            for (all.array.items) |sub| try v.check(sub, value, key);
        };
        for ([_][]const u8{ "anyOf", "oneOf" }) |keyword| {
            const alternatives = s.get(keyword) orelse continue;
            if (alternatives != .array) continue;
            var passing: usize = 0;
            for (alternatives.array.items) |sub| {
                var scratch: std.ArrayList(Diagnostic) = .empty;
                var trial: Validator = .{
                    .arena = v.arena,
                    .options = v.options,
                    .problems = &scratch,
                    .root = v.root,
                    .references = v.references,
                    .reference_depth = v.reference_depth,
                };
                try trial.check(sub, value, key);
                if (scratch.items.len == 0) passing += 1;
            }
            const one = std.mem.eql(u8, keyword, "oneOf");
            if (passing == 0) {
                try v.problem(key, "matches none of the {s} alternatives", .{keyword});
            } else if (one and passing > 1) {
                try v.problem(key, "matches {d} of the oneOf alternatives, not one", .{passing});
            }
        }
    }
};

/// The schemas that say something about one place of a document: more than one where
/// `$ref`, `allOf`, `anyOf`, or `oneOf` lead to others, all of them alike here.
///
/// shortcut: every alternative counts, also those the document's other keys exclude, when
/// `oneOf`s with a `const` to choose by are used a lot.
/// Experimental: see docs/stability.md.
pub const Rules = struct {
    root: Value,
    list: std.ArrayList(Table) = .empty,

    const max = 256;

    /// The rules for the document itself.
    pub fn init(arena: Allocator, schema: Value) Allocator.Error!Rules {
        var rules: Rules = .{ .root = schema };
        try rules.add(arena, schema, 0);
        return rules;
    }

    fn add(rules: *Rules, arena: Allocator, schema: Value, depth: usize) Allocator.Error!void {
        if (schema != .table or depth == 32 or rules.list.items.len == max) return;
        const t = schema.table;
        if (t.count() == 0) return;
        for (rules.list.items) |have| if (have.keys().ptr == t.keys().ptr) return;
        try rules.list.append(arena, t);
        if (t.get("$ref")) |ref| if (ref == .string) {
            const to = try resolve(arena, rules.root, ref.string);
            if (to) |target| try rules.add(arena, target, depth + 1);
        };
        for ([_][]const u8{ "allOf", "anyOf", "oneOf" }) |keyword| {
            const all = t.get(keyword) orelse continue;
            if (all == .array) for (all.array.items) |one| try rules.add(arena, one, depth + 1);
        }
    }

    /// The rules for the value of `key`, or for that element of a list.
    pub fn child(rules: *const Rules, arena: Allocator, key: []const u8) Allocator.Error!Rules {
        var out: Rules = .{ .root = rules.root };
        for (rules.list.items) |t| if (table(t, "properties")) |properties| {
            if (properties.get(key)) |property| {
                try out.add(arena, property, 0);
                continue;
            }
            for (properties.keys(), properties.values()) |name, property| {
                if (namesMatch(name, key)) try out.add(arena, property, 0);
            }
        };
        if (out.list.items.len > 0) return out;
        const index = std.fmt.parseInt(usize, key, 10) catch null;
        for (rules.list.items) |t| {
            if (index) |i| if (t.get("items")) |items| switch (items) {
                .array => |a| if (i < a.items.len) try out.add(arena, a.items[i], 0),
                else => try out.add(arena, items, 0),
            };
            if (t.get("additionalProperties")) |more| try out.add(arena, more, 0);
        }
        return out;
    }

    /// The rules for the value at `segments`.
    pub fn at(
        rules: *const Rules,
        arena: Allocator,
        segments: []const []const u8,
    ) Allocator.Error!Rules {
        var here = rules.*;
        for (segments) |segment| here = try here.child(arena, segment);
        return here;
    }

    /// What the first that has `keyword` says.
    pub fn get(rules: *const Rules, keyword: []const u8) ?Value {
        for (rules.list.items) |t| if (t.get(keyword)) |value| return value;
        return null;
    }

    /// Whether one of them says `keyword` is so.
    pub fn is(rules: *const Rules, keyword: []const u8) bool {
        for (rules.list.items) |t| if (t.get(keyword)) |value| {
            if (value == .bool and value.bool) return true;
        };
        return false;
    }

    /// The text `keyword` has, or none.
    pub fn string(rules: *const Rules, keyword: []const u8) []const u8 {
        for (rules.list.items) |t| if (t.get(keyword)) |value| {
            if (value == .string) return value.string;
        };
        return "";
    }

    /// The names of the declared keys, when others are neither allowed nor refused by the
    /// schema's words: then one that is not among them is likely a mistake.
    fn declared(rules: *const Rules, arena: Allocator) Allocator.Error!?[]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (rules.list.items) |t| {
            for ([_][]const u8{
                "additionalProperties",  "patternProperties", "propertyNames",
                "unevaluatedProperties", "if",
            }) |keyword| if (t.contains(keyword)) return null;
            if (t.get("$ref")) |ref| if (ref != .string or
                try resolve(arena, rules.root, ref.string) == null) return null;
            if (table(t, "properties")) |p| try names.appendSlice(arena, p.keys());
        }
        return if (names.items.len > 0) names.items else null;
    }

    fn table(t: Table, keyword: []const u8) ?Table {
        const value = t.get(keyword) orelse return null;
        return if (value == .table) value.table else null;
    }
};

/// What `lint` reports.
/// Experimental: see docs/stability.md.
pub const LintOptions = struct {
    /// Every key the schema does not declare, rather than those close to one it does.
    /// Never one its `additionalProperties` or `patternProperties` are about.
    undeclared: bool = false,
};

/// Appends to `problems`, in `arena`, what conforms to `schema` but is likely a mistake:
/// keys it does not declare, keys it marks deprecated, and, also without a schema, secrets
/// in plain text (by their keys' names).
/// Experimental: see docs/stability.md.
pub fn lint(
    arena: Allocator,
    schema: ?Value,
    value: Value,
    options: LintOptions,
    problems: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    const rules: Rules = if (schema) |s| try .init(arena, s) else .{ .root = .empty_table };
    try lintNode(arena, &rules, value, "", options, problems);
}

fn lintNode(
    arena: Allocator,
    rules: *const Rules,
    value: Value,
    prefix: []const u8,
    options: LintOptions,
    problems: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    if (value == .array) {
        for (value.array.items, 0..) |item, i| {
            if (item != .table and item != .array) continue;
            const name = try std.fmt.allocPrint(arena, "{d}", .{i});
            const key = try path.join(arena, prefix, name);
            const child = try rules.child(arena, name);
            try lintNode(arena, &child, item, key, options, problems);
        }
        return;
    }
    if (value != .table) return;
    const declared = try rules.declared(arena);
    var it = value.table.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (prefix.len == 0 and isReference(name, entry.value_ptr.*)) continue;
        const key = try path.join(arena, prefix, name);
        const known = if (declared) |names| for (names) |have| {
            if (std.mem.eql(u8, have, name)) break true;
        } else false else true;
        if (!known) {
            const near = path.suggest(name, declared.?);
            const message = if (near) |other|
                try std.fmt.allocPrint(arena, "unknown key; did you mean '{s}'?", .{other})
            else
                "not a key the schema declares";
            if (near != null or options.undeclared) {
                try problems.append(arena, .{ .key = key, .about = .key, .message = message });
            }
        }
        const child = try rules.child(arena, name);
        if (child.is("deprecated")) {
            const reason = child.string("deprecationMessage");
            const message = if (reason.len > 0)
                try std.mem.concat(arena, u8, &.{ "deprecated: ", reason })
            else
                "deprecated";
            try problems.append(arena, .{ .key = key, .about = .key, .message = message });
        }
        switch (entry.value_ptr.*) {
            .table, .array => {
                try lintNode(arena, &child, entry.value_ptr.*, key, options, problems);
            },
            .string => |text| if (isSecretName(name) and text.len > 0 and
                !std.mem.startsWith(u8, text, "${"))
            {
                try problems.append(arena, .{
                    .key = key,
                    .message = "a secret in plain text (use ${secret:...})",
                });
            },
            else => {},
        }
    }
}

/// Words in a key's name that make its value a secret.
const secret_words = [_][]const u8{
    "password", "passwd", "secret", "token", "api_key", "apikey", "private_key",
};

/// Whether a key named `name` (one part of a dotted key) looks like it holds a secret.
/// Experimental: see docs/stability.md.
pub fn isSecretName(name: []const u8) bool {
    for (secret_words) |word| {
        if (std.ascii.findIgnoreCase(name, word) != null) return true;
    }
    return false;
}

/// Equality for `enum` and `const`, coercing text to the other side's scalar type.
fn sameValue(expected: Value, value: Value, options: ValidateOptions) bool {
    if (expected.eql(value)) return true;
    // A date-time and a string match by text: `"2024-01-01"` names `2024-01-01`.
    if (expected == .string and value == .datetime) {
        return std.mem.eql(u8, expected.string, value.datetime);
    }
    if (expected == .datetime and value == .string) {
        return std.mem.eql(u8, expected.datetime, value.string);
    }
    if (!options.coerce or value != .string) return false;
    return switch (expected) {
        .int => |i| (std.fmt.parseInt(i64, value.string, 0) catch return false) == i,
        .float => |f| (std.fmt.parseFloat(f64, value.string) catch return false) == f,
        .bool => |b| decoding.parseBool(value.string) == b,
        else => false,
    };
}

fn kindOf(value: Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "a boolean",
        .int => "an integer",
        .float => "a number",
        .string => "a string",
        .datetime => "a date-time",
        .array => "an array",
        .table => "an object",
    };
}

/// A `type` keyword as prose: `integer`, or `string or null`.
const TypeList = struct {
    types: Value,
    pub fn format(t: TypeList, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t.types) {
            .string => |s| try w.writeAll(s),
            .array => |a| for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeAll(" or ");
                try w.print("{f}", .{item});
            },
            else => try w.writeAll("?"),
        }
    }
};

/// Values joined with `, `.
const List = struct {
    items: []const Value,
    pub fn format(l: List, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (l.items, 0..) |item, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{f}", .{item});
        }
    }
};

/// How `writeEnvExample` names the variables.
/// Experimental: see docs/stability.md.
pub const EnvExampleOptions = struct {
    /// The prefix of `Config.useEnvPrefix`: with `APP`, the key `server.port` is
    /// `APP_SERVER_PORT`.
    prefix: []const u8 = "",
    /// Keys read from a variable of their own (a place's `.env`), by key.
    bindings: []const settings_.EnvBinding = &.{},
};

/// Writes a `.env.example` for the settings type `X`: every value it reads, under the
/// variable it is read from, after its help as a comment, set to its default; a secret is
/// left blank.
/// Experimental: see docs/stability.md.
pub fn envExample(
    comptime X: type,
    arena: Allocator,
    writer: *std.Io.Writer,
    prefix: []const u8,
) (std.Io.Writer.Error || decoding.EncodeError)!void {
    const tree = try build(X, arena);
    const bindings = comptime settings_.envBindings(X);
    try writeEnvExample(arena, writer, tree, .{ .prefix = prefix, .bindings = bindings });
}

/// Writes a `.env.example` for a JSON Schema, as `envExample` does for a settings type:
/// each property that is not an object with properties of its own, at any depth, as
/// `NAME=default` (the name after `x-env`, where it has that) after its `description` (and
/// its `deprecationMessage`); a `writeOnly` one (a secret) or one without a default left blank.
/// Experimental: see docs/stability.md.
pub fn writeEnvExample(
    arena: Allocator,
    writer: *std.Io.Writer,
    schema: Value,
    options: EnvExampleOptions,
) (std.Io.Writer.Error || Allocator.Error)!void {
    var first = true;
    try envEntries(arena, writer, schema, "", options, &first);
}

fn envEntries(
    arena: Allocator,
    writer: *std.Io.Writer,
    schema: Value,
    key: []const u8,
    options: EnvExampleOptions,
    first: *bool,
) (std.Io.Writer.Error || Allocator.Error)!void {
    if (schema != .table) return;
    if (schema.table.get("properties")) |properties| if (properties == .table) {
        var it = properties.table.iterator();
        while (it.next()) |entry| {
            const sub = try path.join(arena, key, entry.key_ptr.*);
            try envEntries(arena, writer, entry.value_ptr.*, sub, options, first);
        }
        return;
    };
    if (key.len == 0) return;
    if (!first.*) try writer.writeByte('\n');
    first.* = false;
    const name = for (options.bindings) |b| {
        if (std.mem.eql(u8, b.key, key)) break b.env;
    } else if (schema.table.get(env_key)) |env| switch (env) {
        .string => |name| name,
        else => try path.toEnvName(arena, options.prefix, key),
    } else try path.toEnvName(arena, options.prefix, key);
    const t = schema.table;
    if (t.get("description")) |d| if (d == .string) try writeComment(writer, d.string);
    if (t.get("deprecationMessage")) |d| if (d == .string) {
        try writer.writeAll("# Deprecated: ");
        try writeComment(writer, d.string);
    };
    const secret = if (t.get("writeOnly")) |w| w == .bool and w.bool else false;
    try writer.print("{s}=", .{name});
    if (!secret) if (t.get("default")) |default| {
        dotenvValue(writer, default) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.Unrepresentable => {}, // A table or null default: left blank.
        };
    };
    try writer.writeByte('\n');
}

fn writeComment(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        try writer.print("{s}{s}\n", .{ if (first) "# " else "#   ", line });
        first = false;
    }
}

const dotenvValue = @import("dotenv.zig").writeValue;

const testing = std.testing;

test "schema for a struct" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Plain = struct {
        port: u16 = 80,
        mode: enum { a, b },
        token: ?[]const u8 = null,
        tags: []const []const u8 = &.{},
    };
    const T = settings_.settings(Plain, field.Set(.{field.Spec(Plain){ .fields = .{
        .port = .{ .help = "Port" },
        .token = .{ .secret = true, .deprecated = "use a key file" },
    } }}), .{});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(T, arena.allocator(), &out.writer);
    try testing.expectEqualStrings(
        \\{
        \\  "$schema": "http://json-schema.org/draft-07/schema#",
        \\  "type": "object",
        \\  "properties": {
        \\    "port": {
        \\      "type": "integer",
        \\      "minimum": 0,
        \\      "maximum": 65535,
        \\      "description": "Port",
        \\      "default": 80
        \\    },
        \\    "mode": {
        \\      "type": "string",
        \\      "enum": [
        \\        "a",
        \\        "b"
        \\      ]
        \\    },
        \\    "token": {
        \\      "type": "string",
        \\      "writeOnly": true,
        \\      "deprecated": true,
        \\      "deprecationMessage": "use a key file"
        \\    },
        \\    "tags": {
        \\      "type": "array",
        \\      "items": {
        \\        "type": "string"
        \\      },
        \\      "default": []
        \\    }
        \\  },
        \\  "required": [
        \\    "mode"
        \\  ]
        \\}
        \\
    , out.written());
}

fn expectSchema(comptime T: type, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(T, arena.allocator(), &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "schema for nested and optional structs, slices of structs, and renames" {
    const Endpoint = struct { url: []const u8, weight: f32 = 1.0 };
    const Plain = struct {
        server: struct { host: []const u8 = "h" } = .{},
        tls: ?struct { cert: []const u8 } = null,
        endpoints: []const Endpoint,
        level: enum { low, high } = .low,
        tls_verify: bool = true,
    };
    const specs = field.Set(
        .{field.Spec(Plain){ .fields = .{ .tls_verify = .{ .help = "Verify peers" } } }},
    );
    const T = settings_.settings(
        Plain,
        specs,
        .{ .fields = .{ .tls_verify = .{ .key = "tls-verify" } } },
    );
    try expectSchema(T,
        \\{
        \\  "$schema": "http://json-schema.org/draft-07/schema#",
        \\  "type": "object",
        \\  "properties": {
        \\    "server": {
        \\      "type": "object",
        \\      "properties": {
        \\        "host": {
        \\          "type": "string",
        \\          "default": "h"
        \\        }
        \\      },
        \\      "default": {
        \\        "host": "h"
        \\      }
        \\    },
        \\    "tls": {
        \\      "type": "object",
        \\      "properties": {
        \\        "cert": {
        \\          "type": "string"
        \\        }
        \\      },
        \\      "required": [
        \\        "cert"
        \\      ]
        \\    },
        \\    "endpoints": {
        \\      "type": "array",
        \\      "items": {
        \\        "type": "object",
        \\        "properties": {
        \\          "url": {
        \\            "type": "string"
        \\          },
        \\          "weight": {
        \\            "type": "number",
        \\            "default": 1.0
        \\          }
        \\        },
        \\        "required": [
        \\          "url"
        \\        ]
        \\      }
        \\    },
        \\    "level": {
        \\      "type": "string",
        \\      "enum": [
        \\        "low",
        \\        "high"
        \\      ],
        \\      "default": "low"
        \\    },
        \\    "tls-verify": {
        \\      "type": "boolean",
        \\      "description": "Verify peers",
        \\      "default": true
        \\    }
        \\  },
        \\  "required": [
        \\    "endpoints"
        \\  ]
        \\}
        \\
    );
}

test "schema for parse-convention types, Value fields, and wide integers" {
    const Plain = struct {
        timeout: @import("scalar.zig").Duration = .{ .ns = std.time.ns_per_s },
        limit: ?@import("scalar.zig").ByteSize = null,
        extra: Value = .null,
        big: u64 = 0,
        huge: i128 = 0,
        signed: i8 = -1,
    };
    const T = settings_.settings(Plain, field.Set(.{field.Spec(Plain){ .fields = .{
        .extra = .{ .help = "Anything" },
    } }}), .{});
    try expectSchema(T,
        \\{
        \\  "$schema": "http://json-schema.org/draft-07/schema#",
        \\  "type": "object",
        \\  "properties": {
        \\    "timeout": {
        \\      "type": "string",
        \\      "description": "text accepted by scalar.Duration.parse",
        \\      "default": "1s"
        \\    },
        \\    "limit": {
        \\      "type": "string",
        \\      "description": "text accepted by scalar.ByteSize.parse"
        \\    },
        \\    "extra": {
        \\      "description": "Anything"
        \\    },
        \\    "big": {
        \\      "type": "integer",
        \\      "minimum": 0,
        \\      "default": 0
        \\    },
        \\    "huge": {
        \\      "type": "integer",
        \\      "default": 0
        \\    },
        \\    "signed": {
        \\      "type": "integer",
        \\      "minimum": -128,
        \\      "maximum": 127,
        \\      "default": -1
        \\    }
        \\  }
        \\}
        \\
    );
}

test "schema build puts $schema first and is a table" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree = try build(struct { a: u8 }, arena.allocator());
    try testing.expectEqualStrings("$schema", tree.table.keys()[0]);
    try testing.expectEqualStrings("a", tree.lookup("required.0").?.string);
}

test "validate: types, required, bounds, enum, and unknown keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{"type": "object", "additionalProperties": false, "required": ["port", "name"],
        \\ "properties": {
        \\   "port": {"type": "integer", "minimum": 1, "maximum": 65535},
        \\   "name": {"type": "string", "minLength": 2, "pattern": "^app\\-.*$"},
        \\   "mode": {"enum": ["fast", "safe"]},
        \\   "tags": {"type": "array", "maxItems": 2, "items": {"type": "string"}},
        \\   "ratio": {"type": ["number", "null"], "exclusiveMaximum": 1},
        \\   "on": {"type": "boolean"}
        \\ }}
    , null);
    var problems: std.ArrayList(Diagnostic) = .empty;
    const good = try json.parse(a,
        \\{"port": "8080", "name": "app-x", "on": "yes", "ratio": null}
    , null);
    try testing.expect(try validate(a, schema, good, .{}, &problems));

    const bad = try json.parse(a,
        \\{"port": 0, "name": "x", "mode": "slow", "tags": ["a", 2, "c"], "ratio": 1, "extra": 1,
        \\ "nmae": "app-y"}
    , null);
    try testing.expect(!try validate(a, schema, bad, .{}, &problems));
    const expected = [_][2][]const u8{
        .{ "port", "must be at least 1" },
        .{ "name", "must be at least 2 characters" },
        .{ "name", "must match ^app\\-.*$" },
        .{ "mode", "must be one of fast, safe" },
        .{ "tags", "must have at most 2 items" },
        .{ "tags.1", "expected string, found an integer" },
        .{ "ratio", "must be less than 1" },
        .{ "extra", "unknown key" },
        .{ "nmae", "unknown key; did you mean 'name'?" },
    };
    try testing.expectEqual(expected.len, problems.items.len);
    for (expected, problems.items) |want, got| {
        try testing.expectEqualStrings(want[0], got.key);
        try testing.expectEqualStrings(want[1], got.message);
    }

    problems.clearRetainingCapacity();
    const strict = try json.parse(a, "{\"port\": \"80\", \"name\": \"app-x\"}", null);
    try testing.expect(!try validate(a, schema, strict, .{ .coerce = false }, &problems));
    try testing.expectEqualStrings("expected integer, found a string", problems.items[0].message);
}

test "validate: missing keys, anyOf, oneOf" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{"required": ["a"], "properties": {"b": {"anyOf": [{"type": "integer"},
        \\ {"type": "boolean"}]}, "c": {"oneOf": [{"minimum": 0}, {"maximum": 10}]}}}
    , null);
    var problems: std.ArrayList(Diagnostic) = .empty;
    const value = try json.parse(a, "{\"b\": \"x\", \"c\": 5}", null);
    try testing.expect(!try validate(a, schema, value, .{ .coerce = false }, &problems));
    try testing.expectEqual(3, problems.items.len);
    try testing.expectEqualStrings("a", problems.items[0].key);
    const none = "matches none of the anyOf alternatives";
    try testing.expectEqualStrings(none, problems.items[1].message);
    const two = "matches 2 of the oneOf alternatives, not one";
    try testing.expectEqualStrings(two, problems.items[2].message);
}

test "validate and lint: $ref within the schema, one without end, and patternProperties" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{"definitions": {"a/b": {"type": "object", "properties": {
        \\  "port": {"type": "integer"}, "next": {"$ref": "#/definitions/a~1b"}}},
        \\  "loop": {"anyOf": [{"$ref": "#/definitions/loop"}, {"$ref": "#/definitions/loop"}]}},
        \\ "properties": {"server": {"$ref": "#/definitions/a~1b"},
        \\  "loop": {"$ref": "#/definitions/loop"},
        \\  "open": {"patternProperties": {"^x": {}}, "additionalProperties": false}}}
    , null);
    var problems: std.ArrayList(Diagnostic) = .empty;
    const value = try json.parse(a,
        \\{"server": {"next": {"port": "x"}}, "open": {"x1": 1}, "loop": 1}
    , null);
    try testing.expect(!try validate(a, schema, value, .{}, &problems));
    try testing.expectEqual(2, problems.items.len);
    try testing.expectEqualStrings("server.next.port", problems.items[0].key);
    try testing.expectEqualStrings("loop", problems.items[1].key);

    // Keys by patterns: `^x` alone needs a regular expression, `^x.*$` does not.
    const patterns = try json.parse(a,
        \\{"patternProperties": {"^x.*$": {"type": "integer"}, "^z": {"type": "integer"}},
        \\ "additionalProperties": false, "minProperties": 1, "uniqueItems": true}
    , null);
    const keyed = try json.parse(a, "{\"x1\": 1, \"x2\": \"a\", \"z1\": \"a\", \"y\": 1}", null);
    problems = .empty;
    var unchecked: std.ArrayList([]const u8) = .empty;
    const options: ValidateOptions = .{ .unchecked = &unchecked };
    try testing.expect(!try validate(a, patterns, keyed, options, &problems));
    try testing.expectEqual(1, problems.items.len); // what `^z` allows is not known
    try testing.expectEqualStrings("x2", problems.items[0].key);
    try testing.expectEqual(2, unchecked.items.len);
    try testing.expectEqualStrings("minProperties", unchecked.items[0]);
    try testing.expectEqualStrings("patternProperties ^z", unchecked.items[1]);
    problems = .empty;
    const Prefix = struct {
        fn matches(_: Allocator, pattern: []const u8, text: []const u8) Allocator.Error!?bool {
            return std.mem.startsWith(u8, text, pattern[1..]);
        }
    };
    const matching: ValidateOptions = .{ .matches = Prefix.matches };
    try testing.expect(!try validate(a, patterns, keyed, matching, &problems));
    try testing.expectEqual(3, problems.items.len);
    try testing.expectEqualStrings("z1", problems.items[1].key);
    try testing.expectEqualStrings("y", problems.items[2].key);

    problems = .empty;
    const typo = try json.parse(a,
        \\{"server": {"next": {"prot": 1}, "other": 2}, "open": {"y": 1}}
    , null);
    try lint(a, schema, typo, .{}, &problems);
    try testing.expectEqual(1, problems.items.len);
    try testing.expectEqualStrings("server.next.prot", problems.items[0].key);
    problems = .empty;
    try lint(a, schema, typo, .{ .undeclared = true }, &problems);
    try testing.expectEqual(2, problems.items.len);
    try testing.expect(problems.items[1].about == .key);
}

test "validate: a date-time is a string" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{"properties": {"day": {"type": "string", "minLength": 11},
        \\ "start": {"enum": ["2024-01-01"]}}}
    , null);
    var doc: Value = .empty_table;
    try doc.put(a, "day", .{ .datetime = "2024-01-01" });
    try doc.put(a, "start", .{ .datetime = "2024-01-01" });
    var problems: std.ArrayList(Diagnostic) = .empty;
    try testing.expect(!try validate(a, schema, doc, .{ .coerce = false }, &problems));
    // Only the length: a date-time has the type `string`, and its text names the choice.
    try testing.expectEqual(1, problems.items.len);
    try testing.expectEqualStrings("must be at least 11 characters", problems.items[0].message);
    const inferred = try infer(a, doc);
    try testing.expectEqualStrings("string", inferred.lookup("properties.day.type").?.string);
    // And the other way: a schema written in TOML names a string by a date-time.
    var by_date: Value = .empty_table;
    try by_date.put(a, "const", .{ .datetime = "2024-01-01" });
    const text: Value = .{ .string = "2024-01-01" };
    try testing.expect(try validate(a, by_date, text, .{ .coerce = false }, &problems));
}

test "a schema built from a struct validates what decode accepts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Plain = struct {
        port: u16 = 80,
        host: []const u8 = "x.example.com",
        ports: []const u16 = &.{},
    };
    const T = settings_.settings(Plain, field.Set(.{field.Spec(Plain){ .fields = .{
        .port = .{ .checks = &.{.min(1024)} },
        .host = .{ .checks = &.{.glob("*.example.com")} },
        .ports = .{ .each = &.{.max(9000)} },
    } }}), .{});
    const schema = try build(T, a);
    var problems: std.ArrayList(Diagnostic) = .empty;
    const value = try json.parse(a,
        \\{"port": 80, "host": "a.example.org", "ports": [1, 9001]}
    , null);
    try testing.expect(!try validate(a, schema, value, .{}, &problems));
    try testing.expectEqual(3, problems.items.len);
    try testing.expectEqualStrings("port", problems.items[0].key);
    try testing.expectEqualStrings("host", problems.items[1].key);
    try testing.expectEqualStrings("ports.1", problems.items[2].key);
}

test "infer a schema that the document validates against" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try json.parse(a,
        \\{"name": "x", "port": 80, "ratios": [1, 2.5],
        \\ "servers": [{"host": "a", "tls": true}, {"host": "b"}], "mixed": ["a", 1]}
    , null);
    const schema = try infer(a, doc);
    var problems: std.ArrayList(Diagnostic) = .empty;
    try testing.expect(try validate(a, schema, doc, .{ .coerce = false }, &problems));
    const ratios = schema.lookup("properties.ratios.items.type").?.string;
    try testing.expectEqualStrings("number", ratios);
    const server = schema.lookup("properties.servers.items").?;
    try testing.expectEqual(1, server.lookup("required").?.array.items.len);
    try testing.expectEqual(2, schema.lookup("properties.mixed.items.type").?.array.items.len);
    // A document of another shape does not conform.
    const other = try json.parse(a, "{\"name\": 1, \"port\": 80}", null);
    try testing.expect(!try validate(a, schema, other, .{ .coerce = false }, &problems));
}

test "schema for a choice: a variant's name, or an object naming it" {
    const T = struct {
        storage: union(enum) { disk: struct { path: []const u8 = "/var" }, memory } = .memory,
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try build(T, a);
    var problems: std.ArrayList(Diagnostic) = .empty;
    const goods = [_][]const u8{
        "{\"storage\": \"memory\"}",
        "{\"storage\": {\"disk\": {\"path\": \"/x\"}}}",
    };
    for (goods) |good| {
        try testing.expect(try validate(a, schema, try json.parse(a, good, null), .{}, &problems));
    }
    const bad = try json.parse(a, "{\"storage\": \"tape\"}", null);
    try testing.expect(!try validate(a, schema, bad, .{}, &problems));
}

test envExample {
    const Settings = struct {
        server: struct { host: []const u8 = "localhost", port: u16 = 8080 } = .{},
        token: ?[]const u8 = null,
        tags: []const []const u8 = &.{ "a", "b" },
        motto: []const u8 = "hello world",
    };
    const app = settings_.settings(Settings, field.Set(.{field.Spec(Settings){ .fields = .{
        .token = .{ .help = "API token", .secret = true },
        .server = .{ .help = "Where to listen" },
    } }}), .{ .fields = .{ .token = .{ .env = "API_TOKEN" } } });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try envExample(app, arena.allocator(), &out.writer, "APP");
    try testing.expectEqualStrings(
        \\APP_SERVER_HOST=localhost
        \\
        \\APP_SERVER_PORT=8080
        \\
        \\# API token
        \\API_TOKEN=
        \\
        \\APP_TAGS=a,b
        \\
        \\APP_MOTTO="hello world"
        \\
    , out.written());
}

test "reference: as each format names its schema" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { Format, []const u8, ?[]const u8 }{
        .{ .toml, "#:schema ./s.json\na = 1\n", "./s.json" },
        .{ .toml, "\u{feff}# mine\n\n#:schema\thttps://x/s.json \r\na = = 1", "https://x/s.json" },
        .{ .toml, "a = 1\n#:schema ./s.json\n", null },
        .{ .toml, "#:schemas x\n#:schema\n# :schema x\n", null },
        .{ .toml, "\"$schema\" = \"s.json\"\n", "s.json" },
        .{ .yaml, "# yaml-language-server: $schema=s.json\na: 1\n", "s.json" },
        .{ .yaml, "---\n#yaml-language-server : a=b $schema=s.json x\na: [", "s.json" },
        .{ .yaml, "a: 1\n# yaml-language-server: $schema=s.json\n", null },
        .{ .yaml, "# yaml-language-server: schema=s.json\n", null },
        .{
            .json,
            "{\"a\": {\"$schema\": \"no\"}, \"$schema\": \"s\\u002ejson\", \"b\": ",
            "s.json",
        },
        .{ .json, "{\"$schema\": 1, \"a\": \"$schema\"}", null },
        .{ .json, "[\"$schema\"]", null },
        .{ .jsonc, "// c\n{ /* d */ \"$schema\": \"s.json\", // e\n /* open", "s.json" },
        .{ .zon, ".{ .@\"$schema\" = \"s.json\" }", "s.json" },
        .{ .ini, "a = 1\n", null },
    };
    for (cases) |case| {
        const got = try reference(a, case[0], case[1]);
        errdefer std.debug.print("{t}: {s}\n", .{ case[0], case[1] });
        if (case[2]) |want| try testing.expectEqualStrings(want, got.?) else {
            try testing.expectEqual(null, got);
        }
    }
}

test "a starter file names its schema, and loads as if it did not" {
    const Settings = struct { b: u16 = 1, a: struct { x: []const u8 = "y" } = .{} };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const of = try build(Settings, a);
    var closed = try of.clone(a);
    try closed.table.put(a, "additionalProperties", .{ .bool = false });
    const plain = try json.parse(a, "{\"b\": 1, \"a\": {\"x\": \"y\"}}", null);
    for ([_]Format{ .toml, .yaml, .json, .jsonc }) |format| {
        var out: std.Io.Writer.Allocating = .init(a);
        try writeStarter(a, &out.writer, format, of, .{ .reference = "../my s.json" });
        const text = out.written();
        const spaced = format == .toml or format == .yaml;
        const name: []const u8 = if (spaced) "../my%20s.json" else "../my s.json";
        try testing.expectEqualStrings(name, (try reference(a, format, text)).?);

        const tree = try format.parse(a, text, null);
        _ = try decoding.decode(Settings, a, tree, .{ .unknown = .reject }, null);
        var problems: std.ArrayList(Diagnostic) = .empty;
        try testing.expect(try validate(a, closed, tree, .{}, &problems));
        const inferred = try infer(a, tree);
        try testing.expect((try infer(a, plain)).eql(inferred));

        // Loaded: no setting, however it is read.
        for ([_]bool{ false, true }) |stream| {
            var config: @import("Config.zig") = .init(testing.allocator);
            defer config.deinit();
            var reader: std.Io.Reader = .fixed(text);
            if (stream)
                try config.loadReader("f", &reader, format, null)
            else
                try config.loadText("f", text, format, null);
            try testing.expect(plain.eql(try config.resolve()));
        }

        // Edited in place, and formatted: still first, still the same.
        const edit = @import("edit.zig");
        const change: edit.Edit = .{ .set = .{ .key = "aa", .value = .{ .int = 2 } } };
        const edited = (try edit.apply(a, format, text, change)).?;
        try testing.expectEqualStrings(name, (try reference(a, format, edited)).?);
        if (spaced) {
            const formatted = (try edit.reformat(a, format, edited)).?;
            const head = std.mem.indexOfScalar(u8, text, '\n').? + 1;
            try testing.expectStringStartsWith(formatted, text[0..head]);
        }
    }
    var out: std.Io.Writer.Allocating = .init(a);
    const bad: StarterOptions = .{ .reference = "x\ny: 1" };
    const failed = writeStarter(a, &out.writer, .yaml, of, bad);
    try testing.expectError(error.Unrepresentable, failed);
}

test "sorting leaves the schema's name on top" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sort = @import("edit.zig").sort;
    const text = "#:schema s.json\n# b's\n[b]\n\n[a]\n";
    const sorted = (try sort(arena.allocator(), .toml, text)).?;
    try testing.expectEqualStrings("#:schema s.json\n\n[a]\n\n# b's\n[b]\n", sorted);
}
