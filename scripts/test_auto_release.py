"""Regression selection and its handoff to the macOS job. No network requests."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import affected_tests
import quick_release
import release
from quick_tests import GROUPS, select_tests


class RuleTests(unittest.TestCase):
    def test_home_and_submission_routes_select_slow_ui_scenarios_without_test_edits(self):
        def selection(path):
            groups = affected_tests.feature_groups("TiebaPure/" + path + ".swift", [])
            return select_tests(",".join(groups))

        prefix = "TiebaPureUITests/TiebaPureUITests/"
        for path in ("Features/Home/HomeView", "Core/UI/ShortPullRefresh", "App/RootView"):
            tests = selection(path)
            for name in ("testHomeTabReselectDuringInFlightRefreshReturnsToTop",
                         "testHomeTabReselectWithNormalAnimations",
                         "testHomePaginationKeepsReadingPositionAcrossFiveRows",
                         "testHomeReloadsAfterReturningThroughInactivePhase"):
                self.assertIn(prefix + name, tests, path)
        sent = prefix + "testSlowSubmissionLocksEditingAndOpensNewThreadBeforeForumReload"
        for path in ("Features/Forum/ForumThreadsView", "Features/Compose/ContentComposerView",
                     "Core/Network/TiebaContentSubmission"):
            self.assertIn(sent, selection(path), path)
        self.assertEqual(select_tests("composer,forum,posting").count(sent), 1)
        self.assertNotIn(sent, selection("Core/UI/ShortPullRefresh"))

    def test_reply_navigation_selects_floor_reply(self):
        for name in ("ThreadDetailView", "ContentSubmissionCoordinator", "ContentComposerPresentation"):
            groups = affected_tests.feature_groups(f"TiebaPure/{name}.swift", [])
            self.assertIn("floorReply", groups)
        self.assertNotIn("floorReply", affected_tests.feature_groups("TiebaPure/Thread/PostRow.swift", []))

    def test_core_changes_exercise_the_implementation(self):
        expectations = {
            "Features/Voice/VoicePlaybackCoordinator": ["VoicePlaybackCoordinatorTests/testLateFirstResponseCannotReplaceSecondVoice",
                                                        "VoicePlaybackCoordinatorTests/testTogglePausesResumesAndCompletionCanReplay"],
            "Features/Voice/VoiceAudioClient": ["VoiceAudioClientTests/testClientRejectsDeclaredAndStreamedOverflow"],
            "Core/Network/TiebaHTTPClient": ["SearchAPITests/testGlobalSearchMapsReplyResultAndMedia",
                                            "MessageAPITests/testReplyMessagesPostsSignedFormToReplyMePath",
                                            "SecurityRegressionTests/testBoundedResponsePropagatesCancellation"],
            "Core/UI/ReaderSplitLayout": ["TiebaPureSmokeTests/testReaderSplitColumnWidthUsesLandscapeSpaceWithoutStarvingDetail",
                                          "TiebaPureSmokeTests/testReaderSplitThreadRoutePreservesValidatedOwnThreadDeletionTarget"],
        }
        for path, methods in expectations.items():
            with self.subTest(path=path):
                groups = affected_tests.feature_groups(f"TiebaPure/{path}.swift", [])
                selected = select_tests(",".join(groups))
                for method in methods:
                    self.assertIn("TiebaPureTests/" + method, selected)

    def test_iphone_plan_rejects_device_specific_and_guarded_ui_cases(self):
        path = "TiebaPureUITests/TiebaPureUITests.swift"
        source = Path(path).read_text(encoding="utf-8")
        for method in ("testIssue54IPadSubpostTextSelectionStaysResponsive",
                       "testIssue60IPadTitleAndMainPostSelectionStayResponsive",
                       "testPreIOS26NavigationRemainsResponsiveWithoutRecognizerOverride",
                       "testReduceMotionKeepsRefreshIndicatorStatic"):
            with self.subTest(method=method):
                modified = source.replace(f"func {method}()", f"func {method}( )")
                self.assertNotEqual(source, modified)
                self.assertEqual(affected_tests.changed_methods(path, source, modified), [])
                with self.assertRaises(ValueError):
                    select_tests(f"TiebaPureUITests/TiebaPureUITests/{method}")
        mixed = """final class ExampleTests: XCTestCase {
    func testTabletOnly() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("tablet") }
    }
    func testPhone() {}
}
"""
        self.assertEqual(affected_tests.changed_methods(path, "", mixed),
                         ["TiebaPureUITests/ExampleTests/testPhone"])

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

    def test_build_check_compares_releases_not_individual_commits(self):
        def settings(version, build):
            self.project.write_text((f"MARKETING_VERSION: {version}\nCURRENT_PROJECT_VERSION: {build}\n") * 2)

        settings("1.4.20", 64)
        self.commit()
        self.git("tag", "v1.4.20")
        settings("1.4.21", 65)
        self.commit()
        self.git("tag", "v1.4.21-rc.1")
        self.saved.write_text("let count = 3")
        self.commit()
        release.check_build_range("HEAD^", "HEAD")
        self.git("tag", "v1.4.21")
        release.check_build_range("v1.4.20", "HEAD")
        Path("README.md").write_text("说明")
        self.commit()
        release.check_build_range("v1.4.20", "HEAD")
        self.saved.write_text("let count = 4")
        self.commit()
        with self.assertRaisesRegex(ValueError, "升级"):
            release.check_build_range("v1.4.20", "HEAD")
        for version, build in [("1.4.22", 65), ("1.4.21", 66)]:
            settings(version, build)
            self.commit()
            with self.assertRaisesRegex(ValueError, "构建号"):
                release.check_build_range("v1.4.21", "HEAD")

    def test_beta_and_rc_tags_do_not_truncate_notes(self):
        for note, tag in [("恢复备份", "v1.4.20-beta"), ("改进语音", "v1.4.20-rc.1"),
                          ("完善分屏", "v1.4.20")]:
            self.saved.write_text(note)
            self.git("commit", "-qam", "更新：" + note)
            self.git("tag", tag)
        notes = release.release_notes("1.4.20", "64", "HEAD", "0" * 64)
        self.assertIn("v1.4.19...v1.4.20", notes)
        self.assertIn("- 恢复备份\n- 改进语音\n- 完善分屏", notes)

    def test_ordinary_and_quick_ci_both_accept_a_workflow_only_commit(self):
        Path("README.md").write_text("说明")
        self.commit()
        head = release.git("rev-parse", "HEAD")
        tag_sha = release.git("rev-parse", "v1.4.19")
        existing = {"tag_name": "v1.4.19"}
        endpoints = {"commits/main": {"sha": head}, "releases/tags/v1.4.19": existing}
        with patch("release.project_version", return_value=("1.4.19", "63")), \
                patch("release.api", side_effect=endpoints.get), patch("release.verify") as verify:
            release.run("publish", Path("build"))
            verify.assert_called_once_with(existing, "1.4.19", "63", tag_sha)
            self.assertFalse(quick_release.preflight("publish"))
            self.assertEqual(verify.call_count, 2)
            verify.assert_called_with(existing, "1.4.19", "63", tag_sha)
            self.saved.write_text("let count = 2")
            self.commit()
            endpoints["commits/main"]["sha"] = release.git("rev-parse", "HEAD")
            with self.assertRaisesRegex(ValueError, "升级"):
                release.run("publish", Path("build"))
            with self.assertRaisesRegex(ValueError, "升级"):
                quick_release.preflight("publish")
            self.assertEqual(verify.call_count, 2)
            self.assertFalse(quick_release.preflight("verify"))
            verify.assert_called_with(existing, "1.4.19", "63", tag_sha)
            with self.assertRaisesRegex(ValueError, "升级"):
                quick_release.preflight("dry-run")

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

    def test_extra_methods_cannot_reintroduce_a_tablet_only_case(self):
        path = Path("TiebaPureUITests/ExampleTests.swift")
        path.parent.mkdir()
        path.write_text("""final class ExampleTests: XCTestCase {
    func testTablet() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("tablet") }
    }
    func testPhone() {}
}
""")
        self.commit()
        suite = "TiebaPureUITests/ExampleTests/"
        with self.assertRaisesRegex(ValueError, "iPhone"):
            affected_tests.select_changes("v1.4.19", "HEAD", suite + "testTablet")
        self.assertEqual(affected_tests.select_changes("v1.4.19", "HEAD", suite + "testPhone")[1],
                         [suite + "testPhone"])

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
                    patch("release.api", return_value={"tag_name": "v1.4.19"}), \
                    patch("release.current_target", return_value=("1.4.20", "64", "HEAD")), \
                    patch("release.check_version", return_value=(False, "v1.4.19")), \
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
                self.assertEqual(values["test_key"], quick_release.test_key(GROUPS["backup"]))

    def test_unrelated_baseline_is_rejected(self):
        with patch("affected_tests.git", side_effect=["head", "base", "different"]):
            with self.assertRaisesRegex(ValueError, "历史"):
                affected_tests.plan("v1.4.19")
