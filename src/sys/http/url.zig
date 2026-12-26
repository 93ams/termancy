//! The parts of a request's URL, percent-encoded: `path` fills a template, `query` writes a
//! struct's fields; and what a `Client` must know of a URL: its origin, and whether it stays
//! on this machine.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Uri = std.Uri;
const net = Io.net;
const oauth = @import("../security/oauth.zig");

/// A name-value pair of a query or a form.
pub const Param = oauth.Param;

pub const PathError = Allocator.Error || error{
    /// A value that is empty, or that makes a segment `.` or `..`, which would lead to
    /// another path than the template's.
    InvalidParameter,
};

/// `template` with each `{name}` replaced by that field of `params`, encoded so that it stays
/// one segment; in `{+name}` a `/` stays as it is (`projects/a/b`). A name without a field,
/// or a field without a name, is a compile error.
///
/// ```zig
/// // /shops/a%2Fb/orders/7
/// try path(arena, "/shops/{shop}/orders/{id}", .{ .shop = "a/b", .id = 7 })
/// ```
pub fn path(
    arena: Allocator,
    comptime template: []const u8,
    params: anytype,
) PathError![]const u8 {
    const names = @typeInfo(@TypeOf(params)).@"struct".field_names;
    comptime checkTemplate(template, names);
    var given: [names.len]Param = undefined;
    inline for (names, &given) |name, *param|
        param.* = .{ .name = name, .value = try text(arena, @field(params, name)) };
    return expand(arena, template, &given);
}

fn checkTemplate(comptime template: []const u8, comptime names: []const []const u8) void {
    @setEvalBranchQuota(10_000 + 200 * template.len * (names.len + 1));
    var used: [names.len]bool = @splat(false);
    var pieces = std.mem.splitScalar(u8, template, '{');
    _ = pieces.first();
    while (pieces.next()) |piece| {
        const end = std.mem.findScalar(u8, piece, '}') orelse
            @compileError("a { without a } in " ++ template);
        const name = std.mem.trimStart(u8, piece[0..end], "+");
        for (names, &used) |field, *found| {
            if (std.mem.eql(u8, field, name)) {
                found.* = true;
                break;
            }
        } else @compileError("no field for {" ++ name ++ "} of " ++ template);
    }
    for (names, used) |field, found|
        if (!found) @compileError("no {" ++ field ++ "} in " ++ template);
}

/// `path` for a template known only at run time, as in a table of an API's operations. A name
/// without a parameter, and a `{` without a `}`, are error.InvalidParameter too.
pub fn expand(
    arena: Allocator,
    template: []const u8,
    params: []const Param,
) PathError![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var pieces = std.mem.splitScalar(u8, template, '{');
    w.writeAll(pieces.first()) catch return error.OutOfMemory;
    while (pieces.next()) |piece| {
        const end = std.mem.findScalar(u8, piece, '}') orelse return error.InvalidParameter;
        const whole = piece[0] != '+';
        const name = piece[@intFromBool(!whole)..end];
        const value = for (params) |param| {
            if (std.mem.eql(u8, param.name, name)) break param.value;
        } else return error.InvalidParameter;
        if (value.len == 0) return error.InvalidParameter;
        if (whole) {
            oauth.writePercentEncoded(w, value) catch return error.OutOfMemory;
        } else {
            var segments = std.mem.splitScalar(u8, value, '/');
            while (segments.next()) |segment| {
                if (segment.len == 0) return error.InvalidParameter;
                oauth.writePercentEncoded(w, segment) catch return error.OutOfMemory;
                if (segments.peek() != null) w.writeByte('/') catch return error.OutOfMemory;
            }
        }
        w.writeAll(piece[end + 1 ..]) catch return error.OutOfMemory;
    }
    var segments = std.mem.splitScalar(u8, out.written(), '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, ".."))
            return error.InvalidParameter;
    }
    return out.written();
}

