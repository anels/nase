#!/usr/bin/env bash
# SessionEnd gives all of its hooks at most 60s, so the registered backup command must
# hand the work to a detached process and return before the backup has finished.
#
# Run from repo root:  bash tests/hooks/test-stop-backup-detach.sh

set -uo pipefail
# The hook prefers NASE_ROOT to the repo it runs in. Never inherit a real workspace.
unset NASE_ROOT

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
source "$ROOT/tests/lib/stage-scripts.sh"
failures=0
source "$ROOT/tests/lib/assert.sh"

fixture=$(mktemp -d)
# Let a still-running backup finish before its tree is removed.
trap ': > "$fixture/release"; rm -rf "$fixture" 2>/dev/null || { sleep 5; rm -rf "$fixture"; }' EXIT

repo="$fixture/repo"
target="$fixture/backups/nase"
mkdir -p "$repo/.claude/hooks" "$repo/.claude/scripts" "$repo/tests" "$repo/workspace" "$target"
git -C "$repo" init -q
cp "$ROOT/.claude/hooks/stop-backup.sh" "$repo/.claude/hooks/"
cp "$ROOT/.claude/hooks/stop-backup.py" "$repo/.claude/hooks/"
stage_hook_lib "$repo"
stage_scripts "$repo/.claude/scripts" verify-bundle.py commit-log-append.py nase_log.py nase_config.py nase_script.py
for script in hook-dispatch.sh detach-run.py; do
  if [ -f "$ROOT/.claude/scripts/$script" ]; then
    cp "$ROOT/.claude/scripts/$script" "$repo/.claude/scripts/"
  fi
done
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf '# Workspace Context\n' > "$repo/workspace/context.md"
printf 'backup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"

# The scan is the backup's first slow step. This wrapper holds the run until released,
# then hands over to the real scanner, which also produces the snapshot manifest.
cp "$ROOT/tests/check-local-sensitive-artifacts.sh" "$repo/tests/real-scan.sh"
cat > "$repo/tests/check-local-sensitive-artifacts.sh" <<SH
#!/usr/bin/env bash
: > "$fixture/scan-entered"
for _ in \$(seq 40); do
  [ -e "$fixture/release" ] && break
  sleep 0.5
done
: > "$fixture/release"
exec bash "$repo/tests/real-scan.sh" "\$@"
SH

wait_for() {
  local seconds="$1" deadline
  shift
  deadline=$((SECONDS + seconds))
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.3
  done
}
has_archive() { compgen -G "$target/nase-backup-*.zip" > /dev/null; }
logged_created() { grep -q '\[OK\] created ' "$repo/workspace/logs/.backup-status" 2>/dev/null; }

marker="$repo/.nase-locks/backup-running"
registered=$(jq -r '.hooks.SessionEnd[0].hooks[0].command' "$ROOT/.claude/settings.json" | tr -d '\r')
(cd "$repo" && printf '{}' | CLAUDE_PROJECT_DIR="$repo" NASE_ROOT="$repo" bash -c "$registered") \
  > "$fixture/hook.out" 2>&1
rc=$?
assert_cmd "registered SessionEnd command exits 0" test "$rc" = 0
if has_archive || logged_created; then
  fail "registered SessionEnd command returns before the backup finishes"
else
  pass "registered SessionEnd command returns before the backup finishes"
fi
assert_cmd "the detached run reaches the backup work" wait_for 30 test -e "$fixture/scan-entered"
assert_cmd "a run in progress is recorded" test -s "$marker"
: > "$fixture/release"
assert_cmd "the detached run logs a created archive" wait_for 120 logged_created
assert_cmd "the detached run publishes the archive" has_archive
assert_cmd "a finished run clears its record" wait_for 30 test ! -e "$marker"

# A restore can move workspace/ aside while a detached backup is still running.
cat > "$repo/tests/check-local-sensitive-artifacts.sh" <<SH
#!/usr/bin/env bash
mkdir -p "$repo/.nase-restore"
printf '{}\n' > "$repo/.nase-restore/transaction.json"
mv "$repo/workspace" "$fixture/workspace-aside"
exit 1
SH
(cd "$repo" && NASE_ROOT="$repo" bash .claude/hooks/stop-backup.sh) > "$fixture/mid.out" 2>&1
assert_cmd "the restore fixture moved workspace/ aside" test -d "$fixture/workspace-aside"
assert_cmd "a backup running into a restore does not recreate workspace/" test ! -e "$repo/workspace"

[ "$failures" -eq 0 ] || exit 1
