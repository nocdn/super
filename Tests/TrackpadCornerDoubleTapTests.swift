import CoreGraphics
import Foundation

/// Keeps made-up gestures out of the person's runtime log.
enum SuperLog {
    static func info(_ message: String) {}
}

/// Plays made-up touches through the corner recognizer, one frame every 8 ms
/// like the trackpad. Never starts the trackpad listener or a real event tap.
private struct Pad {
    typealias Event = TrackpadCornerDoubleTap.Event

    static let size = CGSize(width: 124.8, height: 76.8)
    static let frame = 0.008

    var recognizer = TrackpadCornerDoubleTap(surface: size)
    var time: TimeInterval = 100
    var secondsSinceKeyPress: TimeInterval = 60
    var isButtonDown = false
    /// Fingers that stay on the trackpad while others tap.
    var held: [TrackpadTouch] = []
    var doubleTaps: [TrackpadCorner] = []
    private var nextID: Int32 = 1

    mutating func send(_ touches: [TrackpadTouch]) {
        let surroundings = TrackpadCornerDoubleTap.Surroundings(
            secondsSinceKeyPress: { [secondsSinceKeyPress] in secondsSinceKeyPress },
            isButtonDown: { [isButtonDown] in isButtonDown }
        )
        for case .doubleTapped(let corner) in recognizer.process(held + touches, at: time, surroundings: surroundings) {
            doubleTaps.append(corner)
        }
        time += Self.frame
    }

    mutating func wait(_ duration: TimeInterval) {
        for _ in 0..<max(1, Int((duration / Self.frame).rounded())) { send([]) }
    }

    /// Positions are millimetres from the bottom left.
    mutating func tap(
        _ x: CGFloat,
        _ y: CGFloat,
        for duration: TimeInterval = 0.064,
        movingBy travel: CGFloat = 0.3,
        pressure: Float = 40,
        length: Float = 8
    ) {
        nextID += 1
        let frames = max(2, Int((duration / Self.frame).rounded()))
        for index in 0..<frames {
            let progress = CGFloat(index) / CGFloat(frames - 1)
            send([touch(nextID, x + travel * progress, y,
                        pressure: index == 0 ? 0 : pressure, length: length)])
        }
    }

    mutating func doubleTap(_ x: CGFloat, _ y: CGFloat, pause: TimeInterval = 0.1) {
        tap(x, y)
        wait(pause)
        tap(x + 1, y + 1)
        wait(0.6)
    }
}

private func touch(
    _ id: Int32,
    _ x: CGFloat,
    _ y: CGFloat,
    pressure: Float = 40,
    length: Float = 8
) -> TrackpadTouch {
    TrackpadTouch(
        id: id,
        state: 4,
        x: Float(x / Pad.size.width),
        y: Float(y / Pad.size.height),
        total: 0.45,
        pressure: pressure,
        majorAxis: length
    )
}

@main
private enum TrackpadCornerDoubleTapTests {
    static func main() {
        eachCornerIsRecognized()
        tapsThatAreNotADoubleTapDoNothing()
        otherFingersAndPalmsDoNothing()
        restingContactsDoNotGetInTheWay()
        typingAndClickingDoNothing()
        theFirstTapsOwnClickDoesNotCount()
        repeatedTapsCountInPairs()
        theLayoutDecidesWhatCounts()
        everyActionIsInTheMenuOnce()
        cornerTapClicksAreSwallowedAndOthersAreNot()
        print("Trackpad corner double-tap tests passed")
    }

    private static func expect(
        _ expected: [TrackpadCorner],
        _ name: String,
        _ play: (inout Pad) -> Void
    ) {
        var pad = Pad()
        play(&pad)
        precondition(pad.doubleTaps == expected, "\(name): got \(pad.doubleTaps)")
    }

    private static func eachCornerIsRecognized() {
        expect([.topLeft], "top left") { $0.doubleTap(5, 72) }
        expect([.topRight], "top right") { $0.doubleTap(119, 72) }
        expect([.bottomLeft], "bottom left") { $0.doubleTap(5, 4) }
        expect([.bottomRight], "bottom right") { $0.doubleTap(119, 4) }
        expect([.topRight], "very edge") { $0.doubleTap(123.5, 75.5) }
        expect([.topRight], "quick") { $0.doubleTap(119, 72, pause: 0.05) }
        expect([.topRight], "unhurried") { $0.doubleTap(119, 72, pause: 0.3) }
    }

