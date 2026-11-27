# RLM inside dsh: implementation plan (rc2, Gemini, WSL)

Nov 27, 2026 · builds on `rlm-notes.md` §7–§9, corrected against the installed dsh **0.2.2-rc.2**

## Goal

Build a depth-1 Recursive Language Model (Algorithm 1 of Zhang et al.) as one dsh plugin, and show with cheap checks that it really is Algorithm 1:

1. The long prompt lives in a REPL variable and never enters the root model's context.
2. Sub-call answers return to the REPL, not to the root's history.
3. Sub-calls run in parallel from code.
4. The answer can be longer than the window (written to a file).

Out of scope today: the verified-sub-call experiment (notes §6), the Tier 1 comparison against `rlms` (§8.2), and `rlm_query` at depth 2 (stretch only).

## Can the current setup be used? Yes, with five corrections to the notes

Checked on the machine (WSL Ubuntu 24.04, `dsh` 0.2.2-rc.2 from npm, Node 24.22.3):

| Notes assume | rc2 reality (verified) | Consequence |
| --- | --- | --- |
| Source checkout + `pnpm dsh` needed for plugins | npm `dsh` loads a local `.ts` plugin via `--patch` once `node_modules/@deepseek-ai` beside it symlinks to the install. Tested from `~/hk` and from this repo on `/mnt/c` | **No source checkout.** One symlink, same package instances as the host |
| Persistent REPL is the default | Default `executionMode` is `per-call`; `persistent-in-memory` must be set on `ptc-runtime` | Set it in the overlay |
| `ptcRuntime.registerEnvironmentInitializer` loads `context` | Does not exist in rc2 | Load `context` through a host tool (below) |
| Only `compaction-basic` cuts root history | Headless also mounts `tool-result-pruner` (8,192 chars) and `image-offload` | Disable all three |
| `ctx.llm.stream()` failures throw | Failures arrive as a terminal `finish` chunk with `kind: error` (e.g. Gemini 503), never a throw | `llm_query` must inspect the finish reason and throw or retry, or a 503 becomes an empty answer |

Also confirmed present: `dsh-tool-executor-ptc` (`maxParallelSubCalls` default 10), `dsh-ptc-runtime-node` (`maxMessageBytes` 128 MiB, `maxOutputBytes` 64 MiB), `ctx.llm.stream(GenerateOptions)` with `purpose` and `LlmRequestPurposeMap`, `BlockAssembler` exported from `@deepseek-ai/dsh-llm`, `defineTool` and `isConcurrencySafe` in `@deepseek-ai/dsh-tools`, event types `tool/ptc-dispatch-start`, `tool/ptc-dispatch`, `compaction/*`, and `dsh headless --json`.

Useful rc2 fact: spill policy says "text-only nested results are bounded only in their log copies". A large tool result returned **into the program** reaches the REPL in full, while the session log stores a bounded copy. Root-visible `run_code` output is bounded by `spill-policy` (12,500 tokens).

**Unverified, checked in step 0:** the PTC sandbox. WSL has no `bwrap`, so `sandbox-local` must fall back to Landlock (kernel 6.6.87). If PTC reports `SANDBOX_UNAVAILABLE`, run `sudo apt install bubblewrap`.

## Architecture

```
dsh headless (root model, PTC mode: only run_code visible)
  └─ run_code → persistent Node REPL (one per agent)
       ├─ context = await tools.rlm_context()          ← host reads .rlm/context.txt
       ├─ await Promise.all(chunks.map(c => tools.llm_query({prompt})))  ← ctx.llm.stream(sub model)
       └─ await tools.rlm_final({ text } | { path })   ← host writes .rlm/answer.txt
```

In PTC mode the root model sees one tool (`run_code`) plus a generated TypeScript SDK. `llm_query`, `rlm_context` and `rlm_final` are SDK bindings callable only from code, which is what makes recursion programmatic (notes §1.1, design choice 3).

## Repo layout

See the README for the current layout. Planned additions are marked *(planned)*:

```
config/overlays/         gemini.yml, ptc.yml, rlm.yml (planned: inserts the plugin)
plugin/src/rlm.ts        (planned) the plugin: llm_query, rlm_context, rlm_final
scripts/run_rlm.*        (planned) one run: workspace + context.txt + prompt + overlays → dsh headless --json → results
prompts/root.md          (planned) TypeScript translation of the paper's Appendix C prompt
mock/                    (planned) OpenAI-compatible scriptable mock for $0 structural tests
tasks/                   (planned) synthetic generators (needle, dense count) with ground truth
checks/                  (planned) S1–S9 log parsers; read session .jsonl(.zstd) + sidecar
```

