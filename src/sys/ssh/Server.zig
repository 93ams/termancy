//! An SSH server for terminal programs, as Charm's wish: people connect with `ssh`, log in
//! with a public key or a password (or freely, for demos), and each session runs the
//! `handler` with what they asked for: a terminal (its type and size) and a shell, or a
//! command. A `Session` reads like a terminal (`next` gives input, resizes, and the end)
//! and writes like one, so a `tui.Program` runs over it with `runSession`. Port forwarding
//! (`ssh -L`, `ssh -R`) is off unless `direct_tcpip` or `tcpip_forward` allows it.
//!
//! ```zig
//! try sys.ssh.Server.listen(gpa, io, address, .{
//!     .host_key = host_key,
//!     .handler = serveCounter,
//!     .public_key = allowListed,
//! });
//! ```

const std = @import("std");
const event = @import("../system/event.zig");
const files = @import("../system/files.zig");
const Allocator = std.mem.Allocator;
const alone = @import("../system/listen.zig");
const Io = std.Io;
const wire = @import("wire.zig");
const keys = @import("keys.zig");
const transport = @import("transport.zig");
const connection = @import("connection.zig");
const Outbox = @import("Outbox.zig");
const certificate = @import("certificate.zig");
const sftp = @import("sftp.zig");
const Transport = transport.Transport;
const Channel = connection.Channel;
const msg = transport.msg;

pub const Config = struct {
    host_key: keys.KeyPair,
    /// Another, that no quantum computer forges, for clients that ask for it: OpenSSH since 10.6
    /// if it has no other key on file for the host, and this package's.
    post_quantum_host_key: ?*const keys.MldsaEd25519 = null,
    /// Runs once for each session (a shell or a command); the session ends when it
    /// returns. Runs on its own task.
    handler: *const fn (context: ?*anyopaque, session: *Session) anyerror!void,
    context: ?*anyopaque = null,
    /// Whether `user` may log in with `key` (already proven theirs); null for no public
    /// key logins.
    public_key: ?*const fn (
        context: ?*anyopaque,
        user: []const u8,
        key: keys.PublicKey,
    ) bool = null,
    /// The certificate authorities whose user certificates (`ssh-keygen -s`) log in as any
    /// of their principals, as sshd's `TrustedUserCAKeys`; see `certificate`.
    trusted_user_cas: []const keys.PublicKey = &.{},
    /// The last word on a certificate that is otherwise good, for `user`: to refuse a key, a
    /// serial number, or an authority that was revoked. `public_key` is not asked about them.
    certificate: ?*const fn (
        context: ?*anyopaque,
        user: []const u8,
        cert: *const certificate.Certificate,
    ) bool = null,
    /// What a login of `user` with a security key's `key` (`sk-`), which `public_key` let in, must
    /// say of whoever used it, as `keys.Authorized.userCheck` reads it from `authorized_keys`;
    /// null asks for a touch. A certificate says it itself.
    user_check: ?*const fn (
        context: ?*anyopaque,
        user: []const u8,
        key: keys.PublicKey,
    ) keys.UserCheck = null,
    /// Whether `user` may log in with `password`; null for no password logins.
    password: ?*const fn (context: ?*anyopaque, user: []const u8, password: []const u8) bool = null,
    /// Asks whoever logs in for something, such as a one-time code; null for no such logins.
    interactive: ?Interactive = null,
    /// Whether `user` may have the server connect to `host`:`port` for them (`ssh -L`,
    /// `direct-tcpip`); null refuses every such connection.
    direct_tcpip: ?*const fn (
        context: ?*anyopaque,
        user: []const u8,
        host: []const u8,
        port: u16,
    ) bool = null,
    /// Whether `user` may have the server listen on `address`:`port` and send what
    /// connects there back to them (`ssh -R`, `tcpip-forward`); null refuses.
    tcpip_forward: ?*const fn (
        context: ?*anyopaque,
        user: []const u8,
        address: []const u8,
        port: u16,
    ) bool = null,
    /// The `sftp` subsystem (what `sftp` and `scp` use), rooted at a directory; null
    /// refuses it. Sessions that ask for it never reach `handler`.
    sftp: ?sftp.Config = null,
    /// Whether a client's agent may be forwarded (`ssh -A`, `auth-agent-req@openssh.com`):
    /// the session's `agent_path` is then a Unix socket that reaches it.
    agent_forwarding: bool = false,
    /// Where forwarded agents' sockets go, each in a directory only this user can enter.
    agent_dir: []const u8 = "/tmp",
    /// Let anyone in without a key or password: for demos on a trusted network only.
    anyone: bool = false,
    /// Shown before logging in.
    banner: []const u8 = "",
    /// The version this server says it is.
    version: []const u8 = "SSH-2.0-termancy",
    /// Login attempts before hanging up.
    max_auth_tries: u8 = 6,
    /// Connections at once; more are turned away.
    max_connections: usize = 256,
    /// Of those, the ones from one address (for IPv6, one /64), logged in or not.
    max_connections_each: usize = 64,
    /// Of those, the ones that have not logged in yet, which cost whoever makes them nothing
    /// (as sshd's `MaxStartups`).
    max_logging_in: usize = 100,
    /// Of these, the ones from one address (for IPv6, one /64), so that one machine cannot
    /// keep everybody out.
    max_logging_in_each: usize = 20,
    /// Channels at once on a connection: its sessions, at most `max_sessions`, and forwarded
    /// connections, each of which may hold some 3 MiB when nobody takes what the client sends.
    max_channels: u32 = connection.default_max_channels,
    /// Hang up on a connection quiet this long before logging in.
    login_timeout: Io.Duration = .fromSeconds(60),
    /// When to exchange new keys.
    rekey: transport.Rekey = .{},
    /// The key exchanges to agree to, best first; `&transport.post_quantum_kex` turns away
    /// clients without one that a quantum computer does not break.
    kex_algorithms: []const []const u8 = &transport.kex_algorithms,
    /// Told who was let in, who was not, and what they ran.
    audit: ?Audit = null,
};

/// A login by questions and answers (`keyboard-interactive`, RFC 4256).
pub const Interactive = struct {
    context: ?*anyopaque = null,
    /// Whether to let `c.user` in, having asked (`c.ask`) what it takes, in one round or more.
    /// Called on the connection's task, which is canceled when `login_timeout` is over. An error
    /// refuses them, as false does. For a wrong answer return false rather than ask again:
    /// it is then one of `max_auth_tries`. Ask users that do not exist the same questions, or
    /// anyone can find out which do.
    check: *const fn (context: ?*anyopaque, c: *Conversation) anyerror!bool,
    /// Not a way in by itself, but the second step of every other (a key, a password, `anyone`),
    /// which no longer suffices.
    second: bool = false,
};

