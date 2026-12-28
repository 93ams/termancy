//! `tui` - terminal user interfaces: an Elm-architecture program runner, key bindings,
//! focus, and headless testing, on top of `term` (terminal control, styles, layout, input
//! events), whose names are re-exported here so a program needs one import. Ready-made
//! components are not here: they are source files an application copies and owns
//! (`termancy tui add <component>`), each built on this module.
//!
//! | name | |
//! |---|---|
//! | `Program(Model)`, `Msg`, `Message(App)`, `Cmd`, `Sink`, `Options`, `Outcome` | the runner |
//! | `run`, `runSession`, `RunOptions` | in one call: on the terminal (a snapshot without one), or remote |
//! | `Keymap`, `keymap` | key bindings declared once, matched in `update`, listed as help |
//! | `focus` | focus rings and grids for moving between components |
//! | `Drag` | press, motion, and release in a zone, for reordering and resizing |
//! | `Hover` | the part of a zone under the pointer, for hover styles and tooltips |
//! | `Selection` | selecting and copying screen text, full screen (`Options.selection`) |
//! | `motion` | `Spring`, `Projectile`, and `Animation` (a value moved over frames), as harmonica |
//! | `Theme` | the styles of a few roles (accent, muted, selected, ...) every component takes |
//! | `Messages`, `messages` | the components' sentences, English by default; other languages |
//! | `plain` | line-by-line prompts for screen readers (`ACCESSIBLE`), as huh's accessible mode |
//! | `History(T)` | undo and redo for a model, by snapshots or commands, grouped and joined |
//! | `Stack(Screens)` | several screens: push one over another, hear how it ended |
//! | `state` | what users adjust (split sizes, sort, tab, ...), saved as ZON and read back |
//! | `sources` | `Cmd.stream` sources: a child process's lines, a followed file, a socket's lines or frames |
//! | `testing` | `Driver(Model)`: a program over memory with a virtual clock and screen |
//! | `zone` | clickable regions: mark parts of a view, ask which one a mouse event hit |
//! | `term`, and its `Terminal`, `Style`, `Color`, `layout`, `width`, `input`, ... | see `term` |
//!
//! A component is a model: a struct with `update` and `view`, usable on its own as a
//! program and embeddable in a larger model by forwarding messages to it.
//!
//! ```zig
//! const std = @import("std");
//! const tui = @import("tui");
//!
//! pub const Confirm = struct {
//!     question: []const u8,
//!     answer: bool = false,
//!
//!     pub fn update(model: *Confirm, msg: tui.Msg) tui.Cmd {
//!         const key = switch (msg) {
//!             .key => |key| key,
//!             else => return .none,
//!         };
//!         if (key.matches("y")) model.answer = true;
//!         if (key.matches("n")) model.answer = false;
//!         if (key.matches("enter") or key.matches("y") or key.matches("n")) return .quit;
//!         return .none;
//!     }
//!
//!     pub fn view(model: *const Confirm, w: *std.Io.Writer) std.Io.Writer.Error!void {
//!         const accent: tui.Style = .{ .fg = .hex(0xff8700), .bold = true };
//!         try accent.paint(w, "? ");
//!         try w.print("{s} [y/N]\n", .{model.question});
//!     }
//! };
//!
//! test Confirm {
//!     var driver: tui.testing.Driver(Confirm) = try .init(std.testing.allocator, .{
//!         .question = "Continue?",
//!     }, .{});
//!     defer driver.deinit();
//!     try driver.expectFrame("? Continue? [y/N]");
//!     try driver.press("y");
//!     try std.testing.expect(driver.done() and driver.model().answer);
//! }
//! ```
//!
//! Running it for real: `run` opens the terminal, detects its colors, runs the program,
//! and returns the exit status (130 after Ctrl-C). Without a terminal it prints the first
//! frame as text to `snapshot_out` instead, or fails when that is null.
//!
//! ```zig
//! var confirm: Confirm = .{ .question = "Continue?" };
//! const status = try tui.run(gpa, io, &confirm, .{ .environ = environ });
//! if (status != 0) return status;
//! if (confirm.answer) ...
//! ```
//!
//! The model stays the caller's: `Program` updates it in place through a pointer and never
//! frees it (`testing.Driver`, which takes a model by value, owns and frees its own).
//! `Program(Model).init` and `Program.run` are the same steps by hand, for a terminal of
//! your own.
//!
//! Conventions: everything writes to a `*std.Io.Writer`; nothing allocates except where an
//! `Allocator` is passed (`Program`, `input.Decoder`, `testing`, `sources`); no threads or
//! timers run inside the module except the background work and streams a model asks for
//! (`Cmd.work`, `Cmd.stream`), through `std.Io`: `Program.run` waits on input with a
//! deadline, and the core it drives is plain function calls. Views write colors at full fidelity;
//! `Program` lowers them to the terminal's capability. The one global is
//! `Terminal.restoreOnPanic`'s record of the raw-mode terminal.
//!
//! The module imports `std`, `term`, and the small shared modules `watch`, `proctree`, and
//! `replace`.

