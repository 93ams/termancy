//! Key bindings declared once, used twice: to match keys in `update` and to write the
//! help line in `view`, so the two never disagree.
//!
//! ```zig
//! const Action = enum { up, down, quit };
//! const keys: tui.Keymap(Action) = .{ .bindings = &.{
//!     .{ .keys = &.{ "up", "k" }, .action = .up, .help = "up" },
//!     .{ .keys = &.{ "down", "j" }, .action = .down, .help = "down" },
//!     .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
//! } };
//!
//! // in update:
//! if (keys.match(key)) |action| switch (action) { ... }
//! // in view:
//! try keys.writeHelp(w, .{});   // ↑/k up • ↓/j down • q/esc quit
//! ```
//!
//! Key names are those `input.Key.parse` reads, so bindings can come from a configuration
//! file; `check` reports a name that is not a key.
//!
//! Users rebind keys with overrides, an action's name and its new keys, from a program's
//! configuration (a list of them, or text that `parseOverrides` reads):
//!
//! ```zig
//! const overrides = try tui.keymap.parseOverrides(arena, "quit = ctrl+q, q\nup = w", &problems);
//! try tui.keymap.checkOverrides(arena, overrides, &.{ LogView.Action, Menu.Action }, &problems);
//! for (problems.items) |problem| try stderr.print("keys: {f}\n", .{problem});
//! try tui.keymap.useKeys(&log, arena, overrides); // log.keys = log.keys.rebind(...)
//! ```
//!
//! The help line then shows the new keys, and a key taken by an override leaves the other
//! actions of the keymap.

const std = @import("std");
const Writer = std.Io.Writer;
const input = @import("term").input;
const Style = @import("term").Style;
const display = @import("term").width;
const layout = @import("term").layout;

