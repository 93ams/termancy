//! Logging a user in to an MCP server over HTTP, as the specification's chapter on
//! authorization has it: the server says whose tokens it takes, and `sys.login` gets one there.
//!
//! ```zig
//! const Login = sys.mcp.login.Login(cfg.keychain.Keychain, Ui); // your `Ui`: see `Login`
//! var login: Login = .{
//!     .gpa = gpa,
//!     .io = io,
//!     .environ = environ,
//!     .url = "https://mcp.example.com/mcp",
//!     .store = .{},
//!     .service = "app",
//!     .dir = state_dir,
//!     .client = .{ .name = "App" },
//!     .ui = ui, // null: go by the kept login, and never ask the user
//! };
//! defer login.deinit();
//! const client = try sys.mcp.Client.connect(gpa, .{
//!     .client = &http_client,
//!     .base_url = login.url,
//! }, .{ .auth = login.authorizer() });
//! ```
//!
//! The user is asked when the server answers 401, or 403 for want of a scope; `login` asks
//! ahead of that, and `logout` ends it.
//!
//! **The server is not trusted**, and it chooses where the user logs in. So:
//!
//! - Nothing opens before `Ui.confirm` says yes to who wants what where.
//! - A token goes to the server it was got for, and the provider hears which that is
//!   (`resource`, RFC 8707). It is kept under the server's URL, the provider, and the client
//!   there, and renewed only where it came from.
//! - What the server and the provider point to is https at a public address, however a name
//!   resolves, unless the server is on this machine or `allow_private` is set. No redirect is
//!   followed.
//! - An answer of another provider's is no answer (RFC 9207), a provider must say that it does
//!   PKCE, and a `client_secret` given here goes to its own `issuer` alone.
//!
//! This program is known to the provider by `Identity`: an ID it was given before, a metadata
//! document of its own on the web, or else it registers (RFC 7591), anew with each login.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const Proxy = @import("../distribution/Proxy.zig");
const Client = @import("Client.zig");
const HttpClient = @import("../http/Client.zig");
const Response = @import("../http/Response.zig");
const urls = @import("../http/url.zig");
const JsonObject = @import("../security/JsonObject.zig");
const oauth = @import("../security/oauth.zig");
const secure = @import("../security/secure.zig");
const logins = @import("../security/login.zig");

/// What this program is to a provider.
pub const Identity = struct {
    /// Shown to the user by a provider that it registers with.
    name: []const u8,
    /// Given to this program by the provider beforehand, for the redirect URI
    /// `http://127.0.0.1/callback` with any port.
    id: ?[]const u8 = null,
    /// Needs `issuer`.
    secret: ?[]const u8 = null,
    /// The provider that knows `id`; with another, `login` fails.
    issuer: ?[]const u8 = null,
    /// The https URL of a client metadata document, for a provider that takes them. It names
    /// the redirect URI `http://127.0.0.1/callback`.
    document: ?[]const u8 = null,
};

/// What the user agrees to. All of it is printable ASCII.
pub const Request = struct {
    /// The MCP server's URL.
    server: []const u8,
    /// Who the user logs in to: the server's choice.
    issuer: []const u8,
    /// What the server gets to do there, in the provider's words; may be empty.
    scopes: []const []const u8,
    /// Where the browser goes to. A host that is not `issuer`'s is worth a word: a provider
    /// that sends the user to log in at another could be after a login there.
    authorize_url: []const u8,

    /// Whether `authorize_url` is at `issuer`'s host.
    pub fn staysThere(r: Request) bool {
        return urls.sameOrigin(r.issuer, r.authorize_url);
    }
};

pub const Error = error{
    /// Tokens would go over plain http.
    InsecureUrl,
    /// The server does not say where to log in.
    NoAuthorization,
    /// It says so for another server than itself.
    WrongResource,
    /// A URL that is not https, or leads into a private network.
    UnsafeUrl,
    /// What was found at the provider is another's.
    WrongIssuer,
    /// The provider does not do PKCE.
    NoPkce,
    /// `Identity.secret` without `issuer`.
    NoIssuer,
    /// The provider takes only programs it knows: `Identity.id` is needed.
    NotRegistered,
};

const max_document = 256 << 10;
const request_timeout: Io.Duration = .fromSeconds(20);

