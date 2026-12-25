//! Every sentence `cli` shows the user, in one table an app can replace: `App.messages`.
//! English is the default. A template marks its arguments `{0}`, `{1}`, ...; `{{` is a
//! literal `{`. A translation may reorder arguments and leave some out.
//!
//! ```zig
//! const german: cli.Messages = .{
//!     .unknown_command = "unbekannter Befehl \"{0}\" für \"{1}\"",
//!     .heading_usage = "Aufruf",
//!     // ... anything not given stays English.
//! };
//! const app: cli.App = .{ .root = &root, .messages = &german };
//! ```

const std = @import("std");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

const Messages = @This();

/// The default table.
pub const english: Messages = .{};

// -- Parsing ---------------------------------------------------------------------------

too_deep: []const u8 = "command nesting is too deep",
/// {0} the word, {1} the command path.
unknown_command: []const u8 = "unknown command \"{0}\" for \"{1}\"",
/// {0} the prefix, {1} the command path, {2} and {3} two matches.
ambiguous_command: []const u8 = "ambiguous command \"{0}\" for \"{1}\": could be {2} or {3}",
/// {0} a command or value.
did_you_mean: []const u8 = "Did you mean \"{0}\"?",
/// {0} a command; the answer is yes when empty or one of `confirm_yes`'s words.
autocorrect_prompt: []const u8 = "Did you mean \"{0}\"? [Y/n] ",
/// {0} the word typed, {1} the command run instead.
autocorrect_running: []const u8 = "unknown command \"{0}\"; running \"{1}\"",
/// {0} a flag name.
did_you_mean_flag: []const u8 = "Did you mean --{0}?",
/// {0} the flag as spelled.
no_value_allowed: []const u8 = "flag {0} does not take a value",
/// {0} the flag name.
unknown_flag: []const u8 = "unknown flag: --{0}",
/// {0} the letter, {1} the bundle.
unknown_short: []const u8 = "unknown shorthand flag: '{0}' in -{1}",
/// {0} the flag as spelled.
needs_argument: []const u8 = "flag needs an argument: {0}",
/// {0} the value, {1} the flag (`--port`, or `--port (from $PORT)`).
expected_bool: []const u8 = "invalid value \"{0}\" for flag {1}: expected true or false",
/// {0} the value, {1} the flag.
expected_count: []const u8 = "invalid value \"{0}\" for flag {1}: expected a count",
/// {0} the value, {1} the flag, {2} the choices, comma-separated.
expected_one_of: []const u8 = "invalid value \"{0}\" for flag {1}: expected one of {2}",
/// {0} the value, {1} the flag, {2} the type's label.
expected_type: []const u8 = "invalid value \"{0}\" for flag {1}: expected {2}",
/// {0} the value, {1} the flag, {2} the bound.
at_least: []const u8 = "invalid value \"{0}\" for flag {1}: must be at least {2}",
/// {0} the value, {1} the flag, {2} the bound.
at_most: []const u8 = "invalid value \"{0}\" for flag {1}: must be at most {2}",
/// {0} the value, {1} the flag, {2} the bound.
too_short: []const u8 = "invalid value \"{0}\" for flag {1}: must be at least {2} characters",
/// {0} the value, {1} the flag, {2} the bound.
too_long: []const u8 = "invalid value \"{0}\" for flag {1}: must be at most {2} characters",
/// {0} the value, {1} the flag, {2} the pattern (`*.pem`).
must_match: []const u8 = "invalid value \"{0}\" for flag {1}: must match {2}",
/// {0} the value, {1} the flag, {2} what a check of the app's own says is wrong.
invalid_value: []const u8 = "invalid value \"{0}\" for flag {1}: {2}",
/// A check on a whole value, found before the command runs. {0} the flag or argument,
/// {1} the bound.
value_at_least: []const u8 = "{0}: must be at least {1}",
/// {0} the flag or argument, {1} the bound.
value_at_most: []const u8 = "{0}: must be at most {1}",
/// {0} the flag or argument, {1} the length.
value_too_short: []const u8 = "{0}: must be at least {1} long",
/// {0} the flag or argument, {1} the length.
value_too_long: []const u8 = "{0}: must be at most {1} long",
/// {0} the flag or argument, {1} the choices, comma-separated.
value_one_of: []const u8 = "{0}: must be one of {1}",
/// {0} the flag or argument, {1} the pattern.
value_must_match: []const u8 = "{0}: must match {1}",
/// {0} a list flag or argument, {1} which of its values (1 for the first), for `{0}` in
/// the messages above.
nth_value: []const u8 = "{0} (value {1})",
/// {0} a flag's environment variable, for `{1}` in the messages above.
from_env: []const u8 = "(from ${0})",
/// {0} where `App.defaults` reads, such as a file name, for `{1}` in the messages above.
from_config: []const u8 = "(from {0})",
/// {0} the flag given, {1} the flag it needs.
requires_flag: []const u8 = "flag --{0} requires --{1}",
/// {0} the flag name, {1} the command path.
not_valid_for: []const u8 = "flag --{0} is not valid for \"{1}\"",
/// {0} a flag of a choice's variant, {1} the choice's flag, {2} the variant, {3} the
/// variant given.
wrong_variant: []const u8 = "flag --{0} is for --{1} {2}, but --{1} is {3}",
/// {0} the flag name.
required_flag: []const u8 = "required flag --{0} is not set",
/// {0} the flag name, {1} its environment variable.
required_flag_env: []const u8 = "required flag --{0} is not set (nor ${1})",
/// {0} and {1} flag names.
exclusive_flags: []const u8 = "flags --{0} and --{1} cannot be used together",
/// {0} the flags, comma-separated.
together_flags: []const u8 = "flags {0} must be used together",
/// {0} the flags, comma-separated.
one_required_flag: []const u8 = "one of the flags {0} is required",
/// {0} a secret flag given `-`, {1} what else reads standard input: `--file -`, a command.
stdin_twice: []const u8 = "flag --{0} cannot read standard input: {1} reads it too",
/// {0} a secret flag, {1} the file or `stdin_name`, {2} why: a sentence below, or an error.
secret_unread: []const u8 = "cannot read --{0} from {1}: {2}",
stdin_name: []const u8 = "standard input",
stdin_terminal: []const u8 = "it is a terminal, which would show the value",
secret_empty: []const u8 = "it is empty",
secret_nul: []const u8 = "it holds a NUL byte",
/// {0} the most bytes.
secret_too_long: []const u8 = "it is longer than {0} bytes",
/// {0} the command path, {1} the minimum (1), {2} the count received.
too_few_argument: []const u8 = "\"{0}\" requires at least {1} argument, received {2}",
/// {0} the command path, {1} the minimum (not 1), {2} the count received.
too_few_arguments: []const u8 = "\"{0}\" requires at least {1} arguments, received {2}",
/// {0} the extra argument, {1} the command path.
unexpected_argument: []const u8 = "unexpected argument \"{0}\" for \"{1}\"",
/// {0} the word, {1} the positional's name, {2} the type's label.
invalid_positional: []const u8 = "invalid value \"{0}\" for <{1}>: expected {2}",
/// {0} the command name, {1} the notice.
deprecated_command: []const u8 = "command \"{0}\" is deprecated: {1}",
/// {0} the flag name, {1} the notice.
deprecated_flag: []const u8 = "flag --{0} is deprecated: {1}",

