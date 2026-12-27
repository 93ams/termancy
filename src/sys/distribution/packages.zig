//! `.deb` and `.rpm` packages from an executable already built, written here without dpkg or
//! rpm: the executable, man pages, completions, licenses, and systemd units, placed where
//! each family keeps them.
//!
//! | `File.Kind` | `.deb` | `.rpm` |
//! |---|---|---|
//! | `executable` | `/usr/bin/<package>` | the same |
//! | `man` | `/usr/share/man/man<n>/<name>.gz`, compressed here | the same |
//! | `bash` | `/usr/share/bash-completion/completions/<package>` | the same |
//! | `zsh` | `/usr/share/zsh/vendor-completions/_<package>` | `.../zsh/site-functions/_<package>` |
//! | `fish` | `/usr/share/fish/vendor_completions.d/<package>.fish` | the same |
//! | `license` | in `/usr/share/doc/<package>/copyright` | `/usr/share/licenses/<package>/<name>` |
//! | `unit` | `/usr/lib/systemd/system/<name>` | the same |
//!
//! Both also hold `/usr/share/<package>/package`, which tells a program that updates itself
//! that it is a package manager's (`package_owner`).
//!
//! The same input gives the same bytes: entries are sorted, owned by root, and dated
//! `Build.mtime`. Everything is compressed with gzip, which every dpkg and rpm reads and the
//! only one of their formats `std` writes. An `.rpm` is in format 4, which rpm 4.14 and later
//! read, rpm 6 included.
//!
//! A pre-release sorts below its release: `1.0.0-rc.1` is `1.0.0~rc.1` in both, and rpm, whose
//! versions have no `-`, gets `_` for any other.
//!
//! Units are installed but neither enabled nor started. An upgrade restarts those that run;
//! a removal stops and disables them.
//!
//! The packages are not signed inside (rpm 6 says `SIGNATURES NOT OK` of them, as of what
//! rpmbuild makes): sign the repository that serves them, or the file, as `termancy release
//! sign` does.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const flate = std.compress.flate;
const Sha256 = std.crypto.hash.sha2.Sha256;
const manifests = @import("manifests.zig");
const package_owner = @import("package_owner.zig");

/// Why a package cannot be made.
pub const Error = manifests.Error || Allocator.Error || error{
    /// A file's name holds a `/` or a byte outside `[A-Za-z0-9._@:+-]`; a man page's does not
    /// end in its section (`app.1`); or a unit's is not that of a unit.
    InvalidFileName,
    /// Two files land in the same place.
    DuplicateFile,
    /// No file is an executable.
    NoExecutable,
    /// A dependency is not `name` or `name >= 1.2`.
    InvalidDependency,
    /// `update_command` has a line break or another control character in it.
    InvalidCommand,
    /// The files are 2 GiB or more, which format 4 packages cannot hold.
    TooLarge,
};

/// One file to install.
pub const File = struct {
    kind: Kind,
    /// The base name, for a `man`, `license`, or `unit`; the others are named after the
    /// package.
    name: []const u8 = "",
    data: []const u8,

    /// What a file is, which decides where it goes.
    pub const Kind = enum { executable, man, bash, zsh, fish, license, unit };
};

/// What goes into one package, besides its description.
pub const Build = struct {
    arch: manifests.Arch,
    files: []const File,
    /// `name`, or `name` and a version after `<`, `<=`, `=`, `>=`, or `>`: `libc6 >= 2.36`.
    /// The names are the distribution's.
    depends: []const []const u8 = &.{},
    /// Every entry's time, in seconds since 1970. The default is 1980: Debian's archive
    /// takes nothing dated before 1976.
    mtime: u32 = 315532800,
    /// The command that updates the package, one line, for a program that leaves its own file to
    /// the package manager (`package_owner`). Give one when no repository serves the package:
    /// `curl -fLO https://x.test/app.deb && sudo apt install ./app.deb`. Empty for `apt install
    /// --only-upgrade <package>` and the like.
    update_command: []const u8 = "",
};

/// The CPU an ELF executable is for, or null for a file that is not one this module packages.
pub fn archOf(executable: []const u8) ?manifests.Arch {
    if (executable.len < 20 or !std.mem.startsWith(u8, executable, "\x7fELF\x02\x01")) return null;
    return switch (std.mem.readInt(u16, executable[18..20], .little)) {
        @backingInt(std.elf.EM.X86_64) => .x86_64,
        @backingInt(std.elf.EM.AARCH64) => .aarch64,
        else => null,
    };
}

