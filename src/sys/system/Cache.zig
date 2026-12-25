//! Values worth keeping between runs, under keys, in a directory of their own: what a slow
//! command printed, so that shell completion can offer it at once, or an answer from an API.
//!
//! ```zig
//! var cache = try sys.Cache.open(io, .cwd(), cache_path, .{}); // `sys.dirs` knows the place
//! defer cache.close(io);
//! if (try cache.get(io, arena, "branches", .{ .fresh_for = .fromSeconds(60) })) |entry|
//!     return entry.value;
//! const value = try slow();
//! cache.put(io, gpa, "branches", value) catch {}; // a cache that cannot be written is no failure
//! ```
//!
//! - An entry is one file, named by a hash of its key and written atomically
//!   (`files.writeAtomic`), so processes share a cache without locks: a reader sees the old
//!   value or the new. The last writer wins.
//! - One that is damaged, cut short, or unreadable is not found, like one that is too old.
//! - `put` deletes the oldest entries once they are larger than `Options.max_bytes` together.
//! - **Stale while refreshing:** with `Age.stale_for`, an entry a little too old is still
//!   returned, and `Entry.refresh` asks one caller (of any process) to replace it. The cache
//!   starts nothing itself: the caller refreshes it when it can, or starts something that does.
//!
//! What a value depends on belongs in its key: the repository, the arguments, the program's
//! version when its format may change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const files = @import("files.zig");

const Cache = @This();

dir: Io.Dir,
options: Options,

pub const Options = struct {
    /// How large the entries may be together, before `put` deletes the oldest. A value larger
    /// than this is not kept.
    max_bytes: u64 = 16 << 20,
};

pub const OpenError = Io.Dir.CreateDirPathOpenError;

/// Opens the cache at `sub_path` under `parent`, creating the directory (for its user alone,
/// on POSIX) when there is none. It should hold nothing else; files that are not the cache's
/// are left alone.
pub fn open(io: Io, parent: Io.Dir, sub_path: []const u8, options: Options) OpenError!Cache {
    // Opened anew for listing: on a WSL share, Windows lists the parent through the handle
    // that created the directory.
    const made = try parent.createDirPathOpen(io, sub_path, .{ .permissions = files.private_dir });
    made.close(io);
    const dir = try parent.openDir(io, sub_path, .{ .iterate = true });
    return .{ .dir = dir, .options = options };
}

pub fn close(cache: *Cache, io: Io) void {
    cache.dir.close(io);
    cache.* = undefined;
}

/// How old an entry may be.
pub const Age = struct {
    /// Younger than this, it is returned as it is.
    fresh_for: Io.Duration,
    /// For this long after that, it is returned too, and someone is asked to refresh it.
    stale_for: Io.Duration = .zero,
};

pub const Entry = struct {
    /// Owned by the caller.
    value: []u8,
    /// How long ago it was put there.
    age: Io.Duration,
    /// It is stale, and this caller is the one to `put` a new value. Whoever asks in the
    /// next `claim_time` is not asked to, unless the value was replaced or removed.
    refresh: bool,
};

/// How long a caller that was asked to refresh an entry has to do it before another is asked.
pub const claim_time: Io.Duration = .fromSeconds(30);

/// The entry for `key`, or null when there is none, or none that is young enough and whole.
pub fn get(cache: Cache, io: Io, gpa: Allocator, key: []const u8, age: Age) error{
    OutOfMemory,
    Canceled,
}!?Entry {
    return cache.getAt(io, gpa, key, age, Io.Clock.real.now(io));
}

fn getAt(
    cache: Cache,
    io: Io,
    gpa: Allocator,
    key: []const u8,
    age: Age,
    now: Io.Timestamp,
) error{ OutOfMemory, Canceled }!?Entry {
    const names: Names = .of(key);
    const limit: Io.Limit = .limited64(cache.options.max_bytes +| header_len);
    const read_limit = files.inclusiveLimit(limit);
    const read = cache.dir.readFileAlloc(io, &names.entry, gpa, read_limit);
    const bytes = read catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return null,
    };
    errdefer gpa.free(bytes);
    const found = decode(bytes, key) orelse {
        gpa.free(bytes);
        return null;
    };
    const old = found.written.durationTo(now).nanoseconds;
    // One from the future was written before the clock was set back: its age is unknown.
    if (old < 0 or old >= age.fresh_for.nanoseconds +| age.stale_for.nanoseconds) {
        gpa.free(bytes);
        return null;
    }
    const stale = old >= age.fresh_for.nanoseconds;
    const refresh = stale and try cache.claim(io, &names, now);
    const value_len = found.value.len;
    std.mem.copyForwards(u8, bytes[0..value_len], found.value);
    const value = try gpa.realloc(bytes, value_len);
    return .{ .value = value, .age = .fromNanoseconds(old), .refresh = refresh };
}

