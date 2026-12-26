//! What changed between two versions of a command line, and what of it breaks the scripts
//! people wrote for the old one: `compare` takes two trees as `docs.Format.json` writes them
//! (`parse`). `termancy cli compat old.json new.json` prints what it finds.
//!
//! ```zig
//! const old = try cli.compat.parse(arena, baseline_json);
//! const new = try cli.compat.parse(arena, current_json);
//! for (try cli.compat.compare(arena, old, new)) |change| ...
//! ```
//!
//! - `breaking`: a command line, or a variable, that worked and now fails or means something
//!   else. A command, alias, flag, short name, or variable gone or moved to another; a value's
//!   type, choices, or bounds narrowed; something optional now required; fewer arguments taken,
//!   or more needed; new constraints between flags; a confirmation asked for.
//! - `warning`: works as before, but may do something else. Another default; deprecated; hidden,
//!   or gone when it already was hidden; a type of the app's own under another name.
//! - `added`: anything new, and anything that takes more than before.
//!
//! - **Deprecated** is still promised: a script that uses it works, so its removal is breaking,
//!   and says that it was deprecated. That is what a major version is for.
//! - **Hidden** is not promised: help never showed it. The export only names what is hidden, so
//!   what became hidden is a warning and is not compared further.
//! - A flag or command found under an alias was renamed, which breaks nothing.
//! - A change to a flag that subcommands inherit is reported once, where the flag belongs.
//!
//! What the export does not say is not seen: checks written as functions, what a command does
//! or prints, exit statuses, and which prefixes of a name still are unambiguous
//! (`App.prefix_matching`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const max_depth = @import("parse.zig").max_depth;

/// How much a change matters.
pub const Level = enum { breaking, warning, added };

/// One difference between two trees.
pub const Change = struct {
    level: Level,
    /// The command's path, by its old names: `app remote add`.
    command: []const u8,
    /// `--port`, `<key>`, or empty for the command itself.
    subject: []const u8,
    /// What changed, for people.
    message: []const u8,

    /// `breaking: app serve --port: removed`.
    pub fn format(c: Change, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t}: {s}", .{ c.level, c.command });
        if (c.subject.len > 0) try w.print(" {s}", .{c.subject});
        try w.print(": {s}", .{c.message});
    }
};

/// A command, as `json.zig` writes it.
// A key added to the export later needs a default here, for the exports from before it.
pub const Command = struct {
    name: []const u8,
    aliases: []const []const u8,
    deprecated: ?[]const u8,
    runnable: bool,
    topic: bool,
    args: Args,
    flags: []const Flag,
    constraints: Constraints,
    subcommands: []const Command,
    confirm: bool,
    hidden: struct { commands: []const []const u8, flags: []const []const u8 },
};

const Constraints = struct {
    exclusive: []const []const []const u8,
    together: []const []const []const u8,
    one_required: []const []const []const u8,
};

const Args = struct {
    min: usize,
    max: ?usize,
    positionals: []const Positional,
    passthrough: bool,
    interspersed: bool,
};

const Positional = struct {
    name: []const u8,
    choices: []const []const u8,
    value_type: ValueType,
    label: []const u8,
    range: ?[2]i128,

    fn value(p: Positional) Value {
        return .{
            .type = p.value_type,
            .choices = p.choices,
            .label = p.label,
            .low = lowest(p.range, null),
            .high = highest(p.range, null),
        };
    }
};

const Flag = struct {
    name: []const u8,
    short: ?[]const u8,
    kind: @import("Flag.zig").Kind,
    label: []const u8,
    choices: []const []const u8,
    default: ?[]const u8,
    env: ?[]const u8,
    required: bool,
    repeatable: bool,
    inherited: bool,
    deprecated: ?[]const u8,
    aliases: []const []const u8,
    minimum: ?f64,
    maximum: ?f64,
    value_type: ValueType,
    range: ?[2]i128,
    min_length: ?usize,
    max_length: ?usize,
    pattern: ?[]const u8,
    separator: ?[]const u8,
    requires: []const []const u8,

    fn value(f: Flag) Value {
        return .{
            .type = f.value_type,
            .choices = f.choices,
            .label = f.label,
            .low = lowest(f.range, f.minimum),
            .high = highest(f.range, f.maximum),
            .min_length = f.min_length orelse 0,
            .max_length = f.max_length orelse std.math.maxInt(usize),
            .pattern = f.pattern,
        };
    }
};

