//! `termancy serve`: a terminal program for everyone who connects with `ssh`, as Charm's
//! wish serves Bubble Tea programs, or with a browser (`--web`), as ttyd does. Each session
//! runs the command on a pseudo-terminal the size of theirs, follows their resizes, and
//! ends when it exits.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");
const term = @import("tui").term;
const ssh = sys.ssh;
const web = sys.web;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Flags = struct {
    listen: ?[]const u8 = null,
    web: bool = false,
    tls_cert: ?[]const u8 = null,
    tls_key: ?[]const u8 = null,
    host_key: []const []const u8 = &.{},
    authorized_keys: ?[]const u8 = null,
    trusted_user_ca: ?[]const u8 = null,
    revoked_keys: ?[]const u8 = null,
    post_quantum: bool = false,
    agent_forwarding: bool = false,
    sftp: ?[]const u8 = null,
    sftp_read_only: bool = false,
    anyone: bool = false,
    banner: []const u8 = "",
};
const flags_flags = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .listen = .{ .help = "The address and port to listen on (default: " ++
        "127.0.0.1:2222, or 127.0.0.1:7681 with --web)" },
    .web = .{ .help = "Serve to browsers instead: a page with a terminal, behind a token" },
    .tls_cert = .{ .help = "With --web, serve HTTPS with this certificate and those between " ++
        "it and its authority (PEM, as certbot's fullchain.pem or mkcert's); needs --tls-key" },
    .tls_key = .{ .help = "The private key of --tls-cert (PEM, without a passphrase)" },
    .host_key = .{ .help = "The server's Ed25519 key (made when missing); again for one of " ++
        "mldsa44-ed25519, which quantum computers do not forge, made when missing too " ++
        "(default: both, in termancy's state directory)" },
    .authorized_keys = .{ .help = "Who may connect: an authorized_keys file " ++
        "(default: ~/.ssh/authorized_keys)" },
    .trusted_user_ca = .{ .help = "Also let in certificates (ssh-keygen -s) signed by a CA " ++
        "key in this file, as their principals" },
    .revoked_keys = .{ .help = "Refuse the public keys in this file, one a line, and " ++
        "certificates for them or signed by them; read again at each login" },
    .post_quantum = .{ .help = "Turn away clients without a key exchange that is safe from " ++
        "quantum computers (OpenSSH has one since 9.9)" },
    .agent_forwarding = .{ .help = "Let clients forward their ssh-agent (ssh -A) to the " ++
        "command, as SSH_AUTH_SOCK" },
    .sftp = .{ .help = "Serve files under this directory to sftp and scp, as / (the " ++
        "command after -- may then be left out)" },
    .sftp_read_only = .{ .help = "With --sftp, refuse every change" },
    .anyone = .{ .help = "Let anyone connect, without a key or token (for demos on " ++
        "trusted networks)" },
    .banner = .{ .help = "Text shown before logging in" },
} }}), .{ .fields = .{
    .listen = .{ .short = 'l' },
    .authorized_keys = .{ .short = 'k' },
} });

