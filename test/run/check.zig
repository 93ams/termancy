//! `zig build e2e`'s check of what needs a real process: runs `test/run/app.zig` over pipes.
//!
//! Arguments: `<dir> <run-app>`; `<dir>` is for the files the commands write.

const std = @import("std");
const Io = std.Io;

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
            run.reader.deinit();
            run.child.stdout.?.close(check.io);
            run.child.stdout = null;
            const term = try run.child.wait(check.io);
            try expect(term == .exited and term.exited == 141);
            // Long before the command's own end.
            try expect(begun.untilNow(check.io, .awake).toMilliseconds() < 15_000);
        }
    }
};

const Run = struct {
    check: *const Check,
    child: std.process.Child,
    buffer: *Io.File.MultiReader.Buffer(1),
    reader: *Io.File.MultiReader,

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
        .dir = args[1],
        .exe = args[2],
        .environ = .init(arena),
    };
    for ([_][]const u8{ "HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR", "LOCALAPPDATA", "TEMP" }) |name| {
        try check.environ.put(name, check.dir);
    }
    try check.streams();
}