const ValueType = @import("Flag.zig").ValueType;

/// The lowest number both an integer type's `range` and a `.min` check let through.
fn lowest(range: ?[2]i128, minimum: ?f64) f64 {
    const of_type: f64 = if (range) |r| @floatFromInt(r[0]) else -std.math.inf(f64);
    return @max(of_type, minimum orelse of_type);
}

fn highest(range: ?[2]i128, maximum: ?f64) f64 {
    const of_type: f64 = if (range) |r| @floatFromInt(r[1]) else std.math.inf(f64);
    return @min(of_type, maximum orelse of_type);
}

/// What a flag or an argument takes.
const Value = struct {
    type: ValueType = .string,
    choices: []const []const u8 = &.{},
    label: []const u8 = "",
    low: f64 = -std.math.inf(f64),
    high: f64 = std.math.inf(f64),
    min_length: usize = 0,
    max_length: usize = std.math.maxInt(usize),
    pattern: ?[]const u8 = null,

    pub fn format(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (v.choices.len > 0) return writeJoined(w, "", v.choices);
        switch (v.type) {
            .bool => try w.writeAll("true or false"),
            .int => try w.writeAll("a whole number"),
            .float => try w.writeAll("a number"),
            .string, .@"enum" => try w.writeAll("any text"),
            .custom => try w.print("a {s}", .{if (v.label.len > 0) v.label else "special value"}),
        }
    }
};

/// The bounds of a number, for people; the ends of a 64-bit integer count as none.
const Bounds = struct {
    low: f64,
    high: f64,

    const far = 0x1p63;

    pub fn format(b: Bounds, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (b.low <= -far and b.high >= far) return w.writeAll("any number");
        if (b.low <= -far) return w.print("up to {d}", .{b.high});
        if (b.high >= far) return w.print("{d} or more", .{b.low});
        try w.print("{d} to {d}", .{ b.low, b.high });
    }
};

/// What `parse` fails with.
pub const ParseError = std.json.ParseError(std.json.Scanner) || error{TooDeep};

/// Reads a tree `docs.Format.json` wrote. Unknown keys are passed over, so an older
/// `compat` reads a newer export; a missing one is `error.MissingField`. The
/// result points into `text` and `arena`.
pub fn parse(arena: Allocator, text: []const u8) ParseError!Command {
    // The types nest as deep as the document: one deeper than any export is refused before
    // the parser recurses into it.
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    defer scanner.deinit();
    while (true) switch (try scanner.next()) {
        .end_of_document => break,
        .object_begin, .array_begin => if (scanner.stackHeight() > 2 * max_depth + 8)
            return error.TooDeep,
        else => {},
    };
    return std.json.parseFromSliceLeaky(Command, arena, text, .{ .ignore_unknown_fields = true });
}

/// The changes from `old` to `new`, the breaking ones first. All memory comes from `arena`.
pub fn compare(arena: Allocator, old: Command, new: Command) Allocator.Error![]const Change {
    var c: Comparison = .{ .arena = arena };
    if (!eql(old.name, new.name)) {
        try c.add(.breaking, "the program is now called {s}", .{new.name}, .{ .path = old.name });
    }
    try c.compareCommands(old.name, old, new);
    std.mem.sort(Change, c.changes.items, {}, struct {
        fn lessThan(_: void, a: Change, b: Change) bool {
            return @backingInt(a.level) < @backingInt(b.level);
        }
    }.lessThan);
    return c.changes.items;
}