pub const command = cli.command(.{
    .name = "serve",
    .summary = "Serve a terminal program over SSH (wish) or the web (ttyd)",
    .description =
    \\Listen for SSH connections and run the command after -- for each one, on a pseudo-
    \\terminal the size of the client's, following its resizes. Logins are by public key:
    \\the keys in --authorized-keys (by default your own ~/.ssh/authorized_keys), certificates
    \\signed by a --trusted-user-ca key for the user's name, or, with --anyone, no login at
    \\all. The command sees TERM, SSH_USER, SSH_CLIENT_KEY (the key's fingerprint),
    \\SSH_CERT_ID (a certificate's key ID), SSH_AUTH_SOCK (with --agent-forwarding, their
    \\agent, when they forward it), and SSH_ORIGINAL_COMMAND (what the client asked
    \\to run, never run itself). The host key is made on first use and kept.
    \\
    \\With --web, browsers connect instead: open the link it prints, whose token (new each
    \\run) lets you in; --anyone drops the token. Each tab runs its own command, with
    \\TERM=xterm-256color and COLORTERM=truecolor. Off this machine, give --tls-cert and
    \\--tls-key for HTTPS (TLS 1.3), or put it behind a reverse proxy that adds it: else whoever
    \\is on the way reads all of it. A renewed certificate is served without a restart.
    ,
    .args = .{ .max = null, .usage = "-- command...", .passthrough = true },
    .flags = flags_flags,
    .logging = true,
    .examples =
    \\termancy serve -- termancy ui demo
    \\termancy serve --anyone -l 0.0.0.0:2222 -- htop
    \\ssh -p 2222 localhost
    \\termancy serve --web -- htop
    \\termancy serve --web --tls-cert cert.pem --tls-key key.pem -l 0.0.0.0:7681 -- htop
    \\termancy serve --sftp ~/shared --sftp-read-only
    ,
    .run = run,
});

const Served = struct {
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    allowed: []const ssh.keys.Authorized,
    /// The file of keys no longer good.
    revoked_keys: ?[]const u8 = null,
    /// For `log`; sessions report from tasks of their own.
    ctx: *cli.Context,
    mutex: std.Io.Mutex = .init,

    /// Whether one of `blobs` is a key no longer good, by the file as it is now; nobody gets in
    /// while it cannot be read.
    fn isRevoked(served: *Served, blobs: []const []const u8) bool {
        const path = served.revoked_keys orelse return false;
        var arena: std.heap.ArenaAllocator = .init(served.gpa);
        defer arena.deinit();
        const revoked = readRevoked(arena.allocator(), served.io, path) catch |err| {
            served.log("{s}: {t}: nobody gets in until it can be read", .{ path, err });
            return true;
        };
        for (revoked) |key| for (blobs) |blob| if (std.mem.eql(u8, key.blob, blob)) return true;
        return false;
    }

    fn log(served: *Served, comptime fmt: []const u8, args: anytype) void {
        served.mutex.lockUncancelable(served.io);
        defer served.mutex.unlock(served.io);
        served.ctx.log(.info, fmt, args);
    }
};

fn run(ctx: *cli.Context, flags: Flags) !void {
    if (!term.Pty.supported)
        return ctx.fail("serving needs pseudo-terminals, which this system lacks", .{});
    const argv = if (ctx.passthrough.len > 0) ctx.passthrough else ctx.args;
    if (argv.len == 0 and flags.sftp == null)
        return ctx.usageError("give the command to serve after --", .{});
    if (flags.sftp_read_only and flags.sftp == null)
        return ctx.usageError("--sftp-read-only needs --sftp", .{});
    if (flags.web) {
        if (flags.sftp != null) return ctx.usageError("--sftp is for SSH", .{});
        return serveWeb(ctx, flags, argv);
    }
    if (flags.tls_cert != null or flags.tls_key != null)
        return ctx.usageError("--tls-cert and --tls-key are for --web: SSH has its own keys", .{});
    if (flags.sftp) |root| Io.Dir.cwd().access(ctx.io, root, .{}) catch |err|
        return ctx.fail("--sftp {s}: {t}", .{ root, err });
    const listen = flags.listen orelse "127.0.0.1:2222";
    const address = parseAddress(listen) orelse
        return ctx.usageError("--listen {s}: give an address and port, as 127.0.0.1:2222", .{
            listen,
        });

    const state = try sys.dirs.nativePath(ctx.arena, ctx.environ, .state, "termancy");
    const host_keys = try readHostKeys(ctx, if (flags.host_key.len > 0) flags.host_key else &.{
        try std.fs.path.join(ctx.arena, &.{ state, "ssh_host_ed25519_key" }),
        try std.fs.path.join(ctx.arena, &.{ state, "ssh_host_mldsa44_ed25519_key" }),
    });

    var cas: []const ssh.keys.PublicKey = &.{};
    if (flags.trusted_user_ca) |path| {
        cas = readCas(ctx, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return ctx.fail("{s}: {t}", .{ path, err }),
        };
        if (cas.len == 0) return ctx.fail("{s}: no CA keys this server can check", .{path});
    }
    var allowed: []const ssh.keys.Authorized = &.{};
    // With a CA and no --authorized-keys, certificates are the only way in.
    if (!flags.anyone and (cas.len == 0 or flags.authorized_keys != null)) {
        const path = flags.authorized_keys orelse if (ctx.environ.get("HOME")) |home|
            try std.fs.path.join(ctx.arena, &.{ home, ".ssh", "authorized_keys" })
        else
            return ctx.usageError("give --authorized-keys, or --anyone", .{});
        const text = Io.Dir.cwd().readFileAlloc(
            ctx.io,
            path,
            ctx.arena,
            .limited(1 << 20),
        ) catch |err| return ctx.fail(
            "{s}: {s} (give --authorized-keys, or --anyone)",
            .{ path, @errorName(err) },
        );
        const all = try ssh.keys.parseAuthorizedKeys(ctx.arena, text);
        allowed = try enforceable(ctx.arena, all);
        if (allowed.len < all.len) ctx.warn(
            "{s}: {d} keys with options (from=, command=, restrict...) left out: " ++
                "this server does not enforce them",
            .{ path, all.len - allowed.len },
        );
        if (allowed.len == 0 and cas.len == 0)
            return ctx.fail("{s}: no keys this server can check", .{path});
    }

    if (flags.anyone and flags.revoked_keys != null)
        return ctx.usageError("--revoked-keys: no key is asked for with --anyone", .{});
    if (flags.revoked_keys) |path| _ = readRevoked(ctx.arena, ctx.io, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownLine => return ctx.fail(
            "{s}: a line of it is no public key this server can check, which it would let in",
            .{path},
        ),
        else => return ctx.fail("{s}: {t}", .{ path, err }),
    };

    var environ = try withoutSecrets(ctx);
    var served: Served = .{
        .gpa = ctx.gpa,
        .io = ctx.io,
        .argv = argv,
        .environ = &environ,
        .revoked_keys = flags.revoked_keys,
        .allowed = allowed,
        .ctx = ctx,
    };
    var listener = sys.listen(ctx.io, address) catch |err|
        return ctx.fail("{s}: {s}", .{ listen, @errorName(err) });
    defer listener.deinit(ctx.io);
    if (flags.anyone and !web.Server.isLoopback(listener.socket.address)) ctx.warn(
        "{f} is reachable from other machines, without a login: anyone who reaches it runs the " ++
            "command as you.",
        .{listener.socket.address},
    );
    var fp_buffer: [50]u8 = undefined;
    const host_blob = host_keys.first.publicBlob();
    const fp = (ssh.keys.PublicKey.parse(&host_blob) catch unreachable).fingerprint(&fp_buffer);
    try ctx.err.print("serving {s} on {f} (host key {s}){s}\n", .{
        if (argv.len > 0) argv[0] else "sftp",
        listener.socket.address, // `listen` may leave the port to the system, as 0
        fp,
        if (flags.anyone) ", open to anyone" else "",
    });
    try ctx.err.flush();
    const config: ssh.Server.Config = .{
        .host_key = host_keys.first,
        .post_quantum_host_key = if (host_keys.second) |*key| key else null,
        .kex_algorithms = if (flags.post_quantum)
            &ssh.transport.post_quantum_kex
        else
            &ssh.transport.kex_algorithms,
        .certificate = notRevoked,
        .handler = handle,
        .context = &served,
        .public_key = if (flags.anyone or allowed.len == 0) null else allow,
        .user_check = userCheck,
        .trusted_user_cas = cas,
        .agent_forwarding = flags.agent_forwarding,
        .sftp = if (flags.sftp) |root|
            .{ .root = root, .read_only = flags.sftp_read_only }
        else
            null,
        .agent_dir = try sys.dirs.tempDir(ctx.arena, ctx.environ, sys.dirs.native),
        .anyone = flags.anyone,
        .banner = flags.banner,
        .audit = .{ .context = &served, .record = note },
    };
    try untilStopped(ctx, ssh.Server, &listener, &config);
}

/// Serves until a signal asks this program to end. The sessions are ended first, with what they
/// started, which is out of the terminal's reach.
fn untilStopped(
    ctx: *cli.Context,
    comptime Server: type,
    listener: *Io.net.Server,
    config: *const Server.Config,
) !void {
    const Serving = struct {
        ctx: *cli.Context,
        listener: *Io.net.Server,
        config: *const Server.Config,

        fn run(s: *const @This()) anyerror!void {
            return Server.serve(s.ctx.gpa, s.ctx.io, s.listener, s.config);
        }
    };
    const serving: Serving = .{ .ctx = ctx, .listener = listener, .config = config };
    const Termination = cli.interrupt.Termination;
    const signals: Termination = .install();
    defer signals.uninstall();
    cli.interrupt.runUntil(ctx.io, &serving, Serving.run, Termination.received) catch |err| {
        if (Termination.received()) return ctx.exit(Termination.status());
        return ctx.fail("{f}: {t}", .{ listener.socket.address, err });
    };
}

/// Notes who was not let in, and who got at the files: `handle` does so for the command.
fn note(context: ?*anyopaque, _: Io, entry: *const ssh.Server.Audit.Entry) void {
    const served: *Served = @ptrCast(@alignCast(context.?));
    const user = std.zig.fmtString(entry.user);
    switch (entry.what) {
        .turned_away => served.log("turned {f} away: too many connections", .{entry.remote}),
        // Whoever never said a name is one of the many that only look what is there.
        .left => |err| if (entry.user.len > 0)
            served.log("{f} from {f} did not log in ({t})", .{ user, entry.remote, err }),
        .started => |what| if (what.sftp)
            served.log("{f} connected from {f}, for sftp", .{ user, entry.remote }),
        .ended => |what| if (what.sftp)
            served.log("{f} from {f} left (sftp)", .{ user, entry.remote }),
        .refused, .stepped, .accepted => {},
    }
}

fn noteWeb(context: ?*anyopaque, _: Io, entry: *const web.Server.Audit.Entry) void {
    const served: *Served = @ptrCast(@alignCast(context.?));
    const status = entry.status orelse return;
    // A page's icon, which browsers ask every site for, is not worth a line.
    if (status.class() != .client_error and status.class() != .server_error) return;
    if (status == .not_found) return;
    served.log("refused a browser from {f}: {d}", .{ entry.remote, @backingInt(status) });
}

fn noteRenewal(context: ?*anyopaque, failed: ?anyerror) void {
    const served: *Served = @ptrCast(@alignCast(context.?));
    const err = failed orelse
        return served.log("the certificate was renewed: new connections get it", .{});
    served.mutex.lockUncancelable(served.io);
    defer served.mutex.unlock(served.io);
    served.ctx.log(.warn, "--tls-cert and --tls-key changed, and are not used yet: {s}", .{
        whyNoIdentity(err),
    });
}

fn whyNoIdentity(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidCertificate => "no certificate in PEM form in the first",
        error.NoKey => "no private key in PEM form in the second",
        error.InvalidKey => "the private key is broken",
        error.EncryptedKey => "the private key has a passphrase (openssl pkey takes it off)",
        error.UnsupportedKey => "the private key is not P-256, P-384, or RSA of 2048 to 4096 bits",
        error.KeyMismatch => "the private key is not the certificate's",
        error.FileNotFound => "one of them does not exist",
        error.AccessDenied, error.PermissionDenied => "one of them may not be read by this user",
        else => @errorName(err),
    };
}

