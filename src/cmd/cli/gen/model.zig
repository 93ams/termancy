//! What an API offers, whichever description it was read from: groups of operations
//! (`api/operation.zig`), and the types that they take and give. `openapi.zig` and
//! `services.zig` fill it in; `emit.zig` writes it as Zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const operation = @import("api/operation.zig");
const Schema = @import("sys").protobuf.Schema;
const names = @import("names.zig");
const choice = @import("choice.zig");
const prose = @import("text.zig");
const Names = names.Names;
const Param = operation.Param;

pub const Type = union(enum) {
    /// JSON that Zig has no type for, and why: one of `Reason`'s texts, never the document's.
    any: Reason,
    string,
    /// Base64 in JSON.
    bytes,
    /// A part of a multipart form.
    file,
    bool,
    int: Int,
    /// The bits.
    float: u16,
    list: *const Type,
    map: *const Type,
    /// An index into `Model.defs`.
    def: u32,

    pub const Int = struct {
        bits: u16 = 64,
        signed: bool = true,
        /// A string in JSON.
        text: bool = false,
    };

    pub const Reason = enum {
        open,
        several,
        unsupported,

        pub fn note(r: Reason) []const u8 {
            return switch (r) {
                .open => "any JSON",
                .several => "one of several types",
                .unsupported => "not described in a way that Zig has a type for",
            };
        }
    };
};

pub const Field = struct {
    /// As in JSON.
    name: []const u8,
    type: Type,
    required: bool = false,
    nullable: bool = false,
    /// Left out of JSON when it is zero, as protobuf does.
    zero: bool = false,
    /// Set by the server only.
    read_only: bool = false,
    deprecated: bool = false,
    help: []const u8 = "",
};

pub const Def = struct {
    /// A Zig identifier in PascalCase.
    name: []const u8,
    shape: union(enum) {
        /// Being read: it is part of itself.
        pending,
        record: []const Field,
        choices: struct {
            names: []const []const u8,
            /// Protobuf's.
            numbers: []const i32 = &.{},
        },
        alias: Type,
    } = .pending,
};

pub const Group = struct {
    name: []const u8,
    summary: []const u8 = "",
    operations: std.ArrayList(operation.Operation) = .empty,
    names: Names = .{},
};

/// Something of the description that was left out, or taken as something simpler.
pub const Note = struct { where: []const u8, what: []const u8 };

