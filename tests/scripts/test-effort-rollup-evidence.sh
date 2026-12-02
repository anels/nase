#!/usr/bin/env bash
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

PYTHON_BIN=$(command -v python3)
export NASE_ROLLUP_SEARCH_INTERVAL=0
SCRIPT=".claude/scripts/effort-rollup-evidence.py"
TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' EXIT
# shellcheck source=tests/lib/platform.sh
source "$ROOT/tests/lib/platform.sh"
FIXTURE="$TMPDIR_TEST/nase"
LOCAL_REPO="$TMPDIR_TEST/service"
BIN="$TMPDIR_TEST/bin"
MONTH="2026-08"
mkdir -p "$FIXTURE/workspace/efforts/done" "$FIXTURE/workspace/efforts/archive/2026" "$FIXTURE/.claude/scripts" "$LOCAL_REPO" "$BIN"
cp .claude/scripts/month-efforts.sh "$FIXTURE/.claude/scripts/month-efforts.sh"
git -C "$LOCAL_REPO" init -q
git -C "$LOCAL_REPO" remote add origin https://github.com/example/service.git

cat > "$FIXTURE/workspace/context.md" <<'MD'
# Context

## Repos

- `service` (example/service) - synthetic service

## Team
MD

cat > "$FIXTURE/workspace/config.md" <<'CFG'
github_org: example
work_gh_account: alice
personal_gh_account: personal
CFG

# The script reads these paths out of the file, so Python must understand them as written.
printf 'service=%s\nignored=%s\n' "$(plat_native_path "$LOCAL_REPO")" \
  "$(plat_native_path "$TMPDIR_TEST/ignored")" > "$FIXTURE/.local-paths"

write_effort() {
  local name="$1" body="$2"
  printf '%s\n' "$body" > "$FIXTURE/workspace/efforts/done/$name.md"
  touch -t 202608081200 "$FIXTURE/workspace/efforts/done/$name.md"
}

write_effort effort-a '---
status: completed
repo: service
pr: https://github.com/example/service/pull/1
---
## Lifecycle
- [x] PR opened - https://github.com/example/service/pull/1'
write_effort effort-b '---
status: completed
repo: service
prs:
  - https://github.com/example/service/pull/1 reused
---
## Lifecycle
- [x] PR opened - https://github.com/example/service/pull/1'
write_effort effort-earlier '---
status: completed
repo: service
phase_2_pr: https://github.com/example/service/pull/2
---'
write_effort effort-closed '---
status: wontfix
repo: service
pr: https://github.com/example/service/pull/3
---'
write_effort effort-tracked '---
status: completed
repo: service
owner: Other Engineer
tracking_only: true
pr: https://github.com/example/service/pull/4
---'
write_effort effort-dependency '---
status: completed
repo: service
blocked-by:
  - https://github.com/example/service/pull/5
---'
write_effort effort-context '---
status: completed
repo: service
---
Context only: https://github.com/example/service/pull/6'
write_effort effort-mixedcase '---
status: completed
repo: service
pr: https://github.com/Example/Service/pull/8
---
## Lifecycle
- [x] PR opened - https://github.com/Example/Service/pull/8'

GH_LOG="$TMPDIR_TEST/gh.log"
export GH_LOG
cat > "$BIN/gh" <<'PY'
#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a", encoding="utf-8") as handle:
    handle.write("\t".join(args) + "\n")
mode = os.environ.get("GH_MODE", "ok")
if args == ["--version"]:
    print("gh version fake-1")
    raise SystemExit(0)
if args in (["search", "prs", "--help"], ["pr", "view", "--help"]):
    print("help")
    raise SystemExit(0)
if args[:2] == ["auth", "status"]:
    if mode == "auth-fail":
        print("authentication failed", file=sys.stderr)
        raise SystemExit(1)
    print(json.dumps({"hosts": {"github.com": [{"state": "success", "active": True, "login": "reader", "tokenSource": "fixture-secret-source"}]}}))
    raise SystemExit(0)
if args[:2] == ["api", "rate_limit"]:
    print(json.dumps({"resources": {"search": {"remaining": 30, "reset": 0}}}))
    raise SystemExit(0)
if args[:2] == ["search", "prs"]:
    if mode == "failed-search":
        print("network connection failed", file=sys.stderr)
        raise SystemExit(1)
    print(json.dumps([
        {"number": 1, "title": "One", "url": "https://github.com/example/service/pull/1", "state": "closed", "author": {"login": "alice"}, "createdAt": "2026-07-01T00:00:00Z", "closedAt": "2026-08-02T00:00:00Z"},
        {"number": 7, "title": "Seven", "url": "https://github.com/example/service/pull/7", "state": "closed", "author": {"login": "alice"}, "createdAt": "2026-08-01T00:00:00Z", "closedAt": "2026-08-03T00:00:00Z"}
    ]))
    raise SystemExit(0)
if args[:2] == ["pr", "view"]:
    number = int(args[2])
    merged = {
        1: "2026-08-02T00:00:00Z",
        2: "2026-07-28T00:00:00Z",
        3: None,
        4: "2026-08-04T00:00:00Z",
        5: "2026-08-05T00:00:00Z",
        6: "2026-08-06T00:00:00Z",
        7: "2026-08-03T00:00:00Z",
        8: "2026-08-07T00:00:00Z",
        9: "2026-08-10T00:00:00Z",
    }[number]
    title = "ghp_" + "A" * 24 if mode == "secret-title" else f"PR {number}"
    slug = "Example/Service" if number == 8 else "example/service"
    print(json.dumps({"number": number, "title": title, "state": "MERGED" if merged else "CLOSED", "mergedAt": merged, "author": {"login": "alice"}, "url": f"https://github.com/{slug}/pull/{number}"}))
    raise SystemExit(0)
