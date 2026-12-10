#!/usr/bin/env bash
# Regression tests for .claude/hooks/stop-backup.sh locking, publishing, snapshot
# contents, cleanup, and target path guards.
#
# Run from repo root:  bash tests/hooks/test-stop-backup-locks.sh
# Exit 0 = all tests pass, exit N = N failures.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-stop-backup-safety-helpers.sh
source "$ROOT/tests/lib/test-stop-backup-safety-helpers.sh"

# A concurrent owner creates the lock dir before it writes its pid. A run that lands in
# that window must treat the lock as held, not delete it as stale and race the owner.
repo="$fixture/lock-window-repo"
target="$fixture/lock-window-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
mkdir -p "$target/.backup-lock"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "fresh lock without a pid skips the run" 0 "$rc" "$out"
assert_output_contains "fresh lock without a pid is reported as in progress" "$out" "another backup is already in progress"
lock_present=no
[ -d "$target/.backup-lock" ] && lock_present=yes
assert_output_contains "fresh lock without a pid is left in place" "$lock_present" "yes"
assert_exit "fresh lock without a pid publishes no archive" 0 "$(count_archives "$target")" "$out"

# The same lock dir left behind by a run that died before writing its pid is stale.
touch -t "$(date -v-5M +%Y%m%d%H%M.%S 2>/dev/null || date -d '-5 minutes' +%Y%m%d%H%M.%S)" "$target/.backup-lock"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "old lock without a pid is recovered" 0 "$rc" "$out"
assert_output_contains "old lock without a pid is reported stale" "$out" "removing stale backup lock"
assert_exit "old lock without a pid lets the backup publish" 1 "$(count_archives "$target")" "$out"

# Several runs that all see the same dead owner must not each reclaim the lock. The harness
# runs the hook's own lock block (cut out by markers) in parallel and counts the runs that
# hold the lock at the same time. rm -rf then mkdir lets two of them in. A run that takes the
# lock after the first holder released it is legal, so a late starter on a slow CI runner
# must not count: each holder claims a "held" marker for its whole hold, and a failed claim
# means two holders overlapped.
lock_block_script() {
  local hook_file="$1" out_file="$2" tail_cmd="$3"
  {
    printf 'set -euo pipefail\nlog_status() { :; }\nTARGET="$1"\n'
    printf 'while [ ! -e "$TARGET/go" ]; do :; done\n'
    sed -n '/^LOCK_DIR=/,/^trap cleanup_backup EXIT/p' "$hook_file"
    printf '%s\n' "$tail_cmd"
  } > "$out_file"
}

lock_race_rounds_with_overlap() { # <script> <rounds> [stale|free]
  local acq="$1" rounds="$2" start="${3:-stale}" bad=0 t n dead
  for _ in $(seq "$rounds"); do
    t=$(mktemp -d "$fixture/lock-race.XXXXXX")
    if [ "$start" = stale ]; then
      sleep 0 & dead=$!
      wait "$dead"
      mkdir "$t/.backup-lock"
      printf '%s\n' "$dead" > "$t/.backup-lock/pid"
    fi
    for _ in 1 2 3 4 5 6; do
      bash "$acq" "$t" >> "$t/out" 2>/dev/null &
    done
    sleep 0.2
    : > "$t/go"
    wait
    n=$(grep -c OVERLAP "$t/out" || true)
    [ "$n" -gt 0 ] && bad=$((bad + 1))
    rm -rf "$t"
  done
  printf '%s' "$bad"
}

acq_new="$fixture/lock-acq-new.sh"
# The marker is claimed with bash's exclusive create, so detection stays exact where mkdir is not.
lock_block_script "$HOOK" "$acq_new" 'if (set -C; : > "$TARGET/held") 2>/dev/null; then sleep 0.3; rm -f "$TARGET/held"; else echo OVERLAP; fi'
overlap_rounds=$(lock_race_rounds_with_overlap "$acq_new" 20)
assert_exit "concurrent stale-lock reclaim never admits two holders" 0 "$overlap_rounds" "rounds with >1 holder: $overlap_rounds"

