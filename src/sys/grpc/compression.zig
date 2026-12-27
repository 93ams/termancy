const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

/// How messages are made smaller. Behind a pointer, so that an app that does not name one has
/// none of it.
pub const Compression = struct {
    /// Its name in `grpc-encoding`.
    name: []const u8,
    compress: *const fn (arena: Allocator, bytes: []const u8) Allocator.Error![]const u8,
    /// No more than `max` bytes are ever made of `bytes`.
    decompress: *const fn (
        arena: Allocator,
        bytes: []const u8,
        max: usize,
    ) DecompressError![]const u8,

    pub const DecompressError = error{ Invalid, TooLarge } || Allocator.Error;
};

/// The one that every server has.
pub const gzip: Compression = .{
    .name = "gzip",
    .compress = struct {
        fn compress(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
            var out: Io.Writer.Allocating = try .initCapacity(arena, 64 + bytes.len / 2);
            const window = try arena.alloc(u8, flate.max_window_len);
            const failed = error.OutOfMemory; // the only way for this writer to fail
            var c = flate.Compress.init(&out.writer, window, .gzip, .default) catch return failed;
            c.writer.writeAll(bytes) catch return failed;
            c.finish() catch return failed;
            return out.written();
        }
    }.compress,
    .decompress = struct {
        fn decompress(
            arena: Allocator,
            bytes: []const u8,
            max: usize,
        ) Compression.DecompressError![]const u8 {
            var in: Io.Reader = .fixed(bytes);
            const window = try arena.alloc(u8, flate.max_window_len);
            var d: flate.Decompress = .init(&in, .gzip, window);
            return d.reader.allocRemaining(arena, .limited(max)) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.StreamTooLong => error.TooLarge,
                error.ReadFailed => error.Invalid,
            };
        }
    }.decompress,
};

test gzip {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const zeros: [100_000]u8 = @splat(0);
    for ([_][]const u8{ "", "a", &zeros }) |bytes| {
        const small = try gzip.compress(arena, bytes);
        try std.testing.expectEqualSlices(u8, bytes, try gzip.decompress(arena, small, bytes.len));
        if (bytes.len > 0) try std.testing.expectError(
            error.TooLarge,
            gzip.decompress(arena, small, bytes.len - 1),
        );
        try std.testing.expectError(
            error.Invalid,
            gzip.decompress(arena, small[0 .. small.len - 9], 1 << 20),
        );
    }
    try std.testing.expectError(error.Invalid, gzip.decompress(arena, "not gzip", 100));
}