    private static func tapsThatAreNotADoubleTapDoNothing() {
        expect([], "single tap") { $0.tap(119, 72); $0.wait(1) }
        expect([], "too far apart in time") { $0.doubleTap(119, 72, pause: 0.45) }
        expect([], "different corners") { $0.tap(119, 72); $0.wait(0.1); $0.tap(119, 4); $0.wait(1) }
        expect([], "middle of an edge") { $0.doubleTap(60, 74) }
        expect([], "just outside the corner") { $0.doubleTap(108, 72) }
        expect([], "double-tap in the middle") { $0.doubleTap(60, 38) }
        expect([], "long press") {
            $0.tap(119, 72, for: 0.4); $0.wait(0.1); $0.tap(119, 72); $0.wait(1)
        }
        expect([], "pointer strokes that start in a corner") {
            $0.tap(5, 4, for: 0.12, movingBy: 20); $0.wait(0.1); $0.tap(5, 4, for: 0.12, movingBy: 20); $0.wait(1)
        }
        expect([], "one touch that flickers") { $0.tap(119, 72); $0.wait(0.008); $0.tap(119, 72); $0.wait(1) }
        expect([], "a tap elsewhere in between") {
            $0.tap(119, 72); $0.wait(0.05); $0.tap(60, 38, for: 0.03); $0.wait(0.05); $0.tap(119, 72); $0.wait(1)
        }
    }

    private static func otherFingersAndPalmsDoNothing() {
        expect([], "palm") {
            $0.tap(119, 4, length: 15); $0.wait(0.1); $0.tap(119, 4, length: 15); $0.wait(1)
        }
        expect([], "pressureless edge contact") {
            $0.tap(119, 4, pressure: 1); $0.wait(0.1); $0.tap(119, 4, pressure: 1); $0.wait(1)
        }
        expect([], "two fingers together") { pad in
            for _ in 0..<2 {
                let id = Int32(500 + pad.time)
                for _ in 0..<8 { pad.send([touch(id, 119, 72), touch(id + 1, 100, 72)]) }
                pad.wait(0.1)
            }
            pad.wait(1)
        }
        expect([], "a finger moving the pointer") { pad in
            // The other finger landed only just before, so it isn't resting.
            pad.held = [touch(900, 60, 38)]
            pad.wait(0.1)
            pad.doubleTap(119, 72)
        }
    }

    private static func restingContactsDoNotGetInTheWay() {
        expect([.topRight], "resting thumb") { pad in
            pad.held = [touch(900, 60, 6)]
            pad.wait(1)
            pad.doubleTap(119, 72)
        }
        expect([], "a resting finger that starts moving") { pad in
            pad.held = [touch(900, 60, 38)]
            pad.wait(1)
            pad.tap(119, 72)
            pad.wait(0.1)
            // It moves during the second tap: that hand is using the trackpad.
            pad.send([touch(901, 119, 72)])
            pad.held = [touch(900, 66, 38)]
            for _ in 0..<6 { pad.send([touch(901, 119, 72)]) }
            pad.wait(1)
        }
    }

    private static func typingAndClickingDoNothing() {
        expect([], "while typing") { $0.secondsSinceKeyPress = 0.2; $0.doubleTap(119, 72) }
        expect([], "key pressed between the taps") {
            $0.tap(119, 72); $0.wait(0.1); $0.secondsSinceKeyPress = 0.05; $0.tap(119, 72); $0.wait(1)
        }
        expect([], "physical double-click") { pad in
            for _ in 0..<2 {
                let id = Int32(700 + pad.time)
                pad.send([touch(id, 5, 4)])
                pad.isButtonDown = true
                for _ in 0..<6 { pad.send([touch(id, 5, 4)]) }
                pad.isButtonDown = false
                pad.wait(0.1)
            }
            pad.wait(1)
        }
    }

