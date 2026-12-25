#!/usr/bin/env bash
# Regression tests for .claude/scripts/worktree-sweep.py.
#
# The sweep decides what is safe to delete permanently, so these tests pin the two
# directions that matter: work with no future is removed (merged PR, or stale with
# nothing unique), and everything that could still hold work is kept. `gh` is a PATH
# shim keyed by commit SHA, so no network is involved.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/worktree-sweep.py"
TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' EXIT
# shellcheck source=tests/lib/fake-cli.sh
source "$ROOT/tests/lib/fake-cli.sh"

failures=0

report() {
  local ok="$1" name="$2" detail="${3:-}"
  if [[ "$ok" -eq 0 ]]; then
    printf 'PASS  %s\n' "$name"
  else
    printf 'FAIL  %s%s\n' "$name" "${detail:+: $detail}" >&2
    failures=$((failures + 1))
  fi
}

assert_jq() {
  local name="$1" file="$2" filter="$3"
  if jq -e "$filter" "$file" >/dev/null 2>&1; then
    report 0 "$name"
  else
    report 1 "$name" "$(jq -c '[.items[] | {name, category, reason}]' "$file" 2>/dev/null)"
  fi
}

assert_exists() {
  local name="$1" path="$2"
  if [[ -e "$path" ]]; then report 0 "$name"; else report 1 "$name" "missing $path"; fi
}

assert_absent() {
  local name="$1" path="$2"
  if [[ ! -e "$path" ]]; then report 0 "$name"; else report 1 "$name" "still present $path"; fi
}

# assert_skip <name> <apply output> <worktree> <reason>
assert_skip() {
  if grep -qF "SKIP $3 - $4" "$2"; then report 0 "$1"; else report 1 "$1" "$(cat "$2")"; fi
}

