//! An application: a command tree plus what the runner needs to execute it.
//!
//! ```zig
//! pub fn main(init: std.process.Init) u8 {
//!     const app: cli.App = .{ .root = &root, .version = "1.2.0" };
//!     return app.run(init);
//! }
//! ```
//!
//! `run` reads the process arguments and environment and writes to the real standard
//! streams; `execute` takes all of those as parameters, which is how tests drive an app.
//!
//! Exit statuses: 0 success, 1 a handler failed, 2 a usage error. `error_status` can map
//! specific handler errors to other statuses, and `exit_statuses` document them.

const std = @import("std");
const sets = @import("sets.zig");
const field_ = @import("field");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Command = @import("Command.zig");
const Flag = @import("Flag.zig");
const Context = @import("Context.zig");
const parse = @import("parse.zig");
const secret_input = @import("secret_input.zig");
const help = @import("help.zig");
const complete = @import("complete.zig");
const shell = @import("field").shell;
const terminal = @import("terminal.zig");
const plugin = @import("plugins.zig");
const Messages = @import("Messages.zig");
const interrupt = @import("interrupt.zig");
const prompt = @import("prompt.zig");
const paging = @import("pager.zig");
const stats = @import("usage.zig");
const crash = @import("crash.zig");
const repl = @import("repl.zig");
const i18n = @import("i18n.zig");
const flow = @import("flow.zig");
const Theme = @import("Theme.zig");
const Level = @import("term").capability.Color;
const ansi = @import("term").ansi;

const App = @This();

/// The command ran.
pub const exit_success: u8 = 0;
/// A handler failed.
pub const exit_failure: u8 = 1;
/// The command line was wrong.
pub const exit_usage: u8 = 2;
/// The configuration was wrong (`Context.configError`): `EX_CONFIG` from `sysexits.h`.
pub const exit_config: u8 = 78;
/// A write to standard output failed, almost always because the reader went away
/// (`app | head`). 128 + SIGPIPE, the status a process killed by that signal reports.
pub const exit_broken_pipe: u8 = 141;

root: *const Command,
/// Printed by `--version` as `<name> <version>`. Without it there is no `--version`.
version: ?[]const u8 = null,
/// The name used in messages and completion scripts. Defaults to the root's name.
name: ?[]const u8 = null,
/// Handed to handlers as `ctx.data(*T)`.
data: ?*anyopaque = null,
/// Maps a handler's error to an exit status. Errors it returns null for are reported by
/// name with status 1.
error_status: ?*const fn (err: anyerror) ?u8 = null,
/// What the app's own statuses (from `error_status` or `ctx.exit`) mean, for the "Exit
/// status" section `docs.command` writes after the runner's own 0, 1, 2, 126 (with
/// `plugin_prefix`), and 130. Meanings are translated as `ctx.tr` translates.
exit_statuses: []const @import("docs.zig").ExitStatus = &.{},
/// Offer `help [command...]` on the root, unless the root has its own `help`.
help_command: bool = true,
/// Mount `complete.command` (`completion <shell>`) on the root, unless the root has its own
/// `completion`. Turn this off to mount it elsewhere in the tree. The hidden `__complete`
/// the scripts call is answered at the root either way.
completion_command: bool = true,
/// Accept `-q`/`--quiet` on every command: it suppresses warnings (`Context.warn` and
/// deprecation notices), never errors. A user flag named `quiet` or using `-q` wins.
quiet_flag: bool = true,
/// Accept `--color auto|always|never` on every command: `always` and `never` override what
/// `NO_COLOR`, `FORCE_COLOR`, and the terminal say, for help, the runner's messages, and
/// `ctx.color`/`ctx.err_color`. A flag named `color` on the root wins.
color_flag: bool = false,
/// Expand an argument `@file` (before any `--`) into the words of `file`, split as a shell
/// would without expansions (`#` starts a comment). For command lines too long for the
/// system, and argument lists kept in files. Words read from a file are not expanded again.
response_files: bool = false,
/// Accept an unambiguous prefix of a subcommand (`app conf` for `app config`). Off by
/// default: adding a subcommand can make a prefix that scripts rely on ambiguous.
prefix_matching: bool = false,
/// Replacements for parts of every help page: header, usage, footer.
help_sections: help.Sections = .{},
/// Run `<plugin_prefix><name>` from `PATH` for a first argument `name` that is not a
/// command, as git runs `git-<name>`: `"app-"` makes `app deploy` run `app-deploy`. Root
/// help lists the plugins found and completion offers them. See `plugins.zig`.
plugin_prefix: ?[]const u8 = null,
/// Every sentence the library shows the user; replace it to translate them. See
/// `Messages.zig`.
messages: *const Messages = &Messages.english,
/// Run the command as a task and cancel it on Ctrl-C: its next `std.Io` call returns
/// `error.Canceled`, `cleanup` hooks run, and the exit status is 130. Without it, Ctrl-C
/// has its default effect, ending the process at once. See `interrupt.zig`.
cancel_on_interrupt: bool = false,
/// Asks for a required flag with a `.prompt` that was not given, when the run is
/// interactive. See `prompt.zig`.
prompter: prompt.Prompter = prompt.line,
/// Translations to choose from by the user's locale (`App.locale`, else `LC_ALL`,
/// `LC_MESSAGES`, `LANG`): of the library's sentences, help, and the app's own text
/// (`ctx.tr`). Empty: English, and the environment is not read. See `i18n.zig`.
translations: []const i18n.Translation = &.{},
/// The locale to use instead of the environment's, such as from a `--lang` flag or a
/// setting.
locale: ?[]const u8 = null,
/// Whether a feature named by a command's or flag's `.feature` is on. Default: the
/// environment variable of that name is set to a true value (`1`, `true`, `yes`, `on`).
feature_enabled: ?*const fn (name: []const u8, environ: *const std.process.Environ.Map) bool = null,
/// The user's own commands, as git's `alias.<name>`: `.{ "co", "checkout -b" }` makes
/// `app co x` run `app checkout -b x`. The expansion is split as a shell would, without
/// expansions. A command of the same name wins. Usually read from a configuration file.
aliases: []const [2][]const u8 = &.{},
/// Values for flags given neither on the command line nor in their variable: usually a
/// configuration file, `.from(&config, .{})` for a `cfg.Config`. See `cli.Defaults` and
/// `defaults.zig`.
defaults: ?parse.Defaults = null,
/// Code around every command, outermost first: timing, logging, errors, authentication.
/// See `Context.Middleware`.
middleware: []const Context.Middleware = &.{},
/// How `cli.Flow` asks its questions; null for plain lines (see `flow.zig`).
asker: ?flow.Asker = null,
/// What an unknown command close to a known one does, as git's `help.autocorrect`: `.off`
/// is the usage error with its "Did you mean" line; `.prompt` asks "Did you mean
/// "deploy"? [Y/n]" and runs it on yes; `.run` says so and runs it. Only in an interactive
/// run: piped and scripted runs, and runs under CI, get the usage error.
autocorrect: Autocorrect = .off,
/// Renders the commands' descriptions and help topics, written in Markdown, where help
/// takes color: `cli.help.markdown` draws headings, lists, emphasis, code, and links
/// (hyperlinks the terminal can follow). Elsewhere, and when null, they are written as they
/// are. Only an app that names a renderer links it in.
markdown_help: ?help.TextRenderer = null,
/// Show help taller than the terminal through `$PAGER` (else `less -FRX`), as git does.
/// Only when standard output is a terminal. See `pager.zig`.
pager: bool = false,
/// How help and the runner's messages look on a stream that takes color. See `Theme.zig`.
theme: *const Theme = &.default,

