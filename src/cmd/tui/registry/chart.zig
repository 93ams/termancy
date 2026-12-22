//! Charts drawn with characters: a sparkline (`▁▃▅█`) for a series, horizontal bars for
//! labelled amounts with eighth-cell precision, line charts and scatter plots in braille
//! (2×4 dots a cell) with axes and a legend, and heatmaps in colored cells or shades.
//!
//! ```zig
//! try chart.sparkline(w, &.{ 1, 5, 3, 8 }, .{});           // ▁▅▃█
//! try chart.bars(w, &.{ .{ .label = "zig", .value = 42 } }, .{ .width = 20 });
//! try chart.plot(w, gpa, &.{.{ .name = "load", .ys = &.{ 1, 4, 2, 8 } }}, .{});
//! try chart.heatmap(w, &.{ &.{ 1, 2 }, &.{ 3, 4 } }, .{});
//! ```
//!
//! Colors are lowered to the `color` level the options give (`tui.capability`); with none,
//! line series are told apart by dashes, scatter series by markers, and heatmaps by shades.
//!
//! They are views, not programs: call them from a model's `view`.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

const ticks = [_][]const u8{ "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };
const eighths = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };

pub const SparklineOptions = struct {
    /// The value drawn as the lowest tick; null for the series' minimum.
    min: ?f64 = null,
    /// The value drawn as the highest tick; null for the series' maximum.
    max: ?f64 = null,
    /// Draw only the last this many values.
    width: ?usize = null,
    style: tui.Style = .{ .fg = .{ .indexed = 212 } },
};

/// One character per value, its height in proportion between `min` and `max`.
pub fn sparkline(w: *Writer, values: []const f64, options: SparklineOptions) Writer.Error!void {
    const shown = if (options.width) |n| values[values.len -| n..] else values;
    if (shown.len == 0) return;
    var low = options.min orelse shown[0];
    var high = options.max orelse shown[0];
    if (options.min == null) for (shown) |v| {
        low = @min(low, v);
    };
    if (options.max == null) for (shown) |v| {
        high = @max(high, v);
    };
    try options.style.writeSgr(w);
    for (shown) |v| {
        const span = high - low;
        const level: usize = if (span <= 0)
            (ticks.len - 1) / 2
        else
            @intFromFloat(@round(std.math.clamp((v - low) / span, 0, 1) * (ticks.len - 1)));
        try w.writeAll(ticks[level]);
    }
    if (options.style.hasSgr()) try w.writeAll(tui.ansi.reset);
}

/// One bar of `bars`.
pub const Bar = struct {
    label: []const u8,
    value: f64,
};

pub const BarsOptions = struct {
    /// Columns of the longest bar.
    width: usize = 40,
    /// The value a full-width bar stands for; null for the largest value.
    max: ?f64 = null,
    /// Write each value after its bar.
    show_values: bool = true,
    label: tui.Style = .{},
    bar: tui.Style = .{ .fg = .{ .indexed = 212 } },
    value: tui.Style = .{ .fg = .{ .indexed = 245 } },
};

/// A row per bar: the label (padded to the longest), the bar, and the value.
pub fn bars(w: *Writer, items: []const Bar, options: BarsOptions) Writer.Error!void {
    var label_width: usize = 0;
    var largest: f64 = 0;
    for (items) |item| {
        label_width = @max(label_width, tui.width.of(item.label));
        largest = @max(largest, item.value);
    }
    const max = options.max orelse largest;
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte('\n');
        try options.label.paint(w, item.label);
        try w.splatByteAll(' ', label_width - tui.width.of(item.label) + 1);
        const part = if (max <= 0) 0 else std.math.clamp(item.value / max, 0, 1);
        const cells = part * @as(f64, @floatFromInt(options.width));
        const whole: usize = @intFromFloat(@floor(cells));
        const eighth: usize = @intFromFloat(@floor((cells - @floor(cells)) * 8));
        try options.bar.writeSgr(w);
        try w.splatBytesAll("█", whole);
        try w.writeAll(eighths[eighth]);
        if (options.bar.hasSgr()) try w.writeAll(tui.ansi.reset);
        if (options.show_values) {
            try w.writeByte(' ');
            var buffer: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{d}", .{item.value}) catch "?";
            try options.value.paint(w, text);
        }
    }
}

