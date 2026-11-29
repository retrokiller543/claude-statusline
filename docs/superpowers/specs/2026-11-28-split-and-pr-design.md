# Split the source, port to Zig 0.17, add a right-aligned PR segment

Date: 2026-11-28 · Status: draft for approval

## Intent

Three changes to the statusline, in this order:

1. **Port to Zig 0.17.1** (installed via mise). The build does not compile on
   it today (`b.args` is gone from `std.Build`).
2. **Split `statusline.zig`** (726 lines) into files with one concern each, so
   the PR work has somewhere sensible to live.
3. **Add an opt-in `pr` segment** showing the current branch's pull request
   (number, review state, CI state) from GitHub, Forgejo/Gitea or Bitbucket,
   with the forge picked from the git remote. It renders **right-aligned** on
   its line, because the left side of the statusline is already crowded.
   PR status is fetched in the background and appears **once it is ready**;
   the statusline never waits on the network.

More features are expected later; this design should leave room for them but
does not include them.

## Goals

- Behaviour of every existing segment, flag and theme is unchanged; the smoke
  test passes untouched (apart from the binary path, if that moves).
- Users who don't put `pr` in `--layout` pay nothing new: no cache file, no
  child process, no network, no extra syscalls.
- With `pr` in the layout, the hot path stays at "read a small cache file";
  network work happens in a detached child at most about once a minute per
  repo+branch.
- Adding a forge means adding one adapter file and one enum case.

## Non-goals

- GitLab (Claude Code already sends `pr.kind = "mr"` for it; out of scope for
  now, but the forge enum should not make it awkward to add).
- A config file. Configuration stays in flags, per the README's rationale.
- Notifications, PR lists, or anything beyond the current branch's PR.

## Anti-goals (failure even if it "works")

- Any network call, fork of `git`/`gh`/`tea`, or blocking wait on the render
  path. Claude Code blocks the statusline on a slow run and cancels in-flight
  runs on every new trigger, so inline fetching would both stall and thrash.
- Hammering a forge API: N sessions on the same repo+branch must share one
  cache and one in-flight fetch, and "no PR" / errors must be cached too.
- Leaking tokens: never write a token to the cache, argv of the child, or the
  statusline output.
- A failed or slow fetch blanking or breaking the line. Every PR failure mode
  degrades to "segment renders nothing" (or the stale value).

## Constraints (from Claude Code's statusline docs)

- stdin JSON contains `workspace.repo.{host,owner,name}` (parsed from origin;
  absent outside a repo / without origin) and `pr.{number,url,review_state,kind}`
  ("mirrors the PR badge in the footer"; absent until found). No remote URL,
  no branch, no CI status.
- `COLUMNS` (and `LINES`) env vars carry the terminal width on every run.
  Lines wider than the terminal are cut with `…`; docs advise staying 4
  columns short. A user-set `padding` setting eats further width on both sides.
- The script isn't connected to the terminal (`stty size` can fail).
- Re-runs happen on events (new assistant message, compact, mode changes…),
  debounced 300 ms, plus every `refreshInterval` seconds if set. Without
  `refreshInterval`, a finished background fetch only shows at the next event.
- Claude Code shows its own notifications on the right side of the row.
- Output shows only after exit 0; non-zero or empty output blanks the line.
- OSC 8 hyperlinks are supported in some terminals (iTerm2, Kitty, WezTerm).

## Approaches considered (for PR fetching)

1. **Inline fetch on render.** Simplest, but violates the anti-goals: blocks,
   gets cancelled, blows GitHub's 5000 req/h at 24 sessions × 1 Hz. Rejected.
2. **Shell out to forge CLIs (`gh`, `tea`) in a background child.** Reuses
   auth for free, but ties the feature to those CLIs being installed, adds a
   process per call, and leaves Bitbucket with no CLI. Rejected as the main
   path.
3. **Detached self-spawned refresher using native HTTPS (`std.http.Client`),
   per-forge adapters, shared on-disk cache.** **Chosen.** Only the refresher
   pays for TLS; the hot path reads one file. Claude Code's stdin `pr` field
   is used as an instant fallback while the cache is cold.

