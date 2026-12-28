//! The code of docs/cfg.md, cli.md, field.md, term.md, tui.md, and docs/sys/, which `check.zig`
//! compares with them.

const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const sys = @import("sys");
const term = @import("term");
const tui = @import("tui");
const DevTools = @import("components").DevTools;
const Input = @import("components").Input;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const cfg_defaults = struct {
    const Settings = struct { port: u16 = 80 };

    pub fn set(config: *cfg.Config) !void {
        const defaults: Settings = @import("defaults.zon");
        try config.setDefaults(Settings, defaults);
    }
};

pub const cfg_watch = struct {
    const Settings = struct { port: u16 = 80 };
    const app = cfg.settings(Settings, field.none, .{});

    fn apply(_: Settings) void {}

    pub fn loop(io: Io, gpa: Allocator, config_: *cfg.Config) !void {
        var config = config_.*;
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
    }

    const Loaded = struct { settings: app.Type, arena: std.heap.ArenaAllocator };
    const Message = union(enum) { config: Loaded, other }; // on .config: free the old arena, keep this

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

    pub fn remote_(io: Io, gpa: Allocator, config: *cfg.Config, token: []const u8) !void {
        var diag: cfg.Diagnostic = .{};
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
        var remote: cfg.http.Remote = .init(gpa, &client, "https://config.example/app.toml", .{
            .headers = &.{.{ .name = "authorization", .value = token }},
        });
        defer remote.deinit();
        try config.loadFrom(io, remote.source(), &diag);
    }
};

pub const cfg_specs = struct {
    const Settings = struct {
        port: u16 = 8080,
        password: []const u8 = "",
        legacy: bool = false,
        tls_cert: []const u8 = "",
        timeout: cfg.Duration = .{ .ns = 0 },
        plugins: []const []const u8 = &.{},
        token: []const u8 = "",
        server: struct { port: u16 = 80 } = .{},
    };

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

    pub fn load(config: *cfg.Config) !Settings {
        var diag: cfg.Diagnostic = .{};
        const s = try config.decode(settings, .{}, &diag);
        return s;
    }

    pub const commands = .{lsp};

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
};

pub const cfg_migrate = struct {
    const Settings = struct { server: struct { port: u16 = 80 } = .{}, timeout_ms: u64 = 0 };

    fn toMillis(arena: Allocator, value: cfg.Value) anyerror!cfg.Value {
        _ = arena;
        return value;
    }

    fn splitAddress(_: Allocator, _: *cfg.Value) anyerror!void {}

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

    pub fn migrate(ctx: *cli.Context) !void {
        const io = ctx.io;
        var diag: cfg.Diagnostic = .{};
        var config: cfg.Config = try .initFor(Settings, ctx.arena);

        config.useMigrations(&migrations, .{}); // before loading
        try config.loadFile(io, .cwd(), "app.toml", null, &diag);

        const files = try cfg.migrate.plan(Settings, &config, ctx.io, ctx.arena, .{}, &diag);
        for (files) |file| try file.print(&config, ctx.arena, ctx.out); // - port = 80, + server.port = 80
        if (ctx.dry_run or files.len == 0) return;
        try ctx.confirm("Bring the settings up to date?", .{});
        for (files) |file| if (file.text != null) {
            _ = try file.write(ctx.io, ctx.arena); // the old one is app.toml.bak now
        };
    }
};

pub const cli_flags = struct {
    pub const commands = .{serve};

    fn notReserved(port: u16, w: *std.Io.Writer) !void {
        if (port == 6000) return field.fail(w, "is reserved for X11", .{});
    }

    const ServeFlags = struct {
        port: u16 = 8080,
        tags: []const []const u8 = &.{},
        verbose: u8 = 0,
    };

    const Specs = field.Set(.{field.Spec(ServeFlags){ .fields = .{
        .port = .{ .help = "Port to listen on", .checks = &.{ .min(1), .from(notReserved) } },
        .tags = .{ .help = "Labels", .each = &.{.minLen(1)} },
    } }});

    const serve_flags = cli.flags(ServeFlags, Specs, .{ .fields = .{
        .port = .{ .short = 'p', .env = "PORT" },
        .tags = .{ .name = "tag", .split = ',' },
        .verbose = .{ .short = 'v', .count = true },
    } });

    const serve = cli.command(.{ .name = "serve", .flags = serve_flags, .run = run });
    fn run(ctx: *cli.Context, flags: ServeFlags) !void {
        try ctx.out.print("{d}\n", .{flags.port});
    }
};

