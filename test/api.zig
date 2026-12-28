//! What docs/stability.md promises, checked: the public declarations that it covers are as
//! `test/api/covered.txt` has them, and the ones it calls experimental exist and say so in
//! their doc comments.
//!
//! A line that changes or goes away in `covered.txt` breaks programs; one that comes is an
//! addition. `TERMANCY_UPDATE_GOLDEN=1 zig build api` writes the file. It is made on Linux:
//! some types differ between systems.

const std = @import("std");
const term = @import("term");
const Allocator = std.mem.Allocator;

const libraries = .{
    .cli = @import("cli"),
    .cfg = @import("cfg"),
    .field = @import("field"),
    .term = term,
    .tui = @import("tui"),
    .sys = @import("sys"),
};

/// The libraries' own parts ("Internal" in docs/stability.md), and groups of what `sys` has
/// under names of its own.
const internal = [_][]const u8{
    "cli.internal",                   "cfg.internal",         "cli.LineEditor",          "field.shell",
    "field.writeArg",                 "field.isString",       "sys.system",              "sys.security",
    "sys.distribution",               "sys.observability",    "cli.Context.occurrences", "cli.Command.Args.promptsFrom",
    "cli.Command.Positional.accepts", "cli.Command.validate", "cli.Command.shell",       "cli.Flag.validate",
    "cfg.edit.same",                  "cfg.edit.asStored",    "cfg.edit.pruneEmptied",   "cfg.Config.replaceFile",
    "cfg.Config.underSecret",         "cfg.path.isBare",      "cfg.path.writeSegment",   "cfg.locate.namesMatch",
};
/// Fields whose doc comments say that they are internal.
const state = [_][]const u8{
    "cli.Context.stdin",       "cli.Context.in_err",       "cli.Context.locks", "cli.Context.open_rows",
    "cli.Context.progress_at", "cli.Command.secret_state",
};
/// The libraries' own parts in the namespace of any format of `cfg`.
const format_helpers = [_][]const u8{
    "writeInline", "writeValue", "writeScalar", "writeString", "writeKey",     "writeName",  "writeFieldName",
    "isPlainKey",  "spans",      "Span",        "isDateTime",  "inlineTables", "rootString", "nestedPath",
};

/// The names in backquotes that each line of the "Experimental" section starts with, and those
/// in it after `Covered:`.
const Page = struct {
    experimental: std.StringArrayHashMapUnmanaged(bool) = .empty,
    covered: std.ArrayList([]const u8) = .empty,

    fn read(arena: Allocator, text: []const u8) !Page {
        var page: Page = .{};
        const start = std.mem.indexOf(u8, text, "\n## Experimental\n").?;
        const end = std.mem.indexOf(u8, text, "\n## Internal\n").?;
        var lines = std.mem.splitScalar(u8, text[start..end], '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "- `")) continue;
            const names, const rest = std.mem.cut(u8, line, ": ") orelse continue;
            var quoted = std.mem.splitScalar(u8, names, '`');
            while (quoted.next()) |_| {
                try page.experimental.put(arena, quoted.next() orelse break, false);
            }
            _, const covered = std.mem.cut(u8, rest, "Covered:") orelse continue;
            quoted = std.mem.splitScalar(u8, covered, '`');
            while (quoted.next()) |_| try page.covered.append(arena, quoted.next() orelse break);
        }
        return page;
    }
};

