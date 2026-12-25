//! Choose a color: from the 16 ANSI colors, the 256 of the xterm palette, or any 24-bit
//! color by hue, saturation, and value or as typed hex digits.
//!
//! ```zig
//! var picker: ColorPicker = .{ .level = capability.color }; // what the terminal shows
//! if (try tui.run(gpa, io, &picker, .{ .environ = environ }) != 0) return;
//! if (picker.status == .submitted) use(picker.color);
//! ```
//!
//! Keys (`keys`): tab and shift+tab switch between the palettes and RGB; on a palette the
//! arrows (h/j/k/l) move; in RGB, up/down choose hue, saturation, value, or the hex digits,
//! left/right change the one chosen (pgup/pgdown ten times as much), and on the hex row
//! hex digits are typed and backspace erases one; enter chooses; esc cancels. With the
//! mouse, a click on a tab switches to it, on a swatch takes its color, on a bar sets it
//! there. On a narrow terminal the palettes' rows break into shorter ones and the bars
//! shrink; on a low one, the rows around the highlighted color show.
//!
//! The terminal's colors (`level`, from `tui.capability`) decide which views there are:
//! RGB only with truecolor, the 256 with at least that many, and without colors the 16 are
//! numbered instead of shown. Asked plainly, a color is typed: `#rrggbb`, `#rgb`, a palette
//! number, or a name (`red`, `bright-blue`).

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;
const Rgb = tui.Color.Rgb;

pub const Status = enum { active, submitted, canceled };

const ColorPicker = @This();

/// The color chosen, or highlighted while active.
color: tui.Color = .{ .basic = 1 },
/// What the terminal shows; the views it cannot show are left out.
level: tui.capability.Color = .truecolor,
view_mode: Mode = .basic,
/// A line above the picker; none when empty.
header: []const u8 = "",
/// The RGB view's hue (0 to 360), saturation, and value (0 to 100).
hsv: Hsv = .{ .h = 0, .s = 100, .v = 80 },
/// The RGB view's row: 0 hue, 1 saturation, 2 value, 3 the hex digits.
row: u2 = 0,
/// The hex digits typed so far.
hex: [6]u8 = undefined,
hex_len: u3 = 0,
/// Cells of each RGB bar; fewer where the terminal has no room for them.
bar_width: usize = 36,
/// The terminal's size, from the last resize.
screen: ?tui.layout.Size = null,
status: Status = .active,
keys: tui.Keymap(Action) = default_keys,
/// The zones of the tabs (index the `Mode`), the swatches (the palette number), and the
/// bars (0 hue, 1 saturation, 2 value).
tab_zone: u32 = tui.zone.id("colorpicker.tab"),
swatch_zone: u32 = tui.zone.id("colorpicker.swatch"),
bar_zone: u32 = tui.zone.id("colorpicker.bar"),
styles: Styles = .{},
messages: *const tui.Messages = &.english,

pub const Mode = enum { basic, ansi256, rgb };

pub const Hsv = struct { h: f32, s: f32, v: f32 };

pub const Action = enum {
    next_view,
    previous_view,
    left,
    right,
    up,
    down,
    more,
    less,
    choose,
    cancel,
};

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"tab"}, .action = .next_view, .help = "view" },
    .{ .keys = &.{"shift+tab"}, .action = .previous_view },
    .{ .keys = &.{ "left", "h" }, .action = .left, .help = "move", .label = "←↓↑→" },
    .{ .keys = &.{ "right", "l" }, .action = .right },
    .{ .keys = &.{ "up", "k" }, .action = .up },
    .{ .keys = &.{ "down", "j" }, .action = .down },
    .{ .keys = &.{"pgup"}, .action = .more },
    .{ .keys = &.{"pgdown"}, .action = .less },
    .{ .keys = &.{"enter"}, .action = .choose, .help = "choose" },
    .{ .keys = &.{"esc"}, .action = .cancel, .help = "cancel" },
} };

pub const Styles = struct {
    header: tui.Style = tui.Theme.default.title,
    tab: tui.Style = tui.Theme.default.muted,
    active_tab: tui.Style = tui.Theme.default.selected,
    label: tui.Style = tui.Theme.default.muted,
    focused_label: tui.Style = tui.Theme.default.selected,
    value: tui.Style = tui.Theme.default.text,
    /// The typed hex digits' cursor, and the current number when there are no colors.
    cursor: tui.Style = tui.Theme.default.cursor,

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .header = theme.title,
            .tab = theme.muted,
            .active_tab = theme.selected,
            .label = theme.muted,
            .focused_label = theme.selected,
            .value = theme.text,
            .cursor = theme.cursor,
        };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(picker: *ColorPicker, theme: tui.Theme) void {
    picker.styles = .fromTheme(theme);
}

