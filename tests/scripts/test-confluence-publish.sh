#!/usr/bin/env bash
# Regression tests for .claude/scripts/confluence-publish.py (plan/render).
# Fixture-driven: no Atlassian credentials and no network are needed.
set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

SCRIPT=.claude/scripts/confluence-publish.py
FIX=tests/fixtures/confluence-publish
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n     %s\n' "$1" "$2"; fails=$((fails + 1)); }

check() {
  local name="$1" actual="$2" expected="$3"
  if [ "$actual" = "$expected" ]; then pass "$name"; else fail "$name" "got '$actual', want '$expected'"; fi
}

check_contains() {
  local name="$1" haystack="$2" needle="$3"
  case "$haystack" in
    *"$needle"*) pass "$name" ;;
    *) fail "$name" "missing '$needle'" ;;
  esac
}

check_absent() {
  local name="$1" haystack="$2" needle="$3"
  case "$haystack" in
    *"$needle"*) fail "$name" "unexpected '$needle'" ;;
    *) pass "$name" ;;
  esac
}

plan_of() {
  python3 "$SCRIPT" plan --source "$1" --out-dir "$2" >/dev/null 2>&1
  echo $?
}

jqp() { python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2],{'d':d}))" "$1" "$2"; }

# --- void elements: the failure that emitted an empty document -------------
out="$WORK/void"; rc=$(plan_of "$FIX/void-elements.html" "$out")
check "void: plan exits 0" "$rc" "0"
body=$(cat "$out"/page-000.body.html 2>/dev/null)
if [ -n "$body" ]; then pass "void: body is non-empty"; else fail "void: body is non-empty" "empty output"; fi
check "void: title from <title>" "$(jqp "$out/plan.json" "d['title']")" "Void Element Regression"
check_contains "void: content after <head> survives" "$body" "Still emitted."
check_contains "void: br emitted" "$body" "<br />"
check_absent "void: img dropped" "$body" "missing.png"

# --- anchors, notes and table widths ---------------------------------------
# An in-page link is a silent failure: it renders whether or not it resolves, so
# the only way to know is to assert the shape Confluence answers to. The
# source's own `#slug` id means nothing there.
out="$WORK/anchors"; rc=$(plan_of "$FIX/anchors-notes-tables.html" "$out")
check "anchors: plan exits 0" "$rc" "0"
body=$(cat "$out"/page-000.body.html)
check_contains "anchors: heading link uses the rendered heading text" "$body" 'href="#2.-Two"'
check_absent   "anchors: source slug never published"                 "$body" 'href="#two"'
check_absent   "anchors: no empty href for an id-only anchor"         "$body" '<a href=""'
check_contains "anchors: unresolvable link keeps its label"           "$body" 'see note A for the caveat'
check_absent   "anchors: unresolvable link drops the anchor"          "$body" 'href="#note-a"'
check_contains "anchors: external link untouched"                     "$body" 'href="https://example.com/spec"'
warn=$(jqp "$out/plan.json" "' '.join(d['warnings'])")
check_contains "anchors: dropped links are reported"                  "$warn" "in-page link"

check_contains "notes: a run collapses into one expand" "$body" "<summary>ℹ️ Note</summary>"
check_contains "notes: every note survives the fold"    "$body" 'late-arriving records'
check_contains "notes: a lone note stays inline"        "$body" '<blockquote><p>The only note here'
# Confluence's HTML import drops a blockquote's plain-text runs when they are not
# inside a <p>, leaving only the <a>/<code> elements standing.
check_contains "notes: self-collapsed blockquote gets a paragraph"   "$body" '<blockquote><p><strong>Self-collapsed note.</strong>'
check_contains "notes: text between inline tags survives"           "$body" 'Text between <a href="https://example.com/x">a link</a> and <code>a code span</code> must survive.'

check_contains "tables: widths are stamped"             "$body" 'data-colwidth='
check_contains "tables: six columns break out wide"     "$body" '<table data-layout="center" data-width="1011"'
# A narrow table's row must still add up to the page measure, and the prose
# column must beat the delta column - even widths are the defect being fixed.
widths=$(python3 -c 'import re,sys;b=open(sys.argv[1],encoding="utf-8").read();t=re.search(r"<table(?! data-layout).*?</table>",b,re.S).group(0);w=[int(x) for x in re.findall(r"data-colwidth=\"(\d+)\"",t)][:3];print(f"{len(w)} {sum(w)} {int(len(w)==3 and w[2]>w[1])}")' "$out/page-000.body.html")
check "tables: prose column widest, row sums to the page measure" "$widths" "3 760 1"

check_contains "toc: source sidebar becomes a collapsed contents block" "$body" 'data-extension-key="toc"'

out="$WORK/anchors-plain"
python3 "$SCRIPT" plan --source "$FIX/anchors-notes-tables.html" --out-dir "$out" \
  --toc never --no-group-notes --no-colwidth >/dev/null 2>&1
body=$(cat "$out"/page-000.body.html)
check_absent "toc: --toc never emits none"               "$body" 'data-extension-key="toc"'
check_absent "notes: --no-group-notes leaves runs alone" "$body" "<summary>ℹ️ Note"
check_absent "tables: --no-colwidth stamps nothing"      "$body" 'data-colwidth='

