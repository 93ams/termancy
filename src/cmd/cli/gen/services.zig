//! Fills a `Model` from the services of `.proto` files (`proto.zig`): a group for each, and a
//! command for each of its methods, called as Connect does, as its `google.api.http` rule
//! says, or as gRPC does. Bodies and answers are protobuf's JSON:
//! https://protobuf.dev/programming-guides/json/

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const operation = @import("api/operation.zig");
const names = @import("names.zig");
const prose = @import("text.zig");
const proto = @import("proto.zig");
const emit = @import("emit.zig");
const Builder = @import("schema.zig").Builder;
const Model = model.Model;
const Type = model.Type;
const Param = operation.Param;

pub const Protocol = enum { connect, http, grpc };

pub const Error = Allocator.Error || error{
    /// `Files.problem` says why.
    InvalidApi,
    Canceled,
};

/// The files that others import, by their path from one of the roots.
pub const Files = struct {
    context: *anyopaque,
    /// A file's text, or null when no root has it.
    load: *const fn (context: *anyopaque, path: []const u8) Error!?[]const u8,
    problem: []const u8 = "",
};

/// Fills `m` from the services of the files `paths`; with `protocol` null, by the rules that
/// the methods have, if any has one. Returns the protocol.
pub fn read(
    m: *Model,
    files: *Files,
    paths: []const []const u8,
    protocol: ?Protocol,
) Error!Protocol {
    var r: Reader = .{ .m = m, .arena = m.arena, .files = files };
    r.built = .{ .r = &r };
    var list: std.ArrayList(*const proto.File) = .empty;
    for (paths) |path| {
        const file = try r.load(path) orelse {
            files.problem = try std.fmt.allocPrint(m.arena, "{s}: cannot be read", .{path});
            return error.InvalidApi;
        };
        try list.append(m.arena, file);
    }
    const chosen = protocol orelse for (list.items) |file| {
        if (try hasRule(m.arena, file)) break Protocol.http;
    } else .connect;
    try m.defaultScheme();
    for (list.items) |file| for (file.services) |*service| try r.service(file, service, chosen);
    if (chosen == .grpc) m.schema = r.built.schema();
    try m.breakRings();
    return chosen;
}

fn hasRule(arena: Allocator, file: *const proto.File) Allocator.Error!bool {
    for (file.services) |s| for (s.methods) |method| {
        if (try ruleOf(arena, &method) != null) return true;
    };
    return false;
}

const Symbol = union(enum) {
    message: *const proto.Message,
    @"enum": *const proto.Enum,
};

/// A message or an enum, and the file it is in.
const Found = struct { symbol: Symbol, file: *const proto.File };

