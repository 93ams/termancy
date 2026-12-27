# `sys`: Distribution

Getting a program to its users, and keeping it up to date. The
[cookbook](../cookbook.md#telling-users-a-new-version-is-out) has the notice of a new version.

- **`version`**: semver
- **`package_owner`**: `find`: the package manager an executable belongs to, and the command that
  updates it: Homebrew, Nix, Snap, and Scoop by its path; dpkg, rpm, pacman, and apk by a file
  `packages` put beside it or by their databases ([below](#executables-of-a-package-manager))
- **`update`**: release lookup (`latest`) with or without pre-releases, SHA-256 and Ed25519
  verification, bare, `.tar.gz`, or `.zip` assets, signed patches from the running version with a
  fallback to the whole asset, atomic swap with rollback; not over a package manager's file, unless
  `Options.replace_packaged`
- **`delta`**: binary patches between versions of a file: rsync-style block matching grown
  bsdiff-style, gzip; `apply` checks the old and new files' hashes and bounds every copy
- **`manifests`**: Homebrew, Scoop, winget, PKGBUILD, Debian control
- **`packages`**: `.deb` and `.rpm` files from an executable already built: `packages.deb(gpa,
  package, .{ .arch, .files, .depends, .update_command, .mtime })`, `packages.rpm`,
  `packages.archOf` ([below](#deb-and-rpm-packages))
- **`sbom`**: `sbom.write(writer, .{ .name, .version, .dependencies, .files })`: a CycloneDX 1.6
  bill of materials
- **`remote`**: a file over HTTP with an ETag cache that serves the last copy offline
- **`update_notice`**:
  - "brew 1.3.0 is available" on standard error after a command: a lookup at most once per
    `interval` (a day), concurrent with the command, which waits for it at most half a second
    (`wait`), its result cached in the state directory for the next run
  - the package's own command in place of `command` when a package manager owns the executable
  - only at a terminal, never in CI, off with `<APP>_NO_UPDATE_NOTICE` or `NO_UPDATE_NOTIFIER`
    ([cookbook](../cookbook.md#telling-users-a-new-version-is-out))
- **`download`**:
  - `sys.download(client, url, dir, path, .{ .sha256, .progress, .@"resume", .retries, .timeout,
    .max_size })`: a URL to `<path>.part`, renamed into place once whole and matching its SHA-256
  - resumed with `Range` and `If-Range` (a strong `ETag` or `Last-Modified`, kept in
    `<path>.part.meta`) after a dropped connection or an earlier run, from zero when the file
    changed
  - retried with doubling backoff on network errors, timeouts, and 5xx, waiting out a 5xx's
    `Retry-After` up to a minute
  - progress through a callback (`term.live` can draw it). `update` and `remote` make their
    requests through it
- **`Proxy`**: `proxy.init(gpa, io, environ)`, then `proxy.io()` for a `std.http.Client`:
  `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`, and `NO_PROXY` (domains, addresses, `10.0.0.0/8`,
  `:port`, `*`) as curl reads them. https in a `CONNECT` tunnel with its own TLS, http forwarded,
  credentials sent to the proxy only, `NO_PROXY` asked for each redirect, loopback hosts always
  direct. A refused or broken tunnel is an error (`proxy.failure()` says why), never a direct or
  unencrypted request; proxies other than `http://` are refused
  ([cookbook](../cookbook.md#going-through-an-http-proxy))

## .deb and .rpm packages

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

## Executables of a package manager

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
