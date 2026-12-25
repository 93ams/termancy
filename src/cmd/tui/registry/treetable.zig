//! A table whose rows have children: the first column is an outline, indented a level at
//! a time, with ▸ before a collapsed row and ▾ before an expanded one. It is a `table`
//! (columns, sorting, resizing, editing, the mouse, and drawing only the rows on screen)
//! over rows it keeps as a tree.
//!
//! ```zig
//! const columns: []const Table.Column = &.{ .{ .title = "Name" }, .{ .title = "Size" } };
//! var tt: TreeTable = try .init(gpa, .{ .columns = columns });
//! defer tt.deinit();
//! const src = try tt.add(null, &.{ "src", "" }, .{});
//! _ = try tt.add(src, &.{ "main.zig", "4 KB" }, .{});
//! _ = try tt.add(null, &.{ "vendor", "" }, .{ .lazy = true }); // children from `load`
//! tt.sync();
//! ```
//!
//! Keys (`keys`): right expands, or moves to the first child of an expanded row; left
//! collapses, or moves to the parent; space toggles; a click on a marker toggles. The
//! others are the table's (h/l focus a column). A row added `lazy` has children that
//! are not there yet: expanding it calls `load`, and its marker is "⋯" until the program
//! has added them and called `loaded` (then or later, after background work).
//!
//! Rows are known by id, the order they were added in, which is also `Edit.row` when the
//! table edits; `node(id)` is the row. Sorting orders each row's children among
//! themselves. `setQuery(query)` shows the rows with a cell containing the query (ignoring
//! ASCII case) and their ancestors, opened whether expanded or not (rows not loaded are
//! not searched). After adding rows or changing cells by hand, call `sync`; `update` and
//! `handleKey` do it themselves.

const std = @import("std");
const tui = @import("tui");
const Table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const TreeTable = @This();

/// The table drawn. Set its columns, styles, keys, and editing as for a `table`; its
/// `source` and `matches` are the tree table's, so do not call its `filterRows`.
table: Table,
gpa: Allocator,
/// Where the rows are, behind a pointer the table's source keeps.
store: *Store,
/// Asked for a lazy row's children when it is first expanded.
load: ?Load = null,
keys: tui.Keymap(Action) = default_keys,

/// The deepest outline drawn; deeper rows draw at this depth.
pub const max_depth = 32;

pub const Action = enum { expand, collapse, toggle };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"right"}, .action = .expand, .help = "expand" },
    .{ .keys = &.{"left"}, .action = .collapse, .help = "collapse" },
    .{ .keys = &.{"space"}, .action = .toggle, .help = "toggle" },
} };

pub const Load = struct {
    context: ?*anyopaque = null,
    /// Starts loading row `id`'s children: `add` them, then `loaded(id)`, now or later.
    load: *const fn (context: ?*anyopaque, tree: *TreeTable, id: usize) void,
};

pub const Node = struct {
    /// Borrowed from the program, which changes them as it applies edits.
    cells: []const []const u8,
    parent: ?usize,
    depth: usize,
    children: std.ArrayList(usize) = .empty,
    expanded: bool = false,
    children_state: ChildrenState = .loaded,
    /// Written as the tree filters: a descendant matches the query.
    has_match: bool = false,

    pub const ChildrenState = enum { loaded, unloaded, loading };

    pub fn hasChildren(n: *const Node) bool {
        return n.children.items.len > 0 or n.children_state != .loaded;
    }
};

