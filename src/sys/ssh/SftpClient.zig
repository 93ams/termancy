//! An SFTP client (version 3), over a session of `Client` or anything that carries bytes to
//! an SFTP server and back (`Link`): files read and written, whole files fetched and sent,
//! directories listed.
//!
//! ```zig
//! var sftp = try client.sftp();
//! defer sftp.close();
//! try sftp.put(.cwd(), "app.tar.gz", "releases/app.tar.gz", .{ .progress = bar });
//! for (try sftp.list(arena, "releases")) |entry| ...
//! ```
//!
//! Reads and writes are sent ahead of their answers, up to 2 MiB of them, so a transfer runs
//! at the connection's speed and not one block per round trip; `ReadAhead` does so across small
//! reads. One task uses a client at a
//! time.
//!
//! The server is not trusted: lengths are checked before anything is kept, answers must match
//! what was asked, and a listed name is never a path (`list` fails on one with a `/`).
//! Names, like all the server says, may hold control characters: escape them before printing.

const SftpClient = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const wire = @import("wire.zig");
const protocol = @import("sftp.zig");
const transport = @import("transport.zig");
const files = @import("../system/files.zig");
const fxp = protocol.fxp;

pub const Progress = @import("../distribution/download.zig").Progress;

gpa: Allocator,
io: Io,
link: Link,
/// What came and is not used up yet: from `start` on.
in: std.ArrayList(u8) = .empty,
start: usize = 0,
out: wire.Builder,
next_id: u32 = 0,
/// Requests whose answers nobody waits for any more; they are passed over.
abandoned: usize = 0,
/// The link failed, perhaps in the middle of a message: nothing more can be said over it.
broken: bool = false,
/// The server's rename can replace a file (`rename`).
can_replace: bool = false,

/// How the bytes get to the server and back.
pub const Link = struct {
    context: *anyopaque,
    /// The next bytes, valid until the next call; none at the end.
    read: *const fn (context: *anyopaque) transport.Error![]const u8,
    write: *const fn (context: *anyopaque, bytes: []const u8) transport.Error!void,
    close: *const fn (context: *anyopaque) void,
};

pub const Error = error{
    FileNotFound,
    AccessDenied,
    /// The server does not do this.
    Unsupported,
    /// Any other refusal: it exists already, it is not empty, the disk is full... Version 3
    /// has no codes for them.
    RemoteFailure,
    NameTooLong,
} || transport.Error || wire.Error;

/// A block per request: what every server takes.
const block = 32 * 1024;
/// Requests on their way at once.
const window = 64;
const max_handle = 256;
/// The most `list` takes of one directory's entries, as the server sends them.
const max_listing = 64 * 1024 * 1024;

/// Starts the protocol over `link`, which the client then owns (and closes on error).
pub fn init(gpa: Allocator, io: Io, link: Link) Error!SftpClient {
    var s: SftpClient = .{ .gpa = gpa, .io = io, .link = link, .out = .init(gpa) };
    errdefer s.close();
    try s.link.write(s.link.context, &.{ 0, 0, 0, 5, fxp.init, 0, 0, 0, 3 });
    var r: wire.Reader = .init(try s.packet());
    if (try r.byte() != fxp.version) return error.ProtocolError;
    // Never more than was asked for; less has other messages.
    if (try r.int() != 3) return error.Unsupported;
    while (!r.done()) {
        const name = try r.string();
        const data = try r.string();
        if (std.mem.eql(u8, name, protocol.posix_rename) and std.mem.eql(u8, data, "1"))
            s.can_replace = true;
    }
    return s;
}

/// Ends the protocol and the link.
pub fn close(s: *SftpClient) void {
    s.link.close(s.link.context);
    s.in.deinit(s.gpa);
    s.out.deinit();
}

// -- Messages ---------------------------------------------------------------------------

/// The next packet (its type first), valid until the next call.
fn packet(s: *SftpClient) Error![]const u8 {
    while (true) {
        const have = s.in.items[s.start..];
        if (have.len >= 4) {
            const len = std.mem.readInt(u32, have[0..4], .big);
            if (len == 0 or len > protocol.max_packet) return error.ProtocolError;
            if (have.len >= 4 + len) {
                s.start += 4 + len;
                return have[4..][0..len];
            }
        }
        // Moved to the front before more is added, so the buffer holds one packet and what
        // one read brought.
        s.in.replaceRangeAssumeCapacity(0, s.start, &.{});
        s.start = 0;
        if (s.broken) return error.Disconnected;
        errdefer s.broken = true;
        const more = try s.link.read(s.link.context);
        if (more.len == 0) return error.Disconnected;
        try s.in.appendSlice(s.gpa, more);
    }
}

/// Starts a request; `submit` sends it.
fn begin(s: *SftpClient, kind: u8) Error!*wire.Builder {
    s.out.list.clearRetainingCapacity();
    try s.out.int(0);
    try s.out.byte(kind);
    try s.out.int(s.next_id);
    return &s.out;
}