pub const cli_settings = struct {
    const Settings = struct { port: u16 = 8080, workers: u8 = 1 };
    const Specs = field.none;
    const settings = cfg.settings(Settings, Specs, .{});
    pub const commands = .{serve};

    fn load(ctx: *cli.Context) !Settings {
        var config: cfg.Config = try .initFor(settings, ctx.arena);
        return config.decode(settings, .{}, null);
    }

    fn run(_: *cli.Context, _: Flags) !void {}

    const Flags = struct {
        config: ?[]const u8 = null,
        settings: Settings = .{}, // --port, --workers, ...: every setting is a flag
    };

    const serve = cli.command(.{
        .name = "serve",
        .flags = cli.flags(Flags, Specs, .{ .fields = .{ .settings = .{ .name = "" } } }),
        .settings = .{
            .field = .settings,
            .load = load, // fn (*cli.Context) !Settings, usually with cfg
            .sources = cfg.sourcesOf(settings, .{ .file = "app.toml", .env_prefix = "APP" }),
        },
        .run = run,
    });
};

pub fn reported(ctx: *cli.Context, url: []const u8) !void {
    return ctx.report(.{
        .code = "E0012",
        .message = try ctx.tr("cannot reach {0}", .{url}),
        .hint = "check the proxy settings",
        .docs = "https://example.com/errors/E0012",
        .context = &.{.{ "url", url }},
    });
}

pub const cli_color = struct {
    pub fn print(ctx: *cli.Context) !void {
        const warm: term.Style = .{ .fg = .hex(0xff8700), .bold = true };
        try warm.renderFor(ctx.out, ctx.color, "warm"); // plain text in a pipe, or with NO_COLOR
    }
};

pub const cli_mcp_own = struct {
    pub const all = .{mcp};
    fn fill(_: std.Io, _: []const u8) !void {}

    const Flags = struct { cache: []const u8 = "cache.db" };
    const mcp = cli.command(.{ .name = "mcp", .flags = Flags, .reads_stdin = true, .run = serve });

    fn serve(ctx: *cli.Context, flags: Flags) !void {
        try fill(ctx.io, flags.cache);
        try cli.mcp.serveStdio(ctx, .{ .instructions = "Look before you change." });
    }
};

pub const cfg_app_file = struct {
    pub fn load(ctx: *cli.Context, config: *cfg.Config, flags: struct { config: ?[]const u8 }) !void {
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
    }
};

pub const sys_watch_tree = struct {
    fn rebuild() !void {}

    pub fn run(io: std.Io, gpa: std.mem.Allocator) !void {
        var tree: sys.watch.Tree = try .init(io, gpa, &.{ "src", "build.zig" }, .{
            .ignore = .{ .exclude = &.{ "node_modules/", "/dist/" }, .hidden = false },
        });
        defer tree.deinit(io);
        while (true) {
            if (try tree.wait(io, .fromSeconds(60))) try rebuild(); // `.zero` looks without waiting
        }
    }
};

pub const cli_mcp = struct {
    fn runList(_: *cli.Context) !void {}

    const list = cli.command(.{
        .name = "list",
        .output = true,
        .mcp = .{ .read_only = true },
        .run = runList,
    });
    const root = cli.command(.{ .name = "app", .subcommands = .{ list, cli.mcp.command } });

    pub const all = .{ root, limited, mcp };
    const limited = cli.mcp.commandWith(.{ .filter = onlyReads });
    const mcp = cli.mcp.commandWith(.{ .resources = &.{.{
        .uri = "app://config",
        .name = "config",
        .mime_type = "application/json",
        .args = &.{ "config", "show", "-o", "json" },
    }} });

    fn onlyReads(ctx: *cli.Context, _: []const u8, command: *const cli.Command) bool {
        return !ctx.environ.contains("APP_READ_ONLY") or command.mcp.?.read_only == true;
    }

    pub const command_ = cli.command(.{
        .name = "serve",
        .flags = cli.flags(Flags, field.none, .{}),
        .run = serve,
    });

    const Flags = struct { port: u16 = 8080, serve_token: ?[]const u8 = null };

    fn serve(ctx: *cli.Context, flags: Flags) !void {
        var server: sys.mcp.Server = try .listen(ctx.io, .{
            .address = .{ .ip4 = .loopback(flags.port) },
            .auth = if (flags.serve_token) |token| .{ .token = token } else .new_token,
        });
        defer server.deinit(ctx.io);
        try ctx.err.print("{f}\n", .{server}); // the URL and, when it was made here, the token
        try ctx.err.flush();
        try cli.mcp.serveOver(ctx, .{}, &server);
    }
};

