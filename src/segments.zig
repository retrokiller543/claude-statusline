//! The segments: one function of the session JSON per thing the statusline can
//! show. Each writes nothing when its data is absent.

const std = @import("std");
const theme = @import("theme.zig");
const options = @import("options.zig");
const json = @import("json.zig");
const prim = @import("draw.zig");
const git = @import("git.zig");
const pr = @import("pr/segment.zig");
const multi = @import("pr/multi.zig");

const dig = json.dig;
const asStr = json.asStr;
const asNum = json.asNum;
const asBool = json.asBool;
const fg = prim.fg;
const bar = prim.bar;
const dur = prim.dur;
const pad = prim.pad;
const tokens = prim.tokens;

pub const Seg = enum {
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
    pr,
    prs,
};

pub const Ctx = struct {
    root: std.json.Value,
    now: i64,
    io: std.Io,
    arena: std.mem.Allocator,
    out: prim.Out,
    environ: std.process.Environ,
    buf: [160]u8 = undefined,
    /// Outer null means "not looked up yet", inner null means "no repo here".
    /// Walking up to `.git` costs a read per level, and a layout is free to
    /// name `branch` more than once.
    git: ??git.Head = null,
    /// Refresher children this render may still start, shared by `pr` and `prs`.
    spawns_left: u8 = 3,
    /// Entries `prs` collected, drained by `multi.place` across lines.
    prs_queue: ?[]multi.Entry = null,
    prs_next: usize = 0,
    prs_lines: u8 = 0,
    /// PRs skipped because no line could ever hold them; counted in `+N`.
    prs_hidden: usize = 0,
    /// Widest budget any prs line could offer; null when no width is known.
    prs_widest: ?usize = null,
    /// Set by the layout while it renders a right group, so `prs` there can
    /// size itself to what is left of the line.
    prs_right: ?PrsRight = null,
};

pub const PrsRight = struct {
    /// Write position where the right group began.
    start: usize,
    /// Columns the whole right group may take; null when there is no width.
    room: ?usize,
};

/// `5h[▓▓ 19%  ]⏰54m →23%` — the arrow extrapolates the current burn rate out
/// to the reset, which is the number that actually tells you to slow down.
fn window(c: *Ctx, label: []const u8, key: []const u8, span: f64) !void {
    const win = dig(c.root, &.{ "rate_limits", key }) orelse return;
    const pct = asNum(dig(win, &.{"used_percentage"})) orelse return;
    const resets = asNum(dig(win, &.{"resets_at"})) orelse return;

    try fg(c.out, c.out.p.green, label);
    try bar(c.out, pct);

    const left = @as(i64, @intFromFloat(resets)) - c.now;
    var tbuf: [24]u8 = undefined;
    var cbuf: [32]u8 = undefined;
    // Leading space: with the block shape the closing bracket already breaks
    // things up, but the glyph shapes end on a digit and would collide.
    try fg(c.out, c.out.p.green, try std.fmt.bufPrint(&cbuf, " ⏰{s}", .{try dur(&tbuf, left)}));

    const elapsed = span - @as(f64, @floatFromInt(left));
    if (elapsed > 60) { // any earlier and the extrapolation is noise
        try fg(c.out, c.out.p.dim, try std.fmt.bufPrint(&c.buf, " →{d}%", .{
            @as(u32, @intFromFloat(@round(pct / elapsed * span))),
        }));
    }
}

pub fn headOf(c: *Ctx) ?git.Head {
    if (c.git) |cached| return cached;
    const cwd = asStr(dig(c.root, &.{"cwd"})) orelse {
        c.git = @as(?git.Head, null);
        return null;
    };
    const h = git.readHead(c.arena, c.io, cwd);
    c.git = h;
    return h;
}

/// The branch name, or a short sha when HEAD is detached.
pub fn branchOf(c: *Ctx) ?[]const u8 {
    return switch (headOf(c) orelse return null) {
        inline else => |s| s,
    };
}

fn mode(c: *Ctx, label: []const u8, on: ?bool) !void {
    const v = on orelse return;
    try fg(c.out, c.out.p.blue, try std.fmt.bufPrint(&c.buf, "{s}:{s}", .{ label, if (v) "on" else "off" }));
}

