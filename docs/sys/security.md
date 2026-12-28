# `sys`: Security

Secrets kept out of swap and logs, paths kept inside a directory, logins, and security keys.

```zig
// Where a program that writes files for someone else may write them.
const policy: sys.sandbox.Policy = .{ .roots = &.{"src"} };
try policy.check(io, .cwd(), path); // "src/../build.zig": error.Traversal
```

- **`secure`**: page-locked, dump-excluded, zero-on-free `Allocator`; constant-time `eql`;
  `Secret`; `scrubbed`, which calls a function and then wipes the stack it used
- **`sandbox`**: path policy against traversal and symlink escapes
- **`oauth`**: PKCE, device flow
- **`login`**:
  - a login kept: `login` in the browser (RFC 8252: a port of the loopback, PKCE, `state`, and
    `iss` checked) or by device code, `accessToken` renewed under a lock so that processes spend a
    refresh token once, `logout` with revocation
  - a client secret and a `resource` (RFC 8707) where the provider wants them. Takes your
    `std.http.Client`, an `opener`, and a store with the `get`, `set`, and `delete` of
    `cfg.keychain.Keychain`
  - without a working one it refuses, unless `allow_file`
    ([cookbook](../cookbook.md#logging-users-in))
- **`webauthn`**: request and assertion types, every relying-party check (RP IDs against the Public
  Suffix List), ES256 and EdDSA signatures from COSE keys, sign counts
- **`ctap`**: CTAP2 over CTAPHID to a security key, with its PIN: `register` makes a credential,
  `assert` signs with it, after a touch unless `GetAssertion.user_presence` is false; `Hidraw`
  reaches the key on Linux ([a udev rule](#security-keys-on-linux)), `IoHid` on macOS (`openAll`
  for all that are plugged in). On Windows, `windows_hello` does both, and signs what is not
  WebAuthn's (`Api.assert`). Not tried with a real key yet
- **`cbor`**: the encoding of security keys, read and written

## Security keys on Linux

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
