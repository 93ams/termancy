//! A program's numbers, sent to an OpenTelemetry collector: counters, sums that go up and
//! down, last values, and histograms, each split by attributes.
//!
//! ```zig
//! const config = try otlp.Config.fromEnviron(arena, environ, .metrics, "my-app");
//! var metrics: otlp.Metrics = .init(gpa, config);
//! defer metrics.deinit();
//!
//! const requests: otlp.Metrics.Metric = .{ .name = "http.requests", .kind = .counter };
//! metrics.record(io, requests, 1, &.{.{ .key = "status", .value = .{ .int = 200 } }});
//!
//! metrics.flush(&client, .fromSeconds(5)) catch {}; // now and then, and before exiting
//! ```
//!
//! What is kept is a number (or a histogram) per metric and set of attributes, however often
//! it is recorded; `flush` sends them all as they are. Sums and histograms are cumulative,
//! counted from the first `record`, the protocol's default: so a `flush` that failed loses
//! nothing, for the next one says it again, and one that arrives twice counts once. Of a
//! program that runs at the same time as itself, or often and briefly, a collector can tell
//! the runs apart only by an attribute such as `service.instance.id`, which goes in
//! `Config.resource` (or `OTEL_RESOURCE_ATTRIBUTES`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = @import("../log.zig");
const otlp = @import("../otlp.zig");

const Metrics = @This();

/// Sends the metrics. Its `retry` can be set; its `dropped` counts the metrics a collector
/// refused and what `record` could not take.
exporter: otlp.Exporter,
/// The most sets of attributes kept for one metric. What is recorded with others after that
/// goes to one with the attribute `otel.metric.overflow`, so nothing is lost but the detail.
max_series: usize = 2000,
/// By name, under `exporter.mutex`.
families: std.StringArrayHashMapUnmanaged(Family) = .empty,
/// The attributes of the measurement being recorded.
scratch: Io.Writer.Allocating,

/// What is measured. Usually a constant; its strings and bounds are borrowed until `deinit`.
pub const Metric = struct {
    /// Such as `http.server.request.duration`. One name is one metric: the first `record`
    /// decides its kind, unit, and bounds.
    name: []const u8,
    kind: Kind,
    /// In UCUM's spelling: `s`, `By`, `{request}`.
    unit: []const u8 = "",
    description: []const u8 = "",
    /// Where a histogram's buckets end, each included in its bucket; finite, and increasing.
    /// One more bucket holds what is larger. These suit milliseconds.
    bounds: []const f64 = &default_bounds,

    pub const Kind = enum {
        /// Adds what is recorded, which is never negative.
        counter,
        /// Adds what is recorded, such as 1 as a job starts and -1 as it ends.
        up_down_counter,
        /// Keeps the last value.
        gauge,
        /// Counts the values, never negative, by how large they are.
        histogram,
    };

    /// The specification's.
    pub const default_bounds = [_]f64{
        0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000,
    };
};

const Family = struct {
    metric: Metric,
    /// By the attributes, as the JSON that is sent.
    series: std.StringArrayHashMapUnmanaged(Series) = .empty,
};

const Series = struct {
    /// When it was first recorded.
    start: Io.Timestamp,
    /// The sum, or the last value.
    // shortcut: whole numbers are exact up to 2^53; keep an i64 beside it if one counts more.
    value: f64 = 0,
    count: u64 = 0,
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),
    /// A histogram's, one more than its bounds.
    buckets: []u64 = &.{},
};

/// `config` is for `.metrics`; null: nothing is kept, and nothing sent.
pub fn init(gpa: Allocator, config: ?otlp.Config) Metrics {
    if (config) |c| std.debug.assert(c.signal == otlp.Signal.metrics);
    var exporter: otlp.Exporter = .init(gpa, config);
    // `max_series` bounds them.
    exporter.max_bytes = std.math.maxInt(usize);
    return .{ .exporter = exporter, .scratch = .init(gpa) };
}

