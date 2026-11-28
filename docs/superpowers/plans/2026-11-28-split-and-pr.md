# Split, Zig 0.17 port, and right-aligned PR segment — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Port the statusline to Zig 0.17.1, split `statusline.zig` into focused modules under `src/`, and add an opt-in, right-aligned `pr` segment fed by a detached background refresher that talks to GitHub, Forgejo/Gitea and Bitbucket.

**Architecture:** The render path stays allocation-light and network-free: the `pr` segment reads one cache file per repo+branch and, when it is stale, spawns `statusline --refresh-pr …` detached in its own process group. The refresher detects the forge, resolves the API base and token, calls the forge adapter over `std.http.Client`, and atomically writes the record. Forges are a closed `enum` dispatched with `switch`; each adapter splits into pure `parse*` functions (unit-tested on fixtures) and a thin `fetch` that does I/O.

**Tech Stack:** Zig 0.17.1 (via mise), `std.http.Client`, `std.json`, POSIX sh smoke tests, GitHub Actions.

**Spec:** `docs/superpowers/specs/2026-11-28-split-and-pr-design.md`

## Global Constraints

- `minimum_zig_version = "0.17.0"`; CI and release workflows use Zig `0.17.1`.
- No network, no fork, no extra syscall on the render path unless `pr` is in `--layout`. With `pr`: at most one cache read, one lock create, one spawn per render.
- `default_layout` does not change (still `5h,7d,model,ctx,cache,cost / dir,branch,diff,dur / effort,think,fast,style`).
- Every PR failure mode renders nothing or the last good value; exit code stays 0.
- Tokens never appear in argv, cache files, statusline output, or `--pr-debug` output (print the token *source*, never its value).
- TTL: 60 s for `ok`/`none` records, 300 s for `error`. Lock stale after 30 s. Refresher overall budget about 10 s.
- Right-align target width = `COLUMNS − 4 − right_margin`.
- Recommended placement in docs is line 2: `… / dir,branch,diff,dur > pr / …`.
- HTTP requests send `User-Agent: claude-statusline` and nothing identifying the user.
- Tests never touch the network. Smoke sets `STATUSLINE_PR_NO_REFRESH=1` to suppress spawning.
- `zig fmt --check src build.zig` passes. `shellcheck` passes on the shell scripts.

## Review Focus

- Branch names containing `/` or `..` (e.g. `feature/x`, `../../etc`): the cache path must stay inside the cache dir, and forge queries must URL-encode the branch. Pinned in Task 6 (`escape`) and Task 10 (Bitbucket URL).
- Remote URLs carrying credentials (`https://user:tok@host/o/r.git`), a trailing `/`, trailing whitespace, or an `ssh://` port: userinfo is stripped so it never reaches a cache path. Pinned in Task 4.
- `COLUMNS` unset, `0`, non-numeric, or narrower than left + right: fall back to a normal separator join and never underflow. Pinned in Task 3.
- A lock left by a crashed refresher must not block refreshes forever: replaced after 30 s. Pinned in Task 6.
- A truncated, corrupt or old-format cache file is treated as missing and never crashes the line. Pinned in Task 6.

---

## File Structure

| File | Responsibility |
|---|---|
| `build.zig`, `build.zig.zon` | build; root `src/main.zig`; tests root `src/main.zig` |
| `src/main.zig` | entry; dispatch `--help`, `--list`, `--refresh-pr`, `--pr-debug`; read stdin; render; single write; `test {}` block importing all modules |
| `src/options.zig` | `Opt`, `parseArgs`, `usage`, `default_layout`, `max_bar_width` |
| `src/theme.zig` | `Rgb`, `hex`, `Palette`, `themes`, `BarStyle`, `bar_styles`, `lookup` |
| `src/json.zig` | `dig`, `asStr`, `asNum`, `asBool` |
| `src/draw.zig` | `Out`, `fg`, `bar`, `labelCells`, `level`, `dur`, `pad`, `tokens`, `visibleWidth`, `link` |
| `src/segments.zig` | `Seg`, `Ctx`, `draw`, `window`, `mode` |
| `src/layout.zig` | `LineStyle`, `line_styles`, `render`, `rightPad` |
| `src/git.zig` | `Repo`, `findGitDir`, `readBranch`, `branchOf`, `originUrl`, `parseRemote` |
| `src/pr/forge.zig` | `Forge`, `Review`, `Ci`, `Pr`, `PrStatus`, `Override`, `parseOverride`, `detect`, `apiBase` |
| `src/pr/cache.zig` | `Outcome`, `Record`, `cacheDir`, `escape`, `recordPath`, `parse`, `format`, `isStale`, `read`, `writeAtomic`, `tryLock`, `unlock` |
| `src/pr/segment.zig` | the `pr` segment: `stdinPr`, `merge`, `formatPr`, `draw`, `spawnRefresher` |
| `src/pr/http.zig` | `Http` wrapper: `get`, `post`, auth header, timeout, status check |
| `src/pr/github.zig`, `forgejo.zig`, `bitbucket.zig` | adapters: pure `parse*` + `fetch` |
| `src/pr/auth.zig` | `TeaLogin`, `parseTeaConfig`, `teaLogins`, `token` |
| `src/pr/refresh.zig` | `run` (`--refresh-pr`), `debug` (`--pr-debug`), `fetchRecord` |
| `test/fixtures/*.json` | adapter fixture responses |
| `test/smoke.sh` | extended with `>` and `pr` checks |

