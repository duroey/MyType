#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && /bin/pwd -P)"
APP_FLAVOR="${APP_FLAVOR:-mytype}"  # mytype, public, or personal

case "$APP_FLAVOR" in
    mytype)
        APP_NAME="${APP_NAME:-MyType}"
        APP_BUNDLE_ID="${APP_BUNDLE_ID:-com.mytype.app}"
        URL_SCHEME="${URL_SCHEME:-mytype}"
        ;;
    public)
        APP_NAME="${APP_NAME:-Type4Me}"
        APP_BUNDLE_ID="${APP_BUNDLE_ID:-com.type4me.app}"
        URL_SCHEME="${URL_SCHEME:-type4me}"
        ;;
    personal)
        APP_NAME="${APP_NAME:-Type4Me CtriXin}"
        APP_BUNDLE_ID="${APP_BUNDLE_ID:-com.ctrixin.type4me}"
        URL_SCHEME="${URL_SCHEME:-type4me-ctrixin}"
        ;;
    *)
        echo "ERROR: Unknown APP_FLAVOR=$APP_FLAVOR (expected mytype, public, or personal)"
        exit 1
        ;;
esac

# Keep local product packages on the integrated feature baseline before accessing signing keys.
if [ "$APP_FLAVOR" = "mytype" ] \
    && git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if git -C "$PROJECT_DIR" show-ref --verify --quiet refs/heads/main \
        && ! git -C "$PROJECT_DIR" merge-base --is-ancestor refs/heads/main HEAD; then
        echo "ERROR: This checkout does not include current main. Merge main before packaging MyType."
        exit 1
    fi
    echo "Packaging source: $(git -C "$PROJECT_DIR" rev-parse --short HEAD)"
fi

APP_PATH="${APP_PATH:-$PROJECT_DIR/dist/${APP_NAME}.app}"
APP_EXECUTABLE="${APP_EXECUTABLE:-Type4Me}"
APP_ICON_NAME="${APP_ICON_NAME:-AppIcon}"
APP_VERSION="${APP_VERSION:-2.11.10}"
APP_BUILD="${APP_BUILD:-1}"
MIN_SYSTEM_VERSION="${MIN_SYSTEM_VERSION:-14.0}"
VARIANT="${VARIANT:-cloud}"    # cloud or local
if [ "$APP_FLAVOR" = "mytype" ]; then
    ARCH="${ARCH:-arm64}"
    if [ "$ARCH" != "arm64" ]; then
        echo "ERROR: MyType supports Apple Silicon only. Use ARCH=arm64."
        exit 1
    fi
else
    ARCH="${ARCH:-universal}"
fi
BUNDLED_CREDENTIALS_FILE="${BUNDLED_CREDENTIALS_FILE:-}"
DOUBAO_OFFLINE_RUNTIME_DIR="${DOUBAO_OFFLINE_RUNTIME_DIR:-}"
DOUBAO_BUNDLE_DIR="$APP_PATH/Contents/Resources/DoubaoOffline"
if [ -n "$DOUBAO_OFFLINE_RUNTIME_DIR" ]; then
    if [ "$ARCH" != "arm64" ]; then
        echo "ERROR: Bundled offline speech requires an arm64-only application."
        exit 1
    fi
    python3 "$PROJECT_DIR/scripts/bundle-doubao-offline-runtime.py" \
        --runtime-directory "$DOUBAO_OFFLINE_RUNTIME_DIR" \
        --deployment-target "$MIN_SYSTEM_VERSION" --validate-only
elif [ -e "$DOUBAO_BUNDLE_DIR" ]; then
    echo "ERROR: Candidate contains an old offline runtime. Use a fresh APP_PATH."
    exit 1
fi
# Agent conversation search is part of every MyType package, including first installation.
# Reject an omitted helper or a newer deployment target before building or signing.
if [ "$APP_FLAVOR" = "mytype" ] || [ -n "${AGENTSVIEW_BINARY:-}" ]; then
    if [ -z "${AGENTSVIEW_BINARY:-}" ] || [ ! -f "${AGENTSVIEW_LICENSE:-}" ] \
        || [ ! -s "${AGENTSVIEW_LICENSE:-}" ] || [ ! -r "${AGENTSVIEW_LICENSE:-}" ]; then
        echo "ERROR: A packaged AgentsView helper and its license are required."
        echo "       Set AGENTSVIEW_BINARY and AGENTSVIEW_LICENSE to the compatible release component."
        exit 1
    fi
    HELPER_VALIDATION_ARGS=(--binary "$AGENTSVIEW_BINARY" --arch "$ARCH" --deployment-target "$MIN_SYSTEM_VERSION")
    if [ "$APP_FLAVOR" = "mytype" ]; then
        HELPER_VALIDATION_ARGS+=(--require-workbuddy-account-scope --require-compact-dialogue)
    fi
    python3 "$PROJECT_DIR/scripts/validate-agent-index-helper.py" "${HELPER_VALIDATION_ARGS[@]}"
fi
ACTIVE_SPEAKER_SOURCE_DIR="$PROJECT_DIR/Type4Me/Resources/ActiveSpeaker"
COMPANION_SOURCE_DIR="$PROJECT_DIR/Type4Me/Resources/Companion"
for companion_artwork in puppy-alert.png puppy-resting.png; do
    if [ ! -s "$COMPANION_SOURCE_DIR/$companion_artwork" ]; then
        echo "ERROR: Required companion artwork is missing: $companion_artwork"
        exit 1
    fi
