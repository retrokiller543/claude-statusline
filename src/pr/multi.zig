//! The `prs` segment's data: which (repo, branch) pairs this session touches,
//! and the open PRs found for them, grouped by repo.

const std = @import("std");
const forge = @import("forge.zig");
const cache = @import("cache.zig");
const segment = @import("segment.zig");
const json = @import("../json.zig");
const git = @import("../git.zig");
const prim = @import("../draw.zig");
const segments = @import("../segments.zig");

const dig = json.dig;
const asStr = json.asStr;
const Allocator = std.mem.Allocator;

pub const Cand = struct { dir: []const u8, repo: git.Repo, branch: []const u8, current: bool };

pub const Entry = struct {
    label: []const u8,
    /// Null when the repo has exactly one shown PR.
    branch: ?[]const u8,
    pr: forge.Pr,
    current_repo: bool,
    /// Dense; the same repo always gets the same index.
    group: u16,
};

fn sameRepo(a: git.Repo, b: git.Repo) bool {
    return std.ascii.eqlIgnoreCase(a.host, b.host) and
        std.mem.eql(u8, a.owner, b.owner) and std.mem.eql(u8, a.name, b.name);
}

const Builder = struct {
    arena: Allocator,
    list: std.ArrayList(Cand) = .empty,
    /// Repo roots whose Claude worktrees are still to be visited.
    roots: std.ArrayList(Root) = .empty,

    const Root = struct { path: []const u8, common: []const u8, repo: git.Repo };

    fn add(self: *Builder, dir: []const u8, repo: git.Repo, branch: []const u8, current: bool) void {
        if (!git.isPlain(repo.owner) or !git.isPlain(repo.name) or !git.isPlain(branch)) return;
        for (self.list.items) |c| {
            if (sameRepo(c.repo, repo) and std.mem.eql(u8, c.branch, branch)) return;
        }
        self.list.append(self.arena, .{ .dir = dir, .repo = repo, .branch = branch, .current = current }) catch {};
    }

    fn visit(self: *Builder, c: *segments.Ctx, dir: []const u8, current: bool) void {
        const gd = git.findGitDir(c.arena, c.io, dir) orelse return;
        const repo = git.originOf(c.arena, c.io, gd) orelse return;
        const parsed = git.parseRemote(c.arena, repo) orelse return;
        if (git.mainRoot(c.arena, gd)) |root| self.addRoot(root, gd.common_dir, parsed);
        switch (git.headOf(c.arena, c.io, gd) orelse return) {
            .branch => |b| self.add(dir, parsed, b, current),
            .detached => {},
        }
    }

    fn addRoot(self: *Builder, path: []const u8, common: []const u8, repo: git.Repo) void {
        for (self.roots.items) |r| if (std.mem.eql(u8, r.path, path)) return;
        self.roots.append(self.arena, .{ .path = path, .common = common, .repo = repo }) catch {};
    }

    fn worktrees(self: *Builder, c: *segments.Ctx, root: Root) void {
        const main_git = std.fs.path.resolve(c.arena, &.{root.common}) catch return;
        for (git.claudeWorktrees(c.arena, c.io, root.path)) |dir| {
            const gd = git.findGitDir(c.arena, c.io, dir) orelse continue;
            // A directory without its own `.git` walks up to the main repo.
            const own = std.fs.path.resolve(c.arena, &.{gd.git_dir}) catch continue;
            const common = std.fs.path.resolve(c.arena, &.{gd.common_dir}) catch continue;
            if (std.mem.eql(u8, own, main_git) or !std.mem.eql(u8, common, main_git)) continue;
            switch (git.headOf(c.arena, c.io, gd) orelse continue) {
                .branch => |b| self.add(dir, root.repo, b, false),
                .detached => {},
            }
        }
    }
};

