//! What an app's `--debug-http` shows: each request a `Client` sends and each answer, as
//! `curl -v` has them, with the secrets replaced: every credential of the client's wherever it
//! occurs, and what headers, query parameters, and fields of JSON and form bodies named like
//! a secret hold. Bodies are on one line, cut at `max_body`; those of streams are not shown.
//!
//! ```zig
//! if (flags.debug_http) api.trace = .to(ctx.err);
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const redact = @import("redact.zig");
const Body = @import("Body.zig");
const Response = @import("Response.zig");

const Trace = @This();

writer: *Io.Writer,
/// Behind a pointer, so that an app without a trace has none of this in it.
report: *const fn (t: Trace, arena: Allocator, event: Event, secrets: []const []const u8) void,

/// Longer bodies are cut here.
const max_body = 4096;

pub const Event = union(enum) {
    request: struct {
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?Body,
    },
    /// `body` is null for a stream.
    response: struct { head: Response, body: ?[]const u8, elapsed: Io.Duration },
    /// The error of an attempt that had no answer.
    failure: anyerror,
    retry: Io.Duration,
};

/// A trace on `writer`, which is flushed after each request and answer. What it fails to
/// write is lost; the requests go on.
pub fn to(writer: *Io.Writer) Trace {
    return .{ .writer = writer, .report = show };
}

fn show(t: Trace, arena: Allocator, event: Event, secrets: []const []const u8) void {
    t.write(arena, event, secrets) catch {};
    t.writer.flush() catch {};
}

fn write(t: Trace, arena: Allocator, event: Event, secrets: []const []const u8) !void {
    const w = t.writer;
    switch (event) {
        .request => |request| {
            try w.print("> {t} ", .{request.method});
            try writeUrl(arena, w, request.url, secrets);
            try w.writeByte('\n');
            try writeHeaders(w, "> ", request.headers, secrets);
            if (request.body) |body| {
                try writeBody(arena, w, "> ", body.content_type, body.bytes, secrets);
                if (body.pieces.len > 0) if (body.size()) |size|
                    try w.print("> [{d} bytes, read as they are sent]\n", .{size - body.bytes.len})
                else
                    try w.writeAll("> [read as it is sent]\n");
            }
        },
        .response => |response| {
            const status = response.head.status;
            try w.print("< {d} {s} ({d}ms)\n", .{
                @backingInt(status), status.phrase() orelse "", response.elapsed.toMilliseconds(),
            });
            try writeHeaders(w, "< ", response.head.headers, secrets);
            const kind = response.head.header("content-type") orelse "";
            if (response.body) |body| try writeBody(arena, w, "< ", kind, body, secrets);
        },
        .failure => |err| try w.print("* {t}\n", .{err}),
        .retry => |wait| try w.print("* again in {d}ms\n", .{wait.toMilliseconds()}),
    }
}

fn writeUrl(arena: Allocator, w: *Io.Writer, url: []const u8, secrets: []const []const u8) !void {
    const path = Response.withoutQuery(url);
    try redact.write(w, path, secrets);
    if (path.len == url.len) return;
    try w.writeByte('?');
    try writeForm(arena, w, url[path.len + 1 ..], secrets);
}

fn writeForm(arena: Allocator, w: *Io.Writer, form: []const u8, secrets: []const []const u8) !void {
    var pairs = std.mem.splitScalar(u8, form, '&');
    while (pairs.next()) |pair| {
        const end = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        try redact.write(w, pair[0..end], secrets);
        const name = std.Uri.percentDecodeInPlace(try arena.dupe(u8, pair[0..end]));
        if (end < pair.len) {
            if (redact.isSecretName(name))
                try w.writeAll("=" ++ redact.redacted)
            else
                try redact.write(w, pair[end..], secrets);
        }
        if (pairs.peek() != null) try w.writeByte('&');
    }
}

fn writeHeaders(
    w: *Io.Writer,
    prefix: []const u8,
    headers: []const http.Header,
    secrets: []const []const u8,
) !void {
    for (headers) |header| {
        try w.writeAll(prefix);
        try redact.write(w, header.name, secrets);
        try w.writeAll(": ");
        if (redact.isSecretName(header.name))
            try w.writeAll(redact.redacted)
        else
            try redact.write(w, header.value, secrets);
        try w.writeByte('\n');
    }
}

