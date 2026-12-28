//! A form, as huh builds them: labeled fields filled in one after another, each checked
//! before the form is submitted, on one page or several.
//!
//! ```zig
//! var fields = [_]Field{
//!     .{ .label = "Name", .kind = .{ .input = .{ .gpa = gpa } }, .required = true },
//!     .{ .label = "Plan", .kind = .{ .choice = .{ .options = &.{ "free", "pro" } } } },
//!     .{ .label = "Region", .kind = .{ .select = .{ .options = &.{ "eu", "us", "ap" } } } },
//!     .{ .label = "Extras", .kind = .{ .multi_select = .{ .options = &.{ "ssl", "cdn" } } } },
//!     .{ .label = "Agree?", .kind = .{ .confirm = .{} } },
//! };
//! defer for (&fields) |*field| field.deinit();
//! var form: Form = .{ .fields = &fields };
//! _ = try tui.run(gpa, io, &form, .{ .environ = environ });
//! // then fields[i].kind.input.value(), fields[i].kind.select.selected(), ...
//! ```
//!
//! Fields: `input` (a line of text, see `input`), `text` (several lines, see `textarea`),
//! `choice` (a few options on one line), `select` (options in a list, filtered by typing
//! after `/`), `multi_select` (several options, up to a limit), `confirm` (yes or no),
//! `file` (a `filepicker`), and `note` (text to read, which takes no answer).
//!
//! Keys: tab moves to the next field and shift+tab to the previous one (skipping notes and
//! hidden fields); enter moves on when the field is valid, and on the last field of the
//! last page submits once every field is; esc cancels. Up and down move between fields,
//! except in a select, a multi-select, a text, or a file picker, where they move inside it.
//! On a choice, left and right pick an option and space cycles; in a multi-select, space
//! or x toggles an option; a confirm takes left and right, y and n; a text takes enter to
//! move on and alt+enter (or ctrl+j) for a new line. An input is valid when it is filled
//! in (if `required`) and its `validate` accepts it; a multi-select when it has at least
//! `min` options; the others always are. The first invalid field takes the focus and says
//! why.
//!
//! Pages (`pages`) split the fields into groups, each with an optional title, shown one at
//! a time; `layout` shows them stacked or in columns instead. A field's `hide` decides,
//! from the form, whether it is asked at all (huh's `WithHideFunc`): a follow-up only for
//! some answers. Styles come in themes: `Styles.charm` (the default), `dracula`,
//! `catppuccin`, `base16`, and `base`, each `Styles.fromTheme` of the `tui.Theme` of that
//! name; `useTheme` gives the form and its inputs, texts, and file pickers any theme.
//!
//! A form with more rows than the terminal scrolls: it shows the rows around the focused
//! field, and in a list too tall for the terminal, those around its cursor.
//!
//! The fields are borrowed: the form points at the caller's array, which must outlive it.

const std = @import("std");
const tui = @import("tui");
const Writer = std.Io.Writer;
const Input = @import("input.zig");
const Textarea = @import("textarea.zig");
const FilePicker = @import("filepicker.zig");

pub const Status = enum { active, submitted, canceled };

pub const Field = struct {
    label: []const u8,
    /// Dimmed text under the label; none when empty.
    description: []const u8 = "",
    kind: Kind,
    /// Whether an input or a text must be filled in.
    required: bool = false,
    /// Leaves the field out (not shown, not asked, not checked) while this says so.
    hide: ?*const fn (form: *const Form) bool = null,

    pub const Kind = union(enum) {
        input: Input,
        text: Textarea,
        choice: Choice,
        select: Select,
        multi_select: MultiSelect,
        confirm: Confirm,
        file: *FilePicker,
        note,
    };

    /// Frees what an input or a text typed.
    pub fn deinit(field: *Field) void {
        switch (field.kind) {
            .input => |*input| input.deinit(),
            .text => |*area| area.deinit(),
            else => {},
        }
    }

    fn takesFocus(field: *const Field) bool {
        return field.kind != .note;
    }
};

/// One of `options`, all shown on one line.
pub const Choice = struct {
    options: []const []const u8,
    index: usize = 0,

    pub fn selected(choice: Choice) []const u8 {
        return choice.options[choice.index];
    }
};

/// One of `options`, in a list `height` rows high, narrowed by typing after `/`.
pub const Select = struct {
    options: []const []const u8,
    index: usize = 0,
    height: usize = 5,
    /// The first option shown.
    offset: usize = 0,
    /// What was typed after `/`, while filtering.
    filter: [64]u8 = undefined,
    filter_len: usize = 0,
    filtering: bool = false,

    pub fn selected(s: *const Select) []const u8 {
        return s.options[s.index];
    }

    fn query(s: *const Select) []const u8 {
        return s.filter[0..s.filter_len];
    }

    fn visible(s: *const Select, i: usize) bool {
        if (s.filter_len == 0) return true;
        return std.ascii.findIgnoreCase(s.options[i], s.query()) != null;
    }

    fn move(s: *Select, forward: bool) void {
        var i = s.index;
        while (true) {
            if (forward) {
                if (i + 1 >= s.options.len) return;
                i += 1;
            } else {
                if (i == 0) return;
                i -= 1;
            }
            if (s.visible(i)) break;
        }
        s.index = i;
        if (s.index < s.offset) s.offset = s.index;
        if (s.index >= s.offset + s.height) s.offset = s.index + 1 - s.height;
    }

    /// After the filter changed: the cursor on the first option that still matches.
    fn refilter(s: *Select) void {
        if (s.visible(s.index)) return;
        for (0..s.options.len) |i| if (s.visible(i)) {
            s.index = i;
            s.offset = i;
            return;
        };
    }

    /// Adds the printable ASCII of `text` to the filter, as much as fits.
    fn typeFilter(s: *Select, text: []const u8) void {
        for (text) |c| {
            if (!std.ascii.isPrint(c) or s.filter_len == s.filter.len) continue;
            s.filter[s.filter_len] = c;
            s.filter_len += 1;
        }
        s.refilter();
    }

    fn handleKey(s: *Select, key: tui.input.Key) bool {
        if (s.filtering) {
            if (key.matches("enter") or key.matches("esc")) {
                s.filtering = false;
                if (key.matches("esc")) s.filter_len = 0;
                return true;
            }
            if (key.matches("backspace")) {
                s.filter_len -|= 1;
                s.refilter();
                return true;
            }
            if (key.printable()) |c| {
                if (c < 0x80) s.typeFilter(&.{@intCast(c)});
                return true;
            }
        }
        if (key.matches("down") or key.matches("j") or key.matches("ctrl+n")) {
            s.move(true);
        } else if (key.matches("up") or key.matches("k") or key.matches("ctrl+p")) {
            s.move(false);
        } else if (key.matches("/")) {
            s.filtering = true;
        } else return false;
        return true;
    }
};

