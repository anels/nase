#!/usr/bin/env bash
# The resolver in .claude/scripts/repo_guidance.py: which guidance files apply to a path.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

RESOLVER="$ROOT/.claude/scripts/repo_guidance.py"
SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

# put REPO PATH CONTENT - write one file, creating the repo marker and its directory.
put() {
  mkdir -p "$SCRATCH/$1/.git" "$(dirname "$SCRATCH/$1/$2")"
  printf '%b' "$3" >"$SCRATCH/$1/$2"
}

# listed REPO [args...] - print `kind path` pairs, one per line.
listed() {
  local repo="$1"
  shift
  python3 "$RESOLVER" --repo "$SCRATCH/$repo" "$@" 2>"$SCRATCH/err" | tr -d '\r' >"$SCRATCH/out"
  awk -F '\t' 'NF >= 4 { print $1, $2 }' "$SCRATCH/out"
}

# expect NAME WANT REPO [args...] - WANT is newline separated and ordered.
expect() {
  local name="$1" want="$2" got
  shift 2
  got=$(listed "$@")
  if [[ "$got" == "$want" ]]; then
    pass "$name"
  else
    fail "$name: wanted [${want//$'\n'/, }], got [${got//$'\n'/, }]; stderr: $(head -c 300 "$SCRATCH/err")"
  fi
}

put agents AGENTS.md 'rules\n'
expect "AGENTS.md only" "guidance AGENTS.md" agents
assert_contains "text output gives an absolute read path" "$SCRATCH/out" "AGENTS.md"$'\t'"."$'\t'"6"$'\t'

put import CLAUDE.md 'Use @AGENTS.md and @docs/style.md.\n'
put import AGENTS.md 'rules\n'
put import docs/style.md 'See @more.md\n'
put import docs/more.md 'more\n'
expect "@import, relative to the importing file" \
  $'guidance CLAUDE.md\nguidance AGENTS.md\nguidance docs/style.md\nguidance docs/more.md' import

put code CLAUDE.md 'A `@span.md` here.\n```\n@fence.md\n```\n~~~sh\n@tilde.md\n~~~\n@real.md\nmail a@span.md\n'
for name in span fence tilde real; do put code "$name.md" 'x\n'; done
expect "imports in code spans and fences are ignored" $'guidance CLAUDE.md\nguidance real.md' code

put cycle CLAUDE.md '@a.md\n'
put cycle a.md '@CLAUDE.md @a.md\n'
expect "an import cycle ends" $'guidance CLAUDE.md\nguidance a.md' cycle

put chain CLAUDE.md '@h1.md\n'
for hop in 1 2 3 4; do put chain "h$hop.md" "@h$((hop + 1)).md\n"; done
put chain h5.md 'x\n'
expect "hop four is listed and hop five is not" \
  $'guidance CLAUDE.md\nguidance h1.md\nguidance h2.md\nguidance h3.md\nguidance h4.md' chain
put chain AGENTS.md '@h4.md\n'
expect "a file reached again by a shorter path is expanded" \
  $'guidance CLAUDE.md\nguidance h1.md\nguidance h2.md\nguidance h3.md\nguidance h4.md\nguidance AGENTS.md\nguidance h5.md' chain

put nested AGENTS.md 'root\n'
put nested pkg/AGENTS.md 'pkg\n'
put nested pkg/.claude/CLAUDE.md 'pkg claude\n'
put nested other/CLAUDE.md 'other\n'
expect "a nested file applies below its directory" \
  $'guidance AGENTS.md\nguidance pkg/.claude/CLAUDE.md\nguidance pkg/AGENTS.md' nested --path pkg/src/new.py
expect "a nested file does not apply at the root" "guidance AGENTS.md" nested --path README.md