pub const cli_columns = struct {
    pub const commands = .{list};
    fn runList(ctx: *cli.Context) !void {
        try ctx.render(@as([]const Entry, &.{}));
    }

    const Entry = struct { name: []const u8, size: u64, modified: ?i64 = null };

    const list = cli.command(.{
        .name = "list",
        .output = true,
        .columns = Entry,
        .run = runList, // ends in ctx.render(entries), for every format
    });
};

pub const cli_watch = struct {
    pub const commands = .{ lint, build };
    const LintArgs = cli.args(struct { paths: []const []const u8 = &.{} }, field.none, .{});
    fn runLint(_: *cli.Context) !void {}
    fn runBuild(_: *cli.Context) !void {}

    const lint = cli.command(.{ .name = "lint", .args = LintArgs, .watch = .args, .run = runLint });

    const build = cli.command(.{ .name = "build", .watch = sources, .run = runBuild });

    fn sources(ctx: *cli.Context) ![]const []const u8 {
        return if (ctx.args.len > 0) ctx.args else &.{ "src", "build.conf" };
    }
};

pub const cli_rows = struct {
    const Repo = struct { name: []const u8 };
    const api = struct {
        fn nextPage() !?struct { repos: []const Repo } {
            return null;
        }
    };
    pub const commands = .{cli.command(.{ .name = "list", .output = true, .run = runList })};

    fn runList(ctx: *cli.Context) !void {
        const rows = try ctx.rows(Repo);
        while (try api.nextPage()) |page| try rows.write(page.repos); // page may be reused after
        try rows.end();
    }
};

pub const cli_flow = struct {
    const Deploy = struct { env: enum { staging, production } = .staging, migrate: bool = false };
    const Step = enum { where, build, ask_migrate, migrate, release };
    fn build(_: *cli.Context, _: *Deploy) !void {}
    fn migrate(_: *cli.Context, _: *Deploy) !void {}
    fn rollback(_: *cli.Context, _: *Deploy) !void {}
    fn release(_: *cli.Context, _: *Deploy) !void {}
    fn afterAsk(d: *const Deploy) ?Step {
        return if (d.migrate) .migrate else .release;
    }
    fn isProduction(d: *const Deploy) bool {
        return d.env == .production;
    }

    const deploy: cli.Flow(Deploy, Step) = .{ .start = .where, .steps = .{
        .where = .{ .ask = .{ .field = "env", .label = "Deploy where?" }, .next = .build },
        .build = .{ .title = "Build", .run = build, .next = .ask_migrate },
        .ask_migrate = .{
            .ask = .{ .field = "migrate", .label = "Run the migrations?" },
            .decide = .{ .to = &.{ .migrate, .release }, .by = afterAsk },
        },
        .migrate = .{ .title = "Migrate", .run = migrate, .undo = rollback, .next = .release },
        .release = .{ .title = "Release", .run = release, .when = isProduction },
    } };

    pub fn run(ctx: *cli.Context, answers: *Deploy) !void {
        _ = try deploy.run(ctx, answers);
    }
};

pub fn testing(app: cli.App, args: []const []const u8, status: u8, out: []const u8, err: []const u8) !void {
    const result = try cli.testing.run(app, args, .{ .env = &.{.{ "PORT", "9" }} });
    try result.expect(status, out, err);
}

pub fn when(io: Io, arena: Allocator, environ: *const std.process.Environ.Map) !i64 {
    const since: field.When = try .parse("monday 14:30");
    const now = std.Io.Clock.real.now(io).toSeconds();
    const zone = sys.timezone.local(arena, io, environ.get("TZ"));
    const seconds = since.resolve(now, &zone); // or a fixed offset: since.resolve(now, 3600)
    return seconds;
}

pub fn service(manager: *sys.service.Manager) !void {
    const backup: sys.service.Service = .{
        .name = "backup",
        .description = "Nightly backup",
        .program = "/usr/bin/restic",
        .args = &.{ "backup", "/home/ann/work" },
        .schedule = .of("mon-fri 03:00"), // a mistake does not compile
    };
    try manager.install(backup);
    const runs = try manager.runs("backup"); // next, last, exit
    try manager.start("backup"); // now, once
    _ = runs;
}

