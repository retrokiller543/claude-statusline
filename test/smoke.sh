#!/bin/sh
# End-to-end check: feed the binary realistic session JSON and assert on what
# comes back. Run directly or via `zig build smoke`.
#
#   sh test/smoke.sh [path-to-binary]
set -eu
# Byte semantics everywhere. `C.UTF-8` does not exist on macOS, where `wc -m`
# would then silently count bytes, so characters are counted by `chars` below
# without depending on any locale.
export LC_ALL=C

BIN="${1:-./zig-out/bin/statusline}"
[ -x "$BIN" ] || { echo "smoke: no binary at $BIN" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# Payloads below point cwd at this checkout, whose origin is a real forge: a
# `pr` segment must never spawn a refresher or touch the user's cache here.
export STATUSLINE_PR_NO_REFRESH=1
export XDG_CACHE_HOME="$TMP/cache"
: > "$TMP/transcript.jsonl"

now="$(date +%s)"
fail=0

# Characters in stdin: bytes minus UTF-8 continuation bytes (0x80-0xBF).
chars() { LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' '; }

check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then
    printf '  ok   %s\n' "$1"
  else
    printf '  FAIL %s: expected %s, got %s\n' "$1" "$2" "$3" >&2
    fail=1
  fi
}

# Percentages and reset times are relative to now so the projection arrow and
# the countdown both exercise their real code paths rather than clamping.
full() {
  cat <<EOF
{
  "cwd": "$PWD",
  "transcript_path": "$TMP/transcript.jsonl",
  "version": "2.1.3",
  "model": { "id": "claude-opus-5", "display_name": "Opus 5" },
  "rate_limits": {
    "five_hour": { "used_percentage": 19, "resets_at": $((now + 3240)) },
    "seven_day": { "used_percentage": 91, "resets_at": $((now + 277200)) }
  },
  "context_window": { "context_window_size": 1000000, "total_input_tokens": 83100 },
  "cost": {
    "total_cost_usd": 4.2317,
    "total_duration_ms": 2823000,
    "total_api_duration_ms": 412000,
    "total_lines_added": 148,
    "total_lines_removed": 9
  },
  "effort": { "level": "high" },
  "thinking": { "enabled": true },
  "fast_mode": false,
  "output_style": { "name": "default" }
}
EOF
}

# No rate_limits at all — relay, Bedrock, Vertex.
no_quota() {
  cat <<EOF
{ "cwd": "$PWD",
  "model": { "display_name": "Opus 5" },
  "context_window": { "context_window_size": 200000, "total_input_tokens": 83100 } }
EOF
}

plain() { "$BIN" "$@" | perl -pe 's/\e\[[0-9;]*m//g'; }
# Also strips OSC 8 hyperlinks.
bare() { "$BIN" "$@" | perl -pe 's/\e\]8;;[^\e]*\e\\//g; s/\e\[[0-9;]*m//g'; }

echo "smoke: $BIN"

check "default layout is 3 lines" 3 "$(full | plain | wc -l | tr -d ' ')"

# Every theme and every bar shape has to survive a full payload.
for theme in $("$BIN" --list | sed -n 's/^themes: *//p'); do
  check "theme $theme" 3 "$(full | plain --theme "$theme" | wc -l | tr -d ' ')"
done
for shape in $("$BIN" --list | sed -n 's/^bars: *//p'); do
  check "bar $shape" 3 "$(full | plain --bar "$shape" | wc -l | tr -d ' ')"
done

# Every segment has to render standalone without tripping over itself.
for seg in $("$BIN" --list | sed -n 's/^segments: *//p'); do
  full | "$BIN" --layout "$seg" >/dev/null 2>&1 ||
    { printf '  FAIL segment %s exited nonzero\n' "$seg" >&2; fail=1; }
done
echo "  ok   every segment renders standalone"

# A payload with nothing to say must not emit blank lines.
check "empty payload emits nothing" 0 "$(echo '{}' | plain | wc -l | tr -d ' ')"
check "a line whose segments are all empty is dropped" 1 \
  "$(no_quota | plain --layout '5h,7d / model' | wc -l | tr -d ' ')"

