//! Each registry component on sample data: what `termancy ui demo` runs, and `termancy tui
//! dev <component>` with a project's own copy of the component.
//!
//! A function per component, named as the registry names it, taking the component's file (so
//! that a project's copy works as the registry's does) and a stage to run on:
//!
//! - `gpa`, `io`, `arena`: what they are elsewhere;
//! - `show(Model, *Model, tui.Options) !void`: runs the model, or draws its first frame;
//! - `say([]const u8) !void`: a line of help before it;
//! - `result([]const u8) !void`: a line for standard output, what was entered.
//!
//! This file is copied into a project's `.zig-cache` to be built there, so it imports only
//! `std` and `tui`.

const std = @import("std");
const tui = @import("tui");

const inline_options: tui.Options = .{ .clear_on_quit = true };

/// `Inner` plus q and esc to quit and a line saying so, for components that never end.
fn Quittable(comptime Inner: type) type {
    return struct {
        inner: Inner,
        keys: []const u8 = "q to quit",

        const Self = @This();
        pub const Message = if (@hasDecl(Inner, "Message")) Inner.Message else void;

        pub fn start(q: *Self) tui.Cmd {
            return if (@hasDecl(Inner, "start")) q.inner.start() else .none;
        }

        pub fn update(q: *Self, msg: tui.Message(Message)) tui.Cmd {
            if (msg == .key and (msg.key.matches("q") or msg.key.matches("esc"))) return .quit;
            return q.inner.update(msg);
        }

        pub fn view(q: *const Self, w: *std.Io.Writer) anyerror!void {
            try q.inner.view(w);
            try w.writeAll("\n\n");
            try hint.paint(w, q.keys);
        }
    };
}

const hint: tui.Style = .{ .fg = .{ .indexed = 240 } };

/// A view drawn by a function, for the components that are functions.
const Static = struct {
    draw: *const fn (w: *std.Io.Writer) std.Io.Writer.Error!void,

    pub fn update(_: *Static, _: tui.Msg) tui.Cmd {
        return .none;
    }

    pub fn view(s: *const Static, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try s.draw(w);
    }
};

const fruits: []const []const u8 = &.{
    "apple", "banana",      "cherry", "damson", "elderberry", "fig",
    "grape", "huckleberry", "kiwi",   "lemon",  "mango",      "nectarine",
};

const story =
    \\The tui library draws a model's view on the terminal and sends it every key, mouse
    \\event, and resize as a message; the model answers with commands: quit, set a timer,
    \\run some work in the background, or lend the terminal to an editor.
    \\
    \\Components are not part of the library. termancy tui add copies their source into your
    \\project, where they are yours to change; termancy tui diff shows what upstream changed
    \\since.
    \\
    \\Every frame rewrites only the lines that changed, inside a synchronized update.
;

pub fn chart(comptime component: type, r: anytype) !void {
    var model: Quittable(Static) = .{
        .inner = .{
            .draw = struct {
                fn draw(w: *std.Io.Writer) std.Io.Writer.Error!void {
                    try w.writeAll("requests  ");
                    try component.sparkline(w, &.{ 3, 5, 4, 8, 12, 9, 14, 11, 7, 10, 15, 13 }, .{});
                    try w.writeAll("\n\n");
                    try component.bars(w, &.{
                        .{ .label = "zig", .value = 42 },
                        .{ .label = "rust", .value = 35.5 },
                        .{ .label = "go", .value = 27 },
                        .{ .label = "c", .value = 12.25 },
                    }, .{ .width = 30 });
                    try w.writeAll("\n\n");
                    var memory: [4096]u8 = undefined;
                    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
                    component.plot(w, fixed.allocator(), &.{
                        .{ .name = "p50", .ys = &.{ 12, 14, 13, 18, 22, 19, 25, 24, 21, 27 } },
                        .{ .name = "p99", .ys = &.{ 30, 34, 31, 45, 52, 47, 60, 55, 49, 66 } },
                    }, .{ .width = 40, .height = 6, .color = .ansi256 }) catch |err| switch (err) {
                        error.OutOfMemory => unreachable, // a 40×6 grid needs 720 bytes
                        error.WriteFailed => return error.WriteFailed,
                    };
                }
            }.draw,
        },
    };
    try r.show(@TypeOf(model), &model, .{});
}

pub fn confirm(comptime Confirm: type, r: anytype) !void {
    var model: Confirm = .{ .prompt = "Deploy to production?" };
    try r.show(Confirm, &model, inline_options);
}

