//! Several screens in one program: a menu that opens an editor that asks to be sure. A screen
//! pushes another over itself, the program shows and feeds the top one, and when that one
//! ends, the screen below hears how.
//!
//! ```zig
//! const Screen = union(enum) { menu: Menu, name: Input, sure: Confirm };
//! const App = tui.Stack(Screen);
//!
//! const Menu = struct {
//!     // `stack` is only for a screen that pushes; `update(menu, msg)` does too.
//!     pub fn update(menu: *Menu, msg: tui.Msg, stack: *App) tui.Cmd {
//!         if (msg == .key and msg.key.matches("r")) {
//!             stack.push(.{ .name = .{ .gpa = stack.gpa } }) catch {};
//!         }
//!         return .none;
//!     }
//!     /// A screen this one pushed ended.
//!     pub fn returned(menu: *Menu, screen: *Screen, stack: *App) tui.Cmd {
//!         if (screen.* == .name and screen.name.status == .submitted) ...
//!     }
//!     // view, and whatever else a model has
//! };
//!
//! var app: App = try .init(gpa, .{ .menu = .{} });
//! defer app.deinit();
//! _ = try tui.run(gpa, io, &app, .{ .environ = environ });
//! ```
//!
//! A screen is a model, so any component is one as it is. `Cmd.quit` ends the screen that
//! returns it, not the program, unless it is the only one left (or `quit` was called): it is
//! taken off the stack, the screen it was over gets it in `returned`, to read its result from
//! (typed, since it is the screen itself), and then it is freed with its `deinit`. A screen
//! that pushes another and quits in the same step is replaced by it.
//!
//! What goes where:
//!
//! - input (keys, the mouse, pastes, focus, reports) goes to the top screen, as do the view,
//!   the cursor, the taskbar progress, and `above`. The title is that of the highest screen
//!   that has one;
//! - a pushed screen gets `start` and the size before anything else, and a screen that shows
//!   again gets the size if it changed meanwhile; all get the theme and the messages;
//! - ticks and the results of `work` and `stream` go to the screen that asked for them, on top
//!   or not. Its timers and jobs end with it: a screen never gets another's, even one of the
//!   same type with the same ids. What a job made for a screen that is gone goes to that
//!   screen type's `dropped`;
//! - `handoff` and `notification` are called on the screen that asked. One that quits in the
//!   same step gets neither, nor does it start jobs or timers.
//!
//! Ids: each screen has its own, so two may use the same. A timer's is any `u32`. A job's
//! must fit 16 bits (a panic names one that does not); the program sees it with the screen's
//! number above it, which is how a result finds its way back.
//!
//! A canceled job may run on after its screen is freed (see `Cmd.cancel`), so its `arg` must
//! not point into the screen: point at something the job owns and frees (`Model.unstarted`
//! frees it if the job never began), or that outlives the program. Screens are allocated with
//! the stack's `gpa`, which must be the program's, and stay where they are until freed.
//!
//! Not forwarded: `frameDrawn` and `askPlainly`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const program = @import("Program.zig");
const Cmd = program.Cmd;
const ansi = @import("term").ansi;
const zone = @import("term").zone;
const Theme = @import("Theme.zig");
const Messages = @import("Messages.zig");
const model = @import("model.zig");
const keymap = @import("keymap.zig");