/// Count which commands and flags are used, in a file in the app's state directory
/// (`$XDG_STATE_HOME/<app>/usage`, `~/Library/Application Support/<app>/state/usage`,
/// `%LOCALAPPDATA%\<app>\state\usage`), never sent anywhere; the hidden command
/// `<app> __usage` prints the counts. Flag values are not kept. See `usage.zig`.
usage_stats: bool = false,

/// The choices of `App.autocorrect`.
pub const Autocorrect = enum { off, prompt, run };

/// Everything an execution reads and writes. `run` builds one from the process.
pub const Environment = struct {
    io: Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,
    /// The columns help wraps to.
    columns: u16 = help.default_width,
    /// How many colors standard output takes, for help and `ctx.color`.
    color: Level = .none,
    /// How many colors standard error takes, for messages and `ctx.err_color`.
    err_color: Level = .none,
    /// Standard input, for prompts; prompts happen only when this is set and `interactive`.
    in: ?*Io.Reader = null,
    /// Standard input and standard error are terminals and the run is not under CI (see
    /// `terminal.interactive`): missing flags may be asked for.
    interactive: bool = false,
    /// The terminal standard input is, for a prompter that changes its modes.
    terminal: ?Io.File = null,
    /// The rows of the terminal standard output is; null when it is not one. Help taller
    /// than this goes through the pager, with `App.pager`.
    rows: ?u16 = null,
    /// What `in` is to a secret flag given `-` (see `secret_input.zig`).
    /// Experimental: see docs/stability.md.
    stdin: secret_input.Stdin = .free,
    /// Where `in` notes why it could not be read.
    in_err: ?*const ?Io.File.Reader.Error = null,
};

/// Runs the application as the process: arguments from `init`, output to the standard
/// streams. Returns the exit status, for `main` to return.
pub fn run(app: App, init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    const argv = init.minimal.args.toSlice(arena) catch return app.oom();
    const args = arena.alloc([]const u8, argv.len -| 1) catch return app.oom();
    for (args, argv[@min(1, argv.len)..]) |*arg, os_arg| arg.* = os_arg;
    // Windows: a console on its default code page would garble UTF-8 both ways.
    const code_pages = terminal.useUtf8();
    defer terminal.restoreCodePages(code_pages);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    // Standard streams are streams (pipes have no position), and an inherited
    // asynchronous handle needs the nonblocking flag (`terminal.standardStream`).
    var out = terminal.standardStream(Io.File.stdout()).writerStreaming(init.io, &out_buffer);
    var err_file = terminal.standardStream(Io.File.stderr()).writerStreaming(init.io, &err_buffer);
    var err: LineFlushed = .{ .inner = &err_file.interface };
    var in_buffer: [1024]u8 = undefined;
    var in = terminal.standardStream(Io.File.stdin()).readerStreaming(init.io, &in_buffer);
    const in_tty = Io.File.stdin().isTty(init.io) catch false;
    const interactive = terminal.interactive(
        init.environ_map,
        in_tty,
        Io.File.stderr().isTty(init.io) catch false,
    );
    const columns = terminal.width(init.io, Io.File.stdout());
    const out_tty = Io.File.stdout().isTty(init.io) catch false;
    const err_tty = Io.File.stderr().isTty(init.io) catch false;
    const status = app.execute(.{
        .io = init.io,
        .gpa = init.gpa,
        .environ = init.environ_map,
        .out = &out.interface,
        .err = &err.interface,
        .columns = terminal.helpWidth(columns, init.environ_map, help.default_width),
        .color = terminal.colorLevel(init.environ_map, out_tty),
        .err_color = terminal.colorLevel(init.environ_map, err_tty),
        .in = &in.interface,
        .interactive = interactive,
        .terminal = if (interactive) Io.File.stdin() else null,
        .rows = if (columns != null) terminal.height(init.io, Io.File.stdout()) else null,
        .stdin = if (in_tty) .terminal else .free,
        .in_err = &in.err,
    }, args);
    // A closed stdout (`app | head`) is not worth a second error.
    out.interface.flush() catch {};
    err.interface.flush() catch {};
    return status;
}

