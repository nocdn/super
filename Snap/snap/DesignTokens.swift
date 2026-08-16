//
//  DesignTokens.swift
//  snap
//
//  Shared visual constants used across live and exported UI.
//

import AppKit

enum SnapColors {
    /// Fixed Snap accent so live chrome and rendered exports always match.
    static let accent = NSColor(
        srgbRed: 1,
        green: 59 / 255,
        blue: 106 / 255,
        alpha: 1
    )
}

/// Visual identity of an exact/committed selection. Recording selection keeps
/// the same purple chrome from mouse-down through the entire recording.
enum SelectionVisualStyle: Equatable {
    case measurement
    case recording

    var outlineColor: NSColor {
        switch self {
        case .measurement:
            return SnapColors.accent
        case .recording:
            // Apple purple (#BF5AF2).
            return NSColor(
                srgbRed: 191 / 255,
                green: 90 / 255,
                blue: 242 / 255,
                alpha: 1
            )
        }
    }

    var fillColor: NSColor {
        switch self {
        case .measurement:
            return NSColor(
                srgbRed: 251 / 255,
                green: 218 / 255,
                blue: 216 / 255,
                alpha: 0.45
            )
        case .recording:
            return outlineColor.withAlphaComponent(0.20)
        }
    }

    var fillOpacity: CGFloat {
        switch self {
        case .measurement: return 0.45
        case .recording: return 0.20
        }
    }
}