/// `Store` is that of `sys.login.Login`. `Ui` has its functions, `showUrl(url)` and
/// `showCode(uri, code)`, and `confirm(Request) !bool`.
pub fn Login(comptime Store: type, comptime Ui: type) type {
    return struct {
        const Self = @This();
        const Base = logins.Login(Store);

        /// Safe to use from several threads if the `Client` is.
        gpa: Allocator,
        io: Io,
        /// For its proxies, and whether there is a browser.
        environ: *const std.process.Environ.Map,
        /// The server's, as `Client.connect` has it.
        url: []const u8,
        store: Store,
        /// What the login is kept under in `store`.
        service: []const u8,
        /// The program's own directory for state; it holds a lock.
        dir: Io.Dir,
        client: Identity,
        /// Null to ask the user nothing: a server that wants a login is then refused.
        ui: ?Ui,
        method: logins.Method = .auto,
        opener: logins.Opener = .system,
        /// How long to wait for the browser.
        timeout: Io.Duration = .fromSeconds(5 * 60),
        /// For a server of a private network, whose provider is there too.
        allow_private: bool = false,
        /// The provider's last refusal, after error.LoginFailed.
        failure: ?oauth.ErrorCode = null,
        /// The server wants a login, or one for more, and there is no `ui` to ask with.
        wanted: bool = false,

        /// Guards what follows, and is held while the user logs in.
        mutex: Io.Mutex = .init,
        held: ?[]const u8 = null,
        /// The store was asked.
        looked: bool = false,
        /// The user was asked for the request that is under way.
        asked: bool = false,
        /// The user said no, which holds for every call until the next `login`.
        denied: bool = false,

        pub fn deinit(l: *Self) void {
            l.hold(null) catch unreachable;
            l.* = undefined;
        }

        /// For `Client.Options.auth`. `l` stays where it is meanwhile.
        pub fn authorizer(l: *Self) Client.Authorizer {
            return .{ .context = l, .url = l.url, .token = token, .refused = refused };
        }

        /// Logs in now, replacing an earlier login; needs `ui`.
        pub fn login(l: *Self) !void {
            const ui = l.ui.?;
            var arena_state: std.heap.ArenaAllocator = .init(secure.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            if (!l.takes()) return error.InsecureUrl;
            const headers = try l.challenge(arena);
            try l.mutex.lock(l.io);
            defer l.mutex.unlock(l.io);
            l.denied = false;
            try l.obtain(arena, ui, headers, &.{});
        }

        /// Revokes the tokens, if the provider can, and forgets the login in any case.
        pub fn logout(l: *Self) !logins.Logout {
            var arena_state: std.heap.ArenaAllocator = .init(secure.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            try l.mutex.lock(l.io);
            defer l.mutex.unlock(l.io);
            const kept = try l.load(arena) orelse return .not_logged_in;
            const done = try l.end(arena, kept);
            _ = try l.store.delete(l.io, arena, l.service, try l.account(arena));
            l.hold(null) catch unreachable;
            return done;
        }

        // -- For the client --------------------------------------------------------------

        fn token(context: *anyopaque, arena: Allocator) anyerror!?[]const u8 {
            const l: *Self = @ptrCast(@alignCast(context));
            try l.mutex.lock(l.io);
            defer l.mutex.unlock(l.io);
            if (!l.looked) {
                if (!l.takes()) return error.InsecureUrl;
                l.looked = true;
                errdefer l.looked = false;
                const kept = l.load(arena) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    // A server that wants no login needs no keychain.
                    else => null,
                };
                if (kept) |k| _ = try l.renew(arena, k, null);
            }
            return if (l.held) |t| try arena.dupe(u8, t) else null;
        }

        fn refused(
            context: *anyopaque,
            arena: Allocator,
            refusal: Client.Authorizer.Refusal,
        ) anyerror!bool {
            const l: *Self = @ptrCast(@alignCast(context));
            try l.mutex.lock(l.io);
            defer l.mutex.unlock(l.io);
            // Another call has got one meanwhile.
            if (l.held) |t| if (!secure.eql(t, refusal.token orelse "")) return true;
            if (refusal.attempt == 0) l.asked = false;
            const kept: ?Kept = if (refusal.token != null) try l.load(arena) else null;
            if (refusal.status == .unauthorized) {
                if (l.asked) return false;
                if (kept) |k| if (refusal.attempt == 0 and
                    (l.ui == null or try l.isTheirs(arena, k, refusal.headers)))
                {
                    if (try l.renew(arena, k, refusal.token)) return true;
                };
                const ui = l.ui orelse {
                    l.wanted = true;
                    return false;
                };
                try l.obtain(arena, ui, refusal.headers, &.{});
                return true;
            }
            const why = Response.findChallenge(refusal.headers, "Bearer", "error") orelse "";
            if (!std.mem.eql(u8, why, "insufficient_scope")) return false;
            const before: []const []const u8 = if (kept) |k| k.scopes else &.{};
            // What the user agreed to already did not help.
            const wanted = try scopesOf(arena, refusal.headers) orelse return false;
            if ((try merged(arena, before, wanted)).len == before.len) return false;
            const ui = l.ui orelse {
                l.wanted = true;
                return false;
            };
            try l.obtain(arena, ui, refusal.headers, before);
            return true;
        }

        // -- Logging in ------------------------------------------------------------------

        /// The server's `WWW-Authenticate` to a request without a token, if it has one.
        fn challenge(l: *Self, arena: Allocator) ![]const Header {
            var net: Net = undefined;
            try net.init(l, true); // the user chose it
            defer net.deinit();
            var api = net.api(l.url);
            const stream = api.open(arena, .{
                .method = .POST,
                .path = l.url,
                .headers = &.{
                    .{ .name = "accept", .value = "application/json, text/event-stream" },
                },
                .body = .{
                    .content_type = "application/json",
                    .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\"," ++
                        "\"params\":{}}",
                },
            }) catch |err| {
                if (err != error.HttpStatus) return unreachableOr(err);
                return api.failure.?.headers;
            };
            stream.close();
            return &.{};
        }

        /// Asks the user, and gets a token for the scopes that `headers` ask for, and `before`.
        fn obtain(
            l: *Self,
            arena: Allocator,
            ui: Ui,
            headers: []const Header,
            before: []const []const u8,
        ) !void {
            if (l.denied) return error.LoginDenied;
            l.asked = true;
            l.failure = null;
            if (l.client.secret != null and l.client.issuer == null) return error.NoIssuer;
            var net: Net = undefined;
            try net.init(l, l.isNear());
            defer net.deinit();
            const place = try l.whereTo(arena, &net, headers);
            const provider = try net.provider(arena, place.issuer);
            if (l.client.id != null) if (l.client.issuer) |issuer|
                if (!isSame(issuer, provider.issuer)) return error.WrongIssuer;

            const asked = try scopesOf(arena, headers) orelse place.scopes;
            var scopes = try merged(arena, before, asked);
            for (provider.scopes) |scope| if (std.mem.eql(u8, scope, "offline_access")) {
                scopes = try merged(arena, scopes, &.{scope}); // a refresh token
            };
            if (!try ui.confirm(Request{
                .server = l.url,
                .issuer = provider.issuer,
                .scopes = scopes,
                .authorize_url = provider.authorize_url,
            })) {
                l.denied = true;
                return error.LoginDenied;
            }

            // First, as registering names the port.
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
            var listener = try address.listen(l.io, .{});
            defer listener.deinit(l.io);
            const me = try l.identify(arena, &net, provider, scopes, &listener);
            const kept: Kept = .{
                .resource = place.resource,
                .issuer = provider.issuer,
                .id = me.id,
                .secret = me.secret,
                .secret_in_header = me.secret_in_header,
                .token_url = provider.token_url,
                .revoke_url = provider.revoke_url,
                .scopes = scopes,
            };
            var base = try l.baseOf(arena, &net, kept);
            base.listener = &listener;
            base.provider.authorize_url = provider.authorize_url;
            base.provider.device_url = provider.device_url;
            base.provider.issuer = provider.issuer;
            base.provider.may_omit_issuer = !provider.names_itself;
            base.login(l.method, ui) catch |err| {
                l.failure = base.failure;
                return err;
            };
            // One that logs in again to the same place has written over its tokens.
            const before_it = l.load(arena) catch null;
            const old = if (before_it) |o| if (std.mem.eql(u8, o.issuer, kept.issuer) and
                std.mem.eql(u8, o.id, kept.id)) null else o else null;
            l.save(arena, kept) catch |err| {
                _ = base.logout() catch {};
                return err;
            };
            if (old) |o| _ = l.end(arena, o) catch |err| if (err == error.Canceled) return err;
            l.looked = true;
            try l.hold(try base.accessToken(arena));
        }

        /// Whether the server still takes the tokens of the provider that `kept` is from.
        fn isTheirs(l: *Self, arena: Allocator, kept: Kept, headers: []const Header) !bool {
            var net: Net = undefined;
            try net.init(l, l.isNear());
            defer net.deinit();
            const place = l.whereTo(arena, &net, headers) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => return true, // asking the user would not get further
            };
            return isSame(place.issuer, kept.issuer);
        }

        /// Holds a token of `kept`, another one than `bad`; false if there is none to be had.
        fn renew(l: *Self, arena: Allocator, kept: Kept, bad: ?[]const u8) !bool {
            var net: Net = undefined;
            try net.init(l, l.isNear());
            defer net.deinit();
            var base = try l.baseOf(arena, &net, kept);
            const new = if (bad) |t| base.accessTokenAfter(arena, t) else base.accessToken(arena);
            try l.hold(new catch |err| switch (err) {
                error.NotLoggedIn, error.LoginExpired, error.LoginFailed => {
                    l.hold(null) catch unreachable;
                    return false;
                },
                else => return err,
            });
            return true;
        }

        fn end(l: *Self, arena: Allocator, kept: Kept) anyerror!logins.Logout {
            var net: Net = undefined;
            try net.init(l, l.isNear());
            defer net.deinit();
            var base = try l.baseOf(arena, &net, kept);
            return base.logout();
        }

        fn baseOf(l: *Self, arena: Allocator, net: *Net, kept: Kept) !Base {
            return .{
                .io = l.io,
                .client = &net.http,
                .environ = l.environ,
                .provider = .{
                    .client_id = kept.id,
                    .client_secret = kept.secret,
                    .secret_in = if (kept.secret_in_header) .header else .form,
                    .authorize_url = kept.token_url, // only a login has one
                    .token_url = kept.token_url,
                    .revoke_url = kept.revoke_url,
                    .scopes = kept.scopes,
                    .resource = kept.resource,
                },
                .store = l.store,
                .service = l.service,
                // Of the provider and the client too: whatever is written when, a token
                // never goes to another provider than its own.
                .account = try accountOf(arena, &.{ l.url, kept.issuer, kept.id }),
                .dir = l.dir,
                .opener = l.opener,
                .timeout = l.timeout,
            };
        }

        /// Where the server wants the user to log in.
        fn whereTo(l: *Self, arena: Allocator, net: *Net, headers: []const Header) !Resource {
            const pointer = Response.findChallenge(headers, "Bearer", "resource_metadata");
            const origin, const path = try split(l.url);
            const candidates: []const []const u8 = if (pointer) |url| &.{url} else &.{
                try std.mem.concat(arena, u8, &.{ origin, resource_path, path }),
                try std.mem.concat(arena, u8, &.{ origin, resource_path }),
            };
            for (candidates) |url| {
                const text = try net.get(arena, url) orelse continue;
                const found = try parseResource(arena, text, l.url, l.client.issuer) orelse
                    continue;
                if (!isAllowed(found.issuer, net.near)) return error.UnsafeUrl;
                return found;
            }
            if (pointer != null) return error.NoAuthorization;
            // Servers of 2025-03-26 are their own provider.
            return .{ .resource = null, .issuer = origin, .scopes = &.{} };
        }

        /// What this program is to `provider`.
        fn identify(
            l: *Self,
            arena: Allocator,
            net: *Net,
            provider: Provider,
            scopes: []const []const u8,
            listener: *const Io.net.Server,
        ) !Me {
            if (l.client.id) |id| return .{
                .id = id,
                .secret = l.client.secret,
                .secret_in_header = provider.secret_in_header,
            };
            if (l.client.document) |url| if (provider.takes_documents) return .{ .id = url };
            const url = provider.register_url orelse return error.NotRegistered;
            const grants = [_][]const u8{
                "authorization_code", "refresh_token", oauth.device_grant_type,
            };
            const body = try std.json.Stringify.valueAlloc(arena, .{
                .client_name = l.client.name,
                .application_type = "native",
                .redirect_uris = @as([]const []const u8, &.{
                    try logins.redirectUri(arena, listener),
                }),
                .grant_types = grants[0..if (provider.device_url == null) 2 else 3],
                .response_types = @as([]const []const u8, &.{"code"}),
                .token_endpoint_auth_method = if (!provider.wants_secret)
                    "none"
                else if (provider.secret_in_header) "client_secret_basic" else "client_secret_post",
                .scope = if (scopes.len > 0) try std.mem.join(arena, " ", scopes) else null,
            }, .{ .emit_null_optional_fields = false });
            const text = try net.fetch(arena, url, body) orelse return error.NotRegistered;
            return parseRegistration(arena, text, provider);
        }

        fn hold(l: *Self, new: ?[]const u8) Allocator.Error!void {
            const copy = if (new) |t| try secure.allocator().dupe(u8, t) else null;
            if (l.held) |t| secure.allocator().free(t);
            l.held = copy;
        }

        /// Whether a token may go to `url`: over https, or no further than this machine.
        pub fn takes(l: *const Self) bool {
            return urls.isPrivate(urls.parse(l.url) catch return false);
        }

        /// Whether what the server points to may be on this machine, or near it.
        fn isNear(l: *const Self) bool {
            return l.allow_private or isLoopback(l.url);
        }

        // -- Keeping it ------------------------------------------------------------------

        fn account(l: *const Self, arena: Allocator) ![]const u8 {
            return accountOf(arena, &.{l.url});
        }

        fn load(l: *Self, arena: Allocator) anyerror!?Kept {
            const name = try l.account(arena);
            const text: []const u8 = try l.store.get(l.io, arena, l.service, name) orelse
                return null;
            return Kept.decode(arena, text);
        }

        fn save(l: *Self, arena: Allocator, kept: Kept) !void {
            const name = try l.account(arena);
            const text = try kept.encode(arena);
            try l.store.set(l.io, arena, l.service, name, text);
            const back: []const u8 = try l.store.get(l.io, arena, l.service, name) orelse "";
            if (!std.mem.eql(u8, text, back)) return error.KeychainFailed;
        }
    };
}

