# MyType 发布与应用内更新

**每次 MyType 产品更新都要发版。** 完成功能或修复后，立即将已集成的 `main` 同步到 GitHub，在同一任务内发布标准版完整 DMG 和增量补丁并验证 Latest。即使先装到本机体验，也无需等用户再提发版。范围与例外见[仓库约定](../AGENTS.md#每次产品更新都要发版)。发版脚本使用 SwiftPM 固定版本的 Sparkle 工具。

## 第一次安装

旧更新器读取的 `updates.json` 没有新的信任公钥。首次升级请完整安装对应的 MyType，然后在菜单栏或「设置 → 关于」检查更新。新版本每天检查一次，比较递增的 `CFBundleVersion`。选择下载后，Sparkle 会校验签名，优先用匹配的增量包，必要时下载完整包。用户确认重启后，MyType 等听写、队列和投递结束。

标准版读取 [appcast.xml](https://github.com/duroey/MyType/releases/latest/download/appcast.xml)。带豆包离线资源的安装只读取 [appcast-offline.xml](https://github.com/duroey/MyType/releases/latest/download/appcast-offline.xml)。正式 Release 尚未发布时，这些链接可能返回 404。不能通过修改旧清单或绕过签名把离线用户转到标准版。

[2.11.2 标准版](https://github.com/duroey/MyType/releases/tag/v2.11.2) 的完整 DMG 是补充上传的本地签名体验包，未经 Apple 公证。该版本原有的应用内更新清单只提供增量包，标准版首次安装或增量更新失败时请手动下载 DMG。离线版仅供已安装的用户更新。

## 本机演练

在装有 MyType 的维护者 Mac 上运行。当前账号的钥匙串应包含名为 MyType 的本地代码签名身份，以及 Sparkle 账号 `com.mytype.app.sparkle` 下与 [更新公钥](../scripts/sparkle-public-key.txt) 配套的签名私钥。不要把私钥写到仓库、构建参数或日志中。更换机器前通过安全渠道备份和迁移密钥。

```sh
python3 scripts/release-mytype.py 2.11.0 2026122002 \
  --notes docs/releases/2.11.0.md --local \
  --offline-runtime /Applications/MyType.app/Contents/Resources/DoubaoOffline
```

只需要标准版时可省略 `--offline-runtime`。默认使用已安装应用的 AgentsView 和许可，也可以指定下面的环境变量。每轮输出使用新的目录。相同显示版本的下一轮演练加 `--rebuild` 并递增构建号，从上次产物生成补丁。

```sh
python3 scripts/release-mytype.py 2.11.0 2026122003 \
  --notes docs/releases/2.11.0.md --local --rebuild \
  --previous dist/local/v2.11.0-2026122002/assets \
  --offline-runtime /Applications/MyType.app/Contents/Resources/DoubaoOffline
```

本机模式只生成文件，不安装、不上传。未传旧包时生成的完整包和签名清单仅可用作演练基线。按新到旧重复使用 `--previous` 可指定最多三个旧版资产目录。每份补丁从一个旧构建直接升级到目标构建，客户端只下载匹配的一份。生成器只保留值得下载的补丁，并逐个应用到对应的旧包验证还原结果。产物清单在 `assets/SHA256SUMS.txt`。

从 2.11.2 制作下一版标准版补丁时，本机演练可用 `--previous dist/local/v2.11.2-2026122006/assets`。该目录保留了构建时签名的完整包清单。脚本从 GitHub 获取历史版本时会跳过主附件为补丁的旧清单。

## 发布标准体验版

沿用 MyType 本地签名的非商业体验版按以下步骤发布。公证发行使用下一节的流程。

1. 从与 GitHub 一致的 `main` 构建，递增版本和构建号。用 `--local` 和 `--previous` 准备标准版及直达补丁，省略 `--offline-runtime`。核对签名证书与上一版一致，在中英文说明中链接完整 DMG，注明未经 Apple 公证、首次打开可能被拦截。
2. 按[发版检查步骤](../.agents/skills/mytype-release/references/packaging.md#github-发版检查)验证完整 DMG、每个增量补丁及签名清单。仅将核验过的文件放到独立上传目录。若需保留旧的离线入口，原样带上已验证的旧签名清单。为该目录生成 `SHA256SUMS.txt`。
3. 用 `gh release create` 在 `duroey/MyType` 创建指向已验证提交的草稿，显式指定 `--draft`、`--target` 和 `--notes-file`。上传并核对草稿附件后，通过 `gh release edit` 使用 `--draft=false --latest` 发布。核对远端标签、Latest、公开下载和应用内的补丁选择与全量回退。不得覆盖历史附件。

## 公证发行

每个新版本都要按[发布技能](../.agents/skills/mytype-release/SKILL.md#github-发版必备文件)同时提供同一目标构建的完整 DMG 和至少一个可用增量包。各发布渠道独立核对。没有可用补丁时先补齐基线并重新生成，再公开发布。

1. 使用已有 Sparkle 签名账号。准备 Developer ID Application 和 `xcrun notarytool` 钥匙串配置，默认配置名为 `mytype-notary`。用 `AGENTSVIEW_BINARY` 与 `AGENTSVIEW_LICENSE` 指向已核验可分发的 arm64 helper 和许可证。确认模型、依赖及许可的发行范围，尤其是 [EdgeFace 权重说明](../Type4Me/Resources/OwnerFace/source.json)。只有具备分发许可时才提供离线运行时。
2. 准备中英文说明文件，使用单独一行 `---` 分隔。先把源码同步到 GitHub，确认 `gh` 具备仓库发布权限。使用全新构建号。脚本会读取最近的正式 Release，验证旧包与清单签名，构建并公证应用和 DMG，生成补丁并回放验证。
3. 用 `--draft` 上传到草稿，按[发版检查步骤](../.agents/skills/mytype-release/references/packaging.md#github-发版检查)核验后再设为最新正式版。也可用 `--publish` 自动核对草稿并发布。两种模式都会在上传前逐渠道检查完整 DMG 与增量包，缺少任意一类就停止。脚本可填充同标签的空草稿，不覆盖已有附件。

当前脚本在上一版有离线更新清单时会要求 `--offline-runtime`。这一检查用于保持离线更新渠道连续，不能据此推定已经取得分发许可。仅发布标准版时，单独核对标准版附件及既有离线更新渠道，切勿上传未获许可的运行时或模型。

```sh
python3 scripts/release-mytype.py 2.11.0 2026122002 \
  --notes docs/releases/2.11.0.md --draft
```

发版标签默认是 `v2.11.0`，只更新构建号时加 `--rebuild` 生成独立标签。清单使用标签固定的下载地址。发布后在一台旧版本机器上核验更新提示、下载、等待空闲、重启及版本，另用首次安装的机器检查完整安装路径。已经发布的资产不要原地替换，修复问题时发布更高的构建号。

参考 [Sparkle 发布指南](https://sparkle-project.org/documentation/publishing/)、[增量更新](https://sparkle-project.org/documentation/delta-updates/) 和 [Apple 公证指南](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)。
