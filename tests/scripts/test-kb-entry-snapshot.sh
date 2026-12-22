#!/usr/bin/env bash
# Regression tests for .claude/scripts/kb-entry-snapshot.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/kb-entry-snapshot.py"
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

pass=0
fail=0

check() {
  local desc="$1" ok="$2" detail="${3:-}"
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  %s\n' "$desc" "$detail" >&2
  fi
}

KB="$FIXTURE/workspace/kb"
mkdir -p "$KB/projects" "$KB/general" "$KB/projects/verification"
cat > "$KB/projects/proj.md" <<'EOF'
# P

## Critical Constraints
- Never run the migration twice.
- Plain note in the constraints section.

## Key Files
- `src/a.py` is the entry.
- The cache must be warm or the build fails silently.
| Path | Note |
|---|---|
| `x/` | breaks if renamed |
```text
- never inside a fence
```
<!-- must not count: a comment -->

## Overview
- Purpose: a fixture overview line.
EOF
printf '# V\n\n## Known Gotchas\n- Never read this reserved file.\n' > "$KB/projects/verification/v.md"

entry_texts() {
  python3 -c '
import json, sys
for entry in json.load(open(sys.argv[1], encoding="utf-8"))["entries"]:
    print(entry["path"].rsplit("/", 1)[-1] + ":" + str(entry["line"]) + ":" + entry["text"])
' "$1" | tr -d '\r'
}

snap_out=$(python3 "$SCRIPT" snapshot --root "$FIXTURE" --out "$FIXTURE/before.json" 2>&1)
snap_rc=$?
check "snapshot exits 0" "$([ "$snap_rc" = 0 ] && echo 1 || echo 0)" "rc=$snap_rc $snap_out"
check "snapshot reports what it wrote" "$(grep -qF "4 entries from 1 file" <<< "$snap_out" && echo 1 || echo 0)" "$snap_out"
expected='proj.md:4:- Never run the migration twice.
proj.md:5:- Plain note in the constraints section.
proj.md:9:- The cache must be warm or the build fails silently.
proj.md:12:| `x/` | breaks if renamed |'
actual=$(entry_texts "$FIXTURE/before.json")
check "snapshot keeps protected-section lines and gotcha-worded lines only" "$([ "$actual" = "$expected" ] && echo 1 || echo 0)" "expected:
$expected
actual:
$actual"

cat > "$KB/projects/proj.md" <<'EOF'
# P

## Critical Constraints
- **Never** run the migration twice.

## Known Gotchas
- The cache must be warm or the build fails silently (`src/a.py:3`).

## Overview
- Purpose: a fixture overview line.
EOF
printf '# Other\n\n## Notes\n- Plain note in the constraints section.\n' > "$KB/general/other.md"

diff_out=$(python3 "$SCRIPT" diff --root "$FIXTURE" --before "$FIXTURE/before.json" 2>&1)
diff_rc=$?
check "diff fails when an entry is lost" "$([ "$diff_rc" = 1 ] && echo 1 || echo 0)" "rc=$diff_rc $diff_out"
check "diff names the lost entry" "$(grep -qF 'proj.md:12' <<< "$diff_out" && grep -qF 'breaks if renamed' <<< "$diff_out" && echo 1 || echo 0)" "$diff_out"
check "diff counts a moved, reformatted, or extended entry as surviving" "$(grep -qF '3 survived, 1 lost, 0 accepted' <<< "$diff_out" && echo 1 || echo 0)" "$diff_out"

lost_id=$(python3 "$SCRIPT" diff --root "$FIXTURE" --before "$FIXTURE/before.json" --json 2>/dev/null \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["lost"][0]["id"])' | tr -d '\r')
printf '# reviewed\n%s inventory row; the repo layout shows it\n' "$lost_id" > "$FIXTURE/accept.txt"
accepted_out=$(python3 "$SCRIPT" diff --root "$FIXTURE" --before "$FIXTURE/before.json" --accept-lost "$FIXTURE/accept.txt" 2>&1)
accepted_rc=$?
check "diff passes when every lost entry has a reason" "$([ "$accepted_rc" = 0 ] && echo 1 || echo 0)" "rc=$accepted_rc $accepted_out"
check "diff reports the accepted entry" "$(grep -qF '3 survived, 0 lost, 1 accepted' <<< "$accepted_out" && echo 1 || echo 0)" "$accepted_out"

printf '%s\n' "$lost_id" > "$FIXTURE/bad-accept.txt"
bad_out=$(python3 "$SCRIPT" diff --root "$FIXTURE" --before "$FIXTURE/before.json" --accept-lost "$FIXTURE/bad-accept.txt" 2>&1)
bad_rc=$?
check "an accepted id without a reason is a usage error" "$([ "$bad_rc" = 2 ] && grep -qF 'needs a reason' <<< "$bad_out" && echo 1 || echo 0)" "rc=$bad_rc $bad_out"

printf 'deadbeef0000 not in the snapshot\n' > "$FIXTURE/unknown-accept.txt"
unknown_out=$(python3 "$SCRIPT" diff --root "$FIXTURE" --before "$FIXTURE/before.json" --accept-lost "$FIXTURE/unknown-accept.txt" 2>&1)
unknown_rc=$?
check "an accepted id the snapshot does not hold is a usage error" "$([ "$unknown_rc" = 2 ] && grep -qF 'deadbeef0000' <<< "$unknown_out" && echo 1 || echo 0)" "rc=$unknown_rc $unknown_out"

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"

if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
