//! Gives a project the commands of `src/api/`: lists them in `src/main.zig`, and imports the
//! modules they need in `build.zig`.
//!
//! The files are the user's. An edit is made where the syntax tree has what `termancy cli init`
//! writes there, however it was added to since; anything else is `unknown`, and left as it is,
//! for the user to do. What comes out has no syntax error, and a second run changes nothing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const project = @import("project.zig");
const templates = @import("templates.zig");

pub const Place = enum {
    /// Each group of the API is a command of the program's.
    root,
    /// All of them are in one group.
    group,
};

pub const Result = union(enum) {
    /// The commands are there.
    done,
    edited: []const u8,
    /// There, but not at the place asked for.
    elsewhere,
    unknown,
};

const operations_path = "api/operations.zig";
const operations = "@import(\"" ++ operations_path ++ "\")";

/// What to write by hand into `src/main.zig` where `mainZig` cannot.
pub fn advice(place: Place) []const u8 {
    return switch (place) {
        .root =>
        \\    .persistent_flags = @import("api/operations.zig").flags,
        \\    .subcommands = @import("api/operations.zig").commands ++ [_]cli.Command{ ... },
        \\  or, for a root command with persistent flags of its own, only
        \\    .subcommands = @import("api/operations.zig").commands_with_flags ++
        \\        [_]cli.Command{ ... },
        ,
        .group =>
        \\    .subcommands = .{ @import("api/operations.zig").command, ... },
        ,
    };
}

/// `source`, a `src/main.zig`, with the API's commands in its root command.
pub fn mainZig(arena: Allocator, source: []const u8, place: Place) Allocator.Error!Result {
    const f = try Source.parse(arena, source) orelse return .unknown;
    if (f.importOf(operations_path)) |at| {
        const is_group = f.uses(at, "command");
        const is_root = f.uses(at, "commands") or f.uses(at, "commands_with_flags");
        // In a way of the user's own.
        if (!is_group and !is_root) return .done;
        return if (is_group == (place == .group)) .done else .elsewhere;
    }
    var text = source;
    switch (place) {
        .group => text = project.insertAtMarker(
            arena,
            text,
            templates.subcommands_marker,
            operations ++ ".command,",
        ) catch |err| return unknownOr(err),
        .root => {
            const marker = f.markerAt(templates.subcommands_marker) orelse return .unknown;
            const list = f.subcommandsAround(marker) orelse return .unknown;
            const flags = !list.has_persistent;
            // `.{ ... }` as `<the API's> ++ [_]cli.Command{ ... }`.
            text = try std.mem.concat(arena, u8, &.{
                source[0..list.line],
                if (flags) source[list.line..list.name] else "",
                if (flags) ".persistent_flags = " ++ operations ++ ".flags,\n" else "",
                source[list.line..list.start],
                operations,
                if (flags) ".commands" else ".commands_with_flags",
                " ++ [_]",
                list.cli,
                ".Command",
                source[list.start + 1 ..],
            });
        },
    }
    // Its tests, if the file has a place for them.
    text = project.insertAtMarker(
        arena,
        text,
        templates.tests_marker,
        "_ = " ++ operations ++ ";",
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => text,
    };
    return finished(arena, &f, text);
}

