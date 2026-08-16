//
//  FinderConversionRequestHandler.swift
//  snap
//
//  Receives conversion requests from the bundled Finder Sync extension.
//

import AppKit
import Foundation

@MainActor
final class FinderConversionRequestHandler {
    static let shared = FinderConversionRequestHandler()

    private var activeConversions: [UUID: Task<Void, Never>] = [:]

    private init() {}

    func handle(_ urls: [URL]) {
        for requestURL in urls {
            guard let request = Self.request(from: requestURL) else {
                continue
            }

            SnapLog.info(
                .capture,
                "Finder conversion requested: \(request.sourceURL.lastPathComponent) → \(request.targetFormat.displayName)"
            )
            let id = UUID()
            let task = Task { [weak self] in
                defer { self?.activeConversions[id] = nil }
                do {
                    let outcome = try await FinderMediaConversionService.convertCopy(
                        sourceURL: request.sourceURL,
                        to: request.targetFormat
                    )
                    SnapLog.info(
                        .capture,
                        "Finder conversion completed: \(outcome.convertedURL.path)"
                    )
                    NSWorkspace.shared.activateFileViewerSelecting([
                        outcome.convertedURL,
                    ])
                } catch {
                    SnapLog.error(
                        .capture,
                        "Finder conversion failed: \(error.localizedDescription)"
                    )
                    Self.presentFailure(
                        sourceURL: request.sourceURL,
                        error: error
                    )
                }
            }
            activeConversions[id] = task
        }
    }

    private static func request(from url: URL) -> Request? {
        guard url.scheme?.lowercased() == "snapsnap",
              url.host?.lowercased() == "convert",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let sourceValue = components.queryItems?
                .first(where: { $0.name == "source" })?.value,
              let sourceURL = URL(string: sourceValue),
              sourceURL.isFileURL,
              let formatValue = components.queryItems?
                .first(where: { $0.name == "format" })?.value,
              let targetFormat = FinderMediaConversionService.Format(
                rawValue: formatValue.lowercased()
              ) else {
            return nil
        }

        return Request(
            sourceURL: sourceURL.standardizedFileURL,
            targetFormat: targetFormat
        )
    }

    private static func presentFailure(sourceURL: URL, error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn’t convert \(sourceURL.lastPathComponent)"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private struct Request {
        let sourceURL: URL
        let targetFormat: FinderMediaConversionService.Format
    }
}