/// Standard error as `run` gives it to handlers: a write that holds a line break reaches the
/// stream at once, so messages show as they happen without a `flush`, while the bytes of
/// one line still go out together.
const LineFlushed = struct {
    inner: *Io.Writer,
    interface: Io.Writer = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &.{} },

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const lf: *LineFlushed = @fieldParentPtr("interface", w);
        const n = try lf.inner.writeSplat(data, splat);
        for (data) |bytes| {
            if (std.mem.indexOfScalar(u8, bytes, '\n') != null) return lf.flushed(n);
        }
        return n;
    }

    fn flushed(lf: *LineFlushed, n: usize) Io.Writer.Error!usize {
        try lf.inner.flush();
        return n;
    }

    fn flush(w: *Io.Writer) Io.Writer.Error!void {
        const lf: *LineFlushed = @fieldParentPtr("interface", w);
        try lf.inner.flush();
    }
};

fn oom(app: App) u8 {
    std.debug.print("{s}\n", .{app.messages.out_of_memory});
    return exit_failure;
}

/// The application's name for messages.
pub fn displayName(app: App) []const u8 {
    return app.name orelse app.root.name;
}

/// Executes one invocation: `args` excludes the program name. Never returns an error; every
/// failure becomes a message on `env.err` and a non-zero status.
pub fn execute(app: App, env: Environment, args: []const []const u8) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(env.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const translation = app.translationFor(env.environ);
    var localized = app;
    if (translation) |t| if (t.messages) |m| {
        localized.messages = m;
    };
    return localized.executeIn(arena, env, args, translation) catch |err| switch (err) {
        error.OutOfMemory => {
            const name = app.displayName();
            app.theme.writePrefix(env.err, env.err_color, name, .@"error") catch {};
            env.err.print("{s}\n", .{app.messages.out_of_memory}) catch {};
            return exit_failure;
        },
        error.WriteFailed => exit_failure,
    };
}

/// Executes one command line, for embedding an app in a REPL or a host without a process:
/// `line` is split into words as a POSIX shell would, without expansions (see `shell.zig`),
/// then executed as by `execute`. A line that cannot be split, such as one with an
/// unterminated quote, is a usage error (status 2). An empty line runs the root.
pub fn executeLine(app: App, env: Environment, line: []const u8) u8 {
    return app.executeLineIn(env, &.{}, line);
}

/// `executeLine` inside a group: `path` (subcommand names below the root) goes before the
/// words of `line`, so `migrate` runs `db migrate`. A line starting with `help` asks for
/// help on the commands of the group (`help db migrate`).
pub fn executeLineIn(app: App, env: Environment, path: []const []const u8, line: []const u8) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(env.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const words = shell.tokenize(arena, line) catch |err| {
        app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error") catch {};
        env.err.print("{s}\n", .{app.shellMessage(err)}) catch {};
        return if (err == error.OutOfMemory) exit_failure else exit_usage;
    };
    if (path.len == 0) return app.execute(env, words);
    const help_first = app.help_command and words.len > 0 and std.mem.eql(u8, words[0], "help");
    const args = std.mem.concat(arena, []const u8, if (help_first)
        &.{ words[0..1], path, words[1..] }
    else
        &.{ path, words }) catch return app.oom();
    return app.execute(env, args);
}

const InternalError = Allocator.Error || Io.Writer.Error;

/// `args` with the unknown command `usage` corrects replaced, when `autocorrect` says to
/// (asking first with `.prompt`); null to report the usage error.
fn autocorrected(
    app: App,
    arena: Allocator,
    env: Environment,
    args: []const []const u8,
    usage: parse.Usage,
) InternalError!?[]const []const u8 {
    const fix = usage.correction orelse return null;
    if (app.autocorrect == .off or !env.interactive) return null;
    switch (app.autocorrect) {
        .off => unreachable,
        .prompt => {
            const in = env.in orelse return null;
            try Messages.render(env.err, app.messages.autocorrect_prompt, &.{fix.name});
            try env.err.flush();
            const line = in.takeDelimiter('\n') catch null orelse return null;
            const answer = std.mem.trim(u8, line, " \t\r");
            if (answer.len > 0) {
                var yes = std.mem.splitScalar(u8, app.messages.confirm_yes, '|');
                while (yes.next()) |word| {
                    if (std.ascii.eqlIgnoreCase(word, answer)) break;
                } else return null;
            }
        },
        .run => {
            const said = try Messages.text(arena, app.messages.autocorrect_running, &.{
                args[fix.index],
                fix.name,
            });
            try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .warning);
            try Messages.render(env.err, app.messages.warning, &.{said});
            try env.err.writeByte('\n');
        },
    }
    const corrected = try arena.dupe([]const u8, args);
    corrected[fix.index] = fix.name;
    return corrected;
}

/// The translation for the user's locale, or null for English.
pub fn translationFor(app: App, environ: *const std.process.Environ.Map) ?*const i18n.Translation {
    if (app.translations.len == 0) return null;
    const locale: i18n.Locale = if (app.locale) |tag| .parse(tag) else i18n.detect(environ) orelse
        return null;
    return i18n.select(app.translations, locale);
}

