//! `.gitignore` files: what their patterns match, as git does it. `walk` applies them to a
//! directory tree; here is the matching alone, which touches no files.
//!
//! ```zig
//! var rules: sys.gitignore.Rules = try .parse(gpa, "*.log\n!keep.log\n/out/\n");
//! defer rules.deinit(gpa);
//! rules.ignores("src/a.log", .file, .{}); // true
//! rules.ignores("out/bin/app", .file, .{}); // true: its directory is ignored
//! ```
//!
//! Paths are relative to the directory of the file the rules came from, with `/` between
//! names on every OS and none at either end. Checked against git itself by `walk`'s tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ascii = std.ascii;

/// What a path is, as far as a pattern such as `out/` cares. A symbolic link to a
/// directory is a `file` to git.
pub const Kind = enum { file, directory };

/// How paths are compared.
pub const Case = struct {
    /// Ignore the case of ASCII letters, as git does where `core.ignorecase` is set.
    ignore_case: bool = false,
};

/// What rules say about a path.
pub const Verdict = enum {
    ignored,
    /// By a pattern that starts with `!`.
    included,
};

/// One line of a `.gitignore`.
pub const Pattern = struct {
    /// The pattern without its `!`, its leading `/`, and its trailing `/`. Part of the line.
    glob: []const u8,
    /// The length of the start of `glob` that holds no `*`, `?`, `[`, or backslash.
    literal: usize,
    /// `!`: a match includes what an earlier pattern ignored.
    negated: bool,
    /// Ended in `/`: matches directories only.
    only_directories: bool,
    /// Held a `/` elsewhere: matches the whole path, not just its last name.
    whole_path: bool,

    /// The pattern on `line`, which holds no line break; null for a blank line, a comment,
    /// and a pattern that names nothing (`/`).
    pub fn parse(line: []const u8) ?Pattern {
        // git reads a C string.
        const text = line[0 .. std.mem.indexOfScalar(u8, line, 0) orelse line.len];
        if (std.mem.startsWith(u8, text, "#")) return null;
        var glob = trimSpaces(text);
        const negated = std.mem.startsWith(u8, glob, "!");
        if (negated) glob = glob[1..];
        const only_directories = std.mem.endsWith(u8, glob, "/");
        if (only_directories) glob = glob[0 .. glob.len - 1];
        const whole_path = std.mem.indexOfScalar(u8, glob, '/') != null;
        if (std.mem.startsWith(u8, glob, "/")) glob = glob[1..];
        if (glob.len == 0) return null;
        return .{
            .glob = glob,
            .literal = std.mem.indexOfAny(u8, glob, "*?[\\") orelse glob.len,
            .negated = negated,
            .only_directories = only_directories,
            .whole_path = whole_path,
        };
    }

    /// Whether the pattern matches `path` itself. What is inside a matched directory is
    /// not matched; `Rules.ignores` looks at the directories above a path too.
    pub fn matches(p: *const Pattern, path: []const u8, kind: Kind, case: Case) bool {
        if (p.only_directories and kind != .directory) return false;
        if (!p.whole_path) {
            const slash = std.mem.lastIndexOfScalar(u8, path, '/');
            const name = if (slash) |i| path[i + 1 ..] else path;
            if (p.literal == p.glob.len) return equal(p.glob, name, case);
            return wildmatch(p.glob, name, .{ .slashes = false, .ignore_case = case.ignore_case });
        }
        // git compares the literal start apart from the rest, which is then a pattern of
        // its own: in `foo**/bar`, its `**` counts as at the start of a name.
        if (path.len < p.literal) return false;
        if (!equal(p.glob[0..p.literal], path[0..p.literal], case)) return false;
        const rest = path[p.literal..];
        return wildmatch(p.glob[p.literal..], rest, .{ .ignore_case = case.ignore_case });
    }
};

/// `line` without the spaces at its end, but for one after a backslash (`name\ `).
fn trimSpaces(line: []const u8) []const u8 {
    var end: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) switch (line[i]) {
        ' ' => {},
        '\\' => {
            // A lone backslash at the end keeps the spaces before it, as git does.
            i += 1;
            end = @min(i + 1, line.len);
        },
        else => end = i + 1,
    };
    return line[0..end];
}

