import AppKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
private enum QuickChatAttachmentStorageTests {
    @MainActor
    static func main() throws {
        let fileManager = FileManager.default
        let testDirectory = fileManager.temporaryDirectory.appendingPathComponent(
            "super-quick-chat-attachment-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let managedDirectory = testDirectory.appendingPathComponent(
            "managed",
            isDirectory: true
        )
        defer { try? fileManager.removeItem(at: testDirectory) }

        let image = NSImage(size: NSSize(width: 320, height: 180))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 320, height: 180).fill()
        NSColor.systemBlue.setFill()
        NSBezierPath(
            roundedRect: NSRect(x: 32, y: 28, width: 256, height: 124),
            xRadius: 24,
            yRadius: 24
        ).fill()
        image.unlockFocus()

        guard let legacy = ChatAttachment(pastedImage: image) else {
            fail("could not create pasted TIFF attachment")
        }
        expect(imageType(of: legacy.imageData) == UTType.tiff.identifier, "pasted image should contain inline TIFF")
        expect(!legacy.requiresJPEGConversion, "pasted TIFF should not block sending")

        let stored = try legacy.externalizedForHistory(in: managedDirectory)
        expect(stored.id == legacy.id, "migration should preserve attachment identity")
        expect(stored.filename == "Pasted Image.tiff", "migration should preserve the filename")
        expect(stored.imageData == nil, "stored attachment should not retain inline data")
        expect(stored.url?.deletingLastPathComponent() == managedDirectory, "sidecar should use managed directory")
        expect(
            stored.url.flatMap { try? Data(contentsOf: $0) } == legacy.imageData,
            "sidecar should preserve original TIFF bytes"
        )
        expect(imageType(at: stored.url) == UTType.tiff.identifier, "sidecar should remain TIFF")
        expect(stored.modelImageDataURL()?.hasPrefix("data:image/jpeg;base64,") == true, "stored image should remain model-readable")
        let storedFromInlineAgain = try legacy.externalizedForHistory(
            in: managedDirectory
        )
        expect(storedFromInlineAgain == stored, "repeated persistence should reuse the sidecar")
        if let sidecarURL = stored.url, let imageData = legacy.imageData {
            try Data(repeating: 0, count: imageData.count).write(
                to: sidecarURL,
                options: .atomic
            )
            _ = try legacy.externalizedForHistory(in: managedDirectory)
            let repairedData = try Data(contentsOf: sidecarURL)
            expect(
                repairedData == imageData,
                "same-size stale sidecars should be replaced"
            )
        }

        let encoded = try JSONEncoder().encode(stored)
        let json = String(decoding: encoded, as: UTF8.self)
        expect(!json.contains("imageData"), "history metadata should not embed image data")
        let decoded = try JSONDecoder().decode(ChatAttachment.self, from: encoded)
        expect(decoded.imageData == nil, "decoded history attachment should stay file-backed")
        expect(decoded.url == stored.url, "decoded history attachment should retain sidecar URL")
        let storedAgain = try stored.externalizedForHistory(in: managedDirectory)
        expect(
            storedAgain == stored,
            "externalizing a file-backed attachment should be idempotent"
        )

        let sourceTIFFURL = testDirectory.appendingPathComponent("source.tiff")
        try legacy.imageData?.write(to: sourceTIFFURL, options: .atomic)
        let fileBackedTIFF = ChatAttachment(fileURL: sourceTIFFURL)
        expect(!fileBackedTIFF.hasInlineImagePayload, "file TIFF should not be treated as inline data")
        expect(!fileBackedTIFF.requiresJPEGConversion, "file TIFF should remain attached by reference")

        let orphanURL = managedDirectory.appendingPathComponent("orphan.png")
        try Data("orphan".utf8).write(to: orphanURL, options: .atomic)
        let cleanup = ChatAttachment.pruneManagedHistoryFiles(
            keeping: Set([stored.url].compactMap { $0 }),
            in: managedDirectory
        )
        expect(cleanup.removed == 1, "cleanup should remove one unreferenced sidecar")
        expect(cleanup.failed == 0, "cleanup should not fail")
        expect(fileManager.fileExists(atPath: stored.url?.path ?? ""), "cleanup should retain referenced sidecar")
        expect(!fileManager.fileExists(atPath: orphanURL.path), "cleanup should remove orphan sidecar")

        let blockedDirectory = testDirectory.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: blockedDirectory, options: .atomic)
        do {
            _ = try legacy.externalizedForHistory(in: blockedDirectory)
            fail("externalization should report storage failures")
        } catch {
            // The history writer retains its previous atomic JSON when this fails.
        }

        print("Quick Chat attachment storage tests passed")
    }

    private nonisolated static func imageType(at url: URL?) -> String? {
        guard let url,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return CGImageSourceGetType(source) as String?
    }

    private nonisolated static func imageType(of data: Data?) -> String? {
        guard let data,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceGetType(source) as String?
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        guard condition() else {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}
