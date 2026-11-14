import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import Type4MeIntelliSenseCore

struct TrackedInjectionContext: @unchecked Sendable {
    let element: AXUIElement
    let processIdentifier: pid_t
    let bundleIdentifier: String
    let baselineValue: String
    let injectedRange: NSRange
    let beforeSelectedRange: NSRange?
    let afterSelectedRange: NSRange?
    let placeholderCandidates: [String]
    let sourceText: String
    let injectedText: String
    let sourceRecordID: String
    let modeID: UUID
    let createdAt: Date
    /// Only exact AX value/range receipts can authorize subsequent automatic rewriting.
    let permitsAutomaticReplacement: Bool
    let observationReadSource: CorrectionInputReader.Source?

    init(
        element: AXUIElement,
        processIdentifier: pid_t,
        bundleIdentifier: String,
        baselineValue: String,
        injectedRange: NSRange,
        beforeSelectedRange: NSRange?,
        afterSelectedRange: NSRange?,
        placeholderCandidates: [String],
        sourceText: String,
        injectedText: String,
        sourceRecordID: String,
        modeID: UUID,
        createdAt: Date = Date(),
        permitsAutomaticReplacement: Bool = true,
        observationReadSource: CorrectionInputReader.Source? = nil
    ) {
        self.element = element
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.baselineValue = baselineValue
        self.injectedRange = injectedRange
        self.beforeSelectedRange = beforeSelectedRange
        self.afterSelectedRange = afterSelectedRange
        self.placeholderCandidates = placeholderCandidates
        self.sourceText = sourceText
        self.injectedText = injectedText
        self.sourceRecordID = sourceRecordID
        self.modeID = modeID
        self.createdAt = createdAt
        self.permitsAutomaticReplacement = permitsAutomaticReplacement
        self.observationReadSource = observationReadSource
    }
}

typealias CorrectionObservationContext = TrackedInjectionContext

struct TrackedInjectionResult: @unchecked Sendable {
    let outcome: InjectionOutcome
    let context: TrackedInjectionContext?
    // Owned exclusively by this result; resolved after completion feedback, never during dispatch.
    private let deferredObservation: (() -> TrackedInjectionContext?)?

    var observationContext: TrackedInjectionContext? { context }

    init(outcome: InjectionOutcome, context: TrackedInjectionContext?) {
        self.outcome = outcome
        self.context = context
        self.deferredObservation = nil
    }

    init(outcome: InjectionOutcome, observationContext: TrackedInjectionContext?,
         deferredObservation: (() -> TrackedInjectionContext?)? = nil) {
        self.outcome = outcome
        self.context = observationContext
        self.deferredObservation = deferredObservation
    }

    /// Resolves authorized tracking without blocking the recognition actor or changing completion feedback.
    ///
    /// Returns:
    ///   A same-field observation context whose separate flag controls rewrite permission.
    func resolveObservationContext() async -> TrackedInjectionContext? {
        guard !Task.isCancelled, outcome == .inserted || outcome == .inputDispatched else { return nil }
        if let context { return context }
        guard deferredObservation != nil else { return nil }
        let verification = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return Optional<TrackedInjectionContext>.none }
            return self.deferredObservation?()
        }
        return await withTaskCancellationHandler {
            let context = await verification.value
            return Task.isCancelled ? nil : context
        } onCancel: {
            verification.cancel()
        }
    }
}

enum CorrectionLearningScope: String, Sendable {
    case replacementRule
    case vocabularyOnly
    case contextualReference
}

struct CorrectionCandidate: Equatable, Sendable {
    let wrongText: String
    let correctedText: String
    let sourceRecordID: String
    let bundleIdentifier: String
    let learningScope: CorrectionLearningScope

    /// Describes a verified edit and the amount of learning its evidence supports.
    ///
    /// Args:
    ///   wrongText: The word originally injected by dictation.
    ///   correctedText: The user's stable replacement in that same span.
    ///   sourceRecordID: History record that owns the injected text.
    ///   bundleIdentifier: Application containing the observed field.
    ///   learningScope: Whether to save a replacement rule or only the corrected vocabulary.
    init(
        wrongText: String, correctedText: String, sourceRecordID: String,
        bundleIdentifier: String, learningScope: CorrectionLearningScope = .replacementRule
    ) {
        self.wrongText = wrongText
        self.correctedText = correctedText
        self.sourceRecordID = sourceRecordID
        self.bundleIdentifier = bundleIdentifier
        self.learningScope = learningScope
    }
}

enum CorrectionDiffRejection: String, Equatable, Sendable {
    case unchanged
    case invalidRange
    case noChangeInsideInjection
    case multipleChanges
    case pureInsertionOrDeletion
    case ambiguousCJKReplacement
    case invalidCandidate
    case lowAffinity
    case sensitiveContent
}

enum CorrectionDiffResult: Equatable, Sendable {
    case candidate(wrongText: String, correctedText: String)
    case rejected(CorrectionDiffRejection)
}

/// Pure, deterministic analysis of changes made after Type4Me injected text.
enum CorrectionDiffAnalyzer {
    private struct EditHunk {
        var oldStart: Int
        var oldEnd: Int
        var newStart: Int
        var newEnd: Int
    }

    static func analyze(
        baseline: String,
        injectedRange: NSRange,
        current: String
    ) -> CorrectionDiffResult {
        guard baseline != current else { return .rejected(.unchanged) }
        guard let baselineRange = Range(injectedRange, in: baseline) else {
            return .rejected(.invalidRange)
        }

        let old = Array(baseline)
        let new = Array(current)
        let injectionStart = baseline.distance(from: baseline.startIndex, to: baselineRange.lowerBound)
        let injectionEnd = baseline.distance(from: baseline.startIndex, to: baselineRange.upperBound)

        guard let hunks = editHunks(old: old, new: new) else {
            return .rejected(.multipleChanges)
        }

        let inside = hunks.filter { hunk in
            if hunk.oldStart == hunk.oldEnd {
                return hunk.oldStart > injectionStart && hunk.oldStart < injectionEnd
            }
            return hunk.oldStart < injectionEnd && hunk.oldEnd > injectionStart
        }
        guard !inside.isEmpty else { return .rejected(.noChangeInsideInjection) }
        guard var hunk = mergedLexicalHunk(inside, old: old, new: new) else {
            return .rejected(.multipleChanges)
        }

        if isSensitiveChange(in: baseline, characterRange: hunk.oldStart..<hunk.oldEnd)
            || isSensitiveChange(in: current, characterRange: hunk.newStart..<hunk.newEnd) {
            return .rejected(.sensitiveContent)
        }

        let rawRemoved = Array(old[hunk.oldStart..<hunk.oldEnd])
        let rawInserted = Array(new[hunk.newStart..<hunk.newEnd])
        if !rawRemoved.isEmpty,
           !rawInserted.isEmpty,
           !(rawRemoved + rawInserted).contains(where: isLearnableCharacter) {
            return .rejected(.invalidCandidate)
        }
        let isCJKReplacement = !rawRemoved.isEmpty
            && !rawInserted.isEmpty
            && rawRemoved.allSatisfy(isCJK)
            && rawInserted.allSatisfy(isCJK)
        let isMixedScriptReplacement = isCJKLatinReplacement(
            removed: rawRemoved,
            inserted: rawInserted
        )
        if isMixedScriptReplacement {
            let cjkLength = rawRemoved.allSatisfy(isCJK) ? rawRemoved.count : rawInserted.count
            let latinLength = rawRemoved.allSatisfy(isCJK) ? rawInserted.count : rawRemoved.count
            guard cjkLength >= 2, latinLength >= 2 else {
                return .rejected(.ambiguousCJKReplacement)
            }
        }

        // A multi-character Chinese replacement already carries a useful word
        // boundary. Expanding it with arbitrary neighboring Han characters is
        // what turned “加好 → 佳豪” into “人的加好程度 → 人的佳豪程度”.
        // A single-character Chinese diff has no reliable word boundary, so V1
        // skips it rather than learning a dangerously broad mapping.
        if isCJKReplacement {
            guard rawRemoved.count >= 2, rawInserted.count >= 2 else {
                return .rejected(.ambiguousCJKReplacement)
            }
        } else if rawRemoved.isEmpty || rawInserted.isEmpty {
            let changedCharacters = rawRemoved + rawInserted
            let neighbors = [
                adjacentCharacter(in: old, before: hunk.oldStart),
                adjacentCharacter(in: old, at: hunk.oldEnd),
                adjacentCharacter(in: new, before: hunk.newStart),
                adjacentCharacter(in: new, at: hunk.newEnd),
            ].compactMap { $0 }
            // A one-sided diff is valid only when it edits the interior or edge
            // of an existing Latin/technical token. Han text is a boundary,
            // not a reason to reject an edit beside a surviving Latin letter.
            // Inserting/removing a whole word has no surviving Latin neighbor.
            let changesTokenInterior = !changedCharacters.isEmpty
                && changedCharacters.allSatisfy(isTechnicalTokenCharacter)
                && neighbors.contains(where: isLatinTokenCharacter)
            let mergesOrSplitsTechnicalToken = !changedCharacters.isEmpty
                && changedCharacters.allSatisfy(\.isWhitespace)
                && neighbors.filter(isLatinTokenCharacter).count >= 2
            guard changesTokenInterior || mergesOrSplitsTechnicalToken
            else { return .rejected(.pureInsertionOrDeletion) }
        }

        // A Han transliteration corrected to a Latin technical/name token (or
        // the reverse) already has a hard script boundary. Expanding through
        // Character.isLetter is unsafe because Swift correctly treats Han as
        // letters too, which previously turned “杰瑞 → Jerry” into a whole-
        // sentence replacement candidate.
        let shouldExpandContext = !isCJKReplacement && !isMixedScriptReplacement
        let contextLimit = shouldExpandContext ? 64 : 0

        var leftExpansion = 0
        while hunk.oldStart > injectionStart,
              hunk.newStart > 0,
              leftExpansion < contextLimit {
            let oldCharacter = old[hunk.oldStart - 1]
            let newCharacter = new[hunk.newStart - 1]
            guard oldCharacter == newCharacter,
                  shouldExpand(over: oldCharacter, cjkMode: false)
            else { break }
            hunk.oldStart -= 1
            hunk.newStart -= 1
            leftExpansion += 1
        }

        var rightExpansion = 0
        while hunk.oldEnd < injectionEnd,
              hunk.newEnd < new.count,
              rightExpansion < contextLimit {
            let oldCharacter = old[hunk.oldEnd]
            let newCharacter = new[hunk.newEnd]
            guard oldCharacter == newCharacter,
                  shouldExpand(over: oldCharacter, cjkMode: false)
            else { break }
            hunk.oldEnd += 1
            hunk.newEnd += 1
            rightExpansion += 1
        }

        let wrong = String(old[hunk.oldStart..<hunk.oldEnd])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let corrected = String(new[hunk.newStart..<hunk.newEnd])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard isValidCandidate(wrong), isValidCandidate(corrected), wrong != corrected else {
            return .rejected(.invalidCandidate)
        }
        guard !isSensitive(wrong), !isSensitive(corrected) else {
            return .rejected(.sensitiveContent)
        }
        if wrong.contains(where: isLatinTokenCharacter)
            || corrected.contains(where: isLatinTokenCharacter) {
            guard TechnicalTokenBoundaryResolver.isSingleStableToken(wrong),
                  TechnicalTokenBoundaryResolver.isSingleStableToken(corrected)
            else { return .rejected(.invalidCandidate) }
        }
        // Edit distance is not meaningful across writing systems: every
        // character in “杰瑞 → Jerry” differs even though it is a compact
        // lexical correction. ImmediateCorrectionAnalyzer separately verifies
        // the Han token boundary with the hybrid segmenter.
        if !isMixedScriptReplacement {
            let maximumLength = max(wrong.count, corrected.count)
            let maximumDistance = max(3, Int(ceil(Double(maximumLength) * 0.4)))
            guard editDistance(wrong, corrected) <= maximumDistance else {
                return .rejected(.invalidCandidate)
            }
        }
        return .candidate(wrongText: wrong, correctedText: corrected)
    }

