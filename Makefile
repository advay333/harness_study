SHELL := /bin/bash

.PHONY: help setup probe smoke mock-smoke plugin-smoke structural test-mock test runs clean-runs

help:
	@echo "make setup                 check prerequisites, link plugin imports, create .env"
	@echo "make probe [MODELS=\"a b\"]   which Gemini models answer"
	@echo "make smoke MODEL=<model>    PTC smoke test on Gemini (sandbox + persistent REPL)"
	@echo "make mock-smoke             same smoke test on the local mock model (no key, \$$0)"
	@echo "make test-mock              unit tests for the mock model"
	@echo "make plugin-smoke           RLM plugin end to end on the mock model (no key, \$$0)"
	@echo "make structural [S=\"...\"]    structural scenarios on the mock: budget restart longrun scaling"
	@echo "make test                   all \$$0 tests (test-mock, mock-smoke, plugin-smoke, structural)"
	@echo "make runs                  list recent runs under var/runs"
	@echo "make clean-runs            delete var/runs"

setup:
	@bash scripts/setup.sh

probe:
	@bash scripts/probe_models.sh $(MODELS)

smoke:
	@test -n "$(MODEL)" || { echo "usage: make smoke MODEL=<model>"; exit 1; }
	@bash scripts/smoke_ptc.sh $(MODEL)

plugin-smoke:
	@bash scripts/plugin_smoke.sh

mock-smoke:
	@bash scripts/mock_smoke.sh

structural:
	@bash scripts/structural.sh $(S)

test-mock:
	@python3 -m unittest mock/test_mock_llm.py

test: test-mock mock-smoke plugin-smoke structural

runs:
	@ls -1t var/runs 2>/dev/null | head -20

clean-runs:
	rm -rf var/runs
