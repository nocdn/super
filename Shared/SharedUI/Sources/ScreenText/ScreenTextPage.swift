import CoreGraphics
import Foundation

/// A line of text on the screen.
struct ScreenTextLine: Codable, Sendable, Equatable {
    var text: String
    /// How sure the model is of its letters on average, 0 to 1.
    var confidence: Float
    /// In the picture's pixels, from its top left corner.
    var bounds: CGRect
}

/// What `ScreenTextReader` made of a picture.
struct ScreenTextPage: Sendable {
    /// A line of text, or part of one.
    struct Part: Sendable {
        var line: ScreenTextLine
        /// Something is written there that it probably couldn't read.
        var isDoubtful: Bool
    }

    var parts: [Part]
    /// Every character it can read.
    var alphabet: Set<Character>

    /// Less sure than this, it's usually an icon or a pattern, not text.
    private static let leastConfidence: Float = 0.5

    private func isWorthKeeping(_ part: Part) -> Bool {
        guard part.line.confidence >= Self.leastConfidence, !part.line.text.isEmpty else { return false }
        // The odd comma from a line it couldn't read isn't worth having. Even
        // full-width characters are one to a square.
        let characters = part.line.text.count { !$0.isWhitespace }
        return !part.isDoubtful || CGFloat(characters) >= Self.length(part) / 2
    }

    /// How many times as long as it's tall.
    private static func length(_ part: Part) -> CGFloat {
        let (width, height) = (part.line.bounds.width, part.line.bounds.height)
        return max(width, height) / max(1, min(width, height))
    }

    private static func isIdeograph(_ character: Character) -> Bool {
        character.unicodeScalars.first!.properties.isIdeographic
    }

    /// What's worth keeping, without icons that look like a character: a menu
    /// is 三 and a plus is 十, if there's no other Chinese or Japanese around.
    private var readable: [ScreenTextLine] {
        let lines = parts.filter(isWorthKeeping).map(\.line)
        let isIcon = { (line: ScreenTextLine) in line.text.count == 1 && Self.isIdeograph(line.text.first!) }
        let others = lines.filter { !isIcon($0) }
        let isInTheseScripts = others.isEmpty || others.contains { $0.text.contains(where: Self.isIdeograph) }
        return isInTheseScripts ? lines : others
    }

    /// In reading order.
    var lines: [ScreenTextLine] { ScreenTextLayout.ordered(ScreenTextLayout.joined(readable)) }

    /// How much of the text it probably couldn't read, 0 to 1.
    var doubt: Double {
        let all = parts.reduce(0) { $0 + Self.length($1) }
        return all == 0 ? 0 : parts.filter(\.isDoubtful).reduce(0) { $0 + Self.length($1) } / all
    }

    /// Where that text is, with a margin.
    var doubtfulArea: CGRect {
        parts.filter(\.isDoubtful).reduce(CGRect.null) { area, part in
            let margin = min(part.line.bounds.width, part.line.bounds.height)
            return area.union(part.line.bounds.insetBy(dx: -margin, dy: -margin))
        }
    }

    /// The lines with those of `apple`, Vision's reading of the same area, in
    /// place of doubtful ones, if they have letters this alphabet lacks, such
    /// as Cyrillic. Everything else it has read better.
    func lines(correctedBy apple: [ScreenTextLine]) -> [ScreenTextLine] {
        func covers(_ one: ScreenTextLine, _ other: ScreenTextLine) -> Bool {
            let shared = one.bounds.intersection(other.bounds)
            return shared.width * shared.height > other.bounds.width * other.bounds.height / 2
        }
        let sure = parts.filter { !$0.isDoubtful }.map(\.line)
        let foreign = apple.filter { line in
            // Vision sees Cyrillic in Japanese now and then.
            line.confidence >= 0.4 && hasUnknownLetters(line.text) && !sure.contains { covers(line, $0) || covers($0, line) }
        }
        guard !foreign.isEmpty else { return lines }
        // All in another script, or nearly: that might read from right to left,
        // which Vision's order allows for.
        let letters = foreign.reduce(0) { $0 + $1.text.count }, all = apple.reduce(0) { $0 + $1.text.count }
        if letters * 2 > all, doubt > 0.5 { return apple }
        let kept = readable.filter { line in !foreign.contains { covers($0, line) } }
        return ScreenTextLayout.ordered(ScreenTextLayout.joined(kept + foreign))
    }

    private func hasUnknownLetters(_ text: String) -> Bool {
        text.contains { character in
            guard !alphabet.contains(character), let first = character.unicodeScalars.first else { return false }
            switch first.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter: return true
            default: return false
            }
        }
    }
}
