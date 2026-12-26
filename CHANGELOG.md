# Changelog

Notable changes, newest first. The format follows [Keep a Changelog](https://keepachangelog.com),
and versions follow [Semantic Versioning](https://semver.org) as
[docs/stability.md](docs/stability.md) describes. Work before the first entry is in the
git history.

## Unreleased

### Breaking

- **`cfg.schema.writeStarter` takes options,** and `termancy cfg init --schema` writes a
  reference to the schema first; `--schema-ref ""` leaves it out.
- **A root `$schema` that holds a string is not a setting:** `Config` drops it, so a settings
  type with such a field no longer receives it.
- **`cfg.schema.validate` follows `$ref` within the schema,** so files that passed may fail, and
  reports no unknown keys where the schema has `patternProperties`. `cfg validate` warns in
  tables inside lists and behind `$ref` too.
- **`TrueType`'s `Outline.Segment` has a `cubic` variant:** exhaustive switches need a branch.
- **`sys.ssh`:** `Client`'s `stream`, `reader`, and `writer` fields are one `link`,
  `Server.SessionWriter.session` is `channel`, and `sftp.Status` is non-exhaustive, so a switch
  over it needs an `else` or `_` prong.
- **`cli.Context.render` can fail with `error.UsageFailed`,** for a value the user's
  `--fields`, `--sort`, or `-o csv` cannot apply to.
- **Components on narrow terminals:** an explicit `width` is bounded by the terminal's;
  `Viewport.terminal_width` is optional, null until a resize; `Table.widths` gives 0 for a
  column there is no room for, and left and right move between columns while some are left
  out; `textarea` needs `input` and `search`.
- **`tui.Cmd.Item` has `cancel` and `cancel_timer` variants,** so exhaustive switches need
  branches; `Program.takeWork` returns a `Program.Job`, finished with `Job.end`, and the
  `queued_work` field is gone.
- **`tui.sources.process` and canceled children:** a child that does not inherit standard
  input runs in its own process group (a job object on Windows), so it cannot read
  `/dev/tty` and canceling stops everything it started. A canceled or timed-out child that
  ignores SIGTERM is killed after two seconds.
- **`term.input.Report` has a `clipboard` variant, and `tui.Cmd.Item` a `paste` one:**
  exhaustive switches over them need branches.
- **`table` and `textarea` components:** `textarea`'s `undo_steps` and `redo_steps` are one
  `history: tui.History(Snapshot)` (`undo_limit` stays); `table` requires `input`; in a
  table with editable columns, a click focuses a cell instead of choosing the row.
- **tui components and `search`:** `Pager.search` is a `Search` (it was an `Input`), and
  `searching`, `matches`, `current`, and `message` moved under it; `Pager.Match` gained
  `item`. textarea, logview, diffview, form, and editor require `search` (`termancy tui
  add` copies it in). `LogView.Action` and `DiffView.Action` gained `find`, `next_match`,
  and `previous_match`; Esc clears a kept search before it quits, and diffview's n and N
  follow matches while one is kept.
- **The shell and line editor are linked only into apps with a `.repl` command built by
  `cli.command`** (about 25 KB less for the rest): a `Command` literal with `.repl = true`
  that `cli.command` did not build shows its help instead of a shell.
- **`term.Regex` refuses patterns it cannot run:** a construct it does not support
  (`\p{..}`, `\g<name>`, conditionals, `\K`, unknown escapes) is `error.InvalidPattern`.
- **`term.graphics.writeKittyDelete` takes a placement** (`?u32`), and `term.Buffer` keeps
  `graphics.place` marks in `graphics` and `graphic_bytes` instead of dropping them.
- **`sys.update.apply` returns `Applied`** (which path ran, and why a patch failed);
  `Plan` gains `patch` and `patch_signature`.
- **`cfg.Format` has `.csv`, `.tsv`, and `.plist`:** exhaustive switches over it need
  branches.
- **tui components take text from `Messages`:** `confirm.prompt`, `affirmative`, and
  `negative`, `Form.required_message`, `too_few_message`, `Form.Confirm.affirmative` and
  `negative`, and `Prompts.invalid_message` are optional; null takes the translated text.
  Form's `Styles.*` themes are `fromTheme` of the matching `tui.Theme`.
- **tui:** `progress` and `notification` are reserved `Model` declaration names, and
  `Cmd.Item` has a `.notify` variant (exhaustive switches over it need a branch).
- **`cfg.ini.write` takes a third argument, `WriteOptions`** (empty for now), as the other
  formats' `write` do: `ini.write(writer, value, .{})`. `kdl.write` has the same shape.
- **`cfg.encrypted.encrypt` and `decrypt` take `io` first:** `encrypt(io, arena, ...)`,
  `decrypt(io, arena, ...)`, as the rest of `cfg` does.

- **`cli.Flag.check` is `Flag.accepts`,** as `Command.Positional.accepts` and
  `Command.validate` are now named (`field`'s names for a type test and a check across
  fields). `cli.flags` builds it; only a `Flag` written by hand needs the new name.

- **A `Cmd.stream` without concurrency fails `run` with `error.ConcurrencyUnavailable`**
  instead of running inline, where an endless stream hung in raw mode.

- **`list`, `table`, `tabs`, and `select` map clicks by zone:** their `top` fields are
  gone (a `zone` id replaces them) and `List.handleMouse` takes only the mouse. A click
  needs a `Program` or `testing.Driver`, which attach the frame's zones; two components
  of one kind in a view need distinct `zone` ids.

- **The `progress` component animates through `motion.Animation`:** its `spring`,
  `frame_interval`, `frame_id`, `shown`, `velocity`, and `moving` fields became one
  `motion` field. Copies made with `termancy tui add` keep working until updated.

- **`Config.changed` takes `*Config`**, not `*const Config`: it notes when a file it
  compared by its bytes has settled. Call it from the thread that owns the `Config`.
- **`termancy ui` commands behave differently:**
  - `write` submits with enter; ctrl+j (or alt+enter) starts a line, and Ctrl-D
    still submits.
  - `log` takes its arguments as one message, joined by spaces; key value pairs need
    `-s`/`--structured`. `-f`/`--format` is a printf format, so the output format moved
    to `--formatter text|json|logfmt`, and `--format=json` is refused rather than misread
    as a message. The default level is `none` (no level written), and `--min-level` reads
    `TERMANCY_LOG_LEVEL`.
  - `spin` hides the command's output where standard output is a terminal unless
    `--show-output`, `--show-stdout`, `--show-stderr`, or `--show-error` asks for it, and
    its default spinner is `dot` (`--spinner dots` gives the old one).
  - `table` reads CSV as Go's `encoding/csv` does: a stray quote is an error unless
    `--lazy-quotes`, and a line with another number of fields than the first is one unless
    `--fields-per-record`. `--height` counts the table's lines, header and border included,
    and defaults to `0`, which fits the terminal (it was 10 data rows).
  - `pager`: esc exits 0, as q does; an argument that names no file is shown as the text
    itself; empty standard input is a usage error (status 2).
  - `choose` has a `Choose:` header unless `--header` is given, and `filter` fills the
    terminal on the alternate screen unless `--height` is given.
- **A line feed is ctrl+j, not enter:** `term.input` decodes LF (0x0a) as ctrl+j, as Bubble
  Tea and crossterm do; enter is CR, which every terminal sends in raw mode (Windows
  consoles with virtual terminal input too). The `textarea` component takes ctrl+j as enter.
- **Components and `sys.log`:** `Pager.rows` holds `Pager.Row`s (`bytes`, `line`, `pen`),
  slices of `Pager.plain`, the text without its escape sequences, and `Pager.current` is an
  index into `matches`. In the `filepicker`, right and l only open a directory (enter
  chooses), and the highlighted row is bold (`styles.selected`). `sys.log.Level` has a
  `none` variant (charm's `Print`), so an exhaustive `switch` over it needs a `.none` arm.
- **`cfg.Value` has a date-time kind:** `.datetime` holds the text of a TOML offset
  date-time, local date-time, local date, or local time, and `toml.parse` gives one where it
  gave a `.string`. An exhaustive `switch` over a `cfg.Value` needs a `.datetime` arm. TOML
  writes a `.datetime` bare and a `.string` always quoted; JSON and ZON write a date-time as
  a string, and YAML, INI, and dotenv as plain text, which they read back as a string. A
  `[]const u8` setting and `cfg.DateTime` decode it, `encode` makes one from a `DateTime`, a
  schema's `string` type accepts it, and `cfg.infer` (so `cfg set`, `--set`, and flags)
  infers one from text such as `2024-01-01`.
- **`pub const meta` is gone; what a field means and how it is spelled are separate:** what
  a field means (help, `secret`, `deprecated`, and checks) is a `field.Spec`, in the new
  `field` library that `cli` and `cfg` both import, keyed by type so one spec covers every
  place a type occurs. How it is spelled comes per place from `cli.flags(T, Specs, options)`
  and `cli.args(T, Specs, options)` (short, name, env, count, split, prompt, completion with
  `.complete = .from(fn)`, requires, internal) and from `cfg.settings(T, Specs, keys)` (key,
  renamed_from, env, merge). `.min`, `.max`, `.min_len`, `.max_len`, `.one_of`, and
  `.pattern` are checks: `.checks = &.{ .min(1), .max(64) }`, `.oneOf(...)`, `.glob(...)`,
  `.each` for a list's elements, and `.from(fn)` for any rule of your own. A flags struct's
  `validate(flags, ctx)` and a settings struct's `validate(self)` become `Spec(T).checks`.
- **Flag groups move into the flag set:** a command's `.exclusive`, `.together`, and
  `.one_required` are `cli.flags` options naming fields (`.exclusive = &.{&.{ .json, .yaml }}`),
  checked at compile time.
- **A flag's configuration key is its field's path:** the `.key` option is gone. A flag in a
  group (`fetch: struct { concurrency: u8 }`, `--concurrency` with the group's prefix
  dropped) or below a command's `.settings` carries its path to `Config.bindFlags`, which
  follows keys a settings type renamed; `bindFlags` now leaves out every record whose key
  the configuration does not know (`setFlag` still sets any).
- `Config.setDefaults` takes the settings type first, and is only for defaults other than
  the struct's: `Config.initFor(X, gpa)` makes a configuration that knows a settings type
  and its defaults from the start (`decode` registers its type by itself, and
  `Config.register(X)` does so on a configuration made with `init`). `setDefaults(X, value)` replaces what the struct's
  defaults set at those keys rather than merging with them.
- A layer naming another variant of a choice replaces the lower layer's, instead of both
  being set ("set only one of disk and s3").
- **Each tui component's file is its type:** `const Select = @import("ui/select.zig");`
  in place of `@import("ui/select.zig").Select`, and its other declarations are the type's
  (`Select.Status`, `Form.Field`). The `components` module exports them by type
  (`components.Input`, not `components.input.Input`), and `Spinner.frames`, the frame sets,
  is `Spinner.frame_sets`. Likewise `sys.Version` replaces `sys.version.Version`, and
  `sys.version.parse` is `sys.Version.parse`.
- A command's checks across its flags' fields run before its hooks (`Command.validate`), and
  report every failure; a single value's checks run as it is parsed. Checks only run on
  values given: a default that fails its own checks is no longer an error.
- A nested struct in a settings type without a default decodes from its fields' defaults
  when its table is missing, instead of being a missing key.

- **snek is now termancy, and the `platform` library is `sys`:** the program, the package
  (`.termancy` in `build.zig.zon`, with a new fingerprint), the repository URL, release
  archives (`termancy-<os>-<cpu>`), configuration files and directories (`termancy.toml`,
  `~/.config/termancy`), environment variables (`TERMANCY_*`), and plugins (`termancy-<name>`).
  `@import("platform")` is `@import("sys")`. Files encrypted by `cfg.encrypted` start with
  `termancy-encrypted`, which the encryption authenticates, so files sealed as
  `snek-encrypted` must be decrypted with snek and sealed again. Entries below keep the old
  names.
- **snek's commands are grouped by what they act on, not by library:** `platform` is gone;
  its `dirs`, `info`, `update`, `release`, and `ssh` move to the top level, and `platform
  webauthn` becomes `passkey`. `cli freeze`, `cli record`, `cli explain`, `tui md`, `tui
  image`, and `tui serve` move to the top level too. The shell-script widgets and `demo` move
  from `tui` to `ui` (`snek ui choose`); `tui` keeps `init`, `add`, `list`, and `diff`.
- **snek uses the library's built-ins:** `platform update` without a terminal (or under CI)
  and without `--yes` exits 1 naming `--yes` (was 2), and a declined update says "not
  confirmed; nothing was done". `platform update`, `tui add` (several components), `cli
  record`, and `cli freeze` report progress as `✓ <step>` lines on stderr (redrawn in place
  at a terminal; nothing with `-q`). `cli record` loses its own `-q` for the built-in one;
  `tui serve` shows connections only with `-v`; `platform ssh run`'s "added <host>" line is
  a warning.
- `cli.spec`, `parse`, `values`, `text`, `shell`, and `output` move to `cli.internal`, and
  `cfg.scalar` and `format` to `cfg.internal`; what was stable in them stays at the root
  (`cli.command`, `cli.flagsOf`, `cli.Defaults`, `cfg.Format`, `cfg.Duration`, `cfg.ByteSize`,
  `cfg.DateTime`, `cfg.infer`). `cli.json.schemaType`, `cli.plugins.isName`, and
  `App.max_response_file` are no longer public.
- Flag meta `.config = "a.b"` is `.key`, and `cli.Flag.config` is `Flag.key`.
- `cli.docs.writeWith` and `writeManTreeWith` fold into `write(writer, root, format, options)`
  and `writeManTree(io, dir, root, options)`; pass `.{}` for the defaults.
- `cfg.Config.bindFlags` leaves out flags whose key the configuration does not know (once it
  knows its keys, from `setDefaults`, `decode`, or `registerKeys`), so `--config` and
  `--verbose` no longer become settings; a flag with `.key` always binds. `setDefaults`
  registers the struct's keys.
- `cfg.edit` writes a new nested key into TOML as a `[table]` section, not a dotted key.
- `Config.loadFile`, `loadDir`, and `loadVariants` set `Diagnostic.file` on syntax errors:
  print `"{f}"`, not `"{s}:{f}", .{ path, diag }`.
- `tui.Program(M).init` takes `*M`: the model stays the caller's, is updated in place, and is
  never copied or freed, so components may borrow slices of it; `program.model` is `*M`.
  `tui.testing.Driver(M).init(gpa, model, opts)` returns the driver
  (`var d: Driver(M) = try .init(...)`), which owns its model and frees it in `deinit`
  (`pub fn deinit(*M)`); drop any `d.model().deinit()`, now a double free.
- `platform.web.Server.Config.handler` is a `web.Server.Handler`; `serveConnection` and
  `tui`'s `resize_poll` are no longer public.
- `tui.Options.suspend_on_ctrl_z` defaults to `false`: Ctrl+Z reaches the model as a key, so
  `input` and `textarea` undo works out of the box. To suspend, set
  `.suspend_on_ctrl_z = true` or return `Cmd.suspend_process` from `update`. `snek tui input`,
  `write`, `filter`, and `pager` undo on Ctrl+Z; `choose`, `confirm`, `file`, and `table`
  still suspend.
- A fifth module, `term`, holds what used to be `tui`'s terminal layer (`ansi`,
  `capability`, `width`, `input`, `Terminal`, `Style`, `layout`); `tui` re-exports all of
  it, so `tui.Style` and the rest still work, but a build that wires modules by hand must
  give `cli` and `tui` the `term` import.
- `cli.Environment.color` is a color level (`term.capability.Color`) instead of a bool,
  and `Environment` has `err_color`; help is colored only when standard output is a
  terminal (it used to be whenever a size was known).
- `tui.Program` draws by cell, so the bytes it writes are different (and fewer); tests
  that compared exact output need new expectations. `tui.testing.Screen` is
  `term.vt.Screen`.
- `term.width` splits grapheme clusters by UAX #29 (Unicode 17): CR LF is two clusters, as
  terminals draw it, and a lone regional indicator is one column wide.
- `Style` expands tabs to four spaces (`tab_width`; null keeps them).
- The `form` component was rewritten as huh's: `Field.kind` is one of `input`, `text`,
  `choice`, `select`, `multi_select`, `confirm`, `file`, `note`; the `markdown`
  component scrolls and needs `viewport`.

- `cli.complete.Builtins` is now `cli.complete.Options`. Completion scripts call
  `__complete2`, which adds directives (files, directories, no space); `__complete` still
  answers for scripts generated earlier.
- `snek platform update` installs from archives: releases publish
  `snek-<os>-<cpu>.tar.gz` (`.zip` on Windows) instead of bare executables.
- `snek platform update` requires an Ed25519 signature (`<archive>.sig`) made with the
  release key, and `release.yml` fails without the `SNEK_SIGNING_KEY` secret.
- Error sets gained members: `platform.update.ApplyError` (`ArchiveInvalid`,
  `ExecutableMissing`), `platform.webauthn.VerifyError` (`SignatureInvalid`,
  `SignCountRegressed`), and `platform.ctap.CommandError` (`PinInvalid`, `PinBlocked`,
  `PinNotSet`; the PIN statuses used to all be `PinRequired`).
- `platform.ctap.assert` takes an `AssertOptions` (`keepalive`, `pin`) in place of the
  keepalive, and `ctap.Channel` keeps the `io` it was opened with.
- The `__complete2` protocol has a `:prefix` directive; scripts from before it do not
  know it.
- `cfg.dotenv.write` returns `error.Unrepresentable` for a key whose variable name would
  read back as another path (a section key ending in `_`). It used to write a name that
  read back wrong or not at all.
- `tui.Msg` (and `Message(T)`) has a `report` variant and `tui.input.Event` a `report`
  variant, `tui.Cmd.Item` has `handoff` and `suspend_process`, and
  `tui.ansi.Color.Layer` has `underline`: exhaustive switches over them need a case.
- `tui.Program` handles Ctrl-Z itself on POSIX systems (`Options.suspend_on_ctrl_z`); it
  used to reach the model as a key.
- `cfg.Diagnostic` has a `file` field, and its `format` writes
  `file:line:column: key: message` with whatever of those is known.
- `Config.decode` fills in the file and position of its diagnostics (see Added).
- `tui.Cmd.Item` has `work`; `tui.testing.Screen.Cell` has a `pen`.
- `cli.parse.Source` has `config`; `cli.Command` and `cli.Flag` have new fields (all with
  defaults); `cli.Messages` has new sentences, so a translation written against the old
  table leaves them English.
- The `form` component's `Field` has a `kind` (`.input` or `.choice`) in place of
  `input`; `Field.deinit` frees it.
- `snek cfg` reads a top-level `current_profile` key as the profile to apply when none is
  given (`snek cfg profile use` writes it).
- Removing a key with `cfg.edit` (and `snek cfg unset`) also removes the comment lines
  directly above it and the blank line it would leave behind.
- dotenv rejects variable names that start with a digit.
- `CI=0` and `CI=false` no longer count as CI (for color as well as for interactivity).
- Deprecated commands are no longer listed in help, offered by completion, suggested, or
  reached by prefix; typed in full they still run, with their warning.
- `cfg.encrypted.Decrypted.plaintext` is `[]u8` (it is wiped), and diagnostics no longer
  quote lines of encrypted files.
- `webauthn.Registration.credential` takes `arena` and the relying party's `Expected`
  (`.credential(arena, .{ .challenge, .origin, .rp_id })`), which it checks the
  registration against.

### Added

- `termancy record play <file.cast>` plays an asciinema recording in this terminal
  (`--speed`; space pauses, left and right jump 5 seconds). What is drawn is the emulated
  screen, so a recording cannot write your clipboard.
- **`termancy cfg lsp` and `cfg.lsp`:** a language server for configuration files: problems,
  completion, and hover from a JSON Schema on this machine; values are never shown.
- **Starter files name their schema,** so that editors check them: `cfg init --schema` and
  `--schema-ref`, `cfg.schema.reference`, `writeReference`.
- **`cfg.schema.lint`, `cfg.schema.Rules`, and `Diagnostic.about`;** `cfg.schema.build` writes a
  setting's own variable as `x-env`, which `.env.example` files use.
- **`termancy record` writes asciinema `.cast` recordings,** and converts them to what it
  writes.
- **OpenType fonts with CFF outlines (`.otf`)** in `term.TrueType`, for `record` and `freeze`.
- **WebP** in `term.image.readWebp`, `image.decode`, and `termancy image`: lossy, lossless, with
  alpha, and an animation's first frame.
- **`sys.ssh.SftpClient` and `Client.sftp`:** files and directories over SFTP, whole files with
  progress. The server offers `posix-rename@openssh.com`.
- **`sys.ssh.config`:** what a `~/.ssh/config` says of a host, never running anything it names;
  `Client.connectThrough` goes through jump hosts, and `Client.Config.identities` takes several
  keys.
- **`termancy ssh get` and `ssh put`,** and `-F` on them and `ssh run` for an OpenSSH
  configuration.
- **`sys.login`:** OAuth logins by browser or device code, kept in the keychain and renewed;
  `cli.auth` mounts `login`, `logout`, and `whoami` over it. `examples/oauth` joins them.
- **`sys.Proxy`:** HTTP requests go through `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`, and
  `NO_PROXY`, for any `std.http.Client`; `termancy update`, `md`, and `cfg -c URL` honor them. A
  proxy that refuses is an error: nothing is sent around it or in clear text. Only `http://`
  proxies are supported.
- **`sys.Cache`:** values kept between runs, with an expiry, a size limit, and stale values
  served while one caller refreshes them; for slow shell completions.
- **`sys.RotatingFile`:** a log file that starts anew by size or by time and keeps the last few.
- **`sys.otlp`:** spans to an OpenTelemetry collector over OTLP/HTTP, sent only when asked.
- **`term.markdown.Stream`** renders Markdown as it arrives, each finished block once.
- **The `chat` component:** a conversation whose messages stream in as Markdown, over an input
  box; it follows the end until you scroll up.
- **The `jsonview` component, and `termancy cfg view <file>`:** a configuration file as a tree
  that folds and searches, with keys that copy a value or its path; secrets hidden.
- **`term.wrap_mark`, `term.width.wrapStyledMarked`, `Row.writeMarked`, and `partialEnd`, and
  `term.markdown.Options.mark_wraps`,** for views of your own that wrap text. The marks (OSC
  7702) are in what a component's `view` writes and never reach the terminal.
- **`ctx.rows(Row)`** writes rows as they come, page by page, in every output format, with
  `--fields`; an error midway closes the list, so JSON and YAML stay valid documents.
- **Resumable flows:** `.resumable` and `Flow.runResumable` add `--resume`, which goes on where
  a failed, interrupted, or killed flow stopped. Secrets are never saved, but asked for again.
- **`.watch` on a command** adds `--watch`, which runs it again when its files change.
- **`cli.mcp`:** progress from `ctx.progress`, and read-only commands as resources
  (`Options.resources`).
- **`sys.process.Tree.stopWithin` and `endWithParent`;** a `sys.watch` path `"dir/."` watches a
  directory's contents.
- **`form` and `settings` scroll:** a form with more rows than the terminal shows the rows
  around the focused field, and in a list too tall for the terminal, those around its cursor.
- **`cli.mcp.commandWith(.{ .timeout = ... })`** stops a call that runs longer, with what it
  started, and tells the model; without it calls have no time limit, as before.
- **Choosing output columns:** `.columns = Row` gives a command with `.output` the flags
  `--fields name,size` and `--sort size` (`--sort=-size` descending), and `-o csv`; an
  unknown field is a usage error before the command runs, and completion offers the names.
- **Secrets off the command line:** `.from_file` lets a secret flag be read from standard
  input (`--token -`) or a file (`--token-file path`); `.reads_stdin` says a command reads
  standard input itself.
- **`cli.mcp.command`** serves the commands that opt in with `.mcp` as Model Context
  Protocol tools over standard input and output (revisions 2026-07-28, 2025-11-25, and
  2025-06-18). Each call runs in a process of its own, secrets are never arguments, and a
  command with `.confirm` needs `.skip_confirmation`.
- **Fitting text to the columns there are:** `term.layout.narrower`, `beside`, and `Flow`;
  `Style.paintWrapped`, `paintCut`, and `within`; `FullHelpOptions.width` stacks the full
  help's columns. `tui.testing.MonkeyOptions.fit_size` is the smallest terminal `fit` is
  checked on.
- **Canceling background work:** `tui.Cmd.cancel(id)` stops the `work` and `stream` jobs
  with that id, and `workLatest` and `streamLatest` make the newest job replace older ones;
  nothing of a canceled job reaches the model, and the program never waits for it.
  `Model.unstarted` frees the argument of one that never began.
- **`tui.Cmd.after`,** a timer each call starts over (debounce), and `Cmd.cancelTimer`.
- **`tui.Stack`:** a program of several screens: push one, pop it with a typed result for
  the screen below; ticks and job results go to the screen that asked. Example `trips`.
- **The `combobox` component:** a text input with a drop-down of matching choices, given or
  loaded as you type, with keys, the mouse, and plain mode.
- **`sys.walk`:** walks a directory tree as git sees it (nested `.gitignore` files,
  `info/exclude`, global excludes), with options for symbolic links, depth, kinds, and
  hidden files; an unreadable directory is reported and the walk goes on. `sys.gitignore`
  is the patterns alone.
- **Stopping a process with everything it started:** `sys.process.Tree`, and
  `Options.reach = .tree` for `sys.process.capture` (a process group on POSIX, a job object
  on Windows).
- **`sys.retry`:** backoff with jitter, a deadline, and `Retry-After`. `sys.download` uses
  it, and honors a 5xx answer's `Retry-After`, up to a minute.
- **`${secret:cmd:<command>}`** reads a secret from a program such as `op`, `vault`, `aws`,
  or `pass`. It is off until `Config.useSecretCommands`; only allowed programs run (no
  shell), with a timeout and a size cap, and the program's error output goes into the
  diagnostic.
- **Profiles inherit:** `inherits = "base"` (or a list); cycles and missing parents are
  reported with suggestions (`Config.checkProfiles`), and `cfg explain` names the profile a
  value came from.
- **`When`** (`field.When`, also `cli.When` and `cfg.When`) reads times people type
  (`yesterday 9am`, `next fri`, `in 2h`, `3 days ago`, ISO dates) as a flag type or a
  configuration value; `parseDuration` reads `1h30m`, `2 days and 3 hours`, and `PT90M`.
- **Structured errors:** `ctx.report(Problem)` reports an error with a code, hint, docs
  link, and context, in text or JSON; `cli.problem.explainCommand` mounts `explain <code>`.
- **`cli.install.command` and `uninstall_command`** install a program into the user's own
  bin directory with its completions and man pages and say how to put it on PATH; uninstall
  removes exactly what was recorded. `termancy install` and `termancy uninstall`.
- **Clipboard reading:** `tui.Cmd.paste` reads the clipboard into a `.paste` message, from
  the terminal (OSC 52) where it answers, else through `Options.read_clipboard`;
  `tui.clipboard.read` uses pbpaste, wl-paste, xclip, xsel, or PowerShell, and `tui.run`
  sets it (`RunOptions.system_clipboard`). It is never read on the server under
  `runSession`. Ctrl+v in `input`, `textarea`, `form`, and `editor` uses it when the
  terminal did not paste. `term.input.Report.clipboard` and `ansi.queryClipboard`.
- **The `hints` component:** ctrl+space labels every clickable part with home-row letters,
  and typing a label clicks it as the mouse would; `Hints.Wrap(App)`.
- **The `devtools` component:** f12 shows the last frame's bytes and time, the terminal and
  what it can show, the last messages, and the focused part, and underlines clickable
  parts; `DevTools.Wrap(App)`. `Model.frameDrawn(*Model, tui.FrameStats)` is measured only
  for models that declare it; `tui.Forward` passes a wrapped model's declarations on.
- **`tui.testing.monkey`** drives a model with random keys, mouse, resizes, pastes, focus,
  and time, and prints the seed and events on failure; `zig build monkey` runs every
  component at length.
- **`tui.History(T)`:** undo and redo for a model by snapshots (`record`, `undo`, `redo`) or
  commands (`push`, `undoSteps`, `redoSteps`), grouped (`beginGroup` and `endGroup`) or
  joined by key within a time window, keeping at most `limit` steps. `textarea` uses it.
- **`table` edits cells in place:** `Column.editable` takes a kind (text, number, choice,
  toggle), a `validate` fn, and choices. Enter, f2, or a second click opens an input in the
  cell; tab and shift+tab move to the next editable cell. The program applies each `Edit`
  through `apply` and may refuse it, with the reason under the table; ctrl+z and ctrl+y
  undo and redo; plain mode offers a column to change. `Source.prefix` draws inside the
  first column.
- **The `treetable` component:** a table whose rows have children, with an outline column
  that expands and collapses by key or a click on its marker, lazy children from a `load`
  callback, siblings sorted within their parent, `setQuery` keeping ancestors shown, and
  edits by stable row ids.
- **The `search` component,** an embeddable search bar: smart case, regular expressions or
  plain text, incremental, a "3/17" count, wrap-around, history (`State`), and replacing
  one or all after a confirmation. Hosts implement `searchItems`. `pager` uses it (up and
  down recall earlier searches); `textarea.searchable` finds with ctrl+f and replaces with
  ctrl+r, each replacement one undo step; `logview` finds with ctrl+f beside its filter;
  `diffview` searches both sides; `table` and `tree` gain `searchItems`.
- **The `editor` component:** code on a `textarea`, with syntax highlighting (built-in
  languages re-lexed only from the change, and TextMate grammars), line numbers, diagnostic
  signs with the cursor line's message, bracket matching, auto-indent, soft tabs, and find
  and replace; `Textarea.viewWith` draws over the text. `termancy ui demo editor`.
- **`ctx.parallel(tasks, .{ .jobs, .verbose })`** runs tasks at once, each with a live
  line and its output kept apart, then prints the failed ones' output in full; `-q`, and
  Ctrl-C cancels the rest. Without a redrawing terminal each task's line and output are
  written as it finishes.
- **Line editor:** a kill ring (ctrl+w, alt+d, ctrl+u, ctrl+k, ctrl+y, alt+y), undo
  (ctrl+_), alt+b and alt+f, and vi's keys through `repl.Options.editing_mode = .vi` or
  `<APP>_EDITING_MODE=vi`.
- **Aliases from config:** an alias may name another, a loop is a usage error, a command of
  the same name wins with a warning, and root help lists aliases and completion offers
  them; `cfg.Config.pairs` reads an `[alias]` table.
- **`cli.crash.handler`** as `pub const panic`: restores the terminal, saves a report
  (redacted arguments, stack trace) in the state directory, says where it is, and exits 70.
- **`cli.debug.command`** (`debug-info`) prints a Markdown bug report: version, platform,
  terminal, locale, the environment variables flags read (secret values hidden), and the
  app's own sections; `cfg.Config.writeExplained` writes each setting with where it came
  from.
- **`sys.watch`, one native file watcher** (in the shared std-only module `src/watch`):
  waits until one of a set of files changes or a timeout passes, through inotify, kqueue,
  or Windows change notifications, polling on WASI, network file systems, or when the
  kernel refuses; cancellable through `Io`. `cfg.Watch.run` and `tui.sources.follow` wake
  on it instead of only polling.
- **`sys.download(client, url, dir, path, options)`:** writes to `.part` and renames into
  place, resumes with Range and If-Range, retries with backoff on network errors and 5xx,
  checks SHA-256, limits the size, and reports progress. `sys.update` and the remote config
  source make their requests through it.
- **`sys.update_notice`:** an opt-in "new version available" line after a command, looked
  up at most once a day while the command runs and cached in the state directory; only at
  a terminal, never in CI, off with `<APP>_NO_UPDATE_NOTICE` or `NO_UPDATE_NOTIFIER`.
  `termancy` shows it (`update.notice = false` turns it off); `sys.update.latest` finds
  the newest release.
- **The `terminal` component:** a program in a pane on a pseudo-terminal (`term.Pty`,
  ConPTY on Windows) drawn by `term.vt`: colors, wide characters, the cursor, scrollback
  with the wheel, keys, pastes, and the mouse while focused (ctrl+] releases), resizes,
  and its exit as a message; `termancy ui demo terminal`.
- **Hover, tooltips, and menus:** `tui.Hover` gives the zone part under the pointer,
  opt-in through `Cmd.mouse(.motion)`; `list` (so `select`, `multiselect`, `filter`) and
  `table` draw the hovered row in `styles.hover`. The `tooltip` component shows a note
  after a delay; `menu` is a context menu opened by a right click or shift+f10.
  `tui.layout.overlay` draws a block over a screen, keeping its zones.
- **Saved UI state:** `tui.state` saves what users adjust as ZON and reads it back;
  `split`, `table`, `tabs`, `filter`, and `palette` have `State`, `saveState`, and
  `restoreState`. `palette` lists the actions picked last first.
- **Rebindable keys:** `tui.keymap.parseOverrides` reads `"quit = ctrl+q, q"`,
  `checkOverrides` reports unknown actions and bad keys with suggestions, and `useKeys`
  applies them so help shows the new keys.
- **`Config.setInFile` and `unsetInFile`** write one setting into the file that sets it
  (or a given one, created when missing), keeping its comments. A value the settings type
  refuses is refused and nothing is written; a format that cannot make the change in place
  is named unless `rewrite` is set.
- **The `settings` component:** a form over an application's settings (a field per
  setting by kind, secrets masked, help, defaults as placeholders, groups as pages) that
  saves only what changed through a callback and shows a refusal on its field.
  `examples/settings edit` builds it from a settings type and saves with `setInFile`.
- **Snapshot updates:** `TERMANCY_UPDATE_GOLDEN=1` rewrites only golden files that differ,
  prints each one's diff, and does nothing under `CI`; `golden.expectInline` (used by
  `Driver.expectFrame` and `expectScreen` and `cli.testing.Run.expect`) prints the new
  text as a literal to paste.
