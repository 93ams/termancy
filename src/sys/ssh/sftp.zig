//! An SFTP server (version 3, draft-ietf-secsh-filexfer-02), for `Server`'s `sftp`
//! subsystem: what `sftp` and `scp` (which speaks SFTP since OpenSSH 9) use; the client's side
//! is `SftpClient`. The client
//! sees `Config.root` as `/`, as under sshd's `ChrootDirectory`: `..` stops at the root,
//! `REALPATH` answers with paths under `/`, and a path whose symbolic links lead outside
//! the root is refused. What a path leads to is opened one directory at a time without following
//! links, so that one put there after the check is refused too; Windows has a moment between the
//! two. Symbolic links are neither read nor made
//! (`READLINK` and `SYMLINK` are unsupported), so a client cannot plant one.
//!
//! Requests: `OPEN`, `CLOSE`, `READ`, `WRITE`, `STAT`, `LSTAT`, `FSTAT`, `SETSTAT`,
//! `FSETSTAT`, `OPENDIR`, `READDIR`, `REMOVE`, `MKDIR`, `RMDIR`, `REALPATH`, `RENAME`,
//! and `posix-rename@openssh.com`, the extension whose rename replaces;
//! others are answered `OP_UNSUPPORTED`. With `read_only`, everything that would change a
//! file is answered `PERMISSION_DENIED`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const wire = @import("wire.zig");
const sandbox = @import("../security/sandbox.zig");

pub const Config = struct {
    /// The directory the client sees as `/`.
    root: []const u8,
    /// Refuse every change: writes, removals, renames, new directories, attributes.
    read_only: bool = false,
};

/// Packet types.
pub const fxp = struct {
    pub const init = 1;
    pub const version = 2;
    pub const open = 3;
    pub const close = 4;
    pub const read = 5;
    pub const write = 6;
    pub const lstat = 7;
    pub const fstat = 8;
    pub const setstat = 9;
    pub const fsetstat = 10;
    pub const opendir = 11;
    pub const readdir = 12;
    pub const remove = 13;
    pub const mkdir = 14;
    pub const rmdir = 15;
    pub const realpath = 16;
    pub const stat = 17;
    pub const rename = 18;
    pub const readlink = 19;
    pub const status = 101;
    pub const handle = 102;
    pub const data = 103;
    pub const name = 104;
    pub const attrs = 105;
    pub const extended = 200;
};

/// `STATUS` codes.
pub const Status = enum(u32) {
    ok = 0,
    eof = 1,
    no_such_file = 2,
    permission_denied = 3,
    failure = 4,
    bad_message = 5,
    op_unsupported = 8,
    _,
};

/// OpenSSH's rename that replaces what has the new name, as `rename` of POSIX.
pub const posix_rename = "posix-rename@openssh.com";

/// `OPEN`'s flags.
pub const open_flags = struct {
    pub const read = 0x01;
    pub const write = 0x02;
    pub const append = 0x04;
    pub const creat = 0x08;
    pub const trunc = 0x10;
    pub const excl = 0x20;
};

/// Which attributes follow.
pub const attr_size = 0x01;
pub const attr_uidgid = 0x02;
pub const attr_permissions = 0x04;
pub const attr_acmodtime = 0x08;
pub const attr_extended = 0x80000000;

/// The longest packet taken (OpenSSH's own limit).
pub const max_packet = 256 * 1024;
/// The most a `READ` returns.
pub const max_read = 64 * 1024;
const max_handles = 64;
/// How far into a file systems count.
const max_offset: u64 = std.math.maxInt(i64);
/// Entries per `READDIR` answer.
const dir_batch = 64;

/// What the server is told to send and receive: a session's channel, or anything with
/// the same `next` and `write`.
pub fn serve(gpa: Allocator, io: Io, session: anytype, config: Config) !void {
    var given_buffer: [sandbox.max_path_bytes]u8 = undefined;
    const given_len = try Io.Dir.cwd().realPathFile(io, config.root, &given_buffer);
    var root_buffer: [sandbox.max_path_bytes]u8 = undefined;
    const root = try sandbox.canonical(io, .cwd(), given_buffer[0..given_len], &root_buffer);
    const root_dir = try Io.Dir.cwd().openDir(io, root, .{});
    defer root_dir.close(io);
    var s: State = .{
        .gpa = gpa,
        .io = io,
        .root = root,
        .root_dir = root_dir,
        .read_only = config.read_only,
        .out = .init(gpa),
    };
    defer s.deinit();
    var in: std.ArrayList(u8) = .empty;
    defer in.deinit(gpa);
    while (true) {
        switch (try session.next(.none)) {
            .data => |d| try in.appendSlice(gpa, d),
            .eof, .closed => return,
            else => continue,
        }
        var rest = in.items;
        while (rest.len >= 4) {
            const len = std.mem.readInt(u32, rest[0..4], .big);
            if (len == 0 or len > max_packet) return error.ProtocolError;
            if (rest.len < 4 + len) break;
            s.out.list.clearRetainingCapacity();
            try s.handle(rest[4 .. 4 + len]);
            if (s.out.list.items.len > 0) try session.write(s.out.list.items);
            rest = rest[4 + len ..];
        }
        // Once for all of them: there may be thousands of small ones.
        in.replaceRangeAssumeCapacity(0, in.items.len - rest.len, &.{});
    }
}