/// The requests that go where a server or a provider says.
const Net = struct {
    proxy: Proxy,
    http: std.http.Client,
    /// Whether they may go to this machine and private networks.
    near: bool,

    /// In place, as `http` points into it. `l` is a `*Login`.
    fn init(net: *Net, l: anytype, near: bool) !void {
        try net.proxy.init(l.gpa, l.io, l.environ);
        if (!near) net.proxy.allows = Proxy.isPublic;
        net.http = .{ .allocator = l.gpa, .io = net.proxy.io() };
        net.near = near;
    }

    fn deinit(net: *Net) void {
        net.http.deinit();
        net.proxy.deinit();
    }

    fn api(net: *Net, url: []const u8) HttpClient {
        return .{
            .client = &net.http,
            .base_url = url,
            .timeout = request_timeout,
            .retry = .{ .attempts = 1 },
            .max_redirects = 0,
            .max_size = max_document,
        };
    }

    /// The document at `url`; null when there is none.
    fn get(net: *Net, arena: Allocator, url: []const u8) !?[]const u8 {
        return net.fetch(arena, url, null);
    }

    fn fetch(net: *Net, arena: Allocator, url: []const u8, body: ?[]const u8) !?[]const u8 {
        if (!isAllowed(url, net.near)) return error.UnsafeUrl;
        var client = net.api(url);
        const json = "application/json";
        const response = client.fetch(arena, .{
            .method = if (body == null) .GET else .POST,
            .path = url,
            .headers = &.{.{ .name = "accept", .value = json }},
            .body = if (body) |bytes| .{ .content_type = json, .bytes = bytes } else null,
        }) catch |err| switch (err) {
            error.TooManyRedirects, error.TooLarge => return null,
            else => {
                const why = net.proxy.failure() orelse return unreachableOr(err);
                // A name of a private network's.
                if (std.mem.endsWith(u8, why, Proxy.not_allowed)) return error.UnsafeUrl;
                return unreachableOr(err);
            },
        };
        return if (response.isSuccess()) response.body else null;
    }

    /// The provider `issuer`, by the documents of RFC 8414 or OpenID Connect.
    fn provider(net: *Net, arena: Allocator, issuer: []const u8) !Provider {
        const origin, const path = try split(issuer);
        const candidates = [_][3][]const u8{
            .{ origin, "/.well-known/oauth-authorization-server", path },
            .{ origin, "/.well-known/openid-configuration", path },
            .{ origin, path, "/.well-known/openid-configuration" },
        };
        for (candidates[0..if (path.len == 0) 2 else 3]) |parts| {
            const text = try net.get(arena, try std.mem.concat(arena, u8, &parts)) orelse continue;
            return try parseProvider(arena, text, issuer, net.near) orelse continue;
        }
        return error.NoAuthorization;
    }
};

