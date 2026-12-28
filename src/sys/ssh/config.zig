//! OpenSSH's client configuration (`ssh_config`, `~/.ssh/config`): what it says of one host.
//! The caller names the file, and nothing else is read but what it includes. Nothing in it is
//! run here; a `ProxyCommand` is returned for the caller to run.
//!
//! ```zig
//! const hops = try sys.ssh.config.route(arena, io, .{
//!     .path = path, .host = "db", .home = home, .local_user = user,
//! });
//! // The jump hosts in order, then the host itself: dial the first, and reach each next one
//! // with `Client.connectThrough`. The first may have a `proxy_command`, for
//! // `Client.connectProxyCommand`.
//! ```
//!
//! Followed: `Host` patterns with `!`, `Match` (`all`, `host`, `originalhost`, `user`,
//! `localuser`, `canonical`, each with `!`), `Include`, `HostName`, `User`, `Port`,
//! `IdentityFile`, `CertificateFile`, `IdentitiesOnly`, `UserKnownHostsFile`,
//! `GlobalKnownHostsFile`, `StrictHostKeyChecking`, `ProxyJump`, and `ProxyCommand`; the first
//! value given wins, except that every `IdentityFile` and `CertificateFile` counts. The tokens
//! `%h %n %p %r %u %d %%` are expanded, and a leading `~/`.
//!
//! What would send the connection another way and cannot be followed is
//! `error.Unsupported`, with `Query.problem` saying what and where: `CanonicalizeHostname`,
//! a `Match` that depends on a criterion not evaluated here (`exec`, `final`,
//! `localnetwork`, ...), and tokens not listed above. Any other option that is not followed
//! is listed in `Host.ignored`, unless it is known not to change how one connects or whom
//! one trusts (`LogLevel`, `ServerAliveInterval`, ...). Both only where the option applies
//! to the host.
//!
//! OpenSSH also refuses a `~/.ssh/config` that others may write; this does not check.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const known_hosts = @import("known_hosts.zig");
const transport = @import("transport.zig");
const gitignore = @import("walk").gitignore;

/// What to look up.
pub const Query = struct {
    /// The configuration file.
    path: []const u8,
    /// The host as the user named it.
    host: []const u8,
    /// The user and port given beside it (`user@host`, `-p`), which win over the file's.
    user: ?[]const u8 = null,
    port: ?u16 = null,
    /// The home directory: `~`, `%d`, and `.ssh` in it for relative `Include` paths.
    home: []const u8,
    /// The name of the user running the program: `%u`, `Match localuser`, and who to log in
    /// as when nothing says.
    local_user: []const u8,
    /// Set to what an `error.InvalidConfig` or `error.Unsupported` is about.
    problem: ?*Problem = null,
};

/// An option the file gives, and where.
pub const Problem = struct {
    path: []const u8 = "",
    line: usize = 0,
    /// The option (for `Match`, with the criterion).
    option: []const u8 = "",

    pub fn format(p: Problem, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}:{d}: {s}", .{ p.path, p.line, p.option });
    }
};

/// What the file says of a host.
pub const Host = struct {
    /// The host as the user named it.
    alias: []const u8,
    /// Where to connect, lowercase, and the name for `known_hosts`.
    hostname: []const u8,
    port: u16,
    user: []const u8,
    /// The keys to log in with, in order; empty when the file names none.
    identity_files: []const []const u8,
    /// The certificates (`-cert.pub` files) to log in with, for keys here or of the agent's.
    certificate_files: []const []const u8 = &.{},
    /// Use no key of the agent's that is not in `identity_files`.
    identities_only: bool,
    /// The `known_hosts` files; null when the file does not say, empty for `none`.
    known_hosts_files: ?[]const []const u8,
    /// The machine's `known_hosts` files, as `known_hosts_files`.
    global_known_hosts_files: ?[]const []const u8 = null,
    strict_host_key_checking: StrictHostKeyChecking,
    /// The hosts to go through, the first to connect to first. See `route`.
    jumps: []const Jump,
    /// The `ProxyCommand`, its tokens expanded: what carries the connection instead of TCP.
    /// `Client.connectProxyCommand` runs it.
    proxy_command: ?[]const u8 = null,
    /// Seconds for connecting, and for the server to exchange keys (`ConnectTimeout`).
    connect_timeout: ?u32 = null,
    /// The key exchanges to offer (`KexAlgorithms`), of `transport.kex_algorithms`.
    kex_algorithms: []const []const u8 = &transport.kex_algorithms,
    /// Record hosts by a hash of their name (`HashKnownHosts`, `known_hosts.Verifier.hash`).
    hash_known_hosts: bool = false,
    /// Say so when a connection's key exchange is not post-quantum (`WarnWeakCrypto`).
    warn_weak_crypto: bool = true,
    /// Options that apply and are not followed: show them to the user.
    ignored: []const Problem,
};

pub const StrictHostKeyChecking = enum {
    yes,
    ask,
    accept_new,
    no,

    /// The check nearest to it that `known_hosts.Verifier` has: `ask` refuses, as there is
    /// nobody to ask, and `no` still refuses a changed key, which OpenSSH would let in with a
    /// warning.
    pub fn policy(s: StrictHostKeyChecking) known_hosts.Verifier.Policy {
        return switch (s) {
            .yes, .ask => .strict,
            .accept_new, .no => .accept_new,
        };
    }
};

pub const Jump = struct { host: []const u8, user: ?[]const u8 = null, port: ?u16 = null };

pub const Error = error{
    /// OpenSSH would refuse the file too.
    InvalidConfig,
    /// See the top of the file.
    Unsupported,
    /// A host or user name in the `ProxyCommand` holds what a shell could take for more than a
    /// name (anything but letters, digits, `._:@+-`, and other than on Windows `/=,%` and bytes
    /// past ASCII; a leading `-` too): names come from links and other files, and must not run
    /// anything.
    UnsafeName,
    /// Files include each other, or too many.
    TooManyIncludes,
    /// A jump host is reached through itself.
    JumpLoop,
} || Io.Dir.ReadFileAllocError;

const max_file_len = 1 << 20;
const max_files = 256;
const max_include_depth = 16;
const max_route = 16;

/// What the file says of `query.host`. Everything returned is in `arena`.
pub fn resolve(arena: Allocator, io: Io, query: Query) Error!Host {
    return resolveWith(arena, io, query, null);
}

/// The hosts to connect to for `query.host`: its jump hosts, looked up in the same file (the
/// first one's own `ProxyJump` followed, as OpenSSH does), and it last.
pub fn route(arena: Allocator, io: Io, query: Query) Error![]const Host {
    var hops: std.ArrayList(Host) = .empty;
    try addRoute(arena, io, query, &hops, 0);
    return hops.items;
}

