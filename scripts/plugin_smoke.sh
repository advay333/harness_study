#!/usr/bin/env bash
# RLM plugin smoke test on the local mock model ($0, deterministic).
# The scripted root loads the context, runs 8 parallel llm_query calls, survives an injected 503,
# reuses unprinted answers, and submits a 1M-char answer through rlm_final({path}).
# Usage: scripts/plugin_smoke.sh   (or: make plugin-smoke)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_dsh

new_run plugin-smoke
write_manifest kind=plugin-smoke root_model=mock-root sub_model=mock-sub
write_rlm_overlay mock mock-sub 50

# 200,000-char context with a canary at 80%: it must never reach a root request.
python3 - "$RLM_IO/context.txt" <<'EOF'
import random, sys
random.seed(7)
words = ["alpha", "beta", "gamma", "delta", "omega", "record", "value", "note"]
text = " ".join(random.choice(words) for _ in range(40000))[:200000]
pos = int(len(text) * 0.8)
text = text[:pos] + " CTXCANARY-7f3a " + text[pos:]
open(sys.argv[1], "w").write(text[:200000])
EOF

start_mock "$REPO_ROOT/mock/scripts/plugin_smoke.json"
cd "$RUN_WS"
timeout 180 dsh headless --patch "$OVERLAYS/mock.yml" --patch "$OVERLAYS/ptc.yml" --patch "$RLM_OVERLAY" \
  --json "Run the scripted RLM plugin smoke test." > "$RUN_DIR/events.jsonl" 2> "$RUN_DIR/stderr.log"
rc=$?
stop_mock

node - "$RUN_DIR" "$RLM_IO" "$rc" <<'EOF' | tee "$RUN_DIR/checks.txt"
const fs = require('fs');
const crypto = require('crypto');
const [dir, io, rc] = process.argv.slice(2);
const lines = (f) => fs.existsSync(f) ? fs.readFileSync(f, 'utf8').split('\n').filter(Boolean).map(JSON.parse) : [];
const ev = lines(`${dir}/events.jsonl`);
const reqs = lines(`${dir}/mock/requests.jsonl`);
const resps = lines(`${dir}/mock/responses.jsonl`);
const root = reqs.filter((r) => r.model === 'mock-root' && (r.body.tools || []).length > 0);
const sub = reqs.filter((r) => r.model === 'mock-sub');
const results = ev.filter((e) => e.type === 'tool_result').map((e) => String(e.result));
const usage = lines(`${io}/subcalls.jsonl`);
const sys0 = JSON.stringify(root[0]?.body.messages?.[0] ?? '');
const rootText = root.map((r) => JSON.stringify(r.body)).join('\n');
const slowSub = resps.filter((r) => r.model === 'mock-sub' && /SUBCANARY/.test(r.text || ''));
const span = slowSub.length ? Math.max(...slowSub.map((r) => r.t_end)) - Math.min(...slowSub.map((r) => r.t_start)) : NaN;
const answer = fs.existsSync(`${io}/answer.txt`) ? fs.readFileSync(`${io}/answer.txt`) : Buffer.alloc(0);
const replSha = (results[4] || '').match(/repl_sha ([0-9a-f]{64})/)?.[1];
const ansSha = crypto.createHash('sha256').update(answer).digest('hex');
const flaky = usage.find((u) => u.answer_chars === 'recovered'.length && u.attempts === 2);
const checks = [
  ['dsh exit 0', rc === '0'],
  ['S1 root tools = run_code only', root.every((r) => r.body.tools.map((t) => t.function?.name).join() === 'run_code')],
  ['S1 SDK lists llm_query, rlm_context, rlm_final', ['llm_query', 'rlm_context', 'rlm_final'].every((n) => sys0.includes(n))],
  ['S1 SDK has no subagent tool', !/tools\.subagent|"subagent"/.test(sys0)],
  ['context loaded in REPL (200000 chars)', /chars 200000/.test(results[0] || '')],
  ['S2 context canary never sent to root', !rootText.includes('CTXCANARY-7f3a')],
  ['S2 context canary did reach the REPL side (sub prompts or file)', fs.readFileSync(`${io}/context.txt`, 'utf8').includes('CTXCANARY-7f3a')],
  // Real answers are SUBCANARY-<digit>; the root's own code mentions the template `SUBCANARY-${i}`.
  ['S3 sub answers never sent to root', !/SUBCANARY-\d/.test(rootText)],
  ['S3 stored answers reused in a later call', /answers ok true/.test(results[3] || '')],
  ['S4 8 sub-calls reached the mock', sub.filter((r) => /SLOW \d/.test(JSON.stringify(r.body))).length === 8],
  [`S4 8 x 1 s sub-calls overlapped (span ${span.toFixed(2)} s < 3 s)`, span < 3],
  ['S7 injected 503 retried, then succeeded (attempts=2)', !!flaky && /flaky -> recovered/.test(results[2] || '')],
  ['usage log: one line per sub-call (9)', usage.length === 9],
  ['S6 answer.txt is 1,000,001 bytes', answer.length === 1_000_001],
  ['S6 answer sha256 matches the REPL value', replSha === ansSha],
  [`rlm_final ended the turn (root requests: ${root.length}, expect 5)`, root.length === 5],
];
let ok = true;
for (const [name, pass] of checks) { console.log(`${pass ? 'PASS' : 'FAIL'}  ${name}`); ok &&= pass; }
console.log(ok ? 'plugin smoke: PASS' : 'plugin smoke: FAIL');
process.exitCode = ok ? 0 : 1;
EOF
status=${PIPESTATUS[0]}
[ "$status" = 0 ] || { echo "--- stderr (tail)"; tail -8 "$RUN_DIR/stderr.log"; }
echo "run dir: $RUN_DIR"
exit "$status"
