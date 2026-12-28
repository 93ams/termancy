//! TextMate grammars (`.tmLanguage.json`), as editors use them for highlighting: rules of
//! `match` patterns and `begin`/`end` (or `begin`/`while`) regions, each naming scopes
//! (`string.quoted.double`, `keyword.control`), with `captures`, nested `patterns`,
//! `include`s of the `repository`, `$self`, and `$base`. Patterns are Oniguruma's syntax,
//! run by `Regex`; a rule whose pattern uses what `Regex` lacks never matches, and `skipped`
//! counts them.
//!
//! ```zig
//! var grammar = try term.highlight.Grammar.load(gpa, json);
//! defer grammar.deinit();
//! try grammar.write(gpa, w, source, .dracula);
//! ```
//!
//! Scopes are drawn in a `highlight.Theme` by what they are (`comment`, `string`,
//! `keyword`, ...), or in a TextMate-style theme of scope selectors (`writeScoped`), the
//! most specific selector of the innermost scope winning.
//!
//! Text is matched a line at a time, the newline included, as TextMate does. Includes of
//! other grammars (`source.js`) are not followed (`external` counts them), patterns inside
//! `captures` are not applied, and `$1` in scope names is not replaced.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Regex = @import("Regex.zig");
const Style = @import("Style.zig");
const ansi = @import("ansi.zig");
const highlight = @import("highlight.zig");
const markdown = @import("markdown.zig");

const Grammar = @This();

arena: std.heap.ArenaAllocator,
/// The grammar's own name (`Zig`), or its scope's last part.
name: []const u8,
/// `source.zig`.
scope_name: []const u8,
/// File extensions it is for, without the dot.
file_types: []const []const u8,
rules: []Rule,
/// The rule of the grammar's top-level patterns.
root: u32,
/// Rules that never match because a pattern did not compile.
skipped: usize,
/// Includes of other grammars, which are not followed.
external: usize,

const Rule = struct {
    name: ?[]const u8 = null,
    content_name: ?[]const u8 = null,
    match: ?*Regex = null,
    begin: ?*Regex = null,
    /// Compiled once, or at each `begin` when it refers to `begin`'s captures.
    end: ?Pattern = null,
    @"while": ?Pattern = null,
    captures: []const Capture = &.{},
    begin_captures: []const Capture = &.{},
    end_captures: []const Capture = &.{},
    while_captures: []const Capture = &.{},
    patterns: []const u32 = &.{},
    /// The rules `patterns` stand for, includes followed: those that match or begin.
    flat: []const u32 = &.{},
    apply_end_last: bool = false,
    broken: bool = false,
};

const Pattern = struct {
    source: []const u8,
    /// Null when the source refers to `begin`'s captures.
    regex: ?*Regex,
};

const Capture = struct { index: u16, name: []const u8 };

/// What loading a grammar can fail with.
pub const LoadError = error{InvalidGrammar} || Allocator.Error;

/// Loads a grammar from its JSON. Everything it keeps is its own.
pub fn load(gpa: Allocator, json: []const u8) LoadError!Grammar {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidGrammar,
        };
    if (value != .object) return error.InvalidGrammar;
    const top = &value.object;
    var loader: Loader = .{ .gpa = gpa, .arena = arena };
    // The root first, so `$self` is rule 0.
    _ = try loader.reserve(top);
    try loader.fill(0, top, &.{});
    for (loader.rules.items) |*rule| {
        var flat: std.ArrayList(u32) = .empty;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try flatten(loader.rules.items, rule.patterns, arena, &flat, &seen);
        rule.flat = flat.items;
    }
    const scope_name = stringField(top, "scopeName") orelse "";
    var file_types: std.ArrayList([]const u8) = .empty;
    if (top.get("fileTypes")) |types| if (types == .array) for (types.array.items) |t| {
        if (t == .string) try file_types.append(arena, t.string);
    };
    return .{
        .arena = arena_state,
        .name = stringField(top, "name") orelse
            scope_name[if (std.mem.lastIndexOfScalar(u8, scope_name, '.')) |d| d + 1 else 0..],
        .scope_name = scope_name,
        .file_types = file_types.items,
        .rules = loader.rules.items,
        .root = 0,
        .skipped = loader.skipped,
        .external = loader.external,
    };
}

/// Frees the grammar, its compiled patterns with it.
pub fn deinit(g: *Grammar) void {
    g.arena.deinit();
    g.* = undefined;
}

/// Whether `name` picks this grammar: its name, a file type, or its scope's last part,
/// without case.
pub fn matches(g: *const Grammar, name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(g.name, name)) return true;
    for (g.file_types) |t| if (std.ascii.eqlIgnoreCase(t, name)) return true;
    const last = g.scope_name[if (std.mem.lastIndexOfScalar(u8, g.scope_name, '.')) |d|
        d + 1
    else
        0..];
    return std.ascii.eqlIgnoreCase(last, name);
}