fn executeIn(
    app: App,
    arena: Allocator,
    detected: Environment,
    args: []const []const u8,
    translation: ?*const i18n.Translation,
) InternalError!u8 {
    var env = detected;
    const root = try app.effectiveRoot(arena, env.environ);
    const aliased = app.expandAlias(arena, root, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadAlias => {
            try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error");
            try env.err.print("{s}: {s}\n", .{ args[0], app.messages.unterminated_quote });
            return exit_usage;
        },
        error.AliasLoop => {
            try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error");
            try Messages.render(env.err, app.messages.alias_loop, &.{args[0]});
            try env.err.writeByte('\n');
            return exit_usage;
        },
    };
    const expanded = aliased orelse args;
    var effective = if (app.response_files)
        app.expandResponseFiles(arena, env, expanded) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => |e| return e,
            error.ResponseFile => return exit_usage,
        }
    else
        expanded;
    if (args.len > 0 and root.findSubcommand(args[0]) == null) {
        const directives = std.mem.eql(u8, args[0], "__complete2");
        if (directives or std.mem.eql(u8, args[0], "__complete")) {
            // Words after an alias complete as the words it expands to.
            const words = if (args.len > 2)
                app.expandAlias(arena, root, args[1..]) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                } orelse args[1..]
            else
                args[1..];
            try complete.candidates(env.out, root, words, .{
                .help_command = app.help_command,
                .quiet = app.quiet_flag,
                .messages = app.messages,
                .translation = translation,
                .directives = directives,
                .prefix_matching = app.prefix_matching,
                .runtime = .{
                    .io = env.io,
                    .gpa = env.gpa,
                    .arena = arena,
                    .environ = env.environ,
                    .app_name = app.displayName(),
                    .user_data = app.data,
                    .parse = .{
                        .environ = env.environ,
                        .version = app.version != null,
                        .quiet = app.quiet_flag,
                        .messages = app.messages,
                    },
                },
            });
            if (args.len == 2) for (app.aliases) |alias| {
                if (app.isCommand(root, alias[0])) continue;
                if (!std.mem.startsWith(u8, alias[0], args[1])) continue;
                try env.out.print("{s}\t{s}\n", .{ alias[0], alias[1] });
            };
            if (app.plugin_prefix) |prefix| if (args.len == 2) {
                const names = plugin.list(arena, env.io, env.environ, prefix) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return exit_success;
                };
                for (names) |name| {
                    if (root.findSubcommand(name) != null) continue;
                    if (std.mem.startsWith(u8, name, args[1])) try env.out.print("{s}\n", .{name});
                }
            };
            return exit_success;
        }
        if (app.usage_stats and std.mem.eql(u8, args[0], stats.command)) {
            try stats.report(arena, env.io, env.environ, app.displayName(), env.out);
            return exit_success;
        }
        const is_help = app.help_command and std.mem.eql(u8, args[0], "help");
        if (is_help and args.len > 1 and std.mem.eql(u8, args[1], "--search")) {
            return app.searchHelp(arena, env, root, args[2..], translation);
        }
        if (is_help) {
            // `help a b` is `a b --help`.
            const rewritten = try arena.alloc([]const u8, args.len);
            @memcpy(rewritten[0 .. args.len - 1], args[1..]);
            rewritten[args.len - 1] = "--help";
            effective = rewritten;
        }
    }

    if (app.plugin_prefix) |prefix| {
        if (try app.runPlugin(arena, env, root, prefix, effective)) |status| return status;
    }

    var usage: parse.Usage = .{};
    var secrets: secret_input.Source = .{ .io = env.io, .in = env.in, .stdin = env.stdin };
    const result = parse.parse(arena, root, effective, .{
        .environ = env.environ,
        .version = app.version != null,
        .quiet = app.quiet_flag,
        .prefix_matching = app.prefix_matching,
        .messages = app.messages,
        .translation = translation,
        .promptable = env.interactive and env.in != null,
        .defaults = app.defaults,
        .secrets = &secrets,
    }, &usage) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UsageError => {
            if (try app.autocorrected(arena, env, effective, usage)) |corrected| {
                return app.executeIn(arena, env, corrected, translation);
            }
            return app.reportUsage(arena, env, root, effective, usage);
        },
    };
    if (secrets.used) {
        env.in = null;
        env.interactive = false;
        env.terminal = null;
    }
    if (colorChoice(result.occurrences)) |choice| switch (choice) {
        .auto => {},
        .always => {
            env.color = env.color.max(.basic);
            env.err_color = env.err_color.max(.basic);
        },
        .never => {
            env.color = .none;
            env.err_color = .none;
        },
    };
    if (!result.quiet) {
        for (result.warnings) |warning| {
            try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .warning);
            try Messages.render(env.err, app.messages.warning, &.{warning});
            try env.err.writeByte('\n');
        }
        // An alias named as a command never runs: say so, rather than run the command
        // silently.
        if (args.len > 0 and app.aliasOf(args[0]) != null and app.isCommand(root, args[0])) {
            const said = try Messages.text(arena, app.messages.alias_shadowed, &.{args[0]});
            try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .warning);
            try Messages.render(env.err, app.messages.warning, &.{said});
            try env.err.writeByte('\n');
        }
    }

    var occurrences = result.occurrences;
    if (result.missing.len > 0 and !result.help and !result.version) {
        var asked: std.ArrayList(parse.Occurrence) = .empty;
        try asked.appendSlice(arena, result.occurrences);
        for (result.missing) |flag| {
            const value = try app.ask(arena, env, flag, null) orelse {
                usage = .{ .message = try Messages.text(
                    arena,
                    app.messages.required_flag,
                    &.{flag.name},
                ) };
                return app.reportUsage(arena, env, root, effective, usage);
            };
            try asked.append(arena, .{ .flag = flag, .value = value, .source = .argv });
        }
        occurrences = asked.items;
    }
    var positionals = result.positionals;
    const leaf = result.leaf();
    // The parser let these through only to be asked for: each has a `.prompt`.
    if (positionals.len < leaf.args.min and leaf.run != null and !result.help and !result.version) {
        var answered: std.ArrayList([]const u8) = .empty;
        try answered.appendSlice(arena, positionals);
        for (leaf.args.positionals[positionals.len..leaf.args.min]) |*positional| {
            const stand_in: Flag = .{
                .name = positional.name,
                .field = positional.name,
                .kind = .value,
                .value_name = positional.value_name,
                .choices = positional.choices,
                .prompt = positional.prompt,
                .accepts = positional.accepts orelse anyText,
            };
            const value = try app.ask(arena, env, &stand_in, positional) orelse {
                const m = app.messages;
                const template = if (leaf.args.min == 1)
                    m.too_few_argument
                else
                    m.too_few_arguments;
                usage = .{ .message = try Messages.text(arena, template, &.{
                    try parse.pathString(arena, result.path),
                    try std.fmt.allocPrint(arena, "{d}", .{leaf.args.min}),
                    try std.fmt.allocPrint(arena, "{d}", .{answered.items.len}),
                }) };
                return app.reportUsage(arena, env, root, effective, usage);
            };
            try answered.append(arena, value);
        }
        positionals = answered.items;
    }

    const help_options: help.Options = .{
        .help_command = app.help_command,
        .version = app.version != null,
        .quiet = app.quiet_flag,
        .width = env.columns,
        .color = env.color,
        .theme = app.theme,
        .sections = app.help_sections,
        .messages = app.messages,
        .translation = translation,
        // Rendered only for a terminal: hyperlinks and styles have no place in a pipe or a
        // CI log, even one that takes color.
        .render_text = if (env.rows != null) app.markdown_help else null,
        .aliases = if (result.path.len == 1) app.aliases else &.{},
        .plugins = if (app.plugin_prefix != null and result.path.len == 1)
            try app.pluginNames(arena, env, root)
        else
            &.{},
    };
    if (result.version) {
        try env.out.print("{s} {s}\n", .{ app.displayName(), app.version.? });
        return exit_success;
    }
    // Only the command's own name (`app db`): nothing else was asked of it.
    const bare = effective.len + 1 == result.path.len;
    if (bare and leaf.repl and leaf.run == null and env.interactive and env.in != null) {
        if (leaf.shell) |start| {
            const shell_in: *const @TypeOf(shellIn) = @ptrCast(@alignCast(start));
            return shell_in(app, arena, env, result.path);
        }
    }
    if (result.help or leaf.run == null) {
        const rows = if (app.pager) env.rows orelse 0 else 0;
        if (rows == 0) {
            try help.write(env.out, result.path, help_options);
            return exit_success;
        }
        var page: Io.Writer.Allocating = .init(arena);
        help.write(&page.writer, result.path, help_options) catch return error.OutOfMemory;
        const text = page.written();
        if (std.mem.count(u8, text, "\n") >= rows) {
            try env.out.flush();
            if (try paging.page(arena, env.io, env.environ, text)) return exit_success;
        }
        try env.out.writeAll(text);
        return exit_success;
    }

    if (app.usage_stats) stats.record(arena, env.io, env.environ, app.displayName(), result);
    var ctx: Context = .{
        .io = env.io,
        .gpa = env.gpa,
        .arena = arena,
        .environ = env.environ,
        .out = env.out,
        .err = env.err,
        .args = positionals,
        .passthrough = result.passthrough,
        .path = result.path,
        .occurrences = occurrences,
        .app_name = app.displayName(),
        .version = app.version,
        .user_data = app.data,
        .quiet = result.quiet,
        .messages = app.messages,
        .translation = translation,
        .dry_run = std.mem.eql(u8, builtinValue(occurrences, "dry_run") orelse "", "true"),
        .resuming = leaf.resumable and
            std.mem.eql(u8, builtinValue(occurrences, "resume") orelse "", "true"),
        .yes = std.mem.eql(u8, builtinValue(occurrences, "yes") orelse "", "true"),
        .output = if (builtinValue(occurrences, "output")) |name|
            std.meta.stringToEnum(Context.OutputFormat, name) orelse .text
        else
            .text,
        .selection = if (leaf.columns) |c| try c.select(arena, c, occurrences) else null,
        .log_level = logLevel(occurrences, result.quiet),
        .middleware = app.middleware,
        .in = env.in,
        .in_err = env.in_err,
        .stdin = env.stdin,
        .interactive = env.interactive and env.in != null,
        .terminal = env.terminal,
        .asker = app.asker,
        .color = env.color,
        .err_color = env.err_color,
        .theme = app.theme,
        .exit_statuses = app.exit_statuses,
        .plugins = app.plugin_prefix != null,
    };
    const watch = if (leaf.watch) |watch| wanted: {
        const given = std.mem.eql(u8, builtinValue(occurrences, "watch") orelse "", "true");
        break :wanted if (given and !watch.once(&ctx)) watch else null;
    } else null;
    // Under `--watch` each run is asked for confirmation, not the loop.
    if (watch == null) if (leaf.confirm) |question| {
        ctx.confirm("{s}", .{i18n.textIn(translation, question)}) catch |err| switch (err) {
            error.CommandFailed => return exit_failure,
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
        };
    };
    defer ctx.releaseLocks();
    const crash_previous = if (comptime crash.wanted) try crash.remember(&ctx, args) else null;
    defer if (comptime crash.wanted) crash.forget(crash_previous);
    const ran = if (watch) |w| w.run(&ctx, args) else app.runCommand(&ctx);
    ran catch |err| {
        if (err == error.Exit) return ctx.exit_status;
        if (err == error.Canceled) return exit_interrupted;
        return app.reportFailure(env, &ctx, err);
    };
    return exit_success;
}