pub const Store = struct {
    nodes: std.ArrayList(Node) = .empty,
    roots: std.ArrayList(usize) = .empty,
    sort: ?Table.Sort = null,
    query: []const u8 = "",
    /// The rows shown must be listed again; and sorted first.
    stale: bool = true,
    unsorted: bool = false,
    prefix: [2 * max_depth + 4]u8 = undefined,

    fn count(context: *anyopaque) usize {
        const store: *Store = @ptrCast(@alignCast(context));
        return store.nodes.items.len;
    }

    fn row(context: *anyopaque, id: usize) []const []const u8 {
        const store: *Store = @ptrCast(@alignCast(context));
        return store.nodes.items[id].cells;
    }

    fn sortBy(context: *anyopaque, sort: ?Table.Sort) void {
        const store: *Store = @ptrCast(@alignCast(context));
        store.sort = sort;
        store.unsorted = true;
        store.stale = true;
    }

    fn prefixOf(context: *anyopaque, id: usize) []const u8 {
        const store: *Store = @ptrCast(@alignCast(context));
        const n = &store.nodes.items[id];
        const indent = 2 * @min(n.depth, max_depth);
        @memset(store.prefix[0..indent], ' ');
        const marker = if (!n.hasChildren())
            "  "
        else if (n.children_state == .loading)
            "⋯ "
        else if (n.expanded or store.query.len > 0)
            "▾ "
        else
            "▸ ";
        @memcpy(store.prefix[indent..][0..marker.len], marker);
        return store.prefix[0 .. indent + marker.len];
    }
};

/// A tree table drawing `table`, with no rows yet.
pub fn init(gpa: Allocator, table: Table) Allocator.Error!TreeTable {
    const store = try gpa.create(Store);
    store.* = .{};
    var tt: TreeTable = .{ .table = table, .gpa = gpa, .store = store };
    tt.table.source = .{
        .context = store,
        .count = Store.count,
        .row = Store.row,
        .sort = Store.sortBy,
        .prefix = Store.prefixOf,
    };
    if (tt.table.gpa == null) tt.table.gpa = gpa;
    tt.table.matches = try gpa.alloc(usize, 0);
    tt.table.filtered = true;
    return tt;
}

pub fn deinit(tt: *TreeTable) void {
    tt.table.freeFilter(tt.gpa);
    tt.table.deinit();
    for (tt.store.nodes.items) |*n| n.children.deinit(tt.gpa);
    tt.store.nodes.deinit(tt.gpa);
    tt.store.roots.deinit(tt.gpa);
    tt.gpa.destroy(tt.store);
    tt.* = undefined;
}

pub const AddOptions = struct {
    /// Its children come from `load` when it is first expanded.
    lazy: bool = false,
    expanded: bool = false,
};

/// Adds a row with `cells` (borrowed) under `parent` (null: at the top), last among its
/// siblings; its id.
pub fn add(
    tt: *TreeTable,
    parent: ?usize,
    cells: []const []const u8,
    options: AddOptions,
) Allocator.Error!usize {
    const store = tt.store;
    const id = store.nodes.items.len;
    const siblings = if (parent) |p| &store.nodes.items[p].children else &store.roots;
    try siblings.append(tt.gpa, id);
    errdefer _ = siblings.pop();
    try store.nodes.append(tt.gpa, .{
        .cells = cells,
        .parent = parent,
        .depth = if (parent) |p| store.nodes.items[p].depth + 1 else 0,
        .expanded = options.expanded,
        .children_state = if (options.lazy) .unloaded else .loaded,
    });
    store.unsorted = true;
    store.stale = true;
    return id;
}

/// Says row `id`'s children have all been added: it draws them instead of "⋯".
pub fn loaded(tt: *TreeTable, id: usize) void {
    tt.store.nodes.items[id].children_state = .loaded;
    tt.store.stale = true;
}

/// Row `id`; valid until the next `add`.
pub fn node(tt: *const TreeTable, id: usize) *Node {
    return &tt.store.nodes.items[id];
}

/// The id of the highlighted row; null when none are shown.
pub fn current(tt: *const TreeTable) ?usize {
    const shown = tt.table.matches.?;
    return if (tt.table.cursor < shown.len) shown[tt.table.cursor] else null;
}

/// Shows only the rows with a cell containing `query` (borrowed), and their ancestors;
/// empty shows them all.
pub fn setQuery(tt: *TreeTable, query: []const u8) void {
    tt.store.query = query;
    tt.store.stale = true;
    tt.sync();
}

