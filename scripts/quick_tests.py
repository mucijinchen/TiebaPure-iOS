"""Run only the requested offline XCTest methods and check the actual result bundle."""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from release import require


GROUPS = {
    "safari": [
        "TiebaPureTests/TiebaURLTests/testSafariActionPayloadMapsPreprocessedPageIntoValidatedDeepLink",
    ],
    "backup": [
        "TiebaPureTests/SavedThreadTests/testEmptyReplacementCannotEraseLocalThreads",
        "TiebaPureTests/SavedThreadTests/testBackupImportAndUpdateCountRoundTrip",
        "TiebaPureTests/SavedThreadTests/testReplacementPreviewMatchesCommittedChangesAndCountsOverlapOnce",
        "TiebaPureTests/SavedThreadTests/testReplacementRejectsStalePreviewEvenWhenCountsMatch",
    ],
    "favorites": [
        "TiebaPureTests/AccountThreadFavoritesTests/testFavoritePageDeduplicatesWithinAndAcrossPages",
        "TiebaPureTests/AccountThreadFavoritesTests/testRequestFieldsCarryCredentialsAndPaging",
        "TiebaPureUITests/TiebaPureUITests/testThreadFavoritesFilterBatchDeleteKeepsHiddenFavorites",
    ],
    "composer": [
        "TiebaPureTests/ContentComposerPolicyTests/testEmoticonGridFitsScaledButtonsAndPreservesTouchTargets",
        "TiebaPureTests/ContentComposerPolicyTests/testEmoticonInsertionSeparatesTokenFromExistingText",
        "TiebaPureUITests/TiebaPureUITests/testComposerEmoticonGrowsAndInsertsAtAccessibilitySize",
    ],
    "typography": [
        "TiebaPureTests/CrossVersionStateRegressionTests/testReaderFontSizeAndDynamicTypeScalingAreMonotonic",
        "TiebaPureUITests/TiebaPureUITests/testAccessibilityTextOpensThreadFromHome",
    ],
    "home": [
        "TiebaPureTests/TiebaPureSmokeTests/testHomeFeedRefreshPrependsIncomingThreadsAndKeepsOlderThreads",
        "TiebaPureTests/TiebaPureSmokeTests/testHomeRefreshAnimationPolicySupportsUITestTimingAndAnimationOverrides",
        "TiebaPureUITests/TiebaPureUITests/testHomeTabReselectWithNormalAnimations",
    ],
}


def select_tests(selection):
    tests = []
    for item in re.split(r"[,\s]+", selection.strip()):
        for test in GROUPS.get(item, [item]):
            require(re.fullmatch(r"TiebaPure(?:UI)?Tests/[A-Za-z_]\w*/test\w+", test, re.ASCII)
                    and "/AnonymousLiveSmokeTests/" not in test and "/testLive" not in test
                    and "/testIPad" not in test, "请指定有效的离线 iPhone 回归测试组或单个测试方法")
            tests.append(test)
    return list(dict.fromkeys(tests))


def check_results(nodes, requested):
    def cases(children):
        for node in children:
            if node["nodeType"] == "Test Case":
                name = "/".join(node["nodeIdentifierURL"].split("/")[-3:]).removesuffix("()")
                require(node["result"] == "Passed", f"{name} 未通过")
                yield name
            else:
                yield from cases(node.get("children", []))

    passed = sorted(cases(nodes))
    require(passed == sorted(requested), f"实际通过用例与指定范围不符：{passed}，预期 {requested}")
    print(f"已通过 {len(passed)} 项指定回归测试")


def run():
    tests = select_tests(os.environ["REGRESSION_TESTS"])
    with tempfile.TemporaryDirectory() as tmp:
        result = str(Path(tmp) / "quick.xcresult")
        subprocess.run([
            "xcodebuild", "-project", "TiebaPure.xcodeproj", "-scheme", "TiebaPure",
            "-configuration", "Debug", "-derivedDataPath", os.environ["DERIVED_DATA"],
            "-destination", "platform=iOS Simulator,id=" + os.environ["SIMULATOR_UDID"],
            "-onlyUsePackageVersionsFromResolvedFile", "-parallel-testing-enabled", "NO",
            "-resultBundlePath", result, "test", *["-only-testing:" + test for test in tests],
        ], check=True)
        report = subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", "tests",
                                          "--path", result, "--compact"])
        check_results(json.loads(report)["testNodes"], tests)


if __name__ == "__main__":
    run()
