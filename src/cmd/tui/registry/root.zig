//! The component registry: source files that `termancy tui add` copies into a project and that
//! termancy itself compiles, for the `termancy ui` commands and for their tests.
//!
//! Each component is one file importing only `std`, `tui`, and the sibling files it
//! requires, so a copy builds wherever `tui` is a dependency. `registry.zon` lists the
//! components with a summary, their files, and the components they require:
//!
//! ```zig
//! .{ .components = .{
//!     .select = .{ .summary = "...", .files = .{"select.zig"}, .requires = .{"list"} },
//! } }
//! ```
//!
//! Every file a component lists is in `files`, so the copy is byte for byte what termancy was
//! built and tested with.

const std = @import("std");

/// The components' declarations, for the apps in `examples/`, which import the registry as
/// a module where a project would have copied the files in.
pub const Prompts = @import("prompts.zig");
pub const Form = @import("form.zig");
pub const Tabs = @import("tabs.zig");
pub const Split = @import("split.zig");
pub const Table = @import("table.zig");
pub const TreeTable = @import("treetable.zig");
pub const Spinner = @import("spinner.zig");
pub const Chat = @import("chat.zig");
pub const Confirm = @import("confirm.zig");
pub const Progress = @import("progress.zig");
pub const List = @import("list.zig");
pub const chart = @import("chart.zig");
pub const Shell = @import("shell.zig");
pub const Paginator = @import("paginator.zig");
pub const Stopwatch = @import("stopwatch.zig");
pub const Input = @import("input.zig");
pub const Timer = @import("timer.zig");
pub const help = @import("help.zig");
pub const Filter = @import("filter.zig");
pub const Combobox = @import("combobox.zig");
pub const Markdown = @import("markdown.zig");
pub const Toast = @import("toast.zig");
pub const palette = @import("palette.zig");
pub const Image = @import("image.zig");
pub const JsonView = @import("jsonview.zig");
pub const LogView = @import("logview.zig");
pub const DiffView = @import("diffview.zig");
pub const ColorPicker = @import("colorpicker.zig");
pub const DatePicker = @import("datepicker.zig");
pub const Calendar = @import("calendar.zig");
pub const Settings = @import("settings.zig");
pub const Terminal = @import("terminal.zig");
pub const Tooltip = @import("tooltip.zig");
pub const Menu = @import("menu.zig");
pub const Search = @import("search.zig");
pub const Editor = @import("editor.zig");
pub const Tree = @import("tree.zig");
pub const Hints = @import("hints.zig");
pub const DevTools = @import("devtools.zig");
pub const Viewport = @import("viewport.zig");

/// `registry.zon`, verbatim.
pub const manifest: []const u8 = @embedFile("registry.zon");

/// A component source file.
pub const File = struct {
    name: []const u8,
    source: []const u8,
};

/// Every component source file, by name.
pub const files = [_]File{
    .{ .name = "calendar.zig", .source = @embedFile("calendar.zig") },
    .{ .name = "chart.zig", .source = @embedFile("chart.zig") },
    .{ .name = "chat.zig", .source = @embedFile("chat.zig") },
    .{ .name = "colorpicker.zig", .source = @embedFile("colorpicker.zig") },
    .{ .name = "confirm.zig", .source = @embedFile("confirm.zig") },
    .{ .name = "datepicker.zig", .source = @embedFile("datepicker.zig") },
    .{ .name = "devtools.zig", .source = @embedFile("devtools.zig") },
    .{ .name = "diffview.zig", .source = @embedFile("diffview.zig") },
    .{ .name = "editor.zig", .source = @embedFile("editor.zig") },
    .{ .name = "filepicker.zig", .source = @embedFile("filepicker.zig") },
    .{ .name = "combobox.zig", .source = @embedFile("combobox.zig") },
    .{ .name = "filter.zig", .source = @embedFile("filter.zig") },
    .{ .name = "form.zig", .source = @embedFile("form.zig") },
    .{ .name = "help.zig", .source = @embedFile("help.zig") },
    .{ .name = "hints.zig", .source = @embedFile("hints.zig") },
    .{ .name = "image.zig", .source = @embedFile("image.zig") },
    .{ .name = "input.zig", .source = @embedFile("input.zig") },
    .{ .name = "jsonview.zig", .source = @embedFile("jsonview.zig") },
    .{ .name = "list.zig", .source = @embedFile("list.zig") },
    .{ .name = "logview.zig", .source = @embedFile("logview.zig") },
    .{ .name = "markdown.zig", .source = @embedFile("markdown.zig") },
    .{ .name = "menu.zig", .source = @embedFile("menu.zig") },
    .{ .name = "multiprogress.zig", .source = @embedFile("multiprogress.zig") },
    .{ .name = "multiselect.zig", .source = @embedFile("multiselect.zig") },
    .{ .name = "pager.zig", .source = @embedFile("pager.zig") },
    .{ .name = "paginator.zig", .source = @embedFile("paginator.zig") },
    .{ .name = "palette.zig", .source = @embedFile("palette.zig") },
    .{ .name = "progress.zig", .source = @embedFile("progress.zig") },
    .{ .name = "prompts.zig", .source = @embedFile("prompts.zig") },
    .{ .name = "search.zig", .source = @embedFile("search.zig") },
    .{ .name = "select.zig", .source = @embedFile("select.zig") },
    .{ .name = "settings.zig", .source = @embedFile("settings.zig") },
    .{ .name = "shell.zig", .source = @embedFile("shell.zig") },
    .{ .name = "spinner.zig", .source = @embedFile("spinner.zig") },
    .{ .name = "split.zig", .source = @embedFile("split.zig") },
    .{ .name = "stopwatch.zig", .source = @embedFile("stopwatch.zig") },
    .{ .name = "table.zig", .source = @embedFile("table.zig") },
    .{ .name = "tabs.zig", .source = @embedFile("tabs.zig") },
    .{ .name = "terminal.zig", .source = @embedFile("terminal.zig") },
    .{ .name = "textarea.zig", .source = @embedFile("textarea.zig") },
    .{ .name = "timer.zig", .source = @embedFile("timer.zig") },
    .{ .name = "toast.zig", .source = @embedFile("toast.zig") },
    .{ .name = "tooltip.zig", .source = @embedFile("tooltip.zig") },
    .{ .name = "tree.zig", .source = @embedFile("tree.zig") },
    .{ .name = "treetable.zig", .source = @embedFile("treetable.zig") },
    .{ .name = "viewport.zig", .source = @embedFile("viewport.zig") },
};

