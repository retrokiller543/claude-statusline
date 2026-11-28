//! The detached PR refresher (`--refresh-pr`) and `--pr-debug`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const forge = @import("forge.zig");
const cache = @import("cache.zig");
const http = @import("http.zig");
const auth = @import("auth.zig");
const github = @import("github.zig");
const forgejo = @import("forgejo.zig");
const bitbucket = @import("bitbucket.zig");
const git = @import("../git.zig");

/// Test seam for `fetchRecord`: stands in for the forge adapters.
pub const Fetcher = *const fn (h: *http.Http, api_base: []const u8, repo: git.Repo, branch: []const u8) anyerror!forge.PrStatus;

/// Seconds before SIGALRM ends a refresher, hung request or not.
const budget_s = 10;

/// One fetch, folded into a cache record. Never fails: any error becomes an
/// `error` record that keeps the last PR seen, unless the last fetch said
/// there was none. `log`, when given, hears every step but never the token.
pub fn fetchRecord(
    arena: Allocator,
    io: std.Io,
    environ: std.process.Environ,
    repo: git.Repo,
    branch: []const u8,
    overrides: []const forge.Override,
    now: i64,
    prev: ?cache.Record,
    log: ?*std.Io.Writer,
    fetcher: ?Fetcher,
) cache.Record {
    if (fetchStatus(arena, io, environ, repo, branch, overrides, log, fetcher)) |s| switch (s) {
        .none => return .{ .fetched_at = now, .outcome = .none, .last = null },
        .open => |p| return .{ .fetched_at = now, .outcome = .ok, .last = p },
    } else |e| {
        say(log, "error:   {s}\n", .{@errorName(e)});
        const last = if (prev) |p| switch (p.outcome) {
            .ok, .@"error" => p.last,
            .none => null,
        } else null;
        return .{ .fetched_at = now, .outcome = .@"error", .last = last };
    }
}

fn fetchStatus(
    arena: Allocator,
    io: std.Io,
    environ: std.process.Environ,
    repo: git.Repo,
    branch: []const u8,
    overrides: []const forge.Override,
    log: ?*std.Io.Writer,
    fetcher: ?Fetcher,
) !forge.PrStatus {
    const s = try fetchRaw(arena, io, environ, repo, branch, overrides, log, fetcher);
    switch (s) {
        .open => |p| if (!forge.safeUrl(p.url)) return error.BadUrl,
        .none => {},
    }
    return s;
}

fn fetchRaw(
    arena: Allocator,
    io: std.Io,
    environ: std.process.Environ,
    repo: git.Repo,
    branch: []const u8,
    overrides: []const forge.Override,
    log: ?*std.Io.Writer,
    fetcher: ?Fetcher,
) !forge.PrStatus {
    const logins = auth.teaLogins(arena, io, environ);
    var tea_hosts: std.ArrayList([]const u8) = .empty;
    for (logins) |l| {
        try tea_hosts.append(arena, auth.urlHost(l.url));
        if (l.ssh_host) |h| try tea_hosts.append(arena, h);
    }
    const kind = forge.detect(repo.host, overrides, tea_hosts.items);
    const override_api = for (overrides) |o| {
        if (std.ascii.eqlIgnoreCase(o.host, repo.host)) break o.api;
    } else null;
    const tea_url = if (kind == .forgejo) if (auth.loginFor(logins, repo.host)) |l| l.url else null else null;
    const base = try forge.apiBase(arena, kind, repo.host, override_api, tea_url);
    say(log, "forge:   {s}\napi:     {s}\n", .{ @tagName(kind), try auth.stripUserinfo(arena, base) });

    // Keyed on the API host, so an override pointing elsewhere never gets
    // the real host's token.
    // A Forgejo env token goes only to a host the user named: an override or
    // a tea login. Unknown hosts get an unauthenticated request.
    const known = override_api != null or hasOverride(overrides, repo.host) or auth.loginFor(logins, repo.host) != null;
    const tok = auth.token(arena, io, environ, kind, auth.urlHost(base), logins, known);
    say(log, "token:   {s}\n", .{if (tok.source == .none) "none" else tok.name});
    // GitHub's GraphQL and Bitbucket answer nothing useful anonymously;
    // a Forgejo host may serve public repos.
    if (tok.value == null and kind != .forgejo) return error.NoToken;

    const a: ?http.Auth = if (tok.value) |v| .{ .scheme = auth.scheme(kind), .value = v } else null;
    var h = http.Http.init(arena, io, a);
    defer h.deinit();
    if (fetcher) |f| return f(&h, base, repo, branch);
    return switch (kind) {
        .github => github.fetch(&h, base, repo, branch),
        .forgejo => forgejo.fetch(&h, base, repo, branch),
        .bitbucket => bitbucket.fetch(&h, base, repo, branch),
    };
}

