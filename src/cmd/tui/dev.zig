//! `termancy tui dev`: the program being edited, on this terminal, built and started again
//! each time a source file is saved.
//!
//! `zig build --watch` finds the changes and builds; the program runs on a pseudo-terminal
//! whose bytes go through as they are (`Relay`), so that it can be replaced under the same
//! terminal, and errors can show beside it. A program is asked to stop as by a terminal that
//! closes: one written with `tui` then returns from `tui.run`, and can save its state for the
//! next one to load (`tui.state`).

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const sys = @import("sys");
const term = @import("term");
const manifest = @import("project/manifest.zig");
const catalog = @import("project/catalog.zig");
const Workspace = @import("project/workspace.zig");
const Relay = @import("Relay.zig");
const demos = @import("../ui/demos.zig");
const noTerminal = @import("../ui/term.zig").noTerminal;
const group = @import("init.zig").group;
const Io = std.Io;
const Pty = term.Pty;

const is_windows = builtin.os.tag == .windows;

const DevFlags = struct {
    exe: ?[]const u8 = null,
    project: []const u8 = ".",
};
const dev_flags = cli.flags(DevFlags, field.Set(.{field.Spec(DevFlags){ .fields = .{
    .exe = .{ .help = "The program to run, when the project installs several" },
    .project = .{ .help = "The project directory" },
} }}), .{ .fields = .{
    .exe = .{ .value_name = "name" },
    .project = .{ .short = 'C', .value_name = "path" },
} });

pub const command = cli.command(.{
    .name = "dev",
    .summary = "Run a program, rebuilt and restarted as you edit it",
    .description =
    \\Build the project with zig build --watch and run the program it installs, on this
    \\terminal. Saving a source file builds it again and puts the new program in the old one's
    \\place. When the build fails, its errors show under the program, which goes on running.
    \\
    \\A program keeps its state across restarts by saving it after tui.run returns, whether or
    \\not it was interrupted, and loading it when it starts (tui.state). It has a second to.
    \\
    \\With a component termancy tui add copied into the project, run that by itself, on the
    \\sample data of termancy ui demo.
    \\
    \\Every key goes to the program, but for ctrl+\, which ends both. So does the program
    \\ending by itself with status 0.
    \\
    \\Words after -- go to zig build, and those after a second -- to the program.
    ,
    .group = group,
    .flags = dev_flags,
    .args = .{
        .max = 1,
        .passthrough = true,
        .usage = "[component] [-- zig build args [-- program args]]",
        .complete = completeComponents,
    },
    .examples =
    \\termancy tui dev
    \\termancy tui dev select
    \\termancy tui dev --exe shop -- -Dfast -- --port 8080
    ,
    .run = run,
});

fn completeComponents(ctx: *cli.Context, _: []const u8) ![]const cli.Candidate {
    const components = try Workspace.components(ctx);
    const out = try ctx.arena.alloc(cli.Candidate, components.len);
    for (out, components) |*candidate, c| candidate.* = .{ .value = c.name };
    return out;
}

fn run(ctx: *cli.Context, flags: DevFlags) !void {
    var ws: Workspace = try .open(ctx, flags.project, true);
    defer ws.close(ctx.io);
    const root = ws.dir.realPathFileAlloc(ctx.io, ".", ctx.arena) catch |err|
        return ctx.fail("{s}: cannot resolve: {s}", .{ ws.path, @errorName(err) });

    const parent = try std.fs.path.join(ctx.arena, &.{ root, ".zig-cache", "tmp" });
    const temp = sys.files.TempDir.make(ctx.arena, ctx.io, parent, "termancy-dev-") catch |err|
        return ctx.fail("{s}: {t}", .{ parent, err });
    defer temp.remove(ctx.io) catch {};
    const work = temp.path;
    var dev: Dev = .{ .ctx = ctx, .io = ctx.io, .root = root, .work = work, .exe = flags.exe };
    const split = for (ctx.passthrough, 0..) |word, i| {
        if (std.mem.eql(u8, word, "--")) break i;
    } else ctx.passthrough.len;
    dev.build_file = try std.fs.path.join(ctx.arena, &.{ root, "build.zig" });
    dev.program_args = ctx.passthrough[@min(split + 1, ctx.passthrough.len)..];
    if (ctx.args.len > 0) {
        dev.build_file = try writePreview(ctx, &ws, root, ctx.args[0]);
        dev.preview = true;
        dev.program_args = &.{try std.fs.path.join(ctx.arena, &.{ work, "state.zon" })};
    }
    dev.build_argv = try std.mem.concat(ctx.arena, []const u8, &.{ &.{
        "zig",                                                     "build",        "--watch",
        "--build-file",                                            dev.build_file, "--cache-dir",
        try std.fs.path.join(ctx.arena, &.{ root, ".zig-cache" }), "-p",           work,
        "--error-style",                                           "minimal",      "--summary",
        "line",                                                    "--color",      "on",
    }, ctx.passthrough[0..split] });
    const status = try dev.runOnTerminal();
    if (status != 0) return ctx.exit(status);
}

