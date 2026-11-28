//! The `pr` segment: the open pull request for the current branch. The render
//! only ever reads the cache; refreshing it is a detached child's job.

const std = @import("std");
const forge = @import("forge.zig");
const cache = @import("cache.zig");
const json = @import("../json.zig");
const git = @import("../git.zig");
const prim = @import("../draw.zig");
const segments = @import("../segments.zig");

const dig = json.dig;
const asStr = json.asStr;
const asNum = json.asNum;

/// The PR Claude Code itself reports, if any. It knows nothing about CI.
pub fn stdinPr(root: std.json.Value) ?forge.Pr {
    const p = dig(root, &.{"pr"}) orelse return null;
    if (asStr(dig(p, &.{"kind"}))) |k| if (std.mem.eql(u8, k, "mr")) return null;
    const n = asNum(dig(p, &.{"number"})) orelse return null;
    if (!(n >= 1 and n <= 1e15) or @floor(n) != n) return null;
    const url = asStr(dig(p, &.{"url"})) orelse return null;
    if (!forge.safeUrl(url)) return null;
    const state = asStr(dig(p, &.{"review_state"})) orelse "";
    return .{
        .number = @intFromFloat(n),
        .url = url,
        .review = std.meta.stringToEnum(forge.Review, state) orelse .pending,
        .ci = .none,
    };
}

/// A fresh fetch wins; a failed one only fills in when stdin has nothing.
pub fn merge(rec: ?cache.Record, from_stdin: ?forge.Pr) ?forge.Pr {
    if (rec) |r| if (r.outcome == .ok) return r.last;
    if (from_stdin) |p| return p;
    if (rec) |r| if (r.outcome == .@"error") return r.last;
    return null;
}

/// `PR #42 ✓ approved · ci ●`, with the number linked to the PR.
pub fn formatPr(o: prim.Out, p: forge.Pr) !void {
    var buf: [32]u8 = undefined;
    try prim.link(o, p.url, o.p.blue, try std.fmt.bufPrint(&buf, "PR #{d}", .{p.number}));
    switch (p.review) {
        .approved => try prim.fg(o, o.p.green, " ✓ approved"),
        .changes_requested => try prim.fg(o, o.p.red, " ✗ changes"),
        .pending => try prim.fg(o, o.p.dim, " review"),
        .draft => try prim.fg(o, o.p.dim, " draft"),
    }
    const dot = switch (p.ci) {
        .none => return,
        .success => o.p.green,
        .pending => o.p.amber,
        .failure => o.p.red,
    };
    try prim.fg(o, o.p.dim, " · ci ");
    try prim.fg(o, dot, "●");
}

/// Prefers the repo Claude Code hands over; reading the git config is the
/// fallback, since it costs a few more reads.
fn repoOf(c: *segments.Ctx) ?git.Repo {
    const ws = dig(c.root, &.{ "workspace", "repo" });
    if (ws) |r| {
        const host = asStr(dig(r, &.{"host"}));
        const owner = asStr(dig(r, &.{"owner"}));
        const name = asStr(dig(r, &.{"name"}));
        if (host != null and owner != null and name != null)
            return .{ .host = std.ascii.allocLowerString(c.arena, host.?) catch return null, .owner = owner.?, .name = name.? };
    }
    const cwd = asStr(dig(c.root, &.{"cwd"})) orelse return null;
    const url = git.originUrl(c.arena, c.io, cwd) orelse return null;
    return git.parseRemote(c.arena, url);
}

pub fn draw(c: *segments.Ctx) !void {
    const repo = repoOf(c) orelse return;
    const branch = switch (segments.headOf(c) orelse return) {
        .branch => |b| b,
        .detached => return,
    };
    const from_stdin = stdinPr(c.root);

    const dir = cache.cacheDir(c.arena, c.environ) orelse {
        if (from_stdin) |p| try formatPr(c.out, p);
        return;
    };
    const path = cache.recordPath(c.arena, dir, repo, branch) catch return;
    const rec = cache.read(c.arena, c.io, path);

    const stale = if (rec) |r| cache.isStale(r, c.now) else true;
    if (stale and c.environ.getPosix("STATUSLINE_PR_NO_REFRESH") == null and
        cache.tryLock(c.arena, c.io, path, c.now))
    {
        spawnRefresher(c, repo, branch, path);
    }

    if (merge(rec, from_stdin)) |p| try formatPr(c.out, p);
}

