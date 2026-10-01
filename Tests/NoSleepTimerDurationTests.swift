import Foundation

@main
private enum NoSleepTimerDurationTests {
    static func main() {
        typedDurations()
        clockTimes()
        labels()
        print("No sleep timer duration tests passed")
    }

    private static func parse(_ text: String) -> NoSleepTimerDuration? {
        NoSleepTimerDurationParser.parse(text, now: now, calendar: calendar)
    }

    private static func typedDurations() {
        let cases: [(String, NoSleepTimerDuration?)] = [
            ("2h 40m", .minutes(160)), ("2h40", .minutes(160)), ("2h40m", .minutes(160)),
            ("1.5hours", .minutes(90)), ("1.5 h", .minutes(90)), ("30 mins", .minutes(30)),
            ("45", .minutes(45)), ("1:30", .minutes(90)), ("an hour and a half", .minutes(90)),
            ("1 and a half hours", .minutes(90)), ("half an hour", .minutes(30)), ("a quarter hour", .minutes(15)),
            ("for 2 days", .minutes(2_880)), ("1 day 6", .minutes(1_800)), ("two hours", .minutes(120)),
            ("90s", .minutes(2)), ("forever", .indefinite), ("∞", .indefinite), ("off", .minutes(0)),
            ("banana", nil), ("", nil), ("2h 40m 10", nil), ("9 days", nil), ("hours", .minutes(60)),
        ]
        for (text, expected) in cases {
            expect(parse(text), equals: expected, text)
        }
    }

    /// From 14:10 on a fixed day.
    private static func clockTimes() {
        expect(parse("until 5pm"), equals: .minutes(170), "until 5pm")
        expect(parse("5:30pm"), equals: .minutes(200), "5:30pm")
        expect(parse("till 17:30"), equals: .minutes(200), "till 17:30")
        expect(parse("until 3"), equals: .minutes(50), "until 3 (the sooner 3)")
        expect(parse("until 9am"), equals: .minutes(1_130), "until 9am (tomorrow)")
        expect(parse("until midnight"), equals: .minutes(590), "until midnight")
    }

    private static func labels() {
        expect(NoSleepTimerDuration.minutes(160).shortLabel, equals: "2h 40m", "label")
        expect(NoSleepTimerDuration.minutes(45).shortLabel, equals: "45m", "label")
        expect(NoSleepTimerDuration.minutes(1_500).shortLabel, equals: "1d 1h", "label")
        expect(NoSleepTimerDuration.minutes(61).spokenLabel, equals: "1 hour 1 minute", "spoken")
        expect(NoSleepTimerDuration(storedValue: NoSleepTimerDuration.indefinite.storedValue), equals: .indefinite, "stored")
    }

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        return calendar
    }

    private static var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 14, minute: 10))!
    }

    private static func expect<T: Equatable>(_ actual: T, equals expected: T, _ what: String, line: UInt = #line) {
        guard actual == expected else {
            fatalError("\(what): expected \(expected), got \(actual)", line: line)
        }
    }
}