/// Current directory, `worktree.original_cwd`, `workspace.added_dirs`, then
/// each repo's Claude worktrees; one candidate per distinct (repo, branch).
pub fn candidates(c: *segments.Ctx) []Cand {
    var b: Builder = .{ .arena = c.arena };
    const current = asStr(dig(c.root, &.{ "workspace", "current_dir" })) orelse asStr(dig(c.root, &.{"cwd"}));
    if (current) |d| b.visit(c, d, true);
    if (asStr(dig(c.root, &.{ "worktree", "original_cwd" }))) |d| b.visit(c, d, false);
    if (dig(c.root, &.{ "workspace", "added_dirs" })) |v| {
        if (v == .array) for (v.array.items) |item| {
            const d = asStr(item) orelse continue;
            if (std.fs.path.isAbsolute(d)) b.visit(c, d, false);
        };
    }
    var i: usize = 0;
    while (i < b.roots.items.len) : (i += 1) b.worktrees(c, b.roots.items[i]);
    return b.list.items;
}

/// `prs[i]` belongs to `cands[i]`. Drops nulls, groups by repo (the current
/// repo first, then candidate order; the current branch first within a group)
/// and works out each entry's label.
pub fn entries(arena: Allocator, cands: []const Cand, prs: []const ?forge.Pr) []Entry {
    const Tmp = struct { cand: Cand, pr: forge.Pr, first: usize, current_repo: bool };
    var cur: ?git.Repo = null;
    for (cands) |c| if (c.current) {
        cur = c.repo;
    };

    var tmp: std.ArrayList(Tmp) = .empty;
    for (cands, prs, 0..) |c, p, i| {
        const pr = p orelse continue;
        var first = i;
        for (cands[0..i], 0..) |o, j| {
            if (prs[j] != null and sameRepo(o.repo, c.repo)) {
                first = j;
                break;
            }
        }
        const is_cur = if (cur) |r| sameRepo(r, c.repo) else false;
        tmp.append(arena, .{ .cand = c, .pr = pr, .first = first, .current_repo = is_cur }) catch return &.{};
    }
    std.mem.sort(Tmp, tmp.items, {}, struct {
        fn lt(_: void, x: Tmp, y: Tmp) bool {
            if (x.current_repo != y.current_repo) return x.current_repo;
            if (x.first != y.first) return x.first < y.first;
            return x.cand.current and !y.cand.current;
        }
    }.lt);

    const out = arena.alloc(Entry, tmp.items.len) catch return &.{};
    var group: u16 = 0;
    for (tmp.items, 0..) |t, i| {
        if (i > 0 and !sameRepo(tmp.items[i - 1].cand.repo, t.cand.repo)) group += 1;
        out[i] = .{ .label = t.cand.repo.name, .branch = t.cand.branch, .pr = t.pr, .current_repo = t.current_repo, .group = group };
    }

    for (out, 0..) |*e, i| {
        var count: usize = 0;
        for (out) |o| count += @intFromBool(o.group == e.group);
        if (count == 1) e.branch = null;
        const r = tmp.items[i].cand.repo;
        for (out, tmp.items) |o, t| {
            if (o.group != e.group and std.mem.eql(u8, t.cand.repo.name, r.name)) {
                e.label = std.fmt.allocPrint(arena, "{s}/{s}", .{ r.owner, r.name }) catch e.label;
                break;
            }
        }
    }
    return out;
}

/// Everything `prs` shows: candidates looked up through the shared cache path.
pub fn collect(c: *segments.Ctx) []Entry {
    const cands = candidates(c);
    const prs = c.arena.alloc(?forge.Pr, cands.len) catch return &.{};
    const stdin = segment.stdinPr(c.root);
    for (cands, prs) |cd, *p| {
        p.* = segment.lookup(c, cd.repo, cd.branch, if (cd.current) stdin else null);
    }
    return entries(c.arena, cands, prs);
}

