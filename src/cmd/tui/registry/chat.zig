//! A conversation: messages of a user, an assistant, and the system, as Markdown or plain
//! text, over a box to write the next one in. A message may arrive in pieces: it is drawn as
//! it grows, and the view follows it until scrolled away. Where messages come from is the
//! program's matter: it is handed what the user sends, and adds what comes back.
//!
//! ```zig
//! var chat: Chat = .init(gpa);
//! defer chat.deinit();
//! // in the model's update:
//! const cmd = chat.update(msg);
//! if (chat.takeSent()) |text| {
//!     m.answer = try chat.begin(.assistant, .markdown); // a message still being written
//!     m.ask(text);
//! }
//! // for each piece a stream sends (`tui.sources`), and at its end:
//! .piece => |piece| try chat.append(m.answer, piece),
//! .end => chat.finish(m.answer),
//! ```
//!
//! Keys (`keys`), in the box: those of `textarea`, but enter sends and alt+enter (shift+enter
//! where the terminal tells it apart, ctrl+j) starts a new line; pgup/pgdown scroll; tab or
//! esc goes to the messages; ctrl+d quits when nothing is typed. In the messages: up/down
//! (k/j), pgup/pgdown, space, home/end (g/G) scroll, end and G also following again; p and n
//! choose the message before or after; y copies the chosen one as it was written
//! (`tui.Cmd.clipboard`); tab or esc goes back to the box; q quits. The wheel scrolls, and a
//! click chooses a message or goes to the box.
//!
//! Only the messages on the screen are laid out, when they first come into view, so a long
//! history costs no more to draw than a short one. Of those further than `near` messages from
//! the screen only the height is kept, so its memory is the text's. A message is laid out as
//! it grows without doing again what is finished (`tui.term.markdown.Stream`).

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Textarea = @import("textarea.zig");

const Chat = @This();

gpa: Allocator,
messages: std.ArrayList(Entry) = .empty,
/// The box the next message is written in.
input: Textarea,
/// The most rows of it shown; never more than half the screen.
input_rows: usize = 5,
/// How what the user sends is shown.
sent_format: Format = .plain,
focus: Focus = .input,
/// The first row shown: a message, and a row of it.
top: Place = .{},
/// Keep the end in view as messages grow and come.
follow: bool = true,
/// There are rows below those shown.
below: bool = false,
/// The message `y` copies, highlighted while the messages have the focus.
chosen: usize = 0,
/// What the user sent and `takeSent` has not given yet.
sent: ?usize = null,
/// Markdown's style and links; the width and the margin are the chat's own.
markdown: tui.term.markdown.Options = .{},
/// Columns text is wrapped to at most, however wide the terminal (readable lines).
max_width: usize = 120,
/// Messages before and after those on the screen that stay laid out.
near: usize = 16,
/// The messages laid out.
laid: std.ArrayList(usize) = .empty,
screen: tui.Size = .{ .width = 80, .height = 24 },
/// The messages' zone, part `i` being message `i`, and the box's; give two chats in one
/// view two.
zone: u32 = tui.zone.id("chat"),
input_zone: u32 = tui.zone.id("chat input"),
keys: tui.Keymap(Action) = default_keys,
styles: Styles = .{},
words: *const tui.Messages = &.english,

pub const Role = enum { user, assistant, system };
pub const Format = enum { markdown, plain };
pub const Focus = enum { input, messages };
pub const Place = struct { message: usize = 0, row: usize = 0 };

