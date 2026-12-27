//! A shop's settings tool, built on `cfg` the way an application's own `config` command
//! would be:
//!
//! - `show`: layers in order (struct defaults, `app.toml`, the `--env` variant and
//!   `app.local.toml`, a `--profile`, an encrypted `secrets.toml.enc`, `SHOP_*` variables),
//!   each value printed with where it came from and secrets redacted;
//! - `check`: every problem at once, each with its file, line, and a caret under it, from
//!   the typed decode and from the JSON Schema the struct generates;
//! - `set`: changes one key in place, keeping comments and layout, refusing a value the
//!   struct would reject; `--dry-run` prints what would change;
//! - `edit`: every setting in a form (the `settings` component), filled in from the file,
//!   with each change checked and saved into it, keeping its comments;
//! - `migrate`: brings a file from an earlier version up to date in place, keeping its
//!   comments and a copy; `show` reads such a file as it is, and `edit` offers to migrate it;
//! - `diff`, `schema`, and `seal` (encrypts a file).
//!
//!     zig build examples
//!     cd examples/settings
//!     SETTINGS_PASSPHRASE=example ../../zig-out/bin/settings show --env production
//!     ../../zig-out/bin/settings check -f broken.toml
//!     ../../zig-out/bin/settings set server.port 9090 --dry-run
//!     ../../zig-out/bin/settings migrate -f old.toml --dry-run

const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const sys = @import("sys");
const tui = @import("tui");
const SettingsForm = @import("components").Settings;

const LogLevel = enum { debug, info, warn, @"error" };

const Server = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    timeout: cfg.Duration = .{ .ns = 30 * std.time.ns_per_s },
};

const Database = struct {
    url: []const u8 = "postgres://localhost/shop",
    password: ?[]const u8 = null,
    pool: u8 = 5,
};

const Log = struct {
    level: LogLevel = .info,
    format: []const u8 = "text",
};

const Settings = struct {
    schema_version: u32 = 3,
    server: Server = .{},
    database: Database = .{},
    log: Log = .{},
};

/// What each setting means and must be, by type.
const Specs = field.Set(.{
    field.Spec(Server){ .fields = .{
        .port = .{ .help = "Where the shop listens", .checks = &.{.min(1)} },
    } },
    field.Spec(Database){ .fields = .{
        .password = .{ .secret = true },
        .pool = .{ .checks = &.{ .min(1), .max(100) } },
    } },
    field.Spec(Log){ .fields = .{
        .format = .{ .checks = &.{.oneOf(&.{ "text", "json" })} },
    } },
});

/// The settings as files spell them: `server.timeout` was `server.request_timeout`.
const shop = cfg.settings(Settings, Specs, .{ .fields = .{
    .server = .{ .fields = .{ .timeout = .{ .renamed_from = "request_timeout" } } },
} });

const Global = struct {
    file: []const u8 = "app.toml",
};
const global_flags = cli.flags(Global, field.Set(.{field.Spec(Global){ .fields = .{
    .file = .{ .help = "The settings file" },
} }}), .{ .fields = .{
    .file = .{ .short = 'f' },
} });

fn readFile(ctx: *cli.Context, file: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.arena, .limited(1 << 20)) catch |err|
        return ctx.fail("{s}: {t}", .{ file, err });
}

fn formatOf(ctx: *cli.Context, file: []const u8) !cfg.Format {
    return cfg.Format.fromPath(file) orelse ctx.usageError("{s}: not a known format", .{file});
}

/// Prints `problem`, located in `source`, with the line and a caret.
fn printProblem(
    ctx: *cli.Context,
    file: []const u8,
    source: []const u8,
    format: cfg.Format,
    problem: *cfg.Diagnostic,
) !void {
    if (problem.line == 0) {
        if (try cfg.locate.locate(ctx.arena, format, source, problem.key)) |at| {
            problem.line = at.line;
            problem.column = at.column;
        }
    }
    problem.file = std.fs.path.basename(file);
    try ctx.err.print("{f}\n", .{problem.*});
    try problem.writeSnippet(ctx.err, source);
}

// -- show --------------------------------------------------------------------------------