pub const Reader = struct {
    m: *Model,
    arena: Allocator,
    files: *Files,
    loaded: std.StringHashMapUnmanaged(?*const proto.File) = .empty,
    /// Those that no root has.
    missing: std.ArrayList([]const u8) = .empty,
    symbols: std.StringHashMapUnmanaged(Found) = .empty,
    defs: std.StringHashMapUnmanaged(u32) = .empty,
    /// What the messages are in binary, for gRPC.
    built: Builder = undefined,

    // -- Files -------------------------------------------------------------------------------

    /// Parses the file at `path`, and all that it imports.
    fn load(r: *Reader, start: []const u8) Error!?*const proto.File {
        var queue: std.ArrayList([]const u8) = .empty;
        try queue.append(r.arena, start);
        while (queue.pop()) |path| {
            const entry = try r.loaded.getOrPut(r.arena, path);
            if (entry.found_existing) continue;
            entry.value_ptr.* = null;
            const text = try r.files.load(r.files.context, path) orelse {
                if (!isBuiltIn(path)) try r.missing.append(r.arena, path);
                continue;
            };
            var d: proto.Diagnostic = .{};
            const file = try r.arena.create(proto.File);
            file.* = proto.parse(r.arena, text, &d) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SyntaxError => {
                    r.files.problem = try std.fmt.allocPrint(r.arena, "{s}:{f}", .{ path, d });
                    return error.InvalidApi;
                },
            };
            entry.value_ptr.* = file;
            try r.addSymbols(file, file.messages, file.enums);
            try queue.appendSlice(r.arena, file.imports);
        }
        return r.loaded.get(start).?;
    }

    /// Whether `path` is one whose types are known here, or that only has options.
    fn isBuiltIn(path: []const u8) bool {
        return std.mem.startsWith(u8, path, "google/protobuf/") or
            std.mem.startsWith(u8, path, "google/api/");
    }

    fn addSymbols(
        r: *Reader,
        file: *const proto.File,
        messages: []const proto.Message,
        enums: []const proto.Enum,
    ) Allocator.Error!void {
        for (enums) |*e| try r.addSymbol(e.full_name, .{
            .file = file,
            .symbol = .{ .@"enum" = e },
        });
        for (messages) |*message| {
            try r.addSymbol(message.full_name, .{
                .file = file,
                .symbol = .{ .message = message },
            });
            try r.addSymbols(file, message.messages, message.enums);
        }
    }

    /// The first of two with a name stays.
    fn addSymbol(r: *Reader, name: []const u8, found: Found) Allocator.Error!void {
        const entry = try r.symbols.getOrPut(r.arena, name);
        if (!entry.found_existing) entry.value_ptr.* = found;
    }

    /// The full name of what `name` is within `scope`: the innermost that has it.
    pub fn fullName(r: *Reader, scope: []const u8, name: []const u8) Allocator.Error![]const u8 {
        if (name[0] == '.') return name[1..];
        var outer = scope;
        while (outer.len > 0) {
            const full = try std.mem.concat(r.arena, u8, &.{ outer, ".", name });
            if (r.symbols.contains(full) or known.has(full)) return full;
            outer = outer[0 .. std.mem.findScalarLast(u8, outer, '.') orelse 0];
        }
        return name;
    }

    // -- Services ----------------------------------------------------------------------------

    fn service(
        r: *Reader,
        file: *const proto.File,
        s: *const proto.Service,
        protocol: Protocol,
    ) Error!void {
        const m = r.m;
        const arena = r.arena;
        const suffix = "Service";
        const is_long = s.name.len > suffix.len and std.mem.endsWith(u8, s.name, suffix);
        const short = try names.kebab(
            arena,
            if (is_long) s.name[0 .. s.name.len - suffix.len] else s.name,
        );
        const doc = try prose.clean(arena, s.doc);
        if (m.description.len == 0) m.description = doc;
        const group = try m.group(s.full_name, &.{
            short,
            try names.kebab(arena, try std.mem.concat(arena, u8, &.{
                lastPart(file.package), "-", short,
            })),
            try names.kebab(arena, s.full_name),
        }, try prose.summary(arena, if (doc.len > 0)
            doc
        else
            try std.fmt.allocPrint(arena, "The methods of {s}", .{s.full_name})));
        // Before any of a method's additional rules gets one.
        const own_names = try arena.alloc([]const u8, s.methods.len);
        for (s.methods, own_names) |*method, *name| name.* = try group.names.pick(
            arena,
            &.{try names.kebab(arena, method.name)},
            "-",
            method.name,
        );
        for (s.methods, own_names) |*method, name| {
            var op: operation.Operation = .{ .name = name, .method = .POST, .path = "" };
            const said = try prose.clean(arena, method.doc);
            op.summary = try prose.summary(arena, said);
            if (op.summary.len == 0) op.summary = method.name;
            op.description = if (said.len > 0) said else method.name;
            if (proto.isTrue(method.options, "deprecated"))
                op.deprecated = "the API means to remove it";
            if (proto.option(method.options, "idempotency_level")) |level| if (level == .word) {
                if (eql(level.word, "NO_SIDE_EFFECTS")) op.effect = .none;
                if (eql(level.word, "IDEMPOTENT")) op.effect = .idempotent;
            };
            const where = try std.mem.concat(arena, u8, &.{ s.full_name, ".", method.name });
            const call: Call = .{ .service = s, .method = method, .where = where, .group = group };
            switch (protocol) {
                .connect, .grpc => {
                    op.path = try std.mem.concat(arena, u8, &.{
                        "/", s.full_name, "/", method.name,
                    });
                    if (protocol == .grpc) op.protocol = .grpc;
                    try r.direct(call, op);
                },
                .http => try r.transcoded(call, op),
            }
        }
    }

    const Call = struct {
        service: *const proto.Service,
        method: *const proto.Method,
        where: []const u8,
        group: *model.Group,
    };

    /// Whether to write `op`, at the path `shown`.
    fn offer(
        r: *Reader,
        call: Call,
        op: *const operation.Operation,
        shown: []const u8,
    ) Error!bool {
        const is_chosen = try r.m.offer(.{
            .group = call.group.name,
            .name = op.name,
            .id = call.where,
            .tags = try r.arena.dupe([]const u8, &.{ call.service.full_name, call.service.name }),
            .method = op.method,
            .path = shown,
            .summary = op.summary,
            .deprecated = op.deprecated != null,
        });
        if (is_chosen and call.method.is_client_streaming and op.protocol != .grpc) {
            try r.m.leaveOut(call.where, "it takes a stream of messages", .{});
            return false;
        }
        return is_chosen;
    }

    /// Writes the command that calls a method by its name, as Connect and gRPC do.
    fn direct(r: *Reader, call: Call, base: operation.Operation) Error!void {
        const m = r.m;
        var op = base;
        if (!try r.offer(call, &op, op.path)) return;
        const method = call.method;
        const input = try r.typeNamed(call.where, call.service.full_name, method.input);
        const output = try r.typeNamed(call.where, call.service.full_name, method.output);
        var params: std.ArrayList(Param) = .empty;
        const is_grpc = op.protocol == .grpc;
        if (is_grpc) {
            const scope = call.service.full_name;
            const from = try r.built.add(scope, method.input);
            const to = try r.built.add(scope, method.output);
            if (from == null or to == null)
                return m.leaveOut(call.where, "no file has its messages", .{});
            op.grpc = .{
                .input = from.?,
                .output = to.?,
                .client_streaming = method.is_client_streaming,
                .server_streaming = method.is_server_streaming,
            };
            op.server = try r.hostOf(call.service);
        } else op.protocol = if (method.is_server_streaming) .connect_stream else .connect;
        op.body = .{ .required = !method.is_client_streaming, .fields = false };
        // Of a stream of messages, no flag could say of which.
        if (!method.is_client_streaming) op.body.?.fields = try m.bodyParams(&params, input);
        try m.nameParams(params.items);
        op.params = params.items;
        if (!method.is_client_streaming and !method.is_server_streaming) {
            try m.answer(&op, output, false);
            try m.tokenPage(&op, output);
        }
        try call.group.operations.append(r.arena, op);
    }

    /// `shop` of `acme.shop.v1`.
    fn lastPart(package: []const u8) []const u8 {
        var parts = std.mem.splitBackwardsScalar(u8, package, '.');
        while (parts.next()) |part| {
            const is_version = part.len > 1 and part[0] == 'v' and std.ascii.isDigit(part[1]);
            if (!is_version) return part;
        }
        return package;
    }

    /// Where Google's services say they are.
    fn hostOf(r: *Reader, s: *const proto.Service) Allocator.Error!?[]const u8 {
        const host = proto.option(s.options, "(google.api.default_host)") orelse return null;
        if (host != .string or host.string.len == 0) return null;
        for (host.string) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and
            c != ':') return null;
        return try std.mem.concat(r.arena, u8, &.{ "https://", host.string });
    }

    // -- google.api.http ---------------------------------------------------------------------

    /// A way to call a method. https://google.aip.dev/127, and google/api/http.proto
    const Route = struct {
        method: std.http.Method,
        /// As the rule has it.
        template: []const u8,
        /// `/v1/{+name}` of `/v1/{name=shelves/*}`.
        path: []const u8,
        vars: []Var,
        /// A field, `*`, or nothing.
        body: []const u8,
        /// The field of the answer that is sent alone, or nothing.
        answer: []const u8,

        const Var = struct { name: []const u8, patterns: std.ArrayList([]const u8) = .empty };

        fn has(route: *const Route, name: []const u8) bool {
            for (route.vars) |v| if (eql(v.name, name)) return true;
            return false;
        }
    };

    /// A command for each way that the method's rule has to call it, but one for those that
    /// differ only in what a variable of the path may be.
    fn transcoded(r: *Reader, call: Call, base: operation.Operation) Error!void {
        const arena = r.arena;
        const rule = try ruleOf(arena, call.method) orelse {
            if (try r.offer(call, &base, ""))
                try r.m.leaveOut(call.where, "it has no google.api.http rule", .{});
            return;
        };
        var rules: std.ArrayList([]const proto.Option) = .empty;
        try rules.append(arena, rule);
        for (rule) |o| if (eql(o.name, "additional_bindings")) {
            const list = if (o.value == .list) o.value.list else &.{o.value};
            for (list) |one| if (one == .message) try rules.append(arena, one.message);
        };
        var routes: std.ArrayList(Route) = .empty;
        next: for (rules.items) |each| {
            var why: []const u8 = "";
            const route = try r.routeOf(each, &why) orelse {
                var op = base;
                if (routes.items.len > 0) op.name = try r.routeName(call, base.name, null, 0);
                if (try r.offer(call, &op, "")) try r.m.leaveOut(call.where, "{s}", .{why});
                continue;
            };
            for (routes.items) |*same| {
                if (same.method != route.method or !eql(same.path, route.path) or
                    !eql(same.body, route.body) or !eql(same.answer, route.answer)) continue;
                for (same.vars, route.vars) |*to, from|
                    try to.patterns.appendSlice(arena, from.patterns.items);
                continue :next;
            }
            try routes.append(arena, route);
        }
        for (routes.items, 0..) |*route, i| {
            var op = base;
            op.method = route.method;
            op.path = route.path;
            if (i > 0) {
                op.name = try r.routeName(call, base.name, routes.items, i);
                op.summary = try std.fmt.allocPrint(arena, "{s} ({t} {s})", .{
                    base.summary, route.method, route.template,
                });
            }
            if (try r.offer(call, &op, route.template)) try r.routed(call, op, route);
        }
    }

    /// What tells `routes[index]` from the first: `get-by-user-id`, `update-patch`.
    fn routeName(
        r: *Reader,
        call: Call,
        base: []const u8,
        routes: ?[]const Route,
        index: usize,
    ) Error![]const u8 {
        const arena = r.arena;
        var candidates: std.ArrayList([]const u8) = .empty;
        if (routes) |all| {
            const first = &all[0];
            const route = &all[index];
            var added: std.ArrayList(u8) = .empty;
            for (route.vars) |v| if (!first.has(v.name)) try added.print(arena, "-{s}", .{v.name});
            var segments: std.ArrayList(u8) = .empty;
            var parts = std.mem.tokenizeAny(u8, route.path, "/:");
            next: while (parts.next()) |part| {
                if (std.mem.findScalar(u8, part, '{') != null) continue;
                var others = std.mem.tokenizeAny(u8, first.path, "/:");
                while (others.next()) |other| if (eql(part, other)) continue :next;
                try segments.print(arena, "-{s}", .{part});
            }
            var missing: std.ArrayList(u8) = .empty;
            for (first.vars) |v| if (!route.has(v.name))
                try missing.print(arena, "-{s}", .{v.name});
            const ways = [_][2][]const u8{
                .{ "-by", added.items },
                .{ "", segments.items },
                .{ "-", if (route.method != first.method) @tagName(route.method) else "" },
                .{ "-without", missing.items },
            };
            for (ways) |way| if (way[1].len > 0) try candidates.append(arena, try names.kebab(
                arena,
                try std.mem.concat(arena, u8, &.{ base, way[0], way[1] }),
            ));
        }
        for (2..10) |n| try candidates.append(
            arena,
            try std.fmt.allocPrint(arena, "{s}-{d}", .{ base, n }),
        );
        return call.group.names.pick(arena, candidates.items, "-", call.where);
    }

    /// Writes the command that calls a method as `route` says.
    fn routed(r: *Reader, call: Call, base: operation.Operation, route: *const Route) Error!void {
        const m = r.m;
        const arena = r.arena;
        const scope = call.service.full_name;
        const input = try r.typeNamed(call.where, scope, call.method.input);
        const output = try r.typeNamed(call.where, scope, call.method.output);
        const message = r.messageNamed(try r.fullName(scope, call.method.input));
        var op = base;
        var params: std.ArrayList(Param) = .empty;
        for (route.vars) |v| {
            const f = try r.fieldAt(message, v.name);
            var help: []const u8 = if (f) |found| try helpOf(arena, found) else "";
            // The first few tell the form.
            const patterns = v.patterns.items[0..@min(v.patterns.items.len, 5)];
            if (patterns.len > 0) help = try std.fmt.allocPrint(arena, "{s}{s}({s}{s})", .{
                help,
                if (help.len > 0) " " else "",
                try std.mem.join(arena, ", ", patterns),
                if (patterns.len < v.patterns.items.len) ", ..." else "",
            });
            try params.append(arena, .{
                .flag = "",
                .in = .path,
                .name = v.name,
                .kind = if (f) |found| pathKind(found) else .string,
                .help = help,
                .required = true,
            });
        }
        const is_all = eql(route.body, "*");
        if (route.body.len > 0) {
            const body_name = try proto.jsonName(arena, route.body);
            const t = if (is_all) input else m.fieldType(input, body_name) orelse
                return m.leaveOut(call.where, "its body is a field that is not there", .{});
            var all: std.ArrayList(Param) = .empty;
            op.body = .{ .required = true, .fields = try m.bodyParams(&all, t) };
            // What is in the path is not asked for twice.
            next: for (all.items) |p| {
                const outer: []const []const u8 = if (is_all) &.{} else &.{body_name};
                const path = try std.mem.concat(arena, []const u8, &.{
                    outer, p.within, &.{p.name},
                });
                const whole = try std.mem.join(arena, ".", path);
                for (route.vars) |v| if (eql(try proto.jsonName(arena, v.name), whole))
                    continue :next;
                try params.append(arena, p);
            }
        }
        if (!is_all) if (message) |found| {
            const taken = try arena.alloc([]const u8, route.vars.len + 1);
            for (route.vars, taken[1..]) |v, *name| name.* = v.name;
            taken[0] = route.body;
            var stack: std.ArrayList(*const proto.Message) = .empty;
            try r.query(&params, &stack, found, "", taken);
        };
        try m.nameParams(params.items);
        op.params = params.items;
        op.server = try r.hostOf(call.service);
        const part = try proto.jsonName(arena, route.answer);
        const answered = m.fieldType(output, part) orelse output;
        if (call.method.is_server_streaming) {
            op.protocol = .http_stream;
        } else {
            try m.answer(&op, answered, false);
            try m.tokenPage(&op, answered);
        }
        try call.group.operations.append(arena, op);
    }

    /// What `rule` says, without its additional ones; or null, and `why`.
    fn routeOf(r: *Reader, rule: []const proto.Option, why: *[]const u8) Error!?Route {
        const verbs = [_]struct { []const u8, std.http.Method }{
            .{ "get", .GET },       .{ "put", .PUT },     .{ "post", .POST },
            .{ "delete", .DELETE }, .{ "patch", .PATCH },
        };
        const method, const template = for (verbs) |verb| {
            const path = textOf(rule, verb[0]);
            if (path.len > 0) break .{ verb[1], path };
        } else {
            why.* = "its google.api.http rule has another verb";
            return null;
        };
        var vars: std.ArrayList(Route.Var) = .empty;
        const path = try r.pathOf(template, &vars) orelse {
            why.* = "its path is not one of google.api.http's";
            return null;
        };
        return .{
            .method = method,
            .template = template,
            .path = path,
            .vars = vars.items,
            .body = textOf(rule, "body"),
            .answer = textOf(rule, "response_body"),
        };
    }

    /// `/v1/{+name}` of `/v1/{name=shelves/*}`, and its variables.
    fn pathOf(
        r: *Reader,
        template: []const u8,
        vars: *std.ArrayList(Route.Var),
    ) Error!?[]const u8 {
        if (template[0] != '/') return null;
        for (template) |c| if (!std.ascii.isPrint(c) or
            std.mem.findScalar(u8, " \"<>\\^`|?#", c) != null) return null;
        var out: std.ArrayList(u8) = .empty;
        var pieces = std.mem.splitScalar(u8, template, '{');
        const first = pieces.first();
        // `*` outside of a variable stands for anything, and nothing says for what.
        if (std.mem.findAny(u8, first, "}*") != null) return null;
        try out.appendSlice(r.arena, first);
        while (pieces.next()) |piece| {
            const end = std.mem.findScalar(u8, piece, '}') orelse return null;
            if (std.mem.findAny(u8, piece[end + 1 ..], "}*") != null) return null;
            const eq = std.mem.findScalar(u8, piece[0..end], '=') orelse end;
            const name = piece[0..eq];
            const pattern = if (eq < end) piece[eq + 1 .. end] else "*";
            if (name.len == 0) return null;
            const is_whole = eql(pattern, "*");
            try out.print(r.arena, "{{{s}{s}}}{s}", .{
                if (is_whole) "" else "+", name, piece[end + 1 ..],
            });
            var v: Route.Var = .{ .name = name };
            if (!is_whole and !eql(pattern, "**")) try v.patterns.append(r.arena, pattern);
            try vars.append(r.arena, v);
        }
        return out.items;
    }

    fn pathKind(f: *const proto.Field) operation.Kind {
        return if (f.type == .scalar) switch (f.type.scalar) {
            .string, .bytes => .string,
            .bool => .bool,
            .double, .float => .number,
            else => .int,
        } else .string;
    }

    /// The field that `path` (`book.name`) names in `message`.
    fn fieldAt(r: *Reader, message: ?Found, path: []const u8) Error!?*const proto.Field {
        var at = message;
        var parts = std.mem.splitScalar(u8, path, '.');
        while (parts.next()) |part| {
            const found = (at orelse return null).symbol.message;
            const f = for (found.fields) |*f| {
                if (eql(f.name, part)) break f;
            } else return null;
            if (parts.peek() == null) return f;
            if (f.type != .named) return null;
            at = r.messageNamed(try r.fullName(found.full_name, f.type.named));
        }
        return null;
    }

    /// The fields of `found` that go into the query, those of the messages in it as
    /// `outer.inner`, but for the ones in `taken`.
    fn query(
        r: *Reader,
        out: *std.ArrayList(Param),
        stack: *std.ArrayList(*const proto.Message),
        found: Found,
        prefix: []const u8,
        taken: []const []const u8,
    ) Error!void {
        const message = found.symbol.message;
        if (stack.items.len > 3 or
            std.mem.findScalar(*const proto.Message, stack.items, message) != null)
            return;
        try stack.append(r.arena, message);
        defer _ = stack.pop();
        for (message.fields) |*f| {
            const name = try std.mem.concat(r.arena, u8, &.{ prefix, f.name });
            for (taken) |other| {
                if (eql(other, name)) break;
            } else {
                if (behaviour(f, "OUTPUT_ONLY")) continue;
                if (f.type == .named and f.map_key == null) {
                    const full = try r.fullName(message.full_name, f.type.named);
                    if (r.messageNamed(full)) |inner| {
                        if (!known.has(full)) {
                            const under = try std.mem.concat(r.arena, u8, &.{ name, "." });
                            // A list of messages has no form in a query.
                            if (f.label != .repeated)
                                try r.query(out, stack, inner, under, taken);
                            continue;
                        }
                    }
                }
                var p = r.m.param(name, try r.fieldType(message.full_name, f));
                if (p.kind == .json or p.kind == .any or p.kind == .pair) continue;
                p.help = try helpOf(r.arena, f);
                p.required = prefix.len == 0 and behaviour(f, "REQUIRED");
                p.deprecated = proto.isTrue(f.options, "deprecated");
                try out.append(r.arena, p);
            }
        }
    }

    // -- Types -------------------------------------------------------------------------------

    fn messageNamed(r: *Reader, full: []const u8) ?Found {
        const found = r.symbols.get(full) orelse return null;
        return if (found.symbol == .message) found else null;
    }

    fn typeNamed(
        r: *Reader,
        where: []const u8,
        scope: []const u8,
        name: []const u8,
    ) Error!Type {
        const full = try r.fullName(scope, name);
        if (known.get(full)) |t| return t;
        if (r.defs.get(full)) |index| return .{ .def = index };
        const found = r.symbols.get(full) orelse {
            const from = r.missing.items;
            try r.m.note(where, "the type {s} is in none of the files{s}{s}: it is any JSON", .{
                full,
                if (from.len > 0) "; --proto-path should have " else "",
                try std.mem.join(r.arena, ", ", from[0..@min(from.len, 5)]),
            });
            return .{ .any = .unsupported };
        };
        const package = found.file.package;
        const local = if (package.len > 0 and package.len < full.len)
            full[package.len + 1 ..]
        else
            full;
        const index = try r.m.define(local, full);
        try r.defs.put(r.arena, full, index);
        switch (found.symbol) {
            .@"enum" => |e| {
                const tags = try r.arena.alloc([]const u8, e.values.len);
                const numbers = try r.arena.alloc(i32, e.values.len);
                for (e.values, tags, numbers) |value, *tag, *number| {
                    tag.* = value.name;
                    number.* = value.number;
                }
                r.m.defs.items[index].shape = if (tags.len <= 500 and emit.areTags(tags))
                    .{ .choices = .{ .names = tags, .numbers = numbers } }
                else
                    .{ .alias = .string };
            },
            .message => |message| {
                var fields: std.ArrayList(model.Field) = .empty;
                next: for (message.fields) |*f| {
                    for (fields.items) |other| if (eql(other.name, f.json_name)) {
                        try r.m.note(full, "two of its fields are {s} in JSON", .{f.json_name});
                        continue :next;
                    };
                    const t = try r.fieldType(message.full_name, f);
                    const is_read_only = behaviour(f, "OUTPUT_ONLY");
                    try fields.append(r.arena, .{
                        .name = f.json_name,
                        .type = t,
                        .zero = r.isImplicit(found.file, f, t),
                        .required = !is_read_only and
                            (f.label == .required or behaviour(f, "REQUIRED")),
                        .nullable = true,
                        .read_only = is_read_only,
                        .deprecated = proto.isTrue(f.options, "deprecated"),
                        .help = try helpOf(r.arena, f),
                    });
                }
                r.m.defs.items[index].shape = .{ .record = fields.items };
            },
        }
        return .{ .def = index };
    }

    /// Whether a field that is not in the JSON is zero, not absent.
    fn isImplicit(r: *Reader, file: *const proto.File, f: *const proto.Field, t: Type) bool {
        if (f.label == .repeated) return true;
        if (f.label != .none or f.oneof != null) return false;
        switch (r.m.resolved(t)) {
            .string, .bytes, .bool, .int, .float => {},
            // An enum; a message is absent.
            .def => |index| if (r.m.defs.items[index].shape != .choices) return false,
            else => return false,
        }
        // Timestamps and the like are texts here, but messages.
        if (f.type == .named and r.m.resolved(t) != .def) return false;
        const presence = "features.field_presence";
        const said = proto.option(f.options, presence) orelse proto.option(file.options, presence);
        return switch (file.syntax) {
            .proto2 => false,
            .proto3 => true,
            .editions => said != null and said.? == .word and eql(said.?.word, "IMPLICIT"),
        };
    }

    fn fieldType(r: *Reader, scope: []const u8, f: *const proto.Field) Error!Type {
        const t: Type = switch (f.type) {
            .scalar => |scalar| scalarType(scalar),
            .named => |name| try r.typeNamed(scope, scope, name),
        };
        if (f.label != .repeated) return t;
        const item = try r.arena.create(Type);
        item.* = t;
        return if (f.map_key != null) .{ .map = item } else .{ .list = item };
    }
};