---

### Task 1: Port to Zig 0.17.1

**Files:**
- Modify: `build.zig:21`, `build.zig.zon`, `.github/workflows/ci.yml`, `.github/workflows/release.yml`, `README.md` ("On Zig 0.16" section, "Needs Zig 0.16")

**Interfaces:** none new.

- [ ] **Step 1: Confirm the failure.** Run `zig build`. Expected: `error: no field named 'args' in struct 'Build'`.
- [ ] **Step 2: Replace** `if (b.args) |args| run.addArgs(args);` with `run.addPassthruArgs();`. Set `.minimum_zig_version = "0.17.0"` and bump `.version = "0.3.0"`. Change both workflows' `setup-zig` `version:` to `0.17.1`.
- [ ] **Step 3: Verify.** Run `zig build test && zig fmt --check statusline.zig build.zig`. Expected: smoke reports `all checks passed`, the install test passes, fmt exits 0.
- [ ] **Step 4: Update the README.** Rename "On Zig 0.16" to "On Zig 0.17". Keep the bullets that are still true (check each against 0.17.1 std). Add the `b.args` → `run.addPassthruArgs()` note. Change "Needs Zig 0.16" to "Needs Zig 0.17".
- [ ] **Step 5: Commit** `Port to Zig 0.17.1`.

---

### Task 2: Split into `src/` modules and replace globals with an explicit context

A pure move plus one mechanical refactor. Output must be byte-identical.

**Files:**
- Create: every `src/*.zig` in the File Structure except `src/pr/*`
- Delete: `statusline.zig`
- Modify: `build.zig` (both `root_source_file` → `src/main.zig`), `build.zig.zon` (`paths`: replace `"statusline.zig"` with `"src"`), `.github/workflows/ci.yml` (`zig fmt --check src build.zig`), `bench/bench.py` (only if it references the source path), README mentions of `statusline.zig`

**Interfaces (Produces):**
- `draw.Out = struct { w: *std.Io.Writer, p: theme.Palette, opt: *const options.Opt }`
- `draw.fg(o: Out, c: theme.Rgb, s: []const u8) !void`, `draw.bar(o: Out, pct: f64) !void`; `labelCells`, `dur`, `pad`, `tokens` keep their current signatures; `level(p: theme.Palette, pct: f64) theme.Rgb`
- `options.parseArgs(opt: *Opt, argv: []const [:0]const u8) void`; `Opt` keeps its fields; `fail` becomes a method or takes `*Opt`
- `segments.Ctx` gains `out: draw.Out` and `environ: std.process.Environ`, and keeps `root, now, io, arena, buf, git`
- `segments.draw(c: *Ctx, seg: Seg) !void`
- `layout.render(c: *segments.Ctx) !void` (uses `c.out.w`)
- `git.readBranch(arena: Allocator, io: std.Io, start: []const u8) ?[]const u8` (`git.zig` imports nothing from `segments`); `branchOf(c: *segments.Ctx) ?[]const u8` stays in `segments.zig` and keeps the cache in `Ctx.git`
- `main.zig` contains `test { std.testing.refAllDecls(@This()); _ = @import("theme.zig"); … }`, importing every module so `zig build test` runs every file's tests

- [ ] **Step 1: Capture a baseline.** Before moving anything, write the outputs of the smoke `full` payload for each theme × bar to `$SCRATCH/before/`, plus `--list` and `--help`. Use the payload from `test/smoke.sh`, with a fixed `now` substituted, so the timestamps match.
- [ ] **Step 2: Move the code.** Move each unit test next to the code it tests. Delete the module-level `var opt`, `var P` and `var w`, and thread `Out` and `*Opt` through instead.
- [ ] **Step 3: Verify.** Run `zig build test`. Expected: all unit tests pass (`hex`, `dur`, `labelCells`, `tokens`, the theme/bar lookup, default-layout validity), smoke passes, and the install test passes.
- [ ] **Step 4: Diff against the baseline.** Regenerate the Step 1 outputs into `$SCRATCH/after/` and `diff -r before after`. Expected: no differences.
- [ ] **Step 5: Run `zig fmt --check src build.zig`.** Expected: exit 0.
- [ ] **Step 6: Commit** `Split statusline.zig into src/ modules`.

---

### Task 3: Right-aligned `>` group and `--right-margin`

**Files:**
- Modify: `src/draw.zig`, `src/layout.zig`, `src/options.zig`, `src/main.zig` (read `COLUMNS` into `Opt.columns`), `test/smoke.sh`

