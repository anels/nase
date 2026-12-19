#!/usr/bin/env bash
# Regression tests for .claude/hooks/session-start.sh
#
# Run from repo root:  bash tests/hooks/test-session-start.sh

set -uo pipefail
# The hook reads stdin to EOF whenever it is not a TTY, so an inherited pipe that never
# closes would hang every hook call below.
exec </dev/null

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
source "$ROOT/tests/lib/stage-scripts.sh"
HOOK="$ROOT/.claude/hooks/session-start.sh"

pass=0
fail=0

# Without fcntl the archive helpers fail closed; the weak lock is the supported opt-in.
python3 -c 'import fcntl' 2>/dev/null || export NASE_WEAK_LOCK=1

assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$haystack"; then
    printf 'PASS  %s\n' "$desc"
    pass=$((pass + 1))
  else
    printf 'FAIL  %s\n      missing: %s\n      out: %s\n' "$desc" "$needle" "$haystack" >&2
    fail=$((fail + 1))
  fi
}

assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$haystack"; then
    printf 'FAIL  %s\n      unexpected: %s\n      out: %s\n' "$desc" "$needle" "$haystack" >&2
    fail=$((fail + 1))
  else
    printf 'PASS  %s\n' "$desc"
    pass=$((pass + 1))
  fi
}

assert_json_reload() {
  local desc="$1" output="$2"
  local expected="${3:-true}"
  if jq -e --argjson expected "$expected" '.hookSpecificOutput.hookEventName == "SessionStart" and .hookSpecificOutput.reloadSkills == $expected' >/dev/null 2>&1 <<<"$output"; then
    printf 'PASS  %s\n' "$desc"
    pass=$((pass + 1))
  else
    printf 'FAIL  %s\n      out: %s\n' "$desc" "$output" >&2
    fail=$((fail + 1))
  fi
}

assert_lte() {
  local desc="$1" actual="$2" max="$3"
  if [ "$actual" -le "$max" ]; then
    printf 'PASS  %s\n' "$desc"
    pass=$((pass + 1))
  else
    printf 'FAIL  %s\n      expected <= %s, got %s\n' "$desc" "$max" "$actual" >&2
    fail=$((fail + 1))
  fi
}

assert_equals() {
  local desc="$1" actual="$2" expected="$3"
  if [ "$actual" = "$expected" ]; then
    printf 'PASS  %s\n' "$desc"
    pass=$((pass + 1))
  else
    printf 'FAIL  %s\n      expected %s, got %s\n' "$desc" "$expected" "$actual" >&2
    fail=$((fail + 1))
  fi
}

file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

repo="$fixture/repo"
mkdir -p "$repo/.claude/hooks" "$repo/.claude/scripts" "$repo/workspace/logs" \
  "$repo/workspace/skills" "$repo/workspace/kb/general"
git -C "$repo" init -q
cp "$HOOK" "$repo/.claude/hooks/session-start.sh"
stage_hook_lib "$repo"
stage_scripts "$repo/.claude/scripts" workspace-archive.py sync-workspace-skills.py
printf '%s\n' '2026-05-28T00:00:00 [WARNING] backup target unavailable' > "$repo/workspace/logs/.backup-status"
printf 'backup-target=%s\n' "$fixture/backups" > "$repo/.local-paths"
cat > "$repo/workspace/kb/general/tech-trends.md" <<'TRENDS'
# Tech Trends

## Tech Digest — 2020-01-01

old trend

## Tech Digest — 2099-01-01

future trend

## Ad hoc — 2020-02-02 (/nase:learn)

old adhoc trend

## Ad hoc — 2099-02-02 (/nase:learn)

future adhoc trend
TRENDS

cat > "$repo/workspace/skills/read-only.md" <<'SKILL'
---
description: Read-only skill with "quotes" and C:\tmp\skill
allowed-tools: Bash(read-only:*)
disallowed-tools:
  - Bash
  - Edit
---

Read only.
SKILL

cat > "$repo/workspace/skills/long-desc.md" <<'SKILL'
---
description: This workspace skill has an intentionally long description that should keep the useful trigger terms near the front while avoiding a generated command wrapper that puts an entire paragraph into slash command metadata and wastes context across future sessions when command descriptions are listed for model routing.
---

The full skill body still lives here and should not be truncated by session-start.
SKILL

cat > "$repo/workspace/skills/multiline-desc.md" <<'SKILL'
---
description: |
  Multiline workspace skill keeps discovery terms.
  Trigger on alpha beta gamma.
