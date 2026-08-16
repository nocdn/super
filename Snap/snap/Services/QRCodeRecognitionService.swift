//
//  QRCodeRecognitionService.swift
//  snap
//
//  On-device QR decoding via Apple Vision's barcode detector.
//
//  Why Vision (not ZXing / Core Image / commercial SDKs):
//  - Same stack as OCR — no extra dependency or sandbox surface
//  - Hardware-accelerated (GPU / Neural Engine), ~sub-100 ms on screenshots
//  - Apple’s production QR path for still images (WWDC21+)
//  - Screen selections are high-contrast and axis-aligned — Vision’s strong suit
//  - Commercial scanners win on adversarial multi-barcode sheets; overkill here
//

import CoreGraphics
import Foundation
import Vision

nonisolated enum QRCodeRecognitionService {
    /// Minimum Vision confidence required to prefer a QR payload over OCR text.
    private static let minimumPreferConfidence: Float = 0.8
    /// Cap base64 / binary clipboard dumps so a huge binary QR cannot flood the pasteboard.
    private static let maximumBinaryClipboardCharacters = 8_192

    /// A decoded QR suitable for the clipboard.
    struct DecodeResult: Sendable {
        /// Prefer over OCR only when this is true (decoded string + confidence).
        let prefersOverOCR: Bool
        let clipboardText: String
        let payloadCount: Int
    }

    /// Decodes QR payloads from a screen capture.
    /// - Returns `nil` when no usable QR is found.
    /// - `prefersOverOCR` is true only for high-confidence decoded string payloads.
    ///   Binary/base64 fallbacks are returned with `prefersOverOCR == false` so they
    ///   only win when OCR is empty (caller decides).
    static func recognize(in image: CGImage) async throws -> DecodeResult? {
        try await Task.detached(priority: .userInitiated) {
            try decode(in: image)
        }.value
    }

    private static func decode(in image: CGImage) throws -> DecodeResult? {
        let request = VNDetectBarcodesRequest()
        request.revision = VNDetectBarcodesRequest.currentRevision
        // Restrict to QR only — faster and avoids 1D false positives on UI chrome.
        request.symbologies = [.qr]

        let handler = VNImageRequestHandler(
            cgImage: image,
            orientation: .up,
            options: [:]
        )
        try handler.perform([request])

        let observations = (request.results ?? [])
            .filter { $0.symbology == .qr }
            // Top-to-bottom, then left-to-right in Vision’s normalized coords
            // (origin bottom-left).
            .sorted { lhs, rhs in
                let ly = lhs.boundingBox.midY
                let ry = rhs.boundingBox.midY
                if abs(ly - ry) > 0.02 {
                    return ly > ry
                }
                return lhs.boundingBox.midX < rhs.boundingBox.midX
            }

        struct Payload {
            let text: String
            let isDecodedString: Bool
            let confidence: Float
        }

        var seen = Set<String>()
        var payloads: [Payload] = []
        for observation in observations {
            let confidence = observation.confidence
            let payload: Payload?
            if let string = observation.payloadStringValue, !string.isEmpty {
                payload = Payload(
                    text: string,
                    isDecodedString: true,
                    confidence: confidence
                )
            } else if let data = observation.payloadData, !data.isEmpty {
                if let utf8 = String(data: data, encoding: .utf8), !utf8.isEmpty {
                    payload = Payload(
                        text: utf8,
                        isDecodedString: true,
                        confidence: confidence
                    )
                } else {
                    let encoded = data.base64EncodedString()
                    let clipped = encoded.count > maximumBinaryClipboardCharacters
                        ? String(encoded.prefix(maximumBinaryClipboardCharacters))
                        : encoded
                    payload = Payload(
                        text: clipped,
                        isDecodedString: false,
                        confidence: confidence
                    )
                }
            } else {
                payload = nil
            }
            guard let payload, seen.insert(payload.text).inserted else { continue }
            payloads.append(payload)
        }

        guard !payloads.isEmpty else {
            SnapLog.info(
                .capture,
                "QR: none in \(image.width)×\(image.height) "
                    + "(\(observations.count) observation(s))"
            )
            return nil
        }

        let clipboardText = payloads.map(\.text).joined(separator: "\n")
        let minConfidence = payloads.map(\.confidence).min() ?? 0
        let allDecoded = payloads.allSatisfy(\.isDecodedString)
        let prefersOverOCR = allDecoded && minConfidence >= minimumPreferConfidence

        SnapLog.info(
            .capture,
            "QR: \(payloads.count) payload(s), \(clipboardText.count) characters, "
                + "minConfidence=\(String(format: "%.2f", minConfidence)), "
                + "preferOverOCR=\(prefersOverOCR) from \(image.width)×\(image.height)"
        )

        return DecodeResult(
            prefersOverOCR: prefersOverOCR,
            clipboardText: clipboardText,
            payloadCount: payloads.count
        )
    }
}