/// A Debian package, which the caller frees. `package.maintainer` is required.
pub fn deb(gpa: Allocator, package: manifests.Package, build: Build) Error![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = try layout(arena, package, build, .deb);

    var data: Writer.Allocating = .init(arena);
    var sums: Writer.Allocating = .init(arena);
    var kib: u64 = 0;
    var last: []const u8 = "";
    for (entries) |entry| {
        // The directories on the way that the entry before did not already need.
        var end: usize = 0;
        while (std.mem.indexOfScalarPos(u8, entry.path, end, '/')) |slash| : (end = slash + 1) {
            const dir = entry.path[0 .. slash + 1];
            if (std.mem.startsWith(u8, last, dir)) continue;
            kib += 1;
            try tarEntry(&data.writer, dir, null, 0o755, build.mtime);
        }
        last = entry.path;
        // What dpkg-gencontrol counts: each file rounded up to a KiB.
        kib += std.math.divCeil(u64, entry.data.len, 1024) catch unreachable;
        try tarEntry(&data.writer, entry.path, entry.data, entry.mode(), build.mtime);
        var md5: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(entry.data, &md5, .{});
        try print(&sums.writer, "{x}  {s}\n", .{ &md5, entry.path });
    }
    try tarEnd(&data.writer);

    var fields: Writer.Allocating = .init(arena);
    try print(&fields.writer, "Installed-Size: {d}\n", .{kib});
    for (build.depends, 0..) |text, i| {
        const dependency = try Dependency.parse(text);
        manifests.validateName(dependency.name) catch return error.InvalidDependency;
        const before = if (i == 0) "Depends: " else ", ";
        try print(&fields.writer, "{s}{s}", .{ before, dependency.name });
        if (dependency.version.len > 0) try print(&fields.writer, " ({s} {s})", .{
            dependency.op.debian(), dependency.version,
        });
    }
    if (build.depends.len > 0) try print(&fields.writer, "\n", .{});
    var control: Writer.Allocating = .init(arena);
    manifests.writeControl(&control.writer, package, build.arch, fields.written()) catch |err|
        switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };

    var info: Writer.Allocating = .init(arena);
    try tarEntry(&info.writer, "", null, 0o755, build.mtime);
    try tarEntry(&info.writer, "control", control.written(), 0o644, build.mtime);
    try tarEntry(&info.writer, "md5sums", sums.written(), 0o644, build.mtime);
    if (try unitNames(arena, build)) |units| {
        inline for (.{ "postinst", "postrm", "prerm" }, .{
            deb_postinst, unit_reload, deb_prerm,
        }) |name, script| {
            const text = try std.mem.concat(arena, u8, &.{
                "#!/bin/sh\nset -e\nunits='", units, "'\n", script,
            });
            try tarEntry(&info.writer, name, text, 0o755, build.mtime);
        }
    }
    try tarEnd(&info.writer);

    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try print(&out.writer, "!<arch>\n", .{});
    try arMember(&out.writer, "debian-binary", "2.0\n", build.mtime);
    try arMember(&out.writer, "control.tar.gz", try gzip(arena, info.written()), build.mtime);
    try arMember(&out.writer, "data.tar.gz", try gzip(arena, data.written()), build.mtime);
    return out.toOwnedSlice();
}

/// An RPM package, which the caller frees.
pub fn rpm(gpa: Allocator, package: manifests.Package, build: Build) Error![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = try layout(arena, package, build, .rpm);

    var cpio: Writer.Allocating = .init(arena);
    for (entries, 1..) |entry, inode| try cpioEntry(&cpio.writer, entry, inode, build.mtime);
    try cpioEntry(&cpio.writer, null, 0, 0);
    const payload = try gzip(arena, cpio.written());
    const header = try rpmHeader(arena, package, build, entries, payload, cpio.written());

    var signature: Header = .{ .arena = arena };
    var sha1: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(header, &sha1, .{});
    try signature.strings(.sha1_header, .string, &.{&std.fmt.bytesToHex(sha1, .lower)});
    try signature.strings(.sha256_header, .string, &.{try sha256Hex(arena, header)});
    try signature.ints(.signature_size, u32, &.{@intCast(header.len + payload.len)});
    var md5: std.crypto.hash.Md5 = .init(.{});
    md5.update(header);
    md5.update(payload);
    try signature.binary(.signature_md5, &md5.finalResult());
    try signature.ints(.signature_payload_size, u32, &.{@intCast(cpio.written().len)});
    const signatures = try signature.finish(.header_signatures);

    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    // The lead: magic, format 3.0, binary, the CPU, a name, Linux, signature type 5. Only
    // file(1) reads it; rpm reads the header.
    var name: [66]u8 = @splat(0);
    const full = try std.fmt.allocPrint(arena, "{s}-{s}-{d}", .{
        package.name, try rpmVersion(arena, package.version), package.release,
    });
    const shown = @min(full.len, name.len - 1);
    @memcpy(name[0..shown], full[0..shown]);
    const cpu: u16 = switch (build.arch) {
        .x86_64 => 1,
        .aarch64 => 19,
    };
    try print(w, "\xed\xab\xee\xdb\x03\x00\x00\x00\x00{c}{s}\x00\x01\x00\x05{s}", .{
        @as(u8, @intCast(cpu)), &name, &@as([16]u8, @splat(0)),
    });
    // Only the signature is padded.
    try print(w, "{s}{s}{s}{s}", .{
        signatures, zeros[0 .. (8 - signatures.len % 8) % 8], header, payload,
    });
    return out.toOwnedSlice();
}

// Where things go.

const Format = enum { deb, rpm };