/// `source`, a `build.zig`, with `modules` imported from where `cli` is into each module whose
/// root is `src/main.zig`.
pub fn buildZig(
    arena: Allocator,
    source: []const u8,
    modules: []const []const u8,
) Allocator.Error!Result {
    const f = try Source.parse(arena, source) orelse return .unknown;
    const tree = &f.tree;
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var found = false;
    for (0..tree.nodes.len) |i| {
        var buffer: [2]Ast.Node.Index = undefined;
        const init = tree.fullStructInit(&buffer, @fromBackingInt(@as(u32, @intCast(i)))) orelse
            continue;
        const root = f.field(init, "root_source_file") orelse continue;
        if (!f.isMainPath(root)) continue;
        const imports = f.field(init, "imports") orelse return .unknown;
        const first = tree.firstToken(imports);
        const last = tree.lastToken(imports);
        const own = f.importEntry(first, last, "cli") orelse return .unknown;
        found = true;
        const start = tree.tokenStart(own.first);
        const end = tree.tokenStart(own.last) + 1;
        // Those within a module that was copied already would be another's.
        if (start < copied) return .unknown;
        var line = start;
        while (line > 0 and (source[line - 1] == ' ' or source[line - 1] == '\t')) line -= 1;
        const alone = line == 0 or source[line - 1] == '\n';
        for (modules) |module| {
            if (f.hasName(first, last, module)) continue;
            try out.appendSlice(arena, source[copied..end]);
            copied = end;
            try out.appendSlice(arena, if (alone) ",\n" else ", ");
            if (alone) try out.appendSlice(arena, source[line..start]);
            const quoted = try std.mem.concat(arena, u8, &.{ "\"", module, "\"" });
            try out.appendSlice(
                arena,
                try std.mem.replaceOwned(u8, arena, source[start..end], "\"cli\"", quoted),
            );
        }
    }
    if (!found) return .unknown;
    if (copied == 0) return .done;
    try out.appendSlice(arena, source[copied..]);
    return finished(arena, &f, out.items);
}

/// The files, from `src/`, of the commands that a `src/main.zig` lists.
pub fn commandFiles(arena: Allocator, source: []const u8) Allocator.Error![]const []const u8 {
    const f = try Source.parse(arena, source) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (0..f.tree.tokens.len) |i| {
        const t: Ast.TokenIndex = @intCast(i);
        if (!f.isSeq(t, &.{ "@import", "(", null, ")", ".", "command" })) continue;
        const path = f.text(t + 2);
        if (path.len < 2 or path[0] != '"') continue;
        const inner = path[1 .. path.len - 1];
        if (std.mem.eql(u8, inner, operations_path) or !project.isSafeRelative(inner)) continue;
        try out.append(arena, inner);
    }
    return out.items;
}

