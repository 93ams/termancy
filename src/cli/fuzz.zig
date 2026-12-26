//! Coverage-guided fuzz tests of `cli`'s parsers of untrusted input: the messages an MCP
//! client sends (`mcp.zig`), the reports of progress in what a command writes
//! (`progress.zig`), the saved state of a flow (`flow_state.zig`), the exports of command
//! trees (`compat.zig`), and documents whose commands are tests (`transcript.zig`). See
//! `sys/fuzz.zig` for how to run them and add regressions.
//! A test root of its own, which `zig build unit` runs too: the fuzzer needs LLVM, which
//! takes minutes over the library's other tests.

const std = @import("std");
const testing = std.testing;
const mcp = @import("cli").mcp;
const progress = @import("cli").internal.progress;
const compat = @import("cli").compat;
const transcript = @import("cli").transcript;
const flow_state = @import("cli").internal.flow_state;

/// The longest input a target reads.
const max_input = 1 << 13;

fn fuzzMcp(_: void, smith: *testing.Smith) anyerror!void {
    const buffer = try testing.allocator.alloc(u8, max_input);
    defer testing.allocator.free(buffer);
    try mcp.fuzzStream(buffer[0..smith.slice(buffer)]);
}

/// A string as `std.testing.Smith.slice` reads it: its length, 4 bytes, then its bytes.
fn input(comptime text: []const u8) []const u8 {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, text.len, .little);
    return len ++ text;
}

test "fuzz: MCP messages" {
    const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{}}";
    const seeds = comptime [_][]const u8{
        input("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{" ++
            meta ++ "}}\n{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/list\"," ++
            "\"params\":{" ++ meta ++ "}}"),
        input("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
            "{\"protocolVersion\":\"2025-11-25\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":" ++
            "{\"name\":\"app_set\",\"arguments\":{\"key\":\"-x\",\"loud\":2}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"," ++
            "\"params\":{\"requestId\":2}}\n"),
        input("{\"key\":\"--force\",\"more\":[\"@a\"],\"count\":3.0,\"tag\":[\"-t\"]," ++
            "\"mode\":\"merge\",\"loud\":1,\"force\":true,\"ratio\":1e5}"),
    } ++ mcp_regressions;
    try testing.fuzz({}, fuzzMcp, .{ .corpus = &seeds });
}

/// Inputs that once broke the server.
const mcp_regressions = [_][]const u8{};

fn fuzzProgress(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [2048]u8 = undefined;
    try progress.fuzzStream(buffer[0..smith.slice(&buffer)]);
}

test "fuzz: reports of progress" {
    const seeds = comptime [_][]const u8{
        input("oneK1 4 a b\ntwoK2 - \n"),
        input("K18446744073709551615 18446744073709551616 x\nKK3 4\n\n"),
    };
    try testing.fuzz({}, fuzzProgress, .{ .corpus = &seeds });
}

fn fuzzFlowState(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [2048]u8 = undefined;
    try flow_state.fuzzParse(buffer[0..smith.slice(&buffer)]);
}

test "fuzz: the saved state of a flow" {
    const seeds = comptime [_][]const u8{
        input("{\"version\":\"x\",\"step\":\"a\",\"done\":[\"b\"],\"withheld\":[]," ++
            "\"state\":{\"env\":\"production\",\"server.host\":[104,255]," ++
            "\"server.port\":\"65535\",\"tags\":[\"a\",\"\"],\"ratio\":1e-5}}"),
    };
    try testing.fuzz({}, fuzzFlowState, .{ .corpus = &seeds });
}

/// Two exports, compared both ways: a tree has no changes from itself.
fn fuzzCompat(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buffer = try arena.alloc(u8, max_input);
    const a = compat.parse(arena, buffer[0..smith.slice(buffer)]) catch return;
    for (try compat.compare(arena, a, a)) |change| {
        // Unless it names two things alike, as no app can.
        try testing.expect(change.level != .added);
    }
    const other = compat.parse(arena, comptime tree("b", "\"enum\"")) catch unreachable;
    _ = try compat.compare(arena, a, other);
    _ = try compat.compare(arena, other, a);
}