/// Asks for `flag`, or for `positional` (with `flag` its stand-in), until an answer is
/// valid, three times at most. Null when there is no answer.
fn ask(
    app: App,
    arena: Allocator,
    env: Environment,
    flag: *const Flag,
    positional: ?*const Command.Positional,
) InternalError!?[]const u8 {
    var problem: ?[]const u8 = null;
    for (0..3) |_| {
        const answer = app.prompter(.{
            .io = env.io,
            .arena = arena,
            .in = env.in.?,
            .out = env.err,
            .terminal = env.terminal,
            .label = i18n.textIn(app.translationFor(env.environ), flag.prompt.?),
            .flag = flag,
            .positional = positional,
            .problem = problem,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        if (positional != null) {
            if (flag.accepts(answer)) return answer;
            problem = try Messages.text(
                arena,
                app.messages.invalid_positional,
                &.{ answer, flag.name, flag.value_name },
            );
            continue;
        }
        var usage: parse.Usage = .{};
        const options: parse.Options = .{
            .messages = app.messages,
            .translation = app.translationFor(env.environ),
        };
        parse.checkValue(arena, flag, answer, options, &usage) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            problem = usage.message;
            continue;
        };
        return answer;
    }
    return null;
}

/// A shell on the subcommands of the last command of `path` (`Command.repl`), prompting
/// with the path: `app db> `. Internal: `Command.shell` points here.
pub fn shellIn(
    app: App,
    arena: Allocator,
    env: Environment,
    path: []const *const Command,
) InternalError!u8 {
    const names = try arena.alloc([]const u8, path.len);
    for (names, path) |*name, cmd| name.* = cmd.name;
    names[0] = app.displayName();
    const prompt_text = try std.fmt.allocPrint(arena, "{s}> ", .{
        try std.mem.join(arena, " ", names),
    });
    try env.out.flush();
    return repl.run(app, env, .{ .prompt = prompt_text, .path = names[1..] });
}

fn anyText(_: []const u8) bool {
    return true;
}

/// 128 + SIGINT, as shells report a program stopped by Ctrl-C.
pub const exit_interrupted: u8 = 130;

fn runCommand(app: App, ctx: *Context) anyerror!void {
    if (!app.cancel_on_interrupt or !interrupt.supported) return runWithCleanup(ctx);
    interrupt.install();
    defer interrupt.uninstall();
    return interrupt.runUntil(ctx.io, ctx, runWithCleanup, interrupt.interrupted);
}

/// The handlers, then every `cleanup` hook on the path, leaf first, whatever happened.
fn runWithCleanup(ctx: *Context) anyerror!void {
    const chain: Context.Next = .{ .ctx = ctx, .rest = ctx.middleware, .handlers = runHandlers };
    var result = chain.run();
    // A list left open, by a failure or by forgetting to, is still a whole document.
    if (ctx.open_rows) |open| {
        const failed = if (result) |_| false else |_| true;
        open.finish(open.writer, failed) catch |err| if (!failed) {
            result = err;
        };
    }
    var failure: ?anyerror = null;
    var i = ctx.path.len;
    while (i > 0) {
        i -= 1;
        const hook = ctx.path[i].cleanup orelse continue;
        hook(ctx) catch |err| {
            if (failure == null) failure = err;
        };
    }
    try result;
    if (failure) |err| return err;
}

/// Runs the plugin `args[0]` names, when there is one: its status, or null to carry on.
fn runPlugin(
    app: App,
    arena: Allocator,
    env: Environment,
    root: *const Command,
    prefix: []const u8,
    args: []const []const u8,
) InternalError!?u8 {
    if (args.len == 0 or root.findSubcommand(args[0]) != null) return null;
    const name = args[0];
    const found = plugin.find(arena, env.io, env.environ, prefix, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return null,
    };
    const path = found orelse return null;
    // The plugin writes to the same streams; what this process buffered goes first.
    try env.out.flush();
    try env.err.flush();
    return plugin.run(arena, env.io, path, args[1..], env.environ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error");
        try env.err.print("{s}: {s}\n", .{ path, @errorName(err) });
        return exit_cannot_run;
    };
}

/// The plugins root help lists: those on `PATH` the tree does not shadow.
fn pluginNames(
    app: App,
    arena: Allocator,
    env: Environment,
    root: *const Command,
) Allocator.Error![]const []const u8 {
    const names = plugin.list(arena, env.io, env.environ, app.plugin_prefix.?) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return &.{};
    };
    var shown: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        if (root.findSubcommand(name) == null) try shown.append(arena, name);
    }
    return shown.items;
}

