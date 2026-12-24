//! A table: a header row and data rows in aligned columns, with an optional border, and a
//! highlighted row to choose.
//!
//! ```zig
//! const table: Table = .{
//!     .columns = &.{ .{ .title = "Name" }, .{ .title = "Age", .@"align" = .end } },
//!     .rows = &.{ &.{ "Ada", "36" }, &.{ "Grace", "85" } },
//!     .selectable = false,
//! };
//! try table.view(w);
//! // ╭───────┬─────╮
//! // │ Name  │ Age │
//! // ├───────┼─────┤
//! // │ Ada   │  36 │
//! // │ Grace │  85 │
//! // ╰───────┴─────╯
//! ```
//!
//! Column widths are display widths (`tui.width`): a column is as wide as its widest cell
//! or title, or exactly `Column.width`, cutting longer cells with "…". After a resize, the
//! widest columns narrow until the table fits the terminal's width. Rows with fewer
//! cells than columns are padded with empty cells; extra cells are not shown, nor are
//! columns past `max_columns`.
//!
//! Keys, when `selectable`: up/down (k/j), pgup/pgdown, home/end (g/G) move; enter chooses
//! the highlighted row; esc, q, or ctrl+q cancels. At most `height` rows are shown,
//! scrolling with the highlight; without a `height`, as many as fit the terminal
//! (`reserved` rows left to the rest of the view). Embedded in a larger model, a table
//! takes keys through `handleKey`, which only moves, so quitting stays the parent's choice.
//!
//! Large tables: only the rows on screen are drawn, so a frame costs the same for a
//! million rows as for ten, except for sizing columns, which reads every row; set
//! `Column.width`, or `fit = .shown` to size them from the rows on screen. `filterRows(gpa,
//! query)` narrows the rows to those with a cell containing `query` (ignoring ASCII case),
//! keeping the highlighted row when it still matches; `freeFilter` frees what it keeps.
//! Rows needn't be in memory at all: set `source` to read each from a callback (a log of
//! ten million lines, formatted as drawn).
//!
//! Sorting and resizing, when `sortable` or `resizable`: left/right (h/l) move the focused
//! column, whose title is in `styles.focused_header`; s, or a click on a title, sorts by it
//! ascending, then descending, then not at all (a ▲ or ▼ after the title). The sort is
//! stable; two cells that both read as numbers compare as numbers, others ignoring ASCII
//! case, unless `compare` says otherwise. It needs `gpa` to keep the order in, and holds
//! through `filterRows`. Rows from a `source` cannot be compared (only one is valid at a
//! time), so the table only records `sort` and calls `Source.sort`, and the program reorders
//! its rows (then calls `filterRows` again if it filters). < and > narrow and widen the
//! focused column, and dragging the line after a title (the mouse's default mode reports
//! drags) sets its width; `sized` holds the widths so set.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

pub const Status = enum { active, submitted, canceled };

/// The most columns a table lays out.
pub const max_columns = 64;

const Table = @This();

columns: []const Column,
rows: []const []const []const u8 = &.{},
/// Where the rows come from instead of `rows`, when set.
source: ?Source = null,
/// The highlighted row.
cursor: usize = 0,
/// The first row shown.
offset: usize = 0,
/// The most data rows shown; null fits them to the terminal's height (from the last
/// resize) less `reserved`, or shows them all before a resize.
height: ?usize = null,
/// Rows of the terminal the rest of the view takes, when the table fits it.
reserved: usize = 0,
/// The terminal's size, from the last resize.
screen_height: ?usize = null,
screen_width: ?usize = null,
/// Whether a row is highlighted and can be chosen.
selectable: bool = true,
/// Which rows size the columns that have no `width`.
fit: Fit = .all,
/// After `filterRows`: the rows shown, by index into `rows`, in order; null for all of them.
matches: ?[]usize = null,
border: ?Border = .rounded,
/// The zone the rows are marked in when `selectable`, for mouse clicks (`tui.zone`).
zone: u32 = tui.zone.id("table"),
/// The zones of the titles and of the lines after them, when `sortable` or `resizable`.
header_zone: u32 = tui.zone.id("table.header"),
edge_zone: u32 = tui.zone.id("table.edge"),
/// Sort by a column on s and a click on its title (see the file header).
sortable: bool = false,
/// Resize columns with < and > and by dragging the line after a title.
resizable: bool = false,
/// The column the keys sort and resize.
column: usize = 0,
/// The order of the rows; null keeps them as they are.
sort: ?Sort = null,
/// Compares two cells of `column` instead of `compareCells`.
compare: ?*const fn (column: usize, a: []const u8, b: []const u8) std.math.Order = null,
/// Where the sorted order is kept; without it sorting rows in memory does nothing.
gpa: ?std.mem.Allocator = null,
/// Widths set by resizing, which take the place of `Column.width`.
sized: [max_columns]?usize = @splat(null),
/// A column line being dragged.
drag: ?Drag = null,
/// The row under the pointer (`tui.Hover`), drawn in `styles.hover`.
hover: tui.Hover = .{},
/// Whether `matches` comes from `filterRows` rather than only from sorting.
filtered: bool = false,
status: Status = .active,
styles: Styles = .{},

/// How rows are sorted: by the cells of `column`.
pub const Sort = struct {
    column: usize,
    order: Order = .ascending,

    pub const Order = enum { ascending, descending };
};

const Drag = struct { column: usize, x: usize, width: usize };

pub const Fit = enum {
    /// Every row: stable widths, a pass over all rows each frame.
    all,
    /// The rows on screen: widths change as the table scrolls, at any size.
    shown,
};

/// Rows from callbacks: `count` of them, row `i` from `row`. The table reads one row at a
/// time, so the row returned (and its cells) need only stay valid until the next call; that
/// includes `selected()`'s. `count` is called several times a frame, so it should be cheap.
/// `fit = .all` reads every row each frame, and `filterRows` every row once; after the
/// rows change, call `filterRows` again, as its matches are indexes into them.
pub const Source = struct {
    context: *anyopaque,
    count: *const fn (context: *anyopaque) usize,
    row: *const fn (context: *anyopaque, index: usize) []const []const u8,
    /// Called when the user sorts (null: back to the source's own order), for the program
    /// to reorder the rows `row` returns; the table does not reorder a source.
    sort: ?*const fn (context: *anyopaque, sort: ?Sort) void = null,
};

