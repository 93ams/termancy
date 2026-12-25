//! A tree that expands and collapses, with a cursor: files, outlines, nested settings.
//!
//! ```zig
//! var nodes = [_]Tree.Node{
//!     .{ .label = "src", .children = &src_nodes, .expanded = true },
//!     .{ .label = "build.zig" },
//! };
//! var tree: Tree = .{ .roots = &nodes, .height = 10 };
//! _ = tree.update(msg); // up/down, j/k, right/l, left/h, enter/space, home/end
//! const node = tree.current(); // *Tree.Node
//! ```
//!
//! The nodes are the caller's, and `expanded` lives in them, so a tree can be built from
//! any data and its state survives being redrawn. Keys: up/down (j/k) move; right (l)
//! expands, or moves to the first child of an expanded node; left (h) collapses, or moves
//! to the parent; enter and space toggle. Like `list`, the tree never quits: the model
//! that embeds it decides what choosing means. Nesting deeper than `max_depth` is not
//! shown.
//!
//! Filtering: with a `query`, only the nodes whose label contains it (ignoring ASCII
//! case) are shown, with their ancestors, opened whether expanded or not; set it, then
//! `moveTo(0)`. Only the rows on screen are drawn, however many nodes there are.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

const Tree = @This();

roots: []Node,
/// The index of the highlighted row among the visible ones.
cursor: usize = 0,
/// The first visible row shown.
offset: usize = 0,
/// The most rows shown at once.
height: usize = 10,
/// Shows only the nodes whose label contains it, and their ancestors; empty for all.
query: []const u8 = "",
/// The terminal's width, from the last resize; rows are cut to fit.
width: ?usize = null,
styles: Styles = .{},

pub const max_depth = 32;

pub const Node = struct {
    label: []const u8,
    children: []Node = &.{},
    expanded: bool = false,
    /// For the caller: what the node stands for.
    data: usize = 0,
    /// Written by the tree as it filters: a descendant's label contains the query.
    has_match: bool = false,

    pub fn isLeaf(node: *const Node) bool {
        return node.children.len == 0;
    }
};

pub const Styles = struct {
    cursor: tui.Style = .{ .fg = .{ .indexed = 212 } },
    node: tui.Style = .{},
    /// The expand and collapse markers.
    marker: tui.Style = .{ .fg = .{ .indexed = 240 } },

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .cursor = theme.accent, .node = theme.text, .marker = theme.muted };
    }
};

/// A visible row: the node, its depth, and the row of its parent.
pub const Row = struct {
    node: *Node,
    depth: usize,
    parent: ?usize,
};

/// Moves and toggles on navigation keys; records the terminal width. Never quits.
/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(tree: *Tree, theme: tui.Theme) void {
    tree.styles = .fromTheme(theme);
}

pub fn update(tree: *Tree, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| _ = tree.handleKey(key),
        .mouse => |mouse| switch (mouse.button) {
            .wheel_up => tree.moveBy(-1),
            .wheel_down => tree.moveBy(1),
            else => {},
        },
        .resize => |size| tree.width = size.width,
        else => {},
    }
    return .none;
}

/// Applies a navigation key; returns whether the key was one.
pub fn handleKey(tree: *Tree, key: tui.input.Key) bool {
    if (key.matches("up") or key.matches("k")) {
        tree.moveBy(-1);
    } else if (key.matches("down") or key.matches("j")) {
        tree.moveBy(1);
    } else if (key.matches("home") or key.matches("g")) {
        tree.moveTo(0);
    } else if (key.matches("end") or key.matches("G")) {
        tree.moveTo(tree.visibleCount() -| 1);
    } else if (key.matches("pgup")) {
        tree.moveBy(-@as(isize, @intCast(@max(tree.height, 1))));
    } else if (key.matches("pgdown")) {
        tree.moveBy(@intCast(@max(tree.height, 1)));
    } else if (key.matches("right") or key.matches("l")) {
        const row = tree.currentRow() orelse return true;
        if (row.node.isLeaf()) return true;
        if (row.node.expanded) tree.moveBy(1) else row.node.expanded = true;
    } else if (key.matches("left") or key.matches("h")) {
        const row = tree.currentRow() orelse return true;
        if (row.node.expanded and !row.node.isLeaf()) {
            row.node.expanded = false;
        } else if (row.parent) |parent| tree.moveTo(parent);
    } else if (key.matches("enter") or key.matches("space")) {
        const row = tree.currentRow() orelse return true;
        if (!row.node.isLeaf()) row.node.expanded = !row.node.expanded;
        tree.moveTo(tree.cursor);
    } else return false;
    return true;
}

