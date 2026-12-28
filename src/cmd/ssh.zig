//! `termancy ssh`: Ed25519 keys made, shown, kept as words and restored from them (as
//! Charm's keygen and melt), files signed and checked as `ssh-keygen -Y` does, and
//! commands run on other machines, as `ssh host command`, ports forwarded to and from them
//! (`ssh -L`, `-R`, `-D`), and files copied there and back.

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");
const term = @import("term");
const keys = sys.ssh.keys;
const forwarding = sys.ssh.forwarding;
const passkey = @import("passkey.zig");
const Allocator = std.mem.Allocator;
const mnemonic = sys.mnemonic;
const glob = sys.ssh.known_hosts.glob;
const Io = std.Io;

/// What every `--passphrase` means; each command spells it the same.
const passphrase_spec: field.Field([]const u8) = .{
    .help = "Encrypt (or decrypt) the key with this passphrase; better given through " ++
        "$TERMANCY_PASSPHRASE",
    .secret = true,
};

const KeygenFlags = struct {
    type: enum { ed25519, @"mldsa44-ed25519" } = .ed25519,
    file: ?[]const u8 = null,
    comment: ?[]const u8 = null,
    passphrase: []const u8 = "",
    rounds: u32 = 16,
    force: bool = false,
};
const keygen_flags = cli.flags(KeygenFlags, field.Set(.{field.Spec(KeygenFlags){ .fields = .{
    .type = .{ .help = "The kind of key: mldsa44-ed25519 adds ML-DSA-44, which quantum " ++
        "computers do not forge, and needs OpenSSH 10.6 or termancy at the other end" },
    .file = .{ .help = "Where to write the private key (the public one gets .pub; default: " ++
        "id_ed25519 or id_mldsa44_ed25519)" },
    .comment = .{ .help = "The key's comment (default: user@host)" },
    .passphrase = passphrase_spec,
    .rounds = .{ .help = "bcrypt rounds for the passphrase", .checks = &.{ .min(1), .max(1024) } },
    .force = .{ .help = "Replace a key already there" },
} }}), .{ .fields = .{
    .type = .{ .short = 't' },
    .file = .{ .short = 'f' },
    .comment = .{ .short = 'C' },
    .passphrase = .{ .env = "TERMANCY_PASSPHRASE" },
    .rounds = .{ .short = 'a' },
} });

const FileFlags = struct {
    passphrase: []const u8 = "",
};
const file_flags = cli.flags(FileFlags, field.Set(.{field.Spec(FileFlags){ .fields = .{
    .passphrase = passphrase_spec,
} }}), .{ .fields = .{
    .passphrase = .{ .env = "TERMANCY_PASSPHRASE" },
} });

const RestoreFlags = struct {
    file: []const u8 = "id_ed25519",
    comment: []const u8 = "",
    passphrase: []const u8 = "",
    force: bool = false,
};
const restore_flags = cli.flags(RestoreFlags, field.Set(.{field.Spec(RestoreFlags){ .fields = .{
    .file = .{ .help = "Where to write the private key (the public one gets .pub)" },
    .comment = .{ .help = "The key's comment" },
    .passphrase = passphrase_spec,
    .force = .{ .help = "Replace a key already there" },
} }}), .{ .fields = .{
    .file = .{ .short = 'f' },
    .comment = .{ .short = 'C' },
    .passphrase = .{ .env = "TERMANCY_PASSPHRASE" },
} });

const SignFlags = struct {
    key: []const u8,
    namespace: []const u8 = "file",
    passphrase: []const u8 = "",
};
const sign_flags = cli.flags(SignFlags, field.Set(.{field.Spec(SignFlags){ .fields = .{
    .key = .{ .help = "The private key to sign with" },
    .namespace = .{ .help = "What the signature is for (file, git, email...)" },
    .passphrase = passphrase_spec,
} }}), .{ .fields = .{
    .key = .{ .short = 'k' },
    .namespace = .{ .short = 'n' },
    .passphrase = .{ .env = "TERMANCY_PASSPHRASE" },
} });

const VerifyFlags = struct {
    signature: ?[]const u8 = null,
    signers: ?[]const u8 = null,
    namespace: []const u8 = "file",
};
const verify_flags = cli.flags(VerifyFlags, field.Set(.{field.Spec(VerifyFlags){ .fields = .{
    .signature = .{ .help = "The signature (default: <file>.sig)" },
    .signers = .{ .help = "Trust only the keys in this file (authorized_keys or " ++
        "allowed_signers form)" },
    .namespace = .{ .help = "What the signature must be for" },
} }}), .{ .fields = .{
    .signature = .{ .short = 's' },
    .namespace = .{ .short = 'n' },
} });

/// How to reach and log in to a host.
const RemoteFlags = struct {
    identity: ?[]const u8 = null,
    port: u16 = 22,
    known_hosts: ?[]const u8 = null,
    accept_new: bool = false,
    config: ?[]const u8 = null,
    post_quantum: bool = false,
    passphrase: []const u8 = "",
};
const RemoteSpec = field.Spec(RemoteFlags);
const remote_spec: RemoteSpec = .{ .fields = .{
    .identity = .{ .help = "The private key to log in with, tried before the agent's " ++
        "(default: ~/.ssh/id_rsa, id_ecdsa, id_ed25519, id_mldsa44_ed25519, id_ecdsa_sk, and " ++
        "id_ed25519_sk, after them)" },
    .port = .{ .help = "The server's port" },
    .known_hosts = .{ .help = "The host keys to trust (default: ~/.ssh/known_hosts, and the " ++
        "machine's /etc/ssh/ssh_known_hosts or %ProgramData%\\ssh\\ssh_known_hosts)" },
    .accept_new = .{ .help = "Trust and record the key of a host not yet known; a " ++
        "changed key is still refused" },
    .config = .{ .help = "Read what this OpenSSH configuration (~/.ssh/config) says of the " ++
        "host: its address, user, keys, jump hosts, and ProxyCommand (which is run)" },
    .post_quantum = .{ .help = "Refuse a server without a key exchange that is safe from " ++
        "quantum computers, instead of a warning" },
    .passphrase = passphrase_spec,
} };
const remote_flags = cli.flags(RemoteFlags, field.Set(.{remote_spec}), .{ .fields = .{
    .identity = .{ .short = 'i' },
    .port = .{ .short = 'p' },
    .config = .{ .short = 'F' },
    .passphrase = .{ .env = "TERMANCY_PASSPHRASE" },
} });

const RunFlags = struct {
    remote: RemoteFlags,
    local_forward: []const forwarding.Forward = &.{},
    remote_forward: []const forwarding.Forward = &.{},
    dynamic_forward: []const forwarding.Listen = &.{},
    max_channels: u32 = sys.ssh.connection.default_max_channels,
};
const run_flags = cli.flags(RunFlags, field.Set(.{ remote_spec, field.Spec(RunFlags){ .fields = .{
    .local_forward = .{ .help = "Listen here on port, and connect from the server to " ++
        "host:hostport (as ssh -L); repeatable" },
    .remote_forward = .{ .help = "Have the server listen on port, 0 for one it chooses, and " ++
        "connect from here to host:hostport (as ssh -R); repeatable" },
    .dynamic_forward = .{ .help = "Listen here on port as a SOCKS proxy whose connections the " ++
        "server makes (as ssh -D); repeatable" },
    .max_channels = .{ .help = "The most connections forwarded at once, with the command" },
} } }), .{ .fields = .{
    .remote = .{ .name = "", .fields = .{
        .identity = .{ .short = 'i' },
        .port = .{ .short = 'p' },
        .config = .{ .short = 'F' },
        .passphrase = .{ .env = "TERMANCY_PASSPHRASE" },
    } },
    .local_forward = .{ .short = 'L', .value_name = "[bind:]port:host:hostport" },
    .remote_forward = .{ .short = 'R', .value_name = "[bind:]port:host:hostport" },
    .dynamic_forward = .{ .short = 'D', .value_name = "[bind:]port" },
    .max_channels = .{ .value_name = "n" },
} });

