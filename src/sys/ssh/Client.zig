//! An SSH client: connects over a stream, checks the server's host key (with `known_hosts`
//! or a function of the caller's; nothing is trusted silently), logs in with a key, answers
//! to the server's questions, or a password, or several of them where the server wants
//! several, and opens sessions: commands with their input, output, and exit status, or
//! shells on a terminal. It also forwards local connections through the server, to one place
//! (`ssh -L`) or as a SOCKS proxy (`ssh -D`), and the server's to here (`ssh -R`), and reaches
//! further servers through it (`ssh -J`, `connectThrough`), or its server through a program
//! (`ProxyCommand`, `connectCommand`).
//! One task, started by `connect`, reads the connection, and another writes to it; with
//! `Config.one_task` there are none, for an `Io` that has no concurrency. Keys are tried as OpenSSH tries
//! them: `identity` and `identities`, then the keys an ssh-agent holds, then
//! `default_identities`; RSA keys sign with SHA-2 only. A key with a certificate among
//! `certificates` is offered with it first.
//!
//! ```zig
//! var client = try sys.ssh.Client.connect(gpa, io, stream, .{
//!     .user = "alice",
//!     .identity = .{ .ed25519 = key },
//!     .verify_host_key = KnownHosts.Verifier.check,
//!     .context = &verifier,
//! });
//! defer client.close();
//! const result = try client.run(gpa, "uname -a");
//! ```

const Client = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const proctree = @import("proctree");
const Io = std.Io;
const wire = @import("wire.zig");
const keys = @import("keys.zig");
const certificate = @import("certificate.zig");
const transport_layer = @import("transport.zig");
const connection = @import("connection.zig");
const Agent = @import("Agent.zig");
const Outbox = @import("Outbox.zig");
const SftpClient = @import("SftpClient.zig");
const socks = @import("socks.zig");
const withTimeout = @import("../distribution/download.zig").withTimeout;
const sendAtOnce = @import("../http2/Transport.zig").sendAtOnce;
const Transport = transport_layer.Transport;
const Channel = connection.Channel;
const msg = transport_layer.msg;

gpa: Allocator,
io: Io,
link: Link,
in_buffer: [64 * 1024]u8,
out_buffer: [64 * 1024]u8,
transport: Transport,
mux: connection.Mux,
outbox: Outbox,
reading: ?Io.Future(void) = null,
/// Set before `reading` is canceled: a cancelation that reached a write is only a failed write.
hung_up: std.atomic.Value(bool) = .init(false),
/// The connections the server makes to here: to `Config.agent_socket` or of `forwards`.
carried: Io.Group = .init,
agent_socket: ?[]const u8 = null,
forward_failure: ?ForwardFailure = null,
/// Held from a global request to its answer.
asking: Io.Mutex = .init,
/// These three under `mux.lock`: the answer (`awaited` by a forward that takes a port), the
/// ports the server listens on for us, and whether the reader has ended.
answer: union(enum) { none, awaited: ?*RemoteForward, given: bool } = .none,
forwards: ?*RemoteForward = null,
ended: bool = false,

/// What the connection runs over.
const Link = union(enum) {
    stream: struct {
        stream: Io.net.Stream,
        reader: Io.net.Stream.Reader,
        writer: Io.net.Stream.Writer,
    },
    /// A channel of another client's (`connectThrough`).
    channel: struct {
        via: *Client,
        channel: *Channel,
        reader: connection.ChannelReader,
        writer: connection.ChannelWriter,
    },
    /// A program's standard input and output (`connectCommand`).
    process: struct {
        tree: proctree.Tree,
        reader: Io.File.Reader,
        writer: Io.File.Writer,
        /// Behind a pointer, so that only a program that connects this way holds the code.
        stop: *const fn (tree: *proctree.Tree, io: Io) void,
    },
};

pub const Config = struct {
    user: []const u8,
    /// Whether `key` is the server's (as `KnownHosts.Verifier.check` decides); required,
    /// so that no host key is trusted without a decision.
    verify_host_key: *const fn (context: ?*anyopaque, key: keys.PublicKey) bool,
    /// Whether the host certificate a server showed is good for it (as
    /// `KnownHosts.Verifier.checkCertificate` decides), asked instead of `verify_host_key`
    /// when `host_key_algorithms` offers those of certificates; null refuses them all.
    verify_host_certificate: ?*const fn (
        context: ?*anyopaque,
        cert: *const certificate.Certificate,
    ) bool = null,
    context: ?*anyopaque = null,
    /// The key to log in with (as `ssh -i`).
    identity: ?keys.PrivateKey = null,
    /// More keys to log in with, tried in order after `identity`.
    identities: []const keys.PrivateKey = &.{},
    /// An ssh-agent whose keys to log in with, after `identities`; those of kinds
    /// `keys.PublicKey` does not know are skipped.
    agent: ?*Agent = null,
    /// The keys tried after the agent's (as OpenSSH tries `~/.ssh/id_rsa` and its kin).
    default_identities: []const keys.PrivateKey = &.{},
    /// Has the security key that holds one of the keys above (`sk-`) sign; null passes such keys
    /// over. An agent's it has sign itself.
    security_key: ?SecurityKeySigner = null,
    /// User certificates (blobs, as `certificate.parse` takes them) for the keys above and
    /// below and the agent's: each is offered with the key it is for, before the plain key.
    /// Those the agent holds itself are offered too.
    certificates: []const []const u8 = &.{},
    /// The ssh-agent socket to forward, as `ssh -A` does, for sessions that ask with
    /// `Session.forwardAgent`; null refuses the server's every agent connection. Unix
    /// sockets only (not Windows' agent pipe).
    agent_socket: ?[]const u8 = null,
    /// The password to log in with, when no key does, or not alone.
    password: ?[]const u8 = null,
    /// Answers the server's questions, as its password and the codes of two-factor logins are
    /// asked for (`keyboard-interactive`); tried after the keys.
    interactive: ?Interactive = null,
    /// The version this client says it is.
    version: []const u8 = "SSH-2.0-termancy",
    /// The host key algorithms to offer, best first (put the kinds already known for the
    /// host first, as `KnownHosts.algorithms` gives). Not copied: it is read again whenever
    /// the keys are changed.
    host_key_algorithms: []const []const u8 = &transport_layer.host_key_algorithms,
    /// The key exchanges to offer, best first, not copied either;
    /// `&transport.post_quantum_kex` turns away servers without one that a quantum computer
    /// does not break. `postQuantum` says which kind it came to.
    kex_algorithms: []const []const u8 = &transport_layer.kex_algorithms,
    /// How long the server may take to exchange keys, and for each of its answers during the
    /// login: then it is error.Timeout. What people are asked meanwhile does not count. With
    /// `one_task` a server that says nothing at all is waited for all the same: there is no task
    /// to stop.
    login_timeout: Io.Duration = .fromSeconds(120),
    /// When to exchange new keys.
    rekey: transport_layer.Rekey = .{},
    /// The channels at once: sessions, SFTP, and forwarded connections, each of which may hold
    /// some 3 MiB when nobody takes what the server sends.
    max_channels: u32 = connection.default_max_channels,
    /// Starts no task, as for an `Io.Threaded` that is `init_single_threaded`: the connection is
    /// read while a call on it, or on one of its sessions, waits. Then only one task at a time
    /// uses the client, `Session.read` keeps no timeout, and nothing is forwarded. Closing
    /// waits for the server, unless `hangUp` comes first.
    one_task: bool = false,
    /// Told of the connections `forwardLocal` and its kin took and could not carry on, which are
    /// only closed otherwise.
    forward_failure: ?ForwardFailure = null,
};

