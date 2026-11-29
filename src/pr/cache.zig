//! On-disk PR cache: one small record per repo+branch, plus a refresh lock.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const forge = @import("forge.zig");
const git = @import("../git.zig");

pub const Outcome = enum { ok, none, @"error" };
pub const Record = struct { fetched_at: i64, outcome: Outcome, last: ?forge.Pr };

const ttl_ok: i64 = 60;
const ttl_error: i64 = 300;
const lock_stale: i64 = 30;
const max_record = 4096;

pub fn cacheDir(arena: Allocator, environ: std.process.Environ) ?[]const u8 {
    return cacheDirFrom(arena, environ.getPosix("XDG_CACHE_HOME"), environ.getPosix("HOME"), builtin.os.tag);
}

pub fn cacheDirFrom(arena: Allocator, xdg: ?[]const u8, home: ?[]const u8, os_tag: std.Target.Os.Tag) ?[]const u8 {
    const sub = "claude-statusline/pr";
    if (xdg) |x| if (x.len > 0) return std.fs.path.join(arena, &.{ x, sub }) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    const mid = if (os_tag == .macos) "Library/Caches" else ".cache";
    return std.fs.path.join(arena, &.{ h, mid, sub }) catch null;
}

pub fn escape(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s, 0..) |c, i| {
        const keep = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or (c == '.' and i != 0);
        if (keep) {
            try out.append(arena, c);
        } else {
            try out.print(arena, "%{X:0>2}", .{c});
        }
    }
    return out.items;
}

/// Longest path component we emit. NAME_MAX is 255 on common filesystems;
/// the rest is room for the longest suffix appended to a record name:
/// `.lock.take` (10) or `.tmp.<pid>` (up to 16).
const max_component = 200;
const digest_hex = 24;

/// `escape`, but never longer than `max_component`. An over-long name keeps a
/// prefix and ends in `~` plus a SHA-256 digest of the whole input. `~` is
/// always percent-encoded by `escape`, so a shortened name cannot collide with
/// an unshortened one, and the digest keeps distinct long names apart. Names
/// that already fit are untouched, so existing cache entries stay valid.
pub fn component(arena: Allocator, s: []const u8) ![]const u8 {
    const full = try escape(arena, s);
    if (full.len <= max_component) return full;

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s, &digest, .{});
    var cut: usize = max_component - 1 - digest_hex;
    // Do not slice a %XX triple in half.
    if (full[cut - 1] == '%') cut -= 1 else if (cut >= 2 and full[cut - 2] == '%') cut -= 2;
    return std.fmt.allocPrint(arena, "{s}~{x}", .{ full[0..cut], digest[0 .. digest_hex / 2] });
}

pub fn recordPath(arena: Allocator, dir: []const u8, repo: git.Repo, branch: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{
        dir,
        try component(arena, repo.host),
        try component(arena, repo.owner),
        try component(arena, repo.name),
        try component(arena, branch),
    });
}

pub fn parse(arena: Allocator, body: []const u8) ?Record {
    var it = std.mem.splitScalar(u8, body, '\n');
    const first = std.mem.trimEnd(u8, it.next() orelse return null, "\r");
    if (!std.mem.eql(u8, first, "v1")) return null;

    var fetched_at: ?i64 = null;
    var outcome: ?Outcome = null;
    var number: ?u64 = null;
    var url: ?[]const u8 = null;
    var review: ?forge.Review = null;
    var ci: ?forge.Ci = null;
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const key = line[0..sp];
        const val = line[sp + 1 ..];
        if (std.mem.eql(u8, key, "fetched_at")) {
            fetched_at = std.fmt.parseInt(i64, val, 10) catch return null;
        } else if (std.mem.eql(u8, key, "outcome")) {
            outcome = std.meta.stringToEnum(Outcome, val) orelse return null;
        } else if (std.mem.eql(u8, key, "number")) {
            number = std.fmt.parseInt(u64, val, 10) catch return null;
        } else if (std.mem.eql(u8, key, "url")) {
            if (!forge.safeUrl(val)) return null;
            url = arena.dupe(u8, val) catch return null;
        } else if (std.mem.eql(u8, key, "review")) {
            review = std.meta.stringToEnum(forge.Review, val) orelse return null;
        } else if (std.mem.eql(u8, key, "ci")) {
            ci = std.meta.stringToEnum(forge.Ci, val) orelse return null;
        }
    }
    const out = outcome orelse return null;
    var last: ?forge.Pr = null;
    if (number != null and url != null and review != null and ci != null) {
        last = .{ .number = number.?, .url = url.?, .review = review.?, .ci = ci.? };
    }
    if (out == .ok and last == null) return null;
    return .{ .fetched_at = fetched_at orelse return null, .outcome = out, .last = last };
}

