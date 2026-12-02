#!/usr/bin/env bash
# Regression tests for .claude/scripts/contract-edge-scan.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/contract-edge-scan.py"

pass=0
fail=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected: %s\n  actual:   %s\n' "$desc" "$expected" "$actual" >&2
  fi
}

assert_contains() {
  local desc="$1" actual="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$actual"; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected to contain: %s\n  actual: %s\n' "$desc" "$needle" "$actual" >&2
  fi
}

source "$ROOT/tests/lib/platform.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/contract-edge-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

git_init() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" config user.name t
  git -C "$dir" config user.email t@example.com
  git -C "$dir" config commit.gpgsign false
}

commit_all() {
  git -C "$1" add -A
  git -C "$1" commit -q --no-verify -m init
}

OWN="$TMP/own"
CONSUMER="$TMP/consumer"
git_init "$OWN"
git_init "$CONSUMER"

mkdir -p "$OWN/src" "$CONSUMER/src"
cat > "$OWN/src/self.ts" <<'EOF'
client.ExportWidgets(1);
EOF
cat > "$CONSUMER/src/client.ts" <<'EOF'
const rows = client.ExportWidgets(1);
const res = await fetch("/api/v1/widgets/" + id);
const u = process.env.WIDGET_TOKEN_URL;
const password = "changeme"; // ExportWidgets
const unrelated = client.ExportWidgetsAsyncOnly(1);
EOF
commit_all "$OWN"
commit_all "$CONSUMER"

# MSYS converts a path argument for Windows Python but not one written into a file,
# so the checkout paths inside local-paths take the native form.
OWN_KEY=$(plat_native_path "$OWN")
CONSUMER_KEY=$(plat_native_path "$CONSUMER")

cat > "$TMP/local-paths" <<EOF
# comment
backup-target=/somewhere/else
own=$OWN_KEY
consumer=$CONSUMER_KEY
missing=/nonexistent/path/for/test
flagvalue=true
EOF