pub const Column = struct {
    title: []const u8,
    /// Columns of text; null fits the widest cell.
    width: ?usize = null,
    @"align": tui.layout.Position = .start,
};

pub const Styles = struct {
    header: tui.Style = .{ .fg = .{ .indexed = 99 }, .bold = true },
    cell: tui.Style = .{},
    /// The highlighted row: bold as well as colored, so it shows under `NO_COLOR`.
    selected: tui.Style = .{ .fg = .{ .indexed = 212 }, .bold = true },
    border: tui.Style = .{ .fg = .{ .indexed = 238 } },
    /// The focused column's title, when the table sorts or resizes: underlined as well.
    focused_header: tui.Style = .{ .fg = .{ .indexed = 99 }, .bold = true, .underline = true },
    /// The row under the pointer, unless it is highlighted.
    hover: tui.Style = .{ .underline = true },

    pub fn fromTheme(theme: tui.Theme) Styles {
        var focused = theme.title;
        focused.underline = true;
        var hover = theme.text;
        hover.underline = true;
        return .{
            .hover = hover,
            .focused_header = focused,
            .header = theme.title,
            .cell = theme.text,
            .selected = theme.selected,
            .border = theme.border,
        };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(table: *Table, theme: tui.Theme) void {
    table.styles = .fromTheme(theme);
}

/// The glyphs of a table's lines. Each must be one column wide.
pub const Border = struct {
    horizontal: []const u8,
    vertical: []const u8,
    top_left: []const u8,
    top_right: []const u8,
    bottom_left: []const u8,
    bottom_right: []const u8,
    /// Where a column line meets the top, bottom, left, and right edges.
    top: []const u8,
    bottom: []const u8,
    left: []const u8,
    right: []const u8,
    /// Where a column line crosses the line under the header.
    cross: []const u8,

    pub const normal: Border = lines("─", "│", "┌┐└┘", "┬┴├┤┼");
    pub const rounded: Border = lines("─", "│", "╭╮╰╯", "┬┴├┤┼");
    pub const thick: Border = lines("━", "┃", "┏┓┗┛", "┳┻┣┫╋");
    pub const double: Border = lines("═", "║", "╔╗╚╝", "╦╩╠╣╬");
    pub const ascii: Border = lines("-", "|", "++++", "+++++");
    pub const hidden: Border = lines(" ", " ", "    ", "     ");

    /// A border from its edges, four corners, and five junctions (as UTF-8 strings of
    /// that many characters, in field order).
    fn lines(
        comptime horizontal: []const u8,
        comptime vertical: []const u8,
        comptime corners: []const u8,
        comptime junctions: []const u8,
    ) Border {
        const c = split(4, corners);
        const j = split(5, junctions);
        return .{
            .horizontal = horizontal,
            .vertical = vertical,
            .top_left = c[0],
            .top_right = c[1],
            .bottom_left = c[2],
            .bottom_right = c[3],
            .top = j[0],
            .bottom = j[1],
            .left = j[2],
            .right = j[3],
            .cross = j[4],
        };
    }

    fn split(comptime n: usize, comptime text: []const u8) [n][]const u8 {
        var out: [n][]const u8 = undefined;
        const utf8 = std.unicode.Utf8View.initComptime(text);
        var it = utf8.iterator();
        for (&out) |*glyph| glyph.* = it.nextCodepointSlice().?;
        return out;
    }
};

/// As a program of its own: the keys `handleKey` takes, and enter chooses the row and
/// esc cancels, both quitting. Inside a larger model, forward keys to `handleKey`
/// instead and decide there what enter and esc do.
pub fn update(table: *Table, msg: tui.Msg) tui.Cmd {
    const key = switch (msg) {
        .key => |key| key,
        .mouse => |mouse| return table.handleMouse(mouse),
        .resize => |size| {
            table.screen_height = size.height;
            table.screen_width = size.width;
            table.moveTo(table.cursor);
            return .none;
        },
        else => return .none,
    };
    if (key.matches("esc") or key.matches("q") or key.matches("ctrl+q")) {
        table.status = .canceled;
        return .quit;
    }
    if (table.selectable and key.matches("enter") and table.count() > 0) {
        table.status = .submitted;
        return .quit;
    }
    _ = table.handleKey(key);
    return .none;
}

/// Moves the highlight on up/down (k/j), pgup/pgdown, and home/end (g/G); whether
/// `key` was one of them. Never quits. A table that is not selectable takes none.
pub fn handleKey(table: *Table, key: tui.input.Key) bool {
    if (table.handleColumnKey(key)) return true;
    if (!table.selectable) return false;
    const page: isize = @intCast(@max(table.shown() orelse table.count(), 1));
    if (key.matches("up") or key.matches("k")) {
        table.moveBy(-1);
    } else if (key.matches("down") or key.matches("j")) {
        table.moveBy(1);
    } else if (key.matches("pgup")) {
        table.moveBy(-page);
    } else if (key.matches("pgdown")) {
        table.moveBy(page);
    } else if (key.matches("home") or key.matches("g")) {
        table.moveTo(0);
    } else if (key.matches("end") or key.matches("G")) {
        table.moveTo(table.count() -| 1);
    } else return false;
    return true;
}

/// Left/right (h/l) focus a column, s sorts by it, < and > resize it, when the table
/// sorts or resizes; whether `key` was one of them.
fn handleColumnKey(table: *Table, key: tui.input.Key) bool {
    if (!table.sortable and !table.resizable) return false;
    const n = @min(table.columns.len, max_columns);
    if (key.matches("left") or key.matches("h")) {
        table.column -|= 1;
    } else if (key.matches("right") or key.matches("l")) {
        table.column = @min(table.column + 1, n -| 1);
    } else if (table.sortable and key.matches("s")) {
        table.cycleSort(table.column);
    } else if (table.resizable and (key.matches("<") or key.matches(">"))) {
        if (table.column >= n) return true;
        var buffer: [max_columns]usize = undefined;
        const width = table.widths(&buffer)[table.column];
        table.sized[table.column] = if (key.matches("<")) @max(width -| 1, 1) else width + 1;
    } else return false;
    return true;
}

/// Sorts by `column` ascending, or, when it already sorts by it, descending, then not at
/// all.
pub fn cycleSort(table: *Table, column: usize) void {
    table.column = column;
    const next: ?Sort = if (table.sort) |current| switch (current.order) {
        .ascending => if (current.column == column)
            .{ .column = column, .order = .descending }
        else
            .{ .column = column },
        .descending => if (current.column == column) null else .{ .column = column },
    } else .{ .column = column };
    table.sortBy(next) catch {};
}

/// What the user adjusted, to keep between runs (`tui.state`): the order and the widths
/// set by resizing, by column.
pub const State = struct {
    sort: ?Sort = null,
    widths: []const ?usize = &.{},
};

/// The order and the widths; valid while the table is.
pub fn saveState(table: *const Table) State {
    return .{ .sort = table.sort, .widths = table.sized[0..@min(table.columns.len, max_columns)] };
}

/// Sorts and sizes the columns again, the parts that still fit its columns.
pub fn restoreState(table: *Table, state: State) void {
    const n = @min(table.columns.len, max_columns);
    if (state.widths.len == n) for (table.sized[0..n], state.widths) |*to, from| {
        to.* = if (from) |cells| @max(cells, 1) else null;
    };
    if (state.sort) |sort| if (sort.column < n) table.sortBy(sort) catch {};
}

/// Orders the rows by `sort` (null: their own order), keeping the highlight on its row.
/// Rows from a `source` are left to `Source.sort`.
pub fn sortBy(table: *Table, sort: ?Sort) std.mem.Allocator.Error!void {
    table.sort = sort;
    if (table.source) |from| {
        if (from.sort) |reorder| reorder(from.context, sort);
        return;
    }
    const gpa = table.gpa orelse return;
    const was: ?usize = if (table.count() > 0) table.rowIndex(table.cursor) else null;
    try table.applySort(gpa);
    if (was) |row| for (0..table.count()) |i| {
        if (table.rowIndex(i) == row) return table.moveTo(i);
    };
}

/// Puts `matches` in `sort`'s order (rows in memory only).
fn applySort(table: *Table, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
    if (table.source != null) return;
    const sort = table.sort orelse {
        if (!table.filtered) return table.freeFilter(gpa);
        std.mem.sort(usize, table.matches.?, {}, std.sort.asc(usize));
        return;
    };
    if (table.matches == null) {
        const all = try gpa.alloc(usize, table.rows.len);
        for (all, 0..) |*index, i| index.* = i;
        table.matches = all;
    }
    // Stable: equal cells keep the order they had.
    std.mem.sort(usize, table.matches.?, SortContext{ .table = table, .sort = sort }, lessRow);
}

const SortContext = struct { table: *const Table, sort: Sort };

fn lessRow(context: SortContext, a: usize, b: usize) bool {
    const t = context.table;
    const column = context.sort.column;
    const ra = t.rows[a];
    const rb = t.rows[b];
    const ca = if (column < ra.len) ra[column] else "";
    const cb = if (column < rb.len) rb[column] else "";
    const order = if (t.compare) |compare| compare(column, ca, cb) else compareCells(ca, cb);
    const wanted: std.math.Order = switch (context.sort.order) {
        .ascending => .lt,
        .descending => .gt,
    };
    return order == wanted;
}

/// The default order of two cells: as numbers when both read as one, otherwise as text,
/// ignoring ASCII case.
pub fn compareCells(a: []const u8, b: []const u8) std.math.Order {
    const na = std.fmt.parseFloat(f64, std.mem.trim(u8, a, " ")) catch null;
    const nb = std.fmt.parseFloat(f64, std.mem.trim(u8, b, " ")) catch null;
    if (na != null and nb != null) return std.math.order(na.?, nb.?);
    return std.ascii.orderIgnoreCase(a, b);
}

/// Moves the highlight by `delta` rows, stopping at either end.
pub fn moveBy(table: *Table, delta: isize) void {
    const target = @as(isize, @intCast(table.cursor)) + delta;
    table.moveTo(@intCast(@max(0, target)));
}

/// Highlights row `index` (clamped) and scrolls it into view.
pub fn moveTo(table: *Table, index: usize) void {
    table.cursor = @min(index, table.count() -| 1);
    const height = table.shown() orelse return;
    if (table.cursor < table.offset) table.offset = table.cursor;
    if (table.cursor >= table.offset + height) table.offset = table.cursor + 1 - height;
}

/// The most data rows shown: `height`, or as many as fit the terminal; null for all.
pub fn shown(table: *const Table) ?usize {
    if (table.height) |height| return @max(height, 1);
    const screen = table.screen_height orelse return null;
    // The header, and with a border, the rules above, under, and below.
    const chrome: usize = if (table.border != null) 4 else 1;
    return @max(screen -| table.reserved -| chrome, 1);
}

/// The highlighted (or chosen) row; null when there are none.
pub fn selected(table: *const Table) ?[]const []const u8 {
    if (table.cursor >= table.count()) return null;
    return table.rowAt(table.cursor);
}

/// The number of rows shown, after `filterRows`.
pub fn count(table: *const Table) usize {
    return if (table.matches) |m| m.len else table.allRows();
}

/// The number of rows, before `filterRows`.
fn allRows(table: *const Table) usize {
    const from = table.source orelse return table.rows.len;
    return from.count(from.context);
}

/// Row `index` of `rows` or `source`.
fn rowOf(table: *const Table, index: usize) []const []const u8 {
    const from = table.source orelse return table.rows[index];
    return from.row(from.context, index);
}

/// Row `i` among those shown, after `filterRows`.
pub fn rowAt(table: *const Table, i: usize) []const []const u8 {
    return table.rowOf(table.rowIndex(i));
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): the rows shown
/// numbered, each as its cells after their column titles (`Name: Ada, Age: 36`), then the
/// number of a row, an empty answer for the highlighted one. Sets the highlight and
/// `status`; false (canceled) at the end of input or with no rows. A table that is not
/// `selectable` only lists its rows.
// shortcut: every row is listed, so a table of millions reads out for a long time; ask
// for a filter query first if such tables are run plainly.
pub fn askPlainly(table: *Table, lines: *tui.plain.Lines) !bool {
    const arena = lines.arena;
    const labels = try arena.alloc([]const u8, table.count());
    for (labels, 0..) |*label, i| {
        var text: std.Io.Writer.Allocating = .init(arena);
        const cells = table.rowAt(i);
        for (table.columns, 0..) |column, c| {
            if (c > 0) try text.writer.writeAll(", ");
            const cell = if (c < cells.len) cells[c] else "";
            if (column.title.len > 0) try text.writer.print("{s}: ", .{column.title});
            try text.writer.writeAll(cell);
        }
        label.* = text.written();
    }
    if (!table.selectable) {
        for (labels) |label| try lines.out.print("{s}\n", .{label});
        return true;
    }
    table.status = .canceled;
    if (labels.len == 0) return false;
    const preset: []const usize = &.{table.cursor};
    const chosen = try lines.choose("", labels, .{ .preset = preset }) orelse return false;
    table.moveTo(chosen[0]);
    table.status = .submitted;
    return true;
}

/// Shows only the rows with a cell containing `query`, ignoring ASCII case; an empty
/// query shows them all. The highlight stays on its row when that still matches.
pub fn filterRows(table: *Table, gpa: std.mem.Allocator, query: []const u8) std.mem.Allocator.Error!void {
    const was: ?usize = if (table.count() > 0) table.rowIndex(table.cursor) else null;
    var kept: std.ArrayList(usize) = .empty;
    errdefer kept.deinit(gpa);
    if (query.len > 0) {
        for (0..table.allRows()) |i| {
            for (table.rowOf(i)) |cell| {
                if (std.ascii.findIgnoreCase(cell, query) != null) {
                    try kept.append(gpa, i);
                    break;
                }
            }
        }
    }
    table.freeFilter(gpa);
    if (query.len > 0) {
        table.matches = try kept.toOwnedSlice(gpa);
        table.filtered = true;
    }
    if (table.sort != null) try table.applySort(gpa);
    table.offset = 0;
    var cursor: usize = 0;
    if (was) |row| for (0..table.count()) |i| {
        if (table.rowIndex(i) == row) cursor = i;
    };
    table.moveTo(cursor);
}

/// Frees what `filterRows` and sorting keep; the table shows every row again, in its own
/// order.
pub fn freeFilter(table: *Table, gpa: std.mem.Allocator) void {
    if (table.matches) |m| gpa.free(m);
    table.matches = null;
    table.filtered = false;
}

/// The rows in the order shown, each a search item of its cells (`search`'s host
/// interface): `moveTo` the current match's `item` to choose it.
// shortcut: reads every row, from a `source` too; search a window of rows if tables of
// millions are searched.
pub fn searchItems(table: *const Table, items: anytype) !void {
    for (0..table.count()) |i| try items.addParts(table.rowAt(i));
}

/// The index into `rows` of shown row `i`.
fn rowIndex(table: *const Table, i: usize) usize {
    return if (table.matches) |m| m[i] else i;
}

/// The width of each column, at most `max_columns` of them, narrowed to fit
/// `screen_width`.
pub fn widths(table: *const Table, buffer: *[max_columns]usize) []usize {
    const n = @min(table.columns.len, max_columns);
    var sized = false;
    for (table.columns[0..n], buffer[0..n], 0..) |column, *width, i| {
        const fixed = table.sized[i] orelse column.width;
        // Room for the sort mark, so sorting does not move the columns.
        const mark: usize = if (table.sortable) 2 else 0;
        width.* = fixed orelse tui.width.of(column.title) + mark;
        if (fixed == null) sized = true;
    }
    const from, const to = switch (table.fit) {
        .all => .{ 0, table.count() },
        .shown => table.window(),
    };
    // Each row read once, for every column it sizes.
    if (sized) for (from..to) |r| {
        const row = table.rowAt(r);
        for (table.columns[0..n], buffer[0..n], 0..) |column, *width, i| {
            const fixed = table.sized[i] != null or column.width != null;
            if (!fixed and i < row.len) width.* = @max(width.*, tui.width.of(row[i]));
        }
    };
    const columns = buffer[0..n];
    const limit = table.screen_width orelse return columns;
    // Beside the cells: with a border, a space each side and a line between and around
    // them all; without, two spaces between.
    const around = if (table.border != null) 3 * n + 1 else 2 * (n -| 1);
    var total: usize = around;
    for (columns) |width| total += width;
    while (total > limit) : (total -= 1) {
        const widest = std.mem.indexOfMax(usize, columns);
        if (columns[widest] <= 1) break;
        columns[widest] -= 1;
    }
    return columns;
}

/// The wheel moves the cursor; a left click on a row chooses it.
fn handleMouse(table: *Table, mouse: tui.input.Mouse) tui.Cmd {
    _ = table.hover.feed(mouse, table.zone);
    if (table.handleHeaderMouse(mouse)) return .none;
    if (!table.selectable) return .none;
    switch (mouse.button) {
        .wheel_up => table.moveBy(-1),
        .wheel_down => table.moveBy(1),
        .left => if (mouse.action == .press) {
            const hit = mouse.inZone(table.zone) orelse return .none;
            if (hit.index >= table.count()) return .none;
            table.moveTo(hit.index);
            table.status = .submitted;
            return .quit;
        },
        else => {},
    }
    return .none;
}

/// A click on a title sorts by it; a press on the line after one starts dragging it, and
/// a drag moves it. Whether the event was one of those.
fn handleHeaderMouse(table: *Table, mouse: tui.input.Mouse) bool {
    if (mouse.button != .left) return false;
    if (table.drag) |drag| switch (mouse.action) {
        .motion => {
            const moved = @as(isize, mouse.x) - @as(isize, @intCast(drag.x));
            const width = @as(isize, @intCast(drag.width)) + moved;
            table.sized[drag.column] = @intCast(@max(width, 1));
            return true;
        },
        .release => {
            table.drag = null;
            return true;
        },
        .press => table.drag = null,
    };
    if (mouse.action != .press) return false;
    if (table.resizable) if (mouse.inZone(table.edge_zone)) |hit| {
        var buffer: [max_columns]usize = undefined;
        const columns = table.widths(&buffer);
        if (hit.index >= columns.len) return false;
        table.column = hit.index;
        table.drag = .{ .column = hit.index, .x = mouse.x, .width = columns[hit.index] };
        return true;
    };
    if (table.sortable) if (mouse.inZone(table.header_zone)) |hit| {
        table.cycleSort(hit.index);
        return true;
    };
    return false;
}

pub fn view(table: *const Table, w: *Writer) Writer.Error!void {
    var buffer: [max_columns]usize = undefined;
    const columns = table.widths(&buffer);
    if (columns.len == 0) return;
    const start, const end = table.window();
    if (table.border != null) {
        try table.rule(w, columns, .top);
        try w.writeByte('\n');
    }
    try table.writeHeader(w, columns);
    if (table.border != null) {
        try w.writeByte('\n');
        try table.rule(w, columns, .middle);
    }
    for (start..end) |i| {
        const row = table.rowAt(i);
        try w.writeByte('\n');
        const highlighted = table.selectable and i == table.cursor;
        const style = if (highlighted)
            table.styles.selected
        else if (table.hover.index() == i) table.styles.hover else table.styles.cell;
        if (table.selectable) try tui.zone.begin(w, table.zone, @intCast(i));
        try table.writeRow(w, columns, row, style, false);
        if (table.selectable) try tui.zone.end(w);
    }
    if (table.border != null) {
        try w.writeByte('\n');
        try table.rule(w, columns, .bottom);
    }
}

/// The rows on screen: from `offset`, at most `shown()` of them.
fn window(table: *const Table) struct { usize, usize } {
    const end = if (table.shown()) |height|
        @min(table.offset + height, table.count())
    else
        table.count();
    return .{ @min(table.offset, end), end };
}

fn writeHeader(table: *const Table, w: *Writer, columns: []const usize) Writer.Error!void {
    var titles: [max_columns][]const u8 = undefined;
    var marked: [max_columns][256]u8 = undefined;
    for (titles[0..columns.len], table.columns[0..columns.len], 0..) |*title, column, i| {
        title.* = column.title;
        const sort = table.sort orelse continue;
        if (sort.column != i) continue;
        const arrow = if (sort.order == .ascending) "▲" else "▼";
        title.* = std.fmt.bufPrint(&marked[i], "{s} {s}", .{ column.title, arrow }) catch
            column.title;
    }
    try table.writeRow(w, columns, titles[0..columns.len], table.styles.header, true);
}

fn writeRow(
    table: *const Table,
    w: *Writer,
    columns: []const usize,
    cells: []const []const u8,
    row_style: tui.Style,
    header: bool,
) Writer.Error!void {
    // Inside a border, cells have a space on each side; without one, two spaces
    // separate them.
    const pad: []const u8 = if (table.border != null) " " else "";
    const marked = header and (table.sortable or table.resizable);
    for (columns, 0..) |width, i| {
        if (marked and i > 0) try tui.zone.begin(w, table.edge_zone, @intCast(i - 1));
        if (table.border) |border| {
            try table.styles.border.paint(w, border.vertical);
        } else if (i > 0) {
            try w.writeAll("  ");
        }
        if (marked and i > 0) try tui.zone.end(w);
        const cell = if (i < cells.len) cells[i] else "";
        const style = if (marked and i == table.column) table.styles.focused_header else row_style;
        if (marked) try tui.zone.begin(w, table.header_zone, @intCast(i));
        try style.writeSgr(w);
        try w.writeAll(pad);
        try writeCell(w, cell, width, table.columns[i].@"align");
        try w.writeAll(pad);
        if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
        if (marked) try tui.zone.end(w);
    }
    if (marked and table.border != null) {
        try tui.zone.begin(w, table.edge_zone, @intCast(columns.len - 1));
    }
    if (table.border) |border| try table.styles.border.paint(w, border.vertical);
    if (marked and table.border != null) try tui.zone.end(w);
}

const Edge = enum { top, middle, bottom };

fn rule(table: *const Table, w: *Writer, columns: []const usize, edge: Edge) Writer.Error!void {
    const b = table.border.?;
    const glyphs: [3][]const u8 = switch (edge) {
        .top => .{ b.top_left, b.top, b.top_right },
        .middle => .{ b.left, b.cross, b.right },
        .bottom => .{ b.bottom_left, b.bottom, b.bottom_right },
    };
    try table.styles.border.writeSgr(w);
    try w.writeAll(glyphs[0]);
    for (columns, 0..) |width, i| {
        if (i > 0) try w.writeAll(glyphs[1]);
        try w.splatBytesAll(b.horizontal, width + 2);
    }
    try w.writeAll(glyphs[2]);
    if (table.styles.border.hasSgr()) try w.writeAll(tui.ansi.reset);
}

/// Writes `cell` in exactly `width` columns: aligned when it fits, cut with "…" when not.
pub fn writeCell(
    w: *Writer,
    cell: []const u8,
    width: usize,
    position: tui.layout.Position,
) Writer.Error!void {
    const cell_width = tui.width.of(cell);
    if (cell_width <= width) return tui.layout.writePadded(w, cell, width, position);
    try tui.width.truncate(w, cell, width, "…");
    try w.splatByteAll(' ', width - cutWidth(cell, width));
}

/// The width `tui.width.truncate` leaves when it cuts `text` to `width` with "…": as many
/// whole clusters as fit before the ellipsis, plus the ellipsis.
fn cutWidth(text: []const u8, width: usize) usize {
    if (width == 0) return 0;
    var used: usize = 0;
    var it: tui.width.Iterator = .init(text);
    while (it.next()) |cluster| {
        if (used + cluster.width > width - 1) break;
        used += cluster.width;
    }
    return used + 1;
}

const testing = std.testing;

const people = [_][]const []const u8{
    &.{ "Ada", "36", "London" },
    &.{ "Grace", "85" },
    &.{ "Linus", "54", "Helsinki" },
};
const person_columns = [_]Table.Column{
    .{ .title = "Name" },
    .{ .title = "Age", .@"align" = .end },
    .{ .title = "City" },
};

fn expectView(table: Table, expected: []const u8) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try table.view(&out.writer);
    var plain: Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    try tui.ansi.strip(&plain.writer, out.written());
    try testing.expectEqualStrings(expected, plain.written());
}

test "asked plainly: rows by number, each cell after its title" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("2\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var table: Table = .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Age" } },
        .rows = &.{ &.{ "Ada", "36" }, &.{"Grace"} },
    };
    try testing.expect(try table.askPlainly(&lines));
    try testing.expectEqual(Status.submitted, table.status);
    try testing.expectEqualStrings("Grace", table.selected().?[0]);
    try testing.expectEqualStrings("1) Name: Ada, Age: 36\n2) Name: Grace, Age: \n" ++
        "Number (1-2, enter for 1): ", out.written());
}