/// Takes the tabs' names and the plain prompts' words from `messages`.
pub fn useMessages(picker: *ColorPicker, messages: *const tui.Messages) void {
    picker.messages = messages;
}

/// Whether `level` shows `mode`.
pub fn shows(picker: *const ColorPicker, mode: Mode) bool {
    return switch (mode) {
        .basic => true,
        .ansi256 => @backingInt(picker.level) >= @backingInt(tui.capability.Color.ansi256),
        .rgb => picker.level == .truecolor,
    };
}

/// Switches to `mode`, when the terminal shows it, putting the color into its terms.
pub fn switchTo(picker: *ColorPicker, mode: Mode) void {
    if (!picker.shows(mode)) return;
    picker.view_mode = mode;
    const now = picker.rgb();
    switch (mode) {
        .basic => picker.color = .{ .basic = @intCast(nearestIndex(now, 0, 16)) },
        .ansi256 => picker.color = .{ .indexed = nearestIndex(now, 0, 256) },
        .rgb => {
            picker.color = .{ .rgb = now };
            picker.hsv = toHsv(now);
        },
    }
}

/// The color as RGB, palette entries as xterm draws them.
pub fn rgb(picker: *const ColorPicker) Rgb {
    return picker.color.toRgb(.{ .r = 0, .g = 0, .b = 0 });
}

pub fn update(picker: *ColorPicker, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| {
            if (picker.typing() and picker.typeHex(key)) return .none;
            const action = picker.keys.match(key) orelse {
                // The terminal let the paste key through: read the clipboard.
                return if (picker.typing() and key.matches("ctrl+v")) .paste else .none;
            };
            return picker.apply(action);
        },
        // `#ff8800` and the like, on the hex row; anything else in it is skipped.
        .paste => |text| if (picker.typing()) for (text) |c| picker.typeDigit(c),
        .mouse => |mouse| picker.click(mouse),
        .resize => |size| picker.screen = .{ .width = size.width, .height = size.height },
        else => {},
    }
    return .none;
}

/// Does `action`, as its key would.
pub fn apply(picker: *ColorPicker, action: Action) tui.Cmd {
    switch (action) {
        .next_view, .previous_view => {
            const n = @typeInfo(Mode).@"enum".field_names.len;
            var mode: usize = @backingInt(picker.view_mode);
            for (0..n) |_| {
                mode = if (action == .next_view) (mode + 1) % n else (mode + n - 1) % n;
                const candidate: Mode = @fromBackingInt(@intCast(mode));
                if (picker.shows(candidate)) return picker.switched(candidate);
            }
        },
        .choose => {
            picker.status = .submitted;
            return .quit;
        },
        .cancel => {
            picker.status = .canceled;
            return .quit;
        },
        else => switch (picker.view_mode) {
            .basic, .ansi256 => picker.movePalette(action),
            .rgb => picker.moveRgb(action),
        },
    }
    return .none;
}

fn switched(picker: *ColorPicker, mode: Mode) tui.Cmd {
    picker.switchTo(mode);
    return .none;
}

fn columns(picker: *const ColorPicker) ?usize {
    return if (picker.screen) |screen| screen.width else null;
}

/// The cells of the RGB bars, beside their label and value.
fn barCells(picker: *const ColorPicker) usize {
    const room = if (picker.columns()) |total| total -| 6 else picker.bar_width;
    return @max(2, @min(picker.bar_width, room));
}

/// Row `n` of the palette as drawn: its runs, broken into equal parts that fit the
/// terminal. The first palette number and how many.
fn paletteRow(picker: *const ColorPicker, n: usize) ?[2]usize {
    const cell: usize = if (picker.view_mode == .basic) 4 else 2;
    const room = @max((picker.columns() orelse std.math.maxInt(usize)) / cell, 1);
    var left = n;
    for (paletteRows(picker.view_mode)) |run| {
        var part: usize = run[1];
        while (part > room or run[1] % part != 0) part -= 1;
        const parts = run[1] / part;
        if (left < parts) return .{ run[0] + left * part, part };
        left -= parts;
    }
    return null;
}

