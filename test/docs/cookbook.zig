//! The code of docs/cookbook.md, which `check.zig` compares with it.

const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field = @import("field");
const sys = @import("sys");
const tui = @import("tui");

pub fn proxied(ctx: *cli.Context) !void {
    var proxy: sys.Proxy = undefined; // stays in place while the client is used
    proxy.init(ctx.gpa, ctx.io, ctx.environ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("{s}", .{proxy.failure().?}),
    };
    defer proxy.deinit();
    var client: std.http.Client = .{ .allocator = ctx.gpa, .io = proxy.io() };
    defer client.deinit();
}

pub const logging_in = struct {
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
            var s: Session = undefined;
            s.open(ctx, .cwd());
            try s.login.login(if (device) .device else .auto, cli.auth.Ui{ .ctx = ctx });
            return null; // or who it is, asked of the service
        }
        pub fn logout(ctx: *cli.Context) !sys.login.Logout {
            var s: Session = undefined;
            s.open(ctx, .cwd());
            return s.login.logout();
        }
        pub fn whoami(ctx: *cli.Context) ![]const u8 {
            _ = ctx;
            return "ann";
        }
    });
    // Mount auth.login, auth.logout, and auth.whoami.

    pub const commands = .{ auth.login, auth.logout, auth.whoami };
};

pub const calling = struct {
    const Order = struct { id: u64 };
    const Args = struct { shop: []const u8, drink: []const u8 };
    const Flags = struct { token: []const u8, debug_http: bool, dry_run: bool, cups: u8 };

    pub fn orderOf(ctx: *cli.Context, flags: Flags, args: Args) !Order {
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
        return order;
    }

    fn show(data: []const u8) !void {
        std.log.info("{s}", .{data});
    }

    pub fn streamed(ctx: *cli.Context, api: *sys.http.Client, question: sys.http.Body) !void {
        var events = try api.events(ctx.arena, .{ .method = .POST, .path = "/chat", .body = question }, .{});
        defer events.deinit();
        while (try events.next()) |event| try show(event.data);
    }

    pub fn configure(ctx: *cli.Context, client: *sys.http.Client) !void {
        client.timeout = .fromSeconds(10);
        if (ctx.environ.get("ACME_TOKEN")) |token|
            client.auth = try ctx.arena.dupe(sys.http.Client.Auth, &.{.{ .token = token }});
    }
};

pub const updating = struct {
    const version = "1.2.0";
    const brew = cli.command(.{ .name = "brew" });
    const app: cli.App = .{ .root = &brew, .version = version };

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
};

pub const completing = struct {
    const Flags = struct { formula: []const u8 = "" };
    pub const flags = cli.flags(Flags, field.none, .{ .fields = .{
        .formula = .{ .complete = .from(completeFormula) },
    } });

    fn listFormulae(_: *cli.Context) ![]const u8 {
        return "latte\n";
    }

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
};

pub fn rotating(io: std.Io, state_dir: std.Io.Dir) !void {
    var buffer: [4096]u8 = undefined; // longer than the longest line
    var file = try sys.RotatingFile.open(io, state_dir, "app.log", &buffer, .{
        .max_bytes = 10 << 20,
        .every = .fromSeconds(24 * 60 * 60), // and at the first record of each day (UTC)
        .keep = 7,
    });
    defer file.close();
    const logger: sys.log.Logger = .{ .writer = &file.interface, .clock = .{ .io = io } };
    logger.info("started", .{});
}

pub const telemetry = struct {
    const Allocator = std.mem.Allocator;
    const Environ = std.process.Environ;

    fn compile(path: []const u8) !void {
        if (path.len == 0) return error.FileNotFound;
    }

    pub fn traces(
        io: std.Io,
        gpa: Allocator,
        arena: Allocator,
        environ: *const Environ.Map,
        files: []const []const u8,
        log_file: *sys.RotatingFile,
    ) !void {
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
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

        const file = log_file;
        var logs: sys.otlp.Exporter = .init(gpa, try .fromEnviron(arena, environ, .logs, "my-app"));
        defer logs.deinit();
        var sink: sys.otlp.LogSink = .init(&logs, io, span.context); // null: of no span
        defer sink.deinit();
        sink.next = &file.interface; // and in a file too, if wanted
        const logger: sys.log.Logger = .{ .writer = &sink.interface, .format = .json };
        logger.warn("slow", .{ .ms = 512 });
        logs.flush(&client, .fromSeconds(5)) catch {};
    }
};

pub fn repl(app: cli.App, env: cli.App.Environment, path: []const u8) u8 {
    const status = cli.repl.run(app, env, .{ .prompt = "app> ", .history_path = path });
    return status;
}

pub const layered = struct {
    const Settings = struct { port: u16 = 80 };
    const app = cfg.settings(Settings, field.none, .{});

    pub fn load(config: *cfg.Config, environ: *const std.process.Environ.Map) !Settings {
        var diag: cfg.Diagnostic = .{};
        config.useEnv(environ);
        try config.useEnvPrefix("APP"); // APP_SERVER_PORT=9000 sets server.port
        const settings = try config.decode(app, .{}, &diag);
        return settings;
    }

    pub fn ini(config: *cfg.Config) void {
        config.useIni(.{ .repeated = .list });
        config.useCaseInsensitiveKeys(); // before loading the INI files
    }
};