/// Any of `options`, up to `limit`, at least `min`.
pub const MultiSelect = struct {
    options: []const []const u8,
    /// Which are chosen: a bit per option, so up to 64 options.
    chosen: u64 = 0,
    cursor: usize = 0,
    limit: ?usize = null,
    min: usize = 0,

    pub fn isChosen(m: *const MultiSelect, i: usize) bool {
        return m.chosen & (@as(u64, 1) << @intCast(i)) != 0;
    }

    pub fn count(m: *const MultiSelect) usize {
        return @popCount(m.chosen);
    }

    fn toggle(m: *MultiSelect, i: usize) void {
        const bit = @as(u64, 1) << @intCast(i);
        if (m.chosen & bit != 0) {
            m.chosen &= ~bit;
        } else if (m.limit == null or m.count() < m.limit.?) {
            m.chosen |= bit;
        }
    }

    fn handleKey(m: *MultiSelect, key: tui.input.Key) bool {
        const last = @min(m.options.len, 64) -| 1;
        if (key.matches("down") or key.matches("j")) {
            m.cursor = @min(m.cursor + 1, last);
        } else if (key.matches("up") or key.matches("k")) {
            m.cursor -|= 1;
        } else if (key.matches("space") or key.matches("x")) {
            if (m.options.len > 0) m.toggle(m.cursor);
        } else return false;
        return true;
    }
};

/// Yes or no, as two buttons.
pub const Confirm = struct {
    value: bool = false,
    /// Null takes them from the form's `messages`.
    affirmative: ?[]const u8 = null,
    negative: ?[]const u8 = null,

    fn handleKey(c: *Confirm, key: tui.input.Key) bool {
        if (key.matches("left") or key.matches("h") or key.matches("right") or key.matches("l")) {
            c.value = !c.value;
        } else if (key.matches("y")) {
            c.value = true;
        } else if (key.matches("n")) {
            c.value = false;
        } else return false;
        return true;
    }
};

/// A group of fields shown together.
pub const Page = struct {
    title: []const u8 = "",
    description: []const u8 = "",
    /// How many fields, in order from where the page before ended.
    count: usize,
};

/// How pages are shown.
pub const Layout = union(enum) {
    /// One page at a time.
    pages,
    /// Every page, one below another.
    stack,
    /// Every page, side by side in this many columns.
    columns: usize,
};

const Form = @This();

fields: []Field,
/// The field keys go to.
focus: usize = 0,
/// A line above the fields; none when empty.
title: []const u8 = "",
/// Groups of fields; empty puts every field on one page.
pages: []const Page = &.{},
layout: Layout = .pages,
/// What a required field that is empty says; null takes it from `messages`.
required_message: ?[]const u8 = null,
/// What a multi-select with too few options says; null takes it from `messages`.
too_few_message: ?[]const u8 = null,
/// The words the form shows, but for those given here and in the fields.
messages: *const tui.Messages = &.english,
/// A line of key hints below the fields.
show_help: bool = true,
/// Columns a page takes in the `columns` layout; the terminal's at most, which also has
/// fewer pages side by side where they do not fit.
column_width: usize = 30,
/// The terminal's width, from the last resize.
terminal_width: ?usize = null,
/// Its height; a taller form scrolls to the focused field.
terminal_height: ?usize = null,
status: Status = .active,
/// Why the focused field is not valid, for the kinds without a message of their own.
problem: ?[]const u8 = null,
styles: Styles = .charm,

pub const Styles = struct {
    title: tui.Style,
    label: tui.Style,
    focused_label: tui.Style,
    description: tui.Style,
    /// The option a choice has, bracketed as well, so it shows under `NO_COLOR`.
    chosen: tui.Style,
    option: tui.Style,
    /// The cursor's row in a select or multi-select.
    cursor: tui.Style,
    /// The button a confirm has.
    button: tui.Style,
    blurred_button: tui.Style,
    @"error": tui.Style,
    help: tui.Style,
    /// The bar before the focused field.
    focus_bar: tui.Style,

    /// Charm's colors: pink, purple, and gray (huh's default).
    pub const charm: Styles = .fromTheme(.charm_dark);
    /// Dracula's palette.
    pub const dracula: Styles = .fromTheme(.dracula);
    /// Catppuccin Mocha.
    pub const catppuccin: Styles = .fromTheme(.catppuccin);
    /// The terminal's own 16 colors, so its theme decides.
    pub const base16: Styles = styles: {
        var styles: Styles = .fromTheme(.base16);
        styles.focus_bar = .{ .fg = .bright_black };
        break :styles styles;
    };
    /// No colors: bold labels and reverse buttons, for any terminal.
    pub const base: Styles = .fromTheme(.base);

    /// Labels in bold `text` (plain when that is `selected`, so the focused one still
    /// stands out), the focused one and the chosen options in `selected`, the select's
    /// cursor in `accent`, the focus bar in the title's color.
    pub fn fromTheme(theme: tui.Theme) Styles {
        const bold_text = tui.Theme.bolded(theme.text);
        return .{
            .title = theme.title,
            .label = if (std.meta.eql(bold_text, theme.selected)) theme.text else bold_text,
            .focused_label = theme.selected,
            .description = theme.muted,
            .chosen = theme.selected,
            .option = theme.subtle,
            .cursor = theme.accent,
            .button = theme.button,
            .blurred_button = theme.button_blurred,
            .@"error" = theme.@"error",
            .help = theme.muted,
            .focus_bar = tui.Theme.colorOf(theme.title),
        };
    }
};

/// Shows the cursor in the focused field only.
/// Takes its words from `messages`, and so do its inputs and file pickers.
pub fn useMessages(form: *Form, messages: *const tui.Messages) void {
    form.messages = messages;
    for (form.fields) |*field| switch (field.kind) {
        .input => |*input| input.useMessages(messages),
        .file => |picker| picker.useMessages(messages),
        else => {},
    };
}

/// Takes its styles from `theme`, and so do its inputs, texts, and file pickers.
pub fn useTheme(form: *Form, theme: tui.Theme) void {
    form.styles = .fromTheme(theme);
    for (form.fields) |*field| switch (field.kind) {
        .input => |*input| input.useTheme(theme),
        .text => |*area| area.useTheme(theme),
        .file => |picker| picker.useTheme(theme),
        else => {},
    };
}

/// Focuses the first field that takes answers. `tui.run` calls it; a model with the form among its
/// parts does so from its own `start`, or every text field shows a cursor.
pub fn start(form: *Form) tui.Cmd {
    if (!form.askable(form.focus)) {
        form.focus = form.nextField(form.focus, true) orelse form.focus;
    }
    form.focusOn(form.focus);
    return .none;
}

