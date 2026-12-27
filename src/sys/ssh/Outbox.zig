//! What is to go out on a connection, kept until a task of its own has written it, so that
//! sending waits for nobody. The task that reads a connection sends as well: it closes
//! channels, refuses them, and changes keys. If it waited until the other side reads, and the
//! other side did too, both would wait for ever, as soon as much data goes both ways. Those who
//! send data wait for `room` first, so that what is kept stays small.

const Outbox = @This();

const std = @import("std");
const Io = std.Io;

gpa: std.mem.Allocator,
io: Io,
/// Where it goes in the end.
to: *Io.Writer,
/// More than this unwritten ends the connection: the other side asks and asks, and reads no
/// answer.
max: usize = 8 << 20,
/// What waits elsewhere and will come at once: `Transport.held_len`, while keys change.
held: *const std.atomic.Value(usize) = &nothing,
/// Write here.
interface: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

lock: Io.Mutex = .init,
/// Something to write, or an end.
filled: Io.Condition = .init,
/// What there was is being written, or was, or never will be.
taken: Io.Condition = .init,
queue: std.ArrayList(u8) = .empty,
/// Part of it is with the task.
writing: bool = false,
/// A write failed, or there was more than `max`.
failed: bool = false,
/// The connection is over but for a last message.
ended: bool = false,
task: ?Io.Future(void) = null,

const nothing: std.atomic.Value(usize) = .init(0);

/// What `room` lets pile up; as much again may be on its way.
const enough = 256 * 1024;
/// How long `stop` waits for a last message to go.
const parting: Io.Duration = .fromSeconds(1);

pub fn start(o: *Outbox) Io.ConcurrentError!void {
    o.task = try o.io.concurrent(run, .{o});
}

/// Waits until there is room for more data; error.Disconnected once the connection is over.
pub fn room(o: *Outbox) error{ Disconnected, Canceled }!void {
    try o.lock.lock(o.io);
    defer o.lock.unlock(o.io);
    while (!o.failed and !o.ended) {
        if (o.queue.items.len + o.held.load(.acquire) < enough) return;
        try o.taken.wait(o.io, &o.lock);
    }
    return error.Disconnected;
}

/// Lets nobody wait for `room` any more; what is written still goes out.
pub fn end(o: *Outbox) void {
    o.lock.lockUncancelable(o.io);
    defer o.lock.unlock(o.io);
    o.ended = true;
    o.taken.broadcast(o.io);
}

/// Gives what is left a moment to go out, and frees it. Nobody may write any more.
pub fn stop(o: *Outbox) void {
    o.finish();
    if (o.task) |*task| task.cancel(o.io);
    o.queue.deinit(o.gpa);
}

fn finish(o: *Outbox) void {
    if (o.task == null) return;
    // A moment is had even by a task that is being canceled.
    const protection = o.io.swapCancelProtection(.blocked);
    defer _ = o.io.swapCancelProtection(protection);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = parting, .clock = .awake } };
    const deadline = timeout.toDeadline(o.io);
    o.lock.lockUncancelable(o.io);
    defer o.lock.unlock(o.io);
    while (!o.failed and (o.writing or o.queue.items.len > 0))
        o.taken.waitTimeout(o.io, &o.lock, deadline) catch return;
}

fn run(o: *Outbox) void {
    var batch: std.ArrayList(u8) = .empty;
    defer batch.deinit(o.gpa);
    while (o.next(&batch)) {
        o.to.writeAll(batch.items) catch break;
        o.to.flush() catch break;
    }
    o.lock.lockUncancelable(o.io);
    defer o.lock.unlock(o.io);
    o.failed = true;
    o.taken.broadcast(o.io);
}

/// Waits for something to write, into `batch`; false when canceled.
fn next(o: *Outbox, batch: *std.ArrayList(u8)) bool {
    // What a rush left behind is not kept.
    if (batch.capacity > 4 * enough) batch.clearAndFree(o.gpa);
    batch.clearRetainingCapacity();
    o.lock.lockUncancelable(o.io);
    defer o.lock.unlock(o.io);
    o.writing = false;
    o.taken.broadcast(o.io);
    while (o.queue.items.len == 0) o.filled.wait(o.io, &o.lock) catch return false;
    std.mem.swap(std.ArrayList(u8), &o.queue, batch);
    o.writing = true;
    return true;
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const o: *Outbox = @alignCast(@fieldParentPtr("interface", w));
    o.lock.lockUncancelable(o.io);
    defer o.lock.unlock(o.io);
    const n = Io.Writer.countSplat(data, splat);
    if (o.failed) return error.WriteFailed;
    errdefer o.failed = true;
    if (o.queue.items.len + n > o.max) return error.WriteFailed;
    o.queue.ensureUnusedCapacity(o.gpa, n) catch return error.WriteFailed;
    for (data[0 .. data.len - 1]) |bytes| o.queue.appendSliceAssumeCapacity(bytes);
    for (0..splat) |_| o.queue.appendSliceAssumeCapacity(data[data.len - 1]);
    o.filled.signal(o.io);
    return n;
}

const testing = std.testing;

/// Takes nothing until told to.
const Stuck = struct {
    /// Something came.
    asked: Io.Event = .unset,
    go: Io.Event = .unset,
    got: std.ArrayList(u8) = .empty,
    interface: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = take } },

    fn take(w: *Io.Writer, data: []const []const u8, _: usize) Io.Writer.Error!usize {
        const s: *Stuck = @alignCast(@fieldParentPtr("interface", w));
        s.asked.set(testing.io);
        s.go.wait(testing.io) catch return error.WriteFailed;
        s.got.appendSlice(testing.allocator, data[0]) catch return error.WriteFailed;
        return data[0].len;
    }
};

test "writing waits for nobody, `room` does, and what is left goes out at the end" {
    const io = testing.io;
    var to: Stuck = .{};
    defer to.got.deinit(testing.allocator);
    var o: Outbox = .{ .gpa = testing.allocator, .io = io, .to = &to.interface };
    try o.start();
    defer o.stop();
    var block: [enough]u8 = @splat('a');
    try o.room();
    try o.interface.writeAll(&block);
    try to.asked.wait(io);
    block = @splat('b');
    try o.interface.writeAll(&block);
    var waiting = try io.concurrent(room, .{&o});
    try testing.expectError(error.Canceled, waiting.cancel(io));
    // What is held while keys change counts too: it comes all at once.
    var held: std.atomic.Value(usize) = .init(enough);
    var changing: Outbox = .{ .gpa = o.gpa, .io = io, .to = o.to, .held = &held };
    waiting = try io.concurrent(room, .{&changing});
    try testing.expectError(error.Canceled, waiting.cancel(io));
    held.store(0, .release);
    try changing.room();
    waiting = try io.concurrent(room, .{&o});
    to.go.set(io);
    try waiting.await(io);
    try o.interface.writeAll("bye");
    o.end();
    try testing.expectError(error.Disconnected, o.room());
    o.finish();
    try testing.expectEqual(2 * enough + 3, to.got.items.len);
    try testing.expectEqualStrings("bbye", to.got.items[2 * enough - 1 ..]);
}

test "the other side reads nothing: too much is refused, and the end does not wait long" {
    var to: Stuck = .{};
    var o: Outbox = .{ .gpa = testing.allocator, .io = testing.io, .to = &to.interface, .max = 9 };
    try o.start();
    defer o.stop();
    try o.interface.writeAll("12345");
    while (o.interface.writeAll("67890")) |_| {} else |_| {}
    try testing.expectError(error.Disconnected, o.room());
}
