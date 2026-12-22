"""Map the complete change since a published tag to individual offline XCTest methods."""
from pathlib import Path
import re

from quick_tests import offline_method, select_tests
from release import git, require


# Paths are relative to the repository. Rules overlap intentionally for shared code.
RULES = {
    "safari": r"^TiebaPureOpenIn/|/(SafariActionPayload|ExternalRoute|TiebaURL)\.",
    "backup": r"/(SavedThread|SavedThreadsView|SavedThreadMedia|LocalThreadLibrary)\.",
    "favorites": r"/(AccountThreadFavorites|ThreadFavorites|TiebaThreadStore)",
    "composer": r"/Compose/|/TiebaEmoticon",
    "typography": r"/(ReadingPreferences|ReadingSettingsView|TiebaPureTheme|AppAppearance|CapsuleLabel|MetadataLine)\.",
    "home": r"/Home/|/(RootView|ShortPullRefresh|LegacyScrollTelemetry|ThreadSummary)\.",
    "launch": r"/App/(TiebaPureApp|AppEnvironment|RootView)\.|/Resources/|/(AboutView|SettingsView)\.",
    "navigation": r"/(RootView|InteractiveNavigationPop|NavigationSourceLifecycle|ExternalRoute)\.",
    "split": r"/ReaderSplitLayout\.",
    "forum": r"/Forum(List|Hub)?/|/(Forum|ForumMapper|ForumThreadCategory|RecentForum)\.|FrsPage",
    "sign": r"/(Tieba)?ForumSign",
    "floorReply": r"/(ThreadDetailView|ContentComposerPresentation)\.|/(Tieba)?ContentSubmission",
    "thread": r"/Thread/|/(Post|ContentBlock|PostMapper|ThreadMapper|ReaderCard|ReaderStateView|OwnThreadMutationState)\.|Pb(Page|Floor)",
    "search": r"/Search/|/(TiebaSearchAPI|SearchHistory|SearchResult)\.",
    "messages": r"/Messages/|/TiebaMessageAPI\.",
    "profile": r"/(UserProfile|TiebaUserProfile|MeView|AvatarView)",
    "social": r"/(Social|TiebaSocial|FollowedUsers)",
    "auth": r"/(Auth|Login)/|/Account\.",
    "network": r"^Protos/|/Protobuf/|/Network/(FixtureTiebaAPI|TiebaAPI|TiebaAPIService)\.",
    "http": r"/Network/(TiebaEndpoint|TiebaHTTPClient|TiebaRequestBuilder|TiebaAPI|TiebaAPIService)\.",
    "storage": r"/(BrowsingHistory|LocalThreadLibrary|AppPersistence|PersistencePrimitives|SecureFilePersistence|(?:File|SwiftData)?OrderedCollectionPersistence)",
    "filter": r"/Filtering/|/Blocklist",
    "draft": r"/(File)?ContentDraft",
    "posting": r"/(Tieba)?(ContentSubmission|PostingBootstrap|SubmissionChallenge|MultipartFormData)",
    "video": r"/Video",
    "image": r"/(Image|MediaGrid|MediaPreview|AvatarView)",
    "voice": r"/VoicePlayback",
    "voiceClient": r"/VoiceAudioClient\.",
    "compatibility": r"/Compatible(UnavailableView|ValueChange)\.",
}


def feature_groups(path, edits):
    if path in ("project.yml", "TiebaPure.xcodeproj/project.pbxproj"):
        # A normal version bump must not widen every feature's test selection.
        if edits and all(re.fullmatch(r"\s*(MARKETING_VERSION|CURRENT_PROJECT_VERSION)\s*[:=]\s*[\d.]+;?\s*",
                                      line) for line in edits):
            return set()
    if path.startswith("TiebaPure.xcodeproj/") or path == "project.yml":
        return {"launch", "network", "safari"}
    if not path.startswith(("TiebaPure/", "TiebaPureOpenIn/", "Protos/")):
        return set()
    groups = {name for name, pattern in RULES.items() if re.search(pattern, path)}
    if not groups:
        groups.update(("launch", "safari"))
    if any(re.search(r"@ScaledMetric|dynamicTypeSize|preferredContentSizeCategory|\.font\(|UIFontMetrics|\.scaledFont", line)
           for line in edits):
        groups.add("typography")
    if any(re.search(r"threadFavorite|favoriteBatch|FavoriteWrite|ThreadFavorite", line) for line in edits):
        groups.add("favorites")
    if any("ReaderSplit" in line or "readerSplit" in line for line in edits):
        groups.add("split")
    return groups


