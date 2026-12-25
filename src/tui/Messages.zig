//! Every sentence the components and `tui.plain` show, in one table a program can replace,
//! as `cli.Messages` is for `cli`. English is the default. A template marks its arguments
//! `{0}`, `{1}`, ...; `{{` is a literal `{`. A translation may reorder arguments and leave
//! some out.
//!
//! ```zig
//! // For every component of a program run with `tui.run`, chosen by `LANG` and friends:
//! _ = try tui.run(gpa, io, &form, .{ .environ = environ, .languages = &tui.messages.all });
//! // Or one table, by hand:
//! form.useMessages(&tui.messages.german);
//! ```
//!
//! A component with text takes a `messages` field and `useMessages`, which also reaches
//! the components inside it; a model of your own forwards `useMessages` to them. Text a
//! program sets itself (a confirm's `prompt`, a form's labels) is never replaced.

const std = @import("std");
const term = @import("term");
const Writer = std.Io.Writer;

const Messages = @This();

/// The default table.
pub const english: Messages = .{};

// -- Plain lines (`tui.plain`) --------------------------------------------------------

/// The label of a choice of one: `Number (1-3): `.
number: []const u8 = "Number",
/// The label of a choice of several: `Numbers (1-3, up to 2): `.
numbers: []const u8 = "Numbers",
/// {0} the most that may be chosen.
up_to: []const u8 = "up to {0}",
/// {0} what an empty answer chooses.
enter_for: []const u8 = "enter for {0}",
enter_for_none: []const u8 = "enter for none",
choose_again: []const u8 = "Type the numbers of items in the list.",
/// The words that answer yes, then no, separated by `|`, in any case.
yes_words: []const u8 = "y|yes",
no_words: []const u8 = "n|no",
/// After a yes-or-no question, by its default.
default_yes: []const u8 = "Y/n",
default_no: []const u8 = "y/N",
answer_yes_no: []const u8 = "Answer yes or no.",
text_how: []const u8 = "Type the text; an empty line twice, or Ctrl-D, ends it.",
text_kept: []const u8 = "With nothing typed, it is:",

// -- Components ------------------------------------------------------------------------

/// `confirm`'s question and buttons, unless it is given its own.
confirm_prompt: []const u8 = "Are you sure?",
yes: []const u8 = "Yes",
no: []const u8 = "No",
/// An answer to a yes-or-no question, as left on the terminal (`prompts`).
answered_yes: []const u8 = "yes",
answered_no: []const u8 = "no",
/// {0} how many are chosen (`filter`).
chosen_count: []const u8 = "{0} chosen",
/// {0} how many are chosen, {1} the most that may be (`multiselect`).
chosen_of: []const u8 = "{0}/{1} chosen",
filter_placeholder: []const u8 = "Filter...",
/// The label of a typed query, asked plainly.
filter_label: []const u8 = "Filter",
no_match: []const u8 = "No match.",
/// In place of the choices that are on their way (`combobox`).
loading: []const u8 = "Loading...",
/// The label of a typed line, asked plainly, when the input has no prompt of its own.
text_label: []const u8 = "Text",
/// The label of a typed path, asked plainly (`filepicker`).
path_label: []const u8 = "Path",
path_again: []const u8 = "Type the path of something to choose.",
/// An empty directory (`filepicker`).
empty_directory: []const u8 = "(empty)",
palette_placeholder: []const u8 = "Type a command...",
/// A finished task (`multiprogress`).
done: []const u8 = "done",
/// Before the time left (`progress`).
eta: []const u8 = "ETA",
pager_out_of_memory: []const u8 = "Out of memory",
pager_not_a_pattern: []const u8 = "Not a regular expression: searching for the text",
pager_not_found: []const u8 = "Pattern not found",
/// {0} the matches a search would replace (`search`).
search_replace_all: []const u8 = "Replace {0} matches? (y/n)",
/// `form`'s reasons, unless it is given its own.
required: []const u8 = "This field is required",
too_few: []const u8 = "Choose more",
/// {0} a label, asked plainly.
required_label: []const u8 = "{0} (required)",
/// A multi-select with nothing chosen (`form`).
none: []const u8 = "none",
/// What a typed answer a check refuses says (`prompts`).
invalid_answer: []const u8 = "Not a valid answer",
/// What a `table` cell refuses: text that is not a number, or not one of its choices
/// (`combobox` too).
not_a_number: []const u8 = "Not a number",
not_a_choice: []const u8 = "Not one of the choices",
/// Before the columns of a chosen row that can be changed, asked plainly (`table`).
edit_column: []const u8 = "Change a column:",
/// The months, January first, and the days of the week as short as a calendar column
/// (two cells), Monday first, separated by `|` (`calendar`).
month_names: []const u8 = "January|February|March|April|May|June|July|August|September|" ++
    "October|November|December",
