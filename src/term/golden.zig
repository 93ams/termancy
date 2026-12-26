//! Golden files: output checked against a file kept with the tests, and the file rewritten
//! instead when asked (`TERMANCY_UPDATE_GOLDEN=1 zig build test`), with a diff of each file
//! it changed. Escape sequences are written out as text (`\x1b[1m`), so golden files of
//! styled output read and diff as text. Under CI (`CI` set) nothing is rewritten: a
//! difference fails, as without the variable.
//!
//! ```zig
//! test "help" {
//!     try term.golden.expect(std.testing.io, "testdata/help.golden", output, .{});
//! }
//! ```
//!
//! An expectation written in the test itself cannot be rewritten; `expectInline` prints the
//! new text as a Zig literal to paste over it instead.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const diff = @import("diff.zig");

/// The variable that makes `expect` rewrite golden files instead of comparing.
pub const update_variable = "TERMANCY_UPDATE_GOLDEN";

/// How `expect` compares.
pub const Options = struct {
    /// Rewrite the file; when null, as `TERMANCY_UPDATE_GOLDEN` says (in tests, not under
    /// CI).
    update: ?bool = null,
    /// Write control characters out as text (`\x1b`); off, the bytes as they are.
    escape: bool = true,
};

/// What `expect` fails with.
pub const Error = error{GoldenMismatch} || Allocator.Error || Io.Cancelable;

/// Compares `actual` with the golden file at `path` (relative to the working directory),
/// or rewrites it when updating, printing what changed. A missing file is a mismatch that
/// says how to make it. On a mismatch, the lines that differ are printed (to standard
/// error).
pub fn expect(io: Io, path: []const u8, actual: []const u8, options: Options) Error!void {
    return compare(io, path, actual, options, true, .{ .update = updateRequested(), .ci = inCi() });
}

/// What the environment asks of `compare`.
const Asked = struct { update: bool, ci: bool };

/// `expect`, printing why it fails, and what it rewrote, only when `report` is set.
fn compare(
    io: Io,
    path: []const u8,
    actual: []const u8,
    options: Options,
    report: bool,
    asked: Asked,
) Error!void {
    const gpa = std.heap.page_allocator;
    const text = if (options.escape) try escape(gpa, actual) else try gpa.dupe(u8, actual);
    defer gpa.free(text);
    const by_env = options.update == null and asked.update;
    const update = options.update orelse asked.update;
    const cwd = Io.Dir.cwd();
    const expected: ?[]u8 = cwd.readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => if (update) null else {
            if (report) std.debug.print("golden: cannot read {s} ({s}); run with {s}=1 to write it\n", .{
                path, @errorName(err), update_variable,
            });
            return error.GoldenMismatch;
        },
    };
    defer if (expected) |e| gpa.free(e);
    if (expected) |e| if (std.mem.eql(u8, e, text)) return;
    if (by_env and asked.ci) {
        if (report) std.debug.print("golden: {s} differs; not rewritten under CI\n", .{path});
        return error.GoldenMismatch;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    if (expected) |e| _ = diff.unified(arena.allocator(), &out.writer, path, e, "actual", text, .{
        .context = 2,
    }) catch return error.OutOfMemory;
    if (update) {
        if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch {};
        cwd.writeFile(io, .{ .sub_path = path, .data = text }) catch |err| {
            if (report) std.debug.print("golden: cannot write {s}: {t}\n", .{ path, err });
            return error.GoldenMismatch;
        };
        // Said only when the environment asked, so a test that writes one stays quiet.
        if (report and by_env) {
            if (expected == null) {
                std.debug.print("golden: wrote {s}\n", .{path});
            } else std.debug.print("golden: updated {s}:\n{s}", .{ path, out.written() });
        }
        return;
    }
    if (report) std.debug.print("golden: {s} differs ({s}=1 updates it):\n{s}", .{
        path, update_variable, out.written(),
    });
    return error.GoldenMismatch;
}

/// Whether a test should rewrite what it compares with: `TERMANCY_UPDATE_GOLDEN` is set, and
/// not under CI. For expectations kept elsewhere than in a golden file.
pub fn updating() bool {
    return updateRequested() and !inCi();
}

fn updateRequested() bool {
    if (!builtin.is_test) return false;
    return std.testing.environ.containsUnempty(
        std.heap.page_allocator,
        update_variable,
    ) catch false;
}

/// Whether `CI` is set to anything but `false` or `0`, as CI services set it.
fn inCi() bool {
    if (!builtin.is_test) return false;
    const gpa = std.heap.page_allocator;
    const value = std.testing.environ.getAlloc(gpa, "CI") catch return false;
    defer gpa.free(value);
    return isOn(value);
}

fn isOn(value: []const u8) bool {
    return value.len > 0 and !std.mem.eql(u8, value, "false") and !std.mem.eql(u8, value, "0");
}