test {
    // `refAllDecls` is shallow, so every component is named here.
    std.testing.refAllDecls(@import("calendar.zig"));
    std.testing.refAllDecls(@import("chart.zig"));
    std.testing.refAllDecls(@import("chat.zig"));
    std.testing.refAllDecls(@import("colorpicker.zig"));
    std.testing.refAllDecls(@import("confirm.zig"));
    std.testing.refAllDecls(@import("datepicker.zig"));
    std.testing.refAllDecls(@import("devtools.zig"));
    std.testing.refAllDecls(@import("diffview.zig"));
    std.testing.refAllDecls(@import("editor.zig"));
    std.testing.refAllDecls(@import("filepicker.zig"));
    std.testing.refAllDecls(@import("filter.zig"));
    std.testing.refAllDecls(@import("combobox.zig"));
    std.testing.refAllDecls(@import("form.zig"));
    std.testing.refAllDecls(@import("help.zig"));
    std.testing.refAllDecls(@import("hints.zig"));
    std.testing.refAllDecls(@import("image.zig"));
    std.testing.refAllDecls(@import("input.zig"));
    std.testing.refAllDecls(@import("jsonview.zig"));
    std.testing.refAllDecls(@import("list.zig"));
    std.testing.refAllDecls(@import("logview.zig"));
    std.testing.refAllDecls(@import("markdown.zig"));
    std.testing.refAllDecls(@import("menu.zig"));
    std.testing.refAllDecls(@import("multiprogress.zig"));
    std.testing.refAllDecls(@import("multiselect.zig"));
    std.testing.refAllDecls(@import("pager.zig"));
    std.testing.refAllDecls(@import("paginator.zig"));
    std.testing.refAllDecls(@import("palette.zig"));
    std.testing.refAllDecls(@import("progress.zig"));
    std.testing.refAllDecls(@import("prompts.zig"));
    std.testing.refAllDecls(@import("search.zig"));
    std.testing.refAllDecls(@import("select.zig"));
    std.testing.refAllDecls(@import("settings.zig"));
    std.testing.refAllDecls(@import("shell.zig"));
    std.testing.refAllDecls(@import("spinner.zig"));
    std.testing.refAllDecls(@import("split.zig"));
    std.testing.refAllDecls(@import("stopwatch.zig"));
    std.testing.refAllDecls(@import("table.zig"));
    std.testing.refAllDecls(@import("tabs.zig"));
    std.testing.refAllDecls(@import("terminal.zig"));
    std.testing.refAllDecls(@import("textarea.zig"));
    std.testing.refAllDecls(@import("timer.zig"));
    std.testing.refAllDecls(@import("toast.zig"));
    std.testing.refAllDecls(@import("tooltip.zig"));
    std.testing.refAllDecls(@import("tree.zig"));
    std.testing.refAllDecls(@import("treetable.zig"));
    std.testing.refAllDecls(@import("viewport.zig"));
}

const testing = std.testing;
const Zoir = std.zig.Zoir;

test "each component's look is its styles from tui.Theme.default" {
    @setEvalBranchQuota(10_000);
    const tui = @import("tui");
    const Action = enum { go };
    // Styles whose defaults are a shade off the theme's roles, kept so the components look
    // as they did: named here instead of checked.
    const own = .{
        .{ @import("confirm.zig"), "unselected" },
        .{ @import("filepicker.zig"), "permissions" },
        .{ @import("multiprogress.zig"), "done" },
        .{ @import("markdown.zig"), "status" },
        .{ @import("paginator.zig"), "inactive" },
        .{ @import("shell.zig"), "choices" },
        .{ @import("toast.zig"), "error" },
        .{ @import("help.zig").Help(Action), "description" },
        .{ @import("help.zig").Help(Action), "separator" },
    };
    const components = .{
        @import("confirm.zig"),       @import("filepicker.zig"),        @import("filter.zig"),
        @import("input.zig"),         @import("list.zig"),              @import("markdown.zig"),
        @import("multiprogress.zig"), @import("multiselect.zig"),       @import("pager.zig"),
        @import("paginator.zig"),     @import("progress.zig"),          @import("prompts.zig"),
        @import("select.zig"),        @import("shell.zig"),             @import("spinner.zig"),
        @import("split.zig"),         @import("table.zig"),             @import("tabs.zig"),
        @import("textarea.zig"),      @import("toast.zig"),             @import("tree.zig"),
        @import("calendar.zig"),      @import("datepicker.zig"),        @import("colorpicker.zig"),
        @import("diffview.zig"),      @import("logview.zig"),           @import("image.zig"),
        @import("terminal.zig"),      @import("tooltip.zig"),           @import("menu.zig"),
        @import("search.zig"),        @import("help.zig").Help(Action), @import("treetable.zig"),
        @import("hints.zig"),         @import("devtools.zig"),          @import("combobox.zig"),
        @import("chat.zig"),          @import("jsonview.zig"),
    };
    inline for (components) |Component| {
        const themed = Component.Styles.fromTheme(tui.Theme.default);
        const plain: Component.Styles = .{};
        inline for (@typeInfo(Component.Styles).@"struct".field_names) |name| {
            const kept = comptime for (own) |entry| {
                if (entry[0] == Component and std.mem.eql(u8, entry[1], name)) break true;
            } else false;
            if (!kept) try testing.expectEqualDeep(@field(plain, name), @field(themed, name));
        }
    }
    try testing.expectEqualDeep(Form.Styles.charm, Form.Styles.fromTheme(tui.Theme.default));
    // Without colors the focused label still differs; base16's focus bar stays gray.
    try testing.expect(!std.meta.eql(Form.Styles.base.label, Form.Styles.base.focused_label));
    try testing.expectEqual(tui.Color.bright_black, Form.Styles.base16.focus_bar.fg);
}

test "registry.zon names every file once, and each imports only what it requires" {
    const gpa = testing.allocator;
    const source = try gpa.dupeSentinel(u8, manifest, 0);
    defer gpa.free(source);
    var ast: std.zig.Ast = try .parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    const zoir = try std.zig.ZonGen.generate(gpa, ast, .{});
    defer zoir.deinit(gpa);
    try testing.expect(!zoir.hasCompileErrors());

    const top = Zoir.Node.Index.root.get(&zoir).struct_literal;
    try testing.expectEqualStrings("components", top.names[0].get(&zoir));
    const components = top.vals.at(0).get(&zoir).struct_literal;
    var named: usize = 0;
    for (components.names, 0..) |name, i| {
        const component = components.vals.at(@intCast(i)).get(&zoir).struct_literal;
        var requires: std.ArrayList([]const u8) = .empty;
        defer requires.deinit(gpa);
        for (component.names, 0..) |field, j| {
            const value = component.vals.at(@intCast(j));
            if (std.mem.eql(u8, field.get(&zoir), "requires")) {
                try appendStrings(gpa, &zoir, value, &requires);
            }
        }
        for (component.names, 0..) |field, j| {
            if (!std.mem.eql(u8, field.get(&zoir), "files")) continue;
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(gpa);
            try appendStrings(gpa, &zoir, component.vals.at(@intCast(j)), &names);
            for (names.items) |file_name| {
                named += 1;
                const file = find(file_name) orelse {
                    std.debug.print("{s}: {s} is not in files\n", .{ name.get(&zoir), file_name });
                    return error.TestUnexpectedResult;
                };
                try expectImportsOnly(file, requires.items);
            }
        }
    }
    try testing.expectEqual(files.len, named);
}