/// The command for each browser that opens the page.
fn serveWeb(ctx: *cli.Context, flags: Flags, argv: []const []const u8) !void {
    if (flags.host_key.len > 0 or flags.authorized_keys != null or flags.banner.len > 0 or
        flags.revoked_keys != null or flags.post_quantum)
        return ctx.usageError("--host-key, --authorized-keys, --revoked-keys, " ++
            "--post-quantum and --banner are for SSH", .{});
    if ((flags.tls_cert == null) != (flags.tls_key == null))
        return ctx.usageError("--tls-cert and --tls-key go together", .{});
    var identity: ?sys.tls.IdentityFiles = null;
    defer if (identity) |*i| i.deinit();
    // A warning only: root's own files in a container often look so.
    if (flags.tls_key) |path| if (sys.files.readPrivate(ctx.gpa, ctx.io, .cwd(), path)) |text| {
        std.crypto.secureZero(u8, text);
        ctx.gpa.free(text);
    } else |err| if (err == error.ReadableByOthers)
        ctx.warn("{s}: others can read this private key, and pass for this server", .{path});
    if (flags.tls_cert) |cert| identity = sys.tls.IdentityFiles.load(
        ctx.gpa,
        ctx.io,
        .cwd(),
        cert,
        flags.tls_key.?,
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => ctx.fail("{s} and {s}: {s}", .{ cert, flags.tls_key.?, whyNoIdentity(err) }),
    };
    const listen = flags.listen orelse "127.0.0.1:7681";
    const address = parseAddress(listen) orelse
        return ctx.usageError("--listen {s}: give an address and port, as 127.0.0.1:7681", .{
            listen,
        });
    var environ = try withoutSecrets(ctx);
    var served: Served = .{
        .gpa = ctx.gpa,
        .io = ctx.io,
        .argv = argv,
        .environ = &environ,
        .allowed = &.{},
        .ctx = ctx,
    };
    if (identity) |*i| i.report = .{ .context = &served, .changed = noteRenewal };
    var listener = sys.listen(ctx.io, address) catch |err|
        return ctx.fail("{s}: {s}", .{ listen, @errorName(err) });
    defer listener.deinit(ctx.io);
    const bound = listener.socket.address;
    if (!web.Server.isLoopback(bound)) if (flags.anyone) ctx.warn(
        "{f} is reachable from other machines, with no token: anyone who reaches it, or " ++
            "a web page they visit, runs the command as you.",
        .{bound},
    ) else if (identity == null) ctx.warn(
        "{f} is reachable from other machines over plain HTTP: anyone on the way " ++
            "can read the token and the session. Give --tls-cert, or put a TLS proxy in front.",
        .{bound},
    );
    const token = web.Server.newToken(ctx.io);
    const config: web.Server.Config = .{
        .handler = web.Server.handlerFor(Served, handleWeb),
        .context = &served,
        .token = &token,
        .anyone = flags.anyone,
        .tls = if (identity) |*i| i.https() else null,
        .title = std.fs.path.basename(argv[0]),
        .audit = .{ .context = &served, .record = noteWeb },
    };
    try ctx.err.print("serving {s} on {f}{s}\n", .{
        argv[0], web.Server.link(bound, &config), if (flags.anyone) ", open to anyone" else "",
    });
    try ctx.err.flush();
    try untilStopped(ctx, web.Server, &listener, &config);
}

