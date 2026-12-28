//! Upgrading configuration between versions of an application's schema: a tree (`run`), a
//! document's text with its comments and layout (`document`), and the files a `Config`
//! loaded (`plan`).
//!
//! ```zig
//! const migrations = [_]cfg.migrate.Migration{
//!     .{ .to = 2, .steps = &.{.{ .rename = .{ .from = "port", .to = "server.port" } }} },
//!     .{ .to = 3, .steps = &.{
//!         .{ .remove = "legacy" },
//!         .{ .set = .{ .key = "mode", .value = .{ .string = "safe" } } },
//!     } },
//! };
//!
//! config.useMigrations(&migrations, .{}); // before loading: old files are read as new ones
//! try config.loadFile(io, .cwd(), "app.toml", null, &diag);
//!
//! // Nothing is written until the application says so.
//! for (try cfg.migrate.plan(Settings, &config, io, arena, .{}, &diag)) |file| {
//!     try file.print(&config, arena, writer);
//!     if (file.text != null) _ = try file.write(io, arena); // the backup's name
//! }
//! ```
//!
//! A document records its version under `version_key` (`schema_version` by default); one
//! without it is version 1. The version is in the file, not guessed from the keys in it,
//! because a value whose meaning changed looks like any other, and so that a file from a
//! newer program is known to be one (`error.TooNew`). A key that only got a new name needs
//! no version: mark its place `.renamed_from`, and `plan` renames it in files too.
//!
//! In the files of a `Config` every step but `set` also applies inside each profile
//! (`profiles.<name>`); elsewhere, where `Options.profiles_key` says so.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = @import("value.zig").Value;
const Config = @import("Config.zig");
const replace = @import("replace");
const Diagnostic = @import("Diagnostic.zig");
const Format = @import("format.zig").Format;
const differ = @import("diff.zig");
const edit = @import("edit.zig");
const encrypted = @import("encrypted.zig");
const path = @import("path.zig");
const schema = @import("schema.zig");
const settings = @import("settings.zig");
const toml = @import("toml.zig");

/// One change a migration makes.
pub const Step = union(enum) {
    /// Moves the value at `from` to `to`, when there is one at `from`. When `to` is set
    /// too it stays as it is, as with `.renamed_from`, and the old value goes, with a
    /// warning; two tables are joined key by key.
    rename: struct { from: []const u8, to: []const u8 },
    /// Removes the key, when it is there.
    remove: []const u8,
    /// Sets the key, when it is not set. Not in a profile, nor in a file over another
    /// (`Options.partial`), where it would hide what the lower one sets.
    set: struct { key: []const u8, value: Value },
    /// `rename` with the value `with` makes of the old one: seconds to milliseconds, a
    /// flag to a choice. `to` may be `from`, but a new name is safer: someone who writes a
    /// new file and leaves its version out has written version 1.
    /// Experimental: see docs/stability.md.
    change: struct {
        from: []const u8,
        to: []const u8,
        with: *const fn (arena: Allocator, value: Value) anyerror!Value,
    },
    /// Anything else, such as splitting one value in two. Called with the document, then
    /// with each profile's table (`Options.profiles_key`), either of which may lack any key.
    custom: *const fn (arena: Allocator, tree: *Value) anyerror!void,
};

/// The steps that upgrade a document to one version.
pub const Migration = struct {
    /// The version this migration upgrades a document to.
    to: u32,
    steps: []const Step,
};

/// The keys a settings type marks `.renamed_from`, for `Options.renamed`: new, then old.
/// Experimental: see docs/stability.md.
pub const renamedKeys = settings.renamedKeys;

/// Where a document keeps its version, and what else an upgrade is told and tells.
pub const Options = struct {
    version_key: []const u8 = "schema_version",
    /// New and old names of keys, renamed whatever the version: `plan` gives those the
    /// settings type marks `.renamed_from`.
    /// Experimental: see docs/stability.md.
    renamed: []const [2][]const u8 = &.{},
    /// The table whose tables are profiles, each upgraded as the document is. Null: none;
    /// for the files of a `Config`, the one it reads profiles from.
    /// Experimental: see docs/stability.md.
    profiles_key: ?[]const u8 = null,
    /// The document is laid over others, so what it does not set, another may: no `set`.
    /// Experimental: see docs/stability.md.
    partial: bool = false,
    /// Values that were dropped because the new key was set too, by their old key.
    /// Experimental: see docs/stability.md.
    warnings: ?*std.ArrayList(Diagnostic) = null,
    /// Says more about an error.
    /// Experimental: see docs/stability.md.
    diag: ?*Diagnostic = null,
};

/// What `run` did.
pub const Result = struct {
    /// The document's version before.
    from: u32,
    /// Its version after: `from` when nothing applied.
    to: u32,
};

/// What `run` can fail with.
pub const Error = error{
    InvalidVersion,
    NotATable,
    /// A step's function failed, or a key goes into a value that is no table.
    MigrationFailed,
    /// The document is from a newer version than the last migration's: this program does
    /// not know what is in it.
    TooNew,
} || Allocator.Error;

/// Applies to `tree` every migration newer than its version, in order, and sets its
/// version to the last one's. `migrations` must be sorted by `to`. On an error `tree` is
/// partly upgraded: do not use it.
pub fn run(
    arena: Allocator,
    tree: *Value,
    migrations: []const Migration,
    options: Options,
) Error!Result {
    var moves: std.ArrayList([2][]const u8) = .empty;
    const result = try upgrade(arena, tree, migrations, options, &moves);
    if (result.to != result.from) try stamp(arena, tree, result.to, options);
    return result;
}

fn stamp(arena: Allocator, tree: *Value, version: u32, options: Options) Error!void {
    tree.put(arena, options.version_key, .{ .int = version }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotATable,
    };
}

