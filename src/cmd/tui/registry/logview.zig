//! A log to watch: lines appended as they come (from `tui.sources.follow` or `process`),
//! each colored by its level, narrowed by a typed filter or a lowest level, following the
//! tail until scrolled away from it, and at most `max_lines` kept.
//!
//! ```zig
//! var log: LogView = .init(gpa);
//! defer log.deinit();
//! // in the model's update, for each line a stream sends (allocated with `gpa`):
//! .line => |line| log.append(line), // takes it
//! // in its view:
//! try log.view(w);
//! ```
//!
//! Levels (`detect`) are read from common formats: `level=warn` (logfmt, also `lvl=`), JSON's
//! `"level":"warn"` (also `"lvl"` and `"severity"`), `[WARN]`, and a line starting with the
//! level's name (`ERROR: ...`), in any case; `warning`, `err`, `critical`, and `panic` count
//! as their levels.
//!
//! Keys (`keys`): up/down (k/j), pgup/pgdown, home/end (g/G) scroll, end and G also
//! following the tail again; f follows or stops; left/right (h/l) scroll sideways; / types
//! a filter (enter keeps it, esc clears it), which keeps the lines containing it, ignoring
//! ASCII case (`fuzzy` matches as `filter` does); v raises the lowest level shown, V lowers
//! it; ctrl+f searches the lines shown (`search`: smart case, regular expressions, enter
//! goes to the first match from the top of the screen), n and N go between the matches,
//! highlighted, and esc forgets them; q or esc quits. The wheel scrolls. The last row is a
//! status line: the lines shown of those kept, the lowest level, whether the view follows,
//! and the current match of how many.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Filter = @import("filter.zig");
const Input = @import("input.zig");
const Search = @import("search.zig");

const LogView = @This();

gpa: Allocator,
lines: std.ArrayList(Entry) = .empty,
/// The lines shown, by index into `lines`, oldest first.
shown: std.ArrayList(usize) = .empty,
/// The most lines kept; the oldest go first.
max_lines: usize = 10_000,
/// The first row shown, among the lines shown.
offset: usize = 0,
x_offset: usize = 0,
/// Keep the newest line in view as lines come.
follow: bool = true,
/// The lowest level shown; lines without one always show.
min_level: Level = .trace,
/// Match the filter as `filter` does instead of by containing it.
fuzzy: bool = false,
/// The filter, and whether keys type into it.
query: Input,
typing: bool = false,
/// The search through the lines shown: items are indexes into `shown`.
search: Search,
/// Rows of log; null fits the terminal less the status line.
height: ?usize = null,
screen: tui.Size = .{ .width = 80, .height = 24 },
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},
messages: *const tui.Messages = &.english,

pub const Entry = struct { text: []u8, level: Level };

pub const Level = enum { trace, debug, info, warn, @"error", fatal, none };

pub const Action = enum {
    up,
    down,
    page_up,
    page_down,
    top,
    bottom,
    left,
    right,
    toggle_follow,
    filter,
    find,
    next_match,
    previous_match,
    raise_level,
    lower_level,
    quit,
};

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{ "up", "k" }, .action = .up, .help = "up" },
    .{ .keys = &.{ "down", "j" }, .action = .down, .help = "down" },
    .{ .keys = &.{"pgup"}, .action = .page_up },
    .{ .keys = &.{ "pgdown", "space" }, .action = .page_down },
    .{ .keys = &.{ "home", "g" }, .action = .top },
    .{ .keys = &.{ "end", "G" }, .action = .bottom, .help = "tail" },
    .{ .keys = &.{ "left", "h" }, .action = .left },
    .{ .keys = &.{ "right", "l" }, .action = .right },
    .{ .keys = &.{"f"}, .action = .toggle_follow, .help = "follow" },
    .{ .keys = &.{"/"}, .action = .filter, .help = "filter" },
    .{ .keys = &.{"ctrl+f"}, .action = .find, .help = "find" },
    .{ .keys = &.{"n"}, .action = .next_match, .help = "match", .label = "n/N" },
    .{ .keys = &.{"N"}, .action = .previous_match },
    .{ .keys = &.{"v"}, .action = .raise_level, .help = "level", .label = "v/V" },
    .{ .keys = &.{"V"}, .action = .lower_level },
    .{ .keys = &.{ "q", "esc" }, .action = .quit, .help = "quit" },
} };

