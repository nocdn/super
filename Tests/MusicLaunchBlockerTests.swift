import AppKit

// This runner links only the blocker, never Super's preferences, credentials,
// networking, or production log file.
@MainActor
enum SuperLog {
    static var warnings: [String] = []
    static func info(_ message: String) {}
    static func warning(_ message: String) { warnings.append(message) }
}

@MainActor
private final class FakeApplication: MusicLaunchBlockerApplication {
    let bundleIdentifier: String?
    let processIdentifier: pid_t
    var isTerminated = false
    var terminateAfter: Int? = 1
    private(set) var hideCount = 0
    private(set) var terminationCount = 0

    init(_ identifier: String? = "com.apple.Music", pid: pid_t = 100) {
        bundleIdentifier = identifier
        processIdentifier = pid
    }

    func hide() -> Bool {
        hideCount += 1
        return true
    }

    func forceTerminate() -> Bool {
        terminationCount += 1
        if let terminateAfter, terminationCount >= terminateAfter {
            isTerminated = true
        }
        return isTerminated
    }
}

@MainActor
private final class Fixture {
    let center = NotificationCenter()
    var applications: [any MusicLaunchBlockerApplication] = []
    private(set) var scanCount = 0
    lazy var controller = MusicLaunchBlockerController(
        notificationCenter: center,
        runningApplications: { [unowned self] in
            scanCount += 1
            return applications
        },
        retryDelays: [.milliseconds(10), .milliseconds(10), .milliseconds(10)]
    )

    func post(_ name: Notification.Name, application: FakeApplication) {
        center.post(name: name, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: application])
    }
}

@main
private enum MusicLaunchBlockerTests {
    @MainActor
    static func main() async throws {
        startupTargetsOnlyAppleMusic()
        allLaunchSignalsAreHandled()
        wakeAndSessionChangesRescan()
        enablingIsIdempotentAndDisablingRemovesObservers()
        try await earlyTerminationFailureIsRetried()
        try await duplicateSignalsShareBoundedRetries()
        try await disableAndReenableInvalidateOldRetries()
        try await deallocationCancelsRetries()
        print("Music launch blocker tests passed (8 scenarios)")
    }

    @MainActor
    private static func startupTargetsOnlyAppleMusic() {
        let fixture = Fixture()
        let music = FakeApplication()
        let others = [
            FakeApplication("org.videolan.vlc", pid: 101),
            FakeApplication("com.spotify.client", pid: 102),
            FakeApplication("com.apple.Music.helper", pid: 103),
            FakeApplication(nil, pid: 104),
        ]
        let terminatedMusic = FakeApplication(pid: 105)
        terminatedMusic.isTerminated = true
        fixture.applications = [music, terminatedMusic] + others
        fixture.controller.setEnabled(true)
        expect(music.terminationCount == 1 && music.hideCount == 1, "Music already running must be blocked")
        expect(terminatedMusic.terminationCount == 0, "Do not act on exited apps")
        expect(others.allSatisfy { $0.terminationCount == 0 && $0.hideCount == 0 }, "Leave all other players and helpers alone")
        fixture.controller.setEnabled(false)
    }