/// `run` without writing the version. Adds to `moves` each value that went, whole, from one
/// key to another.
fn upgrade(
    arena: Allocator,
    tree: *Value,
    migrations: []const Migration,
    options: Options,
    moves: *std.ArrayList([2][]const u8),
) Error!Result {
    if (tree.* != .table) return error.NotATable;
    const from: u32 = version: {
        const version = tree.lookup(options.version_key) orelse break :version 1;
        const number: ?u32 = switch (version) {
            .int => |i| std.math.cast(u32, i),
            .string => |s| std.fmt.parseInt(u32, s, 10) catch null,
            else => null,
        };
        break :version number orelse {
            report(options, options.version_key, "not a version: expected a whole number");
            return error.InvalidVersion;
        };
    };
    if (migrations.len > 0 and from > migrations[migrations.len - 1].to and from > 1) {
        report(options, options.version_key, try std.fmt.allocPrint(
            arena,
            "version {d} is newer than this program knows ({d}): update the program",
            .{ from, migrations[migrations.len - 1].to },
        ));
        return error.TooNew;
    }
    const upgrader: Upgrader = .{ .arena = arena, .options = options, .moves = moves };
    var current = from;
    for (migrations) |migration| {
        if (migration.to <= current) continue;
        for (migration.steps) |step| try upgrader.everywhere(tree, step);
        current = migration.to;
    }
    for (options.renamed) |names| {
        try upgrader.everywhere(tree, .{ .rename = .{ .from = names[1], .to = names[0] } });
    }
    return .{ .from = from, .to = current };
}

fn report(options: Options, key: []const u8, message: []const u8) void {
    if (options.diag) |d| d.* = .{ .key = key, .message = message };
}

const Upgrader = struct {
    arena: Allocator,
    options: Options,
    moves: *std.ArrayList([2][]const u8),

    /// Applies `step` to the document, then to each of its profiles.
    fn everywhere(u: Upgrader, tree: *Value, step: Step) Error!void {
        try u.apply(tree, "", step, u.options.partial);
        const profiles_key = u.options.profiles_key orelse return;
        const profiles = tree.table.getPtr(profiles_key) orelse return;
        if (profiles.* != .table) return;
        const above = try path.join(u.arena, "", profiles_key);
        for (profiles.table.keys(), profiles.table.values()) |name, *profile| {
            if (profile.* != .table) continue;
            try u.apply(profile, try path.join(u.arena, above, name), step, true);
        }
    }

    /// Applies `step` to `tree`, which is at `prefix` in the document.
    fn apply(u: Upgrader, tree: *Value, prefix: []const u8, step: Step, partial: bool) Error!void {
        switch (step) {
            .rename => |r| try u.move(tree, prefix, r.from, r.to, null),
            .change => |c| try u.move(tree, prefix, c.from, c.to, c.with),
            .remove => |key| if (tree.remove(key)) pruneAbove(tree, key),
            .set => |s| if (!partial and tree.lookup(s.key) == null) {
                try u.put(tree, s.key, try s.value.clone(u.arena));
            },
            .custom => |function| function(u.arena, tree) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                report(u.options, prefix, try std.fmt.allocPrint(
                    u.arena,
                    "cannot be brought up to date: {t}",
                    .{err},
                ));
                return error.MigrationFailed;
            },
        }
    }

    fn move(
        u: Upgrader,
        tree: *Value,
        prefix: []const u8,
        from: []const u8,
        to: []const u8,
        with: ?*const fn (Allocator, Value) anyerror!Value,
    ) Error!void {
        const old = tree.lookup(from) orelse return;
        // The value lives in a table that is about to change.
        var value = try old.clone(u.arena);
        if (with) |function| value = function(u.arena, value) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            report(u.options, try joined(u.arena, prefix, from), try std.fmt.allocPrint(
                u.arena,
                "cannot be brought up to date: {t}",
                .{err},
            ));
            return error.MigrationFailed;
        };
        if (std.mem.eql(u8, from, to)) return u.put(tree, to, value);
        // First, as `to` may be inside `from`, or the other way round.
        _ = tree.remove(from);
        pruneAbove(tree, from);
        try u.place(tree, prefix, from, to, value);
    }

    /// Puts `value`, which was at `from`, at `to` where that is not set.
    fn place(
        u: Upgrader,
        tree: *Value,
        prefix: []const u8,
        from: []const u8,
        to: []const u8,
        value: Value,
    ) Error!void {
        const present = tree.lookup(to) orelse {
            try u.put(tree, to, value);
            return u.moves.append(u.arena, .{
                try joined(u.arena, prefix, from),
                try joined(u.arena, prefix, to),
            });
        };
        if (present == .table and value == .table) {
            var it = value.table.iterator();
            while (it.next()) |entry| try u.place(
                tree,
                prefix,
                try path.join(u.arena, from, entry.key_ptr.*),
                try path.join(u.arena, to, entry.key_ptr.*),
                entry.value_ptr.*,
            );
            return;
        }
        if (edit.same(present, value)) return;
        if (u.options.warnings) |warnings| try warnings.append(u.arena, .{
            .key = try joined(u.arena, prefix, from),
            .message = try std.fmt.allocPrint(u.arena, "dropped: {s} is set too", .{
                try joined(u.arena, prefix, to),
            }),
        });
    }

    fn put(u: Upgrader, tree: *Value, key: []const u8, value: Value) Error!void {
        tree.put(u.arena, key, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                report(u.options, key, "cannot be set: a key above it is not a table");
                return error.MigrationFailed;
            },
        };
    }
};

/// `key`, of a table at `prefix`, from the root.
fn joined(arena: Allocator, prefix: []const u8, key: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0) return key;
    return std.mem.concat(arena, u8, &.{ prefix, ".", key });
}

