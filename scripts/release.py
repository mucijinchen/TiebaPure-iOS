"""Prepare a local IPA, publish it once, or independently verify a public release.

Run from the repository root. Add one 更新：… line per change in commit bodies.
Without those lines we use Chinese commit subjects or link to the full diff.
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import urllib.error
import urllib.request
import zipfile

REPO = os.environ.get("GITHUB_REPOSITORY", "mucijinchen/TiebaPure-iOS")
WEB = f"https://github.com/{REPO}"
IPA = "TiebaPure-unsigned.ipa"
SUMS = "SHA256SUMS.txt"
NOTES = "release-notes.md"
APP = "Payload/TiebaPure.app/"
EXT = APP + "PlugIns/TiebaPureOpenIn.appex/"
STABLE_TAG = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+")


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def project_version(ref=None):
    text = git("show", f"{ref}:project.yml") if ref else Path("project.yml").read_text(encoding="utf-8")
    def setting(key, pattern):
        values = re.findall(rf"^\s*{key}:\s*({pattern})\s*$", text, re.M)
        require(len(values) == 2 and values[0] == values[1], f"主程序和扩展的 {key} 不一致")
        return values[0]
    return setting("MARKETING_VERSION", r"[0-9]+\.[0-9]+\.[0-9]+"), setting("CURRENT_PROJECT_VERSION", "[0-9]+")


def validate_ipa(data, version, build):
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        names = z.namelist()
        require(len(names) == len(set(names)) and z.testzip() is None, "IPA 压缩包校验失败")
        require(not any("_CodeSignature/" in n or n.endswith(".mobileprovision") for n in names),
                "发现签名目录或描述文件")
        for base, executable, bundle in [(APP, "TiebaPure", "dev.infinityf4p.tiebapure"),
                                         (EXT, "TiebaPureOpenIn", "dev.infinityf4p.tiebapure.open-in")]:
            info = plistlib.loads(z.read(base + "Info.plist"))
            require(info["CFBundleShortVersionString"] == version and str(info["CFBundleVersion"]) == build,
                    f"{executable} 版本或构建号错误")
            require(info["CFBundleIdentifier"] == bundle and info["CFBundleExecutable"] == executable
                    and info["CFBundleSupportedPlatforms"] == ["iPhoneOS"], f"{executable} 目标错误")
            binary = z.getinfo(base + executable)
            require(binary.file_size and (binary.external_attr >> 16) & 0o111, f"{executable} 不可执行")
            if base == EXT:
                extension = info["NSExtension"]
                attrs = extension["NSExtensionAttributes"]
                require(extension["NSExtensionPointIdentifier"] == "com.apple.services"
                        and attrs["NSExtensionActivationRule"]["NSExtensionActivationSupportsWebPageWithMaxCount"] == 1
                        and attrs["NSExtensionJavaScriptPreprocessingFile"] == "OpenInTiebaPure"
                        and z.read(EXT + "OpenInTiebaPure.js"), "Safari 分享扩展不完整")
        return hashlib.sha256(data).hexdigest()


def changes(log):
    lines = []
    for message in log.split("\x00"):
        message = message.strip()
        if not message:
            continue
        entries = re.findall(r"^更新[：:][ \t]*(.+)$", message, re.M)
        for line in entries or [message.splitlines()[0]]:
            line = line.replace("[skip ci]", "").strip()
            if re.search(r"[\u4e00-\u9fff]", line):
                # Render commit text as plain text, never as a link or mention.
                line = re.sub(r"([\\`*_<>\[\]])", r"\\\1", line).replace("@", "＠")
                lines.append("- " + line)
    return "\n".join(dict.fromkeys(lines)) or "- 具体变更请查看本次提交记录。"


def version_number(version):
    return tuple(map(int, version.split(".")))


def previous_local_tag(version, sha):
    # Offline preparation has no GitHub credentials. Consider only reachable
    # stable versions below the target, even when a beta is the closest tag.
    tags = git("tag", "--merged", sha, "--list", "v*").splitlines()
    candidates = [t for t in tags if STABLE_TAG.fullmatch(t)
                  and version_number(t[1:]) < version_number(version)]
    return max(candidates, key=lambda t: version_number(t[1:]), default=None)


def release_notes(version, build, sha, digest, previous=None):
    tag = "v" + version
    # Publication passes the official stable release already checked by the gate.
    previous = previous or previous_local_tag(version, sha)
    scope = f"refs/tags/{previous}..{sha}" if previous else sha
    log = git("log", "--reverse", "--no-merges", "--format=%B%x00", scope)
    history = f"{WEB}/compare/{previous}...{tag}" if previous else f"{WEB}/commits/{sha}"
    url = f"{WEB}/releases/download/{tag}"
    return f"""## {version}（{build}）更新日志

