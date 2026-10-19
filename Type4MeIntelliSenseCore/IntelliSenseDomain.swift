import Foundation

public enum ApplicationCategory: String, Codable, CaseIterable, Hashable, Sendable {
    case messaging
    case email
    case document
    case browser
    case development
    case terminal
    case other
}

public enum InputControlCategory: String, Codable, Sendable {
    case singleLine
    case multiLine
    case search
    case title
    case code
    case terminal
    case unknown
}

public enum ContextAvailability: String, Codable, Sendable {
    case none
    case appOnly
    case appAndControl
    case full
    case blacklisted
    case unavailable
    case sensitive
}

/// Machine-readable capture outcomes; these values contain no application text.
public enum ContextCaptureReason: String, Codable, Sendable {
    case captured
    case disabled
    case blacklisted
    case permissionDenied
    case targetUnavailable
    case targetChanged
    case protectedControl
    case unsupportedControl
    case selectionUnavailable
    case textUnavailable
    case sensitiveContent
    case timeout
    case busy
    case cancelled
    case invalidConfiguration
    case privacyPolicyUnavailable
}

public struct IntelliSenseContextSnapshot: Equatable, Codable, Sendable {
    public var bundleIdentifier: String?
    public var appName: String?
    public var appCategory: ApplicationCategory
    public var controlCategory: InputControlCategory
    public var contextBeforeCursor: String
    public var contextAfterCursor: String
    public var selectedText: String
    public var availability: ContextAvailability
    public var wasTruncated: Bool
    public var captureReason: ContextCaptureReason?

    public init(
        bundleIdentifier: String?,
        appName: String?,
        appCategory: ApplicationCategory,
        controlCategory: InputControlCategory,
        contextBeforeCursor: String,
        contextAfterCursor: String,
        availability: ContextAvailability,
        wasTruncated: Bool,
        selectedText: String = "",
        captureReason: ContextCaptureReason? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.appCategory = appCategory
        self.controlCategory = controlCategory
        self.contextBeforeCursor = contextBeforeCursor
        self.contextAfterCursor = contextAfterCursor
        self.selectedText = selectedText
        self.availability = availability
        self.wasTruncated = wasTruncated
        self.captureReason = captureReason
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier, appName, appCategory, controlCategory
        case contextBeforeCursor, contextAfterCursor, selectedText, availability, wasTruncated, captureReason
    }

    /// Reads older saved snapshots without treating newly added selection metadata as required.
    ///
    /// Args:
    ///   decoder: Decoder for a current or earlier snapshot representation.
    /// Throws:
    ///   A decoding error for malformed existing fields.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bundleIdentifier = try values.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        appName = try values.decodeIfPresent(String.self, forKey: .appName)
        appCategory = try values.decode(ApplicationCategory.self, forKey: .appCategory)
        controlCategory = try values.decode(InputControlCategory.self, forKey: .controlCategory)
        contextBeforeCursor = try values.decode(String.self, forKey: .contextBeforeCursor)
        contextAfterCursor = try values.decode(String.self, forKey: .contextAfterCursor)
        selectedText = try values.decodeIfPresent(String.self, forKey: .selectedText) ?? ""
        availability = try values.decode(ContextAvailability.self, forKey: .availability)
        wasTruncated = try values.decode(Bool.self, forKey: .wasTruncated)
        captureReason = try values.decodeIfPresent(ContextCaptureReason.self, forKey: .captureReason)
    }

    public static let unavailable = Self(
        bundleIdentifier: nil,
        appName: nil,
        appCategory: .other,
        controlCategory: .unknown,
        contextBeforeCursor: "",
        contextAfterCursor: "",
        availability: .unavailable,
        wasTruncated: false
    )
}

public enum AppContextClassifier {
    public static func classify(bundleIdentifier: String?, appName: String?) -> ApplicationCategory {
        let bundle = (bundleIdentifier ?? "").lowercased()
        let name = (appName ?? "").lowercased()
        let identity = bundle + " " + name

        if containsAny(identity, [
            "slack", "wechat", "weixin", "lark", "feishu", "discord",
            "telegram", "whatsapp", "messages", "mobilesms", "微信", "飞书",
        ]) {
            return .messaging
        }
        if containsAny(identity, ["mail", "outlook", "spark", "smartemail", "airmail", "mimestream"]) {
            return .email
        }
        if containsAny(identity, [
            "notion", "word", "pages", "notes", "drafts", "obsidian",
            "bear", "ulysses", "agiletortoise",
        ]) {
            return .document
        }
        if containsAny(identity, [
            "safari", "chrome", "chromium", "firefox", "arc", "edge",
            "company.thebrowser.dia", " dia",
        ]) {
            return .browser
        }
        if containsAny(identity, [
            "xcode", "vscode", "visual-studio-code", "jetbrains", "zed",
            "sublimetext", "nova", "textmate", "openai.codex", "codex",
        ]) {
            return .development
        }
        if containsAny(identity, ["terminal", "iterm", "ghostty", "wezterm", "alacritty", "kitty"]) {
            return .terminal
        }
        return .other
    }

    private static func containsAny(_ value: String, _ needles: [String]) -> Bool {
        needles.contains { value.contains($0) }
    }
}

public struct BlacklistedApp: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var bundleIdentifier: String
    public var displayName: String

    public var id: String { bundleIdentifier }

    public init(bundleIdentifier: String, displayName: String) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
    }
}

