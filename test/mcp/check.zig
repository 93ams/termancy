//! `zig build e2e`'s check of `cli.mcp`: starts `test/mcp/app.zig` as an MCP client does,
//! over pipes, and talks to it. Then `termancy mcp`, which is `sys.mcp.Client`, does.
//!
//! Arguments: `<dir> <mcp-app> <termancy>`; `<dir>` is for the files the commands write.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Value = std.json.Value;

const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
    "\"io.modelcontextprotocol/clientCapabilities\":{}}";

const Client = struct {
    arena: std.mem.Allocator,
    io: Io,
    child: std.process.Child,
    buffer: Io.File.MultiReader.Buffer(1) = undefined,
    reader: Io.File.MultiReader = undefined,

    fn start(client: *Client, exe: []const u8, environ: *const std.process.Environ.Map) !void {
        return client.startAs("mcp", exe, environ);
    }

    fn startAs(
        client: *Client,
        name: []const u8,
        exe: []const u8,
        environ: *const std.process.Environ.Map,
    ) !void {
        client.child = try std.process.spawn(client.io, .{
            .argv = &.{ exe, name },
            .environ_map = environ,
            .stdin = .pipe,
            .stdout = .pipe,
        });
        client.reader.init(
            client.arena,
            client.io,
            client.buffer.toStreams(),
            &.{client.child.stdout.?},
        );
    }

    fn send(client: *Client, line: []const u8) !void {
        try client.child.stdin.?.writeStreamingAll(client.io, line);
        try client.child.stdin.?.writeStreamingAll(client.io, "\n");
    }

    fn call(client: *Client, id: u32, tool: []const u8, arguments: []const u8) !void {
        try client.send(try std.fmt.allocPrint(
            client.arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{{s}," ++
                "\"name\":\"mcp-app_{s}\",\"arguments\":{s}}}}}",
            .{ id, meta, tool, arguments },
        ));
    }

    /// The next message; every line must be one.
    fn receive(client: *Client) !std.json.ObjectMap {
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
        const deadline = timeout.toDeadline(client.io);
        const r = client.reader.reader(0);
        while (true) {
            if (std.mem.indexOfScalar(u8, r.buffered(), '\n')) |end| {
                const line = try client.arena.dupe(u8, r.buffered()[0..end]);
                r.toss(end + 1);
                const value = try std.json.parseFromSliceLeaky(Value, client.arena, line, .{});
                return value.object;
            }
            try client.reader.fill(4096, deadline);
        }
    }

    /// The result of the call `id`, which must be the next message.
    fn result(client: *Client, id: u32) !std.json.ObjectMap {
        const message = try client.receive();
        try expect(message.get("id").?.integer == id);
        return message.get("result").?.object;
    }

    fn text(client: *Client, id: u32, failed: bool, index: usize) ![]const u8 {
        const got = try client.result(id);
        try expect(got.get("isError").?.bool == failed);
        return got.get("content").?.array.items[index].object.get("text").?.string;
    }

    /// Closes standard input and waits for the server to leave.
    fn finish(client: *Client) !void {
        if (client.child.stdin) |in| in.close(client.io);
        client.child.stdin = null;
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
        const deadline = timeout.toDeadline(client.io);
        while (client.reader.fill(4096, deadline)) |_| {} else |err| {
            if (err != error.EndOfStream) return err;
        }
        try expectText("", client.reader.reader(0).buffered());
        client.reader.deinit();
        const term = try client.child.wait(client.io);
        try expect(term == .exited and term.exited == 0);
    }
};

fn expect(ok: bool) !void {
    if (!ok) return error.Unexpected;
}

fn expectText(want: []const u8, got: []const u8) !void {
    if (std.mem.eql(u8, want, got)) return;
    std.debug.print("expected:\n{s}\ngot:\n{s}\n", .{ want, got });
    return error.Unexpected;
}

fn expectContains(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("expected to contain:\n{s}\ngot:\n{s}\n", .{ part, text });
    return error.Unexpected;
}

const http_token = "s3cret";

/// A `tools/call` posted to `mcp-app serve`; the answer is still to be read.
fn post(
    arena: std.mem.Allocator,
    io: Io,
    address: Io.net.IpAddress,
    tool: []const u8,
    arguments: []const u8,
) !Io.net.Stream {
    const body = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{" ++
            "\"_meta\":{{\"progressToken\":5}},\"name\":\"mcp-app_{s}\",\"arguments\":{s}}}}}",
        .{ tool, arguments },
    );
    const stream = try address.connect(io, .{ .mode = .stream });
    errdefer stream.close(io);
    var writer = stream.writer(io, &.{});
    try writer.interface.print("POST /mcp HTTP/1.1\r\nHost: {f}\r\n" ++
        "Authorization: Bearer " ++ http_token ++ "\r\nMCP-Protocol-Version: 2025-11-25\r\n" ++
        "Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}", .{ address, body.len, body });
    return stream;
}

fn posted(
    arena: std.mem.Allocator,
    io: Io,
    address: Io.net.IpAddress,
    tool: []const u8,
    arguments: []const u8,
) ![]const u8 {
    const stream = try post(arena, io, address, tool, arguments);
    defer stream.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(1 << 20));
}

