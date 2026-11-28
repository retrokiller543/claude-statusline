//! Git without git. Nothing here imports the segment layer, so it can be used
//! from anywhere that has an arena and an `Io`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const ws = " \n\r\t";

pub const Repo = struct { host: []const u8, owner: []const u8, name: []const u8 };

pub const GitDir = struct {
    /// Where HEAD lives: the worktree's own directory for a linked worktree.
    git_dir: []const u8,
    /// Where config and refs live: the main repository's `.git`.
    common_dir: []const u8,
};

fn readSmall(arena: Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(65536)) catch null;
}

/// `rel` is relative to `base`, unless it is already absolute.
fn resolveFrom(arena: Allocator, base: []const u8, rel: []const u8) ?[]const u8 {
    if (std.fs.path.isAbsolute(rel)) return rel;
    return std.fs.path.join(arena, &.{ base, rel }) catch null;
}

const Located = struct { git_dir: []const u8, head: []const u8 };

/// Walk up from `start` to the nearest directory whose `.git` (directory, or
/// a worktree/submodule file saying `gitdir: <path>`) has a readable HEAD.
/// This is the whole cost of `readBranch`; nothing else is touched.
fn locate(arena: Allocator, io: std.Io, start: []const u8) ?Located {
    var p = start;
    while (true) {
        var git_dir: []const u8 = std.fs.path.join(arena, &.{ p, ".git" }) catch return null;

        if (readSmall(arena, io, git_dir)) |body| {
            if (std.mem.indexOfScalar(u8, body, ':')) |i| {
                const target = std.mem.trim(u8, body[i + 1 ..], ws);
                git_dir = resolveFrom(arena, p, target) orelse return null;
            }
        }

        const head_path = std.fs.path.join(arena, &.{ git_dir, "HEAD" }) catch return null;
        if (readSmall(arena, io, head_path)) |head| return .{ .git_dir = git_dir, .head = head };

        p = std.fs.path.dirname(p) orelse return null;
    }
}

/// Like `locate`, then follows `commondir` (linked worktrees) to find where
/// config lives. Only callers that need the config pay for the extra reads.
pub fn findGitDir(arena: Allocator, io: std.Io, start: []const u8) ?GitDir {
    const loc = locate(arena, io, start) orelse return null;
    var common = loc.git_dir;
    const cd_path = std.fs.path.join(arena, &.{ loc.git_dir, "commondir" }) catch return null;
    if (readSmall(arena, io, cd_path)) |body| {
        const rel = std.mem.trim(u8, body, ws);
        if (rel.len > 0) common = resolveFrom(arena, loc.git_dir, rel) orelse return null;
    }
    return .{ .git_dir = loc.git_dir, .common_dir = common };
}

/// The main working tree's root: the parent of the common dir, when that is a
/// `.git` directory. Normalises first, since git writes `../..` into a linked
/// worktree's `commondir`. Null for bare repositories and relative paths.
pub fn mainRoot(arena: Allocator, gd: GitDir) ?[]const u8 {
    const common = std.fs.path.resolve(arena, &.{gd.common_dir}) catch return null;
    if (!std.fs.path.isAbsolute(common)) return null;
    if (!std.mem.eql(u8, std.fs.path.basename(common), ".git")) return null;
    return std.fs.path.dirname(common);
}

/// Absolute paths of the directories under `<root>/.claude/worktrees/`, sorted
/// by name. Symlinked entries are skipped. Empty on any error, and for a
/// relative `root`. Entries are not opened.
pub fn claudeWorktrees(arena: Allocator, io: std.Io, root: []const u8) [][]const u8 {
    if (!std.fs.path.isAbsolute(root)) return &.{};
    const dir_path = std.fs.path.join(arena, &.{ root, ".claude", "worktrees" }) catch return &.{};
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);

    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch return &.{}) |e| {
        if (e.kind != .directory) continue;
        const p = std.fs.path.join(arena, &.{ dir_path, e.name }) catch return &.{};
        out.append(arena, p) catch return &.{};
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out.items;
}

/// Branch name straight out of `.git/HEAD`. Forking `git symbolic-ref` costs
/// more CPU than this entire program, for a string sitting in a file.
pub fn readBranch(arena: Allocator, io: std.Io, start: []const u8) ?[]const u8 {
    return switch (readHead(arena, io, start) orelse return null) {
        inline else => |s| s,
    };
}

/// What HEAD points at: a branch name, or a short sha when detached.
pub const Head = union(enum) { branch: []const u8, detached: []const u8 };

/// `readBranch` that also says whether HEAD is detached, for the same reads.
pub fn readHead(arena: Allocator, io: std.Io, start: []const u8) ?Head {
    const loc = locate(arena, io, start) orelse return null;
    return parseHead(loc.head);
}