fn appendStrings(
    gpa: std.mem.Allocator,
    zoir: *const Zoir,
    node: Zoir.Node.Index,
    out: *std.ArrayList([]const u8),
) !void {
    switch (node.get(zoir)) {
        .empty_literal => {},
        .array_literal => |range| for (0..range.len) |k| {
            try out.append(gpa, range.at(@intCast(k)).get(zoir).string_literal);
        },
        else => return error.TestUnexpectedResult,
    }
}

fn find(name: []const u8) ?File {
    for (files) |file| {
        if (std.mem.eql(u8, file.name, name)) return file;
    }
    return null;
}

/// Fails unless every `@import` in `file` is `std`, `tui`, or a required component's file.
fn expectImportsOnly(file: File, requires: []const []const u8) !void {
    const marker = "@import(\"";
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, file.source, at, marker)) |start| {
        const name_start = start + marker.len;
        const end = std.mem.indexOfScalarPos(u8, file.source, name_start, '"').?;
        const name = file.source[name_start..end];
        at = end;
        if (std.mem.eql(u8, name, "std") or std.mem.eql(u8, name, "tui")) continue;
        for (requires) |required| {
            if (std.mem.startsWith(u8, name, required) and
                std.mem.eql(u8, name[required.len..], ".zig")) break;
        } else {
            std.debug.print("{s} imports {s}, which it does not require\n", .{ file.name, name });
            return error.TestUnexpectedResult;
        }
    }
}

/// A table or a tree with the search bar beside it, as a program composes them: `/` opens
/// it, and the current match's row becomes the chosen one.
fn Searched(comptime Host: type) type {
    return struct {
        host: Host,
        search: Search,

        const Self = @This();
        const tui = @import("tui");

        pub fn update(m: *Self, msg: tui.Msg) tui.Cmd {
            const key = switch (msg) {
                .key => |key| key,
                .paste => |text| {
                    if (m.search.open) {
                        m.reveal(m.search.paste(text, &m.host, .{ .item = m.host.cursor }));
                    }
                    return .none;
                },
                else => return .none,
            };
            if (m.search.wantsPaste(key)) return .paste;
            const event = if (m.search.open)
                m.search.handleKey(key, &m.host, .{ .item = m.host.cursor })
            else if (key.matches("/")) open: {
                m.search.openFind();
                break :open .none;
            } else if (key.matches("n"))
                m.search.go(.forward, .{ .item = m.host.cursor })
            else
                return m.host.update(msg);
            m.reveal(event);
            return .none;
        }

        fn reveal(m: *Self, event: Search.Event) void {
            if (event == .moved) m.host.moveTo(m.search.currentMatch().?.item);
        }

        pub fn view(m: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try m.host.view(w);
            if (m.search.open) try m.search.view(w);
        }
    };
}

test "search finds a table's row by any cell, and a tree's visible node" {
    const tui = @import("tui");
    var d: tui.testing.Driver(Searched(Table)) = try .init(testing.allocator, .{
        .host = .{
            .columns = &.{ .{ .title = "Name" }, .{ .title = "Field" } },
            .rows = &.{
                &.{ "Ada", "computing" },
                &.{ "Grace", "compilers" },
                &.{ "Emmy", "algebra" },
            },
        },
        .search = .init(testing.allocator),
    }, .{});
    defer {
        d.model().search.deinit();
        d.deinit();
    }
    try d.press("/");
    try d.typeText("alg");
    try testing.expectEqual(2, d.model().host.cursor);
    try d.press("enter");
    try d.press("/");
    try d.typeText("comp");
    try d.press("enter");
    try testing.expectEqual(0, d.model().host.cursor); // round from the end
    try d.press("n");
    try testing.expectEqual(1, d.model().host.cursor);

    var leaves = [_]Tree.Node{ .{ .label = "Program.zig" }, .{ .label = "Style.zig" } };
    var roots = [_]Tree.Node{
        .{ .label = "tui", .children = &leaves, .expanded = true },
        .{ .label = "README.md" },
    };
    var tree: Tree = .{ .roots = &roots };
    var search: Search = .init(testing.allocator);
    defer search.deinit();
    search.openFind();
    for ("style") |c| _ = search.handleKey(.{ .code = .{ .char = c } }, &tree, .{});
    tree.moveTo(search.currentMatch().?.item);
    try testing.expectEqualStrings("Style.zig", tree.current().?.label);
}

test "hints click tabs' titles and list rows, which need nothing of their own" {
    const tui = @import("tui");
    const Both = struct {
        tabs: Tabs = .{ .titles = &.{ "One", "Two", "Three" } },
        list: List = .{ .items = &.{ "apple", "banana", "cherry" } },

        pub fn update(m: *@This(), msg: tui.Msg) tui.Cmd {
            _ = m.tabs.update(msg);
            return m.list.update(msg);
        }

        pub fn view(m: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try m.tabs.view(w);
            try w.writeByte('\n');
            try m.list.view(w);
        }
    };
    var d: tui.testing.Driver(Hints.Wrap(Both)) = try .init(testing.allocator, .{
        .model = .{},
        .hints = .{ .gpa = testing.allocator },
    }, .{});
    defer d.deinit();
    try d.press("ctrl+space");
    try testing.expectEqual(6, d.model().hints.targets.items.len); // three titles, three rows
    try d.typeText("d"); // the third title
    try testing.expectEqual(2, d.model().model.tabs.active);
    try d.press("ctrl+space");
    try d.typeText("h"); // the last row
    try testing.expectEqual(2, d.model().model.list.cursor);
}

/// Drives every component (`everyComponent`) through `tui.testing.monkey`, `steps` events
/// each, with `seed`: odd ones full screen, selecting text with the mouse.
pub fn monkeyComponents(steps: usize, seed: u64) !void {
    const Monkey = struct {
        steps: usize,
        seed: u64,

        pub fn run(drive: @This(), comptime Model: type, init: anytype, base: anytype) !void {
            var options = base;
            options.steps = drive.steps;
            options.seed = drive.seed;
            options.program.alt_screen = drive.seed % 2 == 1;
            options.program.selection = if (drive.seed % 2 == 1) .{} else null;
            try @import("tui").testing.monkey(Model, init, options);
        }
    };
    try everyComponent(.usual, Monkey{ .steps = steps, .seed = seed });
}

