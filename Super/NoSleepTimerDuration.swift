import Foundation

/// How long a timed No Sleep session should last.
nonisolated enum NoSleepTimerDuration: Equatable, Sendable {
    case minutes(Int)
    case indefinite

    /// The longest timer that can be typed in.
    static let maximumMinutes = 7 * 24 * 60
    static let defaultDuration = NoSleepTimerDuration.minutes(60)

    /// Compact label for buttons and confirmations, e.g. `1h 30m`.
    var shortLabel: String {
        switch self {
        case .indefinite:
            return "∞"
        case .minutes(let minutes):
            let days = minutes / 1_440
            let hours = minutes % 1_440 / 60
            let remainder = minutes % 60
            var parts: [String] = []
            if days > 0 { parts.append("\(days)d") }
            if hours > 0 { parts.append("\(hours)h") }
            if remainder > 0 || parts.isEmpty { parts.append("\(remainder)m") }
            return parts.joined(separator: " ")
        }
    }

    /// Spelled out, for saying what was understood, e.g. `1 hour 30 minutes`.
    var spokenLabel: String {
        switch self {
        case .indefinite:
            return "Until turned off"
        case .minutes(let minutes):
            let days = minutes / 1_440
            let hours = minutes % 1_440 / 60
            let remainder = minutes % 60
            func unit(_ count: Int, _ name: String) -> String { "\(count) \(name)\(count == 1 ? "" : "s")" }
            var parts: [String] = []
            if days > 0 { parts.append(unit(days, "day")) }
            if hours > 0 { parts.append(unit(hours, "hour")) }
            if remainder > 0 || parts.isEmpty { parts.append(unit(remainder, "minute")) }
            return parts.joined(separator: " ")
        }
    }

    var timeInterval: TimeInterval? {
        switch self {
        case .indefinite: return nil
        case .minutes(let minutes): return TimeInterval(minutes * 60)
        }
    }

    /// Stored form for remembering the last picked duration; `-1` is indefinite.
    var storedValue: Int {
        switch self {
        case .indefinite: return -1
        case .minutes(let minutes): return minutes
        }
    }

    init(storedValue: Int) {
        self = storedValue < 0 ? .indefinite : .minutes(storedValue)
    }
}

