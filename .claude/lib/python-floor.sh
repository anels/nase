#!/usr/bin/env bash
# The minimum Python interpreter this workspace supports.
#
# These constants are the source of truth. README.md and
# .claude/rules/workspace-maintenance.md carry the same number in prose,
# .ruff.toml's target-version is a static copy (ruff cannot read a shell file),
# and every setup-python step in .github/workflows/validate.yml pins it.
# CI and tests/check-all.sh source this file for the interpreter probe.
# tests/hooks/test-python-floor.sh checks every copy named above against these constants.
# The probe below stays ancient syntax on purpose: it runs on the interpreter
# it is judging, before anything newer is imported.

NASE_PYTHON_MIN_MAJOR=3
NASE_PYTHON_MIN_MINOR=14

# nase_python_floor_check [label]
#   0 = the first python3 on PATH meets the floor
#   1 = it is older than the floor
#   2 = no python3 on PATH
#   3 = python3 did not start, so its version is unknown
# Prints one line on failure, nothing on success.
nase_python_floor_check() {
  local label=${1:-nase} found rc
  if ! command -v python3 >/dev/null 2>&1; then
    printf '%s: python3 is required but was not found on PATH\n' "$label" >&2
    return 2
  fi
  # tuple(map(int, ...)) and % formatting are ancient syntax: this code must
  # parse and run on the oldest interpreter it might judge.
  # It prints the version only when that is too old, so a failure without output
  # is a start failure.
  found=$(python3 -c 'import sys
if sys.version_info[:2] < tuple(map(int, sys.argv[1:3])):
    sys.stdout.write("%d.%d" % sys.version_info[:2])
    sys.exit(1)' "$NASE_PYTHON_MIN_MAJOR" "$NASE_PYTHON_MIN_MINOR" 2>/dev/null) && return 0
  rc=$?
  if [ -z "$found" ]; then
    printf '%s: python3 did not start (exit %d); run python3 --version to see why\n' "$label" "$rc" >&2
    return 3
  fi
  printf '%s: python3 >= %d.%d is required (found %s); see README.md\n' \
    "$label" "$NASE_PYTHON_MIN_MAJOR" "$NASE_PYTHON_MIN_MINOR" "$found" >&2
  return 1
}