/// Drives every component at sizes a layout or a user can leave it (none of the width or
/// height included), `steps` events at each with `seed`, showing text that is hard to
/// place: without colors, in a light theme, and by its plain questions too.
pub fn oddComponents(steps: usize, seed: u64) !void {
    const tui = @import("tui");
    const Odd = struct {
        steps: usize,
        seed: u64,

        const Size = tui.Size;
        const sizes = [_]Size{
            .{ .width = 1, .height = 1 },  .{ .width = 2, .height = 2 },
            .{ .width = 3, .height = 1 },  .{ .width = 5, .height = 2 },
            .{ .width = 1, .height = 16 }, .{ .width = 2, .height = 16 },
            .{ .width = 3, .height = 16 }, .{ .width = 5, .height = 16 },
            .{ .width = 60, .height = 1 }, .{ .width = 60, .height = 2 },
            .{ .width = 6, .height = 8 },  .{ .width = 20, .height = 8 },
        };

        pub fn run(drive: @This(), comptime Model: type, init: anytype, base: anytype) !void {
            var options = base;
            options.steps = drive.steps;
            for (sizes, 0..) |size, i| {
                options.seed = drive.seed *% sizes.len +% i;
                options.size = size;
                options.min_size = size;
                options.program.alt_screen = true;
                options.program.theme = .of(.charm_light);
                options.program.capability.color = if (i % 3 == 0) .none else .truecolor;
                try tui.testing.monkey(Model, init, options);
            }
            try withoutColor(Model, init, base.program);
            try withoutRoom(Model, init);
            if (@hasDecl(Model, "askPlainly")) try plainly(Model, init);
        }

        fn make(comptime Model: type, init: anytype) !Model {
            return switch (@typeInfo(@TypeOf(init))) {
                .@"fn", .pointer => init(testing.allocator),
                else => init,
            };
        }

        fn free(model: anytype) void {
            if (@hasDecl(@TypeOf(model.*), "deinit")) model.deinit();
        }

        /// Without color a terminal gets no SGR color, and never a control sequence of the
        /// text shown.
        fn withoutColor(comptime Model: type, init: anytype, base: anytype) !void {
            var options = base;
            options.capability.color = .none;
            const model = try make(Model, init);
            var d: tui.testing.Driver(Model) = try .init(testing.allocator, model, .{
                .program = options,
            });
            defer d.deinit();
            for ([_][]const u8{ "down", "right", "down" }) |key| {
                if (!d.done()) try d.pressKey(try .parse(key));
            }
            const out = d.output.written();
            try testing.expectEqual(null, std.mem.find(u8, out, "\x1b]0;no title"));
            try testing.expectEqual(null, std.mem.findAny(u8, out, "\x07\x08\xff"));
            var it: tui.width.Iterator = .init(out);
            while (it.next()) |cluster| {
                if (!cluster.escape or !std.mem.endsWith(u8, cluster.bytes, "m")) continue;
                if (cluster.bytes[1] != '[') continue;
                const params = cluster.bytes[2 .. cluster.bytes.len - 1];
                var codes = std.mem.tokenizeAny(u8, params, ";:");
                while (codes.next()) |code| {
                    // Bold and the like are below 30, colors from there on.
                    try testing.expect((std.fmt.parseInt(u8, code, 10) catch continue) < 30);
                }
            }
        }

        /// What a program never gets, as no terminal has no columns, but a model that
        /// takes its own part off the size can pass on.
        fn withoutRoom(comptime Model: type, init: anytype) !void {
            var model = try make(Model, init);
            defer free(&model);
            var discarding: std.Io.Writer.Discarding = .init(&.{});
            for ([_]Size{
                .{ .width = 0, .height = 0 },
                .{ .width = 0, .height = 9 },
                .{ .width = 9, .height = 0 },
            }) |size| {
                _ = model.update(.{ .resize = size });
                try model.view(&discarding.writer);
                for ([_][]const u8{
                    "a", "down", "right", "end", "pgdown", "up", "space", "/",
                }) |key| {
                    _ = model.update(.{ .key = try .parse(key) });
                    try model.view(&discarding.writer);
                }
            }
        }

        /// The questions for a screen reader end with the input, and say nothing a terminal
        /// would act on.
        fn plainly(comptime Model: type, init: anytype) !void {
            for ([_][]const u8{ "", "\n", "2\ny\n1\nn\n\n", "9\nx\x1b[A\n1\n1\n1\n" }) |typed| {
                var arena: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena.deinit();
                var model = try make(Model, init);
                defer free(&model);
                var in: std.Io.Reader = .fixed(typed);
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                var lines: tui.plain.Lines = .{
                    .arena = arena.allocator(),
                    .in = &in,
                    .out = &out.writer,
                };
                _ = try model.askPlainly(&lines);
                const shown = try tui.term.plain.alloc(arena.allocator(), out.written(), .{});
                try testing.expectEqualStrings(shown, out.written());
            }
        }
    };
    try everyComponent(.odd, Odd{ .steps = steps, .seed = seed });
}

/// What `everyComponent` shows.
const Words = struct {
    items: [5][]const u8,
    text: []const u8,

    const usual: Words = .{
        .items = .{ "apple", "banana", "cherry", "durian", "elderberry" },
        .text = "# Title\n\nSome *words* and `code`, enough to wrap at a narrow width.\n" ++
            "\n- one\n- two\n\n```zig\nconst x = 1;\n```\n",
    };
    /// Right to left, wide, joined, and combining text, a tab, and what must not reach the
    /// terminal: control characters, a title, a cleared screen, and bytes that are not UTF-8.
    const odd: Words = .{
        .items = .{
            "\u{5e9}\u{5dc}\u{5d5}\u{5dd} \u{5e2}\u{5d5}\u{5dc}\u{5dd}",
            "\u{645}\u{631}\u{62d}\u{628}\u{627} (abc)",
            "日本語のテキスト",
            "👨\u{200d}👩\u{200d}👧\te\u{301}clair\t👍🏽\tx",
            "\x1b[31mred\x1b[0m\x1b[2J\x1b]0;no title\x07\r\x08\x07\xff",
        },
        .text = "# \u{5e9}\u{5dc}\u{5d5}\u{5dd} 日本語\n\nSome *日本語のテキスト* and " ++
            "`\u{645}\u{631}\u{62d}`, " ++ &@as([80]u8, @splat('w')) ++ "\n\n" ++
            "- 👨\u{200d}👩\u{200d}👧\n- a\tb\r\x08\x1b]0;no title\x07\xff\n\n```zig\nconst x = \"日本\";\n```\n",
    };
};

const Part = enum { menu, tooltip, toast, split, chart };

