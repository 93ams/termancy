//! Dragging with the mouse: a left press in a zone, motion with the button held, and the
//! release. A component keeps a `Drag`, feeds it its `.mouse` messages, and acts on the
//! events it returns: reorder a list, move a divider. `Event.over` is the part of the same
//! zone under the pointer; a drop on another zone asks the release's `mouse.inZone`.
//!
//! ```zig
//! if (msg == .mouse) if (model.drag.feed(msg.mouse, rows)) |event| switch (event.phase) {
//!     .start, .move => model.target = if (event.over) |over| over.index else model.target,
//!     .drop => model.apply(event.from.index, model.target),
//! };
//! ```
//!
//! Programs with `Options.mouse` already receive drags: the terminal reports motion while
//! a button is held (button-event tracking, mode 1002), as `.motion` with the button. A
//! press and release without motion between them is a click and yields no event, so the
//! press still means what it means to the component. A press outside the zone, or any
//! release, ends a drag; `cancel` ends one without a drop (on Escape, say).

const std = @import("std");
const term = @import("term");
const input = term.input;
const zone = term.zone;

const Drag = @This();

/// The press that began the gesture, while the button is held.
held: ?Press = null,
/// The pointer moved since the press: the gesture is a drag, not a click.
moved: bool = false,
/// Where the pointer was at the last event.
last_x: u16 = 0,
last_y: u16 = 0,

/// Where the gesture began: the part of the zone pressed, kept by value since the zones
/// are laid out anew each frame.
pub const Press = struct {
    from: zone.Hit,
    /// The pressed part's rectangle, in frame cells, as drawn at the press.
    area: zone.Rect,
    x: u16,
    y: u16,
};

pub const Phase = enum {
    /// The first motion after the press.
    start,
    move,
    /// The release after motion.
    drop,
};

/// What the gesture did, with the zone part under the pointer now.
pub const Event = struct {
    phase: Phase,
    from: zone.Hit,
    /// The pressed part's rectangle at the press.
    area: zone.Rect,
    /// The part of the same zone under the pointer; null outside the zone.
    over: ?zone.Hit,
    /// The pointer, in frame cells.
    x: u16,
    y: u16,
    /// Cells moved since the press, and since the last event.
    dx: i32,
    dy: i32,
    step_x: i32,
    step_y: i32,
};

/// Feeds a mouse event; an event when the gesture is a drag in zone `zone_id`.
pub fn feed(d: *Drag, mouse: input.Mouse, zone_id: u32) ?Event {
    switch (mouse.action) {
        .press => {
            // The wheel scrolls during a drag (it arrives as presses) without ending it.
            switch (mouse.button) {
                .wheel_up, .wheel_down, .wheel_left, .wheel_right => return null,
                else => {},
            }
            d.cancel();
            if (mouse.button != .left) return null;
            const hit = mouse.inZone(zone_id) orelse return null;
            const zones = mouse.zones orelse return null;
            d.held = .{
                .from = hit,
                .area = zones.find(zone_id, hit.index) orelse return null,
                .x = mouse.x,
                .y = mouse.y,
            };
            d.last_x = mouse.x;
            d.last_y = mouse.y;
            return null;
        },
        .motion => {
            if (d.held == null or mouse.button != .left) return null;
            if (!d.moved and mouse.x == d.last_x and mouse.y == d.last_y) return null;
            const phase: Phase = if (d.moved) .move else .start;
            d.moved = true;
            return d.event(phase, mouse, zone_id);
        },
        .release => {
            defer d.cancel();
            if (d.held == null or !d.moved) return null;
            return d.event(.drop, mouse, zone_id);
        },
    }
}

/// Whether a drag is under way (the pointer moved with the button held).
pub fn dragging(d: *const Drag) bool {
    return d.held != null and d.moved;
}

/// Ends the gesture without a drop.
pub fn cancel(d: *Drag) void {
    d.held = null;
    d.moved = false;
}

fn event(d: *Drag, phase: Phase, mouse: input.Mouse, zone_id: u32) Event {
    const held = d.held.?;
    const e: Event = .{
        .phase = phase,
        .from = held.from,
        .area = held.area,
        .over = mouse.inZone(zone_id),
        .x = mouse.x,
        .y = mouse.y,
        .dx = @as(i32, mouse.x) - held.x,
        .dy = @as(i32, mouse.y) - held.y,
        .step_x = @as(i32, mouse.x) - d.last_x,
        .step_y = @as(i32, mouse.y) - d.last_y,
    };
    d.last_x = mouse.x;
    d.last_y = mouse.y;
    return e;
}

const testing = std.testing;

test "press, motion, and release in a zone: start, move, drop; a click is no drag" {
    var map: zone.Map = .{};
    defer map.deinit(testing.allocator);
    const rows = zone.id("rows");
    for (0..3) |i| {
        try map.spans.append(testing.allocator, .{
            .id = rows,
            .index = @intCast(i),
            .row = i,
            .start = 0,
            .end = 5,
        });
    }
    var d: Drag = .{};
    const at = struct {
        fn mouse(m: *const zone.Map, x: u16, y: u16, action: input.Mouse.Action) input.Mouse {
            return .{ .x = x, .y = y, .button = .left, .action = action, .zones = m };
        }
    };
    // A click.
    try testing.expectEqual(null, d.feed(at.mouse(&map, 1, 0, .press), rows));
    try testing.expectEqual(null, d.feed(at.mouse(&map, 1, 0, .release), rows));
    try testing.expect(!d.dragging());
    // A drag from row 0 to row 2, past the zone and back.
    _ = d.feed(at.mouse(&map, 1, 0, .press), rows);
    const start = d.feed(at.mouse(&map, 1, 1, .motion), rows).?;
    try testing.expectEqual(Phase.start, start.phase);
    try testing.expectEqual(1, start.over.?.index);
    try testing.expectEqual(0, start.from.index);
    const outside = d.feed(at.mouse(&map, 9, 1, .motion), rows).?;
    try testing.expectEqual(null, outside.over);
    try testing.expectEqual(8, outside.step_x);
    const drop = d.feed(at.mouse(&map, 2, 2, .release), rows).?;
    try testing.expectEqual(Phase.drop, drop.phase);
    try testing.expectEqual(2, drop.over.?.index);
    try testing.expectEqual(2, drop.dy);
    try testing.expectEqual(1, drop.dx);
    try testing.expect(!d.dragging());
    // A press outside the zone starts nothing; a motion with no press is nothing.
    _ = d.feed(at.mouse(&map, 9, 0, .press), rows);
    try testing.expectEqual(null, d.feed(at.mouse(&map, 1, 1, .motion), rows));
    // The wheel mid-drag leaves it going.
    _ = d.feed(at.mouse(&map, 1, 0, .press), rows);
    _ = d.feed(at.mouse(&map, 1, 1, .motion), rows);
    var wheel = at.mouse(&map, 1, 1, .press);
    wheel.button = .wheel_down;
    try testing.expectEqual(null, d.feed(wheel, rows));
    try testing.expect(d.dragging());
    try testing.expectEqual(Phase.drop, d.feed(at.mouse(&map, 1, 2, .release), rows).?.phase);
    // Cancelled mid-drag: the release drops nothing.
    _ = d.feed(at.mouse(&map, 1, 0, .press), rows);
    _ = d.feed(at.mouse(&map, 1, 1, .motion), rows);
    d.cancel();
    try testing.expectEqual(null, d.feed(at.mouse(&map, 1, 2, .release), rows));
}
