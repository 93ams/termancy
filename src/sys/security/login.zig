//! Logging a user in to a web service from the command line, with OAuth 2.0, and keeping
//! them logged in: `Login` has `login`, `accessToken`, and `logout`.
//!
//! ```zig
//! var session: sys.login.Login(cfg.keychain.Keychain) = .{
//!     .io = io,
//!     .client = &http_client,
//!     .environ = environ,
//!     .provider = .{
//!         .client_id = "app",
//!         .authorize_url = "https://auth.example.com/authorize",
//!         .token_url = "https://auth.example.com/token",
//!     },
//!     .store = .{},
//!     .service = "app",
//!     .dir = state_dir,
//! };
//! try session.login(.auto, ui);
//! const token = try session.accessToken(arena); // refreshed when it is due
//! ```
//!
//! - `login` opens the browser and waits for it on a port of the loopback (RFC 8252), with
//!   PKCE and a `state` checked; or, over SSH, without a display, or when asked, shows a
//!   code to type in on another device (RFC 8628), if the provider has `device_url`.
//! - The tokens are kept in `store`: anything with the `get`, `set`, and `delete` of
//!   `cfg.keychain.Keychain`. Where it does not work, `login` is `error.NoKeychain` before
//!   it asks anything of the user, unless `allow_file` lets it keep them in a file only the
//!   user can read.
//! - `accessToken` renews a token about to expire. A lock in `dir` makes processes take
//!   turns, as a provider may give each refresh token only one use (RFC 9700 section 4.14)
//!   and take a second one for theft.
//! - Requests go to `https` endpoints only, or the loopback. No redirect is followed.
//!
//! No token, code, or provider's message is in an error or in what is shown; `failure` has
//! the standard code of the provider's last refusal.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oauth = @import("oauth.zig");
const secure = @import("secure.zig");
const process = @import("../system/process.zig");
const files = @import("../system/files.zig");
const withTimeout = @import("../distribution/download.zig").withTimeout;

/// The service's OAuth endpoints and this program's identity there.
pub const Provider = struct {
    client_id: []const u8,
    /// Register `http://127.0.0.1/callback` as the redirect URI: the port varies.
    authorize_url: []const u8,
    token_url: []const u8,
    /// The device authorization endpoint (RFC 8628).
    device_url: ?[]const u8 = null,
    /// Where `logout` revokes the tokens (RFC 7009).
    revoke_url: ?[]const u8 = null,
    /// Many providers give a refresh token only for one named `offline_access`.
    scopes: []const []const u8 = &.{},
    /// More parameters for `authorize_url` (`audience`, `prompt`, ...).
    extra: []const oauth.Param = &.{},
    /// The issuer that every answer to the browser must name in `iss` (RFC 9207): give it
    /// when the provider sends it.
    issuer: ?[]const u8 = null,
    /// An answer without `iss` will do; one with another than `issuer` never does.
    may_omit_issuer: bool = false,
    /// For a provider that gives installed programs one too, though it is no secret there
    /// (RFC 8252 section 8.5).
    client_secret: ?[]const u8 = null,
    /// How `client_secret` is sent: with the form, or as HTTP's Basic authentication.
    secret_in: enum { form, header } = .form,
    /// The service that the tokens are for, where a provider has several (RFC 8707).
    resource: ?[]const u8 = null,
};

/// How `login` reaches the user.
pub const Method = enum {
    /// The browser, or a code where there is none and the provider has `device_url`.
    auto,
    browser,
    /// A code to type in on any device.
    device,
};

pub const Logout = enum {
    not_logged_in,
    done,
    /// The tokens are gone from here, but the provider did not confirm that it revoked them.
    not_revoked,
};

/// Opens a URL in the user's browser.
pub const Opener = struct {
    context: ?*anyopaque = null,
    open: *const fn (context: ?*anyopaque, io: Io, url: []const u8) anyerror!void,

    pub const system: Opener = .{ .open = openSystem };

    fn openSystem(_: ?*anyopaque, io: Io, url: []const u8) anyerror!void {
        return process.openUrl(io, url);
    }
};

/// A token is renewed this many seconds before it expires.
const leeway = 60;
const request_timeout: Io.Duration = .fromSeconds(30);
/// Longer than a request takes, for whoever waits for one that another process makes.
const lock_timeout_seconds = 45;
const max_response = 64 * 1024;

