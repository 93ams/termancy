//! A layered configuration store.
//!
//! Sources are kept in separate layers and combined on demand into the *effective* tree.
//! From lowest to highest precedence:
//!
//! | layer      | filled by                                     |
//! |------------|-----------------------------------------------|
//! | `default`  | `setDefault`, `setDefaults`                   |
//! | `file`     | `loadFile`, `loadText` (merged in order)      |
//! | `profile`  | `useProfile`: the `profiles.<name>` table     |
//! | `env`      | `useEnv` + `useEnvPrefix` / `bindEnv`         |
//! | `flag`     | `bindFlags`, `setFlag`                        |
//! | `override` | `set`                                         |
//!
//! Tables merge deeply across layers; anything else replaces.
//!
//! Memory: everything a `Config` loads lives in its own arena and is freed by `deinit`. The
//! effective tree lives in a second arena that is reset whenever it is rebuilt, so a
//! `Value` or string returned by `get` and friends is valid **until the next call that
//! changes the configuration**. `decode` copies into the long-lived arena instead, so its
//! result lives until `deinit`; `decodeInto` copies into the caller's. A `reload` leaves
//! nothing in the long-lived arena, so a program may reload for as long as it runs: what it
//! replaces is freed, and what its diagnostic says lives until the next one.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = @import("value.zig").Value;
const Array = @import("value.zig").Array;
const Table = @import("value.zig").Table;
const Format = @import("format.zig").Format;
const Diagnostic = @import("Diagnostic.zig");
const decoding = @import("decode.zig");
const settings_ = @import("settings.zig");
const cfg_settings = settings_;
const field = @import("field");
const replace = @import("replace");
const dotenv = @import("dotenv.zig");
const path = @import("path.zig");
const schema = @import("schema.zig");
const scalar = @import("scalar.zig");
const differ = @import("diff.zig");
const encrypted = @import("encrypted.zig");
const keychain = @import("keychain.zig");
const secret_command = @import("secret_command.zig");
const json = @import("json.zig");
const yaml = @import("yaml.zig");
const ini = @import("ini.zig");
const locator = @import("locate.zig");
const edit = @import("edit.zig");
const migrate = @import("migrate.zig");
const toml = @import("toml.zig");

const Config = @This();

/// Where a value comes from, lowest first: each layer overrides the ones before it.
pub const Layer = enum {
    default,
    file,
    profile,
    env,
    flag,
    override,

    const count = @typeInfo(Layer).@"enum".field_names.len;
};

/// Where an effective value came from.
pub const Origin = struct {
    layer: Layer,
    /// The file path, environment variable, or flag name; empty for `default` and
    /// `override`.
    source: []const u8 = "",
    /// For the `profile` layer: the profile that set the value, the one in use or one it
    /// inherits. Empty otherwise.
    profile: []const u8 = "",

    /// Writes the layer (and the profile), and the file, variable, or flag in parentheses
    /// when known: `profile base (app.toml)`.
    pub fn format(origin: Origin, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.writeAll(@tagName(origin.layer));
        if (origin.profile.len > 0) try writer.print(" {s}", .{origin.profile});
        if (origin.source.len > 0) try writer.print(" ({s})", .{origin.source});
    }
};

/// Written in place of a secret value.
pub const redacted = "<redacted>";

/// Files larger than this are refused by `loadFile`.
pub const max_file_size = 16 * 1024 * 1024;
/// The most text `${key}` references may add to the effective tree: `b = "${a}${a}"`,
/// `c = "${b}${b}"`, ... doubles with each key. A reference past it stays as written, and
/// `checkReferences` reports it.
pub const max_expanded_len = max_file_size;

gpa: Allocator,
/// Long-lived: layers, their sources, settings, decoded results.
arena: std.heap.ArenaAllocator,
/// What `reload` says of a failure, reset by the next.
reload_messages: std.heap.ArenaAllocator,
/// `reload` is running, so failures go in `reload_messages` rather than `arena`.
reloading: bool = false,
/// The `file` layer and its sources, rebuilt from `files` whenever one changes.
file_arena: std.heap.ArenaAllocator,
/// Every loaded source, in load order, each in its own arena so `reload` can replace it.
files: std.ArrayList(FileSource) = .empty,
/// Short-lived: the effective tree and its origins, reset on every rebuild.
cache: std.heap.ArenaAllocator,

layers: [Layer.count]Value = @splat(.empty_table),
/// For the `file` and `flag` layers: leaf path -> file path or flag name.
sources: [Layer.count]std.StringArrayHashMapUnmanaged([]const u8) = @splat(.empty),

environ: ?*const std.process.Environ.Map = null,
/// Internal: set it with `useIni`.
ini_options: ini.ParseOptions = .{},
automatic_env: bool = false,
env_prefix: []const u8 = "",
/// Key path -> environment variable name, from `bindEnv`.
env_bindings: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
/// Field path (or key, for a flag without one) -> the flag that sets it, from `nameFlags`: for saying how to set a missing key.
flag_names: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
/// Asks for a required key nothing set, before `decode` reports it missing (`askWith`).
ask: ?Ask = null,
/// Field path -> key, where a settings type's keys rename a field: registered by
/// `setDefaults` and `decode`, used for flags' keys (`bindFlags`).
path_keys: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
/// Key paths that have no value in any layer but should still be looked up in the
/// environment: registered by `decode` and `registerKeys`.
known_keys: std.StringArrayHashMapUnmanaged(void) = .empty,
secrets: std.StringArrayHashMapUnmanaged(void) = .empty,
/// Key paths whose lists accumulate across files and layers (`setMerge`).
appends: std.StringArrayHashMapUnmanaged(void) = .empty,
/// What `bindFlags` and `setFlag` bound, from which the flag layer is built.
bound_flags: std.ArrayList(BoundFlag) = .empty,
/// Each renamed key and its old key (`register`): a default under the new key does not
/// hide the old key a source sets.
renamed: std.ArrayList([2][]const u8) = .empty,
/// The settings types `register` has registered, by name.
registered: std.StringArrayHashMapUnmanaged(void) = .empty,
/// Key paths of choices (`setDefaults`): a table naming another variant replaces the lower.
choices: std.StringArrayHashMapUnmanaged(void) = .empty,
/// Keys compare without regard to ASCII case (`useCaseInsensitiveKeys`).
case_insensitive: bool = false,
/// `set`s patched into the effective tree since it was last rebuilt. Each allocates in the
/// cache arena, which only a rebuild resets, so after `max_patches` the next one rebuilds.
patches: u8 = 0,
/// `${key}` in a value is replaced with the value at `key` (`useReferences`).
references: bool = false,
/// The first reference that could not be expanded in the last `resolve`.
reference_problem: ?ReferenceProblem = null,
/// The first `inherits` of the profile in use that could not be followed in the last
/// `resolve`, for `checkProfiles`.
profile_problem: ?ProfileProblem = null,
/// With references: the effective tree before they were expanded, in the cache arena.
unexpanded: ?Value = null,
/// With references: for each key a reference names, the keys whose values name it, so a
/// `set` re-expands only what depends on the key it changes. In the cache arena.
dependents: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
/// With references: keys whose expanded value took text from a secret, so `write` redacts
/// them too. In the cache arena.
derived_secrets: std.StringArrayHashMapUnmanaged(void) = .empty,
/// Where `${secret:<scheme>:<name>}` looks secrets up, by scheme, beside `env` and `file`.
secret_providers: std.StringArrayHashMapUnmanaged(SecretProvider) = .empty,
/// What `${secret:cmd:...}` may run (`useSecretCommands`); null while it is off.
secret_commands: ?*const SecretCommandOptions = null,
/// `secret_command.fetch`, set by `useSecretCommands`: reached through a pointer, so a
/// program that never turns command secrets on does not link them.
fetch_command: ?*const @TypeOf(secret_command.fetch) = null,
/// `${name:argument}` resolvers that are not secrets (`addResolver`).
resolvers: std.StringArrayHashMapUnmanaged(SecretProvider) = .empty,
/// How files of earlier versions are read (`useMigrations`).
migrations: ?migrate.Reading = null,
/// The top-level key listing files to include (`useIncludes`); null when off.
include_key: ?[]const u8 = null,
/// Opens encrypted files (`usePassphrase`). Borrowed, not copied.
passphrase: ?[]const u8 = null,

profile: ?[]const u8 = null,
/// The table that holds profiles. It is not part of the effective tree.
profiles_key: []const u8 = "profiles",

effective: ?Value = null,
/// What the `profile` and `env` layers contributed to the effective tree. Those two layers are
/// derived during `resolve` rather than stored, so `write(.{ .layer })` reads them from here.
derived_profile: Value = .empty_table,
derived_env: Value = .empty_table,
origins: std.StringArrayHashMapUnmanaged(Origin) = .empty,

/// One loaded file or source.
const FileSource = struct {
    /// Holds `name`, `tree`, and the source text.
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    tree: Value,
    format: Format,
    /// How `reload` gets it again.
    from: From,
    /// Loaded through another file's include: `reload` reaches it from that file again,
    /// or not at all if the file no longer includes it.
    included: bool = false,
    /// From an earlier version, and brought up to date in `tree` alone (`useMigrations`).
    behind: bool = false,
    /// The file's size, modification time and inode when read, for `changed`.
    stamp: ?Stamp = null,
    /// The text parsed, to point at keys in it (`locateDiagnostic`); empty when it was
    /// read as a stream or from a `Source`.
    text: []const u8 = "",

    const Stamp = struct {
        size: u64,
        mtime: i96,
        inode: Io.File.INode,
        /// The bytes read (encrypted ones as they are on disk).
        digest: [32]u8 = @splat(0),
        /// Modified less than `racy_window_ns` before it was read, or later than
        /// that: another write in the same clock tick, of the same size, onto a
        /// reused inode number, would leave the stamp as it is. Until the window
        /// has passed, `changed` compares the bytes too.
        racy: bool = false,

        fn sameFile(a: Stamp, b: Stamp) bool {
            return a.size == b.size and a.mtime == b.mtime and a.inode == b.inode;
        }
    };

    const From = union(enum) {
        /// `loadText`: the text given, which a reload keeps.
        text,
        /// `loadFile`: `name` in this directory.
        file: Io.Dir,
        /// `loadFrom`.
        source: Source,
    };
};

/// Somewhere configuration comes from besides files: an HTTP endpoint (`cfg.http`), Consul,
/// Vault, a cloud parameter store. Implementations live outside `Config`, so that a program
/// pays for network code only when it uses it; `loadFrom` merges what `load` returns into
/// the `file` layer, `reload` calls it again, and `changed` asks `changed`.
pub const Source = struct {
    context: ?*anyopaque = null,
    /// For `explain` and messages, such as `consul:app/config`.
    name: []const u8,
    /// Returns a table, allocated in `arena`. An error fails the load; describe it in
    /// `diag` when there is more to say than the error's name.
    load: *const fn (
        context: ?*anyopaque,
        io: Io,
        arena: Allocator,
        diag: ?*Diagnostic,
    ) anyerror!Value,
    /// Whether `load` would now return something else, cheaply if it can (a conditional
    /// request); true when it cannot tell, so that `reload` reports why. Null: never.
    changed: ?*const fn (context: ?*anyopaque, io: Io) bool = null,
};

/// An empty configuration. All memory comes from `gpa` and is freed by `deinit`.
///
/// To return decoded settings from a helper, give it an arena the caller owns, such as a
/// `cli.Context`'s, and skip `deinit`: what `decode` returns then lives as long as that
/// arena, with no copy.
///
/// ```zig
/// fn load(ctx: *cli.Context) !Settings {
///     var config: cfg.Config = try .initFor(Settings, ctx.arena); // freed with the arena
///     ...
///     return config.decode(Settings, .{}, &diag);
/// }
/// ```
pub fn init(gpa: Allocator) Config {
    return .{
        .gpa = gpa,
        .arena = .init(gpa),
        .reload_messages = .init(gpa),
        .cache = .init(gpa),
        .file_arena = .init(gpa),
    };
}

/// `init` for the settings type `X` (a struct, or `cfg.settings(...)`), `register`ed from
/// the start: `get`, `keys`, `write`, and `explain` see its defaults before any `decode`,
/// and `bindFlags` keys flags by it. Use it whenever the settings type is known; `init`
/// is for a configuration read without one.
pub fn initFor(comptime X: type, gpa: Allocator) Allocator.Error!Config {
    var config: Config = .init(gpa);
    errdefer config.deinit();
    try config.register(X);
    return config;
}

/// Frees everything the configuration loaded or returned, including `decode` results.
pub fn deinit(config: *Config) void {
    for (config.files.items) |*file| file.arena.deinit();
    config.files.deinit(config.gpa);
    config.file_arena.deinit();
    config.cache.deinit();
    config.reload_messages.deinit();
    config.arena.deinit();
    config.* = undefined;
}

fn invalidate(config: *Config) void {
    config.effective = null;
}

/// Where a load describes its failure: it lives until `deinit`, or for a `reload`, which
/// may fail any number of times, until the next one.
fn messages(config: *Config) Allocator {
    return if (config.reloading) config.reload_messages.allocator() else config.arena.allocator();
}

// -- Sources ---------------------------------------------------------------------------

/// Something that can ask for a value: `context`, and `ask`, which returns the text typed
/// for the field at `path` (its field path in the settings type), or null to give up.
pub const Ask = struct {
    context: *anyopaque,
    ask: *const fn (context: *anyopaque, path: []const u8) ?[]const u8,
};

/// Lets `decode` ask for a required key no source set, instead of failing at once:
/// `config.askWith(ctx.settingsAsker())` asks at a terminal, with the `.prompt` of the
/// key's flag. `asker` is anything with `context` and `ask` as `Ask` has them.
pub fn askWith(config: *Config, asker: anytype) void {
    config.ask = .{ .context = asker.context, .ask = asker.ask };
}

/// The field path a key is for: its own, unless a settings type renamed the field.
fn pathOfKey(config: *const Config, key: []const u8) []const u8 {
    var it = config.path_keys.iterator();
    while (it.next()) |entry| if (std.mem.eql(u8, entry.value_ptr.*, key)) return entry.key_ptr.*;
    return key;
}

/// The key a field path is under, where a settings type renamed it; the path itself
/// otherwise.
fn keyOfPath(config: *const Config, path_: ?[]const u8) ?[]const u8 {
    const p = path_ orelse return null;
    return config.path_keys.get(p) orelse p;
}

/// Records which flag sets each key, given or not, so a missing required key's message can
/// name it: `records` is any slice whose elements have `name` (without `--`) and an
/// optional `key` field, such as `cli.Context.flagKeys()`. `bindFlags` names its records too.
pub fn nameFlags(config: *Config, records: anytype, options: BindOptions) Allocator.Error!void {
    const a = config.arena.allocator();
    for (records) |record| {
        const given: ?[]const u8 = if (@hasField(@TypeOf(record), "key")) record.key else null;
        // By field path: a settings type registered later may rename its key.
        const key = given orelse try flagKey(a, options, record.name);
        const gop = try config.flag_names.getOrPut(a, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = try a.dupe(u8, key);
            gop.value_ptr.* = try std.mem.concat(a, u8, &.{ "--", record.name });
        }
    }
}

/// What setting a value can fail with: a malformed key, or a key through a non-table.
pub const SetError = error{ InvalidPath, NotATable, IndexOutOfRange, Unrepresentable } ||
    Allocator.Error;

/// Sets a default for `key_path`. `value` is any encodable Zig value or a `Value`.
pub fn setDefault(config: *Config, key_path: []const u8, value: anytype) SetError!void {
    try config.putEncoded(.default, key_path, value);
}

/// Sets every field of `value` as a default, under the keys the settings type `X` (see
/// `cfg.settings`; or a plain struct) gives them, instead of the struct's own defaults
/// (which `register`, and so `decode`, use without being asked). Registers `X` too.
///
/// Defaults can live in a `.zon` file next to the source, checked against the struct by
/// the compiler: a missing, misspelled, or mistyped field is a compile error.
///
/// ```zig
/// const defaults: Settings = @import("defaults.zon");
/// try config.setDefaults(Settings, defaults);
/// ```
pub fn setDefaults(config: *Config, comptime X: type, value: settings_.Of(X).Type) SetError!void {
    try config.register(X);
    const a = config.arena.allocator();
    const encoded = try decoding.encodeAs(X, a, value);
    const defaults = &config.layers[@backingInt(Layer.default)];
    // `value` is whole: it replaces what the struct's defaults set, rather than merging.
    for (encoded.table.keys()) |key| _ = defaults.table.orderedRemove(key);
    try config.mergeInto(a, defaults, encoded);
    config.invalidate();
}

/// Tells the configuration about the settings type `X`: its keys (so `bindFlags` keeps only
/// flags that are settings, under their keys), the struct's defaults (for `get` and
/// `explain`; a key `setDefault` set keeps its value), its secrets, variables, merges, and
/// choices. `initFor`, `decode`, and `setDefaults` call it; until it is called, `get`,
/// `keys`, and `write` leave out the struct's defaults.
pub fn register(config: *Config, comptime X: type) Allocator.Error!void {
    const a = config.arena.allocator();
    const name = @typeName(settings_.Of(X));
    if (config.registered.contains(name)) return;
    try config.registered.put(a, name, {});
    for (comptime settings_.appendKeys(X)) |key| try config.setMerge(key, .append);
    const choices = comptime settings_.choiceKeys(X);
    for (choices) |key| try config.choices.put(a, key, {});
    if (choices.len > 0) try config.rebuildFiles();
    for (comptime settings_.secretKeys(X)) |key| try config.markSecret(key);
    try config.bindEnvs(X);
    try config.registerKeys(comptime settings_.structKeys(X));
    try config.registerPaths(X);
    try config.renamed.appendSlice(a, comptime settings_.renamedKeys(X));
    if (config.bound_flags.items.len > 0) config.rebuildFlags() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A key no table can hold; `bindFlags` reported it when it bound it.
        else => {},
    };
    try config.structDefaults(X);
    config.invalidate();
}

/// The struct's own defaults, under the keys no default sets yet.
fn structDefaults(config: *Config, comptime X: type) Allocator.Error!void {
    const a = config.arena.allocator();
    const encoded = try decoding.encodeDefaults(X, a);
    var leaves: std.ArrayList([]const u8) = .empty;
    try encoded.leafPaths(a, "", &leaves);
    const defaults = &config.layers[@backingInt(Layer.default)];
    leaves: for (leaves.items) |leaf| {
        if (defaults.lookup(leaf) != null) continue;
        // A choice set already keeps its variant.
        for (config.choices.keys()) |choice| {
            if (isUnder(leaf, choice) and defaults.lookup(choice) != null) continue :leaves;
        }
        defaults.put(a, leaf, encoded.lookup(leaf).?) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Under a value a default set: that default wins.
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => {},
        };
    }
}

fn registerPaths(config: *Config, comptime X: type) Allocator.Error!void {
    for (comptime settings_.pathKeys(X)) |pair| {
        try config.path_keys.put(config.arena.allocator(), pair[0], pair[1]);
    }
}

/// Sets `key_path` in the highest layer: it wins over every other source.
///
/// When the effective tree is already built, a scalar or list set this way is patched into
/// it rather than rebuilding it from every layer, which keeps a loop of `set` and `get`
/// cheap on a large configuration. With references, only the values that refer to the key,
/// directly or not, are expanded again.
pub fn set(config: *Config, key_path: []const u8, value: anytype) SetError!void {
    const a = config.arena.allocator();
    const encoded = try decoding.encode(a, value);
    try config.layers[@backingInt(Layer.override)].put(a, key_path, encoded);
    if (!try config.patchEffective(key_path, encoded)) config.invalidate();
}

/// Applies a `set` of `value` at `key_path` to the effective tree in place, when that is
/// sure to give what a rebuild would; returns false when the tree must be rebuilt.
fn patchEffective(config: *Config, key_path: []const u8, value: Value) Allocator.Error!bool {
    var effective = config.effective orelse return false;
    if (config.patches >= max_patches) return false;
    // Each of these makes the effective value depend on more than this one layer.
    if (config.case_insensitive or config.appends.count() > 0 or config.choices.count() > 0) {
        return false;
    }
    // Which reference a rebuild reports first depends on the order it expands them in.
    if (config.references and config.reference_problem != null) return false;
    // A table merges with what lies below it, which a rebuild does key by key.
    if (value == .table) return false;
    var it = path.iterate(key_path);
    while (it.next() catch return false) |segment| {
        // The override layer holds `a.0` as a key, but the effective tree may have an
        // array there; only a rebuild settles which wins.
        if (std.fmt.parseUnsigned(usize, segment.text, 10)) |_| return false else |_| {}
    }
    const c = config.cache.allocator();
    const copy = try value.clone(c);
    effective.put(c, key_path, copy) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // It crosses a scalar from a lower layer, which the override replaces.
        error.InvalidPath, error.NotATable, error.IndexOutOfRange => return false,
    };
    if (config.references and !try config.patchReferences(&effective, key_path, copy)) {
        return false;
    }
    config.effective = effective;
    // What was under `key_path` came from lower layers; now it all comes from here.
    var stale: std.ArrayList([]const u8) = .empty;
    for (config.origins.keys()) |origin_key| {
        const under = std.mem.startsWith(u8, origin_key, key_path) and
            (origin_key.len == key_path.len or origin_key[key_path.len] == '.');
        if (under) try stale.append(c, origin_key);
    }
    for (stale.items) |origin_key| _ = config.origins.orderedRemove(origin_key);
    try config.origins.put(c, try c.dupe(u8, key_path), .{ .layer = .override });
    config.patches += 1;
    return true;
}

/// With references on, after `value` is put at `key_path` in `effective`: puts it in the
/// unexpanded tree too, then expands again every value that refers to `key_path`, directly
/// or through other references. Returns false when the tree must be rebuilt instead.
fn patchReferences(
    config: *Config,
    effective: *Value,
    key_path: []const u8,
    value: Value,
) Allocator.Error!bool {
    const c = config.cache.allocator();
    var unexpanded = config.unexpanded orelse return false;
    unexpanded.put(c, key_path, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath, error.NotATable, error.IndexOutOfRange => return false,
    };
    config.unexpanded = unexpanded;
    const set_key = try normalizeKey(c, key_path) orelse return false;
    var pending: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    try pending.put(c, set_key, {});
    try queue.append(c, set_key);
    while (queue.pop()) |key| {
        var it = config.dependents.iterator();
        while (it.next()) |entry| {
            // A reference to the key, to a key below it, or to a table holding it.
            const target = entry.key_ptr.*;
            if (!isUnder(target, key) and !isUnder(key, target)) continue;
            for (entry.value_ptr.items) |from| {
                const slot = try pending.getOrPut(c, from);
                if (!slot.found_existing) try queue.append(c, from);
            }
        }
    }
    // Back to the text as written, then expanded again.
    var stale = pending.keyIterator();
    while (stale.next()) |key| {
        const written = unexpanded.lookup(key.*) orelse continue;
        effective.put(c, key.*, try written.clone(c)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => return false,
        };
    }
    var expander: Expander = .{
        .config = config,
        .root = effective,
        .arena = c,
        .pending = &pending,
    };
    stale = pending.keyIterator();
    while (stale.next()) |key| _ = try expander.expand(key.*);
    return config.reference_problem == null;
}

/// Whether `key` is `prefix` or below it.
fn isUnder(key: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, key, prefix) and
        (key.len == prefix.len or key[prefix.len] == '.');
}

/// `key` spelled as `leafPaths` spells it, quoting only where needed; null when it is not
/// a path.
fn normalizeKey(arena: Allocator, key: []const u8) Allocator.Error!?[]const u8 {
    const segments = path.split(arena, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return null,
    };
    var joined: []const u8 = "";
    for (segments) |segment| joined = try path.join(arena, joined, segment);
    return joined;
}

/// How many `set`s may patch the effective tree before one rebuilds it.
const max_patches = 32;

/// Removes `key_path` from the `override` layer. Returns whether it was there.
pub fn unset(config: *Config, key_path: []const u8) bool {
    config.invalidate();
    return config.layers[@backingInt(Layer.override)].remove(key_path);
}

fn putEncoded(config: *Config, layer: Layer, key_path: []const u8, value: anytype) SetError!void {
    const a = config.arena.allocator();
    const encoded = try decoding.encode(a, value);
    try config.layers[@backingInt(layer)].put(a, key_path, encoded);
    config.invalidate();
}

/// What loading a file or a source can fail with.
pub const LoadError = Io.Dir.ReadFileAllocError || error{
    UnknownFormat,
    SyntaxError,
    SecretNotFound,
    IncludeCycle,
    InvalidInclude,
    /// A `Source` failed; `diag` names it and the error.
    SourceFailed,
    /// With `useMigrations`: a file whose version is not a number, is newer than the last
    /// migration's, or that a migration fails on. `diag` names the file and says why.
    InvalidVersion,
    TooNew,
    MigrationFailed,
    /// An encrypted file, and no passphrase was given (`usePassphrase`).
    PassphraseRequired,
    /// An encrypted file the passphrase does not open, or one that was changed.
    WrongPassphrase,
    /// An encrypted file that is damaged, or of a kind this version cannot read.
    CorruptEncryption,
};

/// Reads `file_path` (relative to `dir`) and merges it into the `file` layer. The format
/// comes from the extension unless given. Parse errors are described in `diag`, with
/// `file` set, so `{f}` prints `path:line:column: message`.
pub fn loadFile(
    config: *Config,
    io: Io,
    dir: Io.Dir,
    file_path: []const u8,
    format: ?Format,
    diag: ?*Diagnostic,
) LoadError!void {
    var chain: std.ArrayList([]const u8) = .empty;
    defer chain.deinit(config.gpa);
    // A failure part way through an include tree loads none of it.
    const loaded = config.files.items.len;
    errdefer {
        for (config.files.items[loaded..]) |*file| file.arena.deinit();
        config.files.shrinkRetainingCapacity(loaded);
    }
    try config.loadIncluding(io, dir, file_path, format, diag, &chain, &config.files);
    try config.rebuildFiles();
}

/// Loads `file_path`, then each of its variants that exists, in order, each overriding
/// the files before it: for `app.toml` and `&.{ "production", "local" }`,
/// `app.production.toml` and then `app.local.toml`; for `.env`, `.env.production` and
/// `.env.local`, as dotenv tools and Rails environments do. Variants share the base
/// file's format. Returns how many variants were found; a missing base file is
/// `error.FileNotFound`, as for `loadFile`.
pub fn loadVariants(
    config: *Config,
    io: Io,
    dir: Io.Dir,
    file_path: []const u8,
    variants: []const []const u8,
    format: ?Format,
    diag: ?*Diagnostic,
) LoadError!usize {
    try config.loadFile(io, dir, file_path, format, diag);
    const named = format orelse Format.fromPath(file_path);
    var found: usize = 0;
    for (variants) |variant| {
        if (variant.len == 0) continue;
        const other = try variantPath(config.arena.allocator(), file_path, variant);
        dir.access(io, other, .{}) catch |err| {
            keepCancel(io, err);
            continue;
        };
        try config.loadFile(io, dir, other, named, diag);
        found += 1;
    }
    return found;
}

