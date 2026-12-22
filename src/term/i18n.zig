//! The parts of translation that do not depend on what is translated: the user's locale,
//! plural rules, choosing among translations by locale, and filling in a template's
//! arguments. `cli.i18n` and `tui.Messages` are built on them.
//!
//! ```zig
//! const locale = term.i18n.detect(environ) orelse return english;
//! const i = term.i18n.pick(Table, tables, Table.tag, locale) orelse return english;
//! ```

const std = @import("std");

/// A language tag: `de`, `pt_BR`, `en-GB`, with any `.UTF-8` or `@euro` removed.
pub const Locale = struct {
    language: []const u8,
    territory: []const u8 = "",

    /// Reads `de`, `pt_BR`, `en-GB.UTF-8`.
    pub fn parse(tag: []const u8) Locale {
        var clean = tag;
        if (std.mem.indexOfAny(u8, clean, ".@")) |end| clean = clean[0..end];
        const split = std.mem.indexOfAny(u8, clean, "_-") orelse return .{ .language = clean };
        const rest = clean[split + 1 ..];
        const end = std.mem.indexOfAny(u8, rest, "_-") orelse rest.len;
        return .{ .language = clean[0..split], .territory = rest[0..end] };
    }

    /// Whether `a` and `b` are the same language, territory aside.
    pub fn sameLanguage(a: Locale, b: Locale) bool {
        return std.ascii.eqlIgnoreCase(a.language, b.language);
    }

    /// Whether `a` and `b` are the same language and territory.
    pub fn eql(a: Locale, b: Locale) bool {
        return a.sameLanguage(b) and std.ascii.eqlIgnoreCase(a.territory, b.territory);
    }
};

/// The user's locale from `LC_ALL`, `LC_MESSAGES`, or `LANG`; null when none is set or it
/// is `C` or `POSIX`.
pub fn detect(environ: *const std.process.Environ.Map) ?Locale {
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
        const value = environ.get(name) orelse continue;
        if (value.len == 0) continue;
        const locale: Locale = .parse(value);
        if (std.mem.eql(u8, locale.language, "C") or std.mem.eql(u8, locale.language, "POSIX")) {
            return null;
        }
        return locale;
    }
    return null;
}

/// Which of a translation's plural forms fits `n`: an index into them.
pub const PluralRule = *const fn (n: u64) usize;

/// Plural rules for whole numbers, from CLDR.
pub const plural_rules = struct {
    /// Forms: one, other. English, German, Dutch, the Scandinavian languages, Italian,
    /// Spanish, Greek, Turkish, and most others.
    pub fn oneOther(n: u64) usize {
        return if (n == 1) 0 else 1;
    }
    /// Forms: one (0 and 1), other. French, Portuguese.
    pub fn zeroOneOther(n: u64) usize {
        return if (n <= 1) 0 else 1;
    }
    /// Forms: one, few, many. Russian, Ukrainian, Belarusian.
    pub fn eastSlavic(n: u64) usize {
        const ten = n % 10;
        const hundred = n % 100;
        if (ten == 1 and hundred != 11) return 0;
        if (ten >= 2 and ten <= 4 and (hundred < 12 or hundred > 14)) return 1;
        return 2;
    }
    /// Forms: one, few, many. Polish.
    pub fn polish(n: u64) usize {
        if (n == 1) return 0;
        const ten = n % 10;
        const hundred = n % 100;
        if (ten >= 2 and ten <= 4 and (hundred < 12 or hundred > 14)) return 1;
        return 2;
    }
    /// Forms: one, few, other. Czech, Slovak.
    pub fn czech(n: u64) usize {
        if (n == 1) return 0;
        if (n >= 2 and n <= 4) return 1;
        return 2;
    }
    /// One form. Chinese, Japanese, Korean, Vietnamese, Thai, Indonesian.
    pub fn none(_: u64) usize {
        return 0;
    }
};

/// The plural rule CLDR gives `language`, `oneOther` for languages not listed.
pub fn pluralRuleFor(language: []const u8) PluralRule {
    const table = [_]struct { []const []const u8, PluralRule }{
        .{ &.{ "fr", "pt" }, plural_rules.zeroOneOther },
        .{ &.{ "ru", "uk", "be" }, plural_rules.eastSlavic },
        .{ &.{"pl"}, plural_rules.polish },
        .{ &.{ "cs", "sk" }, plural_rules.czech },
        .{ &.{ "zh", "ja", "ko", "vi", "th", "id", "ms" }, plural_rules.none },
    };
    for (table) |row| for (row[0]) |name| {
        if (std.ascii.eqlIgnoreCase(name, language)) return row[1];
    };
    return plural_rules.oneOther;
}

