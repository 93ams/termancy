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
//! widest columns narrow until the table fits the terminal's width; where it would leave
//! them under `least_width`, only the columns around the focused one (`column`) show, and
//! left/right (h/l) move to the others. Rows with fewer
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
//!
//! Editing, with `apply`, `gpa`, and columns that have `editable`: left/right (h/l) move
//! the focused cell, enter or f2 (or a double click on a cell) opens an editor in it
//! (`input`), enter commits, esc cancels, and tab and shift+tab commit and open the next
//! editable cell. A `toggle` cell flips between its two choices at once. The table never
//! changes the rows: it calls `apply` with an `Edit` (the row's index in `rows` or the
//! source, the column, the new text), which changes them or says why not; that, or the
//! column's own check, shows under the table. Ctrl+z and ctrl+y undo and redo applied
//! edits through `apply` again. A sorted table sorts again after an edit; a filtered one
//! keeps its rows until the program calls `filterRows` again. Asked plainly, a chosen row
//! offers a column to change and asks its new value. The editing keys are `keys`.
//!
//! ```zig
//! const Rows = struct {
//!     fn apply(context: ?*anyopaque, edit: Table.Edit) ?[]const u8 {
//!         const people: *People = @ptrCast(@alignCast(context.?));
//!         return people.set(edit.row, edit.column, edit.text); // null, or why not
//!     }
//! };
//! var table: Table = .{
//!     .columns = &.{ .{ .title = "Name", .editable = .{} },
//!         .{ .title = "Age", .editable = .{ .kind = .number } } },
//!     .rows = people.rows(),
//!     .gpa = gpa,
//!     .apply = .{ .context = &people, .apply = Rows.apply },
//! };
//! defer table.deinit();
//! ```

const std = @import("std");
const tui = @import("tui");
const Input = @import("input.zig");
const Writer = std.Io.Writer;

pub const Status = enum { active, submitted, canceled };

/// The most columns a table lays out.
pub const max_columns = 64;

/// The columns of text a column needing as much keeps on a narrow terminal, before others
/// are left out.
pub const least_width = 3;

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
/// Draw a scrollbar beside the rows when there are more than fit: in the border, or after the
/// last column.
scrollbar: bool = false,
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
/// Makes the edits to the program's rows; null: the table is read-only.
apply: ?Apply = null,
/// The editor open in the focused cell.
editor: ?Input = null,
/// The row and column of an editing table clicked last, while a second click there would
/// open its editor.
clicked: ?[2]usize = null,
/// Why the last edit was refused, shown under the table until the next key.
refusal: ?[]const u8 = null,
/// The edits applied, for ctrl+z and ctrl+y.
history: tui.History(Change) = .{},
/// The editing keys.
keys: tui.Keymap(Action) = default_keys,
messages: *const tui.Messages = &.english,

pub const Action = enum { edit, cancel, next_cell, previous_cell, undo, redo };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{ "enter", "f2" }, .action = .edit, .help = "edit" },
    .{ .keys = &.{"esc"}, .action = .cancel, .help = "cancel" },
    .{ .keys = &.{"tab"}, .action = .next_cell, .help = "next cell" },
    .{ .keys = &.{"shift+tab"}, .action = .previous_cell },
    .{ .keys = &.{"ctrl+z"}, .action = .undo, .help = "undo" },
    .{ .keys = &.{ "ctrl+y", "ctrl+Z" }, .action = .redo, .help = "redo" },
} };

/// A change for the program to make: cell `column` of row `row` (its index in `rows` or
/// the source, whatever the sort and filter) to `text`, borrowed for the call.
pub const Edit = struct { row: usize, column: usize, text: []const u8 };

pub const Apply = struct {
    context: ?*anyopaque = null,
    /// Changes the program's rows, or returns why not.
    apply: *const fn (context: ?*anyopaque, edit: Edit) ?[]const u8,
};

/// An edit applied, as `history` keeps it.
pub const Change = struct {
    row: usize,
    column: usize,
    before: []const u8,
    after: []const u8,

    pub fn deinit(change: *Change, gpa: std.mem.Allocator) void {
        gpa.free(change.before);
        gpa.free(change.after);
    }
};

/// How rows are sorted: by the cells of `column`.
pub const Sort = struct {
    column: usize,
    order: Order = .ascending,

    pub const Order = enum { ascending, descending };
};

/// The time between the clicks of a double click, at most.
const double_click: std.Io.Duration = .fromMilliseconds(400);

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
    /// Text drawn before row `index`'s first cell, inside its column (an outline's
    /// indentation and marker, as `treetable` draws); valid until the next call of
    /// `prefix`, which leaves what `row` returned alone.
    prefix: ?*const fn (context: *anyopaque, index: usize) []const u8 = null,
};

pub const Column = struct {
    title: []const u8,
    /// Columns of text; null fits the widest cell.
    width: ?usize = null,
    @"align": tui.layout.Position = .start,
    /// Whether and how its cells are edited; null: they are not.
    editable: ?Editable = null,
};

