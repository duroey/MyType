import Foundation
import Type4MeIntelliSenseCore

/// Optional native prompt data owned by one recording and kept in memory.
struct DoubaoOfflineContext: Equatable, Sendable {
    struct Correction: Equatable, Sendable {
        let originalWord: String
        let modifiedWord: String
    }

    let leftText: String
    let rightText: String
    let corrections: [Correction]

    /// Reads local dictation hints from the control that owned focus when recording began.
    ///
    /// Args:
    ///   options: Start-time options to retain when additional input is unavailable.
    ///   focus: Original keyboard destination, revalidated before its text is read.
    ///   identity: Window and document metadata bound before the first suspension.
    /// Returns:
    ///   Offline request options for this recording, including only verified hints.
    static func capture(
        options: ASRRequestOptions, focus: FocusedInputResolver.Snapshot, identity: ContextInputIdentity,
        includeNativeContext: Bool
    ) async -> ASRRequestOptions {
        let target = TargetApplicationContext(
            processIdentifier: focus.application.processIdentifier,
            bundleIdentifier: focus.application.bundleIdentifier,
            displayName: focus.application.localizedName
        )
        guard let bundleIdentifier = target.bundleIdentifier, !bundleIdentifier.isEmpty,
              !Task.isCancelled else { return options }
        let settings = await IntelliSenseSettingsStore.shared.load()
        guard settings.privacyPolicyAvailable, !settings.isBlacklisted(bundleIdentifier: bundleIdentifier),
              !Task.isCancelled else { return options }

        let captured = await IntelliSenseContextCapturer.captureBound(
            target: target, settings: settings, focus: focus, expectedIdentity: identity
        )
        guard !Task.isCancelled else { return options }
        return requestOptions(from: options, snapshot: captured.snapshot,
                              expectedIdentity: identity, capturedIdentity: captured.binding?.identity,
                              vocabulary: try? ProperNounPromptReferences.loadSnapshot(),
                              includeNativeContext: includeNativeContext)
    }

    /// Freezes the vocabulary and its active corrections from the same dictionary transaction.
    ///
    /// Args:
    ///   options: Base request with fallback hotwords.
    ///   snapshot: Privacy-checked cursor text bound to the original document.
    ///   expectedIdentity: Document and control bound to the recording.
    ///   capturedIdentity: Document and control verified at the end of the AX read.
    ///   vocabulary: Confirmed corrections and active words read together, if available.
    /// Returns:
    ///   Options shared by live recognition and every replay of this audio.
    static func requestOptions(
        from options: ASRRequestOptions, snapshot: IntelliSenseContextSnapshot,
        expectedIdentity: ContextInputIdentity, capturedIdentity: ContextInputIdentity?,
        vocabulary: @autoclosure () -> ProperNounPromptReferences.Snapshot?, includeNativeContext: Bool = true
    ) -> ASRRequestOptions {
        guard let capturedIdentity, expectedIdentity.matches(capturedIdentity),
              snapshot.availability == .full || snapshot.availability == .appAndControl else { return options }
        let dictionary = vocabulary()
        var result = options
        if let dictionary {
            let nearbyText = snapshot.availability == .full ? ProperNounPromptReferences.nearbyText(
                before: snapshot.contextBeforeCursor, after: snapshot.contextAfterCursor
            ) : ""
            result.hotwords = ProperNounPromptReferences.asrHotwords(
                in: dictionary, nearbyText: nearbyText,
                global: includeNativeContext ? dictionary.globalHotwords : options.hotwords,
                bundleIdentifier: snapshot.bundleIdentifier
            )
        }
        if includeNativeContext { result.doubaoOfflineContext = Self(snapshot: snapshot, vocabulary: dictionary) }
        return result
    }

    /// Builds the hints only for a verified, non-sensitive input owner.
    ///
    /// Args:
    ///   snapshot: Bound input from the context capturer.
    ///   vocabulary: Optional dictionary transaction used for same-app spelling hints.
    init?(snapshot: IntelliSenseContextSnapshot, vocabulary: ProperNounPromptReferences.Snapshot? = nil) {
        guard snapshot.availability == .full || snapshot.availability == .appAndControl,
              let bundleIdentifier = snapshot.bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }

        leftText = snapshot.availability == .full ? Self.promptText(snapshot.contextBeforeCursor) : ""
        rightText = snapshot.availability == .full ? Self.promptText(snapshot.contextAfterCursor) : ""
        let nearbyText = ProperNounPromptReferences.nearbyText(before: leftText, after: rightText)
        corrections = vocabulary.map {
            ProperNounPromptReferences.offlineASRReferences(
                in: $0, bundleIdentifier: bundleIdentifier, nearbyText: nearbyText
            )
                .compactMap { reference in
                    let original = Self.promptText(reference.wrongText)
                    let modified = Self.promptText(reference.correctedText)
                    guard !original.isEmpty, !modified.isEmpty else { return nil }
                    return Correction(originalWord: original, modifiedWord: modified)
                }
        } ?? []
        guard !leftText.isEmpty || !rightText.isEmpty || !corrections.isEmpty else { return nil }
    }

    /// Retains meaningful whitespace at the cursor and keeps native role/audio markers out of hints.
    ///
    /// Args:
    ///   text: A cursor window or spelling supplied by the current request.
    /// Returns:
    ///   The original text when eligible, otherwise an empty string.
    private static func promptText(_ text: String) -> String {
        guard !text.allSatisfy(\.isWhitespace),
              !["[CLS]", "[EOS]", "<audio>", "</audio>"].contains(where: { text.contains($0) }),
              !IntelliSenseSensitiveTextScanner.containsSensitiveContent(text) else { return "" }
        return text
    }
}
