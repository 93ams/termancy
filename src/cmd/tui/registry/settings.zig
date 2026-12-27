//! A form over an application's settings: a field for each setting, filled in with its
//! current value, grouped into pages by section, and saved through a callback when it is
//! submitted. Only the settings whose field changed are saved.
//!
//! ```zig
//! const list = [_]Settings.Setting{
//!     .{ .key = "server.port", .group = "server", .kind = .number, .default = "8080",
//!         .help = "Where the shop listens" },
//!     .{ .key = "log.level", .group = "log", .kind = .{ .choice = &.{ "debug", "info" } } },
//!     .{ .key = "database.password", .group = "database", .secret = true },
//! };
//! var model: Settings = try .init(gpa, &list, &.{ "9090", "info", null }, .{
//!     .context = &store, .save = Store.save,
//! });
//! defer model.deinit();
//! _ = try tui.run(gpa, io, &model, .{ .environ = environ });
//! ```
//!
//! Each kind of setting has its field: `text` and `number` an input (a number is not
//! checked here, but by `save`, as is every other rule), `toggle` a yes or no, `choice`
//! the options on one line, or in a list to filter when there are more than four. A
//! setting's `help` is the field's description, its `default` the input's placeholder, so
//! an empty input shows what applies; a `secret` is masked and starts empty, and left
//! empty it keeps its value. Emptying another input removes the setting, so the default
//! applies again.
//!
//! `save` gets the changes (`Change`: the key, the new text or null to remove it, and its
//! kind, to turn the text into a value) and returns null when they are saved, which ends
//! the form as submitted, or a `Failure`, whose key's field takes the focus and shows the
//! message. The component imports nothing but `tui`; in an application built on `cfg`,
//! the settings come from the settings type's JSON Schema (`cfg.schema.build`) and `save`
//! calls `Config.setInFile` (and `unsetInFile`) for each change, whose diagnostic is the
//! failure: `examples/settings` does both.
//!
//! Keys, pages, themes, and plain lines (`askPlainly`) are the `form`'s.

const std = @import("std");
const tui = @import("tui");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Form = @import("form.zig");
const Input = @import("input.zig");

pub const Setting = struct {
    /// Its dotted key, as `Change.key` gives it back.
    key: []const u8,
    /// The field's label; the key's last part when empty.
    label: []const u8 = "",
    help: []const u8 = "",
    /// The title of the page it is on. Settings of one group must be next to each other.
    group: []const u8 = "",
    kind: Kind = .text,
    /// What applies when nothing sets it, as text (`true` or `false` for a toggle).
    default: []const u8 = "",
    /// Masked as typed, and never filled in with its value.
    secret: bool = false,

    pub const Kind = union(enum) {
        text,
        number,
        toggle,
        choice: []const []const u8,
    };

    fn name(setting: Setting) []const u8 {
        if (setting.label.len > 0) return setting.label;
        const dot = std.mem.lastIndexOfScalar(u8, setting.key, '.') orelse return setting.key;
        return setting.key[dot + 1 ..];
    }
};

/// A setting the form changed.
pub const Change = struct {
    key: []const u8,
    kind: Setting.Kind,
    /// The new value as text; null to remove the setting.
    text: ?[]const u8,
};

/// Why `save` did not save: the key whose field shows `message`. Borrowed until the next
/// save.
pub const Failure = struct {
    key: []const u8,
    message: []const u8,
};

pub const Save = struct {
    context: ?*anyopaque = null,
    /// Saves every change, or returns why not.
    save: *const fn (context: ?*anyopaque, changes: []const Change) ?Failure,
};

const Settings = @This();

gpa: Allocator,
settings: []const Setting,
/// The text each setting started with, owned; null when nothing sets it.
initial: []?[]const u8,
fields: []Form.Field,
pages: []Form.Page,
form: Form,
save: Save,

/// A form for `settings`, each filled in with `current` (its text, or null when nothing
/// sets it), which is copied. `settings` is borrowed.
pub fn init(
    gpa: Allocator,
    settings: []const Setting,
    current: []const ?[]const u8,
    save: Save,
) Allocator.Error!Settings {
    std.debug.assert(current.len == settings.len);
    const initial = try gpa.alloc(?[]const u8, settings.len);
    @memset(initial, null);
    errdefer freeTexts(gpa, initial);
    for (current, initial) |text, *copy| if (text) |t| {
        copy.* = try gpa.dupe(u8, t);
    };
    const fields = try gpa.alloc(Form.Field, settings.len);
    var made: usize = 0;
    errdefer {
        for (fields[0..made]) |*field| field.deinit();
        gpa.free(fields);
    }
    for (settings, initial, fields) |setting, text, *field| {
        field.* = try fieldFor(gpa, setting, text);
        made += 1;
    }
    var pages: std.ArrayList(Form.Page) = .empty;
    errdefer pages.deinit(gpa);
    for (settings, 0..) |setting, i| {
        if (i > 0 and std.mem.eql(u8, setting.group, settings[i - 1].group)) {
            pages.items[pages.items.len - 1].count += 1;
        } else try pages.append(gpa, .{ .title = setting.group, .count = 1 });
    }
    const grouped = pages.items.len > 1 or (pages.items.len == 1 and settings[0].group.len > 0);
    if (!grouped) pages.clearRetainingCapacity();
    const owned_pages = try pages.toOwnedSlice(gpa);
    return .{
        .gpa = gpa,
        .settings = settings,
        .initial = initial,
        .fields = fields,
        .pages = owned_pages,
        .form = .{ .fields = fields, .pages = owned_pages },
        .save = save,
    };
}

