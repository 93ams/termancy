//! What the tests put in place of the issuer, the browser, and the keychain.

const std = @import("std");
const Io = std.Io;
const cfg = @import("cfg");

pub var issuer: []const u8 = "";
/// As of a description with `deviceAuthorization` alone.
pub var is_device_only = false;
/// Where the browser was sent.
pub var visited: []const u8 = "";
pub var arena: std.mem.Allocator = undefined;
/// By service and account.
pub var secrets: std.StringArrayHashMapUnmanaged([]const u8) = .empty;

pub fn configure(login: anytype) !void {
    if (is_device_only) {
        const p = &login.provider;
        p.issuer = null;
        p.device_url = try std.mem.concat(arena, u8, &.{ issuer, "/device" });
        p.token_url = try std.mem.concat(arena, u8, &.{ issuer, "/token" });
    } else login.provider.issuer = issuer;
    login.opener = .{ .open = visit };
    login.store = .{ .os = .linux, .runner = .{ .run = keychain } };
}

/// The user agrees at once.
fn visit(_: ?*anyopaque, io: Io, url: []const u8) anyerror!void {
    visited = try arena.dupe(u8, url);
    const back = try std.fmt.allocPrint(arena, "{s}?code=c&state={s}", .{
        std.Uri.percentDecodeInPlace(try arena.dupe(u8, param("redirect_uri").?)),
        param("state").?,
    });
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    _ = try client.fetch(.{ .location = .{ .url = back } });
}

pub fn param(name: []const u8) ?[]const u8 {
    const start = (std.mem.findScalar(u8, visited, '?') orelse return null) + 1;
    var pairs = std.mem.splitScalar(u8, visited[start..], '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

/// In place of `secret-tool`.
fn keychain(
    _: ?*anyopaque,
    _: Io,
    out: std.mem.Allocator,
    argv: []const []const u8,
    input: []const u8,
) anyerror!cfg.keychain.Output {
    const key = try std.mem.join(arena, "/", &.{ argv[argv.len - 3], argv[argv.len - 1] });
    if (std.mem.eql(u8, argv[1], "store")) {
        try secrets.put(arena, key, try arena.dupe(u8, input));
    } else if (std.mem.eql(u8, argv[1], "clear")) {
        _ = secrets.orderedRemove(key);
    } else {
        const kept = secrets.get(key) orelse return .{ .status = 1, .stdout = "" };
        return .{ .status = 0, .stdout = try out.dupe(u8, kept) };
    }
    return .{ .status = 0, .stdout = "" };
}