/// The row of the palette, as drawn, with the current color.
fn currentRow(picker: *const ColorPicker) usize {
    const index = picker.paletteIndex();
    var r: usize = 0;
    while (picker.paletteRow(r)) |row| : (r += 1) {
        if (index >= row[0] and index - row[0] < row[1]) return r;
    }
    return 0;
}

/// The palette's rows, as runs of palette numbers.
fn paletteRows(mode: Mode) []const [2]u8 {
    return switch (mode) {
        .basic => &.{ .{ 0, 8 }, .{ 8, 8 } },
        else => &.{
            .{ 0, 16 },   .{ 16, 36 },  .{ 52, 36 },  .{ 88, 36 },
            .{ 124, 36 }, .{ 160, 36 }, .{ 196, 36 }, .{ 232, 24 },
        },
    };
}

fn paletteIndex(picker: *const ColorPicker) u8 {
    return switch (picker.color) {
        .basic => |n| n,
        .indexed => |n| n,
        else => 0,
    };
}

fn setIndex(picker: *ColorPicker, index: u8) void {
    picker.color = paletteColor(picker.view_mode == .basic, index);
}

/// Palette entry `index`, as one of the 16 or of the 256.
fn paletteColor(basic: bool, index: u8) tui.Color {
    return if (basic) .{ .basic = @intCast(index) } else .{ .indexed = index };
}

fn movePalette(picker: *ColorPicker, action: Action) void {
    const index = picker.paletteIndex();
    const r = picker.currentRow();
    const start, const len = picker.paletteRow(r).?;
    const column = index - start;
    switch (action) {
        .left => if (column > 0) picker.setIndex(index - 1),
        .right => if (column + 1 < len) picker.setIndex(index + 1),
        .up, .down, .more, .less => {
            const up = action == .up or action == .more;
            if (up and r == 0) return;
            const to = picker.paletteRow(if (up) r - 1 else r + 1) orelse return;
            // The same place along the row, rows being of different lengths.
            const at = column * to[1] / len;
            picker.setIndex(@intCast(to[0] + at));
        },
        else => {},
    }
}

fn moveRgb(picker: *ColorPicker, action: Action) void {
    switch (action) {
        .up => picker.row -|= 1,
        .down => picker.row +|= 1, // the last row is 3, all a u2 holds
        .left, .right, .more, .less => {
            if (picker.row == 3) return;
            const sign: f32 = if (action == .left or action == .less) -1 else 1;
            const many: f32 = if (action == .more or action == .less) 10 else 1;
            const step: f32 = if (picker.row == 0) 5 else 1;
            picker.setChannel(picker.row, picker.channel(picker.row) + sign * many * step);
        },
        else => {},
    }
}

fn channel(picker: *const ColorPicker, row: u2) f32 {
    return switch (row) {
        0 => picker.hsv.h,
        1 => picker.hsv.s,
        else => picker.hsv.v,
    };
}

fn setChannel(picker: *ColorPicker, row: u2, value: f32) void {
    switch (row) {
        0 => picker.hsv.h = std.math.clamp(value, 0, 360),
        1 => picker.hsv.s = std.math.clamp(value, 0, 100),
        else => picker.hsv.v = std.math.clamp(value, 0, 100),
    }
    picker.color = .{ .rgb = fromHsv(picker.hsv) };
}

/// Types a hex digit or erases one; whether `key` was one of those.
fn typeHex(picker: *ColorPicker, key: tui.input.Key) bool {
    if (key.matches("backspace")) {
        picker.hex_len -|= 1;
        return true;
    }
    const c = key.printable() orelse return false;
    if (c > 0x7f or !std.ascii.isHex(@intCast(c))) return false;
    picker.typeDigit(@intCast(c));
    return true;
}

/// Whether the keys type hex digits.
fn typing(picker: *const ColorPicker) bool {
    return picker.view_mode == .rgb and picker.row == 3;
}

/// Adds hex digit `c`, the sixth making the color; any other character does nothing.
fn typeDigit(picker: *ColorPicker, c: u8) void {
    if (!std.ascii.isHex(c)) return;
    if (picker.hex_len == 6) picker.hex_len = 0;
    picker.hex[picker.hex_len] = std.ascii.toLower(c);
    picker.hex_len += 1;
    if (picker.hex_len == 6) {
        const value = std.fmt.parseInt(u24, &picker.hex, 16) catch unreachable;
        picker.color = .hex(value);
        picker.hsv = toHsv(picker.rgb());
    }
}