pub const sys_web = struct {
    fn handle(_: *u32, _: *sys.web.Session) anyerror!void {}

    pub fn https(io: Io, gpa: Allocator, context: *u32) !sys.web.Server.Config {
        var identity: sys.tls.Identity = try .load(gpa, io, .cwd(), "fullchain.pem", "privkey.pem");
        defer identity.deinit();
        const config: sys.web.Server.Config = .{ .tls = sys.tls.https(&identity), .handler = sys.web.Server.handlerFor(u32, handle), .context = context, .token = "" };
        return config;
    }
};

pub const sys_http = struct {
    fn report(_: ?*anyopaque, _: u64, _: ?u64) void {}

    pub fn upload(io: Io, arena: Allocator, dir: Io.Dir, api: *sys.http.Client, reader_: *Io.Reader) !void {
        var reader = reader_.*;
        const file = try dir.openFile(io, "disk.img", .{});
        defer file.close(io);
        _ = try api.send(arena, .{
            .method = .PUT,
            .path = "/images/7",
            .body = try .file(arena, io, file, "application/octet-stream"),
            .progress = .{ .report = report }, // (context, done, total)
        });
        // Any reader: of a known length, or null for one sent in chunks.
        const body: sys.http.Body = try .stream(arena, &reader, null, "text/plain");
        // A file within a form.
        const form: sys.http.Body = try .multipart(arena, io, &.{
            .{ .name = "f", .filename = "disk.img", .piece = try .from(arena, io, file) },
        });
        _ = .{ body, form };
    }
};

pub fn grpc(ctx: *cli.Context, token: []const u8, message: []const u8) ![]const u8 {
    var channel: sys.grpc.Channel = .{
        .gpa = ctx.gpa,
        .io = ctx.io,
        .url = "https://api.example.com",
        .tls = &sys.grpc.tls, // leave it out for http://127.0.0.1:50051
    };
    defer channel.deinit();
    var client: sys.grpc.Client = .{ .channel = &channel, .auth = &.{.{ .token = token }} };
    const answer = client.unary(ctx.arena, .{ .path = "/shop.v1.Shop/GetItem" }, message) catch |err|
        return if (client.failure) |failure| ctx.fail("{f}", .{failure}) else err;
    return answer;
}

pub const sys_mcp = struct {
    const Log = struct { commits: []const []const u8 };

    pub fn local(init: std.process.Init, io: Io, gpa: Allocator, arena: Allocator) !Log {
        var environ = try sys.mcp.Client.environment(gpa, init.environ_map);
        defer environ.deinit();
        const argv = &.{ "mcp-server-git", "-r", "." };
        const client = try sys.mcp.Client.start(gpa, io, argv, &environ, .{ .name = "app" });
        defer client.close();
        for (try client.tools(arena)) |tool| std.log.info("{s}", .{tool.name});
        const result = try client.call(arena, "git_log", .{ .max_count = 3 }, .{});
        const log = try result.as(Log, arena); // or result.content, result.structured, "{f}"
        return log;
    }

    /// `cli.auth.Ui`, which also asks whether to log in at all.
    const Ui = struct {
        ctx: *cli.Context,

        pub fn confirm(ui: Ui, request: sys.mcp.login.Request) !bool {
            try ui.ctx.confirm("Log in to {s}?", .{request.server});
            return true;
        }
        pub fn showUrl(ui: Ui, url: []const u8) !void {
            return cli.auth.Ui.showUrl(.{ .ctx = ui.ctx }, url);
        }
        pub fn showCode(ui: Ui, url: []const u8, code: []const u8) !void {
            return cli.auth.Ui.showCode(.{ .ctx = ui.ctx }, url, code);
        }
    };

    pub fn remote(ctx: *cli.Context, http_: *std.http.Client, state_dir: Io.Dir) !*sys.mcp.Client {
        const gpa = ctx.gpa;
        const io = ctx.io;
        const environ = ctx.environ;
        const ui: Ui = .{ .ctx = ctx };
        var http = http_.*;
        var login: sys.mcp.login.Login(cfg.keychain.Keychain, Ui) = .{
            .gpa = gpa,
            .io = io,
            .environ = environ,
            .url = "https://mcp.example.com/mcp",
            .store = .{},
            .service = "app",
            .dir = state_dir,
            .client = .{ .name = "App" },
            .ui = ui, // null: go by the kept login, and never ask the user
        };
        defer login.deinit();
        const client = try sys.mcp.Client.connect(gpa, .{ .client = &http, .base_url = login.url }, .{
            .auth = login.authorizer(),
        });
        return client;
    }
};

