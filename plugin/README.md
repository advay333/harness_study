# plugin/

The RLM plugin for dsh lives here (`src/rlm.ts`, step 2 of the plan): `llm_query`, `rlm_context` and `rlm_final` tools registered into PTC mode.

dsh loads it straight from this folder through a `--patch` overlay with an absolute path; there is no build step. Its `@deepseek-ai/*` imports resolve through `node_modules/@deepseek-ai`, a symlink to the installed dsh's own packages that `make setup` creates (gitignored), so the plugin uses the same package instances as the host.