allowed-tools: Bash(multiline:*)
---

The full skill body still lives here.
SKILL

cat > "$repo/workspace/skills/manual-deploy.md" <<'SKILL'
---
description: User-triggered deployment.
disable-model-invocation: true
argument-hint: "<repo> <branch>"
context: fork
---

Deploy only after explicit confirmation.
SKILL

cat > "$repo/workspace/skills/Unsafe_Name.md" <<'SKILL'
---
description: Unsupported name.
---

This must not generate a wrapper.
SKILL

cat > "$repo/workspace/skills/listed-tools.md" <<'SKILL'
---
description: Skill with two list-valued tool keys.
allowed-tools:
  - Read
  - Bash

disallowed-tools:
  - Edit
---

Listed tools.
SKILL

cat > "$repo/workspace/skills/.hidden-leftover.md" <<'SKILL'
---
description: Hidden file, not a skill.
---

Leftover.
SKILL
mkdir -p "$repo/workspace/skills/dir-leftover.md"

mkdir -p "$repo/.claude/commands/nase/workspace"
mkdir -p "$repo/.claude/skills/playwright-cli" "$repo/.claude/skills/nase-workspace-orphan"
cat > "$repo/.claude/commands/nase/workspace/long-desc.md" <<'WRAPPER'
---
name: nase:workspace:long-desc
description: "This stale generated wrapper is intentionally much longer than the current cap and should be regenerated even when its filesystem timestamp is newer than the source skill file. If session-start only compares mtimes, this stale description remains loaded into slash command metadata and wastes context."
---

Read `workspace/skills/long-desc.md` and follow every step exactly as written.

$ARGUMENTS
WRAPPER
touch -t 299901010000 "$repo/.claude/commands/nase/workspace/long-desc.md"
# A wrapper whose source skill no longer exists. The sync removes it, so a
# command the model can no longer read never keeps a stale entry in the list.
cat > "$repo/.claude/commands/nase/workspace/ghost.md" <<'WRAPPER'
---
name: nase:workspace:ghost
description: "Wrapper for a source skill that is gone."
---

Read `workspace/skills/ghost.md` and follow every step exactly as written.

$ARGUMENTS
WRAPPER
cat > "$repo/.claude/skills/playwright-cli/SKILL.md" <<'SKILL'
---
description: Hand-written local skill.
---

Keep me.
SKILL
cat > "$repo/.claude/skills/nase-workspace-orphan/SKILL.md" <<'SKILL'
---
description: Old generated skill.
user-invocable: false
---

<!-- NASE-GENERATED-WORKSPACE-SKILL; source: workspace/skills/orphan.md -->

Delete me.
SKILL

out=$(cd "$repo/workspace" && bash "$repo/.claude/hooks/session-start.sh")
rc=$?
if [ "$rc" -eq 0 ]; then
  printf 'PASS  session-start exits cleanly\n'
  pass=$((pass + 1))
else
  printf 'FAIL  session-start exits cleanly (rc=%s)\n      out: %s\n' "$rc" "$out" >&2
  fail=$((fail + 1))
fi

manual_wrapper="$repo/.claude/commands/nase/workspace/manual-deploy.md"
if [ -f "$manual_wrapper" ]; then
  assert_contains "wrapper forwards manual-only invocation" "$(cat "$manual_wrapper")" "disable-model-invocation: true"
  assert_contains "wrapper forwards parameter metadata" "$(cat "$manual_wrapper")" 'argument-hint: "<repo> <branch>"'
  assert_contains "wrapper forwards context metadata" "$(cat "$manual_wrapper")" "context: fork"
else
  printf 'FAIL  manual-only skill wrapper generated\n' >&2
  fail=$((fail + 1))
fi

listed_wrapper="$repo/.claude/commands/nase/workspace/listed-tools.md"
if [ -f "$listed_wrapper" ]; then
  assert_equals "list keys are forwarded without a blank line between them" \
    "$(sed -n '/^allowed-tools:/,/^disallowed-tools:/p' "$listed_wrapper")" \
    "$(printf 'allowed-tools:\n  - Read\n  - Bash\ndisallowed-tools:')"
else
  printf 'FAIL  list-key skill wrapper generated\n' >&2
  fail=$((fail + 1))
fi

leftover_ok=1
for leftover in .hidden-leftover dir-leftover; do
  [ -e "$repo/.claude/commands/nase/workspace/$leftover.md" ] && leftover_ok=0
  grep -qF "$leftover" <<<"$out" && leftover_ok=0
