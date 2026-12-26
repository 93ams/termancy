//! The preview of a component (`termancy tui dev <component>`), which writes this file again
//! each time: the component on the sample data of `termancy ui demo`. What it keeps with
//! `saveState` goes from one build of it to the next, through the file named by the argument.

const std = @import("std");
const tui = @import("tui");
const component = @import("component");
const demos = @import("demos");
const name = @import("options").name;

pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, ra: ?usize) noreturn {
        tui.Terminal.restoreOnPanic();
        std.debug.defaultPanic(message, ra);
    }
}.panic);

const Stage = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    comptime still: bool = false,
    state_path: []const u8,
    interrupted: bool = false,

    pub fn say(_: *Stage, text: []const u8) !void {
        std.debug.print("{s}\n", .{text});
    }

    pub fn result(_: *Stage, text: []const u8) !void {
        std.debug.print("{s}\n", .{text});
    }

    pub fn show(s: *Stage, comptime Model: type, model: *Model, options: tui.Options) !void {
        const Kept = comptime Keeper(Model);
        if (Kept != void) {
            const kept = keeper(model);
            const State = @TypeOf(kept.saveState());
            if (tui.state.load(State, s.io, s.arena, s.state_path)) |state| {
                const restored = kept.restoreState(state);
                if (@typeInfo(@TypeOf(restored)) == .error_union) try restored;
            }
        }
        var buffer: [4096]u8 = undefined;
        var terminal = try tui.Terminal.open(s.io, &buffer);
        defer terminal.close();
        var with = options;
        with.capability = terminal.capabilityIn(s.environ);
        var program: tui.Program(Model) = .init(s.gpa, model, terminal.writer(), with);
        defer program.deinit();
        s.interrupted = (try program.run(&terminal)).interrupted;
        if (Kept != void) try tui.state.save(s.io, s.state_path, keeper(model).saveState());
    }
};

/// What has a state to keep: the model, or the component a demo wraps in its `inner`.
fn Keeper(comptime Model: type) type {
    if (@typeInfo(Model) != .@"struct") return void;
    if (@hasDecl(Model, "saveState") and @hasDecl(Model, "restoreState")) return Model;
    return if (@hasField(Model, "inner")) Keeper(@FieldType(Model, "inner")) else void;
}

fn keeper(model: anytype) *Keeper(@TypeOf(model.*)) {
    if (@TypeOf(model.*) == Keeper(@TypeOf(model.*))) return model;
    return keeper(&model.inner);
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stage: Stage = .{
        .gpa = init.gpa,
        .io = init.io,
        .arena = init.arena.allocator(),
        .environ = init.environ_map,
        .state_path = args[1],
    };
    try @field(demos, name)(component, &stage);
    return if (stage.interrupted) 130 else 0;
}