test "a bordered table, aligned and padded" {
    try expectView(.{ .columns = &person_columns, .rows = &people, .selectable = false },
        \\╭───────┬─────┬──────────╮
        \\│ Name  │ Age │ City     │
        \\├───────┼─────┼──────────┤
        \\│ Ada   │  36 │ London   │
        \\│ Grace │  85 │          │
        \\│ Linus │  54 │ Helsinki │
        \\╰───────┴─────┴──────────╯
    );
}

test "fixed widths cut cells; no border" {
    const columns = [_]Table.Column{ .{ .title = "Name", .width = 4 }, .{ .title = "Age" } };
    try expectView(
        .{ .columns = &columns, .rows = &people, .border = null, .selectable = false },
        "Name  Age\nAda   36 \nGra…  85 \nLin…  54 ",
    );
}

test "the ascii border and wide characters" {
    const columns = [_]Table.Column{.{ .title = "名前" }};
    const rows = [_][]const []const u8{&.{"x"}};
    try expectView(.{ .columns = &columns, .rows = &rows, .border = .ascii },
        \\+------+
        \\| 名前 |
        \\+------+
        \\| x    |
        \\+------+
    );
}

test "the highlighted row is styled" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const columns = [_]Table.Column{.{ .title = "A" }};
    const rows = [_][]const []const u8{ &.{"1"}, &.{"2"} };
    const table: Table = .{
        .columns = &columns,
        .rows = &rows,
        .border = null,
        .cursor = 1,
        .styles = .{ .header = .{}, .selected = .{ .reverse = true } },
    };
    try table.view(&out.writer);
    var unmarked: Writer.Allocating = .init(testing.allocator);
    defer unmarked.deinit();
    try tui.ansi.downsample(&unmarked.writer, out.written(), .truecolor);
    try testing.expectEqualStrings("A\n1\n\x1b[7m2\x1b[0m", unmarked.written());
}