- **`term.bidi`:** right-to-left text (Hebrew, Arabic) in visual order by the full Unicode
  Bidirectional Algorithm (all 91,707 cases of BidiCharacterTest.txt pass), wrapped before
  reordering, colors kept, with optional Arabic joining; opt-in for tables through
  `Table.bidi`. About 47 KB, only in programs that call it.
- **Charts:** the `chart` component draws braille line charts with several series, axes,
  ticks, legends, and auto or fixed ranges; scatter plots; and heatmaps with a scale
  legend, all with monochrome fallbacks.
- **TextMate grammars:** `highlight.Grammar` highlights any language from a
  `.tmLanguage.json`, styled by kind or by a scope theme; `Regex` understands the
  Oniguruma syntax grammars use (lookaround, atomic and possessive groups, backreferences,
  named groups, inline flags); `termancy md --grammars DIR` highlights code blocks with
  them.
- **New tui components:**
  - `calendar` and `datepicker`: month and year views, marked days and ranges, min and max,
    keyboard and mouse, and a plain-mode date prompt;
  - `colorpicker`: 16 colors, 256 colors, and HSV or hex, limited by the color level;
  - `diffview`: split or unified, word-level highlights, line numbers, next and previous
    hunk;
  - `logview`, with `examples/logs`: levels detected and coloured, a typed filter, the
    lowest level shown, following the tail, and a cap on lines kept;
  - `image`: fill, contain, or cover in a box of cells, with alt text when there is no
    graphics protocol.
