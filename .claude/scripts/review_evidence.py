#!/usr/bin/env python3
"""Classify private discuss-pr observations and render only eligible review facts."""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nase_git
from nase_fs import atomic_write, sha256_bytes
from nase_json import canonical_bytes
from nase_script import utf8_stdio
from nase_secrets import stream_secret_kind

HUNK = re.compile(r"@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@")
OID = re.compile("[a-f0-9]{40}")
NAME = re.compile("[A-Za-z0-9_.-]+")


class EvidenceError(ValueError):
    """Only safe, fixed diagnostic text may reach the caller."""


def text(value):
    return isinstance(value, str) and bool(value.strip())


def git(checkout, *args):
    result = nase_git.run(*args, repo=checkout)
    if result.returncode:
        raise EvidenceError("cannot read base/head or complete diff")
    return result.stdout.decode()


def patch_lines(record):
    checkout = Path(record["checkout"])
    base, head = record["base"], record["head"]
    if not (OID.fullmatch(base) and OID.fullmatch(head)
            and git(checkout, "rev-parse", "HEAD").strip() == head
            and not git(checkout, "status", "--porcelain", "--untracked-files=no")):
        raise EvidenceError("review requires a clean checkout at the current PR head")
    patch = git(checkout, "-c", "core.quotePath=false", "diff", "--no-ext-diff",
                "--no-textconv", "--no-color", "--find-renames", "--src-prefix=a/",
                "--dst-prefix=b/", "--unified=3", f"{base}...{head}", "--")
    if not patch:
        raise EvidenceError("empty PR diff")
    anchors = {}
    old = new = None
    in_hunk = False
    for line in patch.split("\n"):
        if line.startswith("diff --git "):
            old = new = None
            in_hunk = False
        elif not in_hunk and line.startswith("--- a/"):
            old = line[6:].rstrip("\t")
        elif not in_hunk and line.startswith("+++ b/"):
            new = line[6:].rstrip("\t")
        elif match := HUNK.match(line):
            left, right = map(int, match.groups())
            in_hunk = True
        elif in_hunk:
            if line.startswith((" ", "-")):
                if old:
                    anchors[old, left, "LEFT"] = line.startswith("-")
                left += 1
            if line.startswith((" ", "+")):
                if new:
                    anchors[new, right, "RIGHT"] = line.startswith("+")
                right += 1
    return anchors


def resolve_observations(record):
    sources = {}
    proven = {}
    for name, obs in record["observations"].items():
        if not NAME.fullmatch(name) or not text(obs.get("observed")) or not text(obs.get("quote")):
            continue
        if "run" in obs:
            run = obs["run"]
            if (run.get("head") == record["head"] and text(run.get("command"))
                    and type(run.get("exit")) is int and obs["quote"] in run["output"].splitlines()):
                proven[name] = ("run", run["command"], obs["quote"])
        elif text(obs.get("path")):
            path = obs["path"]
            if path.startswith("/") or any(part in ("", ".", "..") for part in path.split("/")):
                continue
            if path not in sources:
                result = nase_git.run("show", record["head"] + ":" + path, repo=record["checkout"])
                sources[path] = result.stdout.decode().split("\n") if result.returncode == 0 else []
            n = obs.get("line")
            if type(n) is int and 0 < n <= len(sources[path]) and sources[path][n-1] == obs["quote"]:
                proven[name] = ("source", path, n)
    return proven


def evidence_gap(finding, proven):
    premises = finding.get("premises", {})
    origins = set()
    causes = set()
    impact = set()
    for role in ("trigger", "change", "impact", *sorted(set(premises) - {"trigger", "change", "impact"})):
        refs = premises.get(role)
        if not isinstance(refs, list) or not refs:
            return "missing premise: " + role
        for name in refs:
            if not NAME.fullmatch(name):
                raise EvidenceError("invalid observation id")
            if name not in proven:
                return "missing evidence: " + name
            origin = proven.get(name)
            origins.add(origin)
            if role in ("trigger", "change"):
                causes.add(origin)
            elif role == "impact":
                impact.add(origin)
    if len(origins) < 2:
        return "a single observation does not establish the full claim"
    if not impact - causes:
        return "missing independent impact evidence"
    return None


