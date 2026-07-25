import Foundation

/// Helps keep Super’s Finder Sync extension enabled so context-menu items appear.
enum FinderSyncExtensionSupport {
    /// Asks `pluginkit` to enable the embedded Finder Sync extension.
    /// Safe to call on launch; failures are non-fatal (user may still enable in Settings).
    static func enableIfNeeded() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = [
            "-e", "use",
            "-i", ContextMenuPreferences.finderSyncBundleID,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            SuperLog.info(
                "Finder Sync enable attempted; bundleID=\(ContextMenuPreferences.finderSyncBundleID); status=\(process.terminationStatus)"
            )
        } catch {
            SuperLog.error("Finder Sync enable failed", error: error)
        }
    }
}