/// Bindings from keys to values of `Action`.
pub fn Keymap(comptime Action: type) type {
    return struct {
        bindings: []const Binding,

        const Self = @This();

        /// Keys that trigger one action.
        pub const Binding = struct {
            /// Key names, as `input.Key.parse` reads them.
            keys: []const []const u8,
            action: Action,
            /// What the action does, for the help line; empty leaves it out of help.
            help: []const u8 = "",
            /// How help shows the keys; by default their names joined by `/`, with
            /// arrows for the arrow keys.
            label: ?[]const u8 = null,
            /// A disabled binding matches nothing and is left out of help.
            enabled: bool = true,
            /// The column of the full help (`writeFullHelp`) the binding is listed in.
            column: u8 = 0,
        };

        /// The action of the first enabled binding that has `key`.
        pub fn match(keymap: Self, key: input.Key) ?Action {
            for (keymap.bindings) |binding| {
                if (!binding.enabled) continue;
                for (binding.keys) |name| {
                    const bound = input.Key.parse(name) catch continue;
                    if (bound.eql(key)) return binding.action;
                }
            }
            return null;
        }

        /// The first key name that `input.Key.parse` rejects.
        pub const CheckError = error{InvalidKey};

        /// Fails when a binding names something that is not a key; `bad` (when given)
        /// receives the name.
        pub fn check(keymap: Self, bad: ?*[]const u8) CheckError!void {
            for (keymap.bindings) |binding| {
                for (binding.keys) |name| {
                    _ = input.Key.parse(name) catch {
                        if (bad) |out| out.* = name;
                        return error.InvalidKey;
                    };
                }
            }
        }

        /// A copy with `overrides` applied, in `arena`: an override naming an action of
        /// `Action` gives it its keys (the first binding of it, labelled by them; any other
        /// binding of it is disabled), and those keys leave the other bindings. Overrides
        /// for other actions, and keys that are not keys, are skipped (an action whose
        /// override has no key left keeps its own): `checkOverrides` reports them.
        pub fn rebind(
            keymap: Self,
            arena: std.mem.Allocator,
            overrides: []const Override,
        ) std.mem.Allocator.Error!Self {
            comptime std.debug.assert(@typeInfo(Action) == .@"enum");
            const bindings = try arena.dupe(Binding, keymap.bindings);
            for (bindings) |*binding| {
                const name = @tagName(binding.action);
                // The last override of an action wins, as in a file read top to bottom.
                const found: ?Override = for (0..overrides.len) |i| {
                    const o = overrides[overrides.len - 1 - i];
                    if (std.mem.eql(u8, o.action, name) and hasValidKey(o)) break o;
                } else null;
                if (found) |o| {
                    const first = for (bindings) |*b| {
                        if (b.action == binding.action) break b == binding;
                    } else unreachable;
                    if (!first) {
                        binding.enabled = false;
                        continue;
                    }
                    binding.keys = try validKeys(arena, o.keys);
                    binding.label = null;
                    continue;
                }
                // Keys an override gave another action.
                var kept: std.ArrayList([]const u8) = .empty;
                for (binding.keys) |key_name| {
                    if (!takenBy(overrides, key_name, bindings)) try kept.append(arena, key_name);
                }
                if (kept.items.len < binding.keys.len) {
                    binding.keys = kept.items;
                    binding.label = null;
                    if (kept.items.len == 0) binding.enabled = false;
                }
            }
            return .{ .bindings = bindings };
        }

        /// Whether an override for one of this keymap's actions gives it `key_name`.
        fn takenBy(
            overrides: []const Override,
            key_name: []const u8,
            bindings: []const Binding,
        ) bool {
            const key = input.Key.parse(key_name) catch return false;
            for (overrides) |o| {
                const ours = for (bindings) |b| {
                    if (std.mem.eql(u8, @tagName(b.action), o.action)) break true;
                } else false;
                if (!ours) continue;
                for (o.keys) |other| {
                    const bound = input.Key.parse(other) catch continue;
                    if (bound.eql(key)) return true;
                }
            }
            return false;
        }

        /// Writes every enabled binding that has help, in columns by `Binding.column` (as
        /// Bubble Tea's full help): each column the keys, aligned, then what they do.
        pub fn writeFullHelp(keymap: Self, w: *Writer, options: FullHelpOptions) Writer.Error!void {
            var columns: usize = 0;
            for (keymap.bindings) |b| if (b.enabled and b.help.len > 0) {
                columns = @max(columns, @as(usize, b.column) + 1);
            };
            if (columns == 0) return;
            // Each column's key and help widths, and its number of rows.
            var key_widths: [16]usize = @splat(0);
            var help_widths: [16]usize = @splat(0);
            var heights: [16]usize = @splat(0);
            const shown = @min(columns, key_widths.len);
            var total = options.gap * (shown - 1);
            for (keymap.bindings) |b| {
                if (!b.enabled or b.help.len == 0 or b.column >= shown) continue;
                var label_buffer: [64]u8 = undefined;
                const label = b.label orelse labelOf(&label_buffer, b.keys);
                key_widths[b.column] = @max(key_widths[b.column], display.of(label));
                help_widths[b.column] = @max(help_widths[b.column], display.of(b.help));
                heights[b.column] += 1;
            }
            var rows: usize = 0;
            for (heights[0..shown]) |h| rows = @max(rows, h);
            for (key_widths[0..shown], help_widths[0..shown]) |k, h| total += k + 1 + h;
            if (options.width) |width| if (total > width)
                return keymap.writeStackedHelp(w, options, width, key_widths[0..shown]);
            for (0..rows) |row| {
                if (row > 0) try w.writeByte('\n');
                // Spaces wait until something follows them, so rows end without them.
                var pad: usize = 0;
                for (0..shown) |column| {
                    // The binding at this row of this column, if any.
                    var seen: usize = 0;
                    const found: ?Binding = for (keymap.bindings) |b| {
                        if (!b.enabled or b.help.len == 0 or b.column != column) continue;
                        if (seen == row) break b;
                        seen += 1;
                    } else null;
                    if (column > 0) pad += options.gap;
                    const b = found orelse {
                        pad += key_widths[column] + 1 + help_widths[column];
                        continue;
                    };
                    var label_buffer: [64]u8 = undefined;
                    const label = b.label orelse labelOf(&label_buffer, b.keys);
                    try w.splatByteAll(' ', pad);
                    try options.key_style.paint(w, label);
                    try w.splatByteAll(' ', key_widths[column] - display.of(label) + 1);
                    try options.help_style.paint(w, b.help);
                    pad = help_widths[column] - display.of(b.help);
                }
            }
        }

        /// The full help on a terminal too narrow for it: a binding a row, by column.
        fn writeStackedHelp(
            keymap: Self,
            w: *Writer,
            options: FullHelpOptions,
            width: usize,
            key_widths: []const usize,
        ) Writer.Error!void {
            var first = true;
            for (key_widths, 0..) |keys, column| for (keymap.bindings) |b| {
                if (!b.enabled or b.help.len == 0 or b.column != column) continue;
                if (!first) try w.writeByte('\n');
                first = false;
                var label_buffer: [64]u8 = undefined;
                const label = b.label orelse labelOf(&label_buffer, b.keys);
                const room = layout.beside(keys, width -| 1);
                try options.key_style.paintCut(w, label, room);
                try w.splatByteAll(' ', room -| display.of(label) + 1);
                try options.help_style.paintCut(w, b.help, width -| (room + 1));
            };
        }

        /// Writes the enabled bindings that have help, as `keys help` joined by
        /// `options.separator`. With `options.width`, stops before a binding that would
        /// not fit and writes `…` instead, when that fits.
        pub fn writeHelp(keymap: Self, w: *Writer, options: HelpOptions) Writer.Error!void {
            var used: usize = 0;
            var first = true;
            for (keymap.bindings) |binding| {
                if (!binding.enabled or binding.help.len == 0) continue;
                var label_buffer: [64]u8 = undefined;
                const label = binding.label orelse labelOf(&label_buffer, binding.keys);
                const separator = if (first) "" else options.separator;
                const cost = display.of(separator) + display.of(label) + 1 +
                    display.of(binding.help);
                if (options.width) |limit| {
                    if (used + cost > limit) {
                        const more = if (first) "…" else " …";
                        if (used + display.of(more) <= limit) {
                            try options.separator_style.paint(w, more);
                        }
                        return;
                    }
                }
                try options.separator_style.paint(w, separator);
                try options.key_style.paint(w, label);
                try w.writeByte(' ');
                try options.help_style.paint(w, binding.help);
                used += cost;
                first = false;
            }
        }
    };
}

