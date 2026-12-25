//! `termancy cfg view`: a file of any format as a tree that folds, over the `jsonview`
//! component.

const std = @import("std");
const cli = @import("cli");
const field = @import("field");
const cfg = @import("cfg");
const load = @import("load.zig");
const files = @import("files.zig");
const term = @import("../ui/term.zig");
const plain = @import("../ui/plain.zig");
const JsonView = @import("../tui/registry/jsonview.zig");
const Json = std.json.Value;

const Flags = struct {
    from: ?files.FileFormat = null,
    secret: []const []const u8 = &.{},
    reveal: bool = false,
};
const view_flags = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .from = .{ .help = "Format to read (default: from the extension)" },
    .secret = .{ .help = "Also redact this key, or everything under it; repeatable" },
    .reveal = .{ .help = "Do not redact secrets" },
} }}), .{ .fields = .{
    .from = .{ .short = 'f' },
    .secret = .{ .value_name = "key" },
} });

pub const command = cli.command(.{
    .name = "view",
    .summary = "Browse a file as a tree: fold, search, copy values and their keys",
    .description =
    \\Show <file>, of any format termancy reads, as a tree. Arrows (or h, j, k, l) move,
    \\open, and fold, E opens everything and C folds it, / searches keys and values, y copies
    \\a value and p its key, as "termancy cfg get" takes it; q quits.
    \\
    \\Values that look secret show as "<redacted>", as "termancy cfg redact" picks them;
    \\--secret names more keys and --reveal shows them all. When standard output is not a
    \\terminal, or ACCESSIBLE is set, the file is printed instead, in the --output format
    \\(YAML for text).
    \\
    \\Keys under "profiles" are for --profile: "termancy cfg get" does not read them.
    ,
    .group = files.group,
    .flags = view_flags,
    .args = .{ .min = 1, .max = 1, .usage = "<file|->", .complete = load.completeConfigFiles },
    .examples =
    \\termancy cfg view app.toml
    \\termancy cfg view compose.yaml --secret services.db.environment
    \\curl -s https://example.com/data.json | termancy cfg view - --from json
    ,
    .run = run,
});

fn run(ctx: *cli.Context, flags: Flags) !void {
    const file = ctx.args[0];
    if (std.mem.eql(u8, file, "-") and flags.from == null) {
        return ctx.fail("reading standard input needs --from", .{});
    }
    const format = if (flags.from) |f| f.toCfg() else cfg.Format.fromPath(file) orelse
        return ctx.fail("{s}: unknown format; pass --from", .{file});
    const source = try load.readSource(ctx, file);
    if (cfg.encrypted.isEncrypted(source)) {
        return ctx.fail("{s}: encrypted; see termancy cfg show -c {s}", .{ file, file });
    }
    var tree = try load.parseText(ctx, file, source, format);
    if (!flags.reveal) {
        var keys: std.ArrayList([]const u8) = .empty;
        try files.secretKeys(ctx.arena, tree, "", false, flags.secret, &keys);
        for (keys.items) |key| {
            try tree.put(ctx.arena, key, .{ .string = cfg.Config.redacted });
        }
    }
    if (!try std.Io.File.stdout().isTty(ctx.io) or plain.wanted(ctx)) {
        return load.writeValue(ctx, tree, (try ctx.flags(load.Global)).output);
    }
    const document = try toJson(ctx.arena, tree);
    var view: JsonView = try .init(ctx.gpa, &document);
    defer view.deinit();
    // What a glance takes in is shown whole.
    if (view.nodes.items.len <= 100) view.setAllOpen(true);
    if (try term.run(ctx, JsonView, &view, .{
        .alt_screen = true,
        .mouse = true,
        .selection = .{},
    })) return term.exitInterrupted(ctx);
}

/// `value` as JSON has it: a date is its text.
fn toJson(arena: std.mem.Allocator, value: cfg.Value) std.mem.Allocator.Error!Json {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .int => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string, .datetime => |text| .{ .string = text },
        .array => |array| {
            const items = try arena.alloc(Json, array.items.len);
            for (items, array.items) |*to, item| to.* = try toJson(arena, item);
            return .{ .array = .fromOwnedSlice(arena, items) };
        },
        .table => |table| {
            var object: std.json.ObjectMap = .empty;
            var it = table.iterator();
            while (it.next()) |entry| {
                const item = try toJson(arena, entry.value_ptr.*);
                try object.put(arena, entry.key_ptr.*, item);
            }
            return .{ .object = object };
        },
    };
}

const testing = std.testing;

test "each path the view copies is one cfg get reads, to the same value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sources = [_]struct { cfg.Format, []const u8 }{
        .{
            .json,
            \\{"a.b":{"q\"uote":1,"back\\slash":[true,{"":null}],"":{"x":"y"}},"0":[[1,2],[3]],
            \\ "line\nbreak":1,"\"quoted\"":2," ":3,"é":4,"..":5}
        },
        .{ .yaml, "a:\n  - b: 1\n    'c.d': [x, y]\n  - 2\n'': 1\n" },
        .{ .toml, "t = 2024-01-02\n[[s]]\nh = 'x'\n[[s]]\n\"p.q\" = 0.5\n" },
        .{ .dotenv, "A=1\nSERVER__PORT=2\n" },
        .{ .ini, "top=1\n[sec.tion]\nkey = v\n" },
    };
    for (sources) |entry| {
        const format, const source = entry;
        var config: cfg.Config = .init(testing.allocator);
        defer config.deinit();
        try config.loadText("test", source, format, null);
        const document = try toJson(arena, try format.parse(arena, source, null));
        var view: JsonView = try .init(testing.allocator, &document);
        defer view.deinit();
        for (view.nodes.items[1..], 1..) |node, i| {
            var path: std.Io.Writer.Allocating = .init(arena);
            try view.writePath(&path.writer, @intCast(i));
            const got = try config.get(path.written()) orelse {
                std.debug.print("{t}: {s} is not set\n", .{ format, path.written() });
                return error.TestUnexpectedResult;
            };
            const options: std.json.Stringify.Options = .{};
            try testing.expectEqualStrings(
                try std.json.Stringify.valueAlloc(arena, node.value.*, options),
                try std.json.Stringify.valueAlloc(arena, try toJson(arena, got), options),
            );
        }
    }
}
