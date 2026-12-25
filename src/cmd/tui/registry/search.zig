//! A search bar to embed: a query typed on one line, matched in the items a host gives it,
//! a current match that moves from one to the next round either end, and the count
//! ("3/17"). The host says what to search and shows where the matches are; `pager`,
//! `textarea` (with replacing), `logview`, `diffview`, and `editor` use it, and `table`
//! and `tree` have the hooks for it.
//!
//! ```zig
//! // A host's items, in order: one text each (`addParts` joins a row's cells).
//! pub fn searchItems(host: *const Host, items: anytype) !void {
//!     for (host.lines) |line| try items.add(line);
//! }
//! // In the host's update, while `search.open`:
//! if (host.search.wantsPaste(key)) return .paste;
//! switch (host.search.handleKey(key, host, .{ .item = host.top })) {
//!     .moved => host.reveal(host.search.currentMatch().?),
//!     else => {},
//! }
//! // And a `.paste` message goes to `search.paste`, as the key does.
//! ```
//!
//! Matching: a query with no capital letter ignores ASCII case (smart case). With `regex`
//! on (the default) it is a regular expression (`term.Regex`), and one that does not
//! compile is searched for as typed, with a message saying so; off, it is always the text
//! as typed. `incremental` finds as each key is typed; off, only enter does.
//!
//! Keys (`keys`), while open: enter goes to the first match from where the host says (and
//! closes the bar, or with `stay_open` goes on to the next); ctrl+n and ctrl+p go to the
//! next and previous match; up and down recall earlier queries (`history`, kept between
//! runs as `State`); alt+r turns regular expressions on and off; esc closes the bar and
//! forgets the matches. Opened by `openReplace`, the bar has a second line to type the
//! replacement in: tab moves between them, enter replaces the current match (the host
//! does it, on `.replace`) and alt+a, after asking y or n with the count, every match
//! (`.replace_all`).
//!
//! The bar keeps to the columns its host gives it (`resize`): the lines typed in scroll
//! sideways, and the count and the message take what is left, cut when it is too little.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Regex = tui.term.Regex;
const Input = @import("input.zig");

const Search = @This();

gpa: Allocator,
/// The query, and the replacement when replacing.
query: Input,
replacement: Input,
/// Whether keys go to the bar.
open: bool = false,
/// Opened to replace (`openReplace`); `on_replacement`: keys go to the replacement.
replacing: bool = false,
on_replacement: bool = false,
/// Asking whether to replace every match.
confirming: bool = false,
/// The query is a regular expression; off, the text as typed.
regex: bool = true,
/// Find as each key is typed; off, only when enter accepts the query.
incremental: bool = true,
/// Enter goes on to the next match and leaves the bar open, as an editor's find does;
/// off, it closes the bar, as `less` does.
stay_open: bool = false,
/// Where the query matched, by item and then by place in it.
matches: std.ArrayList(Match) = .empty,
/// The current match: an index into `matches`.
current: ?usize = null,
/// Why the last search found less than asked ("Pattern not found"), until the next key.
message: []const u8 = "",
/// Queries accepted, the latest last, at most `max_history`.
history: std.ArrayList([]const u8) = .empty,
/// The entry of `history` up and down have recalled; null: none.
history_at: ?usize = null,
/// The query compiled by the last `find`, and whether it ignores case.
compiled: ?Compiled = null,
/// An item lowered, for a query that ignores case; an item's parts joined.
scratch: std.ArrayList(u8) = .empty,
joined: std.ArrayList(u8) = .empty,
keys: tui.Keymap(Action) = default_keys,
/// The columns the bar may take, from `resize`; null: as many as it needs.
columns: ?usize = null,
styles: Styles = .{},
messages: *const tui.Messages = &.english,

/// The most queries `history` keeps.
pub const max_history = 50;

/// A match: bytes `start` to `end` of the text of item `item`.
pub const Match = struct { item: usize, start: usize, end: usize };

/// Where in the host's items a search starts: the first match at or after it goes first.
pub const Position = struct { item: usize = 0, at: usize = 0 };

pub const Direction = enum { forward, backward };

/// What a key did that the host has to act on.
pub const Event = enum {
    none,
    /// The current match changed: bring it into view.
    moved,
    /// The bar closed and the matches are gone.
    closed,
    /// Replace the current match with `replacement.value()`, then `find` and `go` on.
    replace,
    /// Replace every match (confirmed).
    replace_all,
};

