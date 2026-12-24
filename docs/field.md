# `field`

What settings mean, shared by [`cli`](cli.md) and [`cfg`](cfg.md): each field's help, whether it
is secret or deprecated, and the checks its value must pass. How a field is spelled is not
here: flag names, short flags, keys, and environment variables are `cli.flags`' and
`cfg.settings`' options, per place.

- [Specs](#specs)
- [Checks](#checks)
- [Sets, by type](#sets-by-type)

## Specs

```zig
const field = @import("field");

const Listener = struct { host: []const u8 = "0.0.0.0", port: u16 = 8080 };

fn notReserved(port: u16, w: *std.Io.Writer) !void {
    if (port == 6000) return field.fail(w, "is reserved for X11", .{});
}

const listener: field.Spec(Listener) = .{ .fields = .{
    .host = .{ .help = "Address to bind" },
    .port = .{ .help = "Port to listen on", .checks = &.{ .min(1), .from(notReserved) } },
} };
```

| per field | |
|---|---|
| `.help` | help text: `cli`'s help and docs, `cfg`'s schema |
| `.secret` | never shown: not echoed, redacted in help, docs, messages, and written files |
| `.deprecated = "why"` | still read, with this notice when set |
| `.checks` | checks on the value (when set, for an optional) |
| `.each` | checks on each element of a list |

A spec's own `.checks` are checks across the struct's fields, run once every field has a
value. A tagged union's spec has one entry per variant.

## Checks

A check is a plain function, `fn (V, *std.Io.Writer) !void`, that writes why a value is wrong
and returns `error.Invalid`; `field.fail(w, template, args)` does both, with `{0}`, `{1}`,
... for the arguments (`field.fail(w, "{0} is in use", .{port})`), so `cli` can translate
the template and fill the arguments in. It imports nothing from
`cli` or `cfg`. `.from(f)` makes it a check; the built-in ones are written the same way, as
decl literals:

| check | on |
|---|---|
| `.min(n)`, `.max(n)` | numbers, and any type with `order(a, b) std.math.Order` (`.min(.millis(10))`) |
| `.minLen(n)`, `.maxLen(n)` | strings (in characters) and lists |
| `.oneOf(&.{ "a", "b" })` | strings; an enum gives its choices by itself |
| `.glob("*.pem")` | strings: `*` any run of bytes, `?` one byte |

The built-in checks describe themselves (`About`), so help shows `(1 to 64)`, docs and
schemas carry the bounds, and completion offers `.oneOf`'s values. Every failure is reported,
not just the first. A check given to a field of another type, or a bound that does not fit
it, is a compile error at the spec.

## Sets, by type

A `field.Set` gathers specs, at most one per type, and applies each wherever its type occurs:
nested in a group, in an optional, in a list, or in a choice's variant. A `Listener` spec
covers `public: Listener`, `admin: ?Listener`, and every element of `mirrors: []const
Listener` alike, so a module can ship its types with their rules:

```zig
pub const specs = .{ listener, tls };                 // net.zig
const Specs = field.Set(.{ app } ++ net.specs);       // main.zig
```

`cli.flags(T, Specs, options)`, `cli.args(T, Specs, options)`, and `cfg.settings(T, Specs, keys)`
take a set; `field.none` is the empty one.

## Times people type

`field.When` is a point in time as people type it, for a flag (`--since yesterday`) and a
configuration value alike; `cli.When` and `cfg.When` are the same type. `parse` checks the
text and keeps what it means; the program resolves it later, with its own clock and zone:

```zig
const since: field.When = try .parse("monday 14:30");
const now = std.Io.Clock.real.now(io).toSeconds();
const zone = sys.system.timezone.local(arena, io, environ.get("TZ"));
const seconds = since.resolve(now, &zone); // or a fixed offset: since.resolve(now, 3600)
```

It reads `now`, `today`, `tomorrow 9am`, `yesterday`, `noon`, `14:30`, `monday` (the next
one, today included), `next fri` and `last fri` (strictly after or before today), `next
week`, `last month`, `in 2h`, `in 1h30m`, `2 days ago`, `+15m`, `2026-12-24`,
`2026-12-24 9am`, `2026-12-24T10:00` (local wall time), `2026-12-24T10:00Z` and
`+01:00` (an instant), and `@<unix seconds>`. The words are English only, in any case.
`field.parseDuration` reads the spans `in` and `ago` take: `1h30m`, `90 minutes`, `2 days`,
and ISO 8601's `PT1H30M`, `P1DT2H`, `P2W` (years and months, which have no fixed length,
are refused).

A day in a span is 24 hours: `2 days ago` is 48 hours ago even across a change to or from
daylight saving time. A named day is a wall-clock one: `tomorrow 9am` is 9:00 local time
either way, by the offset in force then (`zone.at(seconds)`); a wall time a change skips
takes the offset before it. Months and years are calendar ones, the day clamped to the
month's last (`next month` from January 31 is February 28). `format` writes the text it was
read from.