const Entry = struct {
    /// Relative to `/`. A directory's ends in `/`.
    path: []const u8,
    data: []const u8,
    /// Null for `package_owner`'s file.
    kind: ?File.Kind,

    fn isDir(entry: Entry) bool {
        return std.mem.endsWith(u8, entry.path, "/");
    }

    /// The path without a directory's trailing `/`.
    fn bare(entry: Entry) []const u8 {
        return entry.path[0 .. entry.path.len - @intFromBool(entry.isDir())];
    }

    fn mode(entry: Entry) u16 {
        return if (entry.kind == .executable or entry.isDir()) 0o755 else 0o644;
    }

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

/// Every file with its place, sorted; for rpm also the directory only this package has.
fn layout(
    arena: Allocator,
    package: manifests.Package,
    build: Build,
    format: Format,
) Error![]const Entry {
    try manifests.validate(package);
    var entries: std.ArrayList(Entry) = .empty;
    var executables: usize = 0;
    var total: u64 = 0;
    // The licenses' text, for a .deb.
    var licenses: std.ArrayList(u8) = .empty;
    const name = package.name;
    for (build.files) |file| {
        total += file.data.len;
        const path = switch (file.kind) {
            .executable => try concat(arena, &.{ "usr/bin/", name }),
            .man => try concat(arena, &.{
                "usr/share/man/man", &.{try manSection(file.name)}, "/", file.name, ".gz",
            }),
            .bash => try concat(arena, &.{ "usr/share/bash-completion/completions/", name }),
            .zsh => try concat(arena, &.{ switch (format) {
                .deb => "usr/share/zsh/vendor-completions/_",
                .rpm => "usr/share/zsh/site-functions/_",
            }, name }),
            .fish => try concat(arena, &.{ "usr/share/fish/vendor_completions.d/", name, ".fish" }),
            .license => path: {
                try checkFileName(file.name);
                if (format == .deb) {
                    try licenses.print(arena, "\n---- {s} ----\n\n{s}", .{ file.name, file.data });
                    continue;
                }
                break :path try concat(arena, &.{ "usr/share/licenses/", name, "/", file.name });
            },
            .unit => path: {
                try checkUnitName(file.name);
                break :path try concat(arena, &.{ "usr/lib/systemd/system/", file.name });
            },
        };
        if (file.kind == .executable) executables += 1;
        const data = if (file.kind == .man) try gzip(arena, file.data) else file.data;
        try entries.append(arena, .{ .path = path, .data = data, .kind = file.kind });
    }
    if (executables == 0) return error.NoExecutable;
    for (build.update_command) |byte| if (std.ascii.isControl(byte)) return error.InvalidCommand;
    const marker = try package_owner.markerPath(arena, name);
    try entries.append(arena, .{
        .path = marker,
        .data = try std.fmt.allocPrint(arena, "{t} {s}\n{s}{s}", .{
            format, name, build.update_command, if (build.update_command.len > 0) "\n" else "",
        }),
        .kind = null,
    });
    if (total >= 1 << 31) return error.TooLarge;
    switch (format) {
        // Debian policy 12.5: every package has this file, with the license in full. It is
        // also the one that images without documentation (debian:*-slim) keep.
        .deb => try entries.append(arena, .{
            .path = try concat(arena, &.{ "usr/share/doc/", name, "/copyright" }),
            .data = try std.fmt.allocPrint(arena,
                \\{s}, from {s}
                \\
                \\License: {s}
                \\{s}
            , .{ name, package.homepage, package.license, licenses.items }),
            .kind = .license,
        }),
        .rpm => {
            // Only this package has this directory, and that of its licenses.
            try entries.append(arena, .{
                .path = marker[0 .. marker.len - "package".len],
                .data = "",
                .kind = null,
            });
            for (build.files) |file| if (file.kind == .license) {
                try entries.append(arena, .{
                    .path = try concat(arena, &.{ "usr/share/licenses/", name, "/" }),
                    .data = "",
                    .kind = .license,
                });
                break;
            };
        },
    }
    std.mem.sort(Entry, entries.items, {}, Entry.lessThan);
    for (entries.items[1..], entries.items[0 .. entries.items.len - 1]) |a, b| {
        if (std.mem.eql(u8, a.path, b.path)) return error.DuplicateFile;
    }
    return entries.items;
}

fn concat(arena: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return std.mem.concat(arena, u8, parts);
}

/// `app-serve.1` -> `1`.
fn manSection(name: []const u8) Error!u8 {
    try checkFileName(name);
    if (name.len < 3 or name[name.len - 2] != '.') return error.InvalidFileName;
    const section = name[name.len - 1];
    return if (section >= '1' and section <= '9') section else error.InvalidFileName;
}

/// A unit's name also goes into the package's scripts, inside single quotes.
fn checkUnitName(name: []const u8) Error!void {
    try checkFileName(name);
    const extension = std.fs.path.extension(name);
    for ([_][]const u8{ ".service", ".socket", ".timer", ".path", ".target" }) |known| {
        if (std.mem.eql(u8, extension, known)) return;
    }
    return error.InvalidFileName;
}

fn checkFileName(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 128 or name[0] == '.' or name[0] == '-') {
        return error.InvalidFileName;
    }
    for (name) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '@', ':', '+', '-' => {},
        else => return error.InvalidFileName,
    };
}

/// The units' names, a space between; null without any.
fn unitNames(arena: Allocator, build: Build) Allocator.Error!?[]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (build.files) |file| if (file.kind == .unit) {
        if (names.items.len > 0) try names.append(arena, ' ');
        try names.appendSlice(arena, file.name);
    };
    return if (names.items.len > 0) names.items else null;
}

// What the packages run, with $units set. All of it is best effort: a machine or container
// without a running systemd still installs and removes the package.

const unit_reload =
    \\if command -v systemctl >/dev/null 2>&1; then
    \\  systemctl daemon-reload >/dev/null 2>&1 || true
    \\fi
    \\
;
const unit_restart =
    \\  systemctl try-restart $units >/dev/null 2>&1 || true
    \\fi
    \\
;
const unit_stop =
    \\  systemctl disable --now $units >/dev/null 2>&1 || true
    \\fi
    \\
;
// dpkg passes the version upgraded from as $2, and `remove` as $1.
const deb_postinst = unit_reload ++
    "if [ \"$1\" = configure ] && [ -n \"$2\" ] && command -v systemctl >/dev/null 2>&1; then\n" ++
    unit_restart;
const deb_prerm =
    "if [ \"$1\" = remove ] && command -v systemctl >/dev/null 2>&1; then\n" ++ unit_stop;
// rpm passes how many versions of the package there will be.
const rpm_preun =
    "if [ \"$1\" -eq 0 ] && command -v systemctl >/dev/null 2>&1; then\n" ++ unit_stop;
const rpm_postun = unit_reload ++
    "if [ \"$1\" -ge 1 ] && command -v systemctl >/dev/null 2>&1; then\n" ++ unit_restart;