/// Forgets what was not sent.
pub fn deinit(metrics: *Metrics) void {
    const gpa = metrics.scratch.allocator;
    for (metrics.families.values()) |*family| {
        for (family.series.keys(), family.series.values()) |key, series| {
            gpa.free(key);
            gpa.free(series.buckets);
        }
        family.series.deinit(gpa);
    }
    metrics.families.deinit(gpa);
    metrics.scratch.deinit();
    metrics.exporter.deinit();
    metrics.* = undefined;
}

/// Records `value` of `metric`, as its kind takes it, for these `attributes`, whose order
/// does not matter. May be called from several tasks. It cannot fail: a value that is not
/// finite, or negative where it must not be, is dropped, as is any when out of memory.
pub fn record(
    metrics: *Metrics,
    io: Io,
    metric: Metric,
    value: f64,
    attributes: []const log.Field,
) void {
    if (metrics.exporter.config == null) return;
    const now = Io.Clock.real.now(io);
    metrics.exporter.mutex.lockUncancelable(io);
    defer metrics.exporter.mutex.unlock(io);
    const series = metrics.seriesOf(metric, value, attributes, now) catch {
        _ = metrics.exporter.dropped.fetchAdd(1, .monotonic);
        return;
    };
    if (metric.kind == .gauge) {
        series.value = value;
        return;
    }
    series.value += value;
    if (metric.kind != .histogram) return;
    series.count += 1;
    series.min = @min(series.min, value);
    series.max = @max(series.max, value);
    series.buckets[std.sort.lowerBound(f64, metric.bounds, value, order)] += 1;
}

fn order(value: f64, bound: f64) std.math.Order {
    return std.math.order(value, bound);
}

/// The numbers `value` goes to, made when they are the first.
fn seriesOf(
    metrics: *Metrics,
    metric: Metric,
    value: f64,
    attributes: []const log.Field,
    now: Io.Timestamp,
) error{ OutOfMemory, WriteFailed, InvalidValue, OtherMetric }!*Series {
    if (!std.math.isFinite(value)) return error.InvalidValue;
    if (value < 0 and (metric.kind == .counter or metric.kind == .histogram))
        return error.InvalidValue;
    const gpa = metrics.scratch.allocator;
    const found = try metrics.families.getOrPut(gpa, metric.name);
    if (!found.found_existing) found.value_ptr.* = .{ .metric = metric };
    const family = found.value_ptr;
    if (family.metric.kind != metric.kind or
        !std.mem.eql(f64, family.metric.bounds, metric.bounds)) return error.OtherMetric;

    metrics.scratch.clearRetainingCapacity();
    try writeSorted(&metrics.scratch.writer, attributes);
    if (family.series.getPtr(metrics.scratch.written())) |series| return series;
    if (family.series.count() >= metrics.max_series) {
        metrics.scratch.clearRetainingCapacity();
        const overflow: log.Field = .{
            .key = "otel.metric.overflow",
            .value = .{ .boolean = true },
        };
        try otlp.writeAttribute(&metrics.scratch.writer, overflow);
        if (family.series.getPtr(metrics.scratch.written())) |series| return series;
    }
    const buckets = try gpa.alloc(u64, if (metric.kind == .histogram) metric.bounds.len + 1 else 0);
    errdefer gpa.free(buckets);
    @memset(buckets, 0);
    const key = try gpa.dupe(u8, metrics.scratch.written());
    errdefer gpa.free(key);
    try family.series.put(gpa, key, .{ .start = now, .buckets = buckets });
    return family.series.getPtr(key).?;
}

/// Writes `attributes` in the order of their keys; of a key given twice, the last counts.
fn writeSorted(w: *Io.Writer, attributes: []const log.Field) Io.Writer.Error!void {
    var last: ?[]const u8 = null;
    while (true) {
        var next: ?log.Field = null;
        for (attributes) |attribute| {
            if (last) |key| if (!std.mem.lessThan(u8, key, attribute.key)) continue;
            if (next) |n| if (std.mem.lessThan(u8, n.key, attribute.key)) continue;
            next = attribute;
        }
        const attribute = next orelse return;
        if (last != null) try w.writeByte(',');
        try otlp.writeAttribute(w, attribute);
        last = attribute.key;
    }
}