fn submit(s: *SftpClient) Error!u32 {
    const items = s.out.list.items;
    const len = items.len - 4;
    if (len > protocol.max_packet) return error.NameTooLong;
    std.mem.writeInt(u32, items[0..4], @intCast(len), .big);
    if (s.broken) return error.Disconnected;
    errdefer s.broken = true;
    try s.link.write(s.link.context, items);
    defer s.next_id +%= 1;
    return s.next_id;
}

/// An answer, its body in `r`.
const Reply = struct {
    kind: u8,
    id: u32,
    r: wire.Reader,

    fn of(reply: *Reply, kind: u8) Error!*wire.Reader {
        if (reply.kind == kind) return &reply.r;
        try reply.status();
        return error.ProtocolError; // a success where a result was asked for
    }

    /// Fails unless the answer is a status, and success.
    fn status(reply: *Reply) Error!void {
        if (reply.kind != fxp.status) return error.ProtocolError;
        return switch (@as(protocol.Status, @fromBackingInt(try reply.r.int()))) {
            .ok => {},
            .no_such_file => error.FileNotFound,
            .permission_denied => error.AccessDenied,
            .op_unsupported => error.Unsupported,
            else => error.RemoteFailure,
        };
    }

    fn isEof(reply: *const Reply) bool {
        var r = reply.r;
        return reply.kind == fxp.status and (r.int() catch 0) == @backingInt(protocol.Status.eof);
    }
};

fn receive(s: *SftpClient) Error!Reply {
    var r: wire.Reader = .init(try s.packet());
    return .{ .kind = try r.byte(), .id = try r.int(), .r = r };
}

/// Sends the request built, and waits for its answer.
fn call(s: *SftpClient) Error!Reply {
    const id = try s.submit();
    errdefer s.abandoned += 1;
    while (true) {
        const reply = try s.receive();
        if (reply.id == id) return reply;
        try s.passOver();
    }
}

/// An answer nobody waits for: to a request given up on, or the server made it up.
fn passOver(s: *SftpClient) Error!void {
    if (s.abandoned == 0) return error.ProtocolError;
    s.abandoned -= 1;
}

fn callPath(s: *SftpClient, kind: u8, path: []const u8) Error!Reply {
    const b = try s.begin(kind);
    try b.string(path);
    return s.call();
}

// -- Paths ------------------------------------------------------------------------------

/// What the server says of a file; it may leave any of it out.
pub const Stat = struct {
    kind: Kind = .unknown,
    size: ?u64 = null,
    /// The permission bits, without the file's type.
    mode: ?u32 = null,
    /// Unix seconds.
    mtime: ?u32 = null,

    pub const Kind = enum { file, directory, sym_link, other, unknown };

    fn read(r: *wire.Reader) wire.Error!Stat {
        var st: Stat = .{};
        const flags = try r.int();
        if (flags & protocol.attr_size != 0)
            st.size = std.mem.readInt(u64, (try r.take(8))[0..8], .big);
        if (flags & protocol.attr_uidgid != 0) _ = try r.take(8);
        if (flags & protocol.attr_permissions != 0) {
            const mode = try r.int();
            st.mode = mode & 0o7777;
            st.kind = switch (mode & 0o170000) {
                0o100000 => .file,
                0o040000 => .directory,
                0o120000 => .sym_link,
                0 => .unknown,
                else => .other,
            };
        }
        if (flags & protocol.attr_acmodtime != 0) {
            _ = try r.int();
            st.mtime = try r.int();
        }
        if (flags & protocol.attr_extended != 0) for (0..try r.int()) |_| {
            _ = try r.string();
            _ = try r.string();
        };
        return st;
    }
};

/// What `path` is, symbolic links followed.
pub fn stat(s: *SftpClient, path: []const u8) Error!Stat {
    return s.statWith(fxp.stat, path);
}

/// What `path` itself is, a symbolic link included.
pub fn lstat(s: *SftpClient, path: []const u8) Error!Stat {
    return s.statWith(fxp.lstat, path);
}

fn statWith(s: *SftpClient, kind: u8, path: []const u8) Error!Stat {
    var reply = try s.callPath(kind, path);
    return Stat.read(try reply.of(fxp.attrs));
}

pub const Entry = struct {
    /// A name, never a path: not empty, `.`, or `..`, and without `/` or a zero byte.
    name: []const u8,
    /// Of the entry itself (a symbolic link is not followed).
    stat: Stat,
};

/// The entries of the directory `path`, in the server's order, without `.` and `..`.
pub fn list(
    s: *SftpClient,
    arena: Allocator,
    path: []const u8,
) (Error || error{DirectoryTooLarge})![]Entry {
    var opened = try s.callPath(fxp.opendir, path);
    var dir = try s.fileOf(&opened);
    defer dir.close();
    var entries: std.ArrayList(Entry) = .empty;
    var taken: usize = 0;
    while (true) {
        const b = try s.begin(fxp.readdir);
        try b.string(dir.handle());
        var reply = try s.call();
        if (reply.isEof()) return entries.items;
        const r = try reply.of(fxp.name);
        taken += r.bytes.len;
        if (taken > max_listing) return error.DirectoryTooLarge;
        const count = try r.int();
        if (count == 0) return error.ProtocolError; // it could go on for ever
        for (0..count) |_| {
            const name = try r.string();
            _ = try r.string(); // an `ls -l` line, for people
            const st: Stat = try .read(r);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\x00") != null)
                return error.ProtocolError;
            try entries.append(arena, .{ .name = try arena.dupe(u8, name), .stat = st });
        }
    }
}