/// Whether field `i` takes answers now: it takes focus and is not hidden.
fn askable(form: *const Form, i: usize) bool {
    const field = &form.fields[i];
    if (!field.takesFocus()) return false;
    if (field.hide) |hide| if (hide(form)) return false;
    return true;
}

/// The next (or previous) field that takes answers, or null at the end.
fn nextField(form: *const Form, from: usize, forward: bool) ?usize {
    var i = from;
    while (true) {
        if (forward) {
            if (i + 1 >= form.fields.len) return null;
            i += 1;
        } else {
            if (i == 0) return null;
            i -= 1;
        }
        if (form.askable(i)) return i;
    }
}

/// The page field `index` is on.
pub fn pageOf(form: *const Form, index: usize) usize {
    var end: usize = 0;
    for (form.pages, 0..) |page, p| {
        end += page.count;
        if (index < end) return p;
    }
    return form.pages.len -| 1;
}

/// The range of fields on page `page`.
fn pageRange(form: *const Form, page: usize) struct { start: usize, end: usize } {
    if (form.pages.len == 0) return .{ .start = 0, .end = form.fields.len };
    var first: usize = 0;
    for (form.pages[0..page]) |p| first += p.count;
    return .{ .start = first, .end = @min(first + form.pages[page].count, form.fields.len) };
}

pub fn update(form: *Form, msg: tui.Msg) tui.Cmd {
    if (form.fields.len == 0) return .none;
    switch (msg) {
        .key => |key| return form.handleKey(key),
        .paste => |text| switch (form.fields[form.focus].kind) {
            .input => |*input| input.insert(text) catch {},
            .text => |*area| area.insert(text) catch {},
            .select => |*s| if (s.filtering) s.typeFilter(text),
            else => {},
        },
        .resize => |size| form.resize(size),
        else => switch (form.fields[form.focus].kind) {
            .file => |picker| return form.filePicked(picker.update(msg)),
            else => {},
        },
    }
    return .none;
}

/// Gives every field the columns there are for it.
fn resize(form: *Form, size: tui.Size) void {
    form.terminal_width = size.width;
    form.terminal_height = size.height;
    var within = size;
    within.width = @intCast(form.columns().?);
    const wrapped: tui.Style = .{ .width = within.width };
    for (form.fields) |*field| {
        // Less the rows of its label, so that a text or a file picker shows beside it.
        var above = wrapped.size(field.label).height;
        if (field.description.len > 0) above += wrapped.size(field.description).height;
        within.height = @max(size.height -| @as(u16, @intCast(@min(above, 64))), 1);
        switch (field.kind) {
            .input => |*input| input.resize(within.width),
            .text => |*area| _ = area.update(.{ .resize = within }),
            .file => |picker| _ = picker.update(.{ .resize = within }),
            else => {},
        }
    }
}

/// The columns there are for a field: the terminal's, or a page's in the `columns` layout.
fn columns(form: *const Form) ?usize {
    if (form.pages.len == 0 or form.layout != .columns) return form.terminal_width;
    return tui.layout.narrower(form.column_width, form.terminal_width).? -| column_gap;
}

/// After each page of the `columns` layout.
const column_gap = 2;

fn handleKey(form: *Form, key: tui.input.Key) tui.Cmd {
    const field = &form.fields[form.focus];
    // A select being filtered takes every key until enter or esc ends the filter.
    if (field.kind == .select and field.kind.select.filtering) {
        if (key.matches("ctrl+v")) return .paste;
        _ = field.kind.select.handleKey(key);
        return .none;
    }
    if (key.matches("esc")) {
        form.status = .canceled;
        return .quit;
    }
    if (key.matches("tab")) return form.advance(false);
    if (key.matches("shift+tab")) return form.back();
    if (field.kind == .text and (key.matches("alt+enter") or key.matches("ctrl+j"))) {
        field.kind.text.insert("\n") catch {};
        return .none;
    }
    if (key.matches("enter")) return form.advance(true);
    if ((field.kind == .input or field.kind == .text) and key.matches("ctrl+v")) return .paste;
    switch (field.kind) {
        .input => |*input| {
            if (key.matches("down")) return form.advance(false);
            if (key.matches("up")) return form.back();
            _ = input.handleKey(key);
        },
        .text => |*area| _ = area.handleKey(key),
        .choice => |*choice| {
            if (key.matches("down")) return form.advance(false);
            if (key.matches("up")) return form.back();
            const count = choice.options.len;
            if (key.matches("left") or key.matches("h")) {
                choice.index -|= 1;
            } else if (key.matches("right") or key.matches("l")) {
                choice.index = @min(choice.index + 1, count -| 1);
            } else if (key.matches("space") and count > 0) {
                choice.index = (choice.index + 1) % count;
            }
        },
        .select => |*s| _ = s.handleKey(key),
        .multi_select => |*m| {
            _ = m.handleKey(key);
            form.problem = null;
        },
        .confirm => |*c| {
            if (key.matches("down")) return form.advance(false);
            if (key.matches("up")) return form.back();
            _ = c.handleKey(key);
        },
        .file => |picker| return form.filePicked(picker.update(.{ .key = key })),
        .note => {},
    }
    return .none;
}

/// After the file picker had a message: on to the next field once it chose a file.
fn filePicked(form: *Form, cmd: tui.Cmd) tui.Cmd {
    const picker = form.fields[form.focus].kind.file;
    if (cmd.len > 0 and cmd.slice()[0] == .quit) {
        if (picker.status == .canceled) {
            form.status = .canceled;
            return .quit;
        }
        return form.advance(true);
    }
    return cmd;
}

/// Moves to the next field (checking this one first with `check`), the next page, or
/// submits from the last.
fn advance(form: *Form, checked: bool) tui.Cmd {
    if (checked and !form.validField(form.focus)) return .none;
    if (form.nextField(form.focus, true)) |next| {
        const crossing = form.layout == .pages and form.pages.len > 0 and
            form.pageOf(next) != form.pageOf(form.focus);
        // A page is checked whole before the next one shows.
        const page = form.pageRange(form.pageOf(form.focus));
        if (crossing and !form.checkRange(page)) return .none;
        form.focusOn(next);
        return .none;
    }
    if (!checked) return .none;
    return form.submit();
}

fn back(form: *Form) tui.Cmd {
    if (form.nextField(form.focus, false)) |previous| form.focusOn(previous);
    return .none;
}

fn checkRange(form: *Form, range: anytype) bool {
    for (range.start..range.end) |i| {
        if (form.askable(i) and !form.validField(i)) {
            form.focusOn(i);
            _ = form.validField(i);
            return false;
        }
    }
    return true;
}

