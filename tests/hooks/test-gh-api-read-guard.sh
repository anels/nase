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
  local name="$1" want="$2" command="$3" rc=0 payload out
  payload=$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$command")
  out=$(printf '%s' "$payload" | bash .claude/scripts/hook-dispatch.sh gh-api-read-guard.sh 2>&1) || rc=$?
  if [ "$rc" -ne "$want" ]; then
    echo "FAIL: $name: expected exit $want, got $rc"
    fail=1
  elif [ "$want" -eq 2 ] && { [[ "$out" != *"BLOCKED by gh-api-read-guard: "* ]] || [[ "$out" == *"failing closed"* ]]; }; then
    echo "FAIL: $name: denied without a verdict: $out"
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

# An exit code the hook does not know is not a pass.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/hooks" "$stage/lib" "$stage/scripts"
cp .claude/hooks/gh-api-read-guard.sh "$stage/hooks/"
cp .claude/lib/*.sh "$stage/lib/"
printf 'raise SystemExit(3)\n' >"$stage/scripts/external-write-action.py"
rc=0
out=$(printf '{}' | bash "$stage/hooks/gh-api-read-guard.sh" 2>&1) || rc=$?
if [ "$rc" -eq 2 ] && [[ "$out" == *"could not inspect this command (exit 3)"* ]]; then
  echo "ok: an unknown exit code from the scan is denied"
else
  echo "FAIL: an unknown exit code from the scan is denied: rc=$rc $out"
  fail=1
fi
exit "$fail"