/// Fails unless `actual` is `expected`, as `std.testing.expectEqualStrings` does. When
/// updating is asked for (`TERMANCY_UPDATE_GOLDEN`), it also prints `actual` as a Zig
/// string literal to paste over the expected one, which lives in the test's source.
pub fn expectInline(expected: []const u8, actual: []const u8) !void {
    std.testing.expectEqualStrings(expected, actual) catch |err| {
        if (updateRequested()) std.debug.print(
            "golden: an inline expectation differs; replace it with:\n{f}\n",
            .{std.fmt.Alt([]const u8, writeLiteral){ .data = actual }},
        );
        return err;
    };
}

/// Writes `text` as a Zig string literal: a multiline one (`\\` lines) when it has a
/// line break and nothing that needs escaping, else a quoted one with escapes.
pub fn writeLiteral(text: []const u8, w: *Writer) Writer.Error!void {
    const multiline = std.mem.indexOfScalar(u8, text, '\n') != null and
        for (text) |c| {
            if (c != '\n' and (c < ' ' or c == 127)) break false;
        } else true;
    if (!multiline) return w.print("\"{f}\"", .{std.zig.fmtString(text)});
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try w.writeByte('\n');
        first = false;
        try w.print("\\\\{s}", .{line});
    }
}

/// `bytes` with control characters (but newlines and tabs) and backslashes written out:
/// `\x1b`, `\r`, `\\`.
pub fn escape(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (bytes) |c| switch (c) {
        '\n', '\t' => out.writer.writeByte(c) catch return error.OutOfMemory,
        '\r' => out.writer.writeAll("\\r") catch return error.OutOfMemory,
        '\\' => out.writer.writeAll("\\\\") catch return error.OutOfMemory,
        0...8, 11...12, 14...31, 127 => out.writer.print(
            "\\x{x:0>2}",
            .{c},
        ) catch return error.OutOfMemory,
        else => out.writer.writeByte(c) catch return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

const testing = std.testing;
/// What the environment asks when it asks nothing.
const quiet: Asked = .{ .update = false, .ci = false };

test "escape" {
    const got = try escape(testing.allocator, "\x1b[1mhi\x1b[0m\\\r\n\x07");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\\x1b[1mhi\\x1b[0m\\\\\\r\n\\x07", got);
}

test "write, match, mismatch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(
        testing.allocator,
        ".zig-cache/tmp/{s}/out.golden",
        .{tmp.sub_path},
    );
    defer testing.allocator.free(path);
    // Quietly: a test that writes to standard error reads as failed in the build's output.
    try testing.expectError(
        error.GoldenMismatch,
        compare(testing.io, path, "x", .{ .update = false }, false, quiet),
    );
    try expect(testing.io, path, "a\n\x1b[1mb\x1b[0m\nc\n", .{ .update = true });
    try expect(testing.io, path, "a\n\x1b[1mb\x1b[0m\nc\n", .{ .update = false });
    const stored = try tmp.dir.readFileAlloc(
        testing.io,
        "out.golden",
        testing.allocator,
        .unlimited,
    );
    defer testing.allocator.free(stored);
    try testing.expectEqualStrings("a\n\\x1b[1mb\\x1b[0m\nc\n", stored);
}

test "updating rewrites only a file that differs, and never under CI" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(
        testing.allocator,
        ".zig-cache/tmp/{s}/out.golden",
        .{tmp.sub_path},
    );
    defer testing.allocator.free(path);
    const update: Asked = .{ .update = true, .ci = false };
    try compare(testing.io, path, "a\n", .{}, false, update);
    try compare(testing.io, path, "b\n", .{}, false, update);
    try testing.expectError(
        error.GoldenMismatch,
        compare(testing.io, path, "c\n", .{}, false, .{ .update = true, .ci = true }),
    );
    // The same text passes under CI, and asking in code still writes.
    try compare(testing.io, path, "b\n", .{}, false, .{ .update = true, .ci = true });
    const in_ci: Asked = .{ .update = true, .ci = true };
    try compare(testing.io, path, "d\n", .{ .update = true }, false, in_ci);
    const gpa = testing.allocator;
    const stored = try tmp.dir.readFileAlloc(testing.io, "out.golden", gpa, .unlimited);
    defer testing.allocator.free(stored);
    try testing.expectEqualStrings("d\n", stored);
    try testing.expect(isOn("true") and isOn("1") and !isOn("") and !isOn("false") and !isOn("0"));
}

test "writeLiteral writes text to paste into a test" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeLiteral("a\nb\n", &out.writer);
    try testing.expectEqualStrings("\\\\a\n\\\\b\n\\\\", out.written());
    out.clearRetainingCapacity();
    try writeLiteral("one \"line\"", &out.writer);
    try testing.expectEqualStrings("\"one \\\"line\\\"\"", out.written());
    out.clearRetainingCapacity();
    try writeLiteral("\x1b[1m\n", &out.writer);
    try testing.expectEqualStrings("\"\\x1b[1m\\n\"", out.written());
}
