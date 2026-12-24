//! `zig build monkey`: every component driven through `tui.testing.monkey` far longer than
//! `zig build test` does, with several seeds. A failure prints its seed and events.

const components = @import("components");

test "the components survive a long monkey, seed after seed" {
    for (1..9) |seed| try components.monkeyComponents(2000, seed);
}
