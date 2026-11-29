//! Bitbucket Cloud REST adapter: finds the open pull for a branch, then its CI.

const std = @import("std");
const Allocator = std.mem.Allocator;
const forge = @import("forge.zig");
const git = @import("../git.zig");
const http = @import("http.zig");
const pathSeg = @import("forgejo.zig").pathSeg;

/// The `q` filter is percent-encoded whole; `"` and `\` in the branch are
/// backslash-escaped first. `fields` is literal (commas and dots are safe).
pub fn pullsUrl(arena: Allocator, api_base: []const u8, repo: git.Repo, branch: []const u8) ![]const u8 {
    var esc: std.ArrayList(u8) = .empty;
    for (branch) |c| {
        if (c == '"' or c == '\\') try esc.append(arena, '\\');
        try esc.append(arena, c);
    }
    const q = try std.fmt.allocPrint(arena, "source.branch.name=\"{s}\" AND state=\"OPEN\"", .{esc.items});
    return std.fmt.allocPrint(
        arena,
        "{s}/repositories/{s}/{s}/pullrequests?q={s}&fields=values.id,values.links.html.href,values.draft,values.participants",
        .{ api_base, try pathSeg(arena, repo.owner), try pathSeg(arena, repo.name), try pathSeg(arena, q) },
    );
}

const Participant = struct { approved: bool = false, state: ?[]const u8 = null };
const Pull = struct {
    id: u64,
    links: struct { html: struct { href: []const u8 } },
    draft: bool = false,
    participants: []const Participant = &.{},
};

pub fn parsePulls(arena: Allocator, body: []const u8) !?forge.Pr {
    const R = struct { values: []const Pull = &.{} };
    const r = try std.json.parseFromSliceLeaky(R, arena, body, .{ .ignore_unknown_fields = true });
    if (r.values.len == 0) return null;
    const p = r.values[0];
    var review: forge.Review = .pending;
    if (p.draft) {
        review = .draft;
    } else {
        var approved = false;
        for (p.participants) |x| {
            if (x.state) |s| if (std.mem.eql(u8, s, "changes_requested")) {
                review = .changes_requested;
                break;
            };
            if (x.approved) approved = true;
        } else if (approved) review = .approved;
    }
    return .{ .number = p.id, .url = p.links.html.href, .review = review, .ci = .none };
}

const max_status_pages = 5;

pub const StatusPage = struct { ci: forge.Ci, next: ?[]const u8 };

/// One page of statuses: its own verdict plus the `next` link, if any.
pub fn parseStatusPage(arena: Allocator, body: []const u8) !StatusPage {
    const R = struct {
        values: []const struct { state: []const u8 = "" } = &.{},
        next: ?[]const u8 = null,
    };
    const r = try std.json.parseFromSliceLeaky(R, arena, body, .{ .ignore_unknown_fields = true });
    var ci: forge.Ci = .none;
    for (r.values) |v| {
        if (std.mem.eql(u8, v.state, "FAILED") or std.mem.eql(u8, v.state, "STOPPED")) {
            ci = .failure;
            break;
        }
        ci = mergeCi(ci, if (std.mem.eql(u8, v.state, "INPROGRESS")) .pending else .success);
    }
    return .{ .ci = ci, .next = r.next };
}

/// Failure beats pending beats success beats none.
fn mergeCi(a: forge.Ci, b: forge.Ci) forge.Ci {
    const rank = struct {
        fn of(c: forge.Ci) u8 {
            return switch (c) {
                .none => 0,
                .success => 1,
                .pending => 2,
                .failure => 3,
            };
        }
    }.of;
    return if (rank(b) > rank(a)) b else a;
}

pub fn parseStatuses(arena: Allocator, body: []const u8) !forge.Ci {
    return (try parseStatusPage(arena, body)).ci;
}

/// A `next` link is only followed when it stays under the API base, so a
/// hostile or garbled link cannot steer the request (or its token) elsewhere.
fn followable(api_base: []const u8, next: []const u8) bool {
    return std.mem.startsWith(u8, next, api_base) and next.len > api_base.len and next[api_base.len] == '/';
}

pub fn fetch(h: *http.Http, api_base: []const u8, repo: git.Repo, branch: []const u8) !forge.PrStatus {
    var pr = (try parsePulls(h.arena, try h.get(try pullsUrl(h.arena, api_base, repo, branch)))) orelse return .none;
    var url: []const u8 = try std.fmt.allocPrint(h.arena, "{s}/repositories/{s}/{s}/pullrequests/{d}/statuses?pagelen=100", .{
        api_base, try pathSeg(h.arena, repo.owner), try pathSeg(h.arena, repo.name), pr.number,
    });
    var ci: forge.Ci = .none;
    var page: usize = 0;
    while (true) : (page += 1) {
        const sp = try parseStatusPage(h.arena, try h.get(url));
        ci = mergeCi(ci, sp.ci);
        if (ci == .failure) break; // nothing later can change the verdict
        const next = sp.next orelse break;
        // An incomplete read must not be reported as green.
        if (page + 1 >= max_status_pages or !followable(api_base, next)) return error.IncompletePages;
        url = next;
    }
    pr.ci = ci;
    return .{ .open = pr };
}

