//! `termancy cli init <name>`: a new application on the `cli` and `cfg` modules, laid out as
//! termancy itself is: `build.zig`, `build.zig.zon`, `src/main.zig` holding `main` and the
//! command tree, and an example command in `src/cmd/hello.zig`; or, with `--tui`, a
//! program on the screen in `src/App.zig`.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");
const term = @import("term");
const generate = @import("generate.zig");
const templates = @import("templates.zig");
const component = @import("../tui/add.zig");
const manifest = @import("../tui/project/manifest.zig");

const InitFlags = struct {
    dir: ?[]const u8 = null,
    tui: bool = false,
    from: ?[]const u8 = null,
    proto_path: []const []const u8 = &.{},
    protocol: @FieldType(generate.Source, "protocol") = null,
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    module_path: ?[]const u8 = null,
    fetch: ?[]const u8 = null,
    no_fetch: bool = false,
    force: bool = false,
};
const init_flags = cli.flags(InitFlags, field.Set(.{field.Spec(InitFlags){ .fields = .{
    .dir = .{ .help = "Directory to create (default: the name)" },
    .tui = .{ .help = "A program on the screen, on the tui module and its components" },
    .from = .{ .help = generate.from_help ++ "; the commands are its operations" },
    .proto_path = .{ .help = generate.proto_path_help },
    .protocol = .{ .help = generate.protocol_help },
    .include = .{ .help = generate.include_help },
    .exclude = .{ .help = generate.exclude_help },
    .module_path = .{
        .help = "Depend on a termancy checkout at this path (for offline or local work)",
    },
    .fetch = .{ .help = "Depend on termancy at this URL, recorded by zig fetch --save=termancy " ++
        "(default: the release this termancy is)" },
    .no_fetch = .{ .help = "Leave the dependency for you to add" },
    .force = .{ .help = "Write into a non-empty directory, replacing files" },
} }}), .{ .fields = .{
    .dir = .{ .value_name = "path" },
    .from = .{ .value_name = "path" },
    .proto_path = .{ .short = 'I', .value_name = "dir" },
    .include = .{ .value_name = "pattern" },
    .exclude = .{ .value_name = "pattern" },
    .module_path = .{ .value_name = "path" },
    .fetch = .{ .value_name = "url" },
}, .exclusive = &.{
    &.{ .module_path, .fetch, .no_fetch },
    &.{ .tui, .from },
} });

pub const command = cli.command(.{
    .name = "init",
    .summary = "Create a new application on the cli and cfg modules",
    .description =
    \\Write build.zig, build.zig.zon, src/main.zig, an example command in src/cmd/hello.zig,
    \\README.md, and .gitignore for a new application called <name>, which depends on the
    \\release of termancy that this one is: zig fetch --save=termancy gets it. --fetch takes
    \\another URL, --module-path a checkout, and --no-fetch neither: add termancy yourself
    \\before building. Refuses to write into a non-empty directory without --force.
    \\
    \\With --tui, the application is a program on the screen: src/App.zig, a component copied
    \\into src/ui as termancy tui add does, and a test that starts it in a terminal.
    \\
    \\With --from, the application is a client of the API that the file describes: src/api/ has
    \\a command for each operation (see termancy cli generate), in place of the example.
    ,
    .flags = init_flags,
    .args = .{ .min = 1, .max = 1, .usage = "<name>" },
    .examples =
    \\termancy cli init demo
    \\termancy cli init demo --tui
    \\termancy cli init shop --from openapi.yaml
    \\termancy cli init demo --module-path ../termancy
    \\termancy cli init demo --fetch git+https://github.com/93ams/termancy
    ,
    .run = run,
});

/// Where termancy's releases are.
const repository = "git+https://github.com/93ams/termancy";

/// Package names longer than this are rejected by the Zig package manager.
const max_name_len = 32;