const Loader = struct {
    gpa: Allocator,
    arena: Allocator,
    rules: std.ArrayList(Rule) = .empty,
    done: std.AutoHashMapUnmanaged(*const std.json.ObjectMap, u32) = .empty,
    skipped: usize = 0,
    external: usize = 0,

    fn reserve(l: *Loader, object: *const std.json.ObjectMap) Allocator.Error!u32 {
        const index: u32 = @intCast(l.rules.items.len);
        try l.rules.append(l.arena, .{});
        try l.done.put(l.arena, object, index);
        return index;
    }

    /// The rule of a pattern object: an include's target, or a rule of its own. Null for
    /// what cannot be followed.
    fn ruleOf(
        l: *Loader,
        object: *const std.json.ObjectMap,
        repositories: []const *const std.json.ObjectMap,
    ) LoadError!?u32 {
        if (stringField(object, "include")) |target| {
            if (std.mem.eql(u8, target, "$self") or std.mem.eql(u8, target, "$base")) return 0;
            if (target.len > 0 and target[0] == '#') {
                var i = repositories.len;
                while (i > 0) {
                    i -= 1;
                    const entry = repositories[i].getPtr(target[1..]) orelse continue;
                    if (entry.* != .object) return null;
                    return try l.ruleOf(&entry.object, repositories[0 .. i + 1]);
                }
                return null;
            }
            l.external += 1;
            return null;
        }
        if (l.done.get(object)) |index| return index;
        const index = try l.reserve(object);
        try l.fill(index, object, repositories);
        return index;
    }

    fn fill(
        l: *Loader,
        index: u32,
        object: *const std.json.ObjectMap,
        outer: []const *const std.json.ObjectMap,
    ) LoadError!void {
        var rule: Rule = .{
            .name = stringField(object, "name"),
            .content_name = stringField(object, "contentName"),
        };
        if (object.get("applyEndPatternLast")) |v| rule.apply_end_last = switch (v) {
            .bool => |b| b,
            .integer => |n| n != 0,
            else => false,
        };
        if (stringField(object, "match")) |source| {
            rule.match = try l.compile(source, &rule.broken);
        } else if (stringField(object, "begin")) |source| {
            rule.begin = try l.compile(source, &rule.broken);
            const end_source = stringField(object, "end");
            const while_source = stringField(object, "while");
            if (end_source) |e| rule.end = try l.pattern(e, &rule.broken);
            if (while_source) |e| rule.@"while" = try l.pattern(e, &rule.broken);
            if (end_source == null and while_source == null) rule.broken = true;
        }
        rule.captures = try l.captures(object, "captures");
        rule.begin_captures = try l.captures(object, "beginCaptures");
        rule.end_captures = try l.captures(object, "endCaptures");
        rule.while_captures = try l.captures(object, "whileCaptures");
        if (rule.begin_captures.len == 0) rule.begin_captures = rule.captures;
        if (rule.end_captures.len == 0) rule.end_captures = rule.captures;
        if (rule.while_captures.len == 0) rule.while_captures = rule.captures;
        if (rule.broken) l.skipped += 1;

        var repositories: std.ArrayList(*const std.json.ObjectMap) = .empty;
        try repositories.appendSlice(l.arena, outer);
        if (object.getPtr("repository")) |repo| if (repo.* == .object) {
            try repositories.append(l.arena, &repo.object);
        };
        var patterns: std.ArrayList(u32) = .empty;
        if (object.getPtr("patterns")) |list| if (list.* == .array) for (list.array.items) |*p| {
            if (p.* != .object) continue;
            if (try l.ruleOf(&p.object, repositories.items)) |r| try patterns.append(l.arena, r);
        };
        rule.patterns = patterns.items;
        l.rules.items[index] = rule;
    }

    fn compile(l: *Loader, source: []const u8, broken: *bool) Allocator.Error!?*Regex {
        const re = Regex.compile(l.arena, source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPattern => {
                broken.* = true;
                return null;
            },
        };
        const slot = try l.arena.create(Regex);
        slot.* = re;
        return slot;
    }

    /// An `end` or `while` pattern: compiled now, or checked now with its references to
    /// `begin` replaced, and compiled when a region begins.
    fn pattern(l: *Loader, source: []const u8, broken: *bool) Allocator.Error!Pattern {
        if (!hasBackrefs(source)) {
            return .{ .source = source, .regex = try l.compile(source, broken) };
        }
        const sample = try substitute(l.arena, source, &.{}, "");
        _ = try l.compile(sample, broken);
        return .{ .source = source, .regex = null };
    }

    fn captures(l: *Loader, object: *const std.json.ObjectMap, key: []const u8) ![]const Capture {
        const map = object.get(key) orelse return &.{};
        if (map != .object) return &.{};
        var list: std.ArrayList(Capture) = .empty;
        var it = map.object.iterator();
        while (it.next()) |entry| {
            const n = std.fmt.parseInt(u16, entry.key_ptr.*, 10) catch continue;
            if (n > Regex.max_groups or entry.value_ptr.* != .object) continue;
            const name = stringField(&entry.value_ptr.object, "name") orelse continue;
            try list.append(l.arena, .{ .index = n, .name = name });
        }
        return list.items;
    }
};

