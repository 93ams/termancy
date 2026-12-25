//! A text input with a drop-down of the choices that match what is typed (`filter`): one of
//! them is the answer, or, with `free_text`, any text. The choices are given, or loaded as
//! you type.
//!
//! ```zig
//! var box: Combobox = try .init(gpa, &.{ "apple", "banana", "cherry" });
//! defer box.deinit();
//! // ... run it as a program, or forward messages to it from a larger model ...
//! if (box.status == .submitted) use(box.value());
//! ```
//!
//! Keys (`keys`): typing opens the drop-down, as do down and up (ctrl+n, ctrl+p), which then
//! move in it, as pgup and pgdown do; enter takes the highlighted choice and submits; esc
//! closes the drop-down, and cancels when it is closed. The rest are the `input`'s. With the
//! mouse, a click on the input opens and closes the drop-down, a click on a choice takes it,
//! and the wheel moves. With `free_text`, the first row is the text as typed.
//!
//! In a larger model, forward every message (`.resize` with the room there is), `useTheme`, and
//! `useMessages`, and return its command; it ends as a `select` does, with `status` set and a `Cmd.quit` for the model to
//! act on or leave out. `viewInput` and `viewDrop` draw the two parts apart, to lay the
//! drop-down over what is below (`tui.layout.overlay`).
//!
//! Loading: with `load`, the choices come from the model's `work`, run under that job id once
//! the typing pauses for `delay`. The program delivers only the last search's answer
//! (`tui.Cmd.cancel`), so choices never show for text typed over since. The model wires it:
//!
//! ```zig
//! pub const Message = []const []const u8; // and `box.load = search_job`
//! pub fn work(io: std.Io, gpa: Allocator, id: u32, arg: u64) Message {
//!     const text = Combobox.takeQuery(arg); // the job owns it
//!     defer gpa.free(text);
//!     return search(io, gpa, text);
//! }
//! pub fn unstarted(gpa: Allocator, _: u32, arg: u64) void {
//!     gpa.free(Combobox.takeQuery(arg)); // canceled before it began
//! }
//! // in update:
//! .app => |found| { app.box.setChoices(found); app.freeLast(); app.last = found; },
//! ```
//!
//! Loaded choices show in the order given, whether or not they contain the text. `fail` says
//! why there are none. The box allocates with `gpa`, which must be the program's to load.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Filter = @import("filter.zig");

pub const Status = enum { active, submitted, canceled };

const Combobox = @This();

/// The text (`filter.query`) and the choices that match it (`filter.list`). Set
/// `filter.fuzzy` or `filter.query.placeholder` here, not `strict` and `narrow`.
filter: Filter,
/// Any text may be submitted, not only a choice.
free_text: bool = false,
/// The drop-down shows.
open: bool = false,
/// The most choices shown at once; fewer when the terminal is lower.
rows: usize = 8,
/// The most columns it takes; null for the terminal's.
width: ?usize = null,
/// The job id `work` is run under to load the choices; null when they are given.
load: ?u32 = null,
/// How long the typing pauses before a load.
delay: std.Io.Duration = .fromMilliseconds(150),
loading: Loading = .idle,
/// The timer id for `delay`; give two in one program two.
tick: u32 = tui.zone.id("combobox"),
/// The zone of the input, for clicks; the choices' is `filter.list.zone`.
zone: u32 = tui.zone.id("combobox.input"),
/// The index of the submitted choice; null for free text.
chosen: ?usize = null,
/// Why the text was refused, or the choices did not load, until the next edit.
message: ?[]const u8 = null,
/// The rows there are under the input.
room: usize = std.math.maxInt(usize),
status: Status = .active,
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},

/// How far the choices for the text are, with `load`.
pub const Loading = enum {
    /// Not asked for.
    idle,
    /// The typing has not paused yet.
    waiting,
    running,
    done,
};

pub const Action = enum { next, previous, page_down, page_up, choose, close };

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{ "down", "ctrl+n" }, .action = .next, .help = "choices" },
    .{ .keys = &.{ "up", "ctrl+p" }, .action = .previous },
    .{ .keys = &.{"pgdown"}, .action = .page_down },
    .{ .keys = &.{"pgup"}, .action = .page_up },
    .{ .keys = &.{"enter"}, .action = .choose, .help = "choose" },
    .{ .keys = &.{"esc"}, .action = .close, .help = "close" },
} };

pub const Styles = struct {
    /// The row in place of the choices: loading, or no match.
    note: tui.Style = .{ .fg = .{ .indexed = 240 } },
    message: tui.Style = .{ .fg = .{ .indexed = 203 } },

    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{ .note = theme.muted, .message = theme.@"error" };
    }
};

