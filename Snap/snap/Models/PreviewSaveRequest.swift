import Foundation

nonisolated struct PreviewSaveRequest: Equatable, Sendable {
    let fileName: String
    let pathExtension: String

    init(name: String, defaultExtension: String, supportedExtensions: Set<String>) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..",
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.contains("/"), !name.contains(":") else {
            throw ValidationError.invalidName
        }
        let extensionRange = Self.extensionRange(in: name)
        let suffix = extensionRange.map { (name as NSString).substring(with: $0) } ?? ""
        let fileExtension = suffix.isEmpty ? defaultExtension : suffix
        guard supportedExtensions.contains(fileExtension.lowercased()) else {
            throw ValidationError.invalidExtension
        }
        let stem = extensionRange.map {
            (name as NSString).substring(to: $0.location - 1)
        } ?? name
        guard !stem.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ValidationError.invalidName
        }
        fileName = stem + "." + fileExtension
        pathExtension = fileExtension.lowercased()
    }

    /// UTF-16 ranges also work for emoji and non-Latin names in NSTextView.
    static func extensionRange(in name: String) -> NSRange? {
        let value = name as NSString
        let dot = value.range(of: ".", options: .backwards)
        guard dot.location != NSNotFound else { return nil }
        return NSRange(location: dot.location + 1, length: value.length - dot.location - 1)
    }

    static func stemRange(in name: String) -> NSRange {
        NSRange(location: 0, length: extensionRange(in: name).map { $0.location - 1 }
            ?? (name as NSString).length)
    }

    func changesFormat(from sourceExtension: String) -> Bool {
        Self.canonicalExtension(sourceExtension) != Self.canonicalExtension(pathExtension)
    }

    private static func canonicalExtension(_ value: String) -> String {
        switch value.lowercased() {
        case "jpeg": return "jpg"
        case "tiff": return "tif"
        case "heif": return "heic"
        default: return value.lowercased()
        }
    }

    enum ValidationError: LocalizedError, Equatable {
        case invalidName
        case invalidExtension

        var errorDescription: String? {
            switch self {
            case .invalidName: return "Invalid file name"
            case .invalidExtension: return "Invalid file extension"
            }
        }
    }
}