pub const term_live = struct {
    fn chunk() !?u64 {
        return null;
    }

    pub fn progress(ctx: *cli.Context, size: u64) !void {
        var bar: term.live.Bar = .{ .label = "push", .total = size, .units = .bytes };
        const items = [_]term.live.Item{.{ .bar = &bar }};
        var display = ctx.live(&items);
        while (try chunk()) |n| {
            bar.add(n);
            try display.tick(.now(ctx.io, .awake));
        }
        bar.finish(.success);
        try display.finish(.now(ctx.io, .awake));
    }

    fn next() !?[]const u8 {
        return null;
    }

    fn show(_: []const u8) void {}

    pub fn markdown(gpa: Allocator) !void {
        var stream: term.markdown.Stream = .init(gpa, .{ .width = 80 });
        defer stream.deinit();
        while (try next()) |piece| {
            try stream.append(piece);
            show(try stream.render()); // all of it so far
        }
        stream.finish();
        show(try stream.render());
    }
};

pub const tui_confirm = struct {
    pub const Confirm = struct {
        question: []const u8,
        answer: bool = false,

        pub fn update(model: *Confirm, msg: tui.Msg) tui.Cmd {
            const key = switch (msg) {
                .key => |key| key,
                else => return .none,
            };
            if (key.matches("y")) model.answer = true;
            if (key.matches("enter") or key.matches("y") or key.matches("n")) return .quit;
            return .none;
        }

        pub fn view(model: *const Confirm, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const accent: tui.Style = .{ .fg = .hex(0xff8700), .bold = true };
            try accent.paint(w, "? ");
            try w.print("{s} [y/N]\n", .{model.question});
        }
    };

    pub fn ask(io: Io, gpa: Allocator, environ: *const std.process.Environ.Map) !u8 {
        var confirm: Confirm = .{ .question = "Deploy?" };
        const status = try tui.run(gpa, io, &confirm, .{ .environ = environ });
        return status;
    }

    const App = tui_search.Model;

    pub fn inspected(io: Io, gpa: Allocator, environ: *const std.process.Environ.Map) !void {
        var app: DevTools.Wrap(App) = .{ .model = .{}, .tools = .{ .gpa = gpa } };
        defer app.deinit();
        _ = try tui.run(gpa, io, &app, .{ .environ = environ });
    }
};

pub const tui_search = struct {
    const search = 1;

    pub const Model = struct {
        query_id: u64 = 0,

        pub const Message = u32;

        pub fn update(m: *Model, msg: tui.Message(u32)) tui.Cmd {
            switch (msg) {
                .key => { // each key starts the wait over
                    m.query_id += 1;
                    return .after(search, .fromMilliseconds(150));
                },
                .tick => |id| if (id == search) return .workLatest(search, m.query_id),
                .app => |found| m.show(found), // only ever the last search's
                else => {},
            }
            return .none;
        }

        fn show(_: *Model, _: u32) void {}

        pub fn work(_: Io, _: Allocator, _: u32, arg: u64) u32 {
            return @intCast(arg);
        }

        pub fn view(_: *const Model, _: *std.Io.Writer) std.Io.Writer.Error!void {}
    };
};

pub const tui_screens = struct {
    const Menu = struct {
        pub fn update(_: *Menu, _: tui.Msg, stack: *App) tui.Cmd {
            stack.push(.{ .sure = .{ .question = "Sure?" } }) catch return .quit;
            return .none;
        }
        pub fn view(_: *const Menu, _: *std.Io.Writer) std.Io.Writer.Error!void {}
    };
    const Confirm = tui_confirm.Confirm;

    const Screen = union(enum) { menu: Menu, name: Input, sure: Confirm };
    const App = tui.Stack(Screen);

    pub fn run(io: Io, gpa: Allocator, environ: *const std.process.Environ.Map) !u8 {
        var app: App = try .init(gpa, .{ .menu = .{} });
        defer app.deinit();
        const status = try tui.run(gpa, io, &app, .{ .environ = environ });
        return status;
    }
};

pub const tui_state = struct {
    const Saved = struct { tab: u8 = 0 };
    const Model = struct {
        tab: u8,
        pub fn update(_: *@This(), _: tui.Msg) tui.Cmd {
            return .quit;
        }
        pub fn view(_: *const @This(), _: *std.Io.Writer) std.Io.Writer.Error!void {}
    };

    pub fn run(init: std.process.Init, arena: Allocator, path: []const u8, options: tui.RunOptions) !u8 {
        const saved = tui.state.load(Saved, init.io, arena, path) orelse Saved{};
        var model: Model = .{ .tab = saved.tab };
        const status = try tui.run(init.gpa, init.io, &model, options);
        try tui.state.save(init.io, path, Saved{ .tab = model.tab }); // before acting on `status`
        return status;
    }
};

