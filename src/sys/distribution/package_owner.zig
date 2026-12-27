//! Which package manager, if any, owns an executable, so that a program replacing itself
//! (`update.apply`, `termancy update`) leaves the manager's file alone and says how to update
//! instead.
//!
//! | manager | how it is known |
//! |---|---|
//! | Homebrew, Nix, Snap | the path: `Cellar/<formula>/`, `/nix/store/`, `/snap/<name>/` |
//! | Scoop | the path: `scoop\apps\<name>\` |
//! | a package `packages` made | the file it installs, `/usr/share/<package>/package` |
//! | dpkg, pacman, apk | their own databases, which are text files, read here |
//! | rpm | `rpm -qf`, run by `.thorough` alone |
//!
//! Databases are asked only about paths a system package may use: `/usr` but for `/usr/local`,
//! `/bin`, `/sbin`, `/lib*`, and `/opt`. A database that is there and cannot be read is
//! `error.OwnerUnknown`, never "nobody".

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Who installed an executable.
pub const Owner = struct {
    manager: Manager,
    /// The package's name, as the manager's commands take it.
    package: []const u8,
    /// The command that updates it. Those that need root do not say `sudo`, but for one the
    /// package names itself (`packages.Build.update_command`).
    command: []const u8,
};

/// The package managers `find` knows.
pub const Manager = enum {
    homebrew,
    nix,
    snap,
    scoop,
    dpkg,
    rpm,
    pacman,
    apk,

    /// `Homebrew`, `dpkg`...
    pub fn displayName(manager: Manager) []const u8 {
        return switch (manager) {
            .homebrew => "Homebrew",
            .nix => "Nix",
            .snap => "Snap",
            .scoop => "Scoop",
            .dpkg, .rpm, .pacman, .apk => @tagName(manager),
        };
    }
};

/// How far `find` goes.
pub const Effort = enum {
    /// Reads a few files and runs nothing: the path, the package's own file, and the
    /// databases' entries for a package named like the executable. A package it misses is null.
    quick,
    /// Asks every database about the path, and runs `/usr/bin/rpm` where there is one.
    thorough,
};

pub const Error = Allocator.Error || Io.Cancelable || error{
    /// A package manager's database is there but cannot be asked.
    OwnerUnknown,
};

/// Where a package made by `packages` says so, below `/`: the manager's tag, a space, and the
/// package's name on the first line; its update command, if it has one, on the second.
pub fn markerPath(arena: Allocator, package: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena, "usr/share/{s}/package", .{package});
}

/// The owner of the executable at `exe_path` (relative to `dir`, symbolic links followed), or
/// null for one nobody owns or that does not exist. The result is in `arena`.
pub fn find(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    exe_path: []const u8,
    effort: Effort,
) Error!?Owner {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = dir.realPathFile(io, exe_path, &buffer) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.Canceled => return error.Canceled,
        else => return error.OwnerUnknown,
    };
    const real = buffer[0..len];
    if (try ownerFromPath(arena, real)) |owner| return owner;
    if (builtin.os.tag == .windows or builtin.os.tag.isDarwin()) return null;
    var root = Io.Dir.openDirAbsolute(io, "/", .{}) catch |err| return lost(err);
    defer root.close(io);
    return ownerFromSystem(arena, io, root, real[1..], effort);
}

/// `error.Canceled` as it is; anything else means the owner is not known.
fn lost(err: anyerror) error{ Canceled, OwnerUnknown } {
    return if (err == error.Canceled) error.Canceled else error.OwnerUnknown;
}

/// The managers that keep each package in a directory of its own.
fn ownerFromPath(arena: Allocator, path: []const u8) Error!?Owner {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, path, if (builtin.os.tag == .windows) "/\\" else "/");
    while (it.next()) |part| try parts.append(arena, part);
    const names = parts.items;
    for (names, 0..) |part, i| {
        // The package, then what is in it: a version, or the file.
        if (i + 2 >= names.len) break;
        const next = names[i + 1];
        if (std.mem.eql(u8, part, "Cellar")) {
            return try owned(arena, .homebrew, next, "brew upgrade {s}");
        }
        if (std.mem.eql(u8, part, "Caskroom")) {
            return try owned(arena, .homebrew, next, "brew upgrade --cask {s}");
        }
        if (i == 0 and std.mem.eql(u8, part, "nix") and std.mem.eql(u8, next, "store")) {
            return try owned(arena, .nix, nixName(names[2]), "nix profile upgrade {s}");
        }
        // `/snap/<name>/<revision>/...`, or `/var/lib/snapd/snap/...` where `/snap` is a link.
        const snapd = i == 3 and std.mem.eql(u8, names[2], "snapd");
        if ((i == 0 or snapd) and std.mem.eql(u8, part, "snap")) {
            return try owned(arena, .snap, next, "snap refresh {s}");
        }
        if (std.ascii.eqlIgnoreCase(part, "scoop") and std.ascii.eqlIgnoreCase(next, "apps") and
            i + 3 < names.len)
        {
            return try owned(arena, .scoop, names[i + 2], "scoop update {s}");
        }
    }
    return null;
}