/// `app.toml` with `local` is `app.local.toml`; `.env` with `local` is `.env.local`.
pub fn variantPath(
    arena: Allocator,
    file_path: []const u8,
    variant: []const u8,
) Allocator.Error![]const u8 {
    const base = std.fs.path.basename(file_path);
    if (std.mem.eql(u8, base, ".env") or std.mem.startsWith(u8, base, ".env.")) {
        return std.mem.concat(arena, u8, &.{ file_path, ".", variant });
    }
    const ext = std.fs.path.extension(base);
    const stem = file_path[0 .. file_path.len - ext.len];
    return std.mem.concat(arena, u8, &.{ stem, ".", variant, ext });
}

/// Appends `file_path` to `out` after the files it includes, which it overrides.
fn loadIncluding(
    config: *Config,
    io: Io,
    dir: Io.Dir,
    file_path: []const u8,
    format: ?Format,
    diag: ?*Diagnostic,
    chain: *std.ArrayList([]const u8),
    out: *std.ArrayList(FileSource),
) LoadError!void {
    // Compared without `.` and `..`, so `./a.toml` from `a.toml` is the same file.
    const resolved = try std.fs.path.resolveAlloc(config.gpa, &.{file_path});
    defer config.gpa.free(resolved);
    for (chain.items, 0..) |pending, i| {
        if (!std.mem.eql(u8, pending, resolved)) continue;
        const a = config.messages();
        var cycle: std.ArrayList(u8) = .empty;
        for (chain.items[i..]) |link| {
            try cycle.appendSlice(a, link);
            try cycle.appendSlice(a, " -> ");
        }
        try cycle.appendSlice(a, resolved);
        if (diag) |d| d.* = .{ .key = config.include_key.?, .message = cycle.items };
        return error.IncludeCycle;
    }
    var file = try config.readFile(io, dir, file_path, format, out.items.len > 0, diag);
    errdefer file.arena.deinit();
    file.included = chain.items.len > 0;
    if (config.include_key) |key| if (file.tree.table.fetchOrderedRemove(key)) |entry| {
        try chain.append(config.gpa, resolved);
        defer _ = chain.pop();
        const includes: []const Value = switch (entry.value) {
            .string => &.{entry.value},
            .array => |list| list.items,
            else => &.{.null},
        };
        for (includes) |include| {
            if (include != .string) {
                if (diag) |d| d.* = .{ .key = key, .message = "expected a file name or a list" };
                return error.InvalidInclude;
            }
            // Relative to the including file, as a C `#include "..."` is.
            const base = std.fs.path.dirname(file_path) orelse "";
            const a = file.arena.allocator();
            const target = if (std.fs.path.isAbsolute(include.string) or base.len == 0)
                include.string
            else
                try joinPath(a, base, include.string);
            try config.loadIncluding(io, dir, target, null, diag, chain, out);
        }
    };
    try out.append(config.gpa, file);
}

/// Turns on includes: a file's top-level `key` (a file name or a list of them) loads
/// those files first, relative to the including file, so the including file overrides
/// them. Each keeps its own provenance in `explain`; a cycle is `error.IncludeCycle`, with
/// the chain of files in `diag`. Off by default, since `include` may be a setting.
pub fn useIncludes(config: *Config, key: []const u8) Allocator.Error!void {
    config.include_key = try config.arena.allocator().dupe(u8, key);
}

/// Reads files written for earlier versions as if they were written for this one: each file
/// loaded from here on (`loadFile`, `loadVariants`, `loadDir`, and what they include) goes
/// through `migrations` in memory, by the version it says it has, before its secrets are
/// expanded. The files stay as they are: `cfg.migrate.plan` says what to write. One newer
/// than the last migration is `error.TooNew`. The version key itself is taken out, so the
/// settings type need not have it; `setInFile` gives a file without one the current
/// version, and refuses a file that is behind. `migrations` is borrowed.
///
/// Text and sources (`loadText`, `loadReader`, `loadFrom`) are the program's own and are not
/// migrated, nor are environment variables and flags: bind an old name to a new key
/// (`bindEnv`).
pub fn useMigrations(
    config: *Config,
    migrations: []const migrate.Migration,
    options: migrate.Options,
) void {
    config.migrations = .{ .migrations = migrations, .options = options };
}

/// Brings `tree`, read from `file`, up to date (`useMigrations`). `partial` says it is laid
/// over others. Returns whether the file is behind.
fn bringUp(
    config: *Config,
    a: Allocator,
    tree: *Value,
    file: []const u8,
    partial: bool,
    diag: ?*Diagnostic,
) (error{ InvalidVersion, TooNew, MigrationFailed } || Allocator.Error)!bool {
    var reading = config.migrations orelse return false;
    const options = &reading.options;
    options.profiles_key = options.profiles_key orelse config.profiles_key;
    return reading.read(reading, a, tree, partial, diag) catch |err| {
        // The file's arena goes with the failure.
        if (diag) |d| {
            const m = config.messages();
            d.* = .{
                .key = try m.dupe(u8, d.key),
                .message = try m.dupe(u8, d.message),
                .file = try m.dupe(u8, file),
            };
        }
        return switch (err) {
            error.NotATable => unreachable, // `parseSource` checked.
            else => |e| e,
        };
    };
}

/// Whether `tree` names files to include, which are loaded below it.
fn includesFiles(config: *const Config, tree: Value) bool {
    const value = tree.table.get(config.include_key orelse return false) orelse return false;
    return value != .array or value.array.items.len > 0;
}

/// Reads and parses one file into a new `FileSource`; `over` says others are below it.
fn readFile(
    config: *Config,
    io: Io,
    dir: Io.Dir,
    file_path: []const u8,
    format: ?Format,
    over: bool,
    diag: ?*Diagnostic,
) LoadError!FileSource {
    // An encrypted file names its format inside; `app.toml.enc` is decided on reading.
    const sealed = std.mem.endsWith(u8, file_path, ".enc");
    const named = format orelse Format.fromPath(file_path) orelse
        if (sealed) null else return error.UnknownFormat;
    var arena: std.heap.ArenaAllocator = .init(config.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // The clock first, then the stamp, then the bytes: a write in the bytes' tick lands
    // after the clock was read, so an early reading errs toward racy, never away.
    const read_at = Io.Clock.real.now(io).nanoseconds;
    // Taken before reading, so a write racing the read shows up as a change later.
    var stamp = stampOf(io, dir, file_path);
    var source: []const u8 = try dir.readFileAlloc(io, file_path, a, .limited(max_file_size));
    if (stamp) |*s| {
        std.crypto.hash.sha2.Sha256.hash(source, &s.digest, .{});
        s.racy = racy(s.mtime, read_at);
    }
    var f = named orelse .toml;
    // A decrypted file's text, wiped once parsed, on every path.
    var plaintext: ?[]u8 = null;
    defer if (plaintext) |text| std.crypto.secureZero(u8, text);
    if (encrypted.isEncrypted(source)) {
        const passphrase = config.passphrase orelse return error.PassphraseRequired;
        const opened = encrypted.decrypt(io, a, source, passphrase) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Canceled => error.Canceled,
                error.WrongPassphrase => error.WrongPassphrase,
                else => error.CorruptEncryption,
            };
        };
        plaintext = opened.plaintext;
        source = opened.plaintext;
        f = format orelse opened.format;
    } else if (named == null) {
        return error.UnknownFormat;
    }
    var tree = config.parseSource(a, source, f, diag) catch |err| {
        // The caller's path may be gone by the time the diagnostic is read.
        if (err == error.SyntaxError) if (diag) |d| {
            d.file = config.messages().dupe(u8, file_path) catch "";
        };
        return err;
    };
    const partial = over or config.includesFiles(tree);
    const behind = try config.bringUp(a, &tree, file_path, partial, diag);
    if (plaintext != null) {
        // Parsers may borrow strings from the text, which is about to be wiped.
        tree = try tree.clone(a);
        source = "";
        // Everything in an encrypted file is treated as secret.
        var leaves: std.ArrayList([]const u8) = .empty;
        try tree.leafPaths(a, "", &leaves);
        for (leaves.items) |leaf| try config.markSecret(leaf);
    }
    try config.expandSecrets(io, a, &tree, diag);
    const name = try a.dupe(u8, file_path);
    // `arena` is copied last: what was allocated through `a` is in it only from here on.
    return .{
        .arena = arena,
        .name = name,
        .tree = tree,
        .format = f,
        .from = .{ .file = dir },
        .stamp = stamp,
        .text = source,
        .behind = behind,
    };
}

/// For a failure not passed on: a cancel comes only once, so one among them is asked for
/// again, and the next call that can be canceled is.
fn keepCancel(io: Io, err: anyerror) void {
    if (err == error.Canceled) io.recancel();
}

fn stampOf(io: Io, dir: Io.Dir, file_path: []const u8) ?FileSource.Stamp {
    const stat = dir.statFile(io, file_path, .{}) catch |err| {
        keepCancel(io, err);
        return null;
    };
    return .{ .size = stat.size, .mtime = stat.mtime.nanoseconds, .inode = stat.inode };
}

/// How close to the moment a file was read its modification time may be for `changed`
/// to compare its bytes as well as its `stat`. File systems keep modification times in
/// ticks (a kernel tick on Linux, about 16 ms on Windows, 2 s on FAT) and give a deleted
/// file's inode number to the next file made, so a second write of the same size within
/// one tick, by rename as `writeAtomic` does, can leave all three as they were. Git calls
/// such an index entry racily clean, and handles it the same way.
pub const racy_window_ns: i96 = 2 * std.time.ns_per_s;

fn racy(mtime: i96, now: i96) bool {
    return mtime + racy_window_ns >= now;
}

/// Whether a file `loadFile` or `loadDir` read (an included one too) has changed on disk
/// since: its size, modification time, or inode differs, or it is gone. Usually one
/// `stat` per file, nothing read; a file modified within `racy_window_ns` of being read
/// is also read and its bytes compared, until a look after the window finds them the
/// same. For a watch loop without threads, call it on a timer and `reload` when it says
/// so, or use `cfg.watch`. Text from `loadText` and `loadReader` never changes; a
/// `Source` changed when its `changed` says so (all of them are asked).
pub fn changed(config: *Config, io: Io) bool {
    var any = false;
    for (config.files.items) |file| switch (file.from) {
        .source => |source| if (source.changed) |f| {
            any = f(source.context, io) or any;
        },
        .text, .file => {},
    };
    return any or config.filesChanged(io);
}

fn filesChanged(config: *Config, io: Io) bool {
    for (config.files.items) |*file| switch (file.from) {
        .file => |dir| {
            const now = stampOf(io, dir, file.name) orelse return true;
            const then = &(file.stamp orelse return true);
            if (!now.sameFile(then.*)) return true;
            if (!then.racy) continue;
            // Taken before reading: once past the window, bytes found the same were
            // there since the tick in question, and later writes move the stamp.
            const settled = !racy(then.mtime, Io.Clock.real.now(io).nanoseconds);
            if (!sameBytes(io, dir, file.name, then.digest)) return true;
            if (settled) then.racy = false;
        },
        .text, .source => {},
    };
    return false;
}

/// Whether the file holds bytes of `digest`; unreadable counts as not.
fn sameBytes(io: Io, dir: Io.Dir, file_path: []const u8, digest: [32]u8) bool {
    var file = dir.openFile(io, file_path, .{}) catch |err| {
        keepCancel(io, err);
        return false;
    };
    defer file.close(io);
    var reader_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &reader_buf);
    var buf: [4096]u8 = undefined;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var total: u64 = 0;
    while (true) {
        const n = reader.interface.readSliceShort(&buf) catch {
            if (reader.err) |err| keepCancel(io, err);
            return false;
        };
        if (n == 0) break;
        total += n;
        if (total > max_file_size) return false;
        hash.update(buf[0..n]);
    }
    return std.mem.eql(u8, &hash.finalResult(), &digest);
}

/// Lets `loadFile` open files encrypted with `encrypted.encrypt` (`termancy cfg encrypt`).
/// Their keys are all marked secret, so `write` redacts them. The decrypted text is wiped
/// once parsed and not kept, so `locateDiagnostic` does not point into such a file (nor
/// quote it); the values themselves stay in memory as any configuration does.
/// `passphrase` is borrowed: keep it alive, ideally in memory from `sys.secure`, as
/// long as files may load.
pub fn usePassphrase(config: *Config, passphrase: []const u8) void {
    config.passphrase = passphrase;
}

