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

pub fn parseStatuses(arena: Allocator, body: []const u8) !forge.Ci {
    const R = struct { values: []const struct { state: []const u8 = "" } = &.{} };
    const r = try std.json.parseFromSliceLeaky(R, arena, body, .{ .ignore_unknown_fields = true });
    if (r.values.len == 0) return .none;
    var pending = false;
    for (r.values) |v| {
        if (std.mem.eql(u8, v.state, "FAILED") or std.mem.eql(u8, v.state, "STOPPED")) return .failure;
        if (std.mem.eql(u8, v.state, "INPROGRESS")) pending = true;
    }
    return if (pending) .pending else .success;
}

pub fn fetch(h: *http.Http, api_base: []const u8, repo: git.Repo, branch: []const u8) !forge.PrStatus {
    var pr = (try parsePulls(h.arena, try h.get(try pullsUrl(h.arena, api_base, repo, branch)))) orelse return .none;
    const surl = try std.fmt.allocPrint(h.arena, "{s}/repositories/{s}/{s}/pullrequests/{d}/statuses", .{
        api_base, try pathSeg(h.arena, repo.owner), try pathSeg(h.arena, repo.name), pr.number,
    });
    pr.ci = try parseStatuses(h.arena, try h.get(surl));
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
