#!/usr/bin/env bash
# Step 0 PTC smoke test: does run_code execute (sandbox available) and does the REPL keep state?
# Usage: scripts/smoke_ptc.sh <root-model>   (or: make smoke MODEL=...)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_dsh
load_env
require_key GEMINI_API_KEY
MODEL="${1:-${RLM_ROOT_MODEL:-}}"
[ -n "$MODEL" ] || die "give the root model: scripts/smoke_ptc.sh <model>"

new_run smoke
write_manifest kind=smoke-ptc "root_model=$MODEL" "root_reasoning=${RLM_ROOT_REASONING:-low}"

TASK='Use run_code for every step. Step 1: in one run_code call, compute 2n**100n as a BigInt and also set globalThis.smokeX = 41, then print both. Step 2: in a SEPARATE run_code call, print smokeX + 1 without redefining it. Finally reply with the two printed values only.'

cd "$RUN_WS"
# Launcher options (--patch) must come before the headless app's own options (--json).
RLM_ROOT_MODEL="$MODEL" timeout 300 dsh headless \
  --patch "$OVERLAYS/gemini.yml" --patch "$OVERLAYS/ptc.yml" \
  --json "$TASK" \
  > "$RUN_DIR/events.jsonl" 2> "$RUN_DIR/stderr.log"
rc=$?

EV="$RUN_DIR/events.jsonl"
n_code=$(grep -o '"run_code"' "$EV" | wc -l)
{
  echo "exit=$rc"
  if grep -q '^{"type":"error"' "$EV"; then
    echo "dsh error: $(grep -m1 '^{"type":"error"' "$EV" | cut -c1-300)"
  fi
  if grep -q '"phase":"turn_end".*"kind":"error"' "$EV"; then
    echo "turn ended with a model error (see stderr below)"
  fi
  if grep -q 'SANDBOX_UNAVAILABLE' "$EV" "$RUN_DIR/stderr.log"; then
    echo "sandbox: UNAVAILABLE (sudo apt install bubblewrap)"
  elif [ "$n_code" -gt 0 ]; then
    echo "sandbox: ok (run_code ran, no SANDBOX_UNAVAILABLE)"
  else
    echo "sandbox: unknown (run_code never ran)"
  fi
  echo "run_code mentions in events: $n_code"
  grep -q '1267650600228229401496703205376' "$EV" && echo "bigint 2^100: found" || echo "bigint 2^100: NOT found"
  grep -qE '\b42\b' "$EV" && echo "REPL persistence (42): found" || echo "REPL persistence (42): NOT found"
} | tee "$RUN_DIR/checks.txt"
echo "--- stderr (tail)"; tail -5 "$RUN_DIR/stderr.log"
echo "run dir: $RUN_DIR"