**Interfaces:**
- Consumes: `draw.Out`, `segments.Ctx` (Task 2)
- Produces:
  - `draw.visibleWidth(s: []const u8) usize`: skips CSI (`ESC [` … final byte `0x40–0x7e`) and OSC (`ESC ]` … `BEL` or `ESC \`), and counts UTF-8 codepoints. Codepoints in `U+1F000–U+1FAFF`, `U+2600–U+27BF` that are emoji-presentation (at minimum `⏰` U+23F0, `⌛`, `⌚`), and `U+2300–U+23FF` emoji `⏰⏱⏲⏳` count as 2. Box-drawing, `●·━─✓✗⤷⚙→` count as 1.
  - `draw.link(o: Out, url: []const u8, text_color: theme.Rgb, text: []const u8) !void`: OSC 8 `ESC]8;;URL ESC\` … `ESC]8;; ESC\`
  - `layout.rightPad(left_w: usize, right_w: usize, columns: ?usize, margin: usize) ?usize`: the number of spaces, or `null` to fall back
  - `Opt.right_margin: usize = 0` (flag `--right-margin N`, accepting 0..40, else `fail("--right-margin out of range 0..40")`); `Opt.columns: ?usize = null`

`rightPad` rule: `null` when `columns` is `null` or `columns < 4 + margin` or `left_w + 1 + right_w > columns - 4 - margin`. Otherwise `columns - 4 - margin - left_w - right_w`. When the left group is empty, `left_w` is the prefix width.

Render rule: split each line on the first `>`. Render the left group exactly as today. Mark the buffer and render the right group with its own `first` flag. If the right group wrote nothing, rewind. Otherwise compute widths with `visibleWidth` over the written bytes, including the line prefix in `left_w`. If `rightPad` returns `n`, insert `n` spaces before the right group (shift the bytes in the fixed buffer, or render the right group into a second fixed buffer and copy it). If it returns `null` and the left group is non-empty, insert the dim line separator instead. A line is dropped only when both groups are empty.

- [ ] **Step 1: Write the failing tests.**

```zig
test visibleWidth {
    try expectEqual(@as(usize, 5), visibleWidth("\x1b[38;2;1;2;3mhello\x1b[0m"));
    try expectEqual(@as(usize, 6), visibleWidth("\x1b]8;;https://x\x1b\\PR #42\x1b]8;;\x1b\\")); // OSC 8 link
    try expectEqual(@as(usize, 6), visibleWidth("\x1b]8;;https://x\x07PR #42\x1b]8;;\x07")); // BEL-terminated
    try expectEqual(@as(usize, 2), visibleWidth("⏰"));
    try expectEqual(@as(usize, 3), visibleWidth("━─●"));
    try expectEqual(@as(usize, 0), visibleWidth(""));
}
test rightPad {
    try expectEqual(@as(?usize, 66), rightPad(20, 10, 100, 0));   // 100-4-20-10
    try expectEqual(@as(?usize, 62), rightPad(20, 10, 100, 4));
    try expectEqual(@as(?usize, null), rightPad(20, 10, null, 0));
    try expectEqual(@as(?usize, null), rightPad(20, 10, 0, 0));    // no underflow
    try expectEqual(@as(?usize, null), rightPad(20, 10, 3, 0));
    try expectEqual(@as(?usize, null), rightPad(80, 20, 100, 0));  // doesn't fit
}
```
- [ ] **Step 2: Run `zig build test`.** Expected: FAIL, `visibleWidth`/`rightPad` not declared.
- [ ] **Step 3: Implement `visibleWidth`, `link`, `rightPad`, the `>` handling in `render`, `--right-margin` parsing, and `COLUMNS` parsing in `main`** (`std.fmt.parseInt`, with any error → `null`). Add `--right-margin N` to `usage`.
- [ ] **Step 4: Add the smoke checks.**

```sh
# right group ends exactly at COLUMNS-4
line="$(full | COLUMNS=120 plain --layout 'model > dir')"
check "right group is right-aligned" 116 "$(printf '%s' "$line" | wc -m | tr -d ' ')"
check "no COLUMNS falls back to a separator" 1 \
  "$(full | env -u COLUMNS "$BIN" --layout 'model > dir' | perl -pe 's/\e\[[0-9;]*m//g' | grep -c 'Opus 5 | ')"
check "right-only line still renders" 1 "$(full | COLUMNS=80 plain --layout '5h > model' --theme light | grep -c 'Opus 5')"
# no_quota has no cost block, so `api` renders nothing there
check "empty right group adds nothing" "$(no_quota | plain --layout 'model')" \
  "$(no_quota | COLUMNS=80 plain --layout 'model > api')"
```
`wc -m` counts characters, so export `LC_ALL=C.UTF-8` at the top of the smoke script.
- [ ] **Step 5: Run `zig build test`.** Expected: PASS.
- [ ] **Step 6: Commit** `Add right-aligned layout groups`.

---

### Task 4: Origin remote discovery and parsing

**Files:** Modify `src/git.zig`.

**Interfaces (Produces):**
- `git.Repo = struct { host: []const u8, owner: []const u8, name: []const u8 }`
- `git.parseRemote(url: []const u8) ?Repo`
- `git.findGitDir(arena, io, start) ?GitDir` with `GitDir = struct { git_dir: []const u8, common_dir: []const u8 }`. It follows the `gitdir:` file of a worktree, then the `commondir` file inside it, resolved relative to `git_dir`. `readBranch` is rebuilt on top of it, with its behaviour unchanged.
- `git.originUrl(arena, io, start: []const u8) ?[]const u8`: reads `<common_dir>/config` and returns the `url =` value under `[remote "origin"]`.

`parseRemote` accepts `git@host:o/r(.git)`, `ssh://[user@]host[:port]/o/r(.git)`, `git+ssh://…`, `https?://[userinfo@]host[:port]/o/r(.git)`. It trims whitespace, strips the trailing `/` and `.git`, and lowercases the host. `owner` is everything between the host and the last path segment, joined with `/` (so it supports subgroups). Anything with fewer than two path segments, or an unrecognized scheme, returns `null`.