fn addRoute(
    arena: Allocator,
    io: Io,
    query: Query,
    hops: *std.ArrayList(Host),
    depth: usize,
) Error!void {
    const host = try resolve(arena, io, query);
    for (host.jumps, 0..) |jump, i| {
        if (depth + 1 >= max_route or hops.items.len >= max_route) return error.JumpLoop;
        var next = query;
        next.host = jump.host;
        next.user = jump.user;
        next.port = jump.port;
        if (i == 0) {
            try addRoute(arena, io, next, hops, depth + 1);
        } else try hops.append(arena, try resolveWith(arena, io, next, .none));
    }
    try hops.append(arena, host);
}

fn resolveWith(arena: Allocator, io: ?Io, query: Query, proxy: ?Proxy) Error!Host {
    var p: Parser = .{ .arena = arena, .io = io, .query = &query, .proxy = proxy };
    try p.file(query.path, 0, .yes);
    return p.finish();
}

/// `resolve` for the bytes of a file, following no `Include`. For tests.
pub fn resolveText(arena: Allocator, text: []const u8, query: Query) Error!Host {
    var p: Parser = .{ .arena = arena, .io = null, .query = &query };
    try p.lines(query.path, text, 0, .yes);
    return p.finish();
}

const Proxy = union(enum) {
    none,
    jumps: []const u8,
    command: struct { text: []const u8, at: Problem },
};

/// Whether the lines being read apply: `never` inside a file included from a block that does
/// not, whatever its own `Host` lines say.
const Active = enum { yes, no, never };