pub const Editable = struct {
    kind: Kind = .text,
    /// Why `text` cannot be the cell's, or null when it can.
    validate: ?*const fn (text: []const u8) ?[]const u8 = null,
    /// What a `choice` cell may be (offered as the editor's suggestions), or the two a
    /// `toggle` flips between (by default "true" and "false").
    choices: []const []const u8 = &.{},

    pub const Kind = enum { text, number, choice, toggle };

    fn options(editable: Editable) []const []const u8 {
        if (editable.kind == .toggle and editable.choices.len == 0) return &.{ "true", "false" };
        return editable.choices;
    }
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
    /// The focused cell of the highlighted row, when the table edits.
    focused_cell: tui.Style = .{ .fg = .{ .indexed = 212 }, .bold = true, .reverse = true },
    /// Why an edit was refused.
    refusal: tui.Style = .{ .fg = .{ .indexed = 203 } },
    editor: Input.Styles = .{},

    pub fn fromTheme(theme: tui.Theme) Styles {
        var focused = theme.title;
        focused.underline = true;
        var hover = theme.text;
        hover.underline = true;
        var cell = theme.selected;
        cell.reverse = true;
        return .{
            .focused_cell = cell,
            .refusal = theme.@"error",
            .editor = .fromTheme(theme),
            .hover = hover,
            .focused_header = focused,
            .header = theme.title,
            .cell = theme.text,
            .selected = theme.selected,
            .border = theme.border,
        };
    }
};

/// The scrollbar, when there is one.
fn bar(table: *const Table) ?tui.layout.Scrollbar {
    if (!table.scrollbar) return null;
    const start, const end = table.window();
    return .{ .total = table.count(), .shown = end - start, .offset = start };
}

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(table: *Table, theme: tui.Theme) void {
    table.styles = .fromTheme(theme);
    if (table.editor) |*editor| editor.styles = table.styles.editor;
}

/// Takes its words from `messages`.
pub fn useMessages(table: *Table, messages: *const tui.Messages) void {
    table.messages = messages;
}

/// Frees the editor and the edits kept for undo.
pub fn deinit(table: *Table) void {
    const gpa = table.gpa orelse return;
    table.closeEditor();
    table.history.deinit(gpa);
    table.history = .{};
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
        .paste => |text| {
            if (table.editor) |*editor| editor.insert(text) catch {};
            table.fitEditor();
            return .none;
        },
        .mouse => |mouse| return table.handleMouse(mouse),
        .resize => |size| {
            table.screen_height = size.height;
            table.screen_width = size.width;
            table.moveTo(table.cursor);
            table.fitEditor();
            return .none;
        },
        .tick => |id| {
            if (id == table.zone) table.clicked = null;
            return .none;
        },
        else => return .none,
    };
    // The terminal let the paste key through: read the clipboard into the cell.
    if (table.editor != null and key.matches("ctrl+v") and table.keys.match(key) == null) {
        return .paste;
    }
    if (table.handleEditKey(key)) return .none;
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
    if (table.handleEditKey(key)) return true;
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

/// Whether cells can be edited: `apply`, `gpa`, and a column that is `editable`.
pub fn canEdit(table: *const Table) bool {
    if (table.apply == null or table.gpa == null) return false;
    for (table.columns) |column| if (column.editable != null) return true;
    return false;
}

/// The editing keys (`keys`): while the editor is open it takes every key. Whether `key`
/// was taken.
fn handleEditKey(table: *Table, key: tui.input.Key) bool {
    table.refusal = null;
    const action = table.keys.match(key);
    if (table.editor) |*editor| {
        if (action) |taken| switch (taken) {
            .edit => _ = table.commit(),
            .cancel => table.closeEditor(),
            .next_cell => if (table.commit()) table.nextCell(1, true),
            .previous_cell => if (table.commit()) table.nextCell(-1, true),
            // The editor's own undo.
            .undo, .redo => _ = editor.handleKey(key),
        } else _ = editor.handleKey(key);
        table.fitEditor();
        return true;
    }
    if (!table.canEdit()) return false;
    switch (action orelse return false) {
        .edit => return table.openEditor(),
        .cancel => return false,
        .next_cell => table.nextCell(1, false),
        .previous_cell => table.nextCell(-1, false),
        .undo => table.undoEdit(.undo),
        .redo => table.undoEdit(.redo),
    }
    return true;
}

/// Opens the editor in the focused cell of the highlighted row, or flips a `toggle`;
/// whether the cell can be edited.
pub fn openEditor(table: *Table) bool {
    if (!table.canEdit() or table.cursor >= table.count()) return false;
    if (table.column >= @min(table.columns.len, max_columns)) return false;
    const editable = table.columns[table.column].editable orelse return false;
    const row = table.rowIndex(table.cursor);
    const cells = table.rowOf(row);
    const cell = if (table.column < cells.len) cells[table.column] else "";
    const choices = editable.options();
    if (editable.kind == .toggle) {
        const at = for (choices, 0..) |choice, i| {
            if (std.mem.eql(u8, choice, cell)) break i + 1;
        } else 0;
        _ = table.applyEdit(row, table.column, choices[at % choices.len]);
        return true;
    }
    const gpa = table.gpa.?;
    table.closeEditor();
    var editor: Input = .{
        .gpa = gpa,
        .prompt = "",
        .styles = table.styles.editor,
        .messages = table.messages,
        .suggestions = if (editable.kind == .choice) choices else &.{},
    };
    // Copied at once: a source's row lasts until its next call.
    editor.text.appendSlice(gpa, cell) catch return true;
    editor.cursor = cell.len;
    table.editor = editor;
    table.fitEditor();
    return true;
}

