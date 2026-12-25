//! A row of tabs, one active, with the active tab's content below.
//!
//! ```zig
//! var tabs: Tabs = .{
//!     .titles = &.{ "Overview", "Details" },
//!     .contents = &.{ "Everything is fine.", "Really." },
//! };
//! _ = tabs.update(msg);
//! if (tabs.active == 1) showDetails();
//! ```
//!
//! Keys: right, l, or tab activates the next tab and left, h, or shift+tab the previous
//! one, wrapping around; 1-9 activate a tab by position. Tabs never quit: embed them in a
//! model that decides when it is done. Without `contents`, only the row of titles is drawn,
//! so a model can draw the content itself. Where the titles do not all fit the terminal,
//! the active one shows with as many beside it as do, and `…` for the rest.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;

const Tabs = @This();

titles: []const []const u8,
/// One text per tab, drawn below the titles; may be empty.
contents: []const []const u8 = &.{},
/// The index of the active tab.
active: usize = 0,
/// Written between titles.
separator: []const u8 = " │ ",
/// The zone the titles are marked in, for mouse clicks (`tui.zone`).
zone: u32 = tui.zone.id("tabs"),
/// The terminal's width, from the last resize.
terminal_width: ?usize = null,
styles: Styles = .{},

pub const Styles = struct {
    /// The active title: underlined as well as colored, so it shows under `NO_COLOR`.
    active: tui.Style = .{ .fg = .{ .indexed = 212 }, .bold = true, .underline = true },
    inactive: tui.Style = .{ .fg = .{ .indexed = 245 } },
    separator: tui.Style = .{ .fg = .{ .indexed = 238 } },
    content: tui.Style = .{
        .border = .rounded,
        .border_fg = .{ .indexed = 238 },
        .padding = .symmetric(0, 1),
    },

    pub fn fromTheme(theme: tui.Theme) Styles {
        var active = theme.selected;
        active.underline = true;
        var content: tui.Style = (Styles{}).content;
        content.border_fg = theme.border.fg;
        return .{
            .active = active,
            .inactive = theme.subtle,
            .separator = theme.border,
            .content = content,
        };
    }
};

/// Takes its styles from `theme` (`Styles.fromTheme`).
pub fn useTheme(tabs: *Tabs, theme: tui.Theme) void {
    tabs.styles = .fromTheme(theme);
}

/// What the user chose, to keep between runs (`tui.state`): the tab shown.
pub const State = struct { active: usize = 0 };

pub fn saveState(tabs: *const Tabs) State {
    return .{ .active = tabs.active };
}

/// Shows the tab again, if there still is one at that index.
pub fn restoreState(tabs: *Tabs, state: State) void {
    if (state.active < tabs.titles.len) tabs.active = state.active;
}

pub fn update(tabs: *Tabs, msg: tui.Msg) tui.Cmd {
    const key = switch (msg) {
        .key => |key| key,
        .mouse => |mouse| {
            tabs.click(mouse);
            return .none;
        },
        .resize => |size| {
            tabs.terminal_width = size.width;
            return .none;
        },
        else => return .none,
    };
    const count = tabs.titles.len;
    if (count == 0) return .none;
    if (key.matches("right") or key.matches("l") or key.matches("tab")) {
        tabs.active = (tabs.active + 1) % count;
    } else if (key.matches("left") or key.matches("h") or key.matches("shift+tab")) {
        tabs.active = (tabs.active + count - 1) % count;
    } else if (key.printable()) |c| {
        if (c >= '1' and c <= '9' and c - '1' < count) tabs.active = c - '1';
    }
    return .none;
}

/// A left click on a title makes its tab active.
fn click(tabs: *Tabs, mouse: tui.input.Mouse) void {
    if (mouse.button != .left or mouse.action != .press) return;
    const hit = mouse.inZone(tabs.zone) orelse return;
    if (hit.index < tabs.titles.len) tabs.active = hit.index;
}

/// What stands for the titles left out before and after those shown.
const more = "…";

/// The columns the titles from `start` to `end` take, with the marks for the rest.
fn rowWidth(tabs: *const Tabs, start: usize, end: usize) usize {
    var total = tui.width.of(tabs.separator) * (end - start - 1);
    for (tabs.titles[start..end]) |title| total += tui.width.of(title);
    if (start > 0) total += 2;
    if (end < tabs.titles.len) total += 2;
    return total;
}

/// The titles shown: all of them, or as many around the active one as fit.
fn window(tabs: *const Tabs) struct { usize, usize } {
    const n = tabs.titles.len;
    const columns = tabs.terminal_width orelse return .{ 0, n };
    if (n == 0 or tabs.rowWidth(0, n) <= columns) return .{ 0, n };
    var start = @min(tabs.active, n - 1);
    var end = start + 1;
    while (true) {
        if (end < n and tabs.rowWidth(start, end + 1) <= columns) {
            end += 1;
        } else if (start > 0 and tabs.rowWidth(start - 1, end) <= columns) {
            start -= 1;
        } else return .{ start, end };
    }
}