pub const Entry = struct {
    role: Role,
    format: Format,
    /// As it was written; what copying gives.
    text: std.ArrayList(u8) = .empty,
    /// No more of it comes.
    finished: bool = false,
    /// The columns it is laid out for; 0 before the first time.
    width: usize = 0,
    /// It changed since.
    stale: bool = true,
    /// The rows of its text then, known also once the layout is dropped.
    rows: usize = 0,
    /// It is laid out: `body` is its rows.
    laid: bool = false,
    /// The bytes of `text` the layout has taken in: all of it into `stream`, or, for plain
    /// text, whole lines, which are the first `kept` bytes of `wrapped`.
    read: usize = 0,
    kept: usize = 0,
    wrapped: std.ArrayList(u8) = .empty,
    /// On its own: its options alone take 16 KiB.
    stream: ?*tui.term.markdown.Stream = null,

    fn deinit(m: *Entry, gpa: Allocator) void {
        m.text.deinit(gpa);
        m.drop(gpa);
    }

    /// Frees the layout.
    fn drop(m: *Entry, gpa: Allocator) void {
        m.wrapped.clearAndFree(gpa);
        if (m.stream) |stream| {
            stream.deinit();
            gpa.destroy(stream);
        }
        m.stream = null;
        m.read = 0;
        m.kept = 0;
        m.laid = false;
    }

    /// The rows laid out; "…" while there is nothing of it yet.
    fn body(m: *const Entry) []const u8 {
        const laid = if (m.stream) |stream| stream.out.items else m.wrapped.items;
        const text = std.mem.trim(u8, laid, "\n");
        return if (text.len == 0 and !m.finished) "…" else text;
    }
};

pub const Action = enum {
    send,
    newline,
    switch_focus,
    up,
    down,
    page_up,
    page_down,
    top,
    bottom,
    previous,
    next,
    copy,
    quit,
};

pub const default_keys: tui.Keymap(Action) = .{ .bindings = &.{
    .{ .keys = &.{"enter"}, .action = .send, .help = "send" },
    .{ .keys = &.{ "alt+enter", "shift+enter" }, .action = .newline, .help = "new line" },
    .{ .keys = &.{ "tab", "esc" }, .action = .switch_focus, .help = "messages" },
    .{ .keys = &.{ "up", "k" }, .action = .up },
    .{ .keys = &.{ "down", "j" }, .action = .down },
    .{ .keys = &.{"pgup"}, .action = .page_up },
    .{ .keys = &.{ "pgdown", "space" }, .action = .page_down },
    .{ .keys = &.{ "home", "g" }, .action = .top },
    .{ .keys = &.{ "end", "G" }, .action = .bottom },
    .{ .keys = &.{"p"}, .action = .previous, .help = "message", .label = "p/n" },
    .{ .keys = &.{"n"}, .action = .next },
    .{ .keys = &.{"y"}, .action = .copy, .help = "copy" },
    .{ .keys = &.{ "q", "ctrl+d" }, .action = .quit, .help = "quit" },
} };

pub const Styles = struct {
    user: tui.Style = tui.Theme.default.selected,
    assistant: tui.Style = tui.Theme.default.title,
    system: tui.Style = tui.Theme.default.muted,
    text: tui.Style = tui.Theme.default.text,
    /// The line between the messages and the box.
    rule: tui.Style = tui.Theme.default.border,

    /// The user's name `selected`, the assistant's `title`, the system's `muted`; plain text
    /// `text`, the line `border`.
    pub fn fromTheme(theme: tui.Theme) Styles {
        return .{
            .user = theme.selected,
            .assistant = theme.title,
            .system = theme.muted,
            .text = theme.text,
            .rule = theme.border,
        };
    }
};

/// A chat without messages. Free with `deinit`.
pub fn init(gpa: Allocator) Chat {
    return .{
        .gpa = gpa,
        .input = .{ .gpa = gpa, .placeholder = tui.Messages.english.chat_placeholder },
    };
}

pub fn deinit(chat: *Chat) void {
    for (chat.messages.items) |*m| m.deinit(chat.gpa);
    chat.messages.deinit(chat.gpa);
    chat.laid.deinit(chat.gpa);
    chat.input.deinit();
    chat.* = undefined;
}

/// Takes its styles, and the box's, from `theme`. Markdown keeps `markdown.style`.
pub fn useTheme(chat: *Chat, theme: tui.Theme) void {
    chat.styles = .fromTheme(theme);
    chat.input.useTheme(theme);
}

/// Takes its words from `messages`.
pub fn useMessages(chat: *Chat, messages: *const tui.Messages) void {
    chat.words = messages;
    chat.input.useMessages(messages);
    chat.input.placeholder = messages.chat_placeholder;
}

/// Adds a whole message.
// shortcut: the text of every message is kept; let the program take back the oldest when
// chats outgrow the memory.
pub fn add(chat: *Chat, role: Role, format: Format, text: []const u8) Allocator.Error!void {
    var m: Entry = .{ .role = role, .format = format, .finished = true };
    errdefer m.deinit(chat.gpa);
    try m.text.appendSlice(chat.gpa, text);
    try chat.messages.append(chat.gpa, m);
    chat.sync();
}