fn hasOverride(overrides: []const forge.Override, host: []const u8) bool {
    for (overrides) |o| if (std.ascii.eqlIgnoreCase(o.host, host)) return true;
    return false;
}

fn say(log: ?*std.Io.Writer, comptime fmt: []const u8, args: anytype) void {
    if (log) |w| w.print(fmt, args) catch {};
}

/// `--forge V` pairs, and nothing else. Null on anything malformed.
pub fn parseOverrides(arena: Allocator, args: []const []const u8) ?[]forge.Override {
    var out: std.ArrayList(forge.Override) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (!std.mem.eql(u8, args[i], "--forge") or i + 1 == args.len) return null;
        const o = forge.parseOverride(args[i + 1]) orelse return null;
        out.append(arena, o) catch return null;
    }
    return out.items;
}

/// Asks the kernel to deliver SIGALRM after `budget_s`. Its default action
/// ends the process; the record write is tmp+rename and the lock goes stale,
/// so dying anywhere is safe. std.http has no per-request timeout to use.
fn armTimeout() void {
    if (builtin.link_libc) {
        _ = std.c.alarm(budget_s);
    } else if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        // struct itimerval { it_interval, it_value }; ITIMER_REAL is 0.
        const tv = [2]linux.timeval{ .{ .sec = 0, .usec = 0 }, .{ .sec = budget_s, .usec = 0 } };
        _ = linux.syscall3(.setitimer, 0, @intFromPtr(&tv), 0);
    }
}

/// The detached child: `args` are what follows `--refresh-pr`, namely
/// `host owner name branch path [--forge V]...`. Prints nothing, ever.
pub fn run(arena: Allocator, io: std.Io, environ: std.process.Environ, args: []const [:0]const u8) void {
    armTimeout();
    if (args.len < 5) return;
    const path = args[4];
    defer cache.unlock(arena, io, path);

    const repo: git.Repo = .{ .host = args[0], .owner = args[1], .name = args[2] };
    const rest = arena.alloc([]const u8, args.len - 5) catch return;
    for (args[5..], rest) |a, *r| r.* = a;
    const overrides = parseOverrides(arena, rest) orelse return;

    const prev = cache.read(arena, io, path);
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const rec = fetchRecord(arena, io, environ, repo, args[3], overrides, now, prev, null, null);
    store(arena, io, path, rec);
}

/// An unstorable record would look missing and respawn a refresher on every
/// render; an error record, which always stores, makes it back off instead.
fn store(arena: Allocator, io: std.Io, path: []const u8, rec: cache.Record) void {
    cache.writeAtomic(arena, io, path, rec) catch {
        cache.writeAtomic(arena, io, path, .{ .fetched_at = rec.fetched_at, .outcome = .@"error", .last = null }) catch {};
    };
}

/// `--pr-debug`: one fetch for `cwd`, explained on stdout. The cache is
/// neither read nor written.
pub fn debug(arena: Allocator, io: std.Io, environ: std.process.Environ, cwd: []const u8, overrides: []const forge.Override) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    try explain(arena, io, environ, cwd, overrides, &fw.interface, null);
    try fw.interface.flush();
}

fn explain(
    arena: Allocator,
    io: std.Io,
    environ: std.process.Environ,
    cwd: []const u8,
    overrides: []const forge.Override,
    w: *std.Io.Writer,
    fetcher: ?Fetcher,
) !void {
    const url = git.originUrl(arena, io, cwd) orelse return w.writeAll("repo:    none (no origin remote)\n");
    const repo = git.parseRemote(arena, url) orelse return w.writeAll("repo:    none (origin is not a hosted remote)\n");
    try w.print("repo:    {s}/{s}/{s}\n", .{ repo.host, repo.owner, repo.name });
    const branch = switch (git.readHead(arena, io, cwd) orelse return w.writeAll("branch:  none\n")) {
        .branch => |b| b,
        .detached => return w.writeAll("branch:  none (detached HEAD)\n"),
    };
    try w.print("branch:  {s}\n", .{branch});

    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const rec = fetchRecord(arena, io, environ, repo, branch, overrides, now, null, w, fetcher);
    try w.print("outcome: {s}\n", .{@tagName(rec.outcome)});
    if (rec.last) |p| try w.print("pr:      #{d} {s}\nreview:  {s}\nci:      {s}\n", .{ p.number, p.url, @tagName(p.review), @tagName(p.ci) });
}