/// Reads configuration in `format` from `reader` and merges it into the `file` layer,
/// attributing its keys to `name`. JSON is parsed as it streams in, and YAML a top-level
/// entry at a time, without holding the whole text; other formats are read whole first.
/// `reload` keeps what this read.
pub fn loadReader(
    config: *Config,
    name: []const u8,
    reader: *Io.Reader,
    format: Format,
    diag: ?*Diagnostic,
) (error{ SyntaxError, ReadFailed, StreamTooLong } || Allocator.Error)!void {
    var arena: std.heap.ArenaAllocator = .init(config.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const tree = if (format == .json or format == .yaml) blk: {
        const parsed = if (format == .json)
            try json.parseReader(a, reader, diag)
        else
            try yaml.parseReader(a, config.gpa, reader, max_file_size, diag);
        if (parsed != .table) {
            const message = "a configuration file must hold a table at the top level";
            Diagnostic.report(diag, "", 0, message);
            return error.SyntaxError;
        }
        break :blk withoutReference(parsed);
    } else blk: {
        const source = try reader.allocRemaining(a, .limited(max_file_size));
        break :blk try config.parseSource(a, source, format, diag);
    };
    const owned_name = try a.dupe(u8, name);
    try config.files.append(config.gpa, .{
        .arena = arena,
        .name = owned_name,
        .tree = tree,
        .format = format,
        .from = .text,
    });
    try config.rebuildFiles();
}

/// Merges what `source` loads into the `file` layer, above the files loaded before it.
/// Secret references in it are resolved, as in a file.
pub fn loadFrom(config: *Config, io: Io, source: Source, diag: ?*Diagnostic) LoadError!void {
    var file = try config.readSource(io, source, diag);
    errdefer file.arena.deinit();
    try config.files.append(config.gpa, file);
    try config.rebuildFiles();
}

fn readSource(config: *Config, io: Io, source: Source, diag: ?*Diagnostic) LoadError!FileSource {
    var arena: std.heap.ArenaAllocator = .init(config.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var local: Diagnostic = .{};
    const loaded = source.load(source.context, io, a, &local) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (diag) |d| d.* = .{
            .key = try config.messages().dupe(u8, source.name),
            .message = try std.fmt.allocPrint(config.messages(), "{s}{s}{s}", .{
                @errorName(err),
                if (local.message.len > 0) ": " else "",
                local.message,
            }),
        };
        return error.SourceFailed;
    };
    if (loaded != .table) {
        if (diag) |d| d.* = .{
            .key = try config.messages().dupe(u8, source.name),
            .message = "a configuration source must load a table",
        };
        return error.SourceFailed;
    }
    var tree = withoutReference(loaded);
    try config.expandSecrets(io, a, &tree, diag);
    const name = try a.dupe(u8, source.name);
    return .{
        .arena = arena,
        .name = name,
        .tree = tree,
        .format = .json,
        .from = .{ .source = source },
    };
}

/// How INI files and sources are read from the next load on: `.{ .repeated = .list }`
/// keeps every value of a key given more than once, for list fields; a field that is not
/// a list, given twice, then fails to decode, naming the key.
pub fn useIni(config: *Config, options: ini.ParseOptions) void {
    config.ini_options = options;
}

/// Parses `source` and merges it into the `file` layer, attributing its keys to `name`.
/// A dotenv source may expand variables from the environment given to `useEnv`.
pub fn loadText(
    config: *Config,
    name: []const u8,
    source: []const u8,
    format: Format,
    diag: ?*Diagnostic,
) (error{SyntaxError} || Allocator.Error)!void {
    var arena: std.heap.ArenaAllocator = .init(config.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const tree = try config.parseSource(a, source, format, diag);
    const owned_name = try a.dupe(u8, name);
    const text = try a.dupe(u8, source);
    try config.files.append(config.gpa, .{
        .arena = arena,
        .name = owned_name,
        .tree = tree,
        .format = format,
        .from = .text,
        .text = text,
    });
    try config.rebuildFiles();
}

/// Deprecated: use `loadText`.
pub const loadSource = loadText;

fn parseSource(
    config: *Config,
    a: Allocator,
    source: []const u8,
    format: Format,
    diag: ?*Diagnostic,
) (error{SyntaxError} || Allocator.Error)!Value {
    const parsed = switch (format) {
        .dotenv => dotenv.parseWith(a, source, diag, .{ .environ = config.environ }),
        .ini => ini.parseWith(a, source, diag, options: {
            var options = config.ini_options;
            options.ignore_key_case = options.ignore_key_case or options.ignore_case or
                config.case_insensitive;
            break :options options;
        }),
        else => format.parse(a, source, diag),
    };
    const tree = parsed catch |err| {
        // A message the parser allocated (ZON's) would go with the source's arena.
        if (diag) |d| d.message = try config.messages().dupe(u8, d.message);
        return err;
    };
    if (tree != .table) {
        Diagnostic.report(diag, "", 0, "a configuration file must hold a table at the top level");
        return error.SyntaxError;
    }
    return withoutReference(tree);
}

/// `tree`, a table, without the schema it names for editors (`"$schema"`), which is no
/// setting.
fn withoutReference(tree: Value) Value {
    var out = tree;
    const name = tree.table.get(schema.reference_key) orelse return tree;
    if (name == .string) _ = out.table.orderedRemove(schema.reference_key);
    return out;
}

/// Rebuilds the `file` layer and its sources from `files`, in load order.
fn rebuildFiles(config: *Config) Allocator.Error!void {
    _ = config.file_arena.reset(.retain_capacity);
    const a = config.file_arena.allocator();
    const layer = @backingInt(Layer.file);
    config.layers[layer] = .empty_table;
    config.sources[layer] = .empty;
    for (config.files.items) |file| {
        try config.mergeInto(a, &config.layers[layer], file.tree);
        var leaves: std.ArrayList([]const u8) = .empty;
        try file.tree.leafPaths(a, "", &leaves);
        for (leaves.items) |leaf| try config.sources[layer].put(a, leaf, file.name);
    }
    config.invalidate();
}

/// Loads every file in the directory `sub_path` of `dir` whose extension names a format,
/// in name order, as one `loadFile` each: the `conf.d` pattern. Files starting with `.`,
/// directories, and other extensions are skipped. Returns how many files were loaded; a
/// missing directory is `error.FileNotFound`.
pub fn loadDir(
    config: *Config,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    diag: ?*Diagnostic,
) (LoadError || Io.Dir.OpenError || Io.Dir.Iterator.Error)!usize {
    var opened = try dir.openDir(io, sub_path, .{ .iterate = true });
    defer opened.close(io);
    const scratch = config.cache.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = opened.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or entry.name.len == 0 or entry.name[0] == '.') continue;
        if (Format.fromPath(entry.name) == null) continue;
        try names.append(scratch, try joinPath(scratch, sub_path, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| try config.loadFile(io, dir, name, null, diag);
    return names.items.len;
}

/// Reads every file `loadFile` and `loadDir` loaded again, following their includes as
/// they are now, and returns what changed in the effective configuration, sorted by key, in
/// `arena`. Sources given to `loadText` keep their contents. If any file fails to read or
/// parse, nothing changes and the error is returned, described in `diag` until the next
/// `reload`. What was loaded before is freed, so reloading over and over does not grow.
/// Watching for changes stays the caller's: call this from a timer, a signal handler's
/// flag, or a file-change notification.
pub fn reload(
    config: *Config,
    io: Io,
    arena: Allocator,
    diag: ?*Diagnostic,
) (LoadError || Allocator.Error)![]const differ.Change {
    _ = config.reload_messages.reset(.retain_capacity);
    config.reloading = true;
    defer config.reloading = false;
    const before = try (try config.resolve()).clone(arena);
    // Built beside the loaded files, then swapped in; given text moves across unread.
    var fresh: std.ArrayList(FileSource) = .empty;
    defer fresh.deinit(config.gpa);
    errdefer for (fresh.items) |*file| if (file.from != .text) file.arena.deinit();
    var chain: std.ArrayList([]const u8) = .empty;
    defer chain.deinit(config.gpa);
    for (config.files.items) |file| switch (file.from) {
        .text => try fresh.append(config.gpa, file),
        .file => |dir| if (!file.included) {
            try config.loadIncluding(io, dir, file.name, file.format, diag, &chain, &fresh);
        },
        .source => |source| {
            var again = try config.readSource(io, source, diag);
            errdefer again.arena.deinit();
            try fresh.append(config.gpa, again);
        },
    };
    std.mem.swap(std.ArrayList(FileSource), &config.files, &fresh);
    for (fresh.items) |*file| if (file.from != .text) file.arena.deinit();
    fresh.clearRetainingCapacity();
    try config.rebuildFiles();
    const after = try (try config.resolve()).clone(arena);
    return differ.diff(arena, before, after);
}

// -- Editing files ---------------------------------------------------------------------

/// Where `setInFile` and `unsetInFile` write, and what they may do.
pub const FileEditOptions = struct {
    /// The file to change: one loaded (as `loadFile` was given its path), or another path,
    /// relative to the working directory, which is created (with its directories) and
    /// then loaded over the other files. Null: the file loaded last that sets the key,
    /// else the file loaded last.
    file: ?[]const u8 = null,
    /// Where the change cannot be made in place, write the whole file in its format,
    /// losing its comments and layout, instead of failing with `error.NotEditable`. HCL
    /// cannot be written so, and fails all the same.
    rewrite: bool = false,
};

/// What `setInFile` and `unsetInFile` can fail with. `diag` says more for each of the
/// first three.
pub const FileEditError = error{
    /// The settings type refuses the value, or the file without the key.
    InvalidValue,
    /// The file cannot be changed: it is encrypted, was not read from a file, or the
    /// change cannot be made in place, and `rewrite` is off or the format (HCL) has no writer.
    NotEditable,
    /// No file is loaded, and `FileEditOptions.file` names none.
    NoFile,
} || LoadError || SetError || ReplaceError;

/// Sets `key_path` to `value` in a file and writes it, keeping its comments and layout
/// (`cfg.edit`), then reads the file's new contents into the `file` layer, as `reload`
/// would for that file alone. The file is the one `options` names, or the one that sets
/// the key (`FileEditOptions.file`). Nothing is written when the settings type `X`, with
/// the change, would refuse the configuration at that key (`error.InvalidValue`: a value
/// out of range or not of the field's type, a choice not offered, a key `X` does not
/// have) or when the change cannot be made in place (`error.NotEditable`, naming the
/// format) and `options.rewrite` is off. Problems elsewhere in the configuration do not
/// stop it. The write is atomic and keeps the file's permissions.
///
/// ```zig
/// config.setInFile(io, Settings, "server.port", 9090, .{}, &diag) catch |err| switch (err) {
///     error.InvalidValue, error.NotEditable => std.log.err("{f}", .{diag}),
///     else => return err,
/// };
/// ```
pub fn setInFile(
    config: *Config,
    io: Io,
    comptime X: type,
    key_path: []const u8,
    value: anytype,
    options: FileEditOptions,
    diag: ?*Diagnostic,
) FileEditError!void {
    var scratch: std.heap.ArenaAllocator = .init(config.gpa);
    defer scratch.deinit();
    const encoded = try decoding.encode(scratch.allocator(), value);
    const change: edit.Edit = .{ .set = .{ .key = key_path, .value = encoded } };
    _ = try config.editFile(io, X, scratch.allocator(), change, options, diag);
}

/// Removes `key_path` from a file, as `setInFile` sets one, so that a lower file or the
/// default applies again. Returns false, changing nothing, when the file does not set it.
pub fn unsetInFile(
    config: *Config,
    io: Io,
    comptime X: type,
    key_path: []const u8,
    options: FileEditOptions,
    diag: ?*Diagnostic,
) FileEditError!bool {
    var scratch: std.heap.ArenaAllocator = .init(config.gpa);
    defer scratch.deinit();
    return config.editFile(io, X, scratch.allocator(), .{ .unset = key_path }, options, diag);
}

fn editFile(
    config: *Config,
    io: Io,
    comptime X: type,
    s: Allocator,
    change: edit.Edit,
    options: FileEditOptions,
    diag: ?*Diagnostic,
) FileEditError!bool {
    const key = switch (change) {
        .set => |set_| set_.key,
        .unset => |k| k,
    };
    const index: ?usize = if (options.file) |name|
        config.loadedFile(name)
    else
        config.fileSetting(key) orelse config.lastFile() orelse return error.NoFile;
    const name = if (index) |i| config.files.items[i].name else options.file.?;
    const dir: Io.Dir = if (index) |i| switch (config.files.items[i].from) {
        .file => |d| d,
        .text, .source => return config.notEditable(diag, name, "not read from a file"),
    } else .cwd();
    const format = if (index) |i| config.files.items[i].format else Format.fromPath(name) orelse
        return config.notEditable(diag, name, "not a known format");
    // Another program that sets a key now would lose this one's, or this one's its.
    const held = try replace.hold(io, dir, name);
    defer if (held) |file| file.close(io);
    const source = dir.readFileAlloc(io, name, s, .limited(max_file_size)) catch |err|
        switch (err) {
            error.FileNotFound => if (index == null) "" else return err,
            else => return err,
        };
    if (encrypted.isEncrypted(source)) {
        return config.notEditable(diag, name, "encrypted");
    }
    // Read again rather than taken from the loaded tree, whose secrets are expanded.
    var tree = format.parse(s, source, diag) catch |err| {
        if (diag) |d| d.file = name;
        return err;
    };
    const over = if (index) |i| i > 0 else config.files.items.len > 0;
    var changes: []const edit.Edit = &.{change};
    if (config.migrations) |reading| if (tree == .table) {
        // What is written is of this version, so the file must be, or say, no other.
        if (reading.missingVersion(tree)) |version| {
            changes = try s.dupe(edit.Edit, &.{ change, version });
        }
        var current = try tree.clone(s);
        const behind = try config.bringUp(s, &current, name, over, diag);
        if (behind and tree.table.count() > 0) {
            return config.notEditable(diag, name, "from an earlier version: migrate it first");
        }
    };
    for (changes) |each| switch (each) {
        .set => |set_| try tree.put(s, set_.key, set_.value),
        .unset => |k| if (!tree.remove(k)) return false,
    };
    const edited = try edit.applyAll(s, format, source, changes) orelse edited: {
        // HCL has no writer to fall back on.
        if (format == .hcl) return config.notEditable(diag, name, "hcl cannot make this change: " ++
            "only literal attributes are set or removed, in place");
        // An empty file has no comments to lose.
        if (!options.rewrite and source.len > 0) {
            const message = try std.fmt.allocPrint(
                config.arena.allocator(),
                "{t} cannot make this change in place; " ++
                    "rewrite would write the whole file, losing its comments",
                .{format},
            );
            return config.notEditable(diag, name, message);
        }
        var out: Io.Writer.Allocating = .init(s);
        const written = if (format == .toml)
            toml.write(&out.writer, tree, .{ .inline_tables = try toml.inlineTables(s, source) })
        else
            format.write(&out.writer, tree);
        written catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.Unrepresentable => {
                return config.notEditable(diag, name, "the value cannot be written in it");
            },
        };
        break :edited out.written();
    };
    // In place of the file as loaded, to decode and to keep if it is written.
    var fresh = try config.fileFromText(io, dir, name, format, edited, over, diag);
    var displaced: ?FileSource = null;
    if (index) |i| {
        fresh.included = config.files.items[i].included;
        displaced = config.files.items[i];
        config.files.items[i] = fresh;
    } else {
        config.files.append(config.gpa, fresh) catch |err| {
            fresh.arena.deinit();
            return err;
        };
    }
    errdefer {
        if (index) |i| config.files.items[i] = displaced.? else _ = config.files.pop();
        fresh.arena.deinit();
        config.rebuildFiles() catch config.invalidate();
    }
    try config.rebuildFiles();
    try config.checkAt(X, s, change, name, diag);
    try replaceFile(io, dir, name, edited);
    const slot = &config.files.items[index orelse config.files.items.len - 1];
    slot.stamp = stampOf(io, dir, name);
    if (slot.stamp) |*stamp| {
        std.crypto.hash.sha2.Sha256.hash(edited, &stamp.digest, .{});
        stamp.racy = racy(stamp.mtime, Io.Clock.real.now(io).nanoseconds);
    }
    if (displaced) |*old| old.arena.deinit();
    return true;
}

/// Fails with the first problem decoding the effective tree as `X` finds at the key
/// `change` is about, above it, or below it.
fn checkAt(
    config: *Config,
    comptime X: type,
    s: Allocator,
    change: edit.Edit,
    file: []const u8,
    diag: ?*Diagnostic,
) (error{InvalidValue} || Allocator.Error)!void {
    var problems: std.ArrayList(Diagnostic) = .empty;
    var tree = try (try config.resolve()).clone(s);
    // A higher layer may set the key too; the value checked is the one written.
    const key = switch (change) {
        .set => |set_| key: {
            tree.put(s, set_.key, set_.value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Crossing a value a higher layer set: decoding the file's own is enough.
                error.InvalidPath, error.NotATable, error.IndexOutOfRange => {},
            };
            break :key set_.key;
        },
        .unset => |k| k,
    };
    const options: decoding.Options = .{ .unknown = .reject, .errors = &problems };
    _ = decoding.decode(X, s, tree, options, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
    for (problems.items) |problem| {
        const related = problem.key.len == 0 or isUnder(problem.key, key) or
            isUnder(key, problem.key);
        if (!related) continue;
        if (diag) |d| {
            const a = config.arena.allocator();
            d.* = .{
                .key = try a.dupe(u8, problem.key),
                .message = try a.dupe(u8, problem.message),
                .file = try a.dupe(u8, file),
            };
        }
        return error.InvalidValue;
    }
}

fn notEditable(
    config: *Config,
    diag: ?*Diagnostic,
    file: []const u8,
    message: []const u8,
) (error{NotEditable} || Allocator.Error) {
    const owned = try config.arena.allocator().dupe(u8, file);
    if (diag) |d| d.* = .{ .file = owned, .message = message };
    return error.NotEditable;
}

/// The loaded file called `name`, compared as paths without `.` and `..`.
fn loadedFile(config: *const Config, name: []const u8) ?usize {
    var buffer: [2][Io.Dir.max_path_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(std.mem.asBytes(&buffer));
    const wanted = std.fs.path.resolveAlloc(fba.allocator(), &.{name}) catch return null;
    for (config.files.items, 0..) |file, i| {
        if (file.from != .file) continue;
        const mark = fba.end_index;
        defer fba.end_index = mark;
        const have = std.fs.path.resolveAlloc(fba.allocator(), &.{file.name}) catch continue;
        if (std.mem.eql(u8, have, wanted)) return i;
    }
    return null;
}

/// The source loaded last that sets `key`, or a table holding it.
fn fileSetting(config: *const Config, key: []const u8) ?usize {
    var i = config.files.items.len;
    while (i > 0) {
        i -= 1;
        if (config.files.items[i].tree.lookup(key) != null) return i;
    }
    return null;
}

/// The file loaded last.
fn lastFile(config: *const Config) ?usize {
    var i = config.files.items.len;
    while (i > 0) {
        i -= 1;
        if (config.files.items[i].from == .file) return i;
    }
    return null;
}

/// `text`, as `readFile` would have read it from `name` in `dir`, in its own arena.
fn fileFromText(
    config: *Config,
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    format: Format,
    text: []const u8,
    over: bool,
    diag: ?*Diagnostic,
) LoadError!FileSource {
    var arena: std.heap.ArenaAllocator = .init(config.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const source = try a.dupe(u8, text);
    var tree = try config.parseSource(a, source, format, diag);
    const behind = try config.bringUp(a, &tree, name, over, diag);
    try config.expandSecrets(io, a, &tree, diag);
    // shortcut: the files it includes stay as loaded; `reload` follows a changed include.
    if (config.include_key) |key| _ = tree.table.orderedRemove(key);
    const owned_name = try a.dupe(u8, name);
    return .{
        .arena = arena,
        .name = owned_name,
        .tree = tree,
        .format = format,
        .from = .{ .file = dir },
        .text = source,
        .behind = behind,
    };
}

/// What `replaceFile` can fail with.
pub const ReplaceError = replace.Error;

/// Internal, for `migrate`: replaces `name` in `dir` (what it links to, for a link) with
/// `bytes` atomically, keeping its permissions, or creates it and its directories.
pub fn replaceFile(
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    bytes: []const u8,
) ReplaceError!void {
    return replace.file(io, dir, name, bytes, .default_file);
}

/// Where `findFile` looks.
pub const FindOptions = struct {
    /// The file name without extension.
    name: []const u8,
    /// Directories to search, in order. A leading `$VAR` or `~` is expanded from the
    /// environment given to `useEnv`; a directory whose variable is unset is skipped.
    dirs: []const []const u8 = &.{"."},
    /// Formats to try in each directory, in order.
    formats: []const Format = &.{ .toml, .yaml, .json, .zon, .dotenv, .jsonc, .ini },
    /// First look in the working directory and each directory above it, stopping after
    /// `$HOME` or the root, as git finds `.git` and cosmiconfig finds `.apprc`; then in
    /// `dirs`.
    upward: bool = false,
    /// Where `upward` starts, instead of the working directory.
    start: ?[]const u8 = null,
};

/// Returns the first existing `<dir>/<name><ext>`, or null. The path lives until `deinit`.
pub fn findFile(config: *Config, io: Io, options: FindOptions) Allocator.Error!?[]const u8 {
    if (options.upward) upward: {
        const a = config.arena.allocator();
        const start = Io.Dir.cwd().realPathFileAlloc(io, options.start orelse ".", a) catch
            break :upward;
        const home = if (config.environ) |environ| environ.get("HOME") else null;
        var dir: []const u8 = start;
        while (true) {
            if (try config.findIn(io, dir, options)) |found| return found;
            if (home) |h| if (std.mem.eql(u8, std.mem.trimEnd(u8, h, "/"), dir)) break;
            dir = std.fs.path.dirname(dir) orelse break;
        }
    }
    for (options.dirs) |dir_spec| {
        const dir = try config.expandDir(dir_spec) orelse continue;
        if (try config.findIn(io, dir, options)) |found| return found;
    }
    return null;
}

fn findIn(
    config: *Config,
    io: Io,
    dir: []const u8,
    options: FindOptions,
) Allocator.Error!?[]const u8 {
    const a = config.arena.allocator();
    for (options.formats) |format| {
        for (format.extensions()) |ext| {
            const name = try std.mem.concat(a, u8, &.{ options.name, ext });
            const candidate = try joinPath(a, dir, name);
            Io.Dir.cwd().access(io, candidate, .{}) catch |err| {
                keepCancel(io, err);
                continue;
            };
            return candidate;
        }
    }
    return null;
}

fn expandDir(config: *Config, dir: []const u8) Allocator.Error!?[]const u8 {
    const is_home = std.mem.eql(u8, dir, "~") or std.mem.startsWith(u8, dir, "~/");
    if (dir.len == 0 or (dir[0] != '$' and !is_home)) return dir;
    const environ = config.environ orelse return null;
    const name_end = if (is_home) 1 else std.mem.indexOfAny(u8, dir, "/\\") orelse dir.len;
    const name = if (is_home) "HOME" else dir[1..name_end];
    const value = environ.get(name) orelse return null;
    if (value.len == 0) return null;
    return try std.mem.concat(config.arena.allocator(), u8, &.{ value, dir[name_end..] });
}

/// Where `loadAppFile` looks.
pub const AppFileOptions = struct {
    /// The file the user named, with a flag such as `--config`; used as it is.
    path: ?[]const u8 = null,
    /// The environment variable naming the file when `path` is null (`"REPOS_CONFIG"`),
    /// read from the environment given to `useEnv`.
    env: ?[]const u8 = null,
    /// The file's name in the application's configuration directory.
    name: []const u8 = "config.toml",
    /// The format, when the extension does not say it.
    format: ?Format = null,
};

/// The file `loadAppFile` chose.
pub const AppFile = struct {
    /// Where the file is, or would be: where to write one when it was not found. Lives
    /// until `deinit`.
    path: []const u8,
    /// The file exists, and was loaded.
    found: bool,
};

/// What `loadAppFile` can fail with.
pub const AppFileError = LoadError || error{
    /// No file was named, and there is no configuration directory: no environment from
    /// `useEnv`, or no home directory in it.
    NoConfigDir,
};

/// Loads the application's own configuration file, or none: `options.path` when given,
/// else the file the variable `options.env` names, else `options.name` in the user's
/// configuration directory for `app`, as `sys.dirs` places it (`$XDG_CONFIG_HOME/<app>`
/// or `~/.config/<app>`; `~/Library/Application Support/<app>` on macOS;
/// `%APPDATA%\<app>` on Windows). A file that does not exist is not an error: `found` is
/// false, and `path` says where one would go. Call `useEnv` first.
///
/// ```zig
/// config.useEnv(environ);
/// const options: cfg.Config.AppFileOptions = .{ .path = flags.config, .env = "REPOS_CONFIG" };
/// const file = try config.loadAppFile(io, "repos", options, &diag);
/// if (!file.found) ... // first run: offer to write file.path
/// ```
pub fn loadAppFile(
    config: *Config,
    io: Io,
    app: []const u8,
    options: AppFileOptions,
    diag: ?*Diagnostic,
) AppFileError!AppFile {
    const a = config.arena.allocator();
    const named = options.path orelse if (options.env) |name| named: {
        const environ = config.environ orelse break :named null;
        break :named if (environ.get(name)) |value| if (value.len > 0) value else null else null;
    } else null;
    const file_path = if (named) |given| try a.dupe(u8, given) else path: {
        const environ = config.environ orelse return error.NoConfigDir;
        const os = @import("builtin").os.tag;
        const dir = try appConfigDir(a, environ, os, app) orelse return error.NoConfigDir;
        break :path try std.mem.concat(a, u8, &.{ dir, separator(os), options.name });
    };
    config.loadFile(io, .cwd(), file_path, options.format, diag) catch |err| switch (err) {
        error.FileNotFound => return .{ .path = file_path, .found = false },
        else => |e| return e,
    };
    return .{ .path = file_path, .found = true };
}

fn separator(os: std.Target.Os.Tag) []const u8 {
    return if (os == .windows) "\\" else "/";
}

/// The user's configuration directory for `app` on `os`, in `a`; null without a home.
/// Follows `sys.dirs`, which `cfg` does not import.
fn appConfigDir(
    a: Allocator,
    environ: *const std.process.Environ.Map,
    os: std.Target.Os.Tag,
    app: []const u8,
) Allocator.Error!?[]const u8 {
    const sep = separator(os);
    if (os == .windows) {
        if (absolute(os, environ.get("APPDATA"))) |dir| return try std.mem.concat(a, u8, &.{
            dir, sep, app,
        });
        const home = absolute(os, environ.get("USERPROFILE")) orelse return null;
        return try std.mem.concat(a, u8, &.{ home, "\\AppData\\Roaming\\", app });
    }
    if (absolute(os, environ.get("XDG_CONFIG_HOME"))) |dir| {
        return try std.mem.concat(a, u8, &.{ dir, sep, app });
    }
    const home = absolute(os, environ.get("HOME")) orelse return null;
    const middle = if (os.isDarwin()) "/Library/Application Support/" else "/.config/";
    return try std.mem.concat(a, u8, &.{ home, middle, app });
}

/// `value` when it is an absolute path on `os`.
fn absolute(os: std.Target.Os.Tag, value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    if (os != .windows) return if (v.len > 0 and v[0] == '/') v else null;
    const drive = v.len >= 3 and std.ascii.isAlphabetic(v[0]) and v[1] == ':' and
        (v[2] == '\\' or v[2] == '/');
    const unc = v.len >= 2 and (v[0] == '\\' or v[0] == '/') and (v[1] == '\\' or v[1] == '/');
    return if (drive or unc) v else null;
}

/// Activates a profile: the table at `profiles.<name>` in the file layer is merged above the
/// files. A profile that does not exist is not an error; `profileNames` lists those that do.
pub fn useProfile(config: *Config, name: ?[]const u8) Allocator.Error!void {
    config.profile = if (name) |n| try config.arena.allocator().dupe(u8, n) else null;
    config.invalidate();
}

/// The profiles defined in the loaded files.
pub fn profileNames(config: *Config) []const []const u8 {
    const files = config.layers[@backingInt(Layer.file)];
    const profiles = files.table.get(config.profiles_key) orelse return &.{};
    if (profiles != .table) return &.{};
    return profiles.table.keys();
}

/// Makes environment variables a source. Values are read when the effective tree is built,
/// so later changes to `environ` are seen. `environ` must outlive the `Config`.
pub fn useEnv(config: *Config, environ: *const std.process.Environ.Map) void {
    config.environ = environ;
    config.invalidate();
}

/// Looks up every key as `<PREFIX>_<KEY>` (see `path.toEnvName`): with prefix `APP`, the
/// key `server.port` is read from `APP_SERVER_PORT`. An empty prefix reads `SERVER_PORT`.
pub fn useEnvPrefix(config: *Config, prefix: []const u8) Allocator.Error!void {
    config.automatic_env = true;
    config.env_prefix = try config.arena.allocator().dupe(u8, prefix);
    config.invalidate();
}

/// Deprecated: use `useEnvPrefix`.
pub const automaticEnv = useEnvPrefix;

/// Reads `key_path` from the environment variable `env_name`. Takes precedence over the
/// automatic name.
pub fn bindEnv(config: *Config, key_path: []const u8, env_name: []const u8) Allocator.Error!void {
    const a = config.arena.allocator();
    try config.env_bindings.put(a, try a.dupe(u8, key_path), try a.dupe(u8, env_name));
    config.invalidate();
}

/// Binds every environment variable the keys of the settings type `X` name with `.env`, at
/// any depth: with `.port = .{ .env = "PORT" }`, the key `port` is read from `$PORT`, as
/// `bindEnv` does. `setDefaults` and `decode` call this.
pub fn bindEnvs(config: *Config, comptime X: type) Allocator.Error!void {
    for (comptime settings_.envBindings(X)) |binding| {
        if (config.env_bindings.contains(binding.key)) continue; // `bindEnv` wins.
        try config.bindEnv(binding.key, binding.env);
    }
}

/// Makes `key_paths` candidates for environment lookup even when no layer sets them, and
/// keys `bindFlags` binds. `setDefaults` and `decode` register their struct's keys.
pub fn registerKeys(config: *Config, key_paths: []const []const u8) Allocator.Error!void {
    const a = config.arena.allocator();
    for (key_paths) |key| {
        const gop = try config.known_keys.getOrPut(a, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = try a.dupe(u8, key);
            config.invalidate();
        }
    }
}

/// What `unknownEnv` passes over.
pub const UnknownEnvOptions = struct {
    /// Variables with the prefix that are not settings, such as the one naming the
    /// configuration file: names, or `glob` patterns (`APP_LOG_*`).
    ignore: []const []const u8 = &.{},
};

/// The environment variables with the `useEnvPrefix` prefix that no setting reads: typos
/// such as `APP_SERVR_PORT`, each a diagnostic whose key is `$` and the name, and whose
/// message suggests the closest variable that is read. A variable is read when it is
/// the name of a registered key (`register`, `initFor`, `decode`), of a key any layer
/// sets, or one a key is bound to. Empty without a prefix, an environment, or registered
/// keys, as then any variable may be meant. In `arena`.
pub fn unknownEnv(
    config: *Config,
    arena: Allocator,
    options: UnknownEnvOptions,
) Allocator.Error![]const Diagnostic {
    const environ = config.environ orelse return &.{};
    if (!config.automatic_env or config.env_prefix.len == 0) return &.{};
    if (config.known_keys.count() == 0) return &.{};
    var candidates: std.ArrayList([]const u8) = .empty;
    try (try config.resolve()).leafPaths(arena, "", &candidates);
    try candidates.appendSlice(arena, config.known_keys.keys());
    var read: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (candidates.items) |key| {
        const name = config.env_bindings.get(key) orelse
            try path.toEnvName(arena, config.env_prefix, key);
        try read.put(arena, name, {});
    }
    for (config.env_bindings.values()) |name| try read.put(arena, name, {});
    const prefix = try path.toEnvName(arena, config.env_prefix, "");
    var out: std.ArrayList(Diagnostic) = .empty;
    for (environ.keys()) |name| {
        if (!std.mem.startsWith(u8, name, prefix) or read.contains(name)) continue;
        for (options.ignore) |pattern| {
            if (decoding.glob(pattern, name)) break;
        } else {
            const upper = try std.ascii.allocUpperString(arena, name);
            const near = if (read.contains(upper)) upper else path.suggest(upper, read.keys());
            try out.append(arena, .{
                .key = try std.mem.concat(arena, u8, &.{ "$", name }),
                .message = if (near) |n|
                    try std.fmt.allocPrint(arena, "no setting reads it; did you mean ${s}?", .{n})
                else
                    "no setting reads it",
            });
        }
    }
    return out.items;
}

/// How `bindFlags` turns flag names into keys.
pub const BindOptions = struct {
    /// Prepended to every flag name, with a `.`.
    prefix: []const u8 = "",
    /// How a flag's name becomes a key: `.snake_case` maps `dry-run` to `dry_run`,
    /// `.preserve` keeps it, as `cli`'s `.naming = .preserve` keeps a field's name.
    naming: Naming = .snake_case,
    /// Deprecated: use `.naming = .preserve` for false. False wins over `naming`.
    snake_case: bool = true,

    pub const Naming = enum { snake_case, preserve };
};

/// Loads command-line flags into the `flag` layer. `records` is any slice whose elements
/// have `name` and `value` text fields, such as `cli.Context.changedFlags()`. A name that
/// occurs more than once becomes an array. Values are typed by `cfg.infer`.
///
/// A record's key is its optional `key` field when set (for a `cli` flag, its field's path
/// below a command's `.settings` or in its group, such as `"fetch.concurrency"`; a key a
/// settings type renamed is followed to its new name), else its name. Once the
/// configuration knows its keys (`register`, `decode`, or `registerKeys`; before or after
/// this call), a record whose key is none of them is left out: `--config` or `--verbose`
/// do not become settings.
pub fn bindFlags(config: *Config, records: anytype, options: BindOptions) SetError!void {
    try config.nameFlags(records, options);
    try config.bindRecords(records, options, true);
}

fn bindRecords(
    config: *Config,
    records: anytype,
    options: BindOptions,
    filter: bool,
) SetError!void {
    const a = config.arena.allocator();
    const batch = config.bound_flags.items.len;
    for (records) |record| {
        const key: ?[]const u8 = if (@hasField(@TypeOf(record), "key")) record.key else null;
        try config.bound_flags.append(a, .{
            .name = try a.dupe(u8, record.name),
            .value = try a.dupe(u8, record.value),
            .key = if (key) |k| try a.dupe(u8, k) else null,
            .options = options,
            .filter = filter,
            .batch = batch,
        });
    }
    config.rebuildFlags() catch |err| {
        // Records that cannot be bound are not kept: the layer is as it was.
        config.bound_flags.shrinkRetainingCapacity(batch);
        try config.rebuildFlags();
        return err;
    };
}

/// A flag record `bindFlags` or `setFlag` bound, kept so the flag layer can be built again
/// once a settings type says which keys are settings and what they are called.
const BoundFlag = struct {
    name: []const u8,
    value: []const u8,
    key: ?[]const u8,
    options: BindOptions,
    filter: bool,
    /// Records bound by one call share it: a key they repeat holds a list; a later call's
    /// value replaces an earlier one's.
    batch: usize,
};

/// Builds the flag layer from `bound_flags` with the keys known now.
fn rebuildFlags(config: *Config) SetError!void {
    const a = config.arena.allocator();
    const layer = @backingInt(Layer.flag);
    config.layers[layer] = .empty_table;
    config.sources[layer] = .empty;
    const filtering = config.known_keys.count() > 0;
    var flags: Value = .empty_table;
    for (config.bound_flags.items, 0..) |record, i| {
        const key = config.keyOfPath(record.key) orelse try flagKey(a, record.options, record.name);
        if (!(record.filter and filtering and !config.isKnown(key))) {
            const value = scalar.infer(record.value);
            if (flags.lookup(key)) |existing| {
                var array: Array = if (existing == .array) existing.array else .empty;
                if (existing != .array) try array.append(a, existing);
                try array.append(a, value);
                try flags.put(a, key, .{ .array = array });
            } else {
                try flags.put(a, key, value);
            }
            try config.sources[layer].put(a, key, try std.mem.concat(a, u8, &.{ "--", record.name }));
        }
        const last = i + 1 == config.bound_flags.items.len or
            config.bound_flags.items[i + 1].batch != record.batch;
        if (last) {
            try config.layers[layer].merge(a, flags);
            flags = .empty_table;
        }
    }
    config.invalidate();
}

/// Sets one flag-layer value from text.
pub fn setFlag(config: *Config, key_path: []const u8, text: []const u8) SetError!void {
    const Record = struct { name: []const u8, value: []const u8, key: ?[]const u8 };
    const record = [_]Record{.{ .name = key_path, .value = text, .key = key_path }};
    // It names its key, so it binds whether or not the key is known.
    try config.bindRecords(&record, .{ .naming = .preserve }, false);
}

/// Whether `key` is a registered key or the table above some.
fn isKnown(config: *const Config, key: []const u8) bool {
    for (config.known_keys.keys()) |known| if (isUnder(known, key)) return true;
    return false;
}

fn flagKey(a: Allocator, options: BindOptions, name: []const u8) Allocator.Error![]const u8 {
    const key = try a.dupe(u8, name);
    if (options.naming == .snake_case and options.snake_case) {
        std.mem.replaceScalar(u8, key, '-', '_');
    }
    if (options.prefix.len == 0) return key;
    return std.mem.concat(a, u8, &.{ options.prefix, ".", key });
}

/// `cfg.Merge`, beside `setMerge`, which takes it.
pub const Merge = settings_.Merge;

/// Sets how the lists at `key_path` combine across files and layers. A settings type's keys
/// can say the same (`.plugins = .{ .merge = .append }`), applied by `setDefaults`.
pub fn setMerge(config: *Config, key_path: []const u8, strategy: Merge) Allocator.Error!void {
    const a = config.arena.allocator();
    switch (strategy) {
        .append => try config.appends.put(a, try a.dupe(u8, key_path), {}),
        .replace => _ = config.appends.orderedRemove(key_path),
    }
    try config.rebuildFiles();
}

/// `dst.merge(src)`, except that the lists at `append` keys are concatenated, and a choice
/// `src` names another variant of replaces `dst`'s.
fn mergeInto(config: *Config, a: Allocator, dst: *Value, src: Value) Allocator.Error!void {
    for (config.choices.keys()) |key| {
        const lower = dst.lookup(key) orelse continue;
        const higher = src.lookup(key) orelse continue;
        if (lower != .table or higher != .table or sameVariant(lower, higher)) continue;
        dst.put(a, key, .empty_table) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `lookup` found it a table in `dst`.
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => unreachable,
        };
    }
    var combined: std.ArrayList(struct { []const u8, Array }) = .empty;
    for (config.appends.keys()) |key| {
        const lower = dst.lookup(key) orelse continue;
        const higher = src.lookup(key) orelse continue;
        if (lower != .array or higher != .array) continue;
        var list: Array = .empty;
        try list.appendSlice(a, lower.array.items);
        for (higher.array.items) |item| try list.append(a, try item.clone(a));
        try combined.append(a, .{ key, list });
    }
    try dst.merge(a, src);
    for (combined.items) |entry| {
        dst.put(a, entry[0], .{ .array = entry[1] }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `lookup` found the key in `dst` before the merge, and merging keeps tables.
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => unreachable,
        };
    }
}

/// Whether every variant `higher` names, `lower` names too.
fn sameVariant(lower: Value, higher: Value) bool {
    for (higher.table.keys()) |key| if (!lower.table.contains(key)) return false;
    return true;
}

/// Makes keys compare without regard to ASCII case, as viper does: `Server.Port` in a file,
/// `server.port` in a call, and `SERVER_PORT` from the environment are one key. The
/// effective tree's keys are all lower-cased, so they no longer round-trip as written; for
/// that reason it is off by default. Sources keep their case in `write(.{ .layer })`.
///
/// It applies to every source, loaded before or after, with one exception: INI files and
/// texts are folded as they are read (so `[Build]` and `[build]` add to one list under
/// `useIni(.{ .repeated = .list })`), and those loaded before this call were read with
/// their case, so their repeated keys in sections that differ only in case do not
/// combine. Call it before loading INI.
pub fn useCaseInsensitiveKeys(config: *Config) void {
    config.case_insensitive = true;
    config.invalidate();
}

/// Deprecated: use `useCaseInsensitiveKeys`.
pub const ignoreKeyCase = useCaseInsensitiveKeys;

/// `key_path` as the effective tree spells it: lower-cased when keys ignore case. In the
/// cache arena, so call it after `resolve`.
fn foldKey(config: *Config, key_path: []const u8) Allocator.Error![]const u8 {
    if (!config.case_insensitive) return key_path;
    return std.ascii.allocLowerString(config.cache.allocator(), key_path);
}

/// `tree` with every table key lower-cased when keys ignore case; keys that then collide
/// merge, the later winning.
fn foldTree(config: *Config, a: Allocator, tree: Value) Allocator.Error!Value {
    if (!config.case_insensitive) return tree;
    switch (tree) {
        .table => |t| {
            var out: Value = .empty_table;
            var it = t.iterator();
            while (it.next()) |entry| {
                var one: Value = .empty_table;
                const key = try std.ascii.allocLowerString(a, entry.key_ptr.*);
                try one.table.put(a, key, try config.foldTree(a, entry.value_ptr.*));
                try out.merge(a, one);
            }
            return out;
        },
        .array => |items| {
            var out: Array = .empty;
            for (items.items) |item| try out.append(a, try config.foldTree(a, item));
            return .{ .array = out };
        },
        else => return tree,
    }
}

/// Marks `key_path` as secret: `write` redacts it, and every reference that expands it.
pub fn markSecret(config: *Config, key_path: []const u8) Allocator.Error!void {
    if (config.secrets.contains(key_path)) return;
    const a = config.arena.allocator();
    try config.secrets.put(a, try a.dupe(u8, key_path), {});
    // References that expanded it earlier were recorded as plain; a rebuild redacts them.
    config.invalidate();
}

/// Whether the value at `key` is or holds a secret: the key or a table above it is secret,
/// or a reference copied a secret into it.
fn holdsSecret(config: *const Config, key: []const u8) bool {
    if (config.isSecret(key) or config.derived_secrets.contains(key)) return true;
    for (config.secrets.keys()) |secret| {
        if (key.len > secret.len and key[secret.len] == '.' and
            (std.mem.startsWith(u8, key, secret) or
                (config.case_insensitive and std.ascii.startsWithIgnoreCase(key, secret)))) return true;
    }
    return false;
}

/// Whether `key_path` was marked secret, by `markSecret` or a settings type's specs.
pub fn isSecret(config: *const Config, key_path: []const u8) bool {
    if (config.secrets.contains(key_path)) return true;
    if (!config.case_insensitive) return false;
    for (config.secrets.keys()) |secret| {
        if (std.ascii.eqlIgnoreCase(secret, key_path)) return true;
    }
    return false;
}

// -- The effective tree ----------------------------------------------------------------

/// The effective tree, rebuilt if anything changed since the last call.
pub fn resolve(config: *Config) Allocator.Error!Value {
    if (config.effective) |value| return value;
    _ = config.cache.reset(.retain_capacity);
    config.patches = 0;
    config.origins = .empty;
    config.derived_profile = .empty_table;
    config.derived_env = .empty_table;
    const a = config.cache.allocator();

    var result: Value = .empty_table;
    try config.overlay(&result, .default);
    try config.overlay(&result, .file);
    config.profile_problem = null;
    if (config.profile) |name| {
        const files = config.layers[@backingInt(Layer.file)];
        if (files.table.get(config.profiles_key)) |profiles| {
            if (profiles == .table) {
                var chain: std.ArrayList([]const u8) = .empty;
                var stack: std.ArrayList([]const u8) = .empty;
                try config.profileChain(a, profiles.table, name, &stack, &chain);
                if (chain.items.len == 0) try chain.append(a, name);
                for (chain.items) |one| {
                    const selected = try withoutInherits(a, profiles.table.get(one) orelse
                        Value.empty_table);
                    const folded = try config.foldTree(a, selected);
                    try config.mergeInto(a, &result, folded);
                    try config.mergeInto(a, &config.derived_profile, folded);
                    try config.carrySecrets(one, selected);
                    try config.recordProfile(one, selected);
                }
            }
        }
    }
    _ = result.remove(config.profiles_key);
    try config.overlayEnv(&result);
    try config.overlay(&result, .flag);
    try config.overlay(&result, .override);
    for (config.renamed.items) |pair| {
        if (result.lookup(pair[1]) == null or !config.onlyDefault(pair[0])) continue;
        _ = result.remove(pair[0]);
        var i: usize = config.origins.count();
        while (i > 0) : (i -= 1) {
            if (isUnder(config.origins.keys()[i - 1], pair[0])) config.origins.orderedRemoveAt(i - 1);
        }
    }
    config.reference_problem = null;
    config.unexpanded = null;
    config.dependents = .empty;
    config.derived_secrets = .empty;
    if (config.references) {
        config.unexpanded = try result.clone(a);
        try config.expandReferences(&result);
    }
    config.effective = result;
    return result;
}

// -- Secret references -----------------------------------------------------------------

/// Looks secrets up for `${secret:<scheme>:<name>}` (see `addSecretProvider`).
pub const SecretProvider = struct {
    context: ?*anyopaque = null,
    /// The secret called `name`, in `arena`; null when there is none.
    fetch: *const fn (
        context: ?*anyopaque,
        io: Io,
        arena: Allocator,
        name: []const u8,
    ) anyerror!?[]const u8,
};

/// Makes `${secret:<scheme>:<name>}` in a loaded file ask `provider` for `name`: a vault,
/// a keychain, a cloud secret store. Built in: `env` (an environment variable, from
/// `useEnv`), `file` (a file's contents without the final line break, as Docker and
/// Kubernetes mount secrets), and `keychain` (`<service>/<account>` in the operating
/// system's keychain; see `cfg.keychain`). Secrets are looked up when a file is loaded,
/// and every key holding one is marked secret, so `write` redacts it.
pub fn addSecretProvider(
    config: *Config,
    scheme: []const u8,
    provider: SecretProvider,
) Allocator.Error!void {
    const a = config.arena.allocator();
    try config.secret_providers.put(a, try a.dupe(u8, scheme), provider);
}

/// Replaces every `${secret:...}` in the string leaves of `tree`, and marks those keys
/// secret.
fn expandSecrets(
    config: *Config,
    io: Io,
    a: Allocator,
    tree: *Value,
    diag: ?*Diagnostic,
) (error{SecretNotFound} || Allocator.Error)!void {
    var leaves: std.ArrayList([]const u8) = .empty;
    try tree.leafPaths(a, "", &leaves);
    for (leaves.items) |key| {
        const value = tree.lookup(key).?;
        if (value != .string or std.mem.indexOf(u8, value.string, "${") == null) continue;
        const text = value.string;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        var secret = false;
        var expanded = false;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, "${")) |start| {
            // An app's own `cmd` provider (`addSecretProvider`) is asked as before.
            const command = std.mem.startsWith(u8, text[start..], "${" ++ command_prefix) and
                !config.secret_providers.contains("cmd");
            const close = (if (command)
                secret_command.end(text, start)
            else
                std.mem.indexOfScalarPos(u8, text, start, '}')) orelse {
                if (!command) break;
                if (diag) |d| d.* = .{
                    .key = try config.messages().dupe(u8, key),
                    .message = "no secret: a ${secret:cmd:...} without its closing } " ++
                        "outside quotes",
                };
                return error.SecretNotFound;
            };
            from = close + 1;
            const reference = text[start + 2 .. close];
            const colon = std.mem.indexOfScalar(u8, reference, ':') orelse continue;
            const head = reference[0..colon];
            const rest = reference[colon + 1 ..];
            const is_secret = std.mem.eql(u8, head, "secret");
            const resolver = config.resolvers.get(head);
            if (!is_secret and resolver == null) continue; // A reference, or plain text.
            try out.appendSlice(a, text[i..start]);
            var failure: ?anyerror = null;
            var why: []const u8 = "";
            const resolved = (if (command) run: {
                const line = rest["cmd:".len..];
                const options = config.secret_commands orelse {
                    why = ": command secrets are off (Config.useSecretCommands)";
                    break :run null;
                };
                const fetch = config.fetch_command.?;
                break :run fetch(io, a, options, line, &why) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.SecretNotFound => {
                        why = try std.fmt.allocPrint(a, ": {s}", .{why});
                        break :run null;
                    },
                };
            } else if (is_secret) secret: {
                const split = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
                const name = if (split < rest.len) rest[split + 1 ..] else "";
                break :secret config.fetchSecret(io, a, rest[0..split], name);
            } else resolver.?.fetch(resolver.?.context, io, a, rest)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => fail: {
                    failure = err;
                    break :fail null;
                },
            } orelse {
                const unavailable = if (failure) |f| f == error.KeychainUnavailable else false;
                if (unavailable) {
                    why = " (no keychain: needs macOS, Windows, or secret-tool from libsecret)";
                }
                if (diag) |d| d.* = .{
                    .key = try config.messages().dupe(u8, key),
                    .message = try std.fmt.allocPrint(
                        config.messages(),
                        "{s} {s}{s}",
                        .{
                            if (is_secret) "no secret" else "nothing for",
                            text[start .. close + 1],
                            why,
                        },
                    ),
                };
                return error.SecretNotFound;
            };
            try out.appendSlice(a, resolved);
            secret = secret or is_secret;
            expanded = true;
            i = close + 1;
        }
        if (!expanded) continue;
        try out.appendSlice(a, text[i..]);
        tree.put(a, key, .{ .string = out.items }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `lookup` found the key, so every segment on the way is a container.
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => unreachable,
        };
        if (secret) try config.markSecret(key);
    }
}

const command_prefix = "secret:cmd:";

/// What `useSecretCommands` allows: the programs, a timeout, and a size cap.
pub const SecretCommandOptions = secret_command.Options;

/// Turns on `${secret:cmd:<command line>}`: the secret is what the command prints, without
/// its final line break, such as `${secret:cmd:op read op://Private/db/password}`. Off by
/// default, since a configuration file may come from somewhere less trusted than the
/// program: only a command whose first word is one of `options.allow` runs (`"op"` allows
/// `op` on `PATH`, not `./op`). The line is split into words as a shell would, but no
/// shell runs it (see `cfg.secret_command`). A command that is not allowed, fails, exits
/// with a non-zero status, runs past `options.timeout`, or prints more than
/// `options.max_bytes` fails the load with `error.SecretNotFound`, the diagnostic naming
/// the command and its standard error, never its output. Commands run on every load and
/// reload. `options.allow` is copied.
pub fn useSecretCommands(config: *Config, options: SecretCommandOptions) Allocator.Error!void {
    const a = config.arena.allocator();
    const copy = try a.create(SecretCommandOptions);
    copy.* = options;
    const allow = try a.alloc([]const u8, options.allow.len);
    for (allow, options.allow) |*to, name| to.* = try a.dupe(u8, name);
    copy.allow = allow;
    config.secret_commands = copy;
    config.fetch_command = &secret_command.fetch;
}

/// Makes `${name:argument}` in a loaded file ask `resolver` for `argument`, as
/// `addSecretProvider` does for secrets, but without marking the key secret: `${env:HOME}`,
/// `${now:%Y}`, `${git:branch}`. Resolved when a file is loaded; an argument the resolver
/// has nothing for fails the load (`error.SecretNotFound`, with `diag`). A `${...}` naming
/// no resolver is left alone, for `useReferences`.
pub fn addResolver(
    config: *Config,
    name: []const u8,
    resolver: SecretProvider,
) Allocator.Error!void {
    const a = config.arena.allocator();
    try config.resolvers.put(a, try a.dupe(u8, name), resolver);
}

fn fetchSecret(
    config: *Config,
    io: Io,
    a: Allocator,
    scheme: []const u8,
    name: []const u8,
) anyerror!?[]const u8 {
    if (config.secret_providers.get(scheme)) |provider| {
        return provider.fetch(provider.context, io, a, name);
    }
    if (std.mem.eql(u8, scheme, "env")) {
        const environ = config.environ orelse return null;
        return environ.get(name);
    }
    if (std.mem.eql(u8, scheme, "keychain")) {
        const names = keychain.splitName(name) orelse return null;
        const k: keychain.Keychain = .{};
        return k.get(io, a, names[0], names[1]);
    }
    if (std.mem.eql(u8, scheme, "file")) {
        const limit: Io.Limit = .limited(max_file_size);
        const contents = Io.Dir.cwd().readFileAlloc(io, name, a, limit) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        };
        return std.mem.trimEnd(u8, contents, "\r\n");
    }
    return null;
}

