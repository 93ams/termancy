//! Undo and redo for a model, by snapshots or by commands.
//!
//! Snapshots: `record` a copy of the state before each change; `undo` swaps the state
//! with the last copy, and `redo` swaps it back.
//!
//! ```zig
//! var history: tui.History(Board) = .{};
//! defer history.deinit(gpa);
//! _ = history.record(gpa, &board, null);
//! board.move(...);
//! _ = history.undo(gpa, &board); // board is as it was
//! ```
//!
//! Commands: `push` a step that was done (what it changed, enough to undo and redo it);
//! `undoSteps` gives the last group of steps to undo, latest last, and `redoSteps` the
//! same steps to do again.
//!
//! ```zig
//! var history: tui.History(Rename) = .{};
//! _ = history.push(gpa, .{ .file = 3, .before = "a", .after = "b" }, null);
//! for (history.undoSteps(gpa)) |step| ... // apply step.before, latest first
//! ```
//!
//! A step is a value of `T`: copied as it is, unless `T` declares `clone(*const T, gpa)
//! !T` (used by `record`) and `deinit(*T, gpa)`, called for steps the history lets go.
//!
//! Grouping: steps between `beginGroup` and `endGroup` are one step to undo; so are steps
//! with the same `Join.key` less than `window_ms` apart, as typing joins a word. A
//! snapshot taken inside a group, or joining the last one, is not kept: the state before
//! the first stands for them all. A new step forgets what was undone, and at most `limit`
//! steps (groups) are kept, the oldest let go first.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn History(comptime T: type) type {
    return struct {
        /// The most steps kept; 0 keeps none.
        limit: usize = 100,
        /// How close in time (milliseconds) steps with the same `Join.key` join.
        window_ms: i64 = 1000,
        /// The steps done, the oldest first.
        done: std.MultiArrayList(Entry) = .empty,
        /// The steps undone, the latest undone last.
        undone: std.MultiArrayList(Entry) = .empty,
        /// How deep `beginGroup` calls are nested.
        depth: usize = 0,
        /// Whether the open group has a step yet.
        grouped: bool = false,
        /// The last step's key and time, for the next to join.
        last: ?Join = null,
        next_group: u32 = 0,

        const Self = @This();
        const Steps = std.MultiArrayList(Entry);

        pub const Entry = struct { value: T, group: u32 };

        /// What a step is, to join it with the last: the same key within `window_ms`.
        pub const Join = struct { key: u64, at_ms: i64 };

        /// Frees every step.
        pub fn deinit(h: *Self, gpa: Allocator) void {
            h.clear(gpa);
            h.done.deinit(gpa);
            h.undone.deinit(gpa);
            h.* = undefined;
        }

        /// Forgets every step.
        pub fn clear(h: *Self, gpa: Allocator) void {
            freeAll(gpa, &h.done);
            freeAll(gpa, &h.undone);
            h.last = null;
            h.grouped = false;
        }

        pub fn canUndo(h: *const Self) bool {
            return h.done.len > 0;
        }

        pub fn canRedo(h: *const Self) bool {
            return h.undone.len > 0;
        }

        /// Steps until the matching `endGroup` are undone as one.
        pub fn beginGroup(h: *Self) void {
            if (h.depth == 0) h.grouped = false;
            h.depth += 1;
        }

        pub fn endGroup(h: *Self) void {
            h.depth -|= 1;
            if (h.depth == 0) h.grouped = false;
            h.last = null;
        }

        /// Keeps a copy of `state`, the state before a change, unless the change joins the
        /// last step (a group, or `join`). Whether a copy was kept; without memory, none is.
        pub fn record(h: *Self, gpa: Allocator, state: *const T, join: ?Join) bool {
            if (h.limit == 0 or h.joins(join)) return false;
            h.done.ensureUnusedCapacity(gpa, 1) catch return false;
            const copy = if (comptime has("clone"))
                state.clone(gpa) catch return false
            else
                state.*;
            h.append(gpa, copy, h.newGroup());
            return true;
        }

        /// Keeps `step`, a change done, joined to the last step when in a group or by
        /// `join`. The history owns it from here, and frees it when it cannot keep it.
        pub fn push(h: *Self, gpa: Allocator, step: T, join: ?Join) bool {
            var value = step;
            const room = if (h.done.ensureUnusedCapacity(gpa, 1)) true else |_| false;
            if (h.limit == 0 or !room) {
                free(gpa, &value);
                return false;
            }
            const group = if (h.joins(join)) h.done.items(.group)[h.done.len - 1] else h.newGroup();
            h.append(gpa, value, group);
            return true;
        }

        /// Swaps `current` with the state before the last step; whether there was one.
        pub fn undo(h: *Self, gpa: Allocator, current: *T) bool {
            return h.swap(gpa, &h.done, &h.undone, current);
        }

        /// Swaps `current` with the state the last `undo` left; whether there was one.
        pub fn redo(h: *Self, gpa: Allocator, current: *T) bool {
            return h.swap(gpa, &h.undone, &h.done, current);
        }

        /// Moves the last group of steps to those undone and returns them, in the order
        /// they were done (undo them latest first); empty when there are none. Valid until
        /// the history next changes.
        pub fn undoSteps(h: *Self, gpa: Allocator) []T {
            return h.move(gpa, &h.done, &h.undone);
        }

        /// Moves the last group undone back to those done and returns it, in the order to
        /// do it again; empty when there is none.
        pub fn redoSteps(h: *Self, gpa: Allocator) []T {
            return h.move(gpa, &h.undone, &h.done);
        }

        fn has(comptime name: []const u8) bool {
            return switch (@typeInfo(T)) {
                .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, name),
                else => false,
            };
        }

        fn free(gpa: Allocator, value: *T) void {
            if (comptime has("deinit")) value.deinit(gpa);
        }

        fn freeAll(gpa: Allocator, steps: *Steps) void {
            for (steps.items(.value)) |*value| free(gpa, value);
            steps.shrinkRetainingCapacity(0);
        }

        /// Whether a new step joins the last one, noting `join` for the next.
        fn joins(h: *Self, join: ?Join) bool {
            const top = h.done.len > 0;
            if (h.depth > 0) {
                defer h.grouped = true;
                return h.grouped and top;
            }
            defer h.last = join;
            const now = join orelse return false;
            const before = h.last orelse return false;
            return top and before.key == now.key and now.at_ms - before.at_ms < h.window_ms;
        }

        fn newGroup(h: *Self) u32 {
            h.next_group +%= 1;
            return h.next_group;
        }

        /// Appends to `done` (capacity ensured), forgetting what was undone and letting go
        /// of the oldest groups past `limit`.
        fn append(h: *Self, gpa: Allocator, value: T, group: u32) void {
            freeAll(gpa, &h.undone);
            h.done.appendAssumeCapacity(.{ .value = value, .group = group });
            const groups = h.done.items(.group);
            var count: usize = 1;
            for (groups[1..], groups[0 .. groups.len - 1]) |g, before| {
                count += @intFromBool(g != before);
            }
            while (count > h.limit) : (count -= 1) {
                const oldest = h.done.items(.group)[0];
                while (h.done.items(.group)[0] == oldest) {
                    free(gpa, &h.done.items(.value)[0]);
                    h.done.orderedRemove(0);
                }
            }
        }

        fn swap(h: *Self, gpa: Allocator, from: *Steps, to: *Steps, current: *T) bool {
            h.last = null;
            const entry = from.pop() orelse return false;
            to.ensureUnusedCapacity(gpa, 1) catch {
                from.appendAssumeCapacity(entry);
                return false;
            };
            to.appendAssumeCapacity(.{ .value = current.*, .group = entry.group });
            current.* = entry.value;
            return true;
        }

        fn move(h: *Self, gpa: Allocator, from: *Steps, to: *Steps) []T {
            h.last = null;
            const groups = from.items(.group);
            if (groups.len == 0) return &.{};
            var start = groups.len - 1;
            while (start > 0 and groups[start - 1] == groups[start]) start -= 1;
            to.ensureUnusedCapacity(gpa, groups.len - start) catch return &.{};
            const at = to.len;
            for (start..groups.len) |i| to.appendAssumeCapacity(from.get(i));
            from.shrinkRetainingCapacity(start);
            return to.items(.value)[at..];
        }
    };
}