/// Gives the editor its column's width, which grows with the text unless it is fixed.
fn fitEditor(table: *Table) void {
    const editor = &(table.editor orelse return);
    var buffer: [max_columns]usize = undefined;
    const width = table.widths(&buffer)[table.column];
    const before = if (table.column == 0) table.prefixOf(table.rowIndex(table.cursor)) else "";
    const text = tui.width.of(editor.value()) + 1;
    editor.width = @max(width -| prefixWidth(before, text, width), 1);
    editor.scroll();
}

fn closeEditor(table: *Table) void {
    if (table.editor) |*editor| editor.deinit();
    table.editor = null;
}

/// Applies the editor's text to its cell and closes it; false, with the reason in
/// `refusal`, when the column's check or `apply` refuses it.
fn commit(table: *Table) bool {
    const text = table.editor.?.value();
    if (!table.applyEdit(table.rowIndex(table.cursor), table.column, text)) return false;
    table.closeEditor();
    return true;
}

/// Focuses the next editable cell after the focused one (`step` 1) or before it (-1), in
/// the next or previous row past the last or first, and with `open`, opens its editor
/// (a toggle is not flipped).
fn nextCell(table: *Table, step: isize, open: bool) void {
    if (table.nextEditable(@intCast(table.column), step)) |column| {
        table.column = column;
    } else {
        const was = table.cursor;
        table.moveBy(step);
        if (table.cursor == was) return;
        // From before the first column, or after the last.
        const edge: isize = if (step > 0) -1 else @intCast(@min(table.columns.len, max_columns));
        table.column = table.nextEditable(edge, step) orelse return;
    }
    if (open and table.columns[table.column].editable.?.kind != .toggle) _ = table.openEditor();
}

/// The first editable column after `from` in the direction of `step`.
fn nextEditable(table: *const Table, from: isize, step: isize) ?usize {
    const n: isize = @intCast(@min(table.columns.len, max_columns));
    var i = from + step;
    while (i >= 0 and i < n) : (i += step) {
        if (table.columns[@intCast(i)].editable != null) return @intCast(i);
    }
    return null;
}

/// Checks `text` for cell `column` of row `row` and has `apply` make the change,
/// remembering it for undo and sorting again; false, with `refusal` set, when refused.
fn applyEdit(table: *Table, row: usize, column: usize, text: []const u8) bool {
    const editable = table.columns[column].editable.?;
    if (table.check(editable, text)) |why| {
        table.refusal = why;
        return false;
    }
    const cells = table.rowOf(row);
    const old = if (column < cells.len) cells[column] else "";
    if (std.mem.eql(u8, old, text)) return true;
    const gpa = table.gpa.?;
    const before = gpa.dupe(u8, old) catch return false;
    const after = gpa.dupe(u8, text) catch {
        gpa.free(before);
        return false;
    };
    const change: Change = .{ .row = row, .column = column, .before = before, .after = after };
    if (table.send(row, column, after)) |why| {
        var dropped = change;
        dropped.deinit(gpa);
        table.refusal = why;
        return false;
    }
    _ = table.history.push(gpa, change, null);
    table.sortAgain(row);
    return true;
}

fn send(table: *Table, row: usize, column: usize, text: []const u8) ?[]const u8 {
    const to = table.apply.?;
    return to.apply(to.context, .{ .row = row, .column = column, .text = text });
}

/// Why `text` cannot be a cell of a column `editable` describes, or null.
fn check(table: *const Table, editable: Editable, text: []const u8) ?[]const u8 {
    const m = table.messages;
    switch (editable.kind) {
        .text => {},
        .number => _ = std.fmt.parseFloat(f64, std.mem.trim(u8, text, " ")) catch
            return m.not_a_number,
        .choice, .toggle => if (editable.options().len > 0) {
            for (editable.options()) |choice| {
                if (std.mem.eql(u8, choice, text)) break;
            } else return m.not_a_choice;
        },
    }
    const validate = editable.validate orelse return null;
    return validate(text);
}

/// Takes back the last edit applied, or makes again the last undone, through `apply`,
/// and highlights its cell.
fn undoEdit(table: *Table, way: enum { undo, redo }) void {
    const gpa = table.gpa orelse return;
    const steps = switch (way) {
        .undo => table.history.undoSteps(gpa),
        .redo => table.history.redoSteps(gpa),
    };
    // A table pushes one change a step.
    if (steps.len != 1) return;
    const change = steps[0];
    const text = if (way == .undo) change.before else change.after;
    if (table.send(change.row, change.column, text)) |why| {
        table.refusal = why;
        _ = switch (way) {
            .undo => table.history.redoSteps(gpa),
            .redo => table.history.undoSteps(gpa),
        };
        return;
    }
    table.column = change.column;
    table.sortAgain(change.row);
}