/// The environment for a program, less termancy's own secrets (its signing key, a passphrase, a
/// token): the program does not need them, and whoever has it could print them.
pub fn withoutSecrets(ctx: *cli.Context) !std.process.Environ.Map {
    var environ = try ctx.environ.clone(ctx.arena);
    _ = environ.swapRemove(@import("release.zig").key_variable);
    removeSecrets(ctx.path[0], &environ);
    return environ;
}

fn removeSecrets(cmd: *const cli.Command, environ: *std.process.Environ.Map) void {
    for ([_][]const cli.Flag{ cmd.flags, cmd.persistent_flags }) |flags| for (flags) |flag|
        if (flag.secret) if (flag.env) |name| {
            _ = environ.swapRemove(name);
        };
    for (cmd.subcommands) |*sub| removeSecrets(sub, environ);
}

test removeSecrets {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const secret = [_][]const u8{
        "TERMANCY_PASSPHRASE", "TERMANCY_MCP_TOKEN", "TERMANCY_FIDO_PIN",
    };
    for (secret ++ .{ "TERMANCY_CONFIG", "PATH" }) |name| try environ.put(name, "x");
    removeSecrets(&@import("../main.zig").root, &environ);
    for (secret) |name| try std.testing.expect(!environ.contains(name));
    try std.testing.expectEqual(2, environ.count());
}

