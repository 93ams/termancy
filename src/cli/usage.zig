//! Local usage counts (`App.usage_stats`): which commands and flags are used, kept in a
//! file in the app's state directory (`dirs.zig`) and never sent anywhere. Each run that
//! reaches a command appends one line, the command's path and the flags given on its
//! command line, without their values: `deploy --force --env`. `<app> __usage` adds them
//! up. Errors are ignored: counts are not worth failing a command for. Internal.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const parse = @import("parse.zig");
const dirs = @import("dirs.zig");

/// The hidden command that prints the counts.
pub const command = "__usage";

// shortcut: the file grows a line per run (some tens of bytes); fold it into counts when
// someone runs an app hundreds of thousands of times.
fn path(arena: Allocator, environ: *const std.process.Environ.Map, app: []const u8) ?[]const u8 {
    const dir = dirs.of(arena, environ, builtin.os.tag, .state, app) catch return null;
    return std.fs.path.join(arena, &.{ dir, "usage" }) catch null;
}

/// The line `result` adds: its command path below the root, then each flag given on the
/// command line, once.
pub fn line(arena: Allocator, result: parse.Result) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (result.path[1..], 0..) |cmd, i| {
        if (i > 0) try text.append(arena, ' ');
        try text.appendSlice(arena, cmd.name);
    }
    for (result.occurrences, 0..) |occurrence, i| {
        if (occurrence.source != .argv) continue;
        const seen = for (result.occurrences[0..i]) |before| {
            if (before.source == .argv and before.flag == occurrence.flag) break true;
        } else false;
        if (seen) continue;
        try text.print(arena, " --{s}", .{occurrence.flag.name});
    }
    try text.append(arena, '\n');
    return text.items;
}

/// Appends `result`'s line to the app's usage file, under an exclusive lock so that
/// processes running at once do not interleave.
pub fn record(
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    app: []const u8,
    result: parse.Result,
) void {
    const file_path = path(arena, environ, app) orelse return;
    const text = line(arena, result) catch return;
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(file_path)) |dir| cwd.createDirPath(io, dir) catch return;
    const file = cwd.createFile(io, file_path, .{ .truncate = false }) catch return;
    defer file.close(io);
    // Another process appending now: this run goes uncounted rather than wait.
    if (!(file.tryLock(io, .exclusive) catch false)) return;
    const end = file.length(io) catch return;
    file.writePositionalAll(io, text, end) catch {};
}

/// Writes the counts in the usage file, most used first: each command, then each of its
/// flags.
pub fn report(
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    app: []const u8,
    out: *Io.Writer,
) (Allocator.Error || Io.Writer.Error)!void {
    const file_path = path(arena, environ, app) orelse return;
    const text = Io.Dir.cwd().readFileAlloc(io, file_path, arena, .limited(64 << 20)) catch "";
    try writeCounts(arena, text, out);
}

fn writeCounts(arena: Allocator, text: []const u8, out: *Io.Writer) !void {
    var counts: std.StringArrayHashMapUnmanaged(u64) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |entry| {
        if (entry.len == 0) continue;
        const flags_at = std.mem.indexOf(u8, entry, " --") orelse entry.len;
        const name = entry[0..flags_at];
        const shown = if (name.len == 0) "(root)" else name;
        (try counts.getOrPutValue(arena, shown, 0)).value_ptr.* += 1;
        var flags = std.mem.tokenizeScalar(u8, entry[flags_at..], ' ');
        while (flags.next()) |flag| {
            const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ shown, flag });
            (try counts.getOrPutValue(arena, key, 0)).value_ptr.* += 1;
        }
    }
    const Order = struct {
        keys: []const []const u8,
        values: []const u64,
        pub fn lessThan(o: @This(), a: usize, b: usize) bool {
            if (o.values[a] != o.values[b]) return o.values[a] > o.values[b];
            return std.mem.lessThan(u8, o.keys[a], o.keys[b]);
        }
    };
    counts.sort(Order{ .keys = counts.keys(), .values = counts.values() });
    for (counts.keys(), counts.values()) |key, count| {
        try out.print("{d:>6}  {s}\n", .{ count, key });
    }
}

const testing = std.testing;

test writeCounts {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const text = "deploy --force\ndeploy\nlist\n\ndeploy --force --env\n";
    try writeCounts(arena.allocator(), text, &out.writer);
    try testing.expectEqualStrings(
        \\     3  deploy
        \\     2  deploy --force
        \\     1  deploy --env
        \\     1  list
        \\
    , out.written());
}
