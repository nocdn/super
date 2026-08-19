//
//  SnapFonts.swift
//  snap
//
//  Shared measurement-UI type. SF Pro is variable; we use a continuous weight
//  ~50 CSS units below system semibold (600 → ~550), between medium and semibold.
//

import AppKit

nonisolated enum SnapFonts {
    /// CSS-ish 550: halfway between medium (500) and semibold (600).
    /// `NSFont.Weight` is a continuous axis (-1…1), not only named steps.
    static let uiWeight = NSFont.Weight(0.265)

    /// Symbols track the same optical weight step (named medium ≈ 500, close enough).
    static let symbolWeight = NSFont.Weight.medium

    static func system(ofSize size: CGFloat) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: uiWeight)
    }

    static func monospaced(ofSize size: CGFloat) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: uiWeight)
    }

    static func rounded(ofSize size: CGFloat) -> NSFont {
        let base = system(ofSize: size)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }

    /// "Copied" / "Saved" status labels — medium (CSS ~500).
    static func roundedMedium(ofSize size: CGFloat) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: .medium)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }
}
