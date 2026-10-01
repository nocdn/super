//
//  SymmetricExpansion.swift
//  snap
//
//  Holding ⌥ and moving the pointer grows a selection about its middle:
//  shared by measure mode's selections and the capture viewer's crop.
//

import CoreGraphics

nonisolated enum SymmetricExpansion {
    /// The half-size after the pointer has moved `delta` since ⌥ went
    /// down: across grows (or shrinks) the half-width, up and down the
    /// half-height, one for one, never below `minimum`.
    static func halfSize(base: CGSize, delta: CGSize, minimum: CGSize) -> CGSize {
        CGSize(
            width: max(minimum.width, base.width + delta.width),
            height: max(minimum.height, base.height + delta.height)
        )
    }
}
