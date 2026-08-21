//! A Claude Code statusline in one file.
//!
//! Everything printed here comes from the JSON that Claude Code pipes to
//! stdin, plus exactly two syscalls: one `stat` for the prompt-cache clock and
//! one `read` for the git branch. No daemon, no cache file, no background
//! process, no allocation past a single arena that is never freed.
//!
//! Why native: the statusline runs once per second per open session, so its
//! cost is process startup multiplied by session count. Startup is the whole
//! bill — the work itself is a JSON parse and some arithmetic.

const std = @import("std");

// ── color ───────────────────────────────────────────────────────────────────

const Rgb = struct { r: u8, g: u8, b: u8 };

/// Themes are written as hex so they can be diffed against the upstream
/// palette they were taken from without converting anything by hand.
fn hex(v: u24) Rgb {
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
const Palette = struct {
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
const themes = [_]struct { []const u8, Palette }{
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
const BarStyle = struct {
    open: []const u8 = "",
    close: []const u8 = "",
    fill: u21 = ' ',
    track: u21 = ' ',
    paint: bool = true, // color the cell background rather than the glyph
    inside: bool = true, // number rides on the track rather than following it
};

const bar_styles = [_]struct { []const u8, BarStyle }{
    .{ "block", BarStyle{ .open = "[", .close = "]" } },
    .{ "hairline", BarStyle{ .fill = '━', .track = '─', .paint = false, .inside = false } },
    .{ "dots", BarStyle{ .fill = '●', .track = '·', .paint = false, .inside = false } },
};

/// Linear lookup over the tables above. Both are short enough that a map would
/// cost more to build than it saves to search.
fn lookup(comptime table: anytype, name: []const u8) ?@TypeOf(table[0][1]) {
    for (table) |row| if (eq(row[0], name)) return row[1];
    return null;
}

// ── options ─────────────────────────────────────────────────────────────────

const default_layout = "5h,7d,model,ctx,cache,cost / dir,branch,diff,dur / effort,think,fast,style";

const max_bar_width = 40;

const Opt = struct {
    layout: []const u8 = default_layout,
    width: usize = 11,
    theme: Palette = undefined,
    bar: BarStyle = undefined,
    /// Set when an argument was rejected. Surfaced on the statusline itself,
    /// because stderr from a statusline command is swallowed by the client and
    /// a silently-dropped flag is indistinguishable from a broken build.
    err: ?[]const u8 = null,
};

var opt: Opt = .{};
var P: Palette = undefined;

const usage =
    \\statusline — a Claude Code statusline
    \\
    \\Reads the session JSON on stdin, writes the statusline to stdout.
    \\
    \\  --theme NAME       color scheme (default: light)
    \\  --bar SHAPE        block | hairline | dots (default: block)
    \\  --bar-width N      cells per bar, 4..40 (default: 11)
    \\  --layout SPEC      '/' separates lines, ',' separates segments
    \\  --list             print available themes, shapes and segments
    \\  -h, --help         this text
    \\
    \\Default layout:
    \\
;

fn parseArgs(argv: []const [:0]const u8) void {
    var theme_name: []const u8 = "light";
    var bar_name: []const u8 = "block";

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        // Every flag below takes a value; grab it once and complain once.
        const val: ?[]const u8 = if (i + 1 < argv.len) argv[i + 1] else null;

        if (eq(a, "--theme")) {
            theme_name = val orelse return fail("--theme needs a value");
            i += 1;
        } else if (eq(a, "--bar")) {
            bar_name = val orelse return fail("--bar needs a value");
            i += 1;
        } else if (eq(a, "--layout")) {
            opt.layout = val orelse return fail("--layout needs a value");
            i += 1;
        } else if (eq(a, "--bar-width")) {
            const v = val orelse return fail("--bar-width needs a value");
            opt.width = std.fmt.parseInt(usize, v, 10) catch return fail("--bar-width is not a number");
            if (opt.width < 4 or opt.width > max_bar_width) return fail("--bar-width out of range 4..40");
            i += 1;
        } else return fail("unknown flag");
    }

    opt.theme = lookup(themes, theme_name) orelse return fail("unknown --theme");
    opt.bar = lookup(bar_styles, bar_name) orelse return fail("unknown --bar");
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn fail(msg: []const u8) void {
    if (opt.err == null) opt.err = msg;
    // Keep rendering with defaults so the statusline still says *something*.
    // The first row of each table is the default, by definition.
    opt.theme = themes[0][1];
    opt.bar = bar_styles[0][1];
}

// ── json helpers ────────────────────────────────────────────────────────────
// Every lookup returns null rather than trapping: a missing field should drop
// one segment, never kill the whole line.

fn dig(v: std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = v;
    for (path) |k| {
        if (cur != .object) return null;
        cur = cur.object.get(k) orelse return null;
    }
    return cur;
}

fn asStr(v: ?std.json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

fn asNum(v: ?std.json.Value) ?f64 {
    return switch (v orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// Optional rather than defaulting to false, so that an absent field drops its
/// segment like every other absent field does, instead of asserting "off".
fn asBool(v: ?std.json.Value) ?bool {
    return switch (v orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

// ── rendering primitives ────────────────────────────────────────────────────

var w: *std.Io.Writer = undefined;

fn fg(c: Rgb, s: []const u8) !void {
    if (s.len == 0) return;
    try w.print("\x1b[38;2;{d};{d};{d}m{s}\x1b[0m", .{ c.r, c.g, c.b, s });
}

/// Park a right-aligned percentage in a fixed 4-column slot, itself centered
/// in the track. Fixed slot rather than centering the label directly, so the
/// digits hold still as the number crosses 9%, 99%, 100%.
fn labelCells(cells: []u8, pct: f64) void {
    @memset(cells, ' ');
    var buf: [8]u8 = undefined;
    const lbl = std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(pct)))}) catch return;
    if (lbl.len > cells.len) return;
    // Odd margins go to the left, pushing the label right of true center. The
    // bar fills from the left, so the extra column is worth more over there.
    const left = (cells.len -| 4 + 1) / 2;
    const end = @min(left + 4, cells.len);
    const start = end -| lbl.len;
    @memcpy(cells[start..][0..lbl.len], lbl[lbl.len - (end - start) ..]);
}

fn level(pct: f64) Rgb {
    return if (pct < 60) P.green else if (pct < 85) P.amber else P.red;
}

/// `[▓▓▓ 19%    ]` or `━━━──────── 19%`, depending on the shape.
fn bar(pct: f64) !void {
    const lvl = level(pct);
    const filled: usize = @intFromFloat(@round(pct / 100.0 * @as(f64, @floatFromInt(opt.width))));

    try fg(P.dim, opt.bar.open);
    if (opt.bar.inside) {
        var cells: [max_bar_width]u8 = undefined;
        const track = cells[0..opt.width];
        labelCells(track, pct);
        for (track, 0..) |ch, i| {
            const on = i < filled;
            const bgc = if (on) lvl else P.slot;
            // Ink flips with the fill so digits stay legible across the seam.
            const fgc = if (on) P.ink else P.dir;
            try w.print("\x1b[48;2;{d};{d};{d};38;2;{d};{d};{d}m{c}", .{
                bgc.r, bgc.g, bgc.b, fgc.r, fgc.g, fgc.b, ch,
            });
        }
        try w.writeAll("\x1b[0m");
    } else {
        var utf: [4]u8 = undefined;
        for (0..opt.width) |i| {
            const on = i < filled;
            const cp = if (on) opt.bar.fill else opt.bar.track;
            const n = std.unicode.utf8Encode(cp, &utf) catch 0;
            try fg(if (on) lvl else P.slot, utf[0..n]);
        }
    }
    try fg(P.dim, opt.bar.close);

    if (!opt.bar.inside) {
        var buf: [8]u8 = undefined;
        try fg(lvl, try std.fmt.bufPrint(&buf, " {d}%", .{@as(u32, @intFromFloat(@round(pct)))}));
    }
}

/// Seconds as 3d05h / 2h14m / 54m / 12s. Used for both "time left" and
/// "time elapsed" — same shape, different sign of the input.
fn dur(buf: []u8, secs_in: i64) ![]const u8 {
    const s = @max(secs_in, 0);
    const d = @divTrunc(s, 86400);
    const h = @divTrunc(@mod(s, 86400), 3600);
    const m = @divTrunc(@mod(s, 3600), 60);
    // Padded by hand: `{d:0>2}` reads the leading 0 as a sign flag on signed
    // integers and renders 5 as "+5" instead of "05".
    if (d > 0) return std.fmt.bufPrint(buf, "{d}d{s}{d}h", .{ d, pad(h), h });
    if (h > 0) return std.fmt.bufPrint(buf, "{d}h{s}{d}m", .{ h, pad(m), m });
    if (m > 0) return std.fmt.bufPrint(buf, "{d}m", .{m});
    return std.fmt.bufPrint(buf, "{d}s", .{@mod(s, 60)});
}

fn pad(n: i64) []const u8 {
    return if (n < 10) "0" else "";
}

/// `1.2k` / `83.1k` / `200k` / `1M`. One decimal, dropped when it is a zero —
/// a context window is either 200k or 1M, and "0M" is not a size.
fn tokens(buf: []u8, n: f64) ![]const u8 {
    if (n >= 1e6) return std.fmt.bufPrint(buf, "{d}M", .{@round(n / 1e5) / 10});
    return std.fmt.bufPrint(buf, "{d}k", .{@round(n / 1e2) / 10});
}

// ── segments ────────────────────────────────────────────────────────────────

const Seg = enum {
    @"5h",
    @"7d",
    model,
    ctx,
    ctxbar,
    cache,
    cost,
    dur,
    api,
    ver,
    dir,
    branch,
    diff,
    effort,
    think,
    fast,
    style,
};

const Ctx = struct {
    root: std.json.Value,
    now: i64,
    io: std.Io,
    arena: std.mem.Allocator,
    buf: [160]u8 = undefined,
    /// Outer null means "not looked up yet", inner null means "no repo here".
    /// Walking up to `.git` costs a read per level, and a layout is free to
    /// name `branch` more than once.
    git: ??[]const u8 = null,
};

/// `5h[▓▓ 19%  ]⏰54m →23%` — the arrow extrapolates the current burn rate out
/// to the reset, which is the number that actually tells you to slow down.
fn window(c: *Ctx, label: []const u8, key: []const u8, span: f64) !void {
    const win = dig(c.root, &.{ "rate_limits", key }) orelse return;
    const pct = asNum(dig(win, &.{"used_percentage"})) orelse return;
    const resets = asNum(dig(win, &.{"resets_at"})) orelse return;

    try fg(P.green, label);
    try bar(pct);

    const left = @as(i64, @intFromFloat(resets)) - c.now;
    var tbuf: [24]u8 = undefined;
    var cbuf: [32]u8 = undefined;
    // Leading space: with the block shape the closing bracket already breaks
    // things up, but the glyph shapes end on a digit and would collide.
    try fg(P.green, try std.fmt.bufPrint(&cbuf, " ⏰{s}", .{try dur(&tbuf, left)}));

    const elapsed = span - @as(f64, @floatFromInt(left));
    if (elapsed > 60) { // any earlier and the extrapolation is noise
        try fg(P.dim, try std.fmt.bufPrint(&c.buf, " →{d}%", .{
            @as(u32, @intFromFloat(@round(pct / elapsed * span))),
        }));
    }
}

/// Branch name straight out of `.git/HEAD`. Forking `git symbolic-ref` costs
/// more CPU than this entire program, for a string sitting in a file.
fn readBranch(c: *Ctx, start: []const u8) ?[]const u8 {
    var p = start;
    while (true) {
        var git_dir: []const u8 = std.fs.path.join(c.arena, &.{ p, ".git" }) catch return null;

        // In a worktree or submodule, .git is a file: "gitdir: /real/path".
        if (std.Io.Dir.cwd().readFileAlloc(c.io, git_dir, c.arena, .limited(4096))) |body| {
            if (std.mem.indexOfScalar(u8, body, ':')) |i| {
                git_dir = std.mem.trim(u8, body[i + 1 ..], " \n\r\t");
            }
        } else |_| {}

        const head_path = std.fs.path.join(c.arena, &.{ git_dir, "HEAD" }) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(c.io, head_path, c.arena, .limited(4096))) |head| {
            const t = std.mem.trim(u8, head, " \n\r\t");
            const prefix = "ref: refs/heads/";
            if (std.mem.startsWith(u8, t, prefix)) return t[prefix.len..];
            return if (t.len > 7) t[0..7] else t; // detached: short sha
        } else |_| {}

        p = std.fs.path.dirname(p) orelse return null;
    }
}

fn branchOf(c: *Ctx) ?[]const u8 {
    if (c.git) |cached| return cached;
    const cwd = asStr(dig(c.root, &.{"cwd"})) orelse {
        c.git = @as(?[]const u8, null);
        return null;
    };
    const b = readBranch(c, cwd);
    c.git = b;
    return b;
}

fn mode(c: *Ctx, label: []const u8, on: ?bool) !void {
    const v = on orelse return;
    try fg(P.blue, try std.fmt.bufPrint(&c.buf, "{s}:{s}", .{ label, if (v) "on" else "off" }));
}

/// Writes nothing when the underlying data is absent — the caller uses "wrote
/// nothing" as the signal to drop the separator too.
fn draw(c: *Ctx, seg: Seg) !void {
    switch (seg) {
        .@"5h" => try window(c, "5h", "five_hour", 5 * 3600),
        .@"7d" => try window(c, "7d", "seven_day", 7 * 86400),

        .model => try fg(P.blue, asStr(dig(c.root, &.{ "model", "display_name" })) orelse return),

        .ctx => {
            const size = asNum(dig(c.root, &.{ "context_window", "context_window_size" })) orelse return;
            const used = asNum(dig(c.root, &.{ "context_window", "total_input_tokens" })) orelse 0;
            var ub: [16]u8 = undefined;
            var sb: [16]u8 = undefined;
            try fg(P.dim, try std.fmt.bufPrint(&c.buf, "{s}/{s}", .{
                try tokens(&ub, used), try tokens(&sb, size),
            }));
        },

        // For accounts with no rate limits at all — relays, Bedrock, Vertex —
        // where the 5h/7d segments render nothing and the line needs an anchor.
        .ctxbar => {
            const size = asNum(dig(c.root, &.{ "context_window", "context_window_size" })) orelse return;
            if (size <= 0) return;
            const used = asNum(dig(c.root, &.{ "context_window", "total_input_tokens" })) orelse 0;
            try fg(P.dim, "ctx");
            try bar(@min(used / size * 100.0, 100.0));
        },

        // The one thing stdin does not hand over. transcript_path's mtime is
        // the last API round-trip, and the extended cache TTL is one hour, so
        // what is left is 3600s minus however long the session has been idle.
        .cache => {
            const tp = asStr(dig(c.root, &.{"transcript_path"})) orelse return;
            const st = std.Io.Dir.cwd().statFile(c.io, tp, .{}) catch return;
            const left = 3600 - (c.now - st.mtime.toSeconds());
            if (left <= 0) return;
            const secs = @mod(left, 60);
            try fg(P.green, try std.fmt.bufPrint(&c.buf, "cache {d}m{s}{d}s", .{
                @divTrunc(left, 60), pad(secs), secs,
            }));
        },

        .cost => {
            const v = asNum(dig(c.root, &.{ "cost", "total_cost_usd" })) orelse return;
            if (v <= 0) return;
            try fg(P.dim, try std.fmt.bufPrint(&c.buf, "${d:.2}", .{v}));
        },

        .dur => {
            const ms = asNum(dig(c.root, &.{ "cost", "total_duration_ms" })) orelse return;
            if (ms <= 0) return;
            var tbuf: [24]u8 = undefined;
            try fg(P.dim, try dur(&tbuf, @intFromFloat(ms / 1000)));
        },

        .api => {
            const ms = asNum(dig(c.root, &.{ "cost", "total_api_duration_ms" })) orelse return;
            if (ms <= 0) return;
            var tbuf: [24]u8 = undefined;
            try fg(P.dim, try std.fmt.bufPrint(&c.buf, "api {s}", .{try dur(&tbuf, @intFromFloat(ms / 1000))}));
        },

        .ver => try fg(P.dim, try std.fmt.bufPrint(&c.buf, "v{s}", .{asStr(dig(c.root, &.{"version"})) orelse return})),

        .dir => {
            const cwd = asStr(dig(c.root, &.{"cwd"})) orelse return;
            const base = std.fs.path.basename(cwd);
            try fg(P.dir, if (base.len > 0) base else "/");
        },

        // "(no git)" is a statement about the directory, so it needs a
        // directory to be a statement about.
        .branch => {
            if (dig(c.root, &.{"cwd"}) == null) return;
            if (branchOf(c)) |b| try fg(P.green, b) else try fg(P.dim, "(no git)");
        },

        .diff => {
            const added = asNum(dig(c.root, &.{ "cost", "total_lines_added" })) orelse 0;
            const removed = asNum(dig(c.root, &.{ "cost", "total_lines_removed" })) orelse 0;
            if (added <= 0 and removed <= 0) return;
            try fg(P.green, try std.fmt.bufPrint(&c.buf, "+{d:.0}", .{added}));
            try w.writeAll(" ");
            try fg(P.red, try std.fmt.bufPrint(&c.buf, "-{d:.0}", .{removed}));
        },

        .effort => try fg(P.blue, try std.fmt.bufPrint(&c.buf, "effort:{s}", .{
            asStr(dig(c.root, &.{ "effort", "level" })) orelse return,
        })),
        .think => try mode(c, "think", asBool(dig(c.root, &.{ "thinking", "enabled" }))),
        .fast => try mode(c, "fast", asBool(dig(c.root, &.{"fast_mode"}))),
        .style => try fg(P.blue, try std.fmt.bufPrint(&c.buf, "style:{s}", .{
            asStr(dig(c.root, &.{ "output_style", "name" })) orelse return,
        })),
    }
}

// ── layout ──────────────────────────────────────────────────────────────────

/// Per-line chrome. Deliberately not exposed as a flag: nobody retunes the
/// separator, and putting it in the spec would make the spec ugly for everyone
/// to serve nobody. Lines past the last entry reuse it.
const LineStyle = struct { prefix: []const u8, sep: []const u8 };

const line_styles = [_]LineStyle{
    .{ .prefix = "", .sep = " | " },
    .{ .prefix = "⤷ ", .sep = " · " },
    .{ .prefix = "⚙ ", .sep = " · " },
};

/// Renders the whole layout. The trick that makes optional segments free: mark
/// the write position, speculatively emit the separator, run the segment, and
/// rewind over both if the segment turned out to have nothing to say. Falls
/// out of that for free: no orphan separators, and a line whose segments are
/// all empty produces no blank line at all.
fn render(c: *Ctx, out: *std.Io.Writer) !void {
    if (opt.err) |msg| {
        try fg(P.red, msg);
        try out.writeByte('\n');
    }

    var lines = std.mem.splitScalar(u8, opt.layout, '/');
    var li: usize = 0;
    while (lines.next()) |line| : (li += 1) {
        const st = line_styles[@min(li, line_styles.len - 1)];
        const line_mark = out.end;
        try fg(P.dim, st.prefix);

        var first = true;
        var segs = std.mem.splitScalar(u8, line, ',');
        while (segs.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len == 0) continue;

            const mark = out.end;
            if (!first) try fg(P.dim, st.sep);
            const after_sep = out.end;

            if (std.meta.stringToEnum(Seg, name)) |seg| {
                draw(c, seg) catch {};
            } else {
                try fg(P.red, try std.fmt.bufPrint(&c.buf, "?{s}", .{name}));
            }

            if (out.end == after_sep) out.end = mark else first = false;
        }

        if (first) out.end = line_mark else try out.writeByte('\n');
    }
}

// ── main ────────────────────────────────────────────────────────────────────

fn listOptions(io: std.Io) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    const o = &fw.interface;
    try o.writeAll("themes:   ");
    for (themes, 0..) |t, i| try o.print("{s}{s}", .{ if (i == 0) "" else " ", t[0] });
    try o.writeAll("\nbars:     ");
    for (bar_styles, 0..) |t, i| try o.print("{s}{s}", .{ if (i == 0) "" else " ", t[0] });
    try o.writeAll("\nsegments: ");
    for (std.meta.fieldNames(Seg), 0..) |k, i| try o.print("{s}{s}", .{ if (i == 0) "" else " ", k });
    try o.print("\ndefault:  {s}\n", .{default_layout});
    try o.flush();
}

/// `Init.Minimal` rather than the full `Init`: the latter parses the whole
/// environment into a map and initializes preopens before main is entered,
/// which is more work than everything below it put together.
pub fn main(init: std.process.Init.Minimal) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const arena = arena_state.allocator();

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    const argv = try init.args.toSlice(arena);
    for (argv[1..]) |a| {
        if (eq(a, "-h") or eq(a, "--help")) {
            var buf: [2048]u8 = undefined;
            var fw = std.Io.File.stdout().writer(io, &buf);
            try fw.interface.print("{s}{s}\n", .{ usage, default_layout });
            try fw.interface.flush();
            return;
        }
        if (eq(a, "--list")) return listOptions(io);
    }

    parseArgs(argv);
    P = opt.theme;

    // A rejected flag is fatal at a terminal, where the alternative is hanging
    // on a stdin that is never going to arrive. Under the client it is not:
    // there, exiting would blank the statusline and hide the reason, so the
    // message goes on the statusline instead.
    if (opt.err) |msg| {
        if (try std.Io.File.stdin().isTty(io)) {
            var buf: [256]u8 = undefined;
            var fw = std.Io.File.stderr().writer(io, &buf);
            try fw.interface.print("statusline: {s}\n", .{msg});
            try fw.interface.flush();
            std.process.exit(2);
        }
    }

    var rbuf: [4096]u8 = undefined;
    var fr = std.Io.File.stdin().readerStreaming(io, &rbuf);
    const src = fr.interface.allocRemaining(arena, .unlimited) catch return;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, src, .{}) catch return;

    // Everything is composed into one buffer so the renderer can rewind over a
    // segment that produced nothing, then handed to the kernel in one write.
    var obuf: [16384]u8 = undefined;
    var out = std.Io.Writer.fixed(&obuf);
    w = &out;

    var c = Ctx{
        .root = root,
        .now = std.Io.Timestamp.now(io, .real).toSeconds(),
        .io = io,
        .arena = arena,
    };
    render(&c, &out) catch {}; // a full buffer still prints what fits

    var wbuf: [64]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &wbuf);
    try fw.interface.writeAll(obuf[0..out.end]);
    try fw.interface.flush();
}