/// Removes the tables above `key` that removing it left empty.
fn pruneAbove(tree: *Value, key: []const u8) void {
    var above = key;
    while (std.mem.findScalarLast(u8, above, '.')) |dot| {
        above = above[0..dot];
        // Null inside a quoted name with a dot in it, which is no path.
        const table = tree.lookup(above) orelse continue;
        if (table != .table or table.table.count() > 0) return;
        _ = tree.remove(above);
    }
}

/// A document brought up to date, by `document`.
/// Experimental: see docs/stability.md.
pub const Document = struct {
    /// Its version before, and after.
    from: u32,
    to: u32,
    /// The text, `source` itself when there is nothing to do. Null when the change cannot
    /// be made in place: HCL's blocks and templates, a table inside a YAML flow mapping, or
    /// a list of tables a `custom` step changed, for instance.
    text: ?[]const u8,
    /// Whether comments and layout are kept: false when `rewrite` wrote it whole.
    in_place: bool = true,
    /// Every leaf that differs.
    changes: []const differ.Change,
    /// The values that went from one key to another, whole.
    moves: []const [2][]const u8,
};

/// `run` on the text of a document: `source` in `format` with the bytes changed that must
/// be, so that comments and layout stay. A renamed key keeps its place, or takes its
/// comments along to another table. What it returns reads back as `run` would make the
/// tree. Where that cannot be done in place, `text` is null, unless `rewrite` allows
/// writing the document whole, without its comments; HCL has no writer for that.
///
/// The version is written when it changed, except to a document that has none and that no
/// step changed: it is as current as it was.
/// Experimental: see docs/stability.md.
pub fn document(
    arena: Allocator,
    format: Format,
    source: []const u8,
    migrations: []const Migration,
    options: Options,
    rewrite: bool,
) (Error || error{SyntaxError})!Document {
    const before = try format.parse(arena, source, options.diag);
    var after = try before.clone(arena);
    var moves: std.ArrayList([2][]const u8) = .empty;
    const result = try upgrade(arena, &after, migrations, options, &moves);
    const changed = !edit.same(before, after);
    var done: Document = .{
        .from = result.from,
        .to = result.to,
        .text = source,
        .changes = &.{},
        .moves = moves.items,
    };
    if (!changed and (result.from == result.to or before.lookup(options.version_key) == null)) {
        return done;
    }
    if (result.from != result.to) try stamp(arena, &after, result.to, options);

    done.text = try inPlace(arena, format, source, after, moves.items);
    if (done.text == null and rewrite) {
        var out: Io.Writer.Allocating = .init(arena);
        const written = if (format == .toml) toml.write(&out.writer, after, .{
            .inline_tables = try toml.inlineTables(arena, source),
        }) else format.write(&out.writer, after);
        if (written) |_| {
            done.text = out.written();
            done.in_place = false;
        } else |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.Unrepresentable => {},
        }
    }
    if (done.text) |text| after = try format.parse(arena, text, null);
    done.changes = try differ.diff(arena, before, after);
    return done;
}

/// `source` edited until it reads as `wanted`; null when it cannot be.
fn inPlace(
    arena: Allocator,
    format: Format,
    source: []const u8,
    wanted: Value,
    moves: []const [2][]const u8,
) (error{SyntaxError} || Allocator.Error)!?[]const u8 {
    const before = try format.parse(arena, source, null);
    const goal = try edit.asStored(arena, format, before, wanted) orelse return null;
    var text = source;
    // For the comments' sake. One declined here is a removal and an addition below.
    for (moves) |move| {
        text = try edit.rename(arena, format, text, move[0], move[1]) orelse text;
    }
    // An edit may leave an empty table, or take one along, for the next pass to see to.
    for (0..4) |_| {
        const now = try format.parse(arena, text, null);
        if (edit.same(now, goal)) return text;
        const changes = try differ.diff(arena, now, goal);
        for (changes) |change| if (change.new == null) {
            // The highest table that goes with it.
            var key = change.key;
            var above = key;
            while (std.mem.findScalarLast(u8, above, '.')) |dot| {
                above = above[0..dot];
                if (now.lookup(above) != null and goal.lookup(above) == null) key = above;
            }
            // An empty table that gets keys.
            if (change.old.? == .table) if (goal.lookup(key)) |new| if (new == .table) continue;
            text = try edit.apply(arena, format, text, .{ .unset = key }) orelse text;
        };
        for (changes) |change| if (change.new) |new| {
            const set: edit.Edit = .{ .set = .{ .key = change.key, .value = new } };
            text = try edit.apply(arena, format, text, set) orelse return null;
        };
    }
    return if (edit.same(try format.parse(arena, text, null), goal)) text else null;
}

/// How `Config` reads files of earlier versions, from `Config.useMigrations`.
/// Experimental: see docs/stability.md.
pub const Reading = struct {
    migrations: []const Migration,
    options: Options,
    /// Reached through a pointer, so that a program without migrations does not link it.
    read: *const fn (Reading, Allocator, *Value, bool, ?*Diagnostic) Error!bool = &upgradeTree,

    /// Brings a file's `tree` up to date and takes its version out, which is no setting.
    /// Returns whether the file is behind.
    fn upgradeTree(
        reading: Reading,
        arena: Allocator,
        tree: *Value,
        partial: bool,
        diag: ?*Diagnostic,
    ) Error!bool {
        var options = reading.options;
        options.partial = partial;
        options.diag = diag;
        const before = try tree.clone(arena);
        var moves: std.ArrayList([2][]const u8) = .empty;
        const result = try upgrade(arena, tree, reading.migrations, options, &moves);
        const versioned = tree.remove(options.version_key);
        if (versioned) pruneAbove(tree, options.version_key);
        if (versioned) return result.from != result.to;
        return !edit.same(before, tree.*);
    }

    /// The version a file without one gets when the program writes a setting into it.
    pub fn missingVersion(reading: Reading, tree: Value) ?edit.Edit {
        if (reading.migrations.len == 0) return null;
        if (tree.lookup(reading.options.version_key) != null) return null;
        const last = reading.migrations[reading.migrations.len - 1].to;
        return .{ .set = .{ .key = reading.options.version_key, .value = .{ .int = last } } };
    }
};