const Handle = union(enum) {
    file: struct { file: Io.File, append: bool },
    dir: struct { dir: Io.Dir, it: Io.Dir.Iterator },
};

const State = struct {
    gpa: Allocator,
    io: Io,
    /// The root, canonical.
    root: []const u8,
    root_dir: Io.Dir,
    read_only: bool,
    handles: [max_handles]?Handle = @splat(null),
    /// The answer being built: its length, then its body.
    out: wire.Builder,

    fn deinit(s: *State) void {
        for (&s.handles) |*slot| if (slot.*) |*h| s.closeHandle(h);
        s.out.deinit();
    }

    fn closeHandle(s: *State, h: *Handle) void {
        switch (h.*) {
            .file => |f| f.file.close(s.io),
            .dir => |d| d.dir.close(s.io),
        }
    }

    fn handle(s: *State, packet: []const u8) !void {
        var r: wire.Reader = .init(packet[1..]);
        const kind = packet[0];
        if (kind == fxp.init) {
            const b = try s.begin(fxp.version);
            try b.int(3);
            try b.string(posix_rename);
            try b.string("1");
            return s.end();
        }
        const id = r.int() catch return;
        s.request(kind, id, &r) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => try s.status(id, .bad_message, "malformed request"),
            else => try s.status(id, statusOf(err), @errorName(err)),
        };
    }

    fn request(s: *State, kind: u8, id: u32, r: *wire.Reader) !void {
        const changes = switch (kind) {
            fxp.write, fxp.setstat, fxp.fsetstat, fxp.remove => true,
            fxp.mkdir, fxp.rmdir, fxp.rename, fxp.extended => true,
            else => false,
        };
        if (changes and s.read_only) return error.ReadOnly;
        switch (kind) {
            fxp.open => {
                const path = try s.resolve(try r.string(), .target);
                defer path.close(s);
                const flags = try r.int();
                const attrs = try readAttrs(r);
                const changing = open_flags.write | open_flags.append | open_flags.creat |
                    open_flags.trunc;
                if (s.read_only and flags & changing != 0) return error.ReadOnly;
                const file = try openFile(s.io, path, flags, attrs);
                errdefer file.close(s.io);
                if (flags & open_flags.trunc != 0) try file.setLength(s.io, 0);
                try s.sendHandle(id, .{ .file = .{
                    .file = file,
                    .append = flags & open_flags.append != 0,
                } });
            },
            fxp.close => {
                const slot = try s.handleAt(try r.string());
                s.closeHandle(&slot.*.?);
                slot.* = null;
                try s.status(id, .ok, "");
            },
            fxp.read => {
                const f = try s.fileAt(try r.string());
                const offset = try int64(r);
                const len = @min(try r.int(), max_read);
                if (offset > max_offset - len) return s.status(id, .eof, "end of file");
                const b = try s.begin(fxp.data);
                try b.int(id);
                try b.int(0);
                try b.list.ensureUnusedCapacity(s.gpa, len);
                const room = b.list.unusedCapacitySlice()[0..len];
                const n = try f.file.readPositionalAll(s.io, room, offset);
                if (n == 0 and len > 0) return s.status(id, .eof, "end of file");
                b.list.items.len += n;
                std.mem.writeInt(u32, b.list.items[9..13], @intCast(n), .big);
                s.end();
            },
            fxp.write => {
                const f = try s.fileAt(try r.string());
                var offset = try int64(r);
                const data = try r.string();
                if (f.append) offset = (try f.file.stat(s.io)).size;
                if (offset > max_offset - data.len) return error.FileTooBig;
                try f.file.writePositionalAll(s.io, data, offset);
                try s.status(id, .ok, "");
            },
            fxp.stat, fxp.lstat => {
                const how: Last = if (kind == fxp.stat) .target else .itself;
                const path = try s.resolve(try r.string(), how);
                defer path.close(s);
                const st = try path.dir.statFile(s.io, path.name(), .{ .follow_symlinks = false });
                try s.sendAttrs(id, st);
            },
            fxp.fstat => {
                const h = (try s.handleAt(try r.string())).*.?;
                const st = switch (h) {
                    .file => |f| try f.file.stat(s.io),
                    .dir => |d| try d.dir.stat(s.io),
                };
                try s.sendAttrs(id, st);
            },
            fxp.setstat => {
                const path = try s.resolve(try r.string(), .target);
                defer path.close(s);
                const attrs = try readAttrs(r);
                if (attrs.permissions) |p| try path.dir.setFilePermissions(
                    s.io,
                    path.name(),
                    p,
                    .{ .follow_symlinks = false },
                );
                if (attrs.size != null or attrs.times != null) {
                    const file = try path.dir.openFile(s.io, path.name(), .{
                        .mode = .write_only,
                        .follow_symlinks = false,
                    });
                    defer file.close(s.io);
                    try setFile(s.io, file, attrs, false);
                }
                try s.status(id, .ok, "");
            },
            fxp.fsetstat => {
                const f = try s.fileAt(try r.string());
                try setFile(s.io, f.file, try readAttrs(r), true);
                try s.status(id, .ok, "");
            },
            fxp.opendir => {
                const path = try s.resolve(try r.string(), .target);
                defer path.close(s);
                const dir = try path.dir.openDir(s.io, path.name(), .{
                    .iterate = true,
                    .follow_symlinks = false,
                });
                errdefer dir.close(s.io);
                try s.sendHandle(id, .{ .dir = .{ .dir = dir, .it = dir.iterate() } });
            },
            fxp.readdir => try s.readdir(id, try r.string()),
            fxp.remove => {
                const path = try s.resolve(try r.string(), .itself);
                defer path.close(s);
                try path.refuseRoot();
                try path.dir.deleteFile(s.io, path.name());
                try s.status(id, .ok, "");
            },
            fxp.mkdir => {
                const path = try s.resolve(try r.string(), .itself);
                defer path.close(s);
                try path.refuseRoot();
                const attrs = try readAttrs(r);
                const permissions: Io.File.Permissions = attrs.permissions orelse .default_dir;
                try path.dir.createDir(s.io, path.name(), permissions);
                try s.status(id, .ok, "");
            },
            fxp.rmdir => {
                const path = try s.resolve(try r.string(), .itself);
                defer path.close(s);
                try path.refuseRoot();
                try path.dir.deleteDir(s.io, path.name());
                try s.status(id, .ok, "");
            },
            fxp.realpath => {
                var buffer: [sandbox.max_path_bytes]u8 = undefined;
                const virtual = try normalize(try r.string(), &buffer);
                const b = try s.begin(fxp.name);
                try b.int(id);
                try b.int(1);
                try b.string(virtual);
                try b.string(virtual);
                try b.int(0);
                s.end();
            },
            fxp.rename, fxp.extended => {
                const replace = kind == fxp.extended;
                if (replace and !std.mem.eql(u8, try r.string(), posix_rename))
                    return s.status(id, .op_unsupported, "not supported");
                const from = try s.resolve(try r.string(), .itself);
                defer from.close(s);
                const to = try s.resolve(try r.string(), .itself);
                defer to.close(s);
                try from.refuseRoot();
                try to.refuseRoot();
                // Version 3 renames never replace; the extension does.
                if (!replace) {
                    if (to.dir.statFile(s.io, to.name(), .{ .follow_symlinks = false })) |_| {
                        return error.PathAlreadyExists;
                    } else |err| if (err != error.FileNotFound) return err;
                }
                try from.dir.rename(from.name(), to.dir, to.name(), s.io);
                try s.status(id, .ok, "");
            },
            else => try s.status(id, .op_unsupported, "not supported"),
        }
    }

    /// What a path whose last part is a symbolic link means.
    const Last = enum { target, itself };

    /// The client's `path`, inside the root: the directory that holds it, open, and its name
    /// there, which must not be followed. No link is followed on the way to either, so one that
    /// another program puts there after the check leads to an error, not outside.
    fn resolve(s: *State, path: []const u8, last: Last) !Resolved {
        var buffer: [sandbox.max_path_bytes]u8 = undefined;
        const virtual = try normalize(path, &buffer);
        var host_buffer: [sandbox.max_path_bytes]u8 = undefined;
        const host = std.fmt.bufPrint(&host_buffer, "{s}{s}", .{ s.root, virtual }) catch
            return error.NameTooLong;
        const policy: sandbox.Policy = .{ .roots = &.{s.root} };
        policy.check(s.io, .cwd(), host) catch return error.AccessDenied;

        const part = if (last == .itself) std.fs.path.dirnamePosix(virtual) orelse "" else virtual;
        const wanted = host[0 .. s.root.len + part.len];
        var real_buffer: [sandbox.max_path_bytes]u8 = undefined;
        const real = sandbox.canonical(s.io, .cwd(), wanted, &real_buffer) catch
            return error.AccessDenied;
        if (!std.mem.startsWith(u8, real, s.root)) return error.AccessDenied;
        const inside = std.mem.trimStart(u8, real[s.root.len..], "/");

        var found: Resolved = .{ .dir = s.root_dir };
        errdefer found.close(s);
        var rest = inside;
        if (last == .target) {
            const base = std.fs.path.basenamePosix(inside);
            rest = inside[0 .. inside.len - base.len];
            try found.setName(base);
        } else try found.setName(std.fs.path.basenamePosix(virtual));
        var it = std.mem.tokenizeScalar(u8, rest, '/');
        while (it.next()) |name| {
            const next = try found.dir.openDir(s.io, name, .{ .follow_symlinks = false });
            found.close(s);
            found.dir = next;
        }
        return found;
    }

    const Resolved = struct {
        dir: Io.Dir,
        name_buffer: [Io.Dir.max_name_bytes]u8 = undefined,
        name_len: usize = 0,

        fn setName(p: *Resolved, text: []const u8) error{NameTooLong}!void {
            if (text.len > p.name_buffer.len) return error.NameTooLong;
            @memcpy(p.name_buffer[0..text.len], text);
            p.name_len = text.len;
        }

        fn name(p: *const Resolved) []const u8 {
            return if (p.name_len == 0) "." else p.name_buffer[0..p.name_len];
        }

        fn refuseRoot(p: *const Resolved) error{AccessDenied}!void {
            if (p.name_len == 0) return error.AccessDenied;
        }

        fn close(p: *const Resolved, s: *State) void {
            if (p.dir.handle != s.root_dir.handle) p.dir.close(s.io);
        }
    };

    /// Starts an answer of `kind`: its length (set by `end`) and type.
    fn begin(s: *State, kind: u8) !*wire.Builder {
        s.out.list.clearRetainingCapacity();
        try s.out.int(0);
        try s.out.byte(kind);
        return &s.out;
    }

    fn end(s: *State) void {
        const items = s.out.list.items;
        std.mem.writeInt(u32, items[0..4], @intCast(items.len - 4), .big);
    }

    fn status(s: *State, id: u32, code: Status, message: []const u8) !void {
        const b = try s.begin(fxp.status);
        try b.int(id);
        try b.int(@backingInt(code));
        try b.string(message);
        try b.string("");
        s.end();
    }

    /// Answers with a handle for `h`, which is closed if none is free. On error the
    /// caller still owns `h`.
    fn sendHandle(s: *State, id: u32, h: Handle) !void {
        const index = for (&s.handles, 0..) |*slot, i| {
            if (slot.* == null) break i;
        } else {
            var copy = h;
            s.closeHandle(&copy);
            return s.status(id, .failure, "too many open handles");
        };
        const b = try s.begin(fxp.handle);
        try b.int(id);
        var text: [4]u8 = undefined;
        std.mem.writeInt(u32, &text, @intCast(index), .big);
        try b.string(&text);
        s.end();
        s.handles[index] = h;
    }

    fn handleAt(s: *State, text: []const u8) !*?Handle {
        if (text.len != 4) return error.InvalidHandle;
        const index = std.mem.readInt(u32, text[0..4], .big);
        if (index >= max_handles or s.handles[index] == null) return error.InvalidHandle;
        return &s.handles[index];
    }

    const OpenFile = struct { file: Io.File, append: bool };

    fn fileAt(s: *State, text: []const u8) !OpenFile {
        return switch ((try s.handleAt(text)).*.?) {
            .file => |f| .{ .file = f.file, .append = f.append },
            .dir => error.InvalidHandle,
        };
    }

    fn sendAttrs(s: *State, id: u32, st: Io.File.Stat) !void {
        const b = try s.begin(fxp.attrs);
        try b.int(id);
        try writeAttrs(b, st);
        s.end();
    }

    fn readdir(s: *State, id: u32, text: []const u8) !void {
        const h = try s.handleAt(text);
        const d = switch (h.*.?) {
            .dir => |*d| d,
            .file => return error.InvalidHandle,
        };
        const b = try s.begin(fxp.name);
        try b.int(id);
        try b.int(0);
        var n: u32 = 0;
        while (n < dir_batch) {
            const entry = (try d.it.next(s.io)) orelse break;
            const st = d.dir.statFile(s.io, entry.name, .{
                .follow_symlinks = false,
            }) catch continue;
            try b.string(entry.name);
            var long: [512]u8 = undefined;
            try b.string(longName(&long, entry.name, st));
            try writeAttrs(b, st);
            n += 1;
        }
        if (n == 0) return s.status(id, .eof, "no more entries");
        std.mem.writeInt(u32, b.list.items[9..13], n, .big);
        s.end();
    }
};

