# Recursive Language Models (RLMs) — Notes, Research Ideas, and a dsh Implementation Plan

*Compiled 2026-11-27. Covers: the RLM paper (arXiv 2512.24601), token efficiency, the SoL-Pi harness paper (arXiv 2609.20519), how the two connect, recent RLM work, a one-day research hypothesis, and a one-day plan to build an RLM inside DeepSeek Harness (dsh) with Gemini.*

> Statements marked **(my analysis)** are my own derivations or inferences, not claims from the papers.

---

## Table of contents

1. [RLMs: theory and implementation](#1-rlms-theory-and-implementation)
2. [Token efficiency in RLMs](#2-token-efficiency-in-rlms)
3. [SoL-Pi: ObservationPack and the Evidence-Preserving Reducer](#3-sol-pi-observationpack-and-the-evidence-preserving-reducer)
4. [Applying SoL-Pi techniques to RLMs](#4-applying-sol-pi-techniques-to-rlms)
5. [Recent RLM optimizations](#5-recent-rlm-optimizations)
6. [Research hypothesis: verified sub-calls](#6-research-hypothesis-verified-sub-calls)
7. [Can dsh become an RLM?](#7-can-dsh-become-an-rlm)
8. [Verifying a dsh RLM](#8-verifying-a-dsh-rlm)
9. [One-day implementation plan (dsh + Gemini, WSL)](#9-one-day-implementation-plan-dsh--gemini-wsl)
10. [Sources](#10-sources)

---

## 1. RLMs: theory and implementation

**Paper:** *Recursive Language Models*, Zhang, Kraska, Khattab (MIT CSAIL), arXiv 2512.24601.

**One-line idea.** An RLM is an inference-time scaffold. The long prompt never enters the model's context window. It is stored as a variable in a Python REPL, and the model writes code to inspect it, split it, and call itself recursively on pieces of it. The prompt becomes part of an external environment the model interacts with symbolically.

### 1.1 Formal setup

- A base model $\mathcal M$ has maximum context size $K$. The RLM takes a prompt $P \in \Sigma^\star$, uses a persistent environment $\mathcal E$, and returns a string $Y$.
- Goals, all unbounded: input length ($|P| \gg K$), output length, and "semantic horizon", meaning $\Omega(|P|)$ or $\Omega(|P|^2)$ semantic work.

**Algorithm 1 (RLM).** Initialize a REPL with $P$ as a variable and a function to call a sub-RLM. Give the root model only constant-size metadata (length, prefix, access instructions). Each iteration: the model emits code, the REPL executes it, and only truncated stdout metadata is appended to history. Stop when `Final` is set.

**Algorithm 2 (the usual sub-agent design, contrasted).** The prompt goes into history, output comes through a Finish action, and sub-calls are only verbalized. Three flaws: (1) the prompt occupies the window, (2) output is capped by the window, (3) sub-calls can't be issued programmatically.

The three design choices that define RLMs:
1. **Prompt as a symbol**, not tokens in the window.
2. **Output built in a variable**, so it can exceed $K$.
3. **Recursion inside code**, so a loop can launch $\Omega(|P|)$ calls.

### 1.2 Implementation

- **Environment:** Python REPL. The prompt is the variable `context`. Sub-calls: `llm_query` (plain sub-LM; ~500K characters in the GPT-5 setup) and, at depth > 1, `rlm_query` (spawns a full sub-RLM).
- **Observation:** `print()` output is truncated to protect the window.
- **Termination:** `FINAL(...)` for a literal answer, `FINAL_VAR(name)` to return a REPL variable (this is what allows output longer than $K$).
- **Depth:** 0 = no sub-calls; 1 = sub-calls to plain LMs; 2–3 = sub-RLMs.
- **Models:** GPT-5 (medium reasoning) root + GPT-5-mini sub-calls; Qwen3-Coder-480B-A35B as root and sub; RLM-Qwen3-8B (fine-tuned Qwen3-8B calling Qwen3-8B).
- **Prompts are model-specific.** The GPT-5 prompt has worked examples of chunking/buffering/splitting on Markdown headers and encourages sub-calls. The Qwen3-Coder prompt adds a warning to batch ~200K characters per call; without it, the model made thousands of sub-calls on simple tasks.

Illustrative depth-1 trajectory **(my illustration)**:

```python
print(len(context), context[:2000])            # probe
chunks = context.split("\n## ")                # decompose by structure
labels = [llm_query(f"Classify each line:\n{c}") for c in chunks]  # O(|P|/chunk) calls
agg = combine(labels)                          # aggregation in code, not tokens
FINAL_VAR("agg")
```

### 1.3 The authors' justification

Motivation rather than theorems:

1. **Context rot depends on task complexity.** Effective context shrinks as task complexity grows. Benchmarks are sorted by how required work scales with $|P|$: S-NIAH (constant), BrowseComp-Plus (constant number of documents), OOLONG (linear), OOLONG-Pairs (quadratic).
2. **Symbolic handle instead of compaction.** Summaries lose information permanently; a variable doesn't.
3. **Symbolic recursion.** Code can launch $\Omega(|P|)$ or $\Omega(|P|^2)$ sub-calls. Verbalized delegation can make only about $O(K)$.
4. **A new scaling axis**, by analogy with expressivity results for chain-of-thought.

**(my analysis) A more precise framing.** Every model call sees at most $K$ tokens. The root sees $O(1)$ metadata plus truncated stdout; each sub-call sees a chunk $c \le K$. The window constraint becomes a per-step constraint. Total work is a program over $P$ with about $|P|/c$ leaves (linear tasks) or $(|P|/c)^2$ pair calls (quadratic). The hidden assumption is **decomposability**: subproblems fit in $K$ and the combine step can be expressed in code or a sub-call. This holds for counting/filtering/pairwise aggregation (map-reduce). It may not hold for tightly coupled global reasoning, where the root's decomposition policy becomes the bottleneck.

### 1.4 Predictions and evidence

- **Where RLMs help:** inputs beyond the window, and information-dense tasks. Base GPT-5 wins on short inputs; the RLM wins beyond about $2^{14}$ tokens.
- **Gains follow the complexity ordering:**
  - OOLONG-Pairs (quadratic): base GPT-5 0.1 F1 → RLM depth 1 58.0 → depth 3 76.0.
  - OOLONG (linear): RLM depth 1 beats base by 28.4% (GPT-5) and 33.3% (Qwen3-Coder).
  - BrowseComp-Plus (6–11M tokens): base GPT-5 0 (doesn't fit); RLM 91.3 vs compaction 70.5 vs CodeAct+BM25 51.0.
  - Median improvements: 26% over compaction, 130% over CodeAct with sub-calls, 13% over Claude Code.
- **Ablation:** without sub-calls, models fall back to keyword/regex filtering on OOLONG; with sub-calls they process line by line.
- **Where it doesn't help:** CodeQA with Qwen3-Coder (sub-calls didn't help; deeper recursion sometimes hurt due to syntax errors that propagate through sub-calls). A strong coding root model is required.

### 1.5 Limitations

- Median cost lower than base, mean higher due to outlier trajectories; sub-call costs can explode.
- Slow: sub-calls are blocking and sequential.
- Final-answer vs. thought detection is brittle (plans wrapped in FINAL tags).
- Prompts don't transfer cleanly across models; limited benchmarks; small-scale training.

---

## 2. Token efficiency in RLMs

**Definition here:** quality per unit of model compute spent. The paper reports **dollar cost**, not token counts, and gives no root vs. sub-call or input vs. output breakdown.

### 2.1 Cost model (my analysis)

Root price per token $p$, sub-model price $q < p$.

- **Base:** $C_{\text{base}} \approx p\,|P| + p\,|Y_{\text{reasoning}}|$ (impossible if $|P| > K$).
- **RLM:**

$$C_{\text{RLM}} \approx \sum_{t=1}^{T} p\,(m + H_t) + \sum_j q\,(s_j + o)$$

where $T$ = root turns, $H_t$ = root history at turn $t$, $s_j$ = chunk size of sub-call $j$, $o$ = fixed per-call overhead.

Two properties:
1. **Root cost is independent of $|P|$**, roughly $p\,T^2 b/2$ (re-reading the history each turn).
2. **Interpreter work costs zero tokens.** Sub-call cost is about $q\,f|P|$, where $f$ is the fraction of $P$ that needs semantic reading.

### 2.2 Three regimes

| Regime | $f$ | Outcome | Evidence |
|---|---|---|---|
| Sparse (needle, BrowseComp-Plus) | $\ll 1$ | Large savings: regex/code filter before reading | One trajectory: **$0.079** over an 8.3M-token corpus. RLM averages $0.99 vs ~$1.50–2.75 extrapolated to read everything with GPT-5-mini |
| Dense linear (OOLONG) | $\approx 1$ | No savings; buys accuracy | Base $0.14 vs RLM $0.43 ± $0.85 |
| Quadratic (OOLONG-Pairs) | linear semantic + quadratic code | Huge savings in *work*, not raw dollars | $0.33 vs $0.16, but F1 58 vs 0.1 |

### 2.3 Chunk-size trade-off (my analysis)

With $n = |P|/c$ chunks, sub-call cost is $q(|P| + o|P|/c)$. Overhead pushes toward large $c$; context rot inside each sub-call pushes toward small $c$. Weak models get this badly wrong (Qwen3-Coder: hundreds to thousands of sub-calls per task vs. ~10 for GPT-5).

### 2.4 Tail and runtime

- Median run cheaper than base median, mean more expensive (long tail). Some waste is plain over-calling after an answer is already stored.
- Appendix D.2: cost scales log-linearly and is reasonably bounded vs. ReAct + BM25.
- Runtime is worse: all LM calls are blocking/sequential in their implementation.

**Gap:** no data on root vs. sub-call split or prompt caching of the root history. These are the first two things to log in any reimplementation.

---

## 3. SoL-Pi: ObservationPack and the Evidence-Preserving Reducer

**Paper:** SoL-Pi, arXiv 2609.20519 (both mechanisms in Section 2.4).

### 3.1 ObservationPack and the "stable handle"

- Results larger than **10 KiB** are archived locally.
- The full result is sent in the **first two** provider requests.
- From the **third** request on, it is replaced by a projection: **stable handle + original size + short excerpt** of whole head/tail lines (~1 KB).
- Smaller results are unchanged. The agent can retrieve exact pages through the handle.

**What "stable" means.** The paper doesn't specify the handle's format or lookup interface. **(my analysis)** The same identifier and the same projection text are used in every later request:
1. **Referential consistency:** the model can see the handle at request 3 and dereference it at request 9.
2. **Prefix caching:** the projection is written once, at the request 2 → 3 switch, and is byte-identical thereafter, so the provider's prefix cache keeps hitting.

The projection is lossy; the handle makes the scheme lossless.

### 3.2 Evidence-Preserving Reducer

- Compresses **build and test logs ≥ 4 KiB** from a predefined set of commands. File reads and search results bypass it.
- Pipeline: archive exact output → a lower-cost model (GPT-5.6 Luna, high) extracts key evidence into a compact **receipt** → a deterministic verifier checks schema, source hash, exit status, exact quotes, and size → on failure, suspected credentials, or no size reduction, fall back to the original log.
- The main agent receives the receipt instead of the raw log. The auxiliary model extracts evidence; the main agent keeps diagnosis and action selection.

### 3.3 Comparison

| | Evidence Reducer | ObservationPack |
|---|---|---|
| Problem | Logs are mostly noise even on first read | Big outputs keep being re-sent after they stop mattering |
| Trigger | Content type: build/test logs ≥ 4 KiB | Size + age: any result > 10 KiB, from request 3 |
| When | Immediately at ingestion | Later; full result visible for 2 requests |
| Method | Semantic (auxiliary model) | Mechanical (handle + size + head/tail), no model |
| Agent keeps | Verified evidence | Pointer + positional excerpt |
| Trust | Verifier + fallback | Exact retrieval through the handle |

One-line summary: **the reducer decides what in a log is worth reading; ObservationPack decides how long a large output stays in the context.**

### 3.4 Do they act on the same thing?

Both act on **tool results**, but:
- **Different subsets:** logs 4–10 KiB → reducer only; non-log outputs > 10 KiB → ObservationPack only; logs > 10 KiB → reducer runs first, and ObservationPack skips receipts (marker check), so each result is handled by at most one.
- **Different representation:** the reducer rewrites the **observation itself** (what the agent observed). ObservationPack rewrites **the context sent with each request** (what the agent is shown again later).
- **(my reading)** If the reducer falls back to the original log, there is no receipt marker, so ObservationPack would treat it like any other > 10 KiB result.

### 3.5 Models in the SoL-Pi experiments

| Role | Model |
|---|---|
| Research agent that edits the harness | Not stated (runs as "a shared skill template"; host harness not named) |
| Main agent during search | GPT-5.6 Sol |
| Main agent on held-out EdgeBench | Opus 5 (transfer, no further search) |
| Reducer evidence extractor | GPT-5.6 Luna (high) |
| Compaction | Pi's built-in compaction; model not stated |

Effort settings given only for IMO 2026 (Sol xhigh) and the swarm experiment (Sol xhigh coordinators, Luna xhigh workers). Section 5.1 acknowledges the harness was tuned on a single LLM's trajectories, so Opus 5 is the only transfer test.

---

## 4. Applying SoL-Pi techniques to RLMs

SoL-Pi doesn't cite RLMs; it cites Recursive Agent Harnesses (Lumer et al.) in Section 4.1.

| SoL-Pi mechanism | Status in RLMs | Opportunity |
|---|---|---|
| **ObservationPack** | Already present in stronger form: the prompt never enters context; REPL variables are stable handles; stdout is truncated (Prime Intellect caps at 8192 chars) | Apply age-based, write-once projection to **old root turns** to cut the $T^2$ root term without breaking the cache |
| **Evidence Reducer** | Delegation exists (`llm_query`; Prime Intellect gives tools only to sub-LLMs) | **Add a deterministic verifier** of sub-call outputs against `context`. Free in an RLM because the source is in the REPL. Targets error propagation through sub-calls |
| **Action Fusion** | Mostly present: one code cell can filter, sub-call, and aggregate | Remaining waste is behavioral (probing in one turn, acting in the next) |
| **Online Context Compact** | Conflicts with RLM's no-summarization principle | Keep only the cost gate idea: weigh savings against cache-rewrite cost for any root-history change |

---

## 5. Recent RLM optimizations

*A sample from limited searches, not a full survey.*

- **Official `rlms` library:** batched parallel calls (`llm_query_batched`, `rlm_query_batched`, `max_concurrent_subcalls`), custom tools, persistent multi-turn sessions, sandboxes, and an RL training environment (verifiers / prime-rl). Fixes the blocking-call problem.
- **Prime Intellect's scaffold:** `llm_batch` for parallel sub-calls; tools only for sub-LLMs; an answer object `{content, ready}` (fixes FINAL brittleness); 120 s timeout per REPL call. Token efficiency is mixed: main-model efficiency rises sharply on DeepDive but falls on math-python and verbatim-copy; wall-clock time increased everywhere.
- **Recursive Agent Harnesses (Lumer et al., June 2026):** the recursive unit is a full agent harness. Oolong-Synthetic up to 4M tokens: GPT-5 Codex 71.75% → 81.36% with RAH; 89.77% with Claude Sonnet 4.5.
- **Depth limits (Wang, March 2026; DeepSeek v3.2, Kimi K2):** deeper recursion causes "overthinking", redundant sub-calls, and format collapse; REPL overhead hurts O(1) retrieval. Practical rule: default to depth 1.
- **Theory (Yang, Li, McAllester, Srebro, Sept 2026):** in distribution, CoT can simulate recursion (constant-factor gain only). Out of distribution, CoT can fit training data using context outside the current subtask, which breaks when those tokens change; isolated subtask contexts rule this out. Simplicity bias picks the shortcut. Implication: context isolation helps **generalization**, not just context rot and cost.

---

## 6. Research hypothesis: verified sub-calls

### 6.1 Statement

On tasks whose answer depends on $k$ independent extractions, wrapping the sub-call in a deterministic verifier — (i) the quote is a literal substring of the chunk, (ii) the quote contains the exact query key, (iii) the returned value appears in the quote; retry once on failure — raises accuracy. **The gain grows with $k$**, and cost overhead is small because verification costs zero tokens.

### 6.2 Why it is justified

- Known failure mode: errors propagate through sub-calls (Zhang et al.; Wang's reproduction).
- The pattern already works in SoL-Pi's reducer.
- RLMs are a better fit: the source is already in the REPL, so verification is string comparison.
- Either outcome is informative (see 6.5).

### 6.3 Derivation

Per-extraction error $\varepsilon$, root assumed correct:

$$P_0 = (1-\varepsilon)^k$$

Verifier catches fraction $\gamma$; retry fails independently with probability $\varepsilon$:

$$\varepsilon_v = \varepsilon(1-\gamma+\gamma\varepsilon), \qquad \log P_v - \log P_0 \approx k\,\varepsilon\gamma$$

**Prediction:** log-accuracy vs. $k$ falls roughly linearly in both arms; the gap grows linearly in $k$ with slope $\approx \varepsilon\gamma$. $\varepsilon$ and $\gamma$ are measurable from logs on a synthetic task. Expected cost overhead: $\approx \varepsilon\gamma$ extra sub-calls per extraction.

### 6.4 Design

- **Task:** ~500K-char haystack of records `ID=K7Q2X9 | city=Pune | code=4821`. Query: sum `code` for $k \in \{1,2,4,8,16\}$ IDs. Add near-duplicate distractor IDs. Exact-match scoring with per-extraction ground truth.
- **Arms:** identical root interface `extract(key, chunk) → {quote, value}`; control returns raw output; treatment verifies + retries once, else `NOT_FOUND`.
- **Models:** mid-tier root, deliberately cheap sub-model; pilot to tune distractors so control $\varepsilon \approx$ 3–10%.
- **Log:** per-extraction correctness, verifier pass/fail, retries, root vs. sub-call tokens, cost, wall-clock time.
- ~30 queries per (k, arm) cell; depth 2 as secondary arm.

### 6.5 Interpreting outcomes

- **Gap linear in $k$, slope ≈ $\varepsilon\gamma$:** confirmed; zero-token verifiers are worth building in.
- **No gap, accuracy still falls with $k$:** errors are in the root (decomposition/aggregation) — supports "the root is the bottleneck".
- **Gap > $k\varepsilon\gamma$:** retries aren't independent, or errors are correlated.
- **Overhead ≫ $\varepsilon\gamma$:** false rejections in the verifier (formatting/whitespace).

**Threats:** one-hop task by design (doesn't transfer to semantic labeling like OOLONG); independence assumption must be checked; the root might bypass `extract` (log and report).

---

## 7. Can dsh become an RLM?

**Yes, with one plugin and no core changes.** In dsh, model adapters, tools, sessions, sandboxes, storage, scheduling, the agent loop, and the UI are all plugins.

| RLM component | dsh today | Status |
|---|---|---|
| Model writes code | **PTC mode:** only `run_code` + a generated TypeScript SDK of tools | ✅ |
| Persistent REPL | `ptc-runtime-node` defaults to `persistent-in-memory` (one REPL per agent) | ✅ (default) |
| `context` as variable | `registerEnvironmentInitializer(program)` | ⚠️ hook exists; write the loader |
| Truncated stdout | Bounded output (`outputTruncated`); `spill` stores oversized results with a locator | ✅ |
| Parallel sub-calls | Async tool bindings; `Promise.all` overlaps up to `maxParallelSubCalls` (10) for concurrency-safe tools | ✅ |
| `llm_query` returning to code | **Missing.** `subagent` tool is fire-and-forget (`started subagent <name>`); answers arrive as completion notices in parent history — i.e. Algorithm 2 | ❌ main gap |
| Depth | `maxDepth` (default 1); `maxActiveSubagents` (default 8) | ✅ |
| FINAL / FINAL_VAR | None; turn ends when the model stops calling tools | ❌ small gap |

**Plugin shape:** `llm_query` (via `ctx.llm`, concurrency-safe), `rlm_query` (awaits a child via `ctx.subagents`), `rlm_final`; context initializer; TS system prompt; compaction off.

**Note:** `rlm_query` built on in-process subagents makes each child a full dsh agent — that is RAH (Lumer et al.). `llm_query` over `ctx.llm` is the original RLM. One plugin can expose both for a direct comparison.

**Caveats:**
- TypeScript, not Python: the paper's prompts and strategies assume Python, and prompts transfer poorly.
- REPL state isn't in the session log: persistent mode is best-effort; a restart or fork loses intermediate variables (the initializer reloads `context`).
- Developer preview: pin a commit.

---

## 8. Verifying a dsh RLM

Two questions: **as intended** (deterministic, $0) and **good** (needs a real model).

Test infrastructure in the repo: `test-support/llm-mock-server` (scriptable Messages-compatible endpoint with stalls), `llm-replay`, `loader-smoke` (`runFixtureTurn` returns final text + token usage). The session JSONL logs request headers and per-step `usage`.

### 8.1 Tier 0: structural invariants (mock model)

| # | Property | Pass condition |
|---|---|---|
| I1 | Prompt never enters root window | Canary in `context` absent from every root request; root request size flat between 10K and 1M chars |
| I2 | Sub-call results go to REPL | Sub-answer canary absent from root history, present in REPL |
| I3 | Parallel sub-calls | 20 calls with 1 s mock stall finish in ≈ 2 s, not 20 s |
| I4 | Persistence + reload | Variables survive calls; after restart, `context` is reloaded and old variables are gone cleanly |
| I5 | Output not capped | 2M-char answer via file matches the REPL value hash |
| I6 | Depth + isolation | Errored at cap; child REPL isolated |
| I7 | Bounded output | 10 MB print → `outputTruncated: true` |
| I8 | No root compaction | No compaction events over 30 turns |

I1, I2, I5 separate Algorithm 1 from Algorithm 2.

### 8.2 Tier 1: behavior (real cheap model)

- Arms: (A) dsh native baseline, (B) dsh-RLM, (C) reference `rlms`; same model and instances.
- Tasks: Needle (constant work) and Dense (linear, semantic) at $|P| \in \{\tfrac14K, 4K\}$.
- Checks: sub-calls rise ~linearly with $|P|$ on Dense, flat on Needle; root tokens flat in $|P|$; B ≫ A on long Dense; B ≈ C.
- Stats: $n \approx 25$ per cell → ±19 pt CI; use paired McNemar tests.

---

## 9. One-day implementation plan (dsh + Gemini, WSL)

*Focus: implementation + basic sanity testing, not full evaluation. All APIs below exist in the repo; import paths and overlay syntax need confirming in hour 1.*

### 9.1 Hour 0–1: Setup and checks

1. **Source checkout.** Plugin tutorials assume run-from-source. If installed via npm, also `git clone` the repo, `pnpm install`, and run `pnpm dsh …`. Pin the commit.
2. **Gemini via `dsh-llm-pi-ai`** (`google` is a catalog route reading `GEMINI_API_KEY`):

   ```yaml
   - name: '@deepseek-ai/dsh-llm-pi-ai'
     config:
       providers:
         google:
           apiKeyEnv: GEMINI_API_KEY
   ```

   `export GEMINI_API_KEY=…`, open `pnpm dsh web`, pick a model, send a test message.
   - Gemini reasoning levels: only `minimal | low | medium | high`; with none set, thinking is disabled and some models reject that → set one.
   - Thought signatures on tool turns are already patched in the repo (otherwise HTTP 400).
3. **PTC smoke test** with `apps/cli/config/examples/ptc.yml` (native executor off, PTC on). Ask the model to compute something with `run_code`. Fix any failure here before continuing.

### 9.2 Hour 1–4: The plugin (`rlm-plugin/src/rlm.ts`, ~150 lines)

**a) `llm_query`** — pattern from `compaction-basic/src/summarizer.ts`:

```ts
import type { Context } from '@deepseek-ai/cordis'
import { defineTool } from '@deepseek-ai/dsh-tools'
// BlockAssembler: packages/llm/llm/src/assembler.ts — confirm the package export name

declare module '@deepseek-ai/dsh-llm' {          // purposes form a declared map
  interface LlmRequestPurposeMap { 'rlm-subcall': true }
}

export const name = 'rlm'
export const inject = ['tools', 'llm', 'ptcRuntime']

export function apply(ctx: Context, cfg: {
  subProvider: string; subModel: string; maxSubCalls: number; contextPath: string; answerPath: string
}) {
  let calls = 0
  ctx.tools.register(defineTool({
    name: 'llm_query',
    description: 'Ask a sub-model about a text snippet; returns its answer as a string. The sub-model sees only `prompt`.',
    parameters: { prompt: { type: 'string', required: true } },
    output: { schema: { type: 'string' }, render: (_a, v) => [{ type: 'text', text: v }] },
    isConcurrencySafe: () => true,      // without this, Promise.all calls run one at a time
    async execute(args, exec) {
      if (++calls > cfg.maxSubCalls) throw new Error('RLM sub-call budget exhausted')  // use a HarnessError subclass
      const asm = new BlockAssembler()
      for await (const c of ctx.llm.stream({
        provider: cfg.subProvider, model: cfg.subModel,
        messages: [{ role: 'user', content: [{ type: 'text', text: args.prompt }] }],
        purpose: 'rlm-subcall', signal: exec.signal,
      })) asm.push(c)
      return asm.blocks().filter(b => b.type === 'text').map(b => b.text).join('')
    },
  }))
  // b) rlm_final and c) the context initializer below
}
```

**b) `rlm_final({ text?, path? })`** writes the answer to `cfg.answerPath`. For very long outputs (FINAL_VAR), REPL code writes the string to a workspace file and passes `path`, avoiding the size limit on REPL↔host messages. The prompt tells the model to end its turn after calling it.

**c) Context loader:**

```ts
ctx.effect(() => ctx.ptcRuntime.registerEnvironmentInitializer(
  `globalThis.context = await (await import('node:fs/promises')).readFile(${JSON.stringify(cfg.contextPath)}, 'utf8');`
))
```

Runs once per new REPL environment (and after restarts). The REPL allows only dynamic `import()`, and `process.env` is empty, so the path comes from plugin config. Keep the file inside the workspace for sandbox access.

**d) Prompt:** for today, a wrapper script puts RLM instructions + metadata (length, first 500 chars, how to use `llm_query`/`rlm_final`) into the task text. Translate the paper's Appendix C prompt to TypeScript (slicing, line splits, `Promise.all` batches).

**Overlay (`rlm-plugin/cordis.yml`):**

```yaml
- id: tool-executor-native
  disabled: true
- id: tool-executor-ptc
  disabled: false
- id: compaction-basic          # an RLM should never summarize the root history
  disabled: true
- insert:
    - id: rlm
      name: /abs/path/rlm-plugin/src/rlm.ts
      config:
        subProvider: google
        subModel: <a Flash-tier model>
        maxSubCalls: 200
        contextPath: /abs/path/workspace/.rlm/context.txt
        answerPath: /abs/path/workspace/.rlm/answer.txt
```

Persistent REPL needs no config (default `persistent-in-memory`).

**Run:** `pnpm dsh headless --patch ./rlm-plugin/cordis.yml --json "<task>"`

### 9.3 Hour 4–7: Sanity tests

| # | Check | How | Pass if |
|---|---|---|---|
| S1 | Plugin wired in | "List your tools" | TS SDK has `llm_query`, `rlm_final`; `run_code` is the only native tool |
| S2 | **Prompt out of root context** | Random marker at 80% of `context.txt`; same task at 20K and 1M chars | Marker in no root request; root input tokens ≈ equal |
| S3 | **Sub-call answers in REPL** | Store an `llm_query` result unprinted; use it in a second `run_code` | Answer absent from root history; second call uses it |
| S4 | Parallel sub-calls | 8 `llm_query` in one `Promise.all` | All `tool/ptc-dispatch-start` events precede the first settle event |
| S5 | State persists | Define a function, call it in a later turn | Works without redefinition |
| S6 | Long output | ~1M-char string, `rlm_final({path})` | Length + hash match |
| S7 | Budget guard | `maxSubCalls: 5`, ask for 20 | 6th call errors; run ends cleanly |
| S8 | **End-to-end** | 300K-char records; count complaint notes (not regex-detectable) | Batched sub-calls; roughly correct vs ground truth; small root input tokens |

S2 and S3 are the defining checks for Algorithm 1.

### 9.4 Hour 7–8: Fix, record, write up

Mostly S8 prompt tuning. Record the dsh commit, Gemini model names, and S2 token counts.

### 9.5 Likely problems

- **Gemini 429s** with 10 parallel calls on a low-tier key. Direct `ctx.llm.stream()` calls are single-attempt → add backoff/retry in `llm_query` or lower `maxParallelSubCalls`.
- **Large `llm_query` prompts** cross the size-limited REPL↔host channel; reduce chunk size if 200K-char chunks fail (and note the limit).
- **Sub-call counter is per plugin, not per run;** reset per agent later.
- **Session log grows** with every sub-call answer (`tool/ptc-dispatch` events); the model never sees them.
- **Model ignores `llm_query`** (regex/skimming) → push harder in the prompt toward batched sub-calls.

---

## 10. Sources

- Zhang, Kraska, Khattab — *Recursive Language Models*: https://arxiv.org/abs/2512.24601
- SoL-Pi: https://arxiv.org/abs/2609.20519
- Recursive Agent Harnesses (Lumer et al.): https://arxiv.org/abs/2606.13643
- Yang, Li, McAllester, Srebro — recursive models and OOD generalization: https://arxiv.org/abs/2609.20831
- Prime Intellect, RLM environment: https://primeintellect.ai/blog/rlm
- DeepSeek Harness: https://github.com/deepseek-ai/deepseek-harness
  - `docs/subsystems/ptc-runtime.md`, `docs/subsystems/session.md`, `docs/cookbook/adding-a-tool.md`, `docs/user/develop/basic/{index,tool}.md`, `docs/cli-help.md`
  - `packages/ptc-runtime/ptc-runtime-node/README.md`, `packages/subagent/{subagent,tool-subagent}/README.md`, `packages/spill/README.md`, `packages/compaction/compaction-basic/src/summarizer.ts`, `packages/llm/llm-pi-ai/README.md`, `packages/test-support/*/README.md`
  - `apps/cli/config/examples/ptc.yml`, `.agents/notes/implemented/feature/2026-06-15-ptc.md`