/// A program of the screens in `Screens`, a `union(enum)` of models.
pub fn Stack(comptime Screens: type) type {
    const screens = @typeInfo(Screens).@"union";
    const Tag = screens.tag_type orelse
        @compileError("tui.Stack: " ++ @typeName(Screens) ++ " must be a union(enum)");
    return struct {
        /// The program's allocator.
        gpa: Allocator,
        /// The screens, the bottom one first; never empty.
        entries: std.ArrayList(*Entry),
        /// The pending timers, by the id the program knows them by.
        timers: std.ArrayList(Timer) = .empty,
        next_timer: u32 = zone.id("tui.Stack"),
        last_number: Number = 0,
        size: ?program.Size = null,
        theme: ?Theme = null,
        messages: ?*const Messages = null,
        /// The next `quit` ends the program (`quit`).
        exiting: bool = false,
        /// What the last screen to ask for `Cmd.clipboard` wrote: it may be gone by the time
        /// the program wants it.
        copied: std.ArrayList(u8) = .empty,
        /// Who asked for a `Cmd.handoff`, and for a `Cmd.notify`.
        handoff_for: Number = 0,
        notify_for: Number = 0,

        const Self = @This();
        /// Tells the screens on the stack apart, and a screen from the ones before it.
        const Number = @Int(.unsigned, 16 - @bitSizeOf(Tag));
        const TagInt = @Int(.unsigned, @bitSizeOf(Tag));
        /// A job's id as the program sees it: a screen's are next to each other, so one
        /// `Cmd.cancel` covers them.
        const JobId = packed struct(u32) {
            id: u16,
            tag: TagInt,
            number: Number,

            fn screen(job: JobId) Tag {
                return @fromBackingInt(job.tag);
            }
        };
        const Entry = struct {
            screen: Screens,
            number: Number,
            started: bool = false,
            /// The size it was last told.
            size: ?program.Size = null,
        };
        const Timer = struct { outer: u32, number: Number, id: u32 };

        /// A screen's message, from its `work` or `stream`.
        pub const Message = struct { job: u32, body: Body };
        /// The `Message` of each type of screen.
        pub const Body = body: {
            var types: [screens.field_names.len]type = undefined;
            for (&types, screens.field_types) |*T, S| T.* = MessageOf(S);
            break :body @Union(.auto, Tag, screens.field_names, &types, &@splat(.{}));
        };
        /// The messages the stack receives from the program.
        pub const Msg = program.Message(Message);

        fn MessageOf(comptime S: type) type {
            return if (@hasDecl(S, "Message")) S.Message else void;
        }

        fn ScreenOf(comptime tag: Tag) type {
            return @FieldType(Screens, @tagName(tag));
        }

        /// A stack with `first` at the bottom, which it owns (freed on failure too).
        pub fn init(gpa: Allocator, first: Screens) Allocator.Error!Self {
            var stack: Self = .{ .gpa = gpa, .entries = .empty };
            errdefer stack.entries.deinit(gpa);
            try stack.push(first);
            return stack;
        }

        /// Frees the screens, the top one first.
        pub fn deinit(stack: *Self) void {
            while (stack.entries.pop()) |entry| stack.free(entry);
            stack.entries.deinit(stack.gpa);
            stack.timers.deinit(stack.gpa);
            stack.copied.deinit(stack.gpa);
            stack.* = undefined;
        }

        /// Puts `screen` on top, and owns it (it is freed on failure too). It starts once the
        /// `update` that pushes it has returned.
        pub fn push(stack: *Self, screen: Screens) Allocator.Error!void {
            var copy = screen;
            errdefer stack.freeScreen(&copy);
            try stack.entries.ensureUnusedCapacity(stack.gpa, 1);
            const entry = try stack.gpa.create(Entry);
            while (true) {
                stack.last_number +%= 1;
                if (stack.find(stack.last_number) == null) break;
            }
            entry.* = .{ .screen = screen, .number = stack.last_number };
            stack.entries.appendAssumeCapacity(entry);
        }

        /// For a screen to return: ends the program rather than the screen.
        pub fn quit(stack: *Self) Cmd {
            stack.exiting = true;
            return .quit;
        }

        /// The screen that shows.
        pub fn top(stack: *const Self) *Screens {
            return &stack.topEntry().screen;
        }

        /// The first screen, which is still there when the program has ended.
        pub fn bottom(stack: *const Self) *Screens {
            return &stack.entries.items[0].screen;
        }

        /// How many screens there are.
        pub fn depth(stack: *const Self) usize {
            return stack.entries.items.len;
        }

        /// Writes the top screen's keys as a help line (`Keymap.writeHelp`), when it has a
        /// keymap in a `keys` field.
        pub fn writeHelp(
            stack: *const Self,
            w: *Io.Writer,
            options: keymap.HelpOptions,
        ) Io.Writer.Error!void {
            switch (stack.top().*) {
                inline else => |*s| if (@hasField(@TypeOf(s.*), "keys")) {
                    try s.keys.writeHelp(w, options);
                },
            }
        }

        fn topEntry(stack: *const Self) *Entry {
            return stack.entries.items[stack.entries.items.len - 1];
        }

        fn find(stack: *const Self, number: Number) ?*Entry {
            for (stack.entries.items) |entry| if (entry.number == number) return entry;
            return null;
        }

        fn free(stack: *Self, entry: *Entry) void {
            stack.freeScreen(&entry.screen);
            stack.gpa.destroy(entry);
        }

        fn freeScreen(stack: *Self, screen: *Screens) void {
            switch (screen.*) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "deinit")) {
                    switch (@TypeOf(@TypeOf(s.*).deinit)) {
                        fn (*@TypeOf(s.*)) void => s.deinit(),
                        else => s.deinit(stack.gpa),
                    }
                },
            }
        }

        // -- The program's side: what `Program` calls ---------------------------------------

        pub fn start(stack: *Self) Cmd {
            var out: Cmd = .none;
            stack.settle(&out);
            return out;
        }

        pub fn update(stack: *Self, msg: Msg) Cmd {
            var out: Cmd = .none;
            switch (msg) {
                .resize => |size| {
                    stack.size = size;
                    stack.topEntry().size = null; // told below, even of the same size
                },
                .tick => |outer| for (stack.timers.items, 0..) |timer, i| {
                    if (timer.outer != outer) continue;
                    _ = stack.timers.orderedRemove(i);
                    if (stack.find(timer.number)) |entry| {
                        stack.deliver(entry, .{ .tick = timer.id }, &out);
                    }
                    break;
                },
                .app => |message| {
                    const job: JobId = @bitCast(message.job);
                    const entry = stack.find(job.number) orelse {
                        dropped(stack.gpa, message);
                        return .none;
                    };
                    switch (message.body) {
                        inline else => |payload, tag| if (@TypeOf(payload) != void) {
                            const s = &@field(entry.screen, @tagName(tag));
                            stack.call(entry, s, .{ .app = payload }, &out);
                        },
                    }
                },
                else => stack.deliver(stack.topEntry(), msg.base().?, &out),
            }
            stack.settle(&out);
            return out;
        }

        /// Starts what was pushed, and tells the top screen the size if it does not know it.
        fn settle(stack: *Self, out: *Cmd) void {
            while (true) {
                const waiting = for (stack.entries.items) |entry| {
                    if (!entry.started) break entry;
                } else null;
                if (waiting) |entry| {
                    entry.started = true;
                    switch (entry.screen) {
                        inline else => |*s| {
                            const S = @TypeOf(s.*);
                            if (@hasDecl(S, "useMessages")) {
                                if (stack.messages) |m| s.useMessages(m);
                            }
                            if (@hasDecl(S, "useTheme")) if (stack.theme) |t| s.useTheme(t);
                            if (@hasDecl(S, "start")) stack.adopt(entry, s.start(), out);
                        },
                    }
                    continue;
                }
                const entry = stack.topEntry();
                const size = stack.size orelse return;
                if (std.meta.eql(entry.size, size)) return;
                entry.size = size;
                stack.deliver(entry, .{ .resize = size }, out);
            }
        }

        fn deliver(stack: *Self, entry: *Entry, msg: program.Msg, out: *Cmd) void {
            switch (entry.screen) {
                inline else => |*s| {
                    const For = program.Message(MessageOf(@TypeOf(s.*)));
                    stack.call(entry, s, switch (msg) {
                        .app => unreachable, // `base` gives none
                        inline else => |payload, tag| @unionInit(For, @tagName(tag), payload),
                    }, out);
                },
            }
        }

        /// `s` is the screen in `entry`.
        fn call(
            stack: *Self,
            entry: *Entry,
            s: anytype,
            msg: program.Message(MessageOf(@TypeOf(s.*))),
            out: *Cmd,
        ) void {
            const S = @TypeOf(s.*);
            comptime model.check(S, program.Message(MessageOf(S)), 1);
            const event = if (@hasDecl(S, "filter")) s.filter(msg) orelse return else msg;
            const takes_stack = @typeInfo(@TypeOf(S.update)).@"fn".param_types.len == 3;
            stack.adopt(entry, if (takes_stack) s.update(event, stack) else s.update(event), out);
        }

        /// Adds what a screen asks for to `out`, in the program's terms; ends the screen if it
        /// asks for that.
        fn adopt(stack: *Self, entry: *Entry, cmd: Cmd, out: *Cmd) void {
            const quits = for (cmd.slice()) |item| {
                if (item == .quit) break true;
            } else false;
            const ends = quits and !stack.exiting and stack.entries.items.len > 1;
            for (cmd.slice()) |item| switch (item) {
                .quit => if (!ends) append(out, .quit),
                inline .work, .stream => |asked, kind| {
                    if (ends) {
                        unstartedIn(stack.gpa, entry.screen, asked.id, asked.arg);
                        continue;
                    }
                    var job = asked;
                    job.id = jobId(entry, asked.id);
                    append(out, @unionInit(Cmd.Item, @tagName(kind), job));
                },
                .cancel => |ids| append(out, .{ .cancel = .{
                    .first = jobId(entry, ids.first),
                    .last = jobId(entry, @max(ids.first, @min(ids.last, std.math.maxInt(u16)))),
                } }),
                inline .tick, .every => |tick, kind| {
                    if (ends) continue;
                    if (tick.latest) stack.forgetTimers(entry, .one(tick.id));
                    var timer = tick;
                    // Without memory for it the timer does not fire, as a key that finds none
                    // does nothing.
                    timer.id = stack.addTimer(entry, tick.id) orelse continue;
                    timer.latest = false;
                    append(out, @unionInit(Cmd.Item, @tagName(kind), timer));
                },
                // The program's own timer still fires, and finds nobody to tell.
                .cancel_timer => |ids| stack.forgetTimers(entry, ids),
                .handoff => if (!ends) {
                    stack.handoff_for = entry.number;
                    append(out, item);
                },
                .notify => if (!ends) {
                    stack.notify_for = entry.number;
                    append(out, item);
                },
                .clipboard => {
                    stack.copyFrom(entry);
                    append(out, item);
                },
                .copy => |text| {
                    // As above: the screen that owns it may end with this very command.
                    stack.copied.clearRetainingCapacity();
                    stack.copied.appendSlice(stack.gpa, text) catch {};
                    append(out, .clipboard);
                },
                else => append(out, item),
            };
            if (ends) stack.end(entry, out);
        }

        fn append(out: *Cmd, item: Cmd.Item) void {
            out.* = .batch(&.{ out.*, Cmd.one(item) });
        }

        fn jobId(entry: *const Entry, id: u32) u32 {
            if (id > std.math.maxInt(u16)) {
                std.debug.panic("tui.Stack: {t}'s job id {d} does not fit 16 bits", .{
                    entry.screen, id,
                });
            }
            const job: JobId = .{
                .id = @intCast(id),
                .tag = @backingInt(@as(Tag, entry.screen)),
                .number = entry.number,
            };
            return @bitCast(job);
        }

        fn addTimer(stack: *Self, entry: *const Entry, id: u32) ?u32 {
            const timer: Timer = .{ .outer = stack.next_timer, .number = entry.number, .id = id };
            stack.timers.append(stack.gpa, timer) catch return null;
            stack.next_timer +%= 1;
            return timer.outer;
        }

        fn forgetTimers(stack: *Self, entry: *const Entry, ids: Cmd.Ids) void {
            var i = stack.timers.items.len;
            while (i > 0) {
                i -= 1;
                const timer = stack.timers.items[i];
                if (timer.number == entry.number and ids.has(timer.id)) {
                    _ = stack.timers.orderedRemove(i);
                }
            }
        }

        fn copyFrom(stack: *Self, entry: *const Entry) void {
            stack.copied.clearRetainingCapacity();
            var text: Io.Writer.Allocating = .fromArrayList(stack.gpa, &stack.copied);
            defer stack.copied = text.toArrayList();
            switch (entry.screen) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "clipboard")) {
                    s.clipboard(&text.writer) catch {};
                } else @panic(@typeName(@TypeOf(s.*)) ++
                    " returned Cmd.clipboard but has no clipboard"),
            }
        }

        /// Takes `entry` off the stack, shows it to the screen it was over, and frees it.
        fn end(stack: *Self, entry: *Entry, out: *Cmd) void {
            defer stack.free(entry);
            const index = std.mem.indexOfScalar(*Entry, stack.entries.items, entry).?;
            _ = stack.entries.orderedRemove(index);
            stack.forgetTimers(entry, .{ .first = 0, .last = std.math.maxInt(u32) });
            append(out, .{ .cancel = .{
                .first = jobId(entry, 0),
                .last = jobId(entry, std.math.maxInt(u16)),
            } });
            if (index == 0) return;
            const below = stack.entries.items[index - 1];
            switch (below.screen) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "returned")) {
                    stack.adopt(below, s.returned(&entry.screen, stack), out);
                },
            }
        }

        pub fn view(stack: *const Self, w: *Io.Writer) !void {
            switch (stack.top().*) {
                inline else => |*s| try s.view(w),
            }
        }

        pub fn cursor(stack: *const Self) ?program.Cursor {
            return switch (stack.top().*) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "cursor")) s.cursor() else null,
            };
        }

        pub fn title(stack: *const Self) []const u8 {
            var i = stack.entries.items.len;
            while (i > 0) {
                i -= 1;
                switch (stack.entries.items[i].screen) {
                    inline else => |*s| if (@hasDecl(@TypeOf(s.*), "title")) {
                        const text = s.title();
                        if (text.len > 0) return text;
                    },
                }
            }
            return "";
        }

        pub fn progress(stack: *const Self) ansi.Progress {
            return switch (stack.top().*) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "progress")) s.progress() else .none,
            };
        }

        pub fn above(stack: *Self, w: *Io.Writer) !void {
            switch (stack.top().*) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "above")) try s.above(w),
            }
        }

        pub fn clipboard(stack: *const Self, w: *Io.Writer) !void {
            try w.writeAll(stack.copied.items);
        }

        pub fn notification(stack: *const Self) program.Notification {
            const entry = stack.find(stack.notify_for) orelse return .{ .title = "" };
            switch (entry.screen) {
                inline else => |*s| if (comptime @hasDecl(@TypeOf(s.*), "notification")) {
                    return s.notification();
                } else @panic(@typeName(@TypeOf(s.*)) ++
                    " returned Cmd.notify but has no notification"),
            }
        }

        pub fn handoff(stack: *Self, io: Io, id: u32) Cmd {
            var out: Cmd = .none;
            const entry = stack.find(stack.handoff_for) orelse return out;
            switch (entry.screen) {
                inline else => |*s| if (comptime @hasDecl(@TypeOf(s.*), "handoff")) {
                    stack.adopt(entry, s.handoff(io, id), &out);
                } else @panic(@typeName(@TypeOf(s.*)) ++
                    " returned Cmd.handoff but has no handoff"),
            }
            stack.settle(&out);
            return out;
        }

        pub fn useTheme(stack: *Self, theme: Theme) void {
            stack.theme = theme;
            for (stack.entries.items) |entry| switch (entry.screen) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "useTheme")) s.useTheme(theme),
            };
        }

        pub fn useMessages(stack: *Self, messages: *const Messages) void {
            stack.messages = messages;
            for (stack.entries.items) |entry| switch (entry.screen) {
                inline else => |*s| if (@hasDecl(@TypeOf(s.*), "useMessages")) {
                    s.useMessages(messages);
                },
            };
        }

        pub fn work(io: Io, gpa: Allocator, id: u32, arg: u64) Message {
            const job: JobId = @bitCast(id);
            switch (job.screen()) {
                inline else => |tag| {
                    const S = ScreenOf(tag);
                    if (comptime !@hasDecl(S, "work")) {
                        @panic(@typeName(S) ++ " returned Cmd.work but has no work");
                    } else return .{
                        .job = id,
                        .body = @unionInit(Body, @tagName(tag), S.work(io, gpa, job.id, arg)),
                    };
                },
            }
        }

        pub fn stream(io: Io, gpa: Allocator, id: u32, arg: u64, sink: program.Sink(Message)) void {
            const job: JobId = @bitCast(id);
            switch (job.screen()) {
                inline else => |tag| {
                    const S = ScreenOf(tag);
                    if (comptime !@hasDecl(S, "stream")) {
                        @panic(@typeName(S) ++ " returned Cmd.stream but has no stream");
                    } else {
                        const Relay = struct {
                            sink: program.Sink(Message),
                            id: u32,

                            fn send(context: *anyopaque, msg: S.Message) Allocator.Error!void {
                                const relay: *@This() = @ptrCast(@alignCast(context));
                                const body = @unionInit(Body, @tagName(tag), msg);
                                return relay.sink.send(.{ .job = relay.id, .body = body });
                            }
                        };
                        var relay: Relay = .{ .sink = sink, .id = id };
                        S.stream(io, gpa, job.id, arg, .{
                            .context = &relay,
                            .sendFn = Relay.send,
                        });
                    }
                },
            }
        }

        pub fn dropped(gpa: Allocator, message: Message) void {
            switch (message.body) {
                inline else => |payload, tag| {
                    const S = ScreenOf(tag);
                    if (@hasDecl(S, "dropped")) S.dropped(gpa, payload);
                },
            }
        }

        pub fn unstarted(gpa: Allocator, id: u32, arg: u64) void {
            const job: JobId = @bitCast(id);
            unstartedIn(gpa, job.screen(), job.id, arg);
        }

        fn unstartedIn(gpa: Allocator, of: Tag, id: u32, arg: u64) void {
            switch (of) {
                inline else => |tag| {
                    const S = ScreenOf(tag);
                    if (@hasDecl(S, "unstarted")) S.unstarted(gpa, id, arg);
                },
            }
        }
    };
}

