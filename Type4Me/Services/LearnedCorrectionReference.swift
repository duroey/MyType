import Foundation
import Darwin

/// A scoped vocabulary entry or a legacy spelling example. Word-only entries
/// intentionally have no source spelling and cannot generate replacement hints.
struct LearnedCorrectionReference: Codable, Equatable, Sendable {
    struct ContextualUse: Codable, Equatable, Sendable {
        let scopesHotword: Bool
        let observedInASR: Bool
    }

    let id: UUID
    let wrongText: String
    let correctedText: String
    let bundleIdentifier: String
    let createdAt: Date
    let contextualUse: ContextualUse?

    var isVocabularyOnly: Bool {
        wrongText.isEmpty && contextualUse?.scopesHotword == true
    }

    /// Creates an independently undoable dictionary entry.
    ///
    /// Args:
    ///   wrongText: The observed spelling before the user's correction.
    ///   correctedText: The exact proper name entered by the user.
    ///   bundleIdentifier: Application in which the correction was observed.
    ///   id: Stable ownership identity used by undo.
    ///   createdAt: Observation time for bounded, recent-first prompt selection.
    init(wrongText: String, correctedText: String, bundleIdentifier: String,
         id: UUID = UUID(), createdAt: Date = Date(), contextualUse: ContextualUse? = nil) {
        self.id = id
        self.wrongText = wrongText
        self.correctedText = correctedText
        self.bundleIdentifier = bundleIdentifier
        self.createdAt = createdAt
        self.contextualUse = contextualUse
    }
}

enum LearnedCorrectionReferenceStorage {
    enum StorageError: Error {
        case capacityExceeded
    }
    private static var fileURL: URL {
        AppDataLocation.profileDirectory.appendingPathComponent("learned-name-corrections.json")
    }

    /// Loads the reference table without treating a malformed file as an empty table.
    ///
    /// Returns:
    ///   Saved examples, or an empty list on a first run.
    /// Throws:
    ///   File access or decoding errors.
    static func load() throws -> [LearnedCorrectionReference] {
        try load(from: fileURL)
    }

    /// Reads one profile's reference file under the vocabulary mutation lock.
    ///
    /// Args:
    ///   url: Reference file, injectable for isolated storage tests.
    /// Returns:
    ///   Decoded references, or an empty table when the file does not exist.
    static func load(from url: URL,
                     configuration: ProperNounReferenceConfiguration = .production) throws -> [LearnedCorrectionReference] {
        try CorrectionVocabularyMutation.lock.withLock {
            guard configuration.isValid else { throw StorageError.capacityExceeded }
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return []
            }
            defer { try? handle.close() }
            let data = try handle.read(upToCount: configuration.maximumReferenceFileBytes + 1) ?? Data()
            guard data.count <= configuration.maximumReferenceFileBytes else { throw StorageError.capacityExceeded }
            let references = try JSONDecoder().decode([LearnedCorrectionReference].self, from: data)
            guard references.count <= configuration.maximumStoredReferences else { throw StorageError.capacityExceeded }
            return references
        }
    }

    /// Atomically saves the table independently from deterministic snippet mappings.
    ///
    /// Args:
    ///   references: Complete table owned by the current profile.
    /// Throws:
    ///   Encoding or filesystem errors.
    static func save(_ references: [LearnedCorrectionReference]) throws {
        try save(references, to: fileURL)
    }

    /// Writes an atomic private file; callers own read-modify-write serialization.
    ///
    /// Args:
    ///   references: Complete reference table.
    ///   url: Profile or isolated test destination.
    static func save(_ references: [LearnedCorrectionReference], to url: URL,
                     configuration: ProperNounReferenceConfiguration = .production) throws {
        try CorrectionVocabularyMutation.lock.withLock {
            guard configuration.isValid, references.count <= configuration.maximumStoredReferences else {
                throw StorageError.capacityExceeded
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(references)
            guard data.count <= configuration.maximumReferenceFileBytes else { throw StorageError.capacityExceeded }
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".name-corrections-\(UUID().uuidString).tmp")
            let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR))
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { Darwin.unlink(temporary.path) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard Darwin.rename(temporary.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }
}

/// Separates a confirmed name's ownership from other edits in the same observed passage.
struct ProperNounEditAnchor {
    let originalRange: NSRange
    let replacementText: String
    let termRange: NSRange