/// `[label ][branch ]#N` and the review/CI marks. The label is the repo's,
/// bold when it is the current one; the branch is dim.
pub fn writeEntry(o: prim.Out, e: Entry, with_label: bool) !void {
    if (with_label) {
        if (e.current_repo) try o.w.writeAll("\x1b[1m");
        try prim.fg(o, o.p.dir, e.label);
        if (e.current_repo) try o.w.writeAll("\x1b[22m");
        try o.w.writeByte(' ');
    }
    if (e.branch) |b| {
        try prim.fg(o, o.p.dim, b);
        try o.w.writeByte(' ');
    }
    var buf: [24]u8 = undefined;
    try prim.link(o, e.pr.url, o.p.blue, try std.fmt.bufPrint(&buf, "#{d}", .{e.pr.number}));
    try segment.marks(o, e.pr);
}

const max_lines = 3;
const group_gap = "  ";
const pr_gap = " · ";

/// Renders one entry into scratch space. Null when it does not fit there,
/// which no real entry does; callers treat that as "too wide".
fn trial(scratch: []u8, o: prim.Out, e: Entry, with_label: bool) ?[]const u8 {
    var w = std.Io.Writer.fixed(scratch);
    var t = o;
    t.w = &w;
    writeEntry(t, e, with_label) catch return null;
    return w.buffered();
}

/// Entries still owed to the display: queued, or hidden because no line could
/// ever hold them and so only counted in `+N`.
pub fn pending(c: *const segments.Ctx) bool {
    const q = c.prs_queue orelse return false;
    return c.prs_next < q.len or c.prs_hidden > 0;
}

/// Wider than the widest budget any prs line could offer.
fn overwide(scratch: []u8, o: prim.Out, e: Entry, widest: ?usize) bool {
    const w = widest orelse return false;
    const text = trial(scratch, o, e, true) orelse return true;
    return prim.visibleWidth(text) > w;
}

/// Writes one line's worth of the queue at the current position: entries are
/// measured before they are placed, so none is ever cut. A line that takes
/// nothing writes nothing and leaves the counters alone, so the next line can
/// try again. `budget` null means "no width known": three PRs, then `+N`.
/// An entry wider than `prs_widest` could never be placed, so it is skipped
/// and counted in `+N`, which closes the last line that carries PRs.
pub fn place(c: *segments.Ctx, budget: ?usize) !void {
    return placeLine(c, budget, false);
}

/// `place` for a right-only line offering the widest budget there is: when the
/// head entry does not fit, nothing else will, so the line closes with `+N`
/// for everything left instead of writing nothing.
pub fn placeClosing(c: *segments.Ctx, budget: usize) !void {
    return placeLine(c, budget, true);
}

fn placeLine(c: *segments.Ctx, budget: ?usize, closing: bool) !void {
    const q = c.prs_queue orelse return;
    if (!pending(c) or c.prs_lines >= max_lines) return;
    const o = c.out;
    const last_line = budget == null or c.prs_lines + 1 == max_lines;

    var scratch: [2048]u8 = undefined;
    var used: usize = 0;
    var placed: usize = 0;
    var prev_group: u16 = 0;
    while (c.prs_next < q.len) {
        if (budget == null and placed == max_lines) break;
        const e = q[c.prs_next];
        if (overwide(&scratch, o, e, c.prs_widest)) {
            c.prs_hidden += 1;
            c.prs_next += 1;
            continue;
        }
        const new_group = placed == 0 or e.group != prev_group;
        const gap: []const u8 = if (placed == 0) "" else if (new_group) group_gap else pr_gap;
        const text = trial(&scratch, o, e, new_group) orelse break;
        const after = used + prim.visibleWidth(gap) + prim.visibleWidth(text);
        if (budget) |b| {
            // When this entry ends the line for good, `+N` has to fit behind it.
            var later: usize = 0;
            var scan_scratch: [2048]u8 = undefined;
            for (q[c.prs_next + 1 ..]) |r| later += @intFromBool(!overwide(&scan_scratch, o, r, c.prs_widest));
            const rest = q.len - c.prs_next - 1 + c.prs_hidden;
            const more = if ((last_line or later == 0) and rest > 0) overflowWidth(rest) else 0;
            if (after + more > b) break;
        }
        if (gap.len > 0) try prim.fg(o, o.p.dim, gap);
        try o.w.writeAll(text);
        used = after;
        placed += 1;
        prev_group = e.group;
        c.prs_next += 1;
    }

    const rest = q.len - c.prs_next + c.prs_hidden;
    if (rest > 0 and (last_line or c.prs_next >= q.len or (closing and placed == 0))) {
        var nb: [16]u8 = undefined;
        const n = try std.fmt.bufPrint(&nb, "{s}+{d}", .{ if (placed > 0) " " else "", rest });
        if (budget == null or used + n.len <= budget.?) {
            try prim.fg(o, o.p.dim, n);
            placed += 1; // the line carries something
            c.prs_next = q.len;
            c.prs_hidden = 0;
        } else if (last_line or closing) {
            c.prs_next = q.len;
            c.prs_hidden = 0;
        }
    }
    if (placed > 0) c.prs_lines = if (budget == null) max_lines else c.prs_lines + 1;
}

