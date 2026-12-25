//! A command palette: the actions of a `tui.Keymap`, each with what it does and its keys,
//! narrowed by fuzzy matching as you type (`filter`); enter picks the highlighted one.
//!
//! ```zig
//! const Action = enum { open, save, quit };
//! const keys: tui.Keymap(Command) = .{ .bindings = &.{
//!     .{ .keys = &.{"ctrl+o"}, .action = .open, .help = "open a file" },
//!     .{ .keys = &.{"ctrl+s"}, .action = .save, .help = "save" },
//! } };
//! var palette: Palette(Command) = try .init(gpa, keys);
//! defer palette.deinit();
//! // embedded: forward messages while it is open, and run what it picks
//! if (palette.handle(msg)) |action| run(action);
//! if (palette.filter.status == .canceled) close();
//! ```
//!
//! The rows are the enabled bindings that have help: the help, then the keys (as the help
//! line labels them), so typing matches either; the actions picked last come first. Keys:
//! those of `filter`; enter picks the highlighted action, esc cancels. `handle` never
//! quits, for a palette inside a larger model; `update`, for one run as a program, quits on
//! either.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Filter = @import("filter.zig");

pub fn Palette(comptime Action: type) type {
    return struct {
        filter: Filter,
        /// The action of each row, by index into `filter.items`.
        actions: []Action,
        /// The rows' text, owned.
        rows: [][]u8,
        /// The action picked, once it is.
        picked: ?Action = null,
        /// The names of the actions picked last, newest first, which lead the rows.
        recent: [max_recent][]const u8 = undefined,
        recent_len: usize = 0,

        const Self = @This();
        pub const Keymap = tui.Keymap(Action);

        /// The most recent actions kept.
        pub const max_recent = 8;

        /// What the user did, to keep between runs (`tui.state`): the actions picked last,
        /// by name, newest first.
        pub const State = struct { recent: []const []const u8 = &.{} };

        /// The recent actions; valid while the palette is.
        pub fn saveState(p: *const Self) State {
            return .{ .recent = p.recent[0..p.recent_len] };
        }

        /// Puts the actions picked last first again, those that are still there.
        pub fn restoreState(p: *Self, state: State) void {
            var i = @min(state.recent.len, max_recent);
            while (i > 0) {
                i -= 1;
                for (p.actions, 0..) |action, row| {
                    if (!std.mem.eql(u8, nameOf(action), state.recent[i])) continue;
                    p.promote(row);
                    break;
                }
            }
            p.filter.refilter() catch {};
            p.filter.list.moveTo(0);
        }

        fn nameOf(action: Action) []const u8 {
            return if (@typeInfo(Action) == .@"enum") @tagName(action) else "";
        }

        /// Moves row `index` to the top and its action to the front of `recent`.
        fn promote(p: *Self, index: usize) void {
            std.mem.rotate(Action, p.actions[0 .. index + 1], index);
            std.mem.rotate([]u8, p.rows[0 .. index + 1], index);
            const name = nameOf(p.actions[0]);
            if (name.len == 0) return;
            // The entries that move down one: those before the name's old place, or all
            // that fit.
            const len = for (p.recent[0..p.recent_len], 0..) |seen, j| {
                if (std.mem.eql(u8, seen, name)) break j;
            } else @min(p.recent_len, max_recent - 1);
            std.mem.copyBackwards([]const u8, p.recent[1 .. len + 1], p.recent[0..len]);
            p.recent[0] = name;
            p.recent_len = @max(p.recent_len, len + 1);
        }

        /// A palette of `keymap`'s actions, with an empty query.
        pub fn init(gpa: Allocator, keymap: Keymap) Allocator.Error!Self {
            var actions: std.ArrayList(Action) = .empty;
            defer actions.deinit(gpa);
            var rows: std.ArrayList([]u8) = .empty;
            defer {
                for (rows.items) |row| gpa.free(row);
                rows.deinit(gpa);
            }
            var widest: usize = 0;
            for (keymap.bindings) |binding| {
                if (binding.enabled) widest = @max(widest, tui.width.of(binding.help));
            }
            for (keymap.bindings) |binding| {
                if (!binding.enabled or binding.help.len == 0) continue;
                var buffer: [64]u8 = undefined;
                const label = binding.label orelse tui.keymap.labelOf(&buffer, binding.keys);
                var row: std.ArrayList(u8) = .empty;
                defer row.deinit(gpa);
                try row.appendSlice(gpa, binding.help);
                try row.appendNTimes(gpa, ' ', widest - tui.width.of(binding.help) + 2);
                try row.appendSlice(gpa, label);
                try actions.append(gpa, binding.action);
                const text = try row.toOwnedSlice(gpa);
                errdefer gpa.free(text);
                try rows.append(gpa, text);
            }
            const owned_rows = try rows.toOwnedSlice(gpa);
            errdefer {
                for (owned_rows) |row| gpa.free(row);
                gpa.free(owned_rows);
            }
            const owned_actions = try actions.toOwnedSlice(gpa);
            errdefer gpa.free(owned_actions);
            var filter: Filter = try .init(gpa, @ptrCast(owned_rows));
            filter.query.placeholder = tui.Messages.english.palette_placeholder;
            return .{ .filter = filter, .actions = owned_actions, .rows = owned_rows };
        }

        /// Takes its words from `messages`, the placeholder too unless it was changed.
        pub fn useMessages(p: *Self, messages: *const tui.Messages) void {
            const query = &p.filter.query;
            if (query.placeholder.ptr == p.filter.messages.palette_placeholder.ptr) {
                query.placeholder = messages.palette_placeholder;
            }
            p.filter.useMessages(messages);
        }

        /// Takes its styles from `theme`, as its filter does.
        pub fn useTheme(p: *Self, theme: tui.Theme) void {
            p.filter.useTheme(theme);
        }

        pub fn deinit(p: *Self) void {
            const gpa = p.filter.gpa;
            p.filter.deinit();
            for (p.rows) |row| gpa.free(row);
            gpa.free(p.rows);
            gpa.free(p.actions);
            p.* = undefined;
        }

        /// Empties the query and forgets the last pick, to open the palette again.
        pub fn reset(p: *Self) Allocator.Error!void {
            try p.filter.query.setValue("");
            p.filter.status = .active;
            p.picked = null;
            try p.filter.refilter();
            p.filter.list.moveTo(0);
        }

        /// Takes `msg`; returns the action enter picks. Esc sets `filter.status` to
        /// `.canceled`. Never quits, and has no command to return: a model that wants ctrl+v
        /// to paste where the terminal lets it through returns `tui.Cmd.paste` for it.
        pub fn handle(p: *Self, msg: tui.Msg) ?Action {
            if (msg == .key) {
                const key = msg.key;
                if (key.matches("enter") or key.matches("ctrl+q")) {
                    const index = p.filter.current() orelse return null;
                    p.filter.status = .submitted;
                    p.picked = p.actions[index];
                    p.promote(index);
                    p.filter.refilter() catch {};
                    return p.picked;
                }
                if (key.matches("esc")) {
                    p.filter.status = .canceled;
                    return null;
                }
            }
            _ = p.filter.update(msg);
            return null;
        }

        /// As a program of its own: quits once an action is picked, or on esc.
        pub fn update(p: *Self, msg: tui.Msg) tui.Cmd {
            if (msg == .key and msg.key.matches("ctrl+v")) return .paste;
            _ = p.handle(msg);
            return if (p.filter.status == .active) .none else .quit;
        }

        pub fn view(p: *const Self, w: *Writer) Writer.Error!void {
            try p.filter.view(w);
        }
    };
}