/// `a=1&b=2`: the fields of a struct, or a slice of `Param`, percent-encoded. A null field is
/// left out, a list is repeated (`tag=a&tag=b`; see `joined` for `tag=a,b`), an enum is its
/// tag's name, a struct within is `filter[name]=...`, and a type with a `format` method is
/// what that writes.
pub fn query(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    oauth.writeForm(&out.writer, try pairs(arena, value)) catch return error.OutOfMemory;
    return out.written();
}

/// `values` as one string, `separator` between them, for a parameter that takes a list in one
/// value (`style: form, explode: false` in OpenAPI, or its space- and pipe-delimited ones).
pub fn joined(
    arena: Allocator,
    values: anytype,
    separator: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (values, 0..) |value, i| {
        if (i > 0) try out.appendSlice(arena, separator);
        try out.appendSlice(arena, try text(arena, value));
    }
    return out.items;
}

/// The pairs `query` writes.
pub fn pairs(arena: Allocator, value: anytype) Allocator.Error![]const Param {
    const T = @TypeOf(value);
    if (comptime isSlice(T) and std.meta.Elem(T) == Param) return value;
    var list: std.ArrayList(Param) = .empty;
    inline for (@typeInfo(T).@"struct".field_names) |name|
        try append(arena, &list, name, @field(value, name));
    return list.items;
}

fn append(
    arena: Allocator,
    list: *std.ArrayList(Param),
    name: []const u8,
    value: anytype,
) Allocator.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .null => return,
        .optional => return if (value) |inner| append(arena, list, name, inner),
        else => {},
    }
    if (comptime isText(T)) return list.append(arena, .{
        .name = name,
        .value = try text(arena, value),
    });
    if (comptime isSlice(T)) {
        for (value) |item| try append(arena, list, name, item);
        return;
    }
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        const inner = try std.fmt.allocPrint(arena, "{s}[{s}]", .{ name, field });
        try append(arena, list, inner, @field(value, field));
    }
}

fn isSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => true,
        .pointer => |p| p.size == .slice or (p.size == .one and @typeInfo(p.child) == .array),
        else => false,
    };
}

/// Whether a value of `T` is one string, number, or name.
fn isText(comptime T: type) bool {
    if (isSlice(T)) return std.meta.Elem(T) == u8;
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => std.meta.hasMethod(T, "format"),
        else => true,
    };
}

fn text(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    const T = @TypeOf(value);
    if (comptime isSlice(T)) return if (@typeInfo(T) == .array) arena.dupe(u8, &value) else value;
    return switch (@typeInfo(T)) {
        .bool => if (value) "true" else "false",
        .@"enum", .enum_literal => @tagName(value),
        .int, .float, .comptime_int, .comptime_float => std.fmt.allocPrint(arena, "{d}", .{value}),
        else => std.fmt.allocPrint(arena, "{f}", .{value}),
    };
}

pub const ParseError = error{
    /// Not an absolute `http` or `https` URL, one with a user's name in it, or one with
    /// characters that a URL has only encoded.
    InvalidUrl,
};

/// Reads a URL a request can be sent to. It points into `url`.
pub fn parse(url: []const u8) ParseError!Uri {
    for (url) |c| if (!std.ascii.isGraphical(c) or std.mem.findScalar(u8, "\"<>\\^`{|}", c) != null)
        return error.InvalidUrl;
    const uri = Uri.parse(url) catch return error.InvalidUrl;
    if (std.http.Client.Protocol.fromUri(uri) == null) return error.InvalidUrl;
    if (!std.ascii.startsWithIgnoreCase(uri.scheme, "http")) return error.InvalidUrl; // `ws`
    if (uri.user != null or uri.password != null or uri.fragment != null) return error.InvalidUrl;
    var buffer: [net.HostName.max_len]u8 = undefined;
    _ = hostOf(uri, &buffer) orelse return error.InvalidUrl;
    return uri;
}