/// HEAD of an already-located git dir.
pub fn headOf(arena: Allocator, io: std.Io, gd: GitDir) ?Head {
    const path = std.fs.path.join(arena, &.{ gd.git_dir, "HEAD" }) catch return null;
    return parseHead(readSmall(arena, io, path) orelse return null);
}

fn parseHead(body: []const u8) Head {
    const t = std.mem.trim(u8, body, ws);
    const prefix = "ref: refs/heads/";
    if (std.mem.startsWith(u8, t, prefix)) return .{ .branch = t[prefix.len..] };
    return .{ .detached = if (t.len > 7) t[0..7] else t };
}

/// The `url` of `[remote "origin"]` in the repository's shared config.
pub fn originUrl(arena: Allocator, io: std.Io, start: []const u8) ?[]const u8 {
    return originOf(arena, io, findGitDir(arena, io, start) orelse return null);
}

/// `originUrl` for an already-located git dir.
pub fn originOf(arena: Allocator, io: std.Io, gd: GitDir) ?[]const u8 {
    const cfg_path = std.fs.path.join(arena, &.{ gd.common_dir, "config" }) catch return null;
    const cfg = readSmall(arena, io, cfg_path) orelse return null;

    var in_origin = false;
    var lines = std.mem.splitScalar(u8, cfg, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, ws);
        if (line.len == 0) continue;
        if (line[0] == '[') {
            in_origin = isOriginHeader(line);
            continue;
        }
        if (!in_origin) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..eq], ws), "url")) continue;
        const v = decodeValue(arena, line[eq + 1 ..]) orelse return null;
        return if (v.len > 0) v else null;
    }
    return null;
}

/// A git-config value as git reads it: `"` toggles quoting, `\\`, `\"`, `\n`,
/// `\t` and `\b` are escapes, and an unquoted `#` or `;` starts a comment.
/// Whitespace is trimmed except inside quotes. Null on a malformed value
/// (unterminated quote, unknown escape).
fn decodeValue(arena: Allocator, raw: []const u8) ?[]const u8 {
    const src = std.mem.trim(u8, raw, ws);
    var out = std.ArrayList(u8).initCapacity(arena, src.len) catch return null;
    var quoted = false;
    // Length up to which output is protected from trailing-space trimming.
    var keep: usize = 0;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        switch (c) {
            '\\' => {
                i += 1;
                if (i >= src.len) return null;
                out.appendAssumeCapacity(switch (src[i]) {
                    'n' => '\n',
                    't' => '\t',
                    'b' => 0x08,
                    '\\', '"' => src[i],
                    else => return null,
                });
                keep = out.items.len;
            },
            '"' => {
                quoted = !quoted;
                keep = out.items.len;
            },
            '#', ';' => if (quoted) {
                out.appendAssumeCapacity(c);
                keep = out.items.len;
            } else break,
            else => {
                out.appendAssumeCapacity(c);
                if (quoted) keep = out.items.len;
            },
        }
    }
    if (quoted) return null;
    var end = out.items.len;
    while (end > keep and (out.items[end - 1] == ' ' or out.items[end - 1] == '\t')) end -= 1;
    return out.items[0..end];
}

fn isOriginHeader(line: []const u8) bool {
    const close = std.mem.indexOfScalar(u8, line, ']') orelse return false;
    const inner = std.mem.trim(u8, line[1..close], ws);
    if (inner.len < 6 or !std.ascii.eqlIgnoreCase(inner[0..6], "remote")) return false;
    return std.mem.eql(u8, std.mem.trim(u8, inner[6..], ws), "\"origin\"");
}

/// False when `s` holds a control byte. Repo names and branches come from files
/// in directories that were never cd'd into, and reach the terminal verbatim.
pub fn isPlain(s: []const u8) bool {
    for (s) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}