/// Who gets a security key's signature.
pub const SecurityKeySigner = struct {
    context: ?*anyopaque = null,
    /// The signature of `data` in its wire form, in `gpa`: `SecurityKey.sign`, with a channel to
    /// the security key there is. It waits for a touch, which the server's patience and
    /// `login_timeout` do not know of. An error gives up on this key, not on the login;
    /// error.Canceled ends it.
    sign: *const fn (
        context: ?*anyopaque,
        gpa: Allocator,
        key: *const keys.SecurityKey,
        data: []const u8,
    ) anyerror![]u8,
};

/// Who is told of a forwarded connection that came to nothing.
pub const ForwardFailure = struct {
    context: ?*anyopaque = null,
    /// `host` and `port` could not be connected to: by the server for `forwardLocal` and
    /// `forwardDynamic` (error.ChannelRefused), from here for `forwardRemote`. Or there were
    /// `Config.max_channels` already (error.TooManyChannels). Called from the tasks that
    /// carry the connections, several at once.
    report: *const fn (context: ?*anyopaque, host: []const u8, port: u16, err: anyerror) void,

    fn tell(to: ?ForwardFailure, host: []const u8, port: u16, err: anyerror) void {
        // The client is closing, or the connection gone, which is known otherwise.
        if (err == error.Canceled or err == error.Disconnected) return;
        if (to) |f| f.report(f.context, host, port, err);
    }
};

/// Who answers a server's questions (RFC 4256).
pub const Interactive = struct {
    context: ?*anyopaque = null,
    /// Answers `challenge` with `answers.add`, once for each prompt, in order. A server may
    /// ask several times, and with no prompts at all, only to say something. An error (nobody
    /// to ask, say) gives up on this way in, not on the login; error.Canceled ends it.
    answer: *const fn (
        context: ?*anyopaque,
        challenge: Challenge,
        answers: *Answers,
    ) anyerror!void,

    /// The times a refused login is started over, as OpenSSH's NumberOfPasswordPrompts.
    const max_tries = 3;
    /// The challenges answered in one try.
    const max_challenges = 16;
};

/// What a server asks. Its text may hold any bytes: take out control characters before a
/// terminal shows it, and say that the server asks. Valid during the call.
pub const Challenge = struct {
    name: []const u8,
    instruction: []const u8,
    prompts: []const Prompt,

    pub const Prompt = struct {
        text: []const u8,
        /// Whether to show what is typed; a password or a code is not.
        echo: bool,
    };

    pub const max_prompts = 32;

    /// Reads an `SSH_MSG_USERAUTH_INFO_REQUEST`, its prompts into `buffer`.
    pub fn parse(payload: []const u8, buffer: *[max_prompts]Prompt) wire.Error!Challenge {
        var r: wire.Reader = .init(payload[1..]);
        const name = try r.string();
        const instruction = try r.string();
        _ = try r.string(); // the language
        const n = try r.int();
        if (n > max_prompts) return error.Malformed;
        for (buffer[0..n]) |*p| p.* = .{ .text = try r.string(), .echo = try r.boolean() };
        return .{ .name = name, .instruction = instruction, .prompts = buffer[0..n] };
    }
};

/// The answers to a challenge; overwritten once sent.
pub const Answers = struct {
    buffer: [4096]u8 = undefined,
    len: usize = 0,
    count: usize = 0,

    pub fn add(a: *Answers, text: []const u8) error{AnswerTooLong}!void {
        if (a.buffer.len - a.len < 4 + text.len) return error.AnswerTooLong;
        std.mem.writeInt(u32, a.buffer[a.len..][0..4], @intCast(text.len), .big);
        @memcpy(a.buffer[a.len + 4 ..][0..text.len], text);
        a.len += 4 + text.len;
        a.count += 1;
    }
};

pub const Error = error{ HostKeyRejected, AuthenticationFailed } || transport_layer.Error ||
    wire.Error || Io.ConcurrentError || error{Timeout};

/// Connects over `stream` (which the client then owns): the key exchange, the host key
/// check, and the login.
pub fn connect(gpa: Allocator, io: Io, stream: Io.net.Stream, config: Config) Error!*Client {
    const c = gpa.create(Client) catch |err| {
        stream.close(io);
        return err;
    };
    c.link = .{ .stream = .{
        .stream = stream,
        .reader = stream.reader(io, &c.in_buffer),
        .writer = stream.writer(io, &c.out_buffer),
    } };
    const l = &c.link.stream;
    c.transport = .initClient(gpa, io, &l.reader.interface, &l.writer.interface, config.version);
    c.transport.socket_err = &l.reader.err;
    sendAtOnce(stream);
    return c.start(gpa, io, config);
}

/// Connects to the server at `host`:`port` as `via`'s server sees it, through a channel of
/// `via` (as `ssh -J` does): `via`'s server carries the bytes but cannot read them, and the
/// host key checked is the far server's. Close the client returned before `via`.
pub fn connectThrough(
    via: *Client,
    host: []const u8,
    port: u16,
    config: Config,
) (Error || error{ ChannelRefused, TooManyChannels })!*Client {
    const channel = try via.openDirect(host, port);
    const c = via.gpa.create(Client) catch |err| {
        via.finishChannel(channel);
        return err;
    };
    c.link = .{ .channel = .{
        .via = via,
        .channel = channel,
        .reader = .init(channel, &c.in_buffer),
        .writer = .init(channel, &c.out_buffer),
    } };
    const l = &c.link.channel;
    const r = &l.reader.interface;
    c.transport = .initClient(via.gpa, via.io, r, &l.writer.interface, config.version);
    return c.start(via.gpa, via.io, config);
}

