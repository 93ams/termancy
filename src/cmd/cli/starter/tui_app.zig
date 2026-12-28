//! The program on the screen: what it knows (the fields), what a message changes (`update`),
//! and how that looks (`view`).

const std = @import("std");
const tui = @import("tui");
// From `termancy tui add list`; the file is yours to change.
const List = @import("ui/list.zig");

const App = @This();

list: List = .{ .items = &.{ "espresso", "latte", "filter" } },
/// What enter was pressed on.
chosen: ?[]const u8 = null,

const Action = enum { choose, quit };
const keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"enter"}, .action = .choose, .help = "choose" },
    .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
} };

pub fn update(app: *App, msg: tui.Msg) tui.Cmd {
    const action = switch (msg) {
        .key => |key| keys.match(key),
        else => null,
    } orelse return app.list.update(msg);
    if (action == .choose) app.chosen = app.list.current();
    return .quit;
}

pub fn view(app: *const App, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try tui.Style.paint(.{ .bold = true }, w, "What would you like?");
    try w.writeAll("\n\n");
    try app.list.view(w);
    try w.writeAll("\n\n");
    try keys.writeHelp(w, .{});
}

/// Called with the colors for the terminal's light or dark background.
pub fn useTheme(app: *App, theme: tui.Theme) void {
    app.list.useTheme(theme);
}

test "enter chooses the highlighted item" {
    var driver: tui.testing.Driver(App) = try .init(std.testing.allocator, .{}, .{});
    defer driver.deinit();
    try driver.expectFrameContains("What would you like?");
    try driver.press("down");
    try driver.press("enter");
    try std.testing.expect(driver.done());
    try std.testing.expectEqualStrings("latte", driver.model().chosen.?);
}