const Parser = struct {
    arena: Allocator,
    /// Null follows no `Include`.
    io: ?Io,
    query: *const Query,
    files: usize = 0,
    /// Where the parser is, for problems.
    path: []const u8 = "",
    line: usize = 0,

    hostname: ?[]const u8 = null,
    user: ?[]const u8 = null,
    port: ?u16 = null,
    identity_files: std.ArrayList(Placed) = .empty,
    certificate_files: std.ArrayList(Placed) = .empty,
    identities_only: ?bool = null,
    known_hosts_files: ?[]const []const u8 = null,
    known_hosts_at: Problem = .{},
    global_known_hosts_files: ?[]const []const u8 = null,
    strict: ?StrictHostKeyChecking = null,
    proxy: ?Proxy = null,
    connect_timeout: ?u32 = null,
    kex_algorithms: ?[]const []const u8 = null,
    hash_known_hosts: ?bool = null,
    warn_weak_crypto: ?bool = null,
    ignored: std.ArrayList(Problem) = .empty,

    const Placed = struct { path: []const u8, at: Problem };

    fn fail(p: *Parser, err: Error, option: []const u8) Error {
        if (p.query.problem) |out| out.* = .{ .path = p.path, .line = p.line, .option = option };
        return err;
    }

    fn file(p: *Parser, path: []const u8, depth: usize, active: Active) Error!void {
        p.files += 1;
        if (depth > max_include_depth or p.files > max_files) return error.TooManyIncludes;
        const limit: Io.Limit = .limited(max_file_len);
        const text = try Io.Dir.cwd().readFileAlloc(p.io.?, path, p.arena, limit);
        try p.lines(path, text, depth, active);
    }

    fn lines(
        p: *Parser,
        path: []const u8,
        text: []const u8,
        depth: usize,
        start: Active,
    ) Error!void {
        const outer: struct { []const u8, usize } = .{ p.path, p.line };
        p.path = path;
        p.line = 0;
        var active = start;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            p.line += 1;
            const line = std.mem.trim(u8, raw, " \t\r\x0c");
            if (line.len == 0 or line[0] == '#') continue;
            const end = std.mem.indexOfAny(u8, line, " \t\r\x0c=") orelse line.len;
            const option = try std.ascii.allocLowerString(p.arena, line[0..end]);
            // Spaces, and one `=` among them, part the option from its arguments.
            var rest = std.mem.trimStart(u8, line[end..], " \t\r\x0c");
            if (rest.len > 0 and rest[0] == '=')
                rest = std.mem.trimStart(u8, rest[1..], " \t\r\x0c");
            if (std.mem.eql(u8, option, "host")) {
                const patterns = try p.words(option, rest);
                const takes = hostMatches(patterns, p.query.host);
                if (active != .never) active = if (takes) .yes else .no;
            } else if (std.mem.eql(u8, option, "match")) {
                const criteria = try p.words(option, rest);
                if (active != .never) active = if (try p.match(criteria)) .yes else .no;
            } else if (std.mem.eql(u8, option, "include")) {
                for (try p.words(option, rest)) |arg|
                    try p.include(arg, depth, if (active == .yes) .yes else .never);
            } else if (active == .yes) try p.set(option, line[0..end], rest);
        }
        p.path, p.line = outer;
    }

    /// The arguments in `text`, as OpenSSH splits them: quotes, backslashes before a quote, a
    /// backslash, or a space, and a comment after them; at least one.
    fn words(p: *Parser, option: []const u8, text: []const u8) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (true) {
            while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
            if (i == text.len or text[i] == '#') break;
            var got: std.ArrayList(u8) = .empty;
            var quote: u8 = 0;
            while (i < text.len) : (i += 1) {
                const c = text[i];
                if (c == '\\' and i + 1 < text.len and
                    (std.mem.indexOfScalar(u8, "'\"\\", text[i + 1]) != null or
                        (quote == 0 and text[i + 1] == ' ')))
                {
                    i += 1;
                    try got.append(p.arena, text[i]);
                } else if (quote == 0 and (c == ' ' or c == '\t')) {
                    break;
                } else if (quote == 0 and (c == '"' or c == '\'')) {
                    quote = c;
                } else if (quote != 0 and c == quote) {
                    quote = 0;
                } else try got.append(p.arena, c);
            }
            if (quote != 0) return p.fail(error.InvalidConfig, option);
            try out.append(p.arena, got.items);
        }
        if (out.items.len == 0) return p.fail(error.InvalidConfig, option);
        return out.items;
    }

    /// The option's only argument.
    fn word(p: *Parser, option: []const u8, text: []const u8) Error![]const u8 {
        const list = try p.words(option, text);
        if (list.len != 1 or list[0].len == 0) return p.fail(error.InvalidConfig, option);
        return list[0];
    }

    fn set(p: *Parser, option: []const u8, spelled: []const u8, rest: []const u8) Error!void {
        const Option = enum {
            hostname,
            user,
            port,
            identityfile,
            certificatefile,
            identitiesonly,
            userknownhostsfile,
            globalknownhostsfile,
            stricthostkeychecking,
            proxyjump,
            proxycommand,
            connecttimeout,
            kexalgorithms,
            hashknownhosts,
            warnweakcrypto,
        };
        const known = std.meta.stringToEnum(Option, option) orelse
            return p.other(option, spelled, rest);
        switch (known) {
            .hostname => {
                const v = try p.word(spelled, rest);
                if (p.hostname != null) return;
                // Only %h, which is the name given: the others are not known yet.
                p.hostname = try p.expand(spelled, v, .{ .h = p.query.host });
            },
            .user => {
                const v = try p.word(spelled, rest);
                if (p.user == null) p.user = v;
            },
            .port => {
                const n = std.fmt.parseInt(u16, try p.word(spelled, rest), 10) catch 0;
                if (n == 0) return p.fail(error.InvalidConfig, spelled);
                if (p.port == null) p.port = n;
            },
            .identityfile, .certificatefile => {
                const v = try p.word(spelled, rest);
                const list =
                    if (known == .identityfile) &p.identity_files else &p.certificate_files;
                for (list.items) |have| if (std.mem.eql(u8, have.path, v)) return;
                try list.append(p.arena, .{ .path = v, .at = p.here(spelled) });
            },
            .identitiesonly => {
                const v = parseBool(try p.word(spelled, rest)) orelse
                    return p.fail(error.InvalidConfig, spelled);
                if (p.identities_only == null) p.identities_only = v;
            },
            .userknownhostsfile => {
                const list = try p.words(spelled, rest);
                if (p.known_hosts_files != null) return;
                p.known_hosts_files = list;
                p.known_hosts_at = p.here(spelled);
            },
            // As it is: neither tokens nor `~` mean anything here.
            .globalknownhostsfile => {
                const list = try p.words(spelled, rest);
                if (p.global_known_hosts_files == null)
                    p.global_known_hosts_files = if (isNone(list)) &.{} else list;
            },
            .stricthostkeychecking => {
                const v = try p.word(spelled, rest);
                const s: StrictHostKeyChecking = if (parseBool(v)) |b|
                    (if (b) .yes else .no)
                else if (std.ascii.eqlIgnoreCase(v, "ask"))
                    .ask
                else if (std.ascii.eqlIgnoreCase(v, "accept-new"))
                    .accept_new
                else if (std.ascii.eqlIgnoreCase(v, "off"))
                    .no
                else
                    return p.fail(error.InvalidConfig, spelled);
                if (p.strict == null) p.strict = s;
            },
            .proxyjump => {
                const v = try p.word(spelled, rest);
                if (p.proxy != null) return;
                if (std.ascii.eqlIgnoreCase(v, "none")) {
                    p.proxy = .none;
                    return;
                }
                p.proxy = .{ .jumps = v };
                // Checked here, where the line is known; read again once the tokens are.
                _ = try p.parseJumps(spelled, v);
            },
            .proxycommand => {
                // The rest of the line, whatever it holds: a shell reads it.
                if (rest.len == 0) return p.fail(error.InvalidConfig, spelled);
                if (p.proxy != null) return;
                p.proxy = if (std.ascii.eqlIgnoreCase(rest, "none"))
                    .none
                else
                    .{ .command = .{ .text = rest, .at = p.here(spelled) } };
            },
            .connecttimeout => {
                const v = try p.word(spelled, rest);
                // As if it were not there: a later one counts.
                if (std.mem.eql(u8, v, "none")) return;
                const n = parseSeconds(v) orelse return p.fail(error.InvalidConfig, spelled);
                if (p.connect_timeout == null) p.connect_timeout = n;
            },
            .kexalgorithms => {
                const v = try p.word(spelled, rest);
                if (p.kex_algorithms != null) return;
                const kex = try kexAlgorithms(p.arena, v);
                if (kex.len == 0) return p.fail(error.Unsupported, spelled);
                p.kex_algorithms = kex;
            },
            .hashknownhosts => {
                const v = parseBool(try p.word(spelled, rest)) orelse
                    return p.fail(error.InvalidConfig, spelled);
                if (p.hash_known_hosts == null) p.hash_known_hosts = v;
            },
            .warnweakcrypto => {
                const v = try p.word(spelled, rest);
                const warn = if (std.ascii.eqlIgnoreCase(v, "no-pq-kex"))
                    false
                else
                    parseBool(v) orelse return p.fail(error.InvalidConfig, spelled);
                if (p.warn_weak_crypto == null) p.warn_weak_crypto = warn;
            },
        }
    }

    /// An option that is not followed: refused, listed, or known not to matter.
    fn other(p: *Parser, option: []const u8, spelled: []const u8, rest: []const u8) Error!void {
        const off = std.ascii.eqlIgnoreCase(rest, "no") or std.ascii.eqlIgnoreCase(rest, "none") or
            std.ascii.eqlIgnoreCase(rest, "false");
        if (std.mem.eql(u8, option, "canonicalizehostname"))
            return if (off) {} else p.fail(error.Unsupported, spelled);
        for (harmless) |name| if (std.mem.eql(u8, option, name)) return;
        if (off) for (harmless_off) |name| if (std.mem.eql(u8, option, name)) return;
        try p.ignored.append(p.arena, p.here(spelled));
    }

    fn here(p: *const Parser, option: []const u8) Problem {
        return .{ .path = p.path, .line = p.line, .option = option };
    }

    /// Whether every criterion of a `Match` line holds.
    fn match(p: *Parser, args: []const []const u8) Error!bool {
        var result = true;
        var unknown: ?[]const u8 = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            var name = args[i];
            const negated = name.len > 0 and name[0] == '!';
            if (negated) name = name[1..];
            const eq = std.mem.indexOfScalar(u8, name, '=');
            const value = if (eq) |at| name[at + 1 ..] else null;
            if (eq) |at| name = name[0..at];
            const Criterion = enum {
                all,
                canonical,
                final,
                host,
                originalhost,
                user,
                localuser,
            };
            const lower = try std.ascii.allocLowerString(p.arena, name);
            const criterion = std.meta.stringToEnum(Criterion, lower);
            const holds = switch (criterion orelse {
                // Its argument, if it takes one, is only skipped: nothing is run.
                unknown = name;
                if (value == null) i += 1;
                continue;
            }) {
                .all => {
                    // Alone, or after `canonical` or `final` alone.
                    if (args.len != i + 1 or i > 1)
                        return p.fail(error.InvalidConfig, "Match all");
                    if (i == 1) for ([_][]const u8{ "canonical", "final" }) |first| {
                        if (std.ascii.eqlIgnoreCase(args[0], first)) break;
                    } else return p.fail(error.InvalidConfig, "Match all");
                    if (negated) result = false;
                    continue;
                },
                // Names are never made canonical here.
                .canonical => false,
                .final => {
                    unknown = name;
                    continue;
                },
                .host, .originalhost, .user, .localuser => |c| holds: {
                    const list = value orelse next: {
                        i += 1;
                        if (i == args.len) return p.fail(error.InvalidConfig, "Match");
                        break :next args[i];
                    };
                    break :holds listMatches(list, switch (c) {
                        .host => p.hostname orelse p.query.host,
                        .originalhost => p.query.host,
                        .user => p.query.user orelse p.user orelse p.query.local_user,
                        .localuser => p.query.local_user,
                        else => unreachable,
                    }, c == .host or c == .originalhost);
                },
            };
            if (holds == negated) result = false;
        }
        // What cannot be evaluated matters only if the rest holds.
        if (result) if (unknown) |name|
            return p.fail(error.Unsupported, try std.fmt.allocPrint(p.arena, "Match {s}", .{name}));
        return result;
    }

    fn include(p: *Parser, arg: []const u8, depth: usize, active: Active) Error!void {
        const io = p.io orelse return;
        const path = try p.tilde("Include", arg);
        const full = if (std.fs.path.isAbsolute(path))
            path
        else
            try std.fs.path.join(p.arena, &.{ p.query.home, ".ssh", path });
        var found: std.ArrayList([]const u8) = .empty;
        try globPaths(p.arena, io, full, &found);
        for (found.items) |name| p.file(name, depth + 1, active) catch |err| switch (err) {
            error.FileNotFound => {},
            // OpenSSH goes on too, after a message.
            error.AccessDenied, error.PermissionDenied, error.IsDir => {
                const what = try std.fmt.allocPrint(p.arena, "Include {s}", .{name});
                try p.ignored.append(p.arena, p.here(what));
            },
            else => |e| return e,
        };
    }

    fn tilde(p: *Parser, option: []const u8, path: []const u8) Error![]const u8 {
        if (path.len == 0 or path[0] != '~') return path;
        if (path.len == 1) return p.query.home;
        // Another user's home (`~bob/key`) would have to be looked up.
        if (path[1] != '/') return p.fail(error.Unsupported, option);
        return std.mem.concat(p.arena, u8, &.{ p.query.home, path[1..] });
    }

    /// What each token stands for; null where it cannot be used.
    const Tokens = struct {
        h: ?[]const u8 = null,
        n: ?[]const u8 = null,
        p: ?[]const u8 = null,
        r: ?[]const u8 = null,
        u: ?[]const u8 = null,
        d: ?[]const u8 = null,
    };

    fn expand(p: *Parser, option: []const u8, text: []const u8, tokens: Tokens) Error![]const u8 {
        if (std.mem.indexOf(u8, text, "${") != null) return p.fail(error.Unsupported, option);
        return p.expandTokens(option, text, tokens);
    }

    fn expandTokens(
        p: *Parser,
        option: []const u8,
        text: []const u8,
        tokens: Tokens,
    ) Error![]const u8 {
        if (std.mem.indexOfScalar(u8, text, '%') == null) return text;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] != '%') {
                try out.append(p.arena, text[i]);
                continue;
            }
            i += 1;
            const value: ?[]const u8 = switch (if (i < text.len) text[i] else 0) {
                '%' => "%",
                inline 'h', 'n', 'p', 'r', 'u', 'd' => |c| @field(tokens, &.{c}),
                else => null,
            };
            try out.appendSlice(p.arena, value orelse return p.fail(error.Unsupported, option));
        }
        return out.items;
    }

    /// A command for a shell, its variables left to it; the names put in must not be able to
    /// say anything to it.
    fn expandCommand(
        p: *Parser,
        option: []const u8,
        text: []const u8,
        tokens: Tokens,
    ) Error![]const u8 {
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, i, '%')) |at| : (i = at + 2) {
            const name = switch (if (at + 1 < text.len) text[at + 1] else 0) {
                'h' => tokens.h.?,
                'n' => tokens.n.?,
                'r' => tokens.r.?,
                else => continue,
            };
            if (!isPlainName(name, builtin.os.tag)) return p.fail(error.UnsafeName, option);
        }
        return p.expandTokens(option, text, .{
            .h = tokens.h,
            .n = tokens.n,
            .p = tokens.p,
            .r = tokens.r,
        });
    }

    /// `[user@]host[:port]` or `ssh://...`, separated by commas.
    fn parseJumps(p: *Parser, option: []const u8, text: []const u8) Error![]const Jump {
        var out: std.ArrayList(Jump) = .empty;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |item| {
            const jump = parseJump(item) orelse return p.fail(error.InvalidConfig, option);
            try out.append(p.arena, jump);
        }
        return out.items;
    }

    fn expandFiles(p: *Parser, files: []const Placed, tokens: Tokens) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (files) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.path, "none")) continue;
            p.path = entry.at.path;
            p.line = entry.at.line;
            const path = try p.tilde(entry.at.option, entry.path);
            try out.append(p.arena, try p.expand(entry.at.option, path, tokens));
        }
        return out.items;
    }

    fn finish(p: *Parser) Error!Host {
        const q = p.query;
        const hostname = try std.ascii.allocLowerString(p.arena, p.hostname orelse q.host);
        const port = q.port orelse p.port orelse 22;
        var tokens: Tokens = .{
            .h = hostname,
            .n = q.host,
            .p = try std.fmt.allocPrint(p.arena, "{d}", .{port}),
            .u = q.local_user,
            .d = q.home,
        };
        const user = q.user orelse if (p.user) |u|
            try p.expand("User", u, tokens)
        else
            q.local_user;
        tokens.r = user;
        const identities = try p.expandFiles(p.identity_files.items, tokens);
        const certificates = try p.expandFiles(p.certificate_files.items, tokens);
        var known: ?[]const []const u8 = null;
        if (p.known_hosts_files) |list| {
            const at = p.known_hosts_at;
            p.path = at.path;
            p.line = at.line;
            const out = try p.arena.alloc([]const u8, if (isNone(list)) 0 else list.len);
            for (out, list[0..out.len]) |*to, from|
                to.* = try p.expand(at.option, try p.tilde(at.option, from), tokens);
            known = out;
        }
        var hops: []const Jump = &.{};
        var command: ?[]const u8 = null;
        if (p.proxy) |proxy| switch (proxy) {
            .none => {},
            .jumps => |text| hops =
                try p.parseJumps("ProxyJump", try p.expand("ProxyJump", text, tokens)),
            .command => |c| {
                p.path = c.at.path;
                p.line = c.at.line;
                command = try p.expandCommand(c.at.option, c.text, tokens);
            },
        };
        return .{
            .alias = q.host,
            .hostname = hostname,
            .port = port,
            .user = user,
            .identity_files = identities,
            .certificate_files = certificates,
            .identities_only = p.identities_only orelse false,
            .known_hosts_files = known,
            .global_known_hosts_files = p.global_known_hosts_files,
            .strict_host_key_checking = p.strict orelse .ask,
            .jumps = hops,
            .proxy_command = command,
            .connect_timeout = p.connect_timeout,
            .kex_algorithms = p.kex_algorithms orelse &transport.kex_algorithms,
            .hash_known_hosts = p.hash_known_hosts orelse false,
            .warn_weak_crypto = p.warn_weak_crypto orelse true,
            .ignored = p.ignored.items,
        };
    }
};

