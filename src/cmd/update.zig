//! `termancy update`: replaces the running termancy with the latest GitHub release of
//! 93ams/termancy, verified against its published SHA-256 checksum and release signature.

const std = @import("std");
const builtin = @import("builtin");
const cfg = @import("cfg");
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");
const live = @import("term").live;
const version = @import("../main.zig").version;
const proxies = @import("proxy.zig");

const update = sys.update;

/// Which releases to update to: `stable` ignores pre-releases, `beta` takes the newest of
/// either.
pub const Channel = enum { stable, beta };

const UpdateFlags = struct {
    check: bool = false,
    channel: ?Channel = null,
    force: bool = false,
};
const update_flags = cli.flags(UpdateFlags, field.Set(.{field.Spec(UpdateFlags){ .fields = .{
    .check = .{ .help = "Only report whether a newer release exists" },
    .channel = .{ .help = "stable, or beta for pre-releases too (default: update.channel " ++
        "in termancy's config.toml, else stable)" },
    .force = .{ .help = "Replace termancy even where a package manager installed it" },
} }}), .{ .fields = .{
    .channel = .{ .env = "TERMANCY_CHANNEL" },
} });

pub const command = cli.command(.{
    .name = "update",
    .summary = "Update termancy to its latest release",
    .description =
    \\Look up the latest release of 93ams/termancy on GitHub and, when it is newer than this
    \\termancy, download the archive for this OS and architecture (.tar.gz; .zip on Windows),
    \\check it against the release's SHA-256 checksum and Ed25519 signature, unpack termancy
    \\from it, and replace the running executable (keeping a rollback copy until the new
    \\one has run `--version`). When the release has a signed patch from this version, that
    \\is downloaded instead and applied to this termancy, the result checked against the
    \\release's checksums; if any of that fails, the archive is downloaded after all.
    \\
    \\The stable channel ignores pre-releases; --channel beta (or TERMANCY_CHANNEL=beta, or
    \\update.channel = "beta" in termancy's config.toml, see termancy dirs) takes them too.
    \\Drafts are always ignored.
    \\
    \\A termancy that a package manager installed (dpkg, rpm, pacman, apk, Homebrew, Nix, Snap,
    \\or Scoop) is not replaced: the command that updates it there is named instead. --force
    \\replaces it all the same; the package manager's next upgrade puts its own back.
    \\
    \\Without --yes, asks for confirmation on the terminal; without one (or under CI) it
    \\refuses instead, before any network access, so a script never waits on a prompt.
    \\-v logs the URLs, the archive chosen, and the checks made. HTTPS_PROXY and NO_PROXY are
    \\honored, as curl does.
    \\
    \\At a terminal, termancy says after any command when a newer release is out, from a
    \\lookup made at most once a day while a command runs (a quick command waits for
    \\it at most half a second). update.notice = false in config.toml, or
    \\TERMANCY_NO_UPDATE_NOTICE=1 or NO_UPDATE_NOTIFIER=1, turns that off; CI never sees it.
    ,
    .flags = update_flags,
    .confirm = true,
    .logging = true,
    .exit_statuses = &.{
        .{ .code = 0, .meaning = "Up to date, or updated (with --check: a newer release " ++
            "was found)" },
        .{ .code = 1, .meaning = "The lookup, download, verification, or install failed, " ++
            "the update was not confirmed, or a package manager owns termancy" },
        .{ .code = 78, .meaning = "termancy's config file cannot be read, or its " ++
            "update.channel is not stable or beta" },
    },
    .examples =
    \\termancy update --check
    \\termancy update --yes
    \\termancy update --channel beta
    ,
    .run = run,
});

/// Where termancy's releases are published.
pub const source: update.Source = .{ .owner = "93ams", .repo = "termancy" };

/// The public half of the release key (`termancy release keygen`). Every archive must
/// carry a valid `<archive>.sig` made with its secret half, the TERMANCY_SIGNING_KEY secret.
const public_key = "Km3RAUtsq/6Nw0K18QyRO/69uUdhz4ezAf3SmC0PPhU=";

/// How long the release lookup may take, connection to last byte.
const timeout: std.Io.Duration = .fromSeconds(60);

/// How long each download (archive, checksum, signature) may take, connection to last
/// byte: enough for a large archive over a slow link (100 MB at 60 KB/s).
const download_timeout: std.Io.Duration = .fromSeconds(30 * 60);

/// The executable to replace: `path`, relative to `dir`.
const Destination = struct { dir: std.Io.Dir, path: []const u8 };

fn run(ctx: *cli.Context, flags: UpdateFlags) !void {
    if (!flags.check and !flags.force) try leavePackaged(ctx, try runningExecutable(ctx));
    // Without a terminal, refused (or, with --yes, allowed) before any network access; the
    // question is never asked there.
    if (!flags.check and !ctx.interactive) try ctx.confirm("", .{});
    var proxy: sys.Proxy = undefined;
    try proxies.init(ctx, &proxy);
    defer proxy.deinit();
    var client: std.http.Client = .{ .allocator = ctx.gpa, .io = proxy.io() };
    defer client.deinit();
    errdefer proxies.explain(ctx, &proxy);
    var lookup: update.HttpTransport = .{
        .client = &client,
        .timeout = timeout,
        .user_agent = "termancy/" ++ version,
    };
    var download = lookup;
    download.timeout = download_timeout;
    var options = defaultOptions();
    const channel = try channelOf(ctx, flags);
    options.allow_prerelease = channel == .beta;
    options.replace_packaged = true; // Asked above, before the network.
    ctx.log(.info, "{t} channel", .{channel});
    try runWith(ctx, flags, .{
        .lookup = lookup.transport(),
        .download = download.transport(),
    }, options, null);
}

/// `--channel` (or `$TERMANCY_CHANNEL`), else `update.channel` from termancy's config file
/// (`$TERMANCY_CONFIG`, else config.toml in its configuration directory), else stable.
fn channelOf(ctx: *cli.Context, flags: UpdateFlags) !Channel {
    if (flags.channel) |channel| return channel;
    var config: cfg.Config = .init(ctx.gpa);
    defer config.deinit();
    config.useEnv(ctx.environ);
    var diag: cfg.Diagnostic = .{};
    const options: cfg.Config.AppFileOptions = .{ .env = "TERMANCY_CONFIG" };
    const file = config.loadAppFile(ctx.io, "termancy", options, &diag) catch |err| switch (err) {
        error.NoConfigDir => return .stable,
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.configError("cannot read termancy's configuration: {t}", .{err}),
    };
    if (!file.found) return .stable;
    const text = config.getString("update.channel") catch
        return ctx.configError("{s}: update.channel must be a string", .{file.path});
    const name = text orelse return .stable;
    return std.meta.stringToEnum(Channel, name) orelse
        ctx.configError("{s}: update.channel is \"{s}\"; expected stable or beta", .{
            file.path, name,
        });
}

/// The update options for this build of termancy, without an install check.
fn defaultOptions() update.Options {
    return .{
        .source = source,
        .current = comptime sys.Version.parse(version) catch unreachable,
        // Releases publish archives: termancy-<os>-<cpu>.tar.gz, and .zip for Windows.
        .naming = .{ .suffix = if (builtin.os.tag == .windows) ".zip" else ".tar.gz" },
        .executable_name = "termancy",
        .public_key = comptime decodeKey(public_key),
    };
}

fn decodeKey(comptime text: []const u8) [std.crypto.sign.Ed25519.PublicKey.encoded_length]u8 {
    var key: [std.crypto.sign.Ed25519.PublicKey.encoded_length]u8 = undefined;
    std.base64.standard.Decoder.decode(&key, text) catch unreachable;
    return key;
}

/// The transports `runWith` fetches through: the release lookup is small and quick, the
/// downloads may be large and slow.
const Transports = struct { lookup: update.Transport, download: update.Transport };

/// Checks for an update through `transports` and, unless `flags.check`, installs it at
/// `destination` (null: the running executable, which must then pass `runsVersion`).
fn runWith(
    ctx: *cli.Context,
    flags: UpdateFlags,
    transports: Transports,
    options: update.Options,
    destination: ?Destination,
) !void {
    var watched: Watched = .{ .inner = transports.lookup, .ctx = ctx };
    const signed = options.public_key != null;
    var phases = [_]live.Steps.Step{
        .{ .name = "look up the latest release" },
        .{ .name = "download" },
        .{ .name = if (signed) "verify the checksum and signature" else "verify the checksum" },
        .{ .name = "install" },
    };
    var lookup: Progress = try .init(ctx, phases[0..1]);
    try lookup.advance(0, .running);
    const found = update.check(ctx.arena, watched.transport(), options) catch |err| {
        try lookup.end(0, .failed);
        return checkFailed(ctx, err);
    };
    try lookup.end(0, .done);
    const plan = switch (found) {
        .up_to_date => |current| return ctx.out.print("termancy {f} is up to date\n", .{current}),
        .available => |plan| plan,
    };
    ctx.log(.info, "latest release {s}: {s}, checksum in {s}, signature {s}", .{
        plan.tag,
        plan.binary.name,
        plan.checksum.name,
        if (plan.signature) |sig| sig.name else "none",
    });
    try ctx.out.print("termancy {f} is available (this is {f})\n", .{ plan.latest, plan.current });
    if (flags.check) return;
    const target = destination orelse try runningExecutable(ctx);
    var accept: Accept = .{ .gpa = ctx.gpa, .expected = plan.latest };
    var opts = options;
    if (destination == null) opts.install.accept = .{ .context = &accept, .run = runsVersion };
    try ctx.out.flush(); // The question follows the line above.
    try ctx.confirm("Replace {s} with termancy {f}?", .{ target.path, plan.latest });
    ctx.log(.info, "replacing {s}", .{target.path});
    update.removeLeftovers(ctx.io, target.dir, target.path) catch {};
    const archive_step = try std.fmt.allocPrint(ctx.arena, "download {s}", .{plan.binary.name});
    phases[1].name = if (plan.patch) |patch|
        try std.fmt.allocPrint(ctx.arena, "download {s}", .{patch.name})
    else
        archive_step;
    var progress: Progress = try .init(ctx, phases[1..]);
    watched.inner = transports.download;
    watched.progress = &progress;
    watched.archive = plan.binary.url;
    watched.archive_step = archive_step;
    watched.patch = if (plan.patch) |patch| patch.url else "";
    try progress.advance(0, .running);
    const fetch = watched.transport();
    const dir = target.dir;
    const applied = update.apply(ctx.gpa, ctx.io, fetch, plan, opts, dir, target.path) catch |err| {
        try progress.end(failedStep(err, progress.at), .failed);
        return applyFailed(ctx, plan, err);
    };
    try progress.end(2, .done);
    const used = if (applied.by == .patch) plan.patch.?.name else plan.binary.name;
    if (applied.patch_failed) |err| {
        ctx.log(.info, "{s} not used ({t}); downloaded {s}", .{ plan.patch.?.name, err, used });
    }
    if (signed) ctx.log(.info, "{s}: checksum and Ed25519 signature verified", .{used});
    try ctx.out.print("updated {s} to termancy {f}\n", .{ target.path, plan.latest });
}

/// The step of `apply` that `err` failed: download (0), verify (1), or install (2). A
/// failed request fails the step `running`; a check fails after its download.
fn failedStep(err: update.ApplyError, running: usize) usize {
    return switch (err) {
        error.NotFound, error.FetchFailed, error.Timeout, error.TooLarge => running,
        error.SizeMismatch => 0,
        error.ChecksumMissing,
        error.ChecksumMismatch,
        error.SignatureMissing,
        error.SignatureInvalid,
        error.InvalidPublicKey,
        => 1,
        else => 2,
    };
}

/// Steps on standard error (`ctx.live`): redrawn in place at a terminal, else a line per
/// finished step; nothing with `-q`.
const Progress = struct {
    ctx: *cli.Context,
    steps: *live.Steps,
    display: live.Live,
    /// The step running now.
    at: usize = 0,

    fn init(ctx: *cli.Context, phases: []live.Steps.Step) !Progress {
        const steps = try ctx.arena.create(live.Steps);
        steps.* = .{ .items = phases };
        const items = try ctx.arena.dupe(live.Item, &.{.{ .steps = steps }});
        var display = ctx.live(items);
        // `-v -v` logs each request, which must not land on a line redrawn in place.
        if (ctx.logs(.debug)) display.animate = false;
        return .{ .ctx = ctx, .steps = steps, .display = display };
    }

    /// Moves step `i` to `state`, the steps before it done and those after it pending; a
    /// running step shows only where lines are redrawn in place.
    fn advance(p: *Progress, i: usize, state: live.Steps.State) !void {
        for (p.steps.items[0..i]) |*step| step.state = .done;
        for (p.steps.items[i + 1 ..]) |*step| step.state = .pending;
        p.steps.items[i].state = state;
        if (state == .running) p.at = i;
        if (state != .running or p.display.animate) try p.display.draw(now(p.ctx));
    }

    /// `advance`, then leaves the steps drawn as they are.
    fn end(p: *Progress, i: usize, state: live.Steps.State) !void {
        try p.advance(i, state);
        try p.display.finish(now(p.ctx));
    }

    fn now(ctx: *cli.Context) std.Io.Timestamp {
        return .now(ctx.io, .awake);
    }
};

/// A transport that logs each request (`-v -v`) and moves `progress` between the download
/// (the patch or the archive) and the checks (anything else). The archive after a patch
/// means the patch was not used: the download step is then named after the archive.
const Watched = struct {
    inner: update.Transport,
    ctx: *cli.Context,
    progress: ?*Progress = null,
    archive: []const u8 = "",
    archive_step: []const u8 = "",
    patch: []const u8 = "",

    fn transport(w: *Watched) update.Transport {
        return .{ .context = w, .getFn = get };
    }

    fn get(
        context: *anyopaque,
        gpa: std.mem.Allocator,
        url: []const u8,
        limit: usize,
    ) update.Transport.Error![]u8 {
        const w: *Watched = @ptrCast(@alignCast(context));
        w.ctx.log(.debug, "GET {s}", .{url});
        if (w.progress) |p| {
            const archive = std.mem.eql(u8, url, w.archive);
            if (archive) p.steps.items[0].name = w.archive_step;
            const download = archive or std.mem.eql(u8, url, w.patch);
            if (download and p.at != 0) p.advance(0, .running) catch {};
            if (!download and p.at == 0) p.advance(1, .running) catch {};
        }
        return w.inner.get(gpa, url, limit);
    }
};

fn runningExecutable(ctx: *cli.Context) !Destination {
    const path = sys.exe.pathAlloc(ctx.io, ctx.arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return ctx.fail("cannot find the running executable: {t}", .{e}),
    };
    return .{ .dir = .cwd(), .path = path };
}

/// Fails, naming the package and what updates it, when a package manager owns `target`.
fn leavePackaged(ctx: *cli.Context, target: Destination) !void {
    const found = sys.package_owner.find(ctx.arena, ctx.io, target.dir, target.path, .thorough);
    const known = found catch |err| return switch (err) {
        error.OwnerUnknown => ctx.fail("cannot tell whether a package manager installed {s}; " ++
            "if none did, give --force", .{target.path}),
        else => |e| e,
    };
    const owner = known orelse return;
    return ctx.fail("{s} belongs to the {s} package {s}, and is left alone; " ++
        "update it with: {s}\n(--force replaces it all the same)", .{
        target.path, owner.manager.displayName(), owner.package, owner.command,
    });
}

/// What `runsVersion` needs: the release's version, which the new termancy must report.
const Accept = struct { gpa: std.mem.Allocator, expected: sys.Version };

/// The install check: the new executable must run `--version` successfully and report the
/// release's version, so an older signed archive published under a newer tag (the signature
/// covers the bytes, not the tag) is not installed as a downgrade.
fn runsVersion(
    context: ?*anyopaque,
    io: std.Io,
    dir: std.Io.Dir,
    exe_path: []const u8,
) error{Rejected}!void {
    const accept: *const Accept = @ptrCast(@alignCast(context.?));
    const gpa = accept.gpa;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = dir.realPathFile(io, exe_path, &path_buffer) catch return error.Rejected;
    // A virus scanner may look at it first.
    const result = sys.process.capture(gpa, io, &.{ path_buffer[0..len], "--version" }, .{
        .timeout = .fromSeconds(60),
    }) catch return error.Rejected;
    defer result.deinit(gpa);
    if (!result.success() or !reports(result.stdout, accept.expected)) return error.Rejected;
}

/// Whether `stdout` of `termancy --version` names `expected`: `termancy <version>`, then a space,
/// a line end, or nothing.
fn reports(stdout: []const u8, expected: sys.Version) bool {
    var buffer: [128]u8 = undefined;
    const want = std.fmt.bufPrint(&buffer, "termancy {f}", .{expected}) catch return false;
    if (!std.mem.startsWith(u8, stdout, want)) return false;
    const rest = stdout[want.len..];
    return rest.len == 0 or rest[0] == ' ' or rest[0] == '\n' or rest[0] == '\r';
}

test reports {
    const v = try sys.Version.parse("1.2.0");
    try testing.expect(reports("termancy 1.2.0\n", v));
    try testing.expect(reports("termancy 1.2.0 (abc1234, 2026-10-17)\n", v));
    try testing.expect(!reports("termancy 1.1.0\n", v)); // An older release, re-tagged.
    try testing.expect(!reports("termancy 1.2.0-rc.1\n", v));
    try testing.expect(!reports("termancy 1.2.01\n", v));
    try testing.expect(!reports("other 1.2.0\n", v));
}

const repo = source.owner ++ "/" ++ source.repo;
const target_name = @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.cpu.arch);

