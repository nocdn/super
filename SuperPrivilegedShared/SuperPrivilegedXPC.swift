import Foundation

/// Identity and IPC contract for Super’s SMAppService LaunchDaemon.
public enum SuperPrivilegedXPC: Sendable {
    public static let machServiceName = "bartoszbak.org.Super.PrivilegedHelper"
    public static let plistName = "bartoszbak.org.Super.PrivilegedHelper.plist"
    public static let helperExecutableName = "SuperPrivilegedHelper"
    public static let helperBundleIdentifier = "bartoszbak.org.Super.PrivilegedHelper"
    public static let appBundleIdentifier = "bartoszbak.org.Super"
    public static let teamID = "7CAU3XFRLQ"
    public static let errorDomain = "bartoszbak.org.Super.PrivilegedHelper"

    public static var appCodeSigningRequirement: String {
        requirement(identifier: appBundleIdentifier)
    }

    public static var helperCodeSigningRequirement: String {
        requirement(identifier: helperBundleIdentifier)
    }

    public static func requirement(identifier: String) -> String {
        """
        anchor apple generic and identifier "\(identifier)" \
        and certificate leaf[subject.OU] = "\(teamID)"
        """
    }
}

@objc(SuperPrivilegedHelping)
public protocol SuperPrivilegedHelping {
    func setSleepDisabled(_ disabled: Bool, withReply reply: @escaping (NSError?) -> Void)
    func applyMaxFans(withReply reply: @escaping (NSError?) -> Void)
    func applyLowerFans(withReply reply: @escaping (NSError?) -> Void)
    func restoreFans(withReply reply: @escaping (NSError?) -> Void)
    func heartbeat(
        fanProfile: Int,
        holdSleepDisabled: Bool,
        withReply reply: @escaping (NSError?) -> Void
    )
    func artifactIdentifier(withReply reply: @escaping (String?, NSError?) -> Void)
}

public enum SuperPrivilegedXPCError {
    public static func make(_ message: String, code: Int = 1) -> NSError {
        NSError(
            domain: SuperPrivilegedXPC.errorDomain,
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    public static func wrap(_ error: Error) -> NSError {
        if let nsError = error as NSError?, nsError.domain == SuperPrivilegedXPC.errorDomain {
            return nsError
        }
        return make(error.localizedDescription)
    }
}
