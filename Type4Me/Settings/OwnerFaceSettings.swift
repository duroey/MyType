import Foundation

/// Bounded starting policies for the local owner template and its live camera track.
enum OwnerFaceSettings {
    static let modelVersion = "edgeface-xs-gamma-06-v1"
    static let dimension = 512
    static let maximumFaces = 4
    static let recognitionInterval: TimeInterval = 0.20
    static let maximumResultAge: TimeInterval = 0.45
    static let identityLease: TimeInterval = 0.70
    static let maximumTrackingGap: TimeInterval = 0.25
    static let minimumTrackOverlap = 0.40
    static let minimumOverlapMargin = 0.12
    // Model-specific engineering defaults, not a measured real-world accuracy claim.
    static let minimumSimilarity: Float = 0.45
    static let minimumSimilarityMargin: Float = 0.10
    static let enrollmentSimilarity: Float = 0.45
    static let enrollmentSampleCount = 8
    static let enrollmentMinimumDuration: TimeInterval = 1.20
    static let enrollmentSampleInterval: TimeInterval = 0.18
    static let enrollmentMaximumGap: TimeInterval = 0.80
    static let maximumTemplateBytes = 128 * 1024
    static let keychainService = "com.mytype.owner-face.v1"
    static let keychainAccount = "enrolled-owner"
}

/// Saved-template state, independent of whether the camera currently sees the owner.
enum OwnerFaceProfileState: Equatable, Sendable {
    case notEnrolled
    case requiresReenrollment
    case enrolled
    case unavailable

    /// Describes persistent face memory in the selected product language.
    ///
    /// Args:
    ///   english: Whether English is currently selected.
    /// Returns:
    ///   A localized status without exposing the stored biometric features.
    func title(english: Bool) -> String {
        switch self {
        case .notEnrolled: return english ? "Your face has not been enrolled" : "尚未记住你的面部"
        case .requiresReenrollment: return english ? "Face model updated. Please calibrate again." : "面部识别已更新，请重新校准"
        case .enrolled: return english ? "Your face is remembered on this Mac" : "已在本机记住你的面部"
        case .unavailable: return english ? "Face memory is unavailable" : "面部记忆暂不可用"
        }
    }
}

extension Notification.Name {
    static let lookToSpeakForgetOwnerRequested = Notification.Name("MyTypeLookToSpeakForgetOwnerRequested")
    static let lookToSpeakOwnerStatusRequested = Notification.Name("MyTypeLookToSpeakOwnerStatusRequested")
}
