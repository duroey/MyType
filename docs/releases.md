# MyType 发布与应用内更新

源码提交合入 `main` 后立即同步 GitHub。只有发布正式 Release 才会改变应用收到的更新。发版脚本从当前 `main` 构建，使用 SwiftPM 固定版本的 Sparkle 工具。公开发行时还会核对 GitHub 上的提交。

## 第一次安装

旧更新器读取的 `updates.json` 没有新的信任公钥。首次升级请完整安装对应的 MyType，然后在菜单栏或「设置 → 关于」检查更新。新版本每天检查一次，比较递增的 `CFBundleVersion`。选择下载后，Sparkle 会校验签名，优先用匹配的增量包，必要时下载完整包。用户确认重启后，MyType 等听写、队列和投递结束。

标准版读取 [appcast.xml](https://github.com/duroey/MyType/releases/latest/download/appcast.xml)。带豆包离线资源的安装只读取 [appcast-offline.xml](https://github.com/duroey/MyType/releases/latest/download/appcast-offline.xml)。正式 Release 尚未发布时，这些链接可能返回 404。不能通过修改旧清单或绕过签名把离线用户转到标准版。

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

本机模式只生成文件，不安装、不上传。首版每个渠道只有完整包和已签名的清单。以后提供最多三个旧版资产目录，按新到旧重复使用 `--previous`。生成器只保留值得下载的补丁。每个补丁都会实际应用到对应的旧包并验证还原结果。产物清单在 `assets/SHA256SUMS.txt`。

## 正式发行

1. 使用已有 Sparkle 签名账号。准备 Developer ID Application 和 `xcrun notarytool` 钥匙串配置，默认配置名为 `mytype-notary`。用 `AGENTSVIEW_BINARY` 与 `AGENTSVIEW_LICENSE` 指向已核验可分发的 arm64 helper 和许可证。确认模型、依赖及许可的发行范围，尤其是 [EdgeFace 权重说明](../Type4Me/Resources/OwnerFace/source.json)。只有具备分发许可时才提供离线运行时。
2. 准备中英文说明文件，使用单独一行 `---` 分隔。先把源码同步到 GitHub，确认 `gh` 具备仓库发布权限。使用全新构建号。脚本会读取最近的正式 Release，验证旧包与清单签名，构建并公证应用和 DMG，生成补丁并回放验证。
3. 选一种发布方式。用 `--draft` 只上传到草稿，在 GitHub 检查并手动设为最新正式版。用 `--publish` 一次完成构建、草稿上传、核对和发布。脚本可填充同标签的空草稿，不覆盖已有附件。已有离线渠道时需继续提供 `--offline-runtime`。

```sh
python3 scripts/release-mytype.py 2.11.0 2026122002 \
  --notes docs/releases/2.11.0.md --draft
```

发版标签默认是 `v2.11.0`，只更新构建号时加 `--rebuild` 生成独立标签。清单使用标签固定的下载地址。发布后在一台旧版本机器上核验更新提示、下载、等待空闲、重启及版本，另用首次安装的机器检查完整安装路径。已经发布的资产不要原地替换，修复问题时发布更高的构建号。

参考 [Sparkle 发布指南](https://sparkle-project.org/documentation/publishing/)、[增量更新](https://sparkle-project.org/documentation/delta-updates/) 和 [Apple 公证指南](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)。