put rules .claude/rules/always.md 'always\n'
put rules .claude/rules/sub/list.md '---\ndescription: x\npaths:\n  - "src/**/*.{ts,tsx}"  # web\n  - docs/*.md\n---\nx\n'
put rules .claude/rules/csv.md '---\npaths: lib/{a,b}/*.py, *.sql\n---\nx\n'
put rules .claude/rules/flow.md '---\npaths: ["api/**", tools/*.sh]\n---\nx\n'
put rules .claude/rules/broken.md '---\npaths: [unclosed\n---\nx\n'
put rules .claude/rules/open.md '---\npaths: nowhere/*\nx\n'
put rules .claude/rules/notes.txt 'x\n'
base=$'rule .claude/rules/always.md\nrule .claude/rules/broken.md'
expect "a scoped rule that does not match is left out; unparsable frontmatter applies" \
  "$base"$'\nrule .claude/rules/open.md' rules --path README.md
expect "a YAML list with braces matches" \
  "$base"$'\nrule .claude/rules/open.md\nrule .claude/rules/sub/list.md' rules --path src/ui/deep/App.tsx
expect "a comma-separated string matches" \
  $'rule .claude/rules/always.md\nrule .claude/rules/broken.md\nrule .claude/rules/csv.md\nrule .claude/rules/open.md' \
  rules --path lib/b/x.py
expect "a pattern without a slash matches at any depth" \
  $'rule .claude/rules/always.md\nrule .claude/rules/broken.md\nrule .claude/rules/csv.md\nrule .claude/rules/open.md' \
  rules --path db/v1/x.sql
expect "a flow list matches" \
  "$base"$'\nrule .claude/rules/flow.md\nrule .claude/rules/open.md' rules --path api/v1/x.go

put anchor .claude/rules/top.md '---\npaths: "/*.md"\n---\n'
expect "a leading slash anchors the pattern" "rule .claude/rules/top.md" anchor --path a.md
expect "an anchored pattern does not match deeper" "" anchor --path docs/deep/a.md
put lines .claude/rules/r.md '---\npaths: [\n  "src/**",  # web\n  "lib/**"\n]\n---\n'
expect "a flow list over several lines matches" "rule .claude/rules/r.md" lines --path lib/a
expect "a flow list over several lines filters" "" lines --path docs/a

put odd AGENTS.md 'x\n'
put odd docs/AGENTS.md 'x\n'
expect "a file name starting with ~ is a normal path" "guidance AGENTS.md" odd --path '~$report.docx'
printf '~$report.docx\0-x.md\0docs/a b.md\0' >"$SCRATCH/paths"
expect "--paths-from reads NUL-separated names" $'guidance AGENTS.md\nguidance docs/AGENTS.md' \
  odd --paths-from - <"$SCRATCH/paths"
printf '/etc/x\0../y\0docs/a.md\0' >"$SCRATCH/paths"
expect "--paths-from skips a name outside the repo" $'guidance AGENTS.md\nguidance docs/AGENTS.md' \
  odd --paths-from - <"$SCRATCH/paths"
if [[ $(wc -l <"$SCRATCH/err" | tr -d ' ') == 2 ]]; then pass "and reports it"; else fail "and reports it: $(cat "$SCRATCH/err")"; fi
printf './C:x.md\0docs/a.md\0' >"$SCRATCH/paths"
expect "--paths-from survives a drive-like name" $'guidance AGENTS.md\nguidance docs/AGENTS.md' \
  odd --paths-from - <"$SCRATCH/paths"
for n in {1..2000}; do echo "docs/$(printf 'x%.0s' {1..60})$n.py"; done >"$SCRATCH/paths"
expect "--paths-from takes more names than a command line" $'guidance AGENTS.md\nguidance docs/AGENTS.md' \
  odd --paths-from - <"$SCRATCH/paths"

put ticks CLAUDE.md 'A ``` b @kept.md `x @span.md` c\n'
python3 -c 'import sys
print("\n" + " ".join("`" * n for n in range(4, 400)))' >>"$SCRATCH/ticks/CLAUDE.md"
put ticks kept.md 'x\n'
put ticks span.md 'x\n'
SECONDS=0
expect "unpaired backtick runs hide nothing" $'guidance CLAUDE.md\nguidance kept.md' ticks
# A backtracking regex needs minutes for this file, so the limit has room for a busy machine.
if ((SECONDS < 30)); then pass "and are scanned fast"; else fail "and are scanned fast: $SECONDS s"; fi

