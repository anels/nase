#!/usr/bin/env bash
# A known-failures list must only name tracked test files. A renamed or deleted
# test would otherwise leave a dead entry that silently skips nothing.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)

pass=0
fail=0

if [ ! -f "$ROOT/tests/windows-known-failures.txt" ]; then
  printf 'FAIL  tests/windows-known-failures.txt is missing\n' >&2
  exit 1
fi

tracked=$(git -C "$ROOT" ls-files 'tests/hooks/test-*.sh' 'tests/scripts/test-*.sh')

# The WSL list may be absent: it is deleted once it has no entry.
for name in windows-known-failures.txt wsl-drvfs-known-failures.txt; do
  LIST="$ROOT/tests/$name"
  [ -f "$LIST" ] || continue

  entries=()
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
      '' | '#'*) continue ;;
    esac
    entries+=("$line")
  done < "$LIST"

  if [ "${#entries[@]}" -gt 0 ]; then
    pass=$((pass + 1))
    printf 'PASS  %s has %d entries\n' "$name" "${#entries[@]}"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s has no entries; delete the file and its check-all.sh hook instead\n' "$name" >&2
  fi

  for entry in "${entries[@]}"; do
    case "$entry" in
      tests/hooks/test-*.sh | tests/scripts/test-*.sh) ;;
      *)
        fail=$((fail + 1))
        printf 'FAIL  %s: %s is not a repo-relative path to a test file\n' "$name" "$entry" >&2
        continue
        ;;
    esac
    if grep -qxF "$entry" <<< "$tracked"; then
      pass=$((pass + 1))
    else
      fail=$((fail + 1))
      printf 'FAIL  %s: %s names no tracked test file; remove or fix the entry\n' "$name" "$entry" >&2
    fi
  done

  dupes=$(printf '%s\n' "${entries[@]}" | sort | uniq -d)
  if [ -z "$dupes" ]; then
    pass=$((pass + 1))
    printf 'PASS  %s has no duplicate entries\n' "$name"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s has duplicate entries:\n%s\n' "$name" "$dupes" >&2
  fi
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
