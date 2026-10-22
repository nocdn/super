import Foundation

/// Numbers the speaker said, for checking that a cleanup adds none. A small
/// model sometimes copies a version or value from the context over what was
/// said ("GPT six luna" with GPT-6.1-Luna on screen becomes "GPT-6.1-Luna");
/// a cleanup with a number the transcript never had is not pasted.
nonisolated enum DictateSuperCleanupNumbers {
    /// The first digit run in `cleaned` that `transcript` never said, as
    /// digits or as number words, or nil when every number is accounted for.
    static func addedNumber(transcript: String, cleaned: String) -> String? {
        let said = spokenValues(transcript)
        for run in digitRuns(cleaned) where !said.contains(run) && !said.contains(normalized(run)) {
            return run
        }
        return nil
    }

    /// Digit runs, with thousands separators removed ("2,000" is one run).
    static func digitRuns(_ text: String) -> [String] {
        let joined = text.replacingOccurrences(of: #"(?<=\d),(?=\d{3}\b)"#, with: "", options: .regularExpression)
        return matches(#"\d+"#, in: joined)
    }

    /// Every value the transcript's digits and number words can stand for:
    /// each well-formed number ("two hundred and five" → 205), up to three of
    /// them written together ("twenty twenty six" → 2026, "ten eighty" → 1080),
    /// and digit-by-digit spellings ("four oh four" → 404).
    static func spokenValues(_ transcript: String) -> Set<String> {
        var values = Set<String>()
        for run in digitRuns(transcript) {
            values.insert(run)
            values.insert(normalized(run))
        }
        let words = matches(#"[a-z]+"#, in: transcript.lowercased())
        for word in words {
            values.formUnion(fractions[word] ?? [])
        }
        for run in numberRuns(words) {
            values.formUnion(runValues(run))
        }
        return values
    }

    // MARK: - Number words

    private enum Kind { case unit, teen, tens, hundred, scale }

    private static let units = ["zero": 0, "oh": 0, "o": 0, "nought": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
                                "six": 6, "seven": 7, "eight": 8, "nine": 9,
                                "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7,
                                "eighth": 8, "ninth": 9, "once": 1, "twice": 2]
    private static let teens = ["ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
                                "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "dozen": 12,
                                "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
                                "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19]
    private static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
                               "eighty": 80, "ninety": 90, "twentieth": 20, "thirtieth": 30, "fortieth": 40,
                               "fiftieth": 50, "sixtieth": 60, "seventieth": 70, "eightieth": 80, "ninetieth": 90]
    private static let scales = ["thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000, "thousandth": 1_000]
    /// Spoken fractions and their usual written digits ("one and a half" → 1.5).
    private static let fractions: [String: Set<String>] = ["half": ["5", "50", "2"], "quarter": ["25", "4", "15", "45"],
                                                          "quarters": ["75", "4"]]

    private static func kind(_ word: String) -> (Kind, Int)? {
        if let value = units[word] { return (.unit, value) }
        if let value = teens[word] { return (.teen, value) }
        if let value = tens[word] { return (.tens, value) }
        if word == "hundred" || word == "hundredth" { return (.hundred, 100) }
        if let value = scales[word] { return (.scale, value) }
        return nil
    }

    /// Maximal runs of number words, at most 12 long, with "and" and a
    /// leading "a" ("a hundred") kept inside. "point" ends a run.
    private static func numberRuns(_ words: [String]) -> [[String]] {
        var runs: [[String]] = []
        var current: [String] = []
        for (index, word) in words.enumerated() {
            let next = index + 1 < words.count ? words[index + 1] : ""
            if kind(word) != nil
                || (word == "and" && !current.isEmpty)
                || (word == "a" && (next == "hundred" || scales[next] != nil)) {
                current.append(word)
                if current.count == 12 { runs.append(current); current = [] }
            } else if !current.isEmpty {
                runs.append(current)
                current = []
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs.map { run in Array(run.reversed().drop { $0 == "and" }.reversed()) }.filter { !$0.isEmpty }
    }

    /// The value of words forming one well-formed number, or nil.
    private static func cardinal(_ words: ArraySlice<String>) -> Int? {
        var total = 0, current = 0
        var last: Kind?
        for (offset, word) in words.enumerated() {
            if word == "and" {
                guard last == .hundred || last == .scale, offset + 1 < words.count else { return nil }
                continue
            }
            if word == "a" {
                guard offset == 0 else { return nil }
                current = 1
                last = .unit
                continue
            }
            guard let (kind, value) = kind(word) else { return nil }
            switch kind {
            case .unit:
                guard last == nil || last == .tens || last == .hundred || last == .scale else { return nil }
                if last == .tens, current % 10 != 0 { return nil }
                if value == 0, last != nil { return nil }
                current += value
            case .teen, .tens:
                guard last == nil || last == .hundred || last == .scale else { return nil }
                current += value
            case .hundred:
                guard last == nil || last == .unit || last == .teen || last == .tens, current < 100 else { return nil }
                current = max(current, 1) * 100
            case .scale:
                guard last != .scale else { return nil }
                total += max(current, 1) * value
                current = 0
            }
            last = kind
        }
        return last == nil ? nil : total + current
    }

    private static func runValues(_ run: [String]) -> Set<String> {
        var values = Set<String>()
        let words = run[...]
        let count = words.count
        // Every well-formed span's value.
        var spans: [[Int: String]] = Array(repeating: [:], count: count + 1)
        for start in 0..<count {
            for end in (start + 1)...count {
                if let value = cardinal(words[start..<end]) {
                    spans[start][end] = String(value)
                    values.insert(String(value))
                }
            }
        }
        // Up to three consecutive spans written together.
        for start in 0..<count {
            for (middle, first) in spans[start] {
                for (end, second) in spans[middle] {
                    values.insert(first + second)
                    for (_, third) in spans[end] { values.insert(first + second + third) }
                }
            }
        }
        // Digit by digit: "one two three" → 123.
        var digits = ""
        for word in run {
            if let (kind, value) = kind(word), kind == .unit {
                digits += String(value)
                values.insert(digits)
                values.insert(normalized(digits))
            } else {
                digits = ""
            }
        }
        return values
    }

    // MARK: - Helpers

    private static func normalized(_ run: String) -> String {
        let trimmed = run.drop { $0 == "0" }
        return trimmed.isEmpty ? "0" : String(trimmed)
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
}