/// A user's login at one provider, its tokens kept in a `Store`.
pub fn Login(comptime Store: type) type {
    return struct {
        const Self = @This();

        io: Io,
        client: *std.http.Client,
        environ: *const std.process.Environ.Map,
        provider: Provider,
        store: Store,
        /// What the tokens are kept under in `store`.
        service: []const u8,
        /// One name per login, where there are several: letters, digits, `.`, `-`, and `_`.
        account: []const u8 = "default",
        /// The program's own directory for state; it holds the lock, and with `allow_file`
        /// the tokens.
        dir: Io.Dir,
        /// Keep the tokens in a file of `dir` (mode 0600) where `store` does not work.
        allow_file: bool = false,
        opener: Opener = .system,
        /// Listens on 127.0.0.1 for the browser to come back, in place of a port of `login`'s
        /// own: for a provider that has to be told the port first.
        listener: ?*Io.net.Server = null,
        /// How long `login` waits for the browser.
        timeout: Io.Duration = .fromSeconds(5 * 60),
        /// The code of the provider's last refusal, after error.LoginFailed.
        failure: ?oauth.ErrorCode = null,

        /// Logs the user in, replacing an earlier login. `ui` tells them what to do:
        /// `ui.showUrl(url)` as the browser opens, or `ui.showCode(verification_uri, code)`;
        /// both return error unions.
        pub fn login(l: *Self, method: Method, ui: anytype) !void {
            const p = &l.provider;
            l.failure = null;
            for ([_]?[]const u8{ p.authorize_url, p.token_url, p.device_url, p.revoke_url }) |url|
                if (url) |u| if (!isSafeEndpoint(u)) return error.InsecureEndpoint;
            var arena_state: std.heap.ArenaAllocator = .init(secure.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const place = try l.probe(arena);
            const token = l.obtain(arena, method, ui) catch |err| {
                // The probe's record, if there is no login it stands for.
                if (l.load(arena)) |found| {
                    if (found == null) l.erase(arena, place) catch {};
                } else |_| {}
                return err;
            };
            const lock = try l.acquire(arena);
            defer lock.release(l.io);
            try l.save(arena, place, .of(token, null));
            // An older login's, from when the other was in use.
            l.erase(arena, if (place == .store) .file else .store) catch {};
        }

        /// The access token, in `arena`, renewed when it is about to expire.
        /// error.NotLoggedIn, or error.LoginExpired when it cannot be renewed: `login`
        /// again. error.ProviderUnreachable may pass.
        pub fn accessToken(l: *Self, arena: Allocator) ![]const u8 {
            return l.tokenOtherThan(arena, null);
        }

        /// A new access token, for when the service refused `rejected` (status 401) though
        /// it had not expired. Ask once per request, not in a loop.
        pub fn accessTokenAfter(l: *Self, arena: Allocator, rejected: []const u8) ![]const u8 {
            return l.tokenOtherThan(arena, rejected);
        }

        /// Revokes the tokens, if the provider can, and forgets them in any case.
        pub fn logout(l: *Self) !Logout {
            if (l.provider.revoke_url) |url| if (!isSafeEndpoint(url))
                return error.InsecureEndpoint;
            var arena_state: std.heap.ArenaAllocator = .init(secure.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const lock = try l.acquire(arena);
            defer lock.release(l.io);
            const found = try l.load(arena) orelse return .not_logged_in;
            const revoked = l.revoke(arena, found.record) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => false,
            };
            try l.erase(arena, found.place);
            return if (revoked) .done else .not_revoked;
        }

        // -- Getting tokens --------------------------------------------------------------

        fn obtain(l: *Self, arena: Allocator, method: Method, ui: anytype) !oauth.Token {
            const has_device = l.provider.device_url != null;
            if (method == .device and !has_device) return error.NoDeviceLogin;
            if (method == .device or
                (method == .auto and has_device and !hasBrowser(l.environ, builtin.os.tag)))
                return l.byDevice(arena, ui);
            return l.byBrowser(arena, ui, method == .auto and has_device) catch |err| switch (err) {
                error.NoBrowser => l.byDevice(arena, ui),
                else => |e| return e,
            };
        }

        fn byBrowser(l: *Self, arena: Allocator, ui: anytype, may_give_up: bool) !oauth.Token {
            const io = l.io;
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
            var own: ?Io.net.Server = if (l.listener == null) try address.listen(io, .{}) else null;
            defer if (own) |*o| o.deinit(io);
            const listener = l.listener orelse &own.?;
            const redirect_uri = try redirectUri(arena, listener);
            const verifier: oauth.Nonce = .generate(io);
            const state: oauth.Nonce = .generate(io);
            const challenge = oauth.challengeS256(verifier.slice());
            const resource: []const oauth.Param = if (l.provider.resource) |resource|
                &.{.{ .name = "resource", .value = resource }}
            else
                &.{};
            const url = try (oauth.AuthorizationRequest{
                .endpoint = l.provider.authorize_url,
                .client_id = l.provider.client_id,
                .redirect_uri = redirect_uri,
                .scopes = l.provider.scopes,
                .state = state.slice(),
                .code_challenge = &challenge,
                .extra = try std.mem.concat(arena, oauth.Param, &.{ l.provider.extra, resource }),
            }).allocUrl(arena);

            const callback = try arena.create(Callback);
            callback.* = .{
                .io = io,
                .state = state.slice(),
                .issuer = l.provider.issuer,
                .may_omit_issuer = l.provider.may_omit_issuer,
            };
            var serving = try io.concurrent(Callback.serve, .{ callback, listener });
            defer serving.cancel(io);
            try ui.showUrl(url);
            // An opener may return only when the browser ends.
            var opening = try io.concurrent(Callback.openBrowser, .{
                callback, l.opener, url, may_give_up,
            });
            defer opening.cancel(io);
            const deadline: Io.Timeout = .{ .duration = .{ .raw = l.timeout, .clock = .awake } };
            callback.done.waitTimeout(io, deadline) catch |err| switch (err) {
                error.Timeout => return error.LoginTimedOut,
                error.Canceled => return error.Canceled,
            };
            const code = switch (callback.answer) {
                .code => |len| callback.code[0..len],
                .failed => |code| return l.refused(code),
                .no_browser => return error.NoBrowser,
            };
            return switch (try l.request(arena, .{ .authorization_code = .{
                .code = code,
                .redirect_uri = redirect_uri,
                .code_verifier = verifier.slice(),
            } })) {
                .token => |token| token,
                .failure => |failure| l.refused(failure.kind()),
            };
        }

        fn byDevice(l: *Self, arena: Allocator, ui: anytype) !oauth.Token {
            const io = l.io;
            var body: Io.Writer = .fixed(try arena.alloc(u8, max_response));
            const p = l.provider;
            var form: Io.Writer.Allocating = .init(arena);
            try oauth.writeDeviceAuthorizationForm(&form.writer, p.client_id, p.scopes);
            _ = l.post(arena, p.device_url.?, &form, &body) catch |err| return unreachableOr(err);
            const asked = l.now();
            const device = oauth.parseDeviceAuthorization(arena, body.buffered()) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const answer = oauth.parseTokenResponse(arena, body.buffered(), asked) catch
                    return error.ProviderUnreachable;
                if (answer == .token) return error.LoginFailed;
                return l.refused(answer.failure.kind());
            };
            // Shown on the user's terminal, and opened by them.
            const uri = std.Uri.parse(device.verification_uri) catch return error.LoginFailed;
            const is_web = std.ascii.eqlIgnoreCase(uri.scheme, "https") or
                std.ascii.eqlIgnoreCase(uri.scheme, "http");
            if (!is_web or !isVisible(device.verification_uri)) return error.LoginFailed;
            for (device.user_code) |c| if (!std.ascii.isPrint(c)) return error.LoginFailed;
            try ui.showCode(device.verification_uri, device.user_code);

            var poll: oauth.DevicePoll = .init(device, asked);
            var wait = poll.interval;
            while (true) {
                if (l.now() + wait >= poll.deadline) return error.LoginTimedOut;
                try io.sleep(.fromSeconds(wait), .awake);
                const answer = l.request(arena, .{
                    .device_code = device.device_code,
                }) catch |err| switch (err) {
                    // RFC 8628 section 3.5: a connection that fails slows the polling.
                    error.ProviderUnreachable => {
                        poll.interval *|= 2;
                        wait = poll.interval;
                        continue;
                    },
                    else => |e| return e,
                };
                switch (poll.next(answer, l.now())) {
                    .wait => |seconds| wait = seconds,
                    .done => |token| return token,
                    .denied => return error.LoginDenied,
                    .expired => return error.LoginTimedOut,
                    .failed => |failure| return l.refused(failure.kind()),
                }
            }
        }

        fn refused(l: *Self, code: oauth.ErrorCode) error{ LoginDenied, LoginFailed } {
            l.failure = code;
            return if (code == .access_denied) error.LoginDenied else error.LoginFailed;
        }

        /// One request to the token endpoint. error.ProviderUnreachable for anything but an
        /// answer of OAuth's.
        fn request(l: *Self, arena: Allocator, grant: oauth.Grant) !oauth.TokenResponse {
            var body: Io.Writer = .fixed(try arena.alloc(u8, max_response));
            const p = l.provider;
            var form: Io.Writer.Allocating = .init(arena);
            try grant.writeBody(&form.writer, p.client_id);
            _ = l.post(arena, p.token_url, &form, &body) catch |err| return unreachableOr(err);
            const answer = oauth.parseTokenResponse(arena, body.buffered(), l.now()) catch |err|
                return unreachableOr(err);
            // The token goes into a header as it is, so it must fit there.
            if (answer == .token) if (!isVisible(answer.token.access_token) or
                !std.ascii.eqlIgnoreCase(answer.token.token_type, "bearer"))
                return error.UnsupportedToken;
            return answer;
        }

        fn revoke(l: *Self, arena: Allocator, record: Record) !bool {
            const url = l.provider.revoke_url orelse return true;
            // A refresh token's access tokens go with it (RFC 7009 section 2.1).
            const token = record.refresh orelse record.access.?;
            var form: Io.Writer.Allocating = .init(arena);
            const kind = if (record.refresh != null) "refresh_token" else "access_token";
            try oauth.writeForm(&form.writer, &.{
                .{ .name = "token", .value = token },
                .{ .name = "token_type_hint", .value = kind },
                .{ .name = "client_id", .value = l.provider.client_id },
            });
            var body: Io.Writer.Discarding = .init(&.{});
            return (try l.post(arena, url, &form, &body.writer)).class() == .success;
        }

        /// Sends `form` to one of the provider's endpoints, with what it wants to know besides.
        fn post(
            l: *Self,
            arena: Allocator,
            url: []const u8,
            form: *Io.Writer.Allocating,
            response: *Io.Writer,
        ) !std.http.Status {
            const p = l.provider;
            const w = &form.writer;
            if (p.resource) |resource| {
                try w.writeByte('&');
                try oauth.writeForm(w, &.{.{ .name = "resource", .value = resource }});
            }
            var headers: std.http.Client.Request.Headers = .{
                .content_type = .{ .override = "application/x-www-form-urlencoded" },
            };
            if (p.client_secret) |secret| switch (p.secret_in) {
                .form => {
                    try w.writeByte('&');
                    try oauth.writeForm(w, &.{.{ .name = "client_secret", .value = secret }});
                },
                .header => {
                    var both: Io.Writer.Allocating = .init(arena);
                    try oauth.writePercentEncoded(&both.writer, p.client_id);
                    try both.writer.writeByte(':');
                    try oauth.writePercentEncoded(&both.writer, secret);
                    const value = try std.fmt.allocPrint(arena, "Basic {b64}", .{both.written()});
                    headers.authorization = .{ .override = value };
                },
            };
            const result = try withTimeout(l.io, request_timeout, std.http.Client.fetch, .{
                l.client,
                std.http.Client.FetchOptions{
                    .location = .{ .url = url },
                    .method = .POST,
                    .payload = form.written(),
                    .response_writer = response,
                    .headers = headers,
                    .extra_headers = &.{.{ .name = "accept", .value = "application/json" }},
                },
            }, {}, dropResult);
            return result.status;
        }

        fn tokenOtherThan(l: *Self, out: Allocator, rejected: ?[]const u8) ![]const u8 {
            if (!isSafeEndpoint(l.provider.token_url)) return error.InsecureEndpoint;
            var arena_state: std.heap.ArenaAllocator = .init(secure.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const first = try l.load(arena) orelse return error.NotLoggedIn;
            if (first.record.usable(l.now(), leeway, rejected)) |token| return out.dupe(u8, token);
            const lock = l.acquire(arena) catch |err| {
                if (err != error.Canceled) if (first.record.usable(l.now(), 0, rejected)) |token|
                    return out.dupe(u8, token);
                return err;
            };
            defer lock.release(l.io);
            // Another process may have renewed it, or logged out, meanwhile.
            const found = try l.load(arena) orelse return error.NotLoggedIn;
            const old = found.record;
            if (old.usable(l.now(), leeway, rejected)) |token| return out.dupe(u8, token);
            const refresh_token = old.refresh orelse {
                if (old.usable(l.now(), 0, rejected)) |token| return out.dupe(u8, token);
                try l.erase(arena, found.place);
                return error.LoginExpired;
            };
            const answer = l.request(arena, .{ .refresh_token = .{
                .refresh_token = refresh_token,
            } }) catch |err| {
                if (err == error.ProviderUnreachable) if (old.usable(l.now(), 0, rejected)) |token|
                    return out.dupe(u8, token);
                return err;
            };
            switch (answer) {
                .token => |token| {
                    try l.save(arena, found.place, .of(token, refresh_token));
                    return out.dupe(u8, token.access_token);
                },
                .failure => |failure| {
                    if (failure.kind() != .invalid_grant) return l.refused(failure.kind());
                    try l.erase(arena, found.place);
                    return error.LoginExpired;
                },
            }
        }

        // -- Keeping them ----------------------------------------------------------------

        const Place = enum { store, file };
        const Found = struct { record: Record, place: Place };
        const file_dir = "login";

        /// Where a login can be kept, found out by keeping something there.
        fn probe(l: *Self, arena: Allocator) !Place {
            if (!files.Store.isValidName(l.account)) return error.InvalidName;
            const works = works: {
                const kept = l.store.get(l.io, arena, l.service, l.account) catch |err|
                    break :works try passing(err);
                if (kept) |bytes| if (try Record.decode(arena, bytes) != null) break :works true;
                l.store.set(l.io, arena, l.service, l.account, Record.none) catch |err|
                    break :works try passing(err);
                const back = l.store.get(l.io, arena, l.service, l.account) catch |err|
                    break :works try passing(err);
                break :works std.mem.eql(u8, back orelse "", Record.none);
            };
            if (works) return .store;
            return if (l.allow_file) .file else error.NoKeychain;
        }

        /// False for a store that does not work, or the error if it is about this program.
        fn passing(err: anyerror) error{ OutOfMemory, Canceled }!bool {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Canceled => error.Canceled,
                else => false,
            };
        }

        fn load(l: *Self, arena: Allocator) !?Found {
            if (!files.Store.isValidName(l.account)) return error.InvalidName;
            const kept: ?[]const u8 = l.store.get(
                l.io,
                arena,
                l.service,
                l.account,
            ) catch |err| kept: {
                _ = try passing(err);
                if (!l.allow_file) return error.NoKeychain;
                break :kept null;
            };
            if (kept) |bytes| if (try Record.decode(arena, bytes)) |record|
                return .{ .record = record, .place = .store };
            if (!l.allow_file) return null;
            const store: files.Store = try .open(l.io, l.dir, file_dir);
            defer store.close(l.io);
            const bytes = try store.read(l.io, arena, l.account, .limited(max_response)) orelse
                return null;
            const record = try Record.decode(arena, bytes) orelse return null;
            return .{ .record = record, .place = .file };
        }

        fn save(l: *Self, arena: Allocator, place: Place, record: Record) !void {
            const whole = try record.encode(arena);
            if (place == .file) {
                const store: files.Store = try .open(l.io, l.dir, file_dir);
                defer store.close(l.io);
                return store.write(l.io, l.account, whole);
            }
            if (try l.keep(arena, whole)) return;
            // Windows keeps 2560 bytes, and macOS's `security` reads lines of 4096: the
            // refresh token alone is enough to go on with.
            var short = record;
            short.access = null;
            if (record.refresh != null and try l.keep(arena, try short.encode(arena))) return;
            return error.KeychainFailed;
        }

        /// Whether the store holds `bytes` now, whole.
        fn keep(l: *Self, arena: Allocator, bytes: []const u8) !bool {
            l.store.set(l.io, arena, l.service, l.account, bytes) catch |err| return passing(err);
            const back = l.store.get(l.io, arena, l.service, l.account) catch |err|
                return passing(err);
            return std.mem.eql(u8, back orelse "", bytes);
        }

        fn erase(l: *Self, arena: Allocator, place: Place) !void {
            if (place == .store) {
                _ = try l.store.delete(l.io, arena, l.service, l.account);
                return;
            }
            // Not asked for, not looked at.
            if (!l.allow_file) return;
            const store: files.Store = try .open(l.io, l.dir, file_dir);
            defer store.close(l.io);
            store.delete(l.io, l.account) catch |err| if (err != error.FileNotFound) return err;
        }

        /// Waits for a turn at the tokens. error.LoginBusy when another process keeps them
        /// too long.
        fn acquire(l: *Self, arena: Allocator) !files.Lock {
            if (!files.Store.isValidName(l.account)) return error.InvalidName;
            const name = try std.fmt.allocPrint(arena, "login-{s}.lock", .{l.account});
            const step_ms = 100;
            for (0..lock_timeout_seconds * 1000 / step_ms) |_| {
                return files.Lock.acquire(l.io, l.dir, name) catch |err| switch (err) {
                    error.Locked => {
                        try l.io.sleep(.fromMilliseconds(step_ms), .awake);
                        continue;
                    },
                    else => |e| return e,
                };
            }
            return error.LoginBusy;
        }

        fn now(l: *const Self) i64 {
            return Io.Timestamp.now(l.io, .real).toSeconds();
        }
    };
}

