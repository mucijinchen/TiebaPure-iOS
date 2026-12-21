import hashlib
import io
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import release


def sample_ipa(extension_build="63", with_js=True):
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, "w") as z:
        for path, name, suffix in [(release.APP, "TiebaPure", ""), (release.EXT, "TiebaPureOpenIn", ".open-in")]:
            info = dict(CFBundleShortVersionString="1.4.19", CFBundleVersion=extension_build if suffix else "63",
                        CFBundleExecutable=name, CFBundleIdentifier="dev.infinityf4p.tiebapure" + suffix,
                        CFBundleSupportedPlatforms=["iPhoneOS"])
            if suffix:
                info["NSExtension"] = dict(NSExtensionPointIdentifier="com.apple.services", NSExtensionAttributes=dict(
                    NSExtensionActivationRule={"NSExtensionActivationSupportsWebPageWithMaxCount": 1},
                    NSExtensionJavaScriptPreprocessingFile="OpenInTiebaPure"))
            binary = zipfile.ZipInfo(path + name)
            binary.external_attr = 0o100755 << 16
            z.writestr(binary, b"fixture")
            z.writestr(path + "Info.plist", plistlib.dumps(info))
        if with_js:
            z.writestr(release.EXT + "OpenInTiebaPure.js", b"fixture")
    return stream.getvalue()


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)
        summary = patch.dict(os.environ, GITHUB_STEP_SUMMARY=str(self.path / "summary.md"))
        summary.start()
        self.addCleanup(summary.stop)
        ipa = sample_ipa()
        digest = hashlib.sha256(ipa).hexdigest()
        self.data = {release.IPA: ipa, release.SUMS: f"{digest}  {release.IPA}\n".encode()}
        self.sha = "a" * 40
        self.meta = dict(tag_name="v1.4.19", draft=False, prerelease=False, assets=[])
        self.update_assets()
        self.api = self.mock("api", side_effect=lambda path: self.meta if "releases/" in path else {"sha": self.sha})
        self.mock("download", side_effect=lambda tag, name: self.data[name])
        self.git = self.mock("git", side_effect=lambda cmd, *args: {
            "rev-parse": self.sha, "merge-base": self.sha, "diff": "",
            "log": "调整\n更新：支持大字号\n更新：预览删除数量",
        }[cmd])
        self.mock("project_version", side_effect=lambda ref=None:
                  ("1.4.18", "62") if ref else ("1.4.19", "63"))
        self.create = self.mock("subprocess.run")

    def mock(self, name, **kwargs):
        p = patch("release." + name, **kwargs)
        self.addCleanup(p.stop)
        return p.start()

    def update_assets(self):
        self.meta["assets"] = [
            dict(name=k, size=len(v), state="uploaded", digest="sha256:" + hashlib.sha256(v).hexdigest())
            for k, v in self.data.items()
        ]

    def test_existing_release_is_verified_without_local_build_or_upload(self):
        release.run("publish", self.path)
        self.create.assert_not_called()
        self.assertIn("/releases/download/v1.4.19/TiebaPure-unsigned.ipa",
                      (self.path / "summary.md").read_text(encoding="utf-8"))

    def test_missing_or_corrupt_asset_never_triggers_overwrite(self):
        self.meta["assets"].pop()
        with self.assertRaisesRegex(ValueError, "缺少"):
            release.run("publish", self.path)
        self.update_assets()
        self.data[release.SUMS] = b"changed"
        with self.assertRaisesRegex(ValueError, "GitHub"):
            release.run("publish", self.path)
        self.update_assets()
        with self.assertRaisesRegex(ValueError, "不匹配"):
            release.run("publish", self.path)
        self.create.assert_not_called()

    def test_wrong_tag_or_network_failure_prevents_publish(self):
        self.api.side_effect = [{"sha": self.sha}, self.meta, {"sha": "wrong"}]
        with self.assertRaisesRegex(ValueError, "其他提交"):
            release.run("publish", self.path)
        self.api.side_effect = [{"sha": self.sha}, None, {"ref": "tag"}]
        with self.assertRaisesRegex(ValueError, "没有正式 Release"):
            release.run("publish", self.path)
        self.api.side_effect = TimeoutError()
        with self.assertRaises(TimeoutError):
            release.run("publish", self.path)
        self.create.assert_not_called()

    def test_new_release_publishes_once_and_checks_download(self):
        (self.path / release.IPA).write_bytes(self.data[release.IPA])
        self.api.side_effect = [{"sha": self.sha}, None, None, {"tag_name": "v1.4.18"},
                                self.meta, {"sha": self.sha}]
        release.run("publish", self.path)
        self.git.assert_any_call("log", "--reverse", "--no-merges", "--format=%B%x00",
                                 f"refs/tags/v1.4.18..{self.sha}")
        self.create.assert_called_once()
        args = self.create.call_args.args[0]
        self.assertIn("v1.4.19", args)
        self.assertIn(self.sha, args)
        self.assertEqual((self.path / release.SUMS).read_bytes(), self.data[release.SUMS])
        notes = (self.path / release.NOTES).read_text(encoding="utf-8")
        self.assertIn("1.4.19（63）更新日志", notes)
        self.assertIn("- 支持大字号\n- 预览删除数量", notes)
        self.assertIn("v1.4.18...v1.4.19", notes)
        self.assertIn(self.data[release.SUMS].decode().split()[0], notes)

    def test_rejects_wrong_build_and_incomplete_extension(self):
        with self.assertRaisesRegex(ValueError, "版本"):
            release.validate_ipa(sample_ipa("62"), "1.4.19", "63")
        with self.assertRaises(KeyError):
            release.validate_ipa(sample_ipa(with_js=False), "1.4.19", "63")

    def test_deduplicate_and_fallback_to_chinese_subject(self):
        self.assertEqual(release.changes("改进恢复 [skip ci]\x00改进恢复\x00fix: CI"), "- 改进恢复")


if __name__ == "__main__":
    unittest.main()
