# harness_study: Recursive Language Models inside DeepSeek Harness

Builds a depth-1 Recursive Language Model (Zhang, Kraska, Khattab, arXiv 2512.24601) as a plugin for DeepSeek Harness (`dsh`) 0.2.2-rc.2, using Gemini models. The long prompt lives in a REPL variable, the root model writes code, and sub-model calls return into the REPL instead of the root's context.

- Background and design: [docs/rlm-notes.md](docs/rlm-notes.md)
- What we are building and how it is checked: [docs/rlm-implementation-plan.md](docs/rlm-implementation-plan.md)

## Prerequisites (not installed by this repo)

- Linux or WSL2 (Ubuntu 24.04 tested). Clone into the Linux filesystem, not `/mnt/c`.
- Node.js >= 24.9.0
- `dsh` 0.2.2-rc.2: `npm install -g @deepseek-ai/dsh@0.2.2-rc.2`
- git, make
- Optional: `bubblewrap` (`sudo apt install bubblewrap`) if the smoke test reports `SANDBOX_UNAVAILABLE`
- A Gemini API key

## Quick start

```sh
git clone https://github.com/advay333/harness_study.git ~/src/harness_study
cd ~/src/harness_study
make setup              # checks versions, links plugin imports, creates .env
# put your key in .env:  GEMINI_API_KEY=...
make test               # $0: mock unit tests + PTC smoke test against the local mock model
make probe              # which Gemini models answer
make smoke MODEL=<one that answered>
```

`make help` lists every target.

After `git pull`, re-run `make setup` if `config/versions.env` changed.

## Layout

```
config/versions.env         pinned dsh and Node versions (checked, not installed)
config/dsh-home/            user patch copied into every generated DSH_HOME (privacy settings)
config/overlays/            dsh patch overlays: gemini.yml (Gemini root), mock.yml (local mock as root + sub),
                            ptc.yml (PTC + persistent REPL, no compaction, no title calls)
mock/                       scriptable OpenAI-compatible mock model (stdlib Python), its tests and scripts
plugin/                     the RLM plugin (src/rlm.ts)
scripts/                    lib.sh (shared helpers), setup, probe, smoke, mock_smoke
docs/                       notes and plan
var/                        gitignored: one folder per run
.env                        gitignored secrets (template: .env.example)
```

## Runs

Every script run creates `var/runs/<timestamp>-<name>/` containing:

- `home/`: a fresh `DSH_HOME` (dsh config and session logs for this run only). `~/.dsh` is never used.
- `ws/`: the workspace dsh runs in.
- `manifest.json`: git commit (and whether the tree was dirty), dsh and Node versions, models, date.
- the script's outputs (`results.tsv`, `events.jsonl`, `checks.txt`, ...).
- `mock/` for mock runs: `requests.jsonl` (every request body dsh sent, the ground truth for what the model saw), `responses.jsonl`, `server.log`.

## Workflow

Code is edited on the Windows side and pushed to GitHub; the Linux clone only pulls and runs. Don't edit tracked files in the clone; if you must, commit and push so the next edit starts from it.
