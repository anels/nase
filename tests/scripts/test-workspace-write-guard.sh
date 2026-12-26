#!/usr/bin/env bash
# Regression tests for .claude/scripts/workspace-write-guard.py

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/workspace-write-guard.py"
TMPROOT=$(mktemp -d)
failures=0
source "$ROOT/tests/lib/assert.sh"
source "$ROOT/tests/lib/platform.sh"
plat_export_weak_lock
# NTFS under Git Bash does not keep POSIX mode bits, so the mode assertions below run only
# where chmod 600 sticks. Each skip is counted and printed by plat_skip_summary.
if plat_modes_stored; then PLAT_MODES=1; else PLAT_MODES=0; fi
export PLAT_MODES

cleanup() {
  rm -rf "$TMPROOT"
}
trap cleanup EXIT

json_field() {
  python3 - "$1" "$2" <<'PY'
import json
import sys

path, field = sys.argv[1:3]
with open(path, encoding="utf-8") as handle:
    data = json.load(handle)
value = data
for part in field.split("."):
    value = value[part]
print(value)
PY
}

file_mode() {
  python3 - "$1" <<'PY'
import os
import sys

print(format(os.stat(sys.argv[1]).st_mode & 0o7777, "o"))
PY
}

file_mtime_ns() {
  python3 - "$1" <<'PY'
import os
import sys

print(os.stat(sys.argv[1]).st_mtime_ns)
PY
}

mkdir -p "$TMPROOT/workspace/kb/projects" "$TMPROOT/workspace/tmp" "$TMPROOT/.claude/commands/nase/workspace"
mkdir -p "$TMPROOT/workspace/journals"

target="$TMPROOT/workspace/kb/projects/demo.md"
proposal="$TMPROOT/proposal.md"
stage_json="$TMPROOT/stage.json"
apply_json="$TMPROOT/apply.json"

printf 'old\n' > "$target"
printf 'new\n' > "$proposal"

python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/kb/projects/demo.md \
  --content-file "$proposal" \
  --skill kb-update > "$stage_json"
stage_rc=$?

assert_cmd "stage exits 0" test "$stage_rc" = "0"
staged=$(json_field "$stage_json" staged_abs)
mtime_ns=$(json_field "$stage_json" target.mtime_ns)
sha256=$(json_field "$stage_json" target.sha256)
staged_sha256=$(json_field "$stage_json" staged_sha256)

assert_cmd "stage creates staged file" test -f "$staged"
assert_cmd "stage keeps target unchanged" grep -qx 'old' "$target"
assert_cmd "staged file has proposed content" grep -qx 'new' "$staged"
assert_cmd "stage records mtime" test "$mtime_ns" != "missing"
assert_cmd "stage records sha256" test "$sha256" != "missing"
assert_cmd "stage records staged sha256" test "$staged_sha256" != "missing"

python3 "$SCRIPT" diff \
  --root "$TMPROOT" \
  --target workspace/kb/projects/demo.md \
  --staged "$staged" > "$TMPROOT/diff.txt"
assert_cmd "diff shows old line" grep -q '^-old' "$TMPROOT/diff.txt"
assert_cmd "diff shows new line" grep -q '^+new' "$TMPROOT/diff.txt"

python3 "$SCRIPT" apply \
  --root "$TMPROOT" \
  --target workspace/kb/projects/demo.md \
  --staged "$staged" \
  --expected-mtime-ns "$mtime_ns" \
  --expected-sha256 "$sha256" \
  --expected-staged-sha256 "$staged_sha256" > "$apply_json"
apply_rc=$?

assert_cmd "apply exits 0" test "$apply_rc" = "0"
assert_cmd "apply updates target" grep -qx 'new' "$target"
assert_cmd "apply reports target" grep -q '"target": "workspace/kb/projects/demo.md"' "$apply_json"

move_source="$TMPROOT/workspace/efforts/move.md"
move_destination="$TMPROOT/workspace/efforts/done/move.md"
mkdir -p "$(dirname "$move_source")"
printf 'old move\n' > "$move_source"
chmod 600 "$move_source"
touch -t 202601020304 "$move_source"
printf 'new move\n' > "$proposal"
python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/efforts/move.md \
  --content-file "$proposal" \
  --skill efforts > "$stage_json"
move_staged=$(json_field "$stage_json" staged_abs)
move_mtime_ns=$(json_field "$stage_json" target.mtime_ns)
move_sha256=$(json_field "$stage_json" target.sha256)
move_staged_sha256=$(json_field "$stage_json" staged_sha256)

python3 "$SCRIPT" apply-move \
  --root "$TMPROOT" \
  --target workspace/efforts/move.md \
  --destination workspace/efforts/done/move.md \
  --staged "$move_staged" \
  --expected-mtime-ns "$move_mtime_ns" \
  --expected-sha256 "$move_sha256" \
  --expected-staged-sha256 "$move_staged_sha256" > "$TMPROOT/apply-move.json"
assert_cmd "apply-move removes source" test ! -e "$move_source"
assert_cmd "apply-move writes staged destination" grep -qx 'new move' "$move_destination"
if [ "$PLAT_MODES" = "1" ]; then
  assert_cmd "apply-move preserves source mode" test "$(file_mode "$move_destination")" = "600"
else
  plat_count_skip
  printf 'SKIP  apply-move preserves source mode\n'
fi
assert_cmd "apply-move refreshes mtime because the content changed" \
  test "$(file_mtime_ns "$move_destination")" != "$move_mtime_ns"

