#!/usr/bin/env bash
# Regression tests for .claude/scripts/kb-section.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/kb-section.py"
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

pass=0
fail=0

check() {
  local desc="$1" ok="$2" detail="${3:-}"
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  %s\n' "$desc" "$detail" >&2
  fi
}

blank_before_beta() {
  local context
  context=$(grep -B1 '^## Beta' "$1") && [[ -z "${context%%$'\n'*}" ]]
}

KB="$FIXTURE/kb.md"
cat > "$KB" <<'EOF'
# Title

## Alpha
alpha body
```
## not a heading inside fence
```

### Alpha child
child body

## Beta
beta body

## Gamma Beta
gamma body
EOF

out=$(python3 "$SCRIPT" outline "$KB")
case "$out" in *"## Alpha"*"### Alpha child"*"## Beta"*) check "outline lists headings" 1 ;; *) check "outline lists headings" 0 "$out" ;; esac
case "$out" in *"not a heading"*) check "outline skips fenced headings" 0 "$out" ;; *) check "outline skips fenced headings" 1 ;; esac

out=$(python3 "$SCRIPT" outline "$KB" --depth 2)
case "$out" in *"Alpha child"*) check "outline --depth 2 drops level 3" 0 "$out" ;; *) check "outline --depth 2 drops level 3" 1 ;; esac

out=$(python3 "$SCRIPT" get "$KB" "Alpha")
case "$out" in *"alpha body"*"child body"*) check "get includes nested children" 1 ;; *) check "get includes nested children" 0 "$out" ;; esac
case "$out" in *"beta body"*) check "get stops at the next peer heading" 0 "$out" ;; *) check "get stops at the next peer heading" 1 ;; esac

out=$(python3 "$SCRIPT" get "$KB" "Beta" 2>&1)
rc=$?
check "exact title wins over a substring match" "$([ "$rc" = 0 ] && grep -q 'beta body' <<< "$out" && ! grep -q 'gamma body' <<< "$out" && echo 1 || echo 0)" "$out"

python3 "$SCRIPT" get "$KB" "Missing" >/dev/null 2>&1
check "missing heading exits 2" "$([ $? = 2 ] && echo 1 || echo 0)"

python3 "$SCRIPT" get "$KB" "eta" >/dev/null 2>&1
check "ambiguous substring exits 3" "$([ $? = 3 ] && echo 1 || echo 0)"

printf '## Beta\nnew beta body\n' > "$FIXTURE/new.md"
python3 "$SCRIPT" replace "$KB" "Beta" --content-file "$FIXTURE/new.md" --out "$FIXTURE/out.md"
check "replace writes the proposed file" "$(grep -q 'new beta body' "$FIXTURE/out.md" && ! grep -q '^beta body' "$FIXTURE/out.md" && grep -q 'gamma body' "$FIXTURE/out.md" && echo 1 || echo 0)"
check "replace leaves the source untouched" "$(grep -q '^beta body' "$KB" && echo 1 || echo 0)"

cp "$KB" "$FIXTURE/before.md"
out=$(python3 "$SCRIPT" replace "$KB" "Beta" --content-file "$FIXTURE/new.md" --out "$FIXTURE/./kb.md" 2>&1)
rc=$?
check "replace refuses to write over its source" "$([ "$rc" = 1 ] && grep -q 'must not be the same file' <<< "$out" && cmp -s "$KB" "$FIXTURE/before.md" && echo 1 || echo 0)" "rc=$rc $out"

printf 'appended line\n' > "$FIXTURE/add.md"
python3 "$SCRIPT" append-under "$KB" "Alpha" --content-file "$FIXTURE/add.md" --out "$FIXTURE/out2.md"
check "append-under lands after the section end" "$(awk '/child body/{c=NR} /appended line/{a=NR} /^## Beta/{b=NR} END{print (c<a && a<b)?1:0}' "$FIXTURE/out2.md")"

printf 'new child\n' > "$FIXTURE/child.md"
python3 "$SCRIPT" replace "$KB" "Alpha child" --content-file "$FIXTURE/child.md" --out "$FIXTURE/out3.md"
check "replace keeps the blank line before the next heading" "$(blank_before_beta "$FIXTURE/out3.md" && echo 1 || echo 0)" "$(cat "$FIXTURE/out3.md")"

python3 "$SCRIPT" append-under "$KB" "Alpha" --content-file "$FIXTURE/add.md" --out "$FIXTURE/out2.md"
check "append-under keeps the blank line before the next heading" "$(blank_before_beta "$FIXTURE/out2.md" && echo 1 || echo 0)"