fn run(ctx: *cli.Context, flags: InitFlags) !void {
    const name = ctx.args[0];
    const package = try packageName(ctx, name);
    const dir_path = flags.dir orelse name;
    if (flags.from == null and (flags.proto_path.len > 0 or flags.protocol != null or
        flags.include.len > 0 or flags.exclude.len > 0)) return ctx.usageError(
        "--proto-path, --protocol, --include, and --exclude are for --from",
        .{},
    );
    try checkEmpty(ctx, dir_path, flags.force);
    // Checked before anything is created, so a bad path leaves nothing behind.
    const module_real = if (flags.module_path) |path| try checkModule(ctx, path) else null;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(ctx.io, dir_path) catch |err| {
        return ctx.fail("{s}: cannot create: {s}", .{ dir_path, @errorName(err) });
    };
    var dir = cwd.openDir(ctx.io, dir_path, .{}) catch |err| {
        return ctx.fail("{s}: cannot open: {s}", .{ dir_path, @errorName(err) });
    };
    defer dir.close(ctx.io);

    // Before anything is written, as the description may turn out not to be one.
    const api = if (flags.from) |from|
        try generate.generate(ctx, dir, .{
            .name = name,
            .source = try .of(ctx, dir, from, flags.proto_path, flags.protocol),
            .choice = .{
                .include = try generate.patterns(ctx, flags.include),
                .exclude = try generate.patterns(ctx, flags.exclude),
            },
        })
    else
        null;
    const dependency: templates.Dependency = if (module_real) |real|
        .{ .path = try relativeTo(ctx, dir, real) }
    else
        .none;
    const random: std.Random.IoSource = .{ .io = ctx.io };
    const fingerprint = templates.fingerprint(random.interface(), package);
    const arena = ctx.arena;
    var files: std.ArrayList(generate.File) = .empty;
    try files.appendSlice(arena, &.{
        .{
            .path = "build.zig",
            .content = try templates.render(arena, templates.buildZig, .{
                name, @as(templates.Kind, if (api) |made| made.kind else if (flags.tui) .tui else .plain),
            }),
        },
        .{
            .path = "build.zig.zon",
            .content = try templates.render(arena, templates.buildZon, .{
                package, fingerprint, dependency,
            }),
        },
    });
    if (api) |made| {
        try files.appendSlice(arena, made.files);
        try files.appendSlice(arena, &.{
            made.client,
            .{
                .path = "src/main.zig",
                .content = try templates.render(arena, templates.apiMainZig, .{name}),
            },
            .{
                .path = "README.md",
                .content = try templates.render(arena, templates.apiReadme, .{name}),
            },
        });
    } else if (flags.tui) {
        inline for (.{
            .{ "src/main.zig", templates.starter.tui_main },
            .{ "src/App.zig", templates.starter.tui_app },
            .{ "test/terminal.zig", templates.starter.tui_terminal },
        }) |file| try files.append(arena, .{
            .path = file[0],
            .content = try templates.render(arena, templates.starterFile, .{ file[1], name }),
        });
        try files.appendSlice(arena, &.{
            .{ .path = "tui.zon", .content = try manifest.render(arena, .{ .dir = manifest.default_dir }) },
            .{
                .path = "README.md",
                .content = try templates.render(arena, templates.tuiReadme, .{name}),
            },
        });
    } else try files.appendSlice(arena, &.{
        .{
            .path = "src/main.zig",
            .content = try templates.render(arena, templates.mainZig, .{name}),
        },
        .{
            .path = "src/cmd/hello.zig",
            .content = try templates.render(arena, templates.starterFile, .{ templates.starter.hello, name }),
        },
        .{
            .path = "src/settings.zig",
            .content = try templates.render(arena, templates.starterFile, .{ templates.starter.settings, name }),
        },
        .{
            .path = "README.md",
            .content = try templates.render(arena, templates.readme, .{name}),
        },
    });
    try files.append(arena, .{ .path = ".gitignore", .content = templates.gitignore });
    for (files.items) |file|
        try writeFile(ctx, dir, dir_path, file.path, file.content, flags.force);
    if (flags.tui) try component.install(ctx, dir_path, &.{"list"});
    if (flags.module_path == null and !flags.no_fetch) {
        const url = flags.fetch orelse try std.fmt.allocPrint(arena, "{s}#v{s}", .{
            repository, @import("build_options").version,
        });
        try fetch(ctx, dir_path, url, try std.fmt.allocPrint(arena, "\nThe project is there, but " ++
            "does not depend on termancy yet: cd {s}" ++ then ++
            "zig fetch --save=termancy <url or path of termancy>", .{dir_path}));
    }
    if (flags.no_fetch) {
        try ctx.out.print(
            "next: cd {s}" ++ then ++ "zig fetch --save=termancy <url or path of termancy>\n",
            .{dir_path},
        );
    } else {
        try ctx.out.print("next: cd {s}" ++ then ++ "zig build run{s}\n", .{
            dir_path, if (flags.tui) "" else " -- --help",
        });
    }
}

/// Between the two commands of the "next:" hint: `&&` where every shell takes it; on
/// Windows a second line, since Windows PowerShell 5.1 does not.
const then = if (@import("builtin").os.tag == .windows) "\n      " else " && ";

/// The package name for `build.zig.zon`: `name` with `-` as `_`, which must then be a
/// plain Zig identifier.
fn packageName(ctx: *cli.Context, name: []const u8) ![]const u8 {
    const package = try ctx.arena.dupe(u8, name);
    std.mem.replaceScalar(u8, package, '-', '_');
    const lower = for (name) |c| {
        if (std.ascii.isUpper(c)) break false;
    } else true;
    if (name.len > max_name_len or !lower or !std.zig.isValidId(package)) {
        return ctx.usageError("invalid name \"{s}\": use at most {d} lowercase letters, digits, " ++
            "_ and -, starting with a letter, and not a Zig keyword", .{ name, max_name_len });
    }
    return package;
}