pub const Model = struct {
    arena: Allocator,
    api: operation.Api,
    title: []const u8 = "",
    description: []const u8 = "",
    /// How users get the token of one of `api.schemes`.
    login: ?operation.Login = null,
    groups: std.StringArrayHashMapUnmanaged(Group) = .empty,
    group_names: Names = .{},
    defs: std.ArrayList(Def) = .empty,
    type_names: Names = .{},
    notes: std.ArrayList(Note) = .empty,
    /// What native gRPC's messages are like, when the methods are called by that.
    schema: ?Schema = null,
    /// Which operations to write.
    choice: choice.Choice = .{},
    /// Every operation of the description.
    entries: std.ArrayList(choice.Entry) = .empty,
    /// The group that all others are in, or empty to have them at the program's root.
    within: []const u8 = "",
    /// The user's file with `configure`, beside `src/api/`.
    client: []const u8 = "client.zig",

    pub fn init(arena: Allocator, program: []const u8) Allocator.Error!Model {
        var m: Model = .{ .arena = arena, .api = .{
            .name = program,
            .env = try names.screaming(arena, program),
        } };
        // `cli`'s own commands beside them, and those that a program often has.
        try m.group_names.reserve(arena, &.{ "help", "completion", "mcp", "version" });
        // `emit.zig`'s own.
        try m.type_names.reserve(arena, &.{"openenum"});
        return m;
    }

    /// The one scheme of an API that says nothing of any: many want a token all the same.
    pub fn defaultScheme(m: *Model) Allocator.Error!void {
        m.api.schemes = try m.arena.dupe(operation.Scheme, &.{.{
            .name = "token",
            .env = try std.mem.concat(m.arena, u8, &.{ m.api.env, "_TOKEN" }),
        }});
        m.api.security = &.{&.{"token"}};
    }

    pub fn note(
        m: *Model,
        where: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        const what = try std.fmt.allocPrint(m.arena, fmt, args);
        for (m.notes.items) |n| {
            if (std.mem.eql(u8, n.where, where) and std.mem.eql(u8, n.what, what)) return;
        }
        try m.notes.append(m.arena, .{ .where = where, .what = what });
    }

    /// The group known by `key`, called the first of `candidates` that is free.
    pub fn group(
        m: *Model,
        key: []const u8,
        candidates: []const []const u8,
        summary: []const u8,
    ) Allocator.Error!*Group {
        const entry = try m.groups.getOrPut(m.arena, key);
        if (!entry.found_existing) {
            const last = candidates[candidates.len - 1];
            const other = if (last.len == 0)
                "api"
            else
                try std.mem.concat(m.arena, u8, &.{ last, "-api" });
            const all = try std.mem.concat(m.arena, []const u8, &.{ candidates, &.{other} });
            entry.value_ptr.* = .{
                .name = try m.group_names.pick(m.arena, all, "-", key),
                .summary = summary,
            };
            try entry.value_ptr.names.reserve(m.arena, &.{"help"});
        }
        return entry.value_ptr;
    }

    /// Notes an operation, and says whether it is one to write.
    pub fn offer(m: *Model, entry: choice.Entry) Allocator.Error!bool {
        var own = entry;
        own.is_chosen = m.choice.takes(&own);
        try m.entries.append(m.arena, own);
        return own.is_chosen;
    }

    /// Says why the operation offered last is not written.
    pub fn leaveOut(
        m: *Model,
        where: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        const why = try std.fmt.allocPrint(m.arena, fmt, args);
        m.entries.items[m.entries.items.len - 1].left_out = why;
        try m.note(where, "left out: {s}", .{why});
    }

    /// A new type, `pending` until its shape is set.
    pub fn define(m: *Model, hint: []const u8, identity: []const u8) Allocator.Error!u32 {
        const name = try m.type_names.pick(
            m.arena,
            &.{try names.pascal(m.arena, hint)},
            "",
            identity,
        );
        try m.defs.append(m.arena, .{ .name = name });
        return @intCast(m.defs.items.len - 1);
    }

    /// `t`, or what it is another name for.
    pub fn resolved(m: *const Model, t: Type) Type {
        var at = t;
        // As long as the chain can be, unless it is a ring, which `breakRings` ends.
        for (0..m.defs.items.len + 1) |_| {
            if (at != .def) return at;
            switch (m.defs.items[at.def].shape) {
                .alias => |alias| at = alias,
                else => return at,
            }
        }
        return .{ .any = .unsupported };
    }

    fn record(m: *const Model, t: Type) ?[]const Field {
        const at = m.resolved(t);
        if (at != .def) return null;
        return switch (m.defs.items[at.def].shape) {
            .record => |all| all,
            else => null,
        };
    }

    /// Makes `any` of each alias that is only made of itself (`A` a list of `A`), which no
    /// Zig type can be. Call it once all are defined.
    pub fn breakRings(m: *Model) Allocator.Error!void {
        const seen = try m.arena.alloc(u32, m.defs.items.len);
        @memset(seen, 0);
        for (0..seen.len) |start| {
            var at: u32 = @intCast(start);
            while (seen[at] == 0) {
                seen[at] = @intCast(start + 1);
                var t = switch (m.defs.items[at].shape) {
                    .alias => |alias| alias,
                    else => break,
                };
                while (true) switch (t) {
                    .list, .map => |inner| t = inner.*,
                    else => break,
                };
                if (t != .def) break;
                at = t.def;
                if (seen[at] == start + 1 and m.defs.items[at].shape == .alias)
                    m.defs.items[at].shape = .{ .alias = .{ .any = .unsupported } };
            }
        }
    }

    // -- Parameters --------------------------------------------------------------------------

    /// How many flags a body's fields may take before those within fields are given as JSON.
    const max_flags = 60;

    /// A flag for each field of `t`, and for those of the records in it, two deep, unless that
    /// makes too many. False when `t` has no fields to make flags of.
    pub fn bodyParams(m: *Model, out: *std.ArrayList(Param), t: Type) Allocator.Error!bool {
        if (m.record(t) == null) return false;
        var depth: usize = 3;
        while (depth > 0) {
            depth -= 1;
            var list: std.ArrayList(Param) = .empty;
            var stack: std.ArrayList(u32) = .empty;
            try m.flatten(&list, &stack, t, &.{}, depth);
            if (list.items.len > max_flags and depth > 0) continue;
            try out.appendSlice(m.arena, list.items);
            return true;
        }
        unreachable;
    }

    fn flatten(
        m: *Model,
        out: *std.ArrayList(Param),
        stack: *std.ArrayList(u32),
        t: Type,
        within: []const []const u8,
        depth: usize,
    ) Allocator.Error!void {
        const def = m.resolved(t).def;
        try stack.append(m.arena, def);
        defer _ = stack.pop();
        for (m.record(t).?) |f| {
            if (f.read_only) continue;
            // Enough to know that it is too many.
            if (depth > 0 and out.items.len > max_flags) return;
            const inner = m.resolved(f.type);
            if (depth > 0) if (m.record(inner)) |sub| {
                if (sub.len > 0 and std.mem.findScalar(u32, stack.items, inner.def) == null) {
                    const path = try std.mem.concat(m.arena, []const u8, &.{ within, &.{f.name} });
                    try m.flatten(out, stack, inner, path, depth - 1);
                    continue;
                }
            };
            var p = m.param(f.name, f.type);
            p.in = .body;
            p.within = within;
            p.help = f.help;
            p.required = f.required;
            p.deprecated = f.deprecated;
            try out.append(m.arena, p);
        }
    }

    /// How a value of type `t` is typed on a command line.
    pub fn param(m: *const Model, name: []const u8, t: Type) Param {
        var p: Param = .{ .flag = "", .name = name };
        switch (m.resolved(t)) {
            .any => p.kind = .any,
            .string => {},
            .bytes => p.kind = .bytes,
            .file => p.kind = .file,
            .bool => p.kind = .bool,
            .int => |int| p.kind = if (int.text) .int_text else .int,
            .float => p.kind = .number,
            .list => |item| {
                p = m.param(name, item.*);
                // Of lists, each value is one list; a map is one object.
                if (p.many != .one or p.kind == .pair) {
                    p.kind = .json;
                    p.choices = &.{};
                }
                p.many = .repeat;
            },
            .map => |item| {
                p.kind = if (m.resolved(item.*) == .string) .pair else .json;
                if (p.kind == .pair) p.many = .repeat;
            },
            .def => |index| switch (m.defs.items[index].shape) {
                .choices => |choices| p.choices = choices.names,
                else => p.kind = .json,
            },
        }
        return p;
    }

    /// Names each parameter's flag after it, or where that is taken, after where it goes too.
    pub fn nameParams(m: *Model, params: []Param) Allocator.Error!void {
        var taken: Names = .{};
        try taken.reserve(m.arena, &operation.reserved);
        for (std.enums.values(@FieldType(Param, "in"))) |in| for (params) |*p| {
            if (p.in != in) continue;
            const path = try std.mem.concat(m.arena, []const u8, &.{ p.within, &.{p.name} });
            const whole = try std.mem.join(m.arena, ".", path);
            const name = try names.kebab(m.arena, whole);
            const where = try std.mem.concat(m.arena, u8, &.{
                @tagName(in), if (name.len > 0) "-" else "", name,
            });
            const identity = try std.mem.concat(m.arena, u8, &.{ @tagName(in), ":", whole });
            // A word cannot start with a digit's `-1`, which is a number.
            const own = if (name.len > 0 and std.ascii.isDigit(name[0])) "" else name;
            p.flag = try taken.pick(m.arena, &.{ own, where }, "-", identity);
        };
    }

    // -- Answers -----------------------------------------------------------------------------

    const max_columns = 6;

    /// Where the rows of an answer of type `t` are, and which of their fields fit in a line.
    /// `listed` says that it is a page of a list.
    pub fn answer(
        m: *const Model,
        op: *operation.Operation,
        t: Type,
        listed: bool,
    ) Allocator.Error!void {
        const at = m.resolved(t);
        if (at == .list) {
            op.columns = try m.columns(at.list.*);
            return;
        }
        const fields = m.record(at) orelse return;
        var found: ?Field = null;
        for (fields) |f| {
            const inner = m.resolved(f.type);
            if (inner == .list and m.record(inner.list.*) != null) {
                if (found != null) return; // which of them?
                found = f;
            } else if (!listed and !isAboutPages(f.name)) return;
        }
        const f = found orelse return;
        op.items = f.name;
        op.columns = try m.columns(m.resolved(f.type).list.*);
    }

    /// Whether a field beside a list says something of the list only.
    fn isAboutPages(name: []const u8) bool {
        for ([_][]const u8{
            "count", "total", "page",    "next",       "prev", "more",        "cursor", "token",
            "url",   "limit", "offset",  "incomplete", "size", "unreachable", "first",  "last",
            "etag",  "kind",  "$schema", "links",      "meta", "pagination",
        }) |word| if (std.ascii.findIgnoreCase(name, word) != null) return true;
        return std.mem.eql(u8, name, "object");
    }

    fn columns(m: *const Model, t: Type) Allocator.Error![]const []const u8 {
        const all = m.record(t) orelse return &.{};
        var scalars: std.ArrayList([]const u8) = .empty;
        for (all) |f| switch (m.resolved(f.type)) {
            .list, .map, .any, .bytes, .file => {},
            .def => |index| if (m.defs.items[index].shape == .choices)
                try scalars.append(m.arena, f.name),
            else => try scalars.append(m.arena, f.name),
        };
        if (scalars.items.len <= max_columns) return scalars.items;
        const telling = [_][]const u8{
            "id",    "number", "name",   "full_name", "displayname", "display_name", "login",
            "title", "status", "state",  "type",      "email",       "amount",       "currency",
            "size",  "count",  "labels", "version",   "created",     "created_at",   "createtime",
        };
        var chosen: std.ArrayList([]const u8) = .empty;
        for (telling) |want| for (scalars.items) |name| {
            if (chosen.items.len < max_columns and std.ascii.eqlIgnoreCase(name, want))
                try chosen.append(m.arena, name);
        };
        for (scalars.items) |name| {
            if (chosen.items.len == max_columns) break;
            const has = for (chosen.items) |other| {
                if (std.mem.eql(u8, other, name)) break true;
            } else false;
            if (!has) try chosen.append(m.arena, name);
        }
        return chosen.items;
    }

    /// The type of the field of `t` that is called `name` in JSON.
    pub fn fieldType(m: *const Model, t: Type, name: []const u8) ?Type {
        for (m.record(t) orelse return null) |f| if (std.mem.eql(u8, f.name, name)) return f.type;
        return null;
    }

    /// Whether `t` has a field `name`, whatever its case and separators; its real name.
    pub fn fieldLike(m: *const Model, t: Type, name: []const u8) ?[]const u8 {
        for (m.record(t) orelse return null) |f| if (sameName(f.name, name)) return f.name;
        return null;
    }

    /// The `--all` of an operation whose parameters are named: a token in the answer that
    /// one of the parameters takes.
    pub fn tokenPage(
        m: *const Model,
        op: *operation.Operation,
        t: Type,
    ) Allocator.Error!void {
        const pairs = [_][2][]const u8{
            .{ "pageToken", "nextPageToken" }, .{ "cursor", "nextCursor" },
            .{ "nextToken", "nextToken" },     .{ "marker", "nextMarker" },
        };
        for (pairs) |pair| for (op.params) |p| {
            if (p.in == .path or p.within.len > 0 or !sameName(p.name, pair[0])) continue;
            const next = m.fieldLike(t, pair[1]) orelse continue;
            var paged = op.*;
            paged.items = "";
            try m.answer(&paged, t, true);
            if (paged.items.len == 0) continue;
            op.items = paged.items;
            op.columns = paged.columns;
            op.page = .{ .token = .{ .flag = p.flag, .next = next } };
            return;
        };
    }
};

fn sameName(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and (a[i] == '_' or a[i] == '-')) i += 1;
        while (j < b.len and (b[j] == '_' or b[j] == '-')) j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        if (std.ascii.toLower(a[i]) != std.ascii.toLower(b[j])) return false;
        i += 1;
        j += 1;
    }
}

/// A description on one line, with what else a user should know of the value.
pub fn helpOf(
    arena: Allocator,
    description: []const u8,
    default: []const u8,
) Allocator.Error![]const u8 {
    const said = try prose.line(arena, try prose.clean(arena, description), 300);
    if (default.len == 0) return said;
    const shown = try prose.line(arena, try prose.clean(arena, default), 60);
    if (shown.len == 0) return said;
    return std.fmt.allocPrint(arena, "{s}{s}(default: {s})", .{
        said, if (said.len > 0) " " else "", shown,
    });
}