/// Writes the project that shows `name` by itself, under `.zig-cache`; returns its build.zig.
fn writePreview(
    ctx: *cli.Context,
    ws: *Workspace,
    root: []const u8,
    name: []const u8,
) ![]const u8 {
    const component = for (try Workspace.components(ctx)) |c| {
        if (std.mem.eql(u8, c.name, name)) break c;
    } else return ctx.usageError(
        "unknown component \"{s}\" (termancy tui list lists them)",
        .{name},
    );
    const has_demo = inline for (comptime std.meta.declarations(demos)) |decl| {
        if (std.mem.eql(u8, decl, name)) break true;
    } else false;
    if (!has_demo) return ctx.fail("{s} runs only inside an app: it has no preview", .{name});
    const m = try ws.loadManifest(ctx) orelse return ctx.fail(
        "{s}{s}: not found (run termancy tui init first)",
        .{ ws.prefix, manifest.file_name },
    );
    const source = try std.fs.path.join(ctx.arena, &.{ root, m.dir, component.files[0] });
    Io.Dir.cwd().access(ctx.io, source, .{}) catch return ctx.fail(
        "{s} is not in the project (termancy tui add {s} copies it in)",
        .{ name, name },
    );

    const up = "../../..";
    const dir = try std.fs.path.join(ctx.arena, &.{ root, ".zig-cache", "termancy-preview", name });
    var zon: Io.Writer.Allocating = .init(ctx.arena);
    try zon.writer.print(
        \\.{{
        \\    .name = .preview,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0xb9852f30e13ff8e1,
        \\    .paths = .{{""}},
        \\    .dependencies = .{{ .termancy = .{{ {s} }} }},
        \\}}
        \\
    , .{try dependency(ctx, ws, up)});
    var preview: Io.Writer.Allocating = .init(ctx.arena);
    try std.zon.stringify.serialize(.{ .name = name, .source = source }, .{}, &preview.writer);
    var out = Io.Dir.cwd().createDirPathOpen(ctx.io, dir, .{}) catch |err|
        return ctx.fail("{s}: cannot create: {s}", .{ dir, @errorName(err) });
    defer out.close(ctx.io);
    for ([_][2][]const u8{
        .{ "build.zig", @embedFile("preview/build.zig") },
        .{ "main.zig", @embedFile("preview/main.zig") },
        .{ "demos.zig", @embedFile("../ui/demos.zig") },
        .{ "build.zig.zon", zon.written() },
        .{ "preview.zon", preview.written() },
    }) |file| out.writeFile(ctx.io, .{ .sub_path = file[0], .data = file[1] }) catch |err|
        return ctx.fail("{s}/{s}: cannot write: {s}", .{ dir, file[0], @errorName(err) });
    return std.fs.path.join(ctx.arena, &.{ dir, "build.zig" });
}

