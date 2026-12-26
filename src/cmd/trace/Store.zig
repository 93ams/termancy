//! The spans `termancy trace` shows, from OTLP in its JSON form or in protobuf. Each is kept
//! as the text of its JSON form, a fraction of the size of its values, so `writeDocument`
//! gives back what came; what the tree needs is read out of it once. Spans without ids, and
//! those that came before, are left out.
//!
//! What a sender can take is bounded: `max_spans` spans, `max_bytes` in memory. What came
//! after that is counted in `refused`, and the spans there are stay.

const std = @import("std");
const protobuf = @import("protobuf.zig");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Value = std.json.Value;

const Store = @This();

memory: std.heap.DebugAllocator(.{
    .enable_memory_limit = true,
    .stack_trace_frames = 0,
    .safety = false,
    .thread_safe = false,
}),
/// A document each: the text of its spans.
documents: std.ArrayList(ArenaAllocator),
spans: std.ArrayList(Span),
by_id: std.AutoHashMapUnmanaged(Id, u32),
sources: std.ArrayList(Source),
/// Spans without ids of their own, or of a trace.
invalid: u64 = 0,
/// Documents there was no room for, and spans.
refused: u64 = 0,

pub const max_spans = 100_000;
pub const max_bytes = 256 << 20;
pub const max_nesting = 200;

pub const Id = struct { trace: [16]u8, span: [8]u8 };

pub const Span = struct {
    id: Id,
    /// Null for the first of a trace.
    parent: ?[8]u8,
    /// Nanoseconds since 1970; `end` is never before `start`.
    start: u64,
    end: u64,
    failed: bool,
    /// Where it is from, in `sources`.
    source: u32,
    /// As it was sent, so not fit to print.
    name: []const u8,
    /// What it says went wrong; as it was sent.
    message: []const u8,
    /// The span as OTLP's JSON has it: the text of an object.
    json: []const u8,

    pub fn duration(span: *const Span) u64 {
        return span.end - span.start;
    }
};

/// The program and the library a span is from, as the text OTLP's JSON has for them.
pub const Source = struct {
    /// The program's name, as it was sent; empty without one.
    service: []const u8,
    resource: []const u8,
    scope: []const u8,
};

/// It must not move once something was added.
pub fn init() Store {
    return .{
        .memory = .{ .requested_memory_limit = max_bytes },
        .documents = .empty,
        .spans = .empty,
        .by_id = .empty,
        .sources = .empty,
    };
}

pub fn deinit(store: *Store) void {
    const gpa = store.memory.allocator();
    for (store.documents.items) |*arena| arena.deinit();
    store.documents.deinit(gpa);
    store.spans.deinit(gpa);
    store.by_id.deinit(gpa);
    store.sources.deinit(gpa);
    _ = store.memory.deinit();
    store.* = undefined;
}

pub const Format = enum { json, protobuf };

pub const Error = error{ InvalidDocument, OutOfMemory };

/// Adds the spans of `bytes`: an export request, or a line of the collector's file exporter.
/// A document of another signal has none. All of its spans are added, or on failure none.
pub fn add(store: *Store, format: Format, bytes: []const u8) Error!void {
    return store.addWhole(format, bytes) catch |err| {
        if (err == error.OutOfMemory) store.refused += 1;
        return err;
    };
}

