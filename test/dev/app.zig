//! The program that `test/dev/check.zig` edits while `termancy tui dev` runs it: a counter
//! that keeps its count in the file named by its argument.

const std = @import("std");
const tui = @import("tui");

const greeting = "version one";

const Counter = struct {
    io: std.Io,
    count: usize = 0,
    size: tui.Size = .{ .width = 0, .height = 0 },
    crash: bool = false,

    pub fn update(c: *Counter, msg: tui.Msg) tui.Cmd {
        switch (msg) {
            .key => |key| {
                if (key.matches("+")) c.count += 1;
                if (key.matches("q")) return .quit;
                // Stuck: it reads nothing more.
                if (key.matches("s")) while (true) c.io.sleep(.fromSeconds(1), .awake) catch {};
                if (key.matches("x")) {
                    c.crash = true;
                    return .quit;
                }
            },
            .resize => |size| c.size = .{ .width = size.width, .height = size.height },
            else => {},
        }
        return .none;
    }

    pub fn view(c: *const Counter, w: *std.Io.Writer) !void {
        try w.print("{s}\ncount {d}\n{d}x{d}", .{
            greeting, c.count, c.size.width, c.size.height,
        });
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const Saved = struct { count: usize = 0 };
    const saved = tui.state.load(Saved, init.io, arena, args[1]) orelse Saved{};
    var counter: Counter = .{ .io = init.io, .count = saved.count };
    _ = try tui.run(init.gpa, init.io, &counter, .{
        .environ = init.environ_map,
        .program = .{ .alt_screen = true, .mouse = true },
    });
    try tui.state.save(init.io, args[1], Saved{ .count = counter.count });
    return if (counter.crash) 3 else 0;
}
