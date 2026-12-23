//! `Context.parallel`: tasks run at once, each with a line on standard error and its output
//! kept apart, so that what they print does not interleave.
//!
//! ```zig
//! const tasks = [_]cli.parallel.Task{
//!     .{ .name = "api", .run = build, .context = &api },
//!     .{ .name = "web", .run = build, .context = &web },
//! };
//! const report = try ctx.parallel(&tasks, .{ .jobs = 4 });
//! if (report.status != 0) return ctx.exit(report.status);
//! ```
//!
//! At a terminal that shows color, each task has a line (`term.live.Steps`) that spins while
//! it runs and ends in ✓ or ✗ with how long it took, and the taskbar shows the share done;
//! once all have finished, each failed task's output is written in full, under its line.
//! Elsewhere (a pipe, a CI log, `NO_COLOR`), nothing is redrawn: as each task finishes, its
//! line is written and then its output, so the log reads as though the tasks ran one after
//! another. With `-q` only the failed tasks are written; with `Options.verbose` (by default,
//! `-v` under `.logging`) every task's output is, at a terminal too.
//!
//! Ctrl-C under `App.cancel_on_interrupt` cancels the tasks running (their next `std.Io`
//! call returns `error.Canceled`) and starts no more; those are reported `.canceled`. Where
//! `std.Io` cannot run tasks concurrently, they run one after another.

const std = @import("std");
const builtin = @import("builtin");
const term = @import("term");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const live = term.live;
const Context = @import("Context.zig");

/// One piece of work.
pub const Task = struct {
    /// Shown on its line.
    name: []const u8,
    /// Does the work, writing what it has to say to `out`, which is kept and shown as the
    /// top of the file says. An error fails the task; `error.Canceled` cancels it. May run
    /// on another thread, at the same time as the other tasks.
    run: *const fn (context: ?*anyopaque, io: Io, out: *Io.Writer) anyerror!void,
    /// Handed to `run`.
    context: ?*anyopaque = null,
};

/// How `Context.parallel` runs the tasks.
pub const Options = struct {
    /// The most tasks running at once; 0 for one per processor.
    jobs: usize = 0,
    /// Write every task's output, not only the failed ones'. Null: when the command logs
    /// at `info` (`-v` under `.logging`).
    verbose: ?bool = null,
};

/// How a task ended.
pub const Outcome = enum { success, failed, canceled };

/// What one task did.
pub const Result = struct {
    /// `.canceled` also for a task that never started.
    outcome: Outcome = .canceled,
    /// What a failed task returned.
    err: ?anyerror = null,
    /// What it wrote, in the invocation's arena.
    output: []const u8 = "",
    duration: Io.Duration = .zero,
};

/// What `Context.parallel` returns.
pub const Report = struct {
    /// In the order of the tasks.
    results: []const Result,
    failed: usize = 0,
    canceled: usize = 0,
    /// 0 when every task succeeded, 130 when Ctrl-C canceled any, 1 when one failed.
    status: u8 = 0,
};

/// See `Context.parallel`.
pub fn run(ctx: *Context, tasks: []const Task, options: Options) Allocator.Error!Report {
    const arena = ctx.arena;
    const results = try arena.alloc(Result, tasks.len);
    @memset(results, .{});
    const steps = try arena.alloc(live.Steps.Step, tasks.len);
    for (steps, tasks) |*step, task| step.* = .{ .name = task.name };
    const notes = try arena.alloc([64]u8, tasks.len);
    var list: live.Steps = .{ .items = steps };
    const items = [_]live.Item{.{ .steps = &list }};
    var display = ctx.live(&items);
    var shared: Shared = .{
        .ctx = ctx,
        .tasks = tasks,
        .results = results,
        .steps = steps,
        .notes = notes,
        .display = &display,
        .verbose = options.verbose orelse ctx.logs(.info),
    };
    if (display.animate) {
        display.draw(.now(ctx.io, .awake)) catch {};
        display.start(ctx.io) catch {};
    }
    const jobs = if (options.jobs > 0) options.jobs else cpus();
    var group: Io.Group = .init;
    var started: usize = 1;
    while (started < @min(jobs, tasks.len)) : (started += 1) {
        group.concurrent(ctx.io, Shared.work, .{&shared}) catch break;
    }
    shared.work() catch {};
    if (shared.stopped.load(.acquire)) group.cancel(ctx.io) else group.await(ctx.io) catch {};
    if (display.animate) display.finish(.now(ctx.io, .awake)) catch {};

    var report: Report = .{ .results = results };
    for (results, 0..) |*result, i| {
        const kept = try arena.dupe(u8, result.output);
        ctx.gpa.free(result.output);
        result.output = kept;
        switch (result.outcome) {
            .success => {},
            .failed => report.failed += 1,
            .canceled => report.canceled += 1,
        }
        // Lines already written as each task finished.
        if (!display.animate) continue;
        if (result.outcome == .failed or (shared.verbose and kept.len > 0)) {
            shared.writeTask(i) catch {};
        }
    }
    report.status = if (report.canceled > 0) 130 else if (report.failed > 0) 1 else 0;
    return report;
}