g() { git -c core.hooksPath=/dev/null -c commit.gpgsign=false "$@"; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

SHIM="$TMPDIR_TEST/shim"
GH_STATE="$TMPDIR_TEST/gh-state"
mkdir -p "$SHIM" "$GH_STATE"
cat > "$SHIM/gh" <<'EOF'
#!/usr/bin/env bash
# Fake `gh api repos/o/r/commits/<sha>/pulls`. State lives in $GH_STATE/<sha>.json, or
# $GH_STATE/<sha>.missing for a commit GitHub has never seen.
sha=$(printf '%s\n' "$@" | sed -n 's#.*commits/\([0-9a-f]*\)/pulls#\1#p')
if [[ -f "$GH_STATE/$sha.missing" ]]; then
  echo 'gh: No commit found for SHA: '"$sha"' (HTTP 422)' >&2
  exit 1
fi
if [[ -f "$GH_STATE/$sha.error" ]]; then
  echo 'gh: API request failed: bad credentials' >&2
  exit 1
fi
if [[ -f "$GH_STATE/$sha.json" ]]; then cat "$GH_STATE/$sha.json"; else echo '[]'; fi
EOF
fake_cli "$SHIM/gh"
export GH_STATE
export PATH="$SHIM:$PATH"

# An old fixed timestamp, well past the 14-day staleness threshold, so the tests do not
# depend on the clock.
OLD_DATE='@1788220800 +0000'
OLD_TOUCH=202609010000

REPO="$TMPDIR_TEST/repo"
WT="$TMPDIR_TEST/worktrees"
mkdir -p "$REPO" "$WT"
g -C "$REPO" init -q -b main
g -C "$REPO" remote add origin https://github.com/acme/widget.git
# The base commit is old too: a stale default-tip worktree points at it, and a young
# commit there would defeat that fixture's staleness.
GIT_AUTHOR_DATE="$OLD_DATE" GIT_COMMITTER_DATE="$OLD_DATE" \
  g -C "$REPO" commit -q --allow-empty -m base
old_sha=$(g -C "$REPO" rev-parse HEAD)

# add_wt <dir name> <branch> -> prints HEAD sha, one commit past base so each is distinct
add_wt() {
  g -C "$REPO" worktree add -q -b "$2" "$WT/$1" main
  g -C "$WT/$1" commit -q --allow-empty -m "$2"
  g -C "$WT/$1" rev-parse HEAD
}

# add_wt_old <dir name> <branch> -> same, but the commit and the directory are old
# enough to be stale.
add_wt_old() {
  g -C "$REPO" worktree add -q -b "$2" "$WT/$1" main
  GIT_AUTHOR_DATE="$OLD_DATE" GIT_COMMITTER_DATE="$OLD_DATE" \
    g -C "$WT/$1" commit -q --allow-empty -m "$2"
  touch -t "$OLD_TOUCH" "$WT/$1"
  g -C "$WT/$1" rev-parse HEAD
}

merged_json='[{"number":7,"state":"closed","merged_at":"2026-01-01T00:00:00Z"}]'
open_json='[{"number":8,"state":"open","merged_at":null}]'
closed_json='[{"number":9,"state":"closed","merged_at":null}]'

sha=$(add_wt merged br-merged);       printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
sha=$(add_wt open br-open);           printf '%s' "$open_json" > "$GH_STATE/$sha.json"
sha=$(add_wt dirty br-dirty);         printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
echo wip > "$WT/dirty/scratch.txt"
sha=$(add_wt unpushed br-unpushed);   : > "$GH_STATE/$sha.missing"
sha=$(add_wt nopr br-nopr);           printf '%s' "$closed_json" > "$GH_STATE/$sha.json"
sha=$(add_wt locked br-locked);       printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
g -C "$REPO" worktree lock "$WT/locked"
sha=$(add_wt .quar.nase-cleanup-abc br-quar); printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
g -C "$REPO" worktree lock "$WT/.quar.nase-cleanup-abc"
sha=$(add_wt moved br-moved);         printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
mkdir "$WT/not-a-worktree"

# An ignored file (.env) is local-only content: `git status --porcelain` hides it, and
# removing the worktree deletes it.
printf '.env\n' > "$REPO/.git/info/exclude"
sha=$(add_wt ignored br-ignored);     printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
echo SECRET=1 > "$WT/ignored/.env"

# A fresh worktree sits at the default branch tip, where commits/{sha}/pulls returns the
# merged PR that produced that tip. That PR is not this worktree's work.
g -C "$REPO" worktree add -q -b br-fresh "$WT/fresh" main
fresh_sha=$(g -C "$WT/fresh" rev-parse HEAD)
printf '%s' "$merged_json" > "$GH_STATE/$fresh_sha.json"
g -C "$REPO" update-ref refs/remotes/origin/main "$fresh_sha"

# Stale worktrees: same shapes as above, but old enough that the sweep acts on them.
sha=$(add_wt_old aged-nopr br-aged-nopr)          # GitHub knows the commit, no PR does
sha=$(add_wt_old aged-closed br-aged-closed);     printf '%s' "$closed_json" > "$GH_STATE/$sha.json"
aged_unpushed_sha=$(add_wt_old aged-unpushed br-aged-unpushed); : > "$GH_STATE/$aged_unpushed_sha.missing"
sha=$(add_wt_old aged-ignored br-aged-ignored);   printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
echo SECRET=1 > "$WT/aged-ignored/.env"
touch -t "$OLD_TOUCH" "$WT/aged-ignored"
sha=$(add_wt_old aged-dirty br-aged-dirty);       printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
echo wip > "$WT/aged-dirty/scratch.txt"
touch -t "$OLD_TOUCH" "$WT/aged-dirty"
sha=$(add_wt_old aged-locked br-aged-locked);     printf '%s' "$merged_json" > "$GH_STATE/$sha.json"
g -C "$REPO" worktree lock "$WT/aged-locked"
sha=$(add_wt_old aged-ghfail br-aged-ghfail);     : > "$GH_STATE/$sha.error"

# A stale worktree at the default branch tip. origin/HEAD pins the old base commit, so
# HEAD is a tip without being this worktree's work.
g -C "$REPO" update-ref refs/remotes/origin/HEAD "$old_sha"
g -C "$REPO" worktree add -q -b br-aged-fresh "$WT/aged-fresh" "$old_sha"
touch -t "$OLD_TOUCH" "$WT/aged-fresh"

# A stale detached worktree whose commit no branch holds: apply must pin it with a
# nase-salvage branch before removing the directory, or the commit is gone.
g -C "$REPO" worktree add -q --detach "$WT/aged-detached" main
GIT_AUTHOR_DATE="$OLD_DATE" GIT_COMMITTER_DATE="$OLD_DATE" \
  g -C "$WT/aged-detached" commit -q --allow-empty -m orphan-old
detached_sha=$(g -C "$WT/aged-detached" rev-parse HEAD)
: > "$GH_STATE/$detached_sha.missing"
touch -t "$OLD_TOUCH" "$WT/aged-detached"

# Two more stale detached worktrees with commits no ref holds. Neither is classed
# `salvageable`: one is unpushed but holds only an ignored file, the other is a commit
# GitHub still serves but no PR contains. Removal must pin both, whatever the category
# says.
g -C "$REPO" worktree add -q --detach "$WT/aged-detached-ignored" main
GIT_AUTHOR_DATE="$OLD_DATE" GIT_COMMITTER_DATE="$OLD_DATE" \
  g -C "$WT/aged-detached-ignored" commit -q --allow-empty -m orphan-ignored
detached_ignored_sha=$(g -C "$WT/aged-detached-ignored" rev-parse HEAD)
: > "$GH_STATE/$detached_ignored_sha.missing"
echo SECRET=1 > "$WT/aged-detached-ignored/.env"
touch -t "$OLD_TOUCH" "$WT/aged-detached-ignored"

g -C "$REPO" worktree add -q --detach "$WT/aged-detached-nopr" main
GIT_AUTHOR_DATE="$OLD_DATE" GIT_COMMITTER_DATE="$OLD_DATE" \
  g -C "$WT/aged-detached-nopr" commit -q --allow-empty -m orphan-nopr
detached_nopr_sha=$(g -C "$WT/aged-detached-nopr" rev-parse HEAD)
touch -t "$OLD_TOUCH" "$WT/aged-detached-nopr"

OUT="$TMPDIR_TEST/report.json"
python3 -I "$SCRIPT" scan --root "$WT" --out "$OUT" > "$TMPDIR_TEST/scan.txt"

assert_jq "merged PR is removable" "$OUT" '.items[] | select(.name=="merged") | .category=="removable"'
assert_jq "locked quarantine of a merged PR is removable" "$OUT" '.items[] | select(.name==".quar.nase-cleanup-abc") | .category=="removable"'
assert_jq "open PR is kept" "$OUT" '.items[] | select(.name=="open") | .category=="keep-open-pr"'
assert_jq "untracked file keeps a merged worktree" "$OUT" '.items[] | select(.name=="dirty") | .category=="keep-dirty"'
assert_jq "commit GitHub never saw is unpushed" "$OUT" '.items[] | select(.name=="unpushed") | .category=="keep-unpushed"'
assert_jq "closed unmerged PR is not removable" "$OUT" '.items[] | select(.name=="nopr") | .category=="keep-no-pr"'
assert_jq "foreign lock is kept" "$OUT" '.items[] | select(.name=="locked") | .category=="keep-locked"'
assert_jq "plain directory is unreadable, never removable" "$OUT" '.items[] | select(.name=="not-a-worktree") | .category=="keep-unreadable"'
assert_jq "ignored .env keeps a young merged worktree" "$OUT" '.items[] | select(.name=="ignored") | .category=="keep-dirty"'
assert_jq "fresh worktree at the default tip is not removable" "$OUT" '.items[] | select(.name=="fresh") | .category=="keep-no-pr"'
assert_jq "stale worktree with no PR is removable" "$OUT" '.items[] | select(.name=="aged-nopr") | .category=="removable"'
assert_jq "stale closed-unmerged PR is removable" "$OUT" '.items[] | select(.name=="aged-closed") | .category=="removable"'
assert_jq "stale unpushed commit is salvageable" "$OUT" '.items[] | select(.name=="aged-unpushed") | .category=="salvageable"'
assert_jq "stale ignored-only dirt is removable" "$OUT" '.items[] | select(.name=="aged-ignored") | .category=="removable"'
assert_jq "stale tracked change still keeps the worktree" "$OUT" '.items[] | select(.name=="aged-dirty") | .category=="keep-dirty"'
assert_jq "stale foreign lock still keeps the worktree" "$OUT" '.items[] | select(.name=="aged-locked") | .category=="keep-locked"'
assert_jq "stale default-tip worktree is removable" "$OUT" '.items[] | select(.name=="aged-fresh") | .category=="removable"'
assert_jq "stale detached unpushed commit is salvageable" "$OUT" '.items[] | select(.name=="aged-detached") | .category=="salvageable"'
assert_jq "removable is exactly the nine spent worktrees" "$OUT" \
  '[.items[] | select(.category=="removable") | .name] | sort == [".quar.nase-cleanup-abc","aged-closed","aged-detached-ignored","aged-detached-nopr","aged-fresh","aged-ignored","aged-nopr","merged","moved"]'
assert_jq "salvageable is exactly the two stale unpushed worktrees" "$OUT" \
  '[.items[] | select(.category=="salvageable") | .name] | sort == ["aged-detached","aged-unpushed"]'

# A session commits into a removable worktree between scan and apply.
g -C "$WT/moved" commit -q --allow-empty -m late

python3 -I "$SCRIPT" apply --root "$WT" --report "$OUT" > "$TMPDIR_TEST/apply.txt"

assert_absent "apply removes the merged worktree" "$WT/merged"
assert_absent "apply unlocks and removes the quarantine" "$WT/.quar.nase-cleanup-abc"
assert_absent "apply removes the stale no-PR worktree" "$WT/aged-nopr"
assert_absent "apply removes the stale closed-PR worktree" "$WT/aged-closed"
assert_absent "apply removes the stale ignored-only worktree" "$WT/aged-ignored"
assert_absent "apply removes the stale default-tip worktree" "$WT/aged-fresh"
assert_absent "apply removes the stale unpushed worktree" "$WT/aged-unpushed"
assert_absent "apply removes the stale detached worktree" "$WT/aged-detached"
salvaged=$(g -C "$REPO" rev-parse nase-salvage/aged-detached 2>/dev/null || echo missing)
if [[ "$salvaged" == "$detached_sha" ]]; then
  report 0 "the salvage branch holds the detached commit"
else
  report 1 "the salvage branch holds the detached commit" "branch at $salvaged, commit $detached_sha"
fi
for pair in "aged-detached-ignored $detached_ignored_sha" "aged-detached-nopr $detached_nopr_sha"; do
  read -r name want <<<"$pair"
  assert_absent "apply removes $name" "$WT/$name"
  got=$(g -C "$REPO" rev-parse --verify -q "refs/heads/nase-salvage/$name" || echo missing)
  if [[ "$got" == "$want" ]]; then
    report 0 "a removable detached commit is pinned before removal ($name)"
  else
    report 1 "a removable detached commit is pinned before removal ($name)" "branch at $got, commit $want"
  fi
done
salvaged_branch=$(g -C "$REPO" rev-parse br-aged-unpushed 2>/dev/null || echo missing)
if [[ "$salvaged_branch" == "$aged_unpushed_sha" ]]; then
  report 0 "the unpushed worktree's branch still holds its commit"
else
  report 1 "the unpushed worktree's branch still holds its commit" "branch at $salvaged_branch, commit $aged_unpushed_sha"
fi
assert_exists "apply keeps a worktree whose HEAD moved after scan" "$WT/moved"
assert_exists "apply keeps the young ignored .env" "$WT/ignored/.env"
assert_exists "apply keeps the fresh worktree" "$WT/fresh"
assert_exists "apply keeps the open-PR worktree" "$WT/open"
assert_exists "apply keeps the dirty worktree and its file" "$WT/dirty/scratch.txt"
assert_exists "apply keeps the stale dirty worktree" "$WT/aged-dirty"
assert_exists "apply keeps the unpushed worktree" "$WT/unpushed"
assert_exists "apply keeps the stale foreign-locked worktree" "$WT/aged-locked"
assert_exists "apply keeps the unreadable worktree" "$WT/aged-ghfail"
assert_exists "apply keeps the plain directory" "$WT/not-a-worktree"

if grep -q 'SKIP moved - HEAD moved since scan' "$TMPDIR_TEST/apply.txt"; then
  report 0 "apply names why it skipped the moved worktree"
else
  report 1 "apply names why it skipped the moved worktree" "$(cat "$TMPDIR_TEST/apply.txt")"
fi

if worktrees=$(g -C "$REPO" worktree list --porcelain) \
  && grep -q "worktree .*/merged$" <<<$worktrees; then
  report 1 "git no longer lists the removed worktree"
else
  report 0 "git no longer lists the removed worktree"
fi

# A default branch that moved on. Its own repo and root, because the fixtures above need
# their base commit to stay the tip.
HREPO="$TMPDIR_TEST/history-repo"
HWT="$TMPDIR_TEST/history-worktrees"
mkdir -p "$HREPO" "$HWT"
g -C "$HREPO" init -q -b main
g -C "$HREPO" remote add origin https://github.com/acme/widget.git
printf '.env\n' > "$HREPO/.git/info/exclude"
export GIT_AUTHOR_DATE="$OLD_DATE" GIT_COMMITTER_DATE="$OLD_DATE"
echo base > "$HREPO/tracked.txt"
g -C "$HREPO" add tracked.txt
g -C "$HREPO" commit -q -m history-base
base_sha=$(g -C "$HREPO" rev-parse HEAD)
printf '%s' "$merged_json" > "$GH_STATE/$base_sha.json"
g -C "$HREPO" worktree add -q -b br-behind "$HWT/behind" main
g -C "$HREPO" worktree add -q -b br-aged-behind "$HWT/aged-behind" main
touch -t "$OLD_TOUCH" "$HWT/aged-behind"

# hist_wt <dir name> <gh state suffix> <gh state content> -> a branch with one own commit
hist_wt() {
  local commit
  g -C "$HREPO" worktree add -q -b "br-$1" "$HWT/$1" "$base_sha"
  g -C "$HWT/$1" commit -q --allow-empty -m "$1"
  commit=$(g -C "$HWT/$1" rev-parse HEAD)
  printf '%s' "$3" > "$GH_STATE/$commit.$2"
}
hist_wt merge-commit json "$merged_json"
hist_wt aged-open-ignored json "$open_json"
hist_wt aged-ghfail-ignored error ''
hist_wt young-ghfail-ignored error ''
for name in aged-open-ignored aged-ghfail-ignored young-ghfail-ignored; do
  echo SECRET=1 > "$HWT/$name/.env"
done
touch -t "$OLD_TOUCH" "$HWT/aged-open-ignored" "$HWT/aged-ghfail-ignored"
# `git status` does not report a change behind an assume-unchanged flag.
hist_wt hidden-change json "$merged_json"
g -C "$HWT/hidden-change" update-index --assume-unchanged tracked.txt
echo wip > "$HWT/hidden-change/tracked.txt"
# Clean at scan time. Each one changes before apply.
late_worktrees=(late-ignored late-untracked late-locked late-merge)
for name in "${late_worktrees[@]}"; do hist_wt "$name" json "$merged_json"; done
g -C "$HREPO" merge -q --no-ff -m merge-pr br-merge-commit
g -C "$HREPO" update-ref refs/remotes/origin/main main
g -C "$HREPO" update-ref refs/remotes/origin/HEAD main

# The remote tip names a parent that is not in the object store, so git cannot list the
# default branch history.
BREPO="$TMPDIR_TEST/broken-history-repo"
mkdir -p "$BREPO"
g -C "$BREPO" init -q -b main
g -C "$BREPO" remote add origin https://github.com/acme/widget.git
g -C "$BREPO" commit -q --allow-empty -m broken-base
g -C "$BREPO" worktree add -q -b br-broken "$HWT/broken-history" main
printf '%s' "$merged_json" > "$GH_STATE/$(g -C "$BREPO" rev-parse HEAD).json"
broken_tip=$(printf 'tree %s\nparent %040d\nauthor t <t@example.com> 1788220800 +0000\ncommitter t <t@example.com> 1788220800 +0000\n\nbroken\n' \
  "$(g -C "$BREPO" rev-parse 'HEAD^{tree}')" 1 | g -C "$BREPO" hash-object -t commit -w --stdin)
g -C "$BREPO" update-ref refs/remotes/origin/main "$broken_tip"

# No remote default branch ref at all, so nothing shows whose commit HEAD is.
NREPO="$TMPDIR_TEST/no-default-repo"
mkdir -p "$NREPO"
g -C "$NREPO" init -q -b develop
g -C "$NREPO" remote add origin https://github.com/acme/widget.git
g -C "$NREPO" commit -q --allow-empty -m no-default-base
g -C "$NREPO" worktree add -q -b br-no-default "$HWT/no-default" develop
printf '%s' "$merged_json" > "$GH_STATE/$(g -C "$NREPO" rev-parse HEAD).json"
unset GIT_AUTHOR_DATE GIT_COMMITTER_DATE

HOUT="$TMPDIR_TEST/history.json"
python3 -I "$SCRIPT" scan --root "$HWT" --out "$HOUT" > "$TMPDIR_TEST/history-scan.txt"
assert_jq "worktree without own commits is kept after the default branch moves on" "$HOUT" \
  '.items[] | select(.name=="behind") | .category=="keep-no-pr" and (.reason | startswith("HEAD is a default branch commit"))'
assert_jq "stale worktree at an older default branch commit is removable" "$HOUT" \
  '.items[] | select(.name=="aged-behind") | .category=="removable" and (.reason | startswith("default branch commit; stale"))'
assert_jq "branch merged with a merge commit is removable at once" "$HOUT" \
  '.items[] | select(.name=="merge-commit") | .category=="removable" and .pr==7'
assert_jq "open PR keeps a stale worktree with only ignored files" "$HOUT" \
  '.items[] | select(.name=="aged-open-ignored") | .category=="keep-open-pr"'
assert_jq "GitHub failure keeps a stale worktree with only ignored files" "$HOUT" \
  '.items[] | select(.name=="aged-ghfail-ignored") | .category=="keep-unreadable"'
assert_jq "young ignored-only dirt is kept without asking GitHub" "$HOUT" \
  '.items[] | select(.name=="young-ghfail-ignored") | .category=="keep-dirty"'
assert_jq "unreadable default branch history is unreadable, never removable" "$HOUT" \
  '.items[] | select(.name=="broken-history") | .category=="keep-unreadable"'
assert_jq "a repository without a default branch ref is unreadable, never removable" "$HOUT" \
  '.items[] | select(.name=="no-default") | .category=="keep-unreadable" and (.reason | contains("set-head"))'

assert_jq "a change behind an index flag keeps a merged worktree" "$HOUT" \
  '.items[] | select(.name=="hidden-change") | .category=="keep-dirty"'
assert_jq "worktrees that change after the scan start as removable" "$HOUT" \
  '[.items[] | select(.name | startswith("late-")) | .category] == ["removable","removable","removable","removable"]'

echo SECRET=1 > "$HWT/late-ignored/.env"
echo wip > "$HWT/late-untracked/scratch.txt"
g -C "$HREPO" worktree lock "$HWT/late-locked"
g -C "$HWT/late-merge" rev-parse HEAD > "$(g -C "$HWT/late-merge" rev-parse --path-format=absolute --git-path MERGE_HEAD)"

python3 -I "$SCRIPT" apply --root "$HWT" --report "$HOUT" > "$TMPDIR_TEST/history-apply.txt"
assert_exists "apply keeps an ignored .env created after the scan" "$HWT/late-ignored/.env"
assert_skip "apply names the new ignored files" "$TMPDIR_TEST/history-apply.txt" late-ignored "ignored files, not stale"
assert_exists "apply keeps an untracked file created after the scan" "$HWT/late-untracked/scratch.txt"
assert_skip "apply names the new changes" "$TMPDIR_TEST/history-apply.txt" late-untracked "changed since scan"
assert_exists "apply keeps a worktree locked after the scan" "$HWT/late-locked"
assert_skip "apply names the new lock" "$TMPDIR_TEST/history-apply.txt" late-locked "locked outside this workflow"
assert_exists "apply keeps a worktree with a merge started after the scan" "$HWT/late-merge"
assert_skip "apply names the merge in progress" "$TMPDIR_TEST/history-apply.txt" late-merge "git operation in progress"
assert_absent "apply removes the worktree merged with a merge commit" "$HWT/merge-commit"
assert_exists "apply keeps the worktree behind the default branch" "$HWT/behind"
assert_exists "apply keeps the ignored .env of an open PR" "$HWT/aged-open-ignored/.env"

# A forged report must not turn into deletion outside the root.
OUTSIDE="$TMPDIR_TEST/outside"
g -C "$REPO" worktree add -q -b br-outside "$OUTSIDE" main
jq --arg p "$OUTSIDE" --arg h "$(g -C "$OUTSIDE" rev-parse HEAD)" \
  '.items = [{name:"outside",path:$p,repo:"x",head:$h,category:"removable"}]' "$OUT" > "$TMPDIR_TEST/forged.json"
python3 -I "$SCRIPT" apply --root "$WT" --report "$TMPDIR_TEST/forged.json" > "$TMPDIR_TEST/forged.txt"
assert_exists "apply refuses a path outside the root" "$OUTSIDE"
assert_skip "apply names the path outside the root" "$TMPDIR_TEST/forged.txt" outside "path is not a direct child of the root"

# A malformed item is skipped, not a traceback that aborts the rest of the report.
jq '.items=[{name:"nopath",category:"removable"}]' "$OUT" > "$TMPDIR_TEST/nopath.json"
python3 -I "$SCRIPT" apply --root "$WT" --report "$TMPDIR_TEST/nopath.json" > "$TMPDIR_TEST/nopath.txt"
if grep -q 'SKIP nopath - item has no path' "$TMPDIR_TEST/nopath.txt"; then
  report 0 "apply skips a report item without a path"
else
  report 1 "apply skips a report item without a path" "$(cat "$TMPDIR_TEST/nopath.txt")"
fi

# A report whose own root points outside the sweep root must not widen the deletion area.
set +e
python3 -I "$SCRIPT" apply --root "$OUTSIDE" --report "$OUT" >/dev/null 2>&1
rc=$?
set -e
if [[ "$rc" -eq 2 ]]; then
  report 0 "apply refuses a report whose root does not match --root"
else
  report 1 "apply refuses a report whose root does not match --root" "exit $rc"
fi

# The skill's predicate reads `actionable 0` off the summary, and the old `removable=0`
# key stays present for callers that still grep it.
mkdir -p "$TMPDIR_TEST/empty-root"
python3 -I "$SCRIPT" scan --root "$TMPDIR_TEST/empty-root" --out "$TMPDIR_TEST/empty.json" > "$TMPDIR_TEST/empty.txt"
if grep -q 'removable=0' "$TMPDIR_TEST/empty.txt"; then
  report 0 "empty root prints removable=0 in the summary"
else
  report 1 "empty root prints removable=0 in the summary" "$(cat "$TMPDIR_TEST/empty.txt")"
fi
if grep -q 'actionable 0' "$TMPDIR_TEST/empty.txt"; then
  report 0 "empty root prints actionable 0 in the summary"
else
  report 1 "empty root prints actionable 0 in the summary" "$(cat "$TMPDIR_TEST/empty.txt")"
fi
assert_jq "empty root reports removable 0 in the report" "$TMPDIR_TEST/empty.json" '.counts.removable==0'
assert_jq "empty root reports actionable 0 in the report" "$TMPDIR_TEST/empty.json" '.actionable==0'

# The directory the scan runs from is never removable. Precedence matters here: `open`
# would otherwise be kept only because its PR is open.
(
  cd "$WT/open" || exit 1
  python3 -I "$SCRIPT" scan --root "$WT" --out "$TMPDIR_TEST/inuse.json" > "$TMPDIR_TEST/inuse.txt"
)
assert_jq "worktree containing the scanning process is kept in use" "$TMPDIR_TEST/inuse.json" \
  '.items[] | select(.name=="open") | .category=="keep-in-use"'

set +e
python3 -I "$SCRIPT" apply --report "$TMPDIR_TEST/missing.json" >/dev/null 2>&1
rc=$?
set -e
if [[ "$rc" -eq 2 ]]; then
  report 0 "apply exits 2 on an unreadable report"
else
  report 1 "apply exits 2 on an unreadable report" "exit $rc"
fi

if [[ "$failures" -gt 0 ]]; then
  printf '%s test(s) failed\n' "$failures" >&2
  exit 1
fi