const Comparison = struct {
    arena: Allocator,
    changes: std.ArrayList(Change) = .empty,

    /// Where a change is.
    const At = struct {
        path: []const u8,
        subject: []const u8 = "",
        /// Of a flag an ancestor has too, which has reported the same.
        inherited: bool = false,
    };

    fn add(
        c: *Comparison,
        level: Level,
        comptime fmt: []const u8,
        values: anytype,
        at: At,
    ) Allocator.Error!void {
        const message = try std.fmt.allocPrint(c.arena, fmt, values);
        if (at.inherited) for (c.changes.items) |have| {
            if (have.level == level and at.path.len > have.command.len and
                at.path[have.command.len] == ' ' and
                std.mem.startsWith(u8, at.path, have.command) and
                eql(have.subject, at.subject) and eql(have.message, message)) return;
        };
        try c.changes.append(c.arena, .{
            .level = level,
            .command = at.path,
            .subject = at.subject,
            .message = message,
        });
    }

    fn compareCommands(
        c: *Comparison,
        path: []const u8,
        old: Command,
        new: Command,
    ) Allocator.Error!void {
        const at: At = .{ .path = path };
        if (new.deprecated) |why| if (old.deprecated == null) {
            try c.add(.warning, "deprecated: {s}", .{why}, at);
        };
        if (old.runnable and !new.runnable) {
            try c.add(.breaking, "no longer runs without a subcommand", .{}, at);
        }
        if (!old.confirm and new.confirm) try c.add(
            .breaking,
            "asks for confirmation, so a script must pass --yes",
            .{},
            at,
        );
        if (old.runnable and new.runnable) try c.compareArguments(path, old.args, new.args);
        for (old.flags) |*flag| try c.compareFlag(path, flag, new);
        for (new.flags) |*flag| if (counterpart(old, new, flag) == null) {
            const there: At = .{
                .path = path,
                .subject = try c.dashed(flag.name),
                .inherited = flag.inherited,
            };
            if (flag.required) {
                try c.add(.breaking, "new, and required", .{}, there);
            } else if (contains(old.hidden.flags, flag.name)) {
                try c.add(.added, "no longer hidden", .{}, there);
            } else try c.add(.added, "new", .{}, there);
        };
        for (old.hidden.flags) |name| {
            if (contains(new.hidden.flags, name) or findFlag(new.flags, name) != null) continue;
            try c.add(.warning, "removed (it was hidden)", .{}, .{
                .path = path,
                .subject = try c.dashed(name),
                .inherited = true,
            });
        }
        try c.compareConstraints(path, old, new);

        for (old.subcommands) |sub| {
            const sub_path = try std.fmt.allocPrint(c.arena, "{s} {s}", .{ path, sub.name });
            const there: At = .{ .path = sub_path };
            const now = findCommand(new.subcommands, sub.name) orelse {
                if (contains(new.hidden.commands, sub.name)) {
                    try c.add(.warning, "hidden now; what it takes is not compared", .{}, there);
                } else if (sub.topic) {
                    try c.add(.warning, "help topic removed", .{}, there);
                } else try c.removed(sub.deprecated, there);
                continue;
            };
            if (!eql(now.name, sub.name)) {
                try c.add(.added, "now called {s}; the old name still works", .{now.name}, there);
            }
            for (sub.aliases) |alias| {
                const other = findCommand(new.subcommands, alias) orelse {
                    try c.add(.breaking, "the alias {s} is removed", .{alias}, there);
                    continue;
                };
                if (other != now) try c.add(
                    .breaking,
                    "the alias {s} now means {s}",
                    .{ alias, other.name },
                    there,
                );
            }
            for (now.aliases) |alias| if (!contains(sub.aliases, alias) and !eql(alias, sub.name)) {
                try c.add(.added, "new alias {s}", .{alias}, there);
            };
            try c.compareCommands(sub_path, sub, now.*);
        }
        outer: for (new.subcommands) |sub| {
            if (findCommand(old.subcommands, sub.name) != null) continue;
            for (sub.aliases) |alias| for (old.subcommands) |had| {
                if (eql(had.name, alias)) continue :outer;
            };
            const shown = contains(old.hidden.commands, sub.name);
            try c.add(.added, "{s}", .{if (shown) "no longer hidden" else "new"}, .{
                .path = try std.fmt.allocPrint(c.arena, "{s} {s}", .{ path, sub.name }),
            });
        }
        for (old.hidden.commands) |name| {
            if (contains(new.hidden.commands, name)) continue;
            if (findCommand(new.subcommands, name) != null) continue;
            try c.add(.warning, "removed (it was hidden)", .{}, .{
                .path = try std.fmt.allocPrint(c.arena, "{s} {s}", .{ path, name }),
            });
        }
    }

    fn removed(c: *Comparison, deprecated: ?[]const u8, at: At) Allocator.Error!void {
        const how = if (deprecated == null) "removed" else "removed (it was deprecated)";
        try c.add(.breaking, "{s}", .{how}, at);
    }

    fn compareArguments(
        c: *Comparison,
        path: []const u8,
        old: Args,
        new: Args,
    ) Allocator.Error!void {
        const at: At = .{ .path = path };
        const old_max = old.max orelse std.math.maxInt(usize);
        const new_max = new.max orelse std.math.maxInt(usize);
        if (old.min != new.min or old_max != new_max) {
            const fewer = new.min > old.min or new_max < old_max;
            try c.add(
                if (fewer) .breaking else .added,
                "takes {f} (was {f})",
                .{ Count{ .args = new }, Count{ .args = old } },
                at,
            );
        }
        if (old.passthrough and !new.passthrough) {
            try c.add(.breaking, "no longer takes a command after --", .{}, at);
        } else if (!old.passthrough and new.passthrough) {
            const level: Level = if (old_max > 0) .breaking else .added;
            try c.add(level, "words after -- are a command, not arguments", .{}, at);
        }
        if (old.interspersed != new.interspersed and old_max > 0) {
            try c.add(.breaking, "{s}", .{if (new.interspersed)
                "flags after the arguments are now its own, not arguments"
            else
                "flags after the arguments are now arguments"}, at);
        }
        for (new.positionals, 0..) |now, i| {
            if (i >= old_max) break;
            // Words without a type took any text.
            const typed = i < old.positionals.len;
            const there: At = .{
                .path = path,
                .subject = try std.fmt.allocPrint(c.arena, "<{s}>", .{now.name}),
            };
            if (typed and !eql(old.positionals[i].name, now.name)) {
                const was = old.positionals[i];
                const moved = for (new.positionals) |p| {
                    if (eql(p.name, was.name)) break true;
                } else false;
                try c.add(
                    if (moved) .breaking else .warning,
                    "argument {d}, which was <{s}>",
                    .{ i + 1, was.name },
                    there,
                );
                if (moved) continue;
            }
            try c.compareValues(there, if (typed) old.positionals[i].value() else .{}, now.value());
        }
    }

    fn compareFlag(
        c: *Comparison,
        path: []const u8,
        old: *const Flag,
        new: Command,
    ) Allocator.Error!void {
        const at: At = .{
            .path = path,
            .subject = try c.dashed(old.name),
            .inherited = old.inherited,
        };
        const now = findFlag(new.flags, old.name) orelse {
            if (!contains(new.hidden.flags, old.name)) return c.removed(old.deprecated, at);
            return c.add(.warning, "hidden now; what it takes is not compared", .{}, at);
        };
        if (!eql(now.name, old.name)) {
            try c.add(.added, "now called --{s}; the old name still works", .{now.name}, at);
        }
        for (old.aliases) |alias| {
            const other = findFlag(new.flags, alias) orelse {
                try c.add(.breaking, "the alias --{s} is removed", .{alias}, at);
                continue;
            };
            if (other != now) try c.add(
                .breaking,
                "the alias --{s} now means --{s}",
                .{ alias, other.name },
                at,
            );
        }
        for (now.aliases) |alias| if (!contains(old.aliases, alias) and !eql(alias, old.name)) {
            try c.add(.added, "new alias --{s}", .{alias}, at);
        };
        if (old.short) |short| {
            const other = findShort(new.flags, short);
            if (other == null) {
                try c.add(.breaking, "-{s} is removed", .{short}, at);
            } else if (other != now) {
                try c.add(.breaking, "-{s} now means --{s}", .{ short, other.?.name }, at);
            }
        }
        if (now.short) |short| if (!same(old.short, short)) {
            try c.add(.added, "new short name -{s}", .{short}, at);
        };
        if (old.env) |env| if (!same(now.env, env)) {
            try c.add(.breaking, "${s} is no longer read", .{env}, at);
        };
        if (now.env) |env| if (!same(old.env, env)) {
            try c.add(.added, "${s} is read", .{env}, at);
        };
        if (now.deprecated) |why| if (old.deprecated == null) {
            try c.add(.warning, "deprecated: {s}", .{why}, at);
        };
        if (!old.required and now.required) try c.add(.breaking, "required", .{}, at);
        if (old.required and !now.required) try c.add(.added, "no longer required", .{}, at);
        for (now.requires) |name| {
            const needed = findFlag(new.flags, name) orelse continue;
            for (old.requires) |had| {
                if (findFlag(new.flags, had) == needed) break;
            } else try c.add(.breaking, "needs --{s} with it", .{name}, at);
        }
        if (old.kind != now.kind) return c.add(.breaking, "{s}", .{switch (now.kind) {
            .bool => "a switch now",
            .count => "counts how often it is given now",
            .value => "takes a value now",
        }}, at);
        if (old.kind != .value) return;
        if (old.repeatable and !now.repeatable) {
            try c.add(.breaking, "takes one value; it could be given more than once", .{}, at);
        } else if (!old.repeatable and now.repeatable) {
            try c.add(.added, "may be given more than once", .{}, at);
        }
        if (old.separator) |byte| if (!same(now.separator, byte)) {
            try c.add(.breaking, "no longer split at '{s}'", .{byte}, at);
        };
        if (now.separator) |byte| if (old.separator == null) {
            try c.add(.warning, "split at '{s}', which was part of the value", .{byte}, at);
        };
        const defaults = [_][]const u8{ now.default orelse "", old.default orelse "" };
        if (!eql(defaults[0], defaults[1])) try c.add(
            .warning,
            "defaults to {s} (was {s})",
            .{ orNothing(defaults[0]), orNothing(defaults[1]) },
            at,
        );
        try c.compareValues(at, old.value(), now.value());
    }

    fn compareValues(c: *Comparison, at: At, old: Value, new: Value) Allocator.Error!void {
        if (old.choices.len > 0 and new.choices.len > 0) {
            for (old.choices) |choice| if (!contains(new.choices, choice)) {
                try c.add(.breaking, "no longer takes {s}", .{choice}, at);
            };
            for (new.choices) |choice| if (!contains(old.choices, choice)) {
                try c.add(.added, "also takes {s}", .{choice}, at);
            };
            return;
        }
        const alike = old.type == new.type and old.choices.len == new.choices.len;
        if (!alike) {
            const wider = new.choices.len == 0 and
                (new.type == .string or (old.type == .int and new.type == .float));
            const level: Level = if (wider) .added else .breaking;
            try c.add(level, "takes {f} (was {f})", .{ new, old }, at);
            if (!wider) return;
        }
        if (alike and new.type == .custom and !eql(old.label, new.label)) try c.add(
            .warning,
            "takes a {s} (was a {s}), which may read a value otherwise",
            .{ new.label, old.label },
            at,
        );
        if (new.type == .int or new.type == .float) {
            const less = new.low > old.low or new.high < old.high;
            if (less or (alike and (new.low < old.low or new.high > old.high))) try c.add(
                if (less) .breaking else .added,
                "takes {f} (was {f})",
                .{
                    Bounds{ .low = new.low, .high = new.high },
                    Bounds{ .low = old.low, .high = old.high },
                },
                at,
            );
        }
        if (new.min_length > old.min_length) {
            try c.add(.breaking, "at least {d} long", .{new.min_length}, at);
        }
        if (new.max_length < old.max_length) {
            try c.add(.breaking, "at most {d} long", .{new.max_length}, at);
        }
        if (new.pattern) |pattern| if (!same(old.pattern, pattern)) try c.add(
            // Whether one pattern takes all another does is not worked out.
            if (old.pattern == null) .breaking else .warning,
            "must match {s}",
            .{pattern},
            at,
        );
    }

    /// The groups of flags one command line may not, or must, combine.
    fn compareConstraints(
        c: *Comparison,
        path: []const u8,
        old: Command,
        new: Command,
    ) Allocator.Error!void {
        for (new.constraints.exclusive) |group| for (group, 0..) |a, i| for (group[i + 1 ..]) |b| {
            const old_a = oldName(old, new, a) orelse continue;
            const old_b = oldName(old, new, b) orelse continue;
            if (!grouped(old.constraints.exclusive, old_a, old_b)) try c.add(
                .breaking,
                "--{s} and --{s} can no longer be given together",
                .{ a, b },
                .{ .path = path },
            );
        };
        outer: for (new.constraints.together) |group| for (group) |a| {
            const old_a = oldName(old, new, a) orelse continue;
            for (group) |b| {
                const old_b = oldName(old, new, b);
                if (old_b) |name| {
                    if (eql(name, old_a)) continue;
                    if (grouped(old.constraints.together, old_a, name)) continue;
                }
                try c.add(.breaking, "{f} must be given together", .{Names{ .list = group }}, .{
                    .path = path,
                });
                continue :outer;
            }
        };
        outer: for (new.constraints.one_required) |group| {
            for (old.constraints.one_required) |had| {
                for (had) |name| {
                    const now = findFlag(new.flags, name) orelse break;
                    if (!contains(group, now.name)) break;
                } else continue :outer;
            }
            for (group) |name| {
                const flag_now = findFlag(new.flags, name) orelse continue;
                const had = counterpart(old, new, flag_now) orelse continue;
                if (had.required) continue :outer;
            }
            try c.add(.breaking, "one of {f} is required", .{Names{ .list = group }}, .{
                .path = path,
            });
        }
    }

    fn dashed(c: *Comparison, name: []const u8) Allocator.Error![]const u8 {
        return std.mem.concat(c.arena, u8, &.{ "--", name });
    }
};