pub const command = cli.command(.{
    .name = "ssh",
    .summary = "SSH: run commands remotely; keys: make, show, back up as words, sign, verify",
    .subcommands = .{
        cli.command(.{
            .name = "run",
            .summary = "Run a command on another machine, or forward ports, as ssh does",
            .description =
            \\Connect to the host, check its key against known_hosts, log in (with -i's key,
            \\then the keys of the ssh-agent at $SSH_AUTH_SOCK, or on Windows of OpenSSH's
            \\agent when it is not set, then ~/.ssh/id_rsa, id_ecdsa, id_ed25519,
            \\id_mldsa44_ed25519, id_ecdsa_sk, and id_ed25519_sk; or as anyone, when the server
            \\allows it), run the command
            \\after --, and show its output; termancy ends with the command's exit status (255
            \\when it has none). Keys are Ed25519, with ML-DSA-44 or not, ECDSA (P-256 and P-384),
            \\or RSA, which signs with SHA-2 only; one that others can read is not used. The key
            \\of a FIDO security key (ssh-keygen -t ed25519-sk) has the first one plugged in sign,
            \\on Linux and macOS, once you touch it; $TERMANCY_FIDO_PIN is its PIN. One with
            \\a certificate beside it (key-cert.pub) is offered with it first. Standard
            \\input is not sent (as ssh -n). At a terminal, a key's passphrase
            \\and what the server asks (a password, a code) are asked there; without one, such a
            \\login fails, unless $TERMANCY_PASSPHRASE has the first.
            \\
            \\A host not in known_hosts is refused unless --accept-new, which records it; a changed
            \\key is always refused. A host certificate from a @cert-authority there passes.
            \\
            \\No OpenSSH configuration is read unless -F names it. Its ProxyCommand is run, as ssh
            \\runs it, and nothing else in it; options not followed are warned of.
            \\
            \\-L, -R, and -D forward ports while the command runs, or without one (as ssh -N)
            \\until Ctrl-C (status 130), saying what listens where. They listen on the loopback
            \\unless a bind address is given (* for every address; what a server allows for -R is
            \\its GatewayPorts). -D is a SOCKS proxy (versions 5, 4, and 4a) that asks for no
            \\password: whoever can connect to it reaches what the server can. Names are resolved
            \\by the server if the program leaves it to the proxy (curl's socks5h://).
            \\
            \\Other than ssh: a port that cannot be had is an error, not a warning; -L and -D take
            \\port 0 too, and listen on 127.0.0.1 only, not on ::1 as well; connections still open
            \\are cut when the command ends; more at a time than --max-channels are turned away;
            \\there are no Unix sockets, and no proxy on the server's side (-R with a port alone).
            ,
            .args = .{
                .min = 1,
                .max = 1,
                .usage = "[user@]host [-- command...]",
                .passthrough = true,
            },
            .flags = run_flags,
            .examples =
            \\termancy ssh run alice@example.com -- uname -a
            \\termancy ssh run -p 2222 -i deploy_key --accept-new localhost -- uptime
            \\termancy ssh run -F ~/.ssh/config db -- uptime
            \\termancy ssh run -L 5432:localhost:5432 alice@db.example.com
            \\termancy ssh run -R 0:localhost:8080 alice@example.com
            \\termancy ssh run -D 1080 alice@example.com
            ,
            .run = runRemote,
        }),
        cli.command(.{
            .name = "get",
            .summary = "Fetch a file from another machine over SFTP",
            .description =
            \\Connect as "run" does and fetch the file, under a temporary name until all of it
            \\is here. It goes to the path given, into it if it is a directory, or here.
            ,
            .args = .{ .min = 1, .max = 2, .usage = "[user@]host:<path> [<path>]" },
            .flags = remote_flags,
            .examples =
            \\termancy ssh get alice@example.com:logs/app.log
            ,
            .run = getFile,
        }),
        cli.command(.{
            .name = "put",
            .summary = "Send a file to another machine over SFTP",
            .description =
            \\Connect as "run" does and send the file, under a temporary name until all of it
            \\is there. Without a path, or with one that ends in /, it keeps its name.
            ,
            .args = .{ .min = 2, .max = 2, .usage = "<file> [user@]host:[<path>]" },
            .flags = remote_flags,
            .examples =
            \\termancy ssh put app.tar.gz alice@example.com:releases/
            ,
            .run = putFile,
        }),
        cli.command(.{
            .name = "keygen",
            .summary = "Make an Ed25519 key pair, with ML-DSA-44 or not, as ssh-keygen",
            .flags = keygen_flags,
            .examples =
            \\termancy ssh keygen -f ~/.ssh/id_ed25519
            \\termancy ssh keygen -t mldsa44-ed25519 -f ~/.ssh/id_mldsa44_ed25519
            \\TERMANCY_PASSPHRASE=... termancy ssh keygen -f deploy_key -C deploy
            ,
            .run = keygen,
        }),
        cli.command(.{
            .name = "fingerprint",
            .summary = "Show the fingerprints of public or private keys",
            .args = .{ .min = 1, .max = null, .usage = "<key>..." },
            .flags = file_flags,
            .run = fingerprint,
        }),
        cli.command(.{
            .name = "melt",
            .summary = "Show an Ed25519 private key as 24 words, to write down",
            .description =
            \\Print the key's seed (the whole private key) as 24 BIP 39 words, as Charm's melt
            \\does. Anyone with the words has the key: keep them as you would the key. Restore
            \\the key with `termancy ssh restore`.
            ,
            .args = .{ .min = 1, .max = 1, .usage = "<private key>" },
            .flags = file_flags,
            .run = melt,
        }),
        cli.command(.{
            .name = "restore",
            .summary = "Remake a private key from its 24 words (read from standard input)",
            .flags = restore_flags,
            .examples =
            \\termancy ssh restore -f id_ed25519 < words.txt
            ,
            .run = restore,
        }),
        cli.command(.{
            .name = "sign",
            .summary = "Sign files, as ssh-keygen -Y sign (writes <file>.sig)",
            .args = .{ .min = 1, .max = null, .usage = "<file>..." },
            .flags = sign_flags,
            .run = sign,
        }),
        cli.command(.{
            .name = "verify",
            .summary = "Check a file's signature, as ssh-keygen -Y verify",
            .description =
            \\Check that <file>.sig (or --signature) signs the file in the namespace, and
            \\print the signer's fingerprint. With --signers, the signer must also be one of
            \\the keys in that file; without it, any valid signature passes, so check the
            \\fingerprint printed.
            ,
            .args = .{ .min = 1, .max = 1, .usage = "<file>" },
            .flags = verify_flags,
            .run = verify,
        }),
    },
});

fn readFile(ctx: *cli.Context, path: []const u8) ![]u8 {
    return ctx.readInput(path, 16 << 20);
}

fn readKeyFile(ctx: *cli.Context, path: []const u8) ![]u8 {
    return sys.files.readPrivate(ctx.arena, ctx.io, .cwd(), path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadableByOthers => ctx.fail(
            "{s}: others can read this private key, so it is not used (chmod 600 it, or make " ++
                "another if they may have)",
            .{path},
        ),
        else => ctx.fail("{s}: {s}", .{ path, @errorName(err) }),
    };
}

fn readPrivate(
    ctx: *cli.Context,
    path: []const u8,
    passphrase: []const u8,
    comment: ?*[]const u8,
) !keys.KeyPair {
    const unsupported = "only Ed25519 private keys are supported";
    var key = try openKey(ctx, path, passphrase, comment, unsupported);
    if (key == .ed25519) return key.ed25519;
    key.wipe();
    return keyFailed(ctx, path, error.UnsupportedKey, unsupported);
}

/// `readPrivate` for a key to log in with, of any kind.
fn readLoginKey(ctx: *cli.Context, path: []const u8, passphrase: []const u8) !keys.PrivateKey {
    const unsupported = "a private key of a kind or size not supported";
    return openKey(ctx, path, passphrase, null, unsupported);
}

/// The key in `path`, or why not, said.
fn openKey(
    ctx: *cli.Context,
    path: []const u8,
    passphrase: []const u8,
    comment: ?*[]const u8,
    unsupported: []const u8,
) !keys.PrivateKey {
    const text = try readKeyFile(ctx, path);
    defer std.crypto.secureZero(u8, text);
    return unlock(ctx, path, text, passphrase, comment) catch |err| switch (err) {
        error.OutOfMemory,
        error.PassphraseNeeded,
        error.WrongPassphrase,
        error.UnsupportedKey,
        error.InvalidKey,
        => |e| keyFailed(ctx, path, e, unsupported),
        else => err,
    };
}

/// The key in `text`, the contents of `path`. One that needs a passphrase nobody gave is asked
/// for at the terminal.
fn unlock(
    ctx: *cli.Context,
    path: []const u8,
    text: []const u8,
    passphrase: []const u8,
    comment: ?*[]const u8,
) !keys.PrivateKey {
    if (keys.PrivateKey.read(ctx.gpa, text, passphrase, comment, ctx.arena)) |key|
        return key
    else |err| if (err != error.PassphraseNeeded or !canAsk(ctx)) return err;
    for (0..3) |_| {
        try ctx.err.print("Passphrase for {s}: ", .{path});
        const answer = try readHidden(ctx) orelse return error.PassphraseNeeded;
        defer std.crypto.secureZero(u8, answer);
        return keys.PrivateKey.read(ctx.gpa, text, answer, comment, ctx.arena) catch |err|
            switch (err) {
                error.WrongPassphrase, error.PassphraseNeeded => continue,
                else => err,
            };
    }
    return error.WrongPassphrase;
}

/// Asks for the passphrase of a key about to be made, twice; empty for none. Wipe it.
fn newPassphrase(ctx: *cli.Context, path: []const u8) ![]u8 {
    try ctx.err.print("Passphrase for the new key {s} (empty for none): ", .{path});
    // Copied: the next line typed goes where this one is.
    const line = try readHidden(ctx) orelse return ctx.fail("no key made", .{});
    const first = try ctx.arena.dupe(u8, line);
    errdefer std.crypto.secureZero(u8, first);
    std.crypto.secureZero(u8, line);
    if (first.len == 0) return first;
    try ctx.err.writeAll("The same again: ");
    const second = try readHidden(ctx) orelse return ctx.fail("no key made", .{});
    defer std.crypto.secureZero(u8, second);
    if (!sys.security.secure.eql(first, second))
        return ctx.fail("the two are not the same: no key made", .{});
    return first;
}

pub fn canAsk(ctx: *const cli.Context) bool {
    return ctx.interactive and ctx.in != null and ctx.terminal != null;
}

/// A line typed at the terminal, which does not show it; null at the end of input (Ctrl-D).
/// Wipe it once used.
pub fn readHidden(ctx: *cli.Context) !?[]u8 {
    try ctx.err.flush();
    // Never shown because it could not be hidden.
    const saved = term.Terminal.echoOff(ctx.io, ctx.terminal.?) orelse return error.NotATerminal;
    defer {
        term.Terminal.echoRestore(ctx.io, ctx.terminal.?, saved);
        ctx.err.writeByte('\n') catch {};
        ctx.err.flush() catch {};
    }
    const line = try ctx.in.?.takeDelimiter('\n') orelse return null;
    return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
}

fn keyFailed(
    ctx: *cli.Context,
    path: []const u8,
    err: keys.PrivateKey.ReadError,
    unsupported: []const u8,
) (error{OutOfMemory} || cli.Context.Failure) {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PassphraseNeeded => ctx.fail(
            "{s}: encrypted; give the passphrase in $TERMANCY_PASSPHRASE",
            .{path},
        ),
        error.WrongPassphrase => ctx.fail("{s}: wrong passphrase", .{path}),
        error.UnsupportedKey => ctx.fail("{s}: {s}", .{ path, unsupported }),
        error.InvalidKey => ctx.fail(
            "{s}: not an OpenSSH private key (ssh-keygen -p -f rewrites an older one as such)",
            .{path},
        ),
    };
}