put braces .claude/rules/many.md '---\npaths: "{0,1,2,3,4,5,6,7,8,9}{0,1,2,3,4,5,6,7,8,9}{0,1,2,3,4,5,6,7,8,9}{0,1,2,3,4,5,6,7,8,9}{0,1,2,3,4,5,6,7,8,9}{0,1,2,3,4,5,6,7,8,9}{0,1,2,3,4,5,6,7,8,9}"\n---\n'
expect "a brace pattern above 1,000 results applies" "rule .claude/rules/many.md" braces --path x

put pkgrules pkg/.claude/rules/r.md '---\npaths: src/*.py\n---\n'
expect "a nested rule matches relative to its own directory" "rule pkg/.claude/rules/r.md" \
  pkgrules --path pkg/src/a.py
expect "a nested rule ignores the same path at the root" "" pkgrules --path src/a.py

put escape CLAUDE.md '@../outside.md @~/home.md @/etc/passwd @C:/x.md @//srv/share/x.md @ok.md\n'
put escape ok.md 'x\n'
printf 'x\n' >"$SCRATCH/outside.md"
expect "imports that leave the repo are refused" $'guidance CLAUDE.md\nguidance ok.md' escape
if [[ $(grep -c 'CLAUDE.md' "$SCRATCH/err") == 5 ]]; then
  pass "each refused import names the file holding it"
else
  fail "each refused import names the file holding it: $(cat "$SCRATCH/err")"
fi

put extras AGENTS.md 'x\n'
put extras REVIEW.md 'x\n'
put extras CONTRIBUTING.md '@extra.md\n'
put extras extra.md 'x\n'
put extras pkg/REVIEW.md 'x\n'
expect "REVIEW.md and CONTRIBUTING.md count at the root only" \
  $'guidance AGENTS.md\nreview REVIEW.md\noptional CONTRIBUTING.md' extras --path pkg/a

put none README.md 'x\n'
listed none >/dev/null
if [[ $(cat "$SCRATCH/out") == none ]]; then pass "no guidance prints none"; else fail "no guidance prints none"; fi

mkdir -p "$SCRATCH/link/.git"
printf 'x\n' >"$SCRATCH/link/AGENTS.md"
if python3 -c 'import os, sys; os.symlink("AGENTS.md", sys.argv[1])' "$SCRATCH/link/CLAUDE.md" 2>/dev/null; then
  expect "a symlink and its target are listed once" "guidance CLAUDE.md" link
  mkdir -p "$SCRATCH/link/.claude/rules" "$SCRATCH/link/shared"
  printf 'x\n' >"$SCRATCH/link/shared/s.md"
  python3 -c 'import os, sys; os.symlink(os.path.normpath("../../shared"), sys.argv[1], target_is_directory=True)' "$SCRATCH/link/.claude/rules/s"
  expect "a linked rules folder is listed" $'guidance CLAUDE.md\nrule shared/s.md' link
else
  echo "SKIP  checkout symlink: this host cannot create one"
fi