fn click(picker: *ColorPicker, mouse: tui.input.Mouse) void {
    if (mouse.button != .left or mouse.action == .release) return;
    if (mouse.inZone(picker.tab_zone)) |hit| {
        if (mouse.action == .press) picker.switchTo(@fromBackingInt(@intCast(hit.index)));
    } else if (mouse.inZone(picker.swatch_zone)) |hit| {
        picker.setIndex(@intCast(hit.index));
    } else if (mouse.inZone(picker.bar_zone)) |hit| {
        const row: u2 = @intCast(hit.index);
        const top: f32 = if (row == 0) 360 else 100;
        const at: f32 = @floatFromInt(hit.x);
        const cells: f32 = @floatFromInt(picker.barCells() - 1);
        picker.row = row;
        picker.setChannel(row, at / cells * top);
    }
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): a color typed as
/// `#rrggbb`, `#rgb`, a palette number, or a name, asked again until it is one; an empty
/// answer keeps the color. Sets `color` and `status`; false (canceled) at the end of input.
pub fn askPlainly(picker: *ColorPicker, lines: *tui.plain.Lines) !bool {
    const m = picker.messages;
    picker.status = .canceled;
    if (picker.header.len > 0) try lines.out.print("{s}\n", .{picker.header});
    const now = picker.rgb();
    const preset = try std.fmt.allocPrint(lines.arena, "#{x:0>2}{x:0>2}{x:0>2}", .{
        now.r, now.g, now.b,
    });
    const enter = try tui.Messages.text(lines.arena, m.enter_for, .{preset});
    const label = try std.fmt.allocPrint(lines.arena, "{s} ({s})", .{ m.color_label, enter });
    var problem: ?[]const u8 = null;
    while (true) {
        const answer = try lines.ask(label, problem, false) orelse return false;
        if (answer.len == 0) break;
        picker.color = tui.Color.parse(answer) catch {
            problem = m.color_again;
            continue;
        };
        if (picker.color == .default) {
            problem = m.color_again;
            continue;
        }
        break;
    }
    picker.status = .submitted;
    return true;
}

pub fn view(picker: *const ColorPicker, w: *Writer) Writer.Error!void {
    if (picker.header.len > 0) {
        try picker.styles.header.paintWrapped(w, picker.header, picker.columns());
        try w.writeByte('\n');
    }
    try picker.writeTabs(w);
    try w.writeByte('\n');
    switch (picker.view_mode) {
        .basic, .ansi256 => try picker.writePalette(w),
        .rgb => try picker.writeRgb(w),
    }
    try w.writeByte('\n');
    const now = picker.rgb();
    try w.writeByte('\n');
    var text: [32]u8 = undefined;
    const whole = switch (picker.color) {
        .basic, .indexed => std.fmt.bufPrint(&text, "{d} #{x:0>2}{x:0>2}{x:0>2}", .{
            picker.paletteIndex(), now.r, now.g, now.b,
        }),
        else => std.fmt.bufPrint(&text, "#{x:0>2}{x:0>2}{x:0>2}", .{ now.r, now.g, now.b }),
    } catch "";
    const total = picker.columns() orelse std.math.maxInt(usize);
    // Without room for the number and the digits, the digits; the sample takes what is left.
    const value = if (whole.len <= total) whole else whole[whole.len - 7 ..];
    if (picker.level != .none and value.len + 1 < total) {
        try swatch(w, picker.color, "      "[0..@min(6, total - value.len - 1)]);
        try w.writeByte(' ');
    }
    try picker.styles.value.paintCut(w, value, picker.columns());
}

fn writeTabs(picker: *const ColorPicker, w: *Writer) Writer.Error!void {
    var names = std.mem.splitScalar(u8, picker.messages.color_modes, '|');
    var flow: tui.layout.Flow = .{ .columns = picker.columns() };
    for (0..3) |i| {
        const name = names.next() orelse "?";
        const mode: Mode = @fromBackingInt(@intCast(i));
        if (!picker.shows(mode)) continue;
        try flow.next(w, tui.width.of(name), "  ");
        const style = if (mode == picker.view_mode) picker.styles.active_tab else picker.styles.tab;
        try tui.zone.begin(w, picker.tab_zone, @intCast(i));
        try style.paintCut(w, name, picker.columns());
        try tui.zone.end(w);
    }
}