/// Checks every field; submits and quits when all pass, otherwise focuses the first
/// that does not.
pub fn submit(form: *Form) tui.Cmd {
    var first_invalid: ?usize = null;
    for (0..form.fields.len) |i| {
        if (!form.askable(i)) continue;
        if (!form.check(i) and first_invalid == null) first_invalid = i;
    }
    if (first_invalid) |i| {
        form.focusOn(i);
        _ = form.validField(i);
        return .none;
    }
    form.status = .submitted;
    return .quit;
}

/// `check`, and for kinds without a message of their own, `problem` set or cleared.
fn validField(form: *Form, index: usize) bool {
    const ok = form.check(index);
    if (index == form.focus) {
        const counted = form.fields[index].kind == .multi_select;
        form.problem = if (ok or !counted) null else form.tooFew();
        if (!ok and form.fields[index].kind == .text) form.problem = form.required();
    }
    return ok;
}

/// Checks field `index`, recording its message; returns whether it is valid.
pub fn check(form: *Form, index: usize) bool {
    const field = &form.fields[index];
    switch (field.kind) {
        .input => |*input| {
            if (field.required and input.value().len == 0) {
                input.message = form.required();
                return false;
            }
            return input.check();
        },
        .text => |*area| return !field.required or area.value().len > 0,
        .multi_select => |*m| return m.count() >= m.min,
        .file => |picker| return !field.required or picker.chosen != null,
        else => return true,
    }
}

fn focusOn(form: *Form, index: usize) void {
    form.focus = index;
    form.problem = null;
    for (form.fields, 0..) |*field, i| switch (field.kind) {
        .input => |*input| input.focused = i == index,
        .text => |*area| area.focused = i == index,
        else => {},
    };
}

/// Asks the fields one after another as plain lines (`tui.plain`), for screen readers:
/// no redraw, no cursor movement, no color. Choices and selects are numbered, a
/// multi-select takes numbers separated by commas, a confirm y or n, an input a line, a
/// text lines until an empty line twice, a file a typed path; notes and page titles are
/// printed as text. An empty answer keeps the field's value. An answer the field refuses
/// is asked again after its message. Sets `status`: submitted, or canceled (returning
/// false) at the end of input. `tui.run` asks this way when `ACCESSIBLE` is set; over
/// other streams, call it yourself:
///
/// ```zig
/// var lines: tui.plain.Lines = .{ .arena = arena, .in = in, .out = out };
/// _ = try form.askPlainly(&lines);
/// ```
pub fn askPlainly(form: *Form, lines: *tui.plain.Lines) !bool {
    form.status = .canceled;
    if (form.title.len > 0) try lines.say(form.title);
    for (form.fields, 0..) |*field, i| {
        if (form.pages.len > 0) {
            const page = form.pages[form.pageOf(i)];
            if (form.pageRange(form.pageOf(i)).start == i and page.title.len > 0) {
                try lines.say(page.title);
                if (page.description.len > 0) try lines.say(page.description);
            }
        }
        if (field.hide) |hide| if (hide(form)) continue;
        if (field.kind == .note) {
            try lines.say(field.label);
            if (field.description.len > 0) try lines.say(field.description);
            continue;
        }
        if (field.description.len > 0) try lines.say(field.description);
        form.focus = i;
        if (!try form.askField(lines, i)) return false;
    }
    try lines.out.flush();
    form.status = .submitted;
    return true;
}

/// Asks field `i` until it is valid; false at the end of input.
fn askField(form: *Form, lines: *tui.plain.Lines, i: usize) !bool {
    const field = &form.fields[i];
    const label = if (field.required)
        try tui.Messages.text(lines.arena, form.messages.required_label, .{field.label})
    else
        field.label;
    var problem: ?[]const u8 = null;
    while (true) : (problem = form.problemOf(i)) {
        switch (field.kind) {
            .input => |*input| {
                const answer = try lines.ask(label, problem, input.password) orelse return false;
                if (answer.len > 0) try input.setValue(answer);
            },
            .text => |*area| {
                if (problem) |why| try lines.say(why);
                // A copy: with nothing typed, `text` answers with it, and `setValue`
                // clears the text before copying.
                const kept = try lines.arena.dupe(u8, area.value());
                try area.setValue(try lines.text(label, area.placeholder, kept));
            },
            .choice => |*choice| {
                choice.index = try pickOne(lines, label, choice.options, choice.index) orelse
                    return false;
            },
            .select => |*s| {
                s.index = try pickOne(lines, label, s.options, s.index) orelse return false;
            },
            .multi_select => |*m| {
                if (problem) |why| try lines.say(why);
                const options = m.options[0..@min(m.options.len, 64)];
                var preset: std.ArrayList(usize) = .empty;
                for (0..options.len) |o| if (m.isChosen(o)) try preset.append(lines.arena, o);
                const chosen = try lines.choose(label, options, .{
                    .limit = m.limit orelse options.len,
                    .min = 0,
                    .preset = preset.items,
                }) orelse return false;
                m.chosen = 0;
                for (chosen) |o| m.chosen |= @as(u64, 1) << @intCast(o);
            },
            .confirm => |*c| c.value = try lines.confirm(label, c.value) orelse return false,
            .file => |picker| {
                var again = problem;
                while (true) : (again = form.messages.path_again) {
                    const answer = try lines.ask(label, again, false) orelse return false;
                    if (answer.len == 0 or try picker.chooseTyped(answer)) break;
                }
            },
            .note => unreachable,
        }
        if (form.check(i)) return true;
        if (lines.ended) return false;
    }
}

fn pickOne(
    lines: *tui.plain.Lines,
    label: []const u8,
    options: []const []const u8,
    index: usize,
) !?usize {
    const chosen = try lines.choose(label, options, .{ .preset = &.{index} }) orelse return null;
    return chosen[0];
}

/// What field `i` says about why it is not valid, after `check`.
fn problemOf(form: *const Form, i: usize) []const u8 {
    return switch (form.fields[i].kind) {
        .input => |*input| input.message orelse form.required(),
        .multi_select => form.tooFew(),
        else => form.required(),
    };
}

pub fn view(form: *const Form, w: *Writer) Writer.Error!void {
    var rows: Rows = .{ .out = w };
    if (form.terminal_height) |height| {
        // Drawn once to count the rows and find the focused field's.
        var none: Writer.Discarding = .init(&.{});
        var all: Rows = .{ .out = &none.writer };
        try form.draw(&all);
        rows.from = all.start(height);
        rows.to = rows.from + @max(height, 1);
    }
    try form.draw(&rows);
}