/// A binding the user changed: an action, by name, and the keys that trigger it instead.
pub const Override = struct {
    action: []const u8,
    keys: []const []const u8,
};

/// What is wrong with an override.
pub const Problem = struct {
    kind: Kind,
    /// The entry, action, or key at fault.
    text: []const u8,
    /// For an unknown action, the closest action there is.
    suggestion: ?[]const u8 = null,

    pub const Kind = enum {
        /// Not `action = keys`.
        malformed,
        unknown_action,
        invalid_key,
        no_keys,
    };

    pub fn format(p: Problem, w: *Writer) Writer.Error!void {
        switch (p.kind) {
            .malformed => try w.print("\"{s}\" is not action = keys", .{p.text}),
            .unknown_action => try w.print("no action \"{s}\"", .{p.text}),
            .invalid_key => try w.print("\"{s}\" is not a key", .{p.text}),
            .no_keys => try w.print("no keys for \"{s}\"", .{p.text}),
        }
        if (p.suggestion) |near| try w.print("; did you mean \"{s}\"?", .{near});
    }
};

/// Reads overrides from `text`, into `arena`: entries on lines of their own or separated
/// by `;`, each `action = key, key` (keys separated by commas or spaces); `#` starts a
/// comment. Entries that are not `action = keys` go to `problems` and are skipped.
// shortcut: the separators cannot be keys themselves (`,`, `;`, `#`, `=`, space); name
// them (`comma`, ...) in `input.Key.parse` when bindings need them.
pub fn parseOverrides(
    arena: std.mem.Allocator,
    text: []const u8,
    problems: *std.ArrayList(Problem),
) std.mem.Allocator.Error![]Override {
    var out: std.ArrayList(Override) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\n;");
    while (lines.next()) |raw| {
        const uncommented = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        const line = std.mem.trim(u8, uncommented, " \t\r");
        if (line.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse {
            try problems.append(arena, .{ .kind = .malformed, .text = line });
            continue;
        };
        const action = std.mem.trim(u8, line[0..equals], " \t");
        if (action.len == 0) {
            try problems.append(arena, .{ .kind = .malformed, .text = line });
            continue;
        }
        var keys: std.ArrayList([]const u8) = .empty;
        var names = std.mem.tokenizeAny(u8, line[equals + 1 ..], ", \t");
        while (names.next()) |name| try keys.append(arena, name);
        try out.append(arena, .{ .action = action, .keys = keys.items });
    }
    return out.items;
}

/// Reports what is wrong with `overrides` for the keymaps of `Actions` (enum types, every
/// keymap a program rebinds): an action none of them has, with the closest one, a key that
/// is not a key, an override without keys.
pub fn checkOverrides(
    arena: std.mem.Allocator,
    overrides: []const Override,
    comptime Actions: []const type,
    problems: *std.ArrayList(Problem),
) std.mem.Allocator.Error!void {
    const names = comptime names: {
        var all: []const []const u8 = &.{};
        for (Actions) |A| for (std.meta.fieldNames(A)) |name| {
            all = all ++ .{name};
        };
        break :names all;
    };
    for (overrides) |o| {
        const known = for (names) |name| {
            if (std.mem.eql(u8, name, o.action)) break true;
        } else false;
        if (!known) try problems.append(arena, .{
            .kind = .unknown_action,
            .text = o.action,
            .suggestion = closest(o.action, names),
        });
        if (o.keys.len == 0) try problems.append(arena, .{ .kind = .no_keys, .text = o.action });
        for (o.keys) |name| {
            _ = input.Key.parse(name) catch try problems.append(arena, .{
                .kind = .invalid_key,
                .text = name,
                .suggestion = try closestKey(arena, name),
            });
        }
    }
}

/// Rebinds `component.keys` (a component's keymap) with `overrides`, in `arena`.
pub fn useKeys(
    component: anytype,
    arena: std.mem.Allocator,
    overrides: []const Override,
) std.mem.Allocator.Error!void {
    component.keys = try component.keys.rebind(arena, overrides);
}

fn hasValidKey(o: Override) bool {
    for (o.keys) |name| {
        _ = input.Key.parse(name) catch continue;
        return true;
    }
    return false;
}

fn validKeys(
    arena: std.mem.Allocator,
    names: []const []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        _ = input.Key.parse(name) catch continue;
        try keys.append(arena, name);
    }
    return keys.items;
}