def locate(finding, anchors):
    for option in [finding["anchor"], *finding.get("alternatives", [])]:
        path, line, side = (option.get(k) for k in ("path", "line", "side"))
        key = path, line, side
        if not text(path) or type(line) is not int or side not in ("LEFT", "RIGHT"):
            continue
        if key not in anchors:
            continue
        result = {"path": path, "line": line, "side": side}
        if "start_line" in option:
            start = option["start_line"]
            if not (type(start) is int and 0 < start < line and
                    all((path, n, side) in anchors for n in range(start, line))):
                continue
            result.update(start_line=start, start_side=side)
        return result
    return None


def publishable(f, focus, changed):
    kind, state = f["kind"], f["disposition"]
    if (f.get("publish") != "draft" or f.get("introduced") is not True
            or f.get("safe") is not True or f.get("deduped") is not True
            or f.get("severity") not in {"critical", "high", "medium", "low"}
            or (focus == "bugs" and kind != "issue")):
        return False
    if kind == "question":
        return (f.get("research_exhausted") is True and state in {"needs-answer", "non-blocking"}
                and f["confidence"] >= 50)
    if f["confidence"] < 80:
        return False
    if state == "blocking":
        return (kind == "issue" and f.get("safe_defer") is False
                and text(f.get("failure")) and text(f.get("must_not_merge_reason")))
    if state != "non-blocking":
        return False
    if kind == "nit":
        return (changed and focus != "skip-nits" and f["severity"] == "low"
                and text(f.get("authority")) and f.get("cheap") is True
                and f.get("formatter_caught") is False)
    return kind in {"issue", "suggestion"}


def citations_ok(checkout, body):
    if not text(body) or stream_secret_kind(body.encode()):
        return False
    with tempfile.TemporaryDirectory() as folder:
        artifact = Path(folder) / "draft.txt"
        artifact.write_text(body, encoding="utf-8")
        result = subprocess.run(
            [sys.executable, Path(__file__).with_name("citation-validator.py"), artifact,
             "--root", f"draft={folder}", "--repo-root", f"pr={checkout}", "--format", "json"],
            capture_output=True, timeout=60, check=False,
        )
    if result.returncode not in (0, 1, 2):
        raise EvidenceError("citation validation unavailable")
    return result.returncode == 0