fn isNone(list: []const []const u8) bool {
    return list.len == 1 and std.ascii.eqlIgnoreCase(list[0], "none");
}

/// Whether a shell takes `name` for a word, and a program for no option; see
/// `error.UnsafeName`.
fn isPlainName(name: []const u8, os: std.Target.Os.Tag) bool {
    if (name.len == 0 or name[0] == '-') return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', ':', '@', '+', '-' => {},
        // On Windows a batch file expands `%` again and splits its arguments at `,` and `=`, `/`
        // starts an option, and other characters may turn into quotes, on their way to a program
        // that does not know Unicode.
        '/', '=', ',', '%', 0x80...0xff => if (os == .windows) return false,
        else => return false,
    };
    return true;
}

fn parseBool(text: []const u8) ?bool {
    for ([_][]const u8{ "yes", "true" }) |t| if (std.ascii.eqlIgnoreCase(text, t)) return true;
    for ([_][]const u8{ "no", "false" }) |t| if (std.ascii.eqlIgnoreCase(text, t)) return false;
    return null;
}

/// A time as OpenSSH writes them: seconds, or numbers with units (`1m30s`); not 0.
fn parseSeconds(text: []const u8) ?u32 {
    var total: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        const n = std.fmt.parseInt(u32, text[start..i], 10) catch return null;
        const unit: u32 = if (i == text.len) 1 else switch (std.ascii.toLower(text[i])) {
            's' => 1,
            'm' => 60,
            'h' => 60 * 60,
            'd' => 24 * 60 * 60,
            'w' => 7 * 24 * 60 * 60,
            else => return null,
        };
        i += 1;
        total = std.math.add(u32, total, std.math.mul(u32, n, unit) catch return null) catch
            return null;
    }
    return if (total == 0) null else total;
}

