# Roadmap

What is left for `term`, `field`, `cli`, `cfg`, `tui`, `sys`, and the program `termancy`, and what
is left out on purpose. What there is already is in the [CHANGELOG](CHANGELOG.md) and
[docs/](docs/); the smaller limits are noted where they are, in comments that start with
`shortcut:`.

## The rule: no bloat

A feature belongs here only if it obeys all of these:

1. **Pay only for what you use.** If an app doesn't use it, nothing is compiled in, run, or
   shown in help. In practice: an optional spec, flag, or key option, an optional `App` or
   `Config` field with an inert default, or a separate module.
2. **No new dependencies.** Standard library only. OS services live in `sys`; network
   calls are thin, explicit functions there, never part of `cli`, `cfg`, or `tui`.
3. **No hidden work.** No threads, timers, or I/O the caller did not ask for. "Watch" and
   "refresh" are explicit calls.
4. **The simple case stays simple.** The README example must not get longer. New power
   arrives through defaults and conventions, not required boilerplate.
5. **The libraries stay independent.** `cli` and `tui` may build on `term`, the terminal
   layer they share; otherwise none imports another. They meet through conventions
   (`parse`, flag records, `std.mem.Allocator`, `*std.Io.Writer`, duck-typed sessions),
   and the program (`termancy`) composes them.

## Left

Size: **S** is about a day, **M** a few days, **L** a week or more.

| Item | Size | Notes |
|---|---|---|
| **The first release** | S | `release.yml` has not published yet: run it by hand first (Actions, release, Run workflow), which does everything but publish; then push the tag. |
| **An independent audit** | L | Of the SSH protocol, the TLS server, the browser terminal, and the update chain; [SECURITY.md](SECURITY.md) says nobody outside has done one. |
| **CTAP2 on a real key** | S | The protocol layers, ClientPIN included, are tested against a simulated authenticator (and AES-CBC against NIST's vectors); no hardware key has been through `Hidraw` yet, and macOS's `IoHid` has never run but against fakes of the frameworks. What to try: [docs/development.md](docs/development.md#trying-a-security-key). |
| **More of SSH** | S | A real security key has not been tried, on Windows (through `webauthn.dll`) least of all: only fakes. Of several plugged in, one for a `verify-required` key is not found, since such a key hides until the PIN is given: `ssh` has the user touch the right one. `termancy serve` has no `sk-` host key. P-521 waits for Zig's standard library, which has no such curve: we maintain no cryptography. |
| **Rarer JPEGs** | S | `term.image` reads baseline, progressive, 12-bit, arithmetic-coded, and lossless JPEGs. Not read: hierarchical ones, a height left to a DNL marker, and lossless ones coded arithmetically or with subsampled colors, which libjpeg-turbo does not write, so there is nothing to check them against. |

## Left out

Not worth what they would cost here:

- A virtual file system, a DAG scheduler, a B-tree store, and mmap helpers: general-purpose, not
  about terminals.
- Exporting OpenAPI (the JSON command tree serves tools), sweeps over many runs, a policy engine,
  a registry of remote feature flags, and completion for elvish.
- Applications rather than libraries, such as Charm's crush, mods, soft-serve, and pop.
- HTTP/3, TLS 1.2 in the server, getting certificates from an authority (ACME), and load balancing
  for gRPC: a reverse proxy has them.

## Not planned

These would make every user pay for what a few want:

- Network access inside `cfg` itself: remote sources plug in through the source interface,
  as separate modules.
- AI command routing (natural language to commands). The JSON command-tree export in
  `cli.docs` is the hook such a tool would use, from outside these libraries.
- A WASM plugin runtime. `cli.App.executeLine` covers embedding a CLI in a WASM host; running
  third-party WASM inside a CLI is a separate project.