/// The fields of the project's own dependency on termancy, for a project `up` from it.
fn dependency(ctx: *cli.Context, ws: *Workspace, up: []const u8) ![]const u8 {
    const text = (try ws.read(ctx, "build.zig.zon")).?; // `Workspace.open` has checked
    const zon = cfg.Format.zon.parse(ctx.arena, text, null) catch |err|
        return ctx.fail("{s}build.zig.zon: invalid: {s}", .{ ws.prefix, @errorName(err) });
    const missing = "{s}build.zig.zon: no dependency named termancy (termancy tui init " ++
        "--dependency <url> adds it)";
    var value = zon;
    for ([_][]const u8{ "dependencies", "termancy" }) |key| {
        if (value != .table) return ctx.fail(missing, .{ws.prefix});
        value = value.table.get(key) orelse return ctx.fail(missing, .{ws.prefix});
    }
    if (value != .table) return ctx.fail(missing, .{ws.prefix});
    var path: ?[]const u8 = null;
    if (value.table.get("path")) |p| {
        if (p == .string) path = p.string;
    }
    if (value.table.get("hash")) |hash| if (hash == .string) {
        // Where `zig build` unpacks it: nothing to fetch again.
        const unpacked = try std.fs.path.join(ctx.arena, &.{ "zig-pkg", hash.string });
        if (ws.dir.access(ctx.io, unpacked, .{})) |_| {
            path = try std.fmt.allocPrint(ctx.arena, "zig-pkg/{s}", .{hash.string});
        } else |_| if (value.table.get("url")) |url| if (url == .string) {
            return std.fmt.allocPrint(ctx.arena, ".url = \"{f}\", .hash = \"{f}\"", .{
                std.zig.fmtString(url.string), std.zig.fmtString(hash.string),
            });
        };
    };
    return std.fmt.allocPrint(ctx.arena, ".path = \"{f}\"", .{std.zig.fmtString(
        try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{
            up, path orelse return ctx.fail(missing, .{ws.prefix}),
        }),
    )});
}

/// What the tasks that wait on something send the one that acts.
const Event = union(enum) {
    input: Bytes,
    /// The terminal is gone.
    closed,
    /// A `Source` had bytes, or has ended.
    read: struct { id: u32, bytes: Bytes },
    ended: u32,
    tick,

    const Bytes = struct {
        data: [2048]u8 = undefined,
        len: usize,

        fn slice(b: *const Bytes) []const u8 {
            return b.data[0..b.len];
        }
    };
};

const Queue = Io.Queue(Event);

/// A process, and the task that reads what it writes.
const Source = struct {
    id: u32,
    task: Io.Future(void),

    fn start(dev: *Dev, file: Io.File) !Source {
        dev.last_id += 1;
        return .{
            .id = dev.last_id,
            .task = try dev.io.concurrent(pump, .{ dev.io, dev.queue, file, dev.last_id }),
        };
    }

    fn pump(io: Io, queue: *Queue, file: Io.File, id: u32) void {
        var bytes: Event.Bytes = .{ .len = 0 };
        while (true) {
            var data = [1][]u8{&bytes.data};
            bytes.len = file.readStreaming(io, &data) catch |err| switch (err) {
                error.Canceled => return,
                else => 0, // a pseudo-terminal's end
            };
            if (bytes.len == 0) break;
            queue.putOne(io, .{ .read = .{ .id = id, .bytes = bytes } }) catch return;
        }
        queue.putOne(io, .{ .ended = id }) catch {};
    }
};

const Program = struct {
    pty: *Pty,
    /// What is typed goes through it: a program that has stopped reading holds up nothing.
    typist: *Pty.Typist,
    source: Source,
    /// When a program that was asked to stop is ended.
    deadline: ?Io.Timestamp = null,

    fn deinit(p: *Program, io: Io) void {
        p.source.task.cancel(io);
        const gpa = p.typist.gpa;
        p.typist.stop();
        gpa.destroy(p.typist);
        p.pty.deinit();
        gpa.destroy(p.pty);
    }
};

const Builder = struct {
    /// On POSIX its own terminal, though it uses it for nothing: the system then ends it with
    /// this process, however that ends. Windows has jobs for that.
    process: if (is_windows) sys.process.Tree else Pty,
    source: Source,

    fn start(dev: *Dev) !Builder {
        const environ = dev.ctx.environ;
        if (is_windows) {
            var tree: sys.process.Tree = try .spawn(dev.io, .{
                .argv = dev.build_argv,
                .cwd = .{ .path = dev.root },
                .environ_map = environ,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .pipe,
            }, .tree);
            tree.endWithParent();
            errdefer tree.stop(dev.io);
            return .{ .process = tree, .source = try .start(dev, tree.child.stderr.?) };
        }
        const nothing = try Io.Dir.cwd().openFile(dev.io, "/dev/null", .{ .mode = .read_write });
        defer nothing.close(dev.io);
        var pty: Pty = try .spawn(dev.ctx.gpa, dev.io, .{
            .argv = dev.build_argv,
            .environ = environ,
            .cwd = dev.root,
            .stdin = nothing,
            .stdout = nothing,
            .pipe_stderr = true,
        });
        errdefer pty.deinit();
        return .{ .process = pty, .source = try .start(dev, pty.errors.?) };
    }

    fn deinit(b: *Builder, io: Io) void {
        b.source.task.cancel(io);
        if (is_windows) b.process.stop(io) else b.process.deinit();
    }
};

