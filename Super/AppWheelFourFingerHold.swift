import CoreGraphics
import Foundation

/// Recognizes four fingers on the trackpad, then reports how they move and when they lift.
/// Positions are normalized to the trackpad, from 0 to 1, with y pointing up.
///
/// It begins as soon as the fourth finger lands, so the wheel opens without delay. A quick tap just
/// flashes the wheel, because lifting straight away leaves the pointer in the hub, which cancels.
nonisolated struct AppWheelFourFingerHold {
    struct Contact: Sendable {
        let id: Int32
        let position: CGPoint
    }

    enum Event: Equatable {
        case began
        case moved(CGVector)
        case ended
    }

    /// A finger can briefly lose contact mid-slide, so one lift only ends the gesture if it lasts.
    private static let liftGrace: TimeInterval = 0.05
    private static let fingerCount = 4

    private enum State {
        case idle
        case held(last: [Int32: CGPoint], tooFewSince: TimeInterval?)
        /// Nothing can begin until every finger is off the trackpad.
        case waitingForLift
    }

    private var state = State.idle

    mutating func process(_ contacts: [Contact], at time: TimeInterval) -> Event? {
        switch state {
        case .idle:
            if contacts.count == Self.fingerCount {
                state = .held(last: Self.positions(of: contacts), tooFewSince: nil)
                return .began
            }
            if contacts.count > Self.fingerCount {
                state = .waitingForLift
            }
            return nil

        case .held(let last, let tooFewSince):
            let current = Self.positions(of: contacts)
            if contacts.isEmpty {
                state = .idle
                return .ended
            }
            guard contacts.count >= Self.fingerCount else {
                let since = tooFewSince ?? time
                if time - since >= Self.liftGrace {
                    state = .waitingForLift
                    return .ended
                }
                state = .held(last: current, tooFewSince: since)
                return nil
            }
            state = .held(last: current, tooFewSince: nil)
            return Self.averageMovement(from: last, to: current).map(Event.moved)

        case .waitingForLift:
            if contacts.isEmpty { state = .idle }
            return nil
        }
    }

    private static func positions(of contacts: [Contact]) -> [Int32: CGPoint] {
        Dictionary(contacts.map { ($0.id, $0.position) }, uniquingKeysWith: { _, latest in latest })
    }

    /// Only compares fingers present in both frames. A plain centroid would jump whenever a finger
    /// lands or lifts.
    private static func averageMovement(from last: [Int32: CGPoint], to current: [Int32: CGPoint]) -> CGVector? {
        let movements = current.compactMap { id, position in
            last[id].map { CGVector(dx: position.x - $0.x, dy: position.y - $0.y) }
        }
        guard !movements.isEmpty else { return nil }
        let count = CGFloat(movements.count)
        let average = CGVector(dx: movements.map(\.dx).reduce(0, +) / count,
                               dy: movements.map(\.dy).reduce(0, +) / count)
        return average == .zero ? nil : average
    }
}
