import Foundation

/// Releases an unselected model as soon as its recordings and operations end.
/// A selected model keeps its normal idle timeout. Loads wait for any release
/// already in progress, so a quick switch back cannot race the worker's unload.
@MainActor
final class DictateLocalModelResidency {
    enum ReleaseReason: String {
        case selectionChanged = "the model selection changed"
        case idle = "the idle timeout"
    }

    private let idleDelay: Duration?
    private let unload: @MainActor (ReleaseReason) async -> Void
    private var isSelected = true
    private var isLoaded = false
    private var operations = 0
    private var recordings: Set<UUID> = []
    private var idleTask: Task<Void, Never>?
    private var unloadTask: Task<Void, Never>?

    init(idleDelay: Duration?, unload: @escaping @MainActor (ReleaseReason) async -> Void) {
        self.idleDelay = idleDelay
        self.unload = unload
    }

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        scheduleUnload()
    }

    func beginRecording(id: UUID) {
        recordings.insert(id)
        cancelIdleUnload()
    }

    func endRecording(id: UUID) {
        guard recordings.remove(id) != nil else { return }
        scheduleUnload()
    }

    func beginOperation() {
        operations += 1
        cancelIdleUnload()
    }

    func endOperation() {
        precondition(operations > 0)
        operations -= 1
        scheduleUnload()
    }

    func didLoad() {
        isLoaded = true
        scheduleUnload()
    }

    func didUnload() {
        isLoaded = false
        cancelIdleUnload()
    }

    func waitForUnload() async {
        await unloadTask?.value
    }

    private func cancelIdleUnload() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func scheduleUnload() {
        cancelIdleUnload()
        guard isLoaded, operations == 0, recordings.isEmpty else { return }
        // Parakeet stays resident while selected; the other workers have
        // their existing idle timeouts.
        guard let delay = isSelected ? idleDelay : .zero else { return }
        idleTask = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled, isLoaded,
                  operations == 0, recordings.isEmpty else { return }
            isLoaded = false
            idleTask = nil
            let reason: ReleaseReason = isSelected ? .idle : .selectionChanged
            // This task must finish even if a new operation cancels the timer.
            let release = Task { await self.unload(reason) }
            unloadTask = release
            await release.value
            unloadTask = nil
        }
    }
}