/// Moves the cursor by `delta` rows, stopping at either end.
pub fn moveBy(tree: *Tree, delta: isize) void {
    const target = @as(isize, @intCast(tree.cursor)) + delta;
    tree.moveTo(@intCast(@max(0, target)));
}

/// Puts the cursor on visible row `index` (clamped) and scrolls it into view.
pub fn moveTo(tree: *Tree, index: usize) void {
    const count = tree.visibleCount();
    tree.cursor = @min(index, count -| 1);
    const height = @max(tree.height, 1);
    if (tree.cursor < tree.offset) tree.offset = tree.cursor;
    if (tree.cursor >= tree.offset + height) tree.offset = tree.cursor + 1 - height;
    tree.offset = @min(tree.offset, count -| height);
}

/// The highlighted node, or null when the tree is empty.
pub fn current(tree: *const Tree) ?*Node {
    const row = tree.currentRow() orelse return null;
    return row.node;
}

/// The highlighted row, or null when the tree is empty.
pub fn currentRow(tree: *const Tree) ?Row {
    var rows = tree.visible();
    var i: usize = 0;
    while (rows.next()) |row| : (i += 1) if (i == tree.cursor) return row;
    return null;
}

/// The visible rows' labels, in order (`search`'s host interface): `moveTo` the current
/// match's `item` to put the cursor on it.
pub fn searchItems(tree: *const Tree, items: anytype) !void {
    var rows = tree.visible();
    while (rows.next()) |row| try items.add(row.node.label);
}

/// The number of visible rows: roots, and the children of expanded nodes.
pub fn visibleCount(tree: *const Tree) usize {
    var rows = tree.visible();
    var count: usize = 0;
    while (rows.next()) |_| count += 1;
    return count;
}

/// The visible rows, in order.
pub fn visible(tree: *const Tree) Rows {
    var rows: Rows = .{};
    rows.stack[0] = .{ .nodes = tree.roots, .parent = null };
    rows.depth = 1;
    rows.query = tree.query;
    if (tree.query.len > 0) _ = mark(tree.roots, tree.query);
    return rows;
}

pub const Rows = struct {
    stack: [max_depth]Frame = undefined,
    depth: usize = 0,
    index: usize = 0,
    query: []const u8 = "",

    const Frame = struct { nodes: []Node, next: usize = 0, parent: ?usize };

    pub fn next(rows: *Rows) ?Row {
        while (rows.depth > 0) {
            const frame = &rows.stack[rows.depth - 1];
            if (frame.next == frame.nodes.len) {
                rows.depth -= 1;
                continue;
            }
            const node = &frame.nodes[frame.next];
            frame.next += 1;
            const opened = if (rows.query.len == 0) node.expanded else node.has_match;
            if (rows.query.len > 0 and !opened and !labelMatches(node, rows.query)) continue;
            const row: Row = .{ .node = node, .depth = rows.depth - 1, .parent = frame.parent };
            const index = rows.index;
            rows.index += 1;
            if (opened and !node.isLeaf() and rows.depth < max_depth) {
                rows.stack[rows.depth] = .{ .nodes = node.children, .parent = index };
                rows.depth += 1;
            }
            return row;
        }
        return null;
    }
};

