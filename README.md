# termancy

Six Zig libraries for command-line and terminal programs, and a program built from them.
Zig **0.17.0**, standard library only.

| | | |
|---|---|---|
| [**`cli`**](docs/cli.md) | command trees, flags decoded into structs, help, completion, generated docs | like [cobra] |
| [**`cfg`**](docs/cfg.md) | layered configuration in TOML, YAML, JSON, ZON, dotenv, INI, decoded into structs | like [viper] |
| [**`field`**](docs/field.md) | what settings mean, shared by `cli` and `cfg`: help, secrets, checks, by type | |
| [**`term`**](docs/term.md) | styles, layout, Unicode widths, a terminal emulator, Markdown, images in the terminal | like lipgloss, x/vt, glamour |
| [**`tui`**](docs/tui.md) | Elm-architecture UIs, components you copy and own, headless tests, serving over SSH | like Bubble Tea, Bubbles, huh |
| [**`sys`**](docs/sys.md) | directories, processes, secure memory, logging, self-update, an SSH server | like wish, log, melt |
| [**`termancy`**](docs/termancy.md) | the program: config tooling, generators, shell-script widgets, glow, vhs, freeze | |

`cli` and `tui` build on `term`, and `cli` and `cfg` on `field`; otherwise no library imports
another, so `cli` and `cfg` work alone or together. `cfg`, `cli`, `tui`, and `sys` share a small
file watcher, `src/watch` (`sys.watch`), and the replacing of a user's file, `src/replace`
(`sys.files.replace`); `cli`, `tui`, and `sys` the stopping of child processes with what they
started, `src/proctree` (`sys.process.Tree`); and `term`, `cfg`, and `sys` the cleaning of text
from somebody else, `src/plain` (`term.plain`, `sys.plain`); and `cli` and `sys` the walking of
a tree as git sees it, `src/walk` (`sys.walk`). All five import only `std`.

[cobra]: https://github.com/spf13/cobra
[viper]: https://github.com/spf13/viper

## Install

Until 0.1.0 is out there is nothing to download: clone the repository and run `zig build`
(`zig-out/bin/termancy`), then start projects with `--module-path /path/to/the/clone`.

### The program

