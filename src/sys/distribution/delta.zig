//! Binary patches from one version of a file to the next, for updates that download only
//! what changed: `diff` makes one, `apply` rebuilds the new file from the old one and the
//! patch.
//!
//! The matching is rsync's: every aligned block of the old file is indexed by a rolling
//! hash, the new file is scanned a byte at a time, and a block found in both is grown as
//! far as the bytes agree, both ways, then on past bytes that differ while most agree
//! (bsdiff's idea). Such a stretch is copied from the old file with a difference added to
//! each byte, mostly zero; the rest is carried in the patch. Copies near the previous one
//! are common in executables, so a copy's offset is written relative to where the last one
//! ended.
//!
//! A patch is a header, then a gzip stream of operations:
//!
//! | bytes | |
//! |---|---|
//! | 8 | `TMDELTA1` |
//! | 8, 32 | the old file's length (little-endian) and SHA-256 |
//! | 8, 32 | the new file's length and SHA-256 |
//! | rest | gzip: the operations below, then `0x00` |
//!
//! - `0x01` copy: the offset's change (zigzag LEB128), the length (LEB128), and a byte to
//!   add to each byte copied.
//! - `0x02` add: the length (LEB128), then the bytes.
//!
//! `apply` takes untrusted patches: it refuses one for another old file, never writes past
//! the declared length (which must be within its limit), reads every copy inside the old
//! file, and checks the result's length and hash. A patch's signature, if any, is checked
//! by the caller before `apply`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const flate = std.compress.flate;

pub const magic = "TMDELTA1";
pub const header_len = magic.len + 2 * (8 + Sha256.digest_length);

/// The bytes of the old file that make an index entry. Measured on two ReleaseSafe builds
/// of termancy for x86_64 Linux, three features apart (30 MB each, 8.4 MB as .tar.gz):
/// 8 bytes, with `grow` giving up 256 bytes past its best, made a 3.05 MB patch; 16 made
/// 3.29 MB, 32 made 3.75 MB, and giving up after 64 bytes cost 10% more.
pub const block_len = 8;

const op_end = 0;
const op_copy = 1;
const op_add = 2;

/// The fields of a patch's header.
pub const Header = struct {
    old_len: u64,
    old_sha256: [Sha256.digest_length]u8,
    new_len: u64,
    new_sha256: [Sha256.digest_length]u8,

    pub fn parse(patch: []const u8) error{NotAPatch}!Header {
        if (patch.len < header_len or !std.mem.eql(u8, patch[0..magic.len], magic))
            return error.NotAPatch;
        var at: usize = magic.len;
        var h: Header = undefined;
        h.old_len = std.mem.readInt(u64, patch[at..][0..8], .little);
        at += 8;
        h.old_sha256 = patch[at..][0..32].*;
        at += 32;
        h.new_len = std.mem.readInt(u64, patch[at..][0..8], .little);
        at += 8;
        h.new_sha256 = patch[at..][0..32].*;
        return h;
    }
};

/// A patch that rebuilds `new` from `old`. Caller owns it.
pub fn diff(gpa: Allocator, old: []const u8, new: []const u8) Allocator.Error![]u8 {
    var ops: Io.Writer.Allocating = .init(gpa);
    defer ops.deinit();
    try writeOps(gpa, &ops.writer, old, new);

    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll(magic) catch return error.OutOfMemory;
    for ([_][]const u8{ old, new }) |file| {
        w.writeInt(u64, file.len, .little) catch return error.OutOfMemory;
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(file, &digest, .{});
        w.writeAll(&digest) catch return error.OutOfMemory;
    }
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);
    compress.* = flate.Compress.init(w, window, .gzip, .best) catch return error.OutOfMemory;
    compress.writer.writeAll(ops.written()) catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeOps(gpa: Allocator, w: *Io.Writer, old: []const u8, new: []const u8) Allocator.Error!void {
    var index: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer index.deinit(gpa);
    // shortcut: offsets are u32, so an old file must be under 4 GiB; widen them for more.
    std.debug.assert(old.len < std.math.maxInt(u32));
    try index.ensureTotalCapacity(gpa, @intCast(old.len / block_len + 1));
    var at: usize = 0;
    while (at + block_len <= old.len) : (at += block_len) {
        const entry = index.getOrPutAssumeCapacity(hashOf(old[at..][0..block_len]));
        if (!entry.found_existing) entry.value_ptr.* = @intCast(at);
    }

    var e: Encoder = .{ .w = w };
    var literal: usize = 0; // where the bytes not yet written start
    var i: usize = 0;
    var hash: u32 = if (new.len >= block_len) hashOf(new[0..block_len]) else 0;
    while (i + block_len <= new.len) {
        const found: ?usize = if (index.get(hash)) |off| found: {
            const o: usize = off;
            break :found if (std.mem.eql(u8, old[o..][0..block_len], new[i..][0..block_len]))
                o
            else
                null;
        } else null;
        if (found) |start| {
            var o = start;
            var n = i;
            while (n > literal and o > 0 and old[o - 1] == new[n - 1]) {
                o -= 1;
                n -= 1;
            }
            var end = i + block_len;
            while (end < new.len and o + (end - n) < old.len and old[o + (end - n)] == new[end])
                end += 1;
            end = n + grow(old[o..], new[n..], end - n);
            try e.add(new[literal..n]);
            try e.copy(o, old[o..][0 .. end - n], new[n..end]);
            literal = end;
            i = end;
            if (i + block_len <= new.len) hash = hashOf(new[i..][0..block_len]);
            continue;
        }
        if (i + block_len < new.len) hash = roll(hash, new[i], new[i + block_len]);
        i += 1;
    }
    try e.add(new[literal..]);
    e.w.writeByte(op_end) catch return error.OutOfMemory;
}