/// An export: a command with one argument, a flag, and a subcommand.
fn tree(comptime name: []const u8, comptime value_type: []const u8) []const u8 {
    const rest = "\"hidden\":{\"commands\":[\"h\"],\"flags\":[\"g\"]},\"confirm\":false," ++
        "\"constraints\":{\"exclusive\":[[\"f\",\"g\"]],\"together\":[[\"f\",\"g\"]]," ++
        "\"one_required\":[[\"f\"]]},\"deprecated\":null,\"runnable\":true,\"topic\":false," ++
        "\"args\":{\"min\":1,\"max\":null,\"passthrough\":false,\"interspersed\":true," ++
        "\"positionals\":[{\"name\":\"p\",\"choices\":[],\"value_type\":\"int\"," ++
        "\"label\":\"int\"," ++
        "\"range\":[0,255]}]},\"flags\":[{\"name\":\"f\",\"short\":\"f\",\"kind\":\"value\"," ++
        "\"label\":\"x\",\"choices\":[\"a\"],\"default\":\"a\",\"env\":\"F\",\"required\":true," ++
        "\"repeatable\":true,\"inherited\":true,\"deprecated\":null,\"aliases\":[\"e\"]," ++
        "\"minimum\":1,\"maximum\":2.5,\"range\":null,\"min_length\":1,\"max_length\":3," ++
        "\"pattern\":\"a*\",\"separator\":\",\",\"requires\":[\"f\"]," ++
        "\"value_type\":" ++ value_type ++
        "}],\"aliases\":[\"c\"],";
    return "{\"name\":\"" ++ name ++ "\"," ++ rest ++ "\"subcommands\":[{\"name\":\"s\"," ++ rest ++
        "\"subcommands\":[]}]}";
}

test "fuzz: exports of command trees" {
    const seeds = comptime [_][]const u8{
        input(tree("a", "\"string\"")),
        input(tree("b", "\"int\"")),
    };
    try testing.fuzz({}, fuzzCompat, .{ .corpus = &seeds });
}

/// Prints the same whatever the command.
const Printer = struct {
    result: transcript.Result,

    pub fn run(p: Printer, _: transcript.Command) !transcript.Outcome {
        return .{ .ran = p.result };
    }

    pub fn write(_: Printer, _: transcript.File) !void {}
};

/// A document rewritten with what its commands print passes, and has as many commands.
fn fuzzTranscript(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buffer = try arena.alloc(u8, max_input);
    const text = buffer[0..smith.slice(buffer)];
    const output = try arena.alloc(u8, 256);
    const printed = output[0..smith.slice(output)];
    const printer: Printer = .{ .result = .{
        .status = @intCast(printed.len % 3),
        .out = printed,
        .err = "",
    } };
    try checkRewrite(arena, text, printer);
}

fn checkRewrite(arena: std.mem.Allocator, text: []const u8, printer: Printer) !void {
    var out: std.Io.Writer.Allocating = .init(arena);
    const steps = transcript.parse(arena, text, null) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.BadFile => return,
    };
    for (steps) |step| if (step == .command) {
        _ = try transcript.Words.split(arena, step.command.text);
    };
    _ = try transcript.check(arena, &out.writer, "x", text, steps, printer, .{});
    const report = try transcript.check(arena, &out.writer, "x", text, steps, printer, .{
        .update = true,
    });
    const updated = report.updated orelse return;
    const again = try transcript.parse(arena, updated, null);
    try testing.expectEqual(steps.len, again.len);
    const second = try transcript.check(arena, &out.writer, "x", updated, again, printer, .{});
    errdefer std.debug.print("{s}\n", .{updated});
    try testing.expectEqual(0, second.failed);
    try testing.expectEqual(report.skipped, second.skipped);
}

test "fuzz: documents whose commands are tests" {
    const seeds = comptime [_][]const u8{
        input("```console\n$ a\nb\n...\n\n$ c\n? 2\n[..]d\n```\n") ++ input("b\n$ x\n```\nd"),
        input(" ~~~console\r\n $ a\\\r\n > b\r\n ~~~\r\n") ++ input("? 1\n> 2\n\n~~~\n"),
        input("```toml file=a/b\nx\n```\n``` console shell,ignore\n$ a|b\n? failed") ++ input(""),
    };
    try testing.fuzz({}, fuzzTranscript, .{ .corpus = &seeds });
}