/// `cli.mcp.serveOver` with `sys.mcp.Server`: calls, progress, and that a client that hangs up
/// and a signal stop a call with what it started.
fn overHttp(
    arena: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    exe: []const u8,
    termancy: []const u8,
    inherited: *const std.process.Environ.Map,
) !void {
    var environ = try inherited.clone(arena);
    // The app's own secret, given to `serve`, would be refused as `mcp` refuses it.
    try environ.put("MCP_APP_SERVE", http_token);
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, "serve" },
        .environ_map = &environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var buffer: [256]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const url = try std.Uri.parse(line);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(url.port.?) };
    try environ.put("TERMANCY_MCP_TOKEN", http_token);
    try expectClient(arena, io, dir, termancy, &environ, &.{ "--url", line });

    try expectContains(
        try posted(arena, io, address, "echo", "{\"name\":\"x\",\"count\":2}"),
        "\"stdin_empty\":true",
    );
    try expectContains(try posted(arena, io, address, "env", "{}"), "\"clean\\n\"");
    const worked = try posted(arena, io, address, "work", "{}");
    try expectContains(worked, "text/event-stream");
    const told = std.mem.indexOf(u8, worked, "notifications/progress") orelse worked.len;
    try expectContains(worked[told..], "\"heard\\n\"");

    for ([_][]const u8{ "hung-up", "stopped" }) |name| {
        const path = try std.fs.path.join(arena, &.{ dir, name });
        Io.Dir.cwd().deleteFile(io, path) catch {};
        const stream = try post(arena, io, address, "detach", try std.fmt.allocPrint(
            arena,
            "{{\"file\":{f},\"wait\":true}}",
            .{std.json.fmt(path, .{})},
        ));
        var open = true;
        defer if (open) stream.close(io);
        try waitForBeat(io, path);
        if (std.mem.eql(u8, name, "hung-up")) {
            stream.close(io);
            open = false;
        } else if (builtin.os.tag == .windows) {
            child.kill(io);
        } else {
            try std.posix.kill(child.id.?, .TERM);
            const term = try child.wait(io);
            try expect(term == .exited and term.exited == 128 + @backingInt(std.posix.SIG.TERM));
        }
        try waitForSilence(io, path);
    }
}

/// `termancy mcp` with the server that `server` names: a tool that answers, one that fails, one
/// that is not there, and one that takes too long, of which nothing is left.
fn expectClient(
    arena: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    termancy: []const u8,
    environ: *const std.process.Environ.Map,
    server: []const []const u8,
) !void {
    const file = try std.fs.path.join(arena, &.{ dir, "client" });
    Io.Dir.cwd().deleteFile(io, file) catch {};
    const long = try std.fmt.allocPrint(
        arena,
        "{{\"file\":{f},\"wait\":true}}",
        .{std.json.fmt(file, .{})},
    );
    const cases = [_]struct { []const []const u8, u8, []const u8, []const u8 }{
        .{ &.{"tools"}, 0, "mcp-app_echo\n    Say what was given\n", "" },
        .{ &.{ "call", "mcp-app_echo", "{\"name\":\"\u{e4}\"}" }, 0, "\"name\": \"\u{e4}\"", "" },
        .{ &.{ "call", "mcp-app_boom" }, 1, "", "boom" },
        .{ &.{ "call", "none" }, 1, "", "none" },
        .{ &.{ "call", "mcp-app_detach", long, "--timeout", "3s" }, 1, "", "in time" },
    };
    for (cases) |case| {
        const args, const status, const out, const err = case;
        const program = [_][]const u8{ termancy, "mcp" };
        const argv = try std.mem.concat(arena, []const u8, &.{ &program, args, server });
        const ran = try std.process.run(arena, io, .{
            .argv = argv,
            .environ_map = environ,
        });
        errdefer std.debug.print("{s}{s}", .{ ran.stdout, ran.stderr });
        try expect(ran.term == .exited and ran.term.exited == status);
        try expectContains(ran.stdout, out);
        try expectContains(ran.stderr, err);
    }
    try waitForBeat(io, file);
    try waitForSilence(io, file);
}