# --- mapping coverage ------------------------------------------------------
out="$WORK/mapping"; rc=$(plan_of "$FIX/mapping.html" "$out")
check "mapping: plan exits 0" "$rc" "0"
body=$(cat "$out"/page-000.body.html)
# The width stamp lands on the same tag, so assert both rather than loosening
# the colspan check to a needle a stray attribute could also satisfy.
check_contains "mapping: colspan preserved"        "$body" '<td colspan="2" data-colwidth='
check_contains "mapping: note panel"               "$body" 'data-type="panel-note"'
check_contains "mapping: warning panel"            "$body" 'data-type="panel-warning"'
check_contains "mapping: error panel"              "$body" 'data-type="panel-error"'
check_contains "mapping: success panel"            "$body" 'data-type="panel-success"'
check_contains "mapping: expand"                   "$body" '<details><summary>'
check_contains "mapping: code language"            "$body" '<code class="language-bash">'
check_contains "mapping: jira inline card"         "$body" 'data-card-appearance="inline"'
check_contains "mapping: plain link stays plain"   "$body" '<a href="https://example.com/plain">'
check_absent   "mapping: plain link not carded"    "$body" 'example.com/plain" data-card-appearance'
check_absent   "mapping: style stripped"           "$body" '<style'
check_absent   "mapping: script stripped"          "$body" '<script'
check_absent   "mapping: html wrapper stripped"    "$body" '<body'
check_absent   "mapping: sparkline dropped"        "$body" 'data-tip'
check_absent   "mapping: viewBox-less svg dropped" "$body" '<circle'
check_absent   "mapping: highlight spans flattened" "$body" '<span'
check_contains "mapping: pre content escaped"      "$body" 'echo hi &amp;&amp; exit 0'
check "mapping: chart subtrees dropped" "$(jqp "$out/plan.json" "d['dropped_chart_subtrees']")" "1"
check "mapping: no rasterizable charts" "$(jqp "$out/plan.json" "sum(len(p['visuals']) for p in d['pages'])")" "0"
# whitespace rule: unwrapped inline spans must not weld
check_contains "mapping: whitespace rule holds" "$body" "100 -&gt; 5"

# --- structural counts are preserved (no transformation path) --------------
src_tables=$(grep -o '<table' "$FIX/mapping.html" | wc -l | tr -d ' ')
out_tables=$(grep -o '<table' "$out"/page-000.body.html | wc -l | tr -d ' ')
check "mapping: table count preserved" "$out_tables" "$src_tables"
src_li=$(grep -o '<li' "$FIX/mapping.html" | wc -l | tr -d ' ')
out_li=$(grep -o '<li' "$out"/page-000.body.html | wc -l | tr -d ' ')
check "mapping: li count preserved" "$out_li" "$src_li"

# --- chart with a viewBox --------------------------------------------------
out="$WORK/chart"; rc=$(plan_of "$FIX/chart-viewbox.html" "$out")
check "chart: plan exits 0" "$rc" "0"
check "chart: one visual detected" "$(jqp "$out/plan.json" "sum(len(p['visuals']) for p in d['pages'])")" "1"
check "chart: viewBox width"  "$(jqp "$out/plan.json" "d['pages'][0]['visuals'][0]['width']")"  "400"
check "chart: viewBox height" "$(jqp "$out/plan.json" "d['pages'][0]['visuals'][0]['height']")" "200"
body=$(cat "$out"/page-000.body.html)
check_contains "chart: placeholder emitted" "$body" 'attach <code>chart-01.png</code>'
# The label names which chart is missing. Without it the panel reads the same for
# every chart on the page, so a reader cannot tell which one to attach.
check_contains "chart: placeholder names its heading" "$body" \
  '<strong>Chart:</strong> Chart Text - attach'
# the image already carries its labels, so a second text copy is page clutter
check_absent   "chart: no text duplicate of the image" "$body" 'Chart data (text)'
check_absent   "chart: svg markup not inlined" "$body" '<svg'

# --- self-closing tags must not leak parser state --------------------------
# A self-closed non-void tag gets a starttag callback and never an endtag. If it
# opened a dropped subtree, the drop counter never returns to zero and every
# element after it is discarded - silently, with exit 0.
out="$WORK/selfclose"; rc=$(plan_of "$FIX/self-closing.html" "$out")
check "self-closing: plan exits 0" "$rc" "0"
body=$(cat "$out"/page-000.body.html)
check_contains "self-closing: survives <i/> in a dropped subtree" "$body" "After a self-closed tag inside"
check_contains "self-closing: survives <svg/>"                    "$body" "After a self-closed viewBox-less svg"
check_contains "self-closing: survives <div class=cards/>"        "$body" "After a self-closed grid container"
check_contains "self-closing: survives <section/>"                "$body" "After a self-closed unwrapped section"
check_contains "self-closing: document tail is not swallowed"     "$body" "Nothing may swallow this."
check_absent   "self-closing: button chrome dropped"              "$body" "Export"

# --- CSS-grid blocks are rasterized, not unwrapped to paragraph soup -------
# A grid lays meaning out in two dimensions; unwrapping it yields a run of
# orphan labels and numbers, so the block is captured and screenshotted whole.
check "grid: one block visual detected" \
  "$(jqp "$out/plan.json" "sum(len(p['visuals']) for p in d['pages'])")" "1"
check "grid: classified as a block, not an svg" \
  "$(jqp "$out/plan.json" "d['pages'][0]['visuals'][0]['kind']")" "block"
check_contains "grid: placeholder emitted"  "$body" 'attach <code>chart-01.png</code>'
check_absent   "grid: rasterized block leaves no text duplicate" "$body" "Runs 1,643,173 Failures 412"
check_absent   "grid: card markup not inlined" "$body" '<strong>Runs</strong>'
# --no-rasterize must turn the block back into ordinary unwrapped content
out="$WORK/selfclose-norast"
python3 "$SCRIPT" plan --source "$FIX/self-closing.html" --out-dir "$out" --no-rasterize >/dev/null 2>&1
check "grid: --no-rasterize emits no visuals" \
  "$(jqp "$out/plan.json" "sum(len(p['visuals']) for p in d['pages'])")" "0"