/// What a toggle or a choice shows at first: `true` or `false`, or the option.
fn shown(setting: Setting, text: ?[]const u8) []const u8 {
    const value = text orelse setting.default;
    return switch (setting.kind) {
        .toggle => if (std.mem.eql(u8, value, "true")) "true" else "false",
        .choice => |options| options[optionIndex(options, value)],
        .text, .number => value,
    };
}

fn optionIndex(options: []const []const u8, value: []const u8) usize {
    for (options, 0..) |option, i| if (std.mem.eql(u8, option, value)) return i;
    return 0;
}

fn fieldFor(gpa: Allocator, setting: Setting, text: ?[]const u8) Allocator.Error!Form.Field {
    const kind: Form.Field.Kind = switch (setting.kind) {
        .text, .number => kind: {
            var input: Input = .{
                .gpa = gpa,
                .placeholder = setting.default,
                .password = setting.secret,
            };
            if (!setting.secret) if (text) |t| try input.setValue(t);
            break :kind .{ .input = input };
        },
        .toggle => .{ .confirm = .{ .value = std.mem.eql(u8, shown(setting, text), "true") } },
        .choice => |options| kind: {
            std.debug.assert(options.len > 0);
            const index = optionIndex(options, shown(setting, text));
            if (options.len > 4) break :kind .{ .select = .{ .options = options, .index = index } };
            break :kind .{ .choice = .{ .options = options, .index = index } };
        },
    };
    return .{ .label = setting.name(), .description = setting.help, .kind = kind };
}

fn freeTexts(gpa: Allocator, texts: []?[]const u8) void {
    for (texts) |text| if (text) |t| gpa.free(t);
    gpa.free(texts);
}

pub fn deinit(s: *Settings) void {
    for (s.fields) |*field| field.deinit();
    s.gpa.free(s.fields);
    s.gpa.free(s.pages);
    freeTexts(s.gpa, s.initial);
    s.* = undefined;
}

/// The settings whose fields differ from what they started with, in `arena`.
pub fn changes(s: *const Settings, arena: Allocator) Allocator.Error![]const Change {
    var list: std.ArrayList(Change) = .empty;
    for (s.settings, s.initial, s.fields) |setting, initial, field| {
        const now: ?[]const u8 = switch (field.kind) {
            .input => |*input| now: {
                const typed = input.value();
                // Empty: a secret keeps its value, and anything else goes back to its default.
                if (typed.len == 0) {
                    if (setting.secret or initial == null) continue;
                    break :now null;
                }
                if (initial != null and std.mem.eql(u8, typed, initial.?)) continue;
                break :now typed;
            },
            .confirm => |c| if (c.value) "true" else "false",
            .choice => |c| c.selected(),
            .select => |*c| c.selected(),
            else => unreachable,
        };
        if (field.kind != .input and std.mem.eql(u8, now.?, shown(setting, initial))) continue;
        try list.append(arena, .{
            .key = setting.key,
            .kind = setting.kind,
            .text = if (now) |t| try arena.dupe(u8, t) else null,
        });
    }
    return list.items;
}

pub fn start(s: *Settings) tui.Cmd {
    return s.form.start();
}

pub fn update(s: *Settings, msg: tui.Msg) tui.Cmd {
    const cmd = s.form.update(msg);
    if (s.form.status != .submitted) return cmd;
    if (s.trySave()) |failure| {
        s.showFailure(failure);
        return .none;
    }
    return cmd;
}

/// Saves the changes, if any; returns why not.
fn trySave(s: *Settings) ?Failure {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const list = s.changes(arena.allocator()) catch
        return .{ .key = "", .message = "out of memory" };
    if (list.len == 0) return null;
    return s.save.save(s.save.context, list);
}

/// Back to the form, at the field `failure` is about, saying why.
fn showFailure(s: *Settings, failure: Failure) void {
    s.form.status = .active;
    for (s.settings, 0..) |setting, i| {
        if (!std.mem.eql(u8, setting.key, failure.key)) continue;
        s.form.focus = i;
        break;
    }
    _ = s.form.start();
    switch (s.fields[s.form.focus].kind) {
        .input => |*input| input.message = failure.message,
        else => s.form.problem = failure.message,
    }
}

pub fn view(s: *const Settings, w: *Writer) Writer.Error!void {
    return s.form.view(w);
}

pub fn useTheme(s: *Settings, theme: tui.Theme) void {
    s.form.useTheme(theme);
}

pub fn useMessages(s: *Settings, messages: *const tui.Messages) void {
    s.form.useMessages(messages);
}

