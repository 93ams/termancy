# Security

## Reporting a vulnerability

Report it privately through GitHub:
[Security → Report a vulnerability](https://github.com/93ams/termancy/security/advisories/new).
Please do not open a public issue. Say what is affected, how to reproduce it, and what an
attacker gains.

You can expect an answer within a week. A fix ships in a new release, with an advisory that
credits you unless you ask otherwise. Only the latest release is supported.

## What deserves a report

Most of termancy is local tooling, but some of it faces the network or untrusted input:

| Area | Where |
|---|---|
| The SSH server and client | `sys.ssh`, `termancy serve`, `termancy ssh run` |
| The browser terminal | `sys.web`, `termancy serve --web` |
| MCP over HTTP, and what an MCP server says | `sys.mcp`, `cli.mcp`, `termancy mcp` |
| Self-update and release signatures | `sys.update`, `termancy update`, `termancy release` |
| Parsers of untrusted input | `cfg`'s formats, SSH keys and packets, CBOR, escape sequences, Markdown, PNG, GIF, JPEG, TrueType, tapes |
| Secrets | `cfg` secret references and redaction, `sys.secure`, `cli`'s `.secret` flags |

## Before you rely on it

- **Not audited.** The SSH protocol, the TLS server, the browser terminal, and the update chain
  are reviewed and tested (against OpenSSH, OpenSSL, real browsers, and fuzzers), but no independent party has
  audited them.
- **Cryptography.** Every primitive (SHA-2, HMAC, HKDF, Ed25519, ECDSA, RSA verification,
  X25519, ML-KEM, ML-DSA, AES, ChaCha20, Poly1305, bcrypt-pbkdf) is Zig's standard library's. This
  repository only composes them, as the protocols specify: SSH's packet protection
  (`chacha20-poly1305@openssh.com`, AES-GCM), key exchange, and key files, and TLS 1.3's server side: its handshake and records. RSA
  signatures, for SSH and TLS, are padded here and computed with std's constant-time arithmetic.
- **No real security key has been tried.** SSH logins with `sk-` keys are tested against OpenSSH's
  client, agent, and server, with signatures from a simulated key.
- **`serve` runs a command for whoever connects.** Over SSH, only keys in
  `--authorized-keys` get in; with `--web`, only holders of the printed token. `--anyone`
  turns both off: it is for demos on trusted networks. With `--web --anyone` off the
  loopback, a web page that someone on that network visits can also reach it.
  The command gets your environment, less termancy's own secrets (`TERMANCY_PASSPHRASE`, tokens,
  the signing key): start `serve` without what else its callers should not read.
- **`sys.ssh.sftp` keeps clients inside its root.** A directory that another program swaps for a
  symbolic link between the check and the use is not followed either, except on Windows, where
  the time between the two is short but there: do not serve a directory there that people you do
  not trust write to otherwise.
- **Who connects can be recorded.** `serve -v` logs who logged in, failed to, or was turned away,
  and `sys.ssh.Server` and `sys.web.Server` tell the `audit` in their `Config`. Neither hears of
  passwords, answers, tokens, or queries.
- **`--web` is plain HTTP unless you give it a certificate.** It listens on loopback by
  default; anywhere else, give it `--tls-cert` and `--tls-key`, or put it behind a reverse
  proxy that adds TLS. The token is in the link either way.
- **An MCP server runs commands for whoever calls.** With `sys.mcp.Server` that is whoever has
  the token, and they have every command with `.mcp`, as the user the server runs as, with its
  environment and files. It listens on the loopback unless you say otherwise twice (`.address`
  and `.loopback_only = false`), and refuses
  requests whose `Host` or `Origin` is not its own, before it looks at the token. On a machine
  you share, the loopback is everyone's: the token is what keeps them out. It takes
  600 requests a minute from one address (`.rate`), and tells `.audit` of each. Off the loopback, set `.tls`, or put a
  reverse proxy in front and name its host in `.hosts`. [What each part of a request can
  do](docs/sys/mcp.md#serving-over-http).
- **An MCP server you call is somebody else's program or site.** `sys.mcp.Client` and
  `termancy mcp` bound what it sends, keep its escape sequences off your terminal, and send
  credentials nowhere but to it. They cannot tell whether what it says is true, or safe to give
  to a language model. One started as a command runs as you do, and `termancy mcp` gives it your
  environment, less termancy's own secrets.
- **Updates are signed.** `termancy update` installs only archives whose Ed25519
  signature matches the key compiled into termancy.