/// The patterns of one file.
pub const Rules = struct {
    /// The file's bytes, which `patterns` point into.
    text: []const u8,
    patterns: []const Pattern,

    /// No rules.
    pub const empty: Rules = .{ .text = "", .patterns = &.{} };

    /// The rules in a file's `bytes`, which are copied. Any bytes are valid: a pattern git
    /// would never match (an unclosed `[`) matches nothing here either.
    pub fn parse(gpa: Allocator, bytes: []const u8) Allocator.Error!Rules {
        const text = try gpa.dupe(u8, bytes);
        errdefer gpa.free(text);
        return own(gpa, text);
    }

    /// `parse` that takes over `text`, allocated with `gpa`, unless it fails.
    pub fn own(gpa: Allocator, text: []const u8) Allocator.Error!Rules {
        var patterns: std.ArrayList(Pattern) = .empty;
        errdefer patterns.deinit(gpa);
        const byte_order_mark = "\xef\xbb\xbf";
        const start = if (std.mem.startsWith(u8, text, byte_order_mark)) byte_order_mark.len else 0;
        var lines = std.mem.splitScalar(u8, text[start..], '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            if (Pattern.parse(line)) |pattern| try patterns.append(gpa, pattern);
        }
        return .{ .text = text, .patterns = try patterns.toOwnedSlice(gpa) };
    }

    /// Frees the rules.
    pub fn deinit(r: *Rules, gpa: Allocator) void {
        gpa.free(r.text);
        gpa.free(r.patterns);
        r.* = .empty;
    }

    /// What the last pattern that matches `path` itself says; null when none does, so that
    /// a file with less precedence may.
    pub fn verdict(r: *const Rules, path: []const u8, kind: Kind, case: Case) ?Verdict {
        var i = r.patterns.len;
        while (i > 0) {
            i -= 1;
            const pattern = &r.patterns[i];
            if (pattern.matches(path, kind, case)) {
                return if (pattern.negated) .included else .ignored;
            }
        }
        return null;
    }

    /// Whether `path` is ignored: itself, or a directory it is in, out of which no pattern
    /// can include it again.
    pub fn ignores(r: *const Rules, path: []const u8, kind: Kind, case: Case) bool {
        for (path, 0..) |c, i| {
            if (c == '/' and r.verdict(path[0..i], .directory, case) == .ignored) return true;
        }
        return r.verdict(path, kind, case) == .ignored;
    }
};

/// How `wildmatch` matches.
pub const Options = struct {
    /// `*`, `?`, and `[...]` stop at `/`, and `**` as a whole name matches any number of
    /// names. Else `/` is a character like any other.
    slashes: bool = true,
    ignore_case: bool = false,
};

/// Whether all of `text` matches `pattern`, as git's `wildmatch`: `*`, `?`, `[a-z]`,
/// `[!a-z]`, `[[:alpha:]]`, `**`, and `\` before a character meant as it is. Takes no
/// memory and time at most proportional to `pattern.len` times `text.len` squared.
pub fn wildmatch(pattern: []const u8, text: []const u8, options: Options) bool {
    var steps: usize = 0;
    return wildmatchCounting(pattern, text, options, &steps);
}

/// Where to go on when what follows a `*` or `**` did not match.
const Retry = struct {
    /// What follows it in the pattern.
    pattern: usize,
    /// How far it reaches in the text so far.
    text: usize,
    /// `**/`: reaches from one `/` to the next.
    names: bool = false,
};