# --- Ref mode ---
R="$SCRATCH/ref"
git init -q "$R"
git -C "$R" config user.email t@example.invalid
git -C "$R" config user.name t
git -C "$R" config core.autocrlf false
put ref AGENTS.md 'base @docs/in.md\n'
put ref 'docs/in.md' 'x\n'
put ref '.claude/rules/r.md' '---\npaths: "my dir/*"\n---\n'
put ref 'my dir/AGENTS.md' 'x\n'
git -C "$R" add -A
link_blob() { printf '%s' "$1" | git -C "$R" hash-object -w --stdin; }
git -C "$R" update-index --add --cacheinfo "120000,$(link_blob AGENTS.md),CLAUDE.md"
git -C "$R" update-index --add --cacheinfo "120000,$(link_blob ../../../out.md),pkg/AGENTS.md"
git -C "$R" update-index --add --cacheinfo "120000,$(link_blob loop.md),lib/AGENTS.md"
git -C "$R" update-index --add --cacheinfo "120000,$(link_blob AGENTS.md),lib/loop.md"
git -C "$R" update-index --add --cacheinfo "120000,$(link_blob /etc/passwd),abs/AGENTS.md"
git -C "$R" update-index --add --cacheinfo "120000,$(link_blob ../../shared),.claude/rules/shared"
git -C "$R" update-index --add --cacheinfo "120000,$(link_blob ../..),.claude/rules/all"
git -C "$R" update-index --add --cacheinfo "100644,$(link_blob x),shared/s.md"
git -C "$R" commit -qm "chore: add fixture"
OID=$(git -C "$R" rev-parse HEAD)
printf 'head @evil.md\n' >"$R/AGENTS.md"
printf 'x\n' >"$R/evil.md"
printf 'x\n' >"$R/REVIEW.md"

expect "--ref ignores the checkout and lists a link target once" \
  $'guidance CLAUDE.md\nguidance docs/in.md\nrule shared/s.md' ref --ref HEAD
expect "--ref refuses a link loop and an absolute link" \
  $'guidance CLAUDE.md\nguidance docs/in.md\nrule shared/s.md' ref --ref HEAD --path lib/a --path abs/a
assert_contains "a rules link to the repo root is refused" "$SCRATCH/err" ".claude/rules/all"
assert_contains "the link loop is reported" "$SCRATCH/err" "lib/AGENTS.md"
assert_contains "the absolute link is reported" "$SCRATCH/err" "abs/AGENTS.md"
if [[ $(head -1 "$SCRATCH/out") == *"$OID" ]]; then pass "--ref prints the commit first"; else fail "--ref prints the commit first"; fi
command_text=$(awk -F '\t' '$2 == "CLAUDE.md" { print $5 }' "$SCRATCH/out")
if [[ $(bash -c "$command_text") == "base @docs/in.md" ]]; then
  pass "the read command shows the target, not the link text"
else
  fail "the read command shows the target, not the link text: $command_text"
fi
expect "--ref handles a path with a space and refuses an escaping link" \
  $'guidance CLAUDE.md\nguidance docs/in.md\nrule .claude/rules/r.md\nrule shared/s.md\nguidance my dir/AGENTS.md' \
  ref --ref HEAD --path "my dir/a.txt" --path pkg/x
assert_contains "the escaping link is reported" "$SCRATCH/err" "pkg/AGENTS.md"
command_text=$(awk -F '\t' '$2 == "my dir/AGENTS.md" { print $5 }' "$SCRATCH/out")
if [[ $(bash -c "$command_text") == x ]]; then pass "the read command quotes a space"; else fail "the read command quotes a space: $command_text"; fi

if python3 "$RESOLVER" --repo "$R" --ref HEAD --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
f = d["files"][0]
assert d["oid"] == sys.argv[1] and d["repo"]
assert set(f) == {"path", "kind", "scope", "via", "size", "target", "read_command"}, f
assert f["path"] == "CLAUDE.md" and f["target"] == "AGENTS.md" and d["files"][1]["via"] == "CLAUDE.md", d
' "$OID"; then pass "--json carries every field"; else fail "--json carries every field"; fi

# exits_2 NAME [args...]
exits_2() {
  local name="$1" rc
  shift
  python3 "$RESOLVER" "$@" >"$SCRATCH/out" 2>"$SCRATCH/err"
  rc=$?
  if [[ $rc == 2 && ! -s "$SCRATCH/out" ]]; then pass "$name"; else fail "$name: exit $rc"; fi
}
exits_2 "a missing ref exits 2" --repo "$R" --ref origin/nope
exits_2 "an option-shaped ref exits 2" --repo "$R" --ref=--all
exits_2 "a directory that is not a repo exits 2" --repo "$SCRATCH"
exits_2 "a path outside the repo exits 2" --repo "$R" --path ../x

exit "$((failures > 0))"