Every run gets a fresh `DSH_HOME` under `var/runs/<run>/home` with the privacy patch from `config/dsh-home/`, never `~/.dsh`. The Gemini key comes from `GEMINI_API_KEY` in the repo's gitignored `.env`; scripts export it and the overlay references it with `apiKeyEnv`, so no key is written into any dsh config.

## The plugin (`plugin/src/rlm.ts`, ~200 lines)

Config: `subProvider`, `subModel`, `subReasoning`, `maxSubCalls`, `maxRetries`, `contextPath`, `answerPath`, `usageLogPath`.

**`llm_query({ prompt })`**, based on the notes' sketch, with these changes:
- `isConcurrencySafe: () => true`, so `Promise.all` overlaps up to `maxParallelSubCalls`.
- Inspect the terminal `finish` chunk. On `kind: error`, retry with exponential backoff on 429/503 up to `maxRetries`, then throw a `ToolCallError`-style failure the code can `try/catch`.
- Set `reasoningEffort` explicitly; Gemini rejects "thinking off" on some models.
- Append one JSON line per call to `usageLogPath`: id, start and end ms, prompt chars, `usage` from the stream, attempts, error. Nothing else records sub-call tokens per call, and the notes flag the root vs. sub split as the first thing to log.
- Budget guard: count calls per run (one dsh process = one run), error past `maxSubCalls`.

**`rlm_context({ offset?, length? })`** returns the context file (or a slice) as a string into the program. Safe through the 128 MiB message cap for multi-MB contexts. Because nested results are bounded only in their log copies, the session log doesn't fill with the full text. Survives REPL restarts: the code just calls it again.
- Fallback if the binding path misbehaves: the prompt tells the model to `await import('node:fs/promises')` and read the path itself. This needs the sandbox to allow workspace reads.

**`rlm_final({ text?, path? })`** writes the final answer to `answerPath`, or copies and validates a workspace file for long outputs (FINAL_VAR). It returns `{bytes, sha256}`. The prompt tells the root to stop after calling it.

**Overlay** (`config/overlays/rlm.yml`, with per-run paths filled in by the run script):

```yaml
- id: tool-executor-native
  disabled: true
- id: tool-executor-ptc
  disabled: false
- id: ptc-runtime
  config:
    executionMode: persistent-in-memory
- id: compaction-basic
  disabled: true
- id: tool-result-pruner
  disabled: true
- id: image-offload
  disabled: true
- id: tool-subagent            # root must not delegate around llm_query
  disabled: true
- id: tool-subagent-fork
  disabled: true
- id: llm-pi-ai
  config:
    providers:
      google:
        apiKeyEnv: GEMINI_API_KEY
- insert:
    - id: rlm
      name: '<repo>/plugin/src/rlm.ts'
      config: { subProvider: google, subModel: <probe>, maxSubCalls: 200, maxRetries: 4,
                contextPath: '<ws>/.rlm/context.txt', answerPath: '<ws>/.rlm/answer.txt',
                usageLogPath: '<ws>/.rlm/subcalls.jsonl' }
```

The root model and reasoning level are selected through `agent-default-model` in the same overlay. Confirm whether disabling `tool-subagent` also removes the `subagent` SDK binding inside PTC (S1 checks this).

**Prompt.** The run script puts the root instructions plus metadata into the task text: context length, first 500 characters, how to use the three bindings, and to batch about 100–200K characters per `llm_query` via `Promise.all`. That's a TypeScript translation of the paper's Appendix C, keeping its batching warning.

## Models

Choose by a live probe in step 0. In your web test session, `gemini-3.5-flash` returned 503 on all 6 attempts, `gemini-2.5-pro` returned 404 for new users, and only `gemini-3.1-flash-lite` answered. Candidates:
- **Root:** the strongest Gemini that responds with tool calls (e.g. `gemini-3.1-pro-preview`, which the 404 message recommended). The paper says the root needs to be a strong coder.
- **Sub:** `gemini-3.1-flash-lite`, cheap and confirmed working.

Record exact model IDs, reasoning levels and the date in the results.

## Step 0 results (2026-11-27)

**Probe** (`make probe`):

| Model | Result |
| --- | --- |
| `gemini-3.5-flash` | OK, 6.6 s |
| `gemini-3.1-flash-lite` | OK |
| `gemini-3.1-pro-preview` | 429 quota: not available on the current key |
| `gemini-3.1-flash` | Not in dsh's Google catalog |

Working choice: root `gemini-3.5-flash` (reasoning `low`), sub `gemini-3.1-flash-lite`. `gemini-3.5-flash` returned 503s on 26 Nov, so `llm_query` retries matter.

