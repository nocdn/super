//
//  FinderConversionRequest.swift
//  snap
//

import Foundation

/// Finder's Markup item: files to open in the capture viewer's editor.
nonisolated struct FinderMarkupRequest: Equatable, Sendable {
    let sourceURLs: [URL]

    static func parse(_ url: URL) -> FinderMarkupRequest? {
        guard url.scheme?.lowercased() == "snapsnap",
              url.host?.lowercased() == "markup",
              let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        var sourceURLs: [URL] = []
        for item in queryItems where item.name == "source" {
            guard let value = item.value, let sourceURL = URL(string: value), sourceURL.isFileURL else {
                return nil
            }
            let standardized = sourceURL.standardizedFileURL
            if !sourceURLs.contains(standardized) {
                sourceURLs.append(standardized)
            }
        }
        return sourceURLs.isEmpty ? nil : FinderMarkupRequest(sourceURLs: sourceURLs)
    }
}

/// Finder's AirDrop item: any files (or folders) to send.
nonisolated struct FinderAirDropRequest: Equatable, Sendable {
    let sourceURLs: [URL]

    static func parse(_ url: URL) -> FinderAirDropRequest? {
        guard url.scheme?.lowercased() == "snapsnap",
              url.host?.lowercased() == "airdrop",
              let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        var sourceURLs: [URL] = []
        for item in queryItems where item.name == "source" {
            guard let value = item.value, let sourceURL = URL(string: value), sourceURL.isFileURL else {
                return nil
            }
            let standardized = sourceURL.standardizedFileURL
            if !sourceURLs.contains(standardized) {
                sourceURLs.append(standardized)
            }
        }
        return sourceURLs.isEmpty ? nil : FinderAirDropRequest(sourceURLs: sourceURLs)
    }
}

nonisolated struct FinderConversionRequest: Equatable, Sendable {
    /// Sentinel target format that opens the custom conversion window instead
    /// of converting immediately.
    static let customFormatValue = "custom"

    let sourceURLs: [URL]
    let targetFormat: String

    static func parse(_ url: URL) -> FinderConversionRequest? {
        guard url.scheme?.lowercased() == "snapsnap",
              url.host?.lowercased() == "convert",
              let queryItems = URLComponents(
                  url: url,
                  resolvingAgainstBaseURL: false
              )?.queryItems else {
            return nil
        }

        let formatItems = queryItems.filter { $0.name == "format" }
        guard formatItems.count == 1,
              let format = formatItems[0].value?.lowercased(),
              !format.isEmpty else {
            return nil
        }

        let sourceItems = queryItems.filter { $0.name == "source" }
        guard !sourceItems.isEmpty else { return nil }

        var seenSources: Set<URL> = []
        var sourceURLs: [URL] = []
        for item in sourceItems {
            guard let value = item.value,
                  let sourceURL = URL(string: value),
                  sourceURL.isFileURL else {
                return nil
            }
            let standardizedSourceURL = sourceURL.standardizedFileURL
            if seenSources.insert(standardizedSourceURL).inserted {
                sourceURLs.append(standardizedSourceURL)
            }
        }

        guard !sourceURLs.isEmpty else { return nil }
        return FinderConversionRequest(
            sourceURLs: sourceURLs,
            targetFormat: format
        )
    }
}