/// The rows a form is drawn in, of which only those from `from` to `to` are written.
const Rows = struct {
    out: *Writer,
    from: usize = 0,
    to: usize = std.math.maxInt(usize),
    /// The row being written.
    row: usize = 0,
    /// The focused field's rows, and the one to show when they are too many.
    first: usize = 0,
    last: usize = 0,
    cursor: ?usize = null,
    interface: Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    /// The first row to show on a terminal of `height` rows: the focused field amid what
    /// is around it.
    fn start(rows: *const Rows, height: usize) usize {
        const total = rows.row + 1;
        if (total <= height or height == 0) return 0;
        const field = rows.last + 1 - rows.first;
        const from = if (field <= height)
            rows.first -| (height - field) / 2
        else
            @max(rows.first, (rows.cursor orelse rows.last) + 1 -| height);
        return @min(from, total - height);
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const rows: *Rows = @alignCast(@fieldParentPtr("interface", w));
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| {
            try rows.write(chunk);
            written += chunk.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try rows.write(last);
        return written + last.len * splat;
    }

    fn write(rows: *Rows, bytes: []const u8) Writer.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const shown = rows.from <= rows.row and rows.row < rows.to;
            if (shown) try rows.out.writeAll(line);
            if (lines.peek() == null) return;
            rows.row += 1;
            if (shown and rows.row < rows.to) try rows.out.writeByte('\n');
        }
    }
};

fn draw(form: *const Form, rows: *Rows) Writer.Error!void {
    const w = &rows.interface;
    if (form.title.len > 0) {
        try form.styles.title.paintWrapped(w, form.title, form.terminal_width);
        try w.writeAll("\n\n");
    }
    if (form.pages.len == 0) {
        try form.viewRange(rows, 0, form.fields.len);
    } else switch (form.layout) {
        .pages => {
            const page = form.pageOf(form.focus);
            try form.viewPage(rows, page);
        },
        .stack => for (0..form.pages.len) |page| {
            if (page > 0) try w.writeAll("\n\n");
            try form.viewPage(rows, page);
        },
        .columns => |n| try form.viewColumns(rows, @max(n, 1)),
    }
    if (form.show_help) {
        try w.writeAll("\n\n");
        try form.styles.help.paintWrapped(w, form.helpLine(), form.terminal_width);
    }
}

fn helpLine(form: *const Form) []const u8 {
    const m = form.messages;
    return switch (form.fields[form.focus].kind) {
        .select => m.form_keys_select,
        .multi_select => m.form_keys_multi_select,
        .text => m.form_keys_text,
        .confirm => m.form_keys_confirm,
        .file => m.form_keys_file,
        else => m.form_keys,
    };
}

fn required(form: *const Form) []const u8 {
    return form.required_message orelse form.messages.required;
}

fn tooFew(form: *const Form) []const u8 {
    return form.too_few_message orelse form.messages.too_few;
}

fn viewPage(form: *const Form, rows: *Rows, page: usize) Writer.Error!void {
    const w = &rows.interface;
    const p = form.pages[page];
    if (p.title.len > 0) {
        try form.styles.title.paintWrapped(w, p.title, form.columns());
        try w.writeByte('\n');
        if (p.description.len > 0) {
            try form.styles.description.paintWrapped(w, p.description, form.columns());
            try w.writeByte('\n');
        }
        try w.writeByte('\n');
    }
    const range = form.pageRange(page);
    try form.viewRange(rows, range.start, range.end);
}

fn viewColumns(form: *const Form, rows: *Rows, wanted: usize) Writer.Error!void {
    const w = &rows.interface;
    // Each page drawn as a block `column_width` wide, the blocks of a row joined side by
    // side, `wanted` pages a row (four at most, and as many as fit).
    const page_width = tui.layout.narrower(form.column_width, form.terminal_width).?;
    const fitting = (form.terminal_width orelse std.math.maxInt(usize)) / @max(page_width, 1);
    const per_row = @min(wanted, 4, @max(fitting, 1));
    var page: usize = 0;
    while (page < form.pages.len) {
        if (page > 0) try w.writeAll("\n\n");
        const count = @min(per_row, form.pages.len - page);
        var storage: [4][4096]u8 = undefined;
        var blocks: [4][]const u8 = undefined;
        for (0..count) |i| {
            var raw: [4096]u8 = undefined;
            var block: Writer = .fixed(&raw);
            var block_rows: Rows = .{ .out = &block };
            form.viewPage(&block_rows, page + i) catch {};
            if (form.pageOf(form.focus) == page + i) {
                rows.first = rows.row + block_rows.first;
                rows.last = rows.row + block_rows.last;
                if (block_rows.cursor) |cursor| rows.cursor = rows.row + cursor;
            }
            var out: Writer = .fixed(&storage[i]);
            const style: tui.Style = .{
                .width = page_width,
                .padding = .{ .right = column_gap },
            };
            style.render(&out, block.buffered()) catch {};
            blocks[i] = out.buffered();
        }
        try tui.layout.joinHorizontal(w, .start, blocks[0..count]);
        page += count;
    }
}

fn viewRange(form: *const Form, rows: *Rows, from: usize, to: usize) Writer.Error!void {
    const w = &rows.interface;
    var first = true;
    for (from..to) |i| {
        const field = &form.fields[i];
        if (field.hide) |hide| if (hide(form)) continue;
        if (!first) try w.writeAll("\n\n");
        first = false;
        const focused = i == form.focus;
        if (focused) rows.first = rows.row;
        defer if (focused) {
            rows.last = rows.row;
        };
        const label = if (focused and field.takesFocus())
            form.styles.focused_label
        else
            form.styles.label;
        const typed = field.kind == .input or field.kind == .text;
        var starred: [512]u8 = undefined;
        const name = if (field.required and typed)
            std.fmt.bufPrint(&starred, "{s} *", .{field.label}) catch field.label
        else
            field.label;
        try label.paintWrapped(w, name, form.columns());
        if (field.description.len > 0) {
            try w.writeByte('\n');
            try form.styles.description.paintWrapped(w, field.description, form.columns());
        }
        if (field.kind == .note) continue;
        try w.writeByte('\n');
        switch (field.kind) {
            .input => |*input| try input.view(w),
            .text => |*area| try area.view(w),
            .choice => |choice| try form.viewChoice(w, choice),
            .select => |*s| try form.viewSelect(rows, s, focused),
            .multi_select => |*m| try form.viewMultiSelect(rows, m, focused),
            .confirm => |c| try form.viewConfirm(w, c, focused),
            .file => |picker| if (focused) {
                try picker.view(w);
            } else if (picker.chosen) |path| {
                try form.styles.option.paintCut(w, path, form.columns());
            },
            .note => unreachable,
        }
        if (focused) if (form.problem) |problem| {
            try w.writeByte('\n');
            try form.styles.@"error".paintWrapped(w, problem, form.columns());
        };
    }
}

/// The columns there are for text after `used` columns.
fn roomAfter(form: *const Form, used: usize) ?usize {
    return if (form.columns()) |total| total -| used else null;
}