// -- Running ---------------------------------------------------------------------------

/// {0} the command path.
run_help: []const u8 = "Run '{0} --help' for usage.",
/// {0} the warning.
warning: []const u8 = "warning: {0}",
out_of_memory: []const u8 = "out of memory",
unterminated_quote: []const u8 = "unterminated quote",
/// {0} the alias typed.
alias_loop: []const u8 = "alias \"{0}\" expands to itself",
/// {0} the alias, which a command of the same name replaces.
alias_shadowed: []const u8 = "alias \"{0}\" is ignored: a command has that name",
trailing_backslash: []const u8 = "line ends with a backslash",
/// {0} the response file argument (`@args.txt`), {1} the reason.
response_file: []const u8 = "{0}: {1}",
show_help: []const u8 = "Show help",
/// {0} the question (`Command.confirm`).
confirm_prompt: []const u8 = "{0} [y/N] ",
/// The words that answer the question yes, separated by `|`, compared ignoring case.
confirm_yes: []const u8 = "y|yes",
/// {0} the command path.
confirm_needed: []const u8 = "\"{0}\" asks for confirmation; run it at a terminal or pass --yes",
confirm_declined: []const u8 = "not confirmed; nothing was done",
/// {0} the lock's name, {1} the id of the process holding it (`Context.lock`).
lock_held_by: []const u8 = "\"{0}\" is in use by process {1}; try again when it is done",
/// {0} the lock's name.
lock_held: []const u8 = "\"{0}\" is in use by another process; try again when it is done",
/// {0} the lock's name, {1} why.
lock_failed: []const u8 = "cannot lock \"{0}\": {1}",
/// {0} a flow step's title, {1} the error.
flow_failed: []const u8 = "✗ {0}: {1}",
/// {0} a flow step's title.
flow_skipped: []const u8 = "- {0}: skipped",
/// {0} a flow step's title.
flow_dry_run: []const u8 = "~ {0}: not run (dry run)",
/// {0} a flow step's title.
flow_undone: []const u8 = "↩ {0}: undone",
/// {0} a flow step's title, {1} the error.
flow_undo_failed: []const u8 = "✗ {0}: undo failed: {1}",
/// {0} the question, {1} the flag that answers it.
flow_unanswered: []const u8 = "{0}: no answer; pass --{1}",
/// `--fields`, `--sort`, or `-o csv` with a value that is not the command's rows.
columns_no_rows: []const u8 = "--fields, --sort, and -o csv do not apply to this output",
flow_canceled: []const u8 = "canceled; nothing more was done",
/// After a resumable flow stopped. {0} a step's title.
flow_saved: []const u8 = "--resume goes on from \"{0}\"",
/// {0} the command path.
flow_nothing_saved: []const u8 = "\"{0}\" has nothing to resume",
/// {0} the command path.
flow_saved_differs: []const u8 = "what \"{0}\" saved is damaged or from another version; run it " ++
    "without --resume",
