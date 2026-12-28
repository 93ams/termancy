//! A file browser: the program that `docs/tui-tutorial.md` builds a step at a time. It lists a
//! directory's files, read in the background, and shows the one chosen on a second screen.
//!
//!     zig build examples
//!     zig-out/bin/browse src

const std = @import("std");
const cli = @import("cli");
const tui = @import("tui");
// `termancy tui add list viewport` copied them into src/ui.
const List = @import("ui/list.zig");
const Viewport = @import("ui/viewport.zig");

/// The screens there are. The one on top is drawn and has the keys.
const Screen = union(enum) { files: Files, file: File };
const App = tui.Stack(Screen);

/// The files of a directory.
const Files = struct {
    gpa: std.mem.Allocator,
    path: [:0]const u8,
    /// Null until they are read.
    found: ?Message = null,
    list: List = .{ .items = &.{} },

    /// What `work` sends: the names, or why there are none.
    pub const Message = anyerror![][]const u8;

    const Action = enum { open, reload, quit };
    const keys: tui.Keymap(Action) = .{ .bindings = &.{
        .{ .keys = &.{"enter"}, .action = .open, .help = "open" },
        .{ .keys = &.{"r"}, .action = .reload, .help = "reload" },
        .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
    } };

    /// Called once, when the program starts.
    pub fn start(files: *Files) tui.Cmd {
        return .work(0, @intFromPtr(files.path.ptr));
    }

    /// Runs on another thread. It is not given the model, only `arg`: here, the path.
    pub fn work(gpa: std.mem.Allocator, io: std.Io, _: u32, arg: u64) Message {
        const path: [*:0]const u8 = @ptrFromInt(arg);
        return readNames(gpa, io, std.mem.span(path));
    }

    /// Frees a message that nobody will receive, as the program has ended.
    pub fn dropped(gpa: std.mem.Allocator, message: Message) void {
        const names = message catch return;
        for (names) |name| gpa.free(name);
        gpa.free(names);
    }

    pub fn deinit(files: *Files) void {
        if (files.found) |found| dropped(files.gpa, found);
    }

    pub fn update(files: *Files, msg: tui.Message(Message), app: *App) tui.Cmd {
        const action = switch (msg) {
            .app => |found| {
                files.deinit();
                files.found = found;
                files.list.setItems(found catch &.{});
                return .none;
            },
            .key => |key| keys.match(key),
            else => null,
        } orelse return files.list.update(msg.base().?);
        switch (action) {
            .open => files.open(app) catch return .none,
            .reload => return files.start(),
            .quit => return .quit,
        }
        return .none;
    }

    fn open(files: *Files, app: *App) !void {
        const name = files.list.current() orelse return;
        const path = try std.fs.path.joinZ(files.gpa, &.{ files.path, name });
        errdefer files.gpa.free(path);
        try app.push(.{ .file = .{ .gpa = files.gpa, .path = path } });
    }

    pub fn useTheme(files: *Files, theme: tui.Theme) void {
        files.list.useTheme(theme);
    }

    pub fn view(files: *const Files, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try tui.Style.paint(.{ .bold = true }, w, files.path);
        try w.writeAll("\n\n");
        if (files.found) |found| {
            if (found) |names| {
                if (names.len == 0) try w.writeAll("no files here");
                try files.list.view(w);
            } else |err| try w.print("cannot be read: {t}", .{err});
        } else try w.writeAll("reading...");
        try w.writeAll("\n\n");
        try keys.writeHelp(w, .{ .width = files.list.width });
    }
};