pub fn format(w: *std.Io.Writer, rec: Record) !void {
    if (rec.last) |p| {
        if (!forge.safeUrl(p.url)) return error.InvalidUrl;
    }
    try w.print("v1\nfetched_at {d}\noutcome {s}\n", .{ rec.fetched_at, @tagName(rec.outcome) });
    if (rec.last) |p| {
        try w.print("number {d}\nurl {s}\nreview {s}\nci {s}\n", .{ p.number, p.url, @tagName(p.review), @tagName(p.ci) });
    }
}

pub fn isStale(rec: Record, now: i64) bool {
    const ttl: i64 = if (rec.outcome == .@"error") ttl_error else ttl_ok;
    return now - rec.fetched_at > ttl;
}

pub fn read(arena: Allocator, io: std.Io, path: []const u8) ?Record {
    var buf: [max_record]u8 = undefined;
    const body = std.Io.Dir.cwd().readFile(io, path, &buf) catch return null;
    return parse(arena, body);
}

pub fn writeAtomic(arena: Allocator, io: std.Io, path: []const u8, rec: Record) !void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try format(&aw.writer, rec);

    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp.{d}", .{ path, std.posix.system.getpid() });
    errdefer cwd.deleteFile(io, tmp) catch {};
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = aw.written() });
    try cwd.rename(tmp, cwd, path, io);
}

pub fn tryLock(arena: Allocator, io: std.Io, path: []const u8, now: i64) bool {
    const cwd = std.Io.Dir.cwd();
    const lock = std.fmt.allocPrint(arena, "{s}.lock", .{path}) catch return false;
    const body = std.fmt.allocPrint(arena, "{d}\n", .{now}) catch return false;
    if (std.fs.path.dirname(path)) |parent| cwd.createDirPath(io, parent) catch return false;

    if (cwd.writeFile(io, .{ .sub_path = lock, .data = body, .flags = .{ .exclusive = true } })) |_| {
        return true;
    } else |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return false,
    }

    var buf: [64]u8 = undefined;
    const old = cwd.readFile(io, lock, &buf) catch return false;
    if (std.fmt.parseInt(i64, std.mem.trim(u8, old, " \r\n"), 10)) |at| {
        if (now - at <= lock_stale) return false;
    } else |_| {}
    return takeOver(arena, io, lock, old, body, now);
}

/// Replace a lock seen as stale, for at most one caller. Racing takers could
/// each overwrite the lock and all report success, so the swap happens under
/// a `.take` marker created exclusively: whoever holds it re-reads the lock
/// and proceeds only if it is still byte-for-byte what was judged stale.
/// A marker left by a crashed taker is cleared once it is itself stale; that
/// attempt still reports failure and the next render retries.
fn takeOver(arena: Allocator, io: std.Io, lock: []const u8, seen: []const u8, body: []const u8, now: i64) bool {
    const cwd = std.Io.Dir.cwd();
    const marker = std.fmt.allocPrint(arena, "{s}.take", .{lock}) catch return false;
    if (cwd.writeFile(io, .{ .sub_path = marker, .data = body, .flags = .{ .exclusive = true } })) |_| {} else |err| {
        if (err == error.PathAlreadyExists) {
            var mbuf: [64]u8 = undefined;
            const m = cwd.readFile(io, marker, &mbuf) catch return false;
            // An empty or garbled marker (killed mid-create) is as stale as an old one.
            const stale = if (std.fmt.parseInt(i64, std.mem.trim(u8, m, " \r\n"), 10)) |at| now - at > lock_stale else |_| true;
            if (stale) cwd.deleteFile(io, marker) catch {};
        } else {
            // A failed create (ENOSPC, ...) may have left an empty marker behind.
            cwd.deleteFile(io, marker) catch {};
        }
        return false;
    }
    defer cwd.deleteFile(io, marker) catch {};

    var buf: [64]u8 = undefined;
    const cur = cwd.readFile(io, lock, &buf) catch return false;
    if (!std.mem.eql(u8, cur, seen)) return false; // someone else already took it
    cwd.writeFile(io, .{ .sub_path = lock, .data = body }) catch return false;
    return true;
}