fn scalarType(scalar: proto.Scalar) Type {
    return switch (scalar) {
        .double => .{ .float = 64 },
        .float => .{ .float = 32 },
        .int32, .sint32, .sfixed32 => .{ .int = .{ .bits = 32 } },
        .uint32, .fixed32 => .{ .int = .{ .bits = 32, .signed = false } },
        .int64, .sint64, .sfixed64 => .{ .int = .{ .text = true } },
        .uint64, .fixed64 => .{ .int = .{ .signed = false, .text = true } },
        .bool => .bool,
        .string => .string,
        .bytes => .bytes,
    };
}

const any_json: Type = .{ .any = .open };

/// The messages that JSON has a form of its own for.
const known: std.StaticStringMap(Type) = .initComptime(.{
    .{ "google.protobuf.Timestamp", Type.string },
    .{ "google.protobuf.Duration", Type.string },
    .{ "google.protobuf.FieldMask", Type.string },
    .{ "google.protobuf.Empty", Type{ .map = &any_json } },
    .{ "google.protobuf.Any", Type{ .map = &any_json } },
    .{ "google.protobuf.Struct", Type{ .map = &any_json } },
    .{ "google.protobuf.Value", any_json },
    .{ "google.protobuf.ListValue", Type{ .list = &any_json } },
    .{ "google.protobuf.NullValue", any_json },
    .{ "google.protobuf.DoubleValue", scalarType(.double) },
    .{ "google.protobuf.FloatValue", scalarType(.float) },
    .{ "google.protobuf.Int64Value", scalarType(.int64) },
    .{ "google.protobuf.UInt64Value", scalarType(.uint64) },
    .{ "google.protobuf.Int32Value", scalarType(.int32) },
    .{ "google.protobuf.UInt32Value", scalarType(.uint32) },
    .{ "google.protobuf.BoolValue", scalarType(.bool) },
    .{ "google.protobuf.StringValue", scalarType(.string) },
    .{ "google.protobuf.BytesValue", scalarType(.bytes) },
});