const Dependency = struct {
    name: []const u8,
    op: Op = .eq,
    /// Empty for any version.
    version: []const u8 = "",

    const Op = enum {
        lt,
        le,
        eq,
        ge,
        gt,

        fn debian(op: Op) []const u8 {
            return switch (op) {
                .lt => "<<",
                .le => "<=",
                .eq => "=",
                .ge => ">=",
                .gt => ">>",
            };
        }

        fn sense(op: Op) u32 {
            return switch (op) {
                .lt => sense_less,
                .le => sense_less | sense_equal,
                .eq => sense_equal,
                .ge => sense_greater | sense_equal,
                .gt => sense_greater,
            };
        }
    };

    fn parse(text: []const u8) Error!Dependency {
        var words = std.mem.tokenizeScalar(u8, text, ' ');
        const name = words.next() orelse return error.InvalidDependency;
        for (name) |byte| switch (byte) {
            '!'...'+', '-'...';', '?'...'~' => {}, // Printable, but for `,`, `<`, `=`, `>`.
            else => return error.InvalidDependency,
        };
        const op = words.next() orelse return .{ .name = name };
        const version = words.next() orelse return error.InvalidDependency;
        if (words.next() != null) return error.InvalidDependency;
        for (version) |byte| switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '+', '-', '~', '^', ':', '_' => {},
            else => return error.InvalidDependency,
        };
        const spellings = [_][]const u8{ "<", "<=", "=", ">=", ">" };
        for (spellings, std.enums.values(Op)) |spelling, value| {
            if (std.mem.eql(u8, op, spelling)) {
                return .{ .name = name, .op = value, .version = version };
            }
        }
        return error.InvalidDependency;
    }
};

// Archives. Every writer here is an `Allocating`, so a failed write is a failed allocation.

const zeros: [1024]u8 = @splat(0);

fn print(w: *Writer, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    w.print(fmt, args) catch return error.OutOfMemory;
}

fn gzip(arena: Allocator, data: []const u8) Allocator.Error![]const u8 {
    // The least room `Compress.init` takes.
    var out: Writer.Allocating = try .initCapacity(arena, 64);
    const window = try arena.alloc(u8, flate.max_window_len);
    const compress = try arena.create(flate.Compress);
    compress.* = flate.Compress.init(&out.writer, window, .gzip, .best) catch
        return error.OutOfMemory;
    compress.writer.writeAll(data) catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;
    // RFC 1952's "maximum compression", which std leaves unsaid and lintian looks for.
    out.written()[8] = 2;
    return out.written();
}

/// One tar entry under `./`; `data` null for a directory. Not `std.tar.Writer`, which leaves
/// the owner blank.
fn tarEntry(
    w: *Writer,
    path: []const u8,
    data: ?[]const u8,
    mode: u16,
    mtime: u32,
) Error!void {
    var header: std.tar.Writer.Header = .init(if (data == null) .directory else .regular);
    // Longer than ustar's two fields hold: only a very long package name does that.
    header.setPath(".", path) catch return error.InvalidFileName;
    header.setSize(if (data) |bytes| bytes.len else 0) catch return error.TooLarge;
    header.setMode(mode) catch unreachable; // Seven octal digits hold any u16.
    header.setMtime(mtime) catch unreachable; // Eleven hold any u32.
    @memcpy(&header.uid, "0000000");
    @memcpy(&header.gid, "0000000");
    header.uname[0..4].* = "root".*;
    header.gname[0..4].* = "root".*;
    header.write(w) catch return error.OutOfMemory;
    const bytes = data orelse return;
    try print(w, "{s}{s}", .{ bytes, zeros[0 .. (512 - bytes.len % 512) % 512] });
}

fn tarEnd(w: *Writer) Allocator.Error!void {
    try print(w, "{s}", .{&zeros});
}

fn arMember(w: *Writer, name: []const u8, data: []const u8, mtime: u32) Allocator.Error!void {
    try print(w, "{s:<16}{d:<12}{d:<6}{d:<6}{s:<8}{d:<10}`\n{s}{s}", .{
        name, mtime, 0, 0, "100644", data.len, data, if (data.len % 2 == 1) "\n" else "",
    });
}

/// One `newc` cpio entry; null for the trailer.
fn cpioEntry(w: *Writer, entry: ?Entry, inode: usize, mtime: u32) Allocator.Error!void {
    const path = if (entry) |e| e.bare() else "TRAILER!!!";
    const prefix = if (entry == null) "" else "./";
    const data = if (entry) |e| e.data else "";
    const name_len = prefix.len + path.len + 1;
    // The magic, then the inode, mode, uid, gid, links, mtime, size, four device numbers, the
    // name's length, and a checksum this form leaves 0.
    try print(w, "070701", .{});
    for ([_]usize{
        inode,    if (entry) |e| rpmMode(e) else 0, 0, 0, 1, mtime,
        data.len, 0,                                0, 0, 0, name_len,
        0,
    }) |number| try print(w, "{x:0>8}", .{number});
    // The 110 bytes above, the name, and the data each end on a multiple of 4.
    try print(w, "{s}{s}\x00{s}{s}{s}", .{
        prefix, path,                               zeros[0 .. (4 - (110 + name_len) % 4) % 4],
        data,   zeros[0 .. (4 - data.len % 4) % 4],
    });
}

// RPM's header: https://rpm.org/docs/latest/manual/format_header.html, and the tags from
// `rpmbuild -bb` and rpm's rpmtag.h.

