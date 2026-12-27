//! A server's answer, and what an API says in one besides the document asked for: links to
//! other pages (RFC 8288), what is left of a rate limit, and why a request failed
//! (`Failure`). Its strings are in the arena the call was given.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const urls = @import("url.zig");
const redact = @import("redact.zig");
const retry = @import("../system/retry.zig");

const Response = @This();

status: http.Status,
headers: []const http.Header,
/// Decompressed. Empty for a `Client.Stream`, whose body is read from its `reader`.
body: []const u8 = "",
/// What answered, after redirects, without an `Auth.query`.
url: []const u8,
/// The server said that the answer in the client's cache is still right (304), and this is
/// it.
from_cache: bool = false,

/// The value of the first header `name`, in any case.
pub fn header(r: Response, name: []const u8) ?[]const u8 {
    return find(r.headers, name);
}

pub fn find(headers: []const http.Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

/// Whether the status is 2xx.
pub fn isSuccess(r: Response) bool {
    return r.status.class() == .success;
}

/// The body as a `T`, fields it does not know ignored; strings in it may be in `body`.
/// Nothing, as after a 204, is `{}` for `void` and null for an optional.
pub fn json(
    r: Response,
    comptime T: type,
    arena: Allocator,
) std.json.ParseError(std.json.Scanner)!T {
    if (T == void) return;
    if (@typeInfo(T) == .optional and r.body.len == 0) return null;
    return std.json.parseFromSliceLeaky(T, arena, r.body, .{ .ignore_unknown_fields = true });
}

/// The absolute URL of the link with the relation `rel` ("next", "last"), or null.
pub fn link(
    r: Response,
    arena: Allocator,
    rel: []const u8,
) (Allocator.Error || urls.ParseError)!?[]const u8 {
    for (r.headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "link")) continue;
        const target = findLink(h.value, rel) orelse continue;
        return try urls.resolve(arena, r.url, target);
    }
    return null;
}

/// The target in one `Link` header's value of the first link with the relation `rel`.
pub fn findLink(value: []const u8, rel: []const u8) ?[]const u8 {
    var links: Split = .{ .rest = value, .separator = ',' };
    next: while (links.next()) |whole| {
        if (whole.len == 0) continue;
        if (whole[0] != '<') return null;
        const end = std.mem.findScalar(u8, whole, '>') orelse return null;
        var relations: ?[]const u8 = null;
        var parts: Split = .{ .rest = whole[end + 1 ..], .separator = ';' };
        while (parts.next()) |part| {
            const name, const given = pair(part);
            // About another resource than this answer.
            if (std.ascii.eqlIgnoreCase(name, "anchor")) continue :next;
            if (relations == null and std.ascii.eqlIgnoreCase(name, "rel")) relations = given;
        }
        var names = std.mem.tokenizeAny(u8, relations orelse continue, " \t");
        while (names.next()) |name|
            if (std.ascii.eqlIgnoreCase(name, rel)) return whole[1..end];
    }
    return null;
}

/// What the first challenge of `scheme` in the `WWW-Authenticate` headers says of `name`
/// (RFC 9110, section 11.6.1), as in `Bearer realm="x", error="invalid_token"`; empty when it
/// names it without a value.
pub fn findChallenge(
    headers: []const http.Header,
    scheme: []const u8,
    name: []const u8,
) ?[]const u8 {
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) continue;
        var is_asked = false;
        var parts: Split = .{ .rest = h.value, .separator = ',' };
        while (parts.next()) |whole| {
            var part = whole;
            // A scheme is a word on its own, before the first parameter.
            const end = std.mem.findAny(u8, part, " \t=") orelse part.len;
            const after = std.mem.trimStart(u8, part[end..], " \t");
            if (part.len > 0 and !std.mem.startsWith(u8, after, "=")) {
                if (is_asked) return null;
                is_asked = std.ascii.eqlIgnoreCase(part[0..end], scheme);
                part = after;
            }
            const key, const value = pair(part);
            if (is_asked and std.ascii.eqlIgnoreCase(key, name)) return value;
        }
        if (is_asked) return null;
    }
    return null;
}

