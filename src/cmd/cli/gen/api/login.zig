//! The login of an API whose users log in with their browser (OAuth 2.0, OpenID Connect): the
//! commands `login` and `logout`, and the token for the others.
//!
//! - **The client:** the program must be known to the service, as a public client whose
//!   redirect URI is `http://127.0.0.1/callback`, for any port. Its ID is `client_id` in
//!   `src/client.zig`, or in `<PROGRAM>_CLIENT_ID`.
//! - **The tokens** are kept in the keychain, for the address that they came from and the
//!   client that they are for: after a change of either, nobody is logged in. They are renewed
//!   when they are due.
//! - **A program of its own account** (`clientCredentials`) has its secret in
//!   `<PROGRAM>_CLIENT_SECRET`, and gets a token with it, which is kept in the keychain, where
//!   there is one, until it is due.
//! - **Where they go** is in `operations.zig`, from the API's description, and is changed by
//!   `configureLogin` in `src/client.zig` only: no flag, variable, or tool's call has a say.
//!
//! `pub fn configureLogin(ctx: *cli.Context, login: *Login) !void` in `src/client.zig` may set
//! any field of `login` before it is used: `provider.extra` (an `audience`), `provider.scopes`,
//! `provider.revoke_url`, or `allow_file`, to keep the tokens in a file where there is no
//! keychain.
//!
//! Written by `termancy cli generate`, which refuses to replace it once it is edited.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const cli = @import("cli");
const cfg = @import("cfg");
const sys = @import("sys");
const operation = @import("operation.zig");
const runtime = @import("runtime.zig");

pub const Login = sys.login.Login(cfg.keychain.Keychain);

const offline = "offline_access";
/// Seconds before a token is due that it is no longer used.
const leeway = 60;
const discovery_path = "/.well-known/openid-configuration";

fn contains(list: []const []const u8, name: []const u8) bool {
    return for (list) |one| {
        if (std.mem.eql(u8, one, name)) break true;
    } else false;
}