Auth (decided by the user): **environment variables first, then fall back to
`gh` and `tea`.** The fallback runs only inside the refresher, never on the
render path.

## Design

### Module layout (Zig 0.17)

Source moves to `src/`; `build.zig` points at `src/main.zig`. Proposed split
(builder may adjust names, not the concern boundaries):

| File | Concern |
|---|---|
| `src/main.zig` | entry: `--help`/`--list`/`--refresh-pr` dispatch, stdin read, JSON parse, render, single write |
| `src/options.zig` | `Opt`, `parseArgs`, `usage`, `default_layout`, `fail` |
| `src/theme.zig` | `Rgb`, `hex`, `Palette`, `themes`, `BarStyle`, `bar_styles`, `lookup` |
| `src/json.zig` | `dig`, `asStr`, `asNum`, `asBool` |
| `src/draw.zig` | `fg`, `bar`, `labelCells`, `level`, `dur`, `pad`, `tokens`, display-width helper |
| `src/segments.zig` | `Seg`, `Ctx`, `draw`, `window`, `mode` |
| `src/layout.zig` | `LineStyle`, `line_styles`, `render` incl. right-alignment |
| `src/git.zig` | `readBranch`, `branchOf`, origin-remote URL read + parse |
| `src/pr/segment.zig` | the `pr` segment: resolve repo, read cache, maybe spawn refresher, draw |
| `src/pr/cache.zig` | cache path, record format, read/atomic write, lock |
| `src/pr/refresh.zig` | the `--refresh-pr` child: auth, HTTP client, call adapter, write cache |
| `src/pr/forge.zig` | `Forge` enum, `detect(host)`, `PrStatus` type, dispatch to adapters |
| `src/pr/github.zig`, `forgejo.zig`, `bitbucket.zig` | one adapter each |
| `src/pr/auth.zig` | token lookup: env → `gh auth token` / tea config |

Each file keeps its own unit tests (moved from the current bottom-of-file
block). `build.zig`'s test step must reach all of them (e.g. a `test {
_ = @import(...) }` / `std.testing.refAllDecls` block in `main.zig`).

The module-level mutable globals `opt`, `P` and `w` become fields on an
explicit render context passed down, since they would otherwise have to be
`pub var` across files. (Builder's call on exact shape.)

### Zig 0.17 port

Fix whatever no longer compiles (`b.args` first; then follow the compiler).
Update `build.zig.zon` (`minimum_zig_version = "0.17.0"`, `paths` → `src`),
CI (`mlugg/setup-zig` version `0.17.1`, `zig fmt --check src build.zig`), the
release workflow if it pins Zig, and the README's "On Zig 0.16" section
(rename to the 0.17 notes; keep what's still true). Port first, as its own
commit, before any split, so the split is a pure move.

### Layout: right-aligned group

New token in `--layout`: within one line, a `>` splits the line into a left
group and a right group, e.g.

```
--layout '5h,7d,model,ctx,cache,cost / dir,branch,diff,dur > pr / effort,think,fast,style'
```

Recommended placement (decided by the user): **line 2, right-aligned**, next
to the branch it describes. Claude Code draws its notifications on the right
of the first row, so line 1 would get covered. `>` still works on any line,
but no reserve-width flag for notifications gets built, and the README
recommends line 2.

- Left group renders as today. Right group renders into the same buffer with
  the same separator rules and rewind trick.
- Visible width of each group is computed by skipping ANSI CSI/OSC sequences
  and counting codepoints, with wide glyphs (⏰ and other emoji) as 2 columns.
- Target width = `COLUMNS − 4 − --right-margin` (new flag, default 0, for
  users who set Claude Code's `padding`: they pass `2 × padding`). Insert
  spaces so the right group ends at the target width.
- If `COLUMNS` is missing/unparsable, or left + right don't fit, fall back to
  joining the right group after the left one with the normal separator.
- If the right group is empty, nothing changes. If the left group is empty
  and the right isn't, the line still renders (right-aligned).
- `default_layout` is **not** changed; `pr` is opt-in.

### The `pr` segment (hot path)

1. Resolve `{host, owner, name}`: from `workspace.repo` if present; else read
   `origin` URL from the repo's git config (same `.git` discovery as
   `readBranch`, incl. worktree `gitdir:` files → `commondir`) and parse
   `git@host:o/r.git`, `ssh://[user@]host[:port]/o/r(.git)`, `https://host/o/r(.git)`.
   No repo or no remote → render nothing.