// -- References ------------------------------------------------------------------------

/// A reference that could not be expanded: it is left as written.
pub const ReferenceProblem = struct {
    /// The key whose value holds the reference.
    key: []const u8,
    /// What is wrong: `unknown key "x"`, or the cycle, `a -> b -> a`.
    message: []const u8,
};

/// Turns on `${key}` references inside string values, resolved on the effective tree after
/// every layer is applied: `url = "http://${server.host}:${server.port}"`. `$${` writes a
/// literal `${`. A reference to a missing key or one in a cycle stays as written; see
/// `checkReferences`. Off by default, since a value may hold `${` by chance.
pub fn useReferences(config: *Config) void {
    config.references = true;
    config.invalidate();
}

/// `error.BadReference`, with `diag` naming the key and the problem, when a reference
/// could not be expanded: a missing key or a cycle (`a -> b -> a`).
pub fn checkReferences(
    config: *Config,
    diag: ?*Diagnostic,
) (error{BadReference} || Allocator.Error)!void {
    _ = try config.resolve();
    const problem = config.reference_problem orelse return;
    if (diag) |d| d.* = .{ .key = problem.key, .message = problem.message };
    return error.BadReference;
}

fn expandReferences(config: *Config, result: *Value) Allocator.Error!void {
    const a = config.cache.allocator();
    var leaves: std.ArrayList([]const u8) = .empty;
    try result.leafPaths(a, "", &leaves);
    var expander: Expander = .{ .config = config, .root = result, .arena = a };
    for (leaves.items) |leaf| _ = try expander.expand(leaf);
}

/// Expands references leaf by leaf, depth first, remembering finished leaves and the
/// chain being expanded, which detects cycles.
const Expander = struct {
    config: *Config,
    root: *Value,
    arena: Allocator,
    done: std.StringHashMapUnmanaged(void) = .empty,
    chain: std.ArrayList([]const u8) = .empty,
    /// When set, only these keys need expanding; every other value already is.
    pending: ?*const std.StringHashMapUnmanaged(void) = null,
    /// Bytes references have added so far.
    expanded: usize = 0,

    /// Expands the value at `key` in place; returns whether that succeeded.
    fn expand(e: *Expander, key: []const u8) Allocator.Error!bool {
        if (e.done.contains(key)) return true;
        if (e.pending) |pending| if (!pending.contains(key)) return true;
        for (e.chain.items, 0..) |pending, i| {
            if (!std.mem.eql(u8, pending, key)) continue;
            var cycle: std.ArrayList(u8) = .empty;
            for (e.chain.items[i..]) |link| {
                try cycle.appendSlice(e.arena, link);
                try cycle.appendSlice(e.arena, " -> ");
            }
            try cycle.appendSlice(e.arena, key);
            try e.report(e.chain.items[e.chain.items.len - 1], try std.fmt.allocPrint(
                e.arena,
                "reference cycle: {s}",
                .{cycle.items},
            ));
            return false;
        }
        const value = e.root.lookup(key) orelse return true;
        if (value != .string or std.mem.indexOf(u8, value.string, "${") == null) {
            try e.done.put(e.arena, key, {});
            return true;
        }
        try e.chain.append(e.arena, key);
        defer _ = e.chain.pop();
        const text = value.string;
        var out: std.ArrayList(u8) = .empty;
        var ok = true;
        var i: usize = 0;
        while (i < text.len) {
            if (std.mem.startsWith(u8, text[i..], "$${")) {
                try out.appendSlice(e.arena, "${");
                i += 3;
                continue;
            }
            if (!std.mem.startsWith(u8, text[i..], "${")) {
                try out.append(e.arena, text[i]);
                i += 1;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, text, i + 2, '}') orelse {
                try out.appendSlice(e.arena, text[i..]);
                break;
            };
            const target = try e.config.foldKey(text[i + 2 .. close]);
            var replacement = try e.lookup(key, target);
            if (replacement) |r| if (e.expanded + r.len > max_expanded_len) {
                try e.report(key, "expanded value is too long");
                replacement = null;
            };
            if (replacement) |r| {
                e.expanded += r.len;
                try out.appendSlice(e.arena, r);
            } else {
                ok = false;
                try out.appendSlice(e.arena, text[i .. close + 1]);
            }
            i = close + 1;
        }
        e.root.put(e.arena, key, .{ .string = out.items }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `lookup` found the key, so every segment on the way is a container.
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => unreachable,
        };
        try e.done.put(e.arena, key, {});
        return ok;
    }

    /// The text `target` expands to, for a reference in `from`; null when it cannot.
    fn lookup(e: *Expander, from: []const u8, target: []const u8) Allocator.Error!?[]const u8 {
        // Recorded even when `target` is missing: setting it later changes `from`.
        if (try normalizeKey(e.arena, target)) |name| {
            const slot = try e.config.dependents.getOrPut(e.arena, name);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(e.arena, from);
        }
        if (e.root.lookup(target) == null) {
            try e.report(from, try std.fmt.allocPrint(e.arena, "unknown key \"{s}\"", .{target}));
            return null;
        }
        // References inside the target are expanded first, by key, so `lookup` again.
        if (!try e.expand(target)) return null;
        if (e.config.holdsSecret(target)) try e.config.derived_secrets.put(e.arena, from, {});
        const value = e.root.lookup(target).?;
        return switch (value) {
            .string, .datetime => |s| s,
            .table, .array => {
                try e.report(from, try std.fmt.allocPrint(
                    e.arena,
                    "\"{s}\" is not a scalar",
                    .{target},
                ));
                return null;
            },
            else => try std.fmt.allocPrint(e.arena, "{f}", .{value}),
        };
    }

    fn report(e: *Expander, key: []const u8, message: []const u8) Allocator.Error!void {
        if (e.config.reference_problem != null) return;
        e.config.reference_problem = .{ .key = key, .message = message };
    }
};

/// Whether every value at or under `key` is a default.
fn onlyDefault(config: *const Config, key: []const u8) bool {
    var any = false;
    var it = config.origins.iterator();
    while (it.next()) |entry| if (isUnder(entry.key_ptr.*, key)) {
        if (entry.value_ptr.layer != .default) return false;
        any = true;
    };
    return any;
}

fn overlay(config: *Config, result: *Value, layer: Layer) Allocator.Error!void {
    const a = config.cache.allocator();
    const tree_of_layer = config.layers[@backingInt(layer)];
    try config.mergeInto(a, result, try config.foldTree(a, tree_of_layer));
    var leaves: std.ArrayList([]const u8) = .empty;
    try tree_of_layer.leafPaths(a, "", &leaves);
    const sources = config.sources[@backingInt(layer)];
    for (leaves.items) |leaf| {
        const origin: Origin = .{ .layer = layer, .source = sources.get(leaf) orelse "" };
        try config.origins.put(a, try config.foldKey(leaf), origin);
    }
}

/// Marks secret where the profile `name` puts them the keys that are secret under
/// `profiles.<name>`, or all of its keys when the profile (or every profile) is secret.
/// shortcut: they stay secret once another profile is chosen, which only over-redacts.
fn carrySecrets(config: *Config, name: []const u8, selected: Value) Allocator.Error!void {
    const a = config.cache.allocator();
    const prefix = try path.join(a, config.profiles_key, name);
    var carried: std.ArrayList([]const u8) = .empty;
    for (config.secrets.keys()) |secret| {
        if (isUnder(prefix, secret)) {
            if (selected != .table) continue;
            for (selected.table.keys()) |key| try carried.append(a, try path.join(a, "", key));
        } else if (isUnder(secret, prefix)) {
            try carried.append(a, secret[prefix.len + 1 ..]);
        }
    }
    // Not `markSecret`: the tree being built is what it would invalidate.
    const keep = config.arena.allocator();
    for (carried.items) |key| {
        if (!config.secrets.contains(key)) try config.secrets.put(keep, try keep.dupe(u8, key), {});
    }
}

/// The key in a profile naming the profiles it builds on: `inherits = "base"`, or a list
/// applied in order. It is not a setting: it stays out of the effective tree.
pub const inherits_key = "inherits";

/// The profiles to apply for `name`, parents first, each once: what `name` inherits, in
/// order and each with its own parents before it, then `name`. A missing parent or a cycle
/// is recorded in `profile_problem` and skipped.
fn profileChain(
    config: *Config,
    a: Allocator,
    profiles: Table,
    name: []const u8,
    stack: *std.ArrayList([]const u8),
    chain: *std.ArrayList([]const u8),
) Allocator.Error!void {
    for (chain.items) |done| if (std.mem.eql(u8, done, name)) return;
    for (stack.items, 0..) |open, i| if (std.mem.eql(u8, open, name)) {
        const cycle = try std.mem.concat(a, []const u8, &.{ stack.items[i..], &.{name} });
        config.noteProfileProblem(stack.items[stack.items.len - 1], .cycle, cycle);
        return;
    };
    const profile = profiles.get(name) orelse Value.empty_table;
    try stack.append(a, name);
    if (profile == .table) if (profile.table.get(inherits_key)) |parents| {
        const list: []const Value = switch (parents) {
            .string => (&parents)[0..1],
            .array => |items| items.items,
            else => &.{},
        };
        if (list.len == 0) config.noteProfileProblem(name, .not_names, &.{});
        for (list) |parent| {
            if (parent != .string) {
                config.noteProfileProblem(name, .not_names, &.{});
            } else if (profiles.get(parent.string) == null) {
                const missing = try a.dupe([]const u8, &.{parent.string});
                config.noteProfileProblem(name, .missing, missing);
            } else try config.profileChain(a, profiles, parent.string, stack, chain);
        }
    };
    _ = stack.pop();
    try chain.append(a, name);
}

/// What is wrong with the `inherits` of a profile in use; the message is written by
/// `checkProfiles`, so a program that does not call it does not link the wording.
const ProfileProblem = struct {
    profile: []const u8,
    kind: enum { cycle, missing, not_names },
    /// The cycle, from the first profile back to it, or the missing parent.
    names: []const []const u8,
};

fn noteProfileProblem(
    config: *Config,
    profile: []const u8,
    kind: @FieldType(ProfileProblem, "kind"),
    names: []const []const u8,
) void {
    if (config.profile_problem != null) return;
    config.profile_problem = .{ .profile = profile, .kind = kind, .names = names };
}

fn withoutInherits(a: Allocator, profile: Value) Allocator.Error!Value {
    if (profile != .table or profile.table.get(inherits_key) == null) return profile;
    var copy = try profile.clone(a);
    _ = copy.remove(inherits_key);
    return copy;
}

/// `error.BadProfile`, with `diag` naming the `inherits` key and the problem, when the
/// profile in use inherits one that does not exist, or profiles inherit in a cycle. The
/// rest of the chain still applies; a profile that does not exist itself is not an error
/// (`profileNames` lists those that do).
pub fn checkProfiles(
    config: *Config,
    diag: ?*Diagnostic,
) (error{BadProfile} || Allocator.Error)!void {
    _ = try config.resolve();
    const problem = config.profile_problem orelse return;
    const d = diag orelse return error.BadProfile;
    const a = config.arena.allocator();
    var message: Io.Writer.Allocating = .init(a);
    const w = &message.writer;
    switch (problem.kind) {
        .cycle => {
            w.writeAll("profiles inherit in a cycle: ") catch return error.OutOfMemory;
            for (problem.names, 0..) |step, i| {
                w.print("{s}{s}", .{ if (i > 0) " -> " else "", step }) catch
                    return error.OutOfMemory;
            }
        },
        .missing => {
            const parent = problem.names[0];
            w.print("inherits \"{s}\", which is not a profile", .{parent}) catch
                return error.OutOfMemory;
            if (field.suggest(parent, config.profileNames())) |near| {
                w.print("; did you mean \"{s}\"?", .{near}) catch return error.OutOfMemory;
            }
        },
        .not_names => w.writeAll("inherits must be a profile name or a list of them") catch
            return error.OutOfMemory,
    }
    d.* = .{
        .key = try std.mem.join(a, ".", &.{ config.profiles_key, problem.profile, inherits_key }),
        .message = message.written(),
    };
    return error.BadProfile;
}

/// The profiles `name` is built from, parents first, ending with `name` itself: what
/// `inherits` names, each with its own parents before it. For showing a chain to a user.
pub fn profileChainOf(
    config: *Config,
    arena: Allocator,
    name: []const u8,
) Allocator.Error![]const []const u8 {
    const files = config.layers[@backingInt(Layer.file)];
    const profiles = files.table.get(config.profiles_key) orelse return &.{};
    if (profiles != .table) return &.{};
    var chain: std.ArrayList([]const u8) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    const saved = config.profile_problem;
    defer config.profile_problem = saved;
    try config.profileChain(arena, profiles.table, name, &stack, &chain);
    return chain.items;
}

fn recordProfile(config: *Config, name: []const u8, selected: Value) Allocator.Error!void {
    const a = config.cache.allocator();
    var leaves: std.ArrayList([]const u8) = .empty;
    try selected.leafPaths(a, "", &leaves);
    const prefix = try path.join(a, config.profiles_key, name);
    for (leaves.items) |leaf| {
        const full = try std.mem.concat(a, u8, &.{ prefix, ".", leaf });
        const file = config.sources[@backingInt(Layer.file)].get(full) orelse "";
        try config.origins.put(a, try config.foldKey(leaf), .{
            .layer = .profile,
            .source = file,
            .profile = name,
        });
    }
}