fn stringField(object: *const std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// The rules `patterns` stand for: rules that match or begin, and the patterns of rules
/// that only hold patterns, followed once each.
fn flatten(
    rules: []const Rule,
    patterns: []const u32,
    arena: Allocator,
    out: *std.ArrayList(u32),
    seen: *std.AutoHashMapUnmanaged(u32, void),
) Allocator.Error!void {
    for (patterns) |index| {
        if ((try seen.getOrPut(arena, index)).found_existing) continue;
        const rule = rules[index];
        if (rule.broken) continue;
        if (rule.match != null or rule.begin != null) {
            try out.append(arena, index);
        } else try flatten(rules, rule.patterns, arena, out, seen);
    }
}

fn hasBackrefs(source: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < source.len) : (i += 1) {
        if (source[i] != '\\') continue;
        if (std.ascii.isDigit(source[i + 1]) and source[i + 1] != '0') return true;
        i += 1;
    }
    return false;
}

/// `source` with each `\N` replaced by group N of `groups` in `line`, escaped.
fn substitute(
    gpa: Allocator,
    source: []const u8,
    groups: []const ?Regex.Match,
    line: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (c == '\\' and i + 1 < source.len) {
            const d = source[i + 1];
            if (std.ascii.isDigit(d) and d != '0') {
                const n = d - '0';
                if (n < groups.len) if (groups[n]) |m| {
                    for (line[m.start..m.end]) |b| {
                        if (b < 0x80 and !std.ascii.isAlphanumeric(b)) try out.append(gpa, '\\');
                        try out.append(gpa, b);
                    }
                };
                i += 1;
                continue;
            }
            try out.appendSlice(gpa, source[i .. i + 2]);
            i += 1;
            continue;
        }
        try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

/// A selector of a TextMate-style theme and its style: `comment`, `string.quoted`, or
/// several separated by commas.
pub const ScopeStyle = struct {
    scope: []const u8,
    style: Style,
};

/// The scopes of a `highlight.Theme`'s kinds, most specific first where they nest.
const kind_scopes = [_]struct { []const u8, highlight.Kind }{
    .{ "comment", .comment },
    .{ "punctuation.definition.comment", .comment },
    .{ "string", .string },
    .{ "punctuation.definition.string", .string },
    .{ "constant.character.escape", .escape },
    .{ "constant.numeric", .number },
    .{ "constant", .constant },
    .{ "keyword.operator", .operator },
    .{ "keyword", .keyword },
    .{ "storage.type", .type },
    .{ "storage", .keyword },
    .{ "entity.name.type", .type },
    .{ "entity.name.class", .type },
    .{ "support.type", .type },
    .{ "support.class", .type },
    .{ "entity.name.function", .function },
    .{ "support.function", .builtin },
    .{ "support", .builtin },
    .{ "variable.language", .builtin },
    .{ "entity.name.tag", .tag },
    .{ "entity.other.attribute-name", .attribute },
    .{ "punctuation", .punctuation },
    .{ "markup.inserted", .inserted },
    .{ "markup.deleted", .deleted },
    .{ "markup.heading", .heading },
    .{ "entity.name.section", .heading },
};

/// The kind of source a stack of scopes (outermost first) is, for `highlight.Theme`.
pub fn kindOf(scopes: []const []const u8) highlight.Kind {
    var i = scopes.len;
    while (i > 0) {
        i -= 1;
        var best: ?highlight.Kind = null;
        var best_len: usize = 0;
        for (kind_scopes) |entry| {
            if (selects(entry[0], scopes[i]) and entry[0].len > best_len) {
                best = entry[1];
                best_len = entry[0].len;
            }
        }
        if (best) |kind| return kind;
    }
    return .text;
}

/// The style of a stack of scopes in a TextMate-style theme: of the innermost scope any
/// selector selects, the longest selector's; `default` when none does.
pub fn styleOf(scopes: []const []const u8, theme: []const ScopeStyle, default: Style) Style {
    var i = scopes.len;
    while (i > 0) {
        i -= 1;
        var best: ?Style = null;
        var best_len: usize = 0;
        for (theme) |entry| {
            var selectors = std.mem.splitScalar(u8, entry.scope, ',');
            while (selectors.next()) |raw| {
                // shortcut: a descendant selector (`meta.tag string`) is matched by its last
                // scope only; match the whole stack if themes need it.
                const trimmed = std.mem.trim(u8, raw, " \t");
                const last = trimmed[if (std.mem.lastIndexOfScalar(u8, trimmed, ' ')) |s|
                    s + 1
                else
                    0..];
                if (selects(last, scopes[i]) and last.len > best_len) {
                    best = entry.style;
                    best_len = last.len;
                }
            }
        }
        if (best) |style| return style;
    }
    return default;
}

/// Whether the selector `selector` selects `scope`: it is the scope, or its dotted prefix.
fn selects(selector: []const u8, scope: []const u8) bool {
    if (selector.len == 0 or !std.mem.startsWith(u8, scope, selector)) return false;
    return scope.len == selector.len or scope[selector.len] == '.';
}

/// Writes `source` highlighted in `theme`, each token in its kind's style (`kindOf`).
pub fn write(
    g: *const Grammar,
    gpa: Allocator,
    w: *Writer,
    source: []const u8,
    theme: highlight.Theme,
) (Writer.Error || Allocator.Error)!void {
    var painter: Painter = .{ .w = w, .theme = .{ .kinds = theme } };
    try g.tokenize(gpa, source, &painter);
    try painter.finish();
}

/// Writes `source` highlighted in a TextMate-style theme (`styleOf`).
pub fn writeScoped(
    g: *const Grammar,
    gpa: Allocator,
    w: *Writer,
    source: []const u8,
    theme: []const ScopeStyle,
    default: Style,
) (Writer.Error || Allocator.Error)!void {
    var painter: Painter = .{ .w = w, .theme = .{ .scoped = .{ theme, default } } };
    try g.tokenize(gpa, source, &painter);
    try painter.finish();
}

/// Tokens written in their styles, one style change at a time.
const Painter = struct {
    w: *Writer,
    theme: union(enum) {
        kinds: highlight.Theme,
        scoped: struct { []const ScopeStyle, Style },
    },
    current: Style = .{},

    pub fn token(p: *Painter, text: []const u8, scopes: []const []const u8) Writer.Error!void {
        const style = switch (p.theme) {
            .kinds => |t| t.styleOf(kindOf(scopes)),
            .scoped => |t| styleOf(scopes, t[0], t[1]),
        };
        if (!std.meta.eql(style, p.current)) {
            if (p.current.hasSgr()) try p.w.writeAll(ansi.reset);
            try style.writeSgr(p.w);
            p.current = style;
        }
        try p.w.writeAll(text);
    }

    fn finish(p: *Painter) Writer.Error!void {
        if (p.current.hasSgr()) try p.w.writeAll(ansi.reset);
        p.current = .{};
    }
};

/// Splits `source` into tokens, calling `sink.token(text, scopes) Writer.Error!void` for
/// each in order:
/// the tokens put together are the source, and `scopes` (outermost first, the grammar's
/// scope name first) is valid only during the call.
pub fn tokenize(
    g: *const Grammar,
    gpa: Allocator,
    source: []const u8,
    sink: anytype,
) (Writer.Error || Allocator.Error)!void {
    var t: Tokenizer = try .init(g, gpa);
    defer t.deinit();
    var lines = std.mem.splitScalar(u8, source, '\n');
    var at: usize = 0;
    while (lines.next()) |raw| {
        const end = @min(at + raw.len + 1, source.len);
        if (end == at) break;
        try t.line(source[at..end], sink);
        at = end;
    }
}

/// Splits a text into tokens a line at a time, for a text that changes: what one line leaves
/// for the next is `stack`. A copy of it, put back, goes on from there, and where two are the
/// same (`Frame.same`) so is all that follows the same text.
pub const Tokenizer = struct {
    g: *const Grammar,
    gpa: Allocator,
    /// Holds `patterns`.
    arena: std.heap.ArenaAllocator,
    /// End and while patterns made from what a `begin` captured, by their source; null for
    /// one that does not compile.
    patterns: std.StringHashMapUnmanaged(?*const Regex) = .empty,
    scopes: std.ArrayList([]const u8) = .empty,
    /// The regions begun and not yet ended, the innermost last.
    stack: std.ArrayList(Frame) = .empty,
    /// Each pattern's last search on the line.
    found: std.AutoHashMapUnmanaged(*const Regex, struct {
        from: usize,
        match: ?Regex.Match,
    }) = .empty,

    /// A region begun and not yet ended.
    pub const Frame = struct {
        rule: u32,
        end: ?*const Regex,
        @"while": ?*const Regex,
        /// `scopes` up to the region's name, before its content name.
        inner: usize,

        pub fn same(a: []const Frame, b: []const Frame) bool {
            if (a.len != b.len) return false;
            return for (a, b) |x, y| {
                if (!std.meta.eql(x, y)) break false;
            } else true;
        }
    };

    const Candidate = struct { match: Regex.Match, rule: u32, end: bool };

    /// At the start of a text. Free with `deinit`; `g` must outlive it.
    pub fn init(g: *const Grammar, gpa: Allocator) Allocator.Error!Tokenizer {
        var t: Tokenizer = .{ .g = g, .gpa = gpa, .arena = .init(gpa) };
        try t.scopes.append(gpa, g.scope_name);
        return t;
    }

    pub fn deinit(t: *Tokenizer) void {
        t.arena.deinit();
        t.patterns.deinit(t.gpa);
        t.found.deinit(t.gpa);
        t.scopes.deinit(t.gpa);
        t.stack.deinit(t.gpa);
    }

    /// The tokens of the next line, its newline included, to `sink` as `tokenize` does.
    pub fn line(
        t: *Tokenizer,
        text: []const u8,
        sink: anytype,
    ) (Writer.Error || Allocator.Error)!void {
        t.found.clearRetainingCapacity();
        var pos: usize = 0;
        var anchor: ?usize = null;
        var groups: [Regex.max_groups + 1]?Regex.Match = undefined;
        // Regions with `while` go on only while it matches at the start of each line.
        var i: usize = 0;
        while (i < t.stack.items.len) : (i += 1) {
            const f = t.stack.items[i];
            const re = f.@"while" orelse continue;
            const m = re.searchCaptures(text, pos, .{ .anchor = pos }, &groups);
            if (m != null and m.?.start == pos) {
                try t.restoreScopes();
                t.scopes.items.len = f.inner;
                try t.emitMatch(text, &groups, null, t.g.rules[f.rule].while_captures, sink);
                pos = m.?.end;
                anchor = pos;
                continue;
            }
            t.stack.items.len = i;
            break;
        }
        try t.restoreScopes();

        var stuck: usize = 0;
        // Where a region last began, so one that begins and ends in place stops.
        var last_begin: ?struct { usize, u32 } = null;
        while (pos < text.len) {
            const best = try t.next(text, pos, anchor, &groups) orelse {
                try t.emit(text[pos..], sink);
                return;
            };
            try t.emit(text[pos..best.match.start], sink);
            const rule = t.g.rules[best.rule];
            const before_depth = t.stack.items.len;
            const empty = best.match.end == pos;
            const again = rule.begin != null and !best.end and empty and last_begin != null and
                last_begin.?[0] == pos and last_begin.?[1] == best.rule;
            if (again or stuck > 16) {
                // A match that takes nothing and changes nothing, or that keeps
                // beginning and ending regions in place, cannot go round forever.
                const len = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
                const step = @min(len, text.len - pos);
                try t.emit(text[pos..][0..step], sink);
                pos += step;
                stuck = 0;
                anchor = pos;
                continue;
            }
            if (best.end) {
                const f = t.stack.pop().?;
                t.scopes.items.len = f.inner;
                try t.emitMatch(text, &groups, null, rule.end_captures, sink);
                try t.restoreScopes();
            } else if (rule.match != null) {
                try t.emitMatch(text, &groups, rule.name, rule.captures, sink);
            } else {
                if (rule.name) |n| try t.scopes.append(t.gpa, n);
                const inner = t.scopes.items.len;
                try t.emitMatch(text, &groups, null, rule.begin_captures, sink);
                if (rule.content_name) |n| try t.scopes.append(t.gpa, n);
                const while_re = if (rule.@"while") |e|
                    try t.compiled(e, &groups, text)
                else
                    null;
                try t.stack.append(t.gpa, .{
                    .rule = best.rule,
                    .end = if (rule.end) |e| try t.compiled(e, &groups, text) else null,
                    .@"while" = while_re,
                    .inner = inner,
                });
                last_begin = .{ pos, best.rule };
            }
            if (!empty) {
                stuck = 0;
                last_begin = null;
            } else if (t.stack.items.len == before_depth and !best.end) {
                // A match of nothing outside any region: step over a character.
                stuck = 17;
            } else stuck += 1;
            pos = best.match.end;
            anchor = pos;
        }
    }

    /// The scopes of the innermost region's content, by the regions there are.
    fn restoreScopes(t: *Tokenizer) Allocator.Error!void {
        t.scopes.items.len = 1;
        for (t.stack.items) |f| {
            const rule = t.g.rules[f.rule];
            if (rule.name) |n| try t.scopes.append(t.gpa, n);
            if (rule.content_name) |n| try t.scopes.append(t.gpa, n);
        }
    }

    /// An end or while pattern for a region that begins with `groups`.
    fn compiled(
        t: *Tokenizer,
        p: Pattern,
        groups: []const ?Regex.Match,
        text: []const u8,
    ) Allocator.Error!?*const Regex {
        if (p.regex) |re| return re;
        const source = try substitute(t.gpa, p.source, groups, text);
        defer t.gpa.free(source);
        if (t.patterns.get(source)) |re| return re;
        const arena = t.arena.allocator();
        const kept = try arena.dupe(u8, source);
        const slot = try arena.create(Regex);
        // A capture that makes the pattern invalid: the region never ends.
        const re: ?*const Regex = if (Regex.compile(arena, kept)) |re| compiled: {
            slot.* = re;
            break :compiled slot;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPattern => null,
        };
        try t.patterns.put(t.gpa, kept, re);
        return re;
    }

    /// The leftmost match of the innermost region's end and patterns (the end first
    /// on a tie, unless `applyEndPatternLast`), with its groups in `groups`.
    fn next(
        t: *Tokenizer,
        text: []const u8,
        pos: usize,
        anchor: ?usize,
        groups: *[Regex.max_groups + 1]?Regex.Match,
    ) Allocator.Error!?Candidate {
        const frame: ?Frame = if (t.stack.items.len > 0)
            t.stack.items[t.stack.items.len - 1]
        else
            null;
        const owner = if (frame) |f| f.rule else t.g.root;
        const rule = t.g.rules[owner];
        var best: ?Candidate = null;
        var best_re: *const Regex = undefined;
        const options: Regex.SearchOptions = .{ .anchor = anchor };
        const end_re: ?*const Regex = if (frame) |f| f.end else null;
        if (end_re != null and !rule.apply_end_last) {
            if (try t.find(end_re.?, text, pos, options)) |m| {
                best = .{ .match = m, .rule = owner, .end = true };
                best_re = end_re.?;
            }
        }
        for (rule.flat) |index| {
            if (best) |b| if (b.match.start == pos) break;
            const r = t.g.rules[index];
            const re = r.match orelse r.begin orelse continue;
            const m = try t.find(re, text, pos, options) orelse continue;
            if (best == null or m.start < best.?.match.start) {
                best = .{ .match = m, .rule = index, .end = false };
                best_re = re;
            }
        }
        if (end_re != null and rule.apply_end_last) {
            if (try t.find(end_re.?, text, pos, options)) |m| {
                if (best == null or m.start < best.?.match.start) {
                    best = .{ .match = m, .rule = owner, .end = true };
                    best_re = end_re.?;
                }
            }
        }
        // The groups of the one match that is used, found again where it starts.
        const b = best orelse return null;
        _ = best_re.searchCaptures(text, b.match.start, options, groups);
        return b;
    }

    /// The leftmost match of `re` from `pos`, remembered for the line: a match not yet
    /// passed, or none, is still the answer further on (unless `\G` makes the start
    /// matter).
    fn find(
        t: *Tokenizer,
        re: *const Regex,
        text: []const u8,
        pos: usize,
        options: Regex.SearchOptions,
    ) Allocator.Error!?Regex.Match {
        if (re.anchored) return re.searchCaptures(text, pos, options, &.{});
        const got = try t.found.getOrPut(t.gpa, re);
        if (got.found_existing) {
            const c = got.value_ptr.*;
            if (pos >= c.from and (c.match == null or c.match.?.start >= pos)) return c.match;
        }
        const m = re.searchCaptures(text, pos, options, &.{});
        got.value_ptr.* = .{ .from = pos, .match = m };
        return m;
    }

    fn emit(t: *Tokenizer, text: []const u8, sink: anytype) !void {
        if (text.len == 0) return;
        try sink.token(text, t.scopes.items);
    }

    /// The match in `groups[0]`, its groups named by `captures`, in the scope `name`.
    fn emitMatch(
        t: *Tokenizer,
        text: []const u8,
        groups: []const ?Regex.Match,
        name: ?[]const u8,
        captures: []const Capture,
        sink: anytype,
    ) !void {
        const whole = groups[0].?;
        const base = t.scopes.items.len;
        defer t.scopes.items.len = base;
        if (name) |n| try t.scopes.append(t.gpa, n);
        // The named groups by where they start, outer before inner.
        var spans: [Regex.max_groups + 1]struct { Regex.Match, []const u8 } = undefined;
        var n: usize = 0;
        for (captures) |c| {
            if (c.index >= groups.len) continue;
            const m = groups[c.index] orelse continue;
            if (m.end <= m.start) continue;
            spans[n] = .{ m, c.name };
            n += 1;
        }
        std.mem.sort(@TypeOf(spans[0]), spans[0..n], {}, struct {
            fn less(_: void, a: @TypeOf(spans[0]), b: @TypeOf(spans[0])) bool {
                if (a[0].start != b[0].start) return a[0].start < b[0].start;
                return a[0].end > b[0].end;
            }
        }.less);
        var open: [Regex.max_groups + 1]struct { usize, usize } = undefined; // end, scopes
        var depth: usize = 0;
        var cursor = whole.start;
        for (spans[0..n]) |span| {
            const m = span[0];
            while (depth > 0 and open[depth - 1][0] <= m.start) {
                depth -= 1;
                try t.emit(text[cursor..open[depth][0]], sink);
                cursor = open[depth][0];
                t.scopes.items.len = open[depth][1];
            }
            if (m.start < cursor) continue; // overlapping what came before
            try t.emit(text[cursor..m.start], sink);
            cursor = m.start;
            const limit = if (depth > 0) open[depth - 1][0] else whole.end;
            open[depth] = .{ @min(m.end, limit), t.scopes.items.len };
            depth += 1;
            try t.scopes.append(t.gpa, span[1]);
        }
        while (depth > 0) {
            depth -= 1;
            try t.emit(text[cursor..open[depth][0]], sink);
            cursor = open[depth][0];
            t.scopes.items.len = open[depth][1];
        }
        try t.emit(text[cursor..whole.end], sink);
    }
};

/// Grammars to pick from by name, as `markdown.Options.code` wants them.
pub const Set = struct {
    grammars: []const Grammar,

    /// The grammar `name` picks (`matches`), if any.
    pub fn find(set: *const Set, name: []const u8) ?*const Grammar {
        for (set.grammars) |*g| if (g.matches(name)) return g;
        return null;
    }

    /// Code blocks highlighted by these grammars where one matches their language.
    pub fn highlighter(set: *const Set) markdown.Highlighter {
        return .{ .context = set, .write = writeCode };
    }

    fn writeCode(
        context: *const anyopaque,
        gpa: Allocator,
        w: *Writer,
        language: []const u8,
        text: []const u8,
        theme: highlight.Theme,
    ) (Writer.Error || Allocator.Error)!bool {
        const set: *const Set = @ptrCast(@alignCast(context));
        const g = set.find(language) orelse return false;
        try g.write(gpa, w, text, theme);
        return true;
    }
};

const testing = std.testing;

/// Tokens written as `text<innermost scope>`, a token per line.
fn expectTokens(json: []const u8, source: []const u8, expected: []const u8) !void {
    var g = try load(testing.allocator, json);
    defer g.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const Sink = struct {
        w: *Writer,
        pub fn token(s: @This(), text: []const u8, scopes: []const []const u8) Writer.Error!void {
            try s.w.print("{s}<{s}>\n", .{ text, scopes[scopes.len - 1] });
        }
    };
    try g.tokenize(testing.allocator, source, Sink{ .w = &out.writer });
    try testing.expectEqualStrings(expected, out.written());

    // Each line by the other of two tokenizers, which has only the stack of the one before.
    out.clearRetainingCapacity();
    var both: [2]Tokenizer = undefined;
    for (&both) |*t| t.* = try .init(&g, testing.allocator);
    defer for (&both) |*t| t.deinit();
    var at: usize = 0;
    var i: usize = 0;
    while (at < source.len) : (i += 1) {
        const end = if (std.mem.indexOfScalarPos(u8, source, at, '\n')) |n| n + 1 else source.len;
        const t = &both[i % 2];
        t.stack.clearRetainingCapacity();
        try t.stack.appendSlice(testing.allocator, both[(i + 1) % 2].stack.items);
        try t.line(source[at..end], Sink{ .w = &out.writer });
        at = end;
    }
    try testing.expectEqualStrings(expected, out.written());
}

const toy =
    \\{
    \\  "name": "Toy", "scopeName": "source.toy", "fileTypes": ["toy"],
    \\  "patterns": [
    \\    { "include": "#comment" },
    \\    { "match": "\\b(let)\\s+(\\w+)", "captures": {
    \\        "1": { "name": "keyword.other.toy" }, "2": { "name": "variable.other.toy" } } },
    \\    { "begin": "\"", "end": "\"", "name": "string.quoted.toy",
    \\      "beginCaptures": { "0": { "name": "punctuation.definition.string.begin.toy" } },
    \\      "patterns": [ { "match": "\\\\.", "name": "constant.character.escape.toy" } ] },
    \\    { "begin": "\\(", "end": "\\)", "name": "meta.group.toy",
    \\      "patterns": [ { "include": "$self" } ] },
    \\    { "begin": "<<(\\w+)", "end": "^\\1$", "name": "string.unquoted.heredoc.toy" },
    \\    { "begin": "^>", "while": "^>", "name": "markup.quote.toy" },
    \\    { "match": "\\p{L}+", "name": "never.toy" },
    \\    { "include": "source.other" },
    \\    { "match": "\\d+", "name": "constant.numeric.toy" }
    \\  ],
    \\  "repository": {
    \\    "comment": { "patterns": [ { "match": "#.*$", "name": "comment.line.toy" } ] }
    \\  }
    \\}
;

test "matches, captures, regions, includes" {
    try expectTokens(toy, "let x = 1 # one\n",
        \\let<keyword.other.toy>
        \\ <source.toy>
        \\x<variable.other.toy>
        \\ = <source.toy>
        \\1<constant.numeric.toy>
        \\ <source.toy>
        \\# one<comment.line.toy>
        \\
        \\<source.toy>
        \\
    );
    try expectTokens(toy, "\"a\\\"b\" (1 (2))",
        \\"<punctuation.definition.string.begin.toy>
        \\a<string.quoted.toy>
        \\\"<constant.character.escape.toy>
        \\b<string.quoted.toy>
        \\"<string.quoted.toy>
        \\ <source.toy>
        \\(<meta.group.toy>
        \\1<constant.numeric.toy>
        \\ <meta.group.toy>
        \\(<meta.group.toy>
        \\2<constant.numeric.toy>
        \\)<meta.group.toy>
        \\)<meta.group.toy>
        \\
    );
}

test "end refers to begin, while goes on line by line" {
    try expectTokens(toy, "<<EOF\nx EOF\nEOF\n1\n> a\n> b\nc",
        \\<<EOF<string.unquoted.heredoc.toy>
        \\
        \\<string.unquoted.heredoc.toy>
        \\x EOF
        \\<string.unquoted.heredoc.toy>
        \\EOF<string.unquoted.heredoc.toy>
        \\
        \\<source.toy>
        \\1<constant.numeric.toy>
        \\
        \\<source.toy>
        \\><markup.quote.toy>
        \\ a
        \\<markup.quote.toy>
        \\><markup.quote.toy>
        \\ b
        \\<markup.quote.toy>
        \\c<source.toy>
        \\
    );
}

test "regions whose ends differ, one after another on a line" {
    // Each region's end is compiled when it begins; a search remembered for one must not
    // answer for the next.
    const ticks =
        \\{"scopeName": "source.t", "patterns": [
        \\  {"begin": "(`+)", "end": "\\1", "name": "code"}, {"match": "\\w", "name": "w"}]}
    ;
    try expectTokens(ticks, "`a` ``b`c`` `d`",
        \\`<code>
        \\a<code>
        \\`<code>
        \\ <source.t>
        \\``<code>
        \\b`c<code>
        \\``<code>
        \\ <source.t>
        \\`<code>
        \\d<code>
        \\`<code>
        \\
    );
}

test "a while pattern's captures leave the scopes of what is inside the region" {
    const quote =
        \\{"scopeName": "source.t", "patterns": [
        \\  {"begin": "^>", "while": "^(>)", "name": "quote", "contentName": "inner",
        \\   "whileCaptures": {"1": {"name": "mark"}},
        \\   "patterns": [{"begin": "\"", "end": "\"", "name": "string"}]}]}
    ;
    try expectTokens(quote, ">a\n>\"b\n>c\"d",
        \\><quote>
        \\a
        \\<inner>
        \\><mark>
        \\"<string>
        \\b
        \\<string>
        \\><mark>
        \\c<string>
        \\"<string>
        \\d<inner>
        \\
    );
}

test "what cannot be used is counted, and loading checks the JSON" {
    var g = try load(testing.allocator, toy);
    defer g.deinit();
    try testing.expectEqual(1, g.skipped); // \p{L}
    try testing.expectEqual(1, g.external); // source.other
    try testing.expect(g.matches("toy") and g.matches("TOY") and !g.matches("zig"));
    try testing.expectError(error.InvalidGrammar, load(testing.allocator, "[1]"));
    try testing.expectError(error.InvalidGrammar, load(testing.allocator, "{"));
}

test "patterns that match nothing still end" {
    try expectTokens(
        \\{ "scopeName": "source.z", "patterns": [
        \\  { "match": "(?=x)", "name": "empty.z" },
        \\  { "begin": "(?=y)", "end": "(?=y)", "name": "region.z" },
        \\  { "begin": "\\b", "end": "", "name": "loop.z", "patterns": [ { "include": "$self" } ] }
        \\] }
    , "xy", "x<source.z>\ny<source.z>\n");
}

test "styles by kind and by selector" {
    var g = try load(testing.allocator, toy);
    defer g.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try g.writeScoped(testing.allocator, &out.writer, "let x", &.{
        .{ .scope = "keyword, storage", .style = .{ .bold = true } },
        .{ .scope = "variable.other", .style = .{ .italic = true } },
    }, .{});
    try testing.expectEqualStrings("\x1b[1mlet\x1b[0m \x1b[3mx\x1b[0m", out.written());
    // Tokens of one style are written as one.
    out.clearRetainingCapacity();
    try g.write(testing.allocator, &out.writer, "1 2", .{ .number = .{ .bold = true } });
    try testing.expectEqualStrings("\x1b[1m1\x1b[0m \x1b[1m2\x1b[0m", out.written());
    const escape = [_][]const u8{ "source.toy", "string.quoted", "constant.character.escape.toy" };
    try testing.expectEqual(.escape, kindOf(&escape));
    try testing.expectEqual(.string, kindOf(&.{ "source.toy", "string.quoted", "meta.x" }));
    try testing.expectEqual(.text, kindOf(&.{"source.toy"}));
}

test "a real grammar: JSON, from VS Code" {
    var g = try load(testing.allocator, @embedFile("testdata/JSON.tmLanguage.json"));
    defer g.deinit();
    try testing.expectEqual(0, g.skipped);
    try testing.expect(g.matches("json"));
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const Sink = struct {
        w: *Writer,
        pub fn token(s: @This(), text: []const u8, scopes: []const []const u8) Writer.Error!void {
            const kind = kindOf(scopes);
            if (kind != .text) try s.w.print("{s}:{t} ", .{ text, kind });
        }
    };
    try g.tokenize(testing.allocator, "{\"a\": [1.5e3, true, \"x\\n\"]} // c", Sink{
        .w = &out.writer,
    });
    try testing.expectEqualStrings(
        // Key quotes are `punctuation.support.type.property-name`; value quotes
        // `punctuation.definition.string`, which count as the string.
        "{:punctuation \":punctuation a:string \":punctuation ::punctuation [:punctuation " ++
            "1.5e3:number ,:punctuation true:constant ,:punctuation \":string x:string " ++
            "\\n:escape \":string ]:punctuation }:punctuation //:comment  c:comment ",
        out.written(),
    );
}