/// Adds a message that is still being written, and returns its index, for `append` and
/// `finish`. Others may come after it meanwhile.
pub fn begin(chat: *Chat, role: Role, format: Format) Allocator.Error!usize {
    try chat.messages.append(chat.gpa, .{ .role = role, .format = format });
    chat.sync();
    return chat.messages.items.len - 1;
}

/// Adds `piece`, which may end anywhere, to message `index`. Not after `finish`.
pub fn append(chat: *Chat, index: usize, piece: []const u8) Allocator.Error!void {
    const m = &chat.messages.items[index];
    std.debug.assert(!m.finished);
    try m.text.appendSlice(chat.gpa, piece);
    m.stale = true;
    chat.sync();
}

/// Ends message `index`.
pub fn finish(chat: *Chat, index: usize) void {
    const m = &chat.messages.items[index];
    m.finished = true;
    m.stale = true;
    chat.sync();
}

/// The message the user has just sent, once: call it after every `update`. It is among the
/// messages already; the text stays valid as long as the chat.
pub fn takeSent(chat: *Chat) ?[]const u8 {
    const index = chat.sent orelse return null;
    chat.sent = null;
    return chat.messages.items[index].text.items;
}

pub fn update(chat: *Chat, msg: tui.Msg) tui.Cmd {
    switch (msg) {
        .key => |key| return chat.press(key),
        .paste => |text| {
            chat.setFocus(.input);
            chat.input.insert(text) catch {};
            chat.sync();
        },
        .mouse => |mouse| switch (mouse.button) {
            .wheel_up => chat.scrollBy(-3),
            .wheel_down => chat.scrollBy(3),
            .left => if (mouse.action == .press) {
                if (mouse.inZone(chat.zone)) |hit| {
                    if (hit.index >= chat.messages.items.len) return .none;
                    chat.chosen = hit.index;
                    chat.setFocus(.messages);
                } else if (mouse.inZone(chat.input_zone) != null) chat.setFocus(.input);
            },
            else => {},
        },
        .resize => |size| {
            chat.screen = size;
            _ = chat.input.update(.{ .resize = .{
                .width = size.width,
                .height = @max(1, @min(chat.input_rows, size.height / 2)),
            } });
            chat.sync();
        },
        else => {},
    }
    return .none;
}

fn press(chat: *Chat, key: tui.input.Key) tui.Cmd {
    const action = chat.keys.match(key);
    if (chat.focus == .messages) {
        const a = action orelse return .none;
        if (a == .quit) return .quit;
        if (a == .copy and chat.messages.items.len > 0) return .clipboard;
        chat.apply(a);
        return .none;
    }
    // What types is typed, whatever it is bound to in the messages.
    if (key.printable() == null) if (action) |a| switch (a) {
        .quit => if (chat.input.value().len == 0) return .quit,
        .send, .newline, .switch_focus, .page_up, .page_down => {
            chat.apply(a);
            return .none;
        },
        else => {},
    };
    if (key.matches("ctrl+v")) return .paste;
    if (chat.input.handleKey(key)) chat.sync();
    return .none;
}

/// Does `action`, as its key would (`copy` and `quit`, which are commands, do nothing here).
pub fn apply(chat: *Chat, action: Action) void {
    const page: isize = @intCast(chat.height());
    switch (action) {
        .send => if (chat.focus == .input) chat.send(),
        .newline => {
            chat.input.insert("\n") catch {};
            chat.sync();
        },
        .switch_focus => switch (chat.focus) {
            .messages => chat.setFocus(.input),
            .input => {
                chat.chosen = chat.messages.items.len -| 1;
                chat.setFocus(.messages);
            },
        },
        .up => chat.scrollBy(-1),
        .down => chat.scrollBy(1),
        .page_up => chat.scrollBy(-page),
        .page_down => chat.scrollBy(page),
        .top => {
            chat.top = .{};
            chat.scrollBy(0);
        },
        .bottom => {
            chat.follow = true;
            chat.sync();
        },
        .previous => chat.choose(chat.chosen -| 1),
        .next => chat.choose(chat.chosen + 1),
        .copy, .quit => {},
    }
}

