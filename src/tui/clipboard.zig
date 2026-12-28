//! The system clipboard, with the system's own tools: read, which `Cmd.paste` falls back to
//! when the terminal does not answer (`Options.read_clipboard`), and written, beside asking
//! the terminal to, which many ignore without saying so (`Options.write_clipboard`).
//! `tui.run` sets both.
//!
//! macOS has `pbpaste` and `pbcopy`; Windows, PowerShell's `Get-Clipboard` and
//! `Set-Clipboard`; elsewhere `wl-paste` and `wl-copy` (Wayland), `xclip` or `xsel` (X11), and
//! `powershell.exe` last (WSL), the first that works winning. A program reads the clipboard
//! only for the user's own action (`Cmd.paste`): it may hold passwords.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proctree = @import("proctree");
const plain = @import("plain.zig");

/// The most text read.
const max_bytes = 4 << 20;

/// How long one tool may take.
const timeout: Io.Duration = .fromSeconds(2);

const windows_command = "[Console]::OutputEncoding=[Text.Encoding]::UTF8;" ++
    "[Console]::Out.Write((Get-Clipboard -Raw))";

/// The commands tried, in order, on this system.
const commands: []const []const []const u8 = switch (builtin.os.tag) {
    .macos, .ios => &.{&.{"pbpaste"}},
    .windows => &.{&.{ "powershell", "-NoProfile", "-Command", windows_command }},
    else => &.{
        &.{ "wl-paste", "--no-newline" },
        &.{ "xclip", "-selection", "clipboard", "-o" },
        &.{ "xsel", "--clipboard", "--output" },
        &.{ "powershell.exe", "-NoProfile", "-Command", windows_command },
    },
};

/// How long all the tools may take to copy, in the background: PowerShell is slow to start on a
/// busy machine. A program that quits waits this long at most.
const copy_timeout: Io.Duration = .fromSeconds(5);

/// Reads the text as the UTF-8 it is, whatever the console's code page.
const windows_copy = "Set-Clipboard -Value ([IO.StreamReader]::new(" ++
    "[Console]::OpenStandardInput(),[Text.Encoding]::UTF8).ReadToEnd())";

/// The commands that copy their standard input, tried in order.
const copy_commands: []const []const []const u8 = switch (builtin.os.tag) {
    // Without a locale, `pbcopy` takes the text for Mac Roman.
    .macos, .ios => &.{&.{ "env", "LC_CTYPE=UTF-8", "pbcopy" }},
    .windows => &.{&.{ "powershell", "-NoProfile", "-Command", windows_copy }},
    else => &.{
        &.{"wl-copy"},
        &.{ "xclip", "-selection", "clipboard" },
        &.{ "xsel", "--clipboard", "--input" },
        &.{ "powershell.exe", "-NoProfile", "-Command", windows_copy },
    },
};

/// `write`, where the system's clipboard is the user's: null over SSH, where it is another
/// machine's, and with a true `TERMANCY_NO_SYSTEM_CLIPBOARD`, which `testing.Terminal` sets
/// so that a test leaves the clipboard alone.
pub fn writerFor(environ: *const std.process.Environ.Map) ?*const fn (Io, []const u8) bool {
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_TTY" }) |name|
        if (environ.get(name)) |value| if (value.len > 0) return null;
    if (environ.get("TERMANCY_NO_SYSTEM_CLIPBOARD")) |value|
        if (plain.parseBool(value) orelse (value.len > 0)) return null;
    return write;
}

/// Puts `text` on the clipboard; false when no tool could, or it was canceled.
pub fn write(io: Io, text: []const u8) bool {
    return writeWith(io, text, copy_commands);
}

