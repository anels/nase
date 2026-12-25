#!/usr/bin/env bash
set -u

ROOT=$(git rev-parse --show-toplevel)
HELPER="$ROOT/.claude/scripts/design-precheck.py"
FIXTURES="$ROOT/tests/fixtures/design-precheck"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/nase-design-precheck.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

python3 "$HELPER" "$FIXTURES/clean.md" --efforts-dir "$FIXTURES/efforts" >"$TMP/out"
assert_cmd "cli: a clean draft exits 0 and prints nothing" test "$?" = 0 -a ! -s "$TMP/out"
grep -v '^- Next:' "$FIXTURES/clean.md" >"$TMP/draft-clean.md"
python3 "$HELPER" "$TMP/draft-clean.md" --efforts-dir "$FIXTURES/efforts" >"$TMP/out"
assert_cmd "cli: a finding exits 1" test "$?" = 1
assert_contains "cli: text form is id, line, message" "$TMP/out" "tldr-shape: line 8: TL;DR lacks - Next:"
python3 "$HELPER" "$TMP/absent.md" >"$TMP/out" 2>"$TMP/err"
assert_cmd "cli: an unreadable draft exits 2" test "$?" = 2
python3 "$HELPER" "$FIXTURES/clean.md" --efforts-dir "$TMP/absent" >"$TMP/out" 2>"$TMP/err"
assert_cmd "cli: an --efforts-dir that is not a directory exits 2" test "$?" = 2

# One interpreter for every case below: each Python start is slow on Windows.
python3 - "$ROOT" "$TMP" <<'PY' || failures=$((failures + 1))
import contextlib
import io
import json
import pathlib
import sys

root, tmp = map(pathlib.Path, sys.argv[1:])
sys.path.insert(0, str(root / ".claude" / "scripts"))
from nase_script import load_script

precheck = load_script("design_precheck", root / ".claude" / "scripts" / "design-precheck.py")
fixtures = root / "tests" / "fixtures" / "design-precheck"
failures = 0


def run(draft, *args, efforts=fixtures / "efforts"):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        status = precheck.main([str(draft), "--efforts-dir", str(efforts), "--format", "json", *args])
    findings = json.loads(out.getvalue())["findings"]
    assert status == (1 if findings else 0), (status, findings)
    return findings


def expect(name, findings, *ids):
    global failures
    got = [finding["id"] for finding in findings]
    if got == list(ids):
        print(f"PASS  {name}")
    else:
        failures += 1
        print(f"FAIL  {name}: want {list(ids)}, got {findings}", file=sys.stderr)


def variant(name, *edits, base="clean", file="draft-clean.md"):
    text = (fixtures / f"{base}.md").read_text(encoding="utf-8")
    for old, new in edits:
        assert text.count(old) == 1, (name, old)
        text = text.replace(old, new)
    path = tmp / file
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


def case(name, *edits, ids=(), base="clean"):
    expect(name, run(variant(name, *edits, base=base, file=f"draft-{base}.md")), *ids)


for name in ("clean", "clean-list"):
    expect(f"fixture: {name}", run(fixtures / f"{name}.md"))

overlap = "- Overlap with `other-effort`: `src/cache.py` - safe: its PR1 is merged."
for finding, old, new in (
    ("tldr-shape", "- Next: build PR1.\n", ""),
    ("intent-shape", "- Not wanted: a new storage service.\n", ""),
    ("criteria-shape", "| Check | Baseline |", "| Proof | Baseline |"),
    ("criterion-without-check", "manual: read the latency panel", "read the latency panel"),
    ("baseline-missing", "| Check | Baseline |", "| Check | Before |"),
    ("pr-plan-shape", "Target PR count: 1", "Target PR count: 2"),
    ("none-without-evidence", "Evidence: no open PR touches the cache.\n", ""),
    ("touches-overlap", overlap, "There is no overlap with `other-effort`."),
):
    case(f"fixture: {finding}", (old, new), ids=[finding])

case("tldr: first ## heading is another", ("## TL;DR", "## Summary"), ids=["tldr-shape"])
case("tldr: no Now line", ("- Now:", "- Then:"), ids=["tldr-shape"])
case("tldr: no Blocker line", ("- Blocker:", "Blocker:"), ids=["tldr-shape"])
case("tldr: second ## heading is not Lifecycle", ("## Lifecycle", "## Terms"), ids=["tldr-shape"])
case("intent: no section", ("### Intent\n", "### Purpose\n"), ids=["intent-shape"])
case("intent: no Why", ("Why:", "Reason:"), ids=["intent-shape"])
case("intent: no Done looks like", ("Done looks like:", "Done:"), ids=["intent-shape"])
case("heading: the name followed by ' - ' matches", ("### Intent\n", "### Intent - confirmed\n"))
case("criteria: no section", ("### Success Criteria", "### Criteria"), ids=["criteria-shape"])
case("baseline: a data cell does not count",
     ("| Check | Baseline |", "| Check | Before |"), ("900 ms.", "baseline 900 ms."), ids=["baseline-missing"])
case("baseline: a line of text counts, in any case",
     ("| Check | Baseline |", "| Check | Before |"), ("### Success Criteria\n", "### Success Criteria\n\nBASELINE: 900 ms.\n"))

