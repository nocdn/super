import Foundation
import Security

/// Validates XPC peers against Super’s Team ID and bundle ID.
///
/// Prefer `processIdentifier` over KVC `auditToken`. Swift does not import
/// `NSXPCConnection.auditToken`, and the KVC value is often a garbage struct
/// that makes `SecCodeCopyGuestWithAttributes` fail and reject our own helper.
public enum SuperPrivilegedCodeSigning {
    /// Returns a requirement for the expected bundled peer. Production builds
    /// require Super's Apple Team ID; local ad-hoc Debug builds pin the exact
    /// designated requirement instead.
    public static func peerRequirement(
        executableURL: URL,
        expectedIdentifier: String
    ) -> String? {
        guard let details = signingDetails(
            executableURL: executableURL,
            expectedIdentifier: expectedIdentifier
        ) else {
            return nil
        }

        if details.teamID == SuperPrivilegedXPC.teamID {
            return SuperPrivilegedXPC.requirement(identifier: expectedIdentifier)
        }

        #if DEBUG
        guard details.teamID == nil else {
            return nil
        }
        return details.designatedRequirement
        #else
        return nil
        #endif
    }

    /// Stable for certificate-signed builds and tied to the CDHash for ad-hoc
    /// builds, so a rebuilt helper can be detected and re-registered.
    public static func identity(
        executableURL: URL,
        expectedIdentifier: String
    ) -> String? {
        signingDetails(
            executableURL: executableURL,
            expectedIdentifier: expectedIdentifier
        )?.designatedRequirement
    }

    public static func teamIdentifier(
        executableURL: URL,
        expectedIdentifier: String
    ) -> String? {
        signingDetails(
            executableURL: executableURL,
            expectedIdentifier: expectedIdentifier
        )?.teamID
    }

    public static func isValidRequirement(_ requirementText: String) -> Bool {
        var requirement: SecRequirement?
        return SecRequirementCreateWithString(
            requirementText as CFString,
            [],
            &requirement
        ) == errSecSuccess && requirement != nil
    }

    public static func isTrustedApp(connection: NSXPCConnection) -> Bool {
        isAuthorized(connection: connection, expectedIdentifier: SuperPrivilegedXPC.appBundleIdentifier)
    }

    public static func isTrustedHelper(connection: NSXPCConnection) -> Bool {
        isAuthorized(connection: connection, expectedIdentifier: SuperPrivilegedXPC.helperBundleIdentifier)
    }

    public static func isAuthorized(
        connection: NSXPCConnection,
        expectedIdentifier: String
    ) -> Bool {
        isAuthorized(
            processIdentifier: connection.processIdentifier,
            expectedIdentifier: expectedIdentifier
        )
    }

    public static func isAuthorized(
        processIdentifier pid: pid_t,
        expectedIdentifier: String
    ) -> Bool {
        guard pid > 0 else {
            return false
        }
        return isAuthorized(
            guestAttributes: [kSecGuestAttributePid: pid],
            expectedIdentifier: expectedIdentifier
        )
    }

    private static func signingDetails(
        executableURL: URL,
        expectedIdentifier: String
    ) -> (teamID: String?, designatedRequirement: String)? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(executableURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode,
              SecStaticCodeCheckValidity(staticCode, [], nil) == errSecSuccess else {
            return nil
        }

        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
              let information = information as? [String: Any],
              information[kSecCodeInfoIdentifier as String] as? String == expectedIdentifier else {
            return nil
        }

        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement else {
            return nil
        }

        var requirementText: CFString?
        guard SecRequirementCopyString(requirement, [], &requirementText) == errSecSuccess,
              let designatedRequirement = requirementText as String? else {
            return nil
        }

        let teamID = information[kSecCodeInfoTeamIdentifier as String] as? String
        return (teamID?.isEmpty == false ? teamID : nil, designatedRequirement)
    }

    private static func isAuthorized(
        guestAttributes: [CFString: Any],
        expectedIdentifier: String
    ) -> Bool {
        var code: SecCode?
        let copyStatus = SecCodeCopyGuestWithAttributes(
            nil,
            guestAttributes as CFDictionary,
            [],
            &code
        )
        guard copyStatus == errSecSuccess, let code else {
            return false
        }

        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(
            SuperPrivilegedXPC.requirement(identifier: expectedIdentifier) as CFString,
            [],
            &requirement
        ) == errSecSuccess, let requirement else {
            return false
        }

        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
