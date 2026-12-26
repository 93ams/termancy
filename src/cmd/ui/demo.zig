//! `termancy ui demo [component]`: each registry component running live on sample data, to
//! see what it does before `termancy tui add` copies it in, or (with `--svg`) its first frame
//! as an SVG image, for documentation.

const std = @import("std");
const cli = @import("cli");
const field_ = @import("field");
const tui = @import("tui");
const term = @import("term.zig");
const group = @import("../tui/init.zig").group;

const demos_zig = @import("demos.zig");
const registry = @import("../tui/registry/root.zig");

const Flags = struct {
    svg: bool = false,
    width: u16 = 64,
    height: u16 = 16,
};
const flags_flags = cli.flags(Flags, field_.Set(.{field_.Spec(Flags){ .fields = .{
    .svg = .{ .help = "Print the first frame as an SVG image instead of running it" },
    .width = .{ .help = "Columns of the --svg image", .checks = &.{ .min(20), .max(300) } },
    .height = .{ .help = "Rows of the --svg image", .checks = &.{ .min(4), .max(200) } },
} }}), .{});

pub const command = cli.command(.{
    .name = "demo",
    .summary = "Try a component on sample data",
    .description =
    \\Run a component of the registry on sample data, as it would run in your project after
    \\termancy tui add. Without a name, list the components that have a demo. q or esc ends a
    \\demo of a component that does not end by itself.
    ,
    .group = group,
    .flags = flags_flags,
    .args = .{ .max = 1, .usage = "[component]", .complete = completeDemos },
    .examples =
    \\termancy ui demo
    \\termancy ui demo tree
    \\termancy ui demo chart --svg > chart.svg
    ,
    .run = run,
});

const Demo = struct {
    name: []const u8,
    run: *const fn (r: *Runner) anyerror!void,
};

/// The demo `demos.zig` has of the component, on the registry's own copy of it.
fn of(comptime component: type, comptime name: []const u8) Demo {
    return .{ .name = name, .run = struct {
        fn run(r: *Runner) !void {
            return @field(demos_zig, name)(component, r);
        }
    }.run };
}

const demos = [_]Demo{
    of(@import("../tui/registry/calendar.zig"), "calendar"),
    of(@import("../tui/registry/chart.zig"), "chart"),
    of(@import("../tui/registry/chat.zig"), "chat"),
    of(@import("../tui/registry/colorpicker.zig"), "colorpicker"),
    of(@import("../tui/registry/combobox.zig"), "combobox"),
    of(@import("../tui/registry/confirm.zig"), "confirm"),
    of(@import("../tui/registry/datepicker.zig"), "datepicker"),
    of(@import("../tui/registry/devtools.zig"), "devtools"),
    of(@import("../tui/registry/diffview.zig"), "diffview"),
    of(@import("../tui/registry/editor.zig"), "editor"),
    of(@import("../tui/registry/filepicker.zig"), "filepicker"),
    of(@import("../tui/registry/filter.zig"), "filter"),
    .{ .name = "flow", .run = flowDemo },
    of(@import("../tui/registry/form.zig"), "form"),
    of(@import("../tui/registry/help.zig"), "help"),
    of(@import("../tui/registry/hints.zig"), "hints"),
    of(@import("../tui/registry/image.zig"), "image"),
    of(@import("../tui/registry/input.zig"), "input"),
    of(@import("../tui/registry/jsonview.zig"), "jsonview"),
    of(@import("../tui/registry/list.zig"), "list"),
    of(@import("../tui/registry/logview.zig"), "logview"),
    of(@import("../tui/registry/markdown.zig"), "markdown"),
    of(@import("../tui/registry/menu.zig"), "menu"),
    of(@import("../tui/registry/multiprogress.zig"), "multiprogress"),
    of(@import("../tui/registry/multiselect.zig"), "multiselect"),
    of(@import("../tui/registry/pager.zig"), "pager"),
    of(@import("../tui/registry/paginator.zig"), "paginator"),
    of(@import("../tui/registry/palette.zig"), "palette"),
    of(@import("../tui/registry/progress.zig"), "progress"),
    of(@import("../tui/registry/search.zig"), "search"),
    of(@import("../tui/registry/select.zig"), "select"),
    of(@import("../tui/registry/settings.zig"), "settings"),
    of(@import("../tui/registry/shell.zig"), "shell"),
    of(@import("../tui/registry/spinner.zig"), "spinner"),
    of(@import("../tui/registry/split.zig"), "split"),
    of(@import("../tui/registry/stopwatch.zig"), "stopwatch"),
    of(@import("../tui/registry/table.zig"), "table"),
    of(@import("../tui/registry/tabs.zig"), "tabs"),
    .{ .name = "terminal", .run = terminalDemo },
    of(@import("../tui/registry/textarea.zig"), "textarea"),
    of(@import("../tui/registry/timer.zig"), "timer"),
    of(@import("../tui/registry/toast.zig"), "toast"),
    of(@import("../tui/registry/tooltip.zig"), "tooltip"),
    of(@import("../tui/registry/tree.zig"), "tree"),
    of(@import("../tui/registry/treetable.zig"), "treetable"),
    of(@import("../tui/registry/viewport.zig"), "viewport"),
};