/// Of the key exchanges there are here, those that `text` (`KexAlgorithms`) leaves, in its order.
fn kexAlgorithms(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    const all = &transport.kex_algorithms;
    const sign: u8 = if (text.len > 0) text[0] else 0;
    // More than all of them there cannot be.
    if (sign == '+') return all;
    var out: std.ArrayList([]const u8) = .empty;
    if (sign == '-') {
        for (all) |name| if (!listMatches(text[1..], name, false)) try out.append(arena, name);
        return out.items;
    }
    var it = std.mem.splitScalar(u8, if (sign == '^') text[1..] else text, ',');
    while (it.next()) |asked| try addKex(arena, &out, asked);
    if (sign == '^') for (all) |name| try addKex(arena, &out, name);
    return out.items;
}

fn addKex(arena: Allocator, out: *std.ArrayList([]const u8), asked: []const u8) !void {
    for (out.items) |have| if (std.mem.eql(u8, have, asked)) return;
    for (&transport.kex_algorithms) |name|
        if (std.mem.eql(u8, name, asked)) try out.append(arena, name);
}

/// Whether a `Host` line takes `host`: one pattern does, and no negated one. Case counts.
fn hostMatches(patterns: []const []const u8, host: []const u8) bool {
    var matched = false;
    for (patterns) |pattern| {
        if (pattern.len > 0 and pattern[0] == '!') {
            if (known_hosts.glob(pattern[1..], host, false)) return false;
        } else if (known_hosts.glob(pattern, host, false)) matched = true;
    }
    return matched;
}

/// The same for the comma-separated list of a `Match` criterion.
fn listMatches(list: []const u8, text: []const u8, fold: bool) bool {
    var matched = false;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |pattern| {
        if (pattern.len > 0 and pattern[0] == '!') {
            if (known_hosts.glob(pattern[1..], text, fold)) return false;
        } else if (known_hosts.glob(pattern, text, fold)) matched = true;
    }
    return matched;
}

fn parseJump(item: []const u8) ?Jump {
    var text = item;
    if (std.ascii.startsWithIgnoreCase(text, "ssh://")) {
        text = std.mem.trimEnd(u8, text["ssh://".len..], "/");
    }
    var jump: Jump = .{ .host = text };
    if (std.mem.lastIndexOfScalar(u8, text, '@')) |at| {
        if (at == 0) return null;
        jump.user = text[0..at];
        jump.host = text[at + 1 ..];
    }
    var port: ?[]const u8 = null;
    if (jump.host.len > 0 and jump.host[0] == '[') {
        const end = std.mem.indexOfScalar(u8, jump.host, ']') orelse return null;
        const after = jump.host[end + 1 ..];
        jump.host = jump.host[1..end];
        if (after.len > 0) {
            if (after[0] != ':') return null;
            port = after[1..];
        }
    } else if (std.mem.indexOfScalar(u8, jump.host, ':')) |colon| {
        port = jump.host[colon + 1 ..];
        jump.host = jump.host[0..colon];
    }
    if (port) |digits| {
        jump.port = std.fmt.parseInt(u16, digits, 10) catch return null;
        if (jump.port == 0) return null;
    }
    if (jump.host.len == 0 or jump.host[0] == '-') return null;
    for (jump.host) |c| if (c <= ' ' or c == 0x7f) return null;
    return jump;
}

/// Adds the paths `pattern` (absolute) names to `out`, sorted; a pattern without wildcards is
/// added whether or not there is such a file.
fn globPaths(
    arena: Allocator,
    io: Io,
    pattern: []const u8,
    out: *std.ArrayList([]const u8),
) Error!void {
    const wild = std.mem.indexOfAny(u8, pattern, "*?[") orelse return out.append(arena, pattern);
    const slash = std.mem.lastIndexOfScalar(u8, pattern[0..wild], '/') orelse return;
    const end = std.mem.indexOfScalarPos(u8, pattern, wild, '/') orelse pattern.len;
    const part = pattern[slash + 1 .. end];
    const parent = if (slash == 0) "/" else pattern[0..slash];
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => null,
    }) |entry| {
        if (entry.name[0] == '.' and part[0] != '.') continue;
        if (!gitignore.wildmatch(part, entry.name, .{})) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (names.items) |name| {
        const before = pattern[0 .. slash + 1];
        const path = try std.mem.concat(arena, u8, &.{ before, name, pattern[end..] });
        // The rest may hold wildcards too; the name itself is taken as it is.
        if (std.mem.indexOfAny(u8, pattern[end..], "*?[") == null) {
            try out.append(arena, path);
        } else try globPaths(arena, io, path, out);
    }
}

