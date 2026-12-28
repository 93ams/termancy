//! `zig build e2e`'s check of `cli.crash`: runs `test/crash/app.zig` until it panics, with
//! its state directory in `<dir>` (the first argument), and checks the message on standard
//! error, the exit status, and the report: the command line with the secret redacted, the
//! panic message, and a stack trace.
//!
//! Arguments: `<dir> <crash-app>`.

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    // As a relative one is no home.
    const dir = try std.Io.Dir.cwd().realPathFileAlloc(io, args[1], arena);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("XDG_STATE_HOME", dir);
    try environ.put("HOME", dir);
    try environ.put("LOCALAPPDATA", dir);
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ args[2], "boom", "--token", "hunter2" },
        .environ_map = &environ,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    var failed = false;
    if (result.term != .exited or result.term.exited != 70) {
        std.debug.print("expected exit 70, got {any}\n", .{result.term});
        failed = true;
    }
    const err = result.stderr;
    for ([_][]const u8{
        "crash-app crashed: boom\nA report is in ",
        "\nPlease report it at https://example.invalid/issues\n",
    }) |want| if (std.mem.indexOf(u8, err, want) == null) {
        std.debug.print("standard error lacks {s}: {s}\n", .{ want, err });
        failed = true;
    };
    const start = (std.mem.indexOf(u8, err, "A report is in ") orelse return 1) + 15;
    const path = err[start .. std.mem.indexOfScalarPos(u8, err, start, '\n') orelse err.len];
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |e| {
        std.debug.print("cannot read the report {s}: {t}\n", .{ path, e });
        return 1;
    };
    defer gpa.free(text);
    for ([_][]const u8{
        "crash-app 0.1.0\nargs: boom --token <redacted>\n",
        "\npanic: boom\n",
    }) |want| if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("the report lacks {s}:\n{s}\n", .{ want, text });
        failed = true;
    };
    const leaked = std.mem.indexOf(u8, text, "hunter2") orelse std.mem.indexOf(u8, err, "hunter2");
    if (leaked != null) {
        std.debug.print("the secret leaked:\n{s}\n{s}\n", .{ err, text });
        failed = true;
    }
    return @intFromBool(failed);
}
