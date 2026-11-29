//! GitHub GraphQL adapter: builds the PR query and maps the response.

const std = @import("std");
const Allocator = std.mem.Allocator;
const forge = @import("forge.zig");
const git = @import("../git.zig");
const http = @import("http.zig");

const gql =
    "query($o:String!,$n:String!,$b:String!){repository(owner:$o,name:$n){pullRequests(headRefName:$b,states:OPEN,first:1){nodes{number url isDraft reviewDecision commits(last:1){nodes{commit{statusCheckRollup{state}}}}}}}}";

/// GraphQL request body. The token is never part of it.
pub fn query(arena: Allocator, repo: git.Repo, branch: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{
        .query = gql,
        .variables = .{ .o = repo.owner, .n = repo.name, .b = branch },
    }, .{}, &aw.writer);
    return aw.written();
}

const Rollup = struct { state: ?[]const u8 = null };
const Commit = struct { statusCheckRollup: ?Rollup = null };
const CommitNode = struct { commit: ?Commit = null };
const Node = struct {
    number: u64,
    url: []const u8,
    isDraft: bool = false,
    reviewDecision: ?[]const u8 = null,
    commits: ?struct { nodes: []const CommitNode = &.{} } = null,
};
const Response = struct {
    errors: ?std.json.Value = null,
    data: ?struct {
        repository: ?struct {
            pullRequests: struct { nodes: []const Node = &.{} },
        } = null,
    } = null,
};

pub fn parse(arena: Allocator, body: []const u8) !forge.PrStatus {
    const r = try std.json.parseFromSliceLeaky(Response, arena, body, .{ .ignore_unknown_fields = true });
    if (r.errors != null) return error.ForgeError;
    const repo = (r.data orelse return error.ForgeError).repository orelse return error.ForgeError;
    const nodes = repo.pullRequests.nodes;
    if (nodes.len == 0) return .none;
    const n = nodes[0];

    const review: forge.Review = if (n.isDraft) .draft else if (n.reviewDecision) |d| blk: {
        if (std.mem.eql(u8, d, "APPROVED")) break :blk .approved;
        if (std.mem.eql(u8, d, "CHANGES_REQUESTED")) break :blk .changes_requested;
        break :blk .pending;
    } else .pending;

    var ci: forge.Ci = .none;
    if (n.commits) |c| if (c.nodes.len > 0) if (c.nodes[0].commit) |cm| if (cm.statusCheckRollup) |ru| if (ru.state) |s| {
        if (std.mem.eql(u8, s, "SUCCESS")) {
            ci = .success;
        } else if (std.mem.eql(u8, s, "FAILURE") or std.mem.eql(u8, s, "ERROR")) {
            ci = .failure;
        } else {
            ci = .pending;
        }
    };
    return .{ .open = .{ .number = n.number, .url = n.url, .review = review, .ci = ci } };
}

pub fn fetch(h: *http.Http, api_base: []const u8, repo: git.Repo, branch: []const u8) !forge.PrStatus {
    const url = try std.fmt.allocPrint(h.arena, "{s}/graphql", .{api_base});
    const body = try query(h.arena, repo, branch);
    return parse(h.arena, try h.post(url, body));
}

const repo_t: git.Repo = .{ .host = "github.com", .owner = "acme", .name = "widgets" };

test "parse open approved success" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try parse(arena.allocator(), @embedFile("testdata/github-open.json"));
    try std.testing.expectEqual(@as(u64, 42), s.open.number);
    try std.testing.expectEqualStrings("https://github.com/acme/widgets/pull/42", s.open.url);
    try std.testing.expectEqual(forge.Review.approved, s.open.review);
    try std.testing.expectEqual(forge.Ci.success, s.open.ci);
}

test "parse empty nodes is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try parse(arena.allocator(), @embedFile("testdata/github-none.json"));
    try std.testing.expect(s == .none);
}

test "parse draft is draft with pending ci" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try parse(arena.allocator(), @embedFile("testdata/github-draft.json"));
    try std.testing.expectEqual(forge.Review.draft, s.open.review);
    try std.testing.expectEqual(forge.Ci.pending, s.open.ci);
}

test "parse errors and null repository are ForgeError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.ForgeError, parse(arena.allocator(), "{\"errors\":[{\"message\":\"x\"}]}"));
    try std.testing.expectError(error.ForgeError, parse(arena.allocator(), "{\"data\":{\"repository\":null}}"));
}

test "parse maps changes requested, null rollup and failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cr = try parse(a, "{\"data\":{\"repository\":{\"pullRequests\":{\"nodes\":[{\"number\":1,\"url\":\"u\",\"isDraft\":false,\"reviewDecision\":\"CHANGES_REQUESTED\",\"commits\":{\"nodes\":[{\"commit\":{\"statusCheckRollup\":null}}]}}]}}}}");
    try std.testing.expectEqual(forge.Review.changes_requested, cr.open.review);
    try std.testing.expectEqual(forge.Ci.none, cr.open.ci);
    const f = try parse(a, "{\"data\":{\"repository\":{\"pullRequests\":{\"nodes\":[{\"number\":1,\"url\":\"u\",\"isDraft\":false,\"reviewDecision\":null,\"commits\":{\"nodes\":[{\"commit\":{\"statusCheckRollup\":{\"state\":\"ERROR\"}}}]}}]}}}}");
    try std.testing.expectEqual(forge.Review.pending, f.open.review);
    try std.testing.expectEqual(forge.Ci.failure, f.open.ci);
}

test "query is valid JSON and round-trips a quoted branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try query(a, repo_t, "fix\"x");
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const vars = v.object.get("variables").?.object;
    try std.testing.expectEqualStrings("fix\"x", vars.get("b").?.string);
    try std.testing.expectEqualStrings("acme", vars.get("o").?.string);
    try std.testing.expectEqualStrings("widgets", vars.get("n").?.string);
}
