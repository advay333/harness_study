// Checks for the structural scenarios run by scripts/structural.sh. One scenario per invocation:
//   node checks/structural.mjs budget  <run_dir> <dsh_exit>
//   node checks/structural.mjs restart <run_dir> <exit1> <exit2>
//   node checks/structural.mjs longrun <run_dir> <dsh_exit>
//   node checks/structural.mjs scaling <small_run_dir> <large_run_dir> <exit_small> <exit_large>
import fs from 'node:fs';
import path from 'node:path';
import { Report, jsonl, mockRequests, sessionEvents, toolResults } from './lib.mjs';

const [scenario, ...args] = process.argv.slice(2);
const final = (events) => events.find((e) => e.type === 'final');

function budget([dir, rc]) {
  const r = new Report('S7 budget');
  const ev = jsonl(path.join(dir, 'events.jsonl'));
  const res = toolResults(ev)[0] || '';
  const usage = jsonl(path.join(dir, 'ws/.rlm/subcalls.jsonl'));
  const { sub } = mockRequests(path.join(dir, 'mock'));
  r.check('dsh exit 0', rc === '0');
  r.check('5 sub-calls fulfilled, 15 rejected', /fulfilled 5 rejected 15/.test(res), res.split('\n').find((l) => l.startsWith('fulfilled')));
  r.check('rejection says the budget is exhausted', /budget exhausted/.test(res));
  r.check('mock received exactly 5 sub-calls', sub.length === 5, sub.length);
  r.check('usage log: 5 calls + 15 budget rejections',
    usage.filter((u) => u.finish === 'stop').length === 5 && usage.filter((u) => u.rejected === 'budget').length === 15);
  r.check('run still completed (rlm_final after rejections)', final(ev)?.reason?.kind === 'completed');
  r.check('answer recorded', fs.readFileSync(path.join(dir, 'ws/.rlm/answer.txt'), 'utf8') === 'fulfilled=5');
  return r.done();
}

function restart([dir, rc1, rc2]) {
  const r = new Report('S5 persistence + restart');
  const ev1 = jsonl(path.join(dir, 'events-1.jsonl'));
  const ev2 = jsonl(path.join(dir, 'events-2.jsonl'));
  const [a, b] = toolResults(ev1);
  const c = toolResults(ev2)[0] || '';
  r.check('run 1 exit 0, run 2 exit 0', rc1 === '0' && rc2 === '0');
  r.check('run 1: state defined', /defined kept-123 42 \d+/.test(a || ''));
  r.check('run 1: function reused in a later run_code', /later 100 kept-123/.test(b || ''));
  r.check('run 2 resumed the same session',
    ev1.find((e) => e.type === 'session')?.sessionId === ev2.find((e) => e.type === 'session')?.sessionId);
  r.check('run 2: old REPL state is gone (ReferenceError), not silently stale', /lost ReferenceError/.test(c));
  r.check('run 2: context re-acquired with rlm_context', /reloaded \d+/.test(c));
  const root2 = mockRequests(path.join(dir, 'mock-2')).root;
  r.check('run 2 root history includes run 1 (resumed conversation)', JSON.stringify(root2[0]?.body ?? '').includes('first run done'));
  return r.done();
}

function longrun([dir, rc]) {
  const r = new Report('S9 long run, no history cutting');
  const ev = jsonl(path.join(dir, 'events.jsonl'));
  const { root } = mockRequests(path.join(dir, 'mock'));
  const session = sessionEvents(path.join(dir, 'home'));
  const last = JSON.stringify(root.at(-1)?.body ?? '');
  const compaction = session.filter((e) => String(e.type).startsWith('compaction/'));
  r.check('dsh exit 0', rc === '0');
  r.check('32 root requests (30 steps + big print + final)', root.length === 32, root.length);
  r.check('no compaction/* events in the session log', compaction.length === 0, compaction.map((e) => e.type).join() || 'none');
  const full = Array.from({ length: 30 }, (_, i) => new RegExp(`step ${i} y{9000}`).test(last)).filter(Boolean).length;
  r.check('last root request still holds all 30 outputs of 9,000 chars in full (pruner off)', full === 30, `${full}/30`);
  const zRun = (last.match(/z+/g) || []).reduce((m, s) => Math.max(m, s.length), 0);
  r.check('10 MB print is bounded before it reaches the root', zRun < 200_000, `longest z run ${zRun}`);
  r.info('last root request size (chars)', last.length);
  r.check('run completed', final(ev)?.reason?.kind === 'completed');
  return r.done();
}

function scaling([small, large, rcS, rcL]) {
  const r = new Report('S2 root context independent of |P|');
  const a = mockRequests(path.join(small, 'mock')).root;
  const b = mockRequests(path.join(large, 'mock')).root;
  const sizes = (rs) => rs.map((x) => JSON.stringify(x.body.messages).length);
  const sa = sizes(a), sb = sizes(b);
  const ctxS = fs.statSync(path.join(small, 'ws/.rlm/context.txt')).size;
  const ctxL = fs.statSync(path.join(large, 'ws/.rlm/context.txt')).size;
  r.check('both runs exit 0', rcS === '0' && rcL === '0');
  r.check('same number of root requests', sa.length === sb.length && sa.length > 0, `${sa.length} vs ${sb.length}`);
  const worst = sa.reduce((m, s, i) => Math.max(m, Math.abs((sb[i] ?? 0) - s) / s), 0);
  r.info('context sizes (chars)', `${ctxS} vs ${ctxL}`);
  r.info('root request sizes (chars)', `${sa.join('/')} vs ${sb.join('/')}`);
  r.check('root request size within 1% while context grows 50x', worst < 0.01, `worst diff ${(worst * 100).toFixed(3)}%`);
  r.check('large-context canary never sent to root', !b.some((x) => JSON.stringify(x.body).includes('CTXCANARY-')));
  // dsh logs a copy of every nested tool result; check how much of the 1M context lands in the session log.
  const disp = sessionEvents(path.join(large, 'home')).filter((e) => e.type === 'tool/ptc-dispatch' && e.data?.name === 'rlm_context');
  const logged = disp.reduce((m, e) => Math.max(m, JSON.stringify(e.data?.content ?? '').length), 0);
  r.info('largest rlm_context copy in the session log (chars)', logged);
  return r.done();
}

const fns = { budget, restart, longrun, scaling };
if (!fns[scenario]) { console.error(`unknown scenario: ${scenario}`); process.exit(2); }
fns[scenario](args);
