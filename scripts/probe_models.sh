#!/usr/bin/env bash
# Ask each candidate Gemini model for a one-word reply through dsh headless.
# Usage: scripts/probe_models.sh [model ...]   (or: make probe MODELS="a b")
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_dsh
load_env
require_key GEMINI_API_KEY

MODELS=("$@")
[ ${#MODELS[@]} -eq 0 ] && MODELS=(gemini-3.1-pro-preview gemini-3.5-flash gemini-3.1-flash gemini-3.1-flash-lite)

new_run probe
write_manifest kind=probe "models=${MODELS[*]}"
RESULTS="$RUN_DIR/results.tsv"
printf 'model\texit\tseconds\toutput\n' > "$RESULTS"

cd "$RUN_WS"
for m in "${MODELS[@]}"; do
  start=$(date +%s%N)
  out=$(RLM_ROOT_MODEL="$m" timeout 120 dsh headless --patch "$OVERLAYS/gemini.yml" "Reply with exactly the word OK." 2>&1)
  rc=$?
  secs=$(( ($(date +%s%N) - start) / 1000000 ))
  one_line=$(printf '%s' "$out" | tr '\n\t' '  ' | cut -c1-200)
  printf '%s\t%s\t%d.%03d\t%s\n' "$m" "$rc" $((secs/1000)) $((secs%1000)) "$one_line" >> "$RESULTS"
  printf '%-26s exit=%-3s %6.1fs  %s\n' "$m" "$rc" "$(echo "$secs/1000" | bc -l)" "$one_line"
done
echo "results: $RESULTS"