/// Failures as `checkFailed` and `applyFailed` report them.
const Reported = cli.Context.Failure || std.mem.Allocator.Error;

fn checkFailed(ctx: *cli.Context, err: update.CheckError) Reported {
    return switch (err) {
        error.NotFound => ctx.fail("no release of " ++ repo ++ " found: none is published " ++
            "yet (GitHub answered 404 Not Found)", .{}),
        error.FetchFailed => ctx.fail("cannot look up the latest release of " ++ repo ++
            ": connection or HTTP error", .{}),
        error.Timeout => ctx.fail("timed out looking up the latest release of " ++ repo, .{}),
        error.TooLarge => ctx.fail("the latest release of " ++ repo ++
            " is too large to read", .{}),
        error.InvalidRelease => ctx.fail("the latest release of " ++ repo ++
            " could not be read", .{}),
        error.InvalidVersion => ctx.fail("the latest release of " ++ repo ++
            " is not tagged with a semantic version", .{}),
        error.NoMatchingAsset => ctx.fail("the latest release of " ++ repo ++
            " has no build for " ++ target_name, .{}),
        error.AmbiguousAsset => ctx.fail("the latest release of " ++ repo ++
            " has more than one build for " ++ target_name, .{}),
        error.ChecksumMissing => ctx.fail("the latest release of " ++ repo ++
            " publishes no checksum; not installing it", .{}),
        error.InvalidSource => unreachable, // `source` is a valid constant.
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn applyFailed(ctx: *cli.Context, plan: update.Plan, err: update.ApplyError) Reported {
    const name = plan.binary.name;
    return switch (err) {
        error.NotFound, error.FetchFailed => ctx.fail("cannot download {s}", .{name}),
        error.Timeout => ctx.fail("timed out downloading {s}", .{name}),
        error.TooLarge, error.SizeMismatch => ctx.fail("{s}: unexpected size; not installed", .{
            name,
        }),
        error.ChecksumMissing => ctx.fail("the checksum file does not list {s}; not installed", .{
            name,
        }),
        error.ChecksumMismatch => ctx.fail("{s} does not match its checksum; not installed", .{
            name,
        }),
        error.SignatureMissing,
        error.SignatureInvalid,
        error.InvalidPublicKey,
        => ctx.fail("{s}: bad signature; not installed", .{name}),
        error.ArchiveInvalid => ctx.fail("cannot unpack {s}; not installed", .{name}),
        error.ExecutableMissing => ctx.fail("{s} holds no termancy executable; not installed", .{
            name,
        }),
        error.PackageManaged, error.OwnerUnknown => unreachable, // `replace_packaged`
        error.Rejected => ctx.fail("the new termancy does not run as termancy {f}; the old one " ++
            "was restored", .{plan.latest}),
        error.RollbackFailed => ctx.fail("the update failed and so did restoring the old " ++
            "executable; it is left next to the new one, with .old appended", .{}),
        error.NameTooLong,
        error.StageFailed,
        error.BackupFailed,
        error.SwapFailed,
        => |e| ctx.fail("cannot install the update: {t}; nothing was changed", .{e}),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The line after a command at a terminal, "termancy 1.3.0 is available (this is 1.2.0);
/// run `termancy update`", from a lookup made at most once a day while a command runs
/// (`sys.update_notice`). Off with `update.notice = false` in termancy's config.toml,
/// `TERMANCY_NO_UPDATE_NOTICE`, `NO_UPDATE_NOTIFIER`, or under CI; `update.channel` (and
/// `TERMANCY_CHANNEL`) says whether pre-releases count. `main` starts and finishes it.
pub const Notice = struct {
    proxy: sys.Proxy = undefined,
    client: std.http.Client = undefined,
    http: update.HttpTransport = undefined,
    inner: sys.update_notice.Notice = undefined,
    started: bool = false,

    pub fn start(n: *Notice, init: std.process.Init) void {
        n.* = .{};
        const io = init.io;
        const interactive = std.Io.File.stderr().isTty(io) catch false;
        // The cheap checks first: nothing else runs off a terminal, so scripts and tests
        // never read the config or the cache for it.
        if (!sys.update_notice.enabled(init.environ_map, "termancy", interactive)) return;
        const args = init.minimal.args.toSlice(init.arena.allocator()) catch return;
        if (args.len > 1 and std.mem.eql(u8, args[1], "update")) return;
        const channel = noticeChannel(io, init.gpa, init.environ_map) orelse return;
        // A proxy that cannot be used is reported by the commands that need the network.
        n.proxy.init(init.gpa, io, init.environ_map) catch return;
        n.client = .{ .allocator = init.gpa, .io = n.proxy.io() };
        n.http = .{
            .client = &n.client,
            .timeout = timeout,
            .user_agent = "termancy/" ++ version,
        };
        n.inner.start(io, init.gpa, init.environ_map, interactive, n.http.transport(), .{
            .app = "termancy",
            .current = comptime sys.Version.parse(version) catch unreachable,
            .source = source,
            .allow_prerelease = channel == .beta,
            .command = "termancy update",
        });
        n.started = true;
    }

    pub fn finish(n: *Notice, io: std.Io) void {
        if (!n.started) return;
        var buffer: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &buffer);
        n.inner.finish(&stderr.interface);
        n.client.deinit();
        n.proxy.deinit();
        n.started = false;
    }
};

/// The channel for the notice, or null when termancy's config turns it off. A config that
/// cannot be read leaves the notice on, on the stable channel: the command itself reports
/// the config's errors.
fn noticeChannel(
    io: std.Io,
    gpa: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) ?Channel {
    var config: cfg.Config = .init(gpa);
    defer config.deinit();
    config.useEnv(environ);
    const env_channel: ?Channel = if (environ.get("TERMANCY_CHANNEL")) |name|
        std.meta.stringToEnum(Channel, name)
    else
        null;
    const options: cfg.Config.AppFileOptions = .{ .env = "TERMANCY_CONFIG" };
    var diag: cfg.Diagnostic = .{};
    const file = config.loadAppFile(io, "termancy", options, &diag) catch
        return env_channel orelse .stable;
    if (!file.found) return env_channel orelse .stable;
    if ((config.getBool("update.notice") catch null) == false) return null;
    if (env_channel) |channel| return channel;
    const name = (config.getString("update.channel") catch null) orelse return .stable;
    return std.meta.stringToEnum(Channel, name) orelse .stable;
}

// Tests: the whole flow over an in-memory transport, so nothing touches the network.

const testing = std.testing;

/// URL-to-body routes; any other URL is answered 404.
const MemoryTransport = struct {
    routes: []const [2][]const u8,
    requests: usize = 0,

    fn transport(memory: *MemoryTransport) update.Transport {
        return .{ .context = memory, .getFn = get };
    }

    fn both(memory: *MemoryTransport) Transports {
        return .{ .lookup = memory.transport(), .download = memory.transport() };
    }

    fn get(
        context: *anyopaque,
        gpa: std.mem.Allocator,
        url: []const u8,
        limit: usize,
    ) update.Transport.Error![]u8 {
        const memory: *MemoryTransport = @ptrCast(@alignCast(context));
        memory.requests += 1;
        for (memory.routes) |route| {
            if (!std.mem.eql(u8, route[0], url)) continue;
            if (route[1].len > limit) return error.TooLarge;
            return gpa.dupe(u8, route[1]);
        }
        return error.NotFound;
    }
};

const latest_url = "https://api.github.com/repos/93ams/termancy/releases/latest";
/// The tests publish a `.tar.gz` on every OS, so one archive builder serves them all.
const asset_name = "termancy-" ++ target_name ++ ".tar.gz";
const new_binary = "new termancy";

fn testOptions() update.Options {
    var options = defaultOptions();
    options.naming.suffix = ".tar.gz";
    options.public_key = null;
    return options;
}

/// A `.tar.gz` holding `termancy`, stored without compression, in `arena`.
fn testArchive(arena: std.mem.Allocator) ![]const u8 {
    var tar_bytes: std.Io.Writer.Allocating = .init(arena);
    var tar: std.tar.Writer = .{ .underlying_writer = &tar_bytes.writer };
    try tar.writeFileBytes("termancy", new_binary, .{ .mode = 0o755 });
    try tar_bytes.writer.splatByteAll(0, 1024); // The end-of-archive marker.
    var out: std.Io.Writer.Allocating = .init(arena);
    const buffer = try arena.alloc(u8, std.compress.flate.max_window_len);
    var gzip: std.compress.flate.Compress.Raw = try .init(&out.writer, buffer, .gzip);
    try gzip.writer.writeAll(tar_bytes.written());
    try gzip.finish();
    return out.written();
}

fn releaseJson(comptime tag: []const u8) []const u8 {
    return "{\"tag_name\": \"" ++ tag ++ "\", \"assets\": [" ++
        "{\"name\": \"" ++ asset_name ++ "\", " ++
        "\"browser_download_url\": \"https://dl/" ++ asset_name ++ "\"}, " ++
        "{\"name\": \"SHA256SUMS\", \"browser_download_url\": \"https://dl/SHA256SUMS\"}]}";
}

/// A `cli.Context` writing to memory, for calling `runWith` directly.
const TestContext = struct {
    arena: std.heap.ArenaAllocator,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    environ: std.process.Environ.Map,
    ctx: cli.Context,

    fn init(t: *TestContext) void {
        t.arena = .init(testing.allocator);
        t.out = .init(testing.allocator);
        t.err = .init(testing.allocator);
        t.environ = .init(testing.allocator);
        t.ctx = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .arena = t.arena.allocator(),
            .environ = &t.environ,
            .out = &t.out.writer,
            .err = &t.err.writer,
            .args = &.{},
            .path = &.{&command},
            .occurrences = &.{},
            .app_name = "termancy",
        };
    }

    fn deinit(t: *TestContext) void {
        t.environ.deinit();
        t.err.deinit();
        t.out.deinit();
        t.arena.deinit();
    }
};

test "no release published: a clear message, status 1" {
    var t: TestContext = undefined;
    t.init();
    defer t.deinit();
    var memory: MemoryTransport = .{ .routes = &.{} };
    const result = runWith(&t.ctx, .{ .check = true }, memory.both(), testOptions(), null);
    try testing.expectError(error.CommandFailed, result);
    const expected = "✗ look up the latest release\ntermancy: no release of 93ams/termancy found: " ++
        "none is published yet (GitHub answered 404 Not Found)\n";
    try testing.expectEqualStrings(expected, t.err.written());
}

test "up to date" {
    var t: TestContext = undefined;
    t.init();
    defer t.deinit();
    var memory: MemoryTransport = .{ .routes = &.{.{ latest_url, releaseJson("v" ++ version) }} };
    try runWith(&t.ctx, .{}, memory.both(), testOptions(), null);
    try testing.expectEqualStrings("termancy " ++ version ++ " is up to date\n", t.out.written());
}

test "--check reports a newer release and downloads nothing" {
    var t: TestContext = undefined;
    t.init();
    defer t.deinit();
    var memory: MemoryTransport = .{ .routes = &.{.{ latest_url, releaseJson("v99.0.0") }} };
    t.ctx.log_level = .debug; // As -v -v sets it.
    try runWith(&t.ctx, .{ .check = true }, memory.both(), testOptions(), null);
    try testing.expectEqualStrings(
        "termancy 99.0.0 is available (this is " ++ version ++ ")\n",
        t.out.written(),
    );
    try testing.expectEqual(1, memory.requests);
    try testing.expectEqualStrings("termancy: debug: GET " ++ latest_url ++ "\n" ++
        "✓ look up the latest release\n" ++
        "termancy: info: latest release v99.0.0: " ++ asset_name ++ ", checksum in SHA256SUMS, " ++
        "signature none\n", t.err.written());
}

test "--yes downloads, verifies, and installs" {
    var t: TestContext = undefined;
    t.init();
    defer t.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try testArchive(t.ctx.arena);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    const sums = std.fmt.bytesToHex(digest, .lower) ++ "  " ++ asset_name ++ "\n";
    // The lookup and the downloads go through transports of their own (timeouts apart).
    var lookup: MemoryTransport = .{ .routes = &.{.{ latest_url, releaseJson("v99.0.0") }} };
    const downloads = [_][2][]const u8{
        .{ "https://dl/" ++ asset_name, archive },
        .{ "https://dl/SHA256SUMS", sums },
    };
    var download: MemoryTransport = .{ .routes = &downloads };
    const destination: Destination = .{ .dir = tmp.dir, .path = "termancy" };
    t.ctx.yes = true;
    const transports: Transports = .{
        .lookup = lookup.transport(),
        .download = download.transport(),
    };
    try runWith(&t.ctx, .{}, transports, testOptions(), destination);
    try testing.expectEqual(1, lookup.requests);
    try testing.expectEqual(2, download.requests);
    try testing.expectEqualStrings(
        "termancy 99.0.0 is available (this is " ++ version ++ ")\nupdated termancy to termancy 99.0.0\n",
        t.out.written(),
    );
    try testing.expectEqualStrings("✓ look up the latest release\n✓ download " ++ asset_name ++
        "\n✓ verify the checksum\n✓ install\n", t.err.written());
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(
        new_binary,
        try tmp.dir.readFile(testing.io, "termancy", &buffer),
    );
}

test "a corrupted download is not installed" {
    var t: TestContext = undefined;
    t.init();
    defer t.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const zeros: [64]u8 = @splat('0');
    const sums = zeros ++ "  " ++ asset_name ++ "\n";
    const routes = [_][2][]const u8{
        .{ latest_url, releaseJson("v99.0.0") },
        .{ "https://dl/" ++ asset_name, new_binary },
        .{ "https://dl/SHA256SUMS", sums },
    };
    var memory: MemoryTransport = .{ .routes = &routes };
    const destination: Destination = .{ .dir = tmp.dir, .path = "termancy" };
    const options = testOptions();
    t.ctx.yes = true;
    const result = runWith(&t.ctx, .{}, memory.both(), options, destination);
    try testing.expectError(error.CommandFailed, result);
    try testing.expectEqualStrings("✓ look up the latest release\n✓ download " ++ asset_name ++
        "\n✗ verify the checksum\ntermancy: " ++ asset_name ++
        " does not match its checksum; not installed\n", t.err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "termancy", .{}));
}

test "the release key is a valid Ed25519 public key" {
    _ = try std.crypto.sign.Ed25519.PublicKey.fromBytes(defaultOptions().public_key.?);
}

test "a patch from this version is used, and the archive when the patch does not fit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const archive = try testArchive(a);
    const patch = try sys.delta.diff(a, "old termancy", new_binary);
    const patch_name = asset_name ++ ".from-" ++ version ++ ".patch";
    const json = "{\"tag_name\": \"v99.0.0\", \"assets\": [" ++
        "{\"name\": \"" ++ asset_name ++ "\", \"browser_download_url\": \"https://dl/a\"}, " ++
        "{\"name\": \"" ++ patch_name ++ "\", \"browser_download_url\": \"https://dl/p\"}, " ++
        "{\"name\": \"SHA256SUMS\", \"browser_download_url\": \"https://dl/SHA256SUMS\"}]}";
    const sums = try std.fmt.allocPrint(a, "{s}  {s}\n{s}  {s}.unpacked\n", .{
        hexOf(archive), asset_name, hexOf(new_binary), asset_name,
    });
    const routes = [_][2][]const u8{
        .{ latest_url, json },
        .{ "https://dl/a", archive },
        .{ "https://dl/p", patch },
        .{ "https://dl/SHA256SUMS", sums },
    };
    const destination: Destination = .{ .dir = tmp.dir, .path = "termancy" };
    var buffer: [64]u8 = undefined;
    for ([_][]const u8{ "old termancy", "a local build" }) |installed| {
        var t: TestContext = undefined;
        t.init();
        defer t.deinit();
        t.ctx.yes = true;
        t.ctx.log_level = .info;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "termancy", .data = installed });
        var memory: MemoryTransport = .{ .routes = &routes };
        try runWith(&t.ctx, .{}, memory.both(), testOptions(), destination);
        const got = try tmp.dir.readFile(testing.io, "termancy", &buffer);
        try testing.expectEqualStrings(new_binary, got);
        const patched = installed[0] == 'o';
        const err = t.err.written();
        if (patched) {
            try testing.expect(std.mem.indexOf(u8, err, "✓ download " ++ patch_name) != null);
            try testing.expectEqual(3, memory.requests);
        } else {
            const step = "✓ download " ++ asset_name ++ "\n";
            try testing.expect(std.mem.indexOf(u8, err, step) != null);
            try testing.expect(std.mem.indexOf(u8, err, "not used (OldMismatch)") != null);
            try testing.expectEqual(4, memory.requests);
        }
    }
}

