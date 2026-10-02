//
//  ClipboardService.swift
//  snap
//

import AppKit
import Foundation
import UniformTypeIdentifiers

enum ClipboardService {
    /// JPEG quality for clipboard image copies (0…1).
    nonisolated private static let jpegQuality: CGFloat = 0.92
    private static let jpegPasteboardType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)

    /// Copies plain text to the general pasteboard. Returns whether a string
    /// is readable back from the pasteboard after writing.
    @discardableResult
    static func copy(_ string: String) -> Bool {
        guard !string.isEmpty else { return false }

        // Build the item before touching the pasteboard so a failed encode
        // path never clears the user's existing clipboard with nothing.
        let item = NSPasteboardItem()
        guard item.setString(string, forType: .string) else { return false }

        let pb = NSPasteboard.general
        pb.clearContents()
        if pb.writeObjects([item]) {
            return pb.string(forType: .string) != nil
        }

        // Fallback for pasteboard clients that prefer declareTypes.
        pb.declareTypes([.string], owner: nil)
        guard pb.setString(string, forType: .string) else { return false }
        return pb.string(forType: .string) != nil
    }

    /// Copies an image as JPEG on the general pasteboard.
    static func copyImage(_ image: NSImage) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let jpeg = jpegData(from: image) {
            pb.setData(jpeg, forType: jpegPasteboardType)
            return
        }
        // Fallback if JPEG encoding fails.
        pb.writeObjects([image])
    }

    /// `copyJPEG`, encoding in the background so a huge image (a full page)
    /// doesn't hold up the main thread.
    @discardableResult
    static func copyJPEGInBackground(_ image: CGImage) async -> Bool {
        let jpeg = await Task.detached(priority: .userInitiated) {
            jpegData(from: image)
        }.value
        guard let jpeg else { return copyJPEG(image) }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setData(jpeg, forType: jpegPasteboardType)
    }

    /// Copies a CGImage as JPEG on the general pasteboard.
    @discardableResult
    static func copyJPEG(_ image: CGImage, quality: CGFloat = jpegQuality) -> Bool {
        // Encode before touching the pasteboard. If encoding fails, preserve the
        // user's existing clipboard instead of clearing it with no replacement.
        if let jpeg = jpegData(from: image, quality: quality) {
            let pb = NSPasteboard.general
            pb.clearContents()
            return pb.setData(jpeg, forType: jpegPasteboardType)
        }

        let size = NSSize(width: image.width, height: image.height)
        let fallback = NSImage(cgImage: image, size: size)
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([fallback])
    }

    /// Puts a file URL on the pasteboard (Finder / apps can paste the file).
    @discardableResult
    static func copyFileURL(_ url: URL) -> Bool {
        let pb = NSPasteboard.general
        let previousItems = pb.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            var copiedType = false
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                    copiedType = true
                }
            }
            return copiedType ? copy : nil
        } ?? []
        pb.clearContents()
        guard pb.writeObjects([url as NSURL]) else {
            pb.clearContents()
            if !previousItems.isEmpty {
                _ = pb.writeObjects(previousItems)
            }
            return false
        }
        return true
    }

    static func jpegData(from image: NSImage, quality: CGFloat = jpegQuality) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return rep.representation(
            using: .jpeg,
            properties: [.compressionFactor: quality]
        )
    }

    nonisolated static func jpegData(from image: CGImage, quality: CGFloat = jpegQuality) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(
            using: .jpeg,
            properties: [.compressionFactor: quality]
        )
    }
}
