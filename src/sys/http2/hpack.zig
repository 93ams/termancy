//! HPACK, HTTP/2's header compression (RFC 7541), as a client needs it: `Decoder` for what the
//! server sends, with the table and the lists it can make bounded; and `encode`, which only
//! refers to the static table, so that it keeps nothing and no secret can be guessed from how
//! well it compresses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Header = std.http.Header;

/// The size of the table until the settings say otherwise (RFC 9113, 6.5.2), and here always.
pub const table_size = 4096;
/// What an entry counts for besides its name and value.
pub const overhead = 32;

/// Appendix A.
const static = [_]Header{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":path", .value = "/" },
    .{ .name = ":path", .value = "/index.html" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-charset", .value = "" },
    .{ .name = "accept-encoding", .value = "gzip, deflate" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "accept-ranges", .value = "" },
    .{ .name = "accept", .value = "" },
    .{ .name = "access-control-allow-origin", .value = "" },
    .{ .name = "age", .value = "" },
    .{ .name = "allow", .value = "" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "cache-control", .value = "" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-encoding", .value = "" },
    .{ .name = "content-language", .value = "" },
    .{ .name = "content-length", .value = "" },
    .{ .name = "content-location", .value = "" },
    .{ .name = "content-range", .value = "" },
    .{ .name = "content-type", .value = "" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "expect", .value = "" },
    .{ .name = "expires", .value = "" },
    .{ .name = "from", .value = "" },
    .{ .name = "host", .value = "" },
    .{ .name = "if-match", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "if-unmodified-since", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "max-forwards", .value = "" },
    .{ .name = "proxy-authenticate", .value = "" },
    .{ .name = "proxy-authorization", .value = "" },
    .{ .name = "range", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "refresh", .value = "" },
    .{ .name = "retry-after", .value = "" },
    .{ .name = "server", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = "strict-transport-security", .value = "" },
    .{ .name = "transfer-encoding", .value = "" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "vary", .value = "" },
    .{ .name = "via", .value = "" },
    .{ .name = "www-authenticate", .value = "" },
};

/// The length in bits of each byte's code, and of the end of a string's (Appendix B). The
/// code is canonical: the lengths say it all.
const code_lengths = [257]u8{
    13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28, 28, 28, 28, 28,
    28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28, 6,  10, 10, 12, 13, 6,  8,  11,
    10, 10, 8,  11, 8,  6,  6,  6,  5,  5,  5,  6,  6,  6,  6,  6,  6,  6,  7,  8,
    15, 6,  12, 10, 13, 6,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,
    7,  7,  7,  7,  7,  7,  7,  7,  8,  7,  8,  13, 19, 13, 14, 6,  15, 5,  6,  5,
    6,  5,  6,  6,  6,  5,  7,  7,  6,  6,  6,  5,  6,  7,  6,  5,  5,  6,  7,  7,
    7,  7,  7,  15, 11, 14, 13, 28, 20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23,
    23, 23, 24, 23, 24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
    22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23, 21, 21, 22, 21,
    23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23, 26, 26, 20, 19, 22, 23, 22, 25,
    26, 26, 26, 27, 27, 26, 24, 25, 19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26,
    28, 27, 27, 27, 20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
    26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26, 30,
};

const huffman: struct {
    /// The symbols by their codes.
    symbols: [257]u16,
    /// Of each length, how many codes there are.
    counts: [31]u16,
} = tables: {
    @setEvalBranchQuota(30_000);
    var symbols: [257]u16 = undefined;
    var counts: [31]u16 = @splat(0);
    var n = 0;
    for (1..31) |length| for (code_lengths, 0..) |of, symbol| {
        if (of != length) continue;
        symbols[n] = symbol;
        counts[length] += 1;
        n += 1;
    };
    break :tables .{ .symbols = symbols, .counts = counts };
};

pub const Error = error{InvalidHpack} || Allocator.Error;

pub const Decoder = struct {
    /// What the server may set the table to.
    limit: usize = table_size,
    max: usize = table_size,
    /// The names and values of the entries, the oldest first.
    bytes: [table_size]u8 = undefined,
    len: usize = 0,
    entries: [table_size / overhead]Entry = undefined,
    count: usize = 0,

    const Entry = struct { name: u16, value: u16 };

    pub const Fields = struct {
        list: []const Header,
        /// There were more than fit: `list` has the first ones.
        cut: bool,
    };

    /// The headers of one block, in `arena`, at most `max_list` bytes of them as RFC 9113
    /// counts them (6.5.2). All of the block is read, for the table to stay the server's.
    pub fn decode(d: *Decoder, arena: Allocator, block: []const u8, max_list: usize) Error!Fields {
        var list: std.ArrayList(Header) = .empty;
        var size: usize = 0;
        var cut = false;
        var r: Reader = .{ .bytes = block };
        while (r.bytes.len > 0) {
            const first = r.bytes[0];
            if (first & 0xe0 == 0x20) {
                // Only before the first header (4.2).
                if (list.items.len > 0 or cut) return error.InvalidHpack;
                const new = try r.int(5);
                if (new > d.limit) return error.InvalidHpack;
                d.max = new;
                d.evict(0);
                continue;
            }
            const h: Header, const stays = header: {
                if (first & 0x80 != 0) break :header .{ try d.at(try r.int(7)), false };
                const adds = first & 0x40 != 0;
                const index = try r.int(if (adds) 6 else 4);
                const name = if (index > 0) (try d.at(index)).name else try r.string(arena);
                const value = try r.string(arena);
                if (!adds) break :header .{ .{ .name = name, .value = value }, true };
                // The name may be of an entry that makes room for this one.
                const kept = try arena.dupe(u8, name);
                d.add(kept, value);
                break :header .{ .{ .name = kept, .value = value }, true };
            };
            size += h.name.len + h.value.len + overhead;
            if (size > max_list) cut = true;
            if (cut) continue;
            try list.append(arena, if (stays) .{
                .name = try d.own(arena, h.name),
                .value = h.value,
            } else .{
                .name = try d.own(arena, h.name),
                .value = try d.own(arena, h.value),
            });
        }
        return .{ .list = list.items, .cut = cut };
    }

    /// A copy of what is in the table, which changes.
    fn own(d: *const Decoder, arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
        const offset = @intFromPtr(text.ptr) -% @intFromPtr(&d.bytes);
        return if (offset < d.bytes.len) arena.dupe(u8, text) else text;
    }

    fn at(d: *const Decoder, index: usize) error{InvalidHpack}!Header {
        if (index == 0) return error.InvalidHpack;
        if (index <= static.len) return static[index - 1];
        const back = index - static.len;
        if (back > d.count) return error.InvalidHpack;
        const from = d.count - back;
        var start = d.len;
        for (d.entries[from..d.count]) |e| start -= e.name + e.value;
        const e = d.entries[from];
        const text = d.bytes[start..][0 .. e.name + e.value];
        return .{ .name = text[0..e.name], .value = text[e.name..] };
    }

    fn add(d: *Decoder, name: []const u8, value: []const u8) void {
        const size = name.len + value.len + overhead;
        d.evict(size);
        if (size > d.max) return;
        @memcpy(d.bytes[d.len..][0..name.len], name);
        @memcpy(d.bytes[d.len + name.len ..][0..value.len], value);
        d.len += name.len + value.len;
        d.entries[d.count] = .{ .name = @intCast(name.len), .value = @intCast(value.len) };
        d.count += 1;
    }

    /// Drops the oldest entries until `more` fits, or there are none.
    fn evict(d: *Decoder, more: usize) void {
        var gone: usize = 0;
        var len: usize = 0;
        while (gone < d.count and
            d.len - len + (d.count - gone) * overhead + more > d.max) : (gone += 1)
            len += d.entries[gone].name + d.entries[gone].value;
        if (gone == 0) return;
        @memmove(d.bytes[0 .. d.len - len], d.bytes[len..d.len]);
        @memmove(d.entries[0 .. d.count - gone], d.entries[gone..d.count]);
        d.len -= len;
        d.count -= gone;
    }
};

const Reader = struct {
    bytes: []const u8,

    fn byte(r: *Reader) error{InvalidHpack}!u8 {
        if (r.bytes.len == 0) return error.InvalidHpack;
        defer r.bytes = r.bytes[1..];
        return r.bytes[0];
    }

    /// A number in the low `bits` of a byte, and those after it (5.1).
    fn int(r: *Reader, bits: u3) error{InvalidHpack}!usize {
        const most = (@as(u32, 1) << bits) - 1;
        var value: u32 = try r.byte() & most;
        if (value < most) return value;
        // Up to 2 MiB, more than any frame has.
        for (0..3) |i| {
            const more = try r.byte();
            value += @as(u32, more & 0x7f) << @intCast(7 * i);
            if (more < 0x80) return value;
        }
        return error.InvalidHpack;
    }

    fn string(r: *Reader, arena: Allocator) Error![]const u8 {
        const coded = r.bytes.len > 0 and r.bytes[0] & 0x80 != 0;
        const len = try r.int(7);
        if (len > r.bytes.len) return error.InvalidHpack;
        defer r.bytes = r.bytes[len..];
        const bytes = r.bytes[0..len];
        return if (coded) decodeHuffman(arena, bytes) else arena.dupe(u8, bytes);
    }
};

fn decodeHuffman(arena: Allocator, bytes: []const u8) Error![]const u8 {
    // The shortest code has 5 bits.
    var out: std.ArrayList(u8) = try .initCapacity(arena, bytes.len * 8 / 5);
    var code: u32 = 0;
    var length: usize = 0;
    // Of the length: its first code, and the place of that one's symbol.
    var first: u32 = 0;
    var place: u32 = 0;
    for (bytes) |b| for (0..8) |i| {
        code = code << 1 | (b >> @intCast(7 - i) & 1);
        first <<= 1;
        length += 1;
        const count = huffman.counts[length];
        if (code - first < count) {
            const symbol = huffman.symbols[place + (code - first)];
            if (symbol == 256) return error.InvalidHpack;
            out.appendAssumeCapacity(@intCast(symbol));
            code = 0;
            length = 0;
            first = 0;
            place = 0;
            continue;
        }
        first += count;
        place += count;
    };
    // What is left is the start of the end's code: ones, fewer than eight.
    if (length > 7 or code != (@as(u32, 1) << @intCast(length)) - 1) return error.InvalidHpack;
    return out.items;
}

/// Writes one header, by its number where the static table has it. A `secret` one says that
/// nobody on the way may keep it in a table either (6.2.3).
pub fn encode(w: *Writer, h: Header, secret: bool) Writer.Error!void {
    var name: usize = 0;
    for (static, 1..) |entry, i| {
        if (!std.mem.eql(u8, entry.name, h.name)) continue;
        if (name == 0) name = i;
        if (std.mem.eql(u8, entry.value, h.value) and h.value.len > 0) return int(w, 0x80, 7, i);
    }
    try int(w, if (secret) 0x10 else 0, 4, name);
    if (name == 0) {
        try int(w, 0, 7, h.name.len);
        try w.writeAll(h.name);
    }
    try int(w, 0, 7, h.value.len);
    try w.writeAll(h.value);
}

/// Says that the table of what `encode` writes is empty and stays so, which is then right
/// whatever the server's settings are. Goes before the first header of a connection.
pub const no_table = "\x20";

fn int(w: *Writer, prefix: u8, comptime bits: u3, value: usize) Writer.Error!void {
    const most = (1 << bits) - 1;
    if (value < most) return w.writeByte(prefix | @as(u8, @intCast(value)));
    try w.writeByte(prefix | most);
    var rest = value - most;
    while (rest >= 0x80) : (rest >>= 7) try w.writeByte(@as(u8, @truncate(rest)) | 0x80);
    try w.writeByte(@intCast(rest));
}

const testing = std.testing;

inline fn times(comptime byte: u8, comptime n: usize) *const [n]u8 {
    return &@as([n]u8, @splat(byte));
}

fn fromHex(arena: Allocator, hex: []const u8) ![]const u8 {
    return std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);
}