    private static func mergedLexicalHunk(
        _ hunks: [EditHunk],
        old: [Character],
        new: [Character]
    ) -> EditHunk? {
        guard var merged = hunks.first else { return nil }
        for next in hunks.dropFirst() {
            let oldGap = next.oldStart >= merged.oldEnd
                ? Array(old[merged.oldEnd..<next.oldStart])
                : []
            let newGap = next.newStart >= merged.newEnd
                ? Array(new[merged.newEnd..<next.newStart])
                : []
            let gapIsWithinOneLexicalUnit = oldGap.count <= 4
                && newGap.count <= 4
                && oldGap.allSatisfy(isLearnableCharacter)
                && newGap.allSatisfy(isLearnableCharacter)
            guard gapIsWithinOneLexicalUnit else { return nil }
            merged.oldEnd = max(merged.oldEnd, next.oldEnd)
            merged.newEnd = max(merged.newEnd, next.newEnd)
        }
        return merged
    }

    private static func editHunks(old: [Character], new: [Character]) -> [EditHunk]? {
        let difference = new.difference(from: old)
        let removals = Set(difference.compactMap { change -> Int? in
            guard case .remove(let offset, _, _) = change else { return nil }
            return offset
        })
        let insertions = Set(difference.compactMap { change -> Int? in
            guard case .insert(let offset, _, _) = change else { return nil }
            return offset
        })

        var oldIndex = 0
        var newIndex = 0
        var hunks: [EditHunk] = []
        var active: EditHunk?

        func flush() {
            if let active {
                hunks.append(active)
            }
            active = nil
        }

        while oldIndex < old.count || newIndex < new.count {
            var edited = false
            if newIndex < new.count, insertions.contains(newIndex) {
                if active == nil {
                    active = EditHunk(
                        oldStart: oldIndex, oldEnd: oldIndex,
                        newStart: newIndex, newEnd: newIndex
                    )
                }
                active?.newEnd = newIndex + 1
                newIndex += 1
                edited = true
            }
            if oldIndex < old.count, removals.contains(oldIndex) {
                if active == nil {
                    active = EditHunk(
                        oldStart: oldIndex, oldEnd: oldIndex,
                        newStart: newIndex, newEnd: newIndex
                    )
                }
                active?.oldEnd = oldIndex + 1
                oldIndex += 1
                edited = true
            }
            if edited { continue }

            guard oldIndex < old.count, newIndex < new.count, old[oldIndex] == new[newIndex] else {
                return nil
            }
            flush()
            oldIndex += 1
            newIndex += 1
        }
        flush()
        return hunks
    }

    private static func adjacentCharacter(in characters: [Character], before index: Int) -> Character? {
        guard index > 0, index <= characters.count else { return nil }
        return characters[index - 1]
    }

    private static func adjacentCharacter(in characters: [Character], at index: Int) -> Character? {
        guard index >= 0, index < characters.count else { return nil }
        return characters[index]
    }

    /// Expands a word only within its script-specific lexical boundary.
    ///
    /// Args:
    ///   character: An unchanged character next to the edited span.
    ///   cjkMode: Whether the caller explicitly requests Han expansion.
    /// Returns:
    ///   True for the selected script; adjacent Han and emoji stop Latin expansion.
    private static func shouldExpand(over character: Character, cjkMode: Bool) -> Bool {
        if cjkMode { return isCJK(character) }
        return isLatinTokenCharacter(character) || character == "_"
    }

    private static func isLearnableCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || isCJK(character)
    }

    private static func isTechnicalTokenCharacter(_ character: Character) -> Bool {
        isLatinTokenCharacter(character) || ".-_+#".contains(character)
    }

    /// Identifies ASCII letters and digits without treating Han as Latin letters.
    private static func isLatinTokenCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            scalar.value < 128 && CharacterSet.alphanumerics.contains(scalar)
        }
    }

    private static func isCJKLatinReplacement(
        removed: [Character],
        inserted: [Character]
    ) -> Bool {
        guard !removed.isEmpty, !inserted.isEmpty else { return false }
        let removedIsCJK = removed.allSatisfy(isCJK)
        let insertedIsCJK = inserted.allSatisfy(isCJK)
        let removedIsLatin = removed.allSatisfy(isTechnicalTokenCharacter)
            && removed.contains(where: isLatinTokenCharacter)
        let insertedIsLatin = inserted.allSatisfy(isTechnicalTokenCharacter)
            && inserted.contains(where: isLatinTokenCharacter)
        return (removedIsCJK && insertedIsLatin)
            || (removedIsLatin && insertedIsCJK)
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                return true
            default:
                return false
            }
        }
    }

    private static func isValidCandidate(_ text: String) -> Bool {
        guard !text.contains("\n"), !text.contains("\r") else { return false }
        guard (2...64).contains(text.count) else { return false }
        guard text.split(whereSeparator: { $0.isWhitespace }).count <= 5 else { return false }
        return text.contains(where: isLearnableCharacter)
    }

    private static func isSensitive(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("://") || lowered.hasPrefix("www.") { return true }
        if matches(#"\b[\w.%+-]+@[\w.-]+\.[A-Za-z]{2,}\b"#, in: text) { return true }
        if matches(#"(?:\d[\s-]?){7,}"#, in: text) { return true }
        if matches(#"\b(?=[A-Za-z0-9_-]{20,}\b)(?=[A-Za-z0-9_-]*[A-Za-z])(?=[A-Za-z0-9_-]*\d)[A-Za-z0-9_-]+\b"#, in: text) {
            return true
        }
        return false
    }

    private static func isSensitiveChange(in text: String, characterRange: Range<Int>) -> Bool {
        let characters = Array(text)
        guard characterRange.lowerBound >= 0,
              characterRange.upperBound <= characters.count
        else { return true }
        let lowerIndex = text.index(text.startIndex, offsetBy: characterRange.lowerBound)
        let upperIndex = text.index(text.startIndex, offsetBy: characterRange.upperBound)
        let changedRange = NSRange(lowerIndex..<upperIndex, in: text)
        let patterns = [
            #"\b[\w.%+-]+@[\w.-]+\.[A-Za-z]{2,}\b"#,
            #"(?:https?://|www\.)\S+"#,
            #"(?:\d[\s-]?){7,}"#,
            #"\b(?=[A-Za-z0-9_-]{20,}\b)(?=[A-Za-z0-9_-]*[A-Za-z])(?=[A-Za-z0-9_-]*\d)[A-Za-z0-9_-]+\b"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in regex.matches(in: text, range: fullRange) {
                if changedRange.length == 0 {
                    if changedRange.location >= match.range.location,
                       changedRange.location <= NSMaxRange(match.range) {
                        return true
                    }
                } else if NSIntersectionRange(changedRange, match.range).length > 0 {
                    return true
                }
            }
        }
        return false
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(lhs.precomposedStringWithCanonicalMapping)
        let right = Array(rhs.precomposedStringWithCanonicalMapping)
        var previous = Array(0...right.count)
        for (leftIndex, leftCharacter) in left.enumerated() {
            var current = Array(repeating: 0, count: right.count + 1)
            current[0] = leftIndex + 1
            for (rightIndex, rightCharacter) in right.enumerated() {
                let substitution = previous[rightIndex]
                    + (leftCharacter == rightCharacter ? 0 : 1)
                current[rightIndex + 1] = min(
                    previous[rightIndex + 1] + 1,
                    current[rightIndex] + 1,
                    substitution
                )
            }
            previous = current
        }
        return previous[right.count]
    }
}

struct CorrectionMapping: Equatable, Sendable {
    let trigger: String
    let replacement: String
}

protocol CorrectionVocabularyPersisting {
    func loadHotwords() throws -> [String]
    func loadMappings() throws -> [CorrectionMapping]
    func loadReferences() throws -> [LearnedCorrectionReference]
    func loadAppMappings(bundleIdentifier: String) throws -> [CorrectionMapping]
    func saveHotwords(_ words: [String]) throws
    func saveMappings(_ mappings: [CorrectionMapping]) throws
    func saveReferences(_ references: [LearnedCorrectionReference]) throws
    func publishChanges(hotwords: Bool, mappings: Bool)
    func hotwordRevision(_ word: String) -> UUID?
    func mappingRevision(_ trigger: String) -> UUID?
}

extension CorrectionVocabularyPersisting {
    func loadAppMappings(bundleIdentifier: String) -> [CorrectionMapping] { [] }
    func publishChanges(hotwords: Bool, mappings: Bool) {}
    func hotwordRevision(_ word: String) -> UUID? { nil }
    func mappingRevision(_ trigger: String) -> UUID? { nil }
}

/// Serializes automatic read-modify-write operations with dictionary editor writes.
enum CorrectionVocabularyMutation {
    static let lock = NSRecursiveLock()
    private static var revisions: [String: UUID] = [:]

    /// Returns the manual-edit version of one entry while an undo receipt is alive.
    static func revision(for key: String) -> UUID? {
        lock.withLock { revisions[key] }
    }

    /// Matches the whitespace-insensitive identity used by replacement rules.
    static func mappingKey(_ trigger: String) -> String {
        "mapping:" + trigger.filter { !$0.isWhitespace }.lowercased()
    }