print("unexpected command", file=sys.stderr)
raise SystemExit(9)
PY
failures=0
source "$ROOT/tests/lib/assert.sh"
# shellcheck source=tests/lib/fake-cli.sh
source "$ROOT/tests/lib/fake-cli.sh"
fake_cli_exact "$BIN/gh"
export PATH="$BIN:$PATH"

collect_bundle() {
  "$PYTHON_BIN" "$SCRIPT" collect --root "$FIXTURE" --month "$MONTH" --bundle "$1" --format json
}

expect_fail() {
  if "$@"; then return 1; fi
  return 0
}

BUNDLE="$TMPDIR_TEST/bundle"
assert_cmd "valid complete bundle collects" collect_bundle "$BUNDLE"
assert_cmd "scope and critical totals are derived" "$PYTHON_BIN" - "$BUNDLE/run.json" "$BUNDLE/evidence.json" <<'PY'
import json
import sys
run = json.load(open(sys.argv[1], encoding="utf-8"))
evidence = json.load(open(sys.argv[2], encoding="utf-8"))
assert [repo["alias"] for repo in run["scope"]["expected_repos"]] == ["service"]
assert run["scope"]["local_availability"] == [{"alias": "service", "status": "available"}]
assert [source["account"] for source in run["scope"]["github_sources"]] == ["alice"]
assert evidence["coverage"] == {"status": "complete-for-declared-sources", "gaps": []}
assert evidence["totals"] == {
    "delivered_efforts": 4,
    "merged_delivery_prs_in_month": 2,
    "tracked_external_efforts": 1,
    "untracked_merged_pr_candidates": 1,
}
efforts = {item["slug"]: item for item in evidence["efforts"]}
assert efforts["effort-a"]["bucket"] == "merged-in-month"
assert efforts["effort-b"]["countable"] is True
assert efforts["effort-earlier"]["bucket"] == "merged-earlier"
assert efforts["effort-closed"]["countable"] is False
assert efforts["effort-tracked"]["bucket"] == "tracked-external"
assert efforts["effort-dependency"]["classification_errors"] == []
prs = {item["number"]: item for item in evidence["prs"]}
assert prs[1]["countable"] is True
assert prs[5]["role"] == "dependency" and prs[5]["countable"] is False
assert prs[6]["role"] == "context-only" and prs[6]["countable"] is False
assert prs[7]["role"] == "untracked-candidate" and prs[7]["countable"] is False
assert prs[8]["owner"] == "Example" and prs[8]["repo"] == "Service"
assert prs[8]["url"] == "https://github.com/Example/Service/pull/8"
assert prs[8]["countable"] is True
PY

assert_cmd "exact repo author and month query is owned by helper" grep -Fq $'search\tprs\t--repo\texample/service\t--author\talice\t--merged-at\t2026-08-01..2026-08-31\t--limit\t1000\t--json\tnumber,title,url,state,author,createdAt,closedAt' "$GH_LOG"
assert_cmd "extra local-path aliases do not expand scope" bash -c '! grep -Fq ignored "$1"' _ "$BUNDLE/run.json"
assert_cmd "pre-render validation re-derives evidence" "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json

EVIDENCE_SHA=$(plat_sha256 < "$BUNDLE/evidence.json")
cat > "$BUNDLE/report.fresh.md" <<EOF
# Rollup
Evidence SHA: $EVIDENCE_SHA
Measurement basis: effort-rollup-v2
Coverage: complete-for-declared-sources
Delivered efforts: 4
Merged delivery PRs in month: 2
effort:effort-a
effort:effort-b
effort:effort-earlier
effort:effort-mixedcase
https://github.com/example/service/pull/1
https://github.com/Example/Service/pull/8
EOF
assert_cmd "rendered Markdown binds evidence and counted records" "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --markdown "$BUNDLE/report.fresh.md" --format json

cp "$BUNDLE/evidence.json" "$TMPDIR_TEST/evidence.original"
cp "$BUNDLE/run.json" "$TMPDIR_TEST/run.original"
"$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["totals"]["delivered_efforts"] += 1
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "declared total drift fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

first_capture=$("$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["captures"][0]["capture_path"])
PY
)
cp "$BUNDLE/$first_capture" "$TMPDIR_TEST/capture.original"
printf 'drift\n' >> "$BUNDLE/$first_capture"
assert_cmd "capture hash drift fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/capture.original" "$BUNDLE/$first_capture"

cp "$FIXTURE/workspace/context.md" "$TMPDIR_TEST/context.original"
printf '\n' >> "$FIXTURE/workspace/context.md"
assert_cmd "context hash drift fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/context.original" "$FIXTURE/workspace/context.md"

"$PYTHON_BIN" - "$BUNDLE/run.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
del data["input_hashes"][".local-paths"]
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "missing required input hash fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/run.original" "$BUNDLE/run.json"