fn overflowWidth(n: usize) usize {
    var digits: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) digits += 1;
    return 1 + 1 + digits; // " +N"
}

/// The `prs` segment. In a right group it takes what is left of the line;
/// anywhere else it is a single line of at most three PRs.
pub fn draw(c: *segments.Ctx) !void {
    if (c.prs_queue == null) c.prs_queue = collect(c);
    var budget: ?usize = null;
    if (c.prs_right) |r| if (r.room) |room| {
        const used = prim.visibleWidth(c.out.w.buffer[r.start..c.out.w.end]);
        budget = room -| used;
    };
    try place(c, budget);
}

const testing = std.testing;

fn mkPr(n: u64) forge.Pr {
    return .{ .number = n, .url = "https://h/pull", .review = .pending, .ci = .none };
}

fn cand(owner: []const u8, name: []const u8, branch: []const u8, current: bool) Cand {
    return .{ .dir = "/x", .repo = .{ .host = "github.com", .owner = owner, .name = name }, .branch = branch, .current = current };
}

test "entries groups by repo, current repo and branch first" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const cands = [_]Cand{
        cand("o", "a", "a1", false),
        cand("o", "b", "b1", false),
        cand("o", "a", "a2", false),
        cand("o", "b", "b2", true),
        cand("o", "c", "c1", false),
    };
    const prs = [_]?forge.Pr{ mkPr(1), mkPr(2), mkPr(3), mkPr(4), null };
    const got = entries(ar.allocator(), &cands, &prs);
    const want = [_]struct { u64, []const u8, u16 }{ .{ 4, "b", 0 }, .{ 2, "b", 0 }, .{ 1, "a", 1 }, .{ 3, "a", 1 } };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, e| {
        try testing.expectEqual(w[0], e.pr.number);
        try testing.expectEqualStrings(w[1], e.label);
        try testing.expectEqual(w[2], e.group);
        try testing.expect(e.branch != null);
    }
    try testing.expect(got[0].current_repo and got[1].current_repo);
    try testing.expect(!got[2].current_repo);
}

test "entries omits the branch of a lone PR and disambiguates names" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const cands = [_]Cand{
        cand("me", "infra", "m", true),
        cand("corp", "infra", "m", false),
        cand("me", "web", "m", false),
    };
    const prs = [_]?forge.Pr{ mkPr(1), mkPr(2), mkPr(3) };
    const got = entries(ar.allocator(), &cands, &prs);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("me/infra", got[0].label);
    try testing.expectEqualStrings("corp/infra", got[1].label);
    try testing.expectEqualStrings("web", got[2].label);
    for (got) |e| try testing.expect(e.branch == null);
    try testing.expectEqual(@as(u16, 2), got[2].group);
}