/// Fire and forget: the child gets its own process group so a ^C aimed at
/// the client does not reach it, and it is never waited on.
fn spawnRefresher(c: *segments.Ctx, repo: git.Repo, branch: []const u8, path: []const u8) void {
    spawnChild(c, repo, branch, path) catch cache.unlock(c.arena, c.io, path);
}

fn spawnChild(c: *segments.Ctx, repo: git.Repo, branch: []const u8, path: []const u8) !void {
    const exe = try std.process.executablePathAlloc(c.io, c.arena);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, &.{ exe, "--refresh-pr", repo.host, repo.owner, repo.name, branch, path });
    for (c.out.opt.forgeOverrides()) |v| try argv.appendSlice(c.arena, &.{ "--forge", v });
    // The render's `Io` is `init_single_threaded`: its allocator always
    // fails and it hands children an empty environment. Spawning needs both,
    // and only this path should pay for them.
    var t: std.Io.Threaded = .init_single_threaded;
    t.allocator = c.arena;
    t.environ = .{ .process_environ = c.environ };
    t.environ_initialized = c.environ.block.isEmpty();
    _ = try std.process.spawn(t.io(), .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

const testing = std.testing;

fn mkPr(n: u64) forge.Pr {
    return .{ .number = n, .url = "https://h/pull", .review = .pending, .ci = .none };
}

fn mkRec(outcome: cache.Outcome, last: ?forge.Pr) cache.Record {
    return .{ .fetched_at = 0, .outcome = outcome, .last = last };
}

test merge {
    const cached = mkPr(1);
    const stdin = mkPr(2);
    const cases = [_]struct { rec: ?cache.Record, stdin: ?forge.Pr, want: ?u64 }{
        .{ .rec = mkRec(.ok, cached), .stdin = stdin, .want = 1 },
        .{ .rec = mkRec(.none, null), .stdin = stdin, .want = 2 },
        .{ .rec = mkRec(.@"error", cached), .stdin = stdin, .want = 2 },
        .{ .rec = mkRec(.@"error", cached), .stdin = null, .want = 1 },
        .{ .rec = mkRec(.@"error", null), .stdin = null, .want = null },
        .{ .rec = null, .stdin = stdin, .want = 2 },
        .{ .rec = null, .stdin = null, .want = null },
    };
    for (cases) |tc| {
        const got = merge(tc.rec, tc.stdin);
        if (tc.want) |n| {
            try testing.expectEqual(n, got.?.number);
        } else {
            try testing.expect(got == null);
        }
    }
}

fn parsePayload(a: std.mem.Allocator, s: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, s, .{});
}

test stdinPr {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const changes = stdinPr(try parsePayload(a,
        \\{"pr":{"number":12,"url":"https://github.com/acme/widgets/pull/12","review_state":"changes_requested"}}
    )).?;
    try testing.expectEqual(@as(u64, 12), changes.number);
    try testing.expectEqualStrings("https://github.com/acme/widgets/pull/12", changes.url);
    try testing.expectEqual(forge.Review.changes_requested, changes.review);
    try testing.expectEqual(forge.Ci.none, changes.ci);

    const unknown = stdinPr(try parsePayload(a,
        \\{"pr":{"number":3,"url":"https://x/3","review_state":"commented"}}
    )).?;
    try testing.expectEqual(forge.Review.pending, unknown.review);

    try testing.expect(stdinPr(try parsePayload(a,
        \\{"pr":{"number":3,"url":"https://x/3","review_state":"approved","kind":"mr"}}
    )) == null);
    try testing.expect(stdinPr(try parsePayload(a,
        \\{"pr":{"url":"https://x/3"}}
    )) == null);
    try testing.expect(stdinPr(try parsePayload(a,
        \\{"pr":{"number":3}}
    )) == null);
    try testing.expect(stdinPr(try parsePayload(a, "{}")) == null);
}

test "stdinPr drops an unsafe url" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expect(stdinPr(try parsePayload(a,
        \\{"pr":{"number":1,"url":"https://h/\u001b]52;c;AAAA\u0007"}}
    )) == null);
    try testing.expect(stdinPr(try parsePayload(a,
        \\{"pr":{"number":1,"url":"javascript:alert(1)"}}
    )) == null);
    try testing.expect(stdinPr(try parsePayload(a,
        \\{"pr":{"number":1,"url":"https://h/pull/1"}}
    )) != null);
}