fn addWhole(store: *Store, format: Format, bytes: []const u8) Error!void {
    const gpa = store.memory.allocator();
    try store.documents.ensureUnusedCapacity(gpa, 1);
    var arena: ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var parsed: ArenaAllocator = .init(gpa);
    defer parsed.deinit();
    if (format == .json and tooNested(bytes)) return error.InvalidDocument;
    const decoded = switch (format) {
        .json => std.json.parseFromSliceLeaky(Value, parsed.allocator(), bytes, .{
            .duplicate_field_behavior = .use_last,
        }),
        .protobuf => protobuf.decode(parsed.allocator(), bytes),
    };
    const tree: Value = decoded catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDocument,
    };
    if (tree != .object) return error.InvalidDocument;
    const spans, const sources = .{ store.spans.items.len, store.sources.items.len };
    errdefer {
        for (store.spans.items[spans..]) |span| _ = store.by_id.remove(span.id);
        store.spans.shrinkRetainingCapacity(spans);
        store.sources.shrinkRetainingCapacity(sources);
    }
    for (itemsOf(member(tree, "resourceSpans"))) |resource| {
        for (itemsOf(member(resource, "scopeSpans"))) |scope| {
            const source: u32 = @intCast(store.sources.items.len);
            const from = member(resource, "resource");
            try store.sources.append(gpa, .{
                .service = try arena.allocator().dupe(u8, serviceOf(from)),
                .resource = try textOf(arena.allocator(), from),
                .scope = try textOf(arena.allocator(), member(scope, "scope")),
            });
            for (itemsOf(member(scope, "spans"))) |raw| {
                try store.addSpan(arena.allocator(), raw, source);
            }
        }
    }
    if (store.spans.items.len == spans) {
        store.sources.shrinkRetainingCapacity(sources);
        return arena.deinit();
    }
    store.documents.appendAssumeCapacity(arena);
}

/// Whether lists and objects in `json` are more than `max_nesting` deep, which nothing that
/// goes through them later (std.json's writer among it) has to expect then.
fn tooNested(json: []const u8) bool {
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < json.len) : (i += 1) switch (json[i]) {
        '"' => quoted = !quoted,
        '\\' => i += 1,
        '{', '[' => if (!quoted) {
            depth += 1;
            if (depth > max_nesting) return true;
        },
        '}', ']' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return false;
}

fn addSpan(store: *Store, arena: Allocator, raw: Value, source: u32) Allocator.Error!void {
    const id: Id = .{
        .trace = idOf(16, member(raw, "traceId")) orelse return store.skip(),
        .span = idOf(8, member(raw, "spanId")) orelse return store.skip(),
    };
    if (store.spans.items.len >= max_spans) {
        store.refused += 1;
        return;
    }
    // A request sent again after its answer was lost.
    if (store.by_id.contains(id)) return;
    const gpa = store.memory.allocator();
    try store.spans.ensureUnusedCapacity(gpa, 1);
    const status = member(raw, "status");
    const name = try arena.dupe(u8, stringOf(member(raw, "name")));
    const message = try arena.dupe(u8, stringOf(member(status, "message")));
    const json = try textOf(arena, raw);
    try store.by_id.putNoClobber(gpa, id, @intCast(store.spans.items.len));
    const start = nanoseconds(member(raw, "startTimeUnixNano"));
    store.spans.appendAssumeCapacity(.{
        .id = id,
        .parent = idOf(8, member(raw, "parentSpanId")),
        .start = start,
        .end = @max(start, nanoseconds(member(raw, "endTimeUnixNano"))),
        .failed = nanoseconds(member(status, "code")) == 2,
        .source = source,
        .name = name,
        .message = message,
        .json = json,
    });
}

fn skip(store: *Store) void {
    store.invalid += 1;
}

/// Adds a file's documents: one a line (the collector's file exporter), or one in all.
/// Returns the number of lines that are not such documents.
pub fn addFile(store: *Store, text: []const u8) u64 {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    var bad: u64 = 0;
    var first = true;
    while (lines.next()) |line| : (first = false) {
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        store.add(.json, line) catch |err| switch (err) {
            // `refused` counts it.
            error.OutOfMemory => {},
            error.InvalidDocument => {
                // A document over several lines, whose first is not one.
                if (first) if (store.add(.json, text)) |_| return 0 else |whole| {
                    if (whole == error.OutOfMemory) return 0;
                };
                bad += 1;
            },
        };
    }
    return bad;
}