const resource_path = "/.well-known/oauth-protected-resource";

fn unreachableOr(err: anyerror) error{ ProviderUnreachable, OutOfMemory, Canceled } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.ProviderUnreachable,
    };
}

/// Whether to go where someone else points: https, and an address of the Internet if it is
/// one (what a name resolves to, `Proxy.allows` sees to); `near` this machine, http on it
/// too.
fn isAllowed(url: []const u8, near: bool) bool {
    const uri = urls.parse(url) catch return false;
    if (near) return urls.isPrivate(uri);
    if (!urls.isHttps(uri)) return false;
    var buffer: [Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return false).toRaw(&buffer) catch return false;
    const name = std.mem.trimEnd(u8, host, ".");
    if (std.ascii.eqlIgnoreCase(name, "localhost")) return false;
    if (std.ascii.endsWithIgnoreCase(name, ".localhost")) return false;
    const address = Io.net.IpAddress.parse(std.mem.trim(u8, name, "[]"), 0) catch return true;
    return Proxy.isPublic(address);
}

fn isLoopback(url: []const u8) bool {
    const uri = urls.parse(url) catch return false;
    var as_http = uri;
    as_http.scheme = "http";
    return urls.isPrivate(as_http);
}

/// `https://a.b:1` and `/path`, without a slash at its end and what follows it.
fn split(url: []const u8) error{UnsafeUrl}!struct { []const u8, []const u8 } {
    _ = urls.parse(url) catch return error.UnsafeUrl;
    const host = std.mem.find(u8, url, "://").? + 3;
    const start = std.mem.findAnyPos(u8, url, host, "/?") orelse url.len;
    const end = std.mem.findScalarPos(u8, url, start, '?') orelse url.len;
    return .{ url[0..start], std.mem.trimEnd(u8, url[start..end], "/") };
}

/// Whether two issuers are one. The slash at the end is all that may differ: some programs add
/// one to a URL without a path.
fn isSame(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "/"), std.mem.trimEnd(u8, b, "/"));
}

/// Whether `resource`, as its metadata names it, is the server at `url`, or all of what is
/// below a path that it is in.
fn covers(resource: []const u8, url: []const u8) bool {
    if (!urls.sameOrigin(resource, url)) return false;
    _, const outer = split(resource) catch return false;
    _, const inner = split(url) catch return false;
    if (std.mem.findScalar(u8, resource, '?')) |at|
        if (!std.mem.endsWith(u8, url, resource[at..])) return false;
    if (!std.mem.startsWith(u8, inner, outer)) return false;
    // A `..` could lead out again.
    return (inner.len == outer.len or inner[outer.len] == '/') and
        std.mem.find(u8, inner, "/..") == null;
}

/// A keychain's account: letters and digits, whatever `parts` are.
fn accountOf(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (parts) |part| {
        hash.update(part);
        hash.update("\n"); // in no URL
    }
    const digest = hash.finalResult();
    return std.fmt.allocPrint(arena, "mcp-{x}", .{digest[0..16]});
}

/// What is a scope, of those in `text`: printable, and nothing that could end the parameter
/// (RFC 6749 section 3.3).
fn scopesIn(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var list: []const []const u8 = &.{};
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |scope| if (isScope(scope)) {
        list = try merged(arena, list, &.{scope});
    };
    return list;
}

fn isScope(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isGraphical(c) or c == '"' or c == '\\') return false;
    return text.len > 0;
}

/// Those the server's refusal names; null when it names none.
fn scopesOf(arena: Allocator, headers: []const Header) Allocator.Error!?[]const []const u8 {
    const text = Response.findChallenge(headers, "Bearer", "scope") orelse return null;
    const scopes = try scopesIn(arena, text);
    return if (scopes.len > 0) scopes else null;
}

/// `a`, and what else is in `b`.
fn merged(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for ([_][]const []const u8{ a, b }) |scopes| next: for (scopes) |scope| {
        for (list.items) |known| if (std.mem.eql(u8, known, scope)) continue :next;
        try list.append(arena, scope);
    };
    return list.items;
}

fn stringsIn(
    arena: Allocator,
    object: JsonObject,
    name: []const u8,
) Allocator.Error!?[]const []const u8 {
    const value = object.get(name) orelse return null;
    if (value != .array) return null;
    var list: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| if (item == .string) try list.append(arena, item.string);
    return list.items;
}

fn has(list: ?[]const []const u8, wanted: []const u8) bool {
    for (list orelse return false) |one| if (std.mem.eql(u8, one, wanted)) return true;
    return false;
}

/// What a server says of itself (RFC 9728).
pub const Resource = struct {
    /// What it calls itself, to the letter; null for one that says nothing.
    resource: ?[]const u8,
    issuer: []const u8,
    scopes: []const []const u8,
};

/// Reads a server's metadata; null when `text` is none. Of several providers it is `preferred`,
/// or the first.
pub fn parseResource(
    arena: Allocator,
    text: []const u8,
    url: []const u8,
    preferred: ?[]const u8,
) error{ OutOfMemory, WrongResource, NoAuthorization }!?Resource {
    const object = JsonObject.parse(arena, text) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const resource = object.string("resource") catch return null;
    if (!covers(resource, url)) return error.WrongResource;
    const issuers = try stringsIn(arena, object, "authorization_servers") orelse &.{};
    if (issuers.len == 0) return error.NoAuthorization;
    var issuer = issuers[0];
    if (preferred) |p| for (issuers) |one| {
        if (isSame(one, p)) issuer = one;
    };
    const scopes = try stringsIn(arena, object, "scopes_supported") orelse &.{};
    return .{
        .resource = resource,
        .issuer = issuer,
        .scopes = try scopesIn(arena, try std.mem.join(arena, " ", scopes)),
    };
}

