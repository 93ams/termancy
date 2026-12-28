//! `term` - the terminal underneath `cli` and `tui`: what it can show, how wide text is,
//! escape sequences both ways, styled text and its layout, and the terminal device itself.
//! Everything here writes to a `*std.Io.Writer` or reads bytes; nothing runs an event loop
//! (that is `tui.Program`).
//!
//! | name | |
//! |---|---|
//! | `capability` | `detect(environ, .{ .is_tty })`: color level and whether escapes are allowed; `ci` |
//! | `width` | display width (`of`), `truncate`, `wrap`, `Wrapper`, cluster `Iterator` |
//! | `bidi` | right-to-left text in visual order (UAX #9), Arabic joined forms (`shape`) |
//! | `ansi` | escape sequences as functions; `strip`, `downsample`; `Color` |
//! | `Style`, `Color` | colors and attributes; padding, margin, border, width, alignment |
//! | `layout` | `joinHorizontal`, `joinVertical`, `place`, `size`, `split`, `flex`, `compose` |
//! | `input` | `Key` (`parse`, `matches`, `printable`), `Mouse`, `Event`, `Decoder`, `encode` |
//! | `Parser` | the VT500 state machine: text and every kind of escape sequence, as actions |
//! | `Pen` | the attributes SGR sets, applied from parameters and written as the shortest change |
//! | `vt` | `Screen`: a virtual terminal that runs what a real one runs, for tests and capture |
//! | `explain` | escape sequences in words (`describe`), and output split into text and sequences |
//! | `Pty` | a program on a pseudo-terminal (ConPTY on Windows): its output, input, size |
//! | `Buffer` | a grid of cells: styled text laid out, blocks drawn over it, rows written out |
//! | `zone` | clickable regions: marks in text that layout records, for mouse hit tests |
//! | `Renderer` | frames to a terminal, writing only the cells that changed |
//! | `Canvas`, `Layer` | blocks at positions, stacked by depth: dialogs, toasts, popups |
//! | `Table` | a table drawn as text: header, rows, borders, cell styles, a width to fit |
//! | `List`, `Tree` | lists (bullets, numbers, letters, roman) and trees drawn as text |
//! | `highlight` | syntax highlighting: 30 languages, themes, TextMate grammars (`Grammar`) |
//! | `TrueType` | TrueType fonts: glyphs by codepoint, metrics, anti-aliased masks |
//! | `image` | RGBA images; PNG and GIF written and read; JPEG read (baseline, progressive) |
//! | `graphics` | images in the terminal: kitty, iTerm2, sixel, or half-block mosaic |
//! | `TestTerminal` | a program started in a terminal by a test: keys, waiting for text, its status |
//! | `golden` | output checked against golden files, rewritten on `TERMANCY_UPDATE_GOLDEN=1` |
//! | `diff` | line diffs (Myers): `unified` writes `diff -u` output, colored or plain |
//! | `raster` | a screen drawn as pixels in a font, and the window around it |
//! | `fonts` | the machine's fonts, found by family name, loaded with fallbacks |
//! | `Regex` | regular expressions in Oniguruma syntax: tapes, lines, grammars |
//! | `markdown` | Markdown rendered for the terminal, as glamour: style sheets, highlighting |
//! | `live` | spinners, progress bars, step lists: redrawn in place, or a line per change |
//! | `i18n` | the user's locale, plural rules, choosing a translation, filling in templates |
//! | `Terminal`, `Size` | raw mode, size, the controlling terminal, restore on panic |
//!
//! ```zig
//! const term = @import("term");
//!
//! const cap = term.capability.detect(environ, .{ .is_tty = true });
//! const title: term.Style = .{ .fg = .hex(0xff8700), .bold = true };
//! try title.renderFor(w, cap.color, "Hello");
//! ```
//!
//! The module imports only `std`. It builds for WASI too, where `Terminal` finds no
//! terminal.

const std = @import("std");