const testing = std.testing;

/// The bottom screen of the tests: opens the others and notes how they ended.
const Menu = struct {
    answer: u32 = 0,
    asked: u32 = 0,
    size: program.Size = .{ .width = 0, .height = 0 },
    sizes: u32 = 0,
    ticks: u32 = 0,
    theme: ?Theme = null,
    keys: keymap.Keymap(enum { ask, leave }) = .{ .bindings = &.{
        .{ .keys = &.{"a"}, .action = .ask, .help = "ask" },
        .{ .keys = &.{"q"}, .action = .leave, .help = "leave" },
    } },

    pub fn start(_: *Menu) Cmd {
        return .tick(.fromMilliseconds(1000), 1);
    }

    pub fn update(m: *Menu, msg: program.Msg, stack: *TestStack) Cmd {
        switch (msg) {
            .key => |key| {
                if (key.matches("q")) return .quit;
                if (key.matches("a")) stack.push(.{ .ask = .{} }) catch {};
                if (key.matches("f")) {
                    stack.push(.{ .fetch = .{ .gpa = stack.gpa } }) catch {};
                }
                // Two at once: the last is on top, and both start.
                if (key.matches("2")) {
                    stack.push(.{ .ask = .{} }) catch {};
                    stack.push(.{ .ask = .{} }) catch {};
                }
            },
            .resize => |size| {
                m.size = size;
                m.sizes += 1;
            },
            .tick => |id| if (id == 1) {
                m.ticks += 1;
            },
            else => {},
        }
        return .none;
    }

    pub fn returned(m: *Menu, screen: *TestScreens, _: *TestStack) Cmd {
        switch (screen.*) {
            .ask => |*ask| if (ask.answer) |n| {
                m.answer = n;
                m.asked += 1;
            },
            else => {},
        }
        return .none;
    }

    pub fn title(_: *const Menu) []const u8 {
        return "menu";
    }

    pub fn useTheme(m: *Menu, theme: Theme) void {
        m.theme = theme;
    }

    pub fn view(m: *const Menu, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("menu {d}", .{m.answer});
    }
};

