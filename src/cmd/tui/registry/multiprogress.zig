//! Several labelled progress bars, one per task, each finishing on its own.
//!
//! ```zig
//! var tasks = [_]MultiProgress.Task{
//!     .{ .label = "download", .bar = .{ .total = 100 } },
//!     .{ .label = "unpack", .bar = .{ .total = 20 } },
//! };
//! var multi: MultiProgress = .{ .tasks = &tasks };
//! // as a program: send `.app = .{ .task = 0, .sample = .{ .current = 40, .at = now } }`
//! ```
//!
//! A finished task shows `done` in place of its estimate. With `quit_when_done`, the
//! program ends when every task has.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;
const Progress = @import("progress.zig");

const MultiProgress = @This();

/// The caller's; the bars are updated in place.
tasks: []Task,
quit_when_done: bool = false,
/// The columns there are, from the last resize: the labels are cut to half of them and the
/// bars take the rest.
terminal_width: ?usize = null,
styles: Styles = .{},
messages: *const tui.Messages = &.english,

pub const Task = struct {
    label: []const u8,
    bar: Progress,
};

pub const Styles = struct {
    label: tui.Style = .{ .bold = true },
    done: tui.Style = .{ .fg = .{ .indexed = 78 } },

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .label = tui.Theme.bolded(theme.text), .done = theme.success };
    }
};

/// Progress of one task.
pub const Message = struct { task: usize, sample: Progress.Sample };

/// Takes its styles from `theme` (`Styles.fromTheme`).
/// Takes its words from `messages`.
pub fn useMessages(multi: *MultiProgress, messages: *const tui.Messages) void {
    multi.messages = messages;
    for (multi.tasks) |*task| task.bar.useMessages(messages);
}

pub fn useTheme(multi: *MultiProgress, theme: tui.Theme) void {
    multi.styles = .fromTheme(theme);
    for (multi.tasks) |*task| task.bar.useTheme(theme);
}

pub fn update(multi: *MultiProgress, msg: tui.Message(Message)) tui.Cmd {
    switch (msg) {
        .app => |m| {
            if (m.task < multi.tasks.len) {
                multi.tasks[m.task].bar.set(m.sample.current, m.sample.at);
            }
            if (multi.quit_when_done and multi.done()) return .quit;
        },
        .resize => |size| multi.terminal_width = size.width,
        else => {},
    }
    return .none;
}

/// Whether every task is finished.
pub fn done(multi: *const MultiProgress) bool {
    for (multi.tasks) |task| if (task.bar.current < task.bar.total) return false;
    return true;
}

/// The share of all the work done, on the taskbar or tab of a terminal that shows progress
/// (`tui.Program`).
pub fn progress(multi: *const MultiProgress) tui.term.ansi.Progress {
    var current: u64 = 0;
    var total: u64 = 0;
    for (multi.tasks) |task| {
        current += task.bar.current;
        total += task.bar.total;
    }
    if (total == 0) return .{ .normal = 100 };
    return .{ .normal = @intCast(@min(current * 100 / total, 100)) };
}

pub fn view(multi: *const MultiProgress, w: *Writer) Writer.Error!void {
    var label_width: usize = 0;
    for (multi.tasks) |task| label_width = @max(label_width, tui.width.of(task.label));
    if (multi.terminal_width) |columns| label_width = @min(label_width, (columns / 2) -| 1);
    const rest = if (multi.terminal_width) |columns| columns -| (label_width + 1) else null;
    for (multi.tasks, 0..) |task, i| {
        if (i > 0) try w.writeByte('\n');
        var buffer: [512]u8 = undefined;
        var label: Writer = .fixed(&buffer);
        const cut = tui.width.of(task.label) > label_width;
        if (cut) tui.width.truncate(&label, task.label, label_width, "…") catch {};
        const text = if (cut) label.buffered() else task.label;
        try multi.styles.label.paint(w, text);
        try w.splatByteAll(' ', label_width - tui.width.of(text) + 1);
        var bar = task.bar;
        const finished = bar.current >= bar.total;
        if (rest) |columns| {
            // As wide as while it estimated, so the bars stay aligned.
            bar.width = bar.barWidth(columns);
            bar.terminal_width = columns;
        }
        if (finished) bar.show_eta = false;
        try bar.view(w);
        const said = bar.width + 6 + tui.width.of(multi.messages.done);
        if (finished and said <= rest orelse said) {
            try w.writeByte(' ');
            try multi.styles.done.paint(w, multi.messages.done);
        }
    }
}

const testing = std.testing;

fn at(seconds: i64) std.Io.Timestamp {
    return std.Io.Timestamp.zero.addDuration(.fromSeconds(seconds));
}

test "each task fills on its own, and the program quits when all are done" {
    const plain: Progress.Styles = .{ .full = .{}, .empty = .{} };
    var tasks = [_]MultiProgress.Task{
        .{
            .label = "get",
            .bar = .{ .total = 2, .width = 4, .full = "#", .empty = ".", .styles = plain },
        },
        .{
            .label = "unpack",
            .bar = .{ .total = 1, .width = 4, .full = "#", .empty = ".", .styles = plain },
        },
    };
    var d: tui.testing.Driver(MultiProgress) = try .init(testing.allocator, .{
        .tasks = &tasks,
        .quit_when_done = true,
        .styles = .{ .label = .{}, .done = .{} },
    }, .{});
    defer d.deinit();
    try d.expectFrame("get    ....   0%\nunpack ....   0%");
    try d.send(.{ .app = .{ .task = 1, .sample = .{ .current = 1, .at = at(1) } } });
    try d.expectFrame("get    ....   0%\nunpack #### 100% done");
    try testing.expectEqual(tui.term.ansi.Progress{ .normal = 33 }, d.model().progress());
    try testing.expect(!d.done());
    try d.send(.{ .app = .{ .task = 0, .sample = .{ .current = 2, .at = at(2) } } });
    try testing.expect(d.done());
    try d.expectFrame("get    #### 100% done\nunpack #### 100% done");
}

test "a narrow terminal: labels are cut, the bars share what is left" {
    const bar: Progress = .{
        .total = 2,
        .full = "#",
        .empty = ".",
        .styles = .{ .full = .{}, .empty = .{} },
    };
    var tasks = [_]Task{
        .{ .label = "get", .bar = bar },
        .{ .label = "unpack everything", .bar = bar },
    };
    tasks[1].bar.current = 2;
    var d: tui.testing.Driver(MultiProgress) = try .init(testing.allocator, .{
        .tasks = &tasks,
        .styles = .{ .label = .{}, .done = .{} },
    }, .{ .program = .{ .size = .{ .width = 24, .height = 4 } } });
    defer d.deinit();
    try d.expectFrame("get         ......   0%\nunpack eve… ###### 100%");
    try d.resize(.{ .width = 40, .height = 4 });
    try d.expectFrame("get               ...........   0%\n" ++
        "unpack everything ########### 100% done");
    try d.resize(.{ .width = 10, .height = 4 });
    try d.expectFrame("get  .....\nunp… #####");
}