/// Writes every span as OTLP's JSON has them (`TracesData`), which `addFile` reads again.
pub fn writeDocument(
    store: *const Store,
    gpa: Allocator,
    w: *std.Io.Writer,
    options: std.json.Stringify.Options,
) (std.Io.Writer.Error || Allocator.Error)!void {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var json: std.json.Stringify = .{ .writer = w, .options = options };
    try json.beginObject();
    try json.objectField("resourceSpans");
    try json.beginArray();
    var from: usize = 0;
    while (from < store.spans.items.len) {
        const source = store.spans.items[from].source;
        const where = store.sources.items[source];
        try json.beginObject();
        if (where.resource.len > 0) {
            try json.objectField("resource");
            try json.write(try parse(arena.allocator(), where.resource));
        }
        try json.objectField("scopeSpans");
        try json.beginArray();
        try json.beginObject();
        if (where.scope.len > 0) {
            try json.objectField("scope");
            try json.write(try parse(arena.allocator(), where.scope));
        }
        try json.objectField("spans");
        try json.beginArray();
        while (from < store.spans.items.len and store.spans.items[from].source == source) {
            try json.write(try parse(arena.allocator(), store.spans.items[from].json));
            _ = arena.reset(.retain_capacity);
            from += 1;
        }
        try json.endArray();
        try json.endObject();
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// The values of text kept here (`Span.json`, `Source.resource`); null for none.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Value {
    if (text.len == 0) return .null;
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // It was written here.
        else => unreachable,
    };
}

