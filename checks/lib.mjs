// Shared readers and reporting for run checks. Node >= 24 (uses zlib zstd).
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

/** Parse a JSONL file; missing file -> []. */
export function jsonl(file) {
  if (!fs.existsSync(file)) return [];
  return fs.readFileSync(file, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
}

/** All session-log events under a DSH_HOME, oldest first (handles .jsonl and .jsonl.zstd). */
export function sessionEvents(home) {
  const out = [];
  const walk = (d) => {
    if (!fs.existsSync(d)) return;
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else if (/^session\.v\d+\.jsonl(\.zstd)?$/.test(e.name)) {
        const raw = fs.readFileSync(p);
        const text = e.name.endsWith('.zstd') ? zlib.zstdDecompressSync(raw).toString('utf8') : raw.toString('utf8');
        for (const l of text.split('\n')) if (l) out.push(JSON.parse(l));
      }
    }
  };
  walk(path.join(home, 'sessions'));
  return out.sort((a, b) => (a.time ?? 0) - (b.time ?? 0) || (a.seq ?? 0) - (b.seq ?? 0));
}

/** Requests the mock recorded, split into root agent requests (offer tools) and sub-calls. */
export function mockRequests(mockDir) {
  const all = jsonl(path.join(mockDir, 'requests.jsonl'));
  return {
    all,
    root: all.filter((r) => r.model === 'mock-root' && (r.body.tools || []).length > 0),
    sub: all.filter((r) => r.model === 'mock-sub'),
  };
}

/** Text results of run_code calls, in order, from `dsh headless --json` events. */
export function toolResults(events) {
  return events.filter((e) => e.type === 'tool_result').map((e) => String(e.result));
}

/** Collects named checks, prints PASS/FAIL lines, sets the exit code. */
export class Report {
  constructor(title) { this.title = title; this.items = []; }
  check(name, pass, detail) { this.items.push({ name, pass: !!pass, detail }); return !!pass; }
  info(name, detail) { this.items.push({ name, pass: null, detail }); }
  done() {
    for (const { name, pass, detail } of this.items) {
      const tag = pass === null ? 'INFO' : pass ? 'PASS' : 'FAIL';
      console.log(`${tag}  ${name}${detail !== undefined ? `  (${detail})` : ''}`);
    }
    const ok = this.items.every((i) => i.pass !== false);
    console.log(`${this.title}: ${ok ? 'PASS' : 'FAIL'}`);
    process.exitCode = ok ? 0 : 1;
    return ok;
  }
}