/// The questions of one login.
pub const Conversation = struct {
    /// Whom they log in as.
    user: []const u8,
    remote: Io.net.IpAddress,
    /// The key they have shown to be theirs, when this is the step after it.
    public_key: ?keys.PublicKey,
    io: Io,
    transport: *Transport,
    arena: std.heap.ArenaAllocator,
    /// The message with the last answers, overwritten once they are no longer needed.
    answers: []u8 = &.{},
    /// Why nothing more can be asked.
    failed: ?AskError = null,
    /// What the client sent in place of answers: another login request.
    instead: ?[]const u8 = null,

    pub const Prompt = struct {
        /// Shown as it is, so with its own ": "; not empty.
        text: []const u8,
        /// Whether what they type is shown.
        echo: bool = false,
    };

    pub const AskError = transport.Error || wire.Error || error{
        /// More or fewer answers than questions.
        WrongAnswers,
        /// They try another way in.
        Abandoned,
    };

    /// Shows `name` and `instruction` (either may be empty), asks `prompts` (or nothing, if there
    /// are none), and waits for the answers: one for each, valid until the next `ask` or the end.
    /// They are whatever the client sent: compare a secret with `secure.eql`. After an error the
    /// login fails, whatever `check` says.
    pub fn ask(
        c: *Conversation,
        name: []const u8,
        instruction: []const u8,
        prompts: []const Prompt,
    ) AskError![]const []const u8 {
        if (c.failed) |err| return err;
        return c.askNow(name, instruction, prompts) catch |err| {
            c.failed = err;
            return err;
        };
    }

    fn askNow(
        c: *Conversation,
        name: []const u8,
        instruction: []const u8,
        prompts: []const Prompt,
    ) AskError![]const []const u8 {
        c.forget();
        const arena = c.arena.allocator();
        {
            var b: wire.Builder = .init(arena);
            try b.byte(msg.userauth_info_request);
            for ([_][]const u8{ name, instruction, "" }) |text| try b.string(text);
            try b.int(@intCast(prompts.len));
            for (prompts) |prompt| {
                std.debug.assert(prompt.text.len > 0);
                try b.string(prompt.text);
                try b.boolean(prompt.echo);
            }
            try c.transport.send(b.bytes());
        }
        const out = try arena.alloc([]const u8, prompts.len);
        const payload = try c.transport.read();
        if (payload[0] == msg.userauth_request) {
            c.instead = payload;
            return error.Abandoned;
        }
        if (payload[0] != msg.userauth_info_response) return error.ProtocolError;
        // The transport's own buffer, which nobody else looks at until the next `read`.
        c.answers = @constCast(payload);
        try parseAnswers(payload, out);
        return out;
    }

    /// Reads an `SSH_MSG_USERAUTH_INFO_RESPONSE`, which must have `out.len` answers.
    pub fn parseAnswers(
        payload: []const u8,
        out: [][]const u8,
    ) (wire.Error || error{WrongAnswers})!void {
        var r: wire.Reader = .init(payload[1..]);
        if (try r.int() != out.len) return error.WrongAnswers;
        for (out) |*answer| answer.* = try r.string();
        if (!r.done()) return error.Malformed;
    }

    fn forget(c: *Conversation) void {
        std.crypto.secureZero(u8, c.answers);
        c.answers = &.{};
        _ = c.arena.reset(.retain_capacity);
    }
};

/// What becomes of each connection, for a log.
pub const Audit = struct {
    context: ?*anyopaque = null,
    /// Called from the connections' tasks, several at once. The entry's texts are the client's,
    /// and valid until this returns.
    record: *const fn (context: ?*anyopaque, io: Io, entry: *const Entry) void,

    pub const Entry = struct {
        remote: Io.net.IpAddress,
        /// Whom they log in as, or tried to; empty as long as they have not said.
        user: []const u8 = "",
        what: What,
    };

    pub const What = union(enum) {
        /// There are too many connections, in all or from there.
        turned_away,
        /// A login that failed; the connection may try others. Clients offer one key after
        /// another, so one of these comes before many a login that is accepted.
        refused: Method,
        /// The first of two steps (`Interactive.second`): not in yet.
        stepped: Method,
        accepted: Method,
        /// Gone without having logged in, and why.
        left: anyerror,
        started: Run,
        ended: Run,
    };

    pub const Method = enum { none, publickey, password, @"keyboard-interactive", other };

    pub const Run = struct {
        /// Null for a shell.
        command: ?[]const u8,
        /// Files are served, not a command run.
        sftp: bool,
    };

    fn tell(audit: ?Audit, io: Io, entry: Entry) void {
        if (audit) |a| a.record(a.context, io, &entry);
    }
};

/// A terminal's size, in cells.
pub const Size = connection.Size;

/// What a session's client sends.
pub const Event = union(enum) {
    /// Typed input (valid until the next `next`).
    data: []const u8,
    /// The terminal changed size.
    resize: Size,
    /// A signal (`INT`, `TERM`, `HUP`, ...).
    signal: []const u8,
    /// No more input will come; output still goes out.
    eof,
    /// The time given to `next` passed.
    timeout,
    /// The connection is gone.
    closed,
};