const Tag = enum(u32) {
    header_signatures = 62,
    header_immutable = 63,
    i18n_table = 100,
    sha1_header = 269,
    sha256_header = 273,
    name = 1000,
    version = 1001,
    release = 1002,
    summary = 1004,
    description = 1005,
    build_time = 1006,
    build_host = 1007,
    size = 1009,
    license = 1014,
    packager = 1015,
    group = 1016,
    url = 1020,
    os = 1021,
    arch = 1022,
    post_install = 1024,
    pre_uninstall = 1025,
    post_uninstall = 1026,
    file_sizes = 1028,
    file_modes = 1030,
    file_rdevs = 1033,
    file_mtimes = 1034,
    file_digests = 1035,
    file_links = 1036,
    file_flags = 1037,
    file_users = 1039,
    file_groups = 1040,
    source_rpm = 1044,
    file_verify_flags = 1045,
    provide_names = 1047,
    require_flags = 1048,
    require_names = 1049,
    require_versions = 1050,
    post_install_program = 1086,
    pre_uninstall_program = 1087,
    post_uninstall_program = 1088,
    file_devices = 1095,
    file_inodes = 1096,
    file_languages = 1097,
    provide_flags = 1112,
    provide_versions = 1113,
    dir_indexes = 1116,
    base_names = 1117,
    dir_names = 1118,
    payload_format = 1124,
    payload_compressor = 1125,
    payload_flags = 1126,
    platform = 1132,
    file_digest_algorithm = 5011,
    encoding = 5062,
    payload_sha256 = 5092,
    payload_sha256_algorithm = 5093,
    payload_sha256_uncompressed = 5097,
    _,

    // The signature header reuses the numbers from 1000 up.
    const signature_size: Tag = @fromBackingInt(1000);
    const signature_md5: Tag = @fromBackingInt(1004);
    const signature_payload_size: Tag = @fromBackingInt(1007);
};

const sense_less: u32 = 1 << 1;
const sense_greater: u32 = 1 << 2;
const sense_equal: u32 = 1 << 3;
const sense_interpreter: u32 = 1 << 8;
const sense_post_install: u32 = 1 << 10;
const sense_pre_uninstall: u32 = 1 << 11;
const sense_post_uninstall: u32 = 1 << 12;
const sense_rpmlib: u32 = 1 << 24;

/// A header being written; tags are added in rising order.
const Header = struct {
    arena: Allocator,
    index: std.ArrayList(Item) = .empty,
    data: std.ArrayList(u8) = .empty,

    const Item = struct { tag: Tag, type: Type, offset: i32, count: u32 };
    const Type = enum(u32) { int16 = 3, int32 = 4, string = 6, bin = 7, strings = 8, i18n = 9 };

    fn add(header: *Header, tag: Tag, kind: Type, count: usize) Allocator.Error!void {
        if (header.index.getLastOrNull()) |item| {
            assert(@backingInt(item.tag) < @backingInt(tag));
        }
        try header.index.append(header.arena, .{
            .tag = tag,
            .type = kind,
            .offset = @intCast(header.data.items.len),
            .count = @intCast(count),
        });
    }

    fn ints(
        header: *Header,
        tag: Tag,
        comptime Int: type,
        values: []const Int,
    ) Allocator.Error!void {
        const kind: Type = switch (Int) {
            u16 => .int16,
            u32 => .int32,
            else => comptime unreachable,
        };
        while (header.data.items.len % @sizeOf(Int) != 0) try header.data.append(header.arena, 0);
        try header.add(tag, kind, values.len);
        for (values) |value| {
            var bytes: [@sizeOf(Int)]u8 = undefined;
            std.mem.writeInt(Int, &bytes, value, .big);
            try header.data.appendSlice(header.arena, &bytes);
        }
    }

    fn strings(
        header: *Header,
        tag: Tag,
        kind: Type,
        values: []const []const u8,
    ) Allocator.Error!void {
        try header.add(tag, kind, values.len);
        for (values) |value| {
            try header.data.appendSlice(header.arena, value);
            try header.data.append(header.arena, 0);
        }
    }

    fn string(header: *Header, tag: Tag, value: []const u8) Allocator.Error!void {
        return header.strings(tag, .string, &.{value});
    }

    fn binary(header: *Header, tag: Tag, bytes: []const u8) Allocator.Error!void {
        try header.add(tag, .bin, bytes.len);
        try header.data.appendSlice(header.arena, bytes);
    }

    /// The bytes: an intro, the index, and the data, `region` spanning all of it.
    fn finish(header: *Header, region: Tag) Allocator.Error![]const u8 {
        const count: u32 = @intCast(header.index.items.len + 1);
        const trailer: i32 = @intCast(header.data.items.len);
        var out: Writer.Allocating = .init(header.arena);
        const w = &out.writer;
        try print(w, "\x8e\xad\xe8\x01\x00\x00\x00\x00", .{});
        w.writeInt(u32, count, .big) catch return error.OutOfMemory;
        w.writeInt(u32, @intCast(trailer + 16), .big) catch return error.OutOfMemory;
        try writeItem(w, .{ .tag = region, .type = .bin, .offset = trailer, .count = 16 });
        for (header.index.items) |item| try writeItem(w, item);
        try print(w, "{s}", .{header.data.items});
        const back = -@as(i32, @intCast(count * 16));
        try writeItem(w, .{ .tag = region, .type = .bin, .offset = back, .count = 16 });
        return out.written();
    }

    fn writeItem(w: *Writer, item: Item) Allocator.Error!void {
        w.writeInt(u32, @backingInt(item.tag), .big) catch return error.OutOfMemory;
        w.writeInt(u32, @backingInt(item.type), .big) catch return error.OutOfMemory;
        w.writeInt(i32, item.offset, .big) catch return error.OutOfMemory;
        w.writeInt(u32, item.count, .big) catch return error.OutOfMemory;
    }
};

fn rpmMode(entry: Entry) u16 {
    return @as(u16, if (entry.isDir()) 0o040000 else 0o100000) | entry.mode();
}

/// `1.0.0-rc.1-x` -> `1.0.0~rc.1_x`.
fn rpmVersion(arena: Allocator, version: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, version);
    const pre_end = std.mem.indexOfScalar(u8, out, '+') orelse out.len;
    if (std.mem.indexOfScalar(u8, out[0..pre_end], '-')) |dash| out[dash] = '~';
    std.mem.replaceScalar(u8, out, '-', '_');
    return out;
}

