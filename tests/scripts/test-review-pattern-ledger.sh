#!/usr/bin/env bash
set -u

ROOT=$(git rev-parse --show-toplevel)
HELPER="$ROOT/.claude/scripts/review-pattern-ledger.py"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/nase-review-patterns.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

R="$TMP/root"
mkdir -p "$R"
LEDGER="$R/workspace/stats/review-patterns.jsonl"
OUT="$TMP/out.json"

run() { python3 "$HELPER" "$@" --root "$R" >"$OUT" 2>"$TMP/err"; }
json_is() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2]) else 1)" "$OUT" "$1"; }
rec() { run record --repo a/b --class convention --rule "Generated clients are rebuilt from the spec." "$@"; }
exits() { local want="$1"; shift; python3 "$HELPER" "$@" --root "$R" >/dev/null 2>&1; [[ $? -eq "$want" ]]; }

run list --repo a/b
assert_cmd "empty ledger lists no patterns" json_is 'd == {"repo": "a/b", "patterns": [], "skipped_lines": 0}'

rec --pr 1 --key k
assert_cmd "first sighting counts one PR" json_is 'd["distinct_prs"] == 1 and d["state"] == "open"'
run check --repo a/b --pr 1 --key k
assert_cmd "same PR does not promote" json_is 'd["keys"][0]["would_promote"] is False'
run check --repo a/b --pr 2 --key k
assert_cmd "second distinct PR promotes" json_is 'd["keys"][0]["would_promote"] is True and d["keys"][0]["prs_before"] == [1]'

rec --pr 1 --key k
assert_cmd "re-recording the same PR adds no PR" json_is 'd["distinct_prs"] == 1'

run check --repo a/c --pr 2 --key k
assert_cmd "another repo is isolated" json_is 'd["keys"][0]["prs_before"] == [] and d["keys"][0]["would_promote"] is False'

rec --pr 2 --key k --promoted
assert_cmd "promoted record reports promoted" json_is 'd["state"] == "promoted" and d["distinct_prs"] == 2'
run check --repo a/b --pr 3 --key k
assert_cmd "promoted key never promotes again" json_is 'd["keys"][0]["would_promote"] is False and d["keys"][0]["state"] == "promoted"'

rec --pr 1 --key k2
rec --pr 2 --key k2 --declined
run check --repo a/b --pr 3 --key k2
assert_cmd "declined key never promotes" json_is 'd["keys"][0]["would_promote"] is False and d["keys"][0]["state"] == "declined"'

old=$(python3 -c "from datetime import datetime,timedelta,timezone; print((datetime.now(timezone.utc)-timedelta(days=200)).strftime('%Y-%m-%dT%H:%M:%SZ'))")
printf '{"ts":"%s","repo":"a/b","pr":7,"key":"old-key","class":"finding","rule":"r","event":"seen"}\n' "$old" >>"$LEDGER"
printf 'not json\n' >>"$LEDGER"
run check --repo a/b --pr 8 --key old-key
assert_cmd "expired event is not counted" json_is 'd["keys"][0]["prs_before"] == []'
run list --repo a/b
assert_cmd "malformed line is skipped and counted" json_is 'd["skipped_lines"] == 1 and [p["key"] for p in d["patterns"]] == ["k", "k2"]'
rec --pr 9 --key k3
assert_cmd "record prunes the expired and malformed lines" json_is 'd["pruned"] == 2'
assert_cmd "expired event is gone from the file" bash -c "! grep -q old-key '$LEDGER' && ! grep -q 'not json' '$LEDGER'"

days_ago() { python3 -c "import sys; from datetime import datetime,timedelta,timezone; print((datetime.now(timezone.utc)-timedelta(days=int(sys.argv[1]))).strftime('%Y-%m-%dT%H:%M:%SZ'))" "$1"; }
seed() { printf '{"ts":"%s","repo":"a/b","pr":%s,"key":"kept-key","class":"convention","rule":"r","event":"%s"}\n' "$(days_ago "$1")" "$2" "$3" >>"$LEDGER"; }
seed 190 20 seen
seed 190 20 promoted
seed 100 21 seen
rec --pr 22 --key kept-key
run check --repo a/b --pr 23 --key kept-key
assert_cmd "a promotion outlives its TTL while the key keeps recurring" json_is 'd["keys"][0]["state"] == "promoted" and d["keys"][0]["would_promote"] is False and d["keys"][0]["prs_before"] == [21, 22]'
assert_cmd "record keeps that promotion in the file" grep -q '"pr":20,"key":"kept-key".*"event":"promoted"' "$LEDGER"