case("list: a range that stops short", ("4 to 7", "4 to 6"), base="clean-list", ids=["criterion-without-check"])
case("list: 'and' is not a range",
     ("Criteria 4 to 7", "Criteria 4 and 7"), base="clean-list", ids=["criterion-without-check"] * 2)
case("list: a comma list", ("Criteria 4 to 7", "Criteria 4, 5, 6 and 7"), base="clean-list")
case("list: a line outside Validation does not count",
     ("- Criterion 3:", "- Step 3:"), ("Criteria 8, 3:", "Criteria 8:"),
     ("Baseline: 8", "- Criterion 3: x\n\nBaseline: 8"), base="clean-list", ids=["criterion-without-check"])

case("pr plan: no section", ("### PR Plan", "### Plan"), ids=["pr-plan-shape"])
case("pr plan: no Target PR count", ("Target PR count: 1", "One PR."), ids=["pr-plan-shape"])
case("pr plan: another header", ("| PR | Scope |", "| Id | Scope |"), ids=["pr-plan-shape"])
case("pr plan: fsd-ready maybe", ("`tests/cache.sh` | yes |", "`tests/cache.sh` | maybe |"), ids=["pr-plan-shape"])
case("pr plan: no - reason", ("`tests/cache.sh` | yes |", "`tests/cache.sh` | no - waits on a deploy |"))
case("pr plan: a bare no", ("`tests/cache.sh` | yes |", "`tests/cache.sh` | no |"), ids=["pr-plan-shape"])
case("evidence: in the Scope cell",
     ("Evidence: no open PR touches the cache.\n", ""), ("add the cache |", "add the cache, evidence: PR list |"))
case("evidence: a note that says none", ("Evidence: no open PR touches the cache.", "None: no open PR."))

case("fence: headings inside fenced code are skipped",
     ("## TL;DR\n", "```md\n## Example\n### Intent\n```\n\n## TL;DR\n"))
case("fence: a fenced overlap line does not count",
     ("- Overlap with `other-effort`: `src/cache.py` - safe: its PR1 is merged.",
      "~~~\n- Overlap with `other-effort`: `src/cache.py` - safe: its PR1 is merged.\n~~~"),
     ids=["touches-overlap"])
case("table: a pipe inside backticks does not split the row",
     ("`bash tests/cache.sh a|b`", "`a | manual` or `b|c`"))

case("overlap line: dependency form", (overlap, overlap.replace("- safe:", "- dependency:")))
case("overlap line: no reason", (overlap, overlap.replace(" its PR1 is merged.", "")), ids=["touches-overlap"])
case("overlap line: without the path", (overlap, overlap.replace("`src/cache.py`", "the cache")), ids=["touches-overlap"])
case("overlap line: without the slug", (overlap, overlap.replace("`other-effort`", "other-effort")), ids=["touches-overlap"])

no_line = variant("no overlap line", (overlap, ""))
for index, (mine, theirs, hit) in enumerate((
    ("src/cache.py", "src/cache.py", True),
    ("src/cache.py", "src/other.py", False),
    ("tests/scripts/x.sh", "tests/*", True),
    ("tests/*", "tests/scripts/x.sh", True),
    ("src/a/b.py", "src/", True),
    ("src/", "src/a/b.py", True),
    ("src/a/b.py", "src", False),
    ("repo-a:src/a.py", "repo-b:src/a.py", False),
)):
    efforts = tmp / f"paths-{index}"
    efforts.mkdir()
    other = (fixtures / "efforts" / "other-effort.md").read_text(encoding="utf-8")
    (efforts / "other-effort.md").write_text(other.replace("src/cache.py", theirs), encoding="utf-8")
    draft = variant("paths", ("`src/cache.py`, `tests/cache.sh`", f"`{mine}`"), (overlap, ""), file="draft-paths.md")
    expect(f"paths: {mine} against {theirs}", run(draft, efforts=efforts), *(["touches-overlap"] if hit else []))

efforts = tmp / "excluded"
other = (fixtures / "efforts" / "other-effort.md").read_text(encoding="utf-8")
for name in ("done/finished.md", "archive/old.md", "clean.md", "mine.md"):
    (efforts / name).parent.mkdir(parents=True, exist_ok=True)
    (efforts / name).write_text(other, encoding="utf-8")
expect("others: done/, archive/ and the draft's own slug are left out",
       run(no_line, "--slug", "mine", efforts=efforts), "touches-overlap")
(efforts / "clean.md").unlink()
expect("others: --slug replaces the file name", run(no_line, "--slug", "mine", efforts=efforts))
(efforts / "clean.md").write_text(other, encoding="utf-8")
(efforts / "mine.md").unlink()
expect("others: the default slug drops draft- and .md", run(no_line, efforts=efforts))

efforts = tmp / "no-repo"
efforts.mkdir()
(efforts / "other-effort.md").write_text(other.replace("repo: acme/widget\n", ""), encoding="utf-8")
draft = variant("no repo", ("repo: acme/widget\n", ""), (overlap, ""), ("- Next: build PR1.\n", ""))
expect("repo: with no repo: only the overlap check is skipped", run(draft, efforts=efforts), "tldr-shape")

raise SystemExit(1 if failures else 0)
PY

if [ "$failures" -ne 0 ]; then
  printf '%s failure(s)\n' "$failures" >&2
  exit 1
fi
printf 'All design-precheck tests passed.\n'