/// One session: who, what they asked for, and their terminal.
pub const Session = struct {
    /// The name they logged in as.
    user: []const u8,
    /// The key they logged in with, if they did with one (for a certificate, the key it
    /// certifies).
    public_key: ?keys.PublicKey,
    /// The key ID of the certificate they logged in with, if they did with one.
    certificate_id: ?[]const u8 = null,
    /// The command they asked for, when their certificate's `force-command` replaced it
    /// in `command`.
    original_command: ?[]const u8 = null,
    /// The address they connect from.
    remote: Io.net.IpAddress,
    /// The key exchange that protects the connection; see `transport.isPostQuantum`.
    kex: []const u8 = "",
    /// The command they gave (`ssh host command`), or null for a shell.
    command: ?[]const u8 = null,
    /// Their terminal, when they asked for one (`pty-req`).
    pty: ?Pty = null,
    /// The variables they sent (`SendEnv`), as `NAME=value`.
    env: std.ArrayList([]const u8) = .empty,
    /// Their forwarded agent (`ssh -A`), when they asked and `Config.agent_forwarding`
    /// allows: a Unix socket for `Agent.connect`, or for `SSH_AUTH_SOCK`. It lasts as long
    /// as the connection.
    agent_path: ?[]const u8 = null,

    channel: *Channel,

    pub const Pty = struct { term: []const u8, size: Size };

    /// Waits for input, a resize, a signal, or the end, at most until `timeout`.
    pub fn next(s: *Session, timeout: Io.Timeout) Io.Cancelable!Event {
        while (true) return switch (try s.channel.next(timeout)) {
            .data => |d| .{ .data = d },
            .stderr => continue,
            .resize => |size| .{ .resize = size },
            .signal => |name| .{ .signal = name },
            .eof => .eof,
            .timeout => .timeout,
            .closed => .closed,
        };
    }

    /// Whether they left, though input they sent before may still wait for `next`.
    pub fn isClosed(s: *Session) bool {
        return s.channel.isClosed();
    }

    /// Writes to their terminal (standard output), waiting for the window as needed.
    pub fn write(s: *Session, bytes: []const u8) transport.Error!void {
        return s.channel.write(msg.channel_data, bytes);
    }

    /// Writes to their standard error.
    pub fn writeStderr(s: *Session, bytes: []const u8) transport.Error!void {
        return s.channel.write(msg.channel_extended_data, bytes);
    }

    /// A writer over `write`, buffered in `buffer`.
    pub fn writer(s: *Session, buffer: []u8) SessionWriter {
        return .init(s.channel, buffer);
    }

    /// Ends the session with `status`, as the command's exit status.
    pub fn exit(s: *Session, status: u32) void {
        finish(s.channel, status);
    }

    /// The value of the variable `name` they sent, if they did.
    pub fn getEnv(s: *const Session, name: []const u8) ?[]const u8 {
        for (s.env.items) |entry| {
            if (entry.len > name.len and entry[name.len] == '=' and
                std.mem.startsWith(u8, entry, name))
                return entry[name.len + 1 ..];
        }
        return null;
    }
};

pub const SessionWriter = connection.ChannelWriter;

/// Sends the exit status, end of output, and close (once).
fn finish(c: *Channel, status: u32) void {
    const m = c.mux;
    m.lock.lockUncancelable(m.io);
    const already = c.sent_close or c.closed;
    m.lock.unlock(m.io);
    if (already) return;
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, status, .big);
    _ = c.request("exit-status", false, &b) catch {};
    c.sendEof();
    c.close();
}

/// A channel the server keeps: a session, or a forwarded connection.
const Served = struct {
    channel: Channel,
    session: Session,
    started: bool = false,
    /// Serves the `sftp` subsystem instead of running the handler.
    subsystem: bool = false,
    /// The task serving it.
    future: ?Io.Future(void) = null,
    /// Set by the task at its very end.
    done: std.atomic.Value(bool) = .init(false),
    /// A forwarded connection, whose task is canceled rather than awaited at the end.
    forward: bool = false,
    /// What its requests keep (terminal type, variables, command); freed with it.
    arena: std.heap.ArenaAllocator,
};

/// The most sessions at once on a connection, whatever `Config.max_channels`: each runs the
/// handler, where a forwarded connection only carries data.
const max_sessions = 8;

/// The most variables (`env` requests) a session keeps, and the longest one.
const max_env = 64;
const max_env_len = 4096;

/// The signals a client may send (RFC 4254 section 6.10); names outside are refused.
const signal_names = [_][]const u8{
    "ABRT", "ALRM", "FPE", "HUP", "ILL", "INT", "KILL", "PIPE", "QUIT", "SEGV", "TERM", "USR1",
    "USR2",
};

/// A listener `ssh -R` asked for.
const Forward = struct {
    address: []const u8,
    port: u16,
    listener: Io.net.Server,
    future: Io.Future(void) = undefined,
};

const max_forwards = 4;

/// The socket that reaches a client's forwarded agent.
const AgentSocket = struct {
    dir: files.TempDir,
    path: []const u8,
    listener: Io.net.Server,
    future: Io.Future(void) = undefined,
};