2. Branch from `branchOf`. Detached HEAD → render nothing.
3. Read the cache record for `host/owner/name/branch`.
4. If the record is missing or older than its TTL, and no fresh lock exists,
   spawn the refresher detached and return immediately (don't wait).
5. Draw, merging the two sources (my call):
   - Cache `ok` (fresh or stale): draw it in full.
   - Cache `error` / `none` / missing, but stdin `pr` present: draw stdin's
     number + review state, no CI. Stdin is Claude Code's live view, so it
     beats a negative or failed fetch. This keeps a token-less GitHub user
     seeing their PR.
   - Cache `error` with no stdin `pr`: draw the record's last good value if it
     has one, else nothing. So an `error` record carries over the previous
     `ok` fields.
   - Otherwise: nothing.

Format: `PR #42 ✓ approved · ci ●`, roughly:
- `PR #42` in `blue`; wrapped in an OSC 8 link to the PR URL.
- review: `approved` green, `changes requested` red, `pending`/`review` dim,
  `draft` dim.
- CI: `●` green (success), amber (pending/running), red (failure); omitted when
  the forge reports no checks.
Exact glyphs/wording are the builder's call, constrained to the 8 palette
slots and to staying short. (My call, not explicitly approved by the user.)

### Cache

- Dir: `$XDG_CACHE_HOME/claude-statusline/pr/` (fallback `~/.cache/...`;
  `~/Library/Caches/...` on macOS is the builder's call). One file per
  `host/owner/name/branch`, with path components escaped so branch names
  containing `/` or `..` cannot escape the dir.
- Record: small line-based text (not JSON, to keep the hot path trivial),
  containing at least: fetched-at timestamp, outcome (`ok` / `none` / `error`),
  number, url, review state, CI state. Never a token.
- TTL: 60 s for `ok` and `none`; 300 s for `error` (backoff).
- Writes are atomic (write temp + rename). Lock: `<record>.lock` created with
  exclusive-create by the parent before spawning; treated as stale after 30 s;
  removed by the refresher when done.
- Shared across sessions by design (keyed on repo+branch, not `session_id`).

### Refresher (`statusline --refresh-pr`)

- Invoked as the same binary (`/proc/self/exe` or argv[0] resolution is the
  builder's call; must work on Linux and macOS) via `std.process.spawn` with
  stdin/stdout/stderr ignored and a new process group (`pgid = 0`), so
  Claude Code cancelling the statusline run doesn't kill it. Parent does not
  wait. The child must not become a zombie problem in practice (parent exits
  within ms; init reaps).
- Inputs passed by argv: host, owner, name, branch, forge kind, cache path.
  No tokens in argv.
- Hard overall timeout (~10 s) so a hung connection can't pin the lock
  forever (lock staleness is the backstop).
- Writes `ok` / `none` / `error` record; removes lock.
- `--refresh-pr` is not shown in `--help` (internal), but is listed in
  the README's implementation notes.

### Forge detection and adapters

`Forge = enum { github, forgejo, bitbucket }`. `detect(host)`:
- `github.com` → github; `bitbucket.org` → bitbucket;
- host matching a login URL in tea's config → forgejo;
- anything else → forgejo (Gitea-compatible `/api/v1`), and an `error`
  result is simply cached with backoff.
- A `--forge HOST=KIND[@URL]` override flag (repeatable) for self-hosted
  GitHub Enterprise, misdetections, SSH host aliases (`git@github-work:o/r`)
  and Forgejo on a sub-path. `URL` is the API base. (My call; small.)

API base vs. remote host (my call): the remote host (as written in the remote
or `workspace.repo.host`) stays the cache key and the detection input, and the
API base is resolved separately, in this order: `--forge …@URL`, then the
matching tea login URL (for Forgejo), then the default for the forge
(`https://api.github.com`, `https://HOST/api/v1`, `https://api.bitbucket.org/2.0`).
The refresher receives the resolved base in argv. Auth lookup matches on the
API base's host. README states that aliased hosts need `--forge`.

Each adapter: `fetch(client, repo, branch, token) !PrStatus` where
`PrStatus = { none } | { number, url, review, ci }`. Static dispatch via
`switch` on the enum, no vtables.

- **GitHub**: GraphQL `https://api.github.com/graphql` (or
  `https://HOST/api/graphql` for GHE), one query: open PR by
  `headRefName`, its `reviewDecision`/`isDraft`, and
  `commits(last:1){ statusCheckRollup { state } }`. Requires a token.
- **Forgejo/Gitea**: `https://HOST/api/v1/repos/{o}/{r}/pulls?state=open`
  filtered by `head.ref == branch` (paginate if needed), then
  `/pulls/{n}/reviews` for review state and
  `/commits/{head.sha}/status` for CI. Token optional (public repos).
- **Bitbucket Cloud**: `https://api.bitbucket.org/2.0/repositories/{o}/{r}/pullrequests?q=source.branch.name="BR" AND state="OPEN"`,
  participants' `approved`/`state` for review, `/pullrequests/{id}/statuses`
  for CI.

### Auth (`src/pr/auth.zig`)

Order, per forge, first hit wins:
- GitHub: `GH_TOKEN`, `GITHUB_TOKEN`, then `gh auth token --hostname HOST`.
- Forgejo: `FORGEJO_TOKEN`, `GITEA_TOKEN`, then tea's config
  (`~/.config/tea/config.yml`, login whose URL host matches) — read the file,
  don't fork `tea`.
- Bitbucket: `BITBUCKET_TOKEN` (bearer, repo/workspace access token); no CLI
  fallback exists.
- No token → GitHub/Bitbucket record `error` (backoff); Forgejo tries
  anonymously.

Note: the statusline inherits Claude Code's environment, so env vars must be
set where `claude` is launched.

### Error surfacing

Errors are cached with backoff and render per the merge rules in "The `pr`
segment" (stdin first, then the last good value, then nothing). A `statusline --pr-debug` style command that runs
the refresher in the foreground and prints the outcome would help users debug
auth; include it if cheap. (My call.)

## Testing

- Existing unit tests and `test/smoke.sh` keep passing.
- Unit tests: remote URL parsing (all three forms, `.git` suffix, ports),
  forge detection, cache path escaping (`/`, `..`), record round-trip, TTL
  logic, visible-width function (ANSI, OSC 8, wide glyphs), right-align
  padding math and fallback, each adapter's response parsing from fixture
  JSON (no network in tests).
- Smoke: `pr` in layout with no repo renders nothing and exits 0; `pr` with a
  pre-seeded cache file (via `XDG_CACHE_HOME` pointing at a temp dir) renders
  the expected text right-aligned for a given `COLUMNS`; stdin `pr` fallback
  renders when cache is empty. Smoke must not hit the network — the
  refresher spawn must be suppressible for tests (e.g. an env var or a
  pre-seeded fresh record + lock).

## Documentation

README: "one file" framing changes (title line, "Why it's one file" heading
→ about it being cheap); new `pr` segment row; `>` layout syntax; the cache +
background refresh as an explicit, opt-in exception to "no cache, no
background process"; auth env vars; recommend `refreshInterval` so a
finished fetch shows promptly; the Zig 0.17 notes.

## Left to the builder

Exact file names within the concern boundaries, render-context shape,
cache record syntax, glyph choices, macOS cache dir, how the refresher finds
its own executable, how the GraphQL/REST JSON is mapped into `PrStatus`,
pagination limits, and anything the Zig 0.17 compiler forces.
