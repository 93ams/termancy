# `sys`

The operating system as a CLI needs it. Grouped by concern, every file also reachable by a
flat name (`sys.dirs`).

Nothing starts a thread or touches the network unless the function called says so.

## System

| | |
|---|---|
| `dirs` | XDG, macOS, and Windows known folders |
| `exe` | |
| `listen` | a TCP port that no other program has, on every OS: std shares a taken one in silence on Windows |
| `env` | CI detection, `DO_NOT_TRACK`, elevation |
| `process` | capture, stream, `which`, `$EDITOR`, open a URL; a canceled or timed-out child gets `SIGTERM`, then `SIGKILL` after two seconds, and with `Options.reach = .tree`, or as a `Tree` of your own (`spawn`, `wait`, `stop`, `stopWithin` a time of your own, `endWithin` if it does not end by itself, `hangUp`, `endWithParent` for Windows, where a job outlives its maker unless asked), so does what it started: a process group on POSIX, a job object on Windows (ended at once). A group of its own cuts a child off from the terminal (Ctrl-C, password prompts at `/dev/tty`), so `.tree` is not the default |
| `signal` | Ctrl-C as a flag, exit 130 |
| `files` | atomic writes, `create` (never over a file that exists), lock files, a 0600 state store; `readPrivate`, which refuses a secret of yours that others can read; `replace` for a file of the user's (through a link, its permissions kept) and `hold` against another program changing it meanwhile; `Replacing`, the same for contents written bit by bit; `TempDir`, a directory only you can enter, removed with all that is in it |
| `Cache` | values kept between runs under keys, one file each in the directory given: `get` with how old they may be, `put`, `remove`, `clear`. Written atomically and shared by processes without locks; a damaged entry is not found; the oldest go once all are over `max_bytes`; a stale one can still be had while one caller, told by `Entry.refresh`, replaces it ([cookbook](cookbook.md#fast-completion-of-slow-values)) |
| `daemon` | |
| `service` | a per-user background service: systemd user unit, launchd agent, or Windows logon task (a `.cmd` script for its variables, log, and restarts); written, started, stopped, queried, removed without administrator rights. With `Service.schedule`, a program run at times instead ([below](#schedules)) |
| `proctitle` | hide secret arguments from `ps`, Task Manager included |
| `dynlib` | hot reload |
| `retry` | `Backoff`: a loop of your own asks it, after each failure, whether to try again, and it waits: exponential with full jitter (an injectable random source), a longest wait, an overall deadline, a predicate for the errors worth retrying, a server's own delay honored up to a cap; `error.Canceled` is never retried. `retryAfter` reads a `Retry-After` header, seconds or a date. `Backoff.next` is the decision alone, without a clock or a sleep |
| `walk` | `Walker.next`: what is under a directory as git sees it, without `.git` and what is ignored: nested `.gitignore` files, those above the start up to the repository's root, `info/exclude` (of worktrees and submodules too), on request the user's global file and more ignore files such as `.ignore`; hidden files, kinds, depth, `skip`, and following symbolic links without going round are options; a directory that cannot be read is an entry with a `problem`. No threads. The index is not read, so a tracked file that is ignored is left out |
| `gitignore` | the patterns alone: `Rules.parse`, `Rules.ignores(path, kind, .{})`, `wildmatch`; checked against git itself, no exponential backtracking |
| `watch` | wait until one of a set of files changes, or a timeout passes: inotify, kqueue, or Windows change notifications on each file's directory (so a rename over the file is seen; `"src/."` is what is made and removed in `src`), polling on WASI, network file systems, or when the kernel refuses; cancelable through `Io`. Its own module (`src/watch`), which `cfg.Watch`, `.watch` of `cli`, and `tui.sources.follow` use too |

### Schedules

```zig
const backup: sys.service.Service = .{
    .name = "backup",
    .description = "Nightly backup",
    .program = "/usr/bin/restic",
    .args = &.{ "backup", "/home/ann/work" },
    .schedule = .of("mon-fri 03:00"), // a mistake does not compile
};
try manager.install(backup);
const runs = try manager.runs("backup"); // next, last, exit
try manager.start("backup"); // now, once
```

A `Schedule` is `every 15m` (a divisor of 60), `every 6h` (a divisor of 24), or a time on
some days: `03:00`, `mon 09:30`, `mon-fri,sun 18:00`. That is what systemd timers
(`OnCalendar`), launchd (`StartCalendarInterval`), and Task Scheduler (triggers in the task's
XML) can all keep exactly, on the wall clock: `every 15m` is :00, :15, :30, :45, whenever it was
installed. Text a user typed goes through `Schedule.parse`, where `every 7m` is
`error.UnsupportedSchedule`. `termancy service schedule` does this for any command.

The systems differ in what happens around a run:

| | systemd | launchd | Task Scheduler |
|---|---|---|---|
| Runs while | you are logged in, or always after `loginctl enable-linger` | you are logged in | you are logged in |
| Missed: off, or logged out | run once at the next login | skipped (not documented) | run once when it can be, about ten minutes later |
| Missed: asleep | run once on waking | run once on waking | run once after waking, as above |
| Due while still running | skipped | skipped | skipped |
| Time zone | the system's | the system's | the system's |
| An hour that daylight saving skips | skipped: a daily 02:30 does not run that day | not documented | not documented |
| An hour that comes twice | run the first time only, so `every 15m` pauses for an hour | not documented | not documented |
| `runs` knows | next, last, exit status | the last exit status | next, last, exit status |

So: do not schedule what must run every day between 01:00 and 03:00 (where most clocks change), and have the program
itself notice a run that was missed or came twice when that matters. Nothing is restarted when
it fails; the next run is the next try. A job does not get the shell's environment, only
`Service.environment`.

## Security

| | |
|---|---|
| `secure` | page-locked, dump-excluded, zero-on-free `Allocator`; constant-time `eql`; `Secret`; `scrubbed`, which calls a function and then wipes the stack it used |
| `sandbox` | path policy against traversal and symlink escapes |
| `oauth` | PKCE, device flow |
| `login` | a login kept: `login` in the browser (RFC 8252: a port of the loopback, PKCE, `state`, and `iss` checked) or by device code, `accessToken` renewed under a lock so that processes spend a refresh token once, `logout` with revocation; a client secret and a `resource` (RFC 8707) where the provider wants them. Takes your `std.http.Client`, an `opener`, and a store with the `get`, `set`, and `delete` of `cfg.keychain.Keychain`; without a working one it refuses, unless `allow_file` ([cookbook](cookbook.md#logging-users-in)) |
| `webauthn` | request and assertion types, every relying-party check (RP IDs against the Public Suffix List), ES256 and EdDSA signatures from COSE keys, sign counts |
| `ctap` | CTAP2 over CTAPHID to a security key, with its PIN: `register` makes a credential, `assert` signs with it; `Hidraw` reaches the key on Linux ([a udev rule](#security-keys-on-linux)), `IoHid` on macOS. On Windows, `windows_hello` does both. Not tried with a real key yet |
| `cbor` | |

### Security keys on Linux

Opening `/dev/hidraw*` takes a udev rule. systemd ships one that lets whoever is logged in at
the machine use any FIDO key, so a desktop needs nothing. Without it (`termancy passkey` says
it is not allowed to open the key), let them use the keys of a vendor, whose ID `lsusb`
prints (`1050` is Yubico):

```sh
echo 'KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1050", TAG+="uaccess"' |
  sudo tee /etc/udev/rules.d/70-fido.rules
sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=hidraw
```

`uaccess` is for a login at the machine itself. Over SSH, or without systemd-logind, use
`GROUP="plugdev", MODE="0660"` in its place, with a group you are in.

## Observability

| | |
|---|---|
| `log` | text, logfmt, or JSON lines; styled levels, fields, prefixes, callers; redaction by key and of known secret values; a `std.log` adapter |
| `RotatingFile` | an `Io.Writer` for a log file that starts anew by size (`max_bytes`) or by time (`every`), keeping `keep` old ones as `app.log.1` and so on ([cookbook](cookbook.md#a-log-that-does-not-grow-forever)); whole lines, shared by processes, and never open while renamed, as Windows wants |
| `crash` | panic banner, JSON report without argv or environment |
| `profiler` | |
| `trace` | W3C `traceparent` |
| `otlp` | spans, metrics (`Metrics`), and logs (`LogSink`) to an OpenTelemetry collector (OTLP/HTTP, JSON), from `OTEL_EXPORTER_OTLP_ENDPOINT` and `OTEL_EXPORTER_OTLP_HEADERS` (or those of one signal, such as `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT`), `OTEL_SERVICE_NAME`, and `OTEL_RESOURCE_ATTRIBUTES`; a bounded batch, sent only by `flush`, which tries a busy or unreachable collector again and keeps what it could not send ([cookbook](cookbook.md#traces-metrics-and-logs-in-an-opentelemetry-collector)) |
| `telemetry` | off unless the user consents; honors `DO_NOT_TRACK` and CI |

## SSH

| | |
|---|---|
| `keys` | public keys, fingerprints, `authorized_keys`; Ed25519, ECDSA, and RSA signatures checked, and those of ML-DSA-44 with Ed25519 (`MldsaEd25519`, OpenSSH 10.6's `ssh-mldsa44-ed25519`: both must hold); Ed25519 keys made and kept in OpenSSH's format, under a passphrase or not (`KeyPair`), and ECDSA (P-256, P-384) and RSA ones read from it to log in with (`PrivateKey`; under each cipher of `ssh-keygen -Z` but 3DES and AES-192; RSA signs with SHA-2 only, in any size from 2048 to 8192 bits; a file that asks for more than 1024 rounds of bcrypt is refused); `ssh-keygen -Y` signatures made and checked |
| `Server` | logins by key, password, or OpenSSH user certificate from a trusted CA, terminals, resizes, signals, exit statuses, opt-in `ssh -L`, `-D`, and `-R` forwarding (at most `Config.max_channels` connections, 64, and 8 sessions), opt-in agent forwarding (`ssh -A`, a socket per connection for the handler), an opt-in SFTP subsystem; ML-KEM hybrid post-quantum key exchange, ChaCha20-Poly1305 and AES-GCM, strict key exchange; `Config.kex_algorithms` for post-quantum clients only (`transport.post_quantum_kex`), a post-quantum host key beside the first (`post_quantum_host_key`), and a last word on certificates, to revoke them (`certificate`); re-keys when either side asks, and itself after 1 GiB or an hour under one key (`Config.rekey`); at most `max_connections_each` connections from one address (64); `Config.audit` hears of logins, those refused, those turned away, and what is run |
| `Client` | host keys and host certificates checked against `known_hosts`; logins with keys and user certificates from files or the ssh-agent, answers to the server's questions (`Config.interactive`: `keyboard-interactive`, as for two-factor codes), passwords, or several of these where the server wants several; commands and terminals, `ssh -L` (`forwardLocal`), `ssh -D` (`forwardDynamic`: a SOCKS 5, 4, and 4a proxy without authentication, names resolved by the server), and `ssh -R` (`forwardRemote`), at most `Config.max_channels` (64) at once, each holding some 3 MiB at worst and none in the way of another, with `Config.forward_failure` told of connections that fail, `wait` for the end of the connection, and `hangUp` to end it whatever waits on it (`Config.one_task` starts no task, for an `Io` without concurrency, such as `Io.Threaded.init_single_threaded`: the call that waits reads the connection, and there is no forwarding), the agent forwarded on request; `connectThrough` reaches a server through another client, as `ssh -J` (no local port is opened), and `connectCommand` through a program, as a `ProxyCommand`; takes the ciphers of `Server`, and AES-128-GCM and AES-256-CTR with HMAC-SHA-256 where a server has neither; re-keys as `Server` does; `postQuantum` says whether the key exchange was |
| `Agent` | ssh-agent at `$SSH_AUTH_SOCK` |
| `forwarding`, `socks` | what `-L`, `-R`, and `-D` take, parsed; the proxy's side of SOCKS |
| `known_hosts` | which keys are whose: hashed names, wildcards, `@revoked`, and `@cert-authority`, whose certificates pass for the hosts named in them whole (an empty list of names is refused, where OpenSSH 10.0 takes it for any); several files at once (`Verifier.more_paths`); new hosts recorded by a hash of their name if asked (`Verifier.hash`) |
| `config` | OpenSSH's `~/.ssh/config` for one host (`resolve`), or it and its jump hosts in the order to connect (`route`), checked against `ssh -G`. The caller names the file; nothing else is read but its `Include`s, and nothing in it is run: a `ProxyCommand` is returned with its tokens put in (`Host.proxy_command`), `error.UnsafeName` if a host or user name in it holds what a shell could run. A `CanonicalizeHostname` or `Match exec` (and other criteria not evaluated) that applies to the host is `error.Unsupported`, with the file and line; other options not followed are in `Host.ignored` |
| `certificate` | OpenSSH certificates of Ed25519, ECDSA, RSA, and `ssh-mldsa44-ed25519` keys. Users': CA signature, principals, validity, `force-command`, `source-address`; other critical options refused; the `permit-*` extensions for agent and port forwarding and terminals, which `Server` enforces. Hosts' (`checkHost`): the same but for names, and no critical option |
| `SftpClient` | SFTP over a session (`client.sftp()`), or over any link to a server: `open` with `read` and `write` (64 blocks on their way at once, so a slow round trip does not slow a transfer), `ReadAhead` for small reads and reads anywhere in a file at the same speed, `File.stat`, `stat`, `list`, `mkdir`, `remove`, `rename` (which replaces, atomically, where the server has `posix-rename@openssh.com`), and whole files: `get` and `put` with progress, each under a temporary name until it is whole, and `getTree`. A name the server lists is never a path |
| `sftp` | SFTP v3 server rooted at a directory (`..` stops at its `/`, symbolic links out refused), read-only on request |
| `mnemonic` | BIP 39 words for a secret, as melt |

## Web

`web.Server`: a terminal over a browser's WebSocket, with the SSH session's surface, a token,
an origin check, and an xterm.js page with a `title`, which loads nothing from another host (it
adds 360 KB to the program). `Config.audit` hears of each request and how it was answered. `handlerFor` makes a typed handler, `link` the address to print;
`web.Client` is for tests.

Set `tls` in its `Config` for HTTPS, and the link it prints is `https://` with the certificate's
name.

## TLS

`tls.https` is what the `tls` of `web.Server` and `mcp.Server` takes: a certificate, and TLS 1.3
from Zig's own cryptography. With browsers, curl, and OpenSSL 3.5 the keys are agreed on with
X25519MLKEM768, so that who records it cannot read it later with a quantum computer; older clients
get X25519.

```zig
var identity: sys.tls.Identity = try .load(gpa, io, .cwd(), "fullchain.pem", "privkey.pem");
defer identity.deinit();
const config: sys.web.Server.Config = .{ .tls = sys.tls.https(&identity), ... };
```

| | |
|---|---|
| `tls.Identity` | a certificate with those between it and its authority, and its private key, in PEM: P-256, P-384, or RSA of 2048 to 4096 bits, without a passphrase. A key that is another certificate's is refused when it is loaded, not when the first client comes |
| `tls.IdentityFiles` | `Identity.load` for a certificate that is renewed while it is served: `.tls = files.https()`. The files are looked at when a client connects, at most every 5 seconds (`every`), and new connections get what is in them now. A pair that does not load, or does not belong together, as when it is half written, changes nothing and is tried again; `report` hears of both |
| `tls.https` | for the servers here. A client that speaks plain HTTP is told to use `https://` |
| `tls.Server` | the protocol over any `Io.Reader` and `Io.Writer`, for a server of your own |

For a machine of your own, [mkcert](https://github.com/FiloSottile/mkcert) makes a certificate
that its browsers trust. Every client of the last years speaks TLS 1.3; older ones are refused.
Not there: TLS 1.2, resuming sessions, HTTP/2, asking a client for a certificate, and getting
certificates (ACME): for those, a reverse proxy is the place. It adds about 150 KB to a program
that names `tls.https` (`ReleaseSmall`, x86-64 Linux), and 1 KB to a server that does not. An RSA
key takes some 30 ms of a processor for each connection, and one of P-256 less than 1.

## Web APIs

`sys.http` is for programs that are front ends to a web API
([cookbook](cookbook.md#calling-a-web-api)); of it, only the calls of `Client` touch the
network.

| | |
|---|---|
| `http.Client` | on your `std.http.Client`, which may go through a `sys.Proxy`: `json` (the answer as a Zig type), `send` (any 2xx answer), `fetch` (any answer), `pages` (`Link: rel="next"`), `open` (the body as it arrives, any bytes), `events` (server-sent events). Bearer tokens, renewed once on a 401, basic, and keys in a header or the query; they stay with the scheme, host, and port of `base_url`, whatever it redirects to, and never go over plain http except to this machine. Retries of what is safe to repeat, honoring `Retry-After` and rate limit headers; a timeout per attempt, which a body or an answer that moves does not use up; `failure` says what went wrong, in the server's words and without a secret |
| `http.path`, `query`, `joined` | `path(arena, "/shops/{shop}", .{ .shop = s })` and `query(arena, .{ .page = 2, .tag = tags })`, escaped; a value that would be another path (empty, `.`, `..`) is refused, and a field that is null is left out |
| `http.expand` | a path template known only at run time: `expand(arena, "/v1/{+name}", params)`, where `{+name}` may hold several segments; escaped and refused as by `path` |
| `http.Body` | `.json`, `.form`, `.multipart`, or any bytes with their type; `.file` and `.stream`, and parts of a form made with `Body.Piece`, are read as they are sent ([below](#large-bodies)) |
| `http.Response` | status, headers, body; `json`, `link`, `rateLimit` (`RateLimit`, `X-RateLimit-*`). `Failure` reads problem+json (RFC 9457), OAuth's errors, and the common shapes of `message`, `error`, and `errors` |
| `http.Revalidation` | `.cache = .in(cache)`: answers with an `ETag` or `Last-Modified` kept in a `sys.Cache` and asked for again conditionally, apart for each user |
| `http.Trace` | `.trace = .to(ctx.err)`: requests and answers as they go, for a `--debug-http`, with credentials and what is named like one redacted |
| `http.sse` | the parser of server-sent events alone, as the WHATWG has it: pieces of any size in, events out |

### Large bodies

```zig
const file = try dir.openFile(io, "disk.img", .{});
defer file.close(io);
_ = try api.send(arena, .{
    .method = .PUT,
    .path = "/images/7",
    .body = try .file(arena, io, file, "application/octet-stream"),
    .progress = .{ .report = report }, // (context, done, total)
});
// Any reader: of a known length, or null for one sent in chunks.
const body: sys.http.Body = try .stream(arena, &reader, null, "text/plain");
// A file within a form.
const form: sys.http.Body = try .multipart(arena, io, &.{
    .{ .name = "f", .filename = "disk.img", .piece = try .from(arena, io, file) },
});
```

- A body takes 64 KiB of memory, however long it is.
- A file is read from its start, and again for a retry, a renewed token, or a
  307 or 308. A stream that was read from cannot be: the failure is reported, and a redirect is
  `error.BodyFailed`. So is a file that got shorter or a stream that ends too soon, and the
  request with it; of a file that grew, the length announced is sent.
- From 1 MiB on, or without a length, the server is asked first (`Expect: 100-continue`) and
  has a second to refuse, or to want another token, before anything is read. An `expect` header
  of your own turns that off.
- An answer that comes before the body is through is heard at once: the rest is not sent if it
  is a refusal, and goes on beside the answer if it is not.

## gRPC

`sys.grpc` calls servers that speak native gRPC, and `sys.protobuf` reads and writes their
messages. [`termancy cli generate --protocol grpc`](termancy.md#a-program-from-a-web-api) writes
the commands and the schema from `.proto` files; by hand:

```zig
var channel: sys.grpc.Channel = .{
    .gpa = ctx.gpa,
    .io = ctx.io,
    .url = "https://api.example.com",
    .tls = &sys.grpc.tls, // leave it out for http://127.0.0.1:50051
};
defer channel.deinit();
var client: sys.grpc.Client = .{ .channel = &channel, .auth = &.{.{ .token = token }} };
const answer = client.unary(ctx.arena, .{ .path = "/shop.v1.Shop/GetItem" }, message) catch |err|
    return if (client.failure) |failure| ctx.fail("{f}", .{failure}) else err;
```

| | |
|---|---|
| `grpc.Client` | `unary`, and `open` for a stream either way: `Call.send`, `receive`, `finish`, `close`, which cancels. Metadata, `-bin` included; deadlines, which the server is told; `failure` with the status, its message, and its details. Credentials as `http.Client` has them: never over plain http except to this machine, and never in `trace`. Retries what the server says it did not process, and `UNAVAILABLE` of a request that is `.repeatable`. Messages of 4 MiB at most (`max_message`); `.compression = &sys.grpc.gzip` for gzip. One task at a time, each with its own copy of the client: they share the channel. Of a call, one task may send while another receives |
| `grpc.Channel` | the connection, which is made when needed, shared by all calls, and replaced when lost; `io` may be a `sys.Proxy`'s, `ca_file` has other authorities than the system's, and `cert_file` and `key_file` the certificate that a server may ask for (mutual TLS, over TLS 1.3) |
| `grpc.tls` | HTTP/2 over TLS: Zig's TLS client, and its checks of certificates, taught to ask for HTTP/2, to refuse a server that does not agree, and to go on when a server asks for new keys, as some do of long connections. Zig's limits are its limits: servers are known by name and not by address, and TLS 1.2 only with RSA certificates |
| `protobuf.Codec` | `decode` and `encode` between a message's bytes and its JSON (as `std.json.Value`), by a `Schema`, which is data: proto2, proto3, and editions, with the well-known types. Fields that the schema does not have are left out; extensions are not supported |
| `http2` | what `grpc` stands on: a client's side of a connection, without server push and priorities, and with limits on all that a server can send |

Not there: server reflection, load balancing and service configuration, and gRPC-Web. An app
that names none of these has no byte of them; one that calls a method has about 100 KB of
gRPC, 85 KB of `protobuf`, and 300 KB of TLS (`ReleaseSmall`, x86-64 Linux).

## MCP

The Model Context Protocol, from both sides. The tools of a `cli` app are served over standard
input and output by [`cli.mcp`](cli.md#mcp), without `sys`.

### Serving over HTTP

`mcp.Server` is the Streamable HTTP transport for `cli.mcp.serveOver` ([how to put them
together](cli.md#over-http)): one path, a message per POST, the answer as JSON or, with
progress or when it takes a while, as server-sent events. Revisions 2026-07-28, 2025-11-25,
and 2025-06-18. By default it listens on `127.0.0.1` and wants a token made at the start.

What it serves starts processes. What each part of a request lets a caller do:

| | |
|---|---|
| the connection | nothing before its head is complete, within 30 seconds; the 65th at once gets 503. One request per connection |
| `Host` | must be an IP address, `localhost`, or one of `.hosts`, or 421: a name that a web page had point at this machine does not get in |
| `Origin` | absent, or the same host and port as `Host`, or 403. There is no CORS: no other site's page can call |
| the address | 600 requests at once and 600 more a minute from each (of IPv6, each /64), refused or not from here on, or 429 with `Retry-After`: `.rate`. Behind a proxy all count as one, so have the proxy limit its clients |
| `Authorization` | `Bearer` and the token, compared in constant time, or 401. It is in no URL and no log. `.auth = .{ .custom = ... }` asks your own function, which sees the whole head, instead: to check an authorization server's tokens, say, their audience included; it answers `.allow`, `.allow_as` with who it is, for `.audit`, `.unauthorized` with a challenge, or `.forbidden`. It says who may call, not what: every caller has every tool |
| the path, method, `Content-Type`, `Accept`, `Content-Length` | `.path`, POST, JSON, both forms of answer, and at most 4 MiB, or 404, 405, 415, 406, 413. A length beside `Transfer-Encoding`, or two lengths, is refused, as a proxy may read it another way |
| `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` | since 2026-07-28 they repeat what the message says, and must say the same: a proxy may have decided by them |
| `Mcp-Session-Id` | for clients of older revisions: a random name, and only that; it is no credential. It keeps one client's `notifications/cancelled` from another's calls |
| the message | what [`cli.mcp`](cli.md#mcp) takes: the arguments of the commands with `.mcp`, checked by the command's own parser, each passed as one argument of a process, never through a shell |
| hanging up | cancels the call, for every revision |
| anything else | nothing: `Mcp-Param-*` (no command's schema asks for one), `Last-Event-ID`, cookies, and what proxies say of the client (`X-Forwarded-For`) are not read |

`listen` takes no address but a loopback one (`error.NotLoopback`) unless `.loopback_only` is
`false`, so that a flag or a variable does not open the tools to a network by itself.

`.audit` gives your own function a record of each request when it is over, the refused ones
included: from where, who (as `.allow_as` said), the method, the tool, the status, whether it was
canceled, and how long it took. Not the arguments, which may be secrets, nor the connections turned
away before a request was read. Names in it are the client's text: escape them before you log them.

Anywhere but on the loopback, the token crosses the network as it is, unless you set `.tls`
([TLS](#tls)); the names of the certificate are then good in `Host` too. Or put a reverse proxy
that adds TLS in front, leave the server on the loopback, and name the public host in `.hosts`
when the proxy passes it on. The proxy must not buffer answers, or progress comes
late.

Not there: the GET stream and resuming one (405, as the protocol allows), subscriptions, and
OAuth's discovery documents, for which the proxy or `.custom` with its `WWW-Authenticate` is the
place.

### Calling a server

```zig
var environ = try sys.mcp.Client.environment(gpa, init.environ_map);
defer environ.deinit();
const argv = &.{ "mcp-server-git", "-r", "." };
const client = try sys.mcp.Client.start(gpa, io, argv, &environ, .{ .name = "app" });
defer client.close();
for (try client.tools(arena)) |tool| ...
const result = try client.call(arena, "git_log", .{ .max_count = 3 }, .{});
const log = try result.as(Log, arena); // or result.content, result.structured, "{f}"
```

- `start` runs a server and speaks to it over its standard input and output; `close` stops it
  with everything it started. `connect(gpa, .{ .client = &http, .base_url = url, .auth = ... },
  .{})` reaches one over HTTP by a [`sys.http.Client`](#web-apis), so with its rules: credentials
  stay with the scheme, host, and port of the URL whatever it redirects to, and never go over
  plain http except to this machine. The revision is agreed on: 2026-07-28, or back to 2024-11-05
  over standard input and output and 2025-03-26 over HTTP.
- `tools` lists all pages. `call` takes a struct or a `std.json.Value`; `callText`, JSON.
  `.timeout` (one minute unless you say) and canceling the task end a call and tell the server;
  `.progress` hears how far it is. `resources` and `read` do the same for resources, `prompts`
  and `prompt` for prompts.
- A tool that fails is a result with `is_error`. A server that answers with an error is
  `error.Refused`, with its code and message in `client.failure`, or in `.failure` of the call's
  options when several run.
- When `start` or `connect` fails there is no client to ask: `.why`, a writer, is told what the
  server said.
- Several tasks may call at once, over either transport. Each call has its own time, progress,
  and end: canceling one leaves the others be. `close` when none is under way.
- A stream over HTTP that breaks off is taken up again where it was, if the server gave an event
  ID (2025-03-26 to 2025-11-25), at most five times in a row without anything new. The request
  itself is never sent twice, but for one the server refused with 401 or 403.
- `.handler` answers what a server asks during a call: `elicitation/create`,
  `sampling/createMessage`, and `roots/list`, of those that you say you take. Parameters and
  results are the protocol's JSON. The words are the server's: show the user who asks. Without a
  handler, the server hears of no such ability, and such a call is `error.InputRequired`.
- A server from before 2026-07-28 is first asked something it does not know. Those made with the
  official SDKs take that well; one that ends over it cannot be used (`error.Closed`).
- **A server is not trusted.** A message, and a list with all its pages, is at most 16 MiB
  (`.max_message`); JSON is at most 128 deep; what is not an answer to the question is skipped.
  Texts are as the server sent them, so print them with `{f}` of a `Result`, a `Failure`, or
  `Client.shown(text)`, which leave out what a terminal would obey. A tool's description and its
  hints (`read_only`) are claims: ask before you run one. Give a server you start
  `Client.environment`, which has `PATH`, `HOME`, and the like, and the secrets it needs, not
  your whole environment: it is a program that runs as you.
- Not there: subscriptions, tasks, and resource templates.

#### Logging in to a server

`sys.mcp.login` is OAuth for a server over HTTP, as the specification's chapter on authorization
has it:

```zig
var login: sys.mcp.login.Login(cfg.keychain.Keychain, Ui) = .{
    .gpa = gpa,
    .io = io,
    .environ = environ,
    .url = "https://mcp.example.com/mcp",
    .store = .{},
    .service = "app",
    .dir = state_dir,
    .client = .{ .name = "App" },
    .ui = ui, // null: go by the kept login, and never ask the user
};
defer login.deinit();
const client = try sys.mcp.Client.connect(gpa, .{ .client = &http, .base_url = login.url }, .{
    .auth = login.authorizer(),
});
```

- When the server answers 401, or 403 for want of a scope, `ui.confirm(request) !bool` is asked,
  with the server, who the user would log in to, and the scopes; then the browser opens, or
  `ui.showCode` has a code for another device, as with [`sys.login`](#security). Calls refused at
  the same time wait for that one login, and a no holds for all of them. `login.login()` asks
  ahead of a call; `login.logout()` revokes and forgets.
- **The server chooses where the user logs in**, and is not trusted with that. Nothing opens before
  the yes. What it points to must be https at a public address, looked at when connecting, unless
  the server is on this machine or `.allow_private` is set; redirects are not followed. Behind a
  proxy, only the proxy sees what a name resolves to. A token is asked for this server
  (`resource`), kept under the server, the provider, and the client together, and goes to that
  server alone; a provider that the server swaps for another gets nothing of the old one's.
  Answers must name the issuer where it says that they do, and a provider without PKCE is refused.
- The provider knows this program by `.client`: an `.id` it was given (with `.secret` and the
  `.issuer` that it is for), the https URL of a metadata `.document` where it takes those, or else
  by registering, each time. The redirect URI is `http://127.0.0.1/callback`, with any port.
- Tokens and what goes with them are in the store, and nowhere else; without one, `login`
  is `error.NoKeychain`.
- An issuer may differ by a slash at its end from what the server calls it, as some SDKs add one.
  Not there: the endpoints that 2025-03-26 has a client guess, and logins without a user
  (client credentials, DPoP, and enterprise extensions).

## Distribution

| | |
|---|---|
| `version` | semver |
| `package_owner` | `find`: the package manager an executable belongs to, and the command that updates it: Homebrew, Nix, Snap, and Scoop by its path; dpkg, rpm, pacman, and apk by a file `packages` put beside it or by their databases ([below](#executables-of-a-package-manager)) |
| `update` | release lookup (`latest`) with or without pre-releases, SHA-256 and Ed25519 verification, bare, `.tar.gz`, or `.zip` assets, signed patches from the running version with a fallback to the whole asset, atomic swap with rollback; not over a package manager's file, unless `Options.replace_packaged` |
| `delta` | binary patches between versions of a file: rsync-style block matching grown bsdiff-style, gzip; `apply` checks the old and new files' hashes and bounds every copy |
| `manifests` | Homebrew, Scoop, winget, PKGBUILD, Debian control |
| `packages` | `.deb` and `.rpm` files from an executable already built: `packages.deb(gpa, package, .{ .arch, .files, .depends, .update_command, .mtime })`, `packages.rpm`, `packages.archOf` ([below](#deb-and-rpm-packages)) |
| `sbom` | `sbom.write(writer, .{ .name, .version, .dependencies, .files })`: a CycloneDX 1.6 bill of materials |
| `remote` | a file over HTTP with an ETag cache that serves the last copy offline |
| `update_notice` | "brew 1.3.0 is available" on standard error after a command: a lookup at most once per `interval` (a day), concurrent with the command, which waits for it at most half a second (`wait`), its result cached in the state directory for the next run; the package's own command in place of `command` when a package manager owns the executable; only at a terminal, never in CI, off with `<APP>_NO_UPDATE_NOTICE` or `NO_UPDATE_NOTIFIER` ([cookbook](cookbook.md#telling-users-a-new-version-is-out)) |
| `download` | `sys.download(client, url, dir, path, .{ .sha256, .progress, .@"resume", .retries, .timeout, .max_size })`: a URL to `<path>.part`, renamed into place once whole and matching its SHA-256; resumed with `Range` and `If-Range` (a strong `ETag` or `Last-Modified`, kept in `<path>.part.meta`) after a dropped connection or an earlier run, from zero when the file changed; retried with doubling backoff on network errors, timeouts, and 5xx, waiting out a 5xx's `Retry-After` up to a minute; progress through a callback (`term.live` can draw it). `update` and `remote` make their requests through it |
| `Proxy` | `proxy.init(gpa, io, environ)`, then `proxy.io()` for a `std.http.Client`: `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`, and `NO_PROXY` (domains, addresses, `10.0.0.0/8`, `:port`, `*`) as curl reads them. https in a `CONNECT` tunnel with its own TLS, http forwarded, credentials sent to the proxy only, `NO_PROXY` asked for each redirect, loopback hosts always direct. A refused or broken tunnel is an error (`proxy.failure()` says why), never a direct or unencrypted request; proxies other than `http://` are refused ([cookbook](cookbook.md#going-through-an-http-proxy)) |

### .deb and .rpm packages

| file | `.deb` | `.rpm` |
|---|---|---|
| executable | `/usr/bin/<name>` | the same |
| man pages | `/usr/share/man/man1/<page>.gz` | the same |
| bash, fish completions | `/usr/share/bash-completion/completions/`, `/usr/share/fish/vendor_completions.d/` | the same |
| zsh completion | `/usr/share/zsh/vendor-completions/` | `/usr/share/zsh/site-functions/` |
| licenses | in full in `/usr/share/doc/<name>/copyright` | `/usr/share/licenses/<name>/` |
| systemd units | `/usr/lib/systemd/system/` | the same |
| whose it is, and what updates it | `/usr/share/<name>/package` | the same |

- **Versions:** `1.0.0-rc.1` becomes `1.0.0~rc.1`, which both sort before `1.0.0`.
- **Dependencies** are what you give (`libc6 >= 2.36`), in the distribution's words; none are
  guessed. A static executable (`-Dtarget=x86_64-linux-musl`) needs none.
- **Units** are installed, not enabled. An upgrade restarts those that run, a removal stops and
  disables them.
- **Updates:** without `.update_command`, `sys.update` and `sys.update_notice` name `apt install
  --only-upgrade <name>` or `dnf upgrade <name>`, which are right for a package from a
  repository. Give the command that is right for yours (`--update-command` of `termancy release
  package`), such as the `curl` line that fetches the next file.
- **Reproducible:** entries are sorted, owned by root, and dated `mtime` (`$SOURCE_DATE_EPOCH` for
  `termancy release package`). Compression is gzip, the one `std` writes.
- **Not signed inside.** apt and dnf install a local file all the same; plain `rpm -i` of rpm 6
  wants `--nosignature`. Repositories, and their signatures, are up to you.
- lintian and rpmlint still remark on what a program outside a distribution lacks (a changelog,
  an extended description) and on a static or unstripped executable.

### Executables of a package manager

`update.apply` refuses to replace one with `error.PackageManaged`, before it downloads anything,
and `package_owner.find` says whose it is:

- by the path, links followed: `Cellar/<formula>/`, `/nix/store/`, `/snap/<name>/`,
  `scoop\apps\<name>\`;
- in `/usr` (without `/usr/local`), `/opt`, `/bin`, `/sbin`, and `/lib`: by the file that
  `packages` puts beside it, then by the databases of dpkg, pacman, and apk, which are text, or by
  `rpm -qf`. A file there that nobody owns is replaced;
- when a database is there and cannot be asked, `error.OwnerUnknown`: nothing is replaced then
  either.

An executable in `~/.local/bin` or `/usr/local/bin` is nobody's, and updates itself. The notice
asks only when it has a line to print, and runs nothing: where only `rpm` could tell, it names your
`command`. winget and Chocolatey are not known.
