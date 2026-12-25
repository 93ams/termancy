//! Coverage-guided fuzz tests of `cli`'s parsers of untrusted input: the messages an MCP
//! client sends (`mcp.zig`), the reports of progress in what a command writes
//! (`progress.zig`), and the saved state of a flow (`flow_state.zig`). See
//! `sys/fuzz.zig` for how to run them and add regressions.
//! A test root of its own, which `zig build unit` runs too: the fuzzer needs LLVM, which
//! takes minutes over the library's other tests.

const std = @import("std");
const testing = std.testing;
const mcp = @import("cli").mcp;
const progress = @import("cli").internal.progress;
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