run record --repo Owner/Repo --pr 30 --key case-key --class finding --rule r
run check --repo owner/repo --pr 31 --key case-key
assert_cmd "repo names match case-insensitively" json_is 'd["repo"] == "owner/repo" and d["keys"][0]["prs_before"] == [30]'

assert_cmd "invalid key exits 2" exits 2 check --repo a/b --pr 1 --key Bad_Key
assert_cmd "multi-line rule exits 2" exits 2 record --repo a/b --pr 1 --key k --class finding --rule $'one\ntwo'
assert_cmd "201-character rule exits 2" exits 2 record --repo a/b --pr 1 --key k --class finding --rule "$(printf 'x%.0s' {1..201})"
assert_cmd "repo without a slash exits 2" exits 2 list --repo ab
assert_cmd "pr 0 exits 2" exits 2 check --repo a/b --pr 0 --key k
assert_cmd "promoted with declined exits 2" exits 2 record --repo a/b --pr 1 --key k --class finding --rule r --promoted --declined
assert_cmd "ttl-days 0 exits 2" exits 2 list --repo a/b --ttl-days 0
assert_cmd "carriage return in rule exits 2" exits 2 record --repo a/b --pr 1 --key k --class finding --rule $'one\rtwo'
assert_cmd "61-character key exits 2" exits 2 check --repo a/b --pr 1 --key "$(printf 'a%.0s' {1..61})"
rm -f "$LEDGER" && mkdir "$LEDGER"
assert_cmd "a ledger path that cannot be written exits 1" exits 1 record --repo a/b --pr 1 --key k --class finding --rule r
run record --repo a/b --pr 1 --key k --class finding --rule r
assert_cmd "the write failure is reported, not a traceback" bash -c "grep -q '^review-pattern-ledger: ' '$TMP/err' && ! grep -q Traceback '$TMP/err'"
rmdir "$LEDGER"

KB_UPDATE="$ROOT/.claude/commands/nase/kb-update.md"
KB_INTAKE="$ROOT/.claude/docs/kb-intake.md"
OUTPUT="$ROOT/.claude/docs/discuss-pr-output.md"
assert_contains "kb-update names --approved-intake" "$KB_UPDATE" "--approved-intake"
assert_contains "kb-update points to the pre-approved drain" "$KB_UPDATE" "kb-intake.md -> Pre-approved drain"
assert_cmd "kb-update stays inside its 12000-byte budget" test "$(wc -c <"$KB_UPDATE")" -le 12000
assert_contains "kb-intake defines the pre-approved drain" "$KB_INTAKE" "## Pre-approved drain"
assert_contains "kb-intake scopes the drain to per-review files" "$KB_INTAKE" "kb-intake-*-pr-*.md"
assert_contains "kb-intake names discuss-pr as a source" "$KB_INTAKE" "discuss-pr"
assert_contains "the kb-intake candidate offers medium or low" "$KB_INTAKE" "- Confidence: {medium | low} ({tier})"
assert_cmd "no KB entry template offers high confidence" bash -c "grep -rnE 'Confidence:(\*\*)? *[{]?([a-z]+ *[|] *)*high *([|}]|\$)' '$ROOT/.claude/docs' '$ROOT/.claude/commands'; [[ \$? -eq 1 ]]"
assert_contains "discuss-pr has the KB capture step" "$OUTPUT" "## Step 8.5 - KB capture"
assert_contains "discuss-pr checks the pattern ledger" "$OUTPUT" "review-pattern-ledger.py check"
assert_cmd "discuss-pr no longer writes KB without asking" bash -c "! grep -Fq 'do **not** ask first' '$OUTPUT'"
assert_contains "discuss-pr passes the PR-derived rule in single quotes" "$OUTPUT" "--rule '{rule}'"
assert_cmd "discuss-pr never double-quotes the rule" bash -c "! grep -Fq -- '--rule \"{rule}\"' '$OUTPUT'"
assert_contains "a one-candidate KB question still has two options" "$OUTPUT" 'with one candidate, add a `None` option'

printf '\n%d failed\n' "$failures"
[[ $failures -eq 0 ]]