pub fn setFocus(chat: *Chat, focus: Focus) void {
    chat.focus = focus;
    chat.input.focused = focus == .input;
}

/// Adds what is typed as the user's message, for `takeSent`, and shows it.
fn send(chat: *Chat) void {
    const text = std.mem.trim(u8, chat.input.value(), " \n");
    if (text.len == 0) return;
    chat.add(.user, chat.sent_format, text) catch return;
    chat.sent = chat.messages.items.len - 1;
    chat.input.setValue("") catch {};
    chat.follow = true;
    chat.sync();
}

/// Chooses message `index`, or the last, and scrolls to its start when that is not shown.
fn choose(chat: *Chat, index: usize) void {
    if (chat.messages.items.len == 0) return;
    chat.chosen = @min(index, chat.messages.items.len - 1);
    const start: Place = .{ .message = chat.chosen };
    const above = start.message < chat.top.message or
        (start.message == chat.top.message and chat.top.row > 0);
    if (!above and chat.rowsUntil(chat.top, start.message) < chat.height()) return;
    chat.top = start;
    chat.scrollBy(0);
}

/// What `Cmd.clipboard` copies: the chosen message, as it was written.
pub fn clipboard(chat: *const Chat, w: *Writer) !void {
    if (chat.chosen < chat.messages.items.len) {
        try w.writeAll(chat.messages.items[chat.chosen].text.items);
    }
}

/// The rows of the box shown.
fn inputHeight(chat: *const Chat) usize {
    var rows = chat.input.viewRows();
    var count: usize = 0;
    while (rows.next()) |_| count += 1;
    const limit = @max(1, @min(chat.input_rows, chat.screen.height / 2));
    return @max(1, @min(count -| chat.input.offset, limit));
}

/// The rows of messages shown: what the box and the line over it leave.
pub fn height(chat: *const Chat) usize {
    return @max(1, chat.screen.height -| (chat.inputHeight() + 1));
}

/// Scrolls by `delta` rows; away from the end, the view stops following.
pub fn scrollBy(chat: *Chat, delta: isize) void {
    const top = &chat.top;
    var left: usize = @abs(delta);
    if (delta > 0) {
        top.row += left;
        while (top.message + 1 < chat.messages.items.len) {
            const rows = chat.rowsOf(top.message);
            if (top.row < rows) break;
            top.row -= rows;
            top.message += 1;
        }
    } else while (left > top.row) {
        left -= top.row;
        top.row = 0;
        if (top.message == 0) break;
        top.message -= 1;
        top.row = chat.rowsOf(top.message);
    } else top.row -= left;
    const following = chat.follow or delta > 0;
    chat.follow = false;
    chat.sync();
    chat.follow = following and !chat.below;
}

/// Lays out what is shown, after any change, and keeps the view inside the messages.
fn sync(chat: *Chat) void {
    const count = chat.messages.items.len;
    const shown = chat.height();
    if (!chat.follow and count > 0) {
        // The message may have become shorter: resized, or a mark in it completed.
        chat.top.row = @min(chat.top.row, chat.rowsOf(chat.top.message) - 1);
    }
    if (chat.follow or chat.rowsUntil(chat.top, count) < shown) chat.top = chat.end();
    chat.below = chat.rowsUntil(chat.top, count) > shown;

    var left = shown + chat.top.row;
    var past = chat.top.message;
    while (past < count and left > 0) : (past += 1) {
        left -|= chat.rowsOf(past);
        if (!chat.messages.items[past].laid) chat.layout(past) catch {};
    }
    const first = chat.top.message -| chat.near;
    past +|= chat.near;
    var i = chat.laid.items.len;
    while (i > 0) {
        i -= 1;
        const index = chat.laid.items[i];
        const m = &chat.messages.items[index];
        // One still being written stays: laying it out anew for each piece would take longer
        // and longer.
        if (!m.finished or (first <= index and index < past)) continue;
        m.drop(chat.gpa);
        _ = chat.laid.swapRemove(i);
    }
}

/// The place whose rows down to the last fill the view.
fn end(chat: *Chat) Place {
    var need = chat.height();
    var i = chat.messages.items.len;
    while (i > 0) {
        i -= 1;
        const rows = chat.rowsOf(i);
        if (rows >= need) return .{ .message = i, .row = rows - need };
        need -= rows;
    }
    return .{};
}