/// A plugin was found but could not be started, as sh(1) reports it.
pub const exit_cannot_run: u8 = 126;

/// `args` with each `@file` before `--` replaced by the words of `file`. A file that cannot
/// be read or split is reported, and is `error.ResponseFile`.
fn expandResponseFiles(
    app: App,
    arena: Allocator,
    env: Environment,
    args: []const []const u8,
) (Allocator.Error || error{ResponseFile} || Io.Writer.Error)![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            try out.appendSlice(arena, args[i..]);
            break;
        }
        if (arg.len < 2 or arg[0] != '@') {
            try out.append(arena, arg);
            continue;
        }
        const file = arg[1..];
        const limit: Io.Limit = .limited(max_response_file);
        const text = Io.Dir.cwd().readFileAlloc(env.io, file, arena, limit) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error");
            try env.err.print("{s}: {s}\n", .{ arg, @errorName(err) });
            return error.ResponseFile;
        };
        const words = shell.tokenize(arena, text) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error");
            const reason = app.shellMessage(err);
            try Messages.render(env.err, app.messages.response_file, &.{ arg, reason });
            try env.err.writeByte('\n');
            return error.ResponseFile;
        };
        try out.appendSlice(arena, words);
    }
    return out.items;
}

/// The largest response file read, in bytes.
const max_response_file = 1 << 20;

/// Runs the hooks and the handler in order; stops at the first error.
fn runHandlers(ctx: *Context) anyerror!void {
    const path = ctx.path;
    const leaf = path[path.len - 1];
    // Checks across each command's flags and positionals, every problem at once.
    for (path) |cmd| if (cmd.validate) |validate| try validate(ctx);
    for (path) |cmd| if (cmd.persistent_pre_run) |hook| try hook(ctx);
    if (leaf.pre_run) |hook| try hook(ctx);
    try leaf.run.?(ctx);
    if (leaf.post_run) |hook| try hook(ctx);
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (path[i].persistent_post_run) |hook| try hook(ctx);
    }
}

