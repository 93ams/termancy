//! Checks that the Zig code in the documents compiles: every ```zig block must be, line for
//! line, in one of the source files given, which the build compiles. Spacing does not count. An empty
//! line stands for any lines, and so does what a line has from `...` on.
//!
//!     check docs/a.md docs/b.md -- test/docs/a.zig examples/x/main.zig

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const split = for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) break i;
    } else return error.BadArgument;
    var sources: std.ArrayList([]const []const u8) = .empty;
    for (args[split + 1 ..]) |path| try sources.append(arena, try linesOf(arena, init.io, path));
    var failed = false;
    for (args[1..split]) |path| {
        const doc = try linesOf(arena, init.io, path);
        var at: usize = 0;
        while (nextBlock(doc, &at)) |block| {
            for (sources.items) |source| {
                if (isIn(source, doc[block[0]..block[1]])) break;
            } else {
                failed = true;
                std.debug.print("{s}:{d}: no file under test/docs or examples has this code\n", .{
                    path, block[0] + 1,
                });
            }
        }
    }
    return @intFromBool(failed);
}

fn linesOf(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const copy = try arena.dupe(u8, std.mem.trim(u8, line, " \t\r"));
        try lines.append(arena, copy[0..std.mem.collapseRepeats(u8, copy, ' ').len]);
    }
    return lines.items;
}

/// The lines of the next block at or after `at`, which moves past it.
fn nextBlock(doc: []const []const u8, at: *usize) ?[2]usize {
    while (at.* < doc.len) {
        const line = doc[at.*];
        at.* += 1;
        if (!std.mem.eql(u8, line, "```zig")) continue;
        const start = at.*;
        while (at.* < doc.len and !std.mem.eql(u8, doc[at.*], "```")) at.* += 1;
        defer at.* += 1;
        return .{ start, at.* };
    }
    return null;
}

fn isIn(source: []const []const u8, block: []const []const u8) bool {
    for (0..source.len) |i| if (startsWith(source[i..], block)) return true;
    return false;
}

fn startsWith(source: []const []const u8, block: []const []const u8) bool {
    if (block.len == 0) return true;
    const gap = if (block[0].len == 0) 0 else std.mem.indexOf(u8, block[0], "...");
    if (gap) |dots| if (isLeftOut(block[0], dots)) {
        if (source.len == 0 or !std.mem.startsWith(u8, source[0], std.mem.trimEnd(u8, block[0][0..dots], " "))) return false;
        for (0..source.len + 1) |i| if (startsWith(source[i..], block[1..])) return true;
        return false;
    };
    if (source.len == 0 or !std.mem.eql(u8, source[0], block[0])) return false;
    return startsWith(source[1..], block[1..]);
}

/// Whether the `...` at `dots` is not within a comment or a string.
fn isLeftOut(line: []const u8, dots: usize) bool {
    const before = line[0..dots];
    return std.mem.indexOf(u8, before, "//") == null and
        std.mem.countScalar(u8, before, '"') % 2 == 0;
}

test isIn {
    const source = [_][]const u8{ "a", "b(x);", "c", "d" };
    try std.testing.expect(isIn(&source, &.{ "b(x);", "c" }));
    try std.testing.expect(isIn(&source, &.{ "a", "b...", "d" }));
    try std.testing.expect(isIn(&source, &.{ "a", "", "d" }));
    try std.testing.expect(!isIn(&source, &.{ "a", "c" }));
    try std.testing.expect(!isIn(&source, &.{ "c", "", "a" }));
    try std.testing.expect(!isIn(&source, &.{ "a // ...", "d" }));
}