fn overlayEnv(config: *Config, result: *Value) Allocator.Error!void {
    const environ = config.environ orelse return;
    const a = config.cache.allocator();
    var candidates: std.ArrayList([]const u8) = .empty;
    try result.leafPaths(a, "", &candidates);
    try config.layers[@backingInt(Layer.flag)].leafPaths(a, "", &candidates);
    try config.layers[@backingInt(Layer.override)].leafPaths(a, "", &candidates);
    try candidates.appendSlice(a, config.known_keys.keys());
    try candidates.appendSlice(a, config.env_bindings.keys());
    var bindings = config.env_bindings;
    if (config.case_insensitive) {
        bindings = .empty;
        var it = config.env_bindings.iterator();
        while (it.next()) |entry| {
            try bindings.put(a, try config.foldKey(entry.key_ptr.*), entry.value_ptr.*);
        }
        for (candidates.items) |*key| key.* = try config.foldKey(key.*);
    }
    for (candidates.items) |key| {
        const name = bindings.get(key) orelse blk: {
            if (!config.automatic_env) continue;
            break :blk try path.toEnvName(a, config.env_prefix, key);
        };
        const text = environ.get(name) orelse continue;
        result.put(a, key, .{ .string = text }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The key crosses a scalar from a lower layer (`a` is set, `a.b` is bound);
            // the lower layer's shape wins and the variable is ignored.
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => continue,
        };
        // Same shape as `result` at this key, so this cannot cross a scalar.
        config.derived_env.put(a, key, .{ .string = text }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPath, error.NotATable, error.IndexOutOfRange => {},
        };
        try config.origins.put(a, key, .{ .layer = .env, .source = name });
    }
}

// -- Reading ---------------------------------------------------------------------------

/// The effective value at `key_path`, or null. Valid until the configuration changes.
pub fn get(config: *Config, key_path: []const u8) Allocator.Error!?Value {
    const tree = try config.resolve();
    return tree.lookup(try config.foldKey(key_path));
}

/// Whether any layer supplies a value at `key_path`.
pub fn isSet(config: *Config, key_path: []const u8) Allocator.Error!bool {
    return try config.get(key_path) != null;
}

/// Which layer, and which file, variable, or flag, supplied the value at `key_path`.
/// For a table, the origin is that of the table's last-set leaf.
pub fn explain(config: *Config, key_path_as_given: []const u8) Allocator.Error!?Origin {
    // Origins are recorded per layer, so they include keys the effective tree does not
    // have: the `profiles` table, and leaves under a table a higher layer replaced.
    const tree = try config.resolve();
    const key_path = try config.foldKey(key_path_as_given);
    if (tree.lookup(key_path) == null) return null;
    if (config.origins.get(key_path)) |origin| return origin;
    // A key spelled differently from how it was recorded (`a."b"` vs `a.b`) or a table.
    const segments = path.split(config.cache.allocator(), key_path) catch return null;
    var best: ?Origin = null;
    var it = config.origins.iterator();
    while (it.next()) |entry| {
        const recorded = path.split(config.cache.allocator(), entry.key_ptr.*) catch continue;
        if (recorded.len < segments.len) continue;
        const prefix_matches = for (segments, recorded[0..segments.len]) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true;
        if (prefix_matches) best = entry.value_ptr.*;
    }
    return best;
}

/// What one layer contributes, before the layers above it: for `profile` and `env`, the
/// values they supplied. Valid until the configuration changes.
pub fn layerTree(config: *Config, layer: Layer) Allocator.Error!Value {
    _ = try config.resolve();
    return switch (layer) {
        .profile => config.derived_profile,
        .env => config.derived_env,
        else => config.layers[@backingInt(layer)],
    };
}

/// Every effective leaf key, sorted. Valid until the configuration changes.
pub fn keys(config: *Config) Allocator.Error![]const []const u8 {
    const value = try config.resolve();
    const a = config.cache.allocator();
    var leaves: std.ArrayList([]const u8) = .empty;
    try value.leafPaths(a, "", &leaves);
    std.mem.sort([]const u8, leaves.items, {}, lessThan);
    return leaves.items;
}

/// The strings of the table at `section`, as `{ key, value }` pairs in its order, copied
/// into `arena`; values of other kinds are left out. `cli.App.aliases` takes them:
/// `config.pairs(arena, "alias")` reads `[alias] co = "checkout -b"`, as git's `alias.*`.
pub fn pairs(
    config: *Config,
    arena: Allocator,
    section: []const u8,
) Allocator.Error![]const [2][]const u8 {
    const found = try config.get(section) orelse return &.{};
    if (found != .table) return &.{};
    var out: std.ArrayList([2][]const u8) = .empty;
    var it = found.table.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;
        const key = try arena.dupe(u8, entry.key_ptr.*);
        try out.append(arena, .{ key, try arena.dupe(u8, entry.value_ptr.string) });
    }
    return out.items;
}

/// For a bug report (`cli.debug`'s sections): the files loaded, then each effective key as
/// `key = value  # origin`, the values of secrets and of keys under them redacted.
pub fn writeExplained(config: *Config, w: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
    for (config.files.items) |file| try w.print("- file `{s}`\n", .{file.name});
    const keys_ = try config.keys();
    if (keys_.len == 0) return;
    try w.writeAll("\n```\n");
    for (keys_) |key| {
        const origin = (try config.explain(key)) orelse Origin{ .layer = .default };
        if (config.underSecret(key)) {
            try w.print("{s} = {s}  # {f}\n", .{ key, redacted, origin });
        } else try w.print("{s} = {f}  # {f}\n", .{ key, (try config.get(key)).?, origin });
    }
    try w.writeAll("```\n");
}

/// Internal, for `migrate`: whether `key` is a secret or under one.
pub fn underSecret(config: *const Config, key: []const u8) bool {
    for (config.secrets.keys()) |secret| {
        if (key.len < secret.len) continue;
        const head = key[0..secret.len];
        const same = if (config.case_insensitive)
            std.ascii.eqlIgnoreCase(head, secret)
        else
            std.mem.eql(u8, head, secret);
        if (same and (key.len == secret.len or key[secret.len] == '.')) return true;
    }
    return false;
}

test writeExplained {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("a.toml", "port = 9\n[db]\nurl = \"pg://x\"\n", .toml, null);
    try config.markSecret("db");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.writeExplained(&out.writer);
    try testing.expectEqualStrings("- file `a.toml`\n\n```\n" ++
        "db.url = <redacted>  # file (a.toml)\nport = 9  # file (a.toml)\n```\n", out.written());
}

test pairs {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const text = "[alias]\nco = \"checkout -b\"\nn = 3\nst = \"status\"\n";
    try config.loadText("a.toml", text, .toml, null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try config.pairs(arena.allocator(), "alias");
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("co", got[0][0]);
    try testing.expectEqualStrings("checkout -b", got[0][1]);
    try testing.expectEqualStrings("st", got[1][0]);
    try testing.expectEqual(0, (try config.pairs(arena.allocator(), "none")).len);
}

/// `base` and `name` joined with the separator `base` already uses, so a source reads the
/// way it was written: `./termancy.toml`, `conf/shared/base.yaml`, `C:\x\termancy.toml`. As
/// `sys.files.join`, which `cfg` does not import.
fn joinPath(gpa: Allocator, base: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (base.len == 0) return gpa.dupe(u8, name);
    const windows = @import("builtin").os.tag == .windows;
    const sep: u8 = if (windows and std.mem.indexOfScalar(u8, base, '\\') != null and
        std.mem.indexOfScalar(u8, base, '/') == null) '\\' else '/';
    const trimmed = if (base[base.len - 1] == sep) base[0 .. base.len - 1] else base;
    const out = try std.mem.concat(gpa, u8, &.{ trimmed, &.{sep}, name });
    if (windows) for (out[trimmed.len + 1 ..]) |*c| {
        if (c.* == '/' or c.* == '\\') c.* = sep;
    };
    return out;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Deprecated: use `cfg.DecodeError`, which this is.
pub const GetError = decoding.Error;

/// The part of the configuration below `prefix`, read with keys relative to it, so a
/// component can be handed its own section: `config.view("db").getString("host")` reads
/// `db.host`. A view is two words and allocates nothing until used; it sees every change.
pub fn view(config: *Config, prefix: []const u8) View {
    return .{ .config = config, .prefix = prefix };
}

/// See `view`.
pub const View = struct {
    config: *Config,
    prefix: []const u8,

    /// The full key of `key`, in the configuration's arena.
    pub fn key(v: View, key_path: []const u8) Allocator.Error![]const u8 {
        if (v.prefix.len == 0) return key_path;
        if (key_path.len == 0) return v.prefix;
        return std.mem.concat(v.config.cache.allocator(), u8, &.{ v.prefix, ".", key_path });
    }

    /// A view of a section of this one.
    pub fn view(v: View, prefix: []const u8) Allocator.Error!View {
        return .{ .config = v.config, .prefix = try v.key(prefix) };
    }

    /// `Config.get` of the key below the view's prefix.
    pub fn get(v: View, key_path: []const u8) Allocator.Error!?Value {
        return v.config.get(try v.key(key_path));
    }

    /// `Config.getAs` of the key below the view's prefix.
    pub fn getAs(
        v: View,
        comptime T: type,
        key_path: []const u8,
        diag: ?*Diagnostic,
    ) decoding.Error!?T {
        return v.config.getAs(T, try v.key(key_path), diag);
    }

    /// `Config.getString` of the key below the view's prefix.
    pub fn getString(v: View, key_path: []const u8) decoding.Error!?[]const u8 {
        return v.config.getString(try v.key(key_path));
    }

    /// `Config.getBool` of the key below the view's prefix.
    pub fn getBool(v: View, key_path: []const u8) decoding.Error!?bool {
        return v.config.getBool(try v.key(key_path));
    }

    /// `Config.getInt` of the key below the view's prefix.
    pub fn getInt(v: View, comptime T: type, key_path: []const u8) decoding.Error!?T {
        return v.config.getInt(T, try v.key(key_path));
    }

    /// The section as the settings type `X`, as `Config.decode` decodes the whole; a
    /// diagnostic names the full key, and its file and line when known. A missing section
    /// decodes as empty.
    pub fn decode(
        v: View,
        comptime X: type,
        options: decoding.Options,
        diag: ?*Diagnostic,
    ) decoding.Error!settings_.Of(X).Type {
        const T = X;
        const a = v.config.arena.allocator();
        const section = try v.config.get(v.prefix) orelse Value{ .table = .empty };
        const copy = try section.clone(a);
        return decoding.decode(T, a, copy, options, diag) catch |err| {
            if (diag) |d| {
                d.key = try v.key(d.key);
                v.config.locateDiagnostic(d);
            }
            if (options.errors) |list| for (list.items) |*problem| {
                problem.key = try v.key(problem.key);
                v.config.locateDiagnostic(problem);
            };
            return err;
        };
    }
};

/// The value at `key_path` as a `T`, or null when unset. Coerces like `decode`. Strings in
/// the result are valid until the configuration changes.
pub fn getAs(
    config: *Config,
    comptime T: type,
    key_path: []const u8,
    diag: ?*Diagnostic,
) decoding.Error!?T {
    const value = try config.get(key_path) orelse return null;
    return decoding.decode(T, config.cache.allocator(), value, .{}, diag) catch |err| {
        if (diag) |d| d.key = key_path;
        return err;
    };
}

/// The value at `key_path` as text; numbers and booleans are formatted.
pub fn getString(config: *Config, key_path: []const u8) decoding.Error!?[]const u8 {
    return config.getAs([]const u8, key_path, null);
}

/// The value at `key_path` as a boolean; accepts `true/false/yes/no/on/off/1/0` text.
pub fn getBool(config: *Config, key_path: []const u8) decoding.Error!?bool {
    return config.getAs(bool, key_path, null);
}

/// The value at `key_path` as the integer type `T`, range-checked.
pub fn getInt(config: *Config, comptime T: type, key_path: []const u8) decoding.Error!?T {
    return config.getAs(T, key_path, null);
}

/// The value at `key_path` as a float.
pub fn getFloat(config: *Config, key_path: []const u8) decoding.Error!?f64 {
    return config.getAs(f64, key_path, null);
}

/// The value at `key_path` parsed as a `Duration`, such as `1h30m`.
pub fn getDuration(config: *Config, key_path: []const u8) decoding.Error!?scalar.Duration {
    return config.getAs(scalar.Duration, key_path, null);
}

/// The value at `key_path` parsed as a `ByteSize`, such as `10MiB`.
pub fn getByteSize(config: *Config, key_path: []const u8) decoding.Error!?scalar.ByteSize {
    return config.getAs(scalar.ByteSize, key_path, null);
}

/// The value at `key_path` as a list of strings; text is split on commas.
pub fn getStringList(config: *Config, key_path: []const u8) decoding.Error!?[]const []const u8 {
    return config.getAs([]const []const u8, key_path, null);
}

/// The value at `key_path` as it would be written after a command-line flag: a string as
/// it is, a number or boolean formatted, an array of those joined with commas (for a
/// repeatable flag that splits on `,`). Null when unset, null, a table, or an array holding
/// anything else. The text lives until `deinit`, so it may outlive changes, as flag values
/// must; this is the method `cli.Defaults.from` calls.
pub fn flagText(config: *Config, key_path: []const u8) Allocator.Error!?[]const u8 {
    const value = try config.get(config.keyOfPath(key_path).?) orelse return null;
    const a = config.arena.allocator();
    switch (value) {
        .array => |array| {
            var out: std.ArrayList(u8) = .empty;
            for (array.items, 0..) |item, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, try scalarText(a, item) orelse return null);
            }
            return out.items;
        },
        else => return scalarText(a, value),
    }
}

/// A scalar's text, in `a`; null for anything else.
fn scalarText(a: Allocator, value: Value) Allocator.Error!?[]const u8 {
    return switch (value) {
        .string, .datetime => |text| try a.dupe(u8, text),
        .bool => |b| if (b) "true" else "false",
        .int => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
        .null, .array, .table => null,
    };
}

/// Decodes the whole effective tree as the settings type `X` (see `cfg.settings`; or a
/// plain type). Every key `X` declares is also looked up in the environment, even when no
/// other source sets it. The result lives until `deinit` (or, for a configuration made
/// with an arena, as long as the arena: see `init`).
pub fn decode(
    config: *Config,
    comptime X: type,
    options: decoding.Options,
    diag: ?*Diagnostic,
) decoding.Error!settings_.Of(X).Type {
    return config.decodeInto(config.arena.allocator(), X, options, diag);
}

/// `decode`, with the result in `arena`, which may outlive the configuration or be freed
/// before it: for a program that decodes again and again, or hands the settings to another
/// thread. The messages of `diag` and of the lists in `options` are in `arena` too.
pub fn decodeInto(
    config: *Config,
    arena: Allocator,
    comptime X: type,
    options: decoding.Options,
    diag: ?*Diagnostic,
) decoding.Error!settings_.Of(X).Type {
    const T = X;
    try config.register(T);
    if (options.warnings) |list| try config.duplicateKeys(arena, list);
    defer if (options.warnings) |list| config.locateAll(list.items);
    // Asked-for values go in the flag layer, and decoding starts again: a few times at most.
    for (0..max_asks) |_| {
        if (config.ask == null) break;
        var probe: Diagnostic = .{};
        var problems: std.ArrayList(Diagnostic) = .empty;
        const copy = try (try config.resolve()).clone(arena);
        const tried: decoding.Options = .{ .unknown = options.unknownKeys(), .errors = &problems };
        if (decoding.decode(T, arena, copy, tried, &probe)) |_| break else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
        var answered = false;
        for (problems.items) |problem| {
            if (!std.mem.eql(u8, problem.message, decoding.missing_message)) continue;
            const asker = config.ask.?;
            const text = asker.ask(asker.context, config.pathOfKey(problem.key)) orelse continue;
            config.setFlag(problem.key, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A key that cannot hold it (under a value, say) stays missing.
                else => continue,
            };
            answered = true;
        }
        if (!answered) break;
    }
    const copy = try (try config.resolve()).clone(arena);
    return decoding.decode(T, arena, copy, options, diag) catch |err| {
        if (diag) |d| {
            config.locateDiagnostic(d);
            try config.hintMissing(arena, d);
        }
        if (options.errors) |list| {
            config.locateAll(list.items);
            for (list.items) |*d| try config.hintMissing(arena, d);
        }
        return err;
    };
}

/// Adds to a missing key's message the other ways to set it: its variable and its flag.
fn hintMissing(config: *Config, a: Allocator, d: *Diagnostic) Allocator.Error!void {
    if (!std.mem.eql(u8, d.message, decoding.missing_message)) return;
    var ways: std.ArrayList([]const u8) = .empty;
    if (config.env_bindings.get(d.key)) |name| {
        try ways.append(a, try std.mem.concat(a, u8, &.{ "$", name }));
    } else if (config.automatic_env) {
        try ways.append(
            a,
            try std.mem.concat(a, u8, &.{ "$", try path.toEnvName(a, config.env_prefix, d.key) }),
        );
    }
    if (config.flag_names.get(config.pathOfKey(d.key))) |flag| try ways.append(a, flag);
    if (ways.items.len == 0) return;
    var message: std.Io.Writer.Allocating = .init(a);
    message.writer.print("{s}; set it in a file, ", .{d.message}) catch return error.OutOfMemory;
    for (ways.items, 0..) |way, i| {
        const between = if (i == 0) "" else if (i + 1 == ways.items.len) ", or " else ", ";
        if (ways.items.len == 1) message.writer.writeAll("or ") catch return error.OutOfMemory;
        message.writer.print("{s}{s}", .{ between, way }) catch return error.OutOfMemory;
    }
    d.message = message.written();
}

/// A warning for each key a file sets twice, at the later one, which wins. TOML and YAML
/// reject duplicates when parsing; JSON, `.env`, and INI keep the last, as their readers
/// usually do, so a repeated key would otherwise go unnoticed. INI read with
/// `.repeated = .list` keeps them all, so it has none to warn about.
fn duplicateKeys(
    config: *Config,
    a: Allocator,
    warnings: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    for (config.files.items) |file| {
        if (file.text.len == 0) continue;
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        const Key = struct { path: []const u8, start: usize };
        var written: std.ArrayList(Key) = .empty;
        switch (file.format) {
            .json, .jsonc => for (
                json.spans(a, file.text, file.format == .jsonc) catch continue,
            ) |span| {
                if (span.kind != .field) continue;
                try written.append(
                    a,
                    .{ .path = try joinSegments(a, span.path), .start = span.start },
                );
            },
            .dotenv => for (dotenv.spans(a, file.text) catch continue) |span| {
                try written.append(a, .{ .path = span.path, .start = span.start });
            },
            .ini => {
                // Under `.repeated = .list` a repeated key adds a value, as meant.
                if (config.ini_options.repeated == .list) continue;
                for (ini.spans(a, file.text) catch continue) |span| {
                    if (span.kind != .entry) continue;
                    try written.append(
                        a,
                        .{ .path = try joinSegments(a, span.path), .start = span.start },
                    );
                }
            },
            // A repeated KDL node makes an array, as meant.
            // HCL rejects a repeated attribute when parsing, and so does a plist dict.
            .toml, .yaml, .zon, .kdl, .hcl, .plist => continue,
            // An array of rows: no file of a `Config`.
            .csv, .tsv => continue,
        }
        for (written.items) |key| {
            const gop = try seen.getOrPut(a, key.path);
            if (!gop.found_existing) {
                gop.value_ptr.* = key.start;
                continue;
            }
            var first: Diagnostic = .{};
            Diagnostic.report(&first, file.text, gop.value_ptr.*, "first");
            var warning: Diagnostic = .{};
            Diagnostic.report(&warning, file.text, key.start, try std.fmt.allocPrint(
                a,
                "set again; this replaces the value on line {d}",
                .{first.line},
            ));
            warning.key = key.path;
            warning.file = file.name;
            try warnings.append(a, warning);
            gop.value_ptr.* = key.start;
        }
    }
}

fn joinSegments(a: Allocator, segments: []const []const u8) Allocator.Error![]const u8 {
    var out: []const u8 = "";
    for (segments) |segment| out = try path.join(a, out, segment);
    return out;
}

/// How many times `decode` asks for missing keys (`askWith`) before reporting them.
const max_asks = 3;

fn locateAll(config: *Config, diagnostics: []Diagnostic) void {
    for (diagnostics) |*d| config.locateDiagnostic(d);
}

/// Points a decode diagnostic, which names a key, at the file and line that set the key
/// (or the nearest table above it, for a missing key): fills in `file`, `line`, and
/// `column`. Leaves it as it is when the key came from elsewhere (a default, the
/// environment, a flag), or from text not kept (`loadReader`, a `Source`). `decode` does
/// this itself. `file` lives until the next `reload` or `deinit`; `sourceText` gives the
/// file's text, for `Diagnostic.writeSnippet`.
pub fn locateDiagnostic(config: *Config, d: *Diagnostic) void {
    if (d.key.len == 0 or d.line != 0) return;
    var scratch: std.heap.ArenaAllocator = .init(config.gpa);
    defer scratch.deinit();
    // The key itself, or else the closest table above it that has an origin.
    var prefix = d.key;
    while (true) {
        const origin = config.explain(prefix) catch return;
        if (origin) |o| {
            // A key set by the environment or a flag is not pointed at the file that set
            // the table it is in.
            if (o.layer != .file) return;
            const file = config.fileNamed(o.source) orelse return;
            if (file.text.len == 0) return;
            const at = (locator.locate(scratch.allocator(), file.format, file.text, d.key) catch
                return) orelse return;
            d.file = file.name;
            d.line = at.line;
            d.column = at.column;
            return;
        }
        const dot = std.mem.lastIndexOfScalar(u8, prefix, '.') orelse return;
        prefix = prefix[0..dot];
    }
}

/// The text a file or `loadText` source named `name` was parsed from, or null when it is
/// not kept (see `locateDiagnostic`).
pub fn sourceText(config: *const Config, name: []const u8) ?[]const u8 {
    const file = config.fileNamed(name) orelse return null;
    return if (file.text.len > 0) file.text else null;
}

fn fileNamed(config: *const Config, name: []const u8) ?*const FileSource {
    var i = config.files.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, config.files.items[i].name, name)) return &config.files.items[i];
    }
    return null;
}

/// What `write` and `snapshot` write.
pub const WriteOptions = struct {
    /// Write one layer instead of the effective tree.
    layer: ?Layer = null,
    /// Replace secret values with `redacted`.
    redact: bool = true,
};

/// Writes the effective tree, or one layer, in `format`.
pub fn write(
    config: *Config,
    writer: *Io.Writer,
    format: Format,
    options: WriteOptions,
) (Io.Writer.Error || error{Unrepresentable} || Allocator.Error)!void {
    try format.write(writer, try config.snapshot(options));
}

/// The tree `write` writes: the effective tree or one layer, secrets redacted unless told
/// otherwise. Valid until the configuration changes.
pub fn snapshot(config: *Config, options: WriteOptions) Allocator.Error!Value {
    var value = try config.resolve();
    if (options.layer) |layer| value = switch (layer) {
        .profile => config.derived_profile,
        .env => config.derived_env,
        else => config.layers[@backingInt(layer)],
    };
    if (options.redact and config.secrets.count() > 0) {
        const a = config.cache.allocator();
        value = try value.clone(a);
        for (config.secrets.keys()) |secret| {
            // The effective tree folds key case; a layer is written as it was given.
            const key = if (options.layer == null) try config.foldKey(secret) else secret;
            if (value.lookup(key) == null) continue;
            value.put(a, key, .{ .string = redacted }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // `lookup` just found the key, so every segment on the way is a container.
                error.InvalidPath, error.NotATable, error.IndexOutOfRange => unreachable,
            };
        }
        // Expanded references live only in the effective tree.
        if (options.layer == null) for (config.derived_secrets.keys()) |key| {
            if (value.lookup(key) == null) continue;
            value.put(a, key, .{ .string = redacted }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPath, error.NotATable, error.IndexOutOfRange => unreachable,
            };
        };
    }
    return value;
}

const testing = std.testing;

const AppSettings = struct {
    server: struct {
        host: []const u8 = "localhost",
        port: u16 = 8080,
    } = .{},
    debug: bool = false,
    token: ?[]const u8 = null,
};

const App = settings_.settings(AppSettings, field.Set(.{field.Spec(AppSettings){ .fields = .{
    .token = .{ .secret = true },
} }}), .{});

test "precedence across layers" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{});
    try config.loadText("a.json", "{\"server\": {\"port\": 1, \"host\": \"file\"}}", .json, null);
    try config.loadText("b.json", "{\"server\": {\"port\": 2}}", .json, null);
    try testing.expectEqual(2, (try config.get("server.port")).?.int);
    try testing.expectEqualStrings("file", (try config.get("server.host")).?.string);

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "3");
    config.useEnv(&environ);
    try config.useEnvPrefix("app");
    try testing.expectEqual(3, (try config.getInt(u16, "server.port")).?);

    try config.setFlag("server.port", "4");
    try testing.expectEqual(4, (try config.getInt(u16, "server.port")).?);

    try config.set("server.port", 5);
    try testing.expectEqual(5, (try config.getInt(u16, "server.port")).?);
    try testing.expect(config.unset("server.port"));
    try testing.expectEqual(4, (try config.getInt(u16, "server.port")).?);
}

test "explain reports the origin" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("a", 1);
    try config.loadText("conf.toml", "{\"b\": 2, \"t\": {\"x\": 1}}", .json, null);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("SECRET_C", "3");
    config.useEnv(&environ);
    try config.bindEnv("c", "SECRET_C");
    const records = [_]struct { name: []const u8, value: []const u8 }{.{
        .name = "dry-run",
        .value = "true",
    }};
    try config.bindFlags(&records, .{});

    try testing.expectEqual(Origin{ .layer = .default }, (try config.explain("a")).?);
    const b = (try config.explain("b")).?;
    try testing.expectEqual(Layer.file, b.layer);
    try testing.expectEqualStrings("conf.toml", b.source);
    try testing.expectEqualStrings("SECRET_C", (try config.explain("c")).?.source);
    try testing.expectEqualStrings("--dry-run", (try config.explain("dry_run")).?.source);
    try testing.expectEqual(true, (try config.get("dry_run")).?.bool);
    try testing.expectEqual(Layer.file, (try config.explain("t")).?.layer);
    try testing.expectEqual(null, try config.explain("missing"));
}

test "profiles overlay the files" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json",
        \\{"port": 1, "profiles": {"staging": {"port": 2}, "prod": {"port": 3}}}
    , .json, null);
    try testing.expectEqual(2, config.profileNames().len);
    try testing.expectEqual(1, (try config.get("port")).?.int);
    try testing.expectEqual(null, try config.get("profiles"));
    try config.useProfile("prod");
    try testing.expectEqual(3, (try config.get("port")).?.int);
    const origin = (try config.explain("port")).?;
    try testing.expectEqual(Layer.profile, origin.layer);
    try testing.expectEqualStrings("c.json", origin.source);
}