fn xdgEnviron(a: Allocator, xdg: []const u8) !std.process.Environ {
    const entry = try std.fmt.allocPrintSentinel(a, "XDG_CACHE_HOME={s}", .{xdg}, 0);
    const block = try a.allocSentinel(?[*:0]const u8, 2, null);
    block[0] = entry.ptr;
    // A stale record must never spawn the test binary as a refresher.
    block[1] = "STATUSLINE_PR_NO_REFRESH=1";
    return .{ .block = .{ .slice = block } };
}

fn repoFiles(d: std.Io.Dir, io: std.Io, sub: []const u8, branch: []const u8, origin: []const u8) !void {
    const a = testing.allocator;
    const g = try std.fmt.allocPrint(a, "{s}/.git", .{sub});
    defer a.free(g);
    try d.createDirPath(io, g);
    const h = try std.fmt.allocPrint(a, "{s}/HEAD", .{g});
    defer a.free(h);
    const hb = try std.fmt.allocPrint(a, "ref: refs/heads/{s}\n", .{branch});
    defer a.free(hb);
    try d.writeFile(io, .{ .sub_path = h, .data = hb });
    const cf = try std.fmt.allocPrint(a, "{s}/config", .{g});
    defer a.free(cf);
    const cb = try std.fmt.allocPrint(a, "[remote \"origin\"]\n\turl = {s}\n", .{origin});
    defer a.free(cb);
    try d.writeFile(io, .{ .sub_path = cf, .data = cb });
}

fn linkedWorktree(d: std.Io.Dir, io: std.Io, main: []const u8, name: []const u8, branch: ?[]const u8) !void {
    const a = testing.allocator;
    const wt = try std.fmt.allocPrint(a, "{s}/.claude/worktrees/{s}", .{ main, name });
    defer a.free(wt);
    try d.createDirPath(io, wt);
    const gdir = try std.fmt.allocPrint(a, "{s}/.git/worktrees/{s}", .{ main, name });
    defer a.free(gdir);
    try d.createDirPath(io, gdir);
    const dot = try std.fmt.allocPrint(a, "{s}/.git", .{wt});
    defer a.free(dot);
    const rel = try std.fmt.allocPrint(a, "gitdir: ../../../.git/worktrees/{s}\n", .{name});
    defer a.free(rel);
    try d.writeFile(io, .{ .sub_path = dot, .data = rel });
    const head = try std.fmt.allocPrint(a, "{s}/HEAD", .{gdir});
    defer a.free(head);
    const body = if (branch) |b| try std.fmt.allocPrint(a, "ref: refs/heads/{s}\n", .{b}) else try a.dupe(u8, "0123456789abcdef\n");
    defer a.free(body);
    try d.writeFile(io, .{ .sub_path = head, .data = body });
    const cd = try std.fmt.allocPrint(a, "{s}/commondir", .{gdir});
    defer a.free(cd);
    try d.writeFile(io, .{ .sub_path = cd, .data = "../..\n" });
}

fn ctxFor(a: Allocator, root: std.json.Value, environ: std.process.Environ) segments.Ctx {
    return .{ .root = root, .now = 1001, .io = testing.io, .arena = a, .out = undefined, .environ = environ };
}

fn parse(a: Allocator, s: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, s, .{});
}

test "candidates: order, dedupe, worktrees, stale entries, junk" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try repoFiles(d, io, "infra", "master", "git@github.com:acme/infra.git");
    try linkedWorktree(d, io, "infra", "w", "feat");
    try linkedWorktree(d, io, "infra", "detached", null);
    try d.createDirPath(io, "infra/.claude/worktrees/nogit");
    try d.createDirPath(io, "infra/sub");
    try repoFiles(d, io, "web", "master", "https://github.com/acme/web.git");
    try repoFiles(d, io, "web2", "master", "https://github.com/acme/web.git");
    try repoFiles(d, io, "other", "dev", "https://github.com/acme/web");
    const root = try d.realPathFileAlloc(io, ".", a);
    const json_text = try std.fmt.allocPrint(a,
        \\{{"workspace":{{"current_dir":"{0s}/infra/sub","added_dirs":["{0s}/web","{0s}/web2",7,"","rel/x","{0s}/other"]}}}}
    , .{root});
    var c = ctxFor(a, try parse(a, json_text), try xdgEnviron(a, root));

    const got = candidates(&c);
    const want = [_]struct { []const u8, []const u8, bool }{
        .{ "infra", "master", true },
        .{ "web", "master", false },
        .{ "web", "dev", false },
        .{ "infra", "feat", false },
    };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w[0], g.repo.name);
        try testing.expectEqualStrings(w[1], g.branch);
        try testing.expectEqual(w[2], g.current);
    }
    try testing.expect(std.mem.endsWith(u8, got[3].dir, ".claude/worktrees/w"));
}