/// Connects over the standard input and output of the program `argv`; `close` stops it. It shares
/// this process's terminal and standard error, so it can ask for a password of its own. What it
/// starts in turn is not stopped: it finds its input at an end.
pub fn connectCommand(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    config: Config,
) (Error || std.process.SpawnError)!*Client {
    return connectSpawned(gpa, io, .{ .argv = argv }, .child, config);
}

/// Connects through `command`, a `ProxyCommand` whose tokens are expanded
/// (`config.Host.proxy_command`), as ssh does: `$SHELL -c "exec COMMAND"`, or `/bin/sh` without
/// the variable; on Windows cmd.exe, which takes it as it would a line typed, save that variables
/// (`%NAME%`) in it stay as they are, and that programs are not looked for in the working
/// directory. As `connectCommand`, but on Windows what cmd.exe starts is stopped too.
pub fn connectProxyCommand(
    gpa: Allocator,
    io: Io,
    command: []const u8,
    environ: *const std.process.Environ.Map,
    config: Config,
) (Error || std.process.SpawnError)!*Client {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const how = try proxyShell(arena_state.allocator(), command, environ, builtin.os.tag);
    const reach: proctree.Reach = if (builtin.os.tag == .windows) .tree else .child;
    return connectSpawned(gpa, io, how, reach, config);
}

/// The variable cmd.exe finds the command in.
const proxy_variable = "TERMANCY_PROXY_COMMAND";

fn proxyShell(
    arena: Allocator,
    command: []const u8,
    environ: *const std.process.Environ.Map,
    os: std.Target.Os.Tag,
) error{ OutOfMemory, FileNotFound }!std.process.SpawnOptions {
    if (os != .windows) {
        const shell = environ.get("SHELL") orelse "";
        const exec = try std.mem.concat(arena, u8, &.{ "exec ", command });
        return .{ .argv = try arena.dupe([]const u8, &.{
            if (shell.len > 0) shell else "/bin/sh", "-c", exec,
        }) };
    }
    // A program's arguments and cmd.exe's line have different quotes, and `std` writes the first.
    // So the command is no argument: cmd.exe reads it from a variable, once, before it looks for
    // quotes and `&`, and does not look for variables in what it found.
    const root = environ.get("SystemRoot") orelse return error.FileNotFound;
    const map = try arena.create(std.process.Environ.Map);
    map.* = try environ.clone(arena);
    try map.put(proxy_variable, command);
    // Or a program there would run in place of the one meant.
    try map.put("NoDefaultCurrentDirectoryInExePath", "1");
    return .{
        .argv = try arena.dupe([]const u8, &.{
            try std.mem.concat(arena, u8, &.{ root, "\\System32\\cmd.exe" }),
            // No AutoRun, no second expansion (`!NAME!`).
            "/d",
            "/s",
            "/v:off",
            "/c",
            "%" ++ proxy_variable ++ "%",
        }),
        .environ_map = map,
    };
}

test proxyShell {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    const command = "nc -X \"a b\" h %PATH% & x";
    const plain = try proxyShell(arena, command, &environ, .linux);
    try testing.expectEqualDeep(
        &[_][]const u8{ "/bin/sh", "-c", "exec " ++ command },
        plain.argv,
    );
    try testing.expectError(error.FileNotFound, proxyShell(arena, command, &environ, .windows));
    try environ.put("SHELL", "/bin/zsh");
    try environ.put("SystemRoot", "C:\\Windows");
    // Never by the name alone, which would be looked for, nor another shell with other rules.
    try environ.put("COMSPEC", "sh.exe");
    try testing.expectEqualStrings(
        "/bin/zsh",
        (try proxyShell(arena, command, &environ, .macos)).argv[0],
    );
    const how = try proxyShell(arena, command, &environ, .windows);
    try testing.expectEqualStrings("C:\\Windows\\System32\\cmd.exe", how.argv[0]);
    // Whatever the command is, it is not on the line.
    for (how.argv[1..]) |arg| for (arg) |c|
        try testing.expect(std.ascii.isAlphanumeric(c) or c == '/' or c == ':' or c == '_' or
            c == '%');
    try testing.expectEqualStrings(command, how.environ_map.?.get(proxy_variable).?);
    try testing.expectEqualStrings("/bin/zsh", how.environ_map.?.get("SHELL").?);
}

fn connectSpawned(
    gpa: Allocator,
    io: Io,
    options: std.process.SpawnOptions,
    reach: proctree.Reach,
    config: Config,
) (Error || std.process.SpawnError)!*Client {
    var how = options;
    how.stdin = .pipe;
    how.stdout = .pipe;
    const c = try gpa.create(Client);
    const tree = proctree.Tree.spawn(io, how, reach) catch |err| {
        gpa.destroy(c);
        return err;
    };
    c.link = .{ .process = .{
        .tree = tree,
        .reader = tree.child.stdout.?.readerStreaming(io, &c.in_buffer),
        .writer = tree.child.stdin.?.writerStreaming(io, &c.out_buffer),
        .stop = proctree.Tree.stop,
    } };
    const l = &c.link.process;
    c.transport = .initClient(gpa, io, &l.reader.interface, &l.writer.interface, config.version);
    return c.start(gpa, io, config);
}

/// The rest of `connect`, once `link` and `transport` are set; closes the client on error.
fn start(c: *Client, gpa: Allocator, io: Io, config: Config) Error!*Client {
    c.gpa = gpa;
    c.io = io;
    c.transport.host_key_preference = config.host_key_algorithms;
    c.transport.rekey = config.rekey;
    c.transport.kex_preference = config.kex_algorithms;
    c.mux = .{
        .gpa = gpa,
        .io = io,
        .transport = &c.transport,
        .max_channels = config.max_channels,
    };
    c.outbox = .{ .gpa = gpa, .io = io, .to = c.transport.out };
    c.reading = null;
    c.hung_up = .init(false);
    c.carried = .init;
    c.asking = .init;
    c.answer = .none;
    c.forwards = null;
    c.ended = false;
    c.agent_socket = config.agent_socket;
    c.forward_failure = config.forward_failure;
    errdefer c.close();
    try c.timed(&config, Transport.handshake, .{&c.transport});
    const cert_blob = c.transport.peer_certificate.items;
    const trusted = if (cert_blob.len > 0) trusted: {
        const cert = certificate.parse(cert_blob) catch unreachable;
        const verify = config.verify_host_certificate orelse break :trusted false;
        break :trusted verify(config.context, &cert);
    } else config.verify_host_key(config.context, c.hostKey());
    if (!trusted) {
        c.transport.disconnect(.by_application, "host key rejected");
        return error.HostKeyRejected;
    }
    c.authenticate(config) catch |err| {
        const reason = c.transport.peer_reason orelse return err;
        return switch (@as(transport_layer.Reason, @fromBackingInt(reason))) {
            // The first is what OpenSSH gives after too many attempts.
            .protocol_error,
            .auth_cancelled_by_user,
            .no_more_auth_methods_available,
            => error.AuthenticationFailed,
            else => err,
        };
    };
    if (config.one_task) {
        c.mux.pump = pump;
        return c;
    }
    try c.mux.startOutbox(&c.outbox);
    c.reading = try io.concurrent(readLoop, .{c});
    return c;
}