- [ ] **Step 1: Write the failing tests.**

```zig
test parseRemote {
    try expectRepo("github.com", "acme", "widgets", parseRemote("git@github.com:acme/widgets.git"));
    try expectRepo("git.tosic.nu", "tosic.killer", "statusline", parseRemote("ssh://git@git.tosic.nu:2222/tosic.killer/statusline.git"));
    try expectRepo("github.com", "acme", "widgets", parseRemote("https://user:secret@GitHub.com/acme/widgets/\n"));
    try expectRepo("gitlab.com", "grp/sub", "proj", parseRemote("https://gitlab.com/grp/sub/proj.git"));
    try expectRepo("bitbucket.org", "team", "repo", parseRemote("git@bitbucket.org:team/repo"));
    try expect(parseRemote("https://github.com/acme") == null);
    try expect(parseRemote("/local/path/repo") == null);
    try expect(parseRemote("") == null);
}
test "originUrl reads a worktree's common config" { /* tmp dir: main/.git/config with [remote "origin"] url = …; wt/.git file "gitdir: ../main/.git/worktrees/wt"; main/.git/worktrees/wt/commondir "../.."; expect originUrl(wt) == url */ }
```
Also assert that no `Repo` field of the credential case contains `secret`.
- [ ] **Step 2: Run `zig build test`.** Expected: FAIL, `parseRemote` missing.
- [ ] **Step 3: Implement**, using `std.testing.tmpDir` in the worktree test.
- [ ] **Step 4: Run `zig build test`.** Expected: PASS. Existing smoke branch checks are unchanged.
- [ ] **Step 5: Commit** `Read and parse the origin remote`.

---

### Task 5: Forge types, detection, overrides, API base

**Files:** Create `src/pr/forge.zig`. Modify `src/options.zig` (`--forge` repeatable → `Opt.forge_overrides: [8]?[]const u8` raw strings plus a count, max 8, else `fail("too many --forge")`).

**Interfaces (Produces):**
```zig
pub const Forge = enum { github, forgejo, bitbucket };
pub const Review = enum { approved, changes_requested, pending, draft };
pub const Ci = enum { none, pending, success, failure };
pub const Pr = struct { number: u64, url: []const u8, review: Review, ci: Ci };
pub const PrStatus = union(enum) { none, open: Pr };
pub const Override = struct { host: []const u8, kind: Forge, api: ?[]const u8 };
pub fn parseOverride(s: []const u8) ?Override;               // "HOST=KIND" or "HOST=KIND@URL"
pub fn detect(host: []const u8, overrides: []const Override, tea_hosts: []const []const u8) Forge;
pub fn apiBase(arena: Allocator, kind: Forge, host: []const u8, override_api: ?[]const u8, tea_url: ?[]const u8) ![]const u8;
```
`detect` order: an override for the host, then `github.com` → github, `bitbucket.org` → bitbucket, then the host in `tea_hosts` → forgejo, else forgejo.

`apiBase` order: `override_api`, then `tea_url` (for forgejo only, with `/api/v1` appended and any trailing `/` trimmed first), then the default. Defaults: github on `github.com` → `https://api.github.com`, github elsewhere → `https://HOST/api`, forgejo → `https://HOST/api/v1`, bitbucket → `https://api.bitbucket.org/2.0`. A trailing `/` on the `@URL` override is trimmed.

- [ ] **Step 1: Write the failing tests.** `parseOverride("ghe.corp=github@https://ghe.corp/api")` → `{ghe.corp, .github, "https://ghe.corp/api"}`. `parseOverride("x=gitlab")` → `null`. `parseOverride("noequals")` → `null`. `detect("github.com", &.{}, &.{})` → `.github`. `detect("github-work", &.{ov("github-work", .github)}, &.{})` → `.github`. `detect("git.tosic.nu", &.{}, &.{"git.tosic.nu"})` → `.forgejo`. Cover each `apiBase` precedence case, including `tea_url = "https://git.tosic.nu/"` → `https://git.tosic.nu/api/v1`.
- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement**, add `--forge HOST=KIND[@URL]` to `usage`, and reject malformed values with `fail("bad --forge, want HOST=KIND[@URL]")`.
- [ ] **Step 4: Run** `zig build test`. Expected: PASS.
- [ ] **Step 5: Commit** `Add forge detection and overrides`.

---

### Task 6: PR cache records and lock

**Files:** Create `src/pr/cache.zig`.