/// Makes the directory `path`; the server decides its permissions.
pub fn mkdir(s: *SftpClient, path: []const u8) Error!void {
    const b = try s.begin(fxp.mkdir);
    try b.string(path);
    try b.int(0);
    var reply = try s.call();
    return reply.status();
}

/// Removes the file (or symbolic link) `path`.
pub fn remove(s: *SftpClient, path: []const u8) Error!void {
    var reply = try s.callPath(fxp.remove, path);
    return reply.status();
}

/// Removes the empty directory `path`.
pub fn rmdir(s: *SftpClient, path: []const u8) Error!void {
    var reply = try s.callPath(fxp.rmdir, path);
    return reply.status();
}

/// Renames `from` to `to`. Where the server offers OpenSSH's extension (`can_replace`), a
/// file at `to` is replaced, atomically; elsewhere it is error.RemoteFailure.
pub fn rename(s: *SftpClient, from: []const u8, to: []const u8) Error!void {
    const b = try s.begin(if (s.can_replace) fxp.extended else fxp.rename);
    if (s.can_replace) try b.string(protocol.posix_rename);
    try b.string(from);
    try b.string(to);
    var reply = try s.call();
    return reply.status();
}

// -- Files ------------------------------------------------------------------------------

pub const OpenOptions = struct {
    read: bool = true,
    write: bool = false,
    append: bool = false,
    create: bool = false,
    truncate: bool = false,
    /// With `create`: fail if there is one, a symbolic link included.
    exclusive: bool = false,
    /// The permission bits of a file created; the server applies its umask.
    mode: ?u32 = null,
};

pub fn open(s: *SftpClient, path: []const u8, options: OpenOptions) Error!File {
    const f = protocol.open_flags;
    var flags: u32 = 0;
    if (options.read) flags |= f.read;
    if (options.write) flags |= f.write;
    if (options.append) flags |= f.append | f.write;
    if (options.create) flags |= f.creat;
    if (options.truncate) flags |= f.trunc;
    if (options.exclusive) flags |= f.excl;
    const b = try s.begin(fxp.open);
    try b.string(path);
    try b.int(flags);
    try b.int(if (options.mode != null) protocol.attr_permissions else 0);
    if (options.mode) |mode| try b.int(mode);
    var reply = try s.call();
    return s.fileOf(&reply);
}

fn fileOf(s: *SftpClient, reply: *Reply) Error!File {
    const handle = try (try reply.of(fxp.handle)).string();
    if (handle.len > max_handle) return error.ProtocolError;
    var file: File = .{ .sftp = s, .handle_len = @intCast(handle.len) };
    @memcpy(file.handle_buffer[0..handle.len], handle);
    return file;
}