/// A series of `plot`: y values, at x = 0, 1, 2, ... or at `xs`. Values that are not
/// finite are gaps.
pub const Series = struct {
    name: []const u8 = "",
    ys: []const f64,
    /// As long as `ys`; null for the indices.
    xs: ?[]const f64 = null,
    /// Null: the next of `palette`.
    style: ?tui.Style = null,
};

/// The series colors, in order, for series without a style.
pub const palette = [_]tui.Color{
    .{ .indexed = 212 }, .{ .indexed = 86 }, .{ .indexed = 220 }, .{ .indexed = 141 },
    .{ .indexed = 209 }, .{ .indexed = 75 },
};

/// What a series is drawn as without color: line patterns and scatter markers.
const dashes = [_][]const u8{ "──", "╌╌", "┈┈", "━━" };
const markers = [_][]const u8{ "•", "×", "+", "∘", "▪", "◆" };

/// The values an axis spans: null ends are the data's.
pub const Range = struct {
    min: ?f64 = null,
    max: ?f64 = null,
};

pub const PlotOptions = struct {
    kind: enum { line, scatter } = .line,
    /// Columns of the whole chart, labels included.
    width: usize = 60,
    /// Rows of the plot, without the axis and legend below it.
    height: usize = 10,
    x: Range = .{},
    y: Range = .{},
    /// Draw axes with ticks and labels.
    axes: bool = true,
    /// Labels on each axis, at least 2.
    y_ticks: usize = 3,
    x_ticks: usize = 3,
    /// A line naming the series below the chart, for series with names.
    legend: bool = true,
    color: tui.capability.Color = .truecolor,
    axis: tui.Style = .{ .fg = .{ .indexed = 245 } },
};