/// `text` on `color`, in black or white, whichever reads.
fn swatch(w: *Writer, color: tui.Color, text: []const u8) Writer.Error!void {
    const back = color.toRgb(.{ .r = 0, .g = 0, .b = 0 });
    const fore: tui.Color = if (back.isDark()) .hex(0xffffff) else .hex(0x000000);
    const style: tui.Style = .{ .fg = fore, .bg = color };
    try style.paint(w, text);
}

fn writePalette(picker: *const ColorPicker, w: *Writer) Writer.Error!void {
    const basic = picker.view_mode == .basic;
    const current = picker.paletteIndex();
    var count: usize = 0;
    while (picker.paletteRow(count) != null) count += 1;
    // At least two rows, and what the header (as if on one row), the tabs, and the value
    // leave of the terminal.
    // shortcut: a header or tabs on several rows can still make the view too tall for a
    // terminal lower than 16 rows; measure them when that matters.
    const room = if (picker.screen) |screen| @max(screen.height -| 7, 2) else count;
    const first = @min(picker.currentRow() -| room / 2, count -| room);
    for (first..@min(first + room, count)) |r| {
        const run = picker.paletteRow(r).?;
        if (r > first) try w.writeByte('\n');
        for (run[0]..run[0] + run[1]) |i| {
            const index: u8 = @intCast(i);
            const chosen = index == current;
            try tui.zone.begin(w, picker.swatch_zone, index);
            if (picker.level == .none) {
                // No colors to show: the numbers, the current one in `cursor`.
                var text: [4]u8 = undefined;
                const number = std.fmt.bufPrint(&text, "{d: >3} ", .{index}) catch "";
                try (if (chosen) picker.styles.cursor else picker.styles.value).paint(w, number);
            } else {
                const mark = if (basic)
                    (if (chosen) " [] " else "    ")
                else if (chosen) "[]" else "  ";
                try swatch(w, paletteColor(basic, index), mark);
            }
            try tui.zone.end(w);
        }
    }
}

fn writeRgb(picker: *const ColorPicker, w: *Writer) Writer.Error!void {
    const labels = [3][]const u8{ "H", "S", "V" };
    for (labels, 0..) |label, r| {
        const row: u2 = @intCast(r);
        if (r > 0) try w.writeByte('\n');
        try picker.labelStyle(row).paint(w, label);
        try w.writeByte(' ');
        try tui.zone.begin(w, picker.bar_zone, @intCast(r));
        const top: f32 = if (r == 0) 360 else 100;
        const cells = picker.barCells();
        const value = picker.channel(row);
        const last: f32 = @floatFromInt(cells - 1);
        const marker: usize = @intFromFloat(@round(value / top * last));
        for (0..cells) |i| {
            var at = picker.hsv;
            const v = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(cells - 1)) * top;
            switch (r) {
                0 => at.h = v,
                1 => at.s = v,
                else => at.v = v,
            }
            try swatch(w, .{ .rgb = fromHsv(at) }, if (i == marker) "│" else " ");
        }
        try tui.zone.end(w);
        var text: [8]u8 = undefined;
        try picker.styles.value.paint(w, std.fmt.bufPrint(&text, " {d: >3}", .{
            @as(u32, @intFromFloat(@round(value))),
        }) catch "");
    }
    try w.writeByte('\n');
    try picker.labelStyle(3).paint(w, "#");
    try w.writeByte(' ');
    if (picker.hex_len > 0 and picker.row == 3) {
        try picker.styles.value.paint(w, picker.hex[0..picker.hex_len]);
        try picker.styles.cursor.paint(w, " ");
    } else {
        const now = picker.rgb();
        var text: [8]u8 = undefined;
        try picker.styles.value.paint(w, std.fmt.bufPrint(&text, "{x:0>2}{x:0>2}{x:0>2}", .{
            now.r, now.g, now.b,
        }) catch "");
    }
}

fn labelStyle(picker: *const ColorPicker, row: u2) tui.Style {
    return if (row == picker.row) picker.styles.focused_label else picker.styles.label;
}

