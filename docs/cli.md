# `cli`

Command-line applications from typed declarations: command trees, flags decoded into structs,
help, typo suggestions, shell completion, generated docs. The role [cobra] plays in Go.

[cobra]: https://github.com/spf13/cobra

- [Commands](#commands)
- [Positionals](#positionals)
- [Handlers and `Context`](#handlers-and-context)
- [Flags](#flags)
- [Built-in commands and flags](#built-in-commands-and-flags)
- [Per-command options](#per-command-options)
- [`App` options](#app-options)
- [Flows](#flows)
- [Translation](#translation)
- [Testing an app](#testing-an-app)

## Commands

Commands are data: `cli.command(.{ ... })` runs at compile time and yields a plain
`cli.Command` that help, completion, and docs walk without running anything.

| spec field | |
|---|---|
| `name`, `summary`, `description`, `aliases`, `examples` | what help shows |
| `group` | the help heading the command is listed under |
| `hidden`, `deprecated` | not listed / a notice when used |
| `topic` | a help page, not a command |
| `flags`, `persistent_flags` | the command's flags ([below](#flags)); persistent ones are inherited by descendants |
| `args` | positionals ([below](#positionals)) |
| `settings` | a field of the flags read from configuration too ([below](#settings)) |
| `subcommands` | child commands |
| `run` and the hooks | [handlers](#handlers-and-context) |

An example line starting with `$ ` is followed by what it prints, which help shows under
it and `cli.testing.checkExamples` checks ([below](#testing-an-app)). Descriptions and topics
may be Markdown, rendered at a color terminal with `App.markdown_help = cli.help.markdown`.

Mistakes such as a duplicate flag, a flag group naming a field the struct lacks, or an option
on a field it does not fit are compile errors.

## Positionals

Either counted words or a typed struct:

- **Counted:** `.args = .{ .min, .max, .usage }`. `.interspersed = false` stops flag parsing at
  the first one; `.passthrough = true` hands everything after `--` to `ctx.passthrough`
  untouched.
- **Typed:** `.args = SetArgs`, with `const SetArgs = struct { key: []const u8, value: ?[]const u8 =
  null };`, decodes like flags. Name the struct, as the handler takes the same type.
  The usage line, counts, completion of enums, and docs are derived from the struct;
  `cli.args(Args, Specs, .{ .fields = .{ .key = .{ .name = "k", .prompt = "Key" } } })` adds
  help and checks from specs, and per field a `.name`, a `.complete`, and a `.prompt`.

## Handlers and `Context`

A handler is one of:

```
fn (*cli.Context) !void
fn (*cli.Context, Flags) !void
fn (*cli.Context, Args) !void        // with typed positionals and no flags
fn (*cli.Context, Flags, Args) !void // with both
```

Hooks run in this order, and `cleanup` (`fn (*cli.Context) void`) runs after all of them, whether
they failed or not. Ctrl-C ends the process at once, without it, unless the app has
`App.cancel_on_interrupt`:

```text
persistent_pre_run (root first) → pre_run → run → post_run → persistent_post_run (leaf first)
```

`Context` carries:

| | |
|---|---|
| `io`, `gpa`, `arena`, `environ` | the run's I/O, allocators (the arena is per invocation), environment |
| `out`, `err` | standard output and error |
| `color`, `err_color` | how many colors `out` and `err` take: `.none` in a pipe and with `NO_COLOR` ([below](#color)) |
| `args`, `path` | the arguments and the command path |
| `ctx.data(*T)` | typed app data |
| `ctx.flags(T)` | any visible flags struct, from the command line, the environment, and `App.defaults` |
| `ctx.fail(fmt, args)` | fail with exit 1 |
| `ctx.usageError(fmt, args)` | fail with exit 2 and a pointer to the command's help |
| `ctx.configError(fmt, args)` | fail with exit 78: the configuration cannot be used |
| `ctx.report(.{ .code, .message, .hint, .docs, .context, .kind })` | a structured error ([below](#structured-errors)): exit 1, 2, or 78 by `.kind` |
| `ctx.exit(status)` | any other status |
| `ctx.warn` | a warning, silenced by `-q` |
| `ctx.parallel(tasks, .{ .jobs = 4 })` | runs tasks at once, each with a line on standard error (a spinner, then ✓ or ✗ and how long it took) and its output kept apart: the failed ones' written in full at the end, or each after its line where nothing is redrawn (a pipe, CI). `-q` writes only the failed ones, `-v` every one; Ctrl-C under `cancel_on_interrupt` cancels the rest. Returns each task's outcome, error, output, and duration, and a status (0, 1, or 130) |
| `ctx.lock(name, .{ .wait = false })` | one process at a time from here to the command's end: a file lock in the app's runtime directory; another process holding it fails the command, naming its process id |

### Color

`out` and `err` are written as you write to them, so say what the terminal takes:

```zig
const warm: term.Style = .{ .fg = .hex(0xff8700), .bold = true };
try warm.renderFor(ctx.out, ctx.color, "warm"); // plain text in a pipe, or with NO_COLOR
```

`Style.paint` does not ask, and is for `tui` views, whose frames are lowered as they are drawn.
Help and messages take their look from `App.theme`.

## Flags

Flags are struct fields. What each field means comes from `field` specs, shared with `cfg`;
how it is spelled on the command line comes from `cli.flags`' options:

```zig
const ServeFlags = struct {
    port: u16 = 8080,
    tags: []const []const u8 = &.{},
    verbose: u8 = 0,
};

const Specs = field.Set(.{field.Spec(ServeFlags){ .fields = .{
    .port = .{ .help = "Port to listen on", .checks = &.{ .min(1), .from(notReserved) } },
    .tags = .{ .help = "Labels", .each = &.{.minLen(1)} },
} }});

const serve_flags = cli.flags(ServeFlags, Specs, .{ .fields = .{
    .port = .{ .short = 'p', .env = "PORT" },
    .tags = .{ .name = "tag", .split = ',' },
    .verbose = .{ .short = 'v', .count = true },
} });

const serve = cli.command(.{ .name = "serve", .flags = serve_flags, .run = run });
fn run(ctx: *cli.Context, flags: ServeFlags) !void { ... }
```

A plain struct works too (`.flags = ServeFlags`): every field a flag under its own name.

**What a field means** (`field.Spec`; see the `field` library):

| spec | effect |
|---|---|
| `.help` | help text, also in docs and in `cfg`'s schema |
| `.checks = &.{ .min(1), .max(64) }` | checks on the value: `.min`, `.max` (numbers, or types with `order`), `.minLen`, `.maxLen`, `.oneOf` (strings), `.glob`, and `.from(fn)` for your own |
| `.each` | checks on each element of a list |
| `.secret` | never echoed: redacted in help, docs, messages, and `ctx.secretValues` |
| `.deprecated = "use --x"` | accepted, with this notice when used |
| `Spec(T).checks` | checks across the struct's fields |

A check is a plain function, `fn (V, *std.Io.Writer) !void`, that writes why a value is
wrong and returns `error.Invalid` (`field.fail` does both). Specs are keyed by type: one
`field.Spec(Listener)` applies wherever a `Listener` is, nested or listed.

**How a field is spelled** (`cli.flags` options, per field):

| option | effect |
|---|---|
| `.short = 'p'` | `-p` spelling |
| `.name` | long name (default: field name in kebab case) |
| `.value_name` | placeholder in help |
| `.env = "PORT"` | read the variable when the flag is absent |
| `.count = true` | integer field counts occurrences (`-vvv`) |
| `.split = ','` | list field also splits each value |
| `.hidden` | accepted, not shown |
| `.aliases = &.{"colour"}` | other names, for renames that keep scripts working |
| `.requires = &.{.cert}` | sibling fields that must be given with this one |
| `.complete = .from(fn)` | values for shell completion, beyond an enum's choices, or `.files("toml")` / `.directories`; `.settings(Settings, Specs)` completes `key=value`, for a `--set` flag say: the settings' keys with their help, then a bool's or an enum's values |
| `.prompt = "Port"` | ask for a missing required flag when the run is interactive |
| `.from_file = true` | for a `.secret` flag: `--token -` reads it from standard input, and an added `--token-file path` from a file. See [Secrets off the command line](#secrets-off-the-command-line) |
| `.feature = "APP_BETA"` | hidden until the feature is on |
| `.internal = true` | state, such as a flow's, that is not a flag |

Beside `.fields`, `.env_prefix = "APP"` gives every flag the variable `APP_` and its name in
SCREAMING_SNAKE (`--dry-run` reads `APP_DRY_RUN`; `"APP_"` works too, and `APP` is the
spelling `cfg` takes), and `.exclusive`, `.together`, and `.one_required` take groups of fields:
`.exclusive = &.{&.{ .json, .yaml }}`. `.naming = .preserve` keeps the fields' snake_case
names (`--dry_run`, groups joined with `_`: `--cache_dir`) instead of kebab case; a
field's `.name` and a group's `.separator` still win. A bool is negated by `--no-x` or
`--no_x` under any naming (`--no_x` is the `.preserve` spelling); a flag really named `no_x`
wins over the negation.

### Secrets off the command line

A value typed after `--token` ends up in the shell's history and in the process list. With
`.from_file = true` on a flag whose spec is `.secret`:

```sh
pass show api | app login --token -
app login --token-file ~/.config/app/token     # `-` is standard input here too
```

The value read is the flag's from then on: checked, counted as given for a required flag or a
constraint, decoded, and redacted wherever a typed one is (`ctx.secretValues`, crash reports,
usage errors). It wins over the flag's variable, as a typed one does. One line break at the end is
dropped. An empty value, one over 64 KiB, and one holding a NUL byte are usage errors (exit 2),
as is giving both `--token` and `--token-file`.

- Only the command line is read this way: `APP_TOKEN=-` and a `-` in a configuration file are
  the value `-`. On the command line a value that really is `-` has to come from a file.
  Flags without `.from_file` take `-` as they always did.
- Standard input has one reader. A second flag or an argument that is `-`, or a command with
  `.reads_stdin = true` in its spec (one that reads it without being told by `-`), is a usage
  error naming both. Afterwards `ctx.in` is null and nothing prompts.
- A terminal is refused: typing there would show the value. Leave the flag out and give it a
  `.prompt`, which asks without echo. Lines typed or piped into a `cli.repl` shell cannot
  read standard input either; `--token-file` works there.

For a file named by an argument, `ctx.readInput(path, limit)` reads it, or standard input for `-`,
and `ctx.readPiped(limit)` what was piped in when no file is named (null at a terminal). Both stop
at `limit` bytes and fail with a message that names the file.

### Types and spellings

**Types:** `bool`, integers (`0x`, `0o`, `0b` accepted), floats, `[]const u8`, enums, `?T`,
`[]const T` (repeatable), and any type with `pub fn parse([]const u8) !T`, such as
`cli.When` (`--since "2 days ago"`, `--at "tomorrow 9am"`; the handler calls
`resolve(now, zone)`, see [field.md](field.md#times-people-type)). A field without a
default and without `?` is required. A struct field is a group of flags named after it
(`--public-port`; `.name` renames the prefix, `.name = ""` drops it). A tagged union is a
choice: `--storage s3` names the variant, and its fields are a group under it
(`--storage-s3-bucket`, which also picks `s3`; naming another variant too is an error).

**Spellings:** `--port 80`, `--port=80`, `-p80`, `-vvp 80`, `--no-force`, `--`.

**Checks:** a value given is checked as it is parsed, against its type and its field's
checks; a failure is a usage error naming the flag. Checks that need the whole value (across
fields, or a list's own) run once every flag is parsed, before the command's hooks, and every
failure is reported. Unknown commands, flags, and enum values get "Did you mean" suggestions.

### Settings

A command whose flags are settings read from configuration too names their field and a
loader:

```zig
const Flags = struct {
    config: ?[]const u8 = null,
    settings: Settings = .{}, // --port, --workers, ...: every setting is a flag
};

const serve = cli.command(.{
    .name = "serve",
    .flags = cli.flags(Flags, Specs, .{ .fields = .{ .settings = .{ .name = "" } } }),
    .settings = .{
        .field = .settings,
        .load = load, // fn (*cli.Context) !Settings, usually with cfg
        .sources = cfg.sourcesOf(settings, .{ .file = "app.toml", .env_prefix = "APP" }),
    },
    .run = run,
});
```

The loader layers the flags over the file and the environment (`ctx.changedFlags()` gives
each its field's path as its configuration key), and the handler gets what it returns. Its
flags are never required on the command line, and their checks are the loader's to run;
`.sources` lets help say where else each can be set. In the loader,
`config.nameFlags(try ctx.flagKeys(), .{})` lets a missing key's message name its flag,
`config.askWith(ctx.settingsAsker())` asks for it at a terminal with the flag's `.prompt`,
and `ctx.configError` reports a configuration that cannot be used with exit status 78.
[examples/server-config](../examples/server-config/main.zig) does all of it.

## Structured errors

`cli.Problem` is an error a person or a script can act on: a stable `code` (`E0012`), the
`message`, a `hint`, a `docs` link, and `context` pairs. `ctx.report(problem)` prints it
and returns the error of its `.kind` (`.failure` 1, `.usage` 2, `.config` 78), so a
handler ends with `return ctx.report(...)` as with `ctx.fail`:

```zig
return ctx.report(.{
    .code = "E0012",
    .message = try ctx.tr("cannot reach {0}", .{url}),
    .hint = "check the proxy settings",
    .docs = "https://example.com/errors/E0012",
    .context = &.{.{ "url", url }},
});
```

At a terminal it is brief: `app: E0012: cannot reach ...`, then `  hint: ...` and
`  see <link>`. Under `-o json` or `-o jsonl` it is one line of JSON on standard error,
`{"error": message, "code": ..., "hint": ..., "docs": ..., "context": {...}}`, the same
`error` key `ctx.fail` writes, with the keys that have no value left out. `fail`,
`usageError`, and `configError` are unchanged. `cli.problem.explainCommand(&table)` makes
`explain [code]`, which prints a code's long explanation from a table the app writes
(`cli.problem.Explanation`: `code`, `summary`, `text`, `docs`), lists the codes without
one, finds `E12` for `E0012`, and suggests the nearest code for a typo.

## Built-in commands and flags

- **Help:** `-h/--help` everywhere, `help [command...]`, and `help --search <words>` (the
  commands that mention them). Help wraps to the terminal's width, bolds headings on a color
  terminal, and lists help topics and plugins; `App.help_sections` replaces its header, usage,
  or footer.
- **Quiet:** `-q/--quiet` everywhere.
- **Version:** `-V/--version` when the app has a version. `cli.version.string(.{ .version,
  .commit, .date })` formats it from `build.zig` options.
- **Completion:** `completion <bash|zsh|fish|powershell|nushell>` (`cli.complete.command`,
  mountable anywhere; set `App.completion_command = false` to move it), and `completion install
  [shell]` writes the script where the shell loads it by itself (for PowerShell and nushell it
  says what to run instead). Scripts call back into the binary, so they never drift from the
  tree. A completer, `fn (*cli.Context, prefix: []const u8) ![]const cli.Candidate` in
  `.complete`, offers values computed at run time; it receives the flags and arguments typed so
  far, so `termancy cfg -c prod.toml get <TAB>` completes the keys of `prod.toml`.
- **Docs:** `cli.docs.write` renders Markdown, a man page, HTML, or JSON (the whole tree, shaped
  for tool schemas). `cli.docs.writeManTree` writes one man page per command, with an
  ENVIRONMENT section for the variables its flags read and an EXIT STATUS section
  (`App.exit_statuses` adds the app's own codes, a command's `.exit_statuses` its own).
  `cli.docs.command` mounts it as `docs`. Two JSON exports can be
  [compared](#breaking-changes).
- **Bug reports:** `cli.debug.command` mounts `debug-info`, which prints Markdown to paste
  into an issue: the version, the operating system, the terminal and what it can do, the
  locale, and the app's environment variables (those its flags read and those starting with
  `APP_`; values only for variables a non-secret flag reads). `cli.debug.commandWith(.{
  .sections = &.{.{ .title = "Configuration", .write = f }} })` adds the app's own sections,
  such as `cfg.Config.writeExplained` (each key, its value, and where it came from, secrets
  redacted). A copy of the command can be renamed or hidden.
- **Tools for language models:** `cli.mcp.command` mounts `mcp`, a Model Context Protocol
  server on standard input and output, or over HTTP with `sys`. See [MCP](#mcp).
- **Installing:** `cli.install.command` and `cli.install.uninstall_command` mount `install`
  and `uninstall`. `install` copies the running executable into the user's own directory
  for programs (`$XDG_BIN_HOME` or `~/.local/bin`; `~/.local/bin` on macOS;
  `%LOCALAPPDATA%\Programs\<app>` on Windows), or `--dir`. When that is not on `PATH` it
  prints the line to add to the shell's startup file (zsh, bash, fish), and at a terminal
  asks before adding it; it never changes the file unasked, and `--no-path` says nothing.
  `--completions` installs the completion script for `$SHELL` (as `completion install`
  does) and `--man` the man pages into `$XDG_DATA_HOME/man/man1`. What it writes is listed
  in `install.manifest` in the app's state directory; `uninstall` deletes exactly those
  files, takes the `PATH` line back out, and deletes the list (`--dry-run` says what it
  would). On Windows a running program cannot delete itself, so uninstall names the file
  left.
- **Logging in:** `cli.auth.commands(Hooks)` makes `login` (with `--device`), `logout`, and
  `whoami` out of the functions of `Hooks`; `cli.auth.Ui` shows where to go, and
  `cli.auth.explain` tells what a login's errors mean, in the app's other commands too. The
  login itself can be `sys.login`, OAuth 2.0 with the tokens in the keychain
  ([cookbook](cookbook.md#logging-users-in)).
- **Crash reports:** `pub const panic = cli.crash.handler(.{ .issues_url = "..." })` in the
  root source file puts the terminal back on a panic, saves a report (the version, the
  system, the command line with secret flags' values redacted, the message, and the stack
  trace) to `crash-<seconds>.txt` (`-2` and so on after another in that second) in the app's state directory, prints its path and where
  to report it, and exits with status 70.
- **Exit statuses:** 0 success, 1 failure, 2 usage error, 78 configuration error
  (`ctx.configError`), 141 when stdout closes early (`app | head`). `App.error_status` can map
  errors to others.

## Per-command options

Spec fields, each adding only what it names:

| spec field | adds |
|---|---|
| `.confirm = "Delete it?"` | asks first, and `-y`/`--yes`; without a terminal it refuses rather than hangs. `.confirm = true` adds only `-y`/`--yes`, and the handler asks with `ctx.confirm(fmt, args)` |
| `.dry_run = true` | `--dry-run` and `ctx.dry_run` |
| `.resumable = true` | `--resume`, for a flow run with `runResumable`. See [Resuming a flow](#resuming-a-flow) |
| `.watch = .args` | `--watch`, which runs the command again when files change. See [Watching files](#watching-files) |
| `.output = true` | `-o`/`--output text\|json\|yaml\|jsonl` and `ctx.render(value)`: a table for a list of structs (columns picked and named by the struct's `pub const text_columns`), JSON, YAML, or one JSON object per line. A `std.json.Value` is shown as what it holds. `ctx.rows(Row)` does it [for rows as they come](#rows-as-they-come). Under `-o json` errors are JSON too, `{"error": ..., "hint": ...}` on standard error |
| `.columns = Row` | with `.output = true`, when what `ctx.render` gets is a list of the struct `Row` (or one): `--fields name,size`, `--sort size` or `-size`, and `-o csv`. See [Choosing columns](#choosing-columns) |
| `.reads_stdin = true` | says the command reads standard input itself, so `--token -` ([above](#secrets-off-the-command-line)) is refused with it |
| `.mcp = .{}` | the command is a tool of `cli.mcp.command`, with hints such as `.read_only = true`. See [MCP](#mcp) |
| `.logging = true` | `-v` (more each time) and `--log-level`, on the command and every one under it, for `ctx.log(.debug, ...)` |
| `.feature = "APP_BETA"` | hides the command until the feature is on |

Under `App.run` each line a handler writes to `ctx.err` shows at once, without a flush.

### MCP

```zig
const list = cli.command(.{
    .name = "list",
    .output = true,
    .mcp = .{ .read_only = true },
    .run = runList,
});
const root = cli.command(.{ .name = "app", .subcommands = .{ list, cli.mcp.command } });
```

A client configured to start `app mcp` then has the tool `app_list`. Nothing is offered that
does not say `.mcp`. Its fields are the hints the protocol has for clients deciding what to ask
the user: `.read_only`, `.destructive`, `.idempotent`, `.open_world`, and a `.title`; what is
left out is not sent, and clients then assume the worst.

- **Arguments** are the command's flags and positionals, by name, with their types, enums,
  bounds, defaults, and help in the tool's schema. Positionals without a struct type are one
  array, `args`. `--dry-run`, `--fields`, and `--sort` are arguments; `--output`, `--yes`,
  `--color`, `-v`, and `--log-level` are not.
- **Secrets** are never arguments, nor are their `--<name>-file` flags. The server refuses to
  start when given one either way, since it would end up on the commands' command lines: set the
  flag's variable, which the commands inherit.
- **Persistent flags given to the server** (`app --profile dev mcp`) hold for every call, and
  are then not arguments.
- **Confirmation:** nobody is there to answer, so a command with `.confirm` cannot have `.mcp`,
  a compile error, unless it says `.mcp = .{ .skip_confirmation = true }`. A call then runs it
  with `--yes`. A handler that calls `ctx.confirm` without `.confirm` refuses, as in any run
  without a terminal.
- **A call is a process**, the app's own executable: a panic, a `chdir`, or a write around
  `ctx.out` stays in it, and canceling a call can end it. Values are passed as
  `--name=value` and after `--`, so none can become another flag. Standard input is empty, and
  `CLI_MCP` (`cli.mcp.variable`) is in the environment, for what a command should not do for a
  model, such as send a file that it names.
- **The result** is standard output, then standard error when there is any, as text without
  escape sequences. A command with `.output` runs with `-o json`, and its result is also the
  call's structured content (for clients of older revisions only when it is an object, not a
  list). A non-zero exit status or a usage error is a failed call, which the model reads and can
  correct. When a command ends but leaves something in the background that holds its output, the
  result is what came within half a second.
- **Limits:** a message is at most 4 MiB, and 8 calls run at once. A command that writes over
  1 MiB is stopped and the call fails. `cli.mcp.commandWith(.{ .max_output = ..., .max_calls =
  ..., .instructions = "..." })` changes the last two and tells the model what the tools are for.
  There is no time limit unless you set `.timeout` there; clients cancel. A command is stopped
  with what it started: SIGTERM, and SIGKILL two seconds later; at once on Windows.
- **Fewer tools for one run:** `.filter = onlyReads` asks a function of yours, once per tool when
  the server starts, whether to offer it: by the server's flags, environment, or data. One left out
  is neither listed nor callable.

  ```zig
  fn onlyReads(ctx: *cli.Context, _: []const u8, command: *const cli.Command) bool {
      return !ctx.environ.contains("APP_READ_ONLY") or command.mcp.?.read_only == true;
  }
  ```
- **Fewer flags:** `.flag_filter` asks the same about each flag of the tools offered. One left out
  is unknown to the client, and refused if sent; it keeps the value the server was started with,
  or its default. For flags people should see and a model should not set (`--force`, a path to
  write to); `.hidden` and `.secret` ones are never offered.
- **Progress:** `ctx.progress(done, total, "Uploading")` (`total` may be null) tells a client that
  sent a `progressToken` with the call how far it is, ten times a second at most. In any other
  run it does nothing. It travels on standard error behind a random key made for the call, and
  the server takes it out of the result and writes the notification itself, so output that looks
  like a report, or like protocol, stays output.
- **Resources:** things for the client to read, each what one of the app's commands prints:

  ```zig
  const mcp = cli.mcp.commandWith(.{ .resources = &.{.{
      .uri = "app://config",
      .name = "config",
      .mime_type = "application/json",
      .args = &.{ "config", "show", "-o", "json" },
  }} });
  ```

  They are listed as given and read by exact URI; the command runs as a call does (same limits,
  same process, the server's persistent flags) but need not have `.mcp`. Its output is sent
  unchanged, in base 64 when it is not UTF-8, so name only commands that change nothing and
  redact their secrets. One that fails is an error with what it wrote to standard error. The
  server refuses to start when the command does not exist, asks for confirmation, or reads
  standard input. No templates and no change notifications.
- **The end of standard input** ends the server. Calls already received have one second to finish
  and be answered, so `printf ... | app mcp` works; those still running then are stopped
  without an answer.
- **Signals:** SIGTERM, SIGHUP, and SIGINT stop the running calls with what they started, SIGKILL
  following after one second here, and the server exits with 128 and the signal's number (143 for
  SIGTERM). After SIGKILL to the server, nothing can. On Windows a program is not asked to end:
  the calls are in job objects that end with the server, `TerminateProcess` included.
- **Revisions:** 2026-07-28, and 2025-11-25 and 2025-06-18 for clients that open with
  `initialize`.

To have flags on the serving command, or set something up first, write the command yourself and end
it with `cli.mcp.serveStdio`, which takes the same options:

```zig
const Flags = struct { cache: []const u8 = "cache.db" };
const mcp = cli.command(.{ .name = "mcp", .flags = Flags, .reads_stdin = true, .run = serve });

fn serve(ctx: *cli.Context, flags: Flags) !void {
    try fill(ctx.io, flags.cache);
    try cli.mcp.serveStdio(ctx, .{ .instructions = "Look before you change." });
}
```

`.mcp` cannot be given to a command with `.reads_stdin` or `.passthrough`. The server refuses to
start when two commands would have the same tool name (`a b_c` and `a_b c`).

#### Over HTTP

The same tools, for an app that is hosted, over MCP's Streamable HTTP. `cli` stays off the
network: the transport is `sys.mcp.Server`, and a command of your own puts the two together.

```zig
const Flags = struct { port: u16 = 8080, serve_token: ?[]const u8 = null };

fn serve(ctx: *cli.Context, flags: Flags) !void {
    var server: sys.mcp.Server = try .listen(ctx.io, .{
        .address = .{ .ip4 = .loopback(flags.port) },
        .auth = if (flags.serve_token) |token| .{ .token = token } else .new_token,
    });
    defer server.deinit(ctx.io);
    try ctx.err.print("{f}\n", .{server}); // the URL and, when it was made here, the token
    try ctx.err.flush();
    try cli.mcp.serveOver(ctx, .{}, &server);
}
```

`cli.mcp.serveOver` takes the options of `commandWith`, and what is said above holds: a call is a
process, with the same limits, stopped with what it started when it is canceled, when its
client hangs up, and on a signal to the server. All callers share the 8 calls at once, and the
server's own environment and user. A secret flag of the serving command (declare the token as
`.secret = true`, with a variable) is taken for the transport's: it and its variable are kept
from the tools. `transport` can be anything with
`serve(gpa, io, host: *cli.mcp.Host) !void`, which calls `host.handle` for each message.

Who may call, and what a request can do: [sys.md](sys/mcp.md). For HTTPS, set
`.tls` ([sys.md](sys/web.md#tls)). Read [SECURITY.md](../SECURITY.md#before-you-rely-on-it) before you listen on anything but the
loopback.

### Choosing columns

```zig
const Entry = struct { name: []const u8, size: u64, modified: ?i64 = null };

const list = cli.command(.{
    .name = "list",
    .output = true,
    .columns = Entry,
    .run = runList, // ends in ctx.render(entries), for every format
});
```

- `--fields name,size` keeps only these fields, in this order (a name given twice counts
  once), in every format. Without it each format writes what it did before: text the
  `text_columns`, the others every field.
- `--sort size` orders the rows by value: numbers as numbers, strings by their bytes, enums
  as declared, and a type with `order(a, b) std.math.Order` by that. `--sort -size` is
  descending. Rows with no value (null, NaN) come last both ways, and equal rows stay in the
  order the command gave. Lists and nested structs have no order and are not accepted.
- `-o csv` is RFC 4180: a header of field names, one record per row, CRLF line ends, quotes
  where needed. A null is an empty cell, and a list or a nested struct is its JSON.

Names are known at compile time, so a wrong one exits 2 with "Did you mean" before the command
does any work, and completion offers them, after a comma too. Only top-level fields can be
named.

One struct (`ctx.render(entry)`) takes `--fields` and `-o csv` (a header and one record);
`--sort` has nothing to order. Anything else given to `ctx.render` is written as before when
none of the three was given, and is a usage error (exit 2) when one was. A row type with its own
`jsonStringify` does not compile here: it may hide fields that choosing them would show.

`ctx.output` stays `.text` for `-o csv`, so existing switches over it keep compiling. A handler
that writes its own text for people must first check that `ctx.selection` is null.

**CSV and spreadsheets:** a cell starting with `=`, `+`, `-`, or `@` is written unchanged, and a
spreadsheet that opens the file may run it as a formula. The usual fix, a `'` in front, would
corrupt the data for every other reader (each negative number among them). Import output that
holds untrusted text as text columns.

### Watching files

```zig
const lint = cli.command(.{ .name = "lint", .args = LintArgs, .watch = .args, .run = runLint });

const build = cli.command(.{ .name = "build", .watch = sources, .run = runBuild });

fn sources(ctx: *cli.Context) ![]const []const u8 {
    return if (ctx.args.len > 0) ctx.args else &.{ "src", "build.conf" };
}
```

`app lint --watch src` runs the command, waits until something under `src` changes, and runs it
again, until Ctrl-C.

- **What is watched:** `.args`, the positionals, or what a function returns, asked again before
  each run. No paths mean the working directory. A directory stands for every file under it,
  but for hidden ones (names that start with a dot) and those git ignores: by `.gitignore`
  files, the repository's `info/exclude`, and the user's own file where git has it by default
  (`~/.config/git/ignore`; `core.excludesFile` is not read). A file git tracks although a rule
  ignores it is left out as well. A path that is named is watched, ignored or not; in an ignored
  directory that is named, only the rules for what is in it still leave files out. A path need
  not exist yet.
- **Each run is a new process** of the app with the same arguments and no standard input, so it
  cannot ask: give what it needs as flags, and `--yes` where it confirms. `ssh` or `sudo` asking
  for a password in it at `/dev/tty` stops it on POSIX.
- **Changes** count once the files have been quiet for 100 ms, or after a second without such a
  pause. The run still going is stopped together with what it started: `SIGTERM`, then
  `SIGKILL` after two seconds. `cleanup` hooks do not run for it.
- After each run a line on standard error says that it waits, and the exit status when that was
  not 0. `-q` leaves out the line after a success.
- **Ctrl-C**, `SIGTERM`, and `SIGHUP` stop the run and exit with 128 and the signal's number.
- **Contents are compared**, so saving a file as it was runs nothing (files over 1 MiB go by size
  and time). A command that ends by writing among the files it watches runs once more, and then
  rests if it wrote the same again. One that goes on after such a write is stopped by it, and
  one whose output is new each time, with a date in it say, never rests: return paths without
  the output, or have git ignore it. Every file watched is looked at after each change, and
  every five seconds.
- The kernel's notifications are used where there are any; network file systems are looked at
  each second.
- An MCP client is not offered `--watch`, `cli.testing` runs the command once, and WASI, without
  processes, refuses it.

### Rows as they come

`ctx.render` needs the whole list. For rows that come one after another, a paged API's say,
`ctx.rows` writes the same bytes as they come:

```zig
fn runList(ctx: *cli.Context) !void {
    const rows = try ctx.rows(Repo);
    while (try api.nextPage()) |page| try rows.write(page.repos); // page may be reused after
    try rows.end();
}
```

- `jsonl`, `csv`, `yaml`, and `json` show each `write` at once; the JSON array is closed at the
  end. `--fields` holds as for `ctx.render`, with `.columns` or without.
- `text` lines its columns up by the first 100 rows, which are held back until there are as many
  or the list ends. A later cell that is wider moves the rest of its own line. Rows that are not
  structs are written at once.
- `--sort` needs every row, so nothing shows before the end, and the rows are kept in memory
  (copied: the handler may still reuse its page).
- **An error in between** ends the list after the rows that came, in every format, so JSON and
  YAML are still whole documents. That there should be more, the exit status (1, or what the
  error maps to) and the message on standard error say, JSON under `-o json` as always: a
  script must look at the status (`set -o pipefail`) before trusting the list. When no row had
  come, nothing is written.
- `app list | head` ends with status 141 at the next `write`, so no more pages are fetched.

## `App` options

All off by default.

| field | |
|---|---|
| `response_files` | `@args.txt` expands to its words |
| `prefix_matching` | `app conf` runs `config` |
| `usage_stats` | counts the commands and flags used (never their values) in a file in the app's state directory, never sent anywhere; `app __usage` prints the counts |
| `autocorrect = .prompt` | an unknown command close to a known one asks "Did you mean "deploy"? [Y/n]" and runs it on yes; `.run` runs it with a warning, as git's `help.autocorrect`. Only in an interactive run |
| `plugin_prefix = "app-"` | `app deploy` runs `app-deploy` from `PATH`, as git does |
| `cancel_on_interrupt` | Ctrl-C cancels the command's `std.Io` work, runs `cleanup`, exits 130 |
| `messages` | every sentence the library prints, replaceable to translate |
| `translations` | [translation](#translation) |
| `prompter` | how missing flags are asked for |
| `asker` | how `cli.Flow` asks: menus and forms from the `prompts` component; else a plain line per question |
| `theme = &.{ .heading = .{ ... } }` | the colors of help and messages (`cli.Theme`) |
| `pager` | help taller than the terminal goes through `$PAGER`, else `less -FRX`, as git does |
| `markdown_help = cli.help.markdown` | descriptions and help topics rendered as Markdown (headings, lists, emphasis, code, hyperlinks) where help takes color; as written elsewhere. About 130 KB, linked only by apps that name it |
| `color_flag` | `--color auto\|always\|never` over the environment's choice |
| `defaults = .from(&config, .{})` | flag defaults from a `cfg.Config` (or anything with `flagText(key)`), after the command line and the environment; `examples/tasks` reads them with `cfg` |
| `aliases` | the user's own commands, as git's `alias.*`: `.{ "co", "checkout -b" }`, usually from a file's `[alias]` table (`config.pairs(arena, "alias")` with `cfg`). An alias may name another; one that comes back to itself is a usage error. A command or built-in of the same name wins, with a warning. Root help lists them under "Aliases", and completion offers them and completes after one as after what it runs |
| `middleware` | code around every command: timing, logging, errors |
| `feature_enabled` | where `.feature` is decided: by default an environment variable; point it at `cfg` for feature flags in a file |

Under CI nothing prompts, even at a terminal.

Two more ways to run a tree:

- `App.executeLine` runs a command line given as one string, with shell-style quoting, for
  REPLs and WASM hosts.
- `cli.repl.run(app, env, .{})` runs the tree as an interactive shell. At a terminal it edits
  each line with readline's keys (`cli.LineEditor`): up and down walk the history, tab
  completes from the command tree, ctrl+r searches the history backwards (ctrl+r again for
  an older match, enter runs it, esc or ctrl+g puts the line back), and a line wider than
  the terminal wraps and redraws in place, also when the terminal is resized; of one taller
  than the terminal, the rows around the cursor show until it is submitted. Ctrl+w,
  alt+d, ctrl+u, and ctrl+k kill onto a
  kill ring (kills in a row join), ctrl+y yanks the newest back and alt+y after it an older
  one, and ctrl+_ (or ctrl+/) undoes, typing a word at a time. `.editing_mode = .vi`, or
  `APP_EDITING_MODE=vi` in the environment, gives vi's keys instead: esc to normal mode
  (`h l w b e W B E 0 $ f t F T`, `x D C p P`, `d` and `c` with a motion or doubled, `i a I A`,
  `u`, `.`, `k j`), the mode shown by the cursor's shape. Where standard error takes
  color, the newest history entry starting with the line is suggested after it, dimmed;
  right or end takes it (`.hints = false` turns this off). A line with an open quote or a trailing backslash
  goes on to the next, after `.continuation_prompt` (`"... "`); `.continues` decides that
  instead, or null runs every line as read. Alt+enter breaks a line by hand; ctrl+j
  submits, as enter does. `.history_path` keeps the history in a file between runs, one
  line each; one that went on to others is a tab and then its lines, joined by `\n`, with a
  backslash as `\\`. At a terminal each prompt, command, and its output are marked for
  the terminal (OSC 133, with the exit status), so terminals with shell integration jump
  between prompts and flag failed commands; `.shell_integration` turns it on or off. Piped input is read as plain lines, joined the
  same way. A `read_line` of your own (such as the `shell` component, `termancy tui add
  shell`) replaces the editor.

## Flows

`cli.Flow`: commands that are graphs, as installers, deploys, and setup wizards are.

```zig
const deploy: cli.Flow(Deploy, Step) = .{ .start = .where, .steps = .{
    .where = .{ .ask = .{ .field = "env", .label = "Deploy where?" }, .next = .build },
    .build = .{ .title = "Build", .run = build, .next = .ask_migrate },
    .ask_migrate = .{
        .ask = .{ .field = "migrate", .label = "Run the migrations?" },
        .decide = .{ .to = &.{ .migrate, .release }, .by = afterAsk },
    },
    .migrate = .{ .title = "Migrate", .run = migrate, .undo = rollback, .next = .release },
    .release = .{ .title = "Release", .run = release, .when = isProduction },
} };
```

- **Steps** are an enum. Each asks for one field of a state struct (a `bool` is yes/no, an enum
  a choice, text typed in), or for several as one form (`.form`, a page of a wizard), and/or
  runs an action with an optional undo.
- **Paths** follow the answers: a step goes to a fixed `.next` or lets `.decide` choose from the
  state.
- **Scripts run the same flow:** a question whose flag was given is not asked.
- `--dry-run` asks and reports the actions instead of running them.
- A failed action undoes the ones before it, latest first.
- `-o json` reports each step as an object.
- The graph is checked when compiled, and `cli.flow.writeMermaid` draws it.
- Questions are asked in plain lines, or with the `prompts` component (`App.asker`) for menus,
  inputs, and forms. `cli.flow.Script` answers them in tests.
- `runFrom` starts at a given step, for a program that keeps the state itself.

`termancy cli add <name> --flow` writes one.

### Resuming a flow

With `.resumable = true` in the command and `flow.runResumable(ctx, &state, .{})` in place of
`flow.run(ctx, &state)`, a flow that failed, was interrupted, or was killed goes on where it
stopped:

```text
$ app deploy --env production
✓ Build (41s)
✗ Release: connection refused
--resume goes on from "Release"
$ app deploy --resume
✓ Release (2s)
```

- **What is saved:** the step and the state, before each step, in `flow-<command path>.json` in
  the app's state directory (`cli.dirs`), replaced atomically and readable by its owner only.
  Success deletes it. When it cannot be written, a warning says so and the flow goes on.
- **The step that was running runs again** from its start. An action that may be cut short must
  bear being repeated.
- **Undo:** a failed action still undoes the ones before it, and the flow then resumes at the
  first of those, to do them again. An action without `.undo` stays done, and runs again only when
  it comes after that one. An `.undo` should take back what its action wrote into the state, too.
  A flow that was killed, or stopped by Ctrl-C without `cancel_on_interrupt`, undid nothing: it
  resumes where it was, and still undoes the earlier actions should a later one fail.
- **Secrets are never written:** the fields the specs of the command's flags mark `.secret`
  (`.internal` ones too) and those of questions with `.secret = true`. A resumed flow asks for them again, or takes the flag. When it can do
  neither, it exits 2 and names the flag. Name in `.unsaved` (`.{ .unsaved = &.{"server.key"} }`)
  the secrets nothing marks as such and the fields JSON cannot hold, such as a client. What was
  not asked for is, on resuming, as the handler set it.
- **Flags on the command line** win over what was saved, to put a wrong answer right. Required
  flags and arguments have to be given again.
- **Another version** of the graph (steps, their order, questions, undos) or of the state's type
  refuses the file: run without `--resume`, which starts over. A change inside an action is not
  noticed.
- **`--dry-run`** writes and deletes nothing. With `--resume` it reports what is left to do.
- A command has one saved state, so a second run replaces the first's. `ctx.lock` keeps two from
  running at once.

## Translation

`cli.i18n` is gettext-style: the English text is the key, so nothing needs an identifier and
anything untranslated stays English. A `Translation` holds:

- the library's sentences (`cli.i18n.messages.german`, `spanish`, `french`, `portuguese`);
- command help (summaries, descriptions, groups, flag help, examples);
- the app's own strings: `ctx.tr("Hello, {0}", .{name})`, and `ctx.plural(n, one, other,
  args)` with CLDR plural rules;
- what a check of its own says, looked up by the template it gave `field.fail`:
  `field.fail(w, "{0} is in use", .{port})` by `.{ "{0} is in use", "{0} ist belegt" }`,
  with the arguments filled into the translation (in any order). A reason written another
  way is looked up by its text. The built-in checks' messages are the library's sentences.

The locale comes from `App.locale` or `LC_ALL`/`LC_MESSAGES`/`LANG`, `pt_BR` falling back to
`pt`.

## Testing an app

```zig
const result = try cli.testing.run(app, args, .{ .env = &.{.{ "PORT", "9" }} });
try result.expect(status, out, err);
```

`cli.testing.run` runs the app in memory and returns the exit status and everything written
to stdout and stderr; `expect` compares all three. `try cli.testing.checkExamples(app)` runs
every `$ ` example of the tree and fails when one does not exit 0 or prints other than the
lines under it, so the examples in help cannot drift. `.stdin` makes the run interactive, for
testing prompts. Handlers write through `ctx.out` and `ctx.err`: under `zig build`, a test's
file descriptor 1 is the build runner's protocol pipe, and bytes written there directly
(`std.c.write(1, ...)`, `std.Io.File.stdout()`, a child process) would hang the build. `run`
points it at a file while the app runs and fails with `error.WroteToStdout`, printing what
was written, when anything lands there (not on Windows).

`cli.testing.Terminal` tests the built program in a real terminal instead, keys and Ctrl-C included:
[the recipe](cookbook.md#testing-an-app-in-a-real-terminal).

### Documentation that is tested

`try cli.testing.checkTranscript(app, "README.md", .{})` runs the commands a document shows and
compares what they print, so that it cannot go stale. The conventions are
[trycmd](https://docs.rs/trycmd)'s, and mostly those of cram:

```text
~~~toml file=app.toml
port = 80
~~~

~~~console
$ app get port
80
$ app get prot
? 1
app: unknown key[..]
...
~~~
```

- **What runs:** `console` blocks only, fenced with `~~~` or with backticks. A `$ ` line is split
  into words as a shell splits it, and `> ` lines continue it; `NAME=value` before the command is
  set for it. Commands of one document share a temporary directory, into which a block with
  `file=` is written.
- **What is compared:** the exit status (`? 2` right after the command, `? failed` for any but
  0; else 0), then standard output followed by standard error. trycmd mixes the two as they come.
  `[..]` stands for any text in a line, `...` alone for any lines. White space at the ends of
  lines, blank lines at the end, and a missing last line break are not compared.
- **What does not match** is printed as `README.md:12:` with a diff. `TERMANCY_UPDATE_GOLDEN=1`
  rewrites the document instead (not under CI), keeping the patterns that still hold.
- **Skipping:** `console ignore`. A document without any command fails.
- **No shell:** `|`, `>`, `$HOME`, `*` outside quotes are a failure that says so, never passed on.
  `console shell` marks a block for one, which needs `termancy cli test --shell`.

`termancy cli test README.md --program zig-out/bin/app` does the same with any executable, in
any language: only the programs named run, in an empty directory, which is also their `HOME`,
with a clean environment and a time limit; `--update` rewrites. In build.zig, tell the test of
the document (`run_tests.addFileInput(b.path("README.md"))`), or it is not run again when only
that changed. [termancy.md](termancy.md#cfg-configuration-files) is tested so.

## Breaking changes

`termancy cli compat old.json -- ./app docs --format json` compares the command line an app has
with the one it had (`docs --format json`, kept from the last release) and exits 1 if a script
written for the old one could break. The app needs `cli.docs.command`; a second file does in
place of the command after `--`. `cli.compat.parse` and `compare` are the library behind it.

| | |
|---|---|
| breaking | a command, alias, flag, short name, or variable removed, or given to another; a type, choice, bound, or length narrowed; something now required; fewer arguments taken, or more needed; new constraints between flags; a confirmation asked for |
| warning | another default; newly deprecated; newly hidden, or removed while hidden |
| added | all that is new, or takes more than it did |

- **Deprecated** things still work, so removing one is breaking, and the message says that it was
  deprecated. **Hidden** ones were never promised.
- A renamed command or flag that keeps its old name as an alias is not broken.
- Not seen: checks written as functions, what a command does and prints, exit statuses, and
  prefixes of names that became ambiguous (`App.prefix_matching`).