/// A line chart (or, with `.kind = .scatter`, a scatter plot) of `series` in braille dots:
/// each cell holds 2×4 dots, so a chart `width` columns wide has about twice that many
/// points across. Consecutive points of a line are joined.
pub fn plot(
    w: *Writer,
    gpa: std.mem.Allocator,
    series: []const Series,
    options: PlotOptions,
) (Writer.Error || std.mem.Allocator.Error)!void {
    if (options.height == 0 or options.width == 0) return;
    const height = options.height;
    const x_range = bounds(series, options.x, true);
    const y_range = bounds(series, options.y, false);
    const y_ticks = @min(@max(options.y_ticks, 2), height);

    // The y labels decide how much width the plot has.
    var labels: [16][16]u8 = undefined;
    var label_lens: [16]usize = undefined;
    var label_width: usize = 0;
    const shown_ticks = @min(y_ticks, labels.len);
    if (options.axes) for (0..shown_ticks) |i| {
        const v = y_range[1] - (y_range[1] - y_range[0]) * frac(i, shown_ticks - 1);
        const step = (y_range[1] - y_range[0]) / @as(f64, @floatFromInt(@max(shown_ticks, 2) - 1));
        const text = formatTick(&labels[i], v, step);
        label_lens[i] = text.len;
        label_width = @max(label_width, text.len);
    };
    const gutter = if (options.axes) label_width + 2 else 0;
    const width = @max(options.width -| gutter, 1);

    const grid = try Grid.init(gpa, width, height);
    defer grid.deinit(gpa);
    const mono = options.color == .none;
    for (series, 0..) |s, si| {
        var previous: ?[2]i64 = null;
        var dot: usize = 0;
        for (s.ys, 0..) |y, i| {
            const x = if (s.xs) |xs|
                (if (i < xs.len) xs[i] else std.math.nan(f64))
            else
                @as(f64, @floatFromInt(i));
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) {
                previous = null;
                continue;
            }
            const point = grid.dotOf(x, y, x_range, y_range);
            if (options.kind == .scatter) {
                if (mono) grid.mark(point, si) else grid.set(point, si);
            } else {
                // A segment starts where the last one ended, so it skips that dot.
                const from = previous orelse point;
                grid.line(from, point, si, if (mono) si else 0, &dot, previous != null);
            }
            previous = point;
        }
    }

    const axis = options.axis.lowered(options.color);
    var tick: usize = 0;
    for (0..height) |row| {
        if (row > 0) try w.writeByte('\n');
        if (options.axes) {
            const is_tick = tick < shown_ticks and
                row == @as(usize, @intFromFloat(@round(frac(tick, shown_ticks - 1) *
                    @as(f64, @floatFromInt(height - 1)))));
            if (is_tick) {
                try w.splatByteAll(' ', label_width - label_lens[tick]);
                try axis.paint(w, labels[tick][0..label_lens[tick]]);
                try axis.paint(w, " ┤");
                tick += 1;
            } else {
                try w.splatByteAll(' ', label_width + 1);
                try axis.paint(w, "│");
            }
        }
        try grid.writeRow(w, row, series, options.color);
    }
    if (options.axes) {
        const x_ticks = std.math.clamp(options.x_ticks, 2, @max(width, 2));
        try w.writeByte('\n');
        try w.splatByteAll(' ', label_width + 1);
        try axis.writeSgr(w);
        try w.writeAll("└");
        for (0..width) |col| {
            var on_tick = false;
            for (0..x_ticks) |i| {
                if (tickColumn(i, x_ticks, width) == col) on_tick = true;
            }
            try w.writeAll(if (on_tick) "┬" else "─");
        }
        if (axis.hasSgr()) try w.writeAll(tui.ansi.reset);
        // Labels centered under their ticks, the last flush with the end, none overlapping.
        try w.writeByte('\n');
        try w.splatByteAll(' ', gutter);
        var line: [256]u8 = undefined;
        const room = @min(width, line.len);
        @memset(line[0..room], ' ');
        var free_from: usize = 0;
        for (0..x_ticks) |i| {
            var buffer: [16]u8 = undefined;
            const v = x_range[0] + (x_range[1] - x_range[0]) * frac(i, x_ticks - 1);
            const step = (x_range[1] - x_range[0]) / @as(f64, @floatFromInt(x_ticks - 1));
            const text = formatTick(&buffer, v, step);
            if (text.len > room) continue;
            const center = tickColumn(i, x_ticks, width);
            const start = @min(center -| text.len / 2, room - text.len);
            if (start < free_from) continue;
            @memcpy(line[start..][0..text.len], text);
            free_from = start + text.len + 1;
        }
        try axis.paint(w, std.mem.trimEnd(u8, line[0..room], " "));
    }
    if (options.legend) try writeLegend(w, series, options, gutter);
}

/// `plot` as a scatter plot.
pub fn scatter(
    w: *Writer,
    gpa: std.mem.Allocator,
    series: []const Series,
    options: PlotOptions,
) (Writer.Error || std.mem.Allocator.Error)!void {
    var o = options;
    o.kind = .scatter;
    return plot(w, gpa, series, o);
}

fn seriesStyle(s: Series, index: usize, level: tui.capability.Color) tui.Style {
    const style = s.style orelse tui.Style{ .fg = palette[index % palette.len] };
    return style.lowered(level);
}

fn writeLegend(w: *Writer, series: []const Series, options: PlotOptions, indent: usize) !void {
    var any = false;
    for (series) |s| any = any or s.name.len > 0;
    if (!any) return;
    try w.writeByte('\n');
    try w.splatByteAll(' ', indent);
    var first = true;
    for (series, 0..) |s, i| {
        if (s.name.len == 0) continue;
        if (!first) try w.writeAll("  ");
        first = false;
        const sample = if (options.kind == .scatter)
            (if (options.color == .none) markers[i % markers.len] else "⠶")
        else if (options.color == .none) dashes[i % dashes.len] else "━━";
        try seriesStyle(s, i, options.color).paint(w, sample);
        try w.writeByte(' ');
        try w.writeAll(s.name);
    }
}