- **`table` sorts and resizes columns:** `sortable` (s or a click on a title, `compare`,
  `Source.sort`) and `resizable` (`<` and `>`, or dragging the line after a title).
- **Images in frames:** `term.graphics.place` puts a picture in a frame; the Renderer draws
  it again only when it moves or changes and takes it away when it goes (kitty by image
  and placement id, sixel and iTerm2 by rewriting their cells). `markdown`'s `images`
  option draws local pictures on paragraphs of their own.
- **`sys.service`** writes and manages a per-user background service (a systemd user unit,
  a launchd LaunchAgent, a Windows logon Scheduled Task) with environment, log file, and
  restart policy; `termancy service install|show|uninstall|start|stop|status`.
- **SSH:**
  - agent forwarding on the server (`Config.agent_forwarding`, `Session.agent_path`,
    `serve --agent-forwarding`) and the client (`Config.agent_socket`,
    `Session.forwardAgent`);
  - an SFTP v3 server, `sys.ssh.sftp`, rooted at a directory, sandboxed, read-only on
    request (`serve --sftp DIR [--sftp-read-only]`);
  - OpenSSH user certificates (`sys.ssh.certificate`, `Config.trusted_user_cas`,
    `serve --trusted-user-ca`): CA signature, principals, validity, `force-command`,
    `source-address`, and the `permit-*` extensions.
- **Update channels and patches:** `termancy update --channel stable|beta`
  (`TERMANCY_CHANNEL`, `update.channel`). `sys.delta` makes and applies binary patches;
  `sys.update.apply` tries a signed patch from the running version and falls back to the
  whole archive; `termancy release diff` makes patches, and release builds publish them
  signed, with `<archive>.unpacked` lines in SHA256SUMS.
- **Drag and drop:** `tui.Drag` follows a press, motion with the button held, and the
  release in a zone. `list` is `reorderable` by dragging or alt+up and alt+down, returning
  a `Reorder` to apply; `split` panes resize by dragging their border or alt+shift+arrows,
  keeping proportions on resize (`reset()`). `testing.Driver` gains `zoneAt`, `mouse`, and
  `drag`.
- **Text selection in full-screen programs:** `Program.Options.selection` (`tui.Selection`)
  selects screen text with the mouse (alt for a rectangle, double click for a word, triple
  for a line), drawn in reverse video and copied with OSC 52 on release or `y`.
- **`layout.flex`:** flexbox layout in whole cells (basis, grow, shrink, min, max, gap,
  padding, justify, alignment, wrap) with `layout.Rect`; `layout.compose` writes blocks into
  rects and keeps zone marks.
- **Keychain secrets:** `${secret:keychain:<service>/<account>}` reads the system keychain
  (macOS `security`, Windows Credential Manager, the Secret Service through `secret-tool`);
  `cfg.keychain`, and `termancy cfg secret set|get|delete`.
- **Three-way merge:** `cfg.merge.three` and `threeText` merge base, ours, and theirs with
  conflicts, keeping the user's comments where the format allows;
  `termancy cfg merge --base <base> <ours> <theirs> [--write]`.
- **`cfg.query`:** dotted paths, `[n]`, `*`, `..name`, and `[?(@.key op value)]` filters;
  `termancy cfg query`.
- **More formats:** CSV and TSV (`cfg.csv`) and XML property lists (`cfg.plist`);
  `termancy ui table` reads CSV through `cfg.csv`.
- **Checked environment variables:** `Config.unknownEnv` reports prefixed variables no
  setting reads, with suggestions; `cfg.schema.envExample` and `writeEnvExample` write a
  `.env.example`; `termancy cfg schema env`, and `cfg validate --env-prefix` warns.
- **Accessible `tui.run`:** under `ACCESSIBLE`, a model with `askPlainly` is asked in plain
  lines instead of being drawn (`RunOptions.accessible`); select, multiselect, filter,
  confirm, input, textarea, table, and filepicker have it.
- **`tui.Theme`** (charm_dark and charm_light, dracula, catppuccin, base16, base) and
  `Theme.Pair`. Every component gets `Styles.fromTheme` and `useTheme`; `Options.theme`
  picks light or dark from the terminal's background, and `base` without colours.
- **Translatable component text:** `tui.Messages` and `tui.messages.german`, set by
  `Options.messages` or chosen by locale from `RunOptions.languages`, with `useMessages` on
  the components and `plain.Lines.messages`.
- **`term.i18n`** holds `Locale`, `detect`, the plural rules, `pick`, and `render`; the
  `cli.i18n` names are kept.