/// A loaded file that is behind, and what bringing it up to date would do: from `plan`.
/// Experimental: see docs/stability.md.
pub const File = struct {
    /// As it was loaded, relative to `dir`.
    name: []const u8,
    dir: Io.Dir,
    /// The file's bytes when `plan` read them.
    source: []const u8,
    /// Its new text; null when it is left to its owner, for the reason `declined` gives.
    text: ?[]const u8,
    declined: []const u8 = "",
    /// Its version before, and after.
    from: u32 = 0,
    to: u32 = 0,
    /// Whether comments and layout are kept (`Document.in_place`).
    in_place: bool = true,
    changes: []const differ.Change = &.{},
    moves: []const [2][]const u8 = &.{},
    /// Values that are dropped as the new key was set too.
    warnings: []const Diagnostic = &.{},

    /// What `write` can fail with.
    pub const WriteError = error{
        /// `text` is null.
        Declined,
        /// The file is not what `plan` read: plan again.
        FileChanged,
    } || Io.Dir.ReadFileAllocError || Io.File.OpenError || Io.File.StatError ||
        Io.File.SyncError || Config.ReplaceError;

    /// Replaces the file with `text`, atomically, keeping its permissions, after copying
    /// it to `<name>.bak` (or `<name>.bak.1`, ...: an existing one with other contents is
    /// left as it is). Returns the copy's name. A program that stops part way through
    /// several files left each either old or new, and planning again finishes the rest.
    pub fn write(file: File, io: Io, arena: Allocator) WriteError![]const u8 {
        const text = file.text orelse return error.Declined;
        const limit: Io.Limit = .limited(Config.max_file_size);
        // Keeps out `Config.setInFile`, and another migration.
        const held = try replace.hold(io, file.dir, file.name);
        defer if (held) |h| h.close(io);
        try file.expectSame(io, arena);
        const permissions = (try file.dir.statFile(io, file.name, .{})).permissions;
        var copy = try std.mem.concat(arena, u8, &.{ file.name, ".bak" });
        var n: usize = 1;
        while (true) : (n += 1) {
            const out = file.dir.createFile(io, copy, .{
                .exclusive = true,
                .permissions = permissions,
            }) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    // From a run that stopped after making it.
                    if (file.dir.readFileAlloc(io, copy, arena, limit)) |there| {
                        if (std.mem.eql(u8, there, file.source)) break;
                    } else |e| switch (e) {
                        error.OutOfMemory, error.Canceled => |stop| return stop,
                        else => {},
                    }
                    copy = try std.fmt.allocPrint(arena, "{s}.bak.{d}", .{ file.name, n });
                    continue;
                },
                else => |e| return e,
            };
            // After closing it, which Windows needs.
            errdefer file.dir.deleteFile(io, copy) catch |err| if (err == error.Canceled) {
                io.recancel();
            };
            defer out.close(io);
            try out.writeStreamingAll(io, file.source);
            try out.sync(io);
            break;
        }
        // Again, as an editor asks for no lock and flushing the copy took a while.
        // shortcut: what one writes between this and the rename is lost; no file system has
        // a rename that asks first.
        try file.expectSame(io, arena);
        try Config.replaceFile(io, file.dir, file.name, text);
        return copy;
    }

    /// Fails unless the file still holds what `plan` read.
    fn expectSame(file: File, io: Io, arena: Allocator) WriteError!void {
        const limit: Io.Limit = .limited(Config.max_file_size);
        const now = try file.dir.readFileAlloc(io, file.name, arena, limit);
        if (!std.mem.eql(u8, now, file.source)) return error.FileChanged;
    }

    /// Prints what `write` would do, a line for each key that differs: `- port = 80`,
    /// `+ server.port = 80`, `~ level = 1 -> debug`. Values are redacted where the new
    /// key is a secret, where an old one holds a secret's text, or where a name looks like
    /// a secret's.
    pub fn print(
        file: File,
        config: *const Config,
        arena: Allocator,
        w: *Io.Writer,
    ) (Io.Writer.Error || Allocator.Error)!void {
        try w.writeAll(file.name);
        if (file.from != file.to) try w.print(": version {d} -> {d}", .{ file.from, file.to });
        if (!file.in_place) try w.writeAll(" (written whole, without its comments)");
        try w.writeByte('\n');
        if (file.text == null) try w.print("  not changed: {s}\n", .{file.declined});
        const secrets = try file.secretTexts(config, arena);
        for (file.changes) |change| {
            const hidden = try file.isSecret(config, change.key, arena);
            const old = if (change.old) |v| try shown(arena, v, hidden, secrets) else "";
            const new = if (change.new) |v| try shown(arena, v, hidden, secrets) else "";
            switch (change.kind()) {
                .added => try w.print("  + {s} = {s}\n", .{ change.key, new }),
                .removed => try w.print("  - {s} = {s}\n", .{ change.key, old }),
                .changed => try w.print("  ~ {s} = {s} -> {s}\n", .{ change.key, old, new }),
            }
        }
        for (file.warnings) |warning| {
            try w.print("  warning: {s}: {s}\n", .{ warning.key, warning.message });
        }
    }

    /// Whether `key` is a secret, here or where its value went.
    fn isSecret(
        file: File,
        config: *const Config,
        given: []const u8,
        arena: Allocator,
    ) Allocator.Error!bool {
        var key = given;
        if (looksSecret(config, key)) return true;
        for (file.moves) |move| {
            if (!std.mem.startsWith(u8, key, move[0])) continue;
            const rest = key[move[0].len..];
            if (rest.len > 0 and rest[0] != '.') continue;
            key = try std.mem.concat(arena, u8, &.{ move[1], rest });
            if (looksSecret(config, key)) return true;
        }
        // Dropped for a new key that is set.
        for (config.renamed.items) |names| {
            if (std.mem.eql(u8, inProfile(config, key), names[1]) and
                looksSecret(config, names[0])) return true;
        }
        return false;
    }

    /// The text of each secret in the changes.
    fn secretTexts(
        file: File,
        config: *const Config,
        arena: Allocator,
    ) Allocator.Error![]const []const u8 {
        var texts: std.ArrayList([]const u8) = .empty;
        for (file.changes) |change| {
            if (!try file.isSecret(config, change.key, arena)) continue;
            for ([_]?Value{ change.old, change.new }) |side| {
                const value = side orelse continue;
                if (value == .string and value.string.len > 0) {
                    try texts.append(arena, value.string);
                }
            }
        }
        return texts.items;
    }
};