/// The low and high ends of the x (or y) values, widened when they are one value.
fn bounds(series: []const Series, range: Range, x: bool) [2]f64 {
    var low = range.min orelse std.math.inf(f64);
    var high = range.max orelse -std.math.inf(f64);
    if (range.min == null or range.max == null) for (series) |s| {
        for (s.ys, 0..) |y, i| {
            const v = if (!x) y else if (s.xs) |xs|
                (if (i < xs.len) xs[i] else continue)
            else
                @as(f64, @floatFromInt(i));
            if (!std.math.isFinite(v)) continue;
            if (range.min == null) low = @min(low, v);
            if (range.max == null) high = @max(high, v);
        }
    };
    if (!std.math.isFinite(low) or !std.math.isFinite(high)) return .{ 0, 1 };
    if (high <= low) {
        const pad = if (low == 0) 1 else @abs(low) / 10;
        return .{ low - pad, high + pad };
    }
    return .{ low, high };
}

fn frac(i: usize, n: usize) f64 {
    if (n == 0) return 0;
    return @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
}

fn tickColumn(i: usize, count: usize, width: usize) usize {
    return @intFromFloat(@round(frac(i, count - 1) * @as(f64, @floatFromInt(width - 1))));
}

/// `v` with as many decimals as a `step` between labels needs.
fn formatTick(buffer: []u8, v: f64, step: f64) []const u8 {
    const value = if (@abs(v) < 1e-9) 0 else v;
    const text = if (step >= 1)
        std.fmt.bufPrint(buffer, "{d:.0}", .{value})
    else if (step >= 0.1)
        std.fmt.bufPrint(buffer, "{d:.1}", .{value})
    else
        std.fmt.bufPrint(buffer, "{d:.2}", .{value});
    return text catch "?";
}

/// Braille cells: their dots, and which series last drew in each.
const Grid = struct {
    width: usize,
    height: usize,
    dots: []u8,
    owner: []u8,
    /// A scatter marker drawn over the cell when there is no color, or `nobody`.
    marker: []u8,

    const nobody = 0xff;

    fn init(gpa: std.mem.Allocator, width: usize, height: usize) !Grid {
        const n = width * height;
        const memory = try gpa.alloc(u8, n * 3);
        @memset(memory[0..n], 0);
        @memset(memory[n..], nobody);
        return .{
            .width = width,
            .height = height,
            .dots = memory[0..n],
            .owner = memory[n .. 2 * n],
            .marker = memory[2 * n ..],
        };
    }

    fn deinit(g: Grid, gpa: std.mem.Allocator) void {
        gpa.free(g.dots.ptr[0 .. g.dots.len * 3]);
    }

    /// The dot of a value, the top left dot (0, 0); outside the grid when the value is
    /// outside the ranges, bounded so lines to it stay short.
    fn dotOf(g: Grid, x: f64, y: f64, xr: [2]f64, yr: [2]f64) [2]i64 {
        const across: f64 = @floatFromInt(g.width * 2 - 1);
        const down: f64 = @floatFromInt(g.height * 4 - 1);
        const fx = std.math.clamp((x - xr[0]) / (xr[1] - xr[0]), -1, 2) * across;
        const fy = (1 - std.math.clamp((y - yr[0]) / (yr[1] - yr[0]), -1, 2)) * down;
        return .{ @intFromFloat(@round(fx)), @intFromFloat(@round(fy)) };
    }

    fn set(g: Grid, dot: [2]i64, series: usize) void {
        if (dot[0] < 0 or dot[1] < 0) return;
        const x: usize = @intCast(dot[0]);
        const y: usize = @intCast(dot[1]);
        if (x >= g.width * 2 or y >= g.height * 4) return;
        const cell = (y / 4) * g.width + x / 2;
        // Left column: dots 1, 2, 3, 7; right column: 4, 5, 6, 8 (bits 0-7).
        const bits = [2][4]u8{ .{ 0x01, 0x02, 0x04, 0x40 }, .{ 0x08, 0x10, 0x20, 0x80 } };
        g.dots[cell] |= bits[x % 2][y % 4];
        g.owner[cell] = @intCast(@min(series, nobody - 1));
    }

    fn mark(g: Grid, dot: [2]i64, series: usize) void {
        if (dot[0] < 0 or dot[1] < 0) return;
        const x: usize = @intCast(dot[0]);
        const y: usize = @intCast(dot[1]);
        if (x >= g.width * 2 or y >= g.height * 4) return;
        const cell = (y / 4) * g.width + x / 2;
        g.marker[cell] = @intCast(series % markers.len);
        g.owner[cell] = @intCast(@min(series, nobody - 1));
    }

    /// Dots from `a` to `b` (Bresenham), in the dash `pattern` (0 solid, 1 dashed, 2
    /// dotted, 3 solid), counting dots along the series in `count`.
    fn line(
        g: Grid,
        a: [2]i64,
        b: [2]i64,
        series: usize,
        pattern: usize,
        count: *usize,
        skip_start: bool,
    ) void {
        const dx: i64 = @intCast(@abs(b[0] - a[0]));
        const dy: i64 = -@as(i64, @intCast(@abs(b[1] - a[1])));
        const sx: i64 = if (a[0] < b[0]) 1 else -1;
        const sy: i64 = if (a[1] < b[1]) 1 else -1;
        var err = dx + dy;
        var p = a;
        var skip = skip_start;
        while (true) : (skip = false) {
            const shown = switch (pattern % dashes.len) {
                1 => count.* % 4 < 2,
                2 => count.* % 3 == 0,
                else => true,
            };
            if (!skip) {
                if (shown) g.set(p, series);
                count.* += 1;
            }
            if (p[0] == b[0] and p[1] == b[1]) break;
            const e2 = 2 * err;
            if (e2 >= dy) {
                err += dy;
                p[0] += sx;
            }
            if (e2 <= dx) {
                err += dx;
                p[1] += sy;
            }
        }
    }

    fn writeRow(
        g: Grid,
        w: *Writer,
        row: usize,
        series: []const Series,
        level: tui.capability.Color,
    ) Writer.Error!void {
        var current: u8 = nobody;
        for (0..g.width) |col| {
            const cell = row * g.width + col;
            const owner = g.owner[cell];
            if (owner != current and level != .none) {
                if (current != nobody) try w.writeAll(tui.ansi.reset);
                current = nobody;
                if (owner != nobody and owner < series.len) {
                    try seriesStyle(series[owner], owner, level).writeSgr(w);
                    current = owner;
                }
            }
            if (g.marker[cell] != nobody) {
                try w.writeAll(markers[g.marker[cell]]);
            } else if (g.dots[cell] == 0) {
                try w.writeByte(' ');
            } else {
                var buffer: [3]u8 = undefined;
                _ = std.unicode.utf8Encode(0x2800 + @as(u21, g.dots[cell]), &buffer) catch
                    unreachable;
                try w.writeAll(&buffer);
            }
        }
        if (current != nobody) try w.writeAll(tui.ansi.reset);
    }
};