const Walk = struct {
    arena: Allocator,
    page: *Page,
    lines: std.ArrayList([]const u8) = .empty,
    /// Where each type was first met. Not by name: each library's root file is `root`.
    seen: std.AutoHashMapUnmanaged(*const u8, []const u8) = .empty,

    const Place = enum { covered, skipped, on_the_way };

    fn placeOf(walk: *Walk, path: []const u8) Place {
        for (walk.page.covered.items) |name| {
            if (isWithin(path, name)) return .covered;
        }
        const out = for (internal ++ state) |name| {
            if (isWithin(path, name)) break true;
        } else for (format_helpers) |name| {
            if (isFormatHelper(path, name)) break true;
        } else for (walk.page.experimental.keys(), walk.page.experimental.values()) |name, *found| {
            if (std.mem.eql(u8, path, name)) found.* = true;
            if (isWithin(path, name)) break true;
        } else false;
        if (!out) return .covered;
        for (walk.page.covered.items) |name| if (isWithin(name, path)) return .on_the_way;
        return .skipped;
    }

    fn add(walk: *Walk, path: []const u8, comptime format: []const u8, args: anytype) !void {
        if (walk.placeOf(path) != .covered) return;
        const what = try std.fmt.allocPrint(walk.arena, format, args);
        try walk.lines.append(walk.arena, try std.mem.concat(walk.arena, u8, &.{ path, what }));
    }

    fn container(walk: *Walk, comptime T: type, path: []const u8) error{OutOfMemory}!void {
        const place = walk.placeOf(path);
        if (place == .skipped) return;
        // A set that holds the same errors is the same type, wherever it is.
        if (@typeInfo(T) == .error_set) return walk.add(path, ": error set", .{});
        // What std's have is std's promise.
        if (T == libraries.cfg.Table or T == libraries.cfg.Array) return walk.add(path, ": {s}", .{@typeName(T)});
        if (place == .covered) {
            const entry = try walk.seen.getOrPut(walk.arena, idOf(T));
            if (entry.found_existing) return walk.add(path, " = {s}", .{entry.value_ptr.*});
            entry.value_ptr.* = path;
        }
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                try walk.add(path, ": struct", .{});
                if (T != libraries.cfg.Config) {
                    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                        try walk.add(try walk.join(path, name), ": {s}{s}", .{
                            @typeName(F), if (attrs.default_value_ptr != null) " (has a default)" else "",
                        });
                    }
                }
                try walk.declarations(T, info.decl_names, path);
            },
            .@"union" => |info| {
                try walk.add(path, ": union", .{});
                inline for (info.field_names, info.field_types) |name, F| {
                    try walk.add(try walk.join(path, name), ": {s}", .{@typeName(F)});
                }
                try walk.declarations(T, info.decl_names, path);
            },
            .@"enum" => |info| {
                try walk.add(path, ": enum", .{});
                inline for (info.field_names) |name| try walk.add(try walk.join(path, name), "", .{});
                try walk.declarations(T, info.decl_names, path);
            },
            else => try walk.add(path, ": {s}", .{@typeName(T)}),
        }
    }

    fn declarations(
        walk: *Walk,
        comptime T: type,
        comptime names: []const [:0]const u8,
        parent: []const u8,
    ) !void {
        @setEvalBranchQuota(100_000);
        inline for (names) |name| {
            const path = try walk.join(parent, name);
            const D = @TypeOf(@field(T, name));
            if (D == type) {
                try walk.container(@field(T, name), path);
            } else if (@typeInfo(D) == .@"fn") {
                try walk.function(@typeInfo(D).@"fn", path);
            } else if (@typeInfo(D) == .int or D == comptime_int) {
                try walk.add(path, ": {s} = {d}", .{ @typeName(D), @field(T, name) });
            } else {
                try walk.add(path, ": {s}", .{@typeName(D)});
            }
        }
    }

    /// Without the names of its error set, which may grow.
    fn function(walk: *Walk, comptime info: std.builtin.Type.Fn, path: []const u8) !void {
        if (walk.placeOf(path) != .covered) return;
        var text: std.Io.Writer.Allocating = .init(walk.arena);
        const w = &text.writer;
        inline for (info.param_types, 0..) |P, i| {
            if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll(if (P) |Known| @typeName(Known) else "anytype") catch return error.OutOfMemory;
        }
        const returns = if (info.return_type) |R| switch (@typeInfo(R)) {
            .error_union => |u| "!" ++ @typeName(u.payload),
            else => @typeName(R),
        } else "what its arguments say";
        try walk.add(path, ": fn ({s}) {s}", .{ text.written(), returns });
    }

    fn join(walk: *Walk, parent: []const u8, name: []const u8) ![]const u8 {
        return std.mem.concat(walk.arena, u8, &.{ parent, ".", name });
    }
};

/// Whether `path` is `cfg.<format>.<name>`, or under it.
fn isFormatHelper(path: []const u8, name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '.');
    if (!std.mem.eql(u8, parts.first(), "cfg")) return false;
    _ = parts.next();
    return std.mem.eql(u8, parts.next() orelse "", name);
}

