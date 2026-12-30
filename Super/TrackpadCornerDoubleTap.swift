import CoreGraphics
import Foundation

nonisolated enum TrackpadCorner: String, CaseIterable, Sendable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
}

/// Recognizes one finger tapping the same trackpad corner twice.
///
/// Corners sit where palms and thumbs rest, and an action may lock the Mac, so
/// anything that isn't clearly two short, still fingertip taps is ignored:
/// other moving fingers, palms, stray edge contacts, clicks, and touches while
/// typing. A finger or palm that is merely resting doesn't get in the way.
nonisolated struct TrackpadCornerDoubleTap {
    enum Event: Equatable, Sendable {
        /// A finger that could become a tap touched a corner.
        case landed(TrackpadCorner)
        /// Any other touch, which may bring a click of its own.
        case otherTouchLanded
        case tapped(TrackpadCorner)
        case doubleTapped(TrackpadCorner)
    }

    /// What the rest of the system knows about the moment a frame arrived.
    struct Surroundings {
        var secondsSinceKeyPress: () -> TimeInterval
        var isButtonDown: () -> Bool
    }

    static let maxTapDuration: TimeInterval = 0.25
    /// From one tap lifting to the next landing. Shorter is one touch
    /// flickering, not two.
    static let pauseBetweenTaps: ClosedRange<TimeInterval> = 0.03...0.35
    static let maxTapTravel: CGFloat = 3
    /// Fingertips measure 7 to 12.6 mm across, palms and wrists more.
    static let maxContactLength: Float = 13
    /// Palms brushing an edge register almost no pressure; taps do.
    static let minPeakPressure: Float = 8
    static let quietTimeAfterTyping: TimeInterval = 0.5
    /// With Tap to click on, the first tap's click can arrive during the second
    /// tap. That lasts an instant; pressing the trackpad takes at least 70 ms.
    static let minPressDuration: TimeInterval = 0.03
    static let restingAge: TimeInterval = 0.5
    static let restingTravel: CGFloat = 2

    private struct Contact {
        let start: CGPoint
        let startTime: TimeInterval
        var position: CGPoint
        var travel: CGFloat = 0
        var peakPressure: Float
        var buttonDownSince: TimeInterval?

        func isResting(at time: TimeInterval) -> Bool {
            time - startTime >= TrackpadCornerDoubleTap.restingAge
                && travel <= TrackpadCornerDoubleTap.restingTravel
        }
    }

    private struct Candidate {
        let id: Int32
        let corner: TrackpadCorner
        /// Where the resting contacts were when this finger landed.
        let others: [Int32: CGPoint]
    }

    /// The trackpad's surface in millimetres.
    let surface: CGSize
    var layout: TrackpadCornerLayout
    private var contacts: [Int32: Contact] = [:]
    private var candidate: Candidate?
    private var lastTap: (corner: TrackpadCorner, time: TimeInterval)?

    init(surface: CGSize, layout: TrackpadCornerLayout = TrackpadCornerLayout()) {
        self.surface = surface
        self.layout = layout
    }

    /// Whether anything but a possible corner tap or a resting contact is on the trackpad.
    func hasOtherActiveContact(at time: TimeInterval) -> Bool {
        contacts.contains { $0.key != candidate?.id && !$0.value.isResting(at: time) }
    }

    mutating func reset() {
        contacts = [:]
        giveUp()
    }

    mutating func process(
        _ touches: [TrackpadTouch],
        at time: TimeInterval,
        surroundings: Surroundings
    ) -> [Event] {
        var events: [Event] = []
        let current = touches.filter(\.isContact)

        let liftedIDs = Set(contacts.keys).subtracting(current.map(\.id))
        for id in liftedIDs {
            guard let contact = contacts.removeValue(forKey: id), let candidate, candidate.id == id else { continue }
            if let event = finish(candidate, contact, at: time, surroundings: surroundings) {
                events.append(event)
            }
        }

        for touch in current {
            if contacts[touch.id] != nil {
                update(touch, at: time, surroundings: surroundings)
            } else if let corner = land(touch, at: time, surroundings: surroundings) {
                events.append(.landed(corner))
            } else {
                events.append(.otherTouchLanded)
            }
        }
        return events
    }

    private mutating func land(
        _ touch: TrackpadTouch,
        at time: TimeInterval,
        surroundings: Surroundings
    ) -> TrackpadCorner? {
        let position = position(of: touch)
        let isAlone = candidate == nil && !hasOtherActiveContact(at: time)
        let others = contacts.mapValues(\.position)
        contacts[touch.id] = Contact(
            start: position,
            startTime: time,
            position: position,
            peakPressure: touch.pressure
        )

        guard isAlone,
              let corner = layout.activeCorner(at: position, on: surface),
              touch.majorAxis <= Self.maxContactLength,
              surroundings.secondsSinceKeyPress() >= Self.quietTimeAfterTyping else {
            giveUp()
            return nil
        }
        if let lastTap, lastTap.corner != corner || !Self.pauseBetweenTaps.contains(time - lastTap.time) {
            self.lastTap = nil
        }
        candidate = Candidate(id: touch.id, corner: corner, others: others)
        return corner
    }

    private mutating func update(_ touch: TrackpadTouch, at time: TimeInterval, surroundings: Surroundings) {
        guard var contact = contacts[touch.id] else { return }
        contact.position = position(of: touch)
        contact.travel = max(contact.travel, Self.distance(contact.start, contact.position))
        contact.peakPressure = max(contact.peakPressure, touch.pressure)
        if candidate?.id == touch.id {
            contact.buttonDownSince = surroundings.isButtonDown() ? contact.buttonDownSince ?? time : nil
        }
        contacts[touch.id] = contact

        guard let candidate else { return }
        if candidate.id == touch.id {
            if contact.travel > Self.maxTapTravel
                || time - contact.startTime > Self.maxTapDuration
                || touch.majorAxis > Self.maxContactLength
                || contact.buttonDownSince.map({ time - $0 >= Self.minPressDuration }) ?? false {
                giveUp()
            }
        } else if let start = candidate.others[touch.id],
                  Self.distance(start, contact.position) > Self.restingTravel {
            // The finger that was resting is in use after all.
            giveUp()
        }
    }

    private mutating func finish(
        _ candidate: Candidate,
        _ contact: Contact,
        at time: TimeInterval,
        surroundings: Surroundings
    ) -> Event? {
        self.candidate = nil
        guard time - contact.startTime <= Self.maxTapDuration,
              contact.peakPressure >= Self.minPeakPressure,
              surroundings.secondsSinceKeyPress() >= Self.quietTimeAfterTyping else {
            lastTap = nil
            return nil
        }
        if lastTap?.corner == candidate.corner {
            lastTap = nil
            return .doubleTapped(candidate.corner)
        }
        lastTap = (candidate.corner, time)
        return .tapped(candidate.corner)
    }

    private mutating func giveUp() {
        candidate = nil
        lastTap = nil
    }

    /// y points up, away from the person.
    private func position(of touch: TrackpadTouch) -> CGPoint {
        CGPoint(x: CGFloat(touch.x) * surface.width, y: CGFloat(touch.y) * surface.height)
    }

    private static func distance(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
        hypot(second.x - first.x, second.y - first.y)
    }
}