/// What a provider says of itself (RFC 8414).
pub const Provider = struct {
    issuer: []const u8,
    authorize_url: []const u8,
    token_url: []const u8,
    device_url: ?[]const u8,
    revoke_url: ?[]const u8,
    register_url: ?[]const u8,
    scopes: []const []const u8,
    /// It says who it is when it sends the browser back (RFC 9207).
    names_itself: bool,
    takes_documents: bool,
    /// Every client is given a secret, and sends it so.
    wants_secret: bool,
    secret_in_header: bool,
};

/// Reads the metadata of the provider `issuer`; null when `text` is none.
pub fn parseProvider(
    arena: Allocator,
    text: []const u8,
    issuer: []const u8,
    near: bool,
) error{ OutOfMemory, WrongIssuer, NoPkce, UnsafeUrl }!?Provider {
    const object = JsonObject.parse(arena, text) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const itself = object.string("issuer") catch return null;
    if (!isSame(itself, issuer)) return error.WrongIssuer;
    var endpoints: [5]?[]const u8 = undefined;
    for (&endpoints, [_][]const u8{
        "authorization_endpoint", "token_endpoint",        "device_authorization_endpoint",
        "revocation_endpoint",    "registration_endpoint",
    }) |*url, name| {
        url.* = object.optionalString(name) catch return null;
        if (url.*) |u| if (!isAllowed(u, near)) return error.UnsafeUrl;
    }
    const methods = try stringsIn(arena, object, "token_endpoint_auth_methods_supported");
    if (!has(try stringsIn(arena, object, "code_challenge_methods_supported"), "S256"))
        return error.NoPkce;
    return .{
        .issuer = itself,
        .authorize_url = endpoints[0] orelse return null,
        .token_url = endpoints[1] orelse return null,
        .device_url = endpoints[2],
        .revoke_url = endpoints[3],
        .register_url = endpoints[4],
        .scopes = try stringsIn(arena, object, "scopes_supported") orelse &.{},
        .names_itself = isTrue(object, "authorization_response_iss_parameter_supported"),
        .takes_documents = isTrue(object, "client_id_metadata_document_supported"),
        .wants_secret = methods != null and !has(methods, "none"),
        // RFC 8414's default.
        .secret_in_header = methods == null or has(methods, "client_secret_basic"),
    };
}

fn isTrue(object: JsonObject, name: []const u8) bool {
    return (object.optionalBool(name) catch null) orelse false;
}

/// This program at a provider.
pub const Me = struct {
    id: []const u8,
    secret: ?[]const u8 = null,
    secret_in_header: bool = false,
};

/// Reads the answer to a registration, in which a provider may give another kind of
/// authentication than it was asked for.
pub fn parseRegistration(
    arena: Allocator,
    text: []const u8,
    provider: Provider,
) error{ OutOfMemory, NotRegistered }!Me {
    const object = JsonObject.parse(arena, text) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.NotRegistered;
    const id = object.string("client_id") catch return error.NotRegistered;
    if (id.len == 0) return error.NotRegistered;
    const method = (object.optionalString("token_endpoint_auth_method") catch null) orelse "";
    const secret = object.optionalString("client_secret") catch null;
    if (secret == null or std.mem.eql(u8, method, "none")) return .{ .id = id };
    return .{
        .id = id,
        .secret = secret,
        .secret_in_header = !std.mem.eql(u8, method, "client_secret_post") and
            (provider.secret_in_header or std.mem.eql(u8, method, "client_secret_basic")),
    };
}

/// What is kept of a login besides its tokens, as a form's text.
const Kept = struct {
    resource: ?[]const u8,
    issuer: []const u8,
    id: []const u8,
    secret: ?[]const u8,
    secret_in_header: bool,
    token_url: []const u8,
    revoke_url: ?[]const u8,
    scopes: []const []const u8,

    fn encode(k: Kept, arena: Allocator) Allocator.Error![]const u8 {
        var params: std.ArrayList(oauth.Param) = .empty;
        for ([_]struct { []const u8, ?[]const u8 }{
            .{ "issuer", k.issuer },
            .{ "id", k.id },
            .{ "token_url", k.token_url },
            .{ "revoke_url", k.revoke_url },
            .{ "resource", k.resource },
            .{ "secret", k.secret },
            .{ "header", if (k.secret_in_header) "1" else null },
            .{ "scopes", try std.mem.join(arena, " ", k.scopes) },
        }) |pair| if (pair[1]) |value| {
            try params.append(arena, .{ .name = pair[0], .value = value });
        };
        var out: Io.Writer.Allocating = .init(arena);
        oauth.writeForm(&out.writer, params.items) catch return error.OutOfMemory;
        return out.written();
    }

    /// Null for what is none.
    fn decode(arena: Allocator, text: []const u8) Allocator.Error!?Kept {
        const value = logins.formValue;
        return .{
            .issuer = try value(arena, text, "issuer") orelse return null,
            .id = try value(arena, text, "id") orelse return null,
            .token_url = try value(arena, text, "token_url") orelse return null,
            .revoke_url = try value(arena, text, "revoke_url"),
            .resource = try value(arena, text, "resource"),
            .secret = try value(arena, text, "secret"),
            .secret_in_header = try value(arena, text, "header") != null,
            .scopes = try scopesIn(arena, try value(arena, text, "scopes") orelse ""),
        };
    }
};

const testing = std.testing;

