# Multi-repo PR status (`prs` segment) — design

Status: approved in conversation 2026-11-28. Lands on branch `split-and-pr`
(PR #1), not a stacked PR.

## Intent

The user works across several repos in one Claude Code session (for example
`~/dev/infra` with `infra-kube` and `helm-rs` added via `/add-dir`, plus
Claude-made worktrees). They want every open PR of that working set visible,
and it must be unmistakable which repo each status belongs to. The left side of
the statusline is already busy, so PRs live on the right and may wrap downward.

## Goals

- A new `prs` segment showing the open PRs of every branch in the session's
  working set.
- Repo is always labelled; PRs of one repo are grouped under one label.
- Flows from line 2's right side down into following lines' right side, adding
  right-only lines when needed, at most 3 lines carrying `prs` in total.
- Claude-made worktrees are included by default (no flag).
- Render path stays network-free and cheap (a few file reads per candidate).
- Fix: a directory's repo is derived from that directory's own git origin, not
  from the session-level `workspace.repo` (which may describe another dir).

## Non-goals

- Listing every git worktree of a repo (only Claude-made ones under
  `.claude/worktrees/`).
- Showing branches without an open PR.
- Making `prs` part of the default layout (it causes network calls; the user
  adds it). The `pr` segment stays unchanged except for the repo fix.
- New flags for line caps or entry caps.

## Anti-goals

- A render that waits on the network, or spawns more than 3 refreshers.
- An entry whose repo can't be told from the line it sits on.
- Breaking existing layouts, the `pr` segment, or the cache format.

## Candidates

Collected in this order, then de-duplicated by (repo, branch), first wins:

1. `workspace.current_dir` (fallback: top-level `cwd`) — the *current* candidate.
2. `worktree.original_cwd`, when present.
3. Each string in `workspace.added_dirs`, in order.
4. For every distinct repo root found in 1–3: each directory
   `<main worktree root>/.claude/worktrees/<name>` that exists and whose HEAD is
   a branch. The main worktree root is the parent of the common git dir when
   that dir is named `.git`; otherwise skip worktree discovery for that repo.

A candidate with no repo (no git, no parseable origin) or a detached HEAD is
dropped. Worktrees share the origin of their main repo; reuse it rather than
re-reading config.

Each surviving (repo, branch) is looked up exactly like the `pr` segment does:
cache record → staleness → lock → detached refresher. Claude Code's stdin `pr`
fallback applies only to the current candidate. At most 3 refreshers are spawned
per render (a per-render budget shared with `pr`); the rest wait for a later
render.

## Display

Entries with an open PR, grouped by repo. Group order: the current candidate's
repo first, then repos in candidate order. Within a group: current branch first,
then candidate order.

```
infra master #31 ✓ · ci ● · feat-ingress #33 review · ci ●
```

- Repo label: repo `name`, in the primary text colour (the `dir` slot); the current repo's
  label is bold. If two shown repos share a `name`, both use `owner/name`.
- Each PR: `branch` (dim) + ` ` + `#N` (OSC 8 link to the PR) + the same review
  and CI marks the `pr` segment uses (` ✓`, ` ✗`, ` review`, ` draft`, ` · ci ●`).
  Wording may be shortened to fit, but the marks/colours match `pr`.
- The branch is omitted when its repo has exactly one PR shown.
- PRs inside a group are separated by ` · `; groups by two spaces.
- A group split across lines repeats its repo label at the start of the next
  line, so every line is self-describing.

## Wrapping

- `prs` must be in a line's right group (`… > prs`). In a left group it renders
  on one line with the overflow rule below.
- With `COLUMNS` known: the line holding `prs` places as many entries as fit in
  its right area (same target width as today: `COLUMNS - 4 - right_margin`, with
  at least one space gap to the left group). Remaining entries continue in the
  right area of the following layout lines that have no right group of their
  own, then in new right-only lines appended after the last layout line, until
  3 lines in total carry `prs`. Whatever still doesn't fit becomes `+N` (N = PRs
  not shown) at the end of the last `prs` line.
- Without `COLUMNS`: one line, at most 3 PRs, then `+N`.
- An entry is never split; a group may be.
- Appended right-only lines carry no line prefix.

## Constraints

- Zig 0.17.1; everything in the existing Global Constraints of
  `docs/superpowers/plans/2026-11-28-split-and-pr.md` still applies (tokens,
  no network in tests, render cost, `zig fmt`, shellcheck, cross-compiles).
- Cache record format and paths unchanged.

## Approaches considered

1. **Separate `prs` segment with layout-level overflow (chosen).** Keeps `pr`
   simple, isolates multi-repo cost to users who opt in, and the overflow lives
   in one place (layout).
2. Extend `pr` to show all repos — changes an existing segment's meaning and
   width; rejected.
3. Dedicated fourth line only (no wrap) — simpler, but the user asked for flow
   from line 2 down to fit more PRs.

## Left to the builder

Exact data structures, how layout and the segment exchange the pending entry
queue, shortened wording, and test layout — as long as behaviour above holds.