archive_source="$TMPROOT/workspace/efforts/done/archive-me.md"
archive_destination="$TMPROOT/workspace/efforts/archive/2026/archive-me.md"
mkdir -p "$(dirname "$archive_source")"
printf 'archive content\n' > "$archive_source"
python3 - "$archive_source" <<'PY'
import os
import sys
import time

old = time.time() - 70 * 86400
os.utime(sys.argv[1], (old, old))
PY
archive_mtime_ns=$(file_mtime_ns "$archive_source")
python3 "$SCRIPT" move-existing \
  --root "$TMPROOT" \
  --target workspace/efforts/done/archive-me.md \
  --destination workspace/efforts/archive/2026/archive-me.md \
  --older-than-days 60 > "$TMPROOT/move-existing.json"
assert_cmd "move-existing removes old source" test ! -e "$archive_source"
assert_cmd "move-existing preserves content" grep -qx 'archive content' "$archive_destination"
assert_cmd "move-existing preserves source mtime" \
  test "$(file_mtime_ns "$archive_destination")" = "$archive_mtime_ns"
assert_cmd "move-existing reports the preserved mtime" \
  test "$(json_field "$TMPROOT/move-existing.json" destination_state.mtime_ns)" = "$archive_mtime_ns"
python3 - "$TMPROOT/move-existing.json" <<'PY'
import json
import sys

result = json.load(open(sys.argv[1], encoding="utf-8"))
assert result["moved"] is True
PY
move_existing_json_rc=$?
assert_cmd "move-existing emits one JSON document" test "$move_existing_json_rc" = "0"

fresh_source="$TMPROOT/workspace/efforts/done/fresh.md"
fresh_destination="$TMPROOT/workspace/efforts/archive/2026/fresh.md"
printf 'fresh content\n' > "$fresh_source"
python3 "$SCRIPT" move-existing \
  --root "$TMPROOT" \
  --target workspace/efforts/done/fresh.md \
  --destination workspace/efforts/archive/2026/fresh.md \
  --older-than-days -1 > "$TMPROOT/fresh.out" 2> "$TMPROOT/fresh.err"
fresh_rc=$?
assert_cmd "move-existing rejects negative age" test "$fresh_rc" = "2"
assert_cmd "move-existing preserves fresh source" grep -qx 'fresh content' "$fresh_source"
assert_cmd "move-existing creates no fresh destination" test ! -e "$fresh_destination"
python3 "$SCRIPT" move-existing \
  --root "$TMPROOT" \
  --target workspace/efforts/done/fresh.md \
  --destination workspace/efforts/archive/2026/fresh.md \
  --older-than-days 1 > "$TMPROOT/fresh.out" 2> "$TMPROOT/fresh.err"
fresh_rc=$?
assert_cmd "move-existing refuses a file younger than the limit" test "$fresh_rc" = "3"
assert_cmd "move-existing names the age limit" grep -q 'Source is not older than 1 days' "$TMPROOT/fresh.err"
assert_cmd "a refused young file stays in place" grep -qx 'fresh content' "$fresh_source"

symlink_source="$TMPROOT/workspace/efforts/done/symlink.md"
if make_symlink archive/2026/archive-me.md "$symlink_source"; then
  python3 "$SCRIPT" move-existing \
    --root "$TMPROOT" \
    --target workspace/efforts/done/symlink.md \
    --destination workspace/efforts/archive/2026/symlink.md \
    --older-than-days 60 > "$TMPROOT/symlink.out" 2> "$TMPROOT/symlink.err"
  symlink_rc=$?
  assert_cmd "move-existing rejects lexical source symlink" test "$symlink_rc" = "3"
  assert_cmd "move-existing preserves symlink" test -L "$symlink_source"
  assert_cmd "move-existing symlink creates no destination" test ! -e "$TMPROOT/workspace/efforts/archive/2026/symlink.md"
fi

text_source="$TMPROOT/workspace/efforts/done/archive.txt"
printf 'text content\n' > "$text_source"
touch -t 202001010000 "$text_source"
python3 "$SCRIPT" move-existing \
  --root "$TMPROOT" \
  --target workspace/efforts/done/archive.txt \
  --destination workspace/efforts/archive/2026/archive.txt \
  --older-than-days 60 > "$TMPROOT/text.out" 2> "$TMPROOT/text.err"
text_rc=$?
assert_cmd "move-existing rejects non-md source" test "$text_rc" = "3"
assert_cmd "move-existing preserves non-md source" grep -qx 'text content' "$text_source"

fifo_source="$TMPROOT/workspace/efforts/done/fifo.md"
# Native Windows Python cannot see an MSYS fifo, so there the same exit 3 comes from the
# source inspection failing and not from the regular-file check.
mkfifo "$fifo_source"
python3 "$SCRIPT" move-existing \
  --root "$TMPROOT" \
  --target workspace/efforts/done/fifo.md \
  --destination workspace/efforts/archive/2026/fifo.md \
  --older-than-days 60 > "$TMPROOT/fifo.out" 2> "$TMPROOT/fifo.err"
fifo_rc=$?
assert_cmd "move-existing rejects non-regular source" test "$fifo_rc" = "3"
assert_cmd "move-existing preserves fifo" test -p "$fifo_source"

collision_source="$TMPROOT/workspace/efforts/collision.md"
collision_destination="$TMPROOT/workspace/efforts/done/collision.md"
printf 'source\n' > "$collision_source"
printf 'existing\n' > "$collision_destination"
printf 'replacement\n' > "$proposal"
python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/efforts/collision.md \
  --content-file "$proposal" \
  --skill efforts > "$stage_json"
collision_staged=$(json_field "$stage_json" staged_abs)
collision_mtime_ns=$(json_field "$stage_json" target.mtime_ns)
collision_sha256=$(json_field "$stage_json" target.sha256)
collision_staged_sha256=$(json_field "$stage_json" staged_sha256)

