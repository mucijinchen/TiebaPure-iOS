"""Regression selection and its handoff to the macOS job. No network requests."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import affected_tests
import quick_release
from quick_tests import GROUPS, select_tests


class RuleTests(unittest.TestCase):
    def test_every_preset_is_an_offline_method_in_its_actual_suite(self):
        known = {}
        for target in ("TiebaPureTests", "TiebaPureUITests"):
            for path in Path(target).rglob("*.swift"):
                known.update(affected_tests.test_bodies(target, path.read_text(encoding="utf-8")))
        self.assertEqual(set(affected_tests.RULES), set(GROUPS))
        for group, methods in GROUPS.items():
            self.assertTrue(methods, group)
            self.assertEqual(select_tests(f"{group},{methods[0]} {group}"), methods)
            self.assertFalse(set(methods) - known.keys(), group)

    def test_feature_and_cross_cutting_rules(self):
        for path, group in [("Features/Settings/SavedThreadsView", "backup"),
                            ("Features/Profile/AccountThreadFavoritesLoader", "favorites"),
                            ("Features/Home/HomeView", "home"), ("Features/Media/VideoPlayerView", "video"),
                            ("Core/Auth/AccountStore", "auth"), ("Core/Network/TiebaSearchAPI", "search"),
                            ("Features/Voice/VoicePlaybackCoordinator", "voice")]:
            self.assertEqual(affected_tests.feature_groups(f"TiebaPure/{path}.swift", []), {group})
        self.assertEqual(affected_tests.feature_groups("TiebaPure/Features/Compose/ContentComposerView.swift",
                                                      ["@ScaledMetric private var size = 44"]),
                         {"composer", "typography"})
        self.assertEqual(affected_tests.feature_groups("TiebaPureOpenIn/OpenInTiebaPure.js", []), {"safari"})
        self.assertIn("network", affected_tests.feature_groups("Protos/Page.proto", []))
        self.assertEqual(affected_tests.feature_groups("TiebaPure/Features/New/Unknown.swift", []),
                         {"launch", "safari"})

    def test_excludes_live_and_ipad_suites_while_including_new_methods(self):
        source = """final class UserProfileMutationTests: XCTestCase {
    func testOffline() {}
    func testLiveDeleteExactOwnThread() {}
    func testIPadLayout() {}
}
final class AnonymousLiveSmokeTests: XCTestCase {
    func testAnonymous() {}
}
"""
        self.assertEqual(affected_tests.changed_methods("TiebaPureTests/Various.swift", "", source),
                         ["TiebaPureTests/UserProfileMutationTests/testOffline"])


class RangeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(tmp.name)
        self.git("init", "-q")
        self.saved = Path("TiebaPure/Domain/Models/SavedThread.swift")
        self.saved.parent.mkdir(parents=True)
        self.saved.write_text("let count = 1")
        self.project = Path("project.yml")
        self.project.write_text("MARKETING_VERSION: 1.4.19\nCURRENT_PROJECT_VERSION: 63\n")
        self.commit()
        self.git("tag", "v1.4.19")

    @staticmethod
    def git(*args):
        subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", *args],
                       check=True)

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")

    def test_full_range_including_rename_and_version_only_final_commit(self):
        new = Path("TiebaPure/Features/Compose/ContentComposerView.swift")
        new.parent.mkdir(parents=True)
        self.saved.rename(new)
        self.commit()
        self.git("tag", "v1.4.20-beta")
        self.project.write_text("MARKETING_VERSION: 1.4.20\nCURRENT_PROJECT_VERSION: 64\n")
        self.commit()
        groups, methods = affected_tests.select_changes("v1.4.19", "HEAD", "backup,safari")
        self.assertEqual(groups, ["backup", "composer"])
        self.assertEqual(methods, select_tests("backup,composer,safari"))
        with self.assertRaises(ValueError):
            affected_tests.select_changes("v1.4.19", "HEAD", "-only-testing:TiebaPureTests")

    def test_only_edited_test_methods_not_every_test_in_the_file(self):
        path = Path("TiebaPureTests/ExampleTests.swift")
        path.parent.mkdir()
        path.write_text("""final class ExampleTests: XCTestCase {
    func testStays() {}
    func testEdit() {
        check(1)
    }
}
""")
        self.commit()
        path.write_text(path.read_text().replace("check(1)", "check(2)"))
        self.commit()
        self.assertEqual(affected_tests.select_changes("HEAD^", "HEAD")[1],
                         ["TiebaPureTests/ExampleTests/testEdit"])

    def test_version_only_and_non_version_project_changes(self):
        self.project.write_text("MARKETING_VERSION: 1.4.20\nCURRENT_PROJECT_VERSION: 64\n")
        self.commit()
        self.assertEqual(affected_tests.select_changes("v1.4.19", "HEAD")[1], GROUPS["safari"])
        self.project.write_text("IPHONEOS_DEPLOYMENT_TARGET: 17.0\n")
        self.commit()
        self.assertIn("launch", affected_tests.select_changes("v1.4.19", "HEAD")[0])

    def test_planning_is_read_only_and_build_receives_the_same_resolved_methods(self):
        self.saved.write_text("let count = 2")
        self.commit()
        output = Path("output")
        summary = Path("summary")
        for mode in ("plan", "dry-run", "publish"):
            output.write_text("")
            summary.write_text("")
            with patch.dict(os.environ, RELEASE_MODE=mode, EXTRA_TESTS="", GITHUB_OUTPUT=str(output),
                            GITHUB_STEP_SUMMARY=str(summary)), patch("sys.argv", ["quick_release.py", "preflight"]), \
                    patch("quick_release.api", return_value={"tag_name": "v1.4.19"}), \
                    patch("quick_release.check_version", return_value=(False, "v1.4.19")), \
                    patch("quick_release.release.run") as publish:
                quick_release.main()
            publish.assert_not_called()
            self.assertIn("v1.4.19", summary.read_text())
            self.assertIn(GROUPS["backup"][0], summary.read_text())
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
            if mode == "plan":
                self.assertEqual(values, {"build": "false", "tests": ""})
            else:
                self.assertEqual(values["build"], "true")
                self.assertEqual(select_tests(values["tests"]), GROUPS["backup"])

    def test_unrelated_baseline_is_rejected(self):
        with patch("affected_tests.git", side_effect=["head", "base", "different"]):
            with self.assertRaisesRegex(ValueError, "历史"):
                affected_tests.plan("v1.4.19")
