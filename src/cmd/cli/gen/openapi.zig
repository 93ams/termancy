//! Reads an OpenAPI document, 3.0 to 3.2, or 2.0, which was called Swagger, into a `Model`.
//! https://spec.openapis.org/oas/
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
    /// The document's root when it is Swagger 2.0: what it says of all operations.
    swagger: ?Node = null,
    root: ?Node = null,
    /// Whether an operation that is written takes the login's token.
    login_is_used: bool = false,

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
        r.root = root;
        if (root.has("swagger")) {
            r.swagger = root;
        } else if (!std.mem.startsWith(u8, root.text("openapi"), "3.")) return r.fail(
            "it is not an OpenAPI document: there is no \"openapi: 3.x\", nor \"swagger: 2.0\"",
            .{},
        );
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
                const where = try std.fmt.allocPrint(r.arena, "{t} {s}", .{ method[1], key });
                r.operationAt(where, key, method[1], item_node, op, &summaries) catch |err|
                    switch (err) {
                        // Said in a note.
                        error.Unsupported => {},
                        else => |e| return e,
                    };
            }
        }
        if (!r.login_is_used) m.login = null;
        try m.breakRings();
    }

    const methods = [_]struct { []const u8, std.http.Method }{
        .{ "get", .GET },       .{ "post", .POST }, .{ "put", .PUT },         .{ "patch", .PATCH },
        .{ "delete", .DELETE }, .{ "head", .HEAD }, .{ "options", .OPTIONS }, .{ "trace", .TRACE },
    };

    /// The first server of `n`, or null when it names none.
    fn server(r: *Reader, n: Node) Error!?[]const u8 {
        if (r.swagger) |root| return try r.usable(try r.hostOf(root, n) orelse return null);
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
        return try r.usable(out.items);
    }

    /// Where the operations of `n` are, a Swagger document or an operation of it, or null for
    /// one that does not say.
    fn hostOf(r: *Reader, root: Node, n: Node) Error!?[]const u8 {
        const all = try r.texts(n, "schemes");
        const host = root.text("host");
        if (n.at.len > 0 and (all.len == 0 or host.len == 0)) return null;
        const path = root.text("basePath");
        if (host.len == 0) return path;
        const scheme = for (all) |one| {
            if (eql(one, "https")) break one;
        } else if (all.len > 0) all[0] else "https";
        return try std.mem.concat(r.arena, u8, &.{ scheme, "://", host, path });
    }

    /// `text` without a `/` at its end, or empty, with a note, if it is not a base URL.
    fn usable(r: *Reader, text: []const u8) Error![]const u8 {
        const url = std.mem.trimEnd(u8, text, "/");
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
        const components = if (r.swagger != null) root else try r.child(root, "components");
        const under = if (r.swagger != null) "securityDefinitions" else "securitySchemes";
        if (components) |outer| {
            if (try r.child(outer, under)) |all| if (all.table()) |table| {
                var bearers: usize = 0;
                for (table.keys()) |key| {
                    const s = try r.child(all, key) orelse continue;
                    var scheme: operation.Scheme = .{ .name = key, .env = "" };
                    const kind = s.text("type");
                    const in = s.text("in");
                    const how = s.text("scheme");
                    if (eql(kind, "basic") or
                        eql(kind, "http") and std.ascii.eqlIgnoreCase(how, "basic"))
                    {
                        scheme.kind = .basic;
                    } else if (eql(kind, "http") and std.ascii.eqlIgnoreCase(how, "bearer") or
                        eql(kind, "oauth2") or eql(kind, "openIdConnect"))
                    {
                        bearers += 1;
                        if (!eql(kind, "http")) try r.login(key, s);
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

    /// What of `s`, an oauth2 or openIdConnect scheme called `key`, a program can log in with.
    // shortcut: the first such scheme only; a program has one `login`.
    fn login(r: *Reader, key: []const u8, s: Node) Error!void {
        const m = r.m;
        var l: operation.Login = .{ .name = m.api.name, .env = m.api.env, .scheme = key };
        var offers_offline = false;
        if (eql(s.text("type"), "openIdConnect")) {
            const suffix = "/.well-known/openid-configuration";
            const url = try r.endpoint(key, s, "openIdConnectUrl");
            if (std.mem.endsWith(u8, url, suffix)) {
                l.issuer = url[0 .. url.len - suffix.len];
            } else if (url.len > 0)
                try m.note(key, "no login: its address does not end with {s}", .{suffix});
        } else {
            const flows = if (r.swagger != null) s else try r.child(s, "flows") orelse return;
            const names_old = [_][]const u8{ "accessCode", "application", "" };
            const names_new = [_][]const u8{
                "authorizationCode", "clientCredentials", "deviceAuthorization",
            };
            for (names_old, names_new) |old, new| {
                const flow = if (r.swagger == null)
                    try r.child(flows, new) orelse continue
                else if (old.len > 0 and eql(s.text("flow"), old)) s else continue;
                const token = try r.endpoint(key, flow, "tokenUrl");
                if (token.len == 0) continue;
                if (eql(new, "clientCredentials")) {
                    l.machine_url = token;
                    continue;
                }
                // Two servers would not know each other's tokens.
                if (l.token_url.len > 0 and !eql(l.token_url, token)) continue;
                if (eql(new, "authorizationCode")) {
                    l.authorize_url = try r.endpoint(key, flow, "authorizationUrl");
                    if (l.authorize_url.len == 0) continue;
                } else {
                    l.device_url = try r.endpoint(key, flow, "deviceAuthorizationUrl");
                    if (l.device_url.len == 0) continue;
                }
                l.token_url = token;
                if (try r.child(flow, "scopes")) |scopes| offers_offline = offers_offline or
                    scopes.has("offline_access");
            }
        }
        if (!l.hasUsers() and l.machine_url.len == 0) return;
        if (m.login) |first|
            return m.note(key, "no login: the program's is of {s}", .{first.scheme});
        if (offers_offline) l.scopes = &.{"offline_access"};
        m.login = l;
        if (l.hasUsers()) try m.group_names.reserve(r.arena, &.{ "login", "logout" });
    }

    /// The address that `n` has under `key`, or empty, with a note, if secrets cannot be sent
    /// there.
    fn endpoint(r: *Reader, scheme: []const u8, n: Node, key: []const u8) Error![]const u8 {
        const url = n.text(key);
        if (url.len == 0) return "";
        const is_safe = for (url) |c| {
            if (!std.ascii.isGraphical(c) or std.mem.findScalar(u8, "\\\"<>#@", c) != null) break false;
        } else safe: {
            const uri = std.Uri.parse(url) catch break :safe false;
            const host = uri.host orelse break :safe false;
            break :safe std.mem.startsWith(u8, url, "https://") and !host.isEmpty();
        };
        if (is_safe) return url;
        try r.m.note(scheme, "no login by its {s}, which is not an https address", .{key});
        return "";
    }

    /// Adds the scopes that `n`, an operation or the document, needs of the login.
    fn scopesOf(r: *Reader, n: Node) Error!void {
        if (r.m.login == null) return;
        const l = &r.m.login.?;
        const all = try r.child(n, "security") orelse {
            // Any of the schemes will do.
            r.login_is_used = true;
            return;
        };
        if (all.value.* != .array) return;
        for (all.value.array.items) |alternative| {
            if (alternative != .table) continue;
            const wanted = alternative.table.get(l.scheme) orelse continue;
            r.login_is_used = true;
            if (wanted != .array) continue;
            for (wanted.array.items) |scope| {
                if (scope != .string or !isScope(scope.string)) continue;
                for (l.scopes) |have| {
                    if (eql(have, scope.string)) break;
                } else l.scopes = try std.mem.concat(r.arena, []const u8, &.{
                    l.scopes, &.{scope.string},
                });
            }
        }
    }

    /// RFC 6749, appendix A.4.
    fn isScope(text: []const u8) bool {
        for (text) |c| if (!std.ascii.isGraphical(c) or c == '"' or c == '\\') return false;
        return text.len > 0;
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
        try r.m.leaveOut(where, fmt, args);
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
        var op: operation.Operation = .{ .name = "", .method = method, .path = path };
        const description = try prose.clean(arena, node.text("description"));
        const summary = try prose.clean(arena, node.text("summary"));
        op.summary = try prose.summary(arena, if (summary.len > 0) summary else description);
        if (op.summary.len == 0) op.summary = try prose.clean(arena, where);
        op.description = if (description.len == 0) op.summary else description;
        if (node.flag("deprecated") orelse false) op.deprecated = "the API means to remove it";
        const id = node.text("operationId");
        const group = try r.groupOf(path, node, summaries);
        op.name = try operationName(arena, group, id, method, path);
        op.name = try group.names.pick(arena, &.{
            op.name,
            try names.kebab(arena, if (id.len > 0) id else where),
        }, "-", where);
        if (!try m.offer(.{
            .group = group.name,
            .name = op.name,
            .id = id,
            .tags = try r.texts(node, "tags"),
            .method = method,
            .path = path,
            .summary = op.summary,
            .deprecated = op.deprecated != null,
        })) return;

        if (method == .TRACE) return r.unsupported(where, "TRACE", .{});
        if (!std.mem.startsWith(u8, path, "/")) return r.unsupported(where, "its path", .{});
        for (path) |c| {
            if (!std.ascii.isPrint(c)) return r.unsupported(where, "its path", .{});
            if (std.mem.findScalar(u8, " \"<>\\^`|#", c) != null)
                return r.unsupported(where, "a '{c}' in its path", .{c});
        }

        op.server = try r.server(node) orelse try r.server(item_node);
        op.security = try r.security(node);
        const hint = try names.pascal(arena, if (id.len > 0) id else where);
        var params: std.ArrayList(Param) = .empty;
        var body: std.ArrayList(Node) = .empty;
        try r.parameters(where, hint, &params, &body, item_node, node);
        try r.pathParams(where, path, &params);
        if (r.swagger != null) {
            try r.swaggerBody(where, hint, &op, &params, body.items, node);
        } else try r.requestBody(where, hint, &op, &params, node);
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

        try group.operations.append(arena, op);
        try r.scopesOf(if (op.security == null) r.root.? else node);
    }

    fn groupOf(
        r: *Reader,
        path: []const u8,
        node: Node,
        summaries: *const std.StringHashMapUnmanaged([]const u8),
    ) Error!*model.Group {
        const arena = r.arena;
        const own = try r.texts(node, "tags");
        var tag: []const u8 = if (own.len > 0) own[0] else "";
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

    /// The texts of the list under `key`.
    fn texts(r: *Reader, n: Node, key: []const u8) Error![]const []const u8 {
        const list = (n.table() orelse return &.{}).get(key) orelse return &.{};
        if (list != .array) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (list.array.items) |one| if (one == .string) try out.append(r.arena, one.string);
        return out.items;
    }

    /// Adds the operation's parameters, those of its path that it does not replace among them;
    /// to `body` those of Swagger that are, or are in, the request's body.
    fn parameters(
        r: *Reader,
        where: []const u8,
        hint: []const u8,
        out: *std.ArrayList(Param),
        body: *std.ArrayList(Node),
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
                if (r.swagger != null and (eql(parts[0], "body") or eql(parts[0], "formData"))) {
                    try body.append(r.arena, p);
                } else try r.parameter(where, hint, out, p);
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
        const schema = if (r.swagger != null) node else try r.child(node, "schema");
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

        const style = r.styleOf(node);
        switch (in) {
            .path => {
                if (r.swagger == null and node.has("style") and !eql(node.text("style"), "simple"))
                    return r.unsupported(where, "a path in the style \"{s}\"", .{
                        try prose.clean(r.arena, node.text("style")),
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
                if (p.many != .one) p.many = if (style == .repeat) .comma else style;
                if (p.kind == .any) p.kind = .string;
                if (p.kind == .json or p.kind == .pair)
                    return r.dropped(where, name, required, "an object in a header");
                return out.append(r.arena, p);
            },
            .query, .body => {},
        }
        const deep = style == .index;
        if (try r.recordIn(schema.?)) |object| {
            if (!deep and style != .repeat)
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
        if (p.many != .one) p.many = style;
        try out.append(r.arena, p);
    }

    /// How several values are written, of a parameter or of a field of a form.
    fn styleOf(r: *const Reader, node: Node) @FieldType(Param, "many") {
        if (r.swagger != null) {
            const format = node.text("collectionFormat");
            const Format = enum { csv, ssv, tsv, pipes, multi };
            return switch (std.meta.stringToEnum(Format, format) orelse .csv) {
                .csv => .comma,
                .ssv => .space,
                .tsv => .tab,
                .pipes => .pipe,
                .multi => .repeat,
            };
        }
        const style = node.text("style");
        if (eql(style, "deepObject")) return .index;
        if (node.flag("explode") orelse (style.len == 0 or eql(style, "form"))) return .repeat;
        if (eql(style, "spaceDelimited")) return .space;
        return if (eql(style, "pipeDelimited")) .pipe else .comma;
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
        const chosen = best(table.keys());
        op.body = try r.bodyAs(where, chosen);
        op.body.?.required = body.flag("required") orelse false;
        const media = try r.child(content, chosen) orelse return;
        const schema = try r.child(media, "schema") orelse return;
        const before = params.items.len;
        try r.bodySchema(hint, op, params, schema, chosen);
        const encoding = try r.child(media, "encoding") orelse return;
        if (op.body.?.kind == .form) for (params.items[before..]) |*p| {
            const outer = if (p.within.len > 0) p.within[0] else p.name;
            const how = try r.child(encoding, outer) orelse continue;
            const style = r.styleOf(how);
            if (p.many != .one and (p.within.len == 0 or style == .index)) p.many = style;
        };
    }

    /// The media type to send of several, the first of those that are as good.
    fn best(types: []const []const u8) []const u8 {
        var chosen = types[0];
        for (types[1..]) |other| {
            // The enum has them in the order of what is best sent from a command line.
            if (@backingInt(bodyKind(other)) < @backingInt(bodyKind(chosen))) chosen = other;
        }
        return chosen;
    }

    fn bodyAs(r: *Reader, where: []const u8, media_type: []const u8) OperationError!operation.Body {
        if (!isMediaType(media_type)) return r.unsupported(where, "its body's type", .{});
        const kind = bodyKind(media_type);
        return .{
            .kind = kind,
            .type = if (std.mem.findScalar(u8, media_type, '*') == null)
                media_type
            else if (kind == .json) "application/json" else "application/octet-stream",
            .fields = false,
        };
    }

    /// Adds a parameter for each field of a body that `schema` describes.
    fn bodySchema(
        r: *Reader,
        hint: []const u8,
        op: *operation.Operation,
        params: *std.ArrayList(Param),
        schema: Node,
        media_type: []const u8,
    ) OperationError!void {
        const body = &op.body.?;
        // Of any type at all: an object is sent as JSON.
        const is_any = body.kind == .raw and eql(media_type, "*/*");
        if (body.kind == .raw and !is_any) return;
        const type_name = try std.mem.concat(r.arena, u8, &.{ hint, "-request" });
        const t = try r.typeOf(schema, type_name, 0);
        if (is_any) {
            if (r.m.resolved(t) != .def) return;
            body.kind = .json;
            body.type = "application/json";
        }
        const before = params.items.len;
        body.fields = try r.m.bodyParams(params, t);
        for (params.items[before..]) |*p| {
            // A file in an object would be text in JSON.
            if (p.kind == .file and (body.kind != .multipart or p.within.len > 0))
                p.kind = .string;
        }
    }

    /// The body that the parameters `nodes` of a Swagger operation make.
    fn swaggerBody(
        r: *Reader,
        where: []const u8,
        hint: []const u8,
        op: *operation.Operation,
        params: *std.ArrayList(Param),
        nodes: []const Node,
        node: Node,
    ) OperationError!void {
        if (nodes.len == 0) return;
        const types = if (node.has("consumes"))
            try r.texts(node, "consumes")
        else
            try r.texts(r.swagger.?, "consumes");
        if (eql(nodes[0].text("in"), "body")) {
            const schema = try r.child(nodes[0], "schema");
            const chosen = if (types.len > 0) best(types) else "application/json";
            op.body = try r.bodyAs(where, chosen);
            op.body.?.required = nodes[0].flag("required") orelse false;
            return r.bodySchema(hint, op, params, schema orelse return, chosen);
        }
        op.body = .{ .kind = .form, .type = "application/x-www-form-urlencoded" };
        for (types) |one| {
            if (bodyKind(one) == .form) break;
        } else if (types.len > 0) op.body.?.kind = .multipart;
        for (nodes) |p| if (eql(p.text("type"), "file")) {
            op.body.?.kind = .multipart;
        };
        if (op.body.?.kind == .multipart) op.body.?.type = "multipart/form-data";
        for (nodes) |one| {
            if (!eql(one.text("in"), "formData")) continue;
            const name = one.text("name");
            const type_name = try std.mem.concat(r.arena, u8, &.{ hint, "-", name });
            var p = r.m.param(name, try r.typeOf(one, type_name, 0));
            p.in = .body;
            p.required = one.flag("required") orelse false;
            p.help = try r.helpFor(one, one);
            if (p.kind == .any) p.kind = .string;
            if (p.many != .one) p.many = r.styleOf(one);
            if (p.required) op.body.?.required = true;
            try params.append(r.arena, p);
        }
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
        var first: ?[]const u8 = null;
        for (table.keys()) |key| {
            if (key.len != 3 or key[0] != '2') continue;
            if (first == null or std.mem.lessThan(u8, key, first.?)) first = key;
        }
        const response = try r.child(all, first orelse "default") orelse return null;
        const content = if (r.swagger == null)
            try r.child(response, "content") orelse return null
        else
            null;
        const types = if (content) |c|
            (c.table() orelse return null).keys()
        else if (!response.has("schema"))
            return null
        else if (node.has("produces"))
            try r.texts(node, "produces")
        else
            try r.texts(r.swagger.?, "produces");
        var json: ?[]const u8 = null;
        for (types) |key| {
            if (std.ascii.startsWithIgnoreCase(key, "text/event-stream")) {
                op.events = true;
            } else if (json == null and bodyKind(key) == .json) json = key;
        }
        const chosen = json orelse if (content == null and types.len == 0) "application/json" else {
            if (!op.events and types.len > 0 and isMediaType(types[0])) op.accept = types[0];
            return null;
        };
        if (isMediaType(chosen) and !eql(chosen, "application/json") and !op.events and
            std.mem.findScalar(u8, chosen, '*') == null) op.accept = chosen;
        if (try r.child(response, "headers")) |headers| if (headers.table()) |h| {
            for (h.keys()) |key| if (std.ascii.eqlIgnoreCase(key, "link")) {
                op.page = .link;
            };
        };
        const media = if (content) |c| try r.child(c, chosen) orelse return null else response;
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
        // Swagger's.
        if (eql(kind, "file")) return .file;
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
        for ([_][]const u8{ "nullable", "x-nullable" }) |key|
            if (schema.flag(key) orelse false) return true;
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

test "Swagger 2.0" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const text = try written(state.allocator(),
        \\swagger: 2.0
        \\host: api.example.com
        \\basePath: /v2
        \\schemes: [ http, https ]
        \\consumes: [ application/json ]
        \\produces: [ application/json ]
        \\securityDefinitions:
        \\  user: { type: basic }
        \\  key: { type: apiKey, in: query, name: k }
        \\  o: { type: oauth2, flow: implicit, authorizationUrl: "https://a.b/c", scopes: {} }
        \\parameters:
        \\  ids: { in: query, name: ids, type: array, items: {type: integer}, collectionFormat: tsv }
        \\  pet: { in: body, name: pet, required: true, schema: { $ref: "#/definitions/Pet" } }
        \\responses:
        \\  pets: { description: x, schema: { type: array, items: { $ref: "#/definitions/Pet" } } }
        \\paths:
        \\  /pets:
        \\    parameters: [ { $ref: "#/parameters/ids" } ]
        \\    get:
        \\      operationId: listPets
        \\      tags: [ pets ]
        \\      schemes: [ http ]
        \\      parameters:
        \\        - { in: query, name: tag, type: array, items: {type: string}, collectionFormat: multi }
        \\        - { in: header, name: X-A, type: string, enum: [ a, b ], default: a }
        \\      responses: { 200: { $ref: "#/responses/pets" } }
        \\    post:
        \\      operationId: addPet
        \\      tags: [ pets ]
        \\      parameters: [ { $ref: "#/parameters/pet" } ]
        \\      responses: { 201: { description: x } }
        \\  /photo:
        \\    put:
        \\      operationId: putPhoto
        \\      tags: [ pets ]
        \\      consumes: [ multipart/form-data ]
        \\      produces: [ image/png ]
        \\      parameters:
        \\        - { in: formData, name: photo, type: file, required: true }
        \\        - { in: formData, name: tags, type: array, items: { type: string } }
        \\      responses: { 200: { description: x, schema: { type: file } } }
        \\definitions:
        \\  Pet: { properties: { name: { type: string, x-nullable: true } }, required: [ name ] }
        \\
    , "");
    for ([_][]const u8{
        ".server = \"https://api.example.com/v2\",",
        ".server = \"http://api.example.com/v2\",",
        ".{ .name = \"user\", .kind = .basic, .env = \"APP_USER\" }",
        ".{ .name = \"o\", .env = \"APP_TOKEN\" }",
        ".{ .flag = \"ids\", .name = \"ids\", .kind = .int, .many = .tab }",
        ".{ .flag = \"tag\", .name = \"tag\", .many = .repeat }",
        ".name = \"X-A\", .choices = &.{ \"a\", \"b\" }, .help = \"(default: a)\" }",
        ".{ .flag = \"name\", .in = .body, .name = \"name\", .required = true }",
        ".columns = &.{\"name\"}",
        ".accept = \"image/png\"",
        ".type = \"multipart/form-data\"",
        ".{ .flag = \"photo\", .in = .body, .name = \"photo\", .kind = .file, .required = true }",
        ".{ .flag = \"tags\", .in = .body, .name = \"tags\", .many = .comma }",
    }) |part| try expectIn(text[0], part);
    try expectIn(text[1], "name: ?[]const u8");
}

test "logins, and addresses that no secret is sent to" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const paths =
        \\paths:
        \\  /a: { get: { operationId: a, tags: [ x ], security: [ { o: [ s2, "b\"d", s2 ] } ] } }
        \\  /b: { get: { operationId: b, tags: [ x ] } }
        \\
    ;
    const three = "openapi: 3.2.0\nsecurity: [ { o: [ s1 ] } ]\n" ++ paths ++
        "components:\n  securitySchemes:\n    o:\n      type: oauth2\n      flows:\n";
    const all = try written(arena, three ++
        \\        password: { tokenUrl: "https://a.b/p", scopes: {} }
        \\        clientCredentials: { tokenUrl: "https://a.b/m", scopes: {} }
        \\        authorizationCode:
        \\          authorizationUrl: https://a.b/a?x=1
        \\          tokenUrl: https://a.b/t
        \\          scopes: { s1: "", s2: "", s3: "", offline_access: "" }
        \\        deviceAuthorization:
        \\          deviceAuthorizationUrl: https://a.b/d
        \\          tokenUrl: https://a.b/t
    , "");
    try expectIn(all[0],
        \\    .scheme = "o",
        \\    .authorize_url = "https://a.b/a?x=1",
        \\    .token_url = "https://a.b/t",
        \\    .device_url = "https://a.b/d",
        \\    .machine_url = "https://a.b/m",
        \\    .scopes = &.{ "offline_access", "s2", "s1" },
        \\}, @import("../client.zig"));
    );
    try expectIn(all[0], "configure, &login.source);");
    try expectIn(all[0], "\n    login.login,\n    login.logout,\n");

    const old = try written(arena, "swagger: '2.0'\nsecurity: [ { o: [] } ]\n" ++ paths ++
        "securityDefinitions:\n" ++
        "  o: { type: oauth2, flow: application, tokenUrl: 'https://a.b/m' }\n", "");
    try expectIn(old[0], "    .machine_url = \"https://a.b/m\",\n");
    try testing.expectEqual(null, std.mem.find(u8, old[0], "login.login"));

    for ([_][]const u8{
        "http://a.b/t",  "https://u:p@a.b/t", "https:///t",     "https://a.b/\\\"t", "/t",
        "https://a b/t", "HTTPS:a.b",         "https://a.b/#t", "",
    }) |url| {
        const none = try written(arena, try std.fmt.allocPrint(
            arena,
            "{s}        authorizationCode:\n" ++
                "          {{ authorizationUrl: 'https://a.b/a', tokenUrl: '{s}' }}\n",
            .{ three, url },
        ), "");
        try testing.expectEqual(null, std.mem.find(u8, none[0], "login"));
        try expectIn(none[0], "configure, null);");
    }
    // Nothing that is written needs it.
    const unused = try written(arena, "openapi: 3.1.0\n" ++
        \\paths: { /a: { get: { operationId: a, security: [] } } }
        \\components: { securitySchemes: { o: { type: openIdConnect,
        \\  openIdConnectUrl: "https://a.b/.well-known/openid-configuration" } } }
    , "");
    try testing.expectEqual(null, std.mem.find(u8, unused[0], "login"));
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
        "", "[]", "a: 1", "openapi: 4.0.0", "openapi: 3.1.0\npaths: []",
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
