//! `cli.install.command` and `cli.install.uninstall_command`: an app that puts itself
//! where the user's programs go, with its completion script and man pages if asked, and
//! takes back exactly what it put there.
//!
//! ```zig
//! const root = cli.command(.{ .name = "app", .subcommands = .{
//!     ..., cli.install.command, cli.install.uninstall_command,
//! } });
//! ```
//!
//! `app install` copies the running executable into the user's own directory for programs,
//! which needs no administrator:
//!
//! - Linux and the BSDs: `$XDG_BIN_HOME`, else `~/.local/bin`.
//! - macOS: `~/.local/bin` (`/usr/local/bin` belongs to the administrator, or Homebrew).
//! - Windows: `%LOCALAPPDATA%\Programs\<app>`.
//!
//! `--dir` names another. When the directory is not on `PATH`, it says what to add to the
//! shell's startup file, and at a terminal offers to add the line itself: asked each time,
//! never done silently (`--no-path` says nothing of `PATH`). `--completions` also installs
//! the completion script for `$SHELL` (as `completion install` does), and `--man` the man
//! pages (`docs.writeManTree`) into `$XDG_DATA_HOME/man/man1` (`~/.local/share/man/man1`).
//!
//! Everything written is listed in `install.manifest` in the app's state directory (see
//! `dirs.zig`); `app uninstall` deletes those files and nothing else, takes the `PATH`
//! line back out of the startup file when it added one, and deletes the list. On Windows
//! a running program cannot delete its own executable: uninstall says which file is left.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const Os = std.Target.Os.Tag;
const field = @import("field");
const replace = @import("replace");
const Command = @import("Command.zig");
const Context = @import("Context.zig");
const Messages = @import("Messages.zig");
const complete = @import("complete.zig");
const docs = @import("docs.zig");
const dirs = @import("dirs.zig");
const sets = @import("sets.zig");
const spec = @import("spec.zig");

/// What `commandWith` changes.
pub const Options = struct {
    /// Returns the file to copy, in place of the running executable
    /// (`std.process.executablePath`). For tests.
    source: ?*const fn (ctx: *Context) anyerror![]const u8 = null,
    /// The words after the app's name that print a completion script, named in the
    /// script's comment: `cli completion` where the completion command is mounted there.
    completion: []const u8 = "completion",
};

const Flags = struct {
    dir: ?[]const u8 = null,
    no_path: bool = false,
    completions: bool = false,
    man: bool = false,
};
const flags = sets.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .dir = .{ .help = "Install into this directory instead of the user's own for programs" },
    .no_path = .{ .help = "Say nothing about PATH, and offer no change to it" },
    .completions = .{ .help = "Also install the completion script for $SHELL" },
    .man = .{ .help = "Also install the man pages" },
} }}), .{ .fields = .{
    .dir = .{ .value_name = "path", .complete = .from(completeDirectories) },
} });

fn completeDirectories(_: *Context, _: []const u8) ![]const Command.Candidate {
    return &.{.directories};
}

/// `install`, copying the running executable.
pub const command = commandWith(.{});

/// `install`, with `options`.
pub fn commandWith(comptime options: Options) Command {
    return spec.command(.{
        .name = "install",
        .summary = "Install this program for the current user",
        .description =
        \\Copy this program into the user's own directory for programs (~/.local/bin;
        \\%LOCALAPPDATA%\Programs\<app> on Windows), or --dir, and say how to put that
        \\directory on PATH when it is not. --completions and --man also install the
        \\completion script for $SHELL and the man pages. "uninstall" removes exactly what
        \\was installed.
        ,
        .flags = flags,
        .dry_run = true,
        .run = struct {
            fn run(ctx: *Context, f: Flags) !void {
                try runInstall(ctx, f, options);
            }
        }.run,
    });
}