/// Whether this caller is the one to refresh an entry. Two that find the same claim expired
/// at the same moment may both be; that costs one refresh too many.
fn claim(cache: Cache, io: Io, names: *const Names, now: Io.Timestamp) Io.Cancelable!bool {
    if (cache.dir.statFile(io, &names.claim, .{})) |stat| {
        const age = stat.mtime.durationTo(now).nanoseconds;
        if (age >= 0 and age < claim_time.nanoseconds) return false;
        cache.dir.deleteFile(io, &names.claim) catch |err| if (err == error.Canceled)
            return error.Canceled;
    } else |err| if (err == error.Canceled) return error.Canceled;
    var file = cache.dir.createFile(io, &names.claim, .{
        .exclusive = true,
        .permissions = files.private_file,
    }) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        // Claimed by another in between; or the directory cannot be written, nor the entry.
        else => false,
    };
    file.close(io);
    return true;
}

pub const PutError = files.AtomicWriteError || error{TooLarge} || Allocator.Error;

/// Keeps `value` under `key`, in place of what was there. Any error can be ignored: the cache
/// is then as it was (or too large until the next `put`).
pub fn put(cache: Cache, io: Io, gpa: Allocator, key: []const u8, value: []const u8) PutError!void {
    return cache.putAt(io, gpa, key, value, Io.Clock.real.now(io));
}

fn putAt(
    cache: Cache,
    io: Io,
    gpa: Allocator,
    key: []const u8,
    value: []const u8,
    now: Io.Timestamp,
) PutError!void {
    if (value.len +| header_len > cache.options.max_bytes) return error.TooLarge;
    const names: Names = .of(key);
    const buffer = try gpa.alloc(u8, header_len + value.len);
    defer gpa.free(buffer);
    const bytes = encode(buffer, key, value, now);
    // Not synced: after a crash an entry may be damaged, and then it is not found.
    try files.writeAtomic(io, cache.dir, &names.entry, bytes, .{
        .permissions = files.private_file,
        .sync = false,
    });
    try deleteIfThere(cache.dir, io, &names.claim);
    try cache.evict(io, gpa, &names.entry);
}

/// Forgets `key`.
pub fn remove(cache: Cache, io: Io, key: []const u8) Io.Dir.DeleteFileError!void {
    const names: Names = .of(key);
    cache.dir.deleteFile(io, &names.entry) catch |err| if (err != error.FileNotFound) return err;
    try deleteIfThere(cache.dir, io, &names.claim);
}

/// Forgets everything.
pub fn clear(cache: Cache, io: Io) (Io.Dir.Iterator.Error || Io.Cancelable)!void {
    var it = cache.dir.iterate();
    while (try it.next(io)) |file| {
        if (isOurs(file.name)) try deleteIfThere(cache.dir, io, file.name);
    }
}

/// Deletes a file; one that is gone, or that another process holds open, is left at that.
fn deleteIfThere(dir: Io.Dir, io: Io, name: []const u8) Io.Cancelable!void {
    dir.deleteFile(io, name) catch |err| if (err == error.Canceled) return error.Canceled;
}

/// Deletes the entries written first until the rest fit in `max_bytes`; never `keep`. Files
/// other processes delete meanwhile are passed over.
fn evict(
    cache: Cache,
    io: Io,
    gpa: Allocator,
    keep: []const u8,
) (Allocator.Error || Io.Cancelable)!void {
    const File = struct {
        name: [Names.len]u8,
        size: u64,
        written: Io.Timestamp,

        fn older(_: void, a: @This(), b: @This()) bool {
            return a.written.nanoseconds < b.written.nanoseconds;
        }
    };
    var found: std.ArrayList(File) = .empty;
    defer found.deinit(gpa);
    var total: u64 = 0;
    var it = cache.dir.iterate();
    while (it.next(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    }) |entry| {
        if (!isOurs(entry.name)) continue;
        const stat = cache.dir.statFile(io, entry.name, .{}) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            continue;
        };
        total += stat.size;
        if (std.mem.eql(u8, entry.name, keep)) continue;
        const name = entry.name[0..Names.len].*;
        try found.append(gpa, .{ .name = name, .size = stat.size, .written = stat.mtime });
    }
    if (total <= cache.options.max_bytes) return;
    std.mem.sortUnstable(File, found.items, {}, File.older);
    for (found.items) |*file| {
        if (total <= cache.options.max_bytes) return;
        try deleteIfThere(cache.dir, io, &file.name);
        total -= file.size;
    }
}

