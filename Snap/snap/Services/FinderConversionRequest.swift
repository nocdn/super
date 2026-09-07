//
//  FinderConversionRequest.swift
//  snap
//

import Foundation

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