/// Waits until the connection ends: the server closed it, or it broke.
pub fn wait(c: *Client) Io.Cancelable!void {
    try c.mux.lock.lock(c.io);
    defer c.mux.lock.unlock(c.io);
    while (!c.ended) if (!c.mux.pumped()) try c.mux.changed.wait(c.io, &c.mux.lock);
}

/// Ends the connection without waiting for the server: every channel is closed, and whatever
/// waits on one returns, so that `forwardLocal` can be canceled and sessions closed though the
/// server says nothing. `close` is still to be called.
pub fn hangUp(c: *Client) void {
    c.hung_up.store(true, .release);
    if (c.reading) |*f| f.cancel(c.io);
}

/// Hangs up and frees the client; close sessions first.
pub fn close(c: *Client) void {
    // The reader stops first: a read cut off by `shutdown` fails on Windows with
    // `error.Unexpected` (and a stack trace in Debug) where POSIX ends the stream.
    c.hangUp();
    c.carried.cancel(c.io);
    while (c.forwards) |f| {
        c.forwards = f.next;
        f.free();
    }
    c.transport.disconnect(.by_application, "bye");
    c.outbox.stop();
    switch (c.link) {
        .stream => |l| {
            l.stream.shutdown(c.io, .both) catch {};
            l.stream.close(c.io);
        },
        .channel => |l| l.via.finishChannel(l.channel),
        .process => |*l| l.stop(&l.tree, c.io),
    }
    c.mux.deinit();
    c.transport.deinit();
    c.gpa.destroy(c);
}

/// `function`, given up on after `login_timeout`.
fn timed(
    c: *Client,
    config: *const Config,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) Error!@typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.payload {
    if (config.one_task) return @call(.auto, function, args);
    const T = @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.payload;
    const dropNone = struct {
        fn f(_: void, _: T) void {}
    }.f;
    return withTimeout(c.io, config.login_timeout, function, args, {}, dropNone);
}

/// Whether the connection is safe from who records it now and has a quantum computer later.
pub fn postQuantum(c: *const Client) bool {
    return transport_layer.isPostQuantum(c.transport.kex);
}

/// The server's host key, as checked (the one certified, if it showed a certificate).
pub fn hostKey(c: *const Client) keys.PublicKey {
    return keys.PublicKey.parse(c.transport.peer_host_key.items) catch unreachable;
}

fn authenticate(c: *Client, config: Config) Error!void {
    const t = &c.transport;
    {
        var b: wire.Builder = .init(c.gpa);
        defer b.deinit();
        try b.byte(msg.service_request);
        try b.string("ssh-userauth");
        try t.send(b.bytes());
    }
    if ((try c.timed(&config, Transport.read, .{t}))[0] != msg.service_accept)
        return error.ProtocolError;
    var login: Login = .{ .c = c, .config = &config };
    if (try login.run()) return;
    t.disconnect(.no_more_auth_methods_available, "no way in");
    return error.AuthenticationFailed;
}

