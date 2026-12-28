//! `zig build e2e`'s check of what needs a real process: runs `test/run/app.zig` over pipes.
//!
//! Arguments: `<dir> <run-app>`; `<dir>` is for the files the commands write.

const std = @import("std");
const Io = std.Io;

const native_os = @import("builtin").os.tag;

const Check = struct {
    arena: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    exe: []const u8,
    environ: std.process.Environ.Map,

    fn start(check: *const Check, args: []const []const u8) !Run {
        const child = try std.process.spawn(check.io, .{
            .argv = try std.mem.concat(check.arena, []const u8, &.{ &.{check.exe}, args }),
            .environ_map = &check.environ,
            .stdin = .ignore,
            .stdout = .pipe,
        });
        const run: Run = .{
            .check = check,
            .child = child,
            .buffer = try check.arena.create(Io.File.MultiReader.Buffer(1)),
            .reader = try check.arena.create(Io.File.MultiReader),
        };
        run.reader.init(check.arena, check.io, run.buffer.toStreams(), &.{child.stdout.?});
        return run;
    }

    /// A reader that goes away, as in `run-app stream | head -1`.
    fn streams(check: *const Check) !void {
        const cases = [_][2][]const u8{
            .{ "jsonl", "{\"id\":0,\"name\":\"row\"}\n" },
            .{ "csv", "id,name\r\n0,row\r\n" },
            .{ "yaml", "- id: 0\n  name: row\n" },
            .{ "json", "[\n  {\n    \"id\": 0,\n    \"name\": \"row\"\n  }" },
            .{ "text", "ID  NAME\n0   row\n" },
        };
        for (cases) |case| {
            var run = try check.start(&.{ "stream", "-o", case[0] });
            const begun: Io.Timestamp = .now(check.io, .awake);
            try run.expectStart(case[1]);
            try expect(try run.end() == 141);
            // Long before the command's own end.
            try expect(begun.untilNow(check.io, .awake).toMilliseconds() < 15_000);
        }
    }

    /// A flow goes on after the process that ran it was killed, and after Ctrl-C.
    fn resumes(check: *const Check) !void {
        var killed = try check.start(&.{"install"});
        try killed.expectStart("copied 1\nregistered\nstarting wait\n");
        killed.reader.deinit();
        killed.child.kill(check.io);
        // What the killed run did is undone when the resumed one fails, and done again then.
        try check.expectOutput(
            &.{ "install", "--resume", "--how", "fail" },
            1,
            "starting fail\nremoved 1\n",
        );
        try check.expectOutput(
            &.{ "install", "--resume", "--how", "work" },
            0,
            "copied 2\nregistered\nstarting work\n",
        );
        try check.expectOutput(&.{ "install", "--resume" }, 1, "");
        if (native_os == .windows) return;

        var stopped = try check.start(&.{"install"});
        try stopped.expectStart("copied 1\nregistered\nstarting wait\n");
        try std.posix.kill(stopped.child.id.?, .INT);
        try stopped.expectStart("copied 1\nregistered\nstarting wait\nremoved 1\n");
        try expect(try stopped.end() == 130);
        try check.expectOutput(
            &.{ "install", "--resume", "--how", "work" },
            0,
            "copied 2\nregistered\nstarting work\n",
        );
    }

    /// A command that is run again when its files change.
    fn watches(check: *const Check) !void {
        const io = check.io;
        const path = try std.fs.path.join(check.arena, &.{ check.dir, "watched" });
        Io.Dir.cwd().deleteTree(io, path) catch {};
        const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{});
        const a = "a";
        try dir.writeFile(io, .{ .sub_path = a, .data = "1" });
        {
            // Each run takes a minute, unless it is stopped for the next.
            var run = try check.start(&.{ "build", "--watch", "--slow", path });
            try run.expectStart("built 1\n");
            try dir.writeFile(io, .{ .sub_path = a, .data = "2" });
            try run.expectStart("built 1\nbuilt 2\n");
            // The same again is no change; a new file is.
            try dir.writeFile(io, .{ .sub_path = a, .data = "2" });
            try io.sleep(.fromMilliseconds(500), .awake);
            try dir.writeFile(io, .{ .sub_path = "b", .data = "" });
            try run.expectStart("built 1\nbuilt 2\nbuilt 2\n");
            try run.stop("built 1\nbuilt 2\nbuilt 2\n");
        }
        for ([_][]const u8{ "--write", "--fail" }) |how| {
            // What a run writes itself causes one more, which writes it as it was.
            const writes = how[2] == 'w';
            try dir.writeFile(io, .{ .sub_path = a, .data = "3" });
            var run = try check.start(&.{ "build", "--watch", how, path });
            const first = if (writes) "built 3\nbuilt 3\n" else "built 3\n";
            try run.expectStart(first);
            try io.sleep(.fromMilliseconds(500), .awake);
            try dir.writeFile(io, .{ .sub_path = a, .data = "4" });
            const all = try std.mem.concat(check.arena, u8, &.{
                first, if (writes) "built 4\nbuilt 4\n" else "built 4\n",
            });
            try run.expectStart(all);
            try io.sleep(.fromMilliseconds(500), .awake);
            try run.stop(all);
        }
    }

    fn expectOutput(
        check: *const Check,
        args: []const []const u8,
        status: u8,
        out: []const u8,
    ) !void {
        const ended = try std.process.run(check.arena, check.io, .{
            .argv = try std.mem.concat(check.arena, []const u8, &.{ &.{check.exe}, args }),
            .environ_map = &check.environ,
        });
        if (ended.term == .exited and ended.term.exited == status and
            std.mem.eql(u8, ended.stdout, out)) return;
        std.debug.print("{any}\nexpected {d}:\n{s}\ngot:\n{s}\n{s}\n", .{
            ended.term, status, out, ended.stdout, ended.stderr,
        });
        return error.Unexpected;
    }
};

