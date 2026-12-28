# Troubleshooting

Look for the message or the symptom. For what is not here, `cli.debug.command` adds a
`debug-info` command to your program that prints what a bug report needs.

## It does not compile

Messages about a command or a model name the type and what is wrong with it, in the first line
that starts with `error:`. The lines under it, up to `referenced by:`, are inside termancy; your
own file is near the end of those.

| The message | What to do |
|---|---|
| `unknown spec field 'sumary'; did you mean 'summary'?` | a misspelled field of `cli.command` |
| `no field named 'prot' in struct` | `cli.flags` or a spec names a field that your flags struct does not have |
| `cli: duplicate flag --port` | two flags are spelled alike, often one of a command's and one of a command above it |
| `cli: --help is reserved` | rename the field, or spell the flag otherwise with `.name` in `cli.flags` |
| `... is not a supported flag type` | a field of the flags struct that text cannot give: give its type a `parse`, or set `.internal = true` |
| `a handler's first parameter must be *cli.Context` | `run` is `fn (ctx: *cli.Context, flags: Flags) !void`, without `flags` when there are none |
| `Model has no view; a model needs ...` | the message has the declaration to add; it must be `pub` |
| `Model.update: it returns void; a model has it as ...` | return a `tui.Cmd`: `.none` when there is nothing to do |
| `Model.onStart is never called; the program calls start` | a hook under another name; [tui.md](tui.md#a-program) has them all |
| ``for messages of its own, the model declares `pub const Message = T;` `` | `update` takes `tui.Message(T)`, and the model does not say that `T` is its own |
| `no module named 'tui' available` | `termancy tui init --wire` adds it to your `build.zig` |
| `hash mismatch`, `unable to connect` | the dependency: `zig fetch --save <url>` again, or work from a clone with `termancy cli init --module-path <dir>` |

A new Zig can need a new termancy: each release names the one it builds with
([stability](stability.md)).

## It stops when it starts

- **`this needs a terminal`** (`error.NotATerminal`): there is no terminal to
  draw on, as in CI, a cron job, or an editor's output pane. (A pipe is fine: `tui` draws on the
  terminal itself.) A program that should work there too sets `.snapshot_out`
  ([tui.md](tui.md#running)).
- **`returned Cmd.work but has no work`**, or `stream`, `handoff`, `clipboard`: the model returns
  a command that is done by a function of its own, and does not have it, or not as `pub`.
- **A setting has no effect**: a command with `.settings` says in its `--help` which file and
  variables it reads; `termancy cfg schema check <schema> <file>` finds misspelled keys. In your
  own loader, `.unknown = .reject` in `decode`'s options makes one an error.

## The screen is wrong

- **Text from elsewhere appears over the program**: something wrote to the terminal while the
  program had it: a `std.debug.print`, a library's log, a child process. Send them to a file:
  `app 2> log.txt`, and `tail -f log.txt` in another terminal.
- **No colors, or the wrong ones**: `NO_COLOR` turns them off, and `TERM` and `COLORTERM` say how
  many there are; `COLORTERM=truecolor` asks for all. Over SSH and in tmux those are often not
  passed on.
- **Borders and columns do not line up**: the terminal draws some character wider or narrower
  than Unicode says, usually an emoji or an icon of a special font. Try without it.
- **The view is cut off**: it has more rows than the terminal. `.resize` says how many there are;
  give the rest to the part that scrolls (`list.height`, `viewport.height`).
- **Text cannot be selected with the mouse**: a program with `Options.mouse` gets the mouse
  itself. Most terminals select while shift is held, or set `Options.selection`.
- **The terminal stays odd afterwards**: the program was killed (`kill -9`) before it could put it
  back. Type `reset` and enter.

## Keys

- **shift+enter, ctrl+i, and the like do not arrive**: most terminals send the same bytes for them
  as for enter and tab. `Options.kitty_keyboard` asks those that can to tell them apart; give
  every action a key that works without.
- **alt does nothing**: on macOS, set the terminal to send option as alt (meta).
- **ctrl+s or ctrl+c do not arrive**: ctrl+c ends the program, on purpose. If ctrl+s is lost
  before it comes to the program, tmux or the terminal has taken it.

## Tests

- **A driver test hangs**: `tui.testing.Driver` does background work at once, to its end, so a
  `stream` that has none (a followed file, an open socket) never returns. Test that part by
  itself, and give the model its messages with `driver.send`.
- **A test of the real terminal says `TestTimeout`**: it prints the screen as it was. A prompt or an
  error is usually on it. `Options.timeout` is how long it waits.
- **Any test hangs**: `zig build test --test-timeout 30s` ends it and says which it was.
- **A leak is reported**: the allocation's stack trace follows it. A message that arrived is the
  model's to free, in `deinit`; one that did not is given to `dropped`
  ([the tutorial](tui-tutorial.md#4-work-in-the-background)).

## Windows and WSL

- **Accents and boxes come out as other characters**: use Windows Terminal rather than the old
  console window.
- **`AccessDenied` from `zig build` in WSL, in a directory under `/mnt/c`**: Zig's cache does not
  get along with Windows drives there. Keep it on the Linux side: `zig build --cache-dir
  ~/.cache/my-app`.
- **`termancy tui dev` or `--watch` does not see a change under `/mnt/c`**: Windows drives do not
  report changes to Linux. Keep the project on the Linux side, as in `~/src`.