const ShowFlags = struct {
    env: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    passphrase: ?[]const u8 = null,
    reveal: bool = false,
};
const show_flags = cli.flags(ShowFlags, field.Set(.{field.Spec(ShowFlags){ .fields = .{
    .env = .{ .help = "Also load <file>.<env>.toml over the file" },
    .profile = .{ .help = "Merge the file's profiles.<name> table" },
    .passphrase = .{ .secret = true, .help = "Opens secrets.toml.enc next to the file" },
    .reveal = .{ .help = "Print secrets instead of redacting them" },
} }}), .{ .fields = .{
    .env = .{ .short = 'e' },
    .profile = .{ .short = 'p' },
    .passphrase = .{ .env = "SETTINGS_PASSPHRASE", .from_file = true },
} });

fn show(ctx: *cli.Context, flags: ShowFlags) !void {
    const global = try ctx.flags(Global);
    var config: cfg.Config = try .initFor(shop, ctx.gpa);
    defer config.deinit();
    config.useMigrations(&migrations, .{}); // a file from an earlier version works too
    var diag: cfg.Diagnostic = .{};
    const variants: []const []const u8 = &.{ flags.env orelse "", "local" };
    _ = config.loadVariants(ctx.io, .cwd(), global.file, variants, null, &diag) catch |err|
        switch (err) {
            error.SyntaxError,
            error.InvalidVersion,
            error.TooNew,
            error.MigrationFailed,
            => return ctx.fail("{f}", .{diag}),
            else => return ctx.fail("{s}: {t}", .{ global.file, err }),
        };
    // Secrets kept in the repository, encrypted; without the passphrase they stay unset.
    if (flags.passphrase) |passphrase| {
        config.usePassphrase(passphrase);
        const dir = std.fs.path.dirname(global.file) orelse ".";
        const sealed = try std.fs.path.join(ctx.arena, &.{ dir, "secrets.toml.enc" });
        config.loadFile(ctx.io, .cwd(), sealed, null, &diag) catch |err| switch (err) {
            error.FileNotFound => {},
            error.WrongPassphrase => return ctx.fail("{s}: wrong passphrase", .{sealed}),
            else => return ctx.fail("{s}: {t}", .{ sealed, err }),
        };
    }
    try config.useProfile(flags.profile);
    config.useEnv(ctx.environ);
    try config.useEnvPrefix("SHOP"); // SHOP_SERVER_PORT=9000

    // Decoding checks every value; the settings themselves are what an app would use.
    var problems: std.ArrayList(cfg.Diagnostic) = .empty;
    _ = config.decode(shop, .{ .errors = &problems }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            for (problems.items) |*problem| {
                const source = config.sourceText(problem.file) orelse "";
                try ctx.err.print("{f}\n", .{problem.*});
                try problem.writeSnippet(ctx.err, source);
            }
            return ctx.exit(1);
        },
    };
    for (try config.keys()) |key| {
        if (std.mem.startsWith(u8, key, "profiles.")) continue;
        const value = (try config.get(key)).?;
        const origin = (try config.explain(key)).?;
        if (config.isSecret(key) and !flags.reveal) {
            try ctx.out.print("{s} = {s}", .{ key, cfg.Config.redacted });
        } else {
            try ctx.out.print("{s} = {f}", .{ key, value });
        }
        try ctx.out.print("  # {t}", .{origin.layer});
        if (origin.source.len > 0) {
            try ctx.out.print(" ({s})", .{std.fs.path.basename(origin.source)});
        }
        try ctx.out.writeByte('\n');
    }
}

// -- check -------------------------------------------------------------------------------

fn check(ctx: *cli.Context) !void {
    const global = try ctx.flags(Global);
    const format = try formatOf(ctx, global.file);
    const source = try readFile(ctx, global.file);
    var diag: cfg.Diagnostic = .{};
    const tree = format.parse(ctx.arena, source, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => {
            try printProblem(ctx, global.file, source, format, &diag);
            return ctx.exit(1);
        },
    };
    // The struct's own checks (types, bounds, choices), all at once...
    var problems: std.ArrayList(cfg.Diagnostic) = .empty;
    var warnings: std.ArrayList(cfg.Diagnostic) = .empty;
    const options: cfg.DecodeOptions = .{ .errors = &problems, .warnings = &warnings };
    _ = cfg.decode(shop, ctx.arena, tree, options, null) catch {};
    // ...and the JSON Schema it generates, which editors and other tools can check too.
    const generated = try cfg.schema.build(shop, ctx.arena);
    var schema_problems: std.ArrayList(cfg.Diagnostic) = .empty;
    _ = try cfg.schema.validate(ctx.arena, generated, tree, .{}, &schema_problems);
    for (schema_problems.items) |problem| {
        // A problem both checks found is reported once.
        for (problems.items) |seen| {
            if (std.mem.eql(u8, seen.key, problem.key)) break;
        } else try problems.append(ctx.arena, problem);
    }
    for (warnings.items) |*warning| {
        if (ctx.quiet) break;
        try ctx.err.writeAll("warning: ");
        try printProblem(ctx, global.file, source, format, warning);
    }
    for (problems.items) |*problem| try printProblem(ctx, global.file, source, format, problem);
    if (problems.items.len > 0) {
        try ctx.err.print("{d} problems\n", .{problems.items.len});
        return ctx.exit(1);
    }
    try ctx.out.print("{s}: ok\n", .{std.fs.path.basename(global.file)});
}