/// The palette entry in `from..to` closest to `color`, by squared distance in RGB.
fn nearestIndex(color: Rgb, from: usize, to: usize) u8 {
    var best: usize = from;
    var best_distance: u32 = std.math.maxInt(u32);
    for (from..to) |i| {
        const entry = (tui.Color{ .indexed = @intCast(i) }).toRgb(color);
        const dr = @as(i32, entry.r) - color.r;
        const dg = @as(i32, entry.g) - color.g;
        const db = @as(i32, entry.b) - color.b;
        const distance: u32 = @intCast(dr * dr + dg * dg + db * db);
        if (distance < best_distance) {
            best = i;
            best_distance = distance;
        }
    }
    return @intCast(best);
}

/// HSV (hue 0 to 360, the others 0 to 100) to RGB.
pub fn fromHsv(hsv: Hsv) Rgb {
    const s = hsv.s / 100;
    const v = hsv.v / 100;
    const c = v * s;
    const h = @mod(hsv.h, 360) / 60;
    const x = c * (1 - @abs(@mod(h, 2) - 1));
    const m = v - c;
    const r, const g, const b = switch (@as(u3, @intFromFloat(@floor(h)))) {
        0 => .{ c, x, 0 },
        1 => .{ x, c, 0 },
        2 => .{ 0, c, x },
        3 => .{ 0, x, c },
        4 => .{ x, 0, c },
        else => .{ c, 0, x },
    };
    return .{ .r = byte(r + m), .g = byte(g + m), .b = byte(b + m) };
}

fn byte(f: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(f, 0, 1) * 255));
}

/// RGB to HSV (hue 0 to 360, the others 0 to 100).
pub fn toHsv(color: Rgb) Hsv {
    const r = @as(f32, @floatFromInt(color.r)) / 255;
    const g = @as(f32, @floatFromInt(color.g)) / 255;
    const b = @as(f32, @floatFromInt(color.b)) / 255;
    const max = @max(r, @max(g, b));
    const min = @min(r, @min(g, b));
    const d = max - min;
    var h: f32 = 0;
    if (d > 0) {
        if (max == r) {
            h = 60 * @mod((g - b) / d, 6);
        } else if (max == g) {
            h = 60 * ((b - r) / d + 2);
        } else {
            h = 60 * ((r - g) / d + 4);
        }
    }
    return .{ .h = h, .s = if (max == 0) 0 else d / max * 100, .v = max * 100 };
}

const testing = std.testing;
const Driver = tui.testing.Driver(ColorPicker);

test "the 16 colors: the arrows move, enter chooses" {
    var d: Driver = try .init(testing.allocator, .{}, .{});
    defer d.deinit();
    try d.expectFrameContains("16 colors  256 colors  RGB");
    try d.press("right");
    try d.press("down");
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqual(tui.Color{ .basic = 10 }, d.model().color);
    try d.expectFrameContains("10 #00ff00");
}