"$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
entry = next(item for item in data["captures"] if item["kind"] == "github-search")
old = "2026-08-01..2026-08-31"
new = "2026-08-01..2026-08-15"
entry["source_id"] = entry["source_id"].replace(old, new)
entry["logical_window"]["end"] = "2026-08-15"
entry["command"][entry["command"].index("--merged-at") + 1] = new
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "narrowed search window cannot replace full-month capture" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

"$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
entry = next(item for item in data["captures"] if item["kind"] == "github-search")
entry["record_count"] += 1
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "capture record-count drift fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

"$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["ignored"] = "ghp_" + "A" * 24
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "secret-bearing manifest fails validation" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

pr_one_capture=$("$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
entry = next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["captures"] if item["kind"] == "github-pr" and item["logical_window"]["pr"].endswith("#1"))
print(entry["capture_path"])
PY
)
cp "$BUNDLE/$pr_one_capture" "$TMPDIR_TEST/pr-one.original"
"$PYTHON_BIN" - "$BUNDLE/evidence.json" "$BUNDLE/$pr_one_capture" <<'PY'
import hashlib
import json
import sys
manifest, capture = sys.argv[1:]
data = json.load(open(manifest, encoding="utf-8"))
entry = next(item for item in data["captures"] if item["kind"] == "github-pr" and item["logical_window"]["pr"].endswith("#1"))
value = json.load(open(capture, encoding="utf-8"))
value["number"] = 99
value["url"] = "https://github.com/example/service/pull/99"
raw = (json.dumps(value) + "\n").encode()
open(capture, "wb").write(raw)
entry["sha256"] = hashlib.sha256(raw).hexdigest()
json.dump(data, open(manifest, "w", encoding="utf-8"))
PY
assert_cmd "PR response identity drift fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/pr-one.original" "$BUNDLE/$pr_one_capture"
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

"$PYTHON_BIN" - "$BUNDLE/evidence.json" "$BUNDLE" <<'PY'
import hashlib
import json
import sys
manifest, bundle = sys.argv[1:]
data = json.load(open(manifest, encoding="utf-8"))
template = next(item for item in data["captures"] if item["kind"] == "github-pr")
value = {"number": 99, "title": "Extra", "state": "MERGED", "mergedAt": "2026-08-09T00:00:00Z", "author": {"login": "alice"}, "url": "https://github.com/example/service/pull/99"}
raw = (json.dumps(value) + "\n").encode()
capture_path = f"{bundle}/captures/9999-github-pr.json"
open(capture_path, "wb").write(raw)
entry = dict(template)
entry.update({
    "source_id": "github-pr:example/service#99",
    "logical_window": {"pr": "example/service#99"},
    "command": ["gh", "pr", "view", "99", "--repo", "example/service", "--json", "number,title,state,mergedAt,author,url"],
    "capture_path": "captures/9999-github-pr.json",
    "sha256": hashlib.sha256(raw).hexdigest(),
})
data["captures"].append(entry)
json.dump(data, open(manifest, "w", encoding="utf-8"))
PY
assert_cmd "unexpected canonical PR capture fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
rm "$BUNDLE/captures/9999-github-pr.json"
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

"$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["efforts"][0]["bucket"] = "excluded"
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "model-facing bucket drift fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

"$PYTHON_BIN" - "$BUNDLE/evidence.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["captures"][0]["capture_path"] = "../escape.json"
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "capture path escape fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/evidence.original" "$BUNDLE/evidence.json"

"$PYTHON_BIN" - "$BUNDLE/run.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["collection_finished_at"] = "2000-01-01T00:00:00Z"
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "stale collection fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json
cp "$TMPDIR_TEST/run.original" "$BUNDLE/run.json"

printf '{"ignored":true}\n' > "$BUNDLE/supplemental/jira.json"
assert_cmd "supplemental bytes cannot alter canonical totals" "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --format json

cat > "$BUNDLE/report.bad.md" <<'MD'
Evidence SHA: wrong
Measurement basis: effort-rollup-v2
Coverage: complete-for-declared-sources
Delivered efforts: 3
Merged delivery PRs in month: 1
MD
assert_cmd "Markdown missing evidence and canonical records fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --markdown "$BUNDLE/report.bad.md" --format json

cat > "$BUNDLE/report.fresh.html" <<EOF
<html><head><style>.ba{display:grid;--noise:99;}</style></head><body>
<table>
  <tr><th>Bucket</th><th>Count</th></tr>
  <tr><td>Delivery PRs merged in month</td><td>2 <a href="https://github.com/example/service/pull/1">#1</a></td></tr>
</table>
<p>Evidence SHA:
  $EVIDENCE_SHA</p>
<p>Measurement basis: effort-rollup-v2</p>
<p>Coverage: complete-for-declared-sources</p>
<p>Delivered efforts: 4</p>
<p>Merged delivery PRs in month: 2</p>
<p>effort:effort-a effort:effort-b effort:effort-earlier effort:effort-mixedcase</p>
<a href="https://github.com/Example/Service/pull/8">#8</a>
</body></html>
EOF
assert_cmd "rendered HTML binds the same evidence contract" "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --html "$BUNDLE/report.fresh.html" --format json
assert_cmd "a passing report records no HTML findings" bash -c '[ "$(jq -r '\''.missing_html_contract | length'\'' "$1")" = 0 ]' _ "$BUNDLE/validation.json"

derive_html() {
  python3 - "$@" <<'PY'
import pathlib
import sys
src, dst, old, new = sys.argv[1:5]
text = pathlib.Path(src).read_text(encoding="utf-8")
assert text.count(old) == 1, f"fixture no longer matches the rendered report: {old}"
pathlib.Path(dst).write_text(text.replace(old, new), encoding="utf-8")
PY
}