/// `wildmatch`, adding to `steps` once for each character of the pattern it looked at.
pub fn wildmatchCounting(
    pattern: []const u8,
    text: []const u8,
    options: Options,
    steps: *usize,
) bool {
    // Only the last `*` of a name and the last `**` are ever tried again: that an earlier
    // one reached further would leave less text for the same rest of the pattern.
    var star: ?Retry = null;
    var stars: ?Retry = null;
    var p: usize = 0;
    var t: usize = 0;
    while (true) {
        steps.* += 1;
        if (p == pattern.len) {
            if (t == text.len) return true;
        } else if (pattern[p] == '*') {
            const begin = p;
            while (p < pattern.len and pattern[p] == '*') p += 1;
            const rest = pattern[p..];
            const whole_name = p - begin > 1 and (begin == 0 or pattern[begin - 1] == '/') and
                (rest.len == 0 or rest[0] == '/' or std.mem.startsWith(u8, rest, "\\/"));
            if (options.slashes and !whole_name) {
                if (rest.len == 0) {
                    if (std.mem.indexOfScalar(u8, text[t..], '/') == null) return true;
                } else {
                    star = .{ .pattern = p, .text = t };
                    continue;
                }
            } else {
                if (rest.len == 0) return true;
                star = null;
                const names = options.slashes and rest[0] == '/';
                if (names) p += 1; // no name at all is a match too
                stars = .{ .pattern = p, .text = t, .names = names };
                continue;
            }
        } else {
            // Whatever a `*` takes besides leaves even less.
            if (t == text.len) return false;
            const c = if (options.ignore_case) ascii.toLower(text[t]) else text[t];
            const is_slash = options.slashes and c == '/';
            const matched = switch (pattern[p]) {
                '?' => !is_slash,
                '[' => class: {
                    const set = matchSet(pattern[p..], c, options.ignore_case) orelse return false;
                    p += set.len - 1;
                    break :class set.matched and !is_slash;
                },
                '\\' => escape: {
                    p += 1;
                    if (p == pattern.len) return false;
                    break :escape pattern[p] == c;
                },
                else => |want| c == if (options.ignore_case) ascii.toLower(want) else want,
            };
            if (matched) {
                // A `*` before it must end where it did.
                if (is_slash) star = null;
                p += 1;
                t += 1;
                continue;
            }
        }
        if (star) |*s| {
            if (s.text < text.len and text[s.text] != '/') {
                s.text += 1;
                p = s.pattern;
                t = s.text;
                continue;
            }
            star = null;
        }
        const s = if (stars) |*s| s else return false;
        if (s.names) {
            const slash = std.mem.indexOfScalarPos(u8, text, s.text, '/') orelse return false;
            s.text = slash + 1;
        } else {
            if (s.text == text.len) return false;
            s.text += 1;
        }
        p = s.pattern;
        t = s.text;
    }
}

/// Matches `c` against the `[...]` that `pattern` starts with; null when it is not closed
/// or names an unknown class, so that the whole pattern matches nothing. `c` is in lower
/// case when `fold`; the set's own characters are then taken as they are, as git does.
fn matchSet(pattern: []const u8, c: u8, fold: bool) ?struct { matched: bool, len: usize } {
    var i: usize = 1;
    const negated = i < pattern.len and (pattern[i] == '!' or pattern[i] == '^');
    if (negated) i += 1;
    var matched = false;
    var previous: u8 = 0;
    var first = true;
    while (true) : (i += 1) {
        if (i >= pattern.len) return null;
        const at = pattern[i];
        // A `]` right at the start is one of the characters.
        if (at == ']' and !first) break;
        first = false;
        if (at == '\\') {
            i += 1;
            if (i >= pattern.len) return null;
            if (c == pattern[i]) matched = true;
            previous = pattern[i];
        } else if (at == '-' and previous != 0 and i + 1 < pattern.len and pattern[i + 1] != ']') {
            i += 1;
            if (pattern[i] == '\\') {
                i += 1;
                if (i >= pattern.len) return null;
            }
            const last = pattern[i];
            if (c >= previous and c <= last) matched = true;
            if (fold and ascii.isLower(c)) {
                const upper = ascii.toUpper(c);
                if (upper >= previous and upper <= last) matched = true;
            }
            previous = 0;
        } else if (at == '[' and i + 1 < pattern.len and pattern[i + 1] == ':') {
            const name_start = i + 2;
            const close = std.mem.indexOfScalarPos(u8, pattern, name_start, ']') orelse return null;
            if (close == name_start or pattern[close - 1] != ':') {
                // Not `[:name:]`: the `[` is one of the characters.
                if (c == '[') matched = true;
                previous = '[';
                continue;
            }
            const name = pattern[name_start .. close - 1];
            if (inClass(name, c, fold) orelse return null) matched = true;
            i = close;
            previous = 0;
        } else {
            if (c == at) matched = true;
            previous = at;
        }
    }
    return .{ .matched = matched != negated, .len = i + 1 };
}