pub const HeatmapOptions = struct {
    /// Columns a value takes; 2 makes cells about square.
    cell_width: usize = 2,
    /// The values at the ends of `colors`; null for the data's.
    min: ?f64 = null,
    max: ?f64 = null,
    /// Colors from the lowest value to the highest, blended in Oklab.
    colors: []const tui.Color = &.{ .hex(0x2b1e4a), .hex(0xc2407e), .hex(0xffd166) },
    /// Labels at the start of each row, padded to the longest.
    row_labels: []const []const u8 = &.{},
    /// A scale below the map, from the lowest value to the highest.
    legend: bool = true,
    color: tui.capability.Color = .truecolor,
    label: tui.Style = .{ .fg = .{ .indexed = 245 } },
};

/// Shades from low to high, for heatmaps without color.
const shades = [_][]const u8{ " ", "░", "▒", "▓", "█" };

/// A heatmap of `rows` of values: each value a cell colored along `colors` by where it
/// falls between `min` and `max`, or shaded `░▒▓█` without color. Values that are not
/// finite are blank.
pub fn heatmap(w: *Writer, rows: []const []const f64, options: HeatmapOptions) Writer.Error!void {
    var low = options.min orelse std.math.inf(f64);
    var high = options.max orelse -std.math.inf(f64);
    for (rows) |row| for (row) |v| {
        if (!std.math.isFinite(v)) continue;
        if (options.min == null) low = @min(low, v);
        if (options.max == null) high = @max(high, v);
    };
    if (!std.math.isFinite(low) or !std.math.isFinite(high)) {
        low = 0;
        high = 1;
    }
    var label_width: usize = 0;
    for (options.row_labels) |l| label_width = @max(label_width, tui.width.of(l));
    const indent = if (label_width > 0) label_width + 1 else 0;
    for (rows, 0..) |row, r| {
        if (r > 0) try w.writeByte('\n');
        if (label_width > 0) {
            const l = if (r < options.row_labels.len) options.row_labels[r] else "";
            try options.label.lowered(options.color).paint(w, l);
            try w.splatByteAll(' ', label_width - tui.width.of(l) + 1);
        }
        for (row) |v| {
            const t: ?f64 = if (!std.math.isFinite(v))
                null
            else if (high <= low)
                0.5
            else
                std.math.clamp((v - low) / (high - low), 0, 1);
            try heatCell(w, t, options);
        }
    }
    if (!options.legend) return;
    // The scale: the low value, ten steps, the high value.
    try w.writeByte('\n');
    try w.splatByteAll(' ', indent);
    var buffer: [16]u8 = undefined;
    const label = options.label.lowered(options.color);
    try label.paint(w, formatTick(&buffer, low, high - low));
    try w.writeByte(' ');
    var one = options;
    one.cell_width = 1;
    for (0..10) |i| try heatCell(w, frac(i, 9), one);
    try w.writeByte(' ');
    try label.paint(w, formatTick(&buffer, high, high - low));
}