/// Asks with the form's plain lines (`Form.askPlainly`), then saves; a failure is printed
/// and the settings asked again, their answers kept.
pub fn askPlainly(s: *Settings, lines: *tui.plain.Lines) !bool {
    while (true) {
        if (!try s.form.askPlainly(lines)) return false;
        const failure = s.trySave() orelse return true;
        const why = .{ failure.key, failure.message };
        try lines.say(try std.fmt.allocPrint(lines.arena, "{s}: {s}", why));
    }
}

const testing = std.testing;
const Driver = tui.testing.Driver(Settings);

const test_settings = [_]Setting{
    .{ .key = "server.host", .group = "server", .default = "localhost" },
    .{ .key = "server.port", .group = "server", .kind = .number, .help = "Where it listens" },
    .{ .key = "log.level", .group = "log", .kind = .{ .choice = &.{ "debug", "info" } } },
    .{ .key = "log.color", .group = "log", .kind = .toggle, .default = "true" },
    .{ .key = "token", .label = "API token", .secret = true },
};

/// Keeps what it was given, and refuses ports below 1024.
const Store = struct {
    saved: std.ArrayList(Change) = .empty,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn save(context: ?*anyopaque, list: []const Change) ?Failure {
        const store: *Store = @ptrCast(@alignCast(context.?));
        for (list) |change| {
            const low = std.mem.eql(u8, change.key, "server.port") and
                (std.fmt.parseInt(u16, change.text orelse "", 10) catch 0) < 1024;
            if (low) return .{ .key = change.key, .message = "must be at least 1024" };
        }
        const a = store.arena.allocator();
        for (list) |change| store.saved.append(a, .{
            .key = a.dupe(u8, change.key) catch return null,
            .kind = change.kind,
            .text = if (change.text) |t| a.dupe(u8, t) catch return null else null,
        }) catch return null;
        return null;
    }
};

test "the fields start with the current values, and only changes are saved" {
    var store: Store = .{};
    defer store.arena.deinit();
    const model: Settings = try .init(
        testing.allocator,
        &test_settings,
        &.{ null, "8080", "info", null, "hunter2" },
        .{ .context = &store, .save = Store.save },
    );
    var d: Driver = try .init(testing.allocator, model, .{});
    defer d.deinit();
    d.model().form.show_help = false;
    d.model().form.useTheme(.base);
    try d.expectFrameContains("server");
    try d.expectFrameContains("8080");
    try d.press("tab");
    try d.press("backspace");
    try d.press("backspace");
    try d.press("backspace");
    try d.press("backspace");
    try d.typeText("80");
    try d.press("enter"); // the next page
    try d.press("right"); // info stays
    try d.press("left");
    try d.press("tab");
    try d.press("n"); // color off
    try d.press("tab");
    try d.press("enter"); // the token left empty keeps it
    // The store refuses the port, which takes the focus and says why.
    try testing.expect(!d.done());
    try testing.expectEqual(1, d.model().form.focus);
    try d.expectFrameContains("must be at least 1024");
    try d.typeText("90");
    try d.press("enter");
    try d.press("tab");
    try d.press("tab");
    try d.press("enter");
    try testing.expect(d.done());
    try testing.expectEqual(Form.Status.submitted, d.model().form.status);
    const saved = store.saved.items;
    try testing.expectEqual(3, saved.len);
    try testing.expectEqualStrings("server.port", saved[0].key);
    try testing.expectEqualStrings("8090", saved[0].text.?);
    try testing.expectEqualStrings("log.level", saved[1].key);
    try testing.expectEqualStrings("debug", saved[1].text.?);
    try testing.expectEqualStrings("log.color", saved[2].key);
    try testing.expectEqualStrings("false", saved[2].text.?);
}

test "an emptied field removes its setting; a secret typed is saved" {
    var model: Settings = try .init(
        testing.allocator,
        &test_settings,
        &.{ "example.com", null, null, "true", null },
        .{ .save = Store.save },
    );
    defer model.deinit();
    try model.fields[0].kind.input.setValue("");
    try model.fields[4].kind.input.setValue("s3cret");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try model.changes(arena.allocator());
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("server.host", list[0].key);
    try testing.expectEqual(null, list[0].text);
    try testing.expectEqualStrings("token", list[1].key);
    try testing.expectEqualStrings("s3cret", list[1].text.?);
    try testing.expectEqualStrings("API token", model.fields[4].label);
    try testing.expect(model.fields[4].kind.input.password);
    try testing.expectEqual(3, model.pages.len);
}

test "asked plainly, a refused change is said and asked again" {
    var store: Store = .{};
    defer store.arena.deinit();
    var model: Settings = try .init(
        testing.allocator,
        test_settings[1..2],
        &.{"8080"},
        .{ .context = &store, .save = Store.save },
    );
    defer model.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var in: std.Io.Reader = .fixed("80\n2000\n");
    var lines: tui.plain.Lines = .{ .arena = arena.allocator(), .in = &in, .out = &out.writer };
    try testing.expect(try model.askPlainly(&lines));
    const said = "server.port: must be at least 1024\n";
    try testing.expect(std.mem.indexOf(u8, out.written(), said) != null);
    try testing.expectEqualStrings("2000", store.saved.items[0].text.?);
}
