//! The trees on a terminal: a row a span, with its time as a bar, over what the span under
//! the cursor has with it. Made of the registry's `treetable`, `jsonview`, `split`, and
//! `input`.

const std = @import("std");
const tui = @import("tui");
const Store = @import("Store.zig");
const Tree = @import("Tree.zig");
const TreeTable = @import("../tui/registry/treetable.zig");
const Table = @import("../tui/registry/table.zig");
const JsonView = @import("../tui/registry/jsonview.zig");
const Split = @import("../tui/registry/split.zig");
const Input = @import("../tui/registry/input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Json = std.json.Value;

const View = @This();

gpa: Allocator,
store: *const Store,
tree: Tree,
/// What the rows say, for as long as the view is.
rows_arena: std.heap.ArenaAllocator,
/// The bars, drawn again for each width.
bars_arena: std.heap.ArenaAllocator,
/// What `details` shows.
details_arena: std.heap.ArenaAllocator,
/// Each row's cells; row i of the tree is row i of the table.
cells: [][4][]const u8,
columns: []Table.Column,
table: TreeTable,
split: Split,
details: ?JsonView = null,
/// The row `details` is of.
shown: ?usize = null,
filter: Input,
/// The filter takes the keys.
filtering: bool = false,
theme: tui.Theme = .default,
size: tui.Size = .{ .width = 80, .height = 24 },

const Action = enum { quit, back, find, failure, open_all, fold_all, details };

const keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"/"}, .action = .find, .help = "filter" },
    .{ .keys = &.{"q"}, .action = .quit, .help = "quit" },
    .{ .keys = &.{"f"}, .action = .failure, .help = "next failure" },
    .{ .keys = &.{"E"}, .action = .open_all, .help = "open/fold all", .label = "E/C" },
    .{ .keys = &.{"C"}, .action = .fold_all },
    .{ .keys = &.{"enter"}, .action = .details, .help = "attributes" },
    .{ .keys = &.{"esc"}, .action = .back },
} };

/// `store` stays the caller's, as it is, for as long as the view.
pub fn init(gpa: Allocator, store: *const Store) Allocator.Error!View {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree: Tree = try .init(arena, store);

    const columns = try arena.dupe(Table.Column, &.{
        .{ .title = "Span", .width = 40 },
        .{ .title = "Time", .width = 20 },
        .{ .title = "Total", .width = 7, .@"align" = .end },
        .{ .title = "Self", .width = 7, .@"align" = .end },
    });
    var table: TreeTable = try .init(gpa, .{ .columns = columns, .border = null });
    errdefer table.deinit();
    const cells = try arena.alloc([4][]const u8, tree.rows.len);
    for (tree.rows, cells) |row, *to| {
        const span = &store.spans.items[row.span];
        var label: Io.Writer.Allocating = .init(arena);
        if (span.failed) label.writer.writeAll("✗ ") catch return error.OutOfMemory;
        tree.writeLabel(store, row, &label.writer) catch return error.OutOfMemory;
        const total: Tree.Duration = .{ .ns = span.duration() };
        const self: Tree.Duration = .{ .ns = row.self };
        to.* = .{
            label.written(),
            "",
            try std.fmt.allocPrint(arena, "{f}", .{total}),
            try std.fmt.allocPrint(arena, "{f}", .{self}),
        };
        _ = try table.add(row.parent, to, .{ .expanded = true });
    }
    table.sync();

    const panes = try arena.dupe(Split.Pane, &.{
        .{ .title = try titleOf(arena, tree), .size = .{ .fill = 2 } },
        .{ .title = "Attributes" },
    });
    return .{
        .gpa = gpa,
        .store = store,
        .tree = tree,
        .rows_arena = arena_state,
        .bars_arena = .init(gpa),
        .details_arena = .init(gpa),
        .cells = cells,
        .columns = columns,
        .table = table,
        .split = .{ .panes = panes, .direction = .vertical, .reserved = 1 },
        .filter = .{ .gpa = gpa, .prompt = "/ " },
    };
}

pub fn deinit(v: *View) void {
    if (v.details) |*details| details.deinit();
    v.table.deinit();
    v.filter.deinit();
    v.details_arena.deinit();
    v.bars_arena.deinit();
    v.rows_arena.deinit();
}

