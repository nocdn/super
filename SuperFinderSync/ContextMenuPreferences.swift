import Darwin
import Foundation

/// Mirror of host preference storage so the Finder Sync extension can read toggles
/// and queue AirDrop requests for the host app.
///
/// Must use `getpwuid` for the real home directory — sandboxed
/// `urls(for: .applicationSupportDirectory)` resolves inside the container.
nonisolated enum ContextMenuPreferences {
    static let airDropRequestNotification = "bartoszbak.org.Super.context-menu.airdrop-request"
    static let airDropPathsKey = "paths"
    static let transcribeRequestNotification = "bartoszbak.org.Super.context-menu.transcribe-request"

    static let airDropEnabled = "super.context-menu.airdrop"
    static let dimensionsEnabled = "super.context-menu.dimensions"
    static let transcribeEnabled = "super.context-menu.transcribe"

    private static let supportDirectoryName = "Super"
    private static let preferencesFileName = "context-menu-preferences.plist"
    private static let airDropRequestFileName = "pending-airdrop-request.plist"
    private static let transcribeRequestFileName = "pending-transcribe-request.plist"

    static var realHomeDirectory: URL {
        if let passwd = getpwuid(getuid()), let home = passwd.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: home), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static var supportDirectoryURL: URL {
        realHomeDirectory
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(supportDirectoryName, isDirectory: true)
    }

    static var preferencesFileURL: URL {
        supportDirectoryURL.appendingPathComponent(preferencesFileName)
    }

    static var airDropRequestFileURL: URL {
        supportDirectoryURL.appendingPathComponent(airDropRequestFileName)
    }

    static func isAirDropEnabled() -> Bool {
        boolValue(for: airDropEnabled)
    }

    static func isDimensionsEnabled() -> Bool {
        boolValue(for: dimensionsEnabled)
    }

    /// On unless turned off in Super's settings.
    static func isTranscribeEnabled() -> Bool {
        boolValue(for: transcribeEnabled, default: true)
    }

    static func requestAirDrop(for urls: [URL]) {
        writeRequest(for: urls, fileName: airDropRequestFileName, notification: airDropRequestNotification)
    }

    /// Asks Super to transcribe the audio files with Dictate's current
    /// provider and copy the transcript.
    static func requestTranscription(for urls: [URL]) {
        writeRequest(for: urls, fileName: transcribeRequestFileName, notification: transcribeRequestNotification)
    }

    private static func writeRequest(for urls: [URL], fileName: String, notification: String) {
        let paths = urls.map(\.path)
        guard !paths.isEmpty else { return }
        let requestFileURL = supportDirectoryURL.appendingPathComponent(fileName)

        let payload: [String: Any] = [airDropPathsKey: paths]
        do {
            try FileManager.default.createDirectory(
                at: supportDirectoryURL,
                withIntermediateDirectories: true
            )
            let data = try PropertyListSerialization.data(
                fromPropertyList: payload,
                format: .xml,
                options: 0
            )
            try data.write(to: requestFileURL, options: .atomic)
        } catch {
            NSLog("Super Finder Sync request write failed: \(error.localizedDescription)")
            return
        }

        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(notification),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private static func boolValue(for key: String, default defaultValue: Bool = false) -> Bool {
        guard let value = loadValues()[key] else {
            return defaultValue
        }
        if let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return false
    }

    private static func loadValues() -> [String: Any] {
        let url = preferencesFileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = object as? [String: Any]
        else {
            return [:]
        }
        return dictionary
    }
}