/// How long a program that was asked to stop has, before it is ended with what it started.
const grace: Io.Duration = .fromSeconds(1);

const Dev = struct {
    ctx: *cli.Context,
    io: Io,
    /// The project's directory, where the program runs.
    root: []const u8,
    /// Where the build installs to; removed at the end.
    work: []const u8,
    exe: ?[]const u8,
    build_file: []const u8 = "",
    build_argv: []const []const u8 = &.{},
    program_args: []const []const u8 = &.{},
    /// A component by itself, whose ending is no reason to end.
    preview: bool = false,

    queue: *Queue = undefined,
    relay: Relay = undefined,
    last_id: u32 = 0,
    builder: ?Builder = null,
    /// When build.zig and build.zig.zon changed last: `zig build --watch` does not look.
    build_files: [2]?Io.Timestamp = @splat(null),
    /// What the build has written since its last summary.
    log: std.ArrayList(u8) = .empty,
    program: ?Program = null,
    /// The program that was built last, and what tells it from another build of it.
    built: ?Built = null,

    const Built = struct { name: []const u8, size: u64, mtime: Io.Timestamp };

    fn runOnTerminal(dev: *Dev) !u8 {
        const io = dev.io;
        const gpa = dev.ctx.gpa;
        var buffer: [1 << 14]u8 = undefined;
        var terminal = term.Terminal.open(io, &buffer) catch |err| switch (err) {
            error.NotATerminal => return noTerminal(dev.ctx),
            error.Canceled => return error.Canceled,
        };
        defer terminal.close();
        var events: [64]Event = undefined;
        var queue: Queue = .init(&events);
        dev.queue = &queue;
        defer dev.log.deinit(gpa);
        _ = dev.buildFilesChanged();
        dev.builder = Builder.start(dev) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return dev.ctx.fail("cannot run zig build: {s}", .{@errorName(err)}),
        };
        defer if (dev.builder) |*b| b.deinit(io);

        sys.signal.installWith(.{ .hangup = true });
        defer sys.signal.uninstall();
        try terminal.enterRaw();
        defer terminal.restore();
        const size = terminal.size() catch term.Size{ .width = 80, .height = 24 };
        dev.relay = try .init(gpa, terminal.writer(), size);
        defer dev.relay.deinit();
        // Nothing is left to do about a terminal that is gone.
        defer dev.relay.finish() catch {};
        defer if (dev.program) |*p| p.deinit(io);
        var input = try io.concurrent(readInput, .{ io, &queue, &terminal });
        defer input.cancel(io);
        var clock = try io.concurrent(tick, .{ io, &queue });
        defer clock.cancel(io);

        try dev.relay.say("building...", false);
        while (true) {
            try terminal.writer().flush();
            const event = queue.getOne(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable, // nothing closes it
            };
            if (try dev.handle(&event, &terminal)) |status| return status;
        }
    }

    /// Acts on an event; returns the status to end with, when it is the last.
    fn handle(dev: *Dev, event: *const Event, terminal: *term.Terminal) !?u8 {
        switch (event.*) {
            .closed => return sys.signal.Signal.hangup.exitStatus(),
            .input => |*bytes| return dev.typed(bytes.slice()),
            .read => |*read| {
                if (dev.program) |*p| if (p.source.id == read.id) {
                    if (p.deadline == null) try dev.relay.output(read.bytes.slice());
                };
                if (dev.builder) |b| if (b.source.id == read.id) {
                    try dev.log.appendSlice(dev.ctx.gpa, read.bytes.slice());
                    try dev.readLog();
                };
            },
            .ended => |id| {
                if (dev.program) |*p| if (p.source.id == id) return dev.programEnded();
                if (dev.builder) |*b| if (b.source.id == id) {
                    b.deinit(dev.io);
                    dev.builder = null;
                    const what = " zig build ended; saving build.zig starts it again ";
                    try dev.fail(what, dev.log.items);
                };
            },
            .tick => {
                if (sys.signal.received()) |signal| return signal.exitStatus();
                if (dev.program) |*p| if (p.deadline) |deadline| {
                    const now: Io.Timestamp = .now(dev.io, .awake);
                    if (now.nanoseconds >= deadline.nanoseconds) try dev.startProgram();
                };
                const size = terminal.size() catch dev.relay.size;
                if (!std.meta.eql(size, dev.relay.size)) {
                    try dev.relay.resize(size);
                    dev.fitProgram();
                }
                if (dev.buildFilesChanged()) try dev.startBuilder();
            },
        }
        return null;
    }

    fn typed(dev: *Dev, bytes: []const u8) !?u8 {
        // As a byte, and in the kitty keyboard protocol.
        if (isKey(bytes, 0x1c, '\\')) return sys.signal.exit_status;
        if (dev.program) |*p| {
            if (p.deadline == null) p.typist.write(bytes) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                error.WriteFailed, error.NotReading => {}, // it is ending, or stuck
            };
            return null;
        }
        if (isKey(bytes, 0x03, 'c')) return sys.signal.exit_status;
        if (std.mem.eql(u8, bytes, "\r")) {
            if (dev.builder == null) try dev.startBuilder() else if (dev.built != null) {
                try dev.startProgram();
            }
        }
        return null;
    }

    /// The program closed its terminal, as ending does.
    fn programEnded(dev: *Dev) !?u8 {
        const p = &dev.program.?;
        if (p.deadline != null) {
            try dev.startProgram();
            return null;
        }
        // One that closed its terminal and runs on would never be waited for.
        const status = if (p.pty.stop()) |exit| exit.status() else |_| 1;
        p.deinit(dev.io);
        dev.program = null;
        if (status == 130 or (status == 0 and !dev.preview)) return status;
        try dev.relay.ended();
        var buffer: [160]u8 = undefined;
        const pane = comptime title(" ended with status {d} ") ++
            " enter or saving a file runs it again, ctrl+c ends";
        try dev.relay.say(std.fmt.bufPrint(&buffer, pane, .{status}) catch unreachable, false);
        return null;
    }

    /// Acts on each build that the log has the end of.
    fn readLog(dev: *Dev) !void {
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, dev.log.items, start, '\n')) |end| {
            var buffer: [256]u8 = undefined;
            var line: Io.Writer = .fixed(&buffer);
            term.ansi.strip(&line, dev.log.items[start..end]) catch {}; // longer than a summary
            if (!std.mem.startsWith(u8, line.buffered(), "Build Summary: ")) {
                start = end + 1;
                continue;
            }
            const text = dev.log.items[0..start];
            if (std.mem.indexOf(u8, line.buffered(), " failed") != null) {
                try dev.fail(" build failed ", text);
            } else try dev.buildSucceeded();
            dev.log.replaceRangeAssumeCapacity(0, end + 1, "");
            start = 0;
        }
    }

    /// Shows what went wrong with the build. The program, if one runs, runs on.
    fn fail(dev: *Dev, comptime what: []const u8, text: []const u8) !void {
        const pane = try std.mem.concat(dev.ctx.gpa, u8, &.{
            title(what),
            if (dev.program != null) " the last good build is running\n" else " ctrl+c ends\n",
            text,
        });
        defer dev.ctx.gpa.free(pane);
        try dev.relay.say(pane, dev.program != null);
        dev.fitProgram();
    }

    fn title(comptime text: []const u8) []const u8 {
        return "\x1b[1;7m" ++ text ++ "\x1b[0m";
    }

    fn buildSucceeded(dev: *Dev) !void {
        const before = dev.built;
        const problem = try dev.findProgram();
        if (problem.len > 0) return dev.fail(" nothing to run ", problem);
        if (dev.program) |*p| {
            const built = dev.built.?;
            if (before) |b| if (b.size == built.size and std.mem.eql(u8, b.name, built.name) and
                b.mtime.nanoseconds == built.mtime.nanoseconds)
            {
                // An error that was undone, or a change to something else.
                try dev.relay.say("", true);
                dev.fitProgram();
                return;
            };
            if (p.deadline != null) return; // already on its way out
            // A program written with tui stops in order at a hangup, and at ctrl+c.
            if (is_windows) p.typist.write("\x03") catch {} else p.pty.kill();
            p.deadline = Io.Timestamp.now(dev.io, .awake).addDuration(grace);
        } else try dev.startProgram();
    }

    /// Sets `built` to the program the build installed; returns what is wrong when there is
    /// not one.
    fn findProgram(dev: *Dev) ![]const u8 {
        const arena = dev.ctx.arena;
        const path = try std.fs.path.join(arena, &.{ dev.work, "bin" });
        var names: std.ArrayList([]const u8) = .empty;
        if (Io.Dir.cwd().openDir(dev.io, path, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(dev.io);
            var it = dir.iterate();
            while (it.next(dev.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => null,
            }) |entry| {
                if (std.mem.endsWith(u8, entry.name, ".pdb")) continue;
                if (std.mem.endsWith(u8, entry.name, ".dll")) continue;
                const stem = if (is_windows) std.fs.path.stem(entry.name) else entry.name;
                if (dev.exe) |wanted| if (!std.mem.eql(u8, wanted, stem)) continue;
                const stat = dir.statFile(dev.io, entry.name, .{}) catch continue;
                try names.append(arena, stem);
                if (names.items.len > 1) continue;
                dev.built = .{
                    .name = try arena.dupe(u8, entry.name),
                    .size = stat.size,
                    .mtime = stat.mtime,
                };
            }
        } else |err| if (err == error.Canceled) return error.Canceled;
        if (names.items.len == 1) return "";
        if (names.items.len > 1) return std.fmt.allocPrint(
            arena,
            "zig build installs several programs; choose one with --exe: {s}",
            .{try std.mem.join(arena, ", ", names.items)},
        );
        if (dev.exe) |wanted| return std.fmt.allocPrint(
            arena,
            "zig build installs no program named {s}",
            .{wanted},
        );
        return "zig build installs no program; build.zig does it with b.installArtifact(exe)";
    }

    /// Puts the program that was built last in the place of the one that runs, if one does.
    fn startProgram(dev: *Dev) !void {
        if (dev.program) |*p| p.deinit(dev.io);
        dev.program = null;
        const arena = dev.ctx.arena;
        const built = dev.built.?;
        var path = try std.fs.path.join(arena, &.{ dev.work, "bin", built.name });
        if (is_windows) {
            // A program that runs cannot be replaced there, so a copy runs.
            const copy = try std.fs.path.join(arena, &.{ dev.work, "run", built.name });
            const cwd = Io.Dir.cwd();
            cwd.copyFile(path, cwd, copy, dev.io, .{ .make_path = true }) catch |err| {
                return dev.fail(" cannot copy the program ", @errorName(err));
            };
            path = copy;
        }
        try dev.relay.replace();
        const gpa = dev.ctx.gpa;
        const pty = try gpa.create(Pty);
        pty.* = Pty.spawn(gpa, dev.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{path}, dev.program_args }),
            .environ = dev.ctx.environ,
            .cwd = dev.root,
            .size = dev.relay.screen.size,
        }) catch |err| {
            gpa.destroy(pty);
            return dev.fail(" cannot run the program ", @errorName(err));
        };
        errdefer gpa.destroy(pty);
        errdefer pty.deinit();
        const typist = try gpa.create(Pty.Typist);
        errdefer gpa.destroy(typist);
        typist.* = .{ .gpa = gpa, .pty = pty };
        errdefer typist.stop();
        try typist.start();
        dev.program = .{ .pty = pty, .typist = typist, .source = try .start(dev, pty.output) };
    }

    fn startBuilder(dev: *Dev) !void {
        if (dev.builder) |*b| b.deinit(dev.io);
        dev.builder = null;
        dev.log.clearRetainingCapacity();
        dev.builder = Builder.start(dev) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return dev.fail(" cannot run zig build ", @errorName(err)),
        };
    }

    /// Gives the program's terminal the rows it has now.
    fn fitProgram(dev: *Dev) void {
        const p = if (dev.program) |*p| p else return;
        p.pty.resize(dev.relay.screen.size) catch {}; // it is ending
    }

    /// Whether build.zig or build.zig.zon changed since the last call.
    fn buildFilesChanged(dev: *Dev) bool {
        var changed = false;
        for (&dev.build_files, [_][]const u8{ "", ".zon" }) |*last, suffix| {
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&buffer, "{s}{s}", .{ dev.build_file, suffix }) catch
                continue;
            // Missing for a moment while an editor replaces it.
            const stat = Io.Dir.cwd().statFile(dev.io, path, .{}) catch continue;
            if (last.*) |l| if (l.nanoseconds == stat.mtime.nanoseconds) continue;
            last.* = stat.mtime;
            changed = true;
        }
        return changed;
    }
};