/// Opens row `id`, asking `load` for its children the first time when it is lazy.
pub fn expand(tt: *TreeTable, id: usize) void {
    const n = tt.node(id);
    if (!n.hasChildren() or n.expanded) return;
    n.expanded = true;
    tt.store.stale = true;
    if (n.children_state != .unloaded) return;
    n.children_state = .loading;
    if (tt.load) |from| from.load(from.context, tt, id);
}

pub fn collapse(tt: *TreeTable, id: usize) void {
    tt.node(id).expanded = false;
    tt.store.stale = true;
}

/// Takes the tree's keys, then the table's; never quits (see `update`).
pub fn handleKey(tt: *TreeTable, key: tui.input.Key) bool {
    defer tt.sync();
    if (tt.table.editor == null) if (tt.keys.match(key)) |action| {
        tt.act(action);
        return true;
    };
    return tt.table.handleKey(key);
}

/// As a program of its own: the tree's keys and clicks on markers, then the table's
/// `update` (enter chooses a row, esc cancels).
pub fn update(tt: *TreeTable, msg: tui.Msg) tui.Cmd {
    defer tt.sync();
    switch (msg) {
        .key => |key| if (tt.table.editor == null) if (tt.keys.match(key)) |action| {
            tt.act(action);
            return .none;
        },
        .mouse => |mouse| if (tt.markerAt(mouse)) |id| {
            if (tt.node(id).expanded) tt.collapse(id) else tt.expand(id);
            return .none;
        },
        else => {},
    }
    return tt.table.update(msg);
}

fn act(tt: *TreeTable, action: Action) void {
    const id = tt.current() orelse return;
    const n = tt.node(id);
    const open = n.expanded or tt.store.query.len > 0;
    switch (action) {
        .expand => if (!n.hasChildren()) {} else if (open) tt.table.moveBy(1) else tt.expand(id),
        .collapse => if (n.hasChildren() and n.expanded)
            tt.collapse(id)
        else if (n.parent) |parent| {
            for (tt.table.matches.?, 0..) |shown, i| if (shown == parent) tt.table.moveTo(i);
        },
        .toggle => if (n.expanded) tt.collapse(id) else tt.expand(id),
    }
}

/// The row whose marker a left press is on, when the editor is closed.
fn markerAt(tt: *TreeTable, mouse: tui.input.Mouse) ?usize {
    if (mouse.button != .left or mouse.action != .press or tt.table.editor != null) return null;
    const hit = mouse.inZone(tt.table.zone) orelse return null;
    const shown = tt.table.matches.?;
    if (hit.index >= shown.len) return null;
    const id = shown[hit.index];
    const n = tt.node(id);
    // The end of the indentation, which the table may have cut (or scrolled out).
    var buffer: [Table.max_columns]usize = undefined;
    const width = tt.table.widths(&buffer)[0];
    const before = tt.table.source.?.prefix.?(tt.table.source.?.context, id);
    const text = if (n.cells.len > 0) tui.width.of(n.cells[0]) else 0;
    const end = Table.prefixWidth(before, text, width) +
        @as(usize, if (tt.table.border != null) 2 else 0);
    if (width == 0) return null;
    const start = end -| 2;
    if (!n.hasChildren() or hit.x < start or hit.x >= end) return null;
    tt.table.moveTo(hit.index);
    return id;
}