**Interfaces (Produces):**
```zig
pub const Outcome = enum { ok, none, @"error" };
pub const Record = struct { fetched_at: i64, outcome: Outcome, last: ?forge.Pr };
pub fn cacheDir(arena, environ: std.process.Environ) ?[]const u8;
    // $XDG_CACHE_HOME/claude-statusline/pr, else $HOME/.cache/claude-statusline/pr (macOS: $HOME/Library/Caches/claude-statusline/pr)
pub fn escape(arena, s: []const u8) ![]const u8;
    // keep [A-Za-z0-9_-]; '.' kept except at position 0; everything else %XX (uppercase hex)
pub fn recordPath(arena, dir: []const u8, repo: git.Repo, branch: []const u8) ![]const u8;
    // dir/escape(host)/escape(owner)/escape(name)/escape(branch)
pub fn parse(arena, body: []const u8) ?Record;
pub fn format(w: *std.Io.Writer, rec: Record) !void;
pub fn isStale(rec: Record, now: i64) bool;      // ttl 60 for ok/none, 300 for error
pub fn read(arena, io, path) ?Record;
pub fn writeAtomic(arena, io, path, rec: Record) !void;  // mkdir -p parent; write path.tmp.<pid>; rename
pub fn tryLock(arena, io, path, now: i64) bool;  // create path.lock exclusively, containing "<now>\n"; if it exists and its timestamp is older than 30s or unparsable, overwrite it and return true; else false
pub fn unlock(io, path) void;
```
Record format. Line-based, first line `v1`, then `key value` lines. Unknown keys are ignored. A missing `v1`, `fetched_at` or `outcome`, or an `outcome ok` with missing pr fields, makes `parse` return `null`.
```
v1
fetched_at 1764300000
outcome ok
number 42
url https://github.com/acme/widgets/pull/42
review approved
ci success
```
The `error` and `none` outcomes may carry the pr fields, and when they do those fields are `last`. The refresher writes them for `error` only, carrying the previous good value forward.

- [ ] **Step 1: Write the failing tests.** `escape("feature/x")` → `"feature%2Fx"`. `escape("..")` → `"%2E."`. `escape("../../etc")` contains no `/`. `recordPath` never contains `/../`. A record round-trips through `format` → `parse` for `ok`, for `none`, and for `error` with `last`. `parse("")`, `parse("v1\nfetched_at x")`, `parse("v0\n…")` and a truncated `ok` record all → `null`. `isStale` at 59/61 s for `ok` and 299/301 s for `error`. For the locks, using `tmpDir`: `tryLock` → true, second `tryLock(now+5)` → false, `tryLock(now+31)` → true (stale), and after `unlock`, `tryLock` → true.
- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `zig build test`. Expected: PASS.
- [ ] **Step 5: Commit** `Add PR cache records and lock`.

---

### Task 7: The `pr` segment

**Files:** Create `src/pr/segment.zig`. Modify `src/segments.zig` (add the `pr` case to `Seg` and `draw`), `src/main.zig` (the stub `--refresh-pr` exits 0 until Task 12), `test/smoke.sh`.

**Interfaces:**
- Consumes: `git.parseRemote`, `git.originUrl`, `branchOf`, `cache.*`, `forge.Pr`, `draw.link`, `Opt.forge_overrides`.
- Produces:
```zig
pub fn stdinPr(root: std.json.Value) ?forge.Pr;   // pr.number, pr.url, pr.review_state → Review; ci = .none; null if number/url missing or pr.kind == "mr"
pub fn merge(rec: ?cache.Record, from_stdin: ?forge.Pr) ?forge.Pr;
pub fn formatPr(o: draw.Out, pr: forge.Pr) !void;
pub fn draw(c: *segments.Ctx) !void;
fn spawnRefresher(c: *segments.Ctx, repo: git.Repo, branch: []const u8, path: []const u8) void;
```
`merge` (from the spec): if `rec.outcome == .ok`, return `rec.last`. Else return `from_stdin` if it is present. Else, if `rec.outcome == .error`, return `rec.last`. Else return `null`.

`formatPr`: `draw.link(o, url, p.blue, "PR #N")`, then by review: approved → green `" ✓ approved"`, changes_requested → red `" ✗ changes"`, pending → dim `" review"`, draft → dim `" draft"`. Then by CI: none → nothing, else dim `" · ci "` followed by `●` in green/amber/red.

`draw` steps:
1. `repo` is `workspace.repo.{host,owner,name}` when all three are present, else `parseRemote(originUrl(cwd))`. If there is none, return.
2. Get the branch from `branchOf`. Return on `null`, and on detached HEAD. Detect detached HEAD by having `readBranch` report it: add `git.Head = union(enum){ branch: []const u8, detached: []const u8 }`, or a bool. Keep the `branch` segment output identical.
3. `dir = cacheDir(...)`. If it is missing, draw `stdinPr` and return.
4. `rec = cache.read(path)`.
5. If `rec == null or isStale(rec, now)`, and `STATUSLINE_PR_NO_REFRESH` is unset, and `tryLock(path, now)` succeeds, then `spawnRefresher`.
6. If `merge(rec, stdinPr(root))` returns a value, call `formatPr` on it.