/// Sorts again after the rows changed, and highlights row `row` (an index into the
/// rows) where it is shown.
fn sortAgain(table: *Table, row: usize) void {
    if (table.sort) |sort| table.sortBy(sort) catch {};
    for (0..table.count()) |i| {
        if (table.rowIndex(i) == row) return table.moveTo(i);
    }
}

/// Left/right (h/l) focus a column, s sorts by it, < and > resize it, when the table
/// sorts or resizes; whether `key` was one of them.
fn handleColumnKey(table: *Table, key: tui.input.Key) bool {
    const n = @min(table.columns.len, max_columns);
    const left = key.matches("left") or key.matches("h");
    if (left or key.matches("right") or key.matches("l")) {
        if (!table.sortable and !table.resizable and !table.canEdit()) {
            // The keys are for the columns left out, if any.
            var buffer: [max_columns]usize = undefined;
            const laid = table.layout(&buffer);
            if (laid.last - laid.first == n) return false;
        }
        table.column = if (left) table.column -| 1 else @min(table.column + 1, n -| 1);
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
    const said = if (table.refusal == null) 0 else @max(table.refusalWraps(), 1);
    return @max(screen -| table.reserved -| table.chrome() -| said, 1);
}

/// The header, and with a border, the rules above, under, and below.
fn chrome(table: *const Table) usize {
    return if (table.border != null) 4 else 1;
}

/// The rows the refusal wraps to; 0 when they leave the table none, for a cut one.
fn refusalWraps(table: *const Table) usize {
    const wrapped: tui.Style = .{ .width = table.screen_width };
    const rows = wrapped.size(table.refusal orelse return 0).height;
    const screen = table.screen_height orelse return rows;
    return if (table.reserved + table.chrome() + rows < screen) rows else 0;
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
        for (labels) |label| try lines.say(label);
        return true;
    }
    table.status = .canceled;
    if (labels.len == 0) return false;
    const preset: []const usize = &.{table.cursor};
    const chosen = try lines.choose("", labels, .{ .preset = preset }) orelse return false;
    table.moveTo(chosen[0]);
    table.status = .submitted;
    if (table.canEdit()) try table.askEdit(lines);
    return true;
}

/// Offers the editable columns of the highlighted row, then asks the chosen one's new
/// text (an empty answer keeps it) until the table takes it.
fn askEdit(table: *Table, lines: *tui.plain.Lines) !void {
    const arena = lines.arena;
    var titles: std.ArrayList([]const u8) = .empty;
    var indexes: std.ArrayList(usize) = .empty;
    for (table.columns[0..@min(table.columns.len, max_columns)], 0..) |column, i| {
        if (column.editable == null) continue;
        try titles.append(arena, column.title);
        try indexes.append(arena, i);
    }
    const chosen = try lines.choose(table.messages.edit_column, titles.items, .{ .min = 0 }) orelse
        return;
    if (chosen.len == 0) return;
    const column = indexes.items[chosen[0]];
    const row = table.rowIndex(table.cursor);
    const cells = table.rowOf(row);
    const now = if (column < cells.len) cells[column] else "";
    var label: std.Io.Writer.Allocating = .init(arena);
    try label.writer.print("{s} (", .{table.columns[column].title});
    try tui.Messages.print(&label.writer, table.messages.enter_for, .{now});
    try label.writer.writeByte(')');
    table.column = column;
    var problem: ?[]const u8 = null;
    while (true) : (problem = table.refusal) {
        const answer = try lines.ask(label.written(), problem, false) orelse return;
        if (answer.len == 0 or table.applyEdit(row, column, answer)) return;
    }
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

/// The source's `prefix` for row `index` (of `rows` or the source), or none.
fn prefixOf(table: *const Table, index: usize) []const u8 {
    const from = table.source orelse return "";
    const prefix = from.prefix orelse return "";
    return prefix(from.context, index);
}

/// The index into `rows` of shown row `i`.
fn rowIndex(table: *const Table, i: usize) usize {
    return if (table.matches) |m| m[i] else i;
}

/// The width of each column, at most `max_columns` of them, narrowed to fit
/// `screen_width`; 0 for those there is no room for.
pub fn widths(table: *const Table, buffer: *[max_columns]usize) []usize {
    return table.layout(buffer).widths;
}

/// The columns' widths, and which of them show: from `first` up to `last`.
const Layout = struct { widths: []usize, first: usize, last: usize };

fn layout(table: *const Table, buffer: *[max_columns]usize) Layout {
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
        const before = tui.width.of(table.prefixOf(table.rowIndex(r)));
        const row = table.rowAt(r);
        for (table.columns[0..n], buffer[0..n], 0..) |column, *width, i| {
            const fixed = table.sized[i] != null or column.width != null;
            const extra = if (i == 0) before else 0;
            if (!fixed and i < row.len) width.* = @max(width.*, tui.width.of(row[i]) + extra);
        }
    };
    const columns = buffer[0..n];
    if (table.editor) |*editor| if (table.column < n and table.sized[table.column] == null and
        table.columns[table.column].width == null)
    {
        // Room for the text and the cursor after it.
        columns[table.column] = @max(columns[table.column], tui.width.of(editor.value()) + 1);
    };
    const limit = table.screen_width orelse return .{ .widths = columns, .first = 0, .last = n };
    // Leaves out the columns farthest from the focused one while the rest, as narrow as
    // they may get, do not fit.
    var first: usize = 0;
    var last = n;
    while (last - first > 1) {
        var least = table.around(last - first);
        for (columns[first..last]) |width| least += @min(width, least_width);
        if (least <= limit) break;
        const focused = @min(table.column, n - 1);
        if (focused - first >= last - focused) {
            columns[first] = 0;
            first += 1;
        } else {
            last -= 1;
            columns[last] = 0;
        }
    }
    var total = table.around(last - first);
    for (columns) |width| total += width;
    while (total > limit) : (total -= 1) {
        const widest = std.mem.indexOfMax(usize, columns);
        if (columns[widest] <= 1) break;
        columns[widest] -= 1;
    }
    return .{ .widths = columns, .first = first, .last = last };
}

