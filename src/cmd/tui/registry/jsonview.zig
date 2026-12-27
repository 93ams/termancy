//! A JSON value as a tree that folds: a row per value, colored by its type, with search
//! through all of it, folded parts included, and keys that copy a value or its path.
//!
//! ```zig
//! const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
//! var view: JsonView = try .init(gpa, &parsed.value); // borrowed; must stay as it is
//! defer view.deinit();
//! _ = try tui.run(gpa, io, &view, .{ .environ = environ, .program = .{ .alt_screen = true } });
//! ```
//!
//! Anything that converts to `std.json.Value` can be shown: `termancy cfg view` does it for
//! TOML, YAML, and the rest.
//!
//! Keys (`keys`): up/down (k/j), pgup/pgdown, home/end (g/G) move; right (l) opens a value,
//! or goes into an open one; left (h) folds it, or goes to the one it is in; enter, space, or
//! a click opens and folds; E opens everything and C folds it; / or ctrl+f searches the keys
//! and the values (`search`: smart case, regular expressions), opening what a match is in; n
//! and N go between the matches, and esc forgets them; y copies the value, a string as it is
//! and anything else as JSON, and p its path (`tui.Cmd.clipboard`); q or esc quits. The wheel
//! scrolls. The last row is a status line: the path of the value under the cursor.
//!
//! A path is its keys and array indexes with dots between (`servers.0.host`), a key that is
//! empty or has a dot, a quote, or a backslash in double quotes (`"a.b".c`), as
//! `termancy cfg get` reads them.
//!
//! The values are listed once, when the view is made, and only the rows on the screen are
//! written out, so a large document costs its list and no more.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const Search = @import("search.zig");

const JsonView = @This();

gpa: Allocator,
/// Every value, each before what it holds; the first is the document, which has no row of
/// its own unless it holds nothing.
nodes: std.ArrayList(Node) = .empty,
/// The values shown, by index into `nodes`, in order.
rows: std.ArrayList(u32) = .empty,
/// The row under the cursor, and the first shown.
cursor: usize = 0,
offset: usize = 0,
/// Items are indexes into `nodes`.
search: Search,
/// What `Cmd.clipboard` copies.
copying: enum { value, path } = .value,
/// Rows of values; null fits the terminal less the status line.
height: ?usize = null,
screen: tui.Size = .{ .width = 80, .height = 24 },
/// The rows' zone, for clicks; give two of these in one view two.
zone: u32 = tui.zone.id("jsonview"),
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},

pub const Node = struct {
    value: *const Value,
    /// Its key, in an object.
    key: ?[]const u8 = null,
    /// Its place among those beside it.
    index: u32 = 0,
    /// What it is in; the document is in itself.
    parent: u32 = 0,
    /// The node after the last one in it.
    end: u32 = 0,
    depth: u32 = 0,
    open: bool = false,
};

pub const Action = enum {
    up,
    down,
    page_up,
    page_down,
    top,
    bottom,
    open,
    fold,
    toggle,
    open_all,
    fold_all,
    find,
    next_match,
    previous_match,
    copy_value,
    copy_path,
    quit,
};

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{ "up", "k" }, .action = .up },
    .{ .keys = &.{ "down", "j" }, .action = .down },
    .{ .keys = &.{"pgup"}, .action = .page_up },
    .{ .keys = &.{"pgdown"}, .action = .page_down },
    .{ .keys = &.{ "home", "g" }, .action = .top },
    .{ .keys = &.{ "end", "G" }, .action = .bottom },
    .{ .keys = &.{ "right", "l" }, .action = .open, .help = "open", .label = "→" },
    .{ .keys = &.{ "left", "h" }, .action = .fold, .help = "fold", .label = "←" },
    .{ .keys = &.{ "enter", "space" }, .action = .toggle },
    .{ .keys = &.{"E"}, .action = .open_all, .help = "all", .label = "E/C" },
    .{ .keys = &.{"C"}, .action = .fold_all },
    .{ .keys = &.{ "/", "ctrl+f" }, .action = .find, .help = "find" },
    .{ .keys = &.{"n"}, .action = .next_match, .help = "match", .label = "n/N" },
    .{ .keys = &.{"N"}, .action = .previous_match },
    .{ .keys = &.{"y"}, .action = .copy_value, .help = "copy" },
    .{ .keys = &.{"p"}, .action = .copy_path, .help = "copy path" },
    .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
} };

