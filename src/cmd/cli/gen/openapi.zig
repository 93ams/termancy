//! Reads an OpenAPI document, 3.0 to 3.2, into a `Model`.
//!
//! The document may be anybody's. A `$ref` leads into the document or to a file under its
//! directory, and one to another place is never followed; schemas that contain themselves end
//! at a name; and `max_steps` bounds what a small document can be made to unfold to. What an
//! operation needs and this does not know leaves that operation out, with a note.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cfg = @import("cfg");
const Value = cfg.Value;
const model = @import("model.zig");
const operation = @import("api/operation.zig");
const names = @import("names.zig");
const prose = @import("text.zig");
const emit = @import("emit.zig");
const Model = model.Model;
const Type = model.Type;
const Param = operation.Param;

pub const Error = Allocator.Error || error{
    /// Not a document to read; `Files.problem` says why.
    InvalidApi,
    Canceled,
};

/// The files that a description is made of, read as they are referred to.
pub const Files = struct {
    context: *anyopaque,
    /// The tree of a file, by its path from the description's directory: relative, and
    /// without `..`. Null when there is none or it cannot be read.
    load: *const fn (context: *anyopaque, path: []const u8) Error!?*const Value,
    loaded: std.StringHashMapUnmanaged(?*const Value) = .empty,
    problem: []const u8 = "",

    fn get(f: *Files, arena: Allocator, path: []const u8) Error!?*const Value {
        const entry = try f.loaded.getOrPut(arena, path);
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            // Loading may load others, and move the entry.
            const value = try f.load(f.context, path);
            f.loaded.getPtr(path).?.* = value;
            return value;
        }
        return entry.value_ptr.*;
    }
};

/// How many schemas may be read, counting one again each time it is part of another.
const max_steps = 2_000_000;
const max_depth = 64;

/// Fills `m` from the document at `path`, which `files` has.
pub fn read(m: *Model, files: *Files, path: []const u8) Error!void {
    var r: Reader = .{ .m = m, .arena = m.arena, .files = files };
    try r.document(path);
}

/// A place in a document. Its address is the identity of the type that is there.
const Node = struct {
    /// The document's path.
    file: []const u8,
    /// `/components/schemas/Pet`.
    at: []const u8,
    value: *const Value,

    fn table(n: Node) ?*const cfg.Table {
        return if (n.value.* == .table) &n.value.table else null;
    }

    fn has(n: Node, key: []const u8) bool {
        const t = n.table() orelse return false;
        return t.contains(key);
    }

    fn text(n: Node, key: []const u8) []const u8 {
        const t = n.table() orelse return "";
        const value = t.get(key) orelse return "";
        return if (value == .string) value.string else "";
    }

    fn flag(n: Node, key: []const u8) ?bool {
        const t = n.table() orelse return null;
        const value = t.get(key) orelse return null;
        return if (value == .bool) value.bool else null;
    }
};