fn textOf(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    if (value == .null) return "";
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// The program's name, as it was sent; empty without one.
pub fn service(store: *const Store, span: *const Span) []const u8 {
    return store.sources.items[span.source].service;
}

fn serviceOf(resource: Value) []const u8 {
    for (itemsOf(member(resource, "attributes"))) |attribute| {
        if (!std.mem.eql(u8, stringOf(member(attribute, "key")), "service.name")) continue;
        return stringOf(member(member(attribute, "value"), "stringValue"));
    }
    return "";
}

/// Member `key` of `value`; null when there is none, or `value` is no object.
pub fn member(value: Value, key: []const u8) Value {
    if (value != .object) return .null;
    return value.object.get(key) orelse .null;
}

pub fn itemsOf(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

pub fn stringOf(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

/// An id of `n` bytes in hexadecimal; null for another text, and for zeros, which are none.
fn idOf(comptime n: usize, value: Value) ?[n]u8 {
    var id: [n]u8 = undefined;
    const text = stringOf(value);
    if (text.len != 2 * n) return null;
    _ = std.fmt.hexToBytes(&id, text) catch return null;
    return if (std.mem.allEqual(u8, &id, 0)) null else id;
}

/// A 64-bit number, which JSON has as a string, though some write it as a number; 0 for
/// anything else.
pub fn nanoseconds(value: Value) u64 {
    return switch (value) {
        .integer => |n| std.math.cast(u64, n) orelse 0,
        .string, .number_string => |text| std.fmt.parseInt(u64, text, 10) catch 0,
        .float => |n| if (n >= 0 and n < 0x1p64) @intFromFloat(n) else 0,
        else => 0,
    };
}

const testing = std.testing;

/// A span of trace 1, for tests: `id` and `parent` (0 for none) are its last byte.
pub fn testSpan(
    store: *Store,
    id: u8,
    parent: u8,
    name: []const u8,
    times: [2]u64,
    more: []const u8,
) !void {
    var buffer: [2048]u8 = undefined;
    const quoted = std.json.fmt(name, .{});
    try store.add(.json, try std.fmt.bufPrint(&buffer,
        \\{{"resourceSpans":[{{"resource":{{"attributes":[{{"key":"service.name","value":
    ++
        \\{{"stringValue":"app"}}}}]}},"scopeSpans":[{{"spans":[{{"traceId":"{x:0>32}",
    ++
        \\"spanId":"{x:0>16}","parentSpanId":"{x:0>16}","name":{f},"startTimeUnixNano":"{d}",
    ++
        \\"endTimeUnixNano":"{d}"{s}}}]}}]}}]}}
    , .{ 1, id, parent, quoted, times[0], times[1], more }));
}

test "spans from JSON: what is wrong is skipped, what came before counts once" {
    var store: Store = .init();
    defer store.deinit();
    const text =
        \\{"resourceSpans":[{"scopeSpans":[{"spans":[
        \\{"traceId":"0AF7651916CD43DD8448EB211C80319C","spanId":"b7ad6b7169203331","name":"a",
        \\ "startTimeUnixNano":1700000000000000000,"endTimeUnixNano":"5","status":{"code":2,
        \\ "message":"no"},"later":[1]},
        \\{"traceId":"0af7651916cd43dd8448eb211c80319c","spanId":"b7ad6b7169203331"},
        \\{"traceId":"0af7651916cd43dd8448eb211c80319c","spanId":"0000000000000000"},
        \\{"spanId":"b7ad6b7169203331"}, 7, null]}, {}, 3]}, {"resource":[]}]}
    ;
    try testing.expectEqual(0, store.addFile(text));
    try testing.expectEqual(1, store.spans.items.len);
    try testing.expectEqual(4, store.invalid);
    const span = store.spans.items[0];
    try testing.expectEqual(1700000000000000000, span.start);
    try testing.expectEqual(0, span.duration());
    try testing.expect(span.failed and span.parent == null);
    try testing.expectEqualStrings("a", span.name);
    try testing.expectEqualStrings("no", span.message);
    try testing.expectEqualStrings("", store.service(&span));
}

fn written(
    arena: Allocator,
    store: *const Store,
    options: std.json.Stringify.Options,
) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try store.writeDocument(arena, &out.writer, options);
    return out.written();
}

test "a file has a document a line, some of them perhaps cut short or of other signals" {
    var store: Store = .init();
    defer store.deinit();
    try testSpan(&store, 1, 0, "one", .{ 1, 9 }, "");
    try testSpan(&store, 2, 1, "two", .{ 2, 3 }, "");
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try written(a, &store, .{});
    const file = try std.mem.concat(a, u8, &.{
        line,                               "\r\n\n",
        "{\"resourceMetrics\":[{}]}\n[]\n", line[0 .. line.len / 2],
    });
    var again: Store = .init();
    defer again.deinit();
    try testing.expectEqual(2, again.addFile(file));
    try testing.expectEqual(2, again.spans.items.len);
    try testing.expectEqualStrings("app", again.service(&again.spans.items[1]));
    // What is written is what was read.
    try testing.expectEqualStrings(line, try written(a, &again, .{}));
    // Also over several lines.
    var pretty: Store = .init();
    defer pretty.deinit();
    const indented = try written(a, &store, .{ .whitespace = .indent_2 });
    try testing.expectEqual(0, pretty.addFile(indented));
    try testing.expectEqual(2, pretty.spans.items.len);
}

test "a document nested too deep is refused, but not for what its strings say" {
    var store: Store = .init();
    defer store.deinit();
    const deep = comptime @as([max_nesting + 1]u8, @splat('['));
    try testing.expectError(error.InvalidDocument, store.add(.json, &deep));
    try store.add(.json, comptime "{\"a\\\"" ++ deep ++ "\":1}");
}

test "without room a document is refused whole, and the ones before it stay" {
    var store: Store = .init();
    defer store.deinit();
    try testSpan(&store, 1, 0, "one", .{ 1, 9 }, "");
    store.memory.requested_memory_limit = store.memory.total_requested_bytes + 16384;
    const more = comptime ",\"traceState\":\"" ++ @as([1200]u8, @splat('x')) ++ "\"";
    var id: u8 = 2;
    while (true) : (id += 1) testSpan(&store, id, 1, "two", .{ 2, 3 }, more) catch |err| {
        try testing.expectEqual(error.OutOfMemory, err);
        break;
    };
    try testing.expectEqual(1, store.refused);
    try testing.expectEqual(id - 1, store.spans.items.len);
    try testing.expectEqual(id - 1, store.by_id.count());
    store.memory.requested_memory_limit = max_bytes;
    try testSpan(&store, id, 1, "two", .{ 2, 3 }, more);
    try testing.expectEqual(id, store.spans.items.len);
}
