# `sys`: Web and TLS

A terminal program in a browser, and HTTPS for the servers here.

## Web

`web.Server`: a terminal over a browser's WebSocket, with the SSH session's surface, a token,
an origin check, and an xterm.js page with a `title`, which loads nothing from another host (it
adds 360 KB to the program). `Config.audit` hears of each request and how it was answered.
`handlerFor` makes a typed handler, `link` the address to print; `web.Client` is for tests.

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

- **`tls.Identity`**: a certificate with those between it and its authority, and its private key,
  in PEM: P-256, P-384, or RSA of 2048 to 4096 bits, without a passphrase. A key that is another
  certificate's is refused when it is loaded, not when the first client comes
- **`tls.IdentityFiles`**: `Identity.load` for a certificate that is renewed while it is served:
  `.tls = files.https()`. The files are looked at when a client connects, at most every 5 seconds
  (`every`), and new connections get what is in them now. A pair that does not load, or does not
  belong together, as when it is half written, changes nothing and is tried again; `report` hears
  of both
- **`tls.https`**: for the servers here. A client that speaks plain HTTP is told to use `https://`
- **`tls.Server`**: the protocol over any `Io.Reader` and `Io.Writer`, for a server of your own

For a machine of your own, [mkcert](https://github.com/FiloSottile/mkcert) makes a certificate
that its browsers trust. Every client of the last years speaks TLS 1.3; older ones are refused.
Not there: TLS 1.2, resuming sessions, HTTP/2, asking a client for a certificate, and getting
certificates (ACME): for those, a reverse proxy is the place. It adds about 150 KB to a program
that names `tls.https` (`ReleaseSmall`, x86-64 Linux), and 1 KB to a server that does not. An RSA
key takes some 30 ms of a processor for each connection, and one of P-256 less than 1.
