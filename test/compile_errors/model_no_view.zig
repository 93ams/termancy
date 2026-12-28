//! Must not compile: a model with nothing to show.

const tui = @import("tui");

const Model = struct {
    pub fn update(_: *Model, _: tui.Msg) tui.Cmd {
        return .none;
    }
};

comptime {
    _ = tui.Program(Model);
}
