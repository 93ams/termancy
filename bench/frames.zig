//! `zig build budget`: the bytes `tui`'s renderer writes for one frame of a few common
//! updates, run headlessly (`tui.testing.Driver`, 80 by 24). The counts depend on the code
//! alone, not the machine, so a change that makes redraws write more is caught exactly.

const std = @import("std");
const tui = @import("tui");

/// Bytes each update's frame may write, about a fifth above its count when the budget was
/// set (spinner 50, scroll 486, typing 22). When a change grows a frame for a good
/// reason, raise its budget here, in the same change, to about 20% above the new count.
const budgets = [_]struct { []const u8, usize }{
    .{ "spinner tick", 60 },
    .{ "table scroll", 584 },
    .{ "typing", 27 },
};

/// A spinner above a fixed line: a tick changes one cell.
const Spinner = struct {
    frame: usize = 0,

    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

    pub fn start(_: *Spinner) tui.Cmd {
        return .tick(.fromMilliseconds(80), 0);
    }

    pub fn update(model: *Spinner, msg: tui.Msg) tui.Cmd {
        if (msg != .tick) return .none;
        model.frame += 1;
        return .tick(.fromMilliseconds(80), 0);
    }

    pub fn view(model: *const Spinner, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const style: tui.Style = .{ .fg = .hex(0xff8700) };
        try style.paint(w, frames[model.frame % frames.len]);
        try w.writeAll(" Building termancy (ReleaseSafe)\npress q to stop\n");
    }
};

/// Twenty rows of a hundred-row table with a highlighted cursor: down moves the window by
/// one row once the cursor reaches its end, so every row shifts.
const Table = struct {
    cursor: usize = 19,
    top: usize = 0,

    pub fn update(model: *Table, msg: tui.Msg) tui.Cmd {
        const key = switch (msg) {
            .key => |key| key,
            else => return .none,
        };
        if (key.matches("down")) {
            model.cursor += 1;
            if (model.cursor >= model.top + 20) model.top += 1;
        }
        return .none;
    }

    pub fn view(model: *const Table, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const selected: tui.Style = .{ .reverse = true };
        try w.writeAll("NAME       SIZE   STATUS\n");
        for (model.top..model.top + 20) |row| {
            var buffer: [64]u8 = undefined;
            const line = std.fmt.bufPrint(&buffer, "item-{d:0>3}   {d:>4}K  {s}", .{
                row, (row * 37) % 1000, if (row % 3 == 0) "ready" else "queued",
            }) catch unreachable;
            if (row == model.cursor) try selected.paint(w, line) else try w.writeAll(line);
            try w.writeByte('\n');
        }
    }
};

/// A one-line text field: a typed letter adds one cell and moves the cursor.
const Field = struct {
    text: [64]u8 = undefined,
    len: usize = 0,

    pub fn update(model: *Field, msg: tui.Msg) tui.Cmd {
        switch (msg) {
            .key => |key| switch (key.code) {
                .char => |c| if (c < 0x80 and model.len < model.text.len) {
                    model.text[model.len] = @intCast(c);
                    model.len += 1;
                },
                else => {},
            },
            else => {},
        }
        return .none;
    }

    pub fn view(model: *const Field, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("Name: {s}\n", .{model.text[0..model.len]});
    }
};

/// The bytes written by `step` after the first frame of `Model`'s program.
fn measure(
    gpa: std.mem.Allocator,
    io: std.Io,
    comptime Model: type,
    step: *const fn (*tui.testing.Driver(Model)) anyerror!void,
) !usize {
    var driver: tui.testing.Driver(Model) = try .init(gpa, .{}, .{ .io = io });
    defer driver.deinit();
    // Settle first: the first frame paints everything, and is not what is measured.
    try step(&driver);
    const before = driver.outputBytes().len;
    try step(&driver);
    return driver.outputBytes().len - before;
}

fn tick(d: *tui.testing.Driver(Spinner)) !void {
    try d.advance(.fromMilliseconds(80));
}

fn down(d: *tui.testing.Driver(Table)) !void {
    try d.press("down");
}

fn letter(d: *tui.testing.Driver(Field)) !void {
    try d.press("a");
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const counts = [budgets.len]usize{
        try measure(gpa, io, Spinner, tick),
        try measure(gpa, io, Table, down),
        try measure(gpa, io, Field, letter),
    };
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    var failed = false;
    for (budgets, counts) |b, count| {
        const over = count > b[1];
        failed = failed or over;
        try out.print("{s:<13} {d:>5} bytes/frame  budget {d:>5}  {s}\n", .{
            b[0], count, b[1], if (over) "OVER BUDGET" else "ok",
        });
    }
    try out.flush();
    return @intFromBool(failed);
}
