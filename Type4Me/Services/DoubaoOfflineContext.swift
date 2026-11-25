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

    /// Shares the existing input-context policy and exact-control checks.
    static func capture(
        target: TargetApplicationContext, focus: FocusedInputResolver.Snapshot? = nil
    ) async -> Self? {
        guard let bundleIdentifier = target.bundleIdentifier, !bundleIdentifier.isEmpty,
              !Task.isCancelled else { return nil }
        let settings = await IntelliSenseSettingsStore.shared.load()
        guard settings.privacyPolicyAvailable, !settings.isBlacklisted(bundleIdentifier: bundleIdentifier),
              !Task.isCancelled else { return nil }

        let vocabulary = try? ProperNounPromptReferences.loadSnapshot()
        let captured = await IntelliSenseContextCapturer.captureBound(target: target, settings: settings, focus: focus)
        guard !Task.isCancelled, captured.binding != nil else { return nil }
        return Self(snapshot: captured.snapshot, vocabulary: vocabulary)
    }

    /// Builds the hints only for a verified, non-sensitive input owner.
    init?(snapshot: IntelliSenseContextSnapshot, vocabulary: ProperNounPromptReferences.Snapshot? = nil) {
        guard snapshot.availability == .full || snapshot.availability == .appAndControl,
              let bundleIdentifier = snapshot.bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }

        leftText = snapshot.availability == .full ? Self.promptText(snapshot.contextBeforeCursor) : ""
        rightText = snapshot.availability == .full ? Self.promptText(snapshot.contextAfterCursor) : ""
        corrections = vocabulary.map {
            ProperNounPromptReferences.offlineASRReferences(in: $0, bundleIdentifier: bundleIdentifier)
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
    private static func promptText(_ text: String) -> String {
        guard !text.allSatisfy(\.isWhitespace),
              !["[CLS]", "[EOS]", "<audio>", "</audio>"].contains(where: { text.contains($0) }),
              !IntelliSenseSensitiveTextScanner.containsSensitiveContent(text) else { return "" }
        return text
    }
}