pub const Styles = struct {
    trace: tui.Style = tui.Theme.default.muted,
    debug: tui.Style = tui.Theme.default.subtle,
    info: tui.Style = tui.Theme.default.text,
    warn: tui.Style = tui.Theme.default.warning,
    /// Errors bold as well, so they show under `NO_COLOR`.
    @"error": tui.Style = tui.Theme.bolded(tui.Theme.default.@"error"),
    fatal: tui.Style = reversed(tui.Theme.default.@"error"),
    status: tui.Style = tui.Theme.default.muted,

    /// Trace `muted`, debug `subtle`, info `text`, warnings `warning`, errors `error` in
    /// bold, fatal ones reversed; the status line `muted`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .trace = theme.muted,
            .debug = theme.subtle,
            .info = theme.text,
            .warn = theme.warning,
            .@"error" = tui.Theme.bolded(theme.@"error"),
            .fatal = reversed(theme.@"error"),
            .status = theme.muted,
        };
    }

    fn reversed(style: tui.Style) tui.Style {
        var with = style;
        with.reverse = true;
        return with;
    }

    fn of(styles: Styles, level: Level) tui.Style {
        return switch (level) {
            .none => styles.info,
            inline else => |l| @field(styles, @tagName(l)),
        };
    }
};

/// An empty log. Free with `deinit`.
pub fn init(gpa: Allocator) LogView {
    return .{
        .gpa = gpa,
        .query = .{
            .gpa = gpa,
            .prompt = "/",
            .placeholder = tui.Messages.english.filter_placeholder,
        },
        .search = .init(gpa),
    };
}

/// Frees the lines kept and the filter.
pub fn deinit(log: *LogView) void {
    for (log.lines.items) |entry| log.gpa.free(entry.text);
    log.lines.deinit(log.gpa);
    log.shown.deinit(log.gpa);
    log.query.deinit();
    log.search.deinit();
    log.* = undefined;
}

/// Takes its styles, and the filter's, from `theme`.
pub fn useTheme(log: *LogView, theme: tui.Theme) void {
    log.styles = .fromTheme(theme);
    log.query.useTheme(theme);
    log.search.useTheme(theme);
}

/// Takes its words from `messages`.
pub fn useMessages(log: *LogView, messages: *const tui.Messages) void {
    log.messages = messages;
    log.query.useMessages(messages);
    log.query.placeholder = messages.filter_placeholder;
    log.search.useMessages(messages);
}

/// Adds `line`, allocated with `gpa`, which the log then owns (and frees when it drops it,
/// or on failure). Past `max_lines`, the oldest lines go.
pub fn append(log: *LogView, line: []u8) void {
    log.lines.append(log.gpa, .{ .text = line, .level = detect(line) }) catch {
        log.gpa.free(line);
        return;
    };
    if (log.lines.items.len > log.max_lines) {
        // A tenth at a time, so dropping is not a copy per line.
        const drop = log.lines.items.len - log.max_lines + log.max_lines / 10;
        for (log.lines.items[0..drop]) |entry| log.gpa.free(entry.text);
        log.lines.replaceRangeAssumeCapacity(0, drop, &.{});
        log.refilter();
        return;
    }
    const index = log.lines.items.len - 1;
    if (log.matches(log.lines.items[index])) {
        log.shown.append(log.gpa, index) catch {};
        log.search.addItem(log.shown.items.len - 1, line);
    }
    if (log.follow) log.offset = log.maxOffset();
}

/// Adds a copy of `line`.
pub fn appendCopy(log: *LogView, line: []const u8) Allocator.Error!void {
    log.append(try log.gpa.dupe(u8, line));
}

/// The level `line` names, or `none`.
pub fn detect(line: []const u8) Level {
    const prefixes = [_][]const u8{
        "level=",          "lvl=",             "\"level\":\"", "\"level\": \"", "\"lvl\":\"",
        "\"severity\":\"", "\"severity\": \"", "[",
    };
    for (prefixes) |prefix| {
        var at: usize = 0;
        while (std.ascii.findIgnoreCasePos(line, at, prefix)) |found| {
            at = found + 1;
            const rest = line[found + prefix.len ..];
            const word = rest[0 .. std.mem.indexOfNone(u8, rest, letters) orelse rest.len];
            if (levelNamed(word)) |level| return level;
        }
    }
    const first = line[0 .. std.mem.indexOfNone(u8, line, letters) orelse line.len];
    return levelNamed(first) orelse .none;
}

const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";

fn levelNamed(word: []const u8) ?Level {
    const names = [_]struct { []const u8, Level }{
        .{ "trace", .trace },  .{ "debug", .debug },  .{ "info", .info },
        .{ "warn", .warn },    .{ "warning", .warn }, .{ "error", .@"error" },
        .{ "err", .@"error" }, .{ "fatal", .fatal },  .{ "critical", .fatal },
        .{ "panic", .fatal },
    };
    for (names) |entry| if (std.ascii.eqlIgnoreCase(entry[0], word)) return entry[1];
    return null;
}