/// Writes the key pair to `path` (owner-only) and `path.pub`, and prints the fingerprint.
fn writePair(
    ctx: *cli.Context,
    key: keys.PrivateKey,
    path: []const u8,
    comment: []const u8,
    passphrase: []const u8,
    rounds: u32,
    force: bool,
) !void {
    const cwd = Io.Dir.cwd();
    // Room for the whole: growing would leave copies of the key behind.
    var private: Io.Writer.Allocating = try .initCapacity(ctx.arena, 16 << 10);
    defer std.crypto.secureZero(u8, private.written());
    try key.writePrivate(ctx.gpa, ctx.io, &private.writer, comment, passphrase, rounds);
    const blob = try key.publicBlob(ctx.arena);
    const public_key = keys.PublicKey.parse(blob) catch unreachable;
    var public: Io.Writer.Allocating = .init(ctx.arena);
    try public_key.writeLine(&public.writer, comment);
    try public.writer.writeByte('\n');
    const pub_path = try std.fmt.allocPrint(ctx.arena, "{s}.pub", .{path});
    const how: sys.files.WriteOptions = .{ .permissions = sys.files.private_file };
    (if (force)
        sys.files.writeAtomic(ctx.io, cwd, path, private.written(), how)
    else
        sys.files.create(ctx.io, cwd, path, private.written(), how)) catch |err|
        return if (err == error.PathAlreadyExists)
            ctx.fail("{s} exists (--force replaces it)", .{path})
        else
            ctx.fail("{s}: {s}", .{ path, @errorName(err) });
    sys.files.writeAtomic(ctx.io, cwd, pub_path, public.written(), .{}) catch |err|
        return ctx.fail("{s}: {s}", .{ pub_path, @errorName(err) });
    var fp: [50]u8 = undefined;
    const line = public.written()[0 .. public.written().len - 1];
    if (passphrase.len == 0) ctx.warn(
        "{s} is not encrypted: whoever can read it can use it ($TERMANCY_PASSPHRASE encrypts it)",
        .{path},
    );
    try ctx.out.print("{s}\n{s} {s}\n", .{ line, public_key.fingerprint(&fp), path });
}

/// The machine's name, as `ssh-keygen` puts it in a comment; "localhost" when unknown.
fn hostName(ctx: *cli.Context, buffer: *[256]u8) []const u8 {
    const os = builtin.os.tag;
    if (os == .windows) return ctx.environ.get("COMPUTERNAME") orelse "localhost";
    if (os == .wasi) return "localhost";
    return std.posix.gethostname(buffer[0..std.posix.HOST_NAME_MAX]) catch "localhost";
}

fn keygen(ctx: *cli.Context, flags: KeygenFlags) !void {
    const comment = flags.comment orelse comment: {
        const user = ctx.environ.get("USER") orelse ctx.environ.get("USERNAME") orelse "user";
        var host_buffer: [256]u8 = undefined;
        const host = hostName(ctx, &host_buffer);
        break :comment try std.fmt.allocPrint(ctx.arena, "{s}@{s}", .{ user, host });
    };
    const path = flags.file orelse switch (flags.type) {
        .ed25519 => "id_ed25519",
        .@"mldsa44-ed25519" => "id_mldsa44_ed25519",
    };
    const passphrase = if (flags.passphrase.len > 0 or !canAsk(ctx))
        flags.passphrase
    else asked: {
        // Before the questions, not after them.
        if (!flags.force) if (Io.Dir.cwd().access(ctx.io, path, .{})) |_|
            return ctx.fail("{s} exists (--force replaces it)", .{path})
        else |_| {};
        break :asked try newPassphrase(ctx, path);
    };
    defer if (flags.passphrase.len == 0) std.crypto.secureZero(u8, @constCast(passphrase));
    try writePair(
        ctx,
        switch (flags.type) {
            .ed25519 => .{ .ed25519 = .generate(ctx.io) },
            .@"mldsa44-ed25519" => .{ .mldsa44_ed25519 = .generate(ctx.io) },
        },
        path,
        comment,
        passphrase,
        flags.rounds,
        flags.force,
    );
}

fn fingerprint(ctx: *cli.Context, flags: FileFlags) !void {
    for (ctx.args) |path| {
        const text = try readFile(ctx, path);
        var fp: [50]u8 = undefined;
        if (std.mem.indexOf(u8, text, "PRIVATE KEY") != null) {
            var comment: []const u8 = "";
            const kp = try readPrivate(ctx, path, flags.passphrase, &comment);
            const blob = kp.publicBlob();
            const key = keys.PublicKey.parse(&blob) catch unreachable;
            try ctx.out.print("{s} {f} ({s})\n", .{
                key.fingerprint(&fp), sys.plain.shown(comment, .{}), path,
            });
            continue;
        }
        const list = try keys.parseAuthorizedKeys(ctx.arena, text);
        if (list.len == 0) return ctx.fail("{s}: no public keys", .{path});
        for (list) |entry| try ctx.out.print("{s} {f} ({s})\n", .{
            entry.key.fingerprint(&fp),
            sys.plain.shown(entry.comment, .{}),
            entry.key.algorithm(),
        });
    }
}

fn melt(ctx: *cli.Context, flags: FileFlags) !void {
    const kp = try readPrivate(ctx, ctx.args[0], flags.passphrase, null);
    var seed = kp.seed();
    defer std.crypto.secureZero(u8, &seed);
    var words: [24][]const u8 = undefined;
    const list = mnemonic.encode(&seed, &words);
    for (list, 0..) |word, i| {
        try ctx.out.writeAll(word);
        try ctx.out.writeByte(if (i % 6 == 5) '\n' else ' ');
    }
}

fn restore(ctx: *cli.Context, flags: RestoreFlags) !void {
    const words = try ctx.readInput("-", 4096);
    defer std.crypto.secureZero(u8, words);
    var seed: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    mnemonic.decode(words, &seed) catch |err| return ctx.fail("{s}", .{switch (err) {
        error.UnknownWord => "a word is not on the BIP 39 list",
        error.WrongLength => "give the key's 24 words",
        error.BadChecksum => "the words do not check out: one is wrong, or out of order",
    }});
    try writePair(
        ctx,
        .{ .ed25519 = .fromSeed(seed) },
        flags.file,
        flags.comment,
        flags.passphrase,
        16,
        flags.force,
    );
}

fn sign(ctx: *cli.Context, flags: SignFlags) !void {
    const kp = try readPrivate(ctx, flags.key, flags.passphrase, null);
    for (ctx.args) |path| {
        const data = try readFile(ctx, path);
        var out: Io.Writer.Allocating = .init(ctx.arena);
        try keys.signMessage(ctx.gpa, &out.writer, kp, flags.namespace, data);
        const sig_path = try std.fmt.allocPrint(ctx.arena, "{s}.sig", .{path});
        sys.files.writeAtomic(ctx.io, Io.Dir.cwd(), sig_path, out.written(), .{}) catch |err|
            return ctx.fail("{s}: {s}", .{ sig_path, @errorName(err) });
        try ctx.err.print("wrote {s}\n", .{sig_path});
    }
}

fn verify(ctx: *cli.Context, flags: VerifyFlags) !void {
    const path = ctx.args[0];
    const data = try readFile(ctx, path);
    const sig_path = flags.signature orelse try std.fmt.allocPrint(ctx.arena, "{s}.sig", .{path});
    const armored = try readFile(ctx, sig_path);
    const signer = keys.verifySignedMessage(
        ctx.gpa,
        armored,
        flags.namespace,
        data,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadSignature => return ctx.fail(
            "{s}: the signature does not match (or is for another namespace)",
            .{path},
        ),
        error.UnsupportedKey => return ctx.fail(
            "{s}: signed with a key of a kind not supported",
            .{sig_path},
        ),
        else => return ctx.fail("{s}: not an SSH signature", .{sig_path}),
    };
    const key = signer.key() orelse
        return ctx.fail("{s}: the signing key is too large", .{sig_path});
    var fp: [50]u8 = undefined;
    if (flags.signers) |signers_path| {
        const allowed = try keys.parseAuthorizedKeys(ctx.arena, try readFile(ctx, signers_path));
        const now = Io.Timestamp.now(ctx.io, .real).toSeconds();
        const zone = sys.timezone.local(ctx.arena, ctx.io, ctx.environ.get("TZ"));
        // As ssh-keygen -Y verify: any line for the key whose options allow it will do.
        var refused: ?SignerError = null;
        for (allowed) |a| if (a.key.eql(key)) {
            const signer_line = parseSigner(a);
            checkSigner(signer_line.options, flags.namespace, now, &zone) catch |err| {
                refused = err;
                continue;
            };
            try ctx.out.print("good signature by {f} ({s})\n", .{
                sys.plain.shown(signer_line.principals, .{}),
                key.fingerprint(&fp),
            });
            return;
        };
        if (refused) |err| return ctx.fail("{s}: signed by {s}, but {s} {s}", .{
            path,
            key.fingerprint(&fp),
            signers_path,
            switch (err) {
                error.CertAuthority => "trusts it only as a certificate authority, " ++
                    "and certificates are not supported",
                error.UnknownOption => "gives it an option allowed_signers does not have",
                error.InvalidTime => "gives it a valid-after or valid-before that is not a time",
                error.WrongNamespace => "does not allow it this namespace",
                error.NotYetValid => "does not allow it yet (valid-after)",
                error.Expired => "no longer allows it (valid-before)",
            },
        });
        return ctx.fail("{s}: signed by {s}, which is not in {s}", .{
            path,
            key.fingerprint(&fp),
            signers_path,
        });
    }
    try ctx.out.print(
        "good signature by {s} (not checked against a list of signers)\n",
        .{key.fingerprint(&fp)},
    );
}

/// An allowed_signers line: `principals [options] key`. An authorized_keys line (no
/// principals, a comment after the key) names the signer by its comment instead.
const SignerLine = struct { principals: []const u8, options: []const u8 };