// ── tests ───────────────────────────────────────────────────────────────────

test hex {
    try std.testing.expectEqual(Rgb{ .r = 0x2e, .g = 0x34, .b = 0x40 }, hex(0x2e3440));
    try std.testing.expectEqual(Rgb{ .r = 0, .g = 0, .b = 0 }, hex(0x000000));
    try std.testing.expectEqual(Rgb{ .r = 255, .g = 255, .b = 255 }, hex(0xffffff));
}

test dur {
    var b: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0s", try dur(&b, 0));
    try std.testing.expectEqualStrings("0s", try dur(&b, -5)); // clamped, never negative
    try std.testing.expectEqualStrings("42s", try dur(&b, 42));
    try std.testing.expectEqualStrings("54m", try dur(&b, 54 * 60));
    try std.testing.expectEqualStrings("2h14m", try dur(&b, 2 * 3600 + 14 * 60));
    try std.testing.expectEqualStrings("2h05m", try dur(&b, 2 * 3600 + 5 * 60)); // zero-padded, not "+5"
    try std.testing.expectEqualStrings("3d05h", try dur(&b, 3 * 86400 + 5 * 3600));
}

test labelCells {
    var cells: [11]u8 = undefined;

    // The label sits in a fixed 4-wide slot at cells[4..8], right-aligned, so
    // the digits do not shift as the number gains or loses a column.
    labelCells(&cells, 19);
    try std.testing.expectEqualStrings("     19%   ", &cells);
    labelCells(&cells, 5);
    try std.testing.expectEqualStrings("      5%   ", &cells);
    labelCells(&cells, 100);
    try std.testing.expectEqualStrings("    100%   ", &cells);

    // '%' holds its column across every width the flag allows.
    for (4..max_bar_width + 1) |n| {
        var wide: [max_bar_width]u8 = undefined;
        const t = wide[0..n];
        labelCells(t, 7);
        labelCells(t, 100);
        try std.testing.expect(std.mem.indexOfScalar(u8, t, '%') != null);
    }
}

test tokens {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1.2k", try tokens(&b, 1200));
    try std.testing.expectEqualStrings("83.1k", try tokens(&b, 83100));
    try std.testing.expectEqualStrings("200k", try tokens(&b, 200_000)); // not "0M"
    try std.testing.expectEqualStrings("1M", try tokens(&b, 1_000_000));
    try std.testing.expectEqualStrings("1.5M", try tokens(&b, 1_500_000));
    try std.testing.expectEqualStrings("0k", try tokens(&b, 0));
}

test "every theme and bar shape resolves" {
    for (themes) |t| try std.testing.expect(lookup(themes, t[0]) != null);
    for (bar_styles) |t| try std.testing.expect(lookup(bar_styles, t[0]) != null);
    try std.testing.expect(lookup(themes, "nope") == null);
}

test "default layout names only real segments" {
    var lines = std.mem.splitScalar(u8, default_layout, '/');
    var n: usize = 0;
    while (lines.next()) |line| {
        var segs = std.mem.splitScalar(u8, line, ',');
        while (segs.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len == 0) continue;
            try std.testing.expect(std.meta.stringToEnum(Seg, name) != null);
            n += 1;
        }
    }
    try std.testing.expect(n > 0);
}
