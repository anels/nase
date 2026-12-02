#!/usr/bin/env python3
"""Deterministic review coverage ledger, agent tier, and language rule packs.

Subcommands:
  plan  --context FILE [--rule-packs FILE] [--out FILE]
        Read the JSON from `pr-github-helper.py review-context` and emit a ledger: every
        changed file with its class, rule pack, and bundle, plus the review tier and the text
        of each rule pack the change needs.
  mark  LEDGER --status reviewed|skipped [--reason TEXT] (--path P ... | --bundle B ...)
        Record that files were reviewed, or skipped with a reason.
  check LEDGER [--context FILE]
        Exit 1 when any file is still pending, a skip has no reason, or a changed file in
        the context is missing from the ledger. Print each problem. This is the gate that
        stops a review from reporting full coverage after it read half the files.

The ledger is a file the main thread owns. A spawned agent reports which paths it covered
and the main thread calls `mark`, so a failed agent leaves its files `pending`.

Exit 0 ok. Exit 1 on a failed check or an I/O or parse error. Exit 2 on usage.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tempfile
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_script import utf8_stdio

DEFAULT_PACKS_DOC = (
    Path(__file__).resolve().parents[1] / "docs" / "review-rule-packs.md"
)

GENERATED_RE = re.compile(
    r"(?i)\.g\.cs$|\.designer\.|\.generated\.|(^|/)generated/|\.min\.(js|css)$|(^|/)dist/"
    r"|package-lock\.json$|yarn\.lock$|pnpm-lock\.yaml$|\.lock$|\.snap$"
)
TEST_RE = re.compile(
    r"(^|/)(tests?|__tests__|specs?)(/|$)|\.(test|spec)\.[jt]sx?$|Tests?\.cs$|_test\.(py|go)$"
    r"|(^|/)test_[^/]+\.py$"
)
DOCS_RE = re.compile(r"(?i)\.(md|txt|rst)$")
I18N_RE = re.compile(
    r"(?i)(^|/)(locales?|i18n|l10n)(/|$)|\.resx$|\.properties$|(^|/)messages[_.]"
)
CONFIG_RE = re.compile(r"(?i)\.(json|ya?ml|toml|xml|csproj|props|config|ini|env)$")
SENSITIVE_RE = re.compile(
    r"(?i)auth|token|secret|credential|permission|rbac|tenant|crypto|password|oauth|iam"
    r"|(^|/)\.github/workflows/|\.tf$|migrations?(/|\.)"
)
COMMON_STEMS = frozenset(
    {
        "index",
        "main",
        "utils",
        "util",
        "types",
        "constants",
        "program",
        "startup",
        "readme",
        "config",
        "setup",
        "app",
        "init",
        "__init__",
        "mod",
        "lib",
    }
)

PACK_BY_EXT = {
    ".cs": "csharp",
    ".ts": "typescript",
    ".tsx": "typescript",
    ".js": "typescript",
    ".jsx": "typescript",
    ".mjs": "typescript",
    ".py": "python",
    ".sql": "sql",
}
WORKFLOW_RE = re.compile(r"(^|/)\.github/workflows/[^/]+\.ya?ml$")

SMALL_LINES, SMALL_FILES = 200, 5
MEDIUM_LINES, MEDIUM_FILES = 800, 15
PER_BUNDLE_FILES = 8
STATUSES = ("reviewed", "skipped")


def classify(path: str) -> str:
    if GENERATED_RE.search(path):
        return "generated"
    if TEST_RE.search(path):
        return "test"
    if DOCS_RE.search(path):
        return "docs"
    if I18N_RE.search(path):
        return "i18n"
    if CONFIG_RE.search(path):
        return "config"
    return "core"


def pack_for(path: str) -> str | None:
    if WORKFLOW_RE.search(path):
        return "workflows"
    return PACK_BY_EXT.get(Path(path).suffix.lower())


def bundle_key(path: str) -> str:
    p = Path(path)
    stem = p.name.rsplit(".", 1)[0] if "." in p.name else p.name
    stem = re.sub(r"(?i)\.(test|spec)$", "", stem)
    stem = re.sub(r"(?i)^test_", "", stem)
    stem = re.sub(r"(?i)tests?$", "", stem) or stem
    if re.match(r"^I[A-Z]\w+", stem):
        stem = stem[1:]
    stem = re.sub(
        r"(?i)[_.-](en|zh|ja|ko|de|fr|es|pt|ru|it|cn|tw)([_.-]\w+)?$", "", stem
    )
    if stem.lower() in COMMON_STEMS:
        return f"{p.parent.as_posix()}/{stem}"
    return stem


def choose_tier(total_lines: int, files: list[str]) -> dict[str, Any]:
    sensitive = [f for f in files if SENSITIVE_RE.search(f)]
    count = len(files)
    if total_lines <= SMALL_LINES and count <= SMALL_FILES and not sensitive:
        name, passes = "small", 2
    elif total_lines <= MEDIUM_LINES and count <= MEDIUM_FILES:
        name, passes = "medium", 3 if not sensitive else 4
    else:
        name, passes = "large", 4
    return {
        "name": name,
        "bug_passes": passes,
        "per_bundle": count > PER_BUNDLE_FILES,
        "sensitive_paths": sensitive[:10],
        "reason": f"{total_lines} lines, {count} files, {len(sensitive)} sensitive",
    }


def load_packs(doc: Path, wanted: set[str]) -> dict[str, str]:
    if not wanted or not doc.is_file():
        return {}
    text = doc.read_text(encoding="utf-8")
    packs: dict[str, str] = {}
    for match in re.finditer(r"(?ms)^## ([a-z0-9_-]+)\s*\n(.*?)(?=^## |\Z)", text):
        if match.group(1) in wanted:
            packs[match.group(1)] = match.group(2).strip()
    return packs


def read_json(path: str) -> Any:
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"cannot read {path}: {exc}") from exc


def read_context(path: str) -> dict[str, Any]:
    data = read_json(path)
    if not isinstance(data, dict):
        raise SystemExit(f"unexpected context shape in {path}: expected a JSON object")
    return data


def write_json(path: str | None, payload: dict[str, Any]) -> None:
    text = json.dumps(payload, indent=2, ensure_ascii=False) + "\n"
    if not path:
        sys.stdout.write(text)
        return
    target = Path(path)
    fd, tmp = tempfile.mkstemp(dir=target.parent, prefix=".ledger-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(tmp, target)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def cmd_plan(args: argparse.Namespace) -> int:
    context = read_context(args.context)
    files: list[str] = list(context.get("changedFiles") or [])
    omitted = int(context.get("changedFilesOmitted") or 0)
    total = int((context.get("sizeGate") or {}).get("total_lines") or 0)
    entries = []
    for path in files:
        cls = classify(path)
        entry: dict[str, Any] = {
            "path": path,
            "class": cls,
            "pack": pack_for(path),
            "bundle": bundle_key(path),
            "status": "pending",
        }
        if cls == "generated":
            entry["status"], entry["reason"] = "skipped", "generated or lock file"
        entries.append(entry)
    bundles: dict[str, list[str]] = {}
    for entry in entries:
        bundles.setdefault(entry["bundle"], []).append(entry["path"])
    wanted = {e["pack"] for e in entries if e["pack"] and e["status"] == "pending"}
    ledger = {
        "tier": choose_tier(total, files),
        "files": entries,
        "bundles": [{"id": k, "files": v} for k, v in sorted(bundles.items())],
        "packs": load_packs(Path(args.rule_packs), wanted),
        "omitted": omitted,
    }
    if omitted:
        ledger["warning"] = (
            f"{omitted} changed files are not listed. Fetch the paginated file list and rerun "
            "plan before claiming full coverage."
        )
    write_json(args.out, ledger)
    return 0


def cmd_mark(args: argparse.Namespace) -> int:
    ledger = read_json(args.ledger)
    paths = set(args.path or [])
    bundles = set(args.bundle or [])
    if not paths and not bundles:
        print("mark needs --path or --bundle", file=sys.stderr)
        return 2
    if args.status == "skipped" and not (args.reason or "").strip():
        print("a skipped file needs --reason", file=sys.stderr)
        return 2
    touched = 0
    for entry in ledger["files"]:
        if entry["path"] in paths or entry["bundle"] in bundles:
            entry["status"] = args.status
            if args.reason:
                entry["reason"] = args.reason
            touched += 1
    if not touched:
        print("no ledger entry matched", file=sys.stderr)
        return 1
    write_json(args.ledger, ledger)
    print(f"marked {touched} file(s) {args.status}")
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    ledger = read_json(args.ledger)
    problems: list[str] = []
    listed = {e["path"] for e in ledger["files"]}
    for entry in ledger["files"]:
        if entry["status"] == "pending":
            problems.append(f"pending: {entry['path']}")
        elif (
            entry["status"] == "skipped" and not str(entry.get("reason") or "").strip()
        ):
            problems.append(f"skipped without a reason: {entry['path']}")
        elif entry["status"] not in STATUSES:
            problems.append(f"unknown status {entry['status']!r}: {entry['path']}")
    if args.context:
        context = read_context(args.context)
        problems.extend(
            f"missing from ledger: {path}"
            for path in context.get("changedFiles") or []
            if path not in listed
        )
    if ledger.get("omitted"):
        problems.append(f"{ledger['omitted']} changed files were never listed")
    if problems:
        print("\n".join(problems), file=sys.stderr)
        print(f"coverage FAILED: {len(problems)} problem(s)", file=sys.stderr)
        return 1
    print(f"coverage OK: {len(ledger['files'])} file(s)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)

    plan = sub.add_parser("plan", help="build the ledger from review-context JSON")
    plan.add_argument("--context", required=True)
    plan.add_argument("--rule-packs", default=str(DEFAULT_PACKS_DOC))
    plan.add_argument("--out")
    plan.set_defaults(func=cmd_plan)

    mark = sub.add_parser("mark", help="record reviewed or skipped files")
    mark.add_argument("ledger")
    mark.add_argument("--status", required=True, choices=STATUSES)
    mark.add_argument("--reason")
    mark.add_argument("--path", action="append")
    mark.add_argument("--bundle", action="append")
    mark.set_defaults(func=cmd_mark)

    check = sub.add_parser(
        "check", help="fail unless every file is reviewed or skipped"
    )
    check.add_argument("ledger")
    check.add_argument("--context")
    check.set_defaults(func=cmd_check)

    args = parser.parse_args()
    try:
        return args.func(args)
    except SystemExit as exc:
        if isinstance(exc.code, str):
            print(exc.code, file=sys.stderr)
            return 1
        raise


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
