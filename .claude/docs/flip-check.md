# Flip check

Loaded by `.claude/docs/fsd-implementation-loop.md` at Phase 4 and Phase 6.1.

**Allowed-path assertion.** For each guard, condition, filter or validator the change adds or edits, write at least one test that asserts the effect of the allowed path (the item is processed, the value is returned, the call is made). A refusal-only suite passes when the code does nothing.

**Flip check (hard gate).** Every test file the change adds or modifies must fail with the product files at base and pass on the working tree. Every run leaves one log line. This also applies outside TDD mode.

```bash
python3 .claude/scripts/flip-check.py run --repo {work_root} --base {base_oid} \
  --test {test_file} [--keep {helper_or_fixture} ...] \
  [--pre-cmd '["npm","run","build"]'] \
  --log workspace/stats/verification-flip.jsonl -- {narrowest command that runs those tests}
```

- `{base_oid}` is the merge-base of the work branch and its base branch. Run it from the workspace root; test paths are relative to the repository root.
- Run it once per test file, with a command that runs only that file. In a shared run, one failing file marks all of them as flipped.
- The base run executes product code with the change's guard removed. A test that could then perform a real external action (send, write, delete or deploy outside the temp copy) is `not-runnable`; skip it and log why.
- Both sides run in temp copies without `.git`. A test that needs Git, or an editable install that points back at the real tree, is `not-runnable`. On Windows, a child that outlives the command is not killed and can hold its copy; the script then prints the folder to delete.
- The default timeout is 900 s per command; give the call a longer timeout or run it in the background.
- Take the test command from `design_validation`, else the KB verification recipe. It runs without a shell; use `bash -c 'cd dir && ...'` when the command needs a subfolder.
- Pass every changed file under a test or fixture folder as `--test` or `--keep`. Anything else is reverted to base.
- Pass `--pre-cmd` when tests run against built output, so the base copy does not reuse head build output.
- Exit 1: fix or replace the test until it flips. A base failure caused only by an import or compile error of a symbol the change adds counts only when the head run asserts on that symbol; say so in the progress notes.
- Exit 2 or a change with nothing to flip: log why with `flip-check.py skip --repo {work_root} --reason "{reason}" --log workspace/stats/verification-flip.jsonl`. Reasons: `docs-only`, `config-only`, `refactor-no-behavior-change`, `prospective-assertion` (the Phase 4 mutation rule still applies), or `not-runnable: {why}`.
- When a test written after the implementation fails on it and you then fix the code, run `flip-check.py confirm --repo {work_root} --before {oid before the fix} --after {oid after} --test {test_file} [--keep {helper_or_fixture} ...] --log workspace/stats/verification-flip.jsonl -- {command}` and report the catch in Phase 10. To get each OID, `git add` the new files by name, then commit or run `git stash create`. A stash leaves out untracked files, and a file missing at the first OID reads as a false catch.
- List the platforms the repository declares but this run did not exercise as Unconfirmed for Phase 8.5 (`.claude/commands/nase/validate.md`, claim rules).