    @MainActor
    private static func allLaunchSignalsAreHandled() {
        let fixture = Fixture()
        fixture.controller.setEnabled(true)
        for name in [
            NSWorkspace.willLaunchApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
        ] {
            let music = FakeApplication()
            fixture.post(name, application: music)
            expect(music.isTerminated, "Handle \(name.rawValue) even if the running-app scan missed it")
            let player = FakeApplication("com.spotify.client")
            fixture.post(name, application: player)
            expect(player.terminationCount == 0, "Other players must keep working")
        }
        fixture.center.post(name: NSWorkspace.willLaunchApplicationNotification, object: nil)
        fixture.center.post(
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: "invalid payload"]
        )
        fixture.controller.setEnabled(false)
    }

    @MainActor
    private static func wakeAndSessionChangesRescan() {
        let fixture = Fixture()
        fixture.controller.setEnabled(true)
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            let music = FakeApplication()
            fixture.applications = [music]
            fixture.center.post(name: name, object: nil)
            expect(music.isTerminated, "Catch a launch missed during \(name.rawValue)")
        }
        fixture.controller.setEnabled(false)
    }

    @MainActor
    private static func enablingIsIdempotentAndDisablingRemovesObservers() {
        let fixture = Fixture()
        fixture.controller.setEnabled(true)
        fixture.controller.setEnabled(true)
        expect(fixture.scanCount == 1, "Repeated activation must not rescan or duplicate observers")
        let music = FakeApplication()
        music.terminateAfter = nil
        fixture.post(NSWorkspace.willLaunchApplicationNotification, application: music)
        expect(music.terminationCount == 1, "Only one observer per launch signal")
        fixture.controller.setEnabled(false)
        fixture.post(NSWorkspace.didLaunchApplicationNotification, application: music)
        fixture.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        expect(music.terminationCount == 1 && fixture.scanCount == 1, "Disabled means no termination or scanning")
    }

    @MainActor
    private static func earlyTerminationFailureIsRetried() async throws {
        let fixture = Fixture()
        let music = FakeApplication()
        music.terminateAfter = 2
        fixture.controller.setEnabled(true)
        fixture.post(NSWorkspace.willLaunchApplicationNotification, application: music)
        try await waitUntil { music.isTerminated }
        expect(music.terminationCount == 2, "Retry an early launch that could not be stopped yet")
        fixture.controller.setEnabled(false)
    }

    @MainActor
    private static func duplicateSignalsShareBoundedRetries() async throws {
        let fixture = Fixture()
        let music = FakeApplication()
        music.terminateAfter = nil
        let warningsBefore = SuperLog.warnings.count
        fixture.controller.setEnabled(true)
        fixture.post(NSWorkspace.willLaunchApplicationNotification, application: music)
        fixture.post(NSWorkspace.didLaunchApplicationNotification, application: music)
        try await waitUntil { SuperLog.warnings.count > warningsBefore }
        let attemptsAfterRetries = music.terminationCount
        try await Task.sleep(for: .milliseconds(60))
        expect(attemptsAfterRetries == 4 && music.terminationCount == attemptsAfterRetries, "One bounded retry sequence, with no ongoing polling")
        expect(SuperLog.warnings.count == warningsBefore + 1, "Report a failed block once")
        fixture.controller.setEnabled(false)
    }

    @MainActor
    private static func disableAndReenableInvalidateOldRetries() async throws {
        let fixture = Fixture()
        let oldMusic = FakeApplication()
        oldMusic.terminateAfter = nil
        fixture.controller.setEnabled(true)
        fixture.post(NSWorkspace.willLaunchApplicationNotification, application: oldMusic)
        // Let the old task enter its sleep before cancelling it.
        await Task.yield()
        fixture.controller.setEnabled(false)
        fixture.controller.setEnabled(true)
        let newMusic = FakeApplication(pid: oldMusic.processIdentifier)
        newMusic.terminateAfter = 3
        fixture.post(NSWorkspace.willLaunchApplicationNotification, application: newMusic)
        try await waitUntil { newMusic.isTerminated }
        expect(oldMusic.terminationCount == 1, "Cancelled retries must not act on the old application")
        expect(newMusic.terminationCount == 3, "Old cleanup must not cancel a new process's retry sequence")
        fixture.controller.setEnabled(false)
    }

    @MainActor
    private static func deallocationCancelsRetries() async throws {
        let center = NotificationCenter()
        let music = FakeApplication()
        music.terminateAfter = nil
        var controller: MusicLaunchBlockerController? = MusicLaunchBlockerController(
            notificationCenter: center,
            runningApplications: { [] },
            retryDelays: [.milliseconds(10), .milliseconds(10)]
        )
        weak let reference = controller
        controller?.setEnabled(true)
        center.post(
            name: NSWorkspace.willLaunchApplicationNotification,
            object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: music]
        )
        await Task.yield()
        controller = nil
        expect(reference == nil, "Observers and pending tasks must not retain the controller")
        try await Task.sleep(for: .milliseconds(60))
        expect(music.terminationCount == 1, "Deallocation must cancel delayed work")
    }

    @MainActor
    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        expect(condition(), "Timed out waiting for the blocker")
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard condition else { fatalError(message, line: line) }
    }
}