test "keys move the highlight and choose a row" {
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &person_columns,
        .rows = &people,
        .height = 2,
        .border = null,
    }, .{});
    defer d.deinit();
    try d.expectFrame("Name   Age  City    \nAda     36  London  \nGrace   85          ");
    try d.press("down");
    try d.press("j");
    try d.expectFrame("Name   Age  City    \nGrace   85          \nLinus   54  Helsinki");
    try d.press("home");
    try testing.expectEqual(0, d.model().offset);
    try d.press("pgdown");
    try testing.expectEqual(2, d.model().cursor);
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqualStrings("Linus", d.model().selected().?[0]);
}

test "without a height, the rows fit the terminal" {
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &person_columns,
        .rows = &people,
        .border = null,
        .reserved = 1,
    }, .{ .program = .{ .size = .{ .width = 30, .height = 4 } } });
    defer d.deinit();
    // Four rows less one reserved and one for the header.
    try testing.expectEqual(2, d.model().shown().?);
    try d.press("end");
    try d.expectFrame("Name   Age  City    \nGrace   85          \nLinus   54  Helsinki");
    try d.resize(.{ .width = 30, .height = 10 });
    try testing.expectEqual(8, d.model().shown().?);
}

test "the widest columns narrow to fit the terminal; q cancels" {
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &person_columns,
        .rows = &people,
        .border = null,
        .height = 1,
    }, .{ .program = .{ .size = .{ .width = 16, .height = 10 } } });
    defer d.deinit();
    try d.expectFrame("Name  Age  City \nAda    36  Lond…");
    try d.press("q");
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "esc cancels; a table that is not selectable ignores the rest" {
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &person_columns,
        .rows = &people,
        .selectable = false,
    }, .{});
    defer d.deinit();
    try d.press("down");
    try d.press("enter");
    try testing.expect(!d.done());
    try d.press("esc");
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "handleKey moves and never quits; the parent keeps enter and esc" {
    var table: Table = .{ .columns = &person_columns, .rows = &people, .height = 2 };
    try testing.expect(table.handleKey(.{ .code = .down }));
    try testing.expect(table.handleKey(.{ .code = .end }));
    try testing.expectEqual(2, table.cursor);
    try testing.expectEqual(1, table.offset);
    try testing.expect(!table.handleKey(.{ .code = .escape }));
    try testing.expect(!table.handleKey(.{ .code = .enter }));
    try testing.expectEqual(Status.active, table.status);
    table.selectable = false;
    try testing.expect(!table.handleKey(.{ .code = .up }));
}