const testing = std.testing;

test "snapshots of a plain value: undo, redo, and a new step forgets what was undone" {
    var h: History(i32) = .{};
    defer h.deinit(testing.allocator);
    var value: i32 = 1;
    try testing.expect(!h.canUndo());
    _ = h.record(testing.allocator, &value, null);
    value = 2;
    _ = h.record(testing.allocator, &value, null);
    value = 3;
    try testing.expect(h.undo(testing.allocator, &value));
    try testing.expectEqual(2, value);
    try testing.expect(h.undo(testing.allocator, &value));
    try testing.expectEqual(1, value);
    try testing.expect(!h.undo(testing.allocator, &value));
    try testing.expect(h.redo(testing.allocator, &value));
    try testing.expectEqual(2, value);
    try testing.expect(h.canRedo());
    _ = h.record(testing.allocator, &value, null);
    value = 9;
    try testing.expect(!h.canRedo());
    try testing.expect(h.undo(testing.allocator, &value));
    try testing.expectEqual(2, value);
}

test "snapshots copied by clone and freed by deinit; the limit lets the oldest go" {
    const Text = struct {
        bytes: []u8,
        pub fn clone(t: *const @This(), gpa: Allocator) Allocator.Error!@This() {
            return .{ .bytes = try gpa.dupe(u8, t.bytes) };
        }
        pub fn deinit(t: *@This(), gpa: Allocator) void {
            gpa.free(t.bytes);
        }
    };
    const gpa = testing.allocator;
    var h: History(Text) = .{ .limit = 2 };
    defer h.deinit(gpa);
    var text: Text = .{ .bytes = try gpa.dupe(u8, "a") };
    defer text.deinit(gpa);
    for ("bcd") |c| {
        _ = h.record(gpa, &text, null);
        text.deinit(gpa);
        text = .{ .bytes = try gpa.dupe(u8, &.{c}) };
    }
    try testing.expectEqual(2, h.done.len);
    try testing.expect(h.undo(gpa, &text));
    try testing.expect(h.undo(gpa, &text));
    try testing.expectEqualStrings("b", text.bytes);
    try testing.expect(!h.undo(gpa, &text));
}

