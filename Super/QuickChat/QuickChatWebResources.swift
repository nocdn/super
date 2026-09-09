import AppKit
import WebKit

/// One private origin. Only bundled assets, a fixed symbol list and thumbnails
/// of the current conversation/draft are readable; never arbitrary file paths.
@MainActor
final class QuickChatWebResources: NSObject, WKURLSchemeHandler {
    static let origin = URL(string: "super-chat://app/index.html")!
    private let root: URL
    var attachments: [UUID: ChatAttachment] = [:]
    private let previews = NSCache<NSString, NSData>()
    private var work: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var symbols: [String: Data] = [:]

    init(root: URL) {
        self.root = root.resolvingSymlinksInPath()
        super.init()
        previews.totalCostLimit = 32 * 1024 * 1024
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme == "super-chat", url.host == "app",
              urlSchemeTask.request.httpMethod == "GET" else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile)); return
        }
        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.count == 2, parts[0] == "thumbnail", let id = UUID(uuidString: parts[1]), let attachment = attachments[id] {
            let key = "\(id)|\(attachment.filename)|\(attachment.previewThumbnailData?.count ?? attachment.imageData?.count ?? 0)" as NSString
            if let cached = previews.object(forKey: key) {
                respond(urlSchemeTask, data: cached as Data, mime: "image/jpeg"); return
            }
            let identifier = ObjectIdentifier(urlSchemeTask)
            work[identifier] = Task { [weak self] in
                let data = await Task.detached(priority: .utility) {
                    attachment.withGeneratedPreviewThumbnail().previewThumbnailData
                }.value
                guard !Task.isCancelled, let self, self.work.removeValue(forKey: identifier) != nil else { return }
                guard let data else { urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return }
                self.previews.setObject(data as NSData, forKey: key, cost: data.count)
                self.respond(urlSchemeTask, data: data, mime: "image/jpeg")
            }
        } else if parts.count == 2, parts[0] == "symbol", let data = symbol(parts[1]) {
            respond(urlSchemeTask, data: data, mime: "image/png")
        } else {
            let file = root.appendingPathComponent(url.path).standardizedFileURL.resolvingSymlinksInPath()
            let types = ["html": "text/html", "js": "text/javascript", "css": "text/css", "woff2": "font/woff2", "woff": "font/woff", "ttf": "font/ttf"]
            guard file.path.hasPrefix(root.path + "/"), let mime = types[file.pathExtension],
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return
            }
            respond(urlSchemeTask, data: data, mime: mime)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        work.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    private func respond(_ task: any WKURLSchemeTask, data: Data, mime: String) {
        guard let url = task.request.url else { return }
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }

    private func symbol(_ name: String) -> Data? {
        if let cached = symbols[name] { return cached }
        let definitions: [String: (String, CGFloat, NSFont.Weight)] = [
            "plus": ("plus", 14, .semibold), "send": ("arrow.up", 12, .bold),
            "stop": ("stop.fill", 10, .bold), "globe": ("globe", 12.5, .medium),
            "edit": ("pencil", 12.5, .medium), "check": ("checkmark", 12.5, .medium),
            "close": ("xmark", 12.5, .medium), "search": ("magnifyingglass", 15, .medium),
            "chevron": ("chevron.right", 10, .semibold), "brain": ("brain", 14, .regular),
            "read": ("doc.text.magnifyingglass", 14, .regular), "warning": ("exclamationmark.triangle", 14, .regular),
            "photo": ("photo", 22, .medium), "completed": ("checkmark.circle", 14, .regular),
        ]
        guard let (systemName, size, weight) = definitions[name],
              let image = NSImage(systemSymbolName: systemName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: weight)),
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 72, pixelsHigh: 72,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: 3, y: 3)
        let rect = NSRect(x: (24 - image.size.width) / 2, y: (24 - image.size.height) / 2,
                          width: image.size.width, height: image.size.height)
        image.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        let data = bitmap.representation(using: .png, properties: [:])
        symbols[name] = data
        return data
    }
}
