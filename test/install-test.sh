#!/bin/sh
# Tests the one part of install.sh that can destroy something: the settings.json
# merge. It extracts the Python block out of install.sh rather than keeping a
# copy, so this cannot drift away from what actually ships.
#
#   sh test/install-test.sh
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/install.sh"
[ -f "$src" ] || { echo "install-test: no install.sh at $src" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# shellcheck disable=SC2016  # the $ belongs to the sed pattern, not to a shell variable
sed -n '/python3 - "\$SETTINGS"/,/^PY$/p' "$src" | sed '1d;$d' > "$tmp/configure.py"
[ -s "$tmp/configure.py" ] || { echo "install-test: could not extract the merge step" >&2; exit 1; }

fail=0
BIN=/home/u/.claude/statusline

# check <name> <expected-exit> <file> [expected-substring...]
check() {
    name="$1"; want_rc="$2"; file="$3"; shift 3
    rc=0
    python3 "$tmp/configure.py" "$file" "$BIN" || rc=$?
    if [ "$rc" != "$want_rc" ]; then
        printf '  FAIL %s: expected exit %s, got %s\n' "$name" "$want_rc" "$rc" >&2
        fail=1
        return
    fi
    for want in "$@"; do
        if ! grep -q "$want" "$file"; then
            printf '  FAIL %s: %s missing from result\n' "$name" "$want" >&2
            fail=1
            return
        fi
    done
    printf '  ok   %s\n' "$name"
}

echo "install-test: settings.json merge"

# A fresh machine.
check "absent file is created" 0 "$tmp/new.json" '"statusLine"' '"refreshInterval": 2\?'

# The case that matters: an existing config must survive untouched.
printf '{\n  "model": "opus",\n  "env": {"FOO": "bar"}\n}\n' > "$tmp/existing.json"
check "existing keys are preserved" 0 "$tmp/existing.json" '"model"' '"FOO"' '"statusLine"'

# Someone else's statusLine is their decision.
printf '{"statusLine": {"command": "theirs"}}\n' > "$tmp/taken.json"
check "existing statusLine is left alone" 3 "$tmp/taken.json" '"theirs"'

# Refuse to guess at a file we cannot parse.
printf '{ not json at all\n' > "$tmp/broken.json"
check "unparseable file is left alone" 2 "$tmp/broken.json" 'not json at all'

# Valid JSON, wrong shape.
printf '[1, 2, 3]\n' > "$tmp/array.json"
check "non-object json is left alone" 2 "$tmp/array.json" '1, 2, 3'

# Rerunning must not duplicate or clobber what the first run wrote.
check "second run is a no-op" 3 "$tmp/new.json" "$BIN"

# No temp file may survive a run, successful or not.
if find "$tmp" -name '*.install-tmp' | grep -q .; then
    echo "  FAIL leftover .install-tmp file" >&2
    fail=1
else
    echo "  ok   no temp files left behind"
fi

[ "$fail" -eq 0 ] || { echo "install-test: FAILED" >&2; exit 1; }
echo "install-test: all checks passed"
