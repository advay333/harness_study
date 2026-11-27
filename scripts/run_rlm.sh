#!/usr/bin/env bash
# One RLM run on a generated task: gen task -> fill root prompt -> dsh headless (PTC + plugin) -> summary.
# Usage: scripts/run_rlm.sh {needle|dense} CHARS [SEED]
#   (or: make rlm TASK=dense CHARS=300000)
# Environment (defaults in brackets):
#   RLM_BACKEND        gemini | mock                          [gemini]
#   RLM_ROOT_MODEL     root model                              [gemini-3.5-flash]
#   RLM_ROOT_REASONING root reasoning level                    [low]
#   RLM_SUB_MODEL      sub-call model                          [gemini-3.1-flash-lite]
#   RLM_SUB_REASONING  sub-call reasoning level                [minimal]
#   RLM_MAX_SUB_CALLS  llm_query budget per run                [60]
#   RLM_MAX_PARALLEL   overlapping sub-calls per run_code      [4]
#   RLM_MOCK_SCRIPT    mock root script (RLM_BACKEND=mock only)
#   RLM_TIMEOUT_S      whole-run timeout in seconds            [1500]
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_dsh
load_env

USAGE="usage: scripts/run_rlm.sh needle|dense CHARS [SEED]"
KIND="${1:-}"; CHARS="${2:-}"
case "$KIND" in needle|dense) ;; *) die "$USAGE" ;; esac
[[ "$CHARS" =~ ^[0-9]+$ ]] || die "$USAGE"
SEED="${3:-1}"
BACKEND="${RLM_BACKEND:-gemini}"
MAX_SUB_CALLS="${RLM_MAX_SUB_CALLS:-60}"
PARALLEL="${RLM_MAX_PARALLEL:-4}"

case "$BACKEND" in
  gemini)
    require_key GEMINI_API_KEY
    export RLM_ROOT_MODEL="${RLM_ROOT_MODEL:-gemini-3.5-flash}"
    export RLM_ROOT_REASONING="${RLM_ROOT_REASONING:-low}"
    SUB_PROVIDER=google
    SUB_MODEL="${RLM_SUB_MODEL:-gemini-3.1-flash-lite}"
    SUB_REASONING="${RLM_SUB_REASONING:-minimal}"
    MODEL_OVERLAY="$OVERLAYS/gemini.yml"
    ;;
  mock)
    : "${RLM_MOCK_SCRIPT:?RLM_BACKEND=mock needs RLM_MOCK_SCRIPT}"
    export RLM_ROOT_MODEL=mock-root RLM_ROOT_REASONING=
    SUB_PROVIDER=mock; SUB_MODEL=mock-sub; SUB_REASONING=
    MODEL_OVERLAY="$OVERLAYS/mock.yml"
    ;;
  *) die "unknown RLM_BACKEND=$BACKEND" ;;
esac

new_run "rlm-$KIND-$CHARS"
write_manifest kind=rlm task="$KIND" chars="$CHARS" seed="$SEED" backend="$BACKEND" \
  root_model="$RLM_ROOT_MODEL" root_reasoning="${RLM_ROOT_REASONING:-}" \
  sub_model="$SUB_MODEL" sub_reasoning="$SUB_REASONING" max_sub_calls="$MAX_SUB_CALLS" max_parallel="$PARALLEL"
write_rlm_overlay "$SUB_PROVIDER" "$SUB_MODEL" "$MAX_SUB_CALLS" "$SUB_REASONING" "$PARALLEL"

python3 "$REPO_ROOT/tasks/gen_task.py" "$KIND" --chars "$CHARS" --seed "$SEED" --out "$RUN_DIR/task" || die "task generation failed"
cp "$RUN_DIR/task/context.txt" "$RLM_IO/context.txt"
python3 "$REPO_ROOT/prompts/build_prompt.py" "$REPO_ROOT/prompts/root.md" "$RLM_IO/context.txt" \
  "$RUN_DIR/task/question.txt" "$MAX_SUB_CALLS" > "$RUN_DIR/task/prompt.txt"

[ "$BACKEND" = mock ] && start_mock "$RLM_MOCK_SCRIPT"

echo "run dir: $RUN_DIR"
echo "running $KIND ($CHARS chars) with root=$RLM_ROOT_MODEL sub=$SUB_MODEL ..."
start=$(date +%s%N)
(cd "$RUN_WS" && timeout "${RLM_TIMEOUT_S:-1500}" dsh headless \
  --patch "$MODEL_OVERLAY" --patch "$OVERLAYS/ptc.yml" --patch "$RLM_OVERLAY" \
  --json - < "$RUN_DIR/task/prompt.txt" > "$RUN_DIR/events.jsonl" 2> "$RUN_DIR/stderr.log")
rc=$?
wall_ms=$(( ($(date +%s%N) - start) / 1000000 ))
stop_mock

node "$REPO_ROOT/checks/summarize.mjs" "$RUN_DIR" "$rc" "$wall_ms" | tee "$RUN_DIR/summary.txt"
[ "$rc" = 0 ] || { echo "--- stderr (tail)"; tail -8 "$RUN_DIR/stderr.log"; }
