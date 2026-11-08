import Foundation

// This standalone runner never installs the listener or posts real input, and
// must not write synthetic test gestures into the user's runtime log.
enum SuperLog {
    static func info(_ message: String) {}
    static func error(_ message: String) {}
    static func error(_ message: String, error: Error) {}
}

@main
private enum MiddleClickContactFilterTests {
    static func main() {
        restingEdgeContactDoesNotBlockRepeatedTaps()
        genuineFourthFingerIsNeverDropped()
        edgeContactBecomesAFingerWhenItMovesInward()
        appWheelSuppressesMiddleClickUntilEveryFingerLifts()
        appWheelCanClaimAnExistingTapBeforeRelease()
        print("Middle click contact filter tests passed")
    }

    private static let fingers = [touch(1, x: 0.3), touch(2, x: 0.5), touch(3, x: 0.7)]

    private static func appWheelSuppressesMiddleClickUntilEveryFingerLifts() {
        var clicks = 0
        var wheelEnabled = true
        let controller = MiddleClickController(postClick: { clicks += 1 })
        controller.shouldSuppressTap = { wheelEnabled }
        controller.processTouches(fingers, at: 0, frame: 1)
        wheelEnabled = false
        controller.processTouches(fingers, at: 0.02, frame: 2)
        controller.processTouches([], at: 0.08, frame: 3)
        precondition(clicks == 0, "releasing the wheel must not also middle click")
        controller.processTouches(fingers, at: 1, frame: 4)
        controller.processTouches([], at: 1.08, frame: 5)
        precondition(clicks == 1, "middle click resumes for new taps with the wheel gesture disabled")
    }

    private static func appWheelCanClaimAnExistingTapBeforeRelease() {
        var clicks = 0
        let controller = MiddleClickController(postClick: { clicks += 1 })
        controller.processTouches(fingers, at: 0, frame: 1)
        controller.shouldSuppressTap = { true }
        controller.processTouches([], at: 0.08, frame: 2)
        precondition(clicks == 0, "enabling the wheel before release cancels a pending middle click")
    }

    private static func restingEdgeContactDoesNotBlockRepeatedTaps() {
        var clicks = 0
        let controller = MiddleClickController(postClick: { clicks += 1 })
        func send(_ touches: [TrackpadTouch], at time: Double) {
            controller.processTouches(touches, at: time, frame: Int(time * 1_000))
        }
        let edge = touch(9, x: 0.997, y: 0.006, pressure: 0)
        // The edge contact alone must not start the finger-gather timer.
        send([edge], at: 0)
        let resting = touch(9, x: 0.995, y: 0.008, pressure: 32)
        send(Array(fingers.prefix(2)) + [resting], at: 1)
        send(fingers + [resting], at: 1.02)
        send([resting], at: 1.08)
        send(fingers + [resting], at: 2)
        send([resting], at: 2.08)
        precondition(clicks == 2)
        // A stray contact arriving mid-tap is filtered too.
        send(fingers, at: 3)
        send(fingers + [edge], at: 3.01)
        send([edge], at: 3.08)
        precondition(clicks == 3)
    }

    private static func genuineFourthFingerIsNeverDropped() {
        var clicks = 0
        let controller = MiddleClickController(postClick: { clicks += 1 })
        func send(_ touches: [TrackpadTouch], at time: Double) {
            controller.processTouches(touches, at: time, frame: Int(time * 1_000))
        }
        let palm = touch(9, x: 0.997, y: 0.006, pressure: 0)
        send([palm], at: 0)
        // Low pressure alone is not enough: interior contacts are real fingers.
        send(fingers + [touch(4, x: 0.8, pressure: 0), palm], at: 1)
        send(fingers + [palm], at: 1.03)
        send([palm], at: 1.08)
        precondition(clicks == 0)
        // A deliberate fourth finger at an edge cancels an already active tap.
        send(fingers + [palm], at: 2)
        send(fingers + [touch(4, x: 0.997, pressure: 25), palm], at: 2.02)
        send([palm], at: 2.08)
        precondition(clicks == 0)
        // Cancellation clears when the fingers lift, even if the palm doesn't.
        send(fingers + [palm], at: 3)
        send([palm], at: 3.08)
        precondition(clicks == 1)
    }

    private static func edgeContactBecomesAFingerWhenItMovesInward() {
        var filter = MiddleClickContactFilter()
        _ = filter.contacts(in: [touch(9, x: 0.997, pressure: 0)])
        precondition(filter.contacts(in: fingers + [touch(9, x: 0.97)]).count == 3)
        precondition(filter.contacts(in: fingers + [touch(9, x: 0.9)]).count == 4)
        // Once accepted, a finger stays real even at a pressureless edge.
        precondition(filter.contacts(in: fingers + [touch(9, x: 0.997, pressure: 0)]).count == 4)
        _ = filter.contacts(in: [])
        // Released IDs may be reused for genuine fingers.
        precondition(filter.contacts(in: [touch(9, x: 0.997, pressure: 25)]).count == 1)
    }

    private static func touch(
        _ id: Int32, x: Float, y: Float = 0.5, pressure: Float = 20
    ) -> TrackpadTouch {
        TrackpadTouch(id: id, state: 4, x: x, y: y, total: 0.5, pressure: pressure)
    }
}