/// Understands the forms git itself accepts for a hosted remote. Credentials
/// and ports are dropped on the floor; they never reach a `Repo`. The host is
/// lowercased into `arena` only when it needs it.
pub fn parseRemote(arena: Allocator, url: []const u8) ?Repo {
    const u = std.mem.trim(u8, url, ws);
    var host: []const u8 = undefined;
    var path: []const u8 = undefined;

    if (std.mem.find(u8, u, "://")) |i| {
        const scheme = u[0..i];
        const known = [_][]const u8{ "ssh", "git+ssh", "http", "https" };
        for (known) |k| {
            if (std.ascii.eqlIgnoreCase(scheme, k)) break;
        } else return null;
        const rest = u[i + 3 ..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        var auth = rest[0..slash];
        if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| auth = auth[at + 1 ..];
        if (std.mem.indexOfScalar(u8, auth, ':')) |c| auth = auth[0..c];
        host = auth;
        path = rest[slash + 1 ..];
    } else {
        // scp-like: [user@]host:path, where the colon precedes any slash.
        const colon = std.mem.indexOfScalar(u8, u, ':') orelse return null;
        if (std.mem.indexOfScalar(u8, u[0..colon], '/') != null) return null;
        var h = u[0..colon];
        if (std.mem.lastIndexOfScalar(u8, h, '@')) |at| h = h[at + 1 ..];
        host = h;
        path = u[colon + 1 ..];
    }
    if (host.len == 0) return null;

    path = std.mem.trim(u8, path, "/");
    if (std.mem.endsWith(u8, path, ".git")) path = path[0 .. path.len - 4];
    path = std.mem.trimEnd(u8, path, "/");
    const last = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    const owner = path[0..last];
    const name = path[last + 1 ..];
    if (owner.len == 0 or name.len == 0) return null;

    const lower = arena.alloc(u8, host.len) catch return null;
    for (host, 0..) |ch, k| lower[k] = std.ascii.toLower(ch);
    return .{ .host = lower, .owner = owner, .name = name };
}

const testing = std.testing;

fn expectRepo(host: []const u8, owner: []const u8, name: []const u8, got: ?Repo) !void {
    const r = got orelse return error.TestExpectedRepo;
    try testing.expectEqualStrings(host, r.host);
    try testing.expectEqualStrings(owner, r.owner);
    try testing.expectEqualStrings(name, r.name);
}

test parseRemote {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try expectRepo("github.com", "acme", "widgets", parseRemote(a, "git@github.com:acme/widgets.git"));
    try expectRepo("git.tosic.nu", "tosic.killer", "statusline", parseRemote(a, "ssh://git@git.tosic.nu:2222/tosic.killer/statusline.git"));
    try expectRepo("github.com", "acme", "widgets", parseRemote(a, "https://user:secret@GitHub.com/acme/widgets/\n"));
    try expectRepo("gitlab.com", "grp/sub", "proj", parseRemote(a, "https://gitlab.com/grp/sub/proj.git"));
    try expectRepo("bitbucket.org", "team", "repo", parseRemote(a, "git@bitbucket.org:team/repo"));
    try expectRepo("example.com", "o", "r", parseRemote(a, "git+ssh://example.com/o/r.git"));
    try testing.expect(parseRemote(a, "https://github.com/acme") == null);
    try testing.expect(parseRemote(a, "ftp://github.com/acme/widgets") == null);
    try testing.expect(parseRemote(a, "/local/path/repo") == null);
    try testing.expect(parseRemote(a, "") == null);

    const r = parseRemote(a, "https://user:secret@GitHub.com/acme/widgets/\n").?;
    try testing.expect(std.mem.find(u8, r.host, "secret") == null);
    try testing.expect(std.mem.find(u8, r.owner, "secret") == null);
    try testing.expect(std.mem.find(u8, r.name, "secret") == null);
}

test "originUrl reads a worktree's common config" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(io, "main/.git/worktrees/wt");
    try d.createDirPath(io, "wt");
    try d.createDirPath(io, "wt/sub/deep");
    const url = "git@github.com:acme/widgets.git";
    try d.writeFile(io, .{ .sub_path = "main/.git/HEAD", .data = "ref: refs/heads/trunk\n" });
    try d.writeFile(io, .{
        .sub_path = "main/.git/config",
        .data = "[core]\n\turl = wrong\n[remote \"upstream\"]\n\turl = nope\n[remote \"origin\"]\n\tFetch = x\n\tURL =  " ++ url ++ " \n[branch \"m\"]\n\turl = later\n",
    });
    try d.writeFile(io, .{ .sub_path = "main/.git/worktrees/wt/HEAD", .data = "ref: refs/heads/feat\n" });
    try d.writeFile(io, .{ .sub_path = "main/.git/worktrees/wt/commondir", .data = "../..\n" });
    // Relative gitdir: resolved against the directory holding the .git file.
    try d.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: ../main/.git/worktrees/wt\n" });

    const root = try d.realPathFileAlloc(io, ".", a);
    const wt = try std.fs.path.join(a, &.{ root, "wt/sub/deep" });
    const main = try std.fs.path.join(a, &.{ root, "main" });

    try testing.expectEqualStrings(url, originUrl(a, io, wt).?);
    try testing.expectEqualStrings(url, originUrl(a, io, main).?);
    try testing.expectEqualStrings("feat", readBranch(a, io, wt).?);
    try testing.expectEqualStrings("trunk", readBranch(a, io, main).?);
    try testing.expectEqualStrings("feat", readHead(a, io, wt).?.branch);

    try d.writeFile(io, .{ .sub_path = "main/.git/HEAD", .data = "0123456789abcdef0123456789abcdef01234567\n" });
    try testing.expectEqualStrings("0123456", readHead(a, io, main).?.detached);
    try testing.expectEqualStrings("0123456", readBranch(a, io, main).?);

    // Absolute gitdir works too.
    const abs = try std.fmt.allocPrint(a, "gitdir: {s}/main/.git/worktrees/wt\n", .{root});
    try d.writeFile(io, .{ .sub_path = "wt/.git", .data = abs });
    try testing.expectEqualStrings(url, originUrl(a, io, wt).?);
}