const testing = std.testing;
const Command = enum { open, save, save_as, quit };
const keys: tui.Keymap(Command) = .{ .bindings = &.{
    .{ .keys = &.{"ctrl+o"}, .action = .open, .help = "open a file" },
    .{ .keys = &.{"ctrl+s"}, .action = .save, .help = "save" },
    .{ .keys = &.{"ctrl+shift+s"}, .action = .save_as, .help = "save as", .label = "⇧^S" },
    .{ .keys = &.{"ctrl+w"}, .action = .quit, .help = "close", .enabled = false },
    .{ .keys = &.{"q"}, .action = .quit },
} };

test "each action shows with its keys; typing narrows, enter picks and quits" {
    var palette: Palette(Command) = try .init(testing.allocator, keys);
    palette.filter.styles = .{ .header = .{}, .match = .{}, .chosen = .{}, .count = .{} };
    palette.filter.list.styles = .{ .cursor = .{} };
    var d: tui.testing.Driver(Palette(Command)) = try .init(testing.allocator, palette, .{});
    defer d.deinit();
    try d.expectFrame(
        \\> Type a command...
        \\> open a file  ctrl+o
        \\  save         ctrl+s
        \\  save as      ⇧^S
        \\3/3
    );
    try d.typeText("save as");
    try d.expectFrame("> save as \n> save as      ⇧^S\n1/3");
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Command.save_as, d.model().picked.?);
}

test "embedded: handle returns the pick and never quits; esc cancels; reset reopens" {
    var palette: Palette(Command) = try .init(testing.allocator, keys);
    defer palette.deinit();
    for ("ctrl+o") |c| {
        try testing.expectEqual(null, palette.handle(.{ .key = .{ .code = .{ .char = c } } }));
    }
    try testing.expectEqual(Command.open, palette.handle(.{ .key = .{ .code = .enter } }).?);
    try palette.reset();
    try testing.expectEqual(Filter.Status.active, palette.filter.status);
    try testing.expectEqual(3, palette.filter.list.items.len);
    try testing.expectEqual(null, palette.handle(.{ .key = .{ .code = .escape } }));
    try testing.expectEqual(Filter.Status.canceled, palette.filter.status);
    try testing.expectEqual(tui.Cmd.quit.len, palette.update(.{ .key = .{ .code = .escape } }).len);
}

test "the actions picked last come first, and are kept between runs" {
    var palette: Palette(Command) = try .init(testing.allocator, keys);
    defer palette.deinit();
    _ = palette.handle(.{ .key = .{ .code = .down } });
    _ = palette.handle(.{ .key = .{ .code = .down } });
    try testing.expectEqual(Command.save_as, palette.handle(.{ .key = .{ .code = .enter } }).?);
    try testing.expectEqual(Command.save_as, palette.actions[0]);
    try palette.reset();
    _ = palette.handle(.{ .key = .{ .code = .down } });
    try testing.expectEqual(Command.open, palette.handle(.{ .key = .{ .code = .enter } }).?);
    const state = palette.saveState();
    try testing.expectEqual(2, state.recent.len);
    try testing.expectEqualStrings("open", state.recent[0]);
    try testing.expectEqualStrings("save_as", state.recent[1]);

    var again: Palette(Command) = try .init(testing.allocator, keys);
    defer again.deinit();
    again.restoreState(.{ .recent = &.{ "open", "gone", "save_as" } });
    try testing.expectEqualSlices(Command, &.{ .open, .save_as, .save }, again.actions);
    try testing.expectEqual(0, again.filter.current().?);
}
