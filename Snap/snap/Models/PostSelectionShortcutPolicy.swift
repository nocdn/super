//
//  PostSelectionShortcutPolicy.swift
//  snap
//

import Foundation

nonisolated enum PostSelectionShortcutPolicy {
    static func enablesRecordShortcut(
        postSelectionShortcutsEnabled: Bool,
        isSelectionRecordingActive: Bool
    ) -> Bool {
        postSelectionShortcutsEnabled && !isSelectionRecordingActive
    }
}
