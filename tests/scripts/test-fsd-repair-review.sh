#!/usr/bin/env bash

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)

python3 - "$ROOT" <<'PY'
from __future__ import annotations

import functools
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from collections.abc import Callable
from pathlib import Path


ROOT = Path(sys.argv[1])
sys.argv[:] = [sys.argv[0]]
BUNDLE = ROOT / ".claude/scripts/verify-bundle.py"
GATE = ROOT / ".claude/scripts/fsd-review-gate.py"
AXES = (
    "correctness",
    "test_quality",
    "verification_evidence",
    "security_privacy",
    "reliability_data",
    "compatibility_migration",
    "concurrency",
    "performance",
    "deployment_operability",
    "ui_accessibility",
)
LENSES = ("problem_fit", "simple_design", "architecture_boundaries", "comment_quality")


def run(*args: str, cwd: Path | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, cwd=cwd, check=check, encoding="utf-8", capture_output=True)


def bundle_cli(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return run(sys.executable, str(BUNDLE), "--repo", str(repo), *args, check=check)


# Process starts dominate the run time, so a shared starting point is built once and copied.
SNAPSHOTS = tempfile.TemporaryDirectory()
unittest.addModuleCleanup(SNAPSHOTS.cleanup)


@functools.cache
def template() -> tuple[Path, str, str]:
    """The worktree holds the reviewed change, uncommitted. Returns path, base commit, its tree."""
    root = Path(SNAPSHOTS.name) / "template"
    repo = root / "repo"
    repo.mkdir(parents=True)
    run("git", "init", "-q", "--template=", cwd=repo)
    run("git", "config", "user.email", "test@example.com", cwd=repo)
    run("git", "config", "user.name", "Test", cwd=repo)
    (repo / "app.py").write_text("def value():\n    return 1\n", encoding="utf-8")
    run("git", "add", "app.py", cwd=repo)
    run("git", "commit", "-q", "-m", "init", cwd=repo)
    base_oid = run("git", "rev-parse", "HEAD", cwd=repo).stdout.strip()

    (repo / "app.py").write_text("def value():\n    return 2\n", encoding="utf-8")
    (repo / "helper.py").write_text(
        "def added_before_review():\n    return 0\n", encoding="utf-8"
    )
    candidate = bundle_cli(repo, "--base", base_oid, "--candidate-tree-only").stdout
    return root, base_oid, json.loads(candidate)["candidate_tree_oid"]


class RepairFixture(unittest.TestCase):
    # Each test works on its own copy and makes its own repair on top of the reviewed tree.
    def setUp(self) -> None:
        source, self.base_oid, self.reviewed_tree_oid = template()
        self.adopt(source)

    def adopt(self, source: Path) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        shutil.copytree(source, self.tmp.name, dirs_exist_ok=True)
        self.repo = Path(self.tmp.name) / "repo"
        self.artifacts = Path(self.tmp.name) / "artifacts"
        self.artifacts.mkdir(exist_ok=True)
        self.bundle = self.artifacts / "bundle.md"

    def once(self, name: str, build: Callable[[], None]) -> None:
        saved = Path(SNAPSHOTS.name) / name
        if saved.exists():
            self.adopt(saved)
        else:
            build()
            shutil.copytree(self.tmp.name, saved)

    def repair(self) -> None:
        (self.repo / "app.py").write_text("def value():\n    return 3\n", encoding="utf-8")

    def build(self, *args: str) -> subprocess.CompletedProcess[str]:
        return bundle_cli(
            self.repo, *args, "--task", "repair value", "--output", str(self.bundle), check=False
        )

    def metadata(self) -> dict[str, object]:
        first = self.bundle.read_text(encoding="utf-8").splitlines()[0]
        return json.loads(first.removeprefix("<!-- fsd-artifact: ").removesuffix(" -->"))


class RepairBundleTests(RepairFixture):
    def test_diff_holds_only_the_repair(self) -> None:
        self.repair()
        result = self.build("--base-tree", self.reviewed_tree_oid)
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.bundle.read_text(encoding="utf-8")
        self.assertIn("-    return 2", text)
        self.assertIn("+    return 3", text)
        self.assertNotIn("added_before_review", text)
        metadata = self.metadata()
        self.assertEqual(metadata["base_oid"], self.reviewed_tree_oid)
        self.assertEqual(metadata["current_base_oid"], self.reviewed_tree_oid)
        self.assertEqual(metadata["changed_path_count"], 1)

    def assert_refused(self, result: subprocess.CompletedProcess[str], message: str) -> None:
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.bundle.exists())

    def test_commit_as_base_tree_is_refused(self) -> None:
        self.repair()
        self.assert_refused(
            self.build("--base-tree", self.base_oid),
            "--base-tree must name a tree in the repository",
        )

    def test_empty_repair_is_refused(self) -> None:
        self.assert_refused(
            self.build("--base-tree", self.reviewed_tree_oid), "the repair changed nothing"
        )

    def test_exactly_one_base_is_required(self) -> None:
        self.repair()
        self.assert_refused(
            self.build("--base", self.base_oid, "--base-tree", self.reviewed_tree_oid),
            "not allowed with argument",
        )
        self.assert_refused(
            self.build(), "one of the arguments --base --base-tree is required"
        )

    def test_base_still_refuses_a_tree(self) -> None:
        self.repair()
        self.assert_refused(self.build("--base", self.reviewed_tree_oid), "commit")

    def test_context_refill_keeps_the_tree_base(self) -> None:
        self.repair()
        first = self.build("--base-tree", self.reviewed_tree_oid)
        self.assertEqual(first.returncode, 0, first.stderr)
        metadata = self.metadata()
        request = self.artifacts / "decision.json"
        request.write_text(
            json.dumps(
                {
                    "candidate_tree_oid": metadata["candidate_tree_oid"],
                    "base_oid": metadata["base_oid"],
                    "contract_inventory_sha256": metadata["contract_inventory_sha256"],
                    "context_requests": [{"tree": "BASE", "path": "helper.py"}],
                }
            ),
            encoding="utf-8",
        )
        refill = self.build(
            "--base-tree", self.reviewed_tree_oid, "--context-request-file", str(request)
        )
        self.assertEqual(refill.returncode, 0, refill.stderr)
        self.assertIn("def added_before_review", self.bundle.read_text(encoding="utf-8"))
        context = self.metadata()["context_blob_metadata"][0]
        self.assertEqual(context["tree_oid"], self.reviewed_tree_oid)

        self.bundle.unlink()
        self.assert_refused(
            self.build("--base", self.base_oid, "--context-request-file", str(request)),
            "bound base commit is not available",
        )