const Compiled = struct { re: Regex, fold: bool };

pub const Action = enum {
    accept,
    close,
    next,
    previous,
    older,
    newer,
    toggle_regex,
    switch_field,
    replace_all,
};

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"enter"}, .action = .accept, .help = "find" },
    .{ .keys = &.{"esc"}, .action = .close, .help = "close" },
    .{ .keys = &.{"ctrl+n"}, .action = .next, .help = "next" },
    .{ .keys = &.{"ctrl+p"}, .action = .previous, .help = "previous" },
    .{ .keys = &.{"up"}, .action = .older, .help = "history", .label = "↑/↓" },
    .{ .keys = &.{"down"}, .action = .newer },
    .{ .keys = &.{"alt+r"}, .action = .toggle_regex, .help = "regex" },
    .{ .keys = &.{"tab"}, .action = .switch_field, .help = "replace with" },
    .{ .keys = &.{"alt+a"}, .action = .replace_all, .help = "replace all" },
} };

pub const Styles = struct {
    match: tui.Style = tui.Theme.default.selected,
    /// The current match: reversed, so it shows under `NO_COLOR`.
    current_match: tui.Style = reversed(tui.Theme.default.accent),
    count: tui.Style = tui.Theme.default.muted,
    message: tui.Style = tui.Theme.default.@"error",

    /// Matches `selected`, the current one `accent` reversed, the count `muted`, and
    /// messages `error`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .match = theme.selected,
            .current_match = reversed(theme.accent),
            .count = theme.muted,
            .message = theme.@"error",
        };
    }

    fn reversed(style: tui.Style) tui.Style {
        var with = style;
        with.reverse = true;
        return with;
    }
};

/// A closed bar. Free with `deinit`.
pub fn init(gpa: Allocator) Search {
    return .{
        .gpa = gpa,
        .query = .{ .gpa = gpa, .prompt = "/" },
        .replacement = .{ .gpa = gpa, .prompt = "→ ", .focused = false },
    };
}

/// Frees the query, the matches, and the history.
pub fn deinit(search: *Search) void {
    search.query.deinit();
    search.replacement.deinit();
    search.matches.deinit(search.gpa);
    if (search.compiled) |*c| c.re.deinit(search.gpa);
    for (search.history.items) |entry| search.gpa.free(entry);
    search.history.deinit(search.gpa);
    search.scratch.deinit(search.gpa);
    search.joined.deinit(search.gpa);
    search.* = undefined;
}

/// Takes its styles, and its lines', from `theme`.
pub fn useTheme(search: *Search, theme: tui.Theme) void {
    search.styles = .fromTheme(theme);
    search.query.useTheme(theme);
    search.replacement.useTheme(theme);
}

/// Takes its words from `messages`.
pub fn useMessages(search: *Search, messages: *const tui.Messages) void {
    search.messages = messages;
    search.query.useMessages(messages);
    search.replacement.useMessages(messages);
}

/// The queries typed, to keep between runs (`tui.state`).
pub const State = struct { history: []const []const u8 = &.{} };

/// The history; valid until it changes.
pub fn saveState(search: *const Search) State {
    return .{ .history = search.history.items };
}

/// Takes the history back, the latest `max_history` of it.
pub fn restoreState(search: *Search, state: State) Allocator.Error!void {
    const from = state.history.len -| max_history;
    for (state.history[from..]) |entry| try search.remember(entry);
}

/// Keeps the bar within `columns`: a host calls it on `.resize`, with what it has.
pub fn resize(search: *Search, columns: usize) void {
    search.columns = columns;
    search.replacement.resize(columns);
    search.fitQuery();
}

/// Bounds the query so the count and the message after it show, but by no more than half.
fn fitQuery(search: *Search) void {
    const columns = search.columns orelse return;
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    search.writeSuffix(&w) catch {};
    // A column of its own for the "…" of a suffix that is cut.
    search.query.resize(@max(columns -| @max(tui.width.of(w.buffered()), 1), columns / 2));
}

/// Opens the bar on an empty query, the matches forgotten.
pub fn openFind(search: *Search) void {
    search.clear();
    search.open = true;
}

/// Opens the bar to find and replace; the replacement typed last stays.
pub fn openReplace(search: *Search) void {
    search.openFind();
    search.replacing = true;
}