    /// Records only words actually changed by a manual dictionary save.
    static func noteManualHotwordsChange(from old: [String], to new: [String]) {
        let previous = Dictionary(grouping: old, by: { $0.lowercased() })
        let current = Dictionary(grouping: new, by: { $0.lowercased() })
        lock.withLock {
            for key in Set(previous.keys).union(current.keys) where previous[key] != current[key] {
                revisions["word:" + key] = UUID()
            }
        }
    }

    /// Invalidates ownership only for rules changed by a manual save, including delete/re-add.
    static func noteManualMappingsChange(from old: [CorrectionMapping], to new: [CorrectionMapping]) {
        let previous = Dictionary(grouping: old, by: { mappingKey($0.trigger) })
        let current = Dictionary(grouping: new, by: { mappingKey($0.trigger) })
        lock.withLock {
            for key in Set(previous.keys).union(current.keys) where previous[key] != current[key] {
                revisions[key] = UUID()
            }
        }
    }
}

struct Type4MeCorrectionVocabularyPersistence: CorrectionVocabularyPersisting {
    func loadHotwords() throws -> [String] { try HotwordStorage.loadForCorrectionLearning() }
    func loadReferences() throws -> [LearnedCorrectionReference] { try LearnedCorrectionReferenceStorage.load() }
    func loadMappings() throws -> [CorrectionMapping] {
        try SnippetStorage.loadForCorrectionLearning().map { CorrectionMapping(trigger: $0.trigger, replacement: $0.value) }
    }
    func loadAppMappings(bundleIdentifier: String) throws -> [CorrectionMapping] {
        try SnippetStorage.loadAppForCorrectionLearning(bundleId: bundleIdentifier).map {
            CorrectionMapping(trigger: $0.trigger, replacement: $0.value)
        }
    }
    func saveHotwords(_ words: [String]) throws { try HotwordStorage.saveOrThrow(words, notifyChanges: false) }
    func saveMappings(_ mappings: [CorrectionMapping]) throws {
        try SnippetStorage.saveOrThrow(mappings.map { (trigger: $0.trigger, value: $0.replacement) }, notifyChanges: false)
    }
    func saveReferences(_ references: [LearnedCorrectionReference]) throws {
        try LearnedCorrectionReferenceStorage.save(references)
    }
    func publishChanges(hotwords: Bool, mappings: Bool) {
        if hotwords { HotwordStorage.publishCorrectionLearningChange() }
        if mappings { SnippetStorage.publishCorrectionLearningChange() }
    }
    func hotwordRevision(_ word: String) -> UUID? {
        CorrectionVocabularyMutation.revision(for: "word:" + word.lowercased())
    }
    func mappingRevision(_ trigger: String) -> UUID? {
        CorrectionVocabularyMutation.revision(for: CorrectionVocabularyMutation.mappingKey(trigger))
    }
}

struct CorrectionLearningReceipt: Equatable, Sendable {
    let candidate: CorrectionCandidate
    let addedHotword: String?
    let addedMapping: CorrectionMapping?
    let hotwordRevision: UUID?
    let mappingRevision: UUID?
    var addedReference: LearnedCorrectionReference? = nil
}

/// Keeps independent word corrections anchored to the original dictated span.
struct CorrectionLearningLedger {
    struct Entry: Identifiable {
        let id: UUID
        let candidate: CorrectionCandidate
        let originalRange: NSRange
        let replacementText: String
        let learnedText: String
        let learnedRange: NSRange
        var receipt: CorrectionLearningReceipt?
    }

    let originalText: String
    private(set) var entries: [Entry] = []

    /// Rebuilds the comparison checkpoint without moving the injection boundary.
    var comparisonText: String {
        let text = NSMutableString(string: originalText)
        let ordered = entries.enumerated().sorted {
            if $0.element.originalRange.location != $1.element.originalRange.location {
                return $0.element.originalRange.location > $1.element.originalRange.location
            }
            return $0.offset > $1.offset
        }
        for (_, entry) in ordered {
            text.replaceCharacters(in: entry.originalRange, with: entry.replacementText)
        }
        return text as String
    }

    /// Verifies an exact replacement or vocabulary-only name before a dictionary write.
    ///
    /// Args:
    ///   candidate: The word pair accepted by the lexical analyzer.
    ///   observedText: The current, reliably resolved dictated span.
    /// Returns:
    ///   Comparison and name anchors, or nil for unsupported or overlapping edits.
    func prepare(_ candidate: CorrectionCandidate, observedText: String) -> Entry? {
        let baseline = comparisonText
        guard !candidate.correctedText.isEmpty, candidate.wrongText != candidate.correctedText else { return nil }
        let replacement: NSRange
        let replacementText: String
        let learnedRange: NSRange
        if candidate.wrongText.isEmpty {
            guard candidate.learningScope == .vocabularyOnly,
                  let edit = ProperNounEditAnchor.resolve(
                      original: baseline, edited: observedText, term: candidate.correctedText
                  ) else { return nil }
            replacement = edit.originalRange
            replacementText = edit.replacementText
            learnedRange = edit.termRange
        } else {
            guard let range = Self.exactReplacementRange(candidate, baseline: baseline, edited: observedText) else { return nil }
            replacement = range
            replacementText = candidate.correctedText
            learnedRange = NSRange(location: range.location, length: candidate.correctedText.utf16.count)
        }
        var offset = 0
        var precedingIDs: Set<UUID> = []
        let ordered = entries.enumerated().sorted {
            if $0.element.originalRange.location != $1.element.originalRange.location {
                return $0.element.originalRange.location < $1.element.originalRange.location
            }
            return $0.offset < $1.offset
        }
        for (_, entry) in ordered {
            let updatedRange = NSRange(
                location: entry.originalRange.location + offset,
                length: entry.replacementText.utf16.count
            )
            if NSMaxRange(replacement) <= updatedRange.location { break }
            guard replacement.location >= NSMaxRange(updatedRange) else { return nil }
            offset += updatedRange.length - entry.originalRange.length
            precedingIDs.insert(entry.id)
        }
        let originalRange = NSRange(location: replacement.location - offset, length: replacement.length)
        guard let range = Range(originalRange, in: originalText),
              String(originalText[range]) == (baseline as NSString).substring(with: replacement),
              !entries.contains(where: {
                  $0.originalRange.location == originalRange.location
                      && (originalRange.length != 0 || $0.originalRange.length != 0 || !precedingIDs.contains($0.id))
              }) else { return nil }
        return Entry(
            id: UUID(), candidate: candidate, originalRange: originalRange,
            replacementText: replacementText,
            learnedText: observedText,
            learnedRange: learnedRange,
            receipt: nil
        )
    }

    /// Commits a verified checkpoint, including an equivalent pre-existing rule.
    ///
    /// Args:
    ///   entry: The plan prepared synchronously before persisting.
    ///   receipt: Ownership of new dictionary entries; nil for an existing rule.
    mutating func record(_ entry: Entry, receipt: CorrectionLearningReceipt?) {
        var recorded = entry
        recorded.receipt = receipt
        entries.append(recorded)
    }

    /// Finds saved words that no longer occupy their exact learned spans.
    ///
    /// Args:
    ///   currentText: The current, reliably resolved dictated span.
    ///   budget: Maximum anchor resolution time per learned word.
    /// Returns:
    ///   Entries to retract before analyzing any further correction.
    func supersededEntries(currentText: String, budget: Duration) -> [Entry] {
        entries.filter { entry in
            let name = entry.candidate.correctedText
            // Vocabulary ownership survives surrounding repairs when the same complete name is unique.
            if entry.candidate.learningScope == .vocabularyOnly, entry.candidate.wrongText.isEmpty,
               currentText.utf16.count <= SemanticCorrectionConfiguration.production.maximumInputUTF16Length,
               ProperNounEditAnchor.termRanges(of: name, in: entry.learnedText) == [entry.learnedRange],
               ProperNounEditAnchor.termRanges(of: name, in: currentText).count == 1 {
                return false
            }
            let resolution = InjectedTextResolver.resolve(
                baseline: entry.learnedText, injectedRange: entry.learnedRange,
                current: currentText, budget: budget
            )
            return resolution.confidence == .ambiguous || resolution.text != entry.candidate.correctedText
        }
    }

    /// Removes one checkpoint so a textual undo compares against its original word.
    mutating func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    /// Keeps the checkpoint after dictionary undo without retaining write ownership.
    mutating func clearReceipt(_ receipt: CorrectionLearningReceipt) {
        for index in entries.indices where entries[index].receipt == receipt {
            entries[index].receipt = nil
        }
    }

    /// Keeps a shared rule owned while another occurrence still supports it.
    ///
    /// Args:
    ///   entry: A superseded occurrence that owns dictionary entries.
    ///   retractedIDs: Every occurrence being retracted in the current snapshot.
    /// Returns:
    ///   True when ownership was transferred and the dictionary must be retained.
    mutating func transferReceipt(from entry: Entry, excluding retractedIDs: Set<UUID>) -> Bool {
        guard let receipt = entry.receipt,
              let index = entries.firstIndex(where: {
                  !retractedIDs.contains($0.id)
                      && $0.candidate.correctedText == entry.candidate.correctedText
                      && (receipt.addedMapping == nil
                          || CorrectionVocabularyMutation.mappingKey($0.candidate.wrongText)
                              == CorrectionVocabularyMutation.mappingKey(entry.candidate.wrongText))
                      && (receipt.addedReference == nil
                          || ($0.candidate.wrongText == entry.candidate.wrongText
                              && $0.candidate.bundleIdentifier == entry.candidate.bundleIdentifier))
              }) else { return false }
        let existing = entries[index].receipt
        // A hotword can be supported by different misspellings. Its ownership
        // and revision travel independently from an existing replacement rule.
        entries[index].receipt = CorrectionLearningReceipt(
            candidate: entries[index].candidate,
            addedHotword: existing?.addedHotword ?? receipt.addedHotword,
            addedMapping: existing?.addedMapping ?? receipt.addedMapping,
            hotwordRevision: existing?.addedHotword != nil
                ? existing?.hotwordRevision : receipt.hotwordRevision,
            mappingRevision: existing?.addedMapping != nil
                ? existing?.mappingRevision : receipt.mappingRevision,
            addedReference: existing?.addedReference ?? receipt.addedReference
        )
        return true
    }