`spawnRefresher`: `std.process.executablePathAlloc` → `std.process.spawn(io, .{ .argv = exe, "--refresh-pr", repo.host, repo.owner, repo.name, branch, path, then "--forge", v for each override, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 })`. Do not wait. On any spawn error, `cache.unlock(path)` and return.

- [ ] **Step 1: Write the failing unit tests.** Cover `merge` in a table: (ok rec, stdin) → rec.last; (none rec, stdin) → stdin; (error rec with last, stdin) → stdin; (error rec with last, no stdin) → rec.last; (error rec without last, no stdin) → null; (null, stdin) → stdin; (null, null) → null. `stdinPr` maps `"changes_requested"` → `.changes_requested`, an unknown state → `.pending`, and `kind:"mr"` → null.
- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Add the smoke checks** (all with `STATUSLINE_PR_NO_REFRESH=1` and `XDG_CACHE_HOME=$TMP/cache`). Make a repo with `git init -q -b feature/x "$TMP/repo" && git -C "$TMP/repo" remote add origin git@github.com:acme/widgets.git`, and build a payload with `cwd` set to it.
  - `pr` in `$PWD/..` (no repo) → 0 lines.
  - Seed `$TMP/cache/claude-statusline/pr/github.com/acme/widgets/feature%2Fx` with an `ok` record (`fetched_at $now`, number 42, review approved, ci success) → the line contains `PR #42 ✓ approved · ci ●`.
  - `COLUMNS=100 --layout 'dir > pr'` → the stripped line is 96 characters wide. Strip OSC 8 as well: `perl -pe 's/\e\]8;;[^\e]*\e\\//g; s/\e\[[0-9;]*m//g'`.
  - Empty cache plus a stdin `"pr":{"number":7,"url":"https://github.com/acme/widgets/pull/7","review_state":"pending"}` → contains `PR #7 review`.
  - `git -C "$TMP/repo" checkout -q --detach` → `pr` renders nothing.
  - Without `STATUSLINE_PR_NO_REFRESH`, an empty cache → a `.lock` file appears next to the record path, and exit is 0.
- [ ] **Step 5: Run** `zig build test`. Expected: PASS.
- [ ] **Step 6: Commit** `Add the pr segment`.

---

### Task 8: HTTP wrapper and GitHub adapter

**Files:** Create `src/pr/http.zig`, `src/pr/github.zig`, `test/fixtures/github-open.json`, `github-none.json`, `github-draft.json`.

**Interfaces (Produces):**
```zig
// http.zig
pub const Scheme = enum { bearer, token };   // "Authorization: Bearer X" / "Authorization: token X"
pub const Http = struct {
    client: std.http.Client, arena: Allocator, auth: ?struct { scheme: Scheme, value: []const u8 },
    pub fn init(arena: Allocator, io: std.Io, auth: ...) Http;
    pub fn get(self: *Http, url: []const u8) ![]const u8;
    pub fn post(self: *Http, url: []const u8, body: []const u8) ![]const u8;   // Content-Type: application/json
};
pub const Error = error{HttpStatus};   // non-2xx
// github.zig
pub fn query(arena, repo: git.Repo, branch: []const u8) ![]const u8;   // GraphQL JSON body with variables o, n, b
pub fn parse(arena, body: []const u8) !forge.PrStatus;
pub fn fetch(h: *http.Http, api_base: []const u8, repo: git.Repo, branch: []const u8) !forge.PrStatus;  // POST api_base ++ "/graphql"
```
Headers: `User-Agent: claude-statusline`, `Accept: application/json`. Use `std.http.Client.fetch` with `response_writer` set to an `std.Io.Writer.Allocating`. Apply a per-request timeout if `std.http.Client` supports one; check `lib/std/http/Client.zig`. Otherwise rely on the lock's 30 s staleness, and note that in a comment.

GraphQL:
```graphql
query($o:String!,$n:String!,$b:String!){repository(owner:$o,name:$n){pullRequests(headRefName:$b,states:OPEN,first:1){nodes{number url isDraft reviewDecision commits(last:1){nodes{commit{statusCheckRollup{state}}}}}}}}
```
Mapping: `isDraft` → `.draft`. Otherwise `reviewDecision` APPROVED → approved, CHANGES_REQUESTED → changes_requested, anything else including null → pending. `statusCheckRollup` null → `.none`. `state` SUCCESS → success, PENDING/EXPECTED → pending, FAILURE/ERROR → failure. No nodes → `.none`. A top-level `errors` array, or `repository: null` → `error.ForgeError`.

- [ ] **Step 1: Write fixtures and failing tests.** Fixtures are hand-written response JSON. `parse(github-open)` → `.open{42, "https://github.com/acme/widgets/pull/42", .approved, .success}`. `github-none` (empty nodes) → `.none`. `github-draft` → review `.draft`, ci `.pending`. `{"errors":[{"message":"x"}]}` → `error.ForgeError`. `query(...)` is valid JSON whose `variables.b` equals the branch, including for a branch with a quote: `fix"x` must round-trip. Build it with `std.json.Stringify`.
- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement.** Load fixtures with `@embedFile("../../test/fixtures/…")`. If the module path forbids that, add `test/fixtures` as an anonymous import in `build.zig`.
- [ ] **Step 4: Run** `zig build test`. Expected: PASS.
- [ ] **Step 5: Commit** `Add HTTP wrapper and GitHub adapter`.

