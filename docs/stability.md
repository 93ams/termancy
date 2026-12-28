# API stability

termancy follows [Semantic Versioning](https://semver.org). The version is the one `termancy
--version` reports; the libraries and the program are released together under it.

## What is covered

**`cli`, `cfg`, and `field` are stable from 1.0, and so is the settled part of `term`, `tui`, and
`sys`.** Within a major version, a minor release only adds, and a patch release only fixes. Everything
public is covered but what [Experimental](#experimental) and [Internal](#internal) name. In short,
that is:

| `cli` | |
|---|---|
| Building a tree | `command`, `Command`, `Flag`, `Candidate`, `flags`, `args` (and the `Type` of what they return), `FlagOptions`, `GroupPlace`, `ArgOptions`, `Complete`, `flagsOf`, `Defaults`, and the spec fields and options [cli.md](cli.md), `spec.zig`, and `sets.zig` document (`.settings` and `.internal` among them) |
| Running it | `App` (its fields, `Environment`, `run`, `execute`, `executeLine`, `executeLineIn`, `displayName`, `translationFor`, and the `exit_*` statuses), `Context` (its fields and methods, `FlagRecord`, `SettingsAsker`) |
| Output | `Context.render` and `text_columns`, `help`, `docs` (`Format`, `write`, `writeManTree`, `writeManPage`, `Options`, `ExitStatus`, `exitStatuses`, `command`), `complete` (scripts and the `__complete2` protocol), `json`, `Messages`, `Theme`, `version` |
| Interaction | `flow` and `Flow` (steps, `Ask`, `Asker`, `Question`, `Script`), `prompt`, `repl`, `plugins`, `interrupt`, `terminal`, `pager`, `i18n`, `defaults` |
| Tests | `testing.run`, `Run`, and `Options` |

| `cfg` | |
|---|---|
| The tree | `Value`, `Table`, `Array`, `value`, `path` |
| Formats | `Format`, `json`, `toml`, `yaml`, `dotenv`, `zon`, `ini`, `kdl`, `hcl`: `parse`, `parseWith` where there is one (and `json.parseWithComments`, `json.parseReader`, `yaml.parseReader`), `write` (not for `hcl`), `ParseOptions`, `WriteOptions`, their error sets, `max_depth`, and `ini.Repeated` |
| Layers | `Config` (its public methods and the option, result, and error types beside them, `loadAppFile` and `AppFileOptions` among them), `Diagnostic` |
| Typed access | `decode`, `encode`, `encodeAs`, `settings` (and its `Type`), `Keys`, `Place`, `Merge`, `sourcesOf`, `DecodeOptions`, `DecodeError`, `Duration`, `ByteSize`, `DateTime`, `infer`, `glob` |
| Tools | `diff`, `Change`, `edit` (`Edit`, `apply`, `applyAll`, `reformat`, `sort`), `schema`, `encrypted`, `migrate`, `locate` |

| `field` | |
|---|---|
| Specs | `Spec` (and its `Type`), `Field`, `Fields`, `Set`, `isSpecSet`, `none`, `specAt`, `max_depth` |
| Checks | `Check` (its built-ins and `from`), `About`, `Bound`, `Error`, `fail`, `max_args`, `Reason`, `render`, `glob`, `validate`, `validateExcept`, `Scope`, `checkOne`, `Segment` |
| Types and paths | `Unwrap`, `isList`, `isGroup`, `isChoice`, `hasParse`, `fieldNames`, `fieldTypes`, `initDefaults`, `initVariant`, `isRequired`, `PathType`, `ptrAt`, `getAt` |
| Names | `kebab`, `sameName`, `editDistance`, `suggest`, `join`, `max_name_len` |

| `tui` | |
|---|---|
| A program | `run`, `runSession`, `RunOptions` and `Options` (their fields), `Program` (`init`, `deinit`, `run`), `Outcome`, `interrupted_status`, `Msg`, `Message`, `Cmd`, `Sink`, `Stack`, `Terminal`, `Size`, and what a model may declare, as [tui.md](tui.md) has it |
| Looks and keys | `Style`, `Color`, `Theme`, `Messages`, `messages`, `Keymap`, `keymap`, `input` |
| Tests | `testing.Driver` |

| `term` | |
|---|---|
| Text | `Style`, `Color`, `width` and `layout` (but what is named below), `ansi.strip` |
| Output | `live` (`Live`, `Bar`, `Steps`, `Item`), `markdown.render`, `highlight.write`, `Terminal`, `Size` |

| `sys` | |
|---|---|
| System | `dirs`, `exe`, `env`, `signal`, `process.capture`, `files.join` and `Store`, `timezone` |
| Security | `secure` (but `scrubbed`), `sandbox`, `oauth` |
| Observability | `log` |
| Distribution | `Version`, `update` |

**Machine output is stable too:** what `termancy` prints with `-o json` and the other formats
in [machine-output.md](machine-output.md), its exit statuses, and the completion protocol
(`__complete2`). A change to any of them is a breaking change.

## Experimental

What is listed here is public, documented, and tested, but not promised, not even after 1.0: a
minor release may break it, and lists how in the CHANGELOG under **Breaking**; a patch release
does not. Its doc comment says `Experimental`. A name stands for all that is under it, and a type
that a covered declaration takes or returns is covered with it.

**To be covered at 1.0**, unless using it in the 0.x releases shows that it should be different:

- `cli.When`, `cfg.When`, `field.When`, `field.parseDuration`: times as people write them
- `cli.Columns`, `cli.Command.columns`, `cli.Context.selection`, `cli.Context.rows`: choosing and streaming the columns of a table
- `cli.parallel`, `cli.Context.parallel`: several tasks at once, with their progress
- `cli.problem`, `cli.Problem`, `cli.Context.report`: errors that explain themselves
- `cli.debug`, `cli.crash`, `cli.Context.version`: what a bug report needs
- `cli.install`, `cli.complete.installScript`, `cli.docs.ManNames`, `cli.docs.writeManTreeListed`: a program that installs itself
- `cli.Flag.from_file`, `cli.Flag.file_of`, `cli.Command.reads_stdin`, `cli.App.Environment.stdin`: secrets and data from files and standard input
- `cli.Command.Watch`, `cli.Command.watch`: `--watch`
- `cli.Context.resuming`, `cli.Command.resumable`, `cli.repl.EditingMode`, `cli.repl.Options.editing_mode`: resumed flows, and vi keys
- `cli.testing.Terminal`, `term.TestTerminal`, `tui.testing.Terminal`: tests in a real terminal
- `cfg.merge`, `cfg.query`, `cfg.csv`, `cfg.plist`, `cfg.watch`, `cfg.Watch`, `cfg.http`: merging, questions, more formats, and reloading
- `cfg.keychain`, `cfg.secret_command`, `cfg.Config.useSecretCommands`, `cfg.Config.SecretCommandOptions`: secrets from elsewhere
- `cfg.Config.useMigrations`, `cfg.migrate.document`, `cfg.migrate.Document`, `cfg.migrate.plan`, `cfg.migrate.File`, `cfg.migrate.PlanOptions`, `cfg.migrate.Step.change`, `cfg.migrate.Options.diag`, `cfg.migrate.Options.partial`, `cfg.migrate.Options.profiles_key`, `cfg.migrate.Options.renamed`, `cfg.migrate.Options.warnings`, `cfg.migrate.renamedKeys`, `cfg.migrate.Reading`, `cfg.edit.rename`: files of earlier versions
- `cfg.Config.Origin.profile`, `cfg.hcl.writeLiteral`, `cfg.hcl.isName`, `cfg.Config.unknownEnv`, `cfg.Config.UnknownEnvOptions`, `cfg.Config.decodeInto`, `cfg.Config.setInFile`, `cfg.Config.unsetInFile`, `cfg.Config.FileEditOptions`, `cfg.Config.FileEditError`, `cfg.Config.pairs`, `cfg.Config.writeExplained`, `cfg.Config.checkProfiles`, `cfg.Config.profileChainOf`, `cfg.Config.inherits_key`, `cfg.Diagnostic.about`: additions to `Config`
- `cfg.schema.ValidateOptions.matches`, `cfg.schema.ValidateOptions.unchecked`, `cfg.schema.reference`, `cfg.schema.writeReference`, `cfg.schema.isReference`, `cfg.schema.reference_key`, `cfg.schema.env_key`, `cfg.schema.writeStarter`, `cfg.schema.StarterOptions`, `cfg.schema.Rules`, `cfg.schema.lint`, `cfg.schema.LintOptions`, `cfg.schema.isSecretName`, `cfg.schema.envExample`, `cfg.schema.writeEnvExample`, `cfg.schema.EnvExampleOptions`: more to do with a schema
- `term.ansi`, `term.capability`, `term.zone`, `term.golden`, `term.diff`, `term.i18n`, `tui.ansi`, `tui.capability`, `tui.zone`, `tui.term`, `tui.width`, `tui.layout`, `tui.Cmd.copy`, `tui.Cmd.Item.copy`, `tui.focus`, `tui.Drag`, `tui.Hover`, `tui.Selection`, `tui.motion`, `tui.plain`, `tui.state`, `tui.History`, `tui.Forward`, `tui.Cursor`, `tui.Notification`, `tui.rowsOf`, `tui.sources`, `tui.clipboard`, `tui.ReadClipboard`, `tui.WriteClipboard`, `tui.FrameStats`, `tui.testing.Screen`, `tui.testing.monkey`, `tui.testing.MonkeyOptions`, `tui.testing.MonkeyEvent`, `tui.testing.DriverOptions`, `tui.testing.writeTrimmed`: what components are made of. Covered: `term.ansi.strip`, `term.ansi.Color`
- `term.layout.narrower`, `term.layout.beside`, `term.layout.Flow`, `term.layout.overlayCenter`, `term.layout.Scrollbar`, `term.Style.paintWrapped`, `term.Style.paintCut`, `term.Style.within`, `term.width.tab_width`, `term.width.partialEnd`, `term.width.wrapStyledMarked`, `term.markdown.Options.mark_wraps`, `term.width.Row.writeMarked`, `term.highlight.Grammar`, `term.markdown.renderAlloc`, `term.markdown.emoji`, `term.markdown.writeEmoji`, `term.highlight.Syntax`, `term.highlight.writeSyntax`, `term.highlight.Token`, `term.highlight.Lexer`, `term.highlight.languageOfPath`, `term.highlight.languages`, `term.live.frames`, `term.live.taskbar`, `term.live.restoreOnPanic`, `term.live.writeCells`, `term.live.writeElapsed`, `term.live.writeEta`, `term.markdown.Stream`, `tui.Theme.named`, `tui.Theme.Pair.named`, `tui.Options.write_clipboard`: additions to layout, text, and themes
- `sys.files`, `sys.process`, `sys.plain`, `sys.watch`, `sys.walk`, `sys.gitignore`, `sys.retry`, `sys.event`, `sys.Cache`, `sys.RotatingFile`, `sys.crash`, `sys.trace`, `sys.profiler`: files, processes, and what happened. Covered: `sys.files.join`, `sys.files.Store`, `sys.process.capture`

**For longer:**

- the module `components`, for the registry's components without a copy: a copy in the project does not change with termancy
- `cli.mcp`, `cli.Command.Mcp`, `cli.Command.mcp`, `cli.Context.progress`, `sys.mcp`: the protocol for AI models, whose revisions may be added and dropped
- `cli.compat`, `cli.transcript`, `cli.testing.checkTranscript`, `cli.testing.TranscriptOptions`: what counts as a break may be refined
- `cli.auth`, `sys.login`, `sys.webauthn`, `sys.ctap`, `sys.windows_hello`: logins and security keys
- `cfg.lsp`: the language server
- `sys.ssh`, `sys.tls`, `sys.web`, `sys.http`, `sys.http2`, `sys.grpc`, `sys.protobuf`, `sys.remote`, `sys.Proxy`, `sys.listen`, `sys.listenEverywhere`: networks. Not audited by others yet (see [SECURITY.md](../SECURITY.md)); OpenSSH's own ML-DSA keys follow a draft
- `sys.otlp`, `sys.telemetry`: telemetry, which follows OpenTelemetry
- `sys.daemon`, `sys.service`, `sys.proctitle`, `sys.dynlib`, `sys.mnemonic`: the operating systems' own ways
- `sys.delta`, `sys.manifests`, `sys.packages`, `sys.package_owner`, `sys.sbom`, `sys.download`, `sys.update_notice`, `sys.secure.scrubbed`: releases
- `term.bidi`, `term.Parser`, `term.Pen`, `term.vt`, `term.explain`, `term.Pty`, `term.graphics`, `term.Buffer`, `term.plain`, `term.wrap_mark`, `term.Renderer`, `term.Canvas`, `term.Layer`, `term.Table`, `term.List`, `term.Tree`, `term.TrueType`, `term.image`, `term.raster`, `term.fonts`, `term.Regex`: a terminal, and pictures of one
- What `termancy cli generate` writes into `src/api/`, `src/api/api.zon` included, which is written
  again after an upgrade, and what it looks for in `src/client.zig` (`client_id`,
  `configureLogin`). `--list -o json` has a `version` of its own.
- `termancy tui dev`, its flags, and its pane, and the `.resumable` flows of `cli` with the file
  they write.

`test/api.zig` checks this page: every name in this section exists and is marked, nothing else is
marked, and what is public and not listed here is as `test/api/covered.txt` has it. A change to a
line of that file breaks somebody's program. `TERMANCY_UPDATE_GOLDEN=1 zig build api` writes it.

## Internal

- `cli.internal` (`spec`, `sets`, `parse`, `values`, `text`, `shell`, `output`) and
  `cfg.internal` (`format`, `scalar`, `blocks`, `outline`): the libraries' own parts, public so their
  files can share them. What they hold that is stable is re-exported above (`cli.command`,
  `cfg.Format`, `cfg.Duration`, ...); reach for it there.
- `Config`'s fields: they are its state, read and changed through its methods
  (`ini_options` through `useIni`).
- Parts of stable types that the library builds for itself: `Context.occurrences` (read it
  through `flags`, `isSet`, and `changedFlags`), `Command.Args.promptsFrom`, and the
  functions `cli.command`, `cli.flags`, and `cli.args` fill in (`Flag.validate`,
  `Positional.accepts`, `Command.validate`, `Command.shell`). `Flag.accepts` is required
  and so stays covered.
- The formats' helpers beside `parse` and `write`, which `edit`, `locate`, and the other
  formats use: `writeInline`, `writeValue`, `writeScalar`, `writeString`, `writeKey`,
  `writeName`, `writeFieldName`, `isPlainKey`, `spans` and `Span`, `toml.isDateTime`,
  `toml.inlineTables`, `json.rootString`, `http.fromMime`, and `dotenv.nestedPath`, `locate.namesMatch`,
  `path.isBare`, and `path.writeSegment`.
- `edit.same`, `edit.asStored`, and `edit.pruneEmptied`, `Config.replaceFile`, and
  `Config.underSecret`: helpers.
- `cli.LineEditor`, the line editing `repl` does at a terminal; `field.writeArg`,
  `field.isString`, and `field.shell` (`cli.internal.shell` is the same), helpers `cli`
  and `cfg` share.
- Anything else whose doc comment says it is internal.
- Error sets may gain members in a minor release. Switch on them with an `else` arm.
- Output meant for people (help text, error messages, `-o text`).
- Components copied by `termancy tui add`, which are the project's own source once copied
  ([0BSD](../LICENSE-COMPONENTS)).

## Before 1.0

The 0.x releases are for finding out. A minor release (0.2.0) may change what is covered, and says
how to follow under **Breaking**; a patch release (0.1.1) does not. After 1.0, that takes a new
major version.

## Zig versions

A release builds with one version of Zig, the newest released when it is made. When Zig releases,
termancy follows with a minor release; fixes for the one before go into a patch release of it
only if they are for security. A scheduled job builds with Zig's development version, to know early
what will change. See [upgrading-zig.md](upgrading-zig.md).

## Deprecation

A stable declaration is not removed in a minor release. It is first marked in its doc
comment ("Deprecated: use X") and listed in the CHANGELOG under **Deprecated**, and it is
removed at the next major version. Renamed flags and keys follow the same rule, and keep
working in the meantime through a flag's `.aliases` (`cli.flags`) and a key's `.renamed_from`
(`cfg.settings`).