pub fn unlock(arena: Allocator, io: std.Io, path: []const u8) void {
    const lock = std.fmt.allocPrint(arena, "{s}.lock", .{path}) catch return;
    std.Io.Dir.cwd().deleteFile(io, lock) catch {};
}

const testing = std.testing;

test "escape keeps safe characters and encodes the rest" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("feature%2Fx", try escape(a, "feature/x"));
    try testing.expectEqualStrings("%2E.", try escape(a, ".."));
    try testing.expectEqualStrings("a.b_c-d", try escape(a, "a.b_c-d"));
    try testing.expect(std.mem.indexOfScalar(u8, try escape(a, "../../etc"), '/') == null);
}

fn rep(a: Allocator, c: u8, n: usize) ![]u8 {
    const b = try a.alloc(u8, n);
    @memset(b, c);
    return b;
}

test "component bounds long names and keeps them distinct" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // Short names are exactly what `escape` gave before.
    try testing.expectEqualStrings("feature%2Fx", try component(a, "feature/x"));

    const b1 = try std.mem.concat(a, u8, &.{ try rep(a, 'a', 120), "/", try rep(a, 'b', 127) });
    const b2 = try std.mem.concat(a, u8, &.{ try rep(a, 'a', 120), "/", try rep(a, 'b', 126), "c" });
    const c1 = try component(a, b1);
    const c2 = try component(a, b2);
    try testing.expect(c1.len <= max_component);
    try testing.expect(!std.mem.eql(u8, c1, c2));
    try testing.expectEqualStrings(c1, try component(a, b1));
    // Room for the longest suffixes within NAME_MAX.
    try testing.expect(c1.len + ".tmp.4194304".len <= 255);
    try testing.expect(c1.len + ".lock.take".len <= 255);
    // A cut never lands inside a %XX triple, whatever the alignment.
    for (0..3) |pad| {
        const s = try std.fmt.allocPrint(a, "{s}{s}", .{ try rep(a, 'x', 150), try rep(a, '/', 100) });
        const n = try component(a, s[pad..]);
        const tilde = std.mem.lastIndexOfScalar(u8, n, '~').?;
        try testing.expect(tilde < 3 or n[tilde - 1] != '%' and n[tilde - 2] != '%');
    }
    // A name that merely looks shortened is escaped, so it cannot collide.
    try testing.expectEqualStrings("a%7E0123", try component(a, "a~0123"));
}

test "recordPath never escapes the cache dir" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try recordPath(a, "/c", .{ .host = "github.com", .owner = "grp/sub", .name = ".." }, "../../x");
    try testing.expect(std.mem.indexOf(u8, p, "/../") == null);
    try testing.expectEqualStrings("/c/github.com/grp%2Fsub/%2E./%2E.%2F..%2Fx", p);
}

test "cacheDirFrom picks XDG, then HOME per OS" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("/x/claude-statusline/pr", cacheDirFrom(a, "/x", "/h", .linux).?);
    try testing.expectEqualStrings("/h/.cache/claude-statusline/pr", cacheDirFrom(a, null, "/h", .linux).?);
    try testing.expectEqualStrings("/h/Library/Caches/claude-statusline/pr", cacheDirFrom(a, "", "/h", .macos).?);
    try testing.expect(cacheDirFrom(a, null, null, .linux) == null);
}

fn roundTrip(a: Allocator, rec: Record) !Record {
    var aw: std.Io.Writer.Allocating = .init(a);
    try format(&aw.writer, rec);
    return parse(a, aw.written()).?;
}

