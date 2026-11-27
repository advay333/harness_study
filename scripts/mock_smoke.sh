#!/usr/bin/env bash
# The step 0 PTC smoke test against the local mock model: no key, no cost, deterministic.
# Checks the dsh <-> mock wiring, and that the persistent REPL keeps state between run_code calls.
# Usage: scripts/mock_smoke.sh   (or: make mock-smoke)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_dsh

new_run mock-smoke
write_manifest kind=mock-smoke root_model=mock-root
start_mock "$REPO_ROOT/mock/scripts/ptc_smoke.json"

cd "$RUN_WS"
timeout 120 dsh headless --patch "$OVERLAYS/mock.yml" --patch "$OVERLAYS/ptc.yml" \
  --json "Run the scripted smoke test." > "$RUN_DIR/events.jsonl" 2> "$RUN_DIR/stderr.log"
rc=$?
stop_mock

node - "$RUN_DIR" "$rc" <<'EOF' | tee "$RUN_DIR/checks.txt"
const fs = require('fs');
const [dir, rc] = process.argv.slice(2);
const read = (f) => fs.existsSync(f) ? fs.readFileSync(f, 'utf8').split('\n').filter(Boolean).map(JSON.parse) : [];
const ev = read(`${dir}/events.jsonl`);
// Root agent requests are the ones offering tools; side calls (titles) offer none.
const reqs = read(`${dir}/mock/requests.jsonl`).filter((r) => (r.body.tools || []).length > 0);
const sideCalls = read(`${dir}/mock/requests.jsonl`).length - reqs.length;
const results = ev.filter((e) => e.type === 'tool_result').map((e) => String(e.result));
const final = ev.find((e) => e.type === 'final');
const checks = [
  ['dsh exit 0', rc === '0'],
  ['mock received 3 root requests', reqs.filter((r) => r.model === 'mock-root').length === 3],
  ['root saw only run_code', reqs.every((r) => (r.body.tools || []).map((t) => t.function?.name).join() === 'run_code')],
  ['2 run_code results', results.length === 2],
  ['call 1 printed 2^100', (results[0] || '').includes('1267650600228229401496703205376')],
  ['call 2 printed 42 (REPL kept smokeX)', /(^|\n)42(\n|$)/.test(results[1] || '')],
  ['run completed', final?.reason?.kind === 'completed'],
  ['no side model calls (titles off)', sideCalls === 0],
];
let ok = true;
for (const [name, pass] of checks) { console.log(`${pass ? 'PASS' : 'FAIL'}  ${name}`); ok &&= pass; }
console.log(ok ? 'mock smoke: PASS' : 'mock smoke: FAIL');
process.exitCode = ok ? 0 : 1;
EOF
status=${PIPESTATUS[0]}
[ "$status" = 0 ] || { echo "--- stderr (tail)"; tail -8 "$RUN_DIR/stderr.log"; }
echo "run dir: $RUN_DIR"
exit "$status"