/// The columns of the terminal `n` columns take beside their text.
fn around(table: *const Table, n: usize) usize {
    // Beside the cells: with a border, a space each side and a line between and around
    // them all; without, two spaces between.
    // A border has the scrollbar in it; without one, it comes after a space.
    const beside: usize = if (table.scrollbar) 2 else 0;
    return if (table.border != null) 3 * n + 1 else 2 * (n -| 1) + beside;
}

/// The columns `before` (`Source.prefix`) takes beside a cell of `text` columns in a column
/// of `width`: all it has, or where the text would have fewer than 8 left, only its end.
pub fn prefixWidth(before: []const u8, text: usize, width: usize) usize {
    const room = @max(width -| @min(text, 8), @min(width, 2));
    return @min(tui.width.of(before), room);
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
            if (table.canEdit()) return table.clickCell(hit.index, hit.x);
            table.moveTo(hit.index);
            table.status = .submitted;
            return .quit;
        },
        else => {},
    }
    return .none;
}

/// A click in an editing table focuses the cell clicked, after committing an open editor; a
/// second one there within `double_click` opens the cell's editor. The command is the timer
/// that ends the wait for it: without it (or the `.tick` it sends), a second click counts
/// however late it comes.
fn clickCell(table: *Table, row: usize, x: usize) tui.Cmd {
    table.refusal = null;
    const column = table.columnAt(x) orelse return .none;
    const here = row == table.cursor and column == table.column;
    const before = table.clicked;
    table.clicked = null;
    if (table.editor != null) {
        if (here or !table.commit()) return .none;
    } else if (here and std.meta.eql(before, [2]usize{ row, column })) {
        _ = table.openEditor();
        return .none;
    }
    table.moveTo(row);
    table.column = column;
    table.clicked = .{ row, column };
    return .after(table.zone, double_click);
}

/// The column at `x` columns into a row.
fn columnAt(table: *const Table, x: usize) ?usize {
    var buffer: [max_columns]usize = undefined;
    const laid = table.layout(&buffer);
    // As `writeRow` lays them out: a line (or two spaces) before each, and a border's
    // padding around them.
    var end: usize = 0;
    for (laid.widths[laid.first..laid.last], laid.first..) |width, i| {
        end += width + @as(usize, if (table.border != null) 3 else if (i > laid.first) 2 else 0);
        if (x < end) return i;
    }
    return null;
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
    const laid = table.layout(&buffer);
    const columns = laid.widths;
    if (columns.len == 0) return;
    const start, const end = table.window();
    if (table.border != null) {
        try table.rule(w, laid, .top);
        try w.writeByte('\n');
    }
    try table.writeHeader(w, laid);
    if (table.border != null) {
        try w.writeByte('\n');
        try table.rule(w, laid, .middle);
    }
    const editing = table.canEdit();
    const scrollbar = table.bar();
    for (start..end) |i| {
        var row = table.rowAt(i);
        try w.writeByte('\n');
        const highlighted = table.selectable and i == table.cursor;
        const style = if (highlighted)
            table.styles.selected
        else if (table.hover.index() == i) table.styles.hover else table.styles.cell;
        // The editor drawn in place of its cell.
        var cells: [max_columns][]const u8 = undefined;
        var drawn: [1024]u8 = undefined;
        if (highlighted and table.editor != null and table.column < columns.len) {
            for (cells[0..columns.len], 0..) |*cell, c| cell.* = if (c < row.len) row[c] else "";
            var editor: Writer = .fixed(&drawn);
            table.editor.?.view(&editor) catch {};
            cells[table.column] = editor.buffered();
            row = cells[0..columns.len];
        }
        const focus: ?usize = if (highlighted and editing) table.column else null;
        if (table.selectable) try tui.zone.begin(w, table.zone, @intCast(i));
        const beside: ?[]const u8 = if (scrollbar) |rows_bar|
            if (rows_bar.needed()) rows_bar.glyph(i - start) else null
        else
            null;
        const prefix = table.prefixOf(table.rowIndex(i));
        try table.writeRow(w, laid, row, style, focus, prefix, beside);
        if (table.selectable) try tui.zone.end(w);
    }
    if (table.border != null) {
        try w.writeByte('\n');
        try table.rule(w, laid, .bottom);
    }
    if (table.refusal) |why| {
        try w.writeByte('\n');
        if (table.refusalWraps() > 0) {
            try table.styles.refusal.paintWrapped(w, why, table.screen_width);
        } else try table.styles.refusal.paintCut(w, why, table.screen_width);
    }
}

