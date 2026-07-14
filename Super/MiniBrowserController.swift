import AppKit
import Combine
import os
import SwiftUI
import WebKit

final class MiniBrowserController: NSObject, NSWindowDelegate {
    private let state = MiniBrowserState()
    private var panel: NSPanel?
    var onCloseShortcut: (() -> Void)?

    func setVisible(_ isVisible: Bool) {
        if isVisible {
            start()
        } else {
            hide()
        }
    }

    func start() {
        if panel == nil {
            panel = makePanel()
        }

        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let contentView = MiniBrowserView(
            state: state,
            onCloseShortcut: { [weak self] in
                self?.onCloseShortcut?()
            }
        )
        let hostingController = NSHostingController(rootView: contentView)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [
                .titled,
                .closable,
                .miniaturizable,
                .resizable
            ],
            backing: .buffered,
            defer: false
        )

        panel.title = ""
        panel.titleVisibility = .hidden
        panel.toolbarStyle = .unified
        panel.contentViewController = hostingController
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary
        ]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        // Follow the system appearance so WebKit advertises prefers-color-scheme: dark
        // and the chrome/empty page match the rest of the Mac in dark mode.
        panel.appearance = NSApp.effectiveAppearance
        panel.backgroundColor = NSColor.windowBackgroundColor
        panel.minSize = NSSize(width: 460, height: 320)
        panel.center()
        panel.setFrameAutosaveName("SuperMiniBrowserPanel")

        return panel
    }

    func windowWillClose(_ notification: Notification) {
        onCloseShortcut?()
    }
}

private final class MiniBrowserState: ObservableObject {
    @Published var addressText = ""
    @Published var pageURL: URL?
    @Published var isLoading = false
    @Published var reloadToken = 0
    @Published var stopLoadingToken = 0

    func submitAddress() {
        guard let url = MiniBrowserURLParser.webURL(from: addressText) else {
            return
        }

        pageURL = url
        addressText = url.absoluteString
    }

    func reloadPage() {
        guard pageURL != nil else {
            submitAddress()
            return
        }

        reloadToken += 1
    }

    func stopLoading() {
        stopLoadingToken += 1
        isLoading = false
    }

    func setLoading(_ isLoading: Bool) {
        guard self.isLoading != isLoading else {
            return
        }

        self.isLoading = isLoading
    }
}

private enum MiniBrowserURLParser {
    static func webURL(from value: String) -> URL? {
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else {
            return nil
        }

        if let url = URL(string: trimmedValue), isWebURL(url) {
            return url
        }

        guard !trimmedValue.contains(where: \.isWhitespace),
              !trimmedValue.contains("://")
        else {
            return nil
        }

        let candidateValue = "https://\(trimmedValue)"
        guard let url = URL(string: candidateValue), isWebURL(url) else {
            return nil
        }

        return url
    }

    private static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = url.host,
              !host.isEmpty
        else {
            return false
        }

        return true
    }
}

private struct MiniBrowserView: View {
    @ObservedObject var state: MiniBrowserState
    let onCloseShortcut: () -> Void

