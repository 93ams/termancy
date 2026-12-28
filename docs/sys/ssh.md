# `sys`: SSH

An SSH client and an SSH server for terminal programs, on Zig's own cryptography, with post-quantum
key exchange. Read [SECURITY.md](../../SECURITY.md#before-you-rely-on-it) before you rely on it.

```zig
const stream = try std.Io.net.IpAddress.connect(&address, io, .{ .mode = .stream });
var client = try sys.ssh.Client.connect(gpa, io, stream, .{
    .user = "alice",
    .identity = .{ .ed25519 = key },
    .verify_host_key = sys.ssh.known_hosts.Verifier.check, // nothing is trusted silently
    .context = &verifier,
});
defer client.close();
const result = try client.run(gpa, "uname -a");
defer result.deinit(gpa);
```

- **`keys`**:
  - public keys, fingerprints, `authorized_keys`
  - Ed25519, ECDSA, and RSA signatures checked, and those of ML-DSA-44 with Ed25519
    (`MldsaEd25519`, OpenSSH 10.6's `ssh-mldsa44-ed25519`: both must hold)
  - Ed25519 keys made and kept in OpenSSH's format, under a passphrase or not (`KeyPair`), and
    ECDSA (P-256, P-384) and RSA ones read from it to log in with (`PrivateKey`; under each cipher
    of `ssh-keygen -Z` but 3DES and AES-192; RSA signs with SHA-2 only, in any size from 2048 to
    8192 bits; a file that asks for more than 1024 rounds of bcrypt, or than
    `PrivateKey.readWithin` is given, is refused)
  - security keys (`sk-ssh-ed25519`, `sk-ecdsa-sha2-nistp256`), as they are or in a user
    certificate: a signature counts only if the key was touched, unless the caller says otherwise
    (`PublicKey.verifyWith`, `UserCheck`). `SecurityKey` is the file of one: a handle, with which
    `SecurityKey.sign` asks the key over CTAP2, once `find` has told which of several holds it.
    On Windows `signHello` has the system ask, through `webauthn.dll`. Only applications that
    begin with `ssh:` are signed for
  - `ssh-keygen -Y` signatures made (not with a security key) and checked
  - no P-521: Zig's standard library has no such curve, and this library writes no cryptography
    of its own
- **`Server`**:
  - logins by key, password, or OpenSSH user certificate from a trusted CA, terminals, resizes,
    signals, exit statuses, opt-in `ssh -L`, `-D`, and `-R` forwarding (at most
    `Config.max_channels` connections, 64, and 8 sessions), opt-in agent forwarding (`ssh -A`, a
    socket per connection for the handler), an opt-in SFTP subsystem
  - questions of your own (`Config.interactive`, `keyboard-interactive`), such as a one-time code:
    in place of a key, or after one (`second`). `check` calls `Conversation.ask` for each round.
    Failed tries and time count as with any login, and neither the log nor `audit` gets an answer
  - security keys must be touched; `Config.user_check` says what else a listed key must show, or
    need not (`Authorized.userCheck` reads `no-touch-required` and `verify-required`), and a
    certificate says it for itself. A host key cannot be one
  - ML-KEM hybrid post-quantum key exchange, ChaCha20-Poly1305 and AES-GCM, strict key exchange
  - `Config.kex_algorithms` for post-quantum clients only (`transport.post_quantum_kex`), a
    post-quantum host key beside the first (`post_quantum_host_key`), and a last word on
    certificates, to revoke them (`certificate`)
  - re-keys when either side asks, and itself after 1 GiB or an hour under one key (`Config.rekey`)
  - at most `max_connections_each` connections from one address (64)
  - `Config.audit` hears of logins, first steps of two (`stepped`), those refused, those
    turned away, and what is run
- **`Client`**:
  - host keys and host certificates checked against `known_hosts`, those of security keys
    included, which need not have been touched (`sshd` never asks for it)
  - logins with keys and user certificates from files or the ssh-agent, answers to the server's
    questions (`Config.interactive`: `keyboard-interactive`, as for two-factor codes), passwords,
    or several of these where the server wants several; with a security key through the agent, or
    asked by `Config.security_key`
  - commands and terminals, `ssh -L` (`forwardLocal`), `ssh -D` (`forwardDynamic`: a SOCKS 5, 4,
    and 4a proxy without authentication, names resolved by the server), and `ssh -R`
    (`forwardRemote`), at most `Config.max_channels` (64) at once, each holding some 3 MiB at worst
    and none in the way of another, with `Config.forward_failure` told of connections that fail,
    `wait` for the end of the connection, and `hangUp` to end it whatever waits on it
    (`Config.one_task` starts no task, for an `Io` without concurrency, such as
    `Io.Threaded.init_single_threaded`: the call that waits reads the connection, and there is no
    forwarding), the agent forwarded on request
  - `connectThrough` reaches a server through another client, as `ssh -J` (no local port is
    opened), and `connectCommand` through a program. `connectProxyCommand` runs a
    `ProxyCommand` as `ssh` does, with `$SHELL`; on Windows with `cmd.exe`, as a line typed there,
    but for `%NAME%`, which stays as it is
  - takes the ciphers of `Server`, and AES-128-GCM and AES-256-CTR with HMAC-SHA-256 where a server
    has neither
  - re-keys as `Server` does
  - `postQuantum` says whether the key exchange was safe from quantum computers
- **`Agent`**: ssh-agent at `$SSH_AUTH_SOCK`
- **`forwarding`**, **`socks`**: what `-L`, `-R`, and `-D` take, parsed (`Listen.everywhere` is
  for `sys.listenEverywhere`); the proxy's side of SOCKS
- **`known_hosts`**: which keys are whose: hashed names, wildcards, `@revoked`, and
  `@cert-authority`, whose certificates pass for the hosts named in them whole (an empty list of
  names is refused, where OpenSSH 10.0 takes it for any); several files at once
  (`Verifier.more_paths`), such as the machine's (`globalPath`: `/etc/ssh/ssh_known_hosts`, or
  `%ProgramData%\ssh\ssh_known_hosts`), which are never written; new hosts recorded in
  `Verifier.path`, if there is one, by a hash of their name if asked (`Verifier.hash`)
- **`config`**:
  - OpenSSH's `~/.ssh/config` for one host (`resolve`), or it and its jump hosts in the order to
    connect (`route`), checked against `ssh -G`. The caller names the file
  - nothing else is read but its `Include`s, and nothing in it is run: a `ProxyCommand` is returned
    with its tokens put in (`Host.proxy_command`), `error.UnsafeName` if a host or user name in it
    holds what a shell could run (on Windows, also `/`, `=`, `,`, `%`, and all but ASCII: `cmd.exe`
    and the programs it starts have uses for them). A `CanonicalizeHostname` or `Match exec` (and
    other criteria not evaluated) that applies to the host is `error.Unsupported`, with the file
    and line
  - `GlobalKnownHostsFile` is in `Host.global_known_hosts_files`, for the caller to read
  - other options not followed are in `Host.ignored`
- **`certificate`**: OpenSSH certificates of Ed25519, ECDSA, RSA, and `ssh-mldsa44-ed25519` keys.
  Users': CA signature, principals, validity, `force-command`, `source-address`; other critical
  options refused; the `permit-*` extensions for agent and port forwarding and terminals, which
  `Server` enforces, as it does `no-touch-required` and `verify-required` of security keys (the
  latter on any other key is refused). Hosts' (`checkHost`): the same but for names, and no critical
  option
- **`SftpClient`**: SFTP over a session (`client.sftp()`), or over any link to a server: `open`
  with `read` and `write` (64 blocks on their way at once, so a slow round trip does not slow a
  transfer), `ReadAhead` for small reads and reads anywhere in a file at the same speed,
  `File.stat`, `stat`, `list`, `mkdir`, `remove`, `rename` (which replaces, atomically, where the
  server has `posix-rename@openssh.com`), and whole files: `get` and `put` with progress, each
  under a temporary name until it is whole, and `getTree`. A name the server lists is never a path
- **`sftp`**: SFTP v3 server rooted at a directory (`..` stops at its `/`, symbolic links out
  refused), read-only on request
- **`mnemonic`**: BIP 39 words for a secret, as melt