/// `name=value`, the value without its quotes (escapes in it are left as they are).
fn pair(part: []const u8) struct { []const u8, []const u8 } {
    const equals = std.mem.findScalar(u8, part, '=') orelse return .{ part, "" };
    var value = std.mem.trim(u8, part[equals + 1 ..], " \t");
    if (value.len > 0 and value[0] == '"') {
        value = value[1..];
        if (std.mem.endsWith(u8, value, "\"")) value = value[0 .. value.len - 1];
    }
    return .{ std.mem.trim(u8, part[0..equals], " \t"), value };
}

/// The parts of a header's value between separators that are not inside quotes or `<>`.
const Split = struct {
    rest: ?[]const u8,
    separator: u8,

    fn next(s: *Split) ?[]const u8 {
        const text = s.rest orelse return null;
        var quoted = false;
        var bracketed = false;
        var i: usize = 0;
        const end = while (i < text.len) : (i += 1) {
            const c = text[i];
            if (quoted) {
                if (c == '\\') i += 1;
                if (c == '"') quoted = false;
            } else if (bracketed) {
                bracketed = c != '>';
            } else if (c == '"') {
                quoted = true;
            } else if (c == '<') {
                bracketed = true;
            } else if (c == s.separator) break i;
        } else text.len;
        s.rest = if (end < text.len) text[end + 1 ..] else null;
        return std.mem.trim(u8, text[0..end], " \t");
    }
};

/// What a server says of how much it still takes. Each is null when it does not.
pub const RateLimit = struct {
    limit: ?u64 = null,
    remaining: ?u64 = null,
    /// How long until there is more.
    reset: ?Io.Duration = null,
};

/// The limit in the headers that are common: `RateLimit` (the IETF draft's, in its versions
/// 8 to 12: of several policies the one with least left), or `RateLimit-Limit`,
/// `-Remaining`, and `-Reset`, also after `X-`, or as `X-Rate-Limit-`. A reset is seconds, or
/// a time in seconds or milliseconds since 1970, compared with `now` (the `real` clock).
pub fn rateLimit(r: Response, now: Io.Timestamp) RateLimit {
    if (r.header("ratelimit")) |value| if (parseRateLimit(value)) |found| return found;
    var found: RateLimit = .{};
    for ([_][]const u8{ "ratelimit-", "x-ratelimit-", "x-rate-limit-" }) |prefix| {
        for (r.headers) |h| {
            if (!std.ascii.startsWithIgnoreCase(h.name, prefix)) continue;
            const name = h.name[prefix.len..];
            const n = leadingNumber(h.value) orelse continue;
            if (std.ascii.eqlIgnoreCase(name, "limit")) {
                found.limit = n;
            } else if (std.ascii.eqlIgnoreCase(name, "remaining")) {
                found.remaining = n;
            } else if (std.ascii.eqlIgnoreCase(name, "reset")) {
                found.reset = untilReset(n, now);
            }
        }
        if (found.remaining != null or found.reset != null) break;
    }
    return found;
}

/// One `RateLimit` header's value: `"default";r=50;t=30`, or `a` and `w` for these since the
/// draft's version 12.
pub fn parseRateLimit(value: []const u8) ?RateLimit {
    var least: ?RateLimit = null;
    var policies: Split = .{ .rest = value, .separator = ',' };
    while (policies.next()) |policy| {
        var one: RateLimit = .{};
        var parts: Split = .{ .rest = policy, .separator = ';' };
        _ = parts.next(); // its name
        while (parts.next()) |part| {
            const name, const given = pair(part);
            const n = leadingNumber(given) orelse continue;
            if (std.mem.eql(u8, name, "r") or std.mem.eql(u8, name, "a")) one.remaining = n;
            if (std.mem.eql(u8, name, "t") or std.mem.eql(u8, name, "w")) one.reset = seconds(n);
        }
        const remaining = one.remaining orelse continue;
        if (least == null or remaining < least.?.remaining.?) least = one;
    }
    return least;
}

