//! What a model must look like, checked when it is compiled: a mistake is said in the words of
//! the model, not as an error inside `Program`.

const std = @import("std");
const Cmd = @import("Program.zig").Cmd;

/// The names a model can mean a declaration by that nothing would ever call.
const misnamed = [_][2][]const u8{
    .{ "onStart", "start" },
    .{ "on_start", "start" },
    .{ "use_theme", "useTheme" },
    .{ "use_messages", "useMessages" },
    .{ "frame_drawn", "frameDrawn" },
    .{ "ask_plainly", "askPlainly" },
};

/// Fails the compilation unless `Model` has an `update` and a `view`, and those and its optional
/// functions are ones a program can call. `Msg` is the message its `update` is given.
/// `extra`: how many more parameters `update` may take (a screen of a `Stack` may take that).
pub fn check(comptime Model: type, comptime Msg: type, comptime extra: usize) void {
    const name = @typeName(Model);
    for (.{ "update", "view" }) |needed| if (!@hasDecl(Model, needed))
        @compileError(name ++ " has no " ++ needed ++ "; a model needs\n    " ++
            @field(shapes, needed));
    for (misnamed) |pair| if (@hasDecl(Model, pair[0]) and !@hasDecl(Model, pair[1]))
        @compileError(name ++ "." ++ pair[0] ++ " is never called; the program calls " ++ pair[1]);

    for (@typeInfo(@TypeOf(shapes)).@"struct".field_names) |hook| {
        if (!@hasDecl(Model, hook)) continue;
        const shape = @field(shapes, hook);
        const F = @TypeOf(@field(Model, hook));
        if (@typeInfo(F) != .@"fn") {
            // A wrapper may have `work = if (@hasDecl(Model, "work")) f else {}`.
            if (!std.mem.eql(u8, hook, "update") and
                !std.mem.eql(u8, hook, "view")) continue;
            wrong(Model, hook, "it is not a function");
        }
        const function = @typeInfo(F).@"fn";
        const wanted = std.mem.countScalar(u8, shape[0..std.mem.lastIndexOfScalar(u8, shape, ')').?], ':');
        const most = wanted + if (std.mem.eql(u8, hook, "update")) extra else 0;
        if (function.param_types.len < wanted or function.param_types.len > most)
            wrong(Model, hook, "it is " ++ @typeName(F));
        if (std.mem.startsWith(u8, shape, "pub fn " ++ hook ++ "(model:")) {
            const Self = function.param_types[0];
            if (Self != null and Self != Model and Self != *Model and Self != *const Model)
                wrong(Model, hook, "its first parameter is " ++ @typeName(Self.?));
        }
        // Null for `anytype`, and for what depends on it.
        const Return = function.return_type orelse continue;
        if (std.mem.endsWith(u8, shape, ") tui.Cmd") and Return != Cmd)
            wrong(Model, hook, "it returns " ++ @typeName(Return));
        if (std.mem.endsWith(u8, shape, "!void") and
            (@typeInfo(Return) != .error_union or @typeInfo(Return).error_union.payload != void))
            wrong(Model, hook, "it returns " ++ @typeName(Return));
    }

    const Given = @typeInfo(@TypeOf(Model.update)).@"fn".param_types[1] orelse return;
    if (Given != Msg) wrong(Model, "update", "its message is " ++ @typeName(Given) ++
        if (@hasDecl(Model, "Message"))
            ", but Message makes it " ++ @typeName(Msg)
        else
            "; for messages of its own, the model declares `pub const Message = T;`");
}

/// How a model writes each. `check` counts the parameters by their colons.
const shapes = .{
    .update = "pub fn update(model: *Model, msg: tui.Msg) tui.Cmd",
    .view = "pub fn view(model: *const Model, w: *std.Io.Writer) std.Io.Writer.Error!void",
    .start = "pub fn start(model: *Model) tui.Cmd",
    .cursor = "pub fn cursor(model: *const Model) ?tui.Cursor",
    .title = "pub fn title(model: *const Model) []const u8",
    .filter = "pub fn filter(model: *Model, msg: tui.Msg) ?tui.Msg",
    .above = "pub fn above(model: *Model, w: *std.Io.Writer) std.Io.Writer.Error!void",
    .clipboard = "pub fn clipboard(model: *const Model, w: *std.Io.Writer) std.Io.Writer.Error!void",
    .handoff = "pub fn handoff(model: *Model, io: std.Io, id: u32) tui.Cmd",
    .work = "pub fn work(gpa: std.mem.Allocator, io: std.Io, id: u32, arg: u64) Message",
    .stream = "pub fn stream(gpa: std.mem.Allocator, io: std.Io, id: u32, arg: u64, " ++
        "sink: tui.Sink(Message)) void",
    .dropped = "pub fn dropped(gpa: std.mem.Allocator, message: Message) void",
    .unstarted = "pub fn unstarted(gpa: std.mem.Allocator, id: u32, arg: u64) void",
    .useTheme = "pub fn useTheme(model: *Model, theme: tui.Theme) void",
};

fn wrong(comptime Model: type, comptime hook: []const u8, comptime found: []const u8) noreturn {
    @compileError(@typeName(Model) ++ "." ++ hook ++ ": " ++ found ++ "; a model has it as\n    " ++
        @field(shapes, hook));
}