/// Options that change neither where nor how one connects, nor whom one trusts, and those of
/// sessions and terminals, which a caller here decides for itself.
const harmless = [_][]const u8{
    "addkeystoagent",
    "batchmode",
    "checkhostip",
    "compression",
    "connectionattempts",
    "controlmaster",
    "controlpath",
    "controlpersist",
    "enableescapecommandline",
    "escapechar",
    "exitonforwardfailure",
    "fingerprinthash",
    "forkafterauthentication",
    "forwardx11",
    "forwardx11timeout",
    "forwardx11trusted",
    "gatewayports",
    "ignoreunknown",
    "ipqos",
    "loglevel",
    "logverbose",
    "numberofpasswordprompts",
    "obscurekeystroketiming",
    "permitlocalcommand",
    "requesttty",
    "sendenv",
    "serveralivecountmax",
    "serveraliveinterval",
    "sessiontype",
    "setenv",
    "stdinnull",
    "syslogfacility",
    "tcpkeepalive",
    "updatehostkeys",
    "usekeychain",
    "visualhostkey",
    "xauthlocation",
};

/// Options that change nothing when they are off (`no`, `none`).
const harmless_off = [_][]const u8{
    "forwardagent",
    "localcommand",
    "nohostauthenticationforlocalhost",
    "remotecommand",
    "tunnel",
    "verifyhostkeydns",
};

const testing = std.testing;

fn testQuery(host: []const u8) Query {
    return .{ .path = "config", .host = host, .home = "/home/ann", .local_user = "ann" };
}

test "KexAlgorithms and WarnWeakCrypto" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = &transport.kex_algorithms;
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "KexAlgorithms mlkem768x25519-sha256", all[0..1] },
        .{ "KexAlgorithms sntrup761x25519-sha512,curve25519-sha256", all[1..2] },
        .{ "KexAlgorithms -curve25519*", all[0..1] },
        .{ "KexAlgorithms +diffie-hellman-group14-sha256", all },
        .{ "KexAlgorithms ^curve25519-sha256", &.{ all[1], all[0], all[2] } },
        .{ "", all },
    };
    for (cases) |case| {
        const h = try resolveText(arena, case[0], testQuery("h"));
        try testing.expectEqual(case[1].len, h.kex_algorithms.len);
        for (case[1], h.kex_algorithms) |want, got| try testing.expectEqualStrings(want, got);
        try testing.expect(h.warn_weak_crypto);
        try testing.expectEqual(0, h.ignored.len);
    }
    const none = "KexAlgorithms diffie-hellman-group14-sha256";
    try testing.expectError(error.Unsupported, resolveText(arena, none, testQuery("h")));
    for ([_][]const u8{ "WarnWeakCrypto no", "WarnWeakCrypto no-pq-kex" }) |text|
        try testing.expect(!(try resolveText(arena, text, testQuery("h"))).warn_weak_crypto);
}

test "blocks, the first value, tokens, and what is not followed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\# comment
        \\Host db-* !db-old
        \\  HostName %h.internal
        \\  User=ops # trailing
        \\  IdentityFile ~/.ssh/%h-%p-%r
        \\  IdentityFile "%d/a key"
        \\  CertificateFile ~/%h-cert.pub
        \\  CertificateFile none
        \\  IdentitiesOnly yes
        \\  UserKnownHostsFile ~/.ssh/kh /etc/%u%%
        \\  StrictHostKeyChecking accept-new
        \\  ProxyJump bob@Gate:2222,ssh://inner,[::1]:44
        \\  HostKeyAlias db
        \\  LogLevel DEBUG
        \\  ForwardAgent no
        \\Host *
        \\  Port 2200
        \\  User later
        \\  IdentityFile /shared
        \\  RevokedHostKeys /revoked
    ;
    const h = try resolveText(arena, text, testQuery("db-1"));
    try testing.expectEqualStrings("db-1.internal", h.hostname);
    try testing.expectEqualStrings("ops", h.user);
    try testing.expectEqual(2200, h.port);
    try testing.expectEqual(3, h.identity_files.len);
    try testing.expectEqualStrings("/home/ann/.ssh/db-1.internal-2200-ops", h.identity_files[0]);
    try testing.expectEqualStrings("/home/ann/a key", h.identity_files[1]);
    try testing.expectEqual(1, h.certificate_files.len);
    try testing.expectEqualStrings("/home/ann/db-1.internal-cert.pub", h.certificate_files[0]);
    try testing.expect(h.identities_only);
    try testing.expectEqualStrings("/etc/ann%", h.known_hosts_files.?[1]);
    try testing.expectEqual(.accept_new, h.strict_host_key_checking);
    try testing.expectEqual(3, h.jumps.len);
    try testing.expectEqualDeep(Jump{ .host = "Gate", .user = "bob", .port = 2222 }, h.jumps[0]);
    try testing.expectEqualDeep(Jump{ .host = "inner" }, h.jumps[1]);
    try testing.expectEqualDeep(Jump{ .host = "::1", .port = 44 }, h.jumps[2]);
    try testing.expectEqual(2, h.ignored.len);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "config:13: HostKeyAlias",
        try std.fmt.bufPrint(&buffer, "{f}", .{h.ignored[0]}),
    );
    const old = try resolveText(arena, text, testQuery("db-old"));
    try testing.expectEqualStrings("later", old.user);
    try testing.expectEqual(0, old.jumps.len);
    var given = testQuery("db-1");
    given.user = "me";
    given.port = 1;
    const mine = try resolveText(arena, text, given);
    try testing.expectEqualStrings("me", mine.user);
    try testing.expectEqualStrings("/home/ann/.ssh/db-1.internal-1-me", mine.identity_files[0]);
}