fn statusOf(err: anyerror) Status {
    return switch (err) {
        error.FileNotFound, error.NotDir => .no_such_file,
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnly,
        error.ReadOnlyFileSystem,
        => .permission_denied,
        else => .failure,
    };
}

/// `path` as the client sees it, absolute under `/`: `.` and empty parts dropped, `..`
/// taking off the last part (and nothing at the root).
pub fn normalize(path: []const u8, out: []u8) error{ NameTooLong, Malformed }![]const u8 {
    var len: usize = 0;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.indexOfScalar(u8, part, 0) != null) return error.Malformed;
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            len = std.mem.lastIndexOfScalar(u8, out[0..len], '/') orelse 0;
            continue;
        }
        if (len + 1 + part.len > out.len) return error.NameTooLong;
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..part.len], part);
        len += 1 + part.len;
    }
    if (len == 0) {
        out[0] = '/';
        return out[0..1];
    }
    return out[0..len];
}

fn int64(r: *wire.Reader) wire.Error!u64 {
    return std.mem.readInt(u64, (try r.take(8))[0..8], .big);
}

const Attrs = struct {
    size: ?u64 = null,
    permissions: ?Io.File.Permissions = null,
    times: ?struct { atime: u32, mtime: u32 } = null,
};

fn readAttrs(r: *wire.Reader) wire.Error!Attrs {
    var a: Attrs = .{};
    const flags = try r.int();
    if (flags & attr_size != 0) a.size = try int64(r);
    if (flags & attr_uidgid != 0) {
        _ = try r.int();
        _ = try r.int();
    }
    if (flags & attr_permissions != 0) {
        const mode = try r.int();
        if (comptime has_modes) a.permissions = .fromMode(@intCast(mode & 0o7777));
    }
    if (flags & attr_acmodtime != 0) a.times = .{ .atime = try r.int(), .mtime = try r.int() };
    if (flags & attr_extended != 0) {
        for (0..try r.int()) |_| {
            _ = try r.string();
            _ = try r.string();
        }
    }
    return a;
}