/// The comment of a field, and how what it takes is written.
fn helpOf(arena: Allocator, f: *const proto.Field) Allocator.Error![]const u8 {
    const default: []const u8 = if (proto.option(f.options, "default")) |value| switch (value) {
        .word, .string => |text| text,
        else => "",
    } else "";
    const said = try model.helpOf(arena, f.doc, default);
    const form = if (f.type != .named or f.map_key != null)
        ""
    else if (std.mem.endsWith(u8, f.type.named, "protobuf.Timestamp"))
        "(as 2006-01-02T15:04:05Z)"
    else if (std.mem.endsWith(u8, f.type.named, "protobuf.Duration"))
        "(as 1.5s)"
    else if (std.mem.endsWith(u8, f.type.named, "protobuf.FieldMask"))
        "(as name,author.name)"
    else
        "";
    if (form.len == 0) return said;
    return std.mem.concat(arena, u8, &.{ said, if (said.len > 0) " " else "", form });
}

/// Whether `google.api.field_behavior` says `what` of a field.
fn behaviour(f: *const proto.Field, what: []const u8) bool {
    for (f.options) |o| {
        if (!eql(o.name, "(google.api.field_behavior)")) continue;
        const list: []const proto.OptionValue = if (o.value == .list) o.value.list else &.{o.value};
        for (list) |one| if (one == .word and eql(one.word, what)) return true;
    }
    return false;
}