fn untilReset(n: u64, now: Io.Timestamp) Io.Duration {
    if (n < 1_000_000_000) return seconds(n);
    const then: i96 = @as(i96, n) * if (n < 100_000_000_000)
        @as(i96, std.time.ns_per_s)
    else
        std.time.ns_per_ms;
    return .{ .nanoseconds = @max(0, then - now.nanoseconds) };
}

fn seconds(n: u64) Io.Duration {
    return .{ .nanoseconds = @as(i96, n) * std.time.ns_per_s };
}

/// The whole number `text` starts with ("59.8" is 59).
fn leadingNumber(text: []const u8) ?u64 {
    const end = for (text, 0..) |c, i| {
        if (!std.ascii.isDigit(c)) break i;
    } else text.len;
    return std.fmt.parseInt(u64, text[0..end], 10) catch null;
}

/// How long the server asks to wait: its `Retry-After`, or the reset of a rate limit of which
/// nothing is left.
pub fn retryDelay(r: Response, now: Io.Timestamp) ?Io.Duration {
    if (r.header("retry-after")) |value| if (retry.retryAfter(value, now)) |delay| return delay;
    const limit = r.rateLimit(now);
    return if (limit.remaining == 0) limit.reset else null;
}

/// Why a call failed, for a message to people (`{f}`) and for a program to act on. It holds
/// no secret of the request's: a URL's query is left out, and a credential that the server
/// repeats is replaced.
pub const Failure = struct {
    method: http.Method,
    /// Without its query.
    url: []const u8,
    /// Null when there was no answer.
    status: ?http.Status = null,
    /// What the server said, on one line and without control characters, or what went wrong
    /// here. May be empty.
    message: []const u8 = "",
    /// The error's name in the API: `code`, `status`, `type`, or `error` in the body. May be
    /// empty.
    code: []const u8 = "",
    /// The server's name for the request, which its operators ask for. May be empty.
    request_id: []const u8 = "",
    /// How long the server asks to wait.
    retry_after: ?Io.Duration = null,
    /// The whole of what the server sent, for errors with more in them. Not cleared of
    /// secrets, and not in `{f}`.
    body: []const u8 = "",
    /// The answer's, as the server sent them.
    headers: []const http.Header = &.{},

    /// `GET https://api.test/orders: 422 Unprocessable Entity: name is missing`.
    pub fn format(f: Failure, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{t} {s}", .{ f.method, f.url });
        if (f.status) |status| {
            try w.print(": {d}", .{@backingInt(status)});
            if (status.phrase()) |phrase| try w.print(" {s}", .{phrase});
        }
        if (f.message.len > 0) try w.print(": {s}", .{f.message});
        if (f.retry_after) |wait| {
            const whole = @divTrunc(wait.nanoseconds +| (std.time.ns_per_s - 1), std.time.ns_per_s);
            try w.print(" (again in {f})", .{
                Io.Duration{ .nanoseconds = whole *| std.time.ns_per_s },
            });
        }
        if (f.request_id.len > 0) try w.print(" [{s}]", .{f.request_id});
    }

    /// The failure in an answer that is not a success.
    pub fn of(
        arena: Allocator,
        method: http.Method,
        r: Response,
        secrets: []const []const u8,
        now: Io.Timestamp,
    ) Allocator.Error!Failure {
        const said = try explain(arena, r);
        const id = for ([_][]const u8{ "x-request-id", "request-id", "x-amzn-requestid" }) |name| {
            if (r.header(name)) |value| break value;
        } else "";
        return .{
            .method = method,
            .url = withoutQuery(r.url),
            .status = r.status,
            .message = try redact.line(arena, said.message, secrets, 500),
            .code = try redact.line(arena, said.code, secrets, 100),
            .request_id = try redact.line(arena, id, secrets, 100),
            .retry_after = r.retryDelay(now),
            .body = r.body,
            .headers = r.headers,
        };
    }

    pub fn dupe(f: Failure, arena: Allocator) Allocator.Error!Failure {
        var copy = f;
        for ([_]*[]const u8{
            &copy.url, &copy.message, &copy.code, &copy.request_id, &copy.body,
        }) |text| text.* = try arena.dupe(u8, text.*);
        const headers = try arena.alloc(http.Header, f.headers.len);
        for (headers, f.headers) |*to, from| to.* = .{
            .name = try arena.dupe(u8, from.name),
            .value = try arena.dupe(u8, from.value),
        };
        copy.headers = headers;
        return copy;
    }
};