/// Opens, or makes, what `path` names as `flags` ask. It is not emptied.
fn openFile(io: Io, path: State.Resolved, flags: u32, attrs: Attrs) !Io.File {
    const read = flags & open_flags.read != 0;
    const writing = open_flags.write | open_flags.append | open_flags.trunc;
    const options: Io.Dir.OpenFileOptions = .{
        .mode = if (flags & writing == 0)
            .read_only
        else if (read) .read_write else .write_only,
        .follow_symlinks = false,
    };
    if (flags & open_flags.creat == 0) return path.dir.openFile(io, path.name(), options);
    // Creating follows a link unless it is exclusive. So one or the other, and again for a
    // file that comes or goes in between.
    for (0..8) |_| {
        return path.dir.createFile(io, path.name(), .{
            .read = read,
            .exclusive = true,
            .permissions = attrs.permissions orelse .default_file,
        }) catch |err| {
            if (err != error.PathAlreadyExists or flags & open_flags.excl != 0) return err;
            return path.dir.openFile(io, path.name(), options) catch |again| switch (again) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
        };
    }
    return error.FileNotFound;
}

fn setFile(io: Io, f: Io.File, a: Attrs, permissions: bool) !void {
    if (a.size) |size| {
        if (size > max_offset) return error.FileTooBig;
        try f.setLength(io, size);
    }
    if (permissions) if (a.permissions) |p| try f.setPermissions(io, p);
    if (a.times) |t| try f.setTimestamps(io, .{
        .access_timestamp = .{ .new = .fromNanoseconds(@as(i96, t.atime) * std.time.ns_per_s) },
        .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, t.mtime) * std.time.ns_per_s) },
    });
}