/// An open file, read and written from `offset` on.
pub const File = struct {
    sftp: *SftpClient,
    handle_buffer: [max_handle]u8 = undefined,
    handle_len: u16,
    offset: u64 = 0,
    is_open: bool = true,

    fn handle(f: *const File) []const u8 {
        return f.handle_buffer[0..f.handle_len];
    }

    /// Fills `buffer`; fewer bytes only at the end of the file, none there. The larger the
    /// buffer, up to 2 MiB, the less a slow round trip matters.
    pub fn read(f: *File, buffer: []u8) Error!usize {
        const Memory = struct {
            buffer: []u8,
            base: u64,
            fn put(m: @This(), offset: u64, bytes: []const u8) error{}!void {
                @memcpy(m.buffer[@intCast(offset - m.base)..][0..bytes.len], bytes);
            }
        };
        const stop = f.offset +| buffer.len;
        const end = try f.receiveTo(stop, stop, Memory{ .buffer = buffer, .base = f.offset });
        defer f.offset = end;
        return @intCast(end - f.offset);
    }

    /// What the server says of the file, as it is open: `stat` of its path may be another's.
    pub fn stat(f: *File) Error!Stat {
        var reply = try f.sftp.callPath(fxp.fstat, f.handle());
        return Stat.read(try reply.of(fxp.attrs));
    }

    /// Writes `bytes`, many blocks at once.
    pub fn write(f: *File, bytes: []const u8) Error!void {
        const Memory = struct {
            rest: []const u8,
            fn take(m: *@This(), buffer: []u8) error{}!usize {
                const n = @min(m.rest.len, buffer.len);
                @memcpy(buffer[0..n], m.rest[0..n]);
                m.rest = m.rest[n..];
                return n;
            }
        };
        var from: Memory = .{ .rest = bytes };
        try f.sendFrom(&from);
    }

    /// Closes the file and waits for the server to say that all is well: a write may only
    /// fail here.
    pub fn finish(f: *File) Error!void {
        std.debug.assert(f.is_open);
        f.is_open = false;
        var reply = try f.sftp.callPath(fxp.close, f.handle());
        return reply.status();
    }

    /// Closes the file, if `finish` did not, without waiting for the answer.
    pub fn close(f: *File) void {
        if (!f.is_open) return;
        f.is_open = false;
        f.sftp.post(fxp.close, f.handle());
    }

    /// Asks for the file from `offset` to `stop`, or its end, handing `sink.put` each block
    /// as it comes, in any order. Returns where it ended. Up to `hint`, where the file is
    /// thought to end, many blocks are asked for at once; from there on, one at a time.
    fn receiveTo(f: *File, hint: u64, stop: u64, sink: anytype) !u64 {
        const s = f.sftp;
        const Slot = struct { id: u32, offset: u64, len: u32 };
        var slots: [window]Slot = undefined;
        var n: usize = 0;
        errdefer s.abandoned += n;
        var next = f.offset;
        var end = stop;
        while (true) {
            while (next < end and n < @as(usize, if (next < hint) window else 1)) {
                const len: u32 = @intCast(@min(block, end - next));
                slots[n] = .{ .id = try f.ask(next, len), .offset = next, .len = len };
                n += 1;
                next += len;
            }
            if (n == 0) return end;
            var reply = try s.receive();
            const i = for (slots[0..n], 0..) |slot, i| {
                if (slot.id == reply.id) break i;
            } else {
                try s.passOver();
                continue;
            };
            const slot = slots[i];
            n -= 1;
            slots[i] = slots[n];
            if (reply.isEof()) {
                end = @min(end, slot.offset);
                continue;
            }
            const data = try (try reply.of(fxp.data)).string();
            if (data.len == 0 or data.len > slot.len) return error.ProtocolError;
            try sink.put(slot.offset, data);
            const got: u32 = @intCast(data.len);
            // Fewer than asked for is allowed anywhere: the rest is asked for again.
            if (got == slot.len or slot.offset + got >= end) continue;
            const from = slot.offset + got;
            const len = slot.len - got;
            slots[n] = .{ .id = try f.ask(from, len), .offset = from, .len = len };
            n += 1;
        }
    }

    fn ask(f: *File, offset: u64, len: u32) Error!u32 {
        const b = try f.sftp.begin(fxp.read);
        try b.string(f.handle());
        try b.raw(&std.mem.toBytes(std.mem.nativeToBig(u64, offset)));
        try b.int(len);
        return f.sftp.submit();
    }

    /// Writes what `source.take` gives until it gives nothing.
    fn sendFrom(f: *File, source: anytype) !void {
        const s = f.sftp;
        var ids: [window]u32 = undefined;
        var n: usize = 0;
        errdefer s.abandoned += n;
        const buffer = try s.gpa.alloc(u8, block);
        defer s.gpa.free(buffer);
        var more = true;
        while (true) {
            while (more and n < window) {
                const len = try source.take(buffer);
                if (len == 0) {
                    more = false;
                    break;
                }
                const b = try s.begin(fxp.write);
                try b.string(f.handle());
                try b.raw(&std.mem.toBytes(std.mem.nativeToBig(u64, f.offset)));
                try b.string(buffer[0..len]);
                ids[n] = try s.submit();
                n += 1;
                f.offset += len;
            }
            if (n == 0) return;
            var reply = try s.receive();
            const i = std.mem.indexOfScalar(u32, ids[0..n], reply.id) orelse {
                try s.passOver();
                continue;
            };
            n -= 1;
            ids[i] = ids[n];
            try reply.status();
        }
    }
};