fn parseSigner(a: keys.Authorized) SignerLine {
    if (a.comment.len > 0 and a.options.len == 0) return .{ .principals = a.comment, .options = "" };
    var i: usize = 0;
    var quoted = false;
    while (i < a.options.len and (quoted or (a.options[i] != ' ' and a.options[i] != '\t'))) : (i += 1) {
        if (a.options[i] == '"') quoted = !quoted;
    }
    return .{
        .principals = std.mem.trim(u8, a.options[0..i], "\""),
        .options = std.mem.trim(u8, a.options[i..], " \t"),
    };
}

const SignerError = error{
    CertAuthority,
    UnknownOption,
    InvalidTime,
    WrongNamespace,
    NotYetValid,
    Expired,
};

/// Whether an allowed_signers line's `options` let its key sign in `namespace` at `now`
/// (seconds since the epoch), as ssh-keygen -Y verify decides: `namespaces="a,b*"`
/// (patterns, `!` to exclude), `valid-after=` and `valid-before=` (YYYYMMDD[HHMM[SS]][Z]).
/// `cert-authority` and unknown options refuse, as certificates are not supported.
fn checkSigner(
    options: []const u8,
    namespace: []const u8,
    now: i64,
    zone: *const sys.timezone.Zone,
) SignerError!void {
    var i: usize = 0;
    while (i < options.len) {
        const start = i;
        var quoted = false;
        while (i < options.len and (quoted or options[i] != ',')) : (i += 1) {
            if (options[i] == '"') quoted = !quoted;
        }
        const option = options[start..i];
        i += 1;
        const eq = std.mem.indexOfScalar(u8, option, '=');
        const name = option[0 .. eq orelse option.len];
        const value = if (eq) |e| std.mem.trim(u8, option[e + 1 ..], "\"") else "";
        if (std.ascii.eqlIgnoreCase(name, "cert-authority") and eq == null) {
            return error.CertAuthority;
        } else if (eq == null) {
            return error.UnknownOption;
        } else if (std.ascii.eqlIgnoreCase(name, "namespaces")) {
            if (!patternListMatches(value, namespace)) return error.WrongNamespace;
        } else if (std.ascii.eqlIgnoreCase(name, "valid-after")) {
            if (now < (try parseTime(value)).in(zone)) return error.NotYetValid;
        } else if (std.ascii.eqlIgnoreCase(name, "valid-before")) {
            if (now > (try parseTime(value)).in(zone)) return error.Expired;
        } else return error.UnknownOption;
    }
}

/// Whether a comma-separated pattern list takes `text`: a pattern matches and no `!`
/// pattern does, as OpenSSH's match_pattern_list (case kept).
fn patternListMatches(list: []const u8, text: []const u8) bool {
    var matched = false;
    var patterns = std.mem.splitScalar(u8, list, ',');
    while (patterns.next()) |pattern| {
        if (pattern.len > 0 and pattern[0] == '!') {
            if (glob(pattern[1..], text, false)) return false;
        } else if (glob(pattern, text, false)) matched = true;
    }
    return matched;
}

/// A time in an allowed_signers line: seconds since the epoch, as if UTC.
const SignerTime = struct {
    seconds: i64,
    utc: bool,

    /// The seconds since the epoch, one without Z being local time.
    fn in(t: SignerTime, zone: *const sys.timezone.Zone) i64 {
        if (t.utc) return t.seconds;
        // The offset there is then, which may not be the one there would be were it UTC.
        const near = t.seconds - zone.at(t.seconds).seconds;
        return t.seconds - zone.at(near).seconds;
    }
};

/// YYYYMMDD, YYYYMMDDHHMM, or YYYYMMDDHHMMSS, then Z for UTC.
fn parseTime(text: []const u8) error{InvalidTime}!SignerTime {
    const utc = std.mem.endsWith(u8, text, "Z") or std.mem.endsWith(u8, text, "z");
    const digits = if (utc) text[0 .. text.len - 1] else text;
    if (digits.len != 8 and digits.len != 12 and digits.len != 14) return error.InvalidTime;
    var fields: [6]u32 = .{ 0, 0, 0, 0, 0, 0 };
    for (&fields, 0..) |*f, n| {
        const at = if (n == 0) 0 else 2 + 2 * n;
        const len: usize = if (n == 0) 4 else 2;
        if (at + len > digits.len) break;
        f.* = std.fmt.parseInt(u32, digits[at..][0..len], 10) catch return error.InvalidTime;
    }
    const year, const month, const day, const hour, const minute, const second = fields;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59)
        return error.InvalidTime;
    const days = sys.timezone.daysFromCivil(year, @intCast(month), @intCast(day));
    return .{ .seconds = days * 86400 + hour * 3600 + minute * 60 + second, .utc = utc };
}

test parseTime {
    try std.testing.expectEqual(0, (try parseTime("19700101Z")).seconds);
    try std.testing.expectEqual(951782400, (try parseTime("20000229Z")).seconds);
    const full = try parseTime("20300102030405Z");
    try std.testing.expectEqual(1893553445, full.seconds);
    try std.testing.expect(full.utc);
    try std.testing.expect(!(try parseTime("203001020304")).utc);
    try std.testing.expectError(error.InvalidTime, parseTime("2030"));
    try std.testing.expectError(error.InvalidTime, parseTime("20301301Z"));
    try std.testing.expectError(error.InvalidTime, parseTime("2030010x"));
}

test checkSigner {
    const now = (try parseTime("20260601Z")).seconds;
    const utc: sys.timezone.Zone = .utc;
    try checkSigner("", "file", now, &utc);
    try checkSigner("namespaces=\"git,file\"", "file", now, &utc);
    try checkSigner("namespaces=\"f*\"", "file", now, &utc);
    try std.testing.expectError(error.WrongNamespace, checkSigner("namespaces=\"git\"", "file", now, &utc));
    try std.testing.expectError(error.WrongNamespace, checkSigner("namespaces=\"*,!file\"", "file", now, &utc));
    try checkSigner("valid-after=\"20260101Z\",valid-before=\"20270101Z\"", "file", now, &utc);
    try std.testing.expectError(error.NotYetValid, checkSigner("valid-after=20260602Z", "file", now, &utc));
    try std.testing.expectError(error.Expired, checkSigner("valid-before=20260531Z", "file", now, &utc));
    // Local times: midnight there was at 22:00 UTC.
    const berlin = "CET-1CEST,M3.5.0,M10.5.0/3";
    const there: sys.timezone.Zone = .{ .rule = try .parse(berlin) };
    try std.testing.expectEqual(now - 7200, (try parseTime("20260601")).in(&there));
    try std.testing.expectEqual(now, (try parseTime("20260601")).in(&utc));
    try checkSigner("valid-after=20260601", "file", now - 7200, &there);
    const early = checkSigner("valid-after=20260601", "file", now - 7201, &there);
    try std.testing.expectError(error.NotYetValid, early);
    const late = checkSigner("valid-before=20260601", "file", now - 7199, &there);
    try std.testing.expectError(error.Expired, late);
    try std.testing.expectError(error.InvalidTime, checkSigner("valid-before=soon", "file", now, &utc));
    try std.testing.expectError(error.CertAuthority, checkSigner("cert-authority", "file", now, &utc));
    try std.testing.expectError(error.UnknownOption, checkSigner("from=\"10.0.0.1\"", "file", now, &utc));
    try std.testing.expectError(error.UnknownOption, checkSigner("restrict", "file", now, &utc));
}

