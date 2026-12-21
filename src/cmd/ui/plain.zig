//! Plain prompts for the interactive commands, for screen readers and terminals that
//! cannot redraw: with `ACCESSIBLE` set to a true value (as huh's accessible mode), a
//! question is a line of text, choices are numbered, and the answer is a typed line.
//! Nothing is redrawn, erased, or colored, so every line can be read aloud as it comes.

const std = @import("std");
const cli = @import("cli");
const tui = @import("tui");
const term = @import("term.zig");
const Io = std.Io;

/// Whether `ACCESSIBLE` asks for plain prompts (`tui.plain.wanted`).
pub fn wanted(ctx: *const cli.Context) bool {
    return tui.plain.wanted(ctx.environ);
}

/// The terminal's lines: questions out, answers in, asked as `tui.plain.Lines` asks.
pub const Session = struct {
    terminal: tui.Terminal,
    out_buffer: [1024]u8 = undefined,
    in_buffer: [1024]u8 = undefined,
    reader: Io.File.Reader = undefined,
    lines: tui.plain.Lines = undefined,

    /// Opens the terminal (as the drawing commands do); fails with a usage error without
    /// one. `session` must not move afterwards.
    pub fn open(session: *Session, ctx: *cli.Context) !void {
        session.terminal = tui.Terminal.open(ctx.io, &session.out_buffer) catch |err| switch (err) {
            error.NotATerminal => return term.noTerminal(ctx),
            error.Canceled => return error.Canceled,
        };
        session.reader = session.terminal.input.readerStreaming(ctx.io, &session.in_buffer);
        session.lines = .{
            .arena = ctx.arena,
            .in = &session.reader.interface,
            .out = session.terminal.writer(),
            .terminal = .{ .io = ctx.io, .input = session.terminal.input },
        };
    }

    pub fn close(session: *Session) void {
        session.terminal.close();
    }

    /// The indexes of the items chosen, in the order typed: one, or (with `limit` above 1)
    /// up to `limit`. An empty answer takes `preset` when there is one. Null when the
    /// input ends.
    pub fn choose(
        session: *Session,
        header: []const u8,
        items: []const []const u8,
        limit: usize,
        preset: []const usize,
    ) !?[]usize {
        return session.lines.choose(header, items, .{ .limit = limit, .preset = preset });
    }

    /// Yes or no; an empty answer is `default`. Null when the input ends.
    pub fn confirm(session: *Session, question: []const u8, default: bool) !?bool {
        return session.lines.confirm(question, default);
    }

    /// Lines of text, until an empty line twice in a row or the end of input; with
    /// nothing typed, `value`.
    pub fn text(
        session: *Session,
        header: []const u8,
        placeholder: []const u8,
        value: []const u8,
    ) ![]const u8 {
        return session.lines.text(header, placeholder, value);
    }

    /// A line of text, hidden when `secret`; an empty answer is `value`. Null when the
    /// input ends.
    pub fn input(
        session: *Session,
        label: []const u8,
        value: []const u8,
        secret: bool,
    ) !?[]const u8 {
        return session.lines.input(label, value, secret);
    }
};