/// The rows from `from` to message `until`, counted no further than one past the view.
fn rowsUntil(chat: *Chat, from: Place, until: usize) usize {
    const limit = chat.height();
    var rows: usize = 0;
    var i = from.message;
    while (i < until and rows <= limit) : (i += 1) {
        rows += chat.rowsOf(i) - if (i == from.message) from.row else 0;
    }
    return rows;
}

/// The rows of message `i`, laid out when they are not known: its name, its text, and a
/// blank one before the next message.
fn rowsOf(chat: *Chat, i: usize) usize {
    const m = &chat.messages.items[i];
    // Without memory for it, what was laid out before is shown.
    if (m.stale or m.width != chat.columns()) chat.layout(i) catch {};
    return 1 + m.rows + @intFromBool(i + 1 < chat.messages.items.len);
}

/// The columns messages are wrapped to.
fn columns(chat: *const Chat) usize {
    return @max(1, @min(chat.screen.width, chat.max_width));
}

fn layout(chat: *Chat, i: usize) Allocator.Error!void {
    const m = &chat.messages.items[i];
    const width = chat.columns();
    if (!m.laid) try chat.laid.append(chat.gpa, i);
    m.laid = true;
    m.stale = true; // until it is done
    defer m.rows = rows: {
        const body = m.body();
        break :rows if (body.len == 0) 0 else std.mem.countScalar(u8, body, '\n') + 1;
    };
    switch (m.format) {
        .markdown => {
            var options = chat.markdown;
            options.width = width;
            options.style.margin = 0;
            options.mark_wraps = true;
            const stream = m.stream orelse try chat.gpa.create(tui.term.markdown.Stream);
            if (m.stream == null) {
                stream.* = .init(chat.gpa, options);
                m.stream = stream;
            } else if (m.width != width) stream.setOptions(options);
            m.width = width;
            if (m.read < m.text.items.len) {
                try stream.append(m.text.items[m.read..]);
                m.read = m.text.items.len;
            }
            if (m.finished) stream.finish();
            _ = try stream.render();
        },
        .plain => {
            if (m.width != width) {
                m.read = 0;
                m.kept = 0;
            }
            m.width = width;
            m.wrapped.shrinkRetainingCapacity(m.kept);
            const text = m.text.items;
            if (std.mem.lastIndexOfScalar(u8, text[m.read..], '\n')) |last| {
                const lines = text[m.read..][0 .. last + 1];
                try chat.wrap(&m.wrapped, lines, width);
                m.read += lines.len;
                m.kept = m.wrapped.items.len;
            }
            const rest = text[m.read..];
            const cut = if (m.finished) 0 else tui.width.partialEnd(rest);
            try chat.wrap(&m.wrapped, rest[0 .. rest.len - cut], width);
        },
    }
    m.stale = false;
}

/// Adds `text` to `out`, wrapped, without what is not text: escape sequences and control
/// characters a message carries must not move the cursor or color the rest.
fn wrap(
    chat: *const Chat,
    out: *std.ArrayList(u8),
    text: []const u8,
    width: usize,
) Allocator.Error!void {
    var clean: Writer.Allocating = .init(chat.gpa);
    defer clean.deinit();
    const w = &clean.writer;
    var lines = std.mem.splitScalar(u8, text, '\n');
    // Each line alone: a sequence that does not end takes no other line with it.
    while (lines.next()) |line| {
        tui.ansi.strip(w, line) catch return error.OutOfMemory;
        if (lines.peek() != null) w.writeByte('\n') catch return error.OutOfMemory;
    }
    const tabs = std.mem.replaceOwned(u8, chat.gpa, clean.written(), "\t", "    ") catch
        return error.OutOfMemory;
    defer chat.gpa.free(tabs);
    var len: usize = 0;
    for (tabs) |c| {
        if (std.ascii.isControl(c) and c != '\n') continue;
        tabs[len] = c;
        len += 1;
    }
    var rows: Writer.Allocating = .fromArrayList(chat.gpa, out);
    defer out.* = rows.toArrayList();
    tui.width.wrapStyledMarked(&rows.writer, tabs[0..len], width) catch
        return error.OutOfMemory;
}

