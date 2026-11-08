import Carbon.HIToolbox
import CoreGraphics
import Foundation

@main
private enum AppWheelTests {
    static func main() {
        threeFingerHoldOpensOnlyForAStillHold()
        threeFingerHoldReportsMovement()
        threeFingerHoldEndsWhenFingersLift()
        threeFingerHoldNeedsAFullLiftToReopen()
        fourthFingerCancelsForMissionControl()
        fourthFingerTapIsReportedOncePerLanding()
        geometryHitsTheRightWedge()
        placementStartsInLaunchOrder()
        placementLearnsFromChoices()
        placementSurvivesAppsOpeningAndClosing()
        placementResolvesContests()
        placementAdaptsAndFades()
        placementIsStable()
        placementSurvivesStorage()
        shortcutValidationAndStorage()
        chordMatchesThePhysicalSide()
        chordWorksWhenTheKeyIsRemappedToHyper()
        chordReleasesWhenEitherKeyLifts()
        chordKeepsSwallowingUntilTheKeyLifts()
        chordCanBeSuspended()
        chordResynchronizesAfterMissedEvents()
        print("App Wheel tests passed")
    }

    // MARK: - Three-finger hold

    private typealias Contact = AppWheelThreeFingerHold.Contact
    private typealias HoldEvent = AppWheelThreeFingerHold.Event

    private static func fingers(_ count: Int, at point: CGPoint = CGPoint(x: 0.5, y: 0.5)) -> [Contact] {
        (0..<count).map { Contact(id: Int32($0 + 1), position: CGPoint(x: point.x + CGFloat($0) * 0.05, y: point.y)) }
    }

    private static func events(_ frames: [([Contact], TimeInterval)]) -> [HoldEvent] {
        var hold = AppWheelThreeFingerHold()
        return frames.compactMap { hold.process($0.0, at: $0.1) }
    }

    private static let heldFrames: [([Contact], TimeInterval)] = [(fingers(3), 0)]

    private static func threeFingerHoldOpensOnlyForAStillHold() {
        check(events(heldFrames) == [.began], "three fingers open on the very first frame")
        check(events([(fingers(1), 0), (fingers(2), 0.01)]).isEmpty, "one or two fingers don't open")
        check(events([(fingers(2), 0), (fingers(3), 0.02)]) == [.began], "the third finger landing opens")
        for count in [4, 5] {
            check(events([(fingers(count), 0), (fingers(count), 0.5), ([], 0.6)]).isEmpty, "four or more fingers landing together don't open")
            check(events([(fingers(count), 0), (fingers(3), 0.1), (fingers(3), 0.4)]).isEmpty, "lifting down to three doesn't open")
        }
        check(events([(fingers(3), 0), ([], 0.03)]) == [.began, .ended], "a quick tap opens and closes")
    }

    private static func threeFingerHoldReportsMovement() {
        let result = events(heldFrames + [(fingers(3, at: CGPoint(x: 0.6, y: 0.4)), 0.15)])
        guard result.count == 2, case .moved(let movement) = result[1] else {
            fail("movement should be reported, got \(result)")
        }
        check(abs(movement.dx - 0.1) < 0.00001 && abs(movement.dy + 0.1) < 0.00001, "movement is the fingers' average")
        check(events(heldFrames + [(fingers(2), 0.2), (fingers(3), 0.22)]) == [.began], "a returning finger doesn't jump the pointer")
    }

    private static func threeFingerHoldEndsWhenFingersLift() {
        check(events(heldFrames + [([], 0.2)]) == [.began, .ended], "lifting every finger ends")
        check(events(heldFrames + [(fingers(2), 0.2), (fingers(2), 0.26)]) == [.began, .ended], "a lasting lift ends")
        check(events(heldFrames + [(fingers(2), 0.2), (fingers(2), 0.22), (fingers(3), 0.23)]) == [.began], "a brief lift doesn't end")
    }

    private static func threeFingerHoldNeedsAFullLiftToReopen() {
        let afterEnding = heldFrames + [(fingers(2), 0.2), (fingers(2), 0.26), (fingers(3), 0.3), (fingers(3), 0.6)]
        check(events(afterEnding) == [.began, .ended], "no reopening without a full lift")
        check(events(afterEnding + [([], 0.7), (fingers(3), 0.8), (fingers(3), 0.95)]) == [.began, .ended, .began], "reopens after a full lift")
    }