fn inClass(name: []const u8, c: u8, fold: bool) ?bool {
    const Class = enum {
        alnum,
        alpha,
        blank,
        cntrl,
        digit,
        graph,
        lower,
        print,
        punct,
        space,
        upper,
        xdigit,
    };
    return switch (std.meta.stringToEnum(Class, name) orelse return null) {
        .alnum => ascii.isAlphanumeric(c),
        .alpha => ascii.isAlphabetic(c),
        .blank => c == ' ' or c == '\t',
        .cntrl => ascii.isControl(c),
        .digit => ascii.isDigit(c),
        .graph => ascii.isPrint(c) and c != ' ',
        .lower => ascii.isLower(c),
        .print => ascii.isPrint(c),
        .punct => ascii.isPrint(c) and c != ' ' and !ascii.isAlphanumeric(c),
        // git's own: not vertical tab and form feed.
        .space => std.mem.indexOfScalar(u8, " \t\r\n", c) != null,
        .upper => ascii.isUpper(c) or (fold and ascii.isLower(c)),
        .xdigit => ascii.isHex(c),
    };
}

fn equal(a: []const u8, b: []const u8, case: Case) bool {
    return if (case.ignore_case) ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

const testing = std.testing;

test wildmatch {
    const Test = struct { []const u8, []const u8, bool };
    for ([_]Test{
        .{ "foo", "foo", true },           .{ "foo", "fo", false },
        .{ "", "", true },                 .{ "", "a", false },
        .{ "*", "", true },                .{ "*", "a/b", false },
        .{ "**", "a/b", true },            .{ "*a*b*", "xaxbx", true },
        .{ "*a*b*", "xbxax", false },      .{ "f?o", "f/o", false },
        .{ "f[/]o", "f/o", false },        .{ "f[^x]o", "f/o", false },
        .{ "**/foo", "foo", true },        .{ "**/foo", "a/b/foo", true },
        .{ "**/foo", "xfoo", false },      .{ "a/**/b", "a/b", true },
        .{ "a/**/b", "a/x/y/b", true },    .{ "a/**/b", "axb", false },
        .{ "a/**", "a/b/c", true },        .{ "a/**", "a", false },
        .{ "a**b", "a/b", false },         .{ "a**b", "axyb", true },
        .{ "a/*/c", "a/b/c", true },       .{ "a/*/c", "a/b/d/c", false },
        .{ "a/***/c", "a/b/d/c", true },   .{ "**\\/c", "a/c", true },
        .{ "**\\/c", "c", false },         .{ "\\*", "*", true },
        .{ "\\*", "a", false },            .{ "a\\", "a", false },
        .{ "a\\", "a\\", false },          .{ "[a-c]", "b", true },
        .{ "[!a-c]", "b", false },         .{ "[^a-c]", "d", true },
        .{ "[]]", "]", true },             .{ "[]-]", "-", true },
        .{ "[a-]", "-", true },            .{ "[\\]]", "]", true },
        .{ "[a", "a", false },             .{ "[", "[", false },
        .{ "[[:digit:]x]", "7", true },    .{ "[[:digit:]x]", "y", false },
        .{ "[[:nope:]]", "n", false },     .{ "[[:digit]", "[", true },
        .{ "[c-a]", "b", false },          .{ "**/a*/**/b", "x/ab/y/b", true },
        .{ "**/*b/c", "a/xb/yb/c", true }, .{ "x*/**/", "xy/", true },
    }) |case| {
        errdefer std.debug.print("{s} on {s}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], wildmatch(case[0], case[1], .{}));
    }
    try testing.expect(wildmatch("a*c", "a/b/c", .{ .slashes = false }));
    try testing.expect(wildmatch("[A-C]x", "BX", .{ .ignore_case = true }));
    try testing.expect(!wildmatch("[A-C]x", "BX", .{}));
    try testing.expect(wildmatch("[[:upper:]]", "b", .{ .ignore_case = true }));
}

test "patterns that backtrack in every `*` and `**` stay cheap" {
    var pattern: [200]u8 = undefined;
    var text: [400]u8 = undefined;
    for ([_][2][]const u8{
        .{ "*a", "a" },  .{ "**/a/", "a/" },     .{ "**/*a/", "a/" }, .{ "*[a]", "a" },
        .{ "**/", "a" }, .{ "**/*a*", "aaaa/" }, .{ "?*", "aa" },     .{ "*a/**/", "aa/" },
    }) |repeat| {
        for (&pattern, 0..) |*c, i| c.* = repeat[0][i % repeat[0].len];
        for (&text, 0..) |*c, i| c.* = repeat[1][i % repeat[1].len];
        pattern[pattern.len - 1] = 'b';
        var steps: usize = 0;
        _ = wildmatchCounting(&pattern, &text, .{}, &steps);
        try testing.expect(steps <= 4 * pattern.len * text.len);
    }
}

fn expectParsed(line: []const u8, expected: ?Pattern) !void {
    const got = Pattern.parse(line);
    errdefer std.debug.print("{s}: {any}\n", .{ line, got });
    const want = expected orelse return testing.expectEqual(null, got);
    try testing.expectEqualStrings(want.glob, got.?.glob);
    try testing.expectEqual(want.literal, got.?.literal);
    try testing.expectEqual(want.negated, got.?.negated);
    try testing.expectEqual(want.only_directories, got.?.only_directories);
    try testing.expectEqual(want.whole_path, got.?.whole_path);
}

test Pattern {
    for ([_][]const u8{ "", "   ", "#x", "/", "!", "!/", "//" }) |none| {
        try expectParsed(none, null);
    }
    const plain: Pattern = .{
        .glob = "a",
        .literal = 1,
        .negated = false,
        .only_directories = false,
        .whole_path = false,
    };
    var want = plain;
    for ([_][]const u8{ "a", "a  ", "a\x00b" }) |line| try expectParsed(line, want);
    want.whole_path = true;
    try expectParsed("/a", want);
    want.negated = true;
    want.only_directories = true;
    try expectParsed("!/a/ ", want);
    want = plain;
    want.glob = "\\#a\\ ";
    want.literal = 0;
    try expectParsed("\\#a\\   ", want);
    want.glob = "a\t";
    want.literal = 2;
    try expectParsed("a\t", want);
}

test Rules {
    const gpa = testing.allocator;
    var rules: Rules = try .parse(
        gpa,
        "\xef\xbb\xbf*.log\r\n!keep.log\r\n# no\r\n/out/\r\ndocs/*.html\r\nbuild\r\n!build/x",
    );
    defer rules.deinit(gpa);
    const Test = struct { []const u8, Kind, bool };
    for ([_]Test{
        .{ "a.log", .file, true },          .{ "src/a.log", .file, true },
        .{ "src/keep.log", .file, false },  .{ "out", .file, false },
        .{ "out", .directory, true },       .{ "out/a/b", .file, true },
        .{ "src/out", .directory, false },  .{ "docs/a.html", .file, true },
        .{ "docs/a/b.html", .file, false }, .{ "x/docs/a.html", .file, false },
        .{ "build/x", .file, true }, // its directory is ignored
        .{ "A.LOG", .file, false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectEqual(case[2], rules.ignores(case[0], case[1], .{}));
    }
    try testing.expect(rules.ignores("A.LOG", .file, .{ .ignore_case = true }));
    try testing.expectEqual(.included, rules.verdict("build/x", .file, .{}).?);
    try testing.expectEqual(null, rules.verdict("a.txt", .file, .{}));
}

test "running out of memory while parsing leaks nothing" {
    const Run = struct {
        fn run(gpa: Allocator) !void {
            var rules: Rules = try .parse(gpa, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\n");
            rules.deinit(gpa);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}
