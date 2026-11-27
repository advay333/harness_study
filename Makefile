SHELL := /bin/bash

.PHONY: help setup probe smoke runs clean-runs

help:
	@echo "make setup                 check prerequisites, link plugin imports, create .env"
	@echo "make probe [MODELS=\"a b\"]   which Gemini models answer"
	@echo "make smoke MODEL=<model>    PTC smoke test (sandbox + persistent REPL)"
	@echo "make runs                  list recent runs under var/runs"
	@echo "make clean-runs            delete var/runs"

setup:
	@bash scripts/setup.sh

probe:
	@bash scripts/probe_models.sh $(MODELS)

smoke:
	@test -n "$(MODEL)" || { echo "usage: make smoke MODEL=<model>"; exit 1; }
	@bash scripts/smoke_ptc.sh $(MODEL)

runs:
	@ls -1t var/runs 2>/dev/null | head -20

clean-runs:
	rm -rf var/runs