/// An MCP server and its provider, both on the loopback, and the browser that visits them.
const World = struct {
    listener: Io.net.Server,
    group: Io.Group = .init,
    lock: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    origin: []const u8 = "",
    /// `METHOD /path` of each request, a line each.
    log: std.ArrayList(u8) = .empty,
    /// What the last came with.
    form: []const u8 = "",
    serial: u32 = 0,
    challenge: []const u8 = "",
    expires_in: u32 = 3600,
    // What it does.
    /// The scope that a call needs besides a token.
    needs: ?[]const u8 = null,
    says_where: bool = true,
    issuer_path: []const u8 = "/as",
    issuer_said: ?[]const u8 = null,
    token_said: ?[]const u8 = null,
    pkce: []const u8 = "[\"S256\"]",
    more: []const u8 = "",
    registration: []const u8 = "",
    /// Added to what the browser brings back.
    brings: []const u8 = "",
    /// The last token given that is still good.
    good: u32 = 0,

    fn start(w: *World) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        w.* = .{ .listener = try address.listen(testing.io, .{}) };
        w.origin = try std.fmt.allocPrint(w.arena.allocator(), "http://127.0.0.1:{d}", .{
            w.listener.socket.address.getPort(),
        });
        try w.group.concurrent(testing.io, serve, .{w});
    }

    fn stop(w: *World) void {
        w.group.cancel(testing.io);
        w.listener.deinit(testing.io);
        w.arena.deinit();
    }

    fn serve(w: *World) void {
        while (true) {
            const stream = w.listener.accept(testing.io) catch return;
            w.group.concurrent(testing.io, converse, .{ w, stream }) catch stream.close(testing.io);
        }
    }

    fn converse(w: *World, stream: Io.net.Stream) void {
        defer stream.close(testing.io);
        var in: [16384]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(testing.io, &in);
        var writer = stream.writer(testing.io, &out);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var request = server.receiveHead() catch return;
            w.answer(&request) catch return;
        }
    }

    fn answer(w: *World, request: *std.http.Server.Request) !void {
        try w.lock.lock(testing.io);
        defer w.lock.unlock(testing.io);
        const arena = w.arena.allocator();
        const target = try arena.dupe(u8, request.head.target);
        try w.log.print(arena, "{t} {s}\n", .{ request.head.method, target });
        var token: []const u8 = "";
        var it = request.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            token = try arena.dupe(u8, h.value);
        };
        var body_buffer: [1024]u8 = undefined;
        const body = if (request.head.method == .POST)
            try request.readerExpectNone(&body_buffer).allocRemaining(arena, .limited(16384))
        else
            "";
        var status: std.http.Status = .ok;
        var refusal: []const u8 = "";
        const text = if (std.mem.eql(u8, target, "/v1/mcp")) mcp: {
            const expected = try std.fmt.allocPrint(arena, "Bearer access-{d}", .{w.good});
            const where = if (w.says_where) try std.fmt.allocPrint(
                arena,
                ", resource_metadata=\"{s}/meta\"",
                .{w.origin},
            ) else "";
            if (w.good == 0 or !std.mem.eql(u8, token, expected)) {
                status = .unauthorized;
                refusal = try std.fmt.allocPrint(arena, "Bearer scope=\"basic\"{s}", .{where});
                break :mcp "";
            }
            const is_call = std.mem.find(u8, body, "tools/call") != null;
            if (is_call and w.needs != null) {
                status = .forbidden;
                refusal = try std.fmt.allocPrint(
                    arena,
                    "Bearer error=\"insufficient_scope\", scope=\"{s}\"{s}",
                    .{ w.needs.?, where },
                );
                break :mcp "";
            }
            const at = std.mem.find(u8, body, "\"id\":").? + 5;
            const id = body[at..std.mem.findScalarPos(u8, body, at, ',').?];
            break :mcp try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
                "\"result\":{{\"supportedVersions\":[\"2026-07-28\"]}}}}", .{id});
        } else if (std.mem.eql(u8, target, "/meta") or
            std.mem.eql(u8, target, "/.well-known/oauth-protected-resource/v1/mcp"))
            try std.fmt.allocPrint(arena, "{{\"resource\":\"{0s}/v1\",\"authorization_servers\":" ++
                "[\"{0s}{1s}\"],\"scopes_supported\":[\"all\",\"b\\\"d\"]}}", .{
                w.origin, w.issuer_path,
            })
        else if (std.mem.cutPrefix(u8, target, "/.well-known/oauth-authorization-server")) |path|
            try std.fmt.allocPrint(arena, "{{\"issuer\":\"{4s}{1s}\"," ++
                "\"authorization_endpoint\":\"{0s}/authorize\"," ++
                "\"token_endpoint\":\"{5s}/token\"," ++
                "\"registration_endpoint\":\"{0s}/register\"," ++
                "\"revocation_endpoint\":\"{0s}/revoke\"," ++
                "\"code_challenge_methods_supported\":{2s}{3s}}}", .{
                w.origin,                      path,                         w.pkce, w.more,
                w.issuer_said orelse w.origin, w.token_said orelse w.origin,
            })
        else if (std.mem.eql(u8, target, "/register")) registered: {
            w.form = body;
            status = .created;
            w.serial += 1;
            const format = "{{\"client_id\":\"client-{d}\"{s}}}";
            break :registered try std.fmt.allocPrint(arena, format, .{ w.serial, w.registration });
        } else if (std.mem.eql(u8, target, "/token")) token: {
            w.form = try std.fmt.allocPrint(arena, "{s} {s}", .{ token, body });
            if (try logins.formValue(arena, body, "code_verifier")) |verifier|
                try testing.expectEqualStrings(w.challenge, &oauth.challengeS256(verifier));
            w.serial += 1;
            w.good = w.serial;
            break :token try std.fmt.allocPrint(arena, "{{\"access_token\":\"access-{0d}\"," ++
                "\"token_type\":\"bearer\",\"expires_in\":{1d},\"refresh_token\":\"r-{0d}\"}}", .{
                w.serial, w.expires_in,
            });
        } else if (std.mem.eql(u8, target, "/revoke")) "" else missing: {
            status = .not_found;
            break :missing "";
        };
        try request.respond(text, .{ .status = status, .extra_headers = &.{
            .{ .name = "www-authenticate", .value = refusal },
            .{ .name = "content-type", .value = "application/json" },
        } });
    }

    fn visit(context: ?*anyopaque, io: Io, url: []const u8) anyerror!void {
        const w: *World = @ptrCast(@alignCast(context));
        const back = back: {
            try w.lock.lock(testing.io);
            defer w.lock.unlock(testing.io);
            const arena = w.arena.allocator();
            const query = try arena.dupe(u8, url[std.mem.findScalar(u8, url, '?').? + 1 ..]);
            try w.log.print(arena, "browser {s}\n", .{query});
            w.challenge = (try logins.formValue(arena, query, "code_challenge")).?;
            break :back try std.fmt.allocPrint(arena, "{s}?code=c&state={s}{s}", .{
                (try logins.formValue(arena, query, "redirect_uri")).?,
                (try logins.formValue(arena, query, "state")).?,
                w.brings,
            });
        };
        var http: std.http.Client = .{ .allocator = testing.allocator, .io = io };
        defer http.deinit();
        _ = try http.fetch(.{ .location = .{ .url = back } });
    }

    /// How many lines of the log start so; forgets it.
    fn expectLog(w: *World, wanted: []const struct { usize, []const u8 }) !void {
        errdefer std.debug.print("in\n{s}", .{w.log.items});
        for (wanted) |one| {
            var n: usize = 0;
            var lines = std.mem.tokenizeScalar(u8, w.log.items, '\n');
            while (lines.next()) |line| n += @intFromBool(std.mem.startsWith(u8, line, one[1]));
            errdefer std.debug.print("{s}\n", .{one[1]});
            try testing.expectEqual(one[0], n);
        }
        w.log = .empty;
    }

    fn expectForm(w: *World, has_text: []const u8) !void {
        errdefer std.debug.print("{s}\nin\n{s}\n", .{ has_text, w.form });
        try testing.expect(std.mem.find(u8, w.form, has_text) != null);
    }
};

const Kv = std.StringArrayHashMapUnmanaged([]const u8);

/// A store in memory, by account.
const TestStore = struct {
    kept: *Kv,

    pub fn get(
        s: TestStore,
        _: Io,
        arena: Allocator,
        _: []const u8,
        name: []const u8,
    ) !?[]const u8 {
        return if (s.kept.get(name)) |text| try arena.dupe(u8, text) else null;
    }

    pub fn set(
        s: TestStore,
        io: Io,
        arena: Allocator,
        service: []const u8,
        name: []const u8,
        secret: []const u8,
    ) !void {
        _ = try s.delete(io, arena, service, name);
        const gpa = testing.allocator;
        try s.kept.put(gpa, try gpa.dupe(u8, name), try gpa.dupe(u8, secret));
    }

    pub fn delete(s: TestStore, _: Io, _: Allocator, _: []const u8, name: []const u8) !bool {
        const old = s.kept.fetchSwapRemove(name) orelse return false;
        testing.allocator.free(old.key);
        testing.allocator.free(old.value);
        return true;
    }
};