fn nameOf(chat: *const Chat, role: Role) []const u8 {
    var names = std.mem.splitScalar(u8, chat.words.chat_roles, '|');
    for (0..@backingInt(role)) |_| _ = names.next();
    return names.next() orelse @tagName(role);
}

/// Asks plainly (`tui.plain`, which `tui.run` uses with `ACCESSIBLE` set): writes the
/// messages, each under its name, and asks for one, which `takeSent` then gives. False at
/// the end of input. For the answer, ask again once it is there.
pub fn askPlainly(chat: *Chat, lines: *tui.plain.Lines) !bool {
    for (chat.messages.items) |*m| {
        try lines.out.print("{s}:\n", .{chat.nameOf(m.role)});
        // As it is read, not as it is drawn: Markdown stays the text it is.
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(chat.gpa);
        try chat.wrap(&out, m.text.items, std.math.maxInt(usize));
        try lines.say(std.mem.trimEnd(u8, out.items, "\n"));
        try lines.say("");
    }
    const text = try lines.ask(chat.nameOf(.user), null, false) orelse return false;
    try chat.input.setValue(text);
    chat.send();
    return true;
}

pub fn view(chat: *const Chat, w: *Writer) Writer.Error!void {
    const width = @max(1, chat.screen.width);
    var left = chat.height();
    var i = chat.top.message;
    var skip = chat.top.row;
    while (left > 0 and i < chat.messages.items.len) : (i += 1) {
        const m = &chat.messages.items[i];
        if (skip > 0) skip -= 1 else {
            var style = switch (m.role) {
                inline else => |role| @field(chat.styles, @tagName(role)),
            };
            if (chat.focus == .messages and i == chat.chosen) style.reverse = true;
            try tui.zone.begin(w, chat.zone, @intCast(i));
            try style.paintCut(w, chat.nameOf(m.role), width);
            try tui.zone.end(w);
            try w.writeByte('\n');
            left -= 1;
        }
        var rows = std.mem.splitScalar(u8, m.body(), '\n');
        for (0..m.rows) |_| {
            const row = rows.next() orelse break;
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (left == 0) break;
            try tui.zone.begin(w, chat.zone, @intCast(i));
            if (m.format == .plain) try chat.styles.text.writeSgr(w);
            try tui.width.cut(w, row, 0, width);
            if (chat.styles.text.hasSgr() or std.mem.indexOfScalar(u8, row, 0x1b) != null) {
                try w.writeAll(tui.ansi.reset);
            }
            try tui.zone.end(w);
            try w.writeByte('\n');
            left -= 1;
        }
        // The blank row before the next one.
        if (skip > 0) skip -= 1 else if (left > 0) {
            try w.writeByte('\n');
            left -= 1;
        }
    }
    try w.splatByteAll('\n', left);
    // Without room for all three, the line between goes.
    if (chat.screen.height > 2) {
        const mark = " ↓ ";
        const marked = chat.below and width > 4;
        try chat.styles.rule.writeSgr(w);
        try w.splatBytesAll("─", width - if (marked) @as(usize, 4) else 0);
        if (marked) try w.writeAll(mark ++ "─");
        if (chat.styles.rule.hasSgr()) try w.writeAll(tui.ansi.reset);
        try w.writeByte('\n');
    }
    var box: Writer.Allocating = .init(chat.gpa);
    defer box.deinit();
    chat.input.view(&box.writer) catch return error.WriteFailed;
    try tui.zone.block(w, chat.input_zone, 0, box.written());
}

const testing = std.testing;
/// The rounds of the test with random events.
const rounds = 20;
const Driver = tui.testing.Driver(Chat);

/// A chat on a screen of `width` by `height`, its box empty.
fn started(width: u16, rows: u16) !Driver {
    return .init(testing.allocator, .init(testing.allocator), .{ .program = .{
        .size = .{ .width = width, .height = rows },
        .alt_screen = true,
        .mouse = true,
    } });
}

/// Draws what was added since the last event.
fn redraw(d: *Driver) !void {
    try d.send(.{ .focus = true });
}