    var body: some View {
        NavigationStack {
            MiniBrowserWebView(
                url: state.pageURL,
                reloadToken: state.reloadToken,
                stopLoadingToken: state.stopLoadingToken,
                onLoadingChanged: { isLoading in
                    state.setLoading(isLoading)
                },
                onCloseShortcut: onCloseShortcut
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle("")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    ToolbarLayoutAnchor()
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background(
            TitlebarInstallerHost(
                text: Binding(
                    get: { state.addressText },
                    set: { state.addressText = $0 }
                ),
                isLoading: state.isLoading,
                onSubmit: {
                    state.submitAddress()
                },
                onReload: {
                    state.reloadPage()
                },
                onStop: {
                    state.stopLoading()
                }
            )
        )
        .frame(minWidth: 460, minHeight: 320)
    }
}

private struct ToolbarLayoutAnchor: View {
    var body: some View {
        Color.clear
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

private struct TitlebarInstallerHost: View {
    @Binding var text: String
    let isLoading: Bool
    let onSubmit: () -> Void
    let onReload: () -> Void
    let onStop: () -> Void

    var body: some View {
        TitlebarTextFieldInstaller(
            text: $text,
            isLoading: isLoading,
            onSubmit: onSubmit,
            onReload: onReload,
            onStop: onStop
        )
        .frame(width: 0, height: 0)
    }
}

private struct TitlebarTextFieldInstaller: NSViewRepresentable {
    @Binding var text: String
    let isLoading: Bool
    let onSubmit: () -> Void
    let onReload: () -> Void
    let onStop: () -> Void

    private static let log = Logger(subsystem: "bartoszbak.org.Super", category: "TitlebarTextField")

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            isLoading: isLoading,
            onSubmit: onSubmit,
            onReload: onReload,
            onStop: onStop
        )
    }

    func makeNSView(context: Context) -> TitlebarInstallerView {
        let view = TitlebarInstallerView()
        view.onMoveToWindow = { [weak coordinator = context.coordinator] window in
            coordinator?.install(in: window)
        }
        return view
    }

    func updateNSView(_ nsView: TitlebarInstallerView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.isLoading = isLoading
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onReload = onReload
        context.coordinator.onStop = onStop
        context.coordinator.install(in: nsView.window)
        context.coordinator.updateTextField()
        context.coordinator.updateNavigationButton()
    }

    static func dismantleNSView(_ nsView: TitlebarInstallerView, coordinator: Coordinator) {
        coordinator.removeTextField()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var isLoading: Bool
        var onSubmit: () -> Void
        var onReload: () -> Void
        var onStop: () -> Void

        private let placeholderLabel = PlaceholderOverlayLabel(string: "Search or type URL...")
        private let textField = TitlebarInputTextField()
        private let reloadButton = HoverButton()
        private weak var installedTitlebarView: NSView?
        private weak var observedWindow: NSWindow?
        private var didScheduleConstraintRetry = false
        private var constraintRetryCount = 0
        private var didHideToolbarChrome = false
        private var resizeObserver: NSObjectProtocol?
        private var beginEditingObserver: NSObjectProtocol?
        private var endEditingObserver: NSObjectProtocol?

        private var log: Logger {
            TitlebarTextFieldInstaller.log
        }

        init(
            text: Binding<String>,
            isLoading: Bool,
            onSubmit: @escaping () -> Void,
            onReload: @escaping () -> Void,
            onStop: @escaping () -> Void
        ) {
            self.text = text
            self.isLoading = isLoading
            self.onSubmit = onSubmit
            self.onReload = onReload
            self.onStop = onStop
            super.init()

            placeholderLabel.textColor = .secondaryLabelColor
            placeholderLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
            placeholderLabel.lineBreakMode = .byTruncatingTail
            placeholderLabel.autoresizingMask = [.width]

            textField.delegate = self
            textField.onEndEditing = { [weak self] reason in
                self?.log.debug("end editing requested: \(reason, privacy: .public)")
                if reason == "enter-keyDown" {
                    self?.submitCurrentAddress()
                }
                self?.textField.window?.makeFirstResponder(nil)
            }
            textField.isBordered = false
            textField.drawsBackground = false
            textField.focusRingType = .none
            textField.font = .systemFont(ofSize: NSFont.systemFontSize)
            textField.textColor = .labelColor
            textField.alignment = .left
            textField.cell?.alignment = .left
            textField.placeholderString = nil
            textField.lineBreakMode = .byTruncatingTail
            textField.usesSingleLineMode = true
            textField.cell?.isScrollable = true
            textField.autoresizingMask = [.width]

            updateNavigationButton()
            reloadButton.isBordered = false
            reloadButton.bezelStyle = .regularSquare
            reloadButton.imagePosition = .imageOnly
            reloadButton.contentTintColor = .labelColor
            reloadButton.target = self
            reloadButton.action = #selector(reloadButtonTapped)
            reloadButton.autoresizingMask = [.minXMargin]

            beginEditingObserver = NotificationCenter.default.addObserver(
                forName: NSControl.textDidBeginEditingNotification,
                object: textField,
                queue: .main
            ) { [weak self] _ in
                self?.log.debug("text field began editing")
                self?.updatePlaceholderVisibility(for: self?.textField.stringValue ?? "")
            }

            endEditingObserver = NotificationCenter.default.addObserver(
                forName: NSControl.textDidEndEditingNotification,
                object: textField,
                queue: .main
            ) { [weak self] _ in
                self?.log.debug("text field ended editing")
                self?.updatePlaceholderVisibility(for: self?.textField.stringValue ?? "")
            }

            textField.onFirstResponderChanged = { [weak self] action in
                self?.log.debug("first responder \(action, privacy: .public)")
            }
        }

        deinit {
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
            if let beginEditingObserver {
                NotificationCenter.default.removeObserver(beginEditingObserver)
            }
            if let endEditingObserver {
                NotificationCenter.default.removeObserver(endEditingObserver)
            }
        }

        private var isTextFieldFocused: Bool {
            guard let window = textField.window else {
                return false
            }

            if window.firstResponder === textField {
                return true
            }

            if let editor = textField.currentEditor(), window.firstResponder === editor {
                return true
            }

            return false
        }

        func install(in window: NSWindow?) {
            guard let window else {
                return
            }

            window.titleVisibility = .hidden
            window.toolbarStyle = .unified

            guard let closeButton = window.standardWindowButton(.closeButton),
                  let titlebarView = closeButton.superview else {
                DispatchQueue.main.async { [weak self, weak window] in
                    self?.install(in: window)
                }
                return
            }

            let wasEditing = isTextFieldFocused
            let preservedResponder = window.firstResponder

            if installedTitlebarView !== titlebarView {
                removeTextField()
                installedTitlebarView = titlebarView
                didHideToolbarChrome = false
                titlebarView.addSubview(textField)
                titlebarView.addSubview(placeholderLabel)
                titlebarView.addSubview(reloadButton)
                log.debug("installed text field into titlebar")
            } else if wasEditing {
                log.debug("install skipped layout while text field is focused")
                restoreFirstResponder(window: window, previous: preservedResponder, wasEditing: wasEditing)
                return
            }

            observeWindowResize(window)
            positionTextField(in: window, titlebarView: titlebarView)

            if !didHideToolbarChrome {
                hideLeadingToolbarChrome(in: titlebarView, window: window)
                didHideToolbarChrome = true
            }

            updateTextField()
            restoreFirstResponder(window: window, previous: preservedResponder, wasEditing: wasEditing)
        }

        private func restoreFirstResponder(window: NSWindow, previous: NSResponder?, wasEditing: Bool) {
            guard wasEditing else {
                return
            }

            if let editor = textField.currentEditor() {
                if window.firstResponder !== editor {
                    log.debug("restoring first responder to field editor")
                    window.makeFirstResponder(editor)
                }
                return
            }

            if window.firstResponder !== textField {
                log.debug("restoring first responder to text field")
                window.makeFirstResponder(textField)
            }
        }

        private func observeWindowResize(_ window: NSWindow) {
            guard observedWindow !== window else {
                return
            }

            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }

            observedWindow = window
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.repositionIfInstalled()
            }
        }

        private func repositionIfInstalled() {
            guard let window = textField.window,
                  let closeButton = window.standardWindowButton(.closeButton),
                  let titlebarView = closeButton.superview else {
                return
            }

            log.debug("repositioning text field after window resize")
            positionTextField(in: window, titlebarView: titlebarView)
        }

        private func hideLeadingToolbarChrome(in titlebarView: NSView, window: NSWindow) {
            guard let zoomButton = window.standardWindowButton(.zoomButton),
                  let control = titlebarView.customTitlebarControl(
                    after: zoomButton,
                    in: window,
                    excluding: [textField, placeholderLabel, reloadButton]
                  ) else {
                return
            }

            var viewsToHide = Set<ObjectIdentifier>([ObjectIdentifier(control)])
            var candidate: NSView? = control

            while let view = candidate, view !== titlebarView {
                viewsToHide.insert(ObjectIdentifier(view))
                candidate = view.superview
            }

            for view in titlebarView.allSubviews where viewsToHide.contains(ObjectIdentifier(view)) {
                view.alphaValue = 0
                view.isHidden = false

                if let control = view as? NSControl {
                    control.isEnabled = false
                }
            }
        }

        private func positionTextField(in window: NSWindow, titlebarView: NSView) {
            titlebarView.layoutSubtreeIfNeeded()

            guard let zoomButton = window.standardWindowButton(.zoomButton),
                  let miniaturizeButton = window.standardWindowButton(.miniaturizeButton) else {
                scheduleConstraintRetry(in: window)
                return
            }

            didScheduleConstraintRetry = false
            constraintRetryCount = 0

            let zoomFrame = zoomButton.convert(zoomButton.bounds, to: titlebarView)
            let miniaturizeFrame = miniaturizeButton.convert(miniaturizeButton.bounds, to: titlebarView)
            let titlebarSpacing = max(zoomFrame.minX - miniaturizeFrame.maxX, 0)
            let leadingInset = titlebarSpacing * 2
            let fieldX = zoomFrame.maxX + leadingInset
            let buttonSize: CGFloat = 24
            let buttonSpacing = titlebarSpacing
            let buttonTrailingMargin: CGFloat = 16
            let buttonX = titlebarView.bounds.maxX - buttonTrailingMargin - buttonSize
            let fieldWidth = max(buttonX - fieldX - buttonSpacing, 0)
            let fieldHeight = textField.intrinsicContentSize.height
            let fieldY = titlebarView.bounds.midY - fieldHeight / 2
            let frame = CGRect(x: fieldX, y: fieldY, width: fieldWidth, height: fieldHeight)

            textField.frame = frame
            placeholderLabel.frame = frame
            titlebarView.addSubview(placeholderLabel, positioned: .above, relativeTo: textField)

            let buttonY = titlebarView.bounds.midY - buttonSize / 2
            reloadButton.frame = CGRect(x: buttonX, y: buttonY, width: buttonSize, height: buttonSize)
        }

        private func scheduleConstraintRetry(in window: NSWindow) {
            guard !didScheduleConstraintRetry, constraintRetryCount < 10 else {
                return
            }

            didScheduleConstraintRetry = true
            constraintRetryCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak window] in
                self?.didScheduleConstraintRetry = false
                self?.install(in: window)
            }
        }

        func updateTextField() {
            if textField.stringValue != text.wrappedValue {
                log.debug("updateTextField applying binding value")
                textField.stringValue = text.wrappedValue
            }
            updatePlaceholderVisibility(for: text.wrappedValue)
        }

        private func updatePlaceholderVisibility(for value: String) {
            let shouldShow = value.isEmpty
            placeholderLabel.alphaValue = shouldShow ? 1 : 0
            placeholderLabel.isHidden = false
        }

        func removeTextField() {
            didScheduleConstraintRetry = false
            constraintRetryCount = 0
            didHideToolbarChrome = false
            textField.removeFromSuperview()
            placeholderLabel.removeFromSuperview()
            reloadButton.removeFromSuperview()
            installedTitlebarView = nil
            observedWindow = nil

            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
                self.resizeObserver = nil
            }
        }

        @objc private func reloadButtonTapped() {
            guard !isLoading else {
                log.debug("stop loading button tapped")
                onStop()
                return
            }

            log.debug("reload button tapped")
            syncTextFromField()
            onReload()
            updateTextField()
        }

        func updateNavigationButton() {
            let symbolName = isLoading ? "xmark" : "arrow.clockwise"
            let accessibilityDescription = isLoading ? "Stop loading" : "Reload"

            reloadButton.image = NSImage(
                systemSymbolName: symbolName,
                accessibilityDescription: accessibilityDescription
            )
            reloadButton.toolTip = accessibilityDescription
            reloadButton.setAccessibilityLabel(accessibilityDescription)
        }

        private func submitCurrentAddress() {
            syncTextFromField()
            onSubmit()
            updateTextField()
        }

        private func syncTextFromField() {
            if text.wrappedValue != textField.stringValue {
                text.wrappedValue = textField.stringValue
            }
            updatePlaceholderVisibility(for: textField.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                log.debug("Escape command, resigning first responder")
                control.window?.makeFirstResponder(nil)
                return true
            }

            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                log.debug("Enter command, submitting address")
                submitCurrentAddress()
                control.window?.makeFirstResponder(nil)
                return true
            }

            return false
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let textField = notification.object as? NSTextField else {
                return
            }

            text.wrappedValue = textField.stringValue
            updatePlaceholderVisibility(for: textField.stringValue)
            log.debug("text changed to '\(textField.stringValue, privacy: .public)'")
        }
    }

    final class TitlebarInstallerView: NSView {
        var onMoveToWindow: ((NSWindow?) -> Void)?
        private weak var lastWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()

            guard window !== lastWindow else {
                return
            }

            lastWindow = window
            onMoveToWindow?(window)
        }
    }
}

