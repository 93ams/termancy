//! A theme: the styles of the roles components draw with, so one value restyles them all.
//! Each component maps the roles onto its parts in `Styles.fromTheme`, and `useTheme`
//! sets them, on the components inside it too. `default` is how the components look
//! without a theme: Charm's colors, for a dark background.
//!
//! ```zig
//! select.useTheme(.dracula); // by hand
//! // or for the program, light or dark as the terminal's background is:
//! _ = try tui.run(gpa, io, &select, .{ .environ = environ, .program = .{ .theme = .charm } });
//! ```
//!
//! A role that carries meaning has an attribute as well as a color (`selected` is bold),
//! so it still shows under `NO_COLOR`, where `Program` drops the colors; `base` has
//! attributes only, and is what `Options.theme` gives a terminal without colors.

const term = @import("term");
const Style = term.Style;

const Theme = @This();

/// Headings: a list's header, a form's title, a table's column titles.
title: Style,
/// Ordinary text: items, cells, values.
text: Style,
/// What draws the eye without being chosen: a cursor mark, a prompt, a spinner, a bar.
accent: Style,
/// The highlighted or chosen item.
selected: Style,
/// Secondary text: descriptions, placeholders, counts, help, line numbers.
muted: Style,
/// Text that is there but not in focus: unfocused options, inactive tabs, answers given.
subtle: Style,
/// Lines and frames.
border: Style,
/// A text field's cursor.
cursor: Style,
/// The focused button.
button: Style,
/// The other buttons.
button_blurred: Style,
@"error": Style,
warning: Style,
success: Style,
info: Style,

/// The components' own look: `charm_dark`.
pub const default: Theme = charm_dark;

/// Charm's pink, purple, and grays, for a dark background (huh's and Bubbles' defaults).
pub const charm_dark: Theme = .{
    .title = .{ .fg = .{ .indexed = 99 }, .bold = true },
    .text = .{},
    .accent = .{ .fg = .{ .indexed = 212 } },
    .selected = .{ .fg = .{ .indexed = 212 }, .bold = true },
    .muted = .{ .fg = .{ .indexed = 240 } },
    .subtle = .{ .fg = .{ .indexed = 245 } },
    .border = .{ .fg = .{ .indexed = 238 } },
    .cursor = .{ .reverse = true },
    .button = .{ .fg = .{ .indexed = 230 }, .bg = .{ .indexed = 212 } },
    .button_blurred = .{ .fg = .{ .indexed = 252 }, .bg = .{ .indexed = 237 } },
    .@"error" = .{ .fg = .{ .indexed = 203 } },
    .warning = .{ .fg = .{ .indexed = 214 } },
    .success = .{ .fg = .{ .indexed = 42 } },
    .info = .{ .fg = .{ .indexed = 39 } },
};

/// Charm's colors, darker, for a light background.
pub const charm_light: Theme = .{
    .title = .{ .fg = .{ .indexed = 56 }, .bold = true },
    .text = .{},
    .accent = .{ .fg = .{ .indexed = 163 } },
    .selected = .{ .fg = .{ .indexed = 163 }, .bold = true },
    .muted = .{ .fg = .{ .indexed = 247 } },
    .subtle = .{ .fg = .{ .indexed = 241 } },
    .border = .{ .fg = .{ .indexed = 252 } },
    .cursor = .{ .reverse = true },
    .button = .{ .fg = .{ .indexed = 255 }, .bg = .{ .indexed = 163 } },
    .button_blurred = .{ .fg = .{ .indexed = 238 }, .bg = .{ .indexed = 254 } },
    .@"error" = .{ .fg = .{ .indexed = 160 } },
    .warning = .{ .fg = .{ .indexed = 166 } },
    .success = .{ .fg = .{ .indexed = 28 } },
    .info = .{ .fg = .{ .indexed = 25 } },
};

/// Dracula's palette.
pub const dracula: Theme = .{
    .title = .{ .fg = .hex(0xbd93f9), .bold = true },
    .text = .{ .fg = .hex(0xf8f8f2) },
    .accent = .{ .fg = .hex(0xf1fa8c) },
    .selected = .{ .fg = .hex(0xf1fa8c), .bold = true },
    .muted = .{ .fg = .hex(0x6272a4) },
    .subtle = .{ .fg = .hex(0xf8f8f2) },
    .border = .{ .fg = .hex(0x44475a) },
    .cursor = .{ .reverse = true },
    .button = .{ .fg = .hex(0x282a36), .bg = .hex(0xbd93f9) },
    .button_blurred = .{ .fg = .hex(0xf8f8f2), .bg = .hex(0x44475a) },
    .@"error" = .{ .fg = .hex(0xff5555) },
    .warning = .{ .fg = .hex(0xffb86c) },
    .success = .{ .fg = .hex(0x50fa7b) },
    .info = .{ .fg = .hex(0x8be9fd) },
};

