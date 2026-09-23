import AppKit
import ApplicationServices
import Combine
import SharedUI
import SwiftUI

@MainActor
final class TransformMenuController {
    private struct Session {
        let selectedText: String
        let targetApplication: NSRunningApplication
        let selection: SelectionIdentity
    }

    private struct SelectionIdentity {
        let focusedElement: AXUIElement?
        let selectedRange: CFRange?
        let selectedText: String?
    }

    private enum CaptureError: LocalizedError {
        case noTargetApplication
        case targetChanged
        case noSelectedText
        case clipboardBusy
        case copyEventFailed
        case clipboardChanged

        var errorDescription: String? {
            switch self {
            case .noTargetApplication: return "No target application is active."
            case .targetChanged: return "The active application changed."
            case .noSelectedText: return "Select some text first."
            case .clipboardBusy: return "The clipboard is busy."
            case .copyEventFailed: return "The selected text could not be copied."
            case .clipboardChanged: return "The clipboard changed during capture."
            }
        }
    }

    private static let copyTimeout: Duration = .seconds(1)
    private static let commandKeyCode = CGKeyCode(55)

    private let pasteboard: NSPasteboard
    private let snapshotWorker: any DictateClipboardSnapshotWorking
    private let mutationCoordinator: DictateClipboardMutationCoordinator
    private let textInserter: DictateTextInserter
    private let rateProvider: TransformCurrencyRateProvider

    private var generation: UInt64 = 0
    private var panel: TransformMenuPanel?
    private var captureTask: Task<Void, Never>?
    private var transformTask: Task<Void, Never>?
    private var isPreparingForTermination = false

    init(
        pasteboard: NSPasteboard = .general,
        snapshotWorker: (any DictateClipboardSnapshotWorking)? = nil,
        mutationCoordinator: DictateClipboardMutationCoordinator? = nil,
        textInserter: DictateTextInserter? = nil,
        rateProvider: TransformCurrencyRateProvider? = nil
    ) {
        let mutationCoordinator = mutationCoordinator ?? .shared
        self.pasteboard = pasteboard
        self.snapshotWorker = snapshotWorker ?? DictatePasteboardSnapshotWorker(
            pasteboardName: pasteboard.name.rawValue
        )
        self.mutationCoordinator = mutationCoordinator
        self.textInserter = textInserter ?? DictateTextInserter(
            restorationFailureHandler: { error in
                SuperLog.error("transform menu clipboard restoration failed", error: error)
            },
            log: { message in
                SuperLog.info("transform menu insertion; \(message)")
            },
            mutationCoordinator: mutationCoordinator
        )
        self.rateProvider = rateProvider ?? TransformCurrencyRateProvider()
    }

    func show() {
        guard !isPreparingForTermination else { return }
        if let panel {
            dismiss(panel: panel, invalidate: true)
            return
        }
        guard captureTask == nil, transformTask == nil else {
            NSSound.beep()
            return
        }
        guard let targetApplication = NSWorkspace.shared.frontmostApplication,
              targetApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            report(CaptureError.noTargetApplication)
            return
        }