/// How far a match that agrees for `exact` bytes is worth carrying on, as bsdiff does:
/// past bytes that differ, as long as more of them agree than not (in an executable, code
/// that moved differs only in the addresses inside it). Gives up 256 bytes after the
/// best point.
fn grow(old: []const u8, new: []const u8, exact: usize) usize {
    var best = exact;
    var score: isize = 0;
    var best_score: isize = 0;
    var k = exact;
    while (k < old.len and k < new.len and k - best < 256) : (k += 1) {
        score += if (old[k] == new[k]) 1 else -1;
        if (score > best_score) {
            best_score = score;
            best = k + 1;
        }
    }
    return best;
}

const base: u32 = 0x01000193;
/// `base` to the power `block_len`, which takes the leaving byte out of the hash.
const base_out: u32 = blk: {
    var p: u32 = 1;
    for (0..block_len) |_| p *%= base;
    break :blk p;
};

fn hashOf(block: *const [block_len]u8) u32 {
    var h: u32 = 0;
    for (block) |byte| h = h *% base +% byte;
    return h;
}

fn roll(hash: u32, out: u8, in: u8) u32 {
    return hash *% base +% in -% base_out *% out;
}

const Encoder = struct {
    w: *Io.Writer,
    /// Where the last copy ended in the old file.
    last: usize = 0,

    fn add(e: *Encoder, bytes: []const u8) Allocator.Error!void {
        // Lengths up to 2^32 - 1 keep `apply` on u32 sizes everywhere.
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, std.math.maxInt(u32));
            e.w.writeByte(op_add) catch return error.OutOfMemory;
            e.w.writeUleb128(n) catch return error.OutOfMemory;
            e.w.writeAll(rest[0..n]) catch return error.OutOfMemory;
            rest = rest[n..];
        }
    }

    /// `old`, which starts at `offset` in the old file, made into `new` by adding a byte
    /// to each of its bytes (mostly zeros, which compress to next to nothing).
    fn copy(e: *Encoder, offset: usize, old: []const u8, new: []const u8) Allocator.Error!void {
        const change = @as(i64, @intCast(offset)) - @as(i64, @intCast(e.last));
        e.w.writeByte(op_copy) catch return error.OutOfMemory;
        e.w.writeUleb128(zigzag(change)) catch return error.OutOfMemory;
        e.w.writeUleb128(new.len) catch return error.OutOfMemory;
        for (old, new) |a, b| e.w.writeByte(b -% a) catch return error.OutOfMemory;
        e.last = offset + new.len;
    }
};

fn zigzag(v: i64) u64 {
    return @bitCast((v << 1) ^ (v >> 63));
}

fn unzigzag(v: u64) i64 {
    return @as(i64, @bitCast(v >> 1)) ^ -@as(i64, @bitCast(v & 1));
}

pub const ApplyError = error{
    /// Not a patch, or one damaged past reading.
    NotAPatch,
    /// The patch is for another old file.
    OldMismatch,
    /// The patch would make a file longer than the limit.
    TooLarge,
    /// The patch's operations do not make the file its header describes.
    Corrupt,
} || Allocator.Error;

/// The new file, from `old` and `patch`; at most `limit` bytes. Caller owns it.
pub fn apply(gpa: Allocator, old: []const u8, patch: []const u8, limit: usize) ApplyError![]u8 {
    const h = try Header.parse(patch);
    if (h.old_len != old.len) return error.OldMismatch;
    var old_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(old, &old_digest, .{});
    if (!std.mem.eql(u8, &old_digest, &h.old_sha256)) return error.OldMismatch;
    if (h.new_len > limit) return error.TooLarge;
    const out = try gpa.alloc(u8, @intCast(h.new_len));
    errdefer gpa.free(out);

    var input: Io.Reader = .fixed(patch[header_len..]);
    var window: [flate.max_window_len]u8 = undefined;
    var gzip: flate.Decompress = .init(&input, .gzip, &window);
    const r = &gzip.reader;
    var len: usize = 0;
    var last: usize = 0;
    while (true) {
        const op = r.takeByte() catch return error.Corrupt;
        switch (op) {
            op_end => break,
            op_add => {
                const n = try size(r, out.len - len);
                r.readSliceAll(out[len..][0..n]) catch return error.Corrupt;
                len += n;
            },
            op_copy => {
                const change = unzigzag(r.takeLeb128(u64) catch return error.Corrupt);
                const n = try size(r, out.len - len);
                const from = std.math.add(i64, @intCast(last), change) catch
                    return error.Corrupt;
                if (from < 0 or from > old.len or n > old.len - @as(usize, @intCast(from)))
                    return error.Corrupt;
                const start: usize = @intCast(from);
                const made = out[len..][0..n];
                r.readSliceAll(made) catch return error.Corrupt;
                for (made, old[start..][0..n]) |*b, a| b.* +%= a;
                len += n;
                last = start + n;
            },
            else => return error.Corrupt,
        }
    }
    if (len != out.len) return error.Corrupt;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(out, &digest, .{});
    if (!std.mem.eql(u8, &digest, &h.new_sha256)) return error.Corrupt;
    return out;
}