- **Taskbar progress and notifications:** `term.capability` reports which terminals show
  taskbar or tab progress (OSC 9;4) and desktop notifications. `term.live` and `ctx.live`
  report their progress there and clear it on finish, clear, and a terminating signal;
  `tui.Program` sets `Model.progress` and clears it on quit; `Cmd.notify` shows
  `Model.notification` while the terminal is unfocused. The `spinner`, `progress`, and
  `multiprogress` components and `examples/buildlog` use them.
- **`cli.repl` shell integration:** prompts, commands, and their exit status are marked for
  terminals that understand OSC 133; `Options.shell_integration`.
- **`App.autocorrect`** (`.prompt`, `.run`) runs the command a typo is close to, in
  interactive runs.
- **`App.usage_stats`** keeps local counts of the commands and flags used (never values) in
  the app's state directory; `<app> __usage` prints them.
- **`ctx.lock(name, .{ .wait })`:** a single-instance file lock naming the process that
  holds it.
- **`cli.Complete.settings(T, Specs)`** completes `key=value` for a `--set` flag from a
  settings type.
- **Checked help examples:** `$ ` examples carry their expected output, checked by
  `cli.testing.checkExamples(app)`; `App.markdown_help = cli.help.markdown` renders
  descriptions and topics as Markdown with hyperlinks at a terminal (about 136 KB, so
  opt-in).
- **`cfg.DecodeOptions.unknown`:** `.ignore` (the default), `.warn`, or `.reject`, for keys
  no field claims, in one option.
- **`Config.useIni(options)`** says how INI is read, as the other `use*` methods do; the
  `ini_options` field is internal. `cfg.ini.Repeated` names the `.repeated` choice.
- **`cfg.Place`** is exported, as `cli.GroupPlace` is: one key place shared by every
  struct a type occurs in.
- **The wrapped type has one name, `Type`:** `cli.flags(...).Type`, `cli.args(...).Type`,
  `cfg.settings(...).Type`, `field.Spec(T).Type`, and `cfg.Watch(X).Type`.
- **`cfg.Merge`** is the enum itself; `Config.Merge` is the same type, beside `setMerge`.
- **`cfg.Config.BindOptions.naming`** (`.snake_case` or `.preserve`) says how a flag's name
  becomes a key.

- **`cli.flags`' `.env_prefix` takes `"APP"`,** as `cfg.sourcesOf` and `Config.useEnvPrefix`
  do, and adds the `_`; `"APP_"` keeps working.
- **A bool flag is negated by `--no_x` as well as `--no-x`,** under any `naming`; `--no_x`
  is the `.naming = .preserve` spelling. A flag really named `no_x` wins.

- **[docs/cookbook.md](docs/cookbook.md):** short recipes for build-tool progress, REPLs,
  layered and watched configuration, large command trees, testing, SSH-served programs,
  big tables, panes, and accessible prompts.
- **More checks:**
  - `zig build console` types into `cli.repl` (history, ctrl+r, a line wider than the
    console) and runs a `tui.Program` that gets `Cmd.stream` messages, under a Windows
    pseudo console (`shell`, `stream-keys`).
  - `zig build budget` also gates the bytes `tui` writes for a spinner tick, a table
    scroll, and a keystroke (`bench/frames.zig`).

- **`cfg.Watch`** reloads and decodes again when sources change, reporting the new value
  with what changed, or a failure once while the last good value stays: `poll` for a
  loop of one's own, `run(io, interval, sink)` for plain programs and `tui` streams.
- **`cfg.http.Remote`:** configuration from a URL as a `Config.Source`, its format from an
  option, the Content-Type, or the URL; a timeout, a size limit, and ETag and
  Last-Modified re-checks. `Config.Source` gains an optional `changed`.

- **`tui.sources` for `Cmd.stream`:** `process` (a child's stdout and stderr lines read
  concurrently, then its exit; canceling kills it), `follow` (`tail -f`, through
  truncation and rotation), and `socket` and `lines` (any `Io.net` stream or reader).
  `examples/buildlog` uses `process`.
- **`Model.dropped(gpa, msg)`** frees messages the model never receives: posted after it
  quit, still queued at `deinit`, or results of canceled work.
- **A `table` reads rows from a callback** (`source`), so a 10-million-row log needn't be
  in memory; `filterRows` and `fit = .shown` work with it. A tree's filter marks matches
  in one walk, O(nodes) per pass.

- **Clickable zones** (`tui.zone`, as bubblezone): a view marks parts of its text, and
  `mouse.inZone(id)` says which part a click hit and where, through joins, padding, and
  borders; the marks never reach the terminal. `testing.Driver.click(id, index)` clicks
  one. `filter` takes clicks in reverse mode, `split` focuses the pane clicked, and
  `termancy ui` components take clicks under `--header` and `--padding`.
- **`toast` and `palette` components:** notifications with a level that stack in a corner
  and expire on their own timeouts; a command palette over a `tui.Keymap` that
  fuzzy-finds an action, shows its keys, and returns it on enter. `keymap.labelOf` is
  public.

- **Accessible prompts:** `tui.plain` asks line by line for screen readers (numbered
  choices, y/n, typed answers, a refused answer asked again), shared with `termancy ui`'s
  `ACCESSIBLE` mode. `form.askPlainly` asks every field kind that way, and `prompts` does
  under `accessible` or `ACCESSIBLE=1`, `cli.Flow` forms included.
- **`term.Terminal.echoOff` and `echoRestore`** (from `cli.prompt`), so `tui` prompts hide
  secrets too.
- **`tui.motion.Animation`:** a value moved to a target a frame per tick, eased or on a
  spring, landing exactly; `reduce_motion` and `motion.reduced` (`TERMANCY_REDUCED_MOTION`)
  jump instead. The `viewport` component scrolls smoothly with `smooth`.

- **KDL and HCL configuration:**
  - `cfg` reads and writes KDL 2.0 (`.kdl`). Nodes become keys and children blocks
    tables; the string arguments of a node with children name nested tables, and
    repeated nodes become arrays.
  - It reads HCL's native syntax (`.hcl`, read-only): attributes, labelled blocks, lists,
    objects, heredocs. `${...}` stays as text; other expressions are syntax errors.

- **Nushell completion:** `completion nushell` prints a script that installs an external
  completer calling `__complete2`, handing other commands to the completer already set;
  `completion install` recognizes `nu` and says how to load it.

- **`cli.LineEditor` and `cli.repl` editing:**
  - Lines wider than the terminal redraw from their first row (`columns`).
  - ctrl+r searches the history, readline style.
  - `continues` and alt+enter take a line over several rows. The repl goes on after an
    open quote or a trailing backslash (`repl.opensQuote`), in piped scripts too.
  - `hint` (`historyHint`) shows a dimmed suggestion that right or end accepts. The repl
    shows history hints where stderr has color.

- **`tui` event streams:** `Cmd.stream(id, arg)` runs `Model.stream(io, gpa, id, arg,
  sink)` alongside the program for a source that keeps going (a socket, a child's output,
  a followed file); each `sink.send(msg)` arrives as an `.app` message, in order, and the
  stream is canceled when the program quits. `tui.Sink(Message)` is its type.
- **`examples/buildlog`:** a build's output in the scrollback under a live status line, no
  alternate screen, so compiler diagnostics stay after it ends (`Model.above` with
  `Cmd.stream`).
- **Large, filterable `table` and `tree` components:** `table.filterRows(gpa, query)`
  narrows the rows to those with a matching cell, keeping the highlight, and
  `fit = .shown` sizes columns from the rows on screen, so a frame of a million rows
  reads only those (`freeFilter` frees the filter). A tree's `query` shows the matching
  nodes and their ancestors, opened.
- **`split` component:** panes side by side or stacked, in titled borders, one focused
  (tab and shift+tab); with `tabs` and `help` it makes a multi-pane view with a key bar.
- **`term.vt.Screen.text(gpa)`** returns the screen and scrollback as text.

- **INI keys given more than once can be lists,** as git, systemd, and Please's
  `.plzconfig` read them: `config.useIni(.{ .repeated = .list })` (or
  `cfg.ini.parseWith(..., .{ .repeated = .list })`) keeps every value in order, and a
  list field decodes them (a field that is not a list must then be given once). With
  `useCaseInsensitiveKeys`, called before loading, the INI reader also folds section and key
  names, so `[Build]` and `[build]` add to one list instead of the later replacing the
  earlier.
- **`cli.repl` edits lines at a terminal out of the box** (`cli.LineEditor`): left and
  right, home and end, ctrl+a/e/b/f/w/u/k, backspace and delete, up and down through the
  history keeping the line being typed, and tab completing the word before the cursor from
  the command tree. Ctrl+c drops the line and ctrl+d on an empty one ends the shell. Piped
  input is still read as plain lines. `Options.history_path` reads the history from a
  file at the start and writes it back at the end, keeping `history_limit` lines.
- **`term.highlight` knows Starlark,** for Bazel, Buck, and Please build files (`BUILD`,
  `BUILD.bazel`, `BUILD.plz`, `.bzl`, `.build_defs`, `WORKSPACE`, `Tiltfile`): rule calls
  as functions, `glob`/`select`/`load` and the other built-ins, and labels
  (`"//pkg:target"`, `":target"`, `"@repo//pkg"`) apart from other strings.
- **`cli.flags(..., .{ .naming = .preserve })` keeps snake_case flag names:** `dry_run`
  is `--dry_run`, and a group joins its prefix with `_` (`--cache_dir`) unless its
  `.separator` says otherwise. `GroupPlace.separator` is now optional: unset, it follows
  the naming (`-`, or `_`).

- **`termancy ui` grows into a full set of shell-script widgets,** with shared flags,
  defaults, keys, and exit statuses:
  - Every interactive command takes `--timeout 500ms` (status 124 and `timed out` on stderr;
    `confirm` takes the highlighted answer instead), `--show-help`/`--no-show-help`,
    `--padding`, and style groups for each part (`--cursor.foreground 212`,
    `--header.bold`), defaulting to the theme's colors. Commands that read items take
    `--strip-ansi`, `--input-delimiter`, and `--output-delimiter`. Every flag of every
    command can come from a variable: `TERMANCY_CHOOSE_HEIGHT`, `TERMANCY_LOG_LEVEL`.
  - `choose`: `--ordered`, `--select-if-one` (prints a lone item with no terminal at all),
    `--label-delimiter` (labels shown, values printed), `--selected '*'`, the cursor,
    selected, and unselected prefixes, and piped standard input naming the items selected
    when the items are arguments.
  - `filter`: `--strict`/`--no-strict` (the typed text as an answer), `--fuzzy` and
    `--fuzzy-sort` (and `--no-` of each), `--reverse`, `--width`, `--height`, `--indicator`,
    the prefixes, `--selected`, `--select-if-one`, the `•` and `◉`/`○` marks, and plain
    prompts under `ACCESSIBLE=1`. Both lists take the same keys: ctrl+q submits, left/right
    (h/l) page, up/down go round past either end, ctrl+a chooses all.
  - `input`: `--width` (wider text scrolls sideways), `--cursor.mode blink|static|hide`, and
    its value from standard input when piped.
  - `write`: ctrl+e opens the text in `$EDITOR`, lines wrap between words at `--width`,
    `--show-line-numbers`, `--show-cursor-line`, `--max-lines`, a value from standard input,
    and plain lines under `ACCESSIBLE=1`.
  - `confirm`: the prompt as its argument (`Are you sure?` by default), `--show-output`,
    `--default=false` and `--no-default` beside `--default no`, an empty `--negative` for one
    button, and `q` for no.
  - `spin`: `--show-output`, `--show-stdout`, `--show-stderr`, `--show-error`, eleven
    spinners, each at its own pace (`dot`, `minidot`, `jump`, `monkey`, `meter`, `hamburger`, ...),
    and `--align`. On POSIX the command runs on a pseudo-terminal, so it keeps its
    colors and can open `/dev/tty`; Ctrl-C and `--timeout` stop its whole process group, and
    a command that cannot run gives 126 or 127.
  - `table`: `--file`, `--return-column`, `--hide-count` (the row count leads the help line),
    `--lazy-quotes`, `--fields-per-record`, `-b` for `--border`, any one character as
    `--separator`, q and ctrl+q to quit as esc does; its columns narrow to fit the terminal.
  - `pager`: the text as the argument (`pager "$text"`) as well as a file or standard
    input, in a rounded box (`--border`, `--width`, `--height`, `--foreground`), lines
    numbered and soft-wrapped (`--no-show-line-numbers`, `--no-soft-wrap` with sideways
    scrolling), colored input keeping its colors, and `/` searching for a regular
    expression (smart case) with every match highlighted and n/N going round them.
  - `file`: permissions and sizes (`--no-permissions`, `--no-size`), `--directory` to choose
    a directory, `--no-file`, `-c/--cursor`, `--header`, `--height`, and the path from
    `TERMANCY_FILE_PATH`.
  - `style`: `--trim`, `--strip-ansi`, and `--align top|middle|bottom` for every style group.
    `format`: the `pink` style sheet by default and template functions (`Bold`, `Color`,
    `Foreground`, ...) in all their spellings. `log`: `--structured`, `--format` (printf), `--formatter`, the `none` level,
    Go's `--time` layout names (`kitchen`, `ansic`, `rfc822`, ...) in the local time zone,
    a status of 1 after `fatal`, and a style group for each part.
