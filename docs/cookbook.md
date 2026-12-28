# Cookbook

Short recipes for common jobs, each pointing at the feature that does it and an example
that uses it. The examples build and run with `zig build examples`; the doc comment at the
top of each `main.zig` says how to try it. Components (`table`, `split`, ...) are copied
into a project with `termancy tui add <name>`.

Recipes that are with their subject:
[commands as tools for AI models](cli.md#mcp),
[calling an MCP server's tools](sys/mcp.md#calling-a-server),
[running a command on another machine](sys/ssh.md),
[a program in the browser, over HTTPS](sys/web.md),
[a job every night](sys/system.md#schedules),
[calling a gRPC service](sys/grpc.md),
[settings from an earlier version](cfg.md#migrating-files),
[`.deb` and `.rpm` packages](sys/distribution.md#deb-and-rpm-packages).

## Progress for a build tool

Stream a command's output into the scrollback with a live status line under it, and leave
every line (compiler diagnostics included) in the scrollback afterwards:

- run inline, as `tui.Program` does by default (`Options.alt_screen = false`);
- read the output in `Model.stream`, started with `Cmd.stream(id, arg)`; each
  `sink.send(msg)` arrives in `update` as an `.app` message, and the stream is canceled
  when the program quits;
- queue the lines in the model and print them in `Model.above`, which writes above the
  frame once; the frame (the status line) stays at the bottom.

Example: [`buildlog`](../examples/buildlog/main.zig) (`zig-out/bin/buildlog -- zig build
test`). Without a model, `term.live` draws spinners and progress bars over plain output.

## Watching a log file

Follow a file as `tail -f` does and browse it full screen:

- `tui.sources.follow` in `Model.stream` sends each line added to the file (and those
  already there, with `.existing = true`);
- the `logview` component takes each line (`append`), colors it by its level (logfmt,
  JSON, `[WARN]`), filters it (`/`, and v/V for the lowest level), follows the tail until
  scrolled away from it, and keeps at most `max_lines`.

Example: [`logs`](../examples/logs/main.zig) (`zig-out/bin/logs app.log`, or `--demo`).

## Going through an HTTP proxy

Everything here that makes requests takes your `std.http.Client`. Give the client the `Io` of
a `sys.Proxy`, and it goes through the proxy that `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`, and
`NO_PROXY` name, as curl reads them:

```zig
var proxy: sys.Proxy = undefined; // stays in place while the client is used
proxy.init(ctx.gpa, ctx.io, ctx.environ) catch |err| switch (err) {
    error.OutOfMemory => return error.OutOfMemory,
    else => return ctx.fail("{s}", .{proxy.failure().?}),
};
defer proxy.deinit();
var client: std.http.Client = .{ .allocator = ctx.gpa, .io = proxy.io() };
defer client.deinit();
```

- https requests are encrypted end to end inside a `CONNECT` tunnel, with the certificate
  checked against the target's name; http ones are forwarded;
- a proxy that refuses, or cannot be reached, is an error, and `proxy.failure()` says why:
  nothing is sent directly or in the clear instead. A `socks5://` or `https://` proxy is
  refused by `init`;
- `client.initDefaultProxies` is not a substitute: in Zig 0.17.0 it sends https requests to the
  proxy unencrypted ([issue 8](zig-issues.md)).

## Logging users in

`cli.auth` has the commands, `sys.login` does OAuth 2.0, and the keychain of `cfg` keeps the
tokens. The app joins them:

```zig
const Session = struct {
    client: std.http.Client,
    login: sys.login.Login(cfg.keychain.Keychain),

    /// `state` is the app's state directory, for the lock.
    fn open(s: *Session, ctx: *cli.Context, state: std.Io.Dir) void {
        s.client = .{ .allocator = ctx.gpa, .io = ctx.io }; // or a `sys.Proxy`'s io
        s.login = .{
            .io = ctx.io,
            .client = &s.client,
            .environ = ctx.environ,
            .provider = .{
                .client_id = "brew",
                .authorize_url = "https://auth.example.com/authorize",
                .token_url = "https://auth.example.com/token",
                .device_url = "https://auth.example.com/device",
                .revoke_url = "https://auth.example.com/revoke",
                .scopes = &.{ "orders", "offline_access" },
            },
            .store = .{},
            .service = "brew",
            .dir = state,
        };
    }
};

const auth = cli.auth.commands(struct {
    pub fn login(ctx: *cli.Context, device: bool) !?[]const u8 {
        ... // open a Session `s`
        try s.login.login(if (device) .device else .auto, cli.auth.Ui{ .ctx = ctx });
        return null; // or who it is, asked of the service
    }
    pub fn logout(ctx: *cli.Context) !sys.login.Logout {
        ...
        return s.login.logout();
    }
    pub fn whoami(ctx: *cli.Context) ![]const u8 { ... }
});
// Mount auth.login, auth.logout, and auth.whoami.
```

Any other command makes its requests with the token, renewed when it is due or refused, by
giving [the client of the API](#calling-a-web-api) `.auth = &.{.{ .bearer = .from(&s.login) }}`.

- register `http://127.0.0.1/callback` with the provider as the redirect URI, for any port, and
  the app as a public client: there is no client secret, as an installed program cannot keep one;
- over SSH, without a display, or with `--device`, the user gets a code to enter elsewhere, if
  there is a `device_url`;
- without a working keychain `login` refuses, before it opens the browser. `allow_file = true`
  keeps the tokens in a file of `dir` only the user can read instead: say so in your docs;
- processes that find the token expired at the same time renew it once: they take turns with a
  lock in `dir`;
- for requests made another way, `accessToken(arena)` is the token to send, and after a 401
  `accessTokenAfter(arena, token)` another, once.

Example: [`oauth`](../examples/oauth/main.zig) (`zig-out/bin/oauth demo --dir <directory>`).

## Calling a web API

`sys.http.Client` joins what a front end to a JSON API needs:

```zig
var http: std.http.Client = .{ .allocator = ctx.gpa, .io = ctx.io }; // or a `sys.Proxy`'s io
defer http.deinit();
var api: sys.http.Client = .{
    .client = &http,
    .base_url = "https://api.example.com/v1",
    .user_agent = "brew/1.2.0",
    .auth = &.{.{ .token = flags.token }}, // or .bearer = .from(&login), .basic, .header, .query
    .trace = if (flags.debug_http) .to(ctx.err) else null,
};
const order = api.json(Order, ctx.arena, .{
    .method = .POST,
    .path = try sys.http.path(ctx.arena, "/shops/{shop}/orders", .{ .shop = args.shop }),
    .query = try sys.http.query(ctx.arena, .{ .dry_run = flags.dry_run }),
    .body = try .json(ctx.arena, .{ .drink = args.drink, .cups = flags.cups }),
}) catch |err| return if (api.failure) |f|
    ctx.fail("{f}", .{f}) // POST https://.../orders: 422 Unprocessable Entity: no oat milk
else
    cli.auth.explain(ctx, err);
```

- a POST is sent once, unless it has an `idempotency_key` or is said to be `repeatable`; GET,
  PUT, DELETE, and the like are tried up to `retry.attempts` times;
- pages behind `Link` headers: `while (try pages.next()) |page|` of `api.pages(arena, request)`;
  behind a cursor in the body, a loop of your own (see `Client.pages`);
- `.cache = .in(cache)`, with a `sys.Cache`, asks whether an answer is still right rather than
  for all of it. It keeps answers in files: say so in your docs, if they are private;
- `timeout` is for one attempt, and for a stream only up to its first byte: canceling the task
  ends any call.

An answer that is written as you wait comes as server-sent events:

```zig
var events = try api.events(ctx.arena, .{ .method = .POST, .path = "/chat", .body = question }, .{});
defer events.deinit();
while (try events.next()) |event| try show(event.data);
```

`.{ .reconnect = true }` goes on after the last event when the connection breaks, for requests
that are safe to repeat. Canceling the task ends the wait.

Examples: [`ask`](../examples/ask/main.zig) (a streamed answer, as Markdown),
[`oauth`](../examples/oauth/main.zig).

## A client of an API you have the description of

An OpenAPI or Swagger document or `.proto` files are enough for a program with a command for each
operation:

```sh
termancy cli init shop --from openapi.yaml
cd shop
zig build run -- items list --limit 5 -o json     # SHOP_TOKEN has the credentials, if any
```

What the description does not say goes into `src/client.zig`, which is yours and is called
before each request. Here, a token under a name that users have already:

```zig
pub fn configure(ctx: *cli.Context, client: *sys.http.Client) !void {
    client.timeout = .fromSeconds(10);
    if (ctx.environ.get("ACME_TOKEN")) |token|
        client.auth = try ctx.arena.dupe(sys.http.Client.Auth, &.{.{ .token = token }});
}
```

If the API has users who log in with OAuth or OpenID Connect, `shop login` is there already, and
wants only the program's client ID
([more](termancy.md#logging-in-to-the-api)).

A program that you have gets the commands the same way, at its root or in a group, all of them or
some:

```sh
termancy cli generate --from openapi.yaml --group api --include items --include orders
```

A command of your own goes beside the API's, and may use its types from `src/api/types.zig`:

```sh
termancy cli add report --summary "What sold this week"
```

When the API changes, write its commands again; nothing of yours is touched, and a file in
`src/api/` that was edited is not replaced unless you say `--force`:

```sh
termancy cli generate                             # or --from another-version.yaml
git diff src/api
```

More: [a program from a web API](termancy.md#a-program-from-a-web-api).

## Keeping data between runs

```zig
const Note = struct { text: []const u8, done: bool = false };
const notes_file = "notes.json";

/// The app's store: `~/.local/share/notes` on Linux, and what macOS and Windows have for it.
fn openNotes(ctx: *cli.Context) !sys.files.Store {
    const dir = try sys.dirs.nativePath(ctx.arena, ctx.environ, .data, "notes");
    return .open(ctx.io, .cwd(), dir);
}

fn add(ctx: *cli.Context, args: AddArgs) !void {
    const store = try openNotes(ctx);
    defer store.close(ctx.io);
    try ctx.lock("notes", .{ .wait = true }); // two adds at once would lose one
    const text = try store.read(ctx.io, ctx.arena, notes_file, .limited(16 << 20)) orelse "[]";
    const old = try std.json.parseFromSliceLeaky([]const Note, ctx.arena, text, .{});
    const all = try std.mem.concat(ctx.arena, Note, &.{ old, &.{.{ .text = args.text }} });
    const json = try std.json.Stringify.valueAlloc(ctx.arena, all, .{ .whitespace = .indent_2 });
    try store.write(ctx.io, notes_file, json);
}
```

- `sys.dirs` has `.config`, `.data`, `.cache`, `.state`, and `.runtime` for an app's name.
- `sys.files.Store` keeps files that only the user can read, each written whole or not at all.
- In tests, point the directories elsewhere: `.env = &.{.{ "HOME", dir }, .{ "XDG_DATA_HOME", dir }}`
  in `cli.testing.run`'s options (`USERPROFILE` and `LOCALAPPDATA` on Windows).

Example: [`kv`](../examples/kv/main.zig).

## Shipping your app

With your repository on GitHub, a release is a tag with these files:

```sh
termancy release keygen ~/.config/brew/release.key  # once; prints the public key. Back the file up
for target in x86_64-linux-musl aarch64-macos x86_64-windows; do
  zig build -Dtarget=$target -Doptimize=ReleaseSafe --prefix out/$target
done
mkdir dist
tar -czf dist/brew-linux-x86_64.tar.gz -C out/x86_64-linux-musl/bin brew
tar -czf dist/brew-macos-aarch64.tar.gz -C out/aarch64-macos/bin brew
(cd out/x86_64-windows/bin && zip ../../../dist/brew-windows-x86_64.zip brew.exe)
(cd dist && sha256sum * > SHA256SUMS)
for file in dist/*.tar.gz dist/*.zip; do termancy release sign --key ~/.config/brew/release.key "$file"; done
termancy release manifest -f homebrew --name brew --version 1.3.0 --sums dist/SHA256SUMS \
  --url https://github.com/acme/brew/releases/download/v1.3.0 --description "Brews coffee" \
  --homepage https://github.com/acme/brew --license MIT --publisher acme > dist/brew.rb
gh release create v1.3.0 dist/*
```

Name the archives `<app>-<os>-<cpu>`, as above, and `brew update` finds the right one:

```zig
/// Of `termancy release keygen`: a release not signed with its other half is refused.
const public_key: [32]u8 = key: {
    var key: [32]u8 = undefined;
    std.base64.standard.Decoder.decode(&key, "Km3RAUtsq/6Nw0K18QyRO/69uUdhz4ezAf3SmC0PPhU=") catch unreachable;
    break :key key;
};

const releases: sys.update.Options = .{
    .source = .{ .owner = "acme", .repo = "brew" },
    .current = sys.Version.parse(version) catch unreachable,
    .public_key = public_key,
};

fn update(ctx: *cli.Context) !void {
    var client: std.http.Client = .{ .allocator = ctx.gpa, .io = ctx.io }; // or a `sys.Proxy`'s io
    defer client.deinit();
    var http: sys.update.HttpTransport = .{ .client = &client, .timeout = .fromSeconds(600) };
    const plan = switch (try sys.update.check(ctx.arena, http.transport(), releases)) {
        .up_to_date => return ctx.out.print("brew {s} is the latest\n", .{version}),
        .available => |plan| plan,
    };
    try ctx.confirm("Update to {f}?", .{plan.latest});
    const exe = try sys.exe.pathAlloc(ctx.io, ctx.arena);
    _ = try sys.update.apply(ctx.gpa, ctx.io, http.transport(), plan, releases, .cwd(), exe);
    try ctx.out.print("updated to {f}\n", .{plan.latest});
}
```

`termancy release package` makes a `.deb` and an `.rpm`, and `release diff` patches from the version
before ([distribution](sys/distribution.md)). termancy's own
[`release.yml`](../.github/workflows/release.yml) does all of it in GitHub Actions.

## Telling users a new version is out

An app on `cli` and `sys` prints "brew 1.3.0 is available (this is 1.2.0); run `brew
update`" after a command, at most one lookup a day, never waiting for it:

```zig
pub fn main(init: std.process.Init) u8 {
    var proxy: sys.Proxy = undefined;
    proxy.init(init.gpa, init.io, init.environ_map) catch return app.run(init); // no lookup
    defer proxy.deinit();
    var client: std.http.Client = .{ .allocator = init.gpa, .io = proxy.io() };
    defer client.deinit();
    var http: sys.update.HttpTransport = .{ .client = &client, .timeout = .fromSeconds(10) };
    var notice: sys.update_notice.Notice = undefined;
    const interactive = std.Io.File.stderr().isTty(init.io) catch false;
    notice.start(init.io, init.gpa, init.environ_map, interactive, http.transport(), .{
        .app = "brew",
        .current = comptime sys.Version.parse(version) catch unreachable,
        .source = .{ .owner = "acme", .repo = "brew" },
        .command = "brew update",
    });
    var buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
    defer notice.finish(&stderr.interface);
    return app.run(init);
}
```

- the lookup (`sys.update.latest`) runs while the command does, when the last one is a
  day old (`interval`); a command that ends first waits for it at most half a
  second (`wait`);
- the line shows what an earlier lookup found, cached in `update-check` in the app's state
  directory;
- where a package manager owns the executable, the line names its command (`apt install
  --only-upgrade brew`) in place of `command`, as `sys.update` would refuse to replace it;
- nothing runs off a terminal, in CI, or with `BREW_NO_UPDATE_NOTICE` or
  `NO_UPDATE_NOTIFIER` set; give users a config setting too, as `termancy` does
  (`update.notice = false`).

## Fast completion of slow values

A `.complete` function runs at every Tab. When its values take a request or a slow command,
keep them in a `sys.Cache`, and let the shell have the last ones while new ones are fetched:

```zig
/// Every formula's name, for `.complete = .from(completeFormula)`.
fn completeFormula(ctx: *cli.Context, _: []const u8) ![]const cli.Candidate {
    var cache = try openCache(ctx);
    defer cache.close(ctx.io);
    const found = try cache.get(ctx.io, ctx.arena, "formulae", .{
        .fresh_for = .fromSeconds(60),
        .stale_for = .fromSeconds(24 * 60 * 60),
    });
    if (found) |entry| if (entry.refresh) {
        // Not waited for: this Tab offers the old names, a later one the new.
        const self = try sys.exe.pathAlloc(ctx.io, ctx.arena);
        _ = sys.daemon.detach(ctx.arena, ctx.io, &.{ self, "refresh-cache" }, .{}) catch {};
    };
    const names = if (found) |entry| entry.value else try refresh(ctx, cache);
    var out: std.ArrayList(cli.Candidate) = .empty;
    var lines = std.mem.tokenizeScalar(u8, names, '\n');
    while (lines.next()) |name| try out.append(ctx.arena, .{ .value = name });
    return out.items;
}

/// What the hidden command `refresh-cache` runs, too.
fn refresh(ctx: *cli.Context, cache: sys.Cache) ![]const u8 {
    const names = try listFormulae(ctx); // slow
    cache.put(ctx.io, ctx.gpa, "formulae", names) catch {}; // the next Tab asks again
    return names;
}

fn openCache(ctx: *cli.Context) !sys.Cache {
    const base = try sys.dirs.nativePath(ctx.arena, ctx.environ, .cache, "brew");
    const path = try std.fs.path.join(ctx.arena, &.{ base, "values" });
    return .open(ctx.io, .cwd(), path, .{});
}
```

- `Entry.refresh` is true for one caller at a time, so ten Tabs start one refresh;
- put what the values depend on into the key (`"branches " ++ repository`);
- a completer that fails completes nothing, and shows nothing at the prompt.

## A log that does not grow forever

```zig
var buffer: [4096]u8 = undefined; // longer than the longest line
var file = try sys.RotatingFile.open(io, state_dir, "app.log", &buffer, .{
    .max_bytes = 10 << 20,
    .every = .fromSeconds(24 * 60 * 60), // and at the first record of each day (UTC)
    .keep = 7,
});
defer file.close();
const logger: sys.log.Logger = .{ .writer = &file.interface, .clock = .{ .io = io } };
```

A service set up with `sys.service` does the same with `sys.service.logPath`, and leaves
`Service.log_path` null: the service manager would hold that file open, and nothing could
rotate it. What the program writes to its standard error, a panic say, then goes to the
journal on Linux and nowhere on macOS and Windows.

## Traces, metrics, and logs in an OpenTelemetry collector

```zig
const config = try sys.otlp.Config.fromEnviron(arena, environ, .traces, "my-app");
var exporter: sys.otlp.Exporter = .init(gpa, config);
defer exporter.deinit();

// A part of the trace of whoever started the program (`TRACEPARENT`), if any.
const span: sys.otlp.Span = .begin(io, "build", .fromEnviron(environ));
for (files) |file| {
    var part: sys.otlp.Span = .begin(io, "compile", span.context);
    part.attributes = &.{.{ .key = "file", .value = .{ .string = file } }};
    compile(file) catch |err| {
        part.failure = @errorName(err);
    };
    exporter.end(io, part);
}
exporter.end(io, span);

exporter.flush(&client, .fromSeconds(5)) catch {}; // a dead collector costs 5 seconds at most
```

Without `OTEL_EXPORTER_OTLP_ENDPOINT` (such as `http://localhost:4318`) `config` is null, and
all of this does nothing. With it, spans are kept in memory (up to `max_bytes`) until `flush`,
the only call that sends. Within its timeout it tries again, with growing waits
(`exporter.retry`, as `sys.retry` takes), when the collector cannot be reached or is busy (429,
502, 503, and 504), and no sooner than its `Retry-After` says. What was not sent by then is kept
for the next `flush`, so a service that calls it now and then loses nothing to a short outage;
in a long one the oldest spans make room for new ones. `exporter.dropped` counts those, and
those of a batch the collector refused, which is not sent again.

To see the spans without a collector, run the program under
[`termancy trace`](termancy.md#trace-where-a-run-spent-its-time).

Metrics are added up in the program, and `flush` sends what they have come to:

```zig
const files_read: sys.otlp.Metrics.Metric = .{ .name = "files.read", .kind = .counter };
const compile_time: sys.otlp.Metrics.Metric = .{
    .name = "compile.time",
    .kind = .histogram,
    .unit = "ms",
    .bounds = &.{ 10, 100, 1000 }, // upper bounds; the default is the SDKs'
};

var metrics: sys.otlp.Metrics = .init(gpa, try .fromEnviron(arena, environ, .metrics, "my-app"));
defer metrics.deinit();
metrics.record(io, files_read, 1, &.{.{ .key = "kind", .value = .{ .string = "zig" } }});
metrics.record(io, compile_time, 12.5, &.{});
metrics.flush(&client, .fromSeconds(5)) catch {};
```

A `counter` only grows, an `up_down_counter` also takes negative numbers, and a `gauge` is the
last value recorded. `record` may be called from several threads. Each metric keeps a series
for each set of attributes, at most 2000 of them; what comes with others is added up in one that
has the attribute `otel.metric.overflow`. The totals are since the program began (cumulative),
so a `flush` that fails loses nothing: the next one sends the newer totals.

Logs are the lines of a `sys.log.Logger` that writes `.json` to a `LogSink`:

```zig
var logs: sys.otlp.Exporter = .init(gpa, try .fromEnviron(arena, environ, .logs, "my-app"));
defer logs.deinit();
var sink: sys.otlp.LogSink = .init(&logs, io, span.context); // null: of no span
defer sink.deinit();
sink.next = &file.interface; // and in a file too, if wanted
const logger: sys.log.Logger = .{ .writer = &sink.interface, .format = .json };
logger.warn("slow", .{ .ms = 512 });
logs.flush(&client, .fromSeconds(5)) catch {};
```

A record has what the line has, with secrets redacted as the logger redacts them, and the trace
and span ids of `sink.context`. A program that uses one of the three has no code of the others.

Of the variables OpenTelemetry defines, those for the protocol, compression, timeouts,
certificates, sampling, and the temporality of metrics are not read: it is always JSON over
HTTP, not compressed, and cumulative.

## A REPL with history and completion

`cli.repl.run(app, env, options)` runs a command tree as a shell: at a terminal, a line
editor with history (up and down, ctrl+r to search, suggestions from the history) and tab
completion from the same tree the shell scripts complete from; piped, it reads a script.
`history_path` keeps the history between runs:

```zig
const status = cli.repl.run(app, env, .{ .prompt = "app> ", .history_path = path });
```

A command group can also offer a shell on its subcommands (`.repl = true`). Example:
[`kv`](../examples/kv/main.zig) (`kv shell`); the `shell` component is an editor to replace
the default one with (`read_line`).

## Layered configuration with an environment prefix

`cfg.Config` layers defaults, files, the environment, and flags, then decodes the result
into a struct:

```zig
config.useEnv(environ);
try config.useEnvPrefix("APP"); // APP_SERVER_PORT=9000 sets server.port
const settings = try config.decode(app, .{}, &diag);
```

`findFile` looks for a file by name in a list of directories, in any format, and `loadFile`
loads it. Examples: [`server-config`](../examples/server-config/main.zig) (each value's
origin), [`conf-d`](../examples/conf-d) (a directory merged across formats),
[`settings`](../examples/settings/main.zig) (profiles, secrets, edits); [cfg.md](cfg.md).

## INI with repeated keys, in any case

INI has no lists, so tools such as git and systemd repeat a key. `Config.useIni`
says how a load reads INI: `.repeated = .list` keeps every value of a repeated key, in
order, as a list (the default keeps the last). `Config.useCaseInsensitiveKeys()` makes keys
compare without regard to ASCII case, as viper does, for every source loaded before or
after it. INI is the exception: its names are folded as it is read, so `[Build]` and
`[build]` add to one list only in INI loaded after the call. Call it first:

```zig
config.useIni(.{ .repeated = .list });
config.useCaseInsensitiveKeys(); // before loading the INI files
```

A key given once stays a string, which a list field still decodes by splitting it on
commas.

## KDL and HCL configuration

`.kdl` and `.hcl` files load like any other format (`cfg.Format.fromPath` picks by
extension). KDL 2.0 reads in full and writes back; HCL reads its native syntax without
evaluating anything (a `${...}` template is kept as text; `var.x` or `1 + 2` is an error),
and is not written whole. `termancy cfg set` and `cfg.edit` change both in place, keeping
their comments; in HCL, only attributes with literal values. In KDL a node with
neither properties nor children is its arguments, and a repeated node name is an array; in
HCL, a block is the table at its type and labels (`resource "aws_s3_bucket" "logs" {}` is
`resource.aws_s3_bucket.logs`). The details are at the top of `src/cfg/kdl.zig` and
`src/cfg/hcl.zig`.

## snake_case flags and aliases

Flags are kebab case by default (`dry_run` is `--dry-run`); `.naming = .preserve` in the
options of `cli.flags` keeps the field names (`--dry_run`, negated as `--no_dry_run`; `--no-`
works too). A flag's `.aliases` adds other names, for renames that keep scripts working:

```zig
const flags = cli.flags(Flags, field.none, .{ .naming = .preserve, .fields = .{
    .rerun = .{ .aliases = &.{"nocache_test_results"} },
} });
```

Commands take `.aliases` too (`.{ .name = "remove", .aliases = &.{"rm"} }`). Example:
[`git-style`](../examples/git-style/main.zig); every spelling option is in [cli.md](cli.md).

## Large command trees

A command tree is built at compile time. `cli.command` raises the compile-time branch quota
itself (to a million for the whole tree), so a tree of many commands builds without an
`@setEvalBranchQuota` of yours. Subtrees can be nested inline, as in
[`git-style`](../examples/git-style/main.zig), or declared as their own `const`s and listed
in `.subcommands`, which keeps a big tree readable.

## Testing a CLI

`cli.testing.run` runs the application in a test, with in-memory output, a chosen
environment, and its exit status:

```zig
test "serve uses PORT" {
    const app: cli.App = .{ .root = &root };
    const result = try cli.testing.run(app, &.{"serve"}, .{
        .env = &.{.{ "PORT", "9" }},
    });
    defer result.deinit();
    try result.expect(0, "listening on 9\n", "");
}
```

Write output through `ctx.out` and `ctx.err`. Under `zig build`, a test's file descriptor 1
is the build runner's protocol pipe, and bytes written there directly hang the build; `run`
points it at a file meanwhile and fails with `error.WroteToStdout` instead. Example: the
tests at the end of [`git-style`](../examples/git-style/main.zig).

## Testing an app in a real terminal

`cli.testing.Terminal` (also `tui.testing.Terminal`) starts the built program in a terminal of its
own, types to it, and checks what the screen shows and how it ends. For questions, Ctrl-C, full
screens, and all that `main` does; on Linux, macOS, and Windows, and for a program in any language:

```zig
const std = @import("std");
const cli = @import("cli");
const built = @import("built");

const Terminal = cli.testing.Terminal;

test "deploy asks what it was not told" {
    const app: *Terminal = try .start(&.{ built.deploy, "run", "--version", "1.4.0" }, .{});
    defer app.deinit();
    try app.waitFor("Which service?");
    try app.typeText("api");
    try app.press("enter");
    try app.waitFor("Where to?");
    try app.press("enter");
    try app.waitFor("api 1.4.0 is live on staging");
    try app.expectExit(0);
}
```

In `build.zig`, tell the test where the program is, which also builds it first:

```zig
const built = b.addOptions();
built.addOptionPath("deploy", exe.getEmittedBin());
const terminal_tests = b.addTest(.{ .root_module = b.createModule(.{
    .root_source_file = b.path("test/terminal.zig"),
    .target = b.graph.host,
}) });
terminal_tests.root_module.addOptions("built", built);
terminal_tests.root_module.addImport("cli", termancy.module("cli"));
const run_terminal_tests = b.addRunArtifact(terminal_tests);
run_terminal_tests.setCwd(b.path("."));
test_step.dependOn(&run_terminal_tests.step);
```

- **No sleeps:** `waitFor`, `waitGone`, `expectScreen`, `expectScreenGolden`, and `expectExit` wait
  until they hold, 30 seconds at most (`Options.timeout`). One that fails prints the screen.
- **Wait for what a program shows before you type:** until it reads keys, they are only a line of
  text to it.
- **Also:** `paste`, `mouse`, `resize`, and in the options the environment (without `HOME` and `CI`
  unless you give them), the working directory, and the size.

Example: [`test/terminal.zig`](../test/terminal.zig), which drives [`deploy`](../examples/deploy/main.zig)
and [`monitor`](../examples/monitor/main.zig). What needs no terminal is quicker in memory:
`cli.testing.run` and `tui.testing.Driver`.

## A TUI served over SSH

`sys.ssh.Server` accepts sessions (by public key, or anyone for a demo), and
`tui.runSession` runs a `tui` program over each session instead of a terminal, resizes
included. Example: [`lobby`](../examples/lobby/main.zig) (`lobby serve --anyone`, then
`ssh -p 2323 ada@localhost`), which also serves the same program to a browser
(`sys.web.Server`).

## Big tables you can filter

The `table` component draws only the rows on screen, so a frame costs the same for a
million rows as for ten, except for sizing columns, which reads every row: set
`Column.width`, or `fit = .shown` to size them from the rows on screen.
`table.filterRows(gpa, query)` narrows the rows to those with a cell containing `query`
(ignoring ASCII case), keeping the highlighted row when it still matches; `freeFilter`
frees what it keeps. The tests at the end of `src/cmd/tui/registry/table.zig` use both.

## Split panes, tabs, and a help line

- `split`: panes side by side or stacked, each in a titled border, tab and shift+tab moving
  the focus. The model draws each pane's content and hands the texts to `split.view`;
  `split.inner(i)` is the room inside pane `i`. Leave `reserved` rows for a tab row or a
  help line.
- `tabs`: a row of titles, one active; without `contents`, only the row is drawn and the
  model draws the content.
- `help`: one line of the main keys from a `tui.Keymap`, or every key after `?`. Declaring
  the bindings once in the keymap both matches keys in `update` and lists them.

Example: [`monitor`](../examples/monitor/main.zig) (tabs, a table, a keymap listed in the
view); for a split, the tests at the end of `src/cmd/tui/registry/split.zig`.

## Keys that differ from tab to tab

One keymap for each tab, made of its own bindings and the shared ones. `match` and `writeHelp`
then agree: a key that does nothing here is not listed, and does nothing.

```zig
const Action = enum { quit, refresh, remove };
const Keys = tui.Keymap(Action);

const everywhere = [_]Keys.Binding{
    .{ .keys = &.{ "q", "ctrl+c" }, .action = .quit, .help = "quit", .label = "q" },
};
/// The keys of each tab, before those that work on all of them.
const keys_of = [_]Keys{
    .{ .bindings = &([_]Keys.Binding{
        .{ .keys = &.{"r"}, .action = .refresh, .help = "refresh" },
    } ++ everywhere) },
    .{ .bindings = &([_]Keys.Binding{
        .{ .keys = &.{"d"}, .action = .remove, .help = "delete" },
    } ++ everywhere) },
};

const App = struct {
    tabs: Tabs = .{ .titles = &.{ "Status", "Files" } },
    removed: u32 = 0,
    width: u16 = 80,

    pub fn update(m: *App, msg: tui.Msg) tui.Cmd {
        if (msg == .resize) m.width = msg.resize.width;
        if (msg == .key) if (keys_of[m.tabs.active].match(msg.key)) |action| switch (action) {
            .quit => return .quit,
            .refresh => return .none, // ask for it again
            .remove => m.removed += 1,
        };
        return m.tabs.update(msg);
    }

    pub fn view(m: *const App, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try m.tabs.view(w);
        try w.writeByte('\n');
        try keys_of[m.tabs.active].writeHelp(w, .{ .width = m.width });
    }
};
```

- For one binding that comes and goes, set its `enabled`, which `match` and the help both heed.
- The screens of a `tui.Stack` have a keymap each: `stack.writeHelp` lists the top one's.

## A list with a preview

A model made of components: it passes each message to the ones it is for, gives them the room they
have, and draws them into its own view.

```zig
const Files = struct {
    names: []const []const u8,
    texts: []const []const u8,
    split: Split = .{
        .panes = &.{ .{ .title = "Files", .size = .{ .length = 24 } }, .{ .title = "Text" } },
        .reserved = 1, // the help line below
    },
    list: List,
    preview: Viewport,

    pub fn init(names: []const []const u8, texts: []const []const u8) Files {
        const list: List = .{ .items = names };
        return .{ .names = names, .texts = texts, .list = list, .preview = .{ .content = texts[0] } };
    }

    pub fn update(m: *Files, msg: tui.Msg) tui.Cmd {
        if (msg == .key and msg.key.matches("q")) return .quit;
        const cmd = m.split.update(msg); // tab, a click, a dragged border, the new size
        if (msg == .key) {
            // Keys go to the pane that has the focus.
            _ = if (m.split.focused == 0) m.list.update(msg) else m.preview.update(msg);
        }
        m.fit();
        const text = m.texts[m.list.cursor];
        if (text.ptr != m.preview.content.ptr) {
            m.preview.content = text;
            m.preview.offset = 0;
        }
        return cmd;
    }

    /// Gives each component the room inside its pane.
    fn fit(m: *Files) void {
        const left = m.split.inner(0);
        const right = m.split.inner(1);
        m.list.width = left.width;
        m.list.height = left.height;
        m.preview.width = right.width;
        m.preview.height = right.height;
    }

    pub fn view(m: *const Files, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buffers: [2][16 << 10]u8 = undefined; // each pane's text, before it is laid out
        var left: std.Io.Writer = .fixed(&buffers[0]);
        var right: std.Io.Writer = .fixed(&buffers[1]);
        m.list.view(&left) catch {}; // too long for the buffer: cut there
        m.preview.view(&right) catch {};
        try m.split.view(w, &.{ left.buffered(), right.buffered() });
        try w.writeAll("\ntab: other pane  q: quit");
    }
};
```

- A message is a `union(enum)`: `.key`, `.mouse`, `.paste`, `.focus`, `.resize`, `.report`, `.tick`
  (a timer), `.resumed`, and `.app` (your own, with `tui.Message(App)`).
- A component that draws a cursor or runs on ticks also needs those: pass `.tick` on, and return
  its `tui.Cmd` when it is not `.none`. One with a `start` (a `form`) needs it called from the
  model's own `pub fn start(m: *Files) tui.Cmd`.
- Run it full screen: `tui.run(gpa, io, &files, .{ .environ = environ, .program = .{ .alt_screen =
  true } })`.

Drive it in a test with `tui.testing.Driver(Files)`: `driver.press("down")` takes a key's name,
`driver.typeText("ada")` text.

## A question over the screen

A modal is a component drawn over the view, which has the keys while it is there:

```zig
const Trash = struct {
    list: List = .{ .items = &.{ "old.txt", "draft.txt" } },
    sure: ?Confirm = null,
    deleted: ?usize = null,
    size: tui.Size = .{ .width = 80, .height = 24 },

    pub fn update(m: *Trash, msg: tui.Msg) tui.Cmd {
        if (msg == .resize) m.size = msg.resize;
        if (m.sure) |*sure| switch (msg) {
            .key => {
                _ = sure.update(msg); // its `.quit` ends the question, not the program
                if (sure.status == .active) return .none;
                if (sure.status == .submitted and sure.value) m.deleted = m.list.cursor;
                m.sure = null;
                return .none;
            },
            .mouse => return .none, // what is beside the question cannot be clicked
            else => {},
        };
        if (msg == .key and msg.key.matches("q")) return .quit;
        if (msg == .key and msg.key.matches("d")) {
            m.sure = .{ .prompt = "Delete it?", .value = false };
            return .none;
        }
        return m.list.update(msg);
    }

    pub fn view(m: *const Trash, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const sure = m.sure orelse return m.list.view(w);
        var buffers: [3][16 << 10]u8 = undefined;
        var under: std.Io.Writer = .fixed(&buffers[0]);
        var question: std.Io.Writer = .fixed(&buffers[1]);
        var box: std.Io.Writer = .fixed(&buffers[2]);
        try m.list.view(&under);
        try sure.view(&question);
        const frame: tui.Style = .{ .border = .rounded, .padding = .symmetric(1, 2) };
        try frame.paint(&box, question.buffered());
        const room: tui.layout.Size = .{ .width = m.size.width, .height = m.size.height };
        try tui.layout.overlayCenter(w, under.buffered(), box.buffered(), room);
    }
};
```

- `overlayCenter` centers the box on the screen, so the program is a full-screen one; `overlay`
  puts it at a column and row instead.
- A question on a screen of its own is less to write: see the next recipe.

## Several screens

A menu that opens a form that asks to be sure is a `tui.Stack` of screens:

- the screens are a `union(enum)` of models, components as they are among them;
- a screen that opens others takes the stack in its `update(screen, msg, stack)` and calls
  `stack.push(.{ .delete = .{ ... } })`; the new one has the keys and the terminal until it
  quits;
- `returned(screen, ended, stack)` is given the screen that ended, to read its answer from;
- jobs and timers end with the screen that started them, and never reach another.

Example: [`trips`](../examples/trips/main.zig).

## Searching as the user types

Wait for a pause, search in the background, and show only the last answer:

- `Cmd.after(id, delay)` on each key: the timer starts over, and its `.tick` comes once the
  typing stops;
- `Cmd.workLatest(id, arg)` on that tick: the search still running is canceled, and nothing
  of it arrives; `Cmd.cancel(id)` stops it with nothing in its place;
- a job cannot see the model, so give it the text in memory it owns: a copy it frees, or
  `Model.unstarted` does if it was canceled before it began.

The `combobox` component does all of it, given a `work` function. Example:
[`trips`](../examples/trips/main.zig).

## Accessible prompts

With `ACCESSIBLE` set to a true value, prompts become plain lines for screen readers:
numbered choices, a typed answer, nothing redrawn or colored. `tui.plain.wanted(environ)`
says whether it is set, and `tui.plain.Lines` asks that way. The `prompts` component
switches by itself (its `accessible`, or `ACCESSIBLE` when that is null), as `termancy ui`
does; a `form` asks plainly with `form.askPlainly(&lines)` in place of the program. Example: [`deploy`](../examples/deploy/main.zig) asks through
`prompts`; try it with `ACCESSIBLE=1`.

## Checking a screen in tests

`term.vt.Screen` is a terminal emulator: write bytes to it and read back what a terminal
would show. `Screen.text(gpa)` returns the scrollback and the screen as text, in memory
the caller frees. `tui.testing.Driver` draws a program on one, so a test can check the
screen after keys and time:

```zig
var driver: tui.testing.Driver(Counter) = try .init(std.testing.allocator, .{}, .{});
defer driver.deinit();
try driver.press("up");
const shown = try driver.screenText(std.testing.allocator);
defer std.testing.allocator.free(shown);
try std.testing.expect(std.mem.indexOf(u8, shown, "count: 1") != null);
```

`expectScreenGolden` compares it with a file instead (`TERMANCY_UPDATE_GOLDEN=1` rewrites
it, and prints a diff; see [Snapshots](development.md#snapshots)). Example: the tests in [`lobby`](../examples/lobby/main.zig) and
[`monitor`](../examples/monitor/main.zig).