/// The files of a key: the first 16 bytes of its SHA-256 in hex, and what they are.
const Names = struct {
    entry: [len]u8,
    claim: [len]u8,

    const len = 32 + suffix_len;
    const suffix_len = ".entry".len;

    fn of(key: []const u8) Names {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(key, &digest, .{});
        const hex = std.fmt.bytesToHex(digest[0..16], .lower);
        return .{ .entry = hex ++ ".entry".*, .claim = hex ++ ".claim".* };
    }
};

fn isOurs(name: []const u8) bool {
    if (name.len != Names.len) return false;
    for (name[0..32]) |c| if (!std.ascii.isHex(c)) return false;
    const suffix = name[32..];
    return std.mem.eql(u8, suffix, ".entry") or std.mem.eql(u8, suffix, ".claim");
}

// An entry's file: the magic bytes, a checksum of the rest and of the key, the time it was
// written (nanoseconds since 1970, little-endian), and the value.

const magic = "trmcach1";
const checksum_len = 16;
const time_len = 8;
const header_len = magic.len + checksum_len + time_len;

fn checksum(key: []const u8, rest: []const u8) [checksum_len]u8 {
    var hash: Sha256 = .init(.{});
    hash.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, key.len)));
    hash.update(key);
    hash.update(rest);
    return hash.finalResult()[0..checksum_len].*;
}

/// Writes an entry's file into `buffer`, which must have room for it.
pub fn encode(buffer: []u8, key: []const u8, value: []const u8, now: Io.Timestamp) []u8 {
    const out = buffer[0 .. header_len + value.len];
    out[0..magic.len].* = magic.*;
    const rest = out[magic.len + checksum_len ..];
    const time = std.math.lossyCast(i64, now.nanoseconds);
    std.mem.writeInt(i64, rest[0..time_len], time, .little);
    @memcpy(rest[time_len..], value);
    out[magic.len..][0..checksum_len].* = checksum(key, rest);
    return out;
}

const Decoded = struct { written: Io.Timestamp, value: []u8 };

/// Reads an entry's file; null when it is not a whole one for `key`.
pub fn decode(bytes: []u8, key: []const u8) ?Decoded {
    if (bytes.len < header_len or !std.mem.startsWith(u8, bytes, magic)) return null;
    const rest = bytes[magic.len + checksum_len ..];
    const sum = checksum(key, rest);
    if (!std.mem.eql(u8, bytes[magic.len..][0..checksum_len], &sum)) return null;
    return .{
        .written = .fromNanoseconds(std.mem.readInt(i64, rest[0..time_len], .little)),
        .value = rest[time_len..],
    };
}

const testing = std.testing;

const minute: Io.Duration = .fromSeconds(60);

fn at(seconds: i64) Io.Timestamp {
    return .fromNanoseconds(@as(i96, 1_700_000_000 + seconds) * std.time.ns_per_s);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    cache: Cache,

    fn init(options: Options) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .cache = try .open(testing.io, tmp.dir, "a/cache", options) };
    }

    fn deinit(f: *Fixture) void {
        f.cache.close(testing.io);
        f.tmp.cleanup();
    }

    /// Puts `value` as of `at(when)`.
    fn put(f: *Fixture, key: []const u8, value: []const u8, when: i64) !void {
        try f.cache.putAt(testing.io, testing.allocator, key, value, at(when));
    }

    fn expect(f: *Fixture, key: []const u8, wanted: ?[]const u8, when: i64) !void {
        const age: Age = .{ .fresh_for = minute };
        const entry = try f.cache.getAt(testing.io, testing.allocator, key, age, at(when)) orelse
            return testing.expectEqual(null, wanted);
        defer testing.allocator.free(entry.value);
        try testing.expectEqualStrings(wanted.?, entry.value);
    }
};

test "a value is found until it is too old, replaced, removed, and cleared" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const io = testing.io;
    try f.expect("k", null, 0);
    try f.put("k", "one", 0);
    try f.put("other/../key \n", "", 0);
    try f.expect("k", "one", 0);
    try f.expect("k", "one", 59);
    try f.expect("k", null, 60);
    try f.expect("k", null, -1); // the clock was set back
    try f.expect("other/../key \n", "", 1);
    try f.put("k", "two", 60);
    try f.expect("k", "two", 60);
    try f.cache.remove(io, "k");
    try f.cache.remove(io, "k");
    try f.expect("k", null, 60);
    try f.cache.dir.writeFile(io, .{ .sub_path = "not-ours", .data = "x" });
    try f.cache.clear(io);
    try f.expect("other/../key \n", null, 1);
    _ = try f.cache.dir.statFile(io, "not-ours", .{});
}

