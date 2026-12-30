import Foundation

/// Reject only contacts that begin almost pressureless at the trackpad's very
/// edge. Remember their identity so a resting palm cannot block later taps.
nonisolated struct MiddleClickContactFilter {
    private var fingerIDs = Set<Int32>()
    private(set) var ignoredTouchIDs = Set<Int32>()

    mutating func contacts(in touches: [TrackpadTouch]) -> [TrackpadTouch] {
        let contacts = touches.filter(\.isContact)
        let activeIDs = Set(contacts.map(\.id))
        fingerIDs.formIntersection(activeIDs)
        ignoredTouchIDs.formIntersection(activeIDs)

        return contacts.filter { touch in
            // A real finger never becomes noise just because it moves to an
            // edge or loses pressure while lifting.
            if fingerIDs.contains(touch.id) { return true }
            if ignoredTouchIDs.contains(touch.id) {
                // Hysteresis avoids flickering between palm and finger at the
                // boundary. Moving into the usable surface restores the touch.
                if Self.isAtEdge(touch, margin: 0.04) { return false }
                ignoredTouchIDs.remove(touch.id)
            } else if touch.pressure <= 1, Self.isAtEdge(touch, margin: 0.02) {
                ignoredTouchIDs.insert(touch.id)
                return false
            }
            fingerIDs.insert(touch.id)
            return true
        }
    }

    mutating func reset() {
        fingerIDs.removeAll()
        ignoredTouchIDs.removeAll()
    }

    private static func isAtEdge(_ touch: TrackpadTouch, margin: Float) -> Bool {
        touch.x <= margin || touch.x >= 1 - margin
            || touch.y <= margin || touch.y >= 1 - margin
    }
}

nonisolated struct TrackpadTouch {
    let id: Int32
    let state: Int32
    let x: Float
    let y: Float
    let total: Float
    let pressure: Float
    /// Length of the contact in millimetres.
    var majorAxis: Float = 0

    var isContact: Bool {
        state == MTTouchState.makeTouch.rawValue || state == MTTouchState.touching.rawValue
    }
}

private enum MTTouchState: Int32 {
    case notTracking = 0
    case startInRange = 1
    case hoverInRange = 2
    case makeTouch = 3
    case touching = 4
    case breakTouch = 5
    case lingerInRange = 6
    case outOfRange = 7
}