/// `key` as the settings type knows it: without `profiles.<name>.`.
fn inProfile(config: *const Config, key: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, key, config.profiles_key)) return key;
    const rest = key[config.profiles_key.len..];
    if (rest.len == 0 or rest[0] != '.') return key;
    var it = path.iterate(rest[1..]);
    _ = (it.next() catch return key) orelse return key;
    return rest[1..][@min(it.index, rest.len - 1)..];
}

fn looksSecret(config: *const Config, key: []const u8) bool {
    if (config.underSecret(key) or config.underSecret(inProfile(config, key))) return true;
    const dot = std.mem.findScalarLast(u8, key, '.');
    return schema.isSecretName(if (dot) |d| key[d + 1 ..] else key);
}

fn shown(
    arena: Allocator,
    value: Value,
    hidden: bool,
    secrets: []const []const u8,
) Allocator.Error![]const u8 {
    if (hidden or holdsSecretName(value)) return Config.redacted;
    if (value == .string or value == .array) for (secrets) |secret| {
        if (holdsText(value, secret)) return Config.redacted;
    };
    return std.fmt.allocPrint(arena, "{f}", .{value});
}

fn holdsText(value: Value, text: []const u8) bool {
    return switch (value) {
        .string => |s| std.mem.find(u8, s, text) != null,
        .array => |a| for (a.items) |item| {
            if (holdsText(item, text)) break true;
        } else false,
        else => false,
    };
}

/// Whether a table in a list has a key that looks like a secret's.
fn holdsSecretName(value: Value) bool {
    switch (value) {
        .array => |a| for (a.items) |item| if (holdsSecretName(item)) return true,
        .table => |t| for (t.keys(), t.values()) |key, item| {
            if (schema.isSecretName(key) or holdsSecretName(item)) return true;
        },
        else => {},
    }
    return false;
}

/// What `plan` may do.
/// Experimental: see docs/stability.md.
pub const PlanOptions = struct {
    /// Where a file cannot be changed in place, write it whole in its format, losing its
    /// comments, instead of leaving it out. HCL cannot be written so.
    rewrite: bool = false,
};

/// The files `config` loaded that are behind (included ones, variants, and those of a
/// `conf.d` directory too, each with a version of its own), and what would become of them:
/// by the migrations of `Config.useMigrations`, and with the keys `X` marks `.renamed_from`
/// renamed. Reads them again and writes nothing; `File.write` does. Empty when all are
/// current. All it returns is in `arena`.
/// Experimental: see docs/stability.md.
pub fn plan(
    comptime X: type,
    config: *Config,
    io: Io,
    arena: Allocator,
    options: PlanOptions,
    diag: ?*Diagnostic,
) (Config.LoadError || Error)![]const File {
    var files: std.ArrayList(File) = .empty;
    const reading: Reading = config.migrations orelse .{ .migrations = &.{}, .options = .{} };
    const renamed = try std.mem.concat(arena, [2][]const u8, &.{
        reading.options.renamed, comptime settings.renamedKeys(X),
    });
    for (config.files.items, 0..) |*loaded, i| {
        const dir = switch (loaded.from) {
            .file => |dir| dir,
            .text, .source => continue,
        };
        for (files.items) |file| {
            // Included twice.
            if (file.dir.handle == dir.handle and std.mem.eql(u8, file.name, loaded.name)) break;
        } else {
            var warnings: std.ArrayList(Diagnostic) = .empty;
            var upgrading = reading.options;
            upgrading.renamed = renamed;
            upgrading.partial = i > 0;
            upgrading.profiles_key = upgrading.profiles_key orelse config.profiles_key;
            upgrading.warnings = &warnings;
            upgrading.diag = diag;
            const name = try arena.dupe(u8, loaded.name);
            const limit: Io.Limit = .limited(Config.max_file_size);
            const source = try dir.readFileAlloc(io, name, arena, limit);
            var file: File = .{ .name = name, .dir = dir, .source = source, .text = null };
            if (encrypted.isEncrypted(source)) {
                const old = for (upgrading.renamed) |names| {
                    if (loaded.tree.lookup(names[1]) != null) break true;
                } else false;
                if (!old and !loaded.behind) continue;
                file.declined = "encrypted: decrypt it, migrate it, and encrypt it again";
                try files.append(arena, file);
                continue;
            }
            const done = document(
                arena,
                loaded.format,
                source,
                reading.migrations,
                upgrading,
                options.rewrite,
            ) catch |err| {
                if (diag) |d| d.file = name;
                return err;
            };
            if (done.text) |text| if (std.mem.eql(u8, text, source)) continue;
            file.text = done.text;
            if (done.text == null) file.declined = if (loaded.format == .hcl)
                "hcl cannot make these changes in place: make them by hand"
            else
                "these changes cannot be made in place, only by writing the file whole";
            file.from = done.from;
            file.to = done.to;
            file.in_place = done.in_place;
            file.changes = done.changes;
            file.moves = done.moves;
            file.warnings = warnings.items;
            try files.append(arena, file);
        }
    }
    return files.items;
}