    private static func fourthFingerCancelsForMissionControl() {
        let swipe = heldFrames + [(fingers(4, at: CGPoint(x: 0.5, y: 0.7)), 0.02),
                                  (fingers(3), 0.1), ([], 0.2)]
        check(events(swipe) == [.began, .cancelled], "adding a fourth finger cancels instead of moving or committing")
        check(events(swipe + [(fingers(3), 0.3)]) == [.began, .cancelled, .began], "a new three-finger gesture works after the swipe lifts")
    }

    private static func fourthFingerTapIsReportedOncePerLanding() {
        let tap = heldFrames + [(fingers(3), 0.3), (fingers(4), 0.4), (fingers(4), 0.45), (fingers(3), 0.5)]
        check(events(tap) == [.began, .extraFingerLanded], "a settled fourth finger reports one landing")
        check(events(tap + [(fingers(4), 0.7), (fingers(3), 0.75)]) == [.began, .extraFingerLanded, .extraFingerLanded],
              "each fourth-finger tap reports again")
        check(events(tap + [([], 0.8)]) == [.began, .extraFingerLanded, .ended], "lifting after a tap still ends")
        let moved = events(heldFrames + [(fingers(4), 0.4), (fingers(4, at: CGPoint(x: 0.6, y: 0.5)), 0.45)])
        guard moved.count == 3, case .moved = moved[2] else {
            fail("movement continues while the fourth finger is down, got \(moved)")
        }
        check(events(heldFrames + [(fingers(4), 0.4), (fingers(5), 0.45)]) == [.began, .extraFingerLanded, .cancelled],
              "a fifth finger cancels")
    }

    // MARK: - Geometry

    private static func geometryHitsTheRightWedge() {
        for count in [1, 2, 3, 5, 8, 12, 16, 24, 32] {
            let geometry = AppWheelGeometry(count: count, maxRadius: 475)
            check(geometry.wedgeIndex(atOffset: .zero) == nil, "the hub selects nothing with \(count) apps")
            check(geometry.radius <= 475, "the wheel fits the screen with \(count) apps")
            for wedge in 0..<count {
                let icon = geometry.iconCenter(ofWedge: wedge)
                check(geometry.wedgeIndex(atOffset: icon) == wedge, "an icon selects its own wedge with \(count) apps")
                let pastTheRim = CGPoint(x: icon.x * 10, y: icon.y * 10)
                check(geometry.wedgeIndex(atOffset: pastTheRim) == wedge, "past the rim selects with \(count) apps")
            }
        }
        check(AppWheelGeometry(count: 5, maxRadius: 475).wedgeIndex(atOffset: CGPoint(x: 0, y: 100)) == 0, "the first wedge is at the top")
        let sideBySide = AppWheelGeometry(count: 2, radius: 220, firstWedgeAngle: .pi)
        check(sideBySide.radius == 220, "a fixed radius is kept")
        check(sideBySide.wedgeIndex(atOffset: CGPoint(x: -150, y: 10)) == 0, "the first wedge can sit on the left")
        check(sideBySide.wedgeIndex(atOffset: CGPoint(x: 150, y: -10)) == 1, "the second wedge then sits on the right")
        for wedge in 0..<2 {
            check(sideBySide.wedgeIndex(atOffset: sideBySide.iconCenter(ofWedge: wedge)) == wedge, "a turned wheel's icons select their wedges")
        }
        check(AppWheelGeometry(count: 4, maxRadius: 475).wedgeIndex(atOffset: CGPoint(x: 100, y: 0)) == 1, "wedges go clockwise")
    }

    // MARK: - Placement

    private static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private static func keys(_ count: Int) -> [String] {
        (0..<count).map { "app\($0)" }
    }

    /// The wedge that `key` ends up in.
    private static func wedge(of key: String, in keys: [String], memory: AppWheelPlacementMemory, at now: Date = start) -> Int? {
        memory.arrangement(of: keys, at: now).firstIndex { keys[$0] == key }
    }

