#!/usr/bin/env bash
# Tests for .claude/scripts/skill-load-budget.py: a doc named without an anchor counts
# whole, a doc named only with anchors counts only those sections, an anchor that matches
# no heading fails check, a command over its ceiling or with no budget entry fails check,
# and the repository itself stays within its stored budget.
#
# Run from repo root:  bash tests/scripts/test-skill-load-budget.sh

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/skill-load-budget.py"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/.claude/commands/nase" "$TMP/.claude/docs"

pass=0
fail=0
ok() { printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL  %s%s\n' "$1" "${2:+: $2}" >&2; fail=$((fail + 1)); }
expect() {
  local name=$1
  shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}

printf '# Doc\n\n## Alpha\nalpha body\n\n## Beta\nbeta body that is longer\n' > "$TMP/.claude/docs/doc.md"
# shellcheck disable=SC2016 # literal backticks are Markdown
printf 'Read `.claude/docs/doc.md`.\n' > "$TMP/.claude/commands/nase/whole.md"
# shellcheck disable=SC2016
printf 'Read `.claude/docs/doc.md → Alpha` only.\n' > "$TMP/.claude/commands/nase/section.md"
# shellcheck disable=SC2016
printf 'Read `.claude/docs/doc.md -> Alpha` only.\n' > "$TMP/.claude/commands/nase/ascii.md"
# shellcheck disable=SC2016
printf 'Read `.claude/docs/doc.md → Alpha` and `.claude/docs/doc.md`.\n' > "$TMP/.claude/commands/nase/mixed.md"

measure=$(python3 "$SCRIPT" measure --root "$TMP")
field() { printf '%s' "$measure" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

doc_size=$(wc -c < "$TMP/.claude/docs/doc.md" | tr -d ' ')
alpha_size=$(printf '## Alpha\nalpha body\n\n' | wc -c | tr -d ' ')
expect "a doc named without an anchor counts whole" [ "$(field 'd["whole"]["docs"][".claude/docs/doc.md"]')" = "$doc_size" ]
expect "a doc named only with an anchor counts only that section" [ "$(field 'd["section"]["docs"][".claude/docs/doc.md"]')" = "$alpha_size" ]
expect "an ASCII arrow names a section too" [ "$(field 'd["ascii"]["docs"][".claude/docs/doc.md"]')" = "$alpha_size" ]
expect "one bare reference makes the doc count whole" [ "$(field 'd["mixed"]["docs"][".claude/docs/doc.md"]')" = "$doc_size" ]
expect "total is entry plus docs" [ "$(field 'd["whole"]["total_bytes"] - d["whole"]["entry_bytes"]')" = "$doc_size" ]

python3 "$SCRIPT" write-baseline --root "$TMP" > /dev/null
if python3 "$SCRIPT" check --root "$TMP" > /dev/null 2>&1; then ok "a fresh baseline passes check"; else bad "a fresh baseline passes check"; fi

# shellcheck disable=SC2016
printf 'Read `.claude/docs/doc.md → Gamma`.\n' > "$TMP/.claude/commands/nase/section.md"
out=$(python3 "$SCRIPT" check --root "$TMP" 2>&1) && rc=0 || rc=$?
if [[ $rc -eq 1 && $out == *"anchor matches no single heading"*"Gamma"* ]]; then ok "an anchor that matches no heading fails check"; else bad "an anchor that matches no heading fails check" "rc=$rc $out"; fi
printf '# Two\n\n## Step D one\nx\n\n## Step D2 two\ny\n' > "$TMP/.claude/docs/two.md"
# shellcheck disable=SC2016
printf 'Read `.claude/docs/two.md → Step D`.\n' > "$TMP/.claude/commands/nase/section.md"
out=$(python3 "$SCRIPT" check --root "$TMP" 2>&1) && rc=0 || rc=$?
if [[ $rc -eq 1 && $out == *"anchor matches no single heading"*"Step D"* ]]; then ok "an anchor that matches two headings fails check"; else bad "an anchor that matches two headings fails check" "rc=$rc $out"; fi
# shellcheck disable=SC2016
printf 'Read `.claude/docs/doc.md → Alpha` only.\n' > "$TMP/.claude/commands/nase/section.md"

python3 - "$TMP/.claude/skill-load-budget.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["skills"]["whole"]["ceiling"] = 10
json.dump(data, open(path, "w"))
PY
out=$(python3 "$SCRIPT" check --root "$TMP" 2>&1) && rc=0 || rc=$?
if [[ $rc -eq 1 && $out == *"whole: "*"over its ceiling of 10"* ]]; then ok "a command over its ceiling fails check"; else bad "a command over its ceiling fails check" "rc=$rc $out"; fi

python3 "$SCRIPT" write-baseline --root "$TMP" > /dev/null
printf 'No docs.\n' > "$TMP/.claude/commands/nase/new.md"
out=$(python3 "$SCRIPT" check --root "$TMP" 2>&1) && rc=0 || rc=$?
if [[ $rc -eq 1 && $out == *"new: no budget entry"* ]]; then ok "a command with no budget entry fails check"; else bad "a command with no budget entry fails check" "rc=$rc $out"; fi

out=$(python3 "$SCRIPT" check --root "$ROOT" 2>&1) && rc=0 || rc=$?
expect "the repository stays within its stored budget" [ "$rc" -eq 0 ]

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