// -- set ---------------------------------------------------------------------------------

const SetArgs = struct { key: []const u8, value: []const u8 };

fn set(ctx: *cli.Context, args: SetArgs) !void {
    const global = try ctx.flags(Global);
    const format = try formatOf(ctx, global.file);
    const source = try readFile(ctx, global.file);
    const value = cfg.infer(args.value);
    const change: cfg.edit.Edit = .{ .set = .{ .key = args.key, .value = value } };
    const edited = try cfg.edit.apply(ctx.arena, format, source, change) orelse
        return ctx.fail("{s}: cannot set {s} in place", .{ global.file, args.key });
    // Refuse what the application would refuse to start with.
    var diag: cfg.Diagnostic = .{};
    const tree = try format.parse(ctx.arena, edited, null);
    _ = cfg.decode(shop, ctx.arena, tree, .{}, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("{f}", .{diag}),
    };
    if (ctx.dry_run) {
        const before = try format.parse(ctx.arena, source, null);
        return printChanges(ctx, before, tree);
    }
    try sys.files.replace(ctx.io, .cwd(), global.file, edited, .default_file);
}

// -- diff --------------------------------------------------------------------------------

const DiffArgs = struct { old: []const u8, new: []const u8 };

fn diffFiles(ctx: *cli.Context, args: DiffArgs) !void {
    var trees: [2]cfg.Value = undefined;
    for ([_][]const u8{ args.old, args.new }, &trees) |file, *tree| {
        var diag: cfg.Diagnostic = .{};
        tree.* = (try formatOf(ctx, file)).parse(ctx.arena, try readFile(ctx, file), &diag) catch
            return ctx.fail("{s}:{f}", .{ file, diag });
    }
    try printChanges(ctx, trees[0], trees[1]);
}

/// `+ key = new`, `- key = old`, `~ key = old -> new`, sorted by key.
fn printChanges(ctx: *cli.Context, old: cfg.Value, new: cfg.Value) !void {
    for (try cfg.diff(ctx.arena, old, new)) |change| switch (change.kind()) {
        .added => try ctx.out.print("+ {s} = {f}\n", .{ change.key, change.new.? }),
        .removed => try ctx.out.print("- {s} = {f}\n", .{ change.key, change.old.? }),
        .changed => try ctx.out.print("~ {s} = {f} -> {f}\n", .{
            change.key, change.old.?, change.new.?,
        }),
    };
}

// -- migrate -----------------------------------------------------------------------------

/// Version 2 gave the server its own table; version 3 replaced `debug = true` with a log
/// level. `server.request_timeout` needs no step: `shop` says what it is called now.
const migrations = [_]cfg.migrate.Migration{
    .{ .to = 2, .steps = &.{
        .{ .rename = .{ .from = "host", .to = "server.host" } },
        .{ .rename = .{ .from = "port", .to = "server.port" } },
    } },
    .{ .to = 3, .steps = &.{.{ .custom = debugToLevel }} },
};

fn debugToLevel(arena: std.mem.Allocator, tree: *cfg.Value) !void {
    const debug = tree.lookup("debug") orelse return;
    if (debug == .bool and debug.bool) try tree.put(arena, "log.level", .{ .string = "debug" });
    _ = tree.table.orderedRemove("debug");
}

