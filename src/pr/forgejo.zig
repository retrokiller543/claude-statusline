//! Forgejo/Gitea REST adapter: lists open pulls, then reads reviews and CI.

const std = @import("std");
const Allocator = std.mem.Allocator;
const forge = @import("forge.zig");
const git = @import("../git.zig");
const http = @import("http.zig");

pub const Head = struct { number: u64, url: []const u8, sha: []const u8, draft: bool };

const Pull = struct {
    number: u64,
    html_url: []const u8,
    draft: bool = false,
    head: struct { ref: []const u8, sha: []const u8 },
};

/// First pull whose head branch is `branch`.
pub fn parsePulls(arena: Allocator, body: []const u8, branch: []const u8) !?Head {
    const pulls = try std.json.parseFromSliceLeaky([]const Pull, arena, body, .{ .ignore_unknown_fields = true });
    for (pulls) |p| {
        if (std.mem.eql(u8, p.head.ref, branch))
            return .{ .number = p.number, .url = p.html_url, .sha = p.head.sha, .draft = p.draft };
    }
    return null;
}

const ReviewObj = struct {
    id: u64,
    user: ?struct { login: []const u8 = "" } = null,
    state: []const u8 = "",
    dismissed: bool = false,
};

fn counts(r: ReviewObj) bool {
    if (r.dismissed) return false;
    return std.mem.eql(u8, r.state, "APPROVED") or std.mem.eql(u8, r.state, "REQUEST_CHANGES");
}

fn login(r: ReviewObj) []const u8 {
    return if (r.user) |u| u.login else "";
}

/// Latest decisive review per reviewer decides; any change request wins.
pub fn parseReviews(body: []const u8) !forge.Review {
    var buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return reviewVerdict(try parseReviewPage(fba.allocator(), body));
}

fn parseReviewPage(arena: Allocator, body: []const u8) ![]const ReviewObj {
    return std.json.parseFromSliceLeaky([]const ReviewObj, arena, body, .{ .ignore_unknown_fields = true });
}

fn reviewVerdict(revs: []const ReviewObj) forge.Review {
    var approved = false;
    for (revs) |r| {
        if (!counts(r)) continue;
        var latest = true;
        for (revs) |o| {
            if (counts(o) and o.id > r.id and std.mem.eql(u8, login(o), login(r))) latest = false;
        }
        if (!latest) continue;
        if (std.mem.eql(u8, r.state, "REQUEST_CHANGES")) return .changes_requested;
        approved = true;
    }
    return if (approved) .approved else .pending;
}

pub fn parseStatus(body: []const u8) !forge.Ci {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const S = struct { state: []const u8 = "", total_count: u64 = 0 };
    const s = try std.json.parseFromSliceLeaky(S, fba.allocator(), body, .{ .ignore_unknown_fields = true });
    if (s.total_count == 0) return .none;
    if (std.mem.eql(u8, s.state, "success") or std.mem.eql(u8, s.state, "warning")) return .success;
    if (std.mem.eql(u8, s.state, "failure") or std.mem.eql(u8, s.state, "error")) return .failure;
    return .pending;
}

/// Percent-encodes every byte outside the unreserved set.
pub fn pathSeg(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '~' or c == '-') {
            try out.append(arena, c);
        } else {
            try out.print(arena, "%{X:0>2}", .{c});
        }
    }
    return out.items;
}

const max_pages = 5;
const page_limit = 50;

/// Every page of reviews, then the verdict: the latest review per reviewer
/// can sit on any page. Running out of pages is an error, not a verdict.
fn fetchReviews(h: *http.Http, base: []const u8) !forge.Review {
    var all: std.ArrayList(ReviewObj) = .empty;
    var page: usize = 1;
    while (page <= max_pages) : (page += 1) {
        const url = try std.fmt.allocPrint(h.arena, "{s}?limit={d}&page={d}", .{ base, page_limit, page });
        const revs = try parseReviewPage(h.arena, try h.get(url));
        try all.appendSlice(h.arena, revs);
        // A short page is the last one (a server capping below the limit
        // would show up as a short first page; Gitea's default cap is 50).
        if (revs.len < page_limit) return reviewVerdict(all.items);
    }
    return error.IncompletePages;
}