fn sha256Hex(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

const Requirement = struct { name: []const u8, flags: u32 = 0, version: []const u8 = "" };

fn requirements(
    arena: Allocator,
    build: Build,
    version: []const u8,
    scripts: bool,
) Error![]const Requirement {
    var list: std.ArrayList(Requirement) = .empty;
    const phases = [_]u32{ sense_post_install, sense_pre_uninstall, sense_post_uninstall };
    if (scripts) for (phases) |when| {
        try list.append(arena, .{ .name = "/bin/sh", .flags = sense_interpreter | when });
    };
    for (build.depends) |text| {
        const dependency = try Dependency.parse(text);
        try list.append(arena, .{
            .name = dependency.name,
            .flags = if (dependency.version.len > 0) dependency.op.sense() else 0,
            .version = dependency.version,
        });
    }
    // The features of rpm this package uses, which an rpm without them refuses.
    for ([_][2][]const u8{
        .{ "rpmlib(CompressedFileNames)", "3.0.4-1" },
        .{ "rpmlib(FileDigests)", "4.6.0-1" },
        .{ "rpmlib(PayloadFilesHavePrefix)", "4.0-1" },
        .{ "rpmlib(TildeInVersions)", "4.10.0-1" },
    }, 0..) |feature, i| {
        if (i == 3 and std.mem.indexOfScalar(u8, version, '~') == null) break;
        try list.append(arena, .{
            .name = feature[0],
            .flags = sense_rpmlib | sense_less | sense_equal,
            .version = feature[1],
        });
    }
    return list.items;
}

fn rpmHeader(
    arena: Allocator,
    package: manifests.Package,
    build: Build,
    entries: []const Entry,
    payload: []const u8,
    cpio: []const u8,
) Error![]const u8 {
    const version = try rpmVersion(arena, package.version);
    const release = try std.fmt.allocPrint(arena, "{d}", .{package.release});
    const evr = try std.fmt.allocPrint(arena, "{s}-{s}", .{ version, release });
    const units = try unitNames(arena, build);
    const required = try requirements(arena, build, version, units != null);
    const arch = @tagName(build.arch);
    const isa = switch (build.arch) {
        .x86_64 => "x86-64",
        .aarch64 => "aarch-64",
    };
    var size: u32 = 0;
    for (entries) |entry| size += @intCast(entry.data.len);

    var h: Header = .{ .arena = arena };
    try h.strings(.i18n_table, .strings, &.{"C"});
    try h.string(.name, package.name);
    try h.string(.version, version);
    try h.string(.release, release);
    try h.strings(.summary, .i18n, &.{package.description});
    try h.strings(.description, .i18n, &.{package.description});
    try h.ints(.build_time, u32, &.{build.mtime});
    try h.string(.build_host, "localhost"); // The real one would differ from build to build.
    try h.ints(.size, u32, &.{size});
    try h.string(.license, package.license);
    if (package.maintainer.len > 0) {
        try manifests.singleLine(package.maintainer);
        try h.string(.packager, package.maintainer);
    }
    try h.strings(.group, .i18n, &.{"Unspecified"});
    try manifests.singleLine(package.homepage);
    try h.string(.url, package.homepage);
    try h.string(.os, "linux");
    try h.string(.arch, arch);
    if (units) |names| {
        const set = try concat(arena, &.{ "units='", names, "'\n" });
        try h.string(.post_install, try concat(arena, &.{ set, unit_reload }));
        try h.string(.pre_uninstall, try concat(arena, &.{ set, rpm_preun }));
        try h.string(.post_uninstall, try concat(arena, &.{ set, rpm_postun }));
    }
    try rpmFiles(&h, entries, build.mtime);
    // Without a source package's name, rpm takes this for a source package itself.
    try h.string(.source_rpm, try concat(arena, &.{ package.name, "-", evr, ".src.rpm" }));
    try h.ints(.file_verify_flags, u32, try repeat(arena, u32, entries.len, 0xffff_ffff));
    try h.strings(.provide_names, .strings, &.{
        package.name, try std.fmt.allocPrint(arena, "{s}({s})", .{ package.name, isa }),
    });
    try h.ints(.require_flags, u32, try column(arena, required, "flags"));
    try h.strings(.require_names, .strings, try column(arena, required, "name"));
    try h.strings(.require_versions, .strings, try column(arena, required, "version"));
    if (units != null) {
        try h.string(.post_install_program, "/bin/sh");
        try h.string(.pre_uninstall_program, "/bin/sh");
        try h.string(.post_uninstall_program, "/bin/sh");
    }
    const inodes = try arena.alloc(u32, entries.len);
    for (inodes, 1..) |*inode, number| inode.* = @intCast(number);
    try h.ints(.file_devices, u32, try repeat(arena, u32, entries.len, 1));
    try h.ints(.file_inodes, u32, inodes);
    try h.strings(.file_languages, .strings, try repeat(arena, []const u8, entries.len, ""));
    try h.ints(.provide_flags, u32, &.{ sense_equal, sense_equal });
    try h.strings(.provide_versions, .strings, &.{ evr, evr });
    try rpmPaths(&h, entries);
    try h.string(.payload_format, "cpio");
    try h.string(.payload_compressor, "gzip");
    try h.string(.payload_flags, "9");
    try h.string(.platform, try concat(arena, &.{ arch, "-linux" }));
    try h.ints(.file_digest_algorithm, u32, &.{8}); // SHA-256
    try h.string(.encoding, "utf-8");
    try h.strings(.payload_sha256, .strings, &.{try sha256Hex(arena, payload)});
    try h.ints(.payload_sha256_algorithm, u32, &.{8});
    try h.strings(.payload_sha256_uncompressed, .strings, &.{try sha256Hex(arena, cpio)});
    return h.finish(.header_immutable);
}

/// The columns of the file table from the sizes to the groups.
fn rpmFiles(h: *Header, entries: []const Entry, mtime: u32) Allocator.Error!void {
    const arena = h.arena;
    const sizes = try arena.alloc(u32, entries.len);
    const modes = try arena.alloc(u16, entries.len);
    const digests = try arena.alloc([]const u8, entries.len);
    const flags = try arena.alloc(u32, entries.len);
    for (entries, sizes, modes, digests, flags) |entry, *size, *mode, *digest, *flag| {
        size.* = @intCast(entry.data.len);
        mode.* = rpmMode(entry);
        digest.* = if (entry.isDir()) "" else try sha256Hex(arena, entry.data);
        flag.* = if (entry.isDir()) 0 else switch (entry.kind orelse .executable) {
            .man => 1 << 1, // documentation
            .license => 1 << 7,
            else => 0,
        };
    }
    const root = try repeat(arena, []const u8, entries.len, "root");
    try h.ints(.file_sizes, u32, sizes);
    try h.ints(.file_modes, u16, modes);
    try h.ints(.file_rdevs, u16, try repeat(arena, u16, entries.len, 0));
    try h.ints(.file_mtimes, u32, try repeat(arena, u32, entries.len, mtime));
    try h.strings(.file_digests, .strings, digests);
    try h.strings(.file_links, .strings, try repeat(arena, []const u8, entries.len, ""));
    try h.ints(.file_flags, u32, flags);
    try h.strings(.file_users, .strings, root);
    try h.strings(.file_groups, .strings, root);
}

/// The paths, as rpm keeps them: base names, and the directory of each by its number.
fn rpmPaths(h: *Header, entries: []const Entry) Allocator.Error!void {
    const arena = h.arena;
    const indexes = try arena.alloc(u32, entries.len);
    const names = try arena.alloc([]const u8, entries.len);
    var dirs: std.ArrayList([]const u8) = .empty;
    for (entries, indexes, names) |entry, *index, *name| {
        const path = entry.bare();
        const slash = std.mem.lastIndexOfScalar(u8, path, '/').?; // All are under usr/.
        name.* = path[slash + 1 ..];
        index.* = for (dirs.items, 0..) |dir, i| {
            if (std.mem.eql(u8, dir[1..], path[0 .. slash + 1])) break @intCast(i);
        } else new: {
            try dirs.append(arena, try concat(arena, &.{ "/", path[0 .. slash + 1] }));
            break :new @intCast(dirs.items.len - 1);
        };
    }
    try h.ints(.dir_indexes, u32, indexes);
    try h.strings(.base_names, .strings, names);
    try h.strings(.dir_names, .strings, dirs.items);
}

fn repeat(arena: Allocator, comptime T: type, count: usize, value: T) Allocator.Error![]const T {
    const out = try arena.alloc(T, count);
    @memset(out, value);
    return out;
}

/// One field of every requirement.
fn column(
    arena: Allocator,
    items: []const Requirement,
    comptime name: []const u8,
) Allocator.Error![]const @FieldType(Requirement, name) {
    const out = try arena.alloc(@FieldType(Requirement, name), items.len);
    for (items, out) |item, *value| value.* = @field(item, name);
    return out;
}

const testing = std.testing;

const example: manifests.Package = .{
    .name = "app",
    .version = "1.0.0-rc.1",
    .description = "An app",
    .homepage = "https://x.test",
    .license = "MIT",
    .maintainer = "Ann Example <ann@example.com>",
};
const example_build: Build = .{
    .arch = .x86_64,
    .depends = &.{ "libc6 >= 2.36", "git" },
    .update_command = "fetch it",
    .files = &.{
        .{ .kind = .unit, .name = "app.service", .data = "[Service]\nExecStart=/usr/bin/app\n" },
        .{ .kind = .executable, .data = "\x7fELF" },
        .{ .kind = .man, .name = "app.1", .data = ".TH APP 1\n" },
        .{ .kind = .zsh, .data = "#compdef app\n" },
        .{ .kind = .license, .name = "LICENSE", .data = "MIT\n" },
    },
};

/// The gzip stream that starts at `bytes`, unpacked.
fn gunzip(arena: Allocator, bytes: []const u8) ![]const u8 {
    var input: std.Io.Reader = .fixed(bytes);
    const window = try arena.alloc(u8, flate.max_window_len);
    var stream: flate.Decompress = .init(&input, .gzip, window);
    return stream.reader.allocRemaining(arena, .unlimited);
}

// The packages were read, installed, and removed by dpkg and rpm themselves when this was
// written (docs/development.md says how to again); these tests hold the layout still.

test "deb: the members, the control file, and where the files go" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try deb(arena, example, example_build);
    try testing.expect(std.mem.startsWith(u8, bytes, "!<arch>\ndebian-binary   315532800   0"));
    const control_at = std.mem.indexOf(u8, bytes, "\x1f\x8b").?;
    const control = try gunzip(arena, bytes[control_at..]);
    try testing.expect(std.mem.indexOf(u8, control, "Version: 1.0.0~rc.1-1\n") != null);
    try testing.expect(std.mem.indexOf(u8, control, "Depends: libc6 (>= 2.36), git\n") != null);
    try testing.expect(std.mem.indexOf(u8, control, "units='app.service'\n") != null);

    const data_at = std.mem.indexOf(u8, bytes, "data.tar.gz").?;
    var tar: std.Io.Reader = .fixed(try gunzip(arena, bytes[data_at + 60 ..]));
    var name_buffer: [256]u8 = undefined;
    var link_buffer: [256]u8 = undefined;
    var it: std.tar.Iterator = .init(&tar, .{
        .file_name_buffer = &name_buffer,
        .link_name_buffer = &link_buffer,
    });
    var listing: Writer.Allocating = .init(arena);
    while (try it.next()) |file| {
        try listing.writer.print("{o} {s}\n", .{ file.mode & 0o7777, file.name });
    }
    try testing.expectEqualStrings(
        \\755 ./usr/
        \\755 ./usr/bin/
        \\755 ./usr/bin/app
        \\755 ./usr/lib/
        \\755 ./usr/lib/systemd/
        \\755 ./usr/lib/systemd/system/
        \\644 ./usr/lib/systemd/system/app.service
        \\755 ./usr/share/
        \\755 ./usr/share/app/
        \\644 ./usr/share/app/package
        \\755 ./usr/share/doc/
        \\755 ./usr/share/doc/app/
        \\644 ./usr/share/doc/app/copyright
        \\755 ./usr/share/man/
        \\755 ./usr/share/man/man1/
        \\644 ./usr/share/man/man1/app.1.gz
        \\755 ./usr/share/zsh/
        \\755 ./usr/share/zsh/vendor-completions/
        \\644 ./usr/share/zsh/vendor-completions/_app
        \\
    , listing.written());
}

