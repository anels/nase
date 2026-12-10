#!/usr/bin/env python3
"""Render the shared workspace conventions into each repo's rules file.

nase, naem, nafa, and napa share three conventions (session start, compact,
KB loading) that drift when each repo carries its own copy. The template is
the single source; this script renders it between GENERATED-SECTION markers
so a diff shows drift and regeneration is idempotent. Persona rules stay in
each repo's own manual and are never generated.

Usage:
  gen-shared-conventions.py            regenerate all targets (self + ../naem ../nafa ../napa)
  gen-shared-conventions.py --check    fail with exit 1 when a target drifts, write nothing
  gen-shared-conventions.py PATH...    regenerate only the named repo roots
"""
import argparse
import pathlib
import sys

TEMPLATE_VERSION = 1
TARGETS = ("nase", "naem", "nafa", "napa")
OPEN_MARK = "<!-- GENERATED-SECTION: shared-conventions v{version} -- source: nase templates/shared-conventions.md; regenerate, never hand-edit -->"
CLOSE_MARK = "<!-- /GENERATED-SECTION: shared-conventions -->"


def render(template_text: str) -> str:
    return f"{OPEN_MARK.format(version=TEMPLATE_VERSION)}\n{template_text.strip()}\n{CLOSE_MARK}\n"


def target_roots(script_root: pathlib.Path, given: list[str]) -> list[pathlib.Path]:
    if given:
        return [pathlib.Path(p).resolve() for p in given]
    self_root = script_root.parents[0]
    siblings = [self_root.parent / name for name in TARGETS if name != self_root.name]
    return [self_root, *siblings]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("roots", nargs="*", help="repo roots to regenerate (default: all four family repos)")
    parser.add_argument("--check", action="store_true", help="report drift with exit 1 instead of writing")
    args = parser.parse_args()

    script_root = pathlib.Path(__file__).resolve().parent
    template_path = script_root.parent / "templates" / "shared-conventions.md"
    rendered = render(template_path.read_text())

    drift = []
    for root in target_roots(script_root, args.roots):
        if not (root / ".git").exists():
            print(f"SKIP {root} (not a repo checkout)")
            continue
        out = root / ".claude" / "rules" / "shared-conventions.md"
        current = out.read_text() if out.exists() else None
        if current == rendered:
            print(f"OK {out}")
            continue
        drift.append(str(out))
        if args.check:
            print(f"DRIFT {out}")
            continue
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(rendered)
        print(f"WROTE {out}")
    return 1 if args.check and drift else 0


if __name__ == "__main__":
    sys.exit(main())