**PTC smoke test** (`make smoke MODEL=gemini-3.5-flash`): passed.
- Two separate `run_code` calls. The second printed `42` from `smokeX` set in the first, so the persistent REPL keeps state across calls.
- **Sandbox:** Landlock, no bubblewrap needed. It reports "partial enforcement (older Landlock ABI)" in every result. That's acceptable for local runs, but the rule is "disposable workspace only".
- **Root prefix in PTC mode:** about 7.8K input tokens on the first request (system prompt plus `run_code` schema and SDK text). For reference only, since it's a different profile: a one-word web-UI chat with native tools was 9.3K.
- **Noise:** each `run_code` result ends with "File sandbox enforcement is partial on this host." The model sees it, and it's a few tokens per call.

## Steps

**0. Setup and checks (1 h)**
1. `make setup`: prerequisite checks, plugin import symlink, `.env` from `.env.example`. You add `GEMINI_API_KEY`.
2. Model probe: a one-line `dsh headless` per candidate. Keep the ones that answer.
3. **PTC smoke test:** overlay without the plugin, asking "compute 2**100 with run_code, then define `x=5`; in a second run_code print x". This settles the sandbox (Landlock vs. `apt install bubblewrap`) and the persistent REPL in one go. Fix before going on.

**1. Mock model (1 h)**, which keeps structural tests at $0 and deterministic. `mock_llm.py` is an OpenAI-completions server with a script per test (emit this `run_code`, then that, with stalls), registered as a custom pi-ai provider with `api: openai-completions` and a localhost `baseURL`. It serves both root and sub calls and records every request body, which is the ground truth for "what did the root see".
   - **Done (2026-11-27):**
     - Built: `mock/mock_llm.py` with a scripted root and rule-based sub replies (templates, `delay_s`, `fail_first`), plus `config/overlays/mock.yml` and `make test`.
     - `make mock-smoke` passes: 3 root requests, `run_code` the only tool, the REPL keeps state.
     - **Found:** dsh's `session-title-llm` sends an extra tool-less request to the default model every session. That consumed a mock script step, and on Gemini it costs money. It's now disabled in `ptc.yml`, and the mock answers any tool-less request without advancing the script.
     - **Wire format seen:** pi-ai sends `stream: true` with `stream_options`, `store` and `max_completion_tokens` to `openai-completions` routes.

**2. Plugin (2–3 h)**: `llm_query`, `rlm_context`, `rlm_final`, the usage sidecar, retry and budget. Unit-check each binding on the mock first.
   - **Done (2026-11-27):**
     - Built: `plugin/src/rlm.ts`, `write_rlm_overlay` in `scripts/lib.sh`, and `make plugin-smoke` (part of `make test`).
     - **Passes on the mock:**
       - S1: the root sees `run_code` only; the SDK lists the three tools and no subagent tool.
       - S2: a canary at 80% of a 200K-char context never reaches a root request.
       - S3: sub-call answers never reach the root, yet are reused in a later `run_code`.
       - S4: 8 × 1 s sub-calls finish in about 1.35 s.
       - S6: a 1,000,001-byte answer via `rlm_final({path})` matches its REPL SHA-256.
       - S7 (retry half): an injected 503 is retried and succeeds on attempt 2.
     - **`rlm_final` ends the turn:** with `exec.concludeTurn()`, the run completes with no further root request. That's a native `FINAL`, so the prompt doesn't need to rely on the model stopping by itself.
     - **Not yet tested:** the budget half of S7 (`RLM_BUDGET`), and S5/S9. These go to step 3.
     - **Test-writing note:** canary checks must match real values (`SUBCANARY-\d`), because the root's own code is in its history and may mention the template.

