# Validation Playbooks

Per change type procedures for `/nase:validate`. Read only the sections that match a claim.

## Contents

- bugfix
- feature
- perf
- refactor
- dependency
- config
- migration
- build

## Runtime identity and side effects

When a worktree, cached install, linked package or global binary could shadow the target, record what the tested process actually loaded on base and head. Use the resolved runtime path and a build marker or artifact identity when the path alone is ambiguous. A green run against another build leaves the target unverified. Skip the extra probe when the run already identifies the loaded artifact.

For a design promise of no write, job or notification, observe the corresponding store, queue or receipt in a disposable run without external effects. If it cannot be observed, leave the claim unverified.

## bugfix

1. Reproduce on base through the path the reporter used. For a shipped package, install the released versions and find the first bad one, which also tells who is affected.
2. Check the base failure is the reported symptom. An import, syntax or setup error also looks like "fail".
3. Run the same steps on head. For a packaged product, build the artifact, install it in a clean project and run there, because a source-tree run can hide a packaging fault.
4. Put the PR's regression test on base sources. It must fail with the described cause.
5. Check the cause, not only the symptom: trigger the same mechanism through another entry point or a variant input. A test that guards a bug class gets a planted instance of that class.
6. Intermittent bug: run both sides the same number of times and report both rates. Choose the count before running. For suspected order dependence, compare the isolated and reordered runs on fresh disposable fixtures. Never reset the user’s checkout or shared state.

## feature

1. Turn the stated behavior into concrete input and expected output pairs before running.
2. Show base does not do it (rejected, missing or old behavior), so head is what provides it.
3. Run the happy path end to end through the real entry point, then the error paths: bad input, missing permission, dependency down, repeated call.
4. Feature flag or config gate: run with it off (head must behave like base) and on.
5. UI: drive it in a browser and capture what rendered. Check the console and network for errors.

## perf

1. Write down the metric, workload, run count and warm or cold cache before measuring. Match the claim's workload.
2. Run base against base first. That spread is the noise floor.
3. At least 10 runs per side, 20 when the gap is small. Alternate base and head so drift hits both. `hyperfine` or the language's benchmark tool (`benchstat` for Go) beats a hand-written timer. Use them only when installed.
4. Report median, spread, n and machine. A difference inside the noise floor is "no measurable difference". Do not add runs until it looks significant.
5. Check what the speed was bought with: output equality, memory, CPU, cache staleness, cold start.
6. A local result does not prove a production gain. Say which production signal would.

## refactor

The claim is "behavior is unchanged", so look for a difference.

1. Feed the same inputs to base and head and compare outputs, exit codes, errors and side effects (files written, requests sent, log lines something parses).
2. Use real recorded inputs or fixtures, plus boundary inputs. Do not run twice against anything with real side effects.
3. Diff the public surface. A removed or renamed export breaks consumers the repo cannot see.
4. Passing existing tests is necessary and weak where changed lines are uncovered. Name those lines, or plant a fault in one and see whether any test notices.

## dependency

1. Diff the resolved lock file, not only the manifest. List transitive changes.
2. Read release notes across the whole version range and match each breaking item against this repo's call sites.
3. New or changed install scripts: read them before installing.
4. Build, test, then run the paths that use the dependency for real. Mocked tests cannot see an upstream behavior change.
5. A security bump: show the vulnerable version is gone from the resolved tree, including nested copies.

## config

1. Print the effective value the running process loads on base and head. A file edit that an override or environment shadows changes nothing.
2. Show one behavior that differs between the old and new value.
3. Try the value absent and malformed. Note whether it fails closed.
4. List every environment or ring that reads it, and which you did not check.

## migration

1. Seed data in the old shape, including nulls, duplicates and large rows, then migrate. An empty database proves little.
2. Check row counts, constraints, backfilled values and the application's queries.
3. Run base code against the new schema, since old and new run together during a rollout.
4. Run the rollback, or report that none exists. Run it twice if reruns are possible.
5. For supported upgrades, compare a disposable copy of the old fixture with a clean install. Without the fixture, mark the upgrade unverified.
6. Local or disposable database only.

## build

CI, pipeline, packaging and tooling changes.

1. Run the changed step's commands locally on both sides.
2. A new guard: make it fail on purpose, then pass.
3. A removed step: say what it used to catch and what catches it now.
4. Read the CI run for the head SHA and confirm the new step executed. A skipped step also shows green.