done
ACTIVE_SPEAKER_MODEL="$ACTIVE_SPEAKER_SOURCE_DIR/ActiveSpeaker.mlpackage"
OWNER_FACE_SOURCE_DIR="$PROJECT_DIR/Type4Me/Resources/OwnerFace"
OWNER_FACE_MODEL="$OWNER_FACE_SOURCE_DIR/OwnerFace.mlpackage"
for active_speaker_source in \
    "$ACTIVE_SPEAKER_MODEL/Manifest.json" \
    "$ACTIVE_SPEAKER_SOURCE_DIR/LR-ASD-LICENSE" \
    "$ACTIVE_SPEAKER_SOURCE_DIR/source.json"; do
    if [ ! -s "$active_speaker_source" ]; then
        echo "ERROR: Required active-speaker model or notice is missing: $active_speaker_source"
        exit 1
    fi
done
for owner_face_source in \
    "$OWNER_FACE_MODEL/Manifest.json" \
    "$OWNER_FACE_SOURCE_DIR/EdgeFace-CODE-LICENSE" \
    "$OWNER_FACE_SOURCE_DIR/EdgeFace-WEIGHTS-LICENSE" \
    "$OWNER_FACE_SOURCE_DIR/source.json"; do
    if [ ! -s "$owner_face_source" ]; then
        echo "ERROR: Required owner-face model or notice is missing: $owner_face_source"
        exit 1
    fi
done
if ! xcrun --find coremlcompiler >/dev/null 2>&1; then
    echo "ERROR: Active-speaker packaging requires the Core ML compiler from Xcode."
    exit 1
fi
# Base (development region: en) usage descriptions written to Info.plist.
# Used on English systems and as fallback for other non-localized languages.
# Can be overridden via environment variables.
MICROPHONE_USAGE_DESCRIPTION="${MICROPHONE_USAGE_DESCRIPTION:-mytype needs microphone access to capture your voice for transcription.}"
CAMERA_USAGE_DESCRIPTION="${CAMERA_USAGE_DESCRIPTION:-MyType uses the camera locally to detect when you face the screen and speak before starting automatic dictation. Camera frames are not saved or uploaded.}"
LOCAL_NETWORK_USAGE_DESCRIPTION="MyType connects to your paired Pet on this network for its camera, microphone, and display."
SPEECH_RECOGNITION_USAGE_DESCRIPTION="${SPEECH_RECOGNITION_USAGE_DESCRIPTION:-mytype needs speech recognition access to transcribe your voice into text.}"
APPLE_EVENTS_USAGE_DESCRIPTION="${APPLE_EVENTS_USAGE_DESCRIPTION:-mytype needs permission to control other applications to perform automation actions.}"

# Simplified Chinese (zh-Hans) usage descriptions written to zh-Hans.lproj/InfoPlist.strings.
# Used on Chinese systems. Can be overridden via environment variables.
ZH_HANS_MICROPHONE_USAGE_DESCRIPTION="${ZH_HANS_MICROPHONE_USAGE_DESCRIPTION:-${MICROPHONE_USAGE_DESCRIPTION_ZH_HANS:-mytype 需要访问麦克风以录制语音并将其转换为文本。}}"
ZH_HANS_CAMERA_USAGE_DESCRIPTION="${ZH_HANS_CAMERA_USAGE_DESCRIPTION:-MyType 在本机通过摄像头判断你是否面向屏幕并开口，再启动自动听写。摄像头画面不会保存或上传。}"
ZH_HANS_SPEECH_RECOGNITION_USAGE_DESCRIPTION="${ZH_HANS_SPEECH_RECOGNITION_USAGE_DESCRIPTION:-${SPEECH_RECOGNITION_USAGE_DESCRIPTION_ZH_HANS:-mytype 需要语音识别权限以将你的语音转写为文字。}}"
ZH_HANS_APPLE_EVENTS_USAGE_DESCRIPTION="${ZH_HANS_APPLE_EVENTS_USAGE_DESCRIPTION:-${APPLE_EVENTS_USAGE_DESCRIPTION_ZH_HANS:-mytype 需要控制其他应用程序以执行系统自动化操作。}}"
INFO_PLIST="$APP_PATH/Contents/Info.plist"

ENTITLEMENTS="$PROJECT_DIR/entitlements.plist"
LOCAL_SIGNING_IDENTITY="${LOCAL_SIGNING_IDENTITY:-MyType}"

codesign_file() {
    local target="$1"
    shift
    if [ "$SIGNING_IDENTITY" = "-" ]; then
        return 0
    fi
    codesign --force --options runtime "${CODESIGN_TIMESTAMP_ARGS[@]}" --sign "$SIGNING_IDENTITY" "$@" "$target"
}

codesign_macho_tree() {
    local root="$1"
    [ -d "$root" ] || return 0
    while IFS= read -r f; do
        if file "$f" | grep -q "Mach-O"; then
            codesign_file "$f"
        fi
    done < <(find "$root" -type f \( -name "*.dylib" -o -name "*.so" -o -perm -111 \))
}

