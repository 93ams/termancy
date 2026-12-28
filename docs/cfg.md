# `cfg`

Layered configuration: TOML, YAML, JSON, ZON, dotenv, INI, KDL, HCL, property lists; defaults, files, profiles, environment,
flags, overrides; decoding into structs; provenance. The role [viper] plays in Go.

[viper]: https://github.com/spf13/viper

- [Value model](#value-model)
- [Formats](#formats)
- [Layers](#layers)
- [Sources](#sources)
- [Reading](#reading)
- [Validation and errors](#validation-and-errors)
- [Writing and editing](#writing-and-editing)
- [Secrets](#secrets)

## Value model

One dynamic tree (`cfg.Value`: null, bool, int, float, string, date-time, array, ordered table)
addressed by dotted paths: `servers.0.host`, `a."dotted.key"`. A date-time (`.datetime`) holds
the text of a TOML offset date-time, local date-time, local date, or local time; only TOML
reads one, and the other formats write it as text, which they read back as a string.

## Formats

All read, with errors at line and column (CSV at its line), all but HCL written, and
all [edited in place](#writing-and-editing):

| | |
|---|---|
| JSON | full; also streamed from a reader (`json.parseReader`, `Config.loadReader`) |
| JSON with comments | `.jsonc`, `.json5`: `//` and `/* */` comments, trailing commas; written as JSON. Only those two relaxations: JSON5's single quotes, unquoted keys, and hex numbers are syntax errors. `tsconfig.json` and VS Code's `settings.json` are this format under a `.json` name, which stays strict: read them with `Format.jsonc` or `convert --from jsonc` |
| TOML | 1.0; date-times keep their text, decode into `cfg.DateTime` or text, and are written back bare; strings are always written quoted |
| YAML | the configuration subset: block and flow collections, quoted, plain, and block scalars over several lines, indentation indicators, comments; anchors and aliases with `parseWith(.{ .aliases = true })`, under a node budget; tags and multiple documents are rejected rather than misread; read from a reader a top-level entry at a time (`yaml.parseReader`, `Config.loadReader`) |
| ZON | everything `@import` of a `.zon` file accepts, parsed by the compiler's own front end; writes zig-fmt output |
| dotenv | `export`, quotes, escapes, `$VAR` / `${VAR}` / `${VAR:-default}`; `A__B` nests as `a.b` |
| INI | `.ini`, `.cfg`, `.conf`: `[section.sub]` headers, `key = value` or `key: value`, `;` and `#` comments; values are text. A repeated key keeps its last value, or every value as a list with `config.useIni(.{ .repeated = .list })`; `useCaseInsensitiveKeys`, called before the INI is loaded, makes `[Build]` and `[build]` one section |
| KDL | 2.0.0, `.kdl`: every string, number, keyword, and comment form; type annotations are dropped. A node without properties or children is its arguments (one: that value; several: an array; none: `true`); a node with them is a table of properties then children, and its arguments, which must be strings, name nested tables (`bind "Ctrl a" { quit }` is `bind."Ctrl a".quit`); a name repeated in one table is an array of the nodes. Written back as nodes and children blocks; an array needs two or more elements, and one inside an array two or more scalars, or it cannot be written |
| HCL | `.hcl`, edited in place but not written whole (a tree does not say which tables are blocks): HCL 2's native syntax without expressions. Attributes, blocks with labels (`resource "aws_s3_bucket" "logs" { ... }` is the table `resource.aws_s3_bucket.logs`; blocks repeated at one type and labels are an array), `#`, `//`, `/* */` comments; numbers, `true`, `false`, `null`, quoted strings with escapes, heredocs (`<<EOT`, `<<-EOT`), lists, objects. `${...}` and `%{...}` inside strings stay as text; any other expression (`var.x`, `f(x)`, `1 + 2`) is a syntax error. An attribute set twice is an error. `.tf` is not registered: Terraform files are mostly expressions |
| CSV, TSV | `.csv`, `.tsv`: RFC 4180 quoting (`"a, b"`, `""` for a quote, line breaks in quotes). The header's names key an array of tables, its fields text; `cfg.csv.parseWith` takes another separator, no header (an array of arrays), and `.infer` to type fields as `cfg.infer` does. Written with a header of every row's keys. A document is an array, so `convert` and `Format` read it, not a `Config` |
| Property list | `.plist`, Apple's XML: `dict`, `array`, `string`, `integer`, `real`, `true`, `false`, `date` (a date-time), `data` (its base64 text, as a string); comments, CDATA, and the five XML entities and character references. Written as Apple writes it; null cannot be. Binary property lists are not read |

## Layers

Highest first:

| layer | set by |
|---|---|
| override | `set` |
| flag | `bindFlags` (skips flags that are not settings) |
| env | `useEnvPrefix("APP")` (`APP_SERVER_PORT`), `bindEnv` |
| profile | `useProfile`: the `profiles.<name>` table |
| file | `loadFile` and the other [sources](#sources), merged in order |
| default | the struct's own defaults; `setDefault`, `setDefaults` |

Tables merge deeply; anything else replaces. A choice is the exception: a layer naming
another variant replaces the lower one's (`--storage-s3-bucket` over `[storage.disk]`). `setMerge(key, .append)` (or a key's
`.merge = .append`, [below](#reading)) makes lists accumulate across sources instead.
`explain(key)` names the layer and the file, variable, or flag behind a value.

A profile can build on others: `inherits = "base"`, or a list (`inherits = ["base",
"loud"]`) applied in order, each with its own parents first and each profile once, then the
profile itself. `inherits` is not a setting, so a profile cannot hold a key of that name.
`checkProfiles(&diag)` fails with `error.BadProfile` when a parent does not exist (with a
suggestion) or profiles inherit in a cycle; the rest of the chain still applies.
`explain` names the profile a value came from (`Origin.profile`, written `profile base
(app.toml)`), and `profileChainOf(arena, name)` lists the chain.

```toml
[profiles.base]
log = "info"
[profiles.prod]
inherits = "base"
host = "prod.example.com"
```

The struct's own defaults are the defaults. `Config.initFor(Settings, gpa)` makes a
configuration for a settings type: it knows the type's keys, secrets, variables, merges,
and defaults from the start, so `get`, `keys`, `write`, and `explain` show the defaults
before any `decode`. `Config.init(gpa)` makes one without a type (for reading any file);
`decode` registers its type then, and `register(X)` does it earlier; a flag bound before
then is kept or dropped, and keyed, once the type says which flags are settings. `setDefaults` is for other defaults, which can
be checked at compile time: a field the struct doesn't have, or a value of the wrong type,
is a compile error.

```zig
const defaults: Settings = @import("defaults.zon");
try config.setDefaults(Settings, defaults);
```

## Sources

| | |
|---|---|
| `loadFile` | one file |
| `loadVariants` | a file, then each of its variants that exists over it: `app.production.toml` and `app.local.toml`, or `.env.local` |
| `loadDir` | a `conf.d` directory in name order |
| `loadText`, `loadReader` | text already in hand, or a reader |
| `loadFrom` | a `cfg.Config.Source` (a small vtable, so remote stores live in their own modules) |
| `cfg.http.Remote` | a document at a URL, as a `Source`: `loadFrom(io, remote.source(), &diag)` |
| `loadAppFile(io, "app", .{ .path, .env }, &diag)` | the `--config` path, the file a variable names, or `config.toml` in the user's configuration directory ([below](#the-apps-own-file)) |

### The app's own file

```zig
config.useEnv(ctx.environ); // first: the directory is found from it
var diag: cfg.Diagnostic = .{};
const file = config.loadAppFile(ctx.io, "app", .{ .path = flags.config }, &diag) catch |err|
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError => ctx.configError("{f}", .{diag}),
        else => ctx.configError("cannot load the configuration: {t}", .{err}),
    };
if (!file.found and flags.config != null)
    return ctx.configError("{s} does not exist", .{file.path});
```

A file that does not exist is not an error, the one from `--config` included: ask `found` where it
should be. `path` is where one would go. Only `error.SyntaxError` fills the diagnostic, here and
in `loadFile`; name the file yourself for the others.

Finding files:

- `findFile` searches directories (with `$VAR` and `~`) for
  `<name>.{toml,yaml,yml,json,zon,env}`; `findFile(.{ .upward = true })` searches the working
  directory and its parents, as git and cosmiconfig do.
- `sys.remote.get` fetches a file over HTTP with an ETag cache that serves the last copy
  offline; `loadText` it, as `termancy cfg -c https://...` does.

Opt-ins:

- `useIncludes("include")`: files include others, relative to themselves.
- `useReferences`: `${other.key}` in values, with cycles reported.
- `addResolver("name", ...)`: `${name:arg}` in a file calls your function (`${env:HOME}`,
  `${git:branch}`).
- `usePassphrase`: encrypted `.enc` files, from `cfg.encrypted`.
- `useCaseInsensitiveKeys`: `Server.Port` and `server.port` are one key, from every source
  loaded before or after; INI folds its names as it reads, so call it before loading INI.
- `useIni(.{ .repeated = .list })`: how INI is read from the next load on.

Variables with the prefix that no setting reads are typos: `config.unknownEnv(arena,
.{ .ignore = &.{"APP_CONFIG"} })` returns one diagnostic each (`$APP_SERVR_PORT: no setting
reads it; did you mean $APP_SERVER_PORT?`), once the configuration knows its keys
(`initFor`, `register`, `decode`). Report them as warnings or fail on them; `decode` does not
look. `cfg.schema.envExample(Settings, arena, writer, "APP")` writes a `.env.example`: each
setting's variable after its help, set to its default, secrets blank
(`cfg.schema.writeEnvExample` does it from a JSON Schema).

Reloading:

- `reload` reads every source again and returns what changed. What it replaces is freed, so a
  program may reload for as long as it runs; a failure's diagnostic lives until the next
  `reload`.
- `changed(io)` says whether a loaded file (or one it includes) changed on disk, with one
  `stat` each, for a watch loop that calls `reload`. A file read within
  `Config.racy_window_ns` (two seconds) of its last write is compared by its bytes too,
  until a look after that finds them the same: a second write of the same size in one
  clock tick can leave size, time and inode as they were. A `Source` with a `changed`
  function is asked too.
- `cfg.Watch(Settings)` does both and decodes again: `poll(io)` returns the first value,
  then a new one with what changed, or a failure (the error, its diagnostic, and the last
  good value, which stays in force), or null when nothing changed. A failure is reported
  once, not on every poll while the file stays broken. `run(io, interval, sink)` polls
  until its `Io` cancels it, handing each update to `sink.send(update)`: as soon as the
  kernel reports a change to a loaded file's directory (inotify, kqueue, or Windows change
  notifications; `sys.watch`), and every `interval` besides, for sources it cannot watch
  (HTTP, network file systems, files behind symbolic links).

```zig
var watch: cfg.Watch(app) = .init(gpa, &config, .{});
defer watch.deinit();
try watch.run(io, .fromSeconds(2), struct {
    pub fn send(_: @This(), update: cfg.Watch(app).Update) !void {
        switch (update) {
            .value => |v| apply(v.value),
            .failed => |f| std.log.err("{f}", .{f.diag}),
        }
    }
}{});
```

A watch keeps two values: the one in force and the one it replaced, so it does not grow
however often it reloads. A value is good until the first poll after the one that reported the
next (`send` may still compare with the old one), and the last one until `watch.deinit`; a
failure's `last` is that same value in force. `changes`, a failure's `diag`, and the lists given
as `.errors` and `.warnings` are what one poll found, and good until the next.

So code that goes on using a value while the watch runs, on another thread or in a `tui`
model, takes one of its own: `config.decodeInto(arena, app, .{}, &diag)` in `send` decodes the
same settings into memory the caller owns. (`config.decode` keeps every result until
`config.deinit`; use `decodeInto` too where a program calls it over and over.)

In a `tui` program the watch runs in `Model.stream`, which owns the `Config` (nothing else
may use it meanwhile), and its sink sends the model settings the model owns:

```zig
const Loaded = struct { settings: app.Type, arena: std.heap.ArenaAllocator };
const Message = union(enum) { config: Loaded, ... }; // on .config: free the old arena, keep this

pub fn stream(io: Io, gpa: Allocator, _: u32, _: u64, sink: tui.Sink(Message)) void {
    var config: cfg.Config = cfg.Config.initFor(app, gpa) catch return;
    defer config.deinit();
    config.loadFile(io, .cwd(), "app.toml", null, null) catch {};
    var watch: cfg.Watch(app) = .init(gpa, &config, .{});
    defer watch.deinit();
    const Forward = struct {
        gpa: Allocator,
        config: *cfg.Config,
        sink: tui.Sink(Message),
        pub fn send(f: @This(), update: cfg.Watch(app).Update) !void {
            if (update != .value) return; // or send a copy of the diagnostic
            var arena: std.heap.ArenaAllocator = .init(f.gpa);
            errdefer arena.deinit();
            const settings = try f.config.decodeInto(arena.allocator(), app, .{}, null);
            try f.sink.send(.{ .config = .{ .settings = settings, .arena = arena } });
        }
    };
    watch.run(io, .fromSeconds(1), Forward{ .gpa = gpa, .config = &config, .sink = sink }) catch {};
}
```

### Over HTTP

`cfg.http.Remote` loads a document from an `http://` or `https://` URL with `std.http.Client`
(the caller's, and its CA bundle). Its format is the one given, else the one `Content-Type`
names (`application/json`, `application/toml`, `text/yaml`, `application/vnd.app+json`),
else the URL path's extension. Each request after the first carries `If-None-Match` (or
`If-Modified-Since`), so `changed`, and a watch, cost a `304` while nothing changed; a
document fetched by that check is what the reload parses, with no second request. Options:
`timeout` (10 s; for the whole request, when the `Io` has concurrency), `max_size` (16 MiB),
`max_redirects`, and `headers` such as `Authorization`, which are not sent on to another
host a redirect leads to. A failure fails the load with `error.SourceFailed` and a
diagnostic such as `HttpStatus: HTTP 503 Service Unavailable`,
`TooLarge: larger than 4096 bytes`, or `Timeout: no response within 10s`; a reload that
fails keeps what was loaded before.

```zig
var client: std.http.Client = .{ .allocator = gpa, .io = io };
defer client.deinit();
var remote: cfg.http.Remote = .init(gpa, &client, "https://config.example/app.toml", .{
    .headers = &.{.{ .name = "authorization", .value = token }},
});
defer remote.deinit();
try config.loadFrom(io, remote.source(), &diag);
```

Behind an HTTP proxy, give the client the `Io` of a `sys.Proxy`
([cookbook](cookbook.md#going-through-an-http-proxy)); `cfg` does not read the environment for
it.

`sys.remote.get` is the other way: an ETag cache on disk that serves the last copy offline.

## Reading

- `get`, typed getters (`getInt`, `getDuration`, `getStringList`, ...), and `keys`.
- `decode(T)` into a struct, with coercion from text, range checks, and required fields.
  Unknown keys are ignored unless you say otherwise: `.unknown = .reject` fails, and `.unknown =
  .warn` warns, both with their file and line and a "did you mean".
- `view("db")` hands a component its own section: `getString("host")` reads `db.host`, and
  `decode` decodes just that part.
- `Duration` (`1h30m`) and `ByteSize` (`10MiB`) work as config fields and as flag types;
  `Duration.toIo` converts for `std.Io`.
- `When` (`tomorrow 9am`, `2 days ago`, `2026-12-24T10:00`; `field.When`, see
  [field.md](field.md#times-people-type)) reads a point in time from a string or a TOML
  date-time, resolved later with `resolve(now, zone)`.
- `cfg.migrate` upgrades trees, documents, and loaded files between versions of the settings
  ([below](#migrating-files)).
- `glob` matches keys.
- `cfg.query.run(arena, tree, query, &diag)` returns the values a query matches, with their
  paths. A query is a dotted path with more steps: `[n]` (negative from the end), `.*` and
  `[*]`, `..name` at any depth (`..*` for everything below), and
  `[?(@.key op literal)]` filters (`==`, `!=`, `<`, `<=`, `>`, `>=`; a number, a quoted
  string, `true`, `false`, `null`), or `[?(@.key)]` for elements that have the key:
  `.servers[?(@.port > 1024)].host`. A malformed query is `error.SyntaxError` at a column.

What a struct's fields mean comes from `field` specs, shared with `cli`; how they are spelled
in configuration comes from `cfg.settings`, per place. Every function that takes a type to
decode, encode, or describe (`decode`, `setDefaults`, `schema.write`) takes the settings type,
or a plain struct, every field under its own name:

```zig
const Specs = field.Set(.{field.Spec(Settings){ .fields = .{
    .port = .{ .help = "Port to listen on", .checks = &.{ .min(1024), .max(49151) } },
    .password = .{ .secret = true },
    .legacy = .{ .deprecated = "set by the server now" },
} }});

const settings = cfg.settings(Settings, Specs, .{
    .fields = .{
        .tls_cert = .{ .key = "certificate" },
        .timeout = .{ .renamed_from = "request_timeout" },
        .plugins = .{ .merge = .append },
        .token = .{ .env = "API_TOKEN" },
        .server = .{ .fields = .{ .port = .{ .env = "PORT" } } }, // per place, nested
    },
});

const s = try config.decode(settings, .{}, &diag);
```

| spec (`field.Spec`) | |
|---|---|
| `.help` | description, also in the schema |
| `.checks`, `.each` | checks on the value and on each element: `.min`, `.max`, `.minLen`, `.maxLen`, `.oneOf`, `.glob`, `.from(fn)`; the built-in ones carry over to the schema |
| `.secret` | redacted when written |
| `.deprecated = "why"` | read, with a warning when set; `deprecated` in the schema too |
| `Spec(T).checks` | checks across a struct's fields, once all of them decoded |

| key (`cfg.settings`) | |
|---|---|
| `.key` | the key to read, when not the field name |
| `.renamed_from` | the old key still reads, with a warning |
| `.env` | read from this variable (`Config` binds it) |
| `.merge` | how lists combine across sources (`cfg.Merge`: `.replace` or `.append`) |

A place (`cfg.Place(T)`, for a value of type `T`) does not depend on the struct it is in,
so one can be declared once and shared.

A tagged union decodes as a choice between its variants: a string naming one, which takes
its defaults (`storage = "memory"`), or a table with one key naming it and holding its fields
(`[storage.s3]`). When a check across a table's fields fails, the message lists the fields
that took their defaults, which the check read without the file saying so.

## Validation and errors

Problems point at the file and line that set the key:

```text
app.toml:4:8: server.port: must be at most 65535
```

`Diagnostic.writeSnippet` shows that line with a caret under the value, and `cfg.locate` finds
any key in any format's text. With `Options.errors`, every problem is reported at once. A
required key nothing set says where it can be: `set it in a file, $APP_TOKEN, or --token`
(`nameFlags` tells the configuration the flags; `askWith` asks for it at a terminal instead).
With `Options.warnings`, a key set twice in one JSON, `.env`, or INI file (unless INI keys
are lists) is reported too
(TOML and YAML reject it while parsing).

`cfg.schema.write(settings, arena, writer)` emits JSON Schema (draft-07), and `cfg.schema.validate`
checks an untyped tree against one, following each `$ref` within it. Its regular expressions
are checked with a matcher of yours (`ValidateOptions.matches`; `termancy cfg validate` gives
`term.Regex`), and `ValidateOptions.unchecked` lists what the schema asks that was not. `cfg.schema.lint` adds what
conforms but is likely a mistake: keys the schema does not declare, deprecated ones, secrets in
plain text. Each `Diagnostic` says which key, and `.about` whether it is the key, its value, or
that it is missing. A setting's own variable (a place's `.env`) is in the schema as `x-env`
(`cfg.schema.env_key`). `cfg.schema.Rules` finds what a schema says about any one key.

A file can name its schema, and editors then complete and check it: `#:schema <ref>` at the top
of TOML (taplo, Even Better TOML), `# yaml-language-server: $schema=<ref>` at the top of YAML
(yaml-language-server), and a root key `"$schema"` in JSON (VS Code and most others); a path is
relative to the file. `cfg.schema.writeStarter(arena, writer, format, schema, .{ .reference =
"./app.schema.json" })` writes a file of a schema's defaults that does, `cfg.schema.reference`
reads what a file names, and `writeReference` writes the comment alone. The reference is not a
setting: loading drops a root `$schema` that holds a string (in any format), and unknown-key
checks pass over it, while in-place edits and `reformat` leave it where it is.

### In an editor

`cfg.lsp.serve` is a language server, the one behind `termancy cfg lsp`
([what it does, and how editors are set up](termancy.md#in-an-editor)). An app gives its users
completion, hover, and problems for its own settings, without a schema file, with a command that
calls it:

```zig
const lsp = cli.command(.{
    .name = "lsp",
    .summary = "Serve an editor: completion and checks for app.toml",
    .reads_stdin = true,
    .run = struct {
        fn run(ctx: *cli.Context) !void {
            const in = ctx.in orelse return ctx.fail("lsp needs standard input", .{});
            cfg.lsp.serve(ctx.gpa, ctx.io, in, ctx.out, .{
                .schema = try cfg.schema.build(settings, ctx.arena),
                .name = "app",
            }) catch |err| return if (err == error.NotShutDown) ctx.exit(1) else err;
        }
    }.run,
});
```

A file that names a schema of its own is checked against that one instead. Nothing is fetched,
and no value of a file is shown.

## Writing and editing

- `write(writer, format, .{ .layer, .redact })` writes any layer, with secrets redacted by
  default.
- `cfg.edit.apply(arena, format, source, edit)` sets or removes one key (a `cfg.edit.Edit`:
  `.{ .set = .{ .key, .value } }` or `.{ .unset = key }`) by changing only the bytes it
  must, so comments and layout survive (every format; YAML in block style). What it cannot
  do that way, it declines with null. In HCL it sets and removes attributes whose values are
  literals, and leaves blocks, templates (`"${...}"`), heredocs, and lists with comments in
  them as they are; in CSV it sets a field (`0.name`) or a row, adds a row, and removes one;
  in a property list it keeps `<data>` as data. `edit.applyAll` applies several.
- `config.setInFile(io, Settings, "server.port", 9090, .{}, &diag)` writes one setting into
  the file that sets it (the one loaded last), or the file `.file` names (a user's file,
  created when missing), with `edit.apply`, and reads the file again. It refuses a value
  the settings type would (`error.InvalidValue`: out of range, not a choice, a key the type
  does not have), and a change the format cannot make in place (`error.NotEditable`, naming
  the format) unless `.rewrite` allows writing the whole file, which HCL cannot be. `unsetInFile` removes one,
  so the default applies again.
- `cfg.edit.reformat` formats a file canonically while keeping its comments (TOML, ZON,
  dotenv, YAML).
- Both check that the result reads back as intended, and return null rather than a wrong
  document.
- `cfg.diff(arena, old, new)` lists the leaves that differ (`cfg.Change`).
- `cfg.merge.three(arena, base, ours, theirs)` brings a user's file (`ours`) up to new
  defaults (`theirs`) from the ones it started from (`base`), leaf by leaf: what only
  `theirs` changed is taken, what only `ours` changed is kept, and a leaf both changed
  differently is a `cfg.merge.Conflict` that keeps `ours`' value. Arrays are leaves,
  compared whole. `cfg.merge.threeText(arena, format, ours_source, base, theirs)` makes the
  same changes to the text with `edit.applyAll`, keeping its comments, or writes the tree
  whole (`in_place` false) where an edit cannot be made in place.

### Migrating files

When a setting is renamed, moved, split, or changes its meaning, users' files can follow. A
new name alone is said where the setting is: `.renamed_from = "request_timeout"` in its place
reads the old key, with a warning. Anything more is a step, of a version:

```zig
const migrations = [_]cfg.migrate.Migration{
    .{
        .to = 2,
        .steps = &.{
            .{ .rename = .{ .from = "port", .to = "server.port" } }, // moved
            .{ .change = .{ .from = "timeout", .to = "timeout_ms", .with = toMillis } },
        },
    },
    .{ .to = 3, .steps = &.{ .{ .remove = "legacy" }, .{ .custom = splitAddress } } },
};

config.useMigrations(&migrations, .{}); // before loading
try config.loadFile(io, .cwd(), "app.toml", null, &diag);
```

An old file is now read as a current one, and nothing is written. To offer writing it, as a
command with a dry run or as a question:

```zig
const files = try cfg.migrate.plan(Settings, &config, ctx.io, ctx.arena, .{}, &diag);
for (files) |file| try file.print(&config, ctx.arena, ctx.out); // - port = 80, + server.port = 80
if (ctx.dry_run or files.len == 0) return;
try ctx.confirm("Bring the settings up to date?", .{});
for (files) |file| if (file.text != null) {
    _ = try file.write(ctx.io, ctx.arena); // the old one is app.toml.bak now
};
```

- **Versions.** A file says its version under `schema_version` (`Options.version_key`); one
  that does not is version 1, and gets one when a step changes it. One newer than the last
  migration is `error.TooNew` on loading, and never written. The key is taken out of what
  `Config` reads, so the settings type need not have it. A person who writes a new file and
  leaves the version out has written version 1, so give a value whose meaning changed a new
  key: steps for old keys then find nothing in it.
- **In place.** `cfg.migrate.document` changes only the bytes it must (`cfg.edit`): a renamed
  key keeps its line, one that moves to another table takes along the comments directly above
  and after it. The result reads back as the migrated tree, and migrating it again changes
  nothing. Where that cannot be (HCL's blocks and templates, a table inside a YAML flow
  mapping, tables in a list that `custom` changed), `text` is null and `declined` says why;
  `.rewrite` allows writing the file whole, without its comments, except in HCL. Encrypted files are read,
  and left to their owner to write.
- **Both keys set.** The new one stays, as with `.renamed_from`; the old one goes, with a
  warning that `print` shows.
- **Several files.** Each file `Config` loaded has its own version and its own plan: included
  ones, variants, a `conf.d`. `set` applies only to the lowest, since in another it would hide
  what a lower file says. Every other step also applies inside each `profiles.<name>` (for `run` and `document`,
  when `Options.profiles_key` names that table).
- **Writing.** `File.write` first checks that the file is still what `plan` read
  (`error.FileChanged`), copies it to `<name>.bak`, and replaces it atomically, keeping its
  permissions. If it is interrupted between files, planning again finds the rest.
- `setInFile` refuses a file that is behind (`error.NotEditable`), as an old key and a new one
  side by side belong to neither version, and gives a file without a version the current one.
- Environment variables, flags, and text the program loads itself are not migrated. Old keys
  match exactly, also with `useCaseInsensitiveKeys`.

`examples/settings` has the command (`migrate`) and the question (`edit`).

## Secrets

- `${secret:env:NAME}` and `${secret:file:path}` resolve at load and are marked secret;
  `addSecretProvider` adds more schemes.
- `${secret:keychain:<service>/<account>}` reads the operating system's keychain
  (`cfg.keychain`), split at the last `/`: on macOS the login keychain through `security`,
  on Windows the Credential Manager (a generic credential named `<service>/<account>`, its
  blob the secret's UTF-8 bytes), elsewhere the Secret Service through `secret-tool`
  (attributes `service` and `account`). The commands run at load; without one, the load
  fails with `no secret ... (no keychain: ...)`. `termancy cfg secret set|get|delete`
  keeps them; macOS keeps only secrets of printable ASCII, up to about 4000 characters
  (`error.InvalidSecret` for others, as `security` would give back something else).
- `${secret:cmd:<command line>}` runs a program and uses what it prints, without the final
  line break: a password manager's or a cloud secret store's command line. Off until
  `config.useSecretCommands(.{ .allow = &.{ "op", "vault" } })` names the programs that may
  run, since a configuration file may come from somewhere less trusted than the program
  (a repository, a download). The first word must be one of them exactly: `"op"` allows
  `op` on `PATH`, not `./op`; allowing `sh` or `env` allows anything. The line is split
  into words as a shell would (quotes, backslashes), but no shell runs it: no `$VAR`, no
  pipes. A `}` inside quotes does not end the reference. A command that is not allowed,
  is not installed, exits non-zero, runs past `.timeout` (30 seconds), or prints more than
  `.max_bytes` (1 MiB) fails the load (`error.SecretNotFound`), the diagnostic naming the
  command and the first line of its standard error, never its output. Commands run at
  every load and `reload`, with standard input closed, so one that asks for a password
  must already be signed in. On Windows, which runs a program in the current directory
  before the one on `PATH`, a bare name is refused when the current directory holds one
  (`op.exe`). `.runner` replaces how they run, for tests.

  | store | reference |
  |---|---|
  | 1Password | `${secret:cmd:op read op://Private/db/password}` |
  | HashiCorp Vault | `${secret:cmd:vault kv get -field=password secret/app/db}` |
  | AWS Secrets Manager | `${secret:cmd:aws secretsmanager get-secret-value --secret-id app/db --query SecretString --output text}` |
  | Google Secret Manager | `${secret:cmd:gcloud secrets versions access latest --secret=db-password}` |
  | Azure Key Vault | `${secret:cmd:az keyvault secret show --vault-name app --name db --query value -o tsv}` |
  | pass | `${secret:cmd:pass show app/db}` (the whole entry: keep the password alone in it) |
  | gopass | `${secret:cmd:gopass show -o app/db}` (`-o`: the password line only) |

- To keep secrets out of swap and core dumps, give the `Config` `sys.secure`'s allocator: memory
  is page-locked and zeroed on free.