test "rpm: the lead, padding, digests, and payload" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try rpm(arena, example, example_build);
    try testing.expectEqualStrings("app-1.0.0~rc.1-1", std.mem.sliceTo(bytes[10..76], 0));
    const magic = "\x8e\xad\xe8\x01";
    try testing.expectEqualStrings(magic, bytes[96..100]);
    const at = std.mem.indexOfPos(u8, bytes, 100, magic).?;
    try testing.expectEqual(0, at % 8);
    const payload_at = std.mem.indexOf(u8, bytes, "\x1f\x8b").?;
    const header = bytes[at..payload_at];
    const signature = bytes[96..at];
    const payload = bytes[payload_at..];
    const header_digest = try sha256Hex(arena, header);
    try testing.expect(std.mem.indexOf(u8, signature, header_digest) != null);
    const payload_digest = try sha256Hex(arena, payload);
    try testing.expect(std.mem.indexOf(u8, header, payload_digest) != null);
    const cpio = try gunzip(arena, payload);
    for ([_][]const u8{
        "./usr/bin/app\x00",   "./usr/share/zsh/site-functions/_app\x00", "TRAILER!!!",
        "./usr/share/app\x00", "rpm app\nfetch it\n",
    }) |name| {
        try testing.expect(std.mem.indexOf(u8, cpio, name) != null);
    }
    try testing.expectEqual(0, cpio.len % 4);
}

