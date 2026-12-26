//! The spans of a `Store` as the trees they make, a trace after another, in the order they
//! began: what each took, and how much of that no span under it accounts for.
//!
//! A span whose parent did not arrive is at the top of its trace, and so is one of a circle.

const std = @import("std");
const Store = @import("Store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Tree = @This();

traces: []const Trace,
/// Each before what is under it.
rows: []const Row,

pub const Trace = struct {
    id: [16]u8,
    /// From its first start to its last end.
    start: u64,
    end: u64,
    spans: u32 = 0,
    failed: u32 = 0,
};

pub const Row = struct {
    /// Index into the store's spans.
    span: u32,
    /// Index into `traces`.
    trace: u32,
    /// Index into `rows`, of one before this.
    parent: ?usize,
    depth: u32,
    /// The time no span under it covers.
    self: u64,
};

/// Deeper spans are beside the one they belong under.
pub const max_depth = 200;

const none = std.math.maxInt(u32);

pub fn init(arena: Allocator, store: *const Store) Allocator.Error!Tree {
    const spans = store.spans.items;
    const nodes = try arena.alloc(Node, spans.len);
    var traces: std.ArrayList(Trace) = .empty;
    var by_id: std.AutoHashMapUnmanaged([16]u8, u32) = .empty;
    for (spans, nodes) |span, *node| {
        const entry = try by_id.getOrPut(arena, span.id.trace);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(traces.items.len);
            try traces.append(arena, .{
                .id = span.id.trace,
                .start = span.start,
                .end = span.end,
            });
        }
        const trace = &traces.items[entry.value_ptr.*];
        trace.start = @min(trace.start, span.start);
        trace.end = @max(trace.end, span.end);
        trace.spans += 1;
        trace.failed += @intFromBool(span.failed);
        node.* = .{ .trace = entry.value_ptr.* };
        const parent = span.parent orelse continue;
        node.parent = store.by_id.get(.{ .trace = span.id.trace, .span = parent }) orelse none;
    }
    breakCircles(nodes);

    const order = try arena.alloc(u32, spans.len);
    for (order, 0..) |*to, i| to.* = @intCast(i);
    const context: Order = .{ .spans = spans, .nodes = nodes, .traces = traces.items };
    std.mem.sort(u32, order, context, Order.before);

    // In the order they began, so what is covered of the parent only grows at its end.
    for (order) |i| {
        const parent = nodes[i].parent;
        if (parent == none) continue;
        const from = @max(spans[i].start, spans[parent].start, nodes[parent].covered_until);
        const to = @min(spans[i].end, spans[parent].end);
        if (to <= from) continue;
        nodes[parent].covered += to - from;
        nodes[parent].covered_until = to;
    }

    // The last to begin first, so that each list has the first to begin first.
    var roots: u32 = none;
    var last = order.len;
    while (last > 0) {
        last -= 1;
        const i = order[last];
        const above = shownUnder(nodes, i);
        const list = if (above == none) &roots else &nodes[above].child;
        nodes[i].next = list.*;
        list.* = i;
    }

    const rows = try arena.alloc(Row, spans.len);
    var at = roots;
    var above: ?usize = null;
    var depth: u32 = 0;
    for (rows, 0..) |*row, i| {
        row.* = .{
            .span = at,
            .trace = nodes[at].trace,
            .parent = above,
            .depth = depth,
            .self = spans[at].duration() - nodes[at].covered,
        };
        if (nodes[at].child != none) {
            above = i;
            depth += 1;
            at = nodes[at].child;
            continue;
        }
        while (nodes[at].next == none) {
            const up = above orelse break;
            at = rows[up].span;
            above = rows[up].parent;
            depth -= 1;
        }
        at = nodes[at].next;
    }
    return .{ .traces = traces.items, .rows = rows };
}

const Node = struct {
    trace: u32,
    /// Indexes into the spans, or `none`.
    parent: u32 = none,
    child: u32 = none,
    next: u32 = none,
    /// 0 until `breakCircles` knows it; the first of a trace has 1.
    level: u32 = 0,
    /// What `shownUnder` found for a node too deep to have others under it.
    under: u32 = none,
    covered: u64 = 0,
    covered_until: u64 = 0,

    fn goUp(node: *const Node) u32 {
        return if (node.under != none) node.under else node.parent;
    }
};