/// Lists the rows shown again after rows were added, opened, closed, sorted, filtered,
/// or changed, keeping the highlight on its row.
pub fn sync(tt: *TreeTable) void {
    const store = tt.store;
    if (!store.stale) return;
    const was = tt.current();
    if (store.unsorted) {
        tt.sortSiblings(store.roots.items);
        for (store.nodes.items) |*n| tt.sortSiblings(n.children.items);
        store.unsorted = false;
    }
    if (store.query.len > 0) _ = tt.mark(store.roots.items);
    var shown: std.ArrayList(usize) = .empty;
    // Without memory, the rows shown stay as they were.
    tt.list(&shown, store.roots.items) catch return shown.deinit(tt.gpa);
    const owned = shown.toOwnedSlice(tt.gpa) catch return shown.deinit(tt.gpa);
    store.stale = false;
    tt.table.freeFilter(tt.gpa);
    tt.table.matches = owned;
    tt.table.filtered = true;
    var cursor = tt.table.cursor;
    if (was) |id| for (tt.table.matches.?, 0..) |row, i| {
        if (row == id) cursor = i;
    };
    tt.table.moveTo(cursor);
}

fn list(tt: *TreeTable, shown: *std.ArrayList(usize), ids: []const usize) Allocator.Error!void {
    const filtering = tt.store.query.len > 0;
    for (ids) |id| {
        const n = tt.node(id);
        if (filtering and !n.has_match and !tt.matches(id)) continue;
        try shown.append(tt.gpa, id);
        const open = if (filtering) n.has_match else n.expanded;
        if (open and n.children_state == .loaded) try tt.list(shown, n.children.items);
    }
}

fn matches(tt: *const TreeTable, id: usize) bool {
    for (tt.node(id).cells) |cell| {
        if (std.ascii.findIgnoreCase(cell, tt.store.query) != null) return true;
    }
    return false;
}

/// Sets `has_match` on `ids` and their descendants; whether any of them matches.
fn mark(tt: *TreeTable, ids: []const usize) bool {
    var any = false;
    for (ids) |id| {
        const n = tt.node(id);
        n.has_match = n.children_state == .loaded and tt.mark(n.children.items);
        if (n.has_match or tt.matches(id)) any = true;
    }
    return any;
}

/// Orders siblings by the table's sort, ties (and no sort) in the order added.
fn sortSiblings(tt: *TreeTable, ids: []usize) void {
    std.mem.sort(usize, ids, tt, lessSibling);
}

fn lessSibling(tt: *TreeTable, a: usize, b: usize) bool {
    const sort = tt.store.sort orelse return a < b;
    const ra = tt.node(a).cells;
    const rb = tt.node(b).cells;
    const ca = if (sort.column < ra.len) ra[sort.column] else "";
    const cb = if (sort.column < rb.len) rb[sort.column] else "";
    const order = if (tt.table.compare) |compare|
        compare(sort.column, ca, cb)
    else
        Table.compareCells(ca, cb);
    return switch (order) {
        .eq => a < b,
        .lt => sort.order == .ascending,
        .gt => sort.order == .descending,
    };
}

pub fn view(tt: *const TreeTable, w: *Writer) Writer.Error!void {
    return tt.table.view(w);
}

/// Asks plainly as the table does, the rows shown in order.
pub fn askPlainly(tt: *TreeTable, lines: *tui.plain.Lines) !bool {
    return tt.table.askPlainly(lines);
}

pub fn useTheme(tt: *TreeTable, theme: tui.Theme) void {
    tt.table.useTheme(theme);
}

pub fn useMessages(tt: *TreeTable, messages: *const tui.Messages) void {
    tt.table.useMessages(messages);
}

pub const State = Table.State;
pub const Styles = Table.Styles;

pub fn saveState(tt: *const TreeTable) State {
    return tt.table.saveState();
}

pub fn restoreState(tt: *TreeTable, state: State) void {
    tt.table.restoreState(state);
    tt.sync();
}

const testing = std.testing;