const Connection = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    config: *const Config,
    transport: Transport,
    remote: Io.net.IpAddress,
    user: []const u8 = "",
    public_key: ?keys.PublicKey = null,
    certificate_id: ?[]const u8 = null,
    /// A certificate's `force-command`.
    force_command: ?[]const u8 = null,
    /// What the login may do: all of it, or what its certificate grants.
    permits: certificate.Permits = .all,
    mux: connection.Mux,
    outbox: Outbox,
    /// Sessions the client closed whose handler has yet to notice, linked by `next_closed`.
    leaving: ?*Channel = null,
    forwards: [max_forwards]?*Forward = @splat(null),
    agent: ?*AgentSocket = null,
    /// Among those that have not logged in.
    place: ?Places.Place = null,

    fn run(conn: *Connection) !void {
        // A connection that has not logged in by the timeout is given up on. The login is
        // canceled, not cut off with `shutdown`: on Windows that does not wake a pending
        // read (docs/zig-issues.md, issue 4).
        const io = conn.io;
        var login: Login = .{ .conn = conn };
        var logging_in = try io.concurrent(Login.run, .{&login});
        const deadline: Io.Timeout = .{ .duration = .{ .raw = conn.config.login_timeout, .clock = .awake } };
        // Not `login.done.waitTimeout`: it also returns on a spurious wakeup, which would
        // give up on a login before its timeout.
        event.waitSet(&login.done, io, deadline) catch {};
        logging_in.cancel(io);
        const result: anyerror!void = login.result orelse error.Timeout;
        result catch |err| {
            // Canceled above, for the time it took.
            conn.tell(.{ .left = if (err == error.Canceled) error.Timeout else err });
            return err;
        };
        if (conn.place) |place| place.leave();
        conn.place = null;
        try conn.serve();
    }

    fn tell(conn: *Connection, what: Audit.What) void {
        Audit.tell(conn.config.audit, conn.io, .{
            .remote = conn.remote,
            .user = conn.user,
            .what = what,
        });
    }

    /// The handshake and the login, in a task of their own so that they can be given up on.
    const Login = struct {
        conn: *Connection,
        /// Null until they end.
        result: ?anyerror!void = null,
        done: Io.Event = .unset,

        fn run(l: *Login) void {
            l.result = l.go();
            l.done.set(l.conn.io);
        }

        fn go(l: *Login) !void {
            try l.conn.transport.handshake();
            try l.conn.authenticate();
        }
    };

    fn authenticate(conn: *Connection) !void {
        const t = &conn.transport;
        const asked = try t.read();
        if (asked[0] != msg.service_request) return error.ProtocolError;
        var r: wire.Reader = .init(asked[1..]);
        if (!std.mem.eql(u8, try r.string(), "ssh-userauth")) {
            t.disconnect(.service_not_available, "only ssh-userauth");
            return error.ProtocolError;
        }
        {
            var b: wire.Builder = .init(conn.gpa);
            defer b.deinit();
            try b.byte(msg.service_accept);
            try b.string("ssh-userauth");
            try t.send(b.bytes());
        }
        var tries: u8 = 0;
        // The first "none" is free: it asks which ways in there are.
        var asked_ways = false;
        var bannered = conn.config.banner.len == 0;
        // With a second step, whether the first is done: then only the second counts.
        const second = if (conn.config.interactive) |i| i.second else false;
        var stepped = false;
        var unread: ?[]const u8 = null;
        while (true) {
            const payload = unread orelse try t.read();
            unread = null;
            if (payload[0] != msg.userauth_request) return error.ProtocolError;
            if (!bannered) {
                bannered = true;
                var b: wire.Builder = .init(conn.gpa);
                defer b.deinit();
                try b.byte(msg.userauth_banner);
                try b.string(conn.config.banner);
                try b.string("");
                try t.send(b.bytes());
            }
            var ar: wire.Reader = .init(payload[1..]);
            var user = try ar.string();
            const service = try ar.string();
            const method = try ar.string();
            if (!std.mem.eql(u8, service, "ssh-connection")) return error.ProtocolError;
            if (!isText(user)) return error.ProtocolError;
            // The steps are one login's: nobody goes on as someone else.
            if (stepped and !std.mem.eql(u8, user, conn.user)) return error.ProtocolError;
            const by = std.meta.stringToEnum(Audit.Method, method) orelse .other;
            const its_turn = !second or stepped == (by == .@"keyboard-interactive");
            const ok = its_turn and switch (by) {
                .none => conn.config.anyone,
                .publickey => try conn.publicKeyAuth(user, &ar) orelse continue,
                .password => password: {
                    const check = conn.config.password orelse break :password false;
                    _ = try ar.boolean();
                    break :password check(conn.config.context, user, try ar.string());
                },
                .@"keyboard-interactive" => interactive: {
                    if (conn.config.interactive == null) break :interactive false;
                    // The request does not outlast the first answer.
                    conn.user = try conn.arena.dupe(u8, user);
                    user = conn.user;
                    break :interactive try conn.interactiveAuth(&unread);
                },
                .other => false,
            };
            const first = !asked_ways and by == .none;
            const halfway = ok and second and !stepped;
            if (ok or !first) Audit.tell(conn.config.audit, conn.io, .{
                .remote = conn.remote,
                .user = user,
                .what = if (halfway)
                    .{ .stepped = by }
                else if (ok)
                    .{ .accepted = by }
                else
                    .{ .refused = by },
            });
            // Kept for a login that fails too: whom it was tried as. There are only so many tries.
            if (user.ptr != conn.user.ptr) conn.user = try conn.arena.dupe(u8, user);
            if (halfway) {
                stepped = true;
                try conn.sendFailure(true, true);
                continue;
            }
            if (ok) {
                try t.send(&.{msg.userauth_success});
                return;
            }
            if (first) asked_ways = true else tries += 1;
            if (tries >= conn.config.max_auth_tries) {
                t.disconnect(.no_more_auth_methods_available, "too many tries");
                return error.AuthenticationFailed;
            }
            // A request given up for another gets no answer (RFC 4252 5).
            if (unread == null) try conn.sendFailure(stepped, false);
        }
    }

    /// Says which ways in are left, and whether the last one tried was a step.
    fn sendFailure(conn: *Connection, stepped: bool, step: bool) !void {
        const config = conn.config;
        const second = if (config.interactive) |i| i.second else false;
        const offered = [_]struct { []const u8, bool }{
            .{
                "publickey",
                !stepped and (config.public_key != null or config.trusted_user_cas.len > 0),
            },
            .{ "keyboard-interactive", config.interactive != null and stepped == second },
            .{ "password", !stepped and config.password != null },
        };
        var methods: [offered.len][]const u8 = undefined;
        var n: usize = 0;
        for (offered) |way| if (way[1]) {
            methods[n] = way[0];
            n += 1;
        };
        var b: wire.Builder = .init(conn.gpa);
        defer b.deinit();
        try b.byte(msg.userauth_failure);
        try b.names(methods[0..n]);
        try b.boolean(step);
        try conn.transport.send(b.bytes());
    }

    /// Whether the answers to the app's questions let `conn.user` in. In `unread`, the client's
    /// next request if it sent one instead of answers.
    fn interactiveAuth(conn: *Connection, unread: *?[]const u8) !bool {
        const interactive = conn.config.interactive.?;
        var c: Conversation = .{
            .user = conn.user,
            .remote = conn.remote,
            .public_key = conn.public_key,
            .io = conn.io,
            .transport = &conn.transport,
            .arena = .init(conn.gpa),
        };
        defer c.arena.deinit();
        defer c.forget();
        const good = interactive.check(interactive.context, &c);
        // First: `check` may have made something else of it.
        if (c.failed) |err| switch (err) {
            error.WrongAnswers => return false,
            error.Abandoned => {
                unread.* = c.instead;
                return false;
            },
            else => |e| return e,
        };
        return good catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| e,
            else => false,
        };
    }

    /// A public key login: true or false once proven, null after answering a query (is
    /// this key acceptable?) with `PK_OK`.
    fn publicKeyAuth(conn: *Connection, user: []const u8, r: *wire.Reader) !?bool {
        const signed = try r.boolean();
        const algorithm = try r.string();
        const blob = try r.string();
        var cert: ?certificate.Certificate = null;
        var checked: certificate.Checked = .{};
        const certified = certificate.withoutSuffix(algorithm);
        if (certified != null) {
            if (conn.config.trusted_user_cas.len == 0) return false;
            cert = certificate.parse(blob) catch return false;
            checked = cert.?.check(.{
                .trusted_cas = conn.config.trusted_user_cas,
                .user = user,
                .now = Io.Timestamp.now(conn.io, .real).toSeconds(),
                .remote = conn.remote,
            }) catch return false;
            if (!isText(cert.?.key_id) or !isText(checked.force_command orelse "")) return false;
            if (conn.config.certificate) |ask|
                if (!ask(conn.config.context, user, &cert.?)) return false;
        }
        const check = conn.config.public_key;
        if (cert == null and check == null) return false;
        const key = if (cert) |*c| c.key() else keys.PublicKey.parse(blob) catch return false;
        const plain = certified orelse algorithm;
        if (!key.signsAs(plain)) return false;
        if (!signed) {
            if (cert == null and !check.?(conn.config.context, user, key)) return false;
            var b: wire.Builder = .init(conn.gpa);
            defer b.deinit();
            try b.byte(msg.userauth_pk_ok);
            try b.string(algorithm);
            try b.string(blob);
            try conn.transport.send(b.bytes());
            return null;
        }
        const signature = try r.string();
        var data: wire.Builder = .init(conn.gpa);
        defer data.deinit();
        try data.string(&conn.transport.session_id.?);
        try data.byte(msg.userauth_request);
        try data.string(user);
        try data.string("ssh-connection");
        try data.string("publickey");
        try data.boolean(true);
        try data.string(algorithm);
        try data.string(blob);
        const user_check: keys.UserCheck = if (cert != null)
            checked.user
        else if (conn.config.user_check) |ask|
            ask(conn.config.context, user, key)
        else
            .{};
        key.verifyWith(plain, signature, data.bytes(), user_check) catch return false;
        if (cert == null and !check.?(conn.config.context, user, key)) return false;
        const kept = try conn.arena.dupe(u8, key.blob);
        conn.public_key = .{ .blob = kept, .kind = key.kind };
        if (cert) |c| {
            conn.certificate_id = try conn.arena.dupe(u8, c.key_id);
            if (checked.force_command) |command|
                conn.force_command = try conn.arena.dupe(u8, command);
            conn.permits = checked.permits;
        }
        return true;
    }

    fn serve(conn: *Connection) !void {
        try conn.mux.startOutbox(&conn.outbox);
        defer conn.closeAll();
        const t = &conn.transport;
        while (true) {
            const payload = t.read() catch |err| switch (err) {
                error.Disconnected, error.EndOfStream => return,
                else => |e| return e,
            };
            switch (try conn.mux.dispatch(payload)) {
                .done => continue,
                .closed => |c| {
                    conn.sweep();
                    conn.retire(c);
                    continue;
                },
                .unhandled => {},
            }
            var r: wire.Reader = .init(payload[1..]);
            switch (payload[0]) {
                msg.global_request => {
                    const name = try r.string();
                    const want_reply = try r.boolean();
                    const ok = if (std.mem.eql(u8, name, "tcpip-forward"))
                        conn.permits.port_forwarding and try conn.startForward(&r, want_reply)
                    else if (std.mem.eql(u8, name, "cancel-tcpip-forward"))
                        try conn.stopForward(&r)
                    else
                        false;
                    if (want_reply and !ok) try t.send(&.{msg.request_failure});
                    if (want_reply and ok and !std.mem.eql(u8, name, "tcpip-forward"))
                        try t.send(&.{msg.request_success});
                },
                msg.channel_open => try conn.open(&r),
                msg.channel_request => try conn.request(&r),
                msg.request_success, msg.request_failure => {},
                msg.service_request, msg.userauth_request => {},
                else => {
                    var b: [5]u8 = undefined;
                    b[0] = msg.unimplemented;
                    std.mem.writeInt(u32, b[1..5], t.recv_seq -% 1, .big);
                    try t.send(&b);
                },
            }
        }
    }

    fn served(conn: *Connection, id: u32) ?*Served {
        const c = conn.mux.get(id) orelse return null;
        return @fieldParentPtr("channel", c);
    }

    fn newServed(conn: *Connection, forward: bool) !*Served {
        const s = try conn.gpa.create(Served);
        s.* = .{
            .channel = .{ .mux = &conn.mux },
            .session = .{
                .user = conn.user,
                .public_key = conn.public_key,
                .certificate_id = conn.certificate_id,
                .remote = conn.remote,
                .kex = conn.transport.kex,
                .channel = undefined,
            },
            .forward = forward,
            .arena = .init(conn.gpa),
        };
        s.session.channel = &s.channel;
        return s;
    }

    fn refuse(conn: *Connection, sender: u32, reason: u32, why: []const u8) !void {
        var b: wire.Builder = .init(conn.gpa);
        defer b.deinit();
        try b.byte(msg.channel_open_failure);
        try b.int(sender);
        try b.int(reason);
        try b.string(why);
        try b.string("");
        return conn.transport.send(b.bytes());
    }

    fn open(conn: *Connection, r: *wire.Reader) !void {
        const kind = try r.string();
        const sender = try r.int();
        const window = try r.int();
        const packet = try r.int();
        const session = std.mem.eql(u8, kind, "session");
        var host: []const u8 = "";
        var port: u16 = 0;
        if (std.mem.eql(u8, kind, "direct-tcpip")) {
            host = try r.string();
            const asked = try r.int();
            const check = conn.config.direct_tcpip orelse
                return conn.refuse(sender, 1, "forwarding is off");
            if (!conn.permits.port_forwarding) return conn.refuse(sender, 1, "not allowed");
            if (asked > 65535 or !check(conn.config.context, conn.user, host, @intCast(asked)))
                return conn.refuse(sender, 1, "not allowed");
            port = @intCast(asked);
        } else if (!session) return conn.refuse(sender, 3, "only sessions and direct-tcpip");
        conn.sweep();
        if (session and conn.sessions() >= max_sessions)
            return conn.refuse(sender, 4, "too many sessions");
        const s = try conn.newServed(!session);
        s.channel.remote_id = sender;
        s.channel.remote_window = window;
        s.channel.remote_max_packet = @max(packet, 256);
        conn.mux.add(&s.channel) catch {
            conn.gpa.destroy(s);
            return conn.refuse(sender, 4, "too many channels");
        };
        if (session) return conn.confirm(&s.channel);
        host = try s.arena.allocator().dupe(u8, host);
        // Connecting may take long: the forwarding task does, and answers the open.
        s.future = conn.io.concurrent(connectForward, .{ conn, s, host, port }) catch {
            s.channel.refused = true;
            conn.sweep();
            return conn.refuse(sender, 2, "cannot connect here");
        };
    }

    fn sessions(conn: *Connection) usize {
        const m = &conn.mux;
        m.lock.lockUncancelable(conn.io);
        defer m.lock.unlock(conn.io);
        var n: usize = 0;
        for (m.channels.items) |slot| if (slot) |c| {
            const s: *const Served = @fieldParentPtr("channel", c);
            if (!s.forward) n += 1;
        };
        var left = conn.leaving;
        while (left) |c| : (left = c.next_closed) {
            const s: *const Served = @fieldParentPtr("channel", c);
            if (!s.forward) n += 1;
        }
        return n;
    }

    fn confirm(conn: *Connection, c: *Channel) !void {
        var b: wire.Builder = .init(conn.gpa);
        defer b.deinit();
        try b.byte(msg.channel_open_confirmation);
        try b.int(c.remote_id);
        try b.int(c.local_id);
        try b.int(connection.window_size);
        try b.int(connection.max_packet);
        try conn.transport.send(b.bytes());
    }

    /// `direct-tcpip`: connects, answers the open, and carries the data.
    fn connectForward(conn: *Connection, s: *Served, host: []const u8, port: u16) void {
        defer s.done.store(true, .release);
        const c = &s.channel;
        const stream = connection.dial(conn.io, host, port) catch {
            conn.refuse(c.remote_id, 2, "cannot connect") catch {};
            // Left for `sweep` to free.
            conn.mux.lock.lockUncancelable(conn.io);
            defer conn.mux.lock.unlock(conn.io);
            c.refused = true;
            c.closed = true;
            return;
        };
        conn.confirm(c) catch return stream.close(conn.io);
        connection.pump(c, stream, "");
    }

    /// Frees the channels refused after all (their forwarding could not connect), and those
    /// whose handler is done.
    fn sweep(conn: *Connection) void {
        var dead: ?*Channel = null;
        {
            const m = &conn.mux;
            m.lock.lockUncancelable(conn.io);
            defer m.lock.unlock(conn.io);
            for (m.channels.items) |*slot| if (slot.*) |c| if (c.refused) {
                c.next_closed = dead;
                dead = c;
                slot.* = null;
            };
        }
        conn.releaseAll(dead);
        const leaving = conn.leaving;
        conn.leaving = null;
        var next = leaving;
        while (next) |c| {
            next = c.next_closed;
            conn.retire(c);
        }
    }

    fn request(conn: *Connection, r: *wire.Reader) !void {
        const s = conn.served(try r.int()) orelse return;
        const c = &s.channel;
        const kind = try r.string();
        const want_reply = try r.boolean();
        var ok = true;
        // Kept with the channel, and bounded: a client cannot grow it without end.
        const arena = s.arena.allocator();
        // Once it is started, the session is its handler's: nothing of it changes any more.
        const setting = !s.started and !s.forward;
        if (s.forward) {
            ok = false;
        } else if (std.mem.eql(u8, kind, "pty-req") and setting and s.session.pty == null and
            conn.permits.pty)
        {
            const asked = try r.string();
            if (!isText(asked)) return error.ProtocolError;
            const term_name = try arena.dupe(u8, asked);
            const width = try r.int();
            const height = try r.int();
            s.session.pty = .{ .term = term_name, .size = sizeOf(width, height) };
        } else if (std.mem.eql(u8, kind, "env") and setting) {
            const name = try r.string();
            const value = try r.string();
            // Handlers put them in an environment, which takes no others.
            if (std.process.Environ.Map.validateKeyForPut(name) and isText(value) and
                s.session.env.items.len < max_env and name.len + value.len < max_env_len)
            {
                const pair = try std.fmt.allocPrint(arena, "{s}={s}", .{ name, value });
                try s.session.env.append(arena, pair);
            } else ok = false;
        } else if (std.mem.eql(u8, kind, "auth-agent-req@openssh.com") and setting) {
            ok = conn.config.agent_forwarding and conn.permits.agent_forwarding and
                conn.startAgent();
            if (ok) s.session.agent_path = conn.agent.?.path;
        } else if (std.mem.eql(u8, kind, "window-change")) {
            const size = sizeOf(try r.int(), try r.int());
            try conn.mux.lock.lock(conn.io);
            defer conn.mux.lock.unlock(conn.io);
            if (setting) if (s.session.pty) |*pty| {
                pty.size = size;
            };
            c.resize = size;
            c.changed.broadcast(conn.io);
        } else if (std.mem.eql(u8, kind, "signal")) {
            const asked = try r.string();
            for (signal_names) |name| {
                if (!std.mem.eql(u8, name, asked)) continue;
                try conn.mux.lock.lock(conn.io);
                defer conn.mux.lock.unlock(conn.io);
                c.signal = name;
                c.changed.broadcast(conn.io);
                break;
            } else ok = false;
        } else if ((std.mem.eql(u8, kind, "shell") or std.mem.eql(u8, kind, "exec") or
            std.mem.eql(u8, kind, "subsystem")) and !s.started)
        {
            if (std.mem.eql(u8, kind, "subsystem")) {
                const name = try r.string();
                if (conn.config.sftp == null or !std.mem.eql(u8, name, "sftp")) {
                    if (want_reply) try reply(c, false);
                    return;
                }
                // A certificate's forced command runs instead, as under sshd: the files
                // are not for a key held to one command.
                if (conn.force_command == null) s.subsystem = true;
                s.session.command = try arena.dupe(u8, name);
            }
            if (std.mem.eql(u8, kind, "exec")) {
                const command = try r.string();
                if (!isText(command)) return error.ProtocolError;
                s.session.command = try arena.dupe(u8, command);
            }
            if (conn.force_command) |forced| {
                s.session.original_command = s.session.command;
                s.session.command = forced;
            }
            s.started = true;
            if (want_reply) try reply(c, true);
            // The handler waits on input this task reads, so it needs a task of its own.
            s.future = conn.io.concurrent(runHandler, .{s}) catch {
                s.session.writeStderr("termancy: cannot start the session here\r\n") catch {};
                finish(c, 1);
                return;
            };
            return;
        } else ok = false;
        if (want_reply) try reply(c, ok);
    }

    fn reply(c: *Channel, ok: bool) !void {
        var b: [5]u8 = undefined;
        b[0] = if (ok) msg.channel_success else msg.channel_failure;
        std.mem.writeInt(u32, b[1..5], c.remote_id, .big);
        c.send(&b) catch |err| if (err != error.Disconnected) return err;
    }

    fn runHandler(s: *Served) void {
        defer s.done.store(true, .release);
        const conn: *Connection = @fieldParentPtr("mux", s.channel.mux);
        const what: Audit.Run = .{ .command = s.session.command, .sftp = s.subsystem };
        conn.tell(.{ .started = what });
        defer conn.tell(.{ .ended = what });
        const result = if (s.subsystem)
            sftp.serve(conn.gpa, conn.io, &s.session, conn.config.sftp.?)
        else
            conn.config.handler(conn.config.context, &s.session);
        result catch |err| {
            var text: [128]u8 = undefined;
            const shown = std.fmt.bufPrint(&text, "error: {s}\r\n", .{@errorName(err)}) catch
                "error\r\n";
            s.session.writeStderr(shown) catch {};
            finish(&s.channel, 1);
            return;
        };
        finish(&s.channel, 0);
    }

    /// Frees a channel the client closed, after its task ends.
    fn release(conn: *Connection, s: *Served) void {
        if (s.future) |*f| {
            if (s.forward) f.cancel(conn.io) else f.await(conn.io);
        }
        s.channel.deinit();
        s.arena.deinit();
        conn.gpa.destroy(s);
    }

    /// Frees a channel the client closed, now or, if its task goes on for a while (a handler,
    /// or the last data of a forwarded connection on its way), once that is over: the other
    /// channels do not wait for it.
    fn retire(conn: *Connection, c: *Channel) void {
        const s: *Served = @fieldParentPtr("channel", c);
        if (s.future == null or s.done.load(.acquire)) return conn.release(s);
        // Connections whose other end takes nothing do not pile up without end.
        if (s.forward and conn.leavingForwards() >= conn.mux.max_channels) return conn.release(s);
        c.next_closed = conn.leaving;
        conn.leaving = c;
    }

    fn leavingForwards(conn: *const Connection) usize {
        var n: usize = 0;
        var next = conn.leaving;
        while (next) |c| : (next = c.next_closed) {
            const s: *const Served = @fieldParentPtr("channel", c);
            if (s.forward) n += 1;
        }
        return n;
    }

    fn releaseAll(conn: *Connection, first: ?*Channel) void {
        var next = first;
        while (next) |c| {
            next = c.next_closed;
            conn.release(@fieldParentPtr("channel", c));
        }
    }

    /// `tcpip-forward`: listens where asked, if allowed; whether it does.
    fn startForward(conn: *Connection, r: *wire.Reader, want_reply: bool) !bool {
        const address = try r.string();
        const port = try r.int();
        const check = conn.config.tcpip_forward orelse return false;
        if (port > 65535 or !check(conn.config.context, conn.user, address, @intCast(port)))
            return false;
        const slot = for (&conn.forwards) |*f| {
            if (f.* == null) break f;
        } else return false;
        const any = address.len == 0 or std.mem.eql(u8, address, "*") or
            std.mem.eql(u8, address, "0.0.0.0");
        const local = std.mem.eql(u8, address, "localhost");
        const bind: []const u8 = if (any) "0.0.0.0" else if (local) "127.0.0.1" else address;
        const ip = Io.net.IpAddress.parse(bind, @intCast(port)) catch return false;
        const f = try conn.gpa.create(Forward);
        f.* = .{
            .address = try conn.arena.dupe(u8, address),
            .port = 0,
            .listener = alone.listen(conn.io, ip) catch {
                conn.gpa.destroy(f);
                return false;
            },
        };
        f.port = f.listener.socket.address.getPort();
        f.future = conn.io.concurrent(acceptForwarded, .{ conn, f }) catch {
            f.listener.deinit(conn.io);
            conn.gpa.destroy(f);
            return false;
        };
        slot.* = f;
        if (want_reply) {
            var b: [5]u8 = undefined;
            b[0] = msg.request_success;
            std.mem.writeInt(u32, b[1..5], f.port, .big);
            // The port goes back only when the server chose it.
            try conn.transport.send(if (port == 0) &b else b[0..1]);
        }
        return true;
    }

    /// `cancel-tcpip-forward`: whether there was such a listener.
    fn stopForward(conn: *Connection, r: *wire.Reader) !bool {
        const address = try r.string();
        const port = try r.int();
        for (&conn.forwards) |*slot| if (slot.*) |f| {
            if (f.port == port and std.mem.eql(u8, f.address, address)) {
                conn.endForward(f);
                slot.* = null;
                return true;
            }
        };
        return false;
    }

    fn endForward(conn: *Connection, f: *Forward) void {
        f.future.cancel(conn.io);
        f.listener.deinit(conn.io);
        conn.gpa.destroy(f);
    }

    /// Opens a `forwarded-tcpip` channel for each connection `f` accepts.
    fn acceptForwarded(conn: *Connection, f: *Forward) void {
        while (true) {
            const stream = connection.accept(conn.io, &f.listener) catch return;
            if (!conn.wentOn(stream, conn.forwardBack(f, stream))) return;
        }
    }

    /// Whether to accept more after `opened`, `stream`'s `openBack`; closes the stream if that
    /// failed. A cancel is seen once: swallowed here, the next accept would wait for ever.
    fn wentOn(conn: *Connection, stream: Io.net.Stream, opened: anyerror!bool) bool {
        return opened catch |err| {
            stream.close(conn.io);
            return err != error.Canceled;
        };
    }

    fn forwardBack(conn: *Connection, f: *Forward, stream: Io.net.Stream) !bool {
        var origin: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&origin);
        stream.socket.address.format(&w) catch {};
        const shown = w.buffered();
        const colon = std.mem.lastIndexOfScalar(u8, shown, ':') orelse shown.len;
        var b: wire.Builder = .init(conn.gpa);
        defer b.deinit();
        try b.string(f.address);
        try b.int(f.port);
        try b.string(std.mem.trim(u8, shown[0..colon], "[]"));
        try b.int(stream.socket.address.getPort());
        return conn.openBack(stream, "forwarded-tcpip", b.bytes());
    }

    /// Opens a channel of `kind` to the client for `stream`, and carries it once open. An
    /// error leaves the stream to the caller; false, once it is not, that nothing can be sent
    /// any more (or this task was canceled while it did).
    fn openBack(
        conn: *Connection,
        stream: Io.net.Stream,
        kind: []const u8,
        extra: []const u8,
    ) !bool {
        const s = try conn.newServed(true);
        s.channel.opening = true;
        conn.mux.add(&s.channel) catch |err| {
            conn.gpa.destroy(s);
            return err;
        };
        // The task starts before the open goes out: the reader frees the channel (and
        // awaits the task) once the client answers. From then on the task owns the stream.
        s.future = conn.io.concurrent(forwardOpened, .{ &s.channel, stream }) catch |err| {
            // Left for `sweep` to free.
            conn.mux.lock.lockUncancelable(conn.io);
            defer conn.mux.lock.unlock(conn.io);
            s.channel.refused = true;
            return err;
        };
        conn.mux.sendOpen(&s.channel, kind, extra) catch return false;
        return true;
    }

    /// The forwarded agent's socket, made on the first request; whether there is one.
    fn startAgent(conn: *Connection) bool {
        if (conn.agent != null) return true;
        if (comptime !Io.net.has_unix_sockets) return false;
        const io = conn.io;
        const a = conn.gpa.create(AgentSocket) catch return false;
        a.dir = files.TempDir.make(io, conn.arena, conn.config.agent_dir, "termancy-agent-") catch {
            conn.gpa.destroy(a);
            return false;
        };
        a.listener = listenIn(conn, a) catch {
            a.dir.remove(io) catch {};
            conn.gpa.destroy(a);
            return false;
        };
        a.future = io.concurrent(acceptAgent, .{ conn, a }) catch {
            conn.endAgent(a);
            return false;
        };
        conn.agent = a;
        return true;
    }

    fn listenIn(conn: *Connection, a: *AgentSocket) !Io.net.Server {
        a.path = try std.fmt.allocPrint(conn.arena, "{s}/agent.sock", .{a.dir.path});
        const address: Io.net.UnixAddress = try .init(a.path);
        return address.listen(conn.io, .{});
    }

    /// Opens an `auth-agent@openssh.com` channel for each connection to the agent socket.
    fn acceptAgent(conn: *Connection, a: *AgentSocket) void {
        while (true) {
            const stream = connection.accept(conn.io, &a.listener) catch return;
            const opened = conn.openBack(stream, "auth-agent@openssh.com", "");
            if (!conn.wentOn(stream, opened)) return;
        }
    }

    fn endAgent(conn: *Connection, a: *AgentSocket) void {
        // Removed even when the server is being canceled.
        const protection = conn.io.swapCancelProtection(.blocked);
        defer _ = conn.io.swapCancelProtection(protection);
        a.listener.deinit(conn.io);
        a.dir.remove(conn.io) catch {};
        conn.gpa.destroy(a);
    }

    fn forwardOpened(c: *Channel, stream: Io.net.Stream) void {
        const s: *Served = @fieldParentPtr("channel", c);
        defer s.done.store(true, .release);
        c.waitOpen() catch return stream.close(c.mux.io);
        connection.pump(c, stream, "");
    }

    fn closeAll(conn: *Connection) void {
        for (&conn.forwards) |*slot| if (slot.*) |f| {
            conn.endForward(f);
            slot.* = null;
        };
        if (conn.agent) |a| {
            a.future.cancel(conn.io);
            conn.endAgent(a);
            conn.agent = null;
        }
        conn.outbox.end();
        conn.releaseAll(conn.mux.closeAll());
        conn.releaseAll(conn.leaving);
        conn.leaving = null;
    }
};

