//
//  StatusPillPresenter.swift
//  snap
//

import AppKit

@MainActor
final class StatusPillPresenter {
    static let shared = StatusPillPresenter()

    private var window: StatusPillWindow?
    private var dismissTask: Task<Void, Never>?
    private var generation = 0

    private init() {}

    func dismiss() {
        generation &+= 1
        dismissCurrent()
    }

    func show(text: String) {
        guard !text.isEmpty else { return }
        // On the screen the pointer is on, as dictation's pill is.
        let cursor = NSEvent.mouseLocation
        guard let screen = ScreenGeometry.screen(containing: cursor) else { return }

        generation &+= 1
        let currentGeneration = generation
        dismissCurrent()

        let window = StatusPillWindow(
            text: text,
            screenFrame: screen.frame,
            decoration: .plain
        )
        self.window = window
        window.fadeIn { [weak self, weak window] in
            guard let self, let window,
                  self.generation == currentGeneration,
                  self.window === window else { return }
            self.scheduleDismiss(window: window, generation: currentGeneration)
        }
    }

    private func scheduleDismiss(window: StatusPillWindow, generation: Int) {
        dismissTask?.cancel()
        let displayDuration = AppSettings.shared.colorPillDuration.duration
        dismissTask = Task { @MainActor [weak self, weak window] in
            do {
                try await Task.sleep(for: displayDuration)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  let window,
                  self.generation == generation,
                  self.window === window else { return }
            window.fadeOut { [weak self, weak window] in
                guard let self,
                      let window,
                      self.generation == generation,
                      self.window === window else { return }
                window.orderOut(nil)
                self.window = nil
                self.dismissTask = nil
            }
        }
    }

    private func dismissCurrent() {
        dismissTask?.cancel()
        dismissTask = nil
        window?.stopTracking()
        window?.orderOut(nil)
        window = nil
    }
}
