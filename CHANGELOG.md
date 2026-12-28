# Changelog

Notable changes, newest first. The format follows [Keep a Changelog](https://keepachangelog.com),
and versions follow [Semantic Versioning](https://semver.org) as
[docs/stability.md](docs/stability.md) describes.

If you built on `master` before the first release, what changed under you, and how to follow,
is in the log kept until then: `git show cac69a4:CHANGELOG.md`.

## Unreleased

The first release: six libraries for Zig 0.17, standard library only, and the program built
from them, for Linux, macOS, and Windows on x86_64 and ARM64. Licensed under
[Apache 2.0](LICENSE).

### Added

- **`cli`:** command trees whose flags decode into structs, checked at compile time: groups,
  choices, prompts, secrets kept off the command line, output as text, JSON, YAML, or CSV with
  `--fields` and `--sort`, "did you mean", aliases, plugins, a shell (`repl`), completion for
  bash, zsh, fish, PowerShell, and Nushell, man pages, translation, and crash reports. Flows ask
  several questions, undo, and resume; `cli.mcp` serves commands to AI models as tools;
  `cli.auth` mounts a login; `cli.install` puts a program on the user's PATH. `cli.testing` runs a
  command in memory, a document's examples, or the built program in a real terminal.
- **`cfg`:** layered configuration (defaults, files, profiles, environment, flags) decoded into
  structs, from TOML, YAML, JSON, ZON, dotenv, INI, KDL, HCL, CSV, and property lists. It says
  where a value came from and which line is wrong, edits files in place and keeps their
  comments, brings files from earlier versions up to date, reads secrets from the keychain or a
  password manager, encrypts files, reloads on change, merges three ways, and checks against
  JSON Schemas (it says what of a schema it does not check); `cfg.lsp` is a language server.
- **`field`:** what a setting means (help, secret, bounds, checks), said once for flags and
  configuration.
- **`term`:** styles, layout, Unicode widths and right-to-left text, a terminal emulator and
  pseudo-terminals, Markdown (also as it streams in), syntax highlighting, live progress, and
  images (PNG, JPEG, GIF, WebP) for terminals with and without graphics.
- **`tui`:** full-screen and inline programs in the Elm architecture that redraw only what
  changed, with mouse, clipboard, selection, themes, screen-reader mode, and headless tests that
  press random keys. Over forty components, copied into your project with
  `termancy tui add`: forms, tables, trees, an editor, a chat, charts, and more.
- **`sys`:** directories, files replaced whole with their links and permissions kept, ports
  that no other program has, processes stopped with what they started, retries, caches,
  directories watched with all below them, rotating logs, OpenTelemetry (traces, metrics, and logs), user services and schedules, and
  proxies; a client for web APIs (retries, paging, caching, server-sent events, uploads that
  are not held in memory); a gRPC client, plain or over TLS (with a client certificate if
  asked), with HTTP/2 and protobuf; an MCP server over HTTP, with a rate limit, an audit hook, and
  the choice of its tools at the start, and an MCP client with OAuth logins; secure memory,
  sandboxed paths, text from others made safe to show, WebAuthn, USB security keys, and OAuth logins; an SSH server and client (which
  needs no concurrency if asked) with SFTP and forwarding, safe from quantum computers in the key
  exchange and, with `mldsa44-ed25519` keys, in the logins, taking security keys and one-time
  codes, a browser terminal, and signed
  self-updates with patches. The browser terminal and the MCP server speak HTTPS (TLS 1.3, with
  X25519MLKEM768 where the client has it) with a certificate of yours, which may be renewed while
  they run; the SSH server and the browser terminal tell an audit hook who came.
- **`termancy`:** `cli init` (`--tui` for a program on the screen) and `tui add` to start a project; `cli init --from` and `cli
  generate` to write a program for a web API from its OpenAPI 3 or Swagger 2.0 document or
  `.proto` files (native gRPC with streams both ways, Connect, or its `google.api.http` rules),
  all of it or the operations you choose, with its OAuth login, in a new project or one you
  have; `tui dev` to run it, or one component, rebuilt as you edit it; `cli compat` to say what
  a new version of a command line breaks, and `cli test` to run a document's examples as tests;
  `cfg` to read, edit, check, and compare configuration; `ui` for prompts in shell scripts;
  `md`, `image`, `freeze`, `record` (scripted sessions as GIF, SVG, video, or `.cast`), and
  `explain`; `trace`, which shows where a program spent its time; `mcp`, to log in to an MCP
  server and call its tools from a script; `serve` and `ssh` (with port forwarding and a SOCKS
  proxy); `update`, which leaves what a package manager installed alone; `release` to sign,
  make `.deb` and `.rpm` packages and a bill of materials, and publish.

### Known limits

- `sys.http` uses Zig's own TLS client, which ends an HTTPS connection when the server asks for
  new keys in the middle of it, and cannot show a client certificate. `sys.grpc` has neither limit.
- The SSH protocol, the TLS server, the browser terminal, and the update chain are tested
  against OpenSSH, OpenSSL, real browsers, and fuzzers, but nobody outside has audited them
  ([SECURITY.md](SECURITY.md)).
- `termancy.exe` is not Authenticode-signed, so Windows may warn at its first run.
- What is stable from here on, and what may still change, is in
  [docs/stability.md](docs/stability.md).