private final class HoverButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private let backgroundLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    private func setup() {
        wantsLayer = true
        backgroundLayer.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.08).cgColor
        backgroundLayer.cornerRadius = 6
        backgroundLayer.opacity = 0
        layer?.insertSublayer(backgroundLayer, at: 0)
    }

    override func layout() {
        super.layout()
        let backgroundInset: CGFloat = -2
        backgroundLayer.frame = bounds.insetBy(dx: backgroundInset, dy: backgroundInset)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let newTrackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(newTrackingArea)
        trackingArea = newTrackingArea
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.05)
        backgroundLayer.opacity = 1
        CATransaction.commit()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.05)
        backgroundLayer.opacity = 0
        CATransaction.commit()
    }
}

private final class PlaceholderOverlayLabel: NSTextField {
    init(string: String) {
        super.init(frame: .zero)
        stringValue = string
        isBezeled = false
        isEditable = false
        isSelectable = false
        drawsBackground = false
        isEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class TitlebarInputTextField: NSTextField {
    var onEndEditing: ((String) -> Void)?
    var onFirstResponderChanged: ((String) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            onFirstResponderChanged?("became")
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        onFirstResponderChanged?("resigned")
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            onEndEditing?("enter-keyDown")
            return
        case 53:
            onEndEditing?("escape-keyDown")
            return
        default:
            super.keyDown(with: event)
        }
    }
}

private extension NSView {
    var allSubviews: [NSView] {
        subviews + subviews.flatMap(\.allSubviews)
    }