/// Reads anywhere in a file whose size is known. While each read goes on where the last one
/// ended, up to 2 MiB more are asked for ahead, so that not even small ones wait for a round
/// trip each; a read elsewhere asks for no more than it needs. Until `deinit`, or `drop`, use the
/// client for nothing else.
pub const ReadAhead = struct {
    file: *File,
    size: u64,
    /// A `block` for each of `slots`.
    memory: []u8,
    /// Blocks asked for, one after another in the file: `count` of them, the first at `head`.
    slots: [window]Slot = undefined,
    head: usize = 0,
    count: usize = 0,
    /// Where the last read ended.
    next: u64 = 0,

    const Slot = struct { offset: u64, len: u32, filled: u32 = 0, id: u32, state: State = .asked };
    const State = enum { asked, whole, ended };

    /// `file` must stay open, and where it is.
    pub fn init(file: *File, size: u64) Allocator.Error!ReadAhead {
        const memory = try file.sftp.gpa.alloc(u8, window * block);
        return .{ .file = file, .size = size, .memory = memory };
    }

    pub fn deinit(a: *ReadAhead) void {
        a.drop();
        a.file.sftp.gpa.free(a.memory);
    }

    /// Gives up on what was asked for ahead.
    pub fn drop(a: *ReadAhead) void {
        while (a.count > 0) a.pop();
    }

    /// Fills `buffer` from `offset` on; fewer bytes only at the end of the file (as given to
    /// `init`, or sooner if it was cut short), none there.
    pub fn read(a: *ReadAhead, buffer: []u8, offset: u64) Error!usize {
        errdefer a.drop();
        const ahead: u64 = if (offset == a.next) window * block else 0;
        var done: usize = 0;
        while (done < buffer.len) {
            const at = offset +| done;
            if (at >= a.size) break;
            // What lies before is of no more use; elsewhere, nothing is.
            while (a.count > 0) {
                const slot = &a.slots[a.head];
                if (at >= slot.offset and at - slot.offset < slot.len) break;
                a.pop();
            }
            const stop = @min(a.size, @max(offset +| buffer.len, at +| ahead));
            while (a.count < window) {
                const last = &a.slots[(a.head + a.count -% 1) % window];
                const from = if (a.count == 0) at else last.offset + last.len;
                if (from >= stop) break;
                // Whole blocks, unless nothing is wanted ahead.
                const end = if (ahead > 0) a.size else stop;
                const len: u32 = @intCast(@min(block, end - from));
                const id = try a.file.ask(from, len);
                a.slots[(a.head + a.count) % window] = .{ .offset = from, .len = len, .id = id };
                a.count += 1;
            }
            const slot = &a.slots[a.head];
            while (slot.state == .asked) try a.receive();
            const in: u32 = @intCast(at - slot.offset);
            if (in >= slot.filled) break;
            const n = @min(buffer.len - done, slot.filled - in);
            @memcpy(buffer[done..][0..n], a.memory[a.head * block ..][in..][0..n]);
            done += n;
        }
        a.next = offset +| done;
        return done;
    }

    fn pop(a: *ReadAhead) void {
        if (a.slots[a.head].state == .asked) a.file.sftp.abandoned += 1;
        a.head = (a.head + 1) % window;
        a.count -= 1;
    }

    /// Takes one answer, whichever it is.
    fn receive(a: *ReadAhead) Error!void {
        const s = a.file.sftp;
        var reply = try s.receive();
        const i = for (0..a.count) |i| {
            const slot = a.slots[(a.head + i) % window];
            if (slot.state == .asked and slot.id == reply.id) break (a.head + i) % window;
        } else return s.passOver();
        const slot = &a.slots[i];
        // Answered, whatever comes of it.
        slot.state = .ended;
        if (reply.isEof()) return;
        const data = try (try reply.of(fxp.data)).string();
        if (data.len == 0 or data.len > slot.len - slot.filled) return error.ProtocolError;
        @memcpy(a.memory[i * block ..][slot.filled..][0..data.len], data);
        slot.filled += @intCast(data.len);
        if (slot.filled == slot.len) {
            slot.state = .whole;
            return;
        }
        // Fewer than asked for is allowed anywhere: the rest is asked for again.
        slot.id = try a.file.ask(slot.offset + slot.filled, slot.len - slot.filled);
        slot.state = .asked;
    }
};

/// Sends a request about `text` (a path or a handle) whose answer does not matter.
fn post(s: *SftpClient, kind: u8, text: []const u8) void {
    const b = s.begin(kind) catch return;
    b.string(text) catch return;
    _ = s.submit() catch return;
    s.abandoned += 1;
}

// -- Whole files ------------------------------------------------------------------------

pub const GetOptions = struct {
    progress: ?Progress = null,
    /// error.StreamTooLong past this many bytes; the server's word on the size is not enough.
    max_size: u64 = std.math.maxInt(u64) - 1,
};

/// Fetches the file `remote` to `sub_path` in `dir`: into a temporary file beside it, renamed
/// over it once it is whole.
pub fn get(
    s: *SftpClient,
    remote: []const u8,
    dir: Io.Dir,
    sub_path: []const u8,
    options: GetOptions,
) !void {
    const st = try s.stat(remote);
    if (st.kind == .directory) return error.IsDir;
    var file = try s.open(remote, .{});
    defer file.close();
    var atomic = try dir.createFileAtomic(s.io, sub_path, .{ .replace = true });
    defer atomic.deinit(s.io);
    const Local = struct {
        io: Io,
        file: Io.File,
        options: GetOptions,
        size: ?u64,
        done: u64 = 0,

        fn put(l: *@This(), offset: u64, bytes: []const u8) !void {
            try l.file.writePositionalAll(l.io, bytes, offset);
            l.done += bytes.len;
            if (l.options.progress) |p| p.report(p.context, l.done, l.size);
        }
    };
    var to: Local = .{ .io = s.io, .file = atomic.file, .options = options, .size = st.size };
    const end = try file.receiveTo(st.size orelse 0, options.max_size +| 1, &to);
    if (end > options.max_size) return error.StreamTooLong;
    // A file cut short meanwhile may have given blocks past its new end.
    if (to.done != end) try atomic.file.setLength(s.io, end);
    try atomic.replace(s.io);
}

