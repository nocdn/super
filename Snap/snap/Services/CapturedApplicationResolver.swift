//
//  CapturedApplicationResolver.swift
//  snap
//

import AppKit
import CoreGraphics

struct CapturedContentInfo {
    let appName: String?
    let windowTitle: String?
}

@MainActor
enum CapturedApplicationResolver {
    static func name(for captureFrame: CGRect? = nil) -> String? {
        info(for: captureFrame).appName
    }

    static func info(for captureFrame: CGRect? = nil) -> CapturedContentInfo {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let captureFrame,
           let list = CGWindowListCopyWindowInfo(
               [.optionOnScreenOnly, .excludeDesktopElements],
               kCGNullWindowID
           ) as? [[String: Any]] {
            for entry in list {
                guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                      let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                      let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                      let quartzFrame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else {
                    continue
                }
                let appKitFrame = ScreenGeometry.appKitRect(fromQuartz: quartzFrame)
                guard appKitFrame.intersects(captureFrame) else { continue }
                let windowTitle = (entry[kCGWindowName as String] as? String).flatMap {
                    $0.isEmpty ? nil : $0
                }
                if let owner = entry[kCGWindowOwnerName as String] as? String,
                   !owner.isEmpty {
                    return CapturedContentInfo(appName: owner, windowTitle: windowTitle)
                }
                if let application = NSRunningApplication(processIdentifier: pid),
                   let name = application.localizedName,
                   !name.isEmpty {
                    return CapturedContentInfo(appName: name, windowTitle: windowTitle)
                }
            }
        }

        guard let pid = FrontmostAppTracker.shared.targetPID(excluding: ownPID),
              let name = NSRunningApplication(processIdentifier: pid)?.localizedName,
              !name.isEmpty else {
            return CapturedContentInfo(appName: nil, windowTitle: nil)
        }
        return CapturedContentInfo(appName: name, windowTitle: nil)
    }
}
