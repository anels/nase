#!/usr/bin/env bash
# One Python process runs every case: a process start per assertion took minutes on Windows.
set -u

ROOT=$(git rev-parse --show-toplevel)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/nase-design-scores.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

python3 - "$ROOT/.claude/scripts/design-score-ledger.py" "$TMP" <<'PY'
import contextlib
import importlib.util
import io
import json
import re
import shutil
import subprocess
import sys
from datetime import UTC, datetime, timedelta
from pathlib import Path

helper, tmp = sys.argv[1], Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("design_score_ledger", helper)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.utf8_stdio = lambda: None

NAMES = ["Specificity", "Testability", "Grounding", "Scope", "Root cause", "Intent",
         "System-level fix", "Risk", "Elegance", "Reviewability", "PR readiness",
         "Readiness", "ETA", "TL;DR"]
root = tmp / "root"
root.mkdir()
ledger = root / "workspace" / "stats" / "design-scores.jsonl"
failures = 0


def check(name, ok, detail=""):
    global failures
    if ok:
        print(f"PASS  {name}")
    else:
        failures += 1
        print(f"FAIL  {name} {detail}", file=sys.stderr)


def card(name, unread, *edits):
    """Each edit is Criterion=Score|Blocking|Rule|Gap, Criterion=drop, Criterion=twice or x=all-NS."""
    rows = {key: "PASS|-|-|-" for key in NAMES}
    extra = []
    for edit in edits:
        key, value = edit.split("=", 1)
        if value == "drop":
            del rows[key]
        elif value == "twice":
            extra.append(key)
        elif value == "all-NS":
            rows = {row: "NS|-|-|-" for row in rows}
        else:
            rows[key] = value
    lines = ["Scores follow.", "", "| Criterion | Score | Blocking | Rule | Gap |", "|---|---|---|---|---|"]
    lines += ["| " + " | ".join([key, *rows[key].split("|")]) + " |" for key in [*rows, *extra]]
    lines.append("")
    if unread is not None:
        lines.append("Unread: " + unread)
    lines.append("Free text.")
    path = tmp / name
    path.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    return str(path)


def run(*args):
    out, err = io.StringIO(), io.StringIO()
    sys.argv = [helper, *args, "--root", str(root)]
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            status = module.main()
        except SystemExit as exc:
            status = exc.code
    text = out.getvalue()
    return status, json.loads(text) if text else None, err.getvalue()


def rec(*cards, extra=()):
    files = [part for path in cards for part in ("--scorecard-file", path)]
    return run("record", "--slug", "s", "--mode", "auto", "--round", "1", *files, *extra)


def entries():
    if not ledger.is_file():
        return []
    return [json.loads(line) for line in ledger.read_text(encoding="utf-8").splitlines()]


def reset():
    shutil.rmtree(root / "workspace", ignore_errors=True)


FAIL_ROW = "Readiness=FAIL|-|-|No rollback step."
BLOCK_ROW = "Testability=WEAK|yes|direction|Criterion 4 cannot run."
SOFT_ROW = "Risk=WEAK|no|-|One risk has no owner."

# criterion 1
fail_card = card("fail.md", "none", FAIL_ROW, SOFT_ROW)
status, d, _ = rec(fail_card, extra=["--check"])
check("--check exits 0", status == 0, status)
check("--check prints the verdict", d["verdict"] == "needs-revision" and d["recorded"] is False, d)
check("--check writes nothing", entries() == [])
status, d, _ = rec(fail_card)
check("a FAIL row exits 0", status == 0, status)
check("a FAIL row prints needs-revision", d == {
    "verdict": "needs-revision", "fail": ["Readiness"], "blocking_weak": [],
    "non_blocking_weak": ["Risk"], "unread": [], "recorded": True}, d)
L = entries()
check("one line holds all 14 scores", len(L) == 1 and len(L[0]["scores"]) == 14
      and L[0]["scores"]["Readiness"] == "FAIL" and L[0]["scores"]["ETA"] == "PASS", L)
