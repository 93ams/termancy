//! Must not compile: a model with messages of its own that it does not declare.

const std = @import("std");
const tui = @import("tui");

const Model = struct {
    pub fn update(_: *Model, _: tui.Message(u8)) tui.Cmd {
        return .none;
    }

    pub fn view(_: *const Model, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("x");
    }
};

comptime {
    _ = tui.Program(Model);
}