class RepairGateFixture(RepairFixture):
    # A first review and its repair review, both driven through the two command lines.
    INVENTORY = [
        {"ref": "REQ-001", "id": "value", "summary": "value() returns the new number"},
        {"ref": "REQ-002", "id": "helper", "summary": "a helper exists\nand returns zero"},
    ]

    def adopt(self, source: Path) -> None:
        super().adopt(source)
        self.inventory = self.write_json("inventory.json", self.INVENTORY)
        self.state = self.artifacts / "state.json"
        self.repair_inventory_path = self.artifacts / "repair-inventory.json"
        self.repair_task_path = self.artifacts / "repair-task.md"
        self.calls = 0

    def write_json(self, name: str, value: object) -> Path:
        path = self.artifacts / name
        path.write_text(json.dumps(value), encoding="utf-8")
        return path

    def read_state(self) -> dict[str, object]:
        return json.loads(self.state.read_text(encoding="utf-8"))

    def gate(self, *args: str) -> subprocess.CompletedProcess[str]:
        return run(sys.executable, str(GATE), *args, check=False)

    def first_bundle(self) -> None:
        self.once("first-bundle", self.build_first_bundle)
        self.bundle = self.artifacts / "first.md"

    def build_first_bundle(self, *args: str) -> None:
        self.bundle = self.artifacts / "first.md"
        built = self.build(
            "--base", self.base_oid, "--inventory-file", str(self.inventory), *args
        )
        self.assertEqual(built.returncode, 0, built.stderr)

    def repair_bundle(self, *args: str) -> None:
        self.bundle = self.artifacts / "repair.md"
        built = self.build(
            "--base-tree",
            self.reviewed_tree_oid,
            "--inventory-file",
            str(self.repair_inventory_path),
            *args,
        )
        self.assertEqual(built.returncode, 0, built.stderr)

    def clean_result(self) -> dict[str, object]:
        metadata = self.metadata()
        inventory = json.loads(
            (self.repair_inventory_path if self.bundle.name == "repair.md" else self.inventory)
            .read_text(encoding="utf-8")
        )
        axes = {
            axis: {"status": "PASS", "evidence": ["app.py:2"], "reason": "Reviewed."}
            for axis in AXES
        }
        return {
            "schema_version": 1,
            "kind": "combined",
            "artifact": {
                "base_oid": metadata["base_oid"],
                "candidate_tree_oid": metadata["candidate_tree_oid"],
                "bundle_sha256": hashlib.sha256(self.bundle.read_bytes()).hexdigest(),
                "contract_inventory_sha256": metadata["contract_inventory_sha256"],
            },
            "axes": axes,
            "lenses": {lens: {"status": "PASS", "evidence": ["app.py:2"]} for lens in LENSES},
            "findings": [],
            "deferred": [],
            "requirements": {item["ref"]: "SATISFIED" for item in inventory},
            "requirement_exceptions": [],
            "inventory_assessment": {
                "status": "COMPLETE",
                "evidence": ["task -> inventory"],
                "reason": "Complete.",
                "autofixable": False,
                "human_blocker": None,
            },
            "scope_creep": [],
            "context_requests": [],
        }

    def add_finding(self, result: dict[str, object], **overrides: object) -> dict[str, object]:
        number = len(result["findings"]) + 1
        finding = {
            "ref": f"FIND-{number:03d}",
            "axis": "correctness",
            "severity": "P1",
            "path": "app.py",
            "line": 2,
            "behavior": f"Wrong number {number}.",
            "consequence": "Callers break.",
            "evidence": ["app.py:2"],
            "smallest_fix": "SUGGESTED-FIX return three",
            "verification": "python3 -m pytest",
            "autofixable": True,
            "human_blocker": None,
        }
        finding.update(overrides)
        result["findings"].append(finding)
        result["axes"][finding["axis"]]["status"] = "FAIL"
        return result

    def add_context_request(self, result: dict[str, object]) -> dict[str, object]:
        result["axes"]["correctness"]["status"] = "UNVERIFIABLE"
        result["context_requests"] = [
            {
                "ref": "CTX-001",
                "target_type": "axis",
                "target_ref": "correctness",
                "tree": "BASE",
                "path": "app.py",
                "reason": "need the old value",
            }
        ]
        return result

    def reduce(
        self,
        result: object,
        *,
        round_number: int = 1,
        repair: bool = False,
        inventory: Path | None = None,
        base: str | None = None,
    ) -> dict[str, object]:
        self.calls += 1
        result_path = self.write_json(f"result-{self.calls}.json", result)
        default_inventory = self.repair_inventory_path if repair else self.inventory
        completed = self.gate(
            "reduce",
            "--kind",
            "combined",
            *(["--repair"] if repair else []),
            "--round",
            str(round_number),
            "--repo",
            str(self.repo),
            "--inventory",
            str(inventory or default_inventory),
            "--bundle",
            str(self.bundle),
            "--expected-bundle-sha256",
            hashlib.sha256(self.bundle.read_bytes()).hexdigest(),
            "--expected-base-oid",
            base or (self.reviewed_tree_oid if repair else self.base_oid),
            "--result",
            str(result_path),
            "--state",
            str(self.state),
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        return json.loads(completed.stdout)

    def first_autofix(self, result: dict[str, object] | None = None) -> None:
        self.first_bundle()
        if result is None:
            result = self.add_finding(self.clean_result())
        self.first_result = result
        decision = self.reduce(result)
        self.assertEqual(decision["action"], "AUTOFIX", decision)

    def repair_inventory(
        self, *, result: object = None, inventory: Path | None = None
    ) -> subprocess.CompletedProcess[str]:
        result_path = self.write_json("first-result.json", result or self.first_result)
        return self.gate(
            "repair-inventory",
            "--state",
            str(self.state),
            "--inventory",
            str(inventory or self.inventory),
            "--result",
            str(result_path),
            "--output-inventory",
            str(self.repair_inventory_path),
            "--output-task",
            str(self.repair_task_path),
        )

    def start_repair_review(self) -> None:
        self.once("repair-review", self.build_repair_review)
        self.bundle = self.artifacts / "repair.md"

    def build_repair_review(self) -> None:
        self.first_autofix()
        written = self.repair_inventory()
        self.assertEqual(written.returncode, 0, written.stderr)
        self.repair()
        self.repair_bundle()


class RepairInventoryTests(RepairGateFixture):
    def test_inventory_lists_every_first_review_problem(self) -> None:
        self.first_bundle()
        result = self.add_finding(self.clean_result())
        self.add_finding(
            result,
            axis="verification_evidence",
            path=None,
            line=0,
            behavior="No command\nran.",
        )
        result["requirements"]["REQ-002"] = "MISSING"
        result["requirement_exceptions"] = [
            {
                "ref": "REQ-002",
                "status": "MISSING",
                "evidence": ["helper.py:1 is wrong", "no caller"],
                "autofixable": True,
                "human_blocker": None,
            }
        ]
        result["scope_creep"] = [
            {
                "ref": "SCOPE-001",
                "path": "helper.py",
                "line": 1,
                "behavior": "Unasked helper.",
                "consequence": "More review.",
                "evidence": ["helper.py:1"],
                "autofixable": True,
                "human_blocker": None,
            }
        ]
        result["inventory_assessment"].update(
            status="INCOMPLETE", reason="Docs are not listed.", autofixable=True
        )
        self.first_autofix(result)
        written = self.repair_inventory()
        self.assertEqual(written.returncode, 0, written.stderr)
        items = json.loads(self.repair_inventory_path.read_text(encoding="utf-8"))
        self.assertEqual([item["ref"] for item in items], [f"REQ-{n:03d}" for n in range(1, 7)])
        self.assertEqual(
            [(item["id"], item["summary"]) for item in items],
            [
                (
                    "repair-finding-1",
                    "Fixed: Wrong number 1. Consequence: Callers break. At app.py:2. "
                    "Check: python3 -m pytest",
                ),
                (
                    "repair-finding-2",
                    "Fixed: No command\nran. Consequence: Callers break. "
                    "At the verification evidence. Check: python3 -m pytest",
                ),
                (
                    "repair-requirement-REQ-002",
                    "Now satisfied: a helper exists\nand returns zero. Was missing because: "
                    "helper.py:1 is wrong; no caller",
                ),
                (
                    "repair-scope-1",
                    "Removed, or now traceable to a requirement: Unasked helper. At helper.py:1",
                ),
                ("repair-inventory-gap", "Now covered: Docs are not listed."),
                (
                    "repair-keeps-requirements",
                    "The repair breaks none of the original requirements listed in the task text.",
                ),
            ],
        )
        self.assertNotIn("SUGGESTED-FIX", self.repair_inventory_path.read_text(encoding="utf-8"))
        self.assertEqual(
            self.repair_task_path.read_text(encoding="utf-8").splitlines(),
            [
                "Repair review: check that the inventory items are fixed and that the repair "
                "adds no new defect.",
                "Original requirements, for context:",
                "- ORIG-001: value() returns the new number",
                "- ORIG-002: a helper exists and returns zero",
            ],
        )
        canonical = json.dumps(items, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
        state = self.read_state()
        self.assertEqual(
            state["repair_inventory_sha256"], hashlib.sha256(canonical.encode()).hexdigest()
        )

        files = (self.repair_inventory_path, self.repair_task_path, self.state)
        before = [path.read_bytes() for path in files]
        again = self.repair_inventory()
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertEqual([path.read_bytes() for path in files], before)
        # The script's own inventory rules accept the generated file.
        self.repair()
        self.repair_bundle()
        self.assertEqual(self.reduce(self.clean_result(), repair=True)["action"], "PROCEED")


class RepairActionTests(RepairGateFixture):
    def assert_repair_decision(
        self, decision: dict[str, object], action: str, undisclosed: bool
    ) -> None:
        self.assertEqual(decision["action"], action, decision)
        self.assertIs(decision["disclose_unreviewed_repair"], undisclosed)
        self.assertEqual(decision["pass"], "repair")
        self.assertEqual(self.read_state()["history"][-1], decision)

    def test_clean_repair_proceeds(self) -> None:
        self.start_repair_review()
        decision = self.reduce(self.clean_result(), repair=True)
        self.assert_repair_decision(decision, "PROCEED", False)
        self.assertNotIn("result_sha256", decision)
        first = self.read_state()["history"][0]
        self.assertNotIn("pass", first)
        self.assertRegex(first["result_sha256"], "^[0-9a-f]{64}$")

    def test_repair_with_a_finding_is_autofix(self) -> None:
        self.start_repair_review()
        # The same finding as in the first review: no cross-pass progress comparison.
        decision = self.reduce(self.add_finding(self.clean_result()), repair=True)
        self.assert_repair_decision(decision, "AUTOFIX", True)
        self.assertEqual(decision["no_progress"], [])
        self.assertIs(decision["no_change"], False)
        self.assertRegex(decision["result_sha256"], "^[0-9a-f]{64}$")

    def test_human_blocker_is_disclosed(self) -> None:
        self.start_repair_review()
        result = self.add_finding(
            self.clean_result(), autofixable=False, human_blocker="PRODUCT_DECISION"
        )
        self.assert_repair_decision(self.reduce(result, repair=True), "NEEDS_HUMAN", True)

    def test_each_pass_has_its_own_retry_and_refill(self) -> None:
        self.first_bundle()
        self.assertEqual(self.reduce({})["action"], "INVALID")
        self.assertEqual(
            self.reduce(self.add_context_request(self.clean_result()))["action"], "CONTEXT"
        )
        request = self.write_json("first-context.json", self.read_state()["history"][-1])
        self.build_first_bundle("--context-request-file", str(request))
        self.first_result = self.add_finding(self.clean_result())
        self.assertEqual(self.reduce(self.first_result, round_number=2)["action"], "AUTOFIX")

        written = self.repair_inventory()
        self.assertEqual(written.returncode, 0, written.stderr)
        self.repair()
        self.repair_bundle()
        invalid = self.reduce({}, repair=True)
        self.assertEqual((invalid["action"], invalid["pass"]), ("INVALID", "repair"))
        self.assertNotIn("disclose_unreviewed_repair", invalid)
        context = self.reduce(self.add_context_request(self.clean_result()), repair=True)
        self.assert_repair_decision(context, "CONTEXT", True)
        request = self.write_json("repair-context.json", context)
        self.repair_bundle("--context-request-file", str(request))
        second = self.reduce(
            self.add_context_request(self.clean_result()), round_number=2, repair=True
        )
        self.assert_repair_decision(second, "CONTEXT", True)
        self.assertEqual(second["terminal_status"], "blocked-evidence")

    def test_second_malformed_repair_result_ends_the_pass(self) -> None:
        self.start_repair_review()
        self.assertEqual(self.reduce({}, repair=True)["action"], "INVALID")
        self.assertEqual(self.reduce({}, repair=True)["action"], "INVALID")
        before = self.state.read_bytes()
        third = self.reduce(self.clean_result(), repair=True)
        self.assertIn("one malformed-result retry", third["reason"])
        self.assertEqual(self.state.read_bytes(), before)

    def test_stale_repair_review_is_tagged(self) -> None:
        self.start_repair_review()
        result = self.clean_result()
        (self.repo / "app.py").write_text("def value():\n    return 4\n", encoding="utf-8")
        decision = self.reduce(result, repair=True)
        self.assertEqual((decision["action"], decision["pass"]), ("STALE", "repair"))
        self.assertNotIn("disclose_unreviewed_repair", decision)
        self.assertEqual(self.read_state()["history"][-1], decision)


class RepairRefusalTests(RepairGateFixture):
    def assert_refused(self, reason: str, **kwargs: object) -> None:
        # The result is malformed on purpose: a refusal must happen before it is read,
        # so it costs no retry.
        before = self.state.read_bytes()
        decision = self.reduce({}, repair=True, **kwargs)
        self.assertEqual(decision["action"], "INVALID", decision)
        self.assertIn(reason, decision["reason"])
        self.assertEqual(self.state.read_bytes(), before)

    def assert_inventory_refused(
        self, reason: str, **kwargs: object
    ) -> None:
        before = self.state.read_bytes() if self.state.exists() else None
        completed = self.repair_inventory(**kwargs)
        self.assertEqual(completed.returncode, 2, completed.stdout)
        self.assertIn(reason, completed.stderr)
        self.assertEqual(self.state.read_bytes() if self.state.exists() else None, before)
        self.assertFalse(self.repair_inventory_path.exists())
        self.assertFalse(self.repair_task_path.exists())

    def test_inventory_needs_the_matching_first_review(self) -> None:
        self.first_autofix()
        reworded = json.loads(json.dumps(self.first_result))
        reworded["findings"][0]["behavior"] = "Another wording."
        self.assert_inventory_refused("is not the result that returned AUTOFIX", result=reworded)
        other = self.write_json("other.json", self.INVENTORY[:1])
        self.assert_inventory_refused("is not the inventory of the first review", inventory=other)

    def test_inventory_needs_an_autofix(self) -> None:
        self.first_bundle()
        self.first_result = self.clean_result()
        self.assert_inventory_refused("did not end in AUTOFIX")
        self.assertEqual(self.reduce(self.first_result)["action"], "PROCEED")
        self.assert_inventory_refused("did not end in AUTOFIX")

    def test_state_without_the_new_keys(self) -> None:
        self.first_bundle()
        # What an older version left behind after one malformed result.
        self.write_json(
            "state.json",
            {
                "schema_version": 1,
                "pending_repairs": {"combined": []},
                "history": [{"action": "INVALID", "kind": "combined", "qa_round": 1}],
            },
        )
        self.first_result = self.add_finding(self.clean_result())
        self.assertEqual(self.reduce(self.first_result)["action"], "AUTOFIX")
        state = self.read_state()
        del state["history"][-1]["result_sha256"]
        self.write_json("state.json", state)
        self.assert_inventory_refused("older version")
        normal = self.reduce(self.first_result)
        self.assertIn("combined QA is already resolved", normal["reason"])

    def test_wrong_base_tree_and_wrong_inventory_cost_nothing(self) -> None:
        self.start_repair_review()
        self.assert_refused("is not the reviewed tree", base=self.base_oid)
        self.assert_refused("is not the repair inventory", inventory=self.inventory)
        self.assert_refused("must start at round 1", round_number=2)

    def test_finished_repair_review_is_not_repeated(self) -> None:
        self.start_repair_review()
        self.assertEqual(self.reduce(self.clean_result(), repair=True)["action"], "PROCEED")
        self.assert_refused("combined QA is already resolved")
        # The first pass stays resolved for a normal call, as before.
        before = self.state.read_bytes()
        normal = self.reduce(self.clean_result())
        self.assertIn("combined QA is already resolved", normal["reason"])
        self.assertEqual(self.state.read_bytes(), before)

    def test_repair_needs_a_prior_autofix(self) -> None:
        self.first_bundle()
        self.assertEqual(self.reduce(self.clean_result())["action"], "PROCEED")
        self.assert_refused("did not end in AUTOFIX", inventory=self.inventory)


class RepairContractTests(RepairGateFixture):
    def test_repair_contract_only_adds_three_rules(self) -> None:
        first = self.gate("contract", "--kind", "combined")
        repair = self.gate("contract", "--kind", "combined", "--repair")
        self.assertEqual(repair.returncode, 0, repair.stderr)
        expected = json.loads(first.stdout)
        expected["validation_rules"] += [
            "This is a repair review. The bundle diff holds only the repair made after the "
            "first review. Read the repository for context, and judge whether each inventory "
            "item is fixed and whether the repair adds a defect.",
            "The inventory lists repairs. The original requirements in the task text are "
            "context, so their absence from the inventory is not INCOMPLETE.",
            "Do not search for defects outside the repair. If you still see a P0 or P1 "
            "there, report it as a finding.",
        ]
        self.assertEqual(json.loads(repair.stdout), expected)


if __name__ == "__main__":
    unittest.main()
PY