/// The settings in the file, one from an earlier version read as if it were current.
fn load(ctx: *cli.Context) !cfg.Config {
    const global = try ctx.flags(Global);
    var config: cfg.Config = try .initFor(shop, ctx.gpa);
    errdefer config.deinit();
    config.useMigrations(&migrations, .{});
    var diag: cfg.Diagnostic = .{};
    config.loadFile(ctx.io, .cwd(), global.file, null, &diag) catch |err|
        return if (diag.message.len > 0)
            ctx.fail("{f}", .{diag})
        else
            ctx.fail("{s}: {t}", .{ global.file, err });
    return config;
}

/// Prints what bringing the files up to date changes. Returns them.
fn printPlan(ctx: *cli.Context, config: *cfg.Config) ![]const cfg.migrate.File {
    const files = try cfg.migrate.plan(shop, config, ctx.io, ctx.arena, .{}, null);
    for (files) |file| try file.print(config, ctx.arena, ctx.out);
    return files;
}

fn writePlan(ctx: *cli.Context, files: []const cfg.migrate.File) !void {
    for (files) |file| {
        if (file.text == null) continue; // `print` said why.
        const backup = try file.write(ctx.io, ctx.arena);
        try ctx.out.print("{s} updated; the old one is {s}\n", .{ file.name, backup });
    }
}

/// As a command.
fn migrate(ctx: *cli.Context) !void {
    var config = try load(ctx);
    defer config.deinit();
    const files = try printPlan(ctx, &config);
    if (files.len == 0) try ctx.out.writeAll("nothing to migrate\n");
    if (!ctx.dry_run) try writePlan(ctx, files);
}

/// As a question, before something that needs the file to be current.
fn offerMigration(ctx: *cli.Context, config: *cfg.Config) !void {
    const files = try printPlan(ctx, config);
    if (files.len == 0) return;
    try ctx.out.flush();
    try ctx.confirm("Bring the file up to date?", .{});
    try writePlan(ctx, files);
}

// -- edit --------------------------------------------------------------------------------

/// Every setting the form shows, from the settings type's JSON Schema: each property that
/// is not an object, its kind from its type (`enum` a choice), grouped by its table.
fn formSettings(
    arena: std.mem.Allocator,
    node: cfg.Value,
    key: []const u8,
    out: *std.ArrayList(SettingsForm.Setting),
) !void {
    if (node != .table) return;
    const t = node.table;
    if (t.get("properties")) |properties| {
        var it = properties.table.iterator();
        while (it.next()) |entry| {
            const sub = try cfg.path.join(arena, key, entry.key_ptr.*);
            try formSettings(arena, entry.value_ptr.*, sub, out);
        }
        return;
    }
    const type_name = if (t.get("type")) |v| if (v == .string) v.string else "" else "";
    const kind: SettingsForm.Setting.Kind = if (t.get("enum")) |choices| kind: {
        var options: std.ArrayList([]const u8) = .empty;
        for (choices.array.items) |choice| try options.append(arena, choice.string);
        break :kind .{ .choice = options.items };
    } else if (std.mem.eql(u8, type_name, "boolean"))
        .toggle
    else if (std.mem.eql(u8, type_name, "integer") or std.mem.eql(u8, type_name, "number"))
        .number
    else if (std.mem.eql(u8, type_name, "string"))
        .text
    else
        return; // shortcut: lists and tables are left to the file; add kinds for them here.
    const dot = std.mem.lastIndexOfScalar(u8, key, '.');
    try out.append(arena, .{
        .key = key,
        .group = if (dot) |d| key[0..d] else "",
        .kind = kind,
        .help = if (t.get("description")) |d| d.string else "",
        .default = if (t.get("default")) |d| try std.fmt.allocPrint(arena, "{f}", .{d}) else "",
        .secret = if (t.get("writeOnly")) |w| w.bool else false,
    });
}