test "records round-trip" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pr: forge.Pr = .{ .number = 42, .url = "https://github.com/acme/widgets/pull/42", .review = .changes_requested, .ci = .success };

    const ok = try roundTrip(a, .{ .fetched_at = 1764300000, .outcome = .ok, .last = pr });
    try testing.expectEqual(@as(i64, 1764300000), ok.fetched_at);
    try testing.expectEqual(Outcome.ok, ok.outcome);
    try testing.expectEqual(@as(u64, 42), ok.last.?.number);
    try testing.expectEqualStrings(pr.url, ok.last.?.url);
    try testing.expectEqual(forge.Review.changes_requested, ok.last.?.review);
    try testing.expectEqual(forge.Ci.success, ok.last.?.ci);

    const none = try roundTrip(a, .{ .fetched_at = 5, .outcome = .none, .last = null });
    try testing.expectEqual(Outcome.none, none.outcome);
    try testing.expect(none.last == null);

    const err = try roundTrip(a, .{ .fetched_at = 7, .outcome = .@"error", .last = pr });
    try testing.expectEqual(Outcome.@"error", err.outcome);
    try testing.expectEqual(@as(u64, 42), err.last.?.number);
}

test "records of every shape round-trip through the read buffer" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "rec" });

    const pad: [forge.max_url - 10]u8 = @splat('a');
    const max_url = "https://h/" ++ pad;
    const small: forge.Pr = .{ .number = 3, .url = "https://h/3", .review = .approved, .ci = .failure };
    const big: forge.Pr = .{ .number = std.math.maxInt(u64), .url = max_url, .review = .changes_requested, .ci = .pending };
    const recs = [_]Record{
        .{ .fetched_at = std.math.maxInt(i64), .outcome = .ok, .last = big },
        .{ .fetched_at = 1, .outcome = .ok, .last = small },
        .{ .fetched_at = 2, .outcome = .none, .last = null },
        .{ .fetched_at = 3, .outcome = .@"error", .last = null },
        .{ .fetched_at = 4, .outcome = .@"error", .last = small },
        .{ .fetched_at = 5, .outcome = .@"error", .last = big },
    };
    for (recs) |rec| {
        try writeAtomic(a, io, path, rec);
        const got = read(a, io, path).?;
        try testing.expectEqual(rec.fetched_at, got.fetched_at);
        try testing.expectEqual(rec.outcome, got.outcome);
        try testing.expectEqual(rec.last == null, got.last == null);
        if (rec.last) |p| {
            try testing.expectEqualStrings(p.url, got.last.?.url);
            try testing.expectEqual(p.number, got.last.?.number);
        }
    }
}

test "parse and format reject unsafe urls" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const over: [forge.max_url]u8 = @splat('a');
    const bad = [_][]const u8{ "https://h/\x1b]52;c;x\x07", "https://h/\x07", "https://h/\x7f", "https://h/a\tb", "javascript:alert(1)", "https://h/" ++ over };
    for (bad) |url| {
        const body = try std.fmt.allocPrint(a, "v1\nfetched_at 1\noutcome ok\nnumber 4\nurl {s}\nreview approved\nci none\n", .{url});
        try testing.expect(parse(a, body) == null);
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const pr: forge.Pr = .{ .number = 1, .url = url, .review = .pending, .ci = .none };
        try testing.expectError(error.InvalidUrl, format(&w, .{ .fetched_at = 1, .outcome = .ok, .last = pr }));
    }
}

test "parse rejects malformed records and ignores unknown keys" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expect(parse(a, "") == null);
    try testing.expect(parse(a, "v1\nfetched_at x") == null);
    try testing.expect(parse(a, "v0\nfetched_at 1\noutcome none\n") == null);
    try testing.expect(parse(a, "fetched_at 1\noutcome none\n") == null);
    try testing.expect(parse(a, "v1\noutcome none\n") == null);
    try testing.expect(parse(a, "v1\nfetched_at 1\n") == null);
    try testing.expect(parse(a, "v1\nfetched_at 1\noutcome ok\nnumber 4\nurl https://x/4\n") == null);
    const r = parse(a, "v1\nfetched_at 1\nfuture thing\noutcome none\n").?;
    try testing.expectEqual(Outcome.none, r.outcome);
}