/// Whether `bytes` may be a variable's value or an argument: handlers pass on what the client
/// sends as such, and a NUL would cut it short there, or worse.
fn isText(bytes: []const u8) bool {
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return false;
    return @import("builtin").os.tag != .windows or std.unicode.wtf8ValidateSlice(bytes);
}

/// A terminal size as the client sends it; 0 (unknown) means 80 by 24.
fn sizeOf(width: u32, height: u32) Size {
    return .{
        .width = if (width == 0) 80 else @intCast(@min(width, 1000)),
        .height = if (height == 0) 24 else @intCast(@min(height, 1000)),
    };
}

/// Serves one connection on `stream` until it ends; closes the stream.
pub fn serveConnection(
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    remote: Io.net.IpAddress,
    config: *const Config,
) void {
    serveOne(gpa, io, stream, remote, config, null);
}

fn serveOne(
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    remote: Io.net.IpAddress,
    config: *const Config,
    place: ?Places.Place,
) void {
    defer stream.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var in_buffer: [64 * 1024]u8 = undefined;
    var out_buffer: [64 * 1024]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &out_buffer);
    var conn: Connection = .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .io = io,
        .config = config,
        .transport = .init(
            gpa,
            io,
            &reader.interface,
            &writer.interface,
            config.host_key,
            config.version,
        ),
        .remote = remote,
        .mux = .{
            .gpa = gpa,
            .io = io,
            .transport = undefined,
            .max_channels = config.max_channels,
        },
        .outbox = .{ .gpa = gpa, .io = io, .to = &writer.interface },
        .place = place,
    };
    defer if (conn.place) |p| p.leave();
    conn.transport.socket_err = &reader.err;
    conn.transport.socket_write_err = &writer.err;
    conn.transport.rekey = config.rekey;
    conn.transport.post_quantum_host_key = config.post_quantum_host_key;
    conn.transport.kex_preference = config.kex_algorithms;
    conn.mux.transport = &conn.transport;
    defer conn.transport.deinit();
    defer conn.mux.deinit();
    defer conn.outbox.stop();
    conn.run() catch |err| switch (err) {
        error.ProtocolError,
        error.MacError,
        => conn.transport.disconnect(.protocol_error, "protocol error"),
        error.KeyExchangeFailed => conn.transport.disconnect(
            .key_exchange_failed,
            "no common algorithms",
        ),
        else => {},
    };
}

