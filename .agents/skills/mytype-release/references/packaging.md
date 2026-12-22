# MyType 打包操作要点

每次以当前 `AGENTS.md`、`scripts/package-app.sh`、`scripts/build-dmg.sh`、`Package.swift` 为准；下列条目解释容易漏掉的约束，不复制维护另一套打包器。

不要把 `deploy.sh` 当作安全替换的捷径：它可能先退出应用、直接打包到安装目录并修改钥匙串访问列表。`package-local-app.sh` 也有旧应用身份和写设置的行为。正式流程复用 `package-app.sh`，安装单独验收；不启用归档的 `official` 订阅变体。

## 构建与候选检查

1. 从系统 Applications 中当前 MyType.app 的 `Contents/Info.plist` 读取版本、bundle ID 和可执行文件名，只读这些非敏感元数据。用 `codesign -d -r-`、`codesign -dv` 记录签名身份和 designated requirement。不要导出钥匙串或完整设置。
2. 使用完整 Xcode：检查 `xcode-select -p`、`xcrun swift --version`。必要时仅对本次构建设置 `DEVELOPER_DIR`，不全局切换开发工具。不要用删 SwiftUI 宏或换旧 SDK 的办法绕过编译问题。
3. MyType 正式版当前默认使用 `APP_FLAVOR=mytype VARIANT=pure ARCH=arm64`。本机更新直接采用 Apple Silicon 架构。从安装版和现有候选读取 build，使用更大的 `APP_BUILD`。`APP_VERSION` 按项目发布版本确定。
4. **编译开关必须在构建前处理，并在成功、失败和中断后恢复。** `VARIANT` 不会让 `package-app.sh` 自动隐藏 marker。pure 构建时禁用 Sherpa framework 探测、CloudSubscription marker 和未启用的 CppJieba marker。记录原状态；使用可恢复的临时移动和 `trap`/`finally`，不要删除源文件。使用正确的清理/独立构建输出避免旧 manifest；不要未经必要核对就清空整台机器的缓存。
5. 在检查过的源代码提交上构建。默认让 `package-app.sh` 自行构建。只有本次同一提交、同一 marker/架构/工具链配置刚完成构建时才用 `SKIP_BUILD=1`；旧 `.build` 中存在可执行文件不是证据。显式 `BINARY` 会绕过脚本的一部分检查，更不能指向别的工作树旧文件。
6. 为候选使用新的输出目录，例如 `dist/releases/BUILD/MyType.app`，通过 `APP_PATH` 指定。脚本在已有 app 内复制文件，不保证清除所有旧资源。
7. 显式使用安装版匹配的 `CODESIGN_IDENTITY`，避免脚本自动选择另一个证书改变本机权限连续性。对外分发单独检查证书适用性，不强求与本机自签证书相同。
8. 默认 `BUNDLED_CREDENTIALS_FILE` 为空；不得将永久供应商密钥、个人账号凭据、历史数据库或索引打进包。核对 `MyTypeCredentials.json` 缺席。
9. 保留所需 helper 与许可证。AgentsView 使用已核验的 `AGENTSVIEW_BINARY` 和 `AGENTSVIEW_LICENSE` 显式提供；新目录不会自动从旧 app 继承它。复用安装版 helper 时记录来源，另核对其架构及依赖；这不能直接证明全新机器可用。
10. 本机覆盖安装时，如原包包含 `Contents/Resources/DoubaoOffline`，用 `DOUBAO_OFFLINE_RUNTIME_DIR` 将它作为本次打包来源。对候选包内的同名目录运行 `python3 scripts/bundle-doubao-offline-runtime.py --runtime-directory "$CANDIDATE_APP/Contents/Resources/DoubaoOffline" --deployment-target "$MIN_SYSTEM_VERSION" --verify-only`，验证模型、引擎、依赖和 worker。

本机覆盖安装时，先从本次检查取得版本、签名和 helper 路径，再使用以下打包参数。

```bash
installed_offline_runtime="/Applications/MyType.app/Contents/Resources/DoubaoOffline"
release_offline_runtime=""
if [ -d "$installed_offline_runtime" ]; then
    release_offline_runtime="$installed_offline_runtime"
fi

APP_FLAVOR=mytype VARIANT=pure ARCH=arm64 \
APP_VERSION="$RELEASE_VERSION" APP_BUILD="$RELEASE_BUILD" \
CODESIGN_IDENTITY="$RELEASE_SIGNING_IDENTITY" \
BUNDLED_CREDENTIALS_FILE='' APP_PATH="$CANDIDATE_APP" \
DOUBAO_OFFLINE_RUNTIME_DIR="$release_offline_runtime" \
AGENTSVIEW_BINARY="$VERIFIED_AGENTSVIEW_BINARY" \
AGENTSVIEW_LICENSE="$VERIFIED_AGENTSVIEW_LICENSE" \
bash "$REPO_ROOT/scripts/package-app.sh"
```

候选必须检查：