const Reader = struct {
    m: *Model,
    arena: Allocator,
    files: *Files,
    /// The types that have a definition, by where they are.
    defs: std.StringHashMapUnmanaged(u32) = .empty,
    steps: usize = 0,

    fn fail(r: *Reader, comptime fmt: []const u8, args: anytype) Error {
        r.files.problem = try std.fmt.allocPrint(r.arena, fmt, args);
        return error.InvalidApi;
    }

    fn step(r: *Reader) Error!void {
        r.steps += 1;
        if (r.steps > max_steps)
            return r.fail("its schemas unfold to too many: one contains others many times", .{});
    }

    /// What is under `key`, a reference followed.
    fn child(r: *Reader, n: Node, key: []const u8) Error!?Node {
        const table = n.table() orelse return null;
        const value = table.getPtr(key) orelse return null;
        return try r.follow(.{ .file = n.file, .at = try r.below(n.at, key), .value = value });
    }

    fn item(r: *Reader, n: Node, index: usize) Error!?Node {
        const at = try std.fmt.allocPrint(r.arena, "{s}/{d}", .{ n.at, index });
        return r.follow(.{ .file = n.file, .at = at, .value = &n.value.array.items[index] });
    }

    fn below(r: *Reader, at: []const u8, key: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = try .initCapacity(r.arena, at.len + key.len + 1);
        try out.appendSlice(r.arena, at);
        try out.append(r.arena, '/');
        for (key) |c| switch (c) {
            '~' => try out.appendSlice(r.arena, "~0"),
            '/' => try out.appendSlice(r.arena, "~1"),
            else => try out.append(r.arena, c),
        };
        return out.items;
    }

    /// What `n` is, or what it refers to; null, with a note, for a reference that leads
    /// nowhere or may not be followed.
    fn follow(r: *Reader, start: Node) Error!?Node {
        var n = start;
        for (0..max_depth) |_| {
            const ref = n.text("$ref");
            if (ref.len == 0) return n;
            n = try r.resolve(n.file, ref) orelse return null;
        }
        try r.m.note(start.at, "its $ref leads back to itself", .{});
        return null;
    }

    fn resolve(r: *Reader, file: []const u8, ref: []const u8) Error!?Node {
        const hash = std.mem.findScalar(u8, ref, '#') orelse ref.len;
        const pointer = if (hash < ref.len) ref[hash + 1 ..] else "";
        const target = if (hash == 0) file else target: {
            const name = ref[0..hash];
            if (std.mem.find(u8, name, "://") != null or std.mem.startsWith(u8, name, "//") or
                std.mem.findScalar(u8, name, ':') != null)
            {
                try r.m.note(ref, "a $ref to another place is not fetched", .{});
                return null;
            }
            const dir = std.fs.path.dirnamePosix(file) orelse "";
            break :target try inside(r.arena, dir, try decoded(r.arena, name)) orelse {
                try r.m.note(ref, "a $ref out of the document's directory is not read", .{});
                return null;
            };
        };
        const root = try r.files.get(r.arena, target) orelse {
            try r.m.note(ref, "the $ref's file cannot be read", .{});
            return null;
        };
        var at = root;
        const path = try decoded(r.arena, pointer);
        if (path.len > 0) {
            var parts = std.mem.splitScalar(u8, path, '/');
            const lead = parts.first();
            const found = if (lead.len > 0) false else while (parts.next()) |part| {
                at = try step1(r.arena, at, part) orelse break false;
            } else true;
            if (!found) {
                try r.m.note(ref, "the $ref leads nowhere", .{});
                return null;
            }
        }
        return .{ .file = target, .at = path, .value = at };
    }

    fn step1(arena: Allocator, value: *const Value, part: []const u8) Error!?*const Value {
        const slashes = try std.mem.replaceOwned(u8, arena, part, "~1", "/");
        const key = try std.mem.replaceOwned(u8, arena, slashes, "~0", "~");
        switch (value.*) {
            .table => |*t| return t.getPtr(key),
            .array => |*a| {
                const index = std.fmt.parseInt(usize, key, 10) catch return null;
                return if (index < a.items.len) &a.items[index] else null;
            },
            else => return null,
        }
    }

    // -- The document ------------------------------------------------------------------------

    fn document(r: *Reader, path: []const u8) Error!void {
        const m = r.m;
        const value = try r.files.get(r.arena, path) orelse
            return if (r.files.problem.len > 0) error.InvalidApi else r.fail("cannot read it", .{});
        const root: Node = .{ .file = path, .at = "", .value = value };
        if (root.has("swagger")) return r.fail(
            "it is Swagger 2.0; convert it to OpenAPI 3 first, as with the converter at " ++
                "https://converter.swagger.io",
            .{},
        );
        const version = root.text("openapi");
        if (!std.mem.startsWith(u8, version, "3."))
            return r.fail("it is not an OpenAPI 3 document: there is no \"openapi: 3.x\"", .{});
        if (try r.child(root, "info")) |info| {
            m.title = try prose.summary(r.arena, try prose.clean(r.arena, info.text("title")));
            m.description = try prose.clean(r.arena, info.text("description"));
        }
        m.api.server = try r.server(root) orelse "";
        try r.schemes(root);
        const summaries = try r.tags(root);
        const paths = try r.child(root, "paths") orelse return;
        const table = paths.table() orelse return r.fail("\"paths\" is not a map", .{});
        for (table.keys()) |key| {
            // Extensions.
            if (std.mem.startsWith(u8, key, "x-")) continue;
            const item_node = try r.child(paths, key) orelse continue;
            for (methods) |method| {
                const op = try r.child(item_node, method[0]) orelse continue;
                if (op.value.* != .table) continue;
                m.seen += 1;
                const where = try std.fmt.allocPrint(r.arena, "{t} {s}", .{ method[1], key });
                r.operationAt(where, key, method[1], item_node, op, &summaries) catch |err|
                    switch (err) {
                        // Said in a note.
                        error.Unsupported => {},
                        else => |e| return e,
                    };
            }
        }
        try m.breakRings();
    }

    const methods = [_]struct { []const u8, std.http.Method }{
        .{ "get", .GET },       .{ "post", .POST }, .{ "put", .PUT },         .{ "patch", .PATCH },
        .{ "delete", .DELETE }, .{ "head", .HEAD }, .{ "options", .OPTIONS }, .{ "trace", .TRACE },
    };

    /// The first server of `n`, or null when it names none.
    fn server(r: *Reader, n: Node) Error!?[]const u8 {
        const servers = try r.child(n, "servers") orelse return null;
        if (servers.value.* != .array or servers.value.array.items.len == 0) return null;
        const first = try r.item(servers, 0) orelse return null;
        const variables = try r.child(first, "variables");
        var out: std.ArrayList(u8) = .empty;
        var pieces = std.mem.splitScalar(u8, first.text("url"), '{');
        try out.appendSlice(r.arena, pieces.first());
        while (pieces.next()) |piece| {
            const end = std.mem.findScalar(u8, piece, '}') orelse return "";
            const variable = try r.child(variables orelse return "", piece[0..end]);
            try out.appendSlice(r.arena, (variable orelse return "").text("default"));
            try out.appendSlice(r.arena, piece[end + 1 ..]);
        }
        const url = std.mem.trimEnd(u8, out.items, "/");
        if (url.len == 0) return "";
        const known = url[0] == '/' or std.ascii.startsWithIgnoreCase(url, "https://") or
            std.ascii.startsWithIgnoreCase(url, "http://");
        for (url) |c| if (!std.ascii.isPrint(c) or c == ' ') return "";
        if (!known or std.mem.findAny(u8, url, "?#@") != null) {
            try r.m.note(url, "a server's URL that is not used", .{});
            return "";
        }
        return url;
    }

    fn schemes(r: *Reader, root: Node) Error!void {
        const m = r.m;
        var list: std.ArrayList(operation.Scheme) = .empty;
        var envs: names.Names = .{};
        // `password` is the one beside a basic scheme's user.
        try envs.reserve(r.arena, &.{ "server", "password", "token" });
        if (try r.child(root, "components")) |components| {
            if (try r.child(components, "securitySchemes")) |all| if (all.table()) |table| {
                var bearers: usize = 0;
                for (table.keys()) |key| {
                    const s = try r.child(all, key) orelse continue;
                    var scheme: operation.Scheme = .{ .name = key, .env = "" };
                    const kind = s.text("type");
                    const in = s.text("in");
                    const how = s.text("scheme");
                    if (eql(kind, "http") and std.ascii.eqlIgnoreCase(how, "basic")) {
                        scheme.kind = .basic;
                    } else if (eql(kind, "http") and std.ascii.eqlIgnoreCase(how, "bearer") or
                        eql(kind, "oauth2") or eql(kind, "openIdConnect"))
                    {
                        bearers += 1;
                    } else if (eql(kind, "apiKey") and isToken(s.text("name")) and
                        (eql(in, "header") or eql(in, "query") or eql(in, "cookie")))
                    {
                        scheme.kind = if (eql(in, "header"))
                            .header
                        else if (eql(in, "query")) .query else .cookie;
                        scheme.param = s.text("name");
                    } else {
                        try m.note(key, "a security scheme that is not known: " ++
                            "src/client.zig can add what it needs", .{});
                        continue;
                    }
                    try list.append(r.arena, scheme);
                }
                for (list.items) |*scheme| {
                    const own = if (scheme.kind == .bearer and bearers == 1)
                        "token"
                    else if (scheme.kind == .basic) "user" else try envs.pick(
                        r.arena,
                        &.{try names.kebab(r.arena, scheme.name)},
                        "-",
                        scheme.name,
                    );
                    scheme.env = try std.mem.concat(r.arena, u8, &.{
                        m.api.env, "_", try names.screaming(r.arena, own),
                    });
                }
            };
        }
        if (list.items.len == 0) return m.defaultScheme();
        m.api.schemes = list.items;
        m.api.security = try r.security(root) orelse either: {
            const each = try r.arena.alloc([]const []const u8, list.items.len);
            for (list.items, each) |scheme, *one|
                one.* = try r.arena.dupe([]const u8, &.{scheme.name});
            break :either each;
        };
    }

    fn security(r: *Reader, n: Node) Error!?[]const []const []const u8 {
        const all = try r.child(n, "security") orelse return null;
        if (all.value.* != .array) return null;
        var list: std.ArrayList([]const []const u8) = .empty;
        next: for (all.value.array.items) |alternative| {
            if (alternative != .table or alternative.table.count() == 0) continue;
            for (alternative.table.keys()) |key| {
                for (r.m.api.schemes) |scheme| {
                    if (eql(scheme.name, key)) break;
                } else continue :next;
            }
            try list.append(r.arena, alternative.table.keys());
        }
        return list.items;
    }

    /// What the document says of each tag.
    fn tags(r: *Reader, root: Node) Error!std.StringHashMapUnmanaged([]const u8) {
        var out: std.StringHashMapUnmanaged([]const u8) = .empty;
        const all = try r.child(root, "tags") orelse return out;
        if (all.value.* != .array) return out;
        for (0..all.value.array.items.len) |i| {
            const tag = try r.item(all, i) orelse continue;
            const said = try prose.clean(r.arena, tag.text("description"));
            try out.put(r.arena, tag.text("name"), try prose.summary(r.arena, said));
        }
        return out;
    }

    // -- An operation ------------------------------------------------------------------------

    const OperationError = Error || error{Unsupported};

    fn unsupported(
        r: *Reader,
        where: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) OperationError {
        try r.m.note(where, "left out: " ++ fmt, args);
        return error.Unsupported;
    }

    fn operationAt(
        r: *Reader,
        where: []const u8,
        path: []const u8,
        method: std.http.Method,
        item_node: Node,
        node: Node,
        summaries: *const std.StringHashMapUnmanaged([]const u8),
    ) OperationError!void {
        const m = r.m;
        const arena = r.arena;
        if (method == .TRACE) return r.unsupported(where, "TRACE", .{});
        if (!std.mem.startsWith(u8, path, "/")) return r.unsupported(where, "its path", .{});
        for (path) |c| {
            if (!std.ascii.isPrint(c)) return r.unsupported(where, "its path", .{});
            if (std.mem.findScalar(u8, " \"<>\\^`|#", c) != null)
                return r.unsupported(where, "a '{c}' in its path", .{c});
        }

        var op: operation.Operation = .{ .name = "", .method = method, .path = path };
        const description = try prose.clean(arena, node.text("description"));
        const summary = try prose.clean(arena, node.text("summary"));
        op.summary = try prose.summary(arena, if (summary.len > 0) summary else description);
        if (op.summary.len == 0) op.summary = try prose.clean(arena, where);
        op.description = if (description.len == 0) op.summary else description;
        if (node.flag("deprecated") orelse false) op.deprecated = "the API means to remove it";
        op.server = try r.server(node) orelse try r.server(item_node);
        op.security = try r.security(node);

        const id = node.text("operationId");
        const hint = try names.pascal(arena, if (id.len > 0) id else where);
        var params: std.ArrayList(Param) = .empty;
        try r.parameters(where, hint, &params, item_node, node);
        try r.pathParams(where, path, &params);
        try r.requestBody(where, hint, &op, &params, node);
        const answered = try r.responses(hint, &op, node);
        for (params.items) |p| if (p.name.len == 0)
            return r.unsupported(where, "a parameter without a name", .{});
        try m.nameParams(params.items);
        op.params = params.items;
        if (answered) |t| {
            try m.answer(&op, t, op.page != null);
            try m.tokenPage(&op, t);
        }
        // A `Link` header on what is not a list says nothing of pages.
        if (op.page != null and op.page.? == .link and
            (answered == null or (op.items.len == 0 and m.resolved(answered.?) != .list)))
            op.page = null;

        const group = try r.groupOf(path, node, summaries);
        op.name = try operationName(arena, group, id, method, path);
        op.name = try group.names.pick(arena, &.{
            op.name,
            try names.kebab(arena, if (id.len > 0) id else where),
        }, "-", where);
        try group.operations.append(arena, op);
    }

    fn groupOf(
        r: *Reader,
        path: []const u8,
        node: Node,
        summaries: *const std.StringHashMapUnmanaged([]const u8),
    ) Error!*model.Group {
        const arena = r.arena;
        var tag: []const u8 = "";
        if (node.table().?.get("tags")) |list| if (list == .array and list.array.items.len > 0) {
            if (list.array.items[0] == .string) tag = list.array.items[0].string;
        };
        if (tag.len == 0) {
            var segments = std.mem.tokenizeScalar(u8, path, '/');
            tag = while (segments.next()) |segment| {
                if (segment[0] == '{' or isVersion(segment) or eql(segment, "api")) continue;
                break segment;
            } else "api";
        }
        const name = try names.kebab(arena, tag);
        const said = summaries.get(tag) orelse "";
        const summary = if (said.len > 0) said else try prose.line(
            arena,
            try std.fmt.allocPrint(arena, "The {s} operations", .{try prose.clean(arena, tag)}),
            80,
        );
        return r.m.group(tag, &.{name}, summary);
    }

    /// Adds the operation's parameters, those of its path that it does not replace among them.
    fn parameters(
        r: *Reader,
        where: []const u8,
        hint: []const u8,
        out: *std.ArrayList(Param),
        item_node: Node,
        node: Node,
    ) OperationError!void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for ([_]Node{ node, item_node }) |from| {
            const list = try r.child(from, "parameters") orelse continue;
            if (list.value.* != .array) continue;
            for (0..list.value.array.items.len) |i| {
                const p = try r.item(list, i) orelse
                    return r.unsupported(where, "a parameter that cannot be read", .{});
                const parts = [_][]const u8{ p.text("in"), ":", p.text("name") };
                const key = try std.mem.concat(r.arena, u8, &parts);
                if ((try seen.getOrPut(r.arena, key)).found_existing) continue;
                try r.parameter(where, hint, out, p);
            }
        }
    }

    fn parameter(
        r: *Reader,
        where: []const u8,
        hint: []const u8,
        out: *std.ArrayList(Param),
        node: Node,
    ) OperationError!void {
        const m = r.m;
        const name = node.text("name");
        const required = node.flag("required") orelse false;
        const in = std.meta.stringToEnum(@FieldType(Param, "in"), node.text("in")) orelse .body;
        if (in == .body) return r.unsupported(where, "a parameter in \"{s}\"", .{
            try prose.clean(r.arena, node.text("in")),
        });
        if (in == .header) for ([_][]const u8{ "accept", "content-type", "authorization" }) |h| {
            // They are said elsewhere in the document.
            if (std.ascii.eqlIgnoreCase(h, name)) return;
        };
        if ((in == .header or in == .cookie) and !isToken(name))
            return r.unsupported(where, "a {t} that cannot be one", .{in});
        const type_name = try std.mem.concat(r.arena, u8, &.{ hint, "-", name });
        const schema = try r.child(node, "schema");
        const t: Type = if (schema) |s| try r.typeOf(s, type_name, 0) else .{ .any = .open };
        var p = m.param(name, t);
        p.in = in;
        p.required = required;
        p.deprecated = node.flag("deprecated") orelse false;
        p.help = try r.helpFor(node, schema);
        if (schema == null) {
            // `content`: one JSON text.
            p.kind = if (node.has("content")) .json else .string;
            return out.append(r.arena, p);
        }

        const style = node.text("style");
        const explode = node.flag("explode") orelse (style.len == 0 or eql(style, "form"));
        switch (in) {
            .path => {
                if (style.len > 0 and !eql(style, "simple"))
                    return r.unsupported(where, "a path in the style \"{s}\"", .{
                        try prose.clean(r.arena, style),
                    });
                // Typed as it goes into the path: `a,b`.
                if (p.many != .one or p.kind == .json or p.kind == .any) {
                    p.many = .one;
                    p.kind = .string;
                    p.choices = &.{};
                }
                return out.append(r.arena, p);
            },
            .header, .cookie => {
                if (p.many != .one) p.many = .comma;
                if (p.kind == .any) p.kind = .string;
                if (p.kind == .json or p.kind == .pair)
                    return r.dropped(where, name, required, "an object in a header");
                return out.append(r.arena, p);
            },
            .query, .body => {},
        }
        const deep = eql(style, "deepObject");
        if (try r.recordIn(schema.?)) |object| {
            if (!deep and !explode)
                return r.dropped(where, name, required, "an object in one value");
            // Which of the fields a required one must have is not said.
            try r.inner(out, if (deep) name else "", object, type_name, deep, p.help, 0);
            // Another form that it may have, as a number in place of a range.
            if (p.kind != .any) return;
            p.kind = .string;
            return out.append(r.arena, p);
        }
        if (p.kind == .json or p.kind == .pair)
            return r.dropped(where, name, required, "an object whose fields are not said");
        if (p.kind == .any) p.kind = .string;
        if (p.many != .one) p.many = if (deep)
            .index
        else if (explode)
            .repeat
        else if (eql(style, "spaceDelimited")) .space else if (eql(style, "pipeDelimited"))
            .pipe
        else
            .comma;
        try out.append(r.arena, p);
    }

    /// A parameter that cannot be sent: a note, or without it, no operation.
    fn dropped(
        r: *Reader,
        where: []const u8,
        name: []const u8,
        required: bool,
        comptime what: []const u8,
    ) OperationError!void {
        const shown = try prose.clean(r.arena, name);
        if (required) return r.unsupported(where, "the parameter {s}: " ++ what, .{shown});
        try r.m.note(where, "without the parameter {s}: " ++ what, .{shown});
    }

    /// The schema of an object with fields that `schema` is, or that it may be.
    fn recordIn(r: *Reader, schema: Node) Error!?Node {
        if (schema.has("properties")) return schema;
        for ([_][]const u8{ "anyOf", "oneOf", "allOf" }) |key| {
            const list = try r.child(schema, key) orelse continue;
            if (list.value.* != .array) continue;
            for (0..list.value.array.items.len) |i| {
                const one = try r.item(list, i) orelse continue;
                if (one.has("properties")) return one;
            }
        }
        return null;
    }

    /// The fields of an object in a query: `outer[name]`, or without an `outer`, `name`.
    fn inner(
        r: *Reader,
        out: *std.ArrayList(Param),
        outer: []const u8,
        object: Node,
        hint: []const u8,
        deep: bool,
        help: []const u8,
        depth: usize,
    ) OperationError!void {
        const properties = try r.child(object, "properties") orelse return;
        const table = properties.table() orelse return;
        for (table.keys()) |key| {
            const schema = try r.child(properties, key) orelse continue;
            const name = if (outer.len == 0) key else try std.fmt.allocPrint(
                r.arena,
                "{s}[{s}]",
                .{ outer, key },
            );
            const type_name = try std.mem.concat(r.arena, u8, &.{ hint, "-", key });
            if (deep and depth < 2) if (try r.recordIn(schema)) |sub| {
                try r.inner(out, name, sub, type_name, deep, "", depth + 1);
                continue;
            };
            var p = r.m.param(name, try r.typeOf(schema, type_name, 0));
            if (p.kind == .json or p.kind == .pair) continue;
            if (p.kind == .any) p.kind = .string;
            if (p.many != .one and deep) p.many = .index;
            const own = try r.helpFor(schema, schema);
            p.help = if (own.len > 0) own else help;
            try out.append(r.arena, p);
        }
    }

    /// Puts the parameters of the path in the order they have there, with one for each part
    /// that the document does not describe.
    fn pathParams(
        r: *Reader,
        where: []const u8,
        path: []const u8,
        params: *std.ArrayList(Param),
    ) OperationError!void {
        var ordered: std.ArrayList(Param) = .empty;
        var pieces = std.mem.splitScalar(u8, path, '{');
        if (std.mem.findScalar(u8, pieces.first(), '}') != null)
            return r.unsupported(where, "its path", .{});
        next: while (pieces.next()) |piece| {
            const end = std.mem.findScalar(u8, piece, '}') orelse
                return r.unsupported(where, "its path", .{});
            const name = std.mem.trimStart(u8, piece[0..end], "+");
            if (name.len == 0 or std.mem.findScalar(u8, piece[end + 1 ..], '}') != null)
                return r.unsupported(where, "its path", .{});
            for (ordered.items) |p| if (eql(p.name, name)) continue :next;
            const p = for (params.items) |p| {
                if (p.in == .path and eql(p.name, name)) break p;
            } else Param{ .flag = "", .in = .path, .name = name, .required = true };
            try ordered.append(r.arena, p);
        }
        for (params.items) |p| if (p.in != .path) try ordered.append(r.arena, p);
        params.* = ordered;
    }

    fn requestBody(
        r: *Reader,
        where: []const u8,
        hint: []const u8,
        op: *operation.Operation,
        params: *std.ArrayList(Param),
        node: Node,
    ) OperationError!void {
        const body = try r.child(node, "requestBody") orelse return;
        const content = try r.child(body, "content") orelse return;
        const table = content.table() orelse return;
        if (table.count() == 0) return;
        var chosen: []const u8 = table.keys()[0];
        var kind: @FieldType(operation.Body, "kind") = .raw;
        for (table.keys()) |key| {
            const other = bodyKind(key);
            // The enum has them in the order of what is best sent from a command line.
            if (@backingInt(other) < @backingInt(kind)) {
                kind = other;
                chosen = key;
            }
        }
        if (!isMediaType(chosen)) return r.unsupported(where, "its body's type", .{});
        op.body = .{
            .kind = kind,
            .type = if (std.mem.findScalar(u8, chosen, '*') == null)
                chosen
            else if (kind == .json) "application/json" else "application/octet-stream",
            .required = body.flag("required") orelse false,
            .fields = false,
        };
        if (kind == .raw) return;
        const media = try r.child(content, chosen) orelse return;
        const schema = try r.child(media, "schema") orelse return;
        const type_name = try std.mem.concat(r.arena, u8, &.{ hint, "-request" });
        const t = try r.typeOf(schema, type_name, 0);
        const before = params.items.len;
        op.body.?.fields = try r.m.bodyParams(params, t);
        const fields = params.items[before..];
        const encoding = try r.child(media, "encoding");
        for (fields) |*p| switch (kind) {
            .raw => unreachable,
            .json => if (p.kind == .file) {
                p.kind = .string;
            },
            .form => {
                if (p.kind == .file) p.kind = .string;
                const outer = if (p.within.len > 0) p.within[0] else p.name;
                const e = if (encoding) |e| try r.child(e, outer) else null;
                const style = if (e) |one| one.text("style") else "";
                if (p.many == .repeat and eql(style, "deepObject")) p.many = .index;
            },
            // A file in an object would be text in JSON.
            .multipart => if (p.kind == .file and p.within.len > 0) {
                p.kind = .string;
            },
        };
    }

    fn bodyKind(content_type: []const u8) @FieldType(operation.Body, "kind") {
        const end = std.mem.findScalar(u8, content_type, ';') orelse content_type.len;
        const bare = std.mem.trim(u8, content_type[0..end], " ");
        if (isJson(bare)) return .json;
        if (std.ascii.eqlIgnoreCase(bare, "application/x-www-form-urlencoded")) return .form;
        if (std.ascii.eqlIgnoreCase(bare, "multipart/form-data")) return .multipart;
        return .raw;
    }

    /// The type of the answer when all went well, if it is JSON.
    fn responses(
        r: *Reader,
        hint: []const u8,
        op: *operation.Operation,
        node: Node,
    ) OperationError!?Type {
        const all = try r.child(node, "responses") orelse return null;
        const table = all.table() orelse return null;
        var best: ?[]const u8 = null;
        for (table.keys()) |key| {
            if (key.len != 3 or key[0] != '2') continue;
            if (best == null or std.mem.lessThan(u8, key, best.?)) best = key;
        }
        const response = try r.child(all, best orelse "default") orelse return null;
        const content = try r.child(response, "content") orelse return null;
        const types = content.table() orelse return null;
        var json: ?[]const u8 = null;
        for (types.keys()) |key| {
            if (std.ascii.startsWithIgnoreCase(key, "text/event-stream")) {
                op.events = true;
            } else if (json == null and bodyKind(key) == .json) json = key;
        }
        const chosen = json orelse {
            if (!op.events and types.count() > 0 and isMediaType(types.keys()[0]))
                op.accept = types.keys()[0];
            return null;
        };
        if (isMediaType(chosen) and !eql(chosen, "application/json") and !op.events and
            std.mem.findScalar(u8, chosen, '*') == null) op.accept = chosen;
        if (try r.child(response, "headers")) |headers| if (headers.table()) |h| {
            for (h.keys()) |key| if (std.ascii.eqlIgnoreCase(key, "link")) {
                op.page = .link;
            };
        };
        const media = try r.child(content, chosen) orelse return null;
        const schema = try r.child(media, "schema") orelse return null;
        return try r.typeOf(schema, try std.mem.concat(r.arena, u8, &.{ hint, "-response" }), 0);
    }

    // -- Schemas -----------------------------------------------------------------------------

    /// The type of a schema. `hint` names it when it has no name of its own.
    fn typeOf(r: *Reader, schema: Node, hint: []const u8, depth: usize) Error!Type {
        try r.step();
        if (depth > max_depth) return .{ .any = .unsupported };
        const key = try std.mem.concat(r.arena, u8, &.{ schema.file, "#", schema.at });
        if (r.defs.get(key)) |index| return .{ .def = index };
        const component = named(schema.at);
        // Those with a name are types of their own; of the others, only what must have one.
        if (component == null and !try r.needsName(schema)) return r.shape(schema, hint, depth);
        const index = try r.m.define(component orelse hint, key);
        try r.defs.put(r.arena, key, index);
        const t = try r.shape(schema, r.m.defs.items[index].name, depth);
        const def = &r.m.defs.items[index];
        // `shape` gave the definition a record or choices, or this is another name for `t`.
        if (def.shape == .pending) def.shape = .{ .alias = t };
        return .{ .def = index };
    }

    /// `Pet` of `/components/schemas/Pet`, or of a file's `/$defs/Pet`.
    fn named(at: []const u8) ?[]const u8 {
        for ([_][]const u8{ "/components/schemas/", "/$defs/", "/definitions/" }) |under| {
            if (!std.mem.startsWith(u8, at, under)) continue;
            const rest = at[under.len..];
            if (rest.len > 0 and std.mem.findScalar(u8, rest, '/') == null) return rest;
        }
        return null;
    }

    fn needsName(r: *Reader, schema: Node) Error!bool {
        if (schema.has("properties") or isChoice(schema)) return true;
        const all = try r.child(schema, "allOf") orelse return false;
        return all.value.* == .array and all.value.array.items.len > 1;
    }

    fn isChoice(schema: Node) bool {
        const table = schema.table() orelse return false;
        const list = table.get("enum") orelse return false;
        if (list != .array) return false;
        for (list.array.items) |one| if (one != .string and one != .null) return false;
        return true;
    }

    /// The type a schema describes; a record or choices are set as the last definition that
    /// is pending under `hint`.
    fn shape(r: *Reader, schema: Node, hint: []const u8, depth: usize) Error!Type {
        const table = schema.table() orelse return .{ .any = .open };
        if (isChoice(schema)) {
            var list: std.ArrayList([]const u8) = .empty;
            for (table.get("enum").?.array.items) |one| {
                if (one == .string) try list.append(r.arena, one.string);
            }
            if (list.items.len > 500 or !emit.areTags(list.items)) return .string;
            r.set(hint, .{ .choices = .{ .names = list.items } });
            return .string;
        }
        if (table.contains("properties")) return r.record(schema, hint, depth);
        if (try r.child(schema, "allOf")) |all| if (all.value.* == .array) {
            const items = all.value.array.items;
            if (items.len == 1) {
                const only = try r.item(all, 0) orelse return .{ .any = .unsupported };
                return r.typeOf(only, hint, depth + 1);
            }
            if (items.len > 1) return r.record(schema, hint, depth);
        };
        for ([_][]const u8{ "oneOf", "anyOf" }) |key| {
            const all = try r.child(schema, key) orelse continue;
            if (all.value.* == .array) return r.oneOf(all, hint, depth);
        }
        const format = schema.text("format");
        const kind = kindOf(schema);
        if (eql(kind, "string")) {
            if (eql(format, "binary")) return .file;
            if (eql(format, "byte") or eql(schema.text("contentEncoding"), "base64")) return .bytes;
            return if (schema.has("contentMediaType")) .file else .string;
        }
        if (eql(kind, "boolean")) return .bool;
        if (eql(kind, "integer"))
            return .{ .int = .{ .bits = if (eql(format, "int32")) 32 else 64 } };
        if (eql(kind, "number")) return .{ .float = if (eql(format, "float")) 32 else 64 };
        if (eql(kind, "array")) {
            const items = try r.child(schema, "items") orelse return .{ .list = &any_json };
            return .{ .list = try r.boxed(try r.typeOf(
                items,
                try std.mem.concat(r.arena, u8, &.{ hint, "-item" }),
                depth + 1,
            )) };
        }
        if (eql(kind, "several")) return .{ .any = .several };
        if (try r.child(schema, "additionalProperties")) |values| if (values.value.* == .table)
            return .{ .map = try r.boxed(try r.typeOf(
                values,
                try std.mem.concat(r.arena, u8, &.{ hint, "-value" }),
                depth + 1,
            )) };
        return .{ .any = .open };
    }

    const any_json: Type = .{ .any = .open };

    fn boxed(r: *Reader, t: Type) Allocator.Error!*const Type {
        const out = try r.arena.create(Type);
        out.* = t;
        return out;
    }

    /// Gives the definition called `name` its shape, if it is waiting for one.
    fn set(r: *Reader, name: []const u8, value: @FieldType(model.Def, "shape")) void {
        var i = r.m.defs.items.len;
        while (i > 0) {
            i -= 1;
            const def = &r.m.defs.items[i];
            if (!eql(def.name, name)) continue;
            if (def.shape == .pending) def.shape = value;
            return;
        }
    }

    /// `type`, the one beside `null` of a list, or `several`.
    fn kindOf(schema: Node) []const u8 {
        const value = schema.table().?.get("type") orelse return "";
        switch (value) {
            .string => |s| return s,
            .array => |list| {
                var found: []const u8 = "";
                for (list.items) |one| {
                    if (one != .string or eql(one.string, "null")) continue;
                    if (found.len > 0) return "several";
                    found = one.string;
                }
                return found;
            },
            else => return "",
        }
    }

    fn isNullable(r: *Reader, schema: Node) Error!bool {
        const table = schema.table() orelse return true;
        if (schema.flag("nullable") orelse false) return true;
        if (table.get("type")) |t| switch (t) {
            .string => |s| if (eql(s, "null")) return true,
            .array => |list| for (list.items) |one| {
                if (one == .string and eql(one.string, "null")) return true;
            },
            else => {},
        };
        if (table.get("enum")) |list| if (list == .array) for (list.array.items) |one| {
            if (one == .null) return true;
        };
        for ([_][]const u8{ "oneOf", "anyOf" }) |key| {
            const all = try r.child(schema, key) orelse continue;
            if (all.value.* != .array) continue;
            for (0..all.value.array.items.len) |i| {
                const one = try r.item(all, i) orelse continue;
                if (one.value.* == .table and eql(kindOf(one), "null")) return true;
                if (one.flag("nullable") orelse false) return true;
            }
        }
        return false;
    }

    /// The one type that all alternatives have, or any JSON.
    fn oneOf(r: *Reader, all: Node, hint: []const u8, depth: usize) Error!Type {
        var found: ?Type = null;
        for (0..all.value.array.items.len) |i| {
            const one = try r.item(all, i) orelse return .{ .any = .unsupported };
            if (one.value.* == .table and eql(kindOf(one), "null")) continue;
            const name = try std.fmt.allocPrint(r.arena, "{s}-{d}", .{ hint, i + 1 });
            var t = try r.typeOf(one, name, depth + 1);
            if (found) |other| {
                const a = r.m.resolved(other);
                // A text, or some that are known: a text.
                const b = r.m.resolved(t);
                if (r.isText(a) and r.isText(b)) t = .string else if (!std.meta.eql(a, b) or
                    a == .list or a == .map) return .{ .any = .several };
            }
            found = t;
        }
        return found orelse .{ .any = .open };
    }

    fn isText(r: *Reader, t: Type) bool {
        return t == .string or t == .def and r.m.defs.items[t.def].shape == .choices;
    }

    fn record(r: *Reader, schema: Node, hint: []const u8, depth: usize) Error!Type {
        var c: Collected = .{};
        try r.collect(schema, hint, &c, depth);
        for (c.fields.values()) |*f| {
            const required = c.required.contains(f.name);
            f.required = required and !f.read_only;
        }
        // `allOf` of what is not an object.
        if (c.fields.count() == 0 and !schema.has("properties")) return .{ .any = .unsupported };
        r.set(hint, .{ .record = c.fields.values() });
        return .{ .any = .unsupported }; // not looked at: the definition has its shape
    }

    const Collected = struct {
        fields: std.StringArrayHashMapUnmanaged(model.Field) = .empty,
        required: std.StringHashMapUnmanaged(void) = .empty,
    };

    /// The fields of `schema`, and of all that it is made of.
    fn collect(
        r: *Reader,
        schema: Node,
        hint: []const u8,
        c: *Collected,
        depth: usize,
    ) Error!void {
        try r.step();
        if (depth > max_depth) return;
        const table = schema.table() orelse return;
        if (try r.child(schema, "allOf")) |all| if (all.value.* == .array) {
            for (0..all.value.array.items.len) |i| {
                const part = try r.item(all, i) orelse continue;
                // Under the same name, so that a field's type has the same one through any.
                try r.collect(part, named(part.at) orelse hint, c, depth + 1);
            }
        };
        if (table.get("required")) |list| if (list == .array) for (list.array.items) |one| {
            if (one == .string) try c.required.put(r.arena, one.string, {});
        };
        const properties = try r.child(schema, "properties") orelse return;
        const fields = properties.table() orelse return;
        for (fields.keys(), fields.values()) |key, *raw| {
            const own: Node = .{ .file = "", .at = "", .value = raw };
            const node = try r.child(properties, key) orelse {
                try c.fields.put(r.arena, key, .{ .name = key, .type = .{ .any = .unsupported } });
                continue;
            };
            const name = try std.mem.concat(r.arena, u8, &.{ hint, "-", key });
            const said = own.text("description");
            const write_only = node.flag("writeOnly") orelse own.flag("writeOnly") orelse false;
            try c.fields.put(r.arena, key, .{
                .name = key,
                .type = try r.typeOf(node, name, depth + 1),
                .nullable = write_only or try r.isNullable(node),
                .read_only = node.flag("readOnly") orelse own.flag("readOnly") orelse false,
                .deprecated = node.flag("deprecated") orelse false,
                .help = if (said.len > 0)
                    try model.helpOf(r.arena, said, try r.defaultOf(node))
                else
                    try r.helpFor(node, node),
            });
        }
    }

    fn helpFor(r: *Reader, node: Node, schema: ?Node) Error![]const u8 {
        var said = node.text("description");
        if (said.len == 0) if (schema) |s| {
            said = s.text("description");
        };
        return model.helpOf(r.arena, said, if (schema) |s| try r.defaultOf(s) else "");
    }

    /// The value a server takes when there is none, when it is a short one.
    fn defaultOf(r: *Reader, schema: Node) Error![]const u8 {
        const table = schema.table() orelse return "";
        return switch (table.get("default") orelse return "") {
            .string => |s| s,
            .bool => |b| if (b) "true" else "false",
            .int => |i| try std.fmt.allocPrint(r.arena, "{d}", .{i}),
            .float => |f| if (@abs(f) < 1e15 and (f == 0 or @abs(f) > 1e-6))
                try std.fmt.allocPrint(r.arena, "{d}", .{f})
            else
                "",
            else => "",
        };
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// `v1`, `v2beta`, `2.0`.
fn isVersion(segment: []const u8) bool {
    const rest = if (segment[0] == 'v') segment[1..] else segment;
    return rest.len > 0 and std.ascii.isDigit(rest[0]) and rest.len <= 10;
}

/// Whether `text` can be a header's or a cookie's name.
fn isToken(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
            return false;
    }
    return text.len > 0;
}

