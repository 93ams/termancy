//! Structured errors: one `Problem` carries a code (`E0012`), the message, a hint, a link
//! to the docs, and context as key/value pairs, and `Context.report` prints it for
//! whoever reads standard error: briefly at a terminal (`app: E0012: message`, then the
//! hint and the link), or as one JSON object under `-o json` and `-o jsonl` (`{"error":
//! message, "code": ..., "hint": ..., "docs": ..., "context": {...}}`, the keys without a
//! value left out). The problem's kind picks the exit status, as `fail` (1),
//! `usageError` (2), and `configError` (78) do.
//!
//! ```zig
//! return ctx.report(.{
//!     .code = "E0012",
//!     .message = try ctx.tr("cannot reach {0}", .{url}),
//!     .hint = "check the proxy settings",
//!     .docs = "https://example.com/errors/E0012",
//!     .context = &.{.{ "url", url }},
//! });
//! ```
//!
//! `explainCommand(&explanations)` makes `<app> explain <code>`, which prints the long
//! explanation of a code from a table the app writes at compile time, and lists the codes
//! without one.

const std = @import("std");
const Io = std.Io;
const Command = @import("Command.zig");
const Context = @import("Context.zig");
const Messages = @import("Messages.zig");
const Theme = @import("Theme.zig");
const spec = @import("spec.zig");

/// One error, with what a person or a program needs to act on it.
pub const Problem = struct {
    /// A short, stable name for the kind of error (`E0012`), for `explain` and scripts;
    /// empty for none.
    code: []const u8 = "",
    /// What went wrong, in one sentence.
    message: []const u8,
    /// What to do about it.
    hint: ?[]const u8 = null,
    /// Where the error is documented.
    docs: ?[]const u8 = null,
    /// What it is about (`.{ "file", path }`), shown under `-o json`.
    context: []const [2][]const u8 = &.{},
    /// Which exit status the run ends with.
    kind: Kind = .failure,

    pub const Kind = enum {
        /// Status 1, as `Context.fail`.
        failure,
        /// Status 2, as `Context.usageError`.
        usage,
        /// `App.exit_config` (78), as `Context.configError`.
        config,
    };
};

/// What `Context.report` returns: the error each kind's exit status comes from.
pub const Error = Context.Failure || Context.UsageFailure || Context.ConfigFailure;

/// Prints `p` to standard error and returns the error for its kind.
pub fn report(ctx: *Context, p: Problem) Error {
    if (ctx.output == .json or ctx.output == .jsonl) {
        writeJson(ctx.err, p) catch {};
    } else writeText(ctx, p) catch {};
    return switch (p.kind) {
        .failure => error.CommandFailed,
        .usage => error.UsageFailed,
        .config => error.ConfigFailed,
    };
}

fn writeText(ctx: *Context, p: Problem) Io.Writer.Error!void {
    try ctx.theme.writePrefix(ctx.err, ctx.err_color, ctx.app_name, .@"error");
    if (p.code.len > 0) {
        try Messages.render(ctx.err, ctx.messages.problem_code, &.{ p.code, p.message });
    } else try ctx.err.writeAll(p.message);
    try ctx.err.writeByte('\n');
    if (p.hint) |hint| {
        try ctx.err.writeAll("  ");
        try Messages.render(ctx.err, ctx.messages.problem_hint, &.{hint});
        try ctx.err.writeByte('\n');
    }
    if (p.docs) |docs| {
        try ctx.err.writeAll("  ");
        try Messages.render(ctx.err, ctx.messages.problem_docs, &.{docs});
        try ctx.err.writeByte('\n');
    }
}

/// `p` as one line of JSON: `error`, then `code`, `hint`, `docs`, and `context` where set.
pub fn writeJson(w: *Io.Writer, p: Problem) Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = w };
    try json.beginObject();
    try json.objectField("error");
    try json.write(p.message);
    if (p.code.len > 0) {
        try json.objectField("code");
        try json.write(p.code);
    }
    if (p.hint) |hint| {
        try json.objectField("hint");
        try json.write(hint);
    }
    if (p.docs) |docs| {
        try json.objectField("docs");
        try json.write(docs);
    }
    if (p.context.len > 0) {
        try json.objectField("context");
        try json.beginObject();
        for (p.context) |pair| {
            try json.objectField(pair[0]);
            try json.write(pair[1]);
        }
        try json.endObject();
    }
    try json.endObject();
    try w.writeByte('\n');
}

/// The long explanation of one code, for `explainCommand`.
pub const Explanation = struct {
    code: []const u8,
    /// One line, for the list of codes.
    summary: []const u8,
    /// Paragraphs: what the error means, why it happens, and how to fix it.
    text: []const u8 = "",
    /// Where it is documented.
    docs: ?[]const u8 = null,
};

/// `explain [code]`: the explanation of `code` from `explanations`, or the list of codes
/// and their summaries. A code is matched without regard to case, and `E12` finds `E0012`
/// (zeros after the letters are ignored). Under `-o json`, the explanation (or the list)
/// as JSON objects with `code`, `summary`, `text`, and `docs`.
pub fn explainCommand(comptime explanations: []const Explanation) Command {
    return spec.command(.{
        .name = "explain",
        .summary = "Explain an error code",
        .description =
        \\Print what an error code means and how to fix it. Without a code, list the codes.
        ,
        .args = .{ .max = 1, .usage = "[code]" },
        .output = true,
        .run = struct {
            fn run(ctx: *Context) !void {
                try runExplain(ctx, explanations);
            }
        }.run,
    });
}

