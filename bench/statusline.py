#!/usr/bin/env python3
"""The control for the benchmark, not something to install.

This implements the default layout only, as directly as possible, so that
timing it against the Zig binary isolates one variable: interpreter startup.
Its own logic accounts for about 1ms of its runtime. The rest is CPython
booting, once per second, per session.

One caveat if you do time it: `#!/usr/bin/env python3` resolves through
whatever shim is first on PATH, and a version-manager shim is typically a shell
script costing several times more than the interpreter it goes on to exec.
Point the shebang at a real interpreter before drawing conclusions.
"""
import json, sys, time, os

THEME = "light"  # flip to "dark" if you switch terminal themes

# Muted, low-saturation palette. On a white background the usual 256-color
# ANSI greens/blues glare and light grays vanish outright, so every ink color
# here is dark enough to hold contrast against paper.
LIGHT = {"ink": (250, 248, 244), "green": (86, 138, 114), "amber": (176, 134, 58),
         "red": (172, 80, 68), "dim": (146, 138, 128), "slot": (216, 210, 198),
         "blue": (78, 104, 150), "dir": (72, 66, 60)}
DARK = {"ink": (28, 28, 30), "green": (126, 186, 158), "amber": (206, 168, 96),
        "red": (206, 118, 106), "dim": (128, 122, 114), "slot": (66, 64, 60),
        "blue": (138, 162, 208), "dir": (222, 216, 206)}
P = LIGHT if THEME == "light" else DARK

d = json.load(sys.stdin)


def fg(s, k):
    r, g, b = P[k]
    return f"\033[38;2;{r};{g};{b}m{s}\033[0m"


def bar(pct, width=11):
    """[███ 19%    ] — the number rides on the bar instead of after it, so the
    segment keeps a fixed width no matter how the percentage rounds."""
    lvl = "green" if pct < 60 else ("amber" if pct < 85 else "red")
    cells = f"{pct:.0f}%".rjust(4).center(width)
    n = round(pct / 100 * width)
    out = []
    for i, ch in enumerate(cells):
        # Ink flips with the fill so the digits stay legible on both halves.
        br, bg_, bb = P[lvl] if i < n else P["slot"]
        tr, tg, tb = P["ink"] if i < n else P["dir"]
        out.append(f"\033[48;2;{br};{bg_};{bb};38;2;{tr};{tg};{tb}m{ch}")
    return fg("[", "dim") + "".join(out) + "\033[0m" + fg("]", "dim")


def dur(s):
    """Seconds as 3d05h / 2h14m / 54m / 12s."""
    s = max(0, int(s))
    d_, h, m = s // 86400, s % 86400 // 3600, s % 3600 // 60
    if d_:
        return f"{d_}d{h:02d}h"
    if h:
        return f"{h}h{m:02d}m"
    return f"{m}m" if m else f"{s % 60}s"


def tokens(n):
    """1.2k / 83.1k / 200k / 1M — one decimal, dropped when it is a zero."""
    return f"{round(n / 1e5) / 10:g}M" if n >= 1e6 else f"{round(n / 1e2) / 10:g}k"


def window(label, w):
    """5h[███ 19%] ⏰54m →23% — the → is usage projected out to reset time."""
    pct, resets = w["used_percentage"], w["resets_at"]
    out = fg(label, "green") + bar(pct) + fg(" ⏰" + dur(resets - time.time()), "green")
    span = 5 * 3600 if label == "5h" else 7 * 86400
    elapsed = span - (resets - time.time())
    if elapsed > 60:  # too early in the window to extrapolate meaningfully
        out += fg(f" →{pct / elapsed * span:.0f}%", "dim")
    return out


parts = []
if rl := d.get("rate_limits"):
    if fh := rl.get("five_hour"):
        parts.append(window("5h", fh))
    if sd := rl.get("seven_day"):
        parts.append(window("7d", sd))

cw = d.get("context_window", {})
if model := d.get("model", {}).get("display_name"):
    parts.append(fg(model, "blue"))
if size := cw.get("context_window_size"):
    parts.append(fg(f"{tokens(cw.get('total_input_tokens', 0))}/{tokens(size)}", "dim"))

# Cache age is the one thing stdin doesn't hand over — but transcript_path
# does, and its mtime is the last API round-trip. Anthropic's extended cache
# TTL is 1h, so what's left is 3600s minus however long it's been idle.
if tp := d.get("transcript_path"):
    try:
        left = 3600 - (time.time() - os.stat(tp).st_mtime)
        if left > 0:
            parts.append(fg(f"cache {int(left) // 60}m{int(left) % 60:02d}s", "green"))
    except OSError:
        pass

cost = d.get("cost", {})
if usd := cost.get("total_cost_usd", 0):
    parts.append(fg(f"${usd:.2f}", "dim"))


def branch(start):
    """Read .git/HEAD directly instead of forking `git symbolic-ref`.

    Forking git costs an order of magnitude more CPU than this whole script.
    That looks free until you notice it runs once per second *per session*.
    """
    p = os.path.abspath(start)
    while True:
        g = os.path.join(p, ".git")
        if os.path.exists(g):
            try:
                if os.path.isfile(g):  # worktree/submodule: "gitdir: /real/path"
                    g = open(g).read().split(":", 1)[1].strip()
                head = open(os.path.join(g, "HEAD")).read().strip()
            except (OSError, IndexError):
                return None
            return head[16:] if head.startswith("ref: refs/heads/") else head[:7]
        parent = os.path.dirname(p)
        if parent == p:
            return None
        p = parent


# --- line 2: cwd, git branch, lines changed, session duration -------------
cwd = d.get("cwd", "")
seg = [fg(os.path.basename(cwd) or "/", "dir")]
b = branch(cwd) if cwd else None
seg.append(fg(b, "green") if b else fg("(no git)", "dim"))

if (a := cost.get("total_lines_added", 0)) or cost.get("total_lines_removed", 0):
    seg.append(fg(f"+{a}", "green") + " " + fg(f"-{cost.get('total_lines_removed', 0)}", "red"))
if ms := cost.get("total_duration_ms", 0):
    seg.append(fg(dur(ms / 1000), "dim"))

# --- line 3: modes --------------------------------------------------------
modes = [f"effort:{d.get('effort', {}).get('level', '?')}",
         f"think:{'on' if d.get('thinking', {}).get('enabled') else 'off'}",
         f"fast:{'on' if d.get('fast_mode') else 'off'}"]
if style := d.get("output_style", {}).get("name"):
    modes.append(f"style:{style}")

print(fg(" | ", "dim").join(parts))
print(fg("⤷ ", "dim") + fg(" · ", "dim").join(seg))
print(fg("⚙ " + " · ".join(modes), "blue"))