test "a table without columns draws nothing" {
    try expectView(.{ .columns = &.{}, .rows = &people }, "");
}

test writeCell {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try writeCell(&w, "abc", 5, .center);
    try w.writeAll("|");
    try writeCell(&w, "abcdef", 4, .end);
    try w.writeAll("|");
    try writeCell(&w, "中文字", 4, .start);
    try writeCell(&w, "x", 0, .start);
    try testing.expectEqualStrings(" abc |abc…|中… ", w.buffered());
}

test "the mouse: the wheel moves, a click chooses a row" {
    var d: tui.testing.Driver(Table) = undefined;
    const table: Table = .{ .columns = &person_columns, .rows = &people, .border = null };
    d = try .init(testing.allocator, table, .{});
    defer d.deinit();
    try d.send(.{ .mouse = .{ .x = 0, .y = 0, .button = .wheel_down, .action = .press } });
    try testing.expectEqual(1, d.model().cursor);
    // Row 0 is the header; nothing happens there.
    try d.send(.{ .mouse = .{ .x = 0, .y = 0, .button = .left, .action = .press } });
    try testing.expect(!d.done());
    try d.send(.{ .mouse = .{ .x = 0, .y = 3, .button = .left, .action = .press } });
    try testing.expect(d.done());
    try testing.expectEqualStrings("Linus", d.model().selected().?[0]);
}

