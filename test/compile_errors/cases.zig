//! Compile-error tests: each `<name>.zig` here declares a command the `cli` library (or a
//! model the `tui` one) must reject at compile time. `zig build compile-errors` compiles
//! every case on its own, with the libraries as its only dependencies, and expects exit
//! status 1 and the message below on standard error.

const std = @import("std");

const Case = struct {
    /// The file `test/compile_errors/<name>.zig`.
    name: []const u8,
    /// A substring of the compiler's error output.
    message: []const u8,
};

const cases = [_]Case{
    .{
        .name = "unknown_spec_field",
        .message = "cli.command(\"app\"): unknown spec field 'sumary'; did you mean 'summary'?",
    },
    .{ .name = "missing_name", .message = "cli.command: a command needs a .name" },
    .{ .name = "unknown_flag_option_field", .message = "no field named 'prot' in struct" },
    .{ .name = "spec_unknown_field", .message = "no field named 'zzz' in struct" },
    .{
        .name = "count_not_integer",
        .message = "cli: --verbose: .count needs an integer field, found bool",
    },
    .{ .name = "split_not_list", .message = "cli: --tag: .split needs a list field" },
    .{
        .name = "list_of_structs_flag",
        .message = "cli: mirrors: a list of structs cannot be flags; set .internal = true",
    },
    .{
        .name = "each_not_list",
        .message = "each_not_list.Flags.port: .each is for lists; use .checks",
    },
    .{
        .name = "check_wrong_type",
        .message = ".from on a u16 needs a function taking u16, not []const u8",
    },
    .{ .name = "duplicate_long", .message = "cli: duplicate flag --port" },
    .{ .name = "duplicate_short", .message = "cli: duplicate short flag -p" },
    .{ .name = "help_reserved", .message = "cli: --help is reserved" },
    .{ .name = "duplicate_subcommand", .message = "cli: duplicate subcommand get" },
    .{ .name = "duplicate_alias", .message = "cli: duplicate subcommand rm" },
    .{ .name = "constraint_unknown_flag", .message = "has no member named 'yml'" },
    .{
        .name = "handler_first_param",
        .message = "cli.command(\"app\"): a handler's first parameter must be *cli.Context",
    },
    .{
        .name = "handler_three_params",
        .message = "cli.command(\"app\"): " ++
            "a handler's third parameter must be the .args struct type",
    },
    .{
        .name = "handler_generic_flags",
        .message = "cli.command(\"app\"): a handler's flags parameter needs a concrete type",
    },
    .{
        .name = "unsupported_flag_type",
        .message = "cli: *const unsupported_flag_type.Point is not a supported flag type",
    },
    .{ .name = "flags_not_struct", .message = "cli: flags must be a struct, found u8" },
    .{
        .name = "unknown_args_field",
        .message = "cli.command(\"app\"): unknown field 'maxx' in Command.Args" ++
            "; did you mean 'max'?",
    },
    .{
        .name = "one_of_not_string",
        .message = ".oneOf needs a string, found u8; an enum gives choices by itself",
    },
    .{ .name = "bounds_not_numeric", .message = "MinMaxNeedANumberOrOrder([]const u8)" },
    .{
        .name = "args_required_after_optional",
        .message = "cli.args(args_required_after_optional.Args): " ++
            "required positional second follows an optional one",
    },
    .{
        .name = "args_list_not_last",
        .message = "cli.args(args_list_not_last.Args): " ++
            "only the last positional may be a list: files",
    },
    .{
        .name = "completer_signature",
        .message = ".complete must be fn (*cli.Context, []const u8) ![]const cli.Candidate",
    },
    .{
        .name = "columns_without_output",
        .message = "cli.command(\"app\"): .columns needs .output = true",
    },
    .{
        .name = "columns_own_json",
        .message = "cli: .columns: columns_own_json.Row writes its own JSON (jsonStringify)",
    },
    .{
        .name = "from_file_not_secret",
        .message = "cli: --token: .from_file is for secrets; set .secret in the field's spec",
    },
    .{
        .name = "mcp_with_confirm",
        .message = "cli.command(\"app\"): .mcp would skip its .confirm; " ++
            "allow it with .skip_confirmation = true",
    },
    .{
        .name = "mcp_reads_stdin",
        .message = "cli.command(\"app\"): .mcp cannot offer a command that reads standard input",
    },
    .{
        .name = "mcp_passthrough",
        .message = "cli.command(\"app\"): .mcp cannot offer a command with .passthrough",
    },
    .{
        .name = "watch_reads_stdin",
        .message = "cli.command(\"app\"): .watch gives its runs no standard input, which " ++
            ".reads_stdin needs",
    },
    .{ .name = "mcp_unknown_hint", .message = "cli: unknown field 'readonly' in Command.Mcp" },
    // `cfg`: `.zon` defaults are checked against the settings struct when imported.
    .{ .name = "zon_defaults_unknown_field", .message = "unexpected field 'prot'" },
    .{ .name = "zon_defaults_wrong_type", .message = "expected type 'u16'" },
    // `tui`: the test driver frees a model only through a `deinit` it can call.
    .{
        .name = "driver_deinit_signature",
        .message = "tui.testing.Driver(driver_deinit_signature.Model): deinit must be " ++
            "fn (*driver_deinit_signature.Model) void or " ++
            "fn (*driver_deinit_signature.Model, std.mem.Allocator) void, " ++
            "found fn (*driver_deinit_signature.Model, u8) void",
    },
    .{
        .name = "model_no_view",
        .message = "model_no_view.Model has no view; a model needs",
    },
    .{
        .name = "model_view_signature",
        .message = "pub fn view(model: *const Model, w: *std.Io.Writer) std.Io.Writer.Error!void",
    },
    .{
        .name = "model_update_returns",
        .message = "model_update_returns.Model.update: it returns void; a model has it as",
    },
    .{
        .name = "model_message_undeclared",
        .message = "for messages of its own, the model declares `pub const Message = T;`",
    },
    .{
        .name = "model_misnamed_hook",
        .message = "model_misnamed_hook.Model.onStart is never called; the program calls start",
    },
    .{
        .name = "stack_screen_signature",
        .message = "stack_screen_signature.Model.view: it is fn (*const stack_screen_signature.Model)",
    },
};

