//! Must not compile: a model whose `update` returns nothing.

const std = @import("std");
const tui = @import("tui");

const Model = struct {
    pub fn update(_: *Model, _: tui.Msg) void {}
    pub fn view(_: *const Model, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("x");
    }
};

comptime {
    _ = tui.Program(Model);
}