test "a profile inherits others, parents first, and says which one set a value" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\port = 1
        \\[profiles.base]
        \\port = 2
        \\host = "base"
        \\log = "base"
        \\[profiles.loud]
        \\log = "debug"
        \\[profiles.prod]
        \\inherits = ["base", "loud"]
        \\host = "prod"
    , .toml, null);
    try config.useProfile("prod");
    try testing.expectEqual(2, (try config.get("port")).?.int);
    try testing.expectEqualStrings("prod", (try config.get("host")).?.string);
    try testing.expectEqualStrings("debug", (try config.get("log")).?.string);
    try testing.expectEqual(null, try config.get("inherits"));
    const port = (try config.explain("port")).?;
    try testing.expectEqualStrings("base", port.profile);
    try testing.expectEqualStrings("prod", (try config.explain("host")).?.profile);
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.print("{f}", .{port});
    try testing.expectEqualStrings("profile base (c.toml)", text.written());
    try config.checkProfiles(null);
    const chain = try config.profileChainOf(config.cache.allocator(), "prod");
    try testing.expectEqual(3, chain.len);
    try testing.expectEqualStrings("loud", chain[1]);
    // The profile layer holds what the whole chain set, without `inherits`.
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .layer = .profile });
    try testing.expect(std.mem.indexOf(u8, out.written(), "inherits") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"port\": 2") != null);
}

test "inheriting nested tables leaves the parent profile as it was" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\[profiles.base.server]
        \\host = "base"
        \\port = 1
        \\[profiles.prod]
        \\inherits = "base"
        \\[profiles.prod.server]
        \\host = "prod"
    , .toml, null);
    try config.useProfile("prod");
    try testing.expectEqualStrings("prod", (try config.get("server.host")).?.string);
    try testing.expectEqual(1, (try config.get("server.port")).?.int);
    try config.useProfile("base");
    try testing.expectEqualStrings("base", (try config.get("server.host")).?.string);
    try config.useProfile(null);
    try testing.expectEqual(null, try config.get("server.host"));
}

test "a missing parent or a cycle of profiles is reported, with a suggestion" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\[profiles.base]
        \\port = 2
        \\[profiles.prod]
        \\inherits = "bsae"
        \\[profiles.a]
        \\inherits = "b"
        \\[profiles.b]
        \\inherits = "a"
        \\port = 3
    , .toml, null);
    try config.useProfile("prod");
    var diag: Diagnostic = .{};
    try testing.expectError(error.BadProfile, config.checkProfiles(&diag));
    try testing.expectEqualStrings("profiles.prod.inherits", diag.key);
    try testing.expectEqualStrings(
        "inherits \"bsae\", which is not a profile; did you mean \"base\"?",
        diag.message,
    );
    try config.useProfile("a");
    try testing.expectError(error.BadProfile, config.checkProfiles(&diag));
    try testing.expectEqualStrings("profiles inherit in a cycle: a -> b -> a", diag.message);
    // The rest of the chain still applies.
    try testing.expectEqual(3, (try config.get("port")).?.int);
}

test "a secret in an inherited profile stays secret" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\[profiles.base.db]
        \\password = "hunter2"
        \\[profiles.prod]
        \\inherits = "base"
    , .toml, null);
    try config.markSecret("profiles.base.db.password");
    try config.useProfile("prod");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
}

test "decode reads the environment for declared keys" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("SVC_SERVER_HOST", "example.com");
    try environ.put("SVC_TOKEN", "hunter2");
    config.useEnv(&environ);
    try config.useEnvPrefix("svc");
    const app = try config.decode(App, .{}, null);
    try testing.expectEqualStrings("example.com", app.server.host);
    try testing.expectEqual(8080, app.server.port);
    try testing.expectEqualStrings("hunter2", app.token.?);
    try config.set("debug", true);
    // `app` was copied into the long-lived arena, so it survives the rebuild.
    _ = try config.resolve();
    try testing.expectEqualStrings("example.com", app.server.host);
}

test "write redacts secrets" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{ .token = "hunter2" });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), redacted) != null);
    out.clearRetainingCapacity();
    try config.write(&out.writer, .json, .{ .redact = false });
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") != null);
}

test "keys are sorted leaves" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{});
    const all = try config.keys();
    const expected = [_][]const u8{ "debug", "server.host", "server.port" };
    try testing.expectEqual(expected.len, all.len);
    for (expected, all) |e, k| try testing.expectEqualStrings(e, k);
}

test "repeated flags become arrays" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const records = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "tag", .value = "a" },
        .{ .name = "tag", .value = "b" },
        .{ .name = "tag", .value = "c" },
    };
    try config.bindFlags(&records, .{ .prefix = "build" });
    const tags = (try config.getStringList("build.tag")).?;
    try testing.expectEqual(3, tags.len);
    try testing.expectEqualStrings("c", tags[2]);
}

test flagText {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("app.toml",
        \\name = "web"
        \\port = 8080
        \\ratio = 0.5
        \\debug = true
        \\tags = ["a", "b", 3]
        \\mixed = [1, [2]]
        \\[serve]
        \\host = "::1"
    , .toml, null);
    try testing.expectEqualStrings("web", (try config.flagText("name")).?);
    try testing.expectEqualStrings("8080", (try config.flagText("port")).?);
    try testing.expectEqualStrings("0.5", (try config.flagText("ratio")).?);
    try testing.expectEqualStrings("true", (try config.flagText("debug")).?);
    try testing.expectEqualStrings("a,b,3", (try config.flagText("tags")).?);
    try testing.expectEqualStrings("::1", (try config.flagText("serve.host")).?);
    try testing.expectEqual(null, try config.flagText("mixed"));
    try testing.expectEqual(null, try config.flagText("serve"));
    try testing.expectEqual(null, try config.flagText("missing"));
    // The text outlives changes to the configuration.
    const name = (try config.flagText("name")).?;
    try config.set("name", "changed");
    try testing.expectEqualStrings("web", name);
    try testing.expectEqualStrings("changed", (try config.flagText("name")).?);
}

test "typed getters report mismatches" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.set("name", "x");
    try config.set("timeout", "1m");
    try testing.expectEqual(std.time.ns_per_min, (try config.getDuration("timeout")).?.ns);
    try testing.expectEqual(null, try config.getBool("missing"));
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.getAs(u8, "name", &diag));
    try testing.expectEqualStrings("name", diag.key);
}

test "a non-table document is rejected" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, config.loadText("x.json", "[1]", .json, &diag));
    try testing.expectEqualStrings(
        "a configuration file must hold a table at the top level",
        diag.message,
    );
}

test "the configuration directory follows each system's convention" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expectEqual(null, try appConfigDir(a, &environ, .linux, "app"));
    try environ.put("HOME", "/home/u");
    try environ.put("USERPROFILE", "C:\\Users\\u");
    const linux = (try appConfigDir(a, &environ, .linux, "app")).?;
    try testing.expectEqualStrings("/home/u/.config/app", linux);
    const mac = (try appConfigDir(a, &environ, .macos, "app")).?;
    try testing.expectEqualStrings("/home/u/Library/Application Support/app", mac);
    const win = (try appConfigDir(a, &environ, .windows, "app")).?;
    try testing.expectEqualStrings("C:\\Users\\u\\AppData\\Roaming\\app", win);
    try environ.put("XDG_CONFIG_HOME", "relative"); // Ignored, as XDG says.
    try environ.put("APPDATA", "D:\\Roaming");
    try testing.expectEqualStrings(linux, (try appConfigDir(a, &environ, .linux, "app")).?);
    const roaming = (try appConfigDir(a, &environ, .windows, "app")).?;
    try testing.expectEqualStrings("D:\\Roaming\\app", roaming);
    try environ.put("XDG_CONFIG_HOME", "/x");
    try testing.expectEqualStrings("/x/app", (try appConfigDir(a, &environ, .freebsd, "app")).?);
}

test "loadAppFile: the named file, the variable's, or the one in the configuration directory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "conf/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app/config.toml", .data = "a = 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.toml", .data = "a = 2\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const conf = try std.fs.path.join(testing.allocator, &.{ root, "conf" });
    defer testing.allocator.free(conf);
    const other = try std.fs.path.join(testing.allocator, &.{ root, "other.toml" });
    defer testing.allocator.free(other);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("XDG_CONFIG_HOME", conf);
    try environ.put("HOME", root);

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectError(error.NoConfigDir, config.loadAppFile(io, "app", .{}, null));
    config.useEnv(&environ);
    if (@import("builtin").os.tag != .windows) {
        const found = try config.loadAppFile(io, "app", .{ .env = "APP_CONFIG" }, null);
        try testing.expect(found.found);
        try testing.expect(std.mem.endsWith(u8, found.path, "/conf/app/config.toml"));
        try testing.expectEqual(1, (try config.getInt(u8, "a")).?);
    }
    try environ.put("APP_CONFIG", other);
    const from_env = try config.loadAppFile(io, "app", .{ .env = "APP_CONFIG" }, null);
    try testing.expectEqualStrings(other, from_env.path);
    try testing.expectEqual(2, (try config.getInt(u8, "a")).?);
    // A missing file is not an error: it says where one would go.
    const missing = try config.loadAppFile(io, "app", .{ .path = "/nonexistent/app.toml" }, null);
    try testing.expect(!missing.found);
    try testing.expectEqualStrings("/nonexistent/app.toml", missing.path);
}

test "findFile searches directories and extensions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/app.yaml", .data = "a: 1\n" });
    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buffer);
    const base = base_buffer[0..base_len];

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("BASE", base);
    config.useEnv(&environ);
    const dirs = [_][]const u8{ "$UNSET/x", "$BASE", "$BASE/etc" };
    const found = (try config.findFile(io, .{ .name = "app", .dirs = &dirs })).?;
    try testing.expect(std.mem.endsWith(u8, found, "app.yaml"));
    try config.loadFile(io, .cwd(), found, null, null);
    try testing.expectEqual(1, (try config.get("a")).?.int);
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "nope", .dirs = &dirs }));
}

test "findFile expands ~ from HOME and skips unset or empty variables" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, ".config/app");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/app/app.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/app/app.toml", .data = "" });
    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = base_buffer[0..try tmp.dir.realPath(io, &base_buffer)];

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const dirs = [_][]const u8{ "$UNSET", "$EMPTY/.config/app", "~/.config/app" };
    // Without an environment, every variable is unset and `~` cannot expand.
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &dirs }));

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("EMPTY", "");
    config.useEnv(&environ);
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &dirs }));

    try environ.put("HOME", base);
    const found = (try config.findFile(io, .{ .name = "app", .dirs = &dirs })).?;
    try testing.expect(std.mem.startsWith(u8, found, base));
    // Formats are tried in order, TOML first by default.
    try testing.expect(std.mem.endsWith(u8, found, "app.toml"));
    const json_only = (try config.findFile(io, .{
        .name = "app",
        .dirs = &.{"~/.config/app"},
        .formats = &.{.json},
    })).?;
    try testing.expect(std.mem.endsWith(u8, json_only, "app.json"));
    // `~` alone is the home directory; `~name` is not expanded.
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &.{"~"} }));
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &.{"~x"} }));
}

test "loadFile reports missing files, unknown formats, and syntax errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.toml", .data = "a = 1\nb = \n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "good.txt", .data = "a: 1\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectError(
        error.FileNotFound,
        config.loadFile(io, tmp.dir, "missing.toml", null, null),
    );
    // The format is decided before the file is read.
    try testing.expectError(
        error.UnknownFormat,
        config.loadFile(io, tmp.dir, "missing.xml", null, null),
    );
    try testing.expectError(
        error.UnknownFormat,
        config.loadFile(io, tmp.dir, "good.txt", null, null),
    );
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.SyntaxError,
        config.loadFile(io, tmp.dir, "bad.toml", null, &diag),
    );
    try testing.expectEqual(2, diag.line);
    try testing.expectEqual(5, diag.column);
    try testing.expectEqualStrings("expected a value", diag.message);
    try testing.expectEqualStrings("bad.toml", diag.file);
    var shown: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&shown, "{f}", .{diag});
    try testing.expectEqualStrings("bad.toml:2:5: expected a value", line);
    // A failed load adds nothing.
    try testing.expectEqual(0, (try config.keys()).len);
    // An explicit format overrides the extension.
    try config.loadFile(io, tmp.dir, "good.txt", .yaml, null);
    const origin = (try config.explain("a")).?;
    try testing.expectEqualStrings("good.txt", origin.source);
}

test "write one layer" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("a", 1);
    try config.loadText("f.json", "{\"b\": 2, \"profiles\": {\"p\": {\"b\": 3}}}", .json, null);
    try config.set("c", 3);
    try config.setDefault("token", "hunter2");
    try config.markSecret("token");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .layer = .default });
    try testing.expectEqualStrings(
        "{\n  \"a\": 1,\n  \"token\": \"<redacted>\"\n}\n",
        out.written(),
    );
    out.clearRetainingCapacity();
    // The file layer as loaded, profiles included.
    try config.write(&out.writer, .yaml, .{ .layer = .file });
    try testing.expectEqualStrings("b: 2\nprofiles:\n  p:\n    b: 3\n", out.written());
    out.clearRetainingCapacity();
    try config.write(&out.writer, .toml, .{ .layer = .override });
    try testing.expectEqualStrings("c = 3\n", out.written());
    out.clearRetainingCapacity();
    try config.write(&out.writer, .toml, .{ .layer = .env });
    try testing.expectEqualStrings("", out.written());
    // Redacting works on a copy: the layer keeps its value.
    try testing.expectEqualStrings("hunter2", (try config.getString("token")).?);
}

test "a dotenv source expands variables from the environment given to useEnv" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const source = "URL=http://${HOST:-localhost}:$PORT/\n";
    try config.loadText("a.env", source, .dotenv, null);
    try testing.expectEqualStrings("http://localhost:/", (try config.getString("url")).?);

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("HOST", "example.com");
    try environ.put("PORT", "80");
    config.useEnv(&environ);
    try config.loadText("b.env", source, .dotenv, null);
    try testing.expectEqualStrings("http://example.com:80/", (try config.getString("url")).?);
    try testing.expectEqualStrings("b.env", (try config.explain("url")).?.source);
}

test "unknownEnv names variables with the prefix that no setting reads" {
    const Settings = struct {
        server: struct { host: []const u8 = "localhost", port: u16 = 8080 } = .{},
        token: ?[]const u8 = null,
    };
    const app = settings_.settings(Settings, field.none, .{ .fields = .{
        .token = .{ .env = "API_TOKEN" },
    } });
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "1");
    try environ.put("APP_SERVR_PORT", "2");
    try environ.put("app_server_host", "h");
    try environ.put("APP_CONFIG", "x.toml");
    try environ.put("APP_ZZZZZZZZ", "?");
    try environ.put("API_TOKEN", "t");
    try environ.put("HOME", "/home/x");
    var config: Config = try .initFor(app, testing.allocator);
    defer config.deinit();
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const unknown = try config.unknownEnv(arena.allocator(), .{ .ignore = &.{"APP_CONF*"} });
    try testing.expectEqual(2, unknown.len);
    try testing.expectEqualStrings("$APP_SERVR_PORT", unknown[0].key);
    const hint = "no setting reads it; did you mean $APP_SERVER_PORT?";
    try testing.expectEqualStrings(hint, unknown[0].message);
    try testing.expectEqualStrings("$APP_ZZZZZZZZ", unknown[1].key);
    try testing.expectEqualStrings("no setting reads it", unknown[1].message);
    // `app_server_host` lacks the prefix as written. Without registered keys, any
    // variable may be meant.
    var plain: Config = .init(testing.allocator);
    defer plain.deinit();
    plain.useEnv(&environ);
    try plain.useEnvPrefix("APP");
    try testing.expectEqual(0, (try plain.unknownEnv(arena.allocator(), .{})).len);
}

test "bindEnv wins over the automatic name" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("server.port", 1);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "2");
    try environ.put("PORT", "3");
    config.useEnv(&environ);
    try config.useEnvPrefix("app");
    try testing.expectEqual(2, (try config.getInt(u16, "server.port")).?);
    try config.bindEnv("server.port", "PORT");
    try testing.expectEqual(3, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqualStrings("PORT", (try config.explain("server.port")).?.source);
    // A bound key reads only its own variable: when that is unset, the automatic name is
    // not consulted and the lower layers show through.
    try config.bindEnv("server.port", "UNSET_PORT");
    try testing.expectEqual(1, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqual(Layer.default, (try config.explain("server.port")).?.layer);
    // A binding needs no other source for its key.
    try environ.put("ONLY_ENV", "x");
    try config.bindEnv("extra.key", "ONLY_ENV");
    try testing.expectEqualStrings("x", (try config.getString("extra.key")).?);
}

test "an environment variable that crosses a lower layer's scalar is ignored" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("a", 1);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("AB", "x");
    try environ.put("A_B", "y");
    config.useEnv(&environ);
    try config.bindEnv("a.b", "AB");
    try config.useEnvPrefix("");
    try config.registerKeys(&.{"a.b"});
    try testing.expectEqual(1, (try config.get("a")).?.int);
    try testing.expectEqual(null, try config.get("a.b"));
    try testing.expectEqual(null, try config.explain("a.b"));
    try testing.expectEqual(Layer.default, (try config.explain("a")).?.layer);
}

test "useProfile(null) clears the profile, and profileNames lists them" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectEqual(0, config.profileNames().len);
    try config.loadText("c.yaml",
        \\port: 1
        \\profiles:
        \\  staging: {port: 2}
        \\  prod:
        \\    port: 3
        \\    only: here
    , .yaml, null);
    const names = config.profileNames();
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("staging", names[0]);
    try testing.expectEqualStrings("prod", names[1]);
    try config.useProfile("prod");
    try testing.expectEqual(3, (try config.get("port")).?.int);
    try testing.expectEqualStrings("here", (try config.getString("only")).?);
    try config.useProfile(null);
    try testing.expectEqual(1, (try config.get("port")).?.int);
    try testing.expectEqual(null, try config.get("only"));
    try testing.expectEqual(Layer.file, (try config.explain("port")).?.layer);
    // A profile that does not exist changes nothing.
    try config.useProfile("nope");
    try testing.expectEqual(1, (try config.get("port")).?.int);
    // Profile keys are not part of the effective tree, so they have no origin either.
    try testing.expectEqual(null, try config.explain("profiles.prod.port"));
    try testing.expectEqual(null, try config.explain("profiles"));
}

test "profileNames is empty when profiles is not a table" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json", "{\"profiles\": [1]}", .json, null);
    try testing.expectEqual(0, config.profileNames().len);
    try config.useProfile("x");
    try testing.expectEqual(0, (try config.keys()).len);
}

test "explain on a table key, a quoted spelling, and a replaced table" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("server.host", "h");
    try config.setDefault("server.port", 1);
    try config.loadText("f.toml", "[server]\nport = 2\n", .toml, null);
    // A table reports its last-recorded leaf.
    const table = (try config.explain("server")).?;
    try testing.expectEqual(Layer.file, table.layer);
    try testing.expectEqualStrings("f.toml", table.source);
    try testing.expectEqual(Layer.default, (try config.explain("\"server\".\"host\"")).?.layer);
    try testing.expectEqual(null, try config.explain("server.missing"));
    try testing.expectEqual(null, try config.explain("bad..path"));
    // An override replaces the table with a scalar: the old leaves have no origin.
    try config.set("server", "flat");
    try testing.expectEqual(Layer.override, (try config.explain("server")).?.layer);
    try testing.expectEqual(null, try config.explain("server.port"));
}

test "Origin.format" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.print("{f}; {f}", .{
        Origin{ .layer = .env, .source = "APP_PORT" },
        Origin{ .layer = .default },
    });
    try testing.expectEqualStrings("env (APP_PORT); default", writer.buffered());
}

test "setDefaults then decode rejecting unknown keys" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{ .token = "t" });
    const app = try config.decode(App, .{ .unknown = .reject }, null);
    try testing.expectEqual(8080, app.server.port);
    try testing.expectEqualStrings("t", app.token.?);
    try testing.expect(config.isSecret("token"));
    try config.loadText("x.json", "{\"server\": {\"prot\": 1}}", .json, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.UnknownField, config.decode(App, .{ .unknown = .reject }, &diag));
    try testing.expectEqualStrings("server.prot", diag.key);
    _ = try config.decode(App, .{}, null);
}

test "keys' .env bind a variable to a field" {
    const Plain = struct {
        server: struct { port: u16 = 8080 } = .{},
        token: ?[]const u8 = null,
    };
    const Settings = settings_.settings(Plain, field.Set(.{field.Spec(Plain){ .fields = .{
        .token = .{ .secret = true },
    } }}), .{ .fields = .{
        .server = .{ .fields = .{ .port = .{ .env = "PORT" } } },
        .token = .{ .env = "API_TOKEN" },
    } });
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PORT", "9000");
    try environ.put("API_TOKEN", "t");
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useEnv(&environ);
    try config.setDefaults(Settings, .{});
    try testing.expectEqual(9000, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqual(Layer.env, (try config.explain("server.port")).?.layer);
    // `decode` binds them too, and an explicit `bindEnv` wins.
    var other: Config = .init(testing.allocator);
    defer other.deinit();
    other.useEnv(&environ);
    try other.bindEnv("server.port", "OTHER_PORT");
    const settings = try other.decode(Settings, .{}, null);
    try testing.expectEqualStrings("t", settings.token.?);
    try testing.expectEqual(8080, settings.server.port);
}

test "compile-time defaults from a .zon file" {
    const Settings = struct {
        server: struct { host: []const u8 = "localhost", port: u16 = 8080 } = .{},
        level: enum { info, debug } = .info,
        tags: []const []const u8 = &.{},
        ratio: f64 = 1,
        debug: bool = false,
        token: ?[]const u8 = null,
    };
    const Keyed = settings_.settings(Settings, field.Set(.{field.Spec(Settings){ .fields = .{
        .token = .{ .secret = true },
    } }}), .{});
    const defaults: Settings = @import("testdata/defaults.zon");
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(Keyed, defaults);
    try testing.expectEqualStrings("0.0.0.0", (try config.getString("server.host")).?);
    try testing.expectEqual(9000, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqualStrings("debug", (try config.getString("level")).?);
    try testing.expect(config.isSecret("token"));
    const settings = try config.decode(Keyed, .{ .unknown = .reject }, null);
    try testing.expectEqualStrings("api", settings.tags[1]);
    try testing.expectEqual(0.75, settings.ratio);
    try testing.expectEqual(false, settings.debug);

    // The ZON codec reads the same file to the same tree, apart from the field left to
    // its default.
    const a = config.arena.allocator();
    var tree = try @import("zon.zig").parse(a, @embedFile("testdata/defaults.zon"), null);
    try tree.put(a, "debug", .{ .bool = false });
    try testing.expect(tree.eql(config.layers[@backingInt(Layer.default)]));
}

test "a .zon file loads like any other" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.zon", ".{ .server = .{ .port = 1 }, .debug = true }", .zon, null);
    const app = try config.decode(App, .{ .unknown = .reject }, null);
    try testing.expectEqual(1, app.server.port);
    try testing.expectEqual(true, app.debug);
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.SyntaxError,
        config.loadText("bad.zon", ".{\n    .a = 1,\n    .a = 2,\n}", .zon, &diag),
    );
    try testing.expectEqual(2, diag.line);
    try testing.expectEqualStrings("duplicate struct field name", diag.message);
    try testing.expectError(error.SyntaxError, config.loadText("s.zon", "1", .zon, &diag));
    try testing.expectEqualStrings(
        "a configuration file must hold a table at the top level",
        diag.message,
    );
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .zon, .{});
    try testing.expectEqualStrings(
        \\.{
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 1,
        \\    },
        \\    .debug = true,
        \\}
        \\
    , out.written());
}

test "decode reports a bad environment value by key" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "eighty");
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.decode(App, .{}, &diag));
    try testing.expectEqualStrings("server.port", diag.key);
}

test "repeated mutation rebuilds without leaking or growing the cache" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{});
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_DEBUG", "true");
    config.useEnv(&environ);
    try config.useEnvPrefix("app");
    var settled: usize = 0;
    for (0..2000) |i| {
        try config.set("server.port", @as(u16, @intCast(i)));
        try testing.expectEqual(i, (try config.getInt(u16, "server.port")).?);
        try testing.expectEqual(true, (try config.getBool("debug")).?);
        _ = try config.keys();
        _ = try config.explain("server");
        if (i == 100) settled = config.cache.queryCapacity();
    }
    // The effective tree is rebuilt in a reset arena, so its memory stays bounded.
    try testing.expect(config.cache.queryCapacity() <= 2 * settled);
}

test "typed getters coerce and report" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.yaml",
        \\port: 8080
        \\ratio: 0.5
        \\on: "yes"
        \\size: 10KiB
        \\tags: [a, b]
        \\csv: "x,y"
        \\nested: {deep: {n: "not a number"}}
    , .yaml, null);
    try testing.expectEqualStrings("8080", (try config.getString("port")).?);
    try testing.expectEqual(0.5, (try config.getFloat("ratio")).?);
    try testing.expectEqual(8080.0, (try config.getFloat("port")).?);
    try testing.expectEqual(true, (try config.getBool("on")).?);
    try testing.expectEqual(10 * 1024, (try config.getByteSize("size")).?.bytes);
    try testing.expectEqual(2, (try config.getStringList("tags")).?.len);
    try testing.expectEqualStrings("y", (try config.getStringList("csv")).?[1]);
    try testing.expectError(error.InvalidValue, config.getInt(u8, "port"));
    try testing.expectError(error.InvalidValue, config.getString("nested"));
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.getAs(u8, "nested.deep.n", &diag));
    try testing.expectEqualStrings("nested.deep.n", diag.key);
    try testing.expect(try config.isSet("nested.deep"));
    try testing.expect(!try config.isSet("nested.shallow"));
    try testing.expect(!config.unset("port")); // Only the override layer is unset.
    try testing.expectEqual(null, try config.getDuration("missing"));
}

test "bindFlags with a prefix, without snake case, and with typed text" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Record = struct { name: []const u8, value: []const u8 };
    const records = [_]Record{
        .{ .name = "dry-run", .value = "true" },
        .{ .name = "level", .value = "3" },
        .{ .name = "ratio", .value = "0.25" },
        .{ .name = "name", .value = "x y" },
        .{ .name = "level", .value = "four" },
    };
    try config.bindFlags(&records, .{ .prefix = "cmd", .naming = .preserve });
    try testing.expectEqual(true, (try config.get("cmd.dry-run")).?.bool);
    // The deprecated boolean still keeps the name.
    try config.bindFlags(records[0..1], .{ .prefix = "old", .snake_case = false });
    try testing.expectEqual(true, (try config.get("old.dry-run")).?.bool);
    try testing.expectEqual(0.25, (try config.get("cmd.ratio")).?.float);
    const level = (try config.get("cmd.level")).?.array.items;
    try testing.expectEqual(3, level[0].int);
    try testing.expectEqualStrings("four", level[1].string);
    try testing.expectEqualStrings("--level", (try config.explain("cmd.level")).?.source);
    try config.setFlag("cmd.name", "z");
    try testing.expectEqualStrings("z", (try config.getString("cmd.name")).?);
    // Within one call, a flag cannot nest under another flag's value.
    const clash = [_]Record{
        .{ .name = "a", .value = "1" },
        .{ .name = "a.b", .value = "2" },
    };
    try testing.expectError(error.NotATable, config.bindFlags(&clash, .{}));
    // Across calls the layer merges as layers do: a later table replaces a scalar.
    try config.setFlag("cmd.name.x", "1");
    try testing.expectEqual(1, (try config.get("cmd.name.x")).?.int);
}