def decide(record, render):
    if (not re.fullmatch(r"[\w.-]+/[\w.-]+", record["repo"], re.ASCII)
            or type(record["number"]) is not int or record["number"] <= 0
            or not all(text(record[name]) for name in ("viewer", "author"))
            or type(record["is_draft"]) is not bool or not isinstance(record["cannot_approve"], list)
            or record["focus"] not in {"all", "bugs", "skip-nits"} or not isinstance(record["findings"], list)):
        raise EvidenceError("invalid PR context")
    anchors = patch_lines(record)
    proven = resolve_observations(record)
    public = record.get("public", {})
    verified, pending, dropped = [], [], {}
    allowed, drafts, roots, seen = {}, [], set(), set()
    blocked = needs_answer = None
    for finding in record["findings"]:
        name = finding["id"]
        root = finding["root_cause"]
        if (not NAME.fullmatch(name) or name in seen or not text(root)
                or type(finding.get("refuted", False)) is not bool
                or type(finding["confidence"]) is not int or not 0 <= finding["confidence"] <= 100):
            raise EvidenceError("invalid or repeated finding")
        seen.add(name)
        if finding.get("refuted") is True or finding["confidence"] < 50:
            dropped[name] = "refuted" if finding.get("refuted") else "low confidence"
            continue
        if root in roots:
            dropped[name] = "duplicate"
            continue
        gap = evidence_gap(finding, proven)
        anchor = locate(finding, anchors)
        if gap:
            pending.append({"id": name, "reason": gap, "next": "Trace the missing premise at HEAD or capture a focused run."})
            continue
        if not anchor:
            pending.append({"id": name, "reason": "outside diff", "next": "Find an alternate hunk on the correct side."})
            continue
        changed = anchors.get((anchor["path"], anchor["line"], anchor["side"]), False)
        if not publishable(finding, record["focus"], changed):
            dropped[name] = "publication rules"
            if finding["disposition"] in {"needs-answer", "blocking"}:
                needs_answer = name
            continue
        inline = public.get(name, {}).get("inline")
        if inline is not None and not citations_ok(record["checkout"], inline):
            pending.append({"id": name, "reason": "unsafe or unresolved citation", "next": "Remove sensitive details and check each reference."})
            continue
        roots.add(root)
        verified.append(name)
        allowed[name] = anchor
        if inline is not None:
            drafts.append({**anchor, "body": inline})
        if finding["disposition"] == "blocking":
            blocked = name
        elif finding["disposition"] == "needs-answer":
            needs_answer = name

    own = record["viewer"].casefold() == record["author"].casefold()
    if own:
        eligible = ["COMMENT"] if allowed else []
    elif blocked:
        eligible = ["REQUEST_CHANGES"]
    elif needs_answer or pending or record["is_draft"] or record["cannot_approve"]:
        eligible = ["COMMENT"]
    else:
        eligible = ["APPROVE", "COMMENT"]
    decision = {"verified": verified, "pending": pending, "dropped": dropped, "draft_ids": list(allowed),
                    "drafts": drafts, "eligible": eligible, "recommended": eligible[0] if eligible else None}
    if not render:
        return decision, None
    if not eligible:
        raise EvidenceError("self review without drafts is chat only")
    event = record.get("event", eligible[0])
    if event not in eligible or len(drafts) != len(allowed):
        raise EvidenceError("ineligible state or missing draft")
    decisive = blocked or needs_answer
    if not decisive and not (pending or record["is_draft"] or record["cannot_approve"]):
        decisive = next(iter(allowed), None)
    if decisive in allowed:
        body = public[decisive].get("summary")
    else:
        assessment = record.get("assessment", {})
        refs = assessment.get("sources")
        if not (assessment.get("event") == event and isinstance(refs, list)
                and refs and all(item in proven for item in refs)):
            raise EvidenceError("missing independent review summary evidence")
        body = assessment.get("summary")
    if (not text(body) or re.search(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", body) or re.search(r"[.!?]\s+\S", body)
            or not citations_ok(record["checkout"], body)):
        raise EvidenceError("invalid public summary or citation")
    return decision, {"event": event, "body": body, "comments": drafts, "commit_id": record["head"]}


def evaluate(path, render=True):
    try:
        raw = path.read_bytes()
        record = json.loads(raw)
        decision, payload = decide(record, render)
        binding = {key: record[key] for key in ("repo", "number", "base", "head", "viewer", "author", "is_draft")}
        binding.update(evidence_sha256=sha256_bytes(raw), draft_ids=decision["draft_ids"])
        return decision, payload, binding
    except (KeyError, TypeError, OSError, AttributeError, ValueError, subprocess.SubprocessError) as exc:
        if isinstance(exc, EvidenceError):
            raise
        raise EvidenceError("invalid review evidence, checkout or head") from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("record", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    try:
        decision, payload, _ = evaluate(args.record, render=args.output is not None)
        if args.output:
            atomic_write(args.output, canonical_bytes(payload, trailing_newline=True), mode=0o600)
        print(json.dumps(decision))
    except EvidenceError as exc:
        parser.error(str(exc))
    except OSError:
        parser.error("cannot write review payload")


if __name__ == "__main__":
    utf8_stdio()
    main()