/// The rows on screen: from `offset`, at most `shown()` of them.
fn window(table: *const Table) struct { usize, usize } {
    const total = table.count();
    const height = table.shown() orelse return .{ @min(table.offset, total), total };
    // A refusal under the table takes rows from it: the highlight stays in view.
    const offset = if (table.refusal != null)
        @max(table.offset, (table.cursor + 1) -| height)
    else
        table.offset;
    const end = @min(offset + height, total);
    return .{ @min(offset, end), end };
}

fn writeHeader(table: *const Table, w: *Writer, laid: Layout) Writer.Error!void {
    var titles: [max_columns][]const u8 = undefined;
    var marked: [max_columns][256]u8 = undefined;
    const columns = laid.widths;
    for (titles[0..columns.len], table.columns[0..columns.len], 0..) |*title, column, i| {
        title.* = column.title;
        const sort = table.sort orelse continue;
        if (sort.column != i) continue;
        const arrow = if (sort.order == .ascending) "▲" else "▼";
        title.* = std.fmt.bufPrint(&marked[i], "{s} {s}", .{ column.title, arrow }) catch
            column.title;
    }
    try table.writeRow(w, laid, titles[0..columns.len], table.styles.header, null, null, null);
}

fn writeRow(
    table: *const Table,
    w: *Writer,
    laid: Layout,
    cells: []const []const u8,
    row_style: tui.Style,
    /// The focused cell, drawn in `styles.focused_cell`.
    focus: ?usize,
    /// Before the first cell (`Source.prefix`); null for the header.
    prefix: ?[]const u8,
    /// The scrollbar's part beside the row.
    beside: ?[]const u8,
) Writer.Error!void {
    const header = prefix == null;
    // Inside a border, cells have a space on each side; without one, two spaces
    // separate them.
    const pad: []const u8 = if (table.border != null) " " else "";
    const marked = header and (table.sortable or table.resizable or table.canEdit());
    const first = laid.first;
    for (laid.widths[first..laid.last], first..) |width, i| {
        if (marked and i > first) try tui.zone.begin(w, table.edge_zone, @intCast(i - 1));
        if (table.border) |border| {
            try table.styles.border.paint(w, border.vertical);
        } else if (i > first) {
            try w.writeAll("  ");
        }
        if (marked and i > first) try tui.zone.end(w);
        const cell = if (i < cells.len) cells[i] else "";
        const style = if (marked and i == table.column)
            table.styles.focused_header
        else if (focus == i) table.styles.focused_cell else row_style;
        if (marked) try tui.zone.begin(w, table.header_zone, @intCast(i));
        try style.writeSgr(w);
        try w.writeAll(pad);
        const before = if (i == 0) prefix orelse "" else "";
        const indent = prefixWidth(before, tui.width.of(cell), width);
        try tui.width.truncateLeft(w, before, indent, "");
        try writeCell(w, cell, width - indent, table.columns[i].@"align");
        try w.writeAll(pad);
        if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
        if (marked) try tui.zone.end(w);
    }
    if (marked and table.border != null) {
        try tui.zone.begin(w, table.edge_zone, @intCast(laid.last - 1));
    }
    if (table.border) |border| {
        try table.styles.border.paint(w, beside orelse border.vertical);
    } else if (beside) |glyph| {
        try w.writeByte(' ');
        try table.styles.border.paint(w, glyph);
    }
    if (marked and table.border != null) try tui.zone.end(w);
}

const Edge = enum { top, middle, bottom };

fn rule(table: *const Table, w: *Writer, laid: Layout, edge: Edge) Writer.Error!void {
    const b = table.border.?;
    const glyphs: [3][]const u8 = switch (edge) {
        .top => .{ b.top_left, b.top, b.top_right },
        .middle => .{ b.left, b.cross, b.right },
        .bottom => .{ b.bottom_left, b.bottom, b.bottom_right },
    };
    try table.styles.border.writeSgr(w);
    try w.writeAll(glyphs[0]);
    for (laid.widths[laid.first..laid.last], 0..) |width, i| {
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

/// Rows a program owns and `apply` changes; it must not move once `rows` points into it.
const Sheet = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    cells: [3][3][]const u8 = .{
        .{ "Ada", "36", "true" },
        .{ "Grace", "85", "false" },
        .{ "Linus", "54", "true" },
    },
    rows: [3][]const []const u8 = undefined,
    edits: std.ArrayList(Edit) = .empty,

    fn init(sheet: *Sheet) void {
        for (&sheet.rows, &sheet.cells) |*row, *cells| row.* = cells;
    }

    fn deinit(sheet: *Sheet) void {
        sheet.arena.deinit();
    }

    fn apply(context: ?*anyopaque, edit: Edit) ?[]const u8 {
        const sheet: *Sheet = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, edit.text, "Nobody")) return "No such person";
        const text = sheet.arena.allocator().dupe(u8, edit.text) catch return "Out of memory";
        sheet.cells[edit.row][edit.column] = text;
        sheet.edits.append(sheet.arena.allocator(), .{
            .row = edit.row,
            .column = edit.column,
            .text = text,
        }) catch {};
        return null;
    }

    fn table(sheet: *Sheet) Table {
        return .{
            .columns = &.{
                .{ .title = "Name", .editable = .{} },
                .{ .title = "Age", .editable = .{ .kind = .number } },
                .{ .title = "Here", .editable = .{ .kind = .toggle } },
            },
            .rows = &sheet.rows,
            .border = null,
            .gpa = testing.allocator,
            .apply = .{ .context = sheet, .apply = apply },
        };
    }
};