---

### Task 9: Forgejo/Gitea adapter

**Files:** Create `src/pr/forgejo.zig`, `test/fixtures/forgejo-pulls.json`, `forgejo-reviews.json`, `forgejo-status.json`.

**Interfaces (Produces):**
```zig
pub const Head = struct { number: u64, url: []const u8, sha: []const u8, draft: bool };
pub fn parsePulls(arena, body: []const u8, branch: []const u8) !?Head;   // first element with head.ref == branch; url = html_url; draft = .draft orelse false
pub fn parseReviews(body: []const u8) !forge.Review;   // latest review per user.login (by id order); any REQUEST_CHANGES → changes_requested; else any APPROVED → approved; else pending
pub fn parseStatus(body: []const u8) !forge.Ci;        // total_count 0 → none; state success → success, pending → pending, failure/error → failure, warning → success
pub fn fetch(h: *http.Http, api_base, repo, branch) !forge.PrStatus;
```
`fetch`: `GET {base}/repos/{o}/{r}/pulls?state=open&limit=50&page=N` for N = 1..5, stopping on an empty page or a match. Then `GET …/pulls/{n}/reviews` and `GET …/commits/{sha}/status`. The PR's own `draft` overrides the review state to `.draft`. Percent-encode the owner/name path segments.

- [ ] **Step 1: Write fixtures and failing tests.** Include in the fixtures: two pulls, only the second with `head.ref == "feature/x"`; reviews where alice APPROVED then REQUEST_CHANGES (→ changes_requested); reviews with only bob APPROVED (→ approved); a COMMENT-only list (→ pending); status `total_count: 0` (→ none); status `failure` (→ failure).
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run.** Expected: PASS.
- [ ] **Step 5: Commit** `Add Forgejo adapter`.

---

### Task 10: Bitbucket Cloud adapter

**Files:** Create `src/pr/bitbucket.zig`, `test/fixtures/bitbucket-pulls.json`, `bitbucket-statuses.json`.

**Interfaces (Produces):**
```zig
pub fn pullsUrl(arena, api_base, repo, branch) ![]const u8;
    // {base}/repositories/{o}/{r}/pullrequests?q=<urlenc(source.branch.name="BR" AND state="OPEN")>&fields=values.id,values.links.html.href,values.draft,values.participants
pub fn parsePulls(arena, body) !?forge.Pr;     // values[0]; review: draft → draft; any participant state "changes_requested" → changes_requested; any approved:true → approved; else pending; ci = .none (filled by fetch)
pub fn parseStatuses(body) !forge.Ci;           // empty values → none; any FAILED/STOPPED → failure; any INPROGRESS → pending; else success
pub fn fetch(h, api_base, repo, branch) !forge.PrStatus;  // pulls, then GET …/pullrequests/{id}/statuses
```
Inside `BR`, escape `"` and `\` with a backslash before URL-encoding.

- [ ] **Step 1: Write fixtures and failing tests.** `pullsUrl(..., "feature/x")` contains `feature%2Fx` and no raw space or `"`. Cover the participant matrix. `parseStatuses` for empty / FAILED / INPROGRESS / SUCCESSFUL.
- [ ] **Step 2–4: Run, implement, run.** Expected: FAIL, then PASS.
- [ ] **Step 5: Commit** `Add Bitbucket adapter`.

---

### Task 11: Token lookup

**Files:** Create `src/pr/auth.zig`.

**Interfaces (Produces):**
```zig
pub const TeaLogin = struct { url: []const u8, ssh_host: ?[]const u8, token: ?[]const u8 };
pub fn parseTeaConfig(arena, body: []const u8) ![]TeaLogin;   // minimal YAML: items under "logins:" beginning "- "; keys url, ssh_host, token; values may be quoted
pub fn teaLogins(arena, io, environ) []TeaLogin;               // $XDG_CONFIG_HOME/tea/config.yml else $HOME/.config/tea/config.yml; any error → &.{}
pub fn loginFor(logins: []const TeaLogin, host: []const u8) ?TeaLogin;   // match host of url, or ssh_host
pub const Source = enum { env, gh, tea, none };
pub fn token(arena, io, environ, kind: forge.Forge, api_host: []const u8, logins: []const TeaLogin) struct { value: ?[]const u8, source: Source, name: []const u8 };
```
Order. GitHub: `GH_TOKEN`, `GITHUB_TOKEN`, then `gh auth token --hostname <api_host, with api.github.com → github.com>`. Run that with `std.process.run`-style spawn, capturing stdout, trimmed. A non-zero exit or a missing `gh` → none. Forgejo: `FORGEJO_TOKEN`, `GITEA_TOKEN`, then `loginFor(...).token`. Bitbucket: `BITBUCKET_TOKEN`. `name` is the env var name, `"gh"`, or `"tea"`, used by `--pr-debug`.

`Http` scheme per forge: github → bearer, forgejo → token, bitbucket → bearer.

