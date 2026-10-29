import Foundation

nonisolated enum QuickChatDateTimeTool {
    static let name = "get_date_time"
    static let description = "Get the current local date, full date, time with seconds, day of the week, time zone, UTC offset, UTC timestamp, and Unix timestamp from the user's computer. Takes no arguments."
    static let prompt = "Use get_date_time when the current date, time, or weekday matters. Read the clock rather than guessing. This local tool does not search the web."

    static var definition: [String: Any] {
        [
            "name": name,
            "description": description,
            "parameters": [
                "type": "object",
                "properties": [:] as [String: Any],
                "required": [] as [String],
                "additionalProperties": false,
            ],
        ]
    }

    static func result(at date: Date = Date(), timeZone: TimeZone = .current) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        func format(_ pattern: String) -> String {
            formatter.dateFormat = pattern
            return formatter.string(from: date)
        }
        let utc = ISO8601DateFormatter()
        utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let values: [String: Any] = [
            "date_time": format("yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"),
            "date": format("yyyy-MM-dd"),
            "full_date": format("EEEE, MMMM d, yyyy"),
            "time": format("HH:mm:ss"),
            "weekday": format("EEEE"),
            "time_zone": timeZone.identifier,
            "utc_offset": format("XXXXX"),
            "utc_date_time": utc.string(from: date),
            "unix_timestamp": date.timeIntervalSince1970,
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), as: UTF8.self)
    }

    // OpenCode runs this local implementation through Super's isolated plugin,
    // which registers it as the get_date_time tool.
    static let openCodeSource = #"""
    export default {
      name: "get_date_time",
      description: "Get the current local date, full date, time with seconds, weekday, time zone, UTC offset, UTC timestamp, and Unix timestamp from the user's computer. Takes no arguments.",
      input: { type: "object", properties: {}, additionalProperties: false },
      async execute(args) {
        if (Object.keys(args ?? {}).length) throw new Error("get_date_time takes no arguments.")
        const now = new Date()
        const pad = (value, length = 2) => String(value).padStart(length, "0")
        const date = `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}`
        const time = `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}`
        const minutes = -now.getTimezoneOffset()
        const offset = minutes === 0 ? "Z" : `${minutes < 0 ? "-" : "+"}${pad(Math.floor(Math.abs(minutes) / 60))}:${pad(Math.abs(minutes) % 60)}`
        return { content: JSON.stringify({
          date_time: `${date}T${time}.${pad(now.getMilliseconds(), 3)}${offset}`,
          date,
          full_date: new Intl.DateTimeFormat("en-US", { calendar: "gregory", weekday: "long", year: "numeric", month: "long", day: "numeric" }).format(now),
          time,
          weekday: new Intl.DateTimeFormat("en-US", { weekday: "long" }).format(now),
          time_zone: Intl.DateTimeFormat().resolvedOptions().timeZone,
          utc_offset: offset,
          utc_date_time: now.toISOString(),
          unix_timestamp: now.getTime() / 1000,
        }) }
      },
    }
    """#
}
