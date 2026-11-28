//! The `prs` segment's data: which (repo, branch) pairs this session touches,
//! and the open PRs found for them, grouped by repo.

const std = @import("std");
const forge = @import("forge.zig");
const cache = @import("cache.zig");
const segment = @import("segment.zig");
const json = @import("../json.zig");
const git = @import("../git.zig");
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
    const block = try a.allocSentinel(?[*:0]const u8, 1, null);
    block[0] = entry.ptr;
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