pub fn view(tabs: *const Tabs, w: *Writer) Writer.Error!void {
    const start, const end = tabs.window();
    if (start > 0) try tabs.styles.separator.paint(w, more ++ " ");
    // Only a title alone in the row can be too wide, beside the marks.
    const room: ?usize = if (tabs.terminal_width) |columns| columns -| 4 else null;
    for (tabs.titles[start..end], start..) |title, i| {
        if (i > start) try tabs.styles.separator.paint(w, tabs.separator);
        const style = if (i == tabs.active) tabs.styles.active else tabs.styles.inactive;
        try tui.zone.begin(w, tabs.zone, @intCast(i));
        try style.paintCut(w, title, if (end - start == 1) room else null);
        try tui.zone.end(w);
    }
    if (end < tabs.titles.len) try tabs.styles.separator.paint(w, " " ++ more);
    if (tabs.active < tabs.contents.len) {
        try w.writeByte('\n');
        const content = tabs.contents[tabs.active];
        try tabs.styles.content.within(tabs.terminal_width, content).render(w, content);
    }
}

const testing = std.testing;
const Driver = tui.testing.Driver(Tabs);

test "switching tabs shows their content" {
    var d: Driver = try .init(testing.allocator, .{
        .titles = &.{ "One", "Two", "Three" },
        .contents = &.{ "first", "second", "third" },
    }, .{});
    defer d.deinit();
    try d.expectFrame("One │ Two │ Three\n╭───────╮\n│ first │\n╰───────╯");
    try d.press("right");
    try d.expectFrameContains("│ second │");
    try d.press("tab");
    try d.press("l");
    try testing.expectEqual(0, d.model().active); // wrapped around
    try d.press("left");
    try testing.expectEqual(2, d.model().active);
    try d.press("shift+tab");
    try d.press("h");
    try testing.expectEqual(0, d.model().active);
    try d.press("3");
    try testing.expectEqual(2, d.model().active);
    try d.press("9"); // no ninth tab
    try testing.expectEqual(2, d.model().active);
    try testing.expect(!d.done());
}

test "titles only, and the active one styled" {
    var buffer: [128]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const tabs: Tabs = .{
        .titles = &.{ "a", "b" },
        .active = 1,
        .separator = "|",
        .styles = .{ .active = .{ .reverse = true }, .inactive = .{}, .separator = .{} },
    };
    var marked: Writer.Allocating = .init(testing.allocator);
    defer marked.deinit();
    try tabs.view(&marked.writer);
    try tui.ansi.downsample(&w, marked.written(), .truecolor);
    try testing.expectEqualStrings("a|\x1b[7mb\x1b[0m", w.buffered());
}

test "no tabs" {
    var tabs: Tabs = .{ .titles = &.{} };
    try testing.expectEqual(0, tabs.update(.{ .key = .{ .code = .right } }).len);
}

test "the mouse: a click on a title switches to its tab" {
    var d: Driver = try .init(testing.allocator, .{
        .titles = &.{ "One", "Two", "Three" },
        .contents = &.{ "first", "second", "third" },
    }, .{});
    defer d.deinit();
    const second = tui.width.of("One") + tui.width.of(d.model().separator);
    try d.send(.{ .mouse = .{ .x = @intCast(second), .y = 0, .button = .left, .action = .press } });
    try testing.expectEqual(1, d.model().active);
    try d.send(.{ .mouse = .{ .x = 0, .y = 1, .button = .left, .action = .press } });
    try testing.expectEqual(1, d.model().active);
    try d.click(tui.zone.id("tabs"), 2);
    try testing.expectEqual(2, d.model().active);
    // The separator is no title.
    try d.send(.{ .mouse = .{ .x = 3, .y = 0, .button = .left, .action = .press } });
    try testing.expectEqual(2, d.model().active);
}

test "the tab shown is kept between runs, while it is there" {
    var tabs: Tabs = .{ .titles = &.{ "a", "b", "c" } };
    tabs.active = 2;
    const state = tabs.saveState();
    var again: Tabs = .{ .titles = &.{ "a", "b", "c" } };
    again.restoreState(state);
    try std.testing.expectEqual(2, again.active);
    var fewer: Tabs = .{ .titles = &.{"a"} };
    fewer.restoreState(state);
    try std.testing.expectEqual(0, fewer.active);
}

test "titles that do not all fit: the active one, what fits beside it, and marks" {
    var d: tui.testing.Driver(Tabs) = try .init(testing.allocator, .{
        .titles = &.{ "Overview", "Details", "History", "Settings of everything" },
        .contents = &.{ "a", "b", "some more text here", "d" },
        .styles = .{ .active = .{}, .inactive = .{}, .separator = .{} },
    }, .{ .program = .{ .size = .{ .width = 21, .height = 8 } } });
    defer d.deinit();
    try d.expectFrameContains("Overview │ Details …\n");
    try d.press("right");
    try d.press("right");
    try d.expectFrameContains("… Details │ History …\n");
    // A click goes to the title drawn there.
    try d.click(d.model().zone, 1);
    try testing.expectEqual(1, d.model().active);
    try d.press("4");
    try d.expectFrameContains("… Settings of ever…\n");
}