test "editing a cell: enter opens it, enter commits through apply, esc cancels" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, sheet.table(), .{});
    defer d.deinit();
    try d.press("down");
    try d.press("enter");
    try testing.expect(d.model().editor != null);
    try d.press("backspace");
    try d.typeText("ie");
    try d.expectFrameContains("Gracie");
    try d.press("enter");
    try testing.expect(!d.done());
    try testing.expectEqual(null, d.model().editor);
    try testing.expectEqualStrings("Gracie", sheet.cells[1][0]);
    const edit: Edit = .{ .row = 1, .column = 0, .text = "Gracie" };
    try testing.expectEqualDeep(edit, sheet.edits.items[0]);
    // Esc closes the editor and leaves the cell; a second esc cancels the table.
    try d.press("f2");
    try d.typeText("xyz");
    try d.press("esc");
    try testing.expectEqualStrings("Gracie", sheet.cells[1][0]);
    try testing.expect(!d.done());
    try d.press("esc");
    try testing.expect(d.done());
}

test "refusals: the column's check and apply's, shown under the table" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, sheet.table(), .{});
    defer d.deinit();
    try d.press("l");
    try d.press("enter");
    try d.typeText("x");
    try d.press("enter");
    try d.expectFrameContains("Not a number");
    try testing.expect(d.model().editor != null);
    try d.press("backspace");
    try d.press("enter");
    try testing.expectEqual(null, d.model().editor);
    try d.press("h");
    try d.press("enter");
    try d.press("ctrl+u");
    try d.typeText("Nobody");
    try d.press("enter");
    try d.expectFrameContains("No such person");
    try testing.expectEqualStrings("Ada", sheet.cells[0][0]);
    try testing.expectEqual(0, sheet.edits.items.len);
}

test "tab commits and opens the next editable cell, into the next row; a toggle flips" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    var t = sheet.table();
    t.columns = &.{
        .{ .title = "Name", .editable = .{} },
        .{ .title = "Age" },
        .{ .title = "Here", .editable = .{ .kind = .toggle } },
    };
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, t, .{});
    defer d.deinit();
    try d.press("enter");
    try d.typeText("!");
    try d.press("tab");
    try testing.expectEqualStrings("Ada!", sheet.cells[0][0]);
    // Past Age, which is not editable, to Here: a toggle has no editor, and is not flipped.
    try testing.expectEqual(2, d.model().column);
    try testing.expectEqual(null, d.model().editor);
    try testing.expectEqualStrings("true", sheet.cells[0][2]);
    try d.press("enter");
    try testing.expectEqualStrings("false", sheet.cells[0][2]);
    // Past the last column, the next row's first.
    try d.press("tab");
    try testing.expectEqual(1, d.model().cursor);
    try testing.expectEqual(0, d.model().column);
    try d.press("enter");
    try testing.expectEqualStrings("Grace", d.model().editor.?.value());
    try d.press("shift+tab");
    try testing.expectEqual(0, d.model().cursor);
    try testing.expectEqual(2, d.model().column);
}

test "undo and redo go through apply, and Edit.row is the row's index when sorted and filtered" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    var t = sheet.table();
    t.sortable = true;
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, t, .{});
    defer d.deinit();
    defer d.model().freeFilter(testing.allocator);
    try d.model().sortBy(.{ .column = 1, .order = .descending });
    try d.model().filterRows(testing.allocator, "u");
    d.model().moveTo(0);
    // Linus (54), then Ada (36); Grace has no "u".
    try testing.expectEqual(2, d.model().count());
    try d.press("down");
    try d.press("l");
    try d.press("enter");
    try d.press("ctrl+u");
    try d.typeText("99");
    try d.press("enter");
    try testing.expectEqualDeep(Edit{ .row = 0, .column = 1, .text = "99" }, sheet.edits.items[0]);
    // Sorted again: Ada leads, still highlighted.
    try testing.expectEqualStrings("Ada", d.model().rowAt(0)[0]);
    try testing.expectEqualStrings("Ada", d.model().selected().?[0]);
    try d.press("down");
    try d.press("ctrl+z");
    try testing.expectEqualStrings("36", sheet.cells[0][1]);
    try testing.expectEqualStrings("Ada", d.model().selected().?[0]);
    try testing.expectEqualStrings("Linus", d.model().rowAt(0)[0]);
    try d.press("ctrl+y");
    try testing.expectEqualStrings("99", sheet.cells[0][1]);
    try testing.expect(!d.model().history.canRedo());
}

test "a refusal that would take the table's rows is cut to one" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    var table = sheet.table();
    table.border = .rounded;
    table.refusal = "an even number of bytes, please";
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, table, .{
        .program = .{ .size = .{ .width = 8, .height = 7 } },
    });
    defer d.deinit();
    const text = try d.frameText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqual(6, std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.endsWith(u8, text, "\nan even…"));
}

