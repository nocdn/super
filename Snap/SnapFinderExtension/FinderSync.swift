//
//  FinderSync.swift
//  SnapFinderExtension
//

import AppKit
import FinderSync
import OSLog

final class FinderSync: FIFinderSync {
    private static let logger = Logger(
        subsystem: "bartoszbak.org.snap.finder",
        category: "conversion"
    )
    private static let videoSourceExtensions: Set<String> = [
        "mp4", "mov", "m4v", "gif", "webm", "mkv", "avi",
    ]
    private static let audioSourceExtensions: Set<String> = [
        "mp3", "wav", "wave", "m4a", "aac", "flac", "aiff", "aif",
        "caf", "ogg", "oga", "opus", "wma",
    ]
    private static let videoTargets = ["mp4", "mov", "m4v", "gif", "webm"]
    private static let audioTargets = ["mp3", "wav", "m4a", "aac", "flac", "aiff"]

    override init() {
        super.init()
        // Finder applies this directory recursively, making the conversion
        // command available for supported media files anywhere the user browses.
        FIFinderSyncController.default().directoryURLs = [
            URL(fileURLWithPath: "/", isDirectory: true),
        ]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems,
              let selectedURLs = FIFinderSyncController.default().selectedItemURLs(),
              selectedURLs.count == 1,
              let sourceURL = selectedURLs.first,
              !sourceURL.hasDirectoryPath,
              let menuConfiguration = Self.menuConfiguration(for: sourceURL) else {
            return nil
        }

        let submenu = NSMenu(title: "Convert to")
        addFormatItems(menuConfiguration.primaryTargets, to: submenu)

        if menuConfiguration.includesAudioExtraction {
            let audioMenu = NSMenu(title: "audio")
            addFormatItems(Self.audioTargets, to: audioMenu)
            let audioItem = NSMenuItem(title: "audio", action: nil, keyEquivalent: "")
            audioItem.submenu = audioMenu
            submenu.addItem(audioItem)
        }

        let convertItem = NSMenuItem(title: "Convert to", action: nil, keyEquivalent: "")
        convertItem.submenu = submenu
        let menu = NSMenu(title: "")
        menu.addItem(convertItem)
        return menu
    }

    @objc private func convert(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? String,
              let sourceURL = FIFinderSyncController.default().selectedItemURLs()?.first,
              var components = URLComponents(string: "snapsnap://convert") else {
            return
        }

        components.queryItems = [
            URLQueryItem(name: "source", value: sourceURL.absoluteString),
            URLQueryItem(name: "format", value: target),
        ]
        guard let requestURL = components.url else { return }
        Self.logger.info(
            "Opening conversion request for \(sourceURL.lastPathComponent, privacy: .public) as \(target, privacy: .public)"
        )
        NSWorkspace.shared.open(
            requestURL,
            configuration: NSWorkspace.OpenConfiguration()
        ) { _, error in
            if let error {
                Self.logger.error(
                    "Could not open Snap Snap: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func addFormatItems(_ targets: [String], to menu: NSMenu) {
        for target in targets {
            let item = NSMenuItem(
                title: ".\(target)",
                action: #selector(convert(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = target
            menu.addItem(item)
        }
    }

    private static func menuConfiguration(
        for sourceURL: URL
    ) -> MenuConfiguration? {
        let sourceExtension = sourceURL.pathExtension.lowercased()
        if videoSourceExtensions.contains(sourceExtension) {
            return MenuConfiguration(
                primaryTargets: videoTargets.filter { $0 != sourceExtension },
                includesAudioExtraction: true
            )
        }
        if audioSourceExtensions.contains(sourceExtension) {
            return MenuConfiguration(
                primaryTargets: audioTargets.filter { $0 != sourceExtension },
                includesAudioExtraction: false
            )
        }
        return nil
    }

    private struct MenuConfiguration {
        let primaryTargets: [String]
        let includesAudioExtraction: Bool
    }
}
