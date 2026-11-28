//! Forge kinds, host detection and API base URLs. Pure: no I/O, std only.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Forge = enum { github, forgejo, bitbucket };
pub const Review = enum { approved, changes_requested, pending, draft };
pub const Ci = enum { none, pending, success, failure };
pub const Pr = struct { number: u64, url: []const u8, review: Review, ci: Ci };
pub const PrStatus = union(enum) { none, open: Pr };
pub const Override = struct { host: []const u8, kind: Forge, api: ?[]const u8 };

/// Parses `HOST=KIND` or `HOST=KIND@URL`. The result borrows from `s`.
pub fn parseOverride(s: []const u8) ?Override {
    const eq = std.mem.indexOfScalar(u8, s, '=') orelse return null;
    const host = s[0..eq];
    if (host.len == 0) return null;
    const rest = s[eq + 1 ..];
    const at = std.mem.indexOfScalar(u8, rest, '@');
    const kind = std.meta.stringToEnum(Forge, rest[0 .. at orelse rest.len]) orelse return null;
    var api: ?[]const u8 = null;
    if (at) |i| {
        const url = trimSlash(rest[i + 1 ..]);
        if (url.len == 0) return null;
        api = url;
    }
    return .{ .host = host, .kind = kind, .api = api };
}

fn trimSlash(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "/");
}

/// Longest URL a record may carry; keeps a record well inside the read buffer.
pub const max_url = 2048;

/// A URL that is safe to print into an OSC 8 hyperlink: http(s) only, at most
/// `max_url` bytes, and no control bytes (<= 0x20, 0x7f) or non-ASCII (>= 0x80),
/// so it cannot end the sequence or inject another one.
pub fn safeUrl(url: []const u8) bool {
    if (url.len > max_url) return false;
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return false;
    for (url) |c| if (c <= 0x20 or c >= 0x7f) return false;
    return true;
}

pub fn detect(host: []const u8, overrides: []const Override, tea_hosts: []const []const u8) Forge {
    // A tea-configured host is forgejo, and so is every unknown one, so
    // `tea_hosts` cannot change the answer; it stays for the documented API.
    _ = tea_hosts;
    for (overrides) |o| if (std.ascii.eqlIgnoreCase(o.host, host)) return o.kind;
    if (std.ascii.eqlIgnoreCase(host, "github.com")) return .github;
    if (std.ascii.eqlIgnoreCase(host, "bitbucket.org")) return .bitbucket;
    return .forgejo;
}

pub fn apiBase(arena: Allocator, kind: Forge, host: []const u8, override_api: ?[]const u8, tea_url: ?[]const u8) ![]const u8 {
    if (override_api) |u| return trimSlash(u);
    if (kind == .forgejo) if (tea_url) |u| return std.fmt.allocPrint(arena, "{s}/api/v1", .{trimSlash(u)});
    return switch (kind) {
        .github => if (std.ascii.eqlIgnoreCase(host, "github.com"))
            "https://api.github.com"
        else
            std.fmt.allocPrint(arena, "https://{s}/api", .{host}),
        .forgejo => std.fmt.allocPrint(arena, "https://{s}/api/v1", .{host}),
        .bitbucket => "https://api.bitbucket.org/2.0",
    };
}

fn ov(host: []const u8, kind: Forge) Override {
    return .{ .host = host, .kind = kind, .api = null };
}

test "parseOverride" {
    const o = parseOverride("ghe.corp=github@https://ghe.corp/api").?;
    try std.testing.expectEqualStrings("ghe.corp", o.host);
    try std.testing.expectEqual(Forge.github, o.kind);
    try std.testing.expectEqualStrings("https://ghe.corp/api", o.api.?);
    const p = parseOverride("h=forgejo").?;
    try std.testing.expectEqual(Forge.forgejo, p.kind);
    try std.testing.expect(p.api == null);
    try std.testing.expectEqualStrings("https://x", parseOverride("h=bitbucket@https://x/").?.api.?);
    try std.testing.expect(parseOverride("x=gitlab") == null);
    try std.testing.expect(parseOverride("noequals") == null);
    try std.testing.expect(parseOverride("=github") == null);
    try std.testing.expect(parseOverride("h=github@") == null);
}

test safeUrl {
    try std.testing.expect(safeUrl("https://github.com/acme/widgets/pull/42?x=1#y"));
    try std.testing.expect(safeUrl("http://h/p"));
    try std.testing.expect(!safeUrl("https://h/\x1b]52;c;AAAA\x07"));
    try std.testing.expect(!safeUrl("https://h/\x1b"));
    try std.testing.expect(!safeUrl("https://h/\x07"));
    try std.testing.expect(!safeUrl("https://h/\x7f"));
    try std.testing.expect(!safeUrl("https://h/a b"));
    try std.testing.expect(!safeUrl("https://h/\xc3\xa9"));
    try std.testing.expect(!safeUrl("javascript:alert(1)"));
    try std.testing.expect(!safeUrl("u"));
    try std.testing.expect(!safeUrl(""));
    const pad: [max_url - 10]u8 = @splat('a');
    const long = "https://h/" ++ pad;
    try std.testing.expect(safeUrl(long));
    try std.testing.expect(!safeUrl(long ++ "a"));
}

test "detect" {
    try std.testing.expectEqual(Forge.github, detect("github.com", &.{}, &.{}));
    try std.testing.expectEqual(Forge.bitbucket, detect("bitbucket.org", &.{}, &.{}));
    try std.testing.expectEqual(Forge.github, detect("github-work", &.{ov("github-work", .github)}, &.{}));
    try std.testing.expectEqual(Forge.github, detect("GitHub-Work", &.{ov("github-work", .github)}, &.{}));
    try std.testing.expectEqual(Forge.bitbucket, detect("github.com", &.{ov("github.com", .bitbucket)}, &.{}));
    try std.testing.expectEqual(Forge.forgejo, detect("git.tosic.nu", &.{}, &.{"git.tosic.nu"}));
    try std.testing.expectEqual(Forge.forgejo, detect("unknown.example", &.{}, &.{}));
}

test "apiBase" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const eq = std.testing.expectEqualStrings;

    try eq("https://api.github.com", try apiBase(a, .github, "github.com", null, null));
    try eq("https://ghe.corp/api", try apiBase(a, .github, "ghe.corp", null, null));
    try eq("https://git.tosic.nu/api/v1", try apiBase(a, .forgejo, "git.tosic.nu", null, null));
    try eq("https://api.bitbucket.org/2.0", try apiBase(a, .bitbucket, "bitbucket.org", null, null));
    try eq("https://o/api", try apiBase(a, .forgejo, "h", "https://o/api/", "https://t"));
    try eq("https://git.tosic.nu/api/v1", try apiBase(a, .forgejo, "h", null, "https://git.tosic.nu/"));
    try eq("https://api.github.com", try apiBase(a, .github, "github.com", null, "https://t"));
}