test "the mouse: a click focuses a cell, a double click opens its editor" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, sheet.table(), .{});
    defer d.deinit();
    // "Name   Age  Here": Age starts at column 7, on the row of Grace.
    try d.send(.{ .mouse = .{ .x = 8, .y = 2, .button = .left, .action = .press } });
    try testing.expect(!d.done());
    try testing.expectEqual(1, d.model().cursor);
    try testing.expectEqual(1, d.model().column);
    try testing.expectEqual(null, d.model().editor);
    // Too late for a double click, and a cell the keys moved to since the last click.
    try d.advance(.fromMilliseconds(500));
    try d.send(.{ .mouse = .{ .x = 8, .y = 2, .button = .left, .action = .press } });
    try testing.expectEqual(null, d.model().editor);
    try d.press("down");
    try d.send(.{ .mouse = .{ .x = 8, .y = 3, .button = .left, .action = .press } });
    try testing.expectEqual(null, d.model().editor);
    try d.send(.{ .mouse = .{ .x = 8, .y = 2, .button = .left, .action = .press } });
    try d.advance(.fromMilliseconds(300));
    try d.send(.{ .mouse = .{ .x = 8, .y = 2, .button = .left, .action = .press } });
    try testing.expectEqualStrings("85", d.model().editor.?.value());
    // A click elsewhere commits it.
    try d.press("backspace");
    try d.send(.{ .mouse = .{ .x = 1, .y = 3, .button = .left, .action = .press } });
    try testing.expectEqualStrings("8", sheet.cells[1][1]);
    try testing.expectEqual(2, d.model().cursor);
}

test "a source's rows are edited by index; paste goes to the editor" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    const Rows = struct {
        fn len(_: *anyopaque) usize {
            return 3;
        }
        fn at(context: *anyopaque, index: usize) []const []const u8 {
            const s: *Sheet = @ptrCast(@alignCast(context));
            return &s.cells[index];
        }
    };
    var t = sheet.table();
    t.rows = &.{};
    t.source = .{ .context = &sheet, .count = Rows.len, .row = Rows.at };
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, t, .{});
    defer d.deinit();
    try d.press("end");
    try d.press("enter");
    try d.press("ctrl+u");
    try d.send(.{ .paste = "Torvalds" });
    try d.press("enter");
    try testing.expectEqualStrings("Torvalds", sheet.cells[2][0]);
}

test "asked plainly: a row, then a column to change and its new text" {
    var sheet: Sheet = .{};
    defer sheet.deinit();
    sheet.init();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("2\n2\nold\n86\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var table = sheet.table();
    defer table.deinit();
    try testing.expect(try table.askPlainly(&lines));
    try testing.expectEqualStrings("86", sheet.cells[1][1]);
    try testing.expect(std.mem.endsWith(u8, out.written(), "Change a column:\n1) Name\n2) Age\n" ++
        "3) Here\nNumber (1-3, enter for none): Age (enter for 85): Not a number\n" ++
        "Age (enter for 85): "));
}

test "a terminal too narrow for the columns shows those around the focused one" {
    var d: tui.testing.Driver(Table) = try .init(testing.allocator, .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Age" }, .{ .title = "City" } },
        .rows = &.{ &.{ "Ada", "36", "London" }, &.{ "Grace", "85", "New York" } },
    }, .{ .program = .{ .size = .{ .width = 14, .height = 10 } } });
    defer d.deinit();
    try d.expectFrame("╭──────┬─────╮\n│ Name │ Age │\n├──────┼─────┤\n" ++
        "│ Ada  │ 36  │\n│ Gra… │ 85  │\n╰──────┴─────╯");
    try d.press("right");
    try d.press("right");
    try d.expectFrame("╭─────┬──────╮\n│ Age │ City │\n├─────┼──────┤\n" ++
        "│ 36  │ Lon… │\n│ 85  │ New… │\n╰─────┴──────╯");
    // One column, down to five columns of terminal.
    try d.resize(.{ .width = 5, .height = 10 });
    try d.expectFrame("╭───╮\n│ … │\n├───┤\n│ … │\n│ … │\n╰───╯");
    // With room for all, the keys that move between columns do nothing.
    try d.resize(.{ .width = 40, .height = 10 });
    try d.press("left");
    try testing.expectEqual(2, d.model().column);
}

test "a scrollbar in the border, or after the last column" {
    var table: Table = .{
        .columns = &.{.{ .title = "N" }},
        .rows = &.{ &.{"1"}, &.{"2"}, &.{"3"}, &.{"4"} },
        .height = 2,
        .scrollbar = true,
        .border = null,
    };
    table.moveTo(3);
    try expectView(table, "N\n3 │\n4 █");
    table.border = .rounded;
    try expectView(table, "╭───╮\n│ N │\n├───┤\n│ 3 │\n│ 4 █\n╰───╯");
    table.moveTo(0);
    try expectView(table, "╭───╮\n│ N │\n├───┤\n│ 1 █\n│ 2 │\n╰───╯");
    table.height = 4;
    table.border = null;
    try expectView(table, "N\n1\n2\n3\n4");
}
