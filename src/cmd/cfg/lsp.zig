//! `termancy cfg lsp`: `cfg.lsp` as a program that an editor starts.

const cli = @import("cli");
const field = @import("field");
const cfg = @import("cfg");
const load = @import("load.zig");

const Flags = struct {
    schema: ?[]const u8 = null,
};
const flags = cli.flags(Flags, field.Set(.{field.Spec(Flags){ .fields = .{
    .schema = .{ .help = "The JSON Schema for files that do not name a local one" },
} }}), .{ .fields = .{
    .schema = .{ .value_name = "file", .complete = .from(load.completeConfigFiles) },
} });

pub const command = cli.command(.{
    .name = "lsp",
    .summary = "Check, complete, and explain configuration files in an editor",
    .description =
    \\Speak the Language Server Protocol on standard input and output. Not for typing at:
    \\configure an editor to start this command for TOML, YAML, JSON, ZON, dotenv, INI, HCL,
    \\or KDL files. It shows syntax errors and what does not match the file's JSON Schema,
    \\completes keys and values, and says on hover what a key is for.
    \\
    \\A file names its schema as "termancy cfg init --schema" writes it: with a "#:schema"
    \\comment in TOML, "# yaml-language-server: $schema=" in YAML, or the key "$schema" in
    \\JSON. Schemas are read from local files only: for a file that names a URL, or nothing,
    \\give --schema.
    ,
    .group = "File Commands",
    .flags = flags,
    .reads_stdin = true,
    .examples =
    \\termancy cfg lsp --schema app.schema.json
    ,
    .run = run,
});

fn run(ctx: *cli.Context, values: Flags) !void {
    const in = ctx.in orelse return ctx.fail("lsp needs standard input", .{});
    const schema = if (values.schema) |file| try load.parseFile(ctx, file, null) else null;
    cfg.lsp.serve(ctx.gpa, ctx.io, in, ctx.out, .{
        .schema = schema,
        .name = "termancy",
    }) catch |err| return switch (err) {
        error.NotShutDown => ctx.exit(1),
        error.InvalidHeader => ctx.fail(
            "what came on standard input is not a language client's message",
            .{},
        ),
        else => |e| e,
    };
}