/// A server logged in to, and those it is reached through.
const Remote = struct {
    /// The host as the user gave it.
    host: []const u8,
    agent: ?*sys.ssh.Agent = null,
    /// In the order they were connected; the last is the host.
    hops: std.ArrayList(*sys.ssh.Client) = .empty,
    forwards: Forwards = .{},

    const Forwards = struct {
        /// Who is told of forwarded connections that fail.
        failure: ?sys.ssh.Client.ForwardFailure = null,
        max_channels: u32 = sys.ssh.connection.default_max_channels,
    };

    fn open(ctx: *cli.Context, target: []const u8, flags: RemoteFlags) !Remote {
        return openWith(ctx, target, flags, .{});
    }

    /// `open`, to forward ports as well.
    fn openWith(
        ctx: *cli.Context,
        target: []const u8,
        flags: RemoteFlags,
        forwards: Forwards,
    ) !Remote {
        const at = std.mem.lastIndexOfScalar(u8, target, '@');
        const host = if (at) |i| target[i + 1 ..] else target;
        const given_user = if (at) |i| target[0..i] else null;
        const local_user = ctx.environ.get("USER") orelse ctx.environ.get("USERNAME");
        const home = ctx.environ.get("HOME") orelse ctx.environ.get("USERPROFILE") orelse "";

        var hosts: []const sys.ssh.config.Host = &.{.{
            .alias = host,
            .hostname = host,
            .port = flags.port,
            .user = given_user orelse local_user orelse "",
            .identity_files = &.{},
            .identities_only = false,
            .known_hosts_files = null,
            .strict_host_key_checking = .yes,
            .jumps = &.{},
            .ignored = &.{},
        }};
        if (flags.config) |path| {
            var problem: sys.ssh.config.Problem = .{};
            hosts = sys.ssh.config.route(ctx.arena, ctx.io, .{
                .path = path,
                .host = host,
                .user = given_user,
                .port = if (ctx.isSet("port")) flags.port else null,
                .home = home,
                .local_user = local_user orelse "",
                .problem = &problem,
            }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Unsupported => ctx.fail("{f}: not supported, and needed here", .{problem}),
                error.InvalidConfig => ctx.fail("{f}: not valid", .{problem}),
                error.UnsafeName => ctx.fail(
                    "{f}: the host or user name has characters a shell could take for a command",
                    .{problem},
                ),
                else => ctx.fail("{s}: {t}", .{ path, err }),
            };
        }
        var remote: Remote = .{ .host = host, .forwards = forwards };
        errdefer remote.close();
        // An agent that cannot be reached is passed over, as ssh does.
        const agent_path = ctx.environ.get("SSH_AUTH_SOCK") orelse sys.ssh.Agent.default_path;
        if (agent_path) |sock|
            remote.agent = sys.ssh.Agent.connect(ctx.gpa, ctx.io, sock) catch null;
        for (hosts) |hop| {
            if (hop.user.len == 0) return ctx.fail("give the user: user@{s}", .{hop.alias});
            for (hop.ignored) |ignored| ctx.warn("{f}: not followed", .{ignored});
            try remote.hops.append(ctx.arena, try remote.connect(ctx, hop, flags, home));
        }
        return remote;
    }

    fn close(remote: *Remote) void {
        while (remote.hops.pop()) |client| client.close();
        if (remote.agent) |agent| agent.close();
    }

    fn last(remote: *const Remote) *sys.ssh.Client {
        return remote.hops.items[remote.hops.items.len - 1];
    }

    /// Connects to `hop` through the last one, or directly if it is the first.
    fn connect(
        remote: *Remote,
        ctx: *cli.Context,
        hop: sys.ssh.config.Host,
        flags: RemoteFlags,
        home: []const u8,
    ) !*sys.ssh.Client {
        const agent = if (hop.identities_only) null else remote.agent;
        const host = hop.hostname;
        const own_paths: []const []const u8 = if (flags.known_hosts) |path|
            &.{path}
        else
            hop.known_hosts_files orelse
                &.{try std.fs.path.join(ctx.arena, &.{ home, ".ssh", "known_hosts" })};
        const global_paths: []const []const u8 = if (flags.known_hosts != null)
            &.{}
        else
            hop.global_known_hosts_files orelse globals: {
                const find = sys.ssh.known_hosts.globalPath;
                const path = try find(ctx.arena, ctx.environ, builtin.os.tag);
                break :globals if (path) |p| &.{p} else &.{};
            };
        const both = [_][]const []const u8{ own_paths, global_paths };
        const known_paths = try std.mem.concat(ctx.arena, []const u8, &both);
        if (known_paths.len == 0)
            return ctx.fail("{s}: no known_hosts file to check its key with", .{host});
        const known_names = try std.mem.join(ctx.arena, " or ", known_paths);
        var identities: std.ArrayList(keys.PrivateKey) = .empty;
        var defaults: std.ArrayList(keys.PrivateKey) = .empty;
        defer for ([_][]keys.PrivateKey{ identities.items, defaults.items }) |list|
            for (list) |*key| key.wipe();
        var certificates: std.ArrayList([]const u8) = .empty;
        for (hop.certificate_files) |path| if (!try addCertificate(ctx, path, &certificates))
            ctx.warn("{s}: no certificate in it", .{path});
        if (flags.identity) |path| {
            _ = try addCertificate(ctx, try besideKey(ctx, path), &certificates);
            try identities.append(ctx.arena, try readLoginKey(ctx, path, flags.passphrase));
        }
        for (hop.identity_files) |path| {
            _ = try addCertificate(ctx, try besideKey(ctx, path), &certificates);
            // As ssh does, one that is not there or will not open is passed over.
            // An agent likely holds one with a passphrase: that is not asked for then.
            const ask = agent == null;
            const key = tryPrivate(ctx, path, flags.passphrase, ask) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                error.FileNotFound => continue,
                error.ReadableByOthers => continue,
                else => {
                    ctx.warn("{s}: {t}: not tried", .{ path, err });
                    continue;
                },
            };
            try identities.append(ctx.arena, key);
        }
        if (identities.items.len == 0 and hop.identity_files.len == 0) {
            var closed: ?[]const u8 = null;
            for ([_][]const u8{
                "id_rsa",             "id_ecdsa",    "id_ed25519",
                "id_mldsa44_ed25519", "id_ecdsa_sk", "id_ed25519_sk",
            }) |name| {
                const path = try std.fs.path.join(ctx.arena, &.{ home, ".ssh", name });
                _ = try addCertificate(ctx, try besideKey(ctx, path), &certificates);
                const key = tryPrivate(ctx, path, flags.passphrase, false) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    error.FileNotFound => continue,
                    else => {
                        closed = path;
                        continue;
                    },
                };
                try defaults.append(ctx.arena, key);
            }
            // One that will not open is skipped if there are others, or an agent (which
            // likely holds it); else what is wrong with it is said.
            if (closed) |path| if (defaults.items.len == 0 and agent == null)
                try defaults.append(ctx.arena, try readLoginKey(ctx, path, flags.passphrase));
        }
        var verifier: sys.ssh.known_hosts.Verifier = .{
            .gpa = ctx.gpa,
            .io = ctx.io,
            .path = if (own_paths.len > 0) own_paths[0] else null,
            .more_paths = known_paths[@min(own_paths.len, 1)..],
            .host = host,
            .port = hop.port,
            .hash = hop.hash_known_hosts,
            .policy = if (flags.accept_new)
                .accept_new
            else
                hop.strict_host_key_checking.policy(),
        };
        const known = verifier.read() catch |err|
            return if (err == error.OutOfMemory) err else ctx.fail(
                "{s}: cannot read {s}: {t}",
                .{ host, known_names, err },
            );
        defer ctx.gpa.free(known);
        const all = sys.ssh.transport.host_key_algorithms;
        // The client reads it again whenever it changes keys.
        const preference = try ctx.arena.alloc([]const u8, 2 * all.len);
        var asker: Asker = .{ .ctx = ctx, .user = hop.user, .host = host };
        var config: sys.ssh.Client.Config = .{
            .user = hop.user,
            .kex_algorithms = if (flags.post_quantum)
                &sys.ssh.transport.post_quantum_kex
            else
                hop.kex_algorithms,
            .identities = identities.items,
            .agent = agent,
            .default_identities = defaults.items,
            .security_key = .{ .context = ctx, .sign = signTouched },
            .certificates = certificates.items,
            .interactive = if (canAsk(ctx))
                .{ .context = &asker, .answer = Asker.answer }
            else
                null,
            .verify_host_key = sys.ssh.known_hosts.Verifier.check,
            .verify_host_certificate = sys.ssh.known_hosts.Verifier.checkCertificate,
            .context = &verifier,
            .forward_failure = remote.forwards.failure,
            .max_channels = remote.forwards.max_channels,
            .host_key_algorithms = sys.ssh.known_hosts.algorithms(
                known,
                host,
                hop.port,
                &all,
                preference,
            ),
        };
        const limit: ?Io.Duration =
            if (hop.connect_timeout) |seconds| .fromSeconds(seconds) else null;
        if (limit) |l| config.login_timeout = l;
        const connected = if (remote.hops.items.len > 0)
            remote.last().connectThrough(host, hop.port, config)
        else if (hop.proxy_command) |proxy|
            sys.ssh.Client.connectProxyCommand(ctx.gpa, ctx.io, proxy, ctx.environ, config)
        else connected: {
            const stream = sys.ssh.connection.dialWithin(ctx.io, host, hop.port, limit) catch |err|
                return ctx.fail("{s}:{d}: {s}", .{ host, hop.port, @errorName(err) });
            break :connected sys.ssh.Client.connect(ctx.gpa, ctx.io, stream, config);
        };
        const new = connected catch |err| return switch (err) {
            error.HostKeyRejected => switch (verifier.found) {
                .unknown => if (verifier.certificate_problem) |problem| ctx.fail(
                    "{s}: the host's certificate is not accepted ({t}), and its key {s} is " ++
                        "not in {s}",
                    .{ host, problem, verifier.fingerprint, known_names },
                ) else if (own_paths.len == 0) ctx.fail(
                    "{s}: unknown host key {s}: not in {s}",
                    .{ host, verifier.fingerprint, known_names },
                ) else ctx.fail(
                    "{s}: unknown host key {s}; check it, then run again with --accept-new " ++
                        "to record it in {s}",
                    .{ host, verifier.fingerprint, own_paths[0] },
                ),
                .changed => ctx.fail(
                    "{s}: the host key changed (now {s}): someone may be in between. If the " ++
                        "change is expected, remove the old key from {s}",
                    .{ host, verifier.fingerprint, known_names },
                ),
                .revoked => ctx.fail("{s}: the host key {s} is revoked", .{
                    host,
                    verifier.fingerprint,
                }),
                .known => ctx.fail("{s}: cannot read {s}", .{ host, known_names }),
            },
            error.AuthenticationFailed => ctx.fail("{s}@{s}: login refused", .{ hop.user, host }),
            error.KeyExchangeFailed => ctx.fail("{s}: no key exchange, host key, or cipher in " ++
                "common{s}", .{ host, if (flags.post_quantum)
                " (--post-quantum leaves only mlkem768x25519-sha256)"
            else
                "" }),
            error.Timeout => ctx.fail("{s}: no answer in time", .{host}),
            else => ctx.fail("{s}: {s}", .{ host, @errorName(err) }),
        };
        if (hop.warn_weak_crypto and !new.postQuantum()) ctx.warn(
            "{s}: the key exchange ({s}) is not post-quantum: who records this connection may " ++
                "read it later, with a quantum computer. The server may need an update",
            .{ host, new.transport.kex },
        );
        if (verifier.added) ctx.warn("added {s} ({s}) to {s}", .{
            host,
            verifier.fingerprint,
            own_paths[0],
        });
        return new;
    }
};

/// The certificate file `ssh-keygen -s` writes for the key in `path`.
fn besideKey(ctx: *cli.Context, path: []const u8) ![]const u8 {
    return std.mem.concat(ctx.arena, u8, &.{ path, "-cert.pub" });
}

/// Adds the certificate in the file `path` to `list`, if there is one.
fn addCertificate(
    ctx: *cli.Context,
    path: []const u8,
    list: *std.ArrayList([]const u8),
) error{ OutOfMemory, Canceled }!bool {
    const limit: Io.Limit = .limited(1 << 20);
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, limit) catch |err|
        switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return false,
        };
    const blob = try sys.ssh.certificate.parseLine(ctx.arena, text) orelse return false;
    try list.append(ctx.arena, blob);
    return true;
}

