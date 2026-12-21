"""Gate the manual workflow before allocating a Mac and again before publication."""
import os
from pathlib import Path
import re
import sys

import release
from affected_tests import plan
from release import api, git, require


def latest_tag():
    latest = api("releases/latest")
    require(latest and re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", latest["tag_name"]), "无法确认上一正式版本")
    return latest["tag_name"]


def check_version():
    version, build = release.project_version()
    tag = "v" + version
    head = git("rev-parse", "HEAD")
    require(api("commits/main")["sha"] == head, "main 已更新，请在最新提交上重新运行")
    existing = api(f"releases/tags/{tag}")
    if existing:
        # Workflow or documentation commits can follow the release without a version bump.
        source = git("rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}")
        require(git("merge-base", source, head) == source, f"{tag} 不在 main 历史中")
        changed = git("diff", "--name-only", source, head, "--", "TiebaPure", "TiebaPureOpenIn",
                      "TiebaPure.xcodeproj", "project.yml", "Protos", "LICENSE", "LICENSES")
        require(not changed, f"{tag} 已发布且应用有新改动，请升级版本和构建号")
        release.verify(existing, version, build, source)
        print(f"{tag} 已发布，跳过发布，不改动标签或附件")
        return True, tag

    require(not api(f"git/ref/tags/{tag}"), f"{tag} 已存在但没有正式 Release，停止自动发布")
    previous = latest_tag()
    old_version, old_build = release.project_version("refs/tags/" + previous)
    require(previous == "v" + old_version and
            tuple(map(int, version.split("."))) > tuple(map(int, old_version.split(".")))
            and int(build) > int(old_build), f"版本和构建号必须高于 {previous} ({old_build})")
    print(f"待发布 {tag} ({build})，提交 {head}")
    return False, previous


def preflight(mode, extra=""):
    require(mode in ("verify", "plan", "dry-run", "publish"), "未知运行模式")
    if mode == "plan":
        plan(latest_tag(), extra, os.getenv("GITHUB_STEP_SUMMARY"))
        return []
    exists, tag = check_version()
    if mode == "verify":
        require(exists, "当前版本尚未发布，无法只读核验")
        return []
    if mode == "publish" and exists:
        return []
    tests = plan(tag, extra, os.getenv("GITHUB_STEP_SUMMARY"))
    require(tests, "自动回归范围为空，停止打包")
    return tests


def main():
    mode = os.environ["RELEASE_MODE"]
    if sys.argv[1:] == ["preflight"]:
        tests = preflight(mode, os.environ.get("EXTRA_TESTS", ""))
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print("build=" + str(bool(tests)).lower(), file=output)
            print("tests=" + ",".join(tests), file=output)
    elif sys.argv[1:] == ["publish"]:
        require(mode == "publish", "只有 publish 模式允许发布")
        exists, _ = check_version()
        if not exists:
            release.run("publish", Path("build"))
    else:
        raise SystemExit("usage: quick_release.py preflight | publish")


if __name__ == "__main__":
    main()