/// Closes the bar, forgetting the query and the matches.
pub fn clear(search: *Search) void {
    search.open = false;
    search.replacing = false;
    search.on_replacement = false;
    search.confirming = false;
    search.history_at = null;
    search.query.focused = true;
    search.replacement.focused = false;
    search.query.setValue("") catch {};
    search.matches.clearRetainingCapacity();
    search.current = null;
    if (search.compiled) |*c| c.re.deinit(search.gpa);
    search.compiled = null;
}

/// Whether a query has matches, the bar closed: n and N have somewhere to go.
pub fn active(search: *const Search) bool {
    return !search.open and search.query.value().len > 0;
}

/// The current match, if there is one.
pub fn currentMatch(search: *const Search) ?Match {
    const at = search.current orelse return null;
    return search.matches.items[at];
}

/// Applies a key while the bar is open: typing, moving between matches, the history,
/// replacing. `host` has `searchItems` (see the top of the file); `from` is where
/// matching starts when no match is current, as the cursor or the top of the screen.
pub fn handleKey(search: *Search, key: tui.input.Key, host: anytype, from: Position) Event {
    defer search.fitQuery();
    search.message = "";
    if (search.confirming) {
        search.confirming = false;
        return if (key.matches("y")) .replace_all else .none;
    }
    if (search.keys.match(key)) |action| switch (action) {
        .accept => {
            search.remember(search.query.value()) catch {};
            if (search.replacing) {
                if (search.current != null) return .replace;
                if (!search.incremental) search.find(host);
                return search.go(.forward, from);
            }
            if (!search.incremental) search.find(host);
            const moved = search.current != null and !search.stay_open;
            if (!search.stay_open) search.open = false;
            return if (moved) .moved else search.go(.forward, from);
        },
        .close => {
            search.clear();
            return .closed;
        },
        .next => return search.go(.forward, from),
        .previous => return search.go(.backward, from),
        .older, .newer => {
            const entries = search.history.items;
            if (entries.len == 0) return .none;
            const at = search.history_at orelse entries.len;
            const to = if (action == .older) at -| 1 else @min(at + 1, entries.len);
            search.history_at = if (to == entries.len) null else to;
            search.query.setValue(if (to == entries.len) "" else entries[to]) catch {};
            return search.typed(host, from);
        },
        .toggle_regex => {
            search.regex = !search.regex;
            return search.typed(host, from);
        },
        .switch_field => if (search.replacing) {
            search.on_replacement = !search.on_replacement;
            search.query.focused = !search.on_replacement;
            search.replacement.focused = search.on_replacement;
            return .none;
        },
        .replace_all => if (search.replacing) {
            if (search.matches.items.len == 0) {
                search.message = search.messages.pager_not_found;
            } else search.confirming = true;
            return .none;
        },
    };
    const line = if (search.on_replacement) &search.replacement else &search.query;
    if (!line.handleKey(key) or search.on_replacement) return .none;
    return search.typed(host, from);
}

/// Whether `key` is ctrl+v typed into the bar, for the host's update to answer with
/// `tui.Cmd.paste` (the terminal let the key through instead of pasting).
pub fn wantsPaste(search: *const Search, key: tui.input.Key) bool {
    return search.open and !search.confirming and key.matches("ctrl+v") and
        search.keys.match(key) == null;
}

/// Inserts a paste into the line with the keys; asking whether to replace, nothing.
pub fn paste(search: *Search, text: []const u8, host: anytype, from: Position) Event {
    if (search.confirming) return .none;
    defer search.fitQuery();
    if (search.on_replacement) {
        search.replacement.insert(text) catch {};
        return .none;
    }
    search.query.insert(text) catch {};
    return search.typed(host, from);
}

/// After the query changed: with `incremental`, finds it again and goes to the first
/// match from `from`.
fn typed(search: *Search, host: anytype, from: Position) Event {
    if (!search.incremental) return .none;
    search.find(host);
    if (search.query.value().len == 0) return .none;
    return search.go(.forward, from);
}

