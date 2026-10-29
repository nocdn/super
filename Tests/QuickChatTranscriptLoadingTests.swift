import AppKit
import Darwin
import Foundation
import Observation
import os
import SwiftUI
@testable import Super

@main
private enum QuickChatTranscriptLoadingTests {
    private static let edgeTolerance: CGFloat = 24
    @MainActor
    static func main() {
        guard let isolation = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "super_test_keychain_isolated"),
              unsafeBitCast(isolation, to: (@convention(c) () -> Int32).self)() == 1 else {
            fputs("Keychain isolation is missing. Use test-quick-chat-transcript-loading.sh.\n", stderr)
            exit(2)
        }
        BlockNetwork.register()
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        let options = parseOptions()
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        precondition(bundleID.hasPrefix("org.super.transcript-tests."))
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundleID, isDirectory: true)
        defer {
            ChatHistoryStore.flushPendingWrites()
            try? FileManager.default.removeItem(at: support)
        }
        if CommandLine.arguments.contains("--debug-settings") {
            QuickChatWebViewTests.debugWindowPolicy()
            return
        }
        if CommandLine.arguments.contains("--rendering") {
            QuickChatWebViewTests.renderingAssetsAndCode()
            return
        }
        if CommandLine.arguments.contains("--web") {
            var record: ChatHistoryStore.Conversation?
            if let file = options.historyFile, let id = options.conversationID {
                do {
                    var selected = try decodeSelectedConversation(historyFile: file, id: id)
                    selected.messages = adaptAttachmentsInMemory(selected.messages)
                    record = selected
                } catch { blocker("could not decode selected conversation: \(error.localizedDescription)") }
            }
            QuickChatWebViewTests.run(messages: corpus(turns: 15), record: record)
            return
        }
        EmptyRectangleOverlay.prewarmMarkdownRendering()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        if let historyFile = options.historyFile, let conversationID = options.conversationID {
            benchmarkRealRecord(historyFile: historyFile, conversationID: conversationID)
        }
        runSyntheticSuite()
        runStreamingPinRegression()
        print("Quick Chat transcript loading tests passed")
    }
    @MainActor
    static func runSyntheticSuite() {
        let messages = corpus(turns: 15)
        precondition(messages.count == 30)
        let started = DispatchTime.now().uptimeNanoseconds
        let host = Host.make(messages: messages, focus: OverlayComposerFocus())
        host.window.orderBack(nil)
        printTiming("synthetic-15-turn", settle(host, started: started), extra: "messages=30")
        let ids = Set(messages.map(\.id))
        precondition(host.session.messages.map(\.id) == messages.map(\.id) && host.session.restoredMessageIDs == ids)
        assertLogicalMetadata(host.session.messages, expected: messages, label: "synthetic-load")
        let transcript = requiredTranscript(host)
        print("loaded messages=30 restoredIDs=\(ids.count) height=\(Int(documentHeight(transcript).rounded()))")
        assertAtEdge(transcript, top: false, label: "synthetic-initial")
        assertVisible(host, last: true, label: "synthetic-initial")
        guard let composer = messageComposer(in: host.view) else { blocker("missing Message composer") }
        precondition(composer.isEditable)
        composer.string = "Unsent draft"
        composer.didChangeText()
        _ = settle(host)
        let openMs = toggleHistory(host, show: true)
        precondition(contains(transcript, in: host.view))
        guard let hidden = messageComposer(in: host.view) else { blocker("composer missing behind history") }
        precondition(!hidden.isEditable && !hidden.acceptsFirstResponder && !hidden.becomeFirstResponder())
        let closeMs = toggleHistory(host, show: false)
        precondition(contains(transcript, in: host.view))
        assertAtEdge(transcript, top: false, label: "history-close")
        assertVisible(host, last: true, label: "history-close")
        guard let restored = messageComposer(in: host.view) else { blocker("composer missing after history") }
        precondition(restored.isEditable && restored.acceptsFirstResponder && restored.string == "Unsent draft")
        print("history-open=\(openMs)ms reopen=\(closeMs)ms retainedHeight=\(Int(documentHeight(transcript).rounded()))")
        _ = toggleHistory(host, show: true)
        if (extract(host.view.rootView, "_historyStore") as ChatHistoryStore?)?
            .conversations.first?.id == host.session.conversationID {
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = host.session.messages } onChange: { changed.withLock { $0 = true } }
            submitHistory(host)
            _ = settle(host)
            precondition(!hasHistorySearch(in: host.view), "selecting current chat must close history")
            precondition(!changed.withLock { $0 }, "selecting the current chat must reuse its messages")
            precondition(contains(transcript, in: host.view))
            assertAtEdge(transcript, top: false, label: "history-reuse")
            assertVisible(host, last: true, label: "history-reuse")
        } else {
            _ = toggleHistory(host, show: false)
        }
        for item in [
            (messages: [ChatMessage](), history: false, label: "reveal-blank"),
            (messages: corpus(turns: 4), history: false, label: "reveal-current"),
            (messages: corpus(turns: 4), history: true, label: "reveal-history"),
        ] {
            let revealHost = Host.make(messages: item.messages, focus: OverlayComposerFocus())
            revealHost.window.orderBack(nil)
            _ = settle(revealHost)
            if item.history { _ = toggleHistory(revealHost, show: true) }
            print("\(item.label)=\(reveal(revealHost, expectHistory: item.history))ms focusGeneration=\(revealHost.focus.generation)")
            revealHost.window.orderOut(nil)
        }
        runScrollAnchorSuite(host, transcript: transcript, requireSources: true)
        host.session.startNewChat()
        precondition(host.session.restoredMessageIDs.isEmpty)
        let replacement = corpus(turns: 2)
        host.session.loadConversation(id: UUID(), messages: replacement, isSearchEnabled: false)
        precondition(host.session.restoredMessageIDs == Set(replacement.map(\.id)))
        assertLogicalMetadata(host.session.messages, expected: replacement, label: "replacement-load")
        host.window.orderOut(nil)
        host.window.contentView = nil
    }
    @MainActor
    static func benchmarkRealRecord(historyFile: URL, conversationID: UUID) {
        let conversation: ChatHistoryStore.Conversation
        do {
            conversation = try decodeSelectedConversation(historyFile: historyFile, id: conversationID)
        } catch {
            blocker("could not decode selected conversation: \(error.localizedDescription)")
        }
        let adapted = adaptAttachmentsInMemory(conversation.messages)
        let chars = adapted.reduce(0) { $0 + $1.content.count }
        let attachments = conversation.messages.reduce(0) { $0 + $1.attachments.count }
        print("real-record-input messages=\(adapted.count) chars=\(chars) attachments=\(attachments)")
        if attachments > 0 { print("real-record-limitation original images intentionally omitted in-memory") }
        let host = Host.make(messages: [], focus: OverlayComposerFocus())
        host.window.orderBack(nil)
        _ = settle(host)
        guard let store: ChatHistoryStore = extract(host.view.rootView, "_historyStore") else {
            blocker("could not extract ChatHistoryStore")
        }
        waitUntil({ !store.isLoading }, host: host, label: "history store")
        store.upsert(id: conversation.id, messages: adapted, isSearchEnabled: conversation.isSearchEnabled)
        waitUntil({ store.conversations.first?.id == conversation.id }, host: host, label: "upserted conversation")
        _ = toggleHistory(host, show: true)
        let started = DispatchTime.now().uptimeNanoseconds
        submitHistory(host)
        printTiming(
            "real-record-history-load",
            settle(host, started: started, expectedMessages: adapted.count),
            extra: "messages=\(adapted.count) chars=\(chars) attachments=\(attachments)"
        )
        precondition(host.session.messages.map(\.id) == adapted.map(\.id))
        assertLogicalMetadata(host.session.messages, expected: adapted, label: "real-load")
        let transcript = requiredTranscript(host)
        assertAtEdge(transcript, top: false, label: "real-initial")
        assertVisible(host, last: true, label: "real-initial")
        runScrollAnchorSuite(host, transcript: transcript, requireSources: false)
        host.window.orderOut(nil)
        host.window.contentView = nil
    }
    @MainActor
    static func runScrollAnchorSuite(_ host: Host, transcript: NSScrollView, requireSources: Bool) {
        scrollOnce(host, transcript, top: true, label: "top")
        waitUntil({ nestedCodeScrollCount(in: transcript) > 0 }, host: host, label: "top markdown")
        assertVisible(host, last: false, label: "top")
        let topOrigin = transcript.documentVisibleRect.origin.y
        scrollOnce(host, transcript, top: false, label: "bottom")
        waitUntil({ nestedCodeScrollCount(in: transcript) > 0 }, host: host, label: "bottom-return markdown")
        assertVisible(host, last: true, label: "bottom-return")
        precondition(
            host.session.messages.contains { $0.content.contains("```") && (!requireSources || !$0.sources.isEmpty) },
            "inline markdown/sources reading was not preserved after scrolling"
        )
        print("scroll-anchors topOffset=\(Int(topOrigin.rounded())) bottomOffset=\(Int(transcript.documentVisibleRect.origin.y.rounded())) height=\(Int(documentHeight(transcript).rounded())) markdownPreserved=1 sourcesPreserved=\(requireSources ? 1 : 0)")
    }
    @MainActor
    static func runStreamingPinRegression() {
        let preferences = QuickChatPreferences.shared
        preferences.provider = .openAI
        preferences.setAPIKey("dummy-test-key", for: .openAI)
        preferences.setModelID("gpt-5.6-luna", for: .openAI)
        preferences.isSearchToolEnabled = false
        print("streaming-pin model=\(preferences.currentModelID) search=\(preferences.isSearchToolEnabled)")
        let host = Host.make(messages: corpus(turns: 8), focus: OverlayComposerFocus())
        host.window.orderBack(nil)
        _ = settle(host)
        let transcript = requiredTranscript(host)
        assertVisible(host, last: true, label: "stream-prewarm")
        playStream(host, prompt: "First", fence: "let n = 1")
        waitUntil({ !host.session.isGenerating }, host: host, label: "pinned stream complete", timeout: 6)
        assertVisible(host, last: true, label: "stream-pinned")
        assertAtEdge(transcript, top: false, label: "stream-pinned")
        let firstID = host.session.messages.first?.id
        playStream(host, prompt: "Second", fence: "let n = 2") {
            scrollOnce(host, transcript, top: true, label: "stream-away")
        }
        waitUntil({ !host.session.isGenerating }, host: host, label: "away stream complete", timeout: 6)
        if let firstID, !host.monitor.visibleRowIDs.contains(firstID) {
            blocker("scrolled-up completion lost first row visible=\(host.monitor.visibleRowIDs.count)")
        }
        if let lastID = host.session.messages.last?.id, host.monitor.visibleRowIDs.contains(lastID) {
            blocker("scrolled-up completion re-pinned last row")
        }
        if edgeDistance(transcript, top: false) <= edgeTolerance {
            blocker("scrolled-up completion re-pinned bottom")
        }
        print("streaming-pin pinned=1 away=1")
        host.window.orderOut(nil)
        host.window.contentView = nil
        BlockNetwork.disarm()
    }
    @MainActor
    static func playStream(_ host: Host, prompt: String, fence: String, afterDelta: (() -> Void)? = nil) {
        let published = OSAllocatedUnfairLock(initialState: false)
        BlockNetwork.arm { loader in
            loader.startSSE()
            loader.send(sse("response.output_text.delta", ["delta": "```swift\n\(fence)"]))
            while !published.withLock({ $0 }) { usleep(20_000) }
            loader.send(sse("response.output_text.delta", ["delta": "\n```\ndone"]))
            loader.send(sse("response.completed", ["response": [
                "output": [["type": "message", "content": [["type": "output_text", "text": "```swift\n\(fence)\n```\ndone"]]]],
                "usage": ["output_tokens": 8, "output_tokens_details": ["reasoning_tokens": 0]],
            ]]))
            loader.finish()
        }
        host.session.sendUserMessage(prompt)
        waitUntil({
            host.session.streamingAssistant?.displayedMessage.content.contains(fence) == true
                || host.session.messages.last?.content.contains(fence) == true
        }, host: host, label: "\(prompt) delta published", timeout: 6)
        afterDelta?()
        published.withLock { $0 = true }
    }
    @MainActor
    static func toggleHistory(_ host: Host, show: Bool) -> Int {
        let started = DispatchTime.now().uptimeNanoseconds
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.window.windowNumber,
            context: nil, characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4
        ) else { blocker("Command-H performKeyEquivalent was not handled") }
        var handled = host.window.performKeyEquivalent(with: event) || host.view.performKeyEquivalent(with: event)
        if !handled {
            _ = first(host.view) { view -> Bool? in
                if view.performKeyEquivalent(with: event) { handled = true; return true }
                return nil
            }
        }
        if !handled { blocker("Command-H performKeyEquivalent was not handled") }
        waitUntil({
            hasHistorySearch(in: host.view) == show
                && messageComposer(in: host.view).map { $0.isEditable != show } == true
        }, host: host, label: "history \(show ? "open" : "close")")
        return elapsedMs(since: started)
    }
    @MainActor
    static func submitHistory(_ host: Host) {
        guard let search = historySearchField(in: host.view), let action = search.action else {
            blocker("missing history submit action")
        }
        precondition(search.sendAction(action, to: search.target))
    }
    @MainActor
    static func reveal(_ host: Host, expectHistory: Bool) -> Int {
        host.focus.prepareForPanelHide(); host.window.orderOut(nil); _ = host.window.makeFirstResponder(nil)
        let started = DispatchTime.now().uptimeNanoseconds
        host.window.orderBack(nil)
        host.focus.requestFocus(promptContext: .empty)
        waitUntil({
            expectHistory ? isHistoryFieldFirstResponder(host) : isComposerFirstResponder(host)
        }, host: host, label: expectHistory ? "history firstResponder" : "composer firstResponder")
        return elapsedMs(since: started)
    }
    @discardableResult
    @MainActor
    static func settle(
        _ host: Host, scroll target: NSScrollView? = nil,
        started: UInt64 = DispatchTime.now().uptimeNanoseconds,
        timeout: TimeInterval = 8, expectedMessages: Int? = nil
    ) -> (firstLayoutMs: Int?, settledMs: Int?) {
        var lastHeight: CGFloat = -1, lastOrigin: CGFloat = -1, stableFrames = 0, firstLayoutMs: Int?
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            pump(host)
            let scroll = target ?? transcriptScroll(in: host.view)
            let height = scroll.map(documentHeight) ?? 0
            let origin = scroll?.documentVisibleRect.origin.y ?? 0
            let loaded = expectedMessages.map { host.session.messages.count == $0 } ?? true
            let ms = elapsedMs(since: started)
            if firstLayoutMs == nil, loaded, height > 8 { firstLayoutMs = ms }
            if abs(height - lastHeight) < 0.5, abs(origin - lastOrigin) < 0.5 {
                stableFrames += 1
                if stableFrames >= 5, firstLayoutMs != nil { return (firstLayoutMs, ms) }
            } else {
                stableFrames = 0
                lastHeight = height
                lastOrigin = origin
            }
        }
        if firstLayoutMs == nil { blocker("first layout never produced transcript height") }
        if target != nil { blocker("scroll did not settle") }
        return (firstLayoutMs, nil)
    }
    @MainActor
    static func scrollOnce(_ host: Host, _ scroll: NSScrollView, top: Bool, label: String) {
        let clip = scroll.contentView
        if let document = scroll.documentView {
            let visible = max(clip.bounds.height, 1)
            let height = max(document.bounds.height, document.frame.height)
            let targetY = document.isFlipped == top ? 0 : max(0, height - visible)
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
            scroll.reflectScrolledClipView(clip)
            if let cgEvent = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                wheel1: top ? 240 : -240, wheel2: 0, wheel3: 0
            ), let event = NSEvent(cgEvent: cgEvent) { scroll.scrollWheel(with: event) }
        }
        _ = settle(host, scroll: scroll, timeout: 4)
        assertAtEdge(scroll, top: top, label: label)
        let origin = scroll.documentVisibleRect.origin.y
        let height = documentHeight(scroll)
        let topDistance = edgeDistance(scroll, top: true)
        let bottomDistance = edgeDistance(scroll, top: false)
        for _ in 0..<12 { pump(host) }
        if topDistance <= edgeTolerance, edgeDistance(scroll, top: true) > edgeTolerance {
            blocker("\(label) left top while idle distance=\(Int(edgeDistance(scroll, top: true).rounded()))pt")
        }
        if bottomDistance <= edgeTolerance, edgeDistance(scroll, top: false) > edgeTolerance {
            blocker("\(label) left bottom while idle distance=\(Int(edgeDistance(scroll, top: false).rounded()))pt")
        }
        let jumped = abs(scroll.documentVisibleRect.origin.y - origin)
        if abs(documentHeight(scroll) - height) < 0.5, jumped >= 1.5 {
            blocker("\(label) jumped while idle by \(Int(jumped.rounded()))pt")
        }
    }
    static func nestedCodeScrollCount(in scroll: NSScrollView) -> Int {
        var count = 0
        _ = first(scroll) { view -> Bool? in
            if let inner = view as? NSScrollView, inner !== scroll, !(inner.documentView is NSTextView) { count += 1 }
            return nil
        }
        return count
    }
    static func edgeDistance(_ scroll: NSScrollView, top: Bool) -> CGFloat {
        let visible = scroll.documentVisibleRect
        let flipped = scroll.documentView?.isFlipped == true
        if top { return flipped ? max(0, visible.minY) : max(0, documentHeight(scroll) - visible.maxY) }
        return flipped ? max(0, documentHeight(scroll) - visible.maxY) : max(0, visible.minY)
    }
    static func assertAtEdge(_ scroll: NSScrollView, top: Bool, label: String) {
        let distance = edgeDistance(scroll, top: top)
        if distance > edgeTolerance {
            blocker("\(label) not at \(top ? "top" : "bottom") distance=\(Int(distance.rounded()))pt")
        }
    }
    @MainActor
    static func assertVisible(_ host: Host, last: Bool, label: String) {
        guard let id = last ? host.session.messages.last?.id : host.session.messages.first?.id else {
            blocker("\(label) missing logical \(last ? "last" : "first") message")
        }
        waitUntil(
            { host.monitor.visibleRowIDs.contains(id) },
            host: host,
            label: "\(label) logical \(last ? "last" : "first") \(id.uuidString); first=\(host.session.messages.first?.id.uuidString ?? "none") last=\(host.session.messages.last?.id.uuidString ?? "none")"
        )
    }
    static func assertLogicalMetadata(_ actual: [ChatMessage], expected: [ChatMessage], label: String) {
        precondition(actual.count == expected.count, "\(label) message count")
        for (message, source) in zip(actual, expected) {
            precondition(message.id == source.id && message.timestamp == source.timestamp, "\(label) identity")
            let metadataMatch = message.agentWorkStartedAt == source.agentWorkStartedAt
                && message.agentWorkEndedAt == source.agentWorkEndedAt
                && message.responseMetrics == source.responseMetrics
            precondition(metadataMatch, "\(label) edit metadata")
        }
    }
    static func corpus(turns: Int) -> [ChatMessage] {
        (1...turns).flatMap { turn -> [ChatMessage] in
            let t = Date(timeIntervalSince1970: 1_746_000_000 + Double(turn) * 60)
            let source = QuickChatWebSource(url: URL(string: "https://example.invalid/source-\(turn)")!, title: "Source \(turn)")
            return [
                ChatMessage(role: .user, timestamp: t, content: "Prompt \(turn)"),
                ChatMessage(
                    role: .assistant, timestamp: t.addingTimeInterval(2),
                    content: "Reply \(turn)\n\n- point\n\n```swift\nlet n = \(turn)\n```", sources: [source],
                    agentWorkStartedAt: t.addingTimeInterval(1), agentWorkEndedAt: t.addingTimeInterval(2),
                    responseMetrics: QuickChatResponseMetrics(outputTokenCount: 40 + turn, generationDuration: 1.2),
                    isStreaming: false
                ),
            ]
        }
    }
    static func extract<T>(_ overlay: EmptyRectangleOverlay, _ label: String) -> T? {
        guard let state = Mirror(reflecting: overlay).children.first(where: { $0.label == label }) else { return nil }
        return Mirror(reflecting: state.value).children.compactMap { $0.value as? T }.first
    }
    static func first<T>(_ root: NSView, _ match: (NSView) -> T?) -> T? {
        var stack = [root]
        while let view = stack.popLast() {
            if let value = match(view) { return value }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
    static func transcriptScroll(in root: NSView) -> NSScrollView? {
        var best: NSScrollView?
        var bestHeight: CGFloat = 0
        _ = first(root) { view -> NSScrollView? in
            guard let scroll = view as? NSScrollView, !(scroll.documentView is NSTextView) else { return nil }
            let height = documentHeight(scroll)
            if height >= bestHeight { bestHeight = height; best = scroll }
            return nil
        }
        return best
    }
    @MainActor
    static func requiredTranscript(_ host: Host) -> NSScrollView {
        guard let transcript = transcriptScroll(in: host.view), documentHeight(transcript) > 8 else {
            blocker("missing transcript")
        }
        return transcript
    }
    static func messageComposer(in root: NSView) -> NSTextView? {
        first(root) { ($0 as? NSTextView).flatMap { $0.accessibilityLabel() == "Message" ? $0 : nil } }
    }
    static func historySearchField(in root: NSView) -> NSTextField? {
        first(root) { ($0 as? NSTextField).flatMap { $0.placeholderString?.contains("Search chats") == true ? $0 : nil } }
    }
    static func hasHistorySearch(in root: NSView) -> Bool {
        historySearchField(in: root) != nil
            || first(root) { view -> Bool? in (view.accessibilityLabel() ?? "").contains("Search chats") ? true : nil } == true
    }
    static func isComposerFirstResponder(_ host: Host) -> Bool {
        messageComposer(in: host.view).map { host.window.firstResponder === $0 } ?? false
    }
    static func isHistoryFieldFirstResponder(_ host: Host) -> Bool {
        guard let search = historySearchField(in: host.view) else { return false }
        if host.window.firstResponder === search { return true }
        if let editor = host.window.firstResponder as? NSText, (editor.delegate as AnyObject?) === search { return true }
        return false
    }
    static func contains(_ target: NSScrollView, in root: NSView) -> Bool {
        first(root) { $0 === target ? true : nil } == true
    }
    static func documentHeight(_ scroll: NSScrollView) -> CGFloat {
        max(scroll.documentView?.frame.height ?? 0, scroll.documentView?.bounds.height ?? 0)
    }
    @MainActor
    static func pump(_ host: Host) {
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.016))
    }
    @MainActor
    static func waitUntil(_ condition: () -> Bool, host: Host, label: String, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            pump(host)
        }
        blocker("\(label) did not happen visible=\(host.monitor.visibleRowIDs.count)")
    }
    static func parseOptions() -> (historyFile: URL?, conversationID: UUID?) {
        var historyFile: URL?
        var conversationID: UUID?
        var arguments = Array(CommandLine.arguments.dropFirst())
        while let argument = arguments.first {
            arguments.removeFirst()
            switch (argument, arguments.first) {
            case ("--web", _): break
            case ("--debug-settings", _): break
            case ("--rendering", _): break
            case ("--history-file", let value?):
                arguments.removeFirst(); historyFile = URL(fileURLWithPath: value)
            case ("--conversation-id", let value?) where UUID(uuidString: value) != nil:
                arguments.removeFirst(); conversationID = UUID(uuidString: value)
            case ("--history-file", _): blocker("missing --history-file path")
            case ("--conversation-id", _): blocker("missing or invalid --conversation-id")
            default: blocker("unknown argument \(argument)")
            }
        }
        if (historyFile == nil) != (conversationID == nil) {
            blocker("--history-file and --conversation-id must be provided together")
        }
        return (historyFile, conversationID)
    }
    static func decodeSelectedConversation(historyFile: URL, id: UUID) throws -> ChatHistoryStore.Conversation {
        func fail(_ message: String) -> NSError {
            NSError(domain: "QuickChatTranscriptLoadingTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard let conversations = try JSONSerialization.jsonObject(with: Data(contentsOf: historyFile)) as? [[String: Any]] else {
            throw fail("history file was not a conversation array")
        }
        guard let selected = conversations.first(where: { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == id }) else {
            throw fail("conversation id was not in the history file")
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .deferredToDate
        return try decoder.decode(ChatHistoryStore.Conversation.self, from: JSONSerialization.data(withJSONObject: selected))
    }
    static func adaptAttachmentsInMemory(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.map { message in
            guard !message.attachments.isEmpty else { return message }
            var copy = message
            copy.attachments = message.attachments.map {
                ChatAttachment(
                    id: $0.id, url: nil, imageData: nil, filename: $0.filename,
                    isImage: $0.isImage, sourceFileURL: nil, previewThumbnailData: nil
                )
            }
            return copy
        }
    }
    static func printTiming(_ label: String, _ timing: (firstLayoutMs: Int?, settledMs: Int?), extra: String) {
        print("\(label) \(extra) first-layout=\(timing.firstLayoutMs.map(String.init) ?? "na")ms settled=\(timing.settledMs.map(String.init) ?? "na")ms")
    }
    static func elapsedMs(since started: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    }
    static func sse(_ type: String, _ extra: [String: Any] = [:]) -> Data {
        var object = extra; object["type"] = type
        return Data("data: ".utf8) + ((try? JSONSerialization.data(withJSONObject: object)) ?? Data()) + Data("\n\n".utf8)
    }
    static func blocker(_ message: String) -> Never {
        print("BLOCKER: \(message)"); exit(2)
    }
}

private struct Host {
    let window: HostWindow
    let view: NSHostingView<EmptyRectangleOverlay>
    let session: ChatSession, focus: OverlayComposerFocus, monitor: QuickChatPerformanceMonitor
    @MainActor
    static func make(messages: [ChatMessage], focus: OverlayComposerFocus) -> Host {
        let overlay = EmptyRectangleOverlay(
            composerFocus: focus, onRequestDismiss: {}, onRequestEscapeDismiss: {},
            onPreservePanelForExternalLink: { _ in }
        )
        if !messages.isEmpty {
            (QuickChatTranscriptLoadingTests.extract(overlay, "_chat") as ChatSession?)?
                .loadConversation(id: UUID(), messages: messages, isSearchEnabled: false)
        }
        let view = NSHostingView(rootView: overlay)
        view.frame = NSRect(origin: .zero, size: EmptyRectangleOverlay.size)
        let window = HostWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.ignoresMouseEvents = true
        window.contentView = view
        guard let session: ChatSession = QuickChatTranscriptLoadingTests.extract(view.rootView, "_chat"),
              let monitor: QuickChatPerformanceMonitor = QuickChatTranscriptLoadingTests.extract(view.rootView, "_performanceMonitor")
        else { fatalError("could not extract ChatSession/performance monitor") }
        if !messages.isEmpty, session.messages.map(\.id) != messages.map(\.id) {
            session.loadConversation(id: UUID(), messages: messages, isSearchEnabled: false)
        }
        return Host(window: window, view: view, session: session, focus: focus, monitor: monitor)
    }
}
private final class HostWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
final class BlockNetwork: URLProtocol, @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock<(@Sendable (BlockNetwork) -> Void)?>(initialState: nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let armed = request.httpMethod == "POST"
            && request.url?.host == "api.openai.com" && request.url?.path == "/v1/responses"
        if armed, let script = Self.state.withLock({ script in defer { script = nil }; return script }) {
            DispatchQueue.global(qos: .userInitiated).async { script(self) }
            return
        }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
    func startSSE() {
        let url = request.url ?? URL(string: "https://api.openai.com/v1/responses")!
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!, cacheStoragePolicy: .notAllowed)
    }
    nonisolated func send(_ data: Data) { client?.urlProtocol(self, didLoad: data) }
    nonisolated func finish() { client?.urlProtocolDidFinishLoading(self) }
    static func register() { URLProtocol.registerClass(BlockNetwork.self) }
    static func arm(_ script: @escaping @Sendable (BlockNetwork) -> Void) { state.withLock { $0 = script } }
    static func disarm() { state.withLock { $0 = nil } }
}