test "commands: a group undoes as one, and redo does it again in order" {
    var h: History(u8) = .{};
    defer h.deinit(testing.allocator);
    _ = h.push(testing.allocator, 'a', null);
    h.beginGroup();
    _ = h.push(testing.allocator, 'b', null);
    _ = h.push(testing.allocator, 'c', null);
    h.endGroup();
    try testing.expectEqualStrings("bc", h.undoSteps(testing.allocator));
    try testing.expectEqualStrings("a", h.undoSteps(testing.allocator));
    try testing.expectEqualStrings("", h.undoSteps(testing.allocator));
    try testing.expectEqualStrings("a", h.redoSteps(testing.allocator));
    try testing.expectEqualStrings("bc", h.redoSteps(testing.allocator));
    try testing.expect(!h.canRedo());
}

test "steps with the same key join within the window, as typing joins a word" {
    var h: History(u8) = .{ .window_ms = 500 };
    defer h.deinit(testing.allocator);
    const typing: u64 = 1;
    _ = h.push(testing.allocator, 'h', .{ .key = typing, .at_ms = 0 });
    _ = h.push(testing.allocator, 'i', .{ .key = typing, .at_ms = 400 });
    // The window runs from the last step: still joined at 800.
    _ = h.push(testing.allocator, '!', .{ .key = typing, .at_ms = 800 });
    // Too late, and another key, start steps of their own.
    _ = h.push(testing.allocator, 'x', .{ .key = typing, .at_ms = 2000 });
    _ = h.push(testing.allocator, 'y', .{ .key = 2, .at_ms = 2001 });
    try testing.expectEqualStrings("y", h.undoSteps(testing.allocator));
    try testing.expectEqualStrings("x", h.undoSteps(testing.allocator));
    try testing.expectEqualStrings("hi!", h.undoSteps(testing.allocator));
    // A snapshot that joins the last step is not kept.
    var value: u8 = 0;
    try testing.expect(h.record(testing.allocator, &value, .{ .key = typing, .at_ms = 0 }));
    try testing.expect(!h.record(testing.allocator, &value, .{ .key = typing, .at_ms = 1 }));
}

test "a limit of 0 keeps nothing, and frees what it is given" {
    const Owned = struct {
        bytes: []u8,
        pub fn deinit(o: *@This(), gpa: Allocator) void {
            gpa.free(o.bytes);
        }
    };
    var h: History(Owned) = .{ .limit = 0 };
    defer h.deinit(testing.allocator);
    const bytes = try testing.allocator.dupe(u8, "x");
    try testing.expect(!h.push(testing.allocator, .{ .bytes = bytes }, null));
    try testing.expect(!h.canUndo());
}