test "the mouse: a click maps to a row beside other panes and below a scrolled window" {
    const Side = struct {
        table: Table,

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            return m.table.update(msg);
        }

        pub fn view(m: *const @This(), w: *Writer) Writer.Error!void {
            var body: Writer.Allocating = .init(testing.allocator);
            defer body.deinit();
            try m.table.view(&body.writer);
            try w.writeAll("title\n");
            try tui.layout.joinHorizontal(w, .start, &.{ "left\npane", body.written() });
        }
    };
    var d: tui.testing.Driver(Side) = try .init(testing.allocator, .{ .table = .{
        .columns = &person_columns,
        .rows = &people,
        .height = 2,
    } }, .{});
    defer d.deinit();
    try d.press("down");
    try d.press("down");
    // Scrolled to rows 1 and 2; the border, header, and rule put row 2 on screen row 5.
    try d.send(.{ .mouse = .{ .x = 6, .y = 5, .button = .left, .action = .press } });
    try testing.expect(d.done());
    try testing.expectEqual(2, d.model().table.cursor);
    try testing.expectEqualDeep(people[2], d.model().table.selected().?);
}

test "filter narrows the rows, keeps the highlighted one, and an empty query shows all" {
    var table: Table = .{ .columns = &person_columns, .rows = &people, .height = 5 };
    defer table.freeFilter(testing.allocator);
    table.moveTo(1);
    const before = table.selected().?;
    try table.filterRows(testing.allocator, before[0][1..3]);
    try testing.expect(table.count() >= 1 and table.count() < people.len);
    try testing.expectEqualDeep(before, table.selected().?);
    try table.filterRows(testing.allocator, "no row has this");
    try testing.expectEqual(0, table.count());
    try testing.expectEqual(null, table.selected());
    try table.filterRows(testing.allocator, "");
    try testing.expectEqual(people.len, table.count());
}