    /// Transfers shared hotword ownership while returning only evidence that must be removed.
    ///
    /// Args:
    ///   entry: The occurrence being retracted.
    ///   retractedIDs: Occurrences that cannot provide remaining evidence.
    /// Returns:
    ///   The owned entries to undo, or nil when another occurrence supports all of them.
    mutating func receiptForRetraction(from entry: Entry, excluding retractedIDs: Set<UUID>) -> CorrectionLearningReceipt? {
        guard let receipt = entry.receipt else { return nil }
        if transferReceipt(from: entry, excluding: retractedIDs) { return nil }
        guard let hotword = receipt.addedHotword,
              let index = entries.firstIndex(where: {
                  !retractedIDs.contains($0.id) && $0.candidate.correctedText == entry.candidate.correctedText
              }) else { return receipt }
        let existing = entries[index].receipt
        entries[index].receipt = CorrectionLearningReceipt(
            candidate: entries[index].candidate,
            addedHotword: existing?.addedHotword ?? hotword,
            addedMapping: existing?.addedMapping,
            hotwordRevision: existing?.addedHotword != nil ? existing?.hotwordRevision : receipt.hotwordRevision,
            mappingRevision: existing?.mappingRevision,
            addedReference: existing?.addedReference
        )
        return CorrectionLearningReceipt(
            candidate: receipt.candidate, addedHotword: nil, addedMapping: receipt.addedMapping,
            hotwordRevision: nil, mappingRevision: receipt.mappingRevision,
            addedReference: receipt.addedReference
        )
    }

    /// Finds the one occurrence whose replacement reproduces the complete span.
    private static func exactReplacementRange(
        _ candidate: CorrectionCandidate, baseline: String, edited: String
    ) -> NSRange? {
        var searchStart = baseline.startIndex
        var found: NSRange?
        while searchStart < baseline.endIndex,
              let range = baseline.range(of: candidate.wrongText, range: searchStart..<baseline.endIndex) {
            var replaced = baseline
            replaced.replaceSubrange(range, with: candidate.correctedText)
            if replaced == edited {
                guard found == nil else { return nil }
                found = NSRange(range, in: baseline)
            }
            searchStart = range.upperBound
        }
        return found
    }
}

enum CorrectionLearningStoreError: Error {
    case invalidCandidate
    case conflictsWithExistingRule
    case referenceCapacityExceeded
}

struct CorrectionLearningPersistenceError: LocalizedError {
    let writeError: Error
    let rollbackError: Error

    var errorDescription: String? {
        "Correction dictionary write failed: \(writeError.localizedDescription); "
            + "rollback also failed: \(rollbackError.localizedDescription)"
    }
}

struct CorrectionLearningStore {
    let persistence: any CorrectionVocabularyPersisting
    let configuration: ProperNounReferenceConfiguration

    init(persistence: any CorrectionVocabularyPersisting = Type4MeCorrectionVocabularyPersistence(),
         configuration: ProperNounReferenceConfiguration = .production) {
        self.persistence = persistence
        self.configuration = configuration
    }

    /// Adds a reliable correction without replacing a user's existing rule.
    ///
    /// Args:
    ///   candidate: A verified replacement from the current dictated span.
    /// Returns:
    ///   Ownership of newly added entries, or nil when they already exist.
    /// Throws:
    ///   A persistence error, including any failure to restore the previous word list.
    @discardableResult
    func learn(_ candidate: CorrectionCandidate) throws -> CorrectionLearningReceipt? {
        CorrectionVocabularyMutation.lock.lock()
        var changedHotwords = false
        var changedMappings = false
        defer {
            CorrectionVocabularyMutation.lock.unlock()
            persistence.publishChanges(hotwords: changedHotwords, mappings: changedMappings)
        }
        let oldHotwords = try persistence.loadHotwords()
        let oldMappings = try persistence.loadMappings()
        let oldReferences = try persistence.loadReferences()
        let appMappings = try persistence.loadAppMappings(bundleIdentifier: candidate.bundleIdentifier)
        let key = Self.triggerKey(candidate.wrongText)
        guard (!key.isEmpty || candidate.learningScope == .vocabularyOnly),
              !candidate.correctedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CorrectionLearningStoreError.invalidCandidate
        }
        guard candidate.learningScope == .vocabularyOnly || !(oldMappings + appMappings).contains(where: {
                  Self.triggerKey($0.trigger) == key && $0.replacement != candidate.correctedText
              }) else { throw CorrectionLearningStoreError.conflictsWithExistingRule }
        var newHotwords = oldHotwords
        var addedHotword: String?
        if !newHotwords.contains(where: { $0.caseInsensitiveCompare(candidate.correctedText) == .orderedSame }) {
            addedHotword = candidate.correctedText
            newHotwords.insert(candidate.correctedText, at: 0)
        }
        var newMappings = oldMappings
        var addedMapping: CorrectionMapping?
        // An app-specific manual rule is not promoted to a global automatic rule.
        if candidate.learningScope == .replacementRule,
           !(oldMappings + appMappings).contains(where: { Self.triggerKey($0.trigger) == key }) {
            let mapping = CorrectionMapping(trigger: candidate.wrongText, replacement: candidate.correctedText)
            addedMapping = mapping
            newMappings.append(mapping)
        }
        var newReferences = oldReferences
        var addedReference: LearnedCorrectionReference?
        if candidate.learningScope == .contextualReference,
           !oldReferences.contains(where: {
               $0.wrongText == candidate.wrongText && $0.correctedText == candidate.correctedText
                   && $0.bundleIdentifier == candidate.bundleIdentifier
           }) {
            guard oldReferences.count < configuration.maximumStoredReferences else {
                throw CorrectionLearningStoreError.referenceCapacityExceeded
            }
            let reference = LearnedCorrectionReference(
                wrongText: candidate.wrongText, correctedText: candidate.correctedText,
                bundleIdentifier: candidate.bundleIdentifier
            )
            newReferences.append(reference)
            addedReference = reference
        }
        guard addedHotword != nil || addedMapping != nil || addedReference != nil else { return nil }
        try persist(hotwords: newHotwords, mappings: newMappings, references: newReferences,
                    oldHotwords: oldHotwords, oldMappings: oldMappings, oldReferences: oldReferences)
        changedHotwords = newHotwords != oldHotwords
        changedMappings = newMappings != oldMappings
        return CorrectionLearningReceipt(
            candidate: candidate, addedHotword: addedHotword, addedMapping: addedMapping,
            hotwordRevision: persistence.hotwordRevision(candidate.correctedText),
            mappingRevision: persistence.mappingRevision(candidate.wrongText),
            addedReference: addedReference
        )
    }

    /// Removes only unchanged entries created by this automatic learning operation.
    ///
    /// Args:
    ///   receipt: Ownership returned by a successful learn call.
    /// Throws:
    ///   A persistence error; callers must not report a successful undo on failure.
    func undo(_ receipt: CorrectionLearningReceipt) throws {
        CorrectionVocabularyMutation.lock.lock()
        var changedHotwords = false
        var changedMappings = false
        defer {
            CorrectionVocabularyMutation.lock.unlock()
            persistence.publishChanges(hotwords: changedHotwords, mappings: changedMappings)
        }
        let oldHotwords = try persistence.loadHotwords()
        let oldMappings = try persistence.loadMappings()
        let oldReferences = try persistence.loadReferences()
        var newReferences = oldReferences
        if let owned = receipt.addedReference {
            newReferences.removeAll { $0 == owned }
        }
        var newMappings = oldMappings
        let key = Self.triggerKey(receipt.candidate.wrongText)
        let matchingRules = oldMappings.filter { Self.triggerKey($0.trigger) == key }
        let ruleWasChanged = receipt.addedMapping != nil && (
            matchingRules.contains { $0 != receipt.addedMapping }
                || persistence.mappingRevision(receipt.candidate.wrongText) != receipt.mappingRevision
        )
        if !ruleWasChanged, let owned = receipt.addedMapping, let index = newMappings.firstIndex(of: owned) {
            newMappings.remove(at: index)
        }
        var newHotwords = oldHotwords
        let remainingRules = try newMappings + persistence.loadAppMappings(bundleIdentifier: receipt.candidate.bundleIdentifier)
        if let owned = receipt.addedHotword, !ruleWasChanged,
           persistence.hotwordRevision(owned) == receipt.hotwordRevision,
           !remainingRules.contains(where: { $0.replacement.caseInsensitiveCompare(owned) == .orderedSame }),
           !newReferences.contains(where: { $0.correctedText.caseInsensitiveCompare(owned) == .orderedSame }),
           let index = newHotwords.firstIndex(of: owned) {
            newHotwords.remove(at: index)
        }
        try persist(hotwords: newHotwords, mappings: newMappings, references: newReferences,
                    oldHotwords: oldHotwords, oldMappings: oldMappings, oldReferences: oldReferences)
        changedHotwords = newHotwords != oldHotwords
        changedMappings = newMappings != oldMappings
    }

    /// Uses the same whitespace-insensitive trigger identity as snippet replacement.
    private static func triggerKey(_ text: String) -> String {
        text.filter { !$0.isWhitespace }.lowercased()
    }

    /// Writes changed vocabulary parts, rolling back earlier writes on a later failure.
    ///
    /// Args:
    ///   hotwords: Updated ASR vocabulary.
    ///   mappings: Explicitly accepted deterministic rules, unchanged during automatic learning.
    ///   references: Updated contextual spelling evidence.
    ///   oldHotwords: Previous ASR vocabulary for rollback.
    ///   oldMappings: Previous deterministic rules for rollback.
    ///   oldReferences: Previous spelling evidence for change detection.
    /// Throws:
    ///   The write failure, including rollback failures when restoration is incomplete.
    private func persist(
        hotwords: [String], mappings: [CorrectionMapping], references: [LearnedCorrectionReference],
        oldHotwords: [String], oldMappings: [CorrectionMapping], oldReferences: [LearnedCorrectionReference]
    ) throws {
        let hotwordsChanged = hotwords != oldHotwords
        var mappingsWritten = false
        if hotwordsChanged { try persistence.saveHotwords(hotwords) }
        do {
            if mappings != oldMappings {
                try persistence.saveMappings(mappings)
                mappingsWritten = true
            }
            if references != oldReferences { try persistence.saveReferences(references) }
        } catch let writeError {
            var rollbackError: Error?
            if mappingsWritten {
                do { try persistence.saveMappings(oldMappings) }
                catch { rollbackError = error }
            }
            if hotwordsChanged {
                do { try persistence.saveHotwords(oldHotwords) }
                catch { rollbackError = rollbackError ?? error }
            }
            if let rollbackError {
                throw CorrectionLearningPersistenceError(writeError: writeError, rollbackError: rollbackError)
            }
            throw writeError
        }
    }
}

struct PostInjectionLearningOptions: Equatable, Sendable {
    var correctionEnabled: Bool
    var expressionLearningEnabled: Bool
    var appCategory: ApplicationCategory
}

struct PostInjectionLearningPlan: Equatable, Sendable {
    let correctionEnabled: Bool
    let expressionLearningEnabled: Bool

