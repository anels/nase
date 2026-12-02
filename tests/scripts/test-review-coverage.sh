#!/usr/bin/env bash
# Regression tests for .claude/scripts/review-coverage.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/review-coverage.py"

pass=0
fail=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected: %s\n  actual:   %s\n' "$desc" "$expected" "$actual" >&2
  fi
}

assert_contains() {
  local desc="$1" actual="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$actual"; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected to contain: %s\n  actual: %s\n' "$desc" "$needle" "$actual" >&2
  fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/review-coverage-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

write_context() {
  local out="$1" lines="$2" omitted="$3"
  shift 3
  local files_json
  files_json=$(printf '%s\n' "$@" | jq -R . | jq -s .)
  jq -n --argjson files "$files_json" --argjson lines "$lines" --argjson omitted "$omitted" \
    '{changedFiles: $files, changedFilesOmitted: $omitted, sizeGate: {total_lines: $lines}}' > "$out"
}

# Small change: a source file, its test, a lockfile, and a workflow.
CTX="$TMP/ctx.json"
LEDGER="$TMP/ledger.json"
write_context "$CTX" 50 0 \
  "src/Widgets/Foo.cs" "tests/Widgets/FooTests.cs" "package-lock.json" "docs/notes.md"
python3 "$SCRIPT" plan --context "$CTX" --out "$LEDGER"
assert_eq "plan exits 0" "0" "$?"
assert_eq "small change is tier small" "small" "$(jq -r .tier.name "$LEDGER")"
assert_eq "small tier runs 2 passes" "2" "$(jq -r .tier.bug_passes "$LEDGER")"
assert_eq "a source file and its test share a bundle" "1" \
  "$(jq '[.files[] | select(.path | test("Foo(Tests)?\\.cs$")) | .bundle] | unique | length' "$LEDGER")"
assert_eq "csharp pack text is included" "true" \
  "$(jq '.packs | has("csharp")' "$LEDGER")"
write_context "$TMP/ctx-wf.json" 20 0 ".github/workflows/ci.yml"
python3 "$SCRIPT" plan --context "$TMP/ctx-wf.json" --out "$TMP/ledger-wf.json"
assert_eq "workflow file selects the workflows pack" "true" \
  "$(jq '.packs | has("workflows")' "$TMP/ledger-wf.json")"
assert_eq "workflow file is a sensitive path" "medium" "$(jq -r .tier.name "$TMP/ledger-wf.json")"
assert_eq "lockfile is pre-skipped with a reason" "skipped" \
  "$(jq -r '.files[] | select(.path == "package-lock.json") | .status' "$LEDGER")"
assert_eq "lockfile skip carries a reason" "generated or lock file" \
  "$(jq -r '.files[] | select(.path == "package-lock.json") | .reason' "$LEDGER")"

# A pending ledger fails the check and names the files.
out=$(python3 "$SCRIPT" check "$LEDGER" --context "$CTX" 2>&1)
assert_eq "check fails while files are pending" "1" "$?"
assert_contains "check names a pending file" "$out" "pending: src/Widgets/Foo.cs"

# Marking by bundle and by path completes the ledger.
python3 "$SCRIPT" mark "$LEDGER" --status reviewed --bundle Foo >/dev/null
assert_eq "mark by bundle exits 0" "0" "$?"
python3 "$SCRIPT" mark "$LEDGER" --status skipped --reason "prose only, no behavior" \
  --path "docs/notes.md" >/dev/null
assert_eq "mark skipped with a reason exits 0" "0" "$?"
python3 "$SCRIPT" check "$LEDGER" --context "$CTX" >/dev/null 2>&1
assert_eq "check passes when every file is reviewed or skipped" "0" "$?"

# A skip with no reason is refused.
python3 "$SCRIPT" mark "$LEDGER" --status skipped --path "src/Widgets/Foo.cs" >/dev/null 2>&1
assert_eq "skip without a reason is a usage error" "2" "$?"

# A file in the context that the ledger never listed fails the check.
write_context "$TMP/ctx-more.json" 50 0 \
  "src/Widgets/Foo.cs" "tests/Widgets/FooTests.cs" "package-lock.json" "docs/notes.md" "src/New.cs"
out=$(python3 "$SCRIPT" check "$LEDGER" --context "$TMP/ctx-more.json" 2>&1)
assert_eq "check fails for a file missing from the ledger" "1" "$?"
assert_contains "check names the missing file" "$out" "missing from ledger: src/New.cs"

# Sensitive path raises a small change to a larger tier.
write_context "$TMP/ctx-auth.json" 30 0 "src/Auth/TokenService.cs"
python3 "$SCRIPT" plan --context "$TMP/ctx-auth.json" --out "$TMP/ledger-auth.json"
assert_eq "sensitive path raises a small change to medium" "medium" "$(jq -r .tier.name "$TMP/ledger-auth.json")"
assert_eq "sensitive path adds the security pass" "4" "$(jq -r .tier.bug_passes "$TMP/ledger-auth.json")"

# Large diff.
write_context "$TMP/ctx-large.json" 1500 0 "src/A.cs" "src/B.cs"
python3 "$SCRIPT" plan --context "$TMP/ctx-large.json" --out "$TMP/ledger-large.json"
assert_eq "1500 lines is tier large" "large" "$(jq -r .tier.name "$TMP/ledger-large.json")"

# More than 8 files fans the informed pass out per bundle.
files=()
for i in 1 2 3 4 5 6 7 8 9; do files+=("src/Mod$i.cs"); done
write_context "$TMP/ctx-many.json" 300 0 "${files[@]}"
python3 "$SCRIPT" plan --context "$TMP/ctx-many.json" --out "$TMP/ledger-many.json"
assert_eq "9 files turns on per-bundle passes" "true" "$(jq .tier.per_bundle "$TMP/ledger-many.json")"
assert_eq "9 files at 300 lines is tier medium" "medium" "$(jq -r .tier.name "$TMP/ledger-many.json")"

# Omitted files block a full-coverage claim.
write_context "$TMP/ctx-omit.json" 50 3 "src/A.cs"
python3 "$SCRIPT" plan --context "$TMP/ctx-omit.json" --out "$TMP/ledger-omit.json"
assert_contains "plan warns about omitted files" "$(jq -r .warning "$TMP/ledger-omit.json")" "3 changed files"
python3 "$SCRIPT" mark "$TMP/ledger-omit.json" --status reviewed --path src/A.cs >/dev/null
out=$(python3 "$SCRIPT" check "$TMP/ledger-omit.json" 2>&1)
assert_eq "check fails when files were never listed" "1" "$?"
assert_contains "check reports the unlisted count" "$out" "3 changed files were never listed"

# Same-stem i18n pair shares a bundle.
write_context "$TMP/ctx-i18n.json" 20 0 "res/messages_en.properties" "res/messages_zh.properties"
python3 "$SCRIPT" plan --context "$TMP/ctx-i18n.json" --out "$TMP/ledger-i18n.json"
assert_eq "locale pair shares one bundle" "1" "$(jq '.bundles | length' "$TMP/ledger-i18n.json")"

# A context that is not a JSON object fails cleanly.
printf '[]\n' > "$TMP/ctx-list.json"
out=$(python3 "$SCRIPT" plan --context "$TMP/ctx-list.json" 2>&1)
assert_eq "non-object context exits 1" "1" "$?"
assert_contains "non-object context names the problem" "$out" "expected a JSON object"

# Unreadable input fails with a message, not a traceback.
out=$(python3 "$SCRIPT" plan --context "$TMP/nope.json" 2>&1)
assert_eq "missing context exits 1" "1" "$?"
assert_contains "missing context names the file" "$out" "cannot read"

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"

if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