/// `uninstall`: deletes what `install` recorded.
pub const uninstall_command = spec.command(.{
    .name = "uninstall",
    .summary = "Remove what install installed",
    .description =
    \\Delete the files "install" wrote (the program, its completion script, its man pages)
    \\and the PATH line it added, as it recorded them, and nothing else.
    ,
    .dry_run = true,
    .run = runUninstall,
});

/// The directory programs are installed into for `app` on `os`, from `environ`; null
/// without a home directory.
pub fn binDir(
    arena: Allocator,
    environ: *const Environ.Map,
    os: Os,
    app: []const u8,
) Allocator.Error!?[]const u8 {
    if (os == .windows) {
        const local = nonEmpty(environ, "LOCALAPPDATA") orelse return null;
        return try std.mem.join(arena, "\\", &.{ trim(local), "Programs", app });
    }
    if (os != .macos) if (nonEmpty(environ, "XDG_BIN_HOME")) |dir| {
        if (dir[0] == '/') return dir;
    };
    const home = nonEmpty(environ, "HOME") orelse return null;
    return try std.mem.join(arena, "/", &.{ trim(home), ".local/bin" });
}

/// Where man pages go: `$XDG_DATA_HOME/man/man1`, else `~/.local/share/man/man1`; null on
/// Windows, which has no man pages, or without a home directory.
pub fn manDir(arena: Allocator, environ: *const Environ.Map, os: Os) Allocator.Error!?[]const u8 {
    if (os == .windows) return null;
    if (nonEmpty(environ, "XDG_DATA_HOME")) |dir| if (dir[0] == '/') {
        return try std.mem.join(arena, "/", &.{ trim(dir), "man/man1" });
    };
    const home = nonEmpty(environ, "HOME") orelse return null;
    return try std.mem.join(arena, "/", &.{ trim(home), ".local/share/man/man1" });
}

/// Whether `dir` is one of the entries of `$PATH`.
pub fn onPath(environ: *const Environ.Map, os: Os, dir: []const u8) bool {
    const path = environ.get(if (os == .windows) "Path" else "PATH") orelse
        environ.get("PATH") orelse return false;
    var entries = std.mem.tokenizeScalar(u8, path, if (os == .windows) ';' else ':');
    while (entries.next()) |entry| {
        const a = std.mem.trimEnd(u8, entry, "/\\");
        const b = std.mem.trimEnd(u8, dir, "/\\");
        if (if (os == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b)) {
            return true;
        }
    }
    return false;
}

/// The startup file of the shell `$SHELL` names, and the line that puts `dir` on `PATH`
/// in it; null for a shell this does not know.
pub fn pathLine(
    arena: Allocator,
    environ: *const Environ.Map,
    dir: []const u8,
) !?struct { file: []const u8, line: []const u8 } {
    const home = nonEmpty(environ, "HOME") orelse return null;
    const shell = std.fs.path.basename(environ.get("SHELL") orelse return null);
    const join = std.fs.path.join;
    if (std.mem.eql(u8, shell, "zsh")) return .{
        .file = try join(arena, &.{ nonEmpty(environ, "ZDOTDIR") orelse home, ".zshrc" }),
        .line = try std.fmt.allocPrint(arena, "export PATH=\"{s}:$PATH\"", .{dir}),
    };
    if (std.mem.eql(u8, shell, "bash")) return .{
        .file = try join(arena, &.{ home, ".bashrc" }),
        .line = try std.fmt.allocPrint(arena, "export PATH=\"{s}:$PATH\"", .{dir}),
    };
    if (std.mem.eql(u8, shell, "fish")) return .{
        .file = try join(arena, &.{
            nonEmpty(environ, "XDG_CONFIG_HOME") orelse try join(arena, &.{ home, ".config" }),
            "fish",
            "config.fish",
        }),
        .line = try std.fmt.allocPrint(arena, "fish_add_path \"{s}\"", .{dir}),
    };
    return null;
}

const manifest_name = "install.manifest";