python3 "$SCRIPT" apply-move \
  --root "$TMPROOT" \
  --target workspace/efforts/collision.md \
  --destination workspace/efforts/done/collision.md \
  --staged "$collision_staged" \
  --expected-mtime-ns "$collision_mtime_ns" \
  --expected-sha256 "$collision_sha256" \
  --expected-staged-sha256 "$collision_staged_sha256" > "$TMPROOT/collision.out" 2> "$TMPROOT/collision.err"
collision_rc=$?
assert_cmd "apply-move collision exits 4" test "$collision_rc" = "4"
assert_cmd "apply-move collision preserves source" grep -qx 'source' "$collision_source"
assert_cmd "apply-move collision preserves destination" grep -qx 'existing' "$collision_destination"

missing_proposal="$TMPROOT/missing-proposal.md"
printf 'new file\n' > "$missing_proposal"
python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/efforts/missing.md \
  --content-file "$missing_proposal" \
  --skill efforts > "$stage_json"
missing_staged=$(json_field "$stage_json" staged_abs)
missing_mtime_ns=$(json_field "$stage_json" target.mtime_ns)
missing_sha256=$(json_field "$stage_json" target.sha256)
missing_staged_sha256=$(json_field "$stage_json" staged_sha256)

python3 "$SCRIPT" apply-move \
  --root "$TMPROOT" \
  --target workspace/efforts/missing.md \
  --destination workspace/efforts/done/missing.md \
  --staged "$missing_staged" \
  --expected-mtime-ns "$missing_mtime_ns" \
  --expected-sha256 "$missing_sha256" \
  --expected-staged-sha256 "$missing_staged_sha256" > "$TMPROOT/missing.out" 2> "$TMPROOT/missing.err"
missing_rc=$?
assert_cmd "apply-move missing source exits 3" test "$missing_rc" = "3"
assert_cmd "apply-move missing source creates no destination" test ! -e "$TMPROOT/workspace/efforts/done/missing.md"
assert_cmd "apply-move missing source preserves staged draft" test -f "$missing_staged"

python3 - "$SCRIPT" "$TMPROOT" <<'PY'
import argparse
import importlib.util
import os
import sys
from pathlib import Path

script, root_arg = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("workspace_write_guard_races", script)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)

modes = os.environ.get("PLAT_MODES") == "1"
root = Path(root_arg).resolve()
original_link = module.os.link
original_unlink = module.Path.unlink
original_rename = module.os.rename

for name, race, expected_code in (
    ("final-gap", "destination-at-unlink", 5),
    ("link-return", "destination-after-link", 5),
    ("source-return", "source-at-unlink", 5),
    ("rename-failure", "rename-failure", 5),
    ("source-drift", "source-drift", 3),
    ("source-type", "source-type", 2),
    ("rollback-gap", "destination-at-rollback", 5),
):
    source = root / f"workspace/efforts/{name}.md"
    destination = root / f"workspace/efforts/done/{name}.md"
    staged = root / f"workspace/tmp/staged-{name}.md"
    foreign = root / f"workspace/tmp/foreign-{name}.md"
    source.write_text("source\n", encoding="utf-8")
    source.chmod(0o600)
    staged.write_text("staged\n", encoding="utf-8")
    foreign.write_text("foreign\n", encoding="utf-8")
    state = module.file_state(source)
    args = argparse.Namespace(
        root=str(root),
        target=f"workspace/efforts/{name}.md",
        destination=f"workspace/efforts/done/{name}.md",
        staged=f"workspace/tmp/staged-{name}.md",
        expected_mtime_ns=state["mtime_ns"],
        expected_sha256=state["sha256"],
        expected_staged_sha256=module.sha256_file(staged),
    )

    def racing_link(src, dst):
        original_link(src, dst)
        if race == "destination-after-link" and Path(dst) == destination:
            os.replace(foreign, destination)

    def racing_unlink(path, *unlink_args, **unlink_kwargs):
        if ".move-backup-" in path.name:
            if race == "destination-at-unlink":
                os.replace(foreign, destination)
            elif race == "source-at-unlink":
                os.replace(foreign, source)
        return original_unlink(path, *unlink_args, **unlink_kwargs)

    def racing_rename(src, dst, *rename_args, **rename_kwargs):
        if race == "destination-at-rollback" and Path(src) == destination:
            os.replace(foreign, destination)
        if race == "destination-at-rollback" and Path(src) == source:
            raise OSError("injected rename failure")
        if race == "rename-failure" and Path(src) == source:
            raise OSError("injected rename failure")
        if race == "source-drift" and Path(src) == source:
            source.write_text("changed\n", encoding="utf-8")
        if race == "source-type" and Path(src) == source:
            source.unlink()
            source.mkdir()
        return original_rename(src, dst, *rename_args, **rename_kwargs)

    module.os.link = racing_link
    module.Path.unlink = racing_unlink
    module.os.rename = racing_rename
    caught_message = None
    try:
        module.cmd_apply_move(args)
    except module.GuardError as exc:
        caught_message = str(exc)
        assert exc.code == expected_code
    else:
        raise AssertionError(f"expected {name} destination replacement rejection")
    finally:
        module.os.link = original_link
        module.Path.unlink = original_unlink
        module.os.rename = original_rename

    if race == "source-at-unlink":
        assert source.read_text(encoding="utf-8") == "foreign\n"
        assert not destination.exists()
        recoveries = list((root / "workspace/tmp").glob("move-recovery-*"))
        assert any(path.read_text(encoding="utf-8") == "source\n" for path in recoveries)
        assert not modes or any((path.stat().st_mode & 0o777) == 0o600 for path in recoveries)
    elif race == "rename-failure":
        assert source.read_text(encoding="utf-8") == "source\n"
        assert not destination.exists()
    elif race == "source-drift":
        assert source.read_text(encoding="utf-8") == "changed\n"
        assert not destination.exists()
    elif race == "source-type":
        assert source.is_dir()
        assert not destination.exists()
        backups = list(source.parent.glob(f".{source.name}.move-backup-*"))
        assert any(path.is_dir() for path in backups)
    elif race in {"destination-at-unlink", "destination-after-link", "destination-at-rollback"}:
        assert source.read_text(encoding="utf-8") == "source\n"
        assert not modes or (source.stat().st_mode & 0o777) == 0o600
        assert not destination.exists()
        rollbacks = list((root / "workspace/tmp").glob("move-rollback-*"))
        assert any(
            path.read_text(encoding="utf-8") == "foreign\n" for path in rollbacks
        ), (race, rollbacks, caught_message)
    else:
        assert source.read_text(encoding="utf-8") == "source\n"
        assert not modes or (source.stat().st_mode & 0o777) == 0o600
        assert not destination.exists()