    /// How far a wedge is from an angle, in units of one wedge.
    private static func wedgesAway(wedge: Int, count: Int, fromFraction fraction: Double) -> Double {
        let position = Double(wedge) / Double(count)
        let difference = abs(position - fraction)
        return min(difference, 1 - difference) * Double(count)
    }

    private static func choose(_ key: String, wedge: Int, count: Int, times: Int, in memory: inout AppWheelPlacementMemory) {
        for _ in 0..<times {
            memory.recordChoice(of: key, wedge: wedge, count: count, at: start)
        }
    }

    private static func placementStartsInLaunchOrder() {
        for count in [0, 1, 2, 3, 5, 8, 16, 32] {
            check(AppWheelPlacementMemory().arrangement(of: keys(count), at: start) == Array(0..<count), "no history keeps launch order with \(count) apps")
        }
    }

    private static func placementLearnsFromChoices() {
        var memory = AppWheelPlacementMemory()
        // The launch-order app at wedge 0 is used from the bottom of an 8-app wheel.
        choose("app0", wedge: 4, count: 8, times: 5, in: &memory)
        check(wedge(of: "app0", in: keys(8), memory: memory) == 4, "a chosen app moves to where it was chosen")
    }

    private static func placementSurvivesAppsOpeningAndClosing() {
        var memory = AppWheelPlacementMemory()
        choose("t3", wedge: 4, count: 8, times: 20, in: &memory)      // bottom
        choose("rise", wedge: 7, count: 8, times: 20, in: &memory)    // top left
        choose("finder", wedge: 2, count: 8, times: 20, in: &memory)  // right

        for count in 3...20 {
            let others = (0..<max(0, count - 3)).map { "other\($0)" }
            // Whichever way round they launched.
            for names in [["t3", "rise", "finder"] + others, others + ["finder", "rise", "t3"]] {
                // The nearest wedge, or the one beside it when the wheel is too small to fit them all.
                let allowed = 1.01
                check(wedgesAway(wedge: wedge(of: "t3", in: names, memory: memory)!, count: count, fromFraction: 0.5) <= allowed, "T3 stays near the bottom with \(count) apps")
                check(wedgesAway(wedge: wedge(of: "rise", in: names, memory: memory)!, count: count, fromFraction: 7.0 / 8) <= allowed, "Rise stays near the top left with \(count) apps")
                check(wedgesAway(wedge: wedge(of: "finder", in: names, memory: memory)!, count: count, fromFraction: 0.25) <= allowed, "Finder stays near the right with \(count) apps")
            }
        }
    }

    private static func placementResolvesContests() {
        var memory = AppWheelPlacementMemory()
        choose("favourite", wedge: 0, count: 8, times: 30, in: &memory)
        choose("occasional", wedge: 0, count: 8, times: 2, in: &memory)
        let names = ["occasional", "favourite"] + keys(6)
        check(wedge(of: "favourite", in: names, memory: memory) == 0, "the more-used app wins a contested wedge")
        let runnerUp = wedge(of: "occasional", in: names, memory: memory)!
        check(wedgesAway(wedge: runnerUp, count: 8, fromFraction: 0) == 1, "the other app settles right next to it")

        let order = memory.arrangement(of: names, at: start)
        check(Set(order) == Set(names.indices), "every app gets exactly one wedge")
    }

    private static func placementAdaptsAndFades() {
        var memory = AppWheelPlacementMemory()
        choose("app", wedge: 0, count: 8, times: 30, in: &memory)
        memory.recordChoice(of: "app", wedge: 4, count: 8, at: start)
        check(wedge(of: "app", in: ["app"] + keys(7), memory: memory) == 0, "one stray choice doesn't move an app")
        choose("app", wedge: 4, count: 8, times: 60, in: &memory)
        check(wedge(of: "app", in: ["app"] + keys(7), memory: memory) == 4, "a lasting change of habit does")

        var contested = AppWheelPlacementMemory()
        contested.recordChoice(of: "old", wedge: 0, count: 8, at: start)
        for _ in 0..<5 { contested.recordChoice(of: "old", wedge: 0, count: 8, at: start) }
        let muchLater = start.addingTimeInterval(86_400 * 300)
        contested.recordChoice(of: "new", wedge: 0, count: 8, at: muchLater)
        check(wedge(of: "new", in: ["old", "new"] + keys(6), memory: contested, at: muchLater) == 0, "a long-unused app gives way")
    }