/// Whether `bytes` are ctrl and a key, as a byte or in the kitty keyboard protocol.
fn isKey(bytes: []const u8, byte: u8, comptime char: u8) bool {
    if (bytes.len == 1) return bytes[0] == byte;
    const start = std.fmt.comptimePrint("\x1b[{d};5", .{char});
    return std.mem.startsWith(u8, bytes, start ++ "u") or
        std.mem.startsWith(u8, bytes, start ++ ":1u");
}

fn readInput(io: Io, queue: *Queue, terminal: *term.Terminal) void {
    var bytes: Event.Bytes = .{ .len = 0 };
    while (true) {
        const later = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(60));
        if (!(terminal.waitInput(later) catch return)) continue;
        var data = [1][]u8{&bytes.data};
        bytes.len = terminal.input.readStreaming(io, &data) catch |err| switch (err) {
            error.Canceled => return,
            else => 0,
        };
        if (bytes.len == 0) break;
        queue.putOne(io, .{ .input = bytes }) catch return;
    }
    queue.putOne(io, .closed) catch {};
}

fn tick(io: Io, queue: *Queue) void {
    while (true) {
        io.sleep(.fromMilliseconds(100), .awake) catch return;
        queue.putOne(io, .tick) catch return;
    }
}

const testing = std.testing;