fn dropResult(_: void, _: std.http.Client.FetchResult) void {}

/// Where the browser comes back to.
pub fn redirectUri(arena: Allocator, listener: *const Io.net.Server) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{
        listener.socket.address.getPort(), callback_path,
    });
}

/// `err`, as a caller of either login is told it. Internal: `sys.mcp`'s login uses it.
pub fn unreachableOr(err: anyerror) error{ ProviderUnreachable, OutOfMemory, Canceled } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.ProviderUnreachable,
    };
}

/// Whether secrets may go to `url`: over https, or no further than this machine
/// (RFC 8252 section 8.3).
fn isSafeEndpoint(url: []const u8) bool {
    if (!isVisible(url)) return false;
    const uri = std.Uri.parse(url) catch return false;
    if (uri.user != null or uri.password != null or uri.fragment != null) return false;
    const host = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |text| text,
    };
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    for ([_][]const u8{ "127.0.0.1", "[::1]", "localhost" }) |loopback|
        if (std.ascii.eqlIgnoreCase(host, loopback)) return true;
    return false;
}

/// Some characters, all ASCII, and none a space or a control.
fn isVisible(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isGraphical(c)) return false;
    return text.len > 0;
}

/// Whether a browser opened here would be in front of the user.
fn hasBrowser(environ: *const std.process.Environ.Map, os: std.Target.Os.Tag) bool {
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_TTY" }) |name|
        if (isSet(environ, name)) return false;
    if (os == .windows or os == .macos) return true;
    for ([_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY", "BROWSER" }) |name|
        if (isSet(environ, name)) return true;
    return false;
}

fn isSet(environ: *const std.process.Environ.Map, name: []const u8) bool {
    return if (environ.get(name)) |value| value.len > 0 else false;
}

/// What is kept of a login, as a form's text: no quotes or line breaks, which macOS's
/// keychain does not take.
const Record = struct {
    access: ?[]const u8 = null,
    refresh: ?[]const u8 = null,
    expires_at: ?i64 = null,

    /// Kept while a login is under way.
    const none = "none=1";

    /// `old_refresh` goes on when the provider gave no other (RFC 6749 section 6).
    fn of(token: oauth.Token, old_refresh: ?[]const u8) Record {
        return .{
            .access = token.access_token,
            .refresh = token.refresh_token orelse old_refresh,
            .expires_at = token.expires_at,
        };
    }

    fn encode(r: Record, arena: Allocator) Allocator.Error![]const u8 {
        var params: std.ArrayList(oauth.Param) = .empty;
        if (r.access) |a| try params.append(arena, .{ .name = "access", .value = a });
        if (r.refresh) |t| try params.append(arena, .{ .name = "refresh", .value = t });
        if (r.expires_at) |at| try params.append(arena, .{
            .name = "expires_at",
            .value = try std.fmt.allocPrint(arena, "{d}", .{at}),
        });
        var out: Io.Writer.Allocating = .init(arena);
        oauth.writeForm(&out.writer, params.items) catch return error.OutOfMemory;
        return out.written();
    }

    /// Null for what holds no login.
    fn decode(arena: Allocator, text: []const u8) Allocator.Error!?Record {
        var r: Record = .{
            .access = try formValue(arena, text, "access"),
            .refresh = try formValue(arena, text, "refresh"),
        };
        if (try formValue(arena, text, "expires_at")) |v|
            r.expires_at = std.fmt.parseInt(i64, v, 10) catch return null;
        if (r.access) |a| if (!isVisible(a)) return null;
        return if (r.access == null and r.refresh == null) null else r;
    }

    fn usable(r: Record, now: i64, early: i64, rejected: ?[]const u8) ?[]const u8 {
        const token = r.access orelse return null;
        if (r.expires_at) |at| if (now +| early >= at) return null;
        if (rejected) |bad| if (secure.eql(bad, token)) return null;
        return token;
    }
};

/// The value of `name` in a form or query, decoded; null without it.
pub fn formValue(arena: Allocator, text: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    var pairs = std.mem.splitScalar(u8, text, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        const value = try arena.dupe(u8, pair[eq + 1 ..]);
        std.mem.replaceScalar(u8, value, '+', ' ');
        return std.Uri.percentDecodeInPlace(value);
    }
    return null;
}

// -- The browser's way back --------------------------------------------------------------

const callback_path = "/callback";
const max_code = 4096;

/// The loopback server that the provider sends the browser back to.
const Callback = struct {
    io: Io,
    state: []const u8,
    issuer: ?[]const u8,
    may_omit_issuer: bool,
    claimed: std.atomic.Value(bool) = .init(false),
    connections: std.atomic.Value(u32) = .init(0),
    done: Io.Event = .unset,
    /// Set before `done`.
    answer: union(enum) { code: usize, failed: oauth.ErrorCode, no_browser } = undefined,
    code: [max_code]u8 = undefined,

    /// Browsers open connections ahead and leave them idle, so each has its own task, and
    /// they do not hold the others up.
    fn serve(c: *Callback, listener: *Io.net.Server) void {
        var group: Io.Group = .init;
        defer group.cancel(c.io);
        while (true) {
            const stream = listener.accept(c.io) catch |err| {
                if (err == error.Canceled) return;
                c.io.sleep(.fromMilliseconds(100), .awake) catch return;
                continue;
            };
            if (c.connections.fetchAdd(1, .monotonic) < 32) {
                if (group.concurrent(c.io, converse, .{ c, stream })) |_| continue else |_| {}
            }
            _ = c.connections.fetchSub(1, .monotonic);
            stream.close(c.io);
        }
    }

    fn converse(c: *Callback, stream: Io.net.Stream) void {
        defer _ = c.connections.fetchSub(1, .monotonic);
        defer stream.close(c.io);
        withTimeout(c.io, .fromSeconds(10), respond, .{ c, stream }, {}, dropNothing) catch {};
    }

    fn dropNothing(_: void, _: void) void {}

    fn respond(c: *Callback, stream: Io.net.Stream) anyerror!void {
        var in: [max_code * 4]u8 = undefined;
        defer secure.wipe(&in);
        var out: [2048]u8 = undefined;
        var reader = stream.reader(c.io, &in);
        var writer = stream.writer(c.io, &out);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        var query: [max_code * 4]u8 = undefined;
        defer secure.wipe(&query);
        const returned = if (request.head.method == .GET)
            parseReturn(&query, request.head.target, c.state, c.issuer, c.may_omit_issuer)
        else
            null;
        // Neither a wrong `state` nor a stray request ends the wait: any page could make the
        // browser send one.
        const mine = returned != null and !c.claimed.swap(true, .acq_rel);
        defer if (mine) c.done.set(c.io);
        if (mine) switch (returned.?) {
            .code => |code| {
                @memcpy(c.code[0..code.len], code);
                c.answer = .{ .code = code.len };
            },
            .failed => |code| c.answer = .{ .failed = code },
        };
        const body = if (returned) |r| switch (r) {
            .code => page("Signed in", "You can close this tab and go back to the terminal."),
            .failed => page("Not signed in", "The terminal says why. You can close this tab."),
        } else page("Not found", "This page is part of signing in from a terminal.");
        try request.respond(body, .{
            .status = if (returned == null) .not_found else .ok,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
                .{ .name = "referrer-policy", .value = "no-referrer" },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{
                    .name = "content-security-policy",
                    .value = "default-src 'none'; frame-ancestors 'none'",
                },
            },
        });
        try stream.shutdown(c.io, .send);
    }

    /// Nothing of the request is in it.
    fn page(comptime title: []const u8, comptime text: []const u8) []const u8 {
        return "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>" ++ title ++
            "</title><h1>" ++ title ++ "</h1><p>" ++ text ++ "</p></html>\n";
    }

    fn openBrowser(c: *Callback, opener: Opener, url: []const u8, may_give_up: bool) void {
        opener.open(opener.context, c.io, url) catch |err| {
            // The user has the URL, and may open it themselves, unless there is another way.
            if (err == error.Canceled or !may_give_up) return;
            if (c.claimed.swap(true, .acq_rel)) return;
            c.answer = .no_browser;
            c.done.set(c.io);
        };
    }
};

pub const Return = union(enum) { code: []const u8, failed: oauth.ErrorCode };

/// What the provider sent the browser back with, decoded into `buffer`, which holds as much
/// as `target`; null when that is not its answer to the request that `state` was made for.
pub fn parseReturn(
    buffer: []u8,
    target: []const u8,
    state: []const u8,
    issuer: ?[]const u8,
    may_omit_issuer: bool,
) ?Return {
    const prefix = callback_path ++ "?";
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    const sent = target[prefix.len..];
    if (sent.len > buffer.len) return null;
    const names = [_][]const u8{ "state", "code", "error", "iss" };
    // Two of one name could be read differently by whoever looked before (RFC 6749
    // section 3.1).
    for (names) |name| {
        var count: usize = 0;
        var pairs = std.mem.splitScalar(u8, sent, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            count += @intFromBool(std.mem.eql(u8, pair[0..eq], name));
        }
        if (count > 1) return null;
    }
    // Decoded, they take no more room than they had.
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    return parseValues(fixed.allocator(), sent, state, issuer, may_omit_issuer) catch null;
}

fn parseValues(
    arena: Allocator,
    query: []const u8,
    state: []const u8,
    issuer: ?[]const u8,
    may_omit_issuer: bool,
) Allocator.Error!?Return {
    const returned = try formValue(arena, query, "state") orelse return null;
    oauth.checkState(state, returned) catch return null;
    // Another provider's answer to this request: a mix-up attack (RFC 9207 section 2.4).
    if (issuer) |expected| {
        const got = try formValue(arena, query, "iss");
        const is_theirs = if (got) |g| std.mem.eql(u8, expected, g) else may_omit_issuer;
        if (!is_theirs) return .{ .failed = .other };
    }
    if (try formValue(arena, query, "error")) |code|
        return .{ .failed = (oauth.ErrorResponse{ .code = code }).kind() };
    const code = try formValue(arena, query, "code") orelse return .{ .failed = .other };
    if (code.len == 0 or code.len > max_code) return .{ .failed = .other };
    for (code) |c| if (!std.ascii.isPrint(c)) return .{ .failed = .other };
    return .{ .code = code };
}

// -- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// A store in memory, with the calls of `cfg.keychain.Keychain`.
const TestStore = struct {
    kept: *Kept,

    const Kept = struct {
        lock: Io.Mutex = .init,
        bytes: [8192]u8 = undefined,
        len: ?usize = null,
        works: bool = true,
        /// Longer secrets are cut, silently, as `security -i` does.
        max: usize = 8192,

        fn text(k: *Kept) ?[]const u8 {
            return if (k.len) |len| k.bytes[0..len] else null;
        }
    };

    const Error = error{ KeychainFailed, OutOfMemory, Canceled };

    pub fn get(
        s: TestStore,
        io: Io,
        arena: Allocator,
        _: []const u8,
        _: []const u8,
    ) Error!?[]const u8 {
        try s.kept.lock.lock(io);
        defer s.kept.lock.unlock(io);
        // As `secret-tool` without a service to talk to: nothing found.
        if (!s.kept.works) return null;
        return if (s.kept.text()) |bytes| try arena.dupe(u8, bytes) else null;
    }

    pub fn set(
        s: TestStore,
        io: Io,
        _: Allocator,
        _: []const u8,
        _: []const u8,
        secret: []const u8,
    ) Error!void {
        try s.kept.lock.lock(io);
        defer s.kept.lock.unlock(io);
        if (!s.kept.works) return error.KeychainFailed;
        const len = @min(secret.len, s.kept.max);
        @memcpy(s.kept.bytes[0..len], secret[0..len]);
        s.kept.len = len;
    }

    pub fn delete(s: TestStore, io: Io, _: Allocator, _: []const u8, _: []const u8) Error!bool {
        try s.kept.lock.lock(io);
        defer s.kept.lock.unlock(io);
        if (!s.kept.works) return error.KeychainFailed;
        defer s.kept.len = null;
        return s.kept.len != null;
    }
};

/// A provider on the loopback, and the browser that visits it.
const TestProvider = struct {
    listener: Io.net.Server,
    lock: Io.Mutex = .init,
    /// The challenge and state of the authorization under way.
    challenge: [oauth.challenge_len]u8 = undefined,
    /// The refresh token good for one use: `refresh-<serial>`.
    serial: u32 = 0,
    refreshes: u32 = 0,
    device_polls: u32 = 0,
    revoked: u32 = 0,
    // What it does.
    expires_in: u32 = 3600,
    deny: bool = false,
    broken: bool = false,
    redirects: bool = false,
    pad: usize = 0,
    /// What every request must have in its authorization or its form.
    wants: ?[]const []const u8 = null,
    satisfied: u32 = 0,
    visits: enum { back, strays_first, never, fails } = .back,

    fn serve(p: *TestProvider) void {
        var group: Io.Group = .init;
        defer group.cancel(testing.io);
        while (true) {
            const stream = p.listener.accept(testing.io) catch return;
            group.concurrent(testing.io, converse, .{ p, stream }) catch stream.close(testing.io);
        }
    }

    fn converse(p: *TestProvider, stream: Io.net.Stream) void {
        defer stream.close(testing.io);
        var in: [16384]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(testing.io, &in);
        var writer = stream.writer(testing.io, &out);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var request = server.receiveHead() catch return;
            p.answer(&request) catch return;
        }
    }

    fn answer(p: *TestProvider, request: *std.http.Server.Request) !void {
        var target_buffer: [64]u8 = undefined;
        const target = try std.fmt.bufPrint(&target_buffer, "{s}", .{request.head.target});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var it = request.iterateHeaders();
        const authorization = while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) break try arena.dupe(u8, h.value);
        } else "none";
        var body_buffer: [1024]u8 = undefined;
        const body = request.readerExpectNone(&body_buffer);
        const form = try body.allocRemaining(arena, .limited(16384));
        try p.lock.lock(testing.io);
        defer p.lock.unlock(testing.io);
        if (p.wants) |wanted| {
            const sent = try std.fmt.allocPrint(arena, "{s} {s}", .{ authorization, form });
            for (wanted) |text| try testing.expect(std.mem.indexOf(u8, sent, text) != null);
            p.satisfied += 1;
        }
        var status: std.http.Status = .ok;
        if (p.redirects) return request.respond("", .{
            .status = .temporary_redirect,
            .extra_headers = &.{.{ .name = "location", .value = "/token" }},
        });
        const text = if (p.broken) broken: {
            status = .bad_gateway;
            break :broken "<html>secret-body</html>";
        } else if (std.mem.eql(u8, target, "/revoke")) revoked: {
            const token = (try formValue(arena, form, "token")).?;
            if (std.mem.startsWith(u8, token, "refresh-")) p.revoked += 1;
            break :revoked "";
        } else if (std.mem.eql(u8, target, "/device"))
            "{\"device_code\":\"dc\",\"user_code\":\"WDJB-MJHT\",\"interval\":1," ++
                "\"verification_uri\":\"https://example.com/device\",\"expires_in\":60}"
        else token: {
            const grant = (try formValue(arena, form, "grant_type")).?;
            const refusal: ?[]const u8 = if (std.mem.eql(u8, grant, "authorization_code")) code: {
                const verifier = (try formValue(arena, form, "code_verifier")).?;
                const good = std.mem.eql(u8, &oauth.challengeS256(verifier), &p.challenge) and
                    std.mem.eql(u8, (try formValue(arena, form, "code")).?, "good code+&");
                break :code if (good) null else "invalid_grant";
            } else if (std.mem.eql(u8, grant, "refresh_token")) refresh: {
                p.refreshes += 1;
                const expected = try std.fmt.allocPrint(arena, "refresh-{d}", .{p.serial});
                const given = (try formValue(arena, form, "refresh_token")).?;
                break :refresh if (std.mem.eql(u8, expected, given)) null else "invalid_grant";
            } else device: {
                p.device_polls += 1;
                if (p.deny) break :device "access_denied";
                break :device if (p.device_polls == 1) "authorization_pending" else null;
            };
            if (refusal) |code| {
                status = .bad_request;
                break :token try std.fmt.allocPrint(arena, "{{\"error\":\"{s}\"}}", .{code});
            }
            p.serial += 1;
            const pad = try arena.alloc(u8, p.pad);
            @memset(pad, 'x');
            break :token try std.fmt.allocPrint(
                arena,
                "{{\"access_token\":\"access-{d}{s}\",\"token_type\":\"bearer\"," ++
                    "\"expires_in\":{d},\"refresh_token\":\"refresh-{d}\"}}",
                .{ p.serial, pad, p.expires_in, p.serial },
            );
        };
        try request.respond(text, .{ .status = status });
    }

    /// The browser: what the user's visit to `url` leads to.
    fn visit(context: ?*anyopaque, io: Io, url: []const u8) anyerror!void {
        const p: *TestProvider = @ptrCast(@alignCast(context));
        switch (p.visits) {
            .back, .strays_first => {},
            .never => return,
            .fails => return error.OpenFailed,
        }
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const query = url[std.mem.indexOfScalar(u8, url, '?').? + 1 ..];
        const state = (try formValue(arena, query, "state")).?;
        const redirect = (try formValue(arena, query, "redirect_uri")).?;
        const method = try formValue(arena, query, "code_challenge_method");
        try testing.expectEqualStrings("S256", method.?);
        p.challenge = (try formValue(arena, query, "code_challenge")).?[0..oauth.challenge_len].*;
        const port = try std.fmt.parseInt(u16, redirect["http://127.0.0.1:".len..][0..5], 10);
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const idle = try address.connect(io, .{ .mode = .stream });
        defer idle.close(io);
        if (p.visits == .strays_first) {
            try fetch(io, address, "/favicon.ico", "404");
            try fetch(io, address, "/callback?code=evil&state=guess", "404");
            try fetch(io, address, try std.fmt.allocPrint(
                arena,
                "/callback?code=evil&code=good&state={s}",
                .{state},
            ), "404");
        }
        const back = if (p.deny) "error=access_denied" else "code=good%20code%2B%26";
        const target = try std.fmt.allocPrint(arena, "/callback?{s}&state={s}", .{ back, state });
        try fetch(io, address, target, "200");
    }

    fn fetch(io: Io, address: Io.net.IpAddress, target: []const u8, status: []const u8) !void {
        const stream = try address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        try writer.interface.print("GET {s} HTTP/1.1\r\nHost: x\r\n\r\n", .{target});
        try writer.interface.flush();
        var reader_buffer: [2048]u8 = undefined;
        var reader = stream.reader(io, &reader_buffer);
        const page = try reader.interface.allocRemaining(testing.allocator, .limited(4096));
        defer testing.allocator.free(page);
        try testing.expectEqualStrings(status, page["HTTP/1.1 ".len..][0..3]);
        // The page repeats nothing it was sent.
        for ([_][]const u8{ "evil", "good", "state" }) |word|
            try testing.expectEqual(null, std.mem.indexOf(u8, page, word));
    }
};

