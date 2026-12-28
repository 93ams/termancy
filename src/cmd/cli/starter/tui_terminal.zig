//! The built program, in a terminal of its own: `main`, the keys, and the exit status, which
//! the tests in `src/` cannot see.

const std = @import("std");
const built = @import("built");
const Terminal = @import("tui").testing.Terminal;

test "a drink is chosen with the keys" {
    const app: *Terminal = try .start(&.{built.exe}, .{});
    defer app.deinit();
    try app.waitFor("What would you like?");
    try app.press("down");
    try app.press("enter");
    try app.waitFor("one latte, coming up");
    try app.expectExit(0);
}