PY
race_rc=$?
assert_cmd "apply-move preserves data across replacement races" test "$race_rc" = "0"
if [ "$PLAT_MODES" != "1" ]; then
  plat_count_skip  # the 0600 checks inside the race cases above; NTFS keeps no mode bits
  printf 'SKIP  replacement race mode checks\n'
fi

python3 - "$SCRIPT" "$TMPROOT" <<'PY'
import argparse
import importlib.util
import sys
from pathlib import Path

script, root_arg = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("workspace_write_guard_durability", script)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)

root = Path(root_arg).resolve()
real_fsync_dir = module.fsync_dir

for fail_at in (1, 3, 4, 5):
    source = root / f"workspace/efforts/durability-{fail_at}.md"
    destination = root / f"workspace/efforts/done/durability-{fail_at}.md"
    staged = root / f"workspace/tmp/staged-durability-{fail_at}.md"
    source.write_text("source\n", encoding="utf-8")
    staged.write_text("staged\n", encoding="utf-8")
    state = module.file_state(source)
    args = argparse.Namespace(
        root=str(root),
        target=f"workspace/efforts/durability-{fail_at}.md",
        destination=f"workspace/efforts/done/durability-{fail_at}.md",
        staged=f"workspace/tmp/staged-durability-{fail_at}.md",
        expected_mtime_ns=state["mtime_ns"],
        expected_sha256=state["sha256"],
        expected_staged_sha256=module.sha256_file(staged),
    )
    calls = 0

    def injected_fsync(path):
        nonlocal_calls[0] += 1
        if nonlocal_calls[0] == fail_at:
            raise OSError(f"injected directory fsync failure {fail_at}")
        real_fsync_dir(path)

    nonlocal_calls = [calls]
    module.fsync_dir = injected_fsync
    try:
        module.cmd_apply_move(args)
    except module.GuardError as exc:
        assert exc.code == 5, exc
    else:
        raise AssertionError(f"directory fsync failure {fail_at} did not abort")
    finally:
        module.fsync_dir = real_fsync_dir

    assert source.is_file()
    assert source.read_text(encoding="utf-8") == "source\n"
    assert not destination.exists()
PY
durability_rc=$?
assert_cmd "apply-move preserves source across durability failures" test "$durability_rc" = "0"

printf 'draft\n' > "$proposal"
python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/kb/projects/demo.md \
  --content-file "$proposal" \
  --skill kb-update > "$stage_json"
drift_staged=$(json_field "$stage_json" staged_abs)
drift_mtime_ns=$(json_field "$stage_json" target.mtime_ns)
drift_sha256=$(json_field "$stage_json" target.sha256)
drift_staged_sha256=$(json_field "$stage_json" staged_sha256)
printf 'changed elsewhere\n' > "$target"

python3 "$SCRIPT" apply \
  --root "$TMPROOT" \
  --target workspace/kb/projects/demo.md \
  --staged "$drift_staged" \
  --expected-mtime-ns "$drift_mtime_ns" \
  --expected-sha256 "$drift_sha256" \
  --expected-staged-sha256 "$drift_staged_sha256" > "$TMPROOT/drift.out" 2> "$TMPROOT/drift.err"
drift_rc=$?

assert_cmd "drift exits 3" test "$drift_rc" = "3"
assert_cmd "drift preserves target" grep -qx 'changed elsewhere' "$target"
assert_cmd "drift preserves staged draft" test -f "$drift_staged"
assert_cmd "drift message names staged file" grep -q 'staged file preserved' "$TMPROOT/drift.err"

printf 'reviewed\n' > "$proposal"
printf 'stable target\n' > "$target"
python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/kb/projects/demo.md \
  --content-file "$proposal" \
  --skill kb-update > "$stage_json"
tamper_staged=$(json_field "$stage_json" staged_abs)
tamper_mtime_ns=$(json_field "$stage_json" target.mtime_ns)
tamper_sha256=$(json_field "$stage_json" target.sha256)
tamper_staged_sha256=$(json_field "$stage_json" staged_sha256)
printf 'not reviewed\n' > "$tamper_staged"
python3 "$SCRIPT" apply \
  --root "$TMPROOT" \
  --target workspace/kb/projects/demo.md \
  --staged "$tamper_staged" \
  --expected-mtime-ns "$tamper_mtime_ns" \
  --expected-sha256 "$tamper_sha256" \
  --expected-staged-sha256 "$tamper_staged_sha256" > "$TMPROOT/tamper.out" 2> "$TMPROOT/tamper.err"
