import AppKit
import FinderSync

/// Finder Sync extension that adds Super’s optional context-menu actions for files.
///
/// Uses `FIFinderSync` (`com.apple.FinderSync`) so items can appear on the Finder
/// contextual menu for selected files, including a dynamic dimensions title.
/// See Apple’s Finder Sync documentation for `menu(for:)` and `selectedItemURLs()`.
final class FinderSync: FIFinderSync {
    override init() {
        super.init()
        registerMonitoredDirectories()
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let menu = NSMenu(title: "")

        // Only attach items when the user Control-clicks selected files/folders.
        guard menuKind == .contextualMenuForItems else {
            return menu
        }

        let selectedURLs = FIFinderSyncController.default().selectedItemURLs() ?? []
        guard !selectedURLs.isEmpty else {
            return menu
        }

        // Re-read shared prefs every time so Settings toggles apply immediately.
        if ContextMenuPreferences.isAirDropEnabled() {
            let airDropItem = menu.addItem(
                withTitle: "AirDrop",
                action: #selector(airDropSelected(_:)),
                keyEquivalent: ""
            )
            airDropItem.target = self
            airDropItem.representedObject = selectedURLs
        }

        if ContextMenuPreferences.isTranscribeEnabled(),
           selectedURLs.allSatisfy(Self.hasSound) {
            let transcribeItem = menu.addItem(
                withTitle: "Transcribe",
                action: #selector(transcribeSelected(_:)),
                keyEquivalent: ""
            )
            transcribeItem.target = self
            transcribeItem.toolTip = "Transcribe with Dictate and copy the text"
            transcribeItem.representedObject = selectedURLs
        }

        if ContextMenuPreferences.isDimensionsEnabled(),
           selectedURLs.count == 1,
           let url = selectedURLs.first {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            if let dimensions = FileDimensions.displayString(for: url) {
                let dimensionsItem = menu.addItem(
                    withTitle: dimensions,
                    action: #selector(copyDimensions(_:)),
                    keyEquivalent: ""
                )
                dimensionsItem.target = self
                dimensionsItem.toolTip = "Copy \(dimensions) to the clipboard"
                dimensionsItem.representedObject = dimensions
            }
        }

        return menu
    }

    @objc private func airDropSelected(_ sender: Any?) {
        let urls: [URL]
        if let menuItem = sender as? NSMenuItem,
           let represented = menuItem.representedObject as? [URL] {
            urls = represented
        } else {
            urls = FIFinderSyncController.default().selectedItemURLs() ?? []
        }

        guard !urls.isEmpty else {
            NSSound.beep()
            return
        }

        // Hand off to Super (host) so AirDrop UI runs in a full app process.
        // Finder Sync extensions are a limited UI host for NSSharingService.
        ContextMenuPreferences.requestAirDrop(for: urls)
    }

    private static let audioExtensions: Set<String> = [
        "mp3", "wav", "wave", "m4a", "aac", "flac", "aiff", "aif",
        "caf", "ogg", "oga", "opus",
    ]

    /// Not .ts or .mts, which are more often TypeScript. Super reads the ones
    /// macOS can't (from WebM on) with FFmpeg.
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "qt", "3gp", "3g2", "mpg", "mpeg", "m2ts",
        "webm", "mkv", "avi", "wmv", "flv",
    ]

    private static func hasSound(_ url: URL) -> Bool {
        let pathExtension = url.pathExtension.lowercased()
        return audioExtensions.contains(pathExtension) || videoExtensions.contains(pathExtension)
    }

    @objc private func transcribeSelected(_ sender: Any?) {
        let urls = (sender as? NSMenuItem)?.representedObject as? [URL]
            ?? FIFinderSyncController.default().selectedItemURLs() ?? []
        guard !urls.isEmpty else {
            NSSound.beep()
            return
        }
        // Super transcribes with Dictate's provider, which lives in the app.
        ContextMenuPreferences.requestTranscription(for: urls)
    }

    @objc private func copyDimensions(_ sender: Any?) {
        let dimensions: String?
        if let menuItem = sender as? NSMenuItem {
            dimensions = menuItem.representedObject as? String ?? menuItem.title
        } else if let url = FIFinderSyncController.default().selectedItemURLs()?.first {
            dimensions = FileDimensions.displayString(for: url)
        } else {
            dimensions = nil
        }

        guard let dimensions, !dimensions.isEmpty else {
            NSSound.beep()
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(dimensions, forType: .string)
    }

    /// Finder Sync only attaches UI for registered directory trees. Register the
    /// root and common user folders so items appear for typical files.
    private func registerMonitoredDirectories() {
        var urls = Set<URL>()
        urls.insert(URL(fileURLWithPath: "/", isDirectory: true))

        if let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsRootFileSystemKey],
            options: [.skipHiddenVolumes]
        ) {
            urls.formUnion(volumes)
        }

        let home = ContextMenuPreferences.realHomeDirectory
        urls.insert(home)
        urls.insert(home.appendingPathComponent("Desktop", isDirectory: true))
        urls.insert(home.appendingPathComponent("Downloads", isDirectory: true))
        urls.insert(home.appendingPathComponent("Documents", isDirectory: true))
        urls.insert(home.appendingPathComponent("Pictures", isDirectory: true))
        urls.insert(home.appendingPathComponent("Movies", isDirectory: true))

        FIFinderSyncController.default().directoryURLs = urls
    }
}