fn heatCell(w: *Writer, t: ?f64, options: HeatmapOptions) Writer.Error!void {
    const n = @max(options.cell_width, 1);
    const k = t orelse return w.splatByteAll(' ', n);
    if (options.color == .none or options.colors.len == 0) {
        const shade = shades[@intFromFloat(@round(k * (shades.len - 1)))];
        for (0..n) |_| try w.writeAll(shade);
        return;
    }
    const color = tui.Color.along(options.colors, @floatCast(k));
    const style: tui.Style = .{ .bg = color };
    try style.lowered(options.color).writeSgr(w);
    try w.splatByteAll(' ', n);
    try w.writeAll(tui.ansi.reset);
}

const testing = std.testing;

fn expectChart(expected: []const u8, comptime f: anytype, args: anytype) !void {
    var buffer: [512]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try @call(.auto, f, .{&w} ++ args);
    try testing.expectEqualStrings(expected, w.buffered());
}

test sparkline {
    try expectChart(
        "▁▅▃█",
        sparkline,
        .{ &[_]f64{ 1, 5, 3, 8 }, SparklineOptions{ .style = .{} } },
    );
    try expectChart("▄▄", sparkline, .{ &[_]f64{ 2, 2 }, SparklineOptions{ .style = .{} } });
    try expectChart("▃█", sparkline, .{ &[_]f64{ 1, 3, 10 }, SparklineOptions{
        .style = .{},
        .width = 2,
        .min = 0,
    } });
    try expectChart("", sparkline, .{ &[_]f64{}, SparklineOptions{} });
}

test bars {
    const plain: BarsOptions = .{ .width = 4, .bar = .{}, .value = .{} };
    try expectChart("zig  ████ 8\nc    ██ 4\nrust ▉ 1.75", bars, .{
        &[_]Bar{
            .{ .label = "zig", .value = 8 },
            .{ .label = "c", .value = 4 },
            .{ .label = "rust", .value = 1.75 },
        },
        plain,
    });
    var no_values = plain;
    no_values.show_values = false;
    no_values.max = 10;
    try expectChart("a ██▍", bars, .{ &[_]Bar{.{ .label = "a", .value = 6 }}, no_values });
}

fn expectPlot(expected: []const u8, series: []const Series, options: PlotOptions) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try plot(&out.writer, testing.allocator, series, options);
    try testing.expectEqualStrings(expected, out.written());
}

test "braille dots: one each" {
    // The eight dots of a cell, one point at a time.
    const cases = [_]struct { f64, f64, []const u8 }{
        .{ 0, 3, "⠁" },
        .{ 0, 2, "⠂" },
        .{ 0, 1, "⠄" },
        .{ 0, 0, "⡀" },
        .{ 1, 3, "⠈" },
        .{ 1, 2, "⠐" },
        .{ 1, 1, "⠠" },
        .{ 1, 0, "⢀" },
    };
    for (cases) |c| {
        try expectPlot(c[2], &.{.{ .xs = &.{c[0]}, .ys = &.{c[1]} }}, .{
            .width = 1,
            .height = 1,
            .axes = false,
            .x = .{ .min = 0, .max = 1 },
            .y = .{ .min = 0, .max = 3 },
            .color = .none,
        });
    }
}

