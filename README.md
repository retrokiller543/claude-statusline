# claude-statusline

A Claude Code statusline in a single Zig file. No daemon, no cache, no
background process — it reads the JSON Claude Code pipes to stdin, prints three
lines, and exits in about 2ms.

```
5h[▓▓        19%   ]⏰54m →23% | 7d[▓▓▓▓      40%   ]⏰3d05h →66% | Opus 5 (1M context)(83.1k/1M) | cache 59m24s
⤷ 025 · main · +148 -9
⚙ effort:high · think:on · fast:off · style:王垠体
```

## Why this exists

The popular statusline tools run a **resident daemon**. Measured on this
machine, one of them burned 6.7% of a core continuously — including while
zero sessions were active, because its 1Hz render loop re-scanned the whole
session tree every tick regardless.

That daemon exists to hide startup cost, not compute cost. The actual work is
trivial: **almost everything on screen is already in the stdin payload.**

| Segment | Source | Free? |
|---|---|---|
| `5h` / `7d` bars, reset clocks | `rate_limits.*` | yes |
| model name, context tokens | `model`, `context_window` | yes |
| directory | `cwd` | yes |
| `+148 -9` | `cost.total_lines_{added,removed}` | yes |
| `effort` / `think` / `fast` / `style` | `effort`, `thinking`, `fast_mode`, `output_style` | yes |
| `→23%` projection | linear extrapolation to `resets_at` | 3 lines of arithmetic |
| `cache 59m24s` | `mtime(transcript_path)` + 1h TTL | one `stat` |
| branch name | read `.git/HEAD` | one file read |

Fourteen segments, eleven of them handed over for free. There is nothing here
worth caching, let alone running a daemon for.

## Cost

Measured with `getrusage(RUSAGE_CHILDREN)` over 100 invocations. The `@24Hz`
column is what it actually costs on a machine with ~23 open Claude Code
sessions, each refreshing once per second.

| | CPU per call | @24Hz | resident |
|---|---|---|---|
| **this (Zig)** | **2.44 ms** | **5.9%** of a core | none |
| reference/statusline.py | 27.82 ms | 66.8% | none |
| a daemon-backed tool | 39.28 ms | 94.3% | + 6.7% always-on |

The Python version is in `reference/` because it makes the point: it produces
**byte-identical output** and is less than half the code, yet costs 11x more.
Profiling it shows why — its own logic accounts for 1.1ms of that 27.82ms.
The other 96% is CPython starting up. That is the entire problem, and it is
why a daemon does not fix it: the daemon's thin client is itself a Python
process paying the same 25ms floor.

Two things that look free and are not:

- **Forking `git`** to read a branch name costs ~25ms of CPU — more than this
  whole program. The name is sitting in `.git/HEAD`; just read the file.
- **`#!/usr/bin/env python3`** resolves through the pyenv shim, a bash script
  that costs ~220ms per launch — 8x the interpreter it is looking for.

## Install

```sh
zig build-exe statusline.zig -O ReleaseFast   # zig 0.16
cp statusline ~/.claude/statusline
```

Then in `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "/Users/you/.claude/statusline",
    "refreshInterval": 1
  }
}
```

`refreshInterval` is per session. With many sessions open the aggregate rate is
that multiplied by the session count, which is what the `@24Hz` column above
measures. Raising it is the cheapest lever if the cost ever matters.

## Theme

`theme_light` at the top of `statusline.zig` picks between two palettes, both
deliberately desaturated. Standard ANSI greens and blues glare on a white
terminal, and light grays vanish into it — an early version used 256-color
index `251` for the directory name, which on a light background is very nearly
invisible.

The bars carry their own percentage rather than printing it after the bracket,
so a segment keeps a fixed width however the number rounds. Ink flips with the
fill (near-white on filled, near-black on the empty track) so the digits stay
readable across the boundary. Fill goes green → amber at 60% → red at 85%.

## Notes on Zig 0.16

That release reworked IO into an explicit dependency, so most examples online
no longer compile:

- `std.fs.File` moved to `std.Io.File`
- `writer()` / `reader()` now take an `Io` argument
- `std.time.timestamp()` is gone; wall-clock time is `std.Io.Timestamp.now(io, .real)`
- `{d:0>2}` reads the leading `0` as a sign flag on signed integers, rendering
  `5` as `+5` instead of `05` — hence the hand-rolled `pad()`

Allocation is one arena that is never freed. The process lives ~2ms; the OS
reclaims everything on exit.
