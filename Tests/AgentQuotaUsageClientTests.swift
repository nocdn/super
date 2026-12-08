import Foundation

@main
private enum AgentQuotaUsageClientTests {
    static func main() {
        codexWindowsByLength()
        codexSlotFallbackAndUntouchedWindow()
        claudeWindows()
        antigravityGeminiOnlyAndRounding()
        antigravityEpochZeroAndClamping()
        antigravityErrorClassification()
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

    private static func antigravityGeminiOnlyAndRounding() {
        let usage = antigravity("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.2, "reset_time": "2026-12-15T10:31:14Z"},
                    {"id": "3p-5h", "window": "5h", "remaining_fraction": 0.1, "reset_time": "2026-12-08T15:31:14Z"}
                  ]
                },
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.985858678817749, "reset_time": "2026-12-15T10:31:14Z"},
                    {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.9734346866607666, "reset_time": "2026-12-08T15:31:14Z"}
                  ]
                }
              ]
            }
          }
        }
        """)
        expect(usage?.weekly?.remainingPercent, equals: 99, "antigravity gemini weekly")
        expect(usage?.fiveHour?.remainingPercent, equals: 97, "antigravity gemini 5-hour")
        expect(usage?.weekly?.resetsAt, equals: ISO8601DateFormatter().date(from: "2026-12-15T10:31:14Z"), "antigravity weekly reset")
        expect(usage?.fiveHour?.resetsAt, equals: ISO8601DateFormatter().date(from: "2026-12-08T15:31:14Z"), "antigravity 5-hour reset")
    }

    private static func antigravityEpochZeroAndClamping() {
        let usage = antigravity("""
        {
          "status": "SUCCESS",
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"name": "Weekly Limit Remaining", "remaining_fraction": 1.2, "reset_time": "1970-01-01T00:00:00Z"},
                    {"name": "Five Hour Limit Remaining", "remaining_fraction": -0.25, "reset_time": "2026-12-08T15:31:14.500Z"}
                  ]
                }
              ]
            }
          }
        }
        """)
        expect(usage?.weekly?.remainingPercent, equals: 100, "antigravity clamps above 1")
        expect(usage?.weekly?.resetsAt == nil, equals: true, "antigravity ignores epoch-zero reset")
        expect(usage?.fiveHour?.remainingPercent, equals: 0, "antigravity clamps below 0")
        expect(usage?.fiveHour?.resetsAt != nil, equals: true, "antigravity parses fractional reset")
    }

    private static func antigravityErrorClassification() {
        expect(
            AgentQuotaUsageClient.classifyAgyFailure(
                stdout: Data(),
                stderr: Data("Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.".utf8)
            ),
            equals: .notLoggedIn,
            "antigravity sign-in prompt"
        )
        expect(
            AgentQuotaUsageClient.classifyAgyFailure(
                stdout: Data(),
                stderr: Data("Session expired. Please sign in again.".utf8)
            ),
            equals: .loginExpired,
            "antigravity expired session"
        )
        expect(
            AgentQuotaUsageClient.classifyAgyFailure(
                stdout: Data(),
                stderr: Data("rpc error: code = Resource_Exhausted desc = rate limit".utf8)
            ),
            equals: .rateLimited(retryAfter: nil),
            "antigravity rate limit"
        )
        expect(
            AgentQuotaUsageClient.classifyAgyFailure(
                stdout: Data(),
                stderr: Data("context deadline exceeded".utf8)
            ),
            equals: .timedOut,
            "antigravity deadline"
        )
        expect(
            AgentQuotaUsageClient.classifyAgyFailure(
                stdout: Data(),
                stderr: Data("I1208 10:32:52.401234 66 server.go:429] dial tcp: no such host".utf8)
            ),
            equals: .network,
            "antigravity ignores numbers in glog lines"
        )

        do {
            _ = try AgentQuotaUsageClient.parseAntigravityUsage(Data("""
            {"status": "ERROR", "error": "Please sign in to view account usage."}
            """.utf8))
            expect(false, equals: true, "antigravity non-success status should throw")
        } catch let error as AgentQuotaError {
            expect(error, equals: .notLoggedIn, "antigravity non-success classifies error")
        } catch {
            expect(false, equals: true, "antigravity unexpected error type")
        }
    }

    private static func malformedResponses() {
        expect(codex("{}") == nil, equals: true, "codex empty")
        expect(codex("{\"rate_limit\": {\"primary_window\": {\"used_percent\": true, \"reset_at\": 1}}}") == nil, equals: true, "codex bool percent")
        expect((try? AgentQuotaUsageClient.parseClaudeUsage(Data("[]".utf8))) == nil, equals: true, "claude array")
        expect((try? AgentQuotaUsageClient.parseClaudeUsage(Data("{\"five_hour\": {}}".utf8))) == nil, equals: true, "claude empty window")
        expect(antigravity("{}") == nil, equals: true, "antigravity empty")
        expect(antigravity("{\"status\":\"SUCCESS\",\"command\":{\"data\":{\"groups\":[{\"name\":\"Claude and GPT models\",\"buckets\":[{\"id\":\"3p-5h\",\"window\":\"5h\",\"remaining_fraction\":1}]}]}}}") == nil, equals: true, "antigravity missing gemini group")
        expect(antigravity("{\"status\":\"SUCCESS\",\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini Models\",\"buckets\":[{\"id\":\"gemini-5h\",\"window\":\"5h\",\"remaining_fraction\":true}]}]}}}") == nil, equals: true, "antigravity bool fraction")
        expect(antigravity("{\"status\":\"ERROR\"}") == nil, equals: true, "antigravity generic error status")
    }

    private static func codex(_ json: String) -> AgentQuotaUsage? {
        try? AgentQuotaUsageClient.parseCodexUsage(Data(json.utf8))
    }

    private static func antigravity(_ json: String) -> AgentQuotaUsage? {
        try? AgentQuotaUsageClient.parseAntigravityUsage(Data(json.utf8))
    }

    private static func expect<T: Equatable>(_ actual: T, equals expected: T, _ label: String) {
        guard actual == expected else {
            fputs("FAIL \(label): expected \(expected), got \(actual)\n", stderr)
            exit(1)
        }
    }
}
