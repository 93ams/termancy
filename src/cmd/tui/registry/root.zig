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
pub const Markdown = @import("markdown.zig");
pub const Toast = @import("toast.zig");
pub const palette = @import("palette.zig");
pub const Image = @import("image.zig");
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
    .{ .name = "colorpicker.zig", .source = @embedFile("colorpicker.zig") },
    .{ .name = "confirm.zig", .source = @embedFile("confirm.zig") },
    .{ .name = "datepicker.zig", .source = @embedFile("datepicker.zig") },
    .{ .name = "devtools.zig", .source = @embedFile("devtools.zig") },
    .{ .name = "diffview.zig", .source = @embedFile("diffview.zig") },
    .{ .name = "editor.zig", .source = @embedFile("editor.zig") },
    .{ .name = "filepicker.zig", .source = @embedFile("filepicker.zig") },
    .{ .name = "filter.zig", .source = @embedFile("filter.zig") },
    .{ .name = "form.zig", .source = @embedFile("form.zig") },
    .{ .name = "help.zig", .source = @embedFile("help.zig") },
    .{ .name = "hints.zig", .source = @embedFile("hints.zig") },
    .{ .name = "image.zig", .source = @embedFile("image.zig") },
    .{ .name = "input.zig", .source = @embedFile("input.zig") },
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
    std.testing.refAllDecls(@import("colorpicker.zig"));
    std.testing.refAllDecls(@import("confirm.zig"));
    std.testing.refAllDecls(@import("datepicker.zig"));
    std.testing.refAllDecls(@import("devtools.zig"));
    std.testing.refAllDecls(@import("diffview.zig"));
    std.testing.refAllDecls(@import("editor.zig"));
    std.testing.refAllDecls(@import("filepicker.zig"));
    std.testing.refAllDecls(@import("filter.zig"));
    std.testing.refAllDecls(@import("form.zig"));
    std.testing.refAllDecls(@import("help.zig"));
    std.testing.refAllDecls(@import("hints.zig"));
    std.testing.refAllDecls(@import("image.zig"));
    std.testing.refAllDecls(@import("input.zig"));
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
        @import("hints.zig"),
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
                else => return .none,
            };
            const event = if (m.search.open)
                m.search.handleKey(key, &m.host, .{ .item = m.host.cursor })
            else if (key.matches("/")) open: {
                m.search.openFind();
                break :open .none;
            } else if (key.matches("n"))
                m.search.go(.forward, .{ .item = m.host.cursor })
            else
                return m.host.update(msg);
            if (event == .moved) m.host.moveTo(m.search.currentMatch().?.item);
            return .none;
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