const has_modes = @hasDecl(Io.File.Permissions, "toMode");

/// The file's type and permission bits, as `st_mode`.
fn modeOf(st: Io.File.Stat) u32 {
    const kind: u32 = switch (st.kind) {
        .directory => 0o040000,
        .sym_link => 0o120000,
        .file => 0o100000,
        else => 0,
    };
    const bits: u32 = if (comptime has_modes)
        @intCast(st.permissions.toMode() & 0o7777)
    else if (st.kind == .directory) 0o755 else 0o644;
    // shortcut: no read-only bit on Windows (std's `readOnly` does not compile there in
    // 0.17); read the attributes when that is fixed.
    return kind | bits;
}

fn writeAttrs(b: *wire.Builder, st: Io.File.Stat) !void {
    try b.int(attr_size | attr_permissions | attr_acmodtime);
    try b.raw(&std.mem.toBytes(std.mem.nativeToBig(u64, st.size)));
    try b.int(modeOf(st));
    const mtime: u32 = @intCast(std.math.clamp(st.mtime.toSeconds(), 0, std.math.maxInt(u32)));
    const atime: u32 = if (st.atime) |t|
        @intCast(std.math.clamp(t.toSeconds(), 0, std.math.maxInt(u32)))
    else
        mtime;
    try b.int(atime);
    try b.int(mtime);
}

/// An `ls -l` line for `READDIR`, which clients show as it is.
fn longName(buffer: []u8, name: []const u8, st: Io.File.Stat) []const u8 {
    const mode = modeOf(st);
    var perms: [10]u8 = undefined;
    perms[0] = switch (st.kind) {
        .directory => 'd',
        .sym_link => 'l',
        else => '-',
    };
    const letters = "rwxrwxrwx";
    for (0..9) |i| {
        const bit = @as(u32, 1) << @intCast(8 - i);
        perms[1 + i] = if (mode & bit != 0) letters[i] else '-';
    }
    return std.fmt.bufPrint(buffer, "{s}    1 owner    group    {d:>8} {s}", .{
        &perms, st.size, name,
    }) catch name;
}

const testing = std.testing;

test normalize {
    var buffer: [64]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "", "/" },
        .{ ".", "/" },
        .{ "/", "/" },
        .{ "a/b", "/a/b" },
        .{ "/a//b/./c/", "/a/b/c" },
        .{ "../../etc/passwd", "/etc/passwd" },
        .{ "/a/b/../../..", "/" },
        .{ "a/../b", "/b" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try normalize(case[0], &buffer));
    try testing.expectError(error.Malformed, normalize("a\x00b", &buffer));
    try testing.expectError(error.NameTooLong, normalize(&@as([64]u8, @splat('x')), &buffer));
}

/// A session in memory: what the client sends, all at once, and what the server answers.
const FakeSession = struct {
    input: []const u8,
    sent: bool = false,
    output: std.ArrayList(u8) = .empty,

    const Event = union(enum) { data: []const u8, eof, closed, timeout };

    fn next(f: *FakeSession, _: Io.Timeout) !Event {
        if (f.sent) return .eof;
        f.sent = true;
        return .{ .data = f.input };
    }

    fn write(f: *FakeSession, bytes: []const u8) !void {
        try f.output.appendSlice(testing.allocator, bytes);
    }
};

