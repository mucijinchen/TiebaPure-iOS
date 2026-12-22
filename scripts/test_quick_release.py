import os
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

import quick_release as quick
import quick_tests


class SelectionTests(unittest.TestCase):
    def test_rejects_empty_suite_live_and_extra_flags(self):
        for selection in ("", "TiebaPureTests", "TiebaPureTests/SavedThreadTests",
                          "TiebaPureTests/AnonymousLiveSmokeTests/testExample",
                          "TiebaPureUITests/TiebaPureUITests/testLiveAccountContentLifecycle",
                          "safari,-only-testing:TiebaPureTests", "safari;echo"):
            with self.subTest(selection=selection), self.assertRaises(ValueError):
                quick_tests.select_tests(selection)

    def test_only_exact_passed_methods_count(self):
        tests = quick_tests.select_tests("safari")
        case = dict(nodeType="Test Case", nodeIdentifierURL="test://app/plan/" + tests[0], result="Passed")
        quick_tests.check_results([dict(nodeType="Test Suite", children=[case])], tests)
        for results in ([], [case, case], [dict(case, result="Skipped")], [dict(case, result="Failed")],
                        [dict(case, nodeIdentifierURL="test://app/plan/other")]):
            with self.assertRaises(ValueError):
                quick_tests.check_results(results, tests)


class RetryTests(unittest.TestCase):
    def test_retry_only_reuses_verified_step_with_same_run_commit_and_plan(self):
        key = quick.test_key(["a", "b"])
        job = dict(name="build", run_id=8, run_attempt=1, head_sha="sha",
                   steps=[dict(name="XCTest " + key, conclusion="success")])
        with patch("release.api", return_value={"jobs": [job]}) as api:
            self.assertFalse(quick.passed_before(8, 1, "sha", key))
            api.assert_not_called()
            self.assertTrue(quick.passed_before(8, 2, "sha", key))
            self.assertFalse(quick.passed_before(9, 2, "sha", key))
            self.assertFalse(quick.passed_before(8, 2, "other", key))
            self.assertFalse(quick.passed_before(8, 2, "sha", quick.test_key(["a"])))
            for status in ("failure", "cancelled", "skipped", None):
                job["steps"][0]["conclusion"] = status
                self.assertFalse(quick.passed_before(8, 2, "sha", key))
            api.side_effect = TimeoutError()
            self.assertFalse(quick.passed_before(8, 2, "sha", key))

    def test_runner_rechecks_main_and_preflight_output_before_compilation(self):
        with tempfile.TemporaryDirectory() as tmp, patch("release.git", return_value="sha"), \
                patch("release.api", return_value={"sha": "sha"}) as api:
            result = Path(tmp) / "out"
            env = dict(GITHUB_SHA="sha", GITHUB_RUN_ID="7", GITHUB_RUN_ATTEMPT="1",
                       REGRESSION_TESTS="a,b", TEST_KEY=quick.test_key(["a", "b"]), GITHUB_OUTPUT=str(result))
            with patch.dict(os.environ, env):
                quick.resume()
                self.assertEqual(result.read_text(), "reuse=false\n")
                with patch.dict(os.environ, REGRESSION_TESTS="a"), self.assertRaisesRegex(ValueError, "清单"):
                    quick.resume()
                api.return_value = {"sha": "other"}
                with self.assertRaisesRegex(ValueError, "更新"):
                    quick.resume()


class GateTests(unittest.TestCase):
    def setUp(self):
        self.head = "a" * 40
        self.source = "b" * 40
        self.endpoints = {"commits/main": {"sha": self.head},
                          "releases/latest": {"tag_name": "v1.4.18"}}
        self.git = self.mock("release.git", side_effect=lambda cmd, *args: {
            "rev-parse": self.source if "--verify" in args else self.head,
            "diff": "", "merge-base": self.source,
        }[cmd])
        self.mock("release.api", side_effect=self.endpoints.get)
        self.version = self.mock("release.project_version", side_effect=lambda ref=None:
                                 ("1.4.18", "62") if ref else ("1.4.19", "63"))
        self.verify = self.mock("release.verify")
        self.publish = self.mock("release.publish_new")
        self.plan = self.mock("plan", return_value=quick_tests.GROUPS["safari"])

    def mock(self, name, **kwargs):
        p = patch("quick_release." + name, **kwargs)
        self.addCleanup(p.stop)
        return p.start()

    def run_publish_job(self, mode="publish"):
        with patch.dict(os.environ, RELEASE_MODE=mode), patch("sys.argv", ["quick_release.py", "publish"]):
            quick.main()

    def test_published_tag_after_workflow_only_change_is_verified_before_skipping(self):
        existing = {"tag_name": "v1.4.19"}
        self.endpoints["releases/tags/v1.4.19"] = existing
        for mode in ("verify", "publish"):
            self.assertFalse(quick.preflight(mode, ""))
            self.verify.assert_called_with(existing, "1.4.19", "63", self.source)
        self.plan.assert_not_called()
        self.assertTrue(quick.preflight("dry-run"))
        self.assertEqual(self.plan.call_args.args[:2], ("v1.4.19", ""))
        self.verify.side_effect = ValueError("附件损坏")
        with self.assertRaisesRegex(ValueError, "附件损坏"):
            quick.preflight("publish", "backup")
        self.publish.assert_not_called()

    def test_new_version_defaults_to_auto_and_needs_explicit_publish(self):
        self.assertEqual(quick.preflight("publish"), quick_tests.GROUPS["safari"])
        self.assertEqual(self.plan.call_args.args[:2], ("v1.4.18", ""))
        self.assertFalse(quick.preflight("plan"))
        for mode in ("verify", "plan", "dry-run"):
            with self.assertRaises(ValueError):
                self.run_publish_job(mode)
        self.plan.return_value = []
        with self.assertRaisesRegex(ValueError, "范围为空"):
            quick.preflight("publish", "")
        with self.assertRaises(ValueError):
            quick.preflight("verify", "safari")
        self.publish.assert_not_called()
        self.run_publish_job()
        self.publish.assert_called_once_with(Path("build"), "1.4.19", "63", self.head, "v1.4.18")

    def test_another_run_wins_during_build(self):
        self.assertTrue(quick.preflight("publish", "safari"))
        self.endpoints["releases/tags/v1.4.19"] = {"tag_name": "v1.4.19"}
        self.run_publish_job()
        self.verify.assert_called_once()
        self.publish.assert_not_called()

    def test_reject_moved_main_or_orphan_tag_or_reused_build(self):
        for path, value in [("commits/main", {"sha": self.source}),
                            ("git/ref/tags/v1.4.19", {"ref": "refs/tags/v1.4.19"}),
                            ("releases/latest", None),
                            ("releases/latest", {"tag_name": "v1.4.19-beta"}),
                            ("releases/latest", {"tag_name": "v1.4.18", "prerelease": True})]:
            with patch.dict(self.endpoints, {path: value}), self.assertRaises(ValueError):
                self.run_publish_job()
        self.version.side_effect = [("1.4.19", "62"), ("1.4.18", "62")]
        with self.assertRaisesRegex(ValueError, "构建号"):
            self.run_publish_job()
        self.publish.assert_not_called()

    def test_changes_to_app_under_published_version_are_blocked(self):
        self.endpoints["releases/tags/v1.4.19"] = {"tag_name": "v1.4.19"}
        self.git.side_effect = [self.head, self.source, self.source, "TiebaPureOpenIn/Action.swift"]
        with self.assertRaisesRegex(ValueError, "升级"):
            self.run_publish_job()
        self.publish.assert_not_called()


if __name__ == "__main__":
    unittest.main()
