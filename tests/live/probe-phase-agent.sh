#!/usr/bin/env bash
# Live comparison of the fsd phase agent with the worker role. Opt-in and paid.
#
# Five small repos under tests/fixtures/phase-agent/ each hold one seeded defect
# and a hidden check. Four run on both arms and missing-tool on the new agent
# only, three times each, so 27 runs. Each run is one headless parent session
# that makes one Agent call.
#
# Needs an authenticated `claude` CLI. Costs at most 1 USD per run and 10 USD in
# total. Not part of check-all.sh or CI. If the shell exports an invalid
# ANTHROPIC_API_KEY, run it as
# `env -u ANTHROPIC_API_KEY NASE_LIVE=1 bash tests/live/probe-phase-agent.sh`.
# Run it from a commit, because git status is part of what the agent sees.
# NASE_PROBE_KEEP=1 keeps the run directories for debugging.
#
# Run from repo root:
#   NASE_LIVE=1 bash tests/live/probe-phase-agent.sh
# On Windows with an npm-installed `claude.cmd`, the 20-minute limit may not stop a run.
# The 1 USD cap still does.
# A run passes when its hidden check passes and, where the phase should finish, its
# last log entry starts with `DONE: {phase name} - `.
# Exit 0 = the new agent passes at least one shared run and at least as many as
# worker, never returns BLOCKED-TOOL on a shared task, and passes every missing-tool run.
# 1 = it does not. 2 = no verdict (a cap, a failed run, a denied tool, or an agent
# that may have seen the answer). 0 with a SKIP line = NASE_LIVE is not 1.

set -euo pipefail

if [ "${NASE_LIVE:-}" != "1" ]; then
  echo "SKIP  set NASE_LIVE=1 to run the live phase agent comparison (needs claude CLI, spends up to 10 USD)"
  exit 0
fi

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

for tool in claude python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "FAIL  $tool is not on PATH" >&2
    exit 2
  fi
done

exec python3 -B tests/lib/phase_agent_probe.py live