fn handleWeb(served: *Served, session: *web.Session) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(served.gpa);
    defer arena_state.deinit();
    var env = try served.environ.clone(arena_state.allocator());
    try env.put("TERM", "xterm-256color");
    try env.put("COLORTERM", "truecolor");
    served.log("a browser connected from {f}", .{session.remote});
    const size: ssh.Server.Size = .{ .width = session.size.width, .height = session.size.height };
    const status = try runOnPty(served, session, &env, size);
    served.log("the browser from {f} left (exit status {d})", .{ session.remote, status });
    session.exit(status);
}

fn parseAddress(text: []const u8) ?Io.net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
    const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return null;
    var host = text[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']')
        host = host[1 .. host.len - 1];
    if (host.len == 0) host = "0.0.0.0";
    return Io.net.IpAddress.parse(host, port) catch null;
}

const HostKeys = struct { first: ssh.keys.KeyPair, second: ?ssh.keys.MldsaEd25519 };

/// One of each kind, in any order. A missing file gets the kind that none before it has.
fn readHostKeys(ctx: *cli.Context, paths: []const []const u8) !HostKeys {
    var first: ?ssh.keys.KeyPair = null;
    var second: ?ssh.keys.MldsaEd25519 = null;
    for (paths) |path| {
        if (first != null and second != null)
            return ctx.usageError("--host-key: at most one key of each kind", .{});
        const missing: ssh.keys.PublicKey.Kind = if (first == null) .ed25519 else .mldsa44_ed25519;
        const key = loadOrCreateKey(ctx, path, missing) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadableByOthers => return ctx.fail("{s}: others can read this private key, " ++
                "and could pass for this server: remove it, and another is made", .{path}),
            else => return ctx.fail("{s}: {s}", .{ path, @errorName(err) }),
        };
        switch (key) {
            .ed25519 => |k| if (first == null) {
                first = k;
                continue;
            },
            .mldsa44_ed25519 => |k| if (second == null) {
                second = k;
                continue;
            },
            else => return ctx.fail("{s}: not an ed25519 or mldsa44-ed25519 key", .{path}),
        }
        return ctx.usageError("--host-key {s}: a second key of its kind", .{path});
    }
    return .{ .first = first orelse return ctx.usageError(
        "--host-key: an ed25519 key too, for clients without the other kind",
        .{},
    ), .second = second };
}

/// The key at `path`, made (of `kind`, and kept, readable only by the owner) when missing.
fn loadOrCreateKey(
    ctx: *cli.Context,
    path: []const u8,
    kind: ssh.keys.PublicKey.Kind,
) !ssh.keys.PrivateKey {
    const cwd = Io.Dir.cwd();
    if (sys.files.readPrivate(ctx.arena, ctx.io, cwd, path)) |text| {
        defer std.crypto.secureZero(u8, text);
        return ssh.keys.PrivateKey.read(ctx.gpa, text, "", null, ctx.arena);
    } else |err| if (err != error.FileNotFound) return err;
    const key: ssh.keys.PrivateKey = if (kind == .mldsa44_ed25519)
        .{ .mldsa44_ed25519 = .generate(ctx.io) }
    else
        .{ .ed25519 = .generate(ctx.io) };
    // Room for the whole: growing would leave copies of the key behind.
    var out: Io.Writer.Allocating = try .initCapacity(ctx.arena, 16 << 10);
    defer std.crypto.secureZero(u8, out.written());
    try key.writePrivate(ctx.gpa, ctx.io, &out.writer, "termancy host key", "", 16);
    try sys.files.writeAtomic(ctx.io, cwd, path, out.written(), .{
        .permissions = sys.files.private_file,
        .make_path = true,
    });
    return key;
}

/// The CA keys in an `authorized_keys`-style file (options, such as `cert-authority`, are
/// ignored).
fn readCas(ctx: *cli.Context, path: []const u8) ![]const ssh.keys.PublicKey {
    const text = try Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(1 << 20));
    const all = try ssh.keys.parseAuthorizedKeys(ctx.arena, text);
    const out = try ctx.arena.alloc(ssh.keys.PublicKey, all.len);
    for (all, out) |a, *key| key.* = a.key;
    return out;
}

