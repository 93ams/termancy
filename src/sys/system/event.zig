//! Waiting for an `Io.Event` with a deadline that holds.
//!
//! `Io.Event.waitTimeout` returns `error.Timeout` both when the timeout expires and on a
//! spurious wakeup, which its documentation allows. Code that takes every `error.Timeout`
//! for an expired deadline gives up early, at random: a connection dropped before its
//! request arrived, a login abandoned, a child reported as timed out. `waitSet` waits again
//! until the event is set or the deadline has really passed.

const std = @import("std");
const Io = std.Io;

/// Waits until `event` is set or `timeout` has passed, whatever spurious wakeups happen
/// meanwhile: `error.Timeout` means the deadline passed with the event unset.
pub fn waitSet(event: *Io.Event, io: Io, timeout: Io.Timeout) Io.Event.WaitTimeoutError!void {
    const deadline = timeout.toDeadline(io);
    while (true) {
        event.waitTimeout(io, deadline) catch |err| switch (err) {
            error.Timeout => {
                if (event.isSet()) return;
                switch (deadline) {
                    .none => continue,
                    .deadline => |d| if (d.untilNow(io).raw.nanoseconds >= 0) return error.Timeout else continue,
                    .duration => unreachable, // `toDeadline` made it a deadline
                }
            },
            error.Canceled => return error.Canceled,
        };
        return;
    }
}

test "waitSet returns once the event is set" {
    const io = std.testing.io;
    var event: Io.Event = .unset;
    event.set(io);
    try waitSet(&event, io, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } });
}

test "waitSet times out on an event never set" {
    const io = std.testing.io;
    var event: Io.Event = .unset;
    try std.testing.expectError(error.Timeout, waitSet(&event, io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));
}