pub const Styles = struct {
    cursor: tui.Style = tui.Theme.default.accent,
    /// ▸ and ▾, array indexes, and how much an array or an object holds.
    marker: tui.Style = tui.Theme.default.muted,
    key: tui.Style = tui.Theme.default.info,
    string: tui.Style = tui.Theme.default.success,
    number: tui.Style = tui.Theme.default.warning,
    /// True, false, and null.
    word: tui.Style = tui.Theme.default.accent,
    status: tui.Style = tui.Theme.default.muted,

    /// Keys `info`, strings `success`, numbers `warning`, true, false, null, and the cursor
    /// `accent`, the rest `muted`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .cursor = theme.accent,
            .marker = theme.muted,
            .key = theme.info,
            .string = theme.success,
            .number = theme.warning,
            .word = theme.accent,
            .status = theme.muted,
        };
    }
};

/// A view of `document`, folded, which is borrowed and must not change. Free with `deinit`.
pub fn init(gpa: Allocator, document: *const Value) Allocator.Error!JsonView {
    var view_: JsonView = .{ .gpa = gpa, .search = .init(gpa) };
    errdefer view_.deinit();
    try view_.list(document);
    try view_.show();
    return view_;
}

pub fn deinit(v: *JsonView) void {
    v.nodes.deinit(v.gpa);
    v.rows.deinit(v.gpa);
    v.search.deinit();
    v.* = undefined;
}

/// Takes its styles, and the search bar's, from `theme`.
pub fn useTheme(v: *JsonView, theme: tui.Theme) void {
    v.styles = .fromTheme(theme);
    v.search.useTheme(theme);
}

/// Takes the search bar's words from `messages`.
pub fn useMessages(v: *JsonView, messages: *const tui.Messages) void {
    v.search.useMessages(messages);
}

/// Lists every value, each before what it holds. The way back up is in the nodes
/// themselves, so nesting takes no stack.
fn list(v: *JsonView, document: *const Value) Allocator.Error!void {
    try v.nodes.append(v.gpa, .{ .value = document, .open = true });
    var at: u32 = 0;
    // The next child of `at` to list.
    var next: u32 = 0;
    while (true) {
        const node = &v.nodes.items[at];
        if (next < count(node.value)) {
            const child: Node = .{
                .value = switch (node.value.*) {
                    .array => |array| &array.items[next],
                    .object => |object| &object.values()[next],
                    else => unreachable, // holds nothing
                },
                .key = if (node.value.* == .object) node.value.object.keys()[next] else null,
                .index = next,
                .parent = at,
                .depth = if (at == 0) 0 else node.depth + 1,
            };
            at = @intCast(v.nodes.items.len);
            next = 0;
            try v.nodes.append(v.gpa, child);
            continue;
        }
        node.end = @intCast(v.nodes.items.len);
        if (at == 0) return;
        next = node.index + 1;
        at = node.parent;
    }
}

/// How many values `value` holds.
fn count(value: *const Value) usize {
    return switch (value.*) {
        .array => |array| array.items.len,
        .object => |object| object.count(),
        else => 0,
    };
}

/// Finds the rows again after values were opened or folded, the cursor staying on its value,
/// or going to the outermost folded one that has it.
fn show(v: *JsonView) Allocator.Error!void {
    const node = v.current();
    v.rows.clearRetainingCapacity();
    var i: u32 = if (count(v.nodes.items[0].value) > 0) 1 else 0;
    while (i < v.nodes.items.len) {
        try v.rows.append(v.gpa, i);
        i = if (v.nodes.items[i].open) i + 1 else v.nodes.items[i].end;
    }
    v.moveTo(std.sort.partitionPoint(u32, v.rows.items, node, struct {
        fn before(n: u32, row: u32) bool {
            return row <= n;
        }
    }.before) -| 1);
}

