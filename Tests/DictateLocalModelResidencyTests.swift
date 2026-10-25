import Foundation

// No models, preferences, Keychain or network clients are linked.
@main
@MainActor
private enum DictateLocalModelResidencyTests {
    static func main() async throws {
        try await selectionReleasesWithoutWaitingForIdleTimeout()
        try await selectionWaitsForLoadingRecordingAndTranscription()
        try await quickReselectionCancelsPendingRelease()
        try await reloadWaitsForWorkerRelease()
        try await recordingProtectsSelectedModelFromIdleTimeout()
        print("Dictate model residency tests passed (switching, active work, reselection, unload/reload, idle)")
    }

    private static func selectionReleasesWithoutWaitingForIdleTimeout() async throws {
        for delay: Duration? in [.seconds(120), nil] {
            var released = false
            let residency = DictateLocalModelResidency(idleDelay: delay) { reason in
                precondition(reason == .selectionChanged)
                released = true
            }
            residency.didLoad()
            residency.setSelected(false)
            try await waitUntil { released }
        }
    }

    private static func selectionWaitsForLoadingRecordingAndTranscription() async throws {
        var released = false
        let residency = DictateLocalModelResidency(idleDelay: .seconds(120)) { _ in released = true }
        let recording = UUID()
        residency.beginRecording(id: recording)
        residency.beginOperation() // Loading began before the selection changed.
        residency.setSelected(false)
        residency.didLoad()
        residency.beginOperation() // Transcription overlaps the load's completion.
        residency.endOperation()
        try await Task.sleep(for: .milliseconds(20))
        precondition(!released, "Switching must not interrupt an active recording or load")
        residency.endRecording(id: recording)
        try await Task.sleep(for: .milliseconds(20))
        precondition(!released, "Releasing the recording must still protect transcription")
        residency.endOperation()
        try await waitUntil { released }
    }

    private static func quickReselectionCancelsPendingRelease() async throws {
        var released = false
        let residency = DictateLocalModelResidency(idleDelay: .seconds(120)) { _ in released = true }
        residency.didLoad()
        residency.setSelected(false)
        residency.setSelected(true)
        try await Task.sleep(for: .milliseconds(20))
        precondition(!released, "Returning to a model must cancel its pending release")
        residency.setSelected(false)
        try await waitUntil { released }
    }

    private static func reloadWaitsForWorkerRelease() async throws {
        let gate = Gate()
        var unloading = false
        var reloaded = false
        let residency = DictateLocalModelResidency(idleDelay: .seconds(120)) { _ in
            unloading = true
            await gate.wait()
        }
        residency.didLoad()
        residency.setSelected(false)
        try await waitUntil { unloading }
        residency.setSelected(true)
        let reload = Task {
            residency.beginOperation()
            defer { residency.endOperation() }
            await residency.waitForUnload()
            reloaded = true
            residency.didLoad()
        }
        try await Task.sleep(for: .milliseconds(20))
        precondition(!reloaded, "A new load must not race a worker still releasing its weights")
        gate.open()
        await reload.value
        precondition(reloaded)
        residency.didUnload()
    }

    private static func recordingProtectsSelectedModelFromIdleTimeout() async throws {
        var released = false
        let residency = DictateLocalModelResidency(idleDelay: .milliseconds(50)) { reason in
            precondition(reason == .idle)
            released = true
        }
        residency.didLoad()
        let recording = UUID()
        residency.beginRecording(id: recording)
        try await Task.sleep(for: .milliseconds(100))
        precondition(!released, "A recording must cancel an existing idle deadline")
        residency.endRecording(id: recording)
        try await waitUntil { released }
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        precondition(condition(), "Model release did not complete promptly")
    }

    @MainActor private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async { await withCheckedContinuation { continuation = $0 } }
        func open() { continuation?.resume(); continuation = nil }
    }
}
