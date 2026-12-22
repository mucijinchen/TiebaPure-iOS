# TiebaPure-iOS

[![iOS CI](https://github.com/mucijinchen/TiebaPure-iOS/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mucijinchen/TiebaPure-iOS/actions/workflows/ci.yml?query=branch%3Amain)
[![License](https://img.shields.io/badge/license-GPL--3.0--only-blue)](LICENSE)

本分支基于 [infinityf4p/TiebaPure-iOS](https://github.com/infinityf4p/TiebaPure-iOS) 维护。

基于 SwiftUI 的第三方百度贴吧客户端，支持 iOS 16.4 及更高版本。

## 截图

<p align="center">
  <img src="docs/images/home-light.png" width="31%" alt="未登录访客首页" />
  <img src="docs/images/thread-guest-light.png" width="31%" alt="未登录访客帖子详情" />
  <img src="docs/images/search-light.png" width="31%" alt="未登录访客搜索结果" />
</p>

<p align="center"><sub>未登录访客模式下的公开内容</sub></p>

## 功能

**浏览**（无需登录）

- 首页推荐、进吧、吧内列表，「最新 / 精华」分类，可按回复时间或发帖时间排序
- 搜索主题与回复，吧内搜索
- 帖子详情、楼中楼、图片缩放与保存、视频播放

**登录后**

- 消息：回复我的、@我的
- 关注或取消关注用户、贴吧，查看关注与粉丝列表
- 收藏帖子，收藏保存在贴吧账号里，与官方客户端同步；收藏列表支持搜索、按阅读进度筛选和批量取消
- 贴吧签到：一键为关注的贴吧签到，也可以设置每天第一次打开时自动签到
- 主贴、楼层、楼中楼点赞
- 发布文字主题，回复帖子、楼层与楼中楼；回复支持最多 9 张图片，编辑器支持贴吧表情和本机草稿
- 编辑本人资料（昵称、简介和性别）

注意！发布、回复和个人资料编辑目前仅为实验性功能，均通过非官方接口完成，可能存在风险，会触发百度官方风控导致删帖等。

**本机功能**

- 关键词 / 用户 / 贴吧屏蔽
- 浏览历史支持搜索、筛选和批量管理，上限 500 条；阅读位置自动恢复，上限 500 条
- iPad 双栏布局，外观可跟随系统或手动选择浅色 / 深色，支持「减弱动态效果」
- 深链接 `tiebapure://thread/...`、`tiebapure://forum/...`，以及 Safari 分享菜单中的「用 TiebaPure 打开」


## 下载

从 [GitHub Releases](https://github.com/mucijinchen/TiebaPure-iOS/releases/latest/download/TiebaPure-unsigned.ipa) 下载 **未签名** IPA，安装前需要使用自己的证书重新签名。

## 构建

已验证的开发环境为 Xcode 26.6、iOS 16.4 与 iOS 26.5 模拟器和 XcodeGen 2.45.x；App 最低支持 iOS 16.4。

```bash
xcodegen generate --spec project.yml
```

```bash
xcodebuild -project TiebaPure.xcodeproj -scheme TiebaPure \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5' build
```

## 快速发布

在 [Actions → 快速发布 IPA](https://github.com/mucijinchen/TiebaPure-iOS/actions/workflows/quick-release.yml) 选择 `main` 和运行模式，**测试范围留空即可**。原有完整 CI 仍会在常规推送时运行。

| 模式 | 行为 |
| --- | --- |
| `verify`（默认） | 只读核验当前版本的公开 Release 和两个下载附件，不申请 Mac 构建机 |
| `plan` | 仅在 Actions 摘要中预览自动选出的测试，不要求先升级版本，不申请 Mac 构建机 |
| `dry-run` | 按自动清单回归、打包并保留 7 天 Actions 产物，不创建标签或 Release |
| `publish` | 已发布则核验后结束。新版本通过自动选测后打包、发布、回下载核验，并在摘要里提供 IPA 直链 |

1. 发布新版本前，同步提高主程序与扩展的版本、构建号，更新 `project.yml` 和 Xcode 工程。若本次只走快速发布，在推送到 `main` 的提交消息中加入 `[skip ci]`，避免同时触发完整 CI。
2. 在提交正文中为每条说明单独写一行 `更新：改进备份恢复提示`。发布日志从上一次正式发布开始汇总，中途的 Beta、RC 标签不会截断记录。缺少说明时采用中文提交标题，去重后附上变更链接和校验值。
3. 选择 `publish` 即可。命令行可用 `gh workflow run quick-release.yml --ref main -f mode=publish`。

[选测脚本](scripts/affected_tests.py) 比较最近正式版标签与本次提交之间的全部改动。按文件路径和改动内容合并[功能组](scripts/quick_tests.py)，加入新增或修改的离线 iPhone XCTest 方法，再去重。改名同时检查新旧路径。单纯提高版本号不会扩大选测范围。未识别的应用模块会追加启动和 Safari 分享检查。只有打包、文档或版本变更时检查 Safari 分享。新功能可在上述两个脚本中补充对应规则和用例。

预检生成清单并传给 Mac。语音播放和下载、HTTP 请求、分屏列宽和路由均有对应的离线测试。可选的 `tests` 参数仅追加用例，例如 `backup,typography` 或具体的 `Target/Class/testMethod`。快速发布排除真实账号、线上冒烟以及要求 iPad、旧版 iOS 或开启“减弱动态效果”的专用用例。实际通过清单必须与计划一致，漏跑、跳过或失败均停止打包。

首页改动会覆盖慢刷新回顶、从详情及搜索返回、后台恢复和分页切换。发帖、编辑器和吧页改动都会检查慢速发帖成功后能否直接打开新帖。多组同时命中的用例只运行一次。

快速发布默认使用 Intel Mac。只读任务独立排队。Mac 开始编译前再次核对 main。打包或上传失败时，使用 Actions 的“重新运行失败的作业”。只有同一次运行、同一提交、相同选测清单的 XCTest 步骤已成功时，才会沿用回归结果。首次运行、清单变化、历史不可读或测试未通过时仍须执行回归。

普通 CI 和快速发布共用版本检查。使用 `bash scripts/verify-build-version.sh 上一正式版标签 HEAD` 可离线检查，本地须先取得正式版标签。同一待发布版本的多个提交可共用构建号。发布时版本号和构建号都必须超过上一正式版。只读模式 `verify` 核验标签对应的公开产物，不代表当前 main 已通过测试。打包和发布时发现同版本应用改动、孤立标签或错误附件会停止，不覆盖已有文件。发布后会从公开下载地址重新获取 `TiebaPure-unsigned.ipa` 和 `SHA256SUMS.txt`，核对 GitHub 记录、原始 IPA 摘要、版本、可执行文件和 Safari 分享扩展。若回下载暂时失败，可用 `verify` 复核。

## 开源许可

TiebaPure-iOS 以 [GPL-3.0-only](LICENSE) 发布，不提供任何担保。项目使用的 [SwiftProtobuf](https://github.com/apple/swift-protobuf) 采用 [Apache-2.0 许可证及 Runtime Library Exception](LICENSES/SwiftProtobuf-Apache-2.0.txt)。

## 声明

本项目与百度公司、百度贴吧官方无隶属、授权或认可关系。

“百度”“贴吧”及相关名称与标识归其各自权利人所有。

## 感谢

感谢 [TiebaLite](https://github.com/HuanCheng65/TiebaLite) 为项目早期开发提供参考，也感谢 [aiotieba](https://github.com/lumina37/aiotieba) 对贴吧协议的整理与开源实现。

感谢[LINUX DO](https://linux.do/) 社区的支持。