test "what cannot be followed is an error where it applies, and only there" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, Error, []const u8 }{
        .{ "ProxyCommand nc %h %u", error.Unsupported, "ProxyCommand" },
        .{ "User a;b\nProxyCommand nc -l %r", error.UnsafeName, "ProxyCommand" },
        .{ "User -oX\nProxyCommand nc -l %r", error.UnsafeName, "ProxyCommand" },
        .{ "HostName $(x)\nProxyCommand nc %h", error.UnsafeName, "ProxyCommand" },
        .{ "\nMatch exec \"touch /tmp/no\"", error.Unsupported, "Match exec" },
        .{ "Match host x exec=true", error.Unsupported, "Match exec" },
        .{ "Match final", error.Unsupported, "Match final" },
        .{ "CanonicalizeHostname yes", error.Unsupported, "CanonicalizeHostname" },
        .{ "IdentityFile k%C", error.Unsupported, "IdentityFile" },
        .{ "IdentityFile ${HOME}/k", error.Unsupported, "IdentityFile" },
        .{ "IdentityFile ~bob/k", error.Unsupported, "IdentityFile" },
        .{ "HostName a%p", error.Unsupported, "HostName" },
        .{ "Port 0", error.InvalidConfig, "Port" },
        .{ "Port 5 6", error.InvalidConfig, "Port" },
        .{ "User \"a", error.InvalidConfig, "User" },
        .{ "ProxyJump a,,b", error.InvalidConfig, "ProxyJump" },
        .{ "Match all host x", error.InvalidConfig, "Match all" },
    };
    for (cases) |case| {
        var problem: Problem = .{};
        var q = testQuery("x");
        q.problem = &problem;
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectError(case[1], resolveText(arena, case[0], q));
        try testing.expectEqualStrings(case[2], problem.option);
        try testing.expect(problem.line > 0);
        const elsewhere = try std.mem.concat(arena, u8, &.{ "Host other\n", case[0] });
        if (std.mem.indexOf(u8, case[0], "Match") == null)
            _ = try resolveText(arena, elsewhere, q);
    }
    _ = try resolveText(arena, "ProxyJump b\nProxyCommand x\nMatch host y exec z", testQuery("x"));
    const none = try resolveText(arena, "ProxyCommand none\nProxyJump b", testQuery("x"));
    try testing.expectEqual(0, none.jumps.len);
}

test "ProxyCommand: tokens put in, the rest left to the shell, names a shell could run refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "ProxyCommand=nc -X \"${X}\" %h %p '%n' %r 100%% # $(x)\n" ++
        "ProxyJump b\nHostName h.%h";
    const h = try resolveText(arena, text, testQuery("DB"));
    try testing.expectEqualStrings(
        "nc -X \"${X}\" h.db 22 'DB' ann 100% # $(x)",
        h.proxy_command.?,
    );
    try testing.expectEqual(0, h.jumps.len);
    // zig fmt: off
    const unsafe = [_][]const u8{
        "$(touch ran)", "a;b", "a b", "`x`", "a|b", "a&b", "a>b", "a'b", "a\"b",
        "a\\b", "a\nb", "-oProxyCommand=x", "", "a*", "~a", "#a", "a!b",
        "{a,b}", "a\x00b", "$a",
    };
    // zig fmt: on
    for (unsafe) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        const command = "ProxyCommand nc %n";
        try testing.expectError(error.UnsafeName, resolveText(arena, command, testQuery(name)));
        var q = testQuery("db");
        q.user = name;
        try testing.expectError(error.UnsafeName, resolveText(arena, "ProxyCommand nc %r", q));
        // Not put in, it does nothing.
        _ = try resolveText(arena, "ProxyCommand nc 1 %%n", testQuery(name));
    }
    for ([_]std.Target.Os.Tag{ .linux, .windows }) |os| {
        for (unsafe) |name| try testing.expect(!isPlainName(name, os));
        for ([_][]const u8{ "db-1.lan", "fe80::1", "a_b@c+d", "10.0.0.1" }) |name|
            try testing.expect(isPlainName(name, os));
        for ([_][]const u8{ "%PATH%", "fe80::1%eth0", "a,b", "a=b", "/c", "\u{ff02}", "é" }) |name|
            try testing.expectEqual(os != .windows, isPlainName(name, os));
        for ([_][]const u8{ "a^b", "a(b)", "a\"&calc&\"", "a\r\nb", "a\tb" }) |name|
            try testing.expect(!isPlainName(name, os));
    }
}

/// A temporary directory with `files` in it, and its path.
fn testFiles(tmp: *testing.TmpDir, files: []const [2][]const u8, buffer: []u8) ![]const u8 {
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |dir| try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
    }
    return buffer[0..try tmp.dir.realPath(testing.io, buffer)];
}

test "Include: relative to ~/.ssh, wildcards in order, blocks around it, loops" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = try testFiles(&tmp, &.{
        .{ "config", "Host q\n Include conf.d/*.conf ~/none\n IdentityFile /q\nHost *\n Port 3\n" },
        .{ ".ssh/conf.d/1.conf", "Port 9\nHost zz\n Port 10\n" },
        .{ ".ssh/conf.d/2.conf", "User inc\n" },
        .{ ".ssh/conf.d/.hidden.conf", "User hidden\n" },
        .{ "loop", "Include loop2\n" },
        .{ ".ssh/loop2", "Include loop2 loop2\n" },
    }, &buffer);
    var q = testQuery("q");
    q.home = home;
    q.path = try std.fs.path.join(arena, &.{ home, "config" });
    const h = try resolve(arena, testing.io, q);
    try testing.expectEqual(9, h.port);
    try testing.expectEqualStrings("inc", h.user);
    try testing.expectEqual(1, h.identity_files.len);
    q.host = "zz";
    try testing.expectEqual(3, (try resolve(arena, testing.io, q)).port);
    q.path = try std.fs.path.join(arena, &.{ home, "loop" });
    try testing.expectError(error.TooManyIncludes, resolve(arena, testing.io, q));
    q.path = try std.fs.path.join(arena, &.{ home, "missing" });
    try testing.expectError(error.FileNotFound, resolve(arena, testing.io, q));
}

test route {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = try testFiles(&tmp, &.{.{
        "config",
        \\Host target
        \\  ProxyJump first,u@second
        \\Host first
        \\  ProxyJump outer
        \\  Port 11
        \\Host second
        \\  ProxyJump never
        \\  Port 12
        \\Host self
        \\  ProxyJump self
    }}, &buffer);
    var q = testQuery("target");
    q.home = home;
    q.path = try std.fs.path.join(arena, &.{ home, "config" });
    const hops = try route(arena, testing.io, q);
    try testing.expectEqual(4, hops.len);
    for (hops, [_][]const u8{ "outer", "first", "second", "target" }) |hop, name|
        try testing.expectEqualStrings(name, hop.hostname);
    try testing.expectEqual(11, hops[1].port);
    try testing.expectEqualStrings("u", hops[2].user);
    q.host = "self";
    try testing.expectError(error.JumpLoop, route(arena, testing.io, q));
}