pub const snake_case = struct {
    const Flags = struct { rerun: bool = false };
    pub const all = flags;

    const flags = cli.flags(Flags, field.none, .{ .naming = .preserve, .fields = .{
        .rerun = .{ .aliases = &.{"nocache_test_results"} },
    } });
};

const root = cli.command(.{ .name = "app", .subcommands = .{
    cli.command(.{ .name = "serve", .run = serve }),
} });

fn serve(ctx: *cli.Context) !void {
    try ctx.out.print("listening on {s}\n", .{ctx.environ.get("PORT").?});
}

pub fn terminalTests(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    termancy: *std.Build.Dependency,
    test_step: *std.Build.Step,
) void {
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
}

test "serve uses PORT" {
    const app: cli.App = .{ .root = &root };
    const result = try cli.testing.run(app, &.{"serve"}, .{
        .env = &.{.{ "PORT", "9" }},
    });
    defer result.deinit();
    try result.expect(0, "listening on 9\n", "");
}

const Counter = struct {
    count: u32 = 0,

    pub fn update(m: *Counter, msg: tui.Msg) tui.Cmd {
        if (msg == .key and msg.key.matches("up")) m.count += 1;
        return .none;
    }

    pub fn view(m: *const Counter, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("count: {d}\n", .{m.count});
    }
};

test "a screen" {
    var driver: tui.testing.Driver(Counter) = try .init(std.testing.allocator, .{}, .{});
    defer driver.deinit();
    try driver.press("up");
    const shown = try driver.screenText(std.testing.allocator);
    defer std.testing.allocator.free(shown);
    try std.testing.expect(std.mem.indexOf(u8, shown, "count: 1") != null);
}

pub const keeping_data = struct {
    const AddArgs = struct { text: []const u8 };
    pub const command = cli.command(.{ .name = "add", .args = AddArgs, .run = add });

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
};

pub const shipping = struct {
    const version = "1.2.0";
    pub const command = cli.command(.{ .name = "update", .confirm = true, .run = update });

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
};

const components = @import("components");
const Split = components.Split;
const List = components.List;
const Viewport = components.Viewport;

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

test "a list with a preview" {
    var driver: tui.testing.Driver(Files) = try .init(
        std.testing.allocator,
        .init(&.{ "a.txt", "b.txt" }, &.{ "first", "second" }),
        .{},
    );
    defer driver.deinit();
    try driver.expectFrameContains("first");
    try driver.press("down");
    try driver.expectFrameContains("second");
    try driver.press("tab");
    try driver.press("up"); // for the preview now
    try driver.expectFrameContains("second");
}

const Confirm = components.Confirm;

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

const keys_by_tab = struct {
    const Tabs = @import("components").Tabs;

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
};

test "keys that differ from tab to tab" {
    var d: tui.testing.Driver(keys_by_tab.App) = try .init(std.testing.allocator, .{}, .{});
    defer d.deinit();
    try d.expectFrameContains("r refresh • q quit");
    try d.press("d"); // not a key of this tab
    try d.press("tab");
    try d.expectFrameContains("d delete • q quit");
    try d.press("d");
    try std.testing.expectEqual(1, d.model().removed);
    try d.press("q");
    try std.testing.expect(d.done());
}

test "a question over the screen" {
    var driver: tui.testing.Driver(Trash) = try .init(std.testing.allocator, .{}, .{
        .program = .{ .alt_screen = true, .size = .{ .width = 40, .height = 12 } },
    });
    defer driver.deinit();
    try driver.press("down");
    try driver.press("d");
    try driver.expectFrameContains("Delete it?");
    try driver.expectFrameContains("old.txt"); // still there, under it
    try driver.press("up"); // for the question, not the list
    try driver.press("esc");
    try std.testing.expectEqual(null, driver.model().deleted);
    try driver.press("d");
    try driver.press("y");
    try std.testing.expectEqual(1, driver.model().deleted);
    try std.testing.expect(!driver.done());
}

test "keeping data between runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const app: cli.App = .{ .root = &comptime cli.command(.{
        .name = "notes",
        .subcommands = .{keeping_data.command},
    }) };
    const env: []const [2][]const u8 = &.{
        .{ "HOME", dir },        .{ "XDG_DATA_HOME", dir }, .{ "XDG_RUNTIME_DIR", dir },
        .{ "USERPROFILE", dir }, .{ "LOCALAPPDATA", dir },
    };
    for ([_][]const u8{ "one", "two" }) |text| {
        const r = try cli.testing.run(app, &.{ "add", text }, .{ .env = env });
        defer r.deinit();
        errdefer std.debug.print("{s}\n", .{r.err});
        try std.testing.expectEqual(0, r.status);
    }
}

test {
    inline for (.{
        @This(),  logging_in, calling, updating, completing, telemetry, layered, snake_case,
        shipping, Files,
    }) |T| std.testing.refAllDecls(T);
}