check_contains "grid: --no-rasterize keeps the content" \
  "$(cat "$out"/page-000.body.html)" "<strong>Runs</strong>"

# --- nesting violations are detected, never rewritten ----------------------
for case in table-in-li table-in-panel table-in-cell; do
  out="$WORK/nest-$case"
  rc=$(plan_of "$FIX/nesting-$case.html" "$out")
  check "nesting $case: exits 4" "$rc" "4"
  msg=$(python3 "$SCRIPT" plan --source "$FIX/nesting-$case.html" --out-dir "$out" 2>&1 >/dev/null)
  check_contains "nesting $case: names the construct" "$msg" "NESTING:"
done

# --- markdown passthrough --------------------------------------------------
out="$WORK/md"; rc=$(plan_of "$FIX/digest.md" "$out")
check "markdown: plan exits 0" "$rc" "0"
check "markdown: kind" "$(jqp "$out/plan.json" "d['kind']")" "markdown"
check "markdown: title from leading h1" "$(jqp "$out/plan.json" "d['title']")" "Fixture Digest"
check "markdown: conservative threshold" "$(jqp "$out/plan.json" "d['split_threshold']")" "35000"
body=$(cat "$out"/page-000.body.md)
check_contains "markdown: table passed through" "$body" '| Metric | Value |'
check_contains "markdown: fence passed through" "$body" '```bash'
check_absent   "markdown: h1 title consumed"    "$body" '# Fixture Digest'
warns=$(jqp "$out/plan.json" "len(d['warnings'])")
if [ "$warns" -ge 1 ]; then pass "markdown: warns on local image"; else fail "markdown: warns on local image" "no warnings"; fi

# --- oversize: a single block larger than the cap cannot be split ----------
out="$WORK/big"; big="$WORK/big.html"
python3 - "$big" <<'PY'
import sys
cells = "".join("<tr><td>%s</td></tr>" % ("x" * 200) for _ in range(400))
open(sys.argv[1], "w", encoding="utf-8").write(
    "<html><head><title>Oversize</title></head><body><h1>Oversize</h1>"
    "<table>%s</table></body></html>" % cells)
PY
rc=$(plan_of "$big" "$out")
check "oversize: exits 3" "$rc" "3"
msg=$(python3 "$SCRIPT" plan --source "$big" --out-dir "$out" 2>&1 >/dev/null)
check_contains "oversize: names the cause" "$msg" "largest single block"