fn titleOf(arena: Allocator, tree: Tree) Allocator.Error![]const u8 {
    var failed: usize = 0;
    for (tree.traces) |trace| failed += trace.failed;
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    writeCount(w, tree.rows.len, "span") catch return error.OutOfMemory;
    if (tree.traces.len == 1) {
        const took: Tree.Duration = .{ .ns = tree.traces[0].end - tree.traces[0].start };
        w.print(", {f}", .{took}) catch return error.OutOfMemory;
    } else {
        w.writeAll(" in ") catch return error.OutOfMemory;
        writeCount(w, tree.traces.len, "trace") catch return error.OutOfMemory;
    }
    if (failed > 0) w.print(", {d} failed", .{failed}) catch return error.OutOfMemory;
    return out.written();
}

fn writeCount(w: *Io.Writer, n: usize, what: []const u8) Io.Writer.Error!void {
    try w.print("{d} {s}{s}", .{ n, what, if (n == 1) "" else "s" });
}

pub fn useTheme(v: *View, theme: tui.Theme) void {
    v.theme = theme;
    v.table.useTheme(theme);
    v.split.useTheme(theme);
    v.filter.useTheme(theme);
    if (v.details) |*details| details.useTheme(theme);
}

pub fn update(v: *View, msg: tui.Msg) tui.Cmd {
    // Without memory for them, the details stay another span's: none are better.
    defer v.showDetails() catch v.dropDetails();
    switch (msg) {
        .resize => |size| {
            v.size = size;
            _ = v.split.update(msg);
            v.fit();
        },
        .key => |key| return v.handleKey(key),
        .paste => |text| if (v.filtering) {
            v.filter.insert(text) catch {};
            v.table.setQuery(v.filter.value());
        } else if (v.split.focused == 1) if (v.details) |*details| {
            return details.update(msg);
        },
        .mouse => |mouse| {
            _ = v.split.update(msg);
            // A drag of the border between them.
            v.fit();
            const pane = if (mouse.inZone(v.split.zone)) |hit| hit.index else return .none;
            if (pane == 1) {
                if (v.details) |*details| return details.update(msg);
            } else {
                _ = v.table.update(msg);
                v.table.table.status = .active;
            }
        },
        else => {},
    }
    return .none;
}

fn handleKey(v: *View, key: tui.input.Key) tui.Cmd {
    if (v.filtering) {
        if (key.matches("esc")) v.filter.setValue("") catch {};
        if (key.matches("esc") or key.matches("enter")) {
            v.filtering = false;
        } else if (key.matches("up") or key.matches("down")) {
            _ = v.table.handleKey(key);
        } else _ = v.filter.handleKey(key);
        v.table.setQuery(v.filter.value());
        return .none;
    }
    if (v.split.focused == 1) if (v.details) |*details| {
        if (!details.search.open and v.split.handleKey(key)) {
            v.fit();
            return .none;
        }
        // Back to the tree, once there is no search to end.
        if (key.matches("esc") and !details.search.open and !details.search.active()) {
            v.split.focused = 0;
            return .none;
        }
        return details.update(.{ .key = key });
    };
    if (v.split.handleKey(key)) {
        v.fit();
        return .none;
    }
    const action = keys.match(key) orelse {
        _ = v.table.handleKey(key);
        return .none;
    };
    switch (action) {
        .quit => return .quit,
        .back => {
            if (v.filter.value().len == 0) return .quit;
            v.filter.setValue("") catch {};
            v.table.setQuery("");
        },
        .find => v.filtering = true,
        .failure => v.nextFailure(),
        .open_all, .fold_all => {
            for (0..v.tree.rows.len) |i| {
                if (action == .open_all) v.table.expand(i) else v.table.collapse(i);
            }
            v.table.sync();
        },
        .details => v.split.focused = 1,
    }
    return .none;
}

/// Goes to the next span that failed, after the last to the first, opening what it is in.
fn nextFailure(v: *View) void {
    const rows = v.tree.rows;
    const from = v.table.current() orelse 0;
    for (1..rows.len + 1) |step| {
        const i = (from + step) % rows.len;
        if (!v.store.spans.items[rows[i].span].failed) continue;
        // A filter might not show it.
        v.filter.setValue("") catch {};
        v.table.setQuery("");
        var above = rows[i].parent;
        while (above) |parent| : (above = rows[parent].parent) v.table.expand(parent);
        v.table.sync();
        const at = std.mem.indexOfScalar(usize, v.table.table.matches.?, i) orelse return;
        return v.table.table.moveTo(at);
    }
}