/// Sets each node's `level`, cutting the parent off one node of each circle.
fn breakCircles(nodes: []Node) void {
    const visiting = none;
    for (0..nodes.len) |first| {
        // Up to one whose level is known, or one passed on the way.
        var at: u32 = @intCast(first);
        var passed: u32 = 0;
        while (nodes[at].level == 0) {
            nodes[at].level = visiting;
            passed += 1;
            const parent = nodes[at].parent;
            if (parent == none) break;
            if (nodes[parent].level == visiting) {
                nodes[at].parent = none;
                break;
            }
            at = parent;
        }
        // The one stopped at has its level, or is the first of its tree.
        const base = if (nodes[at].level == visiting) 0 else nodes[at].level;
        at = @intCast(first);
        while (passed > 0) : (passed -= 1) {
            nodes[at].level = base + passed;
            at = nodes[at].parent;
        }
    }
}

/// The node `i` is shown under: its parent, or where that is as deep as rows go, the one its
/// parent is under too.
fn shownUnder(nodes: []Node, i: u32) u32 {
    const parent = nodes[i].parent;
    var above = parent;
    while (above != none and nodes[above].level >= max_depth) above = nodes[above].goUp();
    // The next to come this way goes there at once.
    var at = parent;
    while (at != above) {
        const next = nodes[at].goUp();
        nodes[at].under = above;
        at = next;
    }
    return above;
}

const Order = struct {
    spans: []const Store.Span,
    nodes: []const Node,
    traces: []const Trace,

    fn before(o: Order, a: u32, b: u32) bool {
        const ta = o.nodes[a].trace;
        const tb = o.nodes[b].trace;
        if (ta != tb) {
            const sa = o.traces[ta].start;
            const sb = o.traces[tb].start;
            return if (sa != sb) sa < sb else ta < tb;
        }
        const sa = o.spans[a];
        const sb = o.spans[b];
        if (sa.start != sb.start) return sa.start < sb.start;
        // Of those that began together, the longest is most likely around the others.
        if (sa.end != sb.end) return sa.end > sb.end;
        return a < b;
    }
};

/// The part of `trace` that `span` took, as cells of a bar `width` wide: at least one.
fn barOf(trace: Trace, span: *const Store.Span, width: usize) struct { from: usize, to: usize } {
    const whole: u128 = trace.end - trace.start;
    if (whole == 0 or width == 0) return .{ .from = 0, .to = width };
    const from: usize = @intCast(@as(u128, span.start - trace.start) * width / whole);
    const to: usize = @intCast((@as(u128, span.end - trace.start) * width + whole - 1) / whole);
    const first = @min(from, width - 1);
    return .{ .from = first, .to = @max(to, first + 1) };
}

/// `barOf` drawn, over spaces.
pub fn writeBar(
    w: *Io.Writer,
    trace: Trace,
    span: *const Store.Span,
    width: usize,
) Io.Writer.Error!void {
    const bar = barOf(trace, span, width);
    try w.splatByteAll(' ', bar.from);
    try w.splatBytesAll("█", bar.to - bar.from);
    try w.splatByteAll(' ', width - bar.to);
}