/// The keys of a file that names those no longer good. All of its lines must be understood: one
/// passed over would be a key let in.
fn readRevoked(arena: Allocator, io: Io, path: []const u8) ![]const ssh.keys.PublicKey {
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    var out: std.ArrayList(ssh.keys.PublicKey) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        const entry = try ssh.keys.parseLine(arena, line) orelse return error.UnknownLine;
        try out.append(arena, entry.key);
    }
    return out.items;
}

/// The keys without options, or with those that say how to use a security key: others restrict a
/// key (to an address, a command), and one whose restrictions are not enforced must not get in.
fn enforceable(
    arena: Allocator,
    all: []const ssh.keys.Authorized,
) Allocator.Error![]const ssh.keys.Authorized {
    var kept: std.ArrayList(ssh.keys.Authorized) = .empty;
    for (all) |a| if (a.options.len == 0 or a.key.isSecurityKey() and a.userCheck() != null)
        try kept.append(arena, a);
    return kept.items;
}

fn allow(context: ?*anyopaque, _: []const u8, key: ssh.keys.PublicKey) bool {
    const served: *Served = @ptrCast(@alignCast(context.?));
    for (served.allowed) |a| if (a.key.eql(key)) return !served.isRevoked(&.{key.blob});
    return false;
}

/// What the line that let `key` in asks of who uses it: the first with the key, as in `allow`.
fn userCheck(context: ?*anyopaque, _: []const u8, key: ssh.keys.PublicKey) ssh.keys.UserCheck {
    const served: *Served = @ptrCast(@alignCast(context.?));
    for (served.allowed) |*a| if (a.key.eql(key)) return a.userCheck() orelse break;
    return .{};
}

fn notRevoked(
    context: ?*anyopaque,
    _: []const u8,
    cert: *const ssh.certificate.Certificate,
) bool {
    const served: *Served = @ptrCast(@alignCast(context.?));
    return !served.isRevoked(&.{ cert.key().blob, cert.signature_key });
}

fn handle(context: ?*anyopaque, session: *ssh.Session) anyerror!void {
    const served: *Served = @ptrCast(@alignCast(context.?));
    if (served.argv.len == 0) {
        try session.writeStderr("termancy: this server only serves sftp\r\n");
        return session.exit(1);
    }
    const gpa = served.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = try served.environ.clone(arena);
    const pty = session.pty orelse ssh.Session.Pty{
        .term = "xterm-256color",
        .size = .{ .width = 80, .height = 24 },
    };
    // Only a terminal has a type; without one, TERM says nothing true.
    if (session.pty != null) try env.put("TERM", pty.term) else _ = env.swapRemove("TERM");
    try env.put("SSH_USER", session.user);
    if (session.public_key) |key| {
        var fp: [50]u8 = undefined;
        try env.put("SSH_CLIENT_KEY", key.fingerprint(&fp));
    }
    if (session.original_command orelse session.command) |c|
        try env.put("SSH_ORIGINAL_COMMAND", c);
    if (session.certificate_id) |id| try env.put("SSH_CERT_ID", id);
    // Theirs, or none: never the agent of whoever runs the server.
    if (session.agent_path) |path|
        try env.put("SSH_AUTH_SOCK", path)
    else
        _ = env.swapRemove("SSH_AUTH_SOCK");
    // The locale they sent, as sshd's AcceptEnv does by default.
    for (session.env.items) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const name = entry[0..eq];
        if (std.mem.eql(u8, name, "LANG") or
            std.mem.startsWith(u8, name, "LC_") or
            std.mem.eql(u8, name, "COLORTERM"))
            try env.put(name, entry[eq + 1 ..]);
    }
    // The client picks the name: escaped, so it cannot drive the terminal.
    served.log("{f} connected from {f}", .{ std.zig.fmtString(session.user), session.remote });
    if (!ssh.transport.isPostQuantum(session.kex)) served.log(
        "the key exchange with {f} ({s}) is not post-quantum: their client may need an update",
        .{ session.remote, session.kex },
    );

    const status = if (session.pty != null)
        try runOnPty(served, session, &env, pty.size)
    else
        try runPiped(served, session, &env);
    served.log("{f} from {f} left (exit status {d})", .{
        std.zig.fmtString(session.user),
        session.remote,
        status,
    });
    session.exit(status);
}

const poll: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } };

fn isStopSignal(name: []const u8) bool {
    return std.mem.eql(u8, name, "INT") or
        std.mem.eql(u8, name, "TERM") or
        std.mem.eql(u8, name, "HUP");
}