/// `reference`, as from a `Location` or `Link` header of the answer from `base`, as an
/// absolute URL without a fragment.
pub fn resolve(
    arena: Allocator,
    base: []const u8,
    reference: []const u8,
) (Allocator.Error || ParseError)![]const u8 {
    for (reference) |c| if (!std.ascii.isGraphical(c)) return error.InvalidUrl;
    const buffer = try arena.alloc(u8, base.len + 2 * reference.len + 2);
    @memcpy(buffer[0..reference.len], reference);
    var rest = buffer;
    const from = try parse(base);
    var uri = from.resolveInPlace(reference.len, &rest) catch return error.InvalidUrl;
    uri.scheme = try std.ascii.allocLowerString(arena, uri.scheme); // as `std.http` wants it
    if (uri.user != null or uri.password != null) return error.InvalidUrl;
    const url = try std.fmt.allocPrint(arena, "{f}", .{uri.fmt(.{
        .scheme = true,
        .authority = true,
        .path = true,
        .query = true,
    })});
    _ = try parse(url);
    return url;
}

/// Whether `a` and `b`, which `parse` took, are of one scheme, host, and port.
pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    const x = parse(a) catch return false;
    const y = parse(b) catch return false;
    var x_buffer: [net.HostName.max_len]u8 = undefined;
    var y_buffer: [net.HostName.max_len]u8 = undefined;
    return isHttps(x) == isHttps(y) and portOf(x) == portOf(y) and
        std.ascii.eqlIgnoreCase(hostOf(x, &x_buffer).?, hostOf(y, &y_buffer).?);
}

/// Whether secrets may go there: over https, or no further than this machine.
pub fn isPrivate(uri: Uri) bool {
    if (isHttps(uri)) return true;
    var buffer: [net.HostName.max_len]u8 = undefined;
    const host = hostOf(uri, &buffer) orelse return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    const bare = std.mem.trim(u8, host, "[]");
    const address = net.IpAddress.parse(bare, 0) catch return false;
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &net.Ip6Address.loopback(0).bytes),
    };
}