    func customTitlebarControl(after leadingStandardButton: NSButton, in window: NSWindow, excluding excludedViews: [NSView]) -> NSView? {
        let standardButtons = [
            window.standardWindowButton(.closeButton),
            window.standardWindowButton(.miniaturizeButton),
            window.standardWindowButton(.zoomButton),
        ]

        let leadingFrame = leadingStandardButton.convert(leadingStandardButton.bounds, to: self)

        return allSubviews
            .filter { view in
                guard view !== self,
                      !excludedViews.contains(where: { $0 === view }),
                      !view.isHidden,
                      !view.bounds.isEmpty else {
                    return false
                }

                guard !standardButtons.contains(where: { button in
                    guard let button else {
                        return false
                    }

                    return view === button || view.isDescendant(of: button)
                }) else {
                    return false
                }

                let frame = view.convert(view.bounds, to: self)
                return frame.minX > leadingFrame.maxX && frame.width <= frame.height * 2
            }
            .min { first, second in
                first.convert(first.bounds, to: self).minX < second.convert(second.bounds, to: self).minX
            }
    }

    func isDescendant(of ancestor: NSView) -> Bool {
        var currentSuperview: NSView? = superview

        while let view = currentSuperview {
            if view === ancestor {
                return true
            }

            currentSuperview = view.superview
        }

        return false
    }
}

private struct MiniBrowserWebView: NSViewRepresentable {
    let url: URL?
    let reloadToken: Int
    let stopLoadingToken: Int
    let onLoadingChanged: (Bool) -> Void
    let onCloseShortcut: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onLoadingChanged: onLoadingChanged,
            onCloseShortcut: onCloseShortcut
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = context.coordinator
        // Avoid a white flash under page content; use the system window background instead.
        webView.underPageBackgroundColor = .windowBackgroundColor
        // On macOS, WebKit maps the view's NSAppearance to CSS prefers-color-scheme.
        webView.appearance = NSApp.effectiveAppearance
        context.coordinator.installKeyboardShortcutMonitor(for: webView)
        context.coordinator.applyAppearance(to: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onLoadingChanged = onLoadingChanged
        context.coordinator.onCloseShortcut = onCloseShortcut
        context.coordinator.applyAppearance(to: webView)

        if context.coordinator.stopLoadingToken != stopLoadingToken {
            context.coordinator.stopLoadingToken = stopLoadingToken
            webView.stopLoading()
            context.coordinator.setLoading(false)
        }

        guard let url else {
            let blankHTML = Self.blankPageHTML(for: NSApp.effectiveAppearance)
            if !context.coordinator.loadedBlankPage
                || context.coordinator.loadedBlankHTML != blankHTML
            {
                context.coordinator.loadedBlankPage = true
                context.coordinator.loadedBlankHTML = blankHTML
                context.coordinator.loadedURL = nil
                context.coordinator.setLoading(false)
                webView.loadHTMLString(blankHTML, baseURL: nil)
            }

            return
        }

        guard context.coordinator.loadedURL != url else {
            guard context.coordinator.reloadToken != reloadToken else {
                return
            }

            context.coordinator.reloadToken = reloadToken
            context.coordinator.setLoading(true)
            webView.reload()
            return
        }

        context.coordinator.loadedBlankPage = false
        context.coordinator.loadedBlankHTML = nil
        context.coordinator.loadedURL = url
        context.coordinator.reloadToken = reloadToken
        context.coordinator.setLoading(true)
        webView.load(URLRequest(url: url))
    }

