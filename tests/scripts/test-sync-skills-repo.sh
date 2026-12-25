#!/usr/bin/env bash
# Regression test for .claude/scripts/sync_skills_repo.sh.
#
# The script always works on the repo it lives in, so each case copies it into a
# throwaway tree and points it at a local bare remote.
set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

SCRIPT="$ROOT/.claude/scripts/sync_skills_repo.sh"
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

# The mirror commits inside the script. check-all runs tests with
# GIT_CONFIG_GLOBAL=/dev/null, so a machine's identity is not available.
export GIT_AUTHOR_NAME="nase test" GIT_AUTHOR_EMAIL="nase-test@example.com"
export GIT_COMMITTER_NAME="nase test" GIT_COMMITTER_EMAIL="nase-test@example.com"

new_tree() {
  local tree="$TMPROOT/$1"
  mkdir -p "$tree/.claude/scripts" "$tree/workspace/skills"
  cp "$SCRIPT" "$tree/.claude/scripts/sync_skills_repo.sh"
  printf '%s\n' "$tree"
}

run_sync() {
  local tree="$1" tag="$2" rc
  # No set -e toggle: the file runs with set -uo pipefail, so a failure is
  # captured instead of aborting the whole test.
  bash "$tree/.claude/scripts/sync_skills_repo.sh" >"$TMPROOT/$tag.out" 2>&1
  rc=$?
  printf '%s\n' "$rc" >"$TMPROOT/$tag.rc"
}

rc_of() { cat "$TMPROOT/$1.rc"; }

# --- 1. no remote configured: guidance, exit 0 ---
tree=$(new_tree unconfigured)
run_sync "$tree" unconfigured
[[ "$(rc_of unconfigured)" == 0 ]] && pass "unconfigured mirror exits 0" || fail "unconfigured mirror exits 0 (rc=$(rc_of unconfigured))"
assert_contains "unconfigured mirror prints guidance" "$TMPROOT/unconfigured.out" "No mirror configured"

# --- 2. first sync pushes the skills ---
tree=$(new_tree configured)
remote="$TMPROOT/remote.git"
# Its default branch is not main, so a new clone does not check out what the script pushed.
git init --bare -q -b master "$remote"
printf '%s\n' "$remote" >"$tree/workspace/.skills-repo-remote"
printf 'skill a\n' >"$tree/workspace/skills/a.md"
printf 'skill b\n' >"$tree/workspace/skills/b.md"
run_sync "$tree" first
[[ "$(rc_of first)" == 0 ]] && pass "first sync exits 0" || fail "first sync exits 0 (rc=$(rc_of first))"
mirrored=$(git -C "$remote" ls-tree -r --name-only main | sort | tr '\n' ' ')
[[ "$mirrored" == "skills/a.md skills/b.md " ]] && pass "first sync mirrors both skills" \
  || fail "first sync mirrors both skills (got: $mirrored)"

# --- 3. unchanged tree: no new commit ---
head_before=$(git -C "$remote" rev-parse main)
run_sync "$tree" unchanged
[[ "$(rc_of unchanged)" == 0 ]] && pass "unchanged sync exits 0" || fail "unchanged sync exits 0 (rc=$(rc_of unchanged))"
assert_contains "unchanged sync says so" "$TMPROOT/unchanged.out" "skills mirror up to date"
[[ "$(git -C "$remote" rev-parse main)" == "$head_before" ]] && pass "unchanged sync pushes no commit" \
  || fail "unchanged sync pushes no commit"

# --- 4. edits and deletions propagate ---
rm "$tree/workspace/skills/b.md"
printf 'skill c\n' >"$tree/workspace/skills/c.md"
run_sync "$tree" changed
[[ "$(rc_of changed)" == 0 ]] && pass "changed sync exits 0" || fail "changed sync exits 0 (rc=$(rc_of changed))"
mirrored=$(git -C "$remote" ls-tree -r --name-only main | sort | tr '\n' ' ')
[[ "$mirrored" == "skills/a.md skills/c.md " ]] && pass "changed sync adds and removes" \
  || fail "changed sync adds and removes (got: $mirrored)"

# --- 5. a mirror with a broken .git: the outer repository is untouched ---
git init -q -b main "$tree"
git init --bare -q "$TMPROOT/outer.git"
printf 'committed\n' >"$tree/notes.txt"
printf 'workspace/\n' >"$tree/.gitignore"
git -C "$tree" add -A
git -C "$tree" commit -qm base
git -C "$tree" remote add origin "$TMPROOT/outer.git"
git -C "$tree" push -q origin main
mirror="$tree/workspace/tmp/skills-mirror"
for damage in head empty; do
  printf 'uncommitted edit\n' >"$tree/notes.txt"
  if [[ $damage == head ]]; then
    rm "$mirror/.git/HEAD"
  else
    rm -rf "$mirror/.git"
    mkdir "$mirror/.git"
  fi
  printf 'skill d %s\n' "$damage" >"$tree/workspace/skills/d.md"
  run_sync "$tree" "broken-$damage"
  [[ "$(rc_of "broken-$damage")" == 0 ]] && pass "broken mirror ($damage) sync exits 0" \
    || fail "broken mirror ($damage) sync exits 0 (rc=$(rc_of "broken-$damage"))"
  [[ "$(cat "$tree/notes.txt")" == "uncommitted edit" ]] && pass "broken mirror ($damage) keeps the outer edit" \
    || fail "broken mirror ($damage) keeps the outer edit (got: $(cat "$tree/notes.txt"))"
  [[ -z "$(git -C "$mirror" rev-parse --show-prefix 2>&1)" ]] && pass "broken mirror ($damage) is cloned again" \
    || fail "broken mirror ($damage) is cloned again"
  [[ "$(git -C "$remote" show main:skills/d.md)" == "skill d $damage" ]] && pass "broken mirror ($damage) still pushes" \
    || fail "broken mirror ($damage) still pushes"
done

# --- 6. a clone that fails leaves no folder behind ---
tree=$(new_tree unreachable)
printf '%s\n' "$TMPROOT/no-such-remote.git" >"$tree/workspace/.skills-repo-remote"
run_sync "$tree" unreachable
[[ "$(rc_of unreachable)" == 1 ]] && pass "failed clone exits 1" || fail "failed clone exits 1 (rc=$(rc_of unreachable))"
[[ ! -e "$tree/workspace/tmp/skills-mirror" ]] && pass "failed clone leaves no mirror" || fail "failed clone leaves no mirror"

if (( failures > 0 )); then
  printf '\n%d sync-skills assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nAll sync-skills-repo tests passed.\n'
