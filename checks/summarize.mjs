// Summarize one scripts/run_rlm.sh run: score, root vs sub-call tokens, timing, what the root saw.
// Usage: node checks/summarize.mjs RUN_DIR DSH_EXIT WALL_MS   -> prints a table, writes summary.json
import fs from 'node:fs';
import path from 'node:path';
import { jsonl, sessionEvents } from './lib.mjs';

const [dir, rc, wallMs] = process.argv.slice(2);
const read = (p) => (fs.existsSync(p) ? fs.readFileSync(p, 'utf8') : undefined);
const truth = JSON.parse(read(path.join(dir, 'task/truth.json')) ?? '{}');
const manifest = JSON.parse(read(path.join(dir, 'manifest.json')) ?? '{}');
const ev = jsonl(path.join(dir, 'events.jsonl'));
const io = path.join(dir, 'ws/.rlm');
const sub = jsonl(path.join(io, 'subcalls.jsonl'));
const answerRaw = read(path.join(io, 'answer.txt'));
const finalEv = ev.find((e) => e.type === 'final');

// Score
const answer = (answerRaw ?? '').trim();
let score;
if (truth.kind === 'needle') {
  score = { correct: answer === truth.answer || answer.includes(truth.answer) && answer.length <= truth.answer.length + 20 };
} else if (truth.kind === 'dense') {
  const got = Number((answer.match(/-?\d+/) || [])[0]);
  const want = Number(truth.answer);
  score = { got: Number.isFinite(got) ? got : null, want, abs_error: Number.isFinite(got) ? Math.abs(got - want) : null,
            rel_error: Number.isFinite(got) ? +(Math.abs(got - want) / want).toFixed(4) : null, correct: got === want };
}

// Root model: one step_end per root request.
const steps = ev.filter((e) => e.type === 'status' && e.phase === 'step_end' && e.usage);
const sum = (xs, k) => xs.reduce((s, x) => s + (Number(x?.[k]) || 0), 0);
const rootUsage = steps.map((s) => s.usage);
const root = {
  requests: steps.length,
  input_tokens: sum(rootUsage, 'inputTokens'),
  output_tokens: sum(rootUsage, 'outputTokens'),
  max_input_tokens: Math.max(0, ...rootUsage.map((u) => u.inputTokens || 0)),
  first_input_tokens: rootUsage[0]?.inputTokens ?? null,
  usage_fields: [...new Set(rootUsage.flatMap((u) => Object.keys(u)))],
  run_code_calls: ev.filter((e) => e.type === 'tool_call' && e.tool === 'run_code').length,
};

// Sub-calls (plugin sidecar).
const done = sub.filter((s) => s.usage || s.finish === 'stop' || s.finish === 'max-tokens');
const subs = {
  calls: done.length,
  failed: sub.filter((s) => s.finish === 'error' || s.finish === 'aborted').length,
  budget_rejected: sub.filter((s) => s.rejected === 'budget').length,
  retries: sum(sub.map((s) => ({ r: Math.max(0, (s.attempts || 1) - 1) })), 'r'),
  input_tokens: sum(done.map((s) => s.usage), 'inputTokens'),
  output_tokens: sum(done.map((s) => s.usage), 'outputTokens'),
  prompt_chars: sum(done, 'prompt_chars'),
  max_prompt_chars: Math.max(0, ...done.map((s) => s.prompt_chars || 0)),
  truncated: sub.filter((s) => s.finish === 'max-tokens').length,
};
if (sub.length) {
  const t0 = Math.min(...sub.map((s) => s.t_start || Infinity));
  const t1 = Math.max(...sub.map((s) => s.t_end || 0));
  subs.span_s = +((t1 - t0) / 1000).toFixed(1);
  subs.summed_s = +(sum(sub.map((s) => ({ d: (s.t_end || 0) - (s.t_start || 0) })), 'd') / 1000).toFixed(1);
}

// What the root saw (conversation events in the session log).
const session = sessionEvents(path.join(dir, 'home'));
const msgText = (e) => JSON.stringify(e.data?.message?.content ?? '');
const rootVisible = session.filter((e) => ['tool/result', 'assistant/message', 'user/message', 'system/message'].includes(e.type));
const visibleText = rootVisible.map(msgText).join('\n');
const toolResults = session.filter((e) => e.type === 'tool/result').map(msgText);
const subAnswers = session.filter((e) => e.type === 'tool/ptc-dispatch' && e.data?.name === 'llm_query' && !e.data?.isError)
  .map((e) => (e.data?.content || []).map((c) => c.text || '').join(''))
  .filter((t) => t.length >= 40);
const printedSub = subAnswers.filter((t) => visibleText.includes(JSON.stringify(t.slice(0, 80)).slice(1, -1))).length;
const seen = {
  context_canary_visible: truth.canary ? visibleText.includes(truth.canary) : null,
  largest_tool_result_chars: Math.max(0, ...toolResults.map((t) => t.length)),
  root_history_chars: visibleText.length,
  sub_answers_printed: `${printedSub}/${subAnswers.length}`,
  compaction_events: session.filter((e) => String(e.type).startsWith('compaction/')).length,
};

const summary = {
  run: path.basename(dir), task: truth.kind, context_chars: truth.context_chars, exit: Number(rc),
  finished: finalEv?.reason?.kind ?? null, used_rlm_final: answerRaw !== undefined,
  wall_s: +(Number(wallMs) / 1000).toFixed(1),
  models: { root: manifest.root_model, root_reasoning: manifest.root_reasoning, sub: manifest.sub_model, sub_reasoning: manifest.sub_reasoning },
  answer: answer.slice(0, 200), truth: truth.answer, score, root, sub: subs, root_saw: seen,
};
fs.writeFileSync(path.join(dir, 'summary.json'), JSON.stringify(summary, null, 2) + '\n');

const line = (k, v) => console.log(`${k.padEnd(28)} ${typeof v === 'object' ? JSON.stringify(v) : v}`);
console.log(`== ${summary.run}`);
line('exit / finished / rlm_final', `${summary.exit} / ${summary.finished} / ${summary.used_rlm_final}`);
line('answer (truth)', `${summary.answer || '(none)'}  (${truth.answer})`);
line('score', score);
line('wall time (s)', summary.wall_s);
line('root requests / run_code', `${root.requests} / ${root.run_code_calls}`);
line('root tokens in / out', `${root.input_tokens} / ${root.output_tokens}  (first ${root.first_input_tokens}, max ${root.max_input_tokens})`);
line('sub-calls ok / failed / budget', `${subs.calls} / ${subs.failed} / ${subs.budget_rejected}  (retries ${subs.retries})`);
line('sub tokens in / out', `${subs.input_tokens} / ${subs.output_tokens}  (prompt chars ${subs.prompt_chars}, max ${subs.max_prompt_chars})`);
if (subs.span_s !== undefined) line('sub-call time span / summed', `${subs.span_s} s / ${subs.summed_s} s`);
line('root saw context canary', seen.context_canary_visible);
line('largest tool result (chars)', seen.largest_tool_result_chars);
line('sub answers printed to root', seen.sub_answers_printed);
line('compaction events', seen.compaction_events);
console.log(`summary: ${path.join(dir, 'summary.json')}`);