/// Gives `text` to the first of `tools` that succeeds.
fn writeWith(io: Io, text: []const u8, tools: []const []const []const u8) bool {
    const begun: Io.Timestamp = .now(io, .awake);
    for (tools) |argv| {
        const Race = union(enum) { copied: bool, late: Io.Cancelable!void };
        var slots: [2]Race = undefined;
        var race: Io.Select(Race) = .init(io, &slots);
        defer race.cancelDiscard();
        race.concurrent(.copied, copyWith, .{ io, text, argv }) catch return false;
        const spent = begun.untilNow(io, .awake).nanoseconds;
        const left: Io.Duration = .fromNanoseconds(@max(copy_timeout.nanoseconds - spent, 0));
        race.concurrent(.late, Io.sleep, .{ io, left, .awake }) catch return false;
        switch (race.await() catch return false) {
            .copied => |copied| if (copied) return true,
            .late => return false,
        }
    }
    return false;
}

fn copyWith(io: Io, text: []const u8, argv: []const []const u8) bool {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        // Not pipes: on X11 and Wayland the tool leaves a process behind that serves the text.
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return false;
    defer child.kill(io);
    child.stdin.?.writeStreamingAll(io, text) catch return false;
    child.stdin.?.close(io);
    child.stdin = null;
    const term = proctree.waitFor(&child, io) catch return false;
    return term.success();
}

/// The clipboard's text, owned by the caller; null when no tool could read it.
pub fn read(gpa: Allocator, io: Io) ?[]u8 {
    return readFrom(gpa, io, commands);
}

/// The output of the first of `tools` that succeeds, owned by the caller.
fn readFrom(gpa: Allocator, io: Io, tools: []const []const []const u8) ?[]u8 {
    for (tools) |argv| {
        const result = std.process.run(gpa, io, .{
            .argv = argv,
            .stdout_limit = .limited(max_bytes),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = timeout, .clock = .awake } },
        }) catch continue;
        gpa.free(result.stderr);
        if (result.term.success()) return result.stdout;
        gpa.free(result.stdout);
    }
    return null;
}

test "the first tool that works gives the text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const text = readFrom(gpa, io, &.{
        &.{"termancy-no-such-tool"},
        &.{ "sh", "-c", "exit 1" },
        &.{ "printf", "copied\\nlines" },
    }).?;
    defer gpa.free(text);
    try std.testing.expectEqualStrings("copied\nlines", text);
    try std.testing.expectEqual(null, readFrom(gpa, io, &.{&.{ "sh", "-c", "exit 1" }}));
}

test "the first tool that works is given the text, more than a pipe holds too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const text: [200_000]u8 = @splat('x');
    try std.testing.expect(writeWith(io, &text, &.{
        &.{"termancy-no-such-tool"},
        &.{ "sh", "-c", "exit 1" },
        &.{ "sh", "-c", "cat > \"$1/copied\"; sleep 5 &", "sh", dir },
    }));
    const copied = try tmp.dir.readFileAlloc(io, "copied", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings(&text, copied);
    try std.testing.expect(!writeWith(io, "text", &.{&.{ "sh", "-c", "exit 1" }}));
}

test "copying is canceled with its tool" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const begun: Io.Timestamp = .now(io, .awake);
    var copying = try io.concurrent(writeWith, .{ io, "text", &.{
        &.{ "sleep", "60" }, &.{ "sleep", "61" },
    } });
    try io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expect(!copying.cancel(io));
    try std.testing.expect(begun.untilNow(io, .awake).toSeconds() < 4);
}

test writerFor {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try std.testing.expectEqual(write, writerFor(&environ).?);
    try environ.put("TERMANCY_NO_SYSTEM_CLIPBOARD", "1");
    try std.testing.expectEqual(null, writerFor(&environ));
    try environ.put("TERMANCY_NO_SYSTEM_CLIPBOARD", "0");
    try std.testing.expect(writerFor(&environ) != null);
    try environ.put("SSH_CONNECTION", "192.0.2.1 5 192.0.2.2 22");
    try std.testing.expectEqual(null, writerFor(&environ));
}
