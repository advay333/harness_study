# Shared helpers for repo scripts. Source it: . "$(dirname "$0")/lib.sh"
# Every script runs from the repo, keeps its state under var/, and never touches ~/.dsh.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VAR_DIR="$REPO_ROOT/var"
OVERLAYS="$REPO_ROOT/config/overlays"

# shellcheck disable=SC1091
. "$REPO_ROOT/config/versions.env"

# A user-local Node install (e.g. ~/.local/node) wins over the system one when present.
if [ -d "$HOME/.local/node/bin" ]; then
  PATH="$HOME/.local/node/bin:$PATH"
fi
export PATH

die() { echo "error: $*" >&2; exit 1; }

# Load KEY=VALUE lines from the repo's .env (gitignored) into the environment.
# The file is parsed, not executed. Variables already set in the environment win.
load_env() {
  local f="$REPO_ROOT/.env" line k v
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[3]}"
    v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    [ -n "${!k:-}" ] || export "$k=$v"
  done < "$f"
}

require_key() {
  [ -n "${!1:-}" ] || die "$1 is not set; add it to $REPO_ROOT/.env"
}

# version_ge A B: true when A >= B (dotted numeric versions).
version_ge() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

require_dsh() {
  command -v dsh >/dev/null || die "dsh not found; install it: npm install -g @deepseek-ai/dsh@$DSH_VERSION"
  local v; v="$(dsh --version)"
  [ "$v" = "$DSH_VERSION" ] || die "dsh is $v, this repo is pinned to $DSH_VERSION"
}

# new_run NAME: create var/runs/<timestamp>-NAME with a fresh DSH_HOME and workspace.
# Sets RUN_DIR, RUN_WS and exports DSH_HOME.
new_run() {
  local name="$1"
  RUN_DIR="$VAR_DIR/runs/$(date +%Y%m%d-%H%M%S)-$name"
  RUN_WS="$RUN_DIR/ws"
  mkdir -p "$RUN_DIR/home" "$RUN_WS"
  chmod 700 "$RUN_DIR/home"
  cp "$REPO_ROOT/config/dsh-home/cordis.patch.yml" "$RUN_DIR/home/"
  export DSH_HOME="$RUN_DIR/home"
}

# start_mock SCRIPT_JSON: run mock/mock_llm.py for this run (needs RUN_DIR) and point dsh at it.
# Its request/response logs go to $RUN_DIR/mock/. Stopped automatically when the script exits.
start_mock() {
  local script="$1" port_file
  mkdir -p "$RUN_DIR/mock"
  port_file="$RUN_DIR/mock/port"
  python3 "$REPO_ROOT/mock/mock_llm.py" --script "$script" --log-dir "$RUN_DIR/mock" \
    --port-file "$port_file" 2> "$RUN_DIR/mock/server.log" &
  MOCK_PID=$!
  trap stop_mock EXIT
  for _ in $(seq 1 50); do [ -s "$port_file" ] && break; sleep 0.1; done
  [ -s "$port_file" ] || die "mock did not start; see $RUN_DIR/mock/server.log"
  export RLM_MOCK_BASE_URL="http://127.0.0.1:$(cat "$port_file")/v1"
  export MOCK_API_KEY="mock-not-a-secret"
}

stop_mock() {
  if [ -n "${MOCK_PID:-}" ]; then kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null; MOCK_PID=; fi
}

# write_manifest KEY=VALUE...: record exactly what produced this run.
write_manifest() {
  local commit dirty
  commit="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
  if [ -n "$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null)" ]; then dirty=true; else dirty=false; fi
  node -e '
    const [out, commit, dirty, dsh, ...kv] = process.argv.slice(1);
    const m = { created: new Date().toISOString(), git_commit: commit, git_dirty: dirty === "true",
                dsh_version: dsh, node_version: process.version };
    for (const p of kv) { const i = p.indexOf("="); m[p.slice(0, i)] = p.slice(i + 1); }
    require("fs").writeFileSync(out, JSON.stringify(m, null, 2) + "\n");
  ' "$RUN_DIR/manifest.json" "$commit" "$dirty" "$(dsh --version)" "$@"
}