const modifier_names = [_][]const u8{ "ctrl", "alt", "shift", "super" };
const key_names = [_][]const u8{
    "enter", "tab",   "backspace", "esc", "insert", "delete", "up",    "down",
    "left",  "right", "home",      "end", "pgup",   "pgdown", "space",
};

/// `name` with its first part that is not a modifier or a key replaced by the closest one
/// (`ctl+q` gives `ctrl+q`, `escape` gives `esc`), in `arena`; null when none is close.
fn closestKey(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
    var parts = std.mem.splitScalar(u8, name, '+');
    var start: usize = 0;
    while (parts.next()) |part| : (start += part.len + 1) {
        const last = parts.peek() == null;
        const candidates: []const []const u8 = if (last) &key_names else &modifier_names;
        const fine = if (last) (input.Key.parse(part) catch null) != null else for (candidates) |c| {
            if (std.mem.eql(u8, c, part)) break true;
        } else false;
        if (fine) continue;
        const near = closest(part, candidates) orelse for (candidates) |c| {
            if (std.mem.startsWith(u8, part, c)) break c;
        } else return null;
        return try std.mem.concat(arena, u8, &.{ name[0..start], near, name[start + part.len ..] });
    }
    return null;
}

/// The name in `names` within a third of `name`'s length in edits (at least one), the
/// nearest first; null when none is that close.
fn closest(name: []const u8, names: []const []const u8) ?[]const u8 {
    const limit = std.math.clamp(name.len / 3, 1, 3);
    var best: ?[]const u8 = null;
    var best_distance: usize = limit + 1;
    for (names) |candidate| {
        const d = distance(name, candidate) orelse continue;
        if (d < best_distance) {
            best = candidate;
            best_distance = d;
        }
    }
    return best;
}

