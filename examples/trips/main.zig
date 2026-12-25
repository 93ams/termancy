//! A list of trips, and the screens it opens: a `tui` program of several screens on
//! `tui.Stack`, with:
//!
//! - a registry component (`confirm`) as a screen, unchanged: it quits when it has an answer,
//!   which ends the screen, not the program;
//! - a `combobox` that loads its choices as you type, once the typing pauses, in the
//!   background (`Cmd.after`, `Cmd.workLatest`): only the last search's answer arrives;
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

const Combobox = components.Combobox;
const Confirm = components.Confirm;
const List = components.List;

const Screen = union(enum) {
    trips: Trips,
    add: Search,
    delete: Confirm,
};
const App = tui.Stack(Screen);

/// Where to go: a text, with the places it may mean, from a slow service.
const Search = struct {
    box: Combobox,
    /// The places the box shows, freed when others come.
    found: Message = &.{},

    pub const Message = []const []const u8;

    const places = [_][]const u8{
        "Bergen",  "Berlin", "Bern",  "Lima",   "Lisbon", "London",
        "Lucerne", "Madrid", "Milan", "Munich", "Oslo",   "Rome",
    };

    fn init(gpa: std.mem.Allocator) !Search {
        var box: Combobox = try .init(gpa, &.{});
        box.filter.query.prompt = "Where to? ";
        box.free_text = true;
        box.load = 0;
        return .{ .box = box };
    }

    pub fn deinit(s: *Search) void {
        s.box.filter.gpa.free(s.found);
        s.box.deinit();
    }

    pub fn useTheme(s: *Search, theme: tui.Theme) void {
        s.box.useTheme(theme);
    }

    pub fn useMessages(s: *Search, messages: *const tui.Messages) void {
        s.box.useMessages(messages);
    }

    pub fn update(s: *Search, msg: tui.Message(Message)) tui.Cmd {
        const base = msg.base() orelse {
            s.box.setChoices(msg.app);
            s.box.filter.gpa.free(s.found);
            s.found = msg.app;
            return .none;
        };
        return s.box.update(base);
    }

    /// Runs in the background, and is canceled when more is typed.
    pub fn work(io: std.Io, gpa: std.mem.Allocator, _: u32, arg: u64) Message {
        const text = Combobox.takeQuery(arg);
        defer gpa.free(text);
        io.sleep(.fromMilliseconds(300), .awake) catch return &.{};
        var found: std.ArrayList([]const u8) = .empty;
        defer found.deinit(gpa);
        for (places) |place| {
            if (!std.ascii.startsWithIgnoreCase(place, text)) continue;
            found.append(gpa, place) catch return &.{};
        }
        return found.toOwnedSlice(gpa) catch &.{};
    }

    pub fn dropped(gpa: std.mem.Allocator, found: Message) void {
        gpa.free(found);
    }

    pub fn unstarted(gpa: std.mem.Allocator, _: u32, arg: u64) void {
        gpa.free(Combobox.takeQuery(arg));
    }

    pub fn view(s: *const Search, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try s.box.view(w);
    }
};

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

    pub fn useTheme(t: *Trips, theme: tui.Theme) void {
        t.list.useTheme(theme);
    }

    pub fn update(t: *Trips, msg: tui.Msg, app: *App) tui.Cmd {
        const action = if (msg == .key) keys.match(msg.key) else null;
        switch (action orelse return t.list.update(msg)) {
            .add => {
                const search = Search.init(t.gpa) catch return .none;
                app.push(.{ .add = search }) catch {};
            },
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
            .add => |*search| if (search.box.status == .submitted) {
                t.add(search.box.value()) catch {};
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
        try keys.writeHelp(w, .{ .width = t.list.width });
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
    const gpa = testing.allocator;
    var d: tui.testing.Driver(App) = try .init(gpa, try start(gpa), .{});
    defer d.deinit();
    const trips = &d.model().bottom().trips;
    try d.press("a");
    try d.typeText("be");
    try d.expectFrame("Where to? be \nLoading...");
    try d.advance(.fromMilliseconds(150));
    try d.expectFrame("Where to? be \n> be\n  Bergen\n  Berlin\n  Bern");
    try d.press("down");
    try d.press("enter");
    try testing.expectEqualStrings("Bergen", trips.list.current().?);
    try d.press("a");
    try d.typeText("x"); // left while it loads
    try d.press("esc");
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

test "a search opened later knows the terminal's width, and its language" {
    const gpa = testing.allocator;
    var d: tui.testing.Driver(App) = try .init(gpa, try start(gpa), .{ .program = .{
        .size = .{ .width = 18, .height = 6 },
        .messages = &tui.messages.german,
    } });
    defer d.deinit();
    try d.press("a");
    try d.typeText("a long way from here");
    try d.expectFrame("Where to? om here \nLädt...");
}

test "ctrl+v pastes into the search, the screen on top" {
    const gpa = testing.allocator;
    var d: tui.testing.Driver(App) = try .init(gpa, try start(gpa), .{});
    defer d.deinit();
    try d.press("a");
    try d.press("ctrl+v");
    // The terminal's answer to the question for its clipboard: "a\nb".
    try d.feed("\x1b]52;c;YQpi\x07\x1b[?62;22c");
    try testing.expectEqualStrings("a b", d.model().top().add.box.value());
}

test "every screen fits the terminal, whatever is pressed" {
    for (1..5) |seed| try tui.testing.monkey(App, start, .{
        .seed = seed,
        .steps = 300,
        .size = .{ .width = 40, .height = 16 },
        .fit = true,
        // The list takes up to ten rows, whatever the terminal has.
        .fit_size = .{ .width = 10, .height = 16 },
        .program = .{ .alt_screen = true, .mouse = true },
    });
}
