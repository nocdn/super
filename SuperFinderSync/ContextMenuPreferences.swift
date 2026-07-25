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

    static let airDropEnabled = "super.context-menu.airdrop"
    static let dimensionsEnabled = "super.context-menu.dimensions"

    private static let supportDirectoryName = "Super"
    private static let preferencesFileName = "context-menu-preferences.plist"
    private static let airDropRequestFileName = "pending-airdrop-request.plist"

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
            NSLog("Super Finder Sync AirDrop request write failed: \(error.localizedDescription)")
            return
        }

        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(airDropRequestNotification),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private static func boolValue(for key: String) -> Bool {
        guard let value = loadValues()[key] else {
            return false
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