/// The index in `items` of the best one for `locale`, each item's tag being `tagOf(item)`:
/// same language and territory, else the same language with no territory, else the
/// first of the same language. Null when none is of its language.
pub fn pick(
    comptime T: type,
    items: []const T,
    tagOf: *const fn (*const T) []const u8,
    locale: Locale,
) ?usize {
    var language_only: ?usize = null;
    var any_territory: ?usize = null;
    for (items, 0..) |*item, i| {
        const candidate: Locale = .parse(tagOf(item));
        if (!candidate.sameLanguage(locale)) continue;
        if (candidate.eql(locale)) return i;
        if (candidate.territory.len == 0) {
            if (language_only == null) language_only = i;
        } else if (any_territory == null) any_territory = i;
    }
    return language_only orelse any_territory;
}

/// Writes `template` with `{n}` replaced by `args[n]`; `{{` is a literal `{`, and a
/// reference past the end of `args` is written as is. The same as `field.render`, which
/// `term` does not import.
pub fn render(
    w: *std.Io.Writer,
    template: []const u8,
    args: []const []const u8,
) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        if (c == '{' and i + 1 < template.len and template[i + 1] == '{') {
            try w.writeByte('{');
            i += 2;
            continue;
        }
        if (c == '{') {
            const close = std.mem.indexOfScalarPos(u8, template, i, '}') orelse {
                try w.writeAll(template[i..]);
                return;
            };
            const index = std.fmt.parseUnsigned(usize, template[i + 1 .. close], 10) catch null;
            if (index != null and index.? < args.len) {
                try w.writeAll(args[index.?]);
            } else {
                try w.writeAll(template[i .. close + 1]);
            }
            i = close + 1;
            continue;
        }
        try w.writeByte(c);
        i += 1;
    }
}

const testing = std.testing;

test "Locale.parse" {
    const a: Locale = .parse("pt_BR.UTF-8");
    try testing.expectEqualStrings("pt", a.language);
    try testing.expectEqualStrings("BR", a.territory);
    const b: Locale = .parse("de@euro");
    try testing.expectEqualStrings("de", b.language);
    try testing.expectEqualStrings("", b.territory);
    const c: Locale = .parse("zh-Hans-CN");
    try testing.expectEqualStrings("Hans", c.territory);
    const d: Locale = .parse("de_DE@euro");
    try testing.expectEqualStrings("de", d.language);
    try testing.expectEqualStrings("DE", d.territory);
}

test detect {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expectEqual(null, detect(&environ));
    try environ.put("LANG", "fr_FR.UTF-8");
    try testing.expectEqualStrings("fr", detect(&environ).?.language);
    try environ.put("LC_MESSAGES", "de_AT");
    try testing.expectEqualStrings("de", detect(&environ).?.language);
    try environ.put("LC_ALL", "C.UTF-8");
    try testing.expectEqual(null, detect(&environ));
    try environ.put("LC_ALL", "");
    try testing.expectEqualStrings("AT", detect(&environ).?.territory);
}

test "plural rules" {
    const fr = pluralRuleFor("fr");
    try testing.expectEqual(0, fr(0));
    try testing.expectEqual(1, fr(2));
    const pl = pluralRuleFor("PL");
    try testing.expectEqual(1, pl(22));
    try testing.expectEqual(2, pl(12));
    try testing.expectEqual(2, pl(25));
    try testing.expectEqual(0, pluralRuleFor("ja")(7));
    try testing.expectEqual(1, pluralRuleFor("xx")(7));
}

test pick {
    const Tag = []const u8;
    const tags: []const Tag = &.{ "pt_PT", "pt", "pt_BR", "es_MX" };
    const itself = struct {
        fn tag(t: *const Tag) []const u8 {
            return t.*;
        }
    }.tag;
    try testing.expectEqual(2, pick(Tag, tags, itself, .parse("pt_BR")));
    try testing.expectEqual(1, pick(Tag, tags, itself, .parse("pt_AO")));
    try testing.expectEqual(3, pick(Tag, tags, itself, .parse("es")));
    try testing.expectEqual(null, pick(Tag, tags, itself, .parse("de")));
}

test render {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render(&out.writer, "{1} before {0}, {{literal}}, {9}, {x}", &.{ "a", "b" });
    try testing.expectEqualStrings("b before a, {literal}}, {9}, {x}", out.written());
}
