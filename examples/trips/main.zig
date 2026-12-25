//! A list of trips, and the screens it opens: a `tui` program of several screens on
//! `tui.Stack`, with:
//!
//! - registry components (`input`, `confirm`) as screens, unchanged: they quit when they
//!   have an answer, which ends the screen, not the program;
//! - each answer read, typed, from the screen that ended (`returned`);
//! - tests through `tui.testing.Driver`.
//!
//!     zig build examples
//!     zig-out/bin/trips              # a adds, d deletes, q quits
//!     zig-out/bin/trips --snapshot

const std = @import("std");
const cli = @import("cli");
const field = @import("field");
const tui = @import("tui");
const components = @import("components");

const Confirm = components.Confirm;
const Input = components.Input;
const List = components.List;

const Screen = union(enum) {
    trips: Trips,
    add: Input,
    delete: Confirm,
};
const App = tui.Stack(Screen);

/// The bottom screen.
const Trips = struct {
    gpa: std.mem.Allocator,
    /// Each owned.
    names: std.ArrayList([]const u8) = .empty,
    list: List = .{ .items = &.{} },

    const Action = enum { add, delete, quit };
    const keys: tui.Keymap(Action) = .{ .bindings = &.{
        .{ .keys = &.{"a"}, .action = .add, .help = "add" },
        .{ .keys = &.{"d"}, .action = .delete, .help = "delete" },
        .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
    } };

    fn init(gpa: std.mem.Allocator, names: []const []const u8) !Trips {
        var trips: Trips = .{ .gpa = gpa };
        errdefer trips.deinit();
        for (names) |name| try trips.add(name);
        return trips;
    }

    pub fn deinit(t: *Trips) void {
        for (t.names.items) |name| t.gpa.free(name);
        t.names.deinit(t.gpa);
    }

    fn add(t: *Trips, name: []const u8) !void {
        try t.names.ensureUnusedCapacity(t.gpa, 1);
        t.names.appendAssumeCapacity(try t.gpa.dupe(u8, name));
        t.list.setItems(t.names.items);
        t.list.moveTo(t.names.items.len - 1);
    }

    pub fn update(t: *Trips, msg: tui.Msg, app: *App) tui.Cmd {
        const action = if (msg == .key) keys.match(msg.key) else null;
        switch (action orelse return t.list.update(msg)) {
            .add => app.push(.{ .add = .{ .gpa = t.gpa, .prompt = "Where to? " } }) catch {},
            .delete => if (t.names.items.len > 0) {
                app.push(.{ .delete = .{ .prompt = "Delete this trip?" } }) catch {};
            },
            .quit => return .quit,
        }
        return .none;
    }

    /// `screen` ended: what it asked is answered in it.
    pub fn returned(t: *Trips, screen: *Screen, _: *App) tui.Cmd {
        switch (screen.*) {
            .add => |*input| if (input.status == .submitted and input.value().len > 0) {
                t.add(input.value()) catch {};
            },
            .delete => |confirm| if (confirm.status == .submitted and confirm.value) {
                t.gpa.free(t.names.orderedRemove(t.list.cursor));
                t.list.setItems(t.names.items);
            },
            .trips => unreachable, // never pushed
        }
        return .none;
    }

    pub fn title(_: *const Trips) []const u8 {
        return "trips";
    }

    pub fn view(t: *const Trips, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const header: tui.Style = .{ .bold = true };
        try header.paint(w, "Trips");
        try w.writeByte('\n');
        try t.list.view(w);
        if (t.names.items.len == 0) try w.writeAll("none yet");
        try w.writeAll("\n\n");
        try keys.writeHelp(w, .{});
    }
};

const Flags = struct {
    snapshot: bool = false,
};
const flags_flags = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .snapshot = .{ .help = "Print the first frame as text, and quit" },
} }}), .{});

fn run(ctx: *cli.Context, flags: Flags) !void {
    var app = try start(ctx.gpa);
    defer app.deinit();
    const status = try tui.run(ctx.gpa, ctx.io, &app, .{
        .environ = ctx.environ,
        .program = .{ .alt_screen = true, .mouse = true },
        .snapshot = flags.snapshot,
        .snapshot_out = ctx.out,
    });
    if (status != 0) return ctx.exit(status);
}

fn start(gpa: std.mem.Allocator) !App {
    return .init(gpa, .{ .trips = try .init(gpa, &.{ "Lisbon", "Oslo" }) });
}

pub const root = cli.command(.{
    .name = "trips",
    .summary = "Plan trips in the terminal",
    .flags = flags_flags,
    .run = run,
});

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root };
    return app.run(init);
}

const testing = std.testing;

test "a screen's answer reaches the list below it" {
    var d: tui.testing.Driver(App) = try .init(testing.allocator, try start(testing.allocator), .{});
    defer d.deinit();
    const trips = &d.model().bottom().trips;
    try d.press("a");
    try d.typeText("Rome");
    try d.expectFrame("Where to? Rome ");
    try d.press("enter");
    try testing.expectEqualStrings("Rome", trips.list.current().?);
    try d.press("a");
    try d.press("esc"); // esc ends the question, not the program
    try testing.expectEqual(3, trips.names.items.len);
    try d.press("d");
    try d.expectFrameContains("Delete this trip?");
    try d.press("y");
    try testing.expectEqual(2, trips.names.items.len);
    try d.expectFrameContains("Oslo");
    try d.press("q");
    try testing.expect(d.done());
}
