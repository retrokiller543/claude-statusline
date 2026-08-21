#!/bin/sh
# Install the statusline binary.
#
#   curl -fsSL https://raw.githubusercontent.com/l0ng-ai/claude-statusline/main/install.sh | sh
#
# Environment:
#   VERSION=v0.2.0     install a specific release (default: latest)
#   INSTALL_DIR=path   where to put the binary (default: ~/.claude)
#   NO_CONFIGURE=1     do not touch settings.json
#
# There is no code signing step and none is needed. arm64 macOS refuses to
# exec an unsigned binary, but Zig's linker ad-hoc signs during the link.
# Notarization only matters to Gatekeeper, and Gatekeeper only looks at files
# carrying com.apple.quarantine — which curl does not set.

set -eu

REPO="l0ng-ai/claude-statusline"
VERSION="${VERSION:-latest}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/.claude}"
SETTINGS="$HOME/.claude/settings.json"

say() { printf '%s\n' "$*"; }
die() { printf 'install: %s\n' "$*" >&2; exit 1; }

# ── work out which asset we need ────────────────────────────────────────────

os="$(uname -s)"
arch="$(uname -m)"

case "$os" in
    Darwin) os=macos ;;
    Linux) os=linux ;;
    *) die "unsupported operating system: $os" ;;
esac

case "$arch" in
    arm64 | aarch64) arch=aarch64 ;;
    x86_64 | amd64) arch=x86_64 ;;
    *) die "unsupported architecture: $arch" ;;
esac

asset="statusline-$arch-$os.tar.gz"

if [ "$VERSION" = latest ]; then
    base="https://github.com/$REPO/releases/latest/download"
else
    base="https://github.com/$REPO/releases/download/$VERSION"
fi

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v tar >/dev/null 2>&1 || die "tar is required"

# ── download and verify ─────────────────────────────────────────────────────

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

say "downloading $asset ($VERSION)"
curl -fsSL -o "$tmp/$asset" "$base/$asset" ||
    die "no such asset: $base/$asset"
curl -fsSL -o "$tmp/checksums.txt" "$base/checksums.txt" ||
    die "could not fetch checksums.txt"

sha256() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1"
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    else
        return 1
    fi
}

if want="$(grep " $asset\$" "$tmp/checksums.txt" | cut -d' ' -f1)" && [ -n "$want" ]; then
    if got="$(cd "$tmp" && sha256 "$asset" | cut -d' ' -f1)"; then
        [ "$want" = "$got" ] || die "checksum mismatch for $asset"
        say "checksum ok"
    else
        say "warning: no sha256 tool found, skipping verification"
    fi
else
    die "$asset is not listed in checksums.txt"
fi

# ── install ─────────────────────────────────────────────────────────────────

tar xzf "$tmp/$asset" -C "$tmp"
[ -f "$tmp/statusline" ] || die "archive did not contain a statusline binary"

mkdir -p "$INSTALL_DIR"
chmod +x "$tmp/statusline"
# Belt and braces: curl does not set this, but a browser download would, and
# then macOS kills the process on exec with no useful message.
xattr -d com.apple.quarantine "$tmp/statusline" 2>/dev/null || true
mv "$tmp/statusline" "$INSTALL_DIR/statusline"

# Prove it runs here rather than letting the statusline silently fail later.
echo '{}' | "$INSTALL_DIR/statusline" >/dev/null 2>&1 ||
    die "the installed binary does not run on this machine"

say "installed $INSTALL_DIR/statusline"

# ── wire it into settings.json ──────────────────────────────────────────────
#
# Only when statusLine is absent. An existing one is somebody's choice, and an
# unparseable settings.json is somebody's problem — neither is ours to
# overwrite. Done in Python because merging JSON in shell is how config files
# get destroyed.

configure() {
    command -v python3 >/dev/null 2>&1 || return 4
    python3 - "$SETTINGS" "$INSTALL_DIR/statusline" <<'PY'
import json, os, sys

path, binary = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        cfg = json.load(f)
except FileNotFoundError:
    cfg = {}
except (OSError, ValueError):
    sys.exit(2)
if not isinstance(cfg, dict):
    sys.exit(2)
if "statusLine" in cfg:
    sys.exit(3)

cfg["statusLine"] = {"type": "command", "command": binary, "refreshInterval": 1}
os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
tmp = path + ".install-tmp"
with open(tmp, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
PY
}

snippet() {
    say ""
    say "Add this to $SETTINGS:"
    say ""
    say '  "statusLine": {'
    say '    "type": "command",'
    say "    \"command\": \"$INSTALL_DIR/statusline\","
    say '    "refreshInterval": 1'
    say '  }'
}

if [ "${NO_CONFIGURE:-}" = 1 ]; then
    snippet
else
    rc=0
    configure || rc=$?
    case "$rc" in
        0) say "configured $SETTINGS" ;;
        2)
            say "warning: $SETTINGS is not valid JSON, leaving it alone"
            snippet
            ;;
        3)
            say "$SETTINGS already defines statusLine, leaving it alone"
            snippet
            ;;
        *)
            say "python3 not found, cannot edit settings.json safely"
            snippet
            ;;
    esac
fi

say ""
say "Try it:   echo '{}' | $INSTALL_DIR/statusline --list"
say "Options:  $INSTALL_DIR/statusline --help"