    /// Anchors an added name or one unique changed name without treating nearby repairs as vocabulary.
    ///
    /// Args:
    ///   original: Precisely located passage before editing.
    ///   edited: Reliable contents of the same passage after editing.
    ///   term: Complete proper name confirmed by the semantic analyzer.
    /// Returns:
    ///   A comparison checkpoint and a separate name range, or nil for unchanged or ambiguous names.
    static func resolve(original: String, edited: String, term: String) -> Self? {
        let configuration = SemanticCorrectionConfiguration.production
        guard !term.isEmpty, original != edited,
              term.count <= configuration.maximumTermLength,
              original.utf16.count <= configuration.maximumInputUTF16Length,
              edited.utf16.count <= configuration.maximumInputUTF16Length else { return nil }
        if let insertion = ProperNounInsertion.resolve(original: original, edited: edited, term: term),
           let range = Range(insertion.termRange, in: edited),
           SemanticCorrectionAnalyzer.hasLatinBoundaries(in: edited, range: range) {
            return Self(originalRange: insertion.originalRange,
                        replacementText: insertion.insertedText, termRange: insertion.termRange)
        }
        let names = termRanges(of: term, in: edited)
        // A broad diff may surround an unchanged name. Require independent evidence of a new spelling.
        guard names.count == 1, termRanges(of: term, in: original).isEmpty else { return nil }
        let old = Array(original), new = Array(edited)
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix,
              old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
        let location = String(old[..<prefix]).utf16.count
        let removed = String(old[prefix..<(old.count - suffix)])
        return Self(originalRange: NSRange(location: location, length: removed.utf16.count),
                    replacementText: String(new[prefix..<(new.count - suffix)]), termRange: names[0])
    }

    /// Finds exact complete names without accepting a substring inside a Latin identifier.
    ///
    /// Args:
    ///   term: Literal spelling, including the user's case.
    ///   text: Bounded passage in which to locate it.
    /// Returns:
    ///   UTF-16 ranges for complete occurrences, empty when none are present.
    static func termRanges(of term: String, in text: String) -> [NSRange] {
        guard !term.isEmpty else { return [] }
        var start = text.startIndex
        var ranges: [NSRange] = []
        while start < text.endIndex,
              let range = text.range(of: term, options: .literal, range: start..<text.endIndex) {
            if SemanticCorrectionAnalyzer.hasLatinBoundaries(in: text, range: range) {
                ranges.append(NSRange(range, in: text))
            }
            start = text.index(after: range.lowerBound)
        }
        return ranges
    }
}

/// Locates a newly typed name inside one small insertion, including its connecting text.
struct ProperNounInsertion {
    let originalRange: NSRange
    let insertedText: String
    let termRange: NSRange

    /// Verifies the added name overlaps actual added characters in the observed span.
    ///
    /// Args:
    ///   original: Precisely anchored text before editing.
    ///   edited: Stable text after editing.
    ///   term: Complete proper name proposed by the semantic analyzer.
    /// Returns:
    ///   The insertion and term anchors, or nil for a replacement, unrelated name, or ambiguity.
    static func resolve(original: String, edited: String, term: String) -> Self? {
        guard !term.isEmpty, let insertion = addedSpan(original: original, edited: edited) else { return nil }
        let addedRange = NSRange(location: insertion.range.location, length: insertion.text.utf16.count)
        var start = edited.startIndex
        var matches: [NSRange] = []
        while start < edited.endIndex,
              let range = edited.range(of: term, options: .literal, range: start..<edited.endIndex) {
            let candidate = NSRange(range, in: edited)
            if NSIntersectionRange(candidate, addedRange).length > 0 { matches.append(candidate) }
            start = edited.index(after: range.lowerBound)
        }
        guard matches.count == 1 else { return nil }
        return Self(originalRange: insertion.range, insertedText: insertion.text, termRange: matches[0])
    }

    /// Locates one contiguous addition without accepting deletions or replacements.
    ///
    /// Args:
    ///   original: Text before editing.
    ///   edited: Text after editing.
    /// Returns:
    ///   A zero-length original anchor and the exact inserted characters.
    static func addedSpan(original: String, edited: String) -> (range: NSRange, text: String)? {
        guard original != edited else { return nil }
        let old = Array(original), new = Array(edited)
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix,
              old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
        guard prefix + suffix == old.count, new.count > old.count else { return nil }
        let added = String(new[prefix..<(new.count - suffix)])
        let location = String(new[..<prefix]).utf16.count
        return (NSRange(location: location, length: 0), added)
    }
}
