"""Exercise review-replay.py at its CLI boundary with synthetic rows and run files."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(".claude/scripts/review-replay.py").resolve()


def row(pr, path, line, *, commit="c1", size=100, outdated=True, ack=False, merged="2026-12-10T00:00:00Z"):
    return {
        "repo": "o/r", "pr": pr, "url": f"https://example.test/{pr}", "mergedAt": merged,
        "base": "main", "size": size, "orig_commit": commit, "reviewer": "alice", "path": path,
        "line": line, "outdated": outdated, "ack": ack, "comment": f"comment {pr} {line}",
    }


class ReviewReplay(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name)

    def run_script(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *map(str, args)], capture_output=True, text=True, check=False)

    def write(self, name, value):
        path = self.dir / name
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return path

    def split(self, rows, *extra):
        rows_path = self.write("o-r.jsonl", "".join(json.dumps(r) + "\n" for r in rows))
        return self.run_script("split", rows_path, "--out-dir", self.dir / "out", *extra)

    def test_split_keeps_newest_prs_with_two_signalled_threads_on_one_commit(self):
        rows = [
            row(1, "a.py", 10, merged="2026-12-01T00:00:00Z"), row(1, "a.py", 20, merged="2026-12-01T00:00:00Z"),
            row(2, "b.py", 10, merged="2026-12-05T00:00:00Z"), row(2, "b.py", 20, merged="2026-12-05T00:00:00Z"),
            row(3, "c.py", 10, merged="2026-12-09T00:00:00Z"),
            row(4, "d.py", 10, size=900, merged="2026-12-12T00:00:00Z"),
            row(4, "d.py", 20, size=900, merged="2026-12-12T00:00:00Z"),
            row(5, "e.py", 10, outdated=False, merged="2026-12-13T00:00:00Z"),
            row(5, "e.py", 20, outdated=False, merged="2026-12-13T00:00:00Z"),
            row(6, "f.py", 10, commit="x", merged="2026-12-14T00:00:00Z"),
            row(6, "f.py", 20, commit="y", merged="2026-12-14T00:00:00Z"),
        ]
        result = self.split(rows, "--count", "1")
        self.assertEqual(result.returncode, 0, result.stderr)
        truth = json.loads((self.dir / "out/o-r-truth.json").read_text())
        self.assertEqual(list(truth), ["2"])
        self.assertEqual([t["key"] for t in truth["2"]["truth"]], ["2:b.py:10", "2:b.py:20"])
        rest = [json.loads(line) for line in (self.dir / "out/o-r-rest.jsonl").read_text().splitlines()]
        self.assertNotIn(2, {r["pr"] for r in rest})
        self.assertEqual(len(rest), len(rows) - 2)

    def test_split_counts_an_acknowledged_thread_as_a_fix_signal(self):
        rows = [row(7, "g.py", 1, outdated=False, ack=True), row(7, "g.py", 2, outdated=False, ack=True)]
        self.assertEqual(self.split(rows).returncode, 0)

    def test_split_fails_when_nothing_is_eligible(self):
        result = self.split([row(8, "h.py", 1)])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no PR has two or more threads", result.stderr)

    def test_candidates_match_the_same_file_within_the_window(self):
        truth = {"9": {"commit": "c", "base": "main", "truth": [
            {"key": "9:src/x.py:50", "path": "src/x.py", "line": 50, "reviewer": "a", "comment": "c"}]}}
        findings = "\n".join([
            "PR 9 | src/x.py:70 | near",
            "PR 9 | x.py:55 | same file by short name",
            "PR 9 | src/x.py:200 | too far",
            "PR 9 | src/y.py:50 | other file",
            "PR 10 | src/x.py:50 | other pr",
            "not a finding line",
        ])
        out = self.run_script("candidates", self.write("t.json", truth), self.write("f.txt", findings))
        self.assertEqual(out.returncode, 0, out.stderr)
        got = json.loads(out.stdout)[0]["candidates"]
        self.assertEqual([c["text"] for c in got], ["near", "same file by short name"])

    def test_candidates_reattribute_a_finding_labelled_with_the_wrong_pr(self):
        truth = {
            "1": {"commit": "c", "base": "main", "truth": [
                {"key": "1:src/a.py:10", "path": "src/a.py", "line": 10, "reviewer": "r", "comment": "c"}]},
            "2": {"commit": "c", "base": "main", "truth": [
                {"key": "2:src/b.py:10", "path": "src/b.py", "line": 10, "reviewer": "r", "comment": "c"}]},
        }
        diffs = self.dir / "diffs"
        diffs.mkdir()
        (diffs / "r-1.diff").write_text("diff --git a/src/a.py b/src/a.py\n+x\n")
        (diffs / "r-2.diff").write_text("diff --git a/src/b.py b/src/b.py\n+y\n")
        findings = "PR 2 | src/a.py:10 | filed under the wrong PR\nPR 1 | src/a.py:11 | filed correctly"
        out = self.run_script("candidates", self.write("t.json", truth), self.write("f.txt", findings), "--diffs", diffs)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("re-attributed 1 finding", out.stderr)
        by_key = {t["key"]: [c["text"] for c in t["candidates"]] for t in json.loads(out.stdout)}
        self.assertEqual(by_key["1:src/a.py:10"], ["filed under the wrong PR", "filed correctly"])
        self.assertEqual(by_key["2:src/b.py:10"], [])

    def test_candidates_leave_a_finding_whose_file_is_in_no_diff(self):
        truth = {"1": {"commit": "c", "base": "main", "truth": [
            {"key": "1:src/a.py:10", "path": "src/a.py", "line": 10, "reviewer": "r", "comment": "c"}]}}
        diffs = self.dir / "diffs"
        diffs.mkdir()
        (diffs / "r-1.diff").write_text("diff --git a/src/other.py b/src/other.py\n+x\n")
        out = self.run_script("candidates", self.write("t.json", truth),
                              self.write("f.txt", "PR 1 | src/a.py:10 | stays"), "--diffs", diffs)
        self.assertNotIn("re-attributed", out.stderr)
        self.assertEqual(json.loads(out.stdout)[0]["candidates"][0]["text"], "stays")

    def test_collect_keeps_human_reviewer_threads_with_the_authors_replies(self):
        def comment(login, body, kind="User"):
            return {"author": {"__typename": kind, "login": login}, "body": body, "originalCommit": {"oid": "c1"}}

        def thread(first, *replies, outdated=False):
            return {
                "isOutdated": outdated, "path": "a.py", "line": 7, "originalLine": 7,
                "comments": {"pageInfo": {"hasNextPage": False}, "nodes": [first, *replies]},
            }

        pr = {
            "number": 5, "url": "https://example.test/5", "mergedAt": "2026-12-01T00:00:00Z",
            "baseRefName": "main", "additions": 10, "deletions": 2, "author": {"login": "dana"},
            "reviewThreads": {"pageInfo": {"hasNextPage": False}, "nodes": [
                thread(comment("rev", "please fix"), comment("dana", "Fixed in abc"), comment("rev", "thanks"),
                       comment("dana", "also kept the old name because the API is public"), outdated=True),
                thread(comment("copilot", "bot remark", kind="Bot")),
                thread(comment("dana", "note to self")),
            ]},
        }
        reply = {"data": {"repository": {"pullRequests": {
            "pageInfo": {"hasPreviousPage": False, "startCursor": None}, "nodes": [pr]}}}}
        stub = self.dir / "bin"
        stub.mkdir()
        payload = self.dir / "reply.json"
        payload.write_text(json.dumps(reply))
        gh = stub / "gh"
        gh.write_text(f"#!/bin/sh\ncat {payload}\n")
        gh.chmod(0o755)
        env = dict(os.environ, PATH=f"{stub}{os.pathsep}{os.environ['PATH']}")
        out_file = self.dir / "rows.jsonl"
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "collect", "o/r", "--out", str(out_file), "--prs", "5"],
            capture_output=True, text=True, check=False, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = [json.loads(line) for line in out_file.read_text().splitlines()]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["reviewer"], "rev")
        self.assertTrue(rows[0]["outdated"] and rows[0]["ack"])
        self.assertEqual(rows[0]["author_replies"], ["Fixed in abc", "also kept the old name because the API is public"])

    def test_fetch_diffs_drops_a_pr_whose_review_time_diff_is_too_long(self):
        stub = self.dir / "bin"
        stub.mkdir()
        gh = stub / "gh"
        gh.write_text('#!/bin/sh\ncase "$*" in\n  *...big*) yes line | head -n 50 ;;\n  *) echo one; echo two ;;\nesac\n')
        gh.chmod(0o755)
        truth = {
            "1": {"commit": "small", "base": "main", "truth": []},
            "2": {"commit": "big", "base": "main", "truth": []},
        }
        truth_path = self.write("t.json", truth)
        stale = self.dir / "diffs"
        stale.mkdir()
        (stale / "r-2.diff").write_text("stale")
        env = dict(os.environ, PATH=f"{stub}{os.pathsep}{os.environ['PATH']}")
        out = subprocess.run(
            [sys.executable, str(SCRIPT), "fetch-diffs", "o/r", str(truth_path), "--out-dir", str(stale), "--max-lines", "10"],
            capture_output=True, text=True, check=False, env=env)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("PR 2: 50 diff lines, over the 10 limit; dropped", out.stdout)
        self.assertTrue((stale / "r-1.diff").exists())
        self.assertFalse((stale / "r-2.diff").exists())
        self.assertEqual(list(json.loads(truth_path.read_text())), ["1"])

    def test_brief_lists_each_comment_with_every_runs_candidates(self):
        def cands(text):
            return [{"key": "1:a.py:5", "comment": "human said X",
                     "candidates": [{"path": "a.py", "line": 6, "text": text}] if text else []}]
        one = self.write("c1.json", cands("run one finding"))
        two = self.write("c2.json", cands(""))
        out = self.dir / "brief.md"
        result = self.run_script("brief", one, two, "--out", out)
        self.assertEqual(result.returncode, 0, result.stderr)
        brief = out.read_text()
        for needle in ("### 1:a.py:5", "Human comment: human said X", "Run r1 candidates (1):",
                       "- a.py:6 run one finding", "Run r2 candidates (0):", "- (none)"):
            self.assertIn(needle, brief)

    def test_brief_fails_when_runs_list_different_comments(self):
        one = self.write("c1.json", [{"key": "1:a.py:5", "comment": "x", "candidates": []}])
        two = self.write("c2.json", [{"key": "2:b.py:5", "comment": "y", "candidates": []}])
        result = self.run_script("brief", one, two, "--out", self.dir / "brief.md")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("same truth comments", result.stderr)

    def test_aggregate_reports_spread_and_per_comment_stability(self):
        runs = [
            self.write(f"r{i}.json", {"verdicts": v})
            for i, v in enumerate([
                {"a": "HIT", "b": "HIT", "c": "MISS"},
                {"a": "HIT", "b": "MISS", "c": "MISS"},
                {"a": "HIT", "b": "HIT", "c": "PARTIAL"},
            ])
        ]
        out = self.run_script("aggregate", *runs)
        self.assertEqual(out.returncode, 0, out.stderr)
        report = json.loads(out.stdout)
        self.assertEqual(report["hits_per_run"], [2, 1, 2])
        self.assertEqual(report["spread"], 1)
        self.assertEqual(report["always"], ["a"])
        self.assertEqual(report["never"], ["c"])
        self.assertEqual(report["flaky"], {"b": 2})

    def test_aggregate_with_labels_scores_only_findable_comments(self):
        runs = [self.write("r1.json", {"verdicts": {"a": "HIT", "b": "HIT"}}),
                self.write("r2.json", {"verdicts": {"a": "MISS", "b": "HIT"}})]
        labels = self.write("l.json", {"a": "findable", "b": "not-defect"})
        report = json.loads(self.run_script("aggregate", *runs, "--labels", labels).stdout)
        self.assertEqual(report["comments"], 1)
        self.assertEqual(report["hits_per_run"], [1, 0])

    def test_aggregate_fails_when_a_run_misses_a_comment(self):
        runs = [self.write("r1.json", {"verdicts": {"a": "HIT", "b": "HIT"}}),
                self.write("r2.json", {"verdicts": {"a": "HIT"}})]
        out = self.run_script("aggregate", *runs)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("no verdict", out.stderr)

    def test_aggregate_rejects_an_unknown_verdict(self):
        run = self.write("r1.json", {"verdicts": {"a": "MAYBE"}})
        out = self.run_script("aggregate", run)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("unknown verdict", out.stderr)


if __name__ == "__main__":
    unittest.main()