tamper_rc=$?
assert_cmd "staged tamper exits 3" test "$tamper_rc" = "3"
assert_cmd "staged tamper preserves target" grep -qx 'stable target' "$target"

printf 'parallel base\n' > "$target"
printf 'parallel one\n' > "$TMPROOT/proposal-one.md"
printf 'parallel two\n' > "$TMPROOT/proposal-two.md"
for n in one two; do
  python3 "$SCRIPT" stage \
    --root "$TMPROOT" \
    --target workspace/kb/projects/demo.md \
    --content-file "$TMPROOT/proposal-$n.md" \
    --skill kb-update > "$TMPROOT/stage-$n.json"
done
run_parallel_apply() {
  local n="$1"
  local json="$TMPROOT/stage-$n.json"
  python3 "$SCRIPT" apply \
    --root "$TMPROOT" \
    --target workspace/kb/projects/demo.md \
    --staged "$(json_field "$json" staged_abs)" \
    --expected-mtime-ns "$(json_field "$json" target.mtime_ns)" \
    --expected-sha256 "$(json_field "$json" target.sha256)" \
    --expected-staged-sha256 "$(json_field "$json" staged_sha256)" \
    > "$TMPROOT/parallel-$n.out" 2> "$TMPROOT/parallel-$n.err"
  printf '%s' "$?" > "$TMPROOT/parallel-$n.rc"
}
run_parallel_apply one &
parallel_one_pid=$!
run_parallel_apply two &
parallel_two_pid=$!
wait "$parallel_one_pid"
wait "$parallel_two_pid"
parallel_successes=0
for n in one two; do
  [[ "$(cat "$TMPROOT/parallel-$n.rc")" = "0" ]] && parallel_successes=$((parallel_successes + 1))
done
assert_cmd "parallel apply allows exactly one writer" test "$parallel_successes" = "1"

python3 - "$SCRIPT" "$TMPROOT" <<'PY'
import argparse
import importlib.util
import os
import sys
from pathlib import Path

script, root_arg = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("workspace_write_guard_apply_race", script)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)
root = Path(root_arg).resolve()
target = root / "workspace/kb/projects/publish-race.md"
staged = root / "workspace/tmp/staged-publish-race.md"
foreign = root / "workspace/tmp/foreign-publish-race.md"
target.write_text("original\n", encoding="utf-8")
staged.write_text("reviewed\n", encoding="utf-8")
foreign.write_text("foreign\n", encoding="utf-8")
state = module.file_state(target)
args = argparse.Namespace(
    root=str(root),
    target="workspace/kb/projects/publish-race.md",
    staged="workspace/tmp/staged-publish-race.md",
    expected_mtime_ns=state["mtime_ns"],
    expected_sha256=state["sha256"],
    expected_staged_sha256=module.sha256_file(staged),
)
original_link = module.os.link
injected = False

def racing_link(src, dst):
    global injected
    result = original_link(src, dst)
    if not injected and Path(dst) == target and ".tmp-" in Path(src).name:
        injected = True
        os.replace(foreign, target)
    return result

module.os.link = racing_link
try:
    module.cmd_apply(args)
except module.GuardError as exc:
    assert exc.code == 5
else:
    raise AssertionError("expected publish race rejection")
finally:
    module.os.link = original_link

assert target.read_text(encoding="utf-8") == "foreign\n"
backups = list(target.parent.glob(".publish-race.md.write-backup-*"))
assert len(backups) == 1
assert backups[0].read_text(encoding="utf-8") == "original\n"
assert staged.read_text(encoding="utf-8") == "reviewed\n"
PY
publish_race_rc=$?
assert_cmd "publish race preserves foreign target and original backup" test "$publish_race_rc" = "0"

no_link_apply() {
  python3 - "$SCRIPT" "$TMPROOT" "$1" <<'PY'
import argparse
import importlib.util
import sys
from pathlib import Path

script, root_arg, case = sys.argv[1:4]
spec = importlib.util.spec_from_file_location("workspace_write_guard_no_link", script)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)
root = Path(root_arg).resolve()
target = root / f"workspace/kb/projects/no-link-{case}.md"
staged = root / f"workspace/tmp/staged-no-link-{case}.md"
target.write_text("original\n", encoding="utf-8")
staged.write_text("reviewed\n", encoding="utf-8")
state = module.file_state(target)
args = argparse.Namespace(
    root=str(root),
    target=f"workspace/kb/projects/no-link-{case}.md",
    staged=f"workspace/tmp/staged-no-link-{case}.md",
    expected_mtime_ns=state["mtime_ns"],
    expected_sha256=state["sha256"],
    expected_staged_sha256=module.sha256_file(staged),
)
original_rename = module.os.rename


def no_link(src, dst):
    if case == "recreated" and ".write-backup-" in Path(src).name:
        target.write_text("foreign\n", encoding="utf-8")
    raise OSError("injected: hard links are not supported")


def rename(src, dst, **dir_fds):
    if case == "rename-fails" and ".write-backup-" in Path(src).name:
        raise OSError("injected rename failure")
    return original_rename(src, dst, **dir_fds)


def fsync_dir(path):
    raise OSError("injected directory fsync failure")


module.os.link = no_link
module.os.rename = rename
if case == "fsync-fails":
    module.fsync_dir = fsync_dir
try:
    module.cmd_apply(args)
except module.GuardError as exc:
    code, message = exc.code, str(exc)
else:
    raise AssertionError("expected the apply to fail without hard links")