const testing = std.testing;
const json = @import("json.zig");

fn splitAddress(arena: Allocator, tree: *Value) anyerror!void {
    const address = (tree.lookup("address") orelse return).string;
    const colon = std.mem.indexOfScalar(u8, address, ':') orelse return error.NoPort;
    try tree.put(arena, "host", .{ .string = address[0..colon] });
    try tree.put(arena, "port", .{ .string = address[colon + 1 ..] });
    _ = tree.remove("address");
}

const test_migrations = [_]Migration{
    .{ .to = 2, .steps = &.{.{ .rename = .{ .from = "name", .to = "app.name" } }} },
    .{ .to = 3, .steps = &.{
        .{ .remove = "legacy" },
        .{ .set = .{ .key = "mode", .value = .{ .string = "safe" } } },
        .{ .custom = splitAddress },
    } },
};

test run {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try json.parse(a, "{\"name\": \"x\", \"legacy\": 1, \"address\": \"h:80\"}", null);
    const result = try run(a, &tree, &test_migrations, .{});
    try testing.expectEqual(1, result.from);
    try testing.expectEqual(3, result.to);
    try testing.expectEqualStrings("x", tree.lookup("app.name").?.string);
    try testing.expectEqual(null, tree.lookup("legacy"));
    try testing.expectEqualStrings("safe", tree.lookup("mode").?.string);
    try testing.expectEqualStrings("80", tree.lookup("port").?.string);
    try testing.expectEqual(3, tree.lookup("schema_version").?.int);

    // Already current: nothing changes.
    const again = try run(a, &tree, &test_migrations, .{});
    try testing.expectEqual(3, again.from);
    try testing.expectEqual(3, again.to);

    const two = "{\"schema_version\": 2, \"name\": \"kept\", \"address\": \"h\"}";
    var from_two = try json.parse(a, two, null);
    try testing.expectError(error.MigrationFailed, run(a, &from_two, &test_migrations, .{}));
    var bad = try json.parse(a, "{\"schema_version\": \"two\"}", null);
    try testing.expectError(error.InvalidVersion, run(a, &bad, &test_migrations, .{}));
}

test "a key set under both names keeps the new one's value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const migrations = [_]Migration{.{ .to = 2, .steps = &.{
        .{ .rename = .{ .from = "log", .to = "sys.log" } },
    } }};
    var warnings: std.ArrayList(Diagnostic) = .empty;
    var tree = try json.parse(
        a,
        \\{"log": {"level": 1, "file": "x", "same": 3}, "sys": {"log": {"level": 2, "same": 3}}}
    ,
        null,
    );
    _ = try run(a, &tree, &migrations, .{ .warnings = &warnings });
    try testing.expectEqual(2, tree.lookup("sys.log.level").?.int);
    try testing.expectEqualStrings("x", tree.lookup("sys.log.file").?.string);
    try testing.expectEqual(null, tree.lookup("log"));
    try testing.expectEqual(1, warnings.items.len);
    try testing.expectEqualStrings("log.level", warnings.items[0].key);
    try testing.expectEqualStrings("dropped: sys.log.level is set too", warnings.items[0].message);
}

test "a version newer than the last migration is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var tree = try json.parse(a, "{\"schema_version\": 4, \"name\": \"x\"}", null);
    try testing.expectError(error.TooNew, run(a, &tree, &test_migrations, .{ .diag = &diag }));
    try testing.expectEqualStrings(
        "schema_version: version 4 is newer than this program knows (3): update the program",
        try std.fmt.allocPrint(a, "{f}", .{diag}),
    );
    try testing.expectError(error.TooNew, document(
        a,
        .json,
        "{\"schema_version\": 4}",
        &test_migrations,
        .{},
        true,
    ));
}

fn toMillis(_: Allocator, value: Value) anyerror!Value {
    return .{ .int = if (value == .int) value.int * 1000 else return error.NotANumber };
}

/// What `examples/settings` has, a changed value, and a profile's.
const file_migrations = [_]Migration{
    .{ .to = 2, .steps = &.{
        .{ .rename = .{ .from = "port", .to = "server.port" } },
        .{ .change = .{ .from = "timeout", .to = "server.timeout_ms", .with = toMillis } },
    } },
    .{ .to = 3, .steps = &.{
        .{ .remove = "legacy" },
        .{ .set = .{ .key = "mode", .value = .{ .string = "safe" } } },
    } },
};

fn expectDocument(format: Format, source: []const u8, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .profiles_key = "profiles" };
    const done = try document(a, format, source, &file_migrations, options, false);
    const text = done.text orelse return testing.expectEqual(expected, null);
    try testing.expectEqualStrings(expected orelse return error.TestExpectedRefusal, text);
    // The second time there is nothing to do.
    const again = try document(a, format, text, &file_migrations, options, false);
    try testing.expectEqualStrings(text, again.text.?);
    try testing.expectEqual(0, again.changes.len);
}

test "a document keeps its comments and layout" {
    try expectDocument(.toml,
        \\# The shop.
        \\name = 'shop'  # ours
        \\
        \\# Not 80: that needs root.
        \\port = 8080 # http
        \\timeout = 30
        \\legacy = true
        \\
        \\[server]
        \\host = "h"
        \\
        \\[profiles.dev]
        \\# While testing.
        \\timeout = 1
        \\
    ,
        \\# The shop.
        \\name = 'shop'  # ours
        \\mode = "safe"
        \\schema_version = 3
        \\
        \\[server]
        \\host = "h"
        \\# Not 80: that needs root.
        \\port = 8080 # http
        \\timeout_ms = 30000
        \\
        \\[profiles.dev]
        \\# While testing.
        \\server.timeout_ms = 1000
        \\
    );
    try expectDocument(.yaml,
        \\# The shop.
        \\schema_version: 2
        \\legacy: true
        \\mode:   fast # really
        \\
    ,
        \\# The shop.
        \\schema_version: 3
        \\mode:   fast # really
        \\
    );
}