cat > "$TMP/pr.diff" <<'EOF'
diff --git a/src/WidgetController.cs b/src/WidgetController.cs
index 111..222 100644
--- a/src/WidgetController.cs
+++ b/src/WidgetController.cs
@@ -10,3 +10,3 @@ class WidgetController
-    [HttpGet("/api/v1/widgets/{id}/export")]
-    public string ExportWidgets(int id)
+    [HttpGet("/api/v2/widgets/{id}/export")]
+    public string ExportWidgetsAsync(int id, bool all)
     {
@@ -30 +30 @@ class WidgetController
-        var u = Environment.GetEnvironmentVariable("WIDGET_TOKEN_URL");
+        var u = Environment.GetEnvironmentVariable("WIDGET_TOKEN_URI");
@@ -40 +40 @@ class WidgetController
-    public class Service
+    public class ServiceV2
diff --git a/tests/WidgetTests.cs b/tests/WidgetTests.cs
index 333..444 100644
--- a/tests/WidgetTests.cs
+++ b/tests/WidgetTests.cs
@@ -5 +5 @@ class WidgetTests
-    public void ExportWidgetsTestOldName()
+    public void ExportWidgetsTestNewName()
EOF

out=$(python3 "$SCRIPT" --diff "$TMP/pr.diff" --local-paths "$TMP/local-paths" --exclude-repo "$OWN_KEY")
assert_eq "scan exits 0" "0" "$?"

# The symbol is embedded in the jq program, never passed as an argument or an
# environment variable: MSYS rewrites a leading-slash value before a native jq sees
# it, so the route /api/v1/widgets/ never matched on Windows. jq does the JSON
# quoting, which keeps the filter valid for any symbol.
sym() {
  local want filter
  want=$(printf '%s' "$1" | jq -R .)
  filter=".consumers[] | select(.symbol == $want) | $2 // empty"
  jq -r "$filter" <<< "$out"
}

assert_eq "removed method is a symbol" "removed" "$(sym ExportWidgets .direction)"
assert_eq "removed route uses the static prefix" "removed" "$(sym /api/v1/widgets/ .direction)"
assert_eq "removed env var is a config symbol" "config" "$(sym WIDGET_TOKEN_URL .kind)"
assert_eq "added-only symbol is skipped by default" "" "$(sym ExportWidgetsAsync .direction)"
assert_eq "generic stop word is skipped" "" "$(sym Service .direction)"
assert_eq "test-file symbol is skipped" "" "$(sym ExportWidgetsTestOldName .direction)"

assert_eq "method hit comes from the consumer repo" "consumer" \
  "$(jq -r '.consumers[] | select(.symbol == "ExportWidgets") | .hits[0].repo' <<< "$out")"
assert_eq "own repo is excluded from hits" "0" \
  "$(jq '[.consumers[].hits[] | select(.repo == "own")] | length' <<< "$out")"
assert_eq "route hit found by substring" "consumer" \
  "$(jq -r '.consumers[] | select(.symbol == "/api/v1/widgets/") | .hits[0].repo' <<< "$out")"
assert_eq "identifier match respects word boundaries" "0" \
  "$(jq '[.consumers[] | select(.symbol == "ExportWidgets") | .hits[] | select(.text | contains("ExportWidgetsAsyncOnly"))] | length' <<< "$out")"
assert_eq "hit carries line number" "1" \
  "$(jq -r '.consumers[] | select(.symbol == "ExportWidgets") | .hits[0].line' <<< "$out")"
assert_eq "credential-like line is redacted" "1" \
  "$(jq '[.consumers[] | select(.symbol == "ExportWidgets") | .hits[] | select(.text | startswith("[redacted"))] | length' <<< "$out")"
assert_eq "no origin falls back to HEAD" "HEAD" "$(jq -r '.repos_scanned[0].ref' <<< "$out")"
assert_eq "only the consumer repo is scanned" "1" "$(jq '.repos_scanned | length' <<< "$out")"
assert_contains "uncloned repo is reported as skipped" "$(jq -c '.repos_skipped' <<< "$out")" "missing"
assert_eq "backup-target and non-path values are ignored" "0" \
  "$(jq '[.repos_skipped[] | select(.repo == "backup-target" or .repo == "flagvalue")] | length' <<< "$out")"

# --include-added brings the added symbol back.
out2=$(python3 "$SCRIPT" --diff "$TMP/pr.diff" --local-paths "$TMP/local-paths" --exclude-repo "$OWN_KEY" --include-added)
assert_eq "include-added scans the added symbol" "added" \
  "$(jq -r '.consumers[] | select(.symbol == "ExportWidgetsAsync") | .direction' <<< "$out2")"

# max-symbols truncates and says so.
out3=$(python3 "$SCRIPT" --diff "$TMP/pr.diff" --local-paths "$TMP/local-paths" --exclude-repo "$OWN_KEY" --max-symbols 1)
assert_eq "max-symbols caps the list" "1" "$(jq '.symbols | length' <<< "$out3")"
assert_eq "truncation is flagged" "true" "$(jq .truncated <<< "$out3")"

# A diff with no contract surface returns an empty, successful report.
cat > "$TMP/plain.diff" <<'EOF'
diff --git a/README.txt b/README.txt
--- a/README.txt
+++ b/README.txt
@@ -1 +1 @@
-hello
+hello world
EOF
out4=$(python3 "$SCRIPT" --diff "$TMP/plain.diff" --local-paths "$TMP/local-paths")
assert_eq "no-surface diff exits 0" "0" "$?"
assert_eq "no-surface diff has no symbols" "0" "$(jq '.symbols | length' <<< "$out4")"

# A missing local-paths file is reported, not fatal.
out5=$(python3 "$SCRIPT" --diff "$TMP/pr.diff" --local-paths "$TMP/absent")
assert_eq "missing local-paths exits 0" "0" "$?"
assert_contains "missing local-paths is reported" "$(jq -c '.repos_skipped' <<< "$out5")" "not found"

# A missing diff is an error.
python3 "$SCRIPT" --diff "$TMP/nope.diff" >/dev/null 2>&1
assert_eq "unreadable diff exits 1" "1" "$?"

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"

if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