/// The value under the cursor, by index into `nodes`.
pub fn current(v: *const JsonView) u32 {
    return if (v.cursor < v.rows.items.len) v.rows.items[v.cursor] else 0;
}

/// Opens value `node`, or folds it.
pub fn setOpen(v: *JsonView, node: u32, open: bool) void {
    if (count(v.nodes.items[node].value) == 0) return;
    v.nodes.items[node].open = open;
    v.show() catch {};
}

/// Opens every value, or folds all of them.
pub fn setAllOpen(v: *JsonView, open: bool) void {
    // The document itself stays open: it has no row to open it by.
    for (v.nodes.items[1..]) |*node| node.open = open;
    v.show() catch {};
}

/// Puts the cursor on value `node`, opening what it is in.
pub fn reveal(v: *JsonView, node: u32) void {
    var at = v.nodes.items[node].parent;
    while (at != 0) : (at = v.nodes.items[at].parent) v.nodes.items[at].open = true;
    v.show() catch return;
    v.moveTo(std.mem.indexOfScalar(u32, v.rows.items, node) orelse return);
}

/// Puts the cursor on row `row`, or the last, and scrolls to it.
pub fn moveTo(v: *JsonView, row: usize) void {
    v.cursor = @min(row, v.rows.items.len -| 1);
    if (v.cursor < v.offset) v.offset = v.cursor;
    const shown = v.shownRows();
    if (v.cursor >= v.offset + shown) v.offset = v.cursor + 1 - shown;
    v.offset = @min(v.offset, v.rows.items.len -| shown);
}

/// Rows of values shown.
fn shownRows(v: *const JsonView) usize {
    return @max(1, v.height orelse v.screen.height -| 1);
}

pub fn update(v: *JsonView, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| {
            if (v.search.wantsPaste(key)) return .paste;
            if (v.search.open) {
                v.follow(v.search.handleKey(key, v, .{ .item = v.current() }));
                return .none;
            }
            const action = v.keys.match(key) orelse return .none;
            switch (action) {
                .quit => {
                    if (!key.matches("esc") or !v.search.active()) return .quit;
                    v.search.clear();
                },
                .copy_value, .copy_path => {
                    v.copying = if (action == .copy_value) .value else .path;
                    return .clipboard;
                },
                else => v.apply(action),
            }
        },
        .paste => |text| if (v.search.open) {
            v.follow(v.search.paste(text, v, .{ .item = v.current() }));
        },
        .mouse => |mouse| switch (mouse.button) {
            .wheel_up => v.moveTo(v.cursor -| 3),
            .wheel_down => v.moveTo(v.cursor + 3),
            .left => if (mouse.action == .press) {
                const hit = mouse.inZone(v.zone) orelse return .none;
                if (hit.index >= v.rows.items.len) return .none;
                v.moveTo(hit.index);
                v.apply(.toggle);
            },
            else => {},
        },
        .resize => |size| {
            v.screen = size;
            v.search.resize(size.width);
            v.moveTo(v.cursor);
        },
        else => {},
    }
    return .none;
}

/// Does `action`, as its key would (copying and `quit`, which are commands, do nothing
/// here).
pub fn apply(v: *JsonView, action: Action) void {
    const at = v.current();
    const node = v.nodes.items[at];
    switch (action) {
        .up => v.moveTo(v.cursor -| 1),
        .down => v.moveTo(v.cursor + 1),
        .page_up => v.moveTo(v.cursor -| v.shownRows()),
        .page_down => v.moveTo(v.cursor + v.shownRows()),
        .top => v.moveTo(0),
        .bottom => v.moveTo(v.rows.items.len -| 1),
        .open => if (!node.open) v.setOpen(at, true) else if (at != 0) v.moveTo(v.cursor + 1),
        .fold => if (node.open and at != 0) v.setOpen(at, false) else v.reveal(node.parent),
        .toggle => if (at != 0) v.setOpen(at, !node.open),
        .open_all => v.setAllOpen(true),
        .fold_all => v.setAllOpen(false),
        .find => v.search.openFind(),
        .next_match => v.follow(v.search.go(.forward, .{ .item = at })),
        .previous_match => v.follow(v.search.go(.backward, .{ .item = at })),
        .copy_value, .copy_path, .quit => {},
    }
}

