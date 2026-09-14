import AppKit
import Combine
import Observation
import WebKit

@MainActor
final class QuickChatWebController: NSViewController, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    let model = QuickChatWebModel()
    private(set) var webView: QuickChatWKWebView!
    private(set) var isReady = false
    private(set) var lastRenderMilliseconds: Double?
    private let resources: QuickChatWebResources
    private let copyPasteboard: NSPasteboard
    private var preferenceObservation: AnyCancellable?
    private var lastMessages: [UUID: QuickChatWebMessage] = [:]
    private var lastControls: QuickChatWebControls?
    private var lastConversationID: UUID?
    private var lastOrder: [UUID] = []
    private var sequence = 0
    private var updateScheduled = false
    private var sending = false
    private var dirty = false
    private var modifierMonitor: Any?
    private var pageGeneration = 0
    private let encoder = JSONEncoder()

    init(resourceRoot: URL? = nil, copyPasteboard: NSPasteboard = .general) {
        let root = resourceRoot ?? Bundle.main.resourceURL!.appendingPathComponent("QuickChatWeb", isDirectory: true)
        resources = QuickChatWebResources(root: root)
        self.copyPasteboard = copyPasteboard
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(resources, forURLScheme: "super-chat")
        // A weak proxy avoids WKUserContentController retaining its owner.
        configuration.userContentController.addScriptMessageHandler(WeakQuickChatWebBridge(self), contentWorld: .page, name: "superChat")
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = QuickChatWKWebView(frame: NSRect(origin: .zero, size: EmptyRectangleOverlay.size), configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.onShortcut = { [weak self] key in self?.shortcut(key) ?? false }
        webView.onPasteAttachments = { [weak self] pasteboard in self?.model.pasteAttachments(from: pasteboard) ?? false }
        #if DEBUG
        webView.isInspectable = true
        #endif
        view = webView
        preferenceObservation = model.preferences.objectWillChange.sink { [weak self] in self?.scheduleUpdate() }
        modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, self.webView.window?.isKeyWindow == true, self.webView.window?.isVisible == true else { return event }
            self.model.updateCommand(event.modifierFlags.contains(.command))
            return event
        }
        loadPage()
        update()
    }

    deinit {
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
    }

    func presented(context: QuickChatCapturedPromptContext, reset: Bool, commandHeld: Bool) {
        _ = view
        model.presented(context: context, reset: reset, commandHeld: commandHeld)
        webView.window?.makeFirstResponder(webView)
    }

    func hidden() { model.hidden() }

    private func loadPage() {
        pageGeneration &+= 1
        isReady = false
        sending = false
        clearPublicationCache()
        webView.load(URLRequest(url: QuickChatWebResources.origin))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        HotkeyLogger.log("Quick Chat WebKit process restarted; restoring native state")
        loadPage()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Navigation is never used for message actions, file access or links.
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true
            && navigationAction.request.url == QuickChatWebResources.origin ? .allow : .cancel)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "super-chat",
              message.frameInfo.securityOrigin.host == "app",
              let data = try? JSONSerialization.data(withJSONObject: message.body), data.count <= 1_048_576,
              let action = try? JSONDecoder().decode(QuickChatWebAction.self, from: data) else {
            replyHandler(nil, "Invalid Quick Chat action"); return
        }
        if action.type == .ready || action.type == .resync {
            isReady = true
            clearPublicationCache()
            scheduleUpdate()
        } else if action.type == .rendered {
            if action.conversationID == model.chat.conversationID, let ms = action.milliseconds, ms.isFinite, ms >= 0 {
                lastRenderMilliseconds = ms
                HotkeyLogger.log("perf.ui.web.transcript.render ms=\(Int(ms.rounded())) messages=\(model.chat.messages.count)")
            }
        } else {
            guard webView.window?.isVisible == true,
                  action.conversationID == model.chat.conversationID else {
                replyHandler(nil, "This chat is no longer active"); return
            }
            guard perform(action) else {
                replyHandler(nil, "This action is no longer available"); return
            }
        }
        replyHandler(["ok": true], nil)
    }

    private func perform(_ action: QuickChatWebAction) -> Bool {
        switch action.type {
        case .draft: model.updateDraft(action.text ?? "", revision: action.revision)
        case .submit: model.submit(text: action.text ?? model.draft, requestsSearch: action.command == true, revision: action.revision)
        case .escape: model.escape()
        case .newChat: model.newChat()
        case .history: model.toggleHistory()
        case .historySearch: model.historySearch = action.text ?? ""
        case .selectHistory:
            if model.filteredHistory.contains(where: { $0.id == action.id }) { model.selectedHistoryID = action.id }
        case .openHistory: if let id = action.id { model.loadConversation(id) }
        case .deleteHistory: if let id = action.id { model.deleteHistory(id) }
        case .undoDelete: model.undoHistoryDelete()
        case .beginEdit: if let id = action.id { model.beginEdit(id) }
        case .editText: if model.editingID == action.id { model.editedText = action.text ?? "" }
        case .cancelEdit: model.cancelEdit()
        case .submitEdit: if let id = action.id { model.submitEdit(id, text: action.text ?? "") }
        case .regenerate: if let id = action.id { model.regenerate(id) }
        case .copy:
            guard !model.isShowingHistory, let id = action.id else { return false }
            return model.chat.copyMessage(id, pasteboard: copyPasteboard)
        case .copyCode:
            guard let id = action.id, let text = action.text, !text.isEmpty,
                  !model.isShowingHistory,
                  model.chat.messages.contains(where: { $0.id == id && $0.role == .assistant && !$0.isStreaming }) else { return false }
            copyPasteboard.clearContents()
            return copyPasteboard.setString(text, forType: .string)
        case .branch: HotkeyLogger.log("branch action tapped (not wired)")
        case .attach: model.chooseAttachments(in: webView.window)
        case .removeAttachment: if let id = action.id { model.removeAttachment(id, editing: action.editing == true) }
        case .previousPrompt: model.recallPrompt(previous: true)
        case .nextPrompt: model.recallPrompt(previous: false)
        case .provider:
            if let value = action.value.flatMap(QuickChatProvider.init(rawValue:)), value != model.preferences.provider { model.preferences.provider = value }
        case .model:
            if let value = action.value, model.preferences.modelsForCurrentProvider.contains(where: { $0.id == value }) {
                model.preferences.setModelID(value, for: model.preferences.provider)
            }
        case .effort:
            if let value = action.value.flatMap(QuickChatReasoningEffort.init(rawValue:)) { model.chat.setReasoningEffort(value) }
        case .openLink: if let value = action.value { model.openLink(value, command: action.command == true) }
        case .settings: model.onDismiss(); SettingsNavigation.shared.open(.quickChat)
        case .ready, .resync, .rendered: break
        }
        return true
    }

    private func shortcut(_ key: String) -> Bool {
        switch key {
        case "n": model.newChat()
        case "h": model.toggleHistory()
        case ",": model.onDismiss(); SettingsNavigation.shared.open(.quickChat)
        case "z" where model.isShowingHistory && model.canUndoDelete: model.undoHistoryDelete()
        default: return false
        }
        return true
    }

    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            self.update()
        }
    }

    private func clearPublicationCache() {
        lastConversationID = nil
        lastMessages = [:]
        lastControls = nil
        lastOrder = []
    }

    private func update() {
        model.reconcile()
        let (controls, messages, conversationID) = withObservationTracking {
            let controls = QuickChatWebControls(model)
            let live = model.chat.streamingAssistant?.displayedMessage
            let messages = model.chat.messages.map { live?.id == $0.id ? live! : $0 }
            _ = model.chat.restoredMessageIDs
            return (controls, messages, model.chat.conversationID)
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.scheduleUpdate() }
        }
        guard isReady else { return }
        guard !sending else { dirty = true; return }
        dirty = false
        resources.attachments = Dictionary((messages.flatMap(\.attachments) + model.attachments + model.editedAttachments)
            .map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let reset = lastConversationID != conversationID
        let order = messages.map(\.id)
        var patches: [QuickChatWebPacket.Patch] = []
        var current: [UUID: QuickChatWebMessage] = [:]
        for message in messages {
            let dto = QuickChatWebMessage(message, restored: model.chat.restoredMessageIDs.contains(message.id))
            current[dto.id] = dto
            guard reset || lastMessages[dto.id] != dto else { continue }
            if !reset, let previous = lastMessages[dto.id], dto.content.utf8.starts(with: previous.content.utf8) {
                var metadata = dto
                metadata.content = ""
                patches.append(.init(message: metadata,
                                     contentDelta: String(decoding: dto.content.utf8.dropFirst(previous.content.utf8.count), as: UTF8.self),
                                     baseLength: previous.content.utf16.count))
            } else {
                patches.append(.init(message: dto, contentDelta: nil, baseLength: nil))
            }
        }
        guard reset || controls != lastControls || !patches.isEmpty || order != lastOrder else { return }
        sequence &+= 1
        let packet = QuickChatWebPacket(sequence: sequence, reset: reset, conversationID: conversationID,
                                       order: order, messages: patches, controls: controls == lastControls && !reset ? nil : controls)
        guard let data = try? encoder.encode(packet), let object = try? JSONSerialization.jsonObject(with: data) else { return }
        lastMessages = current
        lastControls = controls
        lastConversationID = conversationID
        lastOrder = order
        sending = true
        let generation = pageGeneration
        // Structured arguments, never interpolated JavaScript/HTML.
        webView.callAsyncJavaScript("window.superChat.receive(packet)", arguments: ["packet": object], in: nil, in: .page) { [weak self] result in
            guard let self, self.pageGeneration == generation else { return }
            self.sending = false
            if case .failure(let error) = result {
                HotkeyLogger.log("Quick Chat renderer publication failed: \(error.localizedDescription)")
                self.clearPublicationCache()
            }
            if self.dirty { self.scheduleUpdate() }
        }
    }
}

@MainActor
private final class WeakQuickChatWebBridge: NSObject, WKScriptMessageHandlerWithReply {
    private weak var owner: QuickChatWebController?
    init(_ owner: QuickChatWebController) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let owner else { replyHandler(nil, "Quick Chat closed"); return }
        owner.userContentController(userContentController, didReceive: message, replyHandler: replyHandler)
    }
}

final class QuickChatWKWebView: WKWebView {
    var onShortcut: (String) -> Bool = { _ in false }
    var onPasteAttachments: (NSPasteboard) -> Bool = { _ in false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == .command, window?.isVisible == true, event.window === window {
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if onShortcut(key) { return true }
            if key == "v", onPasteAttachments(.general) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return .copy }
        return super.draggingEntered(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if onPasteAttachments(sender.draggingPasteboard) { return true }
        return super.performDragOperation(sender)
    }
}