/// One line of the manifest: `file <path>`, or `line <file>\t<text>` for a line added to a
/// file.
const Entry = union(enum) {
    file: []const u8,
    line: struct { file: []const u8, text: []const u8 },
};

fn runInstall(ctx: *Context, f: Flags, comptime options: Options) !void {
    const m = ctx.messages;
    const os = builtin.os.tag;
    const dir = f.dir orelse try binDir(ctx.arena, ctx.environ, os, ctx.app_name) orelse
        return ctx.fail("{s}", .{m.install_no_home});
    const source = (if (options.source) |source| source(ctx) else exe: {
        break :exe std.process.executablePathAlloc(ctx.io, ctx.arena);
    }) catch |err| return ctx.fail("{s}: {s}", .{ m.install_no_executable, @errorName(err) });
    const exe_name = if (os == .windows)
        try std.mem.concat(ctx.arena, u8, &.{ ctx.app_name, ".exe" })
    else
        ctx.app_name;
    const target = try std.fs.path.join(ctx.arena, &.{ dir, exe_name });
    var entries: std.ArrayList(Entry) = .empty;
    // What was written before a failure stays listed, so uninstall can take it back.
    errdefer if (!ctx.dry_run and entries.items.len > 0) saveManifest(ctx, entries.items) catch {};

    if (ctx.dry_run) {
        try Messages.render(ctx.out, m.install_would_copy, &.{ source, target });
        try ctx.out.writeByte('\n');
    } else {
        const cwd = Io.Dir.cwd();
        const same = sameFile(ctx.io, source, target);
        if (!same) cwd.copyFile(source, cwd, target, ctx.io, .{ .make_path = true }) catch |err|
            return ctx.fail("{s}: {s}", .{ target, @errorName(err) });
        try entries.append(ctx.arena, .{ .file = target });
        try Messages.render(ctx.out, m.install_copied, &.{target});
        try ctx.out.writeByte('\n');
    }

    if (f.completions) completions: {
        const login = ctx.environ.get("SHELL") orelse "";
        const shell = complete.Shell.fromName(std.fs.path.basename(login)) orelse {
            ctx.warn("{s}", .{m.install_no_shell});
            break :completions;
        };
        const generator = try std.fmt.allocPrint(ctx.arena, "{s} {s} {t}", .{
            ctx.app_name,
            options.completion,
            shell,
        });
        const written = try complete.installScript(ctx, shell, generator) orelse {
            ctx.warn("{s}", .{m.install_no_shell});
            break :completions;
        };
        if (!ctx.dry_run) try entries.append(ctx.arena, .{ .file = written });
    }

    if (f.man) man: {
        const man = try manDir(ctx.arena, ctx.environ, os) orelse {
            ctx.warn("{s}", .{m.install_no_man});
            break :man;
        };
        var names: std.ArrayList([]const u8) = .empty;
        const listed: docs.ManNames = .{ .arena = ctx.arena, .list = &names };
        const opts: docs.Options = .{ .exit_statuses = try docs.exitStatuses(ctx) };
        if (ctx.dry_run) {
            try docs.writeManTreeListed(ctx.io, null, ctx.path[0], opts, listed);
        } else {
            const cwd = Io.Dir.cwd();
            cwd.createDirPath(ctx.io, man) catch |err|
                return ctx.fail("{s}: {s}", .{ man, @errorName(err) });
            var man_dir = cwd.openDir(ctx.io, man, .{}) catch |err|
                return ctx.fail("{s}: {s}", .{ man, @errorName(err) });
            defer man_dir.close(ctx.io);
            const wrote = docs.writeManTreeListed(ctx.io, man_dir, ctx.path[0], opts, listed);
            for (names.items) |name| {
                try entries.append(ctx.arena, .{
                    .file = try std.fs.path.join(ctx.arena, &.{ man, name }),
                });
            }
            wrote catch |err| return ctx.fail("{s}: {s}", .{ man, @errorName(err) });
        }
        const count = try std.fmt.allocPrint(ctx.arena, "{d}", .{names.items.len});
        const done = if (ctx.dry_run) m.install_would_write_man else m.install_wrote_man;
        try Messages.render(ctx.out, done, &.{ count, man });
        try ctx.out.writeByte('\n');
    }

    if (!f.no_path and !onPath(ctx.environ, os, dir)) path: {
        const how = try pathLine(ctx.arena, ctx.environ, dir) orelse {
            try Messages.render(ctx.out, m.install_not_on_path, &.{dir});
            try ctx.out.writeByte('\n');
            break :path;
        };
        try Messages.render(ctx.out, m.install_add_line, &.{ dir, how.file, how.line });
        try ctx.out.writeByte('\n');
        if (ctx.dry_run or !ctx.interactive or ctx.in == null) break :path;
        const limit: Io.Limit = .limited(1 << 20);
        const rc = Io.Dir.cwd().readFileAlloc(ctx.io, how.file, ctx.arena, limit) catch "";
        if (std.mem.indexOf(u8, rc, how.line) != null) break :path; // Added before.
        if (!try ask(ctx, how.file)) break :path;
        appendLine(ctx.arena, ctx.io, how.file, how.line) catch |err|
            return ctx.fail("{s}: {s}", .{ how.file, @errorName(err) });
        try entries.append(ctx.arena, .{ .line = .{ .file = how.file, .text = how.line } });
        try Messages.render(ctx.out, m.install_added_line, &.{how.file});
        try ctx.out.writeByte('\n');
    }

    if (ctx.dry_run) return;
    try saveManifest(ctx, entries.items);
}

