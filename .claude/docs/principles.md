# Engineering principles

The invariants every change in this repository has to satisfy. The sibling
workspaces share these ideas on purpose, but each workspace owns its own copy
of this file. Nothing here creates a dependency on another repository.

## Fail closed

Guards and hooks refuse rather than allow when they cannot prove a path is
safe. A missing file, an unreadable config, or an unexpected error blocks the
action instead of skipping the check.

## Runtime is stdlib-only

Hooks and scripts run on the system Python with no third-party imports.
Third-party tools enter only through an explicit `uv run --with` in a command
that declares them.

## Bash is glue

Shell files set environment, forward stdin/stdout, and call Python. Any logic
lives in a `.py` module. New bash-embedded Python heredocs are not accepted;
when touching a shell file, extract its heredocs into real modules.

## Tests carry their weight

Test volume roughly matches product volume, and every new behavior ships with
a test that fails without it. The full suite must pass before a commit and
again before a PR.

## Reuse means re-implement

When a mechanism proven in a sibling workspace is needed here, re-implement it
in this repository's own style. Never copy files across workspaces, and never
add imports, symlinks, submodules, or sync gates between them.

## Cross-repo experience travels as issues

Ideas move through issue descriptions ("re-implement X following <workspace>'s
<file>"), never as code. Every mechanism must read as this repository's own
decision, with a self-contained git history.