pub fn withoutQuery(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '?') orelse text.len];
}

const Said = struct { message: []const u8 = "", code: []const u8 = "" };

/// The message and the code in an error's body: problem details (RFC 9457: `detail`, else
/// `title`), OAuth's `error_description`, `message`, `error` as text or as an object of
/// these, a list of `errors`, or the first line of plain text. As the server wrote them.
pub fn explain(arena: Allocator, r: Response) Allocator.Error!Said {
    const body = std.mem.trim(u8, r.body, " \t\r\n");
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const kind = r.header("content-type") orelse return .{};
        if (!std.ascii.startsWithIgnoreCase(kind, "text/plain")) return .{};
        return .{ .message = body[0 .. std.mem.findAny(u8, body, "\r\n") orelse body.len] };
    };
    return .{ .message = try messageIn(arena, value, 0), .code = codeIn(value, 0) };
}

const max_depth = 4;

fn messageIn(arena: Allocator, value: std.json.Value, depth: u8) Allocator.Error![]const u8 {
    if (depth == max_depth) return "";
    switch (value) {
        .string => |text| return text,
        .array => |list| {
            var out: std.ArrayList(u8) = .empty;
            for (list.items[0..@min(list.items.len, 5)]) |item| {
                const one = try messageIn(arena, item, depth + 1);
                if (one.len == 0) continue;
                if (out.items.len > 0) try out.appendSlice(arena, "; ");
                try out.appendSlice(arena, one);
            }
            return out.items;
        },
        .object => |object| {
            const names = [_][]const u8{
                "detail", "message", "error_description", "error_message", "error", "title", "msg",
            };
            const message = for (names) |name| {
                const found = object.get(name) orelse continue;
                const text = try messageIn(arena, found, depth + 1);
                if (text.len > 0) break text;
            } else "";
            const more = try messageIn(arena, object.get("errors") orelse .null, depth + 1);
            if (message.len == 0) return more;
            if (more.len == 0 or std.mem.eql(u8, more, message)) return message;
            return std.mem.concat(arena, u8, &.{
                std.mem.trimEnd(u8, message, "."), ": ", more,
            });
        },
        else => return "",
    }
}

fn codeIn(value: std.json.Value, depth: u8) []const u8 {
    if (depth == max_depth) return "";
    const object = switch (value) {
        .object => |object| object,
        .array => |list| return if (list.items.len > 0) codeIn(list.items[0], depth + 1) else "",
        else => return "",
    };
    for ([_][]const u8{ "code", "status", "type", "error" }) |name| {
        const found = object.get(name) orelse continue;
        switch (found) {
            .string => |text| if (text.len > 0 and !std.mem.eql(u8, text, "about:blank"))
                return text,
            .object => {
                const code = codeIn(found, depth + 1);
                if (code.len > 0) return code;
            },
            else => {},
        }
    }
    return codeIn(object.get("errors") orelse .null, depth + 1);
}

const testing = std.testing;