fn writeBody(
    arena: Allocator,
    w: *Io.Writer,
    prefix: []const u8,
    content_type: []const u8,
    bytes: []const u8,
    secrets: []const []const u8,
) !void {
    if (bytes.len == 0) return;
    // Read as JSON whatever it is called, so that nothing of it is missed.
    const Value = std.json.Value;
    const json: ?Value = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch null;
    try w.writeAll(prefix);
    var out: Io.Writer.Allocating = .init(arena);
    if (json) |value| {
        const shown = try redactJson(arena, value, secrets);
        try std.json.Stringify.value(shown, .{}, &out.writer);
    } else if (std.ascii.startsWithIgnoreCase(content_type, "application/x-www-form-urlencoded")) {
        try writeForm(arena, &out.writer, bytes, secrets);
    } else if (std.ascii.startsWithIgnoreCase(content_type, "text/")) {
        try redact.write(&out.writer, bytes, secrets);
    } else return w.print("[{d} bytes]\n", .{bytes.len});
    const text = try redact.line(arena, out.written(), secrets, max_body);
    try w.print("{s}\n", .{text});
}

fn redactJson(
    arena: Allocator,
    value: std.json.Value,
    secrets: []const []const u8,
) Allocator.Error!std.json.Value {
    switch (value) {
        .string => |text| {
            var out: Io.Writer.Allocating = .init(arena);
            redact.write(&out.writer, text, secrets) catch return error.OutOfMemory;
            return .{ .string = out.written() };
        },
        .array => |list| for (list.items) |*item| {
            item.* = try redactJson(arena, item.*, secrets);
        },
        .object => |object| for (object.keys(), object.values()) |name, *field| {
            // `max_tokens` is a number of them, `password: 1234` is not.
            const counts = field.* != .string and std.mem.endsWith(u8, name, "tokens");
            field.* = if (field.* != .null and redact.isSecretName(name) and !counts)
                .{ .string = redact.redacted }
            else
                try redactJson(arena, field.*, secrets);
        },
        else => {},
    }
    return value;
}

test "what is under a secret's name, and a secret anywhere, is replaced" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    var out: Io.Writer.Allocating = .init(state.allocator());
    const trace: Trace = .to(&out.writer);
    trace.report(trace, state.allocator(), .{ .request = .{
        .method = .POST,
        .url = "https://api.test/a?page=2&api%5Fkey=k1&q=s-1",
        .headers = &.{
            .{ .name = "Authorization", .value = "Bearer s-2" },
            .{ .name = "x-trace", .value = "a s-1 b" },
            .{ .name = "content-type", .value = "application/json" },
        },
        .body = .{ .content_type = "application/json", .bytes =
        \\{"max_tokens":5,"user":{"password":1234,"id":"s-1"},"token":{"a":"b"}}
        },
    } }, &.{"s-1"});
    trace.report(trace, state.allocator(), .{ .response = .{
        .head = .{ .status = .ok, .url = "", .headers = &.{
            .{ .name = "set-cookie", .value = "id=9" },
            .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
        } },
        .body = "access_token=9&n=1",
        .elapsed = .fromMilliseconds(12),
    } }, &.{"s-1"});
    trace.report(trace, state.allocator(), .{ .response = .{
        .head = .{ .status = .ok, .url = "", .headers = &.{} },
        .body = "\x00\x01",
        .elapsed = .zero,
    } }, &.{});
    trace.report(trace, state.allocator(), .{ .failure = error.Timeout }, &.{});
    try std.testing.expectEqualStrings(
        \\> POST https://api.test/a?page=2&api%5Fkey=[REDACTED]&q=[REDACTED]
        \\> Authorization: [REDACTED]
        \\> x-trace: a [REDACTED] b
        \\> content-type: application/json
        \\> {"max_tokens":5,"user":{"password":"[REDACTED]","id":"[REDACTED]"},"token":"[REDACTED]"}
        \\< 200 OK (12ms)
        \\< set-cookie: [REDACTED]
        \\< content-type: application/x-www-form-urlencoded
        \\< access_token=[REDACTED]&n=1
        \\< 200 OK (0ms)
        \\< [2 bytes]
        \\* Timeout
        \\
    , out.written());
}