/// Experimental: see docs/stability.md.
pub const ansi = @import("ansi.zig");
/// Experimental: see docs/stability.md.
pub const capability = @import("capability.zig");
pub const width = @import("width.zig");
/// Experimental: see docs/stability.md.
pub const bidi = @import("bidi.zig");
pub const input = @import("input.zig");
/// Experimental: see docs/stability.md.
pub const Parser = @import("Parser.zig");
/// Experimental: see docs/stability.md.
pub const Pen = @import("Pen.zig");
/// Experimental: see docs/stability.md.
pub const vt = @import("vt.zig");
/// Experimental: see docs/stability.md.
pub const explain = @import("explain.zig");
/// Experimental: see docs/stability.md.
pub const Pty = @import("Pty.zig");
/// Experimental: see docs/stability.md.
pub const graphics = @import("graphics.zig");
/// Experimental: see docs/stability.md.
pub const golden = @import("golden.zig");
/// Experimental: see docs/stability.md.
pub const TestTerminal = @import("TestTerminal.zig");
/// Experimental: see docs/stability.md.
pub const diff = @import("diff.zig");
/// Experimental: see docs/stability.md.
pub const Buffer = @import("Buffer.zig");
/// Somebody else's text, made fit for a terminal.
/// Experimental: see docs/stability.md.
pub const plain = @import("plain");
/// Experimental: see docs/stability.md.
pub const zone = @import("zone.zig");
/// Experimental: see docs/stability.md.
pub const wrap_mark = @import("wrap_mark.zig");
/// Experimental: see docs/stability.md.
pub const Renderer = @import("Renderer.zig");
/// Experimental: see docs/stability.md.
pub const Canvas = @import("Canvas.zig");
/// Experimental: see docs/stability.md.
pub const Layer = Canvas.Layer;
/// Experimental: see docs/stability.md.
pub const Table = @import("Table.zig");
/// Experimental: see docs/stability.md.
pub const List = @import("List.zig");
/// Experimental: see docs/stability.md.
pub const Tree = @import("Tree.zig");
pub const highlight = @import("highlight.zig");
pub const markdown = @import("markdown.zig");
/// Experimental: see docs/stability.md.
pub const TrueType = @import("TrueType.zig");
/// Experimental: see docs/stability.md.
pub const image = @import("image.zig");
/// Experimental: see docs/stability.md.
pub const raster = @import("raster.zig");
/// Experimental: see docs/stability.md.
pub const fonts = @import("fonts.zig");
/// Experimental: see docs/stability.md.
pub const Regex = @import("Regex.zig");
pub const layout = @import("layout.zig");
/// Experimental: see docs/stability.md.
pub const i18n = @import("i18n.zig");
pub const Style = @import("Style.zig");
pub const live = @import("live.zig");
pub const Color = ansi.Color;
pub const Terminal = @import("Terminal.zig");
pub const Size = Terminal.Size;

test {
    // `refAllDecls` is shallow, so every file is named here; a file missing from this list
    // would have its tests silently skipped.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(ansi);
    std.testing.refAllDecls(capability);
    std.testing.refAllDecls(i18n);
    std.testing.refAllDecls(width);
    std.testing.refAllDecls(bidi);
    std.testing.refAllDecls(input);
    std.testing.refAllDecls(Parser);
    std.testing.refAllDecls(Pen);
    std.testing.refAllDecls(vt);
    std.testing.refAllDecls(explain);
    std.testing.refAllDecls(Pty);
    std.testing.refAllDecls(Buffer);
    std.testing.refAllDecls(zone);
    std.testing.refAllDecls(Renderer);
    std.testing.refAllDecls(Canvas);
    std.testing.refAllDecls(Table);
    std.testing.refAllDecls(List);
    std.testing.refAllDecls(Tree);
    std.testing.refAllDecls(highlight);
    std.testing.refAllDecls(markdown);
    std.testing.refAllDecls(TrueType);
    std.testing.refAllDecls(@import("cff.zig"));
    std.testing.refAllDecls(image);
    std.testing.refAllDecls(@import("webp.zig"));
    std.testing.refAllDecls(@import("vp8.zig"));
    std.testing.refAllDecls(raster);
    std.testing.refAllDecls(fonts);
    std.testing.refAllDecls(Regex);
    std.testing.refAllDecls(layout);
    std.testing.refAllDecls(Style);
    std.testing.refAllDecls(Terminal);
    std.testing.refAllDecls(graphics);
    std.testing.refAllDecls(golden);
    std.testing.refAllDecls(TestTerminal);
    std.testing.refAllDecls(diff);
    std.testing.refAllDecls(live);
    _ = @import("fuzz.zig");
}
