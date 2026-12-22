//! Translation, as gettext does it: the English text is the key, so nothing needs an
//! identifier, and anything not translated stays English.
//!
//! ```zig
//! const german: cli.i18n.Translation = .{
//!     .locale = "de",
//!     .messages = &cli.i18n.messages.german, // the library's own sentences
//!     .strings = &.{
//!         .{ "Start the server", "Den Server starten" },     // a summary, flag help, ...
//!         .{ "Hello, {0}!", "Hallo, {0}!" },                  // for ctx.tr
//!         .{ "Deleted {0} files", "{0} Datei gelöscht|{0} Dateien gelöscht" }, // ctx.plural
//!     },
//! };
//! const app: cli.App = .{ .root = &root, .translations = &.{german} };
//! ```
//!
//! The locale comes from `App.locale`, else `LC_ALL`, `LC_MESSAGES`, or `LANG` (`de_DE.UTF-8`),
//! the first that is set; `C` and `POSIX` mean English. A translation for `pt_BR` is
//! preferred for `pt_BR`, then one for `pt`, then any other `pt` one.
//!
//! Help translates every summary, description, group heading, flag help, and example
//! found in `strings`. Handlers translate their own text with `ctx.tr`, `ctx.plural`, and
//! `ctx.translate`. A check's reason is looked up by the template it gave `field.fail`
//! (`"{0} is in use"`), filled in with its arguments (see `reasonIn`).
//! Templates mark arguments `{0}`, `{1}`, ... as `Messages` does. A plural's translation
//! holds its forms separated by `|`, in the order of the language's `PluralRule` (for
//! English and German, one and other; for Russian, one, few, and many).

const std = @import("std");
const Messages = @import("Messages.zig");
const field = @import("field");

const term_i18n = @import("term").i18n;

pub const Locale = term_i18n.Locale;
pub const detect = term_i18n.detect;
pub const PluralRule = term_i18n.PluralRule;
pub const plural_rules = term_i18n.plural_rules;
pub const pluralRuleFor = term_i18n.pluralRuleFor;

/// One English text and its translation.
pub const Entry = struct { []const u8, []const u8 };

/// Everything translated into one locale.
pub const Translation = struct {
    /// The locale it is for: a language (`de`) or a language and territory (`pt_BR`).
    locale: []const u8,
    /// The library's own sentences; null keeps them English. See `messages` for some.
    messages: ?*const Messages = null,
    /// English text to translated text: command summaries, descriptions, groups, flag
    /// help, examples, and the app's own strings.
    strings: []const Entry = &.{},
    /// How plural forms are chosen; null takes the rule for the locale's language.
    plural_rule: ?PluralRule = null,

    /// `text` translated, or `text` when this translation does not have it.
    pub fn text(t: *const Translation, english: []const u8) []const u8 {
        for (t.strings) |entry| {
            if (std.mem.eql(u8, entry[0], english)) return entry[1];
        }
        return english;
    }

    /// The form of `other` (the English plural, the key) that fits `n`, or of `one`
    /// and `other` when not translated.
    pub fn plural(t: *const Translation, n: u64, one: []const u8, other: []const u8) []const u8 {
        const forms = t.text(other);
        if (forms.ptr == other.ptr) return if (n == 1) one else other;
        const rule = t.plural_rule orelse pluralRuleFor(Locale.parse(t.locale).language);
        var index = rule(n);
        var it = std.mem.splitScalar(u8, forms, '|');
        var last: []const u8 = forms;
        while (it.next()) |form| {
            last = form;
            if (index == 0) return form;
            index -= 1;
        }
        return last;
    }
};

/// `english` translated by `translation`, when there is one.
pub fn textIn(translation: ?*const Translation, english: []const u8) []const u8 {
    const t = translation orelse return english;
    return t.text(english);
}