/// `<hash>-<name>-<version>` -> `<name>`: the version starts at the first digit after a `-`.
fn nixName(entry: []const u8) []const u8 {
    const name = entry[if (std.mem.indexOfScalar(u8, entry, '-')) |dash| dash + 1 else 0..];
    for (name, 0..) |byte, i| if (byte == '-' and i > 0 and i + 1 < name.len and
        std.ascii.isDigit(name[i + 1])) return name[0..i];
    return name;
}

fn owned(
    arena: Allocator,
    manager: Manager,
    package: []const u8,
    comptime command: []const u8,
) Error!Owner {
    // The name goes to the terminal, and into a command the user may paste.
    if (package.len == 0) return error.OwnerUnknown;
    for (package) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '@', ':', '+', '-' => {},
        else => return error.OwnerUnknown,
    };
    const name = try arena.dupe(u8, package);
    return .{
        .manager = manager,
        .package = name,
        .command = try std.fmt.allocPrint(arena, command, .{name}),
    };
}

/// `path` and everything read here are below `root`, which is `/` but in tests.
fn ownerFromSystem(
    arena: Allocator,
    io: Io,
    root: Io.Dir,
    path: []const u8,
    effort: Effort,
) Error!?Owner {
    const first = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse return null];
    const system = for ([_][]const u8{ "usr", "bin", "sbin", "opt" }) |name| {
        if (std.mem.eql(u8, first, name)) break true;
    } else std.mem.startsWith(u8, first, "lib");
    if (!system or std.mem.startsWith(u8, path, "usr/local/")) return null;

    if (try ownerFromMarker(arena, io, root, path)) |owner| return owner;
    if (try dpkgPackage(arena, io, root, path, effort)) |name| {
        return try owned(arena, .dpkg, name, "apt install --only-upgrade {s}");
    }
    if (try pacmanPackage(arena, io, root, path, effort)) |name| {
        return try owned(arena, .pacman, name, "pacman -Syu {s}");
    }
    if (try apkPackage(arena, io, root, path)) |name| {
        return try owned(arena, .apk, name, "apk add --upgrade {s}");
    }
    if (effort == .thorough) if (try rpmPackage(arena, io, root, path)) |name| {
        return try rpmOwner(arena, io, root, name);
    };
    return null;
}

fn exists(io: Io, root: Io.Dir, path: []const u8) Error!bool {
    root.access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return lost(e),
    };
    return true;
}

/// The file's bytes, or null when there is none.
fn read(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8) Error!?[]const u8 {
    return dir.readFileAlloc(io, path, arena, .limited(256 << 20)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        error.OutOfMemory => error.OutOfMemory,
        else => |e| lost(e),
    };
}

fn ownerFromMarker(arena: Allocator, io: Io, root: Io.Dir, path: []const u8) Error!?Owner {
    // `packages` names the executable after the package.
    if (!std.mem.startsWith(u8, path, "usr/bin/")) return null;
    const marker = try markerPath(arena, std.fs.path.basename(path));
    const text = try read(arena, io, root, marker) orelse return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const line = lines.first();
    // A program's own file of that name says something else.
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const name = line[space + 1 ..];
    var owner = if (std.mem.eql(u8, line[0..space], "deb"))
        try owned(arena, .dpkg, name, "apt install --only-upgrade {s}")
    else if (std.mem.eql(u8, line[0..space], "rpm"))
        try rpmOwner(arena, io, root, name)
    else
        return null;
    const command = lines.next() orelse "";
    for (command) |byte| if (std.ascii.isControl(byte)) return owner;
    if (command.len > 0) owner.command = command;
    return owner;
}

