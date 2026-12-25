//! The state a resumable flow leaves behind (`Flow.runResumable`): one JSON object in the
//! app's state directory, `flow-<command path>.json`, readable by its owner only.
//!
//! ```json
//! {"version": "9f3c...", "step": "release", "done": ["migrate"],
//!  "withheld": ["token"], "state": {"env": "production", "server.port": 8080}}
//! ```
//!
//! `version` is a hash of the graph and of the state's type, so that a file written by
//! another version of either is refused rather than misread. `withheld` names the secrets
//! the run had, never their values. Internal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Stringify = std.json.Stringify;
const Value = std.json.Value;
const field = @import("field");
const Context = @import("Context.zig");
const dirs = @import("dirs.zig");

/// The largest file read.
const max_size = 16 << 20;

/// What a file says besides the values of the state.
pub const Header = struct {
    version: []const u8,
    step: []const u8,
    /// The steps whose `undo` is still to run should a later one fail.
    done: []const []const u8,
    /// The fields of secrets given to the run.
    withheld: []const []const u8,
};

pub const Saved = struct { header: Header, state: std.json.ObjectMap };

/// Where the state of the running command is saved.
pub fn pathOf(ctx: *const Context) dirs.Error![]const u8 {
    const os = @import("builtin").os.tag;
    const dir = try dirs.of(ctx.arena, ctx.environ, os, .state, ctx.app_name);
    var name: std.ArrayList(u8) = .empty;
    try name.appendSlice(ctx.arena, "flow");
    for (ctx.path) |cmd| {
        try name.append(ctx.arena, '-');
        try name.appendSlice(ctx.arena, cmd.name);
    }
    try name.appendSlice(ctx.arena, ".json");
    return std.fs.path.join(ctx.arena, &.{ dir, name.items });
}

/// Replaces the file with `bytes`, or leaves it as it was.
pub fn write(io: Io, path: []const u8, bytes: []const u8) !void {
    const Permissions = Io.File.Permissions;
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = if (@hasDecl(Permissions, "fromMode"))
            .fromMode(0o600)
        else
            .default_file,
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

pub fn read(io: Io, arena: Allocator, path: []const u8) !Saved {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_size));
    return parse(arena, bytes);
}

pub fn parse(arena: Allocator, bytes: []const u8) !Saved {
    const root = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
    if (root != .object) return error.Damaged;
    const state = root.object.get("state") orelse return error.Damaged;
    if (state != .object) return error.Damaged;
    return .{
        .header = try std.json.parseFromValueLeaky(Header, arena, root, .{
            .ignore_unknown_fields = true,
        }),
        .state = state.object,
    };
}

/// The fields of `T` saved one by one, by their paths: those of a group (a struct that is no
/// value of its own) apart, everything else whole. Without those in `unsaved`.
pub fn leaves(comptime T: type, comptime unsaved: []const []const u8) []const []const u8 {
    return comptime leavesUnder(T, "", unsaved);
}

fn leavesUnder(
    comptime T: type,
    comptime prefix: []const u8,
    comptime unsaved: []const []const u8,
) []const []const u8 {
    var out: []const []const u8 = &.{};
    const s = @typeInfo(T).@"struct";
    outer: for (s.field_names, s.field_types) |name, F| {
        const path = prefix ++ name;
        for (unsaved) |other| if (std.mem.eql(u8, other, path)) continue :outer;
        out = out ++ if (isGroup(F))
            leavesUnder(F, path ++ ".", unsaved)
        else
            @as([]const []const u8, &.{path});
    }
    return out;
}

fn isGroup(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct" or info.@"struct".is_tuple or info.@"struct".field_names.len == 0) {
        return false;
    }
    return !@hasDecl(T, "parse") and !@hasDecl(T, "jsonParse") and !@hasDecl(T, "jsonStringify");
}

/// The paths of the fields of `T` that the specs `S` mark as secret, flags or not; a list with
/// a secret in its items is one as a whole.
pub fn secretsOf(comptime T: type, comptime S: type) []const []const u8 {
    return comptime secretsUnder(T, S, "");
}

fn secretsUnder(
    comptime T: type,
    comptime S: type,
    comptime prefix: []const u8,
) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (field.fieldNames(T), field.fieldTypes(T)) |name, F| {
        const path = prefix ++ name;
        const C = field.Unwrap(F);
        if (!field.isChoice(T) and @field(S.of(T).fields, name).secret) {
            out = out ++ .{path};
        } else if (field.isGroup(C) or field.isChoice(C)) {
            out = out ++ secretsUnder(C, S, path ++ ".");
        } else if (field.isList(C) and field.isGroup(@typeInfo(C).pointer.child)) {
            if (secretsUnder(@typeInfo(C).pointer.child, S, "").len > 0) out = out ++ .{path};
        }
    }
    return out;
}

/// Whether `path` is `leaf` or lies in it.
pub fn covers(leaf: []const u8, path: []const u8) bool {
    return std.mem.startsWith(u8, path, leaf) and
        (path.len == leaf.len or path[leaf.len] == '.');
}