GOOD_ROW='<td>2 <a href="https://github.com/example/service/pull/1">#1</a></td>'
STRAY_ROW='394<a href="https://github.com/example/service/pull/1">#1</a>395'
derive_html "$BUNDLE/report.fresh.html" "$BUNDLE/report.strayrow.html" "$GOOD_ROW" "$STRAY_ROW"
assert_cmd "count left outside a table cell fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --html "$BUNDLE/report.strayrow.html" --format json
assert_cmd "the stray count is named" grep -Fq "table text outside a cell: 394" "$BUNDLE/validation.json"

cat > "$BUNDLE/report.nofooter.html" <<'HTML'
<html><body><table><tr><td>Bucket</td><td>2</td></tr></table></body></html>
HTML
assert_cmd "HTML without the evidence footer fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --html "$BUNDLE/report.nofooter.html" --format json

VISIBLE_SHA=$(printf '<p>Evidence SHA:\n  %s</p>' "$EVIDENCE_SHA")
derive_html "$BUNDLE/report.fresh.html" "$BUNDLE/report.styleonly.html" "$VISIBLE_SHA" ""
derive_html "$BUNDLE/report.styleonly.html" "$BUNDLE/report.styleonly.html" "<style>" "<style>/* Evidence SHA: $EVIDENCE_SHA */"
assert_cmd "a contract token surviving only inside style does not count" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --html "$BUNDLE/report.styleonly.html" --format json
assert_cmd "the style-muted token is the only finding" bash -c '[ "$(jq -r '\''.missing_html_contract | join("|")'\'' "$1")" = "missing from HTML: Evidence SHA: $2" ]' _ "$BUNDLE/validation.json" "$EVIDENCE_SHA"

LIVE_LINK='<a href="https://github.com/Example/Service/pull/8">#8</a>'
BURIED_LINK='<!-- https://github.com/Example/Service/pull/8 --><span data-pr="https://github.com/Example/Service/pull/8">#8</span>'
derive_html "$BUNDLE/report.fresh.html" "$BUNDLE/report.unclickable.html" "$LIVE_LINK" "$BURIED_LINK"
assert_cmd "a counted PR URL a reader cannot see or click fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --html "$BUNDLE/report.unclickable.html" --format json
assert_cmd "the buried URL is the only finding" bash -c '[ "$(jq -r '\''.missing_html_contract | join("|")'\'' "$1")" = "missing from HTML: https://github.com/Example/Service/pull/8" ]' _ "$BUNDLE/validation.json"

derive_html "$BUNDLE/report.fresh.html" "$BUNDLE/report.prefix.html" '<p>Delivered efforts: 4</p>' '<p>Delivered efforts: 40</p>'
derive_html "$BUNDLE/report.prefix.html" "$BUNDLE/report.prefix.html" 'service/pull/1">#1</a>' 'service/pull/12">#12</a>'
assert_cmd "a count or PR URL that only prefix-matches fails" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --html "$BUNDLE/report.prefix.html" --format json
assert_cmd "both prefix-only tokens are named" bash -c '[ "$(jq -r '\''.missing_html_contract | join("|")'\'' "$1")" = "missing from HTML: Delivered efforts: 4|missing from HTML: https://github.com/example/service/pull/1" ]' _ "$BUNDLE/validation.json"

printf '<html></html>\n' > "$TMPDIR_TEST/outside.html"
assert_cmd "html outside the bundle is refused" expect_fail "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$BUNDLE/evidence.json" --html "$TMPDIR_TEST/outside.html" --format json

assert_cmd "non-empty bundle refuses implicit resume" expect_fail collect_bundle "$BUNDLE"
assert_cmd "foreign repo filter fails closed" expect_fail "$PYTHON_BIN" "$SCRIPT" collect --root "$FIXTURE" --month "$MONTH" --bundle "$TMPDIR_TEST/foreign" --repo absent --format json
assert_cmd "unsupported scope argument is rejected" expect_fail "$PYTHON_BIN" "$SCRIPT" collect --root "$FIXTURE" --month "$MONTH" --bundle "$TMPDIR_TEST/scope" --scope narrow --format json

FILTERED="$TMPDIR_TEST/filtered"
assert_cmd "declared repo filter collects" "$PYTHON_BIN" "$SCRIPT" collect --root "$FIXTURE" --month "$MONTH" --bundle "$FILTERED" --repo service --format json
assert_cmd "repo filter is stored visibly" "$PYTHON_BIN" - "$FILTERED/run.json" <<'PY'
import json
import sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["scope"]["repo_filter"] == "service"
PY

cp "$FIXTURE/workspace/context.md" "$TMPDIR_TEST/context.valid"
"$PYTHON_BIN" - "$FIXTURE/workspace/context.md" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
text = text.replace("## Team", "- `service` (example/service) - duplicate\n\n## Team")
open(path, "w", encoding="utf-8").write(text)
PY
assert_cmd "duplicate context repo fails closed" expect_fail "$PYTHON_BIN" "$SCRIPT" collect --root "$FIXTURE" --month "$MONTH" --bundle "$TMPDIR_TEST/duplicate-context" --format json
cp "$TMPDIR_TEST/context.valid" "$FIXTURE/workspace/context.md"

