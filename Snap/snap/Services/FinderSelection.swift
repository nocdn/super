//
//  FinderSelection.swift
//  snap
//

import AppKit
import UniformTypeIdentifiers

/// What's selected in Finder, asked over Apple Events (macOS asks once
/// whether Snap may control Finder).
enum FinderSelection {
    static let bundleIdentifier = "com.apple.finder"

    static var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier
    }

    private static let script = NSAppleScript(source: """
        tell application "Finder"
            set paths to {}
            repeat with anItem in (get selection)
                try
                    set end of paths to POSIX path of (anItem as alias)
                end try
            end repeat
            return paths
        end tell
        """)

    /// The selected photos, videos and sound files, in Finder's order;
    /// empty when there are none (or Snap isn't allowed to ask).
    static func selectedMedia() -> [URL] {
        guard let script else { return [] }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            SnapLog.error(.capture, "Finder selection unavailable; error=\(code)")
            // Not allowed to control Finder: where to allow it.
            if code == -1743, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
            return []
        }
        guard result.numberOfItems > 0 else { return [] }
        return (1...result.numberOfItems).compactMap { index in
            guard let path = result.atIndex(index)?.stringValue else { return nil }
            let url = URL(fileURLWithPath: path)
            guard !url.hasDirectoryPath,
                  let type = UTType(filenameExtension: url.pathExtension),
                  type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .audio)
            else { return nil }
            return url
        }
    }
}
