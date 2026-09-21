import Foundation

/// Avoid flashing a spinner for quick saves, and cancel pending feedback when
/// a save finishes, fails, or is discarded.
@MainActor
final class PreviewSaveProgress {
    private var delayTask: Task<Void, Never>?
    private var visibilityChanged: ((Bool) -> Void)?
    private var isVisible = false

    deinit { delayTask?.cancel() }

    func begin(visibilityChanged: @escaping (Bool) -> Void) {
        end()
        self.visibilityChanged = visibilityChanged
        delayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.delayTask = nil
            self.isVisible = true
            self.visibilityChanged?(true)
        }
    }

    func end() {
        delayTask?.cancel()
        delayTask = nil
        let notify = visibilityChanged
        visibilityChanged = nil
        if isVisible {
            isVisible = false
            notify?(false)
        }
    }
}