/// Sends every metric as it is now, if any was recorded, as `Exporter.flush` sends spans: it
/// tries again within `timeout`, and what fails is sent anew by the next `flush`. Needs an
/// `Io` with concurrency.
pub fn flush(
    metrics: *Metrics,
    client: *std.http.Client,
    timeout: Io.Duration,
) otlp.Exporter.FlushError!void {
    const io = client.io;
    if (metrics.exporter.config == null) return;
    {
        try metrics.exporter.mutex.lock(io);
        defer metrics.exporter.mutex.unlock(io);
        // What an earlier `flush` could not send is out of date.
        const records = &metrics.exporter.records;
        records.clearRetainingCapacity();
        const now = Io.Clock.real.now(io);
        for (metrics.families.values(), 0..) |*family, i| {
            if (i > 0) records.writer.writeAll(otlp.Exporter.separator) catch
                return error.OutOfMemory;
            writeFamily(&records.writer, family, now) catch return error.OutOfMemory;
        }
    }
    return metrics.exporter.flush(client, timeout);
}

/// A `Metric` in OTLP's JSON.
fn writeFamily(w: *Io.Writer, family: *const Family, now: Io.Timestamp) Io.Writer.Error!void {
    const metric = family.metric;
    try w.writeAll("{\"name\":");
    try otlp.writeString(w, metric.name);
    if (metric.description.len > 0) {
        try w.writeAll(",\"description\":");
        try otlp.writeString(w, metric.description);
    }
    if (metric.unit.len > 0) {
        try w.writeAll(",\"unit\":");
        try otlp.writeString(w, metric.unit);
    }
    // Temporality 2 is cumulative.
    try w.writeAll(switch (metric.kind) {
        .counter => ",\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":true",
        .up_down_counter => ",\"sum\":{\"aggregationTemporality\":2",
        .gauge => ",\"gauge\":{",
        .histogram => ",\"histogram\":{\"aggregationTemporality\":2",
    });
    try w.writeAll(if (metric.kind == .gauge) "\"dataPoints\":[" else ",\"dataPoints\":[");
    for (family.series.keys(), family.series.values(), 0..) |attributes, series, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"attributes\":[{s}],\"timeUnixNano\":\"{d}\"", .{
            attributes, @max(now.nanoseconds, series.start.nanoseconds),
        });
        if (metric.kind != .gauge)
            try w.print(",\"startTimeUnixNano\":\"{d}\"", .{series.start.nanoseconds});
        if (metric.kind == .histogram)
            try writeHistogram(w, metric.bounds, series)
        else
            try writeNumber(w, "asDouble", series.value);
        try w.writeByte('}');
    }
    try w.writeAll("]}}");
}

fn writeHistogram(w: *Io.Writer, bounds: []const f64, series: Series) Io.Writer.Error!void {
    try w.print(",\"count\":\"{d}\"", .{series.count});
    try writeNumber(w, "sum", series.value);
    try writeNumber(w, "min", series.min);
    try writeNumber(w, "max", series.max);
    // Buckets come with bounds, or not at all.
    if (bounds.len == 0) return;
    try w.writeAll(",\"bucketCounts\":[");
    for (series.buckets, 0..) |count, i| {
        try w.print("{s}\"{d}\"", .{ if (i > 0) "," else "", count });
    }
    try w.writeAll("],\"explicitBounds\":[");
    for (bounds, 0..) |bound, i| try w.print("{s}{e}", .{ if (i > 0) "," else "", bound });
    try w.writeByte(']');
}

/// A field; a sum may have grown past what is finite, which protobuf's JSON spells out.
fn writeNumber(w: *Io.Writer, name: []const u8, value: f64) Io.Writer.Error!void {
    try w.print(",\"{s}\":", .{name});
    try otlp.writeDouble(w, value);
}