/// Saves the form's changes into one file with `Config.setInFile`, which checks each.
const Store = struct {
    config: *cfg.Config,
    io: std.Io,
    /// What `file` is relative to.
    dir: std.Io.Dir,
    file: []const u8,
    diag: cfg.Diagnostic = .{},

    fn save(context: ?*anyopaque, changes: []const SettingsForm.Change) ?SettingsForm.Failure {
        const store: *Store = @ptrCast(@alignCast(context.?));
        const gpa = store.config.gpa;
        const before: ?[]u8 = store.dir.readFileAlloc(store.io, store.file, gpa, .unlimited) catch
            null; // no file yet: a refused change leaves an empty one
        defer if (before) |text| gpa.free(text);
        for (changes, 0..) |change, i| store.apply(change) catch |err| {
            const message = switch (err) {
                error.InvalidValue, error.NotEditable => store.diag.message,
                else => @errorName(err),
            };
            // All or none: those before the refused one are taken back.
            if (i > 0) store.restore(before orelse "") catch return .{
                .key = change.key,
                .message = "refused, and the changes before it could not be taken back",
            };
            return .{ .key = change.key, .message = message };
        };
        return null;
    }

    fn restore(store: *Store, text: []const u8) !void {
        try sys.files.replace(store.io, store.dir, store.file, text, .default_file);
        const gpa = store.config.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        _ = try store.config.reload(store.io, arena.allocator(), null);
    }

    fn apply(store: *Store, change: SettingsForm.Change) !void {
        const options: cfg.Config.FileEditOptions = .{ .file = store.file };
        const text = change.text orelse {
            _ = try store.config.unsetInFile(store.io, shop, change.key, options, &store.diag);
            return;
        };
        const value: cfg.Value = switch (change.kind) {
            .text, .choice => .{ .string = text },
            .number => cfg.infer(text),
            .toggle => .{ .bool = std.mem.eql(u8, text, "true") },
        };
        try store.config.setInFile(store.io, shop, change.key, value, options, &store.diag);
    }
};

/// The form for the settings `config` holds, each filled in with what a file sets.
fn settingsForm(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    config: *cfg.Config,
    store: *Store,
) !SettingsForm {
    var list: std.ArrayList(SettingsForm.Setting) = .empty;
    try formSettings(arena, try cfg.schema.build(shop, arena), "", &list);
    const current = try arena.alloc(?[]const u8, list.items.len);
    for (list.items, current) |setting, *text| {
        const origin = (try config.explain(setting.key)) orelse {
            text.* = null;
            continue;
        };
        const value = (try config.get(setting.key)) orelse .null;
        text.* = if (origin.layer == .default or value == .null)
            null
        else
            try std.fmt.allocPrint(arena, "{f}", .{value});
    }
    return .init(gpa, list.items, current, .{ .context = store, .save = Store.save });
}

fn edit(ctx: *cli.Context) !void {
    const global = try ctx.flags(Global);
    var config = try load(ctx);
    defer config.deinit();
    try offerMigration(ctx, &config);
    var store: Store = .{ .config = &config, .io = ctx.io, .dir = .cwd(), .file = global.file };
    var form = try settingsForm(ctx.arena, ctx.gpa, &config, &store);
    defer form.deinit();
    form.form.title = "Shop settings";
    const status = tui.run(ctx.gpa, ctx.io, &form, .{
        .environ = ctx.environ,
        .languages = &tui.messages.all,
    }) catch |err| switch (err) {
        error.NotATerminal => return ctx.fail("edit needs a terminal; set changes one key", .{}),
        else => return err,
    };
    if (status != 0) return ctx.exit(status);
}

// -- schema, seal ------------------------------------------------------------------------

fn schema(ctx: *cli.Context) !void {
    try cfg.schema.write(shop, ctx.arena, ctx.out);
    try ctx.out.writeByte('\n');
}

const SealFlags = struct {
    passphrase: []const u8,
    memory: u32 = 64 * 1024,
};
const seal_flags = cli.flags(SealFlags, field.Set(.{field.Spec(SealFlags){ .fields = .{
    .passphrase = .{ .secret = true, .help = "The passphrase to encrypt with" },
    .memory = .{
        .help = "KiB of memory the key derivation needs (its cost)",
        .checks = &.{.min(8)},
    },
} }}), .{ .fields = .{
    .passphrase = .{
        .env = "SETTINGS_PASSPHRASE",
        .prompt = "Passphrase",
        .from_file = true,
    },
} });

const SealArgs = struct { plain: []const u8 };

fn seal(ctx: *cli.Context, flags: SealFlags, args: SealArgs) !void {
    const format = try formatOf(ctx, args.plain);
    const plain = try readFile(ctx, args.plain);
    const params: cfg.encrypted.Params = .{ .m = flags.memory };
    const envelope =
        try cfg.encrypted.encrypt(ctx.io, ctx.arena, plain, flags.passphrase, format, params);
    try ctx.out.writeAll(envelope);
}