/// The command on a pseudo-terminal of `size`, for a session that asked for a terminal.
fn runOnPty(
    served: *Served,
    session: anytype,
    env: *const std.process.Environ.Map,
    size: ssh.Server.Size,
) !u32 {
    const io = served.io;
    var child = term.Pty.spawn(io, served.gpa, .{
        .argv = served.argv,
        .environ = env,
        .size = .{ .width = size.width, .height = size.height },
    }) catch |err| {
        try session.writeStderr("termancy: cannot start the program\r\n");
        return err;
    };
    defer child.deinit();
    var ended: std.atomic.Value(bool) = .init(false);
    var pump = try io.concurrent(pumpPty(@TypeOf(session)), .{ &child, session, &ended });
    // They went (or the server stops): the program was told to end, and `deinit` waits.
    var gone = false;
    // Input until the program's output ends (it exited) or they go.
    while (!ended.load(.acquire)) {
        // Canceled (the server stops): end the program, and clean up below as when it ends.
        const event = session.next(poll) catch {
            child.kill();
            gone = true;
            break;
        };
        switch (event) {
            .data => |bytes| feed(io, child.input, session, bytes) catch {
                child.kill();
                gone = true;
                break;
            },
            .resize => |new| child.resize(.{ .width = new.width, .height = new.height }) catch {},
            .signal => |name| if (isStopSignal(name)) child.kill(),
            .eof, .timeout => {},
            .closed => {
                child.kill();
                gone = true;
                break;
            },
        }
    }
    pump.cancel(io);
    // Nobody is left to tell the status, and a program ignoring SIGHUP would hold `wait`
    // forever: `deinit` ends it instead.
    if (gone) return 255;
    // Its output may have ended because they left a moment ago, or while it runs on: then
    // waiting for it alone would keep the session for as long as it likes.
    while (true) {
        if (child.poll()) |status| return status.status();
        if (session.isClosed()) break;
        io.sleep(.fromMilliseconds(5), .awake) catch break;
    }
    child.kill();
    return 255;
}

/// Gives `bytes` to the program. Waits while it does not read, but not once they have left:
/// that would keep it, and their place, for as long as it runs.
fn feed(io: Io, input: Io.File, session: anytype, bytes: []const u8) Io.Cancelable!void {
    const Discard = struct {
        fn nothing(_: void, _: void) void {}
    };
    const left = untilLeft(@TypeOf(session));
    within(io, left, .{ io, session }, Io.File.writeStreamingAll, .{
        input, io, bytes,
    }, {}, Discard.nothing) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.ConcurrencyUnavailable => input.writeStreamingAll(io, bytes) catch {},
        // It ended, or closed its input: its output says when it is over.
        else => {},
    };
}

const within = sys.distribution.download.within;

fn untilLeft(comptime Session: type) fn (Io, Session) Io.Cancelable!void {
    return struct {
        fn wait(io: Io, session: Session) Io.Cancelable!void {
            while (!session.isClosed()) try io.sleep(.fromMilliseconds(100), .awake);
        }
    }.wait;
}

/// The program's output to `Session` (an SSH or a web session), until it ends.
fn pumpPty(comptime Session: type) fn (*term.Pty, Session, *std.atomic.Value(bool)) void {
    return struct {
        fn pump(child: *term.Pty, session: Session, ended: *std.atomic.Value(bool)) void {
            defer ended.store(true, .release);
            var buffer: [16 * 1024]u8 = undefined;
            while (true) {
                const n = child.read(&buffer) catch return;
                if (n == 0) return;
                session.write(buffer[0..n]) catch return;
            }
        }
    }.pump;
}

/// The command on pipes, as sshd runs commands without a terminal: bytes pass through
/// untouched (`ssh host cat file > copy`), standard error stays apart.
fn runPiped(served: *Served, session: *ssh.Session, env: *const std.process.Environ.Map) !u32 {
    const io = served.io;
    // With all that it starts, which would go on running after they left.
    var tree = sys.process.Tree.spawn(io, .{
        .argv = served.argv,
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }, .tree) catch |err| {
        try session.writeStderr("termancy: cannot start the program\n");
        return err;
    };
    tree.endWithParent();
    const child = &tree.child;
    var ended: std.atomic.Value(u8) = .init(0);
    var out_pump = try io.concurrent(pumpFile, .{ io, child.stdout.?, session, false, &ended });
    var err_pump = try io.concurrent(pumpFile, .{ io, child.stderr.?, session, true, &ended });
    var stdin: ?Io.File = child.stdin;
    var stopped = false;
    while (ended.load(.acquire) < 2) {
        const event = session.next(poll) catch {
            tree.hangUp();
            stopped = true;
            break;
        };
        switch (event) {
            .data => |bytes| if (stdin) |f| feed(io, f, session, bytes) catch {
                tree.hangUp();
                stopped = true;
                break;
            },
            .eof => if (stdin) |f| {
                f.close(io);
                stdin = null;
            },
            .signal => |name| if (isStopSignal(name)) {
                tree.hangUp();
                stopped = true;
            },
            .resize, .timeout => {},
            .closed => {
                tree.hangUp();
                stopped = true;
                break;
            },
        }
    }
    if (stdin) |f| f.close(io);
    child.stdin = null;
    out_pump.cancel(io);
    err_pump.cancel(io);
    const Discard = struct {
        fn nothing(_: void, _: std.process.Child.Term) void {}
    };
    const left = untilLeft(*ssh.Session);
    const term_status = ended: {
        if (!stopped) {
            // Its output may have ended because they left, or while it runs on.
            if (within(io, left, .{ io, session }, sys.process.Tree.wait, .{ &tree, io }, {}, Discard.nothing)) |how|
                break :ended how
            else |_| {}
            if (child.id == null) return 255;
            tree.hangUp();
        }
        break :ended tree.endWithin(io, .fromSeconds(1)) orelse return 255;
    };
    return switch (term_status) {
        .exited => |code| code,
        else => 255,
    };
}