/// Every value, as its row shows it (`search`'s host interface).
// shortcut: each key typed writes the whole document out to search it, about a tenth
// of a second for a million values; keep the text if larger ones are searched.
pub fn searchItems(v: *const JsonView, items: anytype) Allocator.Error!void {
    var text: Writer.Allocating = .init(v.gpa);
    defer text.deinit();
    for (0..v.nodes.items.len) |i| {
        text.clearRetainingCapacity();
        _ = v.writeNode(&text.writer, @intCast(i), std.math.maxInt(usize)) catch
            return error.OutOfMemory;
        try items.add(text.written());
    }
}

fn follow(v: *JsonView, event: Search.Event) void {
    if (event == .moved) v.reveal(@intCast(v.search.currentMatch().?.item));
}

/// Writes the path of value `node`; nothing for the document itself.
pub fn writePath(v: *const JsonView, w: *Writer, node: u32) (Writer.Error || Allocator.Error)!void {
    var up: std.ArrayList(u32) = .empty;
    defer up.deinit(v.gpa);
    var at = node;
    while (at != 0) : (at = v.nodes.items[at].parent) try up.append(v.gpa, at);
    var first = true;
    while (up.pop()) |i| : (first = false) {
        if (!first) try w.writeByte('.');
        const part = v.nodes.items[i];
        const key = part.key orelse {
            try w.print("{d}", .{part.index});
            continue;
        };
        if (key.len > 0 and std.mem.indexOfAny(u8, key, ".\"\\") == null) {
            try w.writeAll(key);
            continue;
        }
        try w.writeByte('"');
        for (key) |c| {
            if (c == '"' or c == '\\') try w.writeByte('\\');
            try w.writeByte(c);
        }
        try w.writeByte('"');
    }
}

/// What `Cmd.clipboard` copies: the value under the cursor, or its path.
pub fn clipboard(v: *const JsonView, w: *Writer) !void {
    const node = v.current();
    if (v.copying == .path) return v.writePath(w, node);
    switch (v.nodes.items[node].value.*) {
        .string => |text| try w.writeAll(text),
        else => |value| try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, w),
    }
}

/// Writes value `node` as its row has it, its key and, for one that holds others, how many;
/// returns the bytes its key takes. A string goes on to about `limit` bytes.
fn writeNode(v: *const JsonView, w: *Writer, node: u32, limit: usize) Writer.Error!usize {
    const n = v.nodes.items[node];
    const before = w.end;
    if (node == 0) {
        // The document has no key.
    } else if (n.key) |key| {
        const plain = key.len > 0 and for (key) |c| {
            if (std.ascii.isControl(c) or c == '"' or c == '\\') break false;
        } else true;
        if (plain) try w.writeAll(key) else try std.json.Stringify.encodeJsonString(key, .{}, w);
        try w.writeAll(": ");
    } else try w.print("{d}: ", .{n.index});
    const key_end = w.end - before;
    switch (n.value.*) {
        .array => |array| try w.print("[{d}]", .{array.items.len}),
        .object => |object| try w.print("{{{d}}}", .{object.count()}),
        .string => |text| {
            const cut = text[0..@min(text.len, limit)];
            const part = cut[0 .. cut.len - tui.width.partialEnd(cut)];
            try std.json.Stringify.encodeJsonString(part, .{}, w);
        },
        else => |value| try std.json.Stringify.value(value, .{}, w),
    }
    return key_end;
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): writes the
/// document as JSON. Always true.
pub fn askPlainly(v: *JsonView, lines: *tui.plain.Lines) !bool {
    const document = v.nodes.items[0].value.*;
    const text = try std.json.Stringify.valueAlloc(lines.arena, document, .{
        .whitespace = .indent_2,
    });
    try lines.say(text);
    try lines.out.flush();
    return true;
}