/// Adds `query` to the end of the history, unless it is empty or the last entry already.
fn remember(search: *Search, query: []const u8) Allocator.Error!void {
    search.history_at = null;
    const entries = search.history.items;
    if (query.len == 0) return;
    if (entries.len > 0 and std.mem.eql(u8, entries[entries.len - 1], query)) return;
    try search.history.ensureUnusedCapacity(search.gpa, 1);
    const copy = try search.gpa.dupe(u8, query);
    if (entries.len >= max_history) search.gpa.free(search.history.orderedRemove(0));
    search.history.appendAssumeCapacity(copy);
}

/// Finds every match of the query in `host`'s items (its `searchItems`), none current.
/// Says why in `message` when it cannot.
pub fn find(search: *Search, host: anytype) void {
    search.matches.clearRetainingCapacity();
    search.current = null;
    search.compile() catch return search.outOfMemory();
    if (search.compiled == null) return;
    var items: Items = .{ .search = search };
    host.searchItems(&items) catch return search.outOfMemory();
}

/// Matches item `item`, after every item already searched, as a log adds a line.
pub fn addItem(search: *Search, item: usize, text: []const u8) void {
    search.collect(item, text) catch search.outOfMemory();
}

fn outOfMemory(search: *Search) void {
    search.matches.clearRetainingCapacity();
    search.current = null;
    search.message = search.messages.pager_out_of_memory;
}

/// What `find` hands a host's `searchItems`: each item's text, in order.
pub const Items = struct {
    search: *Search,
    next: usize = 0,

    /// The next item.
    pub fn add(items: *Items, text: []const u8) Allocator.Error!void {
        try items.search.collect(items.next, text);
        items.next += 1;
    }

    /// The next item, of several parts (a row's cells), matched as one text with two
    /// spaces between them.
    pub fn addParts(items: *Items, parts: []const []const u8) Allocator.Error!void {
        const joined = &items.search.joined;
        joined.clearRetainingCapacity();
        for (parts, 0..) |part, i| {
            if (i > 0) try joined.appendSlice(items.search.gpa, "  ");
            try joined.appendSlice(items.search.gpa, part);
        }
        try items.add(joined.items);
    }
};

fn compile(search: *Search) Allocator.Error!void {
    const gpa = search.gpa;
    if (search.compiled) |*c| c.re.deinit(gpa);
    search.compiled = null;
    const pattern = search.query.value();
    if (pattern.len == 0) return;
    const fold = if (search.regex) !hasCapital(pattern) else !hasUpper(pattern);
    const re = if (!search.regex) try compileQuoted(gpa, pattern) else Regex.compile(
        gpa,
        pattern,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => literal: {
            search.message = search.messages.pager_not_a_pattern;
            break :literal try compileQuoted(gpa, pattern);
        },
    };
    search.compiled = .{ .re = re, .fold = fold };
}

fn collect(search: *Search, item: usize, text: []const u8) Allocator.Error!void {
    const c = search.compiled orelse return;
    const hay = if (c.fold) lowered: {
        search.scratch.clearRetainingCapacity();
        try search.scratch.ensureTotalCapacity(search.gpa, text.len);
        for (text) |byte| search.scratch.appendAssumeCapacity(std.ascii.toLower(byte));
        break :lowered search.scratch.items;
    } else text;
    var from: usize = 0;
    while (from <= hay.len) {
        const found = c.re.searchFrom(hay, from) orelse break;
        if (found.end > found.start) {
            try search.matches.append(search.gpa, .{
                .item = item,
                .start = found.start,
                .end = found.end,
            });
            from = found.end;
        } else from = found.start + 1;
    }
}

/// Whether `pattern` has a capital letter of its own, not one that names an escape
/// (`\D`).
fn hasCapital(pattern: []const u8) bool {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
        } else if (std.ascii.isUpper(pattern[i])) return true;
    }
    return false;
}

fn hasUpper(text: []const u8) bool {
    for (text) |c| if (std.ascii.isUpper(c)) return true;
    return false;
}

/// A regular expression matching `pattern` as typed: every ASCII byte but letters and
/// digits escaped.
fn compileQuoted(gpa: Allocator, pattern: []const u8) Allocator.Error!Regex {
    var quoted: std.ArrayList(u8) = .empty;
    defer quoted.deinit(gpa);
    for (pattern) |c| {
        if (c < 0x80 and !std.ascii.isAlphanumeric(c)) try quoted.append(gpa, '\\');
        try quoted.append(gpa, c);
    }
    return Regex.compile(gpa, quoted.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => unreachable, // every special byte is escaped
    };
}