fn reportUsage(
    app: App,
    arena: Allocator,
    env: Environment,
    root: *const Command,
    args: []const []const u8,
    usage: parse.Usage,
) InternalError!u8 {
    assert(usage.message.len > 0);
    // Name the deepest command the arguments reach, for the pointer to its help.
    var path: std.ArrayList(*const Command) = .empty;
    try path.append(arena, root);
    for (args) |arg| {
        const sub = path.getLast().findSubcommand(arg) orelse continue;
        try path.append(arena, sub);
    }
    const path_text = try parse.pathString(arena, path.items);
    if (wantsJson(args)) {
        const run_help = try Messages.text(arena, app.messages.run_help, &.{path_text});
        var json: std.json.Stringify = .{ .writer = env.err };
        try json.write(.{
            .@"error" = usage.message,
            .hint = if (usage.hint.len > 0)
                try std.mem.concat(arena, u8, &.{ usage.hint, " ", run_help })
            else
                run_help,
        });
        try env.err.writeByte('\n');
        return exit_usage;
    }
    try app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error");
    try env.err.print("{s}\n", .{usage.message});
    const hint = app.theme.hint.lowered(env.err_color);
    if (usage.hint.len > 0) {
        try Theme.paint(env.err, env.err_color, hint, usage.hint);
        try env.err.writeByte('\n');
    }
    if (env.err_color != .none) try hint.writeSgr(env.err);
    try Messages.render(env.err, app.messages.run_help, &.{path_text});
    if (env.err_color != .none and hint.hasSgr()) try env.err.writeAll(ansi.reset);
    try env.err.writeByte('\n');
    return exit_usage;
}

/// Whether `args` ask for `-o json` or `-o jsonl` (the last `-o` wins), read without
/// parsing them: a usage error stops the parser before it may reach the flag.
fn wantsJson(args: []const []const u8) bool {
    var json = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) break;
        const value = if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) blk: {
            i += 1;
            if (i == args.len) break;
            break :blk args[i];
        } else if (std.mem.startsWith(u8, arg, "--output="))
            arg["--output=".len..]
        else if (std.mem.startsWith(u8, arg, "-o"))
            std.mem.trimStart(u8, arg[2..], "=")
        else
            continue;
        json = std.mem.eql(u8, value, "json") or std.mem.eql(u8, value, "jsonl");
    }
    return json;
}

fn shellMessage(app: App, err: shell.Error) []const u8 {
    return switch (err) {
        error.UnterminatedQuote => app.messages.unterminated_quote,
        error.TrailingBackslash => app.messages.trailing_backslash,
        error.OutOfMemory => app.messages.out_of_memory,
    };
}

fn reportFailure(app: App, env: Environment, ctx: *Context, err: anyerror) u8 {
    if (err == error.CommandFailed) return exit_failure;
    // Nothing useful can be said on a closed pipe, and the reader has what it wanted.
    if (err == error.WriteFailed) return exit_broken_pipe;
    if (err == error.UsageFailed) return exit_usage;
    if (err == error.ConfigFailed) return exit_config;
    if (app.error_status) |map| {
        if (map(err)) |status| return status;
    }
    if (ctx.output == .json or ctx.output == .jsonl) {
        ctx.writeJsonError(@errorName(err), null);
    } else {
        app.theme.writePrefix(env.err, env.err_color, app.displayName(), .@"error") catch {};
        env.err.print("{s}\n", .{@errorName(err)}) catch {};
    }
    return exit_failure;
}

/// The root as executed: `app.root`, plus `complete.command` when `completion_command` is
/// on and the root has no `completion` of its own.
/// The tree as this run sees it: without the commands and flags of features that are off,
/// and with `completion` mounted.
fn effectiveRoot(
    app: App,
    arena: Allocator,
    environ: *const std.process.Environ.Map,
) Allocator.Error!*const Command {
    var tree = app.root;
    if (hasFeatures(app.root)) tree = try app.withoutDisabled(arena, app.root, environ);
    if (app.color_flag and !hasFlag(tree, "color")) {
        const colored = try arena.create(Command);
        colored.* = tree.*;
        colored.persistent_flags = try std.mem.concat(arena, Flag, &.{
            tree.persistent_flags,
            &.{spec.color_flag},
        });
        tree = colored;
    }
    if (!app.completion_command or tree.findSubcommand("completion") != null) return tree;
    const subcommands = try arena.alloc(Command, tree.subcommands.len + 1);
    @memcpy(subcommands[0..tree.subcommands.len], tree.subcommands);
    subcommands[tree.subcommands.len] = complete.command;
    const root = try arena.create(Command);
    root.* = tree.*;
    root.subcommands = subcommands;
    return root;
}

fn hasFlag(cmd: *const Command, name: []const u8) bool {
    for (cmd.flags) |flag| if (std.mem.eql(u8, flag.name, name)) return true;
    for (cmd.persistent_flags) |flag| if (std.mem.eql(u8, flag.name, name)) return true;
    return false;
}

fn hasFeatures(cmd: *const Command) bool {
    if (cmd.feature != null) return true;
    for (cmd.flags) |flag| if (flag.feature != null) return true;
    for (cmd.persistent_flags) |flag| if (flag.feature != null) return true;
    for (cmd.subcommands) |*sub| if (hasFeatures(sub)) return true;
    return false;
}

fn featureOn(app: App, name: ?[]const u8, environ: *const std.process.Environ.Map) bool {
    const feature = name orelse return true;
    if (app.feature_enabled) |enabled| return enabled(feature, environ);
    const value = environ.get(feature) orelse return false;
    return Flag.parseBool(value) orelse false;
}

/// A copy of `cmd` without what belongs to features that are off.
fn withoutDisabled(
    app: App,
    arena: Allocator,
    cmd: *const Command,
    environ: *const std.process.Environ.Map,
) Allocator.Error!*const Command {
    const kept = try arena.create(Command);
    kept.* = cmd.*;
    kept.flags = try app.enabledFlags(arena, cmd.flags, environ);
    kept.persistent_flags = try app.enabledFlags(arena, cmd.persistent_flags, environ);
    var subcommands: std.ArrayList(Command) = .empty;
    for (cmd.subcommands) |*sub| {
        if (!app.featureOn(sub.feature, environ)) continue;
        try subcommands.append(arena, (try app.withoutDisabled(arena, sub, environ)).*);
    }
    kept.subcommands = subcommands.items;
    return kept;
}

