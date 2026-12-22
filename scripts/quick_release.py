"""Gate the manual workflow before allocating a Mac and again before publication."""
import hashlib
import os
import urllib.error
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
    exists, tag = release.check_version(*release.current_target(), verify_only=mode == "verify")
    if mode == "verify":
        require(exists, "当前版本尚未发布，无法只读核验")
        return []
    if mode == "publish" and exists:
        return []
    tests = plan(tag, extra, os.getenv("GITHUB_STEP_SUMMARY"))
    require(tests, "自动回归范围为空，停止打包")
    return tests


def test_key(tests):
    return hashlib.sha256(",".join(tests).encode()).hexdigest()


def passed_before(run_id, attempt, sha, key):
    """Reuse only a successful XCTest step from this immutable workflow run."""
    if attempt <= 1:
        return False
    try:
        history = release.api(f"actions/runs/{run_id}/jobs?filter=all&per_page=100")
    except (urllib.error.URLError, TimeoutError, ValueError) as error:
        print(f"无法读取历史结果，重新执行回归。{error}")
        return False
    for job in (history or {}).get("jobs", []):
        if (job.get("name") != "build" or job.get("run_id") != run_id or
                job.get("head_sha") != sha or not 0 < job.get("run_attempt", 0) < attempt):
            continue
        for step in job.get("steps", []):
            if step.get("name") == f"XCTest {key}" and step.get("conclusion") == "success":
                return True
    return False


def resume():
    sha = os.environ["GITHUB_SHA"]
    require(release.git("rev-parse", "HEAD") == sha == release.api("commits/main")["sha"],
            "排队期间 main 已更新，停止旧提交的构建")
    tests = os.environ["REGRESSION_TESTS"].split(",")
    key = test_key(tests)
    require(all(tests) and key == os.environ["TEST_KEY"], "自动选测清单不一致")
    reuse = passed_before(int(os.environ["GITHUB_RUN_ID"]), int(os.environ["GITHUB_RUN_ATTEMPT"]), sha, key)
    if reuse:
        print("同一任务的相同回归清单已经通过，继续打包。")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        print("reuse=" + str(reuse).lower(), file=output)


def main():
    mode = os.environ["RELEASE_MODE"]
    if sys.argv[1:] == ["preflight"]:
        tests = preflight(mode, os.environ.get("EXTRA_TESTS", ""))
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print("build=" + str(bool(tests)).lower(), file=output)
            print("tests=" + ",".join(tests), file=output)
            if tests:
                print("test_key=" + test_key(tests), file=output)
    elif sys.argv[1:] == ["resume"]:
        resume()
    elif sys.argv[1:] == ["publish"]:
        require(mode == "publish", "只有 publish 模式允许发布")
        release.run("publish", Path("build"))
    else:
        raise SystemExit("usage: quick_release.py preflight | resume | publish")


if __name__ == "__main__":
    main()