Also used by the refresher: `forge.detect(host, overrides, tea_hosts)`, where `tea_hosts` is every login's url host plus its `ssh_host`. `apiBase` gets `tea_url = loginFor(host).url`.

- [ ] **Step 1: Write the failing tests.** `parseTeaConfig` on this sample (made-up token):
```yaml
logins:
    - name: HomeTea
      url: https://git.tosic.nu
      token: abc123
      default: true
      ssh_host: git.tosic.nu
    - name: other
      url: "https://code.example.org/"
      token: ""
preferences:
    editor: false
```
It returns two logins, the second with an empty token mapped to `null`. `loginFor(logins, "git.tosic.nu")` matches. `loginFor(logins, "code.example.org")` matches via the url host. Test `token()` env precedence with a constructed `Environ`, if 0.17's `Environ` can be built in a test (check `lib/std/process/Environ.zig`). Otherwise factor out `pick(env_get: anytype, ...)` and test that. Do not test the `gh` spawn.
- [ ] **Step 2–4: Run, implement, run.** Expected: FAIL, then PASS.
- [ ] **Step 5: Commit** `Add token lookup`.

---

### Task 12: Refresher and `--pr-debug`

**Files:** Create `src/pr/refresh.zig`. Modify `src/main.zig` (replace the Task 7 stub).

**Interfaces:**
- Consumes: everything from Tasks 4–11.
- Produces:
```zig
pub fn fetchRecord(arena, io, environ, repo: git.Repo, branch, overrides: []const forge.Override, now: i64, prev: ?cache.Record, log: ?*std.Io.Writer) cache.Record;
    // detect → apiBase → token → Http → adapter.fetch; .open → ok; .none → none; any error → error with last = prev.last when prev.outcome is ok or error
pub fn run(arena, io, environ, args: []const [:0]const u8) void;   // args after "--refresh-pr": host owner name branch path [--forge V]...
pub fn debug(arena, io, environ, cwd: []const u8, overrides) !void;  // prints: repo, branch, forge, api base, token source name (never value), outcome, pr fields
```
`run` steps: read the previous record, `fetchRecord`, `writeAtomic`, `unlock`. Always `unlock`, using `defer`. Never print anything. If a GitHub/Bitbucket fetch has no token, return `error` without making a request. `--pr-debug` uses the process cwd, reads overrides from its own `--forge` flags, and writes to stdout. It is listed in `usage` as `--pr-debug   fetch PR status for the current directory and explain`. `--refresh-pr` is left out of `usage`.

- [ ] **Step 1: Write the failing test.** With a stub adapter seam (`fetchRecord` takes an optional `fetcher: ?*const fn (...) anyerror!forge.PrStatus` used in tests): error after a previous `ok` → `outcome error, last == prev.last`. Error with no previous record → `last == null`. A `.none` result → `outcome none, last null`.
- [ ] **Step 2–4: Run, implement, run.** Expected: FAIL, then PASS.
- [ ] **Step 5: Run a manual check against the network** (not in CI). From this repo, run `./zig-out/bin/statusline --pr-debug` (GitHub, no PR → `outcome none`). Then run it from a Forgejo checkout on `git.tosic.nu` with an open PR, which should give `outcome ok` and the PR number. Paste both outputs into the task report and confirm no token appears in them. Then use a real session payload with `--layout '… / dir,branch,diff,dur > pr / …'`: the first run renders no PR, the cache file appears within a few seconds, and the next run shows the PR.
- [ ] **Step 6: Commit** `Add background PR refresher and --pr-debug`.

---

### Task 13: Documentation

**Files:** Modify `README.md`, `build.zig.zon` (`paths` already covers `src`, so check that `test/fixtures` ships under `"test"`).

- [ ] **Step 1: Edit the README.**
  - The intro no longer says "in one Zig file". Rename the "Why it's one file" heading to something about startup cost and keep its argument.
  - Add `pr` to the Segments table and update the segment count.
  - Document `>` in Layout, with the line-2 example `5h,7d,model,ctx,cache,cost / dir,branch,diff,dur > pr / effort,think,fast,style`. Explain why line 2 (Claude Code's notifications sit on the right of row 1) and how `--right-margin` relates to `padding`.
  - Add a new "PR status" section. Cover: opt-in; the shared cache under `~/.cache/claude-statusline/pr`; the detached refresher and the 60 s/300 s timings; Claude Code's `pr` field used as an instant fallback; forge detection and `--forge HOST=KIND[@URL]` (needed for SSH aliases not in tea's config); the token order per forge; env vars must be set where `claude` is launched; recommending `refreshInterval` so a finished fetch shows promptly; and `--pr-debug`.
  - In the cost table and "Implementation notes", state plainly that `pr` is the one segment that breaks "no cache, no background process", and only when you ask for it.
  - "Adding a theme is a single row in the table at the top of `statusline.zig`" → `src/theme.zig`.
- [ ] **Step 2: Verify.** Run `zig build test && zig fmt --check src build.zig && shellcheck install.sh test/smoke.sh test/install-test.sh`. Expected: all pass.
- [ ] **Step 3: Commit** `Document the pr segment and right-aligned groups`.
