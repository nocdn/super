import Foundation

@main
private enum AgentQuotaUsageClientTests {
    static func main() {
        codexWindowsByLength()
        codexSlotFallbackAndUntouchedWindow()
        claudeWindows()
        malformedResponses()
        print("Agent quota usage client tests passed")
    }

    private static func codexWindowsByLength() {
        // Some plans report the weekly cap as primary_window.
        let usage = codex("""
        {"rate_limit": {
          "primary_window": {"used_percent": 30, "reset_at": 1800000000, "limit_window_seconds": 604800},
          "secondary_window": {"used_percent": 72.4, "reset_at": 1700000000, "limit_window_seconds": 18000}
        }}
        """)
        expect(usage?.weekly?.remainingPercent, equals: 70, "codex weekly from primary")
        expect(usage?.fiveHour?.remainingPercent, equals: 28, "codex 5-hour from secondary")
        expect(usage?.fiveHour?.resetsAt, equals: Date(timeIntervalSince1970: 1_700_000_000), "codex reset")
    }

    private static func codexSlotFallbackAndUntouchedWindow() {
        let usage = codex("""
        {"rate_limit": {
          "primary_window": {"used_percent": 1, "reset_at": 1700000000},
          "secondary_window": {"used_percent": 120, "reset_at": 1800000000}
        }}
        """)
        expect(usage?.fiveHour?.remainingPercent, equals: 100, "codex reports 1% on untouched windows")
        expect(usage?.weekly?.remainingPercent, equals: 0, "codex clamps overuse")
    }

    private static func claudeWindows() {
        let usage = try? AgentQuotaUsageClient.parseClaudeUsage(Data("""
        {"five_hour": {"utilization": 41.6, "resets_at": "2026-10-13T14:05:00.512+00:00"},
         "seven_day": {"utilization": 12, "resets_at": "2026-10-17T09:00:00Z"},
         "seven_day_opus": null}
        """.utf8))
        expect(usage?.fiveHour?.remainingPercent, equals: 58, "claude 5-hour")
        expect(usage?.weekly?.remainingPercent, equals: 88, "claude weekly")
        expect(usage?.fiveHour?.resetsAt != nil, equals: true, "claude fractional reset date")
        expect(usage?.weekly?.resetsAt, equals: ISO8601DateFormatter().date(from: "2026-10-17T09:00:00Z"), "claude reset")

        let noReset = try? AgentQuotaUsageClient.parseClaudeUsage(Data("""
        {"five_hour": {"utilization": 0, "resets_at": null}, "seven_day": null}
        """.utf8))
        expect(noReset?.fiveHour?.remainingPercent, equals: 100, "claude window without reset")
        expect(noReset?.weekly == nil, equals: true, "claude missing weekly")
    }

    private static func malformedResponses() {
        expect(codex("{}") == nil, equals: true, "codex empty")
        expect(codex("{\"rate_limit\": {\"primary_window\": {\"used_percent\": true, \"reset_at\": 1}}}") == nil, equals: true, "codex bool percent")
        expect((try? AgentQuotaUsageClient.parseClaudeUsage(Data("[]".utf8))) == nil, equals: true, "claude array")
        expect((try? AgentQuotaUsageClient.parseClaudeUsage(Data("{\"five_hour\": {}}".utf8))) == nil, equals: true, "claude empty window")
    }

    private static func codex(_ json: String) -> AgentQuotaUsage? {
        try? AgentQuotaUsageClient.parseCodexUsage(Data(json.utf8))
    }

    private static func expect<T: Equatable>(_ actual: T, equals expected: T, _ label: String) {
        guard actual == expected else {
            fputs("FAIL \(label): expected \(expected), got \(actual)\n", stderr)
            exit(1)
        }
    }
}