/// Reads a typed duration: "2h 40m", "2h40", "1.5hours", "30 mins",
/// "90" (minutes), "1:30", "an hour and a half", "half an hour", "2 days",
/// "until 5pm", "till 17:30", "forever" or "∞". "off" or "0" mean no
/// timer. Anything else is `nil`. Times are rounded up to whole minutes.
nonisolated enum NoSleepTimerDurationParser {
    static func parse(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> NoSleepTimerDuration? {
        let text = text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        guard !text.isEmpty else { return nil }
        if ["∞", "inf", "infinite", "infinity", "forever", "indefinite", "indefinitely", "always", "unlimited", "no limit"].contains(text) {
            return .indefinite
        }
        if ["off", "stop", "none", "never", "0", "0m", "0h"].contains(text) {
            return .minutes(0)
        }
        var tokens = tokenize(text)
        while let first = tokens.first, ["for", "about", "around", "roughly", "like", "in"].contains(first) {
            tokens.removeFirst()
        }
        guard !tokens.isEmpty else { return nil }
        if let minutes = untilClockTime(tokens, now: now, calendar: calendar) {
            return valid(minutes)
        }
        if tokens.count == 1, let minutes = hoursAndMinutes(tokens[0]) {
            return valid(minutes)
        }
        return amount(tokens).flatMap(valid)
    }

    private static func valid(_ minutes: Double) -> NoSleepTimerDuration? {
        guard minutes.isFinite, minutes > 0 else { return nil }
        // Up to the next whole minute, ignoring float dust ("1.5 hours" is 90).
        let rounded = Int((minutes - 0.000_1).rounded(.up))
        guard rounded <= NoSleepTimerDuration.maximumMinutes else { return nil }
        return .minutes(max(1, rounded))
    }

    /// Words and numbers split apart: "2h40m" is "2 h 40 m", "1.5hours" is
    /// "1.5 hours"; "5:30pm" and "1:30" stay whole.
    private static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var currentIsNumber = false
        for character in text {
            let isNumber = character.isNumber || ((character == "." || character == ":") && currentIsNumber && !current.isEmpty)
            if character.isWhitespace || character == "," || character == "&" || character == "+" {
                if !current.isEmpty { tokens.append(current) }
                current = ""
                continue
            }
            if !current.isEmpty, isNumber != currentIsNumber {
                // "5pm" and "5:30am" keep their am/pm as part of the time.
                tokens.append(current)
                current = ""
            }
            current.append(character)
            currentIsNumber = isNumber
        }
        if !current.isEmpty { tokens.append(current) }
        // Rejoin a clock time with its am/pm: ["5", "pm"] → ["5pm"].
        var joined: [String] = []
        for token in tokens {
            if ["am", "pm", "a.m", "p.m"].contains(token), let last = joined.last, last.first?.isNumber == true {
                joined[joined.count - 1] = last + token.replacingOccurrences(of: ".", with: "")
            } else {
                joined.append(token)
            }
        }
        return joined
    }

    /// "1:30" as one hour thirty minutes.
    private static func hoursAndMinutes(_ token: String) -> Double? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let hours = Int(parts[0]), let minutes = Int(parts[1]), minutes < 60 else { return nil }
        return Double(hours * 60 + minutes)
    }

    private static let units: [String: Double] = [
        "d": 1_440, "day": 1_440, "days": 1_440,
        "h": 60, "hr": 60, "hrs": 60, "hour": 60, "hours": 60,
        "m": 1, "min": 1, "mins": 1, "minute": 1, "minutes": 1,
        "s": 1.0 / 60, "sec": 1.0 / 60, "secs": 1.0 / 60, "second": 1.0 / 60, "seconds": 1.0 / 60,
    ]

    private static let numberWords: [String: Double] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "fifteen": 15, "twenty": 20,
        "thirty": 30, "forty": 40, "fortyfive": 45, "fifty": 50, "couple": 2, "few": 3,
    ]

    /// Amounts of units added up. A number after the last unit counts in
    /// the next unit down ("2h 40", "1 day 6"); a bare number is minutes.
    private static func amount(_ tokens: [String]) -> Double? {
        var total = 0.0
        var pending: Double?
        var pendingIsArticle = false
        var lastUnit: Double?
        var sawAnything = false
        for (index, token) in tokens.enumerated() {
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            if let unit = units[token] {
                total += (pending ?? 1) * unit
                lastUnit = unit
                pending = nil
                pendingIsArticle = false
                sawAnything = true
                continue
            }
            if let number = Double(token) ?? numberWords[token] {
                guard pending == nil || pendingIsArticle else { return nil }
                pending = number
                pendingIsArticle = false
                continue
            }
            switch token {
            case "a", "an":
                if pending == nil {
                    pending = 1
                    pendingIsArticle = true
                }
            case "half":
                let nextIsUnit = next.map { units[$0] != nil || $0 == "a" || $0 == "an" } ?? false
                if let number = pending, !pendingIsArticle {
                    pending = number + 0.5
                } else if nextIsUnit {
                    pending = 0.5
                    pendingIsArticle = false
                } else if let lastUnit {
                    // "an hour and a half"
                    total += 0.5 * lastUnit
                    pending = nil
                    pendingIsArticle = false
                    sawAnything = true
                } else {
                    return nil
                }
            case "quarter":
                pending = (pending.flatMap { pendingIsArticle ? nil : $0 } ?? 0) + 0.25
                pendingIsArticle = false
            case "and", "of":
                continue
            default:
                return nil
            }
        }
        if let pending, !pendingIsArticle {
            switch lastUnit {
            case 1_440?: total += pending * 60
            case 60?: total += pending
            case nil: total += pending
            default: return nil
            }
            sawAnything = true
        }
        return sawAnything ? total : nil
    }

    /// "until 5pm", "till 17:30", "5:30pm", "to noon": minutes from `now`
    /// to the next time the clock shows that.
    private static func untilClockTime(_ tokens: [String], now: Date, calendar: Calendar) -> Double? {
        var tokens = tokens
        let saysUntil = ["until", "till", "til", "to", "at"].contains(tokens.first ?? "")
        if saysUntil { tokens.removeFirst() }
        guard tokens.count == 1, let time = tokens.first else { return nil }
        var hour: Int
        var minute = 0
        var meridiem: String?
        switch time {
        case "noon", "midday": hour = 12; meridiem = "pm"
        case "midnight": hour = 0; meridiem = "am"
        default:
            var clock = time
            if clock.hasSuffix("am") || clock.hasSuffix("pm") {
                meridiem = String(clock.suffix(2))
                clock.removeLast(2)
            }
            // Without "until" or am/pm, "1:30" is a duration, not a time.
            guard saysUntil || meridiem != nil else { return nil }
            let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), let h = Int(parts[0]) else { return nil }
            hour = h
            if parts.count == 2 {
                guard let m = Int(parts[1]), (0..<60).contains(m) else { return nil }
                minute = m
            }
        }
        if let meridiem {
            guard (1...12).contains(hour) || (hour == 0 && meridiem == "am") else { return nil }
            hour = hour % 12 + (meridiem == "pm" ? 12 : 0)
        }
        guard (0..<24).contains(hour) else { return nil }
        // Without am/pm a 12-hour time could be either; the sooner one.
        let hours = meridiem == nil && hour <= 12 && hour > 0 ? [hour % 12, hour % 12 + 12] : [hour]
        let next = hours.compactMap { hour in
            calendar.nextDate(
                after: now,
                matching: DateComponents(hour: hour, minute: minute, second: 0),
                matchingPolicy: .nextTime
            )
        }.min()
        guard let next else { return nil }
        return next.timeIntervalSince(now) / 60
    }
}