# Degradation, not death.
check "malformed json exits 0" 0 "$(echo 'not json' | "$BIN" >/dev/null 2>&1; echo $?)"
check "unknown segment is named on the line" 1 \
  "$(full | plain --layout 'bogus' | grep -c '?bogus')"
check "bad flag off a tty still renders" 0 \
  "$(full | "$BIN" --theme nope >/dev/null 2>&1; echo $?)"
check "bad flag is reported on the line" 1 \
  "$(full | plain --theme nope | grep -c 'unknown --theme')"

check "--help exits 0" 0 "$("$BIN" --help >/dev/null; echo $?)"
check "--list exits 0" 0 "$("$BIN" --list >/dev/null; echo $?)"

# Bar width bounds.
check "--bar-width 4 accepted" 3 "$(full | plain --bar-width 4 | wc -l | tr -d ' ')"
check "--bar-width 40 accepted" 3 "$(full | plain --bar-width 40 | wc -l | tr -d ' ')"
check "--bar-width 3 rejected" 1 "$(full | plain --bar-width 3 | grep -c 'out of range')"
check "--bar-width 99 rejected" 1 "$(full | plain --bar-width 99 | grep -c 'out of range')"

# Right-aligned group.
# right group ends exactly at COLUMNS-4
line="$(full | COLUMNS=120 plain --layout 'model > dir')"
check "right group is right-aligned" 116 "$(printf '%s' "$line" | chars)"
check "no COLUMNS falls back to a separator" 1 \
  "$(full | env -u COLUMNS "$BIN" --layout 'model > dir' | perl -pe 's/\e\[[0-9;]*m//g' | grep -c 'Opus 5 | ')"
check "right-only line still renders" 1 "$(no_quota | COLUMNS=80 plain --layout '5h > model' --theme light | grep -c 'Opus 5')"
# no_quota has no cost block, so `api` renders nothing there
check "empty right group adds nothing" "$(no_quota | plain --layout 'model')" \
  "$(no_quota | COLUMNS=80 plain --layout 'model > api')"
# Wide (CJK) cells: M + 5 spaces + 5 wide chars is 11 characters but 16 cells
# (COLUMNS-4); too wide to fit at COLUMNS=12, so it falls back to a separator.
cjk='{"cwd":"/界界界界界","model":{"display_name":"M"}}'
line="$(printf '%s' "$cjk" | COLUMNS=20 plain --layout 'model > dir')"
check "CJK right group aligns by cells" 11 "$(printf '%s' "$line" | chars)"
check "CJK right group falls back when it cannot fit" 1 \
  "$(printf '%s' "$cjk" | COLUMNS=12 plain --layout 'model > dir' | grep -c '^M | 界界界界界$')"
check "--right-margin 41 rejected" 1 "$(full | plain --right-margin 41 | grep -c 'out of range')"
line="$(full | COLUMNS=120 plain --layout 'model > dir' --right-margin 4)"
check "--right-margin shifts the group" 112 "$(printf '%s' "$line" | chars)"

# The pr segment, against a throwaway repo and cache.
git init -q -b feature/x "$TMP/repo"
git -C "$TMP/repo" remote add origin git@github.com:acme/widgets.git
git -C "$TMP/repo" -c user.name=smoke -c user.email=smoke@example.invalid \
  -c commit.gpgsign=false -c core.hooksPath=/dev/null \
  commit -q --allow-empty -m init
pr_payload() { # pr_payload <cwd> [extra json members]
  printf '{ "cwd": "%s"%s }\n' "$1" "${2:+, $2}"
}
record="$TMP/cache/claude-statusline/pr/github.com/acme/widgets/feature%2Fx"

check "pr outside a repo renders nothing" 0 \
  "$(norepo="$(mktemp -d)"
    pr_payload "$norepo" '"pr": {"number": 7, "url": "https://github.com/acme/widgets/pull/7"}' |
      plain --layout pr | wc -l | tr -d ' '
    rmdir "$norepo")"

mkdir -p "$(dirname "$record")"
printf 'v1\nfetched_at %s\noutcome ok\nnumber 42\nurl https://github.com/acme/widgets/pull/42\nreview approved\nci success\n' \
  "$now" > "$record"
check "pr renders a cached record" 1 \
  "$(pr_payload "$TMP/repo" | bare --layout pr | grep -c 'PR #42 ✓ approved · ci ●')"