/// The components that are drawn over or into a view of the host's, each in the smallest
/// one: a list, with a menu, a tooltip, or toasts over it, or beside a chart in a split.
fn Hosted(comptime part: Part, comptime words: Words) type {
    return struct {
        list: List = .{ .items = &words.items },
        size: tui.Size = .{ .width = 80, .height = 24 },
        menu: Menu = .{ .items = &.{
            .{ .label = words.items[0], .shortcut = "ctrl+c" },
            .{ .label = words.items[3], .disabled = true },
            .separator,
            .{ .label = words.items[4] },
        } },
        tip: Tooltip = .{ .zone = tui.zone.id("list") },
        toasts: Toast = .{ .gpa = testing.allocator, .max = 3 },
        split: Split = .{ .panes = &.{ .{ .title = words.items[3] }, .{ .title = "B" } } },

        const Self = @This();
        const tui = @import("tui");

        pub fn deinit(m: *Self) void {
            m.toasts.deinit();
        }

        pub fn useTheme(m: *Self, theme: tui.Theme) void {
            inline for (.{ "list", "menu", "tip", "toasts", "split" }) |name| {
                @field(m, name).useTheme(theme);
            }
        }

        pub fn update(m: *Self, msg: tui.Msg) tui.Cmd {
            if (msg == .resize) {
                m.size = msg.resize;
                m.list.height = @max(m.size.height, 1);
            }
            switch (part) {
                .menu => if (m.menu.handle(msg) != .ignored) return .none,
                .tooltip => return .batch(&.{ m.tip.update(msg), m.list.update(msg) }),
                .toast => if (msg == .key) {
                    const text = words.items[m.toasts.pushed % words.items.len];
                    return m.toasts.push(.info, text) catch .none;
                } else return .batch(&.{ m.toasts.update(msg), m.list.update(msg) }),
                .split => return m.split.update(msg),
                .chart => {},
            }
            return m.list.update(msg);
        }

        pub fn view(
            m: *const Self,
            w: *std.Io.Writer,
        ) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
            const gpa = testing.allocator;
            var under: std.Io.Writer.Allocating = .init(gpa);
            defer under.deinit();
            try m.list.view(&under.writer);
            const screen = under.written();
            const size: tui.layout.Size = .{ .width = m.size.width, .height = m.size.height };
            switch (part) {
                .menu => try m.menu.over(w, screen, size),
                .tooltip => try m.tip.over(w, screen, words.items[m.tip.index() orelse 0], size),
                .toast => try m.toasts.over(w, screen, size),
                .split => try m.split.view(w, &.{ screen, words.text }),
                .chart => try chart.plot(w, gpa, &.{
                    .{ .name = words.items[0], .ys = &.{ 1, 40, 20, 8 } },
                    .{ .name = words.items[4], .ys = &.{ 3, 0, 12 } },
                }, .{ .width = size.width, .height = size.height -| 4 }),
            }
        }
    };
}

/// A file picker that stays in its directory, whatever the monkey presses.
const Files = struct {
    picker: @import("filepicker.zig"),

    const tui = @import("tui");

    pub fn deinit(m: *Files) void {
        m.picker.deinit();
    }

    pub fn useTheme(m: *Files, theme: tui.Theme) void {
        m.picker.useTheme(theme);
    }

    pub fn update(m: *Files, msg: tui.Msg) tui.Cmd {
        const keep = switch (msg) {
            .key => |key| key.matches("down") or key.matches("up") or key.matches("end"),
            .mouse => false,
            else => true,
        };
        return if (keep) m.picker.update(msg) else .none;
    }

    pub fn view(m: *const Files, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try m.picker.view(w);
    }

    pub fn askPlainly(m: *Files, lines: *tui.plain.Lines) !bool {
        return m.picker.askPlainly(lines);
    }
};