    var shouldTrackInjection: Bool {
        correctionEnabled || expressionLearningEnabled
    }

    static func isBaseEligible(
        settings: IntelliSenseSettings?,
        modeID: UUID,
        startedModeID: UUID?,
        isCrossModeFallback: Bool,
        aborted: Bool,
        guardRejected: Bool,
        contextAvailability: ContextAvailability?
    ) -> Bool {
        guard !aborted,
              !guardRejected,
              contextAvailability != .sensitive,
              PostInjectionLearningCoordinator.supports(modeID: modeID),
              let settings, settings.privacyPolicyAvailable else { return false }

        let correctionEligible = settings.correctionDetectionEnabled
        let expressionEligible = settings.expressionLearningEnabled
            && modeID == ProcessingMode.intelliSenseId
            && !isCrossModeFallback
            && startedModeID == ProcessingMode.intelliSenseId

        return correctionEligible || expressionEligible
    }

    static func resolve(
        settings: IntelliSenseSettings?,
        modeID: UUID,
        startedModeID: UUID?,
        isCrossModeFallback: Bool,
        aborted: Bool,
        guardRejected: Bool,
        contextAvailability: ContextAvailability?,
        targetBundleIdentifier: String?
    ) -> Self {
        let isBase = isBaseEligible(
            settings: settings,
            modeID: modeID,
            startedModeID: startedModeID,
            isCrossModeFallback: isCrossModeFallback,
            aborted: aborted,
            guardRejected: guardRejected,
            contextAvailability: contextAvailability
        )
        let blocked = contextAvailability == .blacklisted
            || settings?.isBlacklisted(bundleIdentifier: targetBundleIdentifier) == true
        let common = isBase && !blocked
        return Self(
            correctionEnabled: common && settings?.correctionDetectionEnabled == true,
            expressionLearningEnabled: common
                && settings?.expressionLearningEnabled == true
                && modeID == ProcessingMode.intelliSenseId
                && !isCrossModeFallback
                && startedModeID == ProcessingMode.intelliSenseId
        )
    }
}

@MainActor
final class PostInjectionLearningCoordinator: NSObject {
    static let shared = PostInjectionLearningCoordinator()

    private struct ActiveObservation {
        let id: UUID
        var revision: UUID
        var lastVisibleChange: ContinuousClock.Instant
        let context: CorrectionObservationContext
        let observer: AXObserver?
        let observesElementDestruction: Bool
        var options: PostInjectionLearningOptions
        let startedAt: Date
        let baselineVisibleValue: String
        let visibleInjectedRange: NSRange
        let visibleInjectedText: String
        var lastRawFullValue: String
        var lastVisibleFullValue: String
        var lastReliableVisibleInjectedText: String
        var lastReliableObservedAt: Date
        var latestResolution: InjectedTextResolution
        var hasObservedVisibleChanges: Bool
        var lastSelectedRange: NSRange?
    }

    private struct PendingCorrectionCandidate {
        let observationID: UUID
        let revision: UUID
        let candidate: CorrectionCandidate
        let observedText: String
        let comparisonText: String
    }

    private struct SettledCorrectionAnalysis {
        let observation: ActiveObservation
        let ledger: CorrectionLearningLedger
        let dismissed: [CorrectionCandidate]
        let task: Task<Void, Never>
    }

    private var active: ActiveObservation?
    private var pendingBeginID: UUID?
    private var timeoutTask: Task<Void, Never>?
    private var stableWindowTask: Task<Void, Never>?
    private var readRetryTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Never>?
    private var analysisRevision: UUID?
    private var pollingTask: Task<Void, Never>?
    private var inputReadTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var settledAnalyses: [UUID: SettledCorrectionAnalysis] = [:]
    private var pendingCorrectionCandidate: PendingCorrectionCandidate?
    private var correctionLedger: CorrectionLearningLedger?
    private var ledgerObservationID: UUID?
    private var dismissedCorrections: [CorrectionCandidate] = []
    /// Keep the panel truly lazy. `cancelObservation()` runs at the start of
    /// every recording, including when correction learning is disabled; using
    /// a Swift `lazy` property there would still instantiate its NSHostingView.
    private var panelController: CorrectionLearningPanelController?
    private let learningStore = CorrectionLearningStore()
    private let historyStore: HistoryStore
    private let timing: UserEditObservationTiming