/// The login: each way in the configuration gives, as long as the server takes it. A server
/// may want several (a key, then a code): each one it accepts on the way is a step.
const Login = struct {
    c: *Client,
    config: *const Config,
    /// The methods the server's last refusal named.
    methods: struct {
        publickey: bool = false,
        password: bool = false,
        interactive: bool = false,
    } = .{},
    /// The server accepted something, and wants more.
    stepped: bool = false,
    /// Whoever answers the server's questions gave up, or was wrong too often.
    gave_up: bool = false,

    /// The most rounds of methods tried, one for each step at most.
    const max_rounds = 8;

    /// Whether the server let us in.
    fn run(l: *Login) Error!bool {
        // "none" first: some servers let anyone in, and the others list what they take.
        {
            var b = try l.request("none");
            defer l.free(&b);
            try l.c.transport.send(b.bytes());
            if ((try l.answer(null))[0] == msg.userauth_success) return true;
        }
        for (0..max_rounds) |_| {
            l.stepped = false;
            if (try l.publicKeys()) return true;
            if (try l.interactive()) return true;
            if (try l.password()) return true;
            if (!l.stepped) break;
        }
        return false;
    }

    /// The start of a login request, to end with the method's own part.
    fn request(l: *Login, method: []const u8) Error!wire.Builder {
        var b: wire.Builder = .init(l.c.gpa);
        errdefer b.deinit();
        try b.byte(msg.userauth_request);
        try b.string(l.config.user);
        try b.string("ssh-connection");
        try b.string(method);
        return b;
    }

    /// Frees a message, which may hold a secret.
    fn free(_: *Login, b: *wire.Builder) void {
        std.crypto.secureZero(u8, b.list.allocatedSlice());
        b.deinit();
    }

    /// The server's answer: success, failure (which says what it would still take), or
    /// `other`, a message only some methods get. Valid until the next one.
    fn answer(l: *Login, other: ?u8) Error![]const u8 {
        return l.c.timed(l.config, untimedAnswer, .{ l, other });
    }

    fn untimedAnswer(l: *Login, other: ?u8) Error![]const u8 {
        const started = Io.Timestamp.now(l.c.io, .awake);
        while (true) {
            const reply = try l.c.transport.read();
            // Banner after banner, and only one task.
            if (started.untilNow(l.c.io, .awake).nanoseconds > l.config.login_timeout.nanoseconds)
                return error.Timeout;
            switch (reply[0]) {
                msg.userauth_banner => continue,
                msg.userauth_success => return reply,
                msg.userauth_failure => {
                    var r: wire.Reader = .init(reply[1..]);
                    const list = try r.string();
                    l.methods = .{
                        .publickey = wire.listHas(list, "publickey"),
                        .password = wire.listHas(list, "password"),
                        .interactive = wire.listHas(list, "keyboard-interactive"),
                    };
                    if (try r.boolean()) l.stepped = true;
                    return reply;
                },
                else => if (reply[0] == other) return reply else return error.ProtocolError,
            }
        }
    }

    fn password(l: *Login) Error!bool {
        const given = l.config.password orelse return false;
        if (!l.methods.password) return false;
        var b = try l.request("password");
        defer l.free(&b);
        try b.boolean(false);
        // Room for it first: a list that grew would leave a copy behind.
        try b.list.ensureUnusedCapacity(b.gpa, 4 + given.len);
        try b.string(given);
        try l.c.transport.send(b.bytes());
        return (try l.answer(null))[0] == msg.userauth_success;
    }

    /// `keyboard-interactive`: starts over when what was answered is refused.
    fn interactive(l: *Login) Error!bool {
        const who = l.config.interactive orelse return false;
        for (0..Interactive.max_tries) |_| {
            if (!l.methods.interactive or l.gave_up) return false;
            const before = l.stepped;
            l.stepped = false;
            defer l.stepped = l.stepped or before;
            {
                var b = try l.request("keyboard-interactive");
                defer l.free(&b);
                try b.string("");
                try b.string("");
                try l.c.transport.send(b.bytes());
            }
            var asked = false;
            for (0..Interactive.max_challenges) |_| {
                const reply = try l.answer(msg.userauth_info_request);
                switch (reply[0]) {
                    msg.userauth_info_request => {},
                    msg.userauth_success => return true,
                    else => break,
                }
                var prompts: [Challenge.max_prompts]Challenge.Prompt = undefined;
                const challenge = try Challenge.parse(reply, &prompts);
                if (challenge.prompts.len > 0) asked = true;
                if (!try l.respond(who, challenge)) {
                    l.gave_up = true;
                    return false;
                }
            } else return error.ProtocolError;
            // A step taken, or nothing that another answer could change.
            if (l.stepped or !asked) return false;
        }
        l.gave_up = true;
        return false;
    }

    /// Has `who` answer; whether they did.
    fn respond(l: *Login, who: Interactive, challenge: Challenge) Error!bool {
        var answers: Answers = .{};
        defer std.crypto.secureZero(u8, &answers.buffer);
        who.answer(who.context, challenge, &answers) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        if (answers.count != challenge.prompts.len) return false;
        var b: wire.Builder = .init(l.c.gpa);
        defer l.free(&b);
        // Whole at once: a list that grew would leave copies of the answers behind.
        try b.list.ensureUnusedCapacity(b.gpa, 5 + answers.len);
        try b.byte(msg.userauth_info_response);
        try b.int(@intCast(answers.count));
        try b.raw(answers.buffer[0..answers.len]);
        try l.c.transport.send(b.bytes());
        return true;
    }

    /// What signs: a private key here, or the agent that holds it.
    const Signer = union(enum) {
        key: *const keys.PrivateKey,
        agent: struct { agent: *Agent, blob: []const u8 },
    };

    fn publicKeys(l: *Login) Error!bool {
        const config = l.config;
        if (config.identity) |*key| if (try l.privateKey(key)) return true;
        for (config.identities) |*key| if (try l.privateKey(key)) return true;
        if (config.agent) |agent| if (try l.agentKeys(agent)) return true;
        for (config.default_identities) |*key| if (try l.privateKey(key)) return true;
        return false;
    }

    fn privateKey(l: *Login, key: *const keys.PrivateKey) Error!bool {
        // Not offered if it could not sign.
        if (key.securityKey() != null and l.config.security_key == null) return false;
        const blob = try key.publicBlob(l.c.gpa);
        defer l.c.gpa.free(blob);
        return l.withCertificates(blob, .{ .key = key });
    }

    /// Tries each key the agent holds; an agent that fails is passed over.
    fn agentKeys(l: *Login, agent: *Agent) Error!bool {
        if (!l.methods.publickey) return false;
        // Copied out: each request overwrites the agent's reply.
        var arena_state: std.heap.ArenaAllocator = .init(l.c.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var blobs: std.ArrayList([]const u8) = .empty;
        var it = agent.identities() catch return false;
        while (it.next() catch null) |id|
            try blobs.append(arena, try arena.dupe(u8, id.blob));
        for (blobs.items) |blob|
            if (try l.withCertificates(blob, .{ .agent = .{ .agent = agent, .blob = blob } }))
                return true;
        return false;
    }

    /// Logs in with the key `blob`, or first with a certificate for it.
    fn withCertificates(l: *Login, blob: []const u8, signer: Signer) Error!bool {
        for (l.config.certificates) |cert_blob| {
            const cert = certificate.parse(cert_blob) catch continue;
            if (!std.mem.eql(u8, cert.key().blob, blob)) continue;
            if (try l.offer(cert_blob, signer)) return true;
        }
        return l.offer(blob, signer);
    }

    /// What to sign with: the key's own algorithm, or for RSA, which has several, one the
    /// server says it takes; null when it takes none (SHA-1's `ssh-rsa` is never used).
    fn signatureAlgorithm(l: *const Login, key: keys.PublicKey) ?[]const u8 {
        if (key.kind != .rsa) return key.algorithm();
        // The one RFC 8332 recommends every implementation have.
        const list = l.c.transport.server_sig_algs orelse return "rsa-sha2-256";
        for ([_][]const u8{ "rsa-sha2-512", "rsa-sha2-256" }) |name|
            if (wire.listHas(list, name)) return name;
        return null;
    }

    /// Logs in with `blob`, a key or a user certificate, if the server takes public keys, and
    /// this one. Asks first, so that a key is used (and an agent asks its user) only when the
    /// server would take it.
    fn offer(l: *Login, blob: []const u8, signer: Signer) Error!bool {
        if (!l.methods.publickey) return false;
        const c = l.c;
        const cert = certificate.parse(blob) catch null;
        if (cert) |*parsed| if (parsed.type != certificate.user_type) return false;
        const public = if (cert) |*parsed|
            parsed.key()
        else
            keys.PublicKey.parse(blob) catch return false;
        const algorithm = l.signatureAlgorithm(public) orelse return false;
        var b = try l.request("publickey");
        defer l.free(&b);
        const flag = b.list.items.len;
        try b.boolean(false);
        const plain: [2][]const u8 = .{ algorithm, "" };
        const name = if (cert != null) certificate.typeFor(algorithm) else plain;
        try b.int(@intCast(name[0].len + name[1].len));
        for (name) |part| try b.raw(part);
        try b.string(blob);
        try c.transport.send(b.bytes());
        switch ((try l.answer(msg.userauth_pk_ok))[0]) {
            msg.userauth_pk_ok => {},
            else => |number| return number == msg.userauth_success,
        }
        // The same request, now saying a signature follows, which covers the session and
        // the request so far (RFC 4252 7).
        b.list.items[flag] = 1;
        var data: wire.Builder = .init(c.gpa);
        defer data.deinit();
        try data.string(&c.transport.session_id.?);
        try data.raw(b.bytes());
        switch (signer) {
            .key => |key| {
                const signed = if (key.securityKey()) |held| signed: {
                    const by = l.config.security_key.?;
                    break :signed by.sign(by.context, c.gpa, held, data.bytes());
                } else key.sign(c.gpa, algorithm, data.bytes());
                const signature = signed catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Canceled => error.Canceled,
                    else => false,
                };
                defer c.gpa.free(signature);
                try b.string(signature);
            },
            .agent => |a| try b.string(a.agent.signAs(a.blob, data.bytes(), algorithm) catch
                return false),
        }
        try c.transport.send(b.bytes());
        return (try l.answer(null))[0] == msg.userauth_success;
    }
};