const std = @import("std");

const program = @import("Program.zig");

pub const Program = program.Program;
pub const Message = program.Message;
pub const Msg = program.Msg;
pub const Cmd = program.Cmd;
pub const Sink = program.Sink;
pub const Options = program.Options;
pub const Outcome = program.Outcome;
/// Experimental: see docs/stability.md.
pub const Notification = program.Notification;
/// Experimental: see docs/stability.md.
pub const rowsOf = program.rowsOf;

const run_zig = @import("run.zig");
pub const run = run_zig.run;
pub const runSession = run_zig.runSession;
pub const RunOptions = run_zig.RunOptions;
pub const interrupted_status = run_zig.interrupted_status;

/// Experimental: see docs/stability.md.
pub const term = @import("term");
pub const Terminal = term.Terminal;
pub const Size = term.Size;
pub const Style = term.Style;
pub const Color = term.Color;
/// Experimental: see docs/stability.md.
pub const ansi = term.ansi;
/// Experimental: see docs/stability.md.
pub const capability = term.capability;
pub const input = term.input;
/// Experimental: see docs/stability.md.
pub const layout = term.layout;
/// Experimental: see docs/stability.md.
pub const width = term.width;
/// Experimental: see docs/stability.md.
pub const zone = term.zone;

pub const keymap = @import("keymap.zig");
/// Experimental: see docs/stability.md.
pub const focus = @import("focus.zig");
/// Experimental: see docs/stability.md.
pub const Drag = @import("Drag.zig");
/// Experimental: see docs/stability.md.
pub const Hover = @import("Hover.zig");
/// Experimental: see docs/stability.md.
pub const Selection = @import("Selection.zig");
/// Experimental: see docs/stability.md.
pub const motion = @import("motion.zig");
/// Experimental: see docs/stability.md.
pub const plain = @import("plain.zig");
pub const Theme = @import("Theme.zig");
pub const Messages = @import("Messages.zig");
pub const messages = @import("translations.zig");
/// Experimental: see docs/stability.md.
pub const Cursor = program.Cursor;
pub const Keymap = keymap.Keymap;
pub const testing = @import("testing.zig");
/// Experimental: see docs/stability.md.
pub const sources = @import("sources.zig");
/// Experimental: see docs/stability.md.
pub const state = @import("state.zig");
/// Experimental: see docs/stability.md.
pub const History = @import("History.zig").History;
/// Experimental: see docs/stability.md.
pub const clipboard = @import("clipboard.zig");
/// Experimental: see docs/stability.md.
pub const ReadClipboard = program.ReadClipboard;
/// Experimental: see docs/stability.md.
pub const WriteClipboard = program.WriteClipboard;
/// Experimental: see docs/stability.md.
pub const FrameStats = program.FrameStats;
const forward = @import("forward.zig");
/// Experimental: see docs/stability.md.
pub const Forward = forward.Forward;
pub const Stack = @import("Stack.zig").Stack;

test {
    // `refAllDecls` is shallow, so every file is named here; a file missing from this list
    // would have its tests silently skipped.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(program);
    std.testing.refAllDecls(run_zig);
    std.testing.refAllDecls(keymap);
    std.testing.refAllDecls(focus);
    std.testing.refAllDecls(Drag);
    std.testing.refAllDecls(Hover);
    std.testing.refAllDecls(Selection);
    std.testing.refAllDecls(@import("History.zig"));
    std.testing.refAllDecls(motion);
    std.testing.refAllDecls(plain);
    std.testing.refAllDecls(Theme);
    std.testing.refAllDecls(Messages);
    std.testing.refAllDecls(messages);
    std.testing.refAllDecls(testing);
    std.testing.refAllDecls(sources);
    std.testing.refAllDecls(state);
    std.testing.refAllDecls(clipboard);
    std.testing.refAllDecls(forward);
    std.testing.refAllDecls(@import("Stack.zig"));
}

test "the example component in the header" {
    const tui = @This();
    const Confirm = struct {
        question: []const u8,
        answer: bool = false,

        pub fn update(model: *@This(), msg: tui.Msg) tui.Cmd {
            const key = switch (msg) {
                .key => |key| key,
                else => return .none,
            };
            if (key.matches("y")) model.answer = true;
            if (key.matches("n")) model.answer = false;
            if (key.matches("enter") or key.matches("y") or key.matches("n")) return .quit;
            return .none;
        }

        pub fn view(model: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            const accent: tui.Style = .{ .fg = .hex(0xff8700), .bold = true };
            try accent.paint(w, "? ");
            try w.print("{s} [y/N]\n", .{model.question});
        }
    };
    var driver: tui.testing.Driver(Confirm) = try .init(std.testing.allocator, .{
        .question = "Continue?",
    }, .{});
    defer driver.deinit();
    try driver.expectFrame("? Continue? [y/N]");
    try driver.press("y");
    try std.testing.expect(driver.done() and driver.model().answer);
}