/// Listens on `address` and serves every connection on its own task, until canceled.
pub fn listen(gpa: Allocator, io: Io, address: Io.net.IpAddress, config: Config) !void {
    var server = try alone.listen(io, address);
    defer server.deinit(io);
    try serve(gpa, io, &server, &config);
}

/// Serves every connection `server` accepts, each on its own task, until canceled. A
/// failed accept that only concerns one connection, or a passing shortage of descriptors,
/// does not end it.
pub fn serve(gpa: Allocator, io: Io, server: *Io.net.Server, config: *const Config) !void {
    var group: Io.Group = .init;
    // Both freed after the group, whose connections leave them.
    var all: Places = try .init(gpa, io, config.max_connections, config.max_connections_each);
    defer gpa.free(all.taken);
    var waiting: Places = try .init(gpa, io, config.max_logging_in, config.max_logging_in_each);
    defer gpa.free(waiting.taken);
    defer group.cancel(io);
    while (true) {
        const stream = try connection.accept(io, server);
        const address = stream.socket.address;
        if (all.enter(address)) |place| {
            if (waiting.enter(address)) |login| {
                if (group.concurrent(io, servePlaced, .{ gpa, io, stream, config, place, login }))
                    continue
                else |_|
                    login.leave();
            }
            place.leave();
        }
        stream.close(io);
        Audit.tell(config.audit, io, .{ .remote = address, .what = .turned_away });
    }
}