    private static func placementIsStable() {
        var memory = AppWheelPlacementMemory()
        choose("app3", wedge: 1, count: 9, times: 10, in: &memory)
        choose("app5", wedge: 6, count: 9, times: 4, in: &memory)
        let names = keys(9)
        var previous = memory.arrangement(of: names, at: start)
        for _ in 0..<20 {
            memory.recordShown(previous.map { names[$0] })
            let next = memory.arrangement(of: names, at: start)
            check(next == previous, "a wheel that's only looked at doesn't reshuffle")
            previous = next
        }

        // An app that closes and reopens comes back to the same place.
        let closed = names.filter { $0 != "app7" }
        memory.recordShown(memory.arrangement(of: closed, at: start).map { closed[$0] })
        let before = wedge(of: "app3", in: names, memory: memory)
        check(before == wedge(of: "app3", in: closed + ["app7"], memory: memory), "launch order doesn't move a settled app")
    }

    private static func placementSurvivesStorage() {
        var memory = AppWheelPlacementMemory()
        check(memory.isEmpty, "a new memory is empty")
        choose("app", wedge: 3, count: 8, times: 3, in: &memory)
        memory.recordShown(keys(4))
        guard let data = try? JSONEncoder().encode(memory),
              let decoded = try? JSONDecoder().decode(AppWheelPlacementMemory.self, from: data) else {
            fail("the memory should survive storage")
        }
        check(decoded == memory, "the memory survives storage")

        var many = AppWheelPlacementMemory()
        many.recordShown((0..<300).map { "app\($0)" })
        many.recordChoice(of: "keeper", wedge: 0, count: 1, at: start)
        many.recordShown(["keeper"])
        guard let manyData = try? JSONEncoder().encode(many), manyData.count < 40_000 else {
            fail("the memory should stay small")
        }
        check(wedge(of: "keeper", in: ["keeper", "other"], memory: many) == 0, "pruning keeps apps that were chosen")
    }

    // MARK: - Shortcut

    private static let space = UInt16(kVK_Space)
    private static let rightCommand = DictatePhysicalModifier.rightCommand.keyCode
    private static let leftCommand = DictatePhysicalModifier.leftCommand.keyCode
    private static let hyper: DictateModifierFlags = [.command, .control, .option, .shift]

    private static func shortcutValidationAndStorage() {
        check(AppWheelShortcut.defaultShortcut.displayString == "Right ⌘ Space", "the default reads as Right ⌘ Space")
        check(AppWheelShortcut.defaultShortcut.validationError == nil, "the default is valid")
        check(AppWheelShortcut(keyCode: rightCommand, modifiers: []) == nil, "a modifier can't be the key")
        check(AppWheelShortcut(keyCode: UInt16(kVK_ANSI_A), modifiers: [])?.validationError != nil, "a plain letter is rejected")
        check(AppWheelShortcut(keyCode: space, modifiers: [])?.validationError != nil, "a plain Space is rejected")
        check(AppWheelShortcut(keyCode: UInt16(kVK_F13), modifiers: [])?.validationError == nil, "a plain function key is allowed")

        let shortcut = AppWheelShortcut(keyCode: UInt16(kVK_ANSI_K), modifiers: [.leftOption, .rightShift], keyLabel: "k")
        check(roundTrip(shortcut) == shortcut && roundTrip(shortcut)?.displayString == "Left ⌥ Right ⇧ K", "the shortcut survives storage")
        check(roundTrip(nil) == nil, "a cleared shortcut stays cleared")
    }

    private static func roundTrip(_ shortcut: AppWheelShortcut?) -> AppWheelShortcut? {
        guard let data = try? JSONEncoder().encode(StoredAppWheelShortcut(shortcut: shortcut)),
              let stored = try? JSONDecoder().decode(StoredAppWheelShortcut.self, from: data) else {
            fail("the shortcut should survive storage")
        }
        return stored.shortcut
    }