fn runExplain(ctx: *Context, explanations: []const Explanation) !void {
    if (ctx.args.len == 0) {
        if (ctx.output != .text) return ctx.render(explanations);
        var width: usize = 0;
        for (explanations) |e| width = @max(width, e.code.len);
        for (explanations) |e| {
            try ctx.out.print("{s}", .{e.code});
            try ctx.out.splatByteAll(' ', width - e.code.len + 2);
            try ctx.out.print("{s}\n", .{e.summary});
        }
        return;
    }
    const wanted = ctx.args[0];
    const found = for (explanations) |*e| {
        if (sameCode(e.code, wanted)) break e;
    } else {
        var codes: [64][]const u8 = undefined;
        const n = @min(codes.len, explanations.len);
        for (explanations[0..n], codes[0..n]) |e, *c| c.* = e.code;
        var message: Io.Writer.Allocating = .init(ctx.arena);
        try Messages.render(&message.writer, ctx.messages.problem_unknown_code, &.{wanted});
        if (@import("field").suggest(wanted, codes[0..n])) |near| {
            try message.writer.writeAll(". ");
            try Messages.render(&message.writer, ctx.messages.did_you_mean, &.{near});
        }
        return ctx.usageError("{s}", .{message.written()});
    };
    if (ctx.output != .text) return ctx.render(found.*);
    try ctx.out.print("{s}: {s}\n", .{ found.code, found.summary });
    if (found.text.len > 0) try ctx.out.print("\n{s}\n", .{std.mem.trimEnd(u8, found.text, "\n")});
    if (found.docs) |docs| {
        try ctx.out.writeByte('\n');
        try Messages.render(ctx.out, ctx.messages.problem_docs, &.{docs});
        try ctx.out.writeByte('\n');
    }
}

/// `E0012`, `e0012`, and `E12` are one code.
fn sameCode(code: []const u8, typed: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(code, typed)) return true;
    return std.ascii.eqlIgnoreCase(trimmed(code).letters, trimmed(typed).letters) and
        std.mem.eql(u8, trimmed(code).digits, trimmed(typed).digits) and
        trimmed(code).digits.len > 0;
}

fn trimmed(code: []const u8) struct { letters: []const u8, digits: []const u8 } {
    var i: usize = 0;
    while (i < code.len and std.ascii.isAlphabetic(code[i])) i += 1;
    return .{ .letters = code[0..i], .digits = std.mem.trimStart(u8, code[i..], "0") };
}

const testing = std.testing;
const cli_testing = @import("testing.zig");

fn failing(ctx: *Context) !void {
    return ctx.report(.{
        .code = "E0012",
        .message = "cannot reach https://example.com",
        .hint = "check the proxy settings",
        .docs = "https://example.com/errors/E0012",
        .context = &.{.{ "url", "https://example.com" }},
        .kind = if (ctx.args.len > 0) .config else .failure,
    });
}

const test_explanations = [_]Explanation{
    .{
        .code = "E0012",
        .summary = "The server cannot be reached",
        .text = "The request did not get an answer.\n\nCheck the proxy settings.\n",
        .docs = "https://example.com/errors/E0012",
    },
    .{ .code = "E0100", .summary = "The file is not valid" },
};

const test_root = spec.command(.{
    .name = "app",
    .subcommands = .{
        spec.command(.{ .name = "fetch", .args = .{ .max = 1 }, .output = true, .run = failing }),
        explainCommand(&test_explanations),
    },
});

test "a problem at a terminal: the code, the message, the hint, the link" {
    const app: @import("App.zig") = .{ .root = &test_root };
    const text = try cli_testing.run(app, &.{"fetch"}, .{});
    defer text.deinit();
    try text.expect(1, "",
        \\app: E0012: cannot reach https://example.com
        \\  hint: check the proxy settings
        \\  see https://example.com/errors/E0012
        \\
    );
    const config = try cli_testing.run(app, &.{ "fetch", "x" }, .{});
    defer config.deinit();
    try testing.expectEqual(78, config.status);
}

test "a problem under -o json: one object, the context included" {
    const app: @import("App.zig") = .{ .root = &test_root };
    const json = try cli_testing.run(app, &.{ "fetch", "-o", "json" }, .{});
    defer json.deinit();
    try json.expect(1, "", "{\"error\":\"cannot reach https://example.com\",\"code\":\"E0012\"," ++
        "\"hint\":\"check the proxy settings\",\"docs\":\"https://example.com/errors/E0012\"," ++
        "\"context\":{\"url\":\"https://example.com\"}}\n");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJson(&out.writer, .{ .message = "plain" });
    try testing.expectEqualStrings("{\"error\":\"plain\"}\n", out.written());
}

test "explain prints a code's explanation, lists the codes, and suggests one" {
    const app: @import("App.zig") = .{ .root = &test_root };
    const one = try cli_testing.run(app, &.{ "explain", "e12" }, .{});
    defer one.deinit();
    try one.expect(0,
        \\E0012: The server cannot be reached
        \\
        \\The request did not get an answer.
        \\
        \\Check the proxy settings.
        \\
        \\see https://example.com/errors/E0012
        \\
    , "");
    const all = try cli_testing.run(app, &.{"explain"}, .{});
    defer all.deinit();
    try all.expect(0, "E0012  The server cannot be reached\nE0100  The file is not valid\n", "");
    const near = try cli_testing.run(app, &.{ "explain", "E0013" }, .{});
    defer near.deinit();
    try testing.expectEqual(2, near.status);
    try testing.expect(std.mem.startsWith(
        u8,
        near.err,
        "app: no error code \"E0013\". Did you mean \"E0012\"?\n",
    ));
    const json = try cli_testing.run(app, &.{ "explain", "E0100", "-o", "json" }, .{});
    defer json.deinit();
    const summary = "\"summary\": \"The file is not valid\"";
    try testing.expect(std.mem.indexOf(u8, json.out, summary) != null);
}