# uutils mkdir before 0.11.0 (Ubuntu 26.04 ships it) checks that the path is absent, then reports
# success when the create fails on an existing directory, so two runs racing on one path can both
# exit 0. The stub widens that gap.
racy_mkdir_overlaps() { # <rounds> [stale|free]
  (
    mkdir() { [ ! -e "$1" ] || return 1; sleep 0.1; command mkdir "$1" 2>/dev/null || [ -d "$1" ]; }
    export -f mkdir
    lock_race_rounds_with_overlap "$acq_new" "$@"
  )
}
overlap_rounds=$(racy_mkdir_overlaps 5)
assert_exit "a non-exclusive mkdir never admits two holders" 0 "$overlap_rounds" "rounds with >1 holder: $overlap_rounds"

# With no lock to reclaim, every run races on the lock mkdir itself, so only the pid claim picks one.
overlap_rounds=$(racy_mkdir_overlaps 5 free)
assert_exit "a non-exclusive mkdir on a free lock admits one holder" 0 "$overlap_rounds" "rounds with >1 holder: $overlap_rounds"

# The race above only sometimes lands in the narrow windows, so each one is staged here.
# The probe runs the hook's own lock_is_stale; its second argument sets up the interleaving.
stale_probe="$fixture/lock-probe.sh"
{
  printf 'set -uo pipefail\nLOCK_DIR="$1/.backup-lock"\nLOCK_PID="$LOCK_DIR/pid"\n'
  sed -n '/^lock_is_stale()/,/^}/p' "$HOOK"
  printf 'eval "$2"\nif lock_is_stale; then echo stale; else echo held; fi\n'
} > "$stale_probe"
probe_lock() { # <setup snippet>
  local t
  t=$(mktemp -d "$fixture/lock-probe.XXXXXX")
  bash "$stale_probe" "$t" "$1" 2>&1
}
assert_output_contains "fresh lock with an unwritten pid is held" \
  "$(probe_lock 'mkdir "$LOCK_DIR"; : > "$LOCK_PID"')" "held"
assert_output_contains "old lock with an empty pid is stale" \
  "$(probe_lock 'mkdir "$LOCK_DIR"; : > "$LOCK_PID"; touch -t 200001010000 "$LOCK_DIR"')" "stale"
assert_output_contains "a lock released before the check is not reclaimed" "$(probe_lock ':')" "held"
assert_output_contains "a lock whose owner exits during the check is not reclaimed" \
  "$(probe_lock 'mkdir "$LOCK_DIR"; echo 4242 > "$LOCK_PID"; kill() { rm -rf "$LOCK_DIR"; return 1; }')" "held"
assert_output_contains "a dead owner that left its lock is stale" \
  "$(probe_lock 'mkdir "$LOCK_DIR"; echo 4242 > "$LOCK_PID"; kill() { return 1; }')" "stale"

# A reclaim mutex released between the failed claim and its age check may already belong
# to the next reclaimer, so it must not be removed.
acq_mutex="$fixture/lock-acq-mutex.sh"
lock_block_script "$HOOK" "$acq_mutex" 'true'
t=$(mktemp -d "$fixture/lock-mutex.XXXXXX")
: > "$t/go"
mkdir "$t/.backup-lock"
touch -t 200001010000 "$t/.backup-lock"
mutex="$t/.backup-lock.reclaim"
printf '1\n' > "$mutex"
out=$(
  stat() { case "$*" in *.reclaim) command rm -f "${@: -1}"; return 1 ;; esac; command stat "$@"; }
  rm() { case "$*" in *.reclaim) echo "removed the mutex" ;; *) command rm "$@" ;; esac; }
  export -f stat rm
  bash "$acq_mutex" "$t" 2>&1
)
assert_exit "a vanished reclaim mutex is not removed" "" "$out" "$out"
mutex_left_after_probe() {
  touch -t 200001010000 "$mutex"
  bash "$acq_mutex" "$t" >/dev/null 2>&1
  if [ -e "$mutex" ]; then echo present; else echo removed; fi
}
printf '1\n' > "$mutex"
assert_output_contains "an abandoned reclaim mutex is removed" "$(mutex_left_after_probe)" "removed"
# Earlier versions of the hook made the mutex a directory.
mkdir "$mutex"
assert_output_contains "an abandoned reclaim mutex directory is removed" "$(mutex_left_after_probe)" "removed"
# A fresh directory belongs to an older hook that is reclaiming right now.
mkdir "$mutex"
bash "$acq_mutex" "$t" >/dev/null 2>&1
state=reclaimed
[ -d "$mutex" ] && [ -d "$t/.backup-lock" ] && state=held
assert_output_contains "a fresh reclaim mutex directory holds the reclaim off" "$state" "held"
rmdir "$mutex"