/// Fails unless `path` is missing or an empty directory, or `force` is set.
fn checkEmpty(ctx: *cli.Context, path: []const u8, force: bool) !void {
    var dir = std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch |err| {
        return switch (err) {
            error.FileNotFound => {},
            error.NotDir => ctx.fail("{s}: not a directory", .{path}),
            else => ctx.fail("{s}: cannot open: {s}", .{ path, @errorName(err) }),
        };
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    const entry = it.next(ctx.io) catch |err| {
        return ctx.fail("{s}: cannot list: {s}", .{ path, @errorName(err) });
    };
    if (entry != null and !force) {
        return ctx.fail("{s}: directory is not empty (use --force to write into it)", .{path});
    }
}

/// The real path of `module_path`, after checking that it is a termancy checkout.
fn checkModule(ctx: *cli.Context, module_path: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const real = cwd.realPathFileAlloc(ctx.io, module_path, ctx.arena) catch |err| {
        return ctx.fail("{s}: cannot resolve: {s}", .{ module_path, @errorName(err) });
    };
    var module = cwd.openDir(ctx.io, real, .{}) catch |err| {
        return ctx.fail("{s}: cannot open: {s}", .{ module_path, @errorName(err) });
    };
    defer module.close(ctx.io);
    module.access(ctx.io, "src/cli/root.zig", .{}) catch {
        return ctx.fail("{s}: not a termancy checkout (no src/cli/root.zig)", .{module_path});
    };
    return real;
}

/// `target` (a real path) relative to the project directory.
fn relativeTo(ctx: *cli.Context, project: std.Io.Dir, target: []const u8) ![]const u8 {
    const project_real = project.realPathFileAlloc(ctx.io, ".", ctx.arena) catch |err| {
        return ctx.fail("cannot resolve the project directory: {s}", .{@errorName(err)});
    };
    const relative = try std.fs.path.relativeAlloc(
        ctx.arena,
        project_real,
        ctx.environ,
        project_real,
        target,
    );
    return if (relative.len == 0) "." else relative;
}

fn writeFile(
    ctx: *cli.Context,
    dir: std.Io.Dir,
    dir_path: []const u8,
    path: []const u8,
    content: []const u8,
    force: bool,
) !void {
    if (std.fs.path.dirname(path)) |parent| {
        dir.createDirPath(ctx.io, parent) catch |err| {
            return ctx.fail("{s}/{s}: cannot create: {s}", .{ dir_path, parent, @errorName(err) });
        };
    }
    const file = dir.createFile(ctx.io, path, .{ .exclusive = !force }) catch |err| {
        return ctx.fail("{s}/{s}: cannot create: {s}", .{ dir_path, path, @errorName(err) });
    };
    defer file.close(ctx.io);
    file.writeStreamingAll(ctx.io, content) catch |err| {
        return ctx.fail("{s}/{s}: cannot write: {s}", .{ dir_path, path, @errorName(err) });
    };
    try ctx.out.print("created {s}/{s}\n", .{ dir_path, path });
}

/// Runs `zig fetch --save=termancy <url>` in the new project, which records the URL and the
/// package hash in `build.zig.zon`. `advice` ends what is said when that fails.
pub fn fetch(
    ctx: *cli.Context,
    dir_path: []const u8,
    url: []const u8,
    advice: []const u8,
) !void {
    const argv = [_][]const u8{ "zig", "fetch", "--save=termancy", url };
    var spinner: term.live.Spinner = .{
        .title = try std.fmt.allocPrint(ctx.arena, "fetching termancy from {s}", .{url}),
    };
    const items = [_]term.live.Item{.{ .spinner = &spinner }};
    var display = ctx.live(&items);
    display.start(ctx.io) catch {};
    const run_result = std.process.run(ctx.gpa, ctx.io, .{
        .argv = &argv,
        .cwd = .{ .path = dir_path },
    });
    try display.clear();
    const result = run_result catch |err|
        return ctx.fail("cannot run zig fetch --save=termancy {s}: {t}{s}", .{ url, err, advice });
    defer ctx.gpa.free(result.stdout);
    defer ctx.gpa.free(result.stderr);
    if (!result.term.success()) {
        try ctx.err.writeAll(result.stderr);
        return ctx.fail("zig fetch --save=termancy {s} failed{s}", .{ url, advice });
    }
    try ctx.out.print("fetched termancy from {s}\n", .{url});
}