/// Adds one `zig build-obj` run per case to `step`.
pub fn addCases(b: *std.Build, step: *std.Build.Step) void {
    const cli_root = b.path("src/cli/root.zig");
    const term_root = b.path("src/term/root.zig");
    const field_root = b.path("src/field/root.zig");
    const tui_root = b.path("src/tui/root.zig");
    const local_cache: std.Build.LazyPath = .{ .relative = .{ .base = .local_cache } };
    const global_cache: std.Build.LazyPath = .{ .relative = .{ .base = .global_cache } };
    for (cases) |case| {
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build-obj", "-fno-emit-bin" });
        run.setName(b.fmt("compile error: {s}", .{case.name}));
        run.addArg("--zig-lib-dir");
        run.addDirectoryArg(.zig_lib);
        run.addArg("--cache-dir");
        run.addDirectoryArg(local_cache);
        run.addArg("--global-cache-dir");
        run.addDirectoryArg(global_cache);
        run.addArgs(&.{ "--dep", "cli", "--dep", "tui", "--dep", "field" });
        run.addPrefixedFileArg("-Mroot=", b.path(b.fmt("test/compile_errors/{s}.zig", .{
            case.name,
        })));
        run.addArgs(&.{ "--dep", "term", "--dep", "field", "--dep", "proctree" });
        run.addPrefixedFileArg("-Mcli=", cli_root);
        run.addArgs(&.{ "--dep", "term" });
        run.addPrefixedFileArg("-Mtui=", tui_root);
        run.addPrefixedFileArg("-Mterm=", term_root);
        run.addPrefixedFileArg("-Mfield=", field_root);
        run.addPrefixedFileArg("-Mproctree=", b.path("src/proctree/root.zig"));
        // The library's other files are inputs too, but are not named on the command line;
        // rerunning every time is cheaper than keeping a list of them here.
        run.has_side_effects = true;
        run.expectStdErrMatch(case.message);
        run.expectExitCode(1);
        step.dependOn(&run.step);
    }
}
