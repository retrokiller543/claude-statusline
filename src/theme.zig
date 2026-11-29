//! Color palettes and bar shapes: the two tables `--theme` and `--bar` index.

const std = @import("std");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// Themes are written as hex so they can be diffed against the upstream
/// palette they were taken from without converting anything by hand.
pub fn hex(v: u24) Rgb {
    return .{
        .r = @intCast(v >> 16),
        .g = @intCast((v >> 8) & 0xff),
        .b = @intCast(v & 0xff),
    };
}

/// Eight semantic slots. Any terminal colorscheme maps onto them once; see the
/// mapping table in the README.
///
/// `ink` is the one that trips people up: it rides *on top of* a filled bar
/// cell, whose background is green/amber/red. So it wants the theme's
/// background color, not its foreground — otherwise light text lands on a
/// light fill and the digits disappear.
pub const Palette = struct {
    ink: Rgb, // text printed on a filled bar cell — theme background
    dir: Rgb, // primary text — theme foreground
    dim: Rgb, // separators, secondary text — comment / muted
    slot: Rgb, // empty bar track — surface / current-line
    green: Rgb,
    amber: Rgb,
    red: Rgb,
    blue: Rgb,
};

/// Positional on purpose, so the table below stays a table. The parameter
/// names are the documentation; the slot order never changes.
fn theme(ink: u24, dir: u24, dim: u24, slot: u24, green: u24, amber: u24, red: u24, blue: u24) Palette {
    return .{
        .ink = hex(ink),
        .dir = hex(dir),
        .dim = hex(dim),
        .slot = hex(slot),
        .green = hex(green),
        .amber = hex(amber),
        .red = hex(red),
        .blue = hex(blue),
    };
}

// Adding a theme is one row. Each maps its upstream palette onto the eight
// slots: background, foreground, comment, surface, then the four accents.
//
// `light` and `dark` are deliberately desaturated — standard ANSI greens and
// blues glare on a white terminal, and light grays vanish into it outright.
// The rest follow their upstream definitions, except where noted: Dracula has
// no blue (purple stands in) and Rosé Pine has no green (foam does).
//
// A plain array rather than a map: twelve string compares are nanoseconds, and
// this way the order you read here is the order `--list` prints.
//
//                                     ink       dir       dim       slot      green     amber     red       blue
pub const themes = [_]struct { []const u8, Palette }{
    .{ "light", theme(0xfaf8f4, 0x48423c, 0x928a80, 0xd8d2c6, 0x568a72, 0xb0863a, 0xac5044, 0x4e6896) },
    .{ "dark", theme(0x1c1c1e, 0xded8ce, 0x807a72, 0x42403c, 0x7eba9e, 0xcea860, 0xce766a, 0x8aa2d0) },
    .{ "gruvbox", theme(0x282828, 0xebdbb2, 0x928374, 0x504945, 0xb8bb26, 0xfabd2f, 0xfb4934, 0x83a598) },
    .{ "gruvbox-light", theme(0xfbf1c7, 0x3c3836, 0x7c6f64, 0xd5c4a1, 0x79740e, 0xb57614, 0x9d0006, 0x076678) },
    .{ "nord", theme(0x2e3440, 0xd8dee9, 0x4c566a, 0x434c5e, 0xa3be8c, 0xebcb8b, 0xbf616a, 0x81a1c1) },
    .{ "mocha", theme(0x1e1e2e, 0xcdd6f4, 0x6c7086, 0x45475a, 0xa6e3a1, 0xf9e2af, 0xf38ba8, 0x89b4fa) },
    .{ "latte", theme(0xeff1f5, 0x4c4f69, 0x9ca0b0, 0xbcc0cc, 0x40a02b, 0xdf8e1d, 0xd20f39, 0x1e66f5) },
    .{ "tokyo-night", theme(0x1a1b26, 0xc0caf5, 0x565f89, 0x292e42, 0x9ece6a, 0xe0af68, 0xf7768e, 0x7aa2f7) },
    .{ "dracula", theme(0x282a36, 0xf8f8f2, 0x6272a4, 0x44475a, 0x50fa7b, 0xf1fa8c, 0xff5555, 0xbd93f9) },
    .{ "rose-pine", theme(0x191724, 0xe0def4, 0x6e6a86, 0x26233a, 0x9ccfd8, 0xf6c177, 0xeb6f92, 0xc4a7e7) },
    .{ "solarized", theme(0x002b36, 0x839496, 0x586e75, 0x073642, 0x859900, 0xb58900, 0xdc322f, 0x268bd2) },
    .{ "solarized-light", theme(0xfdf6e3, 0x657b83, 0x93a1a1, 0xeee8d5, 0x859900, 0xb58900, 0xdc322f, 0x268bd2) },
};

// ── bar shapes ──────────────────────────────────────────────────────────────

/// A bar shape is four knobs, not a hand-written renderer per style. `block`
/// paints background cells and parks the number inside the track; the others
/// draw foreground glyphs and let the number trail behind.
pub const BarStyle = struct {
    open: []const u8 = "",
    close: []const u8 = "",
    fill: u21 = ' ',
    track: u21 = ' ',
    paint: bool = true, // color the cell background rather than the glyph
    inside: bool = true, // number rides on the track rather than following it
};

pub const bar_styles = [_]struct { []const u8, BarStyle }{
    .{ "block", BarStyle{ .open = "[", .close = "]" } },
    .{ "hairline", BarStyle{ .fill = '━', .track = '─', .paint = false, .inside = false } },
    .{ "dots", BarStyle{ .fill = '●', .track = '·', .paint = false, .inside = false } },
};

/// Linear lookup over the tables above. Both are short enough that a map would
/// cost more to build than it saves to search.
pub fn lookup(comptime table: anytype, name: []const u8) ?@TypeOf(table[0][1]) {
    for (table) |row| if (std.mem.eql(u8, row[0], name)) return row[1];
    return null;
}

test hex {
    try std.testing.expectEqual(Rgb{ .r = 0x2e, .g = 0x34, .b = 0x40 }, hex(0x2e3440));
    try std.testing.expectEqual(Rgb{ .r = 0, .g = 0, .b = 0 }, hex(0x000000));
    try std.testing.expectEqual(Rgb{ .r = 255, .g = 255, .b = 255 }, hex(0xffffff));
}

test "every theme and bar shape resolves" {
    for (themes) |t| try std.testing.expect(lookup(themes, t[0]) != null);
    for (bar_styles) |t| try std.testing.expect(lookup(bar_styles, t[0]) != null);
    try std.testing.expect(lookup(themes, "nope") == null);
}
