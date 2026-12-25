//! Choose one item from a list.
//!
//! ```zig
//! var select: Select = .{
//!     .header = "Pick a fruit",
//!     .list = .{ .items = &.{ "apple", "banana", "cherry" } },
//! };
//! if (try tui.run(gpa, io, &select, .{ .environ = environ }) != 0) return;
//! if (select.status == .submitted) use(select.selected().?);
//! ```
//!
//! Keys: everything `List` moves with (up/down, j/k, pgup/pgdown, home/end, g/G); enter
//! (or ctrl+q) chooses the highlighted item; esc cancels. Enter on an empty list does nothing. In a
//! full-screen program with the mouse on, the wheel moves and a click chooses.

const std = @import("std");
const tui = @import("tui");
const List = @import("list.zig");

pub const Status = enum { active, submitted, canceled };

const Select = @This();

list: List,
/// A line above the items; none when empty.
header: []const u8 = "",
status: Status = .active,
styles: Styles = .{},

pub const Styles = struct {
    header: tui.Style = .{ .fg = .{ .indexed = 99 }, .bold = true },

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .header = theme.title };
    }
};

/// Takes its styles, and the list's, from `theme`.
pub fn useTheme(model: *Select, theme: tui.Theme) void {
    model.styles = .fromTheme(theme);
    model.list.useTheme(theme);
}

pub fn update(model: *Select, msg: tui.Msg) tui.Cmd {
    if (msg == .mouse) {
        if (model.list.handleMouse(msg.mouse) != null) {
            model.status = .submitted;
            return .quit;
        }
        return .none;
    }
    if (msg == .key) {
        const key = msg.key;
        if ((key.matches("enter") or key.matches("ctrl+q")) and model.list.items.len > 0) {
            model.status = .submitted;
            return .quit;
        }
        if (key.matches("esc")) {
            model.status = .canceled;
            return .quit;
        }
    }
    return model.list.update(msg);
}

/// The chosen (or, while active, highlighted) item; null when there are none.
pub fn selected(model: *const Select) ?[]const u8 {
    return model.list.current();
}

/// Highlights the first item equal to `item`, if any.
pub fn highlight(model: *Select, item: []const u8) void {
    for (model.list.items, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate, item)) return model.list.moveTo(i);
    }
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): the items
/// numbered under the header, an empty answer for the highlighted one. Sets `status` and
/// the highlight; false (canceled) at the end of input or with no items.
pub fn askPlainly(model: *Select, lines: *tui.plain.Lines) !bool {
    model.status = .canceled;
    if (model.list.items.len == 0) return false;
    const preset: []const usize = &.{model.list.cursor};
    const chosen = try lines.choose(model.header, model.list.items, .{ .preset = preset }) orelse
        return false;
    model.list.moveTo(chosen[0]);
    model.status = .submitted;
    return true;
}

pub fn view(model: *const Select, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (model.header.len > 0) {
        try model.styles.header.paintWrapped(w, model.header, model.list.width);
        try w.writeByte('\n');
    }
    try model.list.view(w);
}

const testing = std.testing;
const Driver = tui.testing.Driver(Select);

test "enter chooses the highlighted item" {
    var d: Driver = try .init(testing.allocator, .{
        .header = "Fruit?",
        .list = .{ .items = &.{ "apple", "banana", "cherry" } },
    }, .{});
    defer d.deinit();
    try d.expectFrame("Fruit?\n> apple\n  banana\n  cherry");
    try d.press("j");
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqualStrings("banana", d.model().selected().?);
}

test "esc cancels; an empty list cannot be chosen from" {
    var d: Driver = try .init(testing.allocator, .{ .list = .{ .items = &.{} } }, .{});
    defer d.deinit();
    try d.press("enter");
    try testing.expect(!d.done());
    try d.press("esc");
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "ctrl+q chooses too" {
    var d: Driver = try .init(testing.allocator, .{ .list = .{ .items = &.{ "a", "b" } } }, .{});
    defer d.deinit();
    try d.press("ctrl+q");
    try testing.expectEqual(Status.submitted, d.model().status);
}

test "highlight starts on a given item" {
    var model: Select = .{ .list = .{ .items = &.{ "a", "b", "c" }, .height = 1 } };
    model.highlight("c");
    try testing.expectEqual(2, model.list.cursor);
    try testing.expectEqual(2, model.list.offset);
    model.highlight("missing");
    try testing.expectEqualStrings("c", model.selected().?);
}

test "asked plainly: a number chooses, the end of input cancels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("3\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var model: Select = .{ .header = "Fruit?", .list = .{ .items = &.{ "apple", "pear", "fig" } } };
    try testing.expect(try model.askPlainly(&lines));
    try testing.expectEqual(Status.submitted, model.status);
    try testing.expectEqualStrings("fig", model.selected().?);
    try testing.expect(!try model.askPlainly(&lines));
    try testing.expectEqualStrings("Fruit?\n1) apple\n2) pear\n3) fig\n" ++
        "Number (1-3, enter for 1): " ++
        "Fruit?\n1) apple\n2) pear\n3) fig\nNumber (1-3, enter for 3): ", out.written());
    try testing.expectEqual(Status.canceled, model.status);
}

test "the mouse: the wheel moves, a click chooses" {
    var d: Driver = try .init(testing.allocator, .{
        .header = "Fruit?",
        .list = .{ .items = &.{ "apple", "banana", "cherry" } },
    }, .{});
    defer d.deinit();
    try d.send(.{ .mouse = .{ .x = 0, .y = 0, .button = .wheel_down, .action = .press } });
    try testing.expectEqualStrings("banana", d.model().selected().?);
    // The header is row 0, so the items start on row 1.
    try d.send(.{ .mouse = .{ .x = 3, .y = 3, .button = .left, .action = .press } });
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqualStrings("cherry", d.model().selected().?);
}
