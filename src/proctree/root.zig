//! `proctree` - child processes that can be stopped together with what they started:
//! canceling `sh -c "server | tee log"` must not leave the server running.
//!
//! ```zig
//! var tree: proctree.Tree = try .spawn(io, .{ .argv = argv, .stdin = .ignore }, .tree);
//! errdefer tree.stop(io);
//! const term = try tree.wait(io);
//! ```
//!
//! On POSIX the child leads a process group of its own, which is signaled; on Windows it
//! and its descendants are in a job object, which is terminated. A process that leaves on
//! purpose (`setsid`, `CREATE_BREAKAWAY_FROM_JOB`: daemons) is not reached, and nothing is
//! stopped when the child ends by itself.
//!
//! A process group has a price, so `Reach` is chosen per call. A child in a group of its
//! own is a background job to the terminal: Ctrl-C and Ctrl-Z typed there do not reach
//! it, and it is stopped (`SIGTTIN`) when it reads the terminal, `/dev/tty` included,
//! where `ssh`, `sudo`, and `git` ask for passwords. Children that talk to the user get
//! `Reach.child`.
//!
//! Shared by `cli` (`cli.mcp`, `.watch`), `tui` (`sources.process`), and `sys`
//! (`sys.process`); it imports only `std`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const posix = std.posix;
const Child = std.process.Child;
const native_os = builtin.os.tag;
const is_windows = native_os == .windows;

/// How long `Tree.stop` waits between asking (`SIGTERM`) and killing (`SIGKILL`).
pub const grace: Io.Duration = .fromSeconds(2);

/// How long the others in the group keep once the child itself has ended.
// shortcut: while the child is not reaped, which keeps the group's id from being reused,
// POSIX cannot say whether the group holds anyone else, so they do not get all of
// `grace`; look through /proc and its kin if what they clean up needs longer.
const settle: Io.Duration = .fromMilliseconds(50);

/// What `Tree.stop` stops.
pub const Reach = enum {
    /// The child alone, left in this process's group: it shares the terminal.
    child,
    /// The child and what it started.
    tree,
};