done
assert_equals "hidden files and directories under skills/ are skipped silently" "$leftover_ok" "1"

wrapper="$repo/.claude/commands/nase/workspace/read-only.md"
if [ -f "$wrapper" ]; then
  printf 'PASS  workspace wrapper generated\n'
  pass=$((pass + 1))
  content=$(cat "$wrapper")
  assert_contains "wrapper escapes quotes" "$content" 'description: "Read-only skill with \"quotes\" and C:\\tmp\\skill"'
  assert_contains "inline allowed-tools forwarded" "$content" "allowed-tools: Bash(read-only:*)"
  assert_contains "list disallowed-tools key forwarded" "$content" "disallowed-tools:"
  assert_contains "list disallowed-tools Bash forwarded" "$content" "  - Bash"
  assert_contains "list disallowed-tools Edit forwarded" "$content" "  - Edit"
  assert_contains "wrapper points back at the source skill" "$content" \
    'Read `workspace/skills/read-only.md` and follow every step exactly as written.'
  assert_contains "wrapper forwards the arguments placeholder" "$content" '$ARGUMENTS'
  assert_equals "workspace wrapper mode is readable" "$(file_mode "$wrapper")" "644"
else
  printf 'FAIL  workspace wrapper generated\n' >&2
  fail=$((fail + 1))
fi

native_skill="$repo/.claude/skills/nase-workspace-read-only/SKILL.md"
if [ ! -e "$native_skill" ]; then
  printf 'PASS  native workspace skill is not generated\n'
  pass=$((pass + 1))
else
  printf 'FAIL  native workspace skill should not be generated\n' >&2
  fail=$((fail + 1))
fi

if [ -f "$repo/.claude/skills/playwright-cli/SKILL.md" ]; then
  printf 'PASS  hand-written local skill preserved\n'
  pass=$((pass + 1))
else
  printf 'FAIL  hand-written local skill preserved\n' >&2
  fail=$((fail + 1))
fi

if [ ! -e "$repo/.claude/skills/nase-workspace-orphan" ]; then
  printf 'PASS  generated native skill mirror removed\n'
  pass=$((pass + 1))
else
  printf 'FAIL  orphaned generated native skill removed\n' >&2
  fail=$((fail + 1))
fi

if [ ! -e "$repo/.claude/commands/nase/workspace/Unsafe_Name.md" ]; then
  printf 'PASS  unsafe workspace skill name is skipped\n'
  pass=$((pass + 1))
else
  printf 'FAIL  unsafe workspace skill name is skipped\n' >&2
  fail=$((fail + 1))
fi

if [ ! -e "$repo/.claude/commands/nase/workspace/ghost.md" ]; then
  printf 'PASS  orphaned wrapper without a source skill is removed\n'
  pass=$((pass + 1))
else
  printf 'FAIL  orphaned wrapper without a source skill is removed\n' >&2
  fail=$((fail + 1))
fi

