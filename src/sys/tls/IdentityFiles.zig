//! An `Identity` kept in two files, which are read again once they have changed: a renewed
//! certificate is served without a restart.
//!
//! ```zig
//! var files: sys.tls.IdentityFiles = try .load(gpa, io, .cwd(), "fullchain.pem", "privkey.pem");
//! defer files.deinit(); // after the server
//! const config: sys.web.Server.Config = .{ .tls = files.https(), ... };
//! ```
//!
//! Nothing watches the files: a handshake looks at them, when none has for a while (`every`).
//! Handshakes that go on meanwhile keep the identity they began with, which is wiped and freed
//! after the last of them. Files that do not load, as those that are half written, or whose key is
//! not the certificate's yet, change nothing, and are tried again.

const std = @import("std");
const Https = @import("Https.zig");
const Identity = @import("Identity.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const IdentityFiles = @This();

gpa: Allocator,
io: Io,
dir: Io.Dir,
certificate_path: []const u8,
key_path: []const u8,
/// How often the files are looked at, at most.
every: Io.Duration = .fromSeconds(5),
report: ?Report = null,

/// Held for moments only: never while a file is read, or a client waited for.
mutex: Io.Mutex = .init,
held: *Held,
looked: Io.Timestamp,
/// By the one handshake that looks at the files; what follows is its own.
is_looking: bool = false,
/// The files that `held` is from.
seen: [2]Stamp,
/// Why the files are not used, already reported.
failed: ?anyerror = null,

/// Hears that the files have changed: with null, that new connections get what is in them now;
/// with an error, why they do not. That is said once, not at each try. It is called in the task of
/// a connection.
pub const Report = struct {
    context: ?*anyopaque = null,
    changed: *const fn (?*anyopaque, ?anyerror) void,
};

/// One for `IdentityFiles.held`, and one for each handshake.
const Held = struct { identity: Identity, users: usize = 1 };

/// Changes whenever a file does.
const Stamp = struct { inode: Io.File.INode, size: u64, mtime: Io.Timestamp };

pub const LoadError = Identity.Error || Io.Dir.ReadFileAllocError || Io.Dir.StatFileError;

/// `Identity.load`. `dir` and the paths must outlive it.
pub fn load(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    certificate_path: []const u8,
    key_path: []const u8,
) LoadError!IdentityFiles {
    var files: IdentityFiles = .{
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .certificate_path = certificate_path,
        .key_path = key_path,
        .held = undefined,
        .looked = Io.Clock.awake.now(io),
        .seen = undefined,
    };
    // Before they are read: what changes after that is seen later.
    files.seen = try files.stamps();
    files.held = try files.read();
    return files;
}

/// No server may use it any more.
pub fn deinit(files: *IdentityFiles) void {
    std.debug.assert(files.held.users == 1);
    files.release(files.held);
    files.* = undefined;
}

/// For the `tls` of `sys.web.Server.Config` and `sys.mcp.Server.Options`. `files` must outlive the
/// server.
pub fn https(files: *IdentityFiles) Https {
    return .{
        .source = .{ .context = files, .renew = renew, .take = take, .give = give },
        .vtable = &Https.default,
    };
}

fn from(context: *const anyopaque) *IdentityFiles {
    return @ptrCast(@alignCast(@constCast(context)));
}

fn take(context: *const anyopaque) *const Identity {
    const files = from(context);
    files.mutex.lockUncancelable(files.io);
    defer files.mutex.unlock(files.io);
    files.held.users += 1;
    return &files.held.identity;
}

fn give(context: *const anyopaque, identity: *const Identity) void {
    const held: *const Held = @alignCast(@fieldParentPtr("identity", identity));
    from(context).release(@constCast(held));
}

fn release(files: *IdentityFiles, held: *Held) void {
    {
        files.mutex.lockUncancelable(files.io);
        defer files.mutex.unlock(files.io);
        held.users -= 1;
        if (held.users > 0) return;
    }
    held.identity.deinit();
    files.gpa.destroy(held);
}

/// Reads the files again, if it is time to look and they have changed.
fn renew(context: *const anyopaque) Io.Cancelable!void {
    const files = from(context);
    {
        files.mutex.lockUncancelable(files.io);
        defer files.mutex.unlock(files.io);
        const now = Io.Clock.awake.now(files.io);
        if (files.is_looking or
            files.looked.durationTo(now).nanoseconds < files.every.nanoseconds) return;
        files.is_looking = true;
        files.looked = now;
    }
    defer {
        files.mutex.lockUncancelable(files.io);
        defer files.mutex.unlock(files.io);
        files.is_looking = false;
    }
    if (files.replace()) |is_new| {
        files.failed = null;
        if (is_new) if (files.report) |r| r.changed(r.context, null);
    } else |err| {
        if (err == error.Canceled) return error.Canceled;
        if (files.failed) |before| if (before == err) return;
        files.failed = err;
        if (files.report) |r| r.changed(r.context, err);
    }
}

/// Whether there was something new.
fn replace(files: *IdentityFiles) LoadError!bool {
    const found = try files.stamps();
    if (std.meta.eql(found, files.seen)) return false;
    const new = try files.read();
    files.seen = found;
    const old = old: {
        files.mutex.lockUncancelable(files.io);
        defer files.mutex.unlock(files.io);
        defer files.held = new;
        break :old files.held;
    };
    files.release(old);
    return true;
}

fn stamps(files: *const IdentityFiles) Io.Dir.StatFileError![2]Stamp {
    var found: [2]Stamp = undefined;
    for (&found, [_][]const u8{ files.certificate_path, files.key_path }) |*one, path| {
        const stat = try files.dir.statFile(files.io, path, .{});
        one.* = .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime };
    }
    return found;
}

fn read(files: *const IdentityFiles) LoadError!*Held {
    const held = try files.gpa.create(Held);
    errdefer files.gpa.destroy(held);
    held.* = .{ .identity = try .load(
        files.gpa,
        files.io,
        files.dir,
        files.certificate_path,
        files.key_path,
    ) };
    return held;
}