/// Asks at the terminal what a server asks.
const Asker = struct {
    ctx: *cli.Context,
    user: []const u8,
    host: []const u8,

    fn answer(
        context: ?*anyopaque,
        challenge: sys.ssh.Client.Challenge,
        answers: *sys.ssh.Client.Answers,
    ) anyerror!void {
        const a: *Asker = @ptrCast(@alignCast(context.?));
        const out = a.ctx.err;
        for ([_][]const u8{ challenge.name, challenge.instruction }) |text|
            if (text.len > 0) try out.print("{f}\n", .{sys.plain.shown(text, .{})});
        for (challenge.prompts) |p| {
            // Who asks, as ssh says it: the rest is the server's text.
            try out.print("({s}@{s}) {f}", .{ a.user, a.host, sys.plain.shown(p.text, .{}) });
            try out.flush();
            const line = (if (p.echo)
                try a.ctx.in.?.takeDelimiter('\n')
            else
                try readHidden(a.ctx)) orelse return error.EndOfStream;
            defer std.crypto.secureZero(u8, line);
            try answers.add(std.mem.trimEnd(u8, line, "\r"));
        }
    }
};

/// Has the security key that holds `key` sign; `Client.SecurityKeySigner.sign`.
fn signTouched(
    context: ?*anyopaque,
    gpa: Allocator,
    key: *const keys.SecurityKey,
    data: []const u8,
) anyerror![]u8 {
    const ctx: *cli.Context = @ptrCast(@alignCast(context.?));
    switch (builtin.os.tag) {
        .linux, .macos => {},
        .windows => return key.signHello(gpa, data, .{}) catch |err| switch (err) {
            error.NotAllowed,
            error.Unavailable,
            error.Failed,
            => |e| passkey.helloFailed(ctx, e),
            else => passkey.keyFailed(ctx, err),
        },
        else => return ctx.fail("a security key cannot be asked on this system yet", .{}),
    }
    const opened = try passkey.openKeys(ctx);
    defer for (opened) |*device| device.close();
    const devices = try ctx.arena.alloc(sys.ctap.Device, opened.len);
    for (devices, opened) |*device, *hid| device.* = hid.device();
    var channel = key.find(gpa, ctx.io, devices) catch |err| return switch (err) {
        error.NoCredentials, error.Undecided, error.UnsupportedKey => passkey.keyFailed(ctx, err),
        else => passkey.noChannel(ctx, err),
    };
    try passkey.sayTouch(ctx, null);
    const pin = ctx.environ.get("TERMANCY_FIDO_PIN") orelse "";
    return passkey.withPin(ctx, pin, keys.SecurityKey.sign, .{ key, gpa, &channel, data });
}

/// `readPrivate` for a key that may be done without.
fn tryPrivate(
    ctx: *cli.Context,
    path: []const u8,
    passphrase: []const u8,
    ask: bool,
) !keys.PrivateKey {
    const text = sys.files.readPrivate(ctx.arena, ctx.io, .cwd(), path) catch |err| {
        if (err == error.ReadableByOthers)
            ctx.warn("{s}: others can read this private key: not used", .{path});
        return err;
    };
    defer std.crypto.secureZero(u8, text);
    if (ask) return unlock(ctx, path, text, passphrase, null);
    return keys.PrivateKey.read(ctx.gpa, text, passphrase, null, ctx.arena);
}

/// `[user@]host:path`, the host in brackets if it is an IPv6 address.
fn splitRemote(ctx: *cli.Context, text: []const u8) !struct { []const u8, []const u8 } {
    // An `@` or `:` further on is the path's.
    const mark = std.mem.indexOfAny(u8, text, "@:") orelse text.len;
    const user_end = if (mark < text.len and text[mark] == '@') mark + 1 else 0;
    if (std.mem.startsWith(u8, text[user_end..], "[")) {
        if (std.mem.indexOf(u8, text, "]:")) |end| return .{
            try std.mem.concat(ctx.arena, u8, &.{
                text[0..user_end], text[user_end + 1 .. end],
            }),
            text[end + 2 ..],
        };
    } else if (std.mem.indexOfScalarPos(u8, text, user_end, ':')) |colon| {
        if (colon > user_end) return .{ text[0..colon], text[colon + 1 ..] };
    }
    return ctx.usageError("{s}: not [user@]host:path", .{text});
}

fn getFile(ctx: *cli.Context, flags: RemoteFlags) !void {
    const target, const path = try splitRemote(ctx, ctx.args[0]);
    const name = std.fs.path.basenamePosix(path);
    if (name.len == 0) return ctx.usageError("{s}: give the file's path", .{ctx.args[0]});
    var to = if (ctx.args.len > 1) ctx.args[1] else name;
    if (Io.Dir.cwd().statFile(ctx.io, to, .{})) |st| {
        if (st.kind == .directory) to = try std.fs.path.join(ctx.arena, &.{ to, name });
    } else |_| {}
    var remote: Remote = try .open(ctx, target, flags);
    defer remote.close();
    var sftp = remote.last().sftp() catch |err|
        return ctx.fail("{s}: no SFTP: {t}", .{ remote.host, err });
    defer sftp.close();
    sftp.get(path, .cwd(), to, .{ .progress = progressTo(ctx) }) catch |err|
        return ctx.fail("{s}: {t}", .{ ctx.args[0], err });
}

fn putFile(ctx: *cli.Context, flags: RemoteFlags) !void {
    const from = ctx.args[0];
    const target, const path = try splitRemote(ctx, ctx.args[1]);
    const named = path.len > 0 and path[path.len - 1] != '/';
    const to = if (named)
        path
    else
        try std.mem.concat(ctx.arena, u8, &.{ path, std.fs.path.basename(from) });
    var remote: Remote = try .open(ctx, target, flags);
    defer remote.close();
    var sftp = remote.last().sftp() catch |err|
        return ctx.fail("{s}: no SFTP: {t}", .{ remote.host, err });
    defer sftp.close();
    sftp.put(.cwd(), from, to, .{ .progress = progressTo(ctx) }) catch |err|
        return ctx.fail("{s} to {s}: {t}", .{ from, ctx.args[1], err });
}

/// For a client of `mcp`: how far a transfer is.
fn progressTo(ctx: *cli.Context) sys.ssh.SftpClient.Progress {
    return .{ .context = ctx, .report = struct {
        fn report(context: ?*anyopaque, done: u64, total: ?u64) void {
            const to: *cli.Context = @ptrCast(@alignCast(context));
            to.progress(done, total, "");
        }
    }.report };
}

/// The ports forwarded while a command runs, or for their own sake.
const Tunnel = struct {
    ctx: *cli.Context,
    remote: *Remote,
    /// The command to run, if any.
    command: []const u8,
    locals: []const Local,
    /// Held to write to the context: connections that fail are told of by other tasks.
    writing: Io.Mutex = .init,

    /// `to` is null for a SOCKS proxy.
    const Local = struct {
        listen: forwarding.Listen,
        to: ?forwarding.Forward,
        listener: Io.net.Server,
    };

    fn run(t: *Tunnel) anyerror!void {
        const io = t.ctx.io;
        const client = t.remote.last();
        var group: Io.Group = .init;
        defer group.cancel(io);
        // First: a server that does not answer cannot hold up the end of the others.
        defer client.hangUp();
        for (t.locals) |*local| try group.concurrent(io, listen, .{ client, local });
        if (t.command.len > 0) return runCommand(t.ctx, t.remote, t.command, &t.writing);
        try client.wait();
        t.writing.lockUncancelable(io);
        defer t.writing.unlock(io);
        t.ctx.fail("{s}: the connection ended", .{t.remote.host}) catch {};
        return t.ctx.exit(255);
    }

    fn listen(client: *sys.ssh.Client, local: *const Local) Io.Cancelable!void {
        var listener = local.listener;
        const ended = if (local.to) |to|
            client.forwardLocal(&listener, to.host, to.host_port)
        else
            client.forwardDynamic(&listener);
        ended catch |err| if (err == error.Canceled) return error.Canceled;
    }

    fn failed(context: ?*anyopaque, host: []const u8, port: u16, err: anyerror) void {
        const t: *Tunnel = @ptrCast(@alignCast(context));
        t.writing.lockUncancelable(t.ctx.io);
        defer t.writing.unlock(t.ctx.io);
        const to: Endpoint = .{ .host = host, .port = port };
        switch (err) {
            error.ChannelRefused => t.ctx.warn(
                "{f}: the server did not connect to it, or does not allow it",
                .{to},
            ),
            error.TooManyChannels => t.ctx.warn(
                "{f}: too many connections at once (see --max-channels)",
                .{to},
            ),
            else => t.ctx.warn("{f}: {t}", .{ to, err }),
        }
        t.ctx.err.flush() catch {};
    }

    const Endpoint = struct {
        host: []const u8,
        port: u16,

        pub fn format(e: Endpoint, w: *Io.Writer) Io.Writer.Error!void {
            try forwarding.writeEndpoint(w, e.host, e.port);
        }
    };
};

fn listenOn(
    io: Io,
    listen: forwarding.Listen,
    address: Io.net.IpAddress,
    out: *[2]Io.net.Server,
) ![]Io.net.Server {
    if (listen.everywhere()) return sys.listenEverywhere(io, listen.port, out);
    out[0] = try sys.listen(io, address);
    return out[0..1];
}