# Sign the offline runtime in dependency order, including files named *.bundle.
# Args:
#   $1: Fresh runtime copied into this candidate application.
codesign_doubao_runtime() {
    local root="$1"
    [ -d "$root" ] || return 0
    local image
    while IFS= read -r -d '' image; do
        if file -b "$image" | grep -q "Mach-O"; then
            codesign --force --options runtime "${CODESIGN_TIMESTAMP_ARGS[@]}" \
                --sign "$SIGNING_IDENTITY" "$image"
        fi
    done < <(find "$root/Frameworks" -type f -print0)
    while IFS= read -r -d '' image; do
        codesign --force --options runtime "${CODESIGN_TIMESTAMP_ARGS[@]}" \
            --sign "$SIGNING_IDENTITY" "$image"
    done < <(find "$root/Frameworks" -depth -type d -name '*.framework' -print0)
    codesign --force --options runtime "${CODESIGN_TIMESTAMP_ARGS[@]}" \
        --sign "$SIGNING_IDENTITY" "$root/DoubaoEngine.bundle"
    # Self-signed identities have no Team ID; their worker must allow the native dlopen.
    codesign --force --options runtime "${CODESIGN_TIMESTAMP_ARGS[@]}" \
        --sign "$SIGNING_IDENTITY" \
        --entitlements "$PROJECT_DIR/scripts/doubao-offline-worker.entitlements.plist" \
        "$root/bin/MyTypeDoubaoWorker"
    codesign --verify --strict "$root/DoubaoEngine.bundle"
    codesign --verify --strict "$root/bin/MyTypeDoubaoWorker"
    while IFS= read -r -d '' image; do
        codesign --verify --deep --strict "$image"
    done < <(find "$root/Frameworks" -depth -type d -name '*.framework' -print0)
}

# Compiles the native model before signing, preserving its required bundle subdirectory.
compile_active_speaker_model() {
    local resource_dir="$APP_PATH/Contents/Resources/ActiveSpeaker"
    local compiled_model="$resource_dir/ActiveSpeaker.mlmodelc"
    local minimum_macos
    local specification_version
    mkdir -p "$resource_dir"
    # This is a generated candidate resource; discard an old compiled copy so a
    # repeated package cannot retain stale model files from a previous conversion.
    rm -rf "$compiled_model"
    if ! xcrun coremlcompiler compile "$ACTIVE_SPEAKER_MODEL" "$resource_dir"; then
        echo "ERROR: Failed to compile the bundled active-speaker model."
        exit 1
    fi
    if [ ! -s "$compiled_model/coremldata.bin" ] || [ ! -s "$compiled_model/metadata.json" ]; then
        echo "ERROR: ActiveSpeaker.mlmodelc was not generated at the expected resource path."
        exit 1
    fi
    if ! minimum_macos="$(plutil -extract 0.availability.macOS raw -o - "$compiled_model/metadata.json")" \
        || ! specification_version="$(plutil -extract 0.specificationVersion raw -o - "$compiled_model/metadata.json")"; then
        echo "ERROR: Active-speaker compiled metadata is missing its deployment compatibility."
        exit 1
    fi
    if [ "$minimum_macos" != "14.0" ] || [ "$specification_version" != "8" ]; then
        echo "ERROR: Active-speaker model must retain macOS 14.0 / specification 8 compatibility."
        exit 1
    fi
    cp "$ACTIVE_SPEAKER_SOURCE_DIR/LR-ASD-LICENSE" "$resource_dir/LR-ASD-LICENSE"
    cp "$ACTIVE_SPEAKER_SOURCE_DIR/source.json" "$resource_dir/source.json"
}

# Compiles the identity model into the candidate app; personal templates are never packaged.
compile_owner_face_model() {
    local resource_dir="$APP_PATH/Contents/Resources/OwnerFace"
    local compiled_model="$resource_dir/OwnerFace.mlmodelc"
    local minimum_macos
    local specification_version
    mkdir -p "$resource_dir"
    rm -rf "$compiled_model"
    if ! xcrun coremlcompiler compile "$OWNER_FACE_MODEL" "$resource_dir"; then
        echo "ERROR: Failed to compile the bundled owner-face model."
        exit 1
    fi
    if [ ! -s "$compiled_model/coremldata.bin" ] || [ ! -s "$compiled_model/metadata.json" ]; then
        echo "ERROR: OwnerFace.mlmodelc was not generated at the expected resource path."
        exit 1
    fi
    if ! minimum_macos="$(plutil -extract 0.availability.macOS raw -o - "$compiled_model/metadata.json")" \
        || ! specification_version="$(plutil -extract 0.specificationVersion raw -o - "$compiled_model/metadata.json")" \
        || [ "$minimum_macos" != "14.0" ] || [ "$specification_version" != "8" ]; then
        echo "ERROR: Owner-face model must retain macOS 14.0 / specification 8 compatibility."
        exit 1
    fi
    cp "$OWNER_FACE_SOURCE_DIR/EdgeFace-CODE-LICENSE" "$resource_dir/EdgeFace-CODE-LICENSE"
    cp "$OWNER_FACE_SOURCE_DIR/EdgeFace-WEIGHTS-LICENSE" "$resource_dir/EdgeFace-WEIGHTS-LICENSE"
    cp "$OWNER_FACE_SOURCE_DIR/source.json" "$resource_dir/source.json"
}

if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    SIGNING_IDENTITY="$CODESIGN_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Developer ID Application"; then
    SIGNING_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -1 | sed 's/.*"\(.*\)"/\1/')
    echo "Using Developer ID: $SIGNING_IDENTITY"
# A self-signed local identity remains usable by codesign without global trust.
elif security find-certificate -c "$LOCAL_SIGNING_IDENTITY" >/dev/null 2>&1 \
    && security find-key -l "$LOCAL_SIGNING_IDENTITY" >/dev/null 2>&1; then
    SIGNING_IDENTITY="$LOCAL_SIGNING_IDENTITY"
    echo "Using local signing identity: $SIGNING_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Apple Development"; then
    SIGNING_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development" | head -1 | sed 's/.*"\(.*\)"/\1/')
    echo "Using Apple Development: $SIGNING_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Type4Me Dev"; then
    SIGNING_IDENTITY="Type4Me Dev"
