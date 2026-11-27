#!/usr/bin/env bash
# Prepare a clone for RLM work. Safe to re-run. Installs nothing system-wide.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ok()   { printf '  ok    %s\n' "$*"; }
warn() { printf '  warn  %s\n' "$*"; }
fail=0
bad()  { printf '  FAIL  %s\n' "$*"; fail=1; }

echo "Checking prerequisites"
[ "$(uname -s)" = "Linux" ] && ok "Linux ($(uname -r))" || bad "not Linux; run inside WSL or a Linux machine"
case "$REPO_ROOT" in /mnt/*) warn "repo is on a Windows drive ($REPO_ROOT); clone it into the Linux filesystem for speed";; esac

if command -v node >/dev/null; then
  nv="$(node --version | sed 's/^v//')"
  version_ge "$nv" "$NODE_MIN_VERSION" && ok "node $nv" || bad "node $nv < $NODE_MIN_VERSION"
else
  bad "node not found (need >= $NODE_MIN_VERSION, e.g. the official tarball from nodejs.org)"
fi

if command -v dsh >/dev/null; then
  dv="$(dsh --version)"
  [ "$dv" = "$DSH_VERSION" ] && ok "dsh $dv" || bad "dsh $dv, pinned $DSH_VERSION: npm install -g @deepseek-ai/dsh@$DSH_VERSION"
else
  bad "dsh not found: npm install -g @deepseek-ai/dsh@$DSH_VERSION"
fi
command -v git >/dev/null && ok "git" || bad "git not found"
command -v bwrap >/dev/null && ok "bwrap (sandbox runner)" || warn "no bwrap; PTC will try Landlock. If 'make smoke' reports SANDBOX_UNAVAILABLE: sudo apt install bubblewrap"

[ "$fail" = 0 ] || die "fix the failures above, then re-run"

echo "Linking plugin imports to the installed dsh packages"
# Resolve the dsh package root from the dsh command itself (…/@deepseek-ai/dsh/lib/bin.js).
dsh_pkg="$(cd "$(dirname "$(readlink -f "$(command -v dsh)")")/.." && pwd)"
pkgs="$dsh_pkg/node_modules/@deepseek-ai"
[ -d "$pkgs" ] || die "expected $pkgs"
mkdir -p "$REPO_ROOT/plugin/node_modules"
ln -sfn "$pkgs" "$REPO_ROOT/plugin/node_modules/@deepseek-ai"
ok "plugin/node_modules/@deepseek-ai -> $pkgs"

echo "Local files"
mkdir -p "$VAR_DIR/runs"
ok "var/runs/"
if [ ! -f "$REPO_ROOT/.env" ]; then
  cp "$REPO_ROOT/.env.example" "$REPO_ROOT/.env"
  ok "created .env from .env.example"
fi
chmod 600 "$REPO_ROOT/.env"
load_env
if [ -n "${GEMINI_API_KEY:-}" ]; then ok "GEMINI_API_KEY set"; else warn "GEMINI_API_KEY empty: edit $REPO_ROOT/.env"; fi

echo "Setup complete."