/// What the `pub const command` of a command's file is called on the command line.
pub fn commandName(arena: Allocator, source: []const u8) Allocator.Error!?[]const u8 {
    const f = try Source.parse(arena, source) orelse return null;
    for (0..f.tree.tokens.len) |i| {
        const t: Ast.TokenIndex = @intCast(i);
        if (!f.isSeq(t, &.{
            "const", "command", "=", null, ".", "command", "(", ".", "{", ".", "name", "=",
        })) continue;
        return std.zig.string_literal.parseAlloc(arena, f.text(t + 12)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }
    return null;
}

/// Whether a `src/client.zig` has the function that the commands call.
pub fn hasConfigure(arena: Allocator, source: []const u8) Allocator.Error!bool {
    const f = try Source.parse(arena, source) orelse return false;
    for (0..f.tree.tokens.len) |i|
        if (f.isSeq(@intCast(i), &.{ "pub", "fn", "configure", "(" })) return true;
    return false;
}

fn unknownOr(err: project.InsertError) Allocator.Error!Result {
    return if (err == error.OutOfMemory) error.OutOfMemory else .unknown;
}

/// The edited `text` of `before`, if it is Zig still; formatted, if that was.
fn finished(arena: Allocator, before: *const Source, text: []const u8) Allocator.Error!Result {
    const f = try Source.parse(arena, text) orelse return .unknown;
    const zir = try std.zig.AstGen.generate(arena, f.tree);
    if (zir.hasCompileErrors()) return .unknown;
    const was_formatted = std.mem.eql(u8, try rendered(arena, before), before.tree.source);
    return .{ .edited = if (was_formatted) try rendered(arena, &f) else text };
}

fn rendered(arena: Allocator, f: *const Source) Allocator.Error![]const u8 {
    return f.tree.renderAlloc(arena);
}

/// A file and its syntax tree.
const Source = struct {
    tree: Ast,

    /// Null for what is not Zig.
    fn parse(arena: Allocator, source: []const u8) Allocator.Error!?Source {
        const tree: Ast = try .parse(arena, try arena.dupeSentinel(u8, source, 0), .{});
        return if (tree.errors.len > 0) null else .{ .tree = tree };
    }

    fn text(f: *const Source, t: Ast.TokenIndex) []const u8 {
        return f.tree.tokenSlice(t);
    }

    /// Whether the tokens from `t` are these; null is any one.
    fn isSeq(f: *const Source, t: Ast.TokenIndex, want: []const ?[]const u8) bool {
        if (t + want.len > f.tree.tokens.len) return false;
        for (want, 0..) |one, i| if (one) |token| {
            if (!std.mem.eql(u8, f.text(@intCast(t + i)), token)) return false;
        };
        return true;
    }

    /// The first token of an `@import` of `path`.
    fn importOf(f: *const Source, comptime path: []const u8) ?Ast.TokenIndex {
        for (0..f.tree.tokens.len) |i| {
            const t: Ast.TokenIndex = @intCast(i);
            if (f.isSeq(t, &.{ "@import", "(", "\"" ++ path ++ "\"", ")" })) return t;
        }
        return null;
    }

    /// Whether `.name` of the file imported at `at` is used, directly or by the constant that
    /// the import is.
    fn uses(f: *const Source, at: Ast.TokenIndex, name: []const u8) bool {
        const bound = if (at >= 3 and f.isSeq(at - 3, &.{ "const", null, "=" }))
            f.text(at - 2)
        else
            null;
        for (0..f.tree.tokens.len) |i| {
            const t: Ast.TokenIndex = @intCast(i);
            if (f.isSeq(t, &.{ "@import", "(", "\"" ++ operations_path ++ "\"", ")", ".", name }))
                return true;
            if (bound) |own| if (f.isSeq(t, &.{ own, ".", name }) and
                (t == 0 or !std.mem.eql(u8, f.text(t - 1), "."))) return true;
        }
        return false;
    }

    /// Where the only line that is just `marker` starts, after its indentation.
    fn markerAt(f: *const Source, marker: []const u8) ?usize {
        var found: ?usize = null;
        var start: usize = 0;
        var lines = std.mem.splitScalar(u8, f.tree.source, '\n');
        while (lines.next()) |line| : (start += line.len + 1) {
            if (!std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), marker)) continue;
            if (found != null) return null;
            found = start + std.mem.find(u8, line, marker).?;
        }
        return found;
    }

    /// Where the field `name` of a struct's literal has its value.
    fn field(f: *const Source, init: Ast.full.StructInit, name: []const u8) ?Ast.Node.Index {
        for (init.ast.fields) |value| {
            const t = f.tree.firstToken(value);
            if (t >= 3 and f.isSeq(t - 3, &.{ ".", name, "=" })) return value;
        }
        return null;
    }

    const List = struct {
        /// The start of the line with `.subcommands`, of the name, and of the list.
        line: usize,
        name: usize,
        start: usize,
        /// What `@import("cli")` is called.
        cli: []const u8,
        /// The command has persistent flags, or shares the line, so that none can be added.
        has_persistent: bool,
    };

    /// The `.subcommands = .{ ... }` of a `cli.command(.{ ... })` that `offset` is in.
    fn subcommandsAround(f: *const Source, offset: usize) ?List {
        const tree = &f.tree;
        var found: ?List = null;
        for (0..tree.nodes.len) |i| {
            var buffer: [2]Ast.Node.Index = undefined;
            const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
            const init = tree.fullStructInit(&buffer, node) orelse continue;
            const value = f.field(init, "subcommands") orelse continue;
            const first = tree.firstToken(value);
            const start = tree.tokenStart(first);
            if (offset < start or offset > tree.tokenStart(tree.lastToken(value))) continue;
            // A command within the list has one of its own.
            if (found) |outer| if (outer.start > start) continue;
            found = null;
            // Only a list: `a ++ .{ ... }` starts otherwise.
            if (!f.isSeq(first, &.{ ".", "{" })) continue;
            var list_buffer: [2]Ast.Node.Index = undefined;
            const is_empty = if (tree.fullStructInit(&list_buffer, value)) |s|
                s.ast.fields.len == 0
            else
                false;
            if (tree.fullArrayInit(&list_buffer, value) == null and !is_empty) continue;
            const open = tree.firstToken(node);
            if (open < 4 or !f.isSeq(open - 3, &.{ ".", "command", "(" })) continue;
            const cli = f.text(open - 4);
            if (!f.isCli(cli)) continue;
            const name = tree.tokenStart(first - 3);
            var line = name;
            while (line > 0 and (tree.source[line - 1] == ' ' or tree.source[line - 1] == '\t'))
                line -= 1;
            const alone = line == 0 or tree.source[line - 1] == '\n';
            found = .{
                .line = line,
                .name = name,
                .start = start,
                .cli = cli,
                .has_persistent = !alone or f.field(init, "persistent_flags") != null,
            };
        }
        return found;
    }

    /// Whether `name` is `const name = @import("cli")`.
    fn isCli(f: *const Source, name: []const u8) bool {
        for (0..f.tree.tokens.len) |i| if (f.isSeq(@intCast(i), &.{
            "const", name, "=", "@import", "(", "\"cli\"", ")", ";",
        })) return true;
        return false;
    }

    /// Whether `node` is `b.path("src/main.zig")`.
    fn isMainPath(f: *const Source, node: Ast.Node.Index) bool {
        const first = f.tree.firstToken(node);
        return f.tree.lastToken(node) == first + 5 and
            f.isSeq(first, &.{ null, ".", "path", "(", "\"src/main.zig\"", ")" });
    }

    const Range = struct { first: Ast.TokenIndex, last: Ast.TokenIndex };

    /// The entry `.{ .name = "cli", .module = x.module("cli") }` between two tokens.
    fn importEntry(
        f: *const Source,
        first: Ast.TokenIndex,
        last: Ast.TokenIndex,
        comptime name: []const u8,
    ) ?Range {
        const quoted = "\"" ++ name ++ "\"";
        var t = first;
        while (t <= last) : (t += 1) {
            if (!f.isSeq(t, &.{ ".", "{", ".", "name", "=", quoted, ",", ".", "module", "=" }))
                continue;
            const end: Ast.TokenIndex = t + 15;
            if (!f.isSeq(t + 10, &.{ null, ".", "module", "(", quoted, ")" })) return null;
            const comma: Ast.TokenIndex = if (f.isSeq(end + 1, &.{","})) 1 else 0;
            if (!f.isSeq(end + 1 + comma, &.{"}"})) return null;
            return .{ .first = t, .last = end + 1 + comma };
        }
        return null;
    }

    fn hasName(
        f: *const Source,
        first: Ast.TokenIndex,
        last: Ast.TokenIndex,
        name: []const u8,
    ) bool {
        var t = first;
        while (t + 3 <= last) : (t += 1) {
            if (!f.isSeq(t, &.{ ".", "name", "=" })) continue;
            const quoted = f.text(t + 3);
            if (quoted.len == name.len + 2 and std.mem.eql(u8, quoted[1 .. quoted.len - 1], name))
                return true;
        }
        return false;
    }
};