/// Makes the next (or previous) match current, round from the other end; with none
/// current, the first at or after `from` (or the last before it). Says so in `message`
/// when nothing matches.
pub fn go(search: *Search, direction: Direction, from: Position) Event {
    if (search.query.value().len == 0) return .none;
    const matches = search.matches.items;
    if (matches.len == 0) {
        if (search.message.len == 0) search.message = search.messages.pager_not_found;
        return .none;
    }
    search.current = if (search.current) |at| switch (direction) {
        .forward => (at + 1) % matches.len,
        .backward => (at + matches.len - 1) % matches.len,
    } else first: {
        const below = std.sort.partitionPoint(Match, matches, from, struct {
            fn before(p: Position, m: Match) bool {
                return m.item < p.item or (m.item == p.item and m.start < p.at);
            }
        }.before);
        break :first switch (direction) {
            .forward => below % matches.len,
            .backward => (below + matches.len - 1) % matches.len,
        };
    };
    return .moved;
}

/// The matches in item `item`, and the index of the first in `matches`.
pub fn matchesIn(search: *const Search, item: usize) struct { []const Match, usize } {
    const all = search.matches.items;
    const first = std.sort.partitionPoint(Match, all, item, struct {
        fn before(i: usize, m: Match) bool {
            return m.item < i;
        }
    }.before);
    var end = first;
    while (end < all.len and all[end].item == item) end += 1;
    return .{ all[first..end], first };
}

/// The style of byte `at` of item `item`: the current match's, another match's, or null.
pub fn styleAt(search: *const Search, item: usize, at: usize) ?tui.Style {
    const all = search.matches.items;
    // Matches do not overlap, so their ends are in order too.
    const i = std.sort.partitionPoint(Match, all, Position{ .item = item, .at = at }, struct {
        fn before(p: Position, m: Match) bool {
            return m.item < p.item or (m.item == p.item and m.end <= p.at);
        }
    }.before);
    if (i == all.len or all[i].item != item or all[i].start > at) return null;
    return if (search.current == i) search.styles.current_match else search.styles.match;
}

/// Writes `text`, item `item`'s, in `base`, its matches in the match styles.
pub fn writeText(
    search: *const Search,
    w: *Writer,
    item: usize,
    text: []const u8,
    base: tui.Style,
) Writer.Error!void {
    const in, const first = search.matchesIn(item);
    var at: usize = 0;
    for (in, first..) |m, i| {
        const start = @min(m.start, text.len);
        const end = @min(m.end, text.len);
        try base.paint(w, text[at..start]);
        const style = if (search.current == i) search.styles.current_match else search.styles.match;
        try style.paint(w, text[start..end]);
        at = end;
    }
    try base.paint(w, text[at..]);
}

/// "3/17": the current match of how many, or how many with none current; nothing
/// without matches.
pub fn writeCount(search: *const Search, w: *Writer) Writer.Error!void {
    const total = search.matches.items.len;
    if (total == 0) return;
    var buffer: [48]u8 = undefined;
    const text = if (search.current) |at|
        std.fmt.bufPrint(&buffer, "{d}/{d}", .{ at + 1, total }) catch unreachable
    else
        std.fmt.bufPrint(&buffer, "{d}", .{total}) catch unreachable;
    try search.styles.count.paint(w, text);
}

/// The bar, on one line (two when replacing): the query, the count, and a message, or the
/// question whether to replace every match.
pub fn view(search: *const Search, w: *Writer) Writer.Error!void {
    if (search.confirming) {
        var buffer: [128]u8 = undefined;
        var question: Writer = .fixed(&buffer);
        const count = search.matches.items.len;
        tui.Messages.print(&question, search.messages.search_replace_all, .{count}) catch {};
        return search.styles.message.paintCut(w, question.buffered(), search.columns);
    }
    if (search.columns) |columns| {
        var line: Writer.Allocating = .init(search.gpa);
        defer line.deinit();
        try search.query.view(&line.writer);
        try search.writeSuffix(&line.writer);
        try tui.width.truncate(w, line.written(), columns, "…");
    } else {
        try search.query.view(w);
        try search.writeSuffix(w);
    }
    if (search.replacing) {
        try w.writeByte('\n');
        try search.replacement.view(w);
    }
}