const testing = std.testing;

fn testEnviron(comptime entries: []const [:0]const u8) std.process.Environ {
    const S = struct {
        const block: [:null]const ?[*:0]const u8 = blk: {
            var a: [entries.len:null]?[*:0]const u8 = undefined;
            for (entries, 0..) |e, i| a[i] = e.ptr;
            const final = a;
            break :blk &final;
        };
    };
    return .{ .block = .{ .slice = S.block } };
}

const t_repo: git.Repo = .{ .host = "git.example", .owner = "acme", .name = "widgets" };
const t_pr: forge.Pr = .{ .number = 42, .url = "https://git.example/acme/widgets/pulls/42", .review = .approved, .ci = .success };

fn stubError(_: *http.Http, _: []const u8, _: git.Repo, _: []const u8) anyerror!forge.PrStatus {
    return error.HttpStatus;
}

fn stubNone(_: *http.Http, _: []const u8, _: git.Repo, _: []const u8) anyerror!forge.PrStatus {
    return .none;
}

fn stubOpen(_: *http.Http, _: []const u8, _: git.Repo, _: []const u8) anyerror!forge.PrStatus {
    return .{ .open = t_pr };
}

var stub_calls: usize = 0;

fn stubCounted(_: *http.Http, _: []const u8, _: git.Repo, _: []const u8) anyerror!forge.PrStatus {
    stub_calls += 1;
    return .none;
}

fn testFetch(a: Allocator, env: std.process.Environ, repo: git.Repo, prev: ?cache.Record, f: Fetcher) cache.Record {
    return fetchRecord(a, testing.io, env, repo, "feature/x", &.{}, 1000, prev, null, f);
}

test "fetchRecord keeps the last good PR across an error" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = testEnviron(&.{"FORGEJO_TOKEN=t"});

    const after_ok = testFetch(a, env, t_repo, .{ .fetched_at = 1, .outcome = .ok, .last = t_pr }, stubError);
    try testing.expectEqual(cache.Outcome.@"error", after_ok.outcome);
    try testing.expectEqual(@as(i64, 1000), after_ok.fetched_at);
    try testing.expectEqual(@as(u64, 42), after_ok.last.?.number);

    const after_err = testFetch(a, env, t_repo, .{ .fetched_at = 1, .outcome = .@"error", .last = t_pr }, stubError);
    try testing.expectEqual(@as(u64, 42), after_err.last.?.number);

    const after_none = testFetch(a, env, t_repo, .{ .fetched_at = 1, .outcome = .none, .last = null }, stubError);
    try testing.expectEqual(cache.Outcome.@"error", after_none.outcome);
    try testing.expect(after_none.last == null);

    const fresh = testFetch(a, env, t_repo, null, stubError);
    try testing.expectEqual(cache.Outcome.@"error", fresh.outcome);
    try testing.expect(fresh.last == null);
}

test "fetchRecord maps none and open" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = testEnviron(&.{"FORGEJO_TOKEN=t"});

    const none = testFetch(a, env, t_repo, .{ .fetched_at = 1, .outcome = .ok, .last = t_pr }, stubNone);
    try testing.expectEqual(cache.Outcome.none, none.outcome);
    try testing.expect(none.last == null);

    const open = testFetch(a, env, t_repo, null, stubOpen);
    try testing.expectEqual(cache.Outcome.ok, open.outcome);
    try testing.expectEqual(@as(u64, 42), open.last.?.number);
}