pub fn view(v: *const JsonView, w: *Writer) Writer.Error!void {
    const width = @max(1, v.screen.width);
    var line: Writer.Allocating = .init(v.gpa);
    defer line.deinit();
    for (0..v.shownRows()) |r| {
        const row = v.offset + r;
        if (row < v.rows.items.len) {
            line.clearRetainingCapacity();
            try v.writeRow(&line.writer, row, width);
            try tui.zone.begin(w, v.zone, @intCast(row));
            try tui.width.truncate(w, line.written(), width, "…");
            try tui.zone.end(w);
        }
        try w.writeByte('\n');
    }
    if (v.search.open) return v.search.view(w);
    line.clearRetainingCapacity();
    v.writePath(&line.writer, v.current()) catch return error.WriteFailed;
    // A line break in a key would end the status line.
    var path: Writer.Allocating = .init(v.gpa);
    defer path.deinit();
    try tui.term.plain.write(&path.writer, line.written(), .{ .lines = false, .unsafe = " " });
    var status: Writer.Allocating = .init(v.gpa);
    defer status.deinit();
    if (v.search.active()) try v.search.writeCount(&status.writer);
    if (status.written().len > 0) try status.writer.writeByte(' ');
    try v.styles.status.paint(&status.writer, path.written());
    try tui.width.truncate(w, status.written(), width, "…");
}

fn writeRow(v: *const JsonView, w: *Writer, row: usize, width: usize) Writer.Error!void {
    const at = v.rows.items[row];
    const n = v.nodes.items[at];
    try v.styles.cursor.paint(w, if (row == v.cursor) "> " else "  ");
    // On a narrow terminal the deepest levels share one indentation, for the values.
    try w.splatByteAll(' ', @min(2 * @as(usize, n.depth), width -| 12));
    const holds = count(n.value) > 0;
    try v.styles.marker.paint(w, if (!holds or at == 0) "  " else if (n.open) "▾ " else "▸ ");

    var text: Writer.Allocating = .init(v.gpa);
    defer text.deinit();
    const key_end = try v.writeNode(&text.writer, at, 4 * width);
    const key_style = if (n.key == null) v.styles.marker else v.styles.key;
    const value_style = switch (n.value.*) {
        .string => v.styles.string,
        .integer, .float, .number_string => v.styles.number,
        .bool, .null => v.styles.word,
        .array, .object => v.styles.marker,
    };
    // In runs of one style, a match's over the text's own.
    const bytes = text.written();
    var from: usize = 0;
    while (from < bytes.len) {
        const own = if (from < key_end) key_style else value_style;
        const match = v.search.styleAt(at, from);
        var to = from + 1;
        while (to < bytes.len and to != key_end and
            std.meta.eql(v.search.styleAt(at, to), match)) to += 1;
        try (match orelse own).paint(w, bytes[from..to]);
        from = to;
    }
}

const testing = std.testing;
const Driver = tui.testing.Driver(JsonView);

const sample =
    \\{"name":"Zig","port":8080,"ratio":0.5,"on":true,"none":null,"servers":[
    \\{"host":"a\nb","tags":["x","y"]},{"host":"c"}],"a.b":{"q\"":1,"":2},"empty":{}}
;

fn started(document: *const Value, width: u16, rows: u16) !Driver {
    return .init(testing.allocator, try .init(testing.allocator, document), .{ .program = .{
        .size = .{ .width = width, .height = rows },
        .alt_screen = true,
        .mouse = true,
    } });
}

test "values open and fold, and the cursor stays on its value" {
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, sample, .{});
    defer parsed.deinit();
    var d = try started(&parsed.value, 30, 14);
    defer d.deinit();
    try d.expectFrame(">   name: \"Zig\"\n    port: 8080\n    ratio: 0.5\n    on: true\n" ++
        "    none: null\n  ▸ servers: [2]\n  ▸ a.b: {2}\n    empty: {0}\n\n\n\n\n\nname");
    for (0..5) |_| try d.press("down");
    try d.press("right");
    try d.press("right"); // open already: into it
    try d.press("enter");
    try d.expectFrame("    name: \"Zig\"\n    port: 8080\n    ratio: 0.5\n    on: true\n" ++
        "    none: null\n  ▾ servers: [2]\n>   ▾ 0: {2}\n        host: \"a\\nb\"\n" ++
        "      ▸ tags: [2]\n    ▸ 1: {1}\n  ▸ a.b: {2}\n    empty: {0}\n\nservers.0");
    try d.press("E");
    try testing.expectEqual(d.model().nodes.items.len - 1, d.model().rows.items.len);
    try d.press("down");
    try d.press("down");
    try d.press("down");
    try d.press("C"); // from servers.0.tags.0 to servers
    try testing.expectEqual(5, d.model().cursor);
    try testing.expectEqual(8, d.model().rows.items.len);
    try d.click(d.model().zone, 6);
    try d.expectFrameContains("q\\\"\": 1");
    try d.press("down");
    try d.press("h"); // from a value to the one it is in
    try testing.expectEqual(6, d.model().cursor);
    try d.press("h");
    try testing.expectEqual(8, d.model().rows.items.len);
}