const testing = std.testing;

fn expectEdit(expected: []const u8, result: Result, arena: Allocator) !void {
    if (result != .edited) {
        try testing.expectEqual(.edited, std.meta.activeTag(result));
        return;
    }
    try testing.expectEqualStrings(expected, result.edited);
    // As zig fmt has it.
    const f = (try Source.parse(arena, result.edited)).?;
    try testing.expectEqualStrings(try f.tree.renderAlloc(arena), result.edited);
}

test "the root command of a new project" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\const cli = @import("cli");
        \\pub const root = cli.command(.{
        \\    .name = "a",
        \\    .subcommands = .{
        \\        @import("cmd/hello.zig").command,
        \\        // termancy:subcommands
        \\    },
        \\});
        \\test {
        \\    // termancy:tests
        \\}
        \\
    ;
    const at_root = try mainZig(arena, source, .root);
    try expectEdit(
        \\const cli = @import("cli");
        \\pub const root = cli.command(.{
        \\    .name = "a",
        \\    .persistent_flags = @import("api/operations.zig").flags,
        \\    .subcommands = @import("api/operations.zig").commands ++ [_]cli.Command{
        \\        @import("cmd/hello.zig").command,
        \\        // termancy:subcommands
        \\    },
        \\});
        \\test {
        \\    _ = @import("api/operations.zig");
        \\    // termancy:tests
        \\}
        \\
    , at_root, arena);
    try testing.expectEqual(.done, try mainZig(arena, at_root.edited, .root));
    try testing.expectEqual(.elsewhere, try mainZig(arena, at_root.edited, .group));
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{"cmd/hello.zig"}),
        try commandFiles(arena, at_root.edited),
    );

    const grouped = try mainZig(arena, source, .group);
    try testing.expect(std.mem.find(u8, grouped.edited,
        \\        @import("api/operations.zig").command,
        \\        // termancy:subcommands
    ) != null);
    try testing.expectEqual(.done, try mainZig(arena, grouped.edited, .group));
    try testing.expectEqual(.elsewhere, try mainZig(arena, grouped.edited, .root));
}