/// {0} an error.
flow_unsaved: []const u8 = "cannot save how far this gets, so --resume will not work: {0}",
watch_unsupported: []const u8 = "--watch needs processes, which this system does not have",
/// Between two runs under `--watch`.
watch_waiting: []const u8 = "waiting for changes",
/// {0} the exit status of the run, not 0.
watch_failed: []const u8 = "exit status {0}; waiting for changes",
/// {0} the app, {1} the panic message (`crash.handler`).
crashed: []const u8 = "{0} crashed: {1}",
/// {0} the crash report's path.
crash_report: []const u8 = "A report is in {0}",
/// {0} the app; the report follows.
crash_no_report: []const u8 = "{0} crashed, and the report could not be saved; here it is:",
/// {0} where to report it.
crash_issues: []const u8 = "Please report it at {0}",
/// After a task `Context.parallel` canceled, or never started.
task_canceled: []const u8 = "canceled",
/// {0} an answer a flow's question refused, {1} what it takes (`int`, `list of int`).
flow_rejected: []const u8 = "invalid answer \"{0}\": expected {1}",

// -- Help ------------------------------------------------------------------------------

heading_usage: []const u8 = "Usage",
heading_aliases: []const u8 = "Aliases",
heading_commands: []const u8 = "Commands",
heading_additional: []const u8 = "Additional Commands",
heading_plugins: []const u8 = "Plugins",
heading_topics: []const u8 = "Help Topics",
heading_arguments: []const u8 = "Arguments",
heading_flags: []const u8 = "Flags",
heading_global_flags: []const u8 = "Global Flags",
heading_examples: []const u8 = "Examples",
usage_flags: []const u8 = "[flags]",
usage_command: []const u8 = "<command>",
usage_args: []const u8 = "[args...]",
/// {0} the command name.
help_flag: []const u8 = "Help for {0}",
help_command: []const u8 = "Help about any command",
/// {0} the words searched for (`help --search`).
search_none: []const u8 = "no command mentions \"{0}\"",
quiet_flag: []const u8 = "Suppress warnings",
yes_flag: []const u8 = "Answer yes to the confirmation",
dry_run_flag: []const u8 = "Show what would change, without changing anything",
resume_flag: []const u8 = "Go on where the last run stopped",
watch_flag: []const u8 = "Run again when a file it uses changes",
output_flag: []const u8 = "Output format",
fields_flag: []const u8 = "Only these fields, in this order",
sort_flag: []const u8 = "Order by this field; -<field> for descending",
/// {0} the secret flag's name, for the help of `--{0}-file`.
file_flag: []const u8 = "Read --{0} from this file",
verbose_flag: []const u8 = "Log more: -v info, -vv debug, -vvv trace",
log_level_flag: []const u8 = "The least severe log messages to show",
color_flag: []const u8 = "When to use color",
version_flag: []const u8 = "Print the version",
/// {0} the command path.
more_information: []const u8 = "Use \"{0} <command> --help\" for more information about a command.",
/// {0} the default.
default_value: []const u8 = "(default {0})",
/// {0} the variable.
env_variable: []const u8 = "[env: {0}]",
/// {0} where else a flag's value can be set, such as `$PORT, port in app.toml`.
also_set: []const u8 = "(also {0})",
required: []const u8 = "(required)",
/// {0} and {1} the bounds.
range: []const u8 = "({0} to {1})",
/// {0} the bound.
minimum: []const u8 = "(at least {0})",
/// {0} the bound.
maximum: []const u8 = "(at most {0})",

// -- Structured errors (`Context.report`, `problem.explainCommand`) ---------------------

/// {0} the code, {1} the message.
problem_code: []const u8 = "{0}: {1}",
/// {0} what to do.
problem_hint: []const u8 = "hint: {0}",
/// {0} a link.
problem_docs: []const u8 = "see {0}",
/// {0} the code typed.
problem_unknown_code: []const u8 = "no error code \"{0}\"",

// -- Installing (`install.command`, `install.uninstall_command`) ------------------------

