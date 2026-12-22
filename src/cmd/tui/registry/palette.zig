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
//! line labels them), so typing matches either. Keys: those of `filter`; enter picks the
//! highlighted action, esc cancels. `handle` never quits, for a palette inside a larger
//! model; `update`, for one run as a program, quits on either.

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

        const Self = @This();
        pub const Keymap = tui.Keymap(Action);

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
        /// `.canceled`. Never quits.
        pub fn handle(p: *Self, msg: tui.Msg) ?Action {
            if (msg == .key) {
                const key = msg.key;
                if (key.matches("enter") or key.matches("ctrl+q")) {
                    const index = p.filter.current() orelse return null;
                    p.filter.status = .submitted;
                    p.picked = p.actions[index];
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