/// The compiler numbers the types that have no name (`Step__struct_1351`), otherwise each time.
fn withoutNumbers(arena: Allocator, text: []u8) ![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var rest: []const u8 = text;
    while (std.mem.indexOf(u8, rest, "__")) |at| {
        const word = std.mem.indexOfNonePos(u8, rest, at, "_abcdefghijklmnopqrstuvwxyz") orelse rest.len;
        out.appendSliceAssumeCapacity(rest[0..word]);
        rest = rest[std.mem.indexOfNonePos(u8, rest, word, "0123456789") orelse rest.len ..];
    }
    out.appendSliceAssumeCapacity(rest);
    return out.items;
}

fn idOf(comptime T: type) *const u8 {
    const Of = struct {
        const Type = T;
        var id: u8 = 0;
    };
    return &Of.id;
}

/// Whether `path` is `name` or under it.
fn isWithin(path: []const u8, name: []const u8) bool {
    return std.mem.startsWith(u8, path, name) and
        (path.len == name.len or path[name.len] == '.');
}

const testing = std.testing;

test "what is covered is as it was, and what is experimental is there" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var page: Page = try .read(arena, try readFile(arena, "docs/stability.md"));
    var walk: Walk = .{ .arena = arena, .page = &page };
    inline for (@typeInfo(@TypeOf(libraries)).@"struct".field_names) |name| {
        try walk.container(@field(libraries, name), name);
    }
    if (@import("builtin").os.tag == .linux) {
        std.mem.sort([]const u8, walk.lines.items, {}, lessThan);
        const text = try withoutNumbers(arena, try std.mem.join(arena, "\n", walk.lines.items));
        try term.golden.expect(testing.io, "test/api/covered.txt", text, .{});
    }
    var missing = false;
    for (page.experimental.keys(), page.experimental.values()) |name, found| if (!found) {
        missing = true;
        std.debug.print("docs/stability.md: there is no {s}\n", .{name});
    };
    try testing.expect(!missing);
}

test "what is experimental says so, and nothing else does" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const page: Page = try .read(arena, try readFile(arena, "docs/stability.md"));
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (page.experimental.keys()) |path| try listed.put(arena, try marked(arena, path), {});

    var found: std.StringHashMapUnmanaged(void) = .empty;
    var wrong = false;
    inline for (@typeInfo(@TypeOf(libraries)).@"struct".field_names) |library| {
        var dir = try std.Io.Dir.cwd().openDir(io, "src/" ++ library, .{ .iterate = true });
        defer dir.close(io);
        var files = try dir.walk(arena);
        while (try files.next(io)) |file| {
            if (!std.mem.endsWith(u8, file.path, ".zig")) continue;
            const text = try dir.readFileAlloc(io, file.path, arena, .limited(4 << 20));
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (!isMark(line)) continue;
                const name = while (lines.next()) |after| {
                    if (declared(after)) |name| break name;
                } else "";
                const key = try std.mem.concat(arena, u8, &.{ library, ".", name });
                try found.put(arena, key, {});
                if (listed.contains(key)) continue;
                wrong = true;
                std.debug.print("src/{s}/{s}: {s} is marked, but is not in docs/stability.md\n", .{
                    library, file.path, name,
                });
            }
        }
    }
    for (page.experimental.keys()) |path| if (!found.contains(try marked(arena, path))) {
        wrong = true;
        std.debug.print("{s}: its doc comment does not say \"Experimental\"\n", .{path});
    };
    try testing.expect(!wrong);
}

/// `cli.Context.rows` is looked for as `cli.rows`: by library, not by file.
fn marked(arena: Allocator, path: []const u8) ![]const u8 {
    const library = path[0..std.mem.indexOfScalar(u8, path, '.').?];
    const name = path[std.mem.lastIndexOfScalar(u8, path, '.').? + 1 ..];
    return std.mem.concat(arena, u8, &.{ library, ".", name });
}

fn isMark(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "/// Experimental");
}

/// The name that a line declares: `pub const x = ...`, `pub fn x(...)`, or a field, `x: ...`.
fn declared(line: []const u8) ?[]const u8 {
    var text = std.mem.trimStart(u8, line, " ");
    if (std.mem.startsWith(u8, text, "//")) return null;
    for ([_][]const u8{ "pub ", "inline ", "const ", "fn ", "var " }) |word| {
        if (std.mem.startsWith(u8, text, word)) text = text[word.len..];
    }
    return text[0 .. std.mem.indexOfAny(u8, text, " :(=,") orelse text.len];
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn readFile(arena: Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20));
}
