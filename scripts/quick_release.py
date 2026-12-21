"""Gate the manual workflow before allocating a Mac and again before publication."""
import os
from pathlib import Path
import sys

import release
from affected_tests import plan
from release import require


def preflight(mode, extra=""):
    require(mode in ("verify", "plan", "dry-run", "publish"), "未知运行模式")
    if mode == "plan":
        plan(release.latest_tag(), extra, os.getenv("GITHUB_STEP_SUMMARY"))
        return []
    exists, tag = release.check_version(*release.current_target())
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
        release.run("publish", Path("build"))
    else:
        raise SystemExit("usage: quick_release.py preflight | publish")


if __name__ == "__main__":
    main()