/// Connections, by where they come from: only so many, in all and from one address.
const Places = struct {
    io: Io,
    lock: Io.Mutex = .init,
    each: usize,
    taken: []?Origin,

    const Origin = @import("../system/listen.zig").Origin;

    const Place = struct {
        places: *Places,
        index: usize,

        fn leave(p: Place) void {
            p.places.lock.lockUncancelable(p.places.io);
            defer p.places.lock.unlock(p.places.io);
            p.places.taken[p.index] = null;
        }
    };

    fn init(gpa: Allocator, io: Io, max: usize, each: usize) Allocator.Error!Places {
        const taken = try gpa.alloc(?Origin, max);
        @memset(taken, null);
        return .{ .io = io, .each = each, .taken = taken };
    }

    /// Null when there are too many, in all or from there.
    fn enter(w: *Places, address: Io.net.IpAddress) ?Place {
        const origin: Origin = .of(address);
        w.lock.lockUncancelable(w.io);
        defer w.lock.unlock(w.io);
        var same: usize = 0;
        var free: ?usize = null;
        for (w.taken, 0..) |place, i| if (place) |have| {
            if (std.meta.eql(have, origin)) same += 1;
        } else {
            free = i;
        };
        if (same >= w.each) return null;
        const index = free orelse return null;
        w.taken[index] = origin;
        return .{ .places = w, .index = index };
    }
};

fn servePlaced(
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    config: *const Config,
    place: Places.Place,
    login: Places.Place,
) void {
    defer place.leave();
    serveOne(gpa, io, stream, stream.socket.address, config, login);
}