test "a variable whose name has a dash keeps it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const done = try document(arena.allocator(), .dotenv,
        \\# How much is said.
        \\LOG-LEVEL=info # not debug
        \\PORT=1
        \\
    , &.{.{ .to = 2, .steps = &.{.{ .rename = .{ .from = "port", .to = "listen" } }} }}, .{}, false);
    try testing.expectEqualStrings(
        \\# How much is said.
        \\LOG-LEVEL=info # not debug
        \\LISTEN=1
        \\SCHEMA_VERSION=2
        \\
    , done.text.?);
}

test "a document that no step changes is not given a version" {
    // `set` is a change.
    try expectDocument(.toml, "mode = 'x' # y\n", "mode = 'x' # y\n");
    try expectDocument(
        .toml,
        "mode = 'x'\nschema_version = 1\n",
        "mode = 'x'\nschema_version = 3\n",
    );
}

/// Where an editor saves `app.toml` while its copy is flushed.
const Editor = struct {
    var dir: Io.Dir = undefined;

    fn sync(_: ?*anyopaque, _: Io.File) Io.File.SyncError!void {
        dir.writeFile(testing.io, .{ .sub_path = "app.toml", .data = "port = 7\n" }) catch
            return error.InputOutput;
    }
};

test "what an editor saves while a migration is written stays" {
    const io = testing.io;
    var t: TestDir = try .init(&.{.{ "app.toml", "port = 1\n" }});
    defer t.tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var config: Config = try .initFor(test_settings, testing.allocator);
    defer config.deinit();
    config.useMigrations(&file_migrations, .{});
    try config.loadFile(io, t.tmp.dir, "app.toml", null, null);
    const files = try plan(test_settings, &config, io, arena.allocator(), .{}, null);
    Editor.dir = t.tmp.dir;
    var vtable = io.vtable.*;
    vtable.fileSync = Editor.sync;
    const saving: Io = .{ .userdata = io.userdata, .vtable = &vtable };
    try testing.expectError(error.FileChanged, files[0].write(saving, arena.allocator()));
    try t.expect("app.toml", "port = 7\n");
}

test "what cannot be changed in place is refused, or written whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hcl = "mode = \"x\"\nport = \"${var.port}\"\n";
    try testing.expectEqual(null, (try document(a, .hcl, hcl, &file_migrations, .{}, true)).text);
    const flow = "mode: x\nserver: {host: h}\nport: 1 # c\n";
    const refused = try document(a, .yaml, flow, &file_migrations, .{}, false);
    try testing.expectEqual(null, refused.text);
    try testing.expect(refused.changes.len > 0);
    const whole = try document(a, .yaml, flow, &file_migrations, .{}, true);
    try testing.expect(!whole.in_place);
    try testing.expectEqualStrings(
        "mode: x\nserver:\n  host: h\n  port: 1\nschema_version: 3\n",
        whole.text.?,
    );
}

const TestSettings = struct {
    mode: []const u8 = "safe",
    server: struct { port: u16 = 80, timeout_ms: u32 = 0, host: []const u8 = "" } = .{},
    token: ?[]const u8 = null,
};
const test_settings = settings.settings(TestSettings, field.Set(.{field.Spec(TestSettings){
    .fields = .{ .token = .{ .secret = true } },
}}), .{ .fields = .{ .token = .{ .renamed_from = "pass" } } });
const field = @import("field");

const TestDir = struct {
    tmp: testing.TmpDir,

    fn init(files: []const [2][]const u8) !TestDir {
        const tmp = testing.tmpDir(.{});
        for (files) |file| {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
        }
        return .{ .tmp = tmp };
    }

    fn expect(t: TestDir, name: []const u8, expected: []const u8) !void {
        const text = try t.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(expected, text);
    }
};