test "a root command that was changed" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // Its own persistent flags, another name for `cli`, and groups written in place.
    try expectEdit(
        \\const c = @import("cli");
        \\const Globals = struct {};
        \\pub const root = c.command(.{
        \\    .persistent_flags = Globals,
        \\    .subcommands = @import("api/operations.zig").commands_with_flags ++ [_]c.Command{
        \\        c.command(.{ .name = "b", .subcommands = .{} }),
        \\        // termancy:subcommands
        \\    },
        \\    .name = "a",
        \\});
        \\
    , try mainZig(arena,
        \\const c = @import("cli");
        \\const Globals = struct {};
        \\pub const root = c.command(.{
        \\    .persistent_flags = Globals,
        \\    .subcommands = .{
        \\        c.command(.{ .name = "b", .subcommands = .{} }),
        \\        // termancy:subcommands
        \\    },
        \\    .name = "a",
        \\});
        \\
    , .root), arena);
    // None left.
    const empty = try mainZig(arena,
        \\const cli = @import("cli");
        \\pub const root = cli.command(.{ .name = "a", .subcommands = .{
        \\    // termancy:subcommands
        \\} });
        \\
    , .root);
    try testing.expect(std.mem.find(u8, empty.edited, "commands_with_flags ++ [_]cli.Command{\n") !=
        null);
}

test "what is not known is left alone" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{
        "",
        "not zig",
        // No marker, or two, or one in a text.
        "const cli = @import(\"cli\");\nconst r = cli.command(.{ .subcommands = .{ a, b } });\n",
        "const cli = @import(\"cli\");\nconst r = cli.command(.{ .subcommands = .{\n" ++
            "// termancy:subcommands\n// termancy:subcommands\n} });\n",
        "const s =\n    \\\\// termancy:subcommands\n;\n",
        // Not a list, not the command's, and not `cli`'s.
        "const cli = @import(\"cli\");\nconst r = cli.command(.{ .subcommands = x ++ .{\n" ++
            "// termancy:subcommands\n} });\n",
        "const cli = @import(\"cli\");\nconst r = other(.{ .subcommands = .{\n" ++
            "// termancy:subcommands\n} });\n",
        "const cli = @import(\"clix\");\nconst r = cli.command(.{ .subcommands = .{\n" ++
            "// termancy:subcommands\n} });\n",
    }) |source| try testing.expectEqual(.unknown, try mainZig(arena, source, .root));
    for ([_][]const u8{
        "",
        "const x = b.createModule(.{ .root_source_file = b.path(\"src/main.zig\") });\n",
        "const x = b.createModule(.{ .root_source_file = b.path(\"src/main.zig\"),\n" ++
            ".imports = &.{.{ .name = \"cli\", .module = cli_module }} });\n",
        "const x = b.createModule(.{ .root_source_file = b.path(\"src/other.zig\"),\n" ++
            ".imports = &.{.{ .name = \"cli\", .module = t.module(\"cli\") }} });\n",
    }) |source| try testing.expectEqual(.unknown, try buildZig(arena, source, &.{"sys"}));
}