/// With the front end this system has.
fn rpmOwner(arena: Allocator, io: Io, root: Io.Dir, name: []const u8) Error!Owner {
    if (try exists(io, root, "run/ostree-booted")) {
        return owned(arena, .rpm, name, "rpm-ostree upgrade # {s}");
    }
    if (try exists(io, root, "usr/bin/zypper")) {
        return owned(arena, .rpm, name, "zypper update {s}");
    }
    return owned(arena, .rpm, name, "dnf upgrade {s}");
}

/// Whether `text` has the line `path`, after `prefix`.
fn hasLine(text: []const u8, prefix: []const u8, path: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, path)) |start| : (at = start + 1) {
        const end = start + path.len;
        if (end < text.len and text[end] != '\n') continue;
        const line = if (std.mem.lastIndexOfScalar(u8, text[0..start], '\n')) |i| i + 1 else 0;
        if (std.mem.eql(u8, text[line..start], prefix)) return true;
    }
    return false;
}

/// `usr/bin/x` -> `bin/x`: how a package from before /usr was merged lists it.
fn unmerged(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "usr/")) path["usr/".len..] else path;
}

fn dpkgPackage(
    arena: Allocator,
    io: Io,
    root: Io.Dir,
    path: []const u8,
    effort: Effort,
) Error!?[]const u8 {
    // One `<package>[:<arch>].list` of paths for each package.
    var info = root.openDir(io, "var/lib/dpkg/info", .{ .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound => return null,
            else => |e| return lost(e),
        };
    defer info.close(io);
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    const base = std.fs.path.basename(path);
    var entries = info.iterate();
    while (entries.next(io) catch |err| return lost(err)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".list")) continue;
        const stem = entry.name[0 .. entry.name.len - ".list".len];
        const name = stem[0 .. std.mem.indexOfScalar(u8, stem, ':') orelse stem.len];
        if (effort == .quick and !std.mem.eql(u8, name, base)) continue;
        _ = scratch.reset(.retain_capacity);
        const text = try read(scratch.allocator(), io, info, entry.name) orelse continue;
        if (hasLine(text, "/", path) or hasLine(text, "/", unmerged(path))) {
            return try arena.dupe(u8, name);
        }
    }
    return null;
}

fn pacmanPackage(
    arena: Allocator,
    io: Io,
    root: Io.Dir,
    path: []const u8,
    effort: Effort,
) Error!?[]const u8 {
    // One `<package>-<version>-<release>/files` of paths for each package.
    var local = root.openDir(io, "var/lib/pacman/local", .{ .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound => return null,
            else => |e| return lost(e),
        };
    defer local.close(io);
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    const base = std.fs.path.basename(path);
    var entries = local.iterate();
    while (entries.next(io) catch |err| return lost(err)) |entry| {
        const release = std.mem.lastIndexOfScalar(u8, entry.name, '-') orelse continue;
        const version = std.mem.lastIndexOfScalar(u8, entry.name[0..release], '-') orelse continue;
        const name = entry.name[0..version];
        if (effort == .quick and !std.mem.eql(u8, name, base)) continue;
        _ = scratch.reset(.retain_capacity);
        const files = try std.fs.path.join(scratch.allocator(), &.{ entry.name, "files" });
        const text = try read(scratch.allocator(), io, local, files) orelse continue;
        if (hasLine(text, "", path)) return try arena.dupe(u8, name);
    }
    return null;
}

fn apkPackage(arena: Allocator, io: Io, root: Io.Dir, path: []const u8) Error!?[]const u8 {
    for ([_][]const u8{ "usr/lib/apk/db/installed", "lib/apk/db/installed" }) |database| {
        const text = try read(arena, io, root, database) orelse continue;
        if (apkOwner(text, path) orelse apkOwner(text, unmerged(path))) |name| return name;
    }
    return null;
}

/// In a package's paragraph: `P:<package>`, then `F:<directory>` before its files' `R:<name>`.
fn apkOwner(text: []const u8, path: []const u8) ?[]const u8 {
    const directory = std.fs.path.dirname(path) orelse "";
    const base = std.fs.path.basename(path);
    var package: []const u8 = "";
    var inside = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < 2 or line[1] != ':') continue;
        switch (line[0]) {
            'P' => package = line[2..],
            'F' => inside = std.mem.eql(u8, line[2..], directory),
            'R' => if (inside and std.mem.eql(u8, line[2..], base)) return package,
            else => {},
        }
    }
    return null;
}