test "bindFlags sets the key a record names, and leaves out flags that are not settings" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(struct {
        depth: u8 = 3,
        fetch: struct { concurrency: u8 = 4 } = .{},
    }, .{});
    const Record = struct { name: []const u8, value: []const u8, key: ?[]const u8 = null };
    const records = [_]Record{
        .{ .name = "config", .value = "/etc/app.toml" },
        .{ .name = "depth", .value = "1" },
        .{ .name = "jobs", .value = "8", .key = "fetch.concurrency" },
    };
    try config.bindFlags(&records, .{});
    try testing.expectEqual(null, try config.get("config"));
    try testing.expectEqual(1, (try config.getInt(u8, "depth")).?);
    try testing.expectEqual(8, (try config.getInt(u8, "fetch.concurrency")).?);
    try testing.expectEqualStrings("--jobs", (try config.explain("fetch.concurrency")).?.source);
    // `setFlag` names its key, so it always binds.
    try config.setFlag("extra", "x");
    try testing.expectEqualStrings("x", (try config.getString("extra")).?);
}

test "secrets nested and in arrays are redacted" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json",
        \\{"db": {"url": "postgres://u:p@h"}, "keys": ["k1", "k2"]}
    , .json, null);
    try config.markSecret("db.url");
    try config.markSecret("keys.1");
    try config.markSecret("not.there");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .redact = true });
    try testing.expect(std.mem.indexOf(u8, out.written(), "postgres") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "k2") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "k1") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "not") == null);
    try testing.expect(config.isSecret("db.url"));
    try testing.expect(!config.isSecret("db"));
}

test "${secret:cmd:...} runs an allowed command, and is off until turned on" {
    const Answer = struct {
        fn run(
            _: ?*anyopaque,
            _: Io,
            _: Allocator,
            argv: []const []const u8,
            _: *const SecretCommandOptions,
        ) anyerror!secret_command.Output {
            if (std.mem.eql(u8, argv[1], "bad")) {
                return .{ .status = 2, .stdout = "", .stderr = "no such item" };
            }
            return .{ .status = 0, .stdout = "hunter2\n", .stderr = "" };
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "c.toml",
        .data = "token = \"${secret:cmd:vault 'kv/a}b'}\"\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "d.toml", .data = "x = \"${secret:cmd:vault bad}\"" });
    var off: Config = .init(testing.allocator);
    defer off.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SecretNotFound, off.loadFile(io, tmp.dir, "c.toml", null, &diag));
    try testing.expectEqualStrings(
        "no secret ${secret:cmd:vault 'kv/a}b'}: command secrets are off " ++
            "(Config.useSecretCommands)",
        diag.message,
    );

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useSecretCommands(.{ .allow = &.{"vault"}, .runner = .{ .run = Answer.run } });
    try config.loadFile(io, tmp.dir, "c.toml", null, null);
    try testing.expectEqualStrings("hunter2", (try config.get("token")).?.string);
    try testing.expect(config.isSecret("token"));
    const bad = config.loadFile(io, tmp.dir, "d.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, bad);
    try testing.expectEqualStrings(
        "no secret ${secret:cmd:vault bad}: \"vault bad\" exited with status 2: no such item",
        diag.message,
    );
    const unclosed = "x = \"${secret:cmd:pass bob's}\"";
    try tmp.dir.writeFile(io, .{ .sub_path = "e.toml", .data = unclosed });
    const open = config.loadFile(io, tmp.dir, "e.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, open);
    try testing.expect(std.mem.indexOf(u8, diag.message, "closing }") != null);

    // An app's own `cmd` provider is asked instead.
    var own: Config = .init(testing.allocator);
    defer own.deinit();
    try own.addSecretProvider("cmd", .{ .fetch = fakeVault });
    try tmp.dir.writeFile(io, .{ .sub_path = "f.toml", .data = "x = \"${secret:cmd:db}\"" });
    try own.loadFile(io, tmp.dir, "f.toml", null, null);
    try testing.expectEqualStrings("s3cret", (try own.get("x")).?.string);
}

test "a reference to a secret is redacted where it expands" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\[db]
        \\password = "hunter2"
        \\url = "pg://u:${db.password}@h"
        \\again = "${db.url}"
        \\[vault]
        \\token = "tok3n"
        \\[app]
        \\auth = "Bearer ${vault.token}"
        \\host = "h"
    , .toml, null);
    try config.markSecret("db.password");
    try config.markSecret("vault");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .toml, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "tok3n") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "host = \"h\"") != null);
    // Only what is written is redacted; the value itself still expands.
    try testing.expectEqualStrings("pg://u:hunter2@h", (try config.get("db.url")).?.string);
}

test "marking a secret after a get redacts the references that expanded it" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\password = "hunter2"
        \\url = "pg://u:${password}@h"
    , .toml, null);
    try testing.expectEqualStrings("pg://u:hunter2@h", (try config.get("url")).?.string);
    try config.markSecret("password");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .toml, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
}

test "a date-time expands to its text in a reference, and is redacted as a secret" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\born = 1979-05-27
        \\file = "backup-${born}.tar"
    , .toml, null);
    try config.markSecret("born");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .toml, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "1979") == null);
    try testing.expectEqualStrings("backup-1979-05-27.tar", (try config.get("file")).?.string);
}

test "a scalar or empty document is handled per format" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectError(
        error.SyntaxError,
        config.loadText("x.yaml", "just text", .yaml, null),
    );
    try config.loadText("e.yaml", "", .yaml, null);
    try config.loadText("e.toml", "", .toml, null);
    try config.loadText("e.env", "", .dotenv, null);
    try testing.expectEqual(0, (try config.keys()).len);
}

test "write shows the derived profile and env layers" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json",
        \\{"port": 1, "name": "n", "profiles": {"prod": {"port": 2}}}
    , .json, null);
    try config.useProfile("prod");
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_NAME", "from-env");
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .layer = .profile });
    try testing.expectEqualStrings("{\n  \"port\": 2\n}\n", out.written());
    out.clearRetainingCapacity();
    try config.write(&out.writer, .json, .{ .layer = .env });
    try testing.expectEqualStrings("{\n  \"name\": \"from-env\"\n}\n", out.written());
}

test "lists at an append key accumulate across files and layers" {
    const Settings = settings_.settings(struct {
        plugins: []const []const u8 = &.{"core"},
        tags: []const []const u8 = &.{"default"},
    }, field.none, .{ .fields = .{ .plugins = .{ .merge = .append } } });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(Settings, .{});
    try config.loadText("a.json", "{\"plugins\": [\"a\"], \"tags\": [\"a\"]}", .json, null);
    try config.loadText("b.json", "{\"plugins\": [\"b\"], \"tags\": [\"b\"]}", .json, null);
    const plugins = (try config.get("plugins")).?.array.items;
    try testing.expectEqual(3, plugins.len);
    try testing.expectEqualStrings("core", plugins[0].string);
    try testing.expectEqualStrings("a", plugins[1].string);
    try testing.expectEqualStrings("b", plugins[2].string);
    // Without the strategy, the last list wins.
    const tags = (try config.get("tags")).?.array.items;
    try testing.expectEqual(1, tags.len);
    try testing.expectEqualStrings("b", tags[0].string);

    try config.setMerge("plugins", .replace);
    try config.set("plugins", &[_][]const u8{"only"});
    try testing.expectEqual(1, (try config.get("plugins")).?.array.items.len);
}

test "loadDir merges conf.d files in name order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "conf.d/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/20-local.toml", .data = "port = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/10-base.yaml", .data = "port: 1\nname: x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/.hidden.toml", .data = "port = 9\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/README.md", .data = "# not config\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/sub/30.toml", .data = "port = 3\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectEqual(2, try config.loadDir(io, tmp.dir, "conf.d", null));
    try testing.expectEqual(2, (try config.get("port")).?.int);
    try testing.expectEqualStrings("x", (try config.get("name")).?.string);
    const origin = (try config.explain("port")).?;
    try testing.expect(std.mem.endsWith(u8, origin.source, "20-local.toml"));
    try testing.expectError(error.FileNotFound, config.loadDir(io, tmp.dir, "missing", null));
}

test "reload re-reads files and reports what changed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\nname = \"a\"\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadText("inline", "{\"extra\": true}", .json, null);
    try config.set("forced", 1);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(0, (try config.reload(io, a, null)).len);

    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 2\nadded = 3\n" });
    const changes = try config.reload(io, a, null);
    try testing.expectEqual(3, changes.len);
    try testing.expectEqualStrings("added", changes[0].key);
    try testing.expectEqualStrings("name", changes[1].key);
    try testing.expectEqual(null, changes[1].new);
    try testing.expectEqualStrings("port", changes[2].key);
    try testing.expectEqual(2, changes[2].new.?.int);
    // The other sources are untouched.
    try testing.expect((try config.get("extra")).?.bool);
    try testing.expectEqual(1, (try config.get("forced")).?.int);

    // A broken file changes nothing.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = \n" });
    try testing.expectError(error.SyntaxError, config.reload(io, a, null));
    try testing.expectEqual(2, (try config.get("port")).?.int);
}

test "deprecated names are the new ones" {
    try testing.expectEqual(&loadText, &loadSource);
    try testing.expectEqual(&useEnvPrefix, &automaticEnv);
    try testing.expectEqual(&useCaseInsensitiveKeys, &ignoreKeyCase);
    try testing.expect(GetError == decoding.Error);
    try testing.expect(Merge == settings_.Merge);
}

test "useCaseInsensitiveKeys makes keys from every source one key" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_HOST", "from-env");
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useCaseInsensitiveKeys();
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");
    try config.setDefault("Server.Port", 1);
    try config.loadText("a.yaml", "server:\n  PORT: 2\n  Host: file\nToken: s\n", .yaml, null);
    try config.markSecret("TOKEN");
    try testing.expectEqual(2, (try config.get("SERVER.port")).?.int);
    try testing.expectEqualStrings("from-env", (try config.get("server.host")).?.string);
    try testing.expectEqual(Layer.file, (try config.explain("Server.Port")).?.layer);
    try testing.expect(config.isSecret("token"));
    const keys_found = try config.keys();
    try testing.expectEqual(3, keys_found.len);
    try testing.expectEqualStrings("server.host", keys_found[0]);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"token\": \"<redacted>\"") != null);
}

test "an INI file with sections in any case and keys given more than once" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useCaseInsensitiveKeys();
    config.useIni(.{ .repeated = .list });
    try config.loadText(".plzconfig",
        \\[Build]
        \\Path = /usr/local/bin
        \\path = /usr/bin
        \\timeout = 600
        \\[build]
        \\path = /bin
        \\[cache]
        \\dir = .plz-cache
    , .ini, null);
    const Settings = struct {
        build: struct { path: []const []const u8 = &.{}, timeout: u32 = 0 } = .{},
        cache: struct { dir: []const u8 = "" } = .{},
    };
    const got = try config.decode(Settings, .{}, null);
    try testing.expectEqual(3, got.build.path.len);
    try testing.expectEqualStrings("/usr/local/bin", got.build.path[0]);
    try testing.expectEqualStrings("/bin", got.build.path[2]);
    try testing.expectEqual(600, got.build.timeout);
    try testing.expectEqualStrings(".plz-cache", got.cache.dir);
    // A key that is not a list, given twice, is an error naming it.
    try config.loadText("twice.ini", "[build]\ntimeout = 1\ntimeout = 2\n", .ini, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.decode(Settings, .{}, &diag));
    try testing.expectEqualStrings("build.timeout", diag.key);
}

test "references expand across layers, and cycles and missing keys are reported" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\host = "example.com"
        \\port = 8080
        \\url = "http://${host}:${port}/${path}"
        \\path = "v1"
        \\literal = "$${host}"
        \\[nested]
        \\again = "${url}"
    , .toml, null);
    try config.set("path", "v2");
    try testing.expectEqualStrings("http://example.com:8080/v2", (try config.get("url")).?.string);
    const again = (try config.get("nested.again")).?.string;
    try testing.expectEqualStrings("http://example.com:8080/v2", again);
    try testing.expectEqualStrings("${host}", (try config.get("literal")).?.string);
    try config.checkReferences(null);

    try config.set("a", "${b}");
    try config.set("b", "x${a}");
    try config.set("c", "${missing}");
    var diag: Diagnostic = .{};
    try testing.expectError(error.BadReference, config.checkReferences(&diag));
    // Reported at the key whose reference closes the cycle.
    try testing.expectEqualStrings("b", diag.key);
    try testing.expectEqualStrings("reference cycle: a -> b -> a", diag.message);
    try testing.expectEqualStrings("${b}", (try config.get("a")).?.string);
    try testing.expectEqualStrings("${missing}", (try config.get("c")).?.string);
}

test "references stop adding text at max_expanded_len" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    try source.writer.writeAll("k0 = \"");
    try source.writer.splatByteAll('x', 64);
    try source.writer.writeAll("\"\n");
    for (1..24) |i| try source.writer.print("k{d} = \"${{k{d}}}${{k{d}}}\"\n", .{ i, i - 1, i - 1 });
    try config.loadText("a.toml", source.written(), .toml, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.BadReference, config.checkReferences(&diag));
    try testing.expectEqualStrings("expanded value is too long", diag.message);
    try testing.expectEqualStrings("${k22}${k22}", (try config.get("k23")).?.string);
}

test "what is secret in a profile is secret where the profile puts it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("API_TOKEN", "t0k3n");
    const source =
        \\[profiles.prod]
        \\token = "${secret:env:API_TOKEN}"
        \\[profiles.prod.db]
        \\password = "hunter2"
        \\[profiles.test.db]
        \\password = "hunter3"
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = source });
    for ([_][]const u8{ "prod", "test" }) |profile| {
        var config: Config = .init(testing.allocator);
        defer config.deinit();
        config.useEnv(&environ);
        try config.loadFile(io, tmp.dir, "app.toml", null, null);
        // Marked one key at a time, and a whole profile.
        try config.markSecret("profiles.prod.db.password");
        try config.markSecret("profiles.test");
        try config.useProfile(profile);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try config.write(&out.writer, .json, .{});
        for ([_][]const u8{ "t0k3n", "hunter2", "hunter3" }) |secret| {
            try testing.expect(std.mem.indexOf(u8, out.written(), secret) == null);
        }
        // `cfg explain` asks this way.
        try testing.expect(config.isSecret("db.password") or config.isSecret("db"));
    }
}

test "secret references resolve at load and are redacted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "db-password", .data = "hunter2\n" });
    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = base_buffer[0..try tmp.dir.realPath(io, &base_buffer)];
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("API_TOKEN", "t0k3n");

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useEnv(&environ);
    try config.addSecretProvider("vault", .{ .fetch = fakeVault });
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    try source.writer.print(
        \\token = "${{secret:env:API_TOKEN}}"
        \\[db]
        \\password = '${{secret:file:{s}/db-password}}'
        \\url = "postgres://app:${{secret:vault:db}}@host"
        \\
    , .{base});
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = source.written() });
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try testing.expectEqualStrings("t0k3n", (try config.get("token")).?.string);
    try testing.expectEqualStrings("hunter2", (try config.get("db.password")).?.string);
    const url = (try config.get("db.url")).?.string;
    try testing.expectEqualStrings("postgres://app:s3cret@host", url);
    try testing.expect(config.isSecret("db.url"));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.toml", .data = "x = \"${secret:env:NOPE}\"\n" });
    var diag: Diagnostic = .{};
    const failed = config.loadFile(io, tmp.dir, "bad.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, failed);
    try testing.expectEqualStrings("x", diag.key);
    try testing.expectEqualStrings("no secret ${secret:env:NOPE}", diag.message);

    // Not set anywhere: a keychain without it, or none at all, which the message says.
    const reference = "${secret:keychain:termancy-test/never-set}";
    try tmp.dir.writeFile(io, .{ .sub_path = "kc.toml", .data = "x = \"" ++ reference ++ "\"\n" });
    const missing = config.loadFile(io, tmp.dir, "kc.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, missing);
    try testing.expect(std.mem.startsWith(u8, diag.message, "no secret " ++ reference));
}

fn fakeVault(_: ?*anyopaque, _: Io, _: Allocator, name: []const u8) anyerror!?[]const u8 {
    return if (std.mem.eql(u8, name, "db")) "s3cret" else null;
}

test "includes load first, relative to the including file, and cycles are errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "conf/shared");
    try tmp.dir.writeFile(io, .{
        .sub_path = "conf/app.toml",
        .data = "include = [\"shared/base.yaml\", \"local.json\"]\nport = 3\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "conf/shared/base.yaml",
        .data = "port: 1\nname: base\nhost: h\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/local.json", .data = "{\"name\": \"local\"}" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "conf/app.toml", null, null);
    try testing.expectEqual(3, (try config.get("port")).?.int);
    try testing.expectEqualStrings("local", (try config.get("name")).?.string);
    try testing.expectEqualStrings("conf/shared/base.yaml", (try config.explain("host")).?.source);
    try testing.expectEqual(null, try config.get("include"));

    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "include = \"b.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.toml", .data = "include = \"a.toml\"\n" });
    var diag: Diagnostic = .{};
    const cycle = config.loadFile(io, tmp.dir, "a.toml", null, &diag);
    try testing.expectError(error.IncludeCycle, cycle);
    try testing.expectEqualStrings("a.toml -> b.toml -> a.toml", diag.message);

    // The same file spelled another way is still a cycle.
    try tmp.dir.createDirPath(io, "conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/self.toml", .data = "include = \"./self.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/up.toml", .data = "include = \"../conf/up.toml\"\n" });
    const self = config.loadFile(io, tmp.dir, "conf/self.toml", null, &diag);
    try testing.expectError(error.IncludeCycle, self);
    try testing.expect(std.mem.endsWith(u8, diag.message, "self.toml"));
    const up = config.loadFile(io, tmp.dir, "conf/up.toml", null, &diag);
    try testing.expectError(error.IncludeCycle, up);

    // A missing include loads nothing of its tree.
    const c = "include = [\"d.toml\", \"gone.toml\"]\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "c.toml", .data = c });
    try tmp.dir.writeFile(io, .{ .sub_path = "d.toml", .data = "from_d = 1\n" });
    try testing.expectError(error.FileNotFound, config.loadFile(io, tmp.dir, "c.toml", null, null));
    try testing.expectEqual(null, try config.get("from_d"));
}

test "decode with .unknown = .warn points at an unknown key and suggests a field" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\nprot = 8080\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var warnings: std.ArrayList(Diagnostic) = .empty;
    const options: decoding.Options = .{ .warnings = &warnings, .unknown = .warn };
    _ = try config.decode(struct { port: u16 }, options, null);
    try testing.expectEqual(1, warnings.items.len);
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{warnings.items[0]});
    try testing.expectEqualStrings(
        "app.toml:2:8: prot: unknown key; did you mean 'port'?",
        w.buffered(),
    );
}

test "a missing key's message names its variable and its flag" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Settings = cfg_settings.settings(struct {
        token: []const u8,
        name: []const u8,
    }, field.none, .{
        .fields = .{ .token = .{ .env = "APP_TOKEN" } },
    });
    const Record = struct { name: []const u8, key: ?[]const u8 = null };
    try config.nameFlags(&[_]Record{.{ .name = "token" }}, .{});
    var errors: std.ArrayList(Diagnostic) = .empty;
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.MissingField,
        config.decode(Settings, .{ .errors = &errors }, &diag),
    );
    try testing.expectEqualStrings(
        "required key is missing; set it in a file, $APP_TOKEN, or --token",
        errors.items[0].message,
    );
    try testing.expectEqualStrings("required key is missing", errors.items[1].message);
}

test "a missing required key is asked for, by its field path" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Settings = cfg_settings.settings(struct {
        token: []const u8,
        port: u16 = 1,
    }, field.none, .{
        .fields = .{ .token = .{ .key = "api_token" } },
    });
    const Asker = struct {
        asked: []const u8 = "",
        fn ask(context: *anyopaque, path_: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked = path_;
            return "s3cret";
        }
    };
    var asker: Asker = .{};
    config.askWith(Ask{ .context = &asker, .ask = Asker.ask });
    const settings = try config.decode(Settings, .{}, null);
    try testing.expectEqualStrings("s3cret", settings.token);
    try testing.expectEqualStrings("token", asker.asked);
    try testing.expectEqual(Layer.flag, (try config.explain("api_token")).?.layer);
}

test "a check across a table's fields points at the table in its file" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Listener = struct { host: []const u8 = "0.0.0.0", port: u16 = 80 };
    const local = struct {
        fn check(l: Listener, w: *Io.Writer) !void {
            if (!std.mem.startsWith(u8, l.host, "127.")) return field.fail(w, "must be local", .{});
        }
    }.check;
    const Settings = cfg_settings.settings(struct { admin: ?Listener = null }, field.Set(.{
        field.Spec(Listener){ .checks = &.{.from(local)} },
    }), .{});
    try config.loadText("app.toml", "name = 1\n\n[admin]\nhost = \"0.0.0.0\"\n", .toml, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.decode(Settings, .{}, &diag));
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{diag});
    try testing.expectEqualStrings(
        "app.toml:3:1: admin: must be local (defaults: port = 80)",
        w.buffered(),
    );
}

test "initFor knows the settings type's defaults before any decode" {
    var config: Config = try .initFor(AppSettings, testing.allocator);
    defer config.deinit();
    try testing.expectEqual(8080, (try config.get("server.port")).?.int);
    try testing.expectEqual(Layer.default, (try config.explain("server.port")).?.layer);
}

test "decode registers the struct's defaults, and keys and filters flags bound before" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Settings = cfg_settings.settings(struct {
        port: u16 = 80,
        tls_cert: []const u8 = "",
        name: []const u8,
    }, field.none, .{ .fields = .{ .tls_cert = .{ .key = "certificate" } } });
    const Record = struct { name: []const u8, value: []const u8, key: ?[]const u8 };
    try config.bindFlags(&[_]Record{
        .{ .name = "tls-cert", .value = "c.pem", .key = "tls_cert" },
        .{ .name = "config", .value = "app.toml", .key = "config" },
    }, .{});
    var diag: Diagnostic = .{};
    try testing.expectError(error.MissingField, config.decode(Settings, .{}, &diag));
    try testing.expectEqualStrings("name", diag.key);
    try config.setFlag("name", "x");
    const s = try config.decode(Settings, .{ .unknown = .reject }, null);
    try testing.expectEqualStrings("c.pem", s.tls_cert);
    try testing.expectEqual(Layer.flag, (try config.explain("certificate")).?.layer);
    try testing.expectEqual(Layer.default, (try config.explain("port")).?.layer);
    try testing.expectEqual(null, try config.get("config"));
    // Other defaults replace the struct's.
    try config.setDefaults(Settings, .{ .port = 8080, .name = "d" });
    try testing.expectEqual(8080, (try config.decode(Settings, .{}, null)).port);
}

test "a later layer naming another variant of a choice replaces it; the same one merges" {
    const Storage = union(enum) {
        disk: struct { path: []const u8 = "" },
        s3: struct { bucket: []const u8, region: []const u8 = "us" },
        memory,
    };
    const Settings = struct { storage: Storage = .memory };
    for ([_]struct { []const u8, []const u8 }{
        .{ "[storage.disk]\npath = \"/d\"\n", "us" },
        .{ "[storage.s3]\nregion = \"eu\"\n", "eu" },
    }) |case| {
        var config: Config = .init(testing.allocator);
        defer config.deinit();
        try config.setDefaults(Settings, .{});
        try config.loadText("app.toml", case[0], .toml, null);
        try config.setFlag("storage.s3.bucket", "b");
        const s = try config.decode(Settings, .{}, null);
        try testing.expectEqualStrings("b", s.storage.s3.bucket);
        try testing.expectEqualStrings(case[1], s.storage.s3.region);
    }
}

test "keys set twice in a file are warned about, at the one that wins" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("a.json", "{\"port\": 1,\n \"port\": 2}", .json, null);
    try config.loadText(".env", "HOST=a\nPORT=3\nHOST=b\n", .dotenv, null);
    var warnings: std.ArrayList(Diagnostic) = .empty;
    const settings = try config.decode(struct { port: u16 = 0, host: []const u8 = "" }, .{
        .warnings = &warnings,
    }, null);
    try testing.expectEqualStrings("b", settings.host);
    try testing.expectEqual(2, warnings.items.len);
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    for (warnings.items) |warning| try w.print("{f}\n", .{warning});
    try testing.expectEqualStrings(
        \\a.json:2:2: port: set again; this replaces the value on line 1
        \\.env:3:1: host: set again; this replaces the value on line 1
        \\
    , w.buffered());
}

test "decode errors and warnings point at the file and line that set the key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "app.toml",
        .data = "include = \"base.yaml\"\n\n[server]\nport = 70000\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "base.yaml", .data = "name: x\nold_level: 3\n" });
    const Settings = settings_.settings(struct {
        name: []const u8,
        level: u8 = 0,
        server: struct { port: u16 = 80, host: []const u8 } = .{ .host = "" },
    }, field.none, .{ .fields = .{ .level = .{ .renamed_from = "old_level" } } });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "app.toml", null, null);

    var diag: Diagnostic = .{};
    var errors: std.ArrayList(Diagnostic) = .empty;
    var warnings: std.ArrayList(Diagnostic) = .empty;
    const options: decoding.Options = .{ .errors = &errors, .warnings = &warnings };
    try testing.expectError(error.InvalidValue, config.decode(Settings, options, &diag));
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{diag});
    try testing.expectStringStartsWith(w.buffered(), "app.toml:4:8: server.port: ");
    try diag.writeSnippet(&w, config.sourceText("app.toml").?);
    try testing.expectStringEndsWith(w.buffered(), "  4 | port = 70000\n    |        ^\n");
    // A missing key points at its table; one from an included file at that file.
    try testing.expectEqual(2, errors.items.len);
    try testing.expectEqualStrings("server.host", errors.items[1].key);
    try testing.expectEqualStrings("app.toml", errors.items[1].file);
    try testing.expectEqual(3, errors.items[1].line);
    try testing.expectEqual(1, warnings.items.len);
    try testing.expectEqualStrings("base.yaml", warnings.items[0].file);
    try testing.expectEqual(2, warnings.items[0].line);

    // Set elsewhere than a file: no position.
    try config.set("server.port", "not a number");
    diag = .{};
    try testing.expectError(error.InvalidValue, config.decode(Settings, .{}, &diag));
    try testing.expectEqualStrings("server.port", diag.key);
    try testing.expectEqualStrings("", diag.file);
}