/// Runs each component that runs on its own with `drive.run(Model, init, options)`, which
/// takes `tui.testing.monkey`'s arguments. Left out: `terminal` (random keys would run
/// commands in a real shell) and `prompts` (it asks the process's terminal, with the
/// components here).
fn everyComponent(comptime words: Words, drive: anytype) !void {
    const tui = @import("tui");
    const Textarea = @import("textarea.zig");
    const Select = @import("select.zig");
    const MultiSelect = @import("multiselect.zig");
    const MultiProgress = @import("multiprogress.zig");
    const Pager = @import("pager.zig");
    const gpa = testing.allocator;
    const S = struct {
        const fruits = words.items;
        const text = words.text;
        const columns = [_]Table.Column{ .{ .title = "Name" }, .{ .title = "Size", .width = 6 } };
        const rows = [_][]const []const u8{
            &.{ fruits[0], "12" }, &.{ fruits[3], "7" }, &.{ fruits[4], "130" },
        };

        fn options(comptime M: type) tui.testing.MonkeyOptions(M) {
            return .{
                .size = .{ .width = 60, .height = 16 },
                .fit = true,
                .fit_size = switch (M) {
                    // Seven two-digit days in a row, which do not shrink.
                    Calendar, DatePicker => .{ .width = Calendar.width, .height = 8 },
                    // `# ` and six digits; the names of its views take rows of their own.
                    ColorPicker => .{ .width = 8, .height = 16 },
                    else => floor,
                },
                .invariant = switch (M) {
                    Input => &inputCursor,
                    Combobox => &comboboxCursor,
                    Textarea => &textareaCursor,
                    Editor => &editorCursor,
                    Chat => &chatCursor,
                    else => null,
                },
                .program = .{ .mouse = true },
            };
        }
        /// The smallest terminal the components draw whole on, and keep the cursor in view.
        const floor: tui.Size = .{ .width = 6, .height = 8 };

        fn inputCursor(input: *const Input) ?[]const u8 {
            const across = input.terminal_width orelse return null;
            const off = across >= floor.width and input.cursorColumn() >= across;
            return if (off) "the cursor is off the row" else null;
        }
        fn comboboxCursor(box: *const Combobox) ?[]const u8 {
            return inputCursor(&box.filter.query);
        }
        fn textareaCursor(area: *const Textarea) ?[]const u8 {
            const at = area.cursorPosition();
            const across = area.terminal_width orelse return null;
            if (across >= floor.width and at.column >= across) return "the cursor is off the row";
            if (at.row >= area.terminal_height.?) return "the cursor is below the terminal";
            return null;
        }
        fn editorCursor(ed: *const Editor) ?[]const u8 {
            const at = ed.cursorPosition();
            const screen = ed.screen orelse return null;
            const off = screen.width >= floor.width and at.column >= screen.width;
            if (off) return "the cursor is off the row";
            return if (at.row < screen.height) null else "the cursor is below the terminal";
        }
        fn chatCursor(c: *const Chat) ?[]const u8 {
            // Under the messages and the line.
            const row = c.height() + @intFromBool(c.screen.height > 2) +
                c.input.cursorPosition().row;
            if (row >= @max(c.screen.height, 2)) return "the cursor is below the terminal";
            return textareaCursor(&c.input);
        }
        fn jsonview(a: std.mem.Allocator) !JsonView {
            const Json = std.json.Value;
            const Doc = struct {
                var inner = [_]Json{ .null, .{ .string = fruits[3] } };
                var values = [_]Json{
                    .{ .integer = 12 },
                    .{ .array = .fromOwnedSlice(undefined, &inner) },
                    .{ .bool = true },
                    .{ .string = text },
                };
                const document: Json = .{ .array = .fromOwnedSlice(undefined, &values) };
            };
            return .init(a, &Doc.document);
        }
        fn chat(a: std.mem.Allocator) !Chat {
            var c: Chat = .init(a);
            errdefer c.deinit();
            try c.add(.user, .plain, fruits[0] ++ "\tthat\nis longer than the terminal is wide");
            try c.add(.assistant, .markdown, text ++ text);
            const open = try c.begin(.assistant, .markdown);
            try c.append(open, text[0 .. text.len - 20]);
            return c;
        }
        fn filter(a: std.mem.Allocator) !Filter {
            return .init(a, &fruits);
        }
        fn barredFilter(a: std.mem.Allocator) !Filter {
            var barred = try filter(a);
            barred.list.height = 2;
            barred.list.scrollbar = true;
            return barred;
        }
        fn combobox(a: std.mem.Allocator) !Combobox {
            var box: Combobox = try .init(a, &fruits);
            box.filter.query.prompt = "Which of the fruits? "; // wider than some terminals
            return box;
        }
        fn multiselect(a: std.mem.Allocator) !MultiSelect {
            var select: MultiSelect = try .init(a, .{ .items = &fruits });
            select.header = fruits[2];
            return select;
        }
        fn pager(a: std.mem.Allocator) !Pager {
            return .init(a, text ++ text ++ text);
        }
        fn logview(a: std.mem.Allocator) !LogView {
            var log: LogView = .init(a);
            errdefer log.deinit();
            for (fruits) |fruit| try log.appendCopy(fruit);
            return log;
        }
        fn toast(a: std.mem.Allocator) !Toast {
            var toasts: Toast = .{ .gpa = a };
            errdefer toasts.deinit();
            for (fruits[3..4]) |fruit| _ = try toasts.push(.warning, fruit);
            return toasts;
        }
        const editable = [_]Table.Column{
            .{ .title = "Name", .editable = .{} },
            .{ .title = "Age", .width = 5, .editable = .{ .kind = .number } },
        };
        /// Refuses some edits, saying why, and accepts the others without making them.
        fn edit(_: ?*anyopaque, change: Table.Edit) ?[]const u8 {
            return if (change.text.len % 2 == 1) "an even number of bytes, please" else null;
        }
        fn treetable(a: std.mem.Allocator) !TreeTable {
            var tt: TreeTable = try .init(a, .{ .columns = &columns, .sortable = true });
            errdefer tt.deinit();
            const src = try tt.add(null, &.{ "src", "30" }, .{});
            _ = try tt.add(src, &.{ fruits[2], "10" }, .{});
            _ = try tt.add(null, &.{ fruits[4], "2" }, .{});
            tt.sync();
            return tt;
        }
        fn editor(a: std.mem.Allocator) !Editor {
            var ed: Editor = .init(a);
            errdefer ed.deinit();
            ed.setSyntax(.{ .language = tui.term.highlight.language("zig").? });
            try ed.setValue("const x = 1;\nfn main() void {\n    x += 1;\n}\n// " ++ text);
            return ed;
        }
        const Action = enum { save, open };
        const Palette = palette.Palette(Action);
        const keymap: Palette.Keymap = .{ .bindings = &.{
            .{ .keys = &.{"ctrl+s"}, .action = .save, .help = fruits[0] },
            .{ .keys = &.{"ctrl+o"}, .action = .open, .help = fruits[3], .column = 1 },
        } };
        fn actions(a: std.mem.Allocator) !Palette {
            return .init(a, keymap);
        }
        var directory: [:0]const u8 = "";
        fn files(a: std.mem.Allocator) !Files {
            return .{ .picker = try .init(a, testing.io, directory, .{ .show_size = true }) };
        }
        fn refuse(_: ?*anyopaque, changes: []const Settings.Change) ?Settings.Failure {
            return if (changes.len == 0) null else .{ .key = "a", .message = fruits[4] };
        }
        fn settings(a: std.mem.Allocator) !Settings {
            return .init(a, &.{
                .{ .key = "a", .label = fruits[0], .kind = .text, .help = fruits[1] },
                .{ .key = "b", .kind = .toggle, .group = fruits[2] },
                .{ .key = "c", .kind = .{ .choice = &fruits }, .group = fruits[2] },
            }, &.{ fruits[2], "true", null }, .{ .save = refuse });
        }
        fn diffview(a: std.mem.Allocator) !DiffView {
            return .init(a, "one\ntwo\nthree\n" ++ text, "one\n2\nthree\n" ++ fruits[3] ++ "\n");
        }
    };
    // What the components change in place, made again for each call, so a seed replays.
    var lib = [_]Tree.Node{ .{ .label = S.fruits[0] }, .{ .label = S.fruits[3] } };
    var roots = [_]Tree.Node{ .{ .label = "lib", .children = &lib }, .{ .label = S.fruits[4] } };
    var bars = [_]MultiProgress.Task{
        .{ .label = S.fruits[2], .bar = .{ .total = 3 } },
        .{ .label = S.fruits[4], .bar = .{ .total = 1 } },
    };
    const date: Calendar.Date = .{ .year = 2025, .month = 3, .day = 14 };
    try drive.run(Confirm, Confirm{ .prompt = S.fruits[3] }, S.options(Confirm));
    try drive.run(Input, Input{ .gpa = gpa, .suggestions = &S.fruits }, S.options(Input));
    try drive.run(Textarea, Textarea{ .gpa = gpa, .width = 20 }, S.options(Textarea));
    const searchable: Textarea = .{ .gpa = gpa, .searchable = true, .height = 4 };
    try drive.run(Textarea, searchable, S.options(Textarea));
    try drive.run(Editor, S.editor, S.options(Editor));
    try drive.run(List, List{ .items = &S.fruits, .height = 3 }, S.options(List));
    const select: Select = .{ .list = .{ .items = &S.fruits }, .header = S.fruits[0] };
    try drive.run(Select, select, S.options(Select));
    var barred_select = select;
    barred_select.list.height = 2;
    barred_select.list.scrollbar = true;
    try drive.run(Select, barred_select, S.options(Select));
    try drive.run(MultiSelect, S.multiselect, S.options(MultiSelect));
    try drive.run(Filter, S.filter, S.options(Filter));
    try drive.run(Filter, S.barredFilter, S.options(Filter));
    try drive.run(Combobox, S.combobox, S.options(Combobox));
    try drive.run(Spinner, Spinner{ .title = S.fruits[1] }, S.options(Spinner));
    try drive.run(Stopwatch, Stopwatch{}, S.options(Stopwatch));
    try drive.run(Timer, Timer{ .timeout = .fromSeconds(3) }, S.options(Timer));
    try drive.run(Paginator, Paginator{ .pages = 12 }, S.options(Paginator));
    try drive.run(Progress, Progress{ .total = 10 }, S.options(Progress));
    try drive.run(MultiProgress, MultiProgress{ .tasks = &bars }, S.options(MultiProgress));
    try drive.run(Tabs, Tabs{
        .titles = S.fruits[1..4],
        .contents = &.{ "first", "second", "third" },
    }, S.options(Tabs));
    try drive.run(Table, Table{ .columns = &S.columns, .rows = &S.rows }, S.options(Table));
    const barred: Table = .{
        .columns = &S.columns,
        .rows = &S.rows,
        .height = 2,
        .border = null,
        .scrollbar = true,
    };
    try drive.run(Table, barred, S.options(Table));
    const editing: Table = .{
        .columns = &S.editable,
        .rows = &S.rows,
        .gpa = gpa,
        .apply = .{ .apply = S.edit },
    };
    try drive.run(Table, editing, S.options(Table));
    try drive.run(TreeTable, S.treetable, S.options(TreeTable));
    try drive.run(Tree, Tree{ .roots = &roots }, S.options(Tree));
    const viewport: Viewport = .{ .content = S.text ++ S.text, .height = 4 };
    try drive.run(Viewport, viewport, S.options(Viewport));
    var scrolled = viewport;
    scrolled.scrollbar = true;
    try drive.run(Viewport, scrolled, S.options(Viewport));
    try drive.run(Markdown, Markdown{ .gpa = gpa, .source = S.text }, S.options(Markdown));
    try drive.run(Pager, S.pager, S.options(Pager));
    try drive.run(JsonView, S.jsonview, S.options(JsonView));
    try drive.run(Chat, S.chat, S.options(Chat));
    try drive.run(LogView, S.logview, S.options(LogView));
    try drive.run(DiffView, S.diffview, S.options(DiffView));
    try drive.run(Calendar, Calendar.init(date), S.options(Calendar));
    try drive.run(DatePicker, DatePicker.init(date), S.options(DatePicker));
    try drive.run(ColorPicker, ColorPicker{}, S.options(ColorPicker));
    try drive.run(Toast, S.toast, S.options(Toast));
    try drive.run(Image, Image{ .gpa = gpa, .alt = S.fruits[2] }, S.options(Image));
    try drive.run(Shell, Shell{ .input = .{ .gpa = gpa }, .choices = &S.fruits }, S.options(Shell));
    var fields = [_]Form.Field{
        .{ .label = S.fruits[1], .kind = .{ .input = .{ .gpa = gpa } }, .required = true },
        .{ .label = "About", .kind = .{ .text = .{ .gpa = gpa } } },
        .{ .label = S.fruits[2], .kind = .{ .confirm = .{} } },
    };
    defer for (&fields) |*field| field.deinit();
    try drive.run(Form, Form{ .fields = &fields }, S.options(Form));
    inline for (comptime std.enums.values(Part)) |part| {
        const Host = Hosted(part, words);
        var options = S.options(Host);
        // A chart is as wide as its labels and its legend at least.
        options.fit = part != .chart;
        try drive.run(Host, Host{}, options);
    }
    try drive.run(Settings, S.settings, S.options(Settings));
    try drive.run(S.Palette, S.actions, S.options(S.Palette));
    const Help = help.Help(S.Action);
    try drive.run(Help, Help{ .keymap = S.keymap, .full = true }, S.options(Help));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (S.fruits) |name| {
        // Not every system takes every name.
        tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" }) catch {};
    }
    S.directory = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(S.directory);
    try drive.run(Files, S.files, S.options(Files));
    const Hinted = Hints.Wrap(List);
    try drive.run(Hinted, Hinted{
        .model = .{ .items = &S.fruits },
        .hints = .{ .gpa = gpa },
    }, S.options(Hinted));
    const Inspected = DevTools.Wrap(List);
    try drive.run(Inspected, Inspected{
        .model = .{ .items = &S.fruits },
        .tools = .{ .gpa = gpa },
    }, S.options(Inspected));
}

