import Foundation
import Security

/// Validates XPC peers against Super’s Team ID and bundle ID.
///
/// Prefer `processIdentifier` over KVC `auditToken`. Swift does not import
/// `NSXPCConnection.auditToken`, and the KVC value is often a garbage struct
/// that makes `SecCodeCopyGuestWithAttributes` fail and reject our own helper.
public enum SuperPrivilegedCodeSigning {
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