/// Gives the components the room their panes have, and the bars theirs.
fn fit(v: *View) void {
    const top = v.split.inner(0);
    const width = std.math.lossyCast(u16, top.width);
    const bar = std.math.clamp(top.width / 3, 8, 60);
    _ = v.table.update(.{ .resize = .{
        .width = width,
        .height = std.math.lossyCast(u16, top.height),
    } });
    v.filter.resize(v.size.width);
    // The two durations, and two spaces between columns.
    v.columns[0].width = @max(top.width -| (bar + 2 * 7 + 3 * 2), 10);
    if (v.columns[1].width != bar or v.cells.len > 0 and v.cells[0][1].len == 0) {
        v.columns[1].width = bar;
        // Without memory, some rows have no bar.
        v.drawBars(bar) catch {};
    }
    v.fitDetails();
}

fn fitDetails(v: *View) void {
    const below = v.split.inner(1);
    if (v.details) |*details| _ = details.update(.{ .resize = .{
        .width = std.math.lossyCast(u16, below.width),
        .height = std.math.lossyCast(u16, below.height),
    } });
}

fn drawBars(v: *View, width: usize) Allocator.Error!void {
    for (v.cells) |*own| own[1] = "";
    _ = v.bars_arena.reset(.retain_capacity);
    for (v.tree.rows, v.cells) |row, *own| {
        var bar: Io.Writer.Allocating = .init(v.bars_arena.allocator());
        const span = &v.store.spans.items[row.span];
        const trace = v.tree.traces[row.trace];
        Tree.writeBar(&bar.writer, trace, span, width) catch return error.OutOfMemory;
        own[1] = bar.written();
    }
}

fn dropDetails(v: *View) void {
    if (v.details) |*details| details.deinit();
    v.details = null;
    v.shown = null;
}

/// Makes the details those of the span under the cursor.
fn showDetails(v: *View) Allocator.Error!void {
    const now = v.table.current();
    if (now == v.shown and v.details != null) return;
    v.dropDetails();
    _ = v.details_arena.reset(.retain_capacity);
    const row = v.tree.rows[now orelse return];
    const arena = v.details_arena.allocator();
    const document = try arena.create(Json);
    document.* = try describe(arena, v.store, v.tree, row);
    var details: JsonView = try .init(v.gpa, document);
    details.setAllOpen(true);
    details.useTheme(v.theme);
    v.details = details;
    v.shown = now;
    v.fitDetails();
}

/// The text `y` and `p` copy, in the details.
pub fn clipboard(v: *const View, w: *Io.Writer) !void {
    if (v.details) |*details| try details.clipboard(w);
}

pub fn view(v: *const View, w: *Io.Writer) Io.Writer.Error!void {
    var top: Io.Writer.Allocating = .init(v.gpa);
    defer top.deinit();
    try v.table.view(&top.writer);
    var below: Io.Writer.Allocating = .init(v.gpa);
    defer below.deinit();
    if (v.details) |*details| try details.view(&below.writer);
    try v.split.view(w, &.{ top.written(), below.written() });
    try w.writeByte('\n');
    if (v.filtering or v.filter.value().len > 0) return v.filter.view(w);
    const help: tui.keymap.HelpOptions = .{
        .width = v.size.width,
        .key_style = v.theme.text,
        .help_style = v.theme.muted,
        .separator_style = v.theme.muted,
    };
    if (v.split.focused == 1) {
        if (v.details) |*details| return details.keys.writeHelp(w, help);
    }
    try keys.writeHelp(w, help);
}

