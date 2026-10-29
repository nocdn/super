import AppKit
import Foundation
import os
import SwiftUI
import WebKit
@testable import Super

/// Runs only inside the existing fail-closed Keychain/network-isolated host.
/// DOM/behavior assertions, never pixel snapshots or global keyboard input.
@MainActor
enum QuickChatWebViewTests {
    static func renderingAssetsAndCode() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let controller = QuickChatWebController(copyPasteboard: pasteboard)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: EmptyRectangleOverlay.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentViewController = controller
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentViewController = nil }
        let web = controller.webView!
        wait("renderer ready", timeout: 15) { controller.isReady }
        let code = "\"use client\";\n\nexport const greeting = <strong>Hello 👋</strong>;\n// " + String(repeating: "wide code ", count: 25)
        let user = ChatMessage(role: .user, content: "Show a React component")
        let reply = ChatMessage(role: .assistant,
                                content: "```tsx title=\"app/page.tsx\"\n\(code)\n```\n\n```swift\nlet value = 1\n```",
                                agentActivities: [
                                    .init(id: "search", kind: .search, title: "Search", details: [], status: .completed),
                                    .init(id: "reason", kind: .reasoning, title: "Reasoning", details: [],
                                          content: "**Exploring token bucket recommendations**", status: .completed),
                                ])
        controller.model.chat.loadConversation(id: UUID(), messages: [user, reply], isSearchEnabled: false)
        waitJS(web, "document.querySelectorAll('.asset-icon img').length === 6", label: "original message SVG images")
        check(bool(web, "!document.querySelector('.user-stack').classList.contains('entering') && !document.querySelector('.user-stack').getAnimations().length"), "restored user messages do not replay their entrance")
        check(bool(web, "(() => { const text = document.querySelector('.activity-text'); return text.value === 'Answered in 0s' && text.shadowRoot && !text.getAnimations().length && !text.shadowRoot.getAnimations().length; })()"), "restored activity text renders immediately without replaying a roll")
        check(bool(web, "(() => { const text=document.querySelector('.activity-text').getBoundingClientRect(); const disclosure=document.querySelector('.disclosure').getBoundingClientRect(); const gap=disclosure.left-text.right; return gap>=0 && gap<=9; })()"), "activity disclosure sits beside its status text")
        click(web, ".activity-header")
        waitJS(web, "document.querySelector('.reasoning-content')?.textContent === 'Exploring token bucket recommendations'", label: "reasoning Markdown stripped for display")
        check(bool(web, "(() => { const content=document.querySelector('.activity-content'); const step=document.querySelector('.activity-step'); return !!document.querySelector('.activity-header-icon .symbol-brain') && content?.dataset.state==='open' && parseFloat(getComputedStyle(content).getPropertyValue('--radix-collapsible-content-height'))>0 && getComputedStyle(content).animationName==='chain-of-thought-open' && getComputedStyle(step).animationName==='chain-of-thought-step'; })()"), "Vercel-style CoT structure and measured-height opening animation")
        click(web, ".activity-header")
        waitJS(web, "document.querySelector('.activity-content')?.dataset.state === 'closed'", label: "CoT closing state")
        check(bool(web, "getComputedStyle(document.querySelector('.activity-content')).animationName === 'chain-of-thought-close'"), "CoT close animates its height before unmounting")
        // Decode and sample alpha from the actual SVGs in WebKit. This catches
        // blank/solid-square icons without snapshot files or reference images.
        check(bool(web, """
            (async () => {
              const images = [...document.querySelectorAll('.asset-icon img')];
              for (const image of images) {
                await image.decode();
                const canvas = document.createElement('canvas'); canvas.width = canvas.height = 32;
                const context = canvas.getContext('2d'); context.drawImage(image, 0, 0, 32, 32);
                const pixels = context.getImageData(0, 0, 32, 32).data;
                let ink = 0; for (let i = 3; i < pixels.length; i += 4) if (pixels[i] > 0) ink++;
                if (pixels[3] !== 0 || ink < 5 || ink > 650) return false;
                if (getComputedStyle(image).filter !== 'brightness(0) invert(0.6)') return false;
              }
              return true;
            })()
            """, async: true), "SVG outlines have ink and transparent backgrounds")
        check(bool(web, """
            (() => {
              const buttons = [...document.querySelectorAll('.assistant-actions .action')];
              const widths = [14.85, 17.6, 14.85, 15.4, 15.4];
              const gaps = [0, 7.2, 6.6, 8.4, 8.4];
              return buttons.every((button, i) => Math.abs(button.getBoundingClientRect().width - widths[i]) < .03 &&
                Math.abs(parseFloat(getComputedStyle(button).marginLeft) - gaps[i]) < .03) &&
                Math.abs(new DOMMatrix(getComputedStyle(buttons[1].querySelector('img')).transform).b - .97 * .55) < .001;
            })()
            """), "Swift action sizes, spacing and branch rotation")
        click(web, ".model-button")
        waitJS(web, "document.querySelector('.kumo-popover-popup[data-open]')?.textContent.includes('Chat model settings')", label: "Kumo model popover")
        check(bool(web, "(() => { const popup=document.querySelector('.kumo-popover-popup[data-open]'); const style=getComputedStyle(popup); return popup.classList.contains('rounded-lg') && popup.classList.contains('bg-kumo-base') && popup.querySelectorAll('select').length===3 && parseFloat(style.borderRadius)>0 && parseFloat(style.paddingLeft)>0 && style.backgroundColor!=='rgba(0, 0, 0, 0)'; })()"), "model settings use the default Kumo popover surface")
        click(web, ".assistant-actions .action[data-icon='info']")
        waitJS(web, "document.querySelector('.kumo-popover-popup[data-open]')?.textContent.includes('Message info')", label: "Kumo message info popover")
        check(bool(web, "document.querySelectorAll('.kumo-popover-popup[data-open]').length===1 && document.querySelector('.kumo-popover-popup[data-open]')?.textContent.includes('Timestamp')"), "message info switches into one active Kumo popover")
        waitJS(web, "document.querySelector('.code-block-heading span')?.textContent === 'app/page.tsx'", label: "filename header")
        check(bool(web, "[...document.querySelectorAll('.code-block-heading span')].at(-1).textContent === 'Swift'"), "language fallback header")
        check(bool(web, "document.querySelector('.code-block-header').offsetHeight === 39 && getComputedStyle(document.querySelector('.code-block')).borderTopWidth === '1px'"), "reference header and border")
        check(bool(web, "document.querySelector('.code-block pre').scrollWidth > document.querySelector('.code-block pre').clientWidth"), "code scrolls horizontally inside the bordered panel")
        checkCodeClipping(web)
        checkCodeBorderEdges(web)
        click(web, ".code-copy")
        wait("copy only code") { pasteboard.string(forType: .string) == code }
        waitJS(web, "document.querySelector('.code-copy').getAttribute('aria-label') === 'Copied code'", label: "copy acknowledgement")
        checkCopyFeedback(web, selector: ".code-copy")
        let rejected = "await window.webkit.messageHandlers.superChat.postMessage({type:'copyCode',conversationID:'\(controller.model.chat.conversationID.uuidString)',id:'\(user.id.uuidString)',text:'wrong message'}).then(()=>false,()=>true)"
        check(bool(web, rejected, async: true) && pasteboard.string(forType: .string) == code, "code copy rejects non-assistant messages")
        click(web, ".assistant-actions .copy-action")
        wait("copy assistant message") { pasteboard.string(forType: .string) == reply.content }
        waitJS(web, "document.querySelector('.assistant-actions .copy-action').getAttribute('aria-label') === 'Copied'", label: "assistant copy acknowledgement")
        checkCopyFeedback(web, selector: ".assistant-actions .copy-action")
        click(web, ".user-actions .copy-action")
        wait("copy user message") { pasteboard.string(forType: .string) == user.content }
        waitJS(web, "document.querySelector('.user-actions .copy-action').getAttribute('aria-label') === 'Copied message'", label: "user copy acknowledgement")
        checkCopyFeedback(web, selector: ".user-actions .copy-action")
        let rejectedMessage = "await window.webkit.messageHandlers.superChat.postMessage({type:'copy',conversationID:'\(controller.model.chat.conversationID.uuidString)',id:'\(UUID().uuidString)'}).then(()=>false,()=>true)"
        check(bool(web, rejectedMessage, async: true) && pasteboard.string(forType: .string) == user.content, "message copy rejects stale message IDs without false feedback")

        let started = Date(timeIntervalSince1970: 1_780_000_000)
        let prepared = ChatMessage(role: .assistant, content: "Ready", agentWorkStartedAt: started, agentWorkEndedAt: started.addingTimeInterval(1))
        let failed = ChatMessage(role: .assistant, timestamp: started.addingTimeInterval(6), content: "The network connection was lost.",
                                 agentWorkStartedAt: started, agentWorkEndedAt: started.addingTimeInterval(1), isError: true)
        controller.model.chat.loadConversation(id: UUID(), messages: [prepared, failed], isSearchEnabled: false)
        waitJS(web, "[...document.querySelectorAll('.activity-text')].at(-1)?.value === 'Errored in 6s'", label: "errors use the failure time and label")
        click(web, ".activity-header")
        waitJS(web, "!!document.querySelector('.activity-placeholder svg.prepared-icon')", label: "provided response-prepared SVG")
        js(web, "[...document.querySelectorAll('.activity-header')].at(-1).click()")
        waitJS(web, "[...document.querySelectorAll('.activity-placeholder scritto-text')].at(-1)?.value === 'Response failed'", label: "errors never claim response prepared")
        checkDateTimeSettings()
        checkEditGeometry(controller)
        print("Quick Chat SVG and code-block rendering tests passed")
    }

    static func checkCopyFeedback(_ web: WKWebView, selector: String) {
        let literal = json(selector)
        waitJS(web, "!!document.querySelector(\(literal))?.querySelector('[data-copy-feedback=check]')", label: "animated copy check")
        check(bool(web, "(() => { const icon=document.querySelector(\(literal))?.querySelector('[data-copy-feedback=check]'); const style=getComputedStyle(icon); return style.opacity==='0' && Math.abs(new DOMMatrix(style.transform).a-.25)<.001 && style.filter==='blur(4px)'; })()"), "copy check starts with the requested Motion blur and scale")
    }

    static func checkEditGeometry(_ controller: QuickChatWebController) {
        let web = controller.webView!
        func beginEditing(_ text: String) {
            let message = ChatMessage(role: .user, content: text)
            controller.model.chat.loadConversation(id: UUID(), messages: [message], isSearchEnabled: false)
            waitJS(web, "document.querySelector('.user-bubble')?.textContent === \(json(text))", label: "edit geometry fixture")
            js(web, "(() => { const rect=document.querySelector('.user-bubble').getBoundingClientRect(); window.editStartWidth=rect.width; window.editStartHeight=rect.height; return true; })()")
            click(web, ".user-actions [aria-label='Edit message']")
            waitJS(web, "document.activeElement?.classList.contains('message-editor')", label: "edit geometry focus")
            check(bool(web, "(() => { const rect=document.querySelector('.user-bubble').getBoundingClientRect(); return Math.abs(rect.width-window.editStartWidth)<.5 && Math.abs(rect.height-window.editStartHeight)<.5; })()"), "entering edit preserves the exact bubble size")
        }

        beginEditing("hey there")
        input(web, selector: ".message-editor", value: "hey there with enough additional text to make this bubble wider")
        waitJS(web, "document.querySelector('.user-bubble').getBoundingClientRect().width > window.editStartWidth + 100", label: "longer edit grows horizontally")
        check(number(web, "document.querySelector('.user-bubble').getBoundingClientRect().width") <= 350, "edited bubble respects its width limit")
        input(web, selector: ".message-editor", value: "hey")
        waitJS(web, "Math.abs(document.querySelector('.user-bubble').getBoundingClientRect().width-window.editStartWidth)<.5", label: "shorter edit retains its original minimum width")
        key(web, selector: ".message-editor", key: "Escape")

        beginEditing("how do i get this type of date in TS?, Wed, 08 Sep 2026 15:40:00 GMT\n\nwhere i can provide a unix epoch time")
        key(web, selector: ".message-editor", key: "Escape")
    }

    static func json(_ value: String) -> String {
        String(data: try! JSONEncoder().encode(value), encoding: .utf8)!
    }

    static func checkDateTimeSettings() {
        let preferences = QuickChatPreferences.shared
        check(!preferences.isDateTimeToolEnabled, "date and time tool defaults off")
        defer { preferences.isDateTimeToolEnabled = false }
        let context = QuickChatPromptRuntimeContext(captured: .empty, clipboard: "", attachmentCount: 0, attachmentNames: [], chatStartedAt: Date())
        preferences.isDateTimeToolEnabled = true
        let configuration = preferences.configuration(promptContext: context, allowsWebSearch: false)
        check(configuration.isDateTimeToolEnabled && configuration.hasTools && configuration.searchTool == nil, "date and time is independent of Command-Return search activation")
        check(UserDefaults.standard.bool(forKey: "super.quick-chat.date-time.enabled"), "date and time switch persists")
        let enabled = OpenCodeClient.sessionPermissions(searchEnabled: false, dateTimeEnabled: true)
        check(enabled.first == ["action": "*", "resource": "*", "effect": "deny"], "OpenCode sessions start from deny-all")
        check(enabled.filter { $0["effect"] == "allow" }.map { $0["action"] } == ["get_date_time"], "OpenCode grants only the enabled clock tool")
        check(!OpenCodeClient.sessionPermissions(searchEnabled: false).contains { $0["effect"] == "allow" }, "OpenCode denies clock access when disabled")
        preferences.isDateTimeToolEnabled = false
        check(!preferences.configuration(promptContext: context, allowsWebSearch: false).hasTools, "disabling the clock restores tool-free requests")
    }

    static func checkCodeBorderEdges(_ web: WKWebView) {
        check(bool(web, """
            (() => {
              const block = document.querySelector('.code-block');
              block.scrollIntoView({block: 'center'});
              const svg = block.parentElement.querySelector(':scope > svg');
              const path = [...svg.querySelectorAll('g path[stroke]')].find(path => getComputedStyle(path).display !== 'none');
              const bounds = block.getBoundingClientRect();
              // Temporarily enable hit-testing on the painted stroke. Unlike a
              // bounding-box check, this detects ancestor clipping of straight edges.
              path.style.pointerEvents = 'visiblePainted';
              try {
                const style = getComputedStyle(path);
                const points = [[bounds.left + bounds.width / 2, bounds.top + .5],
                  [bounds.left + bounds.width / 2, bounds.bottom - .5],
                  [bounds.left + .5, bounds.top + bounds.height / 2],
                  [bounds.right - .5, bounds.top + bounds.height / 2]];
                return style.stroke !== 'none' && Number(style.strokeOpacity) > 0 &&
                  points.every(([x, y]) => document.elementsFromPoint(x, y).includes(path));
              } finally { path.style.removeProperty('pointer-events'); }
            })()
            """), "all four code-block border edges are painted and unclipped")
    }

    static func checkCodeClipping(_ web: WKWebView) {
        check(bool(web, """
            [...document.querySelectorAll('.code-block')].every(block => {
              const panel = block.getBoundingClientRect();
              const svg = block.parentElement.querySelector(':scope > svg');
              const border = svg.getBoundingClientRect();
              const path = [...svg.querySelectorAll('g path[stroke]')].find(path => getComputedStyle(path).display !== 'none').getBBox();
              return getComputedStyle(block).clipPath.startsWith('path(') &&
                getComputedStyle(block.querySelector('.code-copy')).clipPath.startsWith('path(') &&
                Math.abs(path.width - panel.width) < .5 && Math.abs(path.height - panel.height) < .5 &&
                Math.abs(border.left - panel.left) < .5 && Math.abs(border.top - panel.top) < .5 &&
                Math.abs(border.height - panel.height) < .5;
            })
            """), "smooth clips and borders cover the full code blocks, including streamed growth")
    }

    static func debugWindowPolicy() {
        let preferences = QuickChatPreferences.shared
        check(!preferences.isDebugModeEnabled && !preferences.alwaysKeepsWindowOpen, "debug settings default off")
        check(preferences.windowWidth == .medium && preferences.windowHeight == .small
              && preferences.windowSize == CGSize(width: 720, height: 480), "Quick Chat window defaults to Medium width and Small height")
        defer {
            preferences.isDebugModeEnabled = false
            preferences.alwaysKeepsWindowOpen = false
            preferences.windowWidth = .medium
            preferences.windowHeight = .small
        }
        let controller = OverlayPanelController()
        var dismissals = 0
        controller.onRequestDismiss = { dismissals += 1 }
        controller.prewarm()
        guard let window = NSApp.windows.first(where: {
            $0.contentViewController is NSHostingController<EmptyRectangleOverlay>
        }) else {
            fail("missing prewarmed native Quick Chat panel")
        }
        check(window.animationBehavior == .none, "Quick Chat disables window ordering animations")
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { controller.hide() }

        preferences.windowWidth = .medium
        preferences.windowHeight = .large
        wait("independent Quick Chat dimensions") {
            window.frame.size == CGSize(width: 720, height: 640)
        }
        check(UserDefaults.standard.string(forKey: "super.quick-chat.window.width") == "medium"
              && UserDefaults.standard.string(forKey: "super.quick-chat.window.height") == "large", "Quick Chat dimensions persist")

        preferences.alwaysKeepsWindowOpen = true
        check(controller.shouldDismissAfterApplicationResign(), "keep-open requires Debug mode")
        preferences.isDebugModeEnabled = true
        check(UserDefaults.standard.bool(forKey: "super.quick-chat.debug.enabled")
              && UserDefaults.standard.bool(forKey: "super.quick-chat.debug.always-keeps-window-open"), "switches persist")
        check(!controller.shouldDismissAfterApplicationResign(), "application focus loss is ignored")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        controller.requestEscapeDismiss()
        controller.requestDismiss() // Shared by external-link/settings actions.
        pump(0.05)
        check(dismissals == 0 && controller.isVisible, "unfocused Escape, focus loss and UI dismissal requests keep the window open")

        window.makeKeyAndOrderFront(nil)
        check(window.isKeyWindow, "test panel can receive focused Escape")
        controller.requestEscapeDismiss()
        pump(0.05)
        check(dismissals == 1, "focused Escape dismisses the debug keep-open panel")

        // Exercise the actual shortcut toggle path without starting global input
        // monitoring or requesting Accessibility permissions.
        let monitor = DualCommandHotkeyMonitor()
        monitor.setOverlayVisible(true)
        monitor.onOverlayVisibilityChange = { controller.setVisible($0) }
        monitor.toggleOverlay()
        check(!controller.isVisible && !monitor.isOverlayVisible, "Cmd+Cmd can still hide the debug window")

        preferences.alwaysKeepsWindowOpen = false
        check(controller.shouldDismissAfterApplicationResign(), "disabling keep-open restores focus dismissal")
        controller.requestDismiss()
        check(dismissals == 2, "normal UI dismissal is restored")
        preferences.alwaysKeepsWindowOpen = true
        preferences.isDebugModeEnabled = false
        check(controller.shouldDismissAfterApplicationResign(), "disabling Debug mode deactivates its saved option")
        print("Quick Chat debug window settings tests passed")
    }

    static func run(messages: [ChatMessage], record: ChatHistoryStore.Conversation?) {
        let controller = QuickChatWebController()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: EmptyRectangleOverlay.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentViewController = controller
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentViewController = nil }
        let web = controller.webView!
        let model = controller.model
        let deadline = Date().addingTimeInterval(15)
        while !controller.isReady && Date() < deadline { pump(0.02) }
        if !controller.isReady {
            print("WebKit boot url=\(web.url?.absoluteString ?? "nil") loading=\(web.isLoading) progress=\(web.estimatedProgress)")
            print("WebKit document=\(js(web, "JSON.stringify({state:document.readyState,origin:location.origin,bridge:typeof window.superChat,body:document.body?.innerHTML,resources:performance.getEntriesByType('resource').map(x=>x.name)})") ?? "nil")")
            fail("WebKit ready")
        }
        waitJS(web, "document.querySelector('#composer-input') !== null", label: "React composer")
        wait("history loaded") { !model.history.isLoading }
        if let record {
            let files = record.messages.reduce(0) { $0 + $1.attachments.count }
            print("real-record-web-input messages=\(record.messages.count) chars=\(record.messages.reduce(0) { $0 + $1.content.count }) attachments=\(files); original images intentionally omitted in-memory")
            benchmark(controller, id: record.id, messages: record.messages, search: record.isSearchEnabled, label: "real-record-web")
        }
        benchmark(controller, id: UUID(), messages: messages, search: false, label: "synthetic-web")
        if let record {
            benchmark(controller, id: record.id, messages: record.messages, search: record.isSearchEnabled, label: "real-record-web-warm")
            benchmark(controller, id: UUID(), messages: messages, search: false, label: "synthetic-web-warm")
        }
        check(number(web, "document.querySelectorAll('[data-message-id]').length") == 30, "all logical messages rendered")
        check(number(web, "document.querySelector('.send-button').getBoundingClientRect().width") == 25, "fixed native-size send button")
        check(bool(web, "getComputedStyle(document.querySelector('.user-bubble')).backgroundColor === 'rgb(246, 246, 246)' && getComputedStyle(document.querySelector('#composer-input')).fontSize === '14px'"), "existing bubble and composer styling")
        check(bool(web, "!!document.querySelector('.markdown pre code')"), "code block Markdown")
        waitJS(web, "[...document.querySelectorAll('.markdown pre code span[style]')].some(n=>n.style.color && n.style.color !== 'inherit')", label: "local syntax highlighting")

        // The DOM nodes and reading position survive history and panel reveals.
        js(web, "window.retainedTranscript = document.querySelector('#transcript'); window.retainedFirst = document.querySelector('[data-message-id]');")
        input(web, selector: "#composer-input", value: "Unsent draft")
        wait("draft bridge") { model.draft == "Unsent draft" }
        command(web, window: window, key: "h", keyCode: 4)
        waitJS(web, "document.querySelector('.chat-surface').inert && document.activeElement.id === 'history-search'", label: "history focus and hidden composer")
        command(web, window: window, key: "h", keyCode: 4)
        waitJS(web, "!document.querySelector('.chat-surface').inert && document.activeElement.id === 'composer-input'", label: "composer focus")
        check(bool(web, "document.querySelector('#composer-input').value === 'Unsent draft' && window.retainedTranscript === document.querySelector('#transcript') && window.retainedFirst === document.querySelector('[data-message-id]')"), "draft and DOM retention")
        for showHistory in [false, true] {
            if showHistory { model.toggleHistory(); waitJS(web, "document.activeElement.id === 'history-search'", label: "history before reveal") }
            controller.hidden(); window.orderOut(nil)
            let started = Date()
            window.orderBack(nil)
            controller.presented(context: .empty, reset: false, commandHeld: true)
            let expected = showHistory ? "history-search" : "composer-input"
            waitJS(web, "document.activeElement.id === '\(expected)'", label: "reopen focus")
            print("web-reveal-\(showHistory ? "history" : "chat")=\(Int(Date().timeIntervalSince(started) * 1000))ms")
        }
        model.toggleHistory()
        waitJS(web, "!document.querySelector('.chat-surface').inert", label: "return to chat")
        scroll(web, bottom: false)
        waitJS(web, "(() => { const s=getComputedStyle(document.querySelector('#transcript')); return parseFloat(s.getPropertyValue('--fade-top')) < .05 && parseFloat(s.getPropertyValue('--fade-bottom')) > .95 && s.maskImage.split('linear-gradient').length === 3 && (String(s.maskComposite).includes('exclude') || String(s.webkitMaskComposite).includes('xor')); })()", label: "progressive top scroll mask")
        let reading = number(web, "document.querySelector('#transcript').scrollTop")
        pump(0.2)
        check(abs(number(web, "document.querySelector('#transcript').scrollTop") - reading) < 2, "idle scroll position")
        check(visible(web, first: true), "actual first message visible")
        scroll(web, bottom: true)
        waitJS(web, "(() => { const s=getComputedStyle(document.querySelector('#transcript')); return parseFloat(s.getPropertyValue('--fade-top')) > .95 && parseFloat(s.getPropertyValue('--fade-bottom')) < .05; })()", label: "progressive bottom scroll mask")
        check(visible(web, first: false), "actual last message visible")
        rubberBandingDoesNotClamp(web)

        // Inline editing/cancel preserve the native message.
        click(web, ".user .action[aria-label='Edit message']")
        waitJS(web, "document.activeElement.classList.contains('message-editor')", label: "inline editor focus")
        input(web, selector: ".message-editor", value: "Changed locally")
        key(web, selector: ".message-editor", key: "Escape")
        wait("discard edit") { model.editingID == nil }
        check(model.chat.messages.first?.content == messages.first?.content, "discard preserves original")
        // No API key/configuration leaks into DTOs, and no arbitrary bridge action.
        let encoded = String(data: try! JSONEncoder().encode(QuickChatWebControls(model)), encoding: .utf8)!
        check(!encoded.contains("APIKey") && !encoded.contains("apiKey") && !encoded.contains("systemPrompt"), "explicit public DTO")
        check(bool(web, "await window.webkit.messageHandlers.superChat.postMessage({type:'readFile',value:'/etc/passwd'}).then(()=>false,()=>true)", async: true), "unknown native capability rejected")
        check(bool(web, "await fetch('https://example.invalid/blocked').then(()=>false,()=>true)", async: true), "WebKit CSP blocks network")
        let previousDraft = model.draft
        check(bool(web, "await window.webkit.messageHandlers.superChat.postMessage({type:'draft',conversationID:'00000000-0000-0000-0000-000000000000',text:'stale'}).then(()=>false,()=>true)", async: true), "stale conversation rejected")
        check(model.draft == previousDraft, "stale action did not mutate draft")

        // Mock the actual provider client, including live Markdown, queue cancel,
        // authoritative completion and pinning while reading older messages.
        streaming(controller, messages: messages)
        editAndQueueActions(controller)
        shortResponsePosition(controller, messages: messages)
        attachmentActions(controller)
        historyDeleteUndo(controller)
        firstMessageDoesNotAnimate(controller)
        print("Quick Chat React/WebKit tests passed")
    }

    static func rubberBandingDoesNotClamp(_ web: WKWebView) {
        for top in [true, false] {
            scroll(web, bottom: !top)
            // Simulate the out-of-range scrollTop values WebKit reports during
            // trackpad bounce, without posting input events to the user's desktop.
            js(web, """
                (() => {
                  const viewport = document.querySelector('#transcript');
                  window.elasticScrollWrites = 0;
                  Object.defineProperty(viewport, 'scrollTop', { configurable: true,
                    get: () => \(top ? "-24" : "viewport.scrollHeight - viewport.clientHeight + 24"),
                    set: () => { window.elasticScrollWrites++; }
                  });
                  viewport.dispatchEvent(new Event('scroll'));
                  window.elasticProbe = document.createElement('div');
                  window.elasticProbe.style.height = '8px';
                  document.querySelector('.transcript-content').prepend(window.elasticProbe);
                  return true;
                })()
                """)
            pump(0.25)
            check(number(web, "window.elasticScrollWrites") == 0, "layout and scroll settling leave \(top ? "top" : "bottom") rubber-banding alone")
            js(web, """
                (() => {
                  const viewport = document.querySelector('#transcript');
                  delete viewport.scrollTop;
                  window.elasticProbe.remove();
                  viewport.dispatchEvent(new Event('scroll'));
                  return true;
                })()
                """)
            settle(web)
        }
    }

    static func benchmark(_ controller: QuickChatWebController, id: UUID, messages: [ChatMessage], search: Bool, label: String) {
        let model = controller.model, web = controller.webView!
        model.history.upsert(id: id, messages: messages, isSearchEnabled: search)
        model.toggleHistory()
        waitJS(web, "document.querySelector('.history-row') !== null", label: "history result")
        let started = Date()
        // Select the real React history row; native load and IPC are timed too.
        js(web, "document.getElementById('history-\(id.uuidString)').click()")
        waitJS(web, "document.querySelectorAll('[data-message-id]').length === \(messages.count) && !document.querySelector('.chat-surface').inert", label: "loaded transcript")
        let first = Int(Date().timeIntervalSince(started) * 1000)
        settle(web)
        print("\(label) first-layout=\(first)ms settled=\(Int(Date().timeIntervalSince(started) * 1000))ms nodes=\(Int(number(web, "document.querySelectorAll('*').length"))) height=\(Int(number(web, "document.querySelector('#transcript').scrollHeight")))")
        check(model.chat.messages.map(\.id) == messages.map(\.id), "loaded message identity")
        check(visible(web, first: false), "latest message visible after load")
    }

    static func streaming(_ controller: QuickChatWebController, messages: [ChatMessage]) {
        let model = controller.model, web = controller.webView!
        model.preferences.provider = .openAI
        model.preferences.setAPIKey("dummy-test-key", for: .openAI)
        model.preferences.setModelID("gpt-5.6-luna", for: .openAI)
        model.preferences.isSearchToolEnabled = true
        model.presented(context: .empty, reset: false, commandHeld: true)
        check(!model.searchVisible, "opening Command chord is ignored")
        model.updateCommand(false); model.updateCommand(true)
        check(model.searchVisible, "fresh Command previews search")
        model.updateCommand(false)
        model.preferences.isSearchToolEnabled = false
        for away in [false, true] {
            let released = OSAllocatedUnfairLock(initialState: false)
            BlockNetwork.arm { loader in
                loader.startSSE()
                loader.send(sse("response.output_text.delta", ["delta": "**Live** Unicode 👋\n\n```tsx\nconst value = 1"]))
                while !released.withLock({ $0 }) { usleep(10_000) }
                let final = "**Live** Unicode 👋\n\n```tsx\n" + (1...80).map { "const value\($0) = \($0)" }.joined(separator: "\n") + "\n```\n\nFinished."
                loader.send(sse("response.completed", ["response": [
                    "output": [["type": "message", "content": [["type": "output_text", "text": final]]]],
                    "usage": ["output_tokens": 30, "output_tokens_details": ["reasoning_tokens": 0]],
                ]]))
                loader.finish()
            }
            input(web, selector: "#composer-input", value: "A new prompt")
            key(web, selector: "#composer-input", key: "Enter")
            waitJS(web, "[...document.querySelectorAll('.user-stack')].at(-1)?.classList.contains('entering')", label: "new user message entrance")
            check(bool(web, "(() => { const stack=[...document.querySelectorAll('.user-stack')].at(-1); const animation=stack.getAnimations()[0]; const timing=animation?.effect.getTiming(); const first=new DOMMatrix(animation?.effect.getKeyframes()[0]?.transform); return timing?.duration===450 && Math.abs(first.e+100)<.01 && getComputedStyle(stack).animationTimingFunction==='cubic-bezier(0.19, 1, 0.22, 1)'; })()"), "user message entrance matches the submission scroll timing")
            wait("live provider delta", timeout: 6) { model.chat.streamingAssistant?.displayedMessage.content.contains("const value") == true }
            waitJS(web, "[...document.querySelectorAll('.markdown [data-streamdown=strong]')].some(n=>n.textContent==='Live' && Number(getComputedStyle(n).fontWeight)>=600)", label: "Markdown before completion")
            wait("new user message scrolls just below the first-message inset") { userAtSubmissionInset(web) }
            check(number(web, "parseFloat(getComputedStyle(document.querySelector('.transcript-content')).getPropertyValue('--response-room'))") > 20, "streaming reserves room below the submitted message")
            check(bool(web, "[...document.querySelectorAll('.code-copy')].at(-1).disabled"), "incomplete code cannot be copied")
            check(bool(web, "window.retainedFirst === document.querySelector('[data-message-id]')"), "stream updates preserve earlier DOM")
            if away { scroll(web, bottom: false) }
            input(web, selector: "#composer-input", value: "Queued prompt")
            key(web, selector: "#composer-input", key: "Enter")
            wait("queue armed") { model.queued }
            input(web, selector: "#composer-input", value: "Edited queue")
            wait("queue cancelled by editing") { !model.queued }
            released.withLock { $0 = true }
            wait("stream complete", timeout: 6) { !model.chat.isGenerating }
            waitJS(web, "[...document.querySelectorAll('.markdown')].at(-1).textContent.includes('Finished.')", label: "authoritative final answer")
            waitJS(web, "parseFloat(getComputedStyle(document.querySelector('.transcript-content')).getPropertyValue('--response-room')) < 1", label: "completion removes temporary response room")
            check(bool(web, "![...document.querySelectorAll('.code-copy')].at(-1).disabled"), "finished code can be copied")
            checkCodeClipping(web)
            waitForSharpActions(web)
            settle(web)
            check(visible(web, first: away), away ? "reading position preserved on completion" : "bottom follows completion")
            if !away {
                check(number(web, "document.querySelector('#transcript').scrollHeight - document.querySelector('#transcript').clientHeight - document.querySelector('#transcript').scrollTop") <= 24, "completion follows the actual end of a tall code block")
            }
        }
        BlockNetwork.disarm()
        let hostile = ChatMessage(role: .assistant, content: "<script>window.injected=true</script>\n\n[unsafe](javascript:alert(1))\n\n<iframe src='https://example.invalid'></iframe>\n\n**Safe**\n\n| A | B |\n|---|---|\n| one | two |\n\n$$x^2$$\n\n```Math\nx^2\n```")
        model.chat.loadConversation(id: UUID(), messages: [messages[0], hostile], isSearchEnabled: false)
        waitJS(web, "document.querySelector('.markdown [data-streamdown=strong]')?.textContent === 'Safe'", label: "sanitized Markdown")
        check(bool(web, "!window.injected && !document.querySelector('.markdown iframe, .markdown script, .markdown a[href^=javascript]')"), "untrusted HTML and URLs removed")
        waitJS(web, "!!document.querySelector('.markdown table') && document.querySelectorAll('.katex').length === 2", label: "table, math and mixed-case math fence rendering")
    }

    static func historyDeleteUndo(_ controller: QuickChatWebController) {
        let model = controller.model, web = controller.webView!
        model.toggleHistory()
        waitJS(web, "document.activeElement.id === 'history-search'", label: "history deletion focus")
        let count = model.history.conversations.count
        key(web, selector: "#history-search", key: "Backspace")
        wait("history delete") { model.history.conversations.count == count - 1 }
        key(web, selector: "#history-search", key: "z", command: true)
        wait("history delete undo") { model.history.conversations.count == count }
    }

    static func waitForSharpActions(_ web: WKWebView) {
        waitJS(web, """
            (() => {
              const bar = [...document.querySelectorAll('.assistant-actions')].at(-1);
              const buttons = [...(bar?.querySelectorAll('.action') ?? [])];
              return buttons.length > 0 && buttons.every(button => {
                const style = getComputedStyle(button);
                return !button.getAnimations().length && style.filter === 'none' &&
                  style.transform === 'none' && style.opacity === '1';
              });
            })()
            """, label: "fresh response actions release their blur animation layers")
    }

    static func editAndQueueActions(_ controller: QuickChatWebController) {
        let model = controller.model, web = controller.webView!
        respondOnce("Edited reply")
        click(web, ".user .action[aria-label='Edit message']")
        waitJS(web, "!!document.querySelector('.message-editor')", label: "edit submission field")
        input(web, selector: ".message-editor", value: "Edited prompt")
        key(web, selector: ".message-editor", key: "Enter")
        wait("edit submitted", timeout: 6) { !model.chat.isGenerating && model.chat.messages.last?.content == "Edited reply" }
        check(model.chat.messages.first?.content == "Edited prompt", "edited user turn replaced")
        respondOnce("Regenerated reply")
        waitJS(web, "!!document.querySelector('.assistant-actions [aria-label=Regenerate]')", label: "regenerate action")
        click(web, ".assistant-actions [aria-label=Regenerate]")
        wait("regenerated reply", timeout: 6) { !model.chat.isGenerating && model.chat.messages.last?.content == "Regenerated reply" }
        waitForSharpActions(web)

        let released = OSAllocatedUnfairLock(initialState: false)
        let started = OSAllocatedUnfairLock(initialState: false)
        BlockNetwork.arm { loader in
            loader.startSSE()
            started.withLock { $0 = true }
            while !released.withLock({ $0 }) { usleep(10_000) }
            complete(loader, text: "First reply")
        }
        input(web, selector: "#composer-input", value: "Start generation")
        key(web, selector: "#composer-input", key: "Enter")
        input(web, selector: "#composer-input", value: "Typed after send")
        wait("new draft after send") { model.chat.isGenerating && model.draft == "Typed after send" }
        pump(0.1)
        check(bool(web, "document.querySelector('#composer-input').value === 'Typed after send'"), "send acknowledgement preserves newer typing")
        wait("held transport ready") { started.withLock { $0 } }
        scroll(web, bottom: true)
        waitJS(web, "[...document.querySelectorAll('.activity-text')].at(-1)?.value.startsWith('Preparing for ')", label: "live Scritto status")
        js(web, "(() => { const header=[...document.querySelectorAll('.activity-header')].at(-1); if (header.getAttribute('aria-expanded') !== 'true') header.click(); return true; })()")
        waitJS(web, "!![...document.querySelectorAll('.activity-panel')].at(-1)?.querySelector('.activity-placeholder .spinner')", label: "Preparing activity opens")
        check(number(web, "[...document.querySelectorAll('.activity-placeholder .spinner')].at(-1)?.getBoundingClientRect().width") == 13, "Preparing uses the smaller activity spinner")
        js(web, "[...document.querySelectorAll('.activity-header')].at(-1).click()")
        waitJS(web, "[...document.querySelectorAll('.activity-header')].at(-1)?.getAttribute('aria-expanded') === 'false' && ![...document.querySelectorAll('.activity-panel')].at(-1)?.querySelector('.activity-steps')", label: "Preparing activity collapses")
        js(web, "[...document.querySelectorAll('.activity-header')].at(-1).click()")
        waitJS(web, "[...document.querySelectorAll('.activity-header')].at(-1)?.getAttribute('aria-expanded') === 'true' && !![...document.querySelectorAll('.activity-panel')].at(-1)?.querySelector('.activity-placeholder .spinner')", label: "Preparing activity expands")
        js(web, """
            (() => {
              window.workText = [...document.querySelectorAll('.activity-text')].at(-1);
              window.initialWorkText = window.workText.value;
              window.workRolls = [];
              window.workText.addEventListener('scrittochange', event => {
                if (event.detail.phase === 'after') window.workRolls.push({
                  value: event.target.value, animated: event.detail.animate,
                  durations: event.target.shadowRoot.getAnimations().map(animation => animation.effect.getTiming().duration)
                });
              });
              return true;
            })()
            """)
        check(bool(web, "window.workText.transition.duration === 550 && window.workText.trend === 0 && !window.workText.bounce && window.workText.edgeFade === 'auto' && window.workText.respectMotionPreference"), "Scritto uses its default animation settings")
        waitJS(web, "window.workRolls.some(roll => roll.value !== window.initialWorkText)", label: "elapsed time rolls on a timer tick")
        check(bool(web, "window.workRolls.some(roll => matchMedia('(prefers-reduced-motion: reduce)').matches ? !roll.animated : roll.animated && roll.durations.includes(550))"), "visible elapsed glyphs animate, respecting reduced motion")
        model.preferences.setSearchAPIKey("dummy-search-key", for: .firecrawl)
        model.preferences.isSearchToolEnabled = true
        model.updateCommand(false); model.updateCommand(true)
        key(web, selector: "#composer-input", key: "Enter", command: true)
        wait("search queue armed") { model.queued }
        waitJS(web, "document.querySelector('.send-button .spinner')?.querySelectorAll('path').length === 8", label: "custom queued-send spinner")
        check(bool(web, "(() => { const button=document.querySelector('.send-button'); const spinner=button.querySelector('.spinner'); const style=getComputedStyle(spinner); return button.getBoundingClientRect().width===25 && style.width==='14px' && style.height==='14px' && style.color==='rgb(255, 255, 255)'; })()"), "send spinner is larger and color-inverted without resizing its button")
        // The first request has already consumed its mocked transport. Arm the
        // second before releasing completion, so the queue cannot hit a network.
        respondOnce("Queued reply")
        released.withLock { $0 = true }
        wait("queued send completed", timeout: 6) { !model.chat.isGenerating && model.chat.messages.last?.content == "Queued reply" }
        waitJS(web, "window.workText.isConnected && window.workText.value.startsWith('Answered in ')", label: "status changes in the same Scritto element")
        check(model.chat.isSearchEnabled, "Command-Enter intent survived queue flush")
        check(model.chat.messages.filter { $0.role == .user }.last?.content == "Typed after send", "queued content preserved")
        model.preferences.isSearchToolEnabled = false
        model.updateCommand(false)
        let stopped = OSAllocatedUnfairLock(initialState: false)
        BlockNetwork.arm { loader in
            loader.startSSE()
            loader.send(sse("response.output_text.delta", ["delta": "Partial reply"]))
            while !stopped.withLock({ $0 }) { usleep(10_000) }
        }
        input(web, selector: "#composer-input", value: "Stop this response")
        key(web, selector: "#composer-input", key: "Enter")
        wait("partial reply", timeout: 6) { model.chat.streamingAssistant?.displayedMessage.content == "Partial reply" }
        waitJS(web, "document.querySelector('.send-button').getAttribute('aria-label') === 'Stop'", label: "stop button mode")
        click(web, ".send-button")
        wait("stop action") { !model.chat.isGenerating }
        stopped.withLock { $0 = true }
        check(model.chat.messages.last?.content == "Partial reply", "stop preserves received text")
        BlockNetwork.disarm()
    }

    static func shortResponsePosition(_ controller: QuickChatWebController, messages: [ChatMessage]) {
        let model = controller.model, web = controller.webView!
        model.chat.loadConversation(id: UUID(), messages: messages, isSearchEnabled: false)
        waitJS(web, "document.querySelectorAll('[data-message-id]').length === \(messages.count)", label: "short-response fixture")
        let released = OSAllocatedUnfairLock(initialState: false)
        BlockNetwork.arm { loader in
            loader.startSSE()
            while !released.withLock({ $0 }) { usleep(10_000) }
            complete(loader, text: "Short answer.")
        }
        input(web, selector: "#composer-input", value: "Give me a short answer")
        key(web, selector: "#composer-input", key: "Enter")
        wait("short response started") { model.chat.isGenerating }
        wait("short-response user reaches its inset") { userAtSubmissionInset(web) }
        check(number(web, "parseFloat(getComputedStyle(document.querySelector('.transcript-content')).getPropertyValue('--response-room'))") > 20, "short response reserves room while generating")
        released.withLock { $0 = true }
        wait("short response completed", timeout: 6) { !model.chat.isGenerating && model.chat.messages.last?.content == "Short answer." }
        wait("short completed response stays near the top") { userAtSubmissionInset(web) }
        check(number(web, "parseFloat(getComputedStyle(document.querySelector('.transcript-content')).getPropertyValue('--response-room'))") > 20, "short completed response keeps only its unused room")
        BlockNetwork.disarm()
    }

    static func firstMessageDoesNotAnimate(_ controller: QuickChatWebController) {
        let model = controller.model, web = controller.webView!
        if model.isShowingHistory { model.toggleHistory() }
        model.newChat(showsNotice: false)
        let released = OSAllocatedUnfairLock(initialState: false)
        BlockNetwork.arm { loader in
            loader.startSSE()
            while !released.withLock({ $0 }) { usleep(10_000) }
            complete(loader, text: "First reply.")
        }
        input(web, selector: "#composer-input", value: "First prompt")
        key(web, selector: "#composer-input", key: "Enter")
        wait("first fresh message rendered") { model.chat.isGenerating && model.chat.messages.first?.content == "First prompt" }
        waitJS(web, "document.querySelectorAll('.message.user').length === 1", label: "first fresh user message")
        check(bool(web, "!document.querySelector('.user-stack').classList.contains('entering') && !document.querySelector('.user-stack').getAnimations().length"), "first fresh user message has no entrance motion")
        released.withLock { $0 = true }
        wait("first response completed", timeout: 6) { !model.chat.isGenerating }
        BlockNetwork.disarm()
    }

    static func userAtSubmissionInset(_ web: WKWebView) -> Bool {
        bool(web, "(() => { const viewport=document.querySelector('#transcript').getBoundingClientRect(); const content=document.querySelector('.transcript-content'); const user=[...document.querySelectorAll('.message.user')].at(-1).getBoundingClientRect(); return Math.abs(user.top-viewport.top-parseFloat(getComputedStyle(content).paddingTop)-8)<2; })()")
    }

    static func attachmentActions(_ controller: QuickChatWebController) {
        let model = controller.model, web = controller.webView!
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.systemBlue.setFill(); rect.fill(); return true
        }
        check(pasteboard.writeObjects([image]) && model.pasteAttachments(from: pasteboard), "private image paste")
        wait("native thumbnail") { model.attachments.first?.previewThumbnailData != nil }
        waitJS(web, "document.querySelector('.attachments.composer img')?.naturalWidth > 0", label: "thumbnail over restricted scheme")
        check(number(web, "document.querySelector('.attachments.composer .attachment-tile').offsetWidth") == 88, "88px attachment layout beneath entrance animation")
        js(web, "document.querySelector('.attachments.composer .attachment-wrap').dispatchEvent(new MouseEvent('auxclick',{button:1,bubbles:true,cancelable:true}))")
        wait("middle-click removal") { model.attachments.isEmpty }
        waitJS(web, "!document.querySelector('.attachments.composer')", label: "animated attachment removal")
        let file = ChatAttachment(filename: "Only.txt", isImage: false)
        let turn = ChatMessage(role: .user, attachments: [file])
        model.chat.loadConversation(id: UUID(), messages: [turn], isSearchEnabled: false)
        waitJS(web, "document.querySelector('[data-message-id]')?.dataset.messageId === '\(turn.id.uuidString)'", label: "attachment-only turn")
        click(web, ".user .action[aria-label='Edit message']")
        wait("attachment-only edit") { model.editingID == turn.id }
        check(model.editedText.isEmpty && model.editedAttachments.map(\.id) == [file.id], "attachment-only edit retains files")
        waitJS(web, "!!document.querySelector('.message-editor')", label: "attachment-only editor rendered")
        key(web, selector: ".message-editor", key: "Escape")
        wait("cancel attachment edit") { model.editingID == nil }
    }

    static func respondOnce(_ text: String) {
        BlockNetwork.arm { loader in loader.startSSE(); complete(loader, text: text) }
    }
    nonisolated static func complete(_ loader: BlockNetwork, text: String) {
        loader.send(sse("response.completed", ["response": [
            "output": [["type": "message", "content": [["type": "output_text", "text": text]]]],
            "usage": ["output_tokens": 8, "output_tokens_details": ["reasoning_tokens": 0]],
        ]]))
        loader.finish()
    }

    static func input(_ web: WKWebView, selector: String, value: String) {
        let literal = String(data: try! JSONEncoder().encode(value), encoding: .utf8)!
        js(web, "const el = document.querySelector('\(selector)'); const prototype = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype; Object.getOwnPropertyDescriptor(prototype,'value').set.call(el,\(literal)); el.dispatchEvent(new Event('input',{bubbles:true}));")
    }
    static func key(_ web: WKWebView, selector: String, key: String, command: Bool = false) {
        js(web, "document.querySelector('\(selector)').dispatchEvent(new KeyboardEvent('keydown',{key:'\(key)',bubbles:true,cancelable:true,metaKey:\(command)}));")
    }
    static func click(_ web: WKWebView, _ selector: String) {
        let literal = String(data: try! JSONEncoder().encode(selector), encoding: .utf8)!
        js(web, "document.querySelector(\(literal)).click()")
    }
    static func command(_ web: QuickChatWKWebView, window: NSWindow, key: String, keyCode: UInt16) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                    context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode)!
        check(web.performKeyEquivalent(with: event), "native Command-\(key)")
    }
    static func scroll(_ web: WKWebView, bottom: Bool) {
        js(web, "const s=document.querySelector('#transcript'); s.scrollTop=\(bottom ? "s.scrollHeight" : "0"); s.dispatchEvent(new Event('scroll')); ")
        settle(web)
    }
    static func visible(_ web: WKWebView, first: Bool) -> Bool {
        bool(web, "(()=>{const s=document.querySelector('#transcript').getBoundingClientRect();const r=[...document.querySelectorAll('[data-message-id]')].at(\(first ? "0" : "-1")).getBoundingClientRect();return r.bottom>s.top+1 && r.top<s.bottom-1;})()")
    }
    static func settle(_ web: WKWebView) {
        var previous = "", frames = 0
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let current = js(web, "document.querySelector('#transcript').scrollHeight + ':' + document.querySelector('#transcript').scrollTop") as? String ?? ""
            frames = current == previous ? frames + 1 : 0
            if frames >= 5 { return }
            previous = current
            pump(0.016)
        }
        fail("transcript did not settle")
    }
    static func waitJS(_ web: WKWebView, _ script: String, label: String) {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline { if bool(web, script) { return }; pump(0.01) }
        print("DOM diagnostic \(label): \(js(web, "JSON.stringify({text:document.body.innerText.slice(-700),messages:document.querySelectorAll('[data-message-id]').length,html:document.querySelectorAll('.markdown').length})") ?? "nil")")
        fail("timed out: \(label)")
    }
    static func bool(_ web: WKWebView, _ script: String, async: Bool = false) -> Bool { js(web, script, async: async) as? Bool ?? false }
    static func number(_ web: WKWebView, _ script: String) -> Double { (js(web, script) as? NSNumber)?.doubleValue ?? -1 }
    @discardableResult
    static func js(_ web: WKWebView, _ script: String, async: Bool = false) -> Any? {
        var result: Any?, error: Error?, done = false
        if async {
            web.callAsyncJavaScript("return \(script)", arguments: [:], in: nil, in: .page) { response in
                switch response { case .success(let value): result = value; case .failure(let failure): error = failure }
                done = true
            }
        } else {
            let statements = script.hasPrefix("const ") || script.hasPrefix("window.retainedTranscript =")
            web.evaluateJavaScript("(()=>{\(statements ? script : "return " + script)})()") { value, failure in result = value; error = failure; done = true }
        }
        wait("JavaScript response", timeout: 8) { done }
        if let error { fail("JavaScript: \(error)") }
        return result
    }
    static func wait(_ label: String, timeout: TimeInterval = 4, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if condition() { return }; pump(0.01) }
        fail("timed out: \(label)")
    }
    static func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    static func check(_ condition: Bool, _ label: String) { if !condition { fail(label) } }
    static func fail(_ message: String) -> Never { print("BLOCKER: \(message)"); exit(2) }
    nonisolated static func sse(_ type: String, _ extra: [String: Any]) -> Data {
        var object = extra; object["type"] = type
        return Data("data: ".utf8) + (try! JSONSerialization.data(withJSONObject: object)) + Data("\n\n".utf8)
    }
}