fn expectList(expected: []const u8, list: []const Header) !void {
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    for (list) |h| try w.print("{s}: {s}\n", .{ h.name, h.value });
    try testing.expectEqualStrings(expected, w.buffered());
}

// Appendix C.4, C.5, and C.6.
test Decoder {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var requests: Decoder = .{};
    for ([_][]const u8{
        "828684418cf1e3c2e5f23a6ba0ab90f4ff",
        "828684be5886a8eb10649cbf",
        "828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf",
    }, [_][]const u8{
        ":method: GET\n:scheme: http\n:path: /\n:authority: www.example.com\n",
        ":method: GET\n:scheme: http\n:path: /\n:authority: www.example.com\n" ++
            "cache-control: no-cache\n",
        ":method: GET\n:scheme: https\n:path: /index.html\n:authority: www.example.com\n" ++
            "custom-key: custom-value\n",
    }) |hex, expected| {
        const got = try requests.decode(arena, try fromHex(arena, hex), 1000);
        try expectList(expected, got.list);
    }
    const first = "cache-control: private\ndate: Mon, 21 Oct 2013 20:13:21 GMT\n" ++
        "location: https://www.example.com\n";
    const answers = [_][]const u8{
        ":status: 302\n" ++ first,
        ":status: 307\n" ++ first,
        ":status: 200\ncache-control: private\ndate: Mon, 21 Oct 2013 20:13:22 GMT\n" ++
            "location: https://www.example.com\ncontent-encoding: gzip\n" ++
            "set-cookie: foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1\n",
    };
    for ([_][3][]const u8{ .{
        "4803333032580770726976617465611d4d6f6e2c203231204f637420323031332032303a3133" ++
            "3a323120474d546e1768747470733a2f2f7777772e6578616d706c652e636f6d",
        "4803333037c1c0bf",
        "88c1611d4d6f6e2c203231204f637420323031332032303a31333a323220474d54c05a04677a" ++
            "69707738666f6f3d4153444a4b48514b425a584f5157454f50495541585157454f49553b206d" ++
            "61782d6167653d333630303b2076657273696f6e3d31",
    }, .{
        "488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d" ++
            "29ad171863c78f0b97c8e9ae82ae43d3",
        "4883640effc1c0bf",
        "88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab77ad94e7821d" ++
            "d7f2e6c7b335dfdfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b106" ++
            "3d5007",
    } }) |blocks| {
        var d: Decoder = .{ .limit = 256, .max = 256 };
        for (blocks, answers) |hex, expected| {
            const got = try d.decode(arena, try fromHex(arena, hex), 1000);
            try testing.expect(!got.cut);
            try expectList(expected, got.list);
        }
        try testing.expectEqual(3, d.count);
        try testing.expectEqual(215, d.len + d.count * overhead);
    }
}