test "one caller is asked to refresh a stale value" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    const age: Age = .{ .fresh_for = minute, .stale_for = .fromSeconds(600) };
    // The claim's file has the time of the system's clock, so these are relative to that.
    const now = Io.Clock.real.now(io);
    try f.cache.putAt(io, gpa, "k", "old", now.subDuration(.fromSeconds(120)));
    for ([_]bool{ true, false, false }) |refresh| {
        const entry = (try f.cache.get(io, gpa, "k", age)).?;
        defer gpa.free(entry.value);
        try testing.expectEqualStrings("old", entry.value);
        try testing.expectEqual(refresh, entry.refresh);
        try testing.expect(entry.age.nanoseconds >= 2 * minute.nanoseconds);
    }
    // Whoever was asked did not do it: the next is, half a minute later.
    const later = now.addDuration(.fromSeconds(40));
    const again = (try f.cache.getAt(io, gpa, "k", age, later)).?;
    defer gpa.free(again.value);
    try testing.expect(again.refresh);
    // A new value ends the claim, and is fresh.
    try f.cache.putAt(io, gpa, "k", "new", now.subDuration(.fromSeconds(61)));
    const new = (try f.cache.get(io, gpa, "k", age)).?;
    defer gpa.free(new.value);
    try testing.expect(new.refresh);
    const too_late = now.addDuration(.fromSeconds(600));
    try testing.expectEqual(null, try f.cache.getAt(io, gpa, "k", age, too_late));
}

test "a damaged entry is not found" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const io = testing.io;
    try f.put("k", "value", 0);
    const name = Names.of("k").entry;
    var buffer: [128]u8 = undefined;
    const whole = try f.cache.dir.readFile(io, &name, &buffer);
    for (0..whole.len) |n| {
        try f.cache.dir.writeFile(io, .{ .sub_path = &name, .data = whole[0..n] });
        try f.expect("k", null, 0);
        whole[n] ^= 1;
        try f.cache.dir.writeFile(io, .{ .sub_path = &name, .data = whole });
        try f.expect("k", null, 0);
        whole[n] ^= 1;
    }
    // Another key's file under this one's name.
    try f.cache.dir.writeFile(io, .{ .sub_path = &Names.of("j").entry, .data = whole });
    try f.expect("j", null, 0);
    try f.cache.dir.writeFile(io, .{ .sub_path = &name, .data = whole });
    try f.expect("k", "value", 0);
}

test "the oldest entries make room" {
    var f: Fixture = try .init(.{ .max_bytes = 3 * (header_len + 10) });
    defer f.deinit();
    const io = testing.io;
    try testing.expectError(error.TooLarge, f.put("big", &@as([200]u8, @splat('x')), 0));
    for ([_][]const u8{ "a", "b", "c", "d" }) |key| {
        try f.put(key, "0123456789", 0);
        // Apart on file systems with coarse times.
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    try f.expect("a", null, 0);
    for ([_][]const u8{ "b", "c", "d" }) |key| try f.expect(key, "0123456789", 0);
}

test "tasks that read and write one key see whole values" {
    var f: Fixture = try .init(.{});
    defer f.deinit();
    const Task = struct {
        fn run(cache: Cache, letter: u8) !void {
            var value: [4096]u8 = @splat(letter);
            for (0..50) |_| {
                // On Windows, a file being replaced or read can refuse for a moment.
                cache.put(testing.io, testing.allocator, "k", &value) catch |err|
                    if (err == error.Canceled) return err;
                const entry = try cache.get(testing.io, testing.allocator, "k", .{
                    .fresh_for = minute,
                }) orelse continue;
                defer testing.allocator.free(entry.value);
                try testing.expectEqual(value.len, entry.value.len);
                try testing.expect(std.mem.allEqual(u8, entry.value, entry.value[0]));
            }
        }
    };
    var tasks: [4]Io.Future(@typeInfo(@TypeOf(Task.run)).@"fn".return_type.?) = undefined;
    for (&tasks, 'a'..) |*task, letter|
        task.* = testing.io.async(Task.run, .{ f.cache, @as(u8, @intCast(letter)) });
    var failed: ?anyerror = null;
    for (&tasks) |*task| task.await(testing.io) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
}