const TestUi = struct {
    urls: u32 = 0,
    codes: u32 = 0,

    fn showUrl(ui: *TestUi, url: []const u8) !void {
        try testing.expect(std.mem.indexOf(u8, url, "/authorize?response_type=code") != null);
        ui.urls += 1;
    }

    fn showCode(ui: *TestUi, uri: []const u8, code: []const u8) !void {
        try testing.expectEqualStrings("https://example.com/device", uri);
        try testing.expectEqualStrings("WDJB-MJHT", code);
        ui.codes += 1;
    }
};

const Fixture = struct {
    provider: TestProvider,
    serving: Io.Future(void),
    client: std.http.Client,
    environ: std.process.Environ.Map,
    tmp: testing.TmpDir,
    kept: TestStore.Kept = .{},
    urls: [4][64]u8 = undefined,

    fn start(f: *Fixture) !Login(TestStore) {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        f.* = .{
            .provider = .{ .listener = try address.listen(testing.io, .{}) },
            .serving = undefined,
            .client = .{ .allocator = testing.allocator, .io = testing.io },
            .environ = .init(testing.allocator),
            .tmp = testing.tmpDir(.{ .iterate = true }),
        };
        f.serving = try testing.io.concurrent(TestProvider.serve, .{&f.provider});
        const port = f.provider.listener.socket.address.getPort();
        var urls: [4][]const u8 = undefined;
        for (&urls, &f.urls, [_][]const u8{ "authorize", "token", "device", "revoke" }) |*u, *b, n|
            u.* = try std.fmt.bufPrint(b, "http://127.0.0.1:{d}/{s}", .{ port, n });
        return .{
            .io = testing.io,
            .client = &f.client,
            .environ = &f.environ,
            .provider = .{
                .client_id = "app",
                .authorize_url = urls[0],
                .token_url = urls[1],
                .device_url = urls[2],
                .revoke_url = urls[3],
            },
            .store = .{ .kept = &f.kept },
            .service = "app",
            .dir = f.tmp.dir,
            .opener = .{ .context = &f.provider, .open = TestProvider.visit },
        };
    }

    fn stop(f: *Fixture) void {
        f.client.deinit();
        f.serving.cancel(testing.io);
        f.provider.listener.deinit(testing.io);
        f.environ.deinit();
        f.tmp.cleanup();
    }
};

