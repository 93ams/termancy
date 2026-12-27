//! `termancy cli`: commands about command-line applications built on the `cli` library:
//! termancy's own documentation, completion, and shell, and the `init` and `add` generators.

const std = @import("std");
const cli = @import("cli");
const docs = @import("docs.zig");
const init = @import("init.zig");
const add = @import("add.zig");
const generate = @import("generate.zig");
const repl = @import("repl.zig");
const compat = @import("compat.zig");
const transcript = @import("test.zig");

pub const command = cli.command(.{
    .name = "cli",
    .summary = "Generate cli applications; documentation and completion for termancy",
    .subcommands = .{
        init.command,
        add.command,
        generate.command,
        docs.command,
        compat.command,
        transcript.command,
        repl.command,
        cli.complete.command,
    },
});

test {
    std.testing.refAllDecls(docs);
    std.testing.refAllDecls(init);
    std.testing.refAllDecls(add);
    std.testing.refAllDecls(generate);
    std.testing.refAllDecls(repl);
    std.testing.refAllDecls(compat);
    std.testing.refAllDecls(transcript);
    std.testing.refAllDecls(@import("flagspec.zig"));
    std.testing.refAllDecls(@import("templates.zig"));
    std.testing.refAllDecls(@import("project.zig"));
    std.testing.refAllDecls(@import("mount.zig"));
    std.testing.refAllDecls(@import("gen/choice.zig"));
    std.testing.refAllDecls(@import("gen/names.zig"));
    std.testing.refAllDecls(@import("gen/text.zig"));
    std.testing.refAllDecls(@import("gen/model.zig"));
    std.testing.refAllDecls(@import("gen/emit.zig"));
    std.testing.refAllDecls(@import("gen/openapi.zig"));
    std.testing.refAllDecls(@import("gen/proto.zig"));
    std.testing.refAllDecls(@import("gen/services.zig"));
    std.testing.refAllDecls(@import("gen/schema.zig"));
    std.testing.refAllDecls(@import("gen/api/runtime.zig"));
}