/// A box of `choices` (borrowed), empty and closed.
pub fn init(gpa: Allocator, choices: []const []const u8) Allocator.Error!Combobox {
    var filter: Filter = try .init(gpa, choices);
    filter.query.placeholder = "";
    filter.list.zone = tui.zone.id("combobox");
    return .{ .filter = filter };
}

pub fn deinit(box: *Combobox) void {
    box.filter.deinit();
    box.* = undefined;
}

/// Takes its styles, and the filter's, from `theme`.
pub fn useTheme(box: *Combobox, theme: tui.Theme) void {
    box.styles = .fromTheme(theme);
    box.filter.useTheme(theme);
}

/// Takes its words from `messages`.
pub fn useMessages(box: *Combobox, messages: *const tui.Messages) void {
    box.filter.useMessages(messages);
}

/// What the user typed, to keep between runs (`tui.state`).
pub const State = Filter.State;

/// The text; valid until it changes.
pub fn saveState(box: *const Combobox) State {
    return box.filter.saveState();
}

/// Types the text again, the drop-down closed.
pub fn restoreState(box: *Combobox, state: State) Allocator.Error!void {
    try box.filter.restoreState(state);
}

/// The text typed, or the choice taken; valid until it changes.
pub fn value(box: *const Combobox) []const u8 {
    return box.filter.query.value();
}

/// Replaces the choices (borrowed until the next call): the answer to a load, or others. Those
/// for text that has changed since stay hidden until the load for it is answered.
/// Without memory for them there are none; the ones before are let go either way.
pub fn setChoices(box: *Combobox, choices: []const []const u8) void {
    box.filter.items = &.{};
    if (box.filter.gpa.realloc(box.filter.chosen, choices.len)) |flags| {
        @memset(flags, false);
        box.filter.chosen = flags;
        box.filter.items = choices;
    } else |_| {}
    if (box.loading != .waiting) box.loading = .done;
    box.refilter();
    box.filter.list.moveTo(0);
}

/// Shows `message` (borrowed) in place of the choices a load was to give; the ones before are
/// let go.
pub fn fail(box: *Combobox, message: []const u8) void {
    box.setChoices(&.{});
    if (box.loading == .waiting) return; // typed over since
    box.loading = .idle;
    box.message = message;
}

/// The text a load is for, from the `arg` of its `work`, which owns it and frees it with the
/// program's allocator.
pub fn takeQuery(arg: u64) [:0]u8 {
    const text: [*:0]u8 = @ptrFromInt(@as(usize, @intCast(arg)));
    return std.mem.span(text);
}

fn refilter(box: *Combobox) void {
    box.filter.strict = !box.free_text;
    box.filter.narrow = box.load == null;
    const filter = &box.filter;
    filter.refilter() catch {
        // No rows, rather than ones that point at text that is gone.
        filter.offers_query = false;
        filter.matches.clearRetainingCapacity();
        filter.shown.clearRetainingCapacity();
        filter.list.setItems(&.{});
    };
}

/// Whether the choices for the text are yet to come.
fn pending(box: *const Combobox) bool {
    return box.loading == .waiting or box.loading == .running;
}

pub fn update(box: *Combobox, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| return box.handleKey(key),
        .paste => |text| {
            const before = box.hash();
            box.filter.query.insert(text) catch {};
            return box.edited(before);
        },
        .mouse => |mouse| {
            const pressed = mouse.button == .left and mouse.action == .press;
            if (pressed and mouse.inZone(box.zone) != null) {
                return if (box.open) box.close() else box.show();
            }
            if (!box.listed()) return .none;
            const row = box.filter.list.handleMouse(mouse) orelse return .none;
            return box.take(row);
        },
        .resize => |size| {
            const columns = @min(size.width, box.width orelse size.width);
            box.filter.query.width = box.width;
            box.filter.query.resize(size.width);
            box.filter.list.width = columns;
            box.room = size.height -| 1;
            box.filter.list.height = @min(box.rows, box.room);
            box.filter.list.moveTo(box.filter.list.cursor);
        },
        .tick => |id| if (id == box.tick and box.loading == .waiting) return box.request(),
        else => {},
    }
    return .none;
}

