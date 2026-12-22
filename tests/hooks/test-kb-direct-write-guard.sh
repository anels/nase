#!/usr/bin/env bash
# Regression tests for .claude/hooks/kb-direct-write-guard.sh
#
# The hook is a PreToolUse guard on Edit, Write and MultiEdit. What has to hold: a direct
# write that adds a KB admission block finding exits 2 and names the finding, a finding
# the file already carries does not block, non-KB files, the domain map and the reserved
# subtree pass, a call that would fail anyway passes, anything the checker cannot parse
# passes, and settings.json starts the hook in observe mode.
#
# Run from repo root:  bash tests/hooks/test-kb-direct-write-guard.sh

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
HOOK="$ROOT/.claude/hooks/kb-direct-write-guard.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/workspace/kb/projects/verification" "$TMP/workspace/kb/general" "$TMP/workspace/efforts"
KB="$TMP/workspace/kb/projects/svc.md"

pass=0
fail=0

ok() {
  printf 'PASS  %s\n' "$1"
  pass=$((pass + 1))
}

bad() {
  printf 'FAIL  %s%s\n' "$1" "${2:+: $2}" >&2
  fail=$((fail + 1))
}

run_hook() {
  RC=0
  ERR=$(printf '%s' "$1" | NASE_ROOT="$TMP" bash "$HOOK" 2>&1 >/dev/null) || RC=$?
}

edit_payload() {
  jq -n --arg p "$1" --arg o "$2" --arg n "$3" \
    '{tool_name: "Edit", tool_input: {file_path: $p, old_string: $o, new_string: $n}}'
}

write_payload() {
  jq -n --arg p "$1" --arg c "$2" \
    '{tool_name: "Write", tool_input: {file_path: $p, content: $c}}'
}

expect_pass() {
  if [[ "$RC" -eq 0 && -z "$ERR" ]]; then ok "$1"; else bad "$1" "rc=$RC err=$ERR"; fi
}

expect_block() {
  if [[ "$RC" -eq 2 && "$ERR" == *"kb-direct-write-guard"* && "$ERR" == *"$2"* ]]; then
    ok "$1"
  else
    bad "$1" "rc=$RC err=$ERR"
  fi
}

# shellcheck disable=SC2016 # literal backticks are KB content
printf '# Svc\n\n## Key Files\n- `a.py`\n\n## Critical Constraints\n- Never run it twice.\n' > "$KB"

run_hook "$(edit_payload "$KB" "- Never run it twice." $'- Never run it twice.\n- Never run it on Fridays.')"
expect_pass "Edit beside a legacy violation passes"

run_hook "$(edit_payload "$KB" "- Never run it twice." $'- Never run it twice.\n\n## Deployment\n- ship it')"
expect_block "Edit adding a banned heading blocks and names the line" "projects/svc.md:9 banned_inventory_heading"

run_hook "$(edit_payload "$KB" "- Never run it twice." "- Never run it twice. unconfirmed: one blog post.")"
expect_block "Edit adding an unverified marker blocks" "unverified_marker"

run_hook "$(jq -n --arg p "$KB" '{tool_name: "MultiEdit", tool_input: {file_path: $p, edits: [
  {old_string: "- Never run it twice.", new_string: "- Never run it twice.\n- Owner is <fill in the owner>."},
  {old_string: "# Svc", new_string: "# Service"}]}}')"
expect_block "MultiEdit adding a placeholder blocks" "unresolved_placeholder"

run_hook "$(edit_payload "$KB" "not in the file" "## Deployment")"
expect_pass "an Edit whose old_string is missing passes, because the tool fails anyway"

run_hook "$(write_payload "$TMP/workspace/kb/projects/new.md" $'# New\n\n## Build & Run Commands\n- make\n')"
expect_block "Write of a new file with a banned heading blocks" "banned_inventory_heading"

run_hook "$(write_payload "$TMP/workspace/kb/general/azure.md" $'# Azure\n\n## Azure Pipelines\n- set dependsOn explicitly.\n')"
expect_pass "an inventory-named topic heading in general/ passes"

run_hook "$(write_payload "$TMP/workspace/kb/projects/verification/v.md" $'# V\n\n## Key Files\n- x\n')"
expect_pass "the reserved verification subtree passes"

run_hook "$(write_payload "$TMP/workspace/kb/.domain-map.md" $'# Map\n\n## Key Files\n- x\n')"
expect_pass "the domain map passes"

run_hook "$(write_payload "$TMP/workspace/efforts/e.md" $'# E\n\n## Key Files\n- x\n')"
expect_pass "a non-KB file passes"

run_hook "not json"
if [[ "$RC" -eq 0 ]]; then ok "an unparsable payload passes"; else bad "an unparsable payload passes" "rc=$RC"; fi

RC=0
off_payload=$(write_payload "$TMP/workspace/kb/projects/new.md" $'## Key Files\n')
ERR=$(NASE_ROOT="$TMP" NASE_KB_DIRECT_WRITE_GUARD=0 bash "$HOOK" 2>&1 >/dev/null <<<"$off_payload") || RC=$?
expect_pass "NASE_KB_DIRECT_WRITE_GUARD=0 turns the guard off"

if jq -e '.env.NASE_HOOK_OBSERVE | split(",") | index("kb-direct-write-guard.sh")' "$ROOT/.claude/settings.json" >/dev/null; then
  ok "settings.json starts the guard in observe mode"
else
  bad "settings.json starts the guard in observe mode"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