/// The count and the message, after the query.
fn writeSuffix(search: *const Search, w: *Writer) Writer.Error!void {
    if (search.matches.items.len > 0) {
        try w.writeByte(' ');
        try search.writeCount(w);
    }
    if (search.message.len > 0) {
        try w.writeAll("  ");
        try search.styles.message.paint(w, search.message);
    }
}

const testing = std.testing;

/// A host of a few lines, searched by its own update, as a component embeds the bar.
const Lines = struct {
    lines: []const []const u8,
    search: Search,
    top: usize = 0,
    /// The line of the current match, as a host brings it into view.
    shown: ?usize = null,
    replaced: usize = 0,

    pub fn searchItems(host: *const Lines, items: anytype) !void {
        for (host.lines) |line| try items.add(line);
    }

    pub fn update(host: *Lines, msg: tui.Msg) tui.Cmd {
        const key = switch (msg) {
            .key => |key| key,
            .resize => |size| {
                host.search.resize(size.width);
                return .none;
            },
            else => return .none,
        };
        if (!host.search.open) {
            if (key.matches("/")) host.search.openFind();
            if (key.matches("ctrl+r")) host.search.openReplace();
            if (key.matches("n")) host.reveal(host.search.go(.forward, .{ .item = host.top }));
            return .none;
        }
        switch (host.search.handleKey(key, host, .{ .item = host.top })) {
            .replace => host.replaced += 1,
            .replace_all => host.replaced += host.search.matches.items.len,
            else => |event| host.reveal(event),
        }
        return .none;
    }

    fn reveal(host: *Lines, event: Event) void {
        if (event == .moved) host.shown = host.search.currentMatch().?.item;
    }

    pub fn view(host: *const Lines, w: *Writer) Writer.Error!void {
        for (host.lines, 0..) |line, i| {
            try host.search.writeText(w, i, line, .{});
            try w.writeByte('\n');
        }
        if (host.search.open) try host.search.view(w);
    }
};

const Driver = tui.testing.Driver(Lines);

fn startLines(d: *Driver, lines: []const []const u8) !void {
    d.* = try .init(testing.allocator, .{
        .lines = lines,
        .search = .init(testing.allocator),
    }, .{});
}

fn finish(d: *Driver) void {
    d.model().search.deinit();
    d.deinit();
}

const plain_styles: Styles = .{
    .match = .{ .bold = true },
    .current_match = .{ .reverse = true },
    .count = .{},
    .message = .{},
};

test "incremental matches, the count, and round from either end" {
    var d: Driver = undefined;
    try startLines(&d, &.{ "alpha beta", "gamma", "Beta max" });
    defer finish(&d);
    d.model().search.styles = plain_styles;
    d.model().search.query.styles = .{ .prompt = .{}, .cursor = .{} };
    d.model().top = 1; // the first match from the second line down
    try d.press("/");
    try d.typeText("bet");
    // Smart case: lowercase matches "Beta" as well; the first from line 1 is current.
    try d.expectFrame("alpha beta\ngamma\nBeta max\n/bet  2/2");
    try testing.expectEqual(2, d.model().shown);
    try expectBytes(&d, "\x1b[7mBet\x1b[0ma max");
    try expectBytes(&d, "alpha \x1b[1mbet\x1b[0ma");
    try d.press("ctrl+n");
    try d.expectFrameContains("1/2");
    try d.press("ctrl+p");
    try d.expectFrameContains("2/2");
    // A capital letter makes it exact.
    try d.typeText("A");
    try testing.expectEqual(0, d.model().search.matches.items.len);
    try d.expectFrameContains("Pattern not found");
    try d.press("esc");
    try testing.expect(!d.model().search.open);
    try testing.expectEqual(0, d.model().search.matches.items.len);
}

fn expectBytes(d: *Driver, bytes: []const u8) !void {
    if (std.mem.indexOf(u8, d.frameBytes(), bytes) == null) {
        std.debug.print("not in the frame: {f}\nframe: {f}\n", .{
            std.ascii.hexEscape(bytes, .lower),
            std.ascii.hexEscape(d.frameBytes(), .lower),
        });
        return error.TestExpectedEqual;
    }
}