fn run(ctx: *cli.Context, flags: Flags) !void {
    if (ctx.args.len == 0) {
        for (demos) |demo| try ctx.out.print("{s}\n", .{demo.name});
        return;
    }
    const name = ctx.args[0];
    const demo = for (demos) |demo| {
        if (std.mem.eql(u8, demo.name, name)) break demo;
    } else return ctx.usageError("no demo of \"{s}\"; termancy ui demo lists them", .{name});
    var runner: Runner = .{
        .ctx = ctx,
        .gpa = ctx.gpa,
        .io = ctx.io,
        .arena = ctx.arena,
        .environ = ctx.environ,
        .still = flags.svg,
        .size = .{ .width = flags.width, .height = flags.height },
    };
    try demo.run(&runner);
    if (!flags.svg and !runner.interrupted and !ctx.quiet) {
        // The flow demo shows `prompts` asking for a `cli.Flow`.
        const component = if (std.mem.eql(u8, name, "flow")) "prompts" else name;
        try ctx.err.print("Copy it into your project: termancy tui add {s}\n", .{component});
    }
    if (runner.interrupted) return term.exitInterrupted(ctx);
}

fn completeDemos(ctx: *cli.Context, _: []const u8) ![]const cli.Candidate {
    const out = try ctx.arena.alloc(cli.Candidate, demos.len);
    for (out, demos) |*candidate, demo| candidate.* = .{ .value = demo.name };
    return out;
}

/// Runs a demo's model live, or draws its first frame as SVG: the stage `demos.zig` asks for.
const Runner = struct {
    ctx: *cli.Context,
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    /// Only the first frame shows (`--svg`), of `size`.
    still: bool,
    size: tui.Size,
    interrupted: bool = false,

    pub fn say(r: *Runner, text: []const u8) !void {
        if (!r.still and !r.ctx.quiet) try r.ctx.err.print("{s}\n", .{text});
    }

    pub fn result(r: *Runner, text: []const u8) !void {
        try r.ctx.out.print("{s}\n", .{text});
    }

    pub fn show(r: *Runner, comptime Model: type, model: *Model, options: tui.Options) !void {
        if (!r.still) {
            r.interrupted = try term.run(r.ctx, Model, model, options);
            return;
        }
        var sized = options;
        sized.size = r.size;
        var output: std.Io.Writer.Allocating = .init(r.ctx.gpa);
        defer output.deinit();
        var program: tui.Program(Model) = .init(r.ctx.gpa, model, &output.writer, sized);
        defer program.deinit();
        try program.start();
        var screen: tui.testing.Screen = try .init(r.ctx.gpa, sized.size);
        defer screen.deinit();
        screen.write(output.written());
        try screen.writeSvg(r.ctx.out, .{});
    }
};

/// A `cli.Flow` asking with the `prompts` component: the first page is one form, and what
/// it asks next depends on the answers.
const NewProject = struct {
    name: []const u8 = "",
    kind: enum { library, app } = .library,
    tests: bool = true,
};

const NewStep = enum { project, tests, create };

fn afterProject(state: *const NewProject) ?NewStep {
    return if (state.kind == .app) .tests else .create;
}

fn create(ctx: *cli.Context, state: *NewProject) !void {
    try ctx.out.print("created {s} ({t}{s})\n", .{
        state.name,
        state.kind,
        if (state.kind == .app and state.tests) ", with tests" else "",
    });
}

const new_project: cli.Flow(NewProject, NewStep) = .{ .start = .project, .steps = .{
    .project = .{
        .title = "New project",
        .form = &.{
            .{ .field = "name", .label = "Project name?", .required = true },
            .{ .field = "kind", .label = "What kind?" },
        },
        .decide = .{ .to = &.{ .tests, .create }, .by = afterProject },
    },
    .tests = .{ .ask = .{ .field = "tests", .label = "Add tests?" }, .next = .create },
    .create = .{ .title = "Create", .run = create },
} };

fn flowDemo(r: *Runner) !void {
    if (r.still) {
        // The flow's first page, as `prompts` draws it.
        var fields = [_]registry.Form.Field{
            .{
                .label = "Project name?",
                .kind = .{ .input = .{ .gpa = r.ctx.gpa, .prompt = "" } },
            },
            .{
                .label = "What kind?",
                .kind = .{ .choice = .{ .options = &.{ "library", "app" } } },
            },
        };
        defer for (&fields) |*field| field.deinit();
        var model: registry.Form = .{ .fields = &fields, .title = "New project" };
        return r.show(registry.Form, &model, term.inline_options);
    }
    var prompts: registry.Prompts = .{ .gpa = r.ctx.gpa, .io = r.ctx.io, .environ = r.ctx.environ };
    defer prompts.deinit();
    r.ctx.asker = prompts.asker(cli.flow.Asker);
    r.ctx.interactive = true;
    var state: NewProject = .{};
    _ = try new_project.run(r.ctx, &state);
}

