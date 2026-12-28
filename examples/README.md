# Examples

Each directory here is a small app with its own tests; `zig build examples` builds them, runs
their tests, and runs each once against its expected output. The doc comment at the top of
each `main.zig` lists what it shows and how to try it.

| example | shows |
|---|---|
| `first-app` | the code of [the guide](../docs/guide.md), checked word for word against it |
| `git-style` | nested command groups, persistent flags, typed positionals, aliases, bounds |
| `httpc` | the flag grammar: lists, split values, `Duration`/`ByteSize` flags, env secrets, `requires`, `exclusive`, renamed, deprecated, and hidden flags, `validate`, prompts for missing flags, help topics, `help --search`, response files, prefixes, middleware |
| `deploy` | a `cli.Flow` graph: a form, a probe, decisions, undo on failure, `--dry-run`, `-o json` step reports, `-v` logging, a Mermaid chart; asked through the `prompts` component at a terminal |
| `tasks` | translations with plurals, `--yes`, `--dry-run`, `-o json`, flag defaults from a file, user aliases |
| `kv` | an interactive shell with history and tab completion (`cli.repl` and the `shell` component), completion from data, plugins, generated docs, the pager, a private store in the data directory |
| `server-config` | layered configuration decoded into a struct, with each value's origin |
| `conf-d` | a `conf.d` directory merged across formats |
| `settings` | `cfg` tooling: variants, profiles, encrypted secrets, every problem located with a caret, JSON Schema, comment-preserving edits, diffs, migrations of old files in place, as a command and as a question |
| `buildlog` | a command's output streaming into the scrollback above a live status line, without the alternate screen: `Model.above`, `Cmd.stream` reading both pipes, the exit status passed on |
| `logs` | a log file followed as it grows (`tui.sources.follow`) in the `logview` component: levels colored, a typed filter, the lowest level, following the tail |
| `monitor` | a full-screen `tui` program from components (tabs, table, chart, spinner, progress), keymaps, timers, the mouse, and headless tests |
| `trips` | several screens on `tui.Stack`: components pushed over a list, each answer read from the screen that ended; a `combobox` that searches in the background as you type (`Cmd.after`, `Cmd.workLatest`) |
| `browse` | the program of the [TUI tutorial](../docs/tui-tutorial.md): a directory read in the background, a file on a second screen, what background work owns and who frees it |
| `lobby` | a guestbook served over SSH: `sys.ssh.Server`, `Program.runSession`, state shared between sessions, border titles and gradients, golden-file and scripted-session tests |
| `repos` | a real tool end to end: a config file under `REPOS_*` overrides, a first-run `cli.Flow` that keeps the file's comments, `list -o text\|json\|jsonl`, concurrent `git fetch` under `ctx.live`, a filterable TUI from components copied with `termancy tui add` (its `ui/` and `tui.zon`), served with `--web` |
| `oauth` | `login`, `logout`, and `whoami` against an OAuth 2.0 provider: `cli.auth`, `sys.login`, and the keychain joined, a request that renews its token, and a provider on the loopback to try it all with (`oauth demo`) |
| `ask` | an API that answers in pieces, as chat models do: server-sent events read with `sys.http`, their Markdown drawn as it arrives (`term.markdown.Stream`), `--debug-http` |
| `doctor` | `sys`: per-OS directories, CI detection, versions, path sandboxing, redacted logs, trace context, phase profiling |

The examples import the component registry as a module; a project copies the components in
with `termancy tui add <name>` instead, as `repos` did for its `ui/`.