/// Nanoseconds in the unit that fits, three digits of it: `850ns`, `12.3ms`, `1.25s`,
/// `2m03s`.
pub const Duration = struct {
    ns: u64,

    pub fn format(d: Duration, w: *Io.Writer) Io.Writer.Error!void {
        const units = [_]struct { u64, []const u8 }{
            .{ std.time.ns_per_us, "µs" },
            .{ std.time.ns_per_ms, "ms" },
            .{ std.time.ns_per_s, "s" },
        };
        if (d.ns < std.time.ns_per_us) return w.print("{d}ns", .{d.ns});
        // What would round to 60 seconds is a minute.
        if (d.ns >= 59_950 * std.time.ns_per_ms) {
            const seconds = (d.ns +| std.time.ns_per_s / 2) / std.time.ns_per_s;
            if (seconds < 3600) return w.print("{d}m{d:0>2}s", .{ seconds / 60, seconds % 60 });
            return w.print("{d}h{d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 });
        }
        for (units, 0..) |unit, i| {
            const size, const name = unit;
            // In hundredths, or tenths from 10 up, or ones from 100 up.
            for ([_]u64{ 100, 10, 1 }) |parts| {
                const n = (d.ns * parts + size / 2) / size;
                if (n >= 1000 and (parts != 1 or i + 1 < units.len)) continue;
                try w.print("{d}", .{n / parts});
                if (parts == 100) try w.print(".{d:0>2}", .{n % 100});
                if (parts == 10) try w.print(".{d}", .{n % 10});
                return w.writeAll(name);
            }
        }
    }
};

/// `text` made fit for a terminal: line breaks and tabs are spaces, and U+FFFD stands for the
/// other control characters, for those that turn the direction of the text around, and for
/// what is not UTF-8.
pub fn clean(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    writeClean(&out.writer, text) catch return error.OutOfMemory;
    return out.written();
}

pub fn writeClean(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const bytes = text[i..@min(i + @max(len, 1), text.len)];
        const point = if (bytes.len == len) std.unicode.utf8Decode(bytes) catch null else null;
        i += if (point == null) 1 else len;
        switch (point orelse 0) {
            '\t', '\n', '\r', 0x2028, 0x2029 => try w.writeByte(' '),
            0...8, 11, 12, 14...0x1f, 0x7f...0x9f => try w.writeAll("\u{fffd}"),
            0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => try w.writeAll("\u{fffd}"),
            else => try w.writeAll(bytes),
        }
    }
}

/// The trees as text: for each trace a line about it, then one for each span.
pub fn write(tree: *const Tree, store: *const Store, w: *Io.Writer) Io.Writer.Error!void {
    var of: ?u32 = null;
    for (tree.rows) |row| {
        const span = &store.spans.items[row.span];
        const trace = tree.traces[row.trace];
        if (of != row.trace) {
            if (of != null) try w.writeByte('\n');
            of = row.trace;
            try w.print("trace {x}: {d} span{s}", .{
                &trace.id, trace.spans, if (trace.spans == 1) "" else "s",
            });
            if (trace.failed > 0) try w.print(", {d} failed", .{trace.failed});
            const took: Duration = .{ .ns = trace.end - trace.start };
            try w.print(", {f}\n{s: >8} {s: >8}\n", .{ took, "TOTAL", "SELF" });
        }
        try writeDuration(w, span.duration());
        try w.writeByte(' ');
        try writeDuration(w, row.self);
        try w.writeAll(" |");
        try writeBar(w, trace, span, 24);
        try w.writeAll("| ");
        // shortcut: rows deeper than this all look as deep, so that lines stay short.
        try w.splatByteAll(' ', 2 * @as(usize, @min(row.depth, 32)));
        try tree.writeLabel(store, row, w);
        try w.writeByte('\n');
    }
}

/// A row's span in words: its name, the program where that is another than the parent's, and
/// what went wrong.
pub fn writeLabel(
    tree: *const Tree,
    store: *const Store,
    row: Row,
    w: *Io.Writer,
) Io.Writer.Error!void {
    const span = &store.spans.items[row.span];
    try writeClean(w, span.name);
    const service = store.service(span);
    const around = if (row.parent) |parent|
        store.service(&store.spans.items[tree.rows[parent].span])
    else
        "";
    if (!std.mem.eql(u8, service, around)) {
        try w.writeAll(" [");
        try writeClean(w, service);
        try w.writeByte(']');
    }
    if (!span.failed) return;
    try w.writeAll(" failed");
    if (span.message.len == 0) return;
    try w.writeAll(": ");
    try writeClean(w, span.message);
}

fn writeDuration(w: *Io.Writer, ns: u64) Io.Writer.Error!void {
    var buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{f}", .{Duration{ .ns = ns }}) catch unreachable;
    // In columns, which "µ" has one of and two bytes.
    try w.splatByteAll(' ', 8 -| (std.unicode.utf8CountCodepoints(text) catch text.len));
    try w.writeAll(text);
}

const testing = std.testing;
const testSpan = Store.testSpan;

