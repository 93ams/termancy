//! Must not compile: a model whose `view` returns its text.

const tui = @import("tui");

const Model = struct {
    pub fn update(_: *Model, _: tui.Msg) tui.Cmd {
        return .none;
    }

    pub fn view(_: *const Model) []const u8 {
        return "x";
    }
};

comptime {
    _ = tui.Program(Model);
}