Each [release](https://github.com/93ams/termancy/releases) has an archive per system
(`termancy-<os>-<cpu>.tar.gz`, `.zip` on Windows; `linux`, `macos`, `windows` on `x86_64` and
`aarch64`), each with an Ed25519 signature beside it and all in `SHA256SUMS`. For Linux there are
also a `.deb` and an `.rpm`, with the man pages and completions:

```sh
curl -fsSL https://github.com/93ams/termancy/releases/latest/download/termancy-linux-x86_64.tar.gz \
  | tar -xz -C ~/.local/bin termancy
scoop install https://github.com/93ams/termancy/releases/latest/download/termancy.json  # Windows
termancy update  # later: checks the signature, then swaps
```

```sh
base=https://github.com/93ams/termancy/releases/latest/download
curl -fLO $base/termancy-amd64.deb && sudo apt install ./termancy-amd64.deb    # or arm64
curl -fLO $base/termancy-x86_64.rpm && sudo dnf install ./termancy-x86_64.rpm  # or aarch64
```

Update those the same way: `termancy update` leaves them to the package manager, and says so.
`gh attestation verify termancy-amd64.deb --repo 93ams/termancy` checks that the release workflow
built a file, from this repository; `termancy.cdx.json` is the bill of materials (CycloneDX).

The release also carries Homebrew (`termancy.rb`) and winget (`termancy.yaml`; `winget install
--manifest termancy.yaml`) manifests. To build it instead: `zig build -Doptimize=ReleaseSafe`
with Zig 0.17.0, which takes some minutes and about 4 GB of memory.

On Windows, the release Authenticode-signs `termancy.exe` once the repository has a
code-signing certificate (the secrets `WINDOWS_CERTIFICATE` and
`WINDOWS_CERTIFICATE_PASSWORD`, see `.github/workflows/release.yml`). Until then it is
unsigned, and the first run of a downloaded copy may stop at a SmartScreen warning ("Windows
protected your PC"): check it against `SHA256SUMS`, then choose **More info**, **Run anyway**.

### The libraries

```sh
zig fetch --save git+https://github.com/93ams/termancy#v0.1.0
```

then import the modules you use in `build.zig`:

```zig
const termancy = b.dependency("termancy", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("cli", termancy.module("cli"));
exe.root_module.addImport("cfg", termancy.module("cfg"));
exe.root_module.addImport("field", termancy.module("field"));
exe.root_module.addImport("tui", termancy.module("tui"));
exe.root_module.addImport("sys", termancy.module("sys"));
exe.root_module.addImport("term", termancy.module("term"));
```

`zig fetch --save /path/to/termancy` takes them from a clone instead. Or let `termancy` set the project up ([below](#start-a-project)).

## A complete example

```zig
const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");

const Settings = struct {
    host: []const u8 = "localhost",
    port: u16 = 8080,
    timeout: cfg.Duration = .{ .ns = 30 * std.time.ns_per_s },
};

const ServeFlags = struct {
    config: ?[]const u8 = null,
    settings: Settings = .{}, // every setting is a flag too: --host, --port, --timeout
};

// What the values mean, for the file, the environment, and the flags alike.
const Specs = field.Set(.{
    field.Spec(Settings){ .fields = .{
        .port = .{ .help = "Port to listen on", .checks = &.{.min(1)} },
    } },
    field.Spec(ServeFlags){ .fields = .{ .config = .{ .help = "Config file" } } },
});

const settings = cfg.settings(Settings, Specs, .{});

// How they are spelled on the command line.
const serve_flags = cli.flags(ServeFlags, Specs, .{ .fields = .{
    .config = .{ .short = 'c' },
    .settings = .{ .name = "", .fields = .{ .port = .{ .short = 'p' } } },
} });

// Defaults, then the file, then APP_* variables, then the flags.
fn load(ctx: *cli.Context) !Settings {
    const flags = try ctx.flags(ServeFlags);
    var config: cfg.Config = try .initFor(settings, ctx.arena);
    var diag: cfg.Diagnostic = .{};
    if (flags.config) |file| config.loadFile(ctx.io, .cwd(), file, null, &diag) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SyntaxError => ctx.configError("{f}", .{diag}), // where, and what
            else => ctx.configError("{s}: {t}", .{ file, err }),
        };
    config.useEnv(ctx.environ);
    try config.useEnvPrefix("APP"); // APP_PORT=9000
    try config.bindFlags(try ctx.changedFlags(), .{}); // --port 9001
    // A misspelled key is an error, with a "did you mean"; without `.reject` it is ignored.
    return config.decode(settings, .{ .unknown = .reject }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => ctx.configError("{f}", .{diag}),
    };
}

fn serve(ctx: *cli.Context, flags: ServeFlags) !void {
    const s = flags.settings;
    try ctx.out.print("listening on {s}:{d}\n", .{ s.host, s.port });
}

const root = cli.command(.{
    .name = "app",
    .summary = "An example",
    .subcommands = .{
        cli.command(.{
            .name = "serve",
            .summary = "Serve",
            .flags = serve_flags,
            .settings = .{ .field = .settings, .load = load },
            .run = serve,
        }),
    },
});

pub fn main(init: std.process.Init) u8 {
    const app: cli.App = .{ .root = &root, .version = "0.1.0" };
    return app.run(init);
}
```

`app serve --port 9001` prints `listening on localhost:9001`; so does `APP_PORT=9001 app
serve`, or a `port = 9001` line in the file given with `-c`.

## Start a project

```sh
termancy cli init demo   # or --module-path /path/to/termancy, for a clone
cd demo
termancy cli add serve --flag 'port:u16=8080,short=p' --summary "Start serving"
termancy cli add config get --flag 'key:string,required'
zig build run -- serve -p 9000
```

`termancy cli init shop --from openapi.yaml` starts from the description of a web API, `.proto`
files included, with [a command for each operation](docs/termancy.md#a-program-from-a-web-api).

- `init` writes `build.zig`, `build.zig.zon`, `src/main.zig` (the entry point and the command
  tree), an example `hello` command in `src/cmd/hello.zig`, and `src/settings.zig`, whose
  `Settings` struct is what can be set in a configuration file, in the environment, and with
  the command's flags.
- `init demo --tui` starts a program on the screen instead: `src/App.zig`, a component in
  `src/ui`, and a test that starts the built program in a terminal.
- `zig build schema` writes that struct's JSON Schema, from which `termancy cfg init demo.toml
  --schema zig-out/schema.json` writes a starter file.
- `add` writes one file per command with a typed flags struct, a handler, and a test, and wires
  it into its parent. A path like `config get` creates the `config` group
  (`src/cmd/config/main.zig`) when it is missing.

The generated project builds and its tests pass with no edits. For a walkthrough, read
[Your first app in 10 minutes](docs/guide.md).

## Documentation

| | |
|---|---|
| [Your first app in 10 minutes](docs/guide.md) | a guided tour: config, a flow, live progress, a TUI picker |
| [A terminal program, a step at a time](docs/tui-tutorial.md) | a file browser: state, keys, background work, screens, tests |
| [Cookbook](docs/cookbook.md) | short recipes: build progress, a REPL, layered config, CLI tests, big tables, SSH-served TUIs |
| [`cli`](docs/cli.md), [`cfg`](docs/cfg.md), [`field`](docs/field.md), [`term`](docs/term.md), [`tui`](docs/tui.md), [`sys`](docs/sys.md) | each library in depth |
| [The `termancy` program](docs/termancy.md) | every command |
| [Troubleshooting](docs/troubleshooting.md) | compiler messages, terminals, keys, and tests that hang |
| [Examples](examples/README.md) | small runnable apps, each showing a set of features |
| [Coming from Charm](docs/coming-from-charm.md) | where each Charm library and tool's work is done here |
| [Machine output](docs/machine-output.md) | what `termancy` prints for scripts, as a contract |
| [Stability](docs/stability.md) | the versioning policy and what is public |
| [Windows](docs/windows.md) | the state of Windows support |
| [Development](docs/development.md) | layout, build steps, testing, design notes |

`zig build docs` writes the API reference, and `zig build site` the documentation site.

## Project

- [ROADMAP.md](ROADMAP.md): what comes next, and what is left out on purpose.
- [CHANGELOG.md](CHANGELOG.md): what changed.
- [CONTRIBUTING.md](CONTRIBUTING.md): how to help.
- [SECURITY.md](SECURITY.md): how to report a vulnerability.

## License

[Apache 2.0](LICENSE): use it for anything, commercial work included. If you distribute a
changed version, say in the files you changed that you changed them, and keep the
[NOTICE](NOTICE), which also names the data that comes from others.

The components `termancy tui add` copies into your project, and the starter code `init` and
`add` write there, are yours to change with no conditions ([0BSD](LICENSE-COMPONENTS)).
