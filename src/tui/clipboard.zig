//! The system clipboard, read with the system's own tools: what `Cmd.paste` falls back to
//! when the terminal does not answer (`Options.read_clipboard`, which `tui.run` sets).
//!
//! macOS has `pbpaste`; Windows, PowerShell's `Get-Clipboard`; elsewhere `wl-paste`
//! (Wayland), `xclip` or `xsel` (X11), and `powershell.exe` last (WSL), the first that
//! works winning. A program reads the clipboard only for the user's own action
//! (`Cmd.paste`): it may hold passwords.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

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

/// The clipboard's text, owned by the caller; null when no tool could read it.
pub fn read(io: Io, gpa: Allocator) ?[]u8 {
    return readFrom(io, gpa, commands);
}

/// The output of the first of `tools` that succeeds, owned by the caller.
fn readFrom(io: Io, gpa: Allocator, tools: []const []const []const u8) ?[]u8 {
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
    const text = readFrom(io, gpa, &.{
        &.{"termancy-no-such-tool"},
        &.{ "sh", "-c", "exit 1" },
        &.{ "printf", "copied\\nlines" },
    }).?;
    defer gpa.free(text);
    try std.testing.expectEqualStrings("copied\nlines", text);
    try std.testing.expectEqual(null, readFrom(io, gpa, &.{&.{ "sh", "-c", "exit 1" }}));
}
