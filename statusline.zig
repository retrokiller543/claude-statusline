//! Claude Code statusline. Everything printed here comes from the JSON that
//! Claude Code pipes to stdin — no daemon, no cache, no background process.
//!
//! Why Zig: this runs once per second per open session. At ~23 sessions the
//! Python version spent ~26ms of CPU per invocation, essentially all of it
//! interpreter startup. A native binary pays none of that.
const std = @import("std");

const Rgb = struct { r: u8, g: u8, b: u8 };

const Palette = struct {
    ink: Rgb, // text riding on a filled bar segment
    green: Rgb,
    amber: Rgb,
    red: Rgb,
    dim: Rgb, // separators, secondary text
    slot: Rgb, // unfilled bar track
    blue: Rgb,
    dir: Rgb, // directory name, and text on unfilled track
};

// Muted and low-saturation on purpose: on a white terminal the usual ANSI
// greens/blues glare, and light grays disappear into the background.
const light = Palette{
    .ink = .{ .r = 250, .g = 248, .b = 244 },
    .green = .{ .r = 86, .g = 138, .b = 114 },
    .amber = .{ .r = 176, .g = 134, .b = 58 },
    .red = .{ .r = 172, .g = 80, .b = 68 },
    .dim = .{ .r = 146, .g = 138, .b = 128 },
    .slot = .{ .r = 216, .g = 210, .b = 198 },
    .blue = .{ .r = 78, .g = 104, .b = 150 },
    .dir = .{ .r = 72, .g = 66, .b = 60 },
};

const dark = Palette{
    .ink = .{ .r = 28, .g = 28, .b = 30 },
    .green = .{ .r = 126, .g = 186, .b = 158 },
    .amber = .{ .r = 206, .g = 168, .b = 96 },
    .red = .{ .r = 206, .g = 118, .b = 106 },
    .dim = .{ .r = 128, .g = 122, .b = 114 },
    .slot = .{ .r = 66, .g = 64, .b = 60 },
    .blue = .{ .r = 138, .g = 162, .b = 208 },
    .dir = .{ .r = 222, .g = 216, .b = 206 },
};

const theme_light = true; // flip if you switch terminal themes
const P: Palette = if (theme_light) light else dark;

var w: *std.Io.Writer = undefined;

fn fg(c: Rgb, s: []const u8) !void {
    try w.print("\x1b[38;2;{d};{d};{d}m{s}\x1b[0m", .{ c.r, c.g, c.b, s });
}

// --- JSON helpers ---------------------------------------------------------
// Every lookup returns null rather than trapping: a missing field should drop
// one segment, never kill the whole status line.

fn dig(v: std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = v;
    for (path) |k| {
        if (cur != .object) return null;
        cur = cur.object.get(k) orelse return null;
    }
    return cur;
}

fn asStr(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

fn asNum(v: ?std.json.Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        else => null,
    };
}

fn asBool(v: ?std.json.Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .bool => |b| b,
        else => false,
    };
}

// --- rendering ------------------------------------------------------------

const bar_width = 11;

/// `[███ 19%    ]` — the number rides on the bar rather than sitting after it,
/// so the segment keeps a fixed width however the percentage rounds.
fn bar(pct: f64) !void {
    const lvl = if (pct < 60) P.green else if (pct < 85) P.amber else P.red;

    var lbl_buf: [8]u8 = undefined;
    const lbl = try std.fmt.bufPrint(&lbl_buf, "{d}%", .{@as(u32, @intFromFloat(@round(pct)))});

    // Right-align the label in 4 columns, then center that block in the
    // 11-wide track: margin 7 splits 4 left / 3 right, so it ends at col 8.
    var cells = [_]u8{' '} ** bar_width;
    const end = 8;
    const start = if (lbl.len >= end) 0 else end - lbl.len;
    @memcpy(cells[start..][0..lbl.len], lbl);

    const filled: usize = @intFromFloat(@round(pct / 100.0 * @as(f64, bar_width)));

    try fg(P.dim, "[");
    for (cells, 0..) |ch, i| {
        // Ink flips with the fill so digits stay legible across the boundary.
        const bgc = if (i < filled) lvl else P.slot;
        const fgc = if (i < filled) P.ink else P.dir;
        try w.print("\x1b[48;2;{d};{d};{d};38;2;{d};{d};{d}m{c}", .{
            bgc.r, bgc.g, bgc.b, fgc.r, fgc.g, fgc.b, ch,
        });
    }
    try w.writeAll("\x1b[0m");
    try fg(P.dim, "]");
}