/// Asks whether to add the `PATH` line to `file`; true for yes.
fn ask(ctx: *Context, file: []const u8) !bool {
    const question = try Messages.text(ctx.arena, ctx.messages.install_ask_add, &.{file});
    try Messages.render(ctx.err, ctx.messages.confirm_prompt, &.{question});
    try ctx.err.flush();
    const line = ctx.in.?.takeDelimiter('\n') catch null orelse "";
    const answer = std.mem.trim(u8, line, " \t\r");
    var yes = std.mem.splitScalar(u8, ctx.messages.confirm_yes, '|');
    while (yes.next()) |word| if (std.ascii.eqlIgnoreCase(word, answer)) return true;
    return false;
}

fn sameFile(io: Io, a: []const u8, b: []const u8) bool {
    const cwd = Io.Dir.cwd();
    const sa = cwd.statFile(io, a, .{}) catch return false;
    const sb = cwd.statFile(io, b, .{}) catch return false;
    return sa.inode == sb.inode and sa.size == sb.size;
}

fn appendLine(arena: Allocator, io: Io, path: []const u8, line: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const held = try replace.hold(io, cwd, path);
    defer if (held) |h| h.close(io);
    const old = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => |e| return e,
    };
    const sep: []const u8 = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
    const text = try std.mem.concat(arena, u8, &.{ old, sep, line, "\n" });
    try replace.file(io, cwd, path, text, .default_file);
}

/// `text` without the line `line`, or null when it has none.
fn removeLine(arena: Allocator, text: []const u8, line: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var found = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |l| {
        if (!found and std.mem.eql(u8, std.mem.trimEnd(u8, l, "\r"), line)) {
            found = true;
            _ = lines.peek() orelse break;
            continue;
        }
        if (!first) try out.append(arena, '\n');
        try out.appendSlice(arena, l);
        first = false;
    }
    return if (found) out.items else null;
}

fn manifestPath(ctx: *Context) ![]const u8 {
    const state = try dirs.of(ctx.arena, ctx.environ, builtin.os.tag, .state, ctx.app_name);
    return std.fs.path.join(ctx.arena, &.{ state, manifest_name });
}