else
    echo "ERROR: No signing identity found. Create '$LOCAL_SIGNING_IDENTITY' or explicitly set CODESIGN_IDENTITY='-' for ad-hoc signing."
    exit 1
fi

if [ "$SIGNING_IDENTITY" = "$LOCAL_SIGNING_IDENTITY" ] || [ "$SIGNING_IDENTITY" = "-" ]; then
    CODESIGN_TIMESTAMP_ARGS=(--timestamp=none)
else
    CODESIGN_TIMESTAMP_ARGS=(--timestamp)
fi

BINARY="${BINARY:-}"
if [ -z "$BINARY" ]; then
    BUILD_ARGS=(-c release --package-path "$PROJECT_DIR" --arch arm64)
    if [ -n "${SWIFTPM_SCRATCH_PATH:-}" ]; then
        BUILD_ARGS+=(--scratch-path "$SWIFTPM_SCRATCH_PATH")
    fi
    if [ "$ARCH" != "arm64" ]; then
        BUILD_ARGS+=(--arch x86_64)
    fi

    if [ "${SKIP_BUILD:-0}" != "1" ]; then
        if [ "$ARCH" = "arm64" ]; then
            echo "Building arm64 release..."
        else
            echo "Building universal release (arm64 + x86_64)..."
        fi
        swift build "${BUILD_ARGS[@]}"
    fi

    # Ask SwiftPM for the output of these exact build arguments to avoid stale binaries.
    BINARY_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
    if [ -z "$BINARY_DIR" ]; then
        echo "Build failed: SwiftPM did not report a binary directory"
        exit 1
    fi
    BINARY="$BINARY_DIR/Type4Me"
    if [ ! -f "$BINARY" ]; then
        echo "Build failed: binary not found at $BINARY"
        exit 1
    fi
    if ! archs="$(lipo -archs "$BINARY" 2>/dev/null)"; then
        echo "Build failed: cannot inspect binary architectures at $BINARY"
        exit 1
    fi
    if [ "$ARCH" = "universal" ]; then
        if ! echo "$archs" | grep -q "arm64" || ! echo "$archs" | grep -q "x86_64"; then
            echo "Build failed: expected arm64 and x86_64 at $BINARY, found $archs"
            exit 1
        fi
    elif ! echo "$archs" | grep -q "$ARCH"; then
        echo "Build failed: expected $ARCH at $BINARY, found $archs"
        exit 1
    fi
fi

if [ ! -f "$BINARY" ]; then
    echo "Build failed: binary not found"
    exit 1
fi

# Explicit BINARY inputs must obey the same product architecture as SwiftPM builds.
if [ "$APP_FLAVOR" = "mytype" ]; then
    if ! archs="$(lipo -archs "$BINARY" 2>/dev/null)" || [ "$archs" != "arm64" ]; then
        echo "Build failed: MyType requires an arm64-only executable at $BINARY"
        exit 1
    fi
fi

NATIVE_ARCHITECTURE_PLIST=""
if [ "$APP_FLAVOR" = "mytype" ]; then
    NATIVE_ARCHITECTURE_PLIST='    <key>LSArchitecturePriority</key>
    <array><string>arm64</string></array>
    <key>LSRequiresNativeExecution</key>
    <true/>'
fi

echo "Packaging app bundle at $APP_PATH..."
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
mkdir -p "$APP_PATH/Contents/Resources/Companion"
cp "$COMPANION_SOURCE_DIR/puppy-alert.png" "$COMPANION_SOURCE_DIR/puppy-resting.png" \
    "$APP_PATH/Contents/Resources/Companion/"
cp "$BINARY" "$APP_PATH/Contents/MacOS/$APP_EXECUTABLE"
cp "$PROJECT_DIR/Type4Me/Resources/${APP_ICON_NAME}.icns" "$APP_PATH/Contents/Resources/${APP_ICON_NAME}.icns" 2>/dev/null || true
mkdir -p "$APP_PATH/Contents/Resources/Assets"
cp "$PROJECT_DIR/Type4Me/Resources/Assets/"*.svg "$APP_PATH/Contents/Resources/Assets/"
cp "$PROJECT_DIR/Type4Me/Resources/MiniCPMDuplex.ipynb" "$APP_PATH/Contents/Resources/"
cp "$PROJECT_DIR/Type4Me/Resources/AgentsViewSearchConfig.json" "$APP_PATH/Contents/Resources/AgentsViewSearchConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentSearchQueryConfig.json" "$APP_PATH/Contents/Resources/AgentSearchQueryConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentHandoffConfig.json" "$APP_PATH/Contents/Resources/AgentHandoffConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentHandoffSuggestionConfig.json" "$APP_PATH/Contents/Resources/AgentHandoffSuggestionConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentIntentConfig.json" "$APP_PATH/Contents/Resources/AgentIntentConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentNewTaskConfig.json" "$APP_PATH/Contents/Resources/AgentNewTaskConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/CodexNativeNoFolderConfig.json" "$APP_PATH/Contents/Resources/CodexNativeNoFolderConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentIndexConfig.json" "$APP_PATH/Contents/Resources/AgentIndexConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentIndexBootstrapConfig.json" "$APP_PATH/Contents/Resources/AgentIndexBootstrapConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentNotificationConfig.json" "$APP_PATH/Contents/Resources/AgentNotificationConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/AgentEmbeddingConfig.json" "$APP_PATH/Contents/Resources/AgentEmbeddingConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/TextDeliveryConfig.json" "$APP_PATH/Contents/Resources/TextDeliveryConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/ContextCaptureConfig.json" "$APP_PATH/Contents/Resources/ContextCaptureConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/ProperNounReferenceConfig.json" "$APP_PATH/Contents/Resources/ProperNounReferenceConfig.json"
cp "$PROJECT_DIR/Type4Me/Resources/BoyaButtonConfig.json" "$APP_PATH/Contents/Resources/BoyaButtonConfig.json"
compile_active_speaker_model
compile_owner_face_model
# Embed only the release component verified above, never an unrelated PATH binary.
if [ -n "${AGENTSVIEW_BINARY:-}" ]; then
    mkdir -p "$APP_PATH/Contents/Helpers"
    # Do not inherit an owner's 0700/0600 modes when reusing a local component.
    install -m 0755 "$AGENTSVIEW_BINARY" "$APP_PATH/Contents/Helpers/agentsview"
    install -m 0644 "$AGENTSVIEW_LICENSE" "$APP_PATH/Contents/Resources/AGENTSVIEW_LICENSE"