fn labelMatches(node: *const Node, query: []const u8) bool {
    return std.ascii.findIgnoreCase(node.label, query) != null;
}

/// Sets `has_match` on `nodes` and their descendants, in one walk; whether any of them
/// matches. Done afresh by each pass, so changing `query` or the nodes needs no other call.
// shortcut: O(nodes) a pass while filtering, and a key press makes about three (moving,
// counting, drawing); `query` is a plain field and the nodes are the caller's, so there is
// no moment to cache the marks at. Add a `filter(query)` that marks once if trees of
// millions of nodes are filtered.
fn mark(nodes: []Node, query: []const u8) bool {
    var any = false;
    for (nodes) |*node| {
        node.has_match = mark(node.children, query);
        if (node.has_match or labelMatches(node, query)) any = true;
    }
    return any;
}

/// One row per visible node on screen, indented two columns a level, with ▸ before a
/// collapsed node and ▾ before an expanded one.
pub fn view(tree: *const Tree, w: *Writer) Writer.Error!void {
    var rows = tree.visible();
    var i: usize = 0;
    const end = tree.offset + tree.height;
    while (rows.next()) |row| : (i += 1) {
        if (i < tree.offset) continue;
        if (i >= end) break;
        if (i > tree.offset) try w.writeByte('\n');
        const is_cursor = i == tree.cursor;
        const style = if (is_cursor) tree.styles.cursor else tree.styles.node;
        try style.paint(w, if (is_cursor) "> " else "  ");
        // On a narrow terminal the deepest levels share one indentation, for the labels.
        const indent = @min(2 * row.depth, (tree.width orelse 2 * max_depth + 8) -| 8);
        try w.splatByteAll(' ', indent);
        const marker = if (row.node.isLeaf()) "  " else if (row.node.expanded) "▾ " else "▸ ";
        try tree.styles.marker.paint(w, marker);
        const room: ?usize = if (tree.width) |width| width -| (4 + indent) else null;
        try style.paintCut(w, row.node.label, room);
    }
}

const testing = std.testing;
const plain: Tree.Styles = .{ .cursor = .{}, .node = .{}, .marker = .{} };

fn sample() [3]Tree.Node {
    const S = struct {
        var lib = [_]Tree.Node{ .{ .label = "a.zig" }, .{ .label = "b.zig" } };
        var src = [_]Tree.Node{ .{ .label = "lib", .children = &lib }, .{ .label = "main.zig" } };
    };
    for (&S.lib) |*n| n.expanded = false;
    for (&S.src) |*n| n.expanded = false;
    return .{
        .{ .label = "src", .children = &S.src },
        .{ .label = "build.zig" },
        .{ .label = "empty", .children = &.{} },
    };
}

test "expanding, moving into children, collapsing, and back to the parent" {
    var nodes = sample();
    var d: tui.testing.Driver(Tree) = try .init(
        testing.allocator,
        .{ .roots = &nodes, .styles = plain },
        .{},
    );
    defer d.deinit();
    try d.expectFrame("> ▸ src\n    build.zig\n    empty");
    try d.press("right");
    try d.expectFrame("> ▾ src\n    ▸ lib\n      main.zig\n    build.zig\n    empty");
    try d.press("l"); // already expanded: into the first child
    try d.press("enter");
    try d.expectFrame("  ▾ src\n>   ▾ lib\n        a.zig\n        b.zig\n      main.zig\n" ++
        "    build.zig\n    empty");
    try d.press("down");
    try testing.expectEqualStrings("a.zig", d.model().current().?.label);
    try d.press("h"); // a leaf: to its parent
    try testing.expectEqualStrings("lib", d.model().current().?.label);
    try d.press("h"); // expanded: collapse
    try d.press("h"); // collapsed: to its parent
    try testing.expectEqualStrings("src", d.model().current().?.label);
    try d.expectFrame("> ▾ src\n    ▸ lib\n      main.zig\n    build.zig\n    empty");
    try d.press("space");
    try d.expectFrame("> ▸ src\n    build.zig\n    empty");
    try testing.expect(!d.done());
}