test isKey {
    try testing.expect(isKey("\x1c", 0x1c, '\\'));
    try testing.expect(isKey("\x1b[92;5u", 0x1c, '\\'));
    try testing.expect(isKey("\x1b[92;5:1u", 0x1c, '\\'));
    try testing.expect(!isKey("\x1b[92;5:3u", 0x1c, '\\')); // released
    try testing.expect(!isKey("\x1b[92u", 0x1c, '\\'));
    // A paste that has the byte is not the key.
    try testing.expect(!isKey("a\x1c", 0x1c, '\\'));
}

test "what stands in the way of a component's preview is said" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = ".zig-cache/tmp/" ++ tmp.sub_path;
    const app: cli.App = .{ .root = &@import("../../main.zig").root, .completion_command = false };
    try expectRefused(dir, "select", 1, "not a Zig project");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig.zon", .data = ".{}\n" });
    try expectRefused(dir, "nope", 2, "unknown component");
    try expectRefused(dir, "prompts", 1, "only inside an app");
    try expectRefused(dir, "select", 1, "tui init first");
    for ([_][]const []const u8{
        &.{ "tui", "init", "-C", dir }, &.{ "tui", "add", "-C", dir, "list" },
    }) |args| {
        const r = try cli.testing.run(app, args, .{});
        defer r.deinit();
        try testing.expectEqual(0, r.status);
    }
    try expectRefused(dir, "select", 1, "termancy tui add select");
    try expectRefused(dir, "list", 1, "no dependency named");
}

fn expectRefused(dir: []const u8, name: []const u8, status: u8, message: []const u8) !void {
    const app: cli.App = .{ .root = &@import("../../main.zig").root, .completion_command = false };
    const r = try cli.testing.run(app, &.{ "tui", "dev", "-C", dir, name }, .{});
    defer r.deinit();
    errdefer std.debug.print("{s}\n", .{r.err});
    try testing.expectEqual(status, r.status);
    try testing.expect(std.mem.indexOf(u8, r.err, message) != null);
}
