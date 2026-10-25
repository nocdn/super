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
    /// What follows the last dot is an extension only if it looks like one
    /// (see looksLikeExtension), or is empty ("name."); "v2.0 notes" is
    /// all name.
    static func extensionRange(in name: String) -> NSRange? {
        let value = name as NSString
        let dot = value.range(of: ".", options: .backwards)
        guard dot.location != NSNotFound else { return nil }
        let range = NSRange(location: dot.location + 1, length: value.length - dot.location - 1)
        let suffix = value.substring(with: range)
        guard suffix.isEmpty || looksLikeExtension(suffix) else { return nil }
        return range
    }

    /// One to five letters and digits, at least one a letter (as a file
    /// name template's extension is spotted, see MediaFilenameTemplate):
    /// "png" and "mp4", not "0 notes" or "2".
    static func looksLikeExtension(_ value: String) -> Bool {
        (1...5).contains(value.count)
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            && value.contains { $0.isLetter }
    }

    static func stemRange(in name: String) -> NSRange {
        NSRange(location: 0, length: extensionRange(in: name).map { $0.location - 1 }
            ?? (name as NSString).length)
    }

    /// What a double-click (word selection) over `range` picks in a file
    /// name: the name or the extension it falls in, or all of it from the
    /// dot between them or a drag across both.
    static func wordSelectionRange(in name: String, around range: NSRange) -> NSRange {
        let length = (name as NSString).length
        guard length > 0 else { return range }
        let all = NSRange(location: 0, length: length)
        guard let extensionRange = extensionRange(in: name) else { return all }
        let dot = extensionRange.location - 1
        let start = min(range.location, length - 1)
        let end = max(start + 1, min(range.location + range.length, length))
        if start <= dot, end > dot { return all }
        return start < dot ? NSRange(location: 0, length: dot) : extensionRange
    }

    /// Where `name` (as typed) shows an extension that isn't one of
    /// `supportedExtensions`, to colour it; an empty one ("name.") isn't.
    static func unsupportedExtensionRange(in name: String, supportedExtensions: Set<String>) -> NSRange? {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = extensionRange(in: normalizedName), range.length > 0,
              !supportedExtensions.contains((normalizedName as NSString).substring(with: range).lowercased())
        else { return nil }
        return extensionRange(in: name)
    }

    func changesFormat(from sourceExtension: String) -> Bool {
        Self.changesFormat(from: sourceExtension, to: pathExtension)
    }

    /// Whether going from one extension to the other means converting,
    /// rather than another spelling of the same format (.jpg and .jpeg).
    static func changesFormat(from sourceExtension: String, to pathExtension: String) -> Bool {
        canonicalExtension(sourceExtension) != canonicalExtension(pathExtension)
    }

    private static func canonicalExtension(_ value: String) -> String {
        switch value.lowercased() {
        case "jpeg": return "jpg"
        case "tiff": return "tif"
        case "heif": return "heic"
        case "aiff": return "aif"
        case "wave": return "wav"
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