fn handleKey(box: *Combobox, key: tui.input.Key) tui.Cmd {
    if (box.keys.match(key)) |action| {
        const list = &box.filter.list;
        switch (action) {
            .choose => return box.submit(),
            .close => {
                if (box.open) return box.close();
                box.status = .canceled;
                return .quit;
            },
            else => if (!box.open) return box.show(),
        }
        switch (action) {
            .next => list.step(1),
            .previous => list.step(-1),
            .page_down => list.page(1),
            .page_up => list.page(-1),
            .choose, .close => unreachable,
        }
        return .none;
    }
    // The terminal let the paste key through: read the clipboard.
    if (key.matches("ctrl+v")) return .paste;
    const before = box.hash();
    if (!box.filter.query.handleKey(key)) return .none;
    return box.edited(before);
}

fn hash(box: *const Combobox) u64 {
    return std.hash.Wyhash.hash(0, box.value());
}

/// The text may have changed since its hash was `before`: shows what matches it now.
fn edited(box: *Combobox, before: u64) tui.Cmd {
    // Even if not: an undo may have put the same text elsewhere, which the first row is.
    box.refilter();
    if (box.hash() == before) return .none;
    box.message = null;
    box.open = true;
    box.filter.list.moveTo(0);
    const job = box.load orelse return .none;
    box.loading = .waiting;
    return .batch(&.{ .after(box.tick, box.delay), .cancel(job) });
}

/// Asks the model's `work` for the choices.
fn request(box: *Combobox) tui.Cmd {
    const text = box.filter.gpa.dupeSentinel(u8, box.value(), 0) catch {
        box.loading = .idle;
        return .none;
    };
    box.loading = .running;
    return .workLatest(box.load.?, @intFromPtr(text.ptr));
}

/// Opens the drop-down, loading the choices if they were not.
pub fn show(box: *Combobox) tui.Cmd {
    box.open = true;
    box.refilter();
    if (box.load == null or box.loading != .idle) return .none;
    return box.request();
}

/// Closes the drop-down, and stops loading.
pub fn close(box: *Combobox) tui.Cmd {
    box.open = false;
    if (!box.pending()) return .none;
    box.loading = .idle;
    return .batch(&.{ .cancelTimer(box.tick), .cancel(box.load.?) });
}

/// Submits the highlighted choice, or without one the text, if it is a choice or `free_text`
/// is on; otherwise says that it is not.
pub fn submit(box: *Combobox) tui.Cmd {
    if (box.listed()) return box.take(box.filter.list.cursor);
    const index = for (box.filter.items, 0..) |choice, i| {
        if (std.mem.eql(u8, choice, box.value())) break i;
    } else null;
    if (index != null or box.free_text) return box.finish(index);
    if (box.pending()) return .none;
    const cmd: tui.Cmd = if (box.open) .none else box.show();
    box.message = box.filter.messages.not_a_choice;
    return cmd;
}

/// Whether the drop-down shows choices.
fn listed(box: *const Combobox) bool {
    return box.open and !box.pending() and box.room > 0 and box.filter.list.items.len > 0;
}

/// Takes the choice (or the text as typed) on `row` of the drop-down.
fn take(box: *Combobox, row: usize) tui.Cmd {
    box.filter.list.moveTo(row);
    const index = box.filter.current() orelse return box.finish(null);
    box.filter.query.setValue(box.filter.items[index]) catch return .none;
    box.refilter();
    return box.finish(index);
}

fn finish(box: *Combobox, index: ?usize) tui.Cmd {
    box.chosen = index;
    box.message = null;
    box.status = .submitted;
    return .batch(&.{ box.close(), .quit });
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): as a `filter`, a
/// typed text and then the choices that match it, numbered, the text itself the first with
/// `free_text`. Sets the text and `status`; false (canceled) at the end of input or with
/// nothing to choose. It cannot load: a model with `load` gives it choices first.
pub fn askPlainly(box: *Combobox, lines: *tui.plain.Lines) !bool {
    // shortcut: no loading here, plain mode runs no jobs; ask the text, load, then `select`.
    box.status = .canceled;
    box.filter.strict = !box.free_text;
    if (!try box.filter.askPlainly(lines)) return false;
    box.filter.status = .active;
    _ = box.take(box.filter.list.cursor);
    return box.status == .submitted;
}

pub fn view(box: *const Combobox, w: *Writer) Writer.Error!void {
    try box.viewInput(w);
    if (!box.open and box.message == null) return;
    if (box.room == 0) return;
    try w.writeByte('\n');
    try box.viewDrop(w);
}

/// The input's row.
pub fn viewInput(box: *const Combobox, w: *Writer) Writer.Error!void {
    try tui.zone.begin(w, box.zone, 0);
    try box.filter.query.view(w);
    try tui.zone.end(w);
}

