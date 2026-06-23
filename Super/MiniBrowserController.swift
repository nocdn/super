import AppKit
import Combine
import SwiftUI
import WebKit

final class MiniBrowserController {
    private let state = MiniBrowserState()
    private var panel: NSPanel?
    private var pasteboardChangeCount = NSPasteboard.general.changeCount
    private var clipboardTimer: Timer?

    deinit {
        clipboardTimer?.invalidate()
    }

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

        refreshURLFromPasteboard(force: true)
        panel?.orderFrontRegardless()
        startClipboardMonitoring()
    }

    func hide() {
        panel?.orderOut(nil)
        stopClipboardMonitoring()
    }

    private func makePanel() -> NSPanel {
        let contentView = MiniBrowserView(state: state)
        let hostingController = NSHostingController(rootView: contentView)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )

        panel.title = "Super Mini Browser"
        panel.contentViewController = hostingController
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary
        ]
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 320, height: 240)
        panel.center()
        panel.setFrameAutosaveName("SuperMiniBrowserPanel")

        return panel
    }

    private func startClipboardMonitoring() {
        guard clipboardTimer == nil else {
            return
        }

        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            self?.refreshURLFromPasteboard()
        }

        clipboardTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopClipboardMonitoring() {
        clipboardTimer?.invalidate()
        clipboardTimer = nil
    }

    private func refreshURLFromPasteboard(force: Bool = false) {
        let pasteboard = NSPasteboard.general
        guard force || pasteboard.changeCount != pasteboardChangeCount else {
            return
        }

        pasteboardChangeCount = pasteboard.changeCount
        state.url = MiniBrowserClipboardURLReader.currentWebURL(from: pasteboard)
    }
}

private final class MiniBrowserState: ObservableObject {
    @Published var url: URL?
}

private enum MiniBrowserClipboardURLReader {
    static func currentWebURL(from pasteboard: NSPasteboard) -> URL? {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: nil
        ) as? [URL] {
            for url in urls {
                if isWebURL(url) {
                    return url
                }
            }
        }

        for type in [NSPasteboard.PasteboardType.URL, .string] {
            guard let value = pasteboard.string(forType: type),
                  let url = webURL(from: value)
            else {
                continue
            }

            return url
        }

        return nil
    }

    private static func webURL(from value: String) -> URL? {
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

    var body: some View {
        ZStack {
            if let url = state.url {
                MiniBrowserWebView(url: url)
            } else {
                Text("No valid URL copied")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(minWidth: 320, minHeight: 240)
    }
}

private struct MiniBrowserWebView: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.allowsBackForwardNavigationGestures = true
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.loadedURL != url else {
            return
        }

        context.coordinator.loadedURL = url
        webView.load(URLRequest(url: url))
    }

    final class Coordinator {
        var loadedURL: URL?
    }
}