test "what is not HPACK, and what is too much" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{
        "\x80", // no index
        "\xbe", // an entry that is not there
        "\x00\x01", // cut off
        "\x82\x20", // a new size after a header
        "\x3f\xe2\x1f", // a size over the limit
        "\xff\xff\xff\xff\x00", // a number too long
        "\x00\x81\x18\x00", // padding that is not ones
        "\x00\x84\xff\xff\xff\xff\x00", // the end of the string in it
    }) |block| {
        var d: Decoder = .{};
        try testing.expectError(error.InvalidHpack, d.decode(arena, block, 1000));
    }
    // One entry, asked for again and again: the rest of the table is still right.
    var d: Decoder = .{};
    const bomb = "\x40\x01a\x7f\xe0\x06" ++ times('v', 991) ++ times(0xbe, 1000) ++
        "\x40\x01b\x01c";
    const got = try d.decode(arena, bomb, 4000);
    try testing.expect(got.cut);
    try testing.expectEqual(3, got.list.len);
    try expectList("b: c\n", (try d.decode(arena, "\xbe", 100)).list);
    // One larger than the table empties it.
    _ = try d.decode(arena, "\x40\x01a\x7f\x81\x1f" ++ times('v', 4096), 10_000);
    try testing.expectEqual(0, d.count);
}

test encode {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var out: Writer.Allocating = .init(state.allocator());
    const long = times('x', 300);
    for ([_]Header{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":path", .value = "/a.B/C" },
        .{ .name = "te", .value = "trailers" },
        .{ .name = "authorization", .value = long },
        .{ .name = "accept", .value = "" },
    }) |h| try encode(&out.writer, h, std.mem.eql(u8, h.name, "authorization"));
    try testing.expectStringStartsWith(out.written(), "\x83\x04\x06/a.B/C\x00\x02te\x08trailers" ++
        "\x1f\x08\x7f\xad\x01xx");
    var d: Decoder = .{};
    const back = try d.decode(state.allocator(), out.written(), 1000);
    try expectList(":method: POST\n:path: /a.B/C\nte: trailers\nauthorization: " ++ long ++
        "\naccept: \n", back.list);
}