/// A check's reason in the user's language: the template `field.fail` was given, translated
/// and filled in with its arguments, or else the text as a whole. As written when there is
/// no translation for it.
pub fn reasonIn(
    translation: ?*const Translation,
    arena: std.mem.Allocator,
    reason: *const field.Reason,
) std.mem.Allocator.Error![]const u8 {
    const t = translation orelse return reason.text();
    const template = reason.template orelse return t.text(reason.text());
    const translated = t.text(template);
    if (translated.ptr == template.ptr) return reason.text();
    var args: [field.max_args][]const u8 = undefined;
    return Messages.text(arena, translated, reason.args(&args));
}

/// The translation for `locale` among `translations`: same language and territory, else
/// the same language with no territory, else the first of the same language.
pub fn select(translations: []const Translation, locale: Locale) ?*const Translation {
    const tagOf = struct {
        fn tag(t: *const Translation) []const u8 {
            return t.locale;
        }
    }.tag;
    return &translations[
        term_i18n.pick(Translation, translations, tagOf, locale) orelse
            return null
    ];
}

/// The library's sentences in other languages, for `Translation.messages`.
pub const messages = @import("i18n_messages.zig");

const testing = std.testing;

test select {
    const all = [_]Translation{
        .{ .locale = "pt_PT" },
        .{ .locale = "pt" },
        .{ .locale = "pt_BR" },
        .{ .locale = "es_MX" },
    };
    try testing.expectEqual(&all[2], select(&all, .parse("pt_BR")).?);
    try testing.expectEqual(&all[1], select(&all, .parse("pt_AO")).?);
    try testing.expectEqual(&all[3], select(&all, .parse("es")).?);
    try testing.expectEqual(null, select(&all, .parse("de")));
}

test "text and plural forms" {
    const russian: Translation = .{ .locale = "ru", .strings = &.{
        .{ "{0} files", "{0} файл|{0} файла|{0} файлов" },
        .{ "Hello", "Привет" },
    } };
    try testing.expectEqualStrings("Привет", russian.text("Hello"));
    try testing.expectEqualStrings("Bye", russian.text("Bye"));
    try testing.expectEqualStrings("{0} файл", russian.plural(21, "{0} file", "{0} files"));
    try testing.expectEqualStrings("{0} файла", russian.plural(3, "{0} file", "{0} files"));
    try testing.expectEqualStrings("{0} файлов", russian.plural(11, "{0} file", "{0} files"));
    try testing.expectEqualStrings("{0} dir", russian.plural(1, "{0} dir", "{0} dirs"));
    try testing.expectEqualStrings("{0} dirs", russian.plural(5, "{0} dir", "{0} dirs"));
    // Fewer forms than the rule wants: the last one.
    const short: Translation = .{ .locale = "pl", .strings = &.{.{ "x", "a|b" }} };
    try testing.expectEqualStrings("b", short.plural(5, "x1", "x"));
}

test reasonIn {
    const german: Translation = .{ .locale = "de", .strings = &.{
        .{ "is in use", "ist belegt" },
        .{ "{0} is taken by {1}", "{1} belegt schon {0}" },
    } };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var buffer: [64]u8 = undefined;
    var taken: field.Reason = .init(&buffer);
    _ = field.fail(&taken.writer, "{0} is taken by {1}", .{ "port 80", "ada" }) catch {};
    try testing.expectEqualStrings("ada belegt schon port 80", try reasonIn(&german, ar, &taken));
    try testing.expectEqualStrings("port 80 is taken by ada", try reasonIn(null, ar, &taken));
    // An argument holding the template's own words is no trouble: nothing is matched.
    var tricky: field.Reason = .init(&buffer);
    _ = field.fail(&tricky.writer, "{0} is taken by {1}", .{ "a is taken by b", "c" }) catch {};
    try testing.expectEqualStrings("c belegt schon a is taken by b", try reasonIn(&german, ar, &tricky));
    // Written another way: translated by its text.
    var plain: field.Reason = .init(&buffer);
    try plain.writer.writeAll("is in use");
    try testing.expectEqualStrings("ist belegt", try reasonIn(&german, ar, &plain));
    var untranslated: field.Reason = .init(&buffer);
    _ = field.fail(&untranslated.writer, "{0} is free", .{"x"}) catch {};
    try testing.expectEqualStrings("x is free", try reasonIn(&german, ar, &untranslated));
}