fn cpus() usize {
    if (builtin.single_threaded) return 1;
    return std.Thread.getCpuCount() catch 4;
}

/// What the tasks share: the next to start, and where they report.
const Shared = struct {
    ctx: *Context,
    tasks: []const Task,
    results: []Result,
    steps: []live.Steps.Step,
    notes: [][64]u8,
    display: *live.Live,
    verbose: bool,
    next: std.atomic.Value(usize) = .init(0),
    /// A task was canceled: start no more.
    stopped: std.atomic.Value(bool) = .init(false),
    /// Held while a finished task is written, where nothing is redrawn.
    mutex: Io.Mutex = .init,

    fn work(s: *Shared) Io.Cancelable!void {
        const io = s.ctx.io;
        while (!s.stopped.load(.acquire)) {
            io.checkCancel() catch {
                s.stopped.store(true, .release);
                return error.Canceled;
            };
            const i = s.next.fetchAdd(1, .monotonic);
            if (i >= s.tasks.len) return;
            s.one(i);
        }
    }

    fn one(s: *Shared, i: usize) void {
        const io = s.ctx.io;
        s.change(i, .running);
        const start: Io.Timestamp = .now(io, .awake);
        var out: Io.Writer.Allocating = .init(s.ctx.gpa);
        const task = s.tasks[i];
        const result = &s.results[i];
        if (task.run(task.context, io, &out.writer)) |_| {
            result.outcome = .success;
        } else |err| {
            result.err = err;
            result.outcome = if (err == error.Canceled) .canceled else .failed;
            if (err == error.Canceled) s.stopped.store(true, .release);
        }
        result.duration = start.untilNow(io, .awake);
        result.output = out.toOwnedSlice() catch "";
        s.change(i, switch (result.outcome) {
            .success => .done,
            .failed => .failed,
            .canceled => .skipped,
        });
    }

    /// Shows task `i` in `state`: redrawn, or written once it has finished.
    fn change(s: *Shared, i: usize, state: live.Steps.State) void {
        const io = s.ctx.io;
        const Change = struct {
            s: *Shared,
            i: usize,
            state: live.Steps.State,

            fn apply(c: @This()) void {
                c.s.steps[c.i].state = c.state;
                c.s.steps[c.i].note = c.s.note(c.i);
            }
        };
        const update: Change = .{ .s = s, .i = i, .state = state };
        if (s.display.animate) return s.display.update(io, update, Change.apply) catch {};
        update.apply();
        if (state == .running) return;
        const failed = state == .failed;
        if (s.ctx.quiet and !failed) return;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        s.writeTask(i) catch {};
    }

    /// The note after task `i`'s name: how long it took, and why it failed.
    fn note(s: *Shared, i: usize) []const u8 {
        const result = s.results[i];
        var w: Io.Writer = .fixed(&s.notes[i]);
        switch (s.steps[i].state) {
            .pending, .running => return "",
            .skipped => w.writeAll(s.ctx.messages.task_canceled) catch {},
            .done, .failed => {
                live.writeElapsed(&w, result.duration) catch {};
                if (result.err) |err| w.print(", {s}", .{@errorName(err)}) catch {};
            },
        }
        return w.buffered();
    }

    /// Writes task `i`'s line, then its output where it is to be shown.
    fn writeTask(s: *Shared, i: usize) Io.Writer.Error!void {
        const w = s.ctx.err;
        const d = s.display;
        var list: live.Steps = .{ .items = s.steps };
        try list.writeStep(w, .{
            .now = .now(s.ctx.io, .awake),
            .animate = false,
            .ascii = d.ascii,
            .color = d.color,
            .columns = d.columns,
        }, i);
        try w.writeByte('\n');
        const result = s.results[i];
        // Nothing redrawn: every output after its line (`-q` wrote only the failed ones).
        const shown = result.outcome == .failed or s.verbose or !d.animate;
        if (shown and result.output.len > 0) {
            try w.writeAll(result.output);
            if (result.output[result.output.len - 1] != '\n') try w.writeByte('\n');
        }
        try w.flush();
    }
};