fn expectText(store: *const Store, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree: Tree = try .init(arena.allocator(), store);
    var out: Io.Writer.Allocating = .init(arena.allocator());
    try tree.write(store, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "a trace as text: order, self time, failures, bars" {
    var store: Store = .init();
    defer store.deinit();
    const ms = std.time.ns_per_ms;
    // Children that overlap, one of them past its parent's end; they came before it.
    try testSpan(&store, 3, 1, "late", .{ 60 * ms, 120 * ms }, "");
    try testSpan(&store, 2, 1, "early", .{ 10 * ms, 70 * ms },
        \\,"status":{"code":2,"message":"no\nroom"}
    );
    try testSpan(&store, 4, 2, "inside \x1b[2J", .{ 20 * ms, 21 * ms }, "");
    try testSpan(&store, 1, 0, "whole", .{ 0, 100 * ms }, "");
    try expectText(&store,
        \\trace 00000000000000000000000000000001: 4 spans, 1 failed, 120ms
        \\   TOTAL     SELF
        \\   100ms   10.0ms |████████████████████    | whole [app]
        \\  60.0ms   59.0ms |  ████████████          |   early failed: no room
        \\  1.00ms   1.00ms |    █                   |     inside �[2J
        \\  60.0ms   60.0ms |            ████████████|   late
        \\
    );
}

test "parents that are missing, themselves, or in a circle, and traces apart" {
    var store: Store = .init();
    defer store.deinit();
    try testSpan(&store, 1, 9, "lost", .{ 5, 5 }, "");
    try testSpan(&store, 2, 2, "own", .{ 6, 6 }, "");
    try testSpan(&store, 3, 4, "a", .{ 7, 8 }, "");
    try testSpan(&store, 4, 5, "b", .{ 7, 9 }, "");
    try testSpan(&store, 5, 3, "c", .{ 7, 8 }, "");
    try store.add(.json,
        \\{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"ff000000000000000000000000000000",
        \\"spanId":"0000000000000001","name":"first","startTimeUnixNano":"1"}]}]}]}
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree: Tree = try .init(arena.allocator(), &store);
    var names: Io.Writer.Allocating = .init(arena.allocator());
    for (tree.rows) |row| {
        const span = store.spans.items[row.span];
        try names.writer.print("{d}{s} ", .{ row.depth, span.name });
    }
    // The circle is cut where the walk from its first span comes back to that.
    try testing.expectEqualStrings("0first 0lost 0own 0c 1b 2a ", names.written());
    try testing.expectEqual(2, tree.traces.len);
}

test "a chain deeper than the rows go is all there" {
    var store: Store = .init();
    defer store.deinit();
    for (1..255) |i| {
        const id: u8 = @intCast(i);
        try testSpan(&store, id, id - 1, "s", .{ i, 500 - i }, "");
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree: Tree = try .init(arena.allocator(), &store);
    var deepest: u32 = 0;
    for (tree.rows, 1..) |row, i| {
        try testing.expectEqual(i, store.spans.items[row.span].id.span[7]);
        deepest = @max(deepest, row.depth);
    }
    try testing.expectEqual(max_depth - 1, deepest);
    var out: Io.Writer.Discarding = .init(&.{});
    try tree.write(&store, &out.writer);
}

test Duration {
    const cases = [_]struct { u64, []const u8 }{
        .{ 0, "0ns" },                   .{ 999, "999ns" },
        .{ 1000, "1.00µs" },
        .{ 12_345, "12.3µs" },
        .{ 999_499, "999µs" },
        .{ 999_500, "1.00ms" },          .{ 9_996_000, "10.0ms" },
        .{ 1_250_000_000, "1.25s" },     .{ 59_940_000_000, "59.9s" },
        .{ 59_950_000_000, "1m00s" },    .{ 123_000_000_000, "2m03s" },
        .{ 7_260_000_000_000, "2h01m" },
    };
    for (cases) |case| {
        var buffer: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{f}", .{Duration{ .ns = case[0] }});
        try testing.expectEqualStrings(case[1], text);
    }
    var buffer: [32]u8 = undefined;
    _ = try std.fmt.bufPrint(&buffer, "{f}", .{Duration{ .ns = std.math.maxInt(u64) }});
}

test clean {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const hostile = "a\x1b]0;x\x07\u{9b}2J\x7f\u{202e}b\tc\xff\xe2\x82";
    const cleaned = try clean(arena.allocator(), hostile);
    try testing.expectEqualStrings("a�]0;x��2J��b c���", cleaned);
}
