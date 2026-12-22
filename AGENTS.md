# Type4Me — Development Guide

## Overview

macOS menu bar voice input tool with dual-engine local ASR, multi-provider cloud ASR, and LLM post-processing.
Local ASR: SenseVoice via native sherpa-onnx (streaming) + Qwen3-ASR (final calibration, Python WebSocket service managed by `SenseVoiceServerManager`).
Cloud ASR: 15 providers implemented (Volcano, StepFun, MiMo batch, OpenAI, Microsoft Azure MAI, Deepgram, Cartesia, AssemblyAI, ElevenLabs, Gemini, Grok, Soniox, Bailian, Baidu, Meta Muse), plus Apple Speech. StepFun, Bailian, Gemini, ElevenLabs, Grok, and Microsoft Azure let users switch between real-time streaming and batch recognition.
Swift Package Manager project, no Xcode project file. Optional `sherpa-onnx.xcframework` enables local SenseVoice, Silero VAD, and punctuation restoration.

## Branch Naming and Lifecycle

Use one short-lived branch for one independently reviewable change. Branches must
use lowercase ASCII kebab-case and follow this form:

```
<type>/<issue-number-optional>-<concise-description>
```

Examples:

```
feat/241-cartesia-streaming-asr
fix/247-agent-context-cleanup
docs/intelli-sense-pangu-terminology
perf/reduce-startup-latency
refactor/session-output-pipeline
test/recognition-session-recovery
chore/update-swift-format
release/2.1.1
hotfix/251-crash-on-launch
```

### Allowed types

| Type | Use for |
| --- | --- |
| `feat` | A user-visible capability or substantial new behavior. |
| `fix` | A defect fix. Prefix the issue number when one exists. |
| `docs` | Documentation-only changes. |
| `perf` | A measurable performance improvement without a primary behavior change. |
| `refactor` | Internal restructuring with no intended behavior change. |
| `test` | Test-only additions or repairs. |
| `chore` | Tooling, repository maintenance, or non-product housekeeping. |
| `release` | Release preparation and versioning. |
| `hotfix` | An urgent production fix. |

### Rules

- Do not use agent, tool, model, or personal prefixes such as `agent/`,
  `codex/`, `builder/`, or a username. These are execution details, not work
  categories.
- Do not create a branch named only after a PR number, and do not combine
  unrelated changes on one branch.
- Keep descriptions specific but compact: prefer `fix/247-agent-context-cleanup`
  over `fix/247-fix-the-problem-reported-in-the-agent-context-issue`.
- Use the same branch name locally and on its published review branch.
  Keep work branches local unless the user requests a review branch.
- Before merging or opening a PR, rebase or otherwise bring the branch up to
  date with the current `origin/main` as appropriate for the requested
  workflow. Use `--force-with-lease`, never a blind force push, after a
  published branch is rebased.
- After the change is confirmed in `main`, delete its local and published
  remote branches unless there is an explicitly stated reason to retain them.
  Never delete an integration branch without explicit authorization.
- `main` is the integration branch. Develop on a short-lived local branch unless
  explicitly asked to edit `main` directly. The owner has authorized immediate
  synchronization of completed commits to `duroey/MyType` on GitHub.
  Unless the user asks for local-only work, push the validated, integrated
  `main` immediately after each commit and verify the live remote SHA.
  Keep only `main` on the remote by default.

Existing long-lived feature branches are exceptions until they are merged or
explicitly retired; do not rename them merely to satisfy this convention.

### Mandatory worktree completion gate

Every MyType worktree task must use
[`mytype-release`](.agents/skills/mytype-release/SKILL.md) for its integration
closeout, even when no packaging is requested. The required order is:

**finish the scoped change → validate → commit → integrate into local `main` →
verify integration → push main immediately → verify GitHub → publish each completed
MyType product update and verify public downloads → finish delivery.**

- The agent that creates or uses the worktree owns this closeout. Do not leave
  completed work in another checkout and ask the user to remember to merge it.
