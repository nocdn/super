import Darwin
import Foundation

/// Preference keys and shared on-disk store used by Super and the Finder Sync
/// extension. Uses Application Support (not App Groups) so ad-hoc local signing
/// does not require a provisioning profile.
///
/// Both processes must resolve the **real** user home (via `getpwuid`), because a
/// sandboxed Finder Sync extension’s `urls(for: .applicationSupportDirectory)`
/// points at its container, not `~/Library/Application Support`.
nonisolated enum ContextMenuPreferences {
    static let finderSyncBundleID = "bartoszbak.org.Super.FinderSync"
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

    /// Real home directory for the current user (not a sandbox container).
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

    static func writeAirDropEnabled(_ isEnabled: Bool) {
        var values = loadValues()
        values[airDropEnabled] = isEnabled
        saveValues(values)
    }

    static func writeDimensionsEnabled(_ isEnabled: Bool) {
        var values = loadValues()
        values[dimensionsEnabled] = isEnabled
        saveValues(values)
    }

    static func isAirDropEnabled() -> Bool {
        boolValue(for: airDropEnabled)
    }

    static func isDimensionsEnabled() -> Bool {
        boolValue(for: dimensionsEnabled)
    }

    static func writeTranscribeEnabled(_ isEnabled: Bool) {
        var values = loadValues()
        values[transcribeEnabled] = isEnabled
        saveValues(values)
    }

    /// On unless turned off in settings.
    static func isTranscribeEnabled() -> Bool {
        boolValue(for: transcribeEnabled, default: true)
    }

    /// Writes selected file paths for the host app to AirDrop, then posts a notification.
    static func requestAirDrop(for urls: [URL]) {
        let paths = urls.map(\.path)
        guard !paths.isEmpty else { return }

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
            try data.write(to: airDropRequestFileURL, options: .atomic)
        } catch {
            NSLog("Super AirDrop request write failed: \(error.localizedDescription)")
            return
        }

        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(airDropRequestNotification),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// Reads and clears a pending AirDrop request written by the Finder Sync extension.
    static func consumeAirDropRequestPaths() -> [String] {
        consumeRequestPaths(at: airDropRequestFileURL)
    }

    /// Reads and clears a pending Transcribe request from the Finder Sync extension.
    static func consumeTranscribeRequestPaths() -> [String] {
        consumeRequestPaths(at: supportDirectoryURL.appendingPathComponent(transcribeRequestFileName))
    }

    private static func consumeRequestPaths(at url: URL) -> [String] {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = object as? [String: Any]
        else {
            return []
        }

        try? FileManager.default.removeItem(at: url)

        if let paths = dictionary[airDropPathsKey] as? [String] {
            return paths
        }
        return []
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

    private static func saveValues(_ values: [String: Any]) {
        let url = preferencesFileURL
        do {
            try FileManager.default.createDirectory(
                at: supportDirectoryURL,
                withIntermediateDirectories: true
            )
            let data = try PropertyListSerialization.data(
                fromPropertyList: values,
                format: .xml,
                options: 0
            )
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("Super context-menu preferences write failed: \(error.localizedDescription)")
        }
    }
}