test "the components survive a monkey at the keyboard and the mouse" {
    try monkeyComponents(150, 1);
}

test "no component breaks at an odd size" {
    try oddComponents(20, 1);
}

/// Presses ctrl+v and answers the terminal's clipboard query with "a\nb".
fn pasteKey(d: anytype) !void {
    try d.press("ctrl+v");
    try d.feed("\x1b]52;c;YQpi\x07\x1b[?62;22c");
}

/// Whether ctrl+v asks `model` for the clipboard.
fn wantsPaste(model: anytype) !bool {
    const tui = @import("tui");
    const cmd = model.update(.{ .key = try tui.input.Key.parse("ctrl+v") });
    return cmd.len == 1 and cmd.slice()[0] == .paste;
}

test "ctrl+v pastes where a text field is active, line breaks as spaces in one-line ones" {
    const tui = @import("tui");
    const gpa = testing.allocator;
    const Driver = tui.testing.Driver;
    {
        var d: Driver(Editor) = try .init(gpa, .init(gpa), .{});
        defer d.deinit();
        try pasteKey(&d);
        try testing.expectEqualStrings("a\nb", d.model().area.value());
        try d.press("ctrl+f");
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().area.search.?.query.value());
        try testing.expectEqualStrings("a\nb", d.model().area.value());
    }
    {
        var d: Driver(Filter) = try .init(gpa, try .init(gpa, &.{ "a b", "c" }), .{});
        defer d.deinit();
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().query.value());
        try testing.expectEqual(1, d.model().matches.items.len);
    }
    {
        var d: Driver(Combobox) = try .init(gpa, try .init(gpa, &.{ "a b", "c" }), .{});
        defer d.deinit();
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().value());
        try testing.expect(d.model().open);
    }
    {
        const P = palette.Palette(enum { save });
        const keys: P.Keymap = .{ .bindings = &.{
            .{ .keys = &.{"ctrl+s"}, .action = .save, .help = "save" },
        } };
        var d: Driver(P) = try .init(gpa, try .init(gpa, keys), .{});
        defer d.deinit();
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().filter.query.value());
    }
    {
        var d: Driver(Shell) = try .init(gpa, .{ .input = .{ .gpa = gpa } }, .{});
        defer d.deinit();
        d.model().choices = &.{ "x", "y" };
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().value());
        try testing.expectEqual(0, d.model().choices.len); // they were the old line's
    }
    {
        var d: Driver(@import("pager.zig")) = try .init(gpa, try .init(gpa, "x\na b"), .{});
        defer d.deinit();
        try testing.expect(!try wantsPaste(d.model()));
        try d.press("/");
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().search.query.value());
    }
    {
        var d: Driver(Chat) = try .init(gpa, .init(gpa), .{});
        defer d.deinit();
        try pasteKey(&d);
        try testing.expectEqualStrings("a\nb", d.model().input.value());
        try d.press("esc");
        try testing.expect(!try wantsPaste(d.model()));
    }
    {
        var d: Driver(JsonView) = try .init(gpa, try .init(gpa, &.{ .string = "a b" }), .{});
        defer d.deinit();
        try testing.expect(!try wantsPaste(d.model()));
        try d.press("/");
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().search.query.value());
        try testing.expectEqual(1, d.model().search.matches.items.len);
    }
    {
        var d: Driver(LogView) = try .init(gpa, .init(gpa), .{});
        defer d.deinit();
        try d.model().appendCopy("a b");
        try d.model().appendCopy("c");
        try testing.expect(!try wantsPaste(d.model()));
        try d.press("ctrl+f");
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().search.query.value());
        try d.press("esc");
        try d.press("/");
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().query.value());
        try testing.expectEqual(1, d.model().shown.items.len);
    }
    {
        var d: Driver(DiffView) = try .init(gpa, try .init(gpa, "a b\n", "c\n"), .{});
        defer d.deinit();
        try testing.expect(!try wantsPaste(d.model()));
        try d.press("/");
        try pasteKey(&d);
        try testing.expectEqualStrings("a b", d.model().search.query.value());
        try testing.expectEqual(1, d.model().search.matches.items.len);
    }
    {
        var d: Driver(ColorPicker) = try .init(gpa, .{}, .{});
        defer d.deinit();
        try testing.expect(!try wantsPaste(d.model()));
        d.model().switchTo(.rgb);
        d.model().row = 3;
        try testing.expect(try wantsPaste(d.model()));
        try d.paste("#3366fF\n");
        try testing.expectEqual(tui.Color.hex(0x3366ff), d.model().color);
    }
    {
        var fields = [_]Form.Field{
            .{ .label = "Size", .kind = .{ .select = .{ .options = &.{ "s", "a b" } } } },
            .{ .label = "Sure", .kind = .{ .confirm = .{} } },
        };
        var d: Driver(Form) = try .init(gpa, .{ .fields = &fields }, .{});
        defer d.deinit();
        try testing.expect(!try wantsPaste(d.model()));
        try d.press("/");
        try testing.expect(try wantsPaste(d.model()));
        try d.paste("a b");
        try testing.expectEqualStrings("a b", fields[0].kind.select.selected());
    }
    {
        var roots = [_]Tree.Node{ .{ .label = "x" }, .{ .label = "a b" } };
        var d: Driver(Searched(Tree)) = try .init(gpa, .{
            .host = .{ .roots = &roots },
            .search = .init(gpa),
        }, .{});
        defer d.deinit();
        defer d.model().search.deinit();
        try testing.expect(!try wantsPaste(d.model()));
        try d.press("/");
        try pasteKey(&d);
        try testing.expectEqual(1, d.model().host.cursor);
    }
}