test "messages are shown under their names, and the view follows them until scrolled" {
    var d = try started(21, 9);
    defer d.deinit();
    const chat = d.model();
    try chat.add(.user, .plain, "What is it?");
    const answer = try chat.begin(.assistant, .markdown);
    try redraw(&d);
    const box = "─────────────────────\n┃ Write a message...";
    try d.expectFrame("You\nWhat is it?\n\nAssistant\n…\n\n\n" ++ box);
    for ([_][]const u8{ "It is **o", "ne** of", " the words here.\n\n- o" }) |piece| {
        try chat.append(answer, piece);
    }
    try redraw(&d);
    try d.expectFrame("What is it?\n\nAssistant\nIt is one of the\nwords here.\n\n• o\n" ++ box);
    // Scrolled up, the rows stay where they are as more come.
    try d.press("pgup");
    try chat.append(answer, "ne\n- two\n");
    try redraw(&d);
    try d.expectFrame("You\nWhat is it?\n\nAssistant\nIt is one of the\nwords here.\n\n" ++
        "───────────────── ↓ ─\n┃ Write a message...");
    try testing.expect(!chat.follow);
    try d.press("pgdown");
    try testing.expect(chat.follow);
    chat.finish(answer);
    try redraw(&d);
    try d.expectFrame("\nAssistant\nIt is one of the\nwords here.\n\n• one\n• two\n" ++ box);
    // Another size lays it out again; the end stays in view.
    try d.resize(.{ .width = 40, .height = 6 });
    try d.expectFrame("It is one of the words here.\n\n• one\n• two\n" ++ "────────────────────────────────────────" ++
        "\n┃ Write a message...");
    try d.press("esc");
    try d.press("g");
    try testing.expectEqual(Place{}, chat.top);
    try d.press("G");
    try testing.expect(chat.follow and !chat.below);
}

test "a message in pieces ends as the whole one, Markdown or plain" {
    const gpa = testing.allocator;
    const text = "# Bôjour\n\nsome *words*\tand a [link](http://a.b) \x1b[31mred\x07\r\n" ++
        "\x1b]0;a title that does not end\nnext line, long enough to wrap 日本語 twice\n\n```\ncode\n";
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..200) |round| {
        const format: Format = if (round % 2 == 0) .markdown else .plain;
        var chat: Chat = .init(gpa);
        defer chat.deinit();
        chat.screen = .{ .width = 14, .height = 200 };
        try chat.add(.user, format, text);
        const i = try chat.begin(.user, format);
        var from: usize = 0;
        while (from < text.len) {
            const to = @min(text.len, from + random.intRangeAtMost(usize, 1, 20));
            try chat.append(i, text[from..to]);
            from = to;
        }
        chat.finish(i);
        const messages = chat.messages.items;
        try testing.expectEqualStrings(messages[0].body(), messages[1].body());
        try testing.expectEqualStrings(text, messages[1].text.items);
        if (format == .markdown) continue;
        try testing.expect(std.mem.indexOf(u8, messages[0].body(), "31m") == null);
        try testing.expect(std.mem.indexOf(u8, messages[0].body(), "title") == null);
    }
}

test "of a long history, only what is shown is laid out" {
    var d = try started(30, 12);
    defer d.deinit();
    const chat = d.model();
    chat.follow = false; // at the top meanwhile
    for (0..10_000) |_| try chat.add(.assistant, .markdown, "one\n\n**two**");
    try d.press("tab");
    try d.press("G");
    try d.press("p");
    try d.mouse(1, 1, .wheel_up, .press);
    var laid: usize = 0;
    for (chat.messages.items) |*m| laid += @intFromBool(m.width > 0);
    try testing.expect(laid < 12);
    try d.press("g");
    try testing.expectEqual(Place{}, chat.top);
    // Scrolled through, the layouts of those passed are dropped.
    for (0..200) |_| try d.press("pgdown");
    laid = 0;
    for (chat.messages.items) |*m| laid += @intFromBool(m.stream != null);
    try testing.expectEqual(chat.laid.items.len, laid);
    try testing.expect(laid <= 2 * chat.near + 4 and chat.messages.items[0].rows == 3);
}