/// `Client` is `src/client.zig`.
pub fn For(comptime api: operation.Login, comptime Client: type) type {
    return struct {
        const commands = cli.auth.commands(Hooks);
        pub const login = commands.login;
        pub const logout = commands.logout;

        /// For the other commands.
        pub const source: runtime.Login = .{
            .scheme = api.scheme,
            .auth = auth,
            .explain = cli.auth.explain,
        };

        const Hooks = struct {
            pub fn login(ctx: *cli.Context, device: bool) !?[]const u8 {
                var connection: runtime.Connection = undefined;
                try connection.open(ctx);
                defer connection.close();
                var s: Session = undefined;
                try s.start(ctx, &connection.http);
                if (s.login.provider.client_id.len == 0) return ctx.fail(
                    "this program has no client ID: register it with the service as a public " ++
                        "client, with the redirect URI http://127.0.0.1/callback, and set " ++
                        "client_id in src/client.zig or {s}_CLIENT_ID",
                    .{api.env},
                );
                const path = try stateDir(ctx);
                s.login.dir = Io.Dir.cwd().createDirPathOpen(ctx.io, path, .{}) catch |err|
                    return ctx.fail("{s}: cannot create: {t}", .{ path, err });
                defer s.login.dir.close(ctx.io);
                const found = if (s.login.provider.token_url.len > 0) null else try s.discover();
                const only_device = s.login.provider.authorize_url.len == 0;
                // Checked with the others, and not used.
                if (only_device) s.login.provider.authorize_url = s.login.provider.token_url;
                s.login.login(
                    if (device or only_device) .device else .auto,
                    cli.auth.Ui{ .ctx = ctx },
                ) catch |err| {
                    if (s.login.failure) |code| ctx.warn("the service answered {t}", .{code});
                    return err;
                };
                if (found) |bytes| {
                    const store: sys.files.Store = try .open(ctx.io, s.login.dir, folder);
                    defer store.close(ctx.io);
                    try store.write(ctx.io, s.login.account, bytes);
                }
                return null;
            }

            pub fn logout(ctx: *cli.Context) !sys.login.Logout {
                var connection: runtime.Connection = undefined;
                try connection.open(ctx);
                defer connection.close();
                var s: Session = undefined;
                if (!try s.open(ctx, &connection.http)) return .not_logged_in;
                defer s.login.dir.close(ctx.io);
                return s.login.logout();
            }

            /// `cli.auth.commands` wants one; its command is not used, as no description says
            /// which operation tells who is logged in.
            pub fn whoami(_: *cli.Context) ![]const u8 {
                return error.NotLoggedIn;
            }
        };

        fn auth(ctx: *cli.Context, http: *std.http.Client) anyerror!?sys.http.Client.Auth {
            if (ctx.environ.get(api.env ++ "_CLIENT_SECRET")) |secret| if (secret.len > 0) {
                const machine = try ctx.arena.create(Machine);
                machine.* = .{
                    .ctx = ctx,
                    .http = http,
                    .secret = secret,
                    .token = try machineToken(ctx, http, secret, null),
                };
                return .{ .bearer = .from(machine) };
            };
            const kept = try ctx.arena.create(Kept);
            kept.* = .{ .ctx = ctx, .http = http };
            kept.first = kept.token(ctx.arena, null) catch |err| switch (err) {
                error.NotLoggedIn, error.NoKeychain => return null,
                else => return cli.auth.explain(ctx, err),
            };
            return .{ .bearer = .from(kept) };
        }

        /// The token of a kept login, for `sys.http.Client`.
        const Kept = struct {
            ctx: *cli.Context,
            http: *std.http.Client,
            /// Asked for already, to know whether there is a login.
            first: ?[]const u8 = null,

            pub fn accessToken(k: *Kept, arena: Allocator) ![]const u8 {
                if (k.first) |token_got| {
                    k.first = null;
                    return token_got;
                }
                return k.token(arena, null);
            }

            pub fn accessTokenAfter(k: *Kept, arena: Allocator, rejected: []const u8) ![]const u8 {
                return k.token(arena, rejected);
            }

            fn token(k: *Kept, arena: Allocator, rejected: ?[]const u8) ![]const u8 {
                var s: Session = undefined;
                if (!try s.open(k.ctx, k.http)) return error.NotLoggedIn;
                defer s.login.dir.close(k.ctx.io);
                if (rejected) |old| return s.login.accessTokenAfter(arena, old);
                return s.login.accessToken(arena);
            }
        };

        const Session = struct {
            ctx: *cli.Context,
            login: Login,

            const Endpoints = struct {
                issuer: []const u8,
                token_endpoint: []const u8,
                authorization_endpoint: []const u8 = "",
                device_authorization_endpoint: ?[]const u8 = null,
                revocation_endpoint: ?[]const u8 = null,
                scopes_supported: []const []const u8 = &.{},
                authorization_response_iss_parameter_supported: bool = false,
            };

            /// All but `login.dir`.
            fn start(s: *Session, ctx: *cli.Context, http: *std.http.Client) !void {
                const own = if (@hasDecl(Client, "client_id")) Client.client_id else "";
                s.ctx = ctx;
                s.login = .{
                    .io = ctx.io,
                    .client = http,
                    .environ = ctx.environ,
                    .provider = .{
                        .client_id = ctx.environ.get(api.env ++ "_CLIENT_ID") orelse own,
                        .authorize_url = api.authorize_url,
                        .token_url = api.token_url,
                        .device_url = if (api.device_url.len > 0) api.device_url else null,
                        .scopes = api.scopes,
                        .issuer = if (api.issuer.len > 0) api.issuer else null,
                    },
                    .store = .{},
                    .service = api.name,
                    .account = "",
                    .dir = undefined,
                };
                if (@hasDecl(Client, "configureLogin")) try Client.configureLogin(ctx, &s.login);
                if (s.login.account.len > 0) return;
                // Tokens never go to another address, or with another client, than those that
                // they were got with.
                const p = &s.login.provider;
                s.login.account = try std.fmt.allocPrint(ctx.arena, "{x}", .{
                    digest(&.{ p.token_url, p.issuer orelse "", p.client_id })[0..16],
                });
            }

            /// False when nobody has logged in here.
            fn open(s: *Session, ctx: *cli.Context, http: *std.http.Client) !bool {
                if (!api.hasUsers()) return false;
                try s.start(ctx, http);
                if (s.login.provider.client_id.len == 0) return false;
                const path = stateDir(ctx) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return false,
                };
                s.login.dir = Io.Dir.cwd().openDir(ctx.io, path, .{}) catch |err| switch (err) {
                    error.FileNotFound => return false,
                    error.Canceled => return error.Canceled,
                    else => return ctx.fail("{s}: cannot open: {t}", .{ path, err }),
                };
                errdefer s.login.dir.close(ctx.io);
                if (s.login.provider.token_url.len > 0) return true;
                if (try s.discovered()) return true;
                s.login.dir.close(ctx.io);
                return false;
            }

            /// Asks the issuer for its addresses, and returns what to keep of them.
            fn discover(s: *Session) ![]const u8 {
                const ctx = s.ctx;
                const issuer = s.login.provider.issuer orelse
                    return ctx.fail("this program does not know where to log in", .{});
                var client: sys.http.Client = .{
                    .client = s.login.client,
                    .base_url = issuer,
                    .timeout = .fromSeconds(30),
                };
                const request: sys.http.Client.Request = .{ .path = discovery_path };
                const found = client.json(Endpoints, ctx.arena, request) catch |err|
                    return if (client.failure) |f| ctx.fail("{f}", .{f}) else err;
                // OpenID Connect Discovery 1.0, section 4.3.
                if (!std.mem.eql(u8, found.issuer, issuer))
                    return ctx.fail("{s} says that it is another issuer", .{issuer});
                try s.use(found);
                return std.json.Stringify.valueAlloc(ctx.arena, found, .{});
            }

            /// Whether `login` kept the issuer's addresses.
            fn discovered(s: *Session) !bool {
                const ctx = s.ctx;
                const store: sys.files.Store = try .open(ctx.io, s.login.dir, folder);
                defer store.close(ctx.io);
                const bytes = try store.read(
                    ctx.io,
                    ctx.arena,
                    s.login.account,
                    .limited(64 * 1024),
                ) orelse return false;
                const kept = std.json.parseFromSliceLeaky(Endpoints, ctx.arena, bytes, .{
                    .ignore_unknown_fields = true,
                }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
                try s.use(kept);
                return true;
            }

            /// `sys.login` checks that they are https ones.
            fn use(s: *Session, found: Endpoints) !void {
                const p = &s.login.provider;
                p.authorize_url = found.authorization_endpoint;
                p.token_url = found.token_endpoint;
                if (p.device_url == null) p.device_url = found.device_authorization_endpoint;
                if (p.revoke_url == null) p.revoke_url = found.revocation_endpoint;
                if (!found.authorization_response_iss_parameter_supported) p.issuer = null;
                var scopes: std.ArrayList([]const u8) = .empty;
                try scopes.append(s.ctx.arena, "openid");
                // What a token that can be renewed is asked for with.
                if (contains(found.scopes_supported, offline))
                    try scopes.append(s.ctx.arena, offline);
                for (p.scopes) |scope| if (!contains(scopes.items, scope))
                    try scopes.append(s.ctx.arena, scope);
                p.scopes = scopes.items;
            }
        };

        /// Where the names of OpenID Connect's addresses are kept.
        const folder = "issuer";

        /// Made by `login` only.
        fn stateDir(ctx: *cli.Context) ![]const u8 {
            return sys.dirs.nativePath(ctx.arena, ctx.environ, .state, api.name);
        }

        /// The token of the program's own account, for `sys.http.Client`.
        const Machine = struct {
            ctx: *cli.Context,
            http: *std.http.Client,
            secret: []const u8,
            token: []const u8,

            pub fn accessToken(m: *Machine, _: Allocator) ![]const u8 {
                return m.token;
            }

            pub fn accessTokenAfter(m: *Machine, _: Allocator, refused: []const u8) ![]const u8 {
                m.token = try machineToken(m.ctx, m.http, m.secret, refused);
                return m.token;
            }
        };

        /// What the keychain has for a program's own account: when the token is due, and a hash
        /// of the secret it was got with, so that another secret gets one of its own.
        const Own = struct { due: i64, secret: []const u8, token: []const u8 };

        /// The kept token, unless it is due or `refused`; or one by the client credentials
        /// grant (RFC 6749 section 4.4).
        fn machineToken(
            ctx: *cli.Context,
            http: *std.http.Client,
            secret: []const u8,
            refused: ?[]const u8,
        ) ![]const u8 {
            const arena = ctx.arena;
            var s: Session = undefined;
            try s.start(ctx, http);
            const p = &s.login.provider;
            if (p.client_id.len == 0) return ctx.fail(
                "{0s}_CLIENT_SECRET is set, and {0s}_CLIENT_ID is not",
                .{api.env},
            );
            var scopes: std.ArrayList(u8) = .empty;
            for (p.scopes) |scope| {
                // Such a token is not renewed.
                if (std.mem.eql(u8, scope, offline)) continue;
                if (scopes.items.len > 0) try scopes.append(arena, ' ');
                try scopes.appendSlice(arena, scope);
            }
            const name = try std.fmt.allocPrint(arena, "own-{x}", .{
                digest(&.{ s.login.account, api.machine_url, scopes.items })[0..16],
            });
            const secret_hash = try std.fmt.allocPrint(arena, "{x}", .{&digest(&.{secret})});
            const now = Io.Clock.real.now(ctx.io).toSeconds();
            if (try keptToken(&s.login, arena, name)) |own| {
                const is_other = refused == null or !std.mem.eql(u8, refused.?, own.token);
                if (is_other and own.due - leeway > now and
                    std.mem.eql(u8, own.secret, secret_hash)) return own.token;
            }
            if (api.machine_url.len == 0 and p.token_url.len == 0) _ = try s.discover();
            const url = if (api.machine_url.len > 0) api.machine_url else p.token_url;
            var form: Io.Writer.Allocating = .init(arena);
            try sys.oauth.writeForm(&form.writer, &.{
                .{ .name = "grant_type", .value = "client_credentials" },
            });
            if (scopes.items.len > 0) {
                try form.writer.writeByte('&');
                try sys.oauth.writeForm(&form.writer, &.{
                    .{ .name = "scope", .value = scopes.items },
                });
            }
            var client: sys.http.Client = .{
                .client = http,
                .base_url = url,
                .timeout = .fromSeconds(30),
                .auth = &.{.{ .basic = .{
                    .user = try encoded(arena, p.client_id),
                    .password = try encoded(arena, secret),
                } }},
                // The secret is for this address, wherever it would send it on to.
                .max_redirects = 0,
            };
            const response = client.fetch(arena, .{
                .method = .POST,
                .path = "",
                .headers = &.{.{ .name = "accept", .value = "application/json" }},
                .body = .{
                    .content_type = "application/x-www-form-urlencoded",
                    .bytes = form.written(),
                },
            }) catch |err| return if (client.failure) |f| ctx.fail("{f}", .{f}) else err;
            const answer = sys.oauth.parseTokenResponse(arena, response.body, now) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return ctx.fail("{s}: {d}, and no token", .{
                        url, @backingInt(response.status),
                    }),
                };
            const token = switch (answer) {
                .token => |token| token,
                .failure => |failure| return ctx.fail("{s}: no token: {t}", .{
                    url, failure.kind(),
                }),
            };
            if (token.expires_at) |due| if (due - leeway > now) {
                const own: Own = .{
                    .due = due,
                    .secret = secret_hash,
                    .token = token.access_token,
                };
                const text = try std.json.Stringify.valueAlloc(arena, own, .{});
                // Without a keychain, each run gets one.
                s.login.store.set(ctx.io, arena, api.name, name, text) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    else => {},
                };
            };
            return token.access_token;
        }

        fn keptToken(l: *Login, arena: Allocator, name: []const u8) !?Own {
            const kept = l.store.get(l.io, arena, api.name, name) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => return null,
            };
            const text = kept orelse return null;
            return std.json.parseFromSliceLeaky(Own, arena, text, .{}) catch null;
        }

        fn digest(texts: []const []const u8) [32]u8 {
            var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
            for (texts) |text| {
                hash.update(text);
                hash.update("\n");
            }
            return hash.finalResult();
        }

        /// As section 2.3.1 has them in the header.
        fn encoded(arena: Allocator, text: []const u8) ![]const u8 {
            var out: Io.Writer.Allocating = .init(arena);
            try sys.oauth.writePercentEncoded(&out.writer, text);
            return out.written();
        }
    };
}
