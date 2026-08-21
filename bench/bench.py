#!/usr/bin/env python3
"""Measure what a statusline costs, in the unit that matters.

Wall time is the wrong unit here. A statusline is not on anyone's critical
path; what it spends is CPU, once per second, per open session. So this
measures CPU via getrusage(RUSAGE_CHILDREN) — user plus system, attributed to
the child processes — and reports it two ways: per invocation, and as a share
of one core at the aggregate refresh rate.

    python3 bench/bench.py                       # the defaults, at 24 Hz
    python3 bench/bench.py --hz 60 -n 200
    python3 bench/bench.py --hz 24 ./some-other-statusline

Aggregate rate is sessions divided by refreshInterval. Twenty-four sessions
refreshing once a second is 24 Hz.
"""

import argparse
import json
import os
import resource
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

DEFAULTS = [
    os.path.join(ROOT, "zig-out", "bin", "statusline"),
    os.path.join(HERE, "statusline.py"),
]


def payload(transcript):
    now = time.time()
    return json.dumps(
        {
            "cwd": ROOT,
            "transcript_path": transcript,
            "version": "2.1.3",
            "model": {"id": "claude-opus-5", "display_name": "Opus 5"},
            "rate_limits": {
                "five_hour": {"used_percentage": 19, "resets_at": now + 54 * 60},
                "seven_day": {"used_percentage": 91, "resets_at": now + 3.2 * 86400},
            },
            "context_window": {
                "context_window_size": 1000000,
                "total_input_tokens": 83100,
            },
            "cost": {
                "total_cost_usd": 4.2317,
                "total_duration_ms": 2823000,
                "total_api_duration_ms": 412000,
                "total_lines_added": 148,
                "total_lines_removed": 9,
            },
            "effort": {"level": "high"},
            "thinking": {"enabled": True},
            "fast_mode": False,
            "output_style": {"name": "default"},
        }
    ).encode()


def cpu_of_children():
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return r.ru_utime + r.ru_stime


def measure(cmd, body, n):
    # One untimed run so the page cache and dynamic linker are warm for both
    # candidates alike; otherwise the first one measured pays for the second.
    subprocess.run(cmd, input=body, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    cpu0, wall0 = cpu_of_children(), time.perf_counter()
    for _ in range(n):
        subprocess.run(
            cmd, input=body, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )
    cpu = cpu_of_children() - cpu0
    wall = time.perf_counter() - wall0
    return cpu / n * 1000, wall / n * 1000


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("candidates", nargs="*", default=DEFAULTS)
    ap.add_argument("-n", type=int, default=100, help="invocations per candidate")
    ap.add_argument("--hz", type=float, default=24, help="aggregate refresh rate")
    args = ap.parse_args()

    candidates = [c for c in (args.candidates or DEFAULTS) if os.path.exists(c)]
    missing = [c for c in (args.candidates or DEFAULTS) if not os.path.exists(c)]
    for m in missing:
        print(f"skipping {rel(m)} (not built?)", file=sys.stderr)
    if not candidates:
        sys.exit("nothing to measure")

    with tempfile.NamedTemporaryFile(suffix=".jsonl") as t:
        body = payload(t.name)

        width = max(len(rel(c)) for c in candidates)
        print(f"{'':{width}}  {'CPU/call':>10} {'wall/call':>10} {'@' + f'{args.hz:g} Hz':>10}")
        for c in candidates:
            # Invoke .py through this interpreter rather than its shebang, so
            # the number is CPython's startup and not some shim's.
            cmd = [sys.executable, c] if c.endswith(".py") else [c]
            cpu, wall = measure(cmd, body, args.n)
            share = cpu * args.hz / 1000 * 100
            print(f"{rel(c):{width}}  {cpu:9.2f}ms {wall:9.2f}ms {share:9.1f}%")


def rel(p):
    return os.path.relpath(p, ROOT)


if __name__ == "__main__":
    main()