/// The names of the files in the directory at `path`, in order; the caller owns them.
fn readNames(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![][]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try names.ensureUnusedCapacity(gpa, 1);
        names.appendAssumeCapacity(try gpa.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    return names.toOwnedSlice(gpa);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// One file, to read.
const File = struct {
    gpa: std.mem.Allocator,
    /// Owned.
    path: [:0]const u8,
    text: ?Message = null,
    page: Viewport = .{ .content = "reading...", .scrollbar = true },

    pub const Message = anyerror![]const u8;

    pub fn start(file: *File) tui.Cmd {
        // This screen may be closed, and its path freed, before the file is read: the job
        // gets a copy of its own.
        const path = file.gpa.dupeSentinel(u8, file.path, 0) catch return .none;
        return .work(0, @intFromPtr(path.ptr));
    }

    pub fn work(gpa: std.mem.Allocator, io: std.Io, _: u32, arg: u64) Message {
        const path = std.mem.span(@as([*:0]const u8, @ptrFromInt(arg)));
        defer gpa.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    }

    /// Frees the `arg` of a job that never began.
    pub fn unstarted(gpa: std.mem.Allocator, _: u32, arg: u64) void {
        gpa.free(std.mem.span(@as([*:0]const u8, @ptrFromInt(arg))));
    }

    pub fn dropped(gpa: std.mem.Allocator, message: Message) void {
        gpa.free(message catch return);
    }

    pub fn deinit(file: *File) void {
        file.gpa.free(file.path);
        if (file.text) |text| dropped(file.gpa, text);
    }

    pub fn update(file: *File, msg: tui.Message(Message)) tui.Cmd {
        switch (msg) {
            .app => |text| {
                file.text = text;
                file.page.setContent(text catch |err| @errorName(err));
                return .none;
            },
            // Ends this screen, not the program.
            .key => |key| if (key.matches("esc") or key.matches("q")) return .quit,
            // The title takes two rows.
            .resize => |size| file.page.height = @max(size.height, 3) - 2,
            else => {},
        }
        return file.page.update(msg.base().?);
    }

    pub fn view(file: *const File, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try tui.Style.paint(.{ .bold = true }, w, file.path);
        try w.writeAll("\n\n");
        try file.page.view(w);
    }
};

const root = cli.command(.{
    .name = "browse",
    .summary = "Read the files of a directory",
    .args = .{ .max = 1, .usage = "[directory]" },
    .run = run,
});

fn run(ctx: *cli.Context) !void {
    const path = if (ctx.args.len > 0) ctx.args[0] else ".";
    var app: App = try .init(ctx.gpa, .{ .files = .{
        .gpa = ctx.gpa,
        .path = try ctx.arena.dupeSentinel(u8, path, 0),
    } });
    defer app.deinit();
    const status = tui.run(ctx.gpa, ctx.io, &app, .{
        .environ = ctx.environ,
        .program = .{ .theme = .charm, .alt_screen = true },
    }) catch |err| switch (err) {
        error.NotATerminal => return ctx.fail("this needs a terminal", .{}),
        else => return err,
    };
    if (status != 0) return ctx.exit(status);
}

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root, .completion_command = false };
    return app.run(init);
}

const testing = std.testing;

test "a file is opened, read, and closed" {
    const gpa = testing.allocator;
    const app: App = try .init(gpa, .{ .files = .{ .gpa = gpa, .path = "examples/browse/sample" } });
    var driver: tui.testing.Driver(App) = try .init(gpa, app, .{ .program = .{
        .size = .{ .width = 40, .height = 5 },
    } });
    defer driver.deinit();
    try driver.expectFrame(
        \\examples/browse/sample
        \\
        \\> one.txt
        \\  two.txt
        \\
        \\enter open • r reload • q/esc quit
    );
    try driver.press("down");
    try driver.press("enter");
    try driver.expectFrameContains("the second file");
    try driver.press("esc");
    try driver.expectFrameContains("> two.txt");
    try driver.press("q");
    try testing.expect(driver.done());
}

test "a directory that is not there" {
    const gpa = testing.allocator;
    const app: App = try .init(gpa, .{ .files = .{ .gpa = gpa, .path = "no/such" } });
    var driver: tui.testing.Driver(App) = try .init(gpa, app, .{});
    defer driver.deinit();
    try driver.expectFrameContains("cannot be read: FileNotFound");
    try driver.press("enter"); // nothing to open
    try testing.expect(!driver.done());
}

fn browse(gpa: std.mem.Allocator) !App {
    return .init(gpa, .{ .files = .{ .gpa = gpa, .path = "examples/browse/sample" } });
}

test "nothing pressed breaks it, or leaks" {
    try tui.testing.monkey(App, browse, .{ .steps = 500 });
}