/// Catppuccin Mocha.
pub const catppuccin: Theme = .{
    .title = .{ .fg = .hex(0xcba6f7), .bold = true },
    .text = .{ .fg = .hex(0xcdd6f4) },
    .accent = .{ .fg = .hex(0xf5c2e7) },
    .selected = .{ .fg = .hex(0xf5c2e7), .bold = true },
    .muted = .{ .fg = .hex(0x6c7086) },
    .subtle = .{ .fg = .hex(0xcdd6f4) },
    .border = .{ .fg = .hex(0x45475a) },
    .cursor = .{ .reverse = true },
    .button = .{ .fg = .hex(0x1e1e2e), .bg = .hex(0xcba6f7) },
    .button_blurred = .{ .fg = .hex(0xcdd6f4), .bg = .hex(0x313244) },
    .@"error" = .{ .fg = .hex(0xf38ba8) },
    .warning = .{ .fg = .hex(0xfab387) },
    .success = .{ .fg = .hex(0xa6e3a1) },
    .info = .{ .fg = .hex(0x89b4fa) },
};

/// The terminal's own 16 colors, so its theme decides, light or dark.
pub const base16: Theme = .{
    .title = .{ .fg = .blue, .bold = true },
    .text = .{},
    .accent = .{ .fg = .yellow },
    .selected = .{ .fg = .magenta, .bold = true },
    .muted = .{ .fg = .bright_black },
    .subtle = .{},
    .border = .{ .fg = .bright_black },
    .cursor = .{ .reverse = true },
    .button = .{ .fg = .black, .bg = .magenta },
    .button_blurred = .{ .bg = .bright_black },
    .@"error" = .{ .fg = .red },
    .warning = .{ .fg = .yellow },
    .success = .{ .fg = .green },
    .info = .{ .fg = .blue },
};

/// No colors: bold, dim, and reverse, for any terminal (and under `NO_COLOR`).
pub const base: Theme = .{
    .title = .{ .bold = true },
    .text = .{},
    .accent = .{ .bold = true },
    .selected = .{ .bold = true },
    .muted = .{ .dim = true },
    .subtle = .{},
    .border = .{},
    .cursor = .{ .reverse = true },
    .button = .{ .reverse = true },
    .button_blurred = .{},
    .@"error" = .{ .bold = true },
    .warning = .{ .bold = true },
    .success = .{},
    .info = .{},
};

/// A theme for a dark background and one for a light one (`Options.theme`).
pub const Pair = struct {
    dark: Theme,
    light: Theme,

    pub const charm: Pair = .{ .dark = charm_dark, .light = charm_light };

    /// `theme` on either background.
    pub fn of(theme: Theme) Pair {
        return .{ .dark = theme, .light = theme };
    }

    /// The themes named `name` (see `Theme.named`), or null; `charm` is `Pair.charm`, light
    /// or dark as the background is.
    /// Experimental: see docs/stability.md.
    pub fn named(name: []const u8) ?Pair {
        if (std.ascii.eqlIgnoreCase(name, "charm")) return charm;
        return .of(Theme.named(name) orelse return null);
    }

    /// The one for a dark background, or a light one.
    pub fn pick(pair: Pair, dark_background: bool) Theme {
        return if (dark_background) pair.dark else pair.light;
    }
};

/// The theme named `name` (`charm` or `charm-dark`, `charm-light`, `dracula`, `catppuccin`,
/// `base16`, `base`), or null: for a `--theme` flag or a setting. `Pair.named` also has
/// `charm` follow the terminal's background.
/// Experimental: see docs/stability.md.
pub fn named(name: []const u8) ?Theme {
    const themes = [_]struct { []const u8, Theme }{
        .{ "charm", charm_dark },        .{ "charm-dark", charm_dark },
        .{ "charm_dark", charm_dark },   .{ "charm-light", charm_light },
        .{ "charm_light", charm_light }, .{ "dracula", dracula },
        .{ "catppuccin", catppuccin },   .{ "base16", base16 },
        .{ "base", base },
    };
    for (themes) |t| if (std.ascii.eqlIgnoreCase(t[0], name)) return t[1];
    return null;
}

/// `style` with bold on.
pub fn bolded(style: Style) Style {
    var with = style;
    with.bold = true;
    return with;
}

/// The color of `style` alone, for a part that shares a role's color but not its
/// attributes (a directory in the title's color, not bold).
pub fn colorOf(style: Style) Style {
    return .{ .fg = style.fg };
}

const std = @import("std");

test Pair {
    try std.testing.expectEqual(charm_light.title, Pair.charm.pick(false).title);
    try std.testing.expectEqual(dracula.text, Pair.of(dracula).pick(false).text);
}

test named {
    try std.testing.expectEqual(dracula.text, named("Dracula").?.text);
    try std.testing.expectEqual(charm_light.title, named("charm-light").?.title);
    try std.testing.expectEqual(null, named("solarized"));
    // `charm` follows the background; the others are what they are on either.
    try std.testing.expectEqual(charm_light.title, Pair.named("charm").?.pick(false).title);
    try std.testing.expectEqual(dracula.title, Pair.named("dracula").?.pick(false).title);
    try std.testing.expectEqual(null, Pair.named(""));
}