/// What is known of a span, for people: its attributes as plain values, times as durations.
/// All of its text is fit for a terminal.
fn describe(arena: Allocator, store: *const Store, tree: Tree, row: Tree.Row) Allocator.Error!Json {
    const span = &store.spans.items[row.span];
    const source = store.sources.items[span.source];
    const raw = try Store.parse(arena, span.json);
    const library = try Store.parse(arena, source.scope);
    const start = tree.traces[row.trace].start;
    var out: Fields = .{ .arena = arena };
    try out.text("name", span.name);
    if (span.failed) try out.text("failed", if (span.message.len > 0) span.message else "yes");
    try out.duration("starts", span.start - start);
    try out.put("attributes", try attributesOf(arena, raw));
    var events: std.json.Array = .init(arena);
    for (Store.itemsOf(Store.member(raw, "events"))) |event| {
        var one: Fields = .{ .arena = arena };
        try one.text("name", Store.stringOf(Store.member(event, "name")));
        const at = Store.nanoseconds(Store.member(event, "timeUnixNano"));
        try one.duration("at", at -| start);
        try one.put("attributes", try attributesOf(arena, event));
        try events.append(.{ .object = one.object });
    }
    try out.put("events", .{ .array = events });
    var links: std.json.Array = .init(arena);
    for (Store.itemsOf(Store.member(raw, "links"))) |link| {
        var one: Fields = .{ .arena = arena };
        try one.text("trace", Store.stringOf(Store.member(link, "traceId")));
        try one.text("span", Store.stringOf(Store.member(link, "spanId")));
        try one.put("attributes", try attributesOf(arena, link));
        try links.append(.{ .object = one.object });
    }
    try out.put("links", .{ .array = links });
    const kind = Store.nanoseconds(Store.member(raw, "kind"));
    const kinds = [_][]const u8{ "", "internal", "server", "client", "producer", "consumer" };
    try out.text("kind", if (kind < kinds.len) kinds[@intCast(kind)] else "");
    try out.put("resource", try attributesOf(arena, try Store.parse(arena, source.resource)));
    try out.text("library", Store.stringOf(Store.member(library, "name")));
    try out.text("version", Store.stringOf(Store.member(library, "version")));
    try out.text("trace", try std.fmt.allocPrint(arena, "{x}", .{&span.id.trace}));
    try out.text("span", try std.fmt.allocPrint(arena, "{x}", .{&span.id.span}));
    if (span.parent) |id| try out.text("parent", try std.fmt.allocPrint(arena, "{x}", .{&id}));
    return .{ .object = out.object };
}

/// An object made field by field, leaving out what is empty.
const Fields = struct {
    arena: Allocator,
    object: std.json.ObjectMap = .empty,

    fn put(f: *Fields, name: []const u8, value: Json) Allocator.Error!void {
        const empty = switch (value) {
            .object => |object| object.count() == 0,
            .array => |array| array.items.len == 0,
            .string => |text_value| text_value.len == 0,
            else => false,
        };
        if (!empty) try f.object.put(f.arena, name, value);
    }

    fn text(f: *Fields, name: []const u8, value: []const u8) Allocator.Error!void {
        try f.put(name, .{ .string = try Tree.clean(f.arena, value) });
    }

    fn duration(f: *Fields, name: []const u8, ns: u64) Allocator.Error!void {
        const took: Tree.Duration = .{ .ns = ns };
        try f.put(name, .{ .string = try std.fmt.allocPrint(f.arena, "{f}", .{took}) });
    }
};

/// The `attributes` of `holder` as an object of plain values.
fn attributesOf(arena: Allocator, holder: Json) Allocator.Error!Json {
    return pairsOf(arena, Store.member(holder, "attributes"));
}

fn pairsOf(arena: Allocator, list: Json) Allocator.Error!Json {
    var object: std.json.ObjectMap = .empty;
    for (Store.itemsOf(list)) |attribute| {
        const key = try Tree.clean(arena, Store.stringOf(Store.member(attribute, "key")));
        try object.put(arena, key, try plainOf(arena, Store.member(attribute, "value")));
    }
    return .{ .object = object };
}

/// An `AnyValue` without its wrapping. No deeper than `Store.max_nesting`.
fn plainOf(arena: Allocator, any: Json) Allocator.Error!Json {
    if (any != .object) return .null;
    var it = any.object.iterator();
    const entry = it.next() orelse return .null;
    const value = entry.value_ptr.*;
    if (std.mem.eql(u8, entry.key_ptr.*, "arrayValue")) {
        var array: std.json.Array = .init(arena);
        for (Store.itemsOf(Store.member(value, "values"))) |item| {
            try array.append(try plainOf(arena, item));
        }
        return .{ .array = array };
    }
    if (std.mem.eql(u8, entry.key_ptr.*, "kvlistValue")) {
        return pairsOf(arena, Store.member(value, "values"));
    }
    return switch (value) {
        .string => |text| if (std.mem.eql(u8, entry.key_ptr.*, "intValue"))
            .{ .integer = std.fmt.parseInt(i64, text, 10) catch 0 }
        else
            .{ .string = try Tree.clean(arena, text) },
        .array, .object => .null,
        else => value,
    };
}

const testing = std.testing;
const testSpan = Store.testSpan;

fn startView(store: *Store, width: u16, height: u16) !tui.testing.Driver(View) {
    return .init(testing.allocator, try .init(testing.allocator, store), .{
        .program = .{ .alt_screen = true, .size = .{ .width = width, .height = height } },
    });
}