fn expectToken(expected: []const u8, token: []const u8) !void {
    defer testing.allocator.free(token);
    try testing.expectEqualStrings(expected, token);
}

test "in the browser: logged in, renewed, and out" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    try testing.expectError(error.NotLoggedIn, l.accessToken(testing.allocator));
    try testing.expectEqual(.not_logged_in, try l.logout());

    f.provider.visits = .strays_first;
    try l.login(.browser, &ui);
    try testing.expectEqual(TestUi{ .urls = 1 }, ui);
    try expectToken("access-1", try l.accessToken(testing.allocator));
    try testing.expectEqual(0, f.provider.refreshes);

    // Refused by the service, or about to expire: renewed, and the new one kept.
    f.provider.expires_in = leeway - 1;
    try expectToken("access-2", try l.accessTokenAfter(testing.allocator, "access-1"));
    f.provider.expires_in = 3600;
    try expectToken("access-3", try l.accessToken(testing.allocator));
    try expectToken("access-3", try l.accessToken(testing.allocator));
    try testing.expectEqual(2, f.provider.refreshes);

    // The provider is away: a token still good does; one refused does not.
    f.provider.broken = true;
    const refused_token = l.accessTokenAfter(testing.allocator, "access-3");
    try testing.expectError(error.ProviderUnreachable, refused_token);
    try testing.expectEqual(.not_revoked, try l.logout());
    try testing.expectEqual(null, f.kept.text());
    f.provider.broken = false;

    try l.login(.browser, &ui);
    try testing.expectEqual(.done, try l.logout());
    try testing.expectEqual(1, f.provider.revoked);
    try testing.expectError(error.NotLoggedIn, l.accessToken(testing.allocator));
    // No lock, no file: nothing left behind.
    var entries = f.tmp.dir.iterate();
    try testing.expectEqual(null, try entries.next(testing.io));
}