/// A plain component: it knows nothing of the stack, and quits when it has an answer.
const Ask = struct {
    answer: ?u32 = null,
    started: bool = false,
    width: u16 = 0,

    pub fn start(a: *Ask) Cmd {
        a.started = true;
        return .none;
    }

    pub fn update(a: *Ask, msg: program.Msg) Cmd {
        switch (msg) {
            .key => |key| {
                if (key.matches("esc")) return .quit;
                if (key.printable()) |c| {
                    a.answer = c - '0';
                    return .batch(&.{ .clipboard, .quit });
                }
            },
            .resize => |size| a.width = size.width,
            else => {},
        }
        return .none;
    }

    pub fn cursor(_: *const Ask) ?program.Cursor {
        return .{ .x = 4, .y = 0 };
    }

    pub fn clipboard(a: *const Ask, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("n{d}", .{a.answer.?});
    }

    pub fn view(a: *const Ask, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("ask {d}", .{a.width});
    }
};

/// Works, streams, and ticks, with ids the others use too, and owns memory.
const Fetch = struct {
    gpa: Allocator,
    got: std.ArrayList(u8) = .empty,

    pub const Message = []u8;
    var freed: u32 = 0;
    var dropped_count: u32 = 0;
    var unstarted_count: u32 = 0;

    pub fn start(_: *Fetch) Cmd {
        return .tick(.fromMilliseconds(1500), 1);
    }

    pub fn deinit(f: *Fetch) void {
        f.got.deinit(f.gpa);
        freed += 1;
    }

    pub fn update(f: *Fetch, msg: program.Message([]u8), stack: *TestStack) Cmd {
        switch (msg) {
            .key => |key| {
                if (key.matches("esc")) return .quit;
                if (key.matches("w")) return .work(1, 'w');
                if (key.matches("W")) return .workLatest(1, 'W');
                if (key.matches("s")) return .stream(2, 2);
                if (key.matches("d")) return .after(7, .fromMilliseconds(100));
                if (key.matches("D")) return .cancelTimer(7);
                if (key.matches("a")) stack.push(.{ .ask = .{} }) catch {};
                if (key.matches("c")) {
                    f.got.appendSlice(f.gpa, "own") catch {};
                    return .batch(&.{ .copy(f.got.items), .quit });
                }
                // Replaced: a new one in its place, whose job is none of the old one's.
                if (key.matches("r")) {
                    stack.push(.{ .fetch = .{ .gpa = f.gpa } }) catch {};
                    return .batch(&.{ .work(1, 'x'), .tick(.fromMilliseconds(1), 1), .quit });
                }
                if (key.matches("Q")) return stack.quit();
            },
            .app => |bytes| {
                defer f.gpa.free(bytes);
                f.got.appendSlice(f.gpa, bytes) catch {};
            },
            .tick => |id| f.got.print(f.gpa, "t{d}", .{id}) catch {},
            else => {},
        }
        return .none;
    }

    pub fn work(_: Io, gpa: Allocator, id: u32, arg: u64) []u8 {
        return std.fmt.allocPrint(gpa, "{c}{d}", .{ @as(u8, @intCast(arg)), id }) catch &.{};
    }

    pub fn stream(io: Io, gpa: Allocator, id: u32, arg: u64, sink: program.Sink([]u8)) void {
        for (0..arg) |_| {
            const bytes = work(io, gpa, id, 's');
            sink.send(bytes) catch gpa.free(bytes);
        }
    }

    pub fn dropped(gpa: Allocator, bytes: []u8) void {
        gpa.free(bytes);
        dropped_count += 1;
    }

    pub fn unstarted(_: Allocator, id: u32, _: u64) void {
        if (id == 1) unstarted_count += 1;
    }

    pub fn view(f: *const Fetch, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("got {s}", .{f.got.items});
    }
};

