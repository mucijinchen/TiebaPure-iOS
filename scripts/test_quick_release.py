import os
from pathlib import Path
import re
import unittest
from unittest.mock import patch

import quick_release as quick
import quick_tests


class SelectionTests(unittest.TestCase):
    def test_presets_point_to_project_methods_and_are_deduplicated(self):
        for group, tests in quick_tests.GROUPS.items():
            self.assertEqual(quick_tests.select_tests(f"{group},{tests[0]} {group}"), tests)
            for test in tests:
                target, suite, method = test.split("/")
                source = (Path(target) / f"{suite}.swift").read_text(encoding="utf-8")
                self.assertRegex(source, rf"\bfunc\s+{re.escape(method)}\s*\(")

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


class GateTests(unittest.TestCase):
    def setUp(self):
        self.head = "a" * 40
        self.source = "b" * 40
        self.endpoints = {"commits/main": {"sha": self.head},
                          "releases/latest": {"tag_name": "v1.4.18"}}
        self.git = self.mock("git", side_effect=lambda cmd, *args: {
            "rev-parse": self.source if "--verify" in args else self.head,
            "diff": "", "merge-base": self.source,
        }[cmd])
        self.mock("api", side_effect=self.endpoints.get)
        self.version = self.mock("release.project_version", side_effect=lambda ref=None:
                                 ("1.4.18", "62") if ref else ("1.4.19", "63"))
        self.verify = self.mock("release.verify")
        self.publish = self.mock("release.run")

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
        self.assertTrue(quick.preflight("dry-run", "safari"))
        self.verify.side_effect = ValueError("附件损坏")
        with self.assertRaisesRegex(ValueError, "附件损坏"):
            quick.preflight("publish", "backup")
        self.publish.assert_not_called()

    def test_new_version_needs_related_tests_and_explicit_publish(self):
        self.assertTrue(quick.preflight("publish", "safari,backup"))
        for mode in ("verify", "dry-run"):
            with self.assertRaises(ValueError):
                self.run_publish_job(mode)
        with self.assertRaises(ValueError):
            quick.preflight("publish", "")
        with self.assertRaises(ValueError):
            quick.preflight("verify", "safari")
        self.publish.assert_not_called()
        self.run_publish_job()
        self.publish.assert_called_once_with("publish", Path("build"))

    def test_another_run_wins_during_build(self):
        self.assertTrue(quick.preflight("publish", "safari"))
        self.endpoints["releases/tags/v1.4.19"] = {"tag_name": "v1.4.19"}
        self.run_publish_job()
        self.verify.assert_called_once()
        self.publish.assert_not_called()

    def test_reject_moved_main_or_orphan_tag_or_reused_build(self):
        for path, value in [("commits/main", {"sha": self.source}),
                            ("git/ref/tags/v1.4.19", {"ref": "refs/tags/v1.4.19"}),
                            ("releases/latest", None)]:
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
