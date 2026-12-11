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

    private var pendingRequests: [Request] = []
    private var worker: Task<Void, Never>?

    private init() {}

    func handle(_ urls: [URL]) {
        for requestURL in urls {
            guard let payload = FinderConversionRequest.parse(requestURL) else {
                continue
            }

            if payload.targetFormat == FinderConversionRequest.customFormatValue {
                guard payload.sourceURLs.allSatisfy({
                    let kind = FinderMediaConversionService.kind(for: $0)
                    return kind == .video || kind == .audio
                }) else {
                    continue
                }
                SnapLog.info(
                    .capture,
                    "Finder custom conversion requested: \(payload.sourceURLs.count) item(s)"
                )
                FinderCustomConversionWindowController.shared.present(
                    sourceURLs: payload.sourceURLs
                )
                continue
            }

            guard let request = Self.request(fromPayload: payload) else {
                continue
            }

            SnapLog.info(
                .capture,
                "Finder conversion requested: \(request.sourceURLs.count) item(s) → \(request.targetFormat.displayName)"
            )
            pendingRequests.append(request)
        }
        startWorkerIfNeeded()
    }

    /// Enqueues a conversion configured by the custom conversion window.
    func convert(
        sourceURLs: [URL],
        to targetFormat: FinderMediaConversionService.Format,
        options: FinderConversionOptions?
    ) {
        SnapLog.info(
            .capture,
            "Finder conversion requested: \(sourceURLs.count) item(s) → \(targetFormat.displayName)"
        )
        pendingRequests.append(
            Request(
                sourceURLs: sourceURLs,
                targetFormat: targetFormat,
                options: options
            )
        )
        startWorkerIfNeeded()
    }

    private static func request(
        fromPayload payload: FinderConversionRequest
    ) -> Request? {
        guard let targetFormat = FinderMediaConversionService.Format(
            rawValue: payload.targetFormat
        ),
            payload.sourceURLs.allSatisfy({
                FinderMediaConversionService.targetFormats(for: $0)
                    .contains(targetFormat)
            }) else {
            return nil
        }

        return Request(
            sourceURLs: payload.sourceURLs,
            targetFormat: targetFormat,
            options: nil
        )
    }

    private func startWorkerIfNeeded() {
        guard worker == nil, !pendingRequests.isEmpty else { return }
        worker = Task { [weak self] in
            await self?.processPendingRequests()
        }
    }

    private func processPendingRequests() async {
        while !Task.isCancelled, !pendingRequests.isEmpty {
            let request = pendingRequests.removeFirst()
            await process(request)
        }
        // Cancelled, another run may already have taken over.
        if !Task.isCancelled { worker = nil }
    }

    /// Stops the conversion under way, leaving nothing of it, and drops
    /// those still to do. Files already converted stay.
    private func cancel() {
        SnapLog.info(.capture, "Finder conversion cancelled; reason=pill cancel button")
        pendingRequests.removeAll()
        worker?.cancel()
        worker = nil
        FinderConversionProgressPresenter.shared.cancel()
    }

    private func process(_ request: Request) async {
        let total = request.sourceURLs.count
        var convertedURLs: [URL] = []
        var failures: [Failure] = []
        for (index, sourceURL) in request.sourceURLs.enumerated() {
            FinderConversionProgressPresenter.shared.show(index: index, total: total) { [weak self] in
                self?.cancel()
            }
            do {
                let outcome = try await FinderMediaConversionService.convertCopy(
                    sourceURL: sourceURL,
                    to: request.targetFormat,
                    options: request.options
                )
                convertedURLs.append(outcome.convertedURL)
                SnapLog.info(
                    .capture,
                    "Finder conversion completed: \(outcome.convertedURL.path)"
                )
            } catch {
                guard !Task.isCancelled else { return }
                failures.append(
                    Failure(
                        sourceURL: sourceURL,
                        description: error.localizedDescription
                    )
                )
                SnapLog.error(
                    .capture,
                    "Finder conversion failed for \(sourceURL.lastPathComponent): \(error.localizedDescription)"
                )
            }
            guard !Task.isCancelled else { return }
        }

        await FinderConversionProgressPresenter.shared.finish(total: total)
        if !failures.isEmpty {
            Self.presentFailures(failures, total: total)
        }
        if !convertedURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(convertedURLs)
        }
    }

    private static func presentFailures(_ failures: [Failure], total: Int) {
        let focusRestoration = ApplicationFocusRestoration.capture()
        defer { focusRestoration.restore() }
        SnapApplicationActivation.activateForTransientUI(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = failures.count == total
            ? "Couldn’t convert the selected items"
            : "Couldn’t convert \(failures.count) of \(total) items"
        let displayedFailures = failures.prefix(5).map {
            "\($0.sourceURL.lastPathComponent): \($0.description)"
        }
        let remainingCount = failures.count - displayedFailures.count
        alert.informativeText = displayedFailures.joined(separator: "\n")
            + (remainingCount > 0 ? "\n…and \(remainingCount) more." : "")
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private struct Request {
        let sourceURLs: [URL]
        let targetFormat: FinderMediaConversionService.Format
        var options: FinderConversionOptions?
    }

    private struct Failure {
        let sourceURL: URL
        let description: String
    }
}
