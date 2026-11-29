//! Command-line options. `Opt` is plain data owned by `main`; everything else
//! receives it by pointer, so there is no module-level state to reset.

const std = @import("std");
const theme = @import("theme.zig");
const forge = @import("pr/forge.zig");

pub const default_layout = "5h,7d,model,ctx,cache,cost / dir,branch,diff,dur / effort,think,fast,style";

pub const max_bar_width = 40;
pub const max_forge_overrides = 8;

pub const Opt = struct {
    layout: []const u8 = default_layout,
    width: usize = 11,
    /// Columns kept clear on the right of a `>` group, on top of the 4 the
    /// client reserves for its own chrome.
    right_margin: usize = 0,
    /// Terminal width from `$COLUMNS`; null when unset or unparseable.
    columns: ?usize = null,
    theme: theme.Palette = undefined,
    bar: theme.BarStyle = undefined,
    /// Set when an argument was rejected. Surfaced on the statusline itself,
    /// because stderr from a statusline command is swallowed by the client and
    /// a silently-dropped flag is indistinguishable from a broken build.
    err: ?[]const u8 = null,
    /// Raw `--forge HOST=KIND[@URL]` values, validated by `forge.parseOverride`
    /// at parse time and kept raw so they can be passed on or re-parsed.
    forge_buf: [max_forge_overrides][]const u8 = undefined,
    forge_len: usize = 0,

    pub fn forgeOverrides(self: *const Opt) []const []const u8 {
        return self.forge_buf[0..self.forge_len];
    }

    fn fail(self: *Opt, msg: []const u8) void {
        if (self.err == null) self.err = msg;
        // Keep rendering with defaults so the statusline still says *something*.
        // The first row of each table is the default, by definition.
        self.theme = theme.themes[0][1];
        self.bar = theme.bar_styles[0][1];
    }
};

pub const usage =
    \\statusline — a Claude Code statusline
    \\
    \\Reads the session JSON on stdin, writes the statusline to stdout.
    \\
    \\  --theme NAME       color scheme (default: light)
    \\  --bar SHAPE        block | hairline | dots (default: block)
    \\  --bar-width N      cells per bar, 4..40 (default: 11)
    \\  --right-margin N   columns kept free right of a '>' group, 0..40 (default: 0)
    \\  --layout SPEC      '/' separates lines, ',' separates segments
    \\  --forge SPEC       HOST=KIND[@URL], KIND github|forgejo|bitbucket; repeatable, max 8
    \\  --pr-debug         fetch PR status for the current directory and explain
    \\  --list             print available themes, shapes and segments
    \\  -h, --help         this text
    \\
    \\Default layout:
    \\
;

pub fn parseArgs(opt: *Opt, argv: []const [:0]const u8) void {
    var theme_name: []const u8 = "light";
    var bar_name: []const u8 = "block";

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        // Every flag below takes a value; grab it once and complain once.
        const val: ?[]const u8 = if (i + 1 < argv.len) argv[i + 1] else null;

        if (eq(a, "--theme")) {
            theme_name = val orelse return opt.fail("--theme needs a value");
            i += 1;
        } else if (eq(a, "--bar")) {
            bar_name = val orelse return opt.fail("--bar needs a value");
            i += 1;
        } else if (eq(a, "--layout")) {
            opt.layout = val orelse return opt.fail("--layout needs a value");
            i += 1;
        } else if (eq(a, "--bar-width")) {
            const v = val orelse return opt.fail("--bar-width needs a value");
            const n = std.fmt.parseInt(usize, v, 10) catch return opt.fail("--bar-width is not a number");
            if (n < 4 or n > max_bar_width) return opt.fail("--bar-width out of range 4..40");
            opt.width = n;
            i += 1;
        } else if (eq(a, "--right-margin")) {
            const v = val orelse return opt.fail("--right-margin needs a value");
            const n = std.fmt.parseInt(usize, v, 10) catch return opt.fail("--right-margin is not a number");
            if (n > 40) return opt.fail("--right-margin out of range 0..40");
            opt.right_margin = n;
            i += 1;
        } else if (eq(a, "--forge")) {
            const v = val orelse return opt.fail("--forge needs a value");
            if (forge.parseOverride(v) == null) return opt.fail("bad --forge, want HOST=KIND[@URL]");
            if (opt.forge_len == max_forge_overrides) return opt.fail("too many --forge");
            opt.forge_buf[opt.forge_len] = v;
            opt.forge_len += 1;
            i += 1;
        } else return opt.fail("unknown flag");
    }

    opt.theme = theme.lookup(theme.themes, theme_name) orelse return opt.fail("unknown --theme");
    opt.bar = theme.lookup(theme.bar_styles, bar_name) orelse return opt.fail("unknown --bar");
}

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "--forge is repeatable, validated and kept raw" {
    var opt: Opt = .{};
    const argv = [_][:0]const u8{ "statusline", "--forge", "a.b=github@https://a.b/api", "--forge", "c.d=forgejo" };
    parseArgs(&opt, &argv);
    try std.testing.expect(opt.err == null);
    try std.testing.expectEqual(@as(usize, 2), opt.forgeOverrides().len);
    try std.testing.expectEqualStrings("a.b=github@https://a.b/api", opt.forgeOverrides()[0]);
}

test "--forge rejects bad values and a ninth entry" {
    var opt: Opt = .{};
    parseArgs(&opt, &.{ "statusline", "--forge", "x=gitlab" });
    try std.testing.expectEqualStrings("bad --forge, want HOST=KIND[@URL]", opt.err.?);

    var many: Opt = .{};
    const f = [_][:0]const u8{ "--forge", "h=github" };
    var argv: [1 + 9 * 2][:0]const u8 = undefined;
    argv[0] = "statusline";
    for (0..9) |i| @memcpy(argv[1 + i * 2 ..][0..2], &f);
    parseArgs(&many, &argv);
    try std.testing.expectEqualStrings("too many --forge", many.err.?);
}
