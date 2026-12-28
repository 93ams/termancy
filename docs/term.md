# `term`

What every terminal program needs, below any framework; `cli` uses it for colored help and
`tui` for everything it draws. Nothing in it runs an event loop. It does the work of Charm's
lipgloss, ultraviolet, x/ansi, x/vt, colorprofile, glamour, and sequin.

| | |
|---|---|
| detection | `capability.detect`: the color profile (none, 16, 256, true color) from `NO_COLOR`, `CLICOLOR_FORCE`, `FORCE_COLOR`, `COLORTERM`, `TERM`, and the terminal's own variables (kitty, Ghostty, WezTerm, iTerm2, VS Code, Windows Terminal, ...); `ansi.Downsampler` lowers any styled output to it as it is written |
| text | `width`: display width, wrapping, truncation and cutting that keep styles and links open across lines, and grapheme clusters by UAX #29 with Unicode 17 tables, checked against the Unicode test suite; `bidi`: right-to-left text (Hebrew, Arabic) in visual order by the full Bidirectional Algorithm (UAX #9, passing all of `BidiCharacterTest.txt`), wrapped before it is reordered, and Arabic letters in their joined forms (`shape`), opt-in for terminals that do neither (`Table.bidi`); `wrap_mark` marks the breaks a view makes, for a selection to copy lines whole; `plain`: text from somebody else without what could move the cursor, start an escape sequence, or turn the direction |
| styling | `Style` (lipgloss): colors, attributes, padding, margins, borders (with titles, per-side colors, and gradients), alignment, sizes; `layout` joins and places blocks, splits and flexes rows and columns; `Canvas` stacks layers; `Table`, `List`, and `Tree`; `Color` blends in Oklab, makes gradients, and picks light or dark variants |
| sequences | `ansi` writes them; `Parser` reads any (VT500); `Pen` tracks SGR state; `explain` says what each does (sequin) |
| emulation | `vt.Screen`: a terminal emulator with scrollback, modes, queries, OSC titles, links, and clipboard, written out as text, ANSI, or SVG; `Pty` runs a program on a pseudo-terminal (ConPTY on Windows), and `Pty.Typist` types into it without waiting for one that does not read; `Buffer` and `Renderer` draw frames by cell |
| content | `highlight` (30 languages, themes, TextMate grammars), `markdown` (CommonMark and GFM, style sheets, as glamour), `Regex` (Oniguruma syntax, as grammars use it) |
| pixels | `TrueType` (`.ttf`, and `.otf` with CFF outlines) and `fonts` (the machine's fonts, with fallbacks), `raster` (a screen in a window with a bar, rounded corners, and a shadow), `image` (PNG read and written, JPEG read (baseline, progressive, lossless, and hierarchical, coded with Huffman's codes or arithmetically, any depth brought to 8 bits, any subsampling, CMYK, EXIF orientation), WebP read (lossy, lossless, and alpha, with the pixels libwebp gives; an animation's first frame), GIF animated and read, resizing, quantizing), `graphics` (images in the terminal: kitty, iTerm2, sixel, or half blocks; support found from the environment or by asking the terminal; `place` puts one in a frame `Renderer` draws, which draws it again only when it moves and takes it away when it goes) |
| tests | `golden.expect`: output against files kept with the tests, escapes shown as text, rewritten with `TERMANCY_UPDATE_GOLDEN=1` (a diff for each file changed; never under `CI`); `golden.expectInline` prints an inline expectation's new text as a literal to paste; `golden.updating` for expectations kept elsewhere |
| diff | `diff`: line diffs written as unified diffs, colored like git when asked |
| progress | `live`: spinners (frame sets, styles, final symbols, elapsed time), progress bars (eighth-cell fill, gradients, counts, bytes/s, ETA), live text, and step checklists, without `tui.Program`: redrawn in place at a terminal, a line per change in logs and CI |

## Progress in a command

A long command shows progress through `ctx.live`, which draws on standard error in the
context's colors and stays quiet under `-q`:

```zig
var bar: term.live.Bar = .{ .label = "push", .total = size, .units = .bytes };
const items = [_]term.live.Item{.{ .bar = &bar }};
var display = ctx.live(&items);
while (try chunk()) |n| {
    bar.add(n);
    try display.tick(.now(ctx.io, .awake));
}
bar.finish(.success);
try display.finish(.now(ctx.io, .awake));
```

Tasks that report progress at the same time go through `display.update(io, context, change)`,
which runs the change under the display's lock and redraws.

## Markdown as it arrives

`term.markdown.Stream` renders text that comes in pieces, such as a language model's answer,
split anywhere:

```zig
var stream: term.markdown.Stream = .init(gpa, .{ .width = 80 });
defer stream.deinit();
while (try next()) |piece| {
    try stream.append(piece);
    show(try stream.render()); // all of it so far
}
stream.finish();
show(try stream.render());
```

Each `render` renders only the block being written; the ones before it are kept. What is still
open is drawn as if it were closed: `**bold` is bold, a fence is a code block, `[text](http` is
the link's text, and `| a | b |` is the header of a table. A line that is only markup so far
(`-`, `##`) waits for more, so a list item does not flash as a heading. After `finish`, the
result is byte for byte what `term.markdown.render` writes for the whole text. A reference
definition (`[label]: url`) that comes after the text using it has the document rendered
again, as does `setOptions`, for a new width or style.