fi
BINARY_DIR="$(dirname "$BINARY")"
# SwiftPM links Sparkle dynamically. Preserve framework symlinks, and copy its
# license from the same resolved artifact even with a custom build directory.
SPARKLE_SOURCE="$BINARY_DIR/Sparkle.framework"
SPARKLE_FRAMEWORK="$APP_PATH/Contents/Frameworks/Sparkle.framework"
SPARKLE_ROOT="$(cd "$BINARY_DIR" && pwd -P)"
while [ "$SPARKLE_ROOT" != "/" ] && [ ! -s "$SPARKLE_ROOT/artifacts/sparkle/Sparkle/LICENSE" ]; do
    SPARKLE_ROOT="$(dirname "$SPARKLE_ROOT")"
done
SPARKLE_LICENSE="$SPARKLE_ROOT/artifacts/sparkle/Sparkle/LICENSE"
if [ ! -f "$SPARKLE_SOURCE/Sparkle" ] || [ ! -s "$SPARKLE_LICENSE" ]; then
    echo "ERROR: Missing Sparkle.framework or license from this SwiftPM build."
    exit 1
fi
mkdir -p "$APP_PATH/Contents/Frameworks"
ditto "$SPARKLE_SOURCE" "$SPARKLE_FRAMEWORK"
cp "$SPARKLE_LICENSE" "$APP_PATH/Contents/Resources/SPARKLE_LICENSE"
find "$BINARY_DIR" -maxdepth 1 -name "*.bundle" -exec cp -R {} "$APP_PATH/Contents/Resources/" \; 2>/dev/null || true

if [ -f "$PROJECT_DIR/CppJiebaBridge/marker" ]; then
    mkdir -p "$APP_PATH/Contents/Resources/Jieba"
    cp "$PROJECT_DIR/Type4Me/Resources/Jieba/dict.txt.small" "$APP_PATH/Contents/Resources/Jieba/"
    cp "$PROJECT_DIR/Type4Me/Resources/Jieba/hmm_model.utf8" "$APP_PATH/Contents/Resources/Jieba/"
    cp "$PROJECT_DIR/Type4Me/Resources/Jieba/user.dict.utf8" "$APP_PATH/Contents/Resources/Jieba/"
    cp "$PROJECT_DIR/CppJiebaBridge/CPPJIEBA_LICENSE" "$APP_PATH/Contents/Resources/Jieba/"
    cp "$PROJECT_DIR/CppJiebaBridge/JIEBA_LICENSE" "$APP_PATH/Contents/Resources/Jieba/"
fi