/// Edits from `a` to `b`, a swap of two neighbours counting as one (`gte` for `get`); null
/// for names longer than 64 bytes.
fn distance(a: []const u8, b: []const u8) ?usize {
    if (a.len > 64 or b.len > 64) return null;
    var rows: [3][65]usize = undefined;
    for (0..b.len + 1) |j| rows[1][j] = j;
    for (a, 0..) |ca, i| {
        const before = &rows[i % 3];
        const previous = &rows[(i + 1) % 3];
        const current = &rows[(i + 2) % 3];
        current[0] = i + 1;
        for (b, 0..) |cb, j| {
            const substitution = previous[j] + @intFromBool(ca != cb);
            var best = @min(substitution, previous[j + 1] + 1, current[j] + 1);
            if (i > 0 and j > 0 and ca == b[j - 1] and a[i - 1] == cb) {
                best = @min(best, before[j - 1] + 1);
            }
            current[j + 1] = best;
        }
    }
    return rows[(a.len + 1) % 3][b.len];
}

/// How `Keymap.writeFullHelp` lays its columns out.
pub const FullHelpOptions = struct {
    key_style: Style = .{},
    help_style: Style = .{ .dim = true },
    /// Spaces between columns.
    gap: usize = 4,
    /// Columns of the terminal the help may take: where it needs more, its columns go one
    /// below another, and what is still too long is cut.
    width: ?usize = null,
};

/// How `Keymap.writeHelp` writes the help line.
pub const HelpOptions = struct {
    separator: []const u8 = " • ",
    key_style: Style = .{},
    help_style: Style = .{ .dim = true },
    separator_style: Style = .{ .dim = true },
    /// Columns the line may take.
    width: ?usize = null,
};

/// The keys' names joined by `/`, arrows for the arrow keys. A label that does not fit
/// in `buffer` is cut short.
pub fn labelOf(buffer: []u8, keys: []const []const u8) []const u8 {
    var w: Writer = .fixed(buffer);
    for (keys, 0..) |name, i| {
        if (i > 0) w.writeByte('/') catch break;
        w.writeAll(symbolOf(name)) catch break;
    }
    return w.buffered();
}

fn symbolOf(name: []const u8) []const u8 {
    const symbols = [_]struct { []const u8, []const u8 }{
        .{ "up", "↑" },
        .{ "down", "↓" },
        .{ "left", "←" },
        .{ "right", "→" },
    };
    for (symbols) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    return name;
}

const testing = std.testing;

const TestAction = enum { up, down, quit, hidden };
const example: Keymap(TestAction) = .{ .bindings = &.{
    .{ .keys = &.{ "up", "k" }, .action = .up, .help = "up" },
    .{ .keys = &.{ "down", "j" }, .action = .down, .help = "down" },
    .{ .keys = &.{"ctrl+x"}, .action = .hidden },
    .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
} };