weekday_names: []const u8 = "Mo|Tu|We|Th|Fr|Sa|Su",
/// The label of a typed date, asked plainly (`datepicker`).
date_label: []const u8 = "Date",
date_again: []const u8 = "Type a date as YYYY-MM-DD.",
/// {0} the earliest date that may be chosen, {1} the latest.
date_between: []const u8 = "Choose a date from {0} to {1}.",
/// The label of a typed color, asked plainly (`colorpicker`).
color_label: []const u8 = "Color",
color_again: []const u8 = "Type a color as #rrggbb, a number from 0 to 255, or a name.",
/// `colorpicker`'s views: the 16 colors, the 256, and any color, separated by `|`.
color_modes: []const u8 = "16 colors|256 colors|RGB",
/// Two texts that are the same (`diffview`).
no_differences: []const u8 = "No differences.",
/// {0} a picture's alt text, shown where the picture cannot be (`image`, `markdown`).
image_label: []const u8 = "Image: {0}",
/// {0} the lines shown, {1} the lines kept (`logview`).
lines_of: []const u8 = "{0} of {1} lines",
/// A log view that follows its newest line (`logview`).
following: []const u8 = "following",
/// The names over a message of the user, the assistant, and the system, separated by `|`,
/// and what the empty box shows (`chat`).
chat_roles: []const u8 = "You|Assistant|System",
chat_placeholder: []const u8 = "Write a message...",
/// {0} the exit status of the program a `terminal` ran.
terminal_exited: []const u8 = "[exited with status {0}]",
/// `form`'s key hints, by the kind of the focused field.
form_keys: []const u8 = "tab next • shift+tab back • ←/→ choose • enter submit • esc cancel",
form_keys_select: []const u8 = "↑/↓ move • / filter • enter next • esc cancel",
form_keys_multi_select: []const u8 = "↑/↓ move • space toggle • enter next • esc cancel",
form_keys_text: []const u8 = "alt+enter new line • enter next • esc cancel",
form_keys_confirm: []const u8 = "←/→ yes or no • enter next • esc cancel",
form_keys_file: []const u8 = "↑/↓ move • enter open • ← parent • esc cancel",

/// A table and the locale it is for (`de`, `pt_BR`), for `forLocale`.
pub const Language = struct { []const u8, *const Messages };

/// The table in `languages` for the user's locale (`LC_ALL`, `LC_MESSAGES`, `LANG`, as
/// `cli` reads them), else `english`.
pub fn forLocale(
    languages: []const Language,
    environ: *const std.process.Environ.Map,
) *const Messages {
    const locale = term.i18n.detect(environ) orelse return &english;
    const tagOf = struct {
        fn tag(language: *const Language) []const u8 {
            return language[0];
        }
    }.tag;
    const i = term.i18n.pick(Language, languages, tagOf, locale) orelse return &english;
    return languages[i][1];
}

/// Writes `template` with `{n}` replaced by the `n`th of `args`: strings as they are,
/// numbers in decimal.
pub fn print(w: *Writer, template: []const u8, args: anytype) Writer.Error!void {
    const count = @typeInfo(@TypeOf(args)).@"struct".field_names.len;
    var buffers: [count][24]u8 = undefined;
    var texts: [count][]const u8 = undefined;
    inline for (0..count) |i| {
        const arg = args[i];
        texts[i] = if (@typeInfo(@TypeOf(arg)) == .pointer)
            arg
        else
            std.fmt.bufPrint(&buffers[i], "{d}", .{arg}) catch unreachable;
    }
    try term.i18n.render(w, template, &texts);
}

/// `print` into a new string in `arena`.
pub fn text(arena: std.mem.Allocator, template: []const u8, args: anytype) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    print(&out.writer, template, args) catch return error.OutOfMemory;
    return out.written();
}

/// Whether `answer` is one of `words` (separated by `|`), ignoring ASCII case.
pub fn isOneOf(words: []const u8, answer: []const u8) bool {
    var it = std.mem.splitScalar(u8, words, '|');
    while (it.next()) |word| if (std.ascii.eqlIgnoreCase(word, answer)) return true;
    return false;
}

const testing = std.testing;

test forLocale {
    const german: Messages = .{ .yes = "Ja" };
    const languages: []const Language = &.{.{ "de", &german }};
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expectEqual(&english, forLocale(languages, &environ));
    try environ.put("LANG", "de_AT.UTF-8");
    try testing.expectEqualStrings("Ja", forLocale(languages, &environ).yes);
    try environ.put("LANG", "fr_FR.UTF-8");
    try testing.expectEqual(&english, forLocale(languages, &environ));
}

test print {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try print(&out.writer, "{1} of {0}, {2}", .{ @as(usize, 5), 2, "ok" });
    try testing.expectEqualStrings("2 of 5, ok", out.written());
}

test "every English template renders its own arguments" {
    inline for (@typeInfo(Messages).@"struct".field_names) |name| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try term.i18n.render(&out.writer, @field(english, name), &.{ "a", "b", "c" });
        try testing.expect(std.mem.indexOf(u8, out.written(), "{") == null);
    }
}