- 核对 `Info.plist` 的 `com.mytype.app`、版本/build、可执行文件名和最低系统版本。用 `lipo -archs` 自动确认 MyType 主程序为 `arm64`，必要时用 `vtool -show-build` 核对真实最低系统要求。
- `codesign --verify --deep --strict "$CANDIDATE_APP"`；本机更新时还要与安装版比较 designated requirement。不要将签名身份名称相同当作证书相同。
- 所需配置、快捷键/草稿/词典等此次修改对应资源、helper、上游及第三方许可齐全；按候选版本核对，不硬编码永远不变的资源清单。
- 构建后再检查提交及 `git status`。除了预先记录的临时 marker 和构建输出，若源代码在构建中变化，候选不能当作该提交的产物。
- 保存实际命令参数和日志，不以 `strings` 搜到某句话作为功能验收，也不常规计算 SHA-256 代替行为/签名检查。

## 本机覆盖安装

- 遵循当前会话明确的备份选择；“不用备份”就不另建副本，未指定按项目约定。不要重复询问已经授权的同一步。
- 等正在进行的录音/投递结束；准备并验证候选后才让旧 MyType 正常退出。避免强杀造成当前输入丢失。
- 只替换已明确的系统 Applications 中 MyType.app；候选可先放同一目录的临时 staging 路径并验证。保留设置、历史、模型缓存和钥匙串，不顺带清理其他版本或目录。
- 替换后再次验签并启动准确路径，核对新进程的映射可执行文件路径、bundle 版本/build 和本次启动日志。`open` 返回成功不等于启动成功；PID 存在不等于功能验收成功。
- 正式版与 Dev 可能共享 profile 数据；不要把换 Dev 包当成设置、历史或模型的隔离措施。豆包离线引擎可能存放在 app 外部，本机能找到它不代表包内已带齐。
- 必须处理的系统授权只请用户操作本机安全窗口，不要求用户发送密码。不主动触发录音、UI 测试或发送真实消息；用户需要体验的具体行为标为待验证。
- 若本版增加独立的用户同意步骤（例如会话读取），告知准确入口；不能偷偷设置同意值来使队列看起来正常。

## 对外分发

- 使用现有 `scripts/build-dmg.sh` 前先看它如何设置应用名、APP_FLAVOR、bundle ID、variant、签名及调用打包脚本。它与本机包脚本可能有不同默认值；最终挂载 DMG 检查里面实际是 MyType，不能只看文件名。
- `APP_FLAVOR=public` 会选择上游 Type4Me 身份，不是“公开发布 MyType”的开关。对外发 MyType 仍须保留正确的产品身份。
- 公证发行须核对 Developer ID 签名、公证和装订结果。当前标准体验版沿用既有 MyType 本地签名时，核对证书与上一版一致，在中英文说明和交付结论中注明未经 Apple 公证及首次打开风险。不得把跳过公证记为公证通过，或将要求公证的交付降级为体验版。
- 检查最终安装所需 helper、动态库/运行时、许可及首次启动路径。不把开发机已安装的 Ollama、CLI、服务或模型算成用户自带；可选能力必须按产品设计正常降级。
- 本机启动不能证明干净环境可用。尚未做过目标机器安装/启动与基础输入验证，就在分发清单里保留待验证，不编造结论。
- 每次 MyType 产品更新都要发版。用户已授权创建 GitHub Release、上传标准版全量包和增量包并发布为 Latest。先装本机也要完成线上发布，例外见[收尾规则](../SKILL.md#每次工作树任务的强制收尾)。

## GitHub 发版检查

1. 按[发布与应用内更新](../../../../docs/releases.md)核对本次公开渠道和分发许可。挂载最终 DMG 确认标准版不含 `DoubaoOffline`。不得因本机装有离线模型就上传整个构建目录。保留已有离线用户的更新渠道，不能把离线用户引向标准版。
2. 用 [release-mytype.py](../../../../scripts/release-mytype.py) 从同渠道、签名已验证的旧版完整包生成补丁。优先覆盖上一兼容构建，按需支持跳版。每个 `.delta` 只适用于一个来源构建，无需覆盖全部历史。缺少基线或生成器未产出补丁时先查明原因并补齐。
3. 公开前逐渠道检查实际待上传的文件和 GitHub 草稿。标准版用 `appcast.xml`，离线版用 `appcast-offline.xml`。签名清单的主 `enclosure` 必须指向同一 Release 的完整 DMG，`sparkle:deltas` 至少含一个对应的增量包。核对目标版本、构建号、`deltaFrom`、URL、字节数、签名与 `SHA256SUMS.txt`。逐个把补丁应用到对应旧包，核对还原结果与完整包一致。不得用补丁充当全量回退包。
4. 在中英文发布说明中链接首次安装的 DMG，说明适用系统、签名与公证状态。核对草稿目标提交和每个附件的名称、大小及摘要，再发布为 Latest。确认远端标签指向构建提交，从公开链接下载并核对哈希，确认应用内匹配旧版本可选到相应补丁，无匹配补丁时可选到同渠道完整包。

仅更新标准版时，若上一版仍服务离线用户，验证旧 `appcast-offline.xml` 的签名及固定下载地址，原样保留在 Latest，并验证线上内容逐字节一致。该入口继续指向旧版本，不能算作新版本的增量包。禁止上传未获许可的离线资源。

仅给历史版本补附件时，核对原标签、提交、构建号和现有附件，保留已发布文件。同步修订下载说明与校验值。若原签名清单仅提供补丁，应明确完整包需手动下载。
