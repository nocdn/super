import Foundation
import os

enum HotkeyLogger {
    static func log(_ message: String, file: String = #fileID, line: Int = #line) { _ = (message, file, line) }
    static func ms(since start: Date, until end: Date = Date()) -> Int { _ = (start, end); return 0 }
}

@MainActor
enum OpenCodeClient {
    static func runChat(
        messages: [QuickChatClient.Message],
        configuration: QuickChatConfiguration,
        emit: (QuickChatClient.StreamEvent) -> Void
    ) async throws -> String {
        _ = (messages, configuration, emit)
        throw QuickChatClient.StreamError(message: "OpenCode is stubbed.")
    }
}

@main
private enum QuickChatOpenAIStreamingTests {
    static func main() async throws {
        OpenAITestURLProtocol.registerBeforeURLSessionShared()
        try dateTimeFormattingMatchesOpenCode()
        try await dateTimeToolRoundTrips()
        try await handshakeStreamsSplitUTF8BeforeCompletion()
        try await compactReconciliationCases()
        try await searchEnabledFinalAnswerStaysBuffered()
        try await toolRoundsHideDraftAndDisableToolsOnFifth()
        try await failedStreamsDoNotReplayPartialText()
        try await unavailableSummaryRetriesWithoutDuplicatingText()
        try await cancellationStopsTransport()
        print("Quick Chat OpenAI streaming tests passed")
    }