/// Seconds-from-now as 3d05h / 2h14m / 54m.
fn until(buf: []u8, secs_in: i64) ![]const u8 {
    const s = if (secs_in < 0) 0 else secs_in;
    const d = @divTrunc(s, 86400);
    const h = @divTrunc(@mod(s, 86400), 3600);
    const m = @divTrunc(@mod(s, 3600), 60);
    // Pad by hand: `{d:0>2}` reads the 0 as a sign flag on signed ints here
    // and renders 5 as "+5" instead of "05".
    if (d > 0) return std.fmt.bufPrint(buf, "{d}d{s}{d}h", .{ d, pad(h), h });
    if (h > 0) return std.fmt.bufPrint(buf, "{d}h{s}{d}m", .{ h, pad(m), m });
    return std.fmt.bufPrint(buf, "{d}m", .{m});
}

fn pad(n: i64) []const u8 {
    return if (n < 10) "0" else "";
}

/// `5h[███ 19%]⏰54m →23%` — the → extrapolates current burn to reset time.
fn window(label: []const u8, win: std.json.Value, now: i64) !void {
    const pct = asNum(dig(win, &.{"used_percentage"})) orelse return;
    const resets = asNum(dig(win, &.{"resets_at"})) orelse return;

    try fg(P.green, label);
    try bar(pct);

    var tbuf: [24]u8 = undefined;
    const left = @as(i64, @intFromFloat(resets)) - now;
    var cbuf: [32]u8 = undefined;
    const clock = try std.fmt.bufPrint(&cbuf, "⏰{s}", .{try until(&tbuf, left)});
    try fg(P.green, clock);

    const span: f64 = if (std.mem.eql(u8, label, "5h")) 5 * 3600 else 7 * 86400;
    const elapsed = span - @as(f64, @floatFromInt(left));
    if (elapsed > 60) { // too early in the window to extrapolate meaningfully
        var pbuf: [24]u8 = undefined;
        const proj = try std.fmt.bufPrint(&pbuf, " →{d}%", .{
            @as(u32, @intFromFloat(@round(pct / elapsed * span))),
        });
        try fg(P.dim, proj);
    }
}

/// Branch name straight out of `.git/HEAD`. Forking `git symbolic-ref` costs
/// ~25ms of CPU — more than this entire program — for a string that is just
/// sitting in a file.
fn branch(io: std.Io, arena: std.mem.Allocator, start: []const u8) ?[]const u8 {
    var p = start;
    while (true) {
        var git_dir: []const u8 = std.fs.path.join(arena, &.{ p, ".git" }) catch return null;

        // A worktree or submodule has .git as a file: "gitdir: /real/path".
        if (std.Io.Dir.cwd().readFileAlloc(io, git_dir, arena, .limited(4096))) |body| {
            if (std.mem.indexOfScalar(u8, body, ':')) |i| {
                git_dir = std.mem.trim(u8, body[i + 1 ..], " \n\r\t");
            }
        } else |_| {}

        const head_path = std.fs.path.join(arena, &.{ git_dir, "HEAD" }) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(io, head_path, arena, .limited(4096))) |head| {
            const t = std.mem.trim(u8, head, " \n\r\t");
            const prefix = "ref: refs/heads/";
            if (std.mem.startsWith(u8, t, prefix)) return t[prefix.len..];
            return if (t.len > 7) t[0..7] else t; // detached: short SHA
        } else |_| {}

        p = std.fs.path.dirname(p) orelse return null;
    }
}