backups = list(target.parent.glob(f".{target.name}.write-backup-*"))
found = (code, message, target.exists() and target.read_text(encoding="utf-8"), backups)
assert code == 5, found
assert "injected: hard links" in message, found  # not an earlier failure, such as the lock
assert staged.read_text(encoding="utf-8") == "reviewed\n", found
if case in {"restored", "fsync-fails"}:
    assert found[2] == "original\n", found
    assert not backups, found
    assert "original preserved" not in message, found
else:
    assert found[2] == ("foreign\n" if case == "recreated" else False), found
    assert [path.read_text(encoding="utf-8") for path in backups] == ["original\n"], found
    assert f"original preserved at {module.relpath(backups[0], root)}" in message, found
PY
}
assert_cmd "apply without hard links puts the original back" no_link_apply restored
assert_cmd "a directory fsync failure after the restore is not a crash" no_link_apply fsync-fails
assert_cmd "apply names the backup when the restore rename fails too" no_link_apply rename-fails
assert_cmd "restore never renames over a recreated target" no_link_apply recreated

python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target ../outside.md \
  --content-file "$proposal" \
  --skill bad > "$TMPROOT/outside.out" 2> "$TMPROOT/outside.err"
outside_rc=$?
assert_cmd "outside target rejected" test "$outside_rc" = "2"

python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/tmp/not-durable.md \
  --content-file "$proposal" \
  --skill bad > "$TMPROOT/tmp-target.out" 2> "$TMPROOT/tmp-target.err"
tmp_target_rc=$?
assert_cmd "workspace tmp target rejected" test "$tmp_target_rc" = "2"

python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target .claude/commands/nase/workspace/generated.md \
  --content-file "$proposal" \
  --skill extract-skills > "$TMPROOT/wrapper-stage.json"
wrapper_rc=$?
assert_cmd "generated wrapper target allowed" test "$wrapper_rc" = "0"

python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/journals/2026-06-08.md \
  --content-file "$proposal" \
  --skill wrap-up > "$TMPROOT/journal-stage.json"
journal_rc=$?
assert_cmd "journal rewrite target allowed" test "$journal_rc" = "0"

assert_cmd "guard doc documents helper" grep -q 'workspace-write-guard.py stage' "$ROOT/.claude/docs/workspace-write-guard.md"
assert_cmd "guard doc documents apply-move" grep -q 'workspace-write-guard.py apply-move' "$ROOT/.claude/docs/workspace-write-guard.md"
assert_cmd "guard doc binds staged sha" grep -q -- '--expected-staged-sha256' "$ROOT/.claude/docs/workspace-write-guard.md"
assert_cmd "design uses helper" grep -q 'workspace-write-guard.py stage' "$ROOT/.claude/commands/nase/design.md"
assert_cmd "kb-update uses helper" grep -q 'workspace-write-guard.py stage' "$ROOT/.claude/commands/nase/kb-update.md"
assert_cmd "wrap-up uses helper" grep -q 'workspace-write-guard.py stage' "$ROOT/.claude/commands/nase/wrap-up.md"

# --- artifact destinations named by skill-contract.md must be guardable ---------
# recaps/ and stats/ were missing from ALLOWED_DIRS while skill-contract.md named
# them as canonical artifact paths, so /nase:kb-review, /nase:recap, /nase:stats and
# /nase:skill-usage all had to write unguarded - no staging, no drift check.
mkdir -p "$TMPROOT/workspace/recaps" "$TMPROOT/workspace/stats"

python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/recaps/kb-review-2031-01-01.md \
  --content-file "$proposal" \
  --skill kb-review > "$TMPROOT/recaps.out" 2> "$TMPROOT/recaps.err"
recaps_rc=$?
assert_cmd "recaps target is managed" test "$recaps_rc" = "0"
assert_cmd "recaps target actually staged" \
  test -f "$(json_field "$TMPROOT/recaps.out" staged_abs)"

python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/stats/report-2031-01-01.md \
  --content-file "$proposal" \
  --skill stats > "$TMPROOT/stats.out" 2> "$TMPROOT/stats.err"
stats_rc=$?
assert_cmd "stats target is managed" test "$stats_rc" = "0"

# The widened allowlist must not become a free-for-all.
python3 "$SCRIPT" stage \
  --root "$TMPROOT" \
  --target workspace/notes/loose.md \
  --content-file "$proposal" \
  --skill bad > "$TMPROOT/loose.out" 2> "$TMPROOT/loose.err"
loose_rc=$?
assert_cmd "an unlisted workspace dir is still rejected" test "$loose_rc" = "2"

assert_cmd "guard doc lists recaps" \
  grep -q 'workspace/recaps/' "$ROOT/.claude/docs/workspace-write-guard.md"
assert_cmd "guard doc lists stats" \
  grep -q 'workspace/stats/' "$ROOT/.claude/docs/workspace-write-guard.md"

# KB admission: a write that adds a kb-template.md banned pattern is refused with exit 6.
adm_target="$TMPROOT/workspace/kb/projects/adm.md"
adm_rel=workspace/kb/projects/adm.md
printf '# Adm\n\n## Critical Constraints\n- Never run the migration twice.\n' > "$adm_target"

file_sha256() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"
}

adm_stage() {
  python3 "$SCRIPT" stage --root "$TMPROOT" --target "$1" --content-file "$proposal" --skill kb-update \
    > "$stage_json" 2> "$TMPROOT/adm.err"
}

adm_apply() {
  python3 "$SCRIPT" apply --root "$TMPROOT" --target "$1" --staged "$2" \
    --expected-mtime-ns "$(file_mtime_ns "$3")" \
    --expected-sha256 "$(file_sha256 "$3")" \
    --expected-staged-sha256 "$(file_sha256 "$2")" > "$apply_json" 2> "$TMPROOT/adm.err"
}

