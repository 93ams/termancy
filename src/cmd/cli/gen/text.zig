//! An API description's prose, made fit to show: its control characters could drive a
//! terminal, and its HTML is noise there.

const std = @import("std");
const sys = @import("sys");
const Allocator = std.mem.Allocator;

/// `text` without control characters, characters that reorder the line, what is not UTF-8,
/// and the tags of simple HTML. Line feeds stay.
pub fn clean(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '<') if (tagEnd(text[i..])) |len| {
            i += len;
            continue;
        };
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const c = std.unicode.utf8Decode(text[i..][0..len]) catch {
            i += 1;
            continue;
        };
        if (c == '\t') {
            out.appendAssumeCapacity(' ');
        } else if (c == '\n' or !isHidden(c)) out.appendSliceAssumeCapacity(text[i..][0..len]);
        i += len;
    }
    return std.mem.trim(u8, out.items, " \n");
}

/// Whether `c` controls a terminal, or how the text around it is shown.
pub fn isHidden(c: u21) bool {
    return sys.plain.isUnsafe(c) or switch (c) {
        // Not seen at all.
        0x200b...0x200f, 0x2060...0x206f, 0xfeff => true,
        0xe0000...0xe007f, 0xfff9...0xfffb => true,
        else => false,
    };
}

/// The length of the HTML tag that `text` starts with, if it is one of prose's.
fn tagEnd(text: []const u8) ?usize {
    const end = std.mem.findScalar(u8, text[0..@min(text.len, 300)], '>') orelse return null;
    const name = std.mem.trimStart(u8, text[1..end], "/");
    const len = for (name, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c)) break i;
    } else name.len;
    const tags = [_][]const u8{
        "p",  "a",  "br", "b",  "i",    "em",    "strong", "code", "pre", "ul", "ol",
        "li", "h1", "h2", "h3", "span", "div",   "table",  "tr",   "td",  "th", "tbody",
        "hr", "dl", "dt", "dd", "img",  "thead",
    };
    for (tags) |tag| if (std.ascii.eqlIgnoreCase(tag, name[0..len])) return end + 1;
    return null;
}

/// The first paragraph of a cleaned text on one line, of at most about `max` bytes.
pub fn line(arena: Allocator, cleaned: []const u8, max: usize) Allocator.Error![]const u8 {
    const paragraph = cleaned[0 .. std.mem.find(u8, cleaned, "\n\n") orelse cleaned.len];
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, paragraph, " \n");
    while (words.next()) |word| {
        if (out.items.len + word.len > max) {
            if (out.items.len == 0) return ""; // one endless word
            try out.appendSlice(arena, "...");
            break;
        }
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
    }
    return out.items;
}

/// The first sentence, without its full stop, for a list of commands.
pub fn summary(arena: Allocator, cleaned: []const u8) Allocator.Error![]const u8 {
    const whole = try line(arena, cleaned, 160);
    const end = std.mem.find(u8, whole, ". ") orelse whole.len;
    const first = std.mem.trimStart(u8, whole[0..end], "# ");
    return if (std.mem.endsWith(u8, first, ".") and !std.mem.endsWith(u8, first, "..."))
        first[0 .. first.len - 1]
    else
        first;
}

const testing = std.testing;

test clean {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectEqualStrings(
        "Pay [31mnow\n\n1 < 2 gr\u{fc}n x",
        try clean(arena, "<p>Pay \x1b[31m<a href=\"x\">now</a></p>\n\n" ++
            "1 < 2 gr\u{fc}n\u{202e}\xff\tx\r\n"),
    );
    try testing.expectEqualStrings("List<Pet>", try clean(arena, "List<Pet>"));
    try testing.expectEqualStrings("One two", try summary(arena, "One\n two. Three.\n\nFour"));
    try testing.expectEqualStrings("aa...", try line(arena, "aa bbbbbb", 6));
}