fn saveManifest(ctx: *Context, entries: []const Entry) !void {
    const path = manifestPath(ctx) catch |err|
        return ctx.fail("{s}: {s}", .{ ctx.messages.install_no_home, @errorName(err) });
    // What an earlier install recorded stays listed, so uninstall still finds it.
    var all: std.ArrayList(Entry) = .empty;
    for (try loadManifest(ctx, path)) |old| try all.append(ctx.arena, old);
    for (entries) |new| {
        const known = for (all.items) |old| {
            if (sameEntry(old, new)) break true;
        } else false;
        if (!known) try all.append(ctx.arena, new);
    }
    var text: Io.Writer.Allocating = .init(ctx.arena);
    for (all.items) |entry| switch (entry) {
        .file => |file| try text.writer.print("file {s}\n", .{file}),
        .line => |l| try text.writer.print("line {s}\t{s}\n", .{ l.file, l.text }),
    };
    replace.file(ctx.io, .cwd(), path, text.written(), .default_file) catch |err|
        return ctx.fail("{s}: {s}", .{ path, @errorName(err) });
}

fn sameEntry(a: Entry, b: Entry) bool {
    return switch (a) {
        .file => |x| b == .file and std.mem.eql(u8, x, b.file),
        .line => |x| b == .line and std.mem.eql(u8, x.file, b.line.file) and
            std.mem.eql(u8, x.text, b.line.text),
    };
}

fn loadManifest(ctx: *Context, path: []const u8) ![]const Entry {
    const cwd = Io.Dir.cwd();
    const text = cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(1 << 20)) catch |err|
        switch (err) {
            error.FileNotFound => return &.{},
            else => |e| return e,
        };
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "file ")) {
            try entries.append(ctx.arena, .{ .file = line["file ".len..] });
        } else if (std.mem.startsWith(u8, line, "line ")) {
            const rest = line["line ".len..];
            const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse continue;
            try entries.append(ctx.arena, .{ .line = .{
                .file = rest[0..tab],
                .text = rest[tab + 1 ..],
            } });
        }
    }
    return entries.items;
}

fn runUninstall(ctx: *Context) !void {
    const m = ctx.messages;
    const path = manifestPath(ctx) catch |err|
        return ctx.fail("{s}: {s}", .{ m.install_no_home, @errorName(err) });
    const entries = try loadManifest(ctx, path);
    if (entries.len == 0) return ctx.fail("{s}", .{m.uninstall_nothing});
    const cwd = Io.Dir.cwd();
    var self_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const self = if (std.process.executablePath(ctx.io, &self_buffer)) |n|
        self_buffer[0..n]
    else |_|
        "";
    for (entries) |entry| switch (entry) {
        .file => |file| {
            if (ctx.dry_run) {
                try Messages.render(ctx.out, m.uninstall_would_remove, &.{file});
                try ctx.out.writeByte('\n');
                continue;
            }
            if (builtin.os.tag == .windows and std.ascii.eqlIgnoreCase(file, self)) {
                ctx.warn("{s}", .{try Messages.text(ctx.arena, m.uninstall_running, &.{file})});
                continue;
            }
            cwd.deleteFile(ctx.io, file) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return ctx.fail("{s}: {s}", .{ file, @errorName(err) }),
            };
            try Messages.render(ctx.out, m.uninstall_removed, &.{file});
            try ctx.out.writeByte('\n');
        },
        .line => |l| {
            const limit: Io.Limit = .limited(1 << 20);
            const held = try replace.hold(ctx.io, cwd, l.file);
            defer if (held) |h| h.close(ctx.io);
            const text = cwd.readFileAlloc(ctx.io, l.file, ctx.arena, limit) catch |err|
                switch (err) {
                    error.FileNotFound => continue,
                    else => return ctx.fail("{s}: {s}", .{ l.file, @errorName(err) }),
                };
            const without = try removeLine(ctx.arena, text, l.text) orelse continue;
            if (ctx.dry_run) {
                try Messages.render(ctx.out, m.uninstall_would_remove_line, &.{ l.text, l.file });
                try ctx.out.writeByte('\n');
                continue;
            }
            replace.file(ctx.io, cwd, l.file, without, .default_file) catch |err|
                return ctx.fail("{s}: {s}", .{ l.file, @errorName(err) });
            try Messages.render(ctx.out, m.uninstall_removed_line, &.{ l.text, l.file });
            try ctx.out.writeByte('\n');
        },
    };
    if (ctx.dry_run) return;
    cwd.deleteFile(ctx.io, path) catch {};
}