cp "$FIXTURE/workspace/config.md" "$TMPDIR_TEST/config.valid"
collect_error() {
  local bundle="$1" needle="$2" err
  err=$(collect_bundle "$bundle" 2>&1 >/dev/null) && return 1
  printf '%s\n' "$err" | grep -Fq -- "$needle"
}
printf 'github_org: example\ngithub_org: other\nwork_gh_account: alice\n' > "$FIXTURE/workspace/config.md"
assert_cmd "conflicting github_org fails closed and names the key" collect_error "$TMPDIR_TEST/conflicting-org" "config key github_org is ambiguous: conflicting-values"
printf 'github_org: example\n\n## Accounts\nwork_gh_account: alice\n' > "$FIXTURE/workspace/config.md"
assert_cmd "misplaced work_gh_account fails closed with the placement rule" collect_error "$TMPDIR_TEST/misplaced-work" "top-level keys must precede the first \`## \` heading"
cp "$TMPDIR_TEST/config.valid" "$FIXTURE/workspace/config.md"

printf '%s\n' '---
status: completed
repo: service
pr: https://github.com/example/service/pull/1
---' > "$FIXTURE/workspace/efforts/effort-a.md"
assert_cmd "duplicate effort slug across locations fails closed" expect_fail collect_bundle "$TMPDIR_TEST/duplicate-slug"
rm "$FIXTURE/workspace/efforts/effort-a.md"

write_effort effort-invalid '---
status: declined
repo: service
pr: https://github.com/example/service/pull/1
---'
INVALID_STATUS="$TMPDIR_TEST/invalid-status"
assert_cmd "unsupported effort status becomes explicit partial coverage" collect_bundle "$INVALID_STATUS"
assert_cmd "unsupported status is excluded from totals" "$PYTHON_BIN" - "$INVALID_STATUS/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-invalid")
assert effort["bucket"] == "excluded" and "invalid-status" in effort["classification_errors"]
assert data["coverage"]["status"] == "partial"
assert data["totals"]["delivered_efforts"] == 4
PY
rm "$FIXTURE/workspace/efforts/done/effort-invalid.md"

write_effort effort-ownerless '---
status: completed
repo: service
tracking_only: true
pr: https://github.com/example/service/pull/4
---'
OWNERLESS="$TMPDIR_TEST/ownerless"
assert_cmd "tracking-only effort without owner becomes explicit partial coverage" collect_bundle "$OWNERLESS"
assert_cmd "ownerless tracking effort is excluded" "$PYTHON_BIN" - "$OWNERLESS/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-ownerless")
assert effort["bucket"] == "excluded" and "missing-owner" in effort["classification_errors"]
assert data["totals"]["tracked_external_efforts"] == 1
PY
rm "$FIXTURE/workspace/efforts/done/effort-ownerless.md"

write_effort effort-location '---
status: in-progress
repo: service
pr: https://github.com/example/service/pull/1
---'
LOCATION_MISMATCH="$TMPDIR_TEST/location-mismatch"
assert_cmd "done effort with active status becomes explicit partial coverage" collect_bundle "$LOCATION_MISMATCH"
assert_cmd "status-location mismatch is excluded" "$PYTHON_BIN" - "$LOCATION_MISMATCH/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-location")
assert effort["bucket"] == "excluded" and "status-location-mismatch" in effort["classification_errors"]
assert data["totals"]["delivered_efforts"] == 4
PY
rm "$FIXTURE/workspace/efforts/done/effort-location.md"

write_effort effort-denied '---
status: completed
repo: service
---

## Lifecycle
- [x] PR opened - [#1](https://github.com/example/service/pull/1) - query numbers, **not** PR numbers; a bare sweep resolved `#5` to the unrelated CLOSED `example/service#5`'
DENIED="$TMPDIR_TEST/denied-pr-reference"
assert_cmd "denied bare PR numbers do not enter rollup delivery evidence" collect_bundle "$DENIED"
assert_cmd "rollup reuses lifecycle PR reference resolution" "$PYTHON_BIN" - "$DENIED/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-denied")
assert effort["delivery_prs"] == ["https://github.com/example/service/pull/1"]
assert "https://github.com/example/service/pull/5" not in effort["delivery_prs"]
assert effort["context_only_prs"] == []
PY
rm "$FIXTURE/workspace/efforts/done/effort-denied.md"

write_effort effort-bare '---
status: completed
repo: example/service
pr: "#1"
prs:
- "#2"

# another delivery
- "#3"
blocked-by:
- "#5"

# another dependency
- "#6"
---'
BARE="$TMPDIR_TEST/bare-pr-reference"
assert_cmd "owner-qualified bare PR references remain valid rollup evidence" collect_bundle "$BARE"
assert_cmd "rollup accepts canonical helper bare delivery and dependency references" "$PYTHON_BIN" - "$BARE/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-bare")
assert effort["classification_errors"] == []
assert effort["delivery_prs"] == [
    "https://github.com/example/service/pull/1",
    "https://github.com/example/service/pull/2",
    "https://github.com/example/service/pull/3",
]
assert effort["dependency_prs"] == [
    "https://github.com/example/service/pull/5",
    "https://github.com/example/service/pull/6",
]
PY
rm "$FIXTURE/workspace/efforts/done/effort-bare.md"