test "originUrl decodes quotes and comments" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(io, "r/.git");
    try d.writeFile(io, .{ .sub_path = "r/.git/HEAD", .data = "ref: refs/heads/m\n" });
    const root = try d.realPathFileAlloc(io, "r", a);
    const url = "https://github.com/acme/widgets.git";
    const cases = [_]struct { raw: []const u8, want: ?[]const u8 }{
        .{ .raw = "url = \"" ++ url ++ "\"", .want = url },
        .{ .raw = "url = " ++ url ++ " # mirror", .want = url },
        .{ .raw = "url = " ++ url ++ " ; mirror", .want = url },
        .{ .raw = "url = \"" ++ url ++ "\"  # c", .want = url },
        .{ .raw = "url = \"https://h/a#b\"", .want = "https://h/a#b" },
        .{ .raw = "url = https://h/\\\"x", .want = "https://h/\"x" },
        .{ .raw = "url = \"unterminated", .want = null },
        .{ .raw = "url = # nothing", .want = null },
    };
    for (cases) |c| {
        const cfg = try std.fmt.allocPrint(a, "[remote \"origin\"]\n\t{s}\n", .{c.raw});
        try d.writeFile(io, .{ .sub_path = "r/.git/config", .data = cfg });
        const got = originUrl(a, io, root);
        if (c.want) |w| try testing.expectEqualStrings(w, got.?) else try testing.expect(got == null);
    }
}

test mainRoot {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("/r", mainRoot(a, .{ .git_dir = "/r/.git", .common_dir = "/r/.git" }).?);
    try testing.expectEqualStrings("/r", mainRoot(a, .{ .git_dir = "/r/.git/worktrees/x", .common_dir = "/r/.git" }).?);
    try testing.expectEqualStrings("/r", mainRoot(a, .{ .git_dir = "/r/.git/worktrees/x", .common_dir = "/r/.git/worktrees/x/../.." }).?);
    try testing.expect(mainRoot(a, .{ .git_dir = "/r/repo.git", .common_dir = "/r/repo.git" }) == null);
    try testing.expect(mainRoot(a, .{ .git_dir = ".git", .common_dir = ".git" }) == null);
}

test "mainRoot of a linked worktree with a ../.. commondir" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(io, "r/.git/worktrees/w");
    try d.createDirPath(io, "wt");
    const root = try d.realPathFileAlloc(io, "r", a);
    try d.writeFile(io, .{ .sub_path = "r/.git/HEAD", .data = "ref: refs/heads/m\n" });
    try d.writeFile(io, .{ .sub_path = "r/.git/worktrees/w/HEAD", .data = "ref: refs/heads/w\n" });
    try d.writeFile(io, .{ .sub_path = "r/.git/worktrees/w/commondir", .data = "../..\n" });
    const gitfile = try std.fmt.allocPrint(a, "gitdir: {s}/.git/worktrees/w\n", .{root});
    try d.writeFile(io, .{ .sub_path = "wt/.git", .data = gitfile });

    const wt = try d.realPathFileAlloc(io, "wt", a);
    const gd = findGitDir(a, io, wt).?;
    try testing.expectEqualStrings(root, mainRoot(a, gd).?);
}

test claudeWorktrees {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(io, "r/.claude/worktrees/b");
    try d.createDirPath(io, "r/.claude/worktrees/a");
    try d.writeFile(io, .{ .sub_path = "r/.claude/worktrees/c", .data = "x" });
    const root = try d.realPathFileAlloc(io, "r", a);

    const got = claudeWorktrees(a, io, root);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, ".claude/worktrees/a" }), got[0]);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, ".claude/worktrees/b" }), got[1]);

    try d.createDirPath(io, "empty");
    const none = claudeWorktrees(a, io, try d.realPathFileAlloc(io, "empty", a));
    try testing.expectEqual(@as(usize, 0), none.len);
    try testing.expectEqual(@as(usize, 0), claudeWorktrees(a, io, "rel").len);
}