/// A shell in the left pane of a split, notes in the right.
const ShellDemo = struct {
    gpa: std.mem.Allocator,
    split: registry.Split = .{ .panes = &.{ .{ .title = "Shell" }, .{ .title = "Keys" } } },
    /// Null for `--svg`, which draws the first frame without running a shell.
    shell: ?registry.Terminal,

    pub const Message = registry.Terminal.Message;
    const notes =
        \\Keys go to the shell.
        \\ctrl+] gives them back:
        \\then tab moves between
        \\panes, enter or a click
        \\on the shell focuses it,
        \\and q quits.
    ;

    pub fn start(d: *ShellDemo) tui.Cmd {
        const shell = if (d.shell) |*shell| shell else return .none;
        return shell.start();
    }

    pub fn update(d: *ShellDemo, msg: tui.Message(Message)) tui.Cmd {
        const shell = if (d.shell) |*shell| shell else return .none;
        switch (msg) {
            .key => |key| if (!shell.focused) {
                if (key.matches("q") or key.matches("esc")) return .quit;
                if (key.matches("enter") and d.split.focused == 0) shell.focused = true;
                return d.split.update(.{ .key = key });
            },
            .resize => {
                _ = d.split.update(msg.base().?);
                shell.resize(d.split.inner(0));
                return .none;
            },
            .mouse => _ = d.split.update(msg.base().?),
            else => {},
        }
        return shell.update(msg);
    }

    pub fn stream(
        io: std.Io,
        gpa: std.mem.Allocator,
        id: u32,
        arg: u64,
        sink: tui.Sink(Message),
    ) void {
        registry.Terminal.stream(io, gpa, id, arg, sink);
    }

    pub fn dropped(gpa: std.mem.Allocator, msg: Message) void {
        registry.Terminal.dropped(gpa, msg);
    }

    pub fn view(d: *const ShellDemo, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var left: std.Io.Writer.Allocating = .init(d.gpa);
        defer left.deinit();
        if (d.shell) |*shell| try shell.view(&left.writer) else try left.writer.writeAll("$ ");
        try d.split.view(w, &.{ left.written(), notes });
    }
};

fn terminalDemo(r: *Runner) !void {
    const gpa = r.ctx.gpa;
    var model: ShellDemo = .{ .gpa = gpa, .shell = null };
    if (!r.still) {
        const shell = r.ctx.environ.get("SHELL") orelse
            if (@import("builtin").os.tag == .windows) "cmd.exe" else "sh";
        model.shell = registry.Terminal.init(gpa, r.ctx.io, .{
            .argv = &.{shell},
            .environ = r.ctx.environ,
        }) catch |err| return r.ctx.fail("cannot start {s}: {t}", .{ shell, err });
    }
    defer if (model.shell) |*shell| shell.deinit();
    try r.show(ShellDemo, &model, .{ .alt_screen = true, .mouse = true, .interrupt = false });
}

const testing = std.testing;

const test_root = cli.command(.{ .name = "termancy", .subcommands = .{command} });

test "every demo draws a first frame" {
    const app: cli.App = .{ .root = &test_root };
    for (demos) |demo| {
        const result = try cli.testing.run(app, &.{ "demo", demo.name, "--svg" }, .{});
        defer result.deinit();
        testing.expectEqual(0, result.status) catch |err| {
            std.debug.print("{s}: {s}\n", .{ demo.name, result.err });
            return err;
        };
        try testing.expect(std.mem.startsWith(u8, result.out, "<svg "));
        try testing.expect(std.mem.indexOf(u8, result.out, "<text") != null);
    }
    const listed = try cli.testing.run(app, &.{"demo"}, .{});
    defer listed.deinit();
    try testing.expect(std.mem.startsWith(u8, listed.out, "calendar\nchart\nchat\n"));
    const unknown = try cli.testing.run(app, &.{ "demo", "nope" }, .{});
    defer unknown.deinit();
    try testing.expectEqual(2, unknown.status);
}

test "terminal demo: the shell's rows stay clickable inside the split" {
    if (!tui.term.Pty.supported) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    const shell = registry.Terminal.init(testing.allocator, testing.io, .{
        .argv = &.{ "sh", "-c", "printf hi" },
        .environ = &environ,
    }) catch |err| switch (err) {
        error.PtyUnavailable, error.SpawnFailed => return error.SkipZigTest,
        else => return err,
    };
    var d: tui.testing.Driver(ShellDemo) = try .init(testing.allocator, .{
        .gpa = testing.allocator,
        .shell = shell,
    }, .{ .program = .{ .size = .{ .width = 60, .height = 10 } } });
    defer {
        d.model().shell.?.deinit();
        d.deinit();
    }
    const t = &d.model().shell.?;
    try testing.expectEqual(d.model().split.inner(0).width, t.screen.size.width);
    try d.expectFrameContains("│hi");
    try d.press("ctrl+]");
    try testing.expect(!t.focused);
    try d.click(t.zone, 0);
    try testing.expect(t.focused);
}
