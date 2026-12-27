//! `termancy trace`: where a run spent its time, from the OpenTelemetry spans it sent. They
//! come from a file, or from a program run with a receiver on the loopback beside it.

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const sys = @import("sys");
const Store = @import("trace/Store.zig");
const Tree = @import("trace/Tree.zig");
const Receiver = @import("trace/Receiver.zig");
const View = @import("trace/View.zig");
const spin = @import("ui/spin.zig");
const term = @import("ui/term.zig");
const plain = @import("ui/plain.zig");
const Io = std.Io;

pub const command = cli.command(.{
    .name = "trace",
    .summary = "Show where a run spent its time, from its OpenTelemetry spans",
    .description =
    \\Run the command after -- and show the spans it sends as a tree: what each took, how much
    \\of that nothing under it accounts for (self), and what failed. Or show the spans of
    \\<file> (- for standard input): OTLP in JSON, a document a line, as the OpenTelemetry
    \\collector's file exporter and -o jsonl write it, or one document.
    \\
    \\At a terminal the tree opens once the command has ended: arrows move, open, and fold,
    \\/ shows only the spans that contain a text, f goes to the next one that failed, enter to
    \\the attributes, and q quits. When standard output is not a terminal, or ACCESSIBLE is
    \\set, the tree is printed as text; -o json prints the spans as OTLP has them. Then the
    \\command's own standard output goes to standard error. The exit status is the command's.
    \\
    \\The command gets OTEL_EXPORTER_OTLP_ENDPOINT, set to a receiver on 127.0.0.1 that lasts
    \\as long as it does, OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf, and
    \\OTEL_TRACES_EXPORTER=otlp, which every OpenTelemetry SDK follows unless the program sets
    \\its own. JSON and protobuf over HTTP are read, gzip or not; gRPC is not, and termancy
    \\says so when a program insists on it. Metrics and logs are taken and dropped. Nothing
    \\leaves the machine.
    \\
    \\At most 100000 spans are kept, in at most 256 MiB.
    ,
    .args = .{ .max = 1, .usage = "<file|-> | -- <command> [arg...]", .passthrough = true },
    .output = true,
    .examples =
    \\termancy trace -- ./app build
    \\termancy trace -- opentelemetry-instrument python app.py
    \\termancy trace traces.jsonl
    \\termancy trace -o jsonl -- ./app build > run.jsonl
    ,
    .run = run,
});

fn run(ctx: *cli.Context) !void {
    var store: Store = .init();
    defer store.deinit();
    if (ctx.passthrough.len > 0) {
        if (ctx.args.len > 0) {
            return ctx.usageError("give a file or a command, not both", .{});
        }
        const status = try record(ctx, &store);
        try show(ctx, &store);
        return spin.exitWith(ctx, status);
    }
    if (ctx.args.len == 0) {
        return ctx.usageError("give a file, or the command to run after --", .{});
    }
    const path = ctx.args[0];
    const text = read(ctx, path) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.StreamTooLong => return ctx.fail("{s}: larger than {d} MiB", .{
            path, Store.max_bytes >> 20,
        }),
        else => return ctx.fail("{s}: {t}", .{ path, err }),
    };
    defer ctx.gpa.free(text);
    const bad = store.addFile(text);
    if (store.spans.items.len == 0 and store.refused == 0) {
        return ctx.fail("{s}: no spans of OTLP's JSON form in it", .{path});
    }
    if (bad > 0) ctx.warn("{s}: lines that are not OTLP in JSON left out: {d}", .{ path, bad });
    try show(ctx, &store);
}

fn read(ctx: *cli.Context, path: []const u8) ![]u8 {
    const limit: Io.Limit = .limited(Store.max_bytes);
    if (!std.mem.eql(u8, path, "-")) {
        return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, limit);
    }
    var buffer: [4096]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(ctx.io, &buffer);
    return reader.interface.allocRemaining(ctx.gpa, limit) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
}

/// Starts the command, its standard output going to standard error if `apart`.
fn spawn(
    io: Io,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    apart: bool,
) std.process.SpawnError!std.process.Child {
    var options: std.process.SpawnOptions = .{ .argv = argv, .environ_map = environ };
    if (!apart) return std.process.spawn(io, options);
    if (builtin.os.tag != .windows) {
        options.stdout = .{ .file = .stderr() };
        return std.process.spawn(io, options);
    }
    // There `.file` takes files on a disk only (Zig 0.17.0, docs/zig-issues.md), and `.inherit`
    // what this process has for standard output, which nothing else writes to meanwhile.
    const own = std.os.windows.peb().ProcessParameters;
    const stdout = own.hStdOutput;
    own.hStdOutput = own.hStdError;
    defer own.hStdOutput = stdout;
    return std.process.spawn(io, options);
}

