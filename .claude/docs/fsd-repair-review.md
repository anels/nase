# FSD Repair Review

Load this only after the first review of `.claude/docs/fsd-candidate-review.md` returns `AUTOFIX`. One fresh reviewer checks the repair, once. A tree is a git object that names the exact content of all files. The reviewed tree is `candidate_tree_oid` in that `AUTOFIX` decision.

## Flow

1. Apply every finding, missing requirement, and scope repair.
2. Run Phase 6.1 steps 1 to 5 again with the normal `$BASE`. Then write the command evidence JSON of step 6 for the repaired tree. A fix that these gates need uses the remaining shared five-iteration budget. If the budget is used up and a gate still fails, stop and ask the user (`.claude/docs/build-test-loop.md`, step 3). Never commit failing code.
3. Run the `--candidate-tree-only` call below. It gives `repair_path_count` and detects an empty repair.
4. Run `repair-inventory`. The script writes the inventory and the task text, so do not write or edit them.
5. Build the repair bundle with `--base-tree`.
6. Spawn a fresh `nase-verifier` with the prompt from `.claude/docs/review-mode-verify.md` and four inputs: the repair contract, the artifact identity, the repair bundle, and the repair inventory. The inventory is the only text from the first review that the reviewer gets.
7. Run `precheck` as in `.claude/docs/fsd-candidate-review.md` -> Operator preflight, with the repair inventory, bundle, bundle hash and result, and the reviewed tree as `--expected-base-oid`. Each failure asks the reviewer again, at most 3 times.
8. Run `reduce --repair` and follow the result table. The repair pass starts at `qa_round=1`.

## Files and commands

The files are under `{nase_workspace}/workspace/tmp/`:

| File | Name |
|---|---|
| State | the state file of the first review |
| Contract | `fsd-review-contract-repair.json` |
| Inventory, task text | `fsd-qa-{branch_slug}-repair-inventory.json`, `fsd-qa-{branch_slug}-repair-task.md` |
| Bundle | `fsd-qa-{branch_slug}-repair-r{qa_round}.md` |
| Identity, result, decision | the bundle name without `.md`, plus `-identity.json`, `-result.json`, `-decision.json` |

`{inventory_json}` and `{result_json}` are the inventory and the result of the first review. `{command_evidence_json}` is the evidence file from step 2. `{repair_bundle_sha256}` is `bundle_sha256` in the repair identity file.

```bash
python3 .claude/scripts/verify-bundle.py --repo "{worktree_or_repo}" \
  --base-tree "{reviewed_candidate_tree_oid}" --candidate-tree-only
python3 .claude/scripts/fsd-review-gate.py repair-inventory --state "{state}" \
  --inventory "{inventory_json}" --result "{result_json}" \
  --output-inventory "{repair_inventory}" --output-task "{repair_task}"
python3 .claude/scripts/verify-bundle.py --repo "{worktree_or_repo}" \
  --base-tree "{reviewed_candidate_tree_oid}" --task "$(cat "{repair_task}")" \
  --inventory-file "{repair_inventory}" --evidence-file "{command_evidence_json}" \
  --max-files "{repair_path_count}" \
  --reviewer-identity-output "{repair_identity}" --output "{repair_bundle}"
python3 .claude/scripts/fsd-review-gate.py contract --kind combined --repair > "{repair_contract}"
# spawn nase-verifier, save its JSON as {repair_result}, run precheck, then:
python3 .claude/scripts/fsd-review-gate.py reduce --kind combined --repair --round "{qa_round}" \
  --repo "{worktree_or_repo}" --inventory "{repair_inventory}" --bundle "{repair_bundle}" \
  --expected-bundle-sha256 "{repair_bundle_sha256}" \
  --expected-base-oid "{reviewed_candidate_tree_oid}" \
  --result "{repair_result}" --state "{state}" > "{repair_decision}"
```

`repair_path_count` is `changed_path_count` from the `--candidate-tree-only` call. Do not use the count from Phase 6.1 step 2, because it is measured from `$BASE`. When the first bundle needed `--secret-scan-allowlist`, pass the same file to both `verify-bundle.py` calls.

## Result

| Repair review returns | fsd does | `disclose_unreviewed_repair` | PR |
|---|---|---|---|
| `PROCEED` | Set `approved_candidate_tree_oid` to the repaired tree and continue to Phase 7 | false | May leave draft, if all other gates pass |
| `AUTOFIX` | Apply the new findings, run Phase 6.1 steps 1 to 5, refreeze, continue to Phase 7. No third review | true. Name only the files of this second repair | Stays draft |
| `NEEDS_HUMAN` | Stop for the blocker the reducer named | true | None |
| `CONTEXT` | Rebuild the repair bundle once with `--context-request-file "{repair_decision}"` added, and use round 2 | - | - |
| `INVALID` | Ask the reviewer again once, same round | - | - |
| `STALE` | The code moved during the review. Restart Phase 6 with a new state file and a full review | - | - |
| No usable result | Go on to Phase 7 with the repaired tree. Report `repair review: not usable ({reason})` | true. Name the files of the first repair | Stays draft |

An `INVALID` whose reason names `--expected-base-oid` or `--inventory` is an operator error. Fix the call. It wrote no state and used no retry.

"No usable result" means one of these:

- The `precheck` cap of 3 is used up.
- A second `INVALID`.
- A second `CONTEXT` (`blocked-evidence`).
- The reviewer returns nothing twice.
- The repair bundle cannot be built. This includes a failed `repair-inventory`, a stopped secret scan, and a reviewed tree that git no longer has.
- The repair is still empty after one more try.

No usable result does not stop the run. It never sets `review_outcome = not-run`.

Empty repair: `verify-bundle.py --base-tree` exits with `the repair changed nothing` when the repaired tree equals the reviewed tree. Go back to flow step 1 once and apply the findings. If the tree is still the same, use the "No usable result" row with the reason `repair changed nothing`, and list the findings in place of the files.

Files to name in the report:

- First repair: `git diff --name-only {reviewed_tree} {repaired_tree}`
- Second repair: `git diff --name-only {repaired_tree} {final_tree}`
