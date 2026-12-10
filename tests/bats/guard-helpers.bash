#!/usr/bin/env bash
# Shared harness for bats suites that drive a guard hook with hook payloads. The
# suite sets HOOK to the hook under test, then sources this file.

guard() {
  jq -nc --arg c "$1" --arg d "$BATS_TEST_TMPDIR" \
    '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' | bash "$HOOK"
}

allowed() {
  run guard "$1"
  [ "$status" -eq 0 ]
}

denied() {
  run guard "$1"
  [ "$status" -eq 2 ]
  [[ "$output" == *"BLOCKED"* ]]
}
