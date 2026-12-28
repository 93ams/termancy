//! `zig build e2e`'s check of `termancy tui dev`: on a pseudo-terminal, with a project whose
//! sources it edits.
//!
//! Arguments: `<dir> <termancy> <zig> <this repository> <app.zig>`; the project goes in `<dir>`.

const std = @import("std");
const builtin = @import("builtin");
const term = @import("term");
const Io = std.Io;

const build_zig =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const termancy = b.dependency("termancy", .{ .target = target, .optimize = optimize });
    \\    const exe = b.addExecutable(.{ .name = "app", .root_module = b.createModule(.{
    \\        .root_source_file = b.path("src/main.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\    }) });
    \\    exe.root_module.addImport("tui", termancy.module("tui"));
    \\    b.installArtifact(exe);
    \\}
    \\
;

const Check = struct {
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    termancy: []const u8,
    environ: std.process.Environ.Map,

    /// The program's life: changed, broken, mended, resized, crashed, and ended.
    fn program(check: *const Check, app: []const u8) !void {
        const source = "src/main.zig";
        const state = try std.fs.path.join(check.arena, &.{ check.path, "count.zon" });
        var dev = try check.start(&.{ "tui", "dev", "--", "--", state });
        defer dev.deinit();
        try dev.expect(&.{ "version one", "count 0", "80x24" });
        try dev.pty.write("+++");
        try dev.expect(&.{"count 3"});

        const two = try check.edit(app, "version one", "version two");
        try check.write(source, two);
        try dev.expect(&.{ "version two", "count 3", "80x24" });
        try expect(dev.screen.on_alt and dev.screen.mouse != .off);

        // Errors show under the program, which goes on.
        try check.write(source, try check.edit(two, "= \"version two\"", "= no_such_name"));
        try dev.expect(&.{ "version two", "count 3", "build failed", "no_such_name" });
        try dev.expectNot("80x24");
        try dev.pty.write("+");
        try dev.expect(&.{ "count 4", "build failed" });
        // Undone, it is the same program: no reason to start it again.
        try check.write(source, two);
        try dev.expectNot("build failed");
        try dev.expect(&.{ "version two", "count 4", "80x24" });
        // A build.zig that does not compile ends `zig build --watch`.
        try check.write("build.zig", "nonsense");
        try dev.expect(&.{ "count 4", "zig build ended" });
        try check.write("build.zig", build_zig);
        try dev.expect(&.{ "version two", "count 4", "80x24" });

        try dev.resize(.{ .width = 60, .height = 20 });
        try dev.expect(&.{"60x20"});
        try dev.pty.write("x");
        try dev.expect(&.{"ended with status 3"});
        try expect(dev.screen.mouse == .off and !dev.screen.on_alt);
        try dev.pty.write("\r");
        try dev.expect(&.{ "version two", "count 4", "60x20" });
        try dev.pty.write("x");
        try dev.expect(&.{"ended with status 3"});
        try check.write(source, try check.edit(app, "version one", "version three"));
        try dev.expect(&.{ "version three", "count 4" });

        try dev.pty.write("q");
        try dev.expectEnd(0);
    }

    /// Nothing is left however it is ended.
    fn endings(check: *const Check) !void {
        const state = try std.fs.path.join(check.arena, &.{ check.path, "count.zon" });
        for ([_]struct { ?std.posix.SIG, u8 }{
            .{ null, 130 }, .{ .TERM, 143 }, .{ .KILL, 137 },
        }) |case| {
            var dev = try check.start(&.{ "tui", "dev", "--", "--", state });
            defer dev.deinit();
            try dev.expect(&.{"version three"});
            const signal, const status = case;
            if (signal) |s| {
                try std.posix.kill(dev.pty.process.pid, s);
            } else try dev.pty.write("\x1c");
            if (signal == .KILL) {
                _ = try dev.pty.wait();
                try check.expectNoProcesses();
                check.dir.deleteTree(check.io, ".zig-cache/tmp") catch {};
                // zig 0.17 fails with FileNotFound where it is missing but the rest is there.
                try check.dir.createDirPath(check.io, ".zig-cache/tmp");
            } else try dev.expectEnd(status);
        }
    }

    /// A program that reads nothing holds up neither the terminal nor the end.
    fn stuck(check: *const Check) !void {
        const state = try std.fs.path.join(check.arena, &.{ check.path, "count.zon" });
        var dev = try check.start(&.{ "tui", "dev", "--", "--", state });
        defer dev.deinit();
        try dev.expect(&.{"version three"});
        try dev.pty.write("s");
        for (0..20) |_| {
            try dev.pty.write(&@as([1000]u8, @splat('+')));
            try check.io.sleep(.fromMilliseconds(20), .awake);
        }
        try check.io.sleep(.fromMilliseconds(200), .awake);
        try dev.pty.write("\x1c");
        try dev.expectEnd(130);
        try check.expectNoProcesses();
    }

    /// A component by itself, and its source being edited.
    fn component(check: *const Check) !void {
        for ([_][]const []const u8{ &.{ "tui", "init" }, &.{ "tui", "add", "filter" } }) |args| {
            const ended = try std.process.run(check.arena, check.io, .{
                .argv = try std.mem.concat(check.arena, []const u8, &.{ &.{check.termancy}, args }),
                .environ_map = &check.environ,
                .cwd = .{ .path = check.path },
            });
            if (ended.term == .exited and ended.term.exited == 0) continue;
            std.debug.print("{s}\n", .{ended.stderr});
            return error.Unexpected;
        }
        var dev = try check.start(&.{ "tui", "dev", "filter" });
        defer dev.deinit();
        try dev.expect(&.{ "> apple", "  banana", "12/12" });
        try dev.pty.write("ang");
        try dev.expect(&.{ "> mango", "1/12" });
        // What it keeps with `saveState` goes to the next build of it.
        const filter = "src/ui/filter.zig";
        const text = try check.dir.readFileAlloc(check.io, filter, check.arena, .unlimited);
        try check.write(filter, try check.edit(text, "\"{d}/{d}\"", "\"{d} of {d}\""));
        try dev.expect(&.{ "> mango", "1 of 12" });
        // Chosen: the component ends, the preview does not.
        try dev.pty.write("\r");
        try dev.expect(&.{"ended with status 0"});
        try dev.pty.write("\r");
        try dev.expect(&.{ "> mango", "1 of 12" });
        try dev.pty.write("\x1c");
        try dev.expectEnd(130);
    }

    fn start(check: *const Check, args: []const []const u8) !*Dev {
        const size: term.Size = .{ .width = 80, .height = 24 };
        const dev = try check.arena.create(Dev);
        dev.* = .{
            .check = check,
            .screen = try .init(check.arena, size),
            .pty = try .spawn(check.arena, check.io, .{
                .argv = try std.mem.concat(check.arena, []const u8, &.{ &.{check.termancy}, args }),
                .environ = &check.environ,
                .cwd = check.path,
                .size = size,
            }),
            .reader = undefined,
        };
        dev.reader = try check.io.concurrent(Dev.read, .{dev});
        return dev;
    }

    /// As editors save: a new file in the old one's place.
    fn write(check: *const Check, name: []const u8, text: []const u8) !void {
        try check.dir.writeFile(check.io, .{ .sub_path = "saved", .data = text });
        try check.dir.rename("saved", check.dir, name, check.io);
    }

    fn edit(check: *const Check, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
        try expect(std.mem.indexOf(u8, text, from) != null);
        return std.mem.replaceOwned(u8, check.arena, text, from, to);
    }

    /// No process has the project's path among its arguments.
    fn expectNoProcesses(check: *const Check) !void {
        if (builtin.os.tag != .linux) return;
        var left: []const u8 = "";
        for (0..100) |_| {
            left = try check.findProcess() orelse return;
            try check.io.sleep(.fromMilliseconds(50), .awake);
        }
        std.debug.print("still running: {s}\n", .{left});
        return error.Unexpected;
    }

    fn findProcess(check: *const Check) !?[]const u8 {
        var proc = try Io.Dir.cwd().openDir(check.io, "/proc", .{ .iterate = true });
        defer proc.close(check.io);
        const own = std.os.linux.getpid();
        var it = proc.iterate();
        while (try it.next(check.io)) |entry| {
            const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
            if (pid == own) continue;
            var buffer: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&buffer, "{d}/cmdline", .{pid});
            const line = proc.readFileAlloc(check.io, path, check.arena, .unlimited) catch continue;
            // The checker of another build has the path too, but not what is under it.
            const under = try std.fmt.allocPrint(check.arena, "{s}/", .{check.path});
            if (std.mem.indexOf(u8, line, under) != null) return line;
        }
        return null;
    }
};

/// `termancy tui dev` and the terminal it runs on.
const Dev = struct {
    check: *const Check,
    pty: term.Pty,
    screen: term.vt.Screen,
    mutex: Io.Mutex = .init,
    reader: Io.Future(void),

    fn deinit(dev: *Dev) void {
        dev.reader.cancel(dev.check.io);
        dev.pty.deinit();
    }

    fn read(dev: *Dev) void {
        var buffer: [4096]u8 = undefined;
        while (true) {
            const n = dev.pty.read(&buffer) catch return;
            if (n == 0) return;
            dev.mutex.lockUncancelable(dev.check.io);
            dev.screen.write(buffer[0..n]);
            const answers: []const u8 = dev.screen.takeResponses() catch "";
            dev.mutex.unlock(dev.check.io);
            if (answers.len > 0) dev.pty.write(answers) catch {};
        }
    }

    fn resize(dev: *Dev, size: term.Size) !void {
        dev.mutex.lockUncancelable(dev.check.io);
        defer dev.mutex.unlock(dev.check.io);
        try dev.screen.resize(size);
        try dev.pty.resize(size);
    }

    /// Waits until the screen shows all of `texts` at once.
    fn expect(dev: *Dev, texts: []const []const u8) !void {
        return dev.wait(texts, true);
    }

    fn expectNot(dev: *Dev, text: []const u8) !void {
        return dev.wait(&.{text}, false);
    }

    fn wait(dev: *Dev, texts: []const []const u8, shown: bool) !void {
        const io = dev.check.io;
        const until = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(180));
        while (true) {
            var all = true;
            dev.mutex.lockUncancelable(io);
            for (texts) |text| all = all and dev.screen.contains(text) == shown;
            const text = try dev.screen.text(dev.check.arena);
            dev.mutex.unlock(io);
            if (all) return;
            if (Io.Timestamp.now(io, .awake).nanoseconds > until.nanoseconds) {
                std.debug.print("expected ({}): {f}\ngot:\n{s}\n", .{
                    shown, std.json.fmt(texts, .{}), text,
                });
                return error.Unexpected;
            }
            try io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    /// It ends with `status`, the terminal as it was, no file of the build, and no process.
    fn expectEnd(dev: *Dev, status: u8) !void {
        const got = (try dev.pty.wait()).status();
        dev.reader.await(dev.check.io);
        const s = &dev.screen;
        if (got != status) {
            std.debug.print("status {d}, not {d}:\n{s}\n", .{
                got, status, try s.text(dev.check.arena),
            });
            return error.Unexpected;
        }
        try expectTrue(!s.on_alt and s.mouse == .off and s.cursor_visible);
        try expectTrue(!s.bracketed_paste and !s.focus_events and s.keyboard_depth == 0);
        try expectTrue(!s.synchronized and s.bottom == s.size.height - 1);
        try dev.check.expectNoProcesses();
        var tmp = try dev.check.dir.openDir(dev.check.io, ".zig-cache/tmp", .{ .iterate = true });
        defer tmp.close(dev.check.io);
        var it = tmp.iterate();
        while (try it.next(dev.check.io)) |entry| {
            try expectTrue(!std.mem.startsWith(u8, entry.name, "termancy")); // others are zig's
        }
    }
};

const expectTrue = expect;

fn expect(ok: bool) !void {
    if (!ok) return error.Unexpected;
}

pub fn main(init: std.process.Init) !void {
    if (!term.Pty.supported or builtin.os.tag == .windows) return;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = Io.Dir.cwd();
    const parent = try cwd.realPathFileAlloc(io, args[1], arena);
    const path = try std.fs.path.join(arena, &.{ parent, "project" });
    cwd.deleteTree(io, path) catch {};
    var dir = try cwd.createDirPathOpen(io, path, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "src");

    var environ = try init.environ_map.clone(arena);
    const zig_dir = std.fs.path.dirname(try cwd.realPathFileAlloc(io, args[3], arena)).?;
    try environ.put("PATH", try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{zig_dir}));
    try environ.put("TERM", "xterm-256color");
    const check: Check = .{
        .arena = arena,
        .io = io,
        .dir = dir,
        .path = path,
        .termancy = try cwd.realPathFileAlloc(io, args[2], arena),
        .environ = environ,
    };
    const repository = try cwd.realPathFileAlloc(io, args[4], arena);
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = build_zig });
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.fmt.allocPrint(arena,
        \\.{{
        \\    .name = .app,
        \\    .version = "0.0.1",
        \\    .fingerprint = 0xc96e70cfa6af1a7f,
        \\    .paths = .{{""}},
        \\    .dependencies = .{{ .termancy = .{{ .path = "{s}" }} }},
        \\}}
        \\
    , .{try std.fs.path.relativeAlloc(arena, path, &environ, path, repository)}) });
    const app = try cwd.readFileAlloc(io, args[5], arena, .unlimited);
    try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = app });

    try check.program(app);
    try check.endings();
    try check.stuck();
    try check.component();
}