const TestScreens = union(enum) { menu: Menu, ask: Ask, fetch: Fetch };
const TestStack = Stack(TestScreens);
const Driver = @import("testing.zig").Driver(TestStack);

fn driver(options: program.Options) !Driver {
    Fetch.freed = 0;
    Fetch.dropped_count = 0;
    Fetch.unstarted_count = 0;
    const stack: TestStack = try .init(testing.allocator, .{ .menu = .{} });
    return .init(testing.allocator, stack, .{ .program = options });
}

test "a pushed screen takes the keys and the view, and hands itself back when it quits" {
    var d = try driver(.{ .size = .{ .width = 30, .height = 5 } });
    defer d.deinit();
    try d.expectFrame("menu 0");
    try d.press("a");
    try d.expectFrame("ask 30"); // started, and told the size
    try testing.expect(d.model().top().ask.started);
    try testing.expectEqual(4, TestStack.cursor(d.model()).?.x);
    try testing.expectEqualStrings("menu", d.model().title()); // it has none of its own
    try d.resize(.{ .width = 20, .height = 5 });
    try d.expectFrame("ask 20");
    try testing.expectEqual(1, d.model().bottom().menu.sizes);
    try d.press("7");
    try d.expectFrame("menu 7");
    // Told of the resize it missed; and the screen that is gone still copied.
    try testing.expectEqual(20, d.model().bottom().menu.size.width);
    try testing.expect(std.mem.indexOf(u8, d.outputBytes(), "\x1b]52;c;bjc=") != null);
    // Ended without an answer; and with two pushed at once, one uncovers the other.
    try d.press("a");
    try d.press("esc");
    try testing.expectEqual(1, d.model().bottom().menu.asked);
    try testing.expectEqual(2, d.model().bottom().menu.sizes);
    try d.press("2");
    try testing.expectEqual(3, d.model().depth());
    try d.press("8");
    try d.expectFrame("ask 20");
    try d.press("9");
    try d.expectFrame("menu 9");
    try testing.expectEqual(2, d.model().bottom().menu.asked); // `Ask` has no `returned`
    try testing.expect(!d.done());
    try d.press("q");
    try testing.expect(d.done());
}