pub const PutOptions = struct {
    progress: ?Progress = null,
    /// The file's permission bits; by default those of the local file (where it has any).
    mode: ?u32 = null,
};

/// Sends the file `sub_path` in `dir` to `remote`: under a temporary name beside it, renamed
/// once the server has all of it, so that nobody sees half a file. A file at `remote` is
/// replaced, atomically where the server can (`can_replace`); elsewhere it is removed just
/// before, and should the rename then fail, the new one stays under its temporary name,
/// `<remote>.<16 hex digits>.part`.
pub fn put(
    s: *SftpClient,
    dir: Io.Dir,
    sub_path: []const u8,
    remote: []const u8,
    options: PutOptions,
) !void {
    const local = try dir.openFile(s.io, sub_path, .{ .allow_directory = false });
    defer local.close(s.io);
    const st = try local.stat(s.io);
    const local_mode: ?u32 = if (comptime @hasDecl(Io.File.Permissions, "toMode"))
        @intCast(st.permissions.toMode() & 0o777)
    else
        null;
    var random: [8]u8 = undefined;
    s.io.random(&random);
    const part = try std.fmt.allocPrint(s.gpa, "{s}.{x}.part", .{ remote, &random });
    defer s.gpa.free(part);
    var file = try s.open(part, .{
        .read = false,
        .write = true,
        .create = true,
        .exclusive = true,
        .mode = options.mode orelse local_mode,
    });
    var keep = false;
    errdefer if (!keep) s.post(fxp.remove, part);
    defer file.close();
    const Local = struct {
        io: Io,
        file: Io.File,
        size: u64,
        done: u64 = 0,
        progress: ?Progress,

        fn take(l: *@This(), buffer: []u8) !usize {
            const n = try l.file.readPositionalAll(l.io, buffer, l.done);
            l.done += n;
            if (n > 0) if (l.progress) |p| p.report(p.context, l.done, l.size);
            return n;
        }
    };
    var from: Local = .{ .io = s.io, .file = local, .size = st.size, .progress = options.progress };
    try file.sendFrom(&from);
    try file.finish();
    s.rename(part, remote) catch |err| {
        if (s.can_replace or err != error.RemoteFailure) return err;
        // Version 3 has no code for "it exists", and its rename does not replace.
        if ((s.lstat(remote) catch return err).kind == .directory) return err;
        s.remove(remote) catch return err;
        keep = true;
        try s.rename(part, remote);
    };
}

/// What `getTree` did.
pub const TreeResult = struct {
    files: usize = 0,
    /// Entries left out: symbolic links, devices, and names this system has no file for.
    skipped: usize = 0,
    directories: usize = 0,
};

/// Fetches everything under the directory `remote` into `dir`. Nothing is written outside
/// `dir`, whatever the server lists: links are neither made nor followed, on either side.
/// `max_size` is for each file; there is no limit on all of them together but their number,
/// a million (error.TooManyEntries).
pub fn getTree(s: *SftpClient, remote: []const u8, dir: Io.Dir, options: GetOptions) !TreeResult {
    var result: TreeResult = .{};
    try s.getLevel(remote, dir, options, &result, 0);
    return result;
}

const max_depth = 64;
const max_entries = 1_000_000;

fn getLevel(
    s: *SftpClient,
    remote: []const u8,
    dir: Io.Dir,
    options: GetOptions,
    result: *TreeResult,
    depth: usize,
) anyerror!void {
    if (depth == max_depth) return error.TooDeep;
    var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (try s.list(arena, remote)) |entry| {
        if (result.files + result.skipped + result.directories == max_entries)
            return error.TooManyEntries;
        const path = try std.mem.concat(arena, u8, &.{ remote, "/", entry.name });
        const kind = if (entry.stat.kind != .unknown) entry.stat.kind else (try s.lstat(path)).kind;
        // `list` lets no `/` or `..` through; Windows has more ways out of a directory.
        const named = builtin.os.tag != .windows or files.Store.isValidName(entry.name);
        if (!named or (kind != .file and kind != .directory)) {
            result.skipped += 1;
        } else if (kind == .file) {
            try s.get(path, dir, entry.name, options);
            result.files += 1;
        } else {
            result.directories += 1;
            dir.createDir(s.io, entry.name, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => |e| return e,
            };
            const sub = try dir.openDir(s.io, entry.name, .{ .follow_symlinks = false });
            defer sub.close(s.io);
            try s.getLevel(path, sub, options, result, depth + 1);
        }
    }
}

// -- Tests ------------------------------------------------------------------------------

const testing = std.testing;

