//! What users adjust, kept between runs: split sizes, a table's sort and column widths,
//! the tab shown, a filter's text, a palette's recent actions. A component that has some
//! declares a `State` of plain values with `saveState` and `restoreState`; a program
//! gathers the states in a struct of its own, writes it as ZON on quit, and reads it back
//! at start. A file that is missing, stale, or damaged gives the defaults: a state never
//! stops a program.
//!
//! ```zig
//! const Saved = struct { split: Split.State = .{}, table: Table.State = .{} };
//! // at start: `path` is the program's choice, such as `ui.zon` in its state directory
//! // (`sys.system.dirs.nativePath(gpa, environ, .state, "app")`: `~/.local/state/app`)
//! const saved = tui.state.load(Saved, arena, io, path) orelse .{};
//! split.restoreState(saved.split);
//! table.restoreState(saved.table);
//! // on quit
//! try tui.state.save(io, path, Saved{ .split = split.saveState(), .table = table.saveState() });
//! ```
//!
//! `write` and `read` do the same over a writer and bytes, for state kept elsewhere (a
//! config file, a database).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const replace = @import("replace");

/// The largest state file `load` reads.
pub const max_bytes = 1 << 20;

/// Writes `value` (a struct of plain values: numbers, enums, optionals, strings, slices of
/// them) as ZON.
pub fn write(value: anytype, w: *Writer) Writer.Error!void {
    try std.zon.stringify.serialize(value, .{}, w);
}

/// `T` read from `bytes`, its strings and slices in `arena`; fields the bytes lack keep
/// their defaults, fields `T` lacks are ignored. Null when the bytes are not a `T`.
pub fn read(comptime T: type, arena: Allocator, bytes: []const u8) ?T {
    // Zig 0.17's parser reads past the end of a character literal cut inside a UTF-8 sequence.
    if (!std.unicode.utf8ValidateSlice(bytes)) return null;
    const source = arena.dupeSentinel(u8, bytes, 0) catch return null;
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch null;
}

/// `T` from the file at `path`; null when it is missing, unreadable, or not a `T`.
pub fn load(comptime T: type, arena: Allocator, io: Io, path: []const u8) ?T {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes)) catch
        return null;
    return read(T, arena, bytes);
}

pub const SaveError = replace.Error || Allocator.Error;

/// Writes `value` to the file at `path`, making its directory, by replacing the file
/// whole: a crash midway, or a full disk, leaves the old one. The file keeps its
/// permissions, and a link to it stays one.
pub fn save(io: Io, path: []const u8, value: anytype) SaveError!void {
    var text: Writer.Allocating = .init(std.heap.page_allocator);
    defer text.deinit();
    write(value, &text.writer) catch return error.OutOfMemory;
    return replace.file(io, .cwd(), path, text.written(), .default_file);
}

const testing = std.testing;

test "written and read back; damage and missing fields give defaults" {
    const Saved = struct {
        tab: usize = 0,
        query: []const u8 = "",
        widths: []const ?usize = &.{},
        sort: ?struct { column: usize, descending: bool } = null,
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const saved: Saved = .{
        .tab = 2,
        .query = "zig",
        .widths = &.{ 4, null },
        .sort = .{ .column = 1, .descending = true },
    };
    try write(saved, &out.writer);
    try testing.expectEqualDeep(saved, read(Saved, arena.allocator(), out.written()).?);
    try testing.expectEqual(null, read(Saved, arena.allocator(), ".{ .tab = \"x\" }"));
    try testing.expectEqual(null, read(Saved, arena.allocator(), "garbage"));
    try testing.expectEqual(null, read(Saved, arena.allocator(), ".{ .tab = '\xdf' }"));
    const partial = read(Saved, arena.allocator(), ".{ .tab = 1, .gone = 3 }").?;
    try testing.expectEqual(1, partial.tab);
    try testing.expectEqualStrings("", partial.query);
}

test "saved to a file and loaded from it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    const path = try std.fs.path.join(arena.allocator(), &.{ dir, "app", "ui.zon" });
    const Saved = struct { tab: usize = 0 };
    try testing.expectEqual(null, load(Saved, arena.allocator(), testing.io, path));
    try save(testing.io, path, Saved{ .tab = 3 });
    try testing.expectEqual(3, load(Saved, arena.allocator(), testing.io, path).?.tab);
}
