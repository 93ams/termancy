//! Example programs driven in a real terminal, as a user would: `cli.testing.Terminal`. Built
//! with the paths of the programs in `built` (see build.zig).

const std = @import("std");
const cli = @import("cli");
const built = @import("built");

const Terminal = cli.testing.Terminal;

test "deploy asks what it was not told" {
    const app: *Terminal = try .start(&.{ built.deploy, "run", "--version", "1.4.0" }, .{});
    defer app.deinit();
    try app.waitFor("Which service?");
    try app.typeText("api");
    try app.press("enter");
    try app.waitFor("Where to?");
    try app.press("enter");
    try app.waitFor("api 1.4.0 is live on staging");
    try app.expectExit(0);
}

test "Ctrl-C at a question cancels the deploy" {
    const app: *Terminal = try .start(&.{ built.deploy, "run" }, .{});
    defer app.deinit();
    try app.waitFor("Which service?");
    try app.press("ctrl+c");
    try app.expectExit(1);
    try app.waitFor("canceled; nothing more was done");
}

test "monitor fills the screen, follows its size, and gives the terminal back" {
    const app: *Terminal = try .start(&.{built.monitor}, .{});
    defer app.deinit();
    try app.waitFor("Replicas");
    try app.resize(.{ .width = 100, .height = 30 });
    try app.press("tab");
    try app.press("q");
    try app.expectExit(0);
    try std.testing.expectEqual(false, app.screen.privateModeState(1049).?);
    try std.testing.expectEqual(true, app.screen.privateModeState(25).?); // the cursor
}

test "a file is read" {
    const app: *Terminal = try .start(&.{ built.browse, "examples/browse/sample" }, .{});
    defer app.deinit();
    try app.waitFor("one.txt");
    try app.press("enter");
    try app.waitFor("the first file");
    try app.press("esc");
    try app.waitFor("two.txt");
    try app.press("q");
    try app.expectExit(0);
}

test "raw mode in a program that links libc" {
    const app: *Terminal = try .start(&.{built.raw}, .{});
    defer app.deinit();
    try app.waitFor("quiet, raw, and back");
    try app.expectExit(0);
}
