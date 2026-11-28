//! Token lookup: environment variables first, then the forge's own CLI
//! (`gh`) or tea's config file. A token value is only ever returned to the
//! caller; nothing here prints or logs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const forge = @import("forge.zig");
const http = @import("http.zig");

pub const TeaLogin = struct { url: []const u8, ssh_host: ?[]const u8, token: ?[]const u8 };

pub const Source = enum { env, gh, tea, none };

pub const Found = struct { value: ?[]const u8, source: Source, name: []const u8 };

const max_config = 64 * 1024;
const max_gh_output = 4096;

pub fn scheme(kind: forge.Forge) http.Scheme {
    return switch (kind) {
        .github, .bitbucket => .bearer,
        .forgejo => .token,
    };
}

fn unquote(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r");
    if (t.len >= 2 and (t[0] == '"' or t[0] == '\'') and t[t.len - 1] == t[0]) return t[1 .. t.len - 1];
    return t;
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else s;
}

/// Minimal YAML: the items under a top-level `logins:` that begin with `- `.
/// Slices point into `body`.
pub fn parseTeaConfig(arena: Allocator, body: []const u8) ![]TeaLogin {
    var out: std.ArrayList(TeaLogin) = .empty;
    var in_logins = false;
    var cur: ?TeaLogin = null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        const text = std.mem.trimStart(u8, line, " \t");
        if (text.len == 0 or text[0] == '#') continue;
        if (line.len == text.len) { // top-level key
            if (cur) |c| try flush(arena, &out, c);
            cur = null;
            in_logins = std.mem.eql(u8, text, "logins:");
            continue;
        }
        if (!in_logins) continue;
        var kv = text;
        if (std.mem.startsWith(u8, text, "- ")) {
            if (cur) |c| try flush(arena, &out, c);
            cur = .{ .url = "", .ssh_host = null, .token = null };
            kv = std.mem.trimStart(u8, text[2..], " ");
        }
        var c = cur orelse continue;
        const colon = std.mem.indexOfScalar(u8, kv, ':') orelse continue;
        const key = kv[0..colon];
        const val = unquote(kv[colon + 1 ..]);
        if (std.mem.eql(u8, key, "url")) c.url = val //
        else if (std.mem.eql(u8, key, "ssh_host")) c.ssh_host = nonEmpty(val) //
        else if (std.mem.eql(u8, key, "token")) c.token = nonEmpty(val);
        cur = c;
    }
    if (cur) |c| try flush(arena, &out, c);
    return out.items;
}

fn flush(arena: Allocator, out: *std.ArrayList(TeaLogin), c: TeaLogin) !void {
    if (c.url.len != 0) try out.append(arena, c);
}

/// Host part of a URL: no scheme, userinfo, port or path.
pub fn urlHost(url: []const u8) []const u8 {
    var s = url;
    if (std.mem.find(u8, s, "://")) |i| s = s[i + 3 ..];
    if (std.mem.findAny(u8, s, "/?#")) |i| s = s[0..i];
    if (std.mem.lastIndexOfScalar(u8, s, '@')) |i| s = s[i + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, s, ':')) |i| s = s[0..i];
    return s;
}

/// `url` without any `user:pass@` between the scheme and the path.
pub fn stripUserinfo(arena: Allocator, url: []const u8) ![]const u8 {
    const start = if (std.mem.find(u8, url, "://")) |i| i + 3 else 0;
    const end = std.mem.findAnyPos(u8, url, start, "/?#") orelse url.len;
    const at = std.mem.lastIndexOfScalar(u8, url[start..end], '@') orelse return url;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ url[0..start], url[start + at + 1 ..] });
}

pub fn loginFor(logins: []const TeaLogin, host: []const u8) ?TeaLogin {
    for (logins) |l| {
        if (std.ascii.eqlIgnoreCase(urlHost(l.url), host)) return l;
        if (l.ssh_host) |h| if (std.ascii.eqlIgnoreCase(h, host)) return l;
    }
    return null;
}

/// `$XDG_CONFIG_HOME/tea/config.yml`, else `$HOME/.config/tea/config.yml`.
/// Any error yields no logins.
pub fn teaLogins(arena: Allocator, io: std.Io, environ: std.process.Environ) []TeaLogin {
    const path = teaConfigPath(arena, environ.getPosix("XDG_CONFIG_HOME"), environ.getPosix("HOME")) orelse return &.{};
    const buf = arena.alloc(u8, max_config) catch return &.{};
    const body = std.Io.Dir.cwd().readFile(io, path, buf) catch return &.{};
    return parseTeaConfig(arena, body) catch &.{};
}

fn teaConfigPath(arena: Allocator, xdg: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg) |x| if (x.len != 0) return std.fmt.allocPrint(arena, "{s}/tea/config.yml", .{x}) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    return std.fmt.allocPrint(arena, "{s}/.config/tea/config.yml", .{h}) catch null;
}

fn envToken(environ: std.process.Environ, names: []const []const u8) ?struct { []const u8, []const u8 } {
    for (names) |n| {
        const v = std.mem.trim(u8, environ.getPosix(n) orelse continue, " \t\r\n");
        if (v.len != 0) return .{ v, n };
    }
    return null;
}

