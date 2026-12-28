# `tui`

Terminal user interfaces: an Elm-architecture runner that redraws only the cells that changed,
springs for animation, input decoding, a headless test driver with golden files, and programs
served over SSH. Ready-made components are source you copy and own, as with [shadcn/ui]. The
roles of Bubble Tea, Bubbles, huh, harmonica, and teatest.

[shadcn/ui]: https://ui.shadcn.com

- [I want to…](#i-want-to)
- [A program](#a-program)
- [Running](#running)
- [Commands](#commands)
- [Several screens](#several-screens)
- [Drawing](#drawing)
- [Input and the terminal](#input-and-the-terminal)
- [Serving over SSH or the browser](#serving-over-ssh-or-the-browser)
- [Testing](#testing)
- [Components](#components)

## I want to…

| | |
|---|---|
| redraw a few lines in place, without taking the screen | nothing to set: a program is inline by default ([Running](#running)) |
| take one line of text, filter a list, or search what is shown | the `input`, `filter`, and `search` components ([Components](#components)) |
| lay out panes, a list, a tree, a table | the `split`, `list`, `tree`, and `table` components; `tui.layout` for a layout of my own ([Drawing](#drawing)) |
| show a scrollbar | `.scrollbar = true` on `list`, `table`, or `viewport`; `tui.layout.Scrollbar` in a view of my own |
| ask over the screen: a modal, a confirmation | `tui.layout.overlayCenter` with a component, such as `confirm` ([the recipe](cookbook.md#a-question-over-the-screen)) |
| go from one screen to another and back | `tui.Stack` ([Several screens](#several-screens)) |
| follow the terminal's light or dark background | `.program = .{ .theme = .charm }` in what `tui.run` takes |
| let the user choose a theme by name | `tui.Theme.Pair.named(name)`, for the same `theme` |
| list the keys that work here | `Keymap.writeHelp`, or the `help` component; in a `tui.Stack`, `stack.writeHelp` lists the top screen's, and with tabs each has a keymap ([the recipe](cookbook.md#keys-that-differ-from-tab-to-tab)) |
| know what was clicked | `tui.zone` marks it, `mouse.inZone(id)` finds it ([Input and the terminal](#input-and-the-terminal)) |
| copy and paste | `Cmd.copy(text)`, or `Cmd.clipboard` for what the model writes, and `Cmd.paste` ([Commands](#commands)) |
| show a command's output, a log, or a socket as it comes | `tui.sources` in the model's `stream`: `process`, `follow`, `socket` for lines, `socketFrames` for binary frames that start with their length |
| write a size or a time for people | `w.print("{Bi:.1}", .{bytes})` (`1.5MiB`; `{B:.1}` for `1.6MB`); `tui.term.live.writeElapsed` (`2m05s`) and `writeEta` for a time left |
| keep pane sizes, sorting, and such between runs | `tui.state` ([Drawing](#drawing)) |
| test at a given size | `.program = .{ .size = .{ .width = 40, .height = 10 } }` in what `tui.testing.Driver` takes ([Testing](#testing)) |
| compare what is shown, without escape codes | `driver.expectFrameContains`, `expectFrame`, `expectScreen`, and `expectScreenGolden`; `frameText` and `screenText` for the text itself |

## A program

A program is a model with `update` and `view`:

```zig
pub const Confirm = struct {
    question: []const u8,
    answer: bool = false,

    pub fn update(model: *Confirm, msg: tui.Msg) tui.Cmd {
        const key = switch (msg) {
            .key => |key| key,
            else => return .none,
        };
        if (key.matches("y")) model.answer = true;
        if (key.matches("enter") or key.matches("y") or key.matches("n")) return .quit;
        return .none;
    }

    pub fn view(model: *const Confirm, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const accent: tui.Style = .{ .fg = .hex(0xff8700), .bold = true };
        try accent.paint(w, "? ");
        try w.print("{s} [y/N]\n", .{model.question});
    }
};

var confirm: Confirm = .{ .question = "Deploy?" };
const status = try tui.run(gpa, io, &confirm, .{ .environ = environ });
```

A model may also have:

- `above`: lines that stay above an inline program (logs, finished steps);
- `work`: run in the background by `Cmd.work`;
- `handoff`: given the terminal by `Cmd.handoff`;
- `progress`: the job's progress on the terminal's taskbar or tab (Windows Terminal,
  WezTerm, Ghostty, ConEmu), cleared on quit; the `spinner`, `progress`, and
  `multiprogress` components have one;
- `notification`: what `Cmd.notify` shows on the desktop, when the terminal has lost focus
  (`focus_events`) and shows notifications;
- a message filter, and calls to place the terminal's cursor, set the window title, and copy
  to the clipboard.

A model that wraps another (as `hints` and `devtools` do) passes these on with
`tui.Forward(Wrapper, Model, "model")`, re-exporting the ones it does not make its own.

## Running

`tui.Program` runs a model on the terminal; `tui.run` is the short form.

- `tui.run` returns the exit status (130 when interrupted). Without a terminal it returns
  `error.NotATerminal`, or, with a writer in `.snapshot_out`, writes the first frame there as
  text (`.snapshot = true` does so at a terminal too).
- `Program` borrows the model through a pointer, so components may hold slices of it.
- Inline (redrawn in place), or full screen with `.program = .{ .alt_screen = true }`. The UI draws on the controlling terminal even when
  stdio is redirected, so a program works inside `$(...)`.
- Ctrl-C ends the program as interrupted (exit 130), and the terminal is always restored.
- Ctrl-Z is an ordinary key (undo in text fields). A program that wants job control sets
  `suspend_on_ctrl_z` or returns `Cmd.suspend_process`, and `fg` resumes it.

## Commands

| | |
|---|---|
| `Cmd.work(id, arg)` | runs the model's `work` function in the background and delivers its result as a message |
| `Cmd.stream(id, arg)` | runs the model's `stream` function in the background, whose messages arrive as it sends them |
| `Cmd.cancel(id)` | stops the `work` and `stream` jobs with that id: nothing they made arrives any more, and the program does not wait for them |
| `Cmd.workLatest(id, arg)`, `Cmd.streamLatest(id, arg)` | the same as `work` and `stream`, canceling the jobs with that id first |
| `Cmd.tick(delay, id)`, `Cmd.every(period, id)` | a timer, which arrives once as `.tick = id`; `every` keeps in step with the clock |
| `Cmd.after(id, delay)` | a timer that starts over each time it is asked for, to act once the user pauses |
| `Cmd.cancelTimer(id)` | forgets the pending timers with that id; timers and jobs have separate ids |
| `Cmd.handoff(id)` | lends the terminal to the model's `handoff`, to run an editor or a pager, and takes it back |
| `Cmd.clipboard` | copies what the model's `clipboard` writes: through the terminal (OSC 52), which many ignore without a word, so also with the system's tools (`tui.clipboard.write`: pbcopy, wl-copy, xclip, xsel, PowerShell), which `tui.run` sets as `Options.write_clipboard`, in the background. Not over SSH, where the clipboard would be the other machine's, and not with `TERMANCY_NO_SYSTEM_CLIPBOARD=1`, as `tui.testing.Terminal` runs programs |
| `Cmd.copy(text)` | copies `text` in the same way, for a model that has it at hand; it may point at what the model owns |
| `Cmd.paste` | reads the clipboard into a `.paste` message: from the terminal (OSC 52) where it answers, else with the system's tools (`tui.clipboard.read`: pbpaste, wl-paste, xclip, xsel, PowerShell), which `tui.run` sets as `Options.read_clipboard`; only for a user's action, as ctrl+v while a text field is active in the registry's components |
| `Cmd.suspend_process` | job control, as Ctrl-Z in a shell |
| `Cmd.quit` | ends the program |

A search as the user types waits for a pause, then replaces the search under way:

```zig
.key => { // each key starts the wait over
    m.query_id += 1;
    return .after(search, .fromMilliseconds(150));
},
.tick => |id| if (id == search) return .workLatest(search, m.query_id),
.app => |found| m.show(found), // only ever the last search's
```

What a `stream` reads is often one of `tui.sources`: a child process's lines (`process`), a file
as it grows (`follow`), a socket's lines (`socket`), or the messages of a binary protocol, each
after its length (`socketFrames`, and `frames` for any reader: `Framing` says how long the length
is, its byte order, and the longest message taken).

A message or a result the model never receives goes to its `dropped(gpa, message)`, to be
freed. A job whose `arg` points at memory it owns frees that itself; if it is canceled, or the
program quits, before it began, the model's `unstarted(gpa, id, arg)` frees it instead.

## Several screens

`tui.Stack(Screens)` is a model made of others: `Screens` is a `union(enum)` of them, and the one
on top is the program until it quits.

```zig
const Screen = union(enum) { menu: Menu, name: Input, sure: Confirm };
const App = tui.Stack(Screen);

var app: App = try .init(gpa, .{ .menu = .{} });
defer app.deinit();
const status = try tui.run(gpa, io, &app, .{ .environ = environ });
```

- Any model is a screen, a component too. One that opens others has a third parameter,
  `update(menu, msg, stack: *App)`, and calls `stack.push(.{ .name = ... })`.
- `Cmd.quit` ends the screen that returned it: the screen below is given it in `returned(menu,
  screen: *Screen, stack)`, where its fields are its result, then its `deinit` is called. The
  last screen's `quit` ends the program, as `return stack.quit()` does from any of them.
- Input, the view, the cursor, and `stack.writeHelp` (the help line of a `keys` keymap) are the
  top screen's. Ticks, and what `work` and `stream` send, reach the screen that asked for them,
  covered or not; its timers and jobs end with it, so nothing reaches another screen late.
- Every screen has its own timer and job ids; a job's must fit 16 bits. A job may still be
  running once its screen is freed, so its `arg` must not point into the screen.
- `stack.top()` and `stack.bottom()` are the screens, for tests and after the run.

## Drawing

- Frames are drawn by cell: only the cells that changed are written, at most
  `Options.max_fps` times a second.
- Colors are written at full fidelity and lowered to what the terminal supports (`NO_COLOR`,
  `FORCE_COLOR`, `TERM`, `COLORTERM`).
- `Style` has curly, dotted, dashed, and double underlines, and underline colors.
- `tui.Theme` is the styles of a few roles (`title`, `text`, `accent`, `selected`, `muted`,
  `subtle`, `border`, `cursor`, `button`, `error`, `warning`, `success`, `info`), in
  `charm_dark` (the components' own look, `Theme.default`), `charm_light`, `dracula`,
  `catppuccin`, `base16`, and `base` (attributes only). Each component's
  `Styles.fromTheme(theme)` maps them onto its parts, and its `useTheme(theme)` sets them,
  on the components inside it too. `Options.theme = .charm` (a `Theme.Pair`) gives a model
  with `useTheme` the dark theme at start, `base` without colors (`NO_COLOR`), and the light
  one if the terminal reports a light background (a full-screen program's first frame waits
  for the report, at most 100 ms, unless both themes are the same: `Theme.Pair.of`); a model
  of your own forwards `useTheme` to its components. Without `Options.theme`, styles stay as set.
  `Theme.named("dracula")` and `Theme.Pair.named` find one by its name, for a flag or a setting.
- `tui.Messages` holds every sentence the components and `tui.plain` show ("enter for
  none", Yes and No, the filter's placeholder, form's reasons and key hints, ...), English
  by default, as `cli.Messages` does for `cli`; `tui.messages.german` is another.
  `RunOptions.languages = &tui.messages.all` picks one by `LC_ALL`, `LC_MESSAGES`, or
  `LANG`, and `Options.messages` sets one; a model with `useMessages` takes it, as do the
  components inside it. Text a program sets itself (a confirm's `prompt`) stays.
- `layout.split` divides rows or columns by lengths, percentages, and fills.
- `layout.flex` places items as flexbox does, in whole cells: a row or a column, each with a
  basis, grow and shrink weights, a min and a max, and a size across; gap, padding,
  `justify`, alignment, and wrapping. Rounding goes to the earliest items, so a layout is
  the same every time. `layout.compose` writes blocks into the rects it gives, zones kept.
- `tui.state` keeps what users adjust between runs: `split`'s pane sizes, `table`'s sort
  and column widths, the tab `tabs` shows, `filter`'s and `combobox`'s text, and `palette`'s recent actions
  (which it lists first) are each a component's `State`, from `saveState` and back with
  `restoreState`. A program gathers them in a struct of its own and `save`s it as ZON to a
  path it picks (in its state directory, from `sys.system.dirs`), or `write`s it anywhere;
  `load` and `read` give null for a file that is missing or damaged, and a state for other
  panes or columns is ignored.
- `tui.History(T)` is undo and redo for a model: snapshots of the state before each change
  (copied with `T.clone`, freed with `T.deinit`, or as plain values), or commands pushed
  as they are done and handed back to undo; steps between `beginGroup` and `endGroup`, or
  with the same key close together in time (typing), undo as one, and at most `limit` are
  kept. `textarea` keeps its undo in one, and `table` its edits.
- `tui.motion` has springs and projectiles (harmonica) for animation, and `Animation`, a value
  eased or sprung to a target a tick a frame; `TERMANCY_REDUCED_MOTION` jumps instead.
- `ansi.notify` and `ansi.setProgress` reach the desktop and the taskbar.
- A model with `pub fn frameDrawn(*Model, tui.FrameStats) void` is told what each frame
  cost (bytes written, time taken) and the terminal it went to; the program measures that
  only for such a model. The `devtools` component shows it over a running program, with
  the last messages and every clickable part, on f12:

  ```zig
  var app: DevTools.Wrap(App) = .{ .model = .{}, .tools = .{ .gpa = gpa } };
  defer app.deinit();
  _ = try tui.run(gpa, io, &app, .{ .environ = environ });
  ```

## Input and the terminal

- `tui.Keymap` declares key bindings once, for matching keys and for the help line.
  Users rebind them: `keymap.parseOverrides` reads `quit = ctrl+q, q` entries (by line or
  `;`) from a program's configuration, `keymap.checkOverrides` reports unknown actions
  (with the closest one), keys that are not keys, and entries without keys, across every
  keymap the program has, and `keymap.useKeys` (`Keymap.rebind`) gives a component its
  new keys, which its help line then shows; a key an override takes leaves the other
  actions. The components with a `keys` keymap: `calendar`, `chat`, `colorpicker`,
  `combobox`, `diffview`, `editor`, `image`, `jsonview`, `logview`, `menu`, `search`, `table` (its editing keys),
  `treetable`, and `terminal`.
- `tui.focus` keeps tab order (`Ring`) or moves in two dimensions (`Grid`).
- `tui.zone` maps mouse clicks, as bubblezone does: a view marks parts of its text
  (`zone.begin(w, id, index)` ... `zone.end(w)`, or `zone.block` for each line of a block),
  and on a `.mouse` message `mouse.inZone(id)` says which part was hit and where in it,
  however the view was joined, padded, or boxed. The marks take no room and never reach the
  terminal. `list`, `table`, `tabs`, and `split` mark their rows, titles, and panes. Zones
  are in frame rows, so they match the mouse in full-screen programs.
- `tui.Drag` follows a drag in a zone: fed `.mouse` messages, it says when a press in a part
  becomes motion with the button held (`start`, `move`) and where it is released (`drop`),
  with the part pressed and the part under the pointer. `Options.mouse` already reports
  motion while a button is held. A `reorderable` `list` moves items by dragging (and
  alt+up, alt+down), scrolling when the drag reaches its first or last row (and on while it
  is held there, for a model that returns the list's command), and
  `split` resizes panes by dragging the border between them (and alt+shift with the arrows).
- `tui.Hover` follows the part of a zone under the pointer, for hover styles and tooltips:
  fed `.mouse` messages, it says which part the pointer is over and that part's
  rectangle. Hovering is opt-in: a pointer moving with no button held is reported only
  after `Cmd.mouse(.motion)` (any-event tracking, mode 1003). `list` (and so `select`,
  `multiselect`, `filter`) and `table` draw the row under the pointer in `styles.hover`.
- `tui.layout.overlay` writes a block over a screen at a column and row, the screen's zones
  kept beside it: how `toast`, `tooltip`, and `menu` draw over a view. `overlayCenter` puts it in
  the middle.
- `Options.selection` selects text on the screen of a full-screen program with the mouse,
  whose capture takes the terminal's own selection (most terminals give it back while
  shift is held): a left drag selects cells in reading order, or a rectangle with alt; a
  double click a word, a triple click a line. It shows in reverse video and is copied
  as `Cmd.clipboard` copies on release or on `y` (`Selection.Options` sets the modifiers a press
  needs, the copy key, and whether release copies). Escape, a click, a resize, or a change
  to the text under it clears it. Clicks and the press of a drag still reach the model.
  A line broken to fit is copied as the one line it was: those the frame itself wraps, and
  those of `viewport`, `pager`, `textarea`, `editor`, `markdown`, and `chat`, with the spaces
  dropped at the break put back. A view of your own marks its breaks with
  `term.width.Row.writeMarked` (or `wrapStyledMarked`, or `term.wrap_mark`); text beside
  other text stays on its rows unless a rectangle selects it alone.
- `Options.queries` asks the terminal for its colors (dark or light, `Rgb.isDark`), whether it
  knows a mode, and the kitty keyboard protocol; replies arrive as `.report` messages.
- `Program.Options.kitty_keyboard` asks the terminal for the kitty keyboard protocol, for
  unambiguous modifiers.

`tui.plain` asks questions as plain lines instead, for screen readers: numbered choices, y or
n, typed answers, nothing redrawn or colored, and escape sequences and control characters
in what it says left out (`Lines.say` for a line of your own). `tui.plain.wanted` reads
`ACCESSIBLE`, the variable `termancy ui` and the `prompts` component follow. `tui.run`
follows it too (`RunOptions.accessible` overrides it): a model with `pub fn askPlainly(*Model,
*tui.plain.Lines) !bool` is asked that way instead of drawn. `select`, `multiselect`,
`filter`, `combobox`, `confirm`, `input`, `textarea` (and `editor`), `table` (a row by number, then a
cell of it to change),
`filepicker` (a typed path), `datepicker` (a typed `YYYY-MM-DD`), `colorpicker` (a typed color), `diffview` (the diff in the unified format), `logview` (the lines shown), `chat` (the messages, then a typed one), `jsonview` (the document as JSON), `image` (its alt text), `calendar` (its marked dates read out), and
`form` have it; a model of your own can forward it to the component it wraps.

## Serving over SSH or the browser

`Program.runSession` (or `tui.runSession`) runs a program over a remote terminal, at the
session's size:

- an SSH session from `sys.ssh.Server`, so one binary serves a TUI to everyone who connects,
  as wish does;
- a browser's socket from `sys.web.Server`, which has the same session surface.

## Testing

`tui.testing.Driver` runs a model in memory with a virtual clock and screen. Unlike `Program`,
it owns its model, and frees it with the model's `deinit` when there is one: a `pub fn` of the
model, or of the model and an allocator. One of any other shape does not compile.

- It compares screens and output with golden files, and moves the clock until something
  shows (`advanceUntil`), as teatest does. `TERMANCY_UPDATE_GOLDEN=1` rewrites the files
  that differ, with a diff of each, and prints a frame that `expectFrame` or `expectScreen`
  did not expect as a literal to paste ([Snapshots](development.md#snapshots)).
- `click(zone_id, index)` clicks a zone's part wherever the frame put it; `zoneAt` finds
  it, `mouse` sends one event, and `drag(from, to)` presses, moves, and releases.
- `testing.Screen.writeSvg` draws what a test's terminal shows as an SVG image.
- `testing.monkey(Model, init, .{ .seed, .steps, .size })` drives a model with random
  events: keys from its keymap and the usual ones, clicks, drags, and the wheel anywhere and
  on its zones' parts, resizes, pastes, focus, and time passing, restarting it when it
  quits. After each event it checks that nothing failed, the `invariant` if given, and with
  `fit` that the frame fits the terminal (from `fit_size` up, for a model that needs some
  room; smaller terminals, down to `min_size`, are still tried); the testing allocator finds leaks. A failure
  prints the seed, the step, and the events to replay; `trace` prints them as they happen,
  for a panic. `zig build test` runs every component that runs on its own a little;
  `zig build monkey` runs them at length, seed after seed.

`tui.testing.Terminal` tests the built program in a real terminal instead, `main` included:
[the recipe](cookbook.md#testing-an-app-in-a-real-terminal).

## Components

Components are not part of `tui`. `termancy tui add select` copies `select.zig` (and
`list.zig`, which it needs) into your project. From then on the file is yours to change;
`termancy tui diff` and `termancy tui add` (which refuses to overwrite your edits) keep you in
touch with upstream. The comment each file starts with shows how to use it. `termancy ui demo <component>` runs one on sample data, and `--svg` draws
it.

To use one as it is, without a copy to look after, import them all as a module: in `build.zig`,
`.{ .name = "components", .module = termancy.module("components") }`, then
`const Input = @import("components").Input;` (or `Confirm`, `List`, ...). They change with
termancy's version then, and what they offer is not promised ([stability](stability.md#experimental)).

`termancy tui dev` runs your program while you edit it. Saving a source file builds it (with
`zig build --watch`: about a second) and puts the new program in the old one's place, on the
same terminal. When the build fails, the errors show in a pane under the program, which goes
on running. `termancy tui dev select` does the same for a component `termancy tui add` copied in,
by itself, on the sample data of `termancy ui demo`.

A program is stopped as when its terminal closes, so `tui.run` returns, and has a second to
save what the next one should start with. It is the state it keeps between runs anyway:

```zig
const saved = tui.state.load(Saved, init.io, arena, path) orelse Saved{};
var model: Model = .{ .tab = saved.tab };
const status = try tui.run(init.gpa, init.io, &model, options);
try tui.state.save(init.io, path, Saved{ .tab = model.tab }); // before acting on `status`
```

Everything the program and the terminal say to each other goes through as it is: keys, the
mouse, colors, pictures. `ctrl+\` ends both. The build looks for changes where the system
reports them, which a Windows drive under WSL (`/mnt/c`) does not; a change to `build.zig` starts
it again. `termancy tui dev -- -Doptimize=Debug -- --port 1` passes words to `zig build` and to
the program, `--exe` chooses one of several, and `-- -fincremental` can make builds faster (in
Zig 0.17 it did not always recover from an error). On Windows it compiles, but has not been
run yet; there the program gets ctrl+c instead of a closing terminal.

Components keep to the terminal, whose size they take from `.resize`: forward it to the ones
in a model, less what the rest of the view takes of it
([a list with a preview](cookbook.md#a-list-with-a-preview)). A `width` you set is bounded by it.
Text wraps or is cut with `…`, text inputs scroll sideways to the cursor, bars shrink, and a
table leaves out the columns farthest from the focused one (left and right reach them; h and
l in a `treetable`). `zig build monkey` checks this down to 6 columns by 8 rows, but for
`calendar` and `datepicker` (20 columns) and `colorpicker` (8 columns by 16 rows); below
that a frame may wrap or lose its last rows, and nothing crashes, at no size at all either.
A tab is four columns (`term.width.tab_width`), in a frame as where it is measured. A `form`
with more rows than there are scrolls to the focused field. `term.layout` has the parts to do the same: `narrower`, `beside` (a label
next to something that needs room), and `Flow` (items in rows, like words), with
`Style.paintWrapped`, `Style.paintCut`, and `Style.within`.

| component | |
|---|---|
| `confirm` | yes or no |
| `input` | a line of text, with suggestions |
| `textarea` | several lines, with line numbers, a text's tabs and `\r\n` kept; with `searchable`, find (ctrl+f) and replace (ctrl+r), each replacing one undo step |
| `list`, `select`, `multiselect`, `filter` | choosing from items; mouse clicks and the wheel |
| `combobox` | a line of text with a drop-down of the choices that match it, taken by keys or a click: one of them, or any text (`free_text`). Given, or loaded as you type by the model's `work`, once the typing pauses, only the last search's showing |
| `spinner` | |
| `progress`, `multiprogress` | gradients and spring animation |
| `table`, `tree`, `chart` | data: `table` sorts (a click on a title, or s), resizes columns (< and >, or a drag), and edits cells in place (enter, or a double click; text, numbers, choices, toggles, each checked; the program applies each `Edit`, and ctrl+z undoes it); sparklines, bars, braille line charts and scatter plots with axes and legends, and heatmaps in `chart` |
| `editor` | a code editor on `textarea`: highlighting (`term.highlight`, built-in languages or TextMate grammars) redone from what changed to where it is as before, line numbers, signs for the program's diagnostics with the cursor's line's message, matching brackets, auto-indent by spaces or tabs, and find and replace |
| `search` | a search bar to embed: smart case, regular expressions (`term.Regex`) or the text as typed, found as typed, the count ("3/17"), round either end, history (its `State`), and replacing one or all after a y; a host gives it its items' text (`searchItems`) and shows the matches. `pager`, `textarea`, `logview` (ctrl+f, beside its filter), and `diffview` have it; `table` and `tree` have the `searchItems` for a program to add it |
| `treetable` | a `table` whose rows have children: an outline in the first column that expands and collapses (keys, or a click on ▸ and ▾), children loaded when first opened (⋯ meanwhile), sorted among their siblings, filtered with their ancestors shown, and edited as a table's, by stable row ids |
| `pager`, `viewport`, `markdown` | scrolling areas; `viewport` embeds, both ways, glides with `smooth`, and has a `scrollbar` when asked, as `list` and `table` do; `pager` searches, with line numbers; `markdown` is a reader, which draws local pictures with `images` set |
| `paginator`, `tabs`, `help`, `split` | `split` lays out panes side by side or stacked, `tabs` switches views, `help` is the key bar |
| `stopwatch`, `timer` | |
| `filepicker` | permissions and sizes; files, directories, or both to choose |
| `form` | huh: inputs, texts, selects with filtering, multi-selects, confirms, files, notes, pages, conditions, and themes; `askPlainly` asks line by line for screen readers |
| `settings` | a `form` over an application's settings: a field per setting by its kind (text, number, toggle, choice; secrets masked), help, defaults as placeholders, groups as pages, current values filled in; only changes go to a save callback, whose refusal shows on the field. `examples/settings` builds it from a `cfg` settings type and saves with `Config.setInFile` |
| `prompts` | questions for a `cli.Flow`, asked with the components, or as plain lines with `ACCESSIBLE=1` |
| `shell` | a line editor with history and tab completion, for `cli.repl` |
| `toast` | notifications with a level, stacked in a corner, each expiring on its own tick |
| `palette` | a command palette over a `tui.Keymap`: fuzzy-find an action, see its keys, enter picks it |
| `calendar`, `datepicker` | a month or a year with marked dates, ranges, and today, month and weekday names from `tui.Messages`; `datepicker` chooses a date between a `min` and a `max`, by keys or a click |
| `diffview` | two texts compared side by side or unified (`term.diff`): changed words highlighted, line numbers, n/N between hunks |
| `image` | a picture in a box of cells, to fill, contain, or cover it: kitty (by id), iTerm2, sixel, or half blocks, or its alt text without a protocol; drawn again only when it moves |
| `logview` | a log fed line by line (`tui.sources.follow`): levels detected and colored, a typed filter, a lowest level, following the tail, a cap on lines kept |
| `jsonview` | a `std.json.Value` as a tree that folds: types colored, all of it searched (`search`), folded parts included, y and p copy a value or its path (as `termancy cfg get` takes it); only the rows on the screen are written. `termancy cfg view` is it over every configuration format |
| `chat` | a conversation: messages of a user, an assistant, and the system, Markdown or plain, each drawn as it arrives (`term.markdown.Stream`) with only those on or near the screen laid out; it follows the end until scrolled up; a box to write in (`textarea`), and y copies a message as it was written. It hands over what the user sends (`takeSent`) and knows no provider |
| `tooltip`, `menu` | a note beside the part the pointer rests on, after a delay; a context menu opened by a right click or shift+f10, with separators, disabled items, and shortcuts, chosen by keys, a click, or the pointer, closed by esc or a click outside |
| `hints` | keyboard hints, as vimium's: a key (ctrl+space) labels every clickable part of the screen (each zone's part) with home-row letters, and typing a label clicks it as the mouse would; `Hints.Wrap(App)` wraps a whole program |
| `devtools` | a panel over a running program, toggled by f12: the last frame's bytes and time (`Model.frameDrawn`, measured only for a model that declares it), the terminal's size and what it shows, the last messages, the focused part, and every clickable part underlined; `DevTools.Wrap(App)` wraps a whole program |
| `terminal` | a program in a pane on a pseudo-terminal (`term.Pty`, ConPTY on Windows) drawn by `term.vt`: colors, wide characters, the cursor; keys, pastes, and the mouse go to it while focused (ctrl+] releases it), the wheel scrolls back, resizes reach it, and how it ended shows and arrives as a message |
| `colorpicker` | the 16 colors, the 256, or any color by hue, saturation, and value or typed hex; the views follow the terminal's colors (`level`) |