long_wrapper="$repo/.claude/commands/nase/workspace/long-desc.md"
if [ -f "$long_wrapper" ]; then
  printf 'PASS  long description wrapper generated\n'
  pass=$((pass + 1))
  long_desc_line=$(grep '^description: "' "$long_wrapper" || true)
  long_desc=${long_desc_line#description: \"}
  long_desc=${long_desc%\"}
  assert_lte "long description is capped" "${#long_desc}" 240
  assert_contains "long description keeps trigger terms" "$long_desc" "workspace skill"
  assert_contains "long description indicates truncation" "$long_desc" "..."
  assert_equals "rewritten stale wrapper mode is readable" "$(file_mode "$long_wrapper")" "644"
else
  printf 'FAIL  long description wrapper generated\n' >&2
  fail=$((fail + 1))
fi

multiline_wrapper="$repo/.claude/commands/nase/workspace/multiline-desc.md"
if [ -f "$multiline_wrapper" ]; then
  printf 'PASS  multiline description wrapper generated\n'
  pass=$((pass + 1))
  multiline_content=$(cat "$multiline_wrapper")
  assert_contains "multiline description keeps content" "$multiline_content" 'description: "Multiline workspace skill keeps discovery terms. Trigger on alpha beta gamma."'
  assert_contains "multiline allowed-tools forwarded" "$multiline_content" "allowed-tools: Bash(multiline:*)"
else
  printf 'FAIL  multiline description wrapper generated\n' >&2
  fail=$((fail + 1))
fi

assert_json_reload "reloadSkills true after wrapper sync" "$out"
assert_contains "warning-only backup status does not abort" "$out" "no successful backup recorded yet"
assert_contains "backup-target-only local paths does not abort" "$out" "backup target not reachable"
assert_contains "old tech trend is archived" "$(cat "$repo/workspace/kb/general/tech-trends-archive-2020.md")" "old trend"
assert_contains "future tech trend stays live" "$(cat "$repo/workspace/kb/general/tech-trends.md")" "future trend"
assert_contains "old ad hoc trend (the live /nase:learn header) is archived" "$(cat "$repo/workspace/kb/general/tech-trends-archive-2020.md")" "old adhoc trend"
assert_contains "future ad hoc trend stays live" "$(cat "$repo/workspace/kb/general/tech-trends.md")" "future adhoc trend"
assert_not_contains "old ad hoc trend leaves the live file" "$(cat "$repo/workspace/kb/general/tech-trends.md")" "old adhoc trend"

# A pending journal bypasses the source-exists gate so missing-source recovery
# is reported instead of silently abandoned.
python3 - "$repo" <<'PY'
import importlib.util
import sys
from pathlib import Path
from unittest import mock

root = Path(sys.argv[1])
script = root / ".claude/scripts/workspace-archive.py"
spec = importlib.util.spec_from_file_location("workspace_archive", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
source = root / "workspace/kb/general/tech-trends.md"
source.write_text(
    "# Tech Trends\n\n## Tech Digest — 2020-01-01\n\npending missing source\n",
    encoding="utf-8",
)
real_replace = module.atomic_replace


def fail_source_replace(path, content, validate, snapshot):
    if path == source:
        raise OSError("source replace failed")
    return real_replace(path, content, validate, snapshot)


with mock.patch.object(module, "atomic_replace", side_effect=fail_source_replace):
    try:
        module.rotate_tech_trends(root)
    except OSError:
        pass
assert module.journal_path(root, "tech-trends").exists()
source.unlink()
PY

pending_out=$(cd "$repo" && bash .claude/hooks/session-start.sh 2>&1)
assert_contains "pending tech journal bypasses missing source gate" "$pending_out" "tech digest archival failed"
if [ -f "$repo/.nase-locks/workspace-archive-tech-trends.json" ]; then
  printf 'PASS  missing source preserves pending tech journal\n'
  pass=$((pass + 1))
else
  printf 'FAIL  missing source preserves pending tech journal\n' >&2
  fail=$((fail + 1))
fi
rm "$repo/.nase-locks/workspace-archive-tech-trends.json"
printf '# Tech Trends\n' > "$repo/workspace/kb/general/tech-trends.md"

chmod 0600 "$wrapper"
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
rc=$?
if [ "$rc" -eq 0 ]; then
  printf 'PASS  session-start exits cleanly on mode-only repair\n'
  pass=$((pass + 1))
else
  printf 'FAIL  session-start exits cleanly on mode-only repair (rc=%s)\n      out: %s\n' "$rc" "$out" >&2
  fail=$((fail + 1))
fi
assert_equals "unchanged wrapper mode is repaired" "$(file_mode "$wrapper")" "644"
assert_json_reload "mode-only repair does not reload skills" "$out" false

cat > "$repo/workspace/logs/.backup-status" <<'STATUS'
2026-05-28T10:00:00 [OK] created nase-backup-20260528-100000.zip (1M)
2026-05-28T11:00:00 [OK] workspace unchanged since last archive - skipped (nase-backup-20260528-100000.zip retained)
2026-05-28T12:00:00 [OK] last archive is 5s old - throttled (backup_min_interval_minutes: 30)
2026-05-28T12:00:01 [OK] retention cleanup: removed 1 old backup(s) (policy: days:30)
STATUS
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_contains "throttle and retention lines are not a good backup" "$out" "last good backup: 2026-05-28T11:00:00"

# A successful run logs its warnings before the closing `[OK] created` line.
cat > "$repo/workspace/logs/.backup-status" <<'STATUS'
2026-05-28T09:00:00 [ERROR] zip failed (exit 12)
2026-05-28T10:00:00 [WARNING] skipped a commit summary containing a credential-like value
2026-05-28T10:00:01 [OK] created nase-backup-20260528-100001.zip (1M)
2026-05-28T10:00:02 [OK] retention cleanup: removed 1 old backup(s) (policy: days:30)
STATUS
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_contains "warning logged before the closing OK line is surfaced" "$out"   "last backup had an issue — 2026-05-28T10:00:00 [WARNING] skipped a commit summary"
assert_not_contains "an error older than the last good backup is not replayed" "$out" "zip failed"

printf '%s\n' '2026-05-28T11:00:00 [OK] workspace unchanged since last archive - skipped (x retained)'   >> "$repo/workspace/logs/.backup-status"
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_not_contains "a later clean run clears the surfaced warning" "$out" "last backup had an issue"

printf '%s [OK] created nase-backup-fresh.zip (1M)\n' "$(date +%Y-%m-%dT%H:%M:%S)" > "$repo/workspace/logs/.backup-status"
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_not_contains "a fresh backup is not called stale" "$out" "no successful backup in the last"
assert_not_contains "no unfinished-run warning without a record" "$out" "never finished"

printf '%s\n' '2020-01-02T03:04:05 [OK] created nase-backup-20200102-030405.zip (1M)' > "$repo/workspace/logs/.backup-status"
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_contains "an old last-good date is called stale" "$out" "no successful backup in the last 3 days"

mkdir -p "$repo/.nase-locks"
printf '2020-01-02T03:04:05\n' > "$repo/.nase-locks/backup-running"
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_not_contains "a run that just started is not called unfinished" "$out" "never finished"
touch -t 202001020304 "$repo/.nase-locks/backup-running"
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_contains "a killed backup run is surfaced" "$out" "a backup started at 2020-01-02T03:04:05 never finished"
rm "$repo/.nase-locks/backup-running"

cp "$repo/.local-paths" "$repo/.local-paths.bak"
{
  printf 'SomeRepo=%s\n' "$fixture/missing-repo"
  printf 'SomeRepo-ai-attribution=on\n'
  printf 'OtherRepo-ai-attribution=off\n'
} >> "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/session-start.sh)
assert_contains "missing repo path is still warned" "$out" "repo path not found: $fixture/missing-repo"
assert_not_contains "ai-attribution setting is not read as a repo path (on)" "$out" "repo path not found: on"
assert_not_contains "ai-attribution setting is not read as a repo path (off)" "$out" "repo path not found: off"
mv "$repo/.local-paths.bak" "$repo/.local-paths"

# A .local-paths with no backup-target= line must not abort the hook: grep exits 1
# there, and pipefail would otherwise kill the script and drop every diagnostic.
cp "$repo/.local-paths" "$repo/.local-paths.bak"
printf 'Repo=%s\n' "$fixture/no-target-missing-repo" > "$repo/.local-paths"
rc=0
out=$(cd "$repo" && bash .claude/hooks/session-start.sh 2>&1) || rc=$?
assert_equals "missing backup-target line does not abort session-start" "$rc" "0"
assert_contains "diagnostics after the target check still run without backup-target" "$out" "repo path not found: $fixture/no-target-missing-repo"
mv "$repo/.local-paths.bak" "$repo/.local-paths"

# NASE_ROOT exported by hook-dispatch.sh must win over the cwd's git toplevel.
outside="$fixture/outside-non-git"
mkdir -p "$outside"
cp "$repo/.local-paths" "$repo/.local-paths.bak"
printf 'Repo=%s\n' "$fixture/override-missing-repo" > "$repo/.local-paths"
rc=0
out=$(cd "$outside" && NASE_ROOT="$repo" bash "$repo/.claude/hooks/session-start.sh" 2>&1) || rc=$?
assert_equals "NASE_ROOT override from a non-git cwd exits 0" "$rc" "0"
assert_contains "NASE_ROOT override reads the overridden workspace" "$out" "repo path not found: $fixture/override-missing-repo"
assert_not_contains "NASE_ROOT override does not fall into the not-in-git error" "$out" "not in a git repo"
other="$fixture/other-git"
mkdir -p "$other"
git -C "$other" init -q
rc=0
out=$(cd "$other" && NASE_ROOT="$repo" bash "$repo/.claude/hooks/session-start.sh" 2>&1) || rc=$?
assert_contains "NASE_ROOT override beats a different git repo cwd" "$out" "repo path not found: $fixture/override-missing-repo"
assert_equals "NASE_ROOT override leaves the other repo's workspace untouched" "$(test -e "$other/workspace" && echo yes || echo no)" "no"
mv "$repo/.local-paths.bak" "$repo/.local-paths"

printf '\n--- %s pass, %s fail ---\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