/// Ten million rows that exist only as they are read, counting the reads.
const Virtual = struct {
    reads: usize = 0,
    text: [24]u8 = undefined,
    cells: [2][]const u8 = undefined,

    fn source(v: *Virtual) Source {
        return .{ .context = v, .count = lines, .row = line };
    }
    fn lines(_: *anyopaque) usize {
        return 10_000_000;
    }
    fn line(context: *anyopaque, index: usize) []const []const u8 {
        const v: *Virtual = @ptrCast(@alignCast(context));
        v.reads += 1;
        v.cells = .{ std.fmt.bufPrint(&v.text, "line {d}", .{index}) catch unreachable, "ok" };
        if (index == 9_999_999) v.cells[1] = "last";
        return &v.cells;
    }
};

test "rows from a source: ten million, read only as they are shown" {
    var virtual: Virtual = .{};
    var table: Table = .{
        .columns = &.{ .{ .title = "Line" }, .{ .title = "Status" } },
        .source = virtual.source(),
        .height = 3,
        .fit = .shown,
        .border = null,
    };
    table.moveTo(table.count() - 1);
    try expectView(table, "Line          Status\n" ++
        "line 9999997  ok    \nline 9999998  ok    \nline 9999999  last  ");
    // The three rows on screen were read to size the columns, then to draw them: none of
    // the other ten million.
    try testing.expectEqual(6, virtual.reads);
    try testing.expectEqualStrings("last", table.selected().?[1]);
}

test "filterRows reads a source's rows once each" {
    const Small = struct {
        var cells: [1][]const u8 = undefined;
        const names = [_][]const u8{ "alpha", "beta", "gamma", "alphabet" };
        fn len(_: *anyopaque) usize {
            return names.len;
        }
        fn at(_: *anyopaque, index: usize) []const []const u8 {
            cells = .{names[index]};
            return &cells;
        }
    };
    var table: Table = .{
        .columns = &.{.{ .title = "Name" }},
        .source = .{ .context = @ptrCast(&Small.cells), .count = Small.len, .row = Small.at },
    };
    defer table.freeFilter(testing.allocator);
    table.moveTo(3);
    try table.filterRows(testing.allocator, "ALPHA");
    try testing.expectEqual(2, table.count());
    try testing.expectEqualStrings("alphabet", table.selected().?[0]);
    try expectView(table, "╭──────────╮\n│ Name     │\n├──────────┤\n│ alpha    │\n" ++
        "│ alphabet │\n╰──────────╯");
}

test "a million rows: a frame reads only the rows on screen with fit = .shown" {
    const n = 1_000_000;
    const rows = try testing.allocator.alloc([]const []const u8, n);
    defer testing.allocator.free(rows);
    const cell: []const []const u8 = &.{ "target", "ok" };
    for (rows) |*row| row.* = cell;
    rows[n - 1] = &.{ "//last:one", "failed" };
    var table: Table = .{
        .columns = &.{ .{ .title = "Target" }, .{ .title = "Status" } },
        .rows = rows,
        .height = 3,
        .fit = .shown,
        .border = null,
    };
    defer table.freeFilter(testing.allocator);
    table.moveTo(n - 1);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try table.view(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "//last:one") != null);
    try table.filterRows(testing.allocator, "LAST");
    try testing.expectEqual(1, table.count());
    try testing.expectEqualStrings("failed", table.selected().?[1]);
}

const scores = [_][]const []const u8{
    &.{ "ada", "10" },
    &.{ "Bob", "9" },
    &.{ "cy", "10" },
    &.{ "Al", "100" },
};