/// A child process, and what it started.
pub const Tree = struct {
    child: Child,
    reach: Reach,
    /// The job object, where one could be made.
    job: if (is_windows) ?std.os.windows.HANDLE else void,

    /// Starts a child. `.tree` sets `options.pgid`, which must be null then.
    pub fn spawn(
        io: Io,
        options: std.process.SpawnOptions,
        reach: Reach,
    ) std.process.SpawnError!Tree {
        if (reach == .child) return .{
            .child = try std.process.spawn(io, options),
            .reach = reach,
            .job = if (is_windows) null,
        };
        var how = options;
        assert(how.pgid == null);
        if (!is_windows) {
            how.pgid = 0;
            // Returns once the child has run `exec`, so its group exists.
            return .{ .child = try std.process.spawn(io, how), .reach = reach, .job = {} };
        }
        // Suspended until it is in the job, so nothing it starts can be missed.
        how.start_suspended = true;
        const child = try std.process.spawn(io, how);
        const job = win.jobWith(child.id.?);
        if (!options.start_suspended) _ = win.ntdll.NtResumeThread(child.thread_handle, null);
        return .{ .child = child, .reach = reach, .job = job };
    }

    /// Waits for the child (not for what it started, which runs on), then frees its
    /// resources. Canceled, it can still be stopped.
    pub fn wait(tree: *Tree, io: Io) Child.WaitError!Child.Term {
        const term = try waitFor(&tree.child, io);
        tree.closeJob();
        return term;
    }

    /// Stops the child, and with `Reach.tree` what it started, waits for the child, and
    /// frees its resources: `SIGTERM`, then `SIGKILL` to what is left once `grace` has
    /// passed or, shortly, once the child has ended. Windows has no such request: it ends
    /// them at once. Does nothing after `wait` or `stop` returned. Not canceled.
    pub fn stop(tree: *Tree, io: Io) void {
        tree.stopWithin(io, grace);
    }

    /// `stop` with a `limit` other than `grace`.
    pub fn stopWithin(tree: *Tree, io: Io, limit: Io.Duration) void {
        if (tree.child.id == null) return;
        if (!is_windows) tree.ask(.TERM);
        _ = tree.endWithin(io, limit);
    }

    /// Asks them to end, and returns at once: `SIGHUP`, as when their terminal goes away; ends
    /// them on Windows. `endWithin` says how it went. Not after `wait` or `stop` returned.
    pub fn hangUp(tree: *Tree) void {
        if (is_windows) {
            if (tree.job) |job| _ = win.TerminateJobObject(job, 1);
        } else tree.ask(.HUP);
    }

    fn ask(tree: *Tree, signal: posix.SIG) void {
        // The child is not reaped yet, so its id, and with it its group's, cannot have been given
        // to another process.
        posix.kill(tree.target(), signal) catch {};
        // One stopped (by the terminal, say) acts on it only when continued.
        posix.kill(tree.target(), .CONT) catch {};
    }

    fn target(tree: *const Tree) posix.pid_t {
        const id = tree.child.id.?;
        assert(id > 1); // 0 and -1 would signal this process's group, and everyone
        return if (tree.reach == .tree) -id else id;
    }

    /// `stop` for those that were asked already: how the child ended, by itself within `limit`
    /// or killed after it; null when that cannot be told. Not canceled.
    pub fn endWithin(tree: *Tree, io: Io, limit: Io.Duration) ?Child.Term {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        if (is_windows) {
            if (tree.job) |job| _ = win.TerminateJobObject(job, 1);
            tree.child.kill(io);
            tree.closeJob();
            return null;
        }
        const id = tree.child.id.?;
        // By the clock: macOS sleeps for longer than it is asked to.
        const begun: Io.Timestamp = .now(io, .awake);
        while (!hasEnded(id) and begun.untilNow(io, .awake).nanoseconds < limit.nanoseconds) {
            io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        if (tree.reach == .tree and hasEnded(id)) io.sleep(settle, .awake) catch {};
        posix.kill(tree.target(), .KILL) catch {};
        return tree.child.wait(io) catch null;
    }

    /// On Windows, has what `Reach.tree` covers end with this process however that ends,
    /// `TerminateProcess` included, unless `wait` has returned. Nothing elsewhere: there
    /// only a handler for the signal can `stop` it.
    pub fn endWithParent(tree: *Tree) void {
        if (!is_windows) return;
        if (tree.job) |job| win.limit(job, win.breakaway_ok | win.kill_on_close);
    }

    fn closeJob(tree: *Tree) void {
        if (!is_windows) return;
        // What the child left behind runs on.
        if (tree.job) |job| win.limit(job, win.breakaway_ok);
        if (tree.job) |job| std.os.windows.CloseHandle(job);
        tree.job = null;
    }
};

/// `child.wait(io)` that leaves a child it was canceled waiting for in `child`, for `kill`:
/// std forgets the running process then (Zig 0.17.0, POSIX), so that `kill` does nothing.
pub fn waitFor(child: *Child, io: Io) Child.WaitError!Child.Term {
    const id = child.id;
    return child.wait(io) catch |err| {
        if (err == error.Canceled) child.id = id;
        return err;
    };
}

/// Whether the child `id` has ended, without reaping it.
fn hasEnded(id: posix.pid_t) bool {
    switch (native_os) {
        .linux => {
            const linux = std.os.linux;
            const flags = linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT;
            var info = std.mem.zeroes(linux.siginfo_t);
            const rc = linux.waitid(.PID, id, &info, flags, null);
            return linux.errno(rc) == .SUCCESS and isFilled(&info);
        },
        .macos => {
            const c = struct {
                extern "c" fn waitid(
                    id_type: c_int,
                    id: c_uint,
                    info: *std.c.siginfo_t,
                    options: c_int,
                ) c_int;
            };
            const by_pid = 1; // P_PID
            const flags = std.c.W.NOHANG | 0x4 | 0x20; // WEXITED | WNOWAIT, which std lacks
            var info: std.c.siginfo_t = undefined;
            @memset(std.mem.asBytes(&info), 0);
            return c.waitid(by_pid, @intCast(id), &info, flags) == 0 and isFilled(&info);
        },
        // shortcut: elsewhere what is stopped gets `settle`, not `grace`: `waitid`'s
        // constants differ on each BSD; add them if a BSD becomes a target of `check`.
        else => return true,
    }
}

/// Whether `waitid` found something to report: the first field, the signal, is SIGCHLD.
fn isFilled(info: anytype) bool {
    return @as(*const c_int, @ptrCast(info)).* != 0;
}

const win = struct {
    const windows = std.os.windows;
    const ntdll = windows.ntdll;

    const BasicLimits = extern struct {
        per_process_user_time: i64 = 0,
        per_job_user_time: i64 = 0,
        flags: windows.DWORD,
        minimum_working_set: usize = 0,
        maximum_working_set: usize = 0,
        active_processes: windows.DWORD = 0,
        affinity: usize = 0,
        priority_class: windows.DWORD = 0,
        scheduling_class: windows.DWORD = 0,
    };
    /// The basic limits alone do not take `kill_on_close`.
    const ExtendedLimits = extern struct {
        basic: BasicLimits,
        io_counters: [6]u64 = @splat(0),
        memory: [4]usize = @splat(0),
    };
    const extended_limits = 9; // JobObjectExtendedLimitInformation
    const breakaway_ok = 0x800; // JOB_OBJECT_LIMIT_BREAKAWAY_OK
    const kill_on_close = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE

    extern "kernel32" fn CreateJobObjectW(
        attributes: ?*anyopaque,
        name: ?windows.LPCWSTR,
    ) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(
        job: windows.HANDLE,
        class: c_int,
        info: *const anyopaque,
        len: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(
        job: windows.HANDLE,
        process: windows.HANDLE,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(
        job: windows.HANDLE,
        code: windows.UINT,
    ) callconv(.winapi) windows.BOOL;

    /// A new job holding `process`; null when Windows refuses, which leaves the child to
    /// be stopped alone. Closing it ends nothing.
    fn jobWith(process: windows.HANDLE) ?windows.HANDLE {
        const job = CreateJobObjectW(null, null) orelse return null;
        // Else a program that starts a daemon outside of its job could not any more.
        limit(job, breakaway_ok);
        if (AssignProcessToJobObject(job, process).toBool()) return job;
        windows.CloseHandle(job);
        return null;
    }

    fn limit(job: windows.HANDLE, flags: windows.DWORD) void {
        const info: ExtendedLimits = .{ .basic = .{ .flags = flags } };
        _ = SetInformationJobObject(job, extended_limits, &info, @sizeOf(ExtendedLimits));
    }
};

const testing = std.testing;

/// Starts `script` (`sh`), or on Windows `cmd.exe` with a `ping` that runs for a minute,
/// with its output on a pipe, and returns that pipe's other end apart from the child.
fn start(script: []const u8, reach: Reach) !struct { Tree, Io.File } {
    if (!std.process.can_spawn) return error.SkipZigTest;
    const argv: []const []const u8 = if (is_windows)
        &.{ "cmd.exe", "/d", "/c", "echo ready& ping -n 60 127.0.0.1" }
    else
        &.{ "/bin/sh", "-c", script };
    var tree: Tree = try .spawn(testing.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }, reach);
    const out = tree.child.stdout.?;
    tree.child.stdout = null;
    return .{ tree, out };
}

/// Reads `out` until `text` came; everything holding the pipe has ended at its end.
fn expectNext(out: Io.File, text: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var n: usize = 0;
    while (std.mem.indexOf(u8, buffer[0..n], text) == null) {
        n += try out.readStreaming(testing.io, &.{buffer[n..]});
    }
}

/// Fails unless every process holding the pipe ends within a few seconds.
fn expectEnd(out: Io.File) !void {
    const Drain = struct {
        fn run(file: Io.File) !void {
            var buffer: [256]u8 = undefined;
            while (true) _ = file.readStreaming(testing.io, &.{&buffer}) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
        }
    };
    const Race = union(enum) { ended: anyerror!void, late: Io.Cancelable!void };
    var slots: [2]Race = undefined;
    var race: Io.Select(Race) = .init(testing.io, &slots);
    defer race.cancelDiscard();
    try race.concurrent(.ended, Drain.run, .{out});
    try race.concurrent(.late, Io.sleep, .{ testing.io, .fromSeconds(5), .awake });
    switch (try race.await()) {
        .ended => |result| try result,
        .late => return error.StillRunning,
    }
}

fn elapsedSince(begun: Io.Timestamp) i64 {
    return begun.durationTo(.now(testing.io, .awake)).toMilliseconds();
}

test "stop ends what the child started in the background" {
    var tree, const out = try start("sleep 60 & echo ready; wait", .tree);
    defer out.close(testing.io);
    errdefer tree.stop(testing.io);
    try expectNext(out, "ready");
    // Far more than `grace`: under kcov, this process can stand still for seconds.
    const limit: Io.Duration = .fromSeconds(60);
    const begun: Io.Timestamp = .now(testing.io, .awake);
    tree.stopWithin(testing.io, limit);
    tree.stop(testing.io); // nothing left to do
    try expectEnd(out);
    try testing.expect(elapsedSince(begun) < limit.toMilliseconds());
}

test "stop reaches a descendant whose parent, the child, has already ended" {
    if (is_windows) return error.SkipZigTest;
    var tree, const out = try start("(trap '' TERM; echo ready; sleep 60) & exit 0", .tree);
    defer out.close(testing.io);
    try expectNext(out, "ready");
    for (0..1000) |_| {
        if (hasEnded(tree.child.id.?)) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    tree.stop(testing.io);
    try expectEnd(out);
}

test "a child that ignores SIGTERM is killed, alone or with its tree" {
    if (is_windows) return error.SkipZigTest;
    for ([_]Reach{ .child, .tree }) |reach| {
        // `exec`, so that alone it holds the pipe alone.
        var tree, const out = try start("trap '' TERM; echo ready; exec sleep 60", reach);
        defer out.close(testing.io);
        try expectNext(out, "ready");
        const begun: Io.Timestamp = .now(testing.io, .awake);
        tree.stop(testing.io);
        try expectEnd(out);
        try testing.expect(elapsedSince(begun) >= grace.toMilliseconds());
    }
}

test "hung up on, a tree ends, and says how" {
    if (is_windows) return error.SkipZigTest;
    // What is in the background ignores it, and is killed.
    const script = "(trap '' HUP; sleep 60) & trap 'exit 7' HUP; echo ready; while :; do sleep 0.01; done";
    var tree, const out = try start(script, .tree);
    defer out.close(testing.io);
    try expectNext(out, "ready");
    tree.hangUp();
    try testing.expectEqual(Child.Term{ .exited = 7 }, tree.endWithin(testing.io, grace));
    try expectEnd(out);
}

test "SIGTERM leaves the child time to clean up, a stopped one too" {
    if (is_windows) return error.SkipZigTest;
    for ([_][]const u8{
        "trap 'sleep 0.2; echo cleaned; exit' TERM; echo ready; while :; do sleep 0.01; done",
        "trap 'echo cleaned; exit' TERM; echo ready; kill -STOP $$; sleep 1",
    }) |script| {
        var tree, const out = try start(script, .tree);
        defer out.close(testing.io);
        try expectNext(out, "ready");
        try testing.io.sleep(.fromMilliseconds(50), .awake);
        tree.stop(testing.io);
        try expectNext(out, "cleaned");
    }
}

test "only a tree has a process group of its own" {
    if (is_windows) return error.SkipZigTest;
    if (native_os != .linux) return error.SkipZigTest;
    const own = std.os.linux.getpgid(0);
    for ([_]Reach{ .child, .tree }) |reach| {
        var tree, const out = try start("echo ready; exec sleep 60", reach);
        defer out.close(testing.io);
        defer tree.stop(testing.io);
        const group = std.os.linux.getpgid(tree.child.id.?);
        const expected = if (reach == .tree) @as(usize, @intCast(tree.child.id.?)) else own;
        try testing.expectEqual(expected, group);
    }
}

test "a wait that is canceled leaves the child to be stopped" {
    for ([_]Reach{ .child, .tree }) |reach| {
        // Alone, cmd.exe would leave its `ping` holding the pipe.
        if (is_windows and reach == .child) continue;
        var tree, const out = try start("echo ready; exec sleep 60", reach);
        defer out.close(testing.io);
        try expectNext(out, "ready");
        var waiting = try testing.io.concurrent(Tree.wait, .{ &tree, testing.io });
        try testing.io.sleep(.fromMilliseconds(20), .awake);
        const result = waiting.cancel(testing.io);
        tree.stop(testing.io);
        try testing.expectError(error.Canceled, result);
        try expectEnd(out);
    }
}

test "what the child started outlives a child that ends by itself" {
    if (is_windows) return error.SkipZigTest;
    var tree, const out = try start("(sleep 0.3; echo later) & exit 3", .tree);
    defer out.close(testing.io);
    try testing.expectEqual(Child.Term{ .exited = 3 }, try tree.wait(testing.io));
    tree.stop(testing.io); // reaped: signals no one
    try expectNext(out, "later");
}