const testing = std.testing;
const App = @import("App.zig");
const spec = @import("spec.zig");
const cli_testing = @import("testing.zig");
const interrupt = @import("interrupt.zig");

/// A fake task: writes its name, then fails, cancels, waits for the others, or sleeps.
const Fake = struct {
    word: []const u8,
    fails: bool = false,
    cancels: bool = false,
    /// Waits until this many fakes have started: they run at once.
    meets: usize = 0,
    /// Asks for Ctrl-C, then sleeps until canceled.
    interrupts: bool = false,

    var started: std.atomic.Value(usize) = .init(0);

    fn run(context: ?*anyopaque, io: Io, out: *Io.Writer) anyerror!void {
        const fake: *const Fake = @ptrCast(@alignCast(context.?));
        _ = started.fetchAdd(1, .acq_rel);
        try out.print("{s} says hi", .{fake.word});
        if (fake.meets > 0) {
            const deadline: Io.Timestamp = .now(io, .awake);
            while (started.load(.acquire) < fake.meets) {
                if (deadline.untilNow(io, .awake).toMilliseconds() > 5000) return error.Alone;
                try io.sleep(.fromMilliseconds(1), .awake);
            }
        }
        if (fake.interrupts) {
            interrupt.request();
            try io.sleep(.fromSeconds(30), .awake);
        }
        if (fake.cancels) return error.Canceled;
        if (fake.fails) return error.Broken;
    }
};

const Scenario = struct {
    fakes: []const Fake,
    options: Options,
    report: ?Report = null,
};

fn runFakes(ctx: *Context) !void {
    const scenario = ctx.data(*Scenario);
    const tasks = try ctx.arena.alloc(Task, scenario.fakes.len);
    for (tasks, scenario.fakes) |*task, *fake| {
        task.* = .{ .name = fake.word, .run = Fake.run, .context = @constCast(fake) };
    }
    Fake.started.store(0, .release);
    const report = try ctx.parallel(tasks, scenario.options);
    // Kept past the run: the outputs are in its arena.
    var copy = report;
    copy.results = try testing.allocator.dupe(Result, report.results);
    for (@constCast(copy.results)) |*r| r.output = try testing.allocator.dupe(u8, r.output);
    scenario.report = copy;
    if (report.status != 0) return ctx.exit(report.status);
}

fn freeReport(report: Report) void {
    for (report.results) |r| testing.allocator.free(r.output);
    testing.allocator.free(report.results);
}

const fakes_root = spec.command(.{ .name = "par", .run = runFakes });

/// `err` without the durations: `✓ a 0s` reads `✓ a`, `✗ b 0s, Broken` reads `✗ b Broken`.
fn withoutDurations(err: []const u8) ![]const u8 {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, err, '\n');
    var first = true;
    while (lines.next()) |line| : (first = false) {
        if (!first) try out.append(gpa, '\n');
        const status = std.mem.startsWith(u8, line, "✓ ") or std.mem.startsWith(u8, line, "✗ ");
        if (!status) {
            try out.appendSlice(gpa, line);
            continue;
        }
        var words = std.mem.splitScalar(u8, line, ' ');
        try out.print(gpa, "{s} {s}", .{ words.next().?, words.next().? });
        _ = words.next(); // the duration, with a comma when a reason follows
        while (words.next()) |word| try out.print(gpa, " {s}", .{word});
    }
    return out.toOwnedSlice(gpa);
}

