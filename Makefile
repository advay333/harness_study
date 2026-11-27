SHELL := /bin/bash

.PHONY: help setup probe smoke mock-smoke plugin-smoke structural pipeline-mock test-mock test rlm s2 s8 runs clean-runs

TASK  ?= dense
CHARS ?= 300000
SEED  ?= 1

help:
	@echo "Setup"
	@echo "  make setup                 check prerequisites, link plugin imports, create .env"
	@echo "  make probe [MODELS=\"a b\"]   which Gemini models answer"
	@echo "Tests on the local mock model (no key, \$$0)"
	@echo "  make test                   everything below"
	@echo "  make test-mock              unit tests for the mock model"
	@echo "  make mock-smoke             PTC smoke test (sandbox + persistent REPL)"
	@echo "  make plugin-smoke           RLM plugin end to end"
	@echo "  make structural [S=\"...\"]    structural scenarios: budget restart longrun scaling"
	@echo "  make pipeline-mock          run_rlm.sh pipeline (task, prompt, run, summary)"
	@echo "Real runs on Gemini (uses GEMINI_API_KEY, costs money)"
	@echo "  make smoke MODEL=<model>    PTC smoke test"
	@echo "  make rlm [TASK=dense|needle] [CHARS=300000] [SEED=1]   one RLM run + summary"
	@echo "  make s2                     needle at 20K and 1M chars: root tokens should not grow"
	@echo "  make s8                     dense complaint count, 300K chars (end-to-end)"
	@echo "  (models: RLM_ROOT_MODEL, RLM_SUB_MODEL, ... see scripts/run_rlm.sh)"
	@echo "Runs"
	@echo "  make runs                   list recent runs under var/runs"
	@echo "  make clean-runs             delete var/runs"

setup:
	@bash scripts/setup.sh

probe:
	@bash scripts/probe_models.sh $(MODELS)

smoke:
	@test -n "$(MODEL)" || { echo "usage: make smoke MODEL=<model>"; exit 1; }
	@bash scripts/smoke_ptc.sh $(MODEL)

mock-smoke:
	@bash scripts/mock_smoke.sh

plugin-smoke:
	@bash scripts/plugin_smoke.sh

structural:
	@bash scripts/structural.sh $(S)

pipeline-mock:
	@bash scripts/pipeline_mock.sh

test-mock:
	@python3 -m unittest mock/test_mock_llm.py

test: test-mock mock-smoke plugin-smoke structural pipeline-mock

rlm:
	@bash scripts/run_rlm.sh $(TASK) $(CHARS) $(SEED)

s2:
	@bash scripts/run_rlm.sh needle 20000 $(SEED)
	@bash scripts/run_rlm.sh needle 1000000 $(SEED)

s8:
	@bash scripts/run_rlm.sh dense 300000 $(SEED)

runs:
	@ls -1t var/runs 2>/dev/null | head -20

clean-runs:
	rm -rf var/runs