fn at(seconds_since: i64) Io.Timestamp {
    return .fromNanoseconds(@as(i96, seconds_since) * std.time.ns_per_s);
}

test findLink {
    const github = "<https://api.test/r?page=2>; rel=\"next\", " ++
        "<https://api.test/r?page=9>; rel=\"last\"";
    try testing.expectEqualStrings("https://api.test/r?page=2", findLink(github, "next").?);
    try testing.expectEqualStrings("https://api.test/r?page=9", findLink(github, "LAST").?);
    try testing.expectEqual(null, findLink(github, "prev"));
    for ([_][]const u8{
        "</a?x=1,2;3>;title=\"no, rel=next; \\\" here\" ; REL = next",
        "</b>, , </a?x=1,2;3>; rel=\"last next\"; rel=first",
        "</b>; rel=next; anchor=\"/other\", </a?x=1,2;3>; rel=next",
    }) |value| try testing.expectEqualStrings("/a?x=1,2;3", findLink(value, "next").?);
    for ([_][]const u8{
        "",
        "x",
        "</a",
        "</a>",
        "</a>; rel=nextpage",
        "</a>; rel=prev; rel=next",
        "a, </a>; rel=next",
        "</a>; title=\"; rel=next",
    }) |value| try testing.expectEqual(null, findLink(value, "next"));
}

test rateLimit {
    const Case = struct { []const http.Header, RateLimit };
    for ([_]Case{
        .{ &.{.{ .name = "RateLimit", .value = "\"a;r=1\";r=50;t=30, \"b\";r=7;t=60" }}, .{
            .remaining = 7,
            .reset = .fromSeconds(60),
        } },
        .{ &.{.{ .name = "ratelimit", .value = "default;a=0;w=5;pk=:cg==:" }}, .{
            .remaining = 0,
            .reset = .fromSeconds(5),
        } },
        .{ &.{
            .{ .name = "X-RateLimit-Limit", .value = "60" },
            .{ .name = "X-RateLimit-Remaining", .value = "0" },
            .{ .name = "X-RateLimit-Reset", .value = "1700000090" },
        }, .{ .limit = 60, .remaining = 0, .reset = .fromSeconds(90) } },
        .{ &.{
            .{ .name = "ratelimit-remaining", .value = "3" },
            .{ .name = "ratelimit-reset", .value = "12.5" },
        }, .{ .remaining = 3, .reset = .fromSeconds(12) } },
        .{ &.{.{ .name = "x-rate-limit-reset", .value = "1700000001000" }}, .{
            .reset = .fromSeconds(1),
        } },
        .{ &.{.{ .name = "ratelimit", .value = "x" }}, .{} },
        .{ &.{.{ .name = "x-ratelimit-reset", .value = "-1" }}, .{} },
    }) |case| {
        const r: Response = .{ .status = .ok, .headers = case[0], .url = "" };
        try testing.expectEqualDeep(case[1], r.rateLimit(at(1_700_000_000)));
    }
}