public struct IntelliSenseSettings: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion = currentSchemaVersion
    public var correctionDetectionEnabled = false
    public var expressionLearningEnabled = false
    public var blacklistedApps: [BlacklistedApp] = []
    /// Runtime failure state only; unavailable policy must never be persisted as an empty blacklist.
    public private(set) var privacyPolicyAvailable = true

    /// Creates learning preferences and the privacy policy for built-in input context.
    ///
    /// Args:
    ///   schemaVersion: Supported persisted schema, retained for compatibility checks.
    ///   correctionDetectionEnabled: Whether confirmed correction candidates may be observed.
    ///   expressionLearningEnabled: Whether abstract expression preferences may be learned.
    ///   blacklistedApps: Applications excluded from context and learning.
    public init(
        schemaVersion: Int = currentSchemaVersion,
        correctionDetectionEnabled: Bool = false,
        expressionLearningEnabled: Bool = false,
        blacklistedApps: [BlacklistedApp] = []
    ) {
        self.schemaVersion = schemaVersion
        self.correctionDetectionEnabled = correctionDetectionEnabled
        self.expressionLearningEnabled = expressionLearningEnabled
        self.blacklistedApps = blacklistedApps
        self.privacyPolicyAvailable = (1...Self.currentSchemaVersion).contains(schemaVersion)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, correctionDetectionEnabled, expressionLearningEnabled, blacklistedApps
    }

    /// Reads supported policy schemas while ignoring the retired application/context switches.
    ///
    /// Args:
    ///   decoder: Decoder for a supported persisted settings file.
    /// Throws:
    ///   A decoding error for unsupported schemas or incomplete privacy policy.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        guard (1...Self.currentSchemaVersion).contains(schemaVersion) else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: values,
                debugDescription: "Unsupported input-context privacy policy schema."
            )
        }
        correctionDetectionEnabled = try values.decode(Bool.self, forKey: .correctionDetectionEnabled)
        expressionLearningEnabled = try values.decode(Bool.self, forKey: .expressionLearningEnabled)
        blacklistedApps = try values.decode([BlacklistedApp].self, forKey: .blacklistedApps)
        privacyPolicyAvailable = true
    }

    /// Writes only durable learning and privacy preferences, never a failed runtime policy.
    ///
    /// Args:
    ///   encoder: Encoder for a supported settings file.
    /// Throws:
    ///   An encoding error when policy is unavailable or a field cannot be encoded.
    public func encode(to encoder: Encoder) throws {
        guard privacyPolicyAvailable, (1...Self.currentSchemaVersion).contains(schemaVersion) else {
            throw EncodingError.invalidValue(self, .init(
                codingPath: encoder.codingPath,
                debugDescription: "Unavailable input-context privacy policy cannot be persisted."
            ))
        }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(correctionDetectionEnabled, forKey: .correctionDetectionEnabled)
        try values.encode(expressionLearningEnabled, forKey: .expressionLearningEnabled)
        try values.encode(blacklistedApps, forKey: .blacklistedApps)
    }

    /// A failed settings read disables context without inventing the missing privacy policy.
    public static var unavailablePrivacyPolicy: Self {
        var settings = Self()
        settings.privacyPolicyAvailable = false
        return settings
    }

    /// Checks whether an application is explicitly excluded from context and learning.
    ///
    /// Args:
    ///   bundleIdentifier: Application identity captured for this request.
    /// Returns:
    ///   True when the available policy contains this application.
    public func isBlacklisted(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return blacklistedApps.contains {
            $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
        }
    }

    /// Normalizes supported settings without turning an unavailable policy into permission to read.
    ///
    /// Returns:
    ///   Current-schema settings, or the original policy marked unavailable.
    public func normalized() -> Self {
        var copy = self
        guard privacyPolicyAvailable, (1...Self.currentSchemaVersion).contains(schemaVersion) else {
            copy.privacyPolicyAvailable = false
            return copy
        }
        copy.schemaVersion = Self.currentSchemaVersion
        var seen = Set<String>()
        copy.blacklistedApps = blacklistedApps.compactMap { app in
            let bundleID = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundleID.isEmpty else { return nil }
            let key = bundleID.lowercased()
            guard seen.insert(key).inserted else { return nil }
            let displayName = app.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return BlacklistedApp(
                bundleIdentifier: bundleID,
                displayName: displayName.isEmpty ? bundleID : displayName
            )
        }
        return copy
    }
}

public struct EffectiveExpressionProfile: Equatable, Codable, Sendable {
    public var directives: [String]
    public var sourceScope: String?

    public init(directives: [String], sourceScope: String? = nil) {
        self.directives = directives
        self.sourceScope = sourceScope
    }
}

public struct IntelliSenseRequest: Equatable, Codable, Sendable {
    public var text: String
    public var context: IntelliSenseContextSnapshot
    public var settings: IntelliSenseSettings
    public var expressionProfile: EffectiveExpressionProfile?

    public init(
        text: String,
        context: IntelliSenseContextSnapshot,
        settings: IntelliSenseSettings,
        expressionProfile: EffectiveExpressionProfile? = nil
    ) {
        self.text = text
        self.context = context
        self.settings = settings
        self.expressionProfile = expressionProfile
    }
}

public struct IntelliSensePromptInput: Equatable, Sendable {
    public let context: IntelliSenseContextSnapshot
    public let settings: IntelliSenseSettings
    public let expressionProfile: EffectiveExpressionProfile?

    public init(
        context: IntelliSenseContextSnapshot,
        settings: IntelliSenseSettings,
        expressionProfile: EffectiveExpressionProfile?
    ) {
        self.context = context
        self.settings = settings
        self.expressionProfile = expressionProfile
    }
}