test "a client secret and a resource go to each endpoint" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    l.provider.resource = "https://api.example/mcp";
    l.provider.client_secret = "a:b c";
    const resource = "&resource=https%3A%2F%2Fapi.example%2Fmcp";
    for ([_][]const []const u8{
        &.{ "none ", resource, "&client_secret=a%3Ab%20c", "client_id=app" },
        // app:a%3Ab%20c
        &.{ "Basic YXBwOmElM0FiJTIwYw== ", resource, "client_id=app" },
    }) |wants| {
        f.provider.wants = wants;
        for ([_]Method{ .browser, .device }) |method| {
            f.provider.satisfied = 0;
            f.provider.expires_in = 1;
            try l.login(method, &ui);
            testing.allocator.free(try l.accessToken(testing.allocator));
            try testing.expectEqual(.done, try l.logout());
            // The code or the device, the token, its renewal, and its end.
            const least: u32 = if (method == .browser) 3 else 4;
            try testing.expect(f.provider.satisfied >= least);
        }
        l.provider.secret_in = .header;
    }
}

test "a refresh token the provider no longer takes ends the login" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    f.provider.expires_in = 1;
    try l.login(.browser, &ui);
    f.provider.serial += 1; // spent elsewhere
    try testing.expectError(error.LoginExpired, l.accessToken(testing.allocator));
    try testing.expectError(error.NotLoggedIn, l.accessToken(testing.allocator));
}

