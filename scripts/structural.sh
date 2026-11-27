#!/usr/bin/env bash
# Structural checks for the RLM plugin on the local mock model ($0, deterministic):
#   budget   S7  sub-call budget: 20 requested, 5 allowed; run still finishes
#   restart  S5  state persists across run_code calls; after a process restart (resumed session)
#                old variables are gone cleanly and the context can be re-acquired
#   longrun  S9  30 steps of 9,000-char outputs: no compaction, no pruning; a 10 MB print is bounded
#   scaling  S2  root request size stays flat while the context grows from 20K to 1M chars
# Usage: scripts/structural.sh [scenario ...]   (or: make structural)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_dsh

CHECK="node $REPO_ROOT/checks/structural.mjs"
OVL=(--patch "$OVERLAYS/mock.yml" --patch "$OVERLAYS/ptc.yml")

make_context() {  # make_context FILE CHARS: deterministic text with a canary at 80%
  python3 - "$1" "$2" <<'EOF'
import random, sys
path, n = sys.argv[1], int(sys.argv[2])
random.seed(11)
words = ["alpha", "beta", "gamma", "delta", "omega", "record", "value", "note"]
parts, size = [], 0
while size < n:
    w = random.choice(words); parts.append(w); size += len(w) + 1
text = " ".join(parts)[:n]
pos = int(n * 0.8)
text = (text[:pos] + " CTXCANARY-11 " + text[pos:])[:n]
open(path, "w").write(text)
EOF
}

headless() {  # headless EVENTS_FILE TASK [extra args...]
  local out="$1" task="$2"; shift 2
  (cd "$RUN_WS" && timeout 300 dsh headless "${OVL[@]}" --patch "$RLM_OVERLAY" "$@" --json "$task" \
    > "$out" 2>> "$RUN_DIR/stderr.log")
}

scenario_budget() {
  new_run structural-budget
  write_manifest kind=structural scenario=budget
  write_rlm_overlay mock mock-sub 5
  make_context "$RLM_IO/context.txt" 10000
  start_mock "$REPO_ROOT/mock/scripts/budget.json"
  headless "$RUN_DIR/events.jsonl" "Run the budget scenario."; local rc=$?
  stop_mock
  $CHECK budget "$RUN_DIR" "$rc" | tee "$RUN_DIR/checks.txt"; return "${PIPESTATUS[0]}"
}

scenario_restart() {
  new_run structural-restart
  write_manifest kind=structural scenario=restart
  write_rlm_overlay mock mock-sub 10
  make_context "$RLM_IO/context.txt" 30000
  start_mock "$REPO_ROOT/mock/scripts/restart_1.json" mock-1
  headless "$RUN_DIR/events-1.jsonl" "Run the first half of the restart scenario."; local rc1=$?
  local sid; sid=$(node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").split("\n").find(x=>x.includes("\"type\":\"session\""));console.log(l?JSON.parse(l).sessionId:"")' "$RUN_DIR/events-1.jsonl")
  start_mock "$REPO_ROOT/mock/scripts/restart_2.json" mock-2
  headless "$RUN_DIR/events-2.jsonl" "Continue: second half of the restart scenario." --session-id "$sid"; local rc2=$?
  stop_mock
  $CHECK restart "$RUN_DIR" "$rc1" "$rc2" | tee "$RUN_DIR/checks.txt"; return "${PIPESTATUS[0]}"
}

scenario_longrun() {
  new_run structural-longrun
  write_manifest kind=structural scenario=longrun
  write_rlm_overlay mock mock-sub 10
  make_context "$RLM_IO/context.txt" 10000
  python3 - "$RUN_DIR/longrun.json" <<'EOF'
import json, sys
steps = [{"run_code": {"description": f"step {i}",
                       "code": f"console.log('step {i} ' + 'y'.repeat(9000));\n"}} for i in range(30)]
steps.append({"run_code": {"description": "10 MB print", "code": "console.log('z'.repeat(10_000_000));\n"}})
steps.append({"text": "long run done"})
json.dump({"root": steps, "sub": {"default": {"reply": "unused"}}}, open(sys.argv[1], "w"))
EOF
  start_mock "$RUN_DIR/longrun.json"
  headless "$RUN_DIR/events.jsonl" "Run the long scenario."; local rc=$?
  stop_mock
  $CHECK longrun "$RUN_DIR" "$rc" | tee "$RUN_DIR/checks.txt"; return "${PIPESTATUS[0]}"
}

scenario_scaling() {
  local dirs=() rcs=() n
  for n in 20000 1000000; do
    new_run "structural-scaling-$n"
    write_manifest kind=structural scenario=scaling context_chars=$n
    write_rlm_overlay mock mock-sub 10
    make_context "$RLM_IO/context.txt" "$n"
    start_mock "$REPO_ROOT/mock/scripts/scaling.json"
    headless "$RUN_DIR/events.jsonl" "Run the scaling scenario."; rcs+=($?)
    stop_mock
    dirs+=("$RUN_DIR")
  done
  $CHECK scaling "${dirs[0]}" "${dirs[1]}" "${rcs[0]}" "${rcs[1]}" | tee "${dirs[1]}/checks.txt"; return "${PIPESTATUS[0]}"
}

SCENARIOS=("$@")
[ ${#SCENARIOS[@]} -eq 0 ] && SCENARIOS=(budget restart longrun scaling)
fail=0
for s in "${SCENARIOS[@]}"; do
  echo "== $s"
  "scenario_$s" || fail=1
  echo "   run dir: $RUN_DIR"
done
[ "$fail" = 0 ] && echo "structural: PASS" || { echo "structural: FAIL"; exit 1; }