test "candidates falls back to cwd and original_cwd" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try repoFiles(tmp.dir, io, "r", "m", "git@github.com:acme/r.git");
    try repoFiles(tmp.dir, io, "s", "m", "git@github.com:acme/s.git");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const text = try std.fmt.allocPrint(a, "{{\"cwd\":\"{0s}/r\",\"worktree\":{{\"original_cwd\":\"{0s}/s\"}}}}", .{root});
    var c = ctxFor(a, try parse(a, text), try xdgEnviron(a, root));
    const got = candidates(&c);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("r", got[0].repo.name);
    try testing.expect(got[0].current and !got[1].current);
}

test "collect returns fresh cached PRs grouped by repo" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try repoFiles(tmp.dir, io, "r", "m", "git@github.com:acme/r.git");
    try repoFiles(tmp.dir, io, "s", "m", "git@github.com:acme/s.git");
    try repoFiles(tmp.dir, io, "s2", "n", "git@github.com:acme/s.git");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const text = try std.fmt.allocPrint(a, "{{\"cwd\":\"{0s}/r\",\"workspace\":{{\"added_dirs\":[\"{0s}/s\",\"{0s}/s2\"]}}}}", .{root});
    const environ = try xdgEnviron(a, root);
    var c = ctxFor(a, try parse(a, text), environ);
    const dir = cache.cacheDir(a, environ).?;
    const seeds = [_]struct { []const u8, []const u8, u64 }{ .{ "r", "m", 1 }, .{ "s", "m", 2 }, .{ "s", "n", 3 } };
    for (seeds) |s| {
        const path = try cache.recordPath(a, dir, .{ .host = "github.com", .owner = "acme", .name = s[0] }, s[1]);
        try cache.writeAtomic(a, io, path, .{ .fetched_at = 1000, .outcome = .ok, .last = mkPr(s[2]) });
    }
    const got = collect(&c);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(@as(u64, 1), got[0].pr.number);
    try testing.expectEqual(@as(u16, 1), got[1].group);
    try testing.expectEqual(@as(u16, 1), got[2].group);
    try testing.expect(got[0].branch == null and got[1].branch != null);
    try testing.expectEqual(@as(u8, 3), c.spawns_left);
}

fn strip(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) i += 1;
            i += 1;
        } else if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == ']') {
            i += 2;
            while (i + 1 < s.len and !(s[i] == 0x1b and s[i + 1] == '\\')) i += 1;
            i += 2;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

fn ent(label: []const u8, branch: ?[]const u8, n: u64, group: u16) Entry {
    return .{ .label = label, .branch = branch, .pr = mkPr(n), .current_repo = false, .group = group };
}

/// Runs `place` once per budget against one queue and returns each line's text.
fn placeLines(a: Allocator, c: *segments.Ctx, w: *std.Io.Writer, budgets: []const ?usize) ![]const []const u8 {
    const lines = try a.alloc([]const u8, budgets.len);
    for (budgets, lines) |b, *l| {
        w.end = 0;
        try place(c, b);
        l.* = try strip(a, w.buffer[0..w.end]);
    }
    return lines;
}

fn placeCtx(a: Allocator, es: []const Entry, w: *std.Io.Writer, opt: *const @import("../options.zig").Opt) segments.Ctx {
    var c = ctxFor(a, .null, undefined);
    c.out = .{ .w = w, .p = @import("../theme.zig").themes[0][1], .opt = opt };
    c.prs_queue = @constCast(es);
    return c;
}

test "place fits a whole queue and joins groups and PRs" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const es = [_]Entry{ ent("a", "x", 1, 0), ent("a", "y", 2, 0), ent("b", null, 3, 1) };
    var c = placeCtx(ar.allocator(), &es, &w, &opt);
    const got = try placeLines(ar.allocator(), &c, &w, &.{200});
    try testing.expectEqualStrings("a x #1 review · y #2 review  b #3 review", got[0]);
    try testing.expectEqual(@as(u8, 1), c.prs_lines);
    try testing.expectEqual(@as(usize, 3), c.prs_next);
}

