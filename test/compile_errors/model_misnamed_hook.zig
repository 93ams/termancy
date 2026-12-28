//! Must not compile: a model with a function that nothing calls.

const std = @import("std");
const tui = @import("tui");

const Model = struct {
    pub fn update(_: *Model, _: tui.Msg) tui.Cmd {
        return .none;
    }

    pub fn view(_: *const Model, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("x");
    }

    pub fn onStart(_: *Model) tui.Cmd {
        return .none;
    }
};

comptime {
    _ = tui.Program(Model);
}