printf '# Adm\n\n## Critical Constraints\n- Never run the migration twice.\n\n## Key Files\n- `src/a.py`\n' > "$proposal"
adm_stage "$adm_rel"
adm_rc=$?
assert_cmd "stage refuses a new banned inventory heading with exit 6" test "$adm_rc" = "6"
assert_cmd "the refusal names the line and category" grep -q 'adm.md:6 banned_inventory_heading' "$TMPROOT/adm.err"
assert_cmd "a refused stage writes no staged file" \
  sh -c '! ls "$1"/workspace/tmp/staged-kb-update-workspace-kb-projects-adm.md-* >/dev/null 2>&1' _ "$TMPROOT"

bypass="$TMPROOT/workspace/tmp/bypass-adm.md"
printf '# Adm\n\n## Critical Constraints\n- Never run the migration twice. unconfirmed: from one blog post.\n' > "$bypass"
cp "$adm_target" "$TMPROOT/adm.before"
adm_apply "$adm_rel" "$bypass" "$adm_target"
adm_rc=$?
assert_cmd "apply refuses an unverified marker staged outside stage with exit 6" test "$adm_rc" = "6"
assert_cmd "a refused apply leaves the target unchanged" cmp -s "$adm_target" "$TMPROOT/adm.before"
assert_cmd "a refused apply keeps the staged file" test -f "$bypass"
assert_cmd "the apply refusal names the marker" grep -q 'unverified_marker' "$TMPROOT/adm.err"

legacy_target="$TMPROOT/workspace/kb/projects/legacy.md"
legacy_rel=workspace/kb/projects/legacy.md
printf '# Legacy\n\n## Key Files\n- `src/a.py`\n\n## Critical Constraints\n- Never run it twice.\n' > "$legacy_target"
printf '# Legacy\n\n## Key Files\n- `src/a.py`\n\n## Critical Constraints\n- Never run it twice.\n- Never run it on Fridays.\n' > "$proposal"
adm_stage "$legacy_rel"
adm_rc=$?
assert_cmd "an edit beside an existing violation stages" test "$adm_rc" = "0"
legacy_staged=$(json_field "$stage_json" staged_abs)
adm_apply "$legacy_rel" "$legacy_staged" "$legacy_target"
adm_rc=$?
assert_cmd "an edit beside an existing violation applies" test "$adm_rc" = "0"
assert_cmd "the legacy edit landed" grep -q 'Fridays' "$legacy_target"

printf '# Legacy\n\n## Key Files\n- `src/a.py`\n\n## Critical Constraints\n- Never run it twice.\n- Never run it on Fridays.\n\n## Deployment\n- ship it\n' > "$proposal"
adm_stage "$legacy_rel"
adm_rc=$?
assert_cmd "a second banned heading in a legacy file is refused" test "$adm_rc" = "6"
assert_cmd "only the new heading is reported" \
  sh -c 'grep -q "legacy.md:10 banned_inventory_heading" "$1" && ! grep -q "legacy.md:3 " "$1"' _ "$TMPROOT/adm.err"

printf '# Adm\n\n```text\nunconfirmed: inside a fence\n```\n\n## Key Gotchas\n- Never touch `{owner}/{repo}` by hand.\n' > "$proposal"
adm_stage "$adm_rel"
adm_rc=$?
assert_cmd "fenced markers and brace paths are admitted" test "$adm_rc" = "0"

mkdir -p "$TMPROOT/workspace/kb/projects/verification"
printf '# E\n\n## Key Files\n- x\n' > "$proposal"
adm_stage workspace/efforts/inventory.md
adm_rc=$?
assert_cmd "a non-KB target is not admission-checked" test "$adm_rc" = "0"
adm_stage workspace/kb/projects/verification/v.md
adm_rc=$?
assert_cmd "a reserved KB subtree is not admission-checked" test "$adm_rc" = "0"

move_kb_source="$TMPROOT/workspace/efforts/to-kb.md"
printf '# Moved\n\n## Build & Run Commands\n- make\n' > "$move_kb_source"
move_kb_staged="$TMPROOT/workspace/tmp/to-kb-staged.md"
printf '# Moved\n\n## Build & Run Commands\n- make\n' > "$move_kb_staged"
python3 "$SCRIPT" apply-move --root "$TMPROOT" \
  --target workspace/efforts/to-kb.md \
  --destination workspace/kb/projects/moved.md \
  --staged "$move_kb_staged" \
  --expected-mtime-ns "$(file_mtime_ns "$move_kb_source")" \
  --expected-sha256 "$(file_sha256 "$move_kb_source")" \
  --expected-staged-sha256 "$(file_sha256 "$move_kb_staged")" > /dev/null 2> "$TMPROOT/adm.err"
adm_rc=$?
assert_cmd "apply-move into the KB refuses a banned heading the non-KB source already had" test "$adm_rc" = "6"
assert_cmd "a refused apply-move keeps the source" test -f "$move_kb_source"
assert_cmd "a refused apply-move creates no destination" test ! -e "$TMPROOT/workspace/kb/projects/moved.md"

assert_cmd "a refused apply-move keeps the staged file" test -f "$move_kb_staged"

adm_move() {
  python3 "$SCRIPT" apply-move --root "$TMPROOT" --target "$1" --destination "$2" --staged "$3" \
    --expected-mtime-ns "$(file_mtime_ns "$TMPROOT/$1")" \
    --expected-sha256 "$(file_sha256 "$TMPROOT/$1")" \
    --expected-staged-sha256 "$(file_sha256 "$3")" > /dev/null 2> "$TMPROOT/adm.err"
}