test "search finds keys and values in folded parts, and opens them" {
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, sample, .{});
    defer parsed.deinit();
    var d = try started(&parsed.value, 40, 14);
    defer d.deinit();
    try d.press("/");
    try d.typeText("host");
    try d.press("enter");
    try d.expectFrameContains(">       host: \"a\\nb\"");
    try d.expectFrameContains("1/2 servers.0.host");
    try d.press("n");
    try d.expectFrameContains("2/2 servers.1.host");
    try d.press("esc");
    try testing.expect(!d.done());
    try d.expectFrameContains("\nservers.1.host");
    try d.press("esc");
    try testing.expect(d.done());
}

test "the value and its path are copied" {
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, sample, .{});
    defer parsed.deinit();
    var v: JsonView = try .init(testing.allocator, &parsed.value);
    defer v.deinit();
    v.setAllOpen(true);
    for ([_][2][]const u8{
        .{ "name", "Zig" },
        .{ "servers.0.host", "a\nb" },
        .{ "servers.0.tags", "[\n  \"x\",\n  \"y\"\n]" },
        .{ "\"a.b\".\"q\\\"\"", "1" },
        .{ "\"a.b\".\"\"", "2" },
        .{ "empty", "{}" },
    }) |expected| {
        var found = false;
        for (0..v.rows.items.len) |row| {
            v.moveTo(row);
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            try testing.expectEqual(.clipboard, v.update(.{ .key = try .parse("p") }).slice()[0]);
            try v.clipboard(&out.writer);
            if (!std.mem.eql(u8, expected[0], out.written())) continue;
            found = true;
            out.clearRetainingCapacity();
            try testing.expectEqual(.clipboard, v.update(.{ .key = try .parse("y") }).slice()[0]);
            try v.clipboard(&out.writer);
            try testing.expectEqualStrings(expected[1], out.written());
        }
        try testing.expect(found);
    }
}

test "a document that is one value, or holds nothing" {
    for ([_][2][]const u8{ .{ "[]", ">   [0]\n" }, .{ "\"x\"", ">   \"x\"\n" } }) |case| {
        const parsed = try std.json.parseFromSlice(Value, testing.allocator, case[0], .{});
        defer parsed.deinit();
        var d = try started(&parsed.value, 20, 3);
        defer d.deinit();
        for ([_][]const u8{ "l", "h", "E", "C", "G" }) |key| try d.typeText(key);
        try d.press("enter");
        try d.expectFrame(case[1]);
    }
}

test "a large and deep document draws only its rows" {
    const gpa = testing.allocator;
    var text: Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeByte('[');
    for (0..20_000) |i| try text.writer.print("{{\"n\":{d}}},", .{i});
    // Nested past what a call for each level would survive on a small stack.
    try text.writer.splatByteAll('[', 5_000);
    try text.writer.splatByteAll(']', 5_000);
    try text.writer.writeByte(']');
    const parsed = try std.json.parseFromSlice(Value, gpa, text.written(), .{});
    defer parsed.deinit();
    var d = try started(&parsed.value, 60, 10);
    defer d.deinit();
    try d.press("E");
    try d.press("G");
    try testing.expect(d.frameBytes().len < 8192);
    // The last row holds nothing; its path is one index a level.
    try d.expectFrameContains("0: [0]");
    try d.press("C");
    try d.expectFrameContains("> ▸ 20000: [1]");
}