fn isMediaType(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isPrint(c)) return false;
    return std.mem.findScalar(u8, text, '/') != null;
}

fn isJson(bare: []const u8) bool {
    return std.ascii.eqlIgnoreCase(bare, "application/json") or
        std.ascii.endsWithIgnoreCase(bare, "+json") or eql(bare, "*/*") or
        std.ascii.eqlIgnoreCase(bare, "application/*");
}

/// `%20` as a space; a `%` that starts nothing stays.
fn decoded(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return std.Uri.percentDecodeInPlace(try arena.dupe(u8, text));
}

/// `path` from `dir`, both under the description's directory; null when it leads out.
fn inside(arena: Allocator, dir: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    if (path.len == 0 or path[0] == '/' or std.mem.findAny(u8, path, "\\\x00") != null) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ dir, path }) |text| {
        var it = std.mem.tokenizeScalar(u8, text, '/');
        while (it.next()) |part| {
            if (eql(part, ".")) continue;
            if (!eql(part, "..")) {
                try parts.append(arena, part);
            } else if (parts.pop() == null) return null;
        }
    }
    return if (parts.items.len == 0) null else try std.mem.join(arena, "/", parts.items);
}

/// `get` of `getPet` in the group `pet`, or without an id, the method and the path's parts.
fn operationName(
    arena: Allocator,
    group: *const model.Group,
    id: []const u8,
    method: std.http.Method,
    path: []const u8,
) Allocator.Error![]const u8 {
    var name = try names.kebab(arena, id);
    // FastAPI's: `get_item_items__item_id__get`, for `get_item`.
    const added = try std.fmt.allocPrint(arena, "-{s}-{s}", .{
        try names.kebab(arena, path),
        try std.ascii.allocLowerString(arena, @tagName(method)),
    });
    if (name.len > added.len and std.mem.endsWith(u8, name, added))
        name = name[0 .. name.len - added.len];
    if (name.len > 0) {
        const singular = std.mem.trimEnd(u8, group.name, "s");
        for ([_][]const u8{ group.name, singular }) |word| {
            if (word.len == 0 or name.len < word.len + 2) continue;
            if (std.mem.startsWith(u8, name, word) and name[word.len] == '-')
                return name[word.len + 1 ..];
            const rest = name.len - word.len;
            if (std.mem.endsWith(u8, name, word) and name[rest - 1] == '-')
                return name[0 .. rest - 1];
        }
        return name;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{t}", .{method});
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| {
        const word = try names.kebab(arena, segment);
        if (word.len == 0 or eql(word, group.name) or isVersion(segment)) continue;
        try out.print(arena, "-{s}{s}", .{ if (segment[0] == '{') "by-" else "", word });
    }
    return std.ascii.allocLowerString(arena, out.items);
}

// -- Tests ---------------------------------------------------------------------------------

const testing = std.testing;

/// Documents in memory, as YAML.
const Memory = struct {
    arena: Allocator,
    texts: []const struct { []const u8, []const u8 },

    fn load(context: *anyopaque, path: []const u8) Error!?*const Value {
        const memory: *Memory = @ptrCast(@alignCast(context));
        for (memory.texts) |text| {
            if (!eql(text[0], path)) continue;
            const value = try memory.arena.create(Value);
            const options: cfg.yaml.ParseOptions = .{ .aliases = true };
            value.* = cfg.yaml.parseWith(memory.arena, text[1], null, options) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidApi;
            return value;
        }
        return null;
    }
};

/// What is written for a document, or an error; both files parse as Zig.
pub fn written(arena: Allocator, text: []const u8, others: []const u8) ![2][]const u8 {
    var memory: Memory = .{ .arena = arena, .texts = &.{
        .{ "api.yaml", text }, .{ "sub/other.yaml", others },
    } };
    var files: Files = .{ .context = &memory, .load = Memory.load };
    var m: Model = try .init(arena, "app");
    try read(&m, &files, "api.yaml");
    return emit.checked(arena, &m);
}

fn expectIn(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("not in:\n{s}\n", .{text});
    try testing.expectEqualStrings(part, "");
}

test "references, within the document and beside it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const text = try written(state.allocator(),
        \\openapi: "3.0.3"
        \\paths:
        \\  /a~b/{x}: { $ref: "sub/other.yaml#/paths/~1shared" }
        \\  /loop: { get: { operationId: loop, parameters: [ { $ref: "#/x" } ] } }
        \\x: { $ref: "#/x" }
    ,
        \\paths:
        \\  /shared:
        \\    get:
        \\      operationId: shared
        \\      responses:
        \\        "200":
        \\          content: { application/json: { schema: { $ref: "#/types/One%20Two" } } }
        \\types:
        \\  One Two: { type: object, properties: { a: { $ref: "../api.yaml#/nothing" } } }
    );
    try expectIn(text[0], ".path = \"/a~b/{x}\",\n    .params = &.{\n        .{ .flag = \"x\"");
    try testing.expectEqual(null, std.mem.find(u8, text[0], "loop"));
    try expectIn(text[1], "pub const SharedResponse = struct {");
    try expectIn(text[1], "a: ?std.json.Value = null");
}