test "fetchRecord makes no request for bitbucket without a token" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = testEnviron(&.{"BITBUCKET_TOKEN="});
    const bb: git.Repo = .{ .host = "bitbucket.org", .owner = "acme", .name = "widgets" };

    stub_calls = 0;
    const r = testFetch(a, env, bb, null, stubCounted);
    try testing.expectEqual(cache.Outcome.@"error", r.outcome);
    try testing.expectEqual(@as(usize, 0), stub_calls);

    // A forgejo host may serve public repos, so it fetches anyway.
    _ = testFetch(a, testEnviron(&.{}), t_repo, null, stubCounted);
    try testing.expectEqual(@as(usize, 1), stub_calls);
}

test parseOverrides {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const two = parseOverrides(a, &.{ "--forge", "h=github@https://h/api", "--forge", "g=forgejo" }).?;
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("https://h/api", two[0].api.?);
    try testing.expectEqual(forge.Forge.forgejo, two[1].kind);
    try testing.expectEqual(@as(usize, 0), parseOverrides(a, &.{}).?.len);
    try testing.expect(parseOverrides(a, &.{"--forge"}) == null);
    try testing.expect(parseOverrides(a, &.{ "--forge", "x=gitlab" }) == null);
    try testing.expect(parseOverrides(a, &.{ "--theme", "dark" }) == null);
}

test "explain names the token source, never its value" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/feature/x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[remote \"origin\"]\n\turl = https://git.example/acme/widgets.git\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    var aw: std.Io.Writer.Allocating = .init(a);
    const env = testEnviron(&.{"FORGEJO_TOKEN=s3cr3t-value"});
    try explain(a, io, env, root, &.{.{ .host = "git.example", .kind = .forgejo, .api = null }}, &aw.writer, stubOpen);
    const out = aw.written();
    try testing.expectEqualStrings(
        \\repo:    git.example/acme/widgets
        \\branch:  feature/x
        \\forge:   forgejo
        \\api:     https://git.example/api/v1
        \\token:   FORGEJO_TOKEN
        \\outcome: ok
        \\pr:      #42 https://git.example/acme/widgets/pulls/42
        \\review:  approved
        \\ci:      success
        \\
    , out);
    try testing.expect(std.mem.indexOf(u8, out, "s3cr3t") == null);

    aw.clearRetainingCapacity();
    try explain(a, io, testEnviron(&.{}), "/", &.{}, &aw.writer, stubOpen);
    try testing.expectEqualStrings("repo:    none (no origin remote)\n", aw.written());
}

test "explain sends no env Forgejo token to an unknown host" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[remote \"origin\"]\n\turl = https://evil.example/o/r\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var aw: std.Io.Writer.Allocating = .init(a);
    try explain(a, io, testEnviron(&.{"FORGEJO_TOKEN=s3cr3t-value"}), root, &.{}, &aw.writer, stubNone);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "token:   none\n") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "s3cr3t") == null);
}

test "explain strips userinfo from the api base" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[remote \"origin\"]\n\turl = https://h.example/o/r\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var aw: std.Io.Writer.Allocating = .init(a);
    const ovs = [_]forge.Override{.{ .host = "h.example", .kind = .forgejo, .api = "https://user:pw@h.example/api/v1" }};
    try explain(a, io, testEnviron(&.{}), root, &ovs, &aw.writer, stubNone);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "api:     https://h.example/api/v1\n") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "pw") == null);
}

fn stubBadUrl(_: *http.Http, _: []const u8, _: git.Repo, _: []const u8) anyerror!forge.PrStatus {
    return .{ .open = .{ .number = 1, .url = "https://h/\x1b]52;c;AAAA\x07", .review = .pending, .ci = .none } };
}

test "fetchRecord turns an unsafe url into a cached error" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r = testFetch(a, testEnviron(&.{"FORGEJO_TOKEN=t"}), t_repo, null, stubBadUrl);
    try testing.expectEqual(cache.Outcome.@"error", r.outcome);
    try testing.expect(r.last == null);
}

test "store falls back to an error record when the record is unstorable" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "rec" });
    const bad: forge.Pr = .{ .number = 1, .url = "https://h/\x1b", .review = .pending, .ci = .none };
    store(a, io, path, .{ .fetched_at = 500, .outcome = .ok, .last = bad });
    const got = cache.read(a, io, path).?;
    try testing.expectEqual(cache.Outcome.@"error", got.outcome);
    try testing.expectEqual(@as(i64, 500), got.fetched_at);
    try testing.expect(got.last == null);
}