pub fn main() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const arena = arena_state.allocator();

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    var rbuf: [4096]u8 = undefined;
    var fr = std.Io.File.stdin().readerStreaming(io, &rbuf);
    const src = fr.interface.allocRemaining(arena, .unlimited) catch return;

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, src, .{}) catch return;

    var wbuf: [8192]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &wbuf);
    w = &fw.interface;

    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var first = true;
    const sep = struct {
        fn f(is_first: *bool) !void {
            if (!is_first.*) try fg(P.dim, " | ");
            is_first.* = false;
        }
    }.f;

    // --- line 1: rate limits, model, context, cache ---
    if (dig(root, &.{ "rate_limits", "five_hour" })) |fh| {
        try sep(&first);
        try window("5h", fh, now);
    }
    if (dig(root, &.{ "rate_limits", "seven_day" })) |sd| {
        try sep(&first);
        try window("7d", sd, now);
    }

    try sep(&first);
    try fg(P.blue, asStr(dig(root, &.{ "model", "display_name" })) orelse "?");
    if (asNum(dig(root, &.{ "context_window", "context_window_size" }))) |size| {
        const used = asNum(dig(root, &.{ "context_window", "total_input_tokens" })) orelse 0;
        var b: [48]u8 = undefined;
        try fg(P.dim, try std.fmt.bufPrint(&b, "({d:.1}k/{d:.0}M)", .{ used / 1000.0, size / 1e6 }));
    }

    // Cache age is the one thing stdin doesn't hand over, but transcript_path
    // does: its mtime is the last API round-trip, and the extended cache TTL
    // is 1h, so what's left is 3600s minus however long it has been idle.
    if (asStr(dig(root, &.{"transcript_path"}))) |tp| {
        if (std.Io.Dir.cwd().statFile(io, tp, .{})) |st| {
            const left = 3600 - (now - st.mtime.toSeconds());
            if (left > 0) {
                var b: [48]u8 = undefined;
                try sep(&first);
                const secs = @mod(left, 60);
                try fg(P.green, try std.fmt.bufPrint(&b, "cache {d}m{s}{d}s", .{
                    @divTrunc(left, 60), pad(secs), secs,
                }));
            }
        } else |_| {}
    }
    try w.writeAll("\n");

    // --- line 2: cwd, branch, lines changed ---
    const cwd = asStr(dig(root, &.{"cwd"})) orelse "";
    try fg(P.dim, "⤷ ");
    try fg(P.dir, if (std.fs.path.basename(cwd).len > 0) std.fs.path.basename(cwd) else "/");
    try fg(P.dim, " · ");
    if (cwd.len > 0 and branch(io, arena, cwd) != null) {
        try fg(P.green, branch(io, arena, cwd).?);
    } else {
        try fg(P.dim, "(no git)");
    }
    const added = asNum(dig(root, &.{ "cost", "total_lines_added" })) orelse 0;
    const removed = asNum(dig(root, &.{ "cost", "total_lines_removed" })) orelse 0;
    if (added > 0 or removed > 0) {
        var b: [32]u8 = undefined;
        try fg(P.dim, " · ");
        try fg(P.green, try std.fmt.bufPrint(&b, "+{d:.0}", .{added}));
        try w.writeAll(" ");
        try fg(P.red, try std.fmt.bufPrint(&b, "-{d:.0}", .{removed}));
    }
    try w.writeAll("\n");

    // --- line 3: modes ---
    var mbuf: [256]u8 = undefined;
    var line3 = try std.fmt.bufPrint(&mbuf, "⚙ effort:{s} · think:{s} · fast:{s}", .{
        asStr(dig(root, &.{ "effort", "level" })) orelse "?",
        if (asBool(dig(root, &.{ "thinking", "enabled" }))) "on" else "off",
        if (asBool(dig(root, &.{"fast_mode"}))) "on" else "off",
    });
    if (asStr(dig(root, &.{ "output_style", "name" }))) |style| {
        var sbuf: [320]u8 = undefined;
        line3 = try std.fmt.bufPrint(&sbuf, "{s} · style:{s}", .{ line3, style });
        try fg(P.blue, line3);
    } else {
        try fg(P.blue, line3);
    }
    try w.writeAll("\n");

    try w.flush();
}