fn viewChoice(form: *const Form, w: *Writer, choice: Choice) Writer.Error!void {
    var flow: tui.layout.Flow = .{ .columns = form.columns() };
    const room = form.roomAfter(2);
    for (choice.options, 0..) |option, i| {
        try flow.next(w, tui.width.of(option) + 2, " ");
        if (i == choice.index) {
            try form.styles.chosen.paint(w, "[");
            try form.styles.chosen.paintCut(w, option, room);
            try form.styles.chosen.paint(w, "]");
        } else {
            try w.writeByte(' ');
            try form.styles.option.paintCut(w, option, room);
            try w.writeByte(' ');
        }
    }
}

fn viewSelect(
    form: *const Form,
    rows: *Rows,
    s: *const Select,
    focused: bool,
) Writer.Error!void {
    const w = &rows.interface;
    if (!focused) return form.styles.chosen.paintCut(w, s.selected(), form.columns());
    const room = form.roomAfter(2);
    if (s.filtering or s.filter_len > 0) {
        try form.styles.description.paint(w, "/");
        try tui.width.truncateLeft(w, s.query(), room orelse s.query().len, "…");
        if (s.filtering) try (tui.Style{ .reverse = true }).paint(w, " ");
        try w.writeByte('\n');
    }
    var shown: usize = 0;
    var i = s.offset;
    while (i < s.options.len and shown < s.height) : (i += 1) {
        if (!s.visible(i)) continue;
        if (shown > 0) try w.writeByte('\n');
        shown += 1;
        if (i == s.index) {
            rows.cursor = rows.row;
            try form.styles.cursor.paint(w, "> ");
            try form.styles.chosen.paintCut(w, s.options[i], room);
        } else {
            try w.writeAll("  ");
            try form.styles.option.paintCut(w, s.options[i], room);
        }
    }
}

fn viewMultiSelect(
    form: *const Form,
    rows: *Rows,
    m: *const MultiSelect,
    focused: bool,
) Writer.Error!void {
    const w = &rows.interface;
    if (!focused) {
        var flow: tui.layout.Flow = .{ .columns = form.columns() };
        for (m.options, 0..) |option, i| if (m.isChosen(i)) {
            try flow.next(w, tui.width.of(option), ", ");
            try form.styles.chosen.paintCut(w, option, form.columns());
        };
        if (flow.used == null) try form.styles.description.paint(w, form.messages.none);
        return;
    }
    const room = form.roomAfter(6);
    for (m.options[0..@min(m.options.len, 64)], 0..) |option, i| {
        if (i > 0) try w.writeByte('\n');
        if (i == m.cursor) rows.cursor = rows.row;
        if (i == m.cursor) try form.styles.cursor.paint(w, "> ") else try w.writeAll("  ");
        if (m.isChosen(i)) {
            try form.styles.chosen.paint(w, "[•] ");
            try form.styles.chosen.paintCut(w, option, room);
        } else {
            try form.styles.option.paint(w, "[ ] ");
            try form.styles.option.paintCut(w, option, room);
        }
    }
}

fn viewConfirm(form: *const Form, w: *Writer, c: Confirm, focused: bool) Writer.Error!void {
    const on = if (focused) form.styles.button else form.styles.chosen;
    const off = form.styles.blurred_button;
    const labels = [2][]const u8{
        c.affirmative orelse form.messages.yes,
        c.negative orelse form.messages.no,
    };
    var flow: tui.layout.Flow = .{ .columns = form.columns() };
    for (labels, [2]bool{ c.value, !c.value }) |label, chosen| {
        const style = if (chosen) on else off;
        try flow.next(w, tui.width.of(label) + 2, " ");
        try style.paint(w, " ");
        try style.paintCut(w, label, form.roomAfter(2));
        try style.paint(w, " ");
    }
}

const testing = std.testing;
const Driver = tui.testing.Driver(Form);

/// The default styles without colors, for tests that compare text.
const plain: Form.Styles = .base;

fn noSpaces(text: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, text, ' ') != null) return "no spaces, please";
    return null;
}

fn testFields() [2]Field {
    return .{
        .{
            .label = "Name",
            .kind = .{ .input = .{ .gpa = testing.allocator, .validate = noSpaces } },
            .required = true,
        },
        .{
            .label = "Pin",
            .description = "Four digits",
            .kind = .{ .input = .{ .gpa = testing.allocator, .password = true, .prompt = "" } },
        },
    };
}

fn freeFields(fields: []Field) void {
    for (fields) |*field| field.deinit();
}

test "fill in the fields and submit" {
    var fields = testFields();
    defer freeFields(&fields);
    var d: Driver = try .init(testing.allocator, .{ .fields = &fields, .show_help = false }, .{});
    defer d.deinit();
    try d.expectFrame("Name *\n>  \n\nPin\nFour digits"); // an empty, unfocused field draws nothing
    try d.typeText("ada");
    try d.press("enter");
    try testing.expectEqual(1, d.model().focus);
    try d.typeText("1234");
    try d.expectFrame("Name *\n> ada\n\nPin\nFour digits\n•••• ");
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqualStrings("ada", fields[0].kind.input.value());
    try testing.expectEqualStrings("1234", fields[1].kind.input.value());
}

test "an invalid field keeps the focus and says why" {
    var fields = testFields();
    defer freeFields(&fields);
    var d: Driver = try .init(testing.allocator, .{ .fields = &fields, .title = "Sign up" }, .{});
    defer d.deinit();
    try d.press("enter");
    try testing.expectEqual(0, d.model().focus);
    try d.expectFrameContains("This field is required");
    try d.typeText("a b");
    try d.press("tab");
    try testing.expectEqual(1, d.model().focus);
    try d.press("enter"); // submitting finds the bad name
    try testing.expect(!d.done());
    try testing.expectEqual(0, d.model().focus);
    try d.expectFrame("Sign up\n\nName *\n> a b \nno spaces, please\n\nPin\nFour digits\n\n\n" ++
        "tab next • shift+tab back • ←/→ choose • enter submit • esc cancel");
    try d.press("backspace");
    try d.press("backspace");
    try d.press("shift+tab"); // stays on the first field
    try d.press("down");
    try d.press("enter");
    try testing.expect(d.done());
}

test "esc cancels; pastes go to the focused field" {
    var fields = testFields();
    defer freeFields(&fields);
    var d: Driver = try .init(testing.allocator, .{ .fields = &fields }, .{});
    defer d.deinit();
    try d.press("tab");
    try d.paste("42");
    try testing.expectEqualStrings("42", fields[1].kind.input.value());
    try d.press("esc");
    try testing.expectEqual(Status.canceled, d.model().status);
}