const Run = struct {
    check: *const Check,
    child: std.process.Child,
    buffer: *Io.File.MultiReader.Buffer(1),
    reader: *Io.File.MultiReader,

    /// Ends the process, which must end what it runs, having written `text`.
    fn stop(run: *Run, text: []const u8) !void {
        const io = run.check.io;
        if (native_os == .windows) {
            // Its descendants are ended with it.
            run.child.stdout = null;
            run.child.kill(io);
        } else try std.posix.kill(run.child.id.?, .TERM);
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
        const deadline = timeout.toDeadline(io);
        // Open for as long as anything that inherited it lives.
        while (run.reader.fill(4096, deadline)) {} else |err| switch (err) {
            error.EndOfStream => {},
            else => return err,
        }
        try expect(std.mem.eql(u8, text, run.reader.reader(0).buffered()));
        if (native_os != .windows) try expect(try run.end() == 128 + 15);
    }

    /// Stops reading, and waits for the exit status.
    fn end(run: *Run) !u8 {
        run.reader.deinit();
        run.child.stdout.?.close(run.check.io);
        run.child.stdout = null;
        const term = try run.child.wait(run.check.io);
        return if (term == .exited) term.exited else error.Unexpected;
    }

    /// Waits for standard output to begin with `text`.
    fn expectStart(run: *Run, text: []const u8) !void {
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
        const deadline = timeout.toDeadline(run.check.io);
        const out = run.reader.reader(0);
        while (out.buffered().len < text.len) try run.reader.fill(4096, deadline);
        const got = out.buffered()[0..text.len];
        if (std.mem.eql(u8, text, got)) return;
        std.debug.print("expected:\n{s}\ngot:\n{s}\n", .{ text, got });
        return error.Unexpected;
    }
};

fn expect(ok: bool) !void {
    if (!ok) return error.Unexpected;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var check: Check = .{
        .arena = arena,
        .io = init.io,
        // As a relative one is no home.
        .dir = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[1], arena),
        .exe = args[2],
        .environ = .init(arena),
    };
    for ([_][]const u8{ "HOME", "XDG_STATE_HOME", "LOCALAPPDATA", "TEMP" }) |name| {
        try check.environ.put(name, check.dir);
    }
    try check.streams();
    try check.resumes();
    try check.watches();
}