/// `known_host`: a `--forge` override or a tea login names this host. Forgejo
/// is the fallback kind for every unknown host, so its env token (which is
/// not host-scoped) is only sent to a known one.
pub fn token(
    arena: Allocator,
    io: std.Io,
    environ: std.process.Environ,
    kind: forge.Forge,
    api_host: []const u8,
    logins: []const TeaLogin,
    known_host: bool,
) Found {
    const names: []const []const u8 = switch (kind) {
        .github => &.{ "GH_TOKEN", "GITHUB_TOKEN" },
        .forgejo => &.{ "FORGEJO_TOKEN", "GITEA_TOKEN" },
        .bitbucket => &.{"BITBUCKET_TOKEN"},
    };
    const env_ok = kind != .forgejo or known_host;
    if (env_ok) if (envToken(environ, names)) |t| return .{ .value = t[0], .source = .env, .name = t[1] };
    switch (kind) {
        .github => if (ghToken(arena, io, ghHost(api_host))) |t|
            return .{ .value = t, .source = .gh, .name = "gh" },
        .forgejo => if (loginFor(logins, api_host)) |l| if (l.token) |t|
            return .{ .value = t, .source = .tea, .name = "tea" },
        .bitbucket => {},
    }
    return .{ .value = null, .source = .none, .name = "" };
}

fn ghHost(api_host: []const u8) []const u8 {
    return if (std.ascii.eqlIgnoreCase(api_host, "api.github.com")) "github.com" else api_host;
}

/// Runs `gh auth token --hostname <host>`. Non-zero exit, a missing `gh` or
/// an empty answer is no token. `io` must be able to spawn and allocate.
fn ghToken(arena: Allocator, io: std.Io, host: []const u8) ?[]const u8 {
    const res = std.process.run(arena, io, .{
        .argv = &.{ "gh", "auth", "token", "--hostname", host },
        .stdout_limit = .limited(max_gh_output),
        .stderr_limit = .limited(max_gh_output),
    }) catch return null;
    switch (res.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return nonEmpty(std.mem.trim(u8, res.stdout, " \t\r\n"));
}

const testing = std.testing;

const sample =
    \\logins:
    \\    - name: HomeTea
    \\      url: https://git.tosic.nu
    \\      token: abc123
    \\      default: true
    \\      ssh_host: git.tosic.nu
    \\    - name: other
    \\      url: "https://code.example.org/"
    \\      token: ""
    \\preferences:
    \\    editor: false
    \\
;

test parseTeaConfig {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try parseTeaConfig(arena.allocator(), sample);
    try testing.expectEqual(2, l.len);
    try testing.expectEqualStrings("https://git.tosic.nu", l[0].url);
    try testing.expectEqualStrings("abc123", l[0].token.?);
    try testing.expectEqualStrings("git.tosic.nu", l[0].ssh_host.?);
    try testing.expectEqualStrings("https://code.example.org/", l[1].url);
    try testing.expect(l[1].token == null);
    try testing.expect(l[1].ssh_host == null);
}

test loginFor {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try parseTeaConfig(arena.allocator(), sample);
    try testing.expectEqualStrings("abc123", loginFor(l, "git.tosic.nu").?.token.?);
    try testing.expectEqualStrings("https://code.example.org/", loginFor(l, "code.example.org").?.url);
    try testing.expect(loginFor(l, "example.org") == null);
}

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

test "token: env precedence" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const env = testEnviron(&.{ "GITHUB_TOKEN=second", "GH_TOKEN=first", "GITEA_TOKEN=g", "BITBUCKET_TOKEN= bb\n" });
    const gh = token(arena.allocator(), testing.io, env, .github, "api.github.com", &.{}, false);
    try testing.expectEqualStrings("first", gh.value.?);
    try testing.expectEqualStrings("GH_TOKEN", gh.name);
    try testing.expectEqual(Source.env, gh.source);
    const fj = token(arena.allocator(), testing.io, env, .forgejo, "git.tosic.nu", &.{}, true);
    try testing.expectEqualStrings("GITEA_TOKEN", fj.name);
    const bb = token(arena.allocator(), testing.io, env, .bitbucket, "api.bitbucket.org", &.{}, false);
    try testing.expectEqualStrings("bb", bb.value.?);
}

test "token: forgejo falls back to tea, bitbucket to none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try parseTeaConfig(arena.allocator(), sample);
    const env = testEnviron(&.{"FORGEJO_TOKEN="});
    const fj = token(arena.allocator(), testing.io, env, .forgejo, "git.tosic.nu", l, true);
    try testing.expectEqualStrings("abc123", fj.value.?);
    try testing.expectEqual(Source.tea, fj.source);
    try testing.expectEqualStrings("tea", fj.name);
    const none = token(arena.allocator(), testing.io, env, .forgejo, "code.example.org", l, false);
    try testing.expect(none.value == null);
    try testing.expectEqual(Source.none, none.source);
    try testing.expect(token(arena.allocator(), testing.io, env, .bitbucket, "x", l, false).value == null);
}

test "token: forgejo env token only goes to known hosts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try parseTeaConfig(arena.allocator(), sample);
    const env = testEnviron(&.{"FORGEJO_TOKEN=envtok"});
    // Unknown host: no token at all.
    const unknown = token(arena.allocator(), testing.io, env, .forgejo, "evil.example", l, false);
    try testing.expect(unknown.value == null);
    try testing.expectEqual(Source.none, unknown.source);
    // Known via an override (no tea login): env token.
    const over = token(arena.allocator(), testing.io, env, .forgejo, "ghe.example", &.{}, true);
    try testing.expectEqualStrings("envtok", over.value.?);
    try testing.expectEqual(Source.env, over.source);
    // Known via a tea login: env still beats the tea token.
    const tea = token(arena.allocator(), testing.io, env, .forgejo, "git.tosic.nu", l, true);
    try testing.expectEqualStrings("envtok", tea.value.?);
    try testing.expectEqual(Source.env, tea.source);
}

test "helpers" {
    try testing.expectEqualStrings("github.com", ghHost("api.github.com"));
    try testing.expectEqualStrings("ghe.example", ghHost("ghe.example"));
    try testing.expectEqualStrings("h.example", urlHost("https://u@h.example:8443/x"));
    try testing.expectEqual(http.Scheme.token, scheme(.forgejo));
}