test plan {
    const io = testing.io;
    const old = "include = \"base.toml\"\nport = 1 # p\npass = \"hush\"\n";
    const base = "timeout = 2\n";
    var t: TestDir = try .init(&.{ .{ "app.toml", old }, .{ "base.toml", base } });
    defer t.tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var config: Config = try .initFor(test_settings, testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    config.useMigrations(&file_migrations, .{});
    var diag: Diagnostic = .{};
    try config.loadFile(io, t.tmp.dir, "app.toml", null, &diag);

    // Read as if it were new, and not written.
    const read = try config.decode(test_settings, .{ .unknown = .reject }, &diag);
    try testing.expectEqual(1, read.server.port);
    try testing.expectEqual(2000, read.server.timeout_ms);
    try t.expect("app.toml", old);

    const files = try plan(test_settings, &config, io, a, .{}, &diag);
    try testing.expectEqual(2, files.len);
    var out: Io.Writer.Allocating = .init(a);
    for (files) |file| try file.print(&config, a, &out.writer);
    try testing.expectEqualStrings(
        \\base.toml: version 1 -> 3
        \\  + mode = safe
        \\  + schema_version = 3
        \\  + server.timeout_ms = 2000
        \\  - timeout = 2
        \\app.toml: version 1 -> 3
        \\  - pass = <redacted>
        \\  - port = 1
        \\  + schema_version = 3
        \\  + server.port = 1
        \\  + token = <redacted>
        \\
    , out.written());
    try t.expect("app.toml", old);

    // One file at a time: what is left is planned again.
    try testing.expectEqualStrings("app.toml.bak", try files[1].write(io, a));
    try t.expect("app.toml.bak", old);
    try t.expect("app.toml", "include = \"base.toml\"\nserver.port = 1 # p\ntoken = \"hush\"\n" ++
        "schema_version = 3\n");
    try t.expect("base.toml", base);
    const left = try plan(test_settings, &config, io, a, .{}, &diag);
    try testing.expectEqual(1, left.len);
    try testing.expectError(error.FileChanged, files[1].write(io, a));
    try t.tmp.dir.writeFile(io, .{ .sub_path = "base.toml.bak", .data = "mine" });
    try testing.expectEqualStrings("base.toml.bak.1", try left[0].write(io, a));
    try t.expect("base.toml.bak", "mine");
    try testing.expectEqual(0, (try plan(test_settings, &config, io, a, .{}, &diag)).len);

    // The written files mean what the old ones were read as.
    var after: Config = try .initFor(test_settings, testing.allocator);
    defer after.deinit();
    try after.useIncludes("include");
    after.useMigrations(&file_migrations, .{});
    try after.loadFile(io, t.tmp.dir, "app.toml", null, &diag);
    const written = try after.decode(test_settings, .{ .unknown = .reject }, &diag);
    try testing.expectEqualDeep(read, written);
}

test "a newer file fails to load, and an old one is not edited" {
    const io = testing.io;
    var t: TestDir = try .init(&.{
        .{ "new.toml", "schema_version = 9\n" },
        .{ "old.toml", "port = 1\n" },
        .{ "bad.toml", "timeout = 'soon'\n" },
        .{ "current.toml", "mode = 'x'\n" },
    });
    defer t.tmp.cleanup();
    var config: Config = try .initFor(test_settings, testing.allocator);
    defer config.deinit();
    config.useMigrations(&file_migrations, .{});
    var diag: Diagnostic = .{};
    const dir = t.tmp.dir;
    try testing.expectError(error.TooNew, config.loadFile(io, dir, "new.toml", null, &diag));
    try testing.expectEqualStrings("new.toml", diag.file);
    try testing.expectError(
        error.MigrationFailed,
        config.loadFile(io, dir, "bad.toml", null, &diag),
    );
    try testing.expectEqualStrings("timeout", diag.key);
    try testing.expectEqualStrings("cannot be brought up to date: NotANumber", diag.message);
    try config.loadFile(io, dir, "old.toml", null, &diag);
    try testing.expectError(
        error.NotEditable,
        config.setInFile(io, test_settings, "server.port", 2, .{}, &diag),
    );
    try t.expect("old.toml", "port = 1\n");
    // Without a version, and with nothing to migrate.
    try config.loadFile(io, dir, "current.toml", null, &diag);
    try config.setInFile(io, test_settings, "server.port", 2, .{ .file = "current.toml" }, &diag);
    try testing.expectEqual(2, (try config.getInt(u16, "server.port")).?);
}

test "a setting written into a file without a version gives it the current one" {
    const io = testing.io;
    const again = [_]Migration{
        .{ .to = 2, .steps = &.{
            .{ .change = .{ .from = "timeout", .to = "timeout", .with = toMillis } },
        } },
        .{ .to = 3, .steps = &.{
            .{ .set = .{ .key = "mode", .value = .{ .string = "safe" } } },
        } },
    };
    const X = struct { timeout: u32 = 0, mode: []const u8 = "fast" };
    var t: TestDir = try .init(&.{ .{ "app.toml", "mode = 'x'\n" }, .{ "note.toml", "# mine\n" } });
    defer t.tmp.cleanup();
    var config: Config = try .initFor(X, testing.allocator);
    defer config.deinit();
    config.useMigrations(&again, .{});
    var diag: Diagnostic = .{};
    try config.loadFile(io, t.tmp.dir, "app.toml", null, &diag);
    // Milliseconds, which reading the file as version 1 would multiply.
    try config.setInFile(io, X, "timeout", 5, .{}, &diag);
    try t.expect("app.toml", "mode = 'x'\ntimeout = 5\nschema_version = 3\n");
    try testing.expectEqual(5, (try config.getInt(u32, "timeout")).?);

    // A file with nothing in it is not behind, though a `set` step would add to it.
    var empty: Config = try .initFor(X, testing.allocator);
    defer empty.deinit();
    empty.useMigrations(&again, .{});
    try empty.loadFile(io, t.tmp.dir, "note.toml", null, &diag);
    try empty.setInFile(io, X, "timeout", 5, .{}, &diag);
    try t.expect("note.toml", "# mine\ntimeout = 5\nschema_version = 3\n");
    try testing.expectEqualStrings("fast", (try empty.getString("mode")).?);
}

test "an encrypted file is left to its owner, its values secret under the new names" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const weak: encrypted.Params = .{ .t = 1, .m = 64, .p = 1 };
    const sealed = try encrypted.encrypt(io, a, "port = 7\n", "pw", .toml, weak);
    var t: TestDir = try .init(&.{.{ "s.toml.enc", sealed }});
    defer t.tmp.cleanup();
    var config: Config = try .initFor(test_settings, testing.allocator);
    defer config.deinit();
    config.useMigrations(&file_migrations, .{});
    config.usePassphrase("pw");
    var diag: Diagnostic = .{};
    try config.loadFile(io, t.tmp.dir, "s.toml.enc", null, &diag);
    try testing.expectEqual(7, (try config.getInt(u16, "server.port")).?);
    try testing.expect(config.isSecret("server.port"));
    const files = try plan(test_settings, &config, io, a, .{ .rewrite = true }, &diag);
    try testing.expectEqual(1, files.len);
    try testing.expectEqual(null, files[0].text);
    try testing.expectError(error.Declined, files[0].write(io, a));
}