/// Writes nothing when the underlying data is absent — the caller uses "wrote
/// nothing" as the signal to drop the separator too.
pub fn draw(c: *Ctx, seg: Seg) !void {
    switch (seg) {
        .@"5h" => try window(c, "5h", "five_hour", 5 * 3600),
        .@"7d" => try window(c, "7d", "seven_day", 7 * 86400),

        .model => try fg(c.out, c.out.p.blue, asStr(dig(c.root, &.{ "model", "display_name" })) orelse return),

        .ctx => {
            const size = asNum(dig(c.root, &.{ "context_window", "context_window_size" })) orelse return;
            const used = asNum(dig(c.root, &.{ "context_window", "total_input_tokens" })) orelse 0;
            var ub: [16]u8 = undefined;
            var sb: [16]u8 = undefined;
            try fg(c.out, c.out.p.dim, try std.fmt.bufPrint(&c.buf, "{s}/{s}", .{
                try tokens(&ub, used), try tokens(&sb, size),
            }));
        },

        // For accounts with no rate limits at all — relays, Bedrock, Vertex —
        // where the 5h/7d segments render nothing and the line needs an anchor.
        .ctxbar => {
            const size = asNum(dig(c.root, &.{ "context_window", "context_window_size" })) orelse return;
            if (size <= 0) return;
            const used = asNum(dig(c.root, &.{ "context_window", "total_input_tokens" })) orelse 0;
            try fg(c.out, c.out.p.dim, "ctx");
            try bar(c.out, @min(used / size * 100.0, 100.0));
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
            try fg(c.out, c.out.p.green, try std.fmt.bufPrint(&c.buf, "cache {d}m{s}{d}s", .{
                @divTrunc(left, 60), pad(secs), secs,
            }));
        },

        .cost => {
            const v = asNum(dig(c.root, &.{ "cost", "total_cost_usd" })) orelse return;
            if (v <= 0) return;
            try fg(c.out, c.out.p.dim, try std.fmt.bufPrint(&c.buf, "${d:.2}", .{v}));
        },

        .dur => {
            const ms = asNum(dig(c.root, &.{ "cost", "total_duration_ms" })) orelse return;
            if (ms <= 0) return;
            var tbuf: [24]u8 = undefined;
            try fg(c.out, c.out.p.dim, try dur(&tbuf, @intFromFloat(ms / 1000)));
        },

        .api => {
            const ms = asNum(dig(c.root, &.{ "cost", "total_api_duration_ms" })) orelse return;
            if (ms <= 0) return;
            var tbuf: [24]u8 = undefined;
            try fg(c.out, c.out.p.dim, try std.fmt.bufPrint(&c.buf, "api {s}", .{try dur(&tbuf, @intFromFloat(ms / 1000))}));
        },

        .ver => try fg(c.out, c.out.p.dim, try std.fmt.bufPrint(&c.buf, "v{s}", .{asStr(dig(c.root, &.{"version"})) orelse return})),

        .dir => {
            const cwd = asStr(dig(c.root, &.{"cwd"})) orelse return;
            const base = std.fs.path.basename(cwd);
            try fg(c.out, c.out.p.dir, if (base.len > 0) base else "/");
        },

        // "(no git)" is a statement about the directory, so it needs a
        // directory to be a statement about.
        .branch => {
            if (dig(c.root, &.{"cwd"}) == null) return;
            if (branchOf(c)) |b| {
                if (git.isPlain(b)) try fg(c.out, c.out.p.green, b);
            } else try fg(c.out, c.out.p.dim, "(no git)");
        },

        .diff => {
            const added = asNum(dig(c.root, &.{ "cost", "total_lines_added" })) orelse 0;
            const removed = asNum(dig(c.root, &.{ "cost", "total_lines_removed" })) orelse 0;
            if (added <= 0 and removed <= 0) return;
            try fg(c.out, c.out.p.green, try std.fmt.bufPrint(&c.buf, "+{d:.0}", .{added}));
            try c.out.w.writeAll(" ");
            try fg(c.out, c.out.p.red, try std.fmt.bufPrint(&c.buf, "-{d:.0}", .{removed}));
        },

        .effort => try fg(c.out, c.out.p.blue, try std.fmt.bufPrint(&c.buf, "effort:{s}", .{
            asStr(dig(c.root, &.{ "effort", "level" })) orelse return,
        })),
        .think => try mode(c, "think", asBool(dig(c.root, &.{ "thinking", "enabled" }))),
        .fast => try mode(c, "fast", asBool(dig(c.root, &.{"fast_mode"}))),
        .style => try fg(c.out, c.out.p.blue, try std.fmt.bufPrint(&c.buf, "style:{s}", .{
            asStr(dig(c.root, &.{ "output_style", "name" })) orelse return,
        })),
        .pr => try pr.draw(c),
        .prs => try multi.draw(c),
    }
}

test "default layout names only real segments" {
    var lines = std.mem.splitScalar(u8, options.default_layout, '/');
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

test "branch segment writes nothing for a branch with control bytes" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: options.Opt = .{};
    var c: Ctx = .{
        .root = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), "{\"cwd\":\"/x\"}", .{}),
        .now = 0,
        .io = std.testing.io,
        .arena = ar.allocator(),
        .out = .{ .w = &w, .p = theme.themes[0][1], .opt = &opt },
        .environ = undefined,
    };
    c.git = git.Head{ .branch = "m\x1b]0;x\x07" };
    try draw(&c, .branch);
    try std.testing.expectEqual(@as(usize, 0), w.end);
    c.git = git.Head{ .branch = "main" };
    try draw(&c, .branch);
    try std.testing.expect(w.end > 0);
}