/// What is under the input: the message, or while it is open the choices, or what there is
/// instead of them. Nothing otherwise.
pub fn viewDrop(box: *const Combobox, w: *Writer) Writer.Error!void {
    if (box.message) |message| return box.writeNote(w, message, box.styles.message);
    if (!box.open) return;
    const messages = box.filter.messages;
    if (box.pending()) return box.writeNote(w, messages.loading, box.styles.note);
    if (box.filter.list.items.len == 0) {
        return box.writeNote(w, messages.no_match, box.styles.note);
    }
    var row: Writer.Allocating = .init(box.filter.gpa);
    defer row.deinit();
    const shown = box.filter.list.window();
    for (shown.start..shown.end) |i| {
        if (i > shown.start) try w.writeByte('\n');
        try box.filter.writeRow(w, &row, i);
    }
}

fn writeNote(box: *const Combobox, w: *Writer, text: []const u8, style: tui.Style) !void {
    try style.writeSgr(w);
    const columns = box.filter.list.width orelse std.math.maxInt(usize);
    try tui.width.truncate(w, text, columns, "…");
    if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
}

const testing = std.testing;
const Driver = tui.testing.Driver(Combobox);
const fruits = [_][]const u8{ "apple", "apricot", "banana", "cherry" };

fn testBox(free_text: bool) !Combobox {
    var box: Combobox = try .init(testing.allocator, &fruits);
    box.free_text = free_text;
    return box;
}

test "typing opens the choices that match; enter takes the highlighted one" {
    var d: Driver = try .init(testing.allocator, try testBox(false), .{});
    defer d.deinit();
    try d.expectFrame(">  ");
    try d.typeText("ap");
    try d.expectFrame("> ap \n> apple\n  apricot");
    try d.press("down");
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqualStrings("apricot", d.model().value());
    try testing.expectEqual(1, d.model().chosen);
}

test "down opens every choice; esc closes, then cancels" {
    var d: Driver = try .init(testing.allocator, try testBox(false), .{});
    defer d.deinit();
    try d.press("down");
    try d.expectFrame(">  \n> apple\n  apricot\n  banana\n  cherry");
    try d.press("esc");
    try d.expectFrame(">  ");
    try testing.expect(!d.done());
    try d.press("esc");
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "text that is no choice is refused, unless free text is allowed" {
    var d: Driver = try .init(testing.allocator, try testBox(false), .{});
    defer d.deinit();
    try d.typeText("kiwi");
    try d.expectFrame("> kiwi \nNo match.");
    try d.press("enter");
    try d.expectFrame("> kiwi \nNot one of the choices");
    try testing.expect(!d.done());
    try d.press("ctrl+u");
    try d.typeText("banana");
    try d.press("esc"); // closed, the text is a choice as it is
    try d.press("enter");
    try testing.expectEqual(2, d.model().chosen);

    var f: Driver = try .init(testing.allocator, try testBox(true), .{});
    defer f.deinit();
    try f.typeText("ch");
    try f.expectFrame("> ch \n> ch\n  cherry");
    try f.press("enter");
    try testing.expectEqualStrings("ch", f.model().value());
    try testing.expectEqual(null, f.model().chosen);
}

test "the mouse: the input opens and closes, a choice is taken" {
    var d: Driver = try .init(testing.allocator, try testBox(false), .{
        .program = .{ .alt_screen = true, .mouse = true },
    });
    defer d.deinit();
    const box = d.model();
    try d.click(box.zone, 0);
    try testing.expect(box.open);
    try d.click(box.zone, 0);
    try testing.expect(!box.open);
    try d.click(box.zone, 0);
    try d.click(box.filter.list.zone, 2);
    try testing.expectEqualStrings("banana", box.value());
    try testing.expect(d.done());
}

test "it fits the room: columns, rows, and nothing under a single row" {
    var d: Driver = try .init(testing.allocator, try testBox(false), .{
        .program = .{ .size = .{ .width = 8, .height = 3 }, .alt_screen = true },
    });
    defer d.deinit();
    try d.press("down");
    try d.expectFrame(">  \n> apple\n  apric…");
    try d.typeText("no such fruit");
    try d.expectFrame("> fruit \nNo matc…");
    try d.resize(.{ .width = 8, .height = 1 });
    try d.expectFrame("> fruit ");
}

test "German, and a typed text asked plainly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("ap\n2\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var box = try testBox(false);
    defer box.deinit();
    try testing.expect(try box.askPlainly(&lines));
    try testing.expectEqualStrings("apricot", box.value());
    try testing.expectEqual(Status.submitted, box.status);
    try testing.expect(!try box.askPlainly(&lines));
    try testing.expectEqual(Status.canceled, box.status);

    var free = try testBox(true);
    defer free.deinit();
    in = .fixed("ap\n1\n");
    try testing.expect(try free.askPlainly(&lines));
    try testing.expectEqualStrings("ap", free.value());
    try testing.expectEqual(null, free.chosen);

    var d: Driver = try .init(testing.allocator, try testBox(false), .{
        .program = .{ .messages = &tui.messages.german },
    });
    defer d.deinit();
    try d.typeText("x");
    try d.expectFrame("> x \nKein Treffer.");
}