fn hexOf(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "a package manager's termancy is left alone, and the command that updates it named" {
    var t: TestContext = undefined;
    t.init();
    defer t.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "termancy", .data = "" });
    try leavePackaged(&t.ctx, .{ .dir = tmp.dir, .path = "termancy" });
    try tmp.dir.createDirPath(testing.io, "Cellar/termancy/1.0/bin");
    const path = "Cellar/termancy/1.0/bin/termancy";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    const result = leavePackaged(&t.ctx, .{ .dir = tmp.dir, .path = path });
    try testing.expectError(error.CommandFailed, result);
    try testing.expectEqualStrings("termancy: " ++ path ++ " belongs to the Homebrew package " ++
        "termancy, and is left alone; update it with: brew upgrade termancy\n" ++
        "(--force replaces it all the same)\n", t.err.written());
}

test "the channel: the flag, else update.channel in the config file, else stable" {
    var t: TestContext = undefined;
    t.init();
    defer t.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    // Never the real configuration directory.
    try t.environ.put("HOME", dir);
    try t.environ.put("XDG_CONFIG_HOME", dir);
    try t.environ.put("APPDATA", dir);
    try testing.expectEqual(.beta, try channelOf(&t.ctx, .{ .channel = .beta }));
    try testing.expectEqual(.stable, try channelOf(&t.ctx, .{}));
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "u.toml",
        .data = "[update]\nchannel = \"beta\"\n",
    });
    const file = try std.fmt.allocPrint(t.ctx.arena, "{s}/u.toml", .{dir});
    try t.environ.put("TERMANCY_CONFIG", file);
    try testing.expectEqual(.beta, try channelOf(&t.ctx, .{}));
    try testing.expectEqual(.stable, try channelOf(&t.ctx, .{ .channel = .stable }));
    const bad = "update.channel = \"nightly\"\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "u.toml", .data = bad });
    try testing.expectError(error.ConfigFailed, channelOf(&t.ctx, .{}));
}