def test_bodies(target, source, *, include_excluded=False):
    """Index standard XCTest methods, including multiple suites in one Swift file."""
    methods = {}
    suite = None
    lines = source.splitlines()
    for index, line in enumerate(lines):
        declaration = re.match(r"^(?:final )?(?:class|extension)\s+(\w+)", line)
        if declaration:
            suite = declaration[1]
        if line.startswith("}"):
            suite = None
        match = re.match(r"^(\s+)(?:@MainActor\s+)?func\s+(test\w+)\s*\(\s*\)", line)
        if not suite or not match:
            continue
        test = f"{target}/{suite}/{match[2]}"
        end = index
        if not line.rstrip().endswith("}"):
            while end + 1 < len(lines):
                end += 1
                if lines[end].rstrip() == match[1] + "}":
                    break
        body = lines[index:end + 1]
        if include_excluded or offline_method(test, body):
            methods[test] = body
    return methods


def changed_methods(path, before, after):
    target = path.split("/")[0]
    old, new = (test_bodies(target, text, include_excluded=True) for text in (before, after))
    changed = [test for test in new if old.get(test) != new[test]]
    if changed:
        # An edit to a tablet-only case isn't a change to a shared fixture.
        return [test for test in changed if offline_method(test, new[test])]
    # A shared fixture or setUp changed. Exercise one offline method per affected suite.
    representatives = {}
    for test in new:
        if offline_method(test, new[test]):
            representatives.setdefault(test.rsplit("/", 1)[0], test)
    return list(representatives.values())


def select_changes(base, head, extra=""):
    # Treat a move as a deletion and an addition to cover both owning features.
    fields = git("diff", "--name-status", "-z", "--no-renames", base, head, "--").rstrip("\0").split("\0")
    groups, methods = set(), []
    for status, path in zip(fields[::2], fields[1::2]):
        if path.startswith(("TiebaPureTests/", "TiebaPureUITests/")) and path.endswith(".swift"):
            if status != "D":
                before = "" if status == "A" else git("show", f"{base}:{path}")
                methods.extend(changed_methods(path, before, git("show", f"{head}:{path}")))
            continue
        edits = []
        if path in ("project.yml", "TiebaPure.xcodeproj/project.pbxproj") or (
                path.startswith("TiebaPure/") and path.endswith(".swift") and not path.endswith(".pb.swift")):
            diff = git("--literal-pathspecs", "diff", "-U0", "--no-renames", base, head, "--", path)
            edits = [line[1:] for line in diff.splitlines()
                     if line.startswith(("+", "-")) and not line.startswith(("+++", "---"))]
        groups.update(feature_groups(path, edits))
    if not groups and not methods:
        groups.add("safari")  # Packaging, version-only or documentation changes.
    tests = select_tests(",".join(sorted(groups) + methods))
    if extra.strip() not in ("", "auto"):
        additions = select_tests(extra)
        # Explicit additions must obey the same device guards as changed cases,
        # including methods without an iPad marker in their names.
        ui = {test for test in additions if test.startswith("TiebaPureUITests/")}
        if ui:
            for path in Path("TiebaPureUITests").rglob("*.swift"):
                ui.difference_update(test_bodies("TiebaPureUITests", path.read_text(encoding="utf-8")))
            require(not ui, f"无法在默认 iPhone 模拟器上运行：{sorted(ui)}")
        tests.extend(additions)
    return sorted(groups), list(dict.fromkeys(tests))


def plan(tag, extra="", summary=None):
    head = git("rev-parse", "HEAD")
    base = git("rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}")
    require(git("merge-base", base, head) == base, f"{tag} 不在当前提交历史中，无法确定回归范围")
    groups, tests = select_changes(base, head, extra)
    lines = [f"### 自动回归 · {tag} → {head[:8]}",
             f"功能组 {', '.join(groups) or '变更的测试方法'}，共 {len(tests)} 项", ""]
    lines.extend(f"- `{test}`" for test in tests)
    report = "\n".join(lines) + "\n"
    print(report)
    if summary:
        with Path(summary).open("a", encoding="utf-8") as stream:
            stream.write(report)
    return tests