test "place splits a group and repeats the label on the next line" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const es = [_]Entry{ ent("a", "x", 1, 0), ent("a", "y", 2, 0), ent("a", "z", 3, 0) };
    var c = placeCtx(ar.allocator(), &es, &w, &opt);
    const got = try placeLines(ar.allocator(), &c, &w, &.{ 27, 200 });
    try testing.expectEqualStrings("a x #1 review · y #2 review", got[0]);
    try testing.expectEqualStrings("a z #3 review", got[1]);
}

test "place puts +N on the third line" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const es = [_]Entry{ ent("a", null, 1, 0), ent("b", null, 2, 1), ent("c", null, 3, 2), ent("d", null, 4, 3), ent("e", null, 5, 4) };
    var c = placeCtx(ar.allocator(), &es, &w, &opt);
    const got = try placeLines(ar.allocator(), &c, &w, &.{ 14, 14, 14, 14 });
    try testing.expectEqualStrings("a #1 review", got[0]);
    try testing.expectEqualStrings("b #2 review", got[1]);
    try testing.expectEqualStrings("c #3 review +2", got[2]);
    try testing.expectEqualStrings("", got[3]);
    try testing.expectEqual(@as(u8, 3), c.prs_lines);
    try testing.expectEqual(es.len, c.prs_next);
}

test "place skips an over-wide entry and counts it in +N, order kept" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const es = [_]Entry{ ent("a", null, 1, 0), ent("averylongrepositoryname", null, 2, 1), ent("c", null, 3, 2) };
    var c = placeCtx(ar.allocator(), &es, &w, &opt);
    c.prs_widest = 20;
    const got = try placeLines(ar.allocator(), &c, &w, &.{ 40, 40 });
    try testing.expectEqualStrings("a #1 review  c #3 review +1", got[0]);
    try testing.expectEqualStrings("", got[1]);
    try testing.expectEqual(@as(u8, 1), c.prs_lines);
    try testing.expect(!pending(&c));
}

test "place shows +N on the final line even before the third" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const es = [_]Entry{ ent("a", null, 1, 0), ent("b", null, 2, 1), ent("averylongrepositoryname", null, 3, 2) };
    var c = placeCtx(ar.allocator(), &es, &w, &opt);
    c.prs_widest = 20;
    const got = try placeLines(ar.allocator(), &c, &w, &.{ 14, 14 });
    try testing.expectEqualStrings("a #1 review", got[0]);
    try testing.expectEqualStrings("b #2 review +1", got[1]);
    try testing.expectEqual(@as(u8, 2), c.prs_lines);
}

test "a hidden entry and an exactly-widest one close out with +N" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const a = ar.allocator();
    const letters = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz";
    const long = letters[0..50];
    const exact = letters[0..44];
    const es = [_]Entry{ ent("a", null, 11, 0), ent(long, null, 22, 1), ent(exact, null, 33, 2) };
    var c = placeCtx(a, &es, &w, &opt);
    c.prs_widest = 55;
    try place(&c, 20);
    try testing.expectEqualStrings("a #11 review", try strip(a, w.buffered()));
    w.end = 0;
    try placeClosing(&c, 55);
    try testing.expectEqualStrings("+2", try strip(a, w.buffered()));
    try testing.expect(!pending(&c));
}

