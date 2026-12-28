# Development

How the repository is laid out, built, and tested, and the principles behind the libraries.
How to send a change is in [CONTRIBUTING.md](../CONTRIBUTING.md).

## Layout

```text
src/cli/  src/cfg/  src/term/  src/tui/  src/sys/   the libraries (each a module with root.zig)
src/main.zig                                  termancy: main and the top-level command tree
src/cmd/<group>/main.zig                      one directory per termancy command group
src/cmd/tui/registry/                         the tui components termancy copies into projects
test/                                         end-to-end and compile-error cases, fixtures
examples/                                     small runnable apps, run by zig build test
tools/                                        the documentation site generator, Unicode tables, public suffixes
docs/                                         these pages
```

`backup/` holds the earlier implementation, kept for reference only; nothing builds it.

## Build steps

| command | |
|---|---|
| `zig build` | builds `zig-out/bin/termancy` |
| `zig build test` | everything below except `check` |
| `zig build unit` | unit tests of every library and of `termancy`, leak-checked |
| `zig build api` | compares what the libraries declare with [stability.md](stability.md) and `test/api/covered.txt` (part of `unit`); after a change that is meant, `TERMANCY_UPDATE_GOLDEN=1 zig build api` writes the file |
| `zig build e2e` | runs the `termancy` binary and compares its output, including live bash, zsh, fish, PowerShell, and nushell completion, `tui` widgets driven through a pseudo-terminal, and generated projects built with `zig build` |
| `zig build compile-errors` | checks that misuse of `cli.command` and bad `.zon` defaults are compile errors with the promised message |
| `zig build examples` | builds, tests, and runs the apps in `examples/` (part of `test`) |
| `zig build check` | compiles everything for Linux, macOS, and Windows, and `cli`/`cfg` for WASI |
| `zig build coverage` | line coverage of the unit tests with kcov, into `zig-out/coverage` |
| `zig build fuzz --fuzz` | coverage-guided fuzzing of every parser of untrusted input: `cfg`'s formats, SSH keys, signatures, certificates, `known_hosts`, login questions, transport, SOCKS requests, and `-L`/`-R`/`-D` arguments, server-sent events, what `sys.http` reads in an answer, HTTP/2 and gRPC, protobuf messages, what a TLS client says first, private keys' PEM files, CBOR, `.gitignore` files, escape sequences and the input decoder, Markdown, PNG, GIF, JPEG, and WebP, TrueType and OpenType fonts, highlighting, regexes, tapes, terminal recordings, OpenTelemetry traces and log lines, what goes into packages, MCP messages, requests, answers, and logins, language-server messages, exports of command trees, and documents whose commands are tests (`--fuzz=200K` stops) |
| `zig build budget` | the smallest `cli`, `cfg`, and `tui` apps (ReleaseSmall, stripped) against size budgets, `--help`'s startup time, and the bytes `tui` writes per frame for a spinner tick, a table scroll, and a keystroke (`bench/frames.zig`) |
| `zig build docs` | the libraries' API reference and termancy's command reference, into `zig-out/docs` |
| `zig build site` | the documentation site, into `zig-out/site`: the guide, a page per library, the component gallery, the command and API reference (`zig build site-gifs` also records each component's GIF from `docs/tapes`, where every component has a tape, or a reason for none in `tools/site.zig`) |
| `zig build console` | `cli` and `tui` console code under a pseudo console (on Windows, or WSL) |
| `zig build bench` | times `cfg` parsing, writing, merging, and decoding |
| `zig build fmt` | formats the sources |

On WSL with the repository on a Windows drive (`/mnt/c/...`), Zig cannot rename files in its
local cache there (`AccessDenied`). Keep the cache on the Linux filesystem:
`zig build test --cache-dir ~/.cache/zig-termancy` (or set `ZIG_LOCAL_CACHE_DIR`).

## Snapshots

Tests compare output with golden files (`term.golden.expect`, and the `Driver`'s
`expectScreenGolden` and `expectOutputGolden`) and with strings written in the test
(`Driver.expectFrame` and `expectScreen`, `cli.testing.Run.expect`). After a change to
what something draws, update them instead of editing each by hand:

```sh
TERMANCY_UPDATE_GOLDEN=1 zig build test --cache-dir ~/.cache/zig-termancy
```

- Each golden file that differs is rewritten, and its diff printed (`golden: updated
  path:` and the lines that changed); a missing one is written. Read the diffs before
  committing them: they are the change in behaviour.
- A string in a test cannot be rewritten: the test still fails, and prints the new text as
  a Zig literal to paste over the old one (`golden: an inline expectation differs`).
- The output the `build.zig` cases expect of the examples and of `termancy` (`stdout` and
  `stderr` in `build.zig` and `test/e2e*.zig`) is checked by the build, not by a test, and
  is not covered: the build prints what differed.
- The build runs a test again only when its code changed or it failed last time, so run
  this after the change that alters the output; a golden file edited by hand is checked
  again with the test's next change.
- With `CI` set (to anything but `false` or `0`) nothing is rewritten, and a golden file
  that differs fails as usual.

## Third-party data

Three data files are generated from upstream sources by a tool in `tools/`, and the output is
committed with its source's version and licence in its header; regenerate them as each tool's
doc comment says.

| file | from | licence | tool |
|---|---|---|---|
| `src/term/unicode_tables.zig` | the Unicode Character Database | Unicode License v3 | `tools/unicode.zig` |
| `src/term/bidi_tables.zig` | the Unicode Character Database | Unicode License v3 | `tools/bidi.zig` |
| `src/sys/security/public_suffix.txt` | the [Public Suffix List](https://publicsuffix.org/) | MPL 2.0 | `tools/public_suffix.zig` |

The public suffix file is embedded whole, header included, so the binary carries the notice.

Tests also read upstream files from `src/term/testdata/`, which are not built into any binary:

| file | from | licence |
|---|---|---|
| `GraphemeBreakTest.txt`, `BidiCharacterTest.txt` (every 40th case) | the Unicode Character Database | Unicode License v3 |
| `JSON.tmLanguage.json` | [vscode-JSON.tmLanguage](https://github.com/microsoft/vscode-JSON.tmLanguage), as VS Code ships it | MIT (`JSON.tmLanguage.LICENSE`) |

## Fuzzing

Parsers are fuzzed with seeded generators: random trees must round-trip through every `cfg`
format, and random or mutated input must parse or fail with a positioned error, never crash
(`src/cfg/fuzz.zig`); in-place edits of random documents must decline or read back exactly as
intended. The same holds for `tui`'s input decoder, `cli`'s shell-style tokenizer, and
everything in `src/term/fuzz.zig`, `src/sys/fuzz.zig`, and `src/cli/fuzz.zig` (the messages
`cli.mcp` reads).

Each parser is also a target for Zig's coverage-guided fuzzer; its seed corpus, and every
input that once broke a parser, run with the unit tests. CI's `fuzz` job runs
`zig build fuzz --fuzz=30K` (30 thousand runs per target, then it stops) on pushes to
`master` and on pull requests. The `fuzz` workflow runs it for hours every week, starting from the
inputs the week before found: they are kept in GitHub's cache.

When the fuzzer crashes a test, Zig saves the input to `f/crash` in the local cache
(`.zig-cache/f/crash`, or under `--cache-dir`) and prints `test '...' terminated with
signal ABRT; input saved to '...'` with the panic, but `zig build` still exits 0; the CI job
fails on that line and uploads the file as the artifact `fuzz-crash`. The file is what the
test drew from its `std.testing.Smith`; every target draws its document first, as a
little-endian `u32` length and the bytes. This prints the document as a Zig string literal:

```sh
python3 -c 'import sys; d = open(sys.argv[1], "rb").read(); n = int.from_bytes(d[:4], "little")
print("\"" + "".join(chr(c) if 32 <= c < 127 and c not in b"\"\\" else "\\x%02x" % c
                      for c in d[4:4 + n]) + "\"")' crash
```

Add it to the `*_regressions` of the target in its `fuzz.zig` (the
log names the test); a plain `zig build fuzz` (or `zig build unit`) then replays it, and
fails until the parser is fixed. A target that draws more after the document (a seed, in
some of `src/cfg/fuzz.zig`) replays a regression with nothing after it; if the document
alone does not crash, write the test by hand from what the log shows.

## Trying gRPC

`sh test/interop/run.sh zig-out/bin/termancy` has the clients that `termancy cli init --from`
writes for gRPC, Connect, and REST talk to a server made with connect-go and vanguard, and compares
what they print; CI does the same. It needs Go. What it leaves out is below.

The tests of `sys.http2` and `sys.grpc` talk to servers of their own, on the loopback. When one
of the two changes, and after an upgrade of Zig, try them against others:

- grpc-go's interop server, `go install google.golang.org/grpc/interop/server@latest`, with
  `--port 0`, and again with `--use_tls --tls_cert_file --tls_key_file`: grpc-go refuses TLS
  without ALPN. `termancy cli init interop --protocol grpc --from test.proto -I .` with
  [its protos](https://github.com/grpc/grpc/tree/master/src/proto/grpc/testing) makes a client for
  it: `test unary-call`, `streaming-output-call`, `streaming-input-call`, `full-duplex-call`.
  The [cases](https://github.com/grpc/grpc/blob/master/doc/interop-test-descriptions.md) say what
  each must do.
- a proxy such as Envoy or nghttpx in between, which is another HTTP/2.
- for `sys.protobuf`, the
  [conformance suite](https://github.com/protocolbuffers/protobuf/tree/main/conformance), whose
  runner starts a program that answers `conformance.proto`'s messages on standard output. With
  37.0 all of binary and JSON passes but extensions, message sets, and unknown fields kept.

## Trying TLS

The tests of `sys.tls` have our own client and, for client certificates, OpenSSL. When it changes,
and after an upgrade of Zig, try `termancy serve --web --tls-cert --tls-key` with each kind of key
in `src/sys/tls/testdata` against others too:

- `curl --cacert ca.pem`, and a browser with a certificate of mkcert's.
- `openssl s_client -CAfile ca.pem -verify_return_error`: with each of `-ciphersuites`, with
  `-groups X25519MLKEM768`, `-groups P-256:X25519` (asked again) and `-record_padding 512`, and
  `K` and `k` typed (new keys) must work; `-tls1_2` and `-groups P-256` must be refused with an
  alert.
- for client certificates, a grpc-go server with `tls.RequireAndVerifyClientCert`: each kind of
  key gets in, and no certificate, or a stranger's, is refused in words.

## Trying the browser terminal

`test/browser/check.mjs`, which CI runs, does this in Chrome over HTTPS: output, keys, the window's
size, the exit status, and the refusal without a token. A person still looks at Firefox, pasting,
and full-screen programs.

`src/sys/web/xterm` has xterm.js as npm has it: `lib/xterm.mjs` and `css/xterm.css` of
`@xterm/xterm`, and `lib/addon-fit.mjs` of the `@xterm/addon-fit` that came out with it. To take
another version, check the packages against the `dist.integrity` of npm's registry, copy the three
files and `LICENSE` (`third-party/xterm.js-MIT.txt`), and change the versions in `NOTICE` and
`src/sys/web/Server.zig`. Then open `termancy serve --web -- bash` in Chromium and in Firefox:
type, paste many lines, change the window's size, run a full-screen program, and leave with
`exit 3`, whose status the page shows.

## Trying a security key

`sys.ctap` has only met a simulated key, and its macOS side no Mac: CI's looks up IOKit's
symbols and lists the devices. With a FIDO2 key plugged in over USB, in bash or zsh, on Linux
(where `ls -l /dev/hidraw*` should show an ACL, `+`, or see the
[udev rule](sys/security.md#security-keys-on-linux); WSL sees a key only through `usbipd`) and on macOS:

```sh
zig build && alias t=$PWD/zig-out/bin/termancy && cd "$(mktemp -d)"
rp='"challenge":"MDEyMzQ1Njc4OWFiY2RlZg"'
user='"user":{"id":"dTE","name":"ana","displayName":"Ana"}'
algs='"pubKeyCredParams":[{"type":"public-key","alg":-7},{"type":"public-key","alg":-8}]'
make="$rp,$user,$algs,\"rp\":{\"id\":\"example.com\",\"name\":\"Example\"}"
origin=https://example.com
```

These credentials take no room on the key (they are not discoverable), and nothing is reset.

1. `read -rs TERMANCY_FIDO_PIN && export TERMANCY_FIDO_PIN`, if the key has a PIN. Three
   wrong ones block it until it is plugged in again, eight for good.
2. `echo "{$make}" | t passkey create --origin $origin | tee made.json`: the key blinks, and
   after a touch, JSON with an `attestationObject`.
3. `id=$(t cfg -c made.json get id)`, then
   `echo "{$rp,\"rpId\":\"example.com\",\"allowCredentials\":[{\"type\":\"public-key\",\"id\":\"$id\"}]}" > get.json`
   and `t passkey get --origin $origin get.json`: after a touch, JSON with a `signature`.
4. `echo "{$make,\"excludeCredentials\":[{\"type\":\"public-key\",\"id\":\"$id\"}]}" | t passkey create --origin $origin`:
   after a touch, "this authenticator already has a credential for the account".
5. `echo "{$rp,\"rpId\":\"example.org\",\"allowCredentials\":[{\"type\":\"public-key\",\"id\":\"$id\"}]}" | t passkey get --origin https://example.org`:
   "the security key has no credential the relying party accepts".
6. `TERMANCY_FIDO_PIN= t passkey create --origin $origin <<< "{$make}"` with a key that has a
   PIN: "the security key needs its PIN" (some keys do without, and ask for a touch).
7. Step 2 again without touching the key: it stops blinking when it, or `timeout`, gives up,
   with "the security key was not touched in time". Then again, pulling the key out while it
   blinks: "the security key was unplugged, or stopped answering".
8. The same steps with each kind of key at hand, one with a fingerprint reader and one that
   speaks only PIN protocol one (CTAP 2.0) most of all.
9. For SSH: `ssh-keygen -t ed25519-sk -f ./sk -N ""` (or `ecdsa-sk`), then
   `t serve -l 127.0.0.1:2222 -k sk.pub -- echo in` in one terminal, and
   `t ssh run --accept-new --known-hosts ./kn -i sk -p 2222 127.0.0.1 -- x` in another: after a
   touch, "in". The same with `ssh -i sk -p 2222 127.0.0.1`, and with a key made with
   `-O verify-required`, which asks for the PIN. With a second security key plugged in, whichever
   was first: only the one that holds the key blinks, and `verify-required` says to unplug one.
10. On Windows, the third command of step 9 for a key that Windows' own `ssh-keygen` made:
    Windows' dialog asks for the touch, and for the PIN only with `-O verify-required`.

A signature is not checked by these commands; `sys.webauthn.verify` does it in a program. On
macOS, say too which version it is and whether it asked for a permission.

## Code in the documents

Every Zig block of `README.md` and `docs/` is also in `test/docs/` or an example, where `zig build
examples` compiles it; `test/docs/check.zig` fails when a document has a line that is not there.
After changing a block, change both. An empty line and `...` stand for any lines. Not compiled: the
README's lines of a `build.zig` (only compared), the block in `termancy.md`, which goes into a
generated project, and `zig-issues.md`.

## Continuous integration

`.github/workflows/ci.yml` runs `zig build test` on Linux, macOS, and Windows (x86_64 and
ARM64), with coverage, a bounded fuzzing run, and what others speak: `test/browser` opens
`termancy serve --web` in Chrome, and `test/interop` has the generated clients talk to a server of
connect-go. `fuzz.yml` fuzzes for five hours every week. `release.yml` publishes signed archives,
packages, manifests, and a bill of materials for a version tag (started by hand, it does all of that but publish, and keeps the
files as an artifact), and `site.yml` the documentation site (`zig build site-gifs`) to
GitHub Pages.

## Releasing

1. Push `master` and wait for `ci` to pass.
2. Rehearse: Actions, `release`, **Run workflow**. It does everything but publish, and keeps the
   archives, packages, signatures, and manifests as the artifact `release-rehearsal`. It attests
   nothing either: that goes into a public log for good, so the `Provenance` step first runs for
   a tag.
3. From the second release on, see what breaks scripts, with the program of the release before
   (`termancy-old`):

   ```sh
   termancy-old cli docs --format json > old.json
   zig-out/bin/termancy cli compat old.json -- zig-out/bin/termancy cli docs --format json
   ```

   Whatever it calls breaking belongs under **Breaking** in the CHANGELOG, and from 1.0 in a
   major version only.
4. Set `.version` in `build.zig.zon`, turn `## Unreleased` in the CHANGELOG into
   `## <version> - <date>` under a new empty one, commit, and push. For 0.1.0, take "Until 0.1.0
   is out" out of the README's **Install**.
5. `git tag v<version> && git push origin v<version>`. The workflow refuses a tag that is not
   the version termancy reports, and a tag with a hyphen (`v0.2.0-rc.1`) makes a pre-release.
6. Try what the README says: the `curl` line, `scoop install`, `apt install` and `dnf install`,
   `gh attestation verify <file> --repo 93ams/termancy`, and, from the second release on,
   `termancy update` with the version before.

After a change to `src/sys/distribution/packages.zig`, let the real tools judge, in throwaway
containers: `lintian`, `apt install ./x.deb`, `dpkg -V`, and `apt remove` in `debian`; `rpm -K`,
`rpm -qip`, `dnf install ./x.rpm`, `rpm -V`, and `dnf remove` in `fedora`; and an upgrade from a
pre-release in both. After one to `sbom.zig`, check a document against
[the schema](https://github.com/CycloneDX/specification/tree/master/schema).

The secret half of the signing key exists as the secret `TERMANCY_SIGNING_KEY` and wherever its
owner keeps a copy. Without it no installed termancy accepts an update again, so keep one offline.

Package managers, once a release exists:

- **Homebrew** wants a repository named `homebrew-<something>`: put the release's `termancy.rb` in
  its `Formula/`, and `brew install <owner>/<something>/termancy` works.
- **winget** takes a pull request to `microsoft/winget-pkgs`, which `wingetcreate new <url of the
  .zip>` writes, and `wingetcreate update` from then on.
- **Windows signing** needs a code-signing certificate, as the secrets `WINDOWS_CERTIFICATE` (the
  PKCS#12 file, base64) and `WINDOWS_CERTIFICATE_PASSWORD`.

## Design notes

- **No hidden work.** No threads, watchers, or global state, and no network access except
  through functions that say so. Every allocation uses an allocator the caller passed; every
  I/O call uses the caller's `std.Io`.
- Where a function takes both next to each other, the allocator comes before the `Io`, as in
  std's `std.process.run(gpa, io, ...)`. `sys.exe.pathAlloc` and `dirAlloc` take the `Io` first,
  as the functions of std they stand for do.
- **The libraries meet through conventions, not imports.** A type with
  `pub fn parse([]const u8) !T` (signature checked, not just the name) is both a flag type
  and a config field; `ctx.changedFlags()` returns records `config.bindFlags` accepts.
- **Trees are arena-owned.** Codecs copy every string into the arena, so a tree never points
  into its source. `Config` keeps layers in a long-lived arena and rebuilds the effective
  tree in a second arena reset on every change, so `get` results live until the next change
  and `decode` results until `deinit`.
- **Testable without a process.** `App.execute` takes arguments, environment, and writers
  (`cli.testing.run` wraps it for tests); library tests run under `std.testing.allocator`,
  so leaks fail the suite.