/// Selects all `model` shows of `text` in a narrow full-screen program: it is copied as it
/// was, whatever rows it took.
fn expectSelectedWhole(comptime Model: type, model: Model, text: []const u8) !void {
    const tui = @import("tui");
    var d: tui.testing.Driver(Model) = try .init(testing.allocator, model, .{ .program = .{
        .alt_screen = true,
        .mouse = true,
        .size = .{ .width = 16, .height = 9 },
        .selection = .{},
    } });
    defer d.deinit();
    try d.drag(.{ .x = 0, .y = 0 }, .{ .x = 15, .y = 7 });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try d.program.selection.write(&d.program.cells, &out.writer);
    try testing.expectEqualStrings(text, std.mem.trim(u8, out.written(), " \n"));
}

test "a line a component wraps is copied as one line" {
    const Pager = @import("pager.zig");
    const Textarea = @import("textarea.zig");
    const gpa = testing.allocator;
    const text = "some words of a line,  then more\nand another";
    try expectSelectedWhole(Viewport, .{ .content = text, .height = 8 }, text);
    try expectSelectedWhole(Pager, try .init(gpa, text), text);
    try expectSelectedWhole(Markdown, .{
        .gpa = gpa,
        .source = "some words of a line, then more",
    }, "some words of a line, then more");
    var area: Textarea = .{ .gpa = gpa, .prompt = "┃ " };
    try area.setValue(text);
    try expectSelectedWhole(Textarea, area, "┃ some words of a line,  then more\n┃ and another");
}

test "ctrl+v and a paste edit the open cell of a table and a tree table" {
    const tui = @import("tui");
    const Cells = struct {
        text: [16]u8 = undefined,
        row: [1][]const u8 = .{"x"},

        fn apply(context: ?*anyopaque, edit: Table.Edit) ?[]const u8 {
            const cells: *@This() = @ptrCast(@alignCast(context.?));
            @memcpy(cells.text[0..edit.text.len], edit.text);
            cells.row[0] = cells.text[0..edit.text.len];
            return null;
        }
    };
    var cells: Cells = .{};
    const table: Table = .{
        .columns = &.{.{ .title = "N", .editable = .{} }},
        .rows = &.{&cells.row},
        .apply = .{ .context = &cells, .apply = Cells.apply },
        .gpa = testing.allocator,
    };
    {
        var d: tui.testing.Driver(Table) = try .init(testing.allocator, table, .{});
        defer d.deinit();
        try testing.expect(!try wantsPaste(d.model()));
        try d.press("enter");
        try pasteKey(&d);
        // The column grew with the text.
        try d.expectFrameContains("│ xa b  │");
        try d.press("enter");
        try testing.expectEqualStrings("xa b", cells.row[0]);
    }
    cells.row[0] = "x";
    var tt: TreeTable = try .init(testing.allocator, table);
    _ = try tt.add(null, &cells.row, .{});
    tt.sync();
    var d: tui.testing.Driver(TreeTable) = try .init(testing.allocator, tt, .{});
    defer d.deinit();
    try testing.expect(!try wantsPaste(d.model()));
    try d.press("enter");
    try pasteKey(&d);
    try d.press("enter");
    try testing.expectEqualStrings("xa b", cells.row[0]);
}