# The exit trap must not delete a lock that another run has since taken over.
acq_own="$fixture/lock-acq-own.sh"
lock_block_script "$HOOK" "$acq_own" 'echo 4242 > "$LOCK_PID"'
t=$(mktemp -d "$fixture/lock-own.XXXXXX")
: > "$t/go"
bash "$acq_own" "$t" >/dev/null 2>&1
lock_present=no
[ -d "$t/.backup-lock" ] && lock_present=yes
assert_output_contains "exit trap leaves a lock that another pid owns" "$lock_present" "yes"
t=$(mktemp -d "$fixture/lock-own2.XXXXXX")
: > "$t/go"
acq_plain="$fixture/lock-acq-plain.sh"
lock_block_script "$HOOK" "$acq_plain" 'true'
bash "$acq_plain" "$t" >/dev/null 2>&1
lock_present=no
[ -d "$t/.backup-lock" ] && lock_present=yes
assert_output_contains "exit trap removes the lock its own run holds" "$lock_present" "no"

# --- .local-paths without a backup-target= line -------------------------------------
# grep exits 1 on no match; under pipefail that used to abort the script silently, so the
# "target path is empty" ERROR below it was unreachable and nothing ever got backed up.
repo="$fixture/no-target-line-repo"
make_repo "$repo"
printf 'Repo=%s\n' "$fixture/some-repo" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "missing backup-target line exits 1" 1 "$rc" "$out"
assert_output_contains "missing backup-target line reports the empty target" "$out" "backup target path is empty"

# --- NASE_ROOT exported by hook-dispatch.sh wins over the cwd's git toplevel ---------
repo="$fixture/nase-root-override-repo"
target="$fixture/nase-root-override-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
nongit="$fixture/nase-root-override-nongit"
mkdir -p "$nongit"
out=$(cd "$nongit" && NASE_ROOT="$repo" PATH="$fakebin:$SYSPATH" bash "$repo/.claude/hooks/stop-backup.sh" 2>&1)
rc=$?
assert_exit "NASE_ROOT override works from a non-git cwd" 0 "$rc" "$out"
assert_exit "NASE_ROOT override publishes into the overridden workspace's target" 1 "$(count_archives "$target")" "$out"
othergit="$fixture/nase-root-override-othergit"
mkdir -p "$othergit"
git -C "$othergit" init -q
out=$(cd "$othergit" && NASE_ROOT="$repo" PATH="$fakebin:$SYSPATH" bash "$repo/.claude/hooks/stop-backup.sh" 2>&1)
rc=$?
assert_exit "NASE_ROOT override beats a different git repo cwd" 0 "$rc" "$out"
if [ ! -e "$othergit/workspace" ]; then
  printf 'PASS  NASE_ROOT override leaves the cwd repo untouched\n'
  pass=$((pass + 1))
else
  printf 'FAIL  NASE_ROOT override wrote into the cwd repo\n' >&2
  fail=$((fail + 1))
fi

# --- a kill mid-publish must not leave a truncated nase-backup-*.zip -----------------
repo="$fixture/partial-publish-repo"
target="$fixture/partial-publish-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
killdir="$fixture/kill-before-rename"
mkdir -p "$killdir"
cat > "$killdir/sitecustomize.py" <<'PY'
import os
import signal

_rename = os.rename