pub fn writeField(
    comptime T: type,
    comptime path: []const u8,
    json: *Stringify,
    state: *const T,
) Io.Writer.Error!void {
    try json.objectField(path);
    // No group on the way can be missing: `leaves` stops at an optional one.
    try json.write(field.getAt(T, path, state).?.*);
}

/// Sets the field at `path` to its saved value, in `arena`.
pub fn readField(
    comptime T: type,
    comptime path: []const u8,
    arena: Allocator,
    saved: std.json.ObjectMap,
    state: *T,
) !void {
    const value = saved.get(path) orelse return error.Damaged;
    const slot = field.ptrAt(T, path, state);
    slot.* = try std.json.parseFromValueLeaky(@TypeOf(slot.*), arena, value, .{});
}

/// What makes a value of `T` saved by one version readable by another: names and types, all
/// the way down.
// shortcut: a type that holds itself (a tree) exceeds the compiler's branch quota; name such a
// field in `.unsaved`, or give each type a number once one must be saved.
pub fn describe(comptime T: type) []const u8 {
    comptime {
        var out: []const u8 = @tagName(@typeInfo(T));
        switch (@typeInfo(T)) {
            .@"struct" => |s| {
                for (s.field_names, s.field_types) |name, F| {
                    out = out ++ " " ++ name ++ ":" ++ describe(F);
                }
                return out ++ ";";
            },
            .@"union" => |u| {
                for (u.field_names, u.field_types) |name, F| {
                    out = out ++ " " ++ name ++ ":" ++ describe(F);
                }
                return out ++ ";";
            },
            .@"enum" => |e| {
                for (e.field_names) |name| out = out ++ " " ++ name;
                return out ++ ";";
            },
            .optional => |o| return "?" ++ describe(o.child),
            .array => |a| return std.fmt.comptimePrint("[{d}]", .{a.len}) ++ describe(a.child),
            .pointer => |p| return if (p.size == .slice)
                "[]" ++ describe(p.child)
            else
                @typeName(T),
            else => return @typeName(T),
        }
    }
}

/// `text` as the 16 digits of its hash.
pub fn hash(comptime text: []const u8) []const u8 {
    return comptime hashed: {
        @setEvalBranchQuota(100_000 + 100 * text.len);
        const digits = std.fmt.bytesToHex(
            std.mem.toBytes(std.mem.nativeToBig(u64, std.hash.Fnv1a_64.hash(text))),
            .lower,
        );
        break :hashed &digits;
    };
}

const testing = std.testing;

const TestState = struct {
    env: enum { staging, production } = .staging,
    server: struct { host: []const u8 = "localhost", port: u16 = 80 } = .{},
    tags: []const []const u8 = &.{},
    ratio: ?f64 = null,
    handle: *const anyopaque = undefined,
};

test "a state's fields survive the file, but for the unsaved ones" {
    const names = comptime leaves(TestState, &.{"handle"});
    try testing.expectEqual(5, names.len);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state: TestState = .{
        .env = .production,
        .server = .{ .host = "h \"q\" \xff", .port = 65535 },
        .tags = &.{ "a", "" },
        .ratio = 0.1,
    };
    var out: Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("state");
    try json.beginObject();
    inline for (names) |name| try writeField(TestState, name, &json, &state);
    try json.endObject();
    inline for (.{ "version", "step" }) |name| {
        try json.objectField(name);
        try json.write("x");
    }
    inline for (.{ "done", "withheld" }) |name| {
        try json.objectField(name);
        try json.write([_][]const u8{});
    }
    try json.endObject();
    const saved = try parse(arena, out.written());
    var back: TestState = .{};
    inline for (names) |name| try readField(TestState, name, arena, saved.state, &back);
    try testing.expectEqual(state.env, back.env);
    try testing.expectEqualDeep(state.server, back.server);
    try testing.expectEqualDeep(state.tags, back.tags);
    try testing.expectEqual(state.ratio, back.ratio);
    try testing.expectError(error.Damaged, readField(TestState, "env", arena, .empty, &back));
}

test "covers and describe" {
    try testing.expect(covers("a.b", "a.b") and covers("a", "a.b"));
    try testing.expect(!covers("a", "ab") and !covers("a.b", "a"));
    try testing.expect(!std.mem.eql(
        u8,
        comptime describe(struct { a: u8 }),
        comptime describe(struct { a: u16 }),
    ));
    try testing.expect(!std.mem.eql(
        u8,
        comptime describe(struct { a: ?enum { x, y } }),
        comptime describe(struct { a: ?enum { x, z } }),
    ));
}

/// Internal, for `fuzz.zig`: any bytes are a saved state, or an error.
pub fn fuzzParse(bytes: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const saved = parse(arena, bytes) catch return;
    var state: TestState = .{};
    inline for (comptime leaves(TestState, &.{"handle"})) |name| {
        readField(TestState, name, arena, saved.state, &state) catch {};
    }
}
