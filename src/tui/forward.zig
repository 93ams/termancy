//! The declarations a model that wraps another passes on to it, so `Program` treats the
//! wrapper as it would the model inside: `Forward(Wrapper, Model, "model")` has one for
//! each of `Model`'s optional declarations (see `Program`'s file header), and the wrapper
//! re-exports the ones it does not make its own.
//!
//! ```zig
//! const F = tui.Forward(Self, Model, "model");
//! pub const Message = F.Message;
//! pub const start = F.start;
//! pub const work = F.work;
//! // ... cursor, title, clipboard, filter, above, progress, notification, handoff,
//! // stream, dropped, unstarted, useMessages
//! ```
//!
//! Zig cannot declare something only when `Model` has it, so a wrapper always has them:
//! each does what the program does without it (nothing, no cursor, no title), and one the
//! program only calls on a command the model returned panics there, naming `Model`, as the
//! program would. Not forwarded: `askPlainly`, since a wrapper is drawn; `useTheme`,
//! `deinit`, `update`, and `view`, which a wrapper has of its own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const program = @import("Program.zig");
const Cmd = program.Cmd;
const ansi = @import("term").ansi;
const Messages = @import("Messages.zig");

pub fn Forward(comptime Wrapper: type, comptime Model: type, comptime field: []const u8) type {
    return struct {
        pub const Message = if (@hasDecl(Model, "Message")) Model.Message else void;
        const Msg = program.Message(Message);
        const name = @typeName(Model);

        fn inner(w: *Wrapper) *Model {
            return &@field(w, field);
        }

        fn innerConst(w: *const Wrapper) *const Model {
            return &@field(w, field);
        }

        pub fn start(w: *Wrapper) Cmd {
            return if (@hasDecl(Model, "start")) inner(w).start() else .none;
        }

        pub fn cursor(w: *const Wrapper) ?program.Cursor {
            return if (@hasDecl(Model, "cursor")) innerConst(w).cursor() else null;
        }

        pub fn title(w: *const Wrapper) []const u8 {
            return if (@hasDecl(Model, "title")) innerConst(w).title() else "";
        }

        pub fn progress(w: *const Wrapper) ansi.Progress {
            return if (@hasDecl(Model, "progress")) innerConst(w).progress() else .none;
        }

        pub fn notification(w: *const Wrapper) program.Notification {
            if (comptime !@hasDecl(Model, "notification")) {
                @panic(name ++ " returned Cmd.notify but has no notification");
            } else return innerConst(w).notification();
        }

        pub fn filter(w: *Wrapper, msg: Msg) ?Msg {
            return if (@hasDecl(Model, "filter")) inner(w).filter(msg) else msg;
        }

        pub fn above(w: *Wrapper, out: *Io.Writer) !void {
            if (@hasDecl(Model, "above")) try inner(w).above(out);
        }

        pub fn clipboard(w: *const Wrapper, out: *Io.Writer) !void {
            if (@hasDecl(Model, "clipboard")) try innerConst(w).clipboard(out);
        }

        pub fn useMessages(w: *Wrapper, messages: *const Messages) void {
            if (@hasDecl(Model, "useMessages")) inner(w).useMessages(messages);
        }

        pub fn handoff(w: *Wrapper, io: Io, id: u32) Cmd {
            if (comptime !@hasDecl(Model, "handoff")) {
                @panic(name ++ " returned Cmd.handoff but has no handoff");
            } else return inner(w).handoff(io, id);
        }

        pub fn work(gpa: Allocator, io: Io, id: u32, arg: u64) Message {
            if (comptime !@hasDecl(Model, "work")) {
                @panic(name ++ " returned Cmd.work but has no work");
            } else return Model.work(gpa, io, id, arg);
        }

        pub fn stream(gpa: Allocator, io: Io, id: u32, arg: u64, sink: program.Sink(Message)) void {
            if (comptime !@hasDecl(Model, "stream")) {
                @panic(name ++ " returned Cmd.stream but has no stream");
            } else Model.stream(gpa, io, id, arg, sink);
        }

        pub fn dropped(gpa: Allocator, msg: Message) void {
            if (@hasDecl(Model, "dropped")) Model.dropped(gpa, msg);
        }

        pub fn unstarted(gpa: Allocator, id: u32, arg: u64) void {
            if (@hasDecl(Model, "unstarted")) Model.unstarted(gpa, id, arg);
        }
    };
}

const testing = std.testing;

/// Counts its keys, works in the background, drops odd keys, and has a cursor.
const Busy = struct {
    keys: u32 = 0,
    sum: u64 = 0,

    pub const Message = u64;

    pub fn update(b: *Busy, msg: program.Message(u64)) Cmd {
        switch (msg) {
            .key => {
                b.keys += 1;
                return .work(0, b.keys);
            },
            .app => |n| b.sum += n,
            else => {},
        }
        return .none;
    }

    pub fn work(_: Allocator, _: Io, _: u32, arg: u64) u64 {
        return arg * 10;
    }

    pub fn filter(_: *Busy, msg: program.Message(u64)) ?program.Message(u64) {
        if (msg == .key and msg.key.matches("x")) return null;
        return msg;
    }

    pub fn cursor(_: *const Busy) ?program.Cursor {
        return .{ .x = 1, .y = 0 };
    }

    pub fn view(b: *const Busy, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{d} {d}", .{ b.keys, b.sum });
    }
};

/// A wrapper that adds nothing.
const Plain = struct {
    model: Busy = .{},

    const F = Forward(@This(), Busy, "model");
    pub const Message = F.Message;
    pub const start = F.start;
    pub const cursor = F.cursor;
    pub const title = F.title;
    pub const progress = F.progress;
    pub const notification = F.notification;
    pub const filter = F.filter;
    pub const above = F.above;
    pub const clipboard = F.clipboard;
    pub const useMessages = F.useMessages;
    pub const handoff = F.handoff;
    pub const work = F.work;
    pub const stream = F.stream;
    pub const dropped = F.dropped;
    pub const unstarted = F.unstarted;

    pub fn update(p: *@This(), msg: program.Message(u64)) Cmd {
        return p.model.update(msg);
    }

    pub fn view(p: *const @This(), w: *Io.Writer) Io.Writer.Error!void {
        try p.model.view(w);
    }
};

test "a wrapper forwards background work, the filter, and the cursor" {
    var d: @import("testing.zig").Driver(Plain) = try .init(testing.allocator, .{}, .{});
    defer d.deinit();
    try d.typeText("axb");
    try d.expectFrame("2 30");
    try testing.expectEqual(Plain.cursor(d.model()).?.x, 1);
}