pub fn fetch(h: *http.Http, api_base: []const u8, repo: git.Repo, branch: []const u8) !forge.PrStatus {
    const o = try pathSeg(h.arena, repo.owner);
    const n = try pathSeg(h.arena, repo.name);
    var page: usize = 1;
    const head: Head = while (page <= max_pages) : (page += 1) {
        const url = try std.fmt.allocPrint(h.arena, "{s}/repos/{s}/{s}/pulls?state=open&limit=50&page={d}", .{ api_base, o, n, page });
        const body = try h.get(url);
        if (try parsePulls(h.arena, body, branch)) |m| break m;
        if (std.mem.eql(u8, std.mem.trim(u8, body, " \t\r\n"), "[]")) return .none;
    } else return error.IncompletePages; // out of pages is not proof the PR is absent

    const rurl = try std.fmt.allocPrint(h.arena, "{s}/repos/{s}/{s}/pulls/{d}/reviews", .{ api_base, o, n, head.number });
    const review: forge.Review = if (head.draft) .draft else try fetchReviews(h, rurl);
    const surl = try std.fmt.allocPrint(h.arena, "{s}/repos/{s}/{s}/commits/{s}/status", .{ api_base, o, n, try pathSeg(h.arena, head.sha) });
    const ci = try parseStatus(try h.get(surl));
    return .{ .open = .{ .number = head.number, .url = head.url, .review = review, .ci = ci } };
}

test "parsePulls picks the matching branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = (try parsePulls(a, @embedFile("testdata/forgejo-pulls.json"), "feature/x")).?;
    try std.testing.expectEqual(@as(u64, 9), h.number);
    try std.testing.expectEqualStrings("https://git.example/acme/widgets/pulls/9", h.url);
    try std.testing.expectEqualStrings("bbb222", h.sha);
    try std.testing.expect(!h.draft);
    try std.testing.expect((try parsePulls(a, @embedFile("testdata/forgejo-pulls.json"), "nope")) == null);
    try std.testing.expect((try parsePulls(a, "[]", "x")) == null);
}

test "parseReviews latest per reviewer" {
    try std.testing.expectEqual(forge.Review.changes_requested, try parseReviews(@embedFile("testdata/forgejo-reviews.json")));
    try std.testing.expectEqual(forge.Review.approved, try parseReviews(@embedFile("testdata/forgejo-reviews-approved.json")));
    try std.testing.expectEqual(forge.Review.pending, try parseReviews(@embedFile("testdata/forgejo-reviews-comment.json")));
    try std.testing.expectEqual(forge.Review.pending, try parseReviews("[]"));
}

test "reviewVerdict sees a later change request from another page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p1 = try parseReviewPage(a, "[{\"id\":1,\"user\":{\"login\":\"a\"},\"state\":\"APPROVED\"}]");
    const p2 = try parseReviewPage(a, "[{\"id\":5,\"user\":{\"login\":\"a\"},\"state\":\"REQUEST_CHANGES\"}]");
    try std.testing.expectEqual(forge.Review.approved, reviewVerdict(p1));
    try std.testing.expectEqual(forge.Review.changes_requested, reviewVerdict(&.{ p1[0], p2[0] }));
}

test "parseReviews skips dismissed reviews" {
    const body = "[{\"id\":1,\"user\":{\"login\":\"a\"},\"state\":\"APPROVED\"},{\"id\":2,\"user\":{\"login\":\"a\"},\"state\":\"REQUEST_CHANGES\",\"dismissed\":true}]";
    try std.testing.expectEqual(forge.Review.approved, try parseReviews(body));
}

test "parseStatus" {
    try std.testing.expectEqual(forge.Ci.none, try parseStatus(@embedFile("testdata/forgejo-status-none.json")));
    try std.testing.expectEqual(forge.Ci.failure, try parseStatus(@embedFile("testdata/forgejo-status.json")));
    try std.testing.expectEqual(forge.Ci.success, try parseStatus("{\"state\":\"success\",\"total_count\":1}"));
    try std.testing.expectEqual(forge.Ci.success, try parseStatus("{\"state\":\"warning\",\"total_count\":1}"));
    try std.testing.expectEqual(forge.Ci.pending, try parseStatus("{\"state\":\"pending\",\"total_count\":1}"));
    try std.testing.expectEqual(forge.Ci.failure, try parseStatus("{\"state\":\"error\",\"total_count\":1}"));
}

test "pathSeg percent-encodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a.b_c~d-E9", try pathSeg(a, "a.b_c~d-E9"));
    try std.testing.expectEqualStrings("a%2Fb%20c%25", try pathSeg(a, "a/b c%"));
}
