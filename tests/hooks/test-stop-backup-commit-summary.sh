#!/usr/bin/env bash
# Pins the three outcomes of the commit-summary phase of .claude/hooks/stop-backup.py
# that no other stop-backup test asserts as positive output: the summary is appended,
# a rerun with no new commit leaves it unchanged, and a configured repo path that does
# not exist is skipped with a warning.
#
# Run from repo root:  bash tests/hooks/test-stop-backup-commit-summary.sh
# Exit 0 = all tests pass, exit N = N failures.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-stop-backup-safety-helpers.sh
source "$ROOT/tests/lib/test-stop-backup-safety-helpers.sh"

run_hook() {
  (cd "$1" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
}

repo="$fixture/summary-repo"
target="$fixture/summary-backups"
commit_repo="$fixture/summary-source"
make_repo "$repo"
mkdir -p "$repo/workspace/logs" "$commit_repo"
git -C "$commit_repo" init -q
git -C "$commit_repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m "add feature"
short_hash=$(git -C "$commit_repo" rev-parse HEAD | cut -c1-7)
printf 'backup-target=%s\nSourceRepo=%s\n' "$target" "$commit_repo" > "$repo/.local-paths"

out=$(run_hook "$repo")
rc=$?
assert_exit "first run with a commit made today succeeds" 0 "$rc" "$out"
assert_output_contains "first run reports the appended commit summary" "$out" "appended commit summary in"
summary_log=$(cat "$repo/workspace/logs/$(date +%Y-%m-%d).md" 2>/dev/null)
assert_output_contains "daily log names the repo" "$summary_log" "**[summary-source]**"
assert_output_contains "daily log lists the short hash and the subject" "$summary_log" "$short_hash add feature"

out=$(run_hook "$repo")
rc=$?
assert_exit "rerun with no new commit succeeds" 0 "$rc" "$out"
assert_output_contains "rerun reports the summary unchanged" "$out" "commit summary unchanged - skipping"

repo="$fixture/missing-path-repo"
target="$fixture/missing-path-backups"
make_repo "$repo"
printf 'backup-target=%s\nSourceRepo=%s\n' "$target" "$fixture/no-such-repo" > "$repo/.local-paths"
out=$(run_hook "$repo")
rc=$?
assert_exit "a configured repo path that does not exist does not fail the run" 0 "$rc" "$out"
assert_output_contains "a missing repo path is skipped with a warning" "$out" "configured repo path not found, skipping commit summary"

printf '\n--- %d pass, %d fail, %d skipped ---\n' "$pass" "$fail" "$skips"
exit "$fail"