/// Listens where `-L` or `-D` (`flag`) says, before connecting: a port in use is known at once.
/// `to` is as in `Tunnel.Local`.
fn listenFor(
    ctx: *cli.Context,
    flag: []const u8,
    listen: forwarding.Listen,
    to: ?forwarding.Forward,
    locals: *std.ArrayList(Tunnel.Local),
) !void {
    const address = listen.address() orelse
        return ctx.usageError("{s} {s}: not an address to listen on", .{ flag, listen.bind.? });
    var buffer: [2]Io.net.Server = undefined;
    const listeners = listenOn(ctx.io, listen, address, &buffer) catch |err| return switch (err) {
        error.Canceled => |e| e,
        error.AddressInUse => ctx.fail("{f}: the port is in use", .{address}),
        error.AccessDenied => ctx.fail(
            "{f}: not allowed to listen there (ports below 1024 may need root)",
            .{address},
        ),
        error.AddressUnavailable => ctx.fail("{f}: not an address of this machine", .{address}),
        else => ctx.fail("{f}: cannot listen: {t}", .{ address, err }),
    };
    for (listeners) |listener|
        locals.appendAssumeCapacity(.{ .listen = listen, .to = to, .listener = listener });
}

fn runRemote(ctx: *cli.Context, flags: RunFlags) !void {
    const here = flags.local_forward.len + flags.dynamic_forward.len;
    const forwards = here + flags.remote_forward.len;
    if (ctx.passthrough.len == 0 and forwards == 0)
        return ctx.usageError(
            "give a command after --, or a port to forward with -L, -R, or -D",
            .{},
        );
    if (flags.max_channels == 0) return ctx.usageError("--max-channels: at least 1", .{});
    const remote_command = try std.mem.join(ctx.arena, " ", ctx.passthrough);
    var locals: std.ArrayList(Tunnel.Local) = .empty;
    defer for (locals.items) |*local| local.listener.deinit(ctx.io);
    // Two each at most: IPv4 and IPv6.
    try locals.ensureTotalCapacity(ctx.arena, 2 * here);
    for (flags.local_forward) |forward| try listenFor(ctx, "-L", forward.listen, forward, &locals);
    for (flags.dynamic_forward) |listen| try listenFor(ctx, "-D", listen, null, &locals);
    var tunnel: Tunnel = .{
        .ctx = ctx,
        .remote = undefined,
        .command = remote_command,
        .locals = locals.items,
    };
    var remote: Remote = try .openWith(ctx, ctx.args[0], flags.remote, .{
        .failure = .{ .context = &tunnel, .report = Tunnel.failed },
        .max_channels = flags.max_channels,
    });
    tunnel.remote = &remote;
    defer remote.close();
    if (forwards == 0) {
        return runCommand(ctx, &remote, remote_command, &tunnel.writing);
    }
    const alone = ctx.passthrough.len == 0;
    for (locals.items) |local| {
        if (!alone and local.listen.port != 0) continue;
        const at = local.listener.socket.address;
        if (local.to) |to|
            try ctx.err.print("listening on {f} for {f} from {s}\n", .{ at, to, remote.host })
        else
            try ctx.err.print("listening on {f}, a SOCKS proxy from {s}\n", .{ at, remote.host });
    }
    for (flags.remote_forward) |forward| {
        const made = remote.last().forwardRemote(
            forward.listen.remoteAddress(),
            forward.listen.port,
            forward.host,
            forward.host_port,
        ) catch |err| return switch (err) {
            error.Canceled => |e| e,
            error.Refused => ctx.fail(
                "{s}: the server refused to listen on port {d}: it is in use there, or " ++
                    "forwarding is not allowed",
                .{ remote.host, forward.listen.port },
            ),
            else => ctx.fail("{s}: cannot forward port {d}: {t}", .{
                remote.host, forward.listen.port, err,
            }),
        };
        if (alone or forward.listen.port == 0) try ctx.err.print(
            "{s} listens on port {d} for {f} from here\n",
            .{ remote.host, made.port, forward },
        );
    }
    try ctx.err.flush();
    // Ctrl-C from here on closes what is open; before, there is nothing to put right.
    cli.interrupt.install();
    defer cli.interrupt.uninstall();
    return cli.interrupt.runUntil(ctx.io, &tunnel, Tunnel.run, cli.interrupt.interrupted);
}

/// Runs `command`, shows its output, and exits with its status; `writing` is held for that.
fn runCommand(
    ctx: *cli.Context,
    remote: *Remote,
    remote_command: []const u8,
    writing: *Io.Mutex,
) !void {
    const host = remote.host;
    const client = remote.last();
    const session = client.session() catch |err|
        return ctx.fail("{s}: no session: {s}", .{ host, @errorName(err) });
    defer session.close();
    session.exec(remote_command) catch |err|
        return ctx.fail("{s}: cannot run the command: {s}", .{ host, @errorName(err) });
    session.closeInput();
    while (true) {
        const event = session.read(.none) catch |err| {
            // Interrupted: closing the session must not wait for the server.
            client.hangUp();
            return err;
        };
        const out, const bytes = switch (event) {
            .data => |d| .{ ctx.out, d },
            .stderr => |d| .{ ctx.err, d },
            .closed => break,
            else => continue,
        };
        writing.lockUncancelable(ctx.io);
        defer writing.unlock(ctx.io);
        try out.writeAll(bytes);
        try out.flush();
    }
    const status = session.exitStatus() orelse 255;
    if (status != 0) return ctx.exit(@truncate(@min(status, 255)));
}

test "verify --signers enforces a signer's namespaces and validity" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const join = struct {
        fn f(d: []const u8, name: []const u8) ![]u8 {
            return std.fs.path.join(testing.allocator, &.{ d, name });
        }
    }.f;
    const key = try join(dir, "k");
    defer gpa.free(key);
    const file = try join(dir, "f");
    defer gpa.free(file);
    const signers = try join(dir, "signers");
    defer gpa.free(signers);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "data" });
    const app: cli.App = .{ .root = &@import("../main.zig").root, .completion_command = false };

    const made = try cli.testing.run(app, &.{ "ssh", "keygen", "-f", key, "-C", "a" }, .{});
    defer made.deinit();
    try testing.expectEqual(0, made.status);
    const signed = try cli.testing.run(app, &.{ "ssh", "sign", "-k", key, file }, .{});
    defer signed.deinit();
    try testing.expectEqual(0, signed.status);
    const public = try tmp.dir.readFileAlloc(testing.io, "k.pub", gpa, .unlimited);
    defer gpa.free(public);

    const args = [_][]const u8{ "ssh", "verify", "--signers", signers, file };
    const plain = try std.fmt.allocPrint(gpa, "alice {s}", .{public});
    defer gpa.free(plain);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "signers", .data = plain });
    const good = try cli.testing.run(app, &args, .{});
    defer good.deinit();
    try testing.expectEqual(0, good.status);

    const git_only = try std.fmt.allocPrint(gpa, "alice namespaces=\"git\" {s}", .{public});
    defer gpa.free(git_only);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "signers", .data = git_only });
    const refused = try cli.testing.run(app, &args, .{});
    defer refused.deinit();
    try testing.expectEqual(1, refused.status);
    try testing.expect(std.mem.endsWith(u8, refused.err, "does not allow it this namespace\n"));

    const lines = try std.fmt.allocPrint(
        gpa,
        "alice valid-before=\"20000101Z\" {s}bob namespaces=\"git,file\" {s}",
        .{ public, public },
    );
    defer gpa.free(lines);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "signers", .data = lines });
    const second = try cli.testing.run(app, &args, .{});
    defer second.deinit();
    try testing.expectEqual(0, second.status);
    try testing.expect(std.mem.startsWith(u8, second.out, "good signature by bob ("));

    const ca = try std.fmt.allocPrint(gpa, "alice cert-authority {s}", .{public});
    defer gpa.free(ca);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "signers", .data = ca });
    const as_ca = try cli.testing.run(app, &args, .{});
    defer as_ca.deinit();
    try testing.expectEqual(1, as_ca.status);
}

test splitRemote {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx: cli.Context = undefined;
    ctx.arena = arena.allocator();
    for ([_][3][]const u8{
        .{ "host:a/b", "host", "a/b" },
        .{ "ann@host:", "ann@host", "" },
        .{ "host:a@b:c", "host", "a@b:c" },
        .{ "ann@[::1]:/x", "ann@::1", "/x" },
    }) |case| {
        const target, const path = try splitRemote(&ctx, case[0]);
        try testing.expectEqualStrings(case[1], target);
        try testing.expectEqualStrings(case[2], path);
    }
}

/// A server on the loopback for `ssh run` to log in to.
const TunnelFixture = struct {
    const Server = sys.ssh.Server;
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const io = std.testing.io;

    tmp: std.testing.TmpDir,
    config: Server.Config,
    listener: Io.net.Server = undefined,
    serving: Io.Future(anyerror!void) = undefined,

    fn init(config: struct { local: bool = true, remote: bool = true }) TunnelFixture {
        return .{ .tmp = std.testing.tmpDir(.{}), .config = .{
            .host_key = .fromSeed(@splat(7)),
            .handler = handler,
            .anyone = true,
            .direct_tcpip = if (config.local) allow else null,
            .tcpip_forward = if (config.remote) allow else null,
        } };
    }

    fn start(f: *TunnelFixture) !void {
        f.listener = try loopback.listen(io, .{});
        f.serving = try io.concurrent(serve, .{f});
    }

    fn serve(f: *TunnelFixture) anyerror!void {
        return Server.serve(std.testing.allocator, io, &f.listener, &f.config);
    }

    fn stop(f: *TunnelFixture) void {
        f.serving.cancel(io) catch {};
        f.listener.deinit(io);
        f.tmp.cleanup();
    }

    fn allow(_: ?*anyopaque, _: []const u8, _: []const u8, _: u16) bool {
        return true;
    }

    /// `dial <port>`: connects there and prints the greeting it is sent, or `closed`.
    fn handler(_: ?*anyopaque, s: *Server.Session) anyerror!void {
        const line = s.command orelse return;
        const port = try std.fmt.parseInt(u16, line["dial ".len..], 10);
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = try address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var buffer: [64]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        const greeting = reader.interface.takeDelimiterInclusive('\n') catch "closed\n";
        try s.write(greeting);
        s.exit(4);
    }

    /// Greets one connection.
    fn greet(l: *Io.net.Server) void {
        const stream = l.accept(io) catch return;
        defer stream.close(io);
        var w = stream.writer(io, &.{});
        w.interface.writeAll("hello\n") catch {};
    }

    fn run(f: *TunnelFixture, args: []const []const u8) !cli.testing.Run {
        var buffer: [8]u8 = undefined;
        const port = try std.fmt.bufPrint(&buffer, "{d}", .{f.listener.socket.address.getPort()});
        const all = try std.mem.concat(std.testing.allocator, []const u8, &.{
            &.{ "ssh", "run", "--accept-new", "--known-hosts", "known", "-p", port },
            &.{"ann@127.0.0.1"},
            args,
        });
        defer std.testing.allocator.free(all);
        const app: cli.App = .{ .root = &@import("../main.zig").root, .completion_command = false };
        const env = [_][2][]const u8{.{ "HOME", "/nonexistent" }};
        return cli.testing.run(app, all, .{ .cwd = f.tmp.dir, .env = &env });
    }
};