/// Builds the requests one by one.
const Requests = struct {
    b: wire.Builder = .init(testing.allocator),
    next_id: u32 = 1,

    fn add(q: *Requests, kind: u8, body: []const []const u8) !void {
        var p: wire.Builder = .init(testing.allocator);
        defer p.deinit();
        try p.byte(kind);
        if (kind != fxp.init) {
            try p.int(q.next_id);
            q.next_id += 1;
        }
        for (body) |part| try p.raw(part);
        try q.b.string(p.bytes());
    }
};

fn str(text: []const u8) ![]const u8 {
    var b: wire.Builder = .init(testing.allocator);
    try b.string(text);
    return b.list.toOwnedSlice(testing.allocator);
}

fn u32be(v: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, v, .big);
    return out;
}

fn u64be(v: u64) [8]u8 {
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, v, .big);
    return out;
}

/// The answers, as (type, id, status code or 0) and their bodies.
const Answer = struct { kind: u8, id: u32, code: u32, body: []const u8 };

fn answers(bytes: []const u8) ![]const Answer {
    var list: std.ArrayList(Answer) = .empty;
    var r: wire.Reader = .init(bytes);
    while (!r.done()) {
        const packet = try r.string();
        var p: wire.Reader = .init(packet[1..]);
        const id = try p.int();
        const code = if (packet[0] == fxp.status) try p.int() else 0;
        try list.append(testing.allocator, .{
            .kind = packet[0],
            .id = id,
            .code = code,
            .body = p.rest(),
        });
    }
    return list.toOwnedSlice(testing.allocator);
}

test "a session: write, read back, list, rename, remove, and the root's walls" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "root", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret", .data = "outside" });
    var root_buffer: [sandbox.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPathFile(testing.io, "root", &root_buffer);
    const root = root_buffer[0..root_len];
    const symlinks = builtin.os.tag != .windows;
    if (symlinks) try tmp.dir.symLink(testing.io, "../secret", "root/escape", .{});

    const gpa = testing.allocator;
    var parts: std.ArrayList([]const u8) = .empty;
    defer {
        for (parts.items) |p| gpa.free(p);
        parts.deinit(gpa);
    }
    const S = struct {
        fn s(list: *std.ArrayList([]const u8), text: []const u8) ![]const u8 {
            const owned = try str(text);
            try list.append(gpa, owned);
            return owned;
        }
    };
    var q: Requests = .{};
    defer q.b.deinit();
    const handle0 = &u32be(0);
    const handle_str = try S.s(&parts, handle0);
    try q.b.string(&.{ fxp.init, 0, 0, 0, 3 });
    // 1: create /a.txt, 2: write, 3: close
    const create = open_flags.write | open_flags.creat | open_flags.trunc;
    try q.add(fxp.open, &.{ try S.s(&parts, "/a.txt"), &u32be(create), &u32be(0) });
    try q.add(fxp.write, &.{ handle_str, &u64be(0), try S.s(&parts, "hello sftp") });
    try q.add(fxp.close, &.{handle_str});
    // 4: open to read, 5: read, 6: read past the end, 7: close
    try q.add(fxp.open, &.{ try S.s(&parts, "a.txt"), &u32be(open_flags.read), &u32be(0) });
    try q.add(fxp.read, &.{ handle_str, &u64be(6), &u32be(100) });
    try q.add(fxp.read, &.{ handle_str, &u64be(10), &u32be(100) });
    try q.add(fxp.close, &.{handle_str});
    // 8: realpath of an escape, 9: stat of the file outside by .., 10: mkdir, 11: rename
    try q.add(fxp.realpath, &.{try S.s(&parts, "../../x/..")});
    try q.add(fxp.stat, &.{try S.s(&parts, "/../secret")});
    try q.add(fxp.mkdir, &.{ try S.s(&parts, "/d"), &u32be(0) });
    try q.add(fxp.rename, &.{ try S.s(&parts, "/a.txt"), try S.s(&parts, "/d/b.txt") });
    // 12: opendir /d, 13: readdir, 14: readdir (end), 15: close
    try q.add(fxp.opendir, &.{try S.s(&parts, "/d")});
    try q.add(fxp.readdir, &.{handle_str});
    try q.add(fxp.readdir, &.{handle_str});
    try q.add(fxp.close, &.{handle_str});
    // 16: the symlink out, 17: an unknown request, 18: remove, 19: rmdir, 20: rmdir /
    try q.add(fxp.stat, &.{try S.s(&parts, "/escape")});
    try q.add(fxp.readlink, &.{try S.s(&parts, "/escape")});
    try q.add(fxp.remove, &.{try S.s(&parts, "/d/b.txt")});
    try q.add(fxp.rmdir, &.{try S.s(&parts, "/d")});
    try q.add(fxp.rmdir, &.{try S.s(&parts, "/")});

    var session: FakeSession = .{ .input = q.b.bytes() };
    defer session.output.deinit(gpa);
    try serve(gpa, testing.io, &session, .{ .root = root });
    const got = try answers(session.output.items);
    defer gpa.free(got);
    try testing.expectEqual(21, got.len);
    try testing.expectEqual(fxp.version, got[0].kind);
    try testing.expectEqual(fxp.handle, got[1].kind);
    try testing.expectEqual(0, got[2].code);
    try testing.expectEqual(fxp.data, got[5].kind);
    try testing.expectEqualStrings("sftp", got[5].body[4..]);
    try testing.expectEqual(@backingInt(Status.eof), got[6].code);
    try testing.expectEqual(fxp.name, got[8].kind);
    try testing.expectEqualStrings("/", got[8].body[8..9]);
    try testing.expectEqual(@backingInt(Status.no_such_file), got[9].code);
    try testing.expectEqual(0, got[10].code);
    try testing.expectEqual(0, got[11].code);
    try testing.expectEqual(fxp.name, got[13].kind);
    try testing.expect(std.mem.indexOf(u8, got[13].body, "b.txt") != null);
    try testing.expectEqual(@backingInt(Status.eof), got[14].code);
    if (symlinks) try testing.expectEqual(@backingInt(Status.permission_denied), got[16].code);
    try testing.expectEqual(@backingInt(Status.op_unsupported), got[17].code);
    try testing.expectEqual(0, got[18].code);
    try testing.expectEqual(0, got[19].code);
    try testing.expectEqual(@backingInt(Status.permission_denied), got[20].code);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "root/d", .{}));
}