/// Reads the connection until it ends.
fn readLoop(c: *Client) void {
    while (c.readOne()) {}
}

/// `Mux.pump`.
fn pump(m: *connection.Mux) void {
    const c: *Client = @fieldParentPtr("mux", m);
    _ = c.readOne();
}

/// Reads a message and handles it; false, and every channel closed, once the connection is over.
fn readOne(c: *Client) bool {
    if (!c.hung_up.load(.acquire)) {
        if (c.takeOne()) |_| return true else |_| {}
    }
    c.mux.lock.lockUncancelable(c.io);
    c.ended = true;
    c.mux.lock.unlock(c.io);
    c.outbox.end();
    _ = c.mux.closeAll();
    return false;
}

fn takeOne(c: *Client) !void {
    const payload = try c.transport.readOrRekey() orelse return;
    if (try c.mux.dispatch(payload) == .unhandled) try c.handle(payload);
}

/// What is not about a channel this client has: most of it refused.
fn handle(c: *Client, payload: []const u8) !void {
    var r: wire.Reader = .init(payload[1..]);
    switch (payload[0]) {
        msg.global_request => {
            _ = try r.string();
            if (try r.boolean()) try c.transport.send(&.{msg.request_failure});
        },
        msg.channel_request => {
            const id = try r.int();
            _ = try r.string();
            if (!try r.boolean()) return;
            const ch = c.mux.get(id) orelse return;
            var b: [5]u8 = undefined;
            b[0] = msg.channel_failure;
            std.mem.writeInt(u32, b[1..5], ch.remote_id, .big);
            ch.send(&b) catch |err| if (err != error.Disconnected) return err;
        },
        msg.channel_open => try c.accept(&r),
        msg.request_success, msg.request_failure => try c.answered(payload),
        else => {},
    }
}

/// Why an open is refused (RFC 4254 5.1).
const Refusal = enum(u32) { prohibited = 1, connect_failed = 2, resource_shortage = 4 };

fn refuseOpen(c: *Client, remote_id: u32, why: Refusal) !void {
    var b: wire.Builder = .init(c.gpa);
    defer b.deinit();
    try b.byte(msg.channel_open_failure);
    try b.int(remote_id);
    try b.int(@backingInt(why));
    try b.string("not taken");
    try b.string("");
    try c.transport.send(b.bytes());
}

/// Where a channel the server opened is carried to.
const Target = union(enum) {
    /// `agent_socket`.
    agent,
    /// `host` is the target's own.
    port: struct { host: []const u8, port: u16 },

    fn free(target: Target, gpa: Allocator) void {
        if (target == .port) gpa.free(target.port.host);
    }
};

/// The server opens a channel: a connection to the forwarded agent, or to a port it listens
/// on for us. A task of its own connects it to where it goes; a server can start no more of
/// them than there are channels.
fn accept(c: *Client, r: *wire.Reader) !void {
    const kind = try r.string();
    const remote_id = try r.int();
    const remote_window = try r.int();
    const remote_max_packet = @max(try r.int(), 256);
    const target: Target = if (std.mem.eql(u8, kind, "auth-agent@openssh.com") and
        c.agent_socket != null)
        .agent
    else if (std.mem.eql(u8, kind, "forwarded-tcpip"))
        try c.findForward(try r.string(), try r.int()) orelse
            return c.refuseOpen(remote_id, .prohibited)
    else
        return c.refuseOpen(remote_id, .prohibited);
    errdefer target.free(c.gpa);
    const ch = try c.gpa.create(Channel);
    errdefer c.gpa.destroy(ch);
    ch.* = .{
        .mux = &c.mux,
        .remote_id = remote_id,
        .remote_window = remote_window,
        .remote_max_packet = remote_max_packet,
        .accepting = true,
    };
    const started = started: {
        c.mux.add(ch) catch |err| break :started err;
        c.carried.concurrent(c.io, carry, .{ c, ch, target }) catch |err| {
            c.mux.drop(ch);
            break :started err;
        };
        return;
    };
    if (started == error.Canceled) return error.Canceled;
    try c.refuseOpen(remote_id, .resource_shortage);
    target.free(c.gpa);
    c.gpa.destroy(ch);
}

/// Connects `ch` to `target`, and only then takes it.
fn carry(c: *Client, ch: *Channel, target: Target) void {
    defer {
        ch.deinit();
        c.gpa.destroy(ch);
    }
    defer target.free(c.gpa);
    const stream = c.dialTarget(target) catch |err| {
        if (target == .port) ForwardFailure.tell(
            c.forward_failure,
            target.port.host,
            target.port.port,
            err,
        );
        c.mux.drop(ch);
        return c.refuseOpen(ch.remote_id, .connect_failed) catch {};
    };
    if (c.mux.confirm(ch)) |_| {
        connection.pump(ch, stream, "");
    } else |_| {
        stream.close(c.io);
        ch.close();
    }
    ch.waitClosed();
}

fn dialTarget(c: *Client, target: Target) !Io.net.Stream {
    switch (target) {
        .agent => {
            const address = try Io.net.UnixAddress.init(c.agent_socket.?);
            return address.connect(c.io);
        },
        .port => |p| return connection.dial(c.io, p.host, p.port),
    }
}

/// A port the server listens on for this client (`forwardRemote`).
pub const RemoteForward = struct {
    client: *Client,
    /// Where it listens, as asked.
    address: []const u8,
    /// The port it listens on, chosen by the server if 0 was asked for.
    port: u16,
    host: []const u8,
    host_port: u16,
    next: ?*RemoteForward = null,

    /// Has the server stop listening, and frees it; connections under way go on.
    pub fn cancel(f: *RemoteForward) void {
        const c = f.client;
        c.asking.lockUncancelable(c.io);
        defer c.asking.unlock(c.io);
        f.unlink();
        defer f.free();
        // One that fails, or is refused, leaves nothing here that would take a connection.
        _ = c.ask("cancel-tcpip-forward", f, null) catch {};
    }

    fn unlink(f: *RemoteForward) void {
        const m = &f.client.mux;
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        var at = &f.client.forwards;
        while (at.*) |have| : (at = &have.next) if (have == f) {
            at.* = f.next;
            return;
        };
    }

    fn free(f: *RemoteForward) void {
        const gpa = f.client.gpa;
        gpa.free(f.address);
        gpa.free(f.host);
        gpa.destroy(f);
    }
};