test "a choice moves with left and right, and cycles with space" {
    var fields = [_]Field{
        .{ .label = "Plan", .kind = .{ .choice = .{ .options = &.{ "free", "pro", "team" } } } },
        .{ .label = "Name", .kind = .{ .input = .{ .gpa = testing.allocator } } },
    };
    defer for (&fields) |*field| field.deinit();
    var d: Driver = try .init(testing.allocator, .{ .fields = &fields, .show_help = false }, .{});
    defer d.deinit();
    try d.expectFrame("Plan\n[free]  pro   team \n\nName\n> ");
    try d.press("right");
    try d.press("l");
    try d.press("right"); // stays on the last
    try testing.expectEqualStrings("team", fields[0].kind.choice.selected());
    try d.press("space"); // wraps around
    try d.press("left"); // stays on the first
    try d.paste("ignored");
    try d.expectFrame("Plan\n[free]  pro   team \n\nName\n> ");
    try d.press("enter");
    try d.typeText("x");
    try d.press("enter");
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqual(0, fields[0].kind.choice.index);
}

test "selects filter, multi-selects need their minimum, confirms toggle" {
    var fields = [_]Field{
        .{
            .label = "Region",
            .kind = .{ .select = .{ .options = &.{ "eu-west", "us-east", "ap-south" } } },
        },
        .{ .label = "Extras", .kind = .{ .multi_select = .{
            .options = &.{ "ssl", "cdn", "waf" },
            .min = 1,
            .limit = 2,
        } } },
        .{ .label = "Agree?", .kind = .{ .confirm = .{} } },
    };
    var d: Driver = try .init(
        testing.allocator,
        .{ .fields = &fields, .show_help = false, .styles = plain },
        .{},
    );
    defer d.deinit();
    try d.expectFrame("Region\n> eu-west\n  us-east\n  ap-south\n\nExtras\nnone\n\n" ++
        "Agree?\n Yes   No ");
    try d.typeText("/us");
    try d.press("enter"); // ends the filter
    try d.expectFrameContains("> us-east");
    try d.press("enter");
    try testing.expectEqualStrings("us-east", fields[0].kind.select.selected());
    try d.press("enter"); // nothing chosen yet
    try d.expectFrameContains("Choose more");
    try d.press("space");
    try d.press("down");
    try d.press("space");
    try d.press("down");
    try d.press("space"); // the limit is two
    try testing.expectEqual(2, fields[1].kind.multi_select.count());
    try d.press("enter");
    try d.press("y");
    try d.press("enter");
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expect(fields[2].kind.confirm.value);
}

fn proOnly(form: *const Form) bool {
    return form.fields[0].kind.choice.index != 1;
}

test "pages show one at a time; hidden fields are skipped" {
    var fields = [_]Field{
        .{ .label = "Plan", .kind = .{ .choice = .{ .options = &.{ "free", "pro" } } } },
        .{
            .label = "Seats",
            .kind = .{ .input = .{ .gpa = testing.allocator } },
            .hide = proOnly,
            .required = true,
        },
        .{ .label = "About", .description = "That is all.", .kind = .note },
        .{ .label = "Notes", .kind = .{ .text = .{ .gpa = testing.allocator } } },
    };
    defer for (&fields) |*field| field.deinit();
    var d: Driver = try .init(testing.allocator, .{
        .fields = &fields,
        .pages = &.{ .{ .title = "Plan", .count = 2 }, .{ .title = "More", .count = 2 } },
        .show_help = false,
        .styles = plain,
    }, .{});
    defer d.deinit();
    // Free plan: no seats asked.
    try d.expectFrame("Plan\n\nPlan\n[free]  pro ");
    try d.press("enter");
    try testing.expectEqual(3, d.model().focus); // the note is skipped too
    try d.expectFrameContains("More");
    try d.typeText("line one");
    try d.press("alt+enter");
    try d.typeText("two");
    try d.press("shift+tab");
    try d.press("right"); // pro
    try d.press("enter"); // now seats is asked, and required
    try testing.expectEqual(1, d.model().focus);
    try d.press("enter");
    try d.expectFrameContains("This field is required");
    try d.typeText("5");
    try d.press("enter");
    try d.press("enter");
    try testing.expectEqual(Status.submitted, d.model().status);
    try testing.expectEqualStrings("line one\ntwo", fields[3].kind.text.value());
}

/// Runs `askPlainly` over `typed`, returning what it wrote.
fn askTyped(arena: *std.heap.ArenaAllocator, form: *Form, typed: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed(typed);
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    _ = try form.askPlainly(&lines);
    return out.written();
}

test "asked plainly: numbered choices, y or n, typed lines, and re-asking" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fields = [_]Field{
        .{
            .label = "Name",
            .kind = .{ .input = .{ .gpa = testing.allocator, .validate = noSpaces } },
            .required = true,
        },
        .{ .label = "Plan", .kind = .{ .choice = .{ .options = &.{ "free", "pro" } } } },
        .{ .label = "Read this", .description = "Billing is monthly.", .kind = .note },
        .{
            .label = "Fruit",
            .kind = .{ .select = .{ .options = &.{ "apple", "banana", "cherry" } } },
        },
        .{
            .label = "Extras",
            .kind = .{ .multi_select = .{ .options = &.{ "ssl", "cdn", "dns" }, .min = 2 } },
        },
        .{ .label = "Agree?", .kind = .{ .confirm = .{} } },
    };
    defer freeFields(&fields);
    var form: Form = .{ .fields = &fields, .title = "Sign up" };
    const shown = try askTyped(&arena, &form, "\nada lovelace\nada\n1\n9\n2\n1\n3,1\nmaybe\ny\n");
    try testing.expectEqualStrings(
        "Sign up\n" ++
            "Name (required): This field is required\n" ++
            "Name (required): no spaces, please\n" ++
            "Name (required): " ++
            "Plan\n1) free\n2) pro\nNumber (1-2, enter for 1): " ++
            "Read this\nBilling is monthly.\n" ++
            "Fruit\n1) apple\n2) banana\n3) cherry\nNumber (1-3, enter for 1): " ++
            "Type the numbers of items in the list.\nNumber (1-3, enter for 1): " ++
            "Extras\n1) ssl\n2) cdn\n3) dns\nNumbers (1-3, up to 3, enter for none): " ++
            "Choose more\n" ++
            "Extras\n1) ssl\n2) cdn\n3) dns\nNumbers (1-3, up to 3, enter for 1): " ++
            "Agree? (y/N): Answer yes or no.\nAgree? (y/N): ",
        shown,
    );
    try testing.expectEqual(Status.submitted, form.status);
    try testing.expectEqualStrings("ada", fields[0].kind.input.value());
    try testing.expectEqual(0, fields[1].kind.choice.index);
    try testing.expectEqual(1, fields[3].kind.select.index);
    try testing.expect(fields[4].kind.multi_select.isChosen(0));
    try testing.expect(!fields[4].kind.multi_select.isChosen(1));
    try testing.expect(fields[4].kind.multi_select.isChosen(2));
    try testing.expect(fields[5].kind.confirm.value);
}