pub fn system(ctx: *cli.Context) !void {
    const gpa = ctx.gpa;
    const io = ctx.io;
    const result = try sys.process.capture(gpa, io, &.{ "git", "rev-parse", "HEAD" }, .{});
    defer result.deinit(gpa);
    if (!result.success()) return ctx.fail("not a git repository", .{});
    try ctx.out.writeAll(result.stdout);
}

pub fn security(io: Io, path: []const u8) !void {
    // Where a program that writes files for someone else may write them.
    const policy: sys.sandbox.Policy = .{ .roots = &.{"src"} };
    try policy.check(io, .cwd(), path); // "src/../build.zig": error.Traversal
}

pub fn observability(ctx: *cli.Context) !void {
    var logger: sys.log.Logger = .{ .writer = ctx.err, .level = try sys.log.parseLevel("debug") };
    logger.info("listening", .{ .port = 8080, .token = "abc" });
    // INFO listening port=8080 token=[REDACTED]
}

pub fn ssh(
    gpa: Allocator,
    io: Io,
    address: Io.net.IpAddress,
    key: sys.ssh.keys.KeyPair,
    verifier_: sys.ssh.known_hosts.Verifier,
) !void {
    var verifier = verifier_;
    const stream = try std.Io.net.IpAddress.connect(&address, io, .{ .mode = .stream });
    var client = try sys.ssh.Client.connect(gpa, io, stream, .{
        .user = "alice",
        .identity = .{ .ed25519 = key },
        .verify_host_key = sys.ssh.known_hosts.Verifier.check, // nothing is trusted silently
        .context = &verifier,
    });
    defer client.close();
    const result = try client.run(gpa, "uname -a");
    defer result.deinit(gpa);
    try std.testing.expect(result.status == 0);
}

pub fn web_api(io: Io, gpa: Allocator, arena: Allocator, id: []const u8) ![]const u8 {
    var http: std.http.Client = .{ .allocator = gpa, .io = io };
    defer http.deinit();
    var api: sys.http.Client = .{ .client = &http, .base_url = "https://api.example.com/v1" };
    const Shop = struct { name: []const u8 };
    const shop = try api.json(Shop, arena, .{
        .path = try sys.http.path(arena, "/shops/{shop}", .{ .shop = id }),
        .query = try sys.http.query(arena, .{ .page = 2 }),
    });
    return shop.name;
}

test {
    inline for (.{
        @This(),      cfg_defaults, cfg_watch,   cfg_specs,   cfg_migrate,  cli_flags,
        cli_settings, cli_mcp,      cli_columns, cli_watch,   cli_rows,     cli_flow,
        sys_web,      sys_http,     sys_mcp,     term_live,   tui_confirm,  tui_search,
        tui_screens,  tui_state,    cli_color,   cli_mcp_own, cfg_app_file, sys_watch_tree,
    }) |T| std.testing.refAllDecls(T);
}

// What docs/stability.md promises of `tui`, `term`, and `sys` is there.
test "the stable names" {
    _ = .{
        &tui.run,
        &tui.runSession,
        &tui.RunOptions,
        &tui.Options,
        &tui.Program,
        &tui.Outcome,
        &tui.interrupted_status,
        &tui.Msg,
        &tui.Message,
        &tui.Cmd,
        &tui.Sink,
        &tui.Stack,
        &tui.Terminal,
        &tui.Size,
        &tui.Style,
        &tui.Color,
        &tui.Theme,
        &tui.Messages,
        &tui.messages,
        &tui.Keymap,
        &tui.keymap,
        &tui.input,
        &tui.testing.Driver,
        &term.Style,
        &term.Color,
        &term.width,
        &term.layout,
        &term.ansi.strip,
        &term.live,
        &term.live.Live,
        &term.live.Bar,
        &term.live.Steps,
        &term.live.Item,
        &term.markdown.render,
        &term.highlight.write,
        &term.Terminal,
        &term.Size,
        &sys.dirs,
        &sys.exe,
        &sys.env,
        &sys.signal,
        &sys.process.capture,
        &sys.files.join,
        &sys.files.Store,
        &sys.timezone,
        &sys.secure,
        &sys.sandbox,
        &sys.oauth,
        &sys.log,
        &sys.Version,
        &sys.update,
    };
}