/// Asks the server to listen on `address` (`""` for all of its own, `"localhost"`) and `port`
/// (0 for one it chooses: `RemoteForward.port`), and connects each connection made there to
/// `host`:`host_port` as seen from here (`ssh -R`), at most `Config.max_channels` at once,
/// sessions included. error.Refused when it will not. End it with `cancel`, or with the client.
pub fn forwardRemote(
    c: *Client,
    address: []const u8,
    port: u16,
    host: []const u8,
    host_port: u16,
) !*RemoteForward {
    const f = f: {
        const own_address = try c.gpa.dupe(u8, address);
        errdefer c.gpa.free(own_address);
        const own_host = try c.gpa.dupe(u8, host);
        errdefer c.gpa.free(own_host);
        const f = try c.gpa.create(RemoteForward);
        f.* = .{
            .client = c,
            .address = own_address,
            .port = port,
            .host = own_host,
            .host_port = host_port,
        };
        break :f f;
    };
    errdefer f.free();
    try c.asking.lock(c.io);
    defer c.asking.unlock(c.io);
    {
        c.mux.lock.lockUncancelable(c.io);
        defer c.mux.lock.unlock(c.io);
        f.next = c.forwards;
        c.forwards = f;
    }
    errdefer f.unlink();
    if (!try c.ask("tcpip-forward", f, f)) return error.Refused;
    return f;
}

/// Sends the global request `name` for `f` and waits for its answer; `chosen` learns the port,
/// if it asked for any. The caller holds `asking`, since answers bear no number. Waiting is not
/// cancelable: a late answer would be taken for the next one's.
fn ask(c: *Client, name: []const u8, f: *const RemoteForward, chosen: ?*RemoteForward) !bool {
    var b: wire.Builder = .init(c.gpa);
    defer b.deinit();
    try b.byte(msg.global_request);
    try b.string(name);
    try b.boolean(true);
    try b.string(f.address);
    try b.int(f.port);
    const m = &c.mux;
    {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        c.answer = .{ .awaited = chosen };
    }
    const sent = c.transport.send(b.bytes());
    m.lock.lockUncancelable(m.io);
    defer m.lock.unlock(m.io);
    // Before returning: `f` may be freed then.
    defer c.answer = .none;
    try sent;
    while (c.answer == .awaited and !c.ended)
        if (!m.pumped()) m.changed.waitUncancelable(m.io, &m.lock);
    return if (c.answer == .given) c.answer.given else error.Disconnected;
}

/// The server's answer to `ask`.
fn answered(c: *Client, payload: []const u8) !void {
    const m = &c.mux;
    m.lock.lockUncancelable(m.io);
    defer m.lock.unlock(m.io);
    if (c.answer != .awaited) return;
    const ok = payload[0] == msg.request_success;
    if (ok) if (c.answer.awaited) |f| if (f.port == 0) {
        var r: wire.Reader = .init(payload[1..]);
        f.port = std.math.cast(u16, try r.int()) orelse return error.ProtocolError;
        if (f.port == 0) return error.ProtocolError;
    };
    c.answer = .{ .given = ok };
    m.changed.broadcast(m.io);
}

/// Where a connection to `address`:`port` at the server goes; null if we asked for no such.
fn findForward(c: *Client, address: []const u8, port: u32) Allocator.Error!?Target {
    c.mux.lock.lockUncancelable(c.io);
    defer c.mux.lock.unlock(c.io);
    var at = c.forwards;
    while (at) |f| : (at = f.next) {
        if (f.port != port or !std.mem.eql(u8, f.address, address)) continue;
        // Copied: `cancel` frees it while a connection is being made.
        return .{ .port = .{ .host = try c.gpa.dupe(u8, f.host), .port = f.host_port } };
    }
    return null;
}

/// Opens a channel of `kind` (with `extra` after the window and packet size); the
/// caller frees it with `finishChannel`.
fn openChannel(c: *Client, kind: []const u8, extra: []const u8) !*Channel {
    const ch = try c.gpa.create(Channel);
    ch.* = .{ .mux = &c.mux, .opening = true };
    c.mux.open(ch, kind, extra) catch |err| {
        c.gpa.destroy(ch);
        return err;
    };
    ch.waitOpen() catch |err| {
        ch.waitClosed();
        c.gpa.destroy(ch);
        return err;
    };
    return ch;
}

/// Closes `ch`, waits for the server to close it too, and frees it.
fn finishChannel(c: *Client, ch: *Channel) void {
    ch.close();
    ch.waitClosed();
    ch.deinit();
    c.gpa.destroy(ch);
}

/// A session: a command or a shell, with its input, output, and exit status.
pub const Session = struct {
    client: *Client,
    channel: *Channel,

    /// Asks for a terminal of type `term` and `size` (before `shell` or `exec`).
    pub fn pty(s: Session, term: []const u8, size: connection.Size) !void {
        var b: wire.Builder = .init(s.client.gpa);
        defer b.deinit();
        try b.string(term);
        try b.int(size.width);
        try b.int(size.height);
        try b.int(0);
        try b.int(0);
        try b.string(&.{0});
        if (!try s.channel.request("pty-req", true, b.bytes())) return error.Refused;
    }

    /// Sets a variable for the command (servers take only those they allow).
    pub fn env(s: Session, name: []const u8, value: []const u8) !void {
        var b: wire.Builder = .init(s.client.gpa);
        defer b.deinit();
        try b.string(name);
        try b.string(value);
        _ = try s.channel.request("env", false, b.bytes());
    }

    /// Asks the server to forward the agent (`Config.agent_socket`) to this session, as
    /// `ssh -A` does (before `shell` or `exec`); error.Refused when it will not.
    pub fn forwardAgent(s: Session) !void {
        if (s.client.agent_socket == null) return error.Refused;
        if (!try s.channel.request("auth-agent-req@openssh.com", true, "")) return error.Refused;
    }

    /// Starts the user's shell.
    pub fn shell(s: Session) !void {
        if (!try s.channel.request("shell", true, "")) return error.Refused;
    }

    /// Runs `command`.
    pub fn exec(s: Session, command: []const u8) !void {
        var b: wire.Builder = .init(s.client.gpa);
        defer b.deinit();
        try b.string(command);
        if (!try s.channel.request("exec", true, b.bytes())) return error.Refused;
    }

    /// Says the terminal changed size.
    pub fn resize(s: Session, size: connection.Size) !void {
        var b: [16]u8 = @splat(0);
        std.mem.writeInt(u32, b[0..4], size.width, .big);
        std.mem.writeInt(u32, b[4..8], size.height, .big);
        _ = try s.channel.request("window-change", false, &b);
    }

    /// Sends a signal (`INT`, `TERM`, ...: the name without `SIG`).
    pub fn signal(s: Session, name: []const u8) !void {
        var b: wire.Builder = .init(s.client.gpa);
        defer b.deinit();
        try b.string(name);
        _ = try s.channel.request("signal", false, b.bytes());
    }

    /// Writes to the command's standard input, waiting for the window as needed.
    pub fn write(s: Session, bytes: []const u8) !void {
        try s.channel.write(msg.channel_data, bytes);
    }

    /// Ends the command's standard input.
    pub fn closeInput(s: Session) void {
        s.channel.sendEof();
    }

    /// The next output (`data` for standard output, `stderr`), `eof`, or `closed` once the
    /// session is over; `timeout` when nothing came in time.
    pub fn read(s: Session, timeout: Io.Timeout) Io.Cancelable!connection.Event {
        return s.channel.next(timeout);
    }

    /// The command's exit status, once the server sent it (null when it ended by a
    /// signal, or not yet).
    pub fn exitStatus(s: Session) ?u32 {
        const m = s.channel.mux;
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        return s.channel.exit_status;
    }

    /// Ends the session and frees it.
    pub fn close(s: Session) void {
        s.client.finishChannel(s.channel);
    }
};