fn enabledFlags(
    app: App,
    arena: Allocator,
    flags: []const Flag,
    environ: *const std.process.Environ.Map,
) Allocator.Error![]const Flag {
    var kept: std.ArrayList(Flag) = .empty;
    for (flags) |flag| if (app.featureOn(flag.feature, environ)) try kept.append(arena, flag);
    return kept.items;
}

/// `args` with a user alias in the first word expanded, again while the expansion starts
/// with another alias, as git expands them: `error.BadAlias` for an expansion that cannot
/// be split, `error.AliasLoop` for one that comes back to an alias already expanded.
fn expandAlias(
    app: App,
    arena: Allocator,
    root: *const Command,
    args: []const []const u8,
) error{ OutOfMemory, BadAlias, AliasLoop }!?[]const []const u8 {
    var words = args;
    var expansions: usize = 0;
    while (words.len > 0 and !app.isCommand(root, words[0])) {
        const expansion = app.aliasOf(words[0]) orelse break;
        // More expansions than aliases: one of them came back.
        if (expansions == app.aliases.len) return error.AliasLoop;
        expansions += 1;
        const split = shell.tokenize(arena, expansion) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadAlias,
        };
        const out = try arena.alloc([]const u8, split.len + words.len - 1);
        @memcpy(out[0..split.len], split);
        @memcpy(out[split.len..], words[1..]);
        words = out;
    }
    return if (expansions > 0) words else null;
}

/// Whether `name` runs a command, which no alias can replace: the tree's, or a built-in.
fn isCommand(app: App, root: *const Command, name: []const u8) bool {
    if (root.findSubcommand(name) != null) return true;
    if (std.mem.startsWith(u8, name, "__")) return true;
    return app.help_command and std.mem.eql(u8, name, "help");
}

/// What the user alias `name` runs.
fn aliasOf(app: App, name: []const u8) ?[]const u8 {
    for (app.aliases) |alias| if (std.mem.eql(u8, alias[0], name)) return alias[1];
    return null;
}

/// `help --search <words...>`: the commands that mention the words.
fn searchHelp(
    app: App,
    arena: Allocator,
    env: Environment,
    root: *const Command,
    words: []const []const u8,
    translation: ?*const i18n.Translation,
) InternalError!u8 {
    const name = app.displayName();
    if (words.len == 0) {
        try app.theme.writePrefix(env.err, env.err_color, name, .@"error");
        try Messages.render(env.err, app.messages.needs_argument, &.{"--search"});
        try env.err.writeByte('\n');
        return exit_usage;
    }
    const term = try std.mem.join(arena, " ", words);
    const count = try help.search(arena, env.out, root, term, .{
        .messages = app.messages,
        .translation = translation,
    });
    if (count > 0) return exit_success;
    try app.theme.writePrefix(env.err, env.err_color, name, .@"error");
    try Messages.render(env.err, app.messages.search_none, &.{term});
    try env.err.writeByte('\n');
    return exit_failure;
}

/// What `--log-level`, `-v` (each a step down from `warn`), and `-q` ask for.
fn logLevel(occurrences: []const parse.Occurrence, quiet: bool) Context.LogLevel {
    if (builtinValue(occurrences, "log_level")) |name| {
        if (std.meta.stringToEnum(Context.LogLevel, name)) |level| return level;
    }
    var steps: u8 = 0;
    for (occurrences) |occurrence| {
        if (std.mem.eql(u8, occurrence.flag.field, "verbose")) steps +|= 1;
    }
    if (steps > 0) return @fromBackingInt(@intCast(@backingInt(Context.LogLevel.warn) -| steps));
    return if (quiet) .@"error" else .warn;
}

/// The value of the built-in flag whose field is `field` (`yes`, `dry_run`, `output`).
/// The value of the `--color` `color_flag` added, when given.
fn colorChoice(occurrences: []const parse.Occurrence) ?spec.ColorChoice {
    var found: ?spec.ColorChoice = null;
    for (occurrences) |occurrence| {
        if (occurrence.flag.help.ptr != Messages.english.color_flag.ptr) continue;
        found = std.meta.stringToEnum(spec.ColorChoice, occurrence.value) orelse found;
    }
    return found;
}

fn builtinValue(occurrences: []const parse.Occurrence, field: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (occurrences) |occurrence| {
        if (std.mem.eql(u8, occurrence.flag.field, field)) found = occurrence.value;
    }
    return found;
}

const testing = std.testing;
const spec = @import("spec.zig");
const cli_testing = @import("testing.zig");

fn doNothing(_: *Context) anyerror!void {}

test "standard error from run shows each line as it is written" {
    var shown: [64]u8 = undefined;
    var sink: Io.Writer = .fixed(&shown);
    // The file writer `run` wraps: a buffer of its own, emptied into `sink` when flushed.
    var buffer: [16]u8 = undefined;
    var file: Io.Writer = .{ .vtable = &.{ .drain = Forward.drain }, .buffer = &buffer };
    Forward.to = &sink;
    var err: LineFlushed = .{ .inner = &file };
    try err.interface.print("{s}: {d}", .{ "half", 1 });
    try std.testing.expectEqualStrings("", sink.buffered());
    try err.interface.writeAll(" line\nnext");
    try std.testing.expectEqualStrings("half: 1 line\nnext", sink.buffered());
    try err.interface.writeAll(" part");
    try err.interface.flush();
    try std.testing.expectEqualStrings("half: 1 line\nnext part", sink.buffered());
}

const Forward = struct {
    var to: *Io.Writer = undefined;

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        try to.writeAll(w.buffered());
        w.end = 0;
        return to.writeSplat(data, splat);
    }
};

test {
    _ = @import("app_tests.zig");
}