cp "$move_kb_source" "$TMPROOT/workspace/tmp/to-kb-deep.md"
adm_move workspace/efforts/to-kb.md workspace/kb/projects/newdir/deep/moved.md "$TMPROOT/workspace/tmp/to-kb-deep.md"
adm_rc=$?
assert_cmd "apply-move into a new KB folder is refused" test "$adm_rc" = "6"
assert_cmd "a refused apply-move creates no KB folder" test ! -e "$TMPROOT/workspace/kb/projects/newdir"

cp "$legacy_target" "$TMPROOT/workspace/tmp/legacy-renamed.md"
adm_move "$legacy_rel" workspace/kb/projects/legacy-renamed.md "$TMPROOT/workspace/tmp/legacy-renamed.md"
adm_rc=$?
assert_cmd "a KB rename keeps the source's legacy findings" test "$adm_rc" = "0"
assert_cmd "the KB rename landed" test -f "$TMPROOT/workspace/kb/projects/legacy-renamed.md"
legacy_target="$TMPROOT/workspace/kb/projects/legacy-renamed.md"
legacy_rel=workspace/kb/projects/legacy-renamed.md

reserved_source="$TMPROOT/workspace/kb/projects/verification/held.md"
printf '# Held\n\n## Key Files\n- x\n' > "$reserved_source"
cp "$reserved_source" "$TMPROOT/workspace/tmp/held-staged.md"
adm_move workspace/kb/projects/verification/held.md workspace/kb/projects/held.md "$TMPROOT/workspace/tmp/held-staged.md"
adm_rc=$?
assert_cmd "a reserved KB source grants no legacy pass" test "$adm_rc" = "6"
assert_cmd "the reserved source stays in place" test -f "$reserved_source"

{ cat "$legacy_target"; printf '\n## Key Files\n- `src/b.py`\n'; } > "$proposal"
adm_stage "$legacy_rel"
adm_rc=$?
assert_cmd "a second copy of a legacy heading is refused" test "$adm_rc" = "6"

printf '# Adm\n\n## Key Gotchas\n- Reads need `gh api repos/<owner>/<repo>/pulls -X GET`, or they POST.\n' > "$proposal"
adm_stage "$adm_rel"
adm_rc=$?
assert_cmd "a placeholder-shaped token in a code span is admitted" test "$adm_rc" = "0"
printf '# Adm\n\n## Key Gotchas\n- Owner is <fill in the owner name>.\n' > "$proposal"
adm_stage "$adm_rel"
adm_rc=$?
assert_cmd "a placeholder in prose is refused" test "$adm_rc" = "6"

printf '# Map\n\n## Key Files\n- x\n' > "$proposal"
adm_stage workspace/kb/.domain-map.md
adm_rc=$?
assert_cmd "the domain map is not admission-checked" test "$adm_rc" = "0"

{ cat "$legacy_target"; printf -- '- Never run it at night.\n'; } > "$proposal"
adm_stage "$legacy_rel"
drift_staged=$(json_field "$stage_json" staged_abs)
drift_mtime=$(file_mtime_ns "$legacy_target")
drift_sha=$(file_sha256 "$legacy_target")
printf '# Legacy\n\n## Critical Constraints\n- Never run it twice.\n- Cleaned up by someone else.\n' > "$legacy_target"
cp "$legacy_target" "$TMPROOT/legacy.concurrent"
python3 "$SCRIPT" apply --root "$TMPROOT" --target "$legacy_rel" --staged "$drift_staged" \
  --expected-mtime-ns "$drift_mtime" --expected-sha256 "$drift_sha" \
  --expected-staged-sha256 "$(file_sha256 "$drift_staged")" > /dev/null 2> "$TMPROOT/adm.err"
adm_rc=$?
assert_cmd "drift is reported before admission" test "$adm_rc" = "3"
assert_cmd "a drifted apply keeps the concurrent edit" cmp -s "$legacy_target" "$TMPROOT/legacy.concurrent"

mkdir -p "$TMPROOT/workspace/kb/general"
printf '# Azure\n\n## Azure Pipelines\n- A stage condition skips its dependents; set dependsOn explicitly.\n' > "$proposal"
adm_stage workspace/kb/general/azure.md
adm_rc=$?
assert_cmd "an inventory-named topic heading in general/ is admitted" test "$adm_rc" = "0"
printf '# Azure\n\n## Pipelines\n- unconfirmed: retries are 3.\n' > "$proposal"
adm_stage workspace/kb/general/azure.md
adm_rc=$?
assert_cmd "a marker in general/ is still refused" test "$adm_rc" = "6"

open_target="$TMPROOT/workspace/kb/projects/open.md"
printf '# Open\n\n<!-- todo\n## Critical Constraints\n- Never run it twice.\n' > "$open_target"
{ cat "$open_target"; printf '\n## Key Files\n- x unconfirmed: guess\n'; } > "$proposal"
adm_stage workspace/kb/projects/open.md
adm_rc=$?
assert_cmd "a legacy unclosed comment does not admit what follows it" test "$adm_rc" = "6"

assert_cmd "guard doc documents the admission exit code" \
  grep -q 'exits `6`' "$ROOT/.claude/docs/workspace-write-guard.md"

plat_skip_summary
if [[ "$failures" -eq 0 ]]; then
  printf '\nworkspace-write-guard tests passed.\n'
  exit 0
fi

printf '\n%d workspace-write-guard assertion(s) failed.\n' "$failures" >&2
exit "$failures"
