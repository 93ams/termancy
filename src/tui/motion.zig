//! Physics for animation, as harmonica does it: a damped spring that eases a value toward
//! a target (a progress bar filling, a panel sliding in), and a projectile under gravity.
//! Step them once per frame from a `Cmd.tick`.
//!
//! ```zig
//! var spring: tui.motion.Spring = .init(60, 6, 0.5); // 60 fps, frequency 6, damping 0.5
//! var position: f64 = 0;
//! var velocity: f64 = 0;
//! // each frame:
//! spring.update(&position, &velocity, target);
//! ```
//!
//! The spring is Ryan Juckett's closed-form damped harmonic oscillator, so it is stable
//! at any frame rate: under-damped (`damping` < 1) overshoots and settles, critically
//! damped (1) arrives fastest without overshoot, over-damped (> 1) arrives slowly.
//!
//! `Animation` does the bookkeeping: a value moving to a target over frames of the
//! program's clock, eased (`Easing`) or on a spring, a `Cmd.tick` a frame until it is
//! there. It lands exactly on the target, and jumps there at once with `reduce_motion`
//! (`reduced` reads `TERMANCY_REDUCED_MOTION`).
//!
//! ```zig
//! var width: tui.motion.Animation = .{ .id = 1, .reduce_motion = tui.motion.reduced(environ) };
//! // in update:
//! .key => return width.animateTo(40), // the first frame's tick, or none
//! .tick => |id| if (id == width.id) return width.step(), // the next one, until done
//! // in view: width.rounded(usize)
//! ```

const std = @import("std");
const Io = std.Io;
const Cmd = @import("Program.zig").Cmd;
const plain = @import("plain.zig");

/// Whether `TERMANCY_REDUCED_MOTION` asks for no animation: a true value (`1`, `yes`, `on`,
/// `true`), or any other text but a false one.
pub fn reduced(environ: *const std.process.Environ.Map) bool {
    const value = environ.get("TERMANCY_REDUCED_MOTION") orelse return false;
    return plain.parseBool(value) orelse (value.len > 0);
}

/// How an `Animation` moves from where it starts to its target.
pub const Easing = union(enum) {
    linear,
    ease_in_cubic,
    ease_out_cubic,
    ease_in_out_cubic,
    /// A `Spring`: takes as long as it takes to settle, ignoring `duration`; one that is
    /// retargeted while moving keeps its velocity.
    spring: struct { frequency: f64 = 18, damping: f64 = 1 },

    /// The part of the way covered at `t`, the part of the duration gone (0 to 1).
    pub fn at(easing: Easing, t_in: f64) f64 {
        const t = std.math.clamp(t_in, 0, 1);
        return switch (easing) {
            .linear, .spring => t,
            .ease_in_cubic => t * t * t,
            .ease_out_cubic => 1 - std.math.pow(f64, 1 - t, 3),
            .ease_in_out_cubic => if (t < 0.5)
                4 * t * t * t
            else
                1 - std.math.pow(f64, -2 * t + 2, 3) / 2,
        };
    }
};

/// A value moving toward `to`, a step a frame. `value` is where it is now.
pub const Animation = struct {
    value: f64 = 0,
    to: f64 = 0,
    /// Where the current move started.
    from: f64 = 0,
    velocity: f64 = 0,
    /// Time into the current move.
    elapsed: Io.Duration = .zero,
    duration: Io.Duration = .fromMilliseconds(150),
    /// Time between frames.
    frame: Io.Duration = .fromMilliseconds(16),
    easing: Easing = .ease_out_cubic,
    /// The tick id of its frames, to tell them from other timers.
    id: u32 = 0,
    /// Jump to the target at once.
    reduce_motion: bool = false,
    /// A frame is due.
    moving: bool = false,

    /// Resting at `value`.
    pub fn at(value: f64) Animation {
        return .{ .value = value, .to = value, .from = value };
    }

    /// Starts moving from where it is toward `to`: the first frame's tick, or nothing
    /// when a frame is already due (it carries the new target) or the value jumps there
    /// (`reduce_motion`, or already there).
    pub fn animateTo(a: *Animation, to: f64) Cmd {
        a.to = to;
        a.from = a.value;
        a.elapsed = .zero;
        if (a.reduce_motion or (a.value == to and a.velocity == 0)) {
            a.settle();
            return .none;
        }
        if (a.moving) return .none;
        a.moving = true;
        return .tick(a.frame, a.id);
    }

    /// Stops at the target at once.
    pub fn settle(a: *Animation) void {
        a.value = a.to;
        a.velocity = 0;
        a.moving = false;
    }

    /// One frame, on its tick: the next frame's tick, or nothing once at the target.
    pub fn step(a: *Animation) Cmd {
        if (!a.moving) return .none;
        a.elapsed = .fromNanoseconds(a.elapsed.nanoseconds + a.frame.nanoseconds);
        switch (a.easing) {
            .spring => |s| {
                const dt = @as(f64, @floatFromInt(a.frame.nanoseconds)) / std.time.ns_per_s;
                Spring.initStep(dt, s.frequency, s.damping).update(&a.value, &a.velocity, a.to);
                if (@abs(a.value - a.to) < 0.001 and @abs(a.velocity) < 0.01) a.settle();
            },
            else => {
                const total: f64 = @floatFromInt(@max(a.duration.nanoseconds, 1));
                const t = @as(f64, @floatFromInt(a.elapsed.nanoseconds)) / total;
                a.value = a.from + (a.to - a.from) * a.easing.at(t);
                if (t >= 1) a.settle();
            },
        }
        if (a.reduce_motion) a.settle();
        return if (a.moving) .tick(a.frame, a.id) else .none;
    }

    /// Whether it is at rest on its target.
    pub fn done(a: *const Animation) bool {
        return !a.moving;
    }

    /// `value` rounded to an integer type `T`, clamped to its range: a size or position
    /// in cells.
    pub fn rounded(a: *const Animation, comptime T: type) T {
        const min: f64 = @floatFromInt(std.math.minInt(T));
        const max: f64 = @floatFromInt(std.math.maxInt(T));
        return @intFromFloat(std.math.clamp(@round(a.value), min, max));
    }
};