fn nonEmpty(environ: *const Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ.get(name) orelse return null;
    return if (value.len > 0) value else null;
}

fn trim(path: []const u8) []const u8 {
    return std.mem.trimEnd(u8, path, "/\\");
}

const testing = std.testing;
const cli_testing = @import("testing.zig");

fn testSource(ctx: *Context) anyerror![]const u8 {
    return ctx.environ.get("TEST_SOURCE").?;
}

const test_root = spec.command(.{
    .name = "app",
    .subcommands = .{ commandWith(.{ .source = testSource }), uninstall_command },
});

test "where programs and man pages go, and whether a directory is on PATH" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Environ.Map = .init(a);
    try env.put("HOME", "/home/u/");
    try env.put("PATH", "/usr/bin:/home/u/.local/bin/");
    try testing.expectEqualStrings("/home/u/.local/bin", (try binDir(a, &env, .linux, "app")).?);
    try testing.expectEqualStrings("/home/u/.local/bin", (try binDir(a, &env, .macos, "app")).?);
    try testing.expect(onPath(&env, .linux, "/home/u/.local/bin"));
    try testing.expect(!onPath(&env, .linux, "/opt/bin"));
    try env.put("XDG_BIN_HOME", "/xdg/bin");
    try testing.expectEqualStrings("/xdg/bin", (try binDir(a, &env, .linux, "app")).?);
    try testing.expectEqualStrings("/home/u/.local/bin", (try binDir(a, &env, .macos, "app")).?);
    try env.put("LOCALAPPDATA", "C:\\Users\\u\\AppData\\Local");
    try testing.expectEqualStrings(
        "C:\\Users\\u\\AppData\\Local\\Programs\\app",
        (try binDir(a, &env, .windows, "app")).?,
    );
    try testing.expectEqual(null, try manDir(a, &env, .windows));
    const man = (try manDir(a, &env, .linux)).?;
    try testing.expectEqualStrings("/home/u/.local/share/man/man1", man);
    try env.put("SHELL", "/usr/bin/fish");
    const fish = (try pathLine(a, &env, "/opt/bin")).?;
    try testing.expectEqualStrings("fish_add_path \"/opt/bin\"", fish.line);
    try env.put("SHELL", "/bin/tcsh");
    try testing.expectEqual(null, try pathLine(a, &env, "/opt/bin"));
}

test "removeLine takes out one line, and leaves the rest as it was" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = (try removeLine(arena.allocator(), "a\nexport X\nb\n", "export X")).?;
    try testing.expectEqualStrings("a\nb\n", out);
    try testing.expectEqual(null, try removeLine(arena.allocator(), "a\n", "export X"));
}

/// An `Io` whose disk is full: files open, and take nothing.
fn fullDisk(vtable: *Io.VTable) Io {
    vtable.* = testing.io.vtable.*;
    vtable.operate = struct {
        fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
            if (op == .file_write_streaming) return .{ .file_write_streaming = error.NoSpaceLeft };
            return testing.io.vtable.operate(userdata, op);
        }
    }.operate;
    return .{ .userdata = testing.io.userdata, .vtable = vtable };
}

test "a full disk leaves the shell's startup file as it was" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const rc = try std.fs.path.join(a, &.{ dir, ".bashrc" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".bashrc", .data = "alias x=y\n" });
    var vtable: Io.VTable = undefined;
    const io = fullDisk(&vtable);
    try testing.expectError(error.NoSpaceLeft, appendLine(a, io, rc, "PATH=x"));
    const kept = try tmp.dir.readFileAlloc(testing.io, ".bashrc", a, .limited(256));
    try testing.expectEqualStrings("alias x=y\n", kept);
}