write_effort effort-wontfix-nine '---
status: wontfix
repo: service
pr: https://github.com/example/service/pull/9
---'
write_effort effort-cites-nine '---
status: completed
repo: service
pr: https://github.com/example/service/pull/1
---
See also https://github.com/example/service/pull/9'
CITED="$TMPDIR_TEST/cited-context"
assert_cmd "a PR cited as context by a countable effort still collects" collect_bundle "$CITED"
assert_cmd "a PR counts only through an effort that holds it as delivery" "$PYTHON_BIN" - "$CITED/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
efforts = {item["slug"]: item for item in data["efforts"]}
assert efforts["effort-cites-nine"]["countable"] is True
assert efforts["effort-wontfix-nine"]["countable"] is False
prs = {item["number"]: item for item in data["prs"]}
assert prs[9]["role"] == "delivery" and prs[9]["countable"] is False, prs[9]
assert prs[1]["countable"] is True
PY
rm "$FIXTURE/workspace/efforts/done/effort-wontfix-nine.md" "$FIXTURE/workspace/efforts/done/effort-cites-nine.md"

write_effort effort-malformed-pr '---
status: completed
repo: service
pr: definitely-not-a-pr
---'
MALFORMED_PR="$TMPDIR_TEST/malformed-pr"
assert_cmd "malformed PR reference yields partial coverage" collect_bundle "$MALFORMED_PR"
assert_cmd "malformed PR remains a classification error" "$PYTHON_BIN" - "$MALFORMED_PR/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-malformed-pr")
assert "unresolved-pr" in effort["classification_errors"]
assert data["coverage"]["status"] == "partial"
PY
rm "$FIXTURE/workspace/efforts/done/effort-malformed-pr.md"

write_effort effort-malformed-qualified-repo '---
status: completed
repo: example/service
pr: definitely-not-a-pr
---'
QUALIFIED_MALFORMED="$TMPDIR_TEST/malformed-qualified-repo"
assert_cmd "owner-qualified repo keeps malformed effort in scoped coverage" collect_bundle "$QUALIFIED_MALFORMED"
assert_cmd "owner-qualified malformed effort is explicit partial coverage" "$PYTHON_BIN" - "$QUALIFIED_MALFORMED/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-malformed-qualified-repo")
assert "unresolved-pr" in effort["classification_errors"]
assert data["coverage"]["status"] == "partial"
PY
rm "$FIXTURE/workspace/efforts/done/effort-malformed-qualified-repo.md"

write_effort effort-multiple-pr-scalar '---
status: completed
repo: service
pr: "example/service#1 example/service#2"
---'
MULTIPLE_SCALAR="$TMPDIR_TEST/multiple-pr-scalar"
assert_cmd "multiple bare references in scalar pr yield partial coverage" collect_bundle "$MULTIPLE_SCALAR"
assert_cmd "scalar pr retains its one-reference contract" "$PYTHON_BIN" - "$MULTIPLE_SCALAR/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
effort = next(item for item in data["efforts"] if item["slug"] == "effort-multiple-pr-scalar")
assert "unresolved-pr" in effort["classification_errors"]
assert data["coverage"]["status"] == "partial"
PY
rm "$FIXTURE/workspace/efforts/done/effort-multiple-pr-scalar.md"

cp "$FIXTURE/.local-paths" "$TMPDIR_TEST/local-paths.original"
printf 'ignored=%s\n' "$TMPDIR_TEST/ignored" > "$FIXTURE/.local-paths"
PARTIAL="$TMPDIR_TEST/partial"
assert_cmd "missing local mapping yields partial without removing discovery" collect_bundle "$PARTIAL"
assert_cmd "partial bundle remains internally valid" "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$PARTIAL/evidence.json" --format json
assert_cmd "partial coverage is explicit" "$PYTHON_BIN" - "$PARTIAL/run.json" "$PARTIAL/evidence.json" <<'PY'
import json
import sys
run = json.load(open(sys.argv[1], encoding="utf-8"))
evidence = json.load(open(sys.argv[2], encoding="utf-8"))
assert run["scope"]["local_availability"] == [{"alias": "service", "status": "missing"}]
assert evidence["coverage"]["status"] == "partial"
assert run["scope"]["github_sources"][0]["status"] == "complete"
PY
cp "$TMPDIR_TEST/local-paths.original" "$FIXTURE/.local-paths"

AUTH_BUNDLE="$TMPDIR_TEST/auth-fail"
GH_MODE=auth-fail assert_cmd "auth failure fails collection" expect_fail collect_bundle "$AUTH_BUNDLE"

SECRET_BUNDLE="$TMPDIR_TEST/secret-capture"
GH_MODE=secret-title assert_cmd "secret-bearing authority response fails collection" expect_fail collect_bundle "$SECRET_BUNDLE"
assert_cmd "secret-bearing authority response is not persisted" bash -c '! grep -R -Fq "ghp_" "$1"' _ "$SECRET_BUNDLE"

FAILED_SEARCH="$TMPDIR_TEST/failed-search"
GH_MODE=failed-search assert_cmd "exhausted search retry becomes partial" collect_bundle "$FAILED_SEARCH"
assert_cmd "partial failed-search bundle revalidates" "$PYTHON_BIN" "$SCRIPT" validate --root "$FIXTURE" --month "$MONTH" --manifest "$FAILED_SEARCH/evidence.json" --format json
assert_cmd "failed search records three attempts and nonzero partial coverage" "$PYTHON_BIN" - "$FAILED_SEARCH/evidence.json" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
search = next(item for item in data["captures"] if item["kind"] == "github-search")
assert search["attempt_count"] == 3
assert search["status"] == "failed"
assert data["coverage"]["status"] == "partial"
assert data["totals"]["merged_delivery_prs_in_month"] == 2
PY