fn rpmPackage(arena: Allocator, io: Io, root: Io.Dir, path: []const u8) Error!?[]const u8 {
    if (!try exists(io, root, "usr/bin/rpm")) {
        // An image may have packages without the program that installed them.
        for ([_][]const u8{ "usr/lib/sysimage/rpm", "var/lib/rpm" }) |place| {
            for ([_][]const u8{ "rpmdb.sqlite", "Packages.db", "Packages" }) |file| {
                const database = try std.fs.path.join(arena, &.{ place, file });
                if (try exists(io, root, database)) return error.OwnerUnknown;
            }
        }
        return null;
    }
    // Its databases are binary, in three formats. Nothing is taken from the environment: this
    // may run as root.
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("LC_ALL", "C");
    try environ.put("PATH", "/usr/bin:/bin");
    const absolute = try std.fmt.allocPrint(arena, "/{s}", .{path});
    const result = std.process.run(arena, io, .{
        .argv = &.{ "/usr/bin/rpm", "-qf", "--queryformat", "%{NAME}\\n", absolute },
        .environ_map = &environ,
        .stdout_limit = .limited(64 << 10),
        .stderr_limit = .limited(64 << 10),
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else lost(err);
    return rpmAnswer(result.term.success(), result.stdout);
}

/// What `rpm -qf` printed: a name for each package owning the file, or that none does.
fn rpmAnswer(success: bool, stdout: []const u8) error{OwnerUnknown}!?[]const u8 {
    if (success) return std.mem.sliceTo(stdout, '\n');
    if (std.mem.indexOf(u8, stdout, "is not owned by any package") != null) return null;
    return error.OwnerUnknown;
}

const testing = std.testing;

/// Files below a temporary root, and what `ownerFromSystem` says of one.
const TestRoot = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init(files: []const [2][]const u8) !TestRoot {
        const tmp = testing.tmpDir(.{});
        for (files) |file| {
            try tmp.dir.createDirPath(testing.io, std.fs.path.dirname(file[0]).?);
            try tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
        }
        return .{ .tmp = tmp, .arena = .init(testing.allocator) };
    }

    fn deinit(t: *TestRoot) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }

    fn expect(t: *TestRoot, path: []const u8, effort: Effort, command: ?[]const u8) !void {
        const a = t.arena.allocator();
        const owner = try ownerFromSystem(a, testing.io, t.tmp.dir, path, effort);
        if (command) |c| return testing.expectEqualStrings(c, owner.?.command);
        try testing.expectEqual(null, owner);
    }
};

test "ownerFromPath: managers with a directory for each package" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store = "/nix/store/3n58xw4373jp0ljirf06d8077j15pc4j-";
    for ([_][2][]const u8{
        .{ "/opt/homebrew/Cellar/brew-app/1.2.0/bin/brew-app", "brew upgrade brew-app" },
        .{ "/home/linuxbrew/.linuxbrew/Cellar/node@22/22.1/bin/node", "brew upgrade node@22" },
        .{ "/opt/homebrew/Caskroom/app/1.0/app", "brew upgrade --cask app" },
        .{ store ++ "my-app-1.2.0/bin/app", "nix profile upgrade my-app" },
        .{ store ++ "app/bin/app", "nix profile upgrade app" },
        .{ "/snap/app/12/bin/app", "snap refresh app" },
        .{ "/var/lib/snapd/snap/app/12/bin/app", "snap refresh app" },
        .{ "/c/Users/me/scoop/apps/app/current/app.exe", "scoop update app" },
    }) |case| {
        const owner = (try ownerFromPath(arena, case[0])).?;
        try testing.expectEqualStrings(case[1], owner.command);
    }
    for ([_][]const u8{
        "/home/me/.local/bin/app",
        "/usr/local/bin/app",
        "/home/me/snap/app/12/app",
        "/home/me/Cellar/app",
        "/home/me/scoop/apps/app",
        "/usr/bin/app",
    }) |path| try testing.expectEqual(null, try ownerFromPath(arena, path));
    // What would reach the terminal, and be pasted.
    try testing.expectError(error.OwnerUnknown, ownerFromPath(arena, "/x/Cellar/a\x1b[2J/1/a"));
    try testing.expectError(error.OwnerUnknown, ownerFromPath(arena, "/x/Cellar/a;reboot/1/a"));
}