test "many at once renew once" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    f.provider.expires_in = 1;
    try l.login(.browser, &ui);
    f.provider.expires_in = 3600;
    const Many = struct {
        fn get(login: Login(TestStore)) anyerror![]const u8 {
            var own = login;
            var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
            defer client.deinit();
            own.client = &client;
            return own.accessToken(testing.allocator);
        }
    };
    var futures: [6]Io.Future(anyerror![]const u8) = undefined;
    for (&futures) |*future| future.* = try testing.io.concurrent(Many.get, .{l});
    var failed: ?anyerror = null;
    for (&futures) |*future| {
        if (future.await(testing.io)) |token| {
            expectToken("access-2", token) catch |err| {
                failed = err;
            };
        } else |err| failed = err;
    }
    if (failed) |err| return err;
    try testing.expectEqual(1, f.provider.refreshes);
}

test "with a code: over SSH, when the browser does not open, and when asked" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    try f.environ.put("DISPLAY", ":0");
    try f.environ.put("SSH_CONNECTION", "1.2.3.4 5 6.7.8.9 22");
    try l.login(.auto, &ui);
    try testing.expectEqual(TestUi{ .codes = 1 }, ui);
    try testing.expectEqual(2, f.provider.device_polls); // the first said to wait
    try expectToken("access-1", try l.accessToken(testing.allocator));

    try testing.expect(f.environ.swapRemove("SSH_CONNECTION"));
    f.provider.visits = .fails;
    try l.login(.auto, &ui);
    try testing.expectEqual(TestUi{ .urls = 1, .codes = 2 }, ui);

    f.provider.deny = true;
    try testing.expectError(error.LoginDenied, l.login(.device, &ui));
    // The earlier login is as it was.
    try expectToken("access-2", try l.accessToken(testing.allocator));
    l.provider.device_url = null;
    try testing.expectError(error.NoDeviceLogin, l.login(.device, &ui));
}