const testing = std.testing;
const Collector = @import("Collector.zig");

/// A collector that is never asked.
const nowhere: otlp.Config = .{ .signal = .metrics, .url = "", .service = "app" };

fn attr(key: []const u8, value: log.Field.Value) log.Field {
    return .{ .key = key, .value = value };
}

fn expectFamily(metrics: *Metrics, name: []const u8, expected: []const u8) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const family = metrics.families.getPtr(name) orelse return error.Missing;
    for (family.series.values()) |*series| series.start = .fromNanoseconds(5);
    try writeFamily(&out.writer, family, .fromNanoseconds(9));
    try testing.expectEqualStrings(expected, out.written());
}

test "sums, a last value, and a histogram, as the protocol spells them" {
    const io = testing.io;
    var metrics: Metrics = .init(testing.allocator, nowhere);
    defer metrics.deinit();

    const sent: Metric = .{
        .name = "sent",
        .kind = .counter,
        .unit = "By",
        .description = "\"x\"",
    };
    metrics.record(io, sent, 1.5, &.{ attr("b", .{ .boolean = true }), attr("a", .{ .int = 1 }) });
    // The same attributes in another order, one of them given twice.
    metrics.record(io, sent, 2, &.{
        attr("a", .{ .int = 7 }), attr("a", .{ .int = 1 }), attr("b", .{ .boolean = true }),
    });
    metrics.record(io, sent, 4, &.{});
    for ([_]f64{ -1, std.math.nan(f64), std.math.inf(f64) }) |bad| {
        metrics.record(io, sent, bad, &.{});
    }
    metrics.record(io, .{ .name = "sent", .kind = .gauge }, 1, &.{});
    try testing.expectEqual(4, metrics.exporter.dropped.load(.monotonic));
    try expectFamily(&metrics, "sent",
        \\{"name":"sent","description":"\"x\"","unit":"By",
    ++
        \\"sum":{"aggregationTemporality":2,"isMonotonic":true,"dataPoints":[
    ++
        \\{"attributes":[{"key":"a","value":{"intValue":"1"}},
    ++
        \\{"key":"b","value":{"boolValue":true}}],
    ++
        \\"timeUnixNano":"9","startTimeUnixNano":"5","asDouble":3.5e0},
    ++
        \\{"attributes":[],"timeUnixNano":"9","startTimeUnixNano":"5","asDouble":4e0}]}}
    );

    const jobs: Metric = .{ .name = "jobs", .kind = .up_down_counter };
    for ([_]f64{ 1, 1, 1, -1, -4 }) |delta| metrics.record(io, jobs, delta, &.{});
    try expectFamily(&metrics, "jobs",
        \\{"name":"jobs","sum":{"aggregationTemporality":2,"dataPoints":[
    ++
        \\{"attributes":[],"timeUnixNano":"9","startTimeUnixNano":"5","asDouble":-2e0}]}}
    );

    const heat: Metric = .{ .name = "heat", .kind = .gauge };
    for ([_]f64{ 20, -3 }) |value| metrics.record(io, heat, value, &.{});
    try expectFamily(&metrics, "heat",
        \\{"name":"heat","gauge":{"dataPoints":[
    ++
        \\{"attributes":[],"timeUnixNano":"9","asDouble":-3e0}]}}
    );

    // A bucket holds its upper bound.
    const took: Metric = .{ .name = "took", .kind = .histogram, .bounds = &.{ 1, 2.5 } };
    for ([_]f64{ 0, 1, 1.25, 2.5, 2.75, 100 }) |value| metrics.record(io, took, value, &.{});
    try expectFamily(&metrics, "took",
        \\{"name":"took","histogram":{"aggregationTemporality":2,"dataPoints":[
    ++
        \\{"attributes":[],"timeUnixNano":"9","startTimeUnixNano":"5","count":"6","sum":1.075e2,
    ++
        \\"min":0e0,"max":1e2,"bucketCounts":["2","2","2"],"explicitBounds":[1e0,2.5e0]}]}}
    );
}