pub fn filepicker(comptime FilePicker: type, r: anytype) !void {
    var model: FilePicker = try .init(r.gpa, r.io, ".", .{});
    defer model.deinit();
    model.height = 8;
    try r.show(FilePicker, &model, inline_options);
}

pub fn combobox(comptime Combobox: type, r: anytype) !void {
    var model: Combobox = try .init(r.gpa, fruits);
    defer model.deinit();
    model.open = true;
    try r.show(Combobox, &model, inline_options);
}

pub fn filter(comptime Filter: type, r: anytype) !void {
    var model: Filter = try .init(r.gpa, fruits);
    defer model.deinit();
    try r.show(Filter, &model, inline_options);
}

pub fn form(comptime Form: type, r: anytype) !void {
    const gpa = r.gpa;
    var fields = [_]Form.Field{
        .{
            .label = "Name",
            .kind = .{ .input = .{ .gpa = gpa, .placeholder = "Ada" } },
            .required = true,
        },
        .{
            .label = "Email",
            .description = "We never share it.",
            .kind = .{ .input = .{ .gpa = gpa } },
        },
        .{ .label = "Plan", .kind = .{ .choice = .{ .options = &.{ "free", "pro", "team" } } } },
        .{ .label = "Password", .kind = .{ .input = .{ .gpa = gpa, .password = true } } },
    };
    defer for (&fields) |*field| field.deinit();
    var model: Form = .{ .fields = &fields };
    try r.show(Form, &model, inline_options);
}

/// A chat with an answer that arrives a few characters at a time, to whatever is asked.
fn ChatDemo(comptime Chat: type) type {
    return struct {
        chat: Chat,
        /// The message being written, and how much of `answer` it has.
        open: ?usize = null,
        written: usize = 0,

        const Self = @This();

        const answer =
            \\Here is **what I know**:
            \\
            \\1. text arrives in *pieces*, split anywhere
            \\2. what is finished is not drawn again
            \\
            \\```zig
            \\const answer = 42; // highlighted as it comes
            \\```
            \\
            \\Scroll up while I write: the view stays where you are, until its end.
        ;
        const tick: tui.Cmd = .tick(.fromMilliseconds(30), 1);

        pub fn update(d: *Self, msg: tui.Msg) tui.Cmd {
            if (msg == .tick) {
                const i = d.open orelse return .none;
                const to = @min(answer.len, d.written + 5);
                d.chat.append(i, answer[d.written..to]) catch return .quit;
                d.written = to;
                if (to < answer.len) return tick;
                d.chat.finish(i);
                d.open = null;
                return .none;
            }
            const cmd = d.chat.update(msg);
            if (d.chat.takeSent() == null or d.open != null) return cmd;
            d.open = d.chat.begin(.assistant, .markdown) catch return .quit;
            d.written = 0;
            return tick;
        }

        pub fn clipboard(d: *const @This(), w: *std.Io.Writer) !void {
            try d.chat.clipboard(w);
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            try d.chat.view(w);
        }
    };
}

pub fn chat(comptime Chat: type, r: anytype) !void {
    var model: ChatDemo(Chat) = .{ .chat = .init(r.gpa) };
    defer model.chat.deinit();
    try model.chat.add(.system, .plain, "Enter sends, tab goes to the messages, ctrl+d quits.");
    try model.chat.add(.user, .plain, "What can you do?");
    try model.chat.add(.assistant, .markdown, "Ask me **anything**; the answer never changes.");
    try r.show(ChatDemo(Chat), &model, .{ .alt_screen = true, .mouse = true, .selection = .{} });
}

/// A line that counts, with its keys on another: ? shows all of them.
fn HelpDemo(comptime Help: type) type {
    return struct {
        help: Help.Help(Action) = .{ .keymap = .{ .bindings = &.{
            .{ .keys = &.{ "up", "k" }, .action = .up, .help = "add one" },
            .{ .keys = &.{ "down", "j" }, .action = .down, .help = "take one" },
            .{ .keys = &.{"0"}, .action = .reset, .help = "start over", .column = 1 },
            .{ .keys = &.{"?"}, .action = .help, .help = "all the keys", .column = 1 },
            .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit", .column = 1 },
        } } },
        count: i64 = 0,

        const Self = @This();

        const Action = enum { up, down, reset, help, quit };

        pub fn update(d: *Self, msg: tui.Msg) tui.Cmd {
            if (msg == .key) if (d.help.keymap.match(msg.key)) |action| switch (action) {
                .up => d.count += 1,
                .down => d.count -= 1,
                .reset => d.count = 0,
                .help => {}, // the component's own
                .quit => return .quit,
            };
            return d.help.update(msg);
        }

        pub fn view(d: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("count: {d}\n\n", .{d.count});
            try d.help.view(w);
        }
    };
}