/// How many arguments a command takes: `1 argument`, `2 or more arguments`.
const Count = struct {
    args: Args,

    pub fn format(n: Count, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const max = n.args.max orelse return w.print("{d} or more arguments", .{n.args.min});
        if (max == 0) return w.writeAll("no arguments");
        if (n.args.min == max) {
            return w.print("{d} argument{s}", .{ max, if (max == 1) "" else "s" });
        }
        try w.print("{d} to {d} arguments", .{ n.args.min, max });
    }
};

/// `--a, --b`.
const Names = struct {
    list: []const []const u8,

    pub fn format(n: Names, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try writeJoined(w, "--", n.list);
    }
};

fn writeJoined(
    w: *std.Io.Writer,
    prefix: []const u8,
    list: []const []const u8,
) std.Io.Writer.Error!void {
    for (list, 0..) |item, i| try w.print("{s}{s}{s}", .{ if (i > 0) ", " else "", prefix, item });
}

fn orNothing(text: []const u8) []const u8 {
    return if (text.len > 0) text else "nothing";
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn same(a: ?[]const u8, b: []const u8) bool {
    return if (a) |text| eql(text, b) else false;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (eql(item, name)) return true;
    return false;
}

/// Whether one of `groups` holds both `a` and `b`.
fn grouped(groups: []const []const []const u8, a: []const u8, b: []const u8) bool {
    for (groups) |group| if (contains(group, a) and contains(group, b)) return true;
    return false;
}

/// The command `name` runs: its own name or an alias.
fn findCommand(list: []const Command, name: []const u8) ?*const Command {
    for (list) |*c| if (eql(c.name, name)) return c;
    for (list) |*c| if (contains(c.aliases, name)) return c;
    return null;
}

/// The flag `--<name>` gives; the nearest comes first in an export, as in the parser.
fn findFlag(list: []const Flag, name: []const u8) ?*const Flag {
    for (list) |*f| if (eql(f.name, name) or contains(f.aliases, name)) return f;
    return null;
}

fn findShort(list: []const Flag, short: []const u8) ?*const Flag {
    for (list) |*f| if (same(f.short, short)) return f;
    return null;
}

/// The old flag that `flag`, of `new`, is: the one whose name it takes, or that took its name.
fn counterpart(old: Command, new: Command, flag: *const Flag) ?*const Flag {
    for (old.flags) |*f| if (findFlag(new.flags, f.name) == flag) return f;
    return findFlag(old.flags, flag.name);
}

fn oldName(old: Command, new: Command, name: []const u8) ?[]const u8 {
    const flag = findFlag(new.flags, name) orelse return null;
    return (counterpart(old, new, flag) orelse return null).name;
}

const testing = std.testing;
const spec = @import("spec.zig");
const sets = @import("sets.zig");
const field = @import("field");
const json = @import("json.zig");
const Context = @import("Context.zig");

fn noop(_: *Context) !void {}

/// The tree of `root` through its export.
fn exported(arena: Allocator, root: *const @import("Command.zig")) !Command {
    var out: std.Io.Writer.Allocating = .init(arena);
    try json.write(&out.writer, root);
    return parse(arena, out.written());
}

fn expectChanges(comptime old: anytype, comptime new: anytype, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = comptime spec.command(old);
    const after = comptime spec.command(new);
    var out: std.Io.Writer.Allocating = .init(arena);
    const changes = try compare(arena, try exported(arena, &before), try exported(arena, &after));
    for (changes) |change| try out.writer.print("{f}\n", .{change});
    try testing.expectEqualStrings(expected, out.written());
}

/// The changes between a command with the flags `old` and one with `new`.
fn expectFlagChanges(comptime old: type, comptime new: type, expected: []const u8) !void {
    try expectChanges(
        .{ .name = "app", .flags = old, .run = noop },
        .{ .name = "app", .flags = new, .run = noop },
        expected,
    );
}

test "commands: removed, renamed, hidden, deprecated, added" {
    const leaf = struct {
        fn leaf(
            comptime name: []const u8,
            comptime aliases: []const []const u8,
        ) @import("Command.zig") {
            return spec.command(.{ .name = name, .aliases = aliases, .run = noop });
        }
    }.leaf;
    try expectChanges(comptime .{ .name = "app", .subcommands = .{
        leaf("gone", &.{}),
        spec.command(.{ .name = "old", .deprecated = "use new", .run = noop }),
        leaf("remove", &.{ "rm", "del" }),
        leaf("list", &.{ "ls", "l" }),
        leaf("quiet", &.{}),
        spec.command(.{ .name = "secret", .hidden = true, .run = noop }),
        spec.command(.{ .name = "shy", .hidden = true, .run = noop }),
        spec.command(.{ .name = "paths", .topic = true, .description = "x" }),
        leaf("group", &.{}),
    } }, .{ .name = "app", .subcommands = .{
        spec.command(.{
            .name = "delete",
            .aliases = &.{ "remove", "rm" },
            .deprecated = "use trash",
            .run = noop,
        }),
        leaf("list", &.{"ls"}),
        leaf("log", &.{"l"}),
        spec.command(.{ .name = "quiet", .hidden = true, .run = noop }),
        leaf("shy", &.{}),
        spec.command(.{ .name = "group", .subcommands = .{leaf("sub", &.{})} }),
    } },
        \\breaking: app gone: removed
        \\breaking: app old: removed (it was deprecated)
        \\breaking: app remove: the alias del is removed
        \\breaking: app list: the alias l now means log
        \\breaking: app group: no longer runs without a subcommand
        \\warning: app remove: deprecated: use trash
        \\warning: app quiet: hidden now; what it takes is not compared
        \\warning: app paths: help topic removed
        \\warning: app secret: removed (it was hidden)
        \\added: app remove: now called delete; the old name still works
        \\added: app group sub: new
        \\added: app log: new
        \\added: app shy: no longer hidden
        \\
    );
}

test "flags: names, variables, kinds, and what is asked of them" {
    const Old = struct {
        port: u16 = 80,
        host: []const u8 = "",
        trace: bool = false,
        verbose: bool = false,
        tags: []const []const u8 = &.{},
        list: []const []const u8 = &.{},
        key: []const u8,
        name: ?[]const u8 = null,
        shy: bool = false,
        a: bool = false,
        b: bool = false,
        c: bool = false,
    };
    const New = struct {
        listen: u16 = 8080,
        host: []const u8 = "",
        verbose: u8 = 0,
        tags: ?[]const u8 = null,
        list: []const []const u8 = &.{},
        key: ?[]const u8 = null,
        name: []const u8,
        shy: bool = false,
        a: bool = false,
        b: bool = false,
        c: bool = false,
        more: bool = false,
        must: u8,
    };
    try expectFlagChanges(sets.flags(Old, field.none, .{ .fields = .{
        .port = .{ .short = 'p', .env = "PORT" },
        .host = .{ .short = 'H', .aliases = &.{"address"} },
        .list = .{ .split = ',' },
    } }), sets.flags(New, field.none, .{
        .fields = .{
            .listen = .{ .short = 'H', .aliases = &.{"port"}, .env = "APP_PORT" },
            .host = .{ .short = 'p' },
            .verbose = .{ .count = true },
            .shy = .{ .hidden = true },
            .name = .{ .requires = &.{.host} },
        },
        .exclusive = &.{&.{ .a, .b, .more }},
        .together = &.{&.{ .b, .c }},
        .one_required = &.{ &.{ .a, .c }, &.{ .key, .c } },
    }),
        \\breaking: app --port: -p now means --host
        \\breaking: app --port: $PORT is no longer read
        \\breaking: app --host: the alias --address is removed
        \\breaking: app --host: -H now means --listen
        \\breaking: app --trace: removed
        \\breaking: app --verbose: counts how often it is given now
        \\breaking: app --tags: takes one value; it could be given more than once
        \\breaking: app --list: no longer split at ','
        \\breaking: app --name: required
        \\breaking: app --name: needs --host with it
        \\breaking: app --must: new, and required
        \\breaking: app: --a and --b can no longer be given together
        \\breaking: app: --b, --c must be given together
        \\breaking: app: one of --a, --c is required
        \\warning: app --port: defaults to 8080 (was 80)
        \\warning: app --shy: hidden now; what it takes is not compared
        \\added: app --port: now called --listen; the old name still works
        \\added: app --port: new short name -H
        \\added: app --port: $APP_PORT is read
        \\added: app --host: new short name -p
        \\added: app --key: no longer required
        \\added: app --more: new
        \\
    );
}

test "values: types, choices, and bounds, narrowed and widened" {
    const Old = struct {
        small: u16 = 0,
        big: u8 = 0,
        bounded: i32 = 1,
        ratio: f32 = 1,
        mode: enum { fast, safe } = .fast,
        text: []const u8 = "",
        free: []const u8 = "",
        number: u8 = 0,
        when: []const u8 = "",
    };
    const New = struct {
        small: u8 = 0,
        big: u16 = 0,
        bounded: i32 = 1,
        ratio: u8 = 1,
        mode: enum { fast, slow } = .fast,
        text: enum { a, b } = .a,
        free: []const u8 = "",
        number: []const u8 = "",
        when: ?field.When = null,
    };
    try expectFlagChanges(Old, sets.flags(New, field.Set(.{field.Spec(New){ .fields = .{
        .bounded = .{ .checks = &.{ .min(1), .max(9) } },
        .free = .{ .checks = &.{ .minLen(2), .glob("a*") } },
    } }}), .{}),
        \\breaking: app --small: takes 0 to 255 (was 0 to 65535)
        \\breaking: app --bounded: takes 1 to 9 (was -2147483648 to 2147483647)
        \\breaking: app --ratio: takes a whole number (was a number)
        \\breaking: app --mode: no longer takes safe
        \\breaking: app --text: takes a, b (was any text)
        \\breaking: app --free: at least 2 long
        \\breaking: app --free: must match a*
        \\breaking: app --when: takes a when (was any text)
        \\warning: app --text: defaults to a (was nothing)
        \\added: app --big: takes 0 to 65535 (was 0 to 255)
        \\added: app --mode: also takes slow
        \\added: app --number: takes any text (was a whole number)
        \\
    );
}

test "arguments: how many, of what type, in which order" {
    try expectChanges(.{
        .name = "app",
        .args = struct { from: []const u8, to: ?[]const u8 = null },
        .run = noop,
    }, .{
        .name = "app",
        .args = struct { to: []const u8, count: u8 },
        .run = noop,
    },
        \\breaking: app: takes 2 arguments (was 1 to 2 arguments)
        \\breaking: app <count>: argument 2, which was <to>
        \\warning: app <to>: argument 1, which was <from>
        \\
    );
    try expectChanges(.{
        .name = "app",
        .args = struct { from: []const u8, to: []const u8 },
        .run = noop,
    }, .{
        .name = "app",
        .args = struct { to: []const u8, from: []const u8 },
        .run = noop,
    },
        \\breaking: app <to>: argument 1, which was <from>
        \\breaking: app <from>: argument 2, which was <to>
        \\
    );
    try expectChanges(.{
        .name = "app",
        .args = .{ .min = 1, .max = 1 },
        .run = noop,
    }, .{
        .name = "app",
        .args = .{ .max = null, .interspersed = false },
        .run = noop,
    },
        \\breaking: app: flags after the arguments are now arguments
        \\added: app: takes 0 or more arguments (was 1 argument)
        \\
    );
    try expectChanges(.{
        .name = "app",
        .args = .{ .passthrough = true },
        .run = noop,
    }, .{
        .name = "app",
        .run = noop,
        .confirm = "Sure?",
    },
        \\breaking: app: asks for confirmation, so a script must pass --yes
        \\breaking: app: no longer takes a command after --
        \\added: app --yes: new
        \\
    );
}

test "an inherited flag is reported once" {
    const sub = comptime spec.command(.{ .name = "sub", .run = noop });
    try expectChanges(.{
        .name = "app",
        .persistent_flags = struct { trace: bool = false, level: u8 = 1 },
        .subcommands = .{sub},
    }, .{
        .name = "app",
        .persistent_flags = struct { level: u8 = 2, color: bool = false },
        .subcommands = .{sub},
    },
        \\breaking: app --trace: removed
        \\warning: app --level: defaults to 2 (was 1)
        \\added: app --color: new
        \\
    );
}

test "parse refuses what is no export, and one nested too deep" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.MissingField, parse(arena, "{}"));
    try testing.expectError(error.UnexpectedToken, parse(arena, "[]"));
    try testing.expectError(error.TooDeep, parse(arena, &@as([1000]u8, @splat('['))));
}