test "a screen that copies its own text and ends has copied it" {
    var d = try driver(.{});
    defer d.deinit();
    try d.press("f");
    const freed = Fetch.freed;
    try d.press("c");
    try testing.expectEqual(freed + 1, Fetch.freed);
    try testing.expectEqualStrings("own", d.screen.clipboard.items);
}

test "jobs and timers reach the screen that asked, and none after it" {
    var d = try driver(.{});
    defer d.deinit();
    try d.press("f");
    try d.press("w");
    try d.press("s");
    try d.expectFrame("got w1s2s2");
    // Covered, it still gets its tick 1, and the menu its own.
    try d.press("a");
    try d.advance(.fromMilliseconds(1600));
    try testing.expectEqual(1, d.model().bottom().menu.ticks);
    try d.press("esc");
    try d.expectFrame("got w1s2s2t1");
    // `after` and `cancelTimer`, in the screen's own ids.
    try d.press("d");
    try d.advance(.fromMilliseconds(60));
    try d.press("d");
    try d.advance(.fromMilliseconds(60));
    try d.expectFrame("got w1s2s2t1");
    try d.advance(.fromMilliseconds(60));
    try d.expectFrame("got w1s2s2t1t7");
    try d.typeText("dD");
    try d.advance(.fromSeconds(1));
    try d.expectFrame("got w1s2s2t1t7");
    // `workLatest` in one go: the first never runs.
    try d.typeText("wW");
    try d.expectFrame("got w1s2s2t1t7W1");
    try testing.expectEqual(1, Fetch.unstarted_count);
    // Its timer pending and a job queued when it ends: neither reaches the next of its type.
    try d.typeText("dw\x1b[27u");
    try testing.expectEqual(2, Fetch.unstarted_count);
    try testing.expectEqual(1, Fetch.freed);
    try d.press("f");
    try d.advance(.fromMilliseconds(500));
    try d.expectFrame("got ");
}