/// A model whose box loads its choices: the text twice over, but nothing for "none".
const Loader = struct {
    box: Combobox,
    last: ?Message = null,
    loads: u32 = 0,

    pub const Message = []const []const u8;
    const Msg = tui.Message(Message);

    fn make(gpa: Allocator) !Loader {
        var box: Combobox = try .init(gpa, &.{});
        box.load = 5;
        return .{ .box = box };
    }

    pub fn deinit(l: *Loader) void {
        if (l.last) |last| dropped(l.box.filter.gpa, last);
        l.box.deinit();
    }

    pub fn update(l: *Loader, msg: Msg) tui.Cmd {
        const base = msg.base() orelse {
            l.loads += 1;
            if (msg.app.len == 0) l.box.fail("nothing there");
            if (msg.app.len > 0) l.box.setChoices(msg.app);
            if (l.last) |last| dropped(l.box.filter.gpa, last);
            l.last = msg.app;
            return .none;
        };
        return l.box.update(base);
    }

    pub fn work(_: std.Io, gpa: Allocator, _: u32, arg: u64) Message {
        const text = takeQuery(arg);
        defer gpa.free(text);
        if (std.mem.eql(u8, text, "none")) return &.{};
        const found = gpa.alloc([]const u8, 2) catch return &.{};
        for (found, 1..) |*choice, i| {
            choice.* = std.fmt.allocPrint(gpa, "{d} of {s}", .{ i, text }) catch "";
        }
        return found;
    }

    pub fn dropped(gpa: Allocator, found: Message) void {
        for (found) |choice| gpa.free(choice);
        gpa.free(found);
    }

    pub fn unstarted(gpa: Allocator, _: u32, arg: u64) void {
        gpa.free(takeQuery(arg));
    }

    pub fn view(l: *const Loader, w: *Writer) Writer.Error!void {
        try l.box.view(w);
    }
};

test "choices load once the typing pauses, for the last text only" {
    var d: tui.testing.Driver(Loader) = try .init(
        testing.allocator,
        try Loader.make(testing.allocator),
        .{},
    );
    defer d.deinit();
    const l = d.model();
    for ("oslo") |c| {
        try d.typeText(&.{c});
        try d.advance(.fromMilliseconds(100));
    }
    try testing.expectEqual(0, l.loads);
    try d.expectFrame("> oslo \nLoading...");
    try d.press("enter"); // nothing to take yet
    try testing.expect(!d.done());
    try d.advance(.fromMilliseconds(50));
    try testing.expectEqual(1, l.loads);
    try d.expectFrame("> oslo \n> 1 of oslo\n  2 of oslo");
    // What is loaded shows again without loading; an edit asks anew, and a close stops it.
    try d.press("esc");
    try d.press("down");
    try testing.expectEqual(1, l.loads);
    try d.typeText("x");
    try d.expectFrame("> oslox \nLoading...");
    try d.press("esc");
    try d.advance(.fromSeconds(1));
    try testing.expectEqual(1, l.loads);
    try d.press("down");
    try testing.expectEqual(2, l.loads);
    try d.expectFrameContains("1 of oslox");
    // An answer for older text (from a model's own stream, say) does not show.
    try d.typeText("y");
    l.box.setChoices(l.box.filter.items);
    try testing.expectEqual(Loading.waiting, l.box.loading);
    try d.press("ctrl+u");
    try d.typeText("none");
    try d.advance(.fromMilliseconds(150));
    try d.expectFrame("> none \nnothing there");
    try d.press("ctrl+u");
    try d.advance(.fromMilliseconds(150));
    try d.press("down");
    try d.press("enter");
    try testing.expectEqualStrings("2 of ", l.box.value());
}

test "a loading box survives a monkey, and leaks nothing" {
    for (0..4) |seed| try tui.testing.monkey(Loader, Loader.make, .{
        .seed = seed,
        .steps = 500,
        .size = .{ .width = 40, .height = 8 },
        .program = .{ .mouse = true, .alt_screen = true },
        .fit = true,
        .fit_size = .{ .width = 6, .height = 1 },
    });
}