# --- every emitted body stays under the hard cap ---------------------------
# Read the cap from the script so this assertion cannot drift from the constant
# it guards.
cap=$(grep -Eho '^CAP_BYTES = [0-9]+' "$(dirname "$SCRIPT")"/confluence_markup.py | grep -Eo '[0-9]+')
[ -n "$cap" ] || { printf 'FAIL: CAP_BYTES not found in confluence_markup.py\n'; exit 1; }
overs=0
for plan in "$WORK"/*/plan.json; do
  [ -f "$plan" ] || continue
  for body in "$(dirname "$plan")"/page-*.body.*; do
    [ -f "$body" ] || continue
    size=$(wc -c < "$body" | tr -d ' ')
    [ "$size" -gt "$cap" ] && overs=$((overs + 1))
  done
done
check "every emitted body is under the $cap-byte cap" "$overs" "0"

# --- attach: the placeholder -> media-node swap ----------------------------
# The only part of `attach` that needs no network, and the part that silently
# no-ops if the panel wording in `capture_visual` drifts from PLACEHOLDER_RE.
swap=$(python3 - "$SCRIPT" "$WORK/selfclose/page-000.body.html" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("cp", sys.argv[1])
cp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cp)
body = open(sys.argv[2], encoding="utf-8").read()
node = '<figure data-type="media-single"><div data-type="media" data-id="X"></div></figure>'
out, hit = cp.replace_placeholder(body, "chart-01.png", node)
miss_out, miss = cp.replace_placeholder(body, "chart-99.png", node)
print("hit=%s node=%s panel=%s no_expand=%s tail=%s miss=%s intact=%s" % (
    hit,
    node in out,
    "attach <code>chart-01.png</code>" not in out,
    "Chart data (text)" not in out,
    "Nothing may swallow this." in out,
    miss,
    miss_out == body,
))
PY
)
check "attach: placeholder swapped for the media node" "$swap" \
  "hit=True node=True panel=True no_expand=True tail=True miss=False intact=True"

# --- re-attach: a refreshed attachment mints a new media id -----------------
# Embedding the id read from the attachment listing instead would leave the page
# rendering the superseded version while the status still said attached.
mkdir -p "$WORK/selfclose/assets" && : > "$WORK/selfclose/assets/chart-01.png"
reattach=$(python3 - "$SCRIPT" "$WORK/selfclose/plan.json" <<'PY'
import contextlib, importlib.util, io, json, sys, types
spec = importlib.util.spec_from_file_location("cp", sys.argv[1])
cp = importlib.util.module_from_spec(spec)
sys.modules["cp"] = cp
spec.loader.exec_module(cp)

calls = []
cp.api_token = lambda service, account: "token"
cp.resolve_site = lambda site: "example.atlassian.net"
cp.existing_attachments = lambda *a, **k: {
    "chart-01.png": {"id": "att500", "file_id": "stale-media-id"}
}
def fake_update(site, email, token, page_id, attachment_id, path):
    calls.append(("update", attachment_id))
    return {"extensions": {"fileId": "fresh-media-id"}}
def fake_upload(*a, **k):
    calls.append(("upload", None))
    return {"results": [{"extensions": {"fileId": "uploaded-media-id"}}]}
cp.update_attachment_data = fake_update
cp.upload_attachment = fake_upload

args = types.SimpleNamespace(
    plan=sys.argv[2], page_index=0, page_id="900", account="a@b.c",
    site=None, keychain_service="svc",
)
with contextlib.redirect_stdout(io.StringIO()):
    rc = cp.cmd_attach(args)
body = open(json.load(open(sys.argv[2]))["pages"][0]["body_file"], encoding="utf-8").read()
print("rc=%s calls=%s fresh=%s stale=%s" % (
    rc, calls, "fresh-media-id" in body, "stale-media-id" in body,
))
PY
)
check "attach: refresh embeds the new media id" "$reattach" \
  "rc=0 calls=[('update', 'att500')] fresh=True stale=False"

# --- one failed upload in a page is a failed attach, and the other one is kept ---
partial=$(python3 - "$SCRIPT" "$WORK/partial" <<'PY'
import contextlib, importlib.util, io, json, sys, types, urllib.error
from pathlib import Path
spec = importlib.util.spec_from_file_location("cp", sys.argv[1])
cp = importlib.util.module_from_spec(spec)
sys.modules["cp"] = cp
spec.loader.exec_module(cp)

out = Path(sys.argv[2])
(out / "assets").mkdir(parents=True)
visuals = []
for name in ("a.png", "b.png"):
    (out / "assets" / name).write_bytes(b"x")
    visuals.append({"png": name, "width": 10, "height": 10, "status": "pending"})
(out / "body.html").write_text("body", encoding="utf-8")
page = {"index": 0, "visuals": visuals, "body_file": str(out / "body.html")}
(out / "plan.json").write_text(json.dumps({"pages": [page]}), encoding="utf-8")

cp.api_token = lambda service, account: "token"
cp.resolve_site = lambda site: "example.atlassian.net"
cp.existing_attachments = lambda *a, **k: {}
cp.replace_placeholder = lambda body, png, node: (body, True)


def upload(site, email, token, page_id, path):
    if path.endswith("b.png"):
        raise urllib.error.HTTPError("https://example.atlassian.net", 500, "x", {}, None)
    return {"results": [{"extensions": {"fileId": "id-a"}}]}


cp.upload_attachment = upload
args = types.SimpleNamespace(
    plan=str(out / "plan.json"), page_index=0, page_id="900", account="a@b.c",
    site=None, keychain_service="svc",
)
with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
    rc = cp.cmd_attach(args)
saved = json.loads((out / "plan.json").read_text(encoding="utf-8"))["pages"][0]["visuals"]
print("rc=%s %s" % (rc, [v["status"] for v in saved]))
PY
)
check "attach: a partial failure exits 1 and keeps the finished upload" "$partial" \
  "rc=1 ['attached', 'attach-failed:http-500']"

# --- --site is validated before any token read or network call -------------
# The host is spliced into https://{site}/... next to a Basic-auth token, so
# `evil.example#`, `evil.example/x` and `a.atlassian.net@evil.example` would send the
# credential elsewhere.
sitecheck=$(python3 - "$SCRIPT" "$WORK/selfclose/plan.json" <<'PY'
import contextlib, importlib.util, io, sys, types
spec = importlib.util.spec_from_file_location("cp", sys.argv[1])
cp = importlib.util.module_from_spec(spec)
sys.modules["cp"] = cp
spec.loader.exec_module(cp)

touched = []
cp.api_token = lambda *a, **k: touched.append("token") or "token"
cp.open_https = lambda *a, **k: touched.append("network")

out = []
for site in ("evil.example#", "evil.example/x", "a.atlassian.net@evil.example",
             "evil.example", "atlassian.net", "https://evil.example", "x.atlassian.net:8080",
             "example.atlassian.net\nevil.example"):
    err = io.StringIO()
    args = types.SimpleNamespace(
        plan=sys.argv[2], page_index=0, page_id="900", account="a@b.c",
        site=site, keychain_service="svc",
    )
    with contextlib.redirect_stderr(err):
        rc = cp.cmd_attach(args)
    out.append("%s:%s:%s" % (rc, "Atlassian site" in err.getvalue(), "Traceback" in err.getvalue()))
print(" ".join(out), "touched=%s" % touched)
for good in ("example.atlassian.net", "https://example.atlassian.net/", "Example.Atlassian.net"):
    assert cp.resolve_site(good).lower() == "example.atlassian.net", good
PY
)
check "attach: hostile --site values are rejected before token or network" "$sitecheck" \
  "2:True:False 2:True:False 2:True:False 2:True:False 2:True:False 2:True:False 2:True:False 2:True:False touched=[]"

# --- the default site comes from baseUrl under ## Jira in workspace/config.md ---
# A top-level or conflicting baseUrl must stop the upload, not fall through to another root.
write_site_config() {
  mkdir -p "$WORK/site-$1/workspace"
  printf '%s' "$2" > "$WORK/site-$1/workspace/config.md"
}
write_site_config good $'github_org: example\n\n## Jira\nbaseUrl: https://cfg-org.atlassian.net/\n'
write_site_config misplaced $'baseUrl: https://cfg-org.atlassian.net\n\n## Jira\nproject: X\n'
write_site_config conflict $'## Jira\nbaseUrl: https://one.atlassian.net\nbaseUrl: https://two.atlassian.net\n'
mkdir -p "$WORK/site-none"
siteconf=$(python3 - "$SCRIPT" "$WORK" "$WORK/selfclose/plan.json" <<'PY'
import contextlib, importlib.util, io, os, sys, types
spec = importlib.util.spec_from_file_location("cp", sys.argv[1])
cp = importlib.util.module_from_spec(spec)
sys.modules["cp"] = cp
spec.loader.exec_module(cp)
work = sys.argv[2]
os.chdir(os.path.join(work, "site-none"))

def attach(root):
    cp.REPO_ROOT = os.path.join(work, root)
    err = io.StringIO()
    args = types.SimpleNamespace(
        plan=sys.argv[3], page_index=0, page_id="900", account="a@b.c",
        site=None, keychain_service="svc",
    )
    cp.api_token = lambda *a, **k: (_ for _ in ()).throw(AssertionError("token read"))
    with contextlib.redirect_stderr(err):
        rc = cp.cmd_attach(args)
    return rc, err.getvalue()

cp.REPO_ROOT = os.path.join(work, "site-good")
good = cp.resolve_site("")
rc, err = attach("site-misplaced")
misplaced = "%s:%s" % (rc, "under the `## Jira` heading" in err)
rc, err = attach("site-conflict")
conflict = "%s:%s" % (rc, "ambiguous (conflicting-values)" in err)
rc, err = attach("site-none")
none = "%s:%s" % (rc, "no Atlassian site to upload to" in err)
print(good)
print(misplaced)
print(conflict)
print(none)
PY
)
check "site: baseUrl is read from a real config under ## Jira" "$(printf '%s\n' "$siteconf" | sed -n 1p)" \
  "cfg-org.atlassian.net"
check "site: a top-level baseUrl exits 2 with the placement message" "$(printf '%s\n' "$siteconf" | sed -n 2p)" "2:True"
check "site: conflicting baseUrl values exit 2" "$(printf '%s\n' "$siteconf" | sed -n 3p)" "2:True"
check "site: no baseUrl in any root exits 2 with the usage message" "$(printf '%s\n' "$siteconf" | sed -n 4p)" "2:True"

# an attachment response with no fileId is a visible failure, not a broken <img>
noid=$(python3 - "$SCRIPT" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("cp", sys.argv[1])
cp = importlib.util.module_from_spec(spec)
sys.modules["cp"] = cp
spec.loader.exec_module(cp)
print("att_id=%r empty=%r" % (
    cp.media_id_of({"results": [{"id": "att777"}]}),
    cp.media_id_of({}),
))
PY
)
check "attach: att id is never used as a media id" "$noid" "att_id='' empty=''"

# --- rasterize scope: image the charts, keep the prose as text --------------
# The display:grid heuristic cannot tell a bar chart from a grid-laid-out incident
# card, and an imaged card loses search, copy-paste and its Jira links.
out="$WORK/scope-auto"; rc=$(plan_of "$FIX/rasterize-scope.html" "$out")
check "scope: heuristic plan exits 0" "$rc" "0"
check "scope: heuristic images both grid blocks" \
  "$(jqp "$out/plan.json" "sum(len(p['visuals']) for p in d['pages'])")" "2"

out="$WORK/scope-only"
python3 "$SCRIPT" plan --source "$FIX/rasterize-scope.html" --out-dir "$out" \
  --rasterize-only ba >/dev/null 2>&1
check "scope: --rasterize-only images just the named container" \
  "$(jqp "$out/plan.json" "sum(len(p['visuals']) for p in d['pages'])")" "1"
body=$(cat "$out"/page-000.body.html)
check_contains "scope: unnamed block keeps its prose" "$body" "a swallowed error surfaced"
check_contains "scope: unnamed block keeps its links" "$body" "browse/SRE-624400"

# an imaged block that draws nothing is prose: name it instead of letting the
# caller discover it from a screenshot after the page is live
warn=$(jqp "$WORK/scope-auto/plan.json" "' '.join(d['warnings'])")
check_contains "scope: prose-shaped image is flagged" "$warn" "chart-02.png"
check_absent   "scope: real chart is not flagged"     "$warn" "chart-01.png"
check "scope: explicit scope plans clean" \
  "$(jqp "$out/plan.json" "len(d['warnings'])")" "0"

# a misspelled class silently images nothing and drops the chart subtrees, which
# reads as a successful plan unless the mismatch is reported
out="$WORK/scope-typo"
python3 "$SCRIPT" plan --source "$FIX/rasterize-scope.html" --out-dir "$out" \
  --rasterize-only baa >/dev/null 2>&1
check "scope: typo images nothing" \
  "$(jqp "$out/plan.json" "sum(len(p['visuals']) for p in d['pages'])")" "0"
check_contains "scope: typo is reported" \
  "$(jqp "$out/plan.json" "' '.join(d['warnings'])")" "matched nothing in the source"

# naming a container and a class nested inside it is redundant, not a typo: a false
# typo warning on a real class teaches the reader to ignore the warning
out="$WORK/scope-nested"
python3 "$SCRIPT" plan --source "$FIX/rasterize-scope.html" --out-dir "$out" \
  --rasterize-only ba --rasterize-only bar >/dev/null 2>&1
check "scope: nested named class is not called a typo" \
  "$(jqp "$out/plan.json" "len(d['warnings'])")" "0"

# contradictory scope flags discard one of the two intents, so refuse instead
python3 "$SCRIPT" plan --source "$FIX/rasterize-scope.html" --out-dir "$WORK/scope-both" \
  --rasterize-only ba --no-rasterize >/dev/null 2>&1
check "scope: --rasterize-only with --no-rasterize is refused" "$?" "2"

out="$WORK/scope-md"
python3 "$SCRIPT" plan --source "$FIX/digest.md" --out-dir "$out" \
  --rasterize-only ba >/dev/null 2>&1
mdwarn=$(jqp "$out/plan.json" "' '.join(d['warnings'])")
check_contains "scope: markdown source reports the ignored flag" "$mdwarn" "--rasterize-only was ignored"
check_contains "scope: markdown converter warnings survive it" "$mdwarn" "markdown passthrough"

# --- ledger: resume, drift detection, orphans ------------------------------
LEDGER="$WORK/pubs.jsonl"
SRC="$FIX/mapping.html"
for i in 0 1 2; do
  python3 "$SCRIPT" ledger-append --ledger "$LEDGER" --source "$SRC" \
    --page-index "$i" --page-id "90000$i" --page-url "https://wiki/x/$i" \
    --published-at "2026-08-19T00:00:00Z" --published-body-sha256 "sha$i" >/dev/null
done

# a 5-page re-publish must resume: 3 updates + 2 creates, never one update
res=$(python3 "$SCRIPT" ledger-lookup --ledger "$LEDGER" --source "$SRC" --pages 5)
updates=$(printf '%s' "$res" | grep -c '"action": "update"')
creates=$(printf '%s' "$res" | grep -c '"action": "create"')
check "ledger: partial fan-out resumes (updates)" "$updates" "3"
check "ledger: partial fan-out resumes (creates)" "$creates" "2"
check_contains "ledger: carries prior body hash for drift" "$res" '"published_body_sha256": "sha0"'

# a shrinking re-publish reports the stranded child instead of deleting it
res=$(python3 "$SCRIPT" ledger-lookup --ledger "$LEDGER" --source "$SRC" --pages 2)
orphans=$(printf '%s' "$res" | python3 -c "import json,sys;print(len(json.load(sys.stdin)['orphans']))")
check "ledger: shrinking split reports 1 orphan" "$orphans" "1"

# an unrelated source is a clean create, not a false update
res=$(python3 "$SCRIPT" ledger-lookup --ledger "$LEDGER" --source "$FIX/digest.md" --pages 1)
check_contains "ledger: unknown source creates" "$res" '"action": "create"'

# the ledger is append-only: re-appending never rewrites an existing line
before=$(wc -l < "$LEDGER" | tr -d ' ')
python3 "$SCRIPT" ledger-append --ledger "$LEDGER" --source "$SRC" \
  --page-index 0 --page-id "900000" --page-url "https://wiki/x/0" \
  --published-at "2026-08-20T00:00:00Z" --published-body-sha256 "sha0-new" >/dev/null
after=$(wc -l < "$LEDGER" | tr -d ' ')
check "ledger: append-only (line added)" "$after" "$((before + 1))"
res=$(python3 "$SCRIPT" ledger-lookup --ledger "$LEDGER" --source "$SRC" --pages 1)
check_contains "ledger: lookup takes the latest record" "$res" '"published_body_sha256": "sha0-new"'

# a scratch-space key stops matching once tmp is cleaned, so every page would
# re-create instead of update: refuse it unless the caller says it is throwaway
TRANSIENT="$WORK/workspace/tmp/scrubbed/report.html"
mkdir -p "$(dirname "$TRANSIENT")"
cp "$SRC" "$TRANSIENT"
before=$(wc -l < "$LEDGER" | tr -d ' ')
err=$(python3 "$SCRIPT" ledger-append --ledger "$LEDGER" --source "$TRANSIENT" \
  --page-index 0 --page-id "900900" --page-url "https://wiki/x/t" \
  --published-at "2026-08-21T00:00:00Z" --published-body-sha256 "sha-t" 2>&1 >/dev/null)
rc=$?
after=$(wc -l < "$LEDGER" | tr -d ' ')
check "ledger: transient source refused" "$rc" "2"
check "ledger: transient source appends nothing" "$after" "$before"
check_contains "ledger: transient refusal names the fix" "$err" "durable artifact"
python3 "$SCRIPT" ledger-append --ledger "$LEDGER" --source "$TRANSIENT" \
  --page-index 0 --page-id "900900" --page-url "https://wiki/x/t" \
  --published-at "2026-08-21T00:00:00Z" --published-body-sha256 "sha-t" \
  --allow-transient-source >/dev/null
after=$(wc -l < "$LEDGER" | tr -d ' ')
check "ledger: transient source allowed with opt-in" "$after" "$((before + 1))"

# "workspace" as the tail of a directory name is not scratch space: compare whole
# path segments, or a durable /x/team-workspace/tmp/report.html gets refused
segments=$(python3 - "$SCRIPT" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("cp", sys.argv[1])
cp = importlib.util.module_from_spec(spec)
sys.modules["cp"] = cp
spec.loader.exec_module(cp)
print(" ".join(
    "%s=%s" % (label, cp.transient_source(path))
    for label, path in (
        ("scratch", "/a/workspace/tmp/x.html"),
        ("suffix", "/a/team-workspace/tmp/x.html"),
        ("prefix", "/a/workspace/tmpfiles/x.html"),
        ("durable", "/a/workspace/recaps/x.html"),
    )
))
PY
)
check "ledger: scratch detection compares path segments" "$segments" \
  "scratch=True suffix=False prefix=False durable=False"

# --- inline runs: the failure that shattered sentences into one-word lines ---
# A grid-laid-out card left out of the rasterize scope has to convert to
# semantic HTML. Emitting one closed paragraph per text run pushed every inline
# <code> to block level, where Confluence wraps it in a paragraph of its own.
out="$WORK/inline"
python3 "$SCRIPT" plan --source "$FIX/inline-run.html" --out-dir "$out" \
  --rasterize-only bars >/dev/null 2>&1
check "inline: plan exits 0" "$?" "0"
body=$(cat "$out"/page-000.body.html)

check_absent "inline: no code at block level" "$body" "</p><code>"
check_absent "inline: no code opening a block" "$body" "</code><p>"
check_contains "inline: sentence keeps its inline code" "$body" \
  "so <code>first_name</code> and"
check_contains "inline: space before inline code survives" "$body" "stamp a <code>?redacted=1</code>"
check_contains "inline: sentence continues after the code" "$body" "sentinel. See"
check_absent "inline: link is not its own block" "$body" '</p> <a href="https://github.com/acme'
check_contains "inline: b becomes strong" "$body" "<strong>Generated</strong>"
check_contains "inline: label and value share one paragraph" "$body" \
  "<p><strong>Generated</strong> 2026-09-03 <strong>Coverage</strong>"
check_contains "inline: separator survives a run ending at a tag" "$body" \
  "rollup-v2 <strong>Window</strong>"
check_absent "inline: adjacent spans do not weld" "$body" "rollup-v2<strong>"
check_contains "inline: ordinary paragraph untouched" "$body" \
  "<p>An ordinary paragraph with <code>inline code</code> stays one paragraph.</p>"
check_contains "inline: real chart still imaged" "$body" "chart-01.png"
check_contains "inline: panel content splits into paragraphs" "$body" \
  "<p>Problem</p> <p>The gate rejected <code>isHardDelete=false</code>.</p>"
check_absent "inline: panel content is not one welded run" "$body" "still live Problem"
panels=$(printf '%s' "$body" | grep -o 'data-type="panel-error"' | wc -l | tr -d ' ')
check "inline: consecutive panels both emitted, neither nested" "$panels" "2"

opens=$(printf '%s' "$body" | grep -o '<p>' | wc -l | tr -d ' ')
closes=$(printf '%s' "$body" | grep -o '</p>' | wc -l | tr -d ' ')
check "inline: paragraphs balance" "$opens" "$closes"
check_absent "inline: no empty paragraph" "$body" "<p></p>"

# An inline element outside INLINE_PASSTHROUGH is still inline: closing it must
# not end the sentence. A block-level wrapper must end it on the way in too, or
# the run before it welds onto the block's first line.
check_contains "inline: unknown inline tag keeps its sentence whole" "$body" \
  "<p>Latency was p95 above target, so we rolled back.</p>"
check_absent "inline: bare run does not weld onto the next block" "$body" \
  "Draft Body text follows"
check_contains "inline: block after a bare run gets its own paragraph" "$body" \
  "<p>Body text follows the tag.</p>"

# --- grid class discovery reads rules, not dots ----------------------------
# The regression: a decimal in a preceding declaration (`font: 15px/1.5`) used
# to pass as a class selector and swallow the real `.viz` after it, so the chart
# container never registered. That is a silent total loss - the container is not
# captured, CHART_CLASS drops the bars inside it, and the author's correct
# `--rasterize-only` class reports as matching nothing.
discovered=$(python3 - "$SCRIPT" "$FIX/grid-class-discovery.html" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("publish", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
with open(sys.argv[2], encoding="utf-8") as handle:
    print(",".join(sorted(module.layout_classes(handle.read()))))
PY
)
# Pre-fix this returned `5,after-pad,ba,wide`: a bogus numeric class, and three
# real containers lost - the one after the decimal, the second selector of a
# two-selector rule, and the one behind an attribute selector.
check "grid: discovery finds every grid selector and nothing else" \
  "$discovered" "after-pad,attr-cell,ba,ba-row,viz,wide"

out="$WORK/grid"; rc=$(plan_of "$FIX/grid-class-discovery.html" "$out")
check "grid: plan exits 0" "$rc" "0"
check "grid: every grid container is captured" \
  "$(jqp "$out/plan.json" "len([v for p in d['pages'] for v in p['visuals']])")" "3"
# The load-bearing consequence: an unregistered container leaves its bars to be
# dropped as decorative, so the chart becomes label soup with no image.
check "grid: no bar subtree dropped as decorative" \
  "$(jqp "$out/plan.json" "d['dropped_chart_subtrees']")" "0"

out="$WORK/grid-scoped"
python3 "$SCRIPT" plan --source "$FIX/grid-class-discovery.html" --out-dir "$out" \
  --rasterize-only viz >/dev/null 2>&1
check "grid: --rasterize-only exits 0" "$?" "0"
check "grid: the named class matches exactly one container" \
  "$(jqp "$out/plan.json" "len([v for p in d['pages'] for v in p['visuals']])")" "1"
check_absent "grid: a real class is not reported as a typo" \
  "$(jqp "$out/plan.json" "' '.join(d['warnings'])")" "matched"

# --- a chart drawn by script images blank, so plan refuses it ---------------
# The failure this pins: `render` reports `rendered` and `plan` reports no
# warning for an <svg> whose shapes never existed in the markup, because the
# capture pass runs with --disable-javascript. Only the markup shows it.
out="$WORK/blank"; err="$WORK/blank.err"
python3 "$SCRIPT" plan --source "$FIX/blank-svg-chart.html" --out-dir "$out" >/dev/null 2>"$err"
check "blank svg: plan exits 5" "$?" "5"
check_contains "blank svg: names the image" "$(cat "$err")" "chart-01.png"
check_contains "blank svg: names the cause" "$(cat "$err")" "disable-javascript"
check_contains "blank svg: names the fix" "$(cat "$err")" "chart-svg.py"

# A chart that does draw in the markup must not trip the same check.
out="$WORK/drawing"; rc=$(plan_of "$FIX/chart-viewbox.html" "$out")
check "blank svg: a real chart still passes" "$rc" "0"

# --- font stacks that headless Chrome does not resolve ----------------------
# Invisible in the authoring browser and only wrong in the published PNG, so the
# assertion is on the warning, not on pixels.
out="$WORK/fonts"; rc=$(plan_of "$FIX/font-stack-fallback.html" "$out")
check "fonts: plan still exits 0" "$rc" "0"
warns=$(jqp "$out/plan.json" "' '.join(d['warnings'])")
check_contains "fonts: resolves var() before judging" "$warns" "ui-sans-serif, -apple-system"
check_contains "fonts: reads the font shorthand" "$warns" "600 11px ui-monospace"
check_contains "fonts: judges a var() fallback" "$warns" "ui-serif"
check_absent "fonts: a terminated stack is not reported" "$warns" "Roboto"
check_absent "fonts: an unresolvable var is not guessed" "$warns" "defined-elsewhere"

# --- the capture window has to hold the block padding ----------------------
# An <svg> is pinned to its viewBox size while the capture block insets it by
# 12px, so a window sized to the viewBox alone loses the right and bottom edge -
# the chart frame, the last x tick, the bottom row of a treemap.
out="$WORK/pad"
python3 "$SCRIPT" plan --source "$FIX/chart-viewbox.html" --out-dir "$out" >/dev/null 2>&1
check "padding: svg viewBox is 400x200 before render" \
  "$(jqp "$out/plan.json" "[(v['width'],v['height']) for p in d['pages'] for v in p['visuals']]")" \
  "[(400, 200)]"
python3 "$SCRIPT" render --plan "$out/plan.json" >/dev/null 2>&1
recorded=$(jqp "$out/plan.json" "[(v['width'],v['height']) for p in d['pages'] for v in p['visuals']]")
status=$(jqp "$out/plan.json" "[v['status'] for p in d['pages'] for v in p['visuals']]")
if [ "$status" = "['skipped:no-renderer']" ]; then
  printf 'SKIP  padding: no headless Chrome on this machine\n'
else
  check "padding: render grows the window by 12px a side" "$recorded" "[(424, 224)]"
fi

# --- <pre> is verbatim and text-level markup adds no gap -------------------
# Unwrapped <span> siblings get a separator because their CSS gap is gone, but inside
# <pre> the source text is the layout, and `H<sub>2</sub>O` must not split the word.
out="$WORK/pretight"; rc=$(plan_of "$FIX/pre-and-tight-inline.html" "$out")
check "pre: plan exits 0" "$rc" "0"
body=$(cat "$out"/page-000.body.html 2>/dev/null)
check_contains "pre: highlighted spans keep the source text exactly" "$body" \
  "$(printf '<pre><code>def f(x):\n    return x\n</code></pre>')"
check_contains "tight: superscript does not split the word" "$body" "a2 and"
check_contains "tight: subscript does not split the word" "$body" "H2O,"
check_contains "tight: abbr and time keep their punctuation" "$body" "HTML, today."
check_contains "tight: sibling spans still get a separator" "$body" "Label Value</p>"

# --- notes: a paragraph between blockquotes must never be folded away ------
# The old lazy `.*?` run swallowed `<p>KEEP ME</p>` into the first note.
notes=$(python3 - "$(dirname "$SCRIPT")" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import confluence_markup as cm
html = ("<blockquote>A</blockquote><p>KEEP ME</p>"
        "<blockquote>B</blockquote><blockquote>C</blockquote>")
out = cm.group_note_runs(html)
print("keep=%s lead=%s fold=%s" % (
    "<p>KEEP ME</p>" in out,
    out.startswith("<blockquote>A</blockquote><p>KEEP ME</p>"),
    "<li><p>B</p></li><li><p>C</p></li>" in out,
))
PY
)
check "notes: paragraph between blockquotes survives the fold" "$notes" "keep=True lead=True fold=True"

# --- ledger: a different site or space is a different target ----------------
LEDGER2="$WORK/pubs-targets.jsonl"
python3 "$SCRIPT" ledger-append --ledger "$LEDGER2" --source "$SRC" --cloud-id c1 --space-key AAA \
  --page-index 0 --page-id 111 --page-url "https://wiki/a" \
  --published-at "2026-08-19T00:00:00Z" --published-body-sha256 shaA >/dev/null
res=$(python3 "$SCRIPT" ledger-lookup --ledger "$LEDGER2" --source "$SRC" --pages 1 --cloud-id c1 --space-key AAA)
check_contains "ledger: same site and space updates" "$res" '"page_id": "111"'
res=$(python3 "$SCRIPT" ledger-lookup --ledger "$LEDGER2" --source "$SRC" --pages 1 --cloud-id c1 --space-key BBB)
check_contains "ledger: other space creates" "$res" '"action": "create"'
check_absent   "ledger: other space never reuses the page id" "$res" '"page_id": "111"'
res=$(python3 "$SCRIPT" ledger-lookup --ledger "$LEDGER2" --source "$SRC" --pages 1)
check_contains "ledger: lookup without target flags still matches" "$res" '"page_id": "111"'

# --- the written artifacts are the same bytes on every platform ------------
# plan.json records each body's size, so a newline translated on write makes it wrong.
printf '# \346\240\207\351\242\230 \342\206\222 test\n\nfirst line\nsecond line\n' > "$WORK/unicode.md"
out="$WORK/unicode"
rc=$(PYTHONUTF8=0 PYTHONIOENCODING=cp1252 plan_of "$WORK/unicode.md" "$out")
check "output: a title outside cp1252 still plans" "$rc" "0"
check "output: recorded body size matches the file" \
  "$(jqp "$out/plan.json" "d['pages'][0]['bytes']")" \
  "$(wc -c < "$out/page-000.body.md" | tr -d ' ')"
check "output: body, plan and ledger carry no CR" \
  "$(cat "$out/page-000.body.md" "$out/plan.json" "$LEDGER2" | tr -dc '\r' | wc -c | tr -d ' ')" "0"

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'OK: confluence-publish plan/render contract holds\n'
  exit 0
fi
printf 'FAILED: %d assertion(s)\n' "$fails"
exit 1
