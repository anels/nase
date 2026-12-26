#!/usr/bin/env bash
# Regression test for the stop-backup entry shim: it fails open with a visible
# message when the runtime or the Python body is missing.
set -uo pipefail
# The hook prefers NASE_ROOT to the repo it runs in. Never inherit a real workspace.
unset NASE_ROOT

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

repo="$TMPROOT/repo"
mkdir -p "$repo/.claude/hooks" "$repo/workspace"
cp "$ROOT/.claude/hooks/stop-backup.sh" "$repo/.claude/hooks/"
cp "$ROOT/.claude/hooks/stop-backup.py" "$repo/.claude/hooks/"
git -C "$repo" init -q

# date and mkdir only: no python3, so the shim must skip visibly.
limitedbin="$TMPROOT/limitedbin"
mkdir -p "$limitedbin"
for tool in date mkdir; do
  # A wrapper with an absolute shebang keeps the real binary's DLL search intact
  # (a copied MSYS .exe cannot find msys-2.0.dll) and works on POSIX too.
  printf '#!%s\nexec "%s" "$@"\n' "$BASH" "$(command -v "$tool")" >"$limitedbin/$tool"
  chmod +x "$limitedbin/$tool"
done

# Absolute bash: the restricted PATH below must not decide how the shim starts.
(cd "$repo" && PATH="$limitedbin" NASE_ROOT="$repo" "$BASH" .claude/hooks/stop-backup.sh) \
  >"$TMPROOT/missing.out" 2>&1
rc=$?
[[ "$rc" == 0 ]] && pass "missing python3 exits 0 (fail open)" || fail "missing python3 exits 0 (rc=$rc)"
assert_contains "missing python3 is announced" "$TMPROOT/missing.out" "python3 is required"
if grep -q "python3 is required" "$repo/workspace/logs/.backup-status" 2>/dev/null; then
  pass "missing python3 is recorded in the backup status"
else
  fail "missing python3 is recorded in the backup status"
fi

# No root to write the status into: message only.
rm -rf "$repo/workspace/logs"
(cd "$repo" && PATH="$limitedbin" "$BASH" .claude/hooks/stop-backup.sh) >"$TMPROOT/noroot.out" 2>&1
if [ ! -e "$repo/workspace/logs/.backup-status" ]; then
  pass "no root writes no status"
else
  fail "no root writes no status"
fi

# An interrupted restore owns workspace/: do not recreate it.
mkdir -p "$repo/.nase-restore"
printf '{}\n' >"$repo/.nase-restore/transaction.json"
(cd "$repo" && PATH="$limitedbin" NASE_ROOT="$repo" "$BASH" .claude/hooks/stop-backup.sh) >"$TMPROOT/restore.out" 2>&1
if [ ! -e "$repo/workspace/logs/.backup-status" ]; then
  pass "a pending restore writes no status"
else
  fail "a pending restore writes no status"
fi
rm -rf "$repo/.nase-restore"

rm "$repo/.claude/hooks/stop-backup.py"
(cd "$repo" && NASE_ROOT="$repo" bash .claude/hooks/stop-backup.sh) >"$TMPROOT/body.out" 2>&1
rc=$?
[[ "$rc" == 0 ]] && pass "missing body exits 0 (fail open)" || fail "missing body exits 0 (rc=$rc)"
assert_contains "missing body is announced" "$TMPROOT/body.out" "stop-backup.py is missing"

if (( failures > 0 )); then
  printf '\n%d stop-backup entry assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nAll stop-backup entry tests passed.\n'