    /// Empty-state page that uses system CSS colors so dark mode is not a white flash.
    private static func blankPageHTML(for appearance: NSAppearance) -> String {
        let prefersDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme = prefersDark ? "dark" : "light"
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="color-scheme" content="light dark">
          <meta name="supported-color-schemes" content="light dark">
          <style>
            :root { color-scheme: light dark; }
            html, body {
              margin: 0;
              width: 100%;
              height: 100%;
              background: Canvas;
              color: CanvasText;
              color-scheme: \(colorScheme);
            }
          </style>
        </head>
        <body></body>
        </html>
        """
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.removeKeyboardShortcutMonitor()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private enum KeyboardShortcutAction {
            case close
            case zoomIn
            case zoomOut
        }

        private static let zoomLevels: [CGFloat] = [
            0.5,
            0.67,
            0.8,
            0.9,
            1,
            1.1,
            1.25,
            1.5,
            1.75,
            2,
            2.5,
            3
        ]

        var loadedURL: URL?
        var loadedBlankPage = false
        var loadedBlankHTML: String?
        var reloadToken = 0
        var stopLoadingToken = 0
        var onLoadingChanged: (Bool) -> Void
        var onCloseShortcut: () -> Void
        private var pageZoom: CGFloat = 1
        private var keyboardShortcutMonitor: Any?

        init(
            onLoadingChanged: @escaping (Bool) -> Void,
            onCloseShortcut: @escaping () -> Void
        ) {
            self.onLoadingChanged = onLoadingChanged
            self.onCloseShortcut = onCloseShortcut
        }

        deinit {
            removeKeyboardShortcutMonitor()
        }

        /// Keep WebKit's appearance aligned with the Mac's light/dark mode.
        /// WebKit advertises CSS `prefers-color-scheme` from the view's NSAppearance.
        func applyAppearance(to webView: WKWebView) {
            let appearance = NSApp.effectiveAppearance
            webView.appearance = appearance
            webView.underPageBackgroundColor = .windowBackgroundColor
            webView.window?.appearance = appearance
            webView.window?.backgroundColor = .windowBackgroundColor
        }

        func installKeyboardShortcutMonitor(for webView: WKWebView) {
            removeKeyboardShortcutMonitor()

            keyboardShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak webView] event in
                guard let self,
                      let webView,
                      let window = webView.window,
                      event.window === window,
                      let action = Self.keyboardShortcutAction(for: event)
                else {
                    return event
                }

                self.applyKeyboardShortcut(action, to: webView)
                return nil
            }
        }

        func removeKeyboardShortcutMonitor() {
            guard let keyboardShortcutMonitor else {
                return
            }

            NSEvent.removeMonitor(keyboardShortcutMonitor)
            self.keyboardShortcutMonitor = nil
        }

        private static func keyboardShortcutAction(for event: NSEvent) -> KeyboardShortcutAction? {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.contains(.command),
                  !flags.contains(.option),
                  !flags.contains(.control)
            else {
                return nil
            }

            switch event.keyCode {
            case 13:
                return .close
            case 24, 69:
                return .zoomIn
            case 27, 78:
                return .zoomOut
            default:
                break
            }

            let characters = event.charactersIgnoringModifiers ?? event.characters ?? ""
            if characters.lowercased() == "w" {
                return .close
            }

            if characters == "+" || characters == "=" {
                return .zoomIn
            }

            if characters == "-" {
                return .zoomOut
            }

            return nil
        }

        private func applyKeyboardShortcut(_ action: KeyboardShortcutAction, to webView: WKWebView) {
            let targetIndex: Int
            switch action {
            case .close:
                onCloseShortcut()
                return
            case .zoomIn:
                guard let currentIndex = Self.zoomLevels.nearestIndex(to: pageZoom) else {
                    return
                }

                targetIndex = min(currentIndex + 1, Self.zoomLevels.count - 1)
            case .zoomOut:
                guard let currentIndex = Self.zoomLevels.nearestIndex(to: pageZoom) else {
                    return
                }

                targetIndex = max(currentIndex - 1, 0)
            }

            let zoomLevel = Self.zoomLevels[targetIndex]
            pageZoom = zoomLevel
            webView.pageZoom = zoomLevel
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            applyAppearance(to: webView)
            setLoading(true)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            setLoading(true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            setLoading(false)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            setLoading(false)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            setLoading(false)
        }

        func setLoading(_ isLoading: Bool) {
            DispatchQueue.main.async { [onLoadingChanged] in
                onLoadingChanged(isLoading)
            }
        }
    }
}

private extension Array where Element == CGFloat {
    func nearestIndex(to value: CGFloat) -> Int? {
        guard !isEmpty else {
            return nil
        }

        return indices.min { firstIndex, secondIndex in
            abs(self[firstIndex] - value) < abs(self[secondIndex] - value)
        }
    }
}