assert_cmd "inventory starts bash as resolved on PATH and records the bare name" "$PYTHON_BIN" - "$SCRIPT" "$FIXTURE" "$TMPDIR_TEST/launch" <<'PY'
import importlib.util
import pathlib
import subprocess
import sys

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

started = []


def fake_run(argv, **kwargs):
    started.append(argv)
    return subprocess.CompletedProcess(argv, 0, b"", b"")


module.launch_argv = lambda argv: ["resolved-bash", *argv[1:]]
module.subprocess.run = fake_run
capture = module.inventory_capture(
    pathlib.Path(sys.argv[2]), "2026-08", pathlib.Path(sys.argv[3])
)
assert started and all(argv[0] == "resolved-bash" for argv in started), started
assert all(command[0] == "bash" for command in capture["command"]), capture["command"]
PY

assert_cmd "PR views are fetched concurrently" "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import sys
import threading

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
# `CommandResult` is a dataclass, and `dataclass()` resolves its annotations through
# `sys.modules`, so the module has to be registered before it executes.
sys.modules[spec.name] = module
spec.loader.exec_module(module)

# A barrier asserts the overlap without timing: every call must be in flight before
# any returns, so a serial fetch deadlocks and trips the timeout.
plan = {f"example/service#{number}": ["gh", "pr", "view", str(number)] for number in (1, 2, 3)}
barrier = threading.Barrier(len(plan), timeout=10)


def fake_run_json(args):
    barrier.wait()
    return module.CommandResult("complete", {"number": int(args[3])}, b"{}", 1, None)


module.run_json = fake_run_json
outcomes = module.fetch_concurrently(plan)
assert sorted(outcomes) == sorted(plan)
assert outcomes["example/service#2"].data == {"number": 2}
PY

assert_cmd "non-string timestamps are a clean ValueError, not a traceback" "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

# A non-string timestamp used to raise AttributeError inside parse_time, which
# main() does not catch, so validate crashed with a traceback. The type check
# at parse_time's entry turns every bad shape into ValueError, which main()
# reports as a clean ERROR with exit code 2.
for bad in (None, 123, 1.5, True, {"at": "2026-08-01"}, ["2026-08-01"]):
    try:
        module.parse_time(bad)
    except ValueError:
        pass
    except AttributeError:
        raise AssertionError(f"parse_time({bad!r}) raised AttributeError")
    else:
        raise AssertionError(f"parse_time({bad!r}) did not raise")
assert module.parse_time("2026-08-01T00:00:00Z").isoformat() == "2026-08-01T00:00:00+00:00"
assert module.parse_time("2026-08-01T12:00:00+00:00").isoformat() == "2026-08-01T12:00:00+00:00"
PY

assert_cmd "search pacing waits for the reset only when the budget is spent" "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import sys
import time

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

slept = []
module.time.sleep = slept.append


def rate(remaining, reset):
    result = module.CommandResult(
        "complete", {"resources": {"search": {"remaining": remaining, "reset": reset}}}, b"", 1, None
    )
    return result


now = int(time.time())
assert module.pace_for_search(rate(30, now + 30)) == 0.0 and not slept
assert 0 < module.pace_for_search(rate(0, now + 20)) <= 22 and len(slept) == 1
assert module.pace_for_search(rate(0, now - 5)) == 0.0 and len(slept) == 1
assert module.pace_for_search(rate(0, now + 3600)) == 0.0 and len(slept) == 1
assert module.pace_for_search(module.CommandResult("failed", None, b"", 1, "x")) == 0.0
assert module.pace_for_search(rate("n/a", now)) == 0.0 and len(slept) == 1
PY

assert_cmd "consecutive searches are spaced by the configured interval" env NASE_ROLLUP_SEARCH_INTERVAL=0.3 "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import sys
import time

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

module.space_searches()
started = time.monotonic()
module.space_searches()
module.space_searches()
assert time.monotonic() - started >= 0.55, time.monotonic() - started
PY

assert_cmd "prose shorthand outside declared owners names no PR" "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

owners = frozenset({"acme"})
prose = (
    "folded into SC#2/SC#5 body; the pre-/post-#4716 contradiction; "
    "see NuGet/Home#14113 and dotnet/msbuild#10266 and C3/SC#5"
)
assert module.context_prs(prose, owners) == [], module.context_prs(prose, owners)
real = "acme/widgets#4716 and https://github.com/Other/repo/pull/7"
assert sorted(module.context_prs(real, owners)) == [
    "https://github.com/Other/repo/pull/7",
    "https://github.com/acme/widgets/pull/4716",
], module.context_prs(real, owners)
assert module.extract_prs("acme/x#1", owners) == ["https://github.com/acme/x/pull/1"]
assert len(module.extract_prs("anyone/x#1")) == 1
PY

assert_cmd "a rate-limited search waits for the reset and retries" "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

limited = module.CommandResult("partial", None, b"", 1, "rate-limit-wait-too-long")
ok = module.CommandResult("complete", [], b"[]", 1, None)
rate = module.CommandResult("complete", {"resources": {"search": {"remaining": 0, "reset": 0}}}, b"", 1, None)
module.space_searches = lambda: None