cat >"$INFO_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_EXECUTABLE}</string>
    <key>CFBundleIconFile</key>
    <string>${APP_ICON_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${APP_BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_SYSTEM_VERSION}</string>
${NATIVE_ARCHITECTURE_PLIST}
    <key>NSMicrophoneUsageDescription</key>
    <string>${MICROPHONE_USAGE_DESCRIPTION}</string>
    <key>NSCameraUsageDescription</key>
    <string>${CAMERA_USAGE_DESCRIPTION}</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>${LOCAL_NETWORK_USAGE_DESCRIPTION}</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>${SPEECH_RECOGNITION_USAGE_DESCRIPTION}</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>${APPLE_EVENTS_USAGE_DESCRIPTION}</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>${APP_BUNDLE_ID}</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>${URL_SCHEME}</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

# Keep the offline runtime on its own feed. Never replace it with a smaller
# archive by accident. Other products and the Sherpa variant do not share it.
if [ "$APP_FLAVOR" = "mytype" ] && [ "$APP_BUNDLE_ID" = "com.mytype.app" ] && [ "$VARIANT" != "local" ]; then
    FEED_NAME=appcast.xml
    if [ -n "$DOUBAO_OFFLINE_RUNTIME_DIR" ]; then FEED_NAME=appcast-offline.xml; fi
    plutil -insert SUFeedURL -string "https://github.com/duroey/MyType/releases/latest/download/$FEED_NAME" "$INFO_PLIST"
    plutil -insert SUPublicEDKey -string "$(cat "$PROJECT_DIR/scripts/sparkle-public-key.txt")" "$INFO_PLIST"
    plutil -insert SURequireSignedFeed -bool YES "$INFO_PLIST"
    plutil -insert SURequireFeedBundleIdentifier -bool YES "$INFO_PLIST"
    plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$INFO_PLIST"
    plutil -insert SUEnableAutomaticChecks -bool YES "$INFO_PLIST"
    plutil -insert SUScheduledCheckInterval -integer 86400 "$INFO_PLIST"
    plutil -insert SUAllowsAutomaticUpdates -bool NO "$INFO_PLIST"
fi

mkdir -p "$APP_PATH/Contents/Resources/Sounds"
cp "$PROJECT_DIR/Type4Me/Resources/Sounds/"*.wav "$APP_PATH/Contents/Resources/Sounds/" 2>/dev/null || true

BUNDLED_CREDENTIALS_RESOURCE="$APP_PATH/Contents/Resources/MyTypeCredentials.json"
rm -f "$BUNDLED_CREDENTIALS_RESOURCE"
if [ -n "$BUNDLED_CREDENTIALS_FILE" ]; then
    if [ ! -f "$BUNDLED_CREDENTIALS_FILE" ]; then
        echo "ERROR: Bundled credential payload does not exist"
        exit 1
    fi
    if ! swift -e '
        import Foundation
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let data = try Data(contentsOf: url)
        _ = try JSONSerialization.jsonObject(with: data)
    ' "$BUNDLED_CREDENTIALS_FILE" >/dev/null 2>&1; then
        echo "ERROR: Bundled credential payload is not valid JSON"
        exit 1
    fi
    cp "$BUNDLED_CREDENTIALS_FILE" "$BUNDLED_CREDENTIALS_RESOURCE"
    chmod 600 "$BUNDLED_CREDENTIALS_RESOURCE"
    echo "Bundled credential bootstrap: enabled"
else
    echo "Bundled credential bootstrap: disabled"
fi

mkdir -p "$APP_PATH/Contents/Resources/Icons"
cp "$PROJECT_DIR/Type4Me/Resources/Icons/"*.png "$APP_PATH/Contents/Resources/Icons/" 2>/dev/null || true

# Localized resources (.lproj directories).
# Note: en.lproj is intentionally omitted because CFBundleDevelopmentRegion is "en"
# and base Info.plist provides English strings while respecting MICROPHONE_USAGE_DESCRIPTION etc. overrides.
# Remove existing en.lproj if present from prior builds to prevent masking Info.plist.
rm -rf "$APP_PATH/Contents/Resources/en.lproj"

for lproj_dir in "$PROJECT_DIR/Type4Me/Resources/"*.lproj; do
    [ -d "$lproj_dir" ] || continue
    lproj_name="$(basename "$lproj_dir")"
    [ "$lproj_name" != "en.lproj" ] || continue
    rm -rf "$APP_PATH/Contents/Resources/$lproj_name"
    cp -R "$lproj_dir" "$APP_PATH/Contents/Resources/"
done

# Generate zh-Hans.lproj/InfoPlist.strings with configured/overridden usage descriptions.
mkdir -p "$APP_PATH/Contents/Resources/zh-Hans.lproj"
cat >"$APP_PATH/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<EOF
/* mytype 权限用途说明（简体中文） */

"NSMicrophoneUsageDescription" = "${ZH_HANS_MICROPHONE_USAGE_DESCRIPTION}";

"NSCameraUsageDescription" = "${ZH_HANS_CAMERA_USAGE_DESCRIPTION}";
"NSLocalNetworkUsageDescription" = "MyType 通过局域网连接已配对的小狗，使用它的摄像头、麦克风并同步屏幕状态。";

"NSSpeechRecognitionUsageDescription" = "${ZH_HANS_SPEECH_RECOGNITION_USAGE_DESCRIPTION}";

"NSAppleEventsUsageDescription" = "${ZH_HANS_APPLE_EVENTS_USAGE_DESCRIPTION}";
EOF

# --- Models and local ASR server (local variant only) ---
if [ "$VARIANT" = "local" ]; then
    MODELS_DIR="$APP_PATH/Contents/Resources/Models"
    rm -rf "$MODELS_DIR"
    mkdir -p "$MODELS_DIR"

    # SenseVoice int8 model (~229MB)
    SHERPA_SV_MODEL="$HOME/Library/Application Support/mytype/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
    if [ ! -d "$SHERPA_SV_MODEL" ]; then
        SHERPA_SV_MODEL="$HOME/Library/Application Support/Type4Me/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
    fi
    if [ -d "$SHERPA_SV_MODEL" ]; then
        echo "Bundling sherpa-onnx SenseVoice int8 model..."
        cp -R "$SHERPA_SV_MODEL" "$MODELS_DIR/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
        echo "SenseVoice model bundled."
    else
        echo "ERROR: SenseVoice model not found at $SHERPA_SV_MODEL"
        exit 1
    fi

    # Silero VAD model (~0.6MB)
    SILERO_VAD_MODEL="$HOME/Library/Application Support/mytype/models/silero_vad"
    if [ ! -d "$SILERO_VAD_MODEL" ]; then
        SILERO_VAD_MODEL="$HOME/Library/Application Support/Type4Me/models/silero_vad"
    fi
    if [ -d "$SILERO_VAD_MODEL" ]; then
        echo "Bundling Silero VAD model..."
        cp -R "$SILERO_VAD_MODEL" "$MODELS_DIR/silero_vad"
        echo "Silero VAD model bundled."
    else
        echo "ERROR: Silero VAD model not found at $SILERO_VAD_MODEL"
        exit 1
    fi

    # Qwen3-ASR model (4-bit quantized, ~510MB)
    QWEN3_MODEL="${QWEN3_MODEL_PATH:-$HOME/.cache/modelscope/hub/models/Qwen/Qwen3-ASR-0.6B-4bit}"
    if [ -d "$QWEN3_MODEL" ]; then
        echo "Bundling Qwen3-ASR model (8-bit)..."
        mkdir -p "$MODELS_DIR/Qwen3-ASR"
        # Copy model weights (may be single file or sharded)
        cp "$QWEN3_MODEL"/model*.safetensors "$MODELS_DIR/Qwen3-ASR/" 2>/dev/null || true
        cp "$QWEN3_MODEL"/model.safetensors.index.json "$MODELS_DIR/Qwen3-ASR/" 2>/dev/null || true
        # Copy config and tokenizer files
        for f in config.json tokenizer_config.json vocab.json merges.txt \
                 generation_config.json preprocessor_config.json chat_template.json; do
            cp "$QWEN3_MODEL/$f" "$MODELS_DIR/Qwen3-ASR/" 2>/dev/null || true
        done
        echo "Qwen3-ASR model bundled."
    else
        echo "ERROR: Qwen3-ASR model not found at $QWEN3_MODEL"
        exit 1
    fi

    # qwen3-asr-server (PyInstaller dist)
    # Build automatically with MLX_METAL_JIT=ON for macOS 14+ compatibility.
    # Placed in Contents/Resources/ (not MacOS/) to avoid codesign treating
    # PyInstaller internals (.dist-info, python3.x dirs) as nested bundles.
    QWEN3_DIST="$PROJECT_DIR/qwen3-asr-server/dist/qwen3-asr-server"
    if [ "${SKIP_QWEN3_BUILD:-0}" != "1" ] && [ -f "$PROJECT_DIR/qwen3-asr-server/build.sh" ]; then
        echo "Building qwen3-asr-server (MLX JIT mode for macOS 14+ compat)..."
        bash "$PROJECT_DIR/qwen3-asr-server/build.sh"
    fi
    if [ -d "$QWEN3_DIST" ]; then
        echo "Bundling qwen3-asr-server..."
        rm -rf "$APP_PATH/Contents/Resources/qwen3-asr-server-dist" "$APP_PATH/Contents/MacOS/qwen3-asr-server"
        cp -R "$QWEN3_DIST" "$APP_PATH/Contents/Resources/qwen3-asr-server-dist"
        cat > "$APP_PATH/Contents/MacOS/qwen3-asr-server" << 'WRAPPER'
#!/bin/bash
DIR="$(cd "$(dirname "$0")" && pwd)"
exec "$DIR/../Resources/qwen3-asr-server-dist/qwen3-asr-server" "$@"
WRAPPER
        chmod +x "$APP_PATH/Contents/MacOS/qwen3-asr-server"
        # Remove .dist-info dirs that confuse codesign's bundle detection
        find "$APP_PATH/Contents/Resources/qwen3-asr-server-dist" -type d -name "*.dist-info" -exec rm -rf {} + 2>/dev/null || true
        # MLX resolves mlx.metallib relative to libmlx.dylib in some frozen
        # layouts. Keep a copy next to libmlx.dylib to avoid runtime discovery
        # failures when PyInstaller places it under mlx/lib/.
        MLX_METALLIB=$(find "$APP_PATH/Contents/Resources/qwen3-asr-server-dist" -name "mlx.metallib" -type f | head -1 || true)
        MLX_INTERNAL="$APP_PATH/Contents/Resources/qwen3-asr-server-dist/_internal"
        if [ -n "$MLX_METALLIB" ] && [ -f "$MLX_INTERNAL/libmlx.dylib" ] && [ ! -f "$MLX_INTERNAL/mlx.metallib" ]; then
            cp "$MLX_METALLIB" "$MLX_INTERNAL/mlx.metallib"
        fi
        # Keep mlx.metallib in the bundle.  Even in JIT mode (MLX_METAL_JIT=ON)
        # the small (~2-5MB) metallib is required for MLX initialization.
        # JIT mode ensures the metallib uses only core shaders compatible with
        # macOS 14+; additional kernels are compiled from embedded source at
        # runtime for the host's Metal version.
        codesign_macho_tree "$APP_PATH/Contents/Resources/qwen3-asr-server-dist"
        QWEN3_FROZEN_EXE="$APP_PATH/Contents/Resources/qwen3-asr-server-dist/qwen3-asr-server"
        if [ -f "$QWEN3_FROZEN_EXE" ]; then
            QWEN3_EXE_SIGN_ARGS=()
            if [ -f "$ENTITLEMENTS" ]; then
                QWEN3_EXE_SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
            fi
            codesign_file "$QWEN3_FROZEN_EXE" "${QWEN3_EXE_SIGN_ARGS[@]}"
        fi
        echo "qwen3-asr-server bundled and signed."
    else
        echo "WARNING: qwen3-asr-server dist not found at $QWEN3_DIST (Qwen3 calibration will be unavailable)"
    fi

    echo "Local variant: all models bundled."
else
    rm -rf "$APP_PATH/Contents/Resources/Models" \
           "$APP_PATH/Contents/Resources/qwen3-asr-server-dist" \
           "$APP_PATH/Contents/MacOS/qwen3-asr-server"
    echo "Cloud variant: skipping model bundling."
fi

if [ -n "$DOUBAO_OFFLINE_RUNTIME_DIR" ]; then
    python3 "$PROJECT_DIR/scripts/bundle-doubao-offline-runtime.py" \
        --runtime-directory "$DOUBAO_OFFLINE_RUNTIME_DIR" --output "$DOUBAO_BUNDLE_DIR" \
        --deployment-target "$MIN_SYSTEM_VERSION"
fi

# Include the product terms and preserved upstream notices in every distribution.
# Missing notices are a packaging error, so these copies must not silently fail.
for required_notice in \
    "$PROJECT_DIR/LICENSE" \
    "$PROJECT_DIR/Type4Me/Resources/THIRD_PARTY_LICENSES.txt" \
    "$PROJECT_DIR/Type4Me/Resources/ThirdPartyNotices/Type4Me-LICENSE" \
    "$PROJECT_DIR/Type4Me/Resources/ThirdPartyNotices/Orb-LICENSE"; do
    if [ ! -s "$required_notice" ]; then
        echo "ERROR: Required license notice is missing or empty: $required_notice"
        exit 1
    fi
done
cp "$PROJECT_DIR/LICENSE" "$APP_PATH/Contents/Resources/LICENSE"
cp "$PROJECT_DIR/Type4Me/Resources/THIRD_PARTY_LICENSES.txt" "$APP_PATH/Contents/Resources/"
mkdir -p "$APP_PATH/Contents/Resources/ThirdPartyNotices"
cp "$PROJECT_DIR/Type4Me/Resources/ThirdPartyNotices/"* "$APP_PATH/Contents/Resources/ThirdPartyNotices/"

# CloudDocs/Finder can attach provenance or FinderInfo xattrs to copied resources.
# Developer ID signing rejects those as resource-fork detritus, so scrub before signing.
xattr -cr "$APP_PATH" 2>/dev/null || true

# Sign the app bundle. Skip if already signed with the same identity to preserve
# Keychain ACLs and Accessibility TCC records across rebuilds.
NEEDS_SIGN=1
if codesign -dvv "$APP_PATH" 2>&1 | grep -q "Authority=${SIGNING_IDENTITY}"; then
    # Same identity, but binary may have changed. Check if signature is still valid.
    if codesign --verify --strict "$APP_PATH" 2>/dev/null; then
        echo "Signature valid with '${SIGNING_IDENTITY}', skipping re-sign."
        NEEDS_SIGN=0
    fi
fi

if [ "$NEEDS_SIGN" = "1" ]; then
    echo "Signing with '${SIGNING_IDENTITY}'..."

    # Sign frameworks and dylibs first (inside-out signing)
    find "$APP_PATH/Contents/Frameworks" \
        -type f \( -name "*.dylib" -o -name "*.so" -o -name "*.framework" \) \
        -exec codesign --force --options runtime "${CODESIGN_TIMESTAMP_ARGS[@]}" --sign "$SIGNING_IDENTITY" {} \; 2>/dev/null || true
    codesign_macho_tree "$APP_PATH/Contents/Resources/qwen3-asr-server-dist"

    # Seal the nested services before the framework, then the host application.
    SPARKLE_VERSION="$SPARKLE_FRAMEWORK/Versions/Current"
    for service in "$SPARKLE_VERSION"/XPCServices/*.xpc "$SPARKLE_VERSION"/Updater.app "$SPARKLE_VERSION"/Autoupdate; do
        codesign_file "$service"
    done
    codesign_file "$SPARKLE_FRAMEWORK"
    codesign --verify --deep --strict "$SPARKLE_FRAMEWORK"
    codesign_macho_tree "$APP_PATH/Contents/Helpers"
    codesign_doubao_runtime "$DOUBAO_BUNDLE_DIR"

    # Sign the wrapper script in Contents/MacOS
    Q3_WRAPPER="$APP_PATH/Contents/MacOS/qwen3-asr-server"
    if [ -f "$Q3_WRAPPER" ]; then
        Q3_WRAPPER_SIGN_ARGS=()
        if [ -f "$ENTITLEMENTS" ]; then
            Q3_WRAPPER_SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
        fi
        codesign_file "$Q3_WRAPPER" "${Q3_WRAPPER_SIGN_ARGS[@]}"
    fi

    Q3_FROZEN_EXE="$APP_PATH/Contents/Resources/qwen3-asr-server-dist/qwen3-asr-server"
    if [ -f "$Q3_FROZEN_EXE" ]; then
        Q3_FROZEN_SIGN_ARGS=()
        if [ -f "$ENTITLEMENTS" ]; then
            Q3_FROZEN_SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
        fi
        codesign_file "$Q3_FROZEN_EXE" "${Q3_FROZEN_SIGN_ARGS[@]}"
    fi

    # Sign the main app bundle with hardened runtime + entitlements
    CODESIGN_ARGS=(--force --options runtime "${CODESIGN_TIMESTAMP_ARGS[@]}" --sign "$SIGNING_IDENTITY")
    if [ -f "$ENTITLEMENTS" ]; then
        CODESIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
    fi
    if ! codesign "${CODESIGN_ARGS[@]}" "$APP_PATH"; then
        echo "ERROR: Failed to sign app with '$SIGNING_IDENTITY'."
        exit 1
    fi
    echo "Signed."
    codesign --verify --strict "$APP_PATH" && echo "Signature verified." || { echo "ERROR: Signature verification failed"; exit 1; }
fi

echo "Flavor: $APP_FLAVOR | Variant: $VARIANT | Arch: $ARCH"

# Remove quarantine flag that macOS adds to downloaded apps.
# This flag can silently prevent Accessibility permission from working.
xattr -dr com.apple.quarantine "$APP_PATH" 2>/dev/null || true

echo "App bundle ready at $APP_PATH"