test "install copies and records, and uninstall removes exactly that" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const state = try std.fs.path.join(a, &.{ base, "state" });
    const source = try std.fs.path.join(a, &.{ base, "app-build" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app-build", .data = "#!/bin/sh\n" });
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zshrc", .data = "alias x=y\n" });
    const env: []const [2][]const u8 = &.{
        .{ "HOME", home },
        .{ "XDG_STATE_HOME", state },
        .{ "SHELL", "/bin/zsh" },
        .{ "PATH", "/usr/bin" },
        .{ "TEST_SOURCE", source },
    };
    const app: @import("App.zig") = .{ .root = &test_root, .completion_command = false };

    // Not at a terminal: the PATH line is only shown.
    const all: []const []const u8 = &.{ "install", "--completions", "--man" };
    const first = try cli_testing.run(app, all, .{ .env = env });
    defer first.deinit();
    try testing.expectEqual(0, first.status);
    const bin = try std.fs.path.join(a, &.{ home, ".local/bin/app" });
    try testing.expect(std.mem.indexOf(u8, first.out, bin) != null);
    try testing.expect(std.mem.indexOf(u8, first.out, "add this line to") != null);
    const copied = try tmp.dir.readFileAlloc(io, "home/.local/bin/app", a, .limited(64));
    try testing.expectEqualStrings("#!/bin/sh\n", copied);
    try tmp.dir.access(io, "home/.zfunc/_app", .{});
    try tmp.dir.access(io, "home/.local/share/man/man1/app-install.1", .{});
    const rc = try tmp.dir.readFileAlloc(io, "home/.zshrc", a, .limited(256));
    try testing.expectEqualStrings("alias x=y\n", rc);

    // At a terminal, a yes adds the line, and the manifest records it.
    const again = try cli_testing.run(app, &.{"install"}, .{ .env = env, .stdin = "y\n" });
    defer again.deinit();
    try testing.expectEqual(0, again.status);
    const added = try tmp.dir.readFileAlloc(io, "home/.zshrc", a, .limited(256));
    const line = try std.fmt.allocPrint(a, "export PATH=\"{s}/.local/bin:$PATH\"", .{home});
    const want = try std.mem.concat(a, u8, &.{ "alias x=y\n", line, "\n" });
    try testing.expectEqualStrings(want, added);
    const manifest_path = "state/app/install.manifest";
    const manifest = try tmp.dir.readFileAlloc(io, manifest_path, a, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, manifest, "app-install.1") != null);
    try testing.expect(std.mem.indexOf(u8, manifest, line) != null);

    // Something else in the same directories stays.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.local/bin/other", .data = "x" });
    const dry = try cli_testing.run(app, &.{ "uninstall", "--dry-run" }, .{ .env = env });
    defer dry.deinit();
    try testing.expectEqual(0, dry.status);
    try tmp.dir.access(io, "home/.local/bin/app", .{});
    const gone = try cli_testing.run(app, &.{"uninstall"}, .{ .env = env });
    defer gone.deinit();
    try testing.expectEqual(0, gone.status);
    for ([_][]const u8{
        "home/.local/bin/app",
        "home/.zfunc/_app",
        "home/.local/share/man/man1/app.1",
        "home/.local/share/man/man1/app-install.1",
        manifest_path,
    }) |removed| try testing.expectError(error.FileNotFound, tmp.dir.access(io, removed, .{}));
    try tmp.dir.access(io, "home/.local/bin/other", .{});
    const kept = try tmp.dir.readFileAlloc(io, "home/.zshrc", a, .limited(256));
    try testing.expectEqualStrings("alias x=y\n", kept);

    const nothing = try cli_testing.run(app, &.{"uninstall"}, .{ .env = env });
    defer nothing.deinit();
    try testing.expectEqual(1, nothing.status);
}
