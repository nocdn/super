//
//  Guide.swift
//  snap
//
//  Persistent horizontal / vertical alignment guides.
//

import CoreGraphics
import Foundation

enum GuideOrientation: String, Codable, Sendable {
    case horizontal
    case vertical
}

struct Guide: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var orientation: GuideOrientation
    /// Position in global screen coordinates (points).
    var position: CGFloat
    /// Display ID the guide was placed on (guides span that screen).
    var displayID: CGDirectDisplayID

    init(
        id: UUID = UUID(),
        orientation: GuideOrientation,
        position: CGFloat,
        displayID: CGDirectDisplayID
    ) {
        self.id = id
        self.orientation = orientation
        self.position = position
        self.displayID = displayID
    }
}
