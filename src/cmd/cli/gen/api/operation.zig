//! What `operations.zig` says of an API. `runtime.zig` makes commands of it, and requests of
//! what is typed after them.
//!
//! Written by `termancy cli generate`, which refuses to replace it once it is edited: change
//! the API's description, or add commands of your own beside these.

const std = @import("std");

pub const Api = struct {
    /// The program's name.
    name: []const u8,
    /// What the variables it reads begin with: `<env>_SERVER`.
    env: []const u8,
    /// Its base URL; only a path, or empty, when the description does not say which host.
    server: []const u8 = "",
    schemes: []const Scheme = &.{},
    /// The names of schemes that must go together, each list an alternative to the others.
    security: []const []const []const u8 = &.{},
};

/// A credential, and the variable it is read from.
pub const Scheme = struct {
    name: []const u8,
    kind: enum { bearer, basic, header, query, cookie } = .bearer,
    /// The header's, query parameter's, or cookie's name.
    param: []const u8 = "",
    /// For `basic`, the user's; the password is in the one ending in `_PASSWORD`.
    env: []const u8,
};

/// How the users of an API get its tokens (OAuth 2.0, OpenID Connect), for `login.zig`. The
/// addresses are https ones; the client's secrets and the user's tokens go there.
pub const Login = struct {
    /// The program's name.
    name: []const u8,
    /// `<env>_CLIENT_ID` and `<env>_CLIENT_SECRET`.
    env: []const u8,
    /// The `Scheme` whose credential the token is.
    scheme: []const u8,
    /// Where the browser goes; empty where there is only `device_url`.
    authorize_url: []const u8 = "",
    token_url: []const u8 = "",
    /// Where a code for another device is asked for.
    device_url: []const u8 = "",
    /// OpenID Connect: whose `/.well-known/openid-configuration` has the addresses above.
    issuer: []const u8 = "",
    /// Where a program that has a secret of its own gets a token, without a user.
    machine_url: []const u8 = "",
    /// What the operations need.
    scopes: []const []const u8 = &.{},

    /// Whether users log in, and not only programs.
    pub fn hasUsers(l: *const Login) bool {
        return l.authorize_url.len + l.device_url.len + l.issuer.len > 0;
    }
};

pub const Operation = struct {
    /// The command's name.
    name: []const u8,
    summary: []const u8 = "",
    description: []const u8 = "",
    deprecated: ?[]const u8 = null,
    protocol: enum {
        http,
        /// A POST of the message as JSON (https://connectrpc.com/docs/protocol).
        connect,
        /// The answer is one message after another.
        connect_stream,
        /// The same, of a method that is called by its `google.api.http` rule.
        http_stream,
        /// Native gRPC: `grpc` says of which messages.
        grpc,
    } = .http,
    method: std.http.Method = .GET,
    /// `/pets/{petId}`; in `{+name}` a `/` stays as it is.
    path: []const u8,
    params: []const Param = &.{},
    body: ?Body = null,
    /// What the answer may be, when it is not JSON.
    accept: []const u8 = "",
    /// The answer may be a stream of server-sent events.
    events: bool = false,
    /// How the next page is asked for, for `--all`.
    page: ?Page = null,
    /// The field of the answer that holds its rows; empty when the answer is a list itself.
    items: []const u8 = "",
    /// The rows' fields to show as text; empty for all.
    columns: []const []const u8 = &.{},
    /// In place of the API's.
    server: ?[]const u8 = null,
    /// In place of the API's.
    security: ?[]const []const []const u8 = null,
    grpc: ?Grpc = null,
    /// Whether it only looks, or may be sent twice; what the method says, when neither.
    effect: enum { by_method, none, idempotent } = .by_method,
};

/// The messages of a method, by their full names, which `schema.zig` has.
pub const Grpc = struct {
    input: []const u8,
    output: []const u8,
    /// It takes any number of messages, not one.
    client_streaming: bool = false,
    /// It answers with any number.
    server_streaming: bool = false,
};

/// A flag, or for a part of the path, a positional.
pub const Param = struct {
    flag: []const u8,
    in: enum { path, query, header, cookie, body } = .query,
    /// The API's name for it.
    name: []const u8,
    /// The fields of the body it is within, outermost first.
    within: []const []const u8 = &.{},
    kind: Kind = .string,
    /// How several values are written; `one` takes one.
    many: enum { one, repeat, index, comma, space, pipe, tab } = .one,
    choices: []const []const u8 = &.{},
    help: []const u8 = "",
    required: bool = false,
    deprecated: bool = false,
};

pub const Kind = enum {
    string,
    int,
    /// An integer that is text in JSON, as protobuf has 64-bit ones.
    int_text,
    number,
    bool,
    /// Any JSON value.
    json,
    /// JSON, or else text.
    any,
    /// Text, or a file's bytes (`@path`), as base64.
    bytes,
    /// A file to send, by its path.
    file,
    /// `key=value`, for a map of texts.
    pair,
};

pub const Body = struct {
    kind: enum { json, form, multipart, raw } = .json,
    type: []const u8 = "application/json",
    required: bool = false,
    /// It has fields, so an empty one is `{}`.
    fields: bool = true,
};

pub const Page = union(enum) {
    /// A `Link` header with `rel="next"`.
    link,
    token: struct {
        /// The flag it is sent with.
        flag: []const u8,
        /// The answer's field with the next one; empty after the last page.
        next: []const u8,
    },
};

/// Flags of `runtime.zig`'s own, which no parameter may be called.
pub const reserved = [_][]const u8{
    "help", "quiet", "output", "body", "all", "server", "debug-http",
};