/// A method's `google.api.http`, as one message however it is written.
fn ruleOf(arena: Allocator, method: *const proto.Method) Allocator.Error!?[]const proto.Option {
    const name = "(google.api.http)";
    var fields: std.ArrayList(proto.Option) = .empty;
    for (method.options) |o| {
        if (eql(o.name, name)) {
            if (o.value == .message) try fields.appendSlice(arena, o.value.message);
        } else if (std.mem.startsWith(u8, o.name, name ++ "."))
            try fields.append(arena, .{ .name = o.name[name.len + 1 ..], .value = o.value });
    }
    return if (fields.items.len > 0) fields.items else null;
}

fn textOf(options: []const proto.Option, name: []const u8) []const u8 {
    const value = proto.option(options, name) orelse return "";
    return if (value == .string) value.string else "";
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

const Memory = struct {
    texts: []const [2][]const u8,

    fn load(context: *anyopaque, path: []const u8) Error!?[]const u8 {
        const memory: *Memory = @ptrCast(@alignCast(context));
        for (memory.texts) |text| if (eql(text[0], path)) return text[1];
        return null;
    }
};

/// What a file `a.proto` describes, which may import `b.proto`.
pub fn modelOf(
    arena: Allocator,
    text: []const u8,
    other: []const u8,
    protocol: ?Protocol,
) !Model {
    var memory: Memory = .{ .texts = &.{ .{ "a.proto", text }, .{ "b.proto", other } } };
    var files: Files = .{ .context = &memory, .load = Memory.load };
    var m: Model = try .init(arena, "app");
    _ = try read(&m, &files, &.{"a.proto"}, protocol);
    return m;
}

/// What is written for it, or an error; all files are Zig.
pub fn written(
    arena: Allocator,
    text: []const u8,
    other: []const u8,
    protocol: ?Protocol,
) ![2][]const u8 {
    const m = try modelOf(arena, text, other, protocol);
    return emit.checked(arena, &m);
}

fn expectIn(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("not in:\n{s}\n", .{text});
    try testing.expectEqualStrings(part, "");
}

test "names that collide, with each other, Zig, and `cli`" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const text = try written(state.allocator(),
        \\syntax = "proto3";
        \\import "b.proto";
        \\service S { rpc Get(M) returns (M); rpc get(M) returns (b.M); rpc GET(M) returns (M); }
        \\service s { rpc type(M) returns (M); }
        \\message M {
        \\  string help = 1; string output = 2; string body = 3; string server = 4;
        \\  string foo_bar = 5; string fooBar = 6 [json_name = "other"]; string error = 7;
        \\  E e = 8;
        \\  enum E { error = 0; type = 1; _ = 2; same = 0; }
        \\}
    ,
        \\syntax = "proto3";
        \\package b;
        \\message M { M m = 1; repeated M ms = 2; map<string, M> by = 3; }
    , .connect);
    for ([_][]const u8{ "\"help\"", "\"output\"", "\"body\"", "\"server\"" }) |taken| {
        var buffer: [32]u8 = undefined;
        const flag = try std.mem.print(&buffer, ".flag = {s},", .{taken});
        try testing.expectEqual(null, std.mem.find(u8, text[0], flag));
    }
    try expectIn(text[1], "m: ?*const ");
}

