import AppKit
import SwiftUI

public enum SettingsColors {
    /// Blue used for `{placeholder}` tokens in file names and prompts.
    public static let placeholder = NSColor(
        srgbRed: 0,
        green: 137 / 255,
        blue: 243 / 255,
        alpha: 1
    )

    /// Pink used for the inner `{date-{ … }}` format string.
    public static let dateFormat = NSColor.systemPink

    /// Darker green for granted, running, and other healthy status labels.
    public static let statusGranted = NSColor(
        srgbRed: 0.12,
        green: 0.47,
        blue: 0.24,
        alpha: 1
    )
}

public extension ShapeStyle where Self == Color {
    static var settingsStatusGranted: Color {
        Color(nsColor: SettingsColors.statusGranted)
    }
}
