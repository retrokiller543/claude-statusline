# statusline

A Claude Code statusline in Zig. No daemon, no cache, no background process
(unless you opt in to the `pr` segment, see [PR status](#pr-status)) — it reads the JSON that Claude Code pipes to stdin, prints up to three
lines, and exits in a couple of milliseconds.

```
5h━━───────── 19% ⏰52m →23% | 7d━━━━━━━━━━─ 91% ⏰3d04h →168% | Opus 5 | 83.1k/1M | cache 58m11s | $4.23
⤷ statusline · main · +148 -9 · 47m
⚙ effort:high · think:on · fast:off · style:default
```

Twelve themes, three bar shapes, nineteen segments you can arrange however
you like. `zig build && cp zig-out/bin/statusline ~/.claude/`.

## Why startup is the whole cost

A statusline is not on anyone's critical path, so wall-clock time is the wrong
thing to measure. What it actually spends is **CPU, once per second, per open
session** — and that multiplies. Twenty-four sessions at a one-second refresh
is twenty-four process launches every second, forever, in the background of
whatever you were doing.

Which makes process startup the entire bill. The work itself is a JSON parse
and some arithmetic:

| Segment | Where it comes from | Cost |
|---|---|---|
| `5h` / `7d` bars, reset clocks | `rate_limits.*` | free |
| model, context, cost, duration, version | `model`, `context_window`, `cost`, `version` | free |
| directory, `+148 -9` | `cwd`, `cost.total_lines_*` | free |
| `effort` / `think` / `fast` / `style` | `effort`, `thinking`, `fast_mode`, `output_style` | free |
| `→23%` projection | extrapolate the burn rate to `resets_at` | three lines of arithmetic |
| `cache 58m11s` | `mtime(transcript_path)` + the 1h cache TTL | one `stat` |
| branch name | read `.git/HEAD` | one `read` |
| `pr` (opt-in) | cache file, refreshed by a detached process | one `read`; a spawn when stale |

Everything on screen is either already in the payload or two syscalls away.
There is nothing here worth caching, and nothing worth keeping a process alive
for. The one exception is `pr`, which needs the network: it is the only segment
that uses a cache or a background process, and only when you put it in your
layout. The only real cost is starting up — so don't spend much starting up.

Two things that look free and are not:

- **Forking `git`** for a branch name costs an order of magnitude more CPU than
  this entire program. The name is sitting in `.git/HEAD`; read the file.
- **The `#!/usr/bin/env` shim.** If your `python3` resolves through a version
  manager, that first hop is a shell script that can cost several times more
  than the interpreter it goes on to exec.

## Segments

Nineteen, each of which renders nothing at all when its data is absent — a
missing field drops one segment, never the whole line.

| | | | |
|---|---|---|---|
| `5h` `7d` | rate-limit bar, reset clock, projection | `model` | display name |
| `ctx` | `83.1k/1M` | `ctxbar` | the same as a bar |
| `cache` | prompt-cache countdown | `cost` | session cost in USD |
| `dur` | session duration | `api` | time spent in API calls |
| `ver` | Claude Code version | `dir` | current directory |
| `branch` | git branch, or `(no git)` | `diff` | lines added / removed |
| `effort` `think` `fast` `style` | session modes | `pr` | PR status, opt-in, see [PR status](#pr-status) |
| `prs` | PRs across several repos, opt-in, see [Several repos](#several-repos) | | |

`ctxbar` exists for accounts with no rate limits at all — relays, Bedrock,
Vertex — where `5h` and `7d` render nothing and the line wants an anchor:

```sh
statusline --layout 'ctxbar,model,cache / dir,branch,diff'
```

## Layout

One flag describes the whole thing. `/` starts a line, `,` separates segments:

```sh
statusline --layout '5h,7d,model,ctx,cache,cost / dir,branch,diff,dur / effort,think,fast,style'
```

That is the default. Dropping a segment means deleting a word, reordering means
moving one, and adding a line means adding a `/` — which is why there is no
config file and no list of `show_x` toggles. Ordering and grouping come free
with a list and don't come at all with a pile of booleans.

`>` splits a line into a left and a right group. The right group is padded so
it ends at `COLUMNS - 4 - right_margin` (the client reserves 4 columns of its
own); with no `COLUMNS`, or when the two groups don't fit, it falls back to a plain separator after the left group.
Put it on line 2, where Claude Code's own notifications don't compete for the
right edge of row 1:

```sh
statusline --layout '5h,7d,model,ctx,cache,cost / dir,branch,diff,dur > pr / effort,think,fast,style'
```

`--right-margin N` (0..40, default 0) keeps N more columns free on the right.
Use it to match any `padding` you have configured for the statusline, so the
group lines up with the rest of the UI.

A line whose segments all render nothing is dropped, separator and all. So a
narrow layout on a quiet session collapses instead of leaving debris.

## PR status

`pr` shows the pull request for the current branch. It is opt-in: add it to a
line, typically the right group of line 2 (`… > pr`).

It renders from a cache only, never from the network. The cache lives in
`$XDG_CACHE_HOME/claude-statusline/pr` (else `~/.cache/claude-statusline/pr`,
on macOS `~/Library/Caches/claude-statusline/pr`) and is shared by all
sessions. When a record is stale (older than 60 s, or 300 s after an error),
the render spawns one detached `statusline --refresh-pr` and moves on; the next
render shows what it fetched. Set `refreshInterval` in `settings.json` so a
finished fetch shows up promptly instead of on your next keystroke. Until the
cache has something, the `pr` field Claude Code sends on stdin is used as an
instant fallback (GitLab `mr` is ignored). A detached HEAD shows nothing. Every
failure shows nothing or the last good value. `STATUSLINE_PR_NO_REFRESH=1`
suppresses the spawn.

The forge comes from the `origin` host: `github.com` is GitHub, `bitbucket.org`
is Bitbucket, anything else is treated as Forgejo/Gitea. `--forge
HOST=KIND[@URL]` (repeatable, max 8) overrides the kind and the API base, for
GitHub Enterprise, self-hosted instances, SSH aliases, or non-default API
paths:

```sh
statusline --layout '… > pr' --forge git.example.com=forgejo --forge ghe.corp=github@https://ghe.corp/api
```

For Forgejo, [tea](https://gitea.com/gitea/tea) logins also supply the API URL.

Tokens are optional for public Forgejo/Gitea repositories; GitHub and Bitbucket need one (without it only the PR Claude Code itself reports is shown). They are looked up in this order:

| Forge | Token |
|---|---|
| GitHub | `GH_TOKEN`, `GITHUB_TOKEN`, then `gh auth token --hostname HOST` |
| Forgejo | `FORGEJO_TOKEN`, `GITEA_TOKEN`, then the matching tea login's token |
| Bitbucket | `BITBUCKET_TOKEN` |

Environment variables must be set where `claude` is launched. The Forgejo env
token is only sent to a host named by a `--forge` override or a tea login;
otherwise requests go unauthenticated. If you only have `FORGEJO_TOKEN`, add
`--forge HOST=forgejo`. Tokens never appear in argv, the cache, or output, and
redirects are not followed. HTTPS proxies (`https_proxy`) are not supported.
An origin on an unknown host is treated as Forgejo and queried anonymously, so
add a `--forge` override for anything else.

If the segment is empty, run `statusline --pr-debug` inside the repository
first. It prints the repo, branch, forge, API base, token *source* (never the
value) and the outcome. It makes a real request, and accepts only `--forge`.

### Several repos

`pr` follows the current directory only. Its repo always comes from that
directory's own git `origin`, not from the `workspace.repo` Claude Code sends.
`prs` shows the PRs of every repo in the session. It is opt-in and not in the
default layout.

It looks at the current directory, the directory the session started in when
you are in a worktree (`worktree.original_cwd`), every `/add-dir` directory, and
the Claude-made worktrees under `<repo>/.claude/worktrees/`. There is one entry
per (repo, branch), and only branches with an open PR appear.

Entries are grouped by repo, the current repo first and in bold. The label is
the repo name, or `owner/name` when two shown repos share a name. The branch is
shown only when a repo has more than one PR. PRs in a group are joined with
` · `, groups with two spaces. When a group continues on the next line, its
label is repeated.

`prs` starts on its own line, in the right group if it has one. When the PRs do
not fit, it continues on the right side of the following lines that have no `>`,
then on new right-only lines appended after the last one, at most 3 lines in
all. `+N` counts the PRs not shown, including any entry too wide for every line.
Without `COLUMNS` it uses one line: 3 PRs, then `+N`.

Put `prs` last in its right group, because it takes the room that remains. In a
left group it renders on one line. It shares the budget of 3 refreshes per
render with `pr`.

```sh
statusline --layout '5h,7d,model,ctx,cache,cost / dir,branch,diff,dur > prs / effort,think,fast,style'
```

At `COLUMNS=60` with `--layout 'model,dir / dir > prs / dir'`:

```
infra
⤷ infra                   infra master #11 review · ci ●
⚙ infra                      infra dev #22 review · ci ●
          web #33 review · ci ●  tools #44 review · ci ●
```

## Themes

A theme is not a palette, it's an assignment of eight semantic slots. Any
colorscheme maps onto them once:

| Slot | Used for | Take your theme's |
|---|---|---|
| `ink` | text printed **on** a filled bar cell | background |
| `dir` | primary text | foreground |
| `dim` | separators, secondary text | comment / muted |
| `slot` | the empty part of a bar | surface / current-line |
| `green` `amber` `red` | bar fill, under 60 / 85 / over | green, yellow, red |
| `blue` | model name, mode flags | blue |

`ink` is the one that trips people up. It rides on top of a filled cell whose
background is green, amber or red — so it wants the theme's *background* color.
Fill in the foreground there and you get light text on a light fill.

Twelve are built in: `light` `dark` `gruvbox` `gruvbox-light` `nord` `mocha`
`latte` `tokyo-night` `dracula` `rose-pine` `solarized` `solarized-light`.
`light` and `dark` are deliberately desaturated — standard ANSI greens and
blues glare on a white terminal and light grays vanish into it outright.

Adding one is a single row in the table at the top of `src/theme.zig`. No
logic changes.

There is no terminal-background auto-detection, and there won't be: it needs an
OSC query and a reply read, and this program's stdout is a pipe, not a tty.

## Bar shapes

```
--bar block      5h[▓▓   19%   ] ⏰52m      fill is a background color; ▓ here is a stand-in
--bar hairline   5h━━───────── 19% ⏰52m
--bar dots       5h●●········· 19% ⏰52m
```

`block` parks the number inside the track so the segment holds a fixed width
however the percentage rounds, and flips the ink with the fill so the digits
stay legible across the seam. `hairline` and `dots` don't paint backgrounds,
which makes for a much quieter line. `--bar-width` takes 4 to 40.

A shape is four knobs in a table, not a renderer per style, so new ones are
also a single row.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/l0ng-ai/claude-statusline/main/install.sh | sh
```

Downloads the binary for your platform, verifies it against `checksums.txt`,
checks that it actually runs, and adds a `statusLine` entry to
`~/.claude/settings.json` — but only if you don't already have one. An existing
`statusLine` is your decision, and an unparseable settings.json is your
problem; it prints the snippet and leaves the file alone in both cases.
`NO_CONFIGURE=1` skips that step entirely, `INSTALL_DIR` and `VERSION`
override the rest.

No code signing or notarization is involved and none is needed. arm64 macOS
won't exec an unsigned binary, but Zig's linker ad-hoc signs during the link,
and release builds are checked for that signature before publishing.
Notarization only matters to Gatekeeper, and Gatekeeper only inspects files
carrying `com.apple.quarantine` — which `curl` doesn't set. (A *browser*
download would. `install.sh` strips the attribute anyway.)

### From source

Needs Zig 0.17.

```sh
zig build
cp zig-out/bin/statusline ~/.claude/statusline
```

`zig build` produces a ReleaseFast binary by default, since a debug build of
this would defeat the point. `-Drelease=false` gets you the debug one.

Either way, in `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "/Users/you/.claude/statusline --theme nord --bar hairline",
    "refreshInterval": 1
  }
}
```

Configuration lives entirely in that command string, which is the point of
using flags rather than a config file or environment variables: the complete
current setup is visible in the same place you already look, and environment
variables aren't reliably visible to a spawned statusline process anyway
(the one exception is PR status, whose API tokens come from the environment; see above).

`statusline --list` prints every theme, shape and segment name.

## Cost

`python3 bench/bench.py`, 100 invocations each, CPU attributed via
`getrusage(RUSAGE_CHILDREN)`. The last column is the share of one core at
twenty-four sessions refreshing once a second.

| | CPU/call | wall/call | @24 Hz |
|---|---|---|---|
| **this** (no `pr`) | **2.4 ms** | 3.8 ms | **5.7%** of a core |
| `bench/statusline.py` | 24.0 ms | 26.0 ms | 57.6% |

`bench/statusline.py` is the control, not an alternative. It produces
byte-identical output for the default layout — same bars, same colors, same
column for every glyph — in less than half the code, and costs ten times as
much. Profiling puts about 1 ms of that 24 ms in its own logic. The other 95%
is CPython booting.

That is what a native binary buys, and it's also why a resident daemon doesn't
buy the same thing: a daemon's thin client is another process paying the same
startup floor, plus a process that now runs whether or not anyone is looking.

`pr` is the one segment that breaks "no cache, no background process", and only
when you ask for it: it reads one cache file per render, and a stale record
costs one detached spawn (at most one per render, guarded by a lock).

If the cost ever does matter, `refreshInterval` is the cheapest lever, since
the aggregate rate is sessions divided by interval.

## Implementation notes

**`pr` is the exception.** Everything else here is stateless. With `pr` in the
layout, a stale cache entry spawns a detached `statusline --refresh-pr` that
fetches over HTTPS and writes the cache; the render itself never waits on it.
Without `pr` in `--layout` there is no cache read, no lock and no spawn.

**Optional segments are free.** The renderer writes everything into one buffer
and tracks the write position. For each segment it marks the position, emits
the separator, runs the segment, and rewinds over both if the segment turned
out to have nothing to say. Two things fall out of that for nothing: no orphan
separators, and an all-empty line produces no blank line rather than a bare
prefix.

**Failures degrade, they don't propagate.** Every JSON lookup returns null
instead of trapping. Unparseable input, a missing field, a `stat` that fails —
each of those costs one segment. An unknown segment name or a rejected flag is
printed *on the statusline itself* in red, because stderr from a statusline
command is swallowed by the client and a silently-dropped flag is
indistinguishable from a broken build. At a terminal, where stdin would never
arrive, a bad flag exits instead of hanging.

**One arena, never freed.** The process lives about two milliseconds; the OS
reclaims it. `main` takes `std.process.Init.Minimal` rather than the full
`Init`, which would parse the entire environment into a map and set up preopens
before `main` is even entered — more work than everything below it put
together.

### On Zig 0.17

0.16 reworked IO into an explicit dependency, so most examples online
no longer compile:

- `std.fs.File` is now `std.Io.File`; `writer()` / `reader()` take an `Io`
- `std.time.timestamp()` is gone — wall clock is `std.Io.Timestamp.now(io, .real)`
- `std.process.argsAlloc` is gone; argv arrives through the `main` parameter
- `std.posix.isatty` is now `File.isTty(io)`
- `{d:0>2}` reads the leading `0` as a sign flag on signed integers and renders
  `5` as `+5` instead of `05`, hence the hand-rolled `pad()`
- `std.Build` has no `args` field; forward `zig build run -- ...` arguments with
  `run.addPassthruArgs()`

## Tests

```sh
zig build test     # unit tests, smoke test, install-script test
zig build smoke    # just the smoke test
```

The smoke test feeds real payloads through the built binary and checks the
things that are easy to break by accident: every theme and shape survives a
full payload, every segment renders standalone, an empty payload produces zero
lines, malformed JSON still exits 0, and a bad flag names itself on the line.

`test/install-test.sh` covers the settings.json merge — the only code in this
repo that writes to a file somebody else owns. It extracts the merge step out
of `install.sh` rather than keeping a copy, so it can't drift from what ships.

## License

MIT.