test "a line chart with axes and a legend" {
    try expectPlot("8 ┤        ⡠⠊\n" ++
        "  │      ⡠⠊  \n" ++
        "4 ┤    ⣀⠜    \n" ++
        "  │  ⡠⠊      \n" ++
        "0 ┤⡠⠊        \n" ++
        "  └┬────┬───┬\n" ++
        "   0    4   8\n" ++
        "   ── up", &.{.{ .name = "up", .ys = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 } }}, .{
        .width = 13,
        .height = 5,
        .color = .none,
    });
}

test "series apart: colors, dashes, gaps, fixed ranges" {
    // Two series in color: each cell in its series' color.
    try expectPlot(
        "\x1b[38;5;212m⠉⠉\x1b[0m\n\x1b[38;5;86m⣀⣀\x1b[0m",
        &.{ .{ .ys = &.{ 1, 1, 1, 1 } }, .{ .ys = &.{ 0, 0, 0, 0 } } },
        .{ .width = 2, .height = 2, .axes = false, .legend = false, .color = .ansi256 },
    );
    // Without color the second is dashed, and the legend says which is which.
    try expectPlot(
        "⠉⠉⠉⠉\n⣀ ⣀ \n── a  ╌╌ b",
        &.{
            .{ .name = "a", .ys = &.{ 1, 1, 1, 1, 1, 1, 1, 1 } },
            .{ .name = "b", .ys = &.{ 0, 0, 0, 0, 0, 0, 0, 0 } },
        },
        .{ .width = 4, .height = 2, .axes = false, .color = .none },
    );
    // A gap breaks the line; values beyond a fixed range are cut off.
    try expectPlot("⠤⠠⠇", &.{.{ .ys = &.{ 5, 5, std.math.nan(f64), 5, 5, 99 } }}, .{
        .width = 3,
        .height = 1,
        .axes = false,
        .x = .{ .max = 5 },
        .y = .{ .min = 0, .max = 10 },
        .color = .none,
    });
    try expectPlot("", &.{}, .{ .width = 0, .height = 0, .axes = false, .color = .none });
    // Narrower than its labels, or empty: still a chart, never a crash.
    var sink: Writer.Discarding = .init(&.{});
    try plot(&sink.writer, testing.allocator, &.{.{ .ys = &.{ 1e9, -1e9 } }}, .{ .width = 2 });
    try plot(&sink.writer, testing.allocator, &.{.{ .ys = &.{} }}, .{});
}

test "a scatter plot without color marks each series" {
    try expectPlot(
        \\×  •
        \\•  ×
        \\• a  × b
    , &.{
        .{ .name = "a", .xs = &.{ 0, 1 }, .ys = &.{ 0, 1 } },
        .{ .name = "b", .xs = &.{ 0, 1 }, .ys = &.{ 1, 0 } },
    }, .{ .kind = .scatter, .width = 4, .height = 2, .axes = false, .color = .none });
}

test heatmap {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try heatmap(&out.writer, &.{ &.{ 0, 1, 2 }, &.{ 4, std.math.nan(f64), 3 } }, .{
        .row_labels = &.{ "mon", "tue" },
        .color = .none,
    });
    try testing.expectEqualStrings(
        \\mon   ░░▒▒
        \\tue ██  ▓▓
        \\    0   ░░▒▒▓▓██ 4
    , out.written());
    out.clearRetainingCapacity();
    try heatmap(&out.writer, &.{&.{ 0, 1 }}, .{
        .cell_width = 1,
        .legend = false,
        .colors = &.{ .hex(0x000000), .hex(0xffffff) },
    });
    try testing.expectEqualStrings(
        "\x1b[48;2;0;0;0m \x1b[0m\x1b[48;2;255;255;255m \x1b[0m",
        out.written(),
    );
}