test "a screen that pushes and quits is replaced, and one can end the program" {
    var d = try driver(.{});
    defer d.deinit();
    try d.press("f");
    try d.press("w");
    try d.press("r");
    try testing.expectEqual(2, d.model().depth());
    try testing.expectEqual(1, Fetch.freed);
    try testing.expectEqual(1, Fetch.unstarted_count); // it asked for a job as it left
    try d.advance(.fromMilliseconds(10));
    try d.expectFrame("got ");
    try d.press("Q");
    try testing.expect(d.done());
    try d.expectFrame("got ");
}

test "a message for a screen that is gone is dropped" {
    var d = try driver(.{});
    defer d.deinit();
    const bytes = try testing.allocator.dupe(u8, "late");
    try d.send(.{ .app = .{ .job = 0xffff_0000, .body = .{ .fetch = bytes } } });
    try testing.expectEqual(1, Fetch.dropped_count);
    try d.expectFrame("menu 0");
    try d.send(.{ .tick = 1 }); // the menu's id, but not the stack's
    try testing.expectEqual(0, d.model().bottom().menu.ticks);
}

test "the theme reaches every screen, and the help line is the top one's" {
    var d = try driver(.{ .theme = .charm });
    defer d.deinit();
    try testing.expectEqual(Theme.charm_dark.title, d.model().bottom().menu.theme.?.title);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try d.model().writeHelp(&out.writer, .{ .help_style = .{}, .separator_style = .{} });
    try testing.expectEqualStrings("a ask • q leave", out.written());
    try d.press("a");
    try d.model().writeHelp(&out.writer, .{});
    try testing.expectEqualStrings("a ask • q leave", out.written()); // `Ask` has no keys
}

test "a stack survives a monkey, and running for real" {
    const make = struct {
        fn make(gpa: Allocator) !TestStack {
            return .init(gpa, .{ .menu = .{} });
        }
    }.make;
    try @import("testing.zig").monkey(TestStack, make, .{
        .steps = 1000,
        .keys = &.{ "f", "w", "W", "s", "d", "r", "2", "5" },
    });
    testing.refAllDecls(program.Program(TestStack));
}