fn expectHelp(expected: []const u8, keymap: Keymap(TestAction), options: HelpOptions) !void {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try keymap.writeHelp(&w, options);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "Keymap.match" {
    try testing.expectEqual(.up, example.match(try .parse("k")));
    try testing.expectEqual(.up, example.match(try .parse("up")));
    try testing.expectEqual(.quit, example.match(try .parse("esc")));
    try testing.expectEqual(.hidden, example.match(try .parse("ctrl+x")));
    try testing.expectEqual(null, example.match(try .parse("x")));
    try testing.expectEqual(null, example.match(try .parse("ctrl+k")));
    var disabled = example.bindings[0..2].*;
    disabled[0].enabled = false;
    const some: Keymap(TestAction) = .{ .bindings = &disabled };
    try testing.expectEqual(null, some.match(try .parse("k")));
}

test "Keymap.writeHelp" {
    const plain: HelpOptions = .{ .help_style = .{}, .separator_style = .{} };
    try expectHelp("↑/k up • ↓/j down • q/esc quit", example, plain);
    var narrow = plain;
    narrow.width = 20;
    try expectHelp("↑/k up • ↓/j down …", example, narrow);
    narrow.width = 16;
    try expectHelp("↑/k up …", example, narrow);
    narrow.width = 3;
    try expectHelp("…", example, narrow);
    try expectHelp("", .{ .bindings = &.{} }, .{});
    const labeled: Keymap(TestAction) = .{ .bindings = &.{
        .{ .keys = &.{ "up", "down" }, .action = .up, .help = "move", .label = "↑↓" },
    } };
    try expectHelp("↑↓ \x1b[2mmove\x1b[0m", labeled, .{});
}

test "Keymap.writeFullHelp" {
    const columns: Keymap(TestAction) = .{ .bindings = &.{
        .{ .keys = &.{ "up", "k" }, .action = .up, .help = "up" },
        .{ .keys = &.{ "down", "j" }, .action = .down, .help = "down" },
        .{ .keys = &.{"q"}, .action = .quit, .help = "quit", .column = 1 },
        .{ .keys = &.{"ctrl+x"}, .action = .hidden },
    } };
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try columns.writeFullHelp(&w, .{ .help_style = .{} });
    try testing.expectEqualStrings("↑/k up      q quit\n↓/j down", w.buffered());
    // Too narrow for the columns side by side, then for the longest row.
    w = .fixed(&buffer);
    try columns.writeFullHelp(&w, .{ .help_style = .{}, .width = 15 });
    try testing.expectEqualStrings("↑/k up\n↓/j down\nq quit", w.buffered());
    w = .fixed(&buffer);
    try columns.writeFullHelp(&w, .{ .help_style = .{}, .width = 7 });
    try testing.expectEqualStrings("↑/k up\n↓/j do…\nq quit", w.buffered());
}

test "Keymap.check" {
    try example.check(null);
    const bad: Keymap(TestAction) = .{ .bindings = &.{
        .{ .keys = &.{ "up", "ctrl+nope" }, .action = .up },
    } };
    var name: []const u8 = "";
    try testing.expectError(error.InvalidKey, bad.check(&name));
    try testing.expectEqualStrings("ctrl+nope", name);
}

test "Keymap.rebind: new keys, shown in help; taken keys leave other actions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const overrides: []const Override = &.{
        .{ .action = "quit", .keys = &.{ "ctrl+q", "j" } },
        .{ .action = "other", .keys = &.{"x"} },
        .{ .action = "up", .keys = &.{ "w", "ctrl+nope" } },
    };
    const rebound = try example.rebind(arena.allocator(), overrides);
    try testing.expectEqual(.quit, rebound.match(try .parse("ctrl+q")));
    try testing.expectEqual(.quit, rebound.match(try .parse("j")));
    try testing.expectEqual(null, rebound.match(try .parse("q")));
    try testing.expectEqual(.up, rebound.match(try .parse("w")));
    try testing.expectEqual(null, rebound.match(try .parse("k")));
    try testing.expectEqual(.down, rebound.match(try .parse("down")));
    const plain: HelpOptions = .{ .help_style = .{}, .separator_style = .{} };
    try expectHelp("w up • ↓ down • ctrl+q/j quit", rebound, plain);
    // An override without a key that is one keeps the action's own keys.
    const kept = try example.rebind(arena.allocator(), &.{.{ .action = "quit", .keys = &.{"ctrl+nope"} }});
    try testing.expectEqual(.quit, kept.match(try .parse("q")));
    // The original is unchanged.
    try expectHelp("↑/k up • ↓/j down • q/esc quit", example, plain);
}

test "parseOverrides and checkOverrides report what is wrong, with suggestions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problems: std.ArrayList(Problem) = .empty;
    const overrides = try parseOverrides(arena.allocator(),
        \\# my keys
        \\quit = ctrl+q, q
        \\qiut = x; down = j ctrl+n
        \\up ctrl+u
        \\hidden =
        \\down = ctrl+bad
        \\quit = ctl+q escape
    , &problems);
    try testing.expectEqual(6, overrides.len);
    try testing.expectEqualStrings("quit", overrides[0].action);
    try testing.expectEqual(2, overrides[0].keys.len);
    try testing.expectEqualStrings("ctrl+n", overrides[2].keys[1]);
    try checkOverrides(arena.allocator(), overrides, &.{TestAction}, &problems);
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (problems.items) |p| try text.writer.print("{f}\n", .{p});
    try testing.expectEqualStrings(
        \\"up ctrl+u" is not action = keys
        \\no action "qiut"; did you mean "quit"?
        \\no keys for "hidden"
        \\"ctrl+bad" is not a key
        \\"ctl+q" is not a key; did you mean "ctrl+q"?
        \\"escape" is not a key; did you mean "esc"?
        \\
    , text.written());
}

test useKeys {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var component: struct { keys: Keymap(TestAction) = example } = .{};
    try useKeys(&component, arena.allocator(), &.{.{ .action = "down", .keys = &.{"s"} }});
    try testing.expectEqual(.down, component.keys.match(try .parse("s")));
}