CRLF="$FIXTURE/crlf.md"
printf '# T\r\n\r\n## A\r\nkeep\fmid\r\n\r\n## B\r\nb body\r\n' > "$CRLF"
printf 'new a\n' > "$FIXTURE/crlf-new.md"
python3 "$SCRIPT" replace "$CRLF" "A" --content-file "$FIXTURE/crlf-new.md" --out "$FIXTURE/crlf-out.md"
expected=$(printf '# T\r\n\r\nnew a\r\n\r\n## B\r\nb body\r\n')
check "replace preserves CRLF and the blank line" "$([ "$(cat "$FIXTURE/crlf-out.md")" = "$expected" ] && echo 1 || echo 0)" "$(od -c "$FIXTURE/crlf-out.md" | head -5)"
python3 "$SCRIPT" append-under "$CRLF" "B" --content-file "$FIXTURE/crlf-new.md" --out "$FIXTURE/crlf-out2.md"
check "append-under keeps other bytes (form feed, CRLF) intact" "$([ "$(grep -c $'\f' "$FIXTURE/crlf-out2.md")" = 1 ] && [ "$(grep -c $'\r$' "$FIXTURE/crlf-out2.md")" = 8 ] && echo 1 || echo 0)" "$(od -c "$FIXTURE/crlf-out2.md" | head -8)"

FORM="$FIXTURE/form.md"
printf '# T\n\n## A\none\ftwo\n' > "$FORM"
out=$(python3 "$SCRIPT" outline "$FORM")
check "form feed does not split a line" "$(grep -q 'L3-4' <<< "$out" && echo 1 || echo 0)" "$out"

FENCE4="$FIXTURE/fence4.md"
printf '# T\n\n## A\n````\n```\n## not a heading\n```\n````\n\n## B\nb\n' > "$FENCE4"
out=$(python3 "$SCRIPT" outline "$FENCE4")
check "a 3-backtick line does not close a 4-backtick fence" "$(grep -q 'not a heading' <<< "$out" && echo 0 || echo 1)" "$out"

SPAN="$FIXTURE/span.md"
# shellcheck disable=SC2016
printf '# T\n\n## A\n```inline``` starts this line\n\n## B\nb body\n\n## C\nc body\n' > "$SPAN"
python3 "$SCRIPT" replace "$SPAN" "A" --content-file "$FIXTURE/crlf-new.md" --out "$FIXTURE/span-out.md"
check "an inline triple-backtick span does not open a fence" "$(grep -q '^## B' "$FIXTURE/span-out.md" && grep -q 'c body' "$FIXTURE/span-out.md" && echo 1 || echo 0)" "$(cat "$FIXTURE/span-out.md")"
# shellcheck disable=SC2016
printf '# T\n\n## A\n~~~ info `with` ticks\n## not a heading\n~~~\n```python\n## not a heading\n```\n\n## B\nb\n' > "$SPAN"
out=$(python3 "$SCRIPT" outline "$SPAN")
check "fences with an info string still open" "$(grep -q 'not a heading' <<< "$out" && echo 0 || echo 1)" "$out"

cat > "$FIXTURE/build.md" <<'PAGE'
## Build
make all
~~~
### 2026-11-01 example
keep code
~~~
### 2026-11-02 install
details
#### Context
more history
### Checks
make test
## Other
unrelated
PAGE
# Native Windows Python emits CRLF on stdout. Compare logical lines here.
out=$(python3 "$SCRIPT" get "$FIXTURE/build.md" Build --compact | sed $'s/\r$//')
expected=$(printf '## Build\nmake all\n~~~\n### 2026-11-01 example\nkeep code\n~~~\n### 2026-11-02 install\n[omitted L8-10]\n### Checks\nmake test')
check "compact get folds only dated subtrees and keeps ranges" "$([ "$out" = "$expected" ] && echo 1 || echo 0)" "$out"
out=$(python3 "$SCRIPT" get "$FIXTURE/build.md" "2026-11-02 install" --compact)
check "a directly selected date keeps its details" "$(grep -q 'more history' <<< "$out" && echo 1 || echo 0)" "$out"
out=$(python3 "$SCRIPT" get "$FIXTURE/build.md" Build)
check "default get still includes dated content" "$(grep -q 'more history' <<< "$out" && echo 1 || echo 0)" "$out"

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"
[ "$fail" -eq 0 ]
