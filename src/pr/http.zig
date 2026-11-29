//! Thin blocking HTTP wrapper over `std.http.Client`. Network I/O lives here
//! and is not unit-tested; only the pure helpers are.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Scheme = enum { bearer, token };
pub const Auth = struct { scheme: Scheme, value: []const u8 };

pub const max_response = 1024 * 1024;

pub const Error = error{ HttpStatus, BadToken, ResponseTooLarge, InsecureUrl };

/// Formats the Authorization header value. The token only ever goes here.
/// A token with CR or LF would inject headers (and trips a std assert).
pub fn authHeader(arena: Allocator, auth: Auth) ![]const u8 {
    if (std.mem.findAny(u8, auth.value, "\r\n") != null) return error.BadToken;
    const word = switch (auth.scheme) {
        .bearer => "Bearer",
        .token => "token",
    };
    return std.fmt.allocPrint(arena, "{s} {s}", .{ word, auth.value });
}

/// A credential never travels over cleartext: with auth set, only `https://`
/// is allowed. Unauthenticated requests are left alone.
pub fn requireTlsForAuth(has_auth: bool, url: []const u8) Error!void {
    if (!has_auth) return;
    const scheme = "https://";
    if (url.len < scheme.len or !std.ascii.eqlIgnoreCase(url[0..scheme.len], scheme)) return error.InsecureUrl;
}

pub fn checkStatus(status: std.http.Status) Error!void {
    if (status.class() != .success) return error.HttpStatus;
}

/// Builds the fetch options. Redirects are not followed at all (a 3xx
/// surfaces as HttpStatus), so the token only ever reaches the URL given.
/// It goes in `headers.authorization`: std 0.17.1 keeps `privileged_headers`
/// but never writes them to the wire. With no token, `.omit` stops std from
/// deriving basic auth from URL userinfo. `hdrs` must outlive the call.
pub fn fetchOptions(
    url: []const u8,
    payload: ?[]const u8,
    auth_value: ?[]const u8,
    out: *std.Io.Writer,
    hdrs: *[2]std.http.Header,
) std.http.Client.FetchOptions {
    hdrs.* = .{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Content-Type", .value = "application/json" },
    };
    return .{
        .location = .{ .url = url },
        .payload = payload,
        .response_writer = out,
        .redirect_behavior = .unhandled,
        .headers = .{
            .user_agent = .{ .override = "claude-statusline" },
            .authorization = if (auth_value) |v| .{ .override = v } else .omit,
        },
        .extra_headers = if (payload != null) hdrs[0..2] else hdrs[0..1],
    };
}

pub const Http = struct {
    client: std.http.Client,
    arena: Allocator,
    auth: ?Auth,

    pub fn init(arena: Allocator, io: std.Io, auth: ?Auth) Http {
        return .{ .client = .{ .allocator = arena, .io = io }, .arena = arena, .auth = auth };
    }

    pub fn deinit(self: *Http) void {
        self.client.deinit();
    }

    pub fn get(self: *Http, url: []const u8) ![]const u8 {
        return self.send(url, null);
    }

    pub fn post(self: *Http, url: []const u8, body: []const u8) ![]const u8 {
        return self.send(url, body);
    }

    // std.http.Client.fetch exposes no per-request timeout (only
    // ConnectTcpOptions.timeout, unreachable from fetch), so the refresher
    // arms SIGALRM against a hung request.
    fn send(self: *Http, url: []const u8, payload: ?[]const u8) ![]const u8 {
        try requireTlsForAuth(self.auth != null, url);
        const buf = try self.arena.alloc(u8, max_response);
        var out: std.Io.Writer = .fixed(buf);
        const av: ?[]const u8 = if (self.auth) |a| try authHeader(self.arena, a) else null;
        var hdrs: [2]std.http.Header = undefined;
        const res = self.client.fetch(fetchOptions(url, payload, av, &out, &hdrs)) catch |e| switch (e) {
            error.WriteFailed => return error.ResponseTooLarge,
            else => return e,
        };
        try checkStatus(res.status);
        return out.buffered();
    }
};

test "requireTlsForAuth refuses cleartext only when authenticated" {
    try std.testing.expectError(error.InsecureUrl, requireTlsForAuth(true, "http://forge.example/api"));
    try std.testing.expectError(error.InsecureUrl, requireTlsForAuth(true, "ftp://x"));
    try std.testing.expectError(error.InsecureUrl, requireTlsForAuth(true, "https:/x"));
    try requireTlsForAuth(true, "https://forge.example/api");
    try requireTlsForAuth(true, "HTTPS://forge.example/api");
    try requireTlsForAuth(false, "http://127.0.0.1:9");
}

test "authHeader rejects CR and LF in the token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.BadToken, authHeader(a, .{ .scheme = .bearer, .value = "a\r\nX: y" }));
    try std.testing.expectError(error.BadToken, authHeader(a, .{ .scheme = .token, .value = "a\nb" }));
}

test "fetchOptions sends the token in an emitted header and refuses redirects" {
    var w: std.Io.Writer.Discarding = .init(&.{});
    var hdrs: [2]std.http.Header = undefined;
    const o = fetchOptions("http://x/y", "{}", "Bearer t", &w.writer, &hdrs);
    try std.testing.expectEqual(std.http.Client.Request.RedirectBehavior.unhandled, o.redirect_behavior.?);
    // std 0.17.1 stores `privileged_headers` but never writes them out.
    try std.testing.expectEqual(@as(usize, 0), o.privileged_headers.len);
    try std.testing.expectEqualStrings("Bearer t", o.headers.authorization.override);
    for (o.extra_headers) |h| try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "authorization"));
    const none = fetchOptions("http://x/y", null, null, &w.writer, &hdrs);
    try std.testing.expect(none.headers.authorization == .omit);
    try std.testing.expectEqual(@as(usize, 1), none.extra_headers.len);
}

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