/// A server at the other end of a slow line: it answers only when the client waits for it,
/// and then everything asked so far, the last first, reads a few bytes short.
const Contrary = struct {
    asked: std.ArrayList(u8) = .empty,
    answers: wire.Builder = .init(testing.allocator),
    file: []const u8 = "",
    written: std.ArrayList(u8) = .empty,
    /// The most requests that waited at once, and how often the client waited.
    most: usize = 0,
    waits: usize = 0,
    /// Fail the write at this offset.
    full_at: ?u64 = null,
    /// What a listing holds.
    names: []const []const u8 = &.{},
    listed: bool = false,

    fn link(c: *Contrary) Link {
        return .{ .context = c, .read = read, .write = write, .close = end };
    }

    fn end(_: *anyopaque) void {}

    fn deinit(c: *Contrary) void {
        c.asked.deinit(testing.allocator);
        c.answers.deinit();
        c.written.deinit(testing.allocator);
    }

    fn write(context: *anyopaque, bytes: []const u8) transport.Error!void {
        const c: *Contrary = @ptrCast(@alignCast(context));
        try c.asked.appendSlice(testing.allocator, bytes);
    }

    fn read(context: *anyopaque) transport.Error![]const u8 {
        const c: *Contrary = @ptrCast(@alignCast(context));
        c.waits += 1;
        var requests: std.ArrayList([]const u8) = .empty;
        defer requests.deinit(testing.allocator);
        var rest: wire.Reader = .init(c.asked.items);
        while (!rest.done()) {
            const request = rest.string() catch return error.ProtocolError;
            try requests.append(testing.allocator, request);
        }
        c.most = @max(c.most, requests.items.len);
        c.answers.list.clearRetainingCapacity();
        while (requests.pop()) |request| c.answer(request) catch return error.ProtocolError;
        c.asked.clearRetainingCapacity();
        return c.answers.bytes();
    }

    fn answer(c: *Contrary, request: []const u8) !void {
        var r: wire.Reader = .init(request);
        const kind = try r.byte();
        if (kind == fxp.init) return c.answers.string(&.{ fxp.version, 0, 0, 0, 3 });
        const id = try r.take(4);
        var b: wire.Builder = .init(testing.allocator);
        defer b.deinit();
        var status: protocol.Status = .ok;
        switch (kind) {
            fxp.open, fxp.opendir => {
                try b.byte(fxp.handle);
                try b.raw(id);
                try b.string("h");
                return c.answers.string(b.bytes());
            },
            fxp.stat => { // a size it does not have
                try b.byte(fxp.attrs);
                try b.raw(id);
                try b.int(protocol.attr_size);
                try b.raw(&std.mem.toBytes(std.mem.nativeToBig(u64, c.file.len / 2)));
                return c.answers.string(b.bytes());
            },
            fxp.read => {
                _ = try r.string();
                const offset: usize = @intCast(std.mem.readInt(u64, (try r.take(8))[0..8], .big));
                const len = try r.int();
                if (offset < c.file.len) {
                    const most = @min(len, c.file.len - offset);
                    try b.byte(fxp.data);
                    try b.raw(id);
                    try b.string(c.file[offset..][0..if (most > 7) most - 7 else most]);
                    return c.answers.string(b.bytes());
                }
                status = .eof;
            },
            fxp.write => {
                _ = try r.string();
                const offset = std.mem.readInt(u64, (try r.take(8))[0..8], .big);
                const data = try r.string();
                if (c.full_at) |at| if (offset >= at) {
                    status = .failure;
                };
                const stop: usize = @intCast(offset + data.len);
                if (stop > c.written.items.len) try c.written.resize(testing.allocator, stop);
                @memcpy(c.written.items[@intCast(offset)..stop], data);
            },
            fxp.readdir => if (c.listed) {
                status = .eof;
            } else {
                c.listed = true;
                try b.byte(fxp.name);
                try b.raw(id);
                try b.int(@intCast(c.names.len));
                for (c.names) |name| {
                    try b.string(name);
                    try b.string("");
                    try b.int(0);
                }
                return c.answers.string(b.bytes());
            },
            else => {},
        }
        try b.byte(fxp.status);
        try b.raw(id);
        try b.int(@backingInt(status));
        try b.string("");
        try b.string("");
        try c.answers.string(b.bytes());
    }
};

fn pattern(gpa: Allocator, len: usize) ![]u8 {
    const bytes = try gpa.alloc(u8, len);
    var random: std.Random.DefaultPrng = .init(len);
    random.random().bytes(bytes);
    return bytes;
}