test "too many sets of attributes go to one, and nothing is lost" {
    const io = testing.io;
    var metrics: Metrics = .init(testing.allocator, nowhere);
    defer metrics.deinit();
    metrics.max_series = 3;
    const hits: Metric = .{ .name = "hits", .kind = .counter };
    for (0..2) |_| for (0..10) |i|
        metrics.record(io, hits, 1, &.{attr("user", .{ .int = @intCast(i) })});
    const series = metrics.families.getPtr("hits").?.series;
    try testing.expectEqual(4, series.count());
    for (series.values(), [_]f64{ 2, 2, 2, 14 }) |s, sum| try testing.expectEqual(sum, s.value);
    try testing.expectEqualStrings(
        \\{"key":"otel.metric.overflow","value":{"boolValue":true}}
    , series.keys()[3]);
    try testing.expectEqual(0, metrics.exporter.dropped.load(.monotonic));
}

test "several tasks count into one sum" {
    const io = testing.io;
    var metrics: Metrics = .init(testing.allocator, nowhere);
    defer metrics.deinit();
    const hits: Metric = .{ .name = "hits", .kind = .counter };
    const Task = struct {
        fn run(m: *Metrics, i: i64) void {
            const odd = attr("odd", .{ .int = @mod(i, 2) });
            for (0..1000) |_| m.record(testing.io, hits, 1, &.{odd});
        }
    };
    var group: Io.Group = .init;
    for (0..4) |i| try group.concurrent(io, Task.run, .{ &metrics, @as(i64, @intCast(i)) });
    try group.await(io);
    for (metrics.families.getPtr("hits").?.series.values()) |s|
        try testing.expectEqual(2000, s.value);
}

test "a flush that fails loses nothing, and the next one sends each metric once" {
    const io = testing.io;
    var collector: Collector = try .listen(io, &.{
        .{ .status = .service_unavailable },
        .{ .status = .ok },
        .{ .status = .ok },
    });
    defer collector.listener.deinit(io);
    var url: [64]u8 = undefined;
    var metrics: Metrics = .init(testing.allocator, try collector.config(&url, .metrics));
    defer metrics.deinit();
    metrics.exporter.retry = .{ .attempts = 1 };
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var serving = try io.concurrent(Collector.serve, .{ &collector, io });
    defer serving.cancel(io);

    const timeout: Io.Duration = .fromSeconds(10);
    try metrics.flush(&client, timeout); // nothing yet
    try testing.expectEqual(0, collector.requests);
    const hits: Metric = .{ .name = "hits", .kind = .counter };
    metrics.record(io, hits, 1, &.{});
    try testing.expectError(error.Unavailable, metrics.flush(&client, timeout));
    for ([_]f64{ 2, 0 }) |more| {
        metrics.record(io, hits, more, &.{});
        try metrics.flush(&client, timeout);
        const body = collector.body[0..collector.body_len];
        try testing.expectStringStartsWith(body, "{\"resourceMetrics\":[{\"resource\":");
        try testing.expectEqual(1, std.mem.count(u8, body, "\"name\":\"hits\""));
        try testing.expect(std.mem.indexOf(u8, body, "\"asDouble\":3e0") != null);
    }
    try testing.expectEqual(3, collector.requests);
    try testing.expectEqual(0, metrics.exporter.dropped.load(.monotonic));
}

test "without memory a value is dropped, and without a collector none is kept" {
    const hits: Metric = .{ .name = "hits", .kind = .histogram };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var metrics: Metrics = .init(gpa, nowhere);
            defer metrics.deinit();
            metrics.record(testing.io, hits, 1, &.{attr("a", .{ .string = "b" })});
            if (metrics.exporter.dropped.load(.monotonic) > 0) return error.OutOfMemory;
        }
    }.run, .{});
    var off: Metrics = .init(testing.allocator, null);
    defer off.deinit();
    off.record(testing.io, hits, 1, &.{});
    try testing.expectEqual(0, off.families.count());
}
