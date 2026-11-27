# plugin/

`src/rlm.ts` is the RLM plugin for dsh 0.2.2-rc.2. It registers three tools. In PTC mode the root model can only reach them from `run_code` programs, so their results stay in the REPL:

| Tool | What it does |
| --- | --- |
| `rlm_context({offset?, length?})` | Returns the long input (or a slice) from `contextPath`. Cached until the file changes. |
| `llm_query({prompt})` | One sub-model call via `ctx.llm.stream()`. Safe to run in parallel (up to PTC's `maxParallelSubCalls`, 10). Retries 429/5xx with backoff (`maxRetries`, `retryBaseMs`, provider retry-after); other failures raise `RLM_SUBCALL_FAILED`. Budget: `maxSubCalls` per process, then `RLM_BUDGET`. Logs one JSON line per call to `usageLogPath`. |
| `rlm_final({text} \| {path})` | Writes the answer to `answerPath` (+ `.json` with bytes and SHA-256) and ends the turn (`exec.concludeTurn()`). |

Config (see `Config` in the source): `subProvider`, `subModel`, optional `subReasoning`, `subMaxTokens`, `maxSubCalls`, `maxRetries`, `retryBaseMs`, and the absolute paths `contextPath`, `answerPath`, `usageLogPath`. `scripts/lib.sh` `write_rlm_overlay` generates the overlay for each run; it also disables the subagent tools.

dsh loads the file directly through a `--patch` overlay with an absolute path; there is no build step. Its `@deepseek-ai/*` imports resolve through `node_modules/@deepseek-ai`, a symlink to the installed dsh's own packages that `make setup` creates (gitignored), so the plugin uses the same package instances as the host.
