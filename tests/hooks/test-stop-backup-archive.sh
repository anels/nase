#!/usr/bin/env bash
# Regression tests for .claude/hooks/stop-backup.sh retention and its minimum-interval
# throttle.
#
# Run from repo root:  bash tests/hooks/test-stop-backup-archive.sh
# Exit 0 = all tests pass, exit N = N failures.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-stop-backup-safety-helpers.sh
source "$ROOT/tests/lib/test-stop-backup-safety-helpers.sh"

# --- retention: a count clause bounds what a single day can leave behind ---------------
repo="$fixture/retention-repo"
target="$fixture/retention-backups"
make_repo "$repo"
mkdir -p "$target"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_retention: days:30,count:2\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
today=$(date +%Y%m%d)
for stamp in 000001 000002 000003 000004; do
  printf 'placeholder\n' > "$target/nase-backup-${today}-${stamp}.zip"
done
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "combined retention run succeeds" 0 "$rc" "$out"
assert_exit "count clause caps same-day archives" 2 "$(count_archives "$target")" "$out"

# An unusable value must not fall back to a default that could delete archives the
# user chose to keep, so the run warns and skips cleanup.
repo="$fixture/retention-invalid-repo"
target="$fixture/retention-invalid-backups"
make_repo "$repo"
mkdir -p "$target"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_retention: weeks:4\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "unusable retention policy still backs up" 0 "$rc" "$out"
assert_output_contains "unusable retention policy warns" "$out" "invalid retention clause"
assert_output_contains "unusable retention policy skips cleanup" "$out" "no usable retention clause in 'weeks:4' - retention cleanup skipped for this run"

# A zero count would delete the archive that was just published. Treat it as
# unusable input and skip cleanup for the run.
repo="$fixture/retention-zero-repo"
target="$fixture/retention-zero-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_retention: count:0\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "zero retention count still backs up" 0 "$rc" "$out"
assert_output_contains "zero retention count warns" "$out" "invalid retention clause"
assert_exit "zero retention count cannot delete the new archive" 1 "$(count_archives "$target")" "$out"

# --- a frozen clock: cases that depend on the exact second or day ----------------------
# The hook reads the time in Python, so the clock is frozen there. Only time.sleep moves it.
clockdir="$fixture/frozen-clock"
mkdir -p "$clockdir"
cat > "$clockdir/sitecustomize.py" <<'PY'
import datetime
import time

_slept = 0


class _FrozenClock(datetime.datetime):
    @classmethod
    def now(cls, tz=None):
        return cls(2030, 1, 20, 3, 4, 5, tzinfo=tz) + datetime.timedelta(seconds=_slept)


def _sleep(seconds):
    global _slept
    _slept += seconds


datetime.datetime = _FrozenClock
time.sleep = _sleep
PY