/// src (lib (a.zig, b.zig), main.zig), build.zig, with sizes.
fn sample() !TreeTable {
    var tt: TreeTable = try .init(testing.allocator, .{
        .columns = &.{ .{ .title = "Name" }, .{ .title = "Size", .@"align" = .end } },
        .border = null,
        .sortable = true,
    });
    errdefer tt.deinit();
    const src = try tt.add(null, &.{ "src", "30" }, .{});
    const lib = try tt.add(src, &.{ "lib", "20" }, .{});
    _ = try tt.add(lib, &.{ "b.zig", "5" }, .{});
    _ = try tt.add(lib, &.{ "a.zig", "15" }, .{});
    _ = try tt.add(src, &.{ "main.zig", "10" }, .{});
    _ = try tt.add(null, &.{ "build.zig", "2" }, .{});
    tt.sync();
    return tt;
}

test "right expands and enters, left collapses and goes to the parent, space toggles" {
    var d: tui.testing.Driver(TreeTable) = try .init(testing.allocator, try sample(), .{});
    defer d.deinit();
    try d.expectFrame("Name           Size\n▸ src            30\n  build.zig       2");
    try d.press("right");
    try d.press("right");
    try d.press("space");
    try d.expectFrame("Name            Size\n▾ src             30\n  ▾ lib           20\n" ++
        "      b.zig        5\n      a.zig       15\n    main.zig      10\n" ++
        "  build.zig        2");
    try d.press("right");
    try testing.expectEqualStrings("b.zig", d.model().node(d.model().current().?).cells[0]);
    try d.press("left");
    try d.press("left");
    try testing.expectEqualStrings("lib", d.model().node(d.model().current().?).cells[0]);
    try d.expectFrameContains("▸ lib");
    try d.press("left");
    try testing.expectEqual(0, d.model().table.cursor);
    try testing.expect(!d.done());
}

test "sorting orders siblings within their parent; a click on a marker toggles" {
    var tt = try sample();
    tt.expand(0);
    tt.expand(1);
    tt.sync();
    var d: tui.testing.Driver(TreeTable) = try .init(testing.allocator, tt, .{});
    defer d.deinit();
    try d.press("l");
    try d.press("s");
    try d.expectFrame("Name          Size ▲\n  build.zig        2\n▾ src             30\n" ++
        "    main.zig      10\n  ▾ lib           20\n      b.zig        5\n" ++
        "      a.zig       15");
    // The marker of lib: two cells in, on screen row 4.
    try d.send(.{ .mouse = .{ .x = 2, .y = 4, .button = .left, .action = .press } });
    try d.expectFrameContains("  ▸ lib           20");
    try testing.expect(!d.done());
    try d.press("s");
    try d.press("s");
    try d.expectFrameContains("▾ src             30\n  ▸ lib           20\n    main.zig      10\n");
}

test "a filter shows the matching rows and their ancestors, opened" {
    var tt = try sample();
    defer tt.deinit();
    tt.setQuery("A.ZIG");
    try testing.expectEqual(3, tt.table.count());
    try testing.expectEqualStrings("a.zig", tt.node(tt.table.matches.?[2]).cells[0]);
    try testing.expect(!tt.node(0).expanded);
    tt.setQuery("");
    try testing.expectEqual(2, tt.table.count());
}

test "lazy rows: loaded at once, or later with a marker meanwhile" {
    const Loader = struct {
        asked: ?usize = null,
        fn load(context: ?*anyopaque, tree: *TreeTable, id: usize) void {
            const loader: *@This() = @ptrCast(@alignCast(context.?));
            loader.asked = id;
            if (tree.node(id).cells[0][0] == 'n') {
                _ = tree.add(id, &.{ "now.txt", "1" }, .{}) catch return;
                tree.loaded(id);
            }
        }
    };
    var loader: Loader = .{};
    var tt: TreeTable = try .init(testing.allocator, .{
        .columns = &.{.{ .title = "Name" }},
        .border = null,
    });
    tt.load = .{ .context = &loader, .load = Loader.load };
    const later = try tt.add(null, &.{"later"}, .{ .lazy = true });
    _ = try tt.add(null, &.{"now"}, .{ .lazy = true });
    tt.sync();
    var d: tui.testing.Driver(TreeTable) = try .init(testing.allocator, tt, .{});
    defer d.deinit();
    try d.expectFrame("Name   \n▸ later\n▸ now  ");
    try d.press("right");
    try testing.expectEqual(later, loader.asked.?);
    try d.expectFrame("Name   \n⋯ later\n▸ now  ");
    try d.press("down");
    try d.press("right");
    try d.expectFrame("Name       \n⋯ later    \n▾ now      \n    now.txt");
    // The program's work is done.
    _ = try d.model().add(later, &.{"late.txt"}, .{});
    d.model().loaded(later);
    try d.press("up");
    try d.expectFrame("Name        \n▾ later     \n    late.txt\n▾ now       \n    now.txt ");
}