test "the databases of dpkg, pacman, and apk; the quick look sees packages named like the file" {
    // Their names have a colon, which Windows has for something else.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var t: TestRoot = try .init(&.{
        .{ "var/lib/dpkg/info/app:amd64.list", "/.\n/usr\n/usr/bin\n/usr/bin/app\n" },
        .{ "var/lib/dpkg/info/tools.list", "/usr/bin/apple\n/bin/old\n/usr/bin/tool" },
        .{ "var/lib/dpkg/info/tools.md5sums", "0  /usr/bin/none\n" },
        .{ "var/lib/pacman/local/ALPM_DB_VERSION", "9\n" },
        .{ "var/lib/pacman/local/pac-app-1:1.0-2/files", "%FILES%\nusr/bin/\nusr/bin/pac-app\n" },
        .{ "lib/apk/db/installed", "C:Q1\nP:alp\nV:1-r0\nF:usr\nF:usr/bin\nR:alp\n\n" ++
            "P:other\nF:etc\nR:none\nF:bin\nR:busy\n\n" },
    });
    defer t.deinit();
    try t.expect("usr/bin/app", .quick, "apt install --only-upgrade app");
    try t.expect("usr/bin/tool", .quick, null);
    try t.expect("usr/bin/tool", .thorough, "apt install --only-upgrade tools");
    try t.expect("usr/bin/old", .thorough, "apt install --only-upgrade tools");
    try t.expect("usr/bin/appl", .thorough, null);
    try t.expect("usr/bin/pac-app", .quick, "pacman -Syu pac-app");
    try t.expect("usr/bin/alp", .quick, "apk add --upgrade alp");
    try t.expect("usr/bin/busy", .quick, "apk add --upgrade other");
    try t.expect("usr/bin/none", .thorough, null);
    // Never asked about places system packages leave alone.
    try t.expect("usr/local/bin/app", .thorough, null);
    try t.expect("home/me/.local/bin/app", .thorough, null);
}

test "a package made by packages says so, and may name its update command" {
    var t: TestRoot = try .init(&.{
        .{ "usr/share/app/package", "rpm app\n" },
        .{ "usr/share/fetched/package", "deb fetched\ncurl x && apt install ./x\n" },
        .{ "usr/share/bad/package", "deb bad\n\x1b[2J\n" },
        .{ "usr/share/unrelated/package", "{}" },
    });
    defer t.deinit();
    try t.expect("usr/bin/app", .quick, "dnf upgrade app");
    try t.expect("usr/bin/fetched", .quick, "curl x && apt install ./x");
    try t.expect("usr/bin/bad", .quick, "apt install --only-upgrade bad");
    try t.expect("usr/bin/unrelated", .quick, null);
    try t.expect("opt/app/bin/app", .quick, null);
}

test "an rpm database without rpm is not nobody" {
    var t: TestRoot = try .init(&.{.{ "usr/lib/sysimage/rpm/rpmdb.sqlite", "" }});
    defer t.deinit();
    try testing.expectError(error.OwnerUnknown, t.expect("usr/bin/app", .thorough, null));
    try t.expect("usr/bin/app", .quick, null);
}

test rpmAnswer {
    try testing.expectEqualStrings("app", (try rpmAnswer(true, "app\nother\n")).?);
    const nobody = "file /usr/bin/x is not owned by any package\n";
    try testing.expectEqual(null, try rpmAnswer(false, nobody));
    try testing.expectError(error.OwnerUnknown, rpmAnswer(false, "error: rpmdb open failed\n"));
}

test "find: a file in the home directory belongs to nobody, nor does a missing one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(null, try find(arena, testing.io, tmp.dir, "app", .thorough));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app", .data = "x" });
    try testing.expectEqual(null, try find(arena, testing.io, tmp.dir, "app", .thorough));
    // A link into a manager's directory is the manager's.
    try tmp.dir.createDirPath(testing.io, "Cellar/app/1.0");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Cellar/app/1.0/app", .data = "x" });
    if (builtin.os.tag == .windows) return;
    try tmp.dir.symLink(testing.io, "Cellar/app/1.0/app", "link", .{});
    const owner = (try find(arena, testing.io, tmp.dir, "link", .thorough)).?;
    try testing.expectEqual(.homebrew, owner.manager);
}