/// {0} the program's new path.
install_copied: []const u8 = "installed {0}",
/// {0} the running program, {1} where it would go.
install_would_copy: []const u8 = "would copy {0} to {1}",
install_no_home: []const u8 = "cannot tell where programs go: $HOME (%LOCALAPPDATA% on " ++
    "Windows) is not set; give --dir",
install_no_executable: []const u8 = "cannot find the running program",
install_no_shell: []const u8 = "no completion script installed: cannot tell the shell from " ++
    "$SHELL, or it has no place for one",
install_no_man: []const u8 = "no man pages installed: this system has no place for them",
/// {0} how many pages, {1} the directory.
install_wrote_man: []const u8 = "wrote {0} man pages to {1}",
/// {0} how many pages, {1} the directory.
install_would_write_man: []const u8 = "would write {0} man pages to {1}",
/// {0} the directory.
install_not_on_path: []const u8 = "{0} is not on PATH; add it to run the program by name",
/// {0} the directory, {1} the shell's startup file, {2} the line.
install_add_line: []const u8 = "{0} is not on PATH; add this line to {1}:\n  {2}",
/// {0} the startup file.
install_ask_add: []const u8 = "Add it to {0} now?",
/// {0} the startup file.
install_added_line: []const u8 = "added the line to {0}; open a new shell to use it",
uninstall_nothing: []const u8 = "nothing to uninstall: no install was recorded",
/// {0} a file.
uninstall_removed: []const u8 = "removed {0}",
/// {0} a file.
uninstall_would_remove: []const u8 = "would remove {0}",
/// {0} the line, {1} the file.
uninstall_removed_line: []const u8 = "removed \"{0}\" from {1}",
/// {0} the line, {1} the file.
uninstall_would_remove_line: []const u8 = "would remove \"{0}\" from {1}",
/// {0} the program.
uninstall_running: []const u8 = "{0} is running and cannot delete itself; delete it once it " ++
    "has exited",

// -- Logging in (`auth.commands`) ------------------------------------------------------

/// {0} the address.
auth_open_url: []const u8 = "Opening the browser to log in. If it does not open, visit:\n{0}",
/// {0} the address, {1} the code.
auth_enter_code: []const u8 = "To log in, visit {0} and enter the code {1}",
auth_logged_in: []const u8 = "Logged in.",
/// {0} who.
auth_logged_in_as: []const u8 = "Logged in as {0}.",
auth_logged_out: []const u8 = "Logged out.",
auth_not_revoked: []const u8 = "the login is forgotten here, but the service did not confirm " ++
    "that it ended",
auth_not_logged_in: []const u8 = "not logged in",
auth_expired: []const u8 = "the login has expired; log in again",
auth_denied: []const u8 = "the login was refused",
auth_timed_out: []const u8 = "nobody finished logging in in time",
auth_failed: []const u8 = "the service did not accept the login",
auth_no_device: []const u8 = "the service has no login by code",
auth_unreachable: []const u8 = "cannot reach the login service",
auth_no_keychain: []const u8 = "no keychain to keep the login in (on Linux: secret-tool, and a " ++
    "running keyring)",

// -- Exit statuses, in documentation (`docs.exitStatuses`) -----------------------------

status_success: []const u8 = "Success",
status_failure: []const u8 = "The command failed",
status_usage: []const u8 = "Usage error: an unknown command or flag, or a bad value",
status_cannot_run: []const u8 = "A plugin was found but could not be started",
status_interrupted: []const u8 = "Interrupted (Ctrl-C)",

/// Writes `template` with `{n}` replaced by `args[n]`; a reference past the end of `args`
/// is written as is. The same as a check's reason (`field.render`).
pub const render = @import("field").render;

/// `render` into a new string in `arena`.
pub fn text(
    arena: Allocator,
    template: []const u8,
    args: []const []const u8,
) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    render(&out.writer, template, args) catch return error.OutOfMemory;
    return out.written();
}

/// Deprecated: use `text`.
pub const allocRender = text;

const testing = std.testing;

test "allocRender is text" {
    try testing.expectEqual(&text, &allocRender);
}

test text {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("b, a", try text(arena.allocator(), "{1}, {0}", &.{ "a", "b" }));
}

test render {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render(&out.writer, "{1} before {0}, {{literal}}, {9}, {x}", &.{ "a", "b" });
    try testing.expectEqualStrings("b before a, {literal}}, {9}, {x}", out.written());
}

test "every English template renders its own arguments" {
    // A template naming an argument its callers never pass would print `{n}` to users.
    inline for (@typeInfo(Messages).@"struct".field_names) |name| {
        const template = @field(english, name);
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try render(&out.writer, template, &.{ "a", "b", "c", "d" });
        try testing.expect(std.mem.indexOf(u8, out.written(), "{") == null);
    }
}