test "read-only: changes refused, reads allowed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "kept" });
    var root_buffer: [sandbox.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    const gpa = testing.allocator;
    const f = try str("/f");
    defer gpa.free(f);
    const g = try str("/g");
    defer gpa.free(g);
    var q: Requests = .{};
    defer q.b.deinit();
    try q.add(fxp.open, &.{ f, &u32be(open_flags.write | open_flags.trunc), &u32be(0) });
    try q.add(fxp.remove, &.{f});
    try q.add(fxp.rename, &.{ f, g });
    try q.add(fxp.mkdir, &.{ g, &u32be(0) });
    try q.add(fxp.open, &.{ f, &u32be(open_flags.read), &u32be(0) });
    var session: FakeSession = .{ .input = q.b.bytes() };
    defer session.output.deinit(gpa);
    try serve(gpa, testing.io, &session, .{ .root = root, .read_only = true });
    const got = try answers(session.output.items);
    defer gpa.free(got);
    for (got[0..4]) |a| try testing.expectEqual(@backingInt(Status.permission_denied), a.code);
    try testing.expectEqual(fxp.handle, got[4].kind);
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("kept", try tmp.dir.readFile(testing.io, "f", &buffer));
}

test "a packet split across messages, and one too long" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [sandbox.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    const Split = struct {
        parts: []const []const u8,
        at: usize = 0,
        output: std.ArrayList(u8) = .empty,
        fn next(f: *@This(), _: Io.Timeout) !FakeSession.Event {
            if (f.at == f.parts.len) return .eof;
            f.at += 1;
            return .{ .data = f.parts[f.at - 1] };
        }
        fn write(f: *@This(), bytes: []const u8) !void {
            try f.output.appendSlice(gpa, bytes);
        }
    };
    const init_packet = [_]u8{ 0, 0, 0, 5, fxp.init, 0, 0, 0, 3 };
    var split: Split = .{ .parts = &.{
        init_packet[0..3],
        init_packet[3..7],
        init_packet[7..] ++ init_packet,
    } };
    defer split.output.deinit(gpa);
    try serve(gpa, testing.io, &split, .{ .root = root });
    try testing.expectEqual(2 * (9 + 28 + 5), split.output.items.len);
    var long: Split = .{ .parts = &.{&.{ 0x7f, 0, 0, 0 }} };
    defer long.output.deinit(gpa);
    try testing.expectError(error.ProtocolError, serve(gpa, testing.io, &long, .{ .root = root }));
}

/// An `Io` in which another program puts a link out of the root where a directory was, after the
/// server looked at the path and before it uses it.
const Swapping = struct {
    vtable: Io.VTable,
    var root: Io.Dir = undefined;
    var armed: bool = undefined;

    fn init(dir: Io.Dir) Swapping {
        root = dir;
        armed = true;
        var vtable = testing.io.vtable.*;
        vtable.dirOpenDir = openDir;
        return .{ .vtable = vtable };
    }

    fn openDir(_: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
        const io = testing.io;
        if (armed and std.mem.eql(u8, path, "d")) {
            armed = false;
            root.rename("root/d", root, "root/was", io) catch unreachable;
            root.symLink(io, "../outside", "root/d", .{}) catch unreachable;
        }
        return io.vtable.dirOpenDir(io.userdata, dir, path, options);
    }
};