def run(script, waits):
    calls = []

    def fake_run_json(args, **kwargs):
        calls.append(args)
        return rate if args[:3] == ["gh", "api", "rate_limit"] else script.pop(0)

    module.run_json = fake_run_json
    module.pace_for_search = lambda reading, force=False: waits
    return module.run_search(["gh", "search", "prs"]), calls


outcome, calls = run([limited, ok], 1.0)
assert outcome.status == "complete" and sum(c[1] == "search" for c in calls) == 2, calls
outcome, calls = run([limited], 0.0)
assert outcome.error == "rate-limit-wait-too-long" and sum(c[1] == "search" for c in calls) == 1, calls
outcome, calls = run([limited, limited, ok], 1.0)
assert outcome.status == "complete" and sum(c[1] == "search" for c in calls) == 3, calls
PY

assert_cmd "a renamed repo resolves to one canonical PR record" "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import sys
from datetime import datetime, timezone

spec = importlib.util.spec_from_file_location("effort_rollup_evidence", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

# GitHub redirects a renamed repo, so `gh pr view` on the old name reports the new
# URL. The old name must resolve, and old plus new must not count the PR twice.
old, new = "example/old-name#9", "example/new-name#9"
view = {"number": 9, "title": "Nine", "state": "MERGED", "mergedAt": "2026-08-10T00:00:00Z",
        "author": {"login": "alice"}, "url": "https://github.com/example/new-name/pull/9"}


class FakeCollector:
    def save(self, *args, **kwargs):
        pass


module.fetch_concurrently = lambda plan: {
    key: module.CommandResult("complete", dict(view), b"{}", 1, None) for key in plan
}
live, gaps = module.collect_pr_views(
    FakeCollector(),
    {old: "https://github.com/example/old-name/pull/9",
     new: "https://github.com/example/new-name/pull/9"},
)
assert gaps == [], gaps
assert live[old]["url"] == "https://github.com/example/new-name/pull/9"
assert module.resolve_pr_keys(live) == {old: new, new: new}

# validate rebuilds the same record from the saved capture, so both paths must agree.
entry = {"source_id": f"github-pr:{old}", "kind": "github-pr", "status": "complete",
         "logical_window": {"pr": old},
         "command": ["gh", "pr", "view", "9", "--repo", "example/old-name", "--json", "x"]}
rebuilt, rebuilt_gaps = module.reconstruct_live_prs([entry], {entry["source_id"]: dict(view)})
assert rebuilt_gaps == [], rebuilt_gaps
assert rebuilt[old]["id"] == live[old]["id"] == f"pr:{new}", (rebuilt[old]["id"], live[old]["id"])
assert rebuilt[old]["url"] == live[old]["url"] and rebuilt[old]["repo"] == "new-name"

for bad_number in (10,):
    try:
        module.view_identity(old, bad_number, "https://github.com/example/new-name/pull/10")
    except ValueError:
        pass
    else:
        raise AssertionError("a view for another PR number was accepted")

effort = {
    "slug": "e", "delivery_prs": ["https://github.com/example/old-name/pull/9"],
    "report_only_prs": [], "dependency_prs": [], "context_only_prs": [],
    "location": "done", "status": "completed", "tracking_only": False,
    "classification_errors": [], "source_mtime_month": "2026-08", "countable": False,
}
start = datetime(2026, 8, 1, tzinfo=timezone.utc)
end = datetime(2026, 9, 1, tzinfo=timezone.utc)
_, prs, totals = module.classify([effort], live, {new}, start, end)
assert [record["url"] for record in prs] == ["https://github.com/example/new-name/pull/9"], prs
assert totals["merged_delivery_prs_in_month"] == 1 and totals["delivered_efforts"] == 1, totals

import pathlib
import tempfile

with tempfile.TemporaryDirectory() as tmp:
    context = pathlib.Path(tmp) / "context.md"
    context.write_text(
        "## Repos\n"
        "- `svc` (example/new-name, renamed from `old-name`; KB file `x.md`) - a service\n"
        "- `plain` (example/plain) - another\n",
        encoding="utf-8",
    )
    scope = module.parse_scope(context, None)
assert scope[0]["former_full_name"] == "example/old-name", scope
assert "former_full_name" not in scope[1], scope
effort.update(repo_alias="svc", classification_errors=[])
selected = module.efforts_for_scope([effort], scope)
assert selected and selected[0]["classification_errors"] == [], selected

# A clone whose origin still uses the former name is the same repo, not a mismatch.
import subprocess

with tempfile.TemporaryDirectory() as tmp:
    clone = pathlib.Path(tmp).resolve() / "clone"
    clone.mkdir()
    subprocess.run(["git", "-C", str(clone), "init", "-q"], check=True)
    subprocess.run(
        ["git", "-C", str(clone), "remote", "add", "origin",
         "https://github.com/example/old-name.git"],
        check=True,
    )
    assert module.local_availability(scope[:1], {"svc": clone}) == [
        {"alias": "svc", "status": "available"}
    ], module.local_availability(scope[:1], {"svc": clone})
    drifted = [dict(scope[0], former_full_name="example/other-name")]
    assert module.local_availability(drifted, {"svc": clone}) == [
        {"alias": "svc", "status": "remote-mismatch"}
    ]
PY

if [[ "$failures" -eq 0 ]]; then
  printf '\neffort-rollup-evidence tests passed.\n'
  exit 0
fi

printf '\n%d effort-rollup-evidence assertion(s) failed.\n' "$failures" >&2
exit 1