def _kill_on_publish(src, dst, *args, **kwargs):
    if os.path.basename(str(src)).startswith(".nase-backup-"):
        # Windows has no SIGKILL; SIGTERM there is TerminateProcess, the same hard stop.
        os.kill(os.getpid(), getattr(signal, "SIGKILL", signal.SIGTERM))
    return _rename(src, dst, *args, **kwargs)


os.rename = _kill_on_publish
PY
out=$(cd "$repo" && PYTHONPATH="$killdir" PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "killed publish is reported as a failure" 1 "$rc" "$out"
assert_exit "killed publish leaves no nase-backup-*.zip" 0 "$(count_archives "$target")" "$out"
partials=$(find "$target" -maxdepth 1 -name '.nase-backup-*.partial' | wc -l | tr -d ' ')
assert_exit "killed publish leaves only a hidden .partial" 1 "$partials" "$out"
assert_exit "no unhidden partial name is visible to restore/retention globs" 0 \
  "$(ls -1 "$target"/nase-backup-* 2>/dev/null | wc -l | tr -d ' ')" "$out"

# The next run publishes normally, is not throttled by the debris, and keeps a young .partial.
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "run after a killed publish succeeds" 0 "$rc" "$out"
assert_exit "run after a killed publish publishes one archive" 1 "$(count_archives "$target")" "$out"
partials=$(find "$target" -maxdepth 1 -name '.nase-backup-*.partial' | wc -l | tr -d ' ')
assert_exit "a young .partial is kept" 1 "$partials" "$out"

# An old .partial is stale debris and is removed on the next run.
stale_partial=$(find "$target" -maxdepth 1 -name '.nase-backup-*.partial' | head -1)
touch -t "$(date -v-3H +%Y%m%d%H%M.%S 2>/dev/null || date -d '-3 hours' +%Y%m%d%H%M.%S)" "$stale_partial"
sleep 1
printf 'changed after partial\n' > "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "run with a stale .partial succeeds" 0 "$rc" "$out"
partials=$(find "$target" -maxdepth 1 -name '.nase-backup-*.partial' | wc -l | tr -d ' ')
assert_exit "a stale .partial is removed" 0 "$partials" "$out"

# --- commit summary display survives hex-like subjects and empty subjects ------------
# `substr($0, index($0,$2))` finds $2 inside the 40-char hash when the subject starts with
# a hex-like word ("add" sits inside the hash below), and prints the hash twice when the
# subject is empty.
repo="$fixture/hex-subject-repo"
target="$fixture/hex-subject-backups"
make_repo "$repo"
commit_repo="$fixture/hex-subject-source"
mkdir -p "$commit_repo"
git -C "$commit_repo" init -q
printf 'backup-target=%s\nsource=%s\n' "$target" "$commit_repo" > "$repo/.local-paths"
real_git=$(command -v git)
hexbin="$fixture/hexbin"
mkdir -p "$hexbin"
cat > "$hexbin/git" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "--format=%H %s" ]; then
    printf '%s\n' '1fadd5e0a1b2c3d4e5f60718293a4b5c6d7e8f90 add retry logic'
    printf '%s\n' 'abcdef0123456789abcdef0123456789abcdef01 '
    exit 0
  fi