pub fn help(comptime Help: type, r: anytype) !void {
    var model: HelpDemo(Help) = .{};
    try r.show(HelpDemo(Help), &model, inline_options);
}

pub fn input(comptime Input: type, r: anytype) !void {
    var model: Input = .{
        .gpa = r.gpa,
        .prompt = "Name: ",
        .placeholder = "Ada Lovelace",
    };
    defer model.deinit();
    try r.show(Input, &model, inline_options);
}

pub fn jsonview(comptime JsonView: type, r: anytype) !void {
    const document = try std.json.parseFromSliceLeaky(std.json.Value, r.arena,
        \\{"name": "termancy", "private": false, "servers": [
        \\  {"host": "a.example", "port": 8080, "tags": ["eu", "blue"]},
        \\  {"host": "b.example", "port": 8081, "tags": []}],
        \\ "limits": {"cpu": 0.5, "memory": "512MiB", "disk": null}}
    , .{});
    var model: JsonView = try .init(r.gpa, &document);
    defer model.deinit();
    model.setAllOpen(true);
    try r.show(JsonView, &model, .{ .alt_screen = true, .mouse = true });
}

pub fn list(comptime List: type, r: anytype) !void {
    var model: Quittable(List) = .{ .inner = .{ .items = fruits, .height = 6 } };
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn markdown(comptime Markdown: type, r: anytype) !void {
    var model: Markdown = .{ .gpa = r.gpa, .source =
        \\# Release notes
        \\
        \\Everything **passed**, and `zig build` is *fast*.
        \\
        \\- one
        \\- [x] two
        \\
        \\> Quoted, with a [link](https://ziglang.org).
        \\
        \\```zig
        \\const std = @import("std");
        \\```
    };
    defer model.deinit();
    try r.show(@TypeOf(model), &model, .{ .alt_screen = true });
}

pub fn multiprogress(comptime MultiProgress: type, r: anytype) !void {
    const zero: std.Io.Timestamp = .zero;
    var tasks = [_]MultiProgress.Task{
        .{ .label = "download", .bar = .{ .total = 100, .width = 30 } },
        .{ .label = "verify", .bar = .{ .total = 100, .width = 30 } },
        .{ .label = "install", .bar = .{ .total = 100, .width = 30 } },
    };
    tasks[0].bar.set(100, zero);
    tasks[1].bar.set(64, zero);
    tasks[2].bar.set(12, zero);
    var model: Quittable(MultiProgress) = .{ .inner = .{ .tasks = &tasks } };
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn multiselect(comptime MultiSelect: type, r: anytype) !void {
    var model: MultiSelect = try .init(r.gpa, .{ .items = fruits, .height = 6 });
    defer model.deinit();
    try r.show(MultiSelect, &model, inline_options);
}

pub fn pager(comptime Pager: type, r: anytype) !void {
    var model: Pager = try .init(r.gpa, story);
    defer model.deinit();
    try r.show(Pager, &model, .{ .alt_screen = true });
}

/// The items of one page over the dots.
fn PagesDemo(comptime Paginator: type) type {
    return struct {
        pages: Paginator,

        const Self = @This();

        pub fn update(d: *Self, msg: tui.Msg) tui.Cmd {
            return d.pages.update(msg);
        }

        pub fn view(d: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const range = d.pages.bounds(fruits.len);
            // The rows of a whole page, so that the dots stay where they are.
            for (range.start..range.start + d.pages.per_page) |i| {
                if (i < range.end) try w.writeAll(fruits[i]);
                try w.writeByte('\n');
            }
            try w.writeByte('\n');
            try d.pages.view(w);
        }
    };
}

pub fn paginator(comptime Paginator: type, r: anytype) !void {
    var model: Quittable(PagesDemo(Paginator)) = .{
        .inner = .{ .pages = .{ .per_page = 5 } },
        .keys = "left and right turn the page, q to quit",
    };
    model.inner.pages.setTotal(fruits.len);
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn progress(comptime Progress: type, r: anytype) !void {
    var model: Quittable(Progress) = .{ .inner = .{ .total = 100, .show_eta = false } };
    model.inner.set(42, .zero);
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn select(comptime Select: type, r: anytype) !void {
    var model: Select = .{
        .header = "Pick a fruit",
        .list = .{ .items = fruits, .height = 6 },
    };
    try r.show(Select, &model, inline_options);
}

const shell_words: []const []const u8 = &.{ "get", "keys", "set", "show" };

/// The words the line's last one begins.
fn completeWord(_: *anyopaque, arena: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    const start = if (std.mem.lastIndexOfScalar(u8, line, ' ')) |space| space + 1 else 0;
    var found: std.ArrayList([]const u8) = .empty;
    for (shell_words) |word| {
        if (std.mem.startsWith(u8, word, line[start..])) try found.append(arena, word);
    }
    return found.items;
}

/// One line, printed when it is entered.
pub fn shell(comptime Shell: type, r: anytype) !void {
    try r.say("up for earlier lines, tab completes get, keys, set, show");
    var model: Shell = .{
        .input = .{ .gpa = r.gpa, .prompt = "app> " },
        .history = &.{ "keys", "get port", "set port 8080" },
        .completer = .{ .context = r, .function = completeWord },
    };
    defer model.deinit();
    try r.show(Shell, &model, inline_options);
    if (model.status == .submitted) try r.result(model.value());
}

pub fn spinner(comptime Spinner: type, r: anytype) !void {
    var model: Quittable(Spinner) = .{ .inner = .{ .title = "Fetching the index..." } };
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn stopwatch(comptime Stopwatch: type, r: anytype) !void {
    var model: Quittable(Stopwatch) = .{
        .inner = .{ .interval = .fromMilliseconds(100) },
        .keys = "space to stop and start, r to reset, q to quit",
    };
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn table(comptime Table: type, r: anytype) !void {
    var model: Table = .{
        .columns = &.{ .{ .title = "Language" }, .{ .title = "Year", .@"align" = .end } },
        .rows = &.{
            &.{ "Zig", "2016" }, &.{ "Rust", "2010" },
            &.{ "Go", "2009" },  &.{ "C", "1972" },
        },
    };
    try r.show(Table, &model, inline_options);
}

pub fn tabs(comptime Tabs: type, r: anytype) !void {
    var model: Quittable(Tabs) = .{ .inner = .{
        .titles = &.{ "Overview", "Details", "Help" },
        .contents = &.{
            "Everything is fine.",
            "Left and right switch tabs.",
            "q quits.",
        },
    } };
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn textarea(comptime Textarea: type, r: anytype) !void {
    var model: Textarea = .{
        .gpa = r.gpa,
        .placeholder = "Tell us more",
        .height = 5,
        .searchable = true,
    };
    defer model.deinit();
    try r.show(Textarea, &model, inline_options);
}

pub fn editor(comptime Editor: type, r: anytype) !void {
    var model: Editor = .init(r.gpa);
    defer model.deinit();
    model.fit = true;
    model.setSyntax(.{ .language = tui.term.highlight.language("zig").? });
    try model.setValue(
        \\const std = @import("std");
        \\
        \\/// Says hello to everyone named.
        \\pub fn main() void {
        \\    const unused = 42;
        \\    for ([_][]const u8{ "Ada", "Grace" }) |name| {
        \\        std.debug.print("hello, {s}\n", .{name});
        \\    }
        \\}
        \\
    );
    model.diagnostics = &.{
        .{ .line = 4, .severity = .warning, .message = "unused local constant" },
    };
    model.area.cursor = 0;
    model.refresh();
    try r.show(Editor, &model, .{ .alt_screen = true });
}

pub fn timer(comptime Timer: type, r: anytype) !void {
    var model: Quittable(Timer) = .{
        .inner = .{ .timeout = .fromSeconds(5) },
        .keys = "space to stop and start, q to quit; it ends by itself at 0",
    };
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn tree(comptime Tree: type, r: anytype) !void {
    var lib = [_]Tree.Node{ .{ .label = "Program.zig" }, .{ .label = "Style.zig" } };
    var src = [_]Tree.Node{
        .{ .label = "tui", .children = &lib, .expanded = true },
        .{ .label = "main.zig" },
    };
    var roots = [_]Tree.Node{
        .{ .label = "src", .children = &src, .expanded = true },
        .{ .label = "build.zig" },
        .{ .label = "README.md" },
    };
    var model: Quittable(Tree) = .{ .inner = .{ .roots = &roots } };
    try r.show(@TypeOf(model), &model, inline_options);
}

pub fn viewport(comptime Viewport: type, r: anytype) !void {
    var model: Quittable(Viewport) = .{ .inner = .{ .content = story, .height = 6 } };
    try r.show(@TypeOf(model), &model, inline_options);
}
pub fn calendar(comptime Calendar: type, r: anytype) !void {
    var model: Calendar = .init(.{ .year = 2025, .month = 3, .day = 14 });
    model.today = .{ .year = 2025, .month = 3, .day = 12 };
    model.marked = &.{
        .{ .year = 2025, .month = 3, .day = 4 },
        .{ .year = 2025, .month = 4, .day = 1 },
    };
    model.ranges = &.{.{
        .from = .{ .year = 2025, .month = 3, .day = 18 },
        .to = .{ .year = 2025, .month = 3, .day = 24 },
    }};
    try r.show(Calendar, &model, inline_options);
}

pub fn colorpicker(comptime ColorPicker: type, r: anytype) !void {
    var model: ColorPicker = .{ .header = "Accent color" };
    try r.show(ColorPicker, &model, inline_options);
}

pub fn datepicker(comptime DatePicker: type, r: anytype) !void {
    var model: DatePicker = .init(.{ .year = 2025, .month = 3, .day = 14 });
    model.header = "Release on";
    try r.show(DatePicker, &model, inline_options);
}

pub fn diffview(comptime DiffView: type, r: anytype) !void {
    var model: DiffView = try .init(r.gpa,
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    const name = "world";
        \\    std.debug.print("hello, {s}\n", .{name});
        \\}
        \\
        \\fn unused() void {}
        \\
    ,
        \\const std = @import("std");
        \\
        \\pub fn main() !void {
        \\    const name = "termancy";
        \\    std.debug.print("hello, {s}\n", .{name});
        \\    try serve();
        \\}
        \\
    );
    defer model.deinit();
    model.old_name = "a/main.zig";
    model.new_name = "b/main.zig";
    try r.show(DiffView, &model, .{ .alt_screen = true });
}

pub fn logview(comptime LogView: type, r: anytype) !void {
    const lines: []const []const u8 = &.{
        "level=info msg=\"listening\" port=8080",
        "level=debug msg=\"cache warmed\" entries=512",
        "level=info msg=\"GET /\" status=200",
        "level=warn msg=\"slow query\" ms=812",
        "level=info msg=\"GET /cart\" status=200",
        "level=error msg=\"payment failed\" code=declined",
        "level=debug msg=\"retry\" attempt=2",
        "level=info msg=\"POST /pay\" status=201",
    };
    // A line arrives every so often, as from a file being followed.
    const Demo = struct {
        log: LogView,
        next: usize = 0,

        const tick: tui.Cmd = .tick(.fromMilliseconds(700), 1);

        pub fn start(_: *@This()) tui.Cmd {
            return tick;
        }

        pub fn update(d: *@This(), msg: tui.Msg) tui.Cmd {
            if (msg != .tick) return d.log.update(msg);
            d.log.appendCopy(lines[d.next % lines.len]) catch return .quit;
            d.next += 1;
            return tick;
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            try d.log.view(w);
        }
    };
    var model: Demo = .{ .log = .init(r.gpa) };
    defer model.log.deinit();
    for (lines[0..5]) |line| try model.log.appendCopy(line);
    model.next = 5;
    try r.show(Demo, &model, .{ .alt_screen = true });
}

pub fn palette(comptime component: type, r: anytype) !void {
    const Action = enum { open, save, find, theme, split, quit };
    const Palette = component.Palette(Action);
    var model: Palette = try .init(r.gpa, .{ .bindings = &.{
        .{ .keys = &.{"ctrl+o"}, .action = .open, .help = "Open a file" },
        .{ .keys = &.{"ctrl+s"}, .action = .save, .help = "Save the file" },
        .{ .keys = &.{"ctrl+f"}, .action = .find, .help = "Find in the file" },
        .{ .keys = &.{"ctrl+t"}, .action = .theme, .help = "Choose a theme" },
        .{ .keys = &.{"alt+s"}, .action = .split, .help = "Split the window" },
        .{ .keys = &.{"ctrl+q"}, .action = .quit, .help = "Quit" },
    } });
    defer model.deinit();
    try r.show(Palette, &model, inline_options);
}

pub fn settings(comptime Settings: type, r: anytype) !void {
    const saved = struct {
        fn save(_: ?*anyopaque, _: []const Settings.Change) ?Settings.Failure {
            return null;
        }
    };
    var model: Settings = try .init(r.gpa, &.{
        .{ .key = "server.host", .group = "server", .default = "localhost" },
        .{
            .key = "server.port",
            .group = "server",
            .kind = .number,
            .default = "8080",
            .help = "Where the shop listens",
        },
        .{ .key = "server.tls", .group = "server", .kind = .toggle, .default = "false" },
        .{
            .key = "log.level",
            .group = "log",
            .kind = .{ .choice = &.{ "debug", "info", "warn" } },
        },
        .{ .key = "log.token", .group = "log", .secret = true },
    }, &.{ null, "9090", "true", "info", null }, .{ .save = saved.save });
    defer model.deinit();
    try r.show(Settings, &model, inline_options);
}

pub fn split(comptime Split: type, r: anytype) !void {
    const Demo = struct {
        panes: Split = .{ .panes = &.{
            .{ .title = "Fruits", .size = .{ .length = 20 } },
            .{ .title = "Keys" },
        }, .reserved = 2 },

        pub fn update(d: *@This(), msg: tui.Msg) tui.Cmd {
            return d.panes.update(msg);
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            try d.panes.view(w, &.{
                "apple\nbanana\ncherry\ndamson\nelderberry",
                "tab moves the focus\nalt+shift+left and right,\nor the mouse, move the border",
            });
        }
    };
    var model: Quittable(Demo) = .{ .inner = .{} };
    try r.show(@TypeOf(model), &model, .{ .alt_screen = true, .mouse = true });
}

pub fn treetable(comptime TreeTable: type, r: anytype) !void {
    var model: TreeTable = try .init(r.gpa, .{
        .columns = &.{ .{ .title = "Name", .width = 22 }, .{ .title = "Size", .@"align" = .end } },
    });
    defer model.deinit();
    const src = try model.add(null, &.{ "src", "" }, .{ .expanded = true });
    const lib = try model.add(src, &.{ "tui", "" }, .{});
    _ = try model.add(lib, &.{ "Program.zig", "118 KB" }, .{});
    _ = try model.add(lib, &.{ "Theme.zig", "9 KB" }, .{});
    _ = try model.add(src, &.{ "main.zig", "4 KB" }, .{});
    _ = try model.add(null, &.{ "build.zig", "38 KB" }, .{});
    _ = try model.add(null, &.{ "README.md", "11 KB" }, .{});
    model.sync();
    try r.show(TreeTable, &model, inline_options);
}

pub fn image(comptime Image: type, r: anytype) !void {
    var picture: tui.term.image.Image = try .init(r.gpa, 96, 64);
    defer picture.deinit(r.gpa);
    // A sun over the sea.
    for (0..picture.height) |y| for (0..picture.width) |x| {
        const from_sun = std.math.hypot(
            @as(f32, @floatFromInt(x)) - 62,
            @as(f32, @floatFromInt(y)) - 30,
        );
        const down: u8 = @intCast(y * 3);
        picture.at(x, y).* = if (y > 42)
            .{ .r = 20, .g = 160 - down / 2, .b = 250 - down / 3 }
        else if (from_sun < 13)
            .{ .r = 255, .g = 214, .b = 90 }
        else
            .{ .r = 90 + down, .g = 60 + down / 2, .b = 140 };
    };
    const Demo = Quittable(struct {
        picture: Image,

        pub fn update(d: *@This(), msg: tui.Msg) tui.Cmd {
            return d.picture.update(msg);
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            try w.writeByte('\n');
            try d.picture.view(w);
        }
    });
    var model: Demo = .{
        .inner = .{ .picture = .{
            .gpa = r.gpa,
            .alt = "A sun over the sea",
            .columns = 34,
            .rows = 9,
            .protocol = if (r.still) .mosaic else tui.term.graphics.detect(r.environ),
        } },
        .keys = "f changes the fit, q to quit",
    };
    defer model.inner.picture.deinit();
    try model.inner.picture.set(&picture);
    try r.show(Demo, &model, .{ .alt_screen = true });
}

/// Three buttons to press with the keyboard or the mouse: something for the components that
/// work on another's screen.
const Buttons = struct {
    focus: tui.focus.Ring = .{ .count = labels.len },
    pressed: ?usize = null,
    size: tui.layout.Size = .{ .width = 64, .height = 16 },

    const labels = [_][]const u8{ " Build ", " Test ", " Release " };
    const zone = tui.zone.id("demo.buttons");

    pub fn update(b: *Buttons, msg: tui.Msg) tui.Cmd {
        switch (msg) {
            .key => |key| {
                if (key.matches("q") or key.matches("esc")) return .quit;
                if (key.matches("enter")) b.pressed = b.focus.index;
                _ = b.focus.handleKey(key);
            },
            .mouse => |mouse| if (mouse.action == .press) if (mouse.inZone(zone)) |hit| {
                b.focus.index = hit.index;
                b.pressed = hit.index;
            },
            .resize => |size| b.size = .{ .width = size.width, .height = size.height },
            else => {},
        }
        return .none;
    }

    pub fn view(b: *const Buttons, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('\n');
        for (labels, 0..) |label, i| {
            try w.writeAll("  ");
            const style: tui.Style = if (b.focus.is(i))
                .{ .fg = .{ .indexed = 230 }, .bg = .{ .indexed = 212 } }
            else
                .{ .fg = .{ .indexed = 252 }, .bg = .{ .indexed = 237 } };
            try tui.zone.begin(w, zone, @intCast(i));
            try style.paint(w, label);
            try tui.zone.end(w);
        }
        try w.writeAll("\n\n  ");
        if (b.pressed) |i| {
            try w.print("pressed{s}\n\n  ", .{std.mem.trimEnd(u8, labels[i], " ")});
        } else try w.writeAll("nothing pressed yet\n\n  ");
    }
};

const over_options: tui.Options = .{ .alt_screen = true, .mouse = true };

/// `Buttons` with a line saying what to press.
fn Hinted(comptime text: []const u8) type {
    return struct {
        buttons: Buttons = .{},
        /// Where `devtools` looks for the focused part.
        focus: tui.focus.Ring = .{ .count = Buttons.labels.len },

        pub fn update(h: *@This(), msg: tui.Msg) tui.Cmd {
            const cmd = h.buttons.update(msg);
            h.focus = h.buttons.focus;
            return cmd;
        }

        pub fn view(h: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try h.buttons.view(w);
            try hint.paint(w, text);
        }
    };
}

pub fn devtools(comptime DevTools: type, r: anytype) !void {
    const Demo = DevTools.Wrap(Hinted("f12 shows the panel, tab moves, q to quit"));
    var model: Demo = .{ .model = .{}, .tools = .{ .gpa = r.gpa } };
    defer model.deinit();
    try r.show(Demo, &model, over_options);
}

pub fn hints(comptime Hints: type, r: anytype) !void {
    const Demo = Hints.Wrap(Hinted("ctrl+space labels what can be clicked, q to quit"));
    var model: Demo = .{ .model = .{}, .hints = .{ .gpa = r.gpa } };
    defer model.deinit();
    if (r.still) _ = model.update(.{
        .key = .{ .code = .{ .char = ' ' }, .mods = .{ .ctrl = true } },
    });
    try r.show(Demo, &model, over_options);
}

pub fn menu(comptime Menu: type, r: anytype) !void {
    const Demo = struct {
        gpa: std.mem.Allocator,
        menu: Menu = .{ .items = items, .x = 6, .y = 2 },
        chosen: []const u8 = "nothing yet",
        size: tui.layout.Size = .{ .width = 64, .height = 16 },

        const items: []const Menu.Item = &.{
            .{ .label = "Copy", .shortcut = "ctrl+c" },
            .{ .label = "Paste", .disabled = true },
            .{ .label = "Rename", .shortcut = "f2" },
            .separator,
            .{ .label = "Delete" },
        };

        pub fn update(d: *@This(), msg: tui.Msg) tui.Cmd {
            switch (d.menu.handle(msg)) {
                .ignored => {},
                .chosen => |i| {
                    d.chosen = items[i].label;
                    return .none;
                },
                .consumed, .closed => return .none,
            }
            switch (msg) {
                .key => |key| if (key.matches("q") or key.matches("esc")) return .quit,
                .resize => |size| d.size = .{ .width = size.width, .height = size.height },
                else => {},
            }
            return .none;
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            var screen: std.Io.Writer.Allocating = .init(d.gpa);
            defer screen.deinit();
            try screen.writer.print("\n  chosen: {s}\n\n  ", .{d.chosen});
            try hint.paint(&screen.writer, "a right click or shift+f10 opens the menu, q to quit");
            try d.menu.over(w, screen.written(), d.size);
        }
    };
    var model: Demo = .{ .gpa = r.gpa };
    if (r.still) model.menu.openAt(6, 2);
    try r.show(Demo, &model, over_options);
}

pub fn search(comptime Search: type, r: anytype) !void {
    const Demo = struct {
        search: Search,

        pub fn searchItems(_: *const @This(), items: anytype) !void {
            for (fruits) |fruit| try items.add(fruit);
        }

        pub fn update(d: *@This(), msg: tui.Msg) tui.Cmd {
            const key = switch (msg) {
                .key => |key| key,
                .paste => |text| {
                    if (d.search.open) _ = d.search.paste(text, d, .{});
                    return .none;
                },
                else => return .none,
            };
            if (d.search.open) {
                if (d.search.wantsPaste(key)) return .paste;
                _ = d.search.handleKey(key, d, .{});
            } else if (key.matches("/")) {
                d.search.openFind();
            } else if (key.matches("n")) {
                _ = d.search.go(.forward, .{});
            } else if (key.matches("q") or key.matches("esc")) return .quit;
            return .none;
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            for (fruits, 0..) |fruit, i| {
                if (i > 0) try w.writeAll(if (i % 4 == 0) "\n" else "  ");
                try d.search.writeText(w, i, fruit, .{});
            }
            try w.writeAll("\n\n");
            if (d.search.open) return d.search.view(w);
            try hint.paint(w, "/ searches, n goes to the next match, q to quit  ");
            try d.search.writeCount(w);
        }
    };
    var model: Demo = .{ .search = .init(r.gpa) };
    defer model.search.deinit();
    try r.show(Demo, &model, inline_options);
}

pub fn toast(comptime Toast: type, r: anytype) !void {
    const Demo = struct {
        toasts: Toast,
        size: tui.layout.Size = .{ .width = 64, .height = 16 },

        pub fn update(d: *@This(), msg: tui.Msg) tui.Cmd {
            switch (msg) {
                .key => |key| {
                    if (key.matches("q") or key.matches("esc")) return .quit;
                    if (key.matches("s")) return d.push(.success, "Saved main.zig");
                    if (key.matches("w")) return d.push(.warning, "The disk is almost full");
                    if (key.matches("e")) return d.push(.@"error", "The connection was lost");
                },
                .resize => |size| d.size = .{ .width = size.width, .height = size.height },
                else => {},
            }
            return d.toasts.update(msg);
        }

        fn push(d: *@This(), level: Toast.Level, text: []const u8) tui.Cmd {
            return d.toasts.push(level, text) catch .quit;
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            var buffer: [256]u8 = undefined;
            var screen: std.Io.Writer = .fixed(&buffer);
            try screen.writeAll("\n  ");
            try hint.paint(&screen, "s, w, and e each send a notification, q to quit");
            try d.toasts.over(w, screen.buffered(), d.size);
        }
    };
    var model: Demo = .{ .toasts = .{ .gpa = r.gpa } };
    defer model.toasts.deinit();
    if (r.still) _ = model.push(.success, "Saved main.zig");
    try r.show(Demo, &model, .{ .alt_screen = true });
}

pub fn tooltip(comptime Tooltip: type, r: anytype) !void {
    const Demo = struct {
        gpa: std.mem.Allocator,
        inner: Hinted("rest the pointer on a button, q to quit") = .{},
        tip: Tooltip = .{ .zone = Buttons.zone },

        const notes = [_][]const u8{
            "Compiles the project",
            "Runs every test, then the format check",
            "Tags, signs, and uploads a release",
        };

        pub fn start(_: *@This()) tui.Cmd {
            return .mouse(.motion);
        }

        pub fn update(d: *@This(), msg: tui.Msg) tui.Cmd {
            const cmd = d.inner.update(msg);
            if (cmd.len > 0) return cmd;
            if (msg == .mouse) if (msg.mouse.inZone(Buttons.zone)) |hit| {
                d.inner.buttons.focus.index = hit.index;
            };
            return d.tip.update(msg);
        }

        pub fn view(d: *const @This(), w: *std.Io.Writer) !void {
            var screen: std.Io.Writer.Allocating = .init(d.gpa);
            defer screen.deinit();
            try d.inner.view(&screen.writer);
            const text = if (d.tip.index()) |i| notes[i] else "";
            try d.tip.over(w, screen.written(), text, d.inner.buttons.size);
        }
    };
    var model: Demo = .{ .gpa = r.gpa };
    try r.show(Demo, &model, over_options);
}