test "many requests at once; answers out of order, short, and past a wrong size" {
    const gpa = testing.allocator;
    const file = try pattern(gpa, 5 * 1024 * 1024 + 3);
    defer gpa.free(file);
    var server: Contrary = .{ .file = file };
    defer server.deinit();
    var s: SftpClient = try .init(gpa, testing.io, server.link());
    defer s.close();
    var f = try s.open("f", .{});
    defer f.close();
    const got = try gpa.alloc(u8, file.len + 100);
    defer gpa.free(got);
    const before = server.waits;
    try testing.expectEqual(100, try f.read(got[0..100]));
    try testing.expectEqual(file.len - 100, try f.read(got[100..]));
    try testing.expectEqual(0, try f.read(got));
    try testing.expectEqualSlices(u8, file, got[0..file.len]);
    try testing.expectEqual(window, server.most);
    // 161 blocks, the gaps of the short ones included, in a handful of round trips.
    try testing.expect(server.waits - before < 20);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try s.get("f", tmp.dir, "copy", .{});
    const copy = try tmp.dir.readFileAlloc(testing.io, "copy", gpa, .unlimited);
    defer gpa.free(copy);
    try testing.expectEqualSlices(u8, file, copy);
    // The size it claims is not what bounds it.
    try testing.expectError(error.StreamTooLong, s.get("f", tmp.dir, "copy", .{
        .max_size = file.len - 1,
    }));
    try s.get("f", tmp.dir, "copy", .{ .max_size = file.len });

    var to = try s.open("g", .{ .write = true, .create = true });
    try to.write(file);
    try to.finish();
    try testing.expectEqualSlices(u8, file, server.written.items);

    // After a failure, the answers still on their way are passed over.
    server.full_at = 40 * block;
    var full = try s.open("g", .{ .write = true });
    try testing.expectError(error.RemoteFailure, full.write(file));
    full.close();
    f.offset = 0;
    try testing.expectEqual(100, try f.read(got[0..100]));
    try testing.expectEqualSlices(u8, file[0..100], got[0..100]);
}

test "reading ahead: small reads, reads elsewhere, short answers, and a file cut short" {
    const gpa = testing.allocator;
    const file = try pattern(gpa, 5 * 1024 * 1024 + 3);
    defer gpa.free(file);
    var server: Contrary = .{ .file = file };
    defer server.deinit();
    var s: SftpClient = try .init(gpa, testing.io, server.link());
    defer s.close();
    var f = try s.open("f", .{});
    defer f.close();
    const got = try gpa.alloc(u8, file.len);
    defer gpa.free(got);
    {
        var a: ReadAhead = try .init(&f, file.len);
        defer a.deinit();
        const before = server.waits;
        var done: usize = 0;
        while (done < file.len) {
            const n = try a.read(got[done..@min(done + 10_000, file.len)], done);
            try testing.expect(n > 0);
            done += n;
        }
        try testing.expectEqualSlices(u8, file, got);
        try testing.expectEqual(0, try a.read(got, file.len));
        // 525 reads in a tenth of the round trips.
        try testing.expect(server.waits - before < 55);
        // Elsewhere, inside what is there and not, and over the end.
        for ([_]usize{ 3_000_000, 3_000_100, 5, 3_000_000, file.len - 50, 0 }) |at| {
            const n = try a.read(got[0..100], at);
            try testing.expectEqualSlices(u8, file[at..@min(at + 100, file.len)], got[0..n]);
        }
        // Again ahead, and then given up on.
        try testing.expectEqual(100, try a.read(got[0..100], 100));
    }
    try testing.expectEqual(null, (try s.stat("f")).mode);
    // It has less than it said.
    var a: ReadAhead = try .init(&f, file.len + 200_000);
    defer a.deinit();
    try testing.expectEqual(3, try a.read(got[0..100], file.len - 3));
    try testing.expectEqual(0, try a.read(got[0..100], file.len));
}

test "a listed name is never a path" {
    for ([_][]const u8{ "../../.bashrc", "/etc/passwd", "a/b", "a\x00b", "" }) |name| {
        var server: Contrary = .{ .names = &.{ ".", "..", "fine", name } };
        defer server.deinit();
        var s: SftpClient = try .init(testing.allocator, testing.io, server.link());
        defer s.close();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(error.ProtocolError, s.list(arena.allocator(), "d"));
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        server.listed = false;
        try testing.expectError(error.ProtocolError, s.getTree("d", tmp.dir, .{}));
    }
}

/// Answers with the bytes given, whatever is asked.
const Canned = struct {
    bytes: []const u8,

    fn link(c: *Canned) Link {
        return .{ .context = c, .read = read, .write = write, .close = Contrary.end };
    }

    fn write(_: *anyopaque, _: []const u8) transport.Error!void {}

    fn read(context: *anyopaque) transport.Error![]const u8 {
        const c: *Canned = @ptrCast(@alignCast(context));
        defer c.bytes = "";
        return c.bytes;
    }
};

test "a server that makes no sense is an error, before anything is kept" {
    const version = "\x00\x00\x00\x05\x02\x00\x00\x00\x03";
    for ([_][]const u8{
        "\xff\xff\xff\xff\x02", "\x00\x00\x00\x00",
        version ++ "\x00\x04\x00\x01\x65", // a packet too long
        version ++ "\x00\x00\x00\x09\x65\x00\x00\x00\x09\x00\x00\x00\x00", // not asked
        version ++ "\x00\x00\x00\x09\x65\x00\x00\x00\x00\x00\x00\x00\x00", // ok, no result
    }) |bytes| {
        var server: Canned = .{ .bytes = bytes };
        const s = SftpClient.init(testing.allocator, testing.io, server.link());
        var client = s catch |err| {
            try testing.expectEqual(error.ProtocolError, err);
            continue;
        };
        defer client.close();
        try testing.expectError(error.ProtocolError, client.stat("x"));
    }
}