const TestUi = struct {
    /// What was asked, `server issuer scopes` a line each.
    said: *std.ArrayList(u8),
    agrees: bool = true,

    pub fn confirm(ui: TestUi, r: Request) !bool {
        try ui.said.print(testing.allocator, "{s} {s}", .{ r.server, r.issuer });
        for (r.scopes) |scope| try ui.said.print(testing.allocator, " {s}", .{scope});
        try testing.expect(r.staysThere());
        return ui.agrees;
    }

    pub fn showUrl(_: TestUi, _: []const u8) !void {}
    pub fn showCode(_: TestUi, _: []const u8, _: []const u8) !void {}
};

const Fixture = struct {
    world: World,
    tmp: testing.TmpDir,
    environ: std.process.Environ.Map,
    kept: Kv = .empty,
    said: std.ArrayList(u8) = .empty,
    http: std.http.Client,

    const TestLogin = Login(TestStore, TestUi);

    fn start(f: *Fixture) !TestLogin {
        f.* = .{
            .world = undefined,
            .tmp = testing.tmpDir(.{}),
            .environ = .init(testing.allocator),
            .http = .{ .allocator = testing.allocator, .io = testing.io },
        };
        try f.world.start();
        return f.login("/v1/mcp");
    }

    fn login(f: *Fixture, path: []const u8) !TestLogin {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .environ = &f.environ,
            .url = try std.mem.concat(f.world.arena.allocator(), u8, &.{ f.world.origin, path }),
            .store = .{ .kept = &f.kept },
            .service = "app",
            .dir = f.tmp.dir,
            .client = .{ .name = "App" },
            .ui = .{ .said = &f.said },
            .opener = .{ .context = &f.world, .open = World.visit },
            .timeout = .fromSeconds(30),
        };
    }

    fn connect(f: *Fixture, l: *TestLogin) !*Client {
        return Client.connect(testing.allocator, .{
            .client = &f.http,
            .base_url = l.url,
        }, .{ .auth = l.authorizer() });
    }

    fn stop(f: *Fixture) void {
        f.http.deinit();
        f.world.stop();
        for (f.kept.keys(), f.kept.values()) |k, v| {
            testing.allocator.free(k);
            testing.allocator.free(v);
        }
        f.kept.deinit(testing.allocator);
        f.said.deinit(testing.allocator);
        f.environ.deinit();
        f.tmp.cleanup();
    }

    fn expectSaid(f: *Fixture, times: usize, scopes: []const u8) !void {
        errdefer std.debug.print("said {s}\n", .{f.said.items});
        try testing.expectEqual(times, std.mem.count(u8, f.said.items, f.world.origin) / 2);
        try testing.expect(std.mem.endsWith(u8, f.said.items, scopes));
    }
};

test "a server asks for a login, for more of one, and takes the kept one later" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    const w = &f.world;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        defer l.deinit();
        const c = try f.connect(&l);
        defer c.close();
        try f.expectSaid(1, "/as basic");
        try w.expectForm("&resource=http%3A%2F%2F127.0.0.1");
        try w.expectLog(&.{
            .{ 1, "GET /meta" },
            .{ 1, "GET /.well-known/oauth-authorization-server/as" },
            .{ 1, "POST /register" },
            .{ 1, "browser response_type=code&client_id=client-1&redirect_uri=http" },
            .{ 1, "POST /token" },
            .{ 0, "GET /.well-known/oauth-protected-resource" },
        });
        // Asked once for a scope more, along with those before; and not again when that does
        // not help.
        w.needs = "write";
        try testing.expectError(error.HttpStatus, c.call(arena, "t", .{}, .{}));
        try f.expectSaid(2, "/as basic write");
        try w.expectLog(&.{ .{ 1, "browser" }, .{ 2, "POST /v1/mcp" }, .{ 1, "POST /revoke" } });
        w.needs = null;
        _ = try c.call(arena, "t", .{}, .{});
        try w.expectLog(&.{.{ 0, "browser" }});
        try testing.expectEqual(2, f.kept.count());
    }
    // Another run: with a token that the server takes, and one that it does not any more.
    var again = try f.login("/v1/mcp");
    again.ui = null;
    defer again.deinit();
    const c = try f.connect(&again);
    defer c.close();
    try w.expectLog(&.{.{ 1, "POST" }});
    w.good = 0;
    _ = try c.call(arena, "t", .{}, .{});
    try w.expectForm("grant_type=refresh_token");
    try w.expectForm("&resource=");
    try w.expectLog(&.{ .{ 2, "POST /v1/mcp" }, .{ 1, "POST /token" }, .{ 3, "POST" } });
    // What it needs a user for, it leaves.
    w.needs = "admin";
    try testing.expect(!again.wanted);
    try testing.expectError(error.HttpStatus, c.call(arena, "t", .{}, .{}));
    try testing.expect(again.wanted);
    try testing.expectEqual(.done, try again.logout());
    try testing.expectEqual(0, f.kept.count());
    try testing.expectEqual(.not_logged_in, try again.logout());
}

test "a server that goes over to another provider: the old one hears no more" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    defer l.deinit();
    const w = &f.world;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const c = try f.connect(&l);
    defer c.close();
    w.issuer_path = "/new";
    w.good = 0;
    try w.expectLog(&.{});
    _ = try c.call(arena_state.allocator(), "t", .{}, .{});
    try f.expectSaid(2, "/new basic");
    // The refresh token went nowhere: a code did.
    try w.expectForm("grant_type=authorization_code");
    try w.expectLog(&.{ .{ 1, "POST /token" }, .{ 1, "POST /register" } });
    try testing.expectEqual(2, f.kept.count());
}

