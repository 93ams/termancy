//! `cli` - command-line applications from typed declarations.
//!
//! ```zig
//! const cli = @import("cli");
//!
//! const ServeFlags = struct {
//!     port: u16 = 8080,
//!     verbose: u8 = 0,
//! };
//!
//! // What the fields mean (shared with `cfg`), then how they are spelled here.
//! const Specs = field.Set(.{field.Spec(ServeFlags){ .fields = .{
//!     .port = .{ .help = "Port to listen on", .checks = &.{.min(1)} },
//! } }});
//! const serve_flags = cli.flags(ServeFlags, Specs, .{ .fields = .{
//!     .port = .{ .short = 'p', .env = "PORT" },
//!     .verbose = .{ .short = 'v', .count = true },
//! } });
//!
//! fn serve(ctx: *cli.Context, flags: ServeFlags) !void {
//!     try ctx.out.print("listening on {d}\n", .{flags.port});
//! }
//!
//! const root = cli.command(.{
//!     .name = "app",
//!     .summary = "An example",
//!     .subcommands = .{
//!         cli.command(.{ .name = "serve", .flags = serve_flags, .run = serve }),
//!     },
//! });
//!
//! pub fn main(init: std.process.Init) u8 {
//!     const app: cli.App = .{ .root = &root, .version = "0.1.0" };
//!     return app.run(init);
//! }
//! ```
//!
//! The module imports `std`, `term` (for display widths, color detection, and the styles
//! of `Theme`), `field` (specs, shared with `cfg`), `replace` (files written whole), and, for
//! `mcp` and `.watch` alone, `proctree`, `watch`, and `walk`. Flag types may follow the `parse`
//! convention shared with `cfg`
//! (`pub fn parse(text: []const u8) !T`), and `Context.changedFlags` returns
//! records that `cfg.Config.bindFlags` accepts.

const std = @import("std");

/// An application: a command tree and how to run it. `app.run(init)` in `main`.
pub const App = @import("App.zig");
/// One command of the tree, usually built by `command`.
pub const Command = @import("Command.zig");
/// What a handler receives: I/O, allocators, output, and the parsed command line.
pub const Context = @import("Context.zig");
/// One flag's descriptor, usually derived from a field of a flags struct.
pub const Flag = @import("Flag.zig");
/// Every sentence the library shows, replaceable to translate them: `App.messages`.
pub const Messages = @import("Messages.zig");
/// How help and the runner's messages look: `App.theme`.
pub const Theme = @import("Theme.zig");
/// What a completer (`.complete` of a flag or positional, or of `.args`) returns.
pub const Candidate = Command.Candidate;
/// Choosing fields, their order, and CSV for what `Context.render` writes: a command's
/// `.columns = Row`.
/// Experimental: see docs/stability.md.
pub const Columns = @import("output.zig").Columns;

/// Builds a `Command` from a declarative spec at compile time. See `spec.zig`.
pub const command = spec.command;
/// The flags a struct's fields become: what they mean from `field` specs, how they are
/// spelled from per-place options. A command's `.flags`. See `sets.zig`.
pub const flags = sets.flags;
/// The positionals a struct's fields become, in order. A command's `.args`.
pub const args = sets.args;
/// The options `flags` takes: per field, its spelling; flag groups.
pub const FlagOptions = sets.FlagOptions;
/// The options of a field that is a group of flags (its prefix, separator, variables), the
/// same type in any flags struct, so one can be shared: `.cursor = shared_group`.
pub const GroupPlace = sets.GroupPlace;
/// The options `args` takes: per field, its name, completion, and prompt.
pub const ArgOptions = sets.ArgOptions;
/// A completer for a flag's or positional's `.complete`: `.from(fn)`.
pub const Complete = sets.Complete;
/// The flags of a plain flags struct, for building a `Command` by hand.
pub const flagsOf = spec.flagsOf;

/// A point in time as people type it, a flag type: `--since yesterday`, `--until "in 2h"`.
/// The handler resolves it with `resolve(now, zone)`; the same as `field.When`.
/// Experimental: see docs/stability.md.
pub const When = @import("field").When;

/// `install` and `uninstall` commands: the app copies itself, its completion script, and
/// its man pages into the user's directories, and takes back what it recorded.
/// Experimental: see docs/stability.md.
pub const install = @import("install.zig");
/// `login`, `logout`, and `whoami` commands over functions the app gives.
/// Experimental: see docs/stability.md.
pub const auth = @import("auth.zig");
/// Structured errors: `Problem` (a code, a hint, a link, context) for `Context.report`,
/// and `explainCommand` for `<app> explain <code>`.
/// Experimental: see docs/stability.md.
pub const problem = @import("problem.zig");
/// Experimental: see docs/stability.md.
pub const Problem = problem.Problem;