    init(
        historyStore: HistoryStore = .shared,
        timing: UserEditObservationTiming = .production
    ) {
        self.historyStore = historyStore
        self.timing = timing
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange),
            name: .intelliSenseSettingsDidChange,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationDidTerminate(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    var isPanelControllerLoaded: Bool { panelController != nil }

    nonisolated static func supports(modeID: UUID) -> Bool {
        [ProcessingMode.directId, ProcessingMode.smartDirectId,
         ProcessingMode.formalWritingId, ProcessingMode.intelliSenseId].contains(modeID)
    }

    func begin(
        _ context: CorrectionObservationContext,
        options: PostInjectionLearningOptions
    ) {
        finalizeObservation(reason: .cancelled, hidePanel: true)
        let requestID = UUID()
        pendingBeginID = requestID
        Task { [weak self] in
            let settings = await IntelliSenseSettingsStore.shared.load()
            guard let self, self.pendingBeginID == requestID else { return }
            self.pendingBeginID = nil
            guard settings.privacyPolicyAvailable,
                  !settings.isBlacklisted(bundleIdentifier: context.bundleIdentifier) else {
                DebugFileLogger.log("correction observer skipped: record=\(context.sourceRecordID) reason=policyChanged bundle=\(context.bundleIdentifier)")
                self.recordUnavailable(context: context)
                return
            }
            var permitted = options
            permitted.expressionLearningEnabled = permitted.expressionLearningEnabled
                && settings.expressionLearningEnabled
                && context.modeID == ProcessingMode.intelliSenseId
            self.beginAuthorized(context, options: permitted)
        }
    }

    /// Starts observing only after a current privacy-policy check has completed.
    private func beginAuthorized(
        _ context: CorrectionObservationContext,
        options: PostInjectionLearningOptions
    ) {
        guard Self.supports(modeID: context.modeID),
              options.correctionEnabled || options.expressionLearningEnabled
        else {
            DebugFileLogger.log("correction observer skipped: record=\(context.sourceRecordID) reason=unsupportedLearningPlan bundle=\(context.bundleIdentifier)")
            return
        }

        let baselineProjection = VisibleTextProjection.project(context.baselineValue)
        guard let visibleInjectedRange = baselineProjection.projectedRange(
            from: context.injectedRange
        ) else {
            DebugFileLogger.log("correction observer skipped: record=\(context.sourceRecordID) reason=invalidProjectedRange bundle=\(context.bundleIdentifier)")
            recordUnavailable(context: context)
            return
        }
        guard let rawInjectedRange = Range(context.injectedRange, in: context.baselineValue) else {
            recordUnavailable(context: context)
            return
        }
        let visibleInjectedText = VisibleTextProjection.project(
            String(context.baselineValue[rawInjectedRange])
        ).text

        var observer: AXObserver?
        let createStatus = AXObserverCreate(context.processIdentifier, correctionAXObserverCallback, &observer)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var observesElementDestruction = false
        if createStatus == .success, let observer {
            let addStatus = AXObserverAddNotification(
                observer, context.element, kAXValueChangedNotification as CFString, refcon
            )
            observesElementDestruction = AXObserverAddNotification(
                observer, context.element, kAXUIElementDestroyedNotification as CFString, refcon
            ) == .success
            CFRunLoopAddSource(
                CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), CFRunLoopMode.commonModes
            )
            if addStatus != .success {
                DebugFileLogger.log("correction observer polling: record=\(context.sourceRecordID) addStatus=\(addStatus.rawValue)")
            }
        } else {
            observer = nil
            DebugFileLogger.log("correction observer polling: record=\(context.sourceRecordID) createStatus=\(createStatus.rawValue)")
        }
        active = ActiveObservation(
            id: UUID(),
            revision: UUID(),
            lastVisibleChange: .now,
            context: context,
            observer: observer,
            observesElementDestruction: observesElementDestruction,
            options: options,
            startedAt: Date(),
            baselineVisibleValue: baselineProjection.text,
            visibleInjectedRange: visibleInjectedRange,
            visibleInjectedText: visibleInjectedText,
            lastRawFullValue: context.baselineValue,
            lastVisibleFullValue: baselineProjection.text,
            lastReliableVisibleInjectedText: visibleInjectedText,
            lastReliableObservedAt: Date(),
            latestResolution: InjectedTextResolution(
                text: visibleInjectedText,
                confidence: .exact,
                changedInsideInjection: false,
                changedOutsideInjection: false,
                failure: nil
            ),
            hasObservedVisibleChanges: false,
            lastSelectedRange: context.afterSelectedRange
        )
        pendingCorrectionCandidate = nil
        correctionLedger = CorrectionLearningLedger(originalText: visibleInjectedText)
        ledgerObservationID = active?.id
        dismissedCorrections = []
        DebugFileLogger.log("correction observer started: record=\(context.sourceRecordID) bundle=\(context.bundleIdentifier) injectedLength=\(context.injectedText.count)")
        Task { await UserEditObservationMetrics.shared.record(.observationStarted) }

        let observationID = active?.id
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(for: self.timing.pollingInterval)
                guard !Task.isCancelled, self.active?.id == observationID else { return }
                self.captureCurrentValue(isRetry: false)
            }
        }
        // Observe only that typing occurred. Key content is neither retained nor sent.
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let isSubmissionKey = event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)
            Task { @MainActor [weak self] in
                guard let self, self.active?.id == observationID else { return }
                self.scheduleInputRead(observationID: observationID, readImmediately: isSubmissionKey)
            }
        }

        timeoutTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.timing.observationTimeout)
            guard !Task.isCancelled else { return }
            await self.flushPendingCorrection()
            guard !Task.isCancelled else { return }
            self.finalizeObservation(
                reason: .timeout,
                hidePanel: self.correctionLedger?.entries.contains(where: { $0.receipt != nil }) != true
            )
        }
        captureCurrentValue(isRetry: false)
    }

    /// Compatibility entry point for the existing correction-card tests and call sites.
    func begin(_ context: CorrectionObservationContext) {
        begin(context, options: PostInjectionLearningOptions(
            correctionEnabled: true,
            expressionLearningEnabled: false,
            appCategory: AppContextClassifier.classify(
                bundleIdentifier: context.bundleIdentifier,
                appName: nil
            )
        ))
    }

    func cancelObservation() {
        finalizeObservation(reason: .cancelled, hidePanel: true)
    }

    func finalizeBeforeNextRecording() async {
        let observationID = active?.id
        let beginID = pendingBeginID
        await flushPendingCorrection()
        guard active?.id == observationID, pendingBeginID == beginID else { return }
        finalizeObservation(reason: .nextRecording, hidePanel: true)
    }

    func finalizeBeforeRevise() async {
        let observationID = active?.id
        let beginID = pendingBeginID
        await flushPendingCorrection()
        guard active?.id == observationID, pendingBeginID == beginID else { return }
        finalizeObservation(reason: .reviseStarted, hidePanel: true)
    }

    /// Starts due analysis without making the next recording wait for a model response.
    private func flushPendingCorrection() async {
        guard let observation = active,
              observation.lastVisibleChange.duration(to: .now) >= timing.stableWindow else { return }
        stableWindowTask?.cancel()
        stableWindowTask = nil
        if pendingCorrectionCandidate == nil { analyzeStableValue() }
        guard active?.id == observation.id, active?.revision == observation.revision else { return }
        await presentPendingCandidate(expectedText: observation.lastReliableVisibleInjectedText)
    }

    private func recordUnavailable(context: CorrectionObservationContext) {
        Task {
            _ = await historyStore.updateUserEditObservation(
                recordID: context.sourceRecordID,
                text: nil,
                status: .unavailable,
                observedAt: nil
            )
        }
    }

    private func finalizeObservation(
        reason: UserEditObservationEndReason,
        hidePanel: Bool,
        confirmedFocusChange: Bool = false
    ) {
        pendingBeginID = nil
        guard var observation = active else {
            if hidePanel { panelController?.hideAfterObservationEnds(reason: reason) }
            return
        }
        timeoutTask?.cancel()
        stableWindowTask?.cancel()
        readRetryTask?.cancel()
        pollingTask?.cancel()
        inputReadTask?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        timeoutTask = nil
        stableWindowTask = nil
        readRetryTask = nil
        pollingTask = nil
        inputReadTask = nil

        var effectiveReason = reason
        var didChangeFocus = confirmedFocusChange
        // A revoked policy must not cause a final input read. The bound field
        // is read again only at a normal completion boundary.
        if [.nextRecording, .timeout, .reviseStarted].contains(reason),
           let currentSnapshot = copyObservedContentSnapshot(
               for: observation
           ) {
            switch visibleTransition(currentSnapshot, observation: observation) {
            case .valueCleared:
                effectiveReason = .valueCleared
            case .structureChanged:
                effectiveReason = .structureChanged
            case .changed:
                applyResolution(
                    rawValue: currentSnapshot.rawValue,
                    visibleValue: currentSnapshot.visibleValue,
                    to: &observation
                )
            case .unchanged:
                break
            }
        } else if [.nextRecording, .timeout, .reviseStarted].contains(reason) {
            effectiveReason = .readFailure
            didChangeFocus = hasConfirmedFocusChange(from: observation.context)
        }

        if [.nextRecording, .timeout, .reviseStarted].contains(effectiveReason) {
            _ = retractSupersededLearning(for: observation)
        }
        // Submission destroys/clears the field before a remote model can reply.
        // Keep only the last bounded, unambiguous edit; no further field reads are allowed.
        retainSettledAnalysis(
            observation: observation, reason: effectiveReason, confirmedFocusChange: didChangeFocus
        )
        // MainActor serializes this gate with notifications and analysis callbacks.
        active = nil
        pendingCorrectionCandidate = nil

        if let observer = observation.observer {
            AXObserverRemoveNotification(
                observer, observation.context.element, kAXValueChangedNotification as CFString
            )
            if observation.observesElementDestruction {
                AXObserverRemoveNotification(
                    observer, observation.context.element, kAXUIElementDestroyedNotification as CFString
                )
            }
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), CFRunLoopMode.commonModes
            )
        }

        settleHistoryAndExpression(observation: observation, reason: effectiveReason)
        Task {
            await UserEditObservationMetrics.shared.record(
                .observationFinalized,
                reason: effectiveReason.rawValue
            )
        }
        if hidePanel { panelController?.hideAfterObservationEnds(reason: reason) }
    }

    fileprivate func accessibilityValueDidChange(element: AXUIElement) {
        guard let active, CFEqual(active.context.element, element) else { return }
        captureCurrentValue(isRetry: false)
    }

    /// Coalesces keyboard activity into a same-field read for editors with missing AX notifications.
    ///
    /// Args:
    ///   observationID: The observation that owned the key event; stale events are ignored.
    ///   readImmediately: Attempts to retain the latest snapshot when a submission key arrives.
    private func scheduleInputRead(observationID: UUID?, readImmediately: Bool) {
        if readImmediately || inputReadTask == nil { captureCurrentValue(isRetry: false) }
        guard active?.id == observationID else { return }
        inputReadTask?.cancel()
        inputReadTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.timing.inputReadDebounce)
            guard !Task.isCancelled, self.active?.id == observationID else { return }
            self.inputReadTask = nil
            self.captureCurrentValue(isRetry: false)
        }
    }

    fileprivate func accessibilityElementWasDestroyed(element: AXUIElement) {
        guard let active, CFEqual(active.context.element, element) else { return }
        finalizeObservation(reason: .elementDestroyed, hidePanel: true)
    }

    @objc private func settingsDidChange() {
        Task { [weak self] in
            guard let self else { return }
            let settings = await IntelliSenseSettingsStore.shared.load()
            for (id, pending) in self.settledAnalyses {
                if !settings.privacyPolicyAvailable
                    || settings.isBlacklisted(bundleIdentifier: pending.observation.context.bundleIdentifier) {
                    pending.task.cancel()
                    self.settledAnalyses.removeValue(forKey: id)
                }
            }
            guard var active = self.active else { return }
            guard settings.privacyPolicyAvailable else {
                self.finalizeObservation(reason: .settingsDisabled, hidePanel: true)
                return
            }
            if settings.isBlacklisted(bundleIdentifier: active.context.bundleIdentifier) {
                self.finalizeObservation(reason: .appBlacklisted, hidePanel: true)
                return
            }
            active.options.correctionEnabled = active.options.correctionEnabled
                && settings.correctionDetectionEnabled
            active.options.expressionLearningEnabled = active.options.expressionLearningEnabled
                && settings.expressionLearningEnabled
            guard active.options.correctionEnabled || active.options.expressionLearningEnabled else {
                self.finalizeObservation(reason: .settingsDisabled, hidePanel: true)
                return
            }
            self.active = active
        }
    }

    @objc private func applicationDidTerminate(_ notification: Notification) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
            as? NSRunningApplication,
              application.processIdentifier == active?.context.processIdentifier
        else { return }
        finalizeObservation(reason: .appTerminated, hidePanel: true)
    }

    private func captureCurrentValue(isRetry: Bool) {
        guard var observation = active else { return }
        guard let currentSnapshot = copyObservedContentSnapshot(for: observation) else {
            if !isRetry {
                readRetryTask?.cancel()
                readRetryTask = Task { [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(for: self.timing.readRetryDelay)
                    guard !Task.isCancelled else { return }
                    self.captureCurrentValue(isRetry: true)
                }
            } else {
                DebugFileLogger.log(
                    "user edit observation finalized: reason=readFailure "
                        + "bundle=\(observation.context.bundleIdentifier)"
                )
                finalizeObservation(
                    reason: .readFailure, hidePanel: true,
                    confirmedFocusChange: hasConfirmedFocusChange(from: observation.context)
                )
            }
            return
        }
        readRetryTask?.cancel()
        readRetryTask = nil
        switch visibleTransition(currentSnapshot, observation: observation) {
        case .valueCleared:
            finalizeObservation(reason: .valueCleared, hidePanel: true)
            return
        case .structureChanged:
            finalizeObservation(reason: .structureChanged, hidePanel: true)
            return
        case .unchanged:
            observation.lastRawFullValue = currentSnapshot.rawValue
            observation.lastSelectedRange = currentSnapshot.selectedRange
            active = observation
            return
        case .changed:
            break
        }

        observation.lastRawFullValue = currentSnapshot.rawValue
        observation.lastSelectedRange = currentSnapshot.selectedRange
        applyResolution(
            rawValue: currentSnapshot.rawValue,
            visibleValue: currentSnapshot.visibleValue,
            to: &observation
        )
        active = observation

        guard retractSupersededLearning(for: observation) else { return }
        analysisTask?.cancel()
        analysisTask = nil
        analysisRevision = nil
        pendingCorrectionCandidate = nil

        stableWindowTask?.cancel()
        stableWindowTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.timing.stableWindow)
            guard !Task.isCancelled, let active = self.active,
                  active.id == observation.id, active.revision == observation.revision else { return }
            guard let current = self.copyObservedContentSnapshot(for: active) else {
                self.captureCurrentValue(isRetry: false)
                return
            }
            guard !current.isPlaceholder,
                  current.visibleValue == active.lastVisibleFullValue
            else {
                self.captureCurrentValue(isRetry: false)
                return
            }
            self.analyzeStableValue()
        }
    }

    private func applyResolution(
        rawValue: String,
        visibleValue: String,
        to observation: inout ActiveObservation
    ) {
        observation.lastRawFullValue = rawValue
        observation.lastVisibleFullValue = visibleValue
        observation.revision = UUID()
        observation.lastVisibleChange = .now
        observation.hasObservedVisibleChanges = true
        let resolution = InjectedTextResolver.resolve(
            baseline: observation.baselineVisibleValue,
            injectedRange: observation.visibleInjectedRange,
            current: visibleValue,
            budget: timing.resolverBudget
        )
        observation.latestResolution = resolution
        let resolutionConfidence = resolution.confidence
        let resolutionFailure = resolution.failure?.rawValue
        Task {
            let event: UserEditObservationMetrics.Event
            switch resolutionConfidence {
            case .exact: event = .snapshotExact
            case .anchored: event = .snapshotAnchored
            case .ambiguous: event = .snapshotAmbiguous
            }
            await UserEditObservationMetrics.shared.record(
                event,
                reason: resolutionFailure
            )
        }
        guard resolution.confidence != .ambiguous,
              let resolvedText = resolution.text,
              !resolvedText.isEmpty
        else { return }
        observation.lastReliableVisibleInjectedText = resolvedText
        observation.lastReliableObservedAt = Date()
    }

    private func visibleTransition(
        _ snapshot: ObservedContentSnapshot,
        observation: ActiveObservation
    ) -> UserEditVisibleTransition {
        // The reader already verified the same control and representation. An
        // editor's placeholder is a cleared field, never the user's edited text.
        if snapshot.isPlaceholder { return .valueCleared }
        return UserEditVisibleStateMachine.classify(
            currentVisibleValue: snapshot.visibleValue,
            isPlaceholder: snapshot.isPlaceholder,
            baselineVisibleValue: observation.baselineVisibleValue,
            visibleInjectedRange: observation.visibleInjectedRange,
            visibleInjectedText: observation.visibleInjectedText,
            lastReliableVisibleInjectedText: observation.lastReliableVisibleInjectedText,
            previousVisibleFullValue: observation.lastVisibleFullValue
        )
    }

    /// Identifies a known new target without interpreting an AX read error as a focus change.
    ///
    /// Args:
    ///   context: Original control and process owning the observed dictation.
    /// Returns:
    ///   True only when a successfully resolved focus identifies a different target.
    private func hasConfirmedFocusChange(from context: CorrectionObservationContext) -> Bool {
        guard let current = FocusedInputResolver.resolve() else { return false }
        return current.application.processIdentifier != context.processIdentifier
            || current.element.map { !CFEqual($0, context.element) } == true
    }

    private func analyzeStableValue() {
        guard let observation = active,
              observation.options.correctionEnabled,
              observation.latestResolution.confidence != .ambiguous,
              ledgerObservationID == observation.id,
              let original = correctionLedger?.comparisonText,
              observation.lastReliableVisibleInjectedText != original,
              analysisRevision != observation.revision
        else { return }
        let edited = observation.lastReliableVisibleInjectedText
        analysisTask?.cancel()
        analysisRevision = observation.revision
        analysisTask = Task { [weak self] in
            let settings = await IntelliSenseSettingsStore.shared.load()
            guard !Task.isCancelled, settings.privacyPolicyAvailable,
                  !settings.isBlacklisted(bundleIdentifier: observation.context.bundleIdentifier) else { return }
            let semantic = await SemanticCorrectionAnalyzer.analyze(
                original: original, edited: edited,
                sourceRecordID: observation.context.sourceRecordID
            )
            guard !Task.isCancelled else { return }
            let result: CorrectionDiffResult
            let scope: CorrectionLearningScope
            switch semantic {
            case .evaluated(let evaluated):
                result = evaluated
                if case .candidate(let wrong, _) = evaluated, !wrong.isEmpty {
                    scope = .contextualReference
                } else {
                    scope = .vocabularyOnly
                }
            case .unavailable:
                // Without the semantic decision, spelling similarity cannot establish
                // that the edit names a specific entity. Keep the user's dictionary unchanged.
                result = .rejected(.invalidCandidate)
                scope = .vocabularyOnly
            }
            guard !Task.isCancelled, let self else { return }
            if self.active?.id != observation.id {
                await self.completeSettledAnalysis(
                    result, observation: observation, observedText: edited,
                    comparisonText: original, learningScope: scope
                )
                return
            }
            guard self.active?.id == observation.id,
                  self.active?.revision == observation.revision,
                  self.active?.lastReliableVisibleInjectedText == edited,
                  self.correctionLedger?.comparisonText == original
            else { return }
            await self.stageCandidateResult(
                result,
                observation: observation,
                observedText: edited,
                comparisonText: original,
                learningScope: scope
            )
            // The policy await inside presentation can race with submission. Keep
            // ownership until either the active ledger or its settled snapshot commits.
            if !Task.isCancelled, self.settledAnalyses[observation.id] != nil {
                await self.completeSettledAnalysis(
                    result, observation: observation, observedText: edited,
                    comparisonText: original, learningScope: scope
                )
            } else if self.active?.id == observation.id,
                      self.analysisRevision == observation.revision {
                self.analysisTask = nil
            }
        }
    }

    /// Transfers a final same-field edit to a bounded job that survives submission.
    ///
    /// Args:
    ///   observation: Last reliable snapshot, never the cleared or replacement field.
    ///   reason: Observation boundary; revoked policy and ambiguous resets discard work.
    ///   confirmedFocusChange: Distinguishes a known new target from a failed same-field read.
    private func retainSettledAnalysis(
        observation: ActiveObservation, reason: UserEditObservationEndReason,
        confirmedFocusChange: Bool
    ) {
        let maySettle = [.valueCleared, .nextRecording, .timeout, .elementDestroyed,
                         .appTerminated].contains(reason) || (reason == .readFailure && confirmedFocusChange)
        guard maySettle, observation.options.correctionEnabled,
              observation.latestResolution.confidence != .ambiguous,
              observation.hasObservedVisibleChanges,
              ledgerObservationID == observation.id,
              let ledger = correctionLedger,
              ledger.comparisonText != observation.lastReliableVisibleInjectedText else {
            analysisTask?.cancel()
            analysisTask = nil
            analysisRevision = nil
            return
        }
        active = observation
        analyzeStableValue()
        guard let task = analysisTask, analysisRevision == observation.revision else { return }
        if settledAnalyses.count >= timing.maximumPendingAnalyses,
           let oldest = settledAnalyses.min(by: {
               $0.value.observation.startedAt < $1.value.observation.startedAt
           }) {
            oldest.value.task.cancel()
            settledAnalyses.removeValue(forKey: oldest.key)
            DebugFileLogger.log("correction analysis discarded: reason=queue_limit")
        }
        settledAnalyses[observation.id] = SettledCorrectionAnalysis(
            observation: observation, ledger: ledger, dismissed: dismissedCorrections, task: task
        )
        analysisTask = nil
        analysisRevision = nil
    }

    /// Commits a model result against an immutable submitted edit, with a fresh policy check.
    ///
    /// Args:
    ///   result: Locally validated model decision or deterministic offline fallback.
    ///   observation: Exact observation revision sent to the analyzer.
    ///   observedText: Last reliable text before this field was submitted or left.
    ///   comparisonText: Dictionary ledger checkpoint used by this request.
    ///   learningScope: Model decisions add vocabulary without broad replacement rules.
    private func completeSettledAnalysis(
        _ result: CorrectionDiffResult, observation: ActiveObservation,
        observedText: String, comparisonText: String, learningScope: CorrectionLearningScope
    ) async {
        let settings = await IntelliSenseSettingsStore.shared.load()
        guard !Task.isCancelled,
              let pending = settledAnalyses.removeValue(forKey: observation.id),
              pending.observation.revision == observation.revision,
              pending.observation.lastReliableVisibleInjectedText == observedText,
              pending.ledger.comparisonText == comparisonText,
              settings.privacyPolicyAvailable,
              !settings.isBlacklisted(bundleIdentifier: observation.context.bundleIdentifier)
        else { return }
        guard case .candidate(let wrong, let corrected) = result else {
            if case .rejected(let reason) = result {
                DebugFileLogger.log("correction settled analysis rejected: record=\(observation.context.sourceRecordID) reason=\(reason.rawValue)")
            }
            return
        }
        let candidate = CorrectionCandidate(
            wrongText: wrong, correctedText: corrected,
            sourceRecordID: observation.context.sourceRecordID,
            bundleIdentifier: observation.context.bundleIdentifier, learningScope: learningScope
        )
        guard !pending.dismissed.contains(where: {
            $0.wrongText == wrong && $0.correctedText == corrected
        }), pending.ledger.prepare(candidate, observedText: observedText) != nil else { return }
        do {
            guard let receipt = try learningStore.learn(candidate) else { return }
            DebugFileLogger.log("correction learned after settlement: record=\(candidate.sourceRecordID) scope=\(learningScope.rawValue)")
            let panel = panelController ?? CorrectionLearningPanelController()
            panelController = panel
            panel.showAutomaticLearning(
                candidate: candidate, onUndo: { [weak self] in self?.undoLearning(receipt) }, onDismiss: {}
            )
        } catch {
            DebugFileLogger.log("correction settled save failed: record=\(candidate.sourceRecordID) error=\(error.localizedDescription)")
        }
    }

    private func stageCandidateResult(
        _ result: CorrectionDiffResult,
        observation: ActiveObservation,
        observedText: String,
        comparisonText: String,
        learningScope: CorrectionLearningScope = .replacementRule
    ) async {
        switch result {
        case .candidate(let wrongText, let correctedText):
            let candidate = CorrectionCandidate(
                wrongText: wrongText,
                correctedText: correctedText,
                sourceRecordID: observation.context.sourceRecordID,
                bundleIdentifier: observation.context.bundleIdentifier,
                learningScope: learningScope
            )
            guard !dismissedCorrections.contains(where: {
                $0.wrongText == candidate.wrongText && $0.correctedText == candidate.correctedText
            }) else { return }
            pendingCorrectionCandidate = PendingCorrectionCandidate(
                observationID: observation.id,
                revision: observation.revision,
                candidate: candidate,
                observedText: observedText,
                comparisonText: comparisonText
            )
            await presentPendingCandidate(expectedText: observedText)
        case .rejected(let reason):
            DebugFileLogger.log("correction candidate rejected: record=\(observation.context.sourceRecordID) reason=\(reason.rawValue) bundle=\(observation.context.bundleIdentifier)")
            Task {
                await UserEditObservationMetrics.shared.record(
                    .candidateRejected,
                    reason: reason.rawValue
                )
            }
        }
    }

    private func presentPendingCandidate(expectedText: String) async {
        guard let observationID = active?.id, pendingCorrectionCandidate != nil else { return }
        let settings = await IntelliSenseSettingsStore.shared.load()
        guard self.active?.id == observationID else { return }
        guard settings.privacyPolicyAvailable,
              !settings.isBlacklisted(bundleIdentifier: self.active?.context.bundleIdentifier) else {
            finalizeObservation(reason: .settingsDisabled, hidePanel: true)
            return
        }
        guard !Task.isCancelled, let active,
              active.options.correctionEnabled,
              active.latestResolution.confidence != .ambiguous,
              active.lastReliableVisibleInjectedText == expectedText,
              let pending = pendingCorrectionCandidate,
              pending.observationID == active.id,
              pending.revision == active.revision,
              pending.observedText == expectedText,
              correctionLedger?.comparisonText == pending.comparisonText
        else { return }

        // Notifications can lag behind a pending save. Re-read the same focused
        // control and discard the candidate if the user edited, undid or moved.
        guard let current = copyObservedContentSnapshot(for: active) else {
            pendingCorrectionCandidate = nil
            if hasConfirmedFocusChange(from: active.context) {
                finalizeObservation(reason: .readFailure, hidePanel: true, confirmedFocusChange: true)
            }
            return
        }
        guard !current.isPlaceholder,
              current.visibleValue == active.lastVisibleFullValue else {
            pendingCorrectionCandidate = nil
            captureCurrentValue(isRetry: false)
            return
        }

        let candidate = pending.candidate
        pendingCorrectionCandidate = nil
        Task { await UserEditObservationMetrics.shared.record(.candidateDetected) }
        learn(candidate, observation: active, observedText: expectedText)
    }

    private func settleHistoryAndExpression(
        observation: ActiveObservation,
        reason: UserEditObservationEndReason
    ) {
        let settlement = UserEditObservationSettlement.resolve(
            original: observation.visibleInjectedText,
            lastReliableText: observation.lastReliableVisibleInjectedText,
            latestResolutionConfidence: observation.latestResolution.confidence,
            hasObservedExternalChanges: observation.hasObservedVisibleChanges,
            endReason: reason
        )
        let recordID = observation.context.sourceRecordID
        let observedAt = observation.lastReliableObservedAt

        Task {
            let updated = await historyStore.updateUserEditObservation(
                recordID: recordID,
                text: settlement.text,
                status: settlement.status,
                observedAt: observedAt
            )
            if !updated {
                await UserEditObservationMetrics.shared.record(.historyUpdateFailed)
                DebugFileLogger.log(
                    "user edit observation history update failed: status=\(settlement.status.rawValue)"
                )
            } else {
                await UserEditObservationMetrics.shared.record(.historyUpdateSucceeded)
                await BatchCorrectionInferenceCoordinator.shared.schedule(
                    historyStore: historyStore
                )
            }
        }

        guard observation.options.expressionLearningEnabled,
              settlement.text != nil,
              settlement.classification == .expressionEdit
                || settlement.classification == .mixedEdit
        else { return }
        recordExpressionSample(
            active: observation,
            finalValue: observation.lastVisibleFullValue
        )
    }

    /// Persists a verified word correction and offers an undo without another mode choice.
    private func learn(_ candidate: CorrectionCandidate, observation: ActiveObservation, observedText: String) {
        guard ledgerObservationID == observation.id,
              let entry = correctionLedger?.prepare(candidate, observedText: observedText) else { return }
        do {
            let receipt = try learningStore.learn(candidate)
            correctionLedger?.record(entry, receipt: receipt)
            guard let receipt else {
                DebugFileLogger.log("correction already known: record=\(candidate.sourceRecordID) scope=\(candidate.learningScope.rawValue) bundle=\(candidate.bundleIdentifier)")
                return
            }
            Task { await UserEditObservationMetrics.shared.record(.candidateAccepted) }
            let elapsed = observation.lastVisibleChange.duration(to: .now).components
            let elapsedMilliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            DebugFileLogger.log("correction learned: record=\(candidate.sourceRecordID) scope=\(candidate.learningScope.rawValue) elapsedMs=\(elapsedMilliseconds) bundle=\(candidate.bundleIdentifier)")
            let panel = panelController ?? CorrectionLearningPanelController()
            panelController = panel
            panel.showAutomaticLearning(
                candidate: candidate,
                onUndo: { [weak self] in self?.undoLearning(receipt) },
                onDismiss: {}
            )
        } catch {
            DebugFileLogger.log("correction learning save failed: bundle=\(candidate.bundleIdentifier) error=\(error.localizedDescription)")
        }
    }

    /// Retracts a saved candidate when the same dictated span is edited again.
    ///
    /// Returns:
    ///   False if a storage failure prevents retracting it; no replacement is learned then.
    private func retractSupersededLearning(for observation: ActiveObservation) -> Bool {
        guard ledgerObservationID == observation.id, let ledger = correctionLedger else { return true }
        let superseded = observation.latestResolution.confidence == .ambiguous
            ? ledger.entries
            : ledger.supersededEntries(
                currentText: observation.lastReliableVisibleInjectedText, budget: timing.resolverBudget
            )
        let retractedIDs = Set(superseded.map(\.id))
        for entry in superseded {
            do {
                guard var updated = correctionLedger else { return true }
                if let receipt = updated.receiptForRetraction(from: entry, excluding: retractedIDs) {
                    try learningStore.undo(receipt)
                }
                updated.remove(entry.id)
                correctionLedger = updated
                panelController?.hide()
            } catch {
                DebugFileLogger.log("automatic correction retraction failed: \(error.localizedDescription)")
                panelController?.showUndoFailure()
                return false
            }
        }
        return true
    }

    /// Keeps a learned word when only another part of the dictated span was edited.
    ///
    /// Args:
    ///   word: Corrected word owned by the receipt.
    ///   learnedText: Exact dictated span when this word was learned.
    ///   currentText: Reliably resolved current dictated span.
    ///   budget: Bound for anchor-based range resolution.
    /// Returns:
    ///   True only when the same unique word remains in its verified span.
    nonisolated static func retainsLearnedWord(
        _ word: String, learnedText: String, currentText: String, budget: Duration
    ) -> Bool {
        if learnedText == currentText { return true }
        guard let range = learnedText.range(of: word),
              learnedText.range(of: word, range: range.upperBound..<learnedText.endIndex) == nil else { return false }
        let resolved = InjectedTextResolver.resolve(
            baseline: learnedText, injectedRange: NSRange(range, in: learnedText),
            current: currentText, budget: budget
        )
        return resolved.confidence != .ambiguous && resolved.text == word
    }

    /// Undoes only this receipt and suppresses immediate relearning of the rejected pair.
    private func undoLearning(_ receipt: CorrectionLearningReceipt) {
        do {
            try learningStore.undo(receipt)
            if active?.context.sourceRecordID == receipt.candidate.sourceRecordID {
                dismissedCorrections.append(receipt.candidate)
            }
            correctionLedger?.clearReceipt(receipt)
            panelController?.showUndone()
        } catch {
            DebugFileLogger.log("correction learning undo failed: \(error.localizedDescription)")
            panelController?.showUndoFailure()
        }
    }

    private func recordExpressionSample(active: ActiveObservation, finalValue: String) {
        guard var styleValue = observedInjectedText(
            baselineValue: active.baselineVisibleValue,
            injectedRange: active.visibleInjectedRange,
            injectedText: active.visibleInjectedText,
            currentValue: finalValue
        ) else { return }
        for entry in correctionLedger?.entries ?? [] {
            if let range = styleValue.range(of: entry.candidate.correctedText) {
                styleValue.replaceSubrange(range, with: entry.candidate.wrongText)
            }
        }
        let observation = ExpressionObservation(
            sessionID: active.context.sourceRecordID,
            createdAt: Date(),
            appBundleIdentifier: active.context.bundleIdentifier,
            appCategory: active.options.appCategory,
            sourceText: active.context.sourceText,
            injectedText: active.visibleInjectedText,
            finalObservedText: styleValue,
            correctionCandidateRange: nil
        )
        let bundleIdentifier = active.context.bundleIdentifier
        Task {
            do {
                let settings = await IntelliSenseSettingsStore.shared.load()
                guard settings.privacyPolicyAvailable, settings.expressionLearningEnabled,
                      !settings.isBlacklisted(bundleIdentifier: bundleIdentifier)
                else { return }
                try await ExpressionProfileStore.shared.record(observation)
            } catch {
                DebugFileLogger.log(
                    "expression profile save failed bundle=\(bundleIdentifier) "
                        + "error=\(error.localizedDescription)"
                )
            }
        }
    }

    private func observedInjectedText(
        baselineValue: String,
        injectedRange: NSRange,
        injectedText: String,
        currentValue: String
    ) -> String? {
        let baseline = baselineValue as NSString
        guard injectedRange.location >= 0,
              NSMaxRange(injectedRange) <= baseline.length
        else { return nil }
        let prefix = baseline.substring(to: injectedRange.location)
        let suffix = baseline.substring(from: NSMaxRange(injectedRange))
        guard currentValue.hasPrefix(prefix), currentValue.hasSuffix(suffix) else {
            return currentValue == baselineValue ? injectedText : nil
        }
        let start = currentValue.index(currentValue.startIndex, offsetBy: prefix.count)
        let end = currentValue.index(currentValue.endIndex, offsetBy: -suffix.count)
        guard start <= end else { return nil }
        return String(currentValue[start..<end])
    }

    private func copyStringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    private struct ObservedContentSnapshot {
        let rawValue: String
        let visibleValue: String
        let isPlaceholder: Bool
        let selectedRange: NSRange?
    }

    private func copyObservedContentSnapshot(
        for observation: ActiveObservation
    ) -> ObservedContentSnapshot? {
        let element = observation.context.element
        guard let focused = FocusedInputResolver.resolve(),
              focused.application.processIdentifier == observation.context.processIdentifier,
              focused.application.bundleIdentifier == observation.context.bundleIdentifier,
              focused.element.map({ CFEqual($0, element) }) == true,
              let role = copyStringAttribute(kAXRoleAttribute as CFString, from: element) else { return nil }
        let subrole = copyStringAttribute(kAXSubroleAttribute as CFString, from: element) ?? ""
        guard ![role, subrole].contains(where: {
            $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
        }) else { return nil }
        let rawValue: String
        let selectedRange: NSRange?
        if observation.context.permitsAutomaticReplacement {
            guard let value = copyStringAttribute(kAXValueAttribute as CFString, from: element) else { return nil }
            rawValue = value
            selectedRange = copyRangeAttribute(kAXSelectedTextRangeAttribute as CFString, from: element)
        } else {
            guard let snapshot = CorrectionInputReader.read(element: element),
                  observation.context.observationReadSource.map({ $0 == snapshot.source }) != false else { return nil }
            rawValue = snapshot.value
            selectedRange = snapshot.selectedRange
        }
        guard FocusedInputResolver.isCurrent(focused) else { return nil }
        let contentValue = UserEditObservedValueSanitizer.contentValue(
            rawValue,
            placeholderCandidates: observation.context.placeholderCandidates.map(Optional.some) + [
                copyStringAttribute(kAXPlaceholderValueAttribute as CFString, from: element),
                copyStringAttribute(kAXDescriptionAttribute as CFString, from: element),
            ]
        )
        let isPlaceholder = contentValue.isEmpty && !rawValue.isEmpty
        return ObservedContentSnapshot(
            rawValue: rawValue,
            visibleValue: isPlaceholder
                ? ""
                : VisibleTextProjection.project(contentValue).text,
            isPlaceholder: isPlaceholder,
            selectedRange: selectedRange
        )
    }

    private func copyRangeAttribute(_ attribute: CFString, from element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }
}

typealias CorrectionLearningCoordinator = PostInjectionLearningCoordinator

private let correctionAXObserverCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let coordinator = Unmanaged<PostInjectionLearningCoordinator>
        .fromOpaque(refcon)
        .takeUnretainedValue()
    Task { @MainActor in
        switch notification as String {
        case kAXValueChangedNotification:
            coordinator.accessibilityValueDidChange(element: element)
        case kAXUIElementDestroyedNotification:
            coordinator.accessibilityElementWasDestroyed(element: element)
        default:
            break
        }
    }
}
