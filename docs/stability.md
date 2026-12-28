# API stability

termancy follows [Semantic Versioning](https://semver.org). The version is the one `termancy
--version` reports; the libraries and the program are released together under it.

## What is covered

**`cli`, `cfg`, and `field` are stable from 1.0, and so is the settled part of `term`, `tui`, and
`sys`.** Within a major version, a minor release only adds, and a patch release only fixes. These are
the stable declarations:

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

## What is not covered

- **The rest of `term`, `tui`, and `sys`** carries the same version number, but its promise does not
  cover it yet, not even after 1.0: it still changes shape as the components, the protocols, and the
  operating-system support grow. That is all of SSH, HTTP, gRPC, TLS, MCP, and security keys. A minor
  release may break it, and lists how in the CHANGELOG under **Breaking**; a patch release does not.
  A type that a stable declaration takes or returns is stable with it. New there, and so the likeliest to
  change: `sys.walk`, `sys.gitignore`, `sys.retry`, `sys.process.Tree`, `Reach`, and `waitFor`,
  `sys.process.Options.reach`, `sys.packages`, `sys.sbom`, `sys.Proxy`, `sys.Cache`, `sys.listen`,
  `sys.service.Schedule` (`Service.schedule`, `Manager.runs`), `sys.RotatingFile`, `sys.otlp`
  (`Signal`, `Metrics`, and `LogSink` among it), `sys.http`, `sys.http2`,
  `sys.grpc`, `sys.protobuf`, `sys.package_owner`,
  `sys.files.replace`, `hold`, `Replacing`, and `TempDir`, `sys.plain` and `term.plain`,
  `term.width.tab_width`, `tui.plain.Lines.say`,
  `sys.secure.scrubbed`, `sys.tls`, `audit` in `sys.ssh.Server.Config` and `sys.web.Server.Config`, `sys.update_notice.Options.wait`,
  `sys.daemon.SystemdUnit.args`, `term.Pty.Typist`, `poll`, and `stop`,
  `term.Regex.max_nesting`, `term.highlight.Grammar.Tokenizer`,
  `sys.ssh.config`, `sys.ssh.SftpClient` (`ReadAhead` and `File.stat` among it), `sys.login`,
  in `sys.ssh.Client` `connectThrough`, `connectCommand`, `connectProxyCommand`, `SecurityKeySigner`, `forwardRemote`, `forwardDynamic`, `ForwardFailure`, `wait`, `hangUp`,
  `Interactive`, `max_channels`, `one_task`, and the fields of `Config` for keys and certificates,
  `sys.ssh.keys.PrivateKey`, `SecurityKey`, `UserCheck`, `PublicKey.verifyWith`, `isSecurityKey`, and
  `application`, and `Authorized.userCheck`, `sys.ssh.known_hosts.globalPath`, in `sys.ssh.Server`
  `Interactive`, `Conversation`, `Config.user_check`, and `Audit`'s `stepped`, `sys.ssh.Agent.signAs`, `sys.ssh.certificate`, `sys.ssh.forwarding`,
  `sys.ssh.socks`, `sys.ssh.known_hosts.checkCertificate` and `Verifier.checkCertificate` and
  `more_paths` and `hash`, `sys.ssh.keys.MldsaEd25519`, `sys.files.readPrivate`, and every
  `kex_algorithms` and `post_quantum_host_key` in `sys.ssh` (OpenSSH's own ML-DSA keys follow a
  draft),
  `sys.listenEverywhere`, `sys.windows_hello.Api`, `load`, and `FakeDll` (for tests),
  `sys.ctap.register`, `GetAssertion.user_presence`, `verification`, `FakeKey` (for tests), `makeCredential` (`MakeCredential`, `CredentialResponse`), `IoHid`, and
  `cancel_poll_ms`, `sys.webauthn.CreationOptions.ceremonyTimeoutMs`,
  a `sys.watch` path that names a directory's contents (`"src/."`), `sys.watch.Tree`, and
  `sys.walk.Options.exclude`.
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
- `Config.useMigrations`, `edit.rename`, and of `migrate` the steps on text and files:
  `document`, `plan`, `File`, `PlanOptions`, `renamedKeys`, `Reading`, the `change` step, and
  the fields of `Options` but `version_key`: new. `edit.same`, `edit.asStored`, and
  `edit.pruneEmptied`, `Config.replaceFile`, and `Config.underSecret` are helpers.
- `Context.parallel` and `cli.parallel`, `cli.debug`, `cli.crash`, `Context.version`, and
  `repl.Options.editing_mode` and `repl.EditingMode`: new, they stay outside until they have
  been used for a release.
- `cli.LineEditor`, the line editing `repl` does at a terminal; `field.writeArg`,
  `field.isString`, and `field.shell` (`cli.internal.shell` is the same), helpers `cli`
  and `cfg` share.
- `cli.auth`, `cli.install`, `complete.installScript`, `docs.writeManTreeListed` and `docs.ManNames`;
  `cli.problem`, `cli.Problem`, and `Context.report`; `field.When`, `field.parseDuration`,
  `cli.When`, and `cfg.When`: new, they stay outside
  until they have been used for a release.
- `.columns` (`cli.Columns`, `Command.columns`, `Context.selection`): new, it stays outside until
  it has been used for a release.
- `Context.rows` (`cli.internal.output.RowWriter`): new, it stays outside until it has been used
  for a release.
- `.resumable`, `Context.resuming`, and `Flow.runResumable`, with the file it writes: new, they
  stay outside until they have been used for a release.
- `.watch` and `Command.Watch`: new, they stay outside until they have been used for a release.
- `.from_file` and `.reads_stdin` (`Flag.from_file`, `Flag.file_of`, `Command.reads_stdin`,
  `App.Environment.stdin`): new, they stay outside until they have been used for a release.
- `cli.mcp`, `.mcp`, `Command.Mcp`, `Context.progress`, and `sys.mcp`: new, they stay outside
  until they have been used for a release. The protocol's own revisions may be added and dropped
  in any release.
- `term.TestTerminal` (`cli.testing.Terminal`, `tui.testing.Terminal`): new, it stays outside until
  it has been used for a release.
- `cli.compat`, `cli.transcript`, and `cli.testing.checkTranscript` (`TranscriptOptions`): new,
  they stay outside until they have been used for a release. What counts as breaking may be
  refined in any release.
- What `termancy cli generate` writes into `src/api/`, `src/api/api.zon` included: new, it may be
  different after an upgrade, when it is written again; so may what it looks for in
  `src/client.zig` (`client_id`, `configureLogin`). `--list -o json` has a `version` of its own.
  `sys.http.expand`, which it uses: new.
- `cfg.schema.ValidateOptions.matches` and `unchecked`,
  `cfg.schema.reference`, `writeReference`, `isReference`, `reference_key`, `writeStarter`, and
  `StarterOptions`, `Rules`, `lint`, `LintOptions`, `isSecretName`, and `env_key`, `cfg.lsp`, and
  `Diagnostic.about`: new.
- `cfg.http`, `cfg.watch` (`cfg.Watch`), `cfg.keychain`, `cfg.secret_command`,
  `Config.useSecretCommands` and `SecretCommandOptions`, `cfg.merge`, `cfg.query`,
  `cfg.csv`, `cfg.plist`, `Format`'s `csv`, `tsv`, and `plist`, `Config.unknownEnv`,
  `Config.decodeInto`, `cfg.csv.spans` and `Record`, `cfg.plist.spans`, `writeElement`,
  `writeIndented`, `Layout`, and `isDate`, `cfg.hcl.writeLiteral` and `isName`,
  `cfg.kdl.writeString`,
  `Config.setInFile`, `Config.unsetInFile`, and their `FileEditOptions` and
  `FileEditError`, `Config.pairs`, `Config.writeExplained`, `Config.checkProfiles`,
  `Config.profileChainOf`, `Config.inherits_key`, `Origin.profile`, and `schema.envExample` and
  `schema.writeEnvExample`: new, they stay outside until they have been used for a release.
- `term.layout.narrower`, `term.layout.beside`, `term.layout.Flow`, `Style.paintWrapped`,
  `Style.paintCut`, and `Style.within`: new, they stay outside until they have been used for
  a release. So are `term.layout.overlayCenter` and `Scrollbar`, `tui.Theme.named` and
  `Pair.named`, and `tui.Options.write_clipboard`.
- `term.image.readWebp`: new.
- `term.markdown.Stream`, `term.markdown.Options.mark_wraps`, `term.wrap_mark`,
  `term.Buffer.wraps`, `term.width.Row.writeMarked`, `term.width.wrapStyledMarked`, and
  `term.width.partialEnd`: new, they stay outside until they have been used for a release.
- `termancy tui dev`, its flags, and its pane: new, they stay outside until they have been used
  for a release.
- Anything else whose doc comment says it is internal.
- Error sets may gain members in a minor release. Switch on them with an `else` arm.
- The Zig version: each release names the one it builds with (now 0.17.0), and a new Zig
  can need a new termancy. See [upgrading-zig.md](upgrading-zig.md).
- Output meant for people (help text, error messages, `-o text`).
- Components copied by `termancy tui add`, which are the project's own source once copied
  ([0BSD](../LICENSE-COMPONENTS)).

## Deprecation

A stable declaration is not removed in a minor release. It is first marked in its doc
comment ("Deprecated: use X") and listed in the CHANGELOG under **Deprecated**, and it is
removed at the next major version. Renamed flags and keys follow the same rule, and keep
working in the meantime through a flag's `.aliases` (`cli.flags`) and a key's `.renamed_from`
(`cfg.settings`).