/// A port nothing listens on, which another program could take meanwhile.
fn freePort() !u16 {
    var listener = try TunnelFixture.loopback.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    return listener.socket.address.getPort();
}

test "ssh run: a command with ports forwarded, both ways" {
    const t = std.testing;
    var f: TunnelFixture = .init(.{});
    try f.start();
    defer f.stop();
    var target = try TunnelFixture.loopback.listen(t.io, .{});
    defer target.deinit(t.io);
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "-L", null },
        .{ "-R", null },
        // A target that is not there: the connection ends, and why is said.
        .{ "-L", "the server did not connect to it, or does not allow it" },
        .{ "-R", "ConnectionRefused" },
    }) |case| {
        var greeting = try t.io.concurrent(TunnelFixture.greet, .{&target});
        defer greeting.cancel(t.io);
        const port = try freePort();
        const to = if (case[1] == null) target.socket.address.getPort() else try freePort();
        var buffers: [2][64]u8 = undefined;
        const spec = try std.fmt.bufPrint(&buffers[0], "{d}:localhost:{d}", .{ port, to });
        const dial = try std.fmt.bufPrint(&buffers[1], "{d}", .{port});
        const r = try f.run(&.{ case[0], spec, "--", "dial", dial });
        defer r.deinit();
        errdefer std.debug.print("{s} {s}: {s}", .{ case[0], spec, r.err });
        try t.expectEqualStrings(if (case[1] == null) "hello\n" else "closed\n", r.out);
        try t.expectEqual(4, r.status);
        if (case[1]) |why| try t.expect(std.mem.indexOf(u8, r.err, why) != null);
    }
}

fn greeted(address: Io.net.IpAddress) !void {
    const io = std.testing.io;
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buffer: [16]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    const line = try reader.interface.takeDelimiterInclusive('\n');
    try std.testing.expectEqualStrings("hello\n", line);
}

/// Connects to `address` until it is answered with a greeting, then stops `server`, or without
/// one interrupts the program.
fn endAfterGreeting(address: Io.net.IpAddress, server: ?*TunnelFixture) anyerror!void {
    const io = std.testing.io;
    defer if (server) |f| f.serving.cancel(io) catch {} else cli.interrupt.request();
    for (0..1000) |_| {
        // Tried again while nobody listens, or only to see whether the port is free.
        if (greeted(address)) return else |err| if (err == error.Canceled) return err;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.NoTunnel;
}

test "ssh run without a command forwards until it is interrupted, or the server goes" {
    const t = std.testing;
    var f: TunnelFixture = .init(.{});
    try f.start();
    defer f.stop();
    var target = try TunnelFixture.loopback.listen(t.io, .{});
    defer target.deinit(t.io);
    const target_port = target.socket.address.getPort();
    for ([_]?*TunnelFixture{ null, &f }, [_]u8{ 130, 255 }) |server, status| {
        var greeting = try t.io.concurrent(TunnelFixture.greet, .{&target});
        defer greeting.cancel(t.io);
        const port = try freePort();
        var buffers: [3][128]u8 = undefined;
        const local = try std.fmt.bufPrint(&buffers[0], "{d}:localhost:{d}", .{
            port, target_port,
        });
        const remote = try std.fmt.bufPrint(&buffers[1], "0:localhost:{d}", .{target_port});
        const here: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        var ending = try t.io.concurrent(endAfterGreeting, .{ here, server });
        const r = try f.run(&.{ "-L", local, "-R", remote });
        defer r.deinit();
        errdefer std.debug.print("{s}", .{r.err});
        try ending.await(t.io);
        try t.expectEqual(status, r.status);
        try t.expectEqualStrings("", r.out);
        const listening = try std.fmt.bufPrint(
            &buffers[2],
            "listening on 127.0.0.1:{d} for localhost:{d} from 127.0.0.1\n" ++
                "127.0.0.1 listens on port ",
            .{ port, target_port },
        );
        try t.expect(std.mem.indexOf(u8, r.err, listening) != null);
        try t.expect(std.mem.indexOf(u8, r.err, "port 0 ") == null);
    }
}

test "ssh run: a forward on every address is there over IPv4 and IPv6" {
    const t = std.testing;
    // Windows asks whoever is there about a program that listens beyond the loopback.
    if (builtin.os.tag == .windows) {
        const ci = t.environ.getAlloc(t.allocator, "CI") catch return error.SkipZigTest;
        t.allocator.free(ci);
    }
    var f: TunnelFixture = .init(.{});
    try f.start();
    defer f.stop();
    var target = try TunnelFixture.loopback.listen(t.io, .{});
    defer target.deinit(t.io);
    for ([_]Io.net.IpAddress{ .{ .ip4 = .loopback(0) }, .{ .ip6 = .loopback(0) } }) |loopback| {
        var probe = loopback.listen(t.io, .{}) catch |err| {
            if (loopback == .ip6) continue; // Not every machine has it.
            return err;
        };
        const at = probe.socket.address;
        probe.deinit(t.io);
        var greeting = try t.io.concurrent(TunnelFixture.greet, .{&target});
        defer greeting.cancel(t.io);
        var buffer: [64]u8 = undefined;
        const spec = try std.fmt.bufPrint(&buffer, "*:{d}:localhost:{d}", .{
            at.getPort(), target.socket.address.getPort(),
        });
        var ending = try t.io.concurrent(endAfterGreeting, .{ at, null });
        const r = try f.run(&.{ "-L", spec });
        defer r.deinit();
        errdefer std.debug.print("{s}", .{r.err});
        try ending.await(t.io);
        try t.expectEqual(130, r.status);
    }
}

/// Asks the SOCKS proxy at `port` for `to` until it is there, and is greeted through it,
/// then interrupts the program.
fn askProxy(port: u16, to: u16) anyerror!void {
    const io = std.testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    defer cli.interrupt.request();
    const stream = for (0..1000) |_| {
        if (address.connect(io, .{ .mode = .stream })) |stream| break stream else |_| {}
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NoProxy;
    defer stream.close(io);
    var request = "\x05\x01\x00\x05\x01\x00\x03\x09localhost??".*;
    std.mem.writeInt(u16, request[request.len - 2 ..], to, .big);
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(&request);
    var buffer: [32]u8 = undefined;
    var r = stream.reader(io, &buffer);
    const answer = try r.interface.take(12);
    try std.testing.expectEqualStrings("\x05\x00\x05\x00", answer[0..4]);
    try std.testing.expectEqualStrings("hello\n", try r.interface.takeDelimiterInclusive('\n'));
}

test "ssh run -D: a SOCKS proxy whose names the server resolves" {
    const t = std.testing;
    var f: TunnelFixture = .init(.{});
    try f.start();
    defer f.stop();
    var target = try TunnelFixture.loopback.listen(t.io, .{});
    defer target.deinit(t.io);
    var greeting = try t.io.concurrent(TunnelFixture.greet, .{&target});
    defer greeting.cancel(t.io);
    const port = try freePort();
    var buffers: [2][64]u8 = undefined;
    const listen = try std.fmt.bufPrint(&buffers[0], "{d}", .{port});
    var asking = try t.io.concurrent(askProxy, .{ port, target.socket.address.getPort() });
    const r = try f.run(&.{ "-D", listen });
    defer r.deinit();
    errdefer std.debug.print("{s}", .{r.err});
    try asking.await(t.io);
    try t.expectEqual(130, r.status);
    const said = try std.fmt.bufPrint(
        &buffers[1],
        "listening on 127.0.0.1:{d}, a SOCKS proxy from 127.0.0.1\n",
        .{port},
    );
    try t.expect(std.mem.endsWith(u8, r.err, said));
}

test "ssh run: ports that cannot be forwarded" {
    const t = std.testing;
    var f: TunnelFixture = .init(.{ .remote = false });
    try f.start();
    defer f.stop();
    var taken = try TunnelFixture.loopback.listen(t.io, .{});
    defer taken.deinit(t.io);
    var buffer: [64]u8 = undefined;
    const port = taken.socket.address.getPort();
    const used = try std.fmt.bufPrint(&buffer, "{d}:h:1", .{port});
    for ([_]struct { []const u8, []const u8, u8, []const u8 }{
        .{ "-L", used, 1, "the port is in use" },
        .{ "-R", "0:h:1", 1, "the server refused to listen on port 0" },
        .{ "-L", "example.com:1:h:1", 2, "example.com: not an address to listen on" },
        .{ "-R", "1080", 2, "expected [bind:]port:host:hostport" },
        .{ "-D", "1:h:1", 2, "expected [bind:]port" },
        .{ "-D", "example.com:1", 2, "example.com: not an address to listen on" },
    }) |case| {
        const r = try f.run(&.{ case[0], case[1] });
        defer r.deinit();
        errdefer std.debug.print("{s}", .{r.err});
        try t.expectEqual(case[2], r.status);
        try t.expect(std.mem.indexOf(u8, r.err, case[3]) != null);
    }
    const nothing = try f.run(&.{});
    defer nothing.deinit();
    try t.expectEqual(2, nothing.status);
}