fn matches(log: *const LogView, entry: Entry) bool {
    if (entry.level != .none and @backingInt(entry.level) < @backingInt(log.min_level)) {
        return false;
    }
    const pattern = log.query.value();
    if (pattern.len == 0) return true;
    if (log.fuzzy) return Filter.score(pattern, entry.text, null) != null;
    return std.ascii.findIgnoreCase(entry.text, pattern) != null;
}

/// Finds the lines shown again, after the filter or the level changed.
pub fn refilter(log: *LogView) void {
    log.shown.clearRetainingCapacity();
    for (log.lines.items, 0..) |entry, i| {
        if (log.matches(entry)) log.shown.append(log.gpa, i) catch break;
    }
    log.search.find(log);
    log.offset = if (log.follow) log.maxOffset() else @min(log.offset, log.maxOffset());
}

/// Rows of log shown.
pub fn rows(log: *const LogView) usize {
    return @max(1, log.height orelse log.screen.height -| 1);
}

fn maxOffset(log: *const LogView) usize {
    return log.shown.items.len -| log.rows();
}

pub fn update(log: *LogView, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| {
            if (log.search.wantsPaste(key)) return .paste;
            if (log.typing) {
                if (key.matches("ctrl+v")) return .paste;
                log.typeQuery(key);
                return .none;
            }
            if (log.search.open) {
                log.reveal(log.search.handleKey(key, log, .{ .item = log.offset }));
                return .none;
            }
            const action = log.keys.match(key) orelse return .none;
            if (action == .quit and key.matches("esc") and log.search.active()) {
                log.search.clear();
                return .none;
            }
            if (action == .quit) return .quit;
            log.apply(action);
        },
        .paste => |text| if (log.typing) {
            log.query.insert(text) catch {};
            log.refilter();
        } else if (log.search.open) {
            log.reveal(log.search.paste(text, log, .{ .item = log.offset }));
        },
        .mouse => |mouse| switch (mouse.button) {
            .wheel_up => log.scrollBy(-3),
            .wheel_down => log.scrollBy(3),
            else => {},
        },
        .resize => |size| {
            log.screen = size;
            log.search.resize(size.width);
            // A column left for the "…" of a status that is cut.
            log.query.resize(size.width -| 1);
            log.scrollBy(0);
        },
        else => {},
    }
    return .none;
}

fn typeQuery(log: *LogView, key: tui.input.Key) void {
    if (key.matches("enter")) {
        log.typing = false;
    } else if (key.matches("esc")) {
        log.typing = false;
        log.query.setValue("") catch {};
        log.refilter();
    } else if (log.query.handleKey(key)) {
        log.refilter();
    }
}

/// Does `action`, as its key would (`quit` does nothing here).
pub fn apply(log: *LogView, action: Action) void {
    const page: isize = @intCast(log.rows());
    switch (action) {
        .up => log.scrollBy(-1),
        .down => log.scrollBy(1),
        .page_up => log.scrollBy(-page),
        .page_down => log.scrollBy(page),
        .top => log.scrollBy(-@as(isize, @intCast(log.offset))),
        .bottom => {
            log.follow = true;
            log.offset = log.maxOffset();
        },
        .left => log.x_offset -|= 8,
        .right => log.x_offset += 8,
        .toggle_follow => {
            log.follow = !log.follow;
            if (log.follow) log.offset = log.maxOffset();
        },
        .filter => log.typing = true,
        .find => log.search.openFind(),
        .next_match => log.reveal(log.search.go(.forward, .{ .item = log.offset })),
        .previous_match => log.reveal(log.search.go(.backward, .{ .item = log.offset })),
        .raise_level, .lower_level => {
            const level: usize = @backingInt(log.min_level);
            const top: usize = @backingInt(Level.fatal);
            const to = if (action == .raise_level) @min(level + 1, top) else level -| 1;
            log.min_level = @fromBackingInt(@intCast(to));
            log.refilter();
        },
        .quit => {},
    }
}

/// Scrolls by `delta` rows; away from the bottom, the view stops following.
pub fn scrollBy(log: *LogView, delta: isize) void {
    const target = @as(isize, @intCast(log.offset)) + delta;
    log.offset = @min(@as(usize, @intCast(@max(0, target))), log.maxOffset());
    log.follow = log.offset == log.maxOffset() and (log.follow or delta > 0);
}