    private static func recognizer(_ shortcut: AppWheelShortcut? = .defaultShortcut) -> AppWheelChordRecognizer {
        AppWheelChordRecognizer(shortcut: shortcut)
    }

    private static func chordMatchesThePhysicalSide() {
        var chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        let down = chord.keyDown(keyCode: space, isRepeat: false, flags: .command)
        check(down == .init(swallow: true, transition: .pressed), "Right ⌘ Space opens and is swallowed")

        chord = recognizer()
        _ = chord.flagsChanged(keyCode: leftCommand, flags: .command)
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: .command) == .init(), "Left ⌘ Space still reaches Spotlight")

        chord = recognizer()
        _ = chord.flagsChanged(keyCode: leftCommand, flags: .command)
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: .command) == .init(), "both Commands don't match")

        chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        _ = chord.flagsChanged(keyCode: DictatePhysicalModifier.leftControl.keyCode, flags: [.command, .control])
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: [.command, .control]) == .init(), "the emoji picker chord doesn't match")

        chord = recognizer()
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: []) == .init(), "Space alone types a space")

        chord = recognizer(nil)
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: .command) == .init(), "no shortcut means nothing matches")
    }

    private static func chordWorksWhenTheKeyIsRemappedToHyper() {
        var chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: hyper)
        let down = chord.keyDown(keyCode: space, isRepeat: false, flags: hyper)
        check(down.transition == .pressed && down.swallow, "Hyper from Right ⌘ still opens")
        check(chord.flagsChanged(keyCode: rightCommand, flags: []).transition == .released, "releasing Hyper closes")
    }

    private static func chordReleasesWhenEitherKeyLifts() {
        var chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        _ = chord.keyDown(keyCode: space, isRepeat: false, flags: .command)
        check(chord.keyUp(keyCode: space) == .init(swallow: true, transition: .released), "lifting the key closes and is swallowed")
        check(chord.flagsChanged(keyCode: rightCommand, flags: []).transition == nil, "the later modifier lift does nothing more")

        chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        _ = chord.keyDown(keyCode: space, isRepeat: false, flags: .command)
        check(chord.flagsChanged(keyCode: rightCommand, flags: []).transition == .released, "lifting the modifier closes")
    }

    private static func chordKeepsSwallowingUntilTheKeyLifts() {
        var chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        _ = chord.keyDown(keyCode: space, isRepeat: false, flags: .command)
        check(chord.keyDown(keyCode: space, isRepeat: true, flags: .command) == .init(swallow: true), "repeats are swallowed")
        _ = chord.flagsChanged(keyCode: rightCommand, flags: [])
        check(chord.keyDown(keyCode: space, isRepeat: true, flags: []) == .init(swallow: true), "repeats stay swallowed after the modifier lifts")
        check(chord.keyUp(keyCode: space) == .init(swallow: true), "the final key-up is swallowed")
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: []) == .init(), "the next Space types normally")
        check(chord.keyUp(keyCode: space) == .init(), "and its key-up passes through")
    }

    private static func chordCanBeSuspended() {
        var chord = recognizer()
        chord.isSuspended = true
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: .command) == .init(), "recording a shortcut passes the chord through")
        chord.isSuspended = false
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: .command).transition == .pressed, "modifiers are still tracked while suspended")
    }

    private static func chordResynchronizesAfterMissedEvents() {
        var chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        _ = chord.keyDown(keyCode: space, isRepeat: false, flags: .command)
        let stillHeld = chord.resynchronize(heldModifiers: [.rightCommand], keyIsDown: { _ in true })
        check(stillHeld.transition == nil && chord.isHeld, "still held stays open")
        let released = chord.resynchronize(heldModifiers: [], keyIsDown: { _ in false })
        check(released.transition == .released && !chord.isHeld, "a missed release closes")

        chord = recognizer()
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        _ = chord.flagsChanged(keyCode: rightCommand, flags: .command)
        check(chord.keyDown(keyCode: space, isRepeat: false, flags: []) == .init(), "stale modifiers clear when the flags say so")
    }

    // MARK: - Helpers

    private static func check(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        fatalError("App Wheel test failed: \(message)")
    }
}