line="$(pr_payload "$TMP/repo" | COLUMNS=100 bare --layout 'dir > pr')"
check "pr right-aligns despite its hyperlink" 96 "$(printf '%s' "$line" | chars)"

stdin_pr='"pr": { "number": 7, "url": "https://github.com/acme/widgets/pull/7", "review_state": "pending" }'
check "pr falls back to stdin on an empty cache" 1 \
  "$(pr_payload "$TMP/repo" "$stdin_pr" | XDG_CACHE_HOME="$TMP/empty" bare --layout pr | grep -c 'PR #7 review')"

# A stdin workspace.repo naming another repo must not redirect the lookup: the
# directory's own origin decides which record is read.
other="$TMP/cache/claude-statusline/pr/github.com/other/thing"
mkdir -p "$other"
printf 'v1\nfetched_at %s\noutcome ok\nnumber 99\nurl https://github.com/other/thing/pull/99\nreview approved\nci success\n' \
  "$now" > "$other/feature%2Fx"
ws_other='"workspace": { "repo": { "host": "github.com", "owner": "other", "name": "thing" } }'
out="$(pr_payload "$TMP/repo" "$ws_other" | bare --layout pr)"
check "pr trusts the origin over stdin workspace.repo" "1 0" \
  "$(printf '%s' "$out" | grep -c 'PR #42 ') $(printf '%s' "$out" | grep -c 'PR #99 ')"

# The one check that lets a refresher spawn: no token, and a forge override
# pointing at a closed local port, so it can only fail locally.
lockcache="$TMP/lockcache"
rc="$(pr_payload "$TMP/repo" | env -u STATUSLINE_PR_NO_REFRESH -u GH_TOKEN -u GITHUB_TOKEN \
  XDG_CACHE_HOME="$lockcache" "$BIN" --layout pr --forge github.com=github@http://127.0.0.1:9 >/dev/null; echo $?)"
check "pr with refresh allowed exits 0" 0 "$rc"
# The refresher only runs after taking the lock, and it may already have
# failed, written its record and unlocked by the time this looks.
lockrec="$lockcache/claude-statusline/pr/github.com/acme/widgets/feature%2Fx"
check "pr takes the refresh lock on an empty cache" 1 \
  "$(test -f "$lockrec.lock" || test -f "$lockrec" && echo 1 || echo 0)"

git -C "$TMP/repo" checkout -q --detach
check "pr on a detached HEAD renders nothing" 0 \
  "$(pr_payload "$TMP/repo" "$stdin_pr" | plain --layout pr | wc -l | tr -d ' ')"

# The prs segment: three tmp repos, four branches, every record seeded fresh.
mkrepo() { # mkrepo <dir> <branch> <origin-name>
  git init -q -b "$2" "$TMP/$1"
  git -C "$TMP/$1" remote add origin "git@github.com:acme/$3.git"
}
seed() { # seed <repo-name> <branch> <number>
  d="$TMP/cache/claude-statusline/pr/github.com/acme/$1"
  mkdir -p "$d"
  printf 'v1\nfetched_at %s\noutcome ok\nnumber %s\nurl https://github.com/acme/%s/pull/%s\nreview pending\nci success\n' \
    "$now" "$3" "$1" "$3" > "$d/$2"
}
mkrepo infra master infra
mkrepo infra2 dev infra
mkrepo web feat web
mkrepo tools main tools
seed infra master 11
seed infra dev 22
seed web feat 33
seed tools main 44
prs_payload() {
  printf '{ "cwd": "%s/infra", "workspace": { "current_dir": "%s/infra", "added_dirs": ["%s/infra2", "%s/web", "%s/tools"] } }\n' \
    "$TMP" "$TMP" "$TMP" "$TMP" "$TMP"
}
# Longest visible line, in characters.
widest() { while IFS= read -r l; do printf '%s' "$l" | chars; echo; done | sort -n | tail -1; }