/// Where flag defaults come from besides the command line and the environment, such as a
/// configuration file: the type of `App.defaults`.
pub const Defaults = parse.Defaults;
/// Flag defaults from a configuration: `App.defaults = .from(&config, .{})`.
pub const defaults = @import("defaults.zig");
/// Help pages: what `--help` writes, and searching them (`help --search`).
pub const help = @import("help.zig");
/// Shell completion: the scripts, the `completion` command, and the `__complete2` protocol.
pub const complete = @import("complete.zig");
/// Documentation of a command tree: Markdown, man pages, HTML, JSON.
pub const docs = @import("docs.zig");
/// A command tree as JSON, for tools that read it.
pub const json = @import("json.zig");
/// What changed between two versions of a command tree, and what of it breaks scripts.
/// Experimental: see docs/stability.md.
pub const compat = @import("compat.zig");
/// The app's commands as tools for language models, over the Model Context Protocol:
/// `mcp.command`.
/// Experimental: see docs/stability.md.
pub const mcp = @import("mcp.zig");
/// What the terminal is: its width, its colors, whether the run is interactive.
pub const terminal = @import("terminal.zig");
/// Ctrl-C as a request to stop: `App.cancel_on_interrupt`.
pub const interrupt = @import("interrupt.zig");
/// Asking for missing flags: `App.prompter`.
pub const prompt = @import("prompt.zig");
/// Tasks run at once, each with a live line and its output kept apart: `Context.parallel`.
/// Experimental: see docs/stability.md.
pub const parallel = @import("parallel.zig");
/// A report on the app and where it runs, to paste into an issue: `debug.command`.
/// Experimental: see docs/stability.md.
pub const debug = @import("debug.zig");
/// A panic handler that saves a crash report: `pub const panic = cli.crash.handler(.{})`.
/// Experimental: see docs/stability.md.
pub const crash = @import("crash.zig");
/// Running a command tree as an interactive shell.
pub const repl = @import("repl.zig");
pub const LineEditor = @import("LineEditor.zig");
/// Commands from other programs on `PATH`, as git runs `git-<name>`: `App.plugin_prefix`.
pub const plugins = @import("plugins.zig");
/// Showing long text through `$PAGER`: `App.pager`.
pub const pager = @import("pager.zig");
/// Translations of the library's sentences and the app's own: `App.translations`.
pub const i18n = @import("i18n.zig");
/// Commands that are graphs of questions and actions: setup wizards, installers, deploys.
pub const flow = @import("flow.zig");
/// A flow over a state type and an enum of steps. See `flow.zig`.
pub const Flow = flow.Flow;
/// `--version` text with the commit and date of the build.
pub const version = @import("version.zig");
/// Running an app in a test: `testing.run(app, args, .{ .env = ... })`.
pub const testing = @import("testing.zig");
/// Documents whose `console` blocks are tests: `testing.checkTranscript`.
/// Experimental: see docs/stability.md.
pub const transcript = @import("transcript.zig");

/// The library's own parts, public for its files and for the curious, but not stable:
/// they change in any release (see docs/stability.md).
pub const internal = struct {
    pub const spec = @import("spec.zig");
    pub const sets = @import("sets.zig");
    pub const parse = @import("parse.zig");
    pub const values = @import("values.zig");
    pub const text = @import("text.zig");
    pub const shell = @import("field").shell;
    pub const output = @import("output.zig");
    pub const dirs = @import("dirs.zig");
    pub const usage = @import("usage.zig");
    pub const secret_input = @import("secret_input.zig");
    pub const progress = @import("progress.zig");
    pub const flow_state = @import("flow_state.zig");
    pub const watching = @import("watching.zig");
};

const spec = internal.spec;
const sets = internal.sets;
const parse = internal.parse;

test {
    // `refAllDecls` is shallow, so every file is named here; a file missing from this list
    // would have its tests silently skipped.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(internal);
    std.testing.refAllDecls(App);
    std.testing.refAllDecls(Command);
    std.testing.refAllDecls(Context);
    std.testing.refAllDecls(Flag);
    std.testing.refAllDecls(Messages);
    std.testing.refAllDecls(Theme);
    std.testing.refAllDecls(internal.spec);
    std.testing.refAllDecls(internal.parse);
    std.testing.refAllDecls(defaults);
    std.testing.refAllDecls(help);
    std.testing.refAllDecls(complete);
    std.testing.refAllDecls(docs);
    std.testing.refAllDecls(json);
    std.testing.refAllDecls(compat);
    std.testing.refAllDecls(mcp);
    std.testing.refAllDecls(internal.shell);
    std.testing.refAllDecls(internal.values);
    std.testing.refAllDecls(internal.text);
    std.testing.refAllDecls(terminal);
    std.testing.refAllDecls(interrupt);
    std.testing.refAllDecls(prompt);
    std.testing.refAllDecls(repl);
    std.testing.refAllDecls(parallel);
    std.testing.refAllDecls(debug);
    std.testing.refAllDecls(crash);
    std.testing.refAllDecls(problem);
    std.testing.refAllDecls(install);
    std.testing.refAllDecls(auth);
    std.testing.refAllDecls(plugins);
    std.testing.refAllDecls(pager);
    std.testing.refAllDecls(i18n);
    std.testing.refAllDecls(internal.output);
    std.testing.refAllDecls(internal.dirs);
    std.testing.refAllDecls(internal.usage);
    std.testing.refAllDecls(internal.secret_input);
    std.testing.refAllDecls(internal.progress);
    std.testing.refAllDecls(internal.flow_state);
    std.testing.refAllDecls(internal.watching);
    std.testing.refAllDecls(flow);
    std.testing.refAllDecls(i18n.messages);
    std.testing.refAllDecls(version);
    std.testing.refAllDecls(testing);
    std.testing.refAllDecls(transcript);
}