/// A damped spring, precomputed for one time step.
pub const Spring = struct {
    pos_pos: f64,
    pos_vel: f64,
    vel_pos: f64,
    vel_vel: f64,

    /// A spring stepped `fps` times a second, with `frequency` (angular, in radians a
    /// second: higher is faster) and `damping` (1 is critical).
    pub fn init(fps: f64, frequency: f64, damping: f64) Spring {
        return .initStep(1 / fps, frequency, damping);
    }

    /// A spring stepped every `dt` seconds.
    pub fn initStep(dt: f64, frequency_in: f64, damping_in: f64) Spring {
        const frequency = @max(frequency_in, 0);
        const damping = @max(damping_in, 0);
        const epsilon = 0.0001;
        if (frequency < epsilon) {
            return .{ .pos_pos = 1, .pos_vel = 0, .vel_pos = 0, .vel_vel = 1 };
        }
        if (damping > 1 + epsilon) {
            // Over-damped.
            const za = -frequency * damping;
            const zb = frequency * @sqrt(damping * damping - 1);
            const z1 = za - zb;
            const z2 = za + zb;
            const e1 = @exp(z1 * dt);
            const e2 = @exp(z2 * dt);
            const inv = 1 / (2 * zb);
            const e1_over = e1 * inv;
            const e2_over = e2 * inv;
            const z1e1 = z1 * e1_over;
            const z2e2 = z2 * e2_over;
            return .{
                .pos_pos = e1_over * z2 - z2e2 + e2,
                .pos_vel = -e1_over + e2_over,
                .vel_pos = (z1e1 - z2e2 + e2) * z2,
                .vel_vel = -z1e1 + z2e2,
            };
        }
        if (damping < 1 - epsilon) {
            // Under-damped.
            const omega_zeta = frequency * damping;
            const alpha = frequency * @sqrt(1 - damping * damping);
            const exp_term = @exp(-omega_zeta * dt);
            const cos_term = @cos(alpha * dt);
            const sin_term = @sin(alpha * dt);
            const inv_alpha = 1 / alpha;
            const exp_sin = exp_term * sin_term;
            const exp_cos = exp_term * cos_term;
            const exp_omega_zeta_sin_over_alpha = exp_term * omega_zeta * sin_term * inv_alpha;
            return .{
                .pos_pos = exp_cos + exp_omega_zeta_sin_over_alpha,
                .pos_vel = exp_sin * inv_alpha,
                .vel_pos = -exp_sin * alpha - omega_zeta * exp_omega_zeta_sin_over_alpha,
                .vel_vel = exp_cos - exp_omega_zeta_sin_over_alpha,
            };
        }
        // Critically damped.
        const exp_term = @exp(-frequency * dt);
        const time_exp = dt * exp_term;
        const time_exp_freq = time_exp * frequency;
        return .{
            .pos_pos = time_exp_freq + exp_term,
            .pos_vel = time_exp,
            .vel_pos = -frequency * time_exp_freq,
            .vel_vel = -time_exp_freq + exp_term,
        };
    }

    /// Moves `position` and `velocity` one step toward `target`.
    pub fn update(s: Spring, position: *f64, velocity: *f64, target: f64) void {
        const old = position.* - target;
        const old_velocity = velocity.*;
        position.* = old * s.pos_pos + old_velocity * s.pos_vel + target;
        velocity.* = old * s.vel_pos + old_velocity * s.vel_vel;
    }
};