fn fillStore(store: *Store) !void {
    const ms = std.time.ns_per_ms;
    try testSpan(store, 1, 0, "whole", .{ 0, 100 * ms }, "");
    try testSpan(store, 2, 1, "read \x1b]0;x\x07", .{ 10 * ms, 70 * ms },
        \\,"attributes":[{"key":"file\u009b","value":{"stringValue":"a\u001b[2J"}},
        \\{"key":"list","value":{"arrayValue":{"values":[{"intValue":"-3"},{"boolValue":true}]}}},
        \\{"key":"map","value":{"kvlistValue":{"values":[
        \\{"key":"k","value":{"doubleValue":1.5}}]}}}],
        \\"events":[{"name":"hit","timeUnixNano":"20000000"}],"kind":3
    );
    try testSpan(store, 3, 2, "parse", .{ 20 * ms, 30 * ms },
        \\,"status":{"code":2,"message":"bad line"}
    );
    try testSpan(store, 4, 1, "write", .{ 80 * ms, 90 * ms }, "");
}

fn expectCursor(d: *tui.testing.Driver(View), row: ?usize) !void {
    try testing.expectEqual(row, d.model().table.current());
    try testing.expectEqual(row, d.model().shown);
}

test "the tree over the attributes of the span under the cursor" {
    var store: Store = .init();
    defer store.deinit();
    try fillStore(&store);
    var d = try startView(&store, 72, 19);
    defer d.deinit();
    try d.press("down");
    try d.expectScreen(
        \\╭─4 spans, 100ms, 1 failed─────────────────────────────────────────────╮
        \\│Span                         Time                       Total     Self│
        \\│▾ whole [app]                ███████████████████████    100ms   30.0ms│
        \\│  ▾ read �]0;x�                ███████████████         60.0ms   50.0ms│
        \\│      ✗ parse failed: bad …      ███                   10.0ms   10.0ms│
        \\│    write                                      ███     10.0ms   10.0ms│
        \\│                                                                      │
        \\│                                                                      │
        \\│                                                                      │
        \\│                                                                      │
        \\│                                                                      │
        \\╰──────────────────────────────────────────────────────────────────────╯
        \\╭─Attributes───────────────────────────────────────────────────────────╮
        \\│>   name: "read �]0;x�"                                               │
        \\│    starts: "10.0ms"                                                  │
        \\│  ▾ attributes: {3}                                                   │
        \\│name                                                                  │
        \\╰──────────────────────────────────────────────────────────────────────╯
        \\/ filter • q quit • f next failure • E/C open/fold all …
    );
    for (d.outputBytes()) |byte| try testing.expect(byte != 0x07);

    // Folded, the row goes and the cursor stays; f opens what the failure is in.
    try d.press("left");
    try d.expectFrameContains("▸ read");
    try d.press("f");
    try expectCursor(&d, 2);
    try d.expectFrameContains("▾ read");
    try d.expectFrameContains("failed: \"bad line\"");

    // The filter keeps what the matches are in.
    try d.press("/");
    try d.typeText("qRIT");
    try expectCursor(&d, null);
    try d.press("home");
    try d.press("delete");
    try d.press("enter");
    try testing.expectEqual(2, d.model().table.table.count());
    try d.press("down");
    try expectCursor(&d, 3);
    try d.press("esc");
    try testing.expectEqual(4, d.model().table.table.count());

    // In the attributes, q still quits and esc goes back.
    try d.press("enter");
    try testing.expectEqual(1, d.model().split.focused);
    try d.press("down");
    try testing.expectEqual(1, d.model().details.?.cursor);
    try d.press("esc");
    try testing.expectEqual(0, d.model().split.focused);
    try testing.expect(!d.done());
    try d.click(d.model().table.table.zone, 1);
    try expectCursor(&d, 1);
    try testing.expect(!d.done());
    try d.press("q");
    try testing.expect(d.done());
}

test "whatever is pressed, at any size" {
    var store: Store = .init();
    defer store.deinit();
    try fillStore(&store);
    const Maker = struct {
        var from: *const Store = undefined;
        fn make(gpa: Allocator) !View {
            return .init(gpa, from);
        }
    };
    Maker.from = &store;
    for (0..4) |seed| try tui.testing.monkey(View, Maker.make, .{
        .seed = seed,
        .program = .{ .alt_screen = true },
        .keys = &.{ "f", "E", "C" },
        .fit = true,
        .fit_size = .{ .width = 30, .height = 9 },
    });
}