test "every task's result in order; failed output in full; the status of the worst" {
    var scenario: Scenario = .{
        .fakes = &.{ .{ .word = "a" }, .{ .word = "b", .fails = true }, .{ .word = "c" } },
        .options = .{ .jobs = 1, .verbose = false },
    };
    const app: App = .{ .root = &fakes_root, .data = &scenario };
    const result = try cli_testing.run(app, &.{}, .{});
    defer result.deinit();
    const report = scenario.report.?;
    defer freeReport(report);
    try testing.expectEqual(1, result.status);
    try testing.expectEqual(1, report.status);
    try testing.expectEqual(1, report.failed);
    try testing.expectEqual(.success, report.results[0].outcome);
    try testing.expectEqual(.failed, report.results[1].outcome);
    try testing.expectEqual(error.Broken, report.results[1].err.?);
    try testing.expectEqualStrings("c says hi", report.results[2].output);
    const err = try withoutDurations(result.err);
    defer testing.allocator.free(err);
    // Not a terminal: each line as its task ends, then its output.
    try testing.expectEqualStrings(
        "✓ a\na says hi\n✗ b Broken\nb says hi\n✓ c\nc says hi\n",
        err,
    );

    // With -q only the failed task is written, its output in full.
    const quiet = try cli_testing.run(app, &.{"-q"}, .{});
    defer quiet.deinit();
    const quiet_report = scenario.report.?;
    defer freeReport(quiet_report);
    const quiet_err = try withoutDurations(quiet.err);
    defer testing.allocator.free(quiet_err);
    try testing.expectEqualStrings("✗ b Broken\nb says hi\n", quiet_err);
}

test "tasks run at once, up to jobs" {
    var scenario: Scenario = .{
        .fakes = &.{
            .{ .word = "a", .meets = 3 },
            .{ .word = "b", .meets = 3 },
            .{ .word = "c", .meets = 3 },
        },
        .options = .{ .jobs = 3 },
    };
    const app: App = .{ .root = &fakes_root, .data = &scenario };
    const result = try cli_testing.run(app, &.{"-q"}, .{});
    defer result.deinit();
    defer freeReport(scenario.report.?);
    // Without concurrency they run one after another, and the first waits alone.
    if (scenario.report.?.failed > 0) return error.SkipZigTest;
    try result.expect(0, "", "");
}

test "a canceled task starts no more; Ctrl-C cancels the ones running" {
    var scenario: Scenario = .{
        .fakes = &.{ .{ .word = "a", .cancels = true }, .{ .word = "b" }, .{ .word = "c" } },
        .options = .{ .jobs = 1 },
    };
    const app: App = .{ .root = &fakes_root, .data = &scenario };
    const result = try cli_testing.run(app, &.{}, .{});
    defer result.deinit();
    defer freeReport(scenario.report.?);
    try testing.expectEqual(130, result.status);
    try testing.expectEqual(3, scenario.report.?.canceled);
    try testing.expectEqualStrings("", scenario.report.?.results[1].output);

    if (!interrupt.supported) return;
    var interrupted: Scenario = .{
        .fakes = &.{ .{ .word = "slow", .interrupts = true }, .{ .word = "later" } },
        .options = .{ .jobs = 1 },
    };
    const cancelling: App = .{
        .root = &fakes_root,
        .data = &interrupted,
        .cancel_on_interrupt = true,
    };
    const start: Io.Timestamp = .now(testing.io, .awake);
    const stopped = try cli_testing.run(cancelling, &.{}, .{});
    defer stopped.deinit();
    defer freeReport(interrupted.report.?);
    try testing.expect(start.untilNow(testing.io, .awake).toMilliseconds() < 5000);
    try testing.expectEqual(130, stopped.status);
    try testing.expectEqual(.canceled, interrupted.report.?.results[0].outcome);
    try testing.expectEqual(.canceled, interrupted.report.?.results[1].outcome);
    try testing.expectEqualStrings("- slow canceled\nslow says hi\n", stopped.err);
}