test "a directory swapped for a link out of the root after the check leads nowhere" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const create = open_flags.write | open_flags.creat | open_flags.trunc;
    const Case = struct { u8, []const []const u8 };
    const path = try str("/d/f");
    defer gpa.free(path);
    const other = try str("/f");
    defer gpa.free(other);
    const new = try str("/d/new");
    defer gpa.free(new);
    const empty = try str("/d/empty");
    defer gpa.free(empty);
    for ([_]Case{
        .{ fxp.open, &.{ path, &u32be(open_flags.read), &u32be(0) } },
        .{ fxp.open, &.{ path, &u32be(create), &u32be(0) } },
        .{ fxp.stat, &.{path} },
        .{ fxp.lstat, &.{path} },
        .{ fxp.setstat, &.{ path, &u32be(attr_permissions), &u32be(0o600) } },
        .{ fxp.opendir, &.{path} },
        .{ fxp.remove, &.{path} },
        .{ fxp.rename, &.{ path, other } },
        .{ fxp.rename, &.{ other, new } },
        .{ fxp.mkdir, &.{ new, &u32be(0) } },
        .{ fxp.rmdir, &.{empty} },
    }) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][]const u8{ "root", "root/d", "root/d/empty", "outside", "outside/empty" }) |name|
            try tmp.dir.createDir(testing.io, name, .default_dir);
        for ([_][]const u8{ "root/f", "root/d/f", "outside/f" }) |name|
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "kept" });
        var root_buffer: [sandbox.max_path_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPathFile(testing.io, "root", &root_buffer)];
        var q: Requests = .{};
        defer q.b.deinit();
        try q.add(case[0], case[1]);
        var session: FakeSession = .{ .input = q.b.bytes() };
        defer session.output.deinit(gpa);
        const swapping: Swapping = .init(tmp.dir);
        const io: Io = .{ .userdata = testing.io.userdata, .vtable = &swapping.vtable };
        try serve(gpa, io, &session, .{ .root = root });
        try testing.expect(!Swapping.armed);
        const got = try answers(session.output.items);
        defer gpa.free(got);
        try testing.expectEqual(fxp.status, got[0].kind);
        try testing.expect(got[0].code != 0);
        var buffer: [8]u8 = undefined;
        const kept = try tmp.dir.readFile(testing.io, "outside/f", &buffer);
        try testing.expectEqualStrings("kept", kept);
        try tmp.dir.access(testing.io, "outside/empty", .{});
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "outside/new", .{}));
    }
}

test "a dangling symbolic link out of the root is not followed to make a file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "root", .default_dir);
    try tmp.dir.symLink(testing.io, "../new", "root/dangle", .{});
    try tmp.dir.symLink(testing.io, "..", "root/up", .{});
    var root_buffer: [sandbox.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPathFile(testing.io, "root", &root_buffer)];
    const dangle = try str("/dangle");
    defer gpa.free(dangle);
    const under = try str("/up/made");
    defer gpa.free(under);
    const dir = try str("/up/dir");
    defer gpa.free(dir);
    const create = open_flags.write | open_flags.creat | open_flags.trunc;
    var q: Requests = .{};
    defer q.b.deinit();
    try q.add(fxp.open, &.{ dangle, &u32be(create), &u32be(0) });
    try q.add(fxp.open, &.{ under, &u32be(create), &u32be(0) });
    try q.add(fxp.mkdir, &.{ dir, &u32be(0) });
    var session: FakeSession = .{ .input = q.b.bytes() };
    defer session.output.deinit(gpa);
    try serve(gpa, testing.io, &session, .{ .root = root });
    const got = try answers(session.output.items);
    defer gpa.free(got);
    for (got) |a| try testing.expectEqual(@backingInt(Status.permission_denied), a.code);
    for ([_][]const u8{ "new", "made", "dir" }) |name| {
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, name, .{}));
    }
}

test "offsets and sizes past what a file can have are refused" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [sandbox.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    const f = try str("/f");
    defer gpa.free(f);
    const handle = try str(&u32be(0));
    defer gpa.free(handle);
    const data = try str("data");
    defer gpa.free(data);
    const flags = open_flags.read | open_flags.write | open_flags.creat;
    var q: Requests = .{};
    defer q.b.deinit();
    try q.add(fxp.open, &.{ f, &u32be(flags), &u32be(0) });
    for ([_]u64{ max_offset - 3, max_offset + 1, std.math.maxInt(u64) }) |offset| {
        try q.add(fxp.write, &.{ handle, &u64be(offset), data });
        try q.add(fxp.read, &.{ handle, &u64be(offset), &u32be(4) });
    }
    try q.add(fxp.fsetstat, &.{ handle, &u32be(attr_size), &u64be(max_offset + 1) });
    var session: FakeSession = .{ .input = q.b.bytes() };
    defer session.output.deinit(gpa);
    try serve(gpa, testing.io, &session, .{ .root = root });
    const got = try answers(session.output.items);
    defer gpa.free(got);
    try testing.expectEqual(8, got.len);
    for ([_]usize{ 1, 3, 5, 7 }) |i|
        try testing.expectEqual(@backingInt(Status.failure), got[i].code);
    for ([_]usize{ 2, 4, 6 }) |i| try testing.expectEqual(@backingInt(Status.eof), got[i].code);
    try testing.expectEqual(0, (try tmp.dir.statFile(testing.io, "f", .{})).size);
}