/// An operation's length: at least 1, so every operation makes progress, and at most `room`.
fn size(r: *Io.Reader, room: usize) error{Corrupt}!usize {
    const n = r.takeLeb128(u32) catch return error.Corrupt;
    if (n == 0 or n > room) return error.Corrupt;
    return n;
}

const testing = std.testing;

fn roundTrip(old: []const u8, new: []const u8) !usize {
    const patch = try diff(testing.allocator, old, new);
    defer testing.allocator.free(patch);
    const got = try apply(testing.allocator, old, patch, new.len);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, new, got);
    return patch.len;
}

test "round trips: empty, identical, edits, moves, and files shorter than a block" {
    _ = try roundTrip("", "");
    _ = try roundTrip("abc", "");
    _ = try roundTrip("", "abc");
    _ = try roundTrip("short", "shorter");
    var old: [4096]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(&old);
    // The same file is a copy and next to nothing else.
    try testing.expect(try roundTrip(&old, &old) < header_len + 64);
    // A byte changed, a run inserted, the halves swapped.
    var edited = old;
    edited[1000] ^= 0xff;
    try testing.expect(try roundTrip(&old, &edited) < header_len + 96);
    const inserted = old[0..2000] ++ "inserted here" ++ old[2000..];
    _ = try roundTrip(&old, inserted);
    const swapped = old[2048..] ++ old[0..2048];
    try testing.expect(try roundTrip(&old, swapped) < header_len + 96);
}

test "round trips of random files, related and not" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    for (0..40) |_| {
        const old = try testing.allocator.alloc(u8, random.uintLessThan(usize, 20_000));
        defer testing.allocator.free(old);
        // Few distinct bytes, so short false matches happen too.
        for (old) |*b| b.* = random.uintLessThan(u8, 4);
        var new: std.ArrayList(u8) = .empty;
        defer new.deinit(testing.allocator);
        while (new.items.len < 20_000 and random.uintLessThan(u8, 8) != 0) {
            if (old.len > 0 and random.boolean()) {
                const from = random.uintLessThan(usize, old.len);
                const n = random.uintLessThan(usize, old.len - from + 1);
                try new.appendSlice(testing.allocator, old[from..][0..n]);
            } else {
                for (0..random.uintLessThan(usize, 300)) |_|
                    try new.append(testing.allocator, random.int(u8));
            }
        }
        _ = try roundTrip(old, new.items);
    }
}

test "apply refuses another old file, a damaged patch, and one past the limit" {
    const gpa = testing.allocator;
    var old: [3000]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(&old);
    const new = old[100..] ++ "tail";
    const patch = try diff(gpa, &old, new);
    defer gpa.free(patch);
    var other = old;
    other[5] ^= 1;
    try testing.expectError(error.OldMismatch, apply(gpa, &other, patch, 1 << 20));
    try testing.expectError(error.OldMismatch, apply(gpa, old[1..], patch, 1 << 20));
    try testing.expectError(error.TooLarge, apply(gpa, &old, patch, new.len - 1));
    try testing.expectError(error.NotAPatch, apply(gpa, &old, patch[0..10], 1 << 20));
    // Every byte of the body flipped in turn: refused, never a wrong file.
    const copy = try gpa.dupe(u8, patch);
    defer gpa.free(copy);
    for (header_len..copy.len) |at| {
        copy[at] ^= 0x41;
        defer copy[at] ^= 0x41;
        if (apply(gpa, &old, copy, 1 << 20)) |got| {
            defer gpa.free(got);
            try testing.expectEqualSlices(u8, new, got);
        } else |err| switch (err) {
            error.Corrupt => {},
            else => return err,
        }
    }
    // A header naming the right files, with operations copying past the old file's end.
    var forged: Io.Writer.Allocating = .init(gpa);
    defer forged.deinit();
    try forged.writer.writeAll(patch[0..header_len]);
    var window: [flate.max_window_len]u8 = undefined;
    var compress = try flate.Compress.init(&forged.writer, &window, .gzip, .fastest);
    try compress.writer.writeAll(&.{ op_copy, 0xf0, 0x2e, 0xff, 0x0f, op_end });
    try compress.finish();
    try testing.expectError(error.Corrupt, apply(gpa, &old, forged.written(), 1 << 20));
}

test zigzag {
    for ([_]i64{ 0, 1, -1, 1234567, -1234567, std.math.maxInt(i64), std.math.minInt(i64) }) |v|
        try testing.expectEqual(v, unzigzag(zigzag(v)));
}
