import CoreGraphics
import Foundation
import Vision

/// Apple's Vision: for the scripts `ScreenTextReader` can't read, for Snap's
/// fast mode, and for when there's no GPU to use.
enum AppleTextReader {
    static func lines(in image: CGImage, isFast: Bool) throws -> [ScreenTextLine] {
        // Prefer auto language detection; if Vision returns nothing (common
        // on some macOS builds when detection is unsure), fall back to a
        // fixed English + preferred-locale set so UI text still copies.
        let lines = try lines(in: image, isFast: isFast, languages: nil)
        guard lines.isEmpty else { return lines }
        var languages = ["en-US"]
        for language in Locale.preferredLanguages.prefix(3).map({ $0.replacingOccurrences(of: "_", with: "-") })
        where !languages.contains(language) { languages.append(language) }
        return try self.lines(in: image, isFast: isFast, languages: languages)
    }

    private static func lines(in image: CGImage, isFast: Bool, languages: [String]?) throws -> [ScreenTextLine] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = isFast ? .fast : .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = languages == nil
        if let languages { request.recognitionLanguages = languages }
        // Allow small UI labels relative to tall selections.
        request.minimumTextHeight = 0.01
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])

        return (request.results ?? []).compactMap { observation in
            guard let best = observation.topCandidates(1).first else { return nil }
            // Vision's boxes are fractions of the picture, from the bottom left.
            let box = observation.boundingBox, width = CGFloat(image.width), height = CGFloat(image.height)
            return ScreenTextLine(text: best.string, confidence: best.confidence, bounds: CGRect(
                x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height
            ))
        }
    }
}