test "login, logout, and the ways to be known" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    defer l.deinit();
    const w = &f.world;
    // Nothing named in the refusal: the well-known place.
    w.says_where = false;
    w.registration = ",\"client_secret\":\"s s\"" ++
        ",\"token_endpoint_auth_method\":\"client_secret_basic\"";
    w.more = ",\"scopes_supported\":[\"offline_access\"]" ++
        ",\"client_id_metadata_document_supported\":true" ++
        ",\"authorization_response_iss_parameter_supported\":true";
    w.brings = try std.fmt.allocPrint(w.arena.allocator(), "&iss={s}/as", .{w.origin});
    try l.login();
    try f.expectSaid(1, "/as basic offline_access");
    try w.expectForm("Basic Y2xpZW50LTE6cyUyMHM= "); // client-1:s%20s
    try w.expectLog(&.{
        .{ 1, "GET /.well-known/oauth-protected-resource/v1/mcp" },
        .{ 1, "browser" },
    });
    l.client.document = "https://app.example/client.json";
    try l.login();
    try w.expectForm("client_id=https%3A%2F%2Fapp.example%2Fclient.json");
    try w.expectLog(&.{ .{ 0, "POST /register" }, .{ 1, "POST /revoke" } });
    // Once more to the same place: the new tokens are not taken for the old.
    try l.login();
    try w.expectLog(&.{.{ 0, "POST /revoke" }});
    l.client.id = "mine";
    l.client.secret = "s";
    try testing.expectError(error.NoIssuer, l.login());
    l.client.issuer = "https://other.example";
    try testing.expectError(error.WrongIssuer, l.login());
    l.client.issuer = try std.mem.concat(w.arena.allocator(), u8, &.{ w.origin, "/as/" });
    try l.login();
    try w.expectForm("client_id=mine");
    try testing.expectEqual(2, f.kept.count());
    try w.expectLog(&.{.{ 0, "POST /register" }});
    // Each of these before a browser opens, and the login is as it was.
    l.ui.?.agrees = false;
    try testing.expectError(error.LoginDenied, l.login());
    l.ui.?.agrees = true;
    w.pkce = "[\"plain\"]";
    try testing.expectError(error.NoPkce, l.login());
    w.pkce = "[\"S256\"]";
    w.issuer_said = "https://evil.example";
    try testing.expectError(error.WrongIssuer, l.login());
    w.issuer_said = null;
    w.token_said = "http://evil.example";
    try testing.expectError(error.UnsafeUrl, l.login());
    try w.expectLog(&.{ .{ 0, "browser" }, .{ 0, "POST /token" } });
    w.token_said = null;
    // Another provider's answer.
    w.more = "";
    w.brings = "&iss=https://evil.example";
    try testing.expectError(error.LoginFailed, l.login());
    try w.expectLog(&.{ .{ 1, "browser" }, .{ 0, "POST /token" } });
    try testing.expectEqual(2, f.kept.count());
    try testing.expectEqual(.done, try l.logout());

    // A server that does not say: its own provider. One of another path: another login.
    var other = try f.login("/mcp");
    defer other.deinit();
    w.brings = "";
    try other.login();
    try f.expectSaid(7, w.origin[w.origin.len - 5 ..]);
    other.url = "http://mcp.example/";
    try testing.expectError(error.InsecureUrl, other.login());
}

test "many calls refused at once ask the user once" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    defer l.deinit();
    const c = try f.connect(&l);
    defer c.close();
    f.world.good = 0;
    f.world.issuer_path = "/new"; // or it would be renewed
    const One = struct {
        fn call(client: *Client) anyerror!void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            var failure: ?Client.Failure = null;
            _ = try client.call(arena_state.allocator(), "t", .{}, .{ .failure = &failure });
        }
    };
    var futures: [8]Io.Future(anyerror!void) = undefined;
    l.ui.?.agrees = false;
    for (&futures) |*future| future.* = try testing.io.concurrent(One.call, .{c});
    for (&futures) |*future|
        try testing.expectError(error.LoginDenied, future.await(testing.io));
    try f.expectSaid(2, "/new basic");

    l.ui.?.agrees = true;
    l.denied = false;
    for (&futures) |*future| future.* = try testing.io.concurrent(One.call, .{c});
    var failed: ?anyerror = null;
    for (&futures) |*future| future.await(testing.io) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
    try f.expectSaid(3, "/new basic");
}

test isAllowed {
    for ([_][]const u8{
        "https://a.example/x", "https://8.8.8.8/", "https://localhost.example/",
    }) |url| try testing.expect(isAllowed(url, false));
    for ([_][]const u8{
        "http://a.example/",     "https://localhost/",
        "https://x.LOCALHOST./", "https://127.0.0.1/",
        "https://[::1]:8/",      "https://192.168.1.1/",
        "https://169.254.1.1/x", "https://u@a.example/",
        "file:///etc/passwd",    "https://a.example/\x1b[2J",
        "javascript:alert(1)",   "https://a.example/#frag",
    }) |url| try testing.expect(!isAllowed(url, false));
    try testing.expect(isAllowed("http://localhost:3000/a", true));
    try testing.expect(isAllowed("https://10.0.0.1/", true));
    try testing.expect(!isAllowed("http://10.0.0.1/", true));
    try testing.expect(isLoopback("https://127.0.0.1:1/") and isLoopback("http://localhost/x"));
    try testing.expect(!isLoopback("https://a.example/") and !isLoopback("https://10.0.0.1/"));
}

test covers {
    const url = "https://a.example/v1/mcp";
    for ([_][]const u8{
        "https://a.example",        "https://A.example/",
        "https://a.example:443/v1", "https://a.example/v1/",
        "https://a.example/v1/mcp", "https://a.example/v1/mcp/",
    }) |resource| try testing.expect(covers(resource, url));
    for ([_][]const u8{
        "https://b.example/v1/mcp",   "http://a.example/v1/mcp", "https://a.example/v1/mc",
        "https://a.example/v1/mcp/x", "https://a.example:444",   "https://a.example/v1/mcp?x",
        "x",
    }) |resource| try testing.expect(!covers(resource, url));
    try testing.expect(!covers("https://a.example/v1", "https://a.example/v1/../other"));
    try testing.expect(covers("https://a.example/m?t=1", "https://a.example/m?t=1"));
}

test "a public server cannot point into a private network" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"issuer":"https://a.example","authorization_endpoint":"https://a.example/a",
        \\"token_endpoint":"https://192.168.0.1/t","code_challenge_methods_supported":["S256"]}
    ;
    const far = parseProvider(arena, text, "https://a.example", false);
    try testing.expectError(error.UnsafeUrl, far);
    const near = (try parseProvider(arena, text, "https://a.example/", true)).?;
    try testing.expect(near.secret_in_header and !near.wants_secret);

    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    defer l.deinit();
    // As if the server were elsewhere: what it names is on this machine.
    l.url = "https://mcp.example/mcp";
    const pointer = try std.fmt.allocPrint(arena, "Bearer resource_metadata=\"{s}/meta\"", .{
        f.world.origin,
    });
    const headers: []const Header = &.{.{ .name = "www-authenticate", .value = pointer }};
    try testing.expectError(error.UnsafeUrl, l.obtain(arena, l.ui.?, headers, &.{}));
    try testing.expectEqual(0, f.world.log.items.len);
}

test "what is kept reads back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept: Kept = .{
        .resource = "https://a/?b=c&d",
        .issuer = "https://i",
        .id = "a&secret=x",
        .secret = null,
        .secret_in_header = true,
        .token_url = "https://t",
        .revoke_url = null,
        .scopes = &.{ "a", "b:c" },
    };
    try testing.expectEqualDeep(kept, (try Kept.decode(arena, try kept.encode(arena))).?);
    try testing.expectEqual(null, try Kept.decode(arena, "none=1"));
}