pub const root = cli.command(.{
    .name = "settings",
    .summary = "Show, check, and change the shop's settings",
    .persistent_flags = global_flags,
    .subcommands = .{
        cli.command(.{
            .name = "show",
            .summary = "Print the effective settings and where each came from",
            .flags = show_flags,
            .run = show,
        }),
        cli.command(.{
            .name = "check",
            .summary = "Report every problem in a file",
            .run = check,
        }),
        cli.command(.{
            .name = "set",
            .summary = "Set one key, keeping the file's comments",
            .args = SetArgs,
            .dry_run = true,
            .run = set,
        }),
        cli.command(.{
            .name = "diff",
            .summary = "Compare two files, in any formats",
            .args = DiffArgs,
            .run = diffFiles,
        }),
        cli.command(.{
            .name = "migrate",
            .summary = "Upgrade a file to the current version, keeping its comments",
            .dry_run = true,
            .run = migrate,
        }),
        cli.command(.{
            .name = "edit",
            .summary = "Change settings in a form, saving them into the file",
            .run = edit,
        }),
        cli.command(.{ .name = "schema", .summary = "Print the JSON Schema", .run = schema }),
        cli.command(.{
            .name = "seal",
            .summary = "Encrypt a file, for secrets kept in a repository",
            .flags = seal_flags,
            .args = SealArgs,
            .run = seal,
        }),
    },
});

const app: cli.App = .{ .root = &root };

pub fn main(init: std.process.Init) u8 {
    return app.run(init);
}

const testing = std.testing;

/// Runs `args` against the files in `examples/settings` (tests run from the repository's
/// root).
fn runHere(args: []const []const u8, env: []const [2][]const u8) !cli.testing.Run {
    return cli.testing.run(app, args, .{ .env = env });
}

test "layers, a variant, an encrypted file, and the environment, each with its origin" {
    const result = try runHere(&.{
        "show", "-f", "examples/settings/app.toml", "--env", "production",
    }, &.{ .{ "SETTINGS_PASSPHRASE", "example" }, .{ "SHOP_LOG_FORMAT", "json" } });
    defer result.deinit();
    try testing.expectEqual(0, result.status);
    for ([_][]const u8{
        "server.port = 443  # file (app.production.toml)",
        "server.host = 0.0.0.0  # file (app.toml)",
        "database.password = <redacted>  # file (secrets.toml.enc)",
        "log.format = json  # env (SHOP_LOG_FORMAT)",
        "server.timeout = 30s  # default",
    }) |line| {
        testing.expect(std.mem.indexOf(u8, result.out, line) != null) catch |err| {
            std.debug.print("missing {s} in\n{s}", .{ line, result.out });
            return err;
        };
    }
}

test "a wrong passphrase, and a profile" {
    const wrong = try runHere(&.{ "show", "-f", "examples/settings/app.toml" }, &.{
        .{ "SETTINGS_PASSPHRASE", "guess" },
    });
    defer wrong.deinit();
    try testing.expectEqual(1, wrong.status);
    const profiled = &.{ "show", "-f", "examples/settings/app.toml", "-p", "debug" };
    const debug = try runHere(profiled, &.{});
    defer debug.deinit();
    try testing.expect(std.mem.indexOf(u8, debug.out, "log.level = debug  # profile") != null);
}

test "check reports every problem, located" {
    const result = try runHere(&.{ "check", "-f", "examples/settings/broken.toml" }, &.{});
    defer result.deinit();
    try testing.expectEqual(1, result.status);
    for ([_][]const u8{
        "warning: broken.toml:4:19: server.request_timeout: renamed; use server.timeout",
        "broken.toml:3:8: server.port: integer out of range for u16",
        "  3 | port = 70000",
        "broken.toml:4:19: server.request_timeout: invalid value",
        "broken.toml:7:9: log.level: expected one of: debug, info, warn, error",
        "3 problems",
    }) |line| {
        testing.expect(std.mem.indexOf(u8, result.err, line) != null) catch |err| {
            std.debug.print("missing {s} in\n{s}", .{ line, result.err });
            return err;
        };
    }
    const good = try runHere(&.{ "check", "-f", "examples/settings/app.toml" }, &.{});
    defer good.deinit();
    try good.expect(0, "app.toml: ok\n", "");
}