    private static func theFirstTapsOwnClickDoesNotCount() {
        expect([.topRight], "tap click during the second tap") { pad in
            pad.tap(119, 72)
            pad.wait(0.05)
            for index in 0..<8 {
                pad.isButtonDown = index == 1 || index == 2
                pad.send([touch(800, 119, 72)])
            }
            pad.wait(1)
        }
    }

    private static func repeatedTapsCountInPairs() {
        expect([.topRight], "three taps") { pad in
            for _ in 0..<3 { pad.tap(119, 72); pad.wait(0.1) }
            pad.wait(1)
        }
        expect([.topRight, .topRight], "four taps") { pad in
            for _ in 0..<4 { pad.tap(119, 72); pad.wait(0.1) }
            pad.wait(1)
        }
    }

    private static func theLayoutDecidesWhatCounts() {
        expect([], "a disabled corner") { pad in
            pad.recognizer.layout.activeCorners = [.topLeft]
            pad.doubleTap(119, 72)
        }
        expect([.topRight], "a larger corner") { pad in
            pad.recognizer.layout.size = 25
            pad.doubleTap(104, 56)
        }
        expect([], "a smaller corner") { pad in
            pad.recognizer.layout.size = 6
            pad.doubleTap(115, 68)
        }
        // At the largest size the corners still don't meet.
        let layout = TrackpadCornerLayout(size: CGFloat(TrackpadCornerLayout.sizeRange.upperBound))
        precondition(layout.activeCorner(at: CGPoint(x: 5, y: Pad.size.height / 2), on: Pad.size) == nil)
        for corner in TrackpadCorner.allCases {
            let area = layout.area(of: corner, on: Pad.size)
            precondition(layout.activeCorner(at: CGPoint(x: area.midX, y: area.midY), on: Pad.size) == corner)
        }
    }

    private static func everyActionIsInTheMenuOnce() {
        let listed = [.disabled] + TrackpadCornerAction.sections.flatMap(\.actions)
        precondition(listed.count == TrackpadCornerAction.allCases.count)
        precondition(Set(listed) == Set(TrackpadCornerAction.allCases))
        precondition(Set(listed.map(\.title)).count == listed.count)
    }

    private static func cornerTapClicksAreSwallowedAndOthersAreNot() {
        var clicks = CornerTapClicks()
        // An ordinary click.
        precondition(!clicks.swallowsPress(at: 1, isOtherFingerDown: false))
        precondition(!clicks.swallowsRelease())

        // Both clicks of a corner double-tap, then an ordinary one.
        clicks.cornerTapLifted(at: 2)
        precondition(clicks.swallowsPress(at: 2.01, isOtherFingerDown: false))
        precondition(clicks.swallowsRelease())
        clicks.cornerTapLifted(at: 2.2)
        precondition(clicks.swallowsPress(at: 2.21, isOtherFingerDown: false))
        precondition(clicks.swallowsRelease())
        precondition(!clicks.swallowsPress(at: 2.3, isOtherFingerDown: false))
        precondition(!clicks.swallowsRelease())

        // Another finger is pressing.
        clicks.cornerTapLifted(at: 3)
        precondition(!clicks.swallowsPress(at: 3.05, isOtherFingerDown: true))
        precondition(!clicks.swallowsRelease())

        // macOS never sent the tap's click: the next real one is safe.
        clicks.reset()
        clicks.cornerTapLifted(at: 4)
        precondition(!clicks.swallowsPress(at: 4 + CornerTapClicks.allowance + 0.01, isOtherFingerDown: false))

        // Another touch lands before the tap's click: a click now is that touch's.
        clicks.cornerTapLifted(at: 5)
        clicks.otherTouchLanded()
        precondition(!clicks.swallowsPress(at: 5.1, isOtherFingerDown: false))

        // A lost release must not eat a later one.
        clicks.cornerTapLifted(at: 6)
        precondition(clicks.swallowsPress(at: 6.01, isOtherFingerDown: false))
        precondition(!clicks.swallowsPress(at: 8, isOtherFingerDown: false))
        precondition(!clicks.swallowsRelease())
    }
}