**3. Structural checks on the mock (1.5 h)**: S1–S7 below. These are the defining tests and cost nothing.
   - **Done (2026-11-27):** `make structural` (part of `make test`), with checks in `checks/structural.mjs` and shared readers in `checks/lib.mjs`. All four scenarios pass:
     - **Budget (S7):** 20 requested with `maxSubCalls: 5` → 5 fulfilled, 15 rejected with `RLM_BUDGET`. The mock saw exactly 5 calls, and `rlm_final` still completed the run.
     - **Restart (S5, I4):**
       - Within a process, functions and variables persist across `run_code` calls.
       - After a restart (`--session-id` resume in a new `dsh` process), old variables raise `ReferenceError` instead of going silently stale, and `rlm_context()` re-acquires the context. The resumed root still sees run 1's conversation.
       - So persistence holds within a run but not across processes, which is what the prompt must tell the model.
     - **Long run (S9):** 30 steps of 9,000-char outputs.
       - No `compaction/*` events, and all 30 outputs are still in full in the last root request, so the 8,192-char pruner is really off. That's 360K chars of history: growth without cutting is the cost we chose.
       - A 10 MB print reaches the root as about 25K chars (spill policy).
     - **Scaling (S2):** with the context grown 50× (20K → 1M chars), root request size changed by 0.015% (the run path's length differs).
     - **Session-log copies are capped:** dsh's log copy of a nested `rlm_context` result is at most about 50K chars, so 1M-char contexts don't bloat session logs.

**4. Real-model sanity (1.5 h)**: rerun S2 and S3 on Gemini, then the S8 end-to-end task. Mostly prompt tuning.
   - **Tooling ready (2026-11-27):**
     - `make rlm` runs `scripts/run_rlm.sh`, which generates a task (`tasks/gen_task.py`), fills `prompts/root.md`, runs dsh, and summarizes the run (`checks/summarize.mjs` → `summary.json`). `make s2` and `make s8` are presets.
     - The whole pipeline passes on the mock (`make pipeline-mock`).
     - **Defaults:**
       - Root `gemini-3.5-flash` (`low`); sub-calls `gemini-3.1-flash-lite` (`minimal`; Gemini's levels in dsh are minimal, low, medium, high).
       - 60 sub-calls per run, 4 in parallel, for free-tier rate limits.
       - `run_code` deadline raised from 120 s to 600 s in `ptc.yml`.
     - **Tasks:**
       - `needle`: one `access_code` in N chars of records. Code alone can solve it, so it tests constant work and S2.
       - `dense`: about 35% of customer notes are complaints, judged from phrasing, including sarcasm and resolved problems.
       - Both carry a `CTXCANARY` marker at 30%. Whether the root saw it is reported, not enforced.
     - **Caveat:** dense notes come from 40 sentence templates, so a root that dedupes sentences can classify about 40 unique strings instead of every note. That's a legitimate code shortcut; the summary will show it as very few sub-calls.
     - **The summary reports:** score; root vs. sub-call tokens; wall time; sub-call span vs. summed time; whether the root saw the canary; the largest tool result; how many sub answers the root printed; compaction events.

**5. Record (0.5 h)**: dsh commit `ddac967`, model IDs, S2 token counts, sub-call stats; a short results section appended here.

## Sanity checks

S2 and S3 inspect only **what the root model was sent**. That means the mock's recorded request bodies, or on Gemini the conversation events (`user/message`, `system/message`, `assistant/message`, `tool/result` for `run_code`) plus root `usage.inputTokens`. They don't grep the whole session log, because nested dispatch events legitimately carry chunk text.

| # | Check | Pass if |
| --- | --- | --- |
| S1 | Wiring | Root request has `run_code` only; SDK block lists `llm_query`, `rlm_context`, `rlm_final` and no `subagent` |
| S2 | **Prompt out of root context** | Canary at 80% of `context.txt` absent from every root request; root input tokens within ±10% between 20K and 1M chars |
| S3 | **Sub-call answers stay in REPL** | Sub-answer canary stored unprinted, used in a later `run_code`; absent from root requests |
| S4 | Parallel sub-calls | 8 calls with a 1 s mock stall finish in about 1–2 s; all `tool/ptc-dispatch-start` precede the first settle |
| S5 | REPL persistence | Function defined in turn 1 works in turn 3 without redefinition |
| S6 | Long output | 1M-char answer via `rlm_final({path})` matches length and SHA-256 |
| S7 | Budget + failure handling | `maxSubCalls: 5`, ask for 20 → 6th call errors cleanly; a scripted 503 is retried then surfaced, never an empty string |
| S8 | End-to-end (Gemini) | 300K-char records; count notes that are complaints (not regex-detectable); batched sub-calls; answer near ground truth; root input tokens small vs. context |
| S9 | No history cutting | Zero `compaction/*` events over a 30-turn mock run |

S2, S3 and S6 are what distinguish Algorithm 1 from the sub-agent pattern (notes §8.1).

## Risks

| Risk | Mitigation |
| --- | --- |
| PTC sandbox unavailable in WSL | Step 0 smoke test; `sudo apt install bubblewrap` (you run it) |
| Gemini 429/503 under 10 parallel calls | Backoff in `llm_query`; lower `maxParallelSubCalls` to 4 |
| Root ignores `llm_query` (regex skimming) | Prompt pushes batched sub-calls; S8 reports sub-call count |
| `rlm_context` binding hits a size or protocol limit | Fall back to in-REPL `fs` read; note the limit |
| REPL lost on restart or overflow | `rlm_context()` is idempotent; prompt says to re-acquire `context` on ReferenceError |
| Developer-preview API drift | Pinned rc2 everywhere; no upgrades |

## Stretch: `rlm_query` (depth 2)

Only after S1–S8 pass. The notes say the `subagent` tool is fire-and-forget, so `rlm_query` would have to await a child through `ctx.subagents`. That API is unverified in rc2: read `dsh-subagent`'s types before committing to it.
