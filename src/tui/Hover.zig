//! The part of a zone under the mouse pointer, for a hover style or a tooltip. A component
//! keeps a `Hover`, feeds it its `.mouse` messages, and draws the part `index` names its
//! own way.
//!
//! ```zig
//! // in start: every movement, not only drags (any-event tracking, mode 1003)
//! return .mouse(.motion);
//! // in update:
//! if (msg == .mouse) _ = model.hover.feed(msg.mouse, rows);
//! // in view:
//! const style = if (model.hover.index() == i) styles.hover else styles.item;
//! ```
//!
//! Hovering is opt-in: only motion with no button held moves it, which a terminal reports
//! only in any-event mode, as `Cmd.mouse(.motion)` asks. Without it nothing is hovered.

const term = @import("term");
const input = term.input;
const zone = term.zone;

const Hover = @This();

/// The part under the pointer; null when the pointer is outside the zone.
over: ?zone.Hit = null,
/// That part's rectangle, in frame cells.
area: zone.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
/// The pointer, in frame cells.
x: u16 = 0,
y: u16 = 0,

/// Follows the pointer in zone `zone_id` (motion with no button held; other events are
/// ignored); whether the part under it changed.
pub fn feed(h: *Hover, mouse: input.Mouse, zone_id: u32) bool {
    if (mouse.action != .motion or mouse.button != .none) return false;
    const before = h.index();
    h.x = mouse.x;
    h.y = mouse.y;
    h.over = mouse.inZone(zone_id);
    if (h.over) |hit| h.area = mouse.zones.?.find(zone_id, hit.index).?;
    return before != h.index();
}

/// The index of the part under the pointer.
pub fn index(h: *const Hover) ?usize {
    return if (h.over) |hit| hit.index else null;
}

/// Forgets the part, as when the pointer leaves the window.
pub fn clear(h: *Hover) void {
    h.over = null;
}

const std = @import("std");

test feed {
    var zones: zone.Map = .{};
    defer zones.deinit(std.testing.allocator);
    const span: zone.Span = .{ .id = 7, .index = 2, .row = 1, .start = 3, .end = 9 };
    try zones.spans.append(std.testing.allocator, span);
    var hover: Hover = .{};
    const at = struct {
        fn at(x: u16, y: u16, map: *const zone.Map) input.Mouse {
            return .{ .x = x, .y = y, .button = .none, .action = .motion, .zones = map };
        }
    }.at;
    try std.testing.expect(hover.feed(at(4, 1, &zones), 7));
    try std.testing.expectEqual(2, hover.index());
    try std.testing.expectEqual(3, hover.area.x);
    try std.testing.expect(!hover.feed(at(5, 1, &zones), 7));
    var press = at(0, 0, &zones);
    press.action = .press;
    try std.testing.expect(!hover.feed(press, 7)); // not motion: nothing changes
    try std.testing.expectEqual(2, hover.index());
    try std.testing.expect(hover.feed(at(0, 0, &zones), 7));
    try std.testing.expectEqual(null, hover.index());
}