test "a login refused, or never finished, leaves nothing" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    f.provider.deny = true;
    try testing.expectError(error.LoginDenied, l.login(.browser, &ui));
    try testing.expectEqual(.access_denied, l.failure.?);
    try testing.expectEqual(null, f.kept.text());
    f.provider.visits = .never;
    l.timeout = .fromMilliseconds(50);
    try testing.expectError(error.LoginTimedOut, l.login(.browser, &ui));
    try testing.expectEqual(null, f.kept.text());
    // What goes to an endpoint goes nowhere else.
    f.provider = .{ .listener = f.provider.listener, .redirects = true };
    l.timeout = .fromSeconds(60);
    try testing.expectError(error.ProviderUnreachable, l.login(.browser, &ui));
    try testing.expectEqual(0, f.provider.serial);
    l.timeout = .fromMilliseconds(50);
    // Without a code to offer, a browser that does not open leaves the URL to visit.
    f.provider.visits = .fails;
    try testing.expectError(error.LoginTimedOut, l.login(.browser, &ui));
}

test "no keychain: refused before the browser opens, or a file, if the program chose it" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    f.kept.works = false;
    try testing.expectError(error.NoKeychain, l.login(.browser, &ui));
    try testing.expectEqual(TestUi{}, ui);
    l.allow_file = true;
    try l.login(.browser, &ui);
    try expectToken("access-1", try l.accessToken(testing.allocator));
    // `files.Store`'s own tests see to its mode.
    _ = try f.tmp.dir.statFile(testing.io, "login/default", .{});
    // Once there is a keychain, the next login moves there.
    f.kept.works = true;
    try l.login(.browser, &ui);
    try testing.expectError(
        error.FileNotFound,
        f.tmp.dir.statFile(testing.io, "login/default", .{}),
    );
    try testing.expectEqual(.done, try l.logout());
    try testing.expectError(error.NotLoggedIn, l.accessToken(testing.allocator));
}

test "a keychain that cuts long secrets keeps the refresh token" {
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    f.kept.max = 2560;
    f.provider.pad = 4000;
    try l.login(.browser, &ui);
    try testing.expectEqualStrings("refresh=refresh-1&expires_at=", f.kept.text().?[0..29]);
    const token = try l.accessToken(testing.allocator);
    defer testing.allocator.free(token);
    try testing.expectStringStartsWith(token, "access-2xxx");
}

test "endpoints: https, or the loopback" {
    for ([_][]const u8{
        "https://auth.example.com/token?x=1", "http://127.0.0.1:80/t", "http://[::1]:1/t",
        "HTTP://LOCALHOST/t",
    }) |url| try testing.expect(isSafeEndpoint(url));
    for ([_][]const u8{
        "http://auth.example.com/token", "http://127.0.0.1.example.com/",
        "http://127.0.0.1@example.com/", "https://user@example.com/",
        "https://example.com/#x",        "ftp://127.0.0.1/",
        "https://example.com/\r\nX: y",  "",
        "https:///token",
    }) |url| try testing.expect(!isSafeEndpoint(url));
    var f: Fixture = undefined;
    var l = try f.start();
    defer f.stop();
    var ui: TestUi = .{};
    l.provider.revoke_url = "http://example.com/revoke";
    try testing.expectError(error.InsecureEndpoint, l.login(.browser, &ui));
    try testing.expectError(error.InsecureEndpoint, l.logout());
}

test parseReturn {
    var buffer: [256]u8 = undefined;
    const target = "/callback?iss=https%3A%2F%2Fa&code=c&state=s";
    const good = parseReturn(&buffer, target, "s", "https://a", false);
    try testing.expectEqualStrings("c", good.?.code);
    for ([_]struct { []const u8, ?[]const u8, ?oauth.ErrorCode }{
        .{ "/callback?code=c", null, null },
        .{ "/callback?code=c&state=", null, null },
        .{ "/callback?code=c&state=t", null, null },
        .{ "/callback?code=c&state=s&state=s", null, null },
        .{ "/callbackx?code=c&state=s", null, null },
        .{ "/callback?state=s", null, .other },
        .{ "/callback?code=a%0Ab&state=s", null, .other },
        .{ "/callback?code=c&state=s", "https://a", .other },
        .{ "/callback?code=c&state=s&iss=https://b", "https://a", .other },
        // What a value decodes to is no more of the query.
        .{ "/callback?iss=x%26code%3Dc&state=s", null, .other },
        .{ "/callback?error=access_denied&code=c&state=s", null, .access_denied },
    }) |case| {
        const got = parseReturn(&buffer, case[0], "s", case[1], false);
        if (case[2]) |code| {
            try testing.expectEqual(code, got.?.failed);
        } else try testing.expectEqual(null, got);
    }
    // An issuer that may be left out, but not be another.
    const without = parseReturn(&buffer, "/callback?code=c&state=s", "s", "https://a", true);
    try testing.expectEqualStrings("c", without.?.code);
    const other = parseReturn(&buffer, "/callback?code=c&state=s&iss=b", "s", "https://a", true);
    try testing.expectEqual(.other, other.?.failed);
}

test "what is kept reads back, whatever the token holds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const record: Record = .{ .access = "a&refresh=b%\"+/=", .refresh = "r s", .expires_at = -3 };
    const bytes = try record.encode(arena.allocator());
    try testing.expectEqual(null, std.mem.indexOfAny(u8, bytes, "\"\\\n "));
    try testing.expectEqualDeep(record, (try Record.decode(arena.allocator(), bytes)).?);
    for ([_][]const u8{ "", Record.none, "access=a%0Ab", "access=a&expires_at=x" }) |bad|
        try testing.expectEqual(null, try Record.decode(arena.allocator(), bad));
}

test hasBrowser {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expect(!hasBrowser(&environ, .linux));
    try testing.expect(hasBrowser(&environ, .macos));
    try environ.put("WAYLAND_DISPLAY", "wayland-0");
    try testing.expect(hasBrowser(&environ, .linux));
    try environ.put("SSH_TTY", "/dev/pts/1");
    try testing.expect(!hasBrowser(&environ, .linux));
    try testing.expect(!hasBrowser(&environ, .windows));
}