/// Waits until `path` has something in it: the command writing it runs.
fn waitForBeat(io: Io, path: []const u8) !void {
    for (0..3000) |_| {
        if (Io.Dir.cwd().statFile(io, path, .{})) |stat| {
            if (stat.size > 0) return;
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.NeverStarted;
}

/// Waits until `path` stops growing: the command writing it is gone.
fn waitForSilence(io: Io, path: []const u8) !void {
    var size: u64 = 0;
    for (0..60) |_| {
        const now = (try Io.Dir.cwd().statFile(io, path, .{})).size;
        if (now == size) return;
        size = now;
        // Many times what the command waits between two writes.
        try io.sleep(.fromMilliseconds(500), .awake);
    }
    return error.StillRunning;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const dir = args[1];
    // A script's background job, as a whole test run may be, starts with Ctrl-C ignored, and so
    // would the server, which rightly leaves that so.
    if (comptime builtin.os.tag != .windows) for ([_]std.posix.SIG{ .TERM, .HUP, .INT }) |signal| {
        std.posix.sigaction(signal, &.{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, null);
    };
    var environ: std.process.Environ.Map = .init(arena);
    for ([_][]const u8{ "HOME", "XDG_STATE_HOME", "LOCALAPPDATA" }) |name| {
        try environ.put(name, dir);
    }
    try environ.put("MCP_APP_TOKEN", "hunter2");
    try environ.put("FORCE_COLOR", "3");

    var client: Client = .{ .arena = arena, .io = io, .child = undefined };
    try client.start(args[2], &environ);

    // What is offered, and nothing of the secret.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{" ++
        meta ++ "}}");
    const tools = (try client.result(1)).get("tools").?.array.items;
    const names = [_][]const u8{
        "echo", "list", "raw", "boom", "flood", "beat", "detach", "slow", "wipe", "work", "env",
    };
    try expect(tools.len == names.len);
    for (names, tools) |name, tool| {
        try expectText(name, tool.object.get("name").?.string["mcp-app_".len..]);
        const text = try std.json.Stringify.valueAlloc(arena, tool, .{});
        try expect(std.mem.indexOf(u8, text, "token") == null);
        try expect(std.mem.indexOf(u8, text, "hunter2") == null);
    }

    // Strings that look like flags, response files, and the end of flags stay what they are.
    try client.call(2, "echo", "{\"name\":\"--force\",\"tag\":[\"-x\",\"--\",\"@nofile\"]," ++
        "\"words\":[\"--force\",\"--token=x\",\"--\",\"-\",\"@nofile\",\"\"," ++
        "\"a b\\n\\\"c\\\" é\"]}");
    const echoed = try client.result(2);
    const want =
        \\{"name":"--force","tag":["-x","--","@nofile"],"count":1,"force":false,
    ++
        \\"words":["--force","--token=x","--","-","@nofile","","a b\n\"c\" é"],"token_len":7,
    ++
        \\"stdin_empty":true}
    ;
    try expectText(want, try std.json.Stringify.valueAlloc(
        arena,
        echoed.get("structuredContent").?,
        .{},
    ));
    try expect(!echoed.get("isError").?.bool);
    // The text is the same JSON.
    const again = echoed.get("content").?.array.items[0].object.get("text").?.string;
    try expectText(want, try std.json.Stringify.valueAlloc(
        arena,
        try std.json.parseFromSliceLeaky(Value, arena, again, .{}),
        .{},
    ));

    // A list, its fields chosen and sorted.
    try client.call(10, "list", "{\"fields\":[\"size\"],\"sort\":\"-size\"}");
    try expectText("[{\"size\":20},{\"size\":1}]", try std.json.Stringify.valueAlloc(
        arena,
        (try client.result(10)).get("structuredContent").?,
        .{},
    ));

    // The command's own check, in its own words.
    try client.call(3, "echo", "{\"count\":10}");
    try expectContains(try client.text(3, true, 1), "at most 9");
    try client.call(4, "echo", "{\"token\":\"x\"}");
    try expectText(
        "\"token\" is not an argument of mcp-app_echo",
        try client.text(4, true, 0),
    );
    try client.call(5, "echo", "{\"token-file\":\"/etc/passwd\"}");
    try expectText(
        "\"token-file\" is not an argument of mcp-app_echo",
        try client.text(5, true, 0),
    );

    // Bytes on file descriptor 1, a crash, and too much output reach the client as text.
    try client.call(6, "raw", "{}");
    try expectText("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n", try client.text(6, false, 0));
    try client.call(7, "boom", "{}");
    try expectContains(try client.text(7, true, 1), "boom");
    try client.call(8, "flood", "{}");
    try expectText(
        "the command was stopped: it wrote more than 1048576 bytes; ask for less",
        try client.text(8, true, 0),
    );
    try client.call(9, "wipe", "{}");
    try expectText("wiped\n", try client.text(9, false, 0));

    // Progress comes while the command runs, to a client that asked, and is not in the result.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{" ++
        meta[0 .. meta.len - 1] ++ ",\"progressToken\":\"p\"},\"name\":\"mcp-app_work\"}}");
    for (1..4) |done| {
        const params = (try client.receive()).get("params").?.object;
        try expectText("p", params.get("progressToken").?.string);
        try expect(params.get("progress").?.integer == done);
        try expect(params.get("total").?.integer == 3);
        try expectText("step", params.get("message").?.string);
    }
    const heard = (try client.result(11)).get("content").?.array.items;
    try expectText("heard\n", heard[0].object.get("text").?.string);
    try expectText("begin end\n", heard[1].object.get("text").?.string);
    try client.call(12, "work", "{}");
    try expectText("alone\n", try client.text(12, false, 0));

    // Lines that are no messages: malformed, and longer than the server reads.
    try client.send("{\"jsonrpc\":");
    try expect((try client.receive()).get("error").?.object.get("code").?.integer == -32700);
    const long = try arena.alloc(u8, 5 << 20);
    @memset(long, 'x');
    try client.send(long);
    const too_long = try client.receive();
    try expect(too_long.get("error").?.object.get("code").?.integer == -32600);
    try expect(!too_long.contains("id"));

    // A canceled call stops its command and is never answered, even one that ignores
    // SIGTERM; calls run at once, and the server answers meanwhile.
    for ([_][]const u8{ "false", "true" }, 0..) |stubborn, i| {
        const id: u32 = @intCast(20 + i);
        const path = try std.fs.path.join(arena, &.{ dir, stubborn });
        // What an earlier run left would look like a command that runs.
        Io.Dir.cwd().deleteFile(io, path) catch {};
        try client.call(id, "beat", try std.fmt.allocPrint(
            arena,
            "{{\"file\":{f},\"stubborn\":{s}}}",
            .{ std.json.fmt(path, .{}), stubborn },
        ));
        try waitForBeat(io, path);
        try client.send(try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"," ++
                "\"params\":{{\"requestId\":{d}}}}}",
            .{id},
        ));
        try client.call(id + 10, "wipe", "{}");
        try expectText("wiped\n", try client.text(id + 10, false, 0));
        try waitForSilence(io, path);
    }

    // What a command leaves in the background neither holds its result back nor is stopped
    // with it; canceled, both are.
    const left = try std.fs.path.join(arena, &.{ dir, "left" });
    Io.Dir.cwd().deleteFile(io, left) catch {};
    const left_arguments = try std.fmt.allocPrint(
        arena,
        "{{\"file\":{f}}}",
        .{std.json.fmt(left, .{})},
    );
    try client.call(50, "detach", left_arguments);
    try expectText("detached\n", try client.text(50, false, 0));
    try waitForBeat(io, left);
    try expect((try Io.Dir.cwd().statFile(io, left, .{})).size < 500);

    const tree = try std.fs.path.join(arena, &.{ dir, "tree" });
    Io.Dir.cwd().deleteFile(io, tree) catch {};
    try client.call(51, "detach", try std.fmt.allocPrint(
        arena,
        "{{\"file\":{f},\"wait\":true}}",
        .{std.json.fmt(tree, .{})},
    ));
    try waitForBeat(io, tree);
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"," ++
        "\"params\":{\"requestId\":51}}");
    try waitForSilence(io, tree);

    // The end of standard input stops what still runs, and the server leaves.
    const last = try std.fs.path.join(arena, &.{ dir, "last" });
    Io.Dir.cwd().deleteFile(io, last) catch {};
    try client.call(40, "beat", try std.fmt.allocPrint(
        arena,
        "{{\"file\":{f}}}",
        .{std.json.fmt(last, .{})},
    ));
    try waitForBeat(io, last);
    try client.finish();
    try waitForSilence(io, last);

    // Calls already sent when standard input ends are answered: `printf ... | mcp-app mcp`.
    var piped: Client = .{ .arena = arena, .io = io, .child = undefined };
    try piped.start(args[2], &environ);
    try piped.call(1, "slow", "{}");
    piped.child.stdin.?.close(io);
    piped.child.stdin = null;
    try expectText("slow\n", try piped.text(1, false, 0));
    try piped.finish();

    // With `.timeout`, a command that runs longer is stopped, with what it started, and the
    // call fails; a quicker one is not touched.
    var brief: Client = .{ .arena = arena, .io = io, .child = undefined };
    try brief.startAs("mcp-brief", args[2], &environ);
    const late = try std.fs.path.join(arena, &.{ dir, "late" });
    Io.Dir.cwd().deleteFile(io, late) catch {};
    try brief.call(1, "detach", try std.fmt.allocPrint(
        arena,
        "{{\"file\":{f},\"wait\":true}}",
        .{std.json.fmt(late, .{})},
    ));
    try expectText(
        "the command was stopped: it ran longer than 500ms",
        try brief.text(1, true, 0),
    );
    try waitForSilence(io, late);
    try brief.call(2, "wipe", "{}");
    try expectText("wiped\n", try brief.text(2, false, 0));
    // What there is to read, bytes that are no text included.
    for ([_][2][]const u8{
        .{ "rows", "\"text\":\"[\\n  {\\n    \\\"name\\\": \\\"a\\\"" },
        .{ "bytes", "\"blob\":\"/wAB\"" },
    }, 3..) |pair, id| {
        try brief.send(try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"resources/read\",\"params\":{{{s}," ++
                "\"uri\":\"app://{s}\"}}}}",
            .{ id, meta, pair[0] },
        ));
        const read = try brief.result(@intCast(id));
        try expectContains(
            try std.json.Stringify.valueAlloc(arena, read.get("contents").?, .{}),
            pair[1],
        );
    }
    try brief.finish();

    // A signal that ends the server stops its calls with what they started, one that ignores
    // SIGTERM too, before clients send SIGKILL. On Windows, being terminated does.
    const signals = if (builtin.os.tag == .windows)
        [_]void{{}}
    else
        [_]std.posix.SIG{ .TERM, .HUP, .INT };
    for (signals, 0..) |signal, i| {
        var ended: Client = .{ .arena = arena, .io = io, .child = undefined };
        try ended.start(args[2], &environ);
        const child_file = try std.fmt.allocPrint(arena, "{s}/signaled-{d}", .{ dir, i });
        const stubborn_file = try std.fmt.allocPrint(arena, "{s}/stubborn-{d}", .{ dir, i });
        for ([_][]const u8{ child_file, stubborn_file }) |path| {
            Io.Dir.cwd().deleteFile(io, path) catch {};
        }
        try ended.call(1, "detach", try std.fmt.allocPrint(
            arena,
            "{{\"file\":{f},\"wait\":true}}",
            .{std.json.fmt(child_file, .{})},
        ));
        try ended.call(2, "beat", try std.fmt.allocPrint(
            arena,
            "{{\"file\":{f},\"stubborn\":true,\"limit\":1500}}",
            .{std.json.fmt(stubborn_file, .{})},
        ));
        try waitForBeat(io, child_file);
        try waitForBeat(io, stubborn_file);
        const begun: Io.Timestamp = .now(io, .awake);
        if (builtin.os.tag == .windows) {
            ended.child.kill(io);
        } else {
            try std.posix.kill(ended.child.id.?, signal);
            const term = try ended.child.wait(io);
            try expect(term == .exited and term.exited == 128 + @backingInt(signal));
            try expect(begun.untilNow(io, .awake).toMilliseconds() < 2000);
        }
        try waitForSilence(io, child_file);
        try waitForSilence(io, stubborn_file);
    }

    try expectClient(arena, io, dir, args[3], &environ, &.{ "--", args[2], "mcp" });
    try overHttp(arena, io, dir, args[2], args[3], &environ);

    // A client of an earlier revision.
    var earlier: Client = .{ .arena = arena, .io = io, .child = undefined };
    try earlier.start(args[2], &environ);
    try earlier.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{}," ++
        "\"clientInfo\":{\"name\":\"check\",\"version\":\"1\"}}}");
    const hello = try earlier.result(1);
    try expectText("2025-11-25", hello.get("protocolVersion").?.string);
    try expectText("0.1.0", hello.get("serverInfo").?.object.get("version").?.string);
    try earlier.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try earlier.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":" ++
        "{\"name\":\"mcp-app_echo\",\"arguments\":{\"count\":2}}}");
    const called = try earlier.result(2);
    try expect(called.get("structuredContent").?.object.get("count").?.integer == 2);
    // There it had to be an object, so a list is text alone.
    try earlier.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":" ++
        "{\"name\":\"mcp-app_list\"}}");
    const listed = try earlier.result(3);
    try expect(!listed.contains("structuredContent") and !listed.get("isError").?.bool);
    try earlier.finish();
}