test "the order files are given in changes nothing" {
    const gpa = testing.allocator;
    var files = example_build.files[0..5].*;
    std.mem.reverse(File, &files);
    var build = example_build;
    build.files = &files;
    inline for (.{ deb, rpm }) |make| {
        const one = try make(gpa, example, example_build);
        defer gpa.free(one);
        const two = try make(gpa, example, build);
        defer gpa.free(two);
        try testing.expectEqualSlices(u8, one, two);
    }
}

test "versions rpm accepts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][2][]const u8{
        .{ "1.2.3", "1.2.3" },
        .{ "1.0.0-rc.1", "1.0.0~rc.1" },
        .{ "1.0.0-rc-1+a-b", "1.0.0~rc_1+a_b" },
        .{ "1.0.0+a-b", "1.0.0+a_b" },
    }) |case| {
        try testing.expectEqualStrings(case[1], try rpmVersion(arena_state.allocator(), case[0]));
    }
}

test "what cannot be packaged is refused" {
    const gpa = testing.allocator;
    const exe: File = .{ .kind = .executable, .data = "x" };
    const cases = [_]struct { Error, []const File }{
        .{ error.NoExecutable, &.{} },
        .{ error.DuplicateFile, &.{ exe, exe } },
        .{ error.InvalidFileName, &.{ exe, .{ .kind = .man, .name = "app.txt", .data = "" } } },
        .{ error.InvalidFileName, &.{ exe, .{ .kind = .license, .name = "../x", .data = "" } } },
        .{ error.InvalidFileName, &.{ exe, .{ .kind = .unit, .name = "a'.service", .data = "" } } },
        .{ error.InvalidFileName, &.{ exe, .{ .kind = .unit, .name = "app", .data = "" } } },
    };
    for (cases) |case| {
        const build: Build = .{ .arch = .x86_64, .files = case[1] };
        try testing.expectError(case[0], deb(gpa, example, build));
        try testing.expectError(case[0], rpm(gpa, example, build));
    }
    for ([_][]const u8{ "", "a b", "a >= ", "a ~ 1", "a, b", "a >= 1 2", "a >= 1)" }) |text| {
        const build: Build = .{ .arch = .x86_64, .files = &.{exe}, .depends = &.{text} };
        try testing.expectError(error.InvalidDependency, deb(gpa, example, build));
        try testing.expectError(error.InvalidDependency, rpm(gpa, example, build));
    }
    var nobody = example;
    nobody.maintainer = "";
    const build: Build = .{ .arch = .x86_64, .files = &.{exe} };
    try testing.expectError(error.InvalidField, deb(gpa, nobody, build));
    var lines = build;
    lines.update_command = "a\nb";
    try testing.expectError(error.InvalidCommand, deb(gpa, example, lines));
}

test archOf {
    var bytes: [20]u8 = @splat(0);
    bytes[0..6].* = "\x7fELF\x02\x01".*;
    bytes[18] = 62;
    try testing.expectEqual(.x86_64, archOf(&bytes).?);
    bytes[18] = 183;
    try testing.expectEqual(.aarch64, archOf(&bytes).?);
    try testing.expectEqual(null, archOf("MZ"));
}