test "asked plainly: a typed path must be one the picker would let choose" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src.zig");
    for ([_][]const u8{ "a.zig", "a.txt" }) |name| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    }
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var picker: FilePicker = try .init(testing.allocator, testing.io, root, .{
        .extensions = &.{".zig"},
    });
    defer picker.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fields = [_]Field{.{ .label = "File", .kind = .{ .file = &picker }, .required = true }};
    var form: Form = .{ .fields = &fields };
    // Another extension, a directory, and nothing there.
    const shown = try askTyped(&arena, &form, "\na.txt\nsrc.zig\ngone.zig\na.zig\n");
    try testing.expectEqual(Status.submitted, form.status);
    try testing.expectEqualStrings("a.zig", std.fs.path.basename(picker.chosen.?));
    const again = "Type the path of something to choose.\nFile (required): ";
    const expected = "File (required): This field is required\nFile (required): " ++ again ++
        again ++ again;
    try testing.expectEqualStrings(expected, shown);
    // Enter keeps what was chosen.
    _ = try askTyped(&arena, &form, "\n");
    try testing.expectEqualStrings("a.zig", std.fs.path.basename(picker.chosen.?));
}

test "asked plainly: a follow-up shows for its answer; the end of input cancels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fields = [_]Field{
        .{ .label = "Plan", .kind = .{ .choice = .{ .options = &.{ "free", "pro" } } } },
        .{ .label = "Seats", .kind = .{ .input = .{ .gpa = testing.allocator } }, .hide = proOnly },
        .{ .label = "Notes", .kind = .{ .text = .{ .gpa = testing.allocator } } },
    };
    defer freeFields(&fields);
    var form: Form = .{
        .fields = &fields,
        .pages = &.{ .{ .title = "Plan", .count = 2 }, .{ .title = "More", .count = 1 } },
    };
    const shown = try askTyped(&arena, &form, "2\n5\none\n\n\n");
    try testing.expectEqualStrings(
        "Plan\n1) free\n2) pro\nNumber (1-2, enter for 1): Seats: More\nNotes\n" ++
            "Type the text; an empty line twice, or Ctrl-D, ends it.\n",
        shown[5..],
    );
    try testing.expectEqualStrings("5", fields[1].kind.input.value());
    try testing.expectEqualStrings("one", fields[2].kind.text.value());
    try testing.expectEqual(Status.submitted, form.status);

    var again: Form = .{ .fields = &fields };
    _ = try askTyped(&arena, &again, "");
    try testing.expectEqual(Status.canceled, again.status);

    // A required text left empty at the end of input cancels instead of asking forever;
    // one with a value keeps it.
    fields[2].required = true;
    var last: Form = .{ .fields = fields[2..] };
    _ = try askTyped(&arena, &last, "");
    try testing.expectEqual(Status.submitted, last.status);
    try testing.expectEqualStrings("one", fields[2].kind.text.value());
    try fields[2].kind.text.setValue("");
    _ = try askTyped(&arena, &last, "");
    try testing.expectEqual(Status.canceled, last.status);
}

test "a narrow terminal: labels wrap, options and buttons break into rows, columns stack" {
    var fields = [_]Field{
        .{ .label = "Your full name", .required = true, .kind = .{ .input = .{
            .gpa = testing.allocator,
        } } },
        .{ .label = "Size", .kind = .{ .choice = .{
            .options = &.{ "small", "medium", "large" },
        } } },
        .{ .label = "Sure", .kind = .{ .confirm = .{
            .affirmative = "Certainly",
            .negative = "Never",
        } } },
    };
    defer for (&fields) |*field| field.deinit();
    var d: tui.testing.Driver(Form) = try .init(testing.allocator, .{
        .fields = &fields,
        .pages = &.{ .{ .count = 2 }, .{ .count = 1 } },
        .layout = .{ .columns = 2 },
        .column_width = 18,
        .show_help = false,
    }, .{ .program = .{ .size = .{ .width = 14, .height = 30 } } });
    defer d.deinit();
    try d.typeText("Ada Lovelace");
    const narrow = "Your full\nname *\n>  Lovelace\n\nSize\n[small]\n medium\n" ++
        " large\n\nSure\n Certainly\n Never\n";
    try expectTrimmed(&d, narrow);
    try d.resize(.{ .width = 40, .height = 30 });
    try expectTrimmed(&d, "Your full name *  Sure\n> Ada Lovelace     Certainly\n" ++
        "                   Never\nSize\n[small]  medium\n large\n");
}

test "a form taller than the terminal scrolls to the focused field, and to a list's cursor" {
    var fields = [_]Field{
        .{ .label = "One", .kind = .{ .confirm = .{} } },
        .{ .label = "Many", .kind = .{ .multi_select = .{
            .options = &.{ "a", "b", "c", "d", "e", "f", "g" },
        } } },
        .{ .label = "Two", .kind = .{ .confirm = .{} } },
        .{ .label = "Text", .kind = .{ .text = .{ .gpa = testing.allocator, .prompt = "" } } },
    };
    defer for (&fields) |*field| field.deinit();
    var d: tui.testing.Driver(Form) = try .init(testing.allocator, .{
        .fields = &fields,
        .show_help = false,
        .styles = plain,
    }, .{ .program = .{ .size = .{ .width = 20, .height = 5 } } });
    defer d.deinit();
    const form = d.model();
    try expectTrimmed(&d, "One\n Yes   No\n\nMany\nnone\n");
    // Seven options in five rows: the label first, then the rows down to the cursor.
    try d.press("tab");
    try expectTrimmed(&d, "Many\n> [ ] a\n  [ ] b\n  [ ] c\n  [ ] d\n");
    for (0..5) |_| try d.press("down");
    try expectTrimmed(&d, "  [ ] b\n  [ ] c\n  [ ] d\n  [ ] e\n> [ ] f\n");
    // With what is around it, where there is room.
    try d.press("tab");
    try testing.expectEqual(2, form.focus);
    try expectTrimmed(&d, "\nTwo\n Yes   No\n\nText\n");
    // A text keeps a row for its label, and never takes more than the terminal has.
    try d.press("tab");
    for (0..9) |_| try d.press("ctrl+j");
    try d.typeText("end");
    const text = try d.frameText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "Text"));
    try testing.expect(std.mem.indexOf(u8, text, "end") != null);
    try testing.expectEqual(5, tui.layout.size(text).height);
    // Whole again on a tall terminal.
    try d.resize(.{ .width = 20, .height = 60 });
    try d.expectFrameContains("One");
    try d.expectFrameContains("end");
}

/// The frame without its rows' trailing spaces.
fn expectTrimmed(d: *tui.testing.Driver(Form), expected: []const u8) !void {
    const text = try d.frameText(testing.allocator);
    defer testing.allocator.free(text);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tui.testing.writeTrimmed(&out.writer, text);
    try testing.expectEqualStrings(expected, out.written());
}