test "rules, and what they leave out" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const text = try written(state.allocator(),
        \\syntax = "proto3";
        \\service S {
        \\  rpc A(M) returns (M) { option (google.api.http) = { get: "/v1/{a=x/*}/{b}" }; }
        \\  rpc B(M) returns (M);
        \\  rpc C(stream M) returns (M) { option (google.api.http).get = "/c"; }
        \\  rpc D(M) returns (M) { option (google.api.http) = { get: "/v1/{a" }; }
        \\}
        \\message M { string a = 1; string b = 2; int64 c = 3; }
    , "", null);
    try expectIn(text[0], ".path = \"/v1/{+a}/{b}\"");
    try expectIn(text[0], ".name = \"c\"");
    for ([_][]const u8{ "\"b\",\n    .sum", "\"c\",\n    .sum", "\"/v1/{a\"" }) |gone|
        try testing.expectEqual(null, std.mem.find(u8, text[0], gone));
}

test "a method with several rules" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\syntax = "proto3";
        \\service S {
        \\  // Gets it.
        \\  rpc Get(M) returns (M) { option (google.api.http) = {
        \\    get: "/v1/{name=shops/*}"
        \\    additional_bindings { get: "/v1/{name=towns/*/shops/*}" }
        \\    additional_bindings: [
        \\      { get: "/v1/{name=shops/*}/of/{user}" },
        \\      { post: "/v1/{name=shops/*}" body: "*" },
        \\      { get: "/v2/{name=shops/*}" },
        \\      { get: "/v1" },
        \\      { get: "/v1/{" }
        \\    ]
        \\  }; }
        \\  rpc GetByUser(M) returns (M) { option (google.api.http).get = "/x"; }
        \\}
        \\message M { string name = 1; string user = 2; }
    ;
    const text = try written(arena, source, "", null);
    for ([_][]const u8{
        "@\"s get\"",
        "(shops/*, towns/*/shops/*)",
        "@\"s get-of\"",
        "\"Gets it (GET /v1/{name=shops/*}/of/{user})\"",
        "@\"s get-post\"",
        "@\"s get-v2\"",
        "@\"s get-without-name\"",
    }) |part| try expectIn(text[0], part);
    // They are of HTTP: gRPC has the methods, once each.
    const grpc = try written(arena, source, "", .grpc);
    try testing.expectEqual(2, std.mem.count(u8, grpc[0], "= api.command("));
    try expectIn(grpc[0], ".path = \"/S/GetByUser\"");
}

test "what cannot be read" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.InvalidApi, written(arena, "message", "", null));
    // A type that is in none of the files is any JSON, and noted.
    const text = try written(arena,
        \\import "missing.proto";
        \\service S { rpc A(M) returns (missing.N); }
        \\message M { optional missing.N n = 1; }
    , "", null);
    try expectIn(text[0], ".flag = \"n\"");
    try expectIn(text[1], "std.json.Value");
}
