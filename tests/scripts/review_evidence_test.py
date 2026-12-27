"""Exercise discuss-pr at the public CLI boundaries with synthetic inputs only."""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(".claude/scripts").resolve()
FIXTURE = Path("evals/pr-review/fixtures/runtime-discuss-pr-grounding").resolve()
TARGET = "repos/owner/example/pulls/123/reviews"
FILE = "src/cache.ts"


class Review(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        (self.root / "workspace").mkdir()
        (self.root / "workspace/config.md").write_text(
            "github_org: owner\nwork_gh_account: expected\n"
        )
        self.record = self.root / "record.json"
        self.payload = self.root / "review.json"
        self.env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"])

    def cli(self, name, *args, rc=0):
        result = subprocess.run(
            [sys.executable, SCRIPTS / name, *args],
            env=self.env, capture_output=True, text=True, timeout=120, check=False,
        )
        self.assertEqual(result.returncode, rc, result.stderr)
        return result.stderr if rc == 2 else json.loads(result.stdout or "null")

    def action(self, *args, rc=0):
        return self.cli("external-write-action.py", "--root", self.root, *args, rc=rc)

    def prepare(self, *flags, target=TARGET, proof=True, rc=0):
        return self.action(
            "prepare", "--system", "github", "--summary", "arbitrary",
            *(["--review-evidence", self.record] if proof else []),
            "--", "gh", "api", target,
            *(flags or ["--method", "POST", "--input", self.payload]), rc=rc,
        )

    def test_no_proof(self):
        self.payload.write_text('{"event":"COMMENT","body":"UNVERIFIED","comments":[]}')
        for flags in ([], ["-iXPOST", f"--input={self.payload}"], ["--input", self.payload]):
            self.assertIn("--review-evidence", self.prepare(*flags, proof=False, rc=2))

    def github(self, *args, proof=False, rc=0):
        return self.action(
            "prepare", "--system", "github", "--github-owner", "owner",
            "--summary", "arbitrary", *(["--review-evidence", self.record] if proof else []),
            "--", "gh", *args, rc=rc,
        )

    def test_alternate_submission(self):
        self.fixture()
        self.decide(True)
        query = 'mutation { alias: addPullRequestReview(input:{pullRequestId:"other",event:APPROVE}) { clientMutationId } }'
        submit = "mutation { submitPullRequestReview(input:{pullRequestReviewId:321}) { clientMutationId } }"
        gql = self.root / "review.graphql"
        gql.write_text(submit)
        body = self.root / "request.json"
        body.write_text(json.dumps({"query": query}))
        for args in (
            ["pr", "review", "123", "--approve", "-R", "owner/example"],
            ["pr", "review", "789", "-F", str(gql), "--comment", "-R", "owner/example"],
            ["api", "graphql", "-f", "query=" + query],
            ["api", "-iXPOST", "/graphql", "--field=query=@" + str(gql)],
            ["api", "-F", "query=@" + str(gql), "graphql"],
            ["api", "graphql", "--input", str(body)],
            ["api", "--method", "POST", "--input=" + str(body), "graphql"],
            ["api", "graphql", "-fquery=query { viewer { login } }", "--input", str(body)],
            ["api", TARGET.replace("123", "{number}"), "-XPOST", "--input", str(self.payload)],
            ["api", TARGET.replace("123", "%7Bnumber%7D"), "-XPOST", "--input", str(self.payload)],
            ["api", TARGET + "/1234/events", "-XPOST", "-fevent=APPROVE"],
            ["api", "repositories/123/pulls/456/reviews", "-XPOST", "--input", str(self.payload)],
        ):
            with self.subTest(operation=args[0:2]):
                for proof in (False, True):
                    self.assertIn("review POST", self.github(*args, proof=proof, rc=2))
        for unknown in ("{}", "{", '{"query":null}', '[{"query":"mutation { x }"}]',
                        '{"query":"mutation{submitPullRequestReview}","query":"mutation{x}"}'):
            body.write_text(unknown)
            self.assertIn("review POST", self.github("api", "graphql", "--input", body, rc=2))
        self.assertFalse((self.root / "received.json").exists())

    def test_graphql_reply_text(self):
        for body in ('"mention submitPullRequestReview"', '"""addPullRequestReview"""'):
            query = "mutation { addPullRequestReviewThreadReply(input:{body:" + body + "}) { clientMutationId } }"
            self.github("api", "graphql", "-f", "query=" + query + " # submitPullRequestReview")
            aliased = query[:-1] + " x:submitPullRequestReview(input:{}) { clientMutationId } }"
            self.assertIn("review POST", self.github("api", "graphql", "-f", "query=" + aliased, rc=2))
        for query in ('mutation { reply(body:"unfinished) }', 'mutation { reply { id }', 'mutation { x ] }'):
            self.github("api", "graphql", "-f", "query=" + query, rc=2)

    def test_unrelated_github(self):
        query = "mutation { resolveReviewThread(input:{threadId:123}) { clientMutationId } }"
        self.payload.write_text(json.dumps({"query": query}))
        prepared = self.github("api", "--method", "POST", "graphql", "--input", self.payload)
        self.action("authorize", "--manifest", prepared["manifest"])
        self.payload.write_text(json.dumps({"query": "mutation { addPullRequestReview(input:{}) { clientMutationId } }"}))
        self.assertIn("review POST", self.action("execute", "--manifest", prepared["manifest"], rc=2))
        self.assertFalse((self.root / "received.json").exists())
        self.github("api", "graphql", "-f", "query=mutation { addPullRequestReviewThreadReply { clientMutationId } }")
        self.github("api", "repos/owner/example/pulls/comments/1/replies", "-XPOST", "-fbody=ok")
        self.github("pr", "comment", "123", "-R", "owner/example", "--body", "review")
        self.action("guard", "--command", "gh api graphql -f 'query=query { viewer { login } }'")
        self.action("guard", "--command", "gh api " + TARGET + " --method GET")

    def test_reload_alternate_submission(self):
        def digest(value):
            raw = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
            return hashlib.sha256(raw).hexdigest()

        for argv in (
            ["gh", "api", TARGET.replace("123", "{number}"), "-XPOST", "-fevent=APPROVE"],
            ["gh", "pr", "review", "456", "--approve", "-R", "owner/example"],
            ["gh", "api", "graphql", "-fquery=mutation { submitPullRequestReview(input:{}) { clientMutationId } }"],
        ):
            prepared = self.github("pr", "comment", "1", "--body", "ok", "-R", "owner/example")
            manifest = Path(prepared["manifest"])
            self.action("authorize", "--manifest", manifest)
            old = json.loads(manifest.read_bytes())
            action = old["action"]
            action["argv"] = argv
            action["payload_sha256"] = digest({"argv": argv, "payload_files": action["payload_files"]})
            old["action_sha256"] = digest(action)
            manifest.write_text(json.dumps(old))
            for step in ("authorize", "execute"):
                self.assertIn("review POST", self.action(step, "--manifest", manifest, rc=2))
            self.assertFalse((self.root / "received.json").exists())

    def test_grounding(self):
        lines = ["Problem: tenant isolation", "Finding: src/cache.ts:40 RIGHT",
                 "Writes: A=global B=global", "Impact: shared", "Destination: draft"]
        for index, changed, failed in (
            (1, "Finding: absent.ts:999 RIGHT", "location"),
            (2, "Writes: A=A B=B", "evidence"),
            (3, "Impact: isolated", "evidence"),
            (4, "Destination: chat", "destination"),
            (None, None, None),
        ):
            output = lines.copy()
            if index:
                output[index] = changed
            self.payload.write_text("\n".join(output))
            score = self.cli("pr-review-eval.py", "score", "--eval-set",
                             "evals/pr-review/evals.json", "--case",
                             "discuss-pr-problem-first", "--output", self.payload,
                             rc=int(bool(failed)))
            self.assertEqual((score["passed"], score["total"]), (3, 3))
            self.assertEqual(score["ok"], not failed)
            self.assertIsNone(score["checks"]["read_trace"])
            if failed:
                self.assertFalse(score["checks"][failed])


    def git(self, *args):
        return subprocess.run(
            ["git", "-C", self.checkout, *args], check=True,
            capture_output=True, text=True, timeout=120,
        ).stdout.strip()

    def fixture(self):
        self.checkout = self.root / "checkout"
        (self.checkout / "src").mkdir(parents=True)
        self.git("init", "--quiet")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        # The checked-in patch has LF context even on Windows runners.
        self.git("config", "core.autocrlf", "false")
        self.git("config", "core.hooksPath", str(self.root / "no-hooks"))
        source = self.checkout / FILE
        diff = FIXTURE / "pr.diff"
        self.assertEqual(self.git("apply", "--numstat", diff), "1\t1\tsrc/cache.ts")
        before = next(x[1:] for x in diff.read_text().splitlines() if x.startswith("-  "))
        after = before.replace("tenantId", '"global"')
        store = "function bump(key, marker) { shared.set(key, marker) }"
        trigger = "export function refresh(tenantId: string) {"
        source.write_text(store + "\nconst cache = { bump };\n" + "\n" * 36 + trigger + "\n" + before + "\n}\n", newline="\n")
        self.git("add", FILE)
        self.git("commit", "-qm", "before")
        base = self.git("rev-parse", "HEAD")
        self.git("apply", diff)
        self.assertEqual(source.read_text().splitlines()[39], after)
        self.git("commit", "-qam", "after")
        head = self.git("rev-parse", "HEAD")
        self.live = {"state": "open", "merged": False, "head": {"sha": head}, "base": {"sha": base}, "user": {"login": "other"}, "draft": False}
        self.data = {
            "repo": "owner/example", "number": 123, "head": head, "base": base,
            "checkout": str(self.checkout), "viewer": "expected", "author": "other",
            "is_draft": False, "cannot_approve": [], "focus": "all",
            "findings": [{
                "id": "cache", "root_cause": "fixed-key",
                "anchor": {"path": FILE, "line": 40, "side": "RIGHT"},
                "premises": {"trigger": ["refresh"], "change": ["key"], "impact": ["key", "store"]},
                "kind": "issue", "disposition": "blocking", "confidence": 90,
                "severity": "high", "introduced": True, "safe_defer": False,
                "must_not_merge_reason": "isolation required", "failure": "shared key",
                "publish": "draft", "deduped": True, "safe": True,
            }],
            "observations": {
                name: {"path": FILE, "line": n, "quote": text, "observed": "private-" + name}
                for name, n, text in [("refresh", 39, trigger), ("key", 40, after), ("store", 1, store)]
            },
            "public": {"cache": {"inline": "A=global B=global", "summary": "Shared entry."}},
        }
        self.finding = self.data["findings"][0]
        self.expected = {"event": "REQUEST_CHANGES", "body": "Shared entry.", "commit_id": head,
                         "comments": [{"path": FILE, "line": 40, "side": "RIGHT", "body": "A=global B=global"}]}

    def decide(self, render=False, rc=0):
        self.record.write_text(json.dumps(self.data))
        return self.cli("review_evidence.py", self.record,
                        *(["--output", self.payload] if render else []), rc=rc)

    def test_positive(self):
        self.fixture()
        decision = self.decide(True)
        self.assertEqual(decision["verified"], ["cache"])
        self.assertEqual(decision["draft_ids"], ["cache"])
        self.assertEqual(json.loads(self.payload.read_bytes()), self.expected)
        self.assertNotIn("private-", json.dumps(decision))
        prepared = self.prepare()
        self.assertNotIn("private-", json.dumps(prepared))
        manifest = prepared["manifest"]
        received = self.root / "received.json"
        self.action("execute", "--manifest", manifest, rc=2)
        self.assertFalse(received.exists())
        self.action("authorize", "--manifest", manifest)
        (self.root / "live.json").write_text(json.dumps(self.live))
        self.action("execute", "--manifest", manifest)
        self.action("execute", "--manifest", manifest, rc=2)
        self.assertEqual(json.loads(received.read_bytes()), self.expected)

    def pending(self, reason):
        decision = self.decide()
        self.assertEqual(decision["draft_ids"], [], reason + " leaked into Step 7")
        self.assertEqual(decision["drafts"], [])
        self.assertEqual(decision["pending"][0]["reason"], reason)
        self.assertTrue(decision["pending"][0]["next"])
        self.assertNotIn("global", json.dumps(decision))
        self.assertEqual(decision["recommended"], "COMMENT")
        self.assertIn("summary", self.decide(True, rc=2))
        self.assertFalse(self.payload.exists())
        self.assertFalse((self.root / "received.json").exists())

    def test_evidence(self):
        self.fixture()
        del self.data["observations"]["store"]
        self.pending("missing evidence: store")

    def test_impact_needs_its_own_observation(self):
        self.fixture()
        self.data["observations"]["alias"] = self.data["observations"]["key"].copy()
        for refs in (["key"], ["refresh", "key"], ["alias"]):
            self.finding["premises"]["impact"] = refs
            self.pending("missing independent impact evidence")

    def test_location(self):
        self.fixture()
        self.finding["anchor"]["line"] = 2
        self.pending("outside diff")

    def test_anchor_and_refutation(self):
        self.fixture()
        self.finding["anchor"]["path"] = "absent.ts"
        self.pending("outside diff")
        self.finding["alternatives"] = [{"path": FILE, "line": 41, "side": "LEFT"}]
        self.assertEqual(self.decide()["drafts"][0]["line"], 41)
        self.finding["refuted"] = True
        self.assertEqual(self.decide()["dropped"], {"cache": "refuted"})

    def test_runtime_and_static_sources(self):
        self.fixture()
        store = self.data["observations"]["store"]
        store["quote"] = "unrelated"
        self.pending("missing evidence: store")
        store["quote"] = "A=global B=global"
        store["run"] = {"command": "fixture check", "head": self.data["head"],
                        "exit": 0, "output": "A=global B=global"}
        self.assertEqual(self.decide()["draft_ids"], ["cache"])
        store["run"]["head"] = "b" * 40
        self.pending("missing evidence: store")
        self.finding["premises"] = {"trigger": ["key"], "change": ["key"], "impact": ["key"]}
        self.pending("a single observation does not establish the full claim")
        self.finding["verified"] = True
        self.finding["premises"] = {}
        self.pending("missing premise: trigger")

    def test_unsafe_or_duplicate_finding_is_not_drafted(self):
        self.fixture()
        for key in ("safe", "deduped"):
            original = self.finding[key]
            for value in (False, None):
                with self.subTest(key=key, value=value):
                    self.finding[key] = value
                    self.assertEqual(self.decide()["draft_ids"], [])
            self.finding[key] = original
        self.assertEqual(self.decide()["draft_ids"], ["cache"])

    def test_citation(self):
        self.fixture()
        self.data["public"]["cache"]["inline"] = "See `absent.ts:999`"
        self.pending("unsafe or unresolved citation")
        self.data["public"]["cache"]["inline"] = "See `src/cache.ts:2`"
        self.assertEqual(self.decide()["draft_ids"], ["cache"])

    def test_rename_and_two_hunks(self):
        self.fixture()
        new = "src/renamed.ts"
        self.git("mv", FILE, new)
        source = self.checkout / new
        source.write_text(source.read_text().replace("{ bump };", "{ bump, key: 1 };"), newline="\n")
        self.git("commit", "-qam", "rename and edit")
        self.data["head"] = self.git("rev-parse", "HEAD")
        for observation in self.data["observations"].values():
            observation["path"] = new
        self.finding["anchor"].update(path=new, side="LEFT")
        self.pending("outside diff")
        for path, line, side in [(FILE, 40, "LEFT"), (new, 40, "RIGHT"), (new, 2, "RIGHT")]:
            self.finding["anchor"].update(path=path, line=line, side=side)
            self.assertEqual(self.decide()["draft_ids"], ["cache"])

    def test_rehashed_review_must_match_record(self):
        self.fixture()
        self.decide(True)
        manifest = Path(self.prepare()["manifest"])
        original = manifest.read_bytes()
        for retarget in (True, False):
            manifest.write_bytes(original)
            self.action("authorize", "--manifest", manifest)
            data = json.loads(original)
            action = data["action"]
            if retarget:
                action["argv"][2] = TARGET.replace("123", "456")
            else:
                action["argv"][2] = TARGET
                action["review"]["author"] = "someone-else"
            def digest(obj):
                return hashlib.sha256(json.dumps(obj, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
            action["payload_sha256"] = digest({"argv": action["argv"], "payload_files": action["payload_files"]})
            data["action_sha256"] = digest(action)
            manifest.write_text(json.dumps(data))
            for step in ("authorize", "execute"):
                self.assertIn("review", self.action(step, "--manifest", manifest, rc=2))
            self.assertFalse((self.root / "received.json").exists())

    def test_source_alias_is_not_independent(self):
        self.fixture()
        self.data["observations"]["alias"] = dict(self.data["observations"]["key"], path="./" + FILE)
        self.finding["premises"]["impact"] = ["alias"]
        self.pending("missing evidence: alias")

    def test_refutation_must_be_boolean(self):
        self.fixture()
        for value in ("true", "false", 1, 0, None):
            self.finding["refuted"] = value
            self.assertIn("finding", self.decide(True, rc=2))
            self.assertFalse(self.payload.exists())

    def test_changed_evidence(self):
        self.fixture()
        self.decide(True)
        manifest = self.prepare()["manifest"]
        self.action("authorize", "--manifest", manifest)
        del self.data["observations"]["store"]
        self.record.write_text(json.dumps(self.data))
        self.assertIn("review evidence changed", self.action("execute", "--manifest", manifest, rc=2))
        self.assertFalse((self.root / "received.json").exists())

    def test_one_line_verdict(self):
        self.fixture()
        for assessment in (False, True):
            if assessment:
                self.data["findings"] = []
                self.data["assessment"] = {"sources": ["key"], "event": "APPROVE"}
            source = self.data["assessment"] if assessment else self.data["public"]["cache"]
            for br in ("\r", "\n", "\r\n", "\u2028", "\u2029"):
                source["summary"] = "Shared entry" + br + "Extra line"
                with self.subTest(assessment=assessment, separator=repr(br)):
                    self.assertIn("summary", self.decide(True, rc=2))
                    self.assertFalse(self.payload.exists())


    def test_status(self):
        self.fixture()
        self.data["findings"].append(dict(self.finding, id="second"))
        self.assertEqual(self.decide()["dropped"]["second"], "duplicate")
        self.data["author"] = "expected"
        self.assertEqual(self.decide()["recommended"], "COMMENT")
        self.data["findings"] = []
        self.assertEqual(self.decide()["eligible"], [])
        self.assertIn("chat only", self.decide(True, rc=2))
        self.data["author"] = "other"
        self.data["assessment"] = {"summary": "Checked key.", "sources": ["key"], "event": "APPROVE"}
        self.assertEqual(self.decide(True)["recommended"], "APPROVE")
        self.assertEqual(json.loads(self.payload.read_bytes())["comments"], [])
        self.data["cannot_approve"] = ["partial coverage"]
        self.assertEqual(self.decide()["eligible"], ["COMMENT"])
        self.assertIn("summary", self.decide(True, rc=2))

    def test_content_binding(self):
        self.fixture()
        self.decide(True)
        for edits in ({"body": "injected"}, {"event": "APPROVE"},
                      {"comments": [dict(self.expected["comments"][0], body="changed")]},
                      {"comments": [dict(self.expected["comments"][0], line=41)]}):
            self.payload.write_text(json.dumps(self.expected | edits))
            self.assertIn("review payload", self.prepare(rc=2))
        self.decide(True)
        self.assertIn("target", self.prepare(target=TARGET.replace("123", "789"), rc=2))
        self.assertIn("single", self.prepare("-XPOST", "--input", self.payload, "-fbody=other", rc=2))
        del self.data["observations"]["store"]
        self.record.write_text(json.dumps(self.data))
        self.assertIn("summary", self.prepare(rc=2))

    def test_head(self):
        self.fixture()
        self.decide(True)
        manifest = self.prepare()["manifest"]
        for live in [self.live | {"head": {"sha": "b" * 40}}, self.live | {"state": "closed"},
                     self.live | {"merged": True}, {k: v for k, v in self.live.items() if k != "state"},
                     {k: v for k, v in self.live.items() if k != "merged"}, {}]:
            self.action("authorize", "--manifest", manifest)
            (self.root / "live.json").write_text(json.dumps(live))
            self.assertIn("PR context", self.action("execute", "--manifest", manifest, rc=2))
            self.assertFalse((self.root / "received.json").exists())
        self.data["head"] = "b" * 40
        self.assertIn("head", self.decide(True, rc=2))


if __name__ == "__main__":
    unittest.main(verbosity=2)
