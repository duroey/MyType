import Foundation
import Security

/// Verifies a relocated index helper only for retirement, never for reusing its old configuration.
enum AgentIndexProcessTrust {
    /// Validates the running PID against the installed helper's signed publisher requirement.
    ///
    /// Args:
    ///   pid: Same-user process whose kernel lifetime and private runtime record were checked.
    ///   installedHelper: Exact helper inside the currently installed application bundle.
    /// Returns:
    ///   True only for a valid signed process with the same identifier and designated requirement.
    ///   Ad-hoc or unverifiable code cannot authorize retirement across an executable-path change.
    nonisolated static func matchesInstalledPublisher(pid: Int32, installedHelper: URL) -> Bool {
        guard pid > 0 else { return false }
        let strictFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        let signingFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        var installed: SecStaticCode?
        guard SecStaticCodeCreateWithPath(installedHelper as CFURL, [], &installed) == errSecSuccess,
              let installed, SecStaticCodeCheckValidity(installed, strictFlags, nil) == errSecSuccess else {
            return false
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(installed, signingFlags, &information) == errSecSuccess,
              let values = information as? [String: Any],
              let identifier = values[kSecCodeInfoIdentifier as String] as? String, !identifier.isEmpty,
              let certificates = values[kSecCodeInfoCertificates as String] as? [Any], !certificates.isEmpty else {
            return false
        }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(installed, [], &requirement) == errSecSuccess,
              let requirement else { return false }

        // The dynamic check binds trust to the running process, not a replaceable file at its path.
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest, SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else { return false }
        var runningStaticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(guest, [], &runningStaticCode) == errSecSuccess,
              let runningStaticCode,
              SecStaticCodeCheckValidity(runningStaticCode, strictFlags, requirement) == errSecSuccess else {
            return false
        }
        var runningInformation: CFDictionary?
        guard SecCodeCopySigningInformation(runningStaticCode, signingFlags, &runningInformation) == errSecSuccess,
              let runningValues = runningInformation as? [String: Any],
              let runningIdentifier = runningValues[kSecCodeInfoIdentifier as String] as? String else { return false }
        return runningIdentifier == identifier
    }
}