test "edits name rows by id, which stays when rows open and close" {
    const Names = struct {
        cells: [3][1][]const u8 = .{ .{"a"}, .{"b"}, .{"c"} },
        fn apply(context: ?*anyopaque, edit: Table.Edit) ?[]const u8 {
            const names: *@This() = @ptrCast(@alignCast(context.?));
            names.cells[edit.row][0] = if (std.mem.eql(u8, edit.text, "x")) "x" else "?";
            return null;
        }
    };
    var names: Names = .{};
    var tt: TreeTable = try .init(testing.allocator, .{
        .columns = &.{.{ .title = "Name", .editable = .{} }},
        .border = null,
        .apply = .{ .context = &names, .apply = Names.apply },
    });
    const a = try tt.add(null, &names.cells[0], .{ .expanded = true });
    _ = try tt.add(a, &names.cells[1], .{});
    _ = try tt.add(null, &names.cells[2], .{});
    tt.sync();
    var d: tui.testing.Driver(TreeTable) = try .init(testing.allocator, tt, .{});
    defer d.deinit();
    try d.press("end");
    try d.press("enter");
    // The editor starts with the cell, not its outline.
    try testing.expectEqualStrings("c", d.model().table.editor.?.value());
    try d.press("backspace");
    try d.typeText("x");
    try d.press("enter");
    try testing.expectEqualStrings("x", names.cells[2][0]);
    try d.press("home");
    try d.press("left");
    try testing.expectEqual(2, d.model().table.count());
    try d.press("ctrl+z");
    try testing.expectEqualStrings("?", names.cells[2][0]);
}

test "a large tree draws only the rows on screen" {
    var tt: TreeTable = try .init(testing.allocator, .{
        .columns = &.{.{ .title = "Line" }},
        .border = null,
        .height = 2,
        .fit = .shown,
    });
    defer tt.deinit();
    const root = try tt.add(null, &.{"all"}, .{ .expanded = true });
    for (0..10_000) |_| _ = try tt.add(root, &.{"line"}, .{});
    _ = try tt.add(root, &.{"last"}, .{});
    tt.sync();
    tt.table.moveTo(tt.table.count() - 1);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tt.view(&out.writer);
    var plain: Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    try tui.ansi.strip(&plain.writer, out.written());
    try testing.expectEqualStrings("Line    \n    line\n    last", plain.written());
}

test "deep rows on a narrow terminal keep room for the text, and their markers work" {
    var tt: TreeTable = try .init(testing.allocator, .{ .columns = &.{.{ .title = "Name" }} });
    var parent: ?usize = null;
    for (0..8) |_| parent = try tt.add(parent, &.{"directory"}, .{ .expanded = true });
    _ = try tt.add(parent, &.{"leaf"}, .{});
    tt.sync();
    var d: tui.testing.Driver(TreeTable) = try .init(testing.allocator, tt, .{
        .program = .{ .size = .{ .width = 20, .height = 16 } },
    });
    defer d.deinit();
    try d.expectFrameContains("│       ▾ directo… │\n│             leaf │");
    const row = try d.zoneAt(d.model().table.zone, 7);
    try d.mouse(row.x + 8, row.y, .left, .press);
    try testing.expectEqual(8, d.model().table.count());
}
