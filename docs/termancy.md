# The `termancy` program

A program built only from the libraries' public surfaces: configuration tooling, project and
command generators, shell-script widgets, a Markdown reader (glow), terminal recordings as
GIFs (vhs), images of code (freeze), and system information. What it prints for scripts is a
contract: [machine-output.md](machine-output.md). To install it, see the
[README](../README.md#install).

## A tour

```sh
termancy cfg get server.port                   # from ./termancy.toml (or .yaml, .json, .zon, .env)
termancy cfg -c base.toml -c local.yaml show -o json
termancy cfg --env-prefix APP explain          # where every value comes from
termancy cfg --profile prod get server.host
termancy cfg set server.port 9090 -c app.toml
termancy cfg convert app.toml --to yaml
termancy cfg diff base.toml prod.yaml          # exit 1 when they differ, as diff(1)
eval "$(termancy cfg env --prefix APP)"        # export APP_SERVER_PORT=... and the rest
termancy cfg validate *.toml
termancy cfg keys -0 | xargs -0 -n1 echo       # NUL-separated for odd keys
termancy cli docs --format man > termancy.1
source <(termancy cli completion bash)
color=$(termancy ui choose red green blue)     # the menu draws on the terminal
termancy ui confirm "Deploy?" && make deploy
git log --oneline | termancy ui filter
termancy ui spin --title "Building" -- zig build
termancy md README.md                          # read Markdown in a reader (glow)
termancy record demo.tape                      # a terminal session as a GIF (vhs)
termancy freeze main.zig --window -o main.png  # an image of code (freeze)
termancy trace -- ./app build                  # where a run spent its time (OpenTelemetry)
termancy mcp tools -- npx some-mcp-server      # what an MCP server offers
termancy serve -- termancy ui demo             # a TUI for everyone who connects with ssh (wish)
termancy dirs                                  # where config, cache, and state live
```

## Conventions

- **Streams:** results go to stdout, diagnostics to stderr.
- **Quiet:** `-q` silences warnings, never errors.
- **NUL output:** `-0` gives NUL-separated output where items could contain newlines.
- **No prompts:** nothing prompts when stdin isn't a terminal. Such paths exit 2 and name the
  flag to pass instead.
- **Color:** `NO_COLOR` is honored everywhere.
- **Closed pipe:** a closed stdout exits 141 without an error message.

## `cfg`: configuration files

| command | |
|---|---|
| `get <key>` (`--default`, `--raw`, `--as int\|duration\|...`), `keys [prefix]`, `show`, `explain [prefix]` | query the effective configuration |
| `query <query>` (`--paths`) | the values a query matches: `.servers[*].host`, `..port`, `.servers[?(@.port > 1024)]`; exit 1 for none |
| `profile list`, `profile use <name>` (`--clear`) | the `profiles.*` sections (with what each inherits), and the one used by default |
| `env` (`--prefix`, `--shell sh\|fish\|powershell`) | the configuration as variable exports, quoted to be safe to evaluate |
| `set <key> <value>`, `unset <key>` | edit a file in place, atomically, keeping comments |
| `edit [file]` | open it in `$EDITOR`; saved only when it parses, as visudo does |
| `view <file\|->` (`--from`, `--secret <key>`, `--reveal`) | browse a file of any format as a tree: fold, search, copy a value or the key `get` takes; secret-looking values hidden as by `redact`. Not at a terminal, it prints the file in the `-o` format |
| `convert <file\|->` | change format |
| `validate <file>...` (`--schema`) | check files, or without files the effective configuration; warns about plain-text secrets and deprecated keys |
| `fmt <file>...` (`--sort`) | format, keeping comments |
| `diff <old> <new>` | the keys that differ |
| `redact <file\|->` | secret-looking values replaced, layout kept, for bug reports |
| `encrypt <file>`, `decrypt <file.enc>` | keep secrets in a repository; `-c x.enc` reads them with `$TERMANCY_PASSPHRASE` |
| `secret set\|get\|delete <service> <account>` | the system keychain (macOS, Windows Credential Manager, Secret Service); `set` reads `$TERMANCY_SECRET` or asks |
| `merge <file>...`, `init [file]` (`--schema`, `--schema-ref`), `schema infer <file>`, `schema check <schema> <file>...` | combine, start, and describe files |
| `lsp` (`--schema <file>`) | [a language server](#in-an-editor): problems, completion, and hover for configuration files, in an editor |
| `schema env <schema>` (`--prefix`) | a `.env.example`: each setting's variable, help, and default; secrets blank. `validate --schema s.json --env-prefix APP` warns about `APP_*` variables that are no setting |
| `merge --base <base> <ours> <theirs>` (`--write`) | merge three ways, as when new defaults ship: keeps your edits and comments, takes the new defaults, exit 1 listing conflicts |

Flags:

| | |
|---|---|
| `-c/--config` | the files to load; repeatable, `TERMANCY_CONFIG` |
| `--profile` | `TERMANCY_PROFILE` |
| `--env-prefix` | read variables with this prefix |
| `--set key=value` | an override |
| `-o/--output` | `text\|json\|yaml\|toml\|zon\|env\|ini\|systemd` |

Without `--config`, the first `termancy.*` in `.`, `$XDG_CONFIG_HOME/termancy`, or
`~/.config/termancy` is loaded. Keys and `--profile` names complete in the shell.

`set` and `unset` keep a file's comments and layout, changing only the edited lines, and `fmt`
keeps the comments of TOML, ZON, dotenv, and YAML. What cannot be done in place (an array
element in JSON, say) is rewritten whole, losing its comments, with a warning; in HCL, where
only literal attributes can be set and removed, it is an error.

`init --schema s.json` names the schema in the file it writes, so that editors complete and check
it ([how](cfg.md#validation-and-errors)): by its path from the file, or as `--schema-ref` says (a
URL to publish the schema at; empty for no reference).

With this `termancy.toml`:

```toml file=termancy.toml
# The defaults.
[server]
host = "localhost"
port = 8080

[profiles.prod.server]
host = "example.com"
```

```console
$ termancy cfg get server.port
8080
$ termancy cfg --profile prod get server.host
example.com
$ termancy cfg get server.prot
? 1
termancy: key "server.prot" is not set
$ termancy cfg set server.port 9090 -c termancy.toml
$ termancy cfg show
server:
  host: localhost
  port: 9090
$ termancy cfg convert termancy.toml --to yaml
server:
  host: localhost
  port: 9090
profiles:
  prod:
    server:
      host: example.com
```

### In an editor

An editor that starts `termancy cfg lsp` shows, as a TOML, YAML, JSON, JSONC, ZON, dotenv, INI,
HCL, or KDL file is typed:

- **problems**, each at its place: syntax errors, and values that do not match the file's JSON
  Schema (errors); keys the schema does not declare, deprecated keys, and secrets in plain text
  (warnings). Profiles (`profiles.<name>`) are checked as the file is, but may leave keys out.
- **completion**: the keys a table does not have yet, required ones first, table headers in TOML
  and INI, and the values the schema names, also in a line that is half typed.
- **hover**: a key's type and bounds, help, default, choices, environment variable (`x-env`,
  which `cfg.schema.build` writes for a setting's `.env`), and whether it is a secret. The
  file's own values are never shown, nor a secret's default.

The schema is the one the file names, as `init --schema` writes it; `--schema` is for files that
name none. Schemas are read from local files only: for one named by a URL, `--schema` is used too.

**Neovim** (0.11 or later), in `init.lua`:

```lua
vim.lsp.config('termancy', {
  cmd = { 'termancy', 'cfg', 'lsp' },
  filetypes = { 'toml', 'yaml', 'json', 'jsonc' },
})
vim.lsp.enable('termancy')
```

**Helix**, in `~/.config/helix/languages.toml`; this replaces the language's servers, so name
others too if you want both:

```toml
[language-server.termancy]
command = "termancy"
args = ["cfg", "lsp"]

[[language]]
name = "toml"
language-servers = ["termancy"]
```

**VS Code** starts language servers from extensions only. These two files, `package.json` and
`extension.js`, make one, in a directory of their own under `~/.vscode/extensions` (run
`npm install` there):

```json
{
  "name": "termancy-cfg", "publisher": "local", "version": "0.0.1",
  "engines": { "vscode": "^1.82.0" }, "main": "./extension.js",
  "activationEvents": ["onLanguage:toml", "onLanguage:yaml", "onLanguage:json"],
  "dependencies": { "vscode-languageclient": "^9.0.0" }
}
```

```js
const { LanguageClient } = require('vscode-languageclient/node');
let client;
exports.activate = () => {
  client = new LanguageClient('termancy', 'termancy',
    { command: 'termancy', args: ['cfg', 'lsp'] },
    { documentSelector: ['toml', 'yaml', 'json', 'jsonc'] });
  return client.start();
};
exports.deactivate = () => client?.stop();
```

An app offers the same for its own settings with a command of its own
([`cfg.lsp`](cfg.md#in-an-editor)).

## `cli` and `tui`: building apps

| command | |
|---|---|
| `cli init <name>` (`--tui`), `cli add <path...>` (`--flow`) | generate a project (`--tui`: a program on the screen), and commands (or flows) in it |
| `cli init <name> --from <description>`, `cli generate` | a program from an OpenAPI or Swagger document or `.proto` files, and again when they change ([below](#a-program-from-a-web-api)) |
| `cli docs` (`--format markdown\|man\|html\|json`, `--dir`, `--stylesheet`), `cli completion <shell>` | documentation and shell completion |
| `cli compat <old.json> (<new.json> \| -- command...)` | what a new version of a command line breaks, from its `docs --format json`; exit 1 if anything ([how](cli.md#breaking-changes)) |
| `cli test <file>... --program <path>` (`--shell`, `--update`, `--timeout`) | run the commands a document shows, and compare what they print ([how](cli.md#documentation-that-is-tested)) |
| `cli repl` | termancy's commands as an interactive shell, or a script on stdin |
| `tui init`, `add <component>...`, `list`, `diff <component>` | copy components into a project (any subdirectory of it; `init` wires the nearest `build.zig`), and keep them current; `ui demo [component]` tries them first |
| `tui dev [component]` | run the project's program, or one component, rebuilt and restarted in place as its source is edited, build errors in a pane under it ([tui.md](tui.md#components)) |

### A program from a web API

```sh
termancy cli init shop --from openapi.yaml
cd shop && zig build
export SHOP_TOKEN=...                       # `--help` of a command names what it needs
zig-out/bin/shop items list --limit 5 -o json
zig-out/bin/shop items create --name lamp --price 12.5
echo '{"name": "lamp", "price": 12.5}' | zig-out/bin/shop items create --body -
zig-out/bin/shop mcp                        # the commands as tools of a language model
```

The description is an OpenAPI 3 or Swagger 2.0 document, as JSON or YAML, a `.proto` file, or a
directory of those. Each operation is a command, in a group for its tag or service, with a flag
for each parameter and each field of the body, two levels deep; `--body` takes all of it, as
text, `@file`, or `-`. Lists that come in pages have `--all`. What cannot be written is named on
standard error with why, and the rest is written.

| in the project | |
|---|---|
| `src/api/` | written by `termancy cli generate`, again whenever the description changes. `api.zon` there has where that is, and a hash of each file: one that was edited is not replaced without `--force` |
| `src/client.zig` | yours, written once: other credentials, headers, the timeout, and the client ID of a [login](#logging-in-to-the-api). A project that has a file of that name for something else gets `src/api_client.zig` |
| `src/cmd/`, `src/main.zig` | yours: `termancy cli add` puts commands beside the API's. `src/api/types.zig` has the API's types for them, to use with [`sys.http.Client`](sys/http.md) |

**In a project that is there**, `termancy cli generate --from openapi.yaml` lists the commands in
`src/main.zig` and imports what they need in `build.zig`, and running it again changes nothing.
It edits only what `termancy cli init` writes there, however that was added to since; for any
other it shows the lines to add. A command of yours that has the name of one of the API's is an
error that names both: rename it, or have the API's under a group with `--group api`.

**Some of the operations:** `--include` and `--exclude` take a tag, a service, an operationId, a
method's full name, or a command, with `*` for anything, or a path, where `**` crosses the `/`:

```sh
termancy cli generate --from openapi.yaml --list      # what there is; -o json, for scripts
termancy cli generate --include items --include '/v1/orders/**' --exclude 'DELETE /**'
```

They are kept in `api.zon` until they are given again (`--include ''` is for all), and types that
no operation needs are left out. A pattern that is of no operation is an error.

An enum in `src/api/types.zig` also keeps names that came later: ask it with `item.state.is(.NEW)`,
and make one with `.{ .known = .NEW }`.

- **Where it goes:** the address in the description, or `--server`, or `SHOP_SERVER`.
  Credentials come from the environment only, so none are in the shell's history. A command
  called as a tool can neither send files nor choose the server, whatever the model was told.
- **The description is data.** Nothing in it becomes code in the files written. References are
  followed within its directory, and imports within the roots given; none is ever fetched.
- **`.proto` files** (proto2, proto3, edition 2023): `--proto-path` (`-I`) has the files that
  others import; the well-known types are built in. Methods are called by the
  [Connect protocol](https://connectrpc.com/docs/protocol), one answer or a stream of them, or by
  their `google.api.http` rules: `--protocol connect|http|grpc`, by default the rules
  if there are any. Each of a rule's `additional_bindings` that takes other parameters is a
  command too, called after the ones it takes (`list-items-by-shelf`). Bodies and answers are
  protobuf's JSON. A stream is shown as it comes, and is not a tool.
- **Native gRPC** is `--protocol grpc`, with TLS for an `https://` server and without it for
  `http://`. Flags and output are the same. Methods that take a stream of messages are there too:
  they read a line of JSON for each from `--body @file` or standard input, and show answers as
  they come. The program is on [`sys.grpc`](sys/grpc.md), and `src/client.zig` has its client:
  `client.channel.ca_file` names authorities of your own, and `cert_file` and `key_file` a client
  certificate. gRPC-Web and server reflection are not
  supported. A `.proto` file says nothing of logging in: a token is the variable's
  (`SHOP_TOKEN`), or one that `src/client.zig` gives, `client.auth = &.{.{ .bearer =
  session.source() }}`. Generating a program anew with another protocol changes which client
  `configure` there gets, which `cli generate` says.
- **Not supported in OpenAPI:** remote references, callbacks and webhooks, and OAuth's implicit
  and password flows, whose token goes into the variable or `src/client.zig`.

#### Logging in to the API

Where the operations take a token of `oauth2` (`authorizationCode`, `deviceAuthorization`,
`clientCredentials`) or `openIdConnect`, the program has `src/api/login.zig`: `shop login` opens
the browser, or shows a code for another device, and the other commands use the token, renewed
when it is due, until `shop logout`. The tokens are [in the keychain](cookbook.md#logging-users-in).
`SHOP_TOKEN` still goes before them.

- **Register the program** with the service, as a public client whose redirect URI is
  `http://127.0.0.1/callback` for any port, and put its ID into `src/client.zig` as `client_id`,
  or into `SHOP_CLIENT_ID`.
- **A machine's own account** has `SHOP_CLIENT_ID` and `SHOP_CLIENT_SECRET`, and no login; the
  token is kept in the keychain until it is due, or got for each run where there is no keychain.
- **The scopes** asked for are those that the chosen operations need. `pub fn configureLogin(ctx,
  login)` in `src/client.zig` can change them, and what else a service wants, before each use:

  ```zig
  pub fn configureLogin(_: *cli.Context, login: *@import("api/login.zig").Login) !void {
      login.provider.extra = &.{.{ .name = "audience", .value = "https://api.example.com" }};
  }
  ```

  Some issue a token that can be renewed only with `prompt=consent`, or `access_type=offline`.

**Who decides where the secrets go.** The description names the addresses, and it is somebody
else's:

| | |
|---|---|
| `cli generate` | takes only `https` addresses, without a user or a fragment, and shows them all, the API's servers too: seeing that they are the service's is up to you |
| `cli generate`, again | refuses a description that has any other address than `api.zon`, until you say `--force`, which also replaces files that were edited: do not keep it in a script. A description that had no login before is only shown, as the first time |
| `shop login` | shows the address that it opens. Of OpenID Connect, only the issuer is in the description; its other addresses are asked of it once, at `login`, and it must answer with its own name |
| the tokens | are kept for the address they came from and the client they are for, so that a program made of another description does not find them |
| a tool's call | cannot log in or out, and no flag or variable has a say in these addresses |

A program has one login, for the first such scheme; others stay variables. Without such a scheme
nothing of this is written.

## `ui`: shell-script widgets

`ui choose`, `confirm`, `input`, `write`, `filter`, `spin`, `table`, `pager`, `file`, `style`,
`format`, `join`, `log`: interactive pieces for shell scripts.
`ACCESSIBLE=1` asks with plain lines.

The commands share these conventions, each where it applies:

- **Variables:** every flag can come from `TERMANCY_<COMMAND>_<FLAG>`, its name in
  SCREAMING_SNAKE: `TERMANCY_CHOOSE_HEIGHT=5`, `TERMANCY_CHOOSE_CURSOR_FOREGROUND=212`. The
  command line wins.
- **`--timeout <duration>`** (`500ms`, `5s`, `1m30s`; `0`, the default, waits forever): ends
  with status 124 and `timed out` on stderr, unless the command's help says what a timeout
  answers instead.
- **Style groups:** `--<part>.<style>` styles one part of a component, such as
  `--cursor.foreground 212`, `--header.bold`, `--header.border rounded`. The styles are
  `ui style`'s flags: `foreground`, `background`, `border`, `border-foreground`,
  `border-background`, `align`, `width`, `height`, `margin`, `padding`, `bold`, `faint`,
  `italic`, `strikethrough`, `underline`. Colors are 0-255, `#rrggbb`, or a name. Help lists
  each part's colors; the rest work without being listed. Unset, a part keeps the
  theme's look: the accent for the cursor and chosen items, the heading style for headers.
- **`--show-help`** (on; `--no-show-help` turns it off): the keys, under the component.
- **`--padding`:** space around the whole component: `1`, `1 2`, or `1 2 1 2`.
- **Standard input:** `--strip-ansi` (on) removes escape sequences, `--input-delimiter`
  splits it into items, and `--output-delimiter` separates the items printed (both `\n` by
  default, typed with escapes: `\n`, `\t`, `\0`, `\\`).

`choose` and `filter` take more flags:

- **`choose`:** `--limit N` or `--no-limit` (space chooses, `a` chooses all), `--ordered`
  (the items sorted, and several printed in the order chosen), `--selected` (repeated or
  comma-separated; `*` for all, up to the limit; with `--limit 1`, the item highlighted). With
  the items as arguments, piped standard input names the ones selected.
  `--label-delimiter :` shows `Red` of `Red:#f00` and prints `#f00`. `--select-if-one`
  prints a lone item without asking, no terminal needed. The marks are `--cursor-prefix`,
  `--selected-prefix`, and `--unselected-prefix`; `--header` is `Choose:` unless given.
- **`filter`:** fuzzy matching, best first (`--no-fuzzy-sort` keeps the items' order;
  `--no-fuzzy` matches the typed text anywhere, ignoring case). `--strict`, the default,
  prints only a match; `--no-strict` offers the typed text as the first row, to print as it
  is. `--height 0`, the default, fills the terminal; `--reverse` puts the query at the bottom;
  `--width` caps the columns. `--indicator`, `--selected-prefix`, `--unselected-prefix`,
  `--value`, `--placeholder`, `--prompt`, `--selected`, and `--select-if-one` (on the matches
  of `--value`). With `ACCESSIBLE=1`, it asks for the query, then numbers the
  matches.

```sh
color=$(termancy ui choose --label-delimiter : "Red:#f00" "Green:#0f0" "Blue:#00f")
branch=$(git branch --format='%(refname:short)' | termancy ui filter --no-strict --height 10)
printf 'b\nc\n' | termancy ui choose --no-limit a b c d   # b and c chosen at the start
```

The output commands:

- **`style`** lays the arguments (one per line) or standard input out as a block in the
  style flags, at the top level: `--width` wraps at spaces, `--align top|middle|bottom`
  places the text in a `--height` taller than it, `--trim` removes the whitespace around
  each line first.
- **`format`** renders Markdown (in the `pink` style sheet where colors show, `notty`
  where not; `--theme` picks another), code (`-t code -l zig`), emoji shortcodes, or a
  template of style functions: `{{ Bold "x" }}` (and `Italic`, `Faint`, `Underline`,
  `CrossOut`, `Blink`, `Reverse`, `Overline`), `{{ Color "fg" "x" }}`,
  `{{ Color "fg" "bg" "x" }}`, `Foreground`, `Background`, and pipes:
  `{{ "x" | Bold | Color "212" }}`. Arguments are double-quoted strings; Go's `if`,
  `range`, variables, and parentheses are not there.
- **`join`** puts blocks side by side, shorter ones at the `--align` `top`, `middle`, or
  `bottom` (`left`, `center`, `right` say the same), or stacked with `--vertical`,
  narrower ones `left`, `center`, or `right`.
- **`log`** writes one record on standard error: the arguments joined by spaces; with
  `-s`, a message and `key value` pairs; with `-f`, a printf format (`%s`, `%d`, `%v`, a
  width such as `%-8s`, `%%`) and its arguments. `--level none` (the default) writes no
  level; `--formatter text|json|logfmt`; `--time` takes Go's layout names
  (`kitchen`, `rfc3339`, `datetime`, `stampmilli`, ...), in local time (`TZ`, else the
  system's zone), and JSON and logfmt keep RFC 3339; `--min-level` or `TERMANCY_LOG_LEVEL` leaves out lower levels, never a record
  with no level; `fatal` ends with status 1. `--level.*`, `--time.*`, `--prefix.*`,
  `--message.*`, `--key.*`, `--value.*`, and `--separator.*` style the parts.

`ui input` and `ui write` start from `--value`, or else from standard input when it is
piped; their cursor is the terminal's own (`--cursor.mode blink`, `static`, or `hide`).
`write` submits with enter, starts a line with ctrl+j (or alt+enter), and opens the text in
`$VISUAL` or `$EDITOR` with ctrl+e; with `ACCESSIBLE=1` it reads plain lines until an empty
line twice or Ctrl-D. `ui confirm` answers with its status (0 yes, 1 no);
`--show-output` prints the question and the answer, `--default` takes `yes`/`no` or
`--default=false`, and `--timeout` takes the highlighted answer instead of failing.

**`ui spin -- <command>`** runs the command under a spinner and exits with its status. Where standard output is a terminal, the command's output stays hidden:
`--show-output` (or `--show-stdout`, `--show-stderr`) shows it under the spinner as it comes
and prints it if the command succeeds, and `--show-error` prints it if the command fails.
Elsewhere (`x=$(termancy ui spin -- cmd)`) its standard output goes straight through and its
standard error follows the spinner. On POSIX the command runs on a pseudo-terminal, so
it keeps its colors and can open `/dev/tty`; its standard error is a pipe apart (on Windows
both are pipes). `--spinner` takes a name (`dot`, the default,
`line`, `minidot`, `jump`, `pulse`, `points`, `globe`, `moon`, `monkey`, `meter`,
`hamburger`), each at its own pace; `--align right` puts it after the title. Ctrl-C and
`--timeout` stop the command's whole process group.

**`ui table`** reads CSV from standard input or `--file`, with Go's
`encoding/csv` rules: every line has as many fields as the first (`--fields-per-record`
says otherwise; `-1` allows any), and a quote in an unquoted field, or a lone one in a quoted
field, is an error unless `--lazy-quotes`. Enter prints the chosen row as CSV, or with
`--return-column n` its nth field. `--height` counts the table's lines, header and border
included (`0`, the default, fits the terminal); the row count leads the help line unless
`--hide-count`; esc, q, and ctrl+q quit (status 1); columns narrow to fit the terminal;
`--separator` is any one character; `--print` writes the whole table to standard output
instead.

`ui pager [file|text]` shows a file, else the argument itself, else standard input, in a
rounded border with numbered, wrapped lines (`--no-show-line-numbers`, `--no-soft-wrap`);
colored input keeps its colors; `/` searches for a regular expression (smart case),
highlighting every match, and n/N step through them; q and Esc both exit 0. `ui file
[path]` shows permissions and sizes (`--no-permissions`, `--no-size`) and prints the
absolute path chosen; `--directory` lets enter choose a directory (right opens one), and
the path can come from `TERMANCY_FILE_PATH`.

## Terminal output and media

| command | |
|---|---|
| `md [source]` | Markdown from a file, a URL, or a repository's README, in a reader (of a directory's files, those git ignores only with `--all`), as [glow](https://github.com/charmbracelet/glow) |
| `record <tape\|cast>` (`-o`, `--set`), `record new`, `validate`, `capture`, `play`, `themes` | terminal sessions from scripts, as [vhs](https://github.com/charmbracelet/vhs) tapes: GIF, PNG, frames, text for golden tests, animated SVG, `.cast` for [asciinema](https://docs.asciinema.org)'s players, MP4 and WebM (with ffmpeg); a `.cast` (v2 or v3) made elsewhere is converted to any of these, with `--set "Theme Dracula"` for its look; `capture` writes a tape from what you type; `play` plays a `.cast` in this terminal (`--speed 2`; space pauses, left and right jump 5 seconds) |
| `freeze [file]` (`-x command`, `--window`, `--shadow`, `-n`, `--lines`) | images of code or of a command's output, PNG or SVG, as [freeze](https://github.com/charmbracelet/freeze) |
| `image <file>` | a PNG, JPEG, WebP, or GIF in the terminal (kitty, iTerm2, sixel, or half blocks) |
| `explain [file...] [-- command]` | what each escape sequence in some output does, as [sequin](https://github.com/charmbracelet/sequin) |

## `trace`: where a run spent its time

`termancy trace -- <command>` runs a program that sends OpenTelemetry traces and shows its spans
as a tree, with no collector:

```
trace 6709c612639d00e15ff6ed9f974757fa: 3 spans, 1 failed, 35.4ms
   TOTAL     SELF
  35.4ms    293µs |████████████████████████| request [shop]
  20.2ms   20.2ms |██████████████          |   query
  14.8ms   14.8ms |             ███████████|   parse failed: ValueError: bad line
```

`SELF` is the time no span under it covers. At a terminal the tree opens once the command has
ended, over the attributes, events, and links of the span under the cursor: arrows move, open,
and fold, `/` shows only the spans that contain a text, `f` goes to the next one that failed,
enter or tab to the attributes, and `q` quits. Not at a terminal, or with `ACCESSIBLE=1`, it is
printed as above, and the command's standard output goes to standard error. Ctrl-C ends the
command, and what it sent until then is shown. The exit status is the command's.

The program needs nothing for it but an exporter that follows OpenTelemetry's variables, as
`sys.otlp` and the SDKs do: termancy listens on `127.0.0.1` for as long as the program runs and
sets `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_PROTOCOL` (`http/protobuf`), and
`OTEL_TRACES_EXPORTER` for it. JSON and protobuf bodies are read, gzip or not. gRPC is not: a
program whose exporter is made for gRPC and does not look at the protocol variable sends
nothing termancy can read, and termancy says so. Metrics and logs are accepted and dropped.
Only what is sent before the program ends is seen, so it must flush.

`termancy trace <file|->` shows spans kept earlier: OTLP's JSON, a document a line, which is
what the collector's file exporter and `-o jsonl` write.

```sh
termancy trace -o jsonl -- ./app build > run.jsonl
termancy trace run.jsonl
```

At most 100000 spans are kept, in at most 256 MiB; a warning counts what was left out.

## `mcp`: the tools of an MCP server

```sh
termancy mcp tools -- uvx mcp-server-git -r .          # names and descriptions; -o json for all
termancy mcp call git_log '{"max_count": 3}' -- uvx mcp-server-git -r .
termancy mcp call search - --url https://mcp.example.com/mcp < query.json
```

The server is the command after `--`, which gets this environment and is stopped after, or the
one at `--url`. Its bearer token is that of `termancy mcp login`, or comes from
`$TERMANCY_MCP_TOKEN` or `--token-file`, and goes over https, or to this machine, only. `call`
prints the text a tool returns, without escape sequences, or with `-o json` the whole result; a
tool that fails prints on standard error, with status 1. `--timeout` is a minute unless you say.
`sys.mcp.Client` is [the same for programs](sys/mcp.md#calling-a-server).

```sh
termancy mcp login --url https://mcp.example.com/mcp
termancy mcp tools --url https://mcp.example.com/mcp
termancy mcp logout --url https://mcp.example.com/mcp
```

`login` asks the server who gives out its tokens, shows that and the scopes, and opens the browser
once you agree (`--yes` agrees ahead); `--device` shows a code instead, where there is that. The
tokens go to the system's keychain and to that server. A provider that does not register programs
by itself needs a `--client-id`, and one with a secret (`$TERMANCY_MCP_CLIENT_SECRET` or
`--client-secret-file`) its `--issuer`. A provider in a private network needs `--private-network`.
`tools` and `call` never open a browser: they renew the login, or say that it takes a new one.

## Serving, SSH, and releases

| command | |
|---|---|
| `serve -- command` | a terminal program over SSH, as [wish](https://github.com/charmbracelet/wish), or with `--web` in the browser, as [ttyd](https://github.com/tsl0922/ttyd) (a token link swapped for a cookie, loopback by default, at most 32 sessions; HTTPS with `--tls-cert` and `--tls-key`, read again when they are renewed); `--trusted-user-ca` for certificates, `--revoked-keys` for keys no longer good, `--post-quantum` to turn away clients without a post-quantum key exchange, `--agent-forwarding`, `--sftp <dir>` (and `--sftp-read-only`) for `sftp` and `scp` |
| `ssh keygen`, `fingerprint`, `melt`, `restore`, `sign`, `verify`, `run`, `get`, `put` | SSH keys as `ssh-keygen` makes them, backed up as 24 words ([melt](https://github.com/charmbracelet/melt)), and files signed as `ssh-keygen -Y` signs them; commands run on other machines, and files fetched and sent over SFTP, with Ed25519, ECDSA, RSA, `mldsa44-ed25519`, and security keys (`id_ed25519_sk`; its PIN from `$TERMANCY_FIDO_PIN` or asked, on Windows by Windows; [which one is asked](#security-keys-and-ssh)), certificates, and what the server asks at the terminal; the host looked up in an OpenSSH configuration if `-F` names one, jump hosts and `ProxyCommand` included. Hosts are looked up in `~/.ssh/known_hosts` and the machine's `/etc/ssh/ssh_known_hosts`. `ssh run -L`, `-R`, and `-D` forward ports as `ssh` does ([what differs](#forwarding-ports)) |
| `passkey create`, `get` (`--origin`, `--pin`) | a WebAuthn client for scripts: the options a relying party sends in, the response's JSON out. Windows Hello asks on Windows, the first USB security key on Linux ([a udev rule](sys/security.md#security-keys-on-linux)) and macOS; its PIN comes from `$TERMANCY_FIDO_PIN` |
| `release keygen`, `sign`, `verify`, `diff`, `manifest` | publish releases `sys.update` installs: Ed25519 signatures, patches from earlier versions, and package manifests |
| `release package -f deb\|rpm <executable>` (`--man`, `--bash`, `--zsh`, `--fish`, `--license-file`, `--unit`, `--depends`, `--update-command`) | a `.deb` or `.rpm` from a Linux executable already built, without dpkg or rpm, the same bytes each time ([what goes where](sys/distribution.md#deb-and-rpm-packages)) |
| `release sbom` (`--sums`, `--license`) | a CycloneDX 1.6 bill of materials from `build.zig.zon` and `SHA256SUMS` |

### Post-quantum SSH

Every connection between `termancy` and a current OpenSSH (9.9 or later) agrees on its keys with
`mlkem768x25519-sha256`, so that who records it cannot read it later with a quantum computer. With an
older one `ssh` warns and `serve` logs it; `--post-quantum` has either refuse instead.

Logins and host keys cannot be broken after the fact, so they are less urgent.
`ssh keygen -t mldsa44-ed25519` makes a key that signs with ML-DSA-44 and Ed25519 at once, both of
which must hold; it needs OpenSSH 10.6 or `termancy` at the other end. `serve` has such a host key
beside its Ed25519 one. Clients, OpenSSH's among them, take the Ed25519 one unless told otherwise
(`HostKeyAlgorithms=ssh-mldsa44-ed25519`) or unless they know the other already. OpenSSH 10.6
takes certificates signed by such a key only with `CASignatureAlgorithms=+ssh-mldsa44-ed25519`.
`ssh sign` and `melt` are for Ed25519 keys only; `verify` checks both.

At a terminal, `ssh keygen` asks for a passphrase, twice, unless it is given one; an empty one
leaves the key as it is, with a warning.

`serve -v` logs who logs in, who fails to, and who is turned away. Told to stop, `serve` ends its
sessions first, and all that they started.

### Security keys and SSH

`ssh run`, `get`, and `put` log in with a key that `ssh-keygen -t ed25519-sk` or `ecdsa-sk` made.
On Linux and macOS, of several security keys plugged in, the one that holds the key is asked;
which it is they say without a touch. Not so with a key made with `-O verify-required`, which a
security key denies having until it is given the PIN, and no PIN goes to one that may be the
wrong one: leave only the right one plugged in. On Windows, the system's own dialog asks for the
security key, the touch, and the PIN, and always for a touch, `no-touch-required` or not. With
`-i` the security key itself is asked; the keys in `~/.ssh` come after those of an ssh-agent.

None of this has met a real security key yet: it is tested against simulated ones, and on Windows
against a stand-in for `webauthn.dll`, made after what Win32-OpenSSH and libfido2 do
([how to try one](development.md#trying-a-security-key)).

Servers whose own host key is one, as `sshd` allows, are accepted; `termancy serve` cannot have
one.

### Forwarding ports

```sh
termancy ssh run -L 5432:localhost:5432 ann@db.example.com            # until Ctrl-C, as ssh -N
termancy ssh run -L 5432:db:5432 ann@bastion -- 'pg_isready -p 5432'  # while a command runs
termancy ssh run -R 0:localhost:8080 ann@example.com                  # says which port it got
termancy ssh run -D 1080 ann@bastion                                  # a SOCKS proxy
curl --proxy socks5h://localhost:1080 http://intranet/                # through it
```

`[bind:]port:host:hostport`, for `-D` `[bind:]port`, IPv6 addresses in brackets, each flag as often
as wanted. What listens does so on the loopback unless a bind address is given (`*` or nothing
before the first `:` for every address, IPv4 and IPv6); for `-R`, the server's `GatewayPorts` has
the last word.

`-D` is a SOCKS proxy (versions 5, 4, and 4a) for programs that take one, a browser say: each
connection goes from the server to where the program asks. With names left to the proxy, as
`socks5h://` tells curl to, it is the server that resolves them. It asks for no password, so
whoever reaches the port reaches what the server does: think before binding it to `*`.

Other than `ssh`:

- A port that cannot be had, here or there, is an error (status 1), as with
  `ExitOnForwardFailure=yes`.
- `-L` and `-D` listen on 127.0.0.1 and not on ::1 as well, and port 0 has the system choose, as
  for `-R`. With `*`, a port that is taken for IPv4 or for IPv6 is an error.
- Without a command, Ctrl-C ends it with status 130, and a lost connection with 255. With one,
  connections still open are cut when it ends; `ssh` waits for them.
- At most 64 are open at once (`--max-channels`), the command's included; the next is refused,
  with a warning. One that nobody reads from holds some 3 MiB and does not slow the others.
- No Unix sockets, no proxy on the server's side (`-R` with a port alone), and `-F` does not
  follow the configuration's `LocalForward`, `RemoteForward`, and `DynamicForward`.

## System

| command | |
|---|---|
| `dirs`, `info`, `update` | standard directories, system facts, self-update (stable or beta channel; a signed patch from the running version when the release has one). `update` leaves an executable that apt, dnf, brew, or another package manager installed alone, and says what updates it ([how it knows](sys/distribution.md#executables-of-a-package-manager)); `--force` replaces it all the same. At a terminal, termancy says after a command when a newer release is out, from a lookup made at most once a day while a command runs; `update.notice = false` in its config.toml, `TERMANCY_NO_UPDATE_NOTICE=1`, or `NO_UPDATE_NOTIFIER=1` turns that off. `update`, `md`, and `cfg` with a URL go through the proxy `HTTPS_PROXY`, `HTTP_PROXY`, or `ALL_PROXY` names (`http://` ones only), except to hosts in `NO_PROXY`, as curl does; a proxy that refuses is an error, never gone around |
| `install` (`--dir`, `--no-path`, `--completions`, `--man`), `uninstall` | copy termancy into `~/.local/bin` (`%LOCALAPPDATA%\Programs\termancy` on Windows) with its completion script and man pages, say how to put it on `PATH` (and at a terminal offer to add the line to the shell's startup file), and take back exactly what was recorded |
| `service install -- args...`, `show`, `status`, `start`, `stop`, `uninstall` | termancy as a per-user background service: a systemd user unit, a launchd agent, or a Windows logon task, with a log in the state directory and a restart policy |
| `service schedule <when> --name <name> -- command...` | any command at times (`every 15m`, `every 6h`, `03:00`, `mon-fri 09:30`), with a systemd timer, launchd, or Task Scheduler ([how they differ](sys/system.md#schedules)); `--dry-run` prints the definition; `service status --name <name>` says when it last ran and runs next, `start` runs it now |
| `version`, `help [command...]`, `help --search <words>` | |