/// Runs the command with a receiver beside it that fills `store`; its exit status.
fn record(ctx: *cli.Context, store: *Store) !u8 {
    const io = ctx.io;
    var receiver = Receiver.listen(ctx.gpa, io, store) catch |err|
        return ctx.fail("cannot listen on 127.0.0.1: {t}", .{err});
    defer receiver.deinit(io);
    var serving = try io.concurrent(Receiver.serve, .{ &receiver, io });
    defer serving.cancel(io) catch {};

    var environ = try environFor(ctx.arena, ctx.environ, receiver.listener.socket.address);
    // Ctrl-C reaches the command too, being typed at the terminal of both: it ends the
    // command, and what came until then is shown. A second one ends termancy.
    sys.signal.installWith(.{ .terminate = false });
    defer sys.signal.uninstall();
    // Unless a terminal shows both, standard output has the spans alone.
    const apart = !try Io.File.stdout().isTty(io);
    var child = spawn(io, ctx.passthrough, &environ, apart) catch |err| return spin.spawnFailed(ctx, ctx.passthrough[0], err);
    defer child.kill(io);
    const status = sys.process.exitStatus(try sys.process.waitFor(&child, io));
    try receiver.settle(io);
    serving.cancel(io) catch {};

    const failed = receiver.failed.load(.acquire);
    if (failed > 0) ctx.warn("requests that are not OTLP termancy reads: {d}", .{failed});
    if (receiver.grpc.load(.acquire)) {
        ctx.warn("the command sent OTLP over gRPC, which termancy does not read: have it " ++
            "export over HTTP (http/protobuf or http/json)", .{});
    } else if (store.spans.items.len == 0 and failed == 0) {
        ctx.warn("no spans came: the command must send them over OTLP/HTTP, and flush them " ++
            "before it ends", .{});
    }
    return status;
}

/// `environ` with what makes OpenTelemetry's SDKs send their traces to `address`.
fn environFor(
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    address: Io.net.IpAddress,
) !std.process.Environ.Map {
    var map = try environ.clone(arena);
    // Those for traces alone would win, and so would the switch that turns the SDK off.
    for ([_][]const u8{
        "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT",
        "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL",
        "OTEL_SDK_DISABLED",
    }) |name| _ = map.swapRemove(name);
    const url = try std.fmt.allocPrint(arena, "http://{f}", .{address});
    try map.put("OTEL_EXPORTER_OTLP_ENDPOINT", url);
    try map.put("OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf");
    try map.put("OTEL_TRACES_EXPORTER", "otlp");
    // Some HTTP clients would ask a proxy even for the loopback.
    const names = [_][]const u8{ "NO_PROXY", "no_proxy" };
    // Windows takes both for one.
    for (names[0..if (builtin.os.tag == .windows) 1 else 2]) |name| {
        const hosts = map.get(name) orelse "";
        const comma = if (hosts.len > 0) "," else "";
        try map.put(name, try std.mem.concat(arena, u8, &.{ hosts, comma, "127.0.0.1" }));
    }
    return map;
}

fn show(ctx: *cli.Context, store: *const Store) !void {
    if (store.invalid > 0) ctx.warn("spans without ids left out: {d}", .{store.invalid});
    if (store.refused > 0) ctx.warn(
        "too many spans (at most {d}, in {d} MiB): spans, or requests of them, left out: {d}",
        .{ Store.max_spans, Store.max_bytes >> 20, store.refused },
    );
    if (ctx.output != .text) {
        // Escapes all but ASCII, so that nothing in it acts on a terminal. Also for YAML,
        // which has JSON in it.
        const options: std.json.Stringify.Options = .{
            .whitespace = if (ctx.output == .jsonl) .minified else .indent_2,
            .escape_unicode = true,
        };
        try store.writeDocument(ctx.gpa, ctx.out, options);
        return ctx.out.writeByte('\n');
    }
    if (store.spans.items.len == 0) return;
    if (!try Io.File.stdout().isTty(ctx.io) or plain.wanted(ctx)) {
        const tree: Tree = try .init(ctx.arena, store);
        return tree.write(store, ctx.out);
    }
    // Before the screen is another's.
    try ctx.err.flush();
    var view: View = try .init(ctx.gpa, store);
    defer view.deinit();
    if (try term.run(ctx, View, &view, .{
        .alt_screen = true,
        .mouse = true,
        .selection = .{},
    })) return term.exitInterrupted(ctx);
}

const testing = std.testing;

test "the command's environment: the receiver over what was there, the rest kept" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var before: std.process.Environ.Map = .init(arena);
    try before.put("PATH", "/bin");
    try before.put("NO_PROXY", "a.test");
    try before.put("OTEL_EXPORTER_OTLP_ENDPOINT", "https://real.test");
    try before.put("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "https://traces.test");
    try before.put("OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", "grpc");
    try before.put("OTEL_SDK_DISABLED", "true");
    const map = try environFor(arena, &before, try .parse("127.0.0.1", 4000));
    const expected = [_][2][]const u8{
        .{ "PATH", "/bin" },
        .{ "NO_PROXY", "a.test,127.0.0.1" },
        // One variable to Windows, where names ignore case.
        .{ "no_proxy", if (builtin.os.tag == .windows)
            "a.test,127.0.0.1"
        else
            "127.0.0.1" },
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "http://127.0.0.1:4000" },
        .{ "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf" },
        .{ "OTEL_TRACES_EXPORTER", "otlp" },
    };
    const count = expected.len - @intFromBool(builtin.os.tag == .windows);
    try testing.expectEqual(count, map.count());
    for (expected) |pair| try testing.expectEqualStrings(pair[1], map.get(pair[0]).?);
}

test {
    testing.refAllDecls(View);
    testing.refAllDecls(Receiver);
}