test "a chat that drops layouts shows what one that keeps them all does" {
    const gpa = testing.allocator;
    const text = "# One\n\nsome *words* to\twrap 日本語 \x1b[31mred\n\n- a\n- b\n\n```\ncode\n```\nend";
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    const keys = [_][]const u8{
        "up", "down", "pgup", "pgdown", "g", "G", "p", "n", "esc", "a", "alt+enter", "enter",
    };
    for (0..rounds) |_| {
        var chats: [2]Chat = .{ .init(gpa), .init(gpa) };
        defer for (&chats) |*chat| chat.deinit();
        chats[0].near = random.uintLessThan(usize, 4);
        chats[1].near = std.math.maxInt(usize);
        for (0..400) |_| {
            const op = random.uintLessThan(u8, 40);
            const n = random.int(u32);
            for (&chats) |*chat| {
                const count = chat.messages.items.len;
                const format: Format = if (n % 2 == 0) .markdown else .plain;
                const some = text[0 .. n % text.len];
                switch (op) {
                    0...7 => try chat.add(.system, format, some),
                    8 => _ = try chat.begin(.assistant, format),
                    9 => _ = chat.update(.{ .resize = .{
                        .width = @intCast(n % 40),
                        .height = @intCast(n / 40 % 20),
                    } }),
                    10...15 => if (count > 0 and !chat.messages.items[n % count].finished) {
                        try chat.append(n % count, some);
                        if (n / count % 4 == 0) chat.finish(n % count);
                    },
                    16...20 => chat.scrollBy(@as(isize, n % 60) - 30),
                    else => _ = chat.update(.{ .key = try .parse(keys[n % keys.len]) }),
                }
                _ = chat.takeSent();
            }
            var frames: [2]Writer.Allocating = .{ .init(gpa), .init(gpa) };
            defer for (&frames) |*frame| frame.deinit();
            for (&chats, &frames) |*chat, *frame| try chat.view(&frame.writer);
            try testing.expectEqualStrings(frames[1].written(), frames[0].written());
            try testing.expectEqual(chats[1].top, chats[0].top);
        }
    }
}

test "enter sends what is typed, which is taken once" {
    var d = try started(30, 10);
    defer d.deinit();
    const chat = d.model();
    try d.press("enter"); // nothing typed
    try testing.expectEqual(null, chat.takeSent());
    try d.typeText("q y"); // keys of the messages, typed here
    try d.press("alt+enter");
    try d.typeText("two");
    try d.expectFrame("\n\n\n\n\n\n\n" ++ "──────────────────────────────" ++ "\n┃ q y\n┃ two ");
    try d.press("ctrl+d"); // not with something typed
    try d.press("enter");
    try testing.expectEqualStrings("q y\ntwo", chat.takeSent().?);
    try testing.expectEqual(null, chat.takeSent());
    try d.expectFrame("You\nq y\ntwo\n\n\n\n\n\n" ++ "──────────────────────────────" ++ "\n┃ Write a message...");
    try testing.expect(!d.done());
    try d.press("ctrl+d");
    try testing.expect(d.done());
}

test "a message is chosen by keys or a click, and copied as it was written" {
    var d = try started(30, 10);
    defer d.deinit();
    const chat = d.model();
    try chat.add(.assistant, .markdown, "some **bold** words");
    try chat.add(.system, .plain, "tab\there");
    try d.press("tab");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try chat.clipboard(&out.writer);
    try testing.expectEqualStrings("tab\there", out.written());
    try d.press("p");
    out.clearRetainingCapacity();
    try chat.clipboard(&out.writer);
    try testing.expectEqualStrings("some **bold** words", out.written());
    try testing.expectEqual(.clipboard, chat.update(.{ .key = try .parse("y") }).slice()[0]);
    try d.click(chat.input_zone, 0);
    try testing.expectEqual(.input, chat.focus);
    try d.click(chat.zone, 1);
    try testing.expectEqual(.messages, chat.focus);
    try testing.expectEqual(1, chat.chosen);
}

test "asked plainly: the messages, then the next one" {
    var chat: Chat = .init(testing.allocator);
    defer chat.deinit();
    try chat.add(.assistant, .markdown, "a **b**");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var in: std.Io.Reader = .fixed("hello\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    try testing.expect(try chat.askPlainly(&lines));
    try testing.expectEqualStrings("Assistant:\na **b**\n\nYou: ", out.written());
    try testing.expectEqualStrings("hello", chat.takeSent().?);
}