test "changed sees a file or an included file change, and reload settles it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = \"a.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "a = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadText("given", "given = true\n", .toml, null);
    try testing.expect(!config.changed(io));

    // Sizes differ, so the check does not lean on the file system's clock resolution.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "a = 22\n" });
    try testing.expect(config.changed(io));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try config.reload(io, arena.allocator(), null);
    try testing.expect(!config.changed(io));
    try testing.expectEqual(22, (try config.get("a")).?.int);

    try tmp.dir.deleteFile(io, "a.toml");
    try testing.expect(config.changed(io));
}

test "changed sees a write of the same size within one clock tick" {
    // Found under TARDIS (a deterministic simulator): `writeAtomic` twice, both writes
    // in one tick, the second onto the inode number the first freed, left size, mtime
    // and inode as they were, and a watch loop kept the old value for good.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "level = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try testing.expect(!config.changed(io));
    const before = try tmp.dir.statFile(io, "app.toml", .{});
    // The other write, made to look as the tick would: same size, same inode (written in
    // place), and the modification time set back to what it was.
    {
        var file = try tmp.dir.openFile(io, "app.toml", .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "level = 2\n", 0);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = before.mtime } });
    }
    const after = try tmp.dir.statFile(io, "app.toml", .{});
    try testing.expectEqual(before.size, after.size);
    try testing.expectEqual(before.mtime.nanoseconds, after.mtime.nanoseconds);
    try testing.expectEqual(before.inode, after.inode);
    // Racy, unless loading took longer than the window: then nothing could tell.
    if (!config.files.items[0].stamp.?.racy) return error.SkipZigTest;
    try testing.expect(config.changed(io));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try config.reload(io, arena.allocator(), null);
    try testing.expect(!config.changed(io));
    try testing.expectEqual(2, (try config.get("level")).?.int);
}

test "changed stops reading a file once its window has passed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "level = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    // As if read just after a write long ago: still racy, but past the window now.
    const long_ago: Io.Timestamp = .{ .nanoseconds = Io.Clock.real.now(io).nanoseconds - 10 * std.time.ns_per_s };
    {
        var file = try tmp.dir.openFile(io, "app.toml", .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = long_ago } });
    }
    const stamp = &config.files.items[0].stamp.?;
    stamp.mtime = (try tmp.dir.statFile(io, "app.toml", .{})).mtime.nanoseconds;
    stamp.racy = true;
    // The bytes are the same: not changed, and from now on one stat is enough.
    try testing.expect(!config.changed(io));
    try testing.expect(!stamp.racy);
    // Loaded long after its last write, a file is not racy at all.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try config.reload(io, arena.allocator(), null);
    try testing.expect(!config.files.items[0].stamp.?.racy);
}

test "a stamp is racy only near the moment the file was read" {
    try testing.expect(racy(100, 100));
    try testing.expect(racy(100 + racy_window_ns, 100)); // written later than read: a clock step
    try testing.expect(racy(100, 100 + racy_window_ns));
    try testing.expect(!racy(100, 101 + racy_window_ns));
}

test "reload follows includes as they are now" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = \"a.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "from_a = 1\nshared = \"a\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.toml", .data = "from_b = 2\nshared = \"b\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.toml", .data = "include = \"c.toml\"\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadText("given", "given = true\n", .toml, null);
    try testing.expectEqual(1, (try config.get("from_a")).?.int);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The included file changes: dropped, and another added.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = [\"b.toml\"]\n" });
    var changes = try config.reload(io, arena.allocator(), null);
    try testing.expectEqual(3, changes.len);
    try testing.expectEqual(null, try config.get("from_a"));
    try testing.expectEqual(2, (try config.get("from_b")).?.int);
    try testing.expectEqualStrings("b.toml", (try config.explain("shared")).?.source);
    try testing.expectEqual(true, (try config.get("given")).?.bool);

    // No include at all any more.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "own = 3\n" });
    changes = try config.reload(io, arena.allocator(), null);
    try testing.expectEqual(null, try config.get("from_b"));
    try testing.expectEqual(3, (try config.get("own")).?.int);

    // A reload that fails changes nothing: here, an include cycle.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = \"c.toml\"\n" });
    var diag: Diagnostic = .{};
    try testing.expectError(error.IncludeCycle, config.reload(io, arena.allocator(), &diag));
    try testing.expectEqual(3, (try config.get("own")).?.int);
    try testing.expectEqual(true, (try config.get("given")).?.bool);
}

const CountingSource = struct {
    calls: u32 = 0,

    fn load(context: ?*anyopaque, _: Io, arena: Allocator, diag: ?*Diagnostic) anyerror!Value {
        const self: *CountingSource = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.calls == 3) {
            if (diag) |d| d.message = "store unreachable";
            return error.ConnectionRefused;
        }
        var tree: Value = .empty_table;
        try tree.put(arena, "remote.calls", .{ .int = self.calls });
        return tree;
    }
};

test "a Source loads like a file, and reload calls it again" {
    var counter: CountingSource = .{};
    const source: Source = .{
        .context = &counter,
        .name = "store:app",
        .load = CountingSource.load,
    };
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFrom(testing.io, source, null);
    try testing.expectEqual(1, (try config.get("remote.calls")).?.int);
    try testing.expectEqualStrings("store:app", (try config.explain("remote.calls")).?.source);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const changes = try config.reload(testing.io, arena.allocator(), null);
    try testing.expectEqual(1, changes.len);
    try testing.expectEqual(2, (try config.get("remote.calls")).?.int);

    var diag: Diagnostic = .{};
    const failed = config.reload(testing.io, arena.allocator(), &diag);
    try testing.expectError(error.SourceFailed, failed);
    try testing.expectEqualStrings("store:app", diag.key);
    try testing.expectEqualStrings("ConnectionRefused: store unreachable", diag.message);
    try testing.expectEqual(2, (try config.get("remote.calls")).?.int);
}

test "an encrypted file loads with the passphrase, and its keys are secret" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const envelope = try encrypted.encrypt(
        io,
        arena.allocator(),
        "[db]\npassword = \"hunter2\"\n[profiles.prod.db]\nuser = \"admin\"\n",
        "pass",
        .toml,
        .{ .t = 1, .m = 64, .p = 1 },
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "secrets.toml.enc", .data = envelope });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const name = "secrets.toml.enc";
    const locked = config.loadFile(io, tmp.dir, name, null, null);
    try testing.expectError(error.PassphraseRequired, locked);
    config.usePassphrase("nope");
    try testing.expectError(error.WrongPassphrase, config.loadFile(io, tmp.dir, name, null, null));
    config.usePassphrase("pass");
    try config.loadFile(io, tmp.dir, "secrets.toml.enc", null, null);
    try testing.expectEqualStrings("hunter2", (try config.get("db.password")).?.string);
    try testing.expect(config.isSecret("db.password"));
    // A profile's values are secret where it puts them, too.
    try config.useProfile("prod");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "admin") == null);
}

test "set patches the effective tree exactly as a rebuild would" {
    var incremental: Config = .init(testing.allocator);
    defer incremental.deinit();
    var rebuilt: Config = .init(testing.allocator);
    defer rebuilt.deinit();
    const source =
        \\{"a": {"b": 1, "c": [1, 2]}, "d": "x", "list": [{"k": 1}]}
    ;
    try incremental.loadText("s.json", source, .json, null);
    try rebuilt.loadText("s.json", source, .json, null);
    var prng: std.Random.DefaultPrng = .init(0x1ce);
    const random = prng.random();
    const candidates = [_][]const u8{ "a", "a.b", "a.c", "a.e.f", "d", "d.x", "list.0.k", "new" };
    for (0..400) |_| {
        const key = candidates[random.uintLessThan(usize, candidates.len)];
        const value: i64 = random.int(i8);
        _ = try incremental.resolve();
        incremental.set(key, value) catch |err| {
            // Setting `d.x` once `d` is a number fails the same either way.
            try testing.expectError(err, rebuilt.set(key, value));
            continue;
        };
        try rebuilt.set(key, value);
        rebuilt.invalidate();
        const want = try rebuilt.resolve();
        const got = try incremental.resolve();
        try testing.expect(want.eql(got));
        for (try rebuilt.keys()) |leaf| {
            const expected = (try rebuilt.explain(leaf)).?;
            const actual = (try incremental.explain(leaf)).?;
            try testing.expectEqual(expected.layer, actual.layer);
        }
    }
}

test "with references, set patches exactly as a rebuild would" {
    var incremental: Config = .init(testing.allocator);
    defer incremental.deinit();
    var rebuilt: Config = .init(testing.allocator);
    defer rebuilt.deinit();
    const source =
        \\{"host": "h", "port": 1, "url": "http://${host}:${port}/${path}",
        \\ "path": "p", "server": {"name": "${host}-${port}"}, "label": "${server.name}!",
        \\ "literal": "$${host}", "list": ["${host}"]}
    ;
    for ([_]*Config{ &incremental, &rebuilt }) |config| {
        config.useReferences();
        try config.loadText("s.json", source, .json, null);
    }
    var prng: std.Random.DefaultPrng = .init(0x2ef);
    const random = prng.random();
    const targets = [_][]const u8{ "host", "port", "path", "server.name", "label", "url", "new" };
    const values = [_][]const u8{ "x", "${new}", "${path}/${host}", "$${port}", "${label}", "7" };
    var patched: usize = 0;
    for (0..400) |_| {
        const key = targets[random.uintLessThan(usize, targets.len)];
        const value = values[random.uintLessThan(usize, values.len)];
        _ = try incremental.resolve();
        try incremental.set(key, value);
        if (incremental.effective != null) patched += 1;
        try rebuilt.set(key, value);
        rebuilt.invalidate();
        const want = try rebuilt.resolve();
        const got = try incremental.resolve();
        try testing.expect(want.eql(got));
        const want_problem = rebuilt.checkReferences(null);
        const got_problem = incremental.checkReferences(null);
        try testing.expectEqual(want_problem, got_problem);
    }
    // Most sets avoid a rebuild; a regression to "always rebuild" must fail.
    try testing.expect(patched > 100);
}

test "loadReader streams JSON and YAML and reads other formats whole" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var json_reader: Io.Reader = .fixed("{\"a\": {\"b\": 1}}");
    try config.loadReader("stdin", &json_reader, .json, null);
    var toml_reader: Io.Reader = .fixed("c = 2\n");
    try config.loadReader("pipe", &toml_reader, .toml, null);
    try testing.expectEqual(1, (try config.get("a.b")).?.int);
    try testing.expectEqualStrings("pipe", (try config.explain("c")).?.source);
    var bad: Io.Reader = .fixed("[1]");
    try testing.expectError(error.SyntaxError, config.loadReader("x", &bad, .json, null));
    var yaml_reader: Io.Reader = .fixed("d:\n  e: 3\nf: [1, 2]\n");
    try config.loadReader("yaml", &yaml_reader, .yaml, null);
    try testing.expectEqual(3, (try config.get("d.e")).?.int);
    var list: Io.Reader = .fixed("- 1\n");
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, config.loadReader("y", &list, .yaml, &diag));
}

test "views read a section with relative keys, and decode it" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText(
        "app.toml",
        "[db]\nhost = \"h\"\nport = 70000\n[db.pool]\nsize = 4\n",
        .toml,
        null,
    );
    const db = config.view("db");
    try testing.expectEqualStrings("h", (try db.getString("host")).?);
    const pool = try db.view("pool");
    try testing.expectEqual(4, (try pool.getInt(u8, "size")).?);
    const Db = struct { host: []const u8, port: u16 };
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, db.decode(Db, .{}, &diag));
    try testing.expectEqualStrings("db.port", diag.key);
    try testing.expectEqualStrings("app.toml", diag.file);
    try testing.expectEqual(3, diag.line);
    const Pool = struct { size: u8 = 1, idle: u8 = 2 };
    const decoded = try pool.decode(Pool, .{}, null);
    try testing.expectEqual(4, decoded.size);
    try testing.expectEqual(2, (try config.view("absent").decode(Pool, .{}, null)).idle);
}

test "resolvers expand ${name:argument} without making the key secret" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "app.toml",
        .data = "greeting = \"hi ${upper:there}, ${ref}\"\nother = \"${missing:x}\"\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.toml", .data = "g = \"${upper:abc}${x}\"\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.addResolver("upper", .{ .fetch = struct {
        fn fetch(_: ?*anyopaque, _: Io, arena: Allocator, name: []const u8) anyerror!?[]const u8 {
            const out = try arena.alloc(u8, name.len);
            return std.ascii.upperString(out, name);
        }
    }.fetch });
    try config.loadFile(io, tmp.dir, "ok.toml", null, null);
    try testing.expectEqualStrings("ABC${x}", (try config.getString("g")).?);
    try testing.expect(!config.isSecret("g"));
    try config.addResolver("missing", .{ .fetch = struct {
        fn fetch(_: ?*anyopaque, _: Io, _: Allocator, _: []const u8) anyerror!?[]const u8 {
            return null;
        }
    }.fetch });
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.SecretNotFound,
        config.loadFile(io, tmp.dir, "app.toml", null, &diag),
    );
    try testing.expectEqualStrings("other", diag.key);
    try testing.expectEqualStrings("nothing for ${missing:x}", diag.message);
}

test "findFile looks upward first, when asked, then in dirs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/.toolrc.json", .data = "{}" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const start = try std.fs.path.join(testing.allocator, &.{ root, "a", "b" });
    defer testing.allocator.free(start);
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const found = try config.findFile(io, .{ .name = ".toolrc", .upward = true, .start = start });
    // In the separator `start` was written with.
    const sep = std.fs.path.sep_str;
    try testing.expect(std.mem.endsWith(u8, found.?, sep ++ "a" ++ sep ++ ".toolrc.json"));
    // Not upward: only `dirs`.
    try testing.expectEqual(
        null,
        try config.findFile(io, .{ .name = ".toolrc", .dirs = &.{start} }),
    );
    // Stops at $HOME.
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", start);
    config.useEnv(&environ);
    try testing.expectEqual(
        null,
        try config.findFile(io, .{ .name = ".toolrc", .upward = true, .start = start }),
    );
}

test "variants load over the base file, in order, and missing ones are skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app.toml", .data = "port = 1\nname = \"a\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app.production.toml", .data = "port = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app.local.toml", .data = "name = \"me\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "A=1\nB=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env.local", .data = "B=2\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const variants: []const []const u8 = &.{ "production", "staging", "local" };
    const found = try config.loadVariants(io, tmp.dir, "conf/app.toml", variants, null, null);
    try testing.expectEqual(2, found);
    try testing.expectEqual(2, (try config.get("port")).?.int);
    try testing.expectEqualStrings("me", (try config.get("name")).?.string);
    const origin = (try config.explain("port")).?;
    try testing.expect(std.mem.endsWith(u8, origin.source, "app.production.toml"));

    const local: []const []const u8 = &.{"local"};
    try testing.expectEqual(1, try config.loadVariants(io, tmp.dir, ".env", local, null, null));
    // dotenv keys are lowercased.
    try testing.expectEqualStrings("2", (try config.get("b")).?.string);
    try testing.expectError(
        error.FileNotFound,
        config.loadVariants(io, tmp.dir, "nope.toml", local, null, null),
    );
}

test variantPath {
    const a = testing.allocator;
    const cases = [_][3][]const u8{
        .{ "app.toml", "local", "app.local.toml" },
        .{ "conf/app.yaml", "prod", "conf/app.prod.yaml" },
        .{ ".env", "local", ".env.local" },
        .{ "x/.env.production", "local", "x/.env.production.local" },
    };
    for (cases) |case| {
        const got = try variantPath(a, case[0], case[1]);
        defer a.free(got);
        try testing.expectEqualStrings(case[2], got);
    }
}

const EditServer = struct { host: []const u8 = "localhost", port: u16 = 8080 };
const EditSettings = settings_.settings(struct {
    server: EditServer = .{},
    mode: enum { fast, slow } = .fast,
}, field.Set(.{field.Spec(EditServer){ .fields = .{
    .port = .{ .checks = &.{.min(1024)} },
} }}), .{});

test "setInFile writes through a symbolic link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dotfiles");
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfiles/app.toml", .data = "port = 1\n" });
    try tmp.dir.symLink(io, "dotfiles/app.toml", "app.toml", .{});
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.setInFile(io, struct { port: u16 = 0 }, "port", 2, .{}, null);
    const text = try tmp.dir.readFileAlloc(io, "dotfiles/app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("port = 2\n", text);
}

/// Loads `name` holding `text` from a temporary directory, sets `server.port` to 9090 in
/// it, and checks the file then holds `expected` and the configuration reads it.
fn expectSetInFile(name: []const u8, text: []const u8, expected: []const u8) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, name, null, null);
    var diag: Diagnostic = .{};
    try config.setInFile(io, EditSettings, "server.port", 9090, .{}, &diag);
    const written = try tmp.dir.readFileAlloc(io, name, testing.allocator, .unlimited);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(expected, written);
    try testing.expectEqual(9090, (try config.getInt(u16, "server.port")).?);
    try testing.expect(!config.changed(io));
}

test "setInFile from several programs at once loses none of their changes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no `replace.hold`
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = "a = 0\nb = 0\nc = 0\nd = 0\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = before });
    const Program = struct {
        fn run(dir: Io.Dir, key: []const u8) !void {
            const Letters = struct { a: u8, b: u8, c: u8, d: u8 };
            for (1..6) |i| {
                var config: Config = .init(testing.allocator);
                defer config.deinit();
                try config.loadFile(testing.io, dir, "app.toml", null, null);
                try config.setInFile(testing.io, Letters, key, i, .{}, null);
            }
        }
    };
    var tasks: [4]Io.Future(@typeInfo(@TypeOf(Program.run)).@"fn".return_type.?) = undefined;
    for (&tasks, [_][]const u8{ "a", "b", "c", "d" }) |*task, key| {
        task.* = try io.concurrent(Program.run, .{ tmp.dir, key });
    }
    var failed: ?anyerror = null;
    for (&tasks) |*task| task.await(io) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
    const text = try tmp.dir.readFileAlloc(io, "app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("a = 5\nb = 5\nc = 5\nd = 5\n", text);
}

test "setInFile edits each format in place" {
    try expectSetInFile(
        "app.toml",
        "# the server\n[server]\nport = 8080 # its port\n",
        "# the server\n[server]\nport = 9090 # its port\n",
    );
    try expectSetInFile(
        "app.json",
        "{\n  \"server\": { \"port\": 8080 }\n}\n",
        "{\n  \"server\": { \"port\": 9090 }\n}\n",
    );
    try expectSetInFile(
        "app.yaml",
        "server:\n  # its port\n  port: 8080\n",
        "server:\n  # its port\n  port: 9090\n",
    );
    try expectSetInFile(
        "app.ini",
        "; the server\n[server]\nport = 8080\n",
        "; the server\n[server]\nport = 9090\n",
    );
    try expectSetInFile(
        ".env",
        "# the server\nSERVER__PORT=8080\n",
        "# the server\nSERVER__PORT=9090\n",
    );
    // A key the file does not have yet.
    try expectSetInFile("app.toml", "# empty\n", "# empty\n\n[server]\nport = 9090\n");
}

test "setInFile refuses what the settings refuse, and leaves the file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "[server]\nport = 8080\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = text });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", 80, .{}, &diag),
    );
    try testing.expectEqualStrings("server.port", diag.key);
    try testing.expectEqualStrings("app.toml", diag.file);
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", "many", .{}, &diag),
    );
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "mode", "medium", .{}, &diag),
    );
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.prot", 9090, .{}, &diag),
    );
    const written = try tmp.dir.readFileAlloc(io, "app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(text, written);
    try testing.expectEqual(8080, (try config.getInt(u16, "server.port")).?);
    try config.setInFile(io, EditSettings, "mode", "slow", .{}, &diag);
    try testing.expectEqualStrings("slow", (try config.getString("mode")).?);
}

test "setInFile writes the file that sets the key, or the one given" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "base.toml", .data = "mode = \"fast\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "local.toml", .data = "[server]\nhost = \"a\"\n" });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "base.toml", null, null);
    try config.loadFile(io, tmp.dir, "local.toml", null, null);
    try config.setInFile(io, EditSettings, "mode", "slow", .{}, null);
    // Set by neither: the file loaded last.
    try config.setInFile(io, EditSettings, "server.port", 2000, .{}, null);
    const base = try tmp.dir.readFileAlloc(io, "base.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(base);
    try testing.expectEqualStrings("mode = \"slow\"\n", base);
    const local = try tmp.dir.readFileAlloc(io, "local.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(local);
    try testing.expectEqualStrings("[server]\nhost = \"a\"\nport = 2000\n", local);
    try testing.expectEqualStrings("local.toml", (try config.explain("server.port")).?.source);

    // A file not loaded is made, and loaded over the others.
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const user = try std.fs.path.join(testing.allocator, &.{ root, "user", "app.toml" });
    defer testing.allocator.free(user);
    try config.setInFile(io, EditSettings, "server.host", "b", .{ .file = user }, null);
    try testing.expectEqualStrings("b", (try config.getString("server.host")).?);
    const made = try tmp.dir.readFileAlloc(io, "user/app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(made);
    try testing.expectEqualStrings("[server]\nhost = \"b\"\n", made);
}

test "unsetInFile removes the key, and the default applies again" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "app.yaml",
        .data = "# kept\nmode: slow\nserver:\n  host: a\n  port: 9000\n",
    });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.yaml", null, null);
    try testing.expect(try config.unsetInFile(io, EditSettings, "server.port", .{}, null));
    try testing.expect(!try config.unsetInFile(io, EditSettings, "server.port", .{}, null));
    try testing.expectEqual(8080, (try config.getInt(u16, "server.port")).?);
    const written = try tmp.dir.readFileAlloc(io, "app.yaml", testing.allocator, .unlimited);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("# kept\nmode: slow\nserver:\n  host: a\n", written);
}

test "reload over and over holds steady memory, whatever fails" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var config: Config = .init(counting.allocator());
    defer config.deinit();
    try config.useIncludes("include");
    // A source that is down every third time.
    const Flaky = struct {
        loads: usize = 0,

        fn load(context: ?*anyopaque, _: Io, arena: Allocator, diag: ?*Diagnostic) anyerror!Value {
            const s: *@This() = @ptrCast(@alignCast(context.?));
            s.loads += 1;
            if (s.loads % 3 == 0) {
                diag.?.message = try std.fmt.allocPrint(arena, "no answer to {d}", .{s.loads});
                return error.Down;
            }
            var tree: Value = .empty_table;
            try tree.put(arena, "loads", .{ .int = @intCast(s.loads % 10) });
            return tree;
        }
    };
    var flaky: Flaky = .{};
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 0\n" });
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadFrom(io, .{ .context = &flaky, .name = "flaky", .load = Flaky.load }, null);
    const texts = [_][]const u8{
        "port = 1\nname = \"a longer value, to be freed\"\n",
        "port = = 1\n",
        "include = \"more.toml\"\nport = 2\n",
        "include = \"app.toml\"\n",
        "include = \"missing.toml\"\n",
        "token = \"${secret:env:NOT_SET}\"\n",
        "include = 3\n",
    };
    var peak: usize = 0;
    var failures: usize = 0;
    for (0..700) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = texts[i % texts.len] });
        try tmp.dir.writeFile(io, .{
            .sub_path = "more.toml",
            .data = if (i % 2 == 0) "more = 1\n" else "more = [1, 2]\n",
        });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var diag: Diagnostic = .{};
        if (config.reload(io, arena.allocator(), &diag)) |_| {} else |err| {
            failures += 1;
            try testing.expect(diag.message.len > 0 or err == error.FileNotFound);
        }
        const live = counting.allocated_bytes - counting.freed_bytes;
        // Every pairing of a text with a source that is up or down, twice over.
        // Arenas keep blocks of varying sizes, so the bound has a little room.
        if (i < 2 * 3 * texts.len) {
            peak = @max(peak, live);
        } else try testing.expect(live <= peak + 4096);
    }
    try testing.expect(failures > 400);
    // What was loaded still is: the last good reload's.
    try testing.expect((try config.get("port")) != null);
}

test "setInFile names a format it cannot edit in place, and rewrites when allowed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.kdl", .data = "// a comment\nmode (u8)1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app.hcl", .data = "mode = \"fast${x}\"\n" });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.hcl", null, null);
    try config.loadFile(io, tmp.dir, "app.kdl", null, null);
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.NotEditable,
        config.setInFile(io, EditSettings, "mode", "slow", .{}, &diag),
    );
    try testing.expectEqualStrings(
        "app.kdl: kdl cannot make this change in place; " ++
            "rewrite would write the whole file, losing its comments",
        try std.fmt.allocPrint(config.arena.allocator(), "{f}", .{diag}),
    );
    try config.setInFile(io, EditSettings, "mode", "slow", .{ .rewrite = true }, null);
    try testing.expectEqualStrings("slow", (try config.getString("mode")).?);
    try testing.expectError(
        error.NotEditable,
        config.setInFile(io, EditSettings, "mode", "slow", .{ .file = "app.hcl" }, &diag),
    );
    try testing.expectEqualStrings(
        "hcl cannot make this change: only literal attributes are set or removed, in place",
        diag.message,
    );

    try config.loadText("given", "mode = \"fast\"\n", .toml, null);
    try testing.expectError(
        error.NotEditable,
        config.setInFile(io, EditSettings, "mode", "slow", .{}, &diag),
    );
}

test "setInFile checks the value written, though a higher layer sets the key" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "user.toml", .data = "[server]\nport = 8080\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "local.toml", .data = "[server]\nport = 9000\n" });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "user.toml", null, null);
    try config.loadFile(io, tmp.dir, "local.toml", null, null);
    const options: FileEditOptions = .{ .file = "user.toml" };
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", 80, options, null),
    );
    try config.set("server.port", 9001);
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", 81, .{}, null),
    );
    const user = try tmp.dir.readFileAlloc(io, "user.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(user);
    try testing.expectEqualStrings("[server]\nport = 8080\n", user);
    const local = try tmp.dir.readFileAlloc(io, "local.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(local);
    try testing.expectEqualStrings("[server]\nport = 9000\n", local);
}
