#!/usr/bin/env bash
# Guard behaviour tests for the gh-api-read-guard PreToolUse hook: a `gh api`
# call carrying -f/-F/--field/--raw-field/--input must declare --method, and a
# GET carrying one is denied.
#
# Run from repo root:  bash tests/hooks/test-gh-api-read-guard.sh
# Exit 0 = all tests pass, exit 1 = at least one failure.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
fail=0
expect() {
  local name="$1" want="$2" command="$3" rc=0 payload
  payload=$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$command")
  printf '%s' "$payload" | bash .claude/scripts/hook-dispatch.sh gh-api-read-guard.sh >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne "$want" ]; then
    echo "FAIL: $name: expected exit $want, got $rc"
    fail=1
  else
    echo "ok: $name"
  fi
}
expect "write flag without --method is denied" 2 'gh api repos/a/b -f body=x'
expect "attached -f shorthand without --method is denied" 2 'gh api repos/a/b -fbody=x'
expect "combined short group hiding -f is denied" 2 'gh api repos/a/b -sfbody=x'
expect "combined short group with separate value is denied" 2 'gh api repos/a/b -sf body=x'
expect "path-qualified gh with write flag is denied" 2 '/usr/bin/gh api repos/a/b -f body=x'
expect "non-gh word is not treated as gh" 0 'echo ugh api repos/a/b -f body=x'
expect "attached -F shorthand without --method is denied" 2 'gh api repos/a/b -Fbody=x'
expect "--field= without --method is denied" 2 'gh api repos/a/b --field=name=x'
expect "--raw-field without --method is denied" 2 'gh api repos/a/b --raw-field q=x'
expect "--input without --method is denied" 2 'gh api repos/a/b --input p.json'
expect "explicit GET without write flags passes" 0 'gh api repos/a/b -X GET --jq ".x"'
expect "default GET without write flags passes" 0 'gh api repos/a/b --jq ".private"'
expect "declared POST with a write flag passes" 0 'gh api repos/a/b -X POST -f body=x'
expect "GET carrying a write flag is denied" 2 'gh api repos/a/b -X GET -f body=x'
expect "non-gh command passes" 0 'ls -la'
expect "gh api inside bash -c is denied" 2 'bash -c "gh api repos/a/b -f body=x"'
expect "env prefix does not hide the write flag" 2 'FOO=1 gh api repos/a/b -f body=x'
expect "quoted text that mentions gh api is not a call" 0 'echo "gh api repos/a/b -f body=x"'
expect "a quoted method flag still declares the method" 0 'gh api repos/a/b "-X" POST -f body=x'
expect "a quoted GET carrying a write flag is denied" 2 'gh api repos/a/b "-X" GET -f body=x'
exit "$fail"