test "enter closes the bar on the match; history, regex off, and a pattern that is none" {
    var d: Driver = undefined;
    try startLines(&d, &.{ "a.c", "abc", "a(c" });
    defer finish(&d);
    const search = &d.model().search;
    try d.press("/");
    try d.typeText("a.c");
    try testing.expectEqual(3, search.matches.items.len); // a regular expression
    try d.press("alt+r");
    try testing.expectEqual(1, search.matches.items.len); // as typed
    try d.press("alt+r");
    try d.press("enter");
    try testing.expect(!search.open);
    try testing.expect(search.active());
    try testing.expectEqual(0, d.model().shown);
    try d.press("n");
    try testing.expectEqual(1, d.model().shown);
    // Not a regular expression: searched for as typed, and said so.
    try d.press("/");
    try d.typeText("a(");
    try testing.expectEqual(1, search.matches.items.len);
    try d.expectFrameContains("Not a regular expression");
    try d.press("enter");
    // Up recalls the queries, the latest first; down comes back to an empty one.
    try d.press("/");
    try d.press("up");
    try testing.expectEqualStrings("a(", search.query.value());
    try d.press("up");
    try testing.expectEqualStrings("a.c", search.query.value());
    try d.press("up");
    try testing.expectEqualStrings("a.c", search.query.value());
    try d.press("down");
    try d.press("down");
    try testing.expectEqualStrings("", search.query.value());
    const state = search.saveState();
    try testing.expectEqual(2, state.history.len);
    var other: Search = .init(testing.allocator);
    defer other.deinit();
    try other.restoreState(state);
    try testing.expectEqualStrings("a(", other.history.items[1]);
}

test "replacing: tab to the replacement, enter for one, alt+a for all after a y" {
    var d: Driver = undefined;
    try startLines(&d, &.{ "one two", "two two" });
    defer finish(&d);
    const search = &d.model().search;
    try d.press("ctrl+r");
    try d.typeText("two");
    try d.press("tab");
    try d.typeText("2");
    try testing.expectEqualStrings("2", search.replacement.value());
    try testing.expectEqualStrings("two", search.query.value());
    try d.press("enter");
    try testing.expectEqual(1, d.model().replaced);
    try d.press("alt+a");
    try d.expectFrameContains("Replace 3 matches? (y/n)");
    try d.press("n");
    try testing.expectEqual(1, d.model().replaced);
    try d.press("alt+a");
    try d.press("y");
    try testing.expectEqual(4, d.model().replaced);
}

test "the bar keeps to its columns: the query scrolls, then the message is cut" {
    var d: Driver = undefined;
    try startLines(&d, &.{"one two"});
    defer finish(&d);
    const search = &d.model().search;
    search.styles = plain_styles;
    search.query.styles = .{ .prompt = .{}, .cursor = .{} };
    search.replacement.styles = search.query.styles;
    try d.resize(.{ .width = 16, .height = 4 });
    try d.press("ctrl+r");
    try d.typeText("one t[w]");
    try d.expectFrame("one two\n/one t[w]  1/1\n→ ");
    try d.typeText("o and more");
    try d.expectFrame("one two\n/d more   Patte…\n→ ");
    try d.press("tab");
    try d.typeText("a long replacement");
    try d.expectFrame("one two\n/[w]o and more\n→ g replacement ");
}

test "the words come from messages" {
    var search: Search = .init(testing.allocator);
    defer search.deinit();
    search.useMessages(&tui.messages.german);
    search.openFind();
    try testing.expectEqual(Event.none, search.go(.forward, .{}));
    try search.query.setValue("x");
    try testing.expectEqual(Event.none, search.go(.forward, .{}));
    try testing.expectEqualStrings("Nicht gefunden", search.message);
}

test styleAt {
    const Two = struct {
        pub fn searchItems(_: *const @This(), items: anytype) !void {
            try items.add("abab");
            try items.add("b");
        }
    };
    var search: Search = .init(testing.allocator);
    defer search.deinit();
    search.styles = plain_styles;
    try search.query.setValue("b");
    search.find(&Two{});
    _ = search.go(.forward, .{ .at = 2 });
    try testing.expectEqual(null, search.styleAt(0, 0));
    try testing.expectEqual(plain_styles.match, search.styleAt(0, 1).?);
    try testing.expectEqual(null, search.styleAt(0, 2));
    try testing.expectEqual(plain_styles.current_match, search.styleAt(0, 3).?);
    try testing.expectEqual(plain_styles.match, search.styleAt(1, 0).?);
    try testing.expectEqual(null, search.styleAt(2, 0));
}