- An authorized MyType worktree task includes integrating its completed,
  validated changes into local `main` and immediately syncing `origin/main`.
  Check the destination and the outgoing commits, then use a normal fast-forward
  push of `main` only. Resolve divergence without force. The release authorization
  below is specific to MyType. Do not push other repositories or import unrelated history.
- Check for concurrent edits in the integration checkout, preserve them, and
  resolve conflicts before proceeding. Verify the task commit is reachable from
  `main`; if a scoped transplant is necessary, record and verify its replacement
  commit instead of forcing an unrelated branch into the product.
- Start subsequent changes and packaging from the updated integration baseline.
  A review reminder at packaging time is only a backstop, not the merge workflow.
- If the work is unfinished, validation fails, or integration is unresolved,
  continue resolving that task; do not report it complete or proceed to a
  dependent iteration. Explicitly abandoned work stays identified as unmerged
  and must not be silently included.

### 每次产品更新都要发版

- 用户已长期授权。每次完成 MyType 功能更新或修复，包括先安装到本机体验的更新，都要在同一任务内从已同步的 `main` 发布到 `duroey/MyType` 的 GitHub Releases，设为 Latest 并验证公网下载和应用内更新。无需再等用户说“发版”。只推源码、只装本机或只建草稿均未完成交付。
- 按 [mytype-release](.agents/skills/mytype-release/SKILL.md#github-发版必备文件) 递增版本和构建号，在同一 Release 同时提供标准版完整 DMG、签名增量补丁、签名更新清单及校验值。保护已有离线更新入口，不公开豆包离线引擎或权重。
- 用户明确要求仅本地、暂不发布时遵从当次要求。纯文档、纯测试、仅发版元数据变更和同一已发布版本的重装不重复发版。发布受阻时记录具体缺口，继续解决，不能将未上线的更新标为已交付。

### MyType 与 Pet 的接口变更

MyType 负责 macOS 客户端，Pet 仓库负责硬件固件和小狗模型。MyType 通过 `hardware/pet` 子模块固定配套的 Pet 提交。

- 任一端修改电脑与 Pet 之间的接口时，都要核对发送端和接收端的实现。用同一条受影响的消息验证双方对字段、协议版本和状态含义的理解一致，并检查仍需支持的新旧版本能否配合工作。
- 如果需要修改 Pet，先把改动提交并合入 Pet 的本地 `main`。在 MyType 中让 `hardware/pet` 检出验证过的确切提交，用 `git add hardware/pet` 把新指针和配套的桌面改动一起提交。即使此次接口变更只涉及固件代码，也要在 MyType 提交更新后的指针。
- 合入 MyType 本地 `main` 后，核对 `git ls-tree HEAD hardware/pet` 记录的提交号和 `git -C hardware/pet rev-parse HEAD` 的输出，两者都应与验证通过的 Pet 提交号一致。

## Build & Run

### Mandatory MyType packaging skill

For every MyType packaging, local installation, experience-build, or distribution
request, use [`mytype-release`](.agents/skills/mytype-release/SKILL.md) and complete
its checklist with evidence. Read the repository copy directly even when the
session's skill catalog has not refreshed; the optional local discovery entry is
`${CODEX_HOME:-$HOME/.codex}/skills/mytype-release`. Do not look for the obsolete
`type4me-deploy` skill or silently skip the checklist.

Check other worktrees for promised but uncommitted/unmerged features before
building. Use `main` as the integrated baseline and reuse an existing checkout;
packaging alone is not a reason to create a branch or worktree. A build from an
isolated feature branch is not the complete experience version until integration
has been verified. Preserve existing authorization and backup choices; do not
ask the user to approve the same installation again.

```bash
# Qwen3-ASR server setup (optional, Apple Silicon only)
cd qwen3-asr-server && python3.12 -m venv .venv && source .venv/bin/activate && pip install -r requirements.txt && cd ..

# Optional: local SenseVoice, Silero VAD, and punctuation module (~5 min, requires cmake)
bash scripts/build-sherpa.sh

swift build -c release
```

The built binary is at `.build/release/Type4Me`.

- “本地部署”“装一下”“给我体验”等请求默认授权按正式 MyType 应用流程打包并替换 `/Applications/MyType.app`。按用户已明确的备份要求执行；未指定时先备份。保留 `com.mytype.app`、当前安装版的签名身份及 designated requirement，完成构建、签名与安装完整性检查后交给用户体验。仅在用户明确要求 Dev 版时使用独立 Dev app。
- 本地 UI 迭代的测试和实际体验默认交给用户。除非用户明确要求，不自行运行测试套件、操作界面测试、切换设置或启动录音；仅完成必要的编译、签名、备份和安装完整性检查。用户提供的截图和体验反馈是下一轮调整依据。
- MyType 正式版当前面向 Apple Silicon。本机打包和覆盖安装直接使用 `scripts/package-app.sh`，设置 `APP_FLAVOR=mytype VARIANT=pure ARCH=arm64` 和递增的 `APP_BUILD`。架构随产品默认值自动选择。按下方 Build Variants 规则处理编译 marker 并在打包后恢复。需要 DMG 时使用 `scripts/build-dmg.sh`，明确要求 Dev 版时使用 `scripts/dev-run.sh`。
- 本机更新保留已有的豆包离线识别。安装版内含 `Contents/Resources/DoubaoOffline` 时，通过 `DOUBAO_OFFLINE_RUNTIME_DIR` 将该运行时和模型打入候选包，安装前按打包清单验证。该能力可以随 `pure` 变体交付。
- 打包脚本不负责安装或启动。替换前检查候选应用的标识、版本、架构、签名及 designated requirement，等当前录音结束后再安装；启动后核对实际运行路径、版本与启动日志。
- Follow the product update release rule above. Keep the archived `official` subscription variant disabled.

## Build Variants

Two supported product variants are built from the same codebase via conditional compilation flags. The table gives architectures for upstream Type4Me (`APP_FLAVOR=public`). MyType uses `arm64` for both supported variants. The compact CppJieba experiment is an independent optional capability.

| Variant | `HAS_SHERPA_ONNX` | `HAS_CLOUD_SUBSCRIPTION` | Arch | Description |
|---------|---|---|---|---|
| **pure** | no | no | universal | Open-source cloud edition (BYOK API keys) |
| **official** | no | yes | universal | Archived subscription edition; the build script intentionally rejects it. |
| **local** | yes | no | arm64 | Open-source local edition (bundled SenseVoice + Qwen3-ASR) |

`ENABLE_CPPJIEBA=1` keeps `CppJiebaBridge/marker` visible while running `build-dmg.sh`, which adds the C++ bridge and compact dictionary resources. It defaults to `0`, so normal release packages do not pay the binary/resource cost until the experiment is explicitly enabled. A compiled build also has the local `tf_cppJiebaExperimentEnabled` runtime switch; disabling it falls back to `NLTokenizer` without rebuilding.

### Subscription paused (2026-04)

We are not developing the subscription feature for the foreseeable future. The
`Type4Me/CloudSubscription/marker` file has been renamed to
`marker.archived-no-subscription`, so `swift build`, `deploy.sh`, and
`build-dmg.sh VARIANT=pure|local` all default to the no-subscription path.
`build-dmg.sh VARIANT=official` now fails fast with re-enable instructions.

The `Type4Me/CloudSubscription/` source directory is preserved as-is for
future reactivation. To re-enable:

```bash
mv Type4Me/CloudSubscription/marker.archived-no-subscription \
   Type4Me/CloudSubscription/marker
swift package clean
```

Upstream Type4Me GitHub Releases ship `pure` (universal) and `local` (arm64).

### How it works

- `HAS_SHERPA_ONNX`: controlled by `Frameworks/sherpa-onnx.xcframework/Info.plist` presence (existing pattern)
- `HAS_CLOUD_SUBSCRIPTION`: controlled by `Type4Me/CloudSubscription/marker` file presence
- `Package.swift` detects these files at manifest evaluation time and sets compiler defines + source excludes
- `build-dmg.sh` temporarily hides marker files to build each variant

### Build commands

```bash
# Open-source cloud edition (no subscription, no local ASR)
VARIANT=pure bash scripts/build-dmg.sh

# Same edition with the compact CppJieba experiment enabled
ENABLE_CPPJIEBA=1 VARIANT=pure bash scripts/build-dmg.sh

# Open-source local edition (bundled models, Apple Silicon only)
VARIANT=local bash scripts/build-dmg.sh

# Official member edition — archived, see "Subscription paused" above.
# VARIANT=official bash scripts/build-dmg.sh
```

### Subscription code location

All subscription/cloud-proxy code lives in `Type4Me/CloudSubscription/`. Main code uses `#if HAS_CLOUD_SUBSCRIPTION` guards; when the marker is absent, the directory is excluded from compilation entirely.

**Important**: SPM caches manifest evaluation in `~/Library/Caches/org.swift.swiftpm`. When switching variants manually (not via build-dmg.sh), clear this cache: `rm -rf .build ~/Library/Caches/org.swift.swiftpm`

## ASR Provider Architecture

Multi-provider ASR support via `ASRProvider` enum + `ASRProviderConfig` protocol + `ASRProviderRegistry`.

- `ASRProvider` enum: 23 standard cases (`sherpa`, `apple`, international and China cloud providers, and `custom`), plus conditional `cloud` when `HAS_CLOUD_SUBSCRIPTION` is enabled.
- Each provider has its own Config type (e.g., `SherpaASRConfig`, `VolcanoASRConfig`, `MetaMuseASRConfig`) defining `credentialFields` for dynamic UI rendering
- `ASRProviderRegistry`: maps provider to config type + client factory; `capabilities` indicates availability and streaming support
- **Recognition mode**: a provider entry with a `batch` variant exposes a `recognitionMode` credential (`streaming` / `batch`, default `streaming`). Its config adopts `ASRRecognitionModeConfigurable`; use `createClient(for:config:)` and `capabilities(for:config:)` inside a session so the mode captured at start is used. Fields can be scoped with `CredentialField.visibleModes`. Synchronous batch uploads share `BufferedBatchASRClient` + a `BatchASRTranscriber` (`Type4Me/Protocol/BatchASRTranscribers.swift`).
- **Fully implemented**: Apple Speech (streaming); Volcano, StepFun, Deepgram, Cartesia, AssemblyAI, ElevenLabs, Gemini, Grok, Soniox, Bailian, Baidu, Meta Muse, and Microsoft Azure MAI-Transcribe-2-Streaming (streaming); StepFun, Bailian, Gemini, ElevenLabs, Grok, and Microsoft Azure MAI-Transcribe-2 (selectable batch mode); MiMo and OpenAI (batch only); and Sherpa/SenseVoice when `HAS_SHERPA_ONNX` is enabled.
- **Config only (no client)**: google, aws, aliyun, tencent, iflytek, custom

### Adding a New Provider

1. Create a Config file in `Type4Me/ASR/Providers/`, implementing `ASRProviderConfig`
2. Write the client (implementing `SpeechRecognizer` protocol)
3. Register `createClient` in `ASRProviderRegistry.all`


### LLM Provider Inclusion Policy

- Built-in first-class LLM providers are reserved for primary foundation model vendors (e.g., OpenAI, Anthropic, Google Gemini, DeepSeek, Moonshot, Baidu, Xiaomi MiMo, Ollama, etc.) and established baseline routers (OpenRouter).
- Commercial third-party aggregation routers/gateways (such as Requesty, API Route, and similar services) should connect via the built-in **Custom OpenAI Compatible** provider (`.custom`) using their respective base URL and API key, rather than being added as dedicated first-class entries. This prevents the provider menu from turning into an uncurated directory of third-party proxy gateways.
## Local ASR Architecture (SenseVoice + Qwen3-ASR)

### Dual-Engine Design
- **SenseVoice**: Native sherpa-onnx integration (Swift), provides real-time streaming recognition (partial results as you speak). No Python dependency.
- **Qwen3-ASR** (`qwen3-asr-server/`): Python WebSocket service using MLX (Metal GPU), provides final calibration on complete audio for higher accuracy. Apple Silicon only.
- `SenseVoiceServerManager`: manages the Qwen3-ASR Python server process, auto-detects Apple Silicon vs Intel, assigns dynamic ports, saves PIDs for graceful shutdown

### Recognition Pipeline
1. `SenseVoiceASRClient` runs native sherpa-onnx recognition with Silero VAD for streaming partial results.
2. `SenseVoiceWSClient` connects to the local Qwen3-ASR Python service for speculative and final calibration.
3. Three modes: SenseVoice streaming only, Qwen3-only (final result), or hybrid (SenseVoice streaming + Qwen3 final calibration)
4. Qwen3 incremental speculative transcription with debounce for progressive results
5. `SherpaPunctuationProcessor` optionally performs CT-Transformer punctuation restoration when Sherpa is available.

### Models
- One streaming model in `ModelManager.StreamingModel`: `senseVoiceSmall` (~228MB, zh/en/yue/ja/ko)
- Auxiliary models: `offlineParaformer` (~700MB), `punctuation` CT-Transformer (~72MB), and `sileroVad` (~2MB)
- Models are stored at `~/Library/Application Support/Type4Me/models/`; most are downloaded as tar.bz2 archives, while Silero VAD is a single ONNX file.

### SherpaOnnx Integration (optional local ASR, VAD, and punctuation)
- `SherpaOnnxBridge.swift` — Swift wrapper over C API (no Obj-C bridging header needed)
- `sherpa-onnx.xcframework` — built locally via `scripts/build-sherpa.sh`, not checked into git
- `Package.swift` uses runtime detection: `hasSherpaFramework` flag conditionally defines `HAS_SHERPA_ONNX` and links SherpaOnnxLib

## Download Manager (`ModelManager`)

- Progress tracking via delegate-based `URLSession.downloadTask` (NOT async `session.download()` which doesn't report progress)
- **Resumable downloads**: captures `NSURLSessionDownloadTaskResumeData` from errors, uses `downloadTask(withResumeData:)` to resume
- Auto-retry up to N times with exponential backoff
- Active sessions stored in `activeSessions` dict for cancellation via `invalidateAndCancel()`
- Cancel clears: activeTasks, activeSessions, downloadProgress, resumeData

## Credential Storage

Credentials use a hybrid storage model:
- **Secure fields** (`isSecure: true` in CredentialField, e.g. API keys): stored in macOS Keychain (`com.type4me.grouped` / `com.type4me.scalar` services)
- **Non-secure fields** (model, language, etc.): stored in `~/Library/Application Support/Type4Me/credentials.json` (file permissions 0600)
- Auto-migration on first launch moves existing secure fields from JSON to Keychain

**Do not rely on environment variables** for credentials in production. GUI-launched apps cannot read shell env vars from `~/.zshrc`. Credentials must be configured through the Settings UI.

### credentials.json Structure (non-secure fields only)

```json
{
    "tf_asr_volcano": { "appKey": "...", "resourceId": "..." },
    "tf_asr_openai": {},
    "tf_llmModel": "...",
    "tf_llmBaseURL": "..."
}
```

API keys and other secure values are stored in Keychain, not in this file.

## Permissions Required

| Permission | Purpose |
|---|---|
| Microphone | Audio capture |
| Speech Recognition | Apple Speech recognition engine |
| Accessibility | Global hotkey listening + text injection into other apps |

## Key Files

| Path | Responsibility |
|---|---|
| `Type4Me/ASR/ASRProvider.swift` | Provider enum + protocol + CredentialField |
| `Type4Me/ASR/ASRProviderRegistry.swift` | Registry: provider → config + client factory + capabilities |
| `Type4Me/ASR/Providers/*.swift` | Per-vendor Config implementations |
| `Type4Me/ASR/SpeechRecognizer.swift` | SpeechRecognizer protocol + LLMConfig + event types |
| `Type4Me/ASR/SenseVoiceASRClient.swift` | Native Sherpa/Silero streaming local ASR |
| `Type4Me/ASR/SenseVoiceWSClient.swift` | Qwen3-ASR speculative and final-calibration client |
| `Type4Me/ASR/VolcASRClient.swift` | Cloud streaming ASR (Volcano, WebSocket) |
| `Type4Me/ASR/DeepgramASRClient.swift` | Cloud streaming ASR (Deepgram, WebSocket) |
| `Type4Me/ASR/ElevenLabsASRClient.swift` | Cloud streaming ASR (ElevenLabs Scribe v2, WebSocket) |
| `Type4Me/ASR/StepFunASRClient.swift` | Cloud streaming ASR (StepFun, WebSocket) |
| `Type4Me/Protocol/StepFunASRProtocol.swift` | StepFun realtime wire format and response parsing |
| `Type4Me/ASR/GeminiASRClient.swift` | Cloud streaming ASR (Gemini Live API, model selectable) |
| `Type4Me/Protocol/GeminiTranscribeProtocol.swift` | Gemini Live wire format: setup/audio messages, response parsing |
| `Type4Me/ASR/GeminiConnectionGate.swift` | Gemini connection gate, close tracker, WebSocket delegate |
| `Type4Me/ASR/AzureMAIASRClient.swift` | Cloud streaming ASR (Microsoft Foundry Realtime API, MAI-Transcribe-2-Streaming) |
| `Type4Me/Protocol/AzureMAIProtocol.swift` | MAI Realtime wire format: session.update, append/commit, delta/intermediate/completed parsing |
| `Type4Me/ASR/OpenAIASRClient.swift` | Cloud batch ASR (OpenAI, REST) |
| `Type4Me/ASR/MiMoASRClient.swift` | Cloud batch ASR (Xiaomi MiMo, REST/SSE) |
| `Type4Me/ASR/SherpaPunctuationProcessor.swift` | Optional punctuation restoration (SherpaOnnx) |
| `Type4Me/Bridge/SherpaOnnxBridge.swift` | SherpaOnnx C API Swift bridge (conditional) |
| `Type4Me/Services/SenseVoiceServerManager.swift` | Local Qwen3-ASR Python server lifecycle |
| `Type4Me/Session/RecognitionSession.swift` | Core state machine: record → ASR → inject |
| `Type4Me/Audio/AudioCaptureEngine.swift` | Audio capture, `getRecordedAudio()` returns full recording |
| `Type4Me/UI/AppState.swift` | `ProcessingMode` definition, built-in mode list |
| `Type4Me/Services/ModeStorage.swift` | Persistent processing-mode configuration and migration |
| `Type4Me/Services/TextOutputFormatter.swift` | Shared final-output formatting, including punctuation policies |
| `Type4Me/Services/ModelManager.swift` | SenseVoice model download, validation, selection |
| `Type4Me/Services/KeychainService.swift` | Credential read/write (provider groups + migration) |
| `Type4Me/Services/HotwordStorage.swift` | ASR hotword storage (UserDefaults) |
| `Type4Me/Database/HistoryStore.swift` | Persistent transcription and processing history |
| `Type4MeIntelliSenseCore/` | Intelli Sense context, guard, and preference-learning core |
| `Type4MeReviseCore/` | Voice Revise tracking, slot targeting, and replacement core |
| `Type4Me/LLM/LLMProvider.swift` | 15 LLM providers, including Xiaomi MiMo, Codex CLI, and local Ollama |
| `Type4Me/LLM/LLMProviderRegistry.swift` | LLM provider → config + client factory |
| `Type4Me/Session/SoundFeedback.swift` | Start/stop/error sounds, multiple sound styles |
| `qwen3-asr-server/server.py` | Qwen3-ASR calibration engine (MLX/Metal, Apple Silicon) |
| `scripts/dev-run.sh` | Signed Dev App build, install, and launch |
| `scripts/deploy.sh` | Build + deploy + launch |
| `scripts/build-sherpa.sh` | Build sherpa-onnx.xcframework for optional local ASR features |

## Development Lessons & Patterns

### Streaming ASR: Duplicate Text Prevention
- Streaming ASR emits partial results that get replaced by final results
- Must track `confirmedText` (finalized segments) separately from `currentPartial`
- Display `confirmedText + currentPartial`, replace partial on each update, append on segment finalization
- Endpoint detection signals segment boundaries

### First-Character Accuracy
- Recording start sound bleeds into first ~400ms of audio
- Solution: skip initial 6400 samples (at 16kHz) in the ASR client before feeding to recognizer
- This dramatically improves first-character recognition accuracy

### URLSession Download Progress
- `async let (url, response) = session.download(for: request)` does NOT trigger delegate progress callbacks
- Must use `session.downloadTask(with:)` + `DownloadProgressDelegate` for real-time progress
- Store URLSession reference in a dict for proper cancellation

### Large File Downloads
- Keep large binaries out of the repository; build the optional Sherpa framework locally with `scripts/build-sherpa.sh`
- For downloads >100MB, connection drops are common (error -1005)
- `NSURLSessionDownloadTaskResumeData` in error's userInfo enables resume
- Also check `NSUnderlyingErrorKey` for nested resume data

### UI Patterns
- Dangerous actions (delete) should require two-step confirmation (show button → confirm)
- Undownloaded items shouldn't show selection UI (radio buttons) — show download button instead
- Test/action buttons should be spatially separated from destructive actions
- Download progress UI must use `@Published` properties on `@MainActor` for SwiftUI updates

### Localization & Language Adaptation (Mandatory)
- Chinese and English are first-class product languages. Any user-facing copy in a new or changed screen, menu, popover, dialog, floating bar, indicator, or accessibility label must have Chinese and English equivalents.
- Switching `tf_language` must update every currently visible user-facing surface without an app relaunch. Persistent surfaces such as `MenuBarExtra`, floating/non-activating panels, overlays, and existing settings windows must observe the setting (for example, with `@AppStorage`) rather than capture a launch-time string.
- Persist semantic values, stable IDs, and user-entered text—not a single-language UI string as the only source of truth. Render Type4Me-provided labels at display time for the selected language.
- System-provided `ProcessingMode` names must be rendered through `localizedDisplayName` (or an explicitly equivalent language-aware API), never through the persisted raw `name`. A custom mode name or a user-renamed system mode must remain verbatim and must not be auto-translated.
- Add or update automated coverage for language-sensitive behavior, including switching between Chinese and English for changed persistent UI paths. Review both languages before declaring a UI change complete.

### Git Workflow
- `sherpa-onnx.xcframework` is not committed; `.gitignore` it and build it locally with `scripts/build-sherpa.sh`.
- Before opening or updating a PR, run `git fetch origin && git rebase origin/main` when the requested workflow calls for a rebase.
- Resolve conflicts by preserving the intended behavior from both sides and re-run the relevant tests.
- After rebasing a published work branch, update that branch with `--force-with-lease`; never use a blind force push.
- Never force-push an integration branch. Follow the immediate sync rule above for `origin/main`.

### Package.swift Conditional Dependencies
```swift
let hasSherpaFramework = FileManager.default.fileExists(
    atPath: packageDir + "/Frameworks/sherpa-onnx.xcframework/Info.plist"
)
// Conditionally add binary target and linker settings
```
This allows the project to build even without the framework (graceful degradation).

### Sound Feedback
- `StartSoundStyle` enum: off, chime, keyboard, waterDrop1, waterDrop2
- Bundled WAV files in `Type4Me/Resources/Sounds/`, copied to app bundle by deploy.sh
- Use cached `AVAudioPlayer` instances for playback
- Sound selection persisted via UserDefaults key `tf_startSound`
