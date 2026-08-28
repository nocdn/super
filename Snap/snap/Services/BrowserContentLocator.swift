//
//  BrowserContentLocator.swift
//  snap
//
//  Locates the webpage content rect inside a browser window via the
//  Accessibility API (AXWebArea), so ScreenCaptureKit can crop chrome
//  (tabs, toolbar, traffic lights) out of a window capture.
//
//  AX coordinates: kAXPositionAttribute is the top-left of the element in
//  global screen space where (0,0) is the top-left of the menu-bar display
//  and Y increases downward (Quartz). We convert to AppKit bottom-left space
//  with ScreenGeometry.appKitRect(fromQuartz:).
//

import ApplicationServices
import AppKit
import CoreGraphics
import Foundation

/// Result of probing a window for webpage content bounds.
struct BrowserContentBounds: Sendable {
    /// Content rect in AppKit global coordinates (points).
    let appKitFrame: CGRect
    /// Role string that produced the match (for logging).
    let role: String
    /// Whether the owning app is a known browser bundle.
    let isKnownBrowser: Bool
}

/// Finds AXWebArea (and a few related) frames inside another process’s window.
@MainActor
enum BrowserContentLocator {
    /// Known browser / Chromium / WebKit host bundle IDs.
    private static let knownBrowserBundleIDs: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "com.microsoft.edgemac.canary",
        "company.thebrowser.Browser", // Arc
        "company.thebrowser.dia",
        "com.operasoftware.Opera",
        "com.operasoftware.OperaGX",
        "com.vivaldi.Vivaldi",
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "com.kagi.kagimacOS", // Orion
        "com.sigmaos.sigmaos.macos",
        "com.ghostery.browser",
    ]

    /// Roles that represent the painted webpage surface (not chrome).
    /// WebKit/Chromium report `AXWebArea`; AppKit’s `NSAccessibilityWebAreaRole`
    /// (macOS 26+) is the same string value.
    private static let webContentRoles: Set<String> = [
        "AXWebArea",
        NSAccessibility.Role.webAreaRole.rawValue,
    ]

    /// Maximum BFS nodes to visit under a window. Chrome’s page tree is huge;
    /// we stop once we find AXWebArea and never recurse into it.
    private static let maxNodesToVisit = 400
    private static let maxDepth = 12

    /// Minimum content size so we don’t pick a tiny widget / empty iframe.
    private static let minimumContentWidth: CGFloat = 80
    private static let minimumContentHeight: CGFloat = 80

    /// Content must cover at least this fraction of the window area to be
    /// trusted (avoids tiny popup web areas / extension pages).
    private static let minimumAreaFraction: CGFloat = 0.15

    // MARK: - Public API

    static func isKnownBrowser(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return knownBrowserBundleIDs.contains(bundleID)
    }

    /// Reads the focused window without prompting when Accessibility is available.
    static func focusedWindowFrame(pid: pid_t) -> CGRect? {
        guard PermissionService.isAccessibilityTrusted else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.1)
        guard let focused = copyElement(
            appElement,
            attribute: kAXFocusedWindowAttribute as String
        ) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(focused, 0.1)
        return appKitFrame(of: focused)
    }

    /// Returns webpage content bounds for the given process/window, or nil if
    /// Accessibility is denied, the tree has no web area, or bounds are invalid.
    ///
    /// - Parameters:
    ///   - pid: Target app process id.
    ///   - windowAppKitFrame: Window frame in AppKit coordinates (from SCWindow / CGWindow).
    ///   - windowTitle: Optional title used to match the correct AX window.
    ///   - bundleID: Optional bundle id for logging / known-browser flag.
    ///   - promptIfNeeded: When true, asks macOS to show the Accessibility prompt.
    static func contentBounds(
        pid: pid_t,
        windowAppKitFrame: CGRect,
        windowTitle: String?,
        bundleID: String?,
        promptIfNeeded: Bool
    ) -> BrowserContentBounds? {
        guard PermissionService.ensureAccessibility(promptIfNeeded: promptIfNeeded) else {
            SnapLog.warning(.capture, "page content: Accessibility not trusted")
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        guard let axWindow = matchingWindow(
            in: appElement,
            windowAppKitFrame: windowAppKitFrame,
            windowTitle: windowTitle
        ) else {
            SnapLog.info(
                .capture,
                "page content: no matching AX window pid=\(pid) title=\(windowTitle ?? "nil")"
            )
            return nil
        }

        guard let candidate = largestWebContentFrame(
            in: axWindow,
            windowAppKitFrame: windowAppKitFrame
        ) else {
            SnapLog.info(.capture, "page content: no AXWebArea under window")
            return nil
        }

        // Keep only the intersection with the window so we never capture outside it.
        let clipped = candidate.frame.intersection(windowAppKitFrame).integral
        guard clipped.width >= minimumContentWidth,
              clipped.height >= minimumContentHeight else {
            SnapLog.info(
                .capture,
                "page content: clipped frame too small \(SnapLog.r(clipped))"
            )
            return nil
        }

        let windowArea = max(1, windowAppKitFrame.width * windowAppKitFrame.height)
        let contentArea = clipped.width * clipped.height
        guard contentArea / windowArea >= minimumAreaFraction else {
            SnapLog.info(
                .capture,
                "page content: area fraction too small "
                    + "\(String(format: "%.2f", contentArea / windowArea))"
            )
            return nil
        }

        // If content is nearly the full window, chrome was already minimal —
        // still return it so callers can treat it as page content.
        SnapLog.info(
            .capture,
            "page content: \(candidate.role) \(SnapLog.r(clipped)) "
                + "window=\(SnapLog.r(windowAppKitFrame)) "
                + "browser=\(isKnownBrowser(bundleID: bundleID))"
        )
        return BrowserContentBounds(
            appKitFrame: clipped,
            role: candidate.role,
            isKnownBrowser: isKnownBrowser(bundleID: bundleID)
        )
    }

    // MARK: - Window matching

    private static func matchingWindow(
        in appElement: AXUIElement,
        windowAppKitFrame: CGRect,
        windowTitle: String?
    ) -> AXUIElement? {
        // Prefer focused window when its frame aligns with the SC target.
        if let focused = copyElement(appElement, attribute: kAXFocusedWindowAttribute as String),
           let frame = appKitFrame(of: focused),
           framesRoughlyMatch(frame, windowAppKitFrame) {
            return focused
        }

        let windows = copyElements(appElement, attribute: kAXWindowsAttribute as String)
        guard !windows.isEmpty else { return focusedWindowFallback(appElement) }

        let normalizedTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)

        var bestTitleMatch: (AXUIElement, CGFloat)?
        var bestFrameMatch: (AXUIElement, CGFloat)?

        for window in windows {
            let frame = appKitFrame(of: window)
            let overlap: CGFloat
            if let frame {
                overlap = intersectionArea(frame, windowAppKitFrame)
            } else {
                overlap = 0
            }

            if let normalizedTitle, !normalizedTitle.isEmpty,
               let title = copyString(window, attribute: kAXTitleAttribute as String),
               title == normalizedTitle || title.contains(normalizedTitle)
                || normalizedTitle.contains(title) {
                let score = overlap + windowAppKitFrame.width * windowAppKitFrame.height
                if bestTitleMatch == nil || score > bestTitleMatch!.1 {
                    bestTitleMatch = (window, score)
                }
            }

            if overlap > 0 {
                if bestFrameMatch == nil || overlap > bestFrameMatch!.1 {
                    bestFrameMatch = (window, overlap)
                }
            }
        }

        if let bestTitleMatch { return bestTitleMatch.0 }
        if let bestFrameMatch { return bestFrameMatch.0 }
        return focusedWindowFallback(appElement)
    }

    private static func focusedWindowFallback(_ appElement: AXUIElement) -> AXUIElement? {
        copyElement(appElement, attribute: kAXFocusedWindowAttribute as String)
    }

    // MARK: - Tree search

    private struct WebCandidate {
        let frame: CGRect
        let role: String
    }

    private static func largestWebContentFrame(
        in root: AXUIElement,
        windowAppKitFrame: CGRect
    ) -> WebCandidate? {
        var best: WebCandidate?
        var bestArea: CGFloat = 0
        var visited = 0

        var queue: [(AXUIElement, Int)] = [(root, 0)]

        while let (element, depth) = queue.first {
            queue.removeFirst()
            visited += 1
            if visited > maxNodesToVisit { break }
            if depth > maxDepth { continue }

            let role = copyString(element, attribute: kAXRoleAttribute as String) ?? ""

            if webContentRoles.contains(role) {
                if let frame = appKitFrame(of: element),
                   frame.width >= minimumContentWidth,
                   frame.height >= minimumContentHeight {
                    // Prefer the web area that sits inside the window and is largest.
                    let clipped = frame.intersection(windowAppKitFrame)
                    let area = max(0, clipped.width * clipped.height)
                    if area > bestArea {
                        bestArea = area
                        best = WebCandidate(frame: frame, role: role)
                    }
                }
                // Do not enqueue children of AXWebArea — that is the page DOM tree.
                continue
            }

            // Skip known non-content chrome roles deep in the tree to save budget.
            if depth > 0, shouldSkipDescending(role: role) {
                continue
            }

            let children = copyElements(element, attribute: kAXChildrenAttribute as String)
            for child in children {
                queue.append((child, depth + 1))
            }
        }

        return best
    }

    private static func shouldSkipDescending(role: String) -> Bool {
        // These are pure chrome / controls; no page surface under them.
        switch role {
        case "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem",
             "AXTabGroup", "AXButton", "AXPopUpButton", "AXComboBox",
             "AXTextField", "AXStaticText", "AXImage", "AXValueIndicator",
             "AXSlider", "AXProgressIndicator", "AXBusyIndicator":
            return true
        default:
            return false
        }
    }

    // MARK: - AX helpers

    private static func appKitFrame(of element: AXUIElement) -> CGRect? {
        guard let origin = copyCGPoint(element, attribute: kAXPositionAttribute as String),
              let size = copyCGSize(element, attribute: kAXSizeAttribute as String),
              size.width > 0, size.height > 0 else {
            return nil
        }
        // AXPosition is top-left; AXSize is width/height; both in Quartz global space.
        let quartz = CGRect(x: origin.x, y: origin.y, width: size.width, height: size.height)
        return ScreenGeometry.appKitRect(fromQuartz: quartz)
    }

    private static func copyElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success, let value else { return nil }
        // AXUIElement is a CFType; bridge carefully.
        return (value as! AXUIElement)
    }

    private static func copyElements(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success, let array = value as? [AXUIElement] else { return [] }
        return array
    }

    private static func copyString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success, let string = value as? String else { return nil }
        return string
    }

    private static func copyCGPoint(_ element: AXUIElement, attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success, let axValue = value else { return nil }
        var point = CGPoint.zero
        // AXValue is not directly castable; use AXValueGetValue.
        guard CFGetTypeID(axValue) == AXValueGetTypeID() else { return nil }
        let typed = axValue as! AXValue
        guard AXValueGetValue(typed, .cgPoint, &point) else { return nil }
        return point
    }

    private static func copyCGSize(_ element: AXUIElement, attribute: String) -> CGSize? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success, let axValue = value else { return nil }
        var size = CGSize.zero
        guard CFGetTypeID(axValue) == AXValueGetTypeID() else { return nil }
        let typed = axValue as! AXValue
        guard AXValueGetValue(typed, .cgSize, &size) else { return nil }
        return size
    }

    private static func framesRoughlyMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        let originTolerance: CGFloat = 24
        let sizeTolerance: CGFloat = 48
        return abs(a.minX - b.minX) <= originTolerance
            && abs(a.minY - b.minY) <= originTolerance
            && abs(a.width - b.width) <= sizeTolerance
            && abs(a.height - b.height) <= sizeTolerance
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        return i.width * i.height
    }
}
