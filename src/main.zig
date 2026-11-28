//! A Claude Code statusline in one binary.
//!
//! Everything printed here comes from the JSON that Claude Code pipes to
//! stdin, plus exactly two syscalls: one `stat` for the prompt-cache clock and
//! one `read` for the git branch. No daemon, no cache file, no background
//! process, no allocation past a single arena that is never freed. The `pr`
//! segment is the one exception, and only when the layout names it: it reads
//! a cache file and may spawn a detached refresher.
//!
//! Why native: the statusline runs once per second per open session, so its
//! cost is process startup multiplied by session count. Startup is the whole
//! bill — the work itself is a JSON parse and some arithmetic.
//!
//! Layout of `src/`: `theme` (palettes, bar shapes), `options` (flags),
//! `json` (accessors), `draw` (primitives), `segments` (what can be shown),
//! `layout` (lines and separators), `git` (branch lookup), `pr/` (the PR
//! segment, its cache and forges).

const std = @import("std");
const theme = @import("theme.zig");
const options = @import("options.zig");
const segments = @import("segments.zig");
const layout = @import("layout.zig");
const draw = @import("draw.zig");
const refresh = @import("pr/refresh.zig");

// ── main ────────────────────────────────────────────────────────────────────

fn listOptions(io: std.Io) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    const o = &fw.interface;
    try o.writeAll("themes:   ");
    for (theme.themes, 0..) |t, i| try o.print("{s}{s}", .{ if (i == 0) "" else " ", t[0] });
    try o.writeAll("\nbars:     ");
    for (theme.bar_styles, 0..) |t, i| try o.print("{s}{s}", .{ if (i == 0) "" else " ", t[0] });
    try o.writeAll("\nsegments: ");
    for (std.meta.fieldNames(segments.Seg), 0..) |k, i| try o.print("{s}{s}", .{ if (i == 0) "" else " ", k });
    try o.print("\ndefault:  {s}\n", .{options.default_layout});
    try o.flush();
}

/// `--pr-debug [--forge V]...`: any other flag is an error.
fn prDebug(arena: std.mem.Allocator, environ: std.process.Environ, args: []const [:0]const u8) !void {
    var rt: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = environ });
    const io = rt.io();
    var rest: std.ArrayList([]const u8) = .empty;
    for (args) |a| if (!std.mem.eql(u8, a, "--pr-debug")) try rest.append(arena, a);
    const overrides = refresh.parseOverrides(arena, rest.items) orelse {
        var buf: [256]u8 = undefined;
        var fw = std.Io.File.stderr().writer(io, &buf);
        try fw.interface.writeAll("statusline: --pr-debug takes only --forge HOST=KIND[@URL]\n");
        try fw.interface.flush();
        std.process.exit(2);
    };
    const cwd = try std.process.currentPathAlloc(io, arena);
    try refresh.debug(arena, io, environ, cwd, overrides);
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
    // The detached PR refresher the `pr` segment spawns. Unlike a render it
    // needs to allocate, resolve hosts and maybe spawn `gh`, so it gets a
    // real `Io` with the real environment.
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "--refresh-pr")) {
        var rt: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = init.environ });
        refresh.run(arena, rt.io(), init.environ, argv[2..]);
        return;
    }
    for (argv[1..]) |a| {
        if (std.mem.eql(u8, a, "--pr-debug")) return prDebug(arena, init.environ, argv[1..]);
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            var buf: [2048]u8 = undefined;
            var fw = std.Io.File.stdout().writer(io, &buf);
            try fw.interface.print("{s}{s}\n", .{ options.usage, options.default_layout });
            try fw.interface.flush();
            return;
        }
        if (std.mem.eql(u8, a, "--list")) return listOptions(io);
    }

    var opt: options.Opt = .{};
    options.parseArgs(&opt, argv);
    if (init.environ.getAlloc(arena, "COLUMNS")) |v| {
        opt.columns = std.fmt.parseInt(usize, v, 10) catch null;
    } else |_| {}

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

    var c = segments.Ctx{
        .root = root,
        .now = std.Io.Timestamp.now(io, .real).toSeconds(),
        .io = io,
        .arena = arena,
        .out = .{ .w = &out, .p = opt.theme, .opt = &opt },
        .environ = init.environ,
    };
    layout.render(&c) catch {}; // a full buffer still prints what fits

    var wbuf: [64]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &wbuf);
    try fw.interface.writeAll(obuf[0..out.end]);
    try fw.interface.flush();
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("theme.zig");
    _ = @import("options.zig");
    _ = @import("json.zig");
    _ = @import("draw.zig");
    _ = @import("git.zig");
    _ = @import("segments.zig");
    _ = @import("layout.zig");
    _ = @import("pr/forge.zig");
    _ = @import("pr/cache.zig");
    _ = @import("pr/segment.zig");
    _ = @import("pr/multi.zig");
    _ = @import("pr/http.zig");
    _ = @import("pr/github.zig");
    _ = @import("pr/forgejo.zig");
    _ = @import("pr/bitbucket.zig");
    _ = @import("pr/auth.zig");
    _ = @import("pr/refresh.zig");
}