    private static func dateTimeFormattingMatchesOpenCode() throws {
        let instant = ISO8601DateFormatter().date(from: "2026-09-09T23:05:06Z")!
        let result = try QuickChatDateTimeTool.result(at: instant, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        let fields = try JSONSerialization.jsonObject(with: Data(result.utf8)) as! [String: Any]
        precondition(fields["full_date"] as? String == "Thursday, September 10, 2026")
        precondition(fields["time"] as? String == "08:05:06" && fields["utc_offset"] as? String == "+09:00")
        let script = """
        import assert from 'node:assert/strict';
        const RealDate = Date;
        globalThis.Date = class extends RealDate { constructor(...args) { super(...(args.length ? args : ['2026-09-09T23:05:06Z'])); } };
        const { default: tool } = await import('data:text/javascript;base64,\(Data(QuickChatDateTimeTool.openCodeSource.utf8).base64EncodedString())');
        assert.equal(tool.name, 'get_date_time');
        assert.deepEqual(JSON.parse((await tool.execute({})).content), \(result));
        await assert.rejects(tool.execute({unexpected: true}));
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", "--input-type=module", "-e", script]
        process.environment = ProcessInfo.processInfo.environment.merging(["TZ": "Asia/Tokyo"]) { _, new in new }
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0, "OpenCode and native clocks must use the same result contract")
    }

    private static func dateTimeToolRoundTrips() async throws {
        for provider in [QuickChatProvider.openAI, .fireworks] {
            Mock.reset()
            let started = Date().timeIntervalSince1970
            if provider == .openAI {
                Mock.finish([completed(text: "", extraOutput: [[
                    "type": "function_call", "call_id": "clock", "name": "get_date_time", "arguments": "{}",
                ]])])
                Mock.finish([completed(text: "Clock checked.")])
            } else {
                Mock.finish([sse("", ["choices": [["message": ["content": "", "tool_calls": [[
                    "id": "clock", "type": "function", "function": ["name": "get_date_time", "arguments": "{}"],
                ]]], "finish_reason": "tool_calls"]]]), Data("data: [DONE]\n\n".utf8)])
                Mock.finish([sse("", ["choices": [["message": ["content": "Clock checked."], "finish_reason": "stop"]]]), Data("data: [DONE]\n\n".utf8)])
            }
            let answer = try await consume(search: false, dateTime: true, provider: provider, into: PlaybackBox()).value
            precondition(answer.text == "Clock checked." && Mock.requests.count == 2)
            let first = requestJSON(Mock.requests[0])
            let tools = first["tools"] as! [[String: Any]]
            let definitions = tools.map { $0["function"] as? [String: Any] ?? $0 }
            precondition(definitions.compactMap { $0["name"] as? String } == ["get_date_time"], "clock access must not enable web search")
            let schema = definitions[0]["parameters"] as! [String: Any]
            precondition((schema["properties"] as? [String: Any])?.isEmpty == true && schema["additionalProperties"] as? Bool == false)
            let followUp = requestJSON(Mock.requests[1])
            let items = followUp[provider == .openAI ? "input" : "messages"] as! [[String: Any]]
            let output = items.first { $0["type"] as? String == "function_call_output" || $0["role"] as? String == "tool" }!
            precondition((output["call_id"] ?? output["tool_call_id"]) as? String == "clock")
            let text = output[provider == .openAI ? "output" : "content"] as! String
            let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
            let timestamp = fields["unix_timestamp"] as! Double
            precondition(timestamp >= started && timestamp <= Date().timeIntervalSince1970)
            precondition(["full_date", "time", "weekday", "time_zone", "utc_offset", "utc_date_time"].allSatisfy { !(fields[$0] as? String ?? "").isEmpty })
        }
        Mock.reset()
        Mock.finish([completed(text: "", extraOutput: [[
            "type": "function_call", "call_id": "disabled-clock", "name": "get_date_time", "arguments": "{}",
        ]])])
        Mock.finish([completed(text: "Clock unavailable.")])
        _ = try await consume(search: true, into: PlaybackBox()).value
        precondition(!toolNames(requestJSON(Mock.requests[0])).contains("get_date_time"))
        let items = requestJSON(Mock.requests[1])["input"] as! [[String: Any]]
        let output = items.first { $0["type"] as? String == "function_call_output" }?["output"] as! String
        precondition(output.contains("date and time tool is disabled") && !output.contains("unix_timestamp"))
    }

    private static func handshakeStreamsSplitUTF8BeforeCompletion() async throws {
        Mock.reset()
        let afterPartial = Gate()
        let afterLive = Gate()
        let releaseCompletion = Gate()
        let reasoning = sse("response.reasoning_summary_text.delta", ["delta": "plan"])
        let (head, tail) = splitMidScalar(rawDelta("Hi \u{4e16}\u{754c}"))
        let bang = sseDelta("!")
        let done = completed(text: "Hi \u{4e16}\u{754c}!", tokens: 10, reasoning: 2)
        Mock.push { loader in
            loader.start(); loader.send(reasoning); loader.send(head); Mock.mark(.partial)
            await afterPartial.wait()
            loader.send(tail); loader.send(bang); Mock.mark(.live)
            await afterLive.wait()
            await releaseCompletion.wait()
            loader.send(done); loader.finish()
        }

        let box = PlaybackBox()
        let reader = consume(search: false, into: box)
        await until("partial bytes") { Mock.saw(.partial) }
        precondition(box.snapshot.text.isEmpty, "split UTF-8 must wait for a full SSE line")
        await afterPartial.open()
        await until("first delta") { box.snapshot.text.hasPrefix("Hi \u{4e16}\u{754c}") }
        await until("live bytes") { Mock.saw(.live) }
        await until("precompletion text") { box.snapshot.text == "Hi \u{4e16}\u{754c}!" }
        await afterLive.open()
        precondition(box.snapshot.metrics == nil && Mock.stopCount == 0)
        await releaseCompletion.open()
        let playback = try await reader.value
        precondition(playback.text == "Hi \u{4e16}\u{754c}!" && playback.reasoning == "plan" && !playback.didReplace)
        precondition(playback.metrics?.outputTokenCount == 8)
        let body = requestJSON(Mock.requests[0])
        precondition(body["model"] as? String == "gpt-5.6-luna")
        precondition(body["tools"] == nil && body["stream"] as? Bool == true)
        precondition((body["reasoning"] as? [String: Any])?["effort"] as? String == "low")
    }

    private static func searchEnabledFinalAnswerStaysBuffered() async throws {
        Mock.reset()
        let release = Gate()
        Mock.push { loader in
            loader.start()
            loader.send(sseDelta("Answer"))
            loader.send(sse("response.reasoning_summary_text.delta", ["delta": "parsed"]))
            await release.wait()
            loader.send(completed(text: "Answer"))
            loader.finish()
        }
        let box = PlaybackBox()
        let reader = consume(search: true, into: box)
        await until("buffered tool-capable text parsed") { box.snapshot.reasoning == "parsed" }
        precondition(box.snapshot.text.isEmpty)
        await release.open()
        let playback = try await reader.value
        precondition(playback.text == "Answer" && !playback.didReplace)
    }

    private static func compactReconciliationCases() async throws {
        let cases: [(String, [Data], String, Bool)] = [
            ("completion-only", [completed(text: "Solo")], "Solo", false),
            ("refusal", [completed(text: "Nope", refusal: true)], "Nope", false),
            ("missing suffix", [sseDelta("Hel"), completed(text: "Hello")], "Hello", false),
            ("authoritative change", [sseDelta("old"), completed(text: "new")], "new", true),
            ("whitespace trim", [sseDelta("Hi\n"), completed(text: "Hi\n")], "Hi", true),
        ]
        for (name, chunks, expected, replaced) in cases {
            Mock.reset()
            Mock.finish(chunks)
            let playback = try await consume(search: false, into: PlaybackBox()).value
            precondition(playback.text == expected, "\(name): got \(playback.text.debugDescription)")
            precondition(playback.didReplace == replaced, "\(name): replace=\(playback.didReplace)")
        }
    }

    private static func toolRoundsHideDraftAndDisableToolsOnFifth() async throws {
        Mock.reset()
        for round in 1...4 {
            Mock.finish([
                sseDelta("DRAFT-\(round)"),
                completed(text: "DRAFT-\(round)", extraOutput: [[
                    "type": "function_call", "call_id": "call_\(round)",
                    "name": "mystery_tool", "arguments": "{}",
                ]]),
            ])
        }
        let release = Gate()
        Mock.push { loader in
            loader.start()
            loader.send(sseDelta("Done."))
            await release.wait()
            loader.send(completed(text: "Done."))
            loader.finish()
        }
        let box = PlaybackBox()
        let reader = consume(search: true, into: box)
        await until("tool-free fifth round streams") { box.snapshot.text == "Done." }
        await release.open()
        let playback = try await reader.value
        precondition(playback.text == "Done." && !playback.didReplace)
        precondition(playback.activities.contains { $0.title == "Unknown tool: mystery_tool" })
        precondition(Mock.requests.count == 5)
        for request in Mock.requests.prefix(4) {
            precondition(toolNames(requestJSON(request)) == ["web_search", "read_web_pages"])
        }
        precondition(requestJSON(Mock.requests[4])["tools"] == nil)
        let followUp = requestJSON(Mock.requests[1])["input"] as? [[String: Any]] ?? []
        precondition(
            followUp.contains {
                $0["type"] as? String == "function_call" && $0["name"] as? String == "mystery_tool"
            } && followUp.contains {
                $0["type"] as? String == "function_call_output"
                    && ($0["output"] as? String)?.contains("Unknown tool: mystery_tool") == true
            }
        )
    }

    private static func failedStreamsDoNotReplayPartialText() async throws {
        for terminal in ["", "response.failed", "response.incomplete"] {
            Mock.reset()
            Mock.finish([sseDelta("partial"), sse(terminal)])
            let box = PlaybackBox()
            do {
                _ = try await consume(search: false, into: box).value
                preconditionFailure("failed SSE must throw")
            } catch {
                let expected = terminal.isEmpty ? "ended before completion" : "could not complete"
                precondition(error.localizedDescription.contains(expected))
                precondition(box.snapshot.text == "partial" && !box.snapshot.didReplace)
            }
        }
    }

    private static func unavailableSummaryRetriesWithoutDuplicatingText() async throws {
        Mock.reset()
        Mock.finish([Data("reasoning summary unavailable".utf8)], status: 400)
        Mock.finish([sseDelta("Answer"), completed(text: "Answer")])
        let playback = try await consume(search: false, into: PlaybackBox()).value
        precondition(playback.text == "Answer" && !playback.didReplace)
        precondition(Mock.requests.count == 2)
        let first = requestJSON(Mock.requests[0])["reasoning"] as? [String: Any]
        let retry = requestJSON(Mock.requests[1])["reasoning"] as? [String: Any]
        precondition(first?["summary"] as? String == "auto" && retry?["summary"] == nil)
    }

    private static func cancellationStopsTransport() async throws {
        Mock.reset()
        let release = Gate()
        let live = sseDelta("X")
        let forbidden = completed(text: "SHOULD_NOT_SEE")
        Mock.push { loader in
            loader.start(); loader.send(live); Mock.mark(.live)
            await release.wait()
            if Task.isCancelled { return }
            loader.send(forbidden); loader.finish()
        }
        let box = PlaybackBox()
        let reader = consume(search: false, into: box)
        await until("first delta") { box.snapshot.text == "X" }
        reader.cancel()
        await until("stopLoading") { Mock.stopCount > 0 }
        await release.open()
        do {
            let playback = try await reader.value
            precondition(playback.text == "X")
        } catch {
            precondition(box.snapshot.text == "X")
        }
        precondition(!box.snapshot.didReplace && box.snapshot.text != "SHOULD_NOT_SEE")
    }
}

private struct Playback: Sendable {
    var text = ""
    var reasoning = ""
    var didReplace = false
    var metrics: QuickChatResponseMetrics?
    var activities: [QuickChatClient.AgentActivity] = []
}

nonisolated private final class PlaybackBox: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: Playback())
    var snapshot: Playback { state.withLock { $0 } }

    func apply(_ event: QuickChatClient.StreamEvent) {
        state.withLock { playback in
            switch event {
            case .text(let piece): playback.text += piece
            case .textReplaced(let value): playback.text = value; playback.didReplace = true
            case .reasoningDelta(let piece): playback.reasoning += piece
            case .responseMetrics(let metrics): playback.metrics = metrics
            case .activityStarted(let activity): playback.activities.append(activity)
            default: break
            }
        }
    }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let waiters = self.waiters
        self.waiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

nonisolated private final class Mock: Sendable {
    enum Mark { case partial, live }
    private struct State {
        var scripts: [@Sendable (OpenAITestURLProtocol) async -> Void] = []
        var loaders: [OpenAITestURLProtocol] = []
        var requests: [URLRequest] = []
        var canInit = 0
        var stops = 0
        var marks: Set<Mark> = []
    }

    static let shared = Mock()
    private let state = OSAllocatedUnfairLock(initialState: State())
    static var requests: [URLRequest] { shared.state.withLock { $0.requests } }
    static var canInitCount: Int { shared.state.withLock { $0.canInit } }
    static var stopCount: Int { shared.state.withLock { $0.stops } }
    static func reset() { shared.state.withLock { $0 = State() } }
    static func push(_ script: @escaping @Sendable (OpenAITestURLProtocol) async -> Void) {
        shared.state.withLock { $0.scripts.append(script) }
    }
    static func finish(_ chunks: [Data], status: Int = 200) {
        push { loader in
            loader.start(status: status)
            chunks.forEach(loader.send)
            loader.finish()
        }
    }
    static func bind(_ loader: OpenAITestURLProtocol) { shared.state.withLock { $0.loaders.append(loader) } }
    static func noteRequest(_ request: URLRequest) { shared.state.withLock { $0.requests.append(request) } }
    static func noteCanInit() { shared.state.withLock { $0.canInit += 1 } }
    static func noteStop() { shared.state.withLock { $0.stops += 1 } }
    static func mark(_ mark: Mark) { shared.state.withLock { _ = $0.marks.insert(mark) } }
    static func saw(_ mark: Mark) -> Bool { shared.state.withLock { $0.marks.contains(mark) } }
    static func serve() async {
        let pair: (OpenAITestURLProtocol, @Sendable (OpenAITestURLProtocol) async -> Void)? =
            shared.state.withLock { state in
                guard !state.loaders.isEmpty, !state.scripts.isEmpty else { return nil }
                return (state.loaders.removeFirst(), state.scripts.removeFirst())
            }
        guard let (loader, script) = pair else { return }
        await script(loader)
    }
}

nonisolated private final class OpenAITestURLProtocol: URLProtocol, @unchecked Sendable {
    private var work: Task<Void, Never>?
    static func registerBeforeURLSessionShared() { URLProtocol.registerClass(Self.self) }
    override class func canInit(with request: URLRequest) -> Bool {
        precondition(["api.openai.com", "api.fireworks.ai"].contains(request.url?.host ?? ""), "unexpected network request in mocked test")
        Mock.noteCanInit()
        return true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Mock.noteRequest(request)
        Mock.bind(self)
        work = Task { await Mock.serve() }
    }
    override func stopLoading() { work?.cancel(); Mock.noteStop() }
    func start(status: Int = 200) {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.openai.com/v1/responses")!,
            statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
    func send(_ data: Data) { client?.urlProtocol(self, didLoad: data) }
    func finish() { client?.urlProtocolDidFinishLoading(self) }
}

private func consume(search: Bool, dateTime: Bool = false, provider: QuickChatProvider = .openAI, into box: PlaybackBox) -> Task<Playback, Error> {
    Task {
        let stream = QuickChatClient.streamChat(
            messages: [.init(role: "user", text: "Hi")],
            configuration: QuickChatConfiguration(
                provider: provider, apiKey: "sk-test-dummy", modelID: "gpt-5.6-luna",
                reasoningEffort: .low, reasoningVariant: nil, supportsReasoningEffort: true,
                supportsAttachments: true, supportsTools: true, systemPrompt: "Test.",
                searchTool: search ? QuickChatSearchConfiguration(
                    provider: .firecrawl, apiKey: "fc-test-dummy", prompt: "Search.", parallelMode: .fast
                ) : nil,
                isDateTimeToolEnabled: dateTime
            )
        )
        for try await event in stream { box.apply(event) }
        return box.snapshot
    }
}

nonisolated private func sse(_ type: String, _ extra: [String: Any] = [:]) -> Data {
    var object = extra
    object["type"] = type
    return Data("data: ".utf8) + ((try? JSONSerialization.data(withJSONObject: object)) ?? Data()) + Data("\n\n".utf8)
}
nonisolated private func sseDelta(_ text: String) -> Data { sse("response.output_text.delta", ["delta": text]) }
nonisolated private func rawDelta(_ text: String) -> Data {
    Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"\(text)\"}\n\n".utf8)
}
nonisolated private func completed(
    text: String, tokens: Int = 6, reasoning: Int = 1, refusal: Bool = false,
    extraOutput: [[String: Any]] = []
) -> Data {
    let part: [String: Any] = refusal ? ["type": "refusal", "refusal": text] : ["type": "output_text", "text": text]
    var output: [[String: Any]] = [["type": "message", "content": [part]]]
    output.append(contentsOf: extraOutput)
    return sse("response.completed", ["response": [
        "output": output,
        "usage": ["output_tokens": tokens, "output_tokens_details": ["reasoning_tokens": reasoning]],
    ]])
}
nonisolated private func splitMidScalar(_ data: Data) -> (Data, Data) {
    let bytes = [UInt8](data)
    guard let index = bytes.firstIndex(where: { $0 >= 0xC0 }) else { return (data, Data()) }
    return (Data(bytes[..<(index + 1)]), Data(bytes[(index + 1)...]))
}
nonisolated private func requestJSON(_ request: URLRequest) -> [String: Any] {
    let data: Data
    if let body = request.httpBody {
        data = body
    } else if let stream = request.httpBodyStream {
        stream.open(); defer { stream.close() }
        var collected = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4_096)
            guard count > 0 else { break }
            collected.append(buffer, count: count)
        }
        data = collected
    } else {
        return [:]
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}
nonisolated private func toolNames(_ body: [String: Any]) -> [String] {
    (body["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
}
private func until(_ label: String, _ condition: @escaping @Sendable () -> Bool) async {
    let deadline = DispatchTime.now() + .seconds(2)
    while !condition() {
        if DispatchTime.now() > deadline {
            if Mock.canInitCount == 0 {
                preconditionFailure("timed out: \(label); URLSession.shared was not intercepted")
            }
            preconditionFailure("timed out: \(label)")
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
}