test "pullsUrl encodes the query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try pullsUrl(a, "https://api.bitbucket.org/2.0", .{ .host = "bitbucket.org", .owner = "acme", .name = "widgets" }, "feature/x");
    try std.testing.expect(std.mem.indexOf(u8, u, "feature%2Fx") != null);
    try std.testing.expect(std.mem.indexOfAny(u8, u, " \"") == null);
    try std.testing.expect(std.mem.startsWith(u8, u, "https://api.bitbucket.org/2.0/repositories/acme/widgets/pullrequests?q="));
    const q = try pullsUrl(a, "b", .{ .host = "h", .owner = "o", .name = "r" }, "a\"b\\c");
    try std.testing.expect(std.mem.indexOf(u8, q, "a%5C%22b%5C%5Cc") != null);
}

test "parsePulls review matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parsePulls(a, @embedFile("testdata/bitbucket-pulls.json"))).?;
    try std.testing.expectEqual(@as(u64, 12), p.number);
    try std.testing.expectEqualStrings("https://bitbucket.org/acme/widgets/pull-requests/12", p.url);
    try std.testing.expectEqual(forge.Review.changes_requested, p.review);
    try std.testing.expectEqual(forge.Ci.none, p.ci);
    const h = "{\"values\":[{\"id\":1,\"links\":{\"html\":{\"href\":\"u\"}},";
    try std.testing.expect((try parsePulls(a, "{\"values\":[]}")) == null);
    try std.testing.expectEqual(forge.Review.draft, (try parsePulls(a, h ++ "\"draft\":true,\"participants\":[{\"approved\":true}]}]}")).?.review);
    try std.testing.expectEqual(forge.Review.approved, (try parsePulls(a, h ++ "\"participants\":[{\"role\":\"PARTICIPANT\",\"approved\":false,\"state\":null},{\"approved\":true,\"state\":\"approved\"}]}]}")).?.review);
    try std.testing.expectEqual(forge.Review.pending, (try parsePulls(a, h ++ "\"participants\":[{\"approved\":false,\"state\":null}]}]}")).?.review);
    try std.testing.expectEqual(forge.Review.pending, (try parsePulls(a, h ++ "\"participants\":[]}]}")).?.review);
}

test "parseStatuses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(forge.Ci.none, try parseStatuses(a, "{\"values\":[]}"));
    try std.testing.expectEqual(forge.Ci.failure, try parseStatuses(a, @embedFile("testdata/bitbucket-statuses.json")));
    try std.testing.expectEqual(forge.Ci.failure, try parseStatuses(a, "{\"values\":[{\"state\":\"STOPPED\"}]}"));
    try std.testing.expectEqual(forge.Ci.pending, try parseStatuses(a, "{\"values\":[{\"state\":\"SUCCESSFUL\"},{\"state\":\"INPROGRESS\"}]}"));
    try std.testing.expectEqual(forge.Ci.success, try parseStatuses(a, "{\"values\":[{\"state\":\"SUCCESSFUL\"}]}"));
}

test "status pages merge with failure precedence and expose next" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p1 = try parseStatusPage(a, "{\"values\":[{\"state\":\"SUCCESSFUL\"}],\"next\":\"https://api/2.0/x?page=2\"}");
    try std.testing.expectEqual(forge.Ci.success, p1.ci);
    try std.testing.expectEqualStrings("https://api/2.0/x?page=2", p1.next.?);
    const p2 = try parseStatusPage(a, "{\"values\":[{\"state\":\"FAILED\"}]}");
    try std.testing.expect(p2.next == null);
    try std.testing.expectEqual(forge.Ci.failure, mergeCi(p1.ci, p2.ci));
    try std.testing.expectEqual(forge.Ci.pending, mergeCi(.success, .pending));
    try std.testing.expectEqual(forge.Ci.success, mergeCi(.none, .success));
}

test "followable keeps next links under the api base" {
    try std.testing.expect(followable("https://api.bitbucket.org/2.0", "https://api.bitbucket.org/2.0/r?page=2"));
    try std.testing.expect(!followable("https://api.bitbucket.org/2.0", "https://evil.example/2.0/r"));
    try std.testing.expect(!followable("https://api.bitbucket.org/2.0", "https://api.bitbucket.org/2.0.evil/r"));
}