test buildZig {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const made = try templates.render(arena, templates.buildZig, .{
        "a", @as(templates.Kind, .plain),
    });
    const edited = try buildZig(arena, made, &.{ "cli", "field", "sys" });
    const line = "            .{ .name = \"sys\", .module = termancy.module(\"sys\") },\n";
    const at = std.mem.find(u8, edited.edited, line).?;
    try testing.expectEqualStrings(made, try std.mem.concat(arena, u8, &.{
        edited.edited[0..at], edited.edited[at + line.len ..],
    }));
    try testing.expectEqual(.done, try buildZig(arena, edited.edited, &.{ "cli", "sys" }));

    try expectEdit(
        \\const b = @import("b");
        \\const t = @import("t");
        \\const m = b.createModule(.{
        \\    .root_source_file = b.path("src/main.zig"),
        \\    .imports = &.{ .{ .name = "cli", .module = t.module("cli") }, .{ .name = "sys", .module = t.module("sys") }, .{ .name = "cfg", .module = t.module("cfg") } },
        \\});
        \\
    , try buildZig(arena,
        \\const b = @import("b");
        \\const t = @import("t");
        \\const m = b.createModule(.{
        \\    .root_source_file = b.path("src/main.zig"),
        \\    .imports = &.{.{ .name = "cli", .module = t.module("cli") }},
        \\});
        \\
    , &.{ "sys", "cfg" }), arena);
}

test "a file that is not as it was is edited into Zig, once, or not at all" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    var bits: std.ArrayList([]const u8) = .empty;
    defer bits.deinit(testing.allocator);
    var words = std.mem.splitScalar(u8, "{ } ( ) , . ; \" & // \n \r \x00 .{ .{} cli ++ \\\\a\n x " ++
        ".name=1, .imports=&.{}, src/main.zig // termancy:subcommands\n", ' ');
    while (words.next()) |word| try bits.append(testing.allocator, word);
    for (0..300) |_| {
        defer _ = state.reset(.retain_capacity);
        const arena = state.allocator();
        const is_build = random.boolean();
        const place: Place = if (random.boolean()) .root else .group;
        const made = if (is_build)
            try templates.render(arena, templates.buildZig, .{ "a", @as(templates.Kind, .plain) })
        else
            try templates.render(arena, templates.mainZig, .{"a"});
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, made);
        for (0..random.uintLessThan(usize, 4)) |_| {
            const at = random.uintLessThan(usize, text.items.len);
            const cut = @min(random.uintLessThan(usize, 12), text.items.len - at);
            const word = bits.items[random.uintLessThan(usize, bits.items.len)];
            const bit = if (random.boolean()) word else "";
            try text.replaceRange(arena, at, cut, bit);
        }
        const modules = [_][]const u8{ "cli", "field", "sys", "cfg" };
        const once = if (is_build)
            try buildZig(arena, text.items, &modules)
        else
            try mainZig(arena, text.items, place);
        if (once != .edited) continue;
        const tree: Ast = try .parse(arena, try arena.dupeSentinel(u8, once.edited, 0), .{});
        try testing.expectEqual(0, tree.errors.len);
        const twice = if (is_build)
            try buildZig(arena, once.edited, &modules)
        else
            try mainZig(arena, once.edited, place);
        try testing.expectEqual(.done, twice);
    }
}

test commandName {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const leaf = try templates.render(arena, templates.starterFile, .{ templates.starter.hello, "demo" });
    try testing.expectEqualStrings("hello", (try commandName(arena, leaf)).?);
    try testing.expectEqual(null, try commandName(arena, "pub const command = 1;"));
    const client = try templates.render(arena, templates.clientZig, .{ false, false });
    try testing.expect(try hasConfigure(arena, client));
    try testing.expect(!try hasConfigure(arena, "const x = \"pub fn configure(\";"));
}