test "the message and the code of errors as APIs write them" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][3][]const u8{
        .{ // RFC 9457, section 3
            \\{"type":"https://example.com/probs/out-of-credit",
            \\ "title":"You do not have enough credit.",
            \\ "detail":"Your current balance is 30, but that costs 50.",
            \\ "instance":"/account/12345/msgs/abc","balance":30}
            ,
            "Your current balance is 30, but that costs 50.",
            "https://example.com/probs/out-of-credit",
        },
        .{ // the same, its second example
            \\{"type":"https://example.net/validation-error","title":"Your request is not valid.",
            \\ "errors":[{"detail":"must be a positive integer","pointer":"#/age"},
            \\           {"detail":"must be 'green', 'red' or 'blue'","pointer":"#/profile/color"}]}
            ,
            "Your request is not valid: must be a positive integer; " ++
                "must be 'green', 'red' or 'blue'",
            "https://example.net/validation-error",
        },
        .{
            \\{"error":"invalid_grant","error_description":"The code has expired"}
            ,
            "The code has expired",
            "invalid_grant",
        },
        .{
            \\{"error":{"message":"No such model","type":"invalid_request_error","code":null}}
            ,
            "No such model",
            "invalid_request_error",
        },
        .{
            \\{"error":{"code":404,"message":"Not here","status":"NOT_FOUND"}}
            ,
            "Not here",
            "NOT_FOUND",
        },
        .{ "{\"code\":\"not_found\",\"message\":\"gone\"}", "gone", "not_found" }, // Connect
        .{ "{\"message\":\"Failed\",\"errors\":[{\"field\":\"x\"}]}", "Failed", "" }, // GitHub
        .{ "{\"errors\":[{\"message\":\"a\"},{\"message\":\"b\"}]}", "a; b", "" }, // GraphQL
        .{ // FastAPI
            "{\"detail\":[{\"loc\":[\"q\"],\"msg\":\"field required\",\"type\":\"missing\"}]}",
            "field required",
            "",
        },
        .{ "{\"status\":404,\"error\":\"Not Found\",\"message\":\"\"}", "Not Found", "Not Found" },
        .{ // wrong types are ignored
            "{\"type\":\"about:blank\",\"title\":\"Nope\",\"detail\":7}", "Nope", "",
        },
        .{ "\"just text\"", "just text", "" },
        .{ "[]", "", "" },
        .{ "<html>", "", "" },
    }) |case| {
        const said = try explain(arena, .{
            .status = .bad_request,
            .headers = &.{.{ .name = "content-type", .value = "application/json" }},
            .body = case[0],
            .url = "",
        });
        try testing.expectEqualStrings(case[1], said.message);
        try testing.expectEqualStrings(case[2], said.code);
    }
    const text = try explain(arena, .{
        .status = .bad_request,
        .headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        .body = "broken\nmore",
        .url = "",
    });
    try testing.expectEqualStrings("broken", text.message);
}

test "a failure reads as one line, without the query or a secret" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const failure: Failure = try .of(state.allocator(), .POST, .{
        .status = .too_many_requests,
        .headers = &.{
            .{ .name = "retry-after", .value = "90" }, .{ .name = "x-request-id", .value = "r-1" },
        },
        .body = "{\"error\":\"key sk-1 is\\nbusy\"}",
        .url = "https://api.test/orders?key=sk-1",
    }, &.{"sk-1"}, at(0));
    try testing.expectFmt("POST https://api.test/orders: 429 Too Many Requests: " ++
        "key [REDACTED] is busy (again in 1m30s) [r-1]", "{f}", .{failure});
}

test findChallenge {
    const headers = [_]http.Header{
        .{ .name = "server", .value = "Bearer scope=no" },
        .{ .name = "WWW-Authenticate", .value = "Negotiate, Basic realm=\"a, Bearer scope=x\"" },
        .{ .name = "www-authenticate", .value = "Digest scope=d, bearer  Scope = \"a b\" ," ++
            "resource_metadata=\"https://a/?b=c,d\", error=insufficient_scope, Other scope=e" },
        .{ .name = "www-authenticate", .value = "Bearer scope=late, x=y" },
    };
    for ([_][2][]const u8{
        .{ "scope", "a b" },
        .{ "resource_metadata", "https://a/?b=c,d" },
        .{ "error", "insufficient_scope" },
    }) |case| try testing.expectEqualStrings(case[1], findChallenge(&headers, "Bearer", case[0]).?);
    try testing.expectEqual(null, findChallenge(&headers, "Bearer", "x"));
    const realm = findChallenge(&headers, "Basic", "realm").?;
    try testing.expectEqualStrings("a, Bearer scope=x", realm);
    try testing.expectEqual(null, findChallenge(&headers, "Negotiate", "realm"));
    try testing.expectEqual(null, findChallenge(&headers, "DPoP", "scope"));
}