test "place never loses a PR: shown plus +N equals the total at every width" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const opt: @import("../options.zig").Opt = .{};
    const lens = [_]usize{ 3, 50, 20, 44, 8, 30, 12 };
    var es: [lens.len]Entry = undefined;
    const names = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz";
    for (lens, &es, 0..) |l, *e, i| e.* = ent(names[0..l], null, 10 + i, @intCast(i));
    var width: usize = 20;
    while (width <= 120) : (width += 1) {
        var buf: [4096]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        var c = placeCtx(a, &es, &w, &opt);
        c.prs_widest = width;
        var shown: usize = 0;
        var extra: usize = 0;
        var line: usize = 0;
        while (pending(&c) and c.prs_lines < 3 and line < 8) : (line += 1) {
            w.end = 0;
            const budget = if (line == 0) width -| 10 else width;
            if (line == 0) try place(&c, budget) else try placeClosing(&c, budget);
            const text = try strip(a, w.buffered());
            try testing.expect(prim.visibleWidth(text) <= budget);
            shown += std.mem.count(u8, text, "#");
            if (std.mem.lastIndexOfScalar(u8, text, '+')) |at| extra += try std.fmt.parseInt(usize, text[at + 1 ..], 10);
        }
        if (c.prs_lines > 0) try testing.expectEqual(es.len, shown + extra);
    }
}

test "place without a budget shows three PRs then +N" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const es = [_]Entry{ ent("a", null, 1, 0), ent("b", null, 2, 1), ent("c", null, 3, 2), ent("d", null, 4, 3), ent("e", null, 5, 4) };
    var c = placeCtx(ar.allocator(), &es, &w, &opt);
    const got = try placeLines(ar.allocator(), &c, &w, &.{null});
    try testing.expectEqualStrings("a #1 review  b #2 review  c #3 review +2", got[0]);
    try testing.expectEqual(es.len, c.prs_next);
}

test "place writes nothing when no entry fits" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const es = [_]Entry{ent("a", null, 1, 0)};
    var c = placeCtx(ar.allocator(), &es, &w, &opt);
    const got = try placeLines(ar.allocator(), &c, &w, &.{ 5, 0 });
    try testing.expectEqualStrings("", got[0]);
    try testing.expectEqualStrings("", got[1]);
    try testing.expectEqual(@as(u8, 0), c.prs_lines);
    try testing.expectEqual(@as(usize, 0), c.prs_next);
}

test "writeEntry bolds the current repo and links the number" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const opt: @import("../options.zig").Opt = .{};
    const o: prim.Out = .{ .w = &w, .p = @import("../theme.zig").themes[0][1], .opt = &opt };
    var e = ent("infra", "m", 31, 0);
    e.current_repo = true;
    try writeEntry(o, e, true);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\x1b[1m") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\x1b]8;;https://h/pull\x1b\\") != null);
    w.end = 0;
    try writeEntry(o, e, false);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\x1b[1m") == null);
    try testing.expectEqualStrings("m #31 review", try strip(ar.allocator(), w.buffered()));
}

test "candidates drop repos and branches with control bytes" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try repoFiles(d, io, "ok", "master", "git@github.com:acme/ok.git");
    try repoFiles(d, io, "evil-origin", "master", "git@github.com:acme/ev\x1b]0;PWNED\x07il.git");
    try repoFiles(d, io, "evil-head", "m\x1b]52;c;x\x07x", "git@github.com:acme/fine.git");
    const root = try d.realPathFileAlloc(io, ".", a);
    const json_text = try std.fmt.allocPrint(a,
        \\{{"workspace":{{"current_dir":"{0s}/ok","added_dirs":["{0s}/evil-origin","{0s}/evil-head"]}}}}
    , .{root});
    var c = ctxFor(a, try parse(a, json_text), try xdgEnviron(a, root));

    const got = candidates(&c);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("ok", got[0].repo.name);
}