/// A point in two or three dimensions.
pub const Point = struct { x: f64 = 0, y: f64 = 0, z: f64 = 0 };

/// Earth's gravity, pointing down the screen (y grows downward).
pub const gravity: Point = .{ .y = 9.81 };

/// A body thrown with a velocity and pulled by an acceleration, stepped every `dt`.
pub const Projectile = struct {
    position: Point,
    velocity: Point,
    acceleration: Point,
    dt: f64,

    /// A projectile stepped `fps` times a second.
    pub fn init(fps: f64, position: Point, velocity: Point, acceleration: Point) Projectile {
        return .{
            .position = position,
            .velocity = velocity,
            .acceleration = acceleration,
            .dt = 1 / fps,
        };
    }

    /// One step: the new position.
    pub fn update(p: *Projectile) Point {
        p.position.x += p.velocity.x * p.dt;
        p.position.y += p.velocity.y * p.dt;
        p.position.z += p.velocity.z * p.dt;
        p.velocity.x += p.acceleration.x * p.dt;
        p.velocity.y += p.acceleration.y * p.dt;
        p.velocity.z += p.acceleration.z * p.dt;
        return p.position;
    }
};

const testing = std.testing;

test "every kind of spring reaches its target" {
    for ([_]f64{ 0.2, 1, 2.5 }) |damping| {
        const spring: Spring = .init(60, 6, damping);
        var position: f64 = 0;
        var velocity: f64 = 0;
        var overshot = false;
        for (0..600) |_| {
            spring.update(&position, &velocity, 100);
            if (position > 100.5) overshot = true;
        }
        try testing.expectApproxEqAbs(100, position, 0.01);
        // Only an under-damped spring goes past the target.
        try testing.expectEqual(damping < 1, overshot);
    }
}

test "a spring with no frequency stays put" {
    const spring: Spring = .init(60, 0, 1);
    var position: f64 = 3;
    var velocity: f64 = 0;
    spring.update(&position, &velocity, 10);
    try testing.expectEqual(3, position);
}

test "a projectile falls" {
    var p: Projectile = .init(10, .{}, .{ .x = 1 }, gravity);
    var last: Point = .{};
    for (0..10) |_| last = p.update();
    try testing.expectApproxEqAbs(1, last.x, 1e-9);
    try testing.expect(last.y > 3 and last.y < 5);
}

test "easings start at 0 and end at 1" {
    inline for (.{ .linear, .ease_in_cubic, .ease_out_cubic, .ease_in_out_cubic }) |tag| {
        const easing: Easing = tag;
        try testing.expectEqual(0, easing.at(0));
        try testing.expectEqual(1, easing.at(1));
        try testing.expectEqual(1, easing.at(2));
    }
    try testing.expectEqual(0.5, (Easing{ .ease_in_out_cubic = {} }).at(0.5));
    try testing.expect((Easing{ .ease_in_cubic = {} }).at(0.5) < 0.5);
    try testing.expect((Easing{ .ease_out_cubic = {} }).at(0.5) > 0.5);
}

test "an animation steps to its target, landing exactly, then stops ticking" {
    var a: Animation = .{ .duration = .fromMilliseconds(64), .easing = .linear, .id = 9 };
    const first = a.animateTo(10);
    try testing.expectEqual(9, first.slice()[0].tick.id);
    // A second target while moving needs no second timer.
    try testing.expectEqual(0, a.animateTo(8).len);
    var frames: usize = 0;
    var seen: [4]i32 = undefined;
    while (!a.done()) : (frames += 1) {
        const next = a.step();
        seen[frames] = a.rounded(i32);
        try testing.expectEqual(@intFromBool(!a.done()), next.len);
    }
    try testing.expectEqualSlices(i32, &.{ 2, 4, 6, 8 }, &seen);
    try testing.expectEqual(8, a.value);
    try testing.expectEqual(0, a.step().len);
}

test "a spring animation settles on its target; reduced motion jumps there" {
    var a: Animation = .{ .easing = .{ .spring = .{} } };
    _ = a.animateTo(100);
    var frames: usize = 0;
    while (!a.done()) : (frames += 1) _ = a.step();
    try testing.expectEqual(100, a.value);
    try testing.expect(frames > 5 and frames < 200);

    var still: Animation = .{ .reduce_motion = true };
    try testing.expectEqual(0, still.animateTo(-3).len);
    try testing.expect(still.done());
    try testing.expectEqual(-3, still.rounded(i8));
    try testing.expectEqual(0, still.rounded(u8));
}

test reduced {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expect(!reduced(&environ));
    try environ.put("TERMANCY_REDUCED_MOTION", "1");
    try testing.expect(reduced(&environ));
    try environ.put("TERMANCY_REDUCED_MOTION", "off");
    try testing.expect(!reduced(&environ));
}
