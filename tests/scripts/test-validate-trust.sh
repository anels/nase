#!/usr/bin/env bash
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SCRIPT="$ROOT/.claude/scripts/validate-trust.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0

printf 'repo=/x\nvalidate-trusted-owners=Acme, me\n' >"$TMP/local-paths"

pr() { # head_repo association changed_files
  printf '{"base":{"repo":{"full_name":"acme/app"}},"head":{"repo":%s},"author_association":"%s","changed_files":%s}' \
    "$1" "$2" "$3" >"$TMP/pr.json"
}

check() { # name expected-decision [files...]
  local name=$1 expected=$2 got entry
  shift 2
  : >"$TMP/files"
  for entry in "$@"; do # "new" or "new<old" for a rename
    jq -cn --arg e "$entry" '($e | split("<")) as $p | [$p[0], $p[1]]' >>"$TMP/files"
  done
  got=$(python3 "$SCRIPT" --pr-json "$TMP/pr.json" --files "$TMP/files" \
    --local-paths "$TMP/local-paths" | jq -r .decision)
  if [[ "$got" == "$expected" ]]; then
    echo "ok - $name"
  else
    echo "FAIL - $name: expected $expected, got $got"
    fail=1
  fi
}

SAME='{"full_name":"acme/app"}'

pr "$SAME" MEMBER 1
check "trusted same-repo source change runs" run src/a.ts
pr '{"full_name":"stranger/app"}' MEMBER 1
check "fork asks" ask src/a.ts
pr null MEMBER 1
check "deleted head repo asks" ask src/a.ts
pr "$SAME" CONTRIBUTOR 1
check "outside author asks" ask src/a.ts
pr "$SAME" MEMBER 1
check "CI workflow change asks" ask .github/workflows/ci.yml
check "nested package.json asks" ask packages/x/package.json
check "git hook asks" ask .husky/pre-commit
pr "$SAME" MEMBER 3
check "truncated file list asks" ask src/a.ts src/b.ts
pr "$SAME" MEMBER 0
check "empty file list asks" ask

pr "$SAME" MEMBER 2
check "a rename counts as one file" ask 'src/new.ts<src/old.ts'
pr "$SAME" MEMBER 1
check "renaming away from a workflow asks" ask 'docs/ci.txt<.github/workflows/ci.yml'
check "agent settings ask" ask .claude/settings.json
check "editor task file asks" ask .vscode/tasks.json
check "build wrapper asks" ask gradlew
pr "$SAME" MEMBER 2
check "line separator in a name is not a second file" ask $'src/a\xe2\x80\xa8b.ts'

if [[ "$(. "$ROOT/.claude/lib/hook-common.sh" && nase_local_repo_paths "$TMP/local-paths")" == /x ]]; then
  echo "ok - trusted owners are not read as a repo path"
else
  echo "FAIL - trusted owners are read as a repo path"
  fail=1
fi

pr "$SAME" MEMBER 1
printf 'validate-trusted-owners=other\n' >"$TMP/local-paths"
check "untrusted owner asks" ask src/a.ts
rm "$TMP/local-paths"
check "missing config asks" ask src/a.ts
printf 'not json' >"$TMP/pr.json"
check "unreadable PR facts ask" ask src/a.ts

exit "$fail"
