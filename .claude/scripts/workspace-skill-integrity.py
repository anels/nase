#!/usr/bin/env python3
"""Verify ignored workspace skill sources against generated command wrappers."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from frontmatter_scalar import frontmatter_entry
from nase_fs import atomic_write
from nase_script import utf8_stdio
from nase_skill_meta import IMPORTED_MARKER_KEY, PRIVILEGED_KEYS

MANIFEST_VERSION = 1
MARKER = "<!-- NASE-GENERATED-WORKSPACE-SKILL"


def digest(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def manifest_path(root: Path) -> Path:
    return root / "workspace" / "skills" / ".nase-manifest.json"


def source_files(root: Path) -> dict[str, Path]:
    directory = root / "workspace" / "skills"
    return {
        path.stem: path for path in sorted(directory.glob("*.md")) if path.is_file()
    }


RUNTIME_METADATA = (
    "argument-hint",
    "when_to_use",
    "model",
    "effort",
    "context",
    "agent",
    "allowed-tools",
    "disallowed-tools",
    "disable-model-invocation",
)


def mirror_errors(root: Path, sources: dict[str, Path]) -> list[str]:
    """Return source-to-generated-wrapper parity and legacy-mirror errors."""
    errors: list[str] = []
    for name, source_path in sources.items():
        source = source_path.read_text(encoding="utf-8")
        wrapper = root / ".claude" / "commands" / "nase" / "workspace" / f"{name}.md"
        if not wrapper.is_file():
            errors.append(f"{name}: generated wrapper is missing")
        else:
            wrapper_text = wrapper.read_text(encoding="utf-8")
            if f"Read `workspace/skills/{name}.md`" not in wrapper_text:
                errors.append(f"{name}: wrapper points at the wrong source")
            imported = frontmatter_entry(source, IMPORTED_MARKER_KEY) is not None
            for key in RUNTIME_METADATA:
                if imported and key in PRIVILEGED_KEYS:
                    if frontmatter_entry(wrapper_text, key) is not None:
                        errors.append(
                            f"{name}: wrapper forwards {key} from an imported skill"
                        )
                    continue
                block = frontmatter_entry(source, key)
                if block and block not in wrapper_text:
                    errors.append(f"{name}: wrapper {key} metadata differs")

    for native in sorted(
        (root / ".claude" / "skills").glob("nase-workspace-*/SKILL.md")
    ):
        native_text = native.read_text(encoding="utf-8")
        if MARKER in native_text:
            errors.append(f"{native}: obsolete generated native mirror remains")
    return errors


def write_manifest(root: Path) -> dict[str, object]:
    source_paths = source_files(root)
    errors = mirror_errors(root, source_paths)
    if errors:
        raise ValueError(
            "refusing to refresh the manifest while generated mirrors drift: "
            + "; ".join(errors)
        )
    sources = {
        name: digest(path.read_text(encoding="utf-8"))
        for name, path in source_paths.items()
    }
    payload = {"version": MANIFEST_VERSION, "sources": sources}
    path = manifest_path(root)
    atomic_write(
        path, (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
    )
    os.chmod(path, 0o600)
    return payload


def load_manifest(root: Path) -> dict[str, object]:
    path = manifest_path(root)
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise ValueError(
            "local skill manifest is missing; run write-manifest after reviewing local sources"
        ) from exc
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"local skill manifest is invalid: {exc}") from exc
    if (
        not isinstance(payload, dict)
        or payload.get("version") != MANIFEST_VERSION
        or not isinstance(payload.get("sources"), dict)
        or any(
            not isinstance(value, str) or not re.fullmatch("[0-9a-f]{64}", value)
            for value in payload["sources"].values()
        )
    ):
        raise ValueError("local skill manifest schema is invalid")
    return payload


def changed(root: Path) -> dict[str, list[str]]:
    previous = load_manifest(root)["sources"]
    current = source_files(root)
    added = current.keys() - previous.keys()
    removed = previous.keys() - current.keys()
    modified = {
        name for name in current.keys() & previous.keys()
        if digest(current[name].read_text(encoding="utf-8")) != previous[name]
    }
    return {
        "added": sorted(added),
        "removed": sorted(removed),
        "modified": sorted(modified),
        "changed": sorted(added | removed | modified),
    }


def check(root: Path) -> dict[str, object]:
    errors: list[str] = []
    try:
        manifest = load_manifest(root)
        manifest_sources = manifest["sources"]
    except ValueError as exc:
        return {"ok": False, "errors": [str(exc)]}

    sources = source_files(root)
    if set(manifest_sources) != set(sources):
        errors.append("manifest source set differs from local workspace skills")

    for name, source_path in sources.items():
        source = source_path.read_text(encoding="utf-8")
        if manifest_sources.get(name) != digest(source):
            errors.append(f"{name}: manifest hash differs from source")

    errors.extend(mirror_errors(root, sources))

    return {"ok": not errors, "errors": errors}


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root", type=Path, default=Path(__file__).resolve().parents[2]
    )
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser(
        "write-manifest", help="refresh the ignored local source hashes"
    )
    commands.add_parser(
        "check", help="verify source, wrapper, and legacy-mirror cleanup"
    )
    commands.add_parser("changed", help="list local additions, changes and removals")
    return parser


def main() -> int:
    args = build_parser().parse_args()
    root = args.root.resolve()
    if args.command in {"changed", "write-manifest"}:
        try:
            result = changed(root) if args.command == "changed" else write_manifest(root)
        except (OSError, ValueError) as exc:
            print(json.dumps({"ok": False, "errors": [str(exc)]}, indent=2))
            return 1
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    result = check(root)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