# The name for this second is taken: the older archive stays, and the backup gets the next.
repo="$fixture/same-second-collision-repo"
target="$fixture/same-second-collision-backups"
make_repo "$repo"
mkdir -p "$target"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'older archive\n' > "$target/nase-backup-20300120-030405.zip"
out=$(cd "$repo" && PYTHONPATH="$clockdir" PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "same-second collision still publishes" 0 "$rc" "$out"
assert_exit "same-second collision keeps the older archive" "older archive" \
  "$(cat "$target/nase-backup-20300120-030405.zip")" "$out"
assert_exit "same-second collision takes the next free second" 1 \
  "$(find "$target" -name 'nase-backup-20300120-030406.zip' | wc -l | tr -d ' ')" "$out"

# Another writer takes the name while this run is still archiving.
repo="$fixture/late-collision-repo"
target="$fixture/late-collision-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
latebin="$fixture/latebin"
mkdir -p "$latebin"
cp "$fakebin/7z" "$latebin/7z"
cat > "$latebin/zip" <<SH
#!/usr/bin/env bash
printf 'other writer\n' > "$target/nase-backup-20300120-030405.zip"
exec "$fakebin/zip" "\$@"
SH
chmod +x "$latebin/zip"
out=$(cd "$repo" && PYTHONPATH="$clockdir" PATH="$latebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "a name taken during the archive step fails the run" 1 "$rc" "$out"
assert_output_contains "a name taken during the archive step is reported" "$out" \
  "validated backup snapshot could not be published"
assert_exit "a name taken during the archive step keeps the other file" "other writer" \
  "$(cat "$target/nase-backup-20300120-030405.zip")" "$out"

# The oldest day that days:N keeps is N days ago.
repo="$fixture/retention-boundary-repo"
target="$fixture/retention-boundary-backups"
make_repo "$repo"
mkdir -p "$target"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_retention: days:10\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
for day in 20300109 20300110 20300119; do
  printf 'placeholder\n' > "$target/nase-backup-$day-000000.zip"
done
out=$(cd "$repo" && PYTHONPATH="$clockdir" PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "retention boundary run succeeds" 0 "$rc" "$out"
assert_exit "days:10 deletes day 11 and keeps day 10" \
  "nase-backup-20300110-000000.zip nase-backup-20300119-000000.zip nase-backup-20300120-030405.zip " \
  "$(cd "$target" && printf '%s ' nase-backup-*.zip)" "$out"

# --- minimum-interval throttle --------------------------------------------------------
# `Stop` fires once per assistant turn, so a working session reaches the hook every few
# minutes with genuinely changed content that dedup cannot suppress. These cases pin that
# the throttle bounds that rate, and that it never leaves a target with no archive.
repo="$fixture/throttle-repo"
target="$fixture/throttle-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
# No throttle key: the production default (30 minutes) has to apply.
printf '# Workspace Config\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "throttle default seed backup succeeds" 0 "$rc" "$out"
assert_exit "throttle default published one archive" 1 "$(count_archives "$target")" "$out"

sleep 1
printf 'changed content\n' > "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "throttled rerun succeeds" 0 "$rc" "$out"
assert_output_contains "throttled rerun reports the throttle" "$out" "throttled (backup_min_interval_minutes: 30)"
assert_exit "throttled rerun published no second archive" 1 "$(count_archives "$target")" "$out"

# The throttle is anchored on the newest archive, not on a state file: once every
# archive has aged past the window, the next run must publish again.
latest_archive=$(ls -1 "$target"/nase-backup-*.zip | sort | tail -1)
mv "$latest_archive" "$target/nase-backup-20000101-000000.zip"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "aged-out archive lifts the throttle" 0 "$rc" "$out"
assert_exit "aged-out archive got a replacement" 2 "$(count_archives "$target")" "$out"

# An empty target has no interval to be too soon after. The throttle must never be
# the reason a configured target holds no backup at all.
repo="$fixture/throttle-empty-repo"
target="$fixture/throttle-empty-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf '# Workspace Config\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "empty target backs up despite the default throttle" 0 "$rc" "$out"
assert_exit "empty target gained an archive" 1 "$(count_archives "$target")" "$out"

# An unparsable interval must warn and fall back, not silently disable the throttle.
repo="$fixture/throttle-invalid-repo"
target="$fixture/throttle-invalid-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_min_interval_minutes: half-hour\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "invalid throttle interval still backs up" 0 "$rc" "$out"
assert_output_contains "invalid throttle interval warns" "$out" "invalid backup_min_interval_minutes"
sleep 1
printf 'changed again\n' > "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "invalid throttle interval falls back to the default" 0 "$rc" "$out"
assert_exit "invalid throttle interval did not disable throttling" 1 "$(count_archives "$target")" "$out"

# A configured interval must take effect. A fixture that lost nase_config.py reads
# nothing and runs on the 30 minute default, so only the configured number in the
# throttle message proves the script ran.
repo="$fixture/throttle-configured-repo"
target="$fixture/throttle-configured-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_min_interval_minutes: 7\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "configured interval seed backup succeeds" 0 "$rc" "$out"
sleep 1
printf 'changed content\n' > "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "configured interval rerun succeeds" 0 "$rc" "$out"
assert_output_contains "configured interval takes effect" "$out" "throttled (backup_min_interval_minutes: 7)"

# A conflicting duplicate or a key outside the top level must fall back to the default
# interval with a WARNING, never to the first entry or a silent default.
repo="$fixture/throttle-conflict-repo"
target="$fixture/throttle-conflict-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_min_interval_minutes: 0\nbackup_min_interval_minutes: 5\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "conflicting interval still backs up" 0 "$rc" "$out"
assert_output_contains "conflicting interval warns" "$out" "backup_min_interval_minutes is ambiguous in workspace/config.md"
sleep 1
printf 'changed content\n' > "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
assert_output_contains "conflicting interval falls back to the default" "$out" "throttled (backup_min_interval_minutes: 30)"

repo="$fixture/throttle-misplaced-repo"
target="$fixture/throttle-misplaced-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf '## Backup\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "misplaced interval still backs up" 0 "$rc" "$out"
assert_output_contains "misplaced interval warns" "$out" "backup_min_interval_minutes is set outside the top level of workspace/config.md"
sleep 1
printf 'changed content\n' > "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
assert_output_contains "misplaced interval falls back to the default" "$out" "throttled (backup_min_interval_minutes: 30)"

# --- retention fails closed on a value the hook cannot trust --------------------------
# Seeding 102 archives separates a skip from the count:100 default: the default would
# delete the 3 oldest of the 103 that exist after the run, a skip deletes none.
seed_archives() {
  local dir="$1" n="$2" i
  mkdir -p "$dir"
  for ((i = 1; i <= n; i++)); do
    printf 'placeholder\n' > "$dir/nase-backup-$(date +%Y%m%d)-$(printf '%06d' "$i").zip"
  done
}

repo="$fixture/retention-skip-repo"
target="$fixture/retention-skip-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
seed_archives "$target" 102
printf 'backup_retention: weeks:4\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "skipped retention still backs up" 0 "$rc" "$out"
assert_exit "skipped retention removed none of the 102 seeded archives" 103 "$(count_archives "$target")" "$out"
assert_output_contains "skipped retention is recorded in .backup-status" "$(cat "$repo/workspace/logs/.backup-status")" "retention cleanup skipped for this run"

repo="$fixture/retention-configured-repo"
target="$fixture/retention-configured-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
seed_archives "$target" 102
printf 'backup_retention: count:50\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "configured retention backs up" 0 "$rc" "$out"
assert_exit "configured retention count takes effect" 50 "$(count_archives "$target")" "$out"

repo="$fixture/retention-conflict-repo"
target="$fixture/retention-conflict-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
seed_archives "$target" 102
printf 'backup_retention: count:5\nbackup_retention: count:6\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "conflicting retention still backs up" 0 "$rc" "$out"
assert_output_contains "conflicting retention warns" "$out" "backup_retention is ambiguous in workspace/config.md"
assert_output_contains "conflicting retention skips cleanup" "$out" "retention cleanup skipped for this run"
assert_exit "conflicting retention removed no archive" 103 "$(count_archives "$target")" "$out"

repo="$fixture/retention-misplaced-repo"
target="$fixture/retention-misplaced-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
seed_archives "$target" 102
printf 'backup_min_interval_minutes: 0\n## Backup\nbackup_retention: count:5\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "misplaced retention still backs up" 0 "$rc" "$out"
assert_output_contains "misplaced retention warns" "$out" "backup_retention is set outside the top level of workspace/config.md"
assert_output_contains "misplaced retention skips cleanup" "$out" "retention cleanup skipped for this run"
assert_exit "misplaced retention removed no archive" 103 "$(count_archives "$target")" "$out"

# --- retention never prunes on behalf of an archive that lost most of its content ----
# A gutted workspace still produces a valid zip. Pruning after publishing it deleted
# every good archive older than the window.
seed_sized() {
  local dir="$1" bytes="$2" day
  mkdir -p "$dir"
  for day in 01 02 03 04 05; do
    head -c "$bytes" /dev/zero > "$dir/nase-backup-200001${day}-000000.zip"
  done
}

for policy in days:7 count:2; do
  repo="$fixture/retention-shrink-${policy%%:*}-repo"
  target="$fixture/retention-shrink-${policy%%:*}-backups"
  make_repo "$repo"
  printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
  seed_sized "$target" 2000000
  printf 'backup_retention: %s\nbackup_min_interval_minutes: 0\n' "$policy" > "$repo/workspace/config.md"
  out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "shrunken backup is still published ($policy)" 0 "$rc" "$out"
  assert_exit "shrunken backup deletes none of the larger archives ($policy)" 6 "$(count_archives "$target")" "$out"
  assert_output_contains "shrunken backup says why cleanup was skipped ($policy)" "$out" "retention cleanup skipped"
done

repo="$fixture/retention-healthy-repo"
target="$fixture/retention-healthy-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
seed_sized "$target" 12
printf 'backup_retention: days:7\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "full-size backup still prunes by age" 1 "$(count_archives "$target")" "$out"

# --- a value that int() or a date cannot hold must not stop the backup -----------------
repo="$fixture/retention-huge-days-repo"
target="$fixture/retention-huge-days-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
seed_sized "$target" 12
printf 'backup_retention: days:99999999999\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "a days value beyond the calendar still backs up" 0 "$rc" "$out"
assert_exit "a days value beyond the calendar keeps every archive" 6 "$(count_archives "$target")" "$out"

# U+00B2, spelled as bytes: isdigit() accepts it and int() does not.
superscript_two=$(printf '\xc2\xb2')
repo="$fixture/retention-superscript-repo"
target="$fixture/retention-superscript-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_retention: count:%s\nbackup_min_interval_minutes: 0\n' "$superscript_two" > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "a superscript retention count still backs up" 0 "$rc" "$out"
assert_exit "a superscript retention count gained an archive" 1 "$(count_archives "$target")" "$out"
assert_output_contains "a superscript retention count warns" "$out" "invalid retention clause 'count:$superscript_two'"

repo="$fixture/throttle-superscript-repo"
target="$fixture/throttle-superscript-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_min_interval_minutes: %s\n' "$superscript_two" > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "a superscript throttle interval still backs up" 0 "$rc" "$out"
assert_exit "a superscript throttle interval gained an archive" 1 "$(count_archives "$target")" "$out"
assert_output_contains "a superscript throttle interval warns" "$out" "invalid backup_min_interval_minutes '$superscript_two'"

printf '\n--- %d pass, %d fail, %d skipped ---\n' "$pass" "$fail" "$skips"
exit "$fail"