test "the window scrolls with the cursor, and collapsing keeps the cursor in range" {
    var nodes = sample();
    nodes[0].expanded = true;
    nodes[0].children[0].expanded = true;
    var tree: Tree = .{ .roots = &nodes, .height = 3, .styles = plain };
    try testing.expectEqual(7, tree.visibleCount());
    tree.moveTo(6);
    try testing.expectEqualStrings("empty", tree.current().?.label);
    try testing.expectEqual(4, tree.offset);
    tree.moveTo(1);
    try testing.expectEqual(1, tree.offset);
    _ = tree.handleKey(try .parse("enter")); // collapse lib
    try testing.expectEqual(5, tree.visibleCount());
    tree.moveTo(99);
    try testing.expectEqualStrings("empty", tree.current().?.label);
    try testing.expectEqual(2, tree.offset);
}

test "an empty tree draws nothing and ignores keys" {
    var d: tui.testing.Driver(Tree) = try .init(testing.allocator, .{ .roots = &.{} }, .{});
    defer d.deinit();
    try d.expectFrame("");
    try d.press("right");
    try d.press("down");
    try d.press("enter");
    try testing.expectEqual(null, d.model().current());
}

test "labels are cut to the width" {
    var nodes = [_]Tree.Node{.{ .label = "a rather long label" }};
    const tree: Tree = .{ .roots = &nodes, .styles = plain };
    var d: tui.testing.Driver(Tree) = try .init(testing.allocator, tree, .{
        .program = .{ .size = .{ .width = 12, .height = 5 } },
    });
    defer d.deinit();
    try d.expectFrame(">   a rathe…");
}

test "a query shows the matching nodes and their ancestors, opened" {
    var nodes = sample();
    var tree: Tree = .{ .roots = &nodes, .styles = plain, .query = "MAIN" };
    try testing.expectEqual(2, tree.visibleCount());
    var rows = tree.visible();
    try testing.expectEqualStrings("src", rows.next().?.node.label);
    const row = rows.next().?;
    try testing.expectEqualStrings("main.zig", row.node.label);
    try testing.expectEqual(1, row.depth);
    try testing.expect(!nodes[0].expanded);
    tree.query = "";
    try testing.expectEqual(3, tree.visibleCount());
}

test "changing the query re-marks the tree: another, back, and none" {
    var nodes = sample();
    var tree: Tree = .{ .roots = &nodes, .styles = plain, .query = "a.zig" };
    try testing.expectEqual(3, tree.visibleCount()); // src, lib, and a.zig
    tree.query = "main";
    try testing.expectEqual(2, tree.visibleCount());
    tree.query = "a.zig";
    try testing.expectEqual(3, tree.visibleCount());
    tree.query = "";
    try testing.expectEqual(3, tree.visibleCount());
    // A node added under a collapsed one is found by the next pass.
    var added = [_]Tree.Node{.{ .label = "found" }};
    nodes[2].children = &added;
    tree.query = "found";
    try testing.expectEqual(2, tree.visibleCount());
}

test "deep nodes on a narrow terminal share an indentation, leaving room for labels" {
    var deep: [8]Tree.Node = undefined;
    for (&deep, 0..) |*node, i| node.* = .{
        .label = "folder",
        .children = if (i + 1 < deep.len) deep[i + 1 ..][0..1] else &.{},
        .expanded = true,
    };
    var d: tui.testing.Driver(Tree) = try .init(testing.allocator, .{
        .roots = deep[0..1],
        .styles = plain,
        .height = 5,
    }, .{ .program = .{ .size = .{ .width = 12, .height = 8 } } });
    defer d.deinit();
    try d.press("end");
    try d.expectFrame("      ▾ fol…\n      ▾ fol…\n      ▾ fol…\n      ▾ fol…\n" ++
        ">       fol…");
}