done
exec "$real_git" "\$@"
SH
chmod +x "$hexbin/git"
out=$(cd "$repo" && PATH="$hexbin:$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "hex-like commit subject run succeeds" 0 "$rc" "$out"
hex_log=$(cat "$repo/workspace/logs/$(date +%Y-%m-%d).md" 2>/dev/null)
if grep -qxF '1fadd5e add retry logic' <<< "$hex_log"; then
  printf 'PASS  hex-like subject prints short hash then the full subject\n'
  pass=$((pass + 1))
else
  printf 'FAIL  hex-like subject garbled\n      log: %s\n' "$hex_log" >&2
  fail=$((fail + 1))
fi
if grep -Eq '^abcdef0 +$' <<< "$hex_log"; then
  printf 'PASS  empty subject prints the short hash once\n'
  pass=$((pass + 1))
else
  printf 'FAIL  empty subject line wrong\n      log: %s\n' "$hex_log" >&2
  fail=$((fail + 1))
fi

repo="$fixture/attribution-lines-repo"
target="$fixture/attribution-lines-backups"
commit_repo="$fixture/attribution-lines-source"
make_repo "$repo"
mkdir -p "$commit_repo"
git -C "$commit_repo" init -q
printf 'backup-target=%s\nSourceRepo=%s\nSourceRepo-ai-attribution=on\nOtherRepo-ai-attribution=off\n' \
  "$target" "$commit_repo" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "attribution switches in .local-paths do not break the run" 0 "$rc" "$out"
if grep -qF 'configured repo path not found' <<< "$out"; then
  printf 'FAIL  -ai-attribution lines were read as repo paths\n      out: %s\n' "$out" >&2
  fail=$((fail + 1))
else
  printf 'PASS  -ai-attribution lines are not read as repo paths\n'
  pass=$((pass + 1))
fi

# Top-level workspace/tmp is excluded when the snapshot is copied, not only when it is
# zipped, so a large scratch tree is never duplicated on every run. Nested tmp dirs and
# dotfiles still reach the archive.
cpbin="$fixture/cpbin"
mkdir -p "$cpbin"
cat > "$cpbin/zip" <<SH
#!/usr/bin/env bash
ls -A "\$PWD" > "\$SNAPSHOT_LS"
exec "$fakebin/zip" "\$@"
SH
chmod +x "$cpbin/zip"
install_7z_shim "$cpbin"
repo="$fixture/tmp-copy-repo"
target="$fixture/tmp-copy-backups"
make_repo "$repo"
mkdir -p "$repo/workspace/tmp" "$repo/workspace/logs/tmp"
printf 'scratch\n' > "$repo/workspace/tmp/big-scratch.bin"
printf 'nested\n' > "$repo/workspace/logs/tmp/keep.txt"
printf 'hidden\n' > "$repo/workspace/.hidden-note"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
export SNAPSHOT_LS="$fixture/snapshot-ls.txt"
out=$(cd "$repo" && PATH="$cpbin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup with a workspace/tmp tree succeeds" 0 "$rc" "$out"
if [ ! -s "$SNAPSHOT_LS" ]; then
  printf 'FAIL  snapshot listing was not captured\n' >&2
  fail=$((fail + 1))
elif grep -qx 'tmp' "$SNAPSHOT_LS"; then
  printf 'FAIL  top-level tmp was copied into the snapshot\n' >&2
  fail=$((fail + 1))
else
  printf 'PASS  top-level tmp is not copied into the snapshot\n'
  pass=$((pass + 1))
fi
tmp_zip=$(find "$target" -name 'nase-backup-*.zip' -print -quit 2>/dev/null)
tmp_listing=$(python3 -c 'import sys, zipfile; print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$tmp_zip" 2>&1)
assert_output_contains "archive keeps a nested tmp directory" "$tmp_listing" "logs/tmp/keep.txt"
assert_output_contains "archive keeps dotfiles" "$tmp_listing" ".hidden-note"
assert_output_contains "archive keeps top-level files" "$tmp_listing" "context.md"
if grep -q 'big-scratch' <<< "$tmp_listing"; then
  printf 'FAIL  archive contains top-level tmp\n' >&2
  fail=$((fail + 1))
else
  printf 'PASS  archive omits top-level tmp\n'
  pass=$((pass + 1))
fi

# A top-level regular file named `tmp` is skipped at copy time too: the archivers
# diverge on it (7z's `-x!tmp` drops it, zip's `-x "tmp/*"` keeps it), which failed 7z
# archive validation against the manifest (2026-12 review A1).
repo="$fixture/tmp-file-repo"
target="$fixture/tmp-file-backups"
make_repo "$repo"
printf 'scratch\n' > "$repo/workspace/tmp"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup with a top-level tmp file succeeds" 0 "$rc" "$out"
tmp_file_zip=$(find "$target" -name 'nase-backup-*.zip' -print -quit 2>/dev/null)
tmp_file_listing=$(python3 -c 'import sys, zipfile; print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$tmp_file_zip" 2>&1)
if grep -qx 'tmp' <<< "$tmp_file_listing"; then
  printf 'FAIL  archive contains the top-level tmp file\n' >&2
  fail=$((fail + 1))
else
  printf 'PASS  archive omits the top-level tmp file\n'
  pass=$((pass + 1))
fi

# A symlinked workspace/ must still be copied (find does not descend into a symlink start
# path unless it ends in `/.`), and an empty snapshot must never be published.
if [ "$SYMLINKS" != 1 ]; then
  skip "symlinked workspace is copied, not archived empty (no symlink support)"
else
repo="$fixture/symlink-ws-repo"
target="$fixture/symlink-ws-backups"
make_repo "$repo"
mv "$repo/workspace" "$repo/real-workspace"
ln -s real-workspace "$repo/workspace"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$cpbin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
link_zip=$(find "$target" -name 'nase-backup-*.zip' -print -quit 2>/dev/null)
if [ -z "$link_zip" ]; then
  printf 'PASS  symlinked workspace publishes no archive when it is refused (rc=%s)\n' "$rc"
  pass=$((pass + 1))
else
  link_listing=$(python3 -c 'import sys, zipfile; print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$link_zip" 2>&1)
  assert_output_contains "symlinked workspace is copied, not archived empty" "$link_listing" "context.md"
fi
fi

# --- retention owns only the names it generates, and never the archive just published ---
repo="$fixture/retention-names-repo"
target="$fixture/retention-names-backups"
make_repo "$repo"
mkdir -p "$target"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
printf 'backup_retention: count:1\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
printf 'placeholder\n' > "$target/nase-backup-before-migration.zip"
printf 'placeholder\n' > "$target/nase-backup-20000101-000000.zip"
# A future stamp sorts after the archive about to be written, so count:1 would prune the
# new archive if retention did not exempt it.
printf 'placeholder\n' > "$target/nase-backup-29990101-000000.zip"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
file_state() { if [ -f "$1" ]; then printf 'present'; else printf 'absent'; fi; }
published=$(sed -n 's/^last-archive=//p' "$repo/.nase-backup-state")
assert_exit "retention run with a hand-named archive succeeds" 0 "$rc" "$out"
assert_exit "hand-named archive is not pruned" present "$(file_state "$target/nase-backup-before-migration.zip")" "$out"
assert_exit "old timestamped archive is pruned" absent "$(file_state "$target/nase-backup-20000101-000000.zip")" "$out"
assert_exit "the archive just published survives count:1" present "$(file_state "$target/$published")" "$out"

# --- a stale snapshot the hook cannot delete must not stop the backup ------------------
# The same run checks that the sweep removes only old directories with this hook's name
# and layout.
repo="$fixture/stale-sweep-repo"
target="$fixture/stale-sweep-backups"
stale_tmp="$fixture/stale-sweep-tmp"
make_repo "$repo"
mkdir -p "$target" "$stale_tmp/nase-backup.AAAAAA/workspace/locked" \
  "$stale_tmp/nase-backup.STALE1/workspace" "$stale_tmp/nase-backup.FRESH1/workspace" \
  "$stale_tmp/nase-backup.NOWS01"
printf 'x\n' > "$stale_tmp/nase-backup.AAAAAA/workspace/locked/file"
chmod 555 "$stale_tmp/nase-backup.AAAAAA/workspace/locked"
touch -t 200001010000 "$stale_tmp/nase-backup.AAAAAA" "$stale_tmp/nase-backup.STALE1" \
  "$stale_tmp/nase-backup.NOWS01"
if [ "$SYMLINKS" = 1 ]; then
  mkdir -p "$fixture/stale-sweep-linked/workspace"
  touch -t 200001010000 "$fixture/stale-sweep-linked"
  ln -s "$fixture/stale-sweep-linked" "$stale_tmp/nase-backup.LINK01"
  touch -h -t 200001010000 "$stale_tmp/nase-backup.LINK01"
fi
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && TMPDIR="$stale_tmp" PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
chmod -R u+w "$stale_tmp" 2>/dev/null || true
dir_state() { if [ -d "$1" ]; then printf 'present'; else printf 'absent'; fi; }
assert_exit "an undeletable stale snapshot does not abort the backup" 0 "$rc" "$out"
assert_exit "the backup is still published after a failed sweep" present "$(file_state "$target/$(sed -n 's/^last-archive=//p' "$repo/.nase-backup-state")")" "$out"
assert_exit "an old snapshot is swept" absent "$(dir_state "$stale_tmp/nase-backup.STALE1")" "$out"
assert_exit "a fresh snapshot survives the sweep" present "$(dir_state "$stale_tmp/nase-backup.FRESH1")" "$out"
assert_exit "an old directory without workspace/ survives the sweep" present "$(dir_state "$stale_tmp/nase-backup.NOWS01")" "$out"
if [ "$SYMLINKS" != 1 ]; then
  skip "an old symlink with the snapshot name survives the sweep (no symlink support)"
else
  link_state=absent
  [ -L "$stale_tmp/nase-backup.LINK01" ] && link_state=present
  assert_exit "an old symlink with the snapshot name survives the sweep" present "$link_state" "$out"
fi

# --- a target above the repo is refused whatever form its path takes -------------------
repo="$fixture/ancestor-target-repo"
make_repo "$repo"
printf 'backup-target=%s\n' "$fixture" > "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject target that contains the repo" 1 "$rc" "$out"
if grep -Eq -- 'ancestor of NASE_ROOT|too shallow|unsafe target' <<< "$out"; then
  printf 'PASS  ancestor rejection names a path guard\n'
  pass=$((pass + 1))
else
  printf 'FAIL  ancestor rejection names a path guard\n      out: %s\n' "$out" >&2
  fail=$((fail + 1))
fi

# Drive-letter hosts: the same guards must hold for backslash and differently-cased paths,
# and a one-level target under a drive-style root must not be refused as too shallow.
if command -v cygpath >/dev/null 2>&1 && [[ "$(cygpath -m "$fixture")" == [A-Za-z]:/* ]]; then
  repo="$fixture/drive-form-repo"
  make_repo "$repo"
  printf 'backup-target=%s\n' "$(cygpath -w "$repo/workspace/backups")" > "$repo/.local-paths"
  out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "reject backslash target inside workspace" 1 "$rc" "$out"
  assert_output_contains "backslash inside-workspace rejection explains boundary" "$out" "backup target must be outside workspace/"

  printf 'backup-target=%s\n' "$(cygpath -w "$fixture" | tr '[:upper:]' '[:lower:]')" > "$repo/.local-paths"
  out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "reject lower-cased backslash ancestor target" 1 "$rc" "$out"
  assert_output_contains "lower-cased ancestor rejection names the guard" "$out" "target is ancestor of NASE_ROOT"

  printf 'backup-target=%s\n' "$(cygpath -w "$HOME")" > "$repo/.local-paths"
  out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "reject backslash HOME target" 1 "$rc" "$out"

  drive=$(cygpath -m "$fixture" | cut -c1-2)
  printf 'backup-target=%s\n' "$drive\Windows" > "$repo/.local-paths"
  out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "reject a system directory under the drive root" 1 "$rc" "$out"
  assert_output_contains "system directory rejection is the denylist" "$out" "unsafe target path"

  printf 'backup-target=%s\n' "$drive\\" > "$repo/.local-paths"
  out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "reject a bare drive root" 1 "$rc" "$out"

  target="$fixture/drive-form-backups"
  printf 'backup-target=%s\n' "$(cygpath -w "$target")" > "$repo/.local-paths"
  out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "backslash target outside the repo backs up" 0 "$rc" "$out"
  assert_exit "backslash target received an archive" 1 "$(count_archives "$target")" "$out"
else
  skip "drive-letter target forms (not a drive-letter host)"
fi

printf '\n--- %d pass, %d fail, %d skipped ---\n' "$pass" "$fail" "$skips"
exit "$fail"
