#!/usr/bin/env bash
# The run_rlm.sh pipeline (task generator, prompt, run, summary) on the mock model: $0, deterministic.
# Usage: scripts/pipeline_mock.sh   (or: make pipeline-mock)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
export RLM_BACKEND=mock
fail=0
for kind in needle dense; do
  echo "== $kind"
  out=$(RLM_MOCK_SCRIPT="$REPO_ROOT/mock/scripts/rlm_$kind.json" bash "$REPO_ROOT/scripts/run_rlm.sh" "$kind" 100000 2>&1)
  dir=$(printf '%s\n' "$out" | sed -n 's/^run dir: //p' | head -1)
  node - "$dir/summary.json" "$kind" <<'EOF' || fail=1
const s = JSON.parse(require('fs').readFileSync(process.argv[2], 'utf8'));
const kind = process.argv[3];
const checks = [
  ['exit 0 and finished via rlm_final', s.exit === 0 && s.finished === 'completed' && s.used_rlm_final],
  ['root never saw the context canary', s.root_saw.context_canary_visible === false],
  ['no compaction', s.root_saw.compaction_events === 0],
  kind === 'needle' ? ['needle answer correct', s.score.correct === true]
                    : ['dense: sub-calls made and logged with usage', s.sub.calls > 0 && s.sub.input_tokens > 0],
];
let ok = true;
for (const [n, p] of checks) { console.log(`${p ? 'PASS' : 'FAIL'}  ${n}`); ok &&= p; }
process.exitCode = ok ? 0 : 1;
EOF
  echo "   run dir: $dir"
done
[ "$fail" = 0 ] && echo "pipeline mock: PASS" || { echo "pipeline mock: FAIL"; exit 1; }