- **`cli` flag groups:** a group's place (`cli.GroupPlace`, shareable between flags
  structs) takes `.separator` (`"."` spells `--cursor.foreground`) and `.env_prefix`;
  `FlagOptions.env_prefix` gives every flag of a set a variable, the prefix and the flag's
  name in SCREAMING_SNAKE, unless the flag names its own `.env` (`.env = ""` for none). A
  flag set with many groups no longer runs out of compile-time branches.
  `cli.Theme.accent` is what interactive prompts highlight, and `tui.Options.timeout` ends a
  program after a while, with `Outcome.timed_out` set.
- **Components** gained what those commands needed: `List.wrap`, paging, and
  `styles.cursor_text`; `MultiSelect.order`, `cursor_mark`, and `toggle_all`; `Filter`'s
  `strict`, `fuzzy`, `sort`, `reverse`, `fill`, and `toggleAll` (an empty query now keeps the
  items' order, as documented); `input`'s `width` and `scroll`; `textarea`'s `width` with
  word wrapping, `max_lines`, `end_of_buffer`, cursor-line styles, and `cursorPosition`;
  `confirm`'s ctrl+n/ctrl+p, `q`, and an empty `negative`; `pager`'s `line_numbers`,
  `soft_wrap`, regular-expression search, colored text, and `styles.text`; `filepicker`'s
  `show_permissions`, `show_size`, `allow_files`, `allow_directories`, `header`, and
  `height`; and `table`, which fits the terminal's height and width when it has no
  `height`, and cancels on q and ctrl+q.
- **`sys.timezone`: the local time zone,** its offset and abbreviation at any instant, from
  `TZ` (a POSIX rule such as `CET-1CEST,M3.5.0,M10.5.0/3`, or a zone name read from
  zoneinfo), else `/etc/localtime`, else on Windows the system's zone; TZif versions 1 to 3
  with their footer rule; UTC when nothing can be read. `sys.log.Logger.zone` writes times
  in it (`writeTimeAs` takes the offset); `sys.log` also gains `Styles` (charm's look part by
  part), Go's named time layouts (`goLayout`), and `Level.charmColor`.
- `term.Regex.searchFrom` searches on from an offset; `term.Pty.SpawnOptions` takes `stdin`
  and `stdout` files and `pipe_stderr` (`Pty.errors`); `term.live.frames.dot` is the `dot`
  spinner; `sys.process.editText` takes `.at`.
- `Config.initFor(X, gpa)`: a configuration that knows its settings type, and its defaults,
  from the start. `field.Reason`, a writer that keeps the template and arguments a check gave
  `field.fail`. `input.Report.cursor` and `ansi.queryCursorPosition` (DECXCPR), and
  `Renderer.cursorColumn`.

- A check's own message is translated from the app's `translations` by the template it
  gave `field.fail` (`"{0} is in use"`, the `{0}` form `ctx.tr` takes), with its arguments
  filled into the translation.
- **`field`:** specs and checks (`min`, `max` on numbers or any type with `order`, `minLen`,
  `maxLen`, `oneOf`, `glob`, `from`) that describe themselves for help, docs, schemas, and
  completion; typed field paths; "did you mean" (the one edit distance `cli` and `cfg` share).
- **Nested flags and choices:** a struct field is a group of prefixed flags
  (`--public-port`); a tagged union is a choice (`--storage s3`, `--storage-s3-bucket`), with
  a variant's flag and another variant's name together an error. `cfg` decodes a choice from
  a string naming the variant or a one-key table holding it, and writes it back the same way.
- **`.settings` on a command:** a field of the flags read from configuration too, filled by a
  loader, never required on the command line, with help saying where else each value can be
  set (`cfg.sourcesOf`). `ctx.configError` exits 78 (`App.exit_config`), `ctx.settingsAsker`
  with `Config.askWith` asks for a missing required key at a terminal, and `ctx.flagKeys`
  with `Config.nameFlags` makes a missing key's message name its flag
  (`set it in a file, $APP_TOKEN, or --token`).
- `cfg` warns about a key set twice in one JSON, `.env`, or INI file; a failed check across
  a table's fields names the fields that took their defaults; an invalid enum or variant
  name gets "did you mean".
- `cli` messages for a failed check (`must match`, a check's own words, the check pass's)
  in every language.

- **`cfg`:** `DecodeOptions.unknown = .warn` reports keys no field claims as warnings, at
  the file and line that set them, with "did you mean" for a close field; `.reject` and schema
  `additionalProperties: false` errors suggest the key too, and `snek cfg validate --schema`
  warns about an undeclared key close to a declared one.
- **`tui.testing.Driver`:** a model's `deinit(*M, std.mem.Allocator)` gets the driver's
  allocator.
- **DX:** `cli.command` compile errors name the command and suggest the closest name for
  unknown spec fields, `meta` names (listing the struct's fields), `.args` fields, and
  constraint flags: `cli.command("greet"): unknown spec field 'sumary'; did you mean
  'summary'?`. `snek cli add` generates its test with `cli.testing.run`, a few lines instead
  of twenty, and `snek cli init` also writes an example `hello` command with its test.
- **`platform`:** `windows_hello.register`, WebAuthn registration through Windows Hello,
  next to `assert`; `webauthn.CreationOptions`, `Registration` (with `credential()`, what a
  relying party keeps), and `attestedCredential`, which reads the credential out of a
  registration's authenticator data, with `CreationOptions.parseJson` and
  `Registration.writeJson` for their JSON forms. `distribution.manifests.writeWinget` writes
  a winget manifest, from a `Package` whose new `publisher` names the identifier's first
  part.
- **snek:** `platform webauthn get` and `create`, a WebAuthn client for scripts: the options
  a relying party sends, as JSON, in; the response's JSON out. Through Windows Hello on
  Windows; `get` through a USB security key on Linux. `platform release manifest -f winget`
  (with `--publisher`); the release publishes `snek.yaml` beside the Homebrew and Scoop
  manifests, and Authenticode-signs `snek.exe` when given a certificate.
- **`cli`:** `.confirm = true` with `ctx.confirm(fmt, args)`, a question made at run time
  under the same `--yes` and no-terminal rules; per-command `.exit_statuses`, in that
  command's man page and its section of the single page and Markdown.
- **snek:** `platform dirs`, `platform info`, and `tui list` take `-o yaml|jsonl` and report
  errors as JSON under `-o json`; `-v`/`--log-level` on `platform update` (URLs, archive,
  signature check), `cli record` (font, frames, sizes), `tui serve` (connections and exit
  statuses), and `cfg` (files found and loaded, the profile); spinners while `freeze`
  draws, `zig fetch` runs, and `tui md` fetches; `cfg validate`, `fmt`, `diff`, and
  `tui confirm` list their statuses in EXIT STATUS.
- **Fuzzing and budgets:** `zig build fuzz` covers SSH key blobs, `authorized_keys`, OpenSSH
  private keys, signatures, the SSH transport, CBOR, the escape-sequence parser and VT
  screen, the input decoder, Markdown, PNG, GIF, and JPEG, TrueType, highlighting, regexes,
  and tapes, as well as `cfg`. `zig build budget` checks the smallest `cli`, `cfg`, and `tui`
  apps against size budgets (347, 434, and 230 KB now; 416, 512, and 272 KiB allowed) and
  `--help` against 50 ms (1.5 ms now). `zig build check` also compiles the tests for aarch64
  Linux.
- **`cli` and `cfg` after dogfooding `examples/repos`:** under `App.run` standard error
  shows each line as it is written; `Config.loadAppFile` (the `--config` path, a variable's
  file, or `config.toml` in the configuration directory, a missing file not an error); flag
  meta `.key` and `.internal`; flow `Ask.label_fn`, list questions for `[]const T`, and an
  "invalid answer" line before asking again (`Messages.flow_rejected`, translated);
  `text_columns` for `ctx.render`'s tables; `cfg.glob`, `cfg.edit.applyAll`,
  `cfg.Duration.toIo`/`fromIo`; `cli.testing.Options.cwd`. Every public declaration in `cli`
  and `cfg` has a doc comment, and `docs/stability.md` lists what is stable.
- **`tui.run(gpa, io, &model, .{})`** runs a model on the terminal and returns the exit
  status (0, or `tui.interrupted_status`, 130); without a terminal it prints the first frame
  as trimmed text. `tui.runSession` runs one over an SSH or browser session at its size.
  `testing.Driver.screenTextTrimmed`, `testing.writeTrimmed`.
- **`platform.web`:** `Server.handlerFor(Context, fn (*Context, *Session) !void)` makes a
  handler without casts, `Server.link` formats the link to print, `Config.title` names the
  browser tab.
- **`term.live.Live.update(io, context, change)`** runs a change under the lock and redraws,
  for progress reported from several tasks.
- Registry `table`: `Table.handleKey(key) bool` moves the highlight and never quits, for
  embedding it.
- **Charm's libraries and tools, in Zig** (the README maps each one):
  - **`term`:** color profile detection for more terminals and a downsampling writer;
    UAX #29 grapheme clusters from Unicode 17 tables; styled wrapping and cutting that
    carry styles and links across lines; Oklab color math and gradients; `Style` borders
    with titles, per-side colors, and gradients, `max_width`, `max_height`, `transform`,
    hyperlinks; `Canvas` layers, `Table`, `List`, `Tree`; a VT500 `Parser`, `Pen`, and a
    terminal emulator (`vt.Screen`) with scrollback, modes, queries, and OSC; `explain`;
    `Pty` (Linux, macOS, BSDs, ConPTY); `Buffer` and `Renderer`; `highlight` (30
    languages) and `markdown` (CommonMark, GFM, style sheets); `TrueType`, `fonts`,
    `raster`, and `image` (PNG, animated GIF, resizing, quantizing); `graphics` (kitty,
    iTerm2, sixel, half-block images); `golden` files; `Regex`.
  - **`cli`:** `cli.Theme` (fang): styled help, errors, warnings, and hints; help measured
    in display columns, with wrapped summaries and a capped flag column.
  - **`tui`:** a cell-diff renderer, `max_fps`, cursor, title, filter, and clipboard
    hooks, `Cmd.every`, `bell`, `altScreen`, `mouse`; `tui.motion` springs (harmonica);
    `Program.runSession` for programs served over SSH; golden files and `advanceUntil`
    in `testing.Driver`; the `paginator`, `stopwatch`, `timer`, and `help` components;
    suggestions in `input`, line numbers in `textarea`, gradients and animation in
    `progress`, horizontal scrolling in `viewport`, and a huh-style `form` with themes.
  - **`platform`:** `ssh` (keys, fingerprints, `authorized_keys`, Ed25519, ECDSA, and RSA
    signatures, OpenSSH key files with passphrases, `ssh-keygen -Y` signatures, and a
    server with ML-KEM hybrid key exchange, ChaCha20-Poly1305 and AES-GCM, and strict key
    exchange, tested against OpenSSH 10); `mnemonic` (BIP 39); `log` in logfmt, styled,
    with fields, prefixes, and callers; `process.editAt` (an editor at a line).
  - **`snek`:** `cli record` (vhs tapes to GIF, PNG, frames, text, SVG, MP4, WebM; `new`,
    `validate`, `themes`, and `capture`, which writes a tape from what you type),
    `cli freeze`, `cli explain`, `tui md` (glow), `tui image`, `tui serve` (wish),
    `tui join` and `tui log`, `tui format --type markdown|code|emoji|template`, and
    `platform ssh keygen|fingerprint|melt|restore|sign|verify`.

- Six more examples: `deploy` (flows), `httpc` (the flag grammar), `kv` (an interactive
  shell, plugins, docs), `settings` (`cfg` tooling), `monitor` (a `tui` dashboard), and
  `doctor` (`platform`); the README lists all ten and what each shows.

- **`cli`:** typed positionals; flag aliases, `.min`/`.max`/`.one_of`, and `validate`;
  suggestions for mistyped values; response files, prefix matching, non-interspersed and
  pass-through arguments; run-time completers and shell directives; help that wraps to the
  terminal, in color, with topics and replaceable sections; file completion after
  `--flag=`; HTML docs and one man page per
  command; `cli.testing`; cancellation on Ctrl-C with `cleanup` hooks; prompts for missing
  flags, secret ones hidden; plugins (`app-<name>` on `PATH`); `cli.version`;
  `cli.Messages` for translation; `cli.repl`.
- **`cfg`:** in-place edits (every format) and `edit.reformat` that keeps comments (TOML, YAML, ZON,
  dotenv); `DateTime`; JSON with comments; streaming JSON, and YAML read a top-level entry at a
  time; INI; multi-line YAML scalars, indentation indicators, and opt-in anchors and aliases; `meta`
  constraints, `validate`, and every error at once; JSON Schema validation and inference; renames
  and migrations; `${key}` references; append merging; includes; `loadDir`; the `Source` interface;
  `reload`, which follows includes as they are now; secret references and providers; encrypted files
  (`cfg.encrypted`); case-insensitive keys; `cfg.diff`; incremental `set`, with references too.
- **`snek`:** `cfg diff`, `cfg env`, `cfg edit`, `cfg schema infer|check`, `cfg merge`,
  `cfg init`, `cfg encrypt|decrypt`, `-o systemd` and `-o ini`; completion of keys,
  profiles, and files; `cli repl`; `cli docs --format html` and `--dir`; `tui init
  --dependency`, `tui add --prune`, the `shell` component, and mouse support in the
  components; `platform release keygen|sign|verify|manifest`; `cli init` projects with a
  `Settings` struct and `zig build schema`, for `cfg init --schema`.
- **`tui`:**
  - the kitty keyboard protocol, on request;
  - frames rewrite only the lines that changed;
  - `Cmd.handoff` lends the terminal to the model (for an editor or a pager) and takes it
    back;
  - Ctrl-Z suspends (`Cmd.suspend_process`), and `fg` resumes and redraws;
  - `Options.queries` asks the terminal for its foreground and background colors, mode
    support (DECRQM), and kitty keyboard flags, answered as `.report` messages, and
    `ansi.Color.Rgb.isDark` tells a dark background from a light one;
  - `tui.Keymap`, key bindings that match keys and write the help line;
  - `Cmd.work`, background work whose result arrives as a message, and `Model.above`,
    lines printed above an inline program;
  - `layout.split` (lengths, percentages, fills, minimums, maximums), `tui.focus`
    (`Ring`, `Grid`), `ansi.notify`, and `ansi.setProgress`;
  - `testing.Screen` keeps colors and attributes, and `writeSvg` draws it;
  - curly, dotted, dashed, and double underlines, and underline colors, in `Style`;
  - the `viewport`, `tree`, `filepicker`, `multiprogress`, `chart`, `markdown`, and
    `prompts` components (`snek tui demo flow` shows the last asking a flow's questions);
  - `Terminal` keeps input typed ahead: keys a program read but did not use reach the next
    program on the same terminal, and switching modes no longer discards unread input.
- **`cfg` (since):** `Config.loadVariants` (`app.local.toml`, `.env.local` over the base),
  `Config.view` (a section with relative keys), `addResolver` (`${name:arg}`),
  `findFile(.{ .upward = true })`; decode problems point at the file and line that set the key
  (`Config.locateDiagnostic`, `Diagnostic.writeSnippet`, and `cfg.locate` for any format);
  `meta.deprecated`; `Config.changed`, to poll files for changes.
- **`cli` (since):**
  - `App.pager` shows help taller than the terminal through `$PAGER`;
  - translation (`cli.i18n`): locale detection, gettext-style tables for help and the
    app's strings, CLDR plural rules, `ctx.tr`, `ctx.plural`, and the library's sentences in
    German, Spanish, French, and Portuguese;
  - `.confirm` (with `--yes`), `.dry_run` (`--dry-run`, `ctx.dry_run`), `.output`
    (`-o text|json`, `ctx.render`, and JSON errors), `.logging` (`-v`, `--log-level`,
    `ctx.log`), and `.feature` gates on commands and flags;
  - flag `.requires`, `.min_len`, and `.max_len`;
  - `help --search <words>`, an ENVIRONMENT section in man pages, and
    `completion install [shell]`;
  - `App.aliases` (user aliases), `App.defaults` (flag values from a configuration file),
    and `App.middleware`;
  - `examples/tasks`, which uses them with `cfg`;
  - `cli.Flow`: commands as graphs of questions and actions, branching on the answers,
    with flags answering questions, forms (`.form`, several questions on one screen
    through `Asker.form`), dry runs, undo, JSON progress, and Mermaid output;
    `cli.flow.Script` for tests; `runFrom`; `snek cli add --flow` writes one.
- **`snek` (since):** `cfg validate` and `cfg schema check` show each problem's line with a
  caret, and `cfg validate` warns about plain-text secrets and deprecated keys; `snek tui
  file` chooses a file; `snek tui pager` opens the file in the editor with `v`; help goes
  through the pager; `cfg get --as`, `cfg profile list|use`, `cfg fmt --sort`, and
  `-c https://...` (cached, served offline); `tui demo` (with `--svg`); `ACCESSIBLE=1`
  plain prompts for `tui choose`, `confirm`, and `input`.
- **`platform` (since):** `remote.get`, a URL's body revalidated with its ETag and read
  from a cache when offline.
- **`platform`:**
  - `update` unpacks `.tar.gz` and `.zip` assets and finds pre-releases when asked;
  - `webauthn` verifies ES256 and EdDSA signatures from COSE keys, and sign counts;
  - `ctap` talks CTAP2 to security keys over CTAPHID (Linux hidraw), with ClientPIN
    (`getPinToken`, `getPinRetries`; PIN/UV auth protocols one and two), and `cbor`
    encodes and decodes the CBOR it needs;
  - `proctitle.scrub` works on Windows, through the process environment block.
- **Engineering:**
  - CI on Linux, macOS, and Windows;
  - `zig build coverage` (kcov);
  - `zig build fuzz` (coverage-guided, over the parsers, edits, reformatting, and
    decoding, with an in-tree corpus and regressions);
  - `zig build console`: `cli`'s Windows console code under a pseudo console;
  - `zig build examples`;
  - `zig build docs`;
  - a release workflow that builds, signs, and publishes archives and manifests;
  - [docs/upgrading-zig.md](docs/upgrading-zig.md).
- **`term.live`:** spinners, progress bars (eighth-cell fill, gradients, counts, bytes/s,
  ETA), live text, and step checklists, without `tui.Program`. At a terminal they redraw in
  place; in pipes, CI, or without color they print a line per change. `ctx.live(items)`
  draws them on standard error. The registry's `spinner`, `progress`, and `stopwatch` and
  `snek tui spin` share them.
- **`cli`:** `cli.docs.command`, a ready-made `docs` command; `App.color_flag` adds
  `--color auto|always|never` (snek has it); `-o jsonl`; docs end with an EXIT STATUS
  section, with the app's own codes from `App.exit_statuses`.
- **Components:** `input` and `textarea` undo (Ctrl+Z)
  and redo (Ctrl+Y, Ctrl+Shift+Z), grouped by word, with `undo_limit`.
- **`term.image`:** JPEG (baseline, extended, and progressive; grayscale, YCbCr, CMYK; any
  subsampling; restart markers; EXIF orientation); `image.decode` picks the format.
  `term.graphics.detectByQuery` asks the terminal about kitty graphics and sixels;
  `snek tui image -p auto` asks when the environment does not say.
- **SSH:** `platform.ssh.Client` (host keys checked against `known_hosts`, Ed25519 keys or
  passwords, commands and terminals, `forwardLocal` for `ssh -L`); `platform.ssh.known_hosts`;
  the server takes `ssh -L` and `ssh -R` when `Config.direct_tcpip` and `tcpip_forward`
  allow them; `snek platform ssh run [user@]host -- command`. The client logs in with the
  Ed25519 keys of the ssh-agent at `$SSH_AUTH_SOCK` (`platform.ssh.Agent`), after `-i` and
  before `~/.ssh/id_ed25519` as OpenSSH orders them; Windows' named-pipe agent is not supported.
- **The browser:** `platform.web.Server` serves a terminal over a WebSocket with the SSH
  session's surface, so `tui.Program.runSession` and `snek tui serve --web` (as ttyd) work
  in a browser: an xterm.js page pinned with integrity hashes, a token link, an origin
  check, loopback by default. `examples/lobby` takes `--web`. The token link is swapped for an
  HttpOnly, SameSite=Strict cookie (Secure behind `X-Forwarded-Proto: https`) and a redirect
  to the clean URL; at most `max_sessions` (32) at once, further upgrades get 503; the page
  sends a heartbeat and sessions silent for `idle_timeout` (120 s) are closed, since std's
  WebSocket hides pongs.
- **Docs site:** `zig build site` writes `zig-out/site`: a guide, a page per library from
  its module docs, a component gallery with each component's source, the command and API
  reference, on one light and dark style sheet that works offline. `zig build site-gifs`
  adds a GIF of each component recorded from `docs/tapes`; `.github/workflows/site.yml`
  publishes it to GitHub Pages and replaces `docs.yml`. `cli.docs.Options.stylesheet` and
  `snek cli docs --format html --stylesheet <url>` link a style sheet instead of inline
  styles.
- **Guide:** `docs/guide.md`, "Your first app in 10 minutes", every snippet checked against
  `examples/first-app`.
- **`examples/repos`:** a git repository dashboard built end to end: a config file under
  `REPOS_*` overrides, a first-run `cli.Flow` that keeps the file's comments, `list -o
  text|json|jsonl`, concurrent `git fetch` under `ctx.live`, and a filterable TUI from
  components copied with `snek tui add`, also served with `--web`.
- `snek tui add` works in any directory holding a `tui.zon`; it no longer requires
  `build.zig` there.
- **From the earlier implementation (`backup/`):**
  - **`cli`:**
    - `.secret` flags are never shown: their defaults in help and docs, and their values in
      parse errors, print `<redacted>`.
    - `Context.secretValues()` returns this run's secret values, for a log scrubber.
    - Typed positionals take `.help`, shown in an "Arguments" section of help and docs.
    - `App.defaults = .from(&config, .{ .prefix = "tool" })` reads flag defaults from any
      source with `flagText(key)`, such as `cfg.Config`; a flag's `.config` sets its key.
    - Runs under CI are never interactive, even at a terminal (`term.capability.ci`,
      `cli.terminal.interactive`).
    - A required positional with `.prompt` is asked for when missing.
    - `Command.repl`: a command without a handler, run bare at a terminal, starts a shell
      on its subcommands (`App.executeLineIn`, `repl.Options.path`).
    - `-o yaml` for commands with `.output`; `-V` for `--version`;
      `cli.text.aliasesFromIni` reads a git-style `[alias]` section into `App.aliases`.
  - **`cfg`:**
    - `snek cfg redact <file|->` prints a file with secret-looking values replaced,
      keeping its layout, for bug reports.
    - `snek cfg validate --schema` without files checks the effective configuration
      (files, profile, environment, `--set`) and says where each bad value came from.
    - `cfg.edit.sort` (and `snek cfg fmt --sort`) keeps TOML comments with their keys;
      edits keep CRLF line endings and single-quoted strings.
    - `meta.<field>.env = "NAME"` is honored (`Config.bindEnvs`); `Config.flagText`.
    - Decrypted plaintext is wiped after parsing.
  - **`term.diff`:** Myers line diff with a unified writer, optionally colored; golden
    mismatches print unified diffs; `snek tui diff` colors its output.
  - **`platform`:**
    - `Logger.secrets` replaces known secret values wherever they appear, without
      allocating; the `doctor` example feeds it `ctx.secretValues()`.
    - `capture` takes a `timeout`; `editText` edits a string in `$EDITOR`.
    - `signal.installWith` catches SIGHUP (`.hangup`, for reloads) and SIGQUIT.
    - `dirs.binDir` (`~/.local/bin` and the like) and `dirs.tempDir`.
    - `daemon.SystemdUnit` writes a complete unit, with systemd's escaping.
    - A lock file left empty or unreadable for over `Lock.stale_grace` is stale.
  - `snek tui add` with no names, at a terminal, offers a multi-select of components.

### Deprecated

Each keeps working until the next major version (see [docs/stability.md](docs/stability.md)).

- `cli.App.exit_status`: use `error_status` (the old field is read when the new one is null).
- `cli.App.plugins`: use `plugin_prefix` (the same).
- `cli.App.Environment.width`: use `columns` (the old field wins when set).
- `cli.Messages.allocRender`: use `Messages.text`.
- `cli.Command.check` and `Command.Positional.check`: use `validate` and `accepts` (the old
  fields are read when the new ones are null).
- `cli.docs.manPage`: use `docs.writeManPage`.
- `term.vt.Screen.textAlloc`: use `Screen.text`.
- `cfg.Config.loadSource`: use `loadText`.
- `cfg.Config.automaticEnv`: use `useEnvPrefix`.
- `cfg.Config.ignoreKeyCase`: use `useCaseInsensitiveKeys`.
- `cfg.Config.GetError`: use `cfg.DecodeError`, which it is.
- `cfg.DecodeOptions.strict` and `warn_unknown`: use `.unknown = .reject` and
  `.unknown = .warn` (both still read).
- `cfg.ini.ParseOptions.ignore_case`: use `ignore_key_case` (still read).
- `cfg.Config.BindOptions.snake_case`: use `.naming = .preserve` for `false` (still read).
- `cfg.edit.Change`: use `cfg.edit.Edit` (`cfg.Change` is what `cfg.diff` reports).
- `cli.flags(...).Value` and `cli.args(...).Value`, `field.Spec(T).Target`, and
  `cfg.Watch(X).T`: use `Type`.
- `field.isSet`: use `field.isSpecSet` (`Config.isSet` and `Context.isSet` ask whether a
  value is set).
- `field.matches`: use `field.glob`, as `cfg.glob` and `Check.glob` are named.

### Security

- **`sys.sandbox.Policy.check` refuses a dangling symbolic link** (`error.Unresolvable`),
  which could otherwise create a file outside the root.
- **`termancy serve` no longer passes its own `SSH_AUTH_SOCK`** to the served command.
From a review before the repository went public:

- **ssh:** a packet longer than 64 KiB, sent before login, crashed the server (and a
  malicious server crashed the client); packets are read in full whatever their size.
- **ssh:** `Server.Config.max_connections` and `login_timeout` are enforced; connections were
  unlimited and could wait forever without logging in.
- **ssh:** a session's `env`, `signal`, and `pty-req` requests and forwarded host names no
  longer grow memory without bound: kept per channel, at most 64 variables, one terminal,
  known signal names only.
- **ssh:** strict key exchange requires the peer's KEXINIT first; a connection hangs up
  before a key's nonce (the sequence number) would repeat; received packets are wiped on
  disconnect.
- **`tui serve`:** `authorized_keys` entries with options (`from=`, `command=`, `restrict`)
  are left out with a warning, since the server cannot enforce them; client-chosen user
  names are escaped in the log.
- **`platform update`:** the new executable must report the release's version, so an older
  signed archive re-published under a newer tag is rolled back; `update.HttpTransport`
  fetches over https only and refuses a redirect to plain http.
- **`platform.web`:** with `--anyone` on the loopback, DNS-rebound hostnames get 421;
  connections that do not send their request within 10 s (`Config.head_timeout`) are hung
  up on; the page sends a Content-Security-Policy; `tui serve --web --anyone` off the
  loopback warns that any page a visitor opens can run the command.

### Fixed

- Canceling a watcher that polls (a symbolic link's target, a network drive), or `cfg.watch`,
  just as it looked at a file could be lost, and the wait for it to end never returned.
- **SSH: nothing is sent on a channel after its close,** which could end or hang the next one.
- **`cfg.http.Remote` sends its `headers`,** `Authorization` included, which it never did, and
  drops them when a redirect leaves the server.
- **A redirect from http to https** no longer panics in `sys.download` and `cfg.http`.
- **A selection copies a line that was wrapped to fit as the one line it is,** not as several.
- **`cli.mcp` ended by SIGTERM, SIGHUP, or Ctrl-C** no longer leaves the commands of running
  calls behind; on Windows they end with the server.
- **A damaged ZON file no longer crashes the program:** a character literal cut inside a
  UTF-8 sequence is a syntax error in `cfg`, and gives the defaults in `tui.state`; Zig's
  parser read past its end (docs/zig-issues.md, issue 7).
- **Components no longer draw lines wider than the terminal,** and text inputs keep the
  cursor in view on narrow and low ones; `zig build monkey` checks this from 6 columns up.
  A form passes the terminal's size to its fields.
- **Ctrl+v pastes in every text field:** `filter`, `shell`, `palette`, `pager`, `logview`,
  `diffview`, a `textarea`'s search, `table` cells, a `form` select's filter, and the
  `colorpicker`'s hex digits.
- **`tui.testing.monkey`'s `fit` check** no longer measures a frame the program has yet to
  redraw.
- **`cfg.csv` no longer loses a row** whose only field is empty: it is written `""`, not a
  blank line, which readers skip.
- **Canceling `sys.process.stream`, `tui.sources.process`, or a `cli` plugin** while it
  waits for the child to exit no longer leaves the child running; nor does
  `termancy ui spin --timeout` without a terminal.
- **`colorpicker` no longer panics** on down from its last RGB row (found by
  `testing.monkey`).
- **CI's fuzz job fails when the fuzzer saves a crash** (Zig 0.17's `--fuzz=N` exits 0 on
  one) and uploads the input as `fuzz-crash`; docs/development.md says how to make it a
  regression test.

- **WebAuthn refuses relying-party IDs that are public suffixes,** checked against the
  whole Public Suffix List (ICANN and private sections), so `co.uk` and `github.io` are
  refused; `publicSuffixLen` is public, and `tools/public_suffix.zig` regenerates the
  embedded list (MPL-2.0, about 77 KiB in `termancy`).

- **On Windows, a post wakes the program's wait on the console** (`term.Terminal.Wake`),
  so streams no longer make the loop poll.

- **JSON with comments rejects a comma with nothing before it** (`[,]`); the docs say how
  to read `tsconfig.json` and VS Code settings.

- **SSH sessions re-key instead of dropping:** `sys.ssh` servers and clients re-key after
  1 GiB either way or an hour under one key (`Config.rekey`), where they used to hang up
  before the sequence number wrapped. Packets written during an exchange are held and
  sent under the new keys. Checked against OpenSSH with `RekeyLimit=1K`.

- **`cli.testing.run` fails when a handler writes to file descriptor 1** instead of
  through `ctx.out`, with `error.WroteToStdout` and what it wrote. Under `zig build test`
  such a write corrupted the build runner's pipe and the build hung silently. Windows and
  WASI are not guarded.

- **`app | head` no longer crashes on Windows when the pipe came from Git Bash or MSYS2,**
  or an IDE console: a standard stream inherited for asynchronous I/O answered a write
  into a full pipe with "pending", which std took for unreachable. `App.run` marks such a
  stream nonblocking (`cli.terminal.standardStream`), so the write waits.
- **A watch loop could miss a configuration change for good**, found under TARDIS:
  `Config.changed` compared size, modification time and inode, and two writes of one size
  in one clock tick (as two quick `termancy cfg set` make, by rename), the second onto
  the inode number the first freed, left all three as they were. A file read within
  `racy_window_ns` (two seconds) of its last write is now compared by its bytes too,
  until a look after the window finds them the same, as git does for a racily clean
  entry.
- **A command tree of more than a few inline subcommands no longer needs
  `@setEvalBranchQuota` from its author:** commands nested in one `cli.command` share one
  compile-time evaluation, and the default quota of 1000 ran out after about eight
  without flags. `cli.command` now raises it to 1,000,000 for the whole tree. The only
  cost is that a compile-time loop that never ends, elsewhere in the same evaluation, is
  reported later.
- **A required question nobody can answer names its flag as declared,** renamed or
  snake_case, not as the field's name in kebab case.

- **A lock file cut short by a power loss could name another process for good**, found
  under TARDIS: a power loss between the two parts of a short write of the PID left a
  prefix of it (`93` of `932`), which `sys.files.Lock` read as PID 93. While a process of
  that number ran (on Linux a torn `1` names init), the lock could not be taken. A PID
  now counts only with the newline its writer ends it with; a line without it holds no
  PID, and is broken once `stale_grace` has passed, as an empty file is.
- **The SSH server set aside a whole packet's claimed length before reading it**, found
  under TARDIS with a hostile peer: a peer that had not logged in could send a 4-byte
  header claiming 256 KiB and stall, and the server held 256 KiB for it; four such
  connections that had sent 80 bytes held 1.5 MB, and `max_connections` (256) of them
  about 100 MB. A packet is now read in 16 KiB pieces, its buffer growing as its bytes
  arrive; a stalled connection holds about 25 KB.
- **Timeouts that gave up early on a spurious wakeup**, found by testing `sys.web.Server`
  against a hostile peer under TARDIS. `Io.Event.waitTimeout` returns `error.Timeout`
  on a spurious wakeup as well as at its deadline, and three places took every such
  return for the deadline: the web server dropped a browser's connection before reading
  its request, the SSH server could give up on a login, and `termancy ui spin --timeout`
  could report a timeout and stop its command early. The new `sys.event.waitSet` waits
  again until the event is set or the deadline has really passed; all three use it.
- **Crash safety of `sys.files` and `sys.update`**, found by testing them under simulated
  power loss with TARDIS, a deterministic simulator for `std.Io`:
  - `writeAtomic` (so `Store` and every file termancy writes) syncs the directory after
    the rename, so a write that returned survives a crash; it could come back as the old
    contents. The new `sys.files.syncDir` does that for any directory, and is a no-op
    where Windows cannot flush one.
  - `update.install` syncs the rollback copy (`copyFile` never did), and the directory
    after the swap and after a rollback: a power loss could leave an empty executable on
    XFS after a rolled-back update, or bring a rejected build back on ext4.
  - `update.removeLeftovers` puts `<exe>.old` back when the executable is missing, as a
    crash between `move_aside`'s two renames leaves it, instead of deleting the only copy.
- termancy works as a dependency again: its `build.zig` no longer panics when `docs/tapes`
  is missing (a fetched package ships no `docs`), and `Context.flags`, the flags checks, and
  `.settings` flags raise their compile-time quota with the number of flags, so a command
  with about 30 flags or more compiles.
- `passkey get` and `create` check the RP ID against `--origin` before anything else, on
  every system: `create` away from Windows said it needs Windows Hello instead.
- `ctap.getPinToken` wipes the PIN's hash, the secret shared with the key, its ephemeral
  key, and the key agreement's intermediates (the shared point, its `x`, the HKDF key) on
  every way out, errors included; they stayed on the stack.
- `ctap.Channel.open` waits past another program's INIT reply on the broadcast channel
  (its nonce is not ours) instead of failing with `InvalidResponse`.
- A security key that keeps sending keepalives, or a busy other channel, can no longer hold
  `ctap.Channel` (and `passkey get`) forever: each request ends with `error.Timeout` after
  the new `Channel.deadline_ms` (five minutes). `ctap.assert` takes it from the request's
  `timeout` as browsers do, as a hint: 0 or absent is WebAuthn's recommended default, and
  other values are held within its recommended range (`RequestOptions.ceremonyTimeoutMs`).
- `webauthn.verifyAssertion` (and so `verify` and `Registration.credential`) refuses
  authenticator data flagged backed up (BS) but not backup eligible (BE), as WebAuthn
  requires.
- `oauth.DevicePoll.next` no longer overflows when a server that sent an `interval` near
  2^32 then answers `slow_down`; the interval stops at its largest.
- `webauthn.Registration.credential` makes the registration checks `verifyAssertion` makes
  for a sign-in (client data of type `webauthn.create`, challenge, origin, RP ID hash, user
  presence, and verification when required): it read the key of a credential made for any
  RP, without the user's touch.
- `passkey get` and `create`, `ctap.assert`, and `windows_hello.assert` and `register` refuse
  an RP ID that is not the host of `--origin` or a domain it is under (WebAuthn's client
  check): options from `https://evil.example` naming `rpId` `bank.example` were signed for
  `bank.example`. The new `webauthn.rpIdFor` makes the check: hosts compare without case,
  an IP address (IPv6 in brackets, `https://[::1]:8443`) is only its own RP ID, and a
  single label such as `com` is no parent domain to claim.
- `webauthn.PublicKey.fromCose` refuses a COSE key that repeats a label (the last `x` won,
  where another parser may take the first) or has no `alg`, which WebAuthn requires.
- `ctap.Channel.transact` refuses a reply longer than CTAPHID's 7609 bytes whatever the size
  of `out`: with a larger buffer, a key announcing 65535 bytes overflowed the sequence
  number at its 256th continuation packet.
- `ctap.getAssertion` reads a credential or user map whose keys are not all text whole: a
  key that was not text was skipped without its value, so a key (`h'bb'` in
  `{1: "id", h'bb': 0}`) could be taken for the ID and the rest of the response misread.
- `webauthn.attestedCredential` no longer panics on a credential ID length of 65518 or more
  (the key's offset overflowed 16 bits); it refuses IDs over WebAuthn's 1023 bytes, and
  bytes after the key that the ED flag does not announce as an extensions map.
- `cbor.Reader.boolean` takes only `false` and `true` (`0xf4`, `0xf5`): a float whose bits
  matched them (`f9 00 15`), or a simple value in two bytes (`f8 14`), read as a boolean.
- `yaml.parseReader` (YAML through `Config.loadReader`) reads exactly what `yaml.parse`
  reads: it took each piece for a document, so it accepted keys after `...` and after a
  root that was a flow mapping or indented, and dropped a byte order mark starting a line.
- `termancy image` (`image.decode`) reads a GIF's first frame only; it read every frame to
  keep the first, so a long animation was slow and a bad later frame refused the file.
- A GIF cut short, or followed by junk, keeps the frames before the damage, as browsers
  show them; the whole file was refused. One with no whole frame still is.
- A GIF with an LZW minimum code size of 1 (below the spec's 2) is read as giflib and
  Chrome read it; its codes never grew wider, so most of it came out wrong.
- A baseline or extended JPEG scan with successive approximation (Ah or Al not 0) is
  refused, as the standard requires; it was decoded with its coefficients shifted.
- A JPEG quantization table whose precision is neither 8 nor 16 bits is refused; it was read
  as 16 bits.
- Interlaced GIFs are read with their rows in place; they came out scrambled.
- `image.readGif` clears or puts back a frame as its disposal method says, and a graphic
  control extension's transparent color applies to the frame after it only, not every one.
- A JPEG of more than 100 scans is refused, and blocks past the end of a scan's data are left
  blank (as libjpeg leaves them) instead of decoded from zeros: 8 KB of empty scans took 19 s.
- A JPEG of more than `image.max_pixels` (8192 by 8192) is refused, as a PNG or GIF is: a
  file of a few megabytes claiming 32768 by 32768 allocated gigabytes.
- A GIF's frames larger than its screen count toward `image.max_pixels`: a few kilobytes of
  8192 by 8192 frames on a 1 by 1 screen took most of a minute to read.
- `cfg fmt` on YAML took a `#` inside a key (`c#ounts:`) for the start of a comment and
  declined the file, even one it had just written from `c#ounts: [3, -4]`.
- **`cfg` encrypted files:** the Argon2 costs an envelope names are bounded (1 GiB, four
  passes over it, 16 lanes) and checked before they are paid; a file from elsewhere
  saying `m=4294967295` ran the machine out of memory, `t=4294967295` for hours.
  `encrypted.encrypt` refuses the same costs, so what it writes can be read.
- Argon2's working memory, from which an encrypted file's key could be derived again, is
  unmapped once the key is made instead of staying (64 MiB, unwiped) in the file's arena
  for as long as the `Config` lives.
- With a profile active, what is secret under `profiles.<name>` (an encrypted file's
  values, `${secret:...}`, `--secret profiles.prod.db`) is secret where the profile puts
  it too; `cfg show --profile prod` and `cfg explain` printed it. Those keys then stay
  secret whatever sets them.
- `encrypted.encrypt` and `cfg encrypt --passphrase ''` refuse an empty passphrase
  (`error.EmptyPassphrase`), which made a file anyone could open.
- Cancelling during an encrypted file's key derivation is `error.Canceled`, not
  `WeakParameters` (or `CorruptEncryption` from `Config.loadFile`).
- `cfg`: `Config.markSecret` after a `get` also redacts the references that had already
  expanded the secret (`url = "pg://u:${password}@h"`); `write` and `snapshot` showed them
  in plain text.
- `cfg`: converting to TOML (`termancy cfg convert`, `toml.write`) no longer turns a string
  that reads like a date (`{"d": "2024-01-01"}`) into a TOML date for every other reader; it
  stays a quoted string, and so does a new key set with `cfg set --string`.
- A failed check on one value of a list (`<file> (value 2): ...`) is worded from the new
  `Messages.nth_value`, translated in the bundled tables, instead of an English
  `(2nd value)`. `field.ordinal`, now unused, is gone.
- With `App.prefix_matching`, completion descends through a prefix of a subcommand's alias
  as the parser does (`app ru <Tab>` for `serve`, alias `run`); it took names only.
- fish completion runs the program once per Tab, not three times (each `complete`
  condition ran it again), so slow completers answer three times sooner.
- bash completion no longer expands candidates as file patterns: `photo[1].jpg` stayed
  `photo[1].jpg` only when no `photo1.jpg` existed, and under `shopt -s nullglob` a
  candidate holding `*`, `?`, or `[` (even in its description) disappeared.
- `field.checkOne` returns the failed check's `About` when its reason does not fit the
  writer, as `field.validate` does, instead of `error.WriteFailed`.
- `field`: `.min` and `.max` on a float reject NaN; `--ratio nan` (or `nan` in a TOML file)
  passed both.
- `cli`: a switch set to false (`--no-yaml`, or `yaml = false` in a configuration or its
  variable) no longer counts as given for `.exclusive`, `.together`, and `.requires`, so
  `serve --json` works with `yaml = false` in the configuration.
- `term.vt`: a cursor position query (`CSI 6n`) in origin mode with the cursor restored
  above the scroll region no longer crashes `freeze -x`, `explain`, and `record`.
- `term.markdown` and `termancy md`: control characters in a document are dropped, so a
  fetched README can no longer send its own escapes (OSC 52 clipboard writes, titles) to
  the terminal.
- `term.Buffer`: a grapheme cluster longer than a cell holds (a 25-byte family emoji) is
  cut between codepoints, not inside one, so the rest of the row is no longer drawn a
  column off.
- `term.input`: a bracketed paste arriving in many reads is searched for its end marker
  once, not again on every read (an 8 MB paste took seconds to decode). A paste past
  1 MiB arrives as several `paste` events in order, so memory stays bounded even when its
  end marker never comes.
- Windows: `Terminal.enterRaw` puts the console modes back when a later step fails,
  instead of leaving the console without echo.
- `term.Pty.deinit` sends `SIGKILL` to the program's process group when it ignores
  `SIGHUP` for a second, instead of waiting for it forever.
- `sys.update.removeLeftovers` also deletes `<exe>.zip`, the archive `termancy update`
  stages next to the executable while unpacking a `.zip` release, which stayed behind when
  the update was cut short.
- `sys.log`: strings inside a struct, list, or optional field value are written as text,
  with known secret values replaced by `[REDACTED]`, in every format. They were written as
  lists of byte values, which the secret scrubbing could not see, so a secret inside one
  (an argument list, a request struct) reached the log readable.
- `sys.dirs` on macOS: a relative `$TMPDIR` no longer makes the runtime directory relative
  to the working directory; `/tmp` is used instead, as `tempDir` already did.
- `sys.files.Store` refuses blob names Windows reads as something else: device names
  (`CON`, `NUL`, `nul.txt`, `COM1`, ...) and names ending in a dot or a space. Writing
  `nul` reported success and kept nothing; `con` wrote the blob to the console.
  `sys.sandbox` refuses device names in Windows paths too (`error.UnsupportedPath`). Both use
  the new `sys.dirs.isWindowsReserved`.
- `sys.update.install` (and so `termancy update`) syncs the new executable to disk before
  renaming it into place, so a crash or power loss right after an update cannot leave an
  empty executable with the rollback copy already removed.
- `sys.signal` on Windows: closing the console, logging off, or shutting down now waits
  for the program to clean up and call `uninstall` (up to Windows' own timeout, 5 seconds
  by default for a closed console). Windows ends the process as soon as the handler
  returns, so the program never saw the termination before and its cleanup did not run.
- `sys.signal`: a second `SIGHUP` before `reset` (a reload asked for twice) no longer ends
  the process; only interrupt, termination, and quit fall back to the default action on a
  second signal.
- `sys.ssh.Server.serve` and `sys.web.Server.serve` (and so `termancy serve`) keep serving
  when an accept fails for one connection (the peer hung up first) or for want of file
  descriptors (they wait 100 ms and accept again), instead of returning and ending every
  open session. A peer opening many idle connections could stop the server.
- termancy puts the terminal back (raw mode off, main screen, cursor shown) before printing
  a panic, instead of leaving it as a full-screen command had it.
- A tui program whose first frame fails, or that switched to the alternate screen or turned
  the mouse on with a command and then fails, turns those modes off again on the way out.
- A tui program ends on `SIGTERM` or `SIGHUP` as on Ctrl-C, restoring the terminal, instead
  of being killed with it in raw mode.
- Turning the mouse off also ends every-movement reporting (`?1003`), which
  `Cmd.mouse(.motion)` turns on.
- A tui program resized again before the terminal said where its cursor went no longer
  learns the wrong thing about whether it rewraps lines, and an answer that comes after the
  wait no longer reaches the model as a `.report`.
- The terminal's cursor (`Model.cursor`) sits on the right row below a line that starts
  with a tab and wraps.
- `focus.Grid.move` no longer panics when `count` shrank below the focused part.
- Messages posted from other threads are drawn in one frame per batch, not one each.
- After a message is posted from another thread, a tui program no longer wakes every 15 ms
  for the rest of its run: `post` wakes it once, through its signal pipe.
- `termancy cfg set`, `unset`, `fmt`, `init --force`, and `edit` keep the file's
  permissions: a `0600` file no longer becomes `0644` when rewritten, and `edit`'s working
  copy is as private as the file it stands for.
- `termancy freeze` no longer crashes on a line wider than 65535 columns (it wraps there),
  and writes its image only once drawn, atomically: a failure (a missing font) leaves the
  file already at `-o` as it was instead of empty.
- `termancy ssh verify --signers` enforces a signer's allowed_signers options as
  `ssh-keygen -Y verify` does: `namespaces=` must take the namespace, `valid-after=` and
  `valid-before=` must hold now, and `cert-authority` or any other option refuses (it used
  to accept the signature as good whatever they said). A matching line that allows the
  signature wins, and the signer is named by its principals.
- `termancy serve` ends a session's program and its output tasks when the client goes or
  the server is canceled, instead of leaving them running. A program run without a
  terminal is sent `SIGHUP` and, if still running a second later, `SIGKILL`; it used to
  get `SIGTERM` and block the session until it obeyed.
- `termancy record capture` refuses a tape that already exists, as `record new` does,
  before starting the shell.
- `termancy update` gives each download 30 minutes instead of 60 seconds, so a large
  archive over a slow link no longer times out; the release lookup keeps 60 seconds.
- `termancy release keygen` links the key into place only once written and synced, so a
  failure leaves no empty key file blocking the next try; `release sign` writes each
  `.sig` atomically.
- `cfg`: an integer setting given a number past 2^53 that was read as a float (JSON, YAML,
  or ZON past the `i64` range: `"id": 10000000000000000001`) is "integer out of range",
  instead of decoding as the nearest float, another number.
- `cfg`: reformatting, sorting, or setting a TOML value keeps a quoted string that reads
  like a date (`released = "2024-01-01"`) quoted, instead of turning it into a TOML date
  for every other reader of the file (`termancy cfg fmt`, `cfg set`).
- `cfg`: expansion adds at most `max_expanded_len` (16 MiB) of text, in a dotenv file
  (`dotenv.max_expanded_len`, a syntax error past it) and through `${key}` references
  (`Config.max_expanded_len`, reported by `checkReferences`). A few hundred bytes that
  double a value line by line used to ask for gigabytes.
- `cfg`: every format reads a file that starts with a UTF-8 byte order mark, as Windows
  editors write, and in-place edits keep it. INI used to read the mark into the first key's
  name, so that key was silently missing; TOML, JSON, JSONC, and dotenv rejected the file.
- `cfg`: an include cycle through another spelling of the same path (`include = "./a.toml"`
  or `"../conf/a.toml"`) is `error.IncludeCycle`, instead of reading the file again until
  the path is too long.
- `cfg`: with references on, a value that takes text from a secret through `${key}`
  (`url = "pg://u:${db.password}@h"`) is redacted by `write` and `snapshot` too, instead of
  printing the secret.
- `term.live`: after the terminal narrows, the next frame starts above the rows the old
  lines rewrapped into, instead of leaving copies of them on the screen. Both it and tui
  programs count one row a line on terminals that cut lines instead, rather than moving up
  over earlier output. A tui program learns which the terminal does from where its cursor
  went after the first narrowing (`CSI ? 6 n`); `Capability.reflows` is the guess before
  then, and for `term.live` and terminals that do not answer (false for xterm, st, and the
  Linux console).
- A tui program redraws as soon as the terminal is resized (on `SIGWINCH`), instead of at
  its next size check, up to 200 ms later.
- macOS: bash completion with more than one word before the cursor (bash 3.2 joined them
  into one), and a lone Esc in a program reading keys from `/dev/tty` (stdin piped), which
  waited for the next key.
- **Windows:** `snek platform update` replaces the running `snek.exe` (it failed renaming
  it aside), and snek deletes the `snek.exe.old` left behind on its next start. The web
  server's request timeout and the SSH server's login timeout fire (a `shutdown` did not
  wake the read they waited on). The Windows Hello dialog appears when asked from Windows
  Terminal or another pseudo console. `snek cli init`'s "next:" hint is two lines, since
  Windows PowerShell 5.1 has no `&&`; `snek tui init` and `add` print `C:\x\build.zig`, not
  `C:\x/build.zig`.
- `snek tui init` works in a subdirectory of a project: it writes `tui.zon` where asked,
  wires the nearest `build.zig` at or above it, and hints only when that applies.
- `tui.testing.Driver`: a model `deinit` of any other signature is a compile error, not
  silently skipped.
- Usage errors are JSON when the arguments ask for `-o json` or `-o jsonl`, as other errors
  were; `snek tui add -q --dry-run` prints only the files it would change, without the
  steps or the "dry run" note; `snek tui add` no longer crashes when the components resolve
  to exactly one.
- `build.zig.zon` said `0.0.0` while snek said `0.1.0`: the version is now written once, in
  `build.zig.zon`, and passed to snek by `build.zig`.
- `snek cli record` prints its failures once, after the progress; `tui serve --web`'s
  plain-HTTP warning, `cfg validate`'s warnings, and `tui demo`'s hint follow `-q` and the
  theme's colors.
- `platform.secure`'s page-range test assumed a 4 KiB page, which aarch64 need not have.
- `ctx.render` text tables line up by display width, not by codepoints.
- `Program.init` copied the model, so `deinit` on the caller's copy freed stale memory (kv,
  lobby, repos, prompts, and the widgets example).
- Flow step reports, `ctx.log`, and `ctx.warn` flush standard error, so they show when they
  happen instead of after the command's output.
- `term.live`: a SIGINT, SIGTERM, SIGHUP, or SIGQUIT that ends the process mid-animation no
  longer leaves the cursor hidden (POSIX); signals the program handles itself are left alone.
- The SSH server did not answer a channel close the client sent first.
- `files.Store.read` refused a file of exactly `limit` bytes.
- Crash reports written in the same second overwrote each other; names now carry
  nanoseconds and a suffix on collision.
- `Config.locateDiagnostic` pointed a key set by the environment or a flag at the file
  that set its table.
- `snek tui add --dry-run` printed "created" with no sign that nothing was written; it now
  says so on standard error.
- `snek cfg explain` printed secret values (from encrypted files, `${secret:...}`) in
  clear; it now redacts them as `show` does, with the same `--secret` and `--reveal`.
- A `cli.Flow` asked its questions through `App.asker` even without a terminal; it now
  asks only in an interactive run, as with the default asker, and otherwise keeps the
  values or names the flag to pass.
- The `prompts` component pre-filled a text question with its default, so typing added to
  it; the default now shows as a placeholder and is the answer when nothing is typed.
- A value read under a key `meta.renamed_from` names is reported under that key, so
  `locate` points at the line that holds it rather than at its table.
- JSON Schemas from `cfg.schema` write whole bounds as integers (`"minimum": 1`, not
  `1.0`).

- dotenv: backticks in values are escaped, so sourcing the output cannot run commands.
- Strict decoding (`DecodeOptions.strict`) rejected a key that `meta.renamed_from` still
  reads.
- PowerShell completion of a word typed so far no longer splits it into characters.
- TOML `fmt` no longer takes a `#` inside a quoted header key for a comment.
- TOML: setting a key at the top of a file and then removing it left a blank line where
  it was.
