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
              let menuConfiguration = Self.menuConfiguration(for: selectedURLs) else {
            return nil
        }

        let menu = NSMenu(title: "")
        if let title = menuConfiguration.directActionTitle {
            addFormatItems(menuConfiguration.primaryTargets, to: menu)
            menu.items.first?.title = title
            return menu
        }

        let submenu = NSMenu(title: "Convert to")
        addFormatItems(menuConfiguration.primaryTargets, to: submenu)

        if menuConfiguration.includesAudioExtraction {
            let audioMenu = NSMenu(title: "audio")
            addFormatItems(menuConfiguration.audioTargets, to: audioMenu)
            let audioItem = NSMenuItem(title: "audio", action: nil, keyEquivalent: "")
            audioItem.submenu = audioMenu
            submenu.addItem(audioItem)
        }

        let customItem = NSMenuItem(
            title: "Custom…",
            action: #selector(convertCustom(_:)),
            keyEquivalent: ""
        )
        customItem.target = self
        submenu.addItem(customItem)

        let convertItem = NSMenuItem(title: "Convert to", action: nil, keyEquivalent: "")
        convertItem.submenu = submenu
        menu.addItem(convertItem)
        return menu
    }

    @objc private func convertCustom(_ sender: NSMenuItem) {
        guard let selectedURLs = FIFinderSyncController.default().selectedItemURLs(),
              let menuConfiguration = Self.menuConfiguration(for: selectedURLs),
              menuConfiguration.directActionTitle == nil else {
            return
        }
        openConversionRequest(
            selectedURLs: selectedURLs,
            format: FinderConversionMenuCatalog.customConversionFormat
        )
    }

    @objc private func convert(_ sender: NSMenuItem) {
        let targetIndex = sender.tag - 1
        guard FinderConversionMenuCatalog.conversionTargets.indices.contains(targetIndex) else {
            Self.logger.error("Conversion menu action had invalid tag: \(sender.tag)")
            return
        }
        let target = FinderConversionMenuCatalog.conversionTargets[targetIndex]
        guard let selectedURLs = FIFinderSyncController.default().selectedItemURLs(),
              let menuConfiguration = Self.menuConfiguration(for: selectedURLs),
              menuConfiguration.allTargets.contains(target) else {
            Self.logger.error("Conversion menu action could not resolve a compatible selection")
            return
        }
        openConversionRequest(selectedURLs: selectedURLs, format: target)
    }

    private func openConversionRequest(selectedURLs: [URL], format: String) {
        guard var components = URLComponents(string: "snapsnap://convert") else {
            return
        }

        components.queryItems = selectedURLs.map {
            URLQueryItem(name: "source", value: $0.absoluteString)
        } + [URLQueryItem(name: "format", value: format)]
        guard let requestURL = components.url else { return }
        Self.logger.info(
            "Opening conversion request for \(selectedURLs.count) item(s) as \(format, privacy: .public)"
        )
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.open(
            requestURL,
            configuration: configuration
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
            guard let targetIndex = FinderConversionMenuCatalog.conversionTargets
                .firstIndex(of: target) else {
                continue
            }
            let item = NSMenuItem(
                title: ".\(target)",
                action: #selector(convert(_:)),
                keyEquivalent: ""
            )
            item.target = self
            // Finder preserves tags when it copies extension-provided menu items.
            item.tag = targetIndex + 1
            menu.addItem(item)
        }
    }

    private static func menuConfiguration(for sourceURLs: [URL]) -> MenuConfiguration? {
        guard !sourceURLs.isEmpty,
              sourceURLs.allSatisfy({ !$0.hasDirectoryPath }) else { return nil }
        return FinderConversionMenuCatalog.configuration(
            forPathExtensions: sourceURLs.map(\.pathExtension)
        )
    }

    private typealias MenuConfiguration = FinderConversionMenuCatalog.Configuration
}