pub fn isHttps(uri: Uri) bool {
    return std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

fn portOf(uri: Uri) u16 {
    return uri.port orelse if (isHttps(uri)) 443 else 80;
}

fn hostOf(uri: Uri, buffer: []u8) ?[]const u8 {
    const host = (uri.host orelse return null).toRaw(buffer) catch return null;
    return if (host.len == 0) null else host;
}

const testing = std.testing;

const Fixture = struct {
    state: std.heap.ArenaAllocator = .init(testing.allocator),

    fn deinit(f: *Fixture) void {
        f.state.deinit();
    }
};

test path {
    var f: Fixture = .{};
    defer f.deinit();
    const arena = f.state.allocator();
    try testing.expectEqualStrings("/a/x%2Fy%3Fz%20%25/7", try path(arena, "/a/{name}/{id}", .{
        .id = @as(u32, 7),
        .name = "x/y?z %",
    }));
    const order: []const u8 = "n/1";
    const Kind = enum { @"in-use" };
    try testing.expectEqualStrings("/v1/p/n/1:cancel?k=in-use", try path(
        arena,
        "/v1/{+name}:cancel?k={kind}",
        .{ .name = "p/" ++ order[0..3].*, .kind = Kind.@"in-use" },
    ));
    try testing.expectEqualStrings("/orders", try path(arena, "/orders", .{}));
    try testing.expectEqualStrings("/a...", try path(arena, "/{x}", .{ .x = "a..." }));
    for ([_][]const u8{ "", ".", ".." }) |bad|
        try testing.expectError(error.InvalidParameter, path(arena, "/a/{x}", .{ .x = bad }));
    for ([_][]const u8{ "a//b", "a/../b", "/a", "a/" }) |bad|
        try testing.expectError(error.InvalidParameter, path(arena, "/a/{+x}", .{ .x = bad }));

    const params = [_]Param{.{ .name = "a b", .value = "1/2" }};
    try testing.expectEqualStrings("/x/1%2F2", try expand(arena, "/x/{a b}", &params));
    for ([_][]const u8{ "/{b}", "/{a b", "/{" }) |bad|
        try testing.expectError(error.InvalidParameter, expand(arena, bad, &params));
}

test query {
    var f: Fixture = .{};
    defer f.deinit();
    const arena = f.state.allocator();
    const State = enum { open, closed };
    const Query = struct {
        q: []const u8,
        page: ?u32 = null,
        limit: ?u32 = null,
        tag: []const []const u8 = &.{},
        state: State = .open,
        draft: bool = false,
        @"sort[by]": ?[]const u8 = null,
        created: ?struct { gte: ?u32 = null, lt: ?u32 = null } = null,
        ratio: ?f64 = null,
    };
    try testing.expectEqualStrings(
        "q=a%26b%20%C3%A4&limit=10&tag=x&tag=y%2Cz&state=closed&draft=true&sort%5Bby%5D=id" ++
            "&created%5Bgte%5D=5&ratio=0.5",
        try query(arena, Query{
            .q = "a&b ä",
            .limit = 10,
            .tag = &.{ "x", "y,z" },
            .state = .closed,
            .draft = true,
            .@"sort[by]" = "id",
            .created = .{ .gte = 5 },
            .ratio = 0.5,
        }),
    );
    try testing.expectEqualStrings("", try query(arena, .{}));
    const list = [_]Param{ .{ .name = "a", .value = "1" }, .{ .name = "a", .value = "2" } };
    try testing.expectEqualStrings("a=1&a=2", try query(arena, @as([]const Param, &list)));
    const ids = [_]u8{ 1, 2, 3 };
    try testing.expectEqualStrings("1,2,3", try joined(arena, ids[0..].*, ","));
    try testing.expectEqualStrings("a|b", try joined(arena, &[_][]const u8{ "a", "b" }, "|"));
}

test resolve {
    var f: Fixture = .{};
    defer f.deinit();
    const arena = f.state.allocator();
    const base = "https://h.test/v1/orders?page=1";
    for ([_][2][]const u8{
        .{ "?page=2", "https://h.test/v1/orders?page=2" },
        .{ "/x?a=b#c", "https://h.test/x?a=b" },
        .{ "../y", "https://h.test/y" },
        .{ "z", "https://h.test/v1/z" },
        .{ "//other.test/z", "https://other.test/z" },
        .{ "HTTP://other.test:81", "http://other.test:81/" },
    }) |case| try testing.expectEqualStrings(case[1], try resolve(arena, base, case[0]));
    for ([_][]const u8{
        "a b", "\x00", "ftp://h.test/", "https://u:p@h.test/", "https:///x", "ws://h.test/", "a\"b",
    }) |bad| try testing.expectError(error.InvalidUrl, resolve(arena, base, bad));
}

test sameOrigin {
    try testing.expect(sameOrigin("https://H.test/a", "https://h.test:443/b?c"));
    try testing.expect(sameOrigin("http://[::1]:80/", "http://[::1]/"));
    for ([_][]const u8{
        "http://h.test/", "https://h.test:444/", "https://a.h.test/", "https://test/", "h.test", "",
    }) |other| try testing.expect(!sameOrigin("https://h.test/a", other));
}

test isPrivate {
    for ([_][]const u8{
        "https://h.test",
        "http://localhost:1",
        "http://127.0.0.1/",
        "http://127.9.9.9",
        "http://[::1]:8",
    }) |url| try testing.expect(isPrivate(try parse(url)));
    for ([_][]const u8{
        "http://h.test",
        "http://localhost.h.test",
        "http://a.localhost",
        "http://128.0.0.1",
        "http://[::2]",
        "http://127.0.0.1.h.test",
    }) |url| try testing.expect(!isPrivate(try parse(url)));
}