/// The lines shown, searched in order.
pub fn searchItems(log: *const LogView, items: anytype) Allocator.Error!void {
    for (log.shown.items) |i| try items.add(log.lines.items[i].text);
}

/// Scrolls the current match's line to the top when it is off screen.
fn reveal(log: *LogView, event: Search.Event) void {
    if (event != .moved) return;
    const line = log.search.currentMatch().?.item;
    if (line >= log.offset and line < log.offset + log.rows()) return;
    log.scrollBy(@as(isize, @intCast(line)) - @as(isize, @intCast(log.offset)));
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): writes the lines
/// shown, one a line, without colors. Always true.
pub fn askPlainly(log: *LogView, lines: *tui.plain.Lines) !bool {
    for (log.shown.items) |i| try lines.out.print("{s}\n", .{log.lines.items[i].text});
    try lines.out.flush();
    return true;
}

pub fn view(log: *const LogView, w: *Writer) Writer.Error!void {
    const width = @max(1, log.screen.width);
    for (0..log.rows()) |r| {
        if (r > 0) try w.writeByte('\n');
        const i = log.offset + r;
        if (i >= log.shown.items.len) continue;
        const entry = log.lines.items[log.shown.items[i]];
        const style = log.styles.of(entry.level);
        if (log.search.matchesIn(i)[0].len > 0) {
            // shortcut: a line past 4 KiB with its highlights is drawn without them;
            // raise the buffer for longer lines.
            var buffer: [4096]u8 = undefined;
            var lw: Writer = .fixed(&buffer);
            if (log.search.writeText(&lw, i, entry.text, style)) {
                try tui.width.cut(w, lw.buffered(), log.x_offset, log.x_offset + width);
                try w.writeAll(tui.ansi.reset);
                continue;
            } else |_| {}
        }
        try style.writeSgr(w);
        try tui.width.cut(w, entry.text, log.x_offset, log.x_offset + width);
        if (style.hasSgr()) try w.writeAll(tui.ansi.reset);
    }
    try w.writeByte('\n');
    if (log.search.open) return log.search.view(w);
    // One line of the filter and the status, the end cut where both do not fit.
    var line: Writer.Allocating = .init(log.gpa);
    defer line.deinit();
    if (log.typing or log.query.value().len > 0) {
        try log.query.view(&line.writer);
        try line.writer.writeAll("  ");
    }
    var buffer: [128]u8 = undefined;
    var status: Writer = .fixed(&buffer);
    const counts = .{ log.shown.items.len, log.lines.items.len };
    tui.Messages.print(&status, log.messages.lines_of, counts) catch {};
    if (log.min_level != .trace) status.print("  ≥ {t}", .{log.min_level}) catch {};
    if (log.follow) status.print("  {s}", .{log.messages.following}) catch {};
    if (log.search.active()) {
        status.writeAll("  ") catch {};
        log.search.writeCount(&status) catch {};
    }
    try log.styles.status.paint(&line.writer, status.buffered());
    try tui.width.truncate(w, line.written(), width, "…");
}

const testing = std.testing;
const Driver = tui.testing.Driver(LogView);

fn sample(log: *LogView) !void {
    for ([_][]const u8{
        "level=info msg=\"started\"",
        "[DEBUG] cache warm",
        "{\"level\":\"warn\",\"msg\":\"slow request\"}",
        "ERROR: disk full",
        "plain line",
    }) |line| try log.appendCopy(line);
}

test detect {
    try testing.expectEqual(Level.info, detect("ts=1 level=info msg=x"));
    try testing.expectEqual(Level.warn, detect("ts=1 LVL=Warning"));
    try testing.expectEqual(Level.@"error", detect("{\"msg\":\"x\", \"level\": \"error\"}"));
    try testing.expectEqual(Level.fatal, detect("{\"severity\":\"CRITICAL\"}"));
    try testing.expectEqual(Level.debug, detect("12:00 [debug] x"));
    try testing.expectEqual(Level.@"error", detect("ERROR: x"));
    try testing.expectEqual(Level.none, detect("information [x] about errors"));
    try testing.expectEqual(Level.none, detect(""));
}

test "lines come, colored by level, and the view follows the tail" {
    var log: LogView = .init(testing.allocator);
    log.height = 3;
    try sample(&log);
    var d: Driver = try .init(testing.allocator, log, .{});
    defer d.deinit();
    const warning = "{\"level\":\"warn\",\"msg\":\"slow request\"}";
    try d.expectFrame(warning ++ "\nERROR: disk full\nplain line\n" ++
        "5 of 5 lines  following");
    try d.press("k");
    try testing.expect(!d.model().follow);
    try d.model().appendCopy("level=info later");
    try d.send(.{ .focus = true }); // a message, for a frame
    try d.expectFrameContains("ERROR: disk full\n6 of 6 lines");
    try d.press("G");
    try d.expectFrameContains("plain line\nlevel=info later\n6 of 6 lines  following");
    try d.press("q");
    try testing.expect(d.done());
}

