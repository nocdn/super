import AppKit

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
}
