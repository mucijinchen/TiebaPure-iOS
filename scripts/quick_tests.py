"""Run the resolved offline XCTest methods and check the actual result bundle."""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from release import require


SUBMISSION_NAVIGATION = "TiebaPureUITests/TiebaPureUITests/testSlowSubmissionLocksEditingAndOpensNewThreadBeforeForumReload"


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
        SUBMISSION_NAVIGATION,
        "TiebaPureTests/ContentComposerPolicyTests/testEmoticonGridFitsScaledButtonsAndPreservesTouchTargets",
        "TiebaPureTests/ContentComposerPolicyTests/testEmoticonInsertionSeparatesTokenFromExistingText",
        "TiebaPureUITests/TiebaPureUITests/testComposerEmoticonGrowsAndInsertsAtAccessibilitySize",
    ],
    "typography": [
        "TiebaPureTests/CrossVersionStateRegressionTests/testReaderFontSizeAndDynamicTypeScalingAreMonotonic",
        "TiebaPureUITests/TiebaPureUITests/testAccessibilityTextOpensThreadFromHome",
    ],
    "home": [
        "TiebaPureUITests/TiebaPureUITests/testHomePaginationKeepsReadingPositionAcrossFiveRows",
        "TiebaPureUITests/TiebaPureUITests/testHomeTabReselectDuringInFlightRefreshReturnsToTop",
        "TiebaPureUITests/TiebaPureUITests/testHomeReloadsAfterReturningThroughInactivePhase",
        "TiebaPureUITests/TiebaPureUITests/testHomeTabReselectFromDetailOnlyReturnsToFeed",
        "TiebaPureUITests/TiebaPureUITests/testHomeTabReselectFromSearchOnlyReturnsToFeed",
        "TiebaPureTests/TiebaPureSmokeTests/testHomeFeedPaginationAppendsOnlyUnseenThreads",
        "TiebaPureTests/TiebaPureSmokeTests/testPaginationKeepsPostsBeyondRefreshLimitAndSkipsRepeatsInPageOrder",
        "TiebaPureTests/TiebaPureSmokeTests/testHomeFeedRefreshPrependsIncomingThreadsAndKeepsOlderThreads",
        "TiebaPureTests/TiebaPureSmokeTests/testHomeRefreshAnimationPolicySupportsUITestTimingAndAnimationOverrides",
        "TiebaPureUITests/TiebaPureUITests/testHomeTabReselectWithNormalAnimations",
    ],
    "launch": [
        "TiebaPureUITests/TiebaPureUITests/testLaunchShowsHomeWithoutLoginAndRootTabs",
    ],
    "compatibility": [
        "TiebaPureTests/CompatibleUIFoundationTests/testInitialAppearanceReportsCurrentValueAsOldAndNew",
        "TiebaPureTests/CompatibleUIFoundationTests/testUpdateSuppressesEqualValuesAndRetainsOldNewOrdering",
    ],
    "navigation": [
        "TiebaPureTests/HomeNavigationTests/testHomeReselectIsHandledBeforeNativeNavigationCanChange",
        "TiebaPureTests/NavigationSourceLifecycleTests/testLocalDestinationKeepsSourceAliveUntilItReappears",
    ],
    "split": [
        "TiebaPureTests/TiebaPureSmokeTests/testReaderSplitColumnWidthUsesLandscapeSpaceWithoutStarvingDetail",
        "TiebaPureTests/TiebaPureSmokeTests/testReaderSplitColumnWidthChangesContinuouslyAndPreservesNarrowDetail",
        "TiebaPureTests/TiebaPureSmokeTests/testReaderSplitThreadRoutePreservesValidatedOwnThreadDeletionTarget",
    ],
    "forum": [
        SUBMISSION_NAVIGATION,
        "TiebaPureTests/TiebaPureSmokeTests/testForumThreadsRequestKeySeparatesAccountForumCategoryAndPage",
        "TiebaPureTests/SearchAPITests/testForumCategoryProtobufRequestEncodesFirstPageAndPaginationFields",
        "TiebaPureUITests/TiebaPureUITests/testForumLatestMenuSwitchesReplyPublishAndFeaturedCategories",
    ],
    "sign": [
        "TiebaPureTests/ForumSignTests/testSignFieldsCarryCredentialsForumAndTBS",
        "TiebaPureTests/ForumSignTests/testAlreadySignedCodeIsAnOutcomeNotAFailure",
    ],
    "floorReply": [
        "TiebaPureUITests/TiebaPureUITests/testLoggedInUserCanReplyToFloorAndReturnsToUpdatedSubpostList",
    ],
    "thread": [
        "TiebaPureTests/ThreadPageMainPostPolicyTests/testLaterPageKeepsAlreadyLoadedMainPost",
        "TiebaPureTests/ContentMappingTests/testThreadPageKeepsFirstFloorPostAsMainPost",
        "TiebaPureUITests/TiebaPureUITests/testThreadRecoversMainPostBeforeShowingReplies",
    ],
    "search": [
        "TiebaPureTests/SearchAPITests/testGlobalSearchMapsReplyResultAndMedia",
        "TiebaPureTests/StateRegressionTests/testSearchHistoryPersistsDeduplicatesLimitsAndDeletes",
        "TiebaPureUITests/TiebaPureUITests/testSearchResultRoutesToMatchedReply",
    ],
    "messages": [
        "TiebaPureTests/MessageAPITests/testReplyMessagesPostsSignedFormToReplyMePath",
        "TiebaPureTests/MessageAPITests/testAtMessagesPostsToAtMePathAndMapsAtList",
    ],
    "profile": [
        "TiebaPureTests/UserProfileTests/testProfileRequestUsesCurrentUserShapeForOwnProfile",
        "TiebaPureTests/UserProfileTests/testProfileRequestUsesGuestTargetForAnotherUser",
        "TiebaPureUITests/TiebaPureUITests/testThreadAuthorOpensPublicUserProfile",
    ],
    "social": [
        "TiebaPureTests/SocialRelationshipStateTests/testUserStateMatchesIDAndPortraitAliasesAndCanBeResetPerAccount",
        "TiebaPureUITests/TiebaPureUITests/testLoggedInUserCanToggleProfileFollowState",
    ],
    "auth": [
        "TiebaPureTests/AuthSessionTests/testMemoryAccountStoreSavesLoadsAndClearsOneAccount",
        "TiebaPureTests/SessionExpirationMonitorTests/testHandlingPolicyRequiresCurrentSessionAndDeduplicates",
    ],
    "network": [
        "TiebaPureTests/FixtureDecodingTests/testHandCraftedThreadPageWireBytesDecodeAndMapToDomain",
        "TiebaPureTests/FixtureDecodingTests/testHandCraftedPersonalizedWireBytesDecodeThreadAndAuthor",
        "TiebaPureTests/FixtureDecodingTests/testRequestSchemasPreserveFieldNumbersWireTypesAndPresence",
    ],
    "http": [
        "TiebaPureTests/SearchAPITests/testGlobalSearchMapsReplyResultAndMedia",
        "TiebaPureTests/MessageAPITests/testReplyMessagesPostsSignedFormToReplyMePath",
        "TiebaPureTests/MultipartFormDataTests/testRequestBuilderAddsSTokenAndSerializedProtobuf",
        "TiebaPureTests/SecurityRegressionTests/testBoundedResponseRejectsDeclaredOverflow",
        "TiebaPureTests/SecurityRegressionTests/testBoundedResponseRejectsAccumulatedOverflowWithoutDeclaredLength",
        "TiebaPureTests/SecurityRegressionTests/testBoundedResponsePropagatesCancellation",
    ],
    "storage": [
        "TiebaPureTests/FileOrderedCollectionPersistenceTests/testAdaptersPersistIndependentOrderedSnapshotsAcrossReopen",
        "TiebaPureTests/StateRegressionTests/testBrowsingHistoryPersistsDeduplicatesLimitsAndDeletes",
        "TiebaPureTests/StateRegressionTests/testLocalThreadLibraryPersistsReadingPositions",
    ],
    "filter": [
        "TiebaPureTests/ContentFilterTests/testFilterDropsLiveThreadButKeepsVideoThread",
        "TiebaPureUITests/TiebaPureUITests/testThreadMainPostBlocklistShowsExplicitBlockedStateInsteadOfReplies",
    ],
    "draft": [
        "TiebaPureTests/ContentDraftTests/testDraftsAreIsolatedByAccountAndTarget",
        "TiebaPureTests/ContentDraftTests/testAsyncDraftPathRoundTripsAttachments",
    ],
    "posting": [
        SUBMISSION_NAVIGATION,
        "TiebaPureTests/ContentSubmissionCoordinatorTests/testFixtureNewThreadMatchingComposerRequestCompletesAndIsVisible",
        "TiebaPureTests/ContentSubmissionCoordinatorTests/testIdenticalConcurrentSubmissionsShareOneNetworkWrite",
        "TiebaPureUITests/TiebaPureUITests/testLoggedInUserCanAcknowledgeComposeRiskSaveDraftAndPublishThread",
    ],
    "video": [
        "TiebaPureTests/VideoPreviewTests/testPlaybackStartsOnlyAfterPresentationAndStopsForDismissal",
        "TiebaPureTests/VideoAudioSessionTests/testMoviePlaybackIgnoresSilentSwitchAndRestoresHostConfiguration",
    ],
    "image": [
        "TiebaPureTests/ContentMappingTests/testMapsImageContentSizeAndOriginalURL",
        "TiebaPureUITests/TiebaPureUITests/testFullScreenImageOffersDownloadAndTapReturnsToSource",
    ],
    "voice": [
        "TiebaPureTests/VoicePlaybackCoordinatorTests/testTogglePausesResumesAndCompletionCanReplay",
        "TiebaPureTests/VoicePlaybackCoordinatorTests/testLateFirstResponseCannotReplaceSecondVoice",
        "TiebaPureTests/VoicePlaybackCoordinatorTests/testBackgroundCancelsLoadingAndLateResponseCannotStartPlayback",
        "TiebaPureTests/VoicePlaybackControlTests/testIdlePresentationUsesFixtureDurationAndRequiresExplicitTap",
        "TiebaPureTests/VoicePlaybackControlTests/testLoadingPresentationExposesBoundedPercentageAndDisablesDuplicateTap",
    ],
    "voiceClient": [
        "TiebaPureTests/VoiceAudioClientTests/testClientAcceptsAudioAndOctetStreamMIMETypes",
        "TiebaPureTests/VoiceAudioClientTests/testClientRejectsDeclaredAndStreamedOverflow",
        "TiebaPureTests/VoiceAudioClientTests/testClientRejectsBadStatusAndEmptyAudio",
    ],
}


def offline_method(test, body=()):
    if not re.fullmatch(r"TiebaPure(?:UI)?Tests/[A-Za-z_]\w*/test\w+", test, re.ASCII):
        return False
    if "/AnonymousLiveSmokeTests/" in test or "/testLive" in test or "ipad" in test.lower():
        return False
    # The quick runner is a stock iPhone on iOS 26. Dedicated UI configurations
    # stay in their own jobs. Never turn a skip into a pass in check_results.
    if test.startswith("TiebaPureUITests/"):
        if "/testPreIOS26" in test or "/testReduceMotion" in test:
            return False
        code = "\n".join(body)
        if "XCTSkip" in code and re.search(r"userInterfaceIdiom|\.pad\b|isReduceMotionEnabled|#unavailable", code):
            return False
    return True


def select_tests(selection):
    tests = []
    for item in re.split(r"[,\s]+", selection.strip()):
        for test in GROUPS.get(item, [item]):
            require(offline_method(test), "请指定有效的离线 iPhone 回归测试组或单个测试方法")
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