test "the 256: rows of different lengths, a click on a swatch" {
    var d: Driver = try .init(testing.allocator, .{ .color = .{ .basic = 9 } }, .{});
    defer d.deinit();
    try d.press("tab");
    try testing.expectEqual(Mode.ansi256, d.model().view_mode);
    try testing.expectEqual(tui.Color{ .indexed = 9 }, d.model().color);
    try d.press("down");
    // Column 9 of 16 is column 20 of 36.
    try testing.expectEqual(tui.Color{ .indexed = 16 + 20 }, d.model().color);
    try d.click(d.model().swatch_zone, 244);
    try testing.expectEqual(tui.Color{ .indexed = 244 }, d.model().color);
    try d.press("esc");
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "RGB: hue, saturation, value, and typed hex" {
    var d: Driver = try .init(testing.allocator, .{ .color = .hex(0xff0000) }, .{});
    defer d.deinit();
    try d.press("shift+tab");
    try testing.expectEqual(Mode.rgb, d.model().view_mode);
    try d.expectFrameContains("#ff0000");
    // Hue 120 is green.
    for (0..24) |_| try d.press("right");
    try testing.expectEqual(tui.Color.hex(0x00ff00), d.model().color);
    try d.press("down");
    try d.press("pgdown");
    try testing.expectEqual(tui.Color.hex(0x1aff1a), d.model().color);
    try d.press("down");
    try d.press("down");
    try d.typeText("3366fF");
    try testing.expectEqual(tui.Color.hex(0x3366ff), d.model().color);
    try testing.expectApproxEqAbs(225, d.model().hsv.h, 0.5);
    try d.expectFrameContains("# 3366ff");
    // A click on the value bar's left end: black.
    const bar = d.model().bar_zone;
    try d.click(bar, 2);
    try testing.expectEqual(tui.Color.hex(0x000000), d.model().color);
}

test "a terminal's colors decide the views; without colors the 16 are numbered" {
    var d: Driver = try .init(testing.allocator, .{ .level = .basic }, .{});
    defer d.deinit();
    try d.press("tab");
    try testing.expectEqual(Mode.basic, d.model().view_mode);
    try d.expectFrameContains("16 colors\n");

    var none: Driver = try .init(testing.allocator, .{ .level = .none }, .{});
    defer none.deinit();
    try none.expectFrameContains("  0   1   2   3   4   5   6   7 \n  8   9");
}

test "asked plainly: a typed color, asked again until it is one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("teal-ish\n#3366ff\n\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var picker: ColorPicker = .{};
    try testing.expect(try picker.askPlainly(&lines));
    try testing.expectEqual(tui.Color.hex(0x3366ff), picker.color);
    try testing.expect(try picker.askPlainly(&lines));
    try testing.expect(!try picker.askPlainly(&lines));
    try testing.expectEqualStrings("Color (enter for #cd0000): " ++
        "Type a color as #rrggbb, a number from 0 to 255, or a name.\n" ++
        "Color (enter for #cd0000): Color (enter for #3366ff): " ++
        "Color (enter for #3366ff): ", out.written());
}

test "the words come from messages" {
    var d: Driver = try .init(testing.allocator, .{}, .{
        .program = .{ .messages = &tui.messages.german },
    });
    defer d.deinit();
    try d.expectFrameContains("16 Farben  256 Farben  RGB");
}

test fromHsv {
    const red: Rgb = .{ .r = 255, .g = 0, .b = 0 };
    const blue: Rgb = .{ .r = 0, .g = 0, .b = 255 };
    const gray: Rgb = .{ .r = 128, .g = 128, .b = 128 };
    try testing.expectEqual(red, fromHsv(.{ .h = 0, .s = 100, .v = 100 }));
    try testing.expectEqual(blue, fromHsv(.{ .h = 240, .s = 100, .v = 100 }));
    try testing.expectEqual(gray, fromHsv(.{ .h = 77, .s = 0, .v = 50.2 }));
    const back = toHsv(.{ .r = 51, .g = 102, .b = 255 });
    try testing.expectEqual(Rgb{ .r = 51, .g = 102, .b = 255 }, fromHsv(back));
}

test "down past the last row of the color's channels stays there" {
    var picker: ColorPicker = .{};
    for (0..5) |_| picker.moveRgb(.down);
    try testing.expectEqual(3, picker.row);
}

test "a narrow terminal: the palettes break into shorter rows, the bars shrink" {
    var d: tui.testing.Driver(ColorPicker) = try .init(testing.allocator, .{}, .{
        .program = .{ .size = .{ .width = 20, .height = 16 } },
    });
    defer d.deinit();
    const size = struct {
        fn of(driver: *tui.testing.Driver(ColorPicker)) !tui.layout.Size {
            const text = try driver.frameText(testing.allocator);
            defer testing.allocator.free(text);
            return tui.layout.size(text);
        }
    }.of;
    // Four to a row, so down is the fifth.
    try testing.expectEqual(tui.layout.Size{ .width = 16, .height = 8 }, try size(&d));
    try d.press("down");
    try testing.expectEqual(tui.Color{ .basic = 5 }, d.model().color);
    // The 256 have more rows than the terminal: those around the color show.
    try d.press("tab");
    for (0..40) |_| try d.press("down");
    try testing.expect((try size(&d)).height <= 16);
    try testing.expectEqual(252, d.model().color.indexed);
    try testing.expect(std.mem.indexOf(u8, d.frameBytes(), "[]") != null);
    try d.press("tab");
    try testing.expectEqual(20, (try size(&d)).width);
    // The far end of the shorter bar is the end of the channel.
    const bar = try d.zoneAt(d.model().bar_zone, 1);
    try d.mouse(bar.x + 13, bar.y, .left, .press);
    try testing.expectEqual(100, d.model().hsv.s);
}