        generation &+= 1
        let requestGeneration = generation
        captureTask = Task { [weak self] in
            guard let self else { return }
            defer {
                captureTask = nil
            }
            do {
                let session = try await captureSelection(from: targetApplication)
                guard generation == requestGeneration else { return }
                present(session: session, generation: requestGeneration)
            } catch is CancellationError {
                return
            } catch {
                guard generation == requestGeneration else { return }
                report(error)
            }
        }
    }

    func prepareForTermination() async -> Bool {
        isPreparingForTermination = true
        generation &+= 1
        if let panel {
            panel.dismissImmediately()
            self.panel = nil
        }
        if let captureTask {
            await captureTask.value
            self.captureTask = nil
        }
        transformTask?.cancel()
        if let transformTask {
            await transformTask.value
            self.transformTask = nil
        }
        return await textInserter.prepareForTermination()
    }

    func resumeAfterTerminationCancellation() {
        isPreparingForTermination = false
    }

    private func captureSelection(from targetApplication: NSRunningApplication) async throws -> Session {
        try await DictateTextInserter.waitForPhysicalModifierRelease(limit: .seconds(5))
        try await waitForShortcutKeyRelease()
        try validateTarget(targetApplication)
        if DictateAXElementResolver.enableManualAccessibility(
            for: targetApplication.processIdentifier
        ) {
            try await Task.sleep(for: .milliseconds(40))
            try validateTarget(targetApplication)
        }
        let selection = captureSelectionIdentity(in: targetApplication)
        if let selectedText = selection.selectedText, !selectedText.isEmpty {
            guard selectionIsValid(selection, in: targetApplication) else {
                throw CaptureError.targetChanged
            }
            return Session(
                selectedText: selectedText,
                targetApplication: targetApplication,
                selection: selection
            )
        }
        let selectedText = try await captureSelectionUsingClipboard(
            from: targetApplication
        )
        return Session(
            selectedText: selectedText,
            targetApplication: targetApplication,
            selection: selection
        )
    }

    private func present(session: Session, generation: UInt64) {
        let model = TransformMenuViewModel(
            onSelect: { [weak self] action in
                self?.perform(action, in: session, generation: generation)
            },
            onCancel: { [weak self] in
                self?.cancel(generation: generation)
            }
        )
        let hostingView = NSHostingView(
            rootView: TransformMenuView(model: model)
                .frame(
                    width: TransformMenuView.width,
                    height: TransformMenuView.maximumHeight,
                    alignment: .top
                )
        )
        CursorPillChrome.configureShadow(
            hostingView,
            opacity: 0.13,
            radius: 3
        )

        let cursor = NSEvent.mouseLocation
        let screenFrame = NSScreen.screens.first(where: { $0.frame.contains(cursor) })?.frame
            ?? NSScreen.main?.frame
            ?? CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let panel = TransformMenuPanel(
            hostedView: hostingView,
            contentSize: CGSize(
                width: TransformMenuView.width,
                height: TransformMenuView.maximumHeight
            ),
            cursor: cursor,
            screenFrame: screenFrame,
            model: model
        )
        self.panel = panel
        panel.present()
        panel.makeKey()
        DispatchQueue.main.async { [weak panel, weak model] in
            panel?.makeKey()
            model?.requestSearchFocus()
        }
    }

    private func perform(
        _ action: TransformMenuAction,
        in session: Session,
        generation requestGeneration: UInt64
    ) {
        guard generation == requestGeneration, transformTask == nil else { return }
        let dismissingPanel = panel
        panel = nil

        transformTask = Task { [weak self] in
            guard let self else { return }
            defer {
                transformTask = nil
            }
            do {
                if let dismissingPanel {
                    await dismissingPanel.dismissAndOrderOut()
                }
                await Task.yield()
                let rates = action == .convertToGBP
                    ? try await rateProvider.gbpRates()
                    : [:]
                let output = try TransformTextProcessor.transform(
                    session.selectedText,
                    using: action,
                    gbpRates: rates
                )
                try Task.checkCancellation()
                guard generation == requestGeneration else { return }
                try await waitForSelection(
                    session.selection,
                    in: session.targetApplication
                )
                let outcome = try await textInserter.insert(
                    output,
                    keepInClipboard: false,
                    restoreClipboardOnFailure: true,
                    commit: { [weak self] in
                        guard let self, generation == requestGeneration else { return false }
                        return selectionIsValid(
                            session.selection,
                            in: session.targetApplication
                        )
                    },
                    beforePaste: { [weak self] in
                        guard let self, generation == requestGeneration else { return false }
                        return selectionIsValid(
                            session.selection,
                            in: session.targetApplication
                        )
                    }
                )
                switch outcome {
                case .inserted:
                    SuperLog.info("transform menu applied action=\(action.rawValue) characters=\(session.selectedText.count)")
                case .copiedToClipboard(let reason):
                    SuperLog.warning("transform menu could not replace selection; reason=\(reason.rawValue)")
                    NSSound.beep()
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == requestGeneration else { return }
                report(error)
            }
        }
    }

    private func cancel(generation requestGeneration: UInt64) {
        guard generation == requestGeneration else { return }
        generation &+= 1
        transformTask?.cancel()
        if let panel {
            dismiss(panel: panel, invalidate: false)
        }
    }

    private func dismiss(panel: TransformMenuPanel, invalidate: Bool) {
        if invalidate {
            generation &+= 1
        }
        if self.panel === panel {
            self.panel = nil
        }
        panel.beginDismissal()
    }

    private func validateTarget(_ application: NSRunningApplication) throws {
        guard !application.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier
                == application.processIdentifier else {
            throw CaptureError.targetChanged
        }
    }

    private func captureSelectionIdentity(
        in application: NSRunningApplication
    ) -> SelectionIdentity {
        guard let focusedElement = DictateAXElementResolver.focusedElement(),
              processID(of: focusedElement) == application.processIdentifier else {
            return SelectionIdentity(
                focusedElement: nil,
                selectedRange: nil,
                selectedText: nil
            )
        }
        return SelectionIdentity(
            focusedElement: focusedElement,
            selectedRange: selectedRange(of: focusedElement),
            selectedText: selectedText(of: focusedElement)
        )
    }

    private func selectionIsValid(
        _ selection: SelectionIdentity,
        in application: NSRunningApplication
    ) -> Bool {
        guard !application.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier
                == application.processIdentifier else { return false }
        guard let currentElement = DictateAXElementResolver.focusedElement(),
              processID(of: currentElement) == application.processIdentifier else { return false }
        if let expectedElement = selection.focusedElement,
           !CFEqual(expectedElement, currentElement) {
            return false
        }
        if let expectedRange = selection.selectedRange {
            guard let currentRange = selectedRange(of: currentElement),
                  currentRange.location == expectedRange.location,
                  currentRange.length == expectedRange.length else {
                return false
            }
        }
        if let expectedText = selection.selectedText,
           selectedText(of: currentElement) != expectedText {
            return false
        }
        return true
    }

    private func processID(of element: AXUIElement) -> pid_t? {
        var processID: pid_t = 0
        return AXUIElementGetPid(element, &processID) == .success ? processID : nil
    }

    private func stringAttribute(
        _ element: AXUIElement,
        _ attribute: CFString
    ) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func selectedRange(of element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        ) == .success,
        let value,
        CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        return AXValueGetValue(axValue, .cfRange, &range) ? range : nil
    }

    private func selectedText(of element: AXUIElement) -> String? {
        if let selected = stringAttribute(
            element,
            kAXSelectedTextAttribute as CFString
        ) {
            return selected
        }
        guard let range = selectedRange(of: element),
              range.location >= 0,
              range.length > 0,
              let value = stringAttribute(element, kAXValueAttribute as CFString) else {
            return nil
        }
        let string = value as NSString
        guard range.location <= string.length,
              range.length <= string.length - range.location else { return nil }
        return string.substring(
            with: NSRange(location: range.location, length: range.length)
        )
    }

    private func captureSelectionUsingClipboard(
        from application: NSRunningApplication
    ) async throws -> String {
        guard let transaction = try await mutationCoordinator.acquire(
            for: pasteboard.name,
            maximumAttempts: 100,
            retryDelay: .milliseconds(10)
        ) else {
            throw CaptureError.clipboardBusy
        }
        var endedTransaction = false
        defer {
            if !endedTransaction {
                mutationCoordinator.end(transaction)
            }
        }

        let originalChangeCount = pasteboard.changeCount
        let snapshot = try await snapshotWorker.capture(
            expectedChangeCount: originalChangeCount
        )
        try validateTarget(application)
        try postCommandC()
        let copiedChangeCount = try await waitForClipboardChange(
            after: originalChangeCount
        )
        let selectedText = pasteboard.string(forType: .string)
        let restoreResult = try await restoreCapturedClipboard(
            snapshot,
            expectedChangeCount: copiedChangeCount
        )
        switch restoreResult {
        case .restored(let restoredChangeCount):
            mutationCoordinator.end(
                transaction,
                finalOwnedChangeCount: restoredChangeCount
            )
            endedTransaction = true
        case .skippedBecauseClipboardChanged:
            throw CaptureError.clipboardChanged
        }
        try validateTarget(application)
        guard let selectedText, !selectedText.isEmpty else {
            throw CaptureError.noSelectedText
        }
        return selectedText
    }

    private func waitForClipboardChange(after originalChangeCount: Int) async throws -> Int {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.copyTimeout)
        while clock.now < deadline {
            let current = pasteboard.changeCount
            if current != originalChangeCount {
                return current
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CaptureError.noSelectedText
    }

    private func restoreCapturedClipboard(
        _ snapshot: DictateClipboardSnapshot,
        expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult {
        do {
            return try await restoreClipboardWithPreMutationRetries(
                worker: snapshotWorker,
                snapshot,
                expectedChangeCount: expectedChangeCount
            )
        } catch {
            guard pasteboard.changeCount == expectedChangeCount else {
                throw CaptureError.clipboardChanged
            }
            let fallback = DictateInProcessPasteboardSnapshotWorker(
                pasteboardName: pasteboard.name.rawValue
            )
            return try await fallback.restore(
                snapshot,
                ifCurrentChangeCount: expectedChangeCount
            )
        }
    }

    private func postCommandC() throws {
        let copyKeyCode = try DictateSemanticKeyResolver.shared.keyCode(for: "c")
        guard let source = CGEventSource(stateID: .privateState) else {
            throw CaptureError.copyEventFailed
        }
        source.localEventsSuppressionInterval = 0
        let specifications: [(CGKeyCode, Bool, CGEventFlags)] = [
            (Self.commandKeyCode, true, .maskCommand),
            (copyKeyCode, true, .maskCommand),
            (copyKeyCode, false, .maskCommand),
            (Self.commandKeyCode, false, []),
        ]
        var events: [CGEvent] = []
        for (keyCode, keyDown, flags) in specifications {
            guard let event = CGEvent(
                keyboardEventSource: source,
                virtualKey: keyCode,
                keyDown: keyDown
            ) else {
                throw CaptureError.copyEventFailed
            }
            event.flags = flags
            event.setIntegerValueField(
                .eventSourceUserData,
                value: DictateSyntheticEvent.marker
            )
            events.append(event)
        }
        for event in events {
            event.post(tap: .cghidEventTap)
        }
    }

    private func waitForShortcutKeyRelease() async throws {
        guard let keyCode = SuperSettings.shared.transformMenuShortcut?.keyCode else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode)) {
            guard clock.now < deadline else {
                throw DictateTextInserterError.modifierWaitFailed
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitForSelection(
        _ selection: SelectionIdentity,
        in application: NSRunningApplication
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(300))
        while !selectionIsValid(selection, in: application) {
            guard clock.now < deadline else { throw CaptureError.targetChanged }
            try await Task.sleep(for: .milliseconds(10))
        }
    }


    private func report(_ error: Error) {
        SuperLog.error("transform menu failed", error: error)
        NSSound.beep()
    }
}

@MainActor
private final class TransformMenuViewModel: ObservableObject {
    @Published var query = "" {
        didSet {
            selectedAction = filteredActions.first
        }
    }
    @Published var selectedAction: TransformMenuAction? = TransformMenuAction.allCases.first
    @Published private(set) var searchFocusRequest = 0

    private let onSelect: (TransformMenuAction) -> Void
    private let onCancel: () -> Void

    init(
        onSelect: @escaping (TransformMenuAction) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onSelect = onSelect
        self.onCancel = onCancel
    }

    var filteredActions: [TransformMenuAction] {
        TransformMenuAction.allCases.filter { $0.matches(query) }
    }

    func moveSelection(by offset: Int) {
        let actions = filteredActions
        guard !actions.isEmpty else {
            selectedAction = nil
            return
        }
        let current = selectedAction.flatMap(actions.firstIndex(of:)) ?? 0
        selectedAction = actions[min(max(0, current + offset), actions.count - 1)]
    }

    func select(_ action: TransformMenuAction) {
        selectedAction = action
    }

    func activateSelection() {
        guard let selectedAction, filteredActions.contains(selectedAction) else { return }
        onSelect(selectedAction)
    }

    func cancel() {
        onCancel()
    }

    func requestSearchFocus() {
        searchFocusRequest &+= 1
    }
}

@MainActor
private final class TransformMenuPanel: CursorFollowingPanel, NSWindowDelegate {
    private let model: TransformMenuViewModel
    private var isDismissing = false

    init(
        hostedView: NSView,
        contentSize: CGSize,
        cursor: CGPoint,
        screenFrame: CGRect,
        model: TransformMenuViewModel
    ) {
        self.model = model
        super.init(
            hostedView: hostedView,
            contentSize: contentSize,
            cursor: cursor,
            screenFrame: screenFrame,
            configuration: CursorFollowingPanelConfiguration(
                cursorOffset: CGVector(dx: 14, dy: -12),
                screenInset: 12,
                contentMargin: 8,
                followResponse: 0.075,
                fadeInDuration: 0.12,
                fadeOutDuration: 0.16,
                fadeInCurve: .easeOut,
                fadeOutCurve: .easeIn,
                blurRadius: 0.15,
                followsDuringFadeOut: true
            )
        )
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
        becomesKeyOnlyIfNeeded = false
        delegate = self
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }

    func beginDismissal(completion: (() -> Void)? = nil) {
        guard !isDismissing else { return }
        isDismissing = true
        dismiss { [weak self] in
            self?.orderOut(nil)
            completion?()
        }
    }

    func dismissAndOrderOut() async {
        await withCheckedContinuation { continuation in
            beginDismissal {
                continuation.resume()
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isDismissing else { return }
        model.cancel()
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if let editor = firstResponder as? NSTextView, editor.hasMarkedText() {
            return false
        }
        switch event.keyCode {
        case 53:
            model.cancel()
            return true
        case 125:
            model.moveSelection(by: 1)
            return true
        case 126:
            model.moveSelection(by: -1)
            return true
        case 36, 76:
            model.activateSelection()
            return true
        default:
            return false
        }
    }
}

private struct TransformMenuView: View {
    static let width: CGFloat = 218
    static let searchHeight: CGFloat = 32
    static let rowHeight: CGFloat = 29
    static let listVerticalPadding: CGFloat = 4
    static let outerCornerRadius: CGFloat = 13
    static let selectedBackgroundInset: CGFloat = 5
    static let regularRowCornerRadius: CGFloat = 4.5
    static let lastRowBottomCornerRadius = outerCornerRadius - selectedBackgroundInset
    static let textHorizontalPadding: CGFloat = 9
    static let iconWidth: CGFloat = 14
    static let iconSpacing: CGFloat = 6
    static let iconLeadingInset = selectedBackgroundInset + textHorizontalPadding
    static let textLeadingInset = iconLeadingInset
        + iconWidth
        + iconSpacing
    static let maximumVisibleRows = 5
    static let maximumHeight = height(for: maximumVisibleRows)

    @ObservedObject var model: TransformMenuViewModel
    @FocusState private var searchIsFocused: Bool

    private var visibleRowCount: Int {
        min(max(1, model.filteredActions.count), Self.maximumVisibleRows)
    }

    private var surfaceHeight: CGFloat {
        Self.height(for: model.filteredActions.count)
    }

    static func height(for actionCount: Int) -> CGFloat {
        let rows = min(max(1, actionCount), maximumVisibleRows)
        return searchHeight
            + rowHeight * CGFloat(rows)
            + listVerticalPadding * 2
            + 1
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search…", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(Color(nsColor: CursorPillChrome.labelColor))
                .padding(.leading, Self.iconLeadingInset)
                .padding(.trailing, Self.textHorizontalPadding)
                .frame(height: Self.searchHeight)
                .focused($searchIsFocused)
                .accessibilityLabel("Search transforms")

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if model.filteredActions.isEmpty {
                            Text("No transforms")
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, Self.textLeadingInset - Self.selectedBackgroundInset)
                                .padding(.trailing, Self.textHorizontalPadding)
                                .frame(height: Self.rowHeight)
                        } else {
                            ForEach(model.filteredActions) { action in
                                transformRow(
                                    action,
                                    isLast: action == model.filteredActions.last
                                )
                                    .id(action.id)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                    }
                    .padding(.horizontal, Self.selectedBackgroundInset)
                    .padding(.vertical, Self.listVerticalPadding)
                }
                .scrollIndicators(.hidden)
                .frame(
                    height: Self.rowHeight * CGFloat(visibleRowCount)
                        + Self.listVerticalPadding * 2
                )
                .onChange(of: model.selectedAction) { _, action in
                    if let action {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(action.id, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: Self.width, height: surfaceHeight, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: Self.outerCornerRadius, style: .continuous)
                .fill(Color(nsColor: CursorPillChrome.fill))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Self.outerCornerRadius, style: .continuous)
                .stroke(
                    Color(nsColor: CursorPillChrome.outline),
                    lineWidth: CursorPillChrome.outlineWidth
                )
        }
        .animation(.easeInOut(duration: 0.14), value: model.filteredActions.map(\.id))
        .frame(width: Self.width, height: Self.maximumHeight, alignment: .top)
        .onAppear {
            DispatchQueue.main.async {
                searchIsFocused = true
            }
        }
        .onChange(of: model.searchFocusRequest) { _, _ in
            searchIsFocused = true
        }
    }

    private func transformRow(
        _ action: TransformMenuAction,
        isLast: Bool
    ) -> some View {
        HStack(spacing: Self.iconSpacing) {
            Image(systemName: action.symbolName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: CursorPillChrome.labelColor).opacity(0.72))
                .frame(width: Self.iconWidth, alignment: .center)

            Text(action.title)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(Color(nsColor: CursorPillChrome.labelColor))

            Spacer(minLength: 0)
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.textHorizontalPadding)
            .frame(height: Self.rowHeight - 2)
            .background {
                if model.selectedAction == action {
                    UnevenRoundedRectangle(
                        cornerRadii: RectangleCornerRadii(
                            topLeading: Self.regularRowCornerRadius,
                            bottomLeading: isLast
                                ? Self.lastRowBottomCornerRadius
                                : Self.regularRowCornerRadius,
                            bottomTrailing: isLast
                                ? Self.lastRowBottomCornerRadius
                                : Self.regularRowCornerRadius,
                            topTrailing: Self.regularRowCornerRadius
                        ),
                        style: .continuous
                    )
                        .fill(Color.black.opacity(0.09))
                }
            }
            .frame(height: Self.rowHeight)
            .accessibilityAddTraits(model.selectedAction == action ? .isSelected : [])
    }
}