test "the same as ssh -G, where ssh is installed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testFiles(&tmp, &.{
        .{ "inc/1.conf", "Port 9\nHost zz\n Port 10\n" },
        .{ "inc/2.conf", "User inc\n" },
        .{ "inc/.h.conf", "User hidden\n" },
    }, &buffer);
    // Absolute Includes and no `exec`: ssh would read the real ~/.ssh, and run the command.
    const configs = [_][]const u8{
        "Host *\n ProxyJump b\n User u%u\nHost Foo\n Port 99\n" ++
            "Match host foo\n IdentityFile /x/%h\n",
        "Host \"a b\" c#d foo # comment\n Port=77\nHost !foo *\n Port 78\nHost !q\n Port 79\n",
        "ProxyCommand none\nProxyJump z\nHostName real.%h\nMatch host real.foo\n Port 12\n",
        "ProxyJump u@a:22,ssh://b:33,[::1]:44\nProxyCommand x\nStrictHostKeyChecking off\n",
        "ProxyJump none\nProxyJump b\nStrictHostKeyChecking Yes\nStrictHostKeyChecking no\n",
        "UserKnownHostsFile /a /b\nUserKnownHostsFile /c\nIdentityFile /x\nIdentityFile /x\n" ++
            "IdentityFile /y\nUser \"q r\"\n",
        "User = b\nHostName==\"x\"\nIdentityFile 'a b' \nIdentityFile \"a\\\"b\" #x\n" ++
            "IdentityFile a#b\n",
        "User \"b\"c\\ d\nPort \"22\"\nStrictHostKeyChecking accept-new\nIdentitiesOnly true\n",
        "Match host foo,!q !user bar\n Port 3\nMatch user=root\n Port 4\n" ++
            "Match !canonical\n User nc\n",
        "Match host \"a,q\"\n Port 4\nMatch host=q,!q\n Port 5\nMatch !host q\n Port 6\n",
        "Match host FOO\n Port 4\nMatch originalhost FOO\n User o\nMatch localuser *\n Port 8\n",
        "Match !all\n Port 4\nMatch all\n Port 5\nMatch canonical all\n User c\n",
        "Host q\n Include @/inc/*.conf\n IdentityFile /q\nHost *\n Port 3\n",
        "Include /nonexistent/x @/inc/[1].conf\nUser later\nPort 4 # c\n#x\n   # y\n\tUser\tv\r\n",
        "Port 0\n",
        "Port 5 6\n",
        "User == b\n",
        "User \"a\n",
        "User\n",
        "ProxyJump a,,b\n",
        "ProxyJump foo:0\n",
        "HostName a.%p\n",
        "Match all host foo\n Port 3\n",
        "Match host\n",
        "Host\n Port 4\n",
        "IdentitiesOnly maybe\n",
        "ConnectTimeout 1m30s\nHashKnownHosts yes\nConnectTimeout 5\n",
        "ConnectTimeout none\nHashKnownHosts no\nConnectTimeout 5\n",
        "ConnectTimeout soon\n",
        "HashKnownHosts maybe\n",
        "GlobalKnownHostsFile ~/a /b%h\nGlobalKnownHostsFile /c\nUserKnownHostsFile none\n",
        "GlobalKnownHostsFile none\nGlobalKnownHostsFile /c\n",
    };
    for (configs, 0..) |template, i| {
        const text = try std.mem.replaceOwned(u8, arena, template, "@", dir);
        const with_at = if (std.mem.indexOf(u8, template, "Include") == null) template else text;
        const name = try std.fmt.allocPrint(arena, "config{d}", .{i});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = with_at });
        const path = try std.fs.path.join(arena, &.{ dir, name });
        for ([_][]const u8{ "foo", "Foo", "q", "zz", "root@bar" }) |target| {
            errdefer std.debug.print("ssh -G {s} with:\n{s}\n", .{ target, with_at });
            const at = std.mem.indexOfScalar(u8, target, '@');
            const local_user = testing.environ.getPosix("USER") orelse
                return error.SkipZigTest;
            const ours = resolve(arena, testing.io, .{
                .path = path,
                .host = if (at) |a| target[a + 1 ..] else target,
                .user = if (at) |a| target[0..a] else null,
                .home = "/nohome",
                .local_user = local_user,
            });
            const ran = std.process.run(arena, testing.io, .{
                .argv = &.{ "ssh", "-G", "-F", path, "--", target },
            }) catch return error.SkipZigTest;
            if (ran.term != .exited or ran.term.exited != 0) {
                try testing.expect(std.meta.isError(ours));
                continue;
            }
            const h = try ours;
            // -G shows the file names before their tokens are expanded; none here has one but
            // the first, which is compared by its start.
            var lines = std.mem.splitScalar(u8, ran.stdout, '\n');
            var identity: usize = 0;
            var saw_jump = false;
            while (lines.next()) |line| {
                const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
                const value = line[space + 1 ..];
                const Shown = enum {
                    hostname,
                    user,
                    port,
                    identityfile,
                    identitiesonly,
                    stricthostkeychecking,
                    userknownhostsfile,
                    globalknownhostsfile,
                    proxyjump,
                    connecttimeout,
                    hashknownhosts,
                };
                switch (std.meta.stringToEnum(Shown, line[0..space]) orelse continue) {
                    .hostname => try testing.expectEqualStrings(value, h.hostname),
                    .user => try testing.expectEqualStrings(value, h.user),
                    .port => try testing.expectEqual(std.fmt.parseInt(u16, value, 10), h.port),
                    .identityfile => if (h.identity_files.len > 0) {
                        const got = h.identity_files[identity];
                        const end = std.mem.indexOfScalar(u8, value, '%') orelse value.len;
                        try testing.expect(std.mem.startsWith(u8, got, value[0..end]));
                        identity += 1;
                    } else try testing.expect(std.mem.startsWith(u8, value, "~/.ssh/id_")),
                    .identitiesonly => try testing.expectEqual(
                        std.mem.eql(u8, value, "yes"),
                        h.identities_only,
                    ),
                    .stricthostkeychecking => try testing.expectEqualStrings(
                        value,
                        switch (h.strict_host_key_checking) {
                            .yes => "true",
                            .no => "false",
                            .ask => "ask",
                            .accept_new => "accept-new",
                        },
                    ),
                    .connecttimeout => try testing.expectEqual(
                        std.fmt.parseInt(u32, value, 10) catch null,
                        h.connect_timeout,
                    ),
                    .hashknownhosts => try testing.expectEqual(
                        std.mem.eql(u8, value, "yes"),
                        h.hash_known_hosts,
                    ),
                    .userknownhostsfile, .globalknownhostsfile => |which| {
                        const got = if (which == .userknownhostsfile)
                            h.known_hosts_files
                        else
                            h.global_known_hosts_files;
                        const list = got orelse continue;
                        const joined = try std.mem.join(arena, " ", list);
                        const want = if (list.len == 0) "none" else joined;
                        try testing.expectEqualStrings(value, want);
                    },
                    .proxyjump => {
                        saw_jump = true;
                        var n: usize = 0;
                        var it = std.mem.splitScalar(u8, value, ',');
                        while (it.next()) |_| n += 1;
                        try testing.expectEqual(n, h.jumps.len);
                    },
                }
            }
            try testing.expectEqual(identity, h.identity_files.len);
            try testing.expectEqual(saw_jump, h.jumps.len > 0);
        }
    }
}