test "styles by level" {
    var log: LogView = .init(testing.allocator);
    defer log.deinit();
    log.height = 5;
    log.styles = .{
        .trace = .{},
        .debug = .{ .dim = true },
        .info = .{},
        .warn = .{ .italic = true },
        .@"error" = .{ .bold = true },
        .fatal = .{ .reverse = true },
        .status = .{},
    };
    try sample(&log);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try log.view(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[2m[DEBUG] cache warm") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[1mERROR: disk full") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[3m{\"level\"") != null);
}

test "a typed filter and the lowest level narrow the lines" {
    var log: LogView = .init(testing.allocator);
    log.height = 5;
    try sample(&log);
    var d: Driver = try .init(testing.allocator, log, .{});
    defer d.deinit();
    try d.press("/");
    try d.typeText("DISK");
    try d.expectFrameContains("ERROR: disk full\n\n\n\n\n/DISK");
    try d.expectFrameContains("1 of 5 lines");
    try d.press("esc");
    try testing.expect(!d.model().typing);
    try testing.expectEqual(5, d.model().shown.items.len);
    try d.press("v");
    try d.press("v");
    try d.press("v");
    // Warnings and up, and the line without a level.
    const warning = "{\"level\":\"warn\",\"msg\":\"slow request\"}";
    try d.expectFrameContains(warning ++ "\nERROR: disk full\nplain line");
    try d.expectFrameContains("3 of 5 lines  ≥ warn");
    try d.press("V");
    try testing.expectEqual(Level.info, d.model().min_level);
}

test "a cap on the lines kept" {
    var log: LogView = .init(testing.allocator);
    defer log.deinit();
    log.max_lines = 10;
    for (0..25) |i| {
        var buffer: [16]u8 = undefined;
        try log.appendCopy(try std.fmt.bufPrint(&buffer, "line {d}", .{i}));
    }
    try testing.expect(log.lines.items.len <= 10);
    try testing.expectEqualStrings("line 24", log.lines.items[log.lines.items.len - 1].text);
    try testing.expectEqual(log.lines.items.len, log.shown.items.len);
}

test "asked plainly: the lines shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    var log: LogView = .init(testing.allocator);
    defer log.deinit();
    try sample(&log);
    log.min_level = .@"error";
    log.refilter();
    try testing.expect(try log.askPlainly(&lines));
    try testing.expectEqualStrings("ERROR: disk full\nplain line\n", out.written());
}

test "the words come from messages" {
    var d: Driver = try .init(testing.allocator, .init(testing.allocator), .{
        .program = .{ .messages = &tui.messages.german },
    });
    defer d.deinit();
    try d.expectFrameContains("0 von 0 Zeilen  folgt");
}

test "ctrl+f finds in the lines shown; n and N go between the matches; esc forgets them" {
    var log: LogView = .init(testing.allocator);
    log.height = 2;
    log.search.styles = .{ .match = .{ .bold = true }, .current_match = .{ .reverse = true } };
    log.styles.info = .{};
    try sample(&log);
    var d: Driver = try .init(testing.allocator, log, .{});
    defer d.deinit();
    try d.press("g"); // the top, so a match below is off screen
    try d.press("ctrl+f");
    try d.typeText("e");
    try d.expectFrameContains("/e  1/");
    try d.press("enter");
    try testing.expect(!d.model().search.open);
    // The filter narrows what is searched; the search does not narrow the lines.
    try testing.expectEqual(5, d.model().shown.items.len);
    try d.press("ctrl+f");
    try d.typeText("disk");
    try d.press("enter");
    try testing.expectEqual(3, d.model().offset); // "ERROR: disk full" brought into view
    try d.expectFrameContains("5 of 5 lines  following  1/1"); // at the bottom again
    try expectBytes(&d, "ERROR: \x1b[0m\x1b[7mdisk\x1b[0m");
    try d.press("n"); // round to the only match
    try testing.expectEqual(0, d.model().search.current);
    try d.model().appendCopy("disk again");
    try testing.expectEqual(2, d.model().search.matches.items.len);
    try d.press("esc"); // forgets the search
    try testing.expect(!d.done());
    try testing.expectEqual(0, d.model().search.matches.items.len);
    try d.press("esc");
    try testing.expect(d.done());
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