out="$(prs_payload | COLUMNS=120 bare --layout 'model,dir / dir > prs / dir')"
check "prs at 120 columns keeps the layout's 3 lines" 3 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
check "prs at 120 columns puts every repo on line 2" "4 1" \
  "$(printf '%s\n' "$out" | sed -n 2p | grep -o 'infra master #11\|dev #22\|web #33\|tools #44' | wc -l | tr -d ' ') \
$(printf '%s\n' "$out" | sed -n 2p | grep -c 'web #33 review · ci ●  tools #44')"
check "prs at 120 columns ends at COLUMNS-4" 116 "$(printf '%s\n' "$out" | sed -n 2p | tr -d '\n' | chars)"
check "prs at 120 columns fits" 1 "$([ "$(printf '%s\n' "$out" | widest)" -le 116 ] && echo 1 || echo 0)"

out="$(prs_payload | COLUMNS=60 bare --layout 'model,dir / dir > prs / dir')"
check "prs at 60 columns spills to a fourth line" 4 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
check "prs at 60 columns continues on line 3's right side" "1 56" \
  "$(printf '%s\n' "$out" | sed -n 3p | grep -c 'infra dev #22') $(printf '%s\n' "$out" | sed -n 3p | tr -d '\n' | chars)"
check "prs at 60 columns appends a right-only line" "1 56" \
  "$(printf '%s\n' "$out" | sed -n 4p | grep -c '^ *web #33 review · ci ●  tools #44') $(printf '%s\n' "$out" | sed -n 4p | tr -d '\n' | chars)"
check "prs at 60 columns fits" 1 "$([ "$(printf '%s\n' "$out" | widest)" -le 56 ] && echo 1 || echo 0)"
out="$(prs_payload | COLUMNS=30 bare --layout 'dir > prs')"
check "prs at 30 columns fits and never exceeds 3 lines" "1 1" \
  "$([ "$(printf '%s\n' "$out" | widest)" -le 26 ] && echo 1 || echo 0) $([ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" -le 3 ] && echo 1 || echo 0)"
check "prs without COLUMNS is one line with +N" "1 1" \
  "$(prs_payload | env -u COLUMNS "$BIN" --layout 'dir > prs' | wc -l | tr -d ' ') \
$(prs_payload | env -u COLUMNS "$BIN" --layout 'dir > prs' | grep -c '+1')"
check "a layout without prs emits no extra lines" 3 \
  "$(prs_payload | COLUMNS=60 bare --layout 'model,dir / dir > pr / dir' | wc -l | tr -d ' ')"

# An entry no line can hold is counted in +N, never dropped silently.
longname=averyveryveryveryveryveryveryverylongrepositoryname
mkrepo "$longname" master "$longname"
seed $longname master 55
long_payload() {
  printf '{ "cwd": "%s/infra", "workspace": { "current_dir": "%s/infra", "added_dirs": ["%s/web", "%s/%s", "%s/tools"] } }\n' \
    "$TMP" "$TMP" "$TMP" "$TMP" "$longname" "$TMP"
}
out="$(long_payload | COLUMNS=60 bare --layout 'model / dir > prs / dir')"
check "an unplaceable PR shows up in +N" "1 1" \
  "$(printf '%s\n' "$out" | grep -c '+1') $([ "$(printf '%s\n' "$out" | widest)" -le 56 ] && echo 1 || echo 0)"
check "the placeable PRs around it are still shown" 1 \
  "$(printf '%s\n' "$out" | grep -c 'tools #44')"

# Hidden PR plus one exactly as wide as a right-only line: nothing may vanish.
n38=$(printf 'h%.0s' $(seq 1 38))
n37=$(printf 'k%.0s' $(seq 1 37))
for n in "$n38" "$n37"; do mkrepo "$n" master "$n"; seed "$n" master 66; done
out="$(printf '{ "cwd": "%s/infra", "workspace": { "current_dir": "%s/infra", "added_dirs": ["%s/%s", "%s/%s"] } }\n' \
  "$TMP" "$TMP" "$TMP" "$n38" "$TMP" "$n37" | COLUMNS=60 bare --layout 'dir > prs')"
check "hidden plus exactly-widest PR closes out with +N" "1 1" \
  "$(printf '%s\n' "$out" | grep -c ' +2$') $([ "$(printf '%s\n' "$out" | widest)" -le 56 ] && echo 1 || echo 0)"

[ "$fail" -eq 0 ] || { echo "smoke: FAILED" >&2; exit 1; }
echo "smoke: all checks passed"