test "s sorts by the focused column: ascending, descending, then as given" {
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Score", .@"align" = .end } },
        .rows = &scores,
        .border = null,
        .sortable = true,
        .gpa = testing.allocator,
    }, .{});
    defer d.deinit();
    defer d.model().freeFilter(testing.allocator);
    try d.expectFrame("Name      Score\nada          10\nBob           9\n" ++
        "cy           10\nAl          100");
    try d.press("l");
    try d.press("s");
    // As numbers, not text; the two tens keep their order.
    try d.expectFrame("Name    Score ▲\nBob           9\nada          10\n" ++
        "cy           10\nAl          100");
    try d.press("s");
    try d.expectFrame("Name    Score ▼\nAl          100\nada          10\n" ++
        "cy           10\nBob           9");
    try d.press("s");
    try d.expectFrame("Name      Score\nada          10\nBob           9\n" ++
        "cy           10\nAl          100");
    try testing.expectEqual(null, d.model().sort);
    // Text ignores case.
    try d.press("h");
    try d.press("s");
    try d.expectFrame("Name ▲    Score\nada          10\nAl          100\n" ++
        "Bob           9\ncy           10");
}

test "the highlight stays on its row; the sort holds through filterRows" {
    var table: Table = .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Score" } },
        .rows = &scores,
        .sortable = true,
        .gpa = testing.allocator,
    };
    defer table.freeFilter(testing.allocator);
    table.moveTo(3);
    try table.sortBy(.{ .column = 1, .order = .descending });
    try testing.expectEqualStrings("Al", table.selected().?[0]);
    try testing.expectEqual(0, table.cursor);
    try table.filterRows(testing.allocator, "10");
    try testing.expectEqual(3, table.count());
    try testing.expectEqualStrings("Al", table.rowAt(0)[0]);
    try testing.expectEqualStrings("cy", table.rowAt(2)[0]);
    try table.sortBy(null);
    // Still filtered, back in the rows' order.
    try testing.expectEqualStrings("ada", table.rowAt(0)[0]);
    try testing.expectEqual(3, table.count());
    try table.filterRows(testing.allocator, "");
    try testing.expectEqual(null, table.matches);
}

test "a custom compare" {
    const byLength = struct {
        fn order(_: usize, a: []const u8, b: []const u8) std.math.Order {
            return std.math.order(a.len, b.len);
        }
    }.order;
    var table: Table = .{
        .columns = &.{.{ .title = "Name" }},
        .rows = &scores,
        .gpa = testing.allocator,
        .compare = byLength,
    };
    defer table.freeFilter(testing.allocator);
    try table.sortBy(.{ .column = 0 });
    try testing.expectEqualStrings("cy", table.rowAt(0)[0]);
    try testing.expectEqualStrings("Al", table.rowAt(1)[0]);
    try testing.expectEqualStrings("Bob", table.rowAt(3)[0]);
}

test "a click on a title sorts; a source is told to sort its rows" {
    const Rows = struct {
        var asked: ?Sort = null;
        var calls: usize = 0;
        fn len(_: *anyopaque) usize {
            return scores.len;
        }
        fn at(_: *anyopaque, index: usize) []const []const u8 {
            return scores[index];
        }
        fn sort(_: *anyopaque, by: ?Sort) void {
            asked = by;
            calls += 1;
        }
    };
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Score" } },
        .source = .{
            .context = @ptrCast(&Rows.calls),
            .count = Rows.len,
            .row = Rows.at,
            .sort = Rows.sort,
        },
        .sortable = true,
    }, .{});
    defer d.deinit();
    try d.click(d.model().header_zone, 1);
    try testing.expectEqualDeep(Sort{ .column = 1 }, Rows.asked.?);
    try d.expectFrameContains("Score ▲");
    // The table leaves the order to the source.
    try d.expectFrameContains("│ ada    │ 10      │");
    try d.click(d.model().header_zone, 1);
    try d.click(d.model().header_zone, 1);
    try testing.expectEqual(null, Rows.asked);
    try testing.expectEqual(3, Rows.calls);
}

test "< and > resize the focused column; dragging the line after a title does too" {
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Age" } },
        .rows = &.{&.{ "Ada", "36" }},
        .resizable = true,
        .selectable = false,
    }, .{});
    defer d.deinit();
    try d.expectFrameContains("│ Name │ Age │");
    try d.press(">");
    try d.press(">");
    try d.expectFrameContains("│ Name   │ Age │");
    try d.press("l");
    try d.press("<");
    try d.expectFrameContains("│ Name   │ A… │");
    // Drag the line after "Name" (column 9 on the header row) two cells left.
    const edge = d.model().edge_zone;
    try d.click(edge, 0);
    try testing.expect(d.model().drag != null);
    try d.send(.{ .mouse = .{ .x = 7, .y = 1, .button = .left, .action = .motion } });
    try d.send(.{ .mouse = .{ .x = 7, .y = 1, .button = .left, .action = .release } });
    try testing.expectEqual(null, d.model().drag);
    try d.expectFrameContains("│ Name │ A… │");
    try testing.expectEqual(4, d.model().sized[0].?);
}

test "the order and the widths are kept between runs" {
    var table: Table = .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Year" } },
        .rows = &.{ &.{ "Zig", "2016" }, &.{ "C", "1972" } },
        .gpa = testing.allocator,
        .sortable = true,
    };
    defer table.freeFilter(testing.allocator);
    try table.sortBy(.{ .column = 1, .order = .descending });
    table.sized[0] = 7;
    const state = table.saveState();
    var again: Table = .{
        .columns = table.columns,
        .rows = table.rows,
        .gpa = testing.allocator,
        .sortable = true,
    };
    defer again.freeFilter(testing.allocator);
    again.restoreState(state);
    try testing.expectEqual(7, again.sized[0].?);
    try testing.expectEqualStrings("Zig", again.selected().?[0]);
    try testing.expectEqual(Sort.Order.descending, again.sort.?.order);
    // A state for other columns is left alone.
    var other: Table = .{ .columns = &.{.{ .title = "Only" }}, .gpa = testing.allocator };
    defer other.freeFilter(testing.allocator);
    other.restoreState(state);
    try testing.expectEqual(null, other.sort);
}