{changes(log)}

[完整变更]({history}) · [构建提交]({WEB}/commit/{sha})

## 下载与安装

[下载未签名 IPA]({url}/{IPA}) · [下载 SHA256SUMS.txt]({url}/{SUMS})

包含 Safari 分享扩展「用 TiebaPure 打开」。请先核对原始 IPA 的 SHA-256，再用自己的证书为主程序和扩展签名后安装。

SHA-256 `{digest}`
"""


def api(path):
    headers = {"Accept": "application/vnd.github+json"}
    if os.environ.get("GH_TOKEN"):
        headers["Authorization"] = "Bearer " + os.environ["GH_TOKEN"]
    request = urllib.request.Request(f"https://api.github.com/repos/{REPO}/{path}", headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def download(tag, name):
    # Use only the public asset URL. Never send API credentials to the CDN.
    return subprocess.check_output([
        "curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https",
        "--max-time", "120", "--retry", "3", "--retry-all-errors", f"{WEB}/releases/download/{tag}/{name}"
    ])


def verify(release, version, build, sha, expected_digest=None):
    tag = "v" + version
    require(release and release["tag_name"] == tag and not release["draft"] and not release["prerelease"],
            f"{tag} 未正式发布")
    require(api(f"commits/{tag}")["sha"] == sha, f"{tag} 指向其他提交")
    assets = {asset["name"]: asset for asset in release["assets"]}
    files = {}
    for name in (IPA, SUMS):
        asset = assets.get(name)
        require(asset and asset["state"] == "uploaded", f"缺少可下载的 {name}")
        data = download(tag, name)
        require(len(data) == asset["size"] and asset["digest"] == "sha256:" + hashlib.sha256(data).hexdigest(),
                f"{name} 与 GitHub 记录不符")
        files[name] = data
    digest = validate_ipa(files[IPA], version, build)
    require(files[SUMS].decode().split() == [digest, IPA], "SHA256SUMS.txt 与已发布的 IPA 不匹配")
    if expected_digest:
        require(digest == expected_digest, "上传后的 IPA 与本地文件不匹配")
    print(f"已核验 {tag} ({build})  SHA-256 {digest}")
    if os.getenv("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
            print(f"[下载已核验的 {tag}（{build}）IPA]({WEB}/releases/download/{tag}/{IPA})\n", file=summary)


def latest_tag():
    latest = api("releases/latest")
    require(latest and not latest.get("draft") and not latest.get("prerelease")
            and STABLE_TAG.fullmatch(latest["tag_name"]), "无法确认上一正式版本")
    return latest["tag_name"]


def current_target():
    return (*project_version(), git("rev-parse", "HEAD"))


def checked_tag(tag, head):
    source = git("rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}")
    require(git("merge-base", source, head) == source, f"{tag} 不在 main 历史中")
    return source


def require_unchanged(source, head, tag):
    changed = git("diff", "--name-only", source, head, "--", "TiebaPure", "TiebaPureOpenIn",
                  "TiebaPure.xcodeproj", "project.yml", "Protos", "LICENSE", "LICENSES")
    require(not changed, f"{tag} 已发布且应用有新改动，请升级版本和构建号")


def require_upgrade(previous, source, version, build):
    old_version, old_build = project_version(source)
    require(previous == "v" + old_version and
            version_number(version) > version_number(old_version)
            and int(build) > int(old_build), f"版本和构建号必须高于 {previous} ({old_build})")


def check_build_range(base, head):
    """Offline equivalent of the version gate, without release or asset requests."""
    head = git("rev-parse", "--verify", f"{head}^{{commit}}")
    common = git("merge-base", base, head)
    version, build = project_version(head)
    stable = [t for t in git("tag", "--merged", head, "--list", "v*").splitlines()
              if STABLE_TAG.fullmatch(t)]
    # A tagged endpoint must itself advance beyond the preceding release.
    at_head = set(stable).intersection(git("tag", "--points-at", head).splitlines())
    previous = max(set(stable) - at_head, key=lambda t: version_number(t[1:]), default=None)
    source = checked_tag(previous, head) if previous else common
    old = project_version(source)
    baseline = previous or "v" + old[0]
    require(baseline == "v" + old[0], f"{baseline} 与工程版本不一致")
    if (version, build) == old:
        require_unchanged(source, head, baseline)
    else:
        require_upgrade(baseline, source, version, build)
    for tag in at_head:
        require(tag == "v" + version, f"{tag} 与工程版本不一致")


def check_version(version, build, head, *, verify_only=False):
    """Both workflows use the same gate before a release can be created."""
    tag = "v" + version
    require(api("commits/main")["sha"] == head, "main 已更新，请在最新提交上重新运行")
    existing = api(f"releases/tags/{tag}")
    if existing:
        # Workflow or documentation commits can follow the release without a version bump.
        source = checked_tag(tag, head)
        if not verify_only:
            require_unchanged(source, head, tag)
        else:
            print(f"只读核验 {tag} 的附件，来源提交 {source}")
        verify(existing, version, build, source)
        print(f"{tag} 已发布，跳过发布，不改动标签或附件")
        return True, tag

    require(not api(f"git/ref/tags/{tag}"), f"{tag} 已存在但没有正式 Release，停止自动发布")
    previous = latest_tag()
    require_upgrade(previous, checked_tag(previous, head), version, build)
    print(f"待发布 {tag} ({build})，提交 {head}")
    return False, previous


def prepare(directory, version, build, sha, previous=None):
    ipa, sums, notes = (directory / name for name in (IPA, SUMS, NOTES))
    digest = validate_ipa(ipa.read_bytes(), version, build)
    sums.write_text(f"{digest}  {IPA}\n", encoding="utf-8")
    notes.write_text(release_notes(version, build, sha, digest, previous), encoding="utf-8")
    return digest


def publish_new(directory, version, build, sha, previous):
    tag = "v" + version
    digest = prepare(directory, version, build, sha, previous)
    subprocess.run(["gh", "release", "create", tag, str(directory / IPA), str(directory / SUMS),
                    "--repo", REPO, "--target", sha, "--title", f"TiebaPure {version}",
                    "--notes-file", str(directory / NOTES)], check=True)
    verify(api(f"releases/tags/{tag}"), version, build, sha, digest)


def run(mode, directory):
    version, build, sha = current_target()
    if mode == "prepare":
        prepare(directory, version, build, sha)
        return
    require(mode in ("verify", "publish"), "未知发布模式")
    exists, previous = check_version(version, build, sha, verify_only=mode == "verify")
    if not exists:
        require(mode == "publish", f"v{version} 未正式发布")
        publish_new(directory, version, build, sha, previous)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["prepare", "publish", "verify"])
    parser.add_argument("directory", nargs="?", type=Path, default=Path("build"))
    args = parser.parse_args()
    run(args.mode, args.directory)