/// Opens a session.
pub fn session(c: *Client) !Session {
    return .{ .client = c, .channel = try c.openChannel("session", "") };
}

/// Opens a session with the server's SFTP subsystem; close it before the client.
pub fn sftp(c: *Client) !SftpClient {
    const s = try c.session();
    var name: wire.Builder = .init(c.gpa);
    defer name.deinit();
    {
        errdefer s.close();
        try name.string("sftp");
        if (!try s.channel.request("subsystem", true, name.bytes())) return error.Refused;
    }
    return SftpClient.init(c.gpa, c.io, .{
        .context = s.channel,
        .read = sftpRead,
        .write = sftpWrite,
        .close = sftpClose,
    });
}

fn sftpRead(context: *anyopaque) transport_layer.Error![]const u8 {
    const channel: *Channel = @ptrCast(@alignCast(context));
    while (true) switch (try channel.next(.none)) {
        .data => |d| return d,
        .eof, .closed => return "",
        else => {},
    };
}

fn sftpWrite(context: *anyopaque, bytes: []const u8) transport_layer.Error!void {
    const channel: *Channel = @ptrCast(@alignCast(context));
    return channel.write(msg.channel_data, bytes);
}

fn sftpClose(context: *anyopaque) void {
    const channel: *Channel = @ptrCast(@alignCast(context));
    finishChannel(@fieldParentPtr("mux", channel.mux), channel);
}

pub const Result = struct {
    stdout: []u8,
    stderr: []u8,
    /// Null when the command ended without one (by a signal).
    status: ?u32,

    pub fn deinit(r: Result, gpa: Allocator) void {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
};

/// The most `run` keeps of each output.
pub const max_output = 64 * 1024 * 1024;

/// Runs `command` with no input and returns its output and exit status.
pub fn run(c: *Client, gpa: Allocator, command: []const u8) !Result {
    const s = try c.session();
    defer s.close();
    try s.exec(command);
    s.closeInput();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(gpa);
    while (true) {
        const event = try s.read(.none);
        const list, const d = switch (event) {
            .data => |d| .{ &out, d },
            .stderr => |d| .{ &err, d },
            .closed => break,
            else => continue,
        };
        if (list.items.len + d.len > max_output) return error.StreamTooLong;
        try list.appendSlice(gpa, d);
    }
    return .{
        .stdout = try out.toOwnedSlice(gpa),
        .stderr = try err.toOwnedSlice(gpa),
        .status = s.exitStatus(),
    };
}

/// Forwards each connection `listener` accepts to `host`:`port` as the server sees it
/// (`ssh -L`), each on its own task, until canceled.
pub fn forwardLocal(c: *Client, listener: *Io.net.Server, host: []const u8, port: u16) !void {
    return c.forwardEach(listener, forwardOne, .{ host, port });
}

/// Is a SOCKS proxy (versions 5, 4, and 4a, without authentication) for the connections
/// `listener` accepts: each goes from the server to where it asks, names resolved there
/// (`ssh -D`), on its own task, until canceled. Whoever can connect to `listener` can reach
/// what the server can, so listen on the loopback.
pub fn forwardDynamic(c: *Client, listener: *Io.net.Server) !void {
    return c.forwardEach(listener, forwardAsked, .{});
}

fn forwardEach(c: *Client, listener: *Io.net.Server, comptime one: anytype, args: anytype) !void {
    var group: Io.Group = .init;
    defer group.cancel(c.io);
    while (true) {
        const stream = try connection.accept(c.io, listener);
        group.concurrent(c.io, one, .{ c, stream } ++ args) catch stream.close(c.io);
    }
}

/// Opens a channel to `host`:`port` as the server sees it; null, once it is told, if it cannot.
fn openForward(c: *Client, host: []const u8, port: u16) ?*Channel {
    return c.openDirect(host, port) catch |err| {
        ForwardFailure.tell(c.forward_failure, host, port, err);
        return null;
    };
}

fn openDirect(c: *Client, host: []const u8, port: u16) !*Channel {
    var b: wire.Builder = .init(c.gpa);
    defer b.deinit();
    try b.string(host);
    try b.int(port);
    try b.string("127.0.0.1");
    try b.int(0);
    return c.openChannel("direct-tcpip", b.bytes());
}

fn forwardOne(c: *Client, stream: Io.net.Stream, host: []const u8, port: u16) void {
    const ch = c.openForward(host, port) orelse return stream.close(c.io);
    connection.pump(ch, stream, "");
    c.finishChannel(ch);
}

/// How long a program may take to say where it wants to go.
const socks_timeout: Io.Duration = .fromSeconds(60);

fn forwardAsked(c: *Client, stream: Io.net.Stream) void {
    var in_buffer: [1024]u8 = undefined;
    var out_buffer: [16]u8 = undefined;
    var in = stream.reader(c.io, &in_buffer);
    var out = stream.writer(c.io, &out_buffer);
    const ch, const version = open: {
        var host: [socks.max_host]u8 = undefined;
        const asked = withTimeout(c.io, socks_timeout, socks.read, .{
            &in.interface, &out.interface, &host,
        }, {}, dropNothing) catch return stream.close(c.io);
        const ch = c.openForward(asked.host, asked.port) orelse {
            socks.answer(&out.interface, asked.version, false) catch {};
            return stream.close(c.io);
        };
        break :open .{ ch, asked.version };
    };
    if (socks.answer(&out.interface, version, true)) |_|
        // Programs may send before they are answered.
        connection.pump(ch, stream, in.interface.buffered())
    else |_|
        stream.close(c.io);
    c.finishChannel(ch);
}

fn dropNothing(_: void, _: socks.Request) void {}