fn pumpFile(
    io: Io,
    file: Io.File,
    session: *ssh.Session,
    stderr: bool,
    ended: *std.atomic.Value(u8),
) void {
    defer _ = ended.fetchAdd(1, .acq_rel);
    var buffer: [16 * 1024]u8 = undefined;
    var data = [1][]u8{&buffer};
    while (true) {
        const n = file.readStreaming(io, &data) catch return;
        if (n == 0) return;
        const chunk = buffer[0..n];
        (if (stderr) session.writeStderr(chunk) else session.write(chunk)) catch return;
    }
}

test parseAddress {
    try std.testing.expect(parseAddress("127.0.0.1:2222") != null);
    try std.testing.expect(parseAddress("[::1]:22") != null);
    try std.testing.expect(parseAddress(":2222") != null);
    try std.testing.expectEqual(null, parseAddress("localhost"));
}

test readHostKeys {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    const a = try std.fs.path.join(arena.allocator(), &.{ dir, "a" });
    const b = try std.fs.path.join(arena.allocator(), &.{ dir, "b" });
    var ctx: cli.Context = undefined;
    ctx.gpa = testing.allocator;
    ctx.arena = arena.allocator();
    ctx.io = testing.io;
    // On a file system without modes, what is made here could be read by others.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "probe", .data = "" });
    if (@hasDecl(Io.File.Permissions, "toMode")) {
        try tmp.dir.setFilePermissions(testing.io, "probe", .fromMode(0o600), .{});
        const mode = (try tmp.dir.statFile(testing.io, "probe", .{})).permissions.toMode();
        if (mode & 0o077 != 0) return error.SkipZigTest;
    }
    const made = try readHostKeys(&ctx, &.{ a, b });
    const again = try readHostKeys(&ctx, &.{ b, a });
    try testing.expectEqual(made.first.publicBlob(), again.first.publicBlob());
    try testing.expectEqual(made.second.?.public, again.second.?.public);
    try testing.expectEqual(null, (try readHostKeys(&ctx, &.{a})).second);
}

test readRevoked {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    const path = try std.fs.path.join(arena.allocator(), &.{ dir, "revoked" });
    const blob = ssh.keys.KeyPair.fromSeed(@splat(1)).publicBlob();
    var text: Io.Writer.Allocating = .init(arena.allocator());
    try text.writer.writeAll("# gone\r\n\n");
    try (try ssh.keys.PublicKey.parse(&blob)).writeLine(&text.writer, "ann");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "revoked", .data = text.written() });
    const read = try readRevoked(arena.allocator(), testing.io, path);
    try testing.expectEqual(1, read.len);
    try testing.expectEqualSlices(u8, &blob, read[0].blob);
    try text.writer.writeAll("\nssh-ed25519 AAAA cut\n");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "revoked", .data = text.written() });
    try testing.expectError(error.UnknownLine, readRevoked(arena.allocator(), testing.io, path));
}

test enforceable {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const blob = ssh.keys.KeyPair.fromSeed(@splat(1)).publicBlob();
    var line: Io.Writer.Allocating = .init(arena.allocator());
    try (try ssh.keys.PublicKey.parse(&blob)).writeLine(&line.writer, "");
    const security_key = "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29t" ++
        "AAAAIAoAd/8bi3Ei8TJTqjiJJv1JpKDgn9Djn35bSOuxW9ubAAAABHNzaDo= held\n";
    const text = try std.fmt.allocPrint(arena.allocator(), "{s} plain\n" ++
        "from=\"10.0.0.1\" {s} limited\n" ++
        // For a key that says nothing of its user, it would be a restriction not enforced.
        "verify-required {s} plain too\n" ++
        "verify-required {s}" ++ "restrict,no-touch-required {s}", .{
        line.written(), line.written(), line.written(), security_key, security_key,
    });
    const all = try ssh.keys.parseAuthorizedKeys(arena.allocator(), text);
    try std.testing.expectEqual(5, all.len);
    const kept = try enforceable(arena.allocator(), all);
    try std.testing.expectEqual(2, kept.len);
    try std.testing.expectEqualStrings("plain", kept[0].comment);
    try std.testing.expectEqualStrings("held", kept[1].comment);
    var served: Served = undefined;
    served.allowed = kept;
    try std.testing.expect(userCheck(&served, "ann", kept[1].key).verified);
    try std.testing.expect(!userCheck(&served, "ann", kept[0].key).verified);
}
