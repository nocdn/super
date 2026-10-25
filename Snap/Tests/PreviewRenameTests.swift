import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Carbon.HIToolbox

@main
private enum PreviewRenameTests {
    @MainActor
    static func main() async throws {
        let formats: Set<String> = ["png", "jpg", "jpeg"]
        let request = try PreviewSaveRequest(name: " New name.JPEG ", defaultExtension: "png", supportedExtensions: formats)
        precondition(request.fileName == "New name.JPEG" && request.pathExtension == "jpeg")
        // A last part that doesn't look like an extension is part of the name.
        let dotted = try PreviewSaveRequest(name: "v2.0 notes", defaultExtension: "png", supportedExtensions: formats)
        precondition(dotted.fileName == "v2.0 notes.png")
        for name in ["New name", "New name."] {
            let fallback = try PreviewSaveRequest(name: name, defaultExtension: "png", supportedExtensions: formats)
            precondition(fallback.fileName == "New name.png")
        }
        do {
            _ = try PreviewSaveRequest(name: "capture.jgp", defaultExtension: "png", supportedExtensions: formats)
            fatalError("A misspelled extension must be rejected")
        } catch PreviewSaveRequest.ValidationError.invalidExtension {}
        do {
            _ = try PreviewSaveRequest(name: "../capture.png", defaultExtension: "png", supportedExtensions: formats)
            fatalError("A filename must not escape the destination directory")
        } catch PreviewSaveRequest.ValidationError.invalidName {}
        let unicodeName = "📸 holiday.v2.png"
        precondition((unicodeName as NSString).substring(with: PreviewSaveRequest.stemRange(in: unicodeName)) == "📸 holiday.v2")
        precondition((unicodeName as NSString).substring(with: PreviewSaveRequest.extensionRange(in: unicodeName)!) == "png")
        func doubleClicked(_ name: String, at location: Int, length: Int = 0) -> String {
            (name as NSString).substring(with: PreviewSaveRequest.wordSelectionRange(
                in: name, around: NSRange(location: location, length: length)))
        }
        let screenshot = "Screenshot 2026-10-25 at 10.32.15.png"
        precondition(doubleClicked(screenshot, at: 3) == "Screenshot 2026-10-25 at 10.32.15")
        precondition(doubleClicked(screenshot, at: 30) == "Screenshot 2026-10-25 at 10.32.15")
        precondition(doubleClicked(screenshot, at: 35) == "png")
        precondition(doubleClicked(screenshot, at: 37) == "png")
        precondition(doubleClicked(screenshot, at: 33) == screenshot)
        precondition(doubleClicked(screenshot, at: 30, length: 6) == screenshot)
        precondition(doubleClicked(unicodeName, at: 1) == "📸 holiday.v2")
        precondition(doubleClicked("v2.0 notes", at: 0) == "v2.0 notes")
        precondition(doubleClicked("name.", at: 5) == "name.")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CGContext(data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        let jpeg = folder.appendingPathComponent("converted.jpg")
        try PreviewImageEncoder.write(image, to: jpeg)
        let decoded = CGImageSourceCreateWithURL(jpeg as CFURL, nil)!
        precondition(CGImageSourceGetType(decoded) as String? == UTType.jpeg.identifier)
        let bitmap = NSBitmapImageRep(cgImage: CGImageSourceCreateImageAtIndex(decoded, 0, nil)!)
        precondition(bitmap.pixelsWide == 4 && bitmap.pixelsHigh == 3)
        let pixel = bitmap.colorAt(x: 0, y: 0)!.usingColorSpace(.deviceRGB)!
        precondition(pixel.redComponent > 0.95 && pixel.greenComponent > 0.95 && pixel.blueComponent > 0.95)

        let renamed = try MediaFileStore.copyRecording(jpeg, to: folder, fileName: "chosen.jpg")
        precondition(renamed.lastPathComponent == "chosen.jpg")
        let collision = try MediaFileStore.copyRecording(jpeg, to: folder, fileName: "chosen.jpg")
        precondition(collision != renamed)
        let originalData = try Data(contentsOf: jpeg)
        let renamedData = try Data(contentsOf: renamed)
        precondition(renamedData == originalData)

        // The editor converting a photo it saved: the new format under the
        // new name, flattened, in place of the old file.
        let png = try MediaFileStore.writePNG(image, to: folder, fileNameStem: "edited")
        let converted = try MediaFileStore.replaceImage(at: png, with: image, stem: "edited", pathExtension: "jpg", trashingOriginal: false)
        precondition(converted.lastPathComponent == "edited.jpg" && !FileManager.default.fileExists(atPath: png.path))
        let convertedSource = CGImageSourceCreateWithURL(converted as CFURL, nil)!
        precondition(CGImageSourceGetType(convertedSource) as String? == UTType.jpeg.identifier)
        // Another spelling of the same format just renames.
        let convertedData = try Data(contentsOf: converted)
        let respelled = try MediaFileStore.renameFile(converted, toStem: "edited", pathExtension: "jpeg")
        let respelledData = try Data(contentsOf: respelled)
        precondition(respelled.lastPathComponent == "edited.jpeg" && respelledData == convertedData)

        var submittedName: String?
        var cancelled = false
        let view = PreviewRenameView(
            name: "capture.jgp", supportedExtensions: formats,
            onSubmit: { submittedName = $0 }, onCancel: { cancelled = true }
        )
        // Bare text, with only the popover's padding around it.
        view.layout()
        let textHeight = view.textField.intrinsicContentSize.height
        precondition(view.bounds.size == CGSize(width: 284, height: textHeight + 24))
        precondition(view.textField.font?.pointSize == NSFont.systemFontSize)
        precondition(view.textField.frame == CGRect(x: 12, y: 12, width: 260, height: textHeight))
        let editor = NSTextView()
        editor.string = "chosen.jpg"
        _ = view.control(view.textField, textView: editor, doCommandBy: NSSelectorFromString("insertNewline:"))
        precondition(submittedName == "chosen.jpg")
        _ = view.control(view.textField, textView: editor, doCommandBy: NSSelectorFromString("cancelOperation:"))
        precondition(cancelled)

        func extensionIsRed() -> Bool {
            view.textField.attributedStringValue.attribute(.foregroundColor, at: 8, effectiveRange: nil) as? NSColor == .systemRed
        }
        // Invalid extensions are red immediately, without submitting.
        precondition(extensionIsRed())
        precondition(view.textField.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor != .systemRed)
        view.textField.stringValue = "capture.jg"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.textField))
        precondition(extensionIsRed())
        view.showError("Invalid file extension", highlightExtension: true)
        precondition(view.subviews.compactMap { $0 as? NSTextField }.filter { $0 !== view.textField }.allSatisfy(\.isHidden))
        // A failed save shows a line beneath, growing the popover.
        var sizes: [CGSize] = []
        view.onSizeChange = { sizes.append($0) }
        view.showError("Couldn't save capture", highlightExtension: false)
        precondition(sizes.last.map { $0.height > textHeight + 24 } == true)
        view.clearError()
        precondition(sizes.last?.height == textHeight + 24)
        try await Task.sleep(for: .milliseconds(1_100))
        precondition(extensionIsRed())
        view.textField.stringValue = "capture.JPG"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.textField))
        precondition(!extensionIsRed())
        view.textField.stringValue = "capture."
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.textField))
        precondition(view.textField.attributedStringValue.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor != .systemRed)

        let renameKey = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "r", charactersIgnoringModifiers: "r",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_R)
        )!
        // Bare letters are opt-in for preview shortcuts; global recorders keep
        // their existing requirement for modifiers.
        precondition(SharedShortcut.from(event: renameKey) == nil)
        precondition(SharedShortcut.from(event: renameKey, allowsUnmodifiedKeys: true)
            == SharedShortcut(keyCode: UInt32(kVK_ANSI_R), modifiers: [], keyLabel: "R"))

        let progress = PreviewSaveProgress()
        var spinnerChanges: [Bool] = []
        progress.begin { spinnerChanges.append($0) }
        progress.end()
        try await Task.sleep(for: .milliseconds(250))
        precondition(spinnerChanges.isEmpty)
        progress.begin { spinnerChanges.append($0) }
        try await Task.sleep(for: .milliseconds(250))
        precondition(spinnerChanges == [true])
        progress.end()
        precondition(spinnerChanges == [true, false])
        print("Preview rename tests passed")
    }
}
