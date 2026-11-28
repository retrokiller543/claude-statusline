//! Thin blocking HTTP wrapper over `std.http.Client`. Network I/O lives here
//! and is not unit-tested; only the pure helpers are.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Scheme = enum { bearer, token };
pub const Auth = struct { scheme: Scheme, value: []const u8 };
pub const Error = error{HttpStatus};

/// Formats the Authorization header value. The token only ever goes here.
pub fn authHeader(arena: Allocator, auth: Auth) ![]const u8 {
    const word = switch (auth.scheme) {
        .bearer => "Bearer",
        .token => "token",
    };
    return std.fmt.allocPrint(arena, "{s} {s}", .{ word, auth.value });
}

pub fn checkStatus(status: std.http.Status) Error!void {
    if (status.class() != .success) return error.HttpStatus;
}

pub const Http = struct {
    client: std.http.Client,
    arena: Allocator,
    auth: ?Auth,

    pub fn init(arena: Allocator, io: std.Io, auth: ?Auth) Http {
        return .{ .client = .{ .allocator = arena, .io = io }, .arena = arena, .auth = auth };
    }

    pub fn get(self: *Http, url: []const u8) ![]const u8 {
        return self.send(url, null);
    }

    pub fn post(self: *Http, url: []const u8, body: []const u8) ![]const u8 {
        return self.send(url, body);
    }

    // std.http.Client.fetch exposes no per-request timeout (only
    // ConnectTcpOptions.timeout, unreachable from fetch), so the refresher's
    // 30 s lock staleness is the backstop against a hung request.
    fn send(self: *Http, url: []const u8, payload: ?[]const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        var hdrs: [2]std.http.Header = .{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Content-Type", .value = "application/json" },
        };
        const extra: []const std.http.Header = if (payload != null) hdrs[0..2] else hdrs[0..1];
        const res = try self.client.fetch(.{
            .location = .{ .url = url },
            .payload = payload,
            .response_writer = &out.writer,
            .headers = .{
                .user_agent = .{ .override = "claude-statusline" },
                .authorization = if (self.auth) |a| .{ .override = try authHeader(self.arena, a) } else .default,
            },
            .extra_headers = extra,
        });
        try checkStatus(res.status);
        return out.written();
    }
};

test "authHeader formats each scheme" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Bearer abc", try authHeader(a, .{ .scheme = .bearer, .value = "abc" }));
    try std.testing.expectEqualStrings("token abc", try authHeader(a, .{ .scheme = .token, .value = "abc" }));
}

test "checkStatus maps non-2xx to HttpStatus" {
    try checkStatus(.ok);
    try checkStatus(.created);
    try std.testing.expectError(error.HttpStatus, checkStatus(.not_found));
    try std.testing.expectError(error.HttpStatus, checkStatus(.internal_server_error));
    try std.testing.expectError(error.HttpStatus, checkStatus(.moved_permanently));
}