test "set keeps comments, refuses bad values, and a dry run shows the change" {
    const dry = try runHere(&.{
        "set", "server.port", "9090", "--dry-run", "-f", "examples/settings/app.toml",
    }, &.{});
    defer dry.deinit();
    try dry.expect(0, "~ server.port = 8080 -> 9090\n", "");
    const refused = try runHere(&.{
        "set", "server.port", "0", "-f", "examples/settings/app.toml",
    }, &.{});
    defer refused.deinit();
    try testing.expectEqual(1, refused.status);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "# kept\n[server]\nport = 8080 # also kept\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.toml", .data = original });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const edited = try cfg.edit.apply(arena.allocator(), .toml, original, .{ .set = .{
        .key = "server.port",
        .value = .{ .int = 9090 },
    } });
    try testing.expectEqualStrings("# kept\n[server]\nport = 9090 # also kept\n", edited.?);
}

test "migrate upgrades a version 1 file" {
    const args = &.{ "migrate", "-f", "examples/settings/old.toml", "--dry-run" };
    const result = try runHere(args, &.{});
    defer result.deinit();
    try result.expect(0,
        \\examples/settings/old.toml: version 1 -> 3
        \\  - debug = true
        \\  - host = 0.0.0.0
        \\  + log.level = debug
        \\  - port = 8080
        \\  + schema_version = 3
        \\  + server.host = 0.0.0.0
        \\  + server.port = 8080
        \\
    , "");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const old = "# Where it listens.\nport = 8080 # not 80\n\n[server]\nrequest_timeout = \"5s\"\n";
    const options: cfg.migrate.Options = .{ .renamed = cfg.migrate.renamedKeys(shop) };
    const a = arena.allocator();
    const done = try cfg.migrate.document(a, .toml, old, &migrations, options, false);
    try testing.expectEqualStrings(
        "schema_version = 3\n\n[server]\ntimeout = \"5s\"\n# Where it listens.\n" ++
            "port = 8080 # not 80\n",
        done.text.?,
    );
}

test "seal makes an envelope show can open" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const envelope = try cfg.encrypted.encrypt(testing.io, a, "x = 1\n", "pw", .toml, .{ .m = 8 });
    const opened = try cfg.encrypted.decrypt(testing.io, a, envelope, "pw");
    try testing.expectEqualStrings("x = 1\n", opened.plaintext);
}

test "edit fills a form from the file, refuses a bad port, and saves into the file" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const original = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "examples/settings/app.toml",
        arena.allocator(),
        .unlimited,
    );
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = original });
    var config: cfg.Config = try .initFor(shop, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var store: Store = .{ .config = &config, .io = io, .dir = tmp.dir, .file = "app.toml" };
    const form = try settingsForm(arena.allocator(), testing.allocator, &config, &store);
    var d: tui.testing.Driver(SettingsForm) = try .init(testing.allocator, form, .{});
    defer d.deinit();
    const model = d.model();
    const port = for (model.settings, 0..) |setting, i| {
        if (std.mem.eql(u8, setting.key, "server.port")) break i;
    } else unreachable;
    try testing.expectEqualStrings("8080", model.fields[port].kind.input.value());
    try testing.expectEqualStrings("Where the shop listens", model.fields[port].description);
    try model.fields[port].kind.input.setValue("0");
    for (1..model.fields.len) |_| try d.press("tab");
    try d.press("enter");
    try testing.expect(!d.done());
    try testing.expectEqual(port, model.form.focus);
    try d.expectFrameContains("must be at least 1");
    try model.fields[port].kind.input.setValue("9090");
    for (port + 1..model.fields.len) |_| try d.press("tab");
    try d.press("enter");
    try testing.expect(d.done());
    // One change refused: those before it are not saved either.
    const failure = Store.save(&store, &.{
        .{ .key = "server.port", .kind = .number, .text = "9191" },
        .{ .key = "server.port", .kind = .number, .text = "0" },
    }).?;
    try testing.expectStringStartsWith(failure.message, "must be at least 1");
    try testing.expectEqual(9090, (try config.get("server.port")).?.int);
    const saved = try tmp.dir.readFileAlloc(io, "app.toml", arena.allocator(), .unlimited);
    const line = "port = 9090 # where the shop listens\n";
    try testing.expect(std.mem.indexOf(u8, saved, line) != null);
    try testing.expectEqual(original.len, saved.len);
}