test "format rejects a url that could corrupt the record" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const bad: forge.Pr = .{ .number = 1, .url = "http://x\nci success", .review = .pending, .ci = .none };
    try testing.expectError(error.InvalidUrl, format(&w, .{ .fetched_at = 1, .outcome = .ok, .last = bad }));
}

test "isStale honours per-outcome ttl" {
    const ok: Record = .{ .fetched_at = 1000, .outcome = .ok, .last = null };
    try testing.expect(!isStale(ok, 1059));
    try testing.expect(isStale(ok, 1061));
    const e: Record = .{ .fetched_at = 1000, .outcome = .@"error", .last = null };
    try testing.expect(!isStale(e, 1299));
    try testing.expect(isStale(e, 1301));
}

test "writeAtomic then read, and missing file reads null" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "h", "o", "n", "b" });

    try testing.expect(read(a, io, path) == null);
    const pr: forge.Pr = .{ .number = 9, .url = "https://h/9", .review = .draft, .ci = .pending };
    try writeAtomic(a, io, path, .{ .fetched_at = 11, .outcome = .ok, .last = pr });
    const got = read(a, io, path).?;
    try testing.expectEqual(@as(u64, 9), got.last.?.number);
    try writeAtomic(a, io, path, .{ .fetched_at = 12, .outcome = .none, .last = null });
    try testing.expectEqual(@as(i64, 12), read(a, io, path).?.fetched_at);
}

test "lock is exclusive until stale or unlocked" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "x", "rec" });

    const now: i64 = 1000;
    try testing.expect(tryLock(a, io, path, now));
    try testing.expect(!tryLock(a, io, path, now + 5));
    try testing.expect(tryLock(a, io, path, now + 31));
    try testing.expect(!tryLock(a, io, path, now + 32));
    unlock(a, io, path);
    try testing.expect(tryLock(a, io, path, now + 33));

    // An unparsable lock is treated as stale.
    const lock = try std.fmt.allocPrint(a, "{s}.lock", .{path});
    try tmp.dir.writeFile(io, .{ .sub_path = "x/rec.lock", .data = "garbage" });
    _ = lock;
    try testing.expect(tryLock(a, io, path, now + 34));
}

test "stale takeover goes to one caller" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "x");
    const root = try tmp.dir.realPathFileAlloc(io, "x", a);
    const path = try std.fs.path.join(a, &.{ root, "rec" });
    const lock = try std.fmt.allocPrint(a, "{s}.lock", .{path});

    try tmp.dir.writeFile(io, .{ .sub_path = "x/rec.lock", .data = "100\n" });
    // Two takers both judged "100\n" stale. The first wins; the second finds
    // the lock already replaced and must back off.
    try testing.expect(takeOver(a, io, lock, "100\n", "200\n", 200));
    try testing.expect(!takeOver(a, io, lock, "100\n", "201\n", 201));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("200\n", try tmp.dir.readFile(io, "x/rec.lock", &buf));
    // The marker is gone afterwards, so a later honest takeover can proceed.
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "x/rec.lock.take", .{}));

    // A live marker blocks a taker; a stale one is cleared for the next try.
    try tmp.dir.writeFile(io, .{ .sub_path = "x/rec.lock.take", .data = "200\n" });
    try testing.expect(!takeOver(a, io, lock, "200\n", "210\n", 210));
    try testing.expect(!takeOver(a, io, lock, "200\n", "300\n", 300));
    try testing.expect(takeOver(a, io, lock, "200\n", "301\n", 301));
}

test "an empty takeover marker is cleared as stale" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "x");
    const root = try tmp.dir.realPathFileAlloc(io, "x", a);
    const lock = try std.fmt.allocPrint(a, "{s}/rec.lock", .{root});
    try tmp.dir.writeFile(io, .{ .sub_path = "x/rec.lock", .data = "100\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "x/rec.lock.take", .data = "" });
    try testing.expect(!takeOver(a, io, lock, "100\n", "200\n", 200));
    try testing.expect(takeOver(a, io, lock, "100\n", "201\n", 201));
}
