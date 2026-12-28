# A terminal program, a step at a time

This builds `browse`, which lists the files of a directory and shows the one you choose. On the
way it meets everything a program on the screen is made of: state, keys, drawing, work in the
background, several screens, and tests.

Every Zig snippet is in the starter that `termancy cli init --tui` writes or in
[`examples/browse/main.zig`](https://github.com/93ams/termancy/blob/master/examples/browse/main.zig),
the finished program; a test fails when one is not, so what you read compiles. A gap in a
snippet is a gap: the file has more there. You need Zig 0.17 and `termancy` on your PATH.

## 1. Something that runs

```sh
termancy cli init browse --tui
cd browse
zig build run
zig build test
```

That is a list to choose a drink from. Keep `termancy tui dev` open in another terminal: it runs
the program, and builds and starts it again when you save.

`src/App.zig` is the whole program, a **model**: a struct with what it knows, and two functions.

```zig
list: List = .{ .items = &.{ "espresso", "latte", "filter" } },
/// What enter was pressed on.
chosen: ?[]const u8 = null,
```

`update` is called with each thing that happens, a **message**, and changes the model:

```zig
pub fn update(app: *App, msg: tui.Msg) tui.Cmd {
    const action = switch (msg) {
        .key => |key| keys.match(key),
        else => null,
    } orelse return app.list.update(msg);
    if (action == .choose) app.chosen = app.list.current();
    return .quit;
}
```

What it returns is a **command**, something for the program to do: `.none`, `.quit`, a timer,
work in the background. `view` then writes what the screen looks like now:

```zig
pub fn view(app: *const App, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try tui.Style.paint(.{ .bold = true }, w, "What would you like?");
    try w.writeAll("\n\n");
    try app.list.view(w);
    try w.writeAll("\n\n");
    try keys.writeHelp(w, .{});
}
```

It writes all of it, every time: `tui` compares it with what is on the screen and sends the
difference. `view` never changes the model (it gets a `*const`), and `update` never draws.

The list is a **component**, a model too: yours hands it the messages it has no use for, and
calls its `view` where the list goes. Its source is `src/ui/list.zig`, to change as you like.

## 2. Keys

A `tui.Keymap` says which keys do what, once, for `update` and for the line of help:

```zig
const Action = enum { choose, quit };
const keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"enter"}, .action = .choose, .help = "choose" },
    .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
} };
```

`keys.match(key)` is the action, or null for a key that is not there, which goes on to the list.
Try it: give `choose` a second key, `"space"`, and see the help line change with it.

## 3. A test

The starter's test presses keys on a screen in memory, with no terminal and no waiting:

```zig
test "enter chooses the highlighted item" {
    var driver: tui.testing.Driver(App) = try .init(std.testing.allocator, .{}, .{});
    defer driver.deinit();
    try driver.expectFrameContains("What would you like?");
    try driver.press("down");
    try driver.press("enter");
    try std.testing.expect(driver.done());
    try std.testing.expectEqualStrings("latte", driver.model().chosen.?);
}
```

`driver.model()` is the model as it is now. `test/terminal.zig` has the other kind of test: it
starts the program that was built in a terminal of its own, so it covers `main` as well. Write
most tests with the driver, and one or two of those.

## 4. Work in the background

From here the program becomes the file browser. It needs one more component, for a file's text:

```sh
termancy tui add viewport
```

Put what follows in `src/main.zig`, in place of what is there, and delete `src/App.zig`; the
finished file is linked above. `test/terminal.zig` still waits for a drink: step 6 has its new test.

Reading a directory can take a while (a network share, a sleeping disk), and while `update` waits
for it the program does not answer. So the reading is done by `work`, on another thread, and what
it returns arrives as a message:

```zig
/// The files of a directory.
const Files = struct {
    gpa: std.mem.Allocator,
    path: [:0]const u8,
    /// Null until they are read.
    found: ?Message = null,
    list: List = .{ .items = &.{} },

    /// What `work` sends: the names, or why there are none.
    pub const Message = anyerror![][]const u8;
```

`start` is called once, when the program starts. It returns the command that has the work done:

```zig
    pub fn start(files: *Files) tui.Cmd {
        return .work(0, @intFromPtr(files.path.ptr));
    }

    /// Runs on another thread. It is not given the model, only `arg`: here, the path.
    pub fn work(io: std.Io, gpa: std.mem.Allocator, _: u32, arg: u64) Message {
        const path: [*:0]const u8 = @ptrFromInt(arg);
        return readNames(io, gpa, std.mem.span(path));
    }
```

`work` is not given the model on purpose: `update` may be changing it at that moment. What the
work needs goes in `arg`, a number of 64 bits: an index, an id, or as here, a pointer. (The 0 is
an id, for a model that has several kinds of work and tells them apart.)

A model with messages of its own takes `tui.Message(Message)`, and gets them as `.app`. `base()`
is the message without them, as components take it:

```zig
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
```

Somebody must free the names. Those that arrived are the model's, in its `deinit`. Those that
did not, since the program ended first, are given to `dropped`:

```zig
    /// Frees a message that nobody will receive, as the program has ended.
    pub fn dropped(gpa: std.mem.Allocator, message: Message) void {
        const names = message catch return;
        for (names) |name| gpa.free(name);
        gpa.free(names);
    }

    pub fn deinit(files: *Files) void {
        if (files.found) |found| dropped(files.gpa, found);
    }
```

`view` has three things to show: that it is reading, the files, and what went wrong.

```zig
        if (files.found) |found| {
            if (found) |names| {
                if (names.len == 0) try w.writeAll("no files here");
                try files.list.view(w);
            } else |err| try w.print("cannot be read: {t}", .{err});
        } else try w.writeAll("reading...");
```

## 5. A second screen

A program of several screens is a `tui.Stack` of them. The one on top is drawn and has the keys;
the others wait below it.

```zig
/// The screens there are. The one on top is drawn and has the keys.
const Screen = union(enum) { files: Files, file: File };
const App = tui.Stack(Screen);
```

Each screen is a model like any other. One that opens others has a third parameter in its
`update`, the stack, and pushes a screen onto it:

```zig
    fn open(files: *Files, app: *App) !void {
        const name = files.list.current() orelse return;
        const path = try std.fs.path.joinZ(files.gpa, &.{ files.path, name });
        errdefer files.gpa.free(path);
        try app.push(.{ .file = .{ .gpa = files.gpa, .path = path } });
    }
```

`File` reads its file as `Files` reads its directory, with one difference. It can be closed while
the file is still being read, and its path is freed with it, so the job gets a copy to free:

```zig
    pub fn start(file: *File) tui.Cmd {
        // This screen may be closed, and its path freed, before the file is read: the job
        // gets a copy of its own.
        const path = file.gpa.dupeSentinel(u8, file.path, 0) catch return .none;
        return .work(0, @intFromPtr(path.ptr));
    }

    pub fn work(io: std.Io, gpa: std.mem.Allocator, _: u32, arg: u64) Message {
        const path = std.mem.span(@as([*:0]const u8, @ptrFromInt(arg)));
        defer gpa.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    }

    /// Frees the `arg` of a job that never began.
    pub fn unstarted(gpa: std.mem.Allocator, _: u32, arg: u64) void {
        gpa.free(std.mem.span(@as([*:0]const u8, @ptrFromInt(arg))));
    }
```

`.quit` ends the screen that returns it, and shows the one below. The program ends when the last
screen does.

```zig
            // Ends this screen, not the program.
            .key => |key| if (key.matches("esc") or key.matches("q")) return .quit,
            // The title takes two rows.
            .resize => |size| file.page.height = @max(size.height, 3) - 2,
```

`.resize` comes to each screen when it opens, and whenever the terminal's size changes.

`main` makes the stack with its first screen, and runs it:

```zig
    var app: App = try .init(ctx.gpa, .{ .files = .{
        .gpa = ctx.gpa,
        .path = try ctx.arena.dupeSentinel(u8, path, 0),
    } });
    defer app.deinit();
```

## 6. Tests for all of it

The driver does the background work at once, so a test never waits:

```zig
    try driver.press("down");
    try driver.press("enter");
    try driver.expectFrameContains("the second file");
    try driver.press("esc");
    try driver.expectFrameContains("> two.txt");
```

The files it finds are in the repository, in `examples/browse/sample`; make a directory of two
small files for yours. The errors are as easy to reach as the rest:

```zig
test "a directory that is not there" {
    const gpa = testing.allocator;
    const app: App = try .init(gpa, .{ .files = .{ .gpa = gpa, .path = "no/such" } });
    var driver: tui.testing.Driver(App) = try .init(gpa, app, .{});
    defer driver.deinit();
    try driver.expectFrameContains("cannot be read: FileNotFound");
```

And `monkey` presses keys at random, hundreds of them, to find the crash or the leak you did not
think of. When it does, it prints the keys that did it:

```zig
fn browse(gpa: std.mem.Allocator) !App {
    return .init(gpa, .{ .files = .{ .gpa = gpa, .path = "examples/browse/sample" } });
}

test "nothing pressed breaks it, or leaks" {
    try tui.testing.monkey(App, browse, .{ .steps = 500 });
}
```

Last, the built program in a real terminal, in `test/terminal.zig`. In your project the program
is `built.exe`, as the starter has it:

```zig
test "a file is read" {
    const app: *Terminal = try .start(&.{ built.browse, "examples/browse/sample" }, .{});
    defer app.deinit();
    try app.waitFor("one.txt");
    try app.press("enter");
    try app.waitFor("the first file");
```

## Where to go next

- `termancy tui list` shows the components there are, `termancy tui add <name>` copies one in.
- [`tui`](tui.md) has every command, message, and hook; the [cookbook](cookbook.md) has recipes.
- [Troubleshooting](troubleshooting.md), for when it does not compile, draw, or end.