fields = ("slug", "mode", "round", "verdict", "verifiers", "blocker", "precheck_findings", "blocking")
check("line holds the run fields",
      [L[0][key] for key in fields] == ["s", "auto", 1, "needs-revision", 1, [], 0, []], L)
check("line holds the FAIL and WEAK gaps only",
      L[0]["gaps"] == {"Risk": "One risk has no owner.", "Readiness": "No rollback step."}, L)
check("ts is UTC to the second", re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", L[0]["ts"]) is not None, L)
rec(fail_card, extra=["--check"])
check("--check leaves an existing ledger unchanged", len(entries()) == 1)

reset()
_, d, _ = rec(card("block.md", "none", BLOCK_ROW))
check("a blocking WEAK is needs-revision",
      d["verdict"] == "needs-revision" and d["blocking_weak"] == ["Testability"] and d["fail"] == [], d)
L = entries()
check("blocking WEAK is stored",
      L[0]["blocking"] == ["Testability"] and L[0]["scores"]["Testability"] == "WEAK", L)

soft = card("soft.md", "none", SOFT_ROW, "ETA=N/A|-|-|No estimate is asked for.")
_, d, _ = rec(soft, extra=["--precheck-findings", "3"])
check("non-blocking WEAK and N/A are approved",
      d["verdict"] == "approved" and d["non_blocking_weak"] == ["Risk"], d)
last = entries()[-1]
check("--precheck-findings is stored", last["precheck_findings"] == 3 and last["scores"]["ETA"] == "N/A", last)

rec(card("long.md", "none", "Risk=WEAK|no|-|" + "x" * 400))
check("a gap is cut to 300 characters", entries()[-1]["gaps"]["Risk"] == "x" * 300)

# criterion 2 and every other invalid input
good = card("good.md", "none")


def invalid(name, needle, *cards):
    reset()
    status, d, err = rec(*cards)
    check(name, status == 2 and d is None and not ledger.exists() and err.count("\n") == 1
          and "bad.md" in err and needle in err, f"(status {status}: {err})")


for name, needle, unread, *edits in [
    ("13 rows", "TL;DR", "none", "TL;DR=drop"),
    ("a repeated row", "Scope", "none", "Scope=twice"),
    ("an unknown criterion", "Speed", "none", "Speed=PASS|-|-|-"),
    ("criterion names match exactly", "readiness", "none", "readiness=PASS|-|-|-"),
    ("a score outside the five values", "Scope", "none", "Scope=OK|-|-|-"),
    ("N/A on Readiness", "Readiness", "none", "Readiness=N/A|-|-|Not needed."),
    ("NS in the first file", "Scope", "none", "Scope=NS|-|-|-"),
    ("N/A row with no reason", "Risk", "none", "Risk=N/A|-|-|-"),
    ("FAIL row with no gap", "Scope", "none", "Scope=FAIL|-|-|-"),
    ("WEAK row with no gap", "Scope", "none", "Scope=WEAK|no|-|-"),
    ("WEAK row with Blocking -", "Scope", "none", "Scope=WEAK|-|-|A gap."),
    ("blocking row with another rule", "Scope", "none", "Scope=WEAK|yes|taste|A gap."),
    ("a row with six cells", "Scope", "none", "Scope=WEAK|no|-|a|b"),
    ("a row with four cells", "Scope", "none", "Scope=PASS|-|-"),
    ("no Unread line", "Unread", None),
]:
    invalid(name, needle, card("bad.md", unread, *edits))
bad = tmp / "bad.md"
bad.write_text("The verifier ran out of turns.\nUnread: none\n", encoding="utf-8")
invalid("an answer with no table", "table", str(bad))
bad.unlink()
invalid("a missing file", "bad.md", str(bad))
invalid("an invalid later file", "Scope", good, card("bad.md", "none", "Scope=OK|-|-|-"))

# criterion 3
reset()
part = card("part.md", "Batch 4, Batch 5")
status, d, _ = rec(part)
check("unread parts exit 0", status == 0, status)
check("unread parts are incomplete", d["verdict"] == "incomplete"
      and d["unread"] == ["Batch 4", "Batch 5"] and d["recorded"] is False, d)
check("incomplete writes nothing", entries() == [])

follow = card("follow.md", "none", "x=all-NS", FAIL_ROW)
_, d, _ = rec(card("first.md", "Batch 4, Batch 5", SOFT_ROW), follow)
check("follow-up FAIL gives needs-revision", d["verdict"] == "needs-revision"
      and d["fail"] == ["Readiness"] and d["non_blocking_weak"] == ["Risk"] and d["unread"] == [], d)
L = entries()
check("NS keeps the first file's scores", L[0]["verifiers"] == 2 and L[0]["scores"]["Risk"] == "WEAK"
      and sorted(L[0]["scores"].values()) == ["FAIL"] + ["PASS"] * 12 + ["WEAK"], L)

reset()
_, d, _ = rec(part, extra=["--accept-unread"])
check("--accept-unread approves from the rows", d["verdict"] == "approved" and d["recorded"] is True, d)
check("the accepted unread list is stored", entries()[0]["unread"] == ["Batch 4", "Batch 5"])
_, d, _ = rec(card("none.md", "None."), extra=["--check"])
check("`None.` means nothing is unread", d["verdict"] == "approved" and d["unread"] == [], d)

reset()
_, d, _ = rec(good, extra=["--blocker", "Assumption 2 failed.", "--blocker", "Stale claim."])
check("--blocker gives needs-revision",
      d["verdict"] == "needs-revision" and d["fail"] == [] and d["blocking_weak"] == [], d)
check("both blocker texts are stored", entries()[0]["blocker"] == ["Assumption 2 failed.", "Stale claim."])

# merge order
reset()
m1 = card("m1.md", "none", "Scope=WEAK|no|-|first scope", "Risk=WEAK|yes|intent|first risk",
          "Intent=FAIL|-|-|first intent", "Elegance=WEAK|no|-|first elegance")
rec(m1, card("m2.md", "none", "x=all-NS", "Scope=PASS|-|-|-", "Risk=N/A|-|-|later says none",
             "Intent=WEAK|yes|intent|later intent", "Elegance=WEAK|no|-|later elegance"))
L = entries()
check("a later PASS, N/A or weaker row replaces nothing", L[0]["scores"]["Scope"] == "WEAK"
      and L[0]["scores"]["Risk"] == "WEAK" and L[0]["scores"]["Intent"] == "FAIL"
      and L[0]["blocking"] == ["Risk"], L)
check("a tie keeps the earlier row", L[0]["gaps"]["Elegance"] == "first elegance", L)

reset()
_, d, _ = rec(m1, card("m3.md", "none", "x=all-NS", "Scope=WEAK|yes|decision|now blocking",
                       "Elegance=FAIL|-|-|now failing", "Grounding=WEAK|no|-|new gap"))
check("a strictly worse later row replaces", d["blocking_weak"] == ["Scope", "Risk"]
      and d["fail"] == ["Intent", "Elegance"] and d["non_blocking_weak"] == ["Grounding"], d)
_, d, _ = rec(part, card("m4.md", "Batch 9", "x=all-NS"))
check("the last file's unread list wins", d["verdict"] == "incomplete" and d["unread"] == ["Batch 9"], d)

# criterion 4
reset()
ledger.mkdir(parents=True)
status, d, err = rec(fail_card)
check("an unwritable ledger exits 1", status == 1, status)
check("an unwritable ledger still prints the verdict",
      d["verdict"] == "needs-revision" and d["recorded"] is False, d)
check("an unwritable ledger reports the error", err != "")

# criterion 5
now = datetime.now(UTC)


def line(slug, days, verdict, fail=(), blocking=(), unread=(), verifiers=1):
    return json.dumps({
        "ts": (now - timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ"), "slug": slug,
        "mode": "auto", "round": 1, "verdict": verdict,
        "scores": {name: "FAIL" for name in fail} | {name: "WEAK" for name in blocking},
        "blocking": list(blocking), "gaps": {}, "unread": list(unread),
        "verifiers": verifiers, "blocker": [], "precheck_findings": 0})


def write_ledger(rows):
    reset()
    ledger.parent.mkdir(parents=True)
    ledger.write_text("\n".join(rows) + "\n", encoding="utf-8")


rows = [
    line("a", 3, "needs-revision", fail=["Testability", "Scope"], unread=["Batch 4"]),
    line("a", 2, "needs-revision", fail=["Readiness"], blocking=["Testability"]),
    "{not json",
    line("b", 1, "approved", verifiers=3),
]
write_ledger(rows)
_, d, _ = run("tally")
check("tally matches the fixture", d == {
    "rounds": 3, "approved": 1, "needs_revision": 2, "first_rounds": 2, "first_rounds_approved": 1,
    "by_criterion": [{"criterion": "Testability", "fail": 1, "blocking_weak": 1},
                     {"criterion": "Readiness", "fail": 1, "blocking_weak": 0},
                     {"criterion": "Scope", "fail": 1, "blocking_weak": 0}],
    "rounds_with_unread": 2, "extra_verifiers": 2, "skipped_lines": 1}, d)

rows.append(rows[-1])
write_ledger(rows)
_, d, _ = run("tally")
check("a repeated line is counted once",
      d["rounds"] == 3 and d["extra_verifiers"] == 2 and d["approved"] == 1, d)
_, d, _ = run("tally", "--slug", "a")
check("--slug limits the tally", d["rounds"] == 2 and d["approved"] == 0 and d["first_rounds"] == 1
      and d["first_rounds_approved"] == 0 and d["extra_verifiers"] == 0, d)

write_ledger([*rows, '{"slug": "c"}', "[1]"])
_, d, _ = run("tally")
check("a line with missing fields is skipped", d["rounds"] == 3 and d["skipped_lines"] == 3, d)
_, d, _ = run("tally", "--days", "2")
check("--days drops older rounds", d["rounds"] == 1, d)
check("a design first scored before the window is no first round",
      d["first_rounds"] == 1 and d["first_rounds_approved"] == 1, d)

write_ledger([line("old", 1, "approved"), line("old", 100, "needs-revision")])
_, d, _ = run("tally")
check("the default window is 90 days and order follows ts", d["rounds"] == 1 and d["first_rounds"] == 0, d)
_, d, _ = run("tally", "--days", "120")
check("a wider window takes the older round",
      d["rounds"] == 2 and d["first_rounds"] == 1 and d["first_rounds_approved"] == 0, d)

reset()
_, d, _ = run("tally")
check("a missing ledger is an empty tally",
      d["rounds"] == 0 and d["by_criterion"] == [] and d["skipped_lines"] == 0, d)

# The real command line, once for success and once for a usage error.
cli = subprocess.run(
    [sys.executable, helper, "record", "--slug", "s", "--mode", "auto", "--round", "1",
     "--scorecard-file", fail_card, "--root", str(root)], capture_output=True, text=True, check=False)
check("the command records a round", cli.returncode == 0
      and json.loads(cli.stdout)["recorded"] is True and len(entries()) == 1, cli)
cli = subprocess.run([sys.executable, helper, "record", "--root", str(root)],
                     capture_output=True, text=True, check=False)
check("the command exits 2 on missing arguments", cli.returncode == 2 and cli.stdout == "", cli)

if failures:
    sys.exit(f"{failures} failure(s)")
print("design-score-ledger tests passed")
PY