test "names of operations, and of groups with nothing to name them" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const text = try written(state.allocator(),
        \\openapi: "3.1.0"
        \\paths:
        \\  /items/{item_id}:
        \\    get: { operationId: get_item_items__item_id__get, tags: [ items ] }
        \\    put: { operationId: rename_items_item_id_get, tags: [ "'" ] }
    , "");
    try expectIn(text[0], "const @\"items get\"");
    try expectIn(text[0], ".name = \"rename-items-item-id-get\"");
    try testing.expectEqual(null, std.mem.find(u8, text[0], "(\"-"));
}

test "a document that unfolds to too much" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena,
        \\openapi: "3.1.0"
        \\paths: { /a: { get: { responses: { "200": { content: { application/json: {
        \\  schema: { $ref: "#/components/schemas/S0" } } } } } } } }
        \\components:
        \\  schemas:
        \\
    );
    for (0..40) |i| try text.print(arena,
        \\    S{d}: {{ allOf: [ {{ $ref: "#/components/schemas/S{d}" }},
        \\      {{ $ref: "#/components/schemas/S{d}" }} ] }}
        \\
    , .{ i, i + 1, i + 1 });
    try testing.expectError(error.InvalidApi, written(arena, text.items, ""));
}

test "what is not an OpenAPI 3 document" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    for ([_][]const u8{
        "", "[]", "a: 1", "swagger: '2.0'", "openapi: 4.0.0", "openapi: 3.1.0\npaths: []",
    }) |text| try testing.expectError(error.InvalidApi, written(state.allocator(), text, ""));
}

test inside {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectEqualStrings("a/c.yaml", (try inside(arena, "a/b", "../c.yaml")).?);
    for ([_][]const u8{ "../../c", "/etc/passwd", "", "a\\..\\b", ".." }) |path|
        try testing.expectEqual(null, try inside(arena, "a", path));
}
